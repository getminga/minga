defmodule MingaEditor.Agent.ProjectMoveGuiActionTest do
  use ExUnit.Case, async: true

  import Minga.Test.ProjectMoveFixture

  alias Minga.Buffer.EditSource
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Keymap.Scope.Agent, as: AgentScope
  alias Minga.Project.MoveCoordinator
  alias Minga.Project.Root
  alias MingaAgent.Session
  alias MingaAgent.WorkingFolder
  alias MingaEditor.Agent.ProjectMove
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.Handlers.GuiActionHandler.Admission
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.Conversation
  alias MingaEditor.State.Conversations
  alias MingaEditor.UI.Prompt.MoveToProject, as: MovePrompt

  @move_coordinator __MODULE__.Claims
  @journal __MODULE__.Journal
  @live_buffers __MODULE__.LiveBuffers

  setup_all do
    start_supervised!({MoveCoordinator, name: @move_coordinator})
    start_move_journal!(@journal)
    start_supervised!({Registry, keys: :unique, name: @live_buffers})
    :ok
  end

  setup do
    %{tmp_dir: Minga.Test.TempDir.create!()}
  end

  defp move_state(dir, buffer \\ nil),
    do: portable_state(dir, @move_coordinator, @live_buffers, buffer)

  defp start_move_session(opts),
    do: start_session(Keyword.put_new(opts, :event_log_server, @journal))

  defp existing_project(dir, name) do
    path = Path.join(dir, name)
    File.mkdir_p!(Path.join(path, ".git"))
    {:ok, canon} = Root.canonical_path(path)
    canon
  end

  test "scratch notice keeps exact frontend-matched copy above the milestone length cap", %{
    tmp_dir: _dir
  } do
    session_id = "session-notice-#{System.unique_integer([:positive])}"
    {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
    on_exit(fn -> File.rm_rf(scratch_dir) end)

    notice = WorkingFolder.notice(scratch)

    assert notice ==
             "Minga is working in a scratch folder. Move it to a project anytime with SPC m p."

    assert String.length(notice) > 72
  end

  test "SPC m p stays bound to :agent_move_to_project in Agent scope" do
    trie = AgentScope.localleader_keymap(%{})
    assert {:command, :agent_move_to_project} = Minga.Keymap.Bindings.lookup(trie, {?p, 0})
  end

  test "agent_move_to_project GUI action opens MovePrompt and moves scratch chat in place preserving transcript",
       %{tmp_dir: dir} do
    session_id = "session-gui-move-#{System.unique_integer([:positive])}"
    {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
    on_exit(fn -> File.rm_rf(scratch_dir) end)

    session =
      start_move_session(
        session_id: session_id,
        provider_opts: [working_folder: scratch, project_root: scratch_dir]
      )

    notice = WorkingFolder.notice(scratch)
    :ok = Session.add_system_message(session, notice)
    before_messages = Session.messages(session)
    assert Enum.any?(before_messages, &match?({:system, ^notice, _level}, &1))

    state = attach_session(move_state(dir), session_id, session)
    assert Admission.admits?(state, {:execute_command, "agent_move_to_project"})

    prompted =
      state
      |> GuiActionHandler.dispatch({:execute_command, "agent_move_to_project"})
      |> await_event()

    assert {:prompt, %{prompt_ui: %{handler: MovePrompt}}} =
             prompted.shell_runtime.state.modal

    target = existing_project(dir, "dest-proj")

    moved =
      prompted
      |> ProjectMove.submit_target(target)
      |> await_event()
      |> await_event()

    assert Session.working_folder(session) == {:project, target}
    assert moved.shell_runtime.state.notice.message =~ "Moved chat to"

    after_messages = Session.messages(session)
    assert Enum.any?(after_messages, &match?({:system, ^notice, _level}, &1))
    assert length(after_messages) >= length(before_messages)
  end

  test "agent_move_to_project GUI action explains why move is blocked during a turn", %{
    tmp_dir: dir
  } do
    session_id = "session-gui-busy-#{System.unique_integer([:positive])}"
    {:scratch, scratch_dir} = scratch = WorkingFolder.scratch(session_id)
    on_exit(fn -> File.rm_rf(scratch_dir) end)

    session =
      start_move_session(
        session_id: session_id,
        provider_opts: [working_folder: scratch, project_root: scratch_dir]
      )

    state =
      attach_session(move_state(dir), session_id, session)
      |> Conversations.update(session_id, &Conversation.set_status(&1, :thinking))

    refused = GuiActionHandler.dispatch(state, {:execute_command, "agent_move_to_project"})

    assert refused.shell_runtime.state.notice.message ==
             "Stop the current turn before moving this chat."
  end

  test "agent_move_to_project GUI action explains why move is blocked by unreviewed changes", %{
    tmp_dir: dir
  } do
    session_id = "session-gui-dirty-#{System.unique_integer([:positive])}"
    proj = existing_project(dir, "dirty-proj")

    session =
      start_move_session(
        session_id: session_id,
        provider_opts: [working_folder: {:project, proj}, project_root: proj]
      )

    file = Path.join(proj, "a.ex")
    File.write!(file, "hello\n")
    buf = start_supervised!({BufferProcess, file_path: file})

    :ok =
      BufferProcess.apply_edit(buf, 0, 0, 0, 0, "edited ", EditSource.minga(session_id, "call-1"))

    state = attach_session(move_state(dir), session_id, session)
    buffers = %Buffers{active: buf, list: [buf], active_index: 0}
    state = %{state | workspace: SessionState.activate_buffer(state.workspace, buffers)}

    refused =
      state
      |> GuiActionHandler.dispatch({:execute_command, "agent_move_to_project"})
      |> await_event()

    assert refused.shell_runtime.state.notice.message ==
             "Keep or reject pending changes in dirty-proj before moving this chat."
  end
end
