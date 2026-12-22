defmodule MingaEditor.Commands.LspTest do
  # Uses the global LSP supervisor and buffer-to-client registry.
  use Minga.Test.EditorCase, async: false, rendering: :disabled

  @moduletag timeout: 60_000

  alias Minga.LSP.Supervisor, as: LSPSupervisor
  alias Minga.LSP.SyncServer
  alias Minga.Test.Call
  alias Minga.Test.LspIsolation
  alias Minga.Test.MockLSPServer
  alias MingaEditor.Commands.Lsp, as: LspCommands
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.{DiagnosticsDrawer, DiagnosticsDrawerWorkflow}
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State.{Buffers, Windows}
  alias MingaEditor.{Window, WindowTree}

  import MingaEditor.RenderPipeline.TestHelpers

  setup do
    LspIsolation.stop_lsp_clients()
    on_exit(&LspIsolation.stop_lsp_clients/0)
    :ok
  end

  describe "execute/2 :lsp_info" do
    test "shows 'no language servers running' when none active" do
      state = base_state()
      result = LspCommands.execute(state, :lsp_info)
      assert result.shell_runtime.state.notice.message == "No language servers running"
    end

    @tag :tmp_dir
    test "lsp_info, lsp_restart, and lsp_stop never block when Client is suspended", %{
      tmp_dir: root
    } do
      config = MockLSPServer.server_config()
      {:ok, client} = LSPSupervisor.ensure_client(config, root)
      state = base_state()
      buffer = state.workspace.buffers.active
      SyncServer.put_clients(buffer, [client])
      on_exit(fn -> SyncServer.remove_buffer(buffer) end)

      :sys.suspend(client)

      try do
        info_state = LspCommands.execute(state, :lsp_info)
        popup = TraditionalState.hover_popup(info_state.shell_runtime.state)
        assert popup != nil

        restart_state = LspCommands.execute(state, :lsp_restart)
        assert restart_state.shell_runtime.state.notice.message == "Restarting mock_lsp"

        stop_state = LspCommands.execute(state, :lsp_stop)
        assert stop_state.shell_runtime.state.notice.message == "Stopping mock_lsp"
      after
        :sys.resume(client)
      end
    end
  end

  describe "execute/2 :lsp_restart" do
    test "shows 'no active buffer' when buffer is nil" do
      state = base_state()

      state = %{
        state
        | workspace: %{state.workspace | buffers: %{state.workspace.buffers | active: nil}}
      }

      result = LspCommands.execute(state, :lsp_restart)
      assert result.shell_runtime.state.notice.message == "No active buffer"
    end

    test "shows 'no LSP server' when no clients attached" do
      state = base_state()
      result = LspCommands.execute(state, :lsp_restart)
      assert result.shell_runtime.state.notice.message == "No LSP server for this buffer"
    end

    test "offers each exact failed root when Restart has no active match" do
      state = base_state()
      roots = ["/projects/one", "/projects/two"]
      lsp = Enum.reduce(roots, state.lsp, &record_failure(&2, :expert, &1))

      result = LspCommands.execute(%{state | lsp: lsp}, :lsp_restart)

      assert {:picker, %{picker_ui: %{picker: picker}}} = result.shell_runtime.state.modal
      assert picker.title == "Restart language server"

      assert Enum.map(picker.items, & &1.id) ==
               [{:expert, "/projects/one"}, {:expert, "/projects/two"}]
    end

    @tag :tmp_dir
    test "an empty drawer restarts only its captured inactive source's attached server", %{
      tmp_dir: root
    } do
      source_root = Path.join(root, "source")
      active_root = Path.join(root, "active")
      File.mkdir!(source_root)
      File.mkdir!(active_root)
      config = MockLSPServer.server_config()
      {:ok, source_client} = LSPSupervisor.ensure_client(config, source_root)
      {:ok, active_client} = LSPSupervisor.ensure_client(config, active_root)

      state = gui_state(rows: 40, cols: 120)
      active = state.workspace.buffers.active
      source = start_supervised!({Minga.Buffer, content: "reviewed source"})
      source_window = Window.new(2, source, 40, 60)
      {:ok, tree} = WindowTree.split(state.workspace.windows.tree, 1, :vertical, 2)

      windows =
        state.workspace.windows
        |> Windows.set_tree(tree)
        |> Windows.add_window(source_window)
        |> Windows.set_next_id(3)

      workspace =
        state.workspace
        |> SessionState.set_windows(windows)
        |> SessionState.set_buffers(Buffers.add_background(state.workspace.buffers, source))

      state = %{
        state
        | workspace: workspace,
          lsp: record_failure(state.lsp, :mock_lsp, active_root)
      }

      SyncServer.put_clients(source, [source_client])
      SyncServer.put_clients(active, [active_client])

      on_exit(fn ->
        SyncServer.remove_buffer(source)
        SyncServer.remove_buffer(active)
      end)

      opened = DiagnosticsDrawerWorkflow.open(state, source_window)
      drawer = TraditionalState.diagnostics_drawer(opened.shell_runtime.state)
      assert {offer, {}} = DiagnosticsDrawer.publication(drawer)

      assert {"This file is not checked.", "Waiting for a diagnostic report for this file.",
              [{:lsp_restart, "Restart language server"} | _], 0} =
               DiagnosticsDrawer.recovery(drawer)

      assert DiagnosticsDrawerWorkflow.focused?(opened)

      restarted = DiagnosticsDrawerWorkflow.click(opened, offer, {:remedy, :lsp_restart})
      assert DiagnosticsDrawerWorkflow.focused?(restarted)
      assert restarted.workspace.buffers.active == active
      assert restarted.workspace.windows.active == 1
      Call.state(SyncServer)
      assert {:ok, replacement} = LSPSupervisor.find_client({:mock_lsp, source_root})
      refute replacement == source_client
      assert LSPSupervisor.find_client({:mock_lsp, active_root}) == {:ok, active_client}
    end
  end

  describe "execute/2 :lsp_stop" do
    @tag :tmp_dir
    test "chat stops its project's server and clears the modeline without stopping a sibling project's server",
         %{tmp_dir: dir} do
      root = Path.join(dir, "project")
      nested_root = Path.join(root, "nested")
      sibling_root = Path.join(dir, "project-sibling")
      File.mkdir_p!(nested_root)
      File.mkdir_p!(sibling_root)

      events = :"lsp_chat_events_#{System.unique_integer([:positive])}"
      start_supervised!(Minga.Events.child_spec(name: events))

      editor =
        start_editor("source",
          project_root: root,
          events_registry: events,
          agent_provider_module: Minga.Test.StubProvider
        )

      config = MockLSPServer.server_config()

      {:ok, client} =
        LSPSupervisor.ensure_client(LSPSupervisor, config, nested_root, events_registry: events)

      {:ok, sibling} = LSPSupervisor.ensure_client(config, sibling_root)
      monitor = Process.monitor(client)

      wait_until(editor, &(&1.lsp.status == :ready))
      assert modeline(editor) =~ "LSP running"

      state = send_keys_sync(editor, "<SPC>av<Esc>")

      assert %Window{content: {:agent_chat, _}} =
               SessionState.active_window_struct(state.workspace)

      assert modeline(editor) =~ "LSP running"

      send_ex_sync(editor, "LspStop")

      assert_receive {:DOWN, ^monitor, :process, ^client, _reason}

      wait_until(editor, fn state ->
        state.lsp.status == :none and
          match?(%{message: "Stopped mock_lsp"}, state.shell_runtime.state.notice)
      end)

      refute modeline(editor) =~ "LSP running"
      assert LSPSupervisor.find_client({:mock_lsp, sibling_root}) == {:ok, sibling}
    end

    test "shows 'no active buffer' when buffer is nil" do
      state = base_state()

      state = %{
        state
        | workspace: %{state.workspace | buffers: %{state.workspace.buffers | active: nil}}
      }

      result = LspCommands.execute(state, :lsp_stop)
      assert result.shell_runtime.state.notice.message == "No active buffer"
    end

    test "shows 'no LSP server' when no clients attached" do
      state = base_state()
      result = LspCommands.execute(state, :lsp_stop)
      assert result.shell_runtime.state.notice.message == "No LSP server for this buffer"
    end

    @tag :tmp_dir
    test "stops the failed active root even after its client is gone", %{tmp_dir: dir} do
      events = :"lsp_stop_failed_events_#{System.unique_integer([:positive])}"
      start_supervised!(Minga.Events.child_spec(name: events))
      Minga.Events.subscribe(:lsp_status_changed, events)
      state = base_state(events_registry: events)
      path = Path.join(dir, "file.ex")
      :ok = Minga.Buffer.save_as(state.workspace.buffers.active, path)
      File.write!(Path.join(dir, "mix.exs"), "")
      [config] = Minga.LSP.ServerRegistry.servers_for(:elixir)
      root = Minga.LSP.RootDetector.find_root(path, config.root_markers)
      uri = "file://#{root}"
      name = config.name

      state = %{
        state
        | lsp: record_failure(state.lsp, name, root),
          extension_surfaces: MingaEditor.State.ExtensionSurfaces.new(events_registry: events)
      }

      result = LspCommands.execute(state, :lsp_stop)
      assert result.shell_runtime.state.notice.message == "Stopping #{name}"

      assert_receive {:minga_event, :lsp_status_changed,
                      %Minga.Events.LspStatusEvent{name: ^name, uri: ^uri, status: :stopped}}
    end

    @tag :heavy
    @tag :tmp_dir
    test "stops only the attached root and skips a dead client", %{tmp_dir: root} do
      other_root = Path.join(root, "other")
      File.mkdir!(other_root)
      config = MockLSPServer.server_config()
      {:ok, target} = LSPSupervisor.ensure_client(config, root)
      {:ok, other} = LSPSupervisor.ensure_client(config, other_root)
      {dead, ref} = spawn_monitor(fn -> :ok end)
      assert_receive {:DOWN, ^ref, :process, ^dead, :normal}

      state = base_state()
      buffer = state.workspace.buffers.active
      SyncServer.put_clients(buffer, [dead, target])
      on_exit(fn -> SyncServer.remove_buffer(buffer) end)

      stopped = LspCommands.execute(state, :lsp_stop)

      assert stopped.shell_runtime.state.notice.message == "Stopping mock_lsp"
      Call.state(SyncServer)
      assert LSPSupervisor.find_client({:mock_lsp, root}) == :not_found
      assert LSPSupervisor.find_client({:mock_lsp, other_root}) == {:ok, other}
    end
  end

  describe "execute/2 :lsp_start" do
    test "shows 'no active buffer' when buffer is nil" do
      state = base_state()

      state = %{
        state
        | workspace: %{state.workspace | buffers: %{state.workspace.buffers | active: nil}}
      }

      result = LspCommands.execute(state, :lsp_start)
      assert result.shell_runtime.state.notice.message == "No active buffer"
    end

    test "shows 'no LSP server available' for unsupported filetype" do
      state = base_state(filetype: :unknown)
      result = LspCommands.execute(state, :lsp_start)
      # The test buffer has an unsupported filetype with no configured LSP server
      assert String.contains?(
               result.shell_runtime.state.notice.message,
               "No LSP server available"
             )
    end
  end

  defp record_failure(lsp, name, root) do
    MingaEditor.State.LSP.update_server_status(lsp, %Minga.Events.LspStatusEvent{
      name: name,
      uri: "file://" <> root,
      status: :crashed,
      failure: {:server_exited, 1}
    })
  end
end
