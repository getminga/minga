defmodule MingaEditor.Agent.ProjectMoveLiveEditorTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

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
  alias MingaEditor.Handlers.EventDispatcher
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

      assert_receive {:trace, ^session, :receive, {:"$gen_cast", {:context_usage, ^editor}}}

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

  test "drains a queued tool-requested move through EventDispatcher when a background conversation finishes",
       %{dir: dir, journal: journal} = ctx do
    ctx = start_move_editor(ctx)
    editor = ctx.editor

    id_bg = "bg-move-session-#{System.unique_integer([:positive])}"
    id_fg = "fg-active-session-#{System.unique_integer([:positive])}"

    # This test exercises event routing, not the external Git command for project creation.
    target_bg_idle = project_dir!(dir, "bg-idle-target")
    target_bg_plan = project_dir!(dir, "bg-plan-target")

    canon_bg = Path.join(dir, "scratch-bg")
    canon_fg = Path.join(dir, "scratch-fg")
    File.mkdir!(canon_bg)
    File.mkdir!(canon_fg)
    scratch_bg = {:scratch, canon_bg}
    scratch_fg = {:scratch, canon_fg}

    session_bg =
      start_supervised!(
        {Session,
         session_id: id_bg,
         provider: SessionSlowMockProvider,
         persist?: false,
         hooks_enabled?: false,
         event_log_server: journal,
         model_name: "anthropic/claude-sonnet-4",
         credentials_snapshot_fn: fn -> MingaAgent.Credentials.Snapshot.new(%{}, nil) end,
         provider_opts: [working_folder: scratch_bg, project_root: canon_bg]},
        id: {:bg_session, System.unique_integer([:positive])}
      )

    session_fg =
      start_supervised!(
        {Session,
         session_id: id_fg,
         provider: SessionSlowMockProvider,
         persist?: false,
         hooks_enabled?: false,
         event_log_server: journal,
         model_name: "anthropic/claude-sonnet-4",
         credentials_snapshot_fn: fn -> MingaAgent.Credentials.Snapshot.new(%{}, nil) end,
         provider_opts: [working_folder: scratch_fg, project_root: canon_fg]},
        id: {:fg_session, System.unique_integer([:positive])}
      )

    :sys.replace_state(editor, fn state ->
      entry_bg =
        Conversation.new(id_bg, state.workspace.agent_ui)
        |> Conversation.attach(session_bg)
        |> Conversation.set_status(:thinking)

      entry_fg =
        Conversation.new(id_fg, state.workspace.agent_ui)
        |> Conversation.attach(session_fg)
        |> Conversation.set_status(:idle)

      state
      |> Conversations.open(entry_bg)
      |> Conversations.open(entry_fg)
      |> Conversations.open_in_split(id_fg)
      |> ProjectMove.handle_tool_request(id_bg, target_bg_idle, true)
    end)

    pre_state = Call.state(editor)

    assert EventDispatcher.conversation_event_owner(pre_state, session_bg) ==
             {:conversation, id_bg}

    assert ProjectMove.pending_tool_moves(pre_state) == %{id_bg => target_bg_idle}

    # Background session goes :idle via the real MingaEditor -> EventDispatcher background route.
    :erlang.trace(editor, true, [:receive])

    try do
      send(editor, {:agent_event, session_bg, {:status_changed, :idle}})
      send(editor, {:agent_event, session_bg, {:display_status_changed, :idle}})

      assert_receive {:trace, ^editor, :receive,
                      {:project_move_event, {:moved, _, ^id_bg, ^target_bg_idle, :tool, result}}}

      assert result == {:ok, target_bg_idle, false, false}
      assert Session.working_folder(session_bg) == {:project, target_bg_idle}
      assert ProjectMove.pending_tool_moves(Call.state(editor)) == %{}

      # Queue another move while the background session is in Plan Mode and finishes via {:stop_target_changed, nil}.
      :sys.replace_state(editor, fn state ->
        state
        |> Conversations.update(id_bg, &Conversation.set_status(&1, :plan))
        |> ProjectMove.handle_tool_request(id_bg, target_bg_plan, true)
      end)

      send(editor, {:agent_event, session_bg, {:stop_target_changed, nil}})

      assert_receive {:trace, ^editor, :receive,
                      {:project_move_event, {:moved, _, ^id_bg, ^target_bg_plan, :tool, result}}}

      assert result == {:ok, target_bg_plan, false, false}
      assert Session.working_folder(session_bg) == {:project, target_bg_plan}
      assert Session.working_folder(session_fg) == scratch_fg
      assert ProjectMove.pending_tool_moves(Call.state(editor)) == %{}
    after
      :erlang.trace(editor, false, [:receive])
    end
  end

  test "refuses move and preserves source working folder when destination is renamed while final review scan is held",
       %{dir: dir, journal: journal} do
    canon_source = project_dir!(dir, "rename-dest-source")
    canon_target = project_dir!(dir, "rename-dest-target")
    moved_away = Path.join(dir, "rename-dest-moved-away")

    session_id = "session-rename-dest-#{System.unique_integer([:positive])}"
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
         model_name: "anthropic/claude-sonnet-4",
         credentials_snapshot_fn: fn -> MingaAgent.Credentials.Snapshot.new(%{}, nil) end,
         provider_opts: [
           working_folder: {:project, canon_source},
           project_root: canon_source,
           on_start: on_start
         ]},
        id: {:rename_dest_session, System.unique_integer([:positive])}
      )

    shim_path = Path.join(canon_source, "rename_held.ex")

    shim_buf =
      start_supervised!(
        {Task, fn -> held_scan_buffer_loop(shim_path, hold_scan, test_pid) end},
        id: {:rename_held_buf, System.unique_integer([:positive])}
      )

    assert_receive {:shim_registered, ^shim_buf}

    review_context = %{
      displayed_pending?: false,
      buffers: [shim_buf],
      events_registry: Minga.Events.default_registry(),
      acquire_opts: [swap_dir: nil]
    }

    task =
      Task.async(fn ->
        ProjectMove.execute_move_io(
          session,
          {:project, canon_source},
          {:existing, canon_target},
          false,
          session_id: session_id,
          review_context: review_context,
          refresh_review_context: fn -> review_context end
        )
      end)

    task_ref = task.ref

    receive do
      {:provider_restarting, gate_pid} ->
        :atomics.put(hold_scan, 1, 1)
        send(gate_pid, :proceed_restart)

      {^task_ref, result} ->
        flunk("move finished before restarting the provider: #{inspect(result)}")
    after
      test_timeout() -> flunk("move did not reach provider restart")
    end

    assert_receive {:validation_scan_held, ^shim_buf}
    File.rename!(canon_target, moved_away)
    send(shim_buf, :proceed_scan)

    assert {:error, {:destination_changed, ^canon_target}} = Task.await(task, test_timeout())
    assert Session.working_folder(session) == {:project, canon_source}
  end

  test "keeps moving_session? active and /export guarded when a second request times out while Move 1 is still validating inside Session",
       %{dir: dir, journal: journal} = ctx do
    canon_source = project_dir!(dir, "overlap-guard-source")
    canon_target_1 = project_dir!(dir, "overlap-guard-target-1")
    canon_target_2 = project_dir!(dir, "overlap-guard-target-2")
    ctx = start_move_editor(ctx, canon_source)

    session_id = "session-overlap-guard-#{System.unique_integer([:positive])}"
    on_start = gate_provider_start(canon_target_1)

    session =
      start_supervised!(
        {Session,
         session_id: session_id,
         provider: RestartGateProvider,
         persist?: false,
         hooks_enabled?: false,
         event_log_server: journal,
         model_name: "anthropic/claude-sonnet-4",
         credentials_snapshot_fn: fn -> MingaAgent.Credentials.Snapshot.new(%{}, nil) end,
         provider_opts: [
           working_folder: {:project, canon_source},
           project_root: canon_source,
           on_start: on_start
         ]},
        id: {:overlap_guard_session, System.unique_integer([:positive])}
      )

    editor = ctx.editor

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

      ProjectMove.submit_target(configured, canon_target_1)
    end)

    assert_receive {:provider_restarting, gate_pid}

    # Start Move 2 while Move 1 is holding Session inside perform_working_folder_change;
    # Move 2 times out waiting on Session and finishes first, clearing only its own attempt ref.
    :erlang.trace(editor, true, [:receive])

    try do
      :sys.replace_state(editor, fn state ->
        ProjectMove.handle_tool_request(state, session_id, canon_target_2, false)
      end)

      assert_receive {:trace, ^editor, :receive,
                      {:project_move_event,
                       {:prepared, _, ^session_id, ^canon_target_2, :tool,
                        {:error, :move_timed_out}}}}
    after
      :erlang.trace(editor, false, [:receive])
    end

    # Synchronize with editor mailbox after Move 2's prepared event was applied.
    state_after_move_2 = Call.state(editor)
    assert ProjectMove.moving_session?(state_after_move_2, session)

    assert {:error, "Wait for the project move to finish before running this command."} =
             SlashCommand.execute(state_after_move_2, "/export")

    # Release Move 1 and confirm the move finishes cleanly and clears moving_session? once settled.
    :erlang.trace(editor, true, [:receive])

    try do
      send(gate_pid, :proceed_restart)

      assert_receive {:trace, ^editor, :receive,
                      {:project_move_event,
                       {:moved, _, ^session_id, ^canon_target_1, :prompt,
                        {:ok, ^canon_target_1, false, false}}}}

      assert_receive {:trace, ^editor, :receive,
                      {:project_move_event, {:settled, _, ^session_id, _}}}
    after
      :erlang.trace(editor, false, [:receive])
    end

    final_state = Call.state(editor)
    refute ProjectMove.moving_session?(final_state, session)
    assert Session.working_folder(session) == {:project, canon_target_1}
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

  defp start_move_editor(ctx, project_root \\ nil) do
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
