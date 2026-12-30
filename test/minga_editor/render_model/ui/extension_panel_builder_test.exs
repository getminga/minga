defmodule MingaEditor.RenderModel.UI.ExtensionPanelBuilderTest do
  use ExUnit.Case, async: true

  alias Minga.Extension.{CodeLease, InvocationContext, Panel, Publication}

  alias Minga.RenderModel.UI.ExtensionPanel.Content.{
    KeyValue,
    Progress,
    Separator,
    StyledRun,
    StyledText,
    Table,
    Text,
    Tree,
    TreeNode
  }

  alias MingaEditor.Agent.SemanticUI.Registry
  alias MingaEditor.Extension.PanelOffers
  alias MingaEditor.Frontend.Emit.Context
  alias MingaEditor.RenderModel.UI.{ExtensionPanelBuilder, PopoverCardBuilder}
  alias MingaEditor.RenderPipeline.TestHelpers

  setup do
    {:ok, host} = Publication.host(start_supervised!({Publication, name: nil}))

    admission =
      start_supervised!(
        {CodeLease, name: :"panel_builder_lease_#{System.unique_integer([:positive])}"}
      )

    source = {:extension, :panel_builder_test}
    {:ok, origin} = CodeLease.prepare_publication(source, [__MODULE__], host, server: admission)
    :ok = CodeLease.activate_source(source, [__MODULE__], server: admission)
    %{host: host, origin: origin}
  end

  test "converts supported structured blocks before rendering, and pins visible layout", %{
    host: host,
    origin: origin
  } do
    InvocationContext.with_publication(origin.source, origin, fn ->
      :ok =
        Panel.set(:panel_builder_test, :status, %{
          title: "Status",
          position: :right,
          size: {:lines, 8},
          content: [
            {:text, "Hello"},
            {:styled_text, [{"Bold", 0x112233, [bold: true]}]},
            {:table, %{columns: ["Name"], rows: [["Minga"]], selected: 0}},
            {:key_value, [{"Mode", "Ready"}]},
            {:separator},
            {:progress, %{label: "Build", percent: 42}},
            {:tree, %{nodes: [%{label: "root", expanded: true, children: [%{label: "child"}]}]}}
          ]
        })

      state = TestHelpers.base_state(panel_publication: host) |> PanelOffers.capture()
      frame = Context.from_editor_state(state)
      :ok = Panel.hide(:panel_builder_test, :status)

      assert [
               %{
                 title: "Status",
                 position: :right,
                 size: {:lines, 8},
                 content: [
                   %Text{text: "Hello"},
                   %StyledText{
                     runs: [%StyledRun{text: "Bold", fg: 0x112233, attrs: %{bold?: true}}]
                   },
                   %Table{selected: 0, rows: [["Minga"]]},
                   %KeyValue{pairs: [{"Mode", "Ready"}]},
                   %Separator{},
                   %Progress{percent: 42},
                   %Tree{
                     nodes: [
                       %TreeNode{
                         label: "root",
                         expanded?: true,
                         children: [%TreeNode{label: "child"}]
                       }
                     ]
                   }
                 ]
               }
             ] = ExtensionPanelBuilder.build(frame).panels

      assert ExtensionPanelBuilder.build(Context.from_editor_state(PanelOffers.capture(state))).panels ==
               []
    end)
  end

  test "reordering semantic cards while an older frame waits never mutates its presentation", %{
    host: host
  } do
    source = {:bundle, :priorities}
    entries = [dashboard("a", 1), dashboard("b", 2)]
    :ok = Registry.register_many(host, source, entries)
    state = TestHelpers.base_state(panel_publication: host) |> PanelOffers.capture()
    pinned = Context.from_editor_state(state)
    assert [a, b] = cards(pinned)
    assert ["a", "b"] == Enum.map([a, b], &hd(&1.blocks).text)

    :ok = Registry.register_many(host, source, [dashboard("b", 1), dashboard("a", 2)])
    assert [^a, ^b] = cards(pinned)
    assert [new_b, new_a] = cards(Context.from_editor_state(PanelOffers.capture(state)))
    assert ["b", "a"] == Enum.map([new_b, new_a], &hd(&1.blocks).text)
    assert new_a.card_id == a.card_id
    assert new_b.card_id == b.card_id
    assert new_a.offer != a.offer
    assert new_b.offer != b.offer
  end

  defp cards(ctx),
    do: Enum.filter(PopoverCardBuilder.build(ctx), &(&1.surface_id == :extension_panel))

  defp dashboard(id, priority) do
    %{id: id, priority: priority, surface: :dashboard_section, payload: [%Text{text: id}]}
  end
end
