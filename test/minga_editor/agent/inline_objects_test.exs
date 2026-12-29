defmodule MingaEditor.Agent.InlineObjectsTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias Minga.Protocol.Opcodes
  alias MingaAgent.DraftImages
  alias MingaAgent.DraftImages.Image
  alias MingaAgent.Tool.Output.Reference
  alias MingaEditor.Agent.{InlineObjects, UIState}
  alias MingaEditor.Agent.View.PromptRenderWindow
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Shell.Traditional.ActMenuWorkflow
  alias MingaEditor.State

  defp sample_image(number, name) do
    ref = %Reference{
      token: "tok-#{number}",
      sha256: String.duplicate("a", 64),
      media_type: "image/png",
      bytes: 412_000
    }

    Image.new(number, ref, name)
  end

  defp state_with_marker(opts \\ []) do
    marker = DraftImages.marker(1)
    {:ok, buffer} = Buffer.start_link(content: marker <> " hello")
    Buffer.move_to(buffer, {0, 0})

    images = DraftImages.new() |> DraftImages.put(1, sample_image(1, "shot.png"))
    ui = %UIState{} |> put_in([Access.key!(:panel), Access.key!(:prompt_buffer)], buffer)
    ui = put_in(ui, [Access.key!(:panel), Access.key!(:draft_images)], images)
    ui = put_in(ui, [Access.key!(:panel), Access.key!(:input_focused)], true)

    caps =
      case Keyword.get(opts, :frontend, :gui) do
        :gui -> %Capabilities{frontend_type: :native_gui, semantic_ui: true}
        :tui -> %Capabilities{frontend_type: :tui, semantic_ui: false}
      end

    state =
      %State{
        workspace: %MingaEditor.Session.State{
          keymap_scope: :agent,
          agent_ui: ui
        },
        frontend: %MingaEditor.State.Frontend{
          capabilities: caps,
          port_manager: Keyword.get(opts, :port_manager)
        }
      }

    {state, buffer}
  end

  test "at_cursor detects a live image marker and returns :error on plain text" do
    {state, buffer} = state_with_marker()
    assert {:ok, 1, %Image{number: 1, name: "shot.png"}} = InlineObjects.at_cursor(state)

    # Move past the 4-byte marker character onto the space.
    marker_bytes = byte_size(DraftImages.marker(1))
    Buffer.move_to(buffer, {0, marker_bytes})
    assert :error = InlineObjects.at_cursor(state)
  end

  test "preview sends gui_inline_object_preview on semantic UI frontends" do
    test_pid = self()

    {:ok, fake_manager} =
      Agent.start_link(fn -> [] end)

    # Use a tiny GenServer spy that records {:send_commands, cmds} calls.
    {:ok, spy} =
      GenServer.start_link(
        MingaEditor.Agent.InlineObjectsTest.ManagerSpy,
        test_pid
      )

    on_exit(fn ->
      if Process.alive?(fake_manager), do: Agent.stop(fake_manager)
      if Process.alive?(spy), do: GenServer.stop(spy)
    end)

    {state, _buffer} = state_with_marker(frontend: :gui, port_manager: spy)
    _state = InlineObjects.preview(state)

    assert_receive {:sent_commands, [cmd]}
    expected_op = Opcodes.gui_inline_object_preview()
    expected_win = PromptRenderWindow.prompt_window_id()
    assert <<^expected_op, 6::16, ^expected_win::16, 1::32>> = cmd
  end

  test "preview publishes spoken label notice on non-semantic UI frontends" do
    {state, _buffer} = state_with_marker(frontend: :tui)
    updated = InlineObjects.preview(state)
    assert updated.shell_runtime.state.notice.message =~ "Image 1"
    assert updated.shell_runtime.state.notice.message =~ "shot.png"
  end

  test "K in composer Normal mode dispatches through Vim hover to preview" do
    test_pid = self()
    {:ok, spy} = GenServer.start_link(MingaEditor.Agent.InlineObjectsTest.ManagerSpy, test_pid)
    on_exit(fn -> if Process.alive?(spy), do: GenServer.stop(spy) end)

    {state, _buffer} = state_with_marker(frontend: :gui, port_manager: spy)
    _updated = MingaEditor.Input.AgentPanel.dispatch_composer_normal_key(state, ?K, 0)

    assert_receive {:sent_commands, [cmd]}
    expected_op = Opcodes.gui_inline_object_preview()
    expected_win = PromptRenderWindow.prompt_window_id()
    assert <<^expected_op, 6::16, ^expected_win::16, 1::32>> = cmd
  end

  test "g. act menu on a composer marker offers Open image and Remove image" do
    {state, _buffer} = state_with_marker(frontend: :gui, port_manager: self())
    updated = ActMenuWorkflow.open(state)
    menu = updated.shell_runtime.state.act_menu
    assert menu != nil
    assert menu.title == "Image 1"
    assert Enum.any?(menu.lead, fn {row, _action} -> row.label == "Open image" end)
    assert Enum.any?(menu.rows, fn {row, _action} -> row.label == "Remove image" end)
  end

  test "surface_action_payload on surface 195 decodes valid open_image and rejects invalid sha256" do
    op = Opcodes.gui_action_surface_action_payload()
    action = "open_image"
    sha = String.duplicate("a", 64)

    valid =
      <<195::8, 1::64, byte_size(action)::8, action::binary, 42::64, 0::64, byte_size(sha)::16,
        sha::binary>>

    assert {:ok, {:surface_action_payload, 195, 1, "open_image", 42, 0, ^sha}} =
             MingaEditor.Frontend.Protocol.GUI.decode_gui_action(op, valid)

    bad_sha =
      <<195::8, 1::64, byte_size(action)::8, action::binary, 42::64, 0::64, 3::16, "bad">>

    assert :error = MingaEditor.Frontend.Protocol.GUI.decode_gui_action(op, bad_sha)
  end

  test "open_message_image reports unavailable stored copy without crashing" do
    sha = String.duplicate("c", 64)

    att = %{
      filename: "gone.png",
      size_kb: 4,
      label: "[Image 1]",
      sha256: sha,
      media_type: "image/png",
      byte_size: 4096,
      reference: nil,
      start_byte: 0,
      end_byte: 9,
      available?: false
    }

    {state, _buffer} = state_with_marker(frontend: :gui, port_manager: self())

    projection =
      Minga.Test.TranscriptFixture.projection([{:user, "[Image 1]", [att]}],
        message_ids: [{10, nil}]
      )

    state = put_in(state.workspace.agent_ui.panel.transcript, projection)
    updated = InlineObjects.open_message_image(state, 0, 10, sha)

    assert updated.shell_runtime.state.notice.message ==
             "Can't open Image 1: its stored copy is no longer available"
  end

  test "ImageOpen.remote_read_error/1 explains upgrade, timeout, disconnect, and unreachable errors" do
    alias MingaEditor.Agent.ImageOpen

    assert ImageOpen.remote_read_error(:unsupported) ==
             "the remote server needs an upgrade to open images"

    assert ImageOpen.remote_read_error(:timeout) ==
             "reading the image from the remote server timed out"

    assert ImageOpen.remote_read_error({:remote_unavailable, :timeout}) ==
             "reading the image from the remote server timed out"

    assert ImageOpen.remote_read_error({:session_unavailable, {:timeout, {GenServer, :call, []}}}) ==
             "reading the image from the remote server timed out"

    assert ImageOpen.remote_read_error({:remote_unavailable, :noconnection}) ==
             "the remote server is unreachable"

    assert ImageOpen.remote_read_error(:destination_changed) ==
             "the remote conversation is disconnected"

    assert ImageOpen.remote_read_error(:not_driver) ==
             "the remote conversation is disconnected"

    assert ImageOpen.remote_read_error(:not_found) == "its conversation is not running"
    assert ImageOpen.remote_read_error(:stale_target) == "its conversation is not running"

    assert ImageOpen.remote_read_error(:unauthorized) ==
             "access to the remote conversation was denied"

    assert ImageOpen.remote_read_error(:unknown_error) == "its stored copy could not be read"
  end

  test "opening an image on a disconnected remote conversation refuses without spawning a read" do
    alias MingaEditor.State.{Conversation, Conversations}
    alias MingaEditor.State.Conversation.RemoteSession

    {state, _buffer} = state_with_marker(frontend: :gui, port_manager: self())
    id = "disconnected-remote-open"

    entry =
      id
      |> Conversation.new(state.workspace.agent_ui)
      |> Conversation.set_remote_session(RemoteSession.new("devbox", id, :disconnected, 0))

    state =
      state
      |> Conversations.open(entry)
      |> Conversations.remember(id)

    refused = InlineObjects.run(state, 1, :open)

    assert refused.shell_runtime.state.notice.message ==
             "Can't open Image 1: the remote conversation is disconnected"

    refute_received {:composer_image_opened, _, _}
  end

  defmodule ManagerSpy do
    use GenServer

    @impl true
    def init(target), do: {:ok, target}

    @impl true
    def handle_call({:send_commands, commands}, _from, target) do
      send(target, {:sent_commands, commands})
      {:reply, :accepted, target}
    end
  end
end
