defmodule Minga.Buffer.GuardedAtomicSaveTest do
  # Uses the real minga-atomic-save executable through a Port.
  use ExUnit.Case, async: false

  import Bitwise, only: [band: 2]

  alias Minga.Buffer
  alias Minga.Buffer.CancellationGate
  alias Minga.Buffer.EditSource
  alias Minga.Buffer.FileMutation.Receipt
  alias Minga.Buffer.Persistence.Backing
  alias Minga.Buffer.Persistence.LocalWriter
  alias Minga.Buffer.Persistence.NativeAtomicSave
  alias Minga.Buffer.Persistence.SystemFileSystem
  alias Minga.Frontend.WaitRequests
  alias Minga.Project.Root
  alias MingaAgent.ProjectView

  @moduletag :tmp_dir
  @moduletag timeout: 30_000

  setup %{tmp_dir: tmp_dir} do
    {:ok, root} = Root.canonical_path(tmp_dir)
    %{root: root}
  end

  test "an approved nested create returns a receipt and leaves a clean, closable buffer", %{
    root: root
  } do
    relative = "new/subdir/note.txt"
    target = Path.join(root, relative)
    content = String.duplicate("λ\n", 25_000)
    operation = {:create, content}
    {:ok, view} = ProjectView.direct(root)

    assert {:ok, {:error, :enoent}, ^content, approval} =
             ProjectView.preflight_mutation(view, relative, :absent, operation, :project_view)

    assert {:ok, %Receipt{before: :absent, after: ^content, path: ^target, waited?: false}} =
             ProjectView.conditional_mutate(view, relative, :absent, operation,
               approved_target: approval
             )

    assert File.read!(target) == content
    assert File.ls!(Path.dirname(target)) == ["note.txt"]
    assert {:ok, buffer} = Buffer.editable_file_owner(target)
    tracker = start_supervised!({WaitRequests, name: nil})
    monitor = Process.monitor(buffer)

    assert {:ok, ^target} = Buffer.close_if_clean(buffer, tracker)
    assert_receive {:DOWN, ^monitor, :process, ^buffer, :normal}
  end

  test "an approved replacement preserves metadata and returns installed backing evidence", %{
    root: root
  } do
    target = Path.join(root, "destination.txt")
    File.write!(target, "original")
    File.chmod!(target, 0o640)
    old_stat = File.stat!(target)
    assert {:ok, prior} = Backing.observe(target)

    assert {:ok, {^prior, {^target, _stamp} = installed}} =
             LocalWriter.write(target, "new bytes", :replace, SystemFileSystem,
               authorize_target: fn ^target -> :ok end
             )

    assert {:ok, ^installed} = Backing.observe(target)
    assert File.read!(target) == "new bytes"
    replacement = File.stat!(target)
    assert band(replacement.mode, 0o7777) == 0o640
    assert {replacement.uid, replacement.gid} == {old_stat.uid, old_stat.gid}
    assert File.ls!(root) == ["destination.txt"]
  end

  if :os.type() == {:unix, :darwin} do
    test "an approved replacement refuses a file whose access controls it cannot preserve", %{
      root: root
    } do
      target = Path.join(root, "destination.txt")
      File.write!(target, "original")
      assert {_, 0} = System.cmd("/bin/chmod", ["+a", "everyone deny write", target])

      assert {:error, :unsupported_acl} =
               LocalWriter.write(target, "new bytes", :replace, SystemFileSystem,
                 authorize_target: fn ^target -> :ok end
               )

      assert File.read!(target) == "original"
      assert File.ls!(root) == ["destination.txt"]
    end
  end

  test "an approved save refuses to stage bytes in a group-writable directory", %{root: root} do
    shared = Path.join(root, "shared")
    target = Path.join(shared, "destination.txt")
    File.mkdir!(shared)
    File.chmod!(shared, 0o775)
    File.write!(target, "original")

    assert {:error, :unsafe_staging} =
             LocalWriter.write(target, "new bytes", :replace, SystemFileSystem,
               authorize_target: fn ^target -> :ok end
             )

    assert File.read!(target) == "original"
    assert File.ls!(shared) == ["destination.txt"]
  end

  test "a final BEAM refusal aborts the prepared save and leaves no staging file", %{root: root} do
    target = Path.join(root, "destination.txt")
    File.write!(target, "original")

    assert {:error, :file_changed} =
             LocalWriter.write(target, "new bytes", :replace, SystemFileSystem,
               authorize_target: fn ^target -> :ok end,
               before_commit: fn ->
                 [staging] = File.ls!(root) -- ["destination.txt"]
                 assert File.read!(Path.join([root, staging, "data"])) == "new bytes"
                 assert File.read!(target) == "original"
                 {:error, :file_changed}
               end
             )

    assert File.read!(target) == "original"
    assert File.ls!(root) == ["destination.txt"]
  end

  test "caller death before approval aborts the prepared save", %{root: root} do
    target = Path.join(root, "destination.txt")
    File.write!(target, "original")
    test = self()

    caller =
      spawn(fn ->
        LocalWriter.write(target, "new bytes", :replace, SystemFileSystem,
          authorize_target: fn ^target -> :ok end,
          before_commit: fn ->
            send(test, {:prepared, self()})

            receive do
              :approve -> :ok
            end
          end
        )
      end)

    assert_receive {:prepared, ^caller}
    assert {:monitors, [{:process, worker}]} = Process.info(caller, :monitors)
    monitor = Process.monitor(worker)
    Process.exit(caller, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}

    assert File.read!(target) == "original"
    assert File.ls!(root) == ["destination.txt"]
  end

  test "an authorized native commit remains a task writer after the buffer owner dies", %{
    root: root
  } do
    target = Path.join(root, "destination.txt")
    File.write!(target, "original")
    test = self()
    task_id = "native-commit-#{System.unique_integer([:positive])}"

    caller =
      spawn(fn ->
        commit = CancellationGate.begin_file_commit(EditSource.minga(task_id, "write"), nil)

        LocalWriter.write(target, "new bytes", :replace, SystemFileSystem,
          file_commit: commit,
          authorize_target: fn ^target -> :ok end,
          before_commit: fn ->
            send(test, {:prepared, self()})

            receive do
              :approve -> :ok
            end
          end
        )
      end)

    assert_receive {:prepared, ^caller}
    assert {:monitors, [{:process, worker}]} = Process.info(caller, :monitors)
    assert {:links, links} = Process.info(worker, :links)
    port = Enum.find(links, &is_port/1)
    assert {:os_pid, os_pid} = Port.info(port, :os_pid)
    os_arg = Integer.to_string(os_pid)
    assert {_, 0} = System.cmd("kill", ["-STOP", os_arg])

    monitor = Process.monitor(worker)
    trace = {NativeAtomicSave, :commit_reply, 2}
    :erlang.trace_pattern(trace, true, [:local])
    :erlang.trace(worker, true, [:call])

    try do
      send(caller, :approve)

      assert_receive {:trace, ^worker, :call,
                      {NativeAtomicSave, :commit_reply, [^port, owner_ref]}}

      Process.exit(caller, :kill)
      # The worker observed its owner's death and still awaits the helper.
      assert_receive {:trace, ^worker, :call,
                      {NativeAtomicSave, :commit_reply, [^port, ^owner_ref]}}

      assert {:ok, halt} = CancellationGate.begin_task_halt(task_id)
      assert CancellationGate.file_commit_pending?(halt)
      assert File.read!(target) == "original"

      assert {_, 0} = System.cmd("kill", ["-CONT", os_arg])
      assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}
      refute CancellationGate.file_commit_pending?(halt)
      assert File.read!(target) == "new bytes"
      :ok = CancellationGate.end_task_halt(halt)
    after
      :erlang.trace_pattern(trace, false, [:local])
      Process.exit(caller, :kill)

      if Port.info(port, :os_pid) == {:os_pid, os_pid},
        do: System.cmd("kill", ["-CONT", os_arg], stderr_to_stdout: true)
    end
  end

  test "the native commit neither installs nor removes a substituted staging entry", %{root: root} do
    target = Path.join(root, "destination.txt")
    File.write!(target, "original")
    parked = Path.join(root, "parked.txt")

    assert {:error, :write_target_changed} =
             LocalWriter.write(target, "new bytes", :replace, SystemFileSystem,
               authorize_target: fn ^target -> :ok end,
               before_commit: fn ->
                 [staging] = File.ls!(root) -- ["destination.txt"]
                 staging = Path.join(root, staging)
                 File.rename!(staging, parked)
                 File.mkdir!(staging)
                 unrelated = Path.join(staging, "data")
                 File.write!(unrelated, "unrelated")
                 send(self(), {:substituted, unrelated})
                 :ok
               end
             )

    assert_received {:substituted, staging}
    assert File.read!(staging) == "unrelated"
    assert File.read!(target) == "original"
  end
end
