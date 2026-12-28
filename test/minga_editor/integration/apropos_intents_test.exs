defmodule MingaEditor.Integration.AproposIntentsTest do
  @moduledoc false

  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Help.Reference
  alias Minga.Help.Search
  alias MingaEditor.UI.Picker
  alias MingaEditor.UI.Picker.Candidate
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.Scorer

  @phrases Path.expand("../../fixtures/help/intent_queries.json", __DIR__)
  @picker_id "MingaEditor.Extension.Picker.open/3"

  test "native query edits preserve every supported rank and clearing restores browsing" do
    assert {:ok, ref} = Reference.load()
    corpus = Reference.entries(ref)
    ctx = start_editor("source")
    send_keys_sync(ctx, "<SPC>ha")

    empty = picker(ctx)
    original_rows = Picker.all_matches(empty)
    assert supported_ids(empty) == Enum.map(corpus, & &1["id"])
    assert Enum.any?(original_rows, &match?(%Item{id: {:command, _}}, &1))
    assert Enum.any?(original_rows, &match?(%Item{id: {:option, _}}, &1))

    for %{"query" => query, "target" => target} <- @phrases |> File.read!() |> JSON.decode!() do
      assert {:matches, matches} = Search.query(ref, query, length(corpus))
      expected = Enum.map(matches, & &1["id"])
      assert target in Enum.take(expected, 3)

      edit_query(ctx, query)
      typed = picker(ctx)
      assert typed.query == query
      assert supported_ids(typed) == expected

      assert Picker.count_matching(typed, &match?(%Item{id: {:reference, _}}, &1)) ==
               length(expected)

      assert length(Picker.all_matches(typed)) == typed.match_count

      edit_query(ctx, "")
      cleared = picker(ctx)
      assert Picker.all_matches(cleared) == original_rows
      assert cleared.match_count == length(original_rows)
    end
  end

  test "a supported intent succeeds when the old label and summary scorer finds no match" do
    query = "select results in an extension"
    assert {:ok, ref} = Reference.load()
    assert {:ok, entry} = Reference.lookup(ref, @picker_id)

    candidate =
      Candidate.from_item(
        %Item{id: @picker_id, label: @picker_id, description: entry["summary"]},
        0
      )

    assert Scorer.score_candidate(candidate, String.split(query)) == 0
    assert {:matches, [%{"id" => @picker_id}]} = Search.query(ref, query, 1)
  end

  defp picker(ctx), do: modal_picker!(ctx).picker_ui.picker

  defp supported_ids(picker) do
    for %Item{id: {:reference, id}} <- Picker.all_matches(picker), do: id
  end

  defp edit_query(ctx, query) do
    state = modal_picker!(ctx).picker_ui
    generation = state.query_generation
    seq = state.acknowledged_query_edit_seq + 1
    send_gui_action_sync(ctx, {:picker_query_changed, generation, seq, query})
  end
end
