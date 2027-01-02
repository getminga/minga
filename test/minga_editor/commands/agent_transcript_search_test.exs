defmodule MingaEditor.Commands.AgentTranscriptSearchTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias Minga.Test.TranscriptFixture
  alias MingaAgent.ToolCall
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Agent.UIState.Panel
  alias MingaEditor.Frontend.Emit.Context
  alias MingaEditor.Input.Router
  alias MingaEditor.Layout
  alias MingaEditor.MinibufferData
  alias MingaEditor.RenderModel.UI.AgentChatBuilder
  alias MingaEditor.RenderPipeline.Content
  alias MingaEditor.RenderPipeline.Input, as: RenderInput
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.Workflow
  alias MingaEditor.State.Conversation
  alias MingaEditor.State.Conversations
  alias MingaEditor.State.Search, as: SearchData
  alias MingaEditor.State.Windows
  alias MingaEditor.Viewport
  alias MingaEditor.Window

  @draft "unsent composer draft"

  defp type_keys(state, chars) when is_binary(chars) do
    chars
    |> String.to_charlist()
    |> Enum.reduce(state, fn cp, acc -> Router.route_key(acc, cp, 0) end)
  end

  defp build_chat_model(state) do
    input = state |> RenderInput.from_editor_state() |> Layout.put()
    {[_content], _cursor, input} = Content.build_agent_chat_content(input, Layout.get(input))
    input |> Context.from_input() |> AgentChatBuilder.build()
  end

  defp conversation_state(opts) do
    has_file_buffer? = Keyword.get(opts, :with_file_buffer?, false)
    pinned? = Keyword.get(opts, :pinned?, true)

    messages =
      Keyword.get(opts, :messages, [
        {:user, "Please find needle in the repo"},
        {:thinking, "Inspecting files first", true, 120},
        {:tool_call,
         ToolCall.new("t1", "read_file", %{"path" => "lib/alpha.ex"})
         |> ToolCall.complete("alpha output")},
        {:tool_call,
         ToolCall.new("t2", "grep", %{"pattern" => "needle"})
         |> ToolCall.complete("lib/alpha.ex:10: found needle")},
        {:assistant,
         "Prose summary\n```elixir\ndef ok, do: :ok\n```\nSecond block:\n```elixir\ndef match_fn, do: :needle\n```"}
      ])

    ids = Enum.with_index(messages, fn _msg, idx -> {idx + 1, nil} end)
    projection = TranscriptFixture.projection(messages, message_ids: ids)

    prompt =
      start_supervised!({Buffer, [content: @draft]},
        id: {:search_prompt_buf, make_ref()}
      )

    scroll =
      if pinned?,
        do: Minga.Editing.set_pinned(Minga.Editing.Scroll.new(0), true),
        else: Minga.Editing.Scroll.new(0)

    panel =
      Panel.new()
      |> Map.put(:prompt_buffer, prompt)
      |> Map.put(:input_focused, false)
      |> Map.put(:scroll, scroll)
      |> Map.put(:transcript, projection)

    ui = %UIState{panel: panel}

    base_opts =
      if has_file_buffer? do
        [content: "file line one\nneedle in file\nfile line three", backend: :gui]
      else
        [buffer: nil, backend: :gui]
      end

    state =
      TestHelpers.base_state(base_opts)
      |> Workflow.install_agent_ui(ui)

    win_id = state.workspace.windows.active

    chat_window =
      Window.new_agent_chat(win_id, "conv-1", Viewport.new(24, 80), nil)
      |> then(&%{&1 | pinned: pinned?})

    windows = Windows.replace_window(state.workspace.windows, win_id, chat_window)

    workspace =
      state.workspace
      |> SessionState.set_windows(windows)
      |> SessionState.set_keymap_scope(:agent)
      |> SessionState.transition_mode(:normal)

    state = %{state | workspace: workspace}

    if has_file_buffer? do
      buf = state.workspace.buffers.active
      Buffer.move_to(buf, {0, 0})
      search = SearchData.record(state.workspace.search, "in file", :forward)
      %{state | workspace: SessionState.set_search(state.workspace, search)}
    else
      state
    end
  end

  describe "AC 1 & AC 4: / searches transcript in full-window and split conversations" do
    test "pressing / opens search prompt, searches user/tool/assistant/code blocks, focuses and scrolls incrementally with no file buffer open" do
      state = conversation_state(with_file_buffer?: false)
      assert state.workspace.buffers.active == nil

      # Press / to enter search prompt
      state = Router.route_key(state, ?/, 0)
      assert Minga.Editing.mode(state) == :search
      assert MinibufferData.from_state(state).visible
      assert MinibufferData.from_state(state).prompt == "/"

      # Type "needle" -> finds 3 matches (user #1, rail tool #4 -> anchor #2, assistant code block #5/1)
      state = type_keys(state, "needle")
      assert state.workspace.editing.mode_state.no_match? == false
      assert MinibufferData.from_state(state).context == "1 of 3"
      assert state.workspace.agent_ui.panel.focused_transcript_item == {1, -1}
      assert state.workspace.agent_ui.panel.scroll.pinned == false

      # Verify render model emits transcript_focus even while minibuffer :search is active
      model = build_chat_model(state)
      assert model.transcript_focus.focused_entry_id == 1
      assert model.transcript_focus.focused_block_index == -1

      # Press Enter to confirm
      state = Router.route_key(state, 13, 0)
      assert Minga.Editing.mode(state) == :normal
      assert state.workspace.agent_ui.panel.search.input_active == false
      assert [_, _, _] = state.workspace.agent_ui.panel.search.matches
    end

    test "searching a visible tool summary (file path / sentence) matches and focuses the enclosing activity rail" do
      state = conversation_state(with_file_buffer?: false)

      state =
        state
        |> Router.route_key(?/, 0)
        |> type_keys("lib/alpha.ex")
        |> Router.route_key(13, 0)

      # Tool #3 is inside the rail anchored at entry #2
      assert state.workspace.agent_ui.panel.focused_transcript_item == {2, -1}
    end
  end

  describe "AC 2: n and N navigation with wrap notices and background buffer isolation" do
    test "n and N cycle through matches, wrap with status notices, and leave background buffer cursor and search untouched" do
      state = conversation_state(with_file_buffer?: true)
      bg_buf = state.workspace.buffers.active
      original_bg_cursor = Buffer.cursor(bg_buf)
      original_bg_search = state.workspace.search

      state =
        state
        |> Router.route_key(?/, 0)
        |> type_keys("needle")
        |> Router.route_key(13, 0)

      # Match 0: user prompt {1, -1}
      assert state.workspace.agent_ui.panel.focused_transcript_item == {1, -1}

      # n -> Match 1: tool #4 inside rail anchored at {2, -1}
      state = Router.route_key(state, ?n, 0)
      assert state.workspace.agent_ui.panel.focused_transcript_item == {2, -1}
      assert NoticeWorkflow.message(state) == "Match 2 of 3"

      # n -> Match 2: fenced code block 1 inside assistant reply #5 -> {5, 1}
      state = Router.route_key(state, ?n, 0)
      assert state.workspace.agent_ui.panel.focused_transcript_item == {5, 1}
      assert NoticeWorkflow.message(state) == "Match 3 of 3"

      # n -> wraps to Match 0 with wrap notice
      state = Router.route_key(state, ?n, 0)
      assert state.workspace.agent_ui.panel.focused_transcript_item == {1, -1}
      assert NoticeWorkflow.message(state) == "Search hit BOTTOM, continuing at TOP (1 of 3)"

      # N -> wraps back to Match 2 with wrap notice
      state = Router.route_key(state, ?N, 0)
      assert state.workspace.agent_ui.panel.focused_transcript_item == {5, 1}
      assert NoticeWorkflow.message(state) == "Search hit TOP, continuing at BOTTOM (3 of 3)"

      # Background file buffer's cursor and search state remain completely untouched
      assert Buffer.cursor(bg_buf) == original_bg_cursor
      assert state.workspace.search == original_bg_search
    end

    test "zero matches and missing prior search show status notices without touching background buffer" do
      state = conversation_state(with_file_buffer?: true)
      bg_buf = state.workspace.buffers.active

      # n before any search
      no_prior = Router.route_key(state, ?n, 0)
      assert NoticeWorkflow.message(no_prior) == "No previous search pattern"
      assert Buffer.cursor(bg_buf) == {0, 0}

      # /absent + Enter
      typed = state |> Router.route_key(?/, 0) |> type_keys("absent")
      assert typed.workspace.editing.mode_state.no_match? == true
      assert MinibufferData.from_state(typed).context == "no matches in this conversation"

      confirmed = Router.route_key(typed, 13, 0)
      assert Minga.Editing.mode(confirmed) == :normal
      assert confirmed.workspace.agent_ui.panel.search == nil
      assert NoticeWorkflow.message(confirmed) == "No matches for “absent” in this conversation"
      assert Buffer.cursor(bg_buf) == {0, 0}
    end
  end

  describe "AC 3: Esc cancels cleanly and preserves unsent composer draft" do
    test "Esc cancels search, returns focus to conversation, restores scroll/pin/focus, and keeps unsent draft" do
      state = conversation_state(with_file_buffer?: true, pinned?: true)
      prompt_buf = state.workspace.agent_ui.panel.prompt_buffer

      searched =
        state
        |> Router.route_key(?/, 0)
        |> type_keys("needle")

      # Incremental search moved focus and unpinned
      assert searched.workspace.agent_ui.panel.focused_transcript_item == {1, -1}
      assert searched.workspace.agent_ui.panel.scroll.pinned == false

      # Esc cancels search
      cancelled = Router.route_key(searched, 27, 0)
      assert Minga.Editing.mode(cancelled) == :normal
      assert cancelled.workspace.keymap_scope == :agent
      assert cancelled.workspace.agent_ui.panel.input_focused == false
      assert cancelled.workspace.agent_ui.panel.search == nil
      assert cancelled.workspace.agent_ui.panel.focused_transcript_item == nil
      assert cancelled.workspace.agent_ui.panel.scroll.pinned == true
      assert cancelled.workspace.agent_ui.panel.scroll_cmd == :bottom
      assert cancelled.workspace.agent_ui.panel.scroll_gen > 0
      assert Buffer.content(prompt_buf) == @draft
    end

    test "Esc after unpinned pre-search scroll restores saved offset, anchor, and prior focus cleanly" do
      state = conversation_state(with_file_buffer?: true, pinned?: false)

      state =
        update_in(state.workspace.agent_ui, fn ui ->
          epoch =
            MingaEditor.Agent.UIState.TranscriptProjection.presentation_epoch(ui.panel.transcript)

          ui
          |> UIState.set_viewport_anchor(epoch, 2, -1)
          |> UIState.focus_transcript_item(nil)
        end)

      pre_scroll = state.workspace.agent_ui.panel.scroll.offset
      assert pre_scroll == 2

      searched =
        state
        |> Router.route_key(?/, 0)
        |> type_keys("needle")

      assert searched.workspace.agent_ui.panel.focused_transcript_item == {1, -1}

      cancelled = Router.route_key(searched, 27, 0)
      assert cancelled.workspace.agent_ui.panel.scroll.pinned == false
      assert cancelled.workspace.agent_ui.panel.scroll.offset == pre_scroll
      assert cancelled.workspace.agent_ui.panel.viewport_anchor == {2, -1}
      assert cancelled.workspace.agent_ui.panel.focused_transcript_item == nil
      assert cancelled.workspace.agent_ui.panel.search == nil
    end

    test "cancelling a second / prompt without typing (or after backspacing) preserves prior rail focus and repeat pattern" do
      state = conversation_state(with_file_buffer?: true)

      confirmed =
        state
        |> Router.route_key(?/, 0)
        |> type_keys("needle")
        |> Router.route_key(13, 0)

      # Move to second match (rail anchor {2, -1})
      at_second = Router.route_key(confirmed, ?n, 0)
      assert at_second.workspace.agent_ui.panel.focused_transcript_item == {2, -1}

      # Open / and immediately press Esc without typing
      cancelled_empty =
        at_second
        |> Router.route_key(?/, 0)
        |> Router.route_key(27, 0)

      assert Minga.Editing.mode(cancelled_empty) == :normal
      assert cancelled_empty.workspace.agent_ui.panel.focused_transcript_item == {2, -1}
      assert cancelled_empty.workspace.agent_ui.panel.search.query == "needle"
      assert cancelled_empty.workspace.agent_ui.panel.search.input_active == false

      # Pressing n still advances from match 2 to match 3
      at_third = Router.route_key(cancelled_empty, ?n, 0)
      assert at_third.workspace.agent_ui.panel.focused_transcript_item == {5, 1}

      # Typing a character, backspacing to empty, then pressing Esc also preserves match 2 and query
      cancelled_after_backspace =
        at_second
        |> Router.route_key(?/, 0)
        |> type_keys("x")
        |> Router.route_key(127, 0)
        |> Router.route_key(27, 0)

      assert cancelled_after_backspace.workspace.agent_ui.panel.focused_transcript_item == {2, -1}
      assert cancelled_after_backspace.workspace.agent_ui.panel.search.query == "needle"

      repeated = Router.route_key(cancelled_after_backspace, ?n, 0)
      assert repeated.workspace.agent_ui.panel.focused_transcript_item == {5, 1}
    end
  end

  describe "indented and fenced code block card ordinals" do
    test "fenced code match after an indented code block emits ordinal 1 and ]c/[c visits both cards" do
      state =
        conversation_state(
          with_file_buffer?: false,
          messages: [
            {:user, "Show examples"},
            {:assistant,
             "Indented:\n\n    first = :indented\n\nFenced:\n```elixir\ndef second, do: :needle\n```"}
          ]
        )

      searched =
        state
        |> Router.route_key(?/, 0)
        |> type_keys("needle")
        |> Router.route_key(13, 0)

      assert searched.workspace.agent_ui.panel.focused_transcript_item == {2, 1}

      # Stepping ]c wraps to card 0 (indented), then ]c returns to card 1 (fenced)
      stepped0 = searched |> Router.route_key(?], 0) |> Router.route_key(?c, 0)
      assert stepped0.workspace.agent_ui.panel.focused_transcript_item == {2, 0}

      stepped1 = stepped0 |> Router.route_key(?], 0) |> Router.route_key(?c, 0)
      assert stepped1.workspace.agent_ui.panel.focused_transcript_item == {2, 1}
    end

    @tag :tmp_dir
    test "open and apply target the highlighted indented or fenced code card in render order", %{
      tmp_dir: tmp_dir
    } do
      first_path = Path.join(tmp_dir, "first.ex")
      second_path = Path.join(tmp_dir, "second.ex")
      third_path = Path.join(tmp_dir, "third.ex")

      message_text =
        "Indented `#{first_path}`:\n\n    first = :indented\n\nFenced `#{second_path}`:\n```elixir\ndef second, do: :needle\n```\nLater mention `#{third_path}`"

      # Displayed card paths from Markdown.parse_blocks/1 must match the apply targets for both cards.
      displayed_paths =
        for %{kind: :code_block, target_path: path} <-
              MingaAgent.Markdown.parse_blocks(message_text),
            do: path

      assert displayed_paths == [first_path, second_path]

      state =
        conversation_state(
          with_file_buffer?: false,
          messages: [
            {:user, "Show examples"},
            {:assistant, message_text}
          ]
        )

      # Focus card 0 (indented) and verify Open code opens the indented content.
      focused_indented = state |> Router.route_key(?], 0) |> Router.route_key(?c, 0)
      assert focused_indented.workspace.agent_ui.panel.focused_transcript_item == {2, 0}

      opened_indented = MingaEditor.Commands.Agent.scope_open_code_block(focused_indented)
      assert Buffer.content(opened_indented.workspace.buffers.active) == "first = :indented"

      # Focus card 1 (fenced) and verify Open code opens the fenced content with elixir filetype.
      focused_fenced = focused_indented |> Router.route_key(?], 0) |> Router.route_key(?c, 0)
      assert focused_fenced.workspace.agent_ui.panel.focused_transcript_item == {2, 1}

      opened_fenced = MingaEditor.Commands.Agent.scope_open_code_block(focused_fenced)
      assert Buffer.content(opened_fenced.workspace.buffers.active) == "def second, do: :needle"
      assert Buffer.filetype(opened_fenced.workspace.buffers.active) == :elixir

      # Apply reads the focused conversation's transcript from Conversations.
      register_conv = fn st ->
        conv = Conversation.new("conv-1", st.workspace.agent_ui)
        st |> Conversations.open(conv) |> Conversations.remember("conv-1")
      end

      MingaEditor.Commands.Agent.scope_apply_code_block(register_conv.(focused_indented))
      assert File.read!(first_path) == "first = :indented"
      refute File.exists?(second_path)

      MingaEditor.Commands.Agent.scope_apply_code_block(register_conv.(focused_fenced))
      assert File.read!(second_path) == "def second, do: :needle"
      refute File.exists?(third_path)

      # Without explicit focus, scrolling to the fenced block still applies its code to second_path.
      File.rm!(first_path)
      File.rm!(second_path)

      fenced_line =
        state.workspace.agent_ui.panel.transcript
        |> MingaEditor.Agent.UIState.TranscriptProjection.start_line(2)
        |> Kernel.+(6)

      unfocused_at_fenced =
        state
        |> Workflow.install_agent_ui(
          state.workspace.agent_ui
          |> UIState.focus_transcript_item(nil)
          |> UIState.set_scroll(fenced_line)
        )
        |> register_conv.()

      opened_unfocused = MingaEditor.Commands.Agent.scope_open_code_block(unfocused_at_fenced)

      assert Buffer.content(opened_unfocused.workspace.buffers.active) ==
               "def second, do: :needle"

      MingaEditor.Commands.Agent.scope_apply_code_block(unfocused_at_fenced)
      assert File.read!(second_path) == "def second, do: :needle"
      refute File.exists?(first_path)
      refute File.exists?(third_path)
    end
  end

  describe "AC 5: ]c and [c jump between fenced code blocks" do
    test "]c and [c step forward and backward across fenced code blocks and wrap cleanly" do
      state = conversation_state(with_file_buffer?: false)

      state = Router.route_key(state, ?], 0)
      state = Router.route_key(state, ?c, 0)
      assert state.workspace.agent_ui.panel.focused_transcript_item == {5, 0}

      state = Router.route_key(state, ?], 0)
      state = Router.route_key(state, ?c, 0)
      assert state.workspace.agent_ui.panel.focused_transcript_item == {5, 1}

      state = Router.route_key(state, ?], 0)
      state = Router.route_key(state, ?c, 0)
      assert state.workspace.agent_ui.panel.focused_transcript_item == {5, 0}
      assert NoticeWorkflow.message(state) == "Wrapped to first code block"

      state = Router.route_key(state, ?[, 0)
      state = Router.route_key(state, ?c, 0)
      assert state.workspace.agent_ui.panel.focused_transcript_item == {5, 1}
      assert NoticeWorkflow.message(state) == "Wrapped to last code block"
    end

    test "]c shows notice when transcript has no fenced code blocks" do
      state =
        conversation_state(
          with_file_buffer?: false,
          messages: [{:user, "Hi"}, {:assistant, "Plain reply without code"}]
        )

      state = Router.route_key(state, ?], 0)
      state = Router.route_key(state, ?c, 0)
      assert state.workspace.agent_ui.panel.focused_transcript_item == nil
      assert NoticeWorkflow.message(state) == "No code blocks in conversation"
    end
  end

  describe "case-sensitive Unicode and visible background_job metadata" do
    test "case-sensitive /needle\\C after İ characters focuses the fenced code card" do
      state =
        conversation_state(
          with_file_buffer?: false,
          messages: [
            {:user, "Check"},
            {:assistant, "Prefix İ İ İ\n```elixir\ndef needle, do: :ok\n```"}
          ]
        )

      confirmed =
        state
        |> Router.route_key(?/, 0)
        |> type_keys("needle\\C")
        |> Router.route_key(13, 0)

      assert confirmed.workspace.agent_ui.panel.focused_transcript_item == {2, 0}
    end

    test "searching does not match hidden background_job metadata such as job_id" do
      bg_tc =
        ToolCall.new("tc-bg", "background_job", %{
          "job_id" => "internal_job_42",
          "command" => "mix test",
          "summary" => "Tests · passed"
        })
        |> ToolCall.complete("4 passed")

      state =
        conversation_state(
          with_file_buffer?: false,
          messages: [{:user, "Run"}, {:tool_call, bg_tc}, {:assistant, "All done"}]
        )

      hidden =
        state
        |> Router.route_key(?/, 0)
        |> type_keys("internal_job_42")

      assert hidden.workspace.editing.mode_state.no_match? == true

      visible =
        state
        |> Router.route_key(?/, 0)
        |> type_keys("Tests · passed")
        |> Router.route_key(13, 0)

      assert visible.workspace.agent_ui.panel.focused_transcript_item == {2, -1}
    end
  end
end
