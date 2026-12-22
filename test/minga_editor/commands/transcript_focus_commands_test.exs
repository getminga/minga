defmodule MingaEditor.Commands.TranscriptFocusCommandsTest do
  use ExUnit.Case, async: false

  import Mox

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Test.ScopedInputHelpers
  alias Minga.Test.StubServer
  alias Minga.Test.TranscriptFixture
  alias MingaAgent.ToolCall
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Commands
  alias MingaEditor.Commands.Agent, as: AgentCommands
  alias MingaEditor.Input.AgentNav
  alias MingaEditor.Shell.Traditional.Workflow

  setup [:set_mox_global, :verify_on_exit!]

  defmodule PinStubSession do
    use GenServer

    @spec start_link(pid()) :: GenServer.on_start()
    def start_link(test_pid), do: GenServer.start_link(__MODULE__, test_pid)

    @impl GenServer
    def init(test_pid), do: {:ok, test_pid}

    @impl GenServer
    def handle_cast({:toggle_pin, id}, test_pid) do
      send(test_pid, {:stub_toggle_pin, id})
      {:noreply, test_pid}
    end

    def handle_cast(_msg, test_pid), do: {:noreply, test_pid}

    @impl GenServer
    def handle_call({:toggle_pin, id}, _from, test_pid) do
      send(test_pid, {:stub_toggle_pin, id})
      {:reply, :ok, test_pid}
    end

    def handle_call(_msg, _from, test_pid), do: {:reply, :ok, test_pid}
  end

  defp transcript_projection(messages) do
    {msgs, ids} =
      messages
      |> Enum.map(fn {id, msg} -> {msg, {id, msg}} end)
      |> Enum.unzip()

    TranscriptFixture.projection(msgs, message_ids: ids)
  end

  defp state_with_messages(messages, opts) do
    session =
      Keyword.get_lazy(opts, :session, fn ->
        {:ok, pid} = StubServer.start_link(notify: self())
        pid
      end)

    state =
      ScopedInputHelpers.base_state(keymap_scope: :agent)
      |> ScopedInputHelpers.mount_conversation(session)

    projection = transcript_projection(messages)

    panel = %{
      state.workspace.agent_ui.panel
      | visible: Keyword.get(opts, :visible, true),
        transcript: projection,
        input_focused: Keyword.get(opts, :input_focused, false),
        focused_transcript_item: Keyword.get(opts, :focused_item, nil)
    }

    Workflow.install_agent_panel(state, panel)
  end

  describe "transcript navigation with messages" do
    test "j, k, G, gg, and Esc from composer Normal mode navigate focus items" do
      messages = [
        {1, {:user, "Question"}},
        {2, {:thinking, "Thinking...", true, 200}},
        {3, {:tool_call, ToolCall.new("t1", "read_file", %{})}},
        {4, {:assistant, "Answer\n```elixir\n:first\n```\nand\n```elixir\n:second\n```"}}
      ]

      state = state_with_messages(messages, input_focused: true, visible: true)

      # Esc from composer Normal mode through the full surface handler chain (where AgentPanel runs before Scoped)
      # enters transcript nav at the latest item (code block 1).
      {:handled, nav_state} = ScopedInputHelpers.walk_surface_handlers(state, 27, 0)
      refute nav_state.workspace.agent_ui.panel.input_focused
      assert nav_state.workspace.agent_ui.panel.focused_transcript_item == {4, 1}

      # k walks backward: {4, 1} -> {4, 0} -> {4, -1} -> {2, -1} -> {1, -1} -> clamp {1, -1}
      {:handled, nav_state} = AgentNav.handle_key(nav_state, ?k, 0)
      assert nav_state.workspace.agent_ui.panel.focused_transcript_item == {4, 0}

      {:handled, nav_state} = AgentNav.handle_key(nav_state, ?k, 0)
      assert nav_state.workspace.agent_ui.panel.focused_transcript_item == {4, -1}

      {:handled, nav_state} = AgentNav.handle_key(nav_state, ?k, 0)
      assert nav_state.workspace.agent_ui.panel.focused_transcript_item == {2, -1}

      {:handled, nav_state} = AgentNav.handle_key(nav_state, ?k, 0)
      assert nav_state.workspace.agent_ui.panel.focused_transcript_item == {1, -1}

      {:handled, nav_state} = AgentNav.handle_key(nav_state, ?k, 0)
      assert nav_state.workspace.agent_ui.panel.focused_transcript_item == {1, -1}

      # j walks forward
      {:handled, nav_state} = AgentNav.handle_key(nav_state, ?j, 0)
      assert nav_state.workspace.agent_ui.panel.focused_transcript_item == {2, -1}

      # G focuses last item and pins to bottom
      {:handled, bottom_state} = AgentNav.handle_key(nav_state, ?G, 0)
      assert bottom_state.workspace.agent_ui.panel.focused_transcript_item == {4, 1}
      assert bottom_state.workspace.agent_ui.panel.scroll.pinned

      # gg focuses first item and scrolls to top even in agent scope with or without active buffer
      top_state = Commands.execute(bottom_state, :move_to_document_start)
      assert top_state.workspace.agent_ui.panel.focused_transcript_item == {1, -1}
      assert top_state.workspace.agent_ui.panel.scroll.offset == 0

      # scope_unfocus_input clears focus when leaving agent scope
      cleared = AgentCommands.scope_unfocus_input(top_state)
      assert cleared.workspace.agent_ui.panel.focused_transcript_item == nil
    end

    test "C-d and C-u keep half-page scrolling without changing focused item" do
      ctrl = MingaEditor.Frontend.Protocol.mod_ctrl()
      messages = [{1, {:user, "Hi"}}, {2, {:assistant, "Hello"}}]

      state =
        state_with_messages(messages, focused_item: {1, -1})
        |> then(fn s ->
          Workflow.install_agent_ui(
            s,
            s.workspace.agent_ui
            |> UIState.record_scroll_metrics(40, 10)
            |> UIState.set_scroll(5)
          )
        end)

      {:handled, down} = AgentNav.handle_key(state, ?d, ctrl)
      assert down.workspace.agent_ui.panel.scroll.offset == 15
      assert down.workspace.agent_ui.panel.focused_transcript_item == {1, -1}

      {:handled, up} = AgentNav.handle_key(down, ?u, ctrl)
      assert up.workspace.agent_ui.panel.scroll.offset == 5
      assert up.workspace.agent_ui.panel.focused_transcript_item == {1, -1}
    end
  end

  describe "RET and za rail toggle" do
    test "RET toggles focused rail and focuses composer on other items" do
      messages = [
        {1, {:user, "Hi"}},
        {2, {:thinking, "Thinking...", true, 200}},
        {3, {:tool_call, ToolCall.new("t1", "read_file", %{})}}
      ]

      on_rail = state_with_messages(messages, focused_item: {2, -1})
      toggled = AgentCommands.scope_activate_focused(on_rail)
      refute toggled.workspace.agent_ui.panel.input_focused
      assert toggled.workspace.agent_ui.panel.rail_toggle_entry_id == 2
      assert toggled.workspace.agent_ui.panel.rail_toggle_gen == 1

      za_toggled = AgentCommands.scope_toggle_focused_rail(toggled)
      assert za_toggled.workspace.agent_ui.panel.rail_toggle_gen == 2

      on_user = state_with_messages(messages, focused_item: {1, -1})

      refute AgentCommands.scope_toggle_focused_rail(on_user).workspace.agent_ui.panel.rail_toggle_gen >
               0

      composing = AgentCommands.scope_activate_focused(on_user)
      assert composing.workspace.agent_ui.panel.input_focused
      assert composing.workspace.agent_ui.panel.focused_transcript_item == nil
    end
  end

  describe "y, Y, open, ga, gp act on the exact focused item" do
    test "scope_copy_code_block and scope_open_code_block target the exact block_index" do
      test_pid = self()

      Mox.stub(Minga.Clipboard.Mock, :write, fn text ->
        send(test_pid, {:clipboard_write, text})
        :ok
      end)

      messages = [
        {1, {:user, "Give me two snippets"}},
        {2,
         {:assistant,
          "First:\n```elixir\n:first_block\n```\nSecond:\n```python\nprint('second')\n```"}}
      ]

      state = state_with_messages(messages, focused_item: {2, 1})

      opened = AgentCommands.scope_open_code_block(state)
      assert BufferProcess.content(opened.workspace.buffers.active) == "print('second')"
      assert BufferProcess.filetype(opened.workspace.buffers.active) == :python

      _copied = AgentCommands.scope_copy_code_block(state)
      assert_receive {:clipboard_write, "print('second')"}

      _copied_msg = AgentCommands.scope_copy_message(state)

      assert_receive {:clipboard_write,
                      "First:\n```elixir\n:first_block\n```\nSecond:\n```python\nprint('second')\n```"}
    end

    test "scope_copy_code_block copies first block for focused reply and message text for user" do
      test_pid = self()

      Mox.stub(Minga.Clipboard.Mock, :write, fn text ->
        send(test_pid, {:clipboard_write, text})
        :ok
      end)

      messages = [
        {1, {:user, "Just text"}},
        {2, {:assistant, "Intro\n```elixir\n:only_block\n```"}}
      ]

      reply_state = state_with_messages(messages, focused_item: {2, -1})
      opened = AgentCommands.scope_open_code_block(reply_state)
      assert BufferProcess.content(opened.workspace.buffers.active) == ":only_block"

      _copied_reply = AgentCommands.scope_copy_code_block(reply_state)
      assert_receive {:clipboard_write, ":only_block"}

      user_state = state_with_messages(messages, focused_item: {1, -1})
      _copied_user = AgentCommands.scope_copy_code_block(user_state)
      assert_receive {:clipboard_write, "Just text"}
    end

    test "scope_copy_code_block no-ops when focused_transcript_item is stale" do
      test_pid = self()

      Mox.stub(Minga.Clipboard.Mock, :write, fn text ->
        send(test_pid, {:clipboard_write, text})
        :ok
      end)

      messages = [{1, {:user, "Hello"}}]
      state = state_with_messages(messages, focused_item: {999, -1})

      _result = AgentCommands.scope_copy_code_block(state)
      refute_receive {:clipboard_write, _}, 50
    end

    test "scope_pin_message toggles pin on exact focused entry_id" do
      {:ok, session} = PinStubSession.start_link(self())
      messages = [{1, {:user, "Pin me"}}, {2, {:assistant, "Other"}}]
      state = state_with_messages(messages, focused_item: {1, -1}, session: session)

      _result = AgentCommands.scope_pin_message(state)
      assert_receive {:stub_toggle_pin, 1}
    end

    test "scope_apply_code_block targets exact focused block_index" do
      dir =
        Path.join(System.tmp_dir!(), "minga_tf_#{System.unique_integer([:positive])}")

      File.mkdir_p!(dir)
      on_exit(fn -> File.rm_rf!(dir) end)
      first_path = Path.join(dir, "first.txt")
      target_path = Path.join(dir, "second.txt")

      messages = [
        {1,
         {:assistant,
          "Update `#{first_path}`:\n```txt\nFIRST\n```\nUpdate `#{target_path}`:\n```txt\nSECOND\n```"}}
      ]

      state = state_with_messages(messages, focused_item: {1, 1})
      _result = AgentCommands.scope_apply_code_block(state)

      assert File.read!(target_path) == "SECOND"
      refute File.exists?(first_path)
    end
  end
end
