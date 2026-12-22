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

  describe "key_hints/1" do
    test "Tab always selects; Enter's word says what it does on that list" do
      assert MentionCompletion.key_hints(completion()) ==
               [{"↑↓", "move"}, {"⇥", "select"}, {"↩", "attach"}, {"esc", "close"}]

      model = %{
        prefix: "model gp",
        candidates: ["model gpt"],
        slash_candidates: [],
        model_session: self()
      }

      assert MentionCompletion.key_hints(model) ==
               [{"↑↓", "move"}, {"⇥", "select"}, {"↩", "switch"}, {"esc", "close"}]

      thinking = %{prefix: "thinking ", candidates: ["thinking low"], slash_candidates: []}

      assert MentionCompletion.key_hints(thinking) ==
               [{"↑↓", "move"}, {"⇥", "select"}, {"↩", "set"}, {"esc", "close"}]
    end

    test "a popup with no rows only closes" do
      assert MentionCompletion.key_hints(%{prefix: "", candidates: []}) == [{"esc", "close"}]
    end
  end
end
