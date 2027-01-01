defmodule MingaEditor.Agent.TranscriptNavTest do
  use ExUnit.Case, async: true

  alias Minga.Editing.Scroll
  alias Minga.Test.TranscriptFixture
  alias MingaAgent.ToolCall
  alias MingaAgent.TurnUsage
  alias MingaEditor.Agent.TranscriptNav
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Agent.UIState.TranscriptProjection

  defp tool(id, name \\ "read_file"), do: {:tool_call, ToolCall.new(id, name, %{})}

  describe "items/1" do
    test "groups consecutive thinking and tool calls into one rail and flushes rail on usage and system entries" do
      entries = [
        {1, {:user, "Hello"}},
        {2, {:thinking, "Let me check", true, 500}},
        {3, tool("t1")},
        {4, {:usage, %TurnUsage{input: 10, output: 20}}},
        {5, tool("t2")},
        {6, {:assistant, "Here are two:\n```elixir\n:one\n```\ntext\n```elixir\n:two\n```"}},
        {7, {:system, "── pinned ──", :info}},
        {8, tool("t3")},
        {9, {:thinking, "Done", true, 100}},
        {10, {:user, "Steer", [], :sent_now}}
      ]

      assert TranscriptNav.items(entries) == [
               {1, -1, :user},
               {2, -1, :rail},
               {5, -1, :rail},
               {6, -1, :reply},
               {6, 0, :code_block},
               {6, 1, :code_block},
               {8, -1, :rail},
               {10, -1, :user}
             ]
    end

    test "accepts 3-tuples from TranscriptProjection.presentation/1 and flushes rail on system divider" do
      entries = [
        {1, {:thinking, "Step 1", false, nil}, nil},
        {2, {:system, "notice", :info}, nil},
        {3, tool("t1"), nil}
      ]

      assert TranscriptNav.items(entries) == [
               {1, -1, :rail},
               {3, -1, :rail}
             ]
    end

    test "counts indented code blocks alongside fenced code blocks in render order" do
      entries = [
        {4, {:assistant, "Intro:\n\n    indented_code()\n\nThen:\n```elixir\nfenced_code()\n```"}}
      ]

      items = TranscriptNav.items(entries)
      assert items == [{4, -1, :reply}, {4, 0, :code_block}, {4, 1, :code_block}]
      assert TranscriptNav.step_code_block(items, nil, :next) == {{4, 0}, false}
      assert TranscriptNav.step_code_block(items, {4, 0}, :next) == {{4, 1}, false}
    end
  end

  describe "step/3" do
    test "steps forward and backward and clamps at both ends" do
      items = [{1, -1, :user}, {2, -1, :rail}, {5, -1, :reply}, {5, 0, :code_block}]

      assert TranscriptNav.step([], {1, -1}, :next) == nil
      assert TranscriptNav.step(items, nil, :next) == {1, -1}
      assert TranscriptNav.step(items, nil, :prev) == {5, 0}
      assert TranscriptNav.step(items, {1, -1}, :prev) == {1, -1}
      assert TranscriptNav.step(items, {1, -1}, :next) == {2, -1}
      assert TranscriptNav.step(items, {5, -1}, :next) == {5, 0}
      assert TranscriptNav.step(items, {5, 0}, :next) == {5, 0}
      assert TranscriptNav.step(items, {99, -1}, :next) == {1, -1}
      assert TranscriptNav.step(items, {99, -1}, :prev) == {5, 0}
    end
  end

  describe "step_code_block/3" do
    test "returns {nil, false} when no code blocks exist" do
      items = [{1, -1, :user}, {2, -1, :rail}, {3, -1, :reply}]
      assert TranscriptNav.step_code_block(items, nil, :next) == {nil, false}
      assert TranscriptNav.step_code_block(items, {1, -1}, :prev) == {nil, false}
    end

    test "steps forward and backward across fenced code blocks and wraps cleanly" do
      items = [
        {1, -1, :user},
        {2, -1, :reply},
        {2, 0, :code_block},
        {2, 1, :code_block},
        {3, -1, :rail},
        {4, -1, :reply},
        {4, 0, :code_block}
      ]

      assert TranscriptNav.step_code_block(items, nil, :next) == {{2, 0}, false}
      assert TranscriptNav.step_code_block(items, nil, :prev) == {{4, 0}, false}
      assert TranscriptNav.step_code_block(items, {2, -1}, :next) == {{2, 0}, false}
      assert TranscriptNav.step_code_block(items, {2, 0}, :next) == {{2, 1}, false}
      assert TranscriptNav.step_code_block(items, {2, 1}, :next) == {{4, 0}, false}
      assert TranscriptNav.step_code_block(items, {4, 0}, :next) == {{2, 0}, true}
      assert TranscriptNav.step_code_block(items, {2, 0}, :prev) == {{4, 0}, true}
      assert TranscriptNav.step_code_block(items, {4, 0}, :prev) == {{2, 1}, false}
      assert TranscriptNav.step_code_block(items, {3, -1}, :prev) == {{2, 1}, false}
    end
  end

  describe "UIState focus domain operations" do
    test "toggle_focused_rail/2 increments rail_toggle_gen only when focused on a rail" do
      items = [{1, -1, :user}, {2, -1, :rail}, {5, -1, :reply}]

      ui =
        %UIState{}
        |> UIState.focus_first_transcript_item(items)
        |> UIState.toggle_focused_rail(items)

      assert ui.panel.focused_transcript_item == {1, -1}
      assert ui.panel.rail_toggle_gen == 0

      ui =
        ui
        |> UIState.step_transcript_focus(:next, items)
        |> UIState.toggle_focused_rail(items)

      assert ui.panel.focused_transcript_item == {2, -1}
      assert ui.panel.rail_toggle_entry_id == 2
      assert ui.panel.rail_toggle_gen == 1

      ui =
        ui
        |> UIState.focus_latest_transcript_item(items)
        |> UIState.toggle_focused_rail(items)

      assert ui.panel.focused_transcript_item == {5, -1}
      assert ui.panel.rail_toggle_gen == 1
    end

    test "trigger_rail_toggle/2 increments rail_toggle_gen for the target rail" do
      ui =
        %UIState{}
        |> UIState.trigger_rail_toggle(7)

      assert ui.panel.rail_toggle_entry_id == 7
      assert ui.panel.rail_toggle_gen == 1

      ui = UIState.trigger_rail_toggle(ui, 9)
      assert ui.panel.rail_toggle_entry_id == 9
      assert ui.panel.rail_toggle_gen == 2
    end

    test "blur_transcript/1 and set_input_focused/2 clear focused_transcript_item" do
      items = [{1, -1, :user}, {2, -1, :rail}]

      ui = %UIState{} |> UIState.focus_latest_transcript_item(items)
      assert ui.panel.focused_transcript_item == {2, -1}

      assert UIState.blur_transcript(ui).panel.focused_transcript_item == nil
      assert UIState.set_input_focused(ui, true).panel.focused_transcript_item == nil
      assert UIState.clear_transcript_focus(ui).panel.focused_transcript_item == nil
    end

    test "trigger_scroll_command/2 increments scroll_gen and clears viewport_anchor on bottom/top" do
      ui =
        %UIState{}
        |> UIState.set_viewport_anchor(0, 42, 1)
        |> UIState.trigger_scroll_command(:page_down)

      assert ui.panel.scroll_cmd == :page_down
      assert ui.panel.scroll_gen == 1
      assert ui.panel.viewport_anchor == {42, 1}

      ui = UIState.trigger_scroll_command(ui, :page_up)
      assert ui.panel.scroll_cmd == :page_up
      assert ui.panel.scroll_gen == 2
      assert ui.panel.viewport_anchor == {42, 1}

      ui = UIState.trigger_scroll_command(ui, :bottom)
      assert ui.panel.scroll_cmd == :bottom
      assert ui.panel.scroll_gen == 3
      assert ui.panel.viewport_anchor == nil

      ui =
        ui
        |> UIState.set_viewport_anchor(0, 17, -1)
        |> UIState.trigger_scroll_command(:top)

      assert ui.panel.scroll_cmd == :top
      assert ui.panel.scroll_gen == 4
      assert ui.panel.viewport_anchor == nil
    end

    test "set_viewport_anchor/4 fences by epoch, stores {entry_id, block_index}, syncs offset when start_line exists, and clears on 0, pin, scroll_to_bottom, and clear_display" do
      ui = %UIState{}

      seeded = %{
        ui
        | panel: %{
            ui.panel
            | scroll: Minga.Editing.set_pinned(Minga.Editing.Scroll.new(7), true)
          }
      }

      # Mismatched epoch leaves a pinned conversation pinned with nil anchor and unchanged offset
      stale = UIState.set_viewport_anchor(seeded, 999, 42, 3)
      assert stale.panel.viewport_anchor == nil
      assert stale.panel.scroll.pinned == true
      assert stale.panel.scroll.offset == 7

      # Matching epoch without a transcript index unpins without disturbing offset
      unpinned = UIState.set_viewport_anchor(seeded, 0, 99, -1)
      assert unpinned.panel.viewport_anchor == {99, -1}
      assert unpinned.panel.scroll.pinned == false
      assert unpinned.panel.scroll.offset == 7

      # Entry ID with a real start line in TranscriptProjection syncs offset to that line
      projection =
        Minga.Test.TranscriptFixture.projection(
          [{:user, "first\nsecond\nthird"}, {:assistant, "reply"}],
          message_ids: [{1, nil}, {2, nil}]
        )

      epoch = MingaEditor.Agent.UIState.TranscriptProjection.presentation_epoch(projection)
      expected_line = MingaEditor.Agent.UIState.TranscriptProjection.start_line(projection, 2)
      assert is_integer(expected_line) and expected_line > 0

      with_index = %{seeded | panel: %{seeded.panel | transcript: projection}}

      # Old epoch (0) is rejected after projection install
      assert UIState.set_viewport_anchor(with_index, 0, 2, 0).panel.viewport_anchor == nil
      assert UIState.set_viewport_anchor(with_index, 0, 2, 0).panel.scroll.pinned == true
      assert UIState.set_viewport_anchor(with_index, 0, 2, 0).panel.scroll.offset == 7

      synced = UIState.set_viewport_anchor(with_index, epoch, 2, 3)
      assert synced.panel.viewport_anchor == {2, 3}
      assert synced.panel.scroll.pinned == false
      assert synced.panel.scroll.offset == expected_line

      assert UIState.set_viewport_anchor(synced, epoch, 0, -1).panel.viewport_anchor == nil

      assert UIState.set_viewport_anchor(synced, epoch, 0, -1).panel.scroll.offset ==
               expected_line

      assert UIState.set_pinned(synced, false).panel.viewport_anchor == {2, 3}
      assert UIState.set_pinned(synced, true).panel.viewport_anchor == nil
      assert UIState.scroll_to_bottom(synced).panel.viewport_anchor == nil
      assert UIState.clear_display(synced, 2).panel.viewport_anchor == nil
    end
  end

  describe "item_at_scroll/3" do
    test "resolves directly adjacent fenced code blocks without a blank line to distinct indices" do
      text = "```elixir\n:first\n```\n```elixir\n:second\n```"
      projection = TranscriptFixture.projection([{:assistant, text}])
      items = TranscriptNav.items(projection)

      assert [{reply_id, -1, :reply}, {reply_id, 0, :code_block}, {reply_id, 1, :code_block}] =
               items

      assert TranscriptNav.item_at_scroll(projection, items, Scroll.new(0)) == {reply_id, 0}
      assert TranscriptNav.item_at_scroll(projection, items, Scroll.new(1)) == {reply_id, 0}
      assert TranscriptNav.item_at_scroll(projection, items, Scroll.new(2)) == {reply_id, 0}
      assert TranscriptNav.item_at_scroll(projection, items, Scroll.new(3)) == {reply_id, 1}
      assert TranscriptNav.item_at_scroll(projection, items, Scroll.new(4)) == {reply_id, 1}
      assert TranscriptNav.item_at_scroll(projection, items, Scroll.new(5)) == {reply_id, 1}
    end

    test "picks the reply item rather than its last code block when items share the same start line" do
      text = "Intro\n```elixir\n:first\n```\nMiddle\n```elixir\n:second\n```"

      projection =
        TranscriptFixture.projection([
          {:assistant, text},
          {:system, "Trailing notice", :info}
        ])

      items = TranscriptNav.items(projection)

      assert [{reply_id, -1, :reply}, {reply_id, 0, :code_block}, {reply_id, 1, :code_block}] =
               items

      notice_line = TranscriptProjection.start_line(projection, 2)
      assert is_integer(notice_line)

      assert TranscriptNav.item_at_scroll(projection, items, Scroll.new(notice_line)) ==
               {reply_id, -1}
    end
  end

  describe "resolve_anchor/3" do
    test "resolves exact target, maps rail members to rail anchor, falls back to whole entry, else nil" do
      entries = [
        {1, {:user, "Prompt"}},
        {2, {:thinking, "Thinking", true, 100}},
        {3, tool("t1")},
        {4, {:assistant, "Intro\n```elixir\n:one\n```\n```elixir\n:two\n```"}}
      ]

      items = TranscriptNav.items(entries)

      assert TranscriptNav.resolve_anchor(items, entries, {4, 1}) == {4, 1}
      assert TranscriptNav.resolve_anchor(items, entries, {3, -1}) == {2, -1}
      assert TranscriptNav.resolve_anchor(items, entries, {2, -1}) == {2, -1}
      assert TranscriptNav.resolve_anchor(items, entries, {4, 9}) == {4, -1}
      assert TranscriptNav.resolve_anchor(items, entries, {99, 0}) == nil
      assert TranscriptNav.resolve_anchor(items, entries, nil) == nil
    end
  end

  describe "Panel.install_transcript/3" do
    test "epoch change clears viewport_anchor and focused_transcript_item, while in-epoch revision preserves viewport_anchor" do
      alias MingaEditor.Agent.UIState.Panel

      proj_v1 =
        TranscriptFixture.projection([{:user, "One"}, {:assistant, "Two"}],
          message_ids: [{1, nil}, {2, nil}]
        )

      proj_v1_rev =
        TranscriptFixture.projection(
          [{:user, "One"}, {:assistant, "Two"}, {:assistant, "Three"}],
          message_ids: [{1, nil}, {2, nil}, {3, nil}]
        )
        |> Map.put(:generation, proj_v1.generation)

      proj_v2 =
        TranscriptFixture.projection([{:user, "Fresh"}], message_ids: [{10, nil}])
        |> Map.put(:generation, make_ref())

      assert TranscriptProjection.presentation_epoch(proj_v2) !=
               TranscriptProjection.presentation_epoch(proj_v1)

      panel =
        Panel.new()
        |> Panel.install_transcript(proj_v1, :follow)
        |> Map.put(:viewport_anchor, {2, -1})
        |> Map.put(:focused_transcript_item, {2, -1})

      same_epoch = Panel.install_transcript(panel, proj_v1_rev, :keep)
      assert same_epoch.viewport_anchor == {2, -1}
      assert same_epoch.focused_transcript_item == {3, -1}

      new_epoch = Panel.install_transcript(same_epoch, proj_v2, :keep)
      assert new_epoch.viewport_anchor == nil
      assert new_epoch.focused_transcript_item == nil
    end

    test "unpinned focus stays frozen when new messages arrive in the same epoch" do
      alias MingaEditor.Agent.UIState.Panel

      proj_v1 =
        TranscriptFixture.projection([{:user, "One"}, {:assistant, "Two"}],
          message_ids: [{1, nil}, {2, nil}]
        )

      proj_v1_rev =
        TranscriptFixture.projection(
          [
            {:user, "One"},
            {:assistant, "Two"},
            {:assistant, "Three:\n```elixir\n:new\n```"}
          ],
          message_ids: [{1, nil}, {2, nil}, {3, nil}]
        )
        |> Map.put(:generation, proj_v1.generation)

      panel =
        Panel.new()
        |> Panel.install_transcript(proj_v1, :follow)
        |> Map.put(:scroll, Scroll.set_pinned(Scroll.new(0), false))
        |> Map.put(:focused_transcript_item, {1, -1})
        |> Map.put(:viewport_anchor, {1, -1})

      updated = Panel.install_transcript(panel, proj_v1_rev, :keep)
      assert updated.focused_transcript_item == {1, -1}
      assert updated.viewport_anchor == {1, -1}
    end
  end
end
