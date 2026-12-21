defmodule MingaEditor.Agent.TranscriptNavTest do
  use ExUnit.Case, async: true

  alias MingaAgent.ToolCall
  alias MingaAgent.TurnUsage
  alias MingaEditor.Agent.TranscriptNav
  alias MingaEditor.Agent.UIState

  defp tool(id, name \\ "read_file"), do: {:tool_call, ToolCall.new(id, name, %{})}

  describe "items/1" do
    test "groups consecutive thinking and tool calls into one rail and skips usage and system entries" do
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

    test "blur_transcript/1 and set_input_focused/2 clear focused_transcript_item" do
      items = [{1, -1, :user}, {2, -1, :rail}]

      ui = %UIState{} |> UIState.focus_latest_transcript_item(items)
      assert ui.panel.focused_transcript_item == {2, -1}

      assert UIState.blur_transcript(ui).panel.focused_transcript_item == nil
      assert UIState.set_input_focused(ui, true).panel.focused_transcript_item == nil
      assert UIState.clear_transcript_focus(ui).panel.focused_transcript_item == nil
    end
  end
end
