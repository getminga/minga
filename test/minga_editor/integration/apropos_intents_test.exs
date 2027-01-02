defmodule MingaEditor.Integration.AproposIntentsTest do
  @moduledoc false

  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Help.Reference
  alias Minga.Help.Search
  alias MingaEditor.Target
  alias MingaEditor.UI.Picker
  alias MingaEditor.UI.Picker.Candidate
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.Scorer

  @phrases Path.expand("../../fixtures/help/intent_queries.json", __DIR__)
  @picker_id "MingaEditor.Extension.Picker.open/3"
  @sidebar_registration "MingaEditor.Extension.Sidebar.register/2"

  test "native query edits preserve every Help rank and clearing restores browsing" do
    assert {:ok, ref} = Reference.load()
    corpus = Reference.entries(ref)
    ctx = start_editor("source")
    send_keys_sync(ctx, "<SPC>ha")

    empty = picker(ctx)
    original_rows = Picker.all_matches(empty)
    assert Enum.sort(reference_ids(empty)) == Enum.map(corpus, & &1["id"])
    assert Enum.any?(original_rows, &match?(%Item{id: {:command, _}}, &1))
    assert Enum.any?(original_rows, &match?(%Item{id: {:option, _}}, &1))

    for %{"query" => query, "target" => target} <- @phrases |> File.read!() |> JSON.decode!() do
      assert {:matches, matches} = Search.query(ref, query, length(corpus))
      expected = Enum.map(matches, & &1["id"])
      assert target in Enum.take(expected, 3)

      edit_query(ctx, query)
      typed = picker(ctx)
      assert typed.query == query
      assert reference_ids(typed) == expected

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

  test "Describe function and Apropos open a unique callable and offer each distinct arity" do
    ctx = start_editor("unchanged")

    for keys <- ["<SPC>hf", "<SPC>ha"] do
      send_keys_sync(ctx, keys)
      edit_query(ctx, "MingaEditor.Extension.Sidebar.register")
      assert reference_ids(picker(ctx)) == [@sidebar_registration]
      send_keys_sync(ctx, "<CR>")
      assert active_content(ctx) =~ "# #{@sidebar_registration}\n"
      assert active_content(ctx) =~ "`:left`"
      assert active_content(ctx) =~ "`placement: :right`"

      send_keys_sync(ctx, keys)
      edit_query(ctx, "Minga.Config.bind")
      assert reference_ids(picker(ctx)) == ["Minga.Config.bind/4", "Minga.Config.bind/5"]
      activate_reference(ctx, "Minga.Config.bind/5")
      assert active_content(ctx) =~ "# Minga.Config.bind/5\n"

      send_keys_sync(ctx, keys)
      edit_query(ctx, "Minga.Config.register_declared_command")
      assert reference_ids(picker(ctx)) == []

      edit_query(ctx, "Minga.API.content")
      assert reference_ids(picker(ctx)) == ["Minga.API.content/1"]

      edit_query(ctx, "Minga.API.content/0")
      assert reference_ids(picker(ctx)) == ["Minga.API.content/1"]
      send_keys_sync(ctx, "<CR>")
      assert active_content(ctx) =~ "# Minga.API.content/1\n"
    end

    send_keys_sync(ctx, "<SPC>hf")
    edit_query(ctx, "Enum.map")

    assert Enum.any?(
             Picker.all_matches(picker(ctx)),
             &match?(%Item{id: {:function, Enum, :map, 2}, group: "General symbols"}, &1)
           )

    assert buffer_content(ctx) == "unchanged"
  end

  test "Apropos opens the supported placement contract rather than a live sidebar command" do
    ctx = start_editor("source")

    for query <- ["sidebar", "right sidebar", "register an extension sidebar"] do
      send_keys_sync(ctx, "<SPC>ha")
      edit_query(ctx, query)

      assert [%Item{id: {:reference, @sidebar_registration}} | _] =
               Picker.all_matches(picker(ctx))

      if query == "sidebar" do
        assert Enum.any?(
                 Picker.all_matches(picker(ctx)),
                 &match?(%Item{id: {:command, "command:sidebar_picker"}, group: "Commands"}, &1)
               )
      end

      send_keys_sync(ctx, "<CR>")
      assert active_content(ctx) =~ "# #{@sidebar_registration}\n"
      assert active_content(ctx) =~ "`:left`"
      assert active_content(ctx) =~ "`placement: :right`"
    end
  end

  test "pasting a sidebar Help link into Describe Function or Apropos opens its guide at the heading" do
    ctx = start_editor("unchanged")
    open_help(ctx, "MingaEditor.Extension.Sidebar")

    assert [_, operation] =
             Regex.run(
               ~r/\[`MingaEditor\.Extension\.Sidebar\.register\/2`\]\((help:[^)]+)\)/,
               active_content(ctx)
             )

    open_help(ctx, operation)
    help = active_window_buffer(ctx)

    assert Minga.Buffer.buffer_name(help) == "*Help*"
    assert active_content(ctx) =~ "# MingaEditor.Extension.Sidebar.register/2"

    assert [_, link] =
             Regex.run(~r/\[sidebar contributions guide\]\((help:[^)]+)\)/, active_content(ctx))

    assert link == "help:guide:minga/extension_api#sidebar-contributions"

    send_keys_sync(ctx, "<SPC>hf")
    paste(ctx, link)
    send_keys_sync(ctx, "<CR>")
    assert active_window_buffer(ctx) == help
    assert_heading(ctx, "### Sidebar contributions")

    send_keys_sync(ctx, "<SPC>ha")
    paste(ctx, link)
    %{activation_offer: offer} = modal_picker!(ctx).picker_ui
    assert [{row_id, _, _}] = offer.items

    send_gui_action_sync(ctx, %Target{
      surface: :picker,
      intent: :activate_item,
      generation: offer.generation,
      item_id: <<row_id::32>>
    })

    assert active_window_buffer(ctx) == help
    assert_heading(ctx, "### Sidebar contributions")
    assert buffer_content(ctx) == "unchanged"
  end

  test "SDK links lead from installed pages to a published guide and an ExDoc type" do
    ctx = start_editor("source")
    open_help(ctx, "help:guide:minga_sdk/readme")
    readme = active_content(ctx)
    assert readme =~ "[Extension API](help:guide:minga/extension_api)"

    assert [_, guide_link] = Regex.run(~r/\[Model routes\]\((help:[^)]+)\)/, readme)
    open_help(ctx, guide_link)
    assert_heading(ctx, "## Model routes")

    open_help(ctx, "help:MingaEditor.Extension.Sidebar.register/2")

    assert [_, type_link] =
             Regex.run(~r/\[`t:register_attrs\/0`\]\((help:[^)]+)\)/, active_content(ctx))

    open_help(ctx, type_link)
    assert active_content(ctx) =~ "# t:MingaEditor.Extension.Sidebar.register_attrs/0"
    assert active_content(ctx) =~ "@type register_attrs()"
  end

  defp activate_reference(ctx, canonical) do
    %{activation_offer: offer} = modal_picker!(ctx).picker_ui

    assert {row_id, _index, %Item{}} =
             Enum.find(offer.items, fn {_row_id, _index, item} ->
               item.id == {:reference, canonical}
             end)

    send_gui_action_sync(ctx, %Target{
      surface: :picker,
      intent: :activate_item,
      generation: offer.generation,
      item_id: <<row_id::32>>
    })
  end

  defp assert_heading(ctx, heading) do
    content = active_content(ctx)
    assert String.starts_with?(content, "# guide:minga/extension_api\n")

    {line, 0} = ctx |> active_window_buffer() |> Minga.Buffer.cursor()
    assert line > 0
    assert content |> String.split("\n") |> Enum.at(line) == heading
  end

  defp open_help(ctx, query) do
    send_keys_sync(ctx, "<SPC>ha")
    paste(ctx, query)
    send_keys_sync(ctx, "<CR>")
  end

  defp paste(ctx, text), do: send(ctx.editor, {:minga_input, {:paste_event, text}})

  defp picker(ctx), do: modal_picker!(ctx).picker_ui.picker

  defp reference_ids(picker) do
    for %Item{id: {:reference, id}} <- Picker.all_matches(picker), do: id
  end

  defp edit_query(ctx, query) do
    state = modal_picker!(ctx).picker_ui
    generation = state.query_generation
    seq = state.acknowledged_query_edit_seq + 1
    send_gui_action_sync(ctx, {:picker_query_changed, generation, seq, query})
  end
end
