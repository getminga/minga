defmodule Minga.Buffer.RejectWriteTest do
  @moduledoc """
  Rejecting Minga's change restores the file on disk, and a task is rejected in every file it edited (ADR-0012, decision 6).
  """
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias Minga.Buffer.CancellationGate
  alias Minga.Buffer.EditSource
  alias Minga.Buffer.FileMutation
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Buffer.TaskReject
  alias Minga.Events
  alias Minga.Session.Swap
  alias Minga.Test.Call
  alias Minga.Test.HandledObserver
  alias Minga.Test.ReceiveTrace

  @moduletag :tmp_dir
  @moduletag capture_log: true
  @task {:minga, "task"}
  @source EditSource.minga("task", "step")

  setup %{tmp_dir: root} do
    # ExUnit repeats in one VM; the exact task/file fences intentionally survive.
    run = System.unique_integer([:positive])
    dir = Path.join(root, "run-#{run}")
    File.mkdir!(dir)
    registry = Module.concat(__MODULE__, "Events#{run}")
    start_supervised!({Registry, keys: :duplicate, name: registry})
    path = Path.join(dir, "file.txt")
    File.write!(path, "one\ntwo\nthree\n")
    %{dir: dir, path: path, swap_dir: Path.join(dir, "swap"), events: registry}
  end

  describe "exact review-buffer Reject" do
    test "writes only the offered unit and fences the task in this file across reopen", ctx do
      buffer = start_buffer(ctx)
      assert {:ok, _} = mutate(buffer, ctx.path, {:edit, [{"two", "TWO"}]})
      assert {:ok, _} = mutate(buffer, ctx.path, {:edit, [{"three", "THREE"}]}, step("s2"))
      assert {:ok, target, @task, 1} = Buffer.prepare_review(buffer, {:step, step_key("step")})
      assert :ok = Buffer.move_to(buffer, {2, 2})

      assert {:ok, [_]} =
               Buffer.reject_from_review_buffer(buffer, target, :reject_preserving_cursor)

      assert File.read!(ctx.path) == "one\ntwo\nTHREE\n"
      assert Buffer.content(buffer) == "one\ntwo\nTHREE\n"
      assert Buffer.cursor(buffer) == {2, 2}
      refute Buffer.dirty?(buffer)
      assert {[_], _, {0, 1, _}} = Buffer.task_review_entries(buffer, "task")

      assert {:error, :stopped} =
               mutate(buffer, ctx.path, {:edit, [{"two", "late"}]}, step("late"))

      assert :ok = GenServer.stop(buffer)
      alias_path = Path.join(ctx.dir, "alias.txt")
      File.ln_s!(ctx.path, alias_path)
      reopened = start_buffer(%{ctx | path: alias_path})

      assert {:error, :stopped} =
               mutate(reopened, alias_path, {:edit, [{"two", "late"}]}, step("reopened"))

      assert {:ok, _} =
               mutate(
                 reopened,
                 alias_path,
                 {:edit, [{"two", "new"}]},
                 EditSource.minga("other-task", "independent")
               )

      assert File.read!(ctx.path) == "one\nnew\nTHREE\n"

      other_path = Path.join(ctx.dir, "other.txt")
      File.write!(other_path, "alpha\n")
      other = start_buffer(%{ctx | path: other_path})
      assert {:ok, _} = mutate(other, other_path, {:edit, [{"alpha", "ALPHA"}]}, step("other"))
      assert File.read!(other_path) == "ALPHA\n"
    end

    test "refuses a symlink retargeted to another file with identical bytes", ctx do
      original = ctx.path
      link = Path.join(ctx.dir, "alias.txt")
      File.ln_s!(original, link)
      buffer = start_buffer(%{ctx | path: link})
      assert {:ok, _} = mutate(buffer, link, {:edit, [{"two", "TWO"}]})
      assert {:ok, target, @task, 1} = Buffer.prepare_review(buffer, :latest)

      replacement = Path.join(ctx.dir, "replacement.txt")
      committed = File.read!(original)
      File.write!(replacement, committed)
      File.rm!(link)
      File.ln_s!(replacement, link)

      assert {:error, :stale_review} = Buffer.reject_from_review_buffer(buffer, target, :reject)
      assert File.read!(original) == committed
      assert File.read!(replacement) == committed
      assert Buffer.content(buffer) == committed
      assert {[_], _, {0, 0, _}} = Buffer.task_review_entries(buffer, "task")

      # A watcher can see unchanged bytes without adopting the new file's identity.
      assert :unchanged = Buffer.reconcile_disk_change(buffer, link, :native)
      assert {:ok, refreshed, @task, 1} = Buffer.prepare_review(buffer, :latest)

      assert {:error, :stale_review} =
               Buffer.reject_from_review_buffer(buffer, refreshed, :reject)

      assert File.read!(replacement) == committed
    end

    test "refuses an identical-byte symlink retarget during write staging", ctx do
      link = Path.join(ctx.dir, "alias.txt")
      File.ln_s!(ctx.path, link)

      buffer =
        start_buffer(%{ctx | path: link},
          persistence_file_system: Minga.Buffer.ControllableFileSystem
        )

      assert {:ok, _} = mutate(buffer, link, {:edit, [{"two", "TWO"}]})
      assert {:ok, target, @task, 1} = Buffer.prepare_review(buffer, :latest)
      committed = File.read!(ctx.path)
      replacement = Path.join(ctx.dir, "replacement.txt")
      File.write!(replacement, committed)

      test = self()

      Call.replace_state(buffer, fn state ->
        put_in(state.local_persistence.file_system_options, open_controller: test)
      end)

      reject = Task.async(fn -> Buffer.reject_from_review_buffer(buffer, target, :reject) end)
      assert_receive {:local_save_temp_opened, ^buffer, _temp}
      File.rm!(link)
      File.ln_s!(replacement, link)
      send(buffer, :continue_local_save_write)

      assert {:error, :stale_review} = Task.await(reject, wait_timeout())
      assert File.read!(ctx.path) == committed
      assert File.read!(replacement) == committed
      assert Buffer.content(buffer) == committed
    end

    test "rejecting a creation removes the backing file, not the dangling symlink entry", ctx do
      path = Path.join(ctx.dir, "created.txt")
      link = Path.join(ctx.dir, "alias.txt")
      File.ln_s!(path, link)
      buffer = start_buffer(%{ctx | path: link}, allow_missing: true)
      assert {:ok, _} = create(buffer, link, "made\n")
      assert File.read!(path) == "made\n"
      assert {:ok, target, @task, 1} = Buffer.prepare_review(buffer, :latest)

      assert {:ok, [_]} = Buffer.reject_from_review_buffer(buffer, target, :reject)
      refute File.exists?(path)
      assert File.read_link!(link) == path
      assert {:error, :stopped} = create(buffer, link, "late\n")
    end

    test "the fence follows a verified rename but not Save As", ctx do
      buffer = start_buffer(ctx)
      assert {:ok, _} = mutate(buffer, ctx.path, {:edit, [{"two", "TWO"}]})
      assert {:ok, target, @task, 1} = Buffer.prepare_review(buffer, :latest)
      assert {:ok, [_]} = Buffer.reject_from_review_buffer(buffer, target, :reject)

      renamed = Path.join(ctx.dir, "renamed.txt")
      File.rename!(ctx.path, renamed)
      assert :ok = Buffer.retarget_path(buffer, renamed)
      assert {:error, :stopped} = mutate(buffer, renamed, {:edit, [{"two", "late"}]})

      saved_as = Path.join(ctx.dir, "copy.txt")
      assert :ok = Buffer.save_as(buffer, saved_as)
      assert {:ok, _} = mutate(buffer, saved_as, {:edit, [{"two", "new"}]})
      assert File.read!(saved_as) == "one\nnew\nthree\n"

      reopened = start_buffer(%{ctx | path: renamed})
      assert {:error, :stopped} = mutate(reopened, renamed, {:edit, [{"two", "late"}]})
      assert File.read!(renamed) == "one\ntwo\nthree\n"
    end

    test "a different spelling of the same filesystem object does not bypass the fence", ctx do
      buffer = start_buffer(ctx)
      assert {:ok, _} = mutate(buffer, ctx.path, {:edit, [{"two", "TWO"}]})
      assert {:ok, target, @task, 1} = Buffer.prepare_review(buffer, :latest)
      assert {:ok, [_]} = Buffer.reject_from_review_buffer(buffer, target, :reject)
      assert :ok = GenServer.stop(buffer)

      alias_path = Path.join(ctx.dir, "FILE.txt")
      # Case-insensitive volumes already resolve this spelling. On a case-sensitive
      # volume, a hard link exercises the same filesystem identity check.
      unless File.exists?(alias_path), do: File.ln!(ctx.path, alias_path)
      reopened = start_buffer(%{ctx | path: alias_path})

      assert {:error, :stopped} = mutate(reopened, alias_path, {:edit, [{"two", "late"}]})
      assert File.read!(alias_path) == "one\ntwo\nthree\n"
    end

    test "fenced descendants stay protected between directory visibility and move settlement",
         ctx do
      source = Path.join(ctx.dir, "old")
      destination = Path.join(ctx.dir, "new")
      File.mkdir!(source)
      path = Path.join(source, "reviewed.txt")
      absent = Path.join(source, "rejected-creation.txt")
      sibling = Path.join(source, "sibling.txt")
      File.write!(path, "before")
      File.write!(sibling, "unfenced")
      buffer = start_buffer(%{ctx | path: path})
      assert {:ok, _} = mutate(buffer, path, {:replace, "after"})
      reject_latest(buffer)
      created = start_buffer(%{ctx | path: absent}, allow_missing: true)
      assert {:ok, _} = create(created, absent, "created")
      reject_latest(created)
      assert :ok = GenServer.stop(buffer)
      assert :ok = GenServer.stop(created)

      alias_path = Path.join(ctx.dir, "alias.txt")
      File.ln!(path, alias_path)
      alias_buffer = start_buffer(%{ctx | path: alias_path})
      move = pause_after_rename(source, destination)
      assert_receive {:rename_visible, worker}

      renamed_path = Path.join(destination, "reviewed.txt")
      renamed_absent = Path.join(destination, "rejected-creation.txt")
      renamed_sibling = Path.join(destination, "sibling.txt")
      parent_alias = another_directory_spelling(destination)
      aliased_absent = Path.join(parent_alias, Path.basename(renamed_absent))
      writer = start_buffer(%{ctx | path: renamed_path})
      missing = start_buffer(%{ctx | path: renamed_absent}, allow_missing: true)
      independent = start_buffer(%{ctx | path: renamed_sibling})

      assert {:error, :stopped} = mutate(writer, renamed_path, {:replace, "late"})
      assert {:error, :stopped} = mutate(alias_buffer, alias_path, {:replace, "late alias"})
      assert {:error, :stopped} = create(missing, renamed_absent, "late creation")
      assert {:error, :stopped} = CancellationGate.check_review_write(aliased_absent, @source)

      assert :ok =
               CancellationGate.check_review_write(
                 Path.join(parent_alias, "another.txt"),
                 @source
               )

      assert File.read!(renamed_path) == "before"
      refute File.exists?(renamed_absent)

      assert {:ok, _} =
               mutate(
                 writer,
                 renamed_path,
                 {:replace, "other task"},
                 EditSource.minga("other", "step")
               )

      assert {:ok, _} = mutate(independent, renamed_sibling, {:replace, "same task"})
      assert {:ok, sibling_offer, @task, 1} = Buffer.prepare_review(independent, :latest)

      assert {:error, :review_move_in_progress} =
               Buffer.reject_from_review_buffer(independent, sibling_offer, :reject)

      send(worker, :settle_rename)
      assert :ok = Task.await(move, wait_timeout())

      assert :ok = GenServer.stop(writer)
      reopened = start_buffer(%{ctx | path: renamed_path})
      assert {:error, :stopped} = mutate(reopened, renamed_path, {:replace, "still late"})
      assert {:error, :stopped} = create(missing, renamed_absent, "still absent")
      assert {:error, :stopped} = CancellationGate.check_review_write(aliased_absent, @source)

      assert :ok =
               CancellationGate.check_review_write(
                 Path.join(parent_alias, "another.txt"),
                 @source
               )

      assert File.read!(renamed_path) == "other task"
      assert File.read!(renamed_sibling) == "same task"
      refute File.exists?(renamed_absent)

      assert {:ok, [_]} = Buffer.reject_from_review_buffer(independent, sibling_offer, :reject)
      assert File.read!(renamed_sibling) == "unfenced"
    end

    test "a source replacement by an unrelated task does not erase the moved name fence", ctx do
      buffer = start_buffer(ctx)
      assert {:ok, _} = mutate(buffer, ctx.path, {:edit, [{"two", "TWO"}]})
      reject_latest(buffer)
      renamed = Path.join(ctx.dir, "renamed.txt")
      test = self()

      move =
        Task.async(fn ->
          CancellationGate.rename_local_entry(ctx.path, renamed, fn from, to ->
            monitor = Process.monitor(test)
            send(test, {:rename_ready, self()})

            receive do
              :commit_rename -> File.rename(from, to)
              {:DOWN, ^monitor, :process, ^test, _reason} -> {:error, :eintr}
            end
          end)
        end)

      assert_receive {:rename_ready, worker}
      %File.Stat{inode: before} = File.stat!(ctx.path)

      assert {:ok, _} =
               mutate(
                 buffer,
                 ctx.path,
                 {:replace, "other task"},
                 EditSource.minga("other", "step")
               )

      refute File.stat!(ctx.path).inode == before

      send(worker, :commit_rename)
      assert :ok = Task.await(move, wait_timeout())

      reopened = start_buffer(%{ctx | path: renamed})
      assert {:error, :stopped} = mutate(reopened, renamed, {:replace, "late"})
      assert File.read!(renamed) == "other task"
    end

    test "a visible file move keeps its fence when the requesting process exits", ctx do
      buffer = start_buffer(ctx)
      assert {:ok, _} = mutate(buffer, ctx.path, {:edit, [{"two", "TWO"}]})
      reject_latest(buffer)
      renamed = Path.join(ctx.dir, "renamed.txt")
      writer = start_buffer(%{ctx | path: renamed}, allow_missing: true)
      move = pause_after_rename(ctx.path, renamed)
      assert_receive {:rename_visible, worker}
      monitor = Process.monitor(worker)

      assert nil == Task.shutdown(move, :brutal_kill)
      # An existing owner bypasses destination acquisition and may write through
      # an unrelated task identity while the filesystem result is unsettled.
      assert :ok = Buffer.reload(writer)
      assert {:error, :stopped} = mutate(writer, renamed, {:replace, "late"})

      assert {:ok, _} =
               mutate(
                 writer,
                 renamed,
                 {:replace, "independent"},
                 EditSource.minga("other", "step")
               )

      send(worker, :settle_rename)
      assert_receive {:DOWN, ^monitor, :process, ^worker, :normal}
      assert {:error, :stopped} = mutate(writer, renamed, {:replace, "still late"})
      assert File.read!(renamed) == "independent"
    end

    test "a failed move drops only its provisional destination fence", ctx do
      buffer = start_buffer(ctx)
      assert {:ok, _} = mutate(buffer, ctx.path, {:edit, [{"two", "TWO"}]})
      reject_latest(buffer)
      destination = Path.join(ctx.dir, "unmoved.txt")
      target = start_buffer(%{ctx | path: destination}, allow_missing: true)
      identity = {:buffer, destination}
      other = EditSource.minga("other", "step")

      assert {:ok, _} =
               Buffer.conditional_mutate(target, :absent, {:create, "created"}, identity, other)

      assert {:ok, offer, _, 1} = Buffer.prepare_review(target, :latest)
      assert {:ok, [_]} = Buffer.reject_from_review_buffer(target, offer, :reject)
      test = self()

      move =
        Task.async(fn ->
          CancellationGate.rename_local_entry(ctx.path, destination, fn _from, _to ->
            monitor = Process.monitor(test)
            send(test, {:rename_will_refuse, self()})

            receive do
              :refuse_rename -> {:error, :exdev}
              {:DOWN, ^monitor, :process, ^test, _reason} -> {:error, :exdev}
            end
          end)
        end)

      assert_receive {:rename_will_refuse, worker}
      assert {:error, :stopped} = create(target, destination, "too early")
      send(worker, :refuse_rename)
      assert {:error, :exdev} = Task.await(move, wait_timeout())

      assert {:error, :stopped} =
               Buffer.conditional_mutate(
                 target,
                 :absent,
                 {:create, "other task"},
                 identity,
                 other
               )

      assert {:ok, _} = create(target, destination, "unfenced")
      assert {:error, :stopped} = mutate(buffer, ctx.path, {:replace, "still fenced"})
      assert File.read!(destination) == "unfenced"
      assert File.read!(ctx.path) == "one\ntwo\nthree\n"
    end

    test "an overlapping Reject cannot install beyond a directory move's snapshot", ctx do
      source = Path.join(ctx.dir, "old")
      destination = Path.join(ctx.dir, "new")
      File.mkdir!(source)
      path = Path.join(source, "reviewed.txt")
      File.write!(path, "before")

      buffer =
        start_buffer(%{ctx | path: path},
          persistence_file_system: Minga.Buffer.ControllableFileSystem
        )

      assert {:ok, _} = mutate(buffer, path, {:replace, "after"})
      assert {:ok, target, @task, 1} = Buffer.prepare_review(buffer, :latest)
      test = self()

      Call.replace_state(buffer, fn state ->
        put_in(state.local_persistence.file_system_options, open_controller: test)
      end)

      reject = Task.async(fn -> Buffer.reject_from_review_buffer(buffer, target, :reject) end)
      assert_receive {:local_save_temp_opened, ^buffer, _temp}
      assert {:error, :review_move_in_progress} = Buffer.rename_local_entry(source, destination)
      send(buffer, :continue_local_save_write)
      assert {:ok, [_]} = Task.await(reject, wait_timeout())

      assert :ok = Buffer.rename_local_entry(source, destination)
      renamed = Path.join(destination, "reviewed.txt")
      moved = start_buffer(%{ctx | path: renamed})
      assert {:error, :stopped} = mutate(moved, renamed, {:replace, "late"})
      assert File.read!(renamed) == "before"
    end

    test "a create queued behind its exact reject cannot recreate the file", ctx do
      path = Path.join(ctx.dir, "new.txt")
      buffer = start_buffer(%{ctx | path: path}, allow_missing: true)
      assert {:ok, _} = create(buffer, path, "made\n")
      assert {:ok, target, @task, 1} = Buffer.prepare_review(buffer, :latest)

      :ok = :sys.suspend(buffer)

      {reject, retry} =
        try do
          reject = Task.async(fn -> Buffer.reject_from_review_buffer(buffer, target, :reject) end)
          assert_call_queued(buffer, reject)
          retry = Task.async(fn -> create(buffer, path, "late\n") end)
          assert_call_queued(buffer, retry)
          {reject, retry}
        after
          :ok = :sys.resume(buffer)
        end

      assert {:ok, [_]} = Task.await(reject, wait_timeout())
      assert {:error, :stopped} = Task.await(retry, wait_timeout())
      refute File.exists?(path)
    end

    test "refuses an outside change without reloading the offer or fencing the task", ctx do
      buffer = start_buffer(ctx)
      assert {:ok, _} = mutate(buffer, ctx.path, {:edit, [{"two", "TWO"}]})
      assert {:ok, target, @task, 1} = Buffer.prepare_review(buffer, :latest)
      File.write!(ctx.path, "ONE\nTWO\nthree\n")

      assert {:error, :stale_review} = Buffer.reject_from_review_buffer(buffer, target, :reject)
      assert Buffer.content(buffer) == "one\nTWO\nthree\n"
      assert File.read!(ctx.path) == "ONE\nTWO\nthree\n"

      assert {:ok, _} = mutate(buffer, ctx.path, {:edit, [{"three", "THREE"}]}, step("retry"))
      assert File.read!(ctx.path) == "ONE\nTWO\nTHREE\n"
    end
  end

  describe "SPC a d and SPC a u" do
    test "a reject writes the file, and a keep writes nothing", ctx do
      buffer = start_buffer(ctx)
      assert {:ok, _receipt} = mutate(buffer, ctx.path, {:edit, [{"two", "TWO"}]})
      assert {:ok, _receipt} = mutate(buffer, ctx.path, {:edit, [{"three", "THREE"}]}, step("s2"))

      {:ok, target, _scope, 1} = Buffer.prepare_review(buffer, {:step, step_key("s2")})
      # The atomic write replaces the file, so an unchanged inode proves Keep wrote nothing.
      %File.Stat{inode: inode} = File.stat!(ctx.path)
      assert :ok = Buffer.decide_review(buffer, target, :keep)
      assert File.read!(ctx.path) == "one\nTWO\nTHREE\n"
      assert %File.Stat{inode: ^inode} = File.stat!(ctx.path)

      {:ok, target, @task, 1} = Buffer.prepare_review(buffer, :latest)
      assert {:ok, [_]} = Buffer.decide_review(buffer, target, :reject)
      assert Buffer.content(buffer) == "one\ntwo\nTHREE\n"
      assert File.read!(ctx.path) == "one\ntwo\nTHREE\n"
      refute Buffer.dirty?(buffer)

      # The record no longer lists anything unreviewed.
      assert {:ok, %{kind: :clean, review: %{unreviewed: false}}, ""} = Swap.read(swap_path(ctx))
    end

    test "SPC a u reverts the task and writes the file", ctx do
      buffer = start_buffer(ctx)
      assert {:ok, _receipt} = mutate(buffer, ctx.path, {:edit, [{"two", "TWO"}]})
      user_edit(buffer, {0, 0}, 0, "> ")
      assert :ok = Buffer.save(buffer)

      assert {:ok, 1} = Buffer.undo_agent_session(buffer, @task)
      assert File.read!(ctx.path) == "> one\ntwo\nthree\n"
      refute Buffer.dirty?(buffer)
      assert :empty = Buffer.undo_agent_session(buffer, @task)
    end

    test "a buffer with your unsaved edits rejects in the buffer only, so your text never reaches disk",
         ctx do
      buffer = start_buffer(ctx)
      assert {:ok, _receipt} = mutate(buffer, ctx.path, {:edit, [{"two", "TWO"}]})
      user_edit(buffer, {0, 0}, 0, "> ")

      {:ok, target, @task, 1} = Buffer.prepare_review(buffer, :latest)
      assert {:ok, [_]} = Buffer.decide_review(buffer, target, :reject)
      assert Buffer.content(buffer) == "> one\ntwo\nthree\n"
      assert File.read!(ctx.path) == "one\nTWO\nthree\n"
      assert Buffer.dirty?(buffer)
    end

    test "a file changed outside Minga is reloaded as a history edit before the reject writes",
         ctx do
      buffer = start_buffer(ctx)
      assert {:ok, _receipt} = mutate(buffer, ctx.path, {:edit, [{"two", "TWO"}]})
      File.write!(ctx.path, "zero\none\nTWO\nthree\n")

      assert {:ok, 1} = Buffer.undo_agent_session(buffer, @task)
      assert Buffer.content(buffer) == "zero\none\ntwo\nthree\n"
      assert File.read!(ctx.path) == "zero\none\ntwo\nthree\n"
    end

    test "a refused write leaves the buffer and its review as they were", ctx do
      buffer =
        start_buffer(ctx,
          persistence_file_system: Minga.Buffer.ControllableFileSystem,
          persistence_file_system_options: []
        )

      assert {:ok, _receipt} = mutate(buffer, ctx.path, {:edit, [{"two", "TWO"}]})

      Call.replace_state(buffer, fn state ->
        put_in(state.local_persistence.file_system_options, fail_at: :rename)
      end)

      assert {:error, {:injected, :rename}} = Buffer.undo_agent_session(buffer, @task)
      assert Buffer.content(buffer) == "one\nTWO\nthree\n"
      assert File.read!(ctx.path) == "one\nTWO\nthree\n"
      assert {:ok, _target, @task, 1} = Buffer.prepare_review(buffer, :latest)
    end

    test "a refusal by a later task names both tasks and the line in *Messages*", ctx do
      :ok = Events.subscribe(:log_message, ctx.events)
      buffer = start_buffer(ctx)
      assert {:ok, _receipt} = mutate(buffer, ctx.path, {:edit, [{"two", "TWO"}]})

      assert {:ok, _receipt} =
               mutate(buffer, ctx.path, {:edit, [{"TWO", "2"}]}, EditSource.minga("later", "s1"))

      {:ok, target, @task, 1} = Buffer.prepare_review(buffer, {:step, step_key("step")})
      assert {:blocked, {:overlaps, _later}} = Buffer.decide_review(buffer, target, :reject)
      assert File.read!(ctx.path) == "one\n2\nthree\n"

      assert_received {:minga_event, :log_message, %{text: text}}

      assert text ==
               "Cannot reject Minga task task in file.txt: Minga task later rewrote its text at line 2. " <>
                 "Reject Minga task later first."
    end

    test "a multi-agent overlap names the selected Minga agents in *Messages*", ctx do
      :ok = Events.subscribe(:log_message, ctx.events)
      buffer = start_buffer(ctx)
      assert {:ok, _receipt} = mutate(buffer, ctx.path, {:edit, [{"one", "ONE"}]})

      assert {:ok, _receipt} =
               mutate(
                 buffer,
                 ctx.path,
                 {:edit, [{"two\nthree", "TWO\nTHREE"}]},
                 EditSource.minga("second", "s2")
               )

      assert {:ok, _receipt} =
               mutate(
                 buffer,
                 ctx.path,
                 {:edit, [{"THREE", "3"}]},
                 EditSource.minga("later", "s3")
               )

      {:ok, target, :multiple_tasks, 2} =
        Buffer.prepare_review(buffer, {:lines, {0, 1}, :current})

      assert {:blocked, {:overlaps, _later}} = Buffer.decide_review(buffer, target, :reject)

      assert_received {:minga_event, :log_message, %{text: text}}

      assert text ==
               "Cannot reject the selected Minga agents in file.txt: Minga task later rewrote its text at line 3. " <>
                 "Reject Minga task later first."
    end
  end

  describe "files Minga created or deleted" do
    test "a rejected deletion writes the file back from the record's text", ctx do
      buffer = start_buffer(ctx)
      assert {:ok, _receipt} = mutate(buffer, ctx.path, :delete)
      refute File.exists?(ctx.path)
      :ok = GenServer.stop(buffer)

      # After the buffer closed, the record still has the text.
      reopened = start_buffer(ctx, allow_missing: true)
      assert {:ok, 1} = Buffer.undo_agent_session(reopened, @task)
      assert File.read!(ctx.path) == "one\ntwo\nthree\n"
    end

    test "a rejected creation deletes the file when nothing is left in it", ctx do
      path = Path.join(ctx.dir, "new.txt")
      buffer = start_buffer(%{ctx | path: path}, allow_missing: true)
      assert {:ok, _receipt} = create(buffer, path, "made\n")

      assert {[{_, _, _, {true, {1, 1, 0}, _}}], _, _} =
               Buffer.task_review_entries(buffer, "task")

      assert File.read!(path) == "made\n"
      :ok = GenServer.stop(buffer)

      # The creation is in the record, so it still counts after the buffer reopens.
      reopened = start_buffer(%{ctx | path: path})

      assert {[{_, _, _, {true, {1, 1, 0}, _}}], _, _} =
               Buffer.task_review_entries(reopened, "task")

      assert {:ok, 1} = Buffer.undo_agent_session(reopened, @task)
      refute File.exists?(path)
    end

    test "writing an existing empty file is not a file creation, even after reopen", ctx do
      File.write!(ctx.path, "")
      buffer = start_buffer(ctx)
      assert {:ok, _receipt} = mutate(buffer, ctx.path, {:replace, "made"})
      assert :ok = GenServer.stop(buffer)
      reopened = start_buffer(ctx)

      assert {[{_, _, _, {false, {1, 1, 0}, _}}], _, _} =
               Buffer.task_review_entries(reopened, "task")
    end

    test "adding or removing a last line after a newline counts no phantom line", ctx do
      for {before, after_text, counts} <- [
            {"a\n", "a\nb", {1, 1, 0}},
            {"a\nb", "a\n", {1, 0, 1}},
            {"a\n", "a\n\n", {1, 1, 0}},
            {"a\n\n", "a\n", {1, 0, 1}}
          ] do
        path = Path.join(ctx.dir, "eof-#{System.unique_integer([:positive])}.txt")
        File.write!(path, before)
        buffer = start_buffer(%{ctx | path: path})
        assert {:ok, _receipt} = mutate(buffer, path, {:replace, after_text})

        assert {[{_, _, _, {false, ^counts, _}}], _, _} =
                 Buffer.task_review_entries(buffer, "task")
      end
    end

    test "a rejected creation keeps the file when your text is left in it", ctx do
      path = Path.join(ctx.dir, "new.txt")
      buffer = start_buffer(%{ctx | path: path}, allow_missing: true)
      assert {:ok, _receipt} = create(buffer, path, "made\n")
      user_edit(buffer, {1, 0}, 0, "mine\n")
      assert :ok = Buffer.save(buffer)

      assert {:ok, 1} = Buffer.undo_agent_session(buffer, @task)
      assert File.read!(path) == "mine\n"
    end

    test "without a record, the windowless buffer holding a deletion stays open until it is decided",
         ctx do
      task = holder()

      {:ok, buffer, :started} =
        ctx.path
        |> Buffer.acquire_file(ctx.events, lease: task, swap_dir: nil)
        |> stop_on_exit()

      assert {:ok, _receipt} = mutate(buffer, ctx.path, :delete)
      end_holder(task)
      await_lease_count(buffer, 0)
      assert Process.alive?(buffer)

      # Rejecting it writes the file back. With the deletion decided, the buffer closes when a lease ends.
      assert [{_path, {:rejected, 1}}] = decide_task([buffer])
      assert File.read!(ctx.path) == "one\ntwo\nthree\n"
      monitor = Process.monitor(buffer)
      last = holder()
      :ok = Buffer.lease(buffer, last)
      end_holder(last)
      assert_receive {:DOWN, ^monitor, :process, ^buffer, {:shutdown, :lease_ended}}
    end
  end

  describe "rejecting a task in every file it edited" do
    test "covers open buffers and files nobody has open, and lets buffers opened for it close",
         ctx do
      open = start_buffer(ctx)
      assert {:ok, _receipt} = mutate(open, ctx.path, {:edit, [{"two", "TWO"}]})

      other = Path.join(ctx.dir, "other.txt")
      File.write!(other, "alpha\n")
      closed = start_buffer(%{ctx | path: other})
      assert {:ok, _receipt} = mutate(closed, other, {:edit, [{"alpha", "ALPHA"}]})
      :ok = GenServer.stop(closed)

      untouched =
        start_buffer(%{ctx | path: Path.join(ctx.dir, "untouched.txt")}, allow_missing: true)

      results =
        decide_task([untouched, other, open],
          last: open,
          events_registry: ctx.events,
          acquire_opts: [swap_dir: ctx.swap_dir]
        )

      assert [{^other, {:rejected, 1}}, {path, {:rejected, 1}}] = results
      assert path == ctx.path
      assert File.read!(other) == "alpha\n"
      assert File.read!(ctx.path) == "one\ntwo\nthree\n"
      await_closed(other)
    end

    test "a file that fails leaves the others rejected and keeps the file you pressed it in",
         ctx do
      open = start_buffer(ctx)
      assert {:ok, _receipt} = mutate(open, ctx.path, {:edit, [{"two", "TWO"}]})

      held_path = Path.join(ctx.dir, "held.txt")
      File.write!(held_path, "alpha beta\n")
      held = start_buffer(%{ctx | path: held_path})
      assert {:ok, _receipt} = mutate(held, held_path, {:edit, [{"alpha beta", "ALPHA BETA"}]})
      user_edit(held, {0, 2}, 1, "x")
      assert :ok = Buffer.save(held)

      done_path = Path.join(ctx.dir, "done.txt")
      File.write!(done_path, "gamma\n")
      done = start_buffer(%{ctx | path: done_path})
      assert {:ok, _receipt} = mutate(done, done_path, {:edit, [{"gamma", "GAMMA"}]})

      results = decide_task([held, done, open], last: open)

      assert [{^held_path, {:blocked, :you}}, {^done_path, {:rejected, 1}}, {path, :held}] =
               results

      assert path == ctx.path
      assert File.read!(done_path) == "gamma\n"
      assert File.read!(ctx.path) == "one\nTWO\nthree\n"

      # Once your edit is out of the way, running it again finishes the task.
      assert :ok = Buffer.undo(held)
      assert :ok = Buffer.save(held)

      assert [{^held_path, {:rejected, 1}}, {^path, {:rejected, 1}}] =
               decide_task([held, done, open], last: open)

      assert File.read!(held_path) == "alpha beta\n"
      assert File.read!(ctx.path) == "one\ntwo\nthree\n"
    end

    test "an indexed offer refuses a newer durable checkpoint after reopen", ctx do
      original = start_buffer(ctx)
      assert {:ok, _} = mutate(original, ctx.path, {:edit, [{"two", "TWO"}]})
      :ok = GenServer.stop(original)
      opts = [events_registry: ctx.events, acquire_opts: [swap_dir: ctx.swap_dir]]

      observed =
        Task.async(fn -> TaskReject.scope(@task, [ctx.path], opts) end)
        |> Task.await(wait_timeout())

      assert observed.changes == 1
      await_closed(ctx.path)
      current = start_buffer(ctx)
      assert {:ok, _} = mutate(current, ctx.path, {:edit, [{"three", "THREE"}]}, step("later"))
      :ok = GenServer.stop(current)

      path = ctx.path
      assert [{^path, {:error, :stale_review}}] = decide_task(observed.entries, nil, opts)
      assert File.read!(path) == "one\nTWO\nTHREE\n"
      await_closed(path)
    end

    test "refuses a buffer with unsaved edits instead of leaving its file behind", ctx do
      buffer = start_buffer(ctx)
      assert {:ok, _receipt} = mutate(buffer, ctx.path, {:edit, [{"two", "TWO"}]})
      user_edit(buffer, {0, 0}, 0, "> ")

      assert [{_path, {:error, :unsaved_edits}}] = decide_task([buffer])
      assert Buffer.content(buffer) == "> one\nTWO\nthree\n"
    end
  end

  defp decide_task(buffers, opts \\ []) do
    {origin, opts} = Keyword.pop(opts, :last)

    offer =
      if origin do
        assert {:ok, offer, @task, _count} =
                 BufferProcess.prepare_task_reject(origin, {:task, @task})

        offer
      end

    scope =
      Task.async(fn ->
        TaskReject.scope(@task, buffers, Keyword.put(opts, :skip, List.wrap(origin)))
      end)
      |> Task.await(wait_timeout())

    decide_task(scope.entries, offer, opts)
  end

  defp decide_task(entries, last, opts) do
    owner = self()

    Task.async(fn -> TaskReject.decide_confirmed(entries, last, opts, {owner, nil}) end)
    |> Task.await(wait_timeout())
  end

  defp reject_latest(buffer) do
    assert {:ok, target, @task, 1} = Buffer.prepare_review(buffer, :latest)
    assert {:ok, [_]} = Buffer.reject_from_review_buffer(buffer, target, :reject)
  end

  defp another_directory_spelling(directory) do
    uppercase = Path.join(Path.dirname(directory), String.upcase(Path.basename(directory)))

    if File.dir?(uppercase) do
      uppercase
    else
      # A real symlink supplies a second spelling of the same parent on Linux.
      # The gate sees this spelling directly, before a route can normalize it.
      File.ln_s!(directory, uppercase)
      uppercase
    end
  end

  defp pause_after_rename(source, destination) do
    test = self()

    Task.async(fn ->
      CancellationGate.rename_local_entry(source, destination, fn from, to ->
        monitor = Process.monitor(test)
        :ok = File.rename(from, to)
        send(test, {:rename_visible, self()})

        receive do
          :settle_rename -> :ok
          {:DOWN, ^monitor, :process, ^test, _reason} -> :ok
        end
      end)
    end)
  end

  defp assert_call_queued(buffer, %Task{pid: caller}) do
    ReceiveTrace.await_queued(buffer, &match?({:"$gen_call", {^caller, _tag}, _request}, &1))
  end

  defp step(id), do: EditSource.minga("task", id)
  defp step_key(id), do: {:minga, "task", id}

  defp mutate(buffer, path, operation, source \\ @source) do
    {content, version} = Buffer.content_with_version(buffer)
    expected = FileMutation.revision(content, version, {:buffer, path})
    BufferProcess.conditional_mutate(buffer, expected, operation, {:buffer, path}, source)
  end

  defp create(buffer, path, text),
    do:
      BufferProcess.conditional_mutate(buffer, :absent, {:create, text}, {:buffer, path}, @source)

  defp user_edit(buffer, position, length, text) do
    assert {:ok, _version} =
             BufferProcess.replace_byte_range_if_version(
               buffer,
               Buffer.version(buffer),
               position,
               length,
               text,
               EditSource.user()
             )
  end

  defp start_buffer(ctx, opts \\ []) do
    opts =
      Keyword.merge(
        [file_path: ctx.path, swap_dir: ctx.swap_dir, events_registry: ctx.events],
        opts
      )

    buffer = start_supervised!({BufferProcess, opts}, id: make_ref(), restart: :temporary)
    {:ok, 0} = BufferProcess.set_option(buffer, :auto_save_delay_ms, 0)
    buffer
  end

  defp stop_on_exit({:ok, buffer, _origin} = acquired) do
    on_exit(fn -> DynamicSupervisor.terminate_child(Minga.Buffer.Supervisor, buffer) end)
    acquired
  end

  defp holder do
    pid = spawn(fn -> receive do: (:stop -> :ok) end)
    on_exit(fn -> send(pid, :stop) end)
    pid
  end

  defp end_holder(pid) do
    monitor = Process.monitor(pid)
    send(pid, :stop)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}
  end

  defp await_lease_count(buffer, count) do
    HandledObserver.await(buffer, &(map_size(&1.leases.holders) == count))
    :ok
  end

  # The buffer TaskReject started is leased by the run's own process, so it closes once that process is gone.
  defp await_closed(path) do
    case Buffer.pid_for_path(path) do
      :not_found ->
        :ok

      {:ok, buffer} ->
        monitor = Process.monitor(buffer)
        assert_receive {:DOWN, ^monitor, :process, ^buffer, _reason}
    end
  end

  defp swap_path(ctx), do: Swap.swap_path(ctx.path, swap_dir: ctx.swap_dir)

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
