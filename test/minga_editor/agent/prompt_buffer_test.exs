defmodule MingaEditor.Agent.PromptBufferTest do
  @moduledoc """
  Tests for the prompt Buffer.Process integration in UIState.

  Now that Buffer.Process is the primary store (not a shadow), these
  verify that all UIState operations correctly delegate to the buffer.
  """

  use ExUnit.Case, async: true

  alias MingaAgent.DraftImages
  alias MingaAgent.DraftImages.Image
  alias MingaAgent.DraftSnapshot
  alias MingaAgent.Session.Transcript.Entry
  alias MingaAgent.Tool.Output.Reference
  alias MingaAgent.TranscriptEntry
  alias MingaEditor.Agent.PromptBuffer
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Agent.UIState.Panel
  alias Minga.Buffer.Process, as: BufferProcess

  # ── Helpers ──────────────────────────────────────────────────────────────────

  defp focused_panel(text \\ "") do
    panel = UIState.new()
    panel = MingaEditor.Agent.PromptBuffer.set_input_focused(panel, true)

    if text != "" do
      BufferProcess.replace_content(panel.panel.prompt_buffer, text)
    end

    panel
  end

  defp panel_with_image do
    {:ok, token} = Reference.token("session-1", String.duplicate("a", 32))

    {:ok, reference} =
      Reference.new(
        token: token,
        media_type: "image/png",
        bytes: 14,
        sha256: Reference.digest("png")
      )

    image = Image.new(1, reference, "shot.png")
    {[id], ui} = UIState.reserve_draft_images(focused_panel(), 1)
    {id, UIState.put_draft_images(ui, [{id, image}])}
  end

  # ── Lifecycle ────────────────────────────────────────────────────────────────

  describe "prompt buffer lifecycle" do
    test "new panel has no prompt buffer" do
      panel = UIState.new()
      assert panel.panel.prompt_buffer == nil
    end

    test "focusing starts the prompt buffer" do
      panel = focused_panel()
      assert is_pid(panel.panel.prompt_buffer)
      assert Process.alive?(panel.panel.prompt_buffer)
    end

    test "prompt buffer starts with empty content" do
      panel = focused_panel()
      assert BufferProcess.content(panel.panel.prompt_buffer) == ""
    end

    test "ensure_prompt_buffer is idempotent" do
      panel = focused_panel()
      pid1 = panel.panel.prompt_buffer
      panel = MingaEditor.Agent.PromptBuffer.ensure(panel)
      assert panel.panel.prompt_buffer == pid1
    end

    test "ensure_prompt_buffer restarts if process died" do
      Process.flag(:trap_exit, true)
      panel = focused_panel()
      old_pid = panel.panel.prompt_buffer
      Process.exit(old_pid, :kill)

      receive do
        {:EXIT, ^old_pid, :killed} -> :ok
      after
        wait_timeout() -> flunk("expected EXIT signal")
      end

      panel = MingaEditor.Agent.PromptBuffer.ensure(panel)
      assert is_pid(panel.panel.prompt_buffer)
      assert panel.panel.prompt_buffer != old_pid
      assert Process.alive?(panel.panel.prompt_buffer)
    end
  end

  # ── Text operations write to buffer ────────────────────────────────────────

  describe "text operations" do
    test "insert_char writes to buffer" do
      panel = focused_panel()
      panel = MingaEditor.Agent.PromptBuffer.insert_char(panel, "h")
      panel = MingaEditor.Agent.PromptBuffer.insert_char(panel, "i")
      assert BufferProcess.content(panel.panel.prompt_buffer) == "hi"
    end

    test "insert_newline writes to buffer" do
      panel = focused_panel()
      panel = MingaEditor.Agent.PromptBuffer.insert_char(panel, "a")
      panel = MingaEditor.Agent.PromptBuffer.insert_newline(panel)
      panel = MingaEditor.Agent.PromptBuffer.insert_char(panel, "b")
      assert BufferProcess.content(panel.panel.prompt_buffer) == "a\nb"
    end

    test "delete_char writes to buffer" do
      panel = focused_panel("hello")
      BufferProcess.move_to(panel.panel.prompt_buffer, {0, 5})
      panel = MingaEditor.Agent.PromptBuffer.delete_char(panel)
      assert BufferProcess.content(panel.panel.prompt_buffer) == "hell"
    end

    test "clear_input empties buffer" do
      panel = focused_panel()
      panel = MingaEditor.Agent.PromptBuffer.insert_char(panel, "x")
      panel = MingaEditor.Agent.PromptBuffer.clear_input(panel)
      assert BufferProcess.content(panel.panel.prompt_buffer) == ""
    end

    test "short paste writes to buffer" do
      panel = focused_panel()
      panel = MingaEditor.Agent.PromptBuffer.insert_paste(panel, "pasted")
      assert BufferProcess.content(panel.panel.prompt_buffer) == "pasted"
    end

    test "history_prev writes to buffer" do
      panel = focused_panel()
      panel = MingaEditor.Agent.PromptBuffer.insert_char(panel, "x")
      panel = MingaEditor.Agent.PromptBuffer.clear_input(panel)
      panel = MingaEditor.Agent.PromptBuffer.history_prev(panel)
      assert BufferProcess.content(panel.panel.prompt_buffer) == "x"
    end

    test "history_next writes to buffer" do
      panel = focused_panel()
      panel = MingaEditor.Agent.PromptBuffer.insert_char(panel, "a")
      panel = MingaEditor.Agent.PromptBuffer.clear_input(panel)
      panel = MingaEditor.Agent.PromptBuffer.insert_char(panel, "b")
      panel = MingaEditor.Agent.PromptBuffer.clear_input(panel)

      panel = MingaEditor.Agent.PromptBuffer.history_prev(panel)
      panel = MingaEditor.Agent.PromptBuffer.history_prev(panel)
      panel = MingaEditor.Agent.PromptBuffer.history_next(panel)
      assert BufferProcess.content(panel.panel.prompt_buffer) == "b"
    end
  end

  describe "paste toggles" do
    test "round-trips paste text with empty lines and collapses from an interior byte cursor" do
      paste = "first\ncafé text\n\nlast"
      ui = focused_panel("before\n\nafter")
      buffer = ui.panel.prompt_buffer
      BufferProcess.move_to(buffer, {1, 0})
      ui = PromptBuffer.insert_paste(ui, paste)
      compact = "before\n\0PASTE:0\nafter"
      submitted = "before\n#{paste}\nafter"

      assert BufferProcess.content_and_cursor(buffer) == {compact, {2, 0}}
      assert PromptBuffer.prompt_text(ui) == submitted
      assert [%{text: ^paste, expanded: false}] = ui.panel.pasted_blocks

      BufferProcess.move_to(buffer, {1, 3})
      expanded = PromptBuffer.toggle_paste_expand(ui)

      assert BufferProcess.content_and_cursor(buffer) == {submitted, {1, 0}}
      assert PromptBuffer.prompt_text(expanded) == submitted
      assert [%{text: ^paste, expanded: true}] = expanded.panel.pasted_blocks

      BufferProcess.move_to(buffer, {2, 5})
      assert {:handled, collapsed} = PromptBuffer.toggle_paste_at_cursor(expanded)

      assert BufferProcess.content_and_cursor(buffer) == {compact, {1, 0}}
      assert PromptBuffer.prompt_text(collapsed) == submitted
      assert [%{text: ^paste, expanded: false}] = collapsed.panel.pasted_blocks
    end

    test "a duplicate compact token expands the first canonical token and shifts the cursor" do
      paste = "first\n\nlast"
      ui = focused_panel("before\n\0PASTE:0\nbetween\n\0PASTE:0\nafter")
      ui = UIState.append_paste_block(ui, paste)
      buffer = ui.panel.prompt_buffer
      BufferProcess.move_to(buffer, {3, 4})

      assert {:handled, expanded} = PromptBuffer.toggle_paste_at_cursor(ui)

      assert BufferProcess.content_and_cursor(buffer) ==
               {"before\n#{paste}\nbetween\n\0PASTE:0\nafter", {5, 0}}

      assert PromptBuffer.prompt_text(expanded) == "before\n#{paste}\nbetween\n#{paste}\nafter"
      assert [%{text: ^paste, expanded: true}] = expanded.panel.pasted_blocks
    end

    test "a later expanded duplicate does not prevent another block's first match from collapsing" do
      first = "aa\nbb\ncc"
      second = "divider\naa\nbb"

      ui =
        focused_panel("#{first}\ndivider\n#{first}")
        |> UIState.append_paste_block(first)
        |> UIState.mark_paste_expanded(0, true)
        |> UIState.append_paste_block(second)
        |> UIState.mark_paste_expanded(1, true)

      buffer = ui.panel.prompt_buffer
      BufferProcess.move_to(buffer, {5, 1})

      assert {:handled, collapsed} = PromptBuffer.toggle_paste_at_cursor(ui)
      assert BufferProcess.content_and_cursor(buffer) == {"#{first}\n\0PASTE:1\ncc", {3, 0}}
      assert PromptBuffer.prompt_text(collapsed) == "#{first}\ndivider\n#{first}"

      assert [%{text: ^first, expanded: true}, %{text: ^second, expanded: false}] =
               collapsed.panel.pasted_blocks
    end
  end

  describe "draft capture" do
    test "keeps Unicode cursor bytes, leading whitespace, and live pasted content" do
      draft = focused_panel("  café界\n")
      BufferProcess.move_to(draft.panel.prompt_buffer, {1, 0})
      draft = PromptBuffer.insert_paste(draft, "one\ntwo\nthree\nfour")
      BufferProcess.move_to(draft.panel.prompt_buffer, {0, 7})

      assert {:ok,
              %DraftSnapshot{
                text: "  café界\n\0PASTE:0",
                cursor: {0, 7},
                paste_blocks: [{"one\ntwo\nthree\nfour", false}]
              }} = PromptBuffer.draft_snapshot(draft, [])
    end

    test "does not retain deleted paste payloads or credential drafts" do
      draft = PromptBuffer.insert_paste(focused_panel(), "discard\nthis\nprivate\npaste")
      BufferProcess.replace_content(draft.panel.prompt_buffer, "current")

      assert {:ok, %DraftSnapshot{text: "current", paste_blocks: [{"", false}]}} =
               PromptBuffer.draft_snapshot(draft, [])

      for private <- ["/auth openai synthetic-key", " \t/login --complete synthetic-callback"] do
        assert {:error, :private_input} = PromptBuffer.draft_snapshot(focused_panel(private), [])
      end

      collapsed =
        PromptBuffer.insert_paste(focused_panel(), "/auth openai synthetic-key\nx\ny\nz")

      assert {:error, :private_input} = PromptBuffer.draft_snapshot(collapsed, [])
    end

    test "restores the saved prompt into a new composer without replacing an attached draft" do
      original =
        focused_panel()
        |> PromptBuffer.insert_paste("one\ntwo\nthree\nfour")

      assert {:ok, saved} = PromptBuffer.draft_snapshot(original, [])
      live = focused_panel("newer input")
      assert {:error, :composer_attached} = PromptBuffer.restore_draft(live, saved)
      assert PromptBuffer.input_text(live) == "newer input"

      assert {:ok, restored} = PromptBuffer.restore_draft(UIState.new(), saved)
      assert PromptBuffer.input_cursor(restored) == saved.cursor
      expanded = PromptBuffer.toggle_paste_expand(restored)
      assert PromptBuffer.input_text(expanded) == "one\ntwo\nthree\nfour"
    end

    test "restores image markers and keeps numbering from the saved draft" do
      {id, ui} = panel_with_image()
      text = "see " <> DraftImages.marker(id) <> " "
      assert :ok = BufferProcess.replace_content(ui.panel.prompt_buffer, text)

      assert {:ok, saved} = PromptBuffer.draft_snapshot(ui, [])
      assert {:ok, encoded} = DraftSnapshot.encode(saved)
      assert {:ok, decoded} = DraftSnapshot.decode(encoded)
      assert {:ok, restored} = PromptBuffer.restore_draft(UIState.new(), decoded)
      assert PromptBuffer.input_text(restored) == text
      assert DraftImages.labelled(restored.panel.draft_images, text) == "see [Image 1] "
      assert DraftImages.upcoming_numbers(restored.panel.draft_images, 1) == [2]
    end

    test "retains draft images when the composer text is empty so undo can bring a marker back" do
      assert {:ok, nil} = PromptBuffer.draft_snapshot(focused_panel(), [])

      {_id, ui} = panel_with_image()
      expected_images = ui.panel.draft_images

      assert {:ok,
              %DraftSnapshot{
                text: "",
                cursor: {0, 0},
                paste_blocks: [],
                attachments: [],
                images: ^expected_images
              } = saved} = PromptBuffer.draft_snapshot(ui, [])

      assert {:ok, encoded} = DraftSnapshot.encode(saved)
      assert {:ok, decoded} = DraftSnapshot.decode(encoded)
      assert {:ok, restored} = PromptBuffer.restore_draft(UIState.new(), decoded)
      assert restored.panel.draft_images == expected_images
    end
  end

  # ── Accessor consistency ───────────────────────────────────────────────────

  describe "accessor consistency" do
    test "input_lines matches buffer content" do
      panel = focused_panel("hello\nworld")
      assert MingaEditor.Agent.PromptBuffer.input_lines(panel) == ["hello", "world"]
    end

    test "input_cursor matches buffer cursor" do
      panel = focused_panel("hello")
      BufferProcess.move_to(panel.panel.prompt_buffer, {0, 3})
      assert MingaEditor.Agent.PromptBuffer.input_cursor(panel) == {0, 3}
    end

    test "input_line_count matches buffer" do
      panel = focused_panel("a\nb\nc")
      assert MingaEditor.Agent.PromptBuffer.input_line_count(panel) == 3
    end

    test "input_empty? reflects buffer state" do
      panel = focused_panel()
      assert MingaEditor.Agent.PromptBuffer.input_empty?(panel)
      panel = MingaEditor.Agent.PromptBuffer.insert_char(panel, "x")
      refute MingaEditor.Agent.PromptBuffer.input_empty?(panel)
    end
  end

  describe "drop_prefix/2" do
    test "removes pressed text from the start and keeps the cursor in the text that stays" do
      for {text, cursor, prefix, kept, kept_cursor} <- [
            {"later still", {0, 11}, "later", " still", {0, 6}},
            {"one\ntwo three", {1, 9}, "one\ntwo", " three", {0, 6}},
            {"one\ntwo\nthree", {2, 3}, "one\n", "two\nthree", {1, 3}},
            {"pressed", {0, 7}, "pressed", "", {0, 0}}
          ] do
        ui = focused_panel(text)
        BufferProcess.move_to(ui.panel.prompt_buffer, cursor)

        assert {:ok, dropped} = PromptBuffer.drop_prefix(ui, prefix)
        assert PromptBuffer.input_text(dropped) == kept
        assert BufferProcess.cursor(dropped.panel.prompt_buffer) == kept_cursor
      end
    end

    test "leaves a composer whose pressed text was edited as it is" do
      ui = focused_panel("lXater still")
      assert PromptBuffer.drop_prefix(ui, "later") == :mismatch
      assert PromptBuffer.input_text(ui) == "lXater still"
    end
  end

  describe "prompt history stash, edits, and seeding" do
    test "history_prev stashes an unsent draft and history_next past 0 restores it" do
      ui =
        focused_panel()
        |> PromptBuffer.insert_char("first")
        |> PromptBuffer.clear_input()
        |> PromptBuffer.insert_char("second")
        |> PromptBuffer.clear_input()
        |> PromptBuffer.insert_char("unsent draft")

      assert ui.panel.history_index == -1
      assert ui.panel.history_stash == nil

      at_newest = PromptBuffer.history_prev(ui)
      assert BufferProcess.content(at_newest.panel.prompt_buffer) == "second"
      assert at_newest.panel.history_index == 0
      assert at_newest.panel.history_stash == "unsent draft"

      at_older = PromptBuffer.history_prev(at_newest)
      assert BufferProcess.content(at_older.panel.prompt_buffer) == "first"
      assert at_older.panel.history_index == 1
      assert at_older.panel.history_stash == "unsent draft"

      # Clamping at oldest keeps the stashed draft intact.
      clamped = PromptBuffer.history_prev(at_older)
      assert BufferProcess.content(clamped.panel.prompt_buffer) == "first"
      assert clamped.panel.history_index == 1
      assert clamped.panel.history_stash == "unsent draft"

      back_to_newest = PromptBuffer.history_next(clamped)
      assert BufferProcess.content(back_to_newest.panel.prompt_buffer) == "second"
      assert back_to_newest.panel.history_index == 0
      assert back_to_newest.panel.history_stash == "unsent draft"

      restored = PromptBuffer.history_next(back_to_newest)
      assert BufferProcess.content(restored.panel.prompt_buffer) == "unsent draft"
      assert restored.panel.history_index == -1
      assert restored.panel.history_stash == nil
    end

    test "history_prev is a no-op when history is empty and keeps the live draft" do
      ui = focused_panel("keep me")
      same = PromptBuffer.history_prev(ui)
      assert same.panel.history_index == -1
      assert same.panel.history_stash == nil
      assert BufferProcess.content(same.panel.prompt_buffer) == "keep me"
    end

    test "history_prev and history_next on an empty composer restore empty string and clear stash" do
      ui =
        focused_panel()
        |> PromptBuffer.insert_char("previous")
        |> PromptBuffer.clear_input()

      recalled = PromptBuffer.history_prev(ui)
      assert recalled.panel.history_index == 0
      assert recalled.panel.history_stash == ""

      restored = PromptBuffer.history_next(recalled)
      assert BufferProcess.content(restored.panel.prompt_buffer) == ""
      assert restored.panel.history_index == -1
      assert restored.panel.history_stash == nil
    end

    test "history stash preserves collapsed paste blocks in the unsent draft" do
      paste = "line1\nline2\nline3\nline4"

      ui =
        focused_panel()
        |> PromptBuffer.insert_char("prior")
        |> PromptBuffer.clear_input()
        |> PromptBuffer.insert_char("draft ")
        |> PromptBuffer.insert_paste(paste)

      raw_draft = PromptBuffer.input_text(ui)
      recalled = PromptBuffer.history_prev(ui)
      assert PromptBuffer.input_text(recalled) == "prior"

      restored = PromptBuffer.history_next(recalled)
      assert PromptBuffer.input_text(restored) == raw_draft
      assert PromptBuffer.prompt_text(restored) == "draft \n#{paste}"
      assert restored.panel.history_stash == nil
    end

    test "editing a recalled entry clears the stash, resets index, and preserves edits" do
      ui =
        focused_panel()
        |> PromptBuffer.insert_char("original prompt")
        |> PromptBuffer.clear_input()
        |> PromptBuffer.insert_char("unsent draft")
        |> PromptBuffer.history_prev()

      BufferProcess.move_to(ui.panel.prompt_buffer, {0, 15})
      edited = PromptBuffer.insert_char(ui, " edited")

      assert BufferProcess.content(edited.panel.prompt_buffer) == "original prompt edited"
      assert edited.panel.history_index == -1
      assert edited.panel.history_stash == nil
      assert edited.panel.prompt_history == ["original prompt"]
    end

    test "clear_input and clear_input_without_history clear history_stash" do
      base =
        focused_panel()
        |> PromptBuffer.insert_char("old")
        |> PromptBuffer.clear_input()
        |> PromptBuffer.insert_char("unsent")
        |> PromptBuffer.history_prev()

      assert base.panel.history_stash == "unsent"

      submitted = PromptBuffer.clear_input(base)
      assert submitted.panel.history_index == -1
      assert submitted.panel.history_stash == nil
      assert submitted.panel.prompt_history == ["old", "old"]

      cleared = PromptBuffer.clear_input_without_history(base)
      assert cleared.panel.history_index == -1
      assert cleared.panel.history_stash == nil
      assert cleared.panel.prompt_history == ["old"]
    end

    test "draft_snapshot captures history_stash instead of recalled entry while browsing history" do
      ui =
        focused_panel()
        |> PromptBuffer.insert_char("old history prompt")
        |> PromptBuffer.clear_input()
        |> PromptBuffer.insert_char("real unsent draft")
        |> PromptBuffer.history_prev()

      assert BufferProcess.content(ui.panel.prompt_buffer) == "old history prompt"

      assert {:ok, %DraftSnapshot{text: "real unsent draft"}} =
               PromptBuffer.draft_snapshot(ui, [])

      empty_ui =
        focused_panel()
        |> PromptBuffer.insert_char("old history prompt")
        |> PromptBuffer.clear_input()
        |> PromptBuffer.history_prev()

      assert BufferProcess.content(empty_ui.panel.prompt_buffer) == "old history prompt"
      assert {:ok, nil} = PromptBuffer.draft_snapshot(empty_ui, [])
    end

    test "save_to_history excludes sensitive slash commands" do
      for sensitive <- [
            "/auth openai synthetic-key",
            "/login --complete synthetic-ref synthetic-code",
            "  /auth openai synthetic-key"
          ] do
        ui = focused_panel(sensitive) |> PromptBuffer.clear_input()
        assert ui.panel.prompt_history == []
      end

      ui = focused_panel("/help") |> PromptBuffer.clear_input()
      assert ui.panel.prompt_history == ["/help"]
    end

    test "Panel.seed_prompt_history hydrates user prompts newest-first, filters sensitive commands, and respects cap" do
      entries = [
        Entry.new(TranscriptEntry.new(1, {:user, "first prompt"}), 0, 1),
        Entry.new(TranscriptEntry.new(2, {:assistant, "first reply"}), 1, 1),
        Entry.new(TranscriptEntry.new(3, {:user, "   "}), 2, 1),
        Entry.new(TranscriptEntry.new(4, {:user, "/auth openai synthetic-key"}), 3, 1),
        Entry.new(
          TranscriptEntry.new(5, {:user, "/login --complete synthetic-ref synthetic-code"}),
          4,
          1
        ),
        Entry.new(TranscriptEntry.new(6, {:user, "  /login --manual"}), 5, 1),
        Entry.new(TranscriptEntry.new(7, {:user, "second prompt", []}), 6, 1),
        Entry.new(TranscriptEntry.new(8, {:user, "third prompt", [], :sent_now}), 7, 1)
      ]

      panel = Panel.seed_prompt_history(Panel.new(), entries)

      assert panel.prompt_history == [
               "third prompt",
               "second prompt",
               "first prompt"
             ]

      # Existing live history is never overwritten on re-seed.
      unchanged =
        Panel.seed_prompt_history(panel, [
          Entry.new(TranscriptEntry.new(9, {:user, "other"}), 8, 1)
        ])

      assert unchanged.prompt_history == panel.prompt_history

      # Cap bounds seeded history to the newest entries.
      cap = Panel.max_prompt_history()

      many_entries =
        for i <- 1..(cap + 15) do
          Entry.new(TranscriptEntry.new(i, {:user, "prompt #{i}"}), i - 1, 1)
        end

      capped = Panel.seed_prompt_history(Panel.new(), many_entries)
      assert length(capped.prompt_history) == cap
      assert capped.prompt_history == Enum.map((cap + 15)..16//-1, &"prompt #{&1}")

      # Live remember_prompt shares the same cap.
      live =
        Enum.reduce(1..(cap + 5), UIState.new(), fn i, acc ->
          UIState.remember_prompt(acc, "live #{i}")
        end)

      assert length(live.panel.prompt_history) == cap
      assert hd(live.panel.prompt_history) == "live #{cap + 5}"
    end
  end

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
