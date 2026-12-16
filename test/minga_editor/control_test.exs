defmodule MingaEditor.ControlTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias MingaEditor.Control
  alias MingaEditor.Control.Command
  alias MingaEditor.Control.Inspect
  alias MingaEditor.Control.Navigate
  alias MingaEditor.PickerUI
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State.Tab
  alias MingaEditor.State.Tab.Context
  alias MingaEditor.State.TabBar
  alias MingaEditor.State.Windows
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.Window

  import MingaEditor.RenderPipeline.TestHelpers

  defmodule TestChoiceSource do
    @behaviour MingaEditor.UI.Picker.Source

    @impl true
    def title, do: "Control choices"

    @impl true
    def candidates(_context) do
      Enum.map(1..30, fn id -> %Item{id: id, label: "Item #{id}"} end)
    end

    @impl true
    def on_select(_item, state), do: state
  end

  setup do
    state = base_state(content: "alpha\nbeta\ngamma") |> install_tab_bar()
    %{scope_id: "control-scope-1", state: state}
  end

  test "Inspect.inspect/4 returns frontend-agnostic bounded snapshot without NativeIPC envelope keys",
       %{scope_id: scope_id, state: state} do
    assert {:ok, inspection} = Inspect.inspect(state, scope_id)
    refute Map.has_key?(inspection, "app_instance_id")
    refute Map.has_key?(inspection, "core_instance_id")
    refute Map.has_key?(inspection, "type")
    refute Map.has_key?(inspection, "version")

    assert inspection["authoritative"]["active_tab_id"] == 1
    assert inspection["authoritative"]["active_pane_id"] == 1
    assert [tab] = inspection["authoritative"]["tabs"]
    assert [pane] = tab["panes"]
    assert pane["buffer"]["cursor"] == %{"line" => 1, "column" => 0}
    assert pane["viewport"]["start_line"] == 1
    assert inspection["presented"]["status"] == "committed_not_native_observed"

    assert {:error, :invalid_inspect_request} = Inspect.inspect(state, scope_id, nil, 0)

    assert {:error, :invalid_continuation} =
             Inspect.inspect(state, scope_id, "not-valid-base64", 10)
  end

  test "Navigate.apply/3 supports select_tab, focus_pane, goto_location, and picker activation",
       %{
         scope_id: scope_id,
         state: state
       } do
    buffer = state.workspace.buffers.active

    windows =
      Windows.new(nil, 1, 3, %{
        1 => Window.new(1, buffer, 24, 80, {0, 0}),
        2 => Window.new(2, buffer, 24, 80, {1, 0})
      })

    workspace = SessionState.set_windows(state.workspace, windows)
    tab_bar = current_tab_bar(state) |> TabBar.update_context(1, Context.snapshot(workspace))
    {tab_bar, tab2} = TabBar.insert(tab_bar, :file, "two.ex")
    tab_bar = TabBar.update_context(tab_bar, tab2.id, Context.snapshot(workspace))
    state = %{state | workspace: workspace} |> install_tab_bar(tab_bar)

    assert {:ok, inspection} = Inspect.inspect(state, scope_id)
    [tab1_info, tab2_info] = inspection["authoritative"]["tabs"]
    pane2_info = Enum.find(tab1_info["panes"], &(&1["id"] == 2))

    select_cmd = %Command{
      kind: :select_tab,
      tab_id: tab2_info["id"],
      target_token: String.to_integer(tab2_info["target_token"])
    }

    assert {:ok, selected, :editor_visible_focused} = Navigate.apply(state, scope_id, select_cmd)
    assert current_tab_bar(selected).active_id == tab2_info["id"]

    bad_select = %{select_cmd | target_token: 0}
    assert {:error, :target_replaced} = Navigate.apply(state, scope_id, bad_select)

    missing_tab = %{select_cmd | tab_id: 999}
    assert {:error, :tab_not_found} = Navigate.apply(state, scope_id, missing_tab)

    focus_cmd = %Command{
      kind: :focus_pane,
      tab_id: tab1_info["id"],
      pane_id: pane2_info["id"],
      target_token: String.to_integer(pane2_info["target_token"])
    }

    assert {:ok, focused, :editor_visible_focused} = Navigate.apply(state, scope_id, focus_cmd)
    assert focused.workspace.windows.active == 2

    goto_cmd = %Command{
      kind: :goto_location,
      tab_id: tab1_info["id"],
      pane_id: pane2_info["id"],
      target_token: String.to_integer(pane2_info["target_token"]),
      buffer_id: String.to_integer(pane2_info["buffer"]["id"]),
      buffer_revision: pane2_info["buffer"]["revision"],
      buffer_sequence: pane2_info["buffer"]["sequence"],
      line: 2,
      column: 2
    }

    assert {:ok, _moved, :editor_visible_focused} = Navigate.apply(state, scope_id, goto_cmd)
    assert Buffer.cursor(buffer) == {1, 2}

    # Edit+undo that aliases Buffer.version back to buffer_revision must be rejected by sequence.
    assert :ok = Buffer.insert_text(buffer, "!")
    assert :ok = Buffer.undo(buffer)
    assert Buffer.version(buffer) == goto_cmd.buffer_revision
    assert {:error, :stale_revision} = Navigate.apply(state, scope_id, goto_cmd)

    # Same edit+undo must also invalidate paginated inspection continuations when cursor matches.
    tab_bar_before =
      Enum.reduce(3..10, tab_bar, fn id, acc ->
        {next_tabs, _tab} = TabBar.insert(acc, :file, "t#{id}.ex")
        next_tabs
      end)

    paged_state = install_tab_bar(state, tab_bar_before)
    cursor_before = Buffer.cursor(buffer)
    version_before = Buffer.version(buffer)
    assert {:ok, paged} = Inspect.inspect(paged_state, scope_id)
    continuation = paged["continuations"]["tabs"]
    assert is_binary(continuation)

    :ok = Buffer.insert_text(buffer, "!")
    :ok = Buffer.undo(buffer)
    assert Buffer.version(buffer) == version_before
    assert Buffer.cursor(buffer) == cursor_before
    assert {:error, :stale_continuation} = Inspect.inspect(paged_state, scope_id, continuation)

    stale_goto = %{goto_cmd | buffer_revision: goto_cmd.buffer_revision + 99}
    completing_timer = :erlang.start_timer(60_000, self(), :completion_debounce)

    completing_trigger = %MingaEditor.CompletionTrigger{
      phase:
        {:debounced, completing_timer, [self()], state.workspace.buffers.active, {nil, 0, 0},
         {0, 0}}
    }

    completing =
      %{state | workspace: MingaEditor.Session.State.transition_mode(state.workspace, :insert)}
      |> MingaEditor.Shell.Traditional.ModalWorkflow.open(
        {:completion,
         MingaEditor.Shell.Traditional.ModalWorkflow.new_completion_payload(1,
           completion:
             Minga.Editing.Completion.new([%{label: "stay", insert_text: "stay"}], {0, 0}),
           trigger: completing_trigger
         )}
      )

    assert {:error, :stale_revision} = Navigate.apply(completing, scope_id, stale_goto)
    assert is_integer(Process.read_timer(completing_timer))
    Process.cancel_timer(completing_timer)

    # Picker choice activation
    with_picker = PickerUI.open(state, TestChoiceSource)
    assert {:ok, picker_inspection} = Inspect.inspect(with_picker, scope_id, nil, 5)
    picker_info = picker_inspection["authoritative"]["picker"]
    [first_choice | _] = picker_info["choices"]

    pick_cmd = %Command{
      kind: :activate_picker_choice,
      target_token: String.to_integer(picker_info["target_token"]),
      picker_generation: picker_info["generation"],
      activation_id: first_choice["activation_id"],
      choice_kind: :item
    }

    assert {:ok, picked, :beam_applied} = Navigate.apply(with_picker, scope_id, pick_cmd)
    assert picked.shell_runtime.state.modal == :none
    assert {:error, :picker_not_open} = Navigate.apply(state, scope_id, pick_cmd)

    # Tokens differ across scopes so stale scopes cannot match
    other_scope = "control-scope-2"
    assert Control.tab_token(scope_id, 1) != Control.tab_token(other_scope, 1)
    assert {:error, :target_replaced} = Navigate.apply(state, other_scope, select_cmd)
  end

  defp install_tab_bar(state) do
    tab = Tab.new_file(1, "one.ex")
    tab_bar = TabBar.new(tab) |> TabBar.update_context(1, Context.snapshot(state.workspace))
    install_tab_bar(state, tab_bar)
  end

  defp install_tab_bar(state, tab_bar) do
    shell_state = TraditionalState.install_tab_bar(Runtime.state(state.shell_runtime), tab_bar)
    %{state | shell_runtime: Runtime.install_traditional_state(state.shell_runtime, shell_state)}
  end

  defp current_tab_bar(state),
    do: state.shell_runtime |> Runtime.state() |> TraditionalState.tab_bar()
end
