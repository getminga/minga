defmodule MingaEditor.Input.ObservatoryTest do
  use ExUnit.Case, async: true

  alias Minga.SystemObserver.ProcessSnapshot
  alias Minga.SystemObserver.TreeNode
  alias MingaEditor.Extension.Sidebar
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.Input.Observatory
  alias MingaEditor.Observatory.Data, as: ObservatoryData
  alias MingaEditor.RenderModel.UI.StructuredListBuilder
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.Observatory, as: ObservatoryState
  alias MingaEditor.Shell.Traditional.SidebarWorkflow
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.State, as: EditorState

  describe "inspect_process/2" do
    test "formats GenServer state for a selected process" do
      {:ok, pid} = Agent.start_link(fn -> %{messages: [:one, :two], files_touched: %{}} end)
      state = state_with_tree(pid, :agent_session)
      pid_string = :erlang.pid_to_list(pid) |> to_string()

      state = Observatory.inspect_process(state, pid_string)

      assert %{visible: true, title: title, lines: lines} = inspection(state)

      assert title == "Process #{pid_string}"
      assert "Class: agent session" in lines
      assert "Conversation entries: 2" in lines
    end

    test "reports invalid PID strings" do
      state = Observatory.inspect_process(base_state(), "not-a-pid")

      assert %{visible: true, title: "Process not-a-pid", lines: ["Invalid BEAM PID"]} =
               inspection(state)
    end

    test "empty PID dismisses the inspection popup" do
      state = Observatory.inspect_process(base_state(), "not-a-pid")
      state = Observatory.inspect_process(state, "")

      assert inspection(state) == nil
    end

    test "falls back to process info when GenServer state is unavailable" do
      pid = spawn(fn -> :ok end)
      ref = Process.monitor(pid)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}

      state = Observatory.inspect_process(base_state(), :erlang.pid_to_list(pid) |> to_string())

      assert %{visible: true, lines: lines} = inspection(state)
      assert Enum.any?(lines, &String.starts_with?(&1, "GenServer state unavailable:"))
      assert "Process info:" in lines
    end
  end

  describe "handle_surface_action/4" do
    test "toggles supervisor expansion, hides descendants from row numbering, and rejects stale offers" do
      child_pid = spawn(fn -> Process.sleep(:infinity) end)
      sup_pid = self()
      on_exit(fn -> Process.exit(child_pid, :kill) end)

      child = %TreeNode{pid: child_pid, snapshot: snapshot(:worker), children: [], depth: 1}
      tree = %TreeNode{pid: sup_pid, snapshot: snapshot(:supervisor), children: [child], depth: 0}
      table = :"observatory_test_#{System.unique_integer([:positive])}"
      start_supervised!({MingaEditor.Extension.Sidebar, name: table, notify: false})

      state =
        %{
          base_state()
          | extension_surfaces: MingaEditor.State.ExtensionSurfaces.new(sidebar_registry: table)
        }
        |> SidebarWorkflow.open_observatory(nil)
        |> SidebarWorkflow.replace_observatory_data(ObservatoryData.visible(tree, []))

      offer = StructuredListBuilder.observatory_offer(SidebarWorkflow.observatory(state), table)
      assert {:ok, %TreeNode{pid: ^sup_pid}} = Observatory.resolve_row(state, offer, 1)
      assert {:ok, %TreeNode{pid: ^child_pid}} = Observatory.resolve_row(state, offer, 2)

      collapsed = Observatory.handle_surface_action(state, offer, "toggle", 1)

      new_offer =
        StructuredListBuilder.observatory_offer(SidebarWorkflow.observatory(collapsed), table)

      assert new_offer > offer
      assert Observatory.resolve_row(collapsed, offer, 1) == :stale
      assert Observatory.resolve_row(collapsed, new_offer, 2) == :stale
      assert {:ok, %TreeNode{pid: ^sup_pid}} = Observatory.resolve_row(collapsed, new_offer, 1)

      closed = Observatory.handle_surface_action(collapsed, new_offer, "close", 0)
      refute SidebarWorkflow.observatory_visible?(closed)
    end

    test "native close unsubscribes the caller from SystemObserver polling" do
      table = :"observatory_unsub_#{System.unique_integer([:positive])}"
      start_supervised!({MingaEditor.Extension.Sidebar, name: table, notify: false})

      observer =
        case Process.whereis(Minga.SystemObserver) do
          nil -> start_supervised!({Minga.SystemObserver, name: Minga.SystemObserver})
          pid -> pid
        end

      state =
        %{
          base_state()
          | extension_surfaces: MingaEditor.State.ExtensionSurfaces.new(sidebar_registry: table)
        }
        |> SidebarWorkflow.open_observatory(nil)

      offer = StructuredListBuilder.observatory_offer(SidebarWorkflow.observatory(state), table)

      try do
        :ok = Minga.SystemObserver.subscribe(observer)
        assert MapSet.member?(:sys.get_state(observer).subscribers, self())

        closed = Observatory.handle_surface_action(state, offer, "close", 0)
        refute SidebarWorkflow.observatory_visible?(closed)
        refute MapSet.member?(:sys.get_state(observer).subscribers, self())
      after
        Minga.SystemObserver.unsubscribe(observer)
      end
    end

    test "ignores Observatory actions when another sidebar wins active_left" do
      child_pid = spawn(fn -> Process.sleep(:infinity) end)
      sup_pid = self()
      on_exit(fn -> Process.exit(child_pid, :kill) end)

      child = %TreeNode{pid: child_pid, snapshot: snapshot(:worker), children: [], depth: 1}
      tree = %TreeNode{pid: sup_pid, snapshot: snapshot(:supervisor), children: [child], depth: 0}
      table = :"observatory_hidden_#{System.unique_integer([:positive])}"
      start_supervised!({MingaEditor.Extension.Sidebar, name: table, notify: false})

      state =
        %{
          base_state()
          | extension_surfaces: MingaEditor.State.ExtensionSurfaces.new(sidebar_registry: table)
        }
        |> SidebarWorkflow.open_observatory(nil)
        |> SidebarWorkflow.replace_observatory_data(ObservatoryData.visible(tree, []))

      assert :ok =
               MingaEditor.Extension.Sidebar.register(table, {:extension, :winner}, %{
                 id: "other_sidebar",
                 display_name: "Other",
                 priority: 10,
                 visible?: true,
                 focused?: true
               })

      assert :ok = MingaEditor.Extension.Sidebar.focus_left(table, "other_sidebar")
      offer = StructuredListBuilder.observatory_offer(SidebarWorkflow.observatory(state), table)

      assert Observatory.handle_surface_action(state, offer, "close", 0) == state
      assert Observatory.handle_surface_action(state, offer, "inspect", 1) == state
      assert Observatory.handle_surface_action(state, offer, "toggle", 1) == state
      assert Observatory.handle_surface_action(state, offer, "visit", 1) == state
      assert SidebarWorkflow.observatory_visible?(state)
    end

    test "reactivating Observatory refreshes offer_id and rejects actions using the old offer" do
      sup_pid = self()
      tree = %TreeNode{pid: sup_pid, snapshot: snapshot(:supervisor), children: [], depth: 0}
      table = :"observatory_reactivate_#{System.unique_integer([:positive])}"
      start_supervised!({MingaEditor.Extension.Sidebar, name: table, notify: false})

      state =
        %{
          base_state()
          | extension_surfaces: MingaEditor.State.ExtensionSurfaces.new(sidebar_registry: table)
        }
        |> SidebarWorkflow.open_observatory(nil)
        |> SidebarWorkflow.replace_observatory_data(ObservatoryData.visible(tree, []))
        |> SidebarWorkflow.select("observatory")

      old_offer =
        StructuredListBuilder.observatory_offer(SidebarWorkflow.observatory(state), table)

      assert old_offer > 0

      state = SidebarWorkflow.select(state, "file_tree")

      state =
        MingaEditor.Sidebar.BuiltinSurfaces.handle_observatory_action(state, "activate", %{})

      new_offer =
        StructuredListBuilder.observatory_offer(SidebarWorkflow.observatory(state), table)

      assert new_offer > old_offer

      after_stale_close =
        GuiActionHandler.dispatch(
          state,
          {:surface_action, 4, old_offer, "close", 0}
        )

      assert SidebarWorkflow.observatory_visible?(after_stale_close)

      after_stale_row =
        GuiActionHandler.dispatch(
          state,
          {:surface_action, 4, old_offer, "inspect", 1}
        )

      assert inspection(after_stale_row) == nil

      after_fresh_close =
        GuiActionHandler.dispatch(
          state,
          {:surface_action, 4, new_offer, "close", 0}
        )

      refute SidebarWorkflow.observatory_visible?(after_fresh_close)
    end

    test "rotates Observatory offer automatically when registry restores it as active_left" do
      sup_pid = self()
      tree = %TreeNode{pid: sup_pid, snapshot: snapshot(:supervisor), children: [], depth: 0}
      table = :"observatory_auto_rotate_#{System.unique_integer([:positive])}"
      start_supervised!({Sidebar, name: table, notify: false})

      state =
        %{
          base_state()
          | extension_surfaces: MingaEditor.State.ExtensionSurfaces.new(sidebar_registry: table)
        }
        |> SidebarWorkflow.open_observatory(nil)
        |> SidebarWorkflow.replace_observatory_data(ObservatoryData.visible(tree, []))

      old_offer =
        StructuredListBuilder.observatory_offer(SidebarWorkflow.observatory(state), table)

      assert old_offer > 0

      assert :ok =
               Sidebar.register(table, {:extension, :temp}, %{
                 id: "ext_temp",
                 display_name: "Temp",
                 priority: 10,
                 visible?: true,
                 focused?: true
               })

      assert :ok = Sidebar.focus_left(table, "ext_temp")
      assert %Sidebar.Entry{id: "ext_temp"} = Sidebar.active_left(table)

      assert :ok = Sidebar.unregister(table, {:extension, :temp}, "ext_temp")
      assert %Sidebar.Entry{id: "observatory"} = Sidebar.active_left(table)

      new_offer =
        StructuredListBuilder.observatory_offer(SidebarWorkflow.observatory(state), table)

      assert new_offer != old_offer

      after_stale_close =
        GuiActionHandler.dispatch(state, {:surface_action, 4, old_offer, "close", 0})

      assert SidebarWorkflow.observatory_visible?(after_stale_close)

      after_stale_inspect =
        GuiActionHandler.dispatch(state, {:surface_action, 4, old_offer, "inspect", 1})

      assert inspection(after_stale_inspect) == nil

      assert :ok =
               Sidebar.register(table, :config, %{
                 id: "ext_temp2",
                 display_name: "Temp 2",
                 priority: 10,
                 visible?: true,
                 focused?: true
               })

      assert :ok = Sidebar.focus_left(table, "ext_temp2")
      assert %Sidebar.Entry{id: "ext_temp2"} = Sidebar.active_left(table)

      assert :ok = Sidebar.set_visible(table, :config, "ext_temp2", false)
      assert %Sidebar.Entry{id: "observatory"} = Sidebar.active_left(table)

      latest_offer =
        StructuredListBuilder.observatory_offer(SidebarWorkflow.observatory(state), table)

      assert latest_offer != new_offer

      after_prior_close =
        GuiActionHandler.dispatch(state, {:surface_action, 4, new_offer, "close", 0})

      assert SidebarWorkflow.observatory_visible?(after_prior_close)

      after_prior_inspect =
        GuiActionHandler.dispatch(state, {:surface_action, 4, new_offer, "inspect", 1})

      assert inspection(after_prior_inspect) == nil

      after_fresh_close =
        GuiActionHandler.dispatch(state, {:surface_action, 4, latest_offer, "close", 0})

      refute SidebarWorkflow.observatory_visible?(after_fresh_close)
    end
  end

  defp base_state do
    %EditorState{
      frontend: %MingaEditor.State.Frontend{port_manager: self()},
      workspace: %SessionState{},
      shell_runtime: Runtime.new(Runtime.default_entry(), %ShellState{})
    }
  end

  defp state_with_tree(pid, process_class) do
    tree = %TreeNode{pid: pid, snapshot: snapshot(process_class), children: [], depth: 0}
    SidebarWorkflow.replace_observatory_data(base_state(), ObservatoryData.visible(tree, []))
  end

  defp inspection(state) do
    state
    |> SidebarWorkflow.observatory()
    |> ObservatoryState.inspection()
  end

  defp snapshot(process_class) do
    %ProcessSnapshot{
      memory: 1,
      message_queue_len: 0,
      reductions: 1,
      current_function: nil,
      registered_name: nil,
      parent_pid: nil,
      child_type: :worker,
      process_class: process_class
    }
  end
end
