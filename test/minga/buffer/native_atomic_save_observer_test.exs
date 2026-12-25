defmodule Minga.Buffer.NativeAtomicSaveObserverTest do
  # Uses the real minga-atomic-save executable through a Port and kills the owner mid-check.
  use ExUnit.Case, async: false

  alias Minga.Buffer.Persistence.NativeAtomicSave
  alias Minga.Config.Writer

  @moduletag :tmp_dir
  @moduletag timeout: 30_000

  setup %{tmp_dir: tmp_dir} do
    File.chmod!(tmp_dir, 0o755)
    %{root: tmp_dir}
  end

  test "commit_observer reports participant and confirmed abort when owner exits mid-check", %{
    root: root
  } do
    target = Path.join(root, "gui_settings.exs")
    File.write!(target, "original\n")
    assert {:ok, target_info} = Writer.inspect_target(target)

    test_pid = self()
    token = make_ref()

    owner =
      spawn(fn ->
        NativeAtomicSave.write(
          target_info.target_path,
          ".gui_settings.exs.minga-save-teststage1234567.tmp",
          "replacement\n",
          :replace,
          [synchronous: :off, commit_observer: {test_pid, token}],
          fn ->
            send(test_pid, :owner_in_check)

            receive do
              :never -> {:ok, :ok}
            end
          end
        )
      end)

    assert_receive {:native_save_participant, ^token, worker}
    ref = Process.monitor(worker)
    assert_receive :owner_in_check
    Process.exit(owner, :kill)

    assert_receive {:native_save_outcome, ^token, :aborted}
    assert_receive {:DOWN, ^ref, :process, ^worker, :normal}
    assert File.read!(target) == "original\n"
  end
end
