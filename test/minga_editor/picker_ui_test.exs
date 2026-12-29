defmodule MingaEditor.PickerUITest do
  @moduledoc "Tests PickerUI picker-state transitions and orchestration."

  use ExUnit.Case, async: true

  alias Minga.Project.Root
  alias Minga.Buffer.Process, as: BufferProcess
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Frontend.Protocol.GUI, as: ProtocolGUI
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.Input.ActMenu, as: ActMenuInput
  alias MingaEditor.PickerUI
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.UI.Picker.Candidate
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.FetchEffect
  alias Minga.Test.ProcessTreeSignal
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Buffers
  alias MingaEditor.Shell.Traditional.ActMenu
  alias MingaEditor.Shell.Traditional.ActMenuWorkflow
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.State.ModalOverlay.Picker, as: PickerPayload
  alias MingaEditor.State.Picker, as: PickerState
  alias MingaEditor.State.Picker.ActivationOffer
  alias MingaEditor.State.Tab
  alias MingaEditor.State.TabBar
  alias MingaEditor.State.Windows
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.UI.Picker
  alias MingaEditor.UI.Picker.FileSource
  alias MingaEditor.UI.Picker.HelpSource
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.Source
  alias MingaEditor.VimState
  alias MingaEditor.Window
  alias MingaEditor.WindowTree
  alias MingaEditor.Session.State, as: SessionState

  defp matching_buffer_picker(buffers) do
    Enum.map(buffers, &%Item{id: {:buffer, &1}, label: Minga.Buffer.content(&1)})
    |> Picker.new(title: "Switch buffer", max_visible: 10)
    |> Picker.filter("be")
  end

  defp picker_state_with_buffers([first_content | rest]) do
    state = state_with_scheduler(first_content)

    buffers =
      Enum.reduce(rest, state.workspace.buffers, fn content, acc ->
        {:ok, pid} = BufferProcess.start_link(content: content)
        Buffers.add_background(acc, pid)
      end)

    state = %{state | workspace: SessionState.set_buffers(state.workspace, buffers)}

    picker_state =
      %PickerState{
        picker: matching_buffer_picker(buffers.list),
        source: MingaEditor.UI.Picker.BufferSource,
        restore: Source.capture_origin(state)
      }
      |> PickerState.begin_query_session()

    ModalWorkflow.open(state, {:picker, PickerPayload.new(picker_state)})
  end

  defp preview_promotion_state do
    {:ok, original_buf} = BufferProcess.start_link(content: "original")
    {:ok, preview_buf} = BufferProcess.start_link(content: "preview")
    win_id = 1
    original_window = Window.new(win_id, original_buf, 24, 80)
    preview_window = Window.show_buffer(original_window, preview_buf)

    original_workspace = %SessionState{
      editing: VimState.new(),
      buffers: %Buffers{active: original_buf, list: [original_buf], active_index: 0},
      windows: %Windows{
        tree: WindowTree.new(win_id),
        map: %{win_id => original_window},
        active: win_id,
        next_id: win_id + 1
      }
    }

    preview_workspace = %{
      original_workspace
      | buffers: %Buffers{active: preview_buf, list: [original_buf, preview_buf], active_index: 1},
        windows: %{original_workspace.windows | map: %{win_id => preview_window}}
    }

    tab = Tab.new_file(1, "original.ex")
    tb = TabBar.new(tab)
    tb = TabBar.update_context(tb, 1, SessionState.to_tab_context(original_workspace))

    picker = Picker.new([%Item{id: "preview", label: "preview.ex"}], title: "Files")

    picker_state = %PickerState{
      picker: picker,
      source: MingaEditor.UI.Picker.FileSource,
      restore: %{
        tab: 1,
        window: win_id,
        buffer: original_buf,
        cursor: Minga.Buffer.cursor_checkpoint(original_buf)
      }
    }

    state = %EditorState{
      frontend: %MingaEditor.State.Frontend{port_manager: self()},
      workspace: preview_workspace,
      shell_runtime:
        Runtime.new(
          Runtime.default_entry(),
          %ShellState{tab_bar: tb, modal: {:picker, PickerPayload.new(picker_state)}}
        )
    }

    {state, original_buf, preview_buf}
  end

  # A live-preview source used to prove that rapid typing through the input
  # path keeps preview/selection working against a large candidate set. Each
  # preview records the previewed item id into editor state so tests can assert
  # the applied result still drives on_select/2.
  defmodule LargePreviewSource do
    @behaviour MingaEditor.UI.Picker.Source

    alias MingaEditor.UI.Picker.Item

    @impl true
    def title, do: "Large preview"

    @impl true
    def candidates(_ctx), do: []

    @impl true
    def on_select(%Item{id: id}, state), do: Map.put(state, :previewed_id, id)

    @impl true
    def on_cancel(state), do: state

    @impl true
    def live_preview?, do: true

    @impl true
    def actions(_item), do: [{"Open", :open}, {"Inspect", :inspect}]

    @impl true
    def on_action(:open, item, state), do: on_select(item, state)
    def on_action(:inspect, item, state), do: on_select(item, state)
  end

  defmodule BlockingAsyncSource do
    @behaviour MingaEditor.UI.Picker.Source

    @impl true
    def title, do: "Blocking async"

    @impl true
    def candidates(_ctx), do: []

    @impl true
    def async?, do: true

    @impl true
    def async_fetch(%{picker_ui: %{context: %{test_pid: test_pid}}}) do
      send(test_pid, {:blocking_picker_started, self()})

      receive do
        :release_blocking_picker -> {:ok, [], %{}}
      end
    end

    @impl true
    def on_select(_item, state), do: state

    @impl true
    def on_cancel(state), do: state
  end

  defmodule NoBulkActionsSource do
    @behaviour MingaEditor.UI.Picker.Source

    alias MingaEditor.UI.Picker.Item

    @impl true
    def title, do: "No bulk actions"

    @impl true
    def candidates(%{picker_ui: %{context: %{items: items}}}) when is_list(items), do: items

    def candidates(_ctx), do: []

    @impl true
    def on_select(%Item{id: id}, state) do
      state
      |> Map.put(:selected_item_id, id)
      |> Map.update(:selection_count, 1, &(&1 + 1))
    end

    @impl true
    def on_cancel(state), do: state

    @impl true
    def actions(_item), do: [{"Open", :open}, {"Delete", :delete}]

    @impl true
    def on_action(:open, %Item{id: id}, state), do: Map.put(state, :action_item_id, id)

    def on_action(:delete, %Item{id: id}, state),
      do: Map.put(state, :action_item_id, {:delete, id})

    def on_action(_action, _item, state), do: state
  end

  defmodule FailingActionSource do
    @behaviour MingaEditor.UI.Picker.Source

    alias MingaEditor.UI.Picker.Item

    @impl true
    def title, do: "Failing action"

    @impl true
    def candidates(_ctx), do: []

    @impl true
    def on_select(_item, state), do: state

    @impl true
    def on_cancel(state), do: state

    @impl true
    def actions(_item), do: [{"Fail", :fail}, {"Inspect", :inspect}]

    @impl true
    def on_action(:fail, %Item{id: id}, %MingaEditor.State{} = state) do
      MingaEditor.Shell.Traditional.NoticeWorkflow.publish(state, "Action failed for #{id}")
    end
  end

  defmodule NoCancelSource do
    @behaviour MingaEditor.UI.Picker.Source

    @impl true
    def title, do: "No cancel"

    @impl true
    def candidates(_ctx), do: [%Item{id: :no_cancel, label: "No cancel"}]

    @impl true
    def on_select(_item, state), do: state
  end

  defp state_with_scheduler(content \\ "") do
    task_supervisor =
      start_supervised!(Supervisor.child_spec({Task.Supervisor, []}, id: make_ref()))

    scheduler =
      start_supervised!(
        Supervisor.child_spec(
          {EffectScheduler, task_supervisor: task_supervisor},
          id: make_ref()
        )
      )

    :ok = EffectScheduler.attach(scheduler, self())

    %{
      TestHelpers.base_state(rendering: :disabled, content: content)
      | effect_scheduler: scheduler
    }
  end

  defp with_project_query(state, query) do
    search = MingaEditor.State.Search.set_project_query(state.workspace.search, query)
    %{state | workspace: SessionState.set_search(state.workspace, search)}
  end

  defp picker_state_for_source(state, source, items) do
    picker = Picker.new(items, title: "Test", max_visible: 10)

    picker_state =
      %PickerState{picker: picker, source: source, restore: Source.capture_origin(state)}
      |> PickerState.begin_query_session()

    ModalWorkflow.open(state, {:picker, PickerPayload.new(picker_state)})
  end

  defp tab_picker_state(source) do
    picker =
      [%Item{id: :first, label: "first"}, %Item{id: :second, label: "second"}]
      |> Picker.new(title: "Test", max_visible: 10)

    state = TestHelpers.base_state(content: "initial")

    picker_state =
      %PickerState{picker: picker, source: source, restore: Source.capture_origin(state)}
      |> PickerState.begin_query_session()

    ModalWorkflow.open(state, {:picker, PickerPayload.new(picker_state)})
  end

  describe "picker cancel" do
    test "Escape closes a picker whose source omits on_cancel/1 without changing editor state" do
      state = TestHelpers.base_state(rendering: :disabled)
      opened = PickerUI.open(state, NoCancelSource)

      canceled = PickerUI.handle_key(opened, 27, 0)

      assert canceled.shell_runtime.state.modal == :none
      assert canceled.workspace == state.workspace
    end
  end

  describe "async picker lifecycle" do
    test "replacing and closing a picker cancel scheduler-owned fetches" do
      state = state_with_scheduler()
      first = PickerUI.open(state, BlockingAsyncSource, %{test_pid: self()})
      assert_receive {:blocking_picker_started, first_worker}
      first_monitor = Process.monitor(first_worker)

      assert PickerUI.open(first, BlockingAsyncSource, %{test_pid: self()}) == first
      closed_first = PickerUI.close(first)
      assert_receive {:DOWN, ^first_monitor, :process, ^first_worker, _reason}

      replacement = PickerUI.open(closed_first, BlockingAsyncSource, %{test_pid: self()})
      assert_receive {:blocking_picker_started, replacement_worker}
      replacement_monitor = Process.monitor(replacement_worker)

      closed = PickerUI.close(replacement)
      assert_receive {:DOWN, ^replacement_monitor, :process, ^replacement_worker, _reason}
      assert closed.shell_runtime.state.modal == :none
      assert EffectScheduler.stats(closed.effect_scheduler).admitted == 0
    end

    test "closing terminalizes a completed candidate before it can be claimed" do
      state = state_with_scheduler()
      opened = PickerUI.open(state, BlockingAsyncSource, %{test_pid: self()})
      assert_receive {:blocking_picker_started, worker}
      send(worker, :release_blocking_picker)

      assert_receive {:effect_result, scheduler,
                      %Outcome{value: {:completed, _result}, request: request} = outcome}

      assert scheduler == opened.effect_scheduler
      closed = PickerUI.close(opened)

      assert EffectScheduler.claim(scheduler, outcome) == {:error, :not_pending}
      assert EffectScheduler.cancel(scheduler, request.id) == {:error, :not_found}
      assert closed.shell_runtime.state.modal == :none
    end
  end

  describe "matching buffer actions" do
    test "closes only the buffers that match, after an explicit action" do
      state = picker_state_with_buffers(["alpha", "beta", "berry"])

      new_state = PickerUI.handle_key(state, ?., MingaEditor.Input.mod_ctrl())

      menu = new_state |> ActMenuWorkflow.current() |> ActMenu.model()
      assert [%{label: "Switch"}] = menu.lead
      choice = Enum.find(menu.rows, &(&1.label == "Close 2 matching buffers"))
      assert choice.destructive?

      pending = GuiActionHandler.dispatch(new_state, {:act_menu_action, menu.id, choice.id})

      assert_receive {:effect_result, scheduler, %Outcome{value: {:completed, _}} = outcome}

      assert :ok = EffectScheduler.claim(scheduler, outcome)
      {new_state, terminal} = MingaEditor.UI.Picker.MatchEffect.apply(pending, outcome)
      :ok = EffectScheduler.finalize(scheduler, terminal)

      assert [remaining] = new_state.workspace.buffers.list
      assert Minga.Buffer.content(remaining) == "alpha"
    end

    test "closing matches keeps edits made after the menu offer and still closes the clean match" do
      state = picker_state_with_buffers(["alpha", "beta", "berry"])
      [alpha, beta, berry] = state.workspace.buffers.list
      exiting = Process.monitor(berry)
      offered = PickerUI.handle_key(state, ?., MingaEditor.Input.mod_ctrl())
      menu = offered |> ActMenuWorkflow.current() |> ActMenu.model()
      choice = Enum.find(menu.rows, &(&1.label == "Close 2 matching buffers"))
      waiting = GuiActionHandler.dispatch(offered, {:act_menu_action, menu.id, choice.id})

      assert_receive {:effect_result, scheduler, %Outcome{value: {:completed, _}} = outcome}

      :ok = Minga.Buffer.insert_text(beta, "unsaved ")
      assert :ok = EffectScheduler.claim(scheduler, outcome)
      {next, terminal} = MingaEditor.UI.Picker.MatchEffect.apply(waiting, outcome)
      :ok = EffectScheduler.finalize(scheduler, terminal)

      assert_receive {:DOWN, ^exiting, :process, ^berry, :normal}

      assert %Outcome{
               value: {:failed, "Could not close 1 matching buffer: save unsaved changes first"}
             } = terminal

      assert next.workspace.buffers.list == [alpha, beta]
      assert Minga.Buffer.content(beta) == "unsaved beta"
    end

    test "Enter selects one matching buffer and does not close any" do
      state = picker_state_with_buffers(["alpha", "beta", "berry"])

      new_state = PickerUI.handle_key(state, 13, 0)

      assert new_state.shell_runtime.state.modal == :none
      assert new_state.workspace.buffers.list == state.workspace.buffers.list
      assert Minga.Buffer.content(new_state.workspace.buffers.active) == "beta"
    end
  end

  describe "Tab" do
    test "completes a file query without activating or advancing the selected item" do
      state = tab_picker_state(FileSource)

      tabbed = PickerUI.handle_key(state, 9, 0)

      {:picker, %{picker_ui: %{picker: picker}}} = tabbed.shell_runtime.state.modal
      assert picker.query == "first"
      assert Picker.selected_item(picker).id == :first
    end

    test "completes an ordinary item and accepts the next edit in a fresh query generation" do
      state = tab_picker_state(NoBulkActionsSource)
      {:picker, %{picker_ui: previous}} = state.shell_runtime.state.modal

      tabbed = PickerUI.handle_key(state, 9, 0)
      {:picker, %{picker_ui: completed}} = tabbed.shell_runtime.state.modal
      assert completed.picker.query == "first"
      refute Map.has_key?(tabbed, :selected_item_id)

      stale = PickerUI.replace_query(tabbed, previous.query_generation, 1, "second")
      assert stale == tabbed

      updated = PickerUI.replace_query(tabbed, completed.query_generation, 1, "second")
      {:picker, %{picker_ui: next}} = updated.shell_runtime.state.modal
      assert Picker.selected_id(next.picker) == :second
    end
  end

  describe "query editing keys" do
    @ctrl 0x02

    defp type_keys(state, keys) do
      Enum.reduce(keys, state, fn
        {cp, mods}, state ->
          PickerUI.handle_key(state, cp, mods)

        text, state ->
          text |> String.to_charlist() |> Enum.reduce(state, &PickerUI.handle_key(&2, &1, 0))
      end)
    end

    defp query(state) do
      {:picker, %{picker_ui: %{picker: picker}}} = state.shell_runtime.state.modal
      picker.query
    end

    test "⌃H, ⌃W and ⌃U edit the query; ⌃A and ⌃E never type their letter" do
      state = tab_picker_state(NoBulkActionsSource)

      assert state |> type_keys(["fir st", {?h, @ctrl}]) |> query() == "fir s"
      assert state |> type_keys(["fir st", {?w, @ctrl}]) |> query() == "fir "
      assert state |> type_keys(["fir st", {?u, @ctrl}]) |> query() == ""
      assert state |> type_keys(["fir", {?a, @ctrl}, {?e, @ctrl}]) |> query() == "fir"
    end

    test "PageDown and PageUp page through the list; the retired ⌃V and ⌥V chords do not" do
      items = for n <- 1..30, do: %Item{id: n, label: "item #{n}"}

      state =
        picker_state_for_source(TestHelpers.base_state(content: "x"), NoBulkActionsSource, items)

      selected = fn state ->
        {:picker, %{picker_ui: %{picker: picker}}} = state.shell_runtime.state.modal
        Picker.selected_id(picker)
      end

      paged = PickerUI.handle_key(state, 57_363, 0)
      assert selected.(paged) != selected.(state)
      assert selected.(PickerUI.handle_key(paged, 57_362, 0)) == selected.(state)

      # NoBulkActionsSource does not show its selection in the window, so ⌃V is unbound here.
      assert selected.(PickerUI.handle_key(state, ?v, @ctrl)) == selected.(state)
      assert selected.(PickerUI.handle_key(state, ?v, 0x04)) == selected.(state)
    end

    test "the act menu takes ⌃J / ⌃K and filtering without changing the parent query" do
      state = tab_picker_state(NoBulkActionsSource)
      menu = PickerUI.handle_key(state, ?., @ctrl)

      initial = menu |> ActMenuWorkflow.current() |> ActMenu.model()
      assert [%{id: id, label: "Open"}] = initial.lead
      assert initial.selected == id

      {:handled, moved} = ActMenuInput.handle_key(menu, ?j, @ctrl)

      assert %{selected: selected, rows: [%{id: selected, label: "Delete"}]} =
               moved |> ActMenuWorkflow.current() |> ActMenu.model()

      {:handled, filtered} = ActMenuInput.handle_key(moved, ?x, 0)
      assert %{query: "x", rows: []} = filtered |> ActMenuWorkflow.current() |> ActMenu.model()
      {:handled, dismissed} = ActMenuInput.handle_key(filtered, 27, 0)
      assert ActMenuWorkflow.current(dismissed) == nil
      assert dismissed.shell_runtime.state.modal == state.shell_runtime.state.modal

      {:handled, ran} = ActMenuInput.handle_key(moved, 13, 0)
      assert ran.shell_runtime.state.modal == :none
    end
  end

  describe "paging by the rows the frontend shows" do
    @page_down 57_363
    @page_up 57_362

    defp paging_state(count \\ 65) do
      items = for n <- 1..count, do: %Item{id: n, label: "item #{n}"}
      picker = Picker.new(items, title: "Test", max_visible: 35)

      picker_state =
        PickerState.begin_query_session(%PickerState{picker: picker, source: NoBulkActionsSource})

      ModalWorkflow.open(
        TestHelpers.base_state(content: "x"),
        {:picker, PickerPayload.new(picker_state)}
      )
    end

    defp shown_generation(state) do
      {:picker, %{picker_ui: picker_ui}} = state.shell_runtime.state.modal
      picker_ui.activation_offer.generation
    end

    defp selected_index(state) do
      {:picker, %{picker_ui: %{picker: picker}}} = state.shell_runtime.state.modal
      picker.selected
    end

    defp report_rows(state, rows),
      do: GuiActionHandler.dispatch(state, {:picker_fit, shown_generation(state), rows})

    defp page(state, key), do: PickerUI.handle_key(state, key, 0)

    test "PageDown and PageUp move by the reported rows, not by the picker's own capacity" do
      state = report_rows(paging_state(), 9)

      down = page(state, @page_down)
      assert selected_index(down) == 9
      assert down |> page(@page_down) |> selected_index() == 18
      assert down |> page(@page_up) |> selected_index() == 0
    end

    test "paging clamps at both ends of the list" do
      state = report_rows(paging_state(12), 9)

      last = state |> page(@page_down) |> page(@page_down)
      assert selected_index(last) == 11
      assert last |> page(@page_up) |> page(@page_up) |> selected_index() == 0
    end

    test "a newer report replaces the page size" do
      state = paging_state() |> report_rows(9) |> report_rows(4)

      assert state |> page(@page_down) |> selected_index() == 4
    end

    test "a page is one row until a frontend reports its rows" do
      state = paging_state()

      assert EditorState.picker_page_rows(state) == 1
      assert state |> page(@page_down) |> selected_index() == 1
      assert state |> page(@page_down) |> page(@page_up) |> selected_index() == 0
    end

    test "a report that names another picker is ignored" do
      state = report_rows(paging_state(), 9)
      stale = GuiActionHandler.dispatch(state, {:picker_fit, shown_generation(state) + 1, 30})

      assert stale == state
      assert stale |> page(@page_down) |> selected_index() == 9
    end

    test "a report with no picker open is ignored" do
      state = TestHelpers.base_state(content: "x")

      assert GuiActionHandler.dispatch(state, {:picker_fit, 7, 9}) == state
    end

    test "the next picker pages by the last reported rows until its own report arrives" do
      first = report_rows(paging_state(), 9)
      second = %{paging_state() | frontend: first.frontend}

      assert shown_generation(second) != shown_generation(first)
      assert second |> page(@page_down) |> selected_index() == 9
      assert second |> report_rows(5) |> page(@page_down) |> selected_index() == 5
    end

    test "a frontend that attaches starts without a report" do
      state = report_rows(paging_state(), 9)

      attached =
        EditorState.accept_frontend_ready(
          state,
          state.frontend.terminal_viewport,
          state.frontend.capabilities,
          0,
          :new_connection
        )

      assert EditorState.picker_page_rows(attached) == 1
    end
  end

  describe "⌃V split" do
    test "is bound only for sources that show the selection in the focused window" do
      state = TestHelpers.base_state(content: "x")

      for {source, split?} <- [
            {MingaEditor.UI.Picker.BufferSource, true},
            {MingaEditor.UI.Picker.BufferAllSource, true},
            {MingaEditor.UI.Picker.FileSource, true},
            {MingaEditor.UI.Picker.ProjectSearchSource, true},
            {MingaEditor.UI.Picker.ThemeSource, false},
            {MingaEditor.UI.Picker.CommandSource, false}
          ] do
        context = PickerUI.picker_keymap_context(state, %PickerState{source: source})
        assert Keyword.fetch!(context, :picker_split) == split?, inspect(source)
      end
    end
  end

  test "Tab completes ordinary picker candidates but is not bound in project search" do
    state = TestHelpers.base_state(content: "x")
    keymap = state.interaction.keymap_server
    file = %PickerState{source: FileSource, picker: Picker.new([])}

    search = %PickerState{
      source: MingaEditor.UI.Picker.ProjectSearchSource,
      picker: Picker.new([])
    }

    assert PickerState.resolve_key(file, {9, 0}, keymap) == {:command, :picker_complete}
    assert PickerState.resolve_key(search, {9, 0}, keymap) == :not_found
    assert {{9, 0}, :picker_complete} in PickerState.single_key_bindings(file, keymap)
    refute {{9, 0}, :picker_complete} in PickerState.single_key_bindings(search, keymap)
  end

  for tool <- ["rg", "grep"] do
    @tag :tmp_dir
    test "editing and canceling project search terminate a quiet #{tool} process", %{tmp_dir: dir} do
      tool = unquote(tool)
      bin = Path.join(dir, "bin")
      File.mkdir!(bin)
      executable = Path.join(bin, tool)
      # Each scan holds its own signal open, so a signal closes only when its scan is dead.
      old_scan = ProcessTreeSignal.open!(dir)
      new_scan = ProcessTreeSignal.open!(dir)

      File.write!(executable, """
      #!/bin/sh
      for arg do
        case "$arg" in
          old-scan) exec 9>'#{old_scan.path}' ;;
          new-scan) exec 9>'#{new_scan.path}' ;;
        esac
      done
      echo ready >&9
      exec /bin/sleep 30
      """)

      File.chmod!(executable, 0o755)

      source = MingaEditor.UI.Picker.ProjectSearchSource
      {:ok, root} = Root.directory(dir)
      state = state_with_scheduler("scratch")

      state =
        PickerUI.open(state, source, %{
          project_query: "old-scan",
          project_root: root,
          search_executable: {unquote(String.to_atom(tool)), executable}
        })

      {:picker, %{picker_ui: first}} = state.shell_runtime.state.modal
      old_scan = ProcessTreeSignal.await_line(old_scan, "ready")

      edited = PickerUI.replace_query(state, first.query_generation, 1, "new-scan")
      new_scan = ProcessTreeSignal.await_line(new_scan, "ready")
      assert ProcessTreeSignal.await_closed(old_scan) == ""

      closed = PickerUI.cancel(edited)
      assert closed.shell_runtime.state.modal == :none
      assert ProcessTreeSignal.await_closed(new_scan) == ""
    end
  end

  describe "source delete action" do
    test "plain d remains query input for a generic picker that exposes delete actions" do
      picker =
        Picker.new([%Item{id: :delete_me, label: "Delete me"}], title: "Delete Action Test")

      picker_state = %PickerState{
        picker: picker,
        source: Minga.Test.DeleteActionPickerSource
      }

      state = %EditorState{
        frontend: %MingaEditor.State.Frontend{port_manager: nil},
        workspace: %SessionState{editing: VimState.new()},
        shell_runtime:
          Runtime.new(
            Runtime.default_entry(),
            %ShellState{modal: {:picker, PickerPayload.new(picker_state)}}
          )
      }

      result = PickerUI.handle_key(state, ?d, 0)
      {:picker, %{picker_ui: picker_ui}} = result.shell_runtime.state.modal

      assert picker_ui.picker.query == "d"
      assert result.shell_runtime.state.notice.message == nil
      assert result.workspace.editing.mode == :normal
    end

    test "the act menu offers a source-declared delete action and runs it" do
      picker =
        Picker.new([%Item{id: :delete_me, label: "Delete me"}], title: "Delete Action Test")

      picker_state =
        %PickerState{picker: picker, source: Minga.Test.DeleteActionPickerSource}
        |> PickerState.begin_query_session()

      state = %EditorState{
        frontend: %MingaEditor.State.Frontend{port_manager: nil},
        workspace: %SessionState{editing: VimState.new()},
        shell_runtime:
          Runtime.new(
            Runtime.default_entry(),
            %ShellState{modal: {:picker, PickerPayload.new(picker_state)}}
          )
      }

      menu = PickerUI.handle_key(state, ?., MingaEditor.Input.mod_ctrl())

      model = menu |> ActMenuWorkflow.current() |> ActMenu.model()

      assert [
               %{id: id, label: "Delete", destructive?: true},
               %{label: "Discard", destructive?: true}
             ] = model.rows

      assert model.selected == nil
      {:handled, untouched} = ActMenuInput.handle_key(menu, 13, 0)
      assert untouched == menu

      result = GuiActionHandler.dispatch(menu, {:act_menu_action, model.id, id})

      assert result.shell_runtime.state.modal == :none
      assert result.shell_runtime.state.notice.message == "Deleted via action"
    end
  end

  describe "per-item actions" do
    test "Enter in a normal picker uses its single selected item" do
      state = TestHelpers.base_state(content: "initial")

      picker_state =
        picker_state_for_source(state, NoBulkActionsSource, [
          %Item{id: :first, label: "first"},
          %Item{id: :second, label: "second"}
        ])

      new_state = PickerUI.handle_key(picker_state, 13, 0)

      assert new_state.shell_runtime.state.modal == :none
      assert Map.get(new_state, :selected_item_id) == :first
    end

    test "⌃. offers ordinary per-item actions and Enter dispatches on_action" do
      state = TestHelpers.base_state(content: "initial")

      picker_state =
        picker_state_for_source(state, NoBulkActionsSource, [
          %Item{id: :first, label: "first"},
          %Item{id: :second, label: "second"}
        ])

      menu_state = PickerUI.handle_key(picker_state, ?., MingaEditor.Input.mod_ctrl())

      model = menu_state |> ActMenuWorkflow.current() |> ActMenu.model()
      assert [%{label: "Open"}] = model.lead
      assert [%{label: "Delete"}] = model.rows

      {:handled, new_state} = ActMenuInput.handle_key(menu_state, 13, 0)

      assert new_state.shell_runtime.state.modal == :none
      assert Map.get(new_state, :action_item_id) == :first
    end

    test "rebuilds candidates, preserves query, and clamps selection" do
      old_items =
        for id <- [:old_one, :old_two, :old_three], do: %Item{id: id, label: "config #{id}"}

      new_items = [%Item{id: :new, label: "config new"}]
      picker = old_items |> Picker.new(title: "Test", max_visible: 10) |> Picker.filter("config")

      picker_state = %PickerState{
        picker: %{picker | selected: 2},
        source: NoBulkActionsSource,
        context: %{items: new_items}
      }

      refreshed =
        TestHelpers.base_state(content: "initial")
        |> ModalWorkflow.open({:picker, PickerPayload.new(picker_state)})
        |> PickerUI.refresh_items()

      {:picker, %{picker_ui: %{picker: refreshed_picker}}} = refreshed.shell_runtime.state.modal

      assert refreshed_picker.items == new_items
      assert Enum.map(refreshed_picker.candidates, & &1.item.id) == [:new]
      assert Enum.map(refreshed_picker.filtered, & &1.id) == [:new]
      assert refreshed_picker.query == "config"
      assert refreshed_picker.selected == 0
    end
  end

  describe "semantic picker activation" do
    test "original activation IDs follow retained items through repeated refreshes" do
      first = %Item{id: {:reference, "Minga.API.content/0"}, label: "Minga.API.content/0"}
      second = %Item{id: {:reference, "Minga.API.content/1"}, label: "Minga.API.content/1"}

      state =
        TestHelpers.base_state(content: "initial")
        |> picker_state_for_source(NoBulkActionsSource, [first, second])

      {:picker, %{picker_ui: %{activation_offer: offer}}} = state.shell_runtime.state.modal

      assert [{first_id, 0, ^first}, {second_id, 1, ^second}] =
               ActivationOffer.offered_items(offer)

      updated_second = %{second | description: "Updated Help description"}

      refreshes = [{[updated_second, first], 1, 0}, {[first, updated_second], 0, 1}]

      Enum.reduce(refreshes, state, fn {items, first_index, second_index}, state ->
        refreshed =
          state
          |> PickerUI.update_picker(&PickerState.put_context(&1, %{items: items}))
          |> PickerUI.refresh_items()

        {:picker, %{picker_ui: %{activation_offer: updated}}} =
          refreshed.shell_runtime.state.modal

        assert {:ok, ^first_index, ^first} =
                 ActivationOffer.resolve_item(updated, offer.generation, first_id)

        assert {:ok, ^second_index, ^updated_second} =
                 ActivationOffer.resolve_item(updated, offer.generation, second_id)

        refreshed
      end)
    end

    test "clicking either Help arity opens the same read-only reference page" do
      items =
        for id <- ["Minga.Config.command/3", "Minga.API.content/0", "Minga.API.content/1"] do
          %Item{id: {:reference, id}, label: id}
        end

      state =
        TestHelpers.base_state(content: "initial")
        |> picker_state_for_source(HelpSource, items)

      assert {:picker, %{picker_ui: %{picker: %{selected: 0}, activation_offer: offer}}} =
               state.shell_runtime.state.modal

      assert [
               {_, 0, %Item{id: {:reference, "Minga.Config.command/3"}}},
               {first, 1, %Item{id: {:reference, "Minga.API.content/0"}}},
               {second, 2, %Item{id: {:reference, "Minga.API.content/1"}}}
             ] = ActivationOffer.offered_items(offer)

      assert first != second

      pages =
        for id <- [first, second] do
          selected =
            GuiActionHandler.dispatch(state, {:picker_item_activate, offer.generation, id})

          assert selected.shell_runtime.state.modal == :none
          assert %Buffers{active: help, help: help} = selected.workspace.buffers
          on_exit(fn -> DynamicSupervisor.terminate_child(Minga.Buffer.Supervisor, help) end)
          assert Minga.Buffer.read_only?(help)
          Minga.Buffer.content(help)
        end

      assert [page, page] = pages
      assert page =~ "# Minga.API.content/1"
      assert page =~ "{:ok, text}"
      assert page =~ "{:error, :no_buffer}"
    end

    test "command palette dispatch executes the exact nonselected command" do
      first = %Item{id: :new_tab, label: "New tab"}
      second = %Item{id: :split_vertical, label: "Split window vertically"}
      picker = Picker.new([first, second], title: "Commands")

      picker_state =
        %PickerState{
          picker: picker,
          source: MingaEditor.UI.Picker.CommandSource
        }
        |> PickerState.begin_query_session()

      state =
        TestHelpers.base_state(content: "initial")
        |> ModalWorkflow.open({:picker, PickerPayload.new(picker_state)})

      assert WindowTree.count(state.workspace.windows.tree) == 1
      generation = picker_state.activation_offer.generation
      result = GuiActionHandler.dispatch(state, {:picker_item_activate, generation, 2})

      assert result.shell_runtime.state.modal == :none
      assert WindowTree.count(result.workspace.windows.tree) == 2
    end

    test "GUI dispatch activates the exact nonselected offered item once" do
      first = %Item{id: :first, label: "first"}
      second = %Item{id: :second, label: "second"}
      picker = Picker.new([first, second], title: "Test")

      picker_state =
        %PickerState{picker: picker, source: NoBulkActionsSource}
        |> PickerState.begin_query_session()

      state =
        TestHelpers.base_state(content: "initial")
        |> ModalWorkflow.open({:picker, PickerPayload.new(picker_state)})

      generation = picker_state.activation_offer.generation
      result = GuiActionHandler.dispatch(state, {:picker_item_activate, generation, 2})

      assert result.shell_runtime.state.modal == :none
      assert Map.get(result, :selected_item_id) == :second
      assert Map.get(result, :selection_count) == 1

      repeated = GuiActionHandler.dispatch(result, {:picker_item_activate, generation, 2})

      assert Map.get(repeated, :selected_item_id) == :second
      assert Map.get(repeated, :selection_count) == 1

      assert repeated.shell_runtime.state.notice == result.shell_runtime.state.notice

      assert repeated.render.render_correlation.keyframe_pending?
    end

    test "stale-generation item activation remains visible and preserves the current query" do
      picker =
        Picker.new([%Item{id: :first, label: "first"}], title: "Test") |> Picker.filter("f")

      picker_state =
        %PickerState{picker: picker, source: NoBulkActionsSource}
        |> PickerState.begin_query_session()

      state =
        TestHelpers.base_state(content: "initial")
        |> ModalWorkflow.open({:picker, PickerPayload.new(picker_state)})

      generation = picker_state.activation_offer.generation
      result = GuiActionHandler.dispatch(state, {:picker_item_activate, generation + 1, 1})

      assert {:picker, %{picker_ui: %{picker: current}}} = result.shell_runtime.state.modal
      assert current.query == "f"
      assert result.shell_runtime.state.notice == state.shell_runtime.state.notice
      assert result.render.render_correlation.keyframe_pending?
      refute Map.has_key?(result, :selected_item_id)
    end

    test "pointer dismissal closes only the offered picker without selecting a row" do
      picker = Picker.new([%Item{id: :first, label: "first"}], title: "Test")

      picker_state =
        %PickerState{picker: picker, source: NoBulkActionsSource}
        |> PickerState.begin_query_session()

      state =
        TestHelpers.base_state(content: "initial")
        |> ModalWorkflow.open({:picker, PickerPayload.new(picker_state)})

      generation = picker_state.activation_offer.generation
      action = Minga.Protocol.Opcodes.gui_action_semantic_item_activate()
      stale_generation = generation + 1

      assert {:ok, stale} =
               ProtocolGUI.decode_gui_action(action, <<2, 3, stale_generation::32, 0::16>>)

      assert GuiActionHandler.dispatch(state, stale).shell_runtime.state.modal ==
               state.shell_runtime.state.modal

      assert {:ok, malformed} =
               ProtocolGUI.decode_gui_action(action, <<2, 3, generation::32, 4::16, 1::32>>)

      assert GuiActionHandler.dispatch(state, malformed).shell_runtime.state.modal ==
               state.shell_runtime.state.modal

      assert {:ok, dismiss} =
               ProtocolGUI.decode_gui_action(action, <<2, 3, generation::32, 0::16>>)

      dismissed = GuiActionHandler.dispatch(state, dismiss)
      assert dismissed.shell_runtime.state.modal == :none
      refute Map.has_key?(dismissed, :selected_item_id)
    end

    test "secondary activation of a painted row is ignored after picker dismissal" do
      state = tab_picker_state(NoBulkActionsSource)
      {:picker, %{picker_ui: live_picker}} = state.shell_runtime.state.modal
      generation = live_picker.activation_offer.generation
      [{id, _, _} | _] = live_picker.activation_offer.items
      closed = PickerUI.close(state)

      assert GuiActionHandler.dispatch(closed, {:act_menu_target, {:picker, generation, id}}) ==
               closed
    end

    test "GUI dispatch activates the exact action captured when the menu opened" do
      item = %Item{id: :first, label: "first"}
      picker = Picker.new([item], title: "Test")

      picker_state =
        %PickerState{picker: picker, source: NoBulkActionsSource}
        |> PickerState.begin_query_session()

      state =
        TestHelpers.base_state(content: "initial")
        |> ModalWorkflow.open({:picker, PickerPayload.new(picker_state)})
        |> PickerUI.handle_key(?., MingaEditor.Input.mod_ctrl())

      model = state |> ActMenuWorkflow.current() |> ActMenu.model()
      [%{id: delete_id, label: "Delete"}] = model.rows
      result = GuiActionHandler.dispatch(state, {:act_menu_action, model.id, delete_id})

      assert result.shell_runtime.state.modal == :none
      assert Map.get(result, :action_item_id) == {:delete, :first}
    end

    test "action activation retains the item captured when the menu opened" do
      first = %Item{id: :first, label: "first"}
      second = %Item{id: :second, label: "second"}
      picker = Picker.new([first, second], title: "Test")

      state =
        TestHelpers.base_state(content: "initial")
        |> ModalWorkflow.open(
          {:picker,
           PickerPayload.new(
             %PickerState{picker: picker, source: NoBulkActionsSource}
             |> PickerState.begin_query_session()
           )}
        )
        |> PickerUI.handle_key(?., MingaEditor.Input.mod_ctrl())
        |> PickerUI.update_picker(fn picker_state ->
          PickerState.update_picker(picker_state, Picker.select_index(picker_state.picker, 1))
        end)

      model = state |> ActMenuWorkflow.current() |> ActMenu.model()
      [%{id: delete_id, label: "Delete"}] = model.rows
      result = GuiActionHandler.dispatch(state, {:act_menu_action, model.id, delete_id})

      assert result.shell_runtime.state.modal == :none
      assert Map.get(result, :action_item_id) == {:delete, :first}
    end

    test "default action selects the captured item after offered rows move" do
      first = %Item{id: :first, label: "first"}
      second = %Item{id: :second, label: "second"}
      picker = Picker.new([first, second], title: "Test")

      picker_state =
        %PickerState{picker: picker, source: LargePreviewSource}
        |> PickerState.begin_query_session()

      state =
        TestHelpers.base_state(content: "initial")
        |> ModalWorkflow.open({:picker, PickerPayload.new(picker_state)})
        |> PickerUI.handle_key(?., MingaEditor.Input.mod_ctrl())
        |> PickerUI.update_picker(fn ps ->
          picker = ps.picker |> Picker.replace_items([second, first]) |> Picker.select_index(0)
          PickerState.update_picker(ps, picker)
        end)

      model = state |> ActMenuWorkflow.current() |> ActMenu.model()
      [%{id: choose_id, label: "Open"}] = model.lead
      result = GuiActionHandler.dispatch(state, {:act_menu_action, model.id, choose_id})

      assert result.shell_runtime.state.modal == :none
      assert Map.get(result, :previewed_id) == :first
    end

    test "an action rejects a refreshed item whose activation ID survived" do
      item = %Item{id: :first, label: "first", meta: %{revision: 1}}

      picker_state =
        %PickerState{picker: Picker.new([item]), source: NoBulkActionsSource}
        |> PickerState.begin_query_session()

      state =
        TestHelpers.base_state(content: "initial")
        |> ModalWorkflow.open({:picker, PickerPayload.new(picker_state)})
        |> PickerUI.handle_key(?., MingaEditor.Input.mod_ctrl())

      model = state |> ActMenuWorkflow.current() |> ActMenu.model()
      [%{id: delete_id, label: "Delete"}] = model.rows

      updated =
        PickerUI.update_picker(state, fn ps ->
          picker = Picker.replace_items(ps.picker, [%{item | meta: %{revision: 2}}])
          PickerState.update_picker(ps, picker)
        end)

      result = GuiActionHandler.dispatch(updated, {:act_menu_action, model.id, delete_id})

      assert {:picker, _} = result.shell_runtime.state.modal

      assert result.shell_runtime.state.notice.message ==
               "The target changed. Open the act menu again."

      refute Map.has_key?(result, :action_item_id)
    end

    test "action activation preserves the source's existing visible failure behavior" do
      item = %Item{id: :first, label: "first"}
      picker = Picker.new([item], title: "Test")

      state =
        TestHelpers.base_state(content: "initial")
        |> ModalWorkflow.open(
          {:picker,
           PickerPayload.new(
             %PickerState{picker: picker, source: FailingActionSource}
             |> PickerState.begin_query_session()
           )}
        )
        |> PickerUI.handle_key(?., MingaEditor.Input.mod_ctrl())

      model = state |> ActMenuWorkflow.current() |> ActMenu.model()
      [%{id: action_id}] = model.lead
      result = GuiActionHandler.dispatch(state, {:act_menu_action, model.id, action_id})

      assert result.shell_runtime.state.modal == :none
      assert result.shell_runtime.state.notice.message == "Action failed for first"
    end
  end

  describe "picker conflict preemption" do
    test "preempting a loading picker with a conflict restores origin and cancels pending preview work" do
      alias MingaEditor.State.ModalOverlay.Conflict, as: ConflictPayload

      {base_preview, original_buf, _preview_buf} = preview_promotion_state()
      scheduled = state_with_scheduler()

      loading_picker =
        %{base_preview | effect_scheduler: scheduled.effect_scheduler}
        |> with_project_query("needle")
        |> PickerUI.handle_key(?#, 0)

      assert EffectScheduler.active?(loading_picker.effect_scheduler, FetchEffect)

      preempted_async =
        ModalWorkflow.open(
          loading_picker,
          {:conflict, ConflictPayload.new(original_buf, "/tmp/preempted.ex")}
        )

      assert {:conflict, _} = preempted_async.shell_runtime.state.modal
      assert preempted_async.workspace.buffers.active == original_buf
      refute EffectScheduler.active?(preempted_async.effect_scheduler, FetchEffect)
    end
  end

  describe "picker source switching" do
    test "backspace through a mode prefix restores the original source and prompt" do
      {state, _original_buf, _preview_buf} = preview_promotion_state()

      switched_state = PickerUI.handle_key(state, ?>, 0)
      {:picker, %{picker_ui: switched_pui}} = switched_state.shell_runtime.state.modal
      assert switched_pui.source == MingaEditor.UI.Picker.CommandSource

      assert switched_pui.source_switch ==
               {:switched, MingaEditor.UI.Picker.FileSource, ">"}

      reverted_state = PickerUI.handle_key(switched_state, 127, 0)
      {:picker, %{picker_ui: reverted_pui}} = reverted_state.shell_runtime.state.modal
      assert reverted_pui.source == MingaEditor.UI.Picker.FileSource
      assert reverted_pui.source_switch == :original
    end

    test "hash mode switches from file to project search through async loading" do
      {state, original_buf, _preview_buf} = preview_promotion_state()
      scheduled = state_with_scheduler()

      state =
        %{state | effect_scheduler: scheduled.effect_scheduler} |> with_project_query("needle")

      switched_state = PickerUI.handle_key(state, ?#, 0)
      {:picker, %{picker_ui: switched_pui}} = switched_state.shell_runtime.state.modal

      assert switched_pui.source == MingaEditor.UI.Picker.ProjectSearchSource

      assert switched_pui.source_switch ==
               {:switched, MingaEditor.UI.Picker.FileSource, "#"}

      assert switched_pui.restore.buffer == original_buf
      assert switched_pui.load_status == :loading
      assert is_reference(switched_pui.fetch_revision)
      assert switched_pui.picker.items == []
      assert EffectScheduler.active?(switched_state.effect_scheduler, FetchEffect)
    end

    test "backspace from hash mode restores file and makes old project search results stale" do
      {state, original_buf, _preview_buf} = preview_promotion_state()
      scheduled = state_with_scheduler()

      state =
        %{state | effect_scheduler: scheduled.effect_scheduler} |> with_project_query("needle")

      switched_state = PickerUI.handle_key(state, ?#, 0)
      {:picker, %{picker_ui: switched_pui}} = switched_state.shell_runtime.state.modal
      old_revision = switched_pui.fetch_revision

      reverted_state = PickerUI.handle_key(switched_state, 127, 0)
      {:picker, %{picker_ui: reverted_pui}} = reverted_state.shell_runtime.state.modal
      assert reverted_pui.source == MingaEditor.UI.Picker.FileSource
      assert reverted_pui.source_switch == :original
      assert reverted_pui.restore.buffer == original_buf
      refute PickerState.current_fetch?(reverted_pui, old_revision)

      sentinel_items = [%Item{id: :sentinel, label: "sentinel"}]

      stale_outcome =
        MingaEditor.UI.Picker.ProjectSearchSource
        |> FetchEffect.request(nil, Context.from_editor_state(switched_state), old_revision)
        |> Outcome.completed({:ok, sentinel_items, Candidate.from_items(sentinel_items), %{}})

      assert {^reverted_state, %Outcome{value: {:stale, _reason}}} =
               FetchEffect.apply(reverted_state, stale_outcome)

      {:picker, %{picker_ui: reverted_pui}} = reverted_state.shell_runtime.state.modal
      refute Enum.any?(reverted_pui.picker.items, &(&1.id == :sentinel))
    end

    test "typing fix in git log stays in the fuzzy query" do
      {state, _original_buf, _preview_buf} = preview_promotion_state()
      state = PickerUI.close(state)

      source = :"Elixir.MingaEditor.PickerUITest.GitLogSource"
      picker = Picker.new([%Item{id: "abc123", label: "abc123"}], title: "Git Log")
      picker_state = %PickerState{picker: picker, source: source}
      state = ModalWorkflow.open(state, {:picker, PickerPayload.new(picker_state)})

      state = Enum.reduce(~c"fix", state, fn cp, acc -> PickerUI.handle_key(acc, cp, 0) end)
      {:picker, %{picker_ui: pui}} = state.shell_runtime.state.modal

      assert pui.source == source
      assert pui.picker.query == "fix"
    end
  end

  describe "native full-query edits" do
    test "accepts the complete query and ignores stale generations and sequences" do
      {state, _original_buf, _preview_buf} = preview_promotion_state()

      accepted = PickerUI.replace_query(state, 0, 1, "missing")
      {:picker, %{picker_ui: accepted_picker}} = accepted.shell_runtime.state.modal

      assert accepted_picker.picker.query == "missing"
      assert accepted_picker.acknowledged_query_edit_seq == 1

      stale_sequence = PickerUI.replace_query(accepted, 0, 1, "newer")
      stale_generation = PickerUI.replace_query(accepted, 1, 2, "newer")

      assert stale_sequence == accepted
      assert stale_generation == accepted
    end

    test "preserves source-prefix switching and acknowledges the native edit" do
      {state, _original_buf, _preview_buf} = preview_promotion_state()

      switched = PickerUI.replace_query(state, 0, 1, ">")
      {:picker, %{picker_ui: picker_ui}} = switched.shell_runtime.state.modal

      assert picker_ui.source == MingaEditor.UI.Picker.CommandSource

      assert picker_ui.source_switch ==
               {:switched, MingaEditor.UI.Picker.FileSource, ">"}

      assert picker_ui.picker.query == ""
      assert picker_ui.acknowledged_query_edit_seq == 1
    end

    test "native hash query switches to project search and keeps the pasted query loading" do
      {state, _original_buf, _preview_buf} = preview_promotion_state()
      scheduled = state_with_scheduler()
      state = %{state | effect_scheduler: scheduled.effect_scheduler}
      {:picker, %{picker_ui: initial_pui}} = state.shell_runtime.state.modal

      switched = PickerUI.replace_query(state, initial_pui.query_generation, 1, "#needle")
      {:picker, %{picker_ui: picker_ui}} = switched.shell_runtime.state.modal

      assert picker_ui.source == MingaEditor.UI.Picker.ProjectSearchSource

      assert picker_ui.source_switch ==
               {:switched, MingaEditor.UI.Picker.FileSource, "#"}

      assert picker_ui.picker.query == "needle"
      assert picker_ui.acknowledged_query_edit_seq == 1
      assert picker_ui.load_status == :loading
      assert is_reference(picker_ui.fetch_revision)
    end

    test "applies text pasted after a source prefix to the switched picker" do
      {state, _original_buf, _preview_buf} = preview_promotion_state()

      switched =
        GuiActionHandler.dispatch(state, {:picker_query_changed, 0, 1, ">open"})

      {:picker, %{picker_ui: picker_ui}} = switched.shell_runtime.state.modal

      assert picker_ui.source == MingaEditor.UI.Picker.CommandSource

      assert picker_ui.source_switch ==
               {:switched, MingaEditor.UI.Picker.FileSource, ">"}

      assert picker_ui.picker.query == "open"
      assert picker_ui.acknowledged_query_edit_seq == 1
    end

    test "normalizes queued native edits that still include the acknowledged source prefix" do
      {state, _original_buf, _preview_buf} = preview_promotion_state()

      switched = PickerUI.replace_query(state, 0, 1, ">")
      queued = PickerUI.replace_query(switched, 0, 2, ">save")
      {:picker, %{picker_ui: picker_ui}} = queued.shell_runtime.state.modal

      assert picker_ui.source == MingaEditor.UI.Picker.CommandSource
      assert picker_ui.picker.query == "save"
      assert picker_ui.acknowledged_query_edit_seq == 2
    end
  end

  describe "rapid typing against a large candidate set" do
    # Upper bound on results the picker retains per refilter. Mirrors the
    # @result_limit in MingaEditor.UI.Picker; the filtered list must never
    # exceed this no matter how many candidates match, so each keystroke does a
    # fixed amount of result-building work rather than materializing every match.
    @result_limit 200

    defp large_picker_state(source, item_count) do
      state = TestHelpers.base_state(content: "initial")

      items = for i <- 1..item_count, do: %Item{id: i, label: "config_module_#{i}.ex"}
      picker = Picker.new(items, title: source.title(), max_visible: 10)

      picker_state = %PickerState{
        picker: picker,
        source: source,
        restore: Source.capture_origin(state)
      }

      ModalWorkflow.open(state, {:picker, PickerPayload.new(picker_state)})
    end

    defp type_string(state, string) do
      string
      |> String.to_charlist()
      |> Enum.reduce(state, fn cp, acc -> PickerUI.handle_key(acc, cp, 0) end)
    end

    test "each keystroke keeps the filtered set bounded to the result limit" do
      state = large_picker_state(NoBulkActionsSource, 10_000)

      # Type a query character-by-character through the real input path. Every
      # intermediate query matches all 10k candidates, but the picker must keep
      # only the bounded top-K so per-keystroke work is fixed, not O(n).
      final =
        Enum.reduce(["c", "co", "con", "conf", "config"], state, fn query, _acc ->
          typed = type_string(state, query)
          {:picker, %{picker_ui: %{picker: picker}}} = typed.shell_runtime.state.modal

          assert picker.query == query
          assert Picker.count(picker) == @result_limit
          assert Picker.total(picker) == 10_000
          typed
        end)

      {:picker, %{picker_ui: %{picker: picker}}} = final.shell_runtime.state.modal
      assert Picker.count(picker) == @result_limit
    end

    test "filtered result for a huge set matches the bounded prefix of the full match order" do
      # The input path against 10k candidates must yield exactly the bounded
      # top-K, identical to filtering directly. This guards against the input
      # path quietly diverging from Picker.refilter (e.g. an unbounded code path
      # sneaking back in).
      typed = type_string(large_picker_state(NoBulkActionsSource, 10_000), "config")
      {:picker, %{picker_ui: %{picker: picker}}} = typed.shell_runtime.state.modal

      reference =
        for(i <- 1..10_000, do: %Item{id: i, label: "config_module_#{i}.ex"})
        |> Picker.new()
        |> Picker.filter("config")

      assert Enum.map(picker.filtered, & &1.id) == Enum.map(reference.filtered, & &1.id)
    end

    test "input path stays bounded regardless of candidate-set size" do
      # The work per keystroke is bounded by the result limit, not the candidate
      # count: a 50k set produces the same number of retained results as a 1k
      # set for an all-matching query, so typing cost does not scale with size.
      small = type_string(large_picker_state(NoBulkActionsSource, 1_000), "config")
      large = type_string(large_picker_state(NoBulkActionsSource, 50_000), "config")

      {:picker, %{picker_ui: %{picker: small_picker}}} = small.shell_runtime.state.modal
      {:picker, %{picker_ui: %{picker: large_picker}}} = large.shell_runtime.state.modal

      assert Picker.count(small_picker) == @result_limit
      assert Picker.count(large_picker) == @result_limit
    end

    test "rapid typing through the input path returns promptly for a large set" do
      # Coarse catastrophe guard, not a tight latency SLA (that would be flaky on
      # a shared runner). A full per-keystroke scan-and-sort plus per-candidate
      # match-position computation over 20k candidates would blow well past this
      # ceiling; bounded top-K stays far under it. Measures the whole 6-keystroke
      # input path, then asserts a generous per-keystroke ceiling.
      state = large_picker_state(NoBulkActionsSource, 20_000)
      keystrokes = String.to_charlist("config")

      {micros, final} =
        :timer.tc(fn ->
          Enum.reduce(keystrokes, state, fn cp, acc -> PickerUI.handle_key(acc, cp, 0) end)
        end)

      {:picker, %{picker_ui: %{picker: picker}}} = final.shell_runtime.state.modal
      assert picker.query == "config"
      assert Picker.count(picker) == @result_limit

      per_keystroke_ms = micros / Enum.count(keystrokes) / 1_000

      assert per_keystroke_ms < 250,
             "per-keystroke input path took #{Float.round(per_keystroke_ms, 2)}ms against 20k candidates; expected bounded top-K to stay well under the 250ms catastrophe ceiling"
    end

    test "live preview still runs on_select for the applied result while typing a large set" do
      state = large_picker_state(LargePreviewSource, 10_000)

      typed = type_string(state, "config_module_1.ex")
      {:picker, %{picker_ui: %{picker: picker}}} = typed.shell_runtime.state.modal

      # Selection landed on a real match and preview applied on_select for it.
      assert Picker.selected_item(picker) != nil
      assert Map.get(typed, :previewed_id) == Picker.selected_id(picker)
    end

    test "mode switching is preserved when the first keystroke is a prefix in a large set" do
      # Behavior preservation: typing the command prefix `>` as the first char in
      # a switchable source still swaps sources even with a huge candidate list,
      # rather than being swallowed into a query refilter.
      state = large_file_picker_state(50_000)

      switched = PickerUI.handle_key(state, ?>, 0)
      {:picker, %{picker_ui: pui}} = switched.shell_runtime.state.modal

      assert pui.source == MingaEditor.UI.Picker.CommandSource
      assert pui.source_switch == {:switched, MingaEditor.UI.Picker.FileSource, ">"}
    end

    defp large_file_picker_state(item_count) do
      state = TestHelpers.base_state(content: "initial")

      items = for i <- 1..item_count, do: %Item{id: "file_#{i}.ex", label: "file_#{i}.ex"}
      picker = Picker.new(items, title: "Files", max_visible: 10)

      picker_state = %PickerState{
        picker: picker,
        source: MingaEditor.UI.Picker.FileSource,
        restore: Source.capture_origin(state)
      }

      ModalWorkflow.open(state, {:picker, PickerPayload.new(picker_state)})
    end
  end

  defmodule RejectOnSelectSource do
    @behaviour MingaEditor.UI.Picker.Source

    @impl true
    def title, do: "Models"

    @impl true
    def candidates(_ctx), do: []

    @impl true
    def on_select(_item, _state), do: flunk("disabled item must not call on_select/2")

    @impl true
    def on_cancel(state), do: state
  end

  describe "disabled items" do
    test "Enter via PickerUI and left-click via Input.Picker reject disabled items without closing or calling on_select" do
      state = TestHelpers.base_state(content: "initial")

      disabled = %Item{
        id: :offline_model,
        label: "Offline Model",
        disabled: true
      }

      picker = Picker.new([disabled], title: "Models", max_visible: 10)

      picker_state = %PickerState{
        picker: picker,
        source: RejectOnSelectSource,
        layout: :bottom,
        restore: Source.capture_origin(state)
      }

      opened = ModalWorkflow.open(state, {:picker, PickerPayload.new(picker_state)})

      after_enter = PickerUI.handle_key(opened, ?\r, 0)

      assert {:picker, %{picker_ui: %{picker: %{selected: 0}}}} =
               after_enter.shell_runtime.state.modal

      node = MingaEditor.FocusTree.Node.new(:picker, {0, 0, 80, 24})
      row = opened.frontend.terminal_viewport.rows - 2

      assert {:handled, after_click} =
               MingaEditor.Input.Picker.handle_mouse_at_node(
                 opened,
                 node,
                 row,
                 1,
                 :left,
                 0,
                 :press,
                 1
               )

      assert {:picker, %{picker_ui: %{picker: %{selected: 0}}}} =
               after_click.shell_runtime.state.modal
    end
  end
end
