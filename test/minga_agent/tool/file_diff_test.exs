defmodule MingaAgent.Tool.FileDiffTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Tool.FileDiff

  test "a balanced rewrite exceeds the edit budget even when the line counts match" do
    before = Enum.map_join(1..160, &"old-#{&1}\n")
    within = Enum.map_join(1..160, fn i -> if i <= 128, do: "new-#{i}\n", else: "old-#{i}\n" end)
    over = String.replace(within, "old-129\n", "new-129\n")

    assert FileDiff.counts(before, within) == {128, 128}
    assert FileDiff.counts(before, over) == nil
  end
end
