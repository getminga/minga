defmodule MingaEditor.Shell.Traditional.TaskReviewWorkflowTest do
  use ExUnit.Case, async: true

  import MingaEditor.RenderPipeline.TestHelpers, only: [base_state: 1, run_scroll_stage: 2]

  alias Minga.Buffer
  alias Minga.Buffer.FileMutation
  alias Minga.Diagnostics
  alias Minga.Diagnostics.Diagnostic
  alias Minga.Frontend.Adapter.GUI.StatusBarEncoder
  alias Minga.LSP.SyncServer
  alias Minga.RenderModel.UI.StatusBar
  alias Minga.Config.Options
  alias Minga.Core.Decorations
  alias Minga.Editing.Fold.Range, as: FoldRange
  alias Minga.Events
  alias Minga.Test.ScopedInputHelpers
  alias MingaAgent.Session.{ConnectionSnapshot, ConnectionTarget}
  alias MingaEditor.Agent.{TaskReview, UIState}
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Extension.Sidebar
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.Input.Router
  alias MingaEditor.Mouse.Target.Text, as: TextTarget
  alias MingaEditor.Quickfix
  alias MingaEditor.QuickfixWorkflow
  alias MingaEditor.RenderPipeline
  alias MingaEditor.RenderPipeline.Content
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.StatusBar.Data, as: StatusData
  alias MingaEditor.UI.Panel.MessageStore

  alias MingaEditor.Shell.Traditional.{
    DiagnosticsDrawer,
    DiagnosticsDrawerWorkflow,
    HoverPopupWorkflow,
    ModelineInspection
  }

  alias MingaEditor.Shell.Traditional.{
    InFileReview,
    NoticeWorkflow,
    QuickfixDrawerWorkflow,
    TaskReviewWorkflow,
    Workflow
  }

  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State.Frontend
  alias MingaEditor.Viewport

  alias MingaEditor.State.{
    Appearance,
    Buffers,
    Conversation,
    Conversations,
    ExtensionSurfaces,
    Interaction,
    Tab,
    TabBar,
    Windows
  }

  alias MingaEditor.StatusBar.Data, as: StatusBarData
  alias MingaEditor.UI.Theme

  alias MingaEditor.{
    BufferActivation,
    DisplayMap,
    FoldMap,
    Layout,
    PromptUI,
    TabWorkflow,
    Window,
    WindowFocus,
    WindowTree
  }

  @task "review-workflow"
  @original "first\nsecond\nthird"
  @first "FIRST\nsecond\nthird"
  @both "FIRST\nsecond\nTHIRD"

  setup_all do
    events = __MODULE__.Events
    options = __MODULE__.Options
    sidebar = __MODULE__.Sidebar
    start_supervised!({Events, name: events})
    start_supervised!({Options, name: options})
    start_supervised!({Sidebar, name: sidebar, notify: false})
    %{events: events, options: options, sidebar: sidebar}
  end

  setup %{events: events, options: options, sidebar: sidebar} = tags do
    dir = Minga.Test.TempDir.create!()
    swap_dir = if tags[:working_copy], do: nil, else: Path.join(dir, "swap")
    tasks = start_supervised!({Task.Supervisor, []})
    scheduler = start_supervised!({EffectScheduler, task_supervisor: tasks})
    assert :ok = EffectScheduler.attach(scheduler, self())

    ctx = %{dir: dir, swap_dir: swap_dir, events: events, options: options}
    buffer = file_buffer(ctx, "review.ex", Map.get(tags, :initial_source, @original))

    state =
      base_state(
        buffer: buffer,
        effect_scheduler: scheduler,
        events_registry: events,
        sidebar_registry: sidebar
      )

    shell =
      TraditionalState.install_tab_bar(
        state.shell_runtime.state,
        TabBar.new(Tab.new_file(1, "review.ex"))
      )

    state = %{
      state
      | interaction: Interaction.new(options_server: options),
        extension_surfaces:
          ExtensionSurfaces.install_events_registry(state.extension_surfaces, events),
        shell_runtime: Runtime.install_traditional_state(state.shell_runtime, shell)
    }

    Map.merge(ctx, %{state: connect(state), buffer: buffer})
  end

  for handoff <- [:focus, :focus_round_trip, :close, :connection, :tab_round_trip, :buffer] do
    @tag :working_copy
    test "a deferred manual reopen does not survive a #{handoff} handoff", ctx do
      %{state: state, buffer: buffer} = ctx

      {state, next} =
        if unquote(handoff) == :buffer do
          next = file_buffer(ctx, "next.ex", "another")
          {add_background(state, next), next}
        else
          {state, nil}
        end

      edit(buffer, @first, "one")
      {state, review, window, source} = open_review(state)
      edit(buffer, @both, "two")

      # The completed inventory still owns the review lane until the editor applies it.
      state = TaskReviewWorkflow.source_changed(state, source_event(buffer))
      refresh = candidate(state, :refresh)
      waiting = TaskReviewWorkflow.open(state)
      refute NoticeWorkflow.message(waiting) == "Task review failed: :queue_full"
      assert MingaEditor.UI.NotificationCenter.newest_error(waiting.feedback.notifications) == nil

      handed_off =
        case unquote(handoff) do
          :focus ->
            waiting
            |> WindowFocus.focus(source)
            |> Router.route_key(?i, 0)
            |> TaskReviewWorkflow.sync_cursor()

          :focus_round_trip ->
            away = waiting |> WindowFocus.focus(source) |> TaskReviewWorkflow.sync_cursor()
            assert away.workspace.buffers.active == buffer
            WindowFocus.focus(away, window)

          :close ->
            TaskReviewWorkflow.close(waiting)

          :connection ->
            connect(waiting)

          :tab_round_trip ->
            tab = Runtime.active_tab(waiting.shell_runtime).id
            returned = waiting |> TabWorkflow.leave_to_home() |> TabWorkflow.switch(tab)
            assert Runtime.active_tab(returned.shell_runtime).id == tab
            returned

          :buffer ->
            buffers = Buffers.switch_to_pid(waiting.workspace.buffers, next)

            waiting
            |> BufferActivation.activate(buffers, replace_window_content?: true)
            |> TaskReviewWorkflow.sync_cursor()
        end

      expected_focus = handed_off.workspace.windows.active
      expected_buffer = handed_off.workspace.buffers.active

      if unquote(handoff) == :buffer, do: assert(expected_focus == window)

      assert expected_buffer ==
               (case unquote(handoff) do
                  action when action in [:focus, :close] -> buffer
                  :buffer -> next
                  _ -> review
                end)

      settled = handed_off |> apply_candidate(refresh) |> settle()
      refute TaskReviewWorkflow.pending?(settled)
      assert settled.workspace.windows.active == expected_focus
      assert settled.workspace.buffers.active == expected_buffer

      refute_received {:effect_lifecycle,
                       %Outcome{request: %{effect: %TaskReviewWorkflow{action: :open}}}}

      if unquote(handoff) == :focus do
        assert Minga.Editing.mode(settled) == :insert
        settled = Router.route_key(settled, 27, 0)
        {_state, reopened, _, _} = open_review(settled)
        assert Buffer.content(reopened) =~ "L3:1 replaced"
      else
        if unquote(handoff) in [:close, :buffer], do: refute(TaskReviewWorkflow.focused(settled))
        {_state, reopened, _, _} = open_review(settled)
        assert Buffer.content(reopened) =~ "L3:1 replaced"
      end
    end
  end

  for handoff <- [:close, :change_target] do
    @tag :working_copy
    test "a deferred refresh no longer blocks after #{handoff}", %{state: state, buffer: buffer} do
      edit(buffer, @first, "one")
      edit(buffer, @both, "two")
      {state, review, _, _} = open_review(state)
      state = TaskReviewWorkflow.navigate(state, :next) |> settle()
      state = decision(state, :task_review_keep)
      keep = candidate(state, :decide)
      state = TaskReviewWorkflow.source_changed(state, source_event(buffer))
      between = apply_candidate(state, keep)
      assert TaskReviewWorkflow.pending?(between)
      refute EffectScheduler.active_activity?(state.effect_scheduler, :task_review)

      canceled =
        case unquote(handoff) do
          :close -> TaskReviewWorkflow.close(between)
          :change_target -> connect(between, "another-task")
        end

      refute TaskReviewWorkflow.pending?(canceled)
      assert_receive {:retry_task_review_refresh, 1}
      settled = canceled |> TaskReviewWorkflow.retry_refresh(1) |> settle()
      refute TaskReviewWorkflow.pending?(settled)

      assert settled.workspace.buffers.active ==
               if(unquote(handoff) == :close, do: buffer, else: review)

      assert Buffer.content(buffer) == @both
      assert {[_], _, {1, 0, _}} = Buffer.task_review_entries(buffer, @task)
    end
  end

  test "an explicit reopen deferred behind inventory coalesces, and an obsolete Reject cannot leave Insert or decide the replacement",
       %{state: state, buffer: buffer} = ctx do
    replacement = file_buffer(ctx, "replacement.ex", @original)
    state = add_background(state, replacement)
    change(buffer, @first, "old")
    {state, review, _, source} = open_review(state)
    old = semantic_target(state, :task_review_reject)
    old_text = Buffer.content(review)
    state = state |> decision(:task_review_reject) |> finish(:decide) |> settle()
    assert Buffer.content(buffer) == @original

    change(replacement, @first, "replacement")
    state = TaskReviewWorkflow.timeline_edited(state)
    refresh = candidate(state, :refresh)
    state = state |> TaskReviewWorkflow.open() |> TaskReviewWorkflow.open()
    refute NoticeWorkflow.message(state) == "Task review failed: :queue_full"
    assert MingaEditor.UI.NotificationCenter.newest_error(state.feedback.notifications) == nil
    state = apply_candidate(state, refresh)
    assert_receive {:retry_task_review_refresh, 1}
    state = state |> TaskReviewWorkflow.retry_refresh(1) |> finish(:open) |> settle()

    refute_received {:effect_lifecycle,
                     %Outcome{request: %{effect: %TaskReviewWorkflow{action: :open}}}}

    assert {_, {^review, _, ^source}} = TaskReviewWorkflow.focused(state)
    assert old_text =~ "L1:1 replaced"
    assert Buffer.content(review) =~ "L1:1 replaced"
    refute Buffer.content(review) =~ "Passt."

    keep = semantic_target(state, :task_review_keep)
    insert = state |> WindowFocus.focus(source) |> Router.route_key(?i, 0)
    assert Minga.Editing.mode(insert) == :insert
    refused = press(insert, old)
    assert Minga.Editing.mode(refused) == :insert
    assert refused.workspace.buffers.active == buffer
    assert {[_], _, {0, 0, _}} = Buffer.task_review_entries(replacement, @task)
    kept = press(refused, keep)
    assert Minga.Editing.mode(kept) == :normal
    kept = kept |> finish(:decide) |> settle()
    assert kept.workspace.buffers.active == review
    assert Buffer.content(buffer) == @original
    assert Buffer.content(replacement) == @first
    assert {[], nil, {1, 0, _}} = Buffer.task_review_entries(replacement, @task)
  end

  test "Reject asks to save a dirty source without changing the file or dropping its parked edit",
       %{state: state, buffer: buffer} do
    change(buffer, @first, "committed")
    assert :ok = Buffer.insert_text(buffer, "> ")
    path = Buffer.file_path(buffer)
    {unsaved, version} = Buffer.content_with_version(buffer)
    identity = {:buffer, path}
    revision = FileMutation.revision(unsaved, version, identity)
    test = self()

    parked =
      Task.async(fn ->
        Buffer.conditional_mutate(
          buffer,
          revision,
          {:edit, [{"third", "THIRD"}]},
          identity,
          {:minga, @task, "parked"},
          on_wait: fn ^buffer -> send(test, {:parked, self()}) end
        )
      end)

    assert_receive {:parked, pid} when pid == parked.pid
    {opened, _, _, _} = open_review(state)
    refused = opened |> decision(:task_review_reject) |> finish(:decide) |> settle()

    assert NoticeWorkflow.message(refused) =~ "Save the file and try Reject again."
    assert Buffer.content_with_version(buffer) == {unsaved, version}
    assert File.read!(path) == @first
    assert {[_], _, {0, 0, _}} = Buffer.task_review_entries(buffer, @task)

    assert :ok = Buffer.save(buffer)

    assert {:ok, %FileMutation.Receipt{waited?: true}} =
             Task.await(parked, Application.fetch_env!(:ex_unit, :assert_receive_timeout))

    assert File.read!(path) == String.replace(unsaved, "third", "THIRD")
  end

  test "Reject refuses a stale source revision even when the selected change is still pending",
       %{state: state, buffer: buffer} do
    change(buffer, @first, "selected")
    {opened, _, _, _} = open_review(state)
    change(buffer, @both, "new", "another-task")
    assert {[_], _, {0, 0, _}} = Buffer.task_review_entries(buffer, @task)

    refused = opened |> decision(:task_review_reject) |> finish(:decide) |> settle()

    assert NoticeWorkflow.message(refused) =~ "The file or its review changed."
    assert Buffer.content(buffer) == @both
    assert File.read!(Buffer.file_path(buffer)) == @both
    assert {[_], _, {0, 0, _}} = Buffer.task_review_entries(buffer, @task)
  end

  @tag :working_copy
  test "a captured Reject key continues the pending New conversation leader without deciding the change",
       %{state: state, buffer: buffer} do
    edit(buffer, @first, "a")
    {state, _, _, _} = open_review(state)
    action = key_action(state, :task_review_reject)

    started =
      state
      |> Router.route_key(?\s, 0)
      |> Router.route_key(?a, 0)
      |> GuiActionHandler.dispatch(action)

    refute PromptUI.open?(started)
    assert is_binary(Conversations.focused_id(started))
    refute Conversations.focused_id(started) == Conversations.focused_id(state)
    assert Buffer.content(buffer) == @first
    assert {[_], _, {0, 0, _}} = Buffer.task_review_entries(buffer, @task)
  end

  @tag :working_copy
  test "a captured Reject is ordinary input during a terminal CUA space leader",
       %{state: state, buffer: buffer, options: options} do
    state = %{
      state
      | interaction: Interaction.new(editing_model: :cua, options_server: options),
        frontend: Frontend.new(backend: :tui, rendering: :disabled)
    }

    edit(buffer, @first, "a")
    {state, _, _, _} = open_review(state)
    action = key_action(state, :task_review_reject)

    pending = Router.route_key(state, ?\s, 0)
    assert MingaEditor.Input.CUA.TUISpaceLeader.pending?(pending)
    continued = GuiActionHandler.dispatch(pending, action)
    refute MingaEditor.Input.CUA.TUISpaceLeader.pending?(continued)
    assert {[_], _, {0, 0, _}} = Buffer.task_review_entries(buffer, @task)

    started =
      continued
      |> Router.route_key(?\s, 0)
      |> Router.route_key(?a, 0)
      |> GuiActionHandler.dispatch(action)

    refute PromptUI.open?(started)
    assert is_binary(Conversations.focused_id(started))
    refute Conversations.focused_id(started) == Conversations.focused_id(continued)
    assert Buffer.content(buffer) == @first
    assert {[_], _, {0, 0, _}} = Buffer.task_review_entries(buffer, @task)
  end

  test "painted selection and fresh actions decide only the offered unit, ignoring stale or blank fields",
       %{state: state, buffer: buffer} do
    edit(buffer, @first, "a")
    edit(buffer, @both, "b")
    assert :ok = Buffer.save(buffer)
    {state, review, window, _} = open_review(state)
    old_reject = semantic_target(state, :task_review_reject)
    {model, _} = TaskReviewWorkflow.focused(state)
    [_, {last, _, {2, 0}, _, _}] = model.pending
    {^window, ^review, version, view, _, _} = TaskReviewWorkflow.document(state.workspace)
    {^version, sequence} = Buffer.sync_revision(review)

    target =
      TextTarget.new(%{
        window_id: window,
        buffer: review,
        source_version: version,
        source_sequence: sequence,
        line: Map.fetch!(view.changes, last),
        byte: 0,
        painted_source?: true
      })

    leader = Router.route_key(state, ?\s, 0)
    assert Minga.Editing.in_leader?(leader)
    assert {:handled, selected} = TaskReviewWorkflow.press(leader, target, 1)
    selected = settle(selected)
    refute Minga.Editing.in_leader?(selected)
    assert {model, _} = TaskReviewWorkflow.focused(selected)
    assert {^last, _, {2, 0}, _, _} = TaskReview.selected(model)

    {id, generation, _, _, offer} = old_reject
    assert press(selected, old_reject) == selected

    assert TaskReviewWorkflow.decide_presented(selected, id, generation, offer, :task_review_keep) ==
             selected

    assert {[_first, _third], _, {0, 0, _}} = Buffer.task_review_entries(buffer, @task)

    {id, generation, line, field, offer} = semantic_target(selected, :task_review_keep_all)
    blank = press(selected, {id, generation, line, field - 1, offer})
    refute PromptUI.open?(blank)
    prompted = press(blank, {id, generation, line, field + 1, offer})
    assert PromptUI.open?(prompted)
    %{shell_runtime: %{state: %{modal: {:prompt, %{prompt_ui: prompt}}}}} = prompted

    target = %MingaEditor.Target{
      surface: :command_completion,
      intent: :accept,
      generation: prompt.generation,
      item_id: "No"
    }

    canceled = GuiActionHandler.dispatch(prompted, target)
    refute PromptUI.open?(canceled)
    assert {[_first, _third], _, {0, 0, _}} = Buffer.task_review_entries(buffer, @task)

    rejected =
      canceled
      |> press(semantic_target(canceled, :task_review_reject))
      |> finish(:decide)
      |> settle()

    assert Buffer.content(buffer) == @first
    assert {[_first], _, {0, 1, _}} = Buffer.task_review_entries(buffer, @task)
    assert rejected.workspace.buffers.active == review
    jumped = press(rejected, semantic_target(rejected, :task_review_jump))
    assert jumped.workspace.buffers.active == buffer
    assert Buffer.cursor(buffer) == {0, 0}
  end

  test "a delayed reopen preserves newer painted selection, but a new connection resets it", %{
    state: state,
    buffer: buffer
  } do
    edit(buffer, @first, "a")
    edit(buffer, @both, "b")
    {state, review, id, _} = open_review(state)
    {initial, _} = TaskReviewWorkflow.focused(state)
    assert {first, _, {0, 0}, _, _} = TaskReview.selected(initial)
    {^id, ^review, version, view, _, _} = TaskReviewWorkflow.document(state.workspace)
    {^version, sequence} = Buffer.sync_revision(review)
    [_, {last, _, {2, 0}, _, _}] = initial.pending
    line = Map.fetch!(view.changes, last)

    target =
      TextTarget.new(%{
        window_id: id,
        buffer: review,
        source_version: version,
        source_sequence: sequence,
        line: line,
        byte: 0,
        painted_source?: true
      })

    state = TaskReviewWorkflow.open(state)
    inventory = candidate(state, :open)
    assert {:handled, selected} = TaskReviewWorkflow.press(state, target, 1)
    {model, _} = TaskReviewWorkflow.focused(selected)
    assert {^last, _, {2, 0}, _, _} = TaskReview.selected(model)
    refreshed = selected |> apply_candidate(inventory) |> settle()
    assert {model, {^review, _, _}} = TaskReviewWorkflow.focused(refreshed)
    assert {^last, _, {2, 0}, _, _} = TaskReview.selected(model)
    {reconnected, ^review, _, _} = open_review(connect(refreshed))
    {model, _} = TaskReviewWorkflow.focused(reconnected)
    assert {^first, _, {0, 0}, _, _} = TaskReview.selected(model)
  end

  @tag :working_copy
  test "an empty Review opens in the sidebar before its file and stays there as work arrives and is decided",
       %{state: state, buffer: buffer} do
    {state, review, window, source} = open_review(state)
    assert Buffer.content(review) =~ "Nothing to review."

    assert {:split, :vertical, {:leaf, ^window}, {:leaf, ^source}, _} =
             state.workspace.windows.tree

    tree = state.workspace.windows.tree
    {_, _, show_line, _, _} = semantic_target(state, :agent_tasks)
    {id, generation, new_line, field, offer} = semantic_target(state, :agent_new_task)
    assert Buffer.cursor(review) == {show_line, 0}

    state =
      Enum.reduce(
        [
          previous: show_line,
          next: new_line,
          next: new_line,
          previous: show_line,
          next: new_line
        ],
        state,
        fn {direction, line}, current ->
          moved = TaskReviewWorkflow.step_row(current, direction)
          assert Buffer.cursor(review) == {line, 0}
          assert Windows.active_struct(moved.workspace.windows).cursor == {line, 0}
          moved
        end
      )

    edit(buffer, @first, "one")

    arrived =
      state
      |> TaskReviewWorkflow.timeline_edited()
      |> finish(:refresh)
      |> settle()

    refute Buffer.content(review) =~ "Nothing to review."
    assert arrived.workspace.windows.tree == tree

    stale_recovery = {:task_review_action, id, generation, offer, {:press, new_line, field}}
    assert GuiActionHandler.dispatch(arrived, stale_recovery) == arrived

    jumped = TaskReviewWorkflow.jump(arrived) |> settle()
    assert jumped.workspace.buffers.active == buffer
    assert Buffer.cursor(buffer) == {0, 0}
    assert Buffer.content(buffer) == @first

    decided =
      jumped
      |> WindowFocus.focus(window)
      |> TaskReviewWorkflow.navigate(:next)
      |> settle()
      |> decision(:task_review_keep)
      |> finish(:decide)
      |> settle()

    assert {[], _, _} = Buffer.task_review_entries(buffer, @task)
    assert decided.workspace.windows.tree == tree
  end

  test "closing invalidates an admitted reopen even when focus returns to the same file", %{
    state: state,
    buffer: buffer
  } do
    edit(buffer, @first, "a")
    {state, review, window, source} = open_review(state)
    state = TaskReviewWorkflow.jump(state) |> settle()
    assert state.workspace.buffers.active == buffer
    state = TaskReviewWorkflow.open(state)
    inventory = candidate(state, :open)
    closed = state |> WindowFocus.focus(window) |> TaskReviewWorkflow.close()
    tree = closed.workspace.windows.tree
    settled = closed |> apply_candidate(inventory) |> settle()
    assert settled.workspace.windows.tree == tree
    assert settled.workspace.windows.active == source
    assert settled.workspace.buffers.active == buffer
    {_state, reopened, _, _} = open_review(settled)
    refute reopened == review
    assert Buffer.content(reopened) =~ "L1:1"
  end

  test "changed-file comparison opens and rejects only that file's signed change",
       %{state: state, buffer: buffer} = ctx do
    second = file_buffer(ctx, "second.ex", "background")
    state = add_background(state, second)
    edit(buffer, @first, "first")
    change(second, "SECOND", "second")
    path = Buffer.file_path(second)
    state = state |> TaskReviewWorkflow.open_file(path) |> finish(:open_file) |> settle()
    assert {model, {review, _, _}} = TaskReviewWorkflow.focused(state)
    track_review(review)
    assert {{^second, _}, ^path, _, _, _} = TaskReview.selected(model)
    assert Buffer.content(review) =~ "- background"
    assert Buffer.content(review) =~ "+ SECOND"
    state |> decision(:task_review_reject) |> finish(:decide) |> settle()
    assert Buffer.content(second) == "background"
    assert Buffer.content(buffer) == @first
  end

  test "Review fit applies only to the measured pane and current document", %{
    state: state,
    buffer: buffer
  } do
    edit(buffer, @first, "fit")
    {state, review, id, parent} = open_review(state)
    {^id, ^review, _, view, _, selected} = TaskReviewWorkflow.document(state.workspace)
    source_viewport = state.workspace.windows.map[parent].viewport
    assert TaskReviewWorkflow.fit(state, id, view.generation + 1, 35, 8) == state
    assert TaskReviewWorkflow.fit(state, parent, view.generation, 35, 8) == state
    fitted = TaskReviewWorkflow.fit(state, id, view.generation, 35, 8)
    assert %{rows: 8, cols: 35, reserved: 0} = fitted.workspace.windows.map[id].viewport
    assert fitted.workspace.windows.map[parent].viewport == source_viewport
    assert {^id, ^review, _, ^view, _, ^selected} = TaskReviewWorkflow.document(fitted.workspace)
  end

  test "fresh presented Diff keys toggle without entering the pointer click series", %{
    state: state,
    buffer: buffer
  } do
    edit(buffer, @first, "a")
    {state, review, _, _} = open_review(state)
    old = key_action(state, :task_review_diff)
    mouse = state.workspace.mouse
    opened = state |> GuiActionHandler.dispatch(old) |> finish(:diff) |> settle()
    assert Buffer.content(review) =~ "+ FIRST"
    assert opened.workspace.mouse == mouse
    assert GuiActionHandler.dispatch(opened, old) == opened
    assert Buffer.content(review) =~ "+ FIRST"
    closed = decision(opened, :task_review_diff)
    refute Buffer.content(review) =~ "+ FIRST"
    assert closed.workspace.mouse == mouse
  end

  test "restyling an open diff changes its colors, not its text version or cursor", %{
    state: state,
    buffer: buffer
  } do
    edit(buffer, @first, "a")
    {state, review, _, _} = open_review(state)
    state = state |> decision(:task_review_diff) |> finish(:diff) |> settle()
    {text, version} = Buffer.content_with_version(review)
    cursor = Buffer.cursor(review)
    assert text =~ "+ FIRST"
    added = elem(cursor, 0) + 3
    state = restyle(state, :astrodark)
    dark = Buffer.decorations(review)
    state = restyle(state, :catppuccin_latte)
    light = Buffer.decorations(review)

    assert Decorations.generated_row_background(dark, elem(cursor, 0)) !=
             Decorations.generated_row_background(light, elem(cursor, 0))

    [dark_sign | _] = Enum.sort_by(Decorations.highlights_for_line(dark, added), & &1.start)
    [light_sign | _] = Enum.sort_by(Decorations.highlights_for_line(light, added), & &1.start)
    refute dark_sign.style.fg == light_sign.style.fg
    assert Buffer.content_with_version(review) == {text, version}
    assert Buffer.cursor(review) == cursor
    assert state.workspace.buffers.active == review
  end

  @tag :working_copy
  test "acknowledging a Keep outside Review updates its mounted tree", %{
    state: state,
    buffer: buffer
  } do
    session = state.workspace.agent_ui.connection.target.session

    entry =
      MingaEditor.Agent.Tasks.Entry.new(session, 1, 10)
      |> MingaEditor.Agent.Tasks.Entry.bind_conversation(@task)
      |> Map.put(:turns, 1)

    tasks = %{state.agent_connection.tasks | entries: %{session => entry}}
    state = %{state | agent_connection: %{state.agent_connection | tasks: tasks}}

    edit(buffer, @first, "a")
    {state, review, _, _} = open_review(state)
    refute Buffer.content(review) =~ "Passt."
    keep_buffer(buffer)

    state
    |> TaskReviewWorkflow.source_changed(source_event(buffer))
    |> finish(:refresh)
    |> settle()

    text = Buffer.content(review)
    assert text =~ "Kept 1 · Rejected 0"
    assert text =~ "✓ #{Buffer.file_path(buffer)}  kept"
    assert [_] = :binary.matches(text, "Passt.")
  end

  @tag :working_copy
  test "a late Keep retires the closed quickfix entry without moving the source cursor", %{
    state: state,
    buffer: buffer
  } do
    edit(buffer, @first, "a")

    state =
      state
      |> TaskReviewWorkflow.open_quickfix()
      |> finish(:open_with_quickfix)
      |> QuickfixDrawerWorkflow.close()

    assert [_] = Quickfix.entries(state.interaction.quickfix)
    assert :ok = Buffer.move_to(buffer, {2, 0})
    keep_buffer(buffer)

    state =
      state
      |> TaskReviewWorkflow.source_changed(source_event(buffer))
      |> finish(:refresh)
      |> settle()

    assert Quickfix.entries(state.interaction.quickfix) == []
    stepped = QuickfixWorkflow.step(state, :next)
    assert NoticeWorkflow.message(stepped) == "The quickfix list is empty"
    assert Buffer.cursor(buffer) == {2, 0}
    assert stepped.workspace.buffers.active == buffer
  end

  test "quickfix Reject retires exact listed units, preserving another task's same-line change",
       %{state: state, buffer: buffer} do
    edit(buffer, "First\nsecond\nthird", "a")
    edit(buffer, "FirsT\nsecond\nthird", "other", "independent")
    edit(buffer, "FirsT\nsecond\nTHIRD", "b")
    assert :ok = Buffer.save(buffer)

    state =
      state
      |> TaskReviewWorkflow.open_quickfix()
      |> finish(:open_with_quickfix)
      |> QuickfixDrawerWorkflow.close()

    state |> QuickfixWorkflow.each("Minga reject") |> finish(:decide) |> settle()
    assert Buffer.content(buffer) == "firsT\nsecond\nthird"
    assert File.read!(Buffer.file_path(buffer)) == "firsT\nsecond\nthird"
    assert {[], nil, {0, 2, _}} = Buffer.task_review_entries(buffer, @task)
    assert {[_], _, {0, 0, _}} = Buffer.task_review_entries(buffer, "independent")
  end

  test "canceling a Quickfix Reject releases only the later file, while busy locations never wait",
       %{state: state, buffer: buffer} = ctx do
    change(buffer, @first, "first")
    later = file_buffer(ctx, "z-later.ex", "later")
    change(later, "later edited", "later")
    path = Buffer.file_path(buffer)
    later_path = Buffer.file_path(later)

    state =
      state
      |> add_background(later)
      |> TaskReviewWorkflow.open_quickfix()
      |> finish(:open_with_quickfix)
      |> QuickfixDrawerWorkflow.close()

    controller = self()

    Minga.Test.Call.replace_state(buffer, fn state ->
      put_in(state.local_persistence.file_system_options, controller: controller)
    end)

    deciding = QuickfixWorkflow.each(state, "Minga reject")
    scheduler = state.effect_scheduler
    assert_receive {:effect_lifecycle, %Outcome{request: %{id: id}, value: :running}}
    assert_receive {:local_save_before_commit, ^buffer, _temp, ^path}

    try do
      assert InFileReview.rejecting_buffer?(deciding, later)
      list = deciding.interaction.quickfix
      assert [{^path, _, _}, {^later_path, _, _}] = Quickfix.entries(list)

      move = Task.async(fn -> QuickfixWorkflow.jump(deciding, list.id, 0) end)
      assert {:error, _} = Task.await(move, 1_000)

      assert :ok = EffectScheduler.cancel(scheduler, id)

      assert_receive {:effect_result, ^scheduler,
                      %Outcome{request: %{id: ^id}, value: {:canceled, _}} = canceled}

      state = apply_candidate(deciding, canceled)
      refute EffectScheduler.admitted?(scheduler, id)
      refute InFileReview.rejecting_buffer?(state, later)
      assert {:ok, visited} = QuickfixWorkflow.jump(state, list.id, 1)
      assert visited.workspace.buffers.active == later

      # The originating Buffer is busy, not the picker or the editor's UI.
      state = GuiActionHandler.dispatch(state, {:execute_command, "enter_eval"})
      assert state.workspace.editing.mode == :eval
      assert MingaEditor.Shell.Traditional.InFileReview.rejecting_buffer?(state, buffer)
      assert File.read!(path) == @first

      send(buffer, :continue_local_save_commit)
      assert_receive {:review_writer_settled, owner, receipts}

      state = TaskReviewWorkflow.writer_settled(state, owner, receipts)
      refute MingaEditor.Shell.Traditional.InFileReview.rejecting_buffer?(state, buffer)
      assert MessageStore.newest_matching(state.render.message_store, :info, path) != nil
      assert File.read!(path) == @original
      assert File.read!(later_path) == "later edited"
    after
      send(buffer, :continue_local_save_commit)
    end
  end

  for origin <- [:manual, :conversation] do
    test "Enter keeps #{origin} Review focused while its exact source is writing Reject",
         %{state: state, buffer: buffer} do
      state =
        if unquote(origin) == :conversation do
          {state, _prompt} = conversation(state, "Review this task")
          state
        else
          state
        end

      change(buffer, @first, "first")
      {state, review, _, _} = open_review(state)
      path = Buffer.file_path(buffer)
      controller = self()

      Minga.Test.Call.replace_state(
        buffer,
        &put_in(&1.local_persistence.file_system_options, controller: controller)
      )

      deciding = decision(state, :task_review_reject)
      assert_receive {:local_save_before_commit, ^buffer, _, ^path}

      try do
        enter = Task.async(fn -> MingaEditor.Input.TaskReview.handle_key(deciding, 13, 0) end)
        assert {:handled, stayed} = Task.await(enter, 1_000)
        assert {_, {^review, _, _}} = TaskReviewWorkflow.focused(stayed)
        assert NoticeWorkflow.message(stayed) == "The review location is unavailable"
        assert File.read!(path) == @first
      after
        send(buffer, :continue_local_save_commit)
      end
    end
  end

  test "dismissing Task Review does not wait for a Reject writing the parent Buffer",
       %{state: state, buffer: buffer} do
    change(buffer, @first, "first")
    {state, _, _, _} = open_review(state)
    path = Buffer.file_path(buffer)
    controller = self()

    Minga.Test.Call.replace_state(
      buffer,
      &put_in(&1.local_persistence.file_system_options, controller: controller)
    )

    deciding = decision(state, :task_review_reject)
    assert_receive {:local_save_before_commit, ^buffer, _, ^path}

    try do
      close = Task.async(fn -> TaskReviewWorkflow.close(deciding) end)

      closed =
        case Task.yield(close, 1_000) do
          {:ok, closed} -> closed
          nil -> flunk(inspect(Process.info(close.pid, :current_stacktrace)))
        end

      assert TaskReviewWorkflow.focused(closed) == nil
      assert closed.workspace.buffers.active == buffer
      assert File.read!(path) == @first
    after
      send(buffer, :continue_local_save_commit)
    end
  end

  test "a hidden task-review completion records the unconfirmed write by its admitted path once",
       %{state: state, buffer: buffer} do
    change(buffer, @first, "first")
    path = Buffer.file_path(buffer)

    state =
      state
      |> TaskReviewWorkflow.open_quickfix()
      |> finish(:open_with_quickfix)
      |> QuickfixDrawerWorkflow.close()

    Minga.Test.Call.replace_state(buffer, fn state ->
      put_in(state.local_persistence.file_system_options, fail_at: :commit_receipt)
    end)

    deciding = QuickfixWorkflow.each(state, "Minga reject")
    completed = candidate(deciding, :decide)
    hidden = TabWorkflow.leave_to_home(deciding)
    decided = apply_candidate(hidden, completed)

    receipt = "Reject: #{path}. Could not confirm the write. Check the file before retrying."
    source_rows = :gb_trees.values(decided.render.message_store.rows)
    assert [%{text: ^receipt}] = Enum.filter(source_rows, &(&1.text == receipt))
    refute Enum.any?(source_rows, &(&1.text == "Rejected Minga changes in #{path}."))
    assert File.read!(path) == @original
  end

  test "quickfix Reject reports a blocked unit and still writes the independent reversal",
       %{state: state, buffer: buffer} do
    edit(buffer, @first, "first")
    edit(buffer, @both, "third")

    assert {:ok, _} =
             Buffer.replace_byte_range_if_version(buffer, Buffer.version(buffer), {0, 1}, 1, "!")

    assert :ok = Buffer.save(buffer)

    state =
      state
      |> TaskReviewWorkflow.open_quickfix()
      |> finish(:open_with_quickfix)
      |> QuickfixDrawerWorkflow.close()

    assert [_, _] = Quickfix.entries(state.interaction.quickfix)
    decided = state |> QuickfixWorkflow.each("Minga reject") |> finish(:decide) |> settle()

    assert NoticeWorkflow.message(decided) ==
             "Review not confirmed in 1 file."

    assert MessageStore.newest_matching(
             decided.render.message_store,
             :warning,
             "Your edit overlaps a selected change."
           ) != nil

    assert File.read!(Buffer.file_path(buffer)) == "F!RST\nsecond\nthird"
    assert Buffer.content(buffer) == "F!RST\nsecond\nthird"
    assert {[_], _, {0, 1, _}} = Buffer.task_review_entries(buffer, @task)
  end

  test "quickfix Reject counts unique failed files and includes each file's next action",
       %{state: state, buffer: buffer} = ctx do
    dirty = file_buffer(ctx, "z-dirty.ex", "original")
    change(dirty, "MINGA", "dirty")
    assert :ok = Buffer.insert_text(dirty, "unsaved ")
    edit(buffer, @first, "first")
    edit(buffer, @both, "third")

    for row <- [0, 2] do
      assert {:ok, _} =
               Buffer.replace_byte_range_if_version(
                 buffer,
                 Buffer.version(buffer),
                 {row, 1},
                 1,
                 "!"
               )
    end

    assert :ok = Buffer.save(buffer)

    state =
      state
      |> add_background(dirty)
      |> TaskReviewWorkflow.open_quickfix()
      |> finish(:open_with_quickfix)
      |> QuickfixDrawerWorkflow.close()

    assert [_, _, _] = Quickfix.entries(state.interaction.quickfix)
    decided = state |> QuickfixWorkflow.each("Minga reject") |> finish(:decide) |> settle()

    assert NoticeWorkflow.message(decided) ==
             "Review not confirmed in 2 files."

    assert [%{id: action, label: "View Messages"}] = StatusData.notice_actions(decided)
    opened = GuiActionHandler.dispatch(decided, {:execute_command, action})
    store = opened.render.message_store
    assert %{title: "Messages"} = ShellState.output_drawer(opened.shell_runtime.state, store)

    for {id, details} <- [
          {store.next_id - 2,
           "#{Buffer.file_path(buffer)}: Your edit overlaps a selected change. Resolve the overlap before retrying."},
          {store.next_id - 1,
           "#{Buffer.file_path(dirty)}: The file has unsaved edits. Save the file and try Reject again."}
        ] do
      assert {:value, %{text: text}} = MessageStore.row(store, id)
      assert text == details
    end

    assert File.read!(Buffer.file_path(buffer)) == "F!RST\nsecond\nT!IRD"
    assert File.read!(Buffer.file_path(dirty)) == "MINGA"
    assert Buffer.content(dirty) =~ "unsaved "
  end

  test "quickfix Reject refuses a stale batch even when all listed units still exist",
       %{state: state, buffer: buffer} do
    edit(buffer, @first, "first")
    edit(buffer, @both, "third")
    assert :ok = Buffer.save(buffer)

    state =
      state
      |> TaskReviewWorkflow.open_quickfix()
      |> finish(:open_with_quickfix)
      |> QuickfixDrawerWorkflow.close()

    assert [_, _] = Quickfix.entries(state.interaction.quickfix)
    changed = "FIRST\nSECOND\nTHIRD"
    change(buffer, changed, "second", "another-task")

    refused = state |> QuickfixWorkflow.each("Minga reject") |> finish(:decide) |> settle()

    assert NoticeWorkflow.message(refused) ==
             "Review not confirmed in 1 file."

    assert MessageStore.newest_matching(
             refused.render.message_store,
             :warning,
             "The file or its review changed."
           ) != nil

    assert Buffer.content(buffer) == changed
    assert File.read!(Buffer.file_path(buffer)) == changed
    assert {[_, _], _, {0, 0, _}} = Buffer.task_review_entries(buffer, @task)
  end

  @tag :working_copy
  test "quickfix moves display and command ownership together across files",
       %{state: state, buffer: buffer} = ctx do
    clipboard = Minga.Test.ClipboardFixture.start!()
    Mox.stub(Minga.Clipboard.Mock, :write, fn _ -> :ok end)

    state = %{
      state
      | interaction: Interaction.new(options_server: ctx.options, clipboard_server: clipboard)
    }

    other = file_buffer(ctx, "second.ex", "different")
    state = add_background(state, other)
    edit(buffer, @first, "first-file")
    edit(other, "DIFFERENT", "second-file")

    state =
      state
      |> TaskReviewWorkflow.open_quickfix()
      |> finish(:open_with_quickfix)
      |> QuickfixDrawerWorkflow.close()

    moved = QuickfixWorkflow.each(state, "normal x")
    assert moved.workspace.buffers.active == other
    assert %Window{content: {:buffer, ^other}} = Windows.active_struct(moved.workspace.windows)
    assert Buffer.content(buffer) == "IRST\nsecond\nthird"
    assert Buffer.content(other) == "IFFERENT"
  end

  @tag :working_copy
  test "force-kill closes Review instead of discarding its dirty source file", %{
    state: state,
    buffer: buffer
  } do
    edit(buffer, @first, "a")
    assert :ok = Buffer.move_to(buffer, {2, 5})
    assert :ok = Buffer.insert_text(buffer, "!")
    {state, _, _, _} = open_review(state)
    closed = MingaEditor.Commands.execute(state, :force_kill_buffer)
    assert closed.workspace.buffers.active == buffer
    assert Buffer.content(buffer) == "FIRST\nsecond\nthird!"
    assert Buffer.dirty?(buffer)
  end

  test "compact Review keeps a full logical change in one navigable render row", %{
    state: state,
    buffer: buffer
  } do
    state = %{state | frontend: Frontend.resize_terminal(state.frontend, Viewport.new(30, 47))}
    edit(buffer, "first\nsecond\nTHIRD", "compact")
    {state, review, window, _} = open_review(state)
    {^window, ^review, _, view, _, _} = TaskReviewWorkflow.document(state.workspace)
    model = Enum.find(review_models(state), &(&1.window_id == window))
    assert Buffer.get_option(review, :wrap) == false

    assert Enum.at(String.split(Buffer.content(review), "\n"), view.cursor_row) =~
             "replaced 1 line with 1"

    assert [_] = Enum.filter(model.rows, &(&1.buf_line == view.cursor_row))
  end

  for frontend <- [:native_gui, :tui] do
    test "#{frontend} Review projects source identity, title and layout without taking source focus",
         %{state: state, buffer: buffer} do
      state = with_frontend(state, unquote(frontend))
      edit(buffer, @first, "a")
      edit(buffer, @both, "b")
      {state, review, window, _} = open_review(state)
      assert state.workspace.buffers.active == review

      assert %{file_identity: nil, rect: {_, _, width, _}} =
               Enum.find(review_models(state), &(&1.window_id == window))

      status = StatusBarData.from_state(state).common

      if unquote(frontend) == :native_gui do
        assert width == 60
        assert MingaEditor.Title.format_gui(state) == "review.ex review"

        assert state
               |> MingaEditor.RenderPipeline.Input.from_editor_state()
               |> MingaEditor.Title.format_gui() == "review.ex review"

        assert status.status.file.name == "review.ex"
        assert status.status.file.filetype == :elixir
        assert status.change_position == {1, 2}
        assert {:task_review_selection, :task_review_next, _} = status.change_target
      else
        assert width == 50
        assert status.status.file.name == "*minga-review*"
        assert status.change_position == nil
      end

      disconnected = connect(state)
      status = StatusBarData.from_state(disconnected).common

      if unquote(frontend) == :native_gui do
        assert MingaEditor.Title.format_gui(disconnected) == "Minga"
        assert status.status.file.name == ""
        assert status.change_position == nil
      else
        assert status.status.file.name == "*minga-review*"
      end

      assert disconnected.workspace.buffers.active == review
    end
  end

  test "native Review inspection retains exact selection and rejects a replaced source revision",
       %{state: state, buffer: buffer} do
    state = with_frontend(state, :native_gui)
    edit(buffer, @first, "a")
    edit(buffer, @both, "b")
    {state, review, _, source} = open_review(state)
    inspected = ModelineInspection.open(state)
    popup = inspected.shell_runtime.state.hover_popup
    assert %{target: target} = modeline_segment(state, :change)
    assert {:task_review_selection, :task_review_next, _} = target

    id =
      Enum.find(2..(tuple_size(popup.links) + 1), fn id ->
        match?(
          {:modeline, %{segment: %{target: ^target}}},
          MingaEditor.HoverPopup.link_at(popup, id)
        )
      end)

    assert is_integer(id)
    assert popup.focused
    next = HoverPopupWorkflow.activate_offer(inspected, popup.offer_id, {:link, id})
    assert next.shell_runtime.state.hover_popup == nil
    assert StatusBarData.from_state(next).common.change_position == {2, 2}
    assert next.workspace.buffers.active == review
    assert HoverPopupWorkflow.activate_offer(next, popup.offer_id, {:link, id}) == next

    replaced = replace_source(inspected, source, buffer)
    assert HoverPopupWorkflow.activate_offer(replaced, popup.offer_id, {:link, id}) == replaced
    Buffer.insert_text(buffer, "human edit")
    assert HoverPopupWorkflow.activate_offer(inspected, popup.offer_id, {:link, id}) == inspected
    settle(next)
  end

  test "native Review rejects obsolete modeline source revisions, replacement panes and connections",
       %{state: state, buffer: buffer} do
    state = with_frontend(state, :native_gui)
    edit(buffer, @first, "a")
    edit(buffer, @both, "b")
    {state, review, _, source} = open_review(state)
    target = encoded_modeline_action(state, :task_review_next)

    replaced = replace_source(state, source, buffer)
    assert GuiActionHandler.dispatch(replaced, {:execute_command, target}) == replaced
    Buffer.insert_text(buffer, "human edit")
    assert GuiActionHandler.dispatch(state, {:execute_command, target}) == state

    disconnected = connect(state, "replacement-task")
    assert GuiActionHandler.dispatch(disconnected, {:execute_command, target}) == disconnected
    assert disconnected.workspace.buffers.active == review
    assert StatusBarData.from_state(disconnected).common.change_target == nil
    assert modeline_segment(disconnected, :change) == nil
  end

  test "native Review completion removes the source and both modeline actions", %{
    state: state,
    buffer: buffer
  } do
    state = with_frontend(state, :native_gui)
    change(buffer, @first, "a")
    uri = SyncServer.path_to_uri(Buffer.file_path(buffer))

    Diagnostics.publish(:review_workflow_modeline, uri, [
      %Diagnostic{
        range: %{start_line: 0, start_col: 0, end_line: 0, end_col: 1},
        severity: :error,
        message: "An error in the source"
      }
    ])

    on_exit(fn -> Diagnostics.clear(:review_workflow_modeline, uri) end)
    {state, review, _, _} = open_review(state)
    change = encoded_modeline_action(state, :task_review_next)
    diagnostics = encoded_modeline_action(state, :diagnostics_list)
    completed = state |> decision(:task_review_reject) |> finish(:decide) |> settle()
    assert StatusBarData.from_state(completed).common.status.file.name == ""
    assert modeline_segment(completed, :change) == nil
    assert modeline_segment(completed, :errors) == nil
    assert GuiActionHandler.dispatch(completed, {:execute_command, change}) == completed
    assert GuiActionHandler.dispatch(completed, {:execute_command, diagnostics}) == completed
    refute DiagnosticsDrawerWorkflow.focused?(completed)
    assert completed.workspace.buffers.active == review
    assert TaskReviewWorkflow.close(completed).workspace.buffers.active == buffer
  end

  test "Close still dismisses a mounted disconnected Review but Reject cannot", %{
    state: state,
    buffer: buffer
  } do
    edit(buffer, @first, "a")
    {state, review, window, source} = open_review(state)
    reject = semantic_target(state, :task_review_reject)
    {^window, generation, _, _, _} = reject
    assert %{^window => _, ^source => _} = TaskReviewWorkflow.frame_labels(state.workspace)
    disconnected = connect(state)
    labels = TaskReviewWorkflow.frame_labels(disconnected.workspace)
    assert %{^window => {"*minga-review*  Review", _, _}} = labels
    refute Map.has_key?(labels, source)

    assert {^window, ^review, _, %{generation: ^generation, offer: 0}, _, _} =
             TaskReviewWorkflow.document(disconnected.workspace)

    assert TaskReviewWorkflow.source_selection(disconnected.workspace) == nil
    assert TaskReviewWorkflow.source_projection(disconnected.workspace) == nil

    assert %{window_id: ^window, generation: ^generation, offer: 0} =
             MingaEditor.RenderModel.UI.TaskReviewBuilder.build(disconnected.workspace)

    models = review_models(disconnected)

    assert %{review_frame: %{title: "*minga-review*  Review", focused: true}} =
             Enum.find(models, &(&1.window_id == window))

    assert %{review_frame: nil, review_source: nil} = Enum.find(models, &(&1.window_id == source))
    assert press(disconnected, reject) == disconnected
    assert {[_], _, {0, 0, _}} = Buffer.task_review_entries(buffer, @task)
    monitor = Process.monitor(review)
    closed = press(disconnected, semantic_target(disconnected, :task_review_close))
    assert closed.workspace.buffers.active == buffer
    assert_receive {:DOWN, ^monitor, :process, ^review, :shutdown}
    assert Buffer.content(buffer) == @first
  end

  test "Review refuses a missing chat launcher instead of borrowing an ordinary sibling", %{
    state: state,
    buffer: buffer
  } do
    {state, _prompt} = conversation(state, "Review this task")
    {state, _sibling} = split_source(state, buffer)
    {:ok, windows} = Windows.remove_window(state.workspace.windows, 1)
    state = %{state | workspace: SessionState.set_windows(state.workspace, windows)}
    refused = TaskReviewWorkflow.open(state)
    refute TaskReviewWorkflow.focused(refused)
    assert Conversations.focused_id(refused) == @task

    assert NoticeWorkflow.message(refused) ==
             "Open a file in this task's workspace to review its changes"

    refute TaskReviewWorkflow.pending?(refused)
  end

  @tag :working_copy
  test "a Review source without a pane opens its exact file-backed buffer and preserves its draft",
       %{state: state, buffer: buffer, dir: dir} do
    {state, prompt} = conversation(state, "Back to this draft")
    edit(buffer, "first\nsecond\nTHIRD", "source")
    {state, review, review_window, source} = open_review(state)
    other = scratch_buffer(state, :ordinary, "already open")
    {:ok, pane} = Windows.fetch(state.workspace.windows, source)

    state = %{
      state
      | workspace:
          SessionState.replace_window(state.workspace, source, Window.show_buffer(pane, other))
    }

    path = Buffer.file_path(buffer)
    backup = Path.join(dir, "backup.ex")
    File.rename!(path, backup)
    File.mkdir!(path)
    assert :ok = Buffer.move_to(buffer, {0, 2})
    refused = TaskReviewWorkflow.jump(state)
    assert refused.workspace.windows.active == review_window
    assert refused.workspace.windows.map[source].content == {:buffer, other}
    assert refused.workspace.buffers.active == review
    assert Buffer.cursor(buffer) == {0, 2}
    assert NoticeWorkflow.message(refused) == "The review location is unavailable"

    File.rmdir!(path)
    File.rename!(backup, path)
    opened = TaskReviewWorkflow.jump(refused) |> settle()
    assert opened.workspace.windows.active == source
    assert opened.workspace.buffers.active == buffer
    assert Buffer.cursor(buffer) == {2, 0}
    assert {[_], _, {0, 0, _}} = Buffer.task_review_entries(buffer, @task)
    assert opened.last_conversation == @task
    returned = MingaEditor.Commands.Agent.open_session(opened, opened.last_conversation)
    assert Conversations.focused_id(returned) == @task
    assert returned.workspace.agent_ui.panel.prompt_buffer == prompt

    assert {:ok, %Conversation{ui: %{panel: %{prompt_buffer: ^prompt}}}} =
             Conversations.fetch(returned, @task)

    assert Buffer.content(prompt) == "Back to this draft"
  end

  test "a stale pending review unit refuses before moving either focus or cursor", %{
    state: state,
    buffer: buffer
  } do
    {state, _prompt} = conversation(state, "Still a draft")
    edit(buffer, "first\nsecond\nTHIRD", "source")
    {opened, review, _, source} = open_review(state)
    before = opened.workspace.windows
    path = Buffer.file_path(buffer)
    selection = TaskReviewWorkflow.source_selection(opened.workspace)
    snapshot = Buffer.render_snapshot(buffer, 0, 1)

    assert TaskReviewWorkflow.source_header(selection, source, buffer, snapshot) == %{
             path: path,
             ordinal: 1,
             total: 1
           }

    # Reopen identical bytes without a committed attribution checkpoint. The
    # old painted unit must not be used even though the text and path match.
    File.write!(path, Buffer.content(buffer))
    assert :ok = Buffer.open(buffer, path)
    assert {[], nil, {0, 0, _}} = Buffer.task_review_entries(buffer, @task)
    assert :ok = Buffer.move_to(buffer, {0, 2})
    snapshot = Buffer.render_snapshot(buffer, 0, 1)
    assert TaskReviewWorkflow.source_header(selection, source, buffer, snapshot) == nil
    refused = TaskReviewWorkflow.jump(opened)
    assert refused.workspace.windows.tree == before.tree
    assert refused.workspace.windows.active == before.active

    for {id, window} <- before.map do
      assert %Window{content: content, viewport: viewport, cursor: cursor, fold_map: folds} =
               refused.workspace.windows.map[id]

      assert {content, viewport, cursor, folds} ==
               {window.content, window.viewport, window.cursor, window.fold_map}
    end

    assert refused.workspace.buffers.active == review
    assert Buffer.cursor(buffer) == {0, 2}
    assert NoticeWorkflow.message(refused) == "The review location is unavailable"

    refused
    |> TaskReviewWorkflow.source_changed(source_event(buffer))
    |> finish(:refresh)
    |> settle()

    assert Buffer.content(review) =~ "Nothing to review."
  end

  test "a missing conversation cannot borrow a newer conversation's draft or source", %{
    state: state,
    buffer: buffer
  } do
    {state, _prompt} = conversation(state, "The original draft")
    other_prompt = scratch_buffer(state, :other_prompt, "Not this draft")
    other_ui = UIState.new() |> UIState.attach_prompt_buffer(other_prompt)
    state = Conversations.open(state, Conversation.new("another task", other_ui))
    edit(buffer, "first\nsecond\nTHIRD", "source")
    {state, review, review_window, _source} = open_review(state)
    closed = Conversations.close(state, @task)
    assert :ok = Buffer.move_to(buffer, {0, 2})
    refused = TaskReviewWorkflow.jump(closed)
    assert refused.workspace.windows.active == review_window
    assert refused.workspace.buffers.active == review
    assert Buffer.cursor(buffer) == {0, 2}
    assert Buffer.content(other_prompt) == "Not this draft"
    assert NoticeWorkflow.message(refused) == "That task's conversation is no longer available"
    assert TaskReviewWorkflow.close(refused).workspace.buffers.active == buffer
    assert Buffer.content(other_prompt) == "Not this draft"
  end

  @tag :working_copy
  @tag initial_source: "first\nsecond\nthird\nfourth\nfifth\nsixth"
  test "Go to reveals nested folds in both views while preserving the sibling's own folds and cursor",
       %{state: state, buffer: buffer} do
    {state, _prompt} = conversation(state, "Review the folds")
    {state, sibling} = split_source(state, buffer)

    workspace =
      SessionState.replace_window(
        state.workspace,
        sibling,
        Window.set_cursor(state.workspace.windows.map[sibling], {0, 2})
      )

    state = %{state | workspace: workspace}
    edit(buffer, "first\nsecond\nTHIRD\nfourth\nfifth\nsixth", "folds")
    {state, review, _, source} = open_review(state)
    assert Buffer.content(review) =~ "L3:1"

    folded =
      Enum.reduce([{source, 0, 2}, {sibling, 3, 4}], state.workspace.windows, fn {window, first,
                                                                                  last},
                                                                                 windows ->
        windows
        |> Windows.set_extension_fold_ranges(window, [FoldRange.new!(first, last)], [])
        |> Windows.fold_at(window, first, [])
      end)

    sibling_fold = folded.map[sibling].fold_map
    assert FoldMap.folded?(sibling_fold, 4)

    assert :ok =
             Buffer.batch_decorations(buffer, fn decs ->
               {_, decs} = Decorations.add_fold_region(decs, 0, 3)
               {_, decs} = Decorations.add_fold_region(decs, 2, 3)
               {_, decs} = Decorations.add_fold_region(decs, 4, 5)
               decs
             end)

    refute {2, :normal} in projected_rows(folded.map[sibling], buffer)
    state = %{state | workspace: SessionState.set_windows(state.workspace, folded)}
    jumped = TaskReviewWorkflow.jump(state) |> settle()
    assert Buffer.cursor(buffer) == {2, 0}
    assert %{active: ^source, map: windows} = jumped.workspace.windows
    assert %Window{content: {:buffer, ^buffer}, cursor: {2, 0}} = windows[source]

    assert %Window{content: {:buffer, ^buffer}, cursor: {0, 2}, fold_map: ^sibling_fold} =
             windows[sibling]

    assert {2, :normal} in projected_rows(windows[source], buffer)
    assert {2, :normal} in projected_rows(windows[sibling], buffer)

    assert [%{start_line: 4, end_line: 5}] =
             buffer |> Buffer.decorations() |> Decorations.closed_fold_regions()
  end

  for origin <- [:open_empty, :clear_while_open] do
    test "native Review #{origin} offers recovery for its captured source, never a replaced pane",
         %{state: state, buffer: buffer, dir: dir} do
      state = with_frontend(state, :native_gui)
      # The test's private directory may itself be inside the Minga checkout.
      File.write!(Path.join(dir, "mix.exs"), "")
      edit(buffer, @first, "a")
      uri = SyncServer.path_to_uri(Buffer.file_path(buffer))

      if unquote(origin) == :clear_while_open do
        Diagnostics.publish(:review_workflow_recovery, uri, [
          %Diagnostic{
            range: %{start_line: 0, start_col: 0, end_line: 0, end_col: 1},
            severity: :error,
            message: "Source problem"
          }
        ])
      end

      on_exit(fn -> Diagnostics.clear(:review_workflow_recovery, uri) end)
      {state, review, _, source} = open_review(state)

      lsp =
        MingaEditor.State.LSP.update_server_status(state.lsp, %Events.LspStatusEvent{
          name: :expert,
          uri: SyncServer.path_to_uri(dir),
          status: :crashed,
          failure: {:server_exited, 1}
        })

      lsp =
        MingaEditor.State.LSP.update_server_status(lsp, %Events.LspStatusEvent{
          name: :expert,
          uri: SyncServer.path_to_uri(Path.join(dir, "unrelated")),
          status: :crashed,
          failure: {:server_exited, 99}
        })

      opened = DiagnosticsDrawerWorkflow.open(%{state | lsp: lsp})
      assert opened.workspace.buffers.active == review
      drawer = TraditionalState.diagnostics_drawer(opened.shell_runtime.state)
      assert {{^source, _}, ^buffer, _, ^uri, _} = DiagnosticsDrawer.source(drawer)

      current =
        if unquote(origin) == :clear_while_open do
          {old_offer, {{_, _, :error, "Source problem", _}}} =
            DiagnosticsDrawer.publication(drawer)

          Diagnostics.clear(:review_workflow_recovery, uri)
          assert {:updated, refreshed} = DiagnosticsDrawerWorkflow.refresh(opened, uri)

          assert {new_offer, {}} =
                   refreshed.shell_runtime.state
                   |> TraditionalState.diagnostics_drawer()
                   |> DiagnosticsDrawer.publication()

          refute new_offer == old_offer

          assert DiagnosticsDrawerWorkflow.click(refreshed, old_offer, {:remedy, :lsp_info}) ==
                   refreshed

          refreshed
        else
          opened
        end

      drawer = TraditionalState.diagnostics_drawer(current.shell_runtime.state)
      assert {offer, {}} = DiagnosticsDrawer.publication(drawer)
      assert {_, _, [_, {:lsp_info, "Show what ran"}], _} = DiagnosticsDrawer.recovery(drawer)
      assert DiagnosticsDrawerWorkflow.focused?(current)
      replaced = replace_source(current, source, buffer)
      assert DiagnosticsDrawerWorkflow.click(replaced, offer, {:remedy, :lsp_info}) == replaced

      recovered =
        if unquote(origin) == :open_empty,
          do: current |> Router.route_key(?j, 0) |> Router.route_key(13, 0),
          else:
            GuiActionHandler.dispatch(
              current,
              {:surface_action, 0, offer, "lsp_info", 0}
            )

      assert MingaEditor.FocusOwner.derive(recovered).surface == :hover_popup

      text =
        Enum.map_join(recovered.shell_runtime.state.hover_popup.content_lines, "\n", fn
          {segments, _type} -> Enum.map_join(segments, &elem(&1, 0))
        end)

      assert text =~ "{:server_exited, 1}"
      refute text =~ "{:server_exited, 99}"
      assert recovered.workspace.buffers.active == review
      refute DiagnosticsDrawerWorkflow.focused?(recovered)
      closed = Router.route_key(recovered, ?q, 0)
      assert closed.workspace.buffers.active == review
      assert MingaEditor.FocusOwner.derive(closed).surface == :editor
    end
  end

  defp conversation(state, draft) do
    prompt = scratch_buffer(state, :prompt, draft)
    ui = UIState.attach_prompt_buffer(state.workspace.agent_ui, prompt)
    state = Workflow.install_agent_ui(state, ui)
    {ScopedInputHelpers.mount_conversation(state, self(), @task), prompt}
  end

  defp split_source(state, buffer) do
    {id, windows} = Windows.allocate_id(state.workspace.windows)
    {:ok, tree} = WindowTree.split(windows.tree, 1, :vertical, id)

    windows =
      windows |> Windows.set_tree(tree) |> Windows.add_window(Window.new(id, buffer, 24, 80))

    {%{state | workspace: SessionState.set_windows(state.workspace, windows)}, id}
  end

  defp projected_rows(window, buffer) do
    window.fold_map
    |> DisplayMap.compute(Buffer.decorations(buffer), 0, 20, Buffer.line_count(buffer))
    |> DisplayMap.to_visible_line_map()
  end

  defp with_frontend(state, frontend) do
    capabilities = %Capabilities{frontend_type: frontend, semantic_ui: true}

    frontend =
      state.frontend
      |> Frontend.accept_capabilities(capabilities)
      |> Frontend.resize_terminal(Viewport.new(40, 180))

    %{state | frontend: frontend}
  end

  defp modeline_data(state),
    do:
      StatusBarData.with_modeline_segments(
        StatusBarData.from_state(state),
        state.appearance.theme
      )

  defp modeline_segment(state, id) do
    %{left: left, right: right} = modeline_data(state).common.status.modeline_segments
    Enum.find(left ++ right, &(&1.id == id))
  end

  defp encoded_modeline_action(state, command) do
    packet =
      StatusBarEncoder.encode_command(%StatusBar{
        content_kind: :buffer,
        data: modeline_data(state).common.status
      })

    [target] = Regex.run(~r/task_review_selection:#{command}:(?:\d+:){6}\d+/, packet)
    target
  end

  defp replace_source(state, source, buffer) do
    workspace =
      SessionState.replace_window(state.workspace, source, Window.new(source, buffer, 40, 120))

    %{state | workspace: workspace}
  end

  defp review_models(state) do
    state = RenderPipeline.compute_layout(state)
    {scrolls, input} = run_scroll_stage(state, Layout.get(state))
    {contents, _cursor, _input} = Content.build_content(input, scrolls)
    for %{models: models} <- contents, model <- models, do: model
  end

  defp scratch_buffer(state, id, content) do
    start_supervised!(
      {Buffer,
       content: content,
       options_server: state.interaction.options_server,
       events_registry: state.extension_surfaces.events_registry},
      id: id
    )
  end

  defp file_buffer(ctx, name, content) do
    path = Path.join(ctx.dir, name)
    File.write!(path, content)

    buffer =
      start_supervised!(
        {Buffer,
         file_path: path,
         events_registry: ctx.events,
         options_server: ctx.options,
         swap_dir: ctx.swap_dir,
         persistence_file_system: Minga.Buffer.ControllableFileSystem,
         keep_observer: fn _, _ -> :unproven end},
        id: path
      )

    # These workflows choose explicitly when to save; a debounce must not
    # turn a working-copy scenario into a different on-disk history.
    assert {:ok, 0} = Buffer.set_option(buffer, :auto_save_delay_ms, 0)
    buffer
  end

  defp connect(state, task \\ @task) do
    connection = %ConnectionSnapshot{
      target: ConnectionTarget.new(self(), task, nil, make_ref()),
      credential_readiness: :configured,
      model_selection: nil,
      provider_phase: :running,
      operation: :idle,
      problem: nil
    }

    Workflow.install_agent_ui(
      state,
      UIState.project_connection(state.workspace.agent_ui, connection)
    )
  end

  defp add_background(state, buffer) do
    buffers = Buffers.add_background(state.workspace.buffers, buffer)
    %{state | workspace: SessionState.set_buffers(state.workspace, buffers)}
  end

  # Seed attributed edits in the working copy. Use change/4 when a test needs to commit one edit atomically.
  defp edit(buffer, text, step, task \\ @task) do
    assert {:ok, _} =
             Buffer.replace_content_if_version(
               buffer,
               Buffer.version(buffer),
               text,
               {:minga, task, step}
             )
  end

  defp change(buffer, text, step, task \\ @task) do
    path = Buffer.file_path(buffer)
    {before, version} = Buffer.content_with_version(buffer)
    revision = FileMutation.revision(before, version, {:buffer, path})

    assert {:ok, _receipt} =
             Buffer.conditional_mutate(
               buffer,
               revision,
               {:replace, text},
               {:buffer, path},
               {:minga, task, step}
             )
  end

  defp source_event(buffer),
    do: %Events.BufferEvent{buffer: buffer, path: Buffer.file_path(buffer)}

  defp keep_buffer(buffer) do
    assert {:ok, target, _, 1} = Buffer.prepare_review(buffer, {:task, {:minga, @task}})
    assert :ok = Buffer.decide_review(buffer, target, :keep)
  end

  defp open_review(state) do
    state = state |> TaskReviewWorkflow.open() |> finish(:open) |> settle()
    assert {_, {review, window, source}} = TaskReviewWorkflow.focused(state)
    track_review(review)
    {state, review, window, source}
  end

  defp track_review(review) do
    on_exit({:review_buffer, review}, fn ->
      DynamicSupervisor.terminate_child(Minga.Buffer.Supervisor, review)
    end)
  end

  defp semantic_target(state, command) do
    {id, _, _, view, _, _} = TaskReviewWorkflow.document(state.workspace)

    {node, field} =
      Enum.find_value(view.nodes, fn node ->
        case Enum.find_index(node.fields, &(&1.action == {:command, command})) do
          nil -> nil
          index -> {node, index}
        end
      end)

    {id, view.generation, node.line, field, view.offer}
  end

  defp press(state, {id, generation, line, field, offer}),
    do: TaskReviewWorkflow.press(state, id, generation, line, field, offer)

  defp key_action(state, command) do
    {id, _, _, view, _, _} = TaskReviewWorkflow.document(state.workspace)
    {:task_review_action, id, view.generation, view.offer, {:decision, command}}
  end

  defp decision(state, command), do: GuiActionHandler.dispatch(state, key_action(state, command))

  defp restyle(state, theme) do
    appearance = Appearance.select_theme(state.appearance, Theme.get!(theme))
    TaskReviewWorkflow.restyle(%{state | appearance: appearance})
  end

  # The test process owns the scheduler, and applies the exact completion before
  # returning capacity, in the same order as the editor's mailbox handler.
  defp candidate(state, action) do
    scheduler = state.effect_scheduler

    assert_receive {:effect_lifecycle,
                    %Outcome{
                      request: %{id: id, effect: %TaskReviewWorkflow{action: effect_action}},
                      value: :running
                    }}
                   when effect_action == action or
                          (is_tuple(effect_action) and elem(effect_action, 0) == action)

    assert_receive {:effect_result, ^scheduler,
                    %Outcome{request: %{id: ^id}, value: {:completed, _}} = outcome}

    outcome
  end

  defp finish(state, action), do: apply_candidate(state, candidate(state, action))

  defp apply_candidate(state, outcome) do
    scheduler = state.effect_scheduler
    assert :ok = EffectScheduler.claim(scheduler, outcome)
    finalize_candidate(state, outcome)
  end

  defp finalize_candidate(state, outcome) do
    scheduler = state.effect_scheduler
    {next, terminal} = TaskReviewWorkflow.apply(state, outcome)
    EffectScheduler.finalize(scheduler, terminal)
    # A synchronous scheduler call observes the preceding finalize from this owner.
    _ = EffectScheduler.stats(scheduler)
    next
  end

  defp settle(state) do
    receive do
      {:retry_task_review_refresh, tab} ->
        state |> TaskReviewWorkflow.retry_refresh(tab) |> settle()
    after
      0 ->
        cond do
          EffectScheduler.active_activity?(state.effect_scheduler, :task_review) ->
            state |> finish(:refresh) |> settle()

          EffectScheduler.active_activity?(state.effect_scheduler, :task_review_source) ->
            state |> finish_projection() |> settle()

          true ->
            state
        end
    end
  end

  # Projection is latest-wins. A result already delivered can be superseded
  # before this owner claims it, just as it can in an editor mailbox.
  defp finish_projection(state) do
    scheduler = state.effect_scheduler

    assert_receive {:effect_result, ^scheduler,
                    %Outcome{
                      request: %{effect: %TaskReviewWorkflow{action: {:source_projection, _, _}}},
                      value: {:completed, _}
                    } = outcome}

    case EffectScheduler.claim(scheduler, outcome) do
      :ok -> finalize_candidate(state, outcome)
      {:error, :not_pending} -> state
    end
  end

  @tag :working_copy
  test "review header tracks whether multiple agents have pending changes in the workspace", %{
    state: state,
    buffer: buffer
  } do
    tasks =
      MingaEditor.Agent.Tasks.new()
      |> MingaEditor.Agent.Tasks.follow(self(), 1, session_id: @task, title: "Fix auth lookup")

    state = %{state | agent_connection: %{state.agent_connection | tasks: tasks}}
    edit(buffer, @first, "one")
    {single_state, _single_review, _, _} = open_review(state)

    assert Enum.any?(TaskReviewWorkflow.frame_labels(single_state.workspace), fn {_win,
                                                                                  {title, _, _}} ->
             title == "*minga-review*  Review"
           end)

    single_ui = MingaEditor.RenderModel.UI.TaskReviewBuilder.build(single_state.workspace)
    single_header = hd(single_ui.nodes)
    assert Enum.map(single_header.fields, & &1.text) == ["*minga-review*", " · SPC a r"]

    assert {:ok, _} =
             Buffer.replace_byte_range_if_version(
               buffer,
               Buffer.version(buffer),
               {2, 0},
               5,
               "THREE",
               Minga.Buffer.EditSource.minga("other-task", "THREE")
             )

    multi_state =
      single_state
      |> TaskReviewWorkflow.source_changed(source_event(buffer))
      |> settle()

    assert Enum.any?(TaskReviewWorkflow.frame_labels(multi_state.workspace), fn {_win,
                                                                                 {title, _, _}} ->
             title == "*minga-review* · Fix auth lookup  Review"
           end)

    multi_ui = MingaEditor.RenderModel.UI.TaskReviewBuilder.build(multi_state.workspace)
    multi_header = hd(multi_ui.nodes)

    assert Enum.map(multi_header.fields, & &1.text) == [
             "*minga-review*",
             " · Fix auth lookup",
             " · SPC a r"
           ]
  end

  test "j/k step through selectable tree rows, C/E collapse settled and expand all, and N confirms reject remaining",
       %{state: state, buffer: buffer} do
    edit(buffer, @first, "one")
    edit(buffer, @both, "two")
    assert :ok = Buffer.save(buffer)
    {opened, review, _win, _view} = open_review(state)

    {_task_review, {_buf, win_id, _, _, _}, _ver, view, _source} =
      SessionState.get_feature_state(opened.workspace, :builtin, :task_review)

    first_file_line = Enum.find(view.nodes, &(&1.kind == :file)).line
    change_lines = for %{kind: :change, line: l} <- view.nodes, do: l
    assert [c1, c2] = change_lines

    stepped_up = TaskReviewWorkflow.step_row(opened, :previous)
    assert Buffer.cursor(review) == {first_file_line, 0}

    refute elem(SessionState.get_feature_state(stepped_up.workspace, :builtin, :task_review), 0).selected

    stepped_down = TaskReviewWorkflow.step_row(stepped_up, :next)
    assert Buffer.cursor(review) == {c1, 0}

    assert elem(SessionState.get_feature_state(stepped_down.workspace, :builtin, :task_review), 0).selected

    stepped_down2 = TaskReviewWorkflow.step_row(stepped_down, :next)
    assert Buffer.cursor(review) == {c2, 0}

    {_rev2, _, _, view2, _} =
      SessionState.get_feature_state(stepped_down2.workspace, :builtin, :task_review)

    kept =
      stepped_down2
      |> TaskReviewWorkflow.decide_presented(
        win_id,
        view2.generation,
        view2.offer,
        :task_review_keep
      )
      |> finish(:decide)
      |> settle()

    collapsed = TaskReviewWorkflow.collapse_settled(kept)
    {:ok, col_win} = Windows.fetch(collapsed.workspace.windows, win_id)

    {_rev, _, _, kept_view, _} =
      SessionState.get_feature_state(collapsed.workspace, :builtin, :task_review)

    kept_section = kept_view.groups[{:section, :kept}]
    assert MingaEditor.FoldMap.fold_start?(col_win.fold_map, kept_section.start_line)

    expanded = TaskReviewWorkflow.expand_all(collapsed)
    {:ok, exp_win} = Windows.fetch(expanded.workspace.windows, win_id)
    refute MingaEditor.FoldMap.fold_start?(exp_win.fold_map, kept_section.start_line)

    prompted = TaskReviewWorkflow.confirm_reject_all(expanded)
    assert PromptUI.open?(prompted)
    %{shell_runtime: %{state: %{modal: {:prompt, %{prompt_ui: prompt}}}}} = prompted
    assert prompt.label =~ "Reject remaining"

    rejected =
      prompted
      |> GuiActionHandler.dispatch(%MingaEditor.Target{
        surface: :command_completion,
        intent: :accept,
        generation: prompt.generation,
        item_id: "Yes"
      })
      |> finish(:decide)
      |> settle()

    {final_review, _} = TaskReviewWorkflow.focused(rejected)
    assert final_review.pending == []
  end

  test "native GUI Guided Review Tour opens one file stop at a time with preloaded diffs, skips stops, and opens settled files directly (#6697, #6696)",
       %{state: state, buffer: buffer} = ctx do
    second = file_buffer(ctx, "z_second.ex", "alpha\nbeta")
    state = add_background(state, second)

    state = %{
      state
      | frontend:
          Frontend.accept_capabilities(state.frontend, %Capabilities{
            frontend_type: :native_gui,
            semantic_ui: true
          })
    }

    edit(buffer, @first, "one")
    change(second, "ALPHA\nbeta", "two")

    {opened, review, _win, _source} = open_review(state)
    content = Buffer.content(review)
    assert content =~ "review.ex"
    assert content =~ "@@ -1,1 +1,1 @@"
    assert content =~ "- first"
    assert content =~ "+ FIRST"
    refute content =~ "z_second.ex"

    skipped = opened |> TaskReviewWorkflow.skip_file() |> settle()
    skipped_content = Buffer.content(review)
    assert skipped_content =~ "z_second.ex"
    assert skipped_content =~ "@@ -1,1 +1,1 @@"
    assert skipped_content =~ "- alpha"
    assert skipped_content =~ "+ ALPHA"
    refute skipped_content =~ "review.ex"

    # Stepping up or moving cursor onto line 0 (:file) on Stop 2 must stay on Stop 2 without teleporting back to Stop 1.
    stepped_up = skipped |> TaskReviewWorkflow.step_row(:previous) |> settle()
    assert Buffer.content(review) =~ "z_second.ex"
    refute Buffer.content(review) =~ "review.ex"
    {stepped_review, _} = TaskReviewWorkflow.focused(stepped_up)
    assert stepped_review.selected != nil

    :ok = Buffer.move_to(review, {0, 0})
    synced_top = stepped_up |> TaskReviewWorkflow.sync_cursor() |> settle()
    assert Buffer.content(review) =~ "z_second.ex"
    refute Buffer.content(review) =~ "review.ex"
    {synced_review, _} = TaskReviewWorkflow.focused(synced_top)
    assert synced_review.selected == stepped_review.selected

    # Explicitly opening another pending file while Review is already mounted switches stops instead of snapping back.
    first_path = Buffer.file_path(buffer)
    second_path = Buffer.file_path(second)

    jumped_first =
      synced_top
      |> TaskReviewWorkflow.open_file(first_path)
      |> finish(:open_file)
      |> settle()

    assert Buffer.content(review) =~ "review.ex"
    refute Buffer.content(review) =~ "z_second.ex"

    jumped_second =
      jumped_first
      |> TaskReviewWorkflow.open_file(second_path)
      |> finish(:open_file)
      |> settle()

    assert Buffer.content(review) =~ "z_second.ex"
    refute Buffer.content(review) =~ "review.ex"

    # Opening AgentChangesSource (`] F`) while Review owns focus lists session files.
    timeline =
      MingaEditor.Agent.EditTimeline.new()
      |> MingaEditor.Agent.EditTimeline.record_edit(%MingaEditor.Agent.FileChange{
        path: first_path,
        tool_call_id: "tc-1",
        tool_name: "edit_file",
        before_content: "first\n",
        after_content: "FIRST\n"
      })
      |> MingaEditor.Agent.EditTimeline.record_edit(%MingaEditor.Agent.FileChange{
        path: second_path,
        tool_call_id: "tc-2",
        tool_name: "edit_file",
        before_content: "alpha\n",
        after_content: "ALPHA\n"
      })

    with_timeline =
      put_in(jumped_second.workspace.agent_ui.edit_timeline, timeline)

    picker_opened = MingaEditor.Commands.execute(with_timeline, :timeline_browse_files)
    assert {:picker, %{picker_ui: picker_ui}} = picker_opened.shell_runtime.state.modal
    assert picker_ui.source == MingaEditor.UI.Picker.AgentChangesSource
    assert [_, _] = picker_ui.picker.items

    first_idx = Enum.find_index(picker_ui.picker.items, &(&1.id == first_path))
    assert is_integer(first_idx)
    first_item = Enum.at(picker_ui.picker.items, first_idx)

    picked_first =
      MingaEditor.PickerUI.activate_item(picker_opened, first_idx, first_item)
      |> finish(:open_file)
      |> settle()

    assert Buffer.content(review) =~ "review.ex"
    refute Buffer.content(review) =~ "z_second.ex"

    # Decide all changes in z_second.ex, then open_file on it directly without a dead-end error (#6696).
    settled_second =
      picked_first
      |> TaskReviewWorkflow.skip_file()
      |> settle()
      |> decision(:task_review_keep)
      |> finish(:decide)
      |> settle()

    reopened =
      settled_second
      |> TaskReviewWorkflow.open_file(second_path)
      |> finish(:open_file)
      |> settle()

    assert reopened.workspace.buffers.active == second
    assert NoticeWorkflow.message(reopened) =~ "No pending changes in z_second.ex"
  end

  test "clicking Keep or toggling inline diff in a mounted Review pane succeeds even when Agent Chat owns focus (#6695)",
       %{state: state, buffer: buffer} do
    edit(buffer, @first, "one")

    state = %{
      state
      | frontend:
          Frontend.accept_capabilities(state.frontend, %Capabilities{
            frontend_type: :native_gui,
            semantic_ui: true
          })
    }

    # Mount Agent Chat alongside the buffer and open Review.
    state =
      state
      |> then(fn s ->
        conv =
          Conversation.new(@task, s.workspace.agent_ui)
          |> Conversation.attach(s.workspace.agent_ui.connection.target.session)

        s = Conversations.open(s, conv)
        {chat_id, windows} = Windows.allocate_id(s.workspace.windows)
        {:ok, tree} = WindowTree.split(windows.tree, windows.active, :vertical, chat_id)
        chat_window = Window.new_agent_chat(chat_id, @task, Viewport.new(24, 80), nil)
        windows = windows |> Windows.set_tree(tree) |> Windows.add_window(chat_window)
        %{s | workspace: SessionState.set_windows(s.workspace, windows)}
      end)

    {opened, review_buf, _review_win, _source} = open_review(state)
    assert Buffer.content(review_buf) =~ "@@ -1,1 +1,1 @@"

    # Move focus to Agent Chat, toggle inline diff via overflow command (:task_review_diff), and verify it works.
    {chat_id, _} = Windows.find_conversation(opened.workspace.windows, @task)
    chat_focused = WindowFocus.focus(opened, chat_id)
    assert MingaEditor.FocusOwner.derive(chat_focused).surface == :agent

    toggled = MingaEditor.Commands.execute(chat_focused, :task_review_diff) |> settle()
    refute Buffer.content(review_buf) =~ "- first"

    # Move focus back to Agent Chat, then click Keep in the visible Review pane.
    keep_target = semantic_target(toggled, :task_review_keep)
    chat_focused_again = WindowFocus.focus(toggled, chat_id)
    assert MingaEditor.FocusOwner.derive(chat_focused_again).surface == :agent

    decided =
      chat_focused_again
      |> press(keep_target)
      |> finish(:decide)
      |> settle()

    assert {[], _, {1, 0, _}} = Buffer.task_review_entries(buffer, @task)
    assert TaskReviewWorkflow.focused(decided) != nil
  end

  test "Guided Review Tour blocks Keep/Reject and shows the reason when preview generation fails on a saved overlap (#6697)",
       %{state: state, buffer: buffer} do
    state = %{
      state
      | frontend:
          Frontend.accept_capabilities(state.frontend, %Capabilities{
            frontend_type: :native_gui,
            semantic_ui: true
          })
    }

    edit(buffer, @first, "agent-edit")
    # Human edits the same line as the pending agent change and saves.
    assert {:ok, _} =
             Buffer.replace_byte_range_if_version(buffer, Buffer.version(buffer), {0, 1}, 1, "!")

    assert :ok = Buffer.save(buffer)

    {opened, review_buf, _review_win, _source} = open_review(state)
    content = Buffer.content(review_buf)
    assert content =~ "Preview unavailable: your edit overlaps this change."

    # Keep, Reject, and Keep all are withheld from offered Tour actions when the preview is missing.
    {id, _, _, view, _, _} = TaskReviewWorkflow.document(opened.workspace)

    refute Enum.any?(view.nodes, fn node ->
             Enum.any?(node.fields, &(&1.action == {:command, :task_review_keep}))
           end)

    refute Enum.any?(view.nodes, fn node ->
             Enum.any?(node.fields, &(&1.action == {:command, :task_review_reject}))
           end)

    refute Enum.any?(view.nodes, fn node ->
             Enum.any?(node.fields, &(&1.action == {:command, :task_review_keep_all}))
           end)

    # Pressing y via decide_presented must NOT settle the edit and explains why.
    refused =
      TaskReviewWorkflow.decide_presented(
        opened,
        id,
        view.generation,
        view.offer,
        :task_review_keep
      )

    assert {[_], _, {0, 0, _}} = Buffer.task_review_entries(buffer, @task)

    assert NoticeWorkflow.message(refused) =~
             "Preview unavailable: your edit overlaps this change."

    # Pressing Y via decide_presented also refuses while any preview failed.
    refused_all =
      TaskReviewWorkflow.decide_presented(
        opened,
        id,
        view.generation,
        view.offer,
        :task_review_keep_all
      )

    refute PromptUI.open?(refused_all)
    assert {[_], _, {0, 0, _}} = Buffer.task_review_entries(buffer, @task)

    assert NoticeWorkflow.message(refused_all) =~
             "Keep all is unavailable while a change's diff preview cannot be shown."
  end

  test "stale Keep click or key captured before a background refresh is refused with a visible reason and Reload action (#6695, #6697)",
       %{state: state, buffer: buffer} do
    state = %{
      state
      | frontend:
          Frontend.accept_capabilities(state.frontend, %Capabilities{
            frontend_type: :native_gui,
            semantic_ui: true
          })
    }

    edit(buffer, @first, "one")
    {opened, _review_buf, _review_win, _source} = open_review(state)
    stale_keep = semantic_target(opened, :task_review_keep)
    {id, stale_gen, _line, _field, stale_offer} = stale_keep

    # Another agent edit arrives in the background and refreshes Review to a newer generation.
    edit(buffer, @both, "two")

    refreshed =
      opened
      |> TaskReviewWorkflow.source_changed(source_event(buffer))
      |> finish(:refresh)
      |> settle()

    {^id, _, _, current_view, _, _} = TaskReviewWorkflow.document(refreshed.workspace)
    assert current_view.generation != stale_gen

    # Replaying the stale Keep click refuses the decision and offers Reload.
    from_click = press(refreshed, stale_keep)
    assert {[_, _], _, {0, 0, _}} = Buffer.task_review_entries(buffer, @task)
    assert NoticeWorkflow.message(from_click) =~ "Review updated after a background change."

    assert [%{id: "notice_action:" <> _ = reload_id, label: "Reload"}] =
             StatusData.notice_actions(from_click)

    # Replaying the stale Keep key also refuses and offers Reload.
    from_key =
      TaskReviewWorkflow.decide_presented(
        refreshed,
        id,
        stale_gen,
        stale_offer,
        :task_review_keep
      )

    assert {[_, _], _, {0, 0, _}} = Buffer.task_review_entries(buffer, @task)
    assert NoticeWorkflow.message(from_key) =~ "Review updated after a background change."

    assert [%{id: "notice_action:" <> _, label: "Reload"}] =
             StatusData.notice_actions(from_key)

    # Clicking Reload refreshes the mounted Review cleanly.
    reloaded =
      from_click
      |> GuiActionHandler.dispatch({:execute_command, reload_id})
      |> finish(:open)
      |> settle()

    assert TaskReviewWorkflow.focused(reloaded) != nil
  end

  test "refreshing Guided Review Tour after a saved overlap replaces the cached diff with the preview error (#6697)",
       %{state: state, buffer: buffer} do
    state = %{
      state
      | frontend:
          Frontend.accept_capabilities(state.frontend, %Capabilities{
            frontend_type: :native_gui,
            semantic_ui: true
          })
    }

    edit(buffer, @first, "agent-edit")
    {opened, review_buf, _review_win, _source} = open_review(state)
    assert Buffer.content(review_buf) =~ "+ FIRST"

    # Human overlaps the pending change after Review already cached its clean preview.
    assert {:ok, _} =
             Buffer.replace_byte_range_if_version(buffer, Buffer.version(buffer), {0, 1}, 1, "!")

    assert :ok = Buffer.save(buffer)

    refreshed =
      opened
      |> TaskReviewWorkflow.source_changed(source_event(buffer))
      |> finish(:refresh)
      |> settle()

    content = Buffer.content(review_buf)
    refute content =~ "+ FIRST"
    assert content =~ "Preview unavailable: your edit overlaps this change."

    {id, _, _, view, _, _} = TaskReviewWorkflow.document(refreshed.workspace)

    refused =
      TaskReviewWorkflow.decide_presented(
        refreshed,
        id,
        view.generation,
        view.offer,
        :task_review_keep
      )

    assert {[_], _, {0, 0, _}} = Buffer.task_review_entries(buffer, @task)

    assert NoticeWorkflow.message(refused) =~
             "Preview unavailable: your edit overlaps this change."
  end

  test "stepping from an overlapped hunk to a reviewable hunk rebuilds Tour actions so Keep and Reject re-enable (#6697)",
       %{state: state, buffer: buffer} do
    state = %{
      state
      | frontend:
          Frontend.accept_capabilities(state.frontend, %Capabilities{
            frontend_type: :native_gui,
            semantic_ui: true
          })
    }

    # Two pending hunks in the same file; overlap and save only the first hunk.
    edit(buffer, @first, "first-hunk")
    edit(buffer, @both, "second-hunk")

    assert {:ok, _} =
             Buffer.replace_byte_range_if_version(buffer, Buffer.version(buffer), {0, 1}, 1, "!")

    assert :ok = Buffer.save(buffer)

    {opened, _review_buf, _review_win, _source} = open_review(state)
    {_id, _, _, view1, _, _} = TaskReviewWorkflow.document(opened.workspace)

    # First hunk has no preview, so Keep and Reject are withheld.
    refute Enum.any?(view1.nodes, fn node ->
             Enum.any?(node.fields, &(&1.action == {:command, :task_review_keep}))
           end)

    refute Enum.any?(view1.nodes, fn node ->
             Enum.any?(node.fields, &(&1.action == {:command, :task_review_reject}))
           end)

    # Stepping to the second hunk (which has a loaded preview) rebuilds the chrome with Keep and Reject.
    stepped = opened |> TaskReviewWorkflow.navigate(:next) |> settle()
    {id, _, _, view2, _, _} = TaskReviewWorkflow.document(stepped.workspace)
    assert view2.generation != view1.generation
    assert view2.offer != view1.offer

    assert Enum.any?(view2.nodes, fn node ->
             Enum.any?(node.fields, &(&1.action == {:command, :task_review_keep}))
           end)

    assert Enum.any?(view2.nodes, fn node ->
             Enum.any?(node.fields, &(&1.action == {:command, :task_review_reject}))
           end)

    # Stepping back to the overlapped first hunk removes Keep and Reject again.
    back = stepped |> TaskReviewWorkflow.navigate(:previous) |> settle()
    {_, _, _, view3, _, _} = TaskReviewWorkflow.document(back.workspace)

    refute Enum.any?(view3.nodes, fn node ->
             Enum.any?(node.fields, &(&1.action == {:command, :task_review_keep}))
           end)

    # Moving back to the second hunk and keeping settles only the second hunk.
    kept =
      stepped
      |> TaskReviewWorkflow.decide_presented(
        id,
        view2.generation,
        view2.offer,
        :task_review_keep
      )
      |> finish(:decide)
      |> settle()

    assert {[_overlapped_first], _, {1, 0, _}} = Buffer.task_review_entries(buffer, @task)

    {_, _, _, kept_view, _, _} = TaskReviewWorkflow.document(kept.workspace)

    refute Enum.any?(kept_view.nodes, fn node ->
             Enum.any?(node.fields, &(&1.action == {:command, :task_review_keep}))
           end)
  end

  test "collapsing the diff with = does not bypass Keep all or Keep preview guards after a saved overlap refresh (#6697)",
       %{state: state, buffer: buffer} do
    state = %{
      state
      | frontend:
          Frontend.accept_capabilities(state.frontend, %Capabilities{
            frontend_type: :native_gui,
            semantic_ui: true
          })
    }

    edit(buffer, @first, "agent-edit")
    {opened, review_buf, _review_win, _source} = open_review(state)
    assert Buffer.content(review_buf) =~ "+ FIRST"

    # Collapse the diff with `=`.
    collapsed = opened |> TaskReviewWorkflow.toggle_diff() |> settle()
    refute Buffer.content(review_buf) =~ "+ FIRST"

    # Save an overlapping manual edit and refresh Review while diffs remain collapsed.
    assert {:ok, _} =
             Buffer.replace_byte_range_if_version(buffer, Buffer.version(buffer), {0, 1}, 1, "!")

    assert :ok = Buffer.save(buffer)

    refreshed =
      collapsed
      |> TaskReviewWorkflow.source_changed(source_event(buffer))
      |> finish(:refresh)
      |> settle()

    assert Buffer.content(review_buf) =~ "Preview unavailable: your edit overlaps this change."
    {id, _, _, view, _, _} = TaskReviewWorkflow.document(refreshed.workspace)

    refute Enum.any?(view.nodes, fn node ->
             Enum.any?(node.fields, &(&1.action == {:command, :task_review_keep}))
           end)

    refute Enum.any?(view.nodes, fn node ->
             Enum.any?(node.fields, &(&1.action == {:command, :task_review_keep_all}))
           end)

    # Pressing Y must NOT open the Keep all prompt or settle the change.
    refused_all =
      TaskReviewWorkflow.decide_presented(
        refreshed,
        id,
        view.generation,
        view.offer,
        :task_review_keep_all
      )

    refute PromptUI.open?(refused_all)
    assert {[_], _, {0, 0, _}} = Buffer.task_review_entries(buffer, @task)

    assert NoticeWorkflow.message(refused_all) =~
             "Keep all is unavailable while a change's diff preview cannot be shown."
  end

  test "Keep all on a clean 26-file (52-hunk) review checks uncached previews before opening confirmation and settles cleanly (#6697)",
       %{state: state, buffer: buffer} = ctx do
    state = %{
      state
      | frontend:
          Frontend.accept_capabilities(state.frontend, %Capabilities{
            frontend_type: :native_gui,
            semantic_ui: true
          })
    }

    # 26 files x 2 clean hunks = 52 pending hunks (> @max_eager_file_diffs of 50).
    edit(buffer, @first, "file-01-a")
    edit(buffer, @both, "file-01-b")

    {state, extra_buffers} =
      Enum.reduce(2..26, {state, []}, fn idx, {acc_state, bufs} ->
        name = "batch_#{String.pad_leading(Integer.to_string(idx), 2, "0")}.ex"
        buf = file_buffer(ctx, name, @original)
        edit(buf, @first, "file-#{idx}-a")
        edit(buf, @both, "file-#{idx}-b")
        {add_background(acc_state, buf), [buf | bufs]}
      end)

    {opened, _review_buf, _review_win, _source} = open_review(state)
    {id, _, _, view, _, _} = TaskReviewWorkflow.document(opened.workspace)

    # Keep all is offered because no preview has failed.
    assert Enum.any?(view.nodes, fn node ->
             Enum.any?(node.fields, &(&1.action == {:command, :task_review_keep_all}))
           end)

    # Invoking Y schedules off-mailbox preview verification for the 50 uncached hunks, then opens confirmation.
    verifying =
      TaskReviewWorkflow.decide_presented(
        opened,
        id,
        view.generation,
        view.offer,
        :task_review_keep_all
      )

    refute PromptUI.open?(verifying)
    prompted = verifying |> finish(:verify_keep_all) |> settle()
    assert PromptUI.open?(prompted)
    %{shell_runtime: %{state: %{modal: {:prompt, %{prompt_ui: prompt}}}}} = prompted

    assert prompt.label ==
             "Keep all 52 changes in 26 files? Kept changes stay marked until your next commit."

    # Confirming Yes settles all 52 pending hunks across all 26 files.
    confirm_target = %MingaEditor.Target{
      surface: :command_completion,
      intent: :accept,
      generation: prompt.generation,
      item_id: "Yes"
    }

    decided =
      prompted
      |> GuiActionHandler.dispatch(confirm_target)
      |> finish(:decide)
      |> settle()

    assert {[], _, {2, 0, _}} = Buffer.task_review_entries(buffer, @task)

    for buf <- extra_buffers do
      assert {[], _, {2, 0, _}} = Buffer.task_review_entries(buf, @task)
    end

    assert TaskReviewWorkflow.focused(decided) != nil
  end

  test "Keep all on a 26-file (52-hunk) review refuses confirmation when an uncached file has a saved overlap (#6697)",
       %{state: state, buffer: buffer} = ctx do
    state = %{
      state
      | frontend:
          Frontend.accept_capabilities(state.frontend, %Capabilities{
            frontend_type: :native_gui,
            semantic_ui: true
          })
    }

    edit(buffer, @first, "file-01-a")
    edit(buffer, @both, "file-01-b")

    {state, last_buf} =
      Enum.reduce(2..26, {state, nil}, fn idx, {acc_state, _last} ->
        name = "overlap_#{String.pad_leading(Integer.to_string(idx), 2, "0")}.ex"
        buf = file_buffer(ctx, name, @original)
        edit(buf, @first, "file-#{idx}-a")
        edit(buf, @both, "file-#{idx}-b")
        {add_background(acc_state, buf), buf}
      end)

    # Create a saved overlap on the last file (which is not eagerly preloaded on open).
    assert {:ok, _} =
             Buffer.replace_byte_range_if_version(
               last_buf,
               Buffer.version(last_buf),
               {0, 1},
               1,
               "!"
             )

    assert :ok = Buffer.save(last_buf)

    {opened, _review_buf, _review_win, _source} = open_review(state)
    {id, _, _, view, _, _} = TaskReviewWorkflow.document(opened.workspace)

    # Invoking Y checks uncached targets, discovers the overlap, withholds Keep all, and refuses confirmation.
    refused =
      opened
      |> TaskReviewWorkflow.decide_presented(
        id,
        view.generation,
        view.offer,
        :task_review_keep_all
      )
      |> finish(:verify_keep_all)
      |> settle()

    refute PromptUI.open?(refused)

    assert NoticeWorkflow.message(refused) =~
             "Keep all is unavailable while a change's diff preview cannot be shown."

    {_, _, _, updated_view, _, _} = TaskReviewWorkflow.document(refused.workspace)

    refute Enum.any?(updated_view.nodes, fn node ->
             Enum.any?(node.fields, &(&1.action == {:command, :task_review_keep_all}))
           end)

    # Nothing was settled.
    assert {[_, _], _, {0, 0, _}} = Buffer.task_review_entries(buffer, @task)
    assert {[_, _], _, {0, 0, _}} = Buffer.task_review_entries(last_buf, @task)
  end

  test "Keep all verification refuses to open confirmation when the Review offer changes in flight (#6697)",
       %{state: state, buffer: buffer} = ctx do
    state = %{
      state
      | frontend:
          Frontend.accept_capabilities(state.frontend, %Capabilities{
            frontend_type: :native_gui,
            semantic_ui: true
          })
    }

    edit(buffer, @first, "file-01-a")
    edit(buffer, @both, "file-01-b")

    state =
      Enum.reduce(2..26, state, fn idx, acc_state ->
        name = "stale_#{String.pad_leading(Integer.to_string(idx), 2, "0")}.ex"
        buf = file_buffer(ctx, name, @original)
        edit(buf, @first, "file-#{idx}-a")
        edit(buf, @both, "file-#{idx}-b")
        add_background(acc_state, buf)
      end)

    {opened, _review_buf, _review_win, _source} = open_review(state)
    {id, _, _, view, _, _} = TaskReviewWorkflow.document(opened.workspace)

    verifying =
      TaskReviewWorkflow.decide_presented(
        opened,
        id,
        view.generation,
        view.offer,
        :task_review_keep_all
      )

    verified = candidate(verifying, :verify_keep_all)

    # Moving selection while verification is in flight bumps the presented offer.
    moved = TaskReviewWorkflow.navigate(verifying, :next)
    applied = moved |> apply_candidate(verified) |> settle()

    refute PromptUI.open?(applied)
    assert NoticeWorkflow.message(applied) == "The review changed. Confirm Keep all again."
  end

  test "deleted file stays reviewable and rejectable after its buffer closes",
       %{state: state} = ctx do
    deleted = file_buffer(ctx, "deleted.ex", @original)
    path = Buffer.file_path(deleted)
    edit(deleted, "", "delete file")
    assert :ok = Buffer.save(deleted)
    File.rm!(path)
    refute File.exists?(path)

    # Record the deleted file in the task's timeline, then stop the windowless buffer.
    timeline =
      MingaEditor.Agent.EditTimeline.record_edit(
        state.workspace.agent_ui.edit_timeline,
        %MingaEditor.Agent.FileChange{
          path: path,
          before_content: @original,
          after_content: :absent,
          tool_call_id: "delete-1",
          tool_name: "delete_file"
        }
      )

    state = %{
      state
      | session: %{state.session | swap_dir: ctx.swap_dir}
    }

    state =
      Workflow.install_agent_ui(state, %{state.workspace.agent_ui | edit_timeline: timeline})

    assert :ok = stop_supervised(path)
    assert Buffer.pid_for_file(path) == :not_found

    {opened, review_buf, _review_win, _source} = open_review(state)
    text = Buffer.content(review_buf)
    refute text =~ "History unavailable"
    assert text =~ Path.basename(path)

    # Confirm Keep all is still offered because durable review text hydrated cleanly.
    {_, _, _, view, _, _} = TaskReviewWorkflow.document(opened.workspace)

    assert Enum.any?(view.nodes, fn node ->
             Enum.any?(node.fields, &(&1.action == {:command, :task_review_keep_all}))
           end)

    # Rejecting the deletion restores the original content cleanly.
    _rejected = decision(opened, :task_review_reject) |> finish(:decide) |> settle()
    after_text = Buffer.content(review_buf)
    assert after_text =~ "Rejected 1"
    assert {:ok, reopened} = Buffer.pid_for_file(path)
    assert Buffer.content(reopened) == @original
  end

  test "verification verdict projects from JobLedger and opens preview output", %{
    state: state,
    buffer: buffer
  } do
    edit(buffer, @first, "one")

    session = state.workspace.agent_ui.connection.target.session
    now = DateTime.utc_now()

    job = %MingaAgent.Session.JobLedger.Record{
      id: "job-7",
      epoch: 3,
      command: "mix test",
      cwd: SessionState.project_root(state.workspace) || ".",
      background?: false,
      timeout_secs: 60,
      started_at: now,
      finished_at: now,
      status: {:terminal, :failed, 2},
      output_ref: nil,
      preview: "1) test failure\nAssertion with == failed"
    }

    entry =
      MingaEditor.Agent.Tasks.Entry.new(session, 1, 10)
      |> MingaEditor.Agent.Tasks.Entry.bind_conversation(@task)
      |> MingaEditor.Agent.Tasks.Entry.name("Verify")
      |> Map.put(:jobs, [job])

    tasks = %{state.agent_connection.tasks | entries: %{session => entry}}
    state = %{state | agent_connection: %{state.agent_connection | tasks: tasks}}

    {opened, review_buf, _review_win, _source} = open_review(state)
    review_text = Buffer.content(review_buf)
    assert review_text =~ "Verification failed · exit 2"
    assert review_text =~ "mix test"
    assert review_text =~ "View output"

    after_open = press(opened, semantic_target(opened, :task_review_verification))
    active_buf = after_open.workspace.buffers.active
    assert Buffer.buffer_name(active_buf) == "*job-output:#{@task}:job-7:3*"
    assert Buffer.content(active_buf) == "1) test failure\nAssertion with == failed"
  end

  test "verification output falls back cleanly for a remote session PID with an output_ref", %{
    state: state,
    buffer: buffer
  } do
    edit(buffer, @first, "one")

    node_name = "remote@host"

    remote_session =
      :erlang.binary_to_term(
        <<131, 88, 119, byte_size(node_name), node_name::binary, 1::32, 0::32, 1::32>>
      )

    connection = %ConnectionSnapshot{
      target: ConnectionTarget.new(remote_session, @task, nil, make_ref()),
      credential_readiness: :configured,
      model_selection: nil,
      provider_phase: :running,
      operation: :idle,
      problem: nil
    }

    state =
      Workflow.install_agent_ui(
        state,
        UIState.project_connection(state.workspace.agent_ui, connection)
      )

    now = DateTime.utc_now()

    {:ok, token} =
      MingaAgent.Tool.Output.Reference.token(@task, String.duplicate("x", 32))

    output_ref = %MingaAgent.Tool.Output.Reference{
      token: token,
      media_type: "text/plain",
      bytes: 22,
      items: 1,
      sha256: MingaAgent.Tool.Output.Reference.digest("remote failure preview")
    }

    job = %MingaAgent.Session.JobLedger.Record{
      id: "job-remote",
      epoch: 1,
      command: "mix test",
      cwd: SessionState.project_root(state.workspace) || ".",
      background?: false,
      timeout_secs: 60,
      started_at: now,
      finished_at: now,
      status: {:terminal, :failed, 1},
      output_ref: output_ref,
      preview: "remote failure preview"
    }

    entry =
      MingaEditor.Agent.Tasks.Entry.new(remote_session, 1, 10)
      |> MingaEditor.Agent.Tasks.Entry.bind_conversation(@task)
      |> MingaEditor.Agent.Tasks.Entry.name("Verify remote")
      |> Map.put(:jobs, [job])

    tasks = %{state.agent_connection.tasks | entries: %{remote_session => entry}}
    state = %{state | agent_connection: %{state.agent_connection | tasks: tasks}}

    {opened, review_buf, _review_win, _source} = open_review(state)
    assert Buffer.content(review_buf) =~ "Verification failed · exit 1"

    after_open = press(opened, semantic_target(opened, :task_review_verification))
    active_buf = after_open.workspace.buffers.active
    assert Buffer.buffer_name(active_buf) == "*job-output:#{@task}:job-remote:1*"
    assert Buffer.content(active_buf) == "remote failure preview"
  end

  test "an interrupted rerun supersedes an earlier passed check and remains visible with no file changes",
       %{state: state} do
    state = %{
      state
      | frontend:
          Frontend.accept_capabilities(state.frontend, %Capabilities{
            frontend_type: :native_gui,
            semantic_ui: true
          })
    }

    session = state.workspace.agent_ui.connection.target.session
    now = DateTime.utc_now()
    cwd = SessionState.project_root(state.workspace) || "."

    passed = %MingaAgent.Session.JobLedger.Record{
      id: "job-1",
      epoch: 1,
      command: "mix test",
      cwd: cwd,
      background?: false,
      timeout_secs: 60,
      started_at: now,
      finished_at: now,
      status: {:terminal, :completed, 0},
      output_ref: nil,
      preview: "old passed output"
    }

    interrupted = %MingaAgent.Session.JobLedger.Record{
      id: "job-2",
      epoch: 2,
      command: "mix test",
      cwd: cwd,
      background?: false,
      timeout_secs: 60,
      started_at: now,
      finished_at: now,
      status: {:interrupted, :restart},
      output_ref: nil,
      preview: "interrupted rerun output"
    }

    entry =
      MingaEditor.Agent.Tasks.Entry.new(session, 1, 10)
      |> MingaEditor.Agent.Tasks.Entry.bind_conversation(@task)
      |> MingaEditor.Agent.Tasks.Entry.name("Rerun tests")
      |> Map.put(:jobs, [passed, interrupted])

    tasks = %{state.agent_connection.tasks | entries: %{session => entry}}
    state = %{state | agent_connection: %{state.agent_connection | tasks: tasks}}

    {opened, review_buf, _review_win, _source} = open_review(state)
    assert Buffer.content(review_buf) =~ "Nothing to review."

    {_, _, _, view, _, _} = TaskReviewWorkflow.document(opened.workspace)
    assert Enum.any?(view.nodes, &(&1.kind == :empty_action))

    assert [%{line: vline, fields: vfields}] =
             Enum.filter(view.nodes, &(&1.kind == :summary and &1.id == {:verification}))

    assert vline >= 0xFFFFFFF0
    assert Enum.any?(vfields, &(&1.text == "Verification interrupted"))
    refute Enum.any?(vfields, &(&1.text =~ "Checks passed"))

    after_open = press(opened, semantic_target(opened, :task_review_verification))
    active_buf = after_open.workspace.buffers.active
    assert Buffer.buffer_name(active_buf) == "*job-output:#{@task}:job-2:2*"
    assert Buffer.content(active_buf) == "interrupted rerun output"
  end

  test "a cancelled rerun supersedes an earlier passed check and opens the stopped run output",
       %{state: state} do
    session = state.workspace.agent_ui.connection.target.session
    now = DateTime.utc_now()
    cwd = SessionState.project_root(state.workspace) || "."

    dev_server = %MingaAgent.Session.JobLedger.Record{
      id: "job-0",
      epoch: 1,
      command: "mix phx.server",
      cwd: cwd,
      background?: true,
      timeout_secs: :infinity,
      started_at: now,
      finished_at: nil,
      status: :running,
      output_ref: nil,
      preview: "server running"
    }

    passed = %MingaAgent.Session.JobLedger.Record{
      id: "job-1",
      epoch: 1,
      command: "mix test",
      cwd: cwd,
      background?: false,
      timeout_secs: 60,
      started_at: now,
      finished_at: now,
      status: {:terminal, :completed, 0},
      output_ref: nil,
      preview: "old passed output"
    }

    cancelled = %MingaAgent.Session.JobLedger.Record{
      id: "job-2",
      epoch: 1,
      command: "mix test",
      cwd: cwd,
      background?: true,
      timeout_secs: 60,
      started_at: now,
      finished_at: now,
      status: {:terminal, :cancelled, nil},
      output_ref: nil,
      preview: "stopped rerun output"
    }

    entry =
      MingaEditor.Agent.Tasks.Entry.new(session, 1, 10)
      |> MingaEditor.Agent.Tasks.Entry.bind_conversation(@task)
      |> MingaEditor.Agent.Tasks.Entry.name("Stop rerun")
      |> Map.put(:jobs, [dev_server, passed, cancelled])

    tasks = %{state.agent_connection.tasks | entries: %{session => entry}}
    state = %{state | agent_connection: %{state.agent_connection | tasks: tasks}}

    {opened, review_buf, _review_win, _source} = open_review(state)
    review_text = Buffer.content(review_buf)
    assert review_text =~ "Verification stopped"
    refute review_text =~ "Checks running"
    refute review_text =~ "Checks passed"

    after_open = press(opened, semantic_target(opened, :task_review_verification))
    active_buf = after_open.workspace.buffers.active
    assert Buffer.buffer_name(active_buf) == "*job-output:#{@task}:job-2:1*"
    assert Buffer.content(active_buf) == "stopped rerun output"
  end
end
