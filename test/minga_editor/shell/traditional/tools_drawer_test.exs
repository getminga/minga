defmodule MingaEditor.Shell.Traditional.ToolsDrawerTest do
  use Minga.Test.EditorCase, async: true

  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Frontend.Adapter.GUI.FocusOwnerEncoder
  alias Minga.Protocol.Opcodes
  alias Minga.Tool.Recipe
  alias MingaEditor.FocusOwner
  alias MingaEditor.Frontend.Protocol
  alias MingaEditor.Input.Router
  alias MingaEditor.Input.SnapshotDrawer.KeyBinding
  alias MingaEditor.RenderModel.UI.InstallOutputDrawerBuilder
  alias MingaEditor.RenderModel.UI.StructuredListBuilder
  alias MingaEditor.Shell.Traditional.Drawers
  alias MingaEditor.Shell.Traditional.InstallOutputDrawer
  alias MingaEditor.Shell.Traditional.InstallOutputDrawerWorkflow
  alias MingaEditor.Shell.Traditional.SnapshotDrawer
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.Shell.Traditional.ToolsDrawer
  alias MingaEditor.Shell.Traditional.ToolsDrawerWorkflow

  defp sample_statuses do
    now = System.monotonic_time(:second)

    [
      %{
        recipe: %Recipe{
          name: :expert,
          label: "expert",
          description: "Official Elixir LSP",
          provides: ["expert"],
          method: :github_release,
          package: "elixir-lang/expert",
          category: :lsp_server,
          languages: [:elixir]
        },
        status: :installing,
        installed_version: nil,
        error_reason: nil,
        install_stage: :compiling,
        install_message: "Compiling...",
        install_started_at: now - 11
      },
      %{
        recipe: %Recipe{
          name: :rust_analyzer,
          label: "rust-analyzer",
          description: "Rust Language Server",
          provides: ["rust-analyzer"],
          method: :github_release,
          package: "rust-lang/rust-analyzer",
          category: :lsp_server,
          languages: [:rust]
        },
        status: :update_available,
        installed_version: "2026-12-14",
        latest_version: "2026-12-21",
        error_reason: nil
      },
      %{
        recipe: %Recipe{
          name: :swiftlint,
          label: "swiftlint",
          description: "Swift linter",
          provides: ["swiftlint"],
          method: :github_release,
          package: "realm/SwiftLint",
          category: :linter,
          languages: [:swift]
        },
        status: :failed,
        installed_version: nil,
        error_reason: "checksum mismatch while extracting archive"
      },
      %{
        recipe: %Recipe{
          name: :elixir_ls,
          label: "elixir-ls",
          description: "Elixir Language Server",
          provides: ["elixir-ls"],
          method: :github_release,
          package: "elixir-lsp/elixir-ls",
          category: :lsp_server,
          languages: [:elixir]
        },
        status: :installed,
        installed_version: "0.24.1",
        error_reason: nil
      },
      %{
        recipe: %Recipe{
          name: :stylua,
          label: "stylua",
          description: "Opinionated Lua code formatter",
          provides: ["stylua"],
          method: :cargo,
          package: "stylua",
          category: :formatter,
          languages: [:lua]
        },
        status: :not_installed,
        installed_version: nil,
        error_reason: nil
      }
    ]
  end

  test "groups tools into Installing, Update Available, Failed, Installed, and Available with ascending IDs" do
    drawer = ToolsDrawer.new(1, sample_statuses(), :all)
    list = StructuredListBuilder.build_tools(drawer, true)

    assert list.surface_id == :snapshot_drawer
    assert Bitwise.band(list.flags, 0x20) == 0
    assert list.title == "Tools"
    assert list.subtitle == "◌ 1 installing · ↑ 1 update · ◆ 1 failed"
    assert list.status == :error
    assert list.status_label == "1 failed"

    assert Enum.map(list.controls, & &1.action_id) == [
             "filter_all",
             "filter_installing",
             "filter_updates",
             "filter_installed",
             "set_query",
             "check_updates",
             "close"
           ]

    assert Enum.map(list.controls, & &1.label) == [
             "All (5)",
             "Installing (1)",
             "Updates (1)",
             "Installed (2)",
             "Filter tools...",
             "Check updates",
             "close"
           ]

    # Strictly ascending IDs with odd section headers and even tool entries.
    ids = Enum.map(list.rows, & &1.id)
    assert ids == Enum.sort(ids)
    assert ids == Enum.uniq(ids)

    headers =
      list.rows
      |> Enum.filter(&(Bitwise.band(&1.flags, 0x80) != 0))
      |> Enum.map(& &1.title)

    assert headers == ["Installing", "Update Available", "Failed", "Installed", "Available"]

    data_rows = Enum.reject(list.rows, &(Bitwise.band(&1.flags, 0x80) != 0))
    assert Enum.all?(data_rows, &(rem(&1.id, 2) == 0))

    assert Enum.map(data_rows, fn r ->
             {r.title, r.glyph, r.meta, Enum.map(r.actions, & &1.action_id)}
           end) == [
             {"expert", :working, "Compiling", ["show_output"]},
             {"rust-analyzer", :warning, "v2026-12-14 → v2026-12-21",
              ["update_tool", "uninstall_tool"]},
             {"swiftlint", :failed, "Failed", ["retry_tool", "show_output"]},
             {"elixir-ls", :done, "v0.24.1", ["uninstall_tool"]},
             {"stylua", :hint, "available", ["install_tool"]}
           ]
  end

  test "filters by pill and text query while preserving selection across live refresh" do
    drawer = ToolsDrawer.new(1, sample_statuses(), :all)
    assert drawer.selected == :expert

    moved = drawer |> ToolsDrawer.move(:next) |> ToolsDrawer.move(:next)
    assert moved.selected == :swiftlint

    # Refresh keeps selection pinned to :swiftlint even if order changes.
    refreshed = ToolsDrawer.refresh(moved, 2, Enum.reverse(sample_statuses()))
    assert refreshed.selected == :swiftlint
    assert refreshed.offer == 2

    updates = ToolsDrawer.set_filter(refreshed, 3, :updates)
    assert Enum.map(updates.rows, & &1.name) == [:rust_analyzer]

    installed = ToolsDrawer.set_filter(refreshed, 4, :installed)
    assert Enum.map(installed.rows, & &1.name) == [:rust_analyzer, :elixir_ls]

    queried =
      refreshed
      |> ToolsDrawer.set_filter(5, :all)
      |> ToolsDrawer.set_query(6, "lua")

    assert Enum.map(queried.rows, & &1.name) == [:stylua]
    assert ToolsDrawer.counts(queried) == {5, 1, 1, 2}
  end

  test "SPC c l I opens Tools drawer, handles keys, and decodes surface_action / surface_action_payload on surface 8" do
    ctx = start_editor("hello")
    send_keys_sync(ctx, "<SPC>clI")

    state = editor_state(ctx)
    assert ToolsDrawerWorkflow.focused?(state)

    assert Drawers.showing?(
             ShellState.drawers(state.shell_runtime.state),
             {:snapshot, ToolsDrawerWorkflow}
           )

    assert FocusOwner.derive(state).surface == :snapshot_drawer

    drawer = ToolsDrawerWorkflow.shown(state)
    offer = drawer.offer

    # Wire decode check for filter and query payload on surface_id 8.
    gui_action = Opcodes.gui_action()
    surface_action = Opcodes.gui_action_surface_action()
    surface_payload = Opcodes.gui_action_surface_action_payload()

    filter_wire =
      <<gui_action, surface_action, 8::8, offer::64, 14::8, "filter_updates", 0::64>>

    assert {:ok, {:gui_action, {:surface_action, 8, ^offer, "filter_updates", 0}}} =
             Protocol.decode_event(filter_wire)

    filter_offer = SnapshotDrawer.shown(state).filter_offer

    query_wire =
      <<gui_action, surface_payload, 8::8, filter_offer::64, 9::8, "set_query", 0::64, 0::64,
        4::16, "rust">>

    assert {:ok,
            {:gui_action, {:surface_action_payload, 8, ^filter_offer, "set_query", 0, 0, "rust"}}} =
             Protocol.decode_event(query_wire)

    # Stale offer clicks are ignored.
    stale = SnapshotDrawer.click(state, offer + 999, "close", 0)
    assert ToolsDrawerWorkflow.focused?(stale)

    # Active query payload updates drawer rows.
    filtered = SnapshotDrawer.payload(state, filter_offer, "set_query", 0, 0, "elixir")
    assert ToolsDrawerWorkflow.shown(filtered).query == "elixir"

    # Closing returns focus to the editor.
    closed = SnapshotDrawer.click(state, offer, "close", 0)
    refute ToolsDrawerWorkflow.focused?(closed)
  end

  test "an ordered Return immediately after slash finishes the filter instead of visiting the painted row" do
    ctx = start_editor("source")

    listed =
      ctx
      |> editor_state()
      |> ToolsDrawerWorkflow.open(:all, statuses: sample_statuses(), check_updates?: false)

    first = SnapshotDrawer.shown(listed)
    painted = displayed_keys(listed)

    assert {:action, offer, "visit", row} = KeyBinding.intent(painted, 13, 0)
    assert offer == first.model.offer
    assert row == first.model.selected_id

    editing = Router.dispatch(listed, ?/, 0, painted)

    assert %{data: %{query_active?: true}, model: %{offer: ^offer}} =
             SnapshotDrawer.shown(editing)

    assert SnapshotDrawer.shown(editing).filter_offer == first.filter_offer

    finished = Router.dispatch(editing, 13, 0, painted)

    assert %{descriptor: ToolsDrawerWorkflow, data: %{query_active?: false}} =
             SnapshotDrawer.shown(finished)

    assert FocusOwner.derive(finished).surface == :snapshot_drawer
  end

  test "Escape closes a populated Tools drawer after native Return finishes its filter" do
    ctx = start_editor("source")

    Minga.Test.Call.replace_state(ctx.editor, fn state ->
      state
      |> ToolsDrawerWorkflow.open(:all, statuses: sample_statuses(), check_updates?: false)
      |> ToolsDrawerWorkflow.focus_query()
    end)

    offer = SnapshotDrawer.shown(editor_state(ctx)).filter_offer
    send_gui_action_sync(ctx, {:surface_action_payload, 8, offer, "set_query", 0, 0, "stylua"})

    send(
      ctx.editor,
      {:minga_input, {:key_press, 13, 0, 1, nil, displayed_keys(editor_state(ctx))}}
    )

    filtered = editor_state(ctx)

    assert %{query: "stylua", query_active?: false, rows: [%{name: :stylua}]} =
             ToolsDrawerWorkflow.shown(filtered)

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

  test "a native Space chord survives a row refresh after the Tools filter returns focus" do
    ctx = start_editor("hello")
    statuses = sample_statuses()

    Minga.Test.Call.replace_state(ctx.editor, fn state ->
      ToolsDrawerWorkflow.open(state, :all, statuses: statuses, check_updates?: false)
    end)

    offer = SnapshotDrawer.shown(editor_state(ctx)).filter_offer
    {:ok, {:gui_action, edit}} = Protocol.decode_event(query_packet(offer, "elixir"))
    send_gui_action_sync(ctx, edit)
    send_gui_action_sync(ctx, {:surface_action, 8, offer, "finish_filter", 0})
    send_keys_sync(ctx, "j")

    assert %{query: "elixir", query_active?: false, selected: :elixir_ls} =
             ToolsDrawerWorkflow.shown(editor_state(ctx))

    before = editor_state(ctx)
    binding = SnapshotDrawer.shown(before)
    send_gui_action_sync(ctx, {:space_leader_gesture, :begin})

    updates =
      Enum.map(statuses, fn
        %{recipe: %{name: :elixir_ls}} = row ->
          %{row | status: :update_available} |> Map.put(:latest_version, "0.25.0")

        row ->
          row
      end)

    Minga.Test.Call.replace_state(ctx.editor, &ToolsDrawerWorkflow.tools_changed(&1, updates))
    refreshed = editor_state(ctx)
    assert SnapshotDrawer.shown(refreshed).model.offer > binding.model.offer
    assert SnapshotDrawer.shown(refreshed).filter_offer == binding.filter_offer
    assert FocusOwner.derive(refreshed) == FocusOwner.derive(before)

    send_gui_action_sync(ctx, {:space_leader_gesture, {:chord, ?,, 0}})
    assert %{surface: :picker} = FocusOwner.derive(editor_state(ctx))

    send_keys_sync(ctx, "<Esc>")
    restored = editor_state(ctx)
    assert %{surface: :snapshot_drawer} = FocusOwner.derive(restored)

    assert %{query: "elixir", query_active?: false, selected: :elixir_ls} =
             ToolsDrawerWorkflow.shown(restored)
  end

  test "closing Install Output restores the Tools query and selection but not the retired native edit" do
    ctx = start_editor("hello")

    Minga.Test.Call.replace_state(ctx.editor, fn state ->
      ToolsDrawerWorkflow.open(state, :all, statuses: sample_statuses(), check_updates?: false)
    end)

    initial_offer = SnapshotDrawer.shown(editor_state(ctx)).filter_offer
    packet = query_packet(initial_offer, "elixir")
    assert {:ok, {:gui_action, edit}} = Protocol.decode_event(packet)
    send_gui_action_sync(ctx, edit)

    send_gui_action_sync(
      ctx,
      {:surface_action, 8, ToolsDrawerWorkflow.shown(editor_state(ctx)).offer, "select_next", 0}
    )

    assert %{query: "elixir", query_active?: true, selected: :elixir_ls, offer: edited_offer} =
             ToolsDrawerWorkflow.shown(editor_state(ctx))

    output_drawer =
      InstallOutputDrawer.new(:gopls, 99, {make_ref(), 1}, 1, "Downloading gopls...\n",
        source: :tool,
        stage: :downloading
      )

    Minga.Test.Call.replace_state(ctx.editor, fn st ->
      shell = ShellState.open_install_output_drawer(st.shell_runtime.state, output_drawer)

      %{
        st
        | shell_runtime:
            MingaEditor.Shell.Runtime.install_traditional_state(st.shell_runtime, shell)
      }
    end)

    displaced = editor_state(ctx)
    assert InstallOutputDrawerWorkflow.focused?(displaced)
    refute ToolsDrawerWorkflow.focused?(displaced)

    assert {<<0xAA, 10::16, 0, 20, window::32, 0::32>>, _cache} =
             FocusOwnerEncoder.encode(FocusOwner.derive(displaced), %Caches{})

    assert window == displaced.workspace.windows.active

    assert ShellState.drawers(displaced.shell_runtime.state).stack == [
             :install_output,
             {:snapshot, ToolsDrawerWorkflow}
           ]

    list = InstallOutputDrawerBuilder.build(output_drawer, nil, true)
    assert list.surface_id == :install_output
    assert Bitwise.band(list.flags, 0x20) != 0
    assert list.status == :working
    assert list.status_label == "Downloading"

    send_gui_action_sync(ctx, {:surface_action, 3, output_drawer.offer + 1, "close", 0})
    after_close = editor_state(ctx)
    refute InstallOutputDrawerWorkflow.focused?(after_close)
    assert ToolsDrawerWorkflow.focused?(after_close)

    assert ShellState.drawers(after_close.shell_runtime.state).stack == [
             {:snapshot, ToolsDrawerWorkflow}
           ]

    assert %{offer: restored_offer, query: "elixir", selected: :elixir_ls, query_active?: false} =
             ToolsDrawerWorkflow.shown(after_close)

    assert restored_offer > edited_offer

    for offer <- [initial_offer, edited_offer] do
      assert {:ok, {:gui_action, stale_edit}} = Protocol.decode_event(query_packet(offer, "lua"))
      send_gui_action_sync(ctx, stale_edit)
      send_gui_action_sync(ctx, {:surface_action, 8, offer, "clear_filter", 0})
      send_gui_action_sync(ctx, {:surface_action, 8, offer, "close", 0})
    end

    assert %{offer: ^restored_offer, query: "elixir", selected: :elixir_ls, query_active?: false} =
             ToolsDrawerWorkflow.shown(editor_state(ctx))
  end

  defp query_packet(offer, query) do
    <<Opcodes.gui_action(), Opcodes.gui_action_surface_action_payload(), 8, offer::64, 9,
      "set_query", 0::64, 0::64, byte_size(query)::16, query::binary>>
  end

  test "deduplicates tool output progress and completion by {run, seq} and ignores mismatched runs" do
    alias MingaEditor.Handlers.ToolHandler

    ctx = start_editor("hello")
    send_keys_sync(ctx, "<SPC>clI")

    run = {make_ref(), 1}
    other_run = {make_ref(), 1}

    # Snapshot already contains seq 1 ("Installing gopls...") and seq 2 ("Downloading...").
    output_drawer =
      InstallOutputDrawer.new(:gopls, 101, run, 2, "Installing gopls...\nDownloading...\n",
        source: :tool,
        stage: :downloading
      )

    state =
      editor_state(ctx)
      |> then(fn st ->
        shell = ShellState.open_install_output_drawer(st.shell_runtime.state, output_drawer)

        %{
          st
          | shell_runtime:
              MingaEditor.Shell.Runtime.install_traditional_state(st.shell_runtime, shell)
        }
      end)

    # Delivering seq 2 again does not duplicate the buffered line.
    after_dup =
      ToolHandler.dispatch(
        state,
        {:minga_event, :tool_install_progress,
         %{name: :gopls, run: run, seq: 2, stage: :downloading, message: "Downloading..."}}
      )

    assert Enum.map(
             InstallOutputDrawer.lines(after_dup.shell_runtime.state.install_output_drawer),
             &elem(&1, 1)
           ) ==
             ["Installing gopls...", "Downloading..."]

    # A mismatched run is ignored even with a higher seq.
    after_stale =
      ToolHandler.dispatch(
        after_dup,
        {:minga_event, :tool_install_progress,
         %{name: :gopls, run: other_run, seq: 99, stage: :verifying, message: "Wrong run line"}}
      )

    assert Enum.map(
             InstallOutputDrawer.lines(after_stale.shell_runtime.state.install_output_drawer),
             &elem(&1, 1)
           ) ==
             ["Installing gopls...", "Downloading..."]

    assert after_stale.shell_runtime.state.install_output_drawer.stage == :downloading

    # A newer seq for the matching run appends once.
    after_new =
      ToolHandler.dispatch(
        after_stale,
        {:minga_event, :tool_install_progress,
         %{name: :gopls, run: run, seq: 3, stage: :extracting, message: "Extracting..."}}
      )

    assert Enum.map(
             InstallOutputDrawer.lines(after_new.shell_runtime.state.install_output_drawer),
             &elem(&1, 1)
           ) ==
             ["Installing gopls...", "Downloading...", "Extracting..."]

    assert after_new.shell_runtime.state.install_output_drawer.seq == 3

    # Completion with a newer seq appends once; re-delivering the same seq does not duplicate it.
    after_done =
      ToolHandler.dispatch(
        after_new,
        {:minga_event, :tool_install_complete,
         %{name: :gopls, run: run, seq: 4, version: "0.17.0"}}
      )

    assert Enum.map(
             InstallOutputDrawer.lines(after_done.shell_runtime.state.install_output_drawer),
             &elem(&1, 1)
           ) ==
             ["Installing gopls...", "Downloading...", "Extracting...", "Installed gopls v0.17.0"]

    after_dup_done =
      ToolHandler.dispatch(
        after_done,
        {:minga_event, :tool_install_complete,
         %{name: :gopls, run: run, seq: 4, version: "0.17.0"}}
      )

    assert Enum.map(
             InstallOutputDrawer.lines(after_dup_done.shell_runtime.state.install_output_drawer),
             &elem(&1, 1)
           ) ==
             ["Installing gopls...", "Downloading...", "Extracting...", "Installed gopls v0.17.0"]
  end

  test "pressing x does not uninstall rows that do not offer Uninstall" do
    ctx = start_editor("hello")
    drawer = ToolsDrawer.new(1, sample_statuses(), :all)

    state =
      editor_state(ctx)
      |> then(fn st ->
        shell =
          ShellState.open_snapshot_drawer(st.shell_runtime.state, ToolsDrawerWorkflow, drawer)

        %{
          st
          | shell_runtime:
              MingaEditor.Shell.Runtime.install_traditional_state(st.shell_runtime, shell)
        }
      end)

    # First row is :expert (:installing), which offers only Output.
    assert ToolsDrawer.selected_entry(drawer).name == :expert
    assert ToolsDrawer.selected_entry(drawer).actions == [{"Output", "show_output"}]

    Minga.Test.Call.replace_state(ctx.editor, fn _ -> state end)
    send_keys_sync(ctx, "x")
    after_x = editor_state(ctx)

    # No uninstall error/success notice was published; drawer stayed open on :expert.
    assert ToolsDrawerWorkflow.focused?(after_x)
    assert ToolsDrawerWorkflow.shown(after_x).selected == :expert
    assert after_x.shell_runtime.state.notice.message == state.shell_runtime.state.notice.message

    # Calling uninstall_tool directly on :installing, :failed, or :available rows is a no-op.
    for target <- [:expert, :swiftlint, :stylua] do
      row = Enum.find(drawer.rows, &(&1.name == target))
      assert ToolsDrawerWorkflow.uninstall_tool(state, row.id) == state
    end
  end

  test "the first native edit and empty Return use F even when A and B are stale" do
    ctx = start_editor("hello")
    statuses = sample_statuses()
    fewer_statuses = Enum.drop(statuses, -1)

    Minga.Test.Call.replace_state(ctx.editor, fn state ->
      ToolsDrawerWorkflow.open(state, :all, statuses: statuses, check_updates?: false)
    end)

    send_keys_sync(ctx, "/")
    first = SnapshotDrawer.shown(editor_state(ctx))

    Minga.Test.Call.replace_state(
      ctx.editor,
      &ToolsDrawerWorkflow.tools_changed(&1, fewer_statuses)
    )

    painted = SnapshotDrawer.shown(editor_state(ctx))
    assert painted.model.offer > first.model.offer
    assert painted.filter_offer == first.filter_offer
    Minga.Test.Call.replace_state(ctx.editor, &ToolsDrawerWorkflow.tools_changed(&1, statuses))

    state = editor_state(ctx)
    assert SnapshotDrawer.shown(state).model.offer > painted.model.offer
    assert SnapshotDrawer.click(state, painted.model.offer, "select_next", 0) == state
    assert SnapshotDrawer.click(state, painted.filter_offer, "select_next", 0) == state
    assert SnapshotDrawer.payload(state, painted.model.offer, "set_query", 0, 0, "lua") == state

    empty_finish = SnapshotDrawer.click(state, painted.filter_offer, "finish_filter", 0)
    assert %{query_active?: false, query: ""} = ToolsDrawerWorkflow.shown(empty_finish)
    refute SnapshotDrawer.shown(empty_finish).filter_offer == painted.filter_offer

    for query <- ["elix", "elixir"] do
      assert {:ok, {:gui_action, edit}} =
               Protocol.decode_event(query_packet(painted.filter_offer, query))

      send_gui_action_sync(ctx, edit)
      assert %{query: ^query, offer: current} = ToolsDrawerWorkflow.shown(editor_state(ctx))
      assert current > painted.model.offer
      assert SnapshotDrawer.shown(editor_state(ctx)).filter_offer == painted.filter_offer
    end

    send_gui_action_sync(ctx, {:surface_action, 8, painted.filter_offer, "finish_filter", 0})
    assert %{query_active?: false, query: "elixir"} = ToolsDrawerWorkflow.shown(editor_state(ctx))

    assert {:ok, {:gui_action, delayed}} =
             Protocol.decode_event(query_packet(painted.filter_offer, "lua"))

    send_gui_action_sync(ctx, delayed)
    assert %{query_active?: false, query: "elixir"} = ToolsDrawerWorkflow.shown(editor_state(ctx))
  end

  test "the no-matches Clear query filter action restores rows and retires its filter offer" do
    ctx = start_editor("hello")

    Minga.Test.Call.replace_state(ctx.editor, fn state ->
      ToolsDrawerWorkflow.open(state, :all, statuses: sample_statuses(), check_updates?: false)
    end)

    before = SnapshotDrawer.shown(editor_state(ctx))
    offer = before.filter_offer
    assert {:ok, {:gui_action, edit}} = Protocol.decode_event(query_packet(offer, "no-such-tool"))
    send_gui_action_sync(ctx, edit)
    empty = SnapshotDrawer.shown(editor_state(ctx))
    assert %{rows: [], empty: %{actions: [%{id: "clear_filter"}]}} = empty.model

    send_gui_action_sync(ctx, {:surface_action, 8, empty.model.offer, "clear_filter", 0})
    assert SnapshotDrawer.shown(editor_state(ctx)).model.offer == empty.model.offer

    packet =
      <<Opcodes.gui_action(), Opcodes.gui_action_surface_action(), 8, offer::64, 12,
        "clear_filter", 0::64>>

    assert {:ok, {:gui_action, clear}} = Protocol.decode_event(packet)
    send_gui_action_sync(ctx, clear)
    restored = SnapshotDrawer.shown(editor_state(ctx))
    assert restored.data.query == ""
    assert Enum.map(restored.model.rows, & &1.title) == Enum.map(before.model.rows, & &1.title)
    refute restored.filter_offer == offer
    send_gui_action_sync(ctx, edit)
    assert SnapshotDrawer.shown(editor_state(ctx)).data.query == ""
  end

  test "finish_filter and clear_filter succeed across rapid query updates while row actions require the exact offer" do
    ctx = start_editor("hello")

    state =
      editor_state(ctx)
      |> ToolsDrawerWorkflow.open(:all, statuses: sample_statuses(), check_updates?: false)

    offer = ToolsDrawerWorkflow.shown(state).offer

    filter_offer = SnapshotDrawer.shown(state).filter_offer
    after_edit = SnapshotDrawer.payload(state, filter_offer, "set_query", 0, 0, "elix")
    edited_drawer = ToolsDrawerWorkflow.shown(after_edit)
    assert edited_drawer.offer != offer
    assert SnapshotDrawer.shown(after_edit).filter_offer == filter_offer
    assert edited_drawer.query == "elix"
    assert edited_drawer.query_active?

    # Second rapid edit from the same offer also succeeds before the new frame arrives.
    after_edit_2 = SnapshotDrawer.payload(after_edit, filter_offer, "set_query", 0, 0, "elixir")
    edited_drawer_2 = ToolsDrawerWorkflow.shown(after_edit_2)
    assert edited_drawer_2.offer != edited_drawer.offer
    assert SnapshotDrawer.shown(after_edit_2).filter_offer == filter_offer
    assert edited_drawer_2.query == "elixir"

    # Row action using the old offer is rejected (still strictly tied to the exact offer).
    elixir_row = Enum.find(edited_drawer_2.rows, &(&1.name == :elixir_ls))

    assert SnapshotDrawer.click(after_edit_2, offer, "uninstall_tool", elixir_row.id) ==
             after_edit_2

    # Toolbar non-filter action using the old offer is also rejected.
    assert SnapshotDrawer.click(after_edit_2, offer, "close", 0) == after_edit_2

    after_finish = SnapshotDrawer.click(after_edit_2, filter_offer, "finish_filter", 0)
    finished_drawer = ToolsDrawerWorkflow.shown(after_finish)
    assert finished_drawer.query == "elixir"
    refute finished_drawer.query_active?
    edit_offer = SnapshotDrawer.shown(after_finish).filter_offer
    refute edit_offer == filter_offer
    assert SnapshotDrawer.click(after_finish, filter_offer, "clear_filter", 0) == after_finish
    after_edit_3 = SnapshotDrawer.payload(after_finish, edit_offer, "set_query", 0, 0, "lua")
    assert ToolsDrawerWorkflow.shown(after_edit_3).query == "lua"
    assert ToolsDrawerWorkflow.shown(after_edit_3).query_active?

    after_clear = SnapshotDrawer.click(after_edit_3, edit_offer, "clear_filter", 0)
    cleared_drawer = ToolsDrawerWorkflow.shown(after_clear)
    assert cleared_drawer.query == ""
    refute cleared_drawer.query_active?
    same_query_offer = SnapshotDrawer.shown(after_clear).filter_offer
    refute same_query_offer == edit_offer
    after_noop = SnapshotDrawer.payload(after_clear, same_query_offer, "set_query", 0, 0, "")
    assert SnapshotDrawer.shown(after_noop).filter_offer == same_query_offer
    assert ToolsDrawerWorkflow.shown(after_noop).query_active?

    after_noop_clear = SnapshotDrawer.click(after_noop, same_query_offer, "clear_filter", 0)
    refute ToolsDrawerWorkflow.shown(after_noop_clear).query_active?
    refute SnapshotDrawer.shown(after_noop_clear).filter_offer == same_query_offer
  end
end
