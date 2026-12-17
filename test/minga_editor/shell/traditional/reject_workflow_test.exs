defmodule MingaEditor.Shell.Traditional.RejectWorkflowTest do
  @moduledoc """
  `SPC a d` and `SPC a u` restore the file on disk, asking to save unsaved edits first, and `SPC a u` covers every file the task edited (ADR-0012, decision 6).
  """

  use ExUnit.Case, async: true

  import MingaEditor.CommandStateHelpers

  alias Minga.Buffer
  alias Minga.Buffer.EditSource
  alias Minga.Buffer.FileMutation
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Events
  alias Minga.Session.{ReviewIndex, Swap}
  alias Minga.Test.Call
  alias Minga.Test.HandledObserver
  alias MingaAgent.Session, as: AgentSession
  alias MingaAgent.SessionStore
  alias MingaEditor.Agent.Tasks
  alias MingaEditor.Commands.Editing
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Handlers.LspEventHandler
  alias MingaEditor.PromptUI
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.RejectWorkflow
  alias MingaEditor.State.AgentConnection
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.{FileTree, Interaction, Session}
  alias MingaEditor.UI.Prompt.RejectTask

  @moduletag :tmp_dir
  @moduletag capture_log: true

  setup %{tmp_dir: dir} do
    events = :"reject_workflow_events_#{System.unique_integer([:positive])}"
    start_supervised!({Events, name: events})
    %{dir: dir, swap_dir: Path.join(dir, "swap"), events: events}
  end

  describe "SPC a d" do
    test "in a clean buffer rejects at once and restores the file", ctx do
      {path, buffer} = file_buffer(ctx, "one.txt", "one\ntwo\n")
      minga_edit(buffer, path, {:edit, [{"two", "TWO"}]}, "task")
      Buffer.move_to(buffer, {1, 0})

      state = Editing.execute(command_state(buffer), :reject_minga_change)

      refute PromptUI.open?(state)
      assert File.read!(path) == "one\ntwo\n"
      assert NoticeWorkflow.message(state) == "Rejected 1 Minga change"
    end

    test "with unsaved edits asks to save, then saves and rejects, so the file holds both", ctx do
      {path, buffer} = file_buffer(ctx, "one.txt", "one\ntwo\n")
      minga_edit(buffer, path, {:edit, [{"two", "TWO"}]}, "task")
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
      minga_edit(buffer, path, {:edit, [{"two", "TWO"}]}, "task")
      user_edit(buffer, {0, 0}, "> ")

      waiting = Task.async(fn -> mutate(buffer, path, {:edit, [{"one", "ONE"}]}, "task") end)
      await_parked(buffer)
      Buffer.move_to(buffer, {1, 0})

      Editing.execute(command_state(buffer), :reject_minga_change) |> confirm()

      assert {:error, :stopped_while_waiting} = Task.await(waiting, wait_timeout())
      assert File.read!(path) == "> one\ntwo\n"
    end

    test "a save that stops at its own prompt stops the reject", ctx do
      {path, buffer} = file_buffer(ctx, "one.txt", "one\ntwo\n")
      minga_edit(buffer, path, {:edit, [{"two", "TWO"}]}, "task")
      user_edit(buffer, {0, 0}, "> ")
      File.write!(path, "changed outside\n")
      Buffer.move_to(buffer, {1, 0})

      state = Editing.execute(command_state(buffer), :reject_minga_change) |> confirm()

      assert File.read!(path) == "changed outside\n"
      assert NoticeWorkflow.message(state) =~ "File changed on disk"

      assert messages(state) =~
               "Nothing rejected: one.txt was not saved: the file changed on disk."

      assert {:ok, _target, {:minga, "task"}, 1} = Buffer.prepare_review(buffer, :latest)
    end

    test "y blocks parked auto-save retries and clean-after-autosave edits during async format_on_save before save_task_reject arrives",
         ctx do
      {path, buffer} = file_buffer(ctx, "one.txt", "one\ntwo\n")
      minga_edit(buffer, path, {:edit, [{"two", "TWO"}]}, "task")
      user_edit(buffer, {0, 0}, "> ")

      # Arm a debounced auto-save and park a task edit behind the user's unsaved edit.
      {:ok, 500} = BufferProcess.set_option(buffer, :auto_save_delay_ms, 500)
      token = :sys.get_state(buffer, :infinity).auto_save_token
      assert is_reference(token)

      waiting = Task.async(fn -> mutate(buffer, path, {:edit, [{"one", "ONE"}]}, "task") end)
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
      # Both the parked wait and any subsequent clean-buffer edit from "task" must be stopped.
      send(buffer, {:auto_save, token})
      assert {:error, :stopped_while_waiting} = Task.await(waiting, wait_timeout())
      refute Buffer.dirty?(buffer)

      assert {:error, :stopped} = mutate(buffer, path, {:edit, [{"one", "ONE"}]}, "task")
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
      minga_edit(first, first_path, {:edit, [{"a", "A"}]}, "task")
      minga_edit(second, second_path, {:edit, [{"b", "B"}]}, "task")
      minga_edit(third, third_path, {:edit, [{"c", "C"}]}, "other")

      prompt = open_offer(state_with([first, second, third]))
      assert label(prompt) =~ "Reject all 2 changes in 2 files"
      state = confirm_task(prompt)

      assert File.read!(first_path) == "a\n"
      assert File.read!(second_path) == "b\n"
      assert File.read!(third_path) == "C\n"
      assert NoticeWorkflow.message(state) == "Rejected agent task in 2 files"
    end

    test "a named task's full title and scope match the rejected bytes, not another followed task",
         ctx do
      title = "Clarify the plan limit message and explain when it resets"
      {first_path, first} = file_buffer(ctx, "first.txt", "a\nhuman\n")
      {second_path, second} = file_buffer(ctx, "second.txt", "b\n")
      minga_edit(first, first_path, {:edit, [{"a\n", "A\n"}]}, "task")
      minga_edit(second, second_path, {:edit, [{"b", "B"}]}, "task")
      user_edit(first, {1, 0}, "local ")
      :ok = Buffer.save(first)

      state = state_with([first, second])

      connection =
        state.agent_connection
        |> AgentConnection.follow_task(first, 0, session_id: "task", title: title)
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
      minga_edit(buffer, path, {:edit, [{"before", "after"}]}, "task")
      state = state_with([buffer])

      connection =
        AgentConnection.follow_task(state.agent_connection, buffer, 0,
          session_id: "task",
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
        {first_path, first} = file_buffer(ctx, "first.txt", "a\n")
        {closed_path, closed} = file_buffer(ctx, "closed.txt", "b\n")
        minga_edit(first, first_path, {:edit, [{"a", "A"}]}, "task")
        minga_edit(closed, closed_path, {:edit, [{"b", "B"}]}, "task")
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
      minga_edit(buffer, path, {:edit, [{"a", "A"}]}, "task")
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
      minga_edit(buffer, path, {:edit, [{"a", "A"}]}, "task")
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
      {first_path, first} = file_buffer(ctx, "first.txt", "a\n")
      {other_path, other} = file_buffer(ctx, "other.txt", "b\nc\n")
      {late_path, late} = file_buffer(ctx, "late.txt", "z\n")
      minga_edit(first, first_path, {:edit, [{"a", "A"}]}, "task")
      minga_edit(other, other_path, {:edit, [{"b", "B"}]}, "task")
      options = [events_registry: ctx.events, swap_opts: [swap_dir: ctx.swap_dir]]
      start_index(ctx)

      state = state_with([first, other])
      state = update_in(state.workspace.file_tree, &FileTree.set_project_root(&1, ctx.dir))
      state = put_in(state.extension_surfaces.events_registry, ctx.events)
      prompt = open_offer(%{state | session: Session.new(swap_dir: ctx.swap_dir)})
      assert label(prompt) =~ "Reject all 2 changes in 2 files"

      minga_edit(other, other_path, {:edit, [{"c", "C"}]}, "task")
      minga_edit(late, late_path, {:edit, [{"z", "Z"}]}, "task")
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
      minga_edit(first, first_path, {:edit, [{"a", "A"}]}, "task")
      minga_edit(second, second_path, {:edit, [{"b", "B"}]}, "task")
      user_edit(second, {0, 0}, "offered ")
      prompt = open_offer(state_with([first, second]))

      assert label(prompt) ==
               "Save 1 file, then reject 2 changes in 2 files from agent task? Your edits stay."

      user_edit(second, {0, 0}, "new ")
      confirm_task(prompt)
      assert File.read!(first_path) == "A\n"
      assert File.read!(second_path) == "B\n"
      assert Buffer.content(second) == "new offered B\n"
    end

    test "with unsaved files asks to save them, saves, then rejects", ctx do
      {first_path, first} = file_buffer(ctx, "first.txt", "a\n")
      {second_path, second} = file_buffer(ctx, "second.txt", "b\n")
      minga_edit(first, first_path, {:edit, [{"a", "A"}]}, "task")
      minga_edit(second, second_path, {:edit, [{"b", "B"}]}, "task")
      user_edit(first, {0, 0}, "1 ")
      user_edit(second, {0, 0}, "2 ")

      prompt = open_offer(state_with([first, second]))

      assert label(prompt) ==
               "Save 2 files, then reject 2 changes in 2 files from agent task? Your edits stay."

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
      assert NoticeWorkflow.message(state) == "Rejected agent task in 2 files"
    end

    test "a file that fails is named in *Messages*, the rest stay rejected, and pressing it again finishes",
         ctx do
      {first_path, first} = file_buffer(ctx, "first.txt", "a\n")
      {second_path, second} = file_buffer(ctx, "second.txt", "b\n")
      minga_edit(first, first_path, {:edit, [{"a", "A"}]}, "task")
      minga_edit(second, second_path, {:edit, [{"b", "B"}]}, "task")
      user_edit(second, {0, 0}, "2 ")
      File.write!(second_path, "changed outside\n")

      state = state_with([first, second]) |> open_offer() |> confirm_task()

      # The second file's save stopped at its prompt, so the first file, where SPC a u was pressed, keeps the task.
      assert File.read!(first_path) == "A\n"
      assert File.read!(second_path) == "changed outside\n"
      assert NoticeWorkflow.message(state) == "Nothing rejected. See *Messages*."

      assert messages(state) =~
               "Did not reject agent task in first.txt (kept until the other files are rejected; " <>
                 "run SPC a u here again), second.txt (was not saved: the file changed on disk)."

      # Once the outside change is taken in, pressing it again finishes the task.
      :ok = Buffer.reload(second)
      minga_edit(second, second_path, {:edit, [{"changed", "CHANGED"}]}, "task")
      state = state |> open_offer() |> confirm_task()
      assert File.read!(first_path) == "a\n"
      assert File.read!(second_path) == "changed outside\n"
      assert NoticeWorkflow.message(state) == "Rejected agent task in 2 files"
    end

    test "on clean buffers still stops a running task and waits for halt before rejecting", ctx do
      session =
        start_supervised!(
          {AgentSession,
           workdir: ctx.dir,
           provider: Minga.Test.SessionSlowMockProvider,
           persist?: false,
           hooks_enabled?: false,
           session_start_hook_enabled?: false,
           recover_interrupted_work?: false},
          id: make_ref(),
          restart: :temporary
        )

      assert :ok = AgentSession.send_prompt(session, "work")
      task_id = AgentSession.session_id(session)
      snapshot = AgentSession.editor_snapshot(session)
      assert {^task_id, _req_id} = snapshot.stop_target

      {path, buffer} = file_buffer(ctx, "clean.txt", "a\n")
      minga_edit(buffer, path, {:edit, [{"a", "A"}]}, task_id)
      refute Buffer.dirty?(buffer)

      state = state_with([buffer])

      connection =
        state.agent_connection
        |> AgentConnection.follow_task(session, 0, session_id: task_id)
        |> AgentConnection.observe_task_event(
          session,
          {:stop_target_changed, snapshot.stop_target},
          0
        )

      prompt = open_offer(%{state | agent_connection: connection})
      assert label(prompt) =~ "Reject all 1 change in 1 file"

      state = confirm_task(prompt)
      assert AgentSession.status(session) == :stopped
      assert File.read!(path) == "a\n"
      assert NoticeWorkflow.message(state) == "Rejected 1 change"
      assert {:error, :stopped} = mutate(buffer, path, {:edit, [{"a", "LATE"}]}, task_id)
      assert File.read!(path) == "a\n"
    end

    test "on clean buffers halts running session even when Tasks.stoppable_task has no stop_target yet",
         ctx do
      session =
        start_supervised!(
          {AgentSession,
           workdir: ctx.dir,
           provider: Minga.Test.SessionSlowMockProvider,
           persist?: false,
           hooks_enabled?: false,
           session_start_hook_enabled?: false,
           recover_interrupted_work?: false},
          id: make_ref(),
          restart: :temporary
        )

      assert :ok = AgentSession.send_prompt(session, "work")
      task_id = AgentSession.session_id(session)
      {path, buffer} = file_buffer(ctx, "clean-unobserved.txt", "a\n")
      minga_edit(buffer, path, {:edit, [{"a", "A"}]}, task_id)
      refute Buffer.dirty?(buffer)

      state = state_with([buffer])
      assert nil == Tasks.stoppable_task(state.agent_connection.tasks, task_id)

      prompt = open_offer(state)
      state = confirm_task(prompt)
      assert AgentSession.status(session) == :stopped
      assert File.read!(path) == "a\n"
      assert NoticeWorkflow.message(state) == "Rejected 1 change"
      assert {:error, :stopped} = mutate(buffer, path, {:edit, [{"a", "LATE"}]}, task_id)
      assert File.read!(path) == "a\n"
    end

    test "on clean buffers stops the task's newer turn when the editor still holds the older turn's stop target",
         ctx do
      session =
        start_supervised!(
          {AgentSession,
           workdir: ctx.dir,
           provider: Minga.Test.SessionSlowMockProvider,
           persist?: false,
           hooks_enabled?: false,
           session_start_hook_enabled?: false,
           recover_interrupted_work?: false},
          id: make_ref(),
          restart: :temporary
        )

      assert :ok = AgentSession.send_prompt(session, "work")
      task_id = AgentSession.session_id(session)
      %{stop_target: {^task_id, _} = first} = AgentSession.editor_snapshot(session)

      {path, buffer} = file_buffer(ctx, "clean-stale-target.txt", "a\n")
      minga_edit(buffer, path, {:edit, [{"a", "A"}]}, task_id)
      refute Buffer.dirty?(buffer)

      state = state_with([buffer])

      connection =
        state.agent_connection
        |> AgentConnection.follow_task(session, 0, session_id: task_id)
        |> AgentConnection.observe_task_event(session, {:stop_target_changed, first}, 0)

      prompt = open_offer(%{state | agent_connection: connection})

      # The first turn ends and the same task starts another one. The editor has not yet handled the
      # Session's `:stop_target_changed` broadcasts, so its cached stop target is still the first turn.
      assert :ok = AgentSession.stop_turn(session, first)
      assert :ok = AgentSession.send_prompt(session, "more work")
      assert %{stop_target: {^task_id, _} = second} = AgentSession.editor_snapshot(session)
      refute second == first

      state = confirm_task(prompt)

      assert NoticeWorkflow.message(state) == "Rejected 1 change"
      assert {:error, :stopped} = mutate(buffer, path, {:edit, [{"a", "LATE"}]}, task_id)
      assert File.read!(path) == "a\n"
      assert AgentSession.status(session) == :stopped
    end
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

  defp file_buffer(ctx, name, content) do
    path = Path.join(ctx.dir, name)
    File.write!(path, content)

    buffer =
      start_supervised!(
        {BufferProcess, file_path: path, swap_dir: ctx.swap_dir, events_registry: ctx.events},
        id: {:buffer, name},
        restart: :temporary
      )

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

  defp confirm_task(%{shell_runtime: %{state: %{modal: {:prompt, %{prompt_ui: ui}}}}} = state),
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
