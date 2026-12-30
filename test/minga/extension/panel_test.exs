defmodule Minga.Extension.PanelTest do
  use ExUnit.Case, async: true

  alias Minga.Extension.{CodeLease, InvocationContext, Panel, Publication}
  alias Minga.RenderModel.UI.ExtensionPanel.Content.{Table, Text}

  setup do
    {:ok, host} = Publication.host(start_supervised!({Publication, name: nil}))

    admission =
      start_supervised!({CodeLease, name: :"panel_lease_#{System.unique_integer([:positive])}"})

    source = {:extension, :panel_test}
    {:ok, origin} = CodeLease.prepare_publication(source, [__MODULE__], host, server: admission)
    :ok = CodeLease.activate_source(source, [__MODULE__], server: admission)
    %{host: host, origin: origin, admission: admission}
  end

  test "the default SDK attributes only the host invocation", %{host: host, origin: origin} do
    assert {:error, :publication_context_unavailable} = Panel.set(:panel_test, "status", %{})

    in_context(origin, fn ->
      assert :ok =
               Panel.set(:panel_test, "status", %{
                 title: "First",
                 content: [{:text, "Before render"}]
               })

      assert {:error, :publication_context_unavailable} = Panel.hide(:another_extension, "status")
      assert [%{title: "First", content: [%Text{text: "Before render"}]}] = visible_models(host)
      assert :ok = Panel.hide(:panel_test, "status")
      assert visible_models(host) == []
      assert :ok = Panel.show(:panel_test, "status")
      assert [%{title: "First"}] = visible_models(host)
      assert :ok = Panel.remove(:panel_test, "status")
      assert visible_models(host) == []
    end)
  end

  test "an old activation cannot publish, alter visibility, or withdraw a replacement", %{
    host: host,
    origin: old,
    admission: admission
  } do
    assert :ok = in_context(old, fn -> Panel.set(:panel_test, "same", %{title: "Old"}) end)
    {:ok, token} = CodeLease.quiesce_source(old.source, server: admission)
    :ok = CodeLease.complete_unload(token, server: admission)
    assert :ok = Publication.retire(old)

    {:ok, replacement} =
      CodeLease.prepare_publication(old.source, [__MODULE__], host, server: admission)

    :ok = CodeLease.activate_source(old.source, [__MODULE__], server: admission)

    assert :ok =
             in_context(replacement, fn -> Panel.set(:panel_test, "same", %{title: "New"}) end)

    in_context(old, fn ->
      assert {:error, :stale_activation} = Panel.set(:panel_test, "same", %{title: "Stale"})
      assert {:error, _} = Panel.hide(:panel_test, "same")
      assert :ok = Publication.retire(old)
    end)

    assert [%{title: "New"}] = visible_models(host)
  end

  test "editorless setup accepts valid declarations only for its own source", %{host: host} do
    source = {:extension, :panel_test}
    context = {:editorless_setup, source, [__MODULE__]}

    InvocationContext.with_publication(source, context, fn ->
      assert :ok = Panel.set(:panel_test, "status", %{title: "Ready"})

      assert {:error, :publication_context_unavailable} =
               Panel.set(:another_extension, "status", %{})

      assert {:error, {:invalid, :position}} =
               Panel.set(:panel_test, "status", %{position: :center})

      assert {:error, {:action_handler_not_owned, Enum}} =
               Panel.set(:panel_test, "status", %{action_handler: {Enum, :find}})

      InvocationContext.without_publication(fn ->
        assert {:error, :publication_context_unavailable} = Panel.set(:panel_test, "status", %{})
      end)
    end)

    assert {:error, :publication_context_unavailable} = Panel.set(:panel_test, "status", %{})
    assert visible_models(host) == []
  end

  test "wire and resource limits reject one-over values without replacing the previous panel", %{
    host: host,
    origin: origin
  } do
    str = &String.duplicate("x", &1)

    actions = fn n ->
      for i <- 1..n, do: %{id: "action-#{i}", label: "Action", enabled?: false}
    end

    cells = fn n -> List.duplicate("x", n) end

    limits = [
      {:title, str.(65_535), str.(65_536)},
      {:size, {:lines, 65_535}, {:lines, 65_536}},
      {:size, {:percent, 100}, {:percent, 101}},
      {:actions, actions.(255), actions.(256)},
      {:actions, [%{id: str.(255), label: "Label", enabled?: false}],
       [%{id: str.(256), label: "Label", enabled?: false}]},
      {:actions, [%{id: "id", label: str.(65_535), enabled?: false}],
       [%{id: "id", label: str.(65_536), enabled?: false}]},
      {:content, [{:table, %{columns: cells.(255)}}], [{:table, %{columns: cells.(256)}}]},
      {:content, [{:table, %{columns: [str.(65_535)]}}], [{:table, %{columns: [str.(65_536)]}}]},
      {:content, [{:progress, %{label: str.(65_535), percent: 100}}],
       [{:progress, %{label: str.(65_536), percent: 100}}]},
      {:content, List.duplicate({:separator}, 4096), List.duplicate({:separator}, 4097)},
      {:content, [{:styled_text, List.duplicate({"", 0, []}, 65_535)}],
       [{:styled_text, List.duplicate({"", 0, []}, 65_536)}]},
      {:content, [{:styled_text, [{"color", 0xFF_FFFF, []}]}],
       [{:styled_text, [{"color", 0x100_0000, []}]}]}
    ]

    in_context(origin, fn ->
      for {key, limit, over} <- limits do
        assert :ok = Panel.set(:panel_test, "boundary", %{key => limit})
        {version, [before]} = Publication.visible_panels(host)
        assert {:error, _} = Panel.set(:panel_test, "boundary", %{key => over})
        assert {^version, [^before]} = Publication.visible_panels(host)
      end

      assert :ok =
               Panel.set(:panel_test, "boundary", %{
                 content: [
                   {:text,
                    str.(
                      1_048_576 - :erlang.external_size({"boundary", %{content: [{:text, ""}]}})
                    )}
                 ]
               })

      assert {:error, :publication_too_large} =
               Panel.set(:panel_test, "boundary", %{content: [{:text, str.(1_048_577)}]})
    end)
  end

  test "malformed UTF-8, enum, nested content and action entries preserve valid state", %{
    host: host,
    origin: origin
  } do
    in_context(origin, fn ->
      assert :ok =
               Panel.set(:panel_test, "current", %{
                 title: "Good",
                 content: [{:table, %{columns: ["Name"], rows: [["Minga"]], selected: 0}}]
               })

      {version, prior} = Publication.visible_panels(host)

      for bad <- [
            %{title: <<255>>},
            %{title: "before\0after"},
            %{position: :center},
            %{visible: :hidden},
            %{size: {:lines, 0}},
            %{content: [{:table, %{columns: ["Name"], rows: [[42]]}}]},
            %{content: [{:tree, %{nodes: [%{label: "root", children: :invalid}]}}]},
            %{content: [{:progress, %{label: "build", percent: 101}}]},
            %{actions: [%{id: "go", label: "Go"}]},
            %{actions: [%{id: "go", label: "Go"}], action_handler: {__MODULE__, :not_exported}},
            %{actions: [%{id: "go", label: "Go"}], action_handler: {Enum, :reduce}},
            %{
              actions: [
                %{id: "x", label: "One", enabled?: false},
                %{id: "x", label: "Two", enabled?: false}
              ]
            },
            %{actions: [%{id: "", label: "Empty id", enabled?: false}]}
          ] do
        assert {:error, _} = Panel.set(:panel_test, "current", bad)
        assert {^version, ^prior} = Publication.visible_panels(host)
      end

      assert [%{content: [%Table{rows: [["Minga"]], selected: 0}]}] = visible_models(host)
    end)
  end

  test "native footer input checks unsigned IDs and exact UTF-8 byte limits", %{
    host: host,
    origin: origin
  } do
    max_id = 0xFFFF_FFFF_FFFF_FFFF
    max_bytes = String.duplicate("λ", 32_767) <> "\0"

    options = fn input ->
      %{actions: [%{id: "go", label: "Go", enabled?: false, native_input: input}]}
    end

    in_context(origin, fn ->
      assert :ok =
               Panel.set(:panel_test, "limits", options.({:payload, max_id, max_id, max_bytes}))

      {version, prior} = Publication.visible_panels(host)

      invalid_input = {:invalid, :native_input}

      for {invalid, reason} <- [
            {{:payload, -1, 0, ""}, invalid_input},
            {{:payload, max_id + 1, 0, ""}, invalid_input},
            {{:payload, 0, -1, ""}, invalid_input},
            {{:payload, 0, max_id + 1, ""}, invalid_input},
            {{:payload, 0, 0, max_bytes <> "!"}, invalid_input},
            {{:payload, 0, 0, <<0xFF>>}, :invalid_publication_data},
            {{:payload, 0, 0, :not_bytes}, invalid_input}
          ] do
        assert {:error, ^reason} = Panel.set(:panel_test, "limits", options.(invalid))

        assert {^version, ^prior} = Publication.visible_panels(host)
      end
    end)
  end

  defp in_context(origin, fun), do: InvocationContext.with_publication(origin.source, origin, fun)

  defp visible_models(host) do
    {_version, slots} = Publication.visible_panels(host)
    Enum.map(slots, & &1.value.panel)
  end
end
