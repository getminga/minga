defmodule MingaEditor.RenderModel.UI.StructuredListBuilderTest do
  use ExUnit.Case, async: true

  alias Minga.RenderModel.UI.{EmptyList, StructuredList}
  alias Minga.RenderModel.UI.StructuredList.{Hint, Row}
  alias MingaEditor.Quickfix
  alias MingaEditor.RenderModel.UI.StructuredListBuilder
  alias MingaEditor.Shell.Traditional.{DiagnosticsDrawer, QuickfixDrawer}

  test "build_diagnostics returns hidden list for nil" do
    assert StructuredListBuilder.build_diagnostics(nil, false) ==
             StructuredList.hidden(:diagnostics)
  end

  test "build_diagnostics maps rows, tone/glyph flags, focus-dependent hints, and empty recovery" do
    rows = [
      {1, {0, 4}, :error, "undefined function", "elixir"},
      {2, {3, 1}, :warning, "unused var", nil},
      {3, {5, 0}, :info, "note", "credo"},
      {4, {9, 2}, :hint, "style", ""}
    ]

    drawer =
      DiagnosticsDrawer.new(
        7,
        {{1, 1}, self(), 1, "file:///a.ex", 1},
        rows,
        :no_server
      )

    focused = StructuredListBuilder.build_diagnostics(drawer, true)
    assert focused.surface_id == :diagnostics
    assert focused.placement == :drawer
    assert focused.offer == 7
    assert focused.focused? == true
    assert focused.flags == 0x01
    assert focused.selected_id == 1
    assert focused.current_id == 0
    assert focused.title == "Diagnostics"

    assert focused.hints == [
             %Hint{key: "j/k", label: "move"},
             %Hint{key: "↩", label: "open"},
             %Hint{
               key: "q",
               label: "close",
               action_id: "close",
               accessibility_label: "Close Diagnostics"
             }
           ]

    assert {:diagnostics, raw_rows} = focused.rows
    assert is_tuple(raw_rows) and tuple_size(raw_rows) == 4
    assert StructuredList.row_count(focused) == 4

    assert StructuredList.rows(focused) == [
             %Row{
               id: 1,
               glyph: :error,
               tone: :error,
               flags: 0x0C,
               title: "undefined function",
               subtitle: "",
               badge: "elixir",
               meta: "1:5"
             },
             %Row{
               id: 2,
               glyph: :warning,
               tone: :warning,
               flags: 0x0C,
               title: "unused var",
               subtitle: "",
               badge: "",
               meta: "4:2"
             },
             %Row{
               id: 3,
               glyph: :info,
               tone: :info,
               flags: 0x00,
               title: "note",
               subtitle: "",
               badge: "credo",
               meta: "6:1"
             },
             %Row{
               id: 4,
               glyph: :hint,
               tone: :hint,
               flags: 0x00,
               title: "style",
               subtitle: "",
               badge: "",
               meta: "10:3"
             }
           ]

    unfocused = StructuredListBuilder.build_diagnostics(drawer, false)

    assert unfocused.hints == [
             %Hint{
               key: "q",
               label: "close",
               action_id: "close",
               accessibility_label: "Close Diagnostics"
             }
           ]

    empty_drawer =
      DiagnosticsDrawer.new(
        8,
        {{1, 1}, self(), 1, "file:///a.ex", 2},
        [],
        {:reported, "a.ex", [:elixir_ls]}
      )

    empty_model = StructuredListBuilder.build_diagnostics(empty_drawer, true)
    assert empty_model.selected_id == 0
    assert StructuredList.row_count(empty_model) == 0
    assert StructuredList.rows(empty_model) == []

    assert %EmptyList{
             title: "No problems reported.",
             selected: 0,
             actions: [
               %EmptyList.Action{
                 id: "lsp_restart",
                 key: "r",
                 label: "Restart language server"
               },
               %EmptyList.Action{id: "lsp_info", key: "", label: "Show what ran"}
             ]
           } = empty_model.empty
  end

  test "build_quickfix maps rows with glyph :none, accent/head-truncate flags, and current_id" do
    assert StructuredListBuilder.build_quickfix(nil, %Quickfix{}, false) ==
             StructuredList.hidden(:quickfix)

    list =
      Quickfix.replace(
        :captured,
        "grep",
        [
          {{"/tmp/lib/a.ex", {11, 3}, :file}, "def a, do: :ok"},
          {{"/tmp/lib/b.ex", {4, 0}, :file}, "def b, do: :ok"}
        ],
        "/tmp"
      )
      |> Map.put(:current, 0)

    drawer = QuickfixDrawer.new() |> QuickfixDrawer.move(list, :next)
    model = StructuredListBuilder.build_quickfix(drawer, list, true)

    assert model.surface_id == :quickfix
    assert model.offer == list.id
    assert model.focused? == true
    assert model.flags == 0x06
    assert model.selected_id == 2
    assert model.current_id == 1
    assert model.title == "Quickfix 2 · from grep"
    assert model.empty == nil

    assert {:quickfix, qf_tuple} = model.rows
    assert is_tuple(qf_tuple) and tuple_size(qf_tuple) == 2
    assert StructuredList.row_count(model) == 2

    assert model
           |> StructuredList.rows()
           |> Enum.map(&{&1.id, &1.glyph, &1.tone, &1.flags, &1.title, &1.subtitle}) == [
             {1, :none, :accent, 0x03, "lib/a.ex:12", "def a, do: :ok"},
             {2, :none, :accent, 0x03, "lib/b.ex:5", "def b, do: :ok"}
           ]

    assert Enum.map(model.hints, &{&1.key, &1.action_id, &1.accessibility_label}) == [
             {"↩", "", ""},
             {"]q [q", "", ""},
             {"q", "close", "Close Quickfix"}
           ]
  end

  test "build_observatory projects visible loading and collapsed tree states" do
    alias Minga.SystemObserver.{ProcessSnapshot, TreeNode}
    alias MingaEditor.Observatory.Data, as: ObservatoryData
    alias MingaEditor.Shell.Traditional.{Observatory, Sidebars}
    alias MingaEditor.Shell.Traditional.State, as: TraditionalState

    hidden = StructuredListBuilder.build_observatory(%TraditionalState{}, false)
    assert hidden.surface_id == :observatory
    assert hidden.placement == :sidebar
    assert hidden.offer == 0

    loading_shell = %TraditionalState{
      sidebars: Sidebars.open_observatory(%Sidebars{}, nil)
    }

    loading = StructuredListBuilder.build_observatory(loading_shell, true)
    assert loading.offer > 0
    assert loading.status == :loading
    assert loading.focused? == true

    child_pid = spawn(fn -> :ok end)
    sup_pid = self()

    child = %TreeNode{
      pid: child_pid,
      depth: 1,
      children: [],
      snapshot: %ProcessSnapshot{
        memory: 2048,
        message_queue_len: 5,
        reductions: 10,
        current_function: nil,
        registered_name: :child_worker,
        parent_pid: sup_pid,
        child_type: :worker,
        process_class: :worker
      }
    }

    tree = %TreeNode{
      pid: sup_pid,
      depth: 0,
      children: [child],
      snapshot: %ProcessSnapshot{
        memory: 1024,
        message_queue_len: 0,
        reductions: 10,
        current_function: nil,
        registered_name: :root_sup,
        parent_pid: nil,
        child_type: :supervisor,
        process_class: :supervisor
      }
    }

    obs =
      %Observatory{}
      |> Observatory.open(nil)
      |> Observatory.replace_data(ObservatoryData.visible(tree, []))

    populated =
      StructuredListBuilder.build_observatory(
        %TraditionalState{sidebars: %Sidebars{observatory: obs}},
        true
      )

    assert populated.status == :ready
    assert populated.status_label == "2"
    assert length(populated.rows) == 2
    assert [sup_row, child_row] = populated.rows
    assert sup_row.glyph == :supervisor
    assert sup_row.tone == :success
    assert Bitwise.band(sup_row.flags, StructuredList.row_expandable()) != 0
    assert Bitwise.band(sup_row.flags, StructuredList.row_expanded()) != 0
    assert child_row.parent_id == sup_row.id
    assert child_row.depth == 1
    assert child_row.tone == :warning

    collapsed_obs = Observatory.toggle_expand(obs, sup_pid)

    collapsed =
      StructuredListBuilder.build_observatory(
        %TraditionalState{sidebars: %Sidebars{observatory: collapsed_obs}},
        true
      )

    assert length(collapsed.rows) == 1
    assert Bitwise.band(hd(collapsed.rows).flags, StructuredList.row_expanded()) == 0
  end
end
