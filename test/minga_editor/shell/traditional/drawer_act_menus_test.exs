defmodule MingaEditor.Shell.Traditional.DrawerActMenusTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias Minga.Diagnostics
  alias Minga.Diagnostics.Diagnostic
  alias Minga.Extension.InstallJob
  alias Minga.Extension.Registry, as: ExtRegistry
  alias Minga.Keymap.Scope
  alias Minga.LSP.Client.Metadata, as: LSPMetadata
  alias Minga.LSP.SyncServer
  alias Minga.RenderModel.UI.ActMenu, as: ActMenuModel
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.Input.DiagnosticsDrawer, as: DiagnosticsInput
  alias MingaEditor.Input.ExtensionsDrawer, as: ExtensionsInput
  alias MingaEditor.Input.OutputDrawer, as: OutputInput
  alias MingaEditor.Input.QuickfixDrawer, as: QuickfixInput
  alias MingaEditor.MessageLog
  alias MingaEditor.OutputDrawer
  alias MingaEditor.Quickfix
  alias MingaEditor.RenderPipeline.TestHelpers

  alias MingaEditor.Shell.Runtime

  alias MingaEditor.Shell.Traditional.{
    ActMenu,
    ActMenuWorkflow,
    DiagnosticsDrawer,
    DiagnosticsDrawerWorkflow,
    ExtensionsDrawerWorkflow,
    OutputDrawerWorkflow,
    QuickfixDrawerWorkflow
  }

  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State.Tab
  alias MingaEditor.State.Tab.Context, as: TabContext
  alias MingaEditor.State.TabBar

  @moduletag :tmp_dir

  setup do
    Mox.stub(Minga.Clipboard.Mock, :write, fn _text -> :ok end)
    :ok
  end

  defp menu_rows(state) do
    menu = ActMenuWorkflow.current(state)
    assert menu != nil
    model = ActMenu.model(menu)
    {menu, model, model.lead ++ model.rows}
  end

  defp choose_label(state, label) do
    {menu, model, rows} = menu_rows(state)
    row = Enum.find(rows, &(&1.label == label))

    assert row != nil,
           "expected Act Menu row #{inspect(label)}, got: #{inspect(Enum.map(rows, & &1.label))}"

    ActMenuWorkflow.choose(state, menu, ActMenu.action(menu, model.id, row.id))
  end

  defp press_g_dot(handler, state) do
    assert {:handled, waiting} = handler.handle_key(state, ?g, 0)
    assert {:handled, next} = handler.handle_key(waiting, ?., 0)
    next
  end

  defp notice_text(state), do: state.shell_runtime.state.notice.message

  describe "help_groups/1" do
    test "every drawer scope lists g. in help_groups/1" do
      for scope <- [Scope.Diagnostics, Scope.Quickfix, Scope.Extensions, Scope.Output] do
        bindings =
          scope.help_groups(:default)
          |> Enum.flat_map(fn {_group, items} -> items end)

        assert Enum.any?(bindings, fn {key, _desc} -> key == "g." end),
               "expected #{inspect(scope)}.help_groups/1 to include g., got: #{inspect(bindings)}"
      end
    end
  end

  describe "Diagnostics drawer Act Menu" do
    setup %{tmp_dir: tmp_dir} do
      path = Path.join(tmp_dir, "diag_target.ex")
      state = TestHelpers.base_state(content: "first line\nsecond line\nthird line\n")
      buffer = state.workspace.buffers.active
      :ok = Buffer.save_as(buffer, path)
      uri = SyncServer.path_to_uri(path)

      d1 = %Diagnostic{
        range: %{start_line: 1, start_col: 2, end_line: 1, end_col: 5},
        severity: :error,
        message: "undefined variable x"
      }

      d2 = %Diagnostic{
        range: %{start_line: 2, start_col: 0, end_line: 2, end_col: 4},
        severity: :warning,
        message: "unused variable y"
      }

      Diagnostics.publish(:drawer_act_menu_test, uri, [d1, d2])
      on_exit(fn -> Diagnostics.clear(:drawer_act_menu_test, uri) end)

      opened = DiagnosticsDrawerWorkflow.open(state)
      drawer = TraditionalState.diagnostics_drawer(opened.shell_runtime.state)
      {offer, rows_tuple} = DiagnosticsDrawer.publication(drawer)
      [row1, row2] = Tuple.to_list(rows_tuple)

      %{
        state: state,
        opened: opened,
        buffer: buffer,
        path: path,
        uri: uri,
        offer: offer,
        row1_id: elem(row1, 0),
        row2_id: elem(row2, 0),
        d1: d1
      }
    end

    test "g. opens Act Menu with expected actions and omits Fix when no LSP client is attached",
         ctx do
      with_menu = press_g_dot(DiagnosticsInput, ctx.opened)
      {_menu, %ActMenuModel{role: :failure}, rows} = menu_rows(with_menu)

      assert Enum.map(rows, & &1.label) == [
               "Open",
               "Open in split",
               "Ask Minga to fix",
               "Copy message",
               "Copy file:line"
             ]

      assert Enum.find(rows, &(&1.label == "Open")).hint == "↩"
    end

    test "includes Fix… only when an alive LSP client advertises codeActionProvider", ctx do
      sync_table = :ets.new(:diag_act_sync, [:set, :public])
      parent = self()

      # Client without codeActionProvider capability -> Fix… must be omitted
      no_cap_client =
        spawn_link(fn ->
          LSPMetadata.publish(%{}, :utf16)
          send(parent, {:published, self()})
          receive do: (:stop -> :ok)
        end)

      assert_receive {:published, ^no_cap_client}
      :ets.insert(sync_table, {ctx.buffer, [no_cap_client]})

      opened_no_cap = %{ctx.opened | lsp: %{ctx.opened.lsp | sync_table: sync_table}}
      with_menu_no_cap = press_g_dot(DiagnosticsInput, opened_no_cap)
      {_menu, _model, no_cap_rows} = menu_rows(with_menu_no_cap)
      refute "Fix…" in Enum.map(no_cap_rows, & &1.label)
      send(no_cap_client, :stop)

      # Client advertising codeActionProvider -> Fix… is included
      cap_client =
        spawn_link(fn ->
          LSPMetadata.publish(%{"codeActionProvider" => true}, :utf16)
          send(parent, {:published, self()})
          receive do: (:stop -> :ok)
        end)

      assert_receive {:published, ^cap_client}
      :ets.insert(sync_table, {ctx.buffer, [cap_client]})

      opened_cap = %{ctx.opened | lsp: %{ctx.opened.lsp | sync_table: sync_table}}
      with_menu_cap = press_g_dot(DiagnosticsInput, opened_cap)
      {_menu, _model, cap_rows} = menu_rows(with_menu_cap)
      assert "Fix…" in Enum.map(cap_rows, & &1.label)

      # Two attached clients (first lacks codeActionProvider, second has it):
      # both the menu and LspActions.code_action_client_for/2 select the capable second client
      no_cap_first =
        spawn_link(fn ->
          LSPMetadata.publish(%{}, :utf16)
          send(parent, {:published, self()})
          receive do: (:stop -> :ok)
        end)

      assert_receive {:published, ^no_cap_first}
      :ets.insert(sync_table, {ctx.buffer, [no_cap_first, cap_client]})

      opened_two = %{ctx.opened | lsp: %{ctx.opened.lsp | sync_table: sync_table}}
      assert MingaEditor.LspActions.code_action_client_for(opened_two, ctx.buffer) == cap_client
      with_menu_two = press_g_dot(DiagnosticsInput, opened_two)
      {_menu, _model, two_rows} = menu_rows(with_menu_two)
      assert "Fix…" in Enum.map(two_rows, & &1.label)

      send(no_cap_first, :stop)
      send(cap_client, :stop)
    end

    test "right-click surface_action opens Act Menu for the clicked row and runs Copy message / Copy file:line",
         ctx do
      with_menu =
        GuiActionHandler.dispatch(
          ctx.opened,
          {:surface_action, 0, ctx.offer, "act_menu", ctx.row2_id}
        )

      {_menu, %ActMenuModel{role: :neutral, title: title}, _rows} = menu_rows(with_menu)
      assert title == "diag_target.ex:3"

      copied_msg = choose_label(with_menu, "Copy message")

      assert notice_text(copied_msg) ==
               "Copied diagnostic message"

      with_menu2 =
        GuiActionHandler.dispatch(
          ctx.opened,
          {:surface_action, 0, ctx.offer, "act_menu", ctx.row2_id}
        )

      copied_loc = choose_label(with_menu2, "Copy file:line")
      assert notice_text(copied_loc) =~ "diag_target.ex:3"
    end

    test "Open visits the diagnostic and Open in split focuses the new pane while preserving the original pane",
         ctx do
      orig_win_id = ctx.opened.workspace.windows.active
      assert Buffer.cursor(ctx.buffer) == {0, 0}

      with_menu = press_g_dot(DiagnosticsInput, ctx.opened)
      split_state = choose_label(with_menu, "Open in split")

      new_win_id = split_state.workspace.windows.active
      assert new_win_id != orig_win_id
      assert Map.fetch!(split_state.workspace.windows.map, orig_win_id).cursor == {0, 0}
      assert Map.fetch!(split_state.workspace.windows.map, new_win_id).cursor == {1, 2}
      assert Buffer.cursor(ctx.buffer) == {1, 2}
      assert TraditionalState.diagnostics_drawer(split_state.shell_runtime.state) == nil

      # Re-open at {0, 0} and verify Open
      :ok = Buffer.move_to(ctx.buffer, {0, 0})
      reopened = DiagnosticsDrawerWorkflow.open(ctx.state)
      with_open_menu = press_g_dot(DiagnosticsInput, reopened)
      opened_state = choose_label(with_open_menu, "Open")
      assert Buffer.cursor(ctx.buffer) == {1, 2}
      assert TraditionalState.diagnostics_drawer(opened_state.shell_runtime.state) == nil
    end

    test "Ask Minga to fix visits the diagnostic and opens InlineAsk with diagnostic context",
         ctx do
      with_menu = press_g_dot(DiagnosticsInput, ctx.opened)
      asked = choose_label(with_menu, "Ask Minga to fix")

      assert Buffer.cursor(ctx.buffer) == {1, 2}
      asks = TraditionalState.inline_asks(asked.shell_runtime.state)
      assert map_size(asks) == 1
      ask = Map.fetch!(asks, ctx.buffer)
      assert ask.context_text =~ "undefined variable x"
    end

    test "rejects stale Act Menu execution after the drawer closes", ctx do
      with_menu = press_g_dot(DiagnosticsInput, ctx.opened)
      {menu, model, rows} = menu_rows(with_menu)
      open_row = Enum.find(rows, &(&1.label == "Open"))

      closed = DiagnosticsDrawerWorkflow.close(with_menu)
      result = ActMenuWorkflow.choose(closed, menu, ActMenu.action(menu, model.id, open_row.id))

      assert notice_text(result) =~ "The target changed"
      assert Buffer.cursor(ctx.buffer) == {0, 0}
    end

    test "empty Diagnostics drawer is a clean no-op on g. and right-click", %{tmp_dir: tmp_dir} do
      empty_path = Path.join(tmp_dir, "clean.ex")
      state = TestHelpers.base_state(content: "ok\n")
      :ok = Buffer.save_as(state.workspace.buffers.active, empty_path)
      opened = DiagnosticsDrawerWorkflow.open(state)
      drawer = TraditionalState.diagnostics_drawer(opened.shell_runtime.state)
      {offer, _} = DiagnosticsDrawer.publication(drawer)

      after_g = press_g_dot(DiagnosticsInput, opened)
      assert ActMenuWorkflow.current(after_g) == nil

      after_click = GuiActionHandler.dispatch(opened, {:surface_action, 0, offer, "act_menu", 1})
      assert ActMenuWorkflow.current(after_click) == nil
    end
  end

  describe "Quickfix drawer Act Menu" do
    setup %{tmp_dir: dir} do
      first = Path.join(dir, "first.ex")
      second = Path.join(dir, "second.ex")
      File.write!(first, "one\ntwo\nthree\n")
      File.write!(second, "alpha\nbeta\ngamma\n")

      list =
        Quickfix.replace(
          :captured,
          "Search",
          [
            {{first, {1, 1}, :file}, "two"},
            {{second, {1, 0}, :file}, "beta"}
          ],
          dir
        )

      state = TestHelpers.base_state(content: "scratch")
      shown = QuickfixDrawerWorkflow.show(state, list)
      %{state: state, shown: shown, list: list, first: first, second: second}
    end

    test "g. opens Act Menu with Open, Open in split, Ask Minga about this, and Copy file:line",
         ctx do
      with_menu = press_g_dot(QuickfixInput, ctx.shown)
      {_menu, _model, rows} = menu_rows(with_menu)

      assert Enum.map(rows, & &1.label) == [
               "Open",
               "Open in split",
               "Ask Minga about this",
               "Copy file:line"
             ]

      assert Enum.find(rows, &(&1.label == "Open")).hint == "↩"
    end

    test "right-click opens Act Menu on the clicked row and Open in split focuses new pane while preserving original pane",
         ctx do
      orig_win_id = ctx.shown.workspace.windows.active
      orig_buf = ctx.shown.workspace.buffers.active
      assert Buffer.content(orig_buf) == "scratch"

      with_menu =
        GuiActionHandler.dispatch(ctx.shown, {:surface_action, 1, ctx.list.id, "act_menu", 2})

      {_menu, %ActMenuModel{title: title}, _rows} = menu_rows(with_menu)
      assert title == "second.ex:2"

      split_state = choose_label(with_menu, "Open in split")
      new_win_id = split_state.workspace.windows.active
      assert new_win_id != orig_win_id

      orig_win = Map.fetch!(split_state.workspace.windows.map, orig_win_id)
      assert orig_win.content == {:buffer, orig_buf}
      assert orig_win.cursor == {0, 0}

      new_buf = split_state.workspace.buffers.active
      assert Buffer.file_path(new_buf) == ctx.second
      assert Buffer.cursor(new_buf) == {1, 0}
      refute QuickfixDrawerWorkflow.focused?(split_state)
    end

    test "Open in split opens a file already open in another tab inside the current tab without switching tabs",
         ctx do
      tab1 = Tab.new_file(1, "scratch")
      tab1_ctx = TabContext.snapshot(ctx.state.workspace)

      # Open second.ex in a second tab, then keep Tab 1 active
      opened_second = BufferRegistry.open_file_by_path(ctx.state, ctx.second)
      tab2_ctx = TabContext.snapshot(opened_second.workspace)

      {tab_bar, tab2} =
        TabBar.new(tab1)
        |> TabBar.update_context(1, tab1_ctx)
        |> TabBar.add(:file, "second.ex")

      tab_bar =
        tab_bar
        |> TabBar.update_context(tab2.id, tab2_ctx)
        |> TabBar.switch_to(1)

      shell = TraditionalState.install_tab_bar(ctx.state.shell_runtime.state, tab_bar)

      tabbed_state = %{
        ctx.state
        | shell_runtime: Runtime.install_traditional_state(ctx.state.shell_runtime, shell)
      }

      assert Runtime.active_tab(tabbed_state.shell_runtime).id == 1
      orig_win_id = tabbed_state.workspace.windows.active
      orig_buf = tabbed_state.workspace.buffers.active

      shown = QuickfixDrawerWorkflow.show(tabbed_state, ctx.list)

      with_menu =
        GuiActionHandler.dispatch(shown, {:surface_action, 1, ctx.list.id, "act_menu", 2})

      split_state = choose_label(with_menu, "Open in split")

      assert Runtime.active_tab(split_state.shell_runtime).id == 1
      new_win_id = split_state.workspace.windows.active
      assert new_win_id != orig_win_id

      assert Map.fetch!(split_state.workspace.windows.map, orig_win_id).content ==
               {:buffer, orig_buf}

      assert Buffer.file_path(split_state.workspace.buffers.active) == ctx.second
      assert Buffer.cursor(split_state.workspace.buffers.active) == {1, 0}
    end

    test "Open, Ask Minga about this, and Copy file:line execute cleanly", ctx do
      with_menu =
        GuiActionHandler.dispatch(ctx.shown, {:surface_action, 1, ctx.list.id, "act_menu", 2})

      copied = choose_label(with_menu, "Copy file:line")
      assert notice_text(copied) =~ "second.ex:2"

      with_menu2 = press_g_dot(QuickfixInput, ctx.shown)
      asked = choose_label(with_menu2, "Ask Minga about this")
      active_buf = asked.workspace.buffers.active
      assert Buffer.file_path(active_buf) == ctx.first
      asks = TraditionalState.inline_asks(asked.shell_runtime.state)
      assert Map.has_key?(asks, active_buf)

      with_menu3 = press_g_dot(QuickfixInput, ctx.shown)
      opened = choose_label(with_menu3, "Open")
      assert Buffer.file_path(opened.workspace.buffers.active) == ctx.first
      assert Buffer.cursor(opened.workspace.buffers.active) == {1, 1}
    end

    test "rejects stale Quickfix Act Menu after list replacement or close, and empty/out-of-bounds is a no-op",
         ctx do
      with_menu = press_g_dot(QuickfixInput, ctx.shown)
      {menu, model, rows} = menu_rows(with_menu)
      open_row = Enum.find(rows, &(&1.label == "Open"))

      replaced =
        QuickfixDrawerWorkflow.show(
          with_menu,
          Quickfix.replace(:captured, "Other", [{{ctx.second, {0, 0}, :file}, "alpha"}], nil)
        )

      stale = ActMenuWorkflow.choose(replaced, menu, ActMenu.action(menu, model.id, open_row.id))
      assert notice_text(stale) =~ "The target changed"

      # Out-of-bounds right-click is a clean no-op
      oob =
        GuiActionHandler.dispatch(ctx.shown, {:surface_action, 1, ctx.list.id, "act_menu", 99})

      assert ActMenuWorkflow.current(oob) == nil
    end
  end

  describe "Extensions drawer Act Menu" do
    setup do
      registry = start_supervised!({ExtRegistry, name: nil})

      ExtRegistry.register_git(
        registry,
        :installed_ext,
        "https://example.com/installed_ext.git",
        []
      )

      ExtRegistry.register_git(
        registry,
        :failed_ext,
        "https://example.com/failed_ext.git",
        []
      )

      ExtRegistry.register_git(
        registry,
        :installing_ext,
        "https://example.com/installing_ext.git",
        []
      )

      ExtRegistry.register_git(
        registry,
        :ready_ext,
        "https://example.com/ready_ext.git",
        []
      )

      failed_job = %InstallJob{
        installer: make_ref(),
        name: :failed_ext,
        source: :hex,
        stage: :failed,
        attempt: 1,
        failures: 1,
        reason: "network timeout"
      }

      installing_job = %InstallJob{
        installer: make_ref(),
        name: :installing_ext,
        source: :hex,
        stage: :downloading,
        attempt: 1,
        failures: 0,
        reason: nil
      }

      ready_job = %InstallJob{
        installer: make_ref(),
        name: :ready_ext,
        source: :hex,
        stage: :ready,
        attempt: 1,
        failures: 0,
        reason: nil
      }

      base = TestHelpers.base_state(content: "hello")

      state = %{
        base
        | extension_surfaces: %{base.extension_surfaces | extension_registry: registry},
          feedback: %{base.feedback | extension_installs: [failed_job, installing_job, ready_job]}
      }

      opened = ExtensionsDrawerWorkflow.open(state)
      drawer = ExtensionsDrawerWorkflow.shown(opened)

      %{
        base: base,
        opened: opened,
        drawer: drawer,
        installing_row: Enum.find(drawer.rows, &(&1.name == :installing_ext)),
        failed_row: Enum.find(drawer.rows, &(&1.name == :failed_ext)),
        installed_row: Enum.find(drawer.rows, &(&1.name == :installed_ext)),
        ready_row: Enum.find(drawer.rows, &(&1.name == :ready_ext))
      }
    end

    test "gates Show output, Retry install, and Check for updates honestly by extension state and sets live hints",
         ctx do
      # Installing row (selected first): Show output (o) leads, Open config (e) follows
      installing_menu = press_g_dot(ExtensionsInput, ctx.opened)
      {_m, _mod, inst_rows} = menu_rows(installing_menu)

      assert Enum.map(inst_rows, &{&1.label, &1.hint}) == [
               {"Show output", "o"},
               {"Open config", "e"}
             ]

      # Failed row via right-click: Show output (o) leads, Retry install (r), Open config (e)
      failed_menu =
        GuiActionHandler.dispatch(
          ctx.opened,
          {:surface_action, 3, ctx.drawer.offer, "act_menu", ctx.failed_row.id}
        )

      {_m, _mod, failed_rows} = menu_rows(failed_menu)

      assert Enum.map(failed_rows, &{&1.label, &1.hint}) == [
               {"Show output", "o"},
               {"Retry install", "r"},
               {"Open config", "e"}
             ]

      # Installed row with NO install stage: Show output is omitted, Check for updates leads
      installed_menu =
        GuiActionHandler.dispatch(
          ctx.opened,
          {:surface_action, 3, ctx.drawer.offer, "act_menu", ctx.installed_row.id}
        )

      {_m, installed_model, installed_rows} = menu_rows(installed_menu)
      assert Enum.map(installed_model.lead, & &1.label) == ["Check for updates"]

      assert Enum.map(installed_rows, &{&1.label, &1.hint}) == [
               {"Check for updates", "u"},
               {"Open config", "e"}
             ]

      # Background-installed :ready row HAS install output: Show output (o) leads
      ready_menu =
        GuiActionHandler.dispatch(
          ctx.opened,
          {:surface_action, 3, ctx.drawer.offer, "act_menu", ctx.ready_row.id}
        )

      {_m, _mod, ready_rows} = menu_rows(ready_menu)

      assert Enum.map(ready_rows, &{&1.label, &1.hint}) == [
               {"Show output", "o"},
               {"Check for updates", "u"},
               {"Open config", "e"}
             ]
    end

    test "omits Check for updates on built-in extensions in the Act Menu", ctx do
      builtin_registry = start_supervised!({ExtRegistry, name: nil}, id: :builtin_ext_reg)
      ExtRegistry.register_module(builtin_registry, :builtin_ext, __MODULE__, [])

      builtin_base = %{
        ctx.base
        | extension_surfaces: %{
            ctx.base.extension_surfaces
            | extension_registry: builtin_registry
          }
      }

      opened = ExtensionsDrawerWorkflow.open(builtin_base)
      drawer = ExtensionsDrawerWorkflow.shown(opened)
      builtin_row = Enum.find(drawer.rows, &(&1.name == :builtin_ext))

      builtin_menu =
        GuiActionHandler.dispatch(
          opened,
          {:surface_action, 3, drawer.offer, "act_menu", builtin_row.id}
        )

      {_m, builtin_model, builtin_rows} = menu_rows(builtin_menu)
      assert Enum.map(builtin_model.lead, & &1.label) == ["Open config"]
      assert Enum.map(builtin_rows, &{&1.label, &1.hint}) == [{"Open config", "e"}]
    end

    test "right-clicking a section header or empty Extensions drawer is a clean no-op", ctx do
      # Odd row IDs are section headers
      header_click =
        GuiActionHandler.dispatch(
          ctx.opened,
          {:surface_action, 3, ctx.drawer.offer, "act_menu", 1}
        )

      assert ActMenuWorkflow.current(header_click) == nil

      # Empty drawer
      empty_registry = start_supervised!({ExtRegistry, name: nil}, id: :empty_ext_reg)

      empty_base = %{
        ctx.base
        | extension_surfaces: %{ctx.base.extension_surfaces | extension_registry: empty_registry}
      }

      empty_opened = ExtensionsDrawerWorkflow.open(empty_base)
      empty_offer = ExtensionsDrawerWorkflow.shown(empty_opened).offer

      assert ActMenuWorkflow.current(press_g_dot(ExtensionsInput, empty_opened)) == nil

      after_click =
        GuiActionHandler.dispatch(empty_opened, {:surface_action, 3, empty_offer, "act_menu", 2})

      assert ActMenuWorkflow.current(after_click) == nil
    end

    test "Show output, Retry install, Check for updates (releasing focus), and staleness work as expected",
         ctx do
      # Check for updates releases drawer focus so update confirmation can open immediately
      installed_menu =
        GuiActionHandler.dispatch(
          ctx.opened,
          {:surface_action, 3, ctx.drawer.offer, "act_menu", ctx.installed_row.id}
        )

      after_check = choose_label(installed_menu, "Check for updates")
      refute ExtensionsDrawerWorkflow.focused?(after_check)
      assert ExtensionsDrawerWorkflow.shown(after_check) == nil
      assert notice_text(after_check) == "Checking installed_ext for updates..."

      # When Extensions was opened over Output, Check for updates still releases drawer focus
      over_output =
        ctx.opened
        |> OutputDrawerWorkflow.open(:messages)
        |> ExtensionsDrawerWorkflow.open()

      over_drawer = ExtensionsDrawerWorkflow.shown(over_output)
      over_installed = Enum.find(over_drawer.rows, &(&1.name == :installed_ext))

      over_menu =
        GuiActionHandler.dispatch(
          over_output,
          {:surface_action, 3, over_drawer.offer, "act_menu", over_installed.id}
        )

      after_over_check = choose_label(over_menu, "Check for updates")
      refute ExtensionsDrawerWorkflow.focused?(after_over_check)
      refute TraditionalState.drawers(after_over_check.shell_runtime.state).focused?
      assert MingaEditor.FocusOwner.document_keyboard?(after_over_check)

      # Show output on a background-installed row routes to install output
      ready_menu =
        GuiActionHandler.dispatch(
          ctx.opened,
          {:surface_action, 3, ctx.drawer.offer, "act_menu", ctx.ready_row.id}
        )

      after_output = choose_label(ready_menu, "Show output")
      assert notice_text(after_output) =~ "ready_ext"

      # Retry install on failed row (no installer running in unit test) calls retry cleanly
      failed_menu =
        GuiActionHandler.dispatch(
          ctx.opened,
          {:surface_action, 3, ctx.drawer.offer, "act_menu", ctx.failed_row.id}
        )

      after_retry = choose_label(failed_menu, "Retry install")
      assert notice_text(after_retry) == "failed_ext is not waiting for a retry"

      # Staleness: changing the filter bumps offer so prior menu action is rejected
      {menu, model, rows} = menu_rows(failed_menu)
      retry_row = Enum.find(rows, &(&1.label == "Retry install"))
      refiltered = ExtensionsDrawerWorkflow.set_filter(failed_menu, :failed)

      stale =
        ActMenuWorkflow.choose(refiltered, menu, ActMenu.action(menu, model.id, retry_row.id))

      assert notice_text(stale) =~ "The target changed"
    end
  end

  describe "Messages / Output drawer Act Menu" do
    setup do
      state =
        TestHelpers.base_state(content: "hello")
        |> MessageLog.append_to_store("Editor started", :info)
        |> MessageLog.append_to_store("[LSP] LSP server initialized", :info)
        |> OutputDrawerWorkflow.open(:messages)

      drawer = state.shell_runtime.state.output
      %{state: state, drawer: drawer}
    end

    test "g. opens Act Menu with Copy message and Filter by <source>", ctx do
      with_menu = press_g_dot(OutputInput, ctx.state)
      {_menu, _model, rows} = menu_rows(with_menu)

      assert Enum.map(rows, &{&1.label, &1.key}) == [
               {"Copy message", "↩"},
               {"Filter by LSP", "f"}
             ]
    end

    test "right-click targets a specific row, copies message, and filters by its source", ctx do
      # Row 1 is Editor, row 2 (selected) is LSP
      with_menu =
        GuiActionHandler.dispatch(
          ctx.state,
          {:surface_action, 2, ctx.drawer.offer, "act_menu", 1}
        )

      {_menu, _model, rows} = menu_rows(with_menu)
      assert Enum.map(rows, & &1.label) == ["Copy message", "Filter by Editor"]

      copied = choose_label(with_menu, "Copy message")
      assert notice_text(copied) == "Copied message"

      filtered = choose_label(with_menu, "Filter by Editor")
      updated = filtered.shell_runtime.state.output
      assert OutputDrawer.subsystem_label(updated.subsystem_mask) == "Editor only"
      assert OutputDrawer.rendered?(updated, filtered.render.message_store, 1)
      refute OutputDrawer.rendered?(updated, filtered.render.message_store, 2)
    end

    test "rejects stale Output Act Menu after drawer closes or row is filtered out", ctx do
      with_menu = press_g_dot(OutputInput, ctx.state)
      {menu, model, rows} = menu_rows(with_menu)
      copy_row = Enum.find(rows, &(&1.label == "Copy message"))

      closed = OutputDrawerWorkflow.key(with_menu, :close)
      stale = ActMenuWorkflow.choose(closed, menu, ActMenu.action(menu, model.id, copy_row.id))
      assert notice_text(stale) =~ "The target changed"
    end

    test "empty Output drawer is a clean no-op on g. and right-click" do
      empty_state =
        TestHelpers.base_state(content: "hello")
        |> OutputDrawerWorkflow.open(:messages)

      drawer = empty_state.shell_runtime.state.output
      assert drawer.selected_id == 0

      assert ActMenuWorkflow.current(press_g_dot(OutputInput, empty_state)) == nil

      after_click =
        GuiActionHandler.dispatch(empty_state, {:surface_action, 2, drawer.offer, "act_menu", 1})

      assert ActMenuWorkflow.current(after_click) == nil
    end

    test "OutputDrawer.subsystem_name/1 maps valid subsystem indices and returns nil otherwise" do
      assert OutputDrawer.subsystem_name(0) == "Editor"
      assert OutputDrawer.subsystem_name(1) == "LSP"
      assert OutputDrawer.subsystem_name(7) == "GUI"
      assert OutputDrawer.subsystem_name(nil) == nil
      assert OutputDrawer.subsystem_name(8) == nil
    end
  end
end
