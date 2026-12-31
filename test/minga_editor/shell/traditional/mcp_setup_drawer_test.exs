defmodule MingaEditor.Shell.Traditional.McpSetupDrawerTest do
  use Minga.Test.EditorCase, async: true

  alias Minga.Protocol.Opcodes
  alias Minga.RenderModel.UI.StructuredList
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.Effects.McpSetup, as: McpSetupEffect
  alias MingaEditor.Frontend.Protocol
  alias MingaEditor.Input.SnapshotDrawer.KeyBinding
  alias MingaEditor.RenderModel.UI.StructuredListBuilder
  alias MingaEditor.Shell.Traditional.Drawers
  alias MingaEditor.Shell.Traditional.McpSetupDrawer
  alias MingaEditor.Shell.Traditional.McpSetupDrawerWorkflow
  alias MingaEditor.Shell.Traditional.SnapshotDrawer
  alias MingaEditor.Shell.Traditional.State, as: ShellState

  defp sample_report(enabled? \\ false) do
    %{
      "ok" => true,
      "applied" => false,
      "config" => %{"enabled" => enabled?},
      "harnesses" => [
        %{
          "id" => "claude",
          "name" => "Claude Code",
          "kind" => "cli",
          "detected" => true,
          "cli_available" => true,
          "selected_scope" => "user",
          "target" => "~/.claude.json",
          "command" => "claude mcp add --scope user minga -- minga mcp",
          "registered" => false
        },
        %{
          "id" => "codex",
          "name" => "Codex",
          "kind" => "cli",
          "detected" => true,
          "cli_available" => false,
          "selected_scope" => "user",
          "target" => "~/.codex/config.toml",
          "registered" => false
        },
        %{
          "id" => "omp",
          "name" => "omp",
          "kind" => "json",
          "detected" => true,
          "cli_available" => true,
          "selected_scope" => "user",
          "target" => "~/.omp/agent/mcp.json",
          "registered" => true
        },
        %{
          "id" => "cursor",
          "name" => "Cursor",
          "kind" => "json",
          "detected" => false,
          "cli_available" => false,
          "selected_scope" => "user",
          "target" => "~/.cursor/mcp.json",
          "registered" => false
        },
        %{
          "id" => "mcp_json",
          "name" => ".mcp.json",
          "kind" => "json",
          "detected" => false,
          "cli_available" => false,
          "selected_scope" => "project",
          "target" => ".mcp.json",
          "registered" => false
        }
      ]
    }
  end

  defp open_with_report(ctx, report \\ sample_report()) do
    Minga.Test.Call.replace_state(ctx.editor, fn state ->
      state
      |> McpSetupDrawerWorkflow.open(inspect?: false)
      |> McpSetupDrawerWorkflow.apply_inspect_report(report)
    end)

    editor_state(ctx)
  end

  test "groups harnesses into Detected and Other with ascending wire IDs and semantic state marks" do
    drawer =
      McpSetupDrawer.new(1, loading?: false)
      |> McpSetupDrawer.apply_inspect_report(2, sample_report())

    assert McpSetupDrawer.counts(drawer) == {5, 3, 1}
    assert McpSetupDrawer.connectable_ids(drawer) == ["claude"]

    list = StructuredListBuilder.build_mcp_setup(drawer, true)
    assert list.surface_id == :snapshot_drawer
    assert Bitwise.band(list.flags, 0x20) == 0
    assert list.title == "MCP Setup"
    assert list.subtitle =~ "1 connected"
    assert list.subtitle =~ "1 ready to connect"
    assert list.subtitle =~ "1 failed"
    assert list.subtitle =~ ":mcp_server is :off"

    assert Enum.map(list.controls, & &1.action_id) == [
             "filter_all",
             "filter_detected",
             "filter_connected",
             "set_query",
             "connect_all",
             "refresh_mcp",
             "close"
           ]

    assert Enum.map(list.controls, & &1.label) == [
             "All (5)",
             "Detected (3)",
             "Connected (1)",
             "Filter harnesses...",
             "Connect all",
             "Refresh",
             "close"
           ]

    connect_all_ctrl = Enum.find(list.controls, &(&1.action_id == "connect_all"))
    assert Bitwise.band(connect_all_ctrl.flags, StructuredList.control_disabled()) == 0

    ids = Enum.map(list.rows, & &1.id)
    assert ids == Enum.sort(ids)
    assert Enum.uniq(ids) == ids

    headers =
      list.rows
      |> Enum.filter(&(Bitwise.band(&1.flags, StructuredList.row_section_header()) != 0))
      |> Enum.map(& &1.title)

    assert headers == ["Detected", "Other"]

    claude = Enum.find(list.rows, &(&1.title == "Claude Code"))
    assert claude.glyph == :waiting
    assert claude.meta == "user"
    assert claude.subtitle =~ "~/.claude.json"
    assert Enum.map(claude.actions, & &1.label) == ["Connect"]

    codex = Enum.find(list.rows, &(&1.title == "Codex"))
    assert codex.glyph == :failed
    assert codex.subtitle =~ "CLI missing"
    assert Bitwise.band(codex.flags, 0x08) != 0

    omp = Enum.find(list.rows, &(&1.title == "omp"))
    assert omp.glyph == :done
    assert Enum.map(omp.actions, & &1.label) == ["Reconnect"]

    mcp_json = Enum.find(list.rows, &(&1.title == ".mcp.json"))
    assert mcp_json.meta == "project"
    assert mcp_json.glyph == :waiting
  end

  test "disables Connect all toolbar button when no detected unregistered harness is connectable" do
    report = %{
      "config" => %{"enabled" => true},
      "harnesses" => [
        %{
          "id" => "omp",
          "name" => "omp",
          "kind" => "json",
          "detected" => true,
          "cli_available" => true,
          "selected_scope" => "user",
          "target" => "~/.omp/agent/mcp.json",
          "registered" => true
        },
        %{
          "id" => "codex",
          "name" => "Codex",
          "kind" => "cli",
          "detected" => true,
          "cli_available" => false,
          "selected_scope" => "user",
          "target" => "~/.codex/config.toml",
          "registered" => false
        }
      ]
    }

    drawer =
      McpSetupDrawer.new(1, loading?: false)
      |> McpSetupDrawer.apply_inspect_report(2, report)

    assert McpSetupDrawer.connectable_ids(drawer) == []
    list = StructuredListBuilder.build_mcp_setup(drawer, true)
    connect_all_ctrl = Enum.find(list.controls, &(&1.action_id == "connect_all"))
    assert Bitwise.band(connect_all_ctrl.flags, StructuredList.control_disabled()) != 0
  end

  test "preserves selection by harness id across refresh, filtering, and query updates" do
    drawer =
      McpSetupDrawer.new(1, loading?: false)
      |> McpSetupDrawer.apply_inspect_report(2, sample_report())
      |> McpSetupDrawer.move(:next)
      |> McpSetupDrawer.move(:next)

    assert drawer.selected == "omp"

    refreshed =
      McpSetupDrawer.apply_inspect_report(drawer, 3, %{
        "config" => %{"enabled" => true},
        "harnesses" => Enum.reverse(sample_report()["harnesses"])
      })

    assert refreshed.selected == "omp"

    connected = McpSetupDrawer.set_filter(refreshed, 4, :connected)
    assert Enum.map(connected.rows, & &1.name) == ["omp"]
    assert connected.selected == "omp"

    detected = McpSetupDrawer.set_filter(refreshed, 5, :detected)
    assert Enum.map(detected.rows, & &1.name) == ["omp", "codex", "claude"]

    queried =
      refreshed
      |> McpSetupDrawer.set_filter(6, :all)
      |> McpSetupDrawer.set_query(7, "project")

    assert Enum.map(queried.rows, & &1.name) == ["mcp_json"]
    assert queried.selected == "mcp_json"
  end

  test "wire decoder accepts set_query payload and surface actions on surface 8" do
    ctx = start_editor("hello")
    state = open_with_report(ctx)

    assert Drawers.showing?(
             ShellState.drawers(state.shell_runtime.state),
             {:snapshot, McpSetupDrawerWorkflow}
           )

    drawer = McpSetupDrawerWorkflow.shown(state)
    offer = drawer.offer

    filter_offer = SnapshotDrawer.shown(state).filter_offer
    after_edit = SnapshotDrawer.payload(state, filter_offer, "set_query", 0, 0, "cla")

    edited_drawer = McpSetupDrawerWorkflow.shown(after_edit)
    assert edited_drawer.query == "cla"
    assert edited_drawer.query_active?
    assert SnapshotDrawer.shown(after_edit).filter_offer == filter_offer
    assert edited_drawer.offer > offer

    after_edit_2 =
      SnapshotDrawer.payload(
        after_edit,
        filter_offer,
        "set_query",
        0,
        0,
        "claude"
      )

    edited_drawer_2 = McpSetupDrawerWorkflow.shown(after_edit_2)
    assert edited_drawer_2.query == "claude"
    assert SnapshotDrawer.shown(after_edit_2).filter_offer == filter_offer

    claude_row = Enum.find(edited_drawer_2.rows, &(&1.name == "claude"))

    # Stale offer cannot trigger row connect or non-filter toolbar actions.
    assert SnapshotDrawer.click(
             after_edit_2,
             offer,
             "connect_harness",
             claude_row.id
           ) ==
             after_edit_2

    assert SnapshotDrawer.click(after_edit_2, offer, "close", 0) ==
             after_edit_2

    assert SnapshotDrawer.click(
             after_edit_2,
             offer,
             "connect_all",
             0
           ) == after_edit_2

    after_finish = SnapshotDrawer.click(after_edit_2, filter_offer, "finish_filter", 0)

    finished = McpSetupDrawerWorkflow.shown(after_finish)
    refute finished.query_active?
    fresh_offer = SnapshotDrawer.shown(after_finish).filter_offer
    refute fresh_offer == filter_offer
    assert finished.query == "claude"

    # Once finished, the stale offer cannot clear_filter.
    assert SnapshotDrawer.click(
             after_finish,
             filter_offer,
             "clear_filter",
             0
           ) == after_finish

    after_edit_3 =
      SnapshotDrawer.payload(
        after_finish,
        fresh_offer,
        "set_query",
        0,
        0,
        "omp"
      )

    after_clear =
      SnapshotDrawer.click(
        after_edit_3,
        fresh_offer,
        "clear_filter",
        0
      )

    cleared = McpSetupDrawerWorkflow.shown(after_clear)
    assert cleared.query == ""
    refute cleared.query_active?
    same_offer = SnapshotDrawer.shown(after_clear).filter_offer
    refute same_offer == fresh_offer

    after_noop =
      SnapshotDrawer.payload(
        after_clear,
        same_offer,
        "set_query",
        0,
        0,
        ""
      )

    assert SnapshotDrawer.shown(after_noop).filter_offer == same_offer
    assert McpSetupDrawerWorkflow.shown(after_noop).query_active?

    after_noop_clear =
      SnapshotDrawer.click(
        after_noop,
        same_offer,
        "clear_filter",
        0
      )

    refute McpSetupDrawerWorkflow.shown(after_noop_clear).query_active?
    refute SnapshotDrawer.shown(after_noop_clear).filter_offer == same_offer

    # Verify wire decoding of surface_action and surface_action_payload on surface 8.
    gui_action = Opcodes.gui_action()
    surface_action = Opcodes.gui_action_surface_action()
    action_id = "connect_harness"

    wire =
      <<gui_action, surface_action, 8::8, claude_row.id::64, byte_size(action_id)::8,
        action_id::binary, claude_row.id::64>>

    assert {:ok, {:gui_action, {:surface_action, 8, _, "connect_harness", row_id}}} =
             Protocol.decode_event(wire)

    assert row_id == claude_row.id
  end

  test "keyboard navigation, filter cycling, and close work while focused" do
    ctx = start_editor("hello")
    open_with_report(ctx)

    assert McpSetupDrawerWorkflow.focused?(editor_state(ctx))
    assert McpSetupDrawerWorkflow.shown(editor_state(ctx)).selected == "claude"

    send_keys_sync(ctx, "j")
    assert McpSetupDrawerWorkflow.shown(editor_state(ctx)).selected == "codex"

    send_keys_sync(ctx, "d")
    assert McpSetupDrawerWorkflow.shown(editor_state(ctx)).filter == :detected

    send_key_sync(ctx, 9)
    assert McpSetupDrawerWorkflow.shown(editor_state(ctx)).filter == :connected

    send_keys_sync(ctx, "a")
    assert McpSetupDrawerWorkflow.shown(editor_state(ctx)).filter == :all

    send_keys_sync(ctx, "q")
    refute McpSetupDrawerWorkflow.focused?(editor_state(ctx))
  end

  test "Escape closes a populated MCP Setup drawer after native Return finishes its filter" do
    ctx = start_editor("source")
    open_with_report(ctx)

    Minga.Test.Call.replace_state(ctx.editor, &McpSetupDrawerWorkflow.focus_query/1)

    offer = SnapshotDrawer.shown(editor_state(ctx)).filter_offer
    send_gui_action_sync(ctx, {:surface_action_payload, 8, offer, "set_query", 0, 0, "Claude"})

    send(
      ctx.editor,
      {:minga_input, {:key_press, 13, 0, 1, nil, displayed_keys(editor_state(ctx))}}
    )

    filtered = editor_state(ctx)

    assert %{
             query: "Claude",
             query_active?: false,
             rows: [%{name: "claude", title: "Claude Code"}]
           } =
             McpSetupDrawerWorkflow.shown(filtered)

    send(ctx.editor, {:minga_input, {:key_press, 27, 0, 2, nil, displayed_keys(filtered)}})
    assert SnapshotDrawer.shown(editor_state(ctx)) == nil
  end

  defp displayed_keys(state) do
    shown = SnapshotDrawer.present(SnapshotDrawer.shown(state), true)

    KeyBinding.project(
      [shown],
      SnapshotDrawer.key_policy(state),
      Minga.Editing.binding_state(state)
    )
  end

  test "apply_setup_report updates configured and failed rows in place without stealing focus" do
    ctx = start_editor("hello")
    state = open_with_report(ctx)

    state = McpSetupDrawerWorkflow.move(state, :next)
    assert state |> McpSetupDrawerWorkflow.shown() |> Map.fetch!(:selected) == "codex"

    apply_report = %{
      "ok" => true,
      "applied" => true,
      "config" => %{"enabled" => true},
      "harnesses" => [
        %{"id" => "claude", "name" => "Claude Code", "status" => "configured"},
        %{
          "id" => "codex",
          "name" => "Codex",
          "status" => "failed",
          "error" => "codex CLI not found on PATH"
        }
      ]
    }

    req = McpSetupEffect.apply_request(["claude", "codex"])
    outcome = %Outcome{request: req, value: {:completed, apply_report}}
    {updated, ^outcome} = McpSetupEffect.apply(state, outcome)

    assert McpSetupDrawerWorkflow.focused?(updated)
    drawer = McpSetupDrawerWorkflow.shown(updated)
    assert drawer.selected == "codex"
    assert drawer.mcp_server_enabled?

    claude = Enum.find(drawer.all_rows, &(&1.name == "claude"))
    assert claude.registered?
    assert claude.glyph == :done
    assert claude.actions == [{"Reconnect", "connect_harness"}]

    codex = Enum.find(drawer.all_rows, &(&1.name == "codex"))
    assert codex.glyph == :failed
    assert codex.error == "codex CLI not found on PATH"
    assert codex.subtitle =~ "codex CLI not found on PATH"
  end

  test "stale inspect failure keeps focus and clears loading state" do
    ctx = start_editor("hello")
    state = open_with_report(ctx)

    req = McpSetupEffect.inspect_request()
    outcome = %Outcome{request: req, value: {:failed, "minga-mcp binary not found"}}
    {updated, ^outcome} = McpSetupEffect.apply(state, outcome)

    assert McpSetupDrawerWorkflow.focused?(updated)
    drawer = McpSetupDrawerWorkflow.shown(updated)
    refute drawer.loading?
    assert drawer.error =~ "minga-mcp binary not found"
    assert [_, _, _, _, _] = drawer.all_rows
  end
end
