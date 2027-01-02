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

    test "after Esc at bottom, a newly arrived reply with a code block advances focus so open_code_block targets it" do
      base_messages = [
        {:user, "Question"},
        {:assistant, "Initial reply:\n```elixir\n:old\n```"}
      ]

      state = make_state(messages: base_messages, input_focused: true, visible: true)
      {:handled, nav} = ScopedInputHelpers.walk_surface_handlers(state, 27, 0)
      assert nav.workspace.agent_ui.panel.scroll.pinned
      base_projection = nav.workspace.agent_ui.panel.transcript

      grown_messages = [
        {:user, "Question"},
        {:assistant, "Initial reply:\n```elixir\n:old\n```"},
        {:assistant, "Updated reply:\n```elixir\n:fresh\n```"}
      ]

      grown =
        TranscriptFixture.projection(grown_messages, message_ids: [{1, nil}, {2, nil}, {3, nil}])
        |> Map.put(:generation, base_projection.generation)

      updated_panel = Panel.install_transcript(nav.workspace.agent_ui.panel, grown, :keep)

      after_stream =
        Workflow.install_agent_ui(
          nav,
          UIState.replace_panel(nav.workspace.agent_ui, updated_panel)
        )

      assert after_stream.workspace.agent_ui.panel.focused_transcript_item == {3, 0}
      opened = AgentCommands.scope_open_code_block(after_stream)
      assert BufferProcess.content(opened.workspace.buffers.active) == ":fresh"
    end

    test "GuiActionHandler chat_scrolled_away_from_bottom + chat_visible_anchor targets exact code block in a 172-line 4-block reply" do
      alias MingaEditor.Handlers.GuiActionHandler

      filler = fn label ->
        Enum.map_join(1..30, "\n", fn i -> "#{label} prose line #{i}" end)
      end

      long_reply =
        Enum.join(
          [
            filler.("intro"),
            "```elixir\n:block_zero\n```",
            filler.("between1"),
            "```elixir\n:block_one\n```",
            filler.("between2"),
            "```elixir\n:block_two\n```",
            filler.("between3"),
            "```elixir\n:block_three\n```",
            filler.("outro")
          ],
          "\n"
        )

      messages = [
        {:user, "Write a long guide"},
        {:assistant, long_reply},
        {:user, "Follow up"},
        {:assistant, "Final short answer:\n```elixir\n:final\n```"}
      ]

      state = make_state(messages: messages, input_focused: true, visible: true)
      epoch = TranscriptProjection.presentation_epoch(state.workspace.agent_ui.panel.transcript)

      [{user_id, -1, :user}, {reply_id, -1, :reply} | _rest] =
        TranscriptNav.items(state.workspace.agent_ui.panel.transcript)

      assert user_id > 0

      scrolled =
        state
        |> GuiActionHandler.dispatch(:chat_scrolled_away_from_bottom)
        |> GuiActionHandler.dispatch({:chat_visible_anchor, epoch, reply_id, 2})

      refute scrolled.workspace.agent_ui.panel.scroll.pinned
      assert scrolled.workspace.agent_ui.panel.viewport_anchor == {reply_id, 2}

      {:handled, nav} = ScopedInputHelpers.walk_surface_handlers(scrolled, 27, 0)
      assert nav.workspace.agent_ui.panel.focused_transcript_item == {reply_id, 2}

      opened = AgentCommands.scope_open_code_block(nav)
      assert BufferProcess.content(opened.workspace.buffers.active) == ":block_two"

      # Stepping forward with j moves from block 2 to block 3 of the same reply.
      {:handled, stepped} = AgentNav.handle_key(nav, ?j, 0)
      assert stepped.workspace.agent_ui.panel.focused_transcript_item == {reply_id, 3}

      opened_next = AgentCommands.scope_open_code_block(stepped)
      assert BufferProcess.content(opened_next.workspace.buffers.active) == ":block_three"
    end

    test "scroll_gen increments on Ctrl+d, Ctrl+u, G, and gg even when focused_transcript_item is unchanged" do
      state = make_state(input_focused: true, visible: true)
      {:handled, nav} = ScopedInputHelpers.walk_surface_handlers(state, 27, 0)
      focused_at_bottom = nav.workspace.agent_ui.panel.focused_transcript_item
      assert nav.workspace.agent_ui.panel.scroll_gen == 0

      # Wheel up (unpin), then press G: focus stays on the same item, yet scroll_gen advances with :bottom.
      wheeled =
        Workflow.install_agent_ui(nav, UIState.set_pinned(nav.workspace.agent_ui, false))

      {:handled, after_g} = AgentNav.handle_key(wheeled, ?G, 0)
      assert after_g.workspace.agent_ui.panel.focused_transcript_item == focused_at_bottom
      assert after_g.workspace.agent_ui.panel.scroll_cmd == :bottom
      assert after_g.workspace.agent_ui.panel.scroll_gen == 1

      {:handled, after_u} = AgentNav.handle_key(after_g, ?u, @ctrl)
      assert after_u.workspace.agent_ui.panel.scroll_cmd == :page_up
      assert after_u.workspace.agent_ui.panel.scroll_gen == 2

      {:handled, after_d} = AgentNav.handle_key(after_u, ?d, @ctrl)
      assert after_d.workspace.agent_ui.panel.scroll_cmd == :page_down
      assert after_d.workspace.agent_ui.panel.scroll_gen == 3

      after_gg = AgentCommands.scope_focus_first_item(after_d)
      assert after_gg.workspace.agent_ui.panel.scroll_cmd == :top
      assert after_gg.workspace.agent_ui.panel.scroll_gen == 4
    end

    test "Ctrl+d while already pinned keeps scroll pinned without emitting page_down so k and Esc focus the last item" do
      messages =
        for i <- 1..30 do
          if rem(i, 2) == 1, do: {:user, "Prompt #{i}"}, else: {:assistant, "Reply #{i}"}
        end

      state = make_state(messages: messages, input_focused: false, visible: true)
      items = TranscriptNav.items(state.workspace.agent_ui.panel.transcript)
      assert Enum.count(items) == 30
      {last_id, last_block, _kind} = Enum.at(items, 29)

      pinned_ui =
        state.workspace.agent_ui
        |> UIState.record_scroll_metrics(120, 40)
        |> UIState.scroll_to_bottom()
        |> UIState.focus_transcript_item({last_id, last_block})

      pinned = Workflow.install_agent_ui(state, pinned_ui)
      assert pinned.workspace.agent_ui.panel.scroll.pinned
      assert pinned.workspace.agent_ui.panel.scroll_gen == 0

      {:handled, after_d} = AgentNav.handle_key(pinned, ?d, @ctrl)
      assert after_d.workspace.agent_ui.panel.scroll.pinned
      assert after_d.workspace.agent_ui.panel.scroll_cmd == :none
      assert after_d.workspace.agent_ui.panel.scroll_gen == 0
      assert after_d.workspace.agent_ui.panel.focused_transcript_item == nil

      {:handled, after_k} = AgentNav.handle_key(after_d, ?k, 0)
      assert after_k.workspace.agent_ui.panel.focused_transcript_item == {last_id, last_block}

      after_esc =
        after_d
        |> then(
          &Workflow.install_agent_ui(
            &1,
            PromptBuffer.set_input_focused(&1.workspace.agent_ui, true)
          )
        )
        |> then(
          &%{&1 | workspace: MingaEditor.Session.State.transition_mode(&1.workspace, :normal)}
        )
        |> then(fn s ->
          {:handled, next} = ScopedInputHelpers.walk_surface_handlers(s, 27, 0)
          next
        end)

      assert after_esc.workspace.agent_ui.panel.focused_transcript_item == {last_id, last_block}
    end
  end

  describe "targeted transcript code and message execute_command actions (#6754)" do
    test "targets the exact code block or message without relying on focus and rejects stale epochs or malformed payloads" do
      messages = [
        {:user, "Update lib/demo.ex"},
        {:assistant,
         "Update `lib/first.ex`:\n```elixir\n:first_block\n```\nAnd `lib/second.ex`:\n```elixir\n:second_block\n```"}
      ]

      state = make_state(messages: messages, input_focused: true, visible: true, offset: 0)
      epoch = TranscriptProjection.presentation_epoch(state.workspace.agent_ui.panel.transcript)

      [{user_id, -1, :user}, {reply_id, -1, :reply} | _] =
        TranscriptNav.items(state.workspace.agent_ui.panel.transcript)

      # Clicking Copy/Apply on block 1 targets block 1 even when block 0 is focused, keeping composer focus intact.
      focused_first =
        Workflow.install_agent_ui(
          state,
          UIState.focus_transcript_item(state.workspace.agent_ui, {reply_id, 0})
        )

      # Malformed or stale epoch commands are strict no-ops.
      for cmd <- [
            "agent_copy_code_block:#{epoch + 1}:#{reply_id}:1",
            "agent_copy_code_block:#{epoch}:#{reply_id}:99",
            "agent_copy_code_block:#{epoch}:0:0",
            "agent_copy_code_block:notanint",
            "agent_copy_code_block:+1:#{reply_id}:0",
            "agent_copy_message:#{epoch + 1}:#{user_id}",
            "agent_copy_message:#{epoch}:0",
            "agent_apply_code_block:#{epoch + 1}:#{reply_id}:1",
            "agent_apply_code_block:#{epoch}:#{reply_id}:99"
          ] do
        assert MingaEditor.Handlers.GuiActionHandler.dispatch(
                 focused_first,
                 {:execute_command, cmd}
               ) == focused_first
      end

      assert AgentCommands.copy_code_block_at(focused_first, epoch + 1, reply_id, 1) ==
               focused_first

      assert AgentCommands.copy_message_at(focused_first, epoch + 1, user_id) == focused_first

      assert AgentCommands.apply_code_block_at(focused_first, epoch + 1, reply_id, 1) ==
               focused_first

      # Copy and message commands preserve composer focus state verbatim.
      after_copy =
        MingaEditor.Handlers.GuiActionHandler.dispatch(
          focused_first,
          {:execute_command, "agent_copy_code_block:#{epoch}:#{reply_id}:1"}
        )

      assert after_copy.workspace.agent_ui.panel.input_focused ==
               focused_first.workspace.agent_ui.panel.input_focused

      assert after_copy.workspace.agent_ui.panel.focused_transcript_item == {reply_id, 0}

      after_msg =
        MingaEditor.Handlers.GuiActionHandler.dispatch(
          focused_first,
          {:execute_command, "agent_copy_message:#{epoch}:#{user_id}"}
        )

      assert after_msg.workspace.agent_ui.panel.input_focused ==
               focused_first.workspace.agent_ui.panel.input_focused

      # Direct apply targets block 1 even when block 0 is focused.
      tmp_dir = Path.join(System.tmp_dir!(), "minga_6754_#{System.unique_integer([:positive])}")
      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf(tmp_dir) end)
      target_first = Path.join(tmp_dir, "first.ex")
      target_abs = Path.join(tmp_dir, "second.ex")

      apply_state =
        make_state(
          messages: [
            {:assistant,
             "First `#{target_first}`:\n```elixir\n:first_block\n```\nSecond `#{target_abs}`:\n```elixir\n:new_second\n```"}
          ],
          input_focused: false,
          visible: true,
          offset: 0
        )

      apply_epoch =
        TranscriptProjection.presentation_epoch(apply_state.workspace.agent_ui.panel.transcript)

      [{apply_reply_id, -1, :reply} | _] =
        TranscriptNav.items(apply_state.workspace.agent_ui.panel.transcript)

      apply_conv = MingaEditor.State.Conversation.new("conv-6754", apply_state.workspace.agent_ui)

      apply_state =
        apply_state
        |> MingaEditor.State.Conversations.open(apply_conv)
        |> MingaEditor.State.Conversations.remember("conv-6754")

      after_apply =
        MingaEditor.Handlers.GuiActionHandler.dispatch(
          apply_state,
          {:execute_command, "agent_apply_code_block:#{apply_epoch}:#{apply_reply_id}:1"}
        )

      assert after_apply.workspace.agent_ui.panel.input_focused == false
      assert File.read!(target_abs) == ":new_second"
      refute File.exists?(target_first)
    end

    test "applies a code block from a visible chat split while an adjacent editor window is focused" do
      tmp_dir =
        Path.join(System.tmp_dir!(), "minga_6754_split_#{System.unique_integer([:positive])}")

      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf(tmp_dir) end)
      target_first = Path.join(tmp_dir, "first.ex")
      target_second = Path.join(tmp_dir, "second.ex")

      split_state =
        make_state(
          messages: [
            {:assistant,
             "First `#{target_first}`:\n```elixir\n:first_split\n```\nSecond `#{target_second}`:\n```elixir\n:second_split\n```"}
          ],
          input_focused: false,
          visible: true,
          offset: 0
        )

      epoch =
        TranscriptProjection.presentation_epoch(split_state.workspace.agent_ui.panel.transcript)

      [{reply_id, -1, :reply} | _] =
        TranscriptNav.items(split_state.workspace.agent_ui.panel.transcript)

      conv = MingaEditor.State.Conversation.new("conv-split", split_state.workspace.agent_ui)
      editor_win_id = split_state.workspace.windows.active
      orig_win = Map.fetch!(split_state.workspace.windows.map, editor_win_id)
      editor_win = %{orig_win | content: {:buffer, split_state.workspace.buffers.active}}
      chat_win_id = editor_win_id + 1

      chat_win = %MingaEditor.Window{
        id: chat_win_id,
        content: {:agent_chat, "conv-split"},
        viewport: editor_win.viewport
      }

      windows = %{
        split_state.workspace.windows
        | map:
            split_state.workspace.windows.map
            |> Map.put(editor_win_id, editor_win)
            |> Map.put(chat_win_id, chat_win)
      }

      split_state =
        split_state
        |> MingaEditor.State.Conversations.open(conv)
        |> MingaEditor.State.Conversations.remember("conv-split")
        |> then(fn s -> %{s | workspace: %{s.workspace | windows: windows}} end)

      # Adjacent editor window stays focused; focused_id/1 is nil while chat is displayed.
      assert MingaEditor.State.Conversations.focused_id(split_state) == nil

      after_apply =
        MingaEditor.Handlers.GuiActionHandler.dispatch(
          split_state,
          {:execute_command, "agent_apply_code_block:#{epoch}:#{reply_id}:1"}
        )

      assert after_apply.workspace.windows.active == editor_win_id
      assert File.read!(target_second) == ":second_split"
      refute File.exists?(target_first)
    end

    test "resolves relative apply paths against the conversation's local working folder and refuses unavailable or remote folders" do
      tmp_dir =
        Path.join(System.tmp_dir!(), "minga_6754_rel_#{System.unique_integer([:positive])}")

      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf(tmp_dir) end)

      put_chat_conv = fn state, conv ->
        chat_win = Map.fetch!(state.workspace.windows.map, 2)

        windows = %{
          state.workspace.windows
          | map:
              Map.put(state.workspace.windows.map, 2, %{
                chat_win
                | content: {:agent_chat, conv.id}
              })
        }

        state
        |> MingaEditor.State.Conversations.open(conv)
        |> MingaEditor.State.Conversations.remember(conv.id)
        |> then(fn s -> %{s | workspace: %{s.workspace | windows: windows}} end)
      end

      folder_rel = "lib/from_folder.ex"

      folder_state =
        make_state(
          messages: [{:assistant, "Write `#{folder_rel}`:\n```elixir\n:from_folder\n```"}],
          input_focused: false,
          visible: true,
          offset: 0
        )

      epoch =
        TranscriptProjection.presentation_epoch(folder_state.workspace.agent_ui.panel.transcript)

      [{reply_id, -1, :reply} | _] =
        TranscriptNav.items(folder_state.workspace.agent_ui.panel.transcript)

      folder_conv =
        MingaEditor.State.Conversation.new("conv-folder", folder_state.workspace.agent_ui, nil)
        |> MingaEditor.State.Conversation.set_working_folder({:folder, tmp_dir})

      _after_folder =
        folder_state
        |> put_chat_conv.(folder_conv)
        |> MingaEditor.Handlers.GuiActionHandler.dispatch(
          {:execute_command, "agent_apply_code_block:#{epoch}:#{reply_id}:0"}
        )

      assert File.read!(Path.join(tmp_dir, folder_rel)) == ":from_folder"

      unavail_rel = "lib/from_unavail.ex"

      unavail_state =
        make_state(
          messages: [{:assistant, "Write `#{unavail_rel}`:\n```elixir\n:from_unavail\n```"}],
          input_focused: false,
          visible: true,
          offset: 0
        )

      unavail_epoch =
        TranscriptProjection.presentation_epoch(unavail_state.workspace.agent_ui.panel.transcript)

      [{unavail_reply_id, -1, :reply} | _] =
        TranscriptNav.items(unavail_state.workspace.agent_ui.panel.transcript)

      unavailable_conv =
        MingaEditor.State.Conversation.new("conv-unavail", unavail_state.workspace.agent_ui, nil)
        |> MingaEditor.State.Conversation.set_working_folder({:unavailable, :not_recorded})

      after_unavailable =
        unavail_state
        |> put_chat_conv.(unavailable_conv)
        |> MingaEditor.Handlers.GuiActionHandler.dispatch(
          {:execute_command, "agent_apply_code_block:#{unavail_epoch}:#{unavail_reply_id}:0"}
        )

      assert after_unavailable.shell_runtime.state.notice.message ==
               "No local working folder is available to apply this code block."

      refute File.exists?(Path.join(tmp_dir, unavail_rel))

      remote_rel = "lib/from_remote.ex"

      remote_state =
        make_state(
          messages: [{:assistant, "Write `#{remote_rel}`:\n```elixir\n:from_remote\n```"}],
          input_focused: false,
          visible: true,
          offset: 0
        )

      remote_epoch =
        TranscriptProjection.presentation_epoch(remote_state.workspace.agent_ui.panel.transcript)

      [{remote_reply_id, -1, :reply} | _] =
        TranscriptNav.items(remote_state.workspace.agent_ui.panel.transcript)

      remote_conv =
        MingaEditor.State.Conversation.new("conv-remote", remote_state.workspace.agent_ui, nil)
        |> Map.put(
          :remote_session,
          MingaEditor.State.Conversation.RemoteSession.new("host-a", "remote-1")
        )
        |> MingaEditor.State.Conversation.set_working_folder({:folder, tmp_dir})

      after_remote =
        remote_state
        |> put_chat_conv.(remote_conv)
        |> MingaEditor.Handlers.GuiActionHandler.dispatch(
          {:execute_command, "agent_apply_code_block:#{remote_epoch}:#{remote_reply_id}:0"}
        )

      assert after_remote.shell_runtime.state.notice.message ==
               "Cannot apply a relative file path in a remote conversation."

      refute File.exists?(Path.join(tmp_dir, remote_rel))
    end

    test "refuses Apply in read-only Saved Sessions previews while keeping Copy available" do
      tmp_dir =
        Path.join(System.tmp_dir!(), "minga_6754_ro_#{System.unique_integer([:positive])}")

      File.mkdir_p!(tmp_dir)
      on_exit(fn -> File.rm_rf(tmp_dir) end)

      put_chat_conv = fn state, conv ->
        chat_win = Map.fetch!(state.workspace.windows.map, 2)

        windows = %{
          state.workspace.windows
          | map:
              Map.put(state.workspace.windows.map, 2, %{
                chat_win
                | content: {:agent_chat, conv.id}
              })
        }

        state
        |> MingaEditor.State.Conversations.open(conv)
        |> MingaEditor.State.Conversations.remember(conv.id)
        |> then(fn s -> %{s | workspace: %{s.workspace | windows: windows}} end)
      end

      rel_target = "lib/from_peek.ex"
      abs_target = Path.join(tmp_dir, "abs_peek.ex")

      state =
        make_state(
          messages: [
            {:assistant,
             "Relative `#{rel_target}`:\n```elixir\n:ro_rel\n```\nAbsolute `#{abs_target}`:\n```elixir\n:ro_abs\n```"}
          ],
          input_focused: false,
          visible: true,
          offset: 0
        )

      epoch = TranscriptProjection.presentation_epoch(state.workspace.agent_ui.panel.transcript)

      [{reply_id, -1, :reply} | _] =
        TranscriptNav.items(state.workspace.agent_ui.panel.transcript)

      peek_conv =
        MingaEditor.State.Conversation.new("conv-peek", state.workspace.agent_ui, tmp_dir)
        |> MingaEditor.State.Conversation.set_working_folder({:project, tmp_dir})
        |> MingaEditor.State.Conversation.set_read_only_peek("other-project")

      peek_state = put_chat_conv.(state, peek_conv)

      after_rel =
        MingaEditor.Handlers.GuiActionHandler.dispatch(
          peek_state,
          {:execute_command, "agent_apply_code_block:#{epoch}:#{reply_id}:0"}
        )

      assert after_rel.shell_runtime.state.notice.message ==
               "Cannot apply code blocks in a read-only preview."

      refute File.exists?(Path.join(tmp_dir, rel_target))

      after_abs =
        MingaEditor.Handlers.GuiActionHandler.dispatch(
          peek_state,
          {:execute_command, "agent_apply_code_block:#{epoch}:#{reply_id}:1"}
        )

      assert after_abs.shell_runtime.state.notice.message ==
               "Cannot apply code blocks in a read-only preview."

      refute File.exists?(abs_target)

      # Copy stays available in a read-only preview.
      defmodule PeekClipboardPortStub do
        use GenServer

        @spec start_link(pid()) :: GenServer.on_start()
        def start_link(test_pid), do: GenServer.start_link(__MODULE__, test_pid)

        @impl true
        def init(test_pid), do: {:ok, test_pid}

        @impl true
        def handle_call({:send_commands, cmds}, _from, test_pid) do
          send(test_pid, {:peek_sent_commands, cmds})
          {:reply, :accepted, test_pid}
        end
      end

      {:ok, port} = PeekClipboardPortStub.start_link(self())
      on_exit(fn -> if Process.alive?(port), do: GenServer.stop(port) end)

      gui_peek = %{
        peek_state
        | frontend: %{peek_state.frontend | backend: :gtk, port_manager: port}
      }

      _after_copy =
        MingaEditor.Handlers.GuiActionHandler.dispatch(
          gui_peek,
          {:execute_command, "agent_copy_code_block:#{epoch}:#{reply_id}:0"}
        )

      expected_copy =
        MingaEditor.Frontend.Protocol.GUI.encode_clipboard_write(":ro_rel", :general)

      assert_receive {:peek_sent_commands, [^expected_copy]}
    end

    test "routes GUI and GTK code-block copies through Frontend.clipboard_write instead of OS clipboard" do
      defmodule ClipboardPortStub do
        use GenServer

        @spec start_link(pid(), :accepted | :unwritable) :: GenServer.on_start()
        def start_link(test_pid, reply) do
          GenServer.start_link(__MODULE__, {test_pid, reply})
        end

        @impl true
        def init(state), do: {:ok, state}

        @impl true
        def handle_call({:send_commands, cmds}, _from, {test_pid, reply} = state) do
          send(test_pid, {:sent_commands, cmds})
          {:reply, reply, state}
        end
      end

      for {backend, reply} <- [{:gui, :accepted}, {:gtk, :accepted}, {:gtk, :unwritable}] do
        {:ok, port} = ClipboardPortStub.start_link(self(), reply)
        on_exit(fn -> if Process.alive?(port), do: GenServer.stop(port) end)

        state =
          make_state(
            messages: [{:assistant, "Snippet:\n```elixir\n:copy_me_#{backend}_#{reply}\n```"}],
            input_focused: true,
            visible: true,
            offset: 0
          )

        state = %{state | frontend: %{state.frontend | backend: backend, port_manager: port}}
        epoch = TranscriptProjection.presentation_epoch(state.workspace.agent_ui.panel.transcript)

        [{reply_id, -1, :reply} | _] =
          TranscriptNav.items(state.workspace.agent_ui.panel.transcript)

        _next =
          MingaEditor.Handlers.GuiActionHandler.dispatch(
            state,
            {:execute_command, "agent_copy_code_block:#{epoch}:#{reply_id}:0"}
          )

        expected =
          MingaEditor.Frontend.Protocol.GUI.encode_clipboard_write(
            ":copy_me_#{backend}_#{reply}",
            :general
          )

        assert_receive {:sent_commands, [^expected]}
      end
    end
  end
end
