defmodule MingaEditor.Agent.ProjectMoveLiveEditorTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  import Minga.Test.ProjectMoveSessionGate, only: [blocking_session_loop: 3]

  alias Minga.Test.Call
  alias Minga.Test.SessionCase
  alias Minga.Test.SessionSlowMockProvider
  alias Minga.Test.TempDir
  alias MingaAgent.Event
  alias MingaAgent.EventLog
  alias MingaAgent.Session
  alias MingaAgent.Session.ProviderLifecycle
  alias MingaAgent.Test.NullEventLogBackend
  alias MingaEditor.Agent.ProjectMove
  alias MingaEditor.Agent.SessionEventWorkflow
  alias MingaEditor.Agent.SlashCommand
  alias MingaEditor.Agent.UIState
  alias MingaEditor.AgentLifecycle
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.Workflow
  alias MingaEditor.State.Conversation
  alias MingaEditor.State.Conversations

  defmodule RestartGateProvider do
    @moduledoc false
    @behaviour MingaAgent.Provider

    @impl MingaAgent.Provider
    def start_link(opts) do
      if hook = Keyword.get(opts, :on_start), do: hook.(opts)
      SessionSlowMockProvider.start_link(opts)
    end

    @impl MingaAgent.Provider
    defdelegate send_prompt(pid, request), to: SessionSlowMockProvider

    @impl MingaAgent.Provider
    defdelegate continue(pid, request), to: SessionSlowMockProvider

    @impl MingaAgent.Provider
    defdelegate abort(pid, request_id), to: SessionSlowMockProvider

    @impl MingaAgent.Provider
    defdelegate new_session(pid), to: SessionSlowMockProvider

    @impl MingaAgent.Provider
    defdelegate get_state(pid), to: SessionSlowMockProvider

    @impl MingaAgent.Provider
    defdelegate set_model(pid, model), to: SessionSlowMockProvider

    @impl MingaAgent.Provider
    defdelegate get_available_models(pid), to: SessionSlowMockProvider

    @impl MingaAgent.Provider
    def set_thinking_level(_pid, _level), do: :ok

    @impl MingaAgent.Provider
    def cycle_thinking_level(_pid), do: {:ok, %{"level" => "high"}}
  end

  setup do
    dir = TempDir.create!()

    journal =
      start_supervised!(
        {EventLog,
         name: nil,
         db_dir: dir,
         retention_sweep?: false,
         health_check: :none,
         store_backend: NullEventLogBackend}
      )

    {:ok, dir: dir, journal: journal}
  end

  test "editor keeps processing input including tool-row toggle, g p pin, thinking selection, and /plan /exec while review validation scan is held open",
       %{dir: dir, journal: journal} = ctx do
    canon_source = project_dir!(dir, "live-source")
    canon_target = project_dir!(dir, "live-target")
    ctx = start_move_editor(ctx, canon_source)

    session_id = "session-live-editor-#{System.unique_integer([:positive])}"
    test_pid = self()
    hold_scan = :atomics.new(1, [])
    on_start = gate_provider_start(canon_target)

    session =
      start_supervised!(
        {Session,
         session_id: session_id,
         provider: RestartGateProvider,
         persist?: false,
         hooks_enabled?: false,
         event_log_server: journal,
         recover_interrupted_work?: false,
         model_name: "anthropic/claude-sonnet-4",
         credentials_snapshot_fn: fn -> MingaAgent.Credentials.Snapshot.new(%{}, nil) end,
         provider_opts: [
           working_folder: {:project, canon_source},
           project_root: canon_source,
           on_start: on_start
         ]},
        id: {:live_session, System.unique_integer([:positive])}
      )

    # Record a collapsed tool call in the session before moving so toggling and pinning mutate it.
    :ok = Session.subscribe(session)
    assert :ok = Session.send_prompt(session, "run tool")
    provider_pid = ProviderLifecycle.pid(Call.state(session).provider)
    _ = Call.state(provider_pid)

    SessionCase.send_provider_event(
      session,
      %Event.ToolStart{tool_call_id: "tc-live", name: "bash", args: %{}}
    )

    SessionCase.send_provider_event(
      session,
      %Event.ToolEnd{tool_call_id: "tc-live", name: "bash", outcome: :complete, result: "ok"}
    )

    SessionSlowMockProvider.proceed(provider_pid)
    assert_receive {:agent_event, ^session, {:status_changed, :idle}}
    :ok = Session.unsubscribe(session)

    {tool_id, {:tool_call, tc_before}} =
      session
      |> Session.messages_with_ids()
      |> Enum.find(fn {_id, msg} -> match?({:tool_call, _}, msg) end)

    assert tc_before.collapsed == true

    # Register a shim buffer in source so Session's before_commit validation scan blocks on it.
    shim_path = Path.join(canon_source, "held_scan.ex")

    shim_buf =
      start_supervised!(
        {Task, fn -> held_scan_buffer_loop(shim_path, hold_scan, test_pid) end},
        id: {:held_scan_buf, System.unique_integer([:positive])}
      )

    assert_receive {:shim_registered, ^shim_buf}

    editor = ctx.editor

    snapshot = Session.editor_snapshot(session)

    :sys.replace_state(editor, fn state ->
      entry =
        Conversation.new(session_id, state.workspace.agent_ui)
        |> Conversation.attach(session)

      configured =
        state
        |> Conversations.open(entry)
        |> Conversations.open_in_split(session_id)
        |> SessionEventWorkflow.connection_changed(session, snapshot.connection)
        |> AgentLifecycle.sync_transcript()

      ui =
        configured.workspace.agent_ui
        |> UIState.focus_transcript_item({tool_id, nil})

      configured =
        configured
        |> Workflow.install_agent_ui(ui)
        |> Map.update!(:workspace, &SessionState.set_keymap_scope(&1, :agent))

      ProjectMove.submit_target(configured, canon_target)
    end)

    assert_receive {:provider_restarting, gate_pid}
    :atomics.put(hold_scan, 1, 1)
    send(gate_pid, :proceed_restart)

    assert_receive {:validation_scan_held, ^shim_buf}

    # While Session is blocked waiting on the held validation scan, tool-row toggle, g p pin,
    # thinking selection, and subsequent editor input must all run without stalling MingaEditor.
    :erlang.trace(session, true, [:receive])

    initial_tree_visibility = Call.state(editor).workspace.file_tree.visibility

    try do
      send(editor, {:minga_input, {:gui_action, {:agent_tool_toggle, tool_id}}})

      assert_receive {:trace, ^session, :receive,
                      {:"$gen_cast", {:toggle_tool_collapse, ^tool_id}}}

      _ = send_keys_sync(ctx, "gp")

      assert_receive {:trace, ^session, :receive, {:"$gen_cast", {:toggle_pin, pinned_id}}}
      assert is_integer(pinned_id) and pinned_id > 0

      send_gui_action_sync(ctx, {:execute_command, "agent_thinking_high"})

      assert_receive {:trace, ^session, :receive,
                      {:"$gen_cast", {:set_thinking_level, "high", ^editor}}}

      _ = send_keys_sync(ctx, "i/plan <CR>")

      assert_receive {:trace, ^session, :receive, {:"$gen_cast", :enter_plan}}

      _ = send_keys_sync(ctx, "/exec <CR>")

      assert_receive {:trace, ^session, :receive, {:"$gen_cast", :enter_exec}}

      _ = send_keys_sync(ctx, "/compact <CR>")

      assert_receive {:trace, ^session, :receive, {:"$gen_cast", {:compact, nil, ^editor}}}

      _ = send_keys_sync(ctx, "/context <CR>")

      assert_receive {:trace, ^session, :receive,
                      {:"$gen_cast", {:context_usage, ^editor, _opts}}}

      _ = send_keys_sync(ctx, "/continue <CR>")

      assert Call.state(editor).shell_runtime.state.notice.message ==
               "Wait for the project move to finish before running this command."

      _ = send_keys_sync(ctx, "<Esc>")

      send_gui_action_sync(ctx, {:execute_command, "agent_dequeue"})

      assert_receive {:trace, ^session, :receive,
                      {:"$gen_cast",
                       {:recall_volatile_queue, ^editor, _conv, ^session_id, [announce?: true]}}}

      send(editor, {:agent_event, session, {:error, "simulated error"}})
      _ = Call.state(editor)

      assert_receive {:trace, ^session, :receive,
                      {:"$gen_cast", {:recall_volatile_queue, ^editor, _conv, ^session_id}}}

      _ = send_keys_sync(ctx, "<C-c>")

      assert Call.state(editor).shell_runtime.state.notice.message ==
               "Wait for the project move to finish before restarting the agent provider."

      refute_receive {:trace, ^session, :receive, {:"$gen_call", _, :restart_provider}}, 0
    after
      :erlang.trace(session, false, [:receive])
    end

    # Prove the editor GenServer still processes another input while the scan stays held.
    send_gui_action_sync(ctx, {:toggle_panel, 0})
    assert Call.state(editor).workspace.file_tree.visibility != initial_tree_visibility

    # Release the held validation scan and verify move, toggle collapse, pin, thinking level,
    # and async /context and /compact results all complete.
    :erlang.trace(editor, true, [:receive])

    try do
      send(shim_buf, :proceed_scan)

      assert_receive {:trace, ^editor, :receive,
                      {:project_move_event,
                       {:moved, _, ^session_id, ^canon_target, :prompt, result}}}

      assert result == {:ok, canon_target, false, false}

      assert_receive {:trace, ^editor, :receive,
                      {:agent_event, ^session, {:thinking_level_result, {:set, "high", :ok}}}}

      assert_receive {:trace, ^editor, :receive,
                      {:agent_event, ^session, {:context_usage_report, _usage}}}

      assert_receive {:trace, ^editor, :receive,
                      {:agent_event, ^session, {:compact_error, _reason}}}

      assert_receive {:trace, ^editor, :receive,
                      {:volatile_queue_recalled, ^session, _conv, ^session_id, [],
                       [announce?: true]}}

      assert_receive {:trace, ^editor, :receive,
                      {:volatile_queue_recalled, ^session, _conv, ^session_id, []}}
    after
      :erlang.trace(editor, false, [:receive])
    end

    _ = Call.state(session)
    editor_state = Call.state(editor)

    assert Session.working_folder(session) == {:project, canon_target}

    {:tool_call, tc_after} =
      session
      |> Session.messages()
      |> Enum.find(&match?({:tool_call, _}, &1))

    assert tc_after.collapsed == false
    assert MapSet.size(Session.pinned_ids(session)) == 1
    assert Session.status(session) == :idle
    assert editor_state.workspace.agent_ui.panel.thinking_level == "high"

    assert Enum.any?(Session.messages(session), fn
             {:system, text, :info} -> String.starts_with?(text, "Context:")
             _other -> false
           end)

    refute ProjectMove.moving_session?(editor_state, session)
  end

  test "keeps moving_session? active and /export guarded when a second request times out during Move 1's Session commit",
       %{dir: dir} = ctx do
    canon_source = project_dir!(dir, "overlap-guard-source")
    canon_target_1 = project_dir!(dir, "overlap-guard-target-1")
    canon_target_2 = project_dir!(dir, "overlap-guard-target-2")
    %{editor: editor} = start_move_editor(ctx, canon_source)

    session_id = "session-overlap-guard"
    owner = self()
    source = {:project, canon_source}

    session =
      start_supervised!(
        {Task, fn -> blocking_session_loop(owner, source, :block_cwf_success) end}
      )

    :erlang.trace(editor, true, [:receive])

    try do
      Call.replace_state(editor, fn state ->
        entry =
          Conversation.new(session_id, state.workspace.agent_ui) |> Conversation.attach(session)

        state
        |> Conversations.open(entry)
        |> Conversations.open_in_split(session_id)
        |> ProjectMove.submit_target(canon_target_1)
      end)

      assert_receive {:trace, ^editor, :receive,
                      {:project_move_event,
                       {:prepared, %{ref: first_ref}, ^session_id, ^canon_target_1, :prompt,
                        prepared}}}

      assert prepared == {:ready, source, {:existing, canon_target_1}}

      receive do
        {:change_working_folder_blocked, _worker, {:project, ^canon_target_1}} ->
          :ok

        {:trace, ^editor, :receive,
         {:project_move_event, {:moved, %{ref: ^first_ref}, ^session_id, _, _, result}}} ->
          flunk("Move 1 finished before entering the Session commit: #{inspect(result)}")
      after
        test_timeout() -> flunk("Move 1 did not enter the Session commit")
      end

      overlapping =
        Call.replace_state(editor, fn state ->
          ProjectMove.handle_tool_request(state, session_id, canon_target_2, false)
        end)

      assert {second_ref, ^session, ^canon_target_2, :tool} =
               overlapping.agent_connection.preparing_project_moves[session_id]

      # Use the worker's timeout reply without waiting for a wall-clock deadline. The adjacent
      # real Session case tests the call deadline itself.
      attempt = %{ref: second_ref, session: session, started_while_in_flight?: true}

      send(
        editor,
        {:project_move_event,
         {:prepared, attempt, session_id, canon_target_2, :tool, {:error, :move_timed_out}}}
      )

      state_after_move_2 = Call.state(editor)

      assert state_after_move_2.shell_runtime.state.notice.message ==
               ProjectMove.format_error(:move_timed_out)

      assert {^first_ref, ^session, _, ^source, ^canon_target_1, false, :executing} =
               state_after_move_2.agent_connection.in_flight_project_moves[session_id]

      assert ProjectMove.moving_session?(state_after_move_2, session)

      assert {:error, "Wait for the project move to finish before running this command."} =
               SlashCommand.execute(state_after_move_2, "/export")

      send(session, :unblock_cwf)

      assert_receive {:trace, ^editor, :receive,
                      {:project_move_event,
                       {:moved, %{ref: ^first_ref}, ^session_id, ^canon_target_1, :prompt,
                        {:ok, ^canon_target_1, false, false}}}}

      assert_receive {:trace, ^editor, :receive,
                      {:project_move_event,
                       {:settled, %{ref: ^second_ref}, ^session_id, :not_committed}}}

      # The real worker includes an attempt epoch. Its reply is stale after the injected timeout.
      assert_receive {:trace, ^editor, :receive,
                      {:project_move_event,
                       {:prepared, %{ref: ^second_ref, attempt_epoch: _}, ^session_id,
                        ^canon_target_2, :tool, _}}}

      final_state = Call.state(editor)
      refute ProjectMove.moving_session?(final_state, session)
      assert ProjectMove.pending_tool_moves(final_state) == %{}
      assert Session.working_folder(session) == {:project, canon_target_1}
    after
      :erlang.trace(editor, false, [:receive])
    end
  end

  test "keeps moving_session? active and /export guarded after move times out while Session is still blocked in provider startup until Session settles",
       %{dir: dir, journal: journal} = ctx do
    canon_source = project_dir!(dir, "timeout-guard-source")
    canon_target = project_dir!(dir, "timeout-guard-target")
    ctx = start_move_editor(ctx, canon_source)

    session_id = "session-timeout-guard-#{System.unique_integer([:positive])}"
    on_start = gate_provider_start(canon_target)
    commit_refused = :atomics.new(1, [])

    session =
      start_supervised!(
        {Session,
         session_id: session_id,
         provider: RestartGateProvider,
         persist?: false,
         hooks_enabled?: false,
         event_log_server: journal,
         recover_interrupted_work?: false,
         model_name: "anthropic/claude-sonnet-4",
         credentials_snapshot_fn: fn -> MingaAgent.Credentials.Snapshot.new(%{}, nil) end,
         provider_opts: [
           working_folder: {:project, canon_source},
           project_root: canon_source,
           on_start: on_start
         ]},
        id: {:timeout_guard_session, System.unique_integer([:positive])}
      )

    editor = ctx.editor
    :erlang.trace(editor, true, [:receive])

    try do
      :sys.replace_state(editor, fn state ->
        entry =
          Conversation.new(session_id, state.workspace.agent_ui)
          |> Conversation.attach(session)

        configured =
          state
          |> Conversations.open(entry)
          |> Conversations.open_in_split(session_id)
          |> AgentLifecycle.sync_transcript()
          |> Map.update!(:workspace, &SessionState.set_keymap_scope(&1, :agent))

        # The caller's timeout may arrive before or after the provider reaches the gate.
        # Keep the Session deadline out of that race and reject its eventual commit explicitly.
        ProjectMove.submit_target(configured, canon_target,
          session_call_opts: [
            timeout: 40,
            probe_timeout: 40,
            deadline_ms: System.monotonic_time(:millisecond) + :timer.hours(1),
            before_commit: fn ->
              if :atomics.get(commit_refused, 1) == 1, do: {:error, :move_timed_out}, else: :ok
            end
          ]
        )
      end)

      assert_receive {:provider_restarting, gate_pid}

      assert_receive {:trace, ^editor, :receive,
                      {:project_move_event,
                       {:moved, %{ref: move_ref}, ^session_id, ^canon_target, :prompt,
                        {:error, :move_timed_out}}}}

      state_during_timeout = Call.state(editor)
      assert ProjectMove.moving_session?(state_during_timeout, session)

      assert {:error, "Wait for the project move to finish before running this command."} =
               SlashCommand.execute(state_during_timeout, "/export")

      :atomics.put(commit_refused, 1, 1)
      send(gate_pid, :proceed_restart)

      assert_receive {:trace, ^editor, :receive,
                      {:project_move_event,
                       {:settled, %{ref: ^move_ref}, ^session_id, :not_committed}}}
    after
      :erlang.trace(editor, false, [:receive])
    end

    settled_state = Call.state(editor)
    refute ProjectMove.moving_session?(settled_state, session)
    assert Session.working_folder(session) == {:project, canon_source}
  end

  defp start_move_editor(ctx, project_root) do
    options = start_supervised!({Minga.Config.Options, name: nil})
    {:ok, false} = Minga.Config.Options.set(options, :persist_known_projects, false)
    {:ok, false} = Minga.Config.Options.set(options, :persist_recent_files, false)

    project =
      start_supervised!(
        {Minga.Project,
         name: nil,
         subscribe: false,
         command_frecency: %{},
         file_find_module: Minga.Project.SlowFileFind,
         options_server: options}
      )

    start_editor(ctx,
      empty: true,
      project_root: project_root,
      project_server: project,
      swap_dir: nil
    )
  end

  defp project_dir!(dir, name) do
    path = Path.join(dir, name)
    File.mkdir_p!(Path.join(path, ".git"))
    path
  end

  defp gate_provider_start(target) do
    test_pid = self()

    fn opts ->
      if Keyword.fetch!(opts, :working_folder) == {:project, target} do
        send(test_pid, {:provider_restarting, self()})

        receive do
          :proceed_restart -> :ok
        after
          test_timeout() -> exit(:provider_restart_gate_timeout)
        end
      end
    end
  end

  defp test_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)

  defp held_scan_buffer_loop(path, hold_scan, test_pid) do
    {:ok, _} = Registry.register(Minga.Buffer.Registry, path, nil)
    send(test_pid, {:shim_registered, self()})
    do_held_scan_loop(hold_scan, test_pid)
  end

  defp do_held_scan_loop(hold_scan, test_pid) do
    receive do
      {:"$gen_call", from, {:prepare_task_reject, _task, _candidate}} ->
        if :atomics.get(hold_scan, 1) == 1 do
          :atomics.put(hold_scan, 1, 0)
          send(test_pid, {:validation_scan_held, self()})

          receive do
            :proceed_scan -> :ok
          after
            test_timeout() -> exit(:review_scan_gate_timeout)
          end
        end

        GenServer.reply(from, :empty)
        do_held_scan_loop(hold_scan, test_pid)

      {:"$gen_call", from, :pending_task_ids} ->
        GenServer.reply(from, [])
        do_held_scan_loop(hold_scan, test_pid)
    end
  end
end
