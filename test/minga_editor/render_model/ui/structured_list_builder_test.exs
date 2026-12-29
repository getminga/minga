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
    assert model.title == "Quickfix"
    assert model.subtitle == "2 · from grep"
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

  test "build_extension_sidebars projects sections, secondary actions, and only the active_left winner" do
    alias Minga.RenderModel.UI.StructuredList.Control
    alias MingaEditor.Extension.Sidebar
    alias MingaEditor.Extension.Sidebar.Snapshot
    alias MingaEditor.Frontend.Emit.Context

    table = :"sidebar_builder_test_#{System.unique_integer([:positive])}"
    start_supervised!({Sidebar, name: table, notify: false})

    # Pick two ids where the higher-priority sidebar (priority 10) also has a higher instance_id.
    {low_id, high_id} =
      [{"ext_a", "ext_b"}, {"ext_c", "ext_d"}, {"ext_e", "ext_f"}, {"ext_g", "ext_h"}]
      |> Enum.find_value(fn {a, b} ->
        ia = StructuredList.extension_sidebar_instance_id(a)
        ib = StructuredList.extension_sidebar_instance_id(b)
        if ia < ib, do: {a, b}, else: {b, a}
      end)

    assert StructuredList.extension_sidebar_instance_id(high_id) >
             StructuredList.extension_sidebar_instance_id(low_id)

    toolbar = %Control{kind: :toolbar, label: "Refresh", action_id: "refresh"}
    row_action = %Control{kind: :row_action, label: "Pin", action_id: "pin"}

    assert :ok =
             Sidebar.register(table, {:extension, :low}, %{
               id: low_id,
               display_name: "Low Priority",
               priority: 50,
               visible?: true,
               focused?: false,
               snapshot: Snapshot.new(rows: [%{id: "l1", text: "Low item"}])
             })

    assert :ok =
             Sidebar.register(table, {:extension, :high}, %{
               id: high_id,
               display_name: "High Priority",
               priority: 10,
               visible?: true,
               focused?: false,
               snapshot:
                 Snapshot.new(
                   controls: [toolbar],
                   selected_id: "h_sec",
                   active_id: "h_sec",
                   rows: [
                     %{id: "h_sec", text: "Pinned", section_header?: true, actions: [row_action]},
                     %{id: "h_1", text: "Primary item", actions: [row_action]}
                   ]
                 )
             })

    ctx = %Context{
      intent: %{frame: %{sidebar_registry: table}},
      workspace: nil,
      windows: nil,
      layout: nil,
      font_registry: nil,
      title: ""
    }

    assert [projected] = StructuredListBuilder.build_extension_sidebars(ctx)
    assert projected.title == "High Priority"
    assert projected.instance_id == StructuredList.extension_sidebar_instance_id(high_id)
    assert projected.controls == [toolbar]
    assert projected.selected_id == 0
    assert projected.current_id == 0
    assert [sec_row, item_row] = projected.rows
    assert sec_row.flags == StructuredList.row_section_header()
    assert sec_row.actions == []
    assert item_row.flags == StructuredList.row_actionable()
    assert item_row.actions == [row_action]

    # Focusing the lower-priority sidebar switches the winning projection.
    assert :ok = Sidebar.focus_left(table, low_id)
    assert [focused_low] = StructuredListBuilder.build_extension_sidebars(ctx)
    assert focused_low.title == "Low Priority"
  end

  test "build_extension_sidebars supports Snapshot.control/1 flags and legacy structs missing :controls" do
    alias MingaEditor.Extension.Sidebar
    alias MingaEditor.Extension.Sidebar.Snapshot
    alias MingaEditor.Frontend.Emit.Context

    table = :"sidebar_control_test_#{System.unique_integer([:positive])}"
    start_supervised!({Sidebar, name: table, notify: false})

    toolbar = Snapshot.control(label: "Sync", action_id: "sync", disabled?: true)

    row_action =
      Snapshot.control(kind: :row_action, label: "Pin", action_id: "pin", active?: true)

    assert :ok =
             Sidebar.register(table, :config, %{
               id: "ctl_ext",
               display_name: "Controls",
               visible?: true,
               focused?: true,
               snapshot:
                 Snapshot.new(
                   controls: [toolbar],
                   rows: [%{id: "r1", text: "Row 1", actions: [row_action]}]
                 )
             })

    ctx = %Context{
      intent: %{frame: %{sidebar_registry: table}},
      workspace: nil,
      windows: nil,
      layout: nil,
      font_registry: nil,
      title: ""
    }

    assert [projected] = StructuredListBuilder.build_extension_sidebars(ctx)
    assert [proj_toolbar] = projected.controls
    assert proj_toolbar.kind == :toolbar
    assert proj_toolbar.flags == 0x02
    assert [proj_row] = projected.rows
    assert [proj_action] = proj_row.actions
    assert proj_action.kind == :row_action
    assert proj_action.flags == 0x01

    legacy =
      Map.delete(
        %Snapshot{
          rows: [%{id: "1", text: "Item"}],
          status: :ready,
          structural_fingerprint: 1,
          selection_fingerprint: 2
        },
        :controls
      )

    assert :ok = Sidebar.publish_snapshot(table, :config, "ctl_ext", legacy)
    assert [legacy_projected] = StructuredListBuilder.build_extension_sidebars(ctx)
    assert legacy_projected.controls == []
    assert [%{title: "Item", actions: []}] = legacy_projected.rows
  end

  test "build_extension_sidebars forwards subtitle and meta and maps conflict git statuses" do
    alias MingaEditor.Extension.Sidebar
    alias MingaEditor.Extension.Sidebar.Snapshot
    alias MingaEditor.Frontend.Emit.Context

    table = :"sidebar_meta_test_#{System.unique_integer([:positive])}"
    start_supervised!({Sidebar, name: table, notify: false})

    assert :ok =
             Sidebar.register(table, :config, %{
               id: "meta_ext",
               display_name: "Git",
               visible?: true,
               focused?: true,
               snapshot:
                 Snapshot.new(
                   rows: [
                     %{
                       id: "r1",
                       text: "file.ex",
                       subtitle: "lib/",
                       meta: "+2 -1",
                       git_status: :conflict
                     },
                     %{
                       id: "r2",
                       text: "other.ex",
                       git_status: "conflict",
                       subtitle: nil,
                       meta: 12
                     },
                     %{id: "r3", text: "third.ex", git_status: :conflicted},
                     %{id: "r4", text: "fourth.ex", git_status: "conflicted"}
                   ]
                 )
             })

    ctx = %Context{
      intent: %{frame: %{sidebar_registry: table}},
      workspace: nil,
      windows: nil,
      layout: nil,
      font_registry: nil,
      title: ""
    }

    assert [projected] = StructuredListBuilder.build_extension_sidebars(ctx)
    assert [r1, r2, r3, r4] = projected.rows

    assert r1.subtitle == "lib/"
    assert r1.meta == "+2 -1"
    assert r1.glyph == :git_conflicted
    assert r1.tone == :error

    assert r2.subtitle == ""
    assert r2.meta == ""
    assert r2.glyph == :git_conflicted
    assert r2.tone == :error

    assert r3.glyph == :git_conflicted
    assert r3.tone == :error
    assert r4.glyph == :git_conflicted
    assert r4.tone == :error
  end

  test "build_edit_timeline tracks selection with current_id instead of row tone" do
    alias MingaEditor.Agent.{EditTimeline, FileChange}
    alias MingaEditor.Frontend.Emit.Context
    alias MingaEditor.State.Windows
    alias MingaEditor.Window.Content

    timeline =
      EditTimeline.new()
      |> EditTimeline.record_edit(%FileChange{
        path: "lib/a.ex",
        before_content: "old",
        after_content: "new",
        tool_call_id: "1",
        tool_name: :edit_file
      })
      |> EditTimeline.record_edit(%FileChange{
        path: "lib/b.ex",
        before_content: "old",
        after_content: "new",
        tool_call_id: "2",
        tool_name: :edit_file
      })

    windows = %Windows{
      map: %{1 => %{content: Content.agent_chat("chat-1")}},
      active: 1
    }

    ctx = %Context{
      intent: %{frame: %{}},
      windows: windows,
      layout: nil,
      font_registry: nil,
      title: "",
      workspace: %{
        agent_ui: %{edit_timeline: timeline},
        review_source: {:review, self(), "lib/b.ex", 1, 0, 2}
      }
    }

    model = StructuredListBuilder.build_edit_timeline(ctx)
    assert model.surface_id == :edit_timeline
    assert model.placement == :strip
    assert model.current_id == 2
    assert Enum.all?(model.rows, &(&1.tone == :muted))
  end
end
