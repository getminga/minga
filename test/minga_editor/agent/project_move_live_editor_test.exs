defmodule MingaEditor.Agent.ProjectMoveLiveEditorTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Project
  alias Minga.Test.Call
  alias MingaAgent.Session
  alias MingaEditor.Agent.ProjectMove
  alias MingaEditor.State.Conversation
  alias MingaEditor.State.Conversations

  defmodule RestartGateProvider do
    @moduledoc false
    @behaviour MingaAgent.Provider

    alias Minga.Test.SessionSlowMockProvider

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

  test "agent_tool_toggle during move validation never deadlocks Editor and Session or causes false pending-edits refusal",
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

    :erlang.trace(session, true, [:receive])

    try do
      send(editor, {:minga_input, {:gui_action, {:agent_tool_toggle, 0}}})

      assert_receive {:trace, ^session, :receive,
                      {:"$gen_call", {^editor, _ref}, {:toggle_tool_collapse, 0}}}
    after
      :erlang.trace(session, false, [:receive])
    end

    # Session finishes provider restart and runs before_commit while Editor is blocked waiting on Session.
    :erlang.trace(editor, true, [:receive])

    try do
      send(gate_pid, :proceed_restart)

      assert_receive {:trace, ^editor, :receive,
                      {:project_move_event, {:moved, ^session_id, _, _, _}}}
    after
      :erlang.trace(editor, false, [:receive])
    end

    _ = Call.state(session)
    editor_state = Call.state(editor)

    assert Session.working_folder(session) == {:project, canon_target}

    expected_notice = "Moved chat to #{Project.collapse_home(canon_target)}."
    assert editor_state.shell_runtime.state.notice.message == expected_notice
  end
end
