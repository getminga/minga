defmodule MingaEditor.Agent.TranscriptFocusWiringTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Test.ScopedInputHelpers
  alias MingaAgent.ToolCall
  alias MingaEditor.Agent.PromptBuffer
  alias MingaEditor.Agent.TranscriptNav
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Agent.UIState.Panel
  alias MingaEditor.Agent.UIState.TranscriptProjection
  alias MingaEditor.Commands.Agent, as: AgentCommands
  alias MingaEditor.Input.AgentNav
  alias MingaEditor.Shell.Traditional.Workflow
  alias Minga.Test.TranscriptFixture

  @ctrl MingaEditor.Frontend.Protocol.mod_ctrl()

  defp sample_messages do
    [
      {:user, "First prompt"},
      {:thinking, "Checking files", true, 250},
      {:tool_call, ToolCall.new("t1", "read_file", %{"path" => "a.ex"})},
      {:assistant, "Reply one:\n```elixir\n:alpha\n```\ntext\n```elixir\n:beta\n```"},
      {:user, "Second prompt"},
      {:assistant, "Reply two:\n```elixir\n:gamma\n```"}
    ]
  end

  defp make_state(opts) do
    state = ScopedInputHelpers.base_state(agentic_active: true)
    messages = Keyword.get(opts, :messages, sample_messages())
    projection = TranscriptFixture.projection(messages)
    {:ok, prompt_buf} = BufferProcess.start_link(content: Keyword.get(opts, :draft, ""))

    ui =
      state.workspace.agent_ui
      |> UIState.replace_panel(
        state.workspace.agent_ui.panel
        |> Map.put(:visible, Keyword.get(opts, :visible, true))
        |> Map.put(:prompt_buffer, prompt_buf)
        |> Panel.install_transcript(projection, :follow)
      )
      |> PromptBuffer.set_input_focused(Keyword.get(opts, :input_focused, false))

    ui =
      case Keyword.get(opts, :offset) do
        nil -> ui
        offset -> UIState.set_scroll(ui, offset)
      end

    state = Workflow.install_agent_ui(state, ui)

    if Keyword.get(opts, :input_focused, false) do
      %{state | workspace: MingaEditor.Session.State.transition_mode(state.workspace, :normal)}
    else
      state
    end
  end

  describe "Esc from composer Normal mode enters transcript navigation" do
    test "walk_surface_handlers with panel.visible: true enters transcript nav cleanly when pinned" do
      state = make_state(input_focused: true, visible: true)
      items = TranscriptNav.items(state.workspace.agent_ui.panel.transcript)

      {:handled, next} = ScopedInputHelpers.walk_surface_handlers(state, 27, 0)

      refute next.workspace.agent_ui.panel.input_focused
      assert next.workspace.agent_ui.panel.focused_transcript_item == TranscriptNav.last(items)
      assert next.workspace.agent_ui.panel.scroll.pinned
    end

    test "scrolled-up Esc focuses the visible item instead of an off-screen latest item" do
      state = make_state(input_focused: true, visible: true, offset: 0)
      items = TranscriptNav.items(state.workspace.agent_ui.panel.transcript)
      {first_id, -1, :user} = hd(items)

      {:handled, next} = ScopedInputHelpers.walk_surface_handlers(state, 27, 0)

      refute next.workspace.agent_ui.panel.input_focused
      assert next.workspace.agent_ui.panel.focused_transcript_item == {first_id, -1}
      refute next.workspace.agent_ui.panel.scroll.pinned
      assert next.workspace.agent_ui.panel.scroll.offset == 0
    end
  end

  describe "gg inside multi-line composer Normal mode" do
    test "moves draft cursor to line 1 instead of navigating the transcript" do
      state =
        make_state(input_focused: true, visible: true, draft: "line one\nline two\nline three")

      prompt_buf = state.workspace.agent_ui.panel.prompt_buffer
      :ok = BufferProcess.move_to(prompt_buf, {2, 0})
      assert {2, 0} = BufferProcess.cursor(prompt_buf)

      {:handled, after_first_g} = ScopedInputHelpers.walk_surface_handlers(state, ?g, 0)
      {:handled, after_second_g} = ScopedInputHelpers.walk_surface_handlers(after_first_g, ?g, 0)

      assert {0, 0} = BufferProcess.cursor(prompt_buf)
      assert after_second_g.workspace.agent_ui.panel.input_focused
      assert after_second_g.workspace.agent_ui.panel.focused_transcript_item == nil
    end
  end

  describe "transcript navigation stepping, paging, gg, G, za, RET, and return to composer" do
    test "Ctrl+d / Ctrl+u clears focus and next j/k steps from viewport" do
      state = make_state(input_focused: false, visible: true, offset: 0)
      items = TranscriptNav.items(state.workspace.agent_ui.panel.transcript)
      last = TranscriptNav.last(items)

      state =
        Workflow.install_agent_ui(
          state,
          UIState.focus_transcript_item(state.workspace.agent_ui, last)
        )

      {:handled, paged} = AgentNav.handle_key(state, ?u, @ctrl)
      assert paged.workspace.agent_ui.panel.focused_transcript_item == nil

      # Viewport is at offset 0 (first item), so stepping forward selects the second item.
      {:handled, stepped} = AgentNav.handle_key(paged, ?j, 0)

      assert stepped.workspace.agent_ui.panel.focused_transcript_item ==
               Enum.at(items, 1) |> then(fn {id, blk, _} -> {id, blk} end)
    end

    test "G focuses last and pins to bottom; gg focuses first and syncs scroll" do
      state = make_state(input_focused: false, visible: true, offset: 0)
      items = TranscriptNav.items(state.workspace.agent_ui.panel.transcript)

      {:handled, bottom} = AgentNav.handle_key(state, ?G, 0)
      assert bottom.workspace.agent_ui.panel.focused_transcript_item == TranscriptNav.last(items)
      assert bottom.workspace.agent_ui.panel.scroll.pinned

      top = AgentCommands.scope_focus_first_item(bottom)
      first = TranscriptNav.first(items)
      assert top.workspace.agent_ui.panel.focused_transcript_item == first

      expected_line =
        TranscriptProjection.start_line(top.workspace.agent_ui.panel.transcript, elem(first, 0)) ||
          0

      assert top.workspace.agent_ui.panel.scroll.offset == expected_line
    end

    test "za and RET toggle a focused rail, and RET on a non-rail focuses the composer" do
      state = make_state(input_focused: false, visible: true)
      items = TranscriptNav.items(state.workspace.agent_ui.panel.transcript)
      {rail_id, -1, :rail} = Enum.find(items, fn {_, _, kind} -> kind == :rail end)
      {user_id, -1, :user} = Enum.find(items, fn {_, _, kind} -> kind == :user end)

      on_rail =
        Workflow.install_agent_ui(
          state,
          UIState.focus_transcript_item(state.workspace.agent_ui, {rail_id, -1})
        )

      after_za = AgentCommands.scope_toggle_focused_rail(on_rail)
      assert after_za.workspace.agent_ui.panel.rail_toggle_entry_id == rail_id
      assert after_za.workspace.agent_ui.panel.rail_toggle_gen == 1

      after_ret_rail = AgentCommands.scope_activate_focused(after_za)
      assert after_ret_rail.workspace.agent_ui.panel.rail_toggle_entry_id == rail_id
      assert after_ret_rail.workspace.agent_ui.panel.rail_toggle_gen == 2
      refute after_ret_rail.workspace.agent_ui.panel.input_focused

      on_user =
        Workflow.install_agent_ui(
          after_ret_rail,
          UIState.focus_transcript_item(after_ret_rail.workspace.agent_ui, {user_id, -1})
        )

      after_ret_user = AgentCommands.scope_activate_focused(on_user)
      assert after_ret_user.workspace.agent_ui.panel.input_focused
      assert after_ret_user.workspace.agent_ui.panel.focused_transcript_item == nil
    end

    test "i returning to composer clears focused_transcript_item" do
      state = make_state(input_focused: false, visible: true)
      items = TranscriptNav.items(state.workspace.agent_ui.panel.transcript)

      focused =
        Workflow.install_agent_ui(
          state,
          UIState.focus_transcript_item(state.workspace.agent_ui, TranscriptNav.first(items))
        )

      {:handled, composing} = ScopedInputHelpers.walk_surface_handlers(focused, ?i, 0)
      assert composing.workspace.agent_ui.panel.input_focused
      assert composing.workspace.agent_ui.panel.focused_transcript_item == nil
    end
  end

  describe "focused-item command routing" do
    test "y and open_code_block act on exact focused code block and ignore stale IDs" do
      state = make_state(input_focused: false, visible: true)
      items = TranscriptNav.items(state.workspace.agent_ui.panel.transcript)

      {reply_id, 1, :code_block} =
        Enum.find(items, fn {_, blk, kind} -> kind == :code_block and blk == 1 end)

      on_second_block =
        Workflow.install_agent_ui(
          state,
          UIState.focus_transcript_item(state.workspace.agent_ui, {reply_id, 1})
        )

      opened = AgentCommands.scope_open_code_block(on_second_block)
      assert BufferProcess.content(opened.workspace.buffers.active) == ":beta"

      # Focused whole reply with -1 opens its first code block.
      on_reply =
        Workflow.install_agent_ui(
          state,
          UIState.focus_transcript_item(state.workspace.agent_ui, {reply_id, -1})
        )

      opened_first = AgentCommands.scope_open_code_block(on_reply)
      assert BufferProcess.content(opened_first.workspace.buffers.active) == ":alpha"

      # Focused user prompt is a no-op for code-block commands.
      {user_id, -1, :user} = Enum.find(items, fn {_, _, kind} -> kind == :user end)

      on_user =
        Workflow.install_agent_ui(
          state,
          UIState.focus_transcript_item(state.workspace.agent_ui, {user_id, -1})
        )

      assert AgentCommands.scope_open_code_block(on_user) == on_user
      assert AgentCommands.scope_copy_code_block(on_user) == on_user

      # Stale ID is a strict no-op (never falls back to scroll position).
      stale =
        Workflow.install_agent_ui(
          state,
          UIState.focus_transcript_item(state.workspace.agent_ui, {999_999, 0})
        )

      assert AgentCommands.scope_open_code_block(stale) == stale
      assert AgentCommands.scope_copy_code_block(stale) == stale
      assert AgentCommands.scope_copy_message(stale) == stale
      assert AgentCommands.scope_apply_code_block(stale) == stale
    end

    test "scrolled-up Esc + scope_open_code_block targets the visible reply, not off-screen latest" do
      messages = [
        {:assistant, "First:\n```elixir\n:visible\n```"},
        {:user, "Filler\n" <> String.duplicate("line\n", 15)},
        {:assistant, "Latest:\n```elixir\n:offscreen\n```"}
      ]

      state = make_state(messages: messages, input_focused: true, visible: true, offset: 0)
      {:handled, nav} = ScopedInputHelpers.walk_surface_handlers(state, 27, 0)
      opened = AgentCommands.scope_open_code_block(nav)
      assert BufferProcess.content(opened.workspace.buffers.active) == ":visible"
    end
  end
end
