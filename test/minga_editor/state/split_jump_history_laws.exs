defmodule MingaEditor.State.SplitJumpHistoryLaws do
  # Lynx launches Lake in an external process to check the translated window operations.
  use ExUnit.Case, async: false
  use Lynx.Case

  alias MingaEditor.JumpList
  alias MingaEditor.State.Windows
  alias MingaEditor.Viewport
  alias MingaEditor.Window

  @moduletag timeout: 120_000
  @viewport Viewport.new(12, 40)

  laws "splitting and walking a sibling keep each pane's jump entries and walk index together" do
    law(
      independent_walks(buffer, entries, index, other_entries, other_index),
      expects:
        split_and_walk(buffer, entries, index, other_entries, other_index) ===
          {{entries, index}, {entries, index}, {other_entries, other_index}},
      proof: ~LEAN"""
      change Erlang.erlang.«=:=/2» _ _ = _
      simp [Erlang.erlang.«=:=/2»]
      """
    )
  end

  defp split_and_walk(buffer, entries, index, other_entries, other_index) do
    source = %Window{id: 1, content: {:buffer, buffer}, viewport: @viewport}
    source = Window.walk_jump_list(source, %JumpList{entries: entries, index: index})
    child = Window.inherit_navigation(%{source | id: 2, jump_list: JumpList.new()}, source)
    inherited = JumpList.entries(child.jump_list)

    panes =
      Windows.new({:split, :vertical, {:leaf, 1}, {:leaf, 2}, 0}, 2, 3, %{1 => source, 2 => child})

    walked = Window.walk_jump_list(child, %JumpList{entries: other_entries, index: other_index})
    panes = Windows.replace_window(panes, child.id, walked)
    parent = panes |> Windows.set_active(source.id) |> Windows.active_struct()

    {inherited, JumpList.entries(parent.jump_list),
     JumpList.entries(Windows.active_struct(panes).jump_list)}
  end
end
