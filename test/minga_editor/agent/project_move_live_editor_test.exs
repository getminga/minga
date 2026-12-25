defmodule MingaEditor.Agent.ProjectMoveLiveEditorTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Project
  alias Minga.Test.Call
  alias Minga.Test.SessionCase
  alias Minga.Test.SessionSlowMockProvider
  alias MingaAgent.Event
  alias MingaAgent.Session
  alias MingaAgent.Session.ProviderLifecycle
  alias MingaEditor.Agent.ProjectMove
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
  end

  @moduletag :tmp_dir

  test "editor keeps processing input including tool-row toggle while review validation scan is held open",
       %{tmp_dir: dir} = ctx do
    source_proj = Path.join(dir, "live-source")
    target_proj = Path.join(dir, "live-target")
    swap_dir = Path.join(dir, "live-swap")
    File.mkdir_p!(Path.join(source_proj, ".git"))
    File.mkdir_p!(Path.join(target_proj, ".git"))
    File.mkdir_p!(swap_dir)
    {:ok, canon_source} = Minga.Project.Root.canonical_path(source_proj)
    {:ok, canon_target} = Minga.Project.Root.canonical_path(target_proj)

    ctx =
      start_editor(ctx,
        empty: true,
        swap_dir: swap_dir,
        project_root: canon_source
      )

    session_id = "session-live-editor-#{System.unique_integer([:positive])}"
    test_pid = self()
    starts = :atomics.new(1, [])
    hold_scan = :atomics.new(1, [])

    on_start = fn _opts ->
      if :atomics.add_get(starts, 1, 1) == 2 do
        send(test_pid, {:provider_restarting, self()})

        receive do
          :proceed_restart -> :ok
        end
      end
    end

    session =
      start_supervised!(
        {Session,
         session_id: session_id,
         provider: RestartGateProvider,
         persist?: false,
         model_name: "anthropic/claude-sonnet-4",
         credentials_snapshot_fn: fn -> MingaAgent.Credentials.Snapshot.new(%{}, nil) end,
         provider_opts: [
           working_folder: {:project, canon_source},
           project_root: canon_source,
           on_start: on_start
         ]},
        id: {:live_session, System.unique_integer([:positive])}
      )

    # Record a collapsed tool call in the session before moving so toggling flips its state.
    assert :ok = Session.send_prompt(session, "run tool")

    SessionCase.send_provider_event(
      session,
      %Event.ToolStart{tool_call_id: "tc-live", name: "bash", args: %{}}
    )

    SessionCase.send_provider_event(
      session,
      %Event.ToolEnd{tool_call_id: "tc-live", name: "bash", outcome: :complete, result: "ok"}
    )

    SessionSlowMockProvider.proceed(ProviderLifecycle.pid(Call.state(session).provider))
    _ = Call.state(session)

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

    :sys.replace_state(editor, fn state ->
      entry =
        Conversation.new(session_id, state.workspace.agent_ui)
        |> Conversation.attach(session)

      configured =
        state
        |> Conversations.open(entry)
        |> Conversations.open_in_split(session_id)

      ProjectMove.submit_target(configured, canon_target)
    end)

    assert_receive {:provider_restarting, gate_pid}
    :atomics.put(hold_scan, 1, 1)
    send(gate_pid, :proceed_restart)

    assert_receive {:validation_scan_held, ^shim_buf}

    # While Session is blocked waiting on the held validation scan, editor input must not stall.
    :erlang.trace(session, true, [:receive])

    try do
      send(editor, {:minga_input, {:gui_action, {:agent_tool_toggle, tool_id}}})

      assert_receive {:trace, ^session, :receive,
                      {:"$gen_cast", {:toggle_tool_collapse, ^tool_id}}}
    after
      :erlang.trace(session, false, [:receive])
    end

    # Prove the editor GenServer still processes subsequent input while validation remains open.
    initial_tree_visibility = Call.state(editor).workspace.file_tree.visibility
    send(editor, {:minga_input, {:gui_action, {:toggle_panel, 0}}})
    assert Call.state(editor).workspace.file_tree.visibility != initial_tree_visibility

    # Release the held validation scan and verify the move and queued tool toggle both complete.
    :erlang.trace(editor, true, [:receive])

    try do
      send(shim_buf, :proceed_scan)

      assert_receive {:trace, ^editor, :receive,
                      {:project_move_event, {:moved, ^session_id, _, _, _}}}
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

    expected_notice = "Moved chat to #{Project.collapse_home(canon_target)}."
    assert editor_state.shell_runtime.state.notice.message == expected_notice
  end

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
