defmodule MingaEditor.Shell.Traditional.RejectWorkflowTest do
  @moduledoc """
  `SPC a d` and `SPC a u` restore the file on disk, asking to save unsaved edits first, and `SPC a u` covers every file the task edited (ADR-0012, decision 6).
  """

  use ExUnit.Case, async: true

  import MingaEditor.CommandStateHelpers

  alias Minga.Buffer
  alias Minga.Buffer.CancellationGate
  alias Minga.Buffer.ControllableFileSystem
  alias Minga.Buffer.EditSource
  alias Minga.Buffer.FileMutation
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Config.Options
  alias Minga.Events
  alias Minga.Session.{ReviewIndex, Swap}
  alias Minga.Test.Call
  alias Minga.Test.EditorCase
  alias Minga.Test.HandledObserver
  alias Minga.Test.SessionContinuationProvider
  alias MingaAgent.Session, as: AgentSession
  alias MingaAgent.SessionManager
  alias MingaAgent.SessionStore
  alias MingaAgent.Test.ModelSelectionFixture
  alias MingaEditor.Agent.Tasks
  alias MingaEditor.Commands.Editing
  alias MingaEditor.Commands.Formatting
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Handlers.LspEventHandler
  alias MingaEditor.PromptUI
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.RejectWorkflow
  alias MingaEditor.Shell.Traditional.TaskRejectWrite
  alias MingaEditor.State.AgentConnection
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.{FileTree, Interaction, Session}
  alias MingaEditor.Target
  alias MingaEditor.UI.Prompt.RejectTask
  alias ReqLLM.Context

  @moduletag :tmp_dir
  @moduletag capture_log: true

  @fixture_task "wrflow-A"

  setup %{tmp_dir: dir} do
    events = :"reject_workflow_events_#{System.unique_integer([:positive])}"
    start_supervised!({Events, name: events})
    %{dir: dir, swap_dir: Path.join(dir, "swap"), events: events}
  end

  describe "SPC a d" do
    test "in a clean buffer rejects at once and restores the file", ctx do
      {path, buffer} = file_buffer(ctx, "one.txt", "one\ntwo\n")
      minga_edit(buffer, path, {:edit, [{"two", "TWO"}]}, @fixture_task)
      Buffer.move_to(buffer, {1, 0})

      state = Editing.execute(command_state(buffer), :reject_minga_change)

      refute PromptUI.open?(state)
      assert File.read!(path) == "one\ntwo\n"
      assert NoticeWorkflow.message(state) == "Rejected 1 Minga change"
    end

    test "with unsaved edits asks to save, then saves and rejects, so the file holds both", ctx do
      {path, buffer} = file_buffer(ctx, "one.txt", "one\ntwo\n")
      minga_edit(buffer, path, {:edit, [{"two", "TWO"}]}, @fixture_task)
      user_edit(buffer, {0, 0}, "> ")
      Buffer.move_to(buffer, {1, 0})

      prompt = Editing.execute(command_state(buffer), :reject_minga_change)
      assert label(prompt) == "Save one.txt and reject the change? (y/n)"

      {canceled, nil} = PromptUI.handle_key(prompt, ?n, 0)
      assert File.read!(path) == "one\nTWO\n"
      assert Buffer.dirty?(buffer)

      state = canceled |> then(&Editing.execute(&1, :reject_minga_change)) |> confirm()
      assert File.read!(path) == "> one\ntwo\n"
      refute Buffer.dirty?(buffer)
      assert NoticeWorkflow.message(state) == "Rejected 1 Minga change"
    end

    test "drops the task's edit waiting on the buffer, so the save does not let it land", ctx do
      {path, buffer} = file_buffer(ctx, "one.txt", "one\ntwo\n")
      minga_edit(buffer, path, {:edit, [{"two", "TWO"}]}, @fixture_task)
      user_edit(buffer, {0, 0}, "> ")

      waiting =
        Task.async(fn -> mutate(buffer, path, {:edit, [{"one", "ONE"}]}, @fixture_task) end)

      await_parked(buffer)
      Buffer.move_to(buffer, {1, 0})

      Editing.execute(command_state(buffer), :reject_minga_change) |> confirm()

      assert {:error, :stopped_while_waiting} = Task.await(waiting, wait_timeout())
      assert File.read!(path) == "> one\ntwo\n"
    end

    test "a save that stops at its own prompt stops the reject", ctx do
      {path, buffer} = file_buffer(ctx, "one.txt", "one\ntwo\n")
      minga_edit(buffer, path, {:edit, [{"two", "TWO"}]}, @fixture_task)
      user_edit(buffer, {0, 0}, "> ")
      File.write!(path, "changed outside\n")
      Buffer.move_to(buffer, {1, 0})

      state = Editing.execute(command_state(buffer), :reject_minga_change) |> confirm()

      assert File.read!(path) == "changed outside\n"
      assert NoticeWorkflow.message(state) =~ "File changed on disk"

      assert messages(state) =~
               "Nothing rejected: one.txt was not saved: the file changed on disk."

      assert {:ok, _target, {:minga, @fixture_task}, 1} = Buffer.prepare_review(buffer, :latest)
    end

    test "y blocks parked auto-save retries and clean-after-autosave edits during async format_on_save before save_task_reject arrives",
         ctx do
      {path, buffer} = file_buffer(ctx, "one.txt", "one\ntwo\n")
      minga_edit(buffer, path, {:edit, [{"two", "TWO"}]}, @fixture_task)
      user_edit(buffer, {0, 0}, "> ")

      # Deliver the real timer token below, after formatting asks for it.
      {:ok, 60_000} = BufferProcess.set_option(buffer, :auto_save_delay_ms, 60_000)
      token = :sys.get_state(buffer, :infinity).auto_save_token
      assert is_reference(token)

      waiting =
        Task.async(fn -> mutate(buffer, path, {:edit, [{"one", "ONE"}]}, @fixture_task) end)

      await_parked(buffer)

      # Configure an async LSP formatter so `y` stays suspended in format_on_save before calling save_task_reject.
      {:ok, true} = BufferProcess.set_option(buffer, :format_on_save, true)
      parent = self()
      client = fake_formatting_client(parent)
      Minga.LSP.SyncServer.put_clients(buffer, [client])

      on_exit(fn ->
        try do
          Minga.LSP.SyncServer.remove_buffer(buffer)
        rescue
          ArgumentError -> :ok
        end
      end)

      Buffer.move_to(buffer, {1, 0})
      prompt = Editing.execute(command_state(buffer), :reject_minga_change)
      assert label(prompt) == "Save one.txt and reject the change? (y/n)"

      pending_state = confirm(prompt)
      assert_receive {:format_request, ref, _caller}

      # Auto-save fires BEFORE save_task_reject arrives, cleaning the buffer!
      # Both the parked wait and any subsequent clean-buffer edit from the task must be stopped.
      send(buffer, {:auto_save, token})
      assert {:error, :stopped_while_waiting} = Task.await(waiting, wait_timeout())
      refute Buffer.dirty?(buffer)

      assert {:error, :stopped} = mutate(buffer, path, {:edit, [{"one", "ONE"}]}, @fixture_task)
      assert File.read!(path) == "> one\nTWO\n"

      # Finish formatting; save_task_reject + reject run cleanly without Minga's late edits.
      {final_state, _effects} =
        LspEventHandler.handle(pending_state, {:lsp_response, ref, {:ok, []}})

      assert File.read!(path) == "> one\ntwo\n"
      assert NoticeWorkflow.message(final_state) == "Rejected 1 Minga change"
    end
  end

  describe "SPC a u" do
    test "rejects the task in every open file it edited and leaves other tasks alone", ctx do
      {first_path, first} = file_buffer(ctx, "first.txt", "a\n")
      {second_path, second} = file_buffer(ctx, "second.txt", "b\n")
      {third_path, third} = file_buffer(ctx, "third.txt", "c\n")
      minga_edit(first, first_path, {:edit, [{"a", "A"}]}, @fixture_task)
      minga_edit(second, second_path, {:edit, [{"b", "B"}]}, @fixture_task)
      minga_edit(third, third_path, {:edit, [{"c", "C"}]}, "other")

      prompt = open_offer(state_with([first, second, third]))
      assert label(prompt) =~ "Reject all 2 changes in 2 files"
      state = confirm_task(prompt)

      assert File.read!(first_path) == "a\n"
      assert File.read!(second_path) == "b\n"
      assert File.read!(third_path) == "C\n"
      assert NoticeWorkflow.message(state) == "Rejected agent #{@fixture_task} in 2 files"
    end

    test "a named task's full title and scope match the rejected bytes, not another followed task",
         ctx do
      title = "Clarify the plan limit message and explain when it resets"
      {first_path, first} = file_buffer(ctx, "first.txt", "a\nhuman\n")
      {second_path, second} = file_buffer(ctx, "second.txt", "b\n")
      minga_edit(first, first_path, {:edit, [{"a\n", "A\n"}]}, @fixture_task)
      minga_edit(second, second_path, {:edit, [{"b", "B"}]}, @fixture_task)
      user_edit(first, {1, 0}, "local ")
      :ok = Buffer.save(first)

      state = state_with([first, second])

      connection =
        state.agent_connection
        |> AgentConnection.follow_task(first, 0, session_id: @fixture_task, title: title)
        |> AgentConnection.follow_task(second, 1, session_id: "other", title: "Different task")

      prompt = open_offer(%{state | agent_connection: connection})
      assert label(prompt) == "Reject all 2 changes in 2 files from “#{title}”? Your edits stay."

      {canceled, nil} = PromptUI.handle_key(prompt, 27, 0)
      assert File.read!(first_path) == "A\nlocal human\n"
      assert File.read!(second_path) == "B\n"

      canceled |> open_offer() |> confirm_task()
      assert File.read!(first_path) == "a\nlocal human\n"
      assert File.read!(second_path) == "b\n"
    end

    test "a closed conversation uses its saved custom title instead of its task id", ctx do
      id = "closed-review-#{System.unique_integer([:positive])}"
      title = "Clarify the plan limit after closing the conversation"
      on_exit(fn -> SessionStore.delete(id) end)

      assert :ok =
               SessionStore.save(%{
                 id: id,
                 timestamp: "2026-12-01T00:00:00Z",
                 model_name: "test-model",
                 messages: [{:user, "Original goal"}],
                 usage: MingaAgent.TurnUsage.new(),
                 continuation: MingaAgent.Session.Continuation.new()
               })

      assert {:ok, ^title} = SessionStore.rename_conversation(id, title, nil, [])
      {path, buffer} = file_buffer(ctx, "one.txt", "before\n")
      minga_edit(buffer, path, {:edit, [{"before", "after"}]}, id)
      state = state_with([buffer])

      connection =
        state.agent_connection
        |> AgentConnection.follow_task(buffer, 0, session_id: id, title: "Original goal")
        |> AgentConnection.forget_task(buffer)

      prompt = open_offer(%{state | agent_connection: connection})
      assert label(prompt) == "Reject all 1 change in 1 file from “#{title}”? Your edits stay."
      confirm_task(prompt)
      assert File.read!(path) == "before\n"
    end

    test "a title too long for the wire label stays visible in its readonly value", ctx do
      title = "Clarify usage limits: " <> String.duplicate("利用制限 ", 18)
      {path, buffer} = file_buffer(ctx, "one.txt", "before\n")
      minga_edit(buffer, path, {:edit, [{"before", "after"}]}, @fixture_task)
      state = state_with([buffer])

      connection =
        AgentConnection.follow_task(state.agent_connection, buffer, 0,
          session_id: @fixture_task,
          title: title
        )

      state = %{state | agent_connection: connection} |> start_offer()
      outcome = claim_offer(state)

      # The title was known when the exact task was captured, even if its session leaves before presentation.
      state = %{state | agent_connection: AgentConnection.forget_task(connection, buffer)}
      {prompt, applied} = RejectWorkflow.apply(state, outcome)
      :ok = EffectScheduler.finalize(state.effect_scheduler, applied)

      mini =
        prompt
        |> MingaEditor.MinibufferData.from_state()
        |> MingaEditor.RenderModel.UI.MinibufferBuilder.build()

      assert mini.prompt =~ "Reject all 1 change in 1 file from “Clarify usage limits:"
      assert mini.prompt =~ "…”? Your edits stay."
      assert byte_size(mini.prompt) <= 255
      assert String.valid?(mini.prompt)
      assert mini.input == " Agent: “#{String.trim(title)}”."

      assert <<0x7F, 1, 11, 0xFFFF::16, _::binary>> =
               Minga.Frontend.Adapter.GUI.MinibufferEncoder.encode_command(mini)

      confirm_task(prompt)
      assert File.read!(path) == "before\n"
    end

    for scope <- [:complete, :incomplete] do
      test "the #{scope} project prompt releases its observation-only closed-file lease", ctx do
        {first_path, first} = file_buffer(ctx, "first.txt", "a\n", swap_dir: ctx.swap_dir)
        {closed_path, closed} = file_buffer(ctx, "closed.txt", "b\n", swap_dir: ctx.swap_dir)
        minga_edit(first, first_path, {:edit, [{"a", "A"}]}, @fixture_task)
        minga_edit(closed, closed_path, {:edit, [{"b", "B"}]}, @fixture_task)
        assert :ok = GenServer.stop(closed)
        start_index(ctx)
        assert closed_path in ReviewIndex.files(ctx.dir)

        if unquote(scope) == :incomplete do
          File.rm!(Swap.swap_path(closed_path, swap_dir: ctx.swap_dir))
        end

        :ok = Events.subscribe(:buffer_opened, ctx.events)

        state = state_with([first])
        tree = FileTree.set_project_root(state.workspace.file_tree, ctx.dir)
        state = put_in(state.workspace.file_tree, tree)
        state = put_in(state.extension_surfaces.events_registry, ctx.events)
        state = %{state | session: Session.new(swap_dir: ctx.swap_dir)}
        prompt = open_offer(state)

        assert_receive {:minga_event, :buffer_opened,
                        %Events.BufferEvent{buffer: leased, path: ^closed_path, author: :minga}}

        watch = Process.monitor(leased)
        assert_receive {:DOWN, ^watch, :process, ^leased, _reason}
        assert Buffer.pid_for_file(closed_path) == :not_found
        assert File.read!(first_path) == "A\n"
        assert File.read!(closed_path) == "B\n"

        if unquote(scope) == :complete do
          assert label(prompt) =~ "Reject all 2 changes in 2 files"
          confirm_task(prompt)
          assert File.read!(first_path) == "a\n"
          assert File.read!(closed_path) == "b\n"
        else
          assert label(prompt) =~ "Scope incomplete"
          refute label(prompt) =~ "1 change"
        end
      end
    end

    test "a delayed scope cannot open after moving, Escape, or a newer prompt", ctx do
      {path, buffer} = file_buffer(ctx, "one.txt", "a\n")
      {_, other} = file_buffer(ctx, "two.txt", "b\n")
      minga_edit(buffer, path, {:edit, [{"a", "A"}]}, @fixture_task)
      state = state_with([buffer, other]) |> start_offer()
      outcome = claim_offer(state)

      moved = update_in(state.workspace.buffers, &Buffers.switch_to_pid(&1, other))
      assert {after_move, %Outcome{value: {:stale, _}}} = RejectWorkflow.apply(moved, outcome)
      refute PromptUI.open?(after_move)

      returned =
        moved
        |> update_in(
          [Access.key!(:workspace), Access.key!(:buffers)],
          &Buffers.switch_to_pid(&1, buffer)
        )
        |> update_in([Access.key!(:interaction)], &Interaction.admit/1)

      assert {after_return, %Outcome{value: {:stale, _}}} =
               RejectWorkflow.apply(returned, outcome)

      refute PromptUI.open?(after_return)

      dismissed = update_in(state.interaction, &Interaction.admit/1)

      assert {after_escape, %Outcome{value: {:stale, _}}} =
               RejectWorkflow.apply(dismissed, outcome)

      refute PromptUI.open?(after_escape)

      replacement = PromptUI.open(state, RejectTask, kind: :confirm, label: "Another question?")
      {kept, applied} = RejectWorkflow.apply(replacement, outcome)
      :ok = EffectScheduler.finalize(state.effect_scheduler, applied)

      assert label(kept) == "Another question?"
      assert File.read!(path) == "A\n"
    end

    test "the exact originating offer must still be current when observation completes", ctx do
      {path, buffer} = file_buffer(ctx, "one.txt", "a\nb\n")
      minga_edit(buffer, path, {:edit, [{"a", "A"}]}, @fixture_task)
      state = state_with([buffer]) |> start_offer()
      outcome = claim_offer(state)

      minga_edit(buffer, path, {:edit, [{"b", "B"}]}, "later")
      assert {next, %Outcome{value: {:stale, _}} = stale} = RejectWorkflow.apply(state, outcome)
      :ok = EffectScheduler.finalize(state.effect_scheduler, stale)
      refute PromptUI.open?(next)
      assert File.read!(path) == "A\nB\n"
    end

    test "changing the selected buffer after presentation cannot redirect Yes to another task",
         ctx do
      {first_path, first} = file_buffer(ctx, "first.txt", "a\n")
      {second_path, second} = file_buffer(ctx, "second.txt", "b\n")
      minga_edit(first, first_path, {:edit, [{"a", "A"}]}, "task-a")
      minga_edit(second, second_path, {:edit, [{"b", "B"}]}, "task-b")

      prompt = open_offer(state_with([first, second]))
      moved = update_in(prompt.workspace.buffers, &Buffers.switch_to_pid(&1, second))
      next = confirm_task(moved)

      assert File.read!(first_path) == "A\n"
      assert File.read!(second_path) == "B\n"

      assert NoticeWorkflow.message(next) ==
               "Nothing rejected: the changes moved; run SPC a u again."
    end

    test "confirmation cannot reject a new unit or a newly indexed file", ctx do
      {first_path, first} = file_buffer(ctx, "first.txt", "a\n", swap_dir: ctx.swap_dir)
      {other_path, other} = file_buffer(ctx, "other.txt", "b\nc\n", swap_dir: ctx.swap_dir)
      {late_path, late} = file_buffer(ctx, "late.txt", "z\n", swap_dir: ctx.swap_dir)
      minga_edit(first, first_path, {:edit, [{"a", "A"}]}, @fixture_task)
      minga_edit(other, other_path, {:edit, [{"b", "B"}]}, @fixture_task)
      options = [events_registry: ctx.events, swap_opts: [swap_dir: ctx.swap_dir]]
      start_index(ctx)

      state = state_with([first, other])
      state = update_in(state.workspace.file_tree, &FileTree.set_project_root(&1, ctx.dir))
      state = put_in(state.extension_surfaces.events_registry, ctx.events)
      prompt = open_offer(%{state | session: Session.new(swap_dir: ctx.swap_dir)})
      assert label(prompt) =~ "Reject all 2 changes in 2 files"

      minga_edit(other, other_path, {:edit, [{"c", "C"}]}, @fixture_task)
      minga_edit(late, late_path, {:edit, [{"z", "Z"}]}, @fixture_task)
      :ok = GenServer.stop(late)
      assert :ok = ReviewIndex.rebuild(ctx.dir, options)
      assert late_path in ReviewIndex.files(ctx.dir)

      next = confirm_task(prompt)
      assert File.read!(first_path) == "A\n"
      assert File.read!(other_path) == "B\nC\n"
      assert File.read!(late_path) == "Z\n"
      assert messages(next) =~ "other.txt (the changes moved; run SPC a u again)"
    end

    test "save-first does not write edits made after the offer", ctx do
      {first_path, first} = file_buffer(ctx, "first.txt", "a\n")
      {second_path, second} = file_buffer(ctx, "second.txt", "b\n")
      minga_edit(first, first_path, {:edit, [{"a", "A"}]}, @fixture_task)
      minga_edit(second, second_path, {:edit, [{"b", "B"}]}, @fixture_task)
      user_edit(second, {0, 0}, "offered ")
      prompt = open_offer(state_with([first, second]))

      assert label(prompt) ==
               "Save 1 file, then reject 2 changes in 2 files from agent #{@fixture_task}? Your edits stay."

      user_edit(second, {0, 0}, "new ")
      confirm_task(prompt)
      assert File.read!(first_path) == "A\n"
      assert File.read!(second_path) == "B\n"
      assert Buffer.content(second) == "new offered B\n"
    end

    test "with unsaved files asks to save them, saves, then rejects", ctx do
      {first_path, first} = file_buffer(ctx, "first.txt", "a\n")
      {second_path, second} = file_buffer(ctx, "second.txt", "b\n")
      minga_edit(first, first_path, {:edit, [{"a", "A"}]}, @fixture_task)
      minga_edit(second, second_path, {:edit, [{"b", "B"}]}, @fixture_task)
      user_edit(first, {0, 0}, "1 ")
      user_edit(second, {0, 0}, "2 ")

      prompt = open_offer(state_with([first, second]))

      assert label(prompt) ==
               "Save 2 files, then reject 2 changes in 2 files from agent #{@fixture_task}? Your edits stay."

      assert File.read!(first_path) == "A\n"
      assert File.read!(second_path) == "B\n"
      %{shell_runtime: %{state: %{modal: {:prompt, %{prompt_ui: ui}}}}} = prompt
      canceled = PromptUI.activate(prompt, ui.generation, "No")
      refute PromptUI.open?(canceled)
      assert File.read!(first_path) == "A\n"
      assert File.read!(second_path) == "B\n"
      assert Buffer.content(first) == "1 A\n"
      assert Buffer.content(second) == "2 B\n"
      state = canceled |> open_offer() |> confirm_task()

      assert File.read!(first_path) == "1 a\n"
      assert File.read!(second_path) == "2 b\n"
      refute Buffer.dirty?(first)
      refute Buffer.dirty?(second)
      assert NoticeWorkflow.message(state) == "Rejected agent #{@fixture_task} in 2 files"
    end

    test "a file that fails is named in *Messages*, the rest stay rejected, and pressing it again finishes",
         ctx do
      {first_path, first} = file_buffer(ctx, "first.txt", "a\n")
      {second_path, second} = file_buffer(ctx, "second.txt", "b\n")
      minga_edit(first, first_path, {:edit, [{"a", "A"}]}, @fixture_task)
      minga_edit(second, second_path, {:edit, [{"b", "B"}]}, @fixture_task)
      user_edit(second, {0, 0}, "2 ")
      File.write!(second_path, "changed outside\n")

      state = state_with([first, second]) |> open_offer() |> confirm_task()

      # The second file's save stopped at its prompt, so the first file, where SPC a u was pressed, keeps the task.
      assert File.read!(first_path) == "A\n"
      assert File.read!(second_path) == "changed outside\n"
      assert NoticeWorkflow.message(state) == "Nothing rejected. See *Messages*."

      assert messages(state) =~
               "Did not reject agent #{@fixture_task} in first.txt (kept until the other files are rejected; " <>
                 "run SPC a u here again), second.txt (was not saved: the file changed on disk)."

      # Once the outside change is taken in, pressing it again finishes the task.
      :ok = Buffer.reload(second)
      minga_edit(second, second_path, {:edit, [{"changed", "CHANGED"}]}, @fixture_task)
      state = state |> open_offer() |> confirm_task()
      assert File.read!(first_path) == "a\n"
      assert File.read!(second_path) == "changed outside\n"
      assert NoticeWorkflow.message(state) == "Rejected agent #{@fixture_task} in 2 files"
    end

    test "on clean buffers still stops a running task and waits for halt before rejecting", ctx do
      session = start_slow_agent(ctx)
      assert :ok = AgentSession.send_prompt(session, "work")
      assert {task_id, _req_id} = turn = AgentSession.editor_snapshot(session).stop_target

      {path, buffer} = file_buffer(ctx, "clean.txt", "a\n")
      minga_edit(buffer, path, {:edit, [{"a", "A"}]}, task_id)
      refute Buffer.dirty?(buffer)

      prompt = state_with([buffer]) |> cache_turn(session, turn) |> open_offer()
      assert label(prompt) =~ "Reject all 1 change in 1 file"

      state = confirm_task(prompt)
      assert AgentSession.status(session) == :stopped
      assert File.read!(path) == "a\n"
      assert NoticeWorkflow.message(state) == "Rejected 1 change"
      assert {:error, :stopped} = mutate(buffer, path, {:edit, [{"a", "LATE"}]}, task_id)
      assert File.read!(path) == "a\n"
    end

    test "with an old cached turn halts the newer turn before saving and rejecting", ctx do
      session = start_slow_agent(ctx)
      assert :ok = AgentSession.send_prompt(session, "First turn")
      assert {task_id, _req_id} = first_turn = AgentSession.editor_snapshot(session).stop_target

      {path, buffer} = file_buffer(ctx, "stale-turn.txt", "a\nkeep\n")
      minga_edit(buffer, path, {:edit, [{"a\n", "A\n"}]}, task_id)
      user_edit(buffer, {1, 0}, "local ")
      state = state_with([buffer]) |> cache_turn(session, first_turn)

      assert :ok = AgentSession.stop_turn(session, first_turn)
      assert :ok = AgentSession.send_prompt(session, "Second turn")
      current_turn = AgentSession.editor_snapshot(session).stop_target
      assert {^task_id, _req_id} = current_turn
      assert current_turn != first_turn

      assert {:ok, %{stop_target: ^first_turn}} =
               Tasks.fetch(state.agent_connection.tasks, session)

      prompt = open_offer(state)
      assert label(prompt) =~ "Save 1 file, then reject"
      state = confirm_task(prompt)

      assert %{status: :stopped, stop_target: nil, continue_target: ^current_turn} =
               AgentSession.editor_snapshot(session)

      assert NoticeWorkflow.message(state) == "Rejected 1 change"
      assert {:error, :stopped} = mutate(buffer, path, {:edit, [{"a\n", "LATE\n"}]}, task_id)
      assert File.read!(path) == "a\nlocal keep\n"
    end

    test "refuses to save or reject while compaction holds a queued turn", ctx do
      options = start_supervised!({Options, name: nil})
      assert {:ok, 150} = Options.set(options, :agent_compaction_keep_recent_tokens, 150)
      assert {:ok, 200} = Options.set(options, :agent_compaction_reserve_tokens, 200)
      supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
      manager = start_supervised!({SessionManager, name: nil, session_supervisor: supervisor})

      assert {:ok, task_id, session} =
               SessionManager.start_session(manager,
                 workdir: ctx.dir,
                 provider: SessionContinuationProvider,
                 provider_opts: [test_pid: self(), summary: :hold],
                 options_server: options,
                 persist?: false,
                 hooks_enabled?: false,
                 session_start_hook_enabled?: false
               )

      :ok = AgentSession.subscribe(session)
      provider = AgentSession.get_provider(session)
      answer = Context.assistant(String.duplicate("context ", 400))
      assert :ok = AgentSession.send_prompt(session, "Earlier work")
      assert_receive {:continuation_request, earlier}
      complete_turn(provider, earlier, answer)
      assert_receive {:agent_event, ^session, {:status_changed, :idle}}

      assert :ok = AgentSession.send_prompt(session, "Current work")
      assert_receive {:continuation_request, current}
      assert {^task_id, _req_id} = turn = AgentSession.editor_snapshot(session).stop_target
      assert {:queued, :follow_up} = AgentSession.queue_follow_up(session, "Queued work")

      selection =
        ModelSelectionFixture.selection(
          limits: %{context: 1_200, input: nil, output: 1_000, request_output: 1_000}
        )

      Call.replace_state(session, &%{&1 | model_selection: selection})

      {path, buffer} = file_buffer(ctx, "compacting-turn.txt", "a\nkeep\n")
      minga_edit(buffer, path, {:edit, [{"a\n", "A\n"}]}, task_id)
      user_edit(buffer, {1, 0}, "local ")
      state = put_in(state_with([buffer]).agent_connection.session_manager, manager)
      prompt = state |> cache_turn(session, turn) |> open_offer()
      assert label(prompt) =~ "Save 1 file, then reject"

      complete_turn(provider, current, answer)
      assert_receive {:summary_held, worker}
      assert %{stop_target: nil} = AgentSession.editor_snapshot(session)

      refused = confirm_task(prompt)
      assert NoticeWorkflow.message(refused) =~ "Nothing rejected: couldn't confirm"
      assert File.read!(path) == "A\nkeep\n"
      assert Buffer.content(buffer) == "A\nlocal keep\n"

      # An editor with no cached target must also refuse while the same session can resume.
      uncached = put_in(refused.agent_connection.tasks, state.agent_connection.tasks)
      refused = uncached |> open_offer() |> confirm_task()
      assert NoticeWorkflow.message(refused) =~ "Nothing rejected: couldn't confirm"
      assert File.read!(path) == "A\nkeep\n"
      assert Buffer.dirty?(buffer)

      # Pause between the manager recording shutdown and the supervisor stopping the session.
      :ok = :sys.suspend(supervisor)
      stop = Task.async(fn -> SessionManager.stop_session(manager, task_id) end)

      try do
        HandledObserver.await(manager, &get_in(&1.sessions, [task_id, :stop_pending?]))
        assert {:error, :not_found} = SessionManager.get_session(manager, task_id)

        pending = refused |> open_offer() |> confirm_task()
        assert NoticeWorkflow.message(pending) =~ "Nothing rejected: couldn't confirm"
        assert File.read!(path) == "A\nkeep\n"
        assert Buffer.dirty?(buffer)

        send(worker, {:release_summary, "Earlier work summarized"})
        assert_receive {:summary_held, ^worker}
        send(worker, {:release_summary, "Current turn summarized"})
        assert_receive {:continuation_request, queued}
        assert Context.user("Queued work") in queued.messages
      after
        :ok = :sys.resume(supervisor)
      end

      assert :ok = Task.await(stop, wait_timeout())
    end

    test "keeps a task and its replacement halted through a pending format-on-save", ctx do
      session = start_notice_agent(ctx)
      assert :ok = AgentSession.send_prompt(session, "Work on this file")
      assert_receive {:continuation_request, _request}
      task_id = AgentSession.session_id(session)

      {path, _buffer, state, ref} = hold_task_reject(ctx, task_id, "held-reject.txt")
      assert AgentSession.status(session) == :stopped
      assert File.read!(path) == "A\nkeep\n"

      spec = %{command: "check result", cwd: ctx.dir, background?: true, timeout_secs: 30}
      assert {:ok, job, _owner} = AgentSession.admit_job(session, spec)
      send(session, {:job_settled, job.id, job.epoch, :completed, 0, %{}})
      assert {:ok, %{notice: :pending}} = AgentSession.job(session, job.id)

      assert {:error, "Not sent: the editor is rejecting this task's changes."} =
               AgentSession.send_prompt(session, "Don't start yet")

      refute_received {:continuation_request, _request}

      :ok = GenServer.stop(session)
      replacement = start_notice_agent(ctx, session_id: task_id)

      assert {:error, "Not sent: the editor is rejecting this task's changes."} =
               AgentSession.send_prompt(replacement, "Still not yet")

      {finished, _effects} = LspEventHandler.handle(state, {:lsp_response, ref, {:ok, []}})

      assert NoticeWorkflow.message(settle_effects(finished, TaskRejectWrite)) ==
               "Rejected 1 change"

      assert File.read!(path) == "a\nlocal keep\n"

      assert :ok = AgentSession.send_prompt(replacement, "Start after reject")
      assert_receive {:continuation_request, request}
      assert Context.user("Start after reject") in request.messages
    end

    test "waits for an actual final write receipt after the Editor can process another call",
         ctx do
      {session, task} = current_task(ctx)
      {pending_path, pending} = paused_reject_file(ctx, "pending.txt", task)

      {origin_path, origin} = file_buffer(ctx, "live-origin.txt", "a\nb\n")

      %{editor: editor} =
        EditorCase.start_editor_with_buffer(origin,
          rendering: :disabled,
          events_registry: ctx.events
        )

      minga_edit(origin, origin_path, {:edit, [{"a", "A"}]}, task)

      Call.replace_state(
        editor,
        &update_in(&1.workspace.buffers, fn buffers ->
          Buffers.add_background(buffers, pending)
        end)
      )

      assert :ok = GenServer.call(editor, {:api_execute_command, :undo_agent_session})
      HandledObserver.await(editor, &PromptUI.open?/1)

      {:prompt, %{prompt_ui: %{generation: generation}}} =
        :sys.get_state(editor).shell_runtime.state.modal

      yes = %Target{
        surface: :command_completion,
        intent: :accept,
        generation: generation,
        item_id: "Yes"
      }

      send(editor, {:minga_input, {:gui_action, yes}})
      assert_receive {:local_save_before_commit, writer, _, ^pending_path}

      hook = HandledObserver.observe(editor)

      try do
        send(editor, {:minga_input, {:key_press, ?i, 0}})
        state = Call.state(editor)
        scheduler = state.effect_scheduler
        assert EffectScheduler.active?(scheduler, TaskRejectWrite)

        # Check both owners: a candidate can be published before the Editor handles it.
        refute Enum.any?(Call.state(scheduler).pending, fn {_id, outcome} ->
                 outcome.request.handler == TaskRejectWrite
               end)

        assert :insert = Call.call(editor, :api_mode)

        refute_received {:handled, ^editor,
                         {:effect_result, _scheduler,
                          %Outcome{request: %{handler: TaskRejectWrite}}}, _state}

        assert %{status: :stopped} = AgentSession.editor_snapshot(session)

        assert {:error, "Not sent: the editor is rejecting this task's changes."} =
                 AgentSession.send_prompt(session, "Do not overtake the write")

        assert File.read!(pending_path) == "P\n"
        assert File.read!(origin_path) == "A\nb\n"
        refute (NoticeWorkflow.message(state) || "") =~ ~r/^Rejected/
        send(writer, :continue_local_save_commit)

        assert_receive {:handled, ^editor,
                        {:effect_result, _scheduler,
                         %Outcome{
                           request: %{handler: TaskRejectWrite},
                           value: {:completed, results}
                         }}, _state}

        assert results == [{pending_path, {:rejected, 1}}, {origin_path, {:rejected, 1}}]
        assert File.read!(pending_path) == "p\n"
        assert File.read!(origin_path) == "a\nb\n"
        assert :ok = AgentSession.send_prompt(session, "Start after the receipt")
      after
        send(writer, :continue_local_save_commit)
        HandledObserver.unobserve(editor, hook)
      end
    end

    for {phase, expected} <- [save: "local P\n", reject: "p\n"] do
      test "reports the lost #{phase} receipt by file after only its Buffer dies", ctx do
        {session, task} = current_task(ctx)
        {pending_path, pending} = paused_reject_file(ctx, "lost-buffer.txt", task)
        {origin_path, origin} = file_buffer(ctx, "kept-origin.txt", "a\n")
        minga_edit(origin, origin_path, {:edit, [{"a", "A"}]}, task)
        if unquote(phase) == :save, do: user_edit(pending, {0, 0}, "local ")
        state = state_with([origin, pending]) |> open_offer() |> activate_task()
        assert_receive {:local_save_before_commit, writer, _, ^pending_path}

        try do
          monitor = Process.monitor(pending)
          Process.exit(pending, :kill)
          assert_receive {:DOWN, ^monitor, :process, ^pending, :killed}
          scheduler = state.effect_scheduler

          assert EffectScheduler.active?(scheduler, TaskRejectWrite)

          refute_received {:effect_result, ^scheduler,
                           %Outcome{request: %{handler: TaskRejectWrite}}}

          assert {:error, "Not sent: the editor is rejecting this task's changes."} =
                   AgentSession.send_prompt(session, "The backend still owns the write")

          assert File.read!(pending_path) == "P\n"
        after
          send(writer, :continue_local_save_commit)
        end

        settled = settle_effects(state, TaskRejectWrite)

        notice =
          "Could not confirm: #{unquote(phase)} in lost-buffer.txt. Inspect the files before retrying."

        assert NoticeWorkflow.message(settled) == notice
        assert messages(settled) =~ notice
        assert File.read!(pending_path) == unquote(expected)
        assert File.read!(origin_path) == "A\n"
        await_halt_cleanup(task)
        assert :ok = AgentSession.send_prompt(session, "The unknown result has settled")
      end
    end

    for {phase, expected} <- [save: "local P\n", reject: "p\n"] do
      test "a confirmed #{phase} still excludes another turn or Reject all after both owners die",
           ctx do
        {session, task} = current_task(ctx)
        {path, buffer} = paused_reject_file(ctx, "lost-editor.txt", task)
        if unquote(phase) == :save, do: user_edit(buffer, {0, 0}, "local ")

        owner = self()
        tasks = start_supervised!({Task.Supervisor, []})
        scheduler = start_supervised!({EffectScheduler, task_supervisor: tasks})

        editor =
          Task.async(fn ->
            :ok = EffectScheduler.attach(scheduler, self())
            state = %{state_with([buffer]) | effect_scheduler: scheduler}
            state |> open_offer() |> activate_task()
            send(owner, :write_scheduled)
            receive do: (:finish -> :ok)
          end)

        assert_receive :write_scheduled
        assert_receive {:local_save_before_commit, writer, _, ^path}
        write_monitor = Process.monitor(writer)

        try do
          assert nil == Task.shutdown(editor, :brutal_kill)
          monitor = Process.monitor(buffer)
          Process.exit(buffer, :kill)
          assert_receive {:DOWN, ^monitor, :process, ^buffer, :killed}
          assert {:error, :busy} = CancellationGate.begin_task_halt(task)

          assert {:error, "Not sent: the editor is rejecting this task's changes."} =
                   AgentSession.send_prompt(session, "An authorized write is still pending")

          assert File.read!(path) == "P\n"
        after
          send(writer, :continue_local_save_commit)
        end

        assert_receive {:DOWN, ^write_monitor, :process, ^writer, :normal}
        assert File.read!(path) == unquote(expected)
        await_halt_cleanup(task)
        assert :ok = AgentSession.send_prompt(session, "Start after the last write")
      end
    end

    test "canceling the last pending save releases the task without a late reject", ctx do
      session = start_slow_agent(ctx)
      assert :ok = AgentSession.send_prompt(session, "Work on this file")
      task_id = AgentSession.session_id(session)
      {path, buffer, state, ref} = hold_task_reject(ctx, task_id, "canceled-reject.txt")

      assert {:error, "Not sent: the editor is rejecting this task's changes."} =
               AgentSession.send_prompt(session, "Wait for the reject")

      assert {:canceled, canceled} = Formatting.cancel_pending_format(state)
      assert :ok = AgentSession.send_prompt(session, "Start after cancellation")

      {_state, _effects} = LspEventHandler.handle(canceled, {:lsp_response, ref, {:ok, []}})
      assert File.read!(path) == "A\nkeep\n"
      assert Buffer.content(buffer) == "A\nlocal keep\n"
    end

    test "an editor exiting mid-format releases its reservation without saving", ctx do
      session = start_slow_agent(ctx)
      assert :ok = AgentSession.send_prompt(session, "Work on this file")
      task_id = AgentSession.session_id(session)
      {path, buffer, prompt} = prepare_task_reject(ctx, task_id, "abandoned-reject.txt")

      owner =
        Task.async(fn ->
          confirm_task(prompt)

          receive do
            :finish -> :ok
          end
        end)

      assert_receive {:format_request, _ref, _caller}

      assert {:error, "Not sent: the editor is rejecting this task's changes."} =
               AgentSession.send_prompt(session, "Wait for the editor")

      assert nil == Task.shutdown(owner, :brutal_kill)
      await_halt_cleanup(task_id)
      assert :ok = AgentSession.send_prompt(session, "Work after the editor exits")
      assert File.read!(path) == "A\nkeep\n"
      assert Buffer.content(buffer) == "A\nlocal keep\n"
    end

    test "refuses with an untracked commit pending both after Stop and after its Session dies",
         ctx do
      session = start_slow_agent(ctx, start_job_owner?: false)
      :ok = AgentSession.send_prompt(session, "Work on this file")
      task = AgentSession.session_id(session)
      {path, origin} = file_buffer(ctx, "offered.txt", "a\n")
      minga_edit(origin, path, {:edit, [{"a", "A"}]}, task)
      prompt = open_offer(state_with([origin]))

      {other_path, other} =
        file_buffer(ctx, "outside-offer.txt", "b\n",
          persistence_file_system: ControllableFileSystem,
          persistence_file_system_options: [controller: self()]
        )

      writer = Task.async(fn -> mutate(other, other_path, {:edit, [{"b", "B"}]}, task) end)
      assert_receive {:local_save_before_commit, committer, _temporary, ^other_path}

      refused =
        try do
          state = confirm_task(prompt)
          assert AgentSession.status(session) == :stopped
          assert NoticeWorkflow.message(state) =~ "Nothing rejected: couldn't confirm"
          assert File.read!(path) == "A\n"
          assert File.read!(other_path) == "b\n"

          prompt = open_offer(state)
          monitor = Process.monitor(session)
          Process.exit(session, :kill)
          assert_receive {:DOWN, ^monitor, :process, ^session, :killed}
          await_cancellation_registry(fn -> CancellationGate.task_sessions(task) == [] end)

          assert {:error, :not_found} =
                   SessionManager.session_for_halt(prompt.agent_connection.session_manager, task)

          state = confirm_task(prompt)
          assert NoticeWorkflow.message(state) =~ "Nothing rejected: couldn't confirm"
          assert File.read!(path) == "A\n"
          assert File.read!(other_path) == "b\n"
          state
        after
          send(committer, :continue_local_save_commit)
        end

      assert {:ok, _receipt} = Task.await(writer, wait_timeout())
      assert File.read!(other_path) == "B\n"
      state = refused |> open_offer() |> confirm_task()
      assert NoticeWorkflow.message(state) == "Rejected 1 change"
      assert File.read!(path) == "a\n"
    end

    test "rejects normally when the cached turn has already stopped", ctx do
      session = start_slow_agent(ctx)
      assert :ok = AgentSession.send_prompt(session, "work")
      assert {task_id, _req_id} = turn = AgentSession.editor_snapshot(session).stop_target

      {path, buffer} = file_buffer(ctx, "already-stopped.txt", "a\n")
      minga_edit(buffer, path, {:edit, [{"a", "A"}]}, task_id)
      prompt = state_with([buffer]) |> cache_turn(session, turn) |> open_offer()

      assert :ok = AgentSession.stop_turn(session, turn)
      state = confirm_task(prompt)

      assert AgentSession.status(session) == :stopped
      assert NoticeWorkflow.message(state) == "Rejected 1 change"
      assert {:error, :stopped} = mutate(buffer, path, {:edit, [{"a", "LATE"}]}, task_id)
      assert File.read!(path) == "a\n"
    end

    test "on clean buffers halts a running session with no cached stop target", ctx do
      session = start_slow_agent(ctx)
      assert :ok = AgentSession.send_prompt(session, "work")
      task_id = AgentSession.session_id(session)
      {path, buffer} = file_buffer(ctx, "clean-unobserved.txt", "a\n")
      minga_edit(buffer, path, {:edit, [{"a", "A"}]}, task_id)
      refute Buffer.dirty?(buffer)

      state = state_with([buffer])
      assert :error = Tasks.fetch(state.agent_connection.tasks, session)

      prompt = open_offer(state)
      state = confirm_task(prompt)
      assert AgentSession.status(session) == :stopped
      assert File.read!(path) == "a\n"
      assert NoticeWorkflow.message(state) == "Rejected 1 change"
      assert {:error, :stopped} = mutate(buffer, path, {:edit, [{"a", "LATE"}]}, task_id)
      assert File.read!(path) == "a\n"
    end
  end

  defp await_halt_cleanup(task),
    do: await_cancellation_registry(fn -> not CancellationGate.task_halt_reserved?(task) end)

  defp await_cancellation_registry(ready?) do
    # A process DOWN does not order the Registry's removal of its registrations.
    key = make_ref()
    {:ok, partition} = Registry.register(CancellationGate.Registry, key, nil)
    Registry.unregister(CancellationGate.Registry, key)
    HandledObserver.await_any([partition], ready?)
  end

  defp current_task(ctx) do
    session = start_slow_agent(ctx)
    assert :ok = AgentSession.send_prompt(session, "Work on these files")
    {session, AgentSession.session_id(session)}
  end

  defp paused_reject_file(ctx, name, task) do
    {path, buffer} =
      file_buffer(ctx, name, "p\n",
        persistence_file_system: ControllableFileSystem,
        persistence_file_system_options: [controller: self()]
      )

    initial = Task.async(fn -> mutate(buffer, path, {:edit, [{"p", "P"}]}, task) end)
    assert_receive {:local_save_before_commit, writer, _, ^path}
    send(writer, :continue_local_save_commit)
    assert {:ok, _receipt} = Task.await(initial, wait_timeout())
    {path, buffer}
  end

  defp complete_turn(provider, request, answer) do
    messages = Enum.concat(request.messages, [answer])
    assert :ok = SessionContinuationProvider.complete(provider, request, messages)
  end

  defp hold_task_reject(ctx, task_id, name) do
    {path, buffer, prompt} = prepare_task_reject(ctx, task_id, name)
    state = confirm_task(prompt)
    assert_receive {:format_request, ref, _caller}
    {path, buffer, state, ref}
  end

  defp prepare_task_reject(ctx, task_id, name) do
    {path, buffer} = file_buffer(ctx, name, "a\nkeep\n")
    minga_edit(buffer, path, {:edit, [{"a\n", "A\n"}]}, task_id)
    user_edit(buffer, {1, 0}, "local ")
    assert {:ok, true} = BufferProcess.set_option(buffer, :format_on_save, true)
    Minga.LSP.SyncServer.put_clients(buffer, [fake_formatting_client(self())])
    on_exit(fn -> Minga.LSP.SyncServer.remove_buffer(buffer) end)

    {path, buffer, open_offer(state_with([buffer]))}
  end

  defp start_notice_agent(ctx, opts \\ []) do
    start_agent(
      ctx,
      SessionContinuationProvider,
      Keyword.put(opts, :provider_opts, test_pid: self())
    )
  end

  defp start_slow_agent(ctx, opts \\ []),
    do: start_agent(ctx, Minga.Test.SessionSlowMockProvider, opts)

  defp start_agent(ctx, provider, opts) do
    defaults = [
      workdir: ctx.dir,
      provider: provider,
      persist?: false,
      hooks_enabled?: false,
      session_start_hook_enabled?: false,
      recover_interrupted_work?: false
    ]

    start_supervised!({AgentSession, Keyword.merge(defaults, opts)},
      id: make_ref(),
      restart: :temporary
    )
  end

  defp cache_turn(state, session, {task_id, _} = turn) do
    connection =
      state.agent_connection
      |> AgentConnection.follow_task(session, 0, session_id: task_id)
      |> AgentConnection.observe_task_event(session, {:stop_target_changed, turn}, 0)

    %{state | agent_connection: connection}
  end

  defp fake_formatting_client(parent) do
    client =
      start_supervised!(
        {Task,
         fn ->
           Minga.LSP.Client.Metadata.publish(%{"documentFormattingProvider" => true}, :utf16)
           send(parent, {:fake_formatting_client_ready, self()})
           fake_formatting_loop(parent)
         end},
        id: {:fake_formatting_client, make_ref()}
      )

    receive do
      {:fake_formatting_client_ready, ^client} -> client
    end
  end

  defp fake_formatting_loop(parent) do
    receive do
      {:"$gen_call", from, :capabilities} ->
        GenServer.reply(from, %{"documentFormattingProvider" => true})
        fake_formatting_loop(parent)

      {:"$gen_call", from, :encoding} ->
        GenServer.reply(from, :utf16)
        fake_formatting_loop(parent)

      {:"$gen_call", from, :sync_kind} ->
        GenServer.reply(from, :full)
        fake_formatting_loop(parent)

      {:"$gen_cast", {:cancel_request, ref}} ->
        send(parent, {:cancel_request, ref})
        fake_formatting_loop(parent)

      {:"$gen_cast",
       {:request_document_async, _uri, _buffer, _snapshot, "textDocument/formatting", _params,
        caller, ref}} ->
        send(parent, {:format_request, ref, caller})
        fake_formatting_loop(parent)

      {:"$gen_call", from,
       {:request_document, uri, buffer, snapshot, "textDocument/formatting", _params, _caller,
        ref}} ->
        context = %Minga.LSP.DocumentContext{
          client: self(),
          buffer: buffer,
          uri: uri,
          buffer_file_path: snapshot.file_path,
          buffer_revision: snapshot.version,
          buffer_sequence: snapshot.sequence,
          lsp_version: snapshot.sequence + 1,
          encoding: :utf16
        }

        send(parent, {:format_request, ref, self()})
        GenServer.reply(from, {:ok, ref, context})
        fake_formatting_loop(parent)
    end
  end

  defp file_buffer(ctx, name, content, opts \\ []) do
    path = Path.join(ctx.dir, name)
    File.write!(path, content)
    opts = [file_path: path, events_registry: ctx.events] ++ Keyword.put_new(opts, :swap_dir, nil)

    buffer =
      start_supervised!({BufferProcess, opts}, id: {:buffer, name}, restart: :temporary)

    {:ok, 0} = BufferProcess.set_option(buffer, :auto_save_delay_ms, 0)
    {path, buffer}
  end

  defp state_with([active | _rest] = buffers) do
    state = command_state(active)
    list = Enum.reduce(buffers, %Buffers{}, &Buffers.add(&2, &1))
    list = %{list | active: active}
    put_in(state.workspace.buffers, list)
  end

  defp start_index(ctx) do
    assert {:ok, index} =
             ReviewIndex.ensure_started(ctx.dir,
               events_registry: ctx.events,
               swap_opts: [swap_dir: ctx.swap_dir]
             )

    Call.state(index)

    on_exit(fn ->
      DynamicSupervisor.terminate_child(Minga.Session.ReviewIndex.Supervisor, index)
    end)
  end

  defp start_offer(%{effect_scheduler: nil} = state) do
    tasks = start_supervised!({Task.Supervisor, []})
    scheduler = start_supervised!({EffectScheduler, task_supervisor: tasks})
    :ok = EffectScheduler.attach(scheduler, self())
    start_offer(%{state | effect_scheduler: scheduler})
  end

  defp start_offer(state), do: Editing.execute(state, :undo_agent_session)

  defp claim_offer(%{effect_scheduler: scheduler}) do
    assert_receive {:effect_result, ^scheduler,
                    %Outcome{request: %{handler: RejectWorkflow}, value: {:completed, _}} =
                      outcome}

    assert :ok = EffectScheduler.claim(scheduler, outcome)
    outcome
  end

  defp open_offer(state) do
    state = start_offer(state)
    {prompt, applied} = RejectWorkflow.apply(state, claim_offer(state))
    :ok = EffectScheduler.finalize(state.effect_scheduler, applied)
    prompt
  end

  defp minga_edit(buffer, path, operation, task) do
    assert {:ok, _receipt} = mutate(buffer, path, operation, task)
  end

  defp mutate(buffer, path, operation, task) do
    {content, version} = Buffer.content_with_version(buffer)
    expected = FileMutation.revision(content, version, {:buffer, path})
    source = EditSource.minga(task, "step-#{System.unique_integer([:positive])}")
    BufferProcess.conditional_mutate(buffer, expected, operation, {:buffer, path}, source)
  end

  defp user_edit(buffer, position, text) do
    {:ok, _version} =
      BufferProcess.replace_byte_range_if_version(
        buffer,
        BufferProcess.version(buffer),
        position,
        0,
        text,
        EditSource.user()
      )
  end

  # The parked request is the buffer's own state; polling it is the barrier for the caller's asynchronous call.
  defp await_parked(buffer) do
    HandledObserver.await(buffer, &(not Minga.Buffer.State.MingaWaits.empty?(&1.minga_waits)))
    :ok
  end

  defp label(%{shell_runtime: %{state: %{modal: {:prompt, %{prompt_ui: %{label: label}}}}}}),
    do: label

  defp confirm(
         %{
           shell_runtime: %{
             state: %{
               modal: {:prompt, %{prompt_ui: %{kind: :review_confirm, generation: generation}}}
             }
           }
         } = state
       ),
       do: PromptUI.activate(state, generation, "Yes")

  defp confirm(state) do
    {state, nil} = PromptUI.handle_key(state, ?y, 0)
    state
  end

  defp confirm_task(state), do: state |> activate_task() |> settle_effects(TaskRejectWrite)

  defp activate_task(%{shell_runtime: %{state: %{modal: {:prompt, %{prompt_ui: ui}}}}} = state),
    do: PromptUI.activate(state, ui.generation, "Yes")

  defp messages(state),
    do: state.render.message_store.rows |> :gb_trees.values() |> Enum.map_join("\n", & &1.text)

  describe "RejectTask vocabulary" do
    test "task_label/1 and presentation/4 use agent terminology" do
      alias MingaEditor.UI.Prompt.RejectTask

      assert RejectTask.task_label({:minga, :untasked}) == "Minga's edits without an agent"
      assert RejectTask.task_label({:minga, "agent-123"}) == "agent agent-123"
      assert RejectTask.task_label(:multiple_tasks) == "the selected agents"

      assert [label: "Reject all 1 change from Minga (no agent)? Your edits stay."] =
               RejectTask.presentation({:minga, :untasked}, nil, %{changes: 1, files: 0}, 0)
    end
  end

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
