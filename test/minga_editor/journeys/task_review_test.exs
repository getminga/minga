defmodule MingaEditor.Journeys.TaskReviewTest do
  use Minga.Test.EditorCase, async: true

  import Minga.Test.AgentWorkflowDriver, only: [chat_model: 1]
  import MingaAgent.ArtifactRuntimeCase, only: [start_session_manager: 0]
  import MingaEditor.RenderPipeline.TestHelpers, only: [run_scroll_stage: 2]

  alias Minga.Buffer
  alias Minga.Buffer.FileMutation
  alias Minga.Config.Options
  alias Minga.Core.{Decorations, Unicode}
  alias Minga.Editing.Fold.Range, as: FoldRange
  alias Minga.Diagnostics
  alias Minga.Diagnostics.Diagnostic
  alias Minga.Frontend.Adapter.GUI.StatusBarEncoder
  alias Minga.LSP.SyncServer
  alias Minga.RenderModel.UI.StatusBar
  alias Minga.RenderModel.Window.Row
  alias Minga.Test.Call
  alias MingaAgent.Session
  alias MingaAgent.{SessionManager, SessionStore}
  alias MingaAgent.Session.{ConnectionSnapshot, ConnectionTarget}
  alias MingaEditor.Agent.{EditTimeline, FileChange}
  alias MingaEditor.Agent.PromptBuffer
  alias MingaEditor.Agent.TaskReview
  alias MingaEditor.Agent.TaskWorkflow
  alias MingaEditor.Agent.UIState
  alias MingaEditor.BufferDecorations
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.EffectScheduler
  alias MingaEditor.LayoutPreset
  alias MingaEditor.FoldMap
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Mouse
  alias MingaEditor.Mouse.HitTest
  alias MingaEditor.Mouse.Target.Text, as: TextTarget
  alias MingaEditor.Mouse.TextEvent
  alias MingaEditor.PromptUI
  alias MingaEditor.Quickfix
  alias MingaEditor.RenderModel.Window.{SourceOffsetMap, VisualRow}
  alias MingaEditor.RenderPipeline
  alias MingaEditor.RenderPipeline.Content
  alias MingaEditor.Renderer.TextPresentation
  alias MingaEditor.Session.Capture
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.{TaskReviewWorkflow, TasksDrawerWorkflow, Workflow}
  alias MingaEditor.Shell.Traditional.{DiagnosticsDrawer, DiagnosticsDrawerWorkflow}
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.{BufferLifecycle, Conversation, Conversations, Windows}
  alias MingaEditor.StatusBar.Data, as: StatusBarData
  alias MingaEditor.{Layout, Window, WindowFocus, WindowTree}

  @task "task-review-journey"
  @original "first\nsecond\nthird"

  setup do: %{tmp_dir: Minga.Test.TempDir.create!()}

  test "Review opened from the named chat anchors and inventories that exact conversation",
       %{tmp_dir: dir} do
    ctx = start_review_editor(dir)
    path = Path.join(dir, "retained-alpha.ex")
    File.write!(path, "before")
    retained = start_supervised!({Buffer, file_path: path, events_registry: ctx.events_registry})
    change(retained, "ALPHA RETAINED", "alpha-only")

    timeline =
      EditTimeline.record_edit(EditTimeline.new(), %FileChange{
        path: path,
        before_content: "before",
        after_content: "ALPHA RETAINED",
        tool_call_id: "alpha-only",
        tool_name: "edit"
      })

    send_keys_sync(ctx, ":vsplit<CR>")
    launch = editor_state(ctx).workspace.windows.active
    focus_named_review_chat(ctx, timeline)

    send_keys_sync(ctx, "<SPC>ar")
    review = await_review(ctx, :open)
    opened = editor_state(ctx)
    assert {review_model, {^review, _, ^launch}} = TaskReviewWorkflow.focused(opened)
    assert {{^retained, _}, ^path, _, _, _} = TaskReview.selected(review_model)
    assert Buffer.content(review) =~ "retained-alpha.ex"

    send_key_sync(ctx, 9, 0)
    assert Conversations.focused_id(editor_state(ctx)) == @task

    send_key_sync(ctx, 9, 0)
    assert {_, {^review, _, ^launch}} = TaskReviewWorkflow.focused(editor_state(ctx))

    send_keys_sync(ctx, "<CR>")
    assert active_window_buffer(ctx) == retained
    assert Buffer.cursor(retained) == {0, 0}
  end

  defp focus_named_review_chat(ctx, timeline) do
    Call.replace_state(ctx.editor, fn state ->
      ui = UIState.replace_edit_timeline(state.workspace.agent_ui, timeline)
      alpha = Conversation.new(@task, ui) |> Conversation.attach(ui.connection.target.session)
      beta = Conversation.new("a newer task", UIState.new())

      state =
        state
        |> Conversations.open(alpha)
        |> Conversations.open(beta)
        |> Conversations.remember(@task)
        |> LayoutPreset.apply(:agent_right, @task)

      {id, _} = Windows.find_conversation(state.workspace.windows, @task)
      WindowFocus.focus(state, id)
    end)
  end

  test "empty Review selects and clamps the authored recovery rows with real keys", %{
    tmp_dir: dir
  } do
    ctx = start_review_editor(dir)
    send_keys_sync(ctx, "<SPC>ar")
    review = await_review(ctx, :open)
    {_, _, show, _, _} = semantic_review_target(ctx, :agent_tasks)
    {_, _, new, _, _} = semantic_review_target(ctx, :agent_new_task)
    assert Buffer.cursor(review) == {show, 0}

    for {key, row} <- [
          {?k, show},
          {57_352, show},
          {?j, new},
          {?j, new},
          {57_353, new},
          {?k, show},
          {57_353, new},
          {57_352, show}
        ] do
      state = send_key_sync(ctx, key)
      assert Buffer.cursor(review) == {row, 0}, "unexpected selection after key #{key}"
      assert {_, {^review, _, _}} = TaskReviewWorkflow.focused(state)
      assert Windows.active_struct(state.workspace.windows).cursor == {row, 0}
    end

    assert MingaEditor.Shell.Traditional.SessionsSidebarWorkflow.focused?(
             send_keys_sync(ctx, "<CR>")
           )

    send_keys_sync(ctx, "q")
    assert TaskReviewWorkflow.focused(editor_state(ctx))
    send_keys_sync(ctx, "j<CR>")
    assert minibuffer(ctx) =~ "New background agent ›"
    send_keys_sync(ctx, "<Esc>")
    assert TaskReviewWorkflow.focused(editor_state(ctx))

    for command <- [:agent_tasks, :agent_new_task] do
      {id, generation, line, field, offer} = semantic_review_target(ctx, command)

      send(
        ctx.editor,
        {:minga_input,
         {:gui_action, {:task_review_action, id, generation, offer, {:press, line, field}}}}
      )

      state = editor_state(ctx)

      if command == :agent_tasks do
        assert MingaEditor.Shell.Traditional.SessionsSidebarWorkflow.focused?(state)
        send_keys_sync(ctx, "q")
      else
        assert minibuffer(ctx) =~ "New background agent ›"
        send_keys_sync(ctx, "<Esc>")
      end
    end

    send_keys_sync(ctx, "<SPC>al")
    assert MingaEditor.Shell.Traditional.SessionsSidebarWorkflow.focused?(editor_state(ctx))
    send_keys_sync(ctx, "q<SPC>at")
    assert minibuffer(ctx) =~ "New background agent ›"
    send_keys_sync(ctx, "<Esc>q")
    assert active_window_buffer(ctx) == ctx.buffer
    assert Buffer.content(ctx.buffer) == @original
  end

  test "a refresh to pending Review invalidates the empty recovery rows", %{tmp_dir: dir} do
    ctx = start_review_editor(dir)
    send_keys_sync(ctx, "<SPC>ar")
    review = await_review(ctx, :open)
    send_keys_sync(ctx, "j")
    {id, generation, line, field, offer} = semantic_review_target(ctx, :agent_new_task)
    assert Buffer.cursor(review) == {line, 0}

    change(ctx.buffer, "FIRST\nsecond\nthird", "a")

    wait_until(ctx, fn state ->
      match?({%TaskReview{pending: [_ | _]}, {^review, _, _}}, TaskReviewWorkflow.focused(state))
    end)

    send(
      ctx.editor,
      {:minga_input,
       {:gui_action, {:task_review_action, id, generation, offer, {:press, line, field}}}}
    )

    state = editor_state(ctx)
    assert {_, {^review, _, _}} = TaskReviewWorkflow.focused(state)
    refute minibuffer(ctx) =~ "New background agent ›"
    refute TasksDrawerWorkflow.focused?(state)
    send_keys_sync(ctx, "<CR>")
    assert active_window_buffer(ctx) == ctx.buffer
    assert Buffer.cursor(ctx.buffer) == {0, 0}
    assert Buffer.content(ctx.buffer) == "FIRST\nsecond\nthird"
  end

  test "the review opens once beside a split, previews, and confirms Keep all", %{tmp_dir: dir} do
    ctx = start_review_editor(dir, input_only: false)
    send_keys_sync(ctx, ":vsplit<CR>")
    send_keys_sync(ctx, "<SPC>ar")
    review = await_review(ctx, :open)
    assert Buffer.buffer_name(review) == "*minga-review*"
    assert Buffer.get_option(review, :line_numbers) == :none
    assert Buffer.get_option(ctx.buffer, :line_numbers) != :none
    assert Buffer.read_only?(review)
    assert Buffer.content(review) =~ "Nothing to review."

    change(ctx.buffer, "FIRST\nsecond\nthird", "a")
    change(ctx.buffer, "FIRST\nsecond\nTHIRD", "b")

    wait_until(
      ctx,
      fn state ->
        match?({_, {^review, _, _}}, TaskReviewWorkflow.focused(state)) and
          Buffer.content(review) =~ "L3:1 replaced"
      end,
      observe: [review]
    )

    assert Buffer.content(review) =~ "L1:1 replaced"
    assert Buffer.content(review) =~ "Unreviewed · 2 changes / 1 file"

    send_keys_sync(ctx, "]h=")
    assert ^review = await_review(ctx, :diff)
    assert Buffer.content(review) =~ "- third"
    assert Buffer.content(review) =~ "+ THIRD"
    refute Buffer.content(review) =~ "+ FIRST"
    send_keys_sync(ctx, "=")
    refute Buffer.content(review) =~ "+ THIRD"

    send_keys_sync(ctx, "/n<Esc>")
    assert {[_first, _last], _, {0, 0, _}} = Buffer.task_review_entries(ctx.buffer, @task)

    send_review_decision(ctx, "Y")

    wait_until_screen(ctx, fn ->
      screen_contains?(ctx, "Keep all 2 changes in 1 file?") and
        screen_contains?(ctx, "Kept changes stay marked")
    end)

    answer_review_confirmation(ctx, "No")
    assert Buffer.content(review) =~ "L3:1 replaced"
    refute Buffer.content(review) =~ "Passt."

    send_review_decision(ctx, "Y")
    answer_review_confirmation(ctx, "Yes")
    assert ^review = await_review(ctx, :decide)
    text = Buffer.content(review)
    assert text =~ "Kept"
    assert [_] = :binary.matches(text, "Passt.")

    wait_until_screen(ctx, fn ->
      screen_contains?(ctx, "Passt.") and screen_contains?(ctx, "THIRD")
    end)

    assert Buffer.content(ctx.buffer) == "FIRST\nsecond\nTHIRD"

    send_keys_sync(ctx, "q")
    assert active_window_buffer(ctx) == ctx.buffer
  end

  defp answer_review_confirmation(ctx, item) do
    %{shell_runtime: %{state: %{modal: {:prompt, %{prompt_ui: prompt}}}}} = editor_state(ctx)

    target = %MingaEditor.Target{
      surface: :command_completion,
      intent: :accept,
      generation: prompt.generation,
      item_id: item
    }

    send(ctx.editor, {:minga_input, {:gui_action, target}})
    editor_state(ctx)
  end

  test "Reply survives Review buffer retirement and Escape returns to the source cursor", %{
    tmp_dir: dir
  } do
    ctx = start_conversation_editor(dir)
    source = active_window_id(ctx)
    assert :ok = Buffer.move_to(ctx.buffer, {1, 2})
    task = open_task(ctx, "Retained reply draft")
    task_change(ctx, task, "first\nsecond\nTHIRD", "reply")

    send_keys_sync(ctx, "<Esc><Esc>q")
    assert active_window_id(ctx) == source
    send_keys_sync(ctx, "<SPC>ar")
    review = await_review(ctx, :open)

    assert BufferLifecycle.monitored?(editor_state(ctx).buffer_lifecycle, review)

    send_review_decision(ctx, "y")
    assert ^review = await_review(ctx, :decide)
    assert Buffer.content(review) =~ "Kept · 1 change"
    refute Buffer.content(review) =~ "Unreviewed"

    send_keys_sync(ctx, "<CR>")

    replied =
      wait_until(ctx, fn state ->
        not BufferLifecycle.monitored?(state.buffer_lifecycle, review)
      end)

    assert Conversations.focused_id(replied) == task.task
    assert replied.workspace.agent_ui.panel.prompt_buffer == task.prompt
    assert Buffer.content(task.prompt) == "Retained reply draft"
    assert replied.workspace.buffers.active == nil

    returned = send_keys_sync(ctx, "<Esc><Esc><Esc>")
    assert returned.workspace.windows.active == source
    assert active_window_buffer(ctx) == ctx.buffer
    assert Buffer.cursor(ctx.buffer) == {1, 2}
  end

  test "a settled Keep waits for its deferred refresh before the next signed diff", %{
    tmp_dir: dir
  } do
    ctx = start_review_editor(dir)
    change(ctx.buffer, "FIRST\nsecond\nthird", "one")
    change(ctx.buffer, "FIRST\nsecond\nTHIRD", "two")
    send_keys_sync(ctx, "<SPC>ar")
    review = await_review(ctx, :open)
    send_keys_sync(ctx, "]h")

    gap = pause_deferred_review(ctx)
    send(ctx.editor, {:minga_input, {:gui_action, review_decision_action(ctx, "y")}})
    assert_receive {^gap, {:ok, between}}
    assert_receive {:review_before_refresh, ^gap, false}
    assert TaskReviewWorkflow.pending?(between)

    send(ctx.editor, {:continue_review_refresh, gap})
    assert ^review = await_review(ctx, :refresh)
    send_keys_sync(ctx, "=")
    assert ^review = await_review(ctx, :diff)
    assert Buffer.content(review) =~ "Kept"
    assert Buffer.content(review) =~ "- first"
    assert Buffer.content(review) =~ "+ FIRST"
  end

  test "unwitnessed raw decision keys cannot act before the first presented Review", %{
    tmp_dir: dir
  } do
    # Input-only mode has mounted the pane but has not presented a frontend frame.
    ctx = start_review_editor(dir)
    change(ctx.buffer, "FIRST\nsecond\nthird", "a")
    change(ctx.buffer, "FIRST\nsecond\nTHIRD", "b")
    send_keys_sync(ctx, "<SPC>ar")
    review = await_review(ctx, :open)

    for key <- ["y", "n", "Y"] do
      send_keys_sync(ctx, key)
      refute PromptUI.open?(editor_state(ctx))
      refute EffectScheduler.active_activity?(editor_state(ctx).effect_scheduler, :task_review)
      assert {[_first, _third], _, {0, 0, _}} = Buffer.task_review_entries(ctx.buffer, @task)
    end

    send(ctx.editor, {:minga_input, {:gui_action, {:execute_command, "task_review_reject"}}})
    editor_state(ctx)
    refute EffectScheduler.active_activity?(editor_state(ctx).effect_scheduler, :task_review)
    assert {[_first, _third], _, {0, 0, _}} = Buffer.task_review_entries(ctx.buffer, @task)

    # Navigation changes selection, but another unwitnessed key still cannot act.
    send_keys_sync(ctx, "]hn")
    assert {[_first, _third], _, {0, 0, _}} = Buffer.task_review_entries(ctx.buffer, @task)
    send_review_decision(ctx, "n")
    assert ^review = await_review(ctx, :decide)
    assert Buffer.content(ctx.buffer) == "FIRST\nsecond\nthird"
  end

  test "file folds use Vim disclosure and search reveals a hidden child without changing logical text",
       %{tmp_dir: dir} do
    ctx = start_review_editor(dir)
    other = add_background_review_buffer(ctx, dir)
    change(ctx.buffer, "FIRST\nsecond\nthird", "first")
    change(other, "replacement\nsecond", "other")
    send_keys_sync(ctx, "<SPC>ar")
    review = await_review(ctx, :open)

    {id, ^review, version, view, folds, selected} =
      TaskReviewWorkflow.document(editor_state(ctx).workspace)

    assert {buffer, _} = selected
    assert buffer == ctx.buffer
    other_group = {:file, :unreviewed, Buffer.file_path(other)}
    group = Map.fetch!(view.groups, other_group)
    assert FoldMap.fold_start?(folds, group.start_line)
    assert FoldMap.folded?(folds, group.end_line)
    assert {text, ^version} = Buffer.content_with_version(review)
    assert text =~ "replaced 1 line with 2"

    send_keys_sync(ctx, "/with 2<CR>")

    {^id, ^review, ^version, searched, folds, {^other, _}} =
      TaskReviewWorkflow.document(editor_state(ctx).workspace)

    assert searched.generation == view.generation
    refute searched.offer == view.offer
    refute FoldMap.fold_start?(folds, group.start_line)
    assert elem(Buffer.cursor(review), 0) == group.end_line
    assert Buffer.content(review) == text

    send_keys_sync(ctx, "za")

    {^id, ^review, ^version, folded, folds, nil} =
      TaskReviewWorkflow.document(editor_state(ctx).workspace)

    assert folded.generation == view.generation
    assert FoldMap.fold_start?(folds, group.start_line)
    assert elem(Buffer.cursor(review), 0) == group.start_line
    send_review_decision(ctx, "y")
    assert {[_], _, {0, 0, _}} = Buffer.task_review_entries(other, @task)
    assert {[_], _, {0, 0, _}} = Buffer.task_review_entries(ctx.buffer, @task)

    # The disclosure control operates on the same BEAM fold as za.
    node = Enum.find(folded.nodes, &(&1.id == other_group))

    {_, field} =
      Enum.find(Enum.with_index(node.fields), fn {field, _} ->
        field.action == {:disclose, other_group}
      end)

    click_semantic_review(ctx, {id, folded.generation, node.line, field, folded.offer})

    {^id, ^review, ^version, _, folds, nil} =
      TaskReviewWorkflow.document(editor_state(ctx).workspace)

    refute FoldMap.fold_start?(folds, group.start_line)
    assert Buffer.content_with_version(review) == {text, version}

    # A file inserted earlier in tree order changes logical row numbers, not
    # the identity of an existing disclosure or the file-header caret.
    added = add_background_review_buffer(ctx, dir, "a-before.ex")
    change(added, "new", "inserted-file")
    assert ^review = await_review(ctx, :refresh)

    {^id, ^review, _, refreshed, folds, nil} =
      TaskReviewWorkflow.document(editor_state(ctx).workspace)

    refreshed_group = Map.fetch!(refreshed.groups, other_group)
    added_group = Map.fetch!(refreshed.groups, {:file, :unreviewed, Buffer.file_path(added)})
    assert refreshed_group.start_line > group.start_line
    refute FoldMap.fold_start?(folds, refreshed_group.start_line)
    assert FoldMap.fold_start?(folds, added_group.start_line)
    assert elem(Buffer.cursor(review), 0) == refreshed_group.start_line
    click_semantic_review(ctx, {id, folded.generation, node.line, field, folded.offer})

    {^id, ^review, _, ^refreshed, ^folds, nil} =
      TaskReviewWorkflow.document(editor_state(ctx).workspace)

    send_keys_sync(ctx, ":Minga review<CR>")
    assert ^review = await_review(ctx, :open_with_quickfix)
    assert [_, _, _] = Quickfix.entries(editor_state(ctx).interaction.quickfix)
  end

  test "a painted review row and Close work from source Insert without editing", %{tmp_dir: dir} do
    ctx = start_review_editor(dir)
    edited = "FIRST\nsecond\nTHIRD"
    change(ctx.buffer, "FIRST\nsecond\nthird", "a")
    change(ctx.buffer, edited, "b")
    send_keys_sync(ctx, "<SPC>ar")
    review = await_review(ctx, :open)
    third = review_pointer_target(ctx, review, "L3:1")

    send_keys_sync(ctx, "<SPC>wl2G0i")
    assert active_window_buffer(ctx) == ctx.buffer
    assert editor_mode(ctx) == :insert
    click_review(ctx, third)
    assert editor_mode(ctx) == :normal
    assert {model, _pane} = TaskReviewWorkflow.focused(editor_state(ctx))
    assert {_, _, {2, 0}, _, _} = TaskReview.selected(model)
    close = semantic_review_target(ctx, :task_review_close)
    monitor = Process.monitor(review)

    send_keys_sync(ctx, "<SPC>wli")
    assert active_window_buffer(ctx) == ctx.buffer
    assert editor_mode(ctx) == :insert
    click_semantic_review(ctx, close)
    assert editor_mode(ctx) == :normal
    assert active_window_buffer(ctx) == ctx.buffer
    assert buffer_cursor(ctx) == {1, 0}
    assert buffer_content(ctx) == edited
    assert_receive {:DOWN, ^monitor, :process, ^review, :shutdown}
  end

  test "native modeline navigation uses the presented Review selection and wraps as the key does",
       %{tmp_dir: dir} do
    ctx = start_native_review_editor(dir)
    change(ctx.buffer, "FIRST\nsecond\nthird", "a")
    change(ctx.buffer, "FIRST\nsecond\nTHIRD", "b")
    send_keys_sync(ctx, "<SPC>ar")
    review = await_review(ctx, :open)

    first = encoded_modeline_action(ctx, :task_review_next)

    assert %{text: "Minga's edit 1 of 2", key: "]h", label: "Next edit (Minga's edit 1 of 2)"} =
             review_modeline_segment(ctx, :change)

    click_modeline(ctx, first)
    assert %{text: "Minga's edit 2 of 2"} = review_modeline_segment(ctx, :change)
    second = encoded_modeline_action(ctx, :task_review_next)
    click_modeline(ctx, first)
    assert %{text: "Minga's edit 2 of 2"} = review_modeline_segment(ctx, :change)

    click_modeline(ctx, second)
    assert %{text: "Minga's edit 1 of 2"} = review_modeline_segment(ctx, :change)
    click_modeline(ctx, first)
    assert %{text: "Minga's edit 1 of 2"} = review_modeline_segment(ctx, :change)

    send_keys_sync(ctx, "]h")
    assert %{text: "Minga's edit 2 of 2"} = review_modeline_segment(ctx, :change)
    send_keys_sync(ctx, "]h")
    assert %{text: "Minga's edit 1 of 2"} = review_modeline_segment(ctx, :change)
    assert active_window_buffer(ctx) == review

    current = encoded_modeline_action(ctx, :task_review_next)
    send_keys_sync(ctx, "<CR>")
    assert active_window_buffer(ctx) == ctx.buffer
    assert buffer_cursor(ctx) == {0, 0}
    click_modeline(ctx, current)
    assert active_window_buffer(ctx) == ctx.buffer
    assert buffer_cursor(ctx) == {0, 0}
  end

  test "native review diagnostic chips and their key open the selected source, not the review buffer",
       %{tmp_dir: dir} do
    ctx = start_native_review_editor(dir)
    change(ctx.buffer, "FIRST\nsecond\nthird", "a")
    change(ctx.buffer, "FIRST\nsecond\nTHIRD", "b")
    uri = SyncServer.path_to_uri(Buffer.file_path(ctx.buffer))

    diagnostic = %Diagnostic{
      range: %{start_line: 1, start_col: 1, end_line: 1, end_col: 2},
      severity: :error,
      message: "Only in the reviewed file"
    }

    Diagnostics.publish(:review_modeline_test, uri, [
      diagnostic,
      %{diagnostic | severity: :warning}
    ])

    on_exit(fn -> Diagnostics.clear(:review_modeline_test, uri) end)
    send_keys_sync(ctx, "<SPC>ar")
    review = await_review(ctx, :open)

    assert %{text: "1", key: "SPC c x", target: target} = review_modeline_segment(ctx, :errors)
    assert %{text: "1", key: "SPC c x", target: ^target} = review_modeline_segment(ctx, :warnings)
    stale = encoded_modeline_action(ctx, :diagnostics_list)
    send_keys_sync(ctx, "]h")
    click_modeline(ctx, stale)
    refute DiagnosticsDrawerWorkflow.focused?(editor_state(ctx))

    current = encoded_modeline_action(ctx, :diagnostics_list)
    click_modeline(ctx, current)
    assert_review_diagnostics(ctx, uri)
    assert active_window_buffer(ctx) == review
    send_keys_sync(ctx, "q")
    assert active_window_buffer(ctx) == review
    refute DiagnosticsDrawerWorkflow.focused?(editor_state(ctx))

    Call.replace_state(ctx.editor, &MingaEditor.Shell.Traditional.ModelineInspection.open/1)
    popup = editor_state(ctx).shell_runtime.state.hover_popup
    assert popup.focused

    assert %{target: {:task_review_selection, :diagnostics_list, _} = target} =
             review_modeline_segment(ctx, :errors)

    id =
      Enum.find(2..(tuple_size(popup.links) + 1), fn id ->
        match?(
          {:modeline, %{segment: %{target: ^target}}},
          MingaEditor.HoverPopup.link_at(popup, id)
        )
      end)

    assert is_integer(id)

    send(
      ctx.editor,
      {:minga_input, {:gui_action, {:surface_action, 128, popup.offer_id, "link", id}}}
    )

    assert_review_diagnostics(ctx, uri)
    assert active_window_buffer(ctx) == review
    send_keys_sync(ctx, "q")

    send_keys_sync(ctx, "<SPC>cx")
    assert_review_diagnostics(ctx, uri)
    send_keys_sync(ctx, "<CR>")
    assert active_window_buffer(ctx) == ctx.buffer
    assert buffer_cursor(ctx) == {1, 1}

    click_modeline(ctx, current)
    refute DiagnosticsDrawerWorkflow.focused?(editor_state(ctx))
    assert active_window_buffer(ctx) == ctx.buffer
  end

  test "task completion and rename refresh the mounted Review without a file edit", %{
    tmp_dir: dir
  } do
    owner = self()

    clock = fn
      {:status_changed, :thinking} -> 1_000
      {:status_changed, :idle} -> 61_000
      {:title_changed, _} -> 61_000
      _ -> 122_000
    end

    ctx = start_review_editor(dir, agent_task_clock: clock)

    Call.replace_state(ctx.editor, fn state ->
      state
      |> TaskWorkflow.follow(owner, session_id: @task, title: "First goal")
      |> TaskWorkflow.observe(owner, {:status_changed, :thinking})
    end)

    change(ctx.buffer, "FIRST\nsecond\nthird", "a")
    change(ctx.buffer, "FIRST\nsecond\nTHIRD", "b")
    send_keys_sync(ctx, "<SPC>ar")
    review = await_review(ctx, :open)
    send_keys_sync(ctx, "]h=")
    assert ^review = await_review(ctx, :diff)

    before = editor_state(ctx)
    connection = before.workspace.agent_ui.connection.target
    {initial, _} = TaskReviewWorkflow.focused(before)
    {window, ^review, _, view, _, selected} = TaskReviewWorkflow.document(before.workspace)
    assert initial.status == {:working, 121_000}
    assert Buffer.content(review) =~ "Working"

    send(ctx.editor, {:agent_event, owner, {:status_changed, :idle}})
    send(ctx.editor, {:agent_event, owner, {:title_changed, "Renamed goal"}})

    completed =
      wait_until(ctx, fn _state -> Buffer.content(review) =~ "Renamed goal" end,
        observe: [review]
      )

    assert completed.workspace.agent_ui.connection.target == connection
    assert {settled, _} = TaskReviewWorkflow.focused(completed)
    assert settled.status == {:done, 61_000}
    assert TaskReview.selected(settled) == TaskReview.selected(initial)
    assert settled.inline_diff == initial.inline_diff

    assert {^window, ^review, _, updated, _, ^selected} =
             TaskReviewWorkflow.document(completed.workspace)

    assert updated.offer == view.offer
    assert Buffer.content(review) =~ "Done 1 min ago"
    assert StatusBarData.from_state(completed).common.review == {:done, 2, :review}
    refute EffectScheduler.active_activity?(completed.effect_scheduler, :task_review)

    send_review_decision(ctx, "n")
    assert ^review = await_review(ctx, :decide)
    assert Buffer.content(ctx.buffer) == "FIRST\nsecond\nthird"
  end

  test "Enter from a conversation review focuses the original dirty split and returns to draft B",
       %{tmp_dir: dir} do
    ctx = start_conversation_editor(dir, "sibling.ex")
    {ctx, source_window, sibling_window, sibling} = open_review_split(ctx, dir)
    a = open_task(ctx, "Draft A")
    send_keys_sync(ctx, "<Esc><Esc>q")
    b = open_task(ctx, "Draft B, unsent")
    refute a.task == b.task
    task_change(ctx, b, "first\nsecond\nTHIRD", "c")

    review = open_conversation_review(ctx)
    assert Buffer.content(review) =~ "L3:1"

    send_keys_sync(ctx, "<SPC>ar")
    assert ^review = await_review(ctx, :open)
    assert :ok = Buffer.move_to(ctx.buffer, {0, 0})
    assert :ok = Buffer.insert_text(ctx.buffer, "new first line\n")
    assert Buffer.content(review) =~ "L3:1"

    folded = fold_ordinary_panes(ctx, [{source_window, 0, 3}, {sibling_window, 0, 2}])
    assert FoldMap.folded?(folded.map[source_window].fold_map, 3)
    sibling_fold = folded.map[sibling_window].fold_map
    assert FoldMap.folded?(sibling_fold, 1)

    jumped = send_keys_sync(ctx, "<CR>")
    assert jumped.workspace.keymap_scope == :editor
    assert active_window_buffer(ctx) == ctx.buffer
    assert active_buffer(ctx) == ctx.buffer
    assert buffer_cursor(ctx) == {3, 0}
    assert %{active: ^source_window, map: windows} = jumped.workspace.windows
    assert %Window{cursor: {3, 0}, fold_map: source_fold} = windows[source_window]
    refute FoldMap.folded?(source_fold, 3)

    assert %Window{content: {:buffer, ^sibling}, cursor: {0, 2}, fold_map: ^sibling_fold} =
             windows[sibling_window]

    assert Buffer.content(sibling) == @original
    assert Buffer.content(ctx.buffer) == "new first line\nfirst\nsecond\nTHIRD"
    assert Buffer.dirty?(ctx.buffer)
    assert {[_], _, {0, 0, _}} = Buffer.task_review_entries(ctx.buffer, b.task)

    returned = send_keys_sync(ctx, "<SPC>av")
    assert Conversations.focused_id(returned) == b.task
    assert returned.workspace.agent_ui.panel.prompt_buffer == b.prompt
    assert Buffer.content(b.prompt) == "Draft B, unsent"
    assert Buffer.content(a.prompt) == "Draft A"
    refute {:user, "Draft B, unsent"} in Session.messages(b.session)
  end

  test "a cold local conversation restores its unsent draft and reviews only its own saved change",
       %{tmp_dir: dir} do
    path = Path.join(dir, "review.ex")
    File.write!(path, @original)
    swap_dir = Path.join(dir, "swap")
    source = start_supervised!({Buffer, file_path: path, swap_dir: swap_dir}, id: :cold_source)
    first_id = make_ref()
    opts = cold_restore_options(dir)
    before = start_editor("", [child_id: first_id] ++ opts)
    assert :ok = MingaEditor.open_file(before.editor, path)
    assert active_window_buffer(before) == source

    split = send_keys_sync(before, "2l:vsplit<CR>")
    [left, right] = WindowTree.leaves(split.workspace.windows.tree)

    send_gui_action(
      before,
      {:focus_window, right, split.workspace.windows.map[right].accessibility_generation}
    )

    send_keys_sync(before, "j0l")

    draft = "Never sent to the provider"
    %{task: id, session: previous} = open_task(before, draft)

    wait_until(
      before,
      fn _ ->
        match?({:ok, _, %{text: ^draft}}, SessionStore.read_presentation(id))
      end,
      observe: [previous]
    )

    # Both tasks have undecided edits in the same file, and both source panes show it.
    change(source, "FIRST\nsecond\nthird", "foreign edit", "other-task")
    change(source, "FIRST\nSECOND\nthird", "own rejected edit", id)
    assert {:ok, rejected, {:minga, ^id}, 1} = Buffer.prepare_review(source, :latest)
    assert {:ok, [_]} = Buffer.decide_review(source, rejected, :reject_preserving_cursor)
    change(source, "FIRST\nsecond\nTHIRD", "own edit", id)
    assert :ok = Buffer.save(source)

    snapshot = Capture.snapshot(editor_state(before))
    assert snapshot.active_pane == 2
    assert :ok = Minga.Session.save(snapshot, session_dir: opts[:session_dir], project_root: dir)
    assert :ok = stop_supervised(first_id)
    assert :ok = stop_supervised(:cold_source)
    down = Process.monitor(previous)
    assert :ok = SessionManager.stop_session(opts[:agent_session_manager], id)
    assert_receive {:DOWN, ^down, :process, ^previous, _}
    assert {:error, :not_found} = SessionManager.get_session(opts[:agent_session_manager], id)
    assert {:ok, _record} = SessionStore.load_recoverable(id)

    reopened_source =
      start_supervised!({Buffer, file_path: path, swap_dir: swap_dir}, id: :reopened_source)

    assert {[_], _, {0, 0, _}} = Buffer.task_review_entries(reopened_source, "other-task")

    restored = start_editor("", opts)
    observe_review_completions(restored)

    ready = wait_until(restored, &match?([_], &1.workspace.buffers.list))
    assert Conversations.focused_id(ready) == id

    ready =
      wait_until(restored, fn state ->
        match?(%{request: {:ready, _, _}}, state.workspace.agent_ui.draft_save)
      end)

    assert PromptBuffer.prompt_text(ready.workspace.agent_ui) == draft

    session = Conversations.session(ready)
    refute session == previous
    assert Session.session_id(session) == id
    refute {:user, draft} in Session.messages(session)
    [restored_left, restored_right, _chat] = WindowTree.leaves(ready.workspace.windows.tree)
    left_cursor = split.workspace.windows.map[left].cursor
    assert ready.workspace.windows.map[restored_left].cursor == left_cursor
    assert ready.workspace.windows.map[restored_right].cursor == {1, 1}

    review = open_conversation_review(restored)

    assert {review_state, {^review, _, ^restored_right}} =
             TaskReviewWorkflow.focused(editor_state(restored))

    assert review_state.task == id
    assert Buffer.content(review) =~ "L3:1 replaced"
    assert Buffer.content(review) =~ "Rejected · 1 change"

    {_id, ^review, _, restored_view, _, _} =
      TaskReviewWorkflow.document(editor_state(restored).workspace)

    summary_node = Enum.find(restored_view.nodes, &(&1.kind == :summary))
    assert Enum.map_join(summary_node.fields, & &1.text) =~ "1 file · +2 −2"
    refute Buffer.content(review) =~ "FIRST"

    jumped = send_keys_sync(restored, "<CR>")
    assert jumped.workspace.windows.active == restored_right
    assert Buffer.cursor(active_window_buffer(restored)) == {2, 0}
    assert jumped.workspace.windows.map[restored_left].cursor == left_cursor
    assert File.read!(path) == "FIRST\nsecond\nTHIRD"
  end

  defp cold_restore_options(dir) do
    [
      empty: true,
      project_root: dir,
      session_dir: Path.join(dir, "sessions"),
      capabilities: %Capabilities{frontend_type: :native_gui, semantic_ui: true},
      agent_provider_module: Minga.Test.SessionMockProvider,
      # Both editors reach the same private sessions, which keep their artifacts out of the application-wide store.
      agent_session_manager: start_session_manager(),
      agent_arrival_budget_ms: 4_000
    ]
  end

  test "a stale Talk footer cannot open the next conversation's Review", %{tmp_dir: dir} do
    ctx = start_conversation_editor(dir, "review.ex")
    a = open_task(ctx, "Draft A")
    %{pane_target: {talk_a, generation_a}} = chat_model(editor_state(ctx))
    send_keys_sync(ctx, "<Esc><Esc>q")

    b = open_task(ctx, "Draft B")
    refute a.task == b.task
    task_change(ctx, b, "first\nsecond\nTHIRD", "B's change")
    %{pane_target: {talk_b, generation_b}} = chat_model(editor_state(ctx))
    refute generation_a == generation_b

    rejected = [
      "#{talk_a}:#{generation_a}",
      "#{talk_b}:#{generation_a}",
      "#{talk_b}:#{generation_b}:extra",
      "+#{talk_b}:#{generation_b}",
      "#{talk_b}:+#{generation_b}",
      "0:#{generation_b}",
      "65536:#{generation_b}",
      "#{talk_b}:0",
      "#{talk_b}:18446744073709551616"
    ]

    for target <- rejected do
      state = send_talk_review(ctx, target)
      refute EffectScheduler.active_activity?(state.effect_scheduler, :task_review)
      state = editor_state(ctx)
      assert Conversations.focused_id(state) == b.task
      refute TaskReviewWorkflow.document(state.workspace)
    end

    {file, %Window{accessibility_generation: file_generation}} =
      Windows.find_by_buffer(editor_state(ctx).workspace.windows, ctx.buffer)

    state = send_gui_action_sync(ctx, {:focus_window, file, file_generation})
    assert %{pane_target: {^talk_b, ^generation_b}, pane_label: :unfocused} = chat_model(state)

    review = open_conversation_review(ctx)
    assert {%TaskReview{task: task}, _} = TaskReviewWorkflow.focused(editor_state(ctx))
    assert task == b.task
    assert Buffer.content(review) =~ "L3:1"

    assert Conversations.focused_id(send_keys_sync(ctx, "q")) == b.task
    send_keys_sync(ctx, "<SPC>ar")
    _keyboard_review = await_review(ctx, :open)
    assert {%TaskReview{task: ^task}, _} = TaskReviewWorkflow.focused(editor_state(ctx))
  end

  test "the Talk footer opens the exact Review from a conversation started at project home",
       %{tmp_dir: dir} do
    path = Path.join(dir, "review.ex")
    File.write!(path, @original)

    ctx =
      start_editor("",
        empty: true,
        project_root: dir,
        shell: :traditional,
        options_server: start_supervised!({Options, name: nil}),
        capabilities: %Capabilities{frontend_type: :native_gui, semantic_ui: true},
        agent_provider_module: Minga.Test.StubProvider,
        agent_arrival_budget_ms: 4_000
      )

    observe_review_completions(ctx)
    assert active_window_buffer(ctx) == nil
    task = open_task(ctx, "Check another file")
    windows = editor_state(ctx).workspace.windows
    assert {talk, _} = Windows.find_conversation(windows, task.task)
    assert WindowTree.leaves(windows.tree) == [talk]

    source = start_supervised!({Buffer, file_path: path, events_registry: ctx.events_registry})
    changed = "first\nsecond\nTHIRD"
    change(source, changed, "whole-window edit", task.task)
    assert :ok = Buffer.save(source)
    notify_task_file(ctx, task, path, @original, changed, "whole-window edit", "edit")

    review = open_conversation_review(ctx)
    assert {model, {^review, _, ^talk}} = TaskReviewWorkflow.focused(editor_state(ctx))
    assert model.task == task.task
    assert {{^source, _}, ^path, {2, 0}, _, _} = TaskReview.selected(model)
    assert Buffer.content(review) =~ "review.ex"

    returned = send_key_sync(ctx, 9, 0)
    assert Conversations.focused_id(returned) == task.task
    assert ^review = open_conversation_review(ctx)

    go_to = semantic_review_target(ctx, :task_review_jump)
    jumped = send_semantic_review(ctx, go_to)
    assert active_window_buffer(ctx) == source
    assert Buffer.cursor(source) == {2, 0}
    source_window = jumped.workspace.windows.active

    assert Conversations.focused_id(send_keys_sync(ctx, "<SPC>av")) == task.task
    assert ^review = open_conversation_review(ctx)
    assert {_, {^review, _, ^source_window}} = TaskReviewWorkflow.focused(editor_state(ctx))

    old_close = semantic_review_target(ctx, :task_review_close)
    closed = send_keys_sync(ctx, "q")
    assert Conversations.focused_id(closed) == task.task
    assert closed.workspace.windows.active == talk

    reopened = open_conversation_review(ctx)
    close = semantic_review_target(ctx, :task_review_close)
    keep = semantic_review_target(ctx, :task_review_keep)
    reject = semantic_review_target(ctx, :task_review_reject)
    monitor = Process.monitor(reopened)

    assert Conversations.focused_id(send_key_sync(ctx, 9, 0)) == task.task

    for action <- [old_close, keep, reject] do
      state = send_semantic_review(ctx, action)
      assert Conversations.focused_id(state) == task.task
      assert {_, ^reopened, _, _, _, _} = TaskReviewWorkflow.document(state.workspace)
    end

    refute EffectScheduler.active_activity?(editor_state(ctx).effect_scheduler, :task_review)
    assert {[_], _, {0, 0, _}} = Buffer.task_review_entries(source, task.task)

    closed = send_semantic_review(ctx, close)
    assert Conversations.focused_id(closed) == task.task
    assert closed.workspace.windows.active == talk
    assert Buffer.content(task.prompt) == "Check another file"
    assert_receive {:DOWN, ^monitor, :process, ^reopened, :shutdown}
  end

  test "an empty Review opens beside its launcher and stays there when the first new file arrives",
       %{tmp_dir: dir} do
    ctx = start_conversation_editor(dir, "sibling.ex")
    {ctx, launch, _sibling, _} = open_review_split(ctx, dir)
    task = open_task(ctx, "Review a new edit")
    before = editor_state(ctx).workspace.windows
    assert {talk, _} = Windows.find_conversation(before, task.task)

    review = open_conversation_review(ctx)
    empty = editor_state(ctx)
    id = empty.workspace.windows.active
    assert Buffer.content(review) =~ "Nothing to review."
    %{editor_area: {_, _, width, _}, window_layouts: layouts} = Layout.compute(empty)
    sidebar = layouts[id].total
    assert elem(sidebar, 0) == elem(layouts[launch].total, 0)
    assert elem(sidebar, 1) < elem(layouts[launch].total, 1)
    assert elem(sidebar, 2) < width
    assert {:ok, tree} = WindowTree.close(empty.workspace.windows.tree, id)
    assert tree == before.tree

    path = Path.join(dir, "new.ex")

    created =
      start_supervised!(
        {Buffer, file_path: path, allow_missing: true, events_registry: ctx.events_registry}
      )

    assert {:ok, _receipt} =
             Buffer.conditional_mutate(
               created,
               :absent,
               {:create, "created\n"},
               {:buffer, path},
               {:minga, task.task, "create"}
             )

    notify_task_file(ctx, task, path, :absent, "created\n", "create", "write")

    active =
      wait_until(ctx, fn state ->
        match?(
          {%TaskReview{pending: [_]}, {^review, ^id, ^launch}},
          TaskReviewWorkflow.focused(state)
        )
      end)

    assert Buffer.content(review) =~ "new.ex  new · 1"
    {^id, ^review, _, view, _, _} = TaskReviewWorkflow.document(active.workspace)
    summary_node = Enum.find(view.nodes, &(&1.kind == :summary))
    assert Enum.map_join(summary_node.fields, & &1.text) =~ "+1 −0"
    assert active.workspace.windows.active == id
    assert active.workspace.windows.tree == empty.workspace.windows.tree
    assert Layout.compute(active).window_layouts[id].total == sidebar

    closed = send_keys_sync(ctx, "q")
    assert closed.workspace.windows.active == talk
    assert Conversations.focused_id(closed) == task.task
  end

  test "Go to uses the visible sibling rather than replacing the dirty launcher", %{tmp_dir: dir} do
    ctx = start_conversation_editor(dir, "sibling.ex")
    {ctx, launch, sibling_window, sibling} = open_review_split(ctx, dir)
    task = open_task(ctx, "Keep this draft")
    launcher_path = Buffer.file_path(ctx.buffer)
    sibling_path = Buffer.file_path(sibling)
    change(ctx.buffer, "first\nsecond\nTHIRD", "launcher change", task.task)
    saved_launcher = File.read!(launcher_path)
    assert {:ok, 0} = Buffer.set_option(ctx.buffer, :auto_save_delay_ms, 0)
    assert :ok = Buffer.move_to(ctx.buffer, {0, 0})
    assert :ok = Buffer.insert_text(ctx.buffer, "my edits\n")
    suffix = "\n" <> Enum.map_join(1..75, "\n", &"line #{&1}") <> "\nlast"
    assert :ok = Buffer.move_to(sibling, {2, 5})
    assert :ok = Buffer.insert_text(sibling, suffix)
    assert :ok = Buffer.save(sibling)
    change(sibling, "FIRST\nsecond\nthird" <> suffix, "sibling first change", task.task)

    change(
      sibling,
      "FIRST\nsecond\nthird" <> String.replace_suffix(suffix, "last", "LAST"),
      "sibling second change",
      task.task
    )

    review = open_conversation_review(ctx)
    opened = editor_state(ctx)

    assert %{^launch => %{path: ^launcher_path, ordinal: 1, total: 3}, ^sibling_window => nil} =
             review_headers(opened, [launch, sibling_window])

    review_window = opened.workspace.windows.active
    first_sibling = send_keys_sync(ctx, "]h")
    assert first_sibling.workspace.windows.active == review_window
    assert first_sibling.workspace.windows.map[sibling_window].viewport.top == 0

    assert %{^launch => nil, ^sibling_window => %{path: ^sibling_path, ordinal: 2, total: 3}} =
             review_headers(first_sibling, [launch, sibling_window])

    moved = send_keys_sync(ctx, "]h")
    assert moved.workspace.windows.active == review_window
    assert moved.workspace.windows.map[sibling_window].viewport.top > 0

    assert %{^launch => nil, ^sibling_window => %{path: ^sibling_path, ordinal: 3, total: 3}} =
             review_headers(moved, [launch, sibling_window])

    assert Buffer.content(review) =~ "L79:1 replaced"
    before = editor_state(ctx).workspace.windows

    jumped = send_keys_sync(ctx, "<CR>")
    assert jumped.workspace.windows.active == sibling_window
    assert active_window_buffer(ctx) == sibling
    assert Buffer.cursor(sibling) == {78, 0}

    assert %{^launch => nil, ^sibling_window => %{path: ^sibling_path, ordinal: 3, total: 3}} =
             review_headers(jumped, [launch, sibling_window])

    assert jumped.workspace.windows.map[launch] == before.map[launch]
    assert Buffer.content(ctx.buffer) == "my edits\nfirst\nsecond\nTHIRD"
    assert Buffer.dirty?(ctx.buffer)
    assert File.read!(launcher_path) == saved_launcher

    assert Conversations.focused_id(send_keys_sync(ctx, "<SPC>av")) == task.task
    assert Buffer.content(task.prompt) == "Keep this draft"
    assert ^review = open_conversation_review(ctx)

    back_selected = send_keys_sync(ctx, "[h[h")

    assert back_selected.workspace.windows.active == review_window

    assert %{^launch => %{path: ^launcher_path, ordinal: 1, total: 3}, ^sibling_window => nil} =
             review_headers(back_selected, [launch, sibling_window])

    back = send_keys_sync(ctx, "<CR>")
    assert back.workspace.windows.active == launch
    assert buffer_cursor(ctx) == {3, 0}

    assert %{^launch => %{path: ^launcher_path, ordinal: 1, total: 3}, ^sibling_window => nil} =
             review_headers(back, [launch, sibling_window])

    assert Buffer.dirty?(ctx.buffer)
    assert File.read!(launcher_path) == saved_launcher
  end

  test "the selected source shows signed rows without changing its sibling, text or cursor", %{
    tmp_dir: dir
  } do
    ctx = start_review_editor(dir)
    buffer = ctx.buffer
    assert {:ok, false} = Buffer.set_option(buffer, :wrap, false)
    change(buffer, "FIRST\nsecond\nthird", "a")
    change(buffer, "FIRST\nsecond\nTHIRD", "b")
    split = send_keys_sync(ctx, "gg0:vsplit<CR>")
    %Windows{active: source, map: map} = split.workspace.windows
    [sibling] = Map.keys(Map.delete(map, source))
    cursor = Buffer.cursor(buffer)
    base_decorations = Buffer.decorations(buffer)

    send_keys_sync(ctx, "<SPC>ar")
    review = await_review(ctx, :open)
    opened = await_source_projection(ctx)
    selected = Enum.find(review_models(opened), &(&1.window_id == source))
    ordinary = Enum.find(review_models(opened), &(&1.window_id == sibling))
    [ghost] = Enum.filter(selected.rows, &(&1.row_type == :virtual_line))
    live = Enum.find(selected.rows, &(&1.row_type == :normal and &1.buf_line == 0))

    assert ghost.text == "first"
    assert Row.source_lines(ghost) == 0
    assert live.text == "FIRST"
    assert selected.gutter.review_marks == %{ghost.row_id => :removed, live.row_id => :added}

    for row <- [ghost, live] do
      assert Enum.any?(row.spans, &(&1.bg != 0 and &1.end_col > Unicode.display_width(row.text)))
    end

    assert Enum.all?(ordinary.rows, &(&1.row_type == :normal))
    assert ordinary.gutter.review_marks == %{}
    assert Buffer.content(buffer) == "FIRST\nsecond\nTHIRD"
    assert Buffer.decorations(buffer).virtual_texts == base_decorations.virtual_texts

    assert Buffer.decorations(buffer).generated_row_backgrounds ==
             base_decorations.generated_row_backgrounds

    assert Buffer.cursor(buffer) == cursor
    assert opened.workspace.windows.map[sibling].cursor == map[sibling].cursor

    window = opened.workspace.windows.map[source]
    {_, _, width, height} = Layout.compute(opened).window_layouts[source].content
    dims = {height, width, 3}
    assert HitTest.position(opened, buffer, window, 0, 0, 0, dims) == :miss
    assert HitTest.position(opened, buffer, window, 1, 0, 0, dims) == {:position, {0, 0}}

    send_keys_sync(ctx, "=")
    assert ^review = await_review(ctx, :diff)
    expanded = editor_state(ctx)
    assert Buffer.content(review) =~ "- first"
    same_source = Enum.find(review_models(expanded), &(&1.window_id == source))
    assert same_source.gutter.review_marks == selected.gutter.review_marks

    send_keys_sync(ctx, "]h")
    next = await_source_projection(ctx)
    next_source = Enum.find(review_models(next), &(&1.window_id == source))

    assert [%{text: "third", buf_line: 2}] =
             Enum.filter(next_source.rows, &(&1.row_type == :virtual_line))

    refute Buffer.content(review) =~ "- first"
    refute Map.has_key?(next_source.gutter.review_marks, ghost.row_id)

    # An edit between the captured projection and paint must not resurrect it.
    assert :ok = Buffer.move_to(buffer, {0, 0})
    assert :ok = Buffer.insert_text(buffer, "my line\n")
    snapshot = Buffer.render_snapshot(buffer, 0, 0)
    stale = BufferDecorations.compose_window(next, next.workspace.windows.map[source], snapshot)
    assert stale.virtual_texts == snapshot.decorations.virtual_texts
    assert stale.generated_row_backgrounds == snapshot.decorations.generated_row_backgrounds

    refreshed = await_source_projection(ctx)
    rebased = Enum.find(review_models(refreshed), &(&1.window_id == source))

    assert [%{text: "third", buf_line: 3}] =
             Enum.filter(rebased.rows, &(&1.row_type == :virtual_line))

    assert Buffer.content(buffer) == "my line\nFIRST\nsecond\nTHIRD"
  end

  test "explicitly reopening the selected hunk reveals it after the source scrolls away", %{
    tmp_dir: dir
  } do
    ctx = start_review_editor(dir, input_only: false)
    source = active_window_id(ctx)
    buffer = ctx.buffer
    tail = "\n" <> String.duplicate("body\n", 75) <> "last"
    assert :ok = Buffer.move_to(buffer, {2, 5})
    assert :ok = Buffer.insert_text(buffer, tail)
    assert :ok = Buffer.save(buffer)
    path = Buffer.file_path(buffer)
    change(buffer, @original <> String.replace_suffix(tail, "last", "LAST"), "tail")

    send_keys_sync(ctx, "<SPC>ar")
    review = await_review(ctx, :open)
    review_window = active_window_id(ctx)
    send_keys_sync(ctx, "<CR>gg")
    assert active_window_id(ctx) == source
    wait_until(ctx, &(&1.workspace.windows.map[source].viewport.top == 0))
    assert Buffer.cursor(buffer) == {0, 0}

    send_keys_sync(ctx, "<SPC>ar")
    assert ^review = await_review(ctx, :open)
    reopened = editor_state(ctx)
    assert reopened.workspace.windows.active == review_window
    assert reopened.workspace.windows.map[source].viewport.top > 0
    assert Buffer.cursor(buffer) == {0, 0}
    assert %{^source => %{path: ^path, ordinal: 1, total: 1}} = review_headers(reopened, [source])
  end

  test "a user edit relocates the selected offer without reopening or moving keyboard focus", %{
    tmp_dir: dir
  } do
    ctx = start_review_editor(dir)
    buffer = ctx.buffer
    change(buffer, "first\nsecond\nTHIRD", "change")
    send_keys_sync(ctx, "<SPC>ar")
    review = await_review(ctx, :open)
    {before, {^review, id, source}} = TaskReviewWorkflow.focused(editor_state(ctx))
    assert {{^buffer, unit}, path, {2, 0}, old_offer, _} = TaskReview.selected(before)

    assert :ok = Buffer.move_to(buffer, {0, 0})
    assert :ok = Buffer.insert_text(buffer, "my line\n")

    refreshed =
      wait_until(ctx, fn state ->
        # The generated buffer may already contain the refreshed text while
        # this editor state still describes the previous offer.
        case TaskReviewWorkflow.focused(state) do
          {model, {^review, ^id, ^source}} ->
            match?({_, _, _, offer, _} when offer != old_offer, TaskReview.selected(model))

          _ ->
            false
        end
      end)

    {after_edit, _} = TaskReviewWorkflow.focused(refreshed)
    assert {{^buffer, ^unit}, ^path, {3, 0}, new_offer, _} = TaskReview.selected(after_edit)
    refute old_offer == new_offer
    assert Buffer.content(review) =~ "L4:1 replaced"

    assert %{^source => %{path: ^path, ordinal: 1, total: 1}} =
             review_headers(refreshed, [source])

    assert :ok = Buffer.save(buffer)
    send_review_decision(ctx, "n")
    assert ^review = await_review(ctx, :decide)
    assert Buffer.content(review) =~ "1 file · +1 −1"
    assert File.read!(path) == "my line\nfirst\nsecond\nthird"

    send_keys_sync(ctx, "q")
    assert active_window_buffer(ctx) == buffer
    send_keys_sync(ctx, "<SPC>ar")
    reopened = await_review(ctx, :open)
    assert reopened != review
    assert Buffer.content(reopened) =~ "Rejected 1"
    assert Buffer.content(reopened) =~ "1 file · +1 −1"
  end

  test "Ex review lists its changes in the quickfix drawer, and the list survives closing it", %{
    tmp_dir: dir
  } do
    ctx = start_review_editor(dir)
    change(ctx.buffer, "FIRST\nsecond\nthird", "a")
    change(ctx.buffer, "FIRST\nsecond\nTHIRD", "b")
    send_keys_sync(ctx, ":Minga review<CR>")
    assert await_review(ctx, :open_with_quickfix) == ctx.buffer

    state = editor_state(ctx)
    assert MingaEditor.FocusOwner.derive(state).surface == :quickfix
    assert state.interaction.quickfix.origin == ":Minga review"
    assert MingaEditor.Quickfix.size(state.interaction.quickfix) == 2

    send_keys_sync(ctx, "q")
    refute MingaEditor.FocusOwner.derive(editor_state(ctx)).surface == :quickfix
    send_keys_sync(ctx, "]q]q")
    assert active_window_buffer(ctx) == ctx.buffer
    assert buffer_cursor(ctx) == {2, 0}
    send_keys_sync(ctx, "[q")
    assert buffer_cursor(ctx) == {0, 0}
    assert Buffer.content(ctx.buffer) == "FIRST\nsecond\nTHIRD"

    send_keys_sync(ctx, ":cdo normal x<CR>")
    assert Buffer.content(ctx.buffer) == "IRST\nsecond\nHIRD"
  end

  defp start_conversation_editor(dir, file_name \\ "review.ex") do
    path = Path.join(dir, file_name)
    File.write!(path, @original)
    options = start_supervised!({Options, name: nil})

    ctx =
      start_editor(@original,
        file_path: path,
        project_root: dir,
        rendering: :disabled,
        shell: :traditional,
        options_server: options,
        keep_observer: fn _, _ -> :unproven end,
        capabilities: %Capabilities{frontend_type: :native_gui, semantic_ui: true},
        agent_provider_module: Minga.Test.StubProvider,
        agent_arrival_budget_ms: 4_000
      )

    observe_review_completions(ctx)
    ctx
  end

  defp open_task(ctx, draft) do
    send_keys_sync(ctx, "<SPC>atReview #{draft}")
    submit_new_task(ctx)

    ready =
      wait_until(ctx, fn state ->
        session = Conversations.session(state)

        is_pid(session) and
          match?(
            %{
              connection: %{provider_phase: :running, target: %{session: ^session}},
              draft_save: %{target: {^session, _}, request: {:ready, _, _}}
            },
            state.workspace.agent_ui
          )
      end)

    session = Conversations.session(ready)
    prompt = ready.workspace.agent_ui.panel.prompt_buffer

    send_keys_sync(ctx, "i#{draft}")
    assert Buffer.content(prompt) == draft

    %{
      task: Conversations.focused_id(ready),
      prompt: prompt,
      session: session
    }
  end

  defp open_conversation_review(ctx) do
    %{pane_target: {talk, generation}} = chat_model(editor_state(ctx))
    send_talk_review(ctx, "#{talk}:#{generation}")
    review = await_review(ctx, :open)
    assert Buffer.buffer_name(review) == "*minga-review*"
    review
  end

  defp send_talk_review(ctx, target) do
    name = "task_review_open:" <> target
    opcode = Minga.Protocol.Opcodes.gui_action()
    action = Minga.Protocol.Opcodes.gui_action_execute_command()

    assert {:ok, {:gui_action, intent}} =
             MingaEditor.Frontend.Protocol.decode_event(
               <<opcode, action, byte_size(name)::16, name::binary>>
             )

    send_gui_action_sync(ctx, intent)
  end

  defp open_review_split(ctx, dir) do
    path = Path.join(dir, "review.ex")
    File.write!(path, @original)
    assert :ok = MingaEditor.open_file(ctx.editor, path)
    buffer = active_window_buffer(ctx)
    sibling = ctx.buffer
    split = send_keys_sync(ctx, ":vsplit<CR>")
    %Windows{active: source, map: map} = split.workspace.windows
    [other] = Map.keys(Map.delete(map, source))

    send_gui_action_sync(ctx, {:focus_window, other, map[other].accessibility_generation})

    Call.replace_state(ctx.editor, fn state ->
      buffers = Buffers.switch_to_pid(state.workspace.buffers, sibling)
      MingaEditor.BufferActivation.activate(state, buffers, notify_shell?: false)
    end)

    send_keys_sync(ctx, "2l")
    assert active_window_buffer(ctx) == sibling

    state = editor_state(ctx)
    generation = state.workspace.windows.map[source].accessibility_generation
    send_gui_action_sync(ctx, {:focus_window, source, generation})
    assert active_window_buffer(ctx) == buffer
    {%{ctx | buffer: buffer}, source, other, sibling}
  end

  @spec review_headers(MingaEditor.State.t(), [Window.id()]) ::
          %{Window.id() => Minga.RenderModel.Window.review_source() | nil}
  defp review_headers(state, windows) do
    for model <- review_models(state), model.window_id in windows, into: %{} do
      {model.window_id, model.review_source}
    end
  end

  defp review_models(state) do
    state = RenderPipeline.compute_layout(state)
    {scrolls, input} = run_scroll_stage(state, Layout.get(state))
    {contents, _cursor, _input} = Content.build_content(input, scrolls)

    for %{models: models} <- contents, model <- models, do: model
  end

  defp fold_ordinary_panes(ctx, ranges) do
    state =
      Call.replace_state(ctx.editor, fn state ->
        windows =
          Enum.reduce(ranges, state.workspace.windows, fn {window, first, last}, windows ->
            windows
            |> Windows.set_extension_fold_ranges(window, [FoldRange.new!(first, last)], [])
            |> Windows.fold_at(window, first, [])
          end)

        %{state | workspace: SessionState.set_windows(state.workspace, windows)}
      end)

    state.workspace.windows
  end

  defp task_change(ctx, task, text, step) do
    path = Buffer.file_path(ctx.buffer)
    before = Buffer.content(ctx.buffer)
    change(ctx.buffer, text, step, task.task)
    notify_task_file(ctx, task, path, before, text, step, "edit")
  end

  defp notify_task_file(ctx, task, path, before, text, step, tool) do
    %{connection: %{conversation: generation}} = Session.editor_snapshot(task.session)
    event = {:file_changed, generation, path, before, text, step, tool}
    send(ctx.editor, {:agent_event, task.session, event})
    editor_state(ctx)
  end

  defp start_review_editor(dir, opts \\ []) do
    path = Path.join(dir, "review.ex")
    File.write!(path, @original)

    opts =
      opts
      |> Keyword.put_new(:input_only, true)
      |> Keyword.put_new(:file_path, path)
      |> Keyword.put_new(:keep_observer, fn _, _ -> :unproven end)

    ctx = start_editor(@original, opts)
    connect_review(ctx)
    observe_review_completions(ctx)
    ctx
  end

  defp start_native_review_editor(dir) do
    start_review_editor(dir,
      project_root: dir,
      width: 180,
      height: 40,
      capabilities: %Capabilities{frontend_type: :native_gui, semantic_ui: true}
    )
  end

  defp review_modeline_data(ctx) do
    state = editor_state(ctx)
    StatusBarData.with_modeline_segments(StatusBarData.from_state(state), state.appearance.theme)
  end

  defp review_modeline_segment(ctx, id) do
    %{left: left, right: right} = review_modeline_data(ctx).common.status.modeline_segments
    Enum.find(left ++ right, &(&1.id == id))
  end

  defp encoded_modeline_action(ctx, command) do
    packet =
      StatusBarEncoder.encode_command(%StatusBar{
        content_kind: :buffer,
        data: review_modeline_data(ctx).common.status
      })

    [target] = Regex.run(~r/task_review_selection:#{command}:(?:\d+:){6}\d+/, packet)
    target
  end

  defp click_modeline(ctx, target) do
    send(ctx.editor, {:minga_input, {:gui_action, {:execute_command, target}}})
    editor_state(ctx)
  end

  defp assert_review_diagnostics(ctx, uri) do
    state = editor_state(ctx)
    assert DiagnosticsDrawerWorkflow.focused?(state)
    drawer = TraditionalState.diagnostics_drawer(state.shell_runtime.state)
    assert {_, buffer, _, ^uri, _} = DiagnosticsDrawer.source(drawer)
    assert buffer == ctx.buffer

    assert {_,
            {{_, {1, 1}, :error, "Only in the reviewed file", _},
             {_, {1, 1}, :warning, "Only in the reviewed file", _}}} =
             DiagnosticsDrawer.publication(drawer)
  end

  defp connect_review(ctx, task \\ @task) do
    connection = %ConnectionSnapshot{
      target: ConnectionTarget.new(self(), task, nil, make_ref()),
      credential_readiness: :configured,
      model_selection: nil,
      provider_phase: :running,
      operation: :idle,
      problem: nil
    }

    Call.replace_state(ctx.editor, fn state ->
      ui = UIState.project_connection(state.workspace.agent_ui, connection)
      Workflow.install_agent_ui(state, ui)
    end)
  end

  defp add_background_review_buffer(ctx, dir, name \\ "background.ex") do
    path = Path.join(dir, name)
    File.write!(path, "background")

    other =
      start_supervised!({Buffer, file_path: path, events_registry: ctx.events_registry},
        id: {:background, path}
      )

    Call.replace_state(ctx.editor, fn state ->
      buffers = Buffers.add_background(state.workspace.buffers, other)
      %{state | workspace: SessionState.set_buffers(state.workspace, buffers)}
    end)

    other
  end

  defp review_pointer_target(ctx, review, label) do
    {_, {^review, window, _}} = TaskReviewWorkflow.focused(editor_state(ctx))
    %{content: content, version: version, sequence: sequence} = Buffer.text_snapshot(review)

    {line, text, byte} =
      content
      |> String.split("\n")
      |> Enum.with_index()
      |> Enum.find_value(fn {row, index} ->
        case :binary.match(row, label) do
          {start, _} -> {index, row, start}
          :nomatch -> nil
        end
      end)

    row_id = Row.stable_id(:normal, line)
    row = %Row{row_id: row_id, row_type: :normal, buf_line: line, text: text, spans: []}
    offsets = SourceOffsetMap.new(text, text, Decorations.new(), line)
    visual = VisualRow.new(row, offsets, 0, Unicode.display_width(text), 0)

    presentation =
      TextPresentation.new(
        window,
        review,
        version,
        :displayed,
        {:windowed, {visual}},
        1,
        sequence
      )

    utf16 = SourceOffsetMap.source_to_composed_utf16(offsets, byte, :start)

    assert {:ok, %TextTarget{} = target} =
             TextPresentation.resolve(presentation, 0, row_id, utf16)

    event =
      TextEvent.new(%{
        window_id: window,
        presentation_id: 1,
        row_index: 0,
        row_id: row_id,
        utf16_offset: utf16,
        button: :left,
        mods: 0,
        event_type: :press,
        click_count: 1,
        scroll_x: 0,
        scroll_y: 0
      })

    {event, target}
  end

  # HeadlessPort has no frontend interaction index, so dispatch through the same
  # mouse ingress once the retained semantic resolver has produced the target.
  defp click_review(ctx, {event, target}) do
    Call.replace_state(ctx.editor, &Mouse.handle_text_event(&1, event, target))
  end

  defp semantic_review_target(ctx, command) do
    {id, _, _, view, _, _} = TaskReviewWorkflow.document(editor_state(ctx).workspace)

    {node, field} =
      Enum.find_value(view.nodes, fn node ->
        case Enum.find_index(node.fields, &(&1.action == {:command, command})) do
          nil -> nil
          index -> {node, index}
        end
      end)

    {id, view.generation, node.line, field, view.offer}
  end

  defp review_decision_action(ctx, key) do
    command =
      Map.fetch!(
        %{
          "y" => :task_review_keep,
          "n" => :task_review_reject,
          "Y" => :task_review_keep_all,
          "=" => :task_review_diff
        },
        key
      )

    {id, generation, _, _, offer} = semantic_review_target(ctx, command)
    {:task_review_action, id, generation, offer, {:decision, command}}
  end

  defp send_review_decision(ctx, key) do
    send(ctx.editor, {:minga_input, {:gui_action, review_decision_action(ctx, key)}})
    editor_state(ctx)
  end

  defp send_semantic_review(ctx, {id, generation, line, field, offer}) do
    send_gui_action_sync(ctx, {:task_review_action, id, generation, offer, {:press, line, field}})
  end

  defp click_semantic_review(ctx, {id, generation, line, field, offer}) do
    Call.replace_state(
      ctx.editor,
      &TaskReviewWorkflow.press(&1, id, generation, line, field, offer)
    )
  end

  defp change(buffer, text, step, task \\ @task) do
    path = Buffer.file_path(buffer)
    {before, version} = Buffer.content_with_version(buffer)
    expected = FileMutation.revision(before, version, {:buffer, path})

    assert {:ok, _receipt} =
             Buffer.conditional_mutate(
               buffer,
               expected,
               {:replace, text},
               {:buffer, path},
               {:minga, task, step}
             )
  end

  defp observe_review_completions(%{editor: editor}) do
    owner = self()

    observe = fn
      acc,
      {:in,
       {:effect_lifecycle,
        %Outcome{request: %{id: id, effect: %TaskReviewWorkflow{action: :open}}, value: :running}}},
      _state ->
        send(owner, {:review_started, editor, id})
        acc

      acc,
      {:in,
       {:effect_result, _,
        %Outcome{
          request: %{id: id, effect: %TaskReviewWorkflow{action: action}},
          value: {:completed, _}
        }}},
      _state ->
        action = if is_tuple(action), do: elem(action, 0), else: action
        send(owner, {:review_finished, editor, id, action})
        acc

      acc, _event, _state ->
        acc
    end

    assert :ok = :sys.install(editor, {observe, nil})
  end

  defp pause_deferred_review(ctx) do
    owner = self()
    gate = make_ref()
    scheduler = editor_state(ctx).effect_scheduler
    source = %Minga.Events.BufferEvent{buffer: ctx.buffer, path: Buffer.file_path(ctx.buffer)}

    intercept = fn
      :key,
      {:in,
       {:minga_input,
        {:gui_action, {:task_review_action, _, _, _, {:decision, :task_review_keep}}}}},
      _name ->
        # Queue the history event before the decision worker can return.
        send(self(), {:minga_event, :buffer_review_changed, source})
        :decision

      :decision,
      {:in,
       {:effect_result, _,
        %Outcome{request: %{effect: %TaskReviewWorkflow{action: {:decide, _, _, _}}}}}},
      _name ->
        # This snapshot precedes the retry message that applying the decision enqueues.
        send(self(), {:system, {owner, gate}, :get_state})
        :refresh

      :refresh, {:in, {:retry_task_review_refresh, _tab}}, _name ->
        # Same sender as finalize: the scheduler must now report its lane idle.
        send(
          owner,
          {:review_before_refresh, gate,
           EffectScheduler.active_activity?(scheduler, :task_review)}
        )

        receive do
          {:continue_review_refresh, ^gate} -> :done
        after
          wait_timeout() -> exit(:missing_review_refresh_release)
        end

      step, _event, _name ->
        step
    end

    assert :ok = :sys.install(ctx.editor, {intercept, :key})
    gate
  end

  defp await_source_projection(ctx) do
    wait_until(ctx, fn state ->
      projection = TaskReviewWorkflow.source_projection(state.workspace)

      projection != nil and
        projection.version == Buffer.version(projection.buffer)
    end)
  end

  defp await_review(ctx, expected) do
    editor = ctx.editor

    assert_receive {:review_finished, ^editor, id, ^expected}

    case expected do
      :open ->
        assert_received({:review_started, ^editor, ^id})

        state =
          wait_until(ctx, fn state ->
            TaskReviewWorkflow.focused(state) != nil
          end)

        {_, {buffer, _, _}} = TaskReviewWorkflow.focused(state)
        buffer

      :open_with_quickfix ->
        wait_until(ctx, fn state ->
          MingaEditor.FocusOwner.derive(state).surface == :quickfix and
            match?({:task_review, _, _, _}, state.interaction.quickfix.source)
        end)

        active_window_buffer(ctx)

      _ ->
        active_window_buffer(ctx)
    end
  end

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
