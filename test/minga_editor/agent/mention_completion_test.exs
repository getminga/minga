defmodule MingaEditor.Agent.MentionCompletionTest do
  use ExUnit.Case, async: true

  alias MingaEditor.Agent.MentionCompletion
  alias MingaEditor.Agent.MentionRanking.Signals

  @files ["a.ex", "b.ex", "c.ex"]

  defp completion(files \\ @files),
    do: MentionCompletion.new(@files, %Signals{open: files}, 0, 0)

  test "select_next moves down and wraps from the last row to the first" do
    comp = completion()
    assert MentionCompletion.selected_path(comp) == "a.ex"

    comp = MentionCompletion.select_next(comp)
    assert MentionCompletion.selected_path(comp) == "b.ex"

    comp = comp |> MentionCompletion.select_next() |> MentionCompletion.select_next()
    assert comp.selected == 0
    assert MentionCompletion.selected_path(comp) == "a.ex"
  end

  test "select_prev moves up and wraps from the first row to the last" do
    comp = MentionCompletion.select_prev(completion())
    assert MentionCompletion.selected_path(comp) == "c.ex"

    comp = MentionCompletion.select_prev(comp)
    assert MentionCompletion.selected_path(comp) == "b.ex"
  end

  test "moving the selection with no rows keeps it empty" do
    comp = completion([])
    assert comp.candidates == []
    assert MentionCompletion.select_next(comp) == comp
    assert MentionCompletion.select_prev(comp) == comp
    assert MentionCompletion.selected_path(comp) == nil
  end
end
