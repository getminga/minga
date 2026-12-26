defmodule MingaEditor.Shell.Traditional.NoticeWorkflowTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias Minga.Buffer.EditSource
  alias Minga.Buffer.FileMutation
  alias Minga.Config.Options
  alias Minga.Keymap.Active
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.HoverPopup
  alias MingaEditor.Input.Router
  alias MingaEditor.MinibufferData
  alias MingaEditor.PickerUI
  alias MingaEditor.RenderModel.UI.EmptyStateBuilder
  alias MingaEditor.RenderModel.UI.MinibufferBuilder
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.BlockedReviewWorkflow
  alias MingaEditor.Shell.Traditional.HoverPopupWorkflow
  alias MingaEditor.Shell.Traditional.InFileReview
  alias MingaEditor.Shell.Traditional.ModelineInspection
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State.Feedback
  alias MingaEditor.State.OperationFeedback
  alias MingaEditor.State.ExtensionSurfaces
  alias MingaEditor.State.Interaction
  alias MingaEditor.State.Search, as: SearchData
  alias MingaEditor.State.Windows
  alias MingaEditor.StatusBar.Data
  alias MingaEditor.UI.Picker
  alias MingaEditor.Window
  alias MingaEditor.WindowTree

  import MingaEditor.RenderPipeline.TestHelpers

  test "public notice workflows reject legacy map-shaped editor state" do
    assert_raise FunctionClauseError, fn -> invoke(NoticeWorkflow, :publish, [%{}, "notice"]) end
    assert_raise FunctionClauseError, fn -> invoke(NoticeWorkflow, :acknowledge, [%{}]) end
    assert_raise FunctionClauseError, fn -> invoke(NoticeWorkflow, :dismiss, [%{}]) end
    assert_raise FunctionClauseError, fn -> invoke(NoticeWorkflow, :timeout, [%{}, 1]) end
    assert_raise FunctionClauseError, fn -> invoke(NoticeWorkflow, :message, [%{}]) end
  end

  test "publishes, replaces, acknowledges, and rejects stale timeout delivery" do
    state = base_state()
    first = NoticeWorkflow.publish(state, "first")
    first_id = first.shell_runtime.state.notice.id
    second = NoticeWorkflow.publish(first, "second")

    assert second.shell_runtime.state.notice.id == first_id + 1
    assert second.shell_runtime.state.notice.message == "second"
    assert NoticeWorkflow.timeout(second, first_id) == second
    assert NoticeWorkflow.acknowledge(second).shell_runtime.state.notice.message == nil
  end

  test "pointer actions resolve only the actual notice that offered them" do
    action = %Minga.RenderModel.UI.EmptyList.Action{
      id: "search_project",
      key: "SPC s p",
      label: "search the project"
    }

    state = NoticeWorkflow.publish(base_state(), "No matches", [action])

    [presented] = MingaEditor.StatusBar.Data.notice_actions(state)

    assert NoticeWorkflow.presented_action(state, presented.id) == action

    replacement = NoticeWorkflow.publish(state, "No matches", [action])
    assert NoticeWorkflow.presented_action(replacement, presented.id) == nil
    assert NoticeWorkflow.presented_action(NoticeWorkflow.acknowledge(state), presented.id) == nil

    assert NoticeWorkflow.presented_action(
             NoticeWorkflow.timeout(state, state.shell_runtime.state.notice.id),
             presented.id
           ) == nil

    assert MingaEditor.Handlers.GuiActionHandler.dispatch(
             replacement,
             {:execute_command, presented.id}
           ) == replacement

    assert MingaEditor.Handlers.GuiActionHandler.dispatch(
             replacement,
             {:execute_command, "notice_details:" <> presented.id}
           ) == replacement
  end

  test "rendering a sourced action does not query its buffer" do
    {state, buffer} = sourced_notice()
    [action] = Data.notice_actions(state)
    :ok = :sys.suspend(buffer)

    try do
      assert Data.notice_actions(state) == [action]
    after
      :ok = :sys.resume(buffer)
    end
  end

  test "an action and its captured inspection reject a later sequence at the same version and cursor" do
    {state, buffer} = sourced_notice()
    [presented] = Data.notice_actions(state)
    %{version: version, sequence: sequence} = Buffer.cursor_context(buffer)
    position = Buffer.cursor(buffer)
    assert {:ok, captured, admitted} = NoticeWorkflow.capture_presented(state, presented.id)

    :ok = Buffer.insert_text(buffer, "x")
    :ok = Buffer.undo(buffer)
    :ok = Buffer.move_to(buffer, position)
    assert %{version: ^version, sequence: later_sequence} = Buffer.cursor_context(buffer)
    assert later_sequence > sequence
    assert Buffer.cursor(buffer) == position

    assert NoticeWorkflow.presented_action(state, presented.id) == nil
    assert NoticeWorkflow.capture_presented(state, presented.id) == :stale
    assert NoticeWorkflow.open_inspection(admitted, captured) == :stale

    assert state
           |> NoticeWorkflow.source_edited(buffer, {version, later_sequence})
           |> Data.notice_actions() == []
  end

  test "moving the source cursor makes a still-presented action and its inspection stale" do
    {state, buffer} = sourced_notice()
    [presented] = Data.notice_actions(state)
    assert %{id: "search_project"} = NoticeWorkflow.presented_action(state, presented.id)
    assert {:ok, captured, admitted} = NoticeWorkflow.capture_presented(state, presented.id)
    cursor = Buffer.cursor(buffer)

    assert :ok = Buffer.move_to(buffer, {0, 1})
    refute Buffer.cursor(buffer) == cursor

    assert NoticeWorkflow.presented_action(state, presented.id) == nil
    assert NoticeWorkflow.open_inspection(admitted, captured) == :stale
    assert GuiActionHandler.dispatch(state, {:execute_command, presented.id}) == state
    assert Buffer.cursor(buffer) == {0, 1}
    assert Data.notice_actions(NoticeWorkflow.reconcile_source(state)) == []
  end

  defp sourced_notice do
    state = base_state()
    buffer = state.workspace.buffers.active

    action = %Minga.RenderModel.UI.EmptyList.Action{
      id: "search_project",
      key: "SPC s p",
      label: "search the project"
    }

    %{version: version, sequence: sequence} = Buffer.cursor_context(buffer)
    source = {buffer, {version, sequence}, Buffer.cursor(buffer), nil}
    {NoticeWorkflow.publish(state, "No matches", [action], source), buffer}
  end

  test "visible notices use the two-second policy and acknowledgement cancels the timer" do
    state = base_state(backend: :tui)
    published = NoticeWorkflow.publish(state, "timed notice")
    timer = published.shell_runtime.state.notice.timer

    remaining = Process.read_timer(timer)
    assert is_integer(remaining)
    assert remaining > 0 and remaining <= 2_000

    acknowledged = NoticeWorkflow.acknowledge(published)
    assert acknowledged.shell_runtime.state.notice.message == nil
    assert Process.read_timer(timer) == false
  end

  test "Editor timer messages expire only the matching notice identity" do
    first =
      [rendering: :disabled]
      |> base_state()
      |> NoticeWorkflow.publish("first")

    first_id = first.shell_runtime.state.notice.id
    replacement = NoticeWorkflow.publish(first, "replacement")
    replacement_id = replacement.shell_runtime.state.notice.id

    assert {:noreply, stale_delivery} =
             MingaEditor.handle_info({:notice_timeout, first_id}, replacement)

    assert stale_delivery.shell_runtime.state.notice.message == "replacement"

    assert {:noreply, expired} =
             MingaEditor.handle_info({:notice_timeout, replacement_id}, stale_delivery)

    assert expired.shell_runtime.state.notice.message == nil
  end

  test "terminal operation dwell does not suppress a newer notice" do
    state = base_state()

    {operation_feedback, operation} =
      OperationFeedback.start(
        state.feedback.operation_feedback,
        :external_format,
        "buffer:terminal",
        "Formatting"
      )

    state = %{
      state
      | feedback: Feedback.accept_operation_feedback(state.feedback, operation_feedback)
    }

    operation_feedback =
      OperationFeedback.finish(
        state.feedback.operation_feedback,
        operation.id,
        :success,
        "Formatted"
      )

    state = %{
      state
      | feedback: Feedback.accept_operation_feedback(state.feedback, operation_feedback)
    }

    state = NoticeWorkflow.publish(state, "Saved")

    assert state.shell_runtime.state.notice.message == "Saved"
  end

  test "active operation feedback owns the lane and hidden notices are not retained" do
    state = base_state()
    assert :ok = Minga.Events.subscribe(:log_message, state.extension_surfaces.events_registry)
    state = NoticeWorkflow.publish(state, "old notice")

    {operation_feedback, operation} =
      OperationFeedback.start(
        state.feedback.operation_feedback,
        :external_format,
        "buffer:notice-test",
        "Formatting",
        cancelable?: true
      )

    state = %{
      state
      | feedback: Feedback.accept_operation_feedback(state.feedback, operation_feedback)
    }

    operation_feedback = state.feedback.operation_feedback
    state = NoticeWorkflow.publish(state, "hidden notice")

    assert state.shell_runtime.state.notice.message == nil
    assert state.feedback.operation_feedback == operation_feedback

    assert_receive {:minga_event, :log_message,
                    %Minga.Events.LogMessageEvent{text: "hidden notice", level: :info}}

    assert {:ok, retained_operation} =
             OperationFeedback.fetch(state.feedback.operation_feedback, operation.id)

    assert retained_operation.message == "Formatting"
  end

  for current_offer <- [:none, :different] do
    test "an admitted search survives the original deadline (current offer: #{current_offer})" do
      # An origin far in the past makes accidental selection-time revalidation fail
      # without sleeping or changing the Editor's clock.
      origin = -1_000_000_000_000_000
      state = search_notice(origin)
      [action] = Data.notice_actions(state)
      admitted = NoticeWorkflow.inspect_presented(state, action.id, origin + 1)
      selection_time = System.monotonic_time(:millisecond)
      assert {nil, _} = SearchData.take_project_offer(state.workspace.search, selection_time)

      state =
        case unquote(current_offer) do
          :none -> admitted
          :different -> offer_query(admitted, "unrelated_query", selection_time)
        end

      assert {nil, _} = SearchData.take_project_offer(admitted.workspace.search, selection_time)
      assert {[%{label: "search the project", annotation: "SPC s p"}], _} = items(state)

      recovered = PickerUI.handle_key(state, 13, 0)

      assert {:picker, %{picker_ui: %{picker: %{query: "limit_lable"}}}} =
               recovered.shell_runtime.state.modal

      if unquote(current_offer) == :different do
        assert {"unrelated_query", _} =
                 SearchData.take_project_offer(recovered.workspace.search, selection_time)
      end
    end
  end

  test "replacing a notice invalidates its admitted picker and its combined More link" do
    state = search_notice(System.monotonic_time(:millisecond))
    [action] = Data.notice_actions(state)

    picker = NoticeWorkflow.inspect_presented(state, action.id)
    assert {[_], _} = items(picker)
    replaced = NoticeWorkflow.publish(picker, "Replacement notice")
    refute minibuffer(PickerUI.handle_key(replaced, 13, 0)).visible?

    inspector = ModelineInspection.open_with_notice(state, action.id)
    popup = inspector.shell_runtime.state.hover_popup
    assert {:modeline, {:notice, _}} = HoverPopup.link_at(popup, 2)
    replaced = NoticeWorkflow.publish(inspector, "Replacement notice")
    assert HoverPopupWorkflow.activate_offer(replaced, popup.offer_id, {:link, 2}) == replaced
    closed = HoverPopupWorkflow.dismiss(replaced)
    assert ModelineInspection.open_with_notice(closed, action.id) == closed
  end

  test "the offered search shortcut opens the exact project query without an inspector" do
    state = search_notice(System.monotonic_time(:millisecond))

    recovered = keys(state, " sp")

    assert {:picker, %{picker_ui: %{picker: %{query: "limit_lable"}}}} =
             recovered.shell_runtime.state.modal
  end

  test "the offered Keep shortcut decides its exact blocker" do
    {state, buffer} = blocked_state()
    assert [%{key: "SPC a d"}, %{key: "SPC a y"}] = Data.notice_actions(state)
    decided = keys(state, " ay")
    assert NoticeWorkflow.message(decided) == "Kept the blocking Minga change"
    assert Buffer.content(buffer) == "hello there"
    assert :empty = Buffer.prepare_review(buffer, :latest)
  end

  for {binding, expected_keys, decision, expected_content} <- [
        {:rebound, ["", "SPC a y"], :reject, "hello world"},
        {:unbound, ["SPC a d", ""], :keep, "hello there"},
        {:cua, ["", ""], :reject, "hello world"}
      ] do
    test "blocked Review hides invalid hints but retains exact pointer decisions (#{binding})" do
      {state, buffer} = blocked_state(unquote(binding))
      [reject, keep] = Data.notice_actions(state)
      assert [reject.key, keep.key] == unquote(expected_keys)
      assert [reject.label, keep.label] == ["Reject", "Keep"]
      id = state.shell_runtime.state.notice.id
      assert reject.id == "notice_action:#{id}:reject_blocking_change"
      assert keep.id == "notice_action:#{id}:keep_blocking_change"

      action = if unquote(decision) == :reject, do: reject, else: keep
      GuiActionHandler.dispatch(state, {:execute_command, action.id})
      assert Buffer.content(buffer) == unquote(expected_content)
      assert :empty = Buffer.prepare_review(buffer, :latest)
    end
  end

  @tag :tmp_dir
  test "rejecting an inspected blocker in a dirty file asks to save", %{tmp_dir: dir} do
    state = isolated_state()
    buffer = state.workspace.buffers.active
    path = Path.join(dir, "blocked.txt")
    File.write!(path, "")
    assert :ok = Buffer.open(buffer, path)
    assert {:ok, 0} = Buffer.set_option(buffer, :auto_save_delay_ms, 0)
    assert :ok = Buffer.insert_text(buffer, "hello world")
    assert :ok = Buffer.save(buffer)
    {text, version} = Buffer.content_with_version(buffer)
    identity = {:buffer, path}
    revision = FileMutation.revision(text, version, identity)

    assert {:ok, _} =
             Buffer.conditional_mutate(
               buffer,
               revision,
               {:edit, [{"world", "there"}]},
               identity,
               EditSource.minga("t", "s1")
             )

    # Undoing a saved edit leaves the working copy dirty, with the next undo still blocked.
    assert :ok = Buffer.insert_text(buffer, "!")
    assert :ok = Buffer.save(buffer)
    assert :ok = Buffer.undo(buffer)
    assert Buffer.dirty?(buffer)
    blocked = BlockedReviewWorkflow.move_history(state, buffer, :undo)
    assert NoticeWorkflow.message(blocked) == "Undo blocked: Minga t/s1"

    awaiting = blocked |> blocked_inspector() |> keys([9, 13]) |> PickerUI.handle_key(13, 0)
    assert_receive {[:alias | _ref], _reply} = response
    assert {:handled, refused} = InFileReview.response(awaiting, response)

    assert NoticeWorkflow.message(refused) =~ "Save the file, then retry the blocked command"
    assert_pending(buffer, "hello there")
    assert File.read!(path) == "hello there!"
    assert Buffer.dirty?(buffer)
  end

  test "a keyless captured Review pointer cannot decide a newer revision" do
    {state, buffer} = blocked_state(:rebound)
    [reject, _keep] = Data.notice_actions(state)
    assert reject.key == ""
    edit_blocker(buffer)
    decided = GuiActionHandler.dispatch(state, {:execute_command, reject.id})
    assert_pending(buffer, "hello there!")
    assert NoticeWorkflow.message(decided) =~ "The blocker changed. Try undo again"
  end

  for {route, expected, message} <- [
        {:tab, "hello world", "Rejected the blocking Minga change"},
        {:scroll, "hello there", "Kept the blocking Minga change"},
        {:details, "hello there", "Kept the blocking Minga change"}
      ] do
    test "inspected blocked Review applies the original decision (#{route})" do
      {state, buffer} = blocked_state()
      [reject, keep] = Data.notice_actions(state)
      assert [reject.key, keep.key] == ["SPC a d", "SPC a y"]

      picker =
        case unquote(route) do
          :details ->
            state
            |> NoticeWorkflow.inspect_presented(reject.id)
            |> PickerUI.handle_key(9, 0)

          :tab ->
            state |> blocked_inspector() |> keys([9]) |> resize(80, 24) |> keys([13])

          :scroll ->
            state |> blocked_inspector() |> keys([?j, ?k, 9, 13])
        end

      assert {[
                %{label: "Reject", annotation: "SPC a d"},
                %{label: "Keep", annotation: "SPC a y"}
              ], _} = items(picker)

      picker =
        if unquote(route) in [:scroll, :details],
          do: PickerUI.handle_key(picker, 0xF701, 0),
          else: picker

      decided = PickerUI.handle_key(picker, 13, 0)
      assert Buffer.content(buffer) == unquote(expected)
      assert NoticeWorkflow.message(decided) == unquote(message)
      assert :empty = Buffer.prepare_review(buffer, :latest)
    end
  end

  for stage <- [:inspector, :picker] do
    test "revision changes after opening the #{stage} cannot decide a newer blocker" do
      {state, buffer} = blocked_state()
      selected = state |> blocked_inspector() |> keys([9])
      assert selected.shell_runtime.state.hover_popup.selected_link == 2

      state =
        if unquote(stage) == :picker do
          picker = keys(selected, [13])
          assert {[%{label: "Reject"}, %{label: "Keep"}], _} = items(picker)
          picker
        else
          selected
        end

      edit_blocker(buffer)
      state = keys(state, [13])
      if unquote(stage) == :inspector, do: keys(state, [13])
      assert_pending(buffer, "hello there!")
    end
  end

  test "leaving the blocked inspector retires the captured decision for every exit key" do
    {state, buffer} = blocked_state()
    inspector = blocked_inspector(state)
    popup = inspector.shell_runtime.state.hover_popup
    selected = keys(inspector, [9])

    for key <- [27, ?q, ?h, 32] do
      closed = keys(selected, [key])
      refute closed.shell_runtime.state.hover_popup
      rejected = HoverPopupWorkflow.activate_offer(closed, popup.offer_id, {:link, 2})
      refute match?({:picker, _}, rejected.shell_runtime.state.modal)
      assert_pending(buffer, "hello there")
    end
  end

  test "cancelling the blocked picker retires its original shortcut offer" do
    {state, buffer} = blocked_state()
    picker = state |> blocked_inspector() |> keys([9, 13])
    assert {[%{label: "Reject"}, %{label: "Keep"}], _} = items(picker)
    cancelled = PickerUI.handle_key(picker, 27, 0)
    refute match?({:picker, _}, cancelled.shell_runtime.state.modal)
    GuiActionHandler.dispatch(cancelled, {:execute_command, "reject_blocking_change"})
    assert_pending(buffer, "hello there")
  end

  test "a new blocked notice cannot be decided by the previous notice's admitted picker" do
    {state, buffer} = blocked_state()
    [reject, _keep] = Data.notice_actions(state)
    picker = state |> blocked_inspector() |> keys([9, 13])
    assert {[%{label: "Reject"}, %{label: "Keep"}], _} = items(picker)
    replacement = BlockedReviewWorkflow.move_history(picker, buffer, :undo)
    [new_reject, _keep] = Data.notice_actions(replacement)
    refute new_reject.id == reject.id
    PickerUI.handle_key(replacement, 13, 0)
    assert_pending(buffer, "hello there")
  end

  test "switching panes cannot activate the first pane's blocked inspector" do
    {state, buffer} = blocked_state()
    inspector = blocked_inspector(state)
    popup = inspector.shell_runtime.state.hover_popup
    inspector = resize(inspector, 80, 24)
    windows = inspector.workspace.windows
    {:ok, tree} = WindowTree.split(windows.tree, 1, :vertical, 2)
    windows = Windows.new(tree, 1, 3, Map.put(windows.map, 2, Window.new(2, buffer, 24, 40)))

    workspace =
      inspector.workspace
      |> SessionState.set_windows(windows)
      |> SessionState.focus_window(2, nil)

    switched = %{inspector | workspace: workspace}
    assert switched.workspace.windows.active == 2
    rejected = HoverPopupWorkflow.activate_offer(switched, popup.offer_id, {:link, 2})
    refute match?({:picker, _}, rejected.shell_runtime.state.modal)
    assert_pending(buffer, "hello there")
  end

  for route <- [:pointer, :details] do
    @tag :tmp_dir
    test "restoration actions preserve order and perform start fresh without CUA hints (#{route})",
         %{tmp_dir: root} do
      state = isolated_state(:cua)
      file = Path.join(root, "restored.txt")
      File.write!(file, "fixture")
      assert :ok = Buffer.open(state.workspace.buffers.active, file)

      actions =
        EmptyStateBuilder.next_steps([
          {:session_start_fresh, "start fresh"},
          {:project_home, "project home"}
        ])

      state = NoticeWorkflow.publish(state, "Restored 1 file", actions)

      assert [%{id: fresh, key: "", label: "start fresh"}, %{key: "", label: "project home"}] =
               Data.notice_actions(state)

      fresh_state =
        case unquote(route) do
          :pointer ->
            GuiActionHandler.dispatch(state, {:execute_command, fresh})

          :details ->
            picker = NoticeWorkflow.inspect_presented(state, fresh)

            assert {[
                      %{label: "start fresh", annotation: ""},
                      %{label: "project home", annotation: ""}
                    ], 0} = items(picker)

            PickerUI.handle_key(picker, 13, 0)
        end

      assert MingaEditor.Handlers.BufferRegistry.buffer_inventory(fresh_state) == []
    end
  end

  defp isolated_state(binding \\ :default) do
    registry = Module.concat(__MODULE__, "Events#{System.unique_integer([:positive])}")
    start_supervised!({Registry, keys: :duplicate, name: registry}, id: registry)
    keymap = start_supervised!({Active, name: nil})
    options = start_supervised!({Options, name: nil, events_registry: registry})

    case binding do
      :rebound ->
        :ok = Active.bind(keymap, :normal, "SPC a d", :command_palette, "Execute command")
        :ok = Active.bind(keymap, :normal, "SPC z d", :reject_minga_change, "Reject")

      :unbound ->
        :ok = Active.unbind(keymap, :normal, "SPC a y")

      :cua ->
        {:ok, _} = Options.set(options, :space_leader, :off)

      :default ->
        :ok
    end

    state = base_state(content: "", rendering: :disabled, events_registry: registry)

    interaction =
      Interaction.new(
        keymap_server: keymap,
        options_server: options,
        editing_model: if(binding == :cua, do: :cua, else: :vim)
      )

    %{
      state
      | interaction: interaction,
        extension_surfaces:
          ExtensionSurfaces.install_events_registry(state.extension_surfaces, registry)
    }
  end

  defp blocked_state(binding \\ :default) do
    state = isolated_state(binding)
    buffer = state.workspace.buffers.active
    :ok = Buffer.insert_text(buffer, "hello world")

    assert {:ok, _} =
             Buffer.replace_byte_range_if_version(
               buffer,
               Buffer.version(buffer),
               {0, 6},
               5,
               "there",
               EditSource.minga("t", "s1")
             )

    blocked = BlockedReviewWorkflow.move_history(state, buffer, :undo)
    assert NoticeWorkflow.message(blocked) == "Undo blocked: Minga t/s1"
    {blocked, buffer}
  end

  defp blocked_inspector(state) do
    [reject, _keep] = Data.notice_actions(state)
    state = resize(state, 20, 24)
    opened = ModelineInspection.open_with_notice(state, reject.id)

    assert {:modeline, {:notice, _}} =
             HoverPopup.link_at(opened.shell_runtime.state.hover_popup, 2)

    opened
  end

  defp resize(state, width, height) do
    assert {:noreply, resized} =
             MingaEditor.handle_info({:minga_input, {:resize, width, height}}, state)

    resized
  end

  defp edit_blocker(buffer) do
    assert {:ok, _} =
             Buffer.replace_byte_range_if_version(
               buffer,
               Buffer.version(buffer),
               {0, 11},
               0,
               "!",
               EditSource.user()
             )
  end

  defp assert_pending(buffer, content) do
    assert Buffer.content(buffer) == content
    assert {:ok, _target, {:minga, "t"}, 1} = Buffer.prepare_review(buffer, :latest)
  end

  defp search_notice(origin) do
    isolated_state()
    |> offer_query("limit_lable", origin)
    |> NoticeWorkflow.publish(
      "No matches for “limit_lable” in this buffer",
      EmptyStateBuilder.next_steps([{:search_project, "search the project"}])
    )
  end

  defp offer_query(state, query, time) do
    search = SearchData.offer_project_query(state.workspace.search, query, time)
    %{state | workspace: SessionState.set_search(state.workspace, search)}
  end

  defp keys(state, keys), do: Enum.reduce(to_charlist(keys), state, &Router.dispatch(&2, &1, 0))

  defp items(%{shell_runtime: %{state: %{modal: {:picker, %{picker_ui: %{picker: picker}}}}}}),
    do: Picker.visible_items(picker)

  defp minibuffer(state),
    do: state |> MinibufferData.from_state() |> MinibufferBuilder.build()

  # The indirection lets runtime boundary tests pass intentionally invalid typed values.
  # credo:disable-for-next-line Credo.Check.Refactor.Apply
  defp invoke(module, function, arguments), do: apply(module, function, arguments)
end
