defmodule MingaEditor.Agent.ChatWorkingFolderBadgeTest do
  use ExUnit.Case, async: true

  alias Minga.Test.ScopedInputHelpers
  alias MingaAgent.WorkingFolder
  alias MingaEditor.Agent.UIState
  alias MingaEditor.RenderPipeline.FrameIntent
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Conversation
  alias MingaEditor.State.Conversation.RemoteSession
  alias MingaEditor.State.Conversations
  alias MingaEditor.Viewport
  alias MingaEditor.Window

  defp editor_with_chat(conv, opts \\ []) do
    file_tree_root = Keyword.get(opts, :active_project_root, "/Users/me/code/other-project")
    chat_win = Window.new_agent_chat(1, conv.id, Viewport.new(24, 80), 0)

    ScopedInputHelpers.base_state(agentic_active: true)
    |> then(fn s ->
      windows = %{s.workspace.windows | map: %{1 => chat_win}, active: 1}
      file_tree = %{s.workspace.file_tree | project_root: file_tree_root}
      workspace = %{s.workspace | windows: windows, file_tree: file_tree}
      %{s | workspace: workspace, last_conversation: conv.id}
    end)
    |> Conversations.open(conv)
  end

  defp captured_folder(state) do
    FrameIntent.from_editor_state(state).conversation_working_folder
  end

  defp defer_render(state), do: %{state | frontend: %{state.frontend | backend: nil}}

  test "scratch chat emits Scratch with full path, isolated explanation, and can_move? true regardless of active project" do
    scratch_path = "/Users/me/.local/share/minga/scratch/session-1"

    conv =
      Conversation.new("session-1", UIState.new())
      |> Conversation.set_working_folder({:scratch, scratch_path})

    folder =
      editor_with_chat(conv, active_project_root: "/Users/me/code/minga") |> captured_folder()

    assert folder == %{
             kind: :scratch,
             label: "Scratch",
             path: scratch_path,
             detail:
               "File and shell tools run in this chat's isolated scratch folder. Move it to a project anytime with SPC m p.",
             can_move?: true,
             remote_host: "",
             remote_status: :local
           }
  end

  test "project and plain folder chats emit their own confirmed working folder, not the window's active project" do
    project_conv =
      Conversation.new("session-proj", UIState.new())
      |> Conversation.set_working_folder({:project, "/Users/me/code/minga"})

    project_folder =
      editor_with_chat(project_conv, active_project_root: "/Users/me/code/unrelated")
      |> captured_folder()

    assert project_folder.kind == :project
    assert project_folder.label == "Project · minga"
    assert project_folder.path == "/Users/me/code/minga"
    assert project_folder.can_move? == true
    assert project_folder.remote_host == ""
    assert project_folder.remote_status == :local

    plain_conv =
      Conversation.new("session-folder", UIState.new())
      |> Conversation.set_working_folder({:folder, "/Users/me/notes"})

    plain_folder =
      editor_with_chat(plain_conv, active_project_root: "/Users/me/code/unrelated")
      |> captured_folder()

    assert plain_folder.kind == :folder
    assert plain_folder.label == "Folder · notes"
    assert plain_folder.path == "/Users/me/notes"
    assert plain_folder.can_move? == true
  end

  test "pin_launch_folder shows the chat's folder before the first send" do
    selection = WorkingFolder.pin_launch({:scratch, "/Users/me/.local/share/minga/scratch/new-1"})

    conv =
      Conversation.new("new-1", UIState.new())
      |> Conversation.pin_launch_folder(selection)

    folder = editor_with_chat(conv) |> captured_folder()
    assert folder.kind == :scratch
    assert folder.label == "Scratch"
    assert folder.path == "/Users/me/.local/share/minga/scratch/new-1"
  end

  test "pending move keeps showing the old confirmed folder until confirmed" do
    conv =
      Conversation.new("move-1", UIState.new())
      |> Conversation.set_working_folder(
        {:scratch, "/Users/me/.local/share/minga/scratch/move-1"}
      )

    state =
      editor_with_chat(conv)
      |> EditorState.begin_project_move("move-1", make_ref())

    folder = captured_folder(state)
    assert folder.kind == :scratch
    assert folder.label == "Scratch"
  end

  test "remote chat preserves host alias and maps activation phases to reconnecting" do
    remote =
      RemoteSession.new("devbox", "remote-1", :connected)
      |> RemoteSession.activation(:connecting)

    conv =
      Conversation.new("remote-1", UIState.new())
      |> Conversation.set_working_folder({:project, "/srv/minga"})
      |> Conversation.set_remote_session(remote)

    folder = editor_with_chat(conv) |> captured_folder()
    assert folder.remote_host == "devbox"
    assert folder.remote_status == :reconnecting
    assert folder.can_move? == false
    assert folder.label == "Project · minga"

    disconnected_remote = RemoteSession.set_connection_status(remote, :disconnected)
    disconnected_conv = Conversation.set_remote_session(conv, disconnected_remote)
    disconnected_folder = editor_with_chat(disconnected_conv) |> captured_folder()
    assert disconnected_folder.remote_host == "devbox"
    assert disconnected_folder.remote_status == :disconnected
    assert disconnected_folder.can_move? == false
  end

  test "read-only cross-project peek disables Move chat to project" do
    conv =
      Conversation.new("peek-1", UIState.new())
      |> Conversation.set_working_folder({:project, "/Users/me/code/other"})
      |> Conversation.set_read_only_peek("/Users/me/code/other")

    folder = editor_with_chat(conv) |> captured_folder()
    assert folder.label == "Project · other"
    assert folder.can_move? == false
  end

  test "remote chat without a confirmed remote folder never falls back to local window project_root" do
    remote = RemoteSession.new("devbox", "remote-local-leak", :connected)

    conv =
      Conversation.new("remote-local-leak", UIState.new(), "/Users/me/code/local-window-project")
      |> Conversation.set_remote_session(remote)

    folder =
      editor_with_chat(conv, active_project_root: "/Users/me/code/local-window-project")
      |> captured_folder()

    assert folder.kind == :unavailable
    assert folder.path == ""
    assert folder.remote_host == "devbox"
    assert folder.remote_status == :connected
    assert folder.can_move? == false
  end

  test "explicit unavailable working_folder is never overridden by project_root" do
    conv =
      Conversation.new("unavail-1", UIState.new(), "/Users/me/code/stale-project")
      |> Conversation.set_working_folder({:unavailable, :not_recorded})

    folder = editor_with_chat(conv) |> captured_folder()
    assert folder.kind == :unavailable
    assert folder.label == "Read-only"
    assert folder.path == ""
    assert folder.can_move? == false
  end

  test "remote_attachment stores confirmed remote folder from AttachResult snapshot and keeps nil when absent" do
    session = self()

    with_result = %MingaAgent.RemoteAPI.AttachResult{
      session_id: "remote-attach-1",
      pid: session,
      token: "tok-1",
      role: :driver,
      transcript: nil,
      snapshot: %{working_folder: {:project, "/srv/devbox/minga"}},
      metadata: nil,
      events: [],
      latest_event_id: 0
    }

    {with_folder, _result} =
      MingaEditor.Agent.ConversationRestore.remote_attachment(
        "remote-attach-1",
        "devbox",
        session,
        0,
        with_result
      )

    assert with_folder.working_folder == {:project, "/srv/devbox/minga"}

    folder =
      editor_with_chat(with_folder, active_project_root: "/Users/me/code/local-only")
      |> captured_folder()

    assert folder.kind == :project
    assert folder.label == "Project · minga"
    assert folder.path == "/srv/devbox/minga"
    assert folder.remote_host == "devbox"
    assert folder.remote_status == :connected
    assert folder.can_move? == false

    without_result = %MingaAgent.RemoteAPI.AttachResult{
      session_id: "remote-attach-2",
      pid: session,
      token: "tok-2",
      role: :driver,
      transcript: nil,
      snapshot: %{},
      metadata: nil,
      events: [],
      latest_event_id: 0
    }

    {without_folder, _result} =
      MingaEditor.Agent.ConversationRestore.remote_attachment(
        "remote-attach-2",
        "devbox",
        session,
        0,
        without_result
      )

    assert without_folder.working_folder == nil

    unavail_folder =
      editor_with_chat(without_folder, active_project_root: "/Users/me/code/local-only")
      |> captured_folder()

    assert unavail_folder.kind == :unavailable
    assert unavail_folder.path == ""
    assert unavail_folder.remote_host == "devbox"
    assert unavail_folder.can_move? == false
  end

  test "tool_worktree_changed updates the badge folder without changing project_root" do
    session = self()

    conv =
      "wt-1"
      |> Conversation.new(UIState.new())
      |> Conversation.attach(session)
      |> Conversation.in_project("/Users/me/code/repo")
      |> Conversation.set_working_folder({:project, "/Users/me/code/repo"})

    state =
      editor_with_chat(conv, active_project_root: "/Users/me/code/local-other")
      |> defer_render()

    selected_state =
      MingaEditor.Agent.Events.dispatch(
        state,
        session,
        {:tool_worktree_changed, "wt-1", {:folder, "/Users/me/code/feature"}}
      )

    {:ok, selected_conv} = Conversations.fetch(selected_state, "wt-1")
    assert selected_conv.project_root == "/Users/me/code/repo"
    selected_folder = captured_folder(selected_state)
    assert selected_folder.kind == :folder
    assert selected_folder.label == "Folder · feature"
    assert selected_folder.path == "/Users/me/code/feature"
    assert selected_folder.can_move? == true

    reset_state =
      MingaEditor.Agent.Events.dispatch(
        selected_state,
        session,
        {:tool_worktree_changed, "wt-1", {:project, "/Users/me/code/repo"}}
      )

    {:ok, reset_conv} = Conversations.fetch(reset_state, "wt-1")
    assert reset_conv.project_root == "/Users/me/code/repo"
    reset_folder = captured_folder(reset_state)
    assert reset_folder.kind == :project
    assert reset_folder.label == "Project · repo"
    assert reset_folder.path == "/Users/me/code/repo"
  end

  test "viewer-backed remote child keeps handle host attribution and disables Move chat to project" do
    parent = self()

    viewer =
      spawn(fn ->
        receive do
          {:installed, _} -> send(parent, :viewer_committed)
        end
      end)

    on_exit(fn -> Process.exit(viewer, :kill) end)

    handle =
      MingaAgent.Subagent.Handle.new(
        session_id: "remote-child-1",
        pid: self(),
        task: "Check remote tests",
        host: "devbox",
        node: :minga@devbox
      )

    state =
      ScopedInputHelpers.base_state(agentic_active: true)
      |> defer_render()
      |> MingaEditor.Handlers.EventDispatcher.remote_result(
        {handle, self(), viewer},
        {:ok, %{working_folder: {:project, "/srv/devbox/minga"}}}
      )

    assert_receive :viewer_committed

    {:ok, conv} = Conversations.fetch(state, "remote-child-1")
    assert conv.remote_session.server_name == "devbox"
    assert conv.remote_session.connection_status == :connected
    assert conv.working_folder == {:project, "/srv/devbox/minga"}

    chat_win = Window.new_agent_chat(1, "remote-child-1", Viewport.new(24, 80), 0)
    windows = %{state.workspace.windows | map: %{1 => chat_win}, active: 1}

    mounted = %{
      state
      | workspace: %{state.workspace | windows: windows},
        last_conversation: "remote-child-1"
    }

    folder = captured_folder(mounted)
    assert folder.kind == :project
    assert folder.label == "Project · minga"
    assert folder.path == "/srv/devbox/minga"
    assert folder.remote_host == "devbox"
    assert folder.remote_status == :connected
    assert folder.can_move? == false
  end

  test "opening a viewer-backed remote child settles its chat via snapshot without a driver attach" do
    parent = self()

    viewer =
      spawn(fn ->
        receive do
          {:installed, _} -> send(parent, :viewer_committed)
        end
      end)

    on_exit(fn -> Process.exit(viewer, :kill) end)

    child =
      start_supervised!(
        {Minga.Test.StubServer,
         messages: [{:assistant, "Working remotely"}],
         working_folder: {:project, "/srv/devbox/minga"}}
      )

    handle =
      MingaAgent.Subagent.Handle.new(
        session_id: "remote-child-open",
        pid: child,
        task: "Inspect remote repo",
        host: "devbox",
        node: :minga@devbox
      )

    state =
      ScopedInputHelpers.base_state(agentic_active: true)
      |> defer_render()
      |> MingaEditor.Handlers.EventDispatcher.remote_result(
        {handle, self(), viewer},
        {:ok, %{working_folder: {:project, "/srv/devbox/minga"}}}
      )

    assert_receive :viewer_committed

    opened = MingaEditor.Agent.ConversationWorkflow.open(state, "remote-child-open")

    assert opened.workspace.agent_ui.chat_lifecycle == {:conversation, child}
    assert opened.remote.pending_attachments == %{}
    assert %{session: ^child} = opened.agent_connection.transcript_sync

    # Drain the transcript reply requested on open without emitting any new session event.
    synced =
      Enum.reduce_while(1..5, opened, fn _, current ->
        reply =
          receive do
            msg -> msg
          after
            2_000 -> flunk("no transcript reply")
          end

        case MingaEditor.Agent.TranscriptSync.response(current, reply) do
          {:handled, updated} -> {:halt, updated}
          :unrelated -> {:cont, current}
        end
      end)

    items =
      MingaEditor.Agent.UIState.TranscriptProjection.presentation(
        synced.workspace.agent_ui.panel.transcript
      )

    assert Enum.any?(items, fn {_id, message, _meta} ->
             match?({:assistant, "Working remotely"}, message)
           end)

    folder = captured_folder(synced)
    assert folder.kind == :project
    assert folder.path == "/srv/devbox/minga"
    assert folder.remote_host == "devbox"
    assert folder.remote_status == :connected
    assert folder.can_move? == false
  end
end
