defmodule MingaEditor.Shell.Traditional.TaskReviewWorkflow do
  @moduledoc "Loads one task's review offers off the editor mailbox and mounts their tree beside the source or conversation."

  @behaviour MingaEditor.Effect

  alias Minga.Buffer
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Buffer.RenderSnapshot
  alias Minga.Core.Plural
  alias Minga.Events.{BufferChangedEvent, BufferEvent}
  alias Minga.Session.ReviewIndex
  alias Minga.RenderModel.AgentLabel
  alias Minga.RenderModel.UI.EmptyList.Action
  alias Minga.RenderModel.UI.StatusBar.Segment
  alias Minga.RenderModel.Window, as: RenderWindow
  alias MingaAgent.Session.ConnectionTarget
  alias MingaAgent.Session.JobLedger
  alias MingaAgent.Session.JobLedger.Record, as: JobRecord
  alias MingaAgent.Tool.Output.Reference, as: OutputReference
  alias MingaEditor.Agent.DiffReview
  alias MingaEditor.Agent.EditTimeline
  alias MingaEditor.Agent.TaskReview
  alias MingaEditor.Agent.TaskReview.Presentation, as: ReviewPresentation
  alias MingaEditor.Agent.TaskWorkflow
  alias MingaEditor.Agent.Tasks
  alias MingaEditor.Agent.Tasks.Entry
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Commands.Agent, as: AgentCommands
  alias MingaEditor.Effect.{Outcome, Policy, Request}
  alias MingaEditor.EffectScheduler
  alias MingaEditor.FeatureState
  alias MingaEditor.FoldMap
  alias MingaEditor.FocusOwner
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.Input
  alias MingaEditor.Layout
  alias MingaEditor.MessageLog
  alias MingaEditor.Mouse.Target.Text, as: TextTarget
  alias MingaEditor.PromptUI
  alias MingaEditor.Quickfix
  alias MingaEditor.QuickfixWorkflow
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.DiagnosticsDrawerWorkflow
  alias MingaEditor.Shell.Traditional.InFileReview
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.ReviewWriteRelay
  alias MingaEditor.Shell.Traditional.QuickfixDrawerWorkflow
  alias MingaEditor.Shell.Traditional.TasksDrawerWorkflow
  alias MingaEditor.Shell.Traditional.WhichKeyWorkflow
  alias MingaEditor.UI.Picker.AgentRetainedOutputSource
  alias MingaEditor.State
  alias MingaEditor.State.{Conversation, Conversations}
  alias MingaEditor.State.Tab
  alias MingaEditor.State.TabBar
  alias MingaEditor.Viewport
  alias MingaEditor.State.Mouse, as: MouseState
  alias MingaEditor.State.Windows
  alias MingaEditor.{Window, WindowFocus, WindowTree}
  alias MingaEditor.UI.Prompt.KeepTaskReview
  alias MingaEditor.UI.Prompt.RejectTaskReview

  @buffer_name "*minga-review*"
  @chrome_first 0xFFFFFFF0
  @terminal_review_width 52
  @native_review_width 60
  @max_prior_decision_views 8

  @type frame_labels :: {title :: String.t(), footer :: String.t(), keys :: String.t()}

  @typep origin :: :manual | {:conversation, Window.id(), pos_integer()}
  @typep pane :: {Buffer.t(), Window.id(), Window.id(), ConnectionTarget.t(), origin()}
  @typep presentation :: {TaskReview.t(), pane()}
  @typep refresh_source :: :all | Buffer.t() | BufferEvent.t()
  @typep source :: {Window.id(), pid()}
  @typep anchor_content :: {:buffer, Buffer.t()} | {:agent_chat, Conversation.id()}
  @type source_selection ::
          {Window.id(), pid(), Path.t(), BufferProcess.review_target(), pos_integer(),
           pos_integer()}
  @typep decision_job ::
           {Buffer.t(), BufferProcess.review_target()}
           | {:at, Buffer.t(), Path.t(), Minga.Buffer.UndoHistory.review_location()}
           | {:listed, Buffer.t(), Path.t(),
              {:ok, BufferProcess.review_target()} | {:error, :stale_review}}
  @typep failed_file :: Path.t() | Buffer.t()
  @typep action ::
           :open
           | :open_with_quickfix
           | {:open_file, String.t()}
           | {:decide, pane() | nil, TaskReview.decision(), [decision_job()]}
           | {:refresh, pane() | nil}
           | {:diff, pane(), TaskReview.entry()}
           | {:file_diffs, pane(), Path.t(), [TaskReview.entry()]}
           | {:verify_keep_all, pane(), pos_integer(), [TaskReview.entry()]}
           | {:source_projection, source_selection(), reference()}
  @typep file_previews ::
           {%{
              optional(TaskReview.key()) =>
                {BufferProcess.review_target(), [TaskReview.diff_line()]}
            }, %{optional(TaskReview.key()) => {BufferProcess.review_target(), String.t()}}}
  @typep result ::
           {:opened, TaskReview.t()}
           | {:open_settled_file, Path.t(), TaskReview.t()}
           | {:decided, TaskReview.t(), [{failed_file(), term()}]}
           | {:diff, TaskReview.key(), BufferProcess.review_target(), [TaskReview.diff_line()]}
           | {:file_diffs, Path.t(), file_previews()}
           | {:verified_keep_all, pos_integer(), file_previews()}
           | {:source_projection, TaskReview.SourceProjection.t() | nil}
  @type t :: %__MODULE__{
          tab: Tab.id(),
          editor: pid(),
          focus_origin: Window.id(),
          target: ConnectionTarget.t(),
          generation: non_neg_integer(),
          mount_epoch: reference() | nil,
          origin: origin(),
          anchor: Window.id(),
          anchor_content: anchor_content(),
          review: TaskReview.t(),
          buffers: [Buffer.t()],
          paths: [String.t()],
          project_root: String.t() | nil,
          file_options: keyword(),
          preload_file_diffs?: boolean(),
          action: action(),
          writer: pid() | nil,
          deferred_open:
            {reference(), Minga.RenderModel.UI.FocusOwner.t(), atom(), Window.Content.t() | nil}
            | nil
        }
  @enforce_keys [
    :tab,
    :editor,
    :focus_origin,
    :target,
    :generation,
    :mount_epoch,
    :anchor,
    :anchor_content,
    :review,
    :buffers,
    :paths,
    :file_options
  ]
  defstruct [
    :tab,
    :editor,
    :focus_origin,
    :target,
    :generation,
    :mount_epoch,
    :anchor,
    :anchor_content,
    :review,
    :buffers,
    :paths,
    :file_options,
    project_root: nil,
    preload_file_diffs?: false,
    origin: :manual,
    action: :open,
    writer: nil,
    deferred_open: nil
  ]

  @doc "Refreshes a retained review when returning to its originating tab."
  @spec resume(State.t()) :: State.t()
  def resume(state), do: state |> restyle() |> refresh_for_source(:all)

  @doc "Reconciles a mounted Review when the workspace changes its exact task connection."
  @spec connection_changed(State.t(), MingaAgent.Session.ConnectionSnapshot.t() | nil) ::
          State.t()
  def connection_changed(state, previous) do
    previous_target = if previous, do: previous.target
    current_target = connection_target(state)
    state = if previous_target != current_target, do: clear_open(state), else: state

    case mounted_review(state.workspace) do
      {review, pane, version, view, source} when previous_target != current_target ->
        workspace =
          SessionState.put_feature_state(
            state.workspace,
            :builtin,
            :task_review,
            {review, pane, version, ReviewPresentation.reoffer(view, next_identity()), source}
          )

        %{state | workspace: workspace}
        |> Layout.invalidate()
        |> refresh_projection()

      _ ->
        state
    end
  end

  @doc "Updates the task summary from a changed entry without observing file histories."
  @spec task_changed(State.t(), Tasks.t(), pid()) :: State.t()
  def task_changed(state, before, session) do
    with {review, {_, _, _, %ConnectionTarget{session: ^session} = target, _} = pane, _, _, _} <-
           mounted_review(state.workspace),
         {:ok, entry} <- Tasks.fetch(state.agent_connection.tasks, session, review.task) do
      if Tasks.fetch(before, session, review.task) != {:ok, entry} and
           review_connection_current?(state, target) do
        display_description(state, pane, review, entry)
      else
        state
      end
    else
      _ -> state
    end
  end

  @spec display_description(State.t(), pane(), TaskReview.t(), Entry.t()) :: State.t()
  defp display_description(state, pane, review, entry) do
    described = describe_entry(state, review, review.root, entry)
    if described != review, do: display(state, pane, described, false), else: state
  end

  @spec review_connection_current?(State.t(), ConnectionTarget.t()) :: boolean()
  defp review_connection_current?(state, target) do
    target == connection_target(state) or
      match?(
        {:ok, %Conversation{ui: %{connection: %{target: ^target}}}},
        Conversations.fetch(state, target.session_id)
      )
  end

  @doc "Repaints an open review after a theme change without replacing its text or moving its cursor."
  @spec restyle(State.t()) :: State.t()
  def restyle(state) do
    case presentation(state) do
      {_, {buffer, _, _, _, _} = pane} ->
        if pane_present?(state, pane) do
          {_, ^pane, _, view, _} = mounted(state.workspace)
          theme = state.appearance.theme
          :ok = Buffer.batch_decorations(buffer, &ReviewPresentation.decorate(&1, view, theme))
        end

      nil ->
        :ok
    end

    state
  catch
    :exit, {:noproc, _call} -> state
  end

  @doc "Reconciles a source whose review history changed without a text edit."
  @spec source_changed(State.t(), BufferEvent.t()) :: State.t()
  def source_changed(state, event), do: refresh_for_source(state, event)

  @doc "Re-observes tracked offers after any edit and inventories a task's first attributed edit."
  @spec source_edited(State.t(), BufferChangedEvent.t()) :: State.t()
  def source_edited(state, %BufferChangedEvent{buffer: buffer, source: source}) do
    task = UIState.task_id(state.workspace.agent_ui)

    case source do
      {:minga, ^task, _} ->
        refresh_for_source(state, :all)

      {:minga, _other_task, _} ->
        if presentation(state) != nil,
          do: refresh_for_source(state, :all),
          else: refresh_for_source(state, buffer)

      _other ->
        refresh_for_source(state, buffer)
    end
  end

  @doc "Re-observes the committed timeline after a task writes a file not yet in the editor."
  @spec timeline_edited(State.t()) :: State.t()
  def timeline_edited(state), do: refresh_for_source(state, :all)

  @doc "Retries the originating tab's explicit open before its automatic refresh."
  @spec retry_refresh(State.t(), Tab.id()) :: State.t()
  def retry_refresh(state, tab_id) do
    if tab(state) == tab_id, do: state |> reconcile_open() |> retry_open_or_refresh(), else: state
  end

  @spec retry_open_or_refresh(State.t()) :: State.t()
  defp retry_open_or_refresh(state) do
    case pending_open(state) do
      {:waiting, effect} -> admit_deferred_open(state, effect)
      _ -> if refresh_needed?(state), do: refresh_for_source(state, :all), else: state
    end
  end

  @doc "Reports whether the mounted task review holds unreviewed entries for `task_id`."
  @spec pending_for_task?(SessionState.t(), String.t()) :: boolean()
  def pending_for_task?(workspace, task_id) when is_binary(task_id) do
    match?({%TaskReview{task: ^task_id, pending: [_ | _]}, _, _, _, _}, mounted_review(workspace))
  end

  @doc "Reports whether any retained tab snapshot holds an unreviewed task review for `task_id`."
  @spec pending_for_task_in_tabs?(TabBar.t() | nil, String.t()) :: boolean()
  def pending_for_task_in_tabs?(%TabBar{tabs: tabs}, task_id) when is_binary(task_id) do
    Enum.any?(tabs, fn %Tab{context: context} ->
      pending_for_task_in_context?(context, task_id)
    end)
  end

  def pending_for_task_in_tabs?(nil, task_id) when is_binary(task_id), do: false

  @doc "Returns the pending file paths in the mounted task review for `task_id`."
  @spec pending_paths_for_task(SessionState.t(), String.t()) :: [String.t()]
  def pending_paths_for_task(workspace, task_id) when is_binary(task_id) do
    case mounted_review(workspace) do
      {%TaskReview{task: ^task_id, pending: pending}, _, _, _, _} ->
        for entry <- pending, path = elem(entry, 1), is_binary(path), do: path

      _other ->
        []
    end
  end

  @doc "Returns the pending file paths across any retained tab snapshots for `task_id`."
  @spec pending_paths_for_task_in_tabs(TabBar.t() | nil, String.t()) :: [String.t()]
  def pending_paths_for_task_in_tabs(%TabBar{tabs: tabs}, task_id) when is_binary(task_id) do
    Enum.flat_map(tabs, fn %Tab{context: context} ->
      pending_paths_for_task_in_context(context, task_id)
    end)
  end

  def pending_paths_for_task_in_tabs(nil, task_id) when is_binary(task_id), do: []

  @spec pending_for_task_in_context?(Tab.context() | Tab.legacy_context(), String.t()) ::
          boolean()
  defp pending_for_task_in_context?(context, task_id) do
    %Tab.Context{windows: windows, feature_state: feature_state} = Tab.Context.from_map(context)

    match?(
      {%TaskReview{task: ^task_id, pending: [_ | _]}, _, _, _, _},
      mounted_review_in(windows, feature_state)
    )
  end

  @spec pending_paths_for_task_in_context(Tab.context() | Tab.legacy_context(), String.t()) ::
          [String.t()]
  defp pending_paths_for_task_in_context(context, task_id) do
    %Tab.Context{windows: windows, feature_state: feature_state} = Tab.Context.from_map(context)

    case mounted_review_in(windows, feature_state) do
      {%TaskReview{task: ^task_id, pending: pending}, _, _, _, _} ->
        for entry <- pending, path = elem(entry, 1), is_binary(path), do: path

      _other ->
        []
    end
  end

  @doc "Counts unique files with unreviewed entries in the mounted task review."
  @spec pending_file_count(SessionState.t()) :: non_neg_integer()
  def pending_file_count(workspace) do
    case mounted_review(workspace) do
      {%TaskReview{pending: pending}, _, _, _, _} ->
        pending |> Enum.map(&elem(&1, 1)) |> MapSet.new() |> MapSet.size()

      nil ->
        0
    end
  end

  @doc "Returns non-blocking mounted review pending and decision counts keyed by expanded file path."
  @spec review_counts_for_task(SessionState.t(), String.t() | nil) ::
          {boolean(), %{optional(String.t()) => pos_integer()},
           %{optional(String.t()) => {non_neg_integer(), non_neg_integer()}}}
  def review_counts_for_task(%SessionState{} = workspace, task_id) when is_binary(task_id) do
    root = SessionState.project_root(workspace) || "."

    case mounted_review(workspace) do
      {%TaskReview{task: ^task_id, pending: pending, decisions: decisions}, _, _, _, _} ->
        pending_counts =
          Enum.reduce(pending, %{}, fn {_, path, _, _, _}, acc ->
            Map.update(acc, Path.expand(path, root), 1, &(&1 + 1))
          end)

        decision_counts =
          Map.new(decisions, fn {path, kept, rejected, _lines} ->
            {Path.expand(path, root), {kept, rejected}}
          end)

        {true, pending_counts, decision_counts}

      _other ->
        {false, %{}, %{}}
    end
  end

  def review_counts_for_task(%SessionState{}, _task_id), do: {false, %{}, %{}}

  @doc "Reports admitted review work and any follow-up refresh waiting for admission."
  @spec pending?(State.t()) :: boolean()
  def pending?(state) do
    waiting_open?(state) or
      (refresh_needed?(state) and not is_nil(refresh_subject(state, :all)) and
         not is_nil(anchor(state))) or
      EffectScheduler.active_activity?(state.effect_scheduler, :task_review) or
      (not is_nil(source_selection(state.workspace)) and
         EffectScheduler.active_activity?(state.effect_scheduler, :task_review_source))
  end

  @spec refresh_for_source(State.t(), refresh_source()) :: State.t()
  defp refresh_for_source(%State{effect_scheduler: nil} = state, _source), do: state

  defp refresh_for_source(state, source) do
    with {review, pane} <- refresh_subject(state, source),
         %Window{} = window <- anchor(state) do
      schedule_refresh(state, window, review, pane)
    else
      _ -> if source == :all, do: mark_refresh(state, false), else: state
    end
  end

  @spec schedule_refresh(State.t(), Window.t(), TaskReview.t(), pane() | nil) :: State.t()
  defp schedule_refresh(state, window, review, pane) do
    if waiting_open?(state) do
      mark_refresh(state, true)
    else
      effect = %{capture(state, window, review) | action: {:refresh, pane}}

      case EffectScheduler.schedule(state.effect_scheduler, request(effect)) do
        {:ok, _, _} -> mark_refresh(state, false)
        {:error, :queue_full} -> mark_refresh(state, true)
        {:error, reason} -> failure(mark_refresh(state, false), reason)
      end
    end
  end

  @spec refresh_subject(State.t(), refresh_source()) :: {TaskReview.t(), pane() | nil} | nil
  defp refresh_subject(state, source) do
    task = UIState.task_id(state.workspace.agent_ui)
    target = connection_target(state)
    list = state.interaction.quickfix

    quickfix? =
      list.source == {:task_review, task, tab(state), target} and quickfix_source?(list, source)

    case presentation(state) do
      {%TaskReview{task: ^task} = review, {_, _, _, ^target, _} = pane} ->
        if pending_source?(review, source) or quickfix?, do: {review, pane}

      _ ->
        if quickfix?, do: {current_or_new(state, task), nil}
    end
  end

  @spec quickfix_source?(Quickfix.t(), refresh_source()) :: boolean()
  defp quickfix_source?(_list, :all), do: true
  defp quickfix_source?(list, %BufferEvent{buffer: buffer}), do: quickfix_source?(list, buffer)

  defp quickfix_source?(%Quickfix{} = list, buffer),
    do: Enum.any?(Quickfix.entries(list), &match?({_, _, {:review_unit, ^buffer, _, _}}, &1))

  @spec refresh_needed?(State.t()) :: boolean()
  defp refresh_needed?(state),
    do: SessionState.get_feature_state(state.workspace, :builtin, :task_review_refresh) == true

  @spec mark_refresh(State.t(), boolean()) :: State.t()
  defp mark_refresh(state, needed?) do
    if refresh_needed?(state) == needed? do
      state
    else
      workspace =
        if needed?,
          do:
            SessionState.put_feature_state(state.workspace, :builtin, :task_review_refresh, true),
          else: SessionState.drop_feature_state(state.workspace, :builtin, :task_review_refresh)

      %{state | workspace: workspace}
    end
  end

  @spec pending_source?(TaskReview.t(), refresh_source()) :: boolean()
  defp pending_source?(_review, :all), do: true

  defp pending_source?(%TaskReview{multiple_agents?: true}, %BufferEvent{}), do: true

  defp pending_source?(review, %BufferEvent{buffer: buffer, path: path}) do
    pending_source?(review, buffer) or List.keymember?(review.decisions, path, 0)
  end

  defp pending_source?(review, buffer),
    do: Enum.any?(review.pending, &match?({{^buffer, _}, _, _, _, _}, &1))

  @doc "Opens or refreshes the review for the task connected to this workspace."
  @spec open(State.t()) :: State.t()
  def open(%State{} = state), do: open(state, :open)

  @doc "Lists the task's unreviewed changes in the editor's shared quickfix list and shows them in the quickfix drawer."
  @spec open_quickfix(State.t()) :: State.t()
  def open_quickfix(%State{} = state), do: open(state, :open_with_quickfix)

  @doc "Opens the task review on the changed file selected in the edit timeline."
  @spec open_file(State.t(), String.t()) :: State.t()
  def open_file(%State{} = state, path) when is_binary(path), do: open(state, {:open_file, path})

  @doc "Opens Review for the exact Talk pane resolved from its committed footer."
  @spec open_from_talk(State.t(), Window.t()) :: State.t()
  def open_from_talk(state, %Window{content: {:agent_chat, task}} = conversation) do
    case connection_target(state) do
      %ConnectionTarget{session_id: ^task} = target ->
        open_for_conversation(state, conversation, target, :open)

      _changed ->
        state
    end
  end

  def open_from_talk(state, %Window{}), do: state

  @spec open(State.t(), :open | :open_with_quickfix | {:open_file, String.t()}) :: State.t()
  defp open(state, intent) do
    focused = Conversations.focused_id(state)

    case connection_target(state) do
      %ConnectionTarget{session_id: task} = target
      when is_binary(task) and (is_nil(focused) or focused == task) ->
        open_from_focus(state, focused, target, intent)

      _unconnected ->
        NoticeWorkflow.publish(state, "Open a task and a file to review its changes")
    end
  end

  @spec open_from_focus(
          State.t(),
          Conversation.id() | nil,
          ConnectionTarget.t(),
          :open | :open_with_quickfix | {:open_file, String.t()}
        ) :: State.t()
  defp open_from_focus(state, nil, target, intent),
    do: open_for_target(state, anchor(state), retain_manual_origin(state, target), target, intent)

  defp open_from_focus(state, task, target, intent) when is_binary(task) do
    case Windows.find_conversation(state.workspace.windows, task) do
      {_id, conversation} -> open_for_conversation(state, conversation, target, intent)
      nil -> open_for_target(state, nil, :manual, target, intent)
    end
  end

  @spec open_for_conversation(
          State.t(),
          Window.t(),
          ConnectionTarget.t(),
          :open | :open_with_quickfix | {:open_file, String.t()}
        ) :: State.t()
  defp open_for_conversation(state, conversation, target, intent) do
    anchor = conversation_review_source(state.workspace.windows, conversation)
    origin = {:conversation, conversation.id, Window.accessibility_generation(conversation)}
    open_for_target(state, anchor, origin, target, intent)
  end

  @spec open_for_target(
          State.t(),
          Window.t() | nil,
          origin(),
          ConnectionTarget.t(),
          :open | :open_with_quickfix | {:open_file, String.t()}
        ) :: State.t()
  defp open_for_target(state, %Window{} = anchor, origin, target, intent) do
    effect = capture(state, anchor, current_or_new(state, target.session_id))
    schedule_open(state, %{effect | action: intent, origin: origin})
  end

  defp open_for_target(state, nil, _origin, _target, _intent),
    do:
      NoticeWorkflow.publish(state, "Open a file in this task's workspace to review its changes")

  @spec conversation_review_source(Windows.t(), Window.t()) :: Window.t() | nil
  defp conversation_review_source(windows, %Window{launched_from: source} = conversation) do
    case Windows.fetch(windows, source) do
      {:ok, %Window{content: {:buffer, _}, buffer_role: :ordinary} = window} -> window
      _missing -> if is_nil(Windows.first_ordinary(windows)), do: conversation
    end
  end

  @spec retain_manual_origin(State.t(), ConnectionTarget.t()) :: origin()
  defp retain_manual_origin(state, target) do
    case presentation(state) do
      {_, {_, _, _, ^target, {:conversation, _, _} = origin} = pane} ->
        if pane_present?(state, pane) and
             conversation_return(state, state.workspace.windows, target, origin) != nil,
           do: origin,
           else: :manual

      _ ->
        :manual
    end
  end

  @doc "Returns the review only when its exact generated buffer has keyboard focus."
  @spec focused(State.t()) :: {TaskReview.t(), {Buffer.t(), Window.id(), Window.id()}} | nil
  def focused(state) do
    case focused_pane(state) do
      {review, {buffer, window, parent, _, _}} -> {review, {buffer, window, parent}}
      nil -> nil
    end
  end

  @doc "Focuses the mounted review only when it belongs to the conversation invoking Tab."
  @spec focus_from_conversation(State.t()) :: State.t()
  def focus_from_conversation(state) do
    case {Conversations.focused_id(state), connection_target(state), presentation(state)} do
      {id, %ConnectionTarget{session_id: id} = target, {_, {_, window, _, target, _} = pane}}
      when is_binary(id) ->
        if pane_present?(state, pane), do: WindowFocus.focus(state, window), else: open(state)

      {id, %ConnectionTarget{session_id: id}, nil} when is_binary(id) ->
        open(state)

      _other ->
        NoticeWorkflow.publish(state, "No Review for this conversation is available")
    end
  end

  @doc "Focuses the mounted Review pane without rebuilding its state."
  @spec focus_pane(State.t()) :: State.t()
  def focus_pane(state) do
    case presentation(state) do
      {_, {_, window, _, _, _}} -> WindowFocus.focus(state, window)
      nil -> state
    end
  end

  @doc "Returns to the exact visible conversation without replacing or closing Review."
  @spec focus_conversation(State.t()) :: State.t()
  def focus_conversation(state) do
    with {_, {_, _, _, %ConnectionTarget{session_id: id, session: session} = target, _}} <-
           focused_pane(state) || presentation(state),
         {:ok, %Conversation{session: ^session, ui: %{connection: %{target: ^target}}}} <-
           Conversations.fetch(state, id),
         {window, _} <- Windows.find_conversation(state.workspace.windows, id) do
      WindowFocus.focus(state, window)
    else
      _unavailable -> NoticeWorkflow.publish(state, "That conversation is not open")
    end
  end

  @doc "Returns the selected Review file only for the task that owns the timeline."
  @spec selected_path(SessionState.t(), String.t() | nil) :: String.t() | nil
  def selected_path(%SessionState{} = workspace, task) when is_binary(task) do
    with {%TaskReview{task: ^task} = review, _, _, _, _} <-
           SessionState.get_feature_state(workspace, :builtin, :task_review),
         {_, path, _, _, _} <- TaskReview.selected(review) do
      path
    else
      _ -> nil
    end
  end

  def selected_path(%SessionState{}, nil), do: nil

  @doc "Projects only the selected offer bound to the still-mounted Review and its exact source pane."
  @spec source_selection(SessionState.t()) :: source_selection() | nil
  def source_selection(%SessionState{windows: windows} = workspace) do
    with {review, _pane, {id, buffer}} <- mounted_source(workspace),
         {:ok, %Window{content: {:buffer, ^buffer}}} <- Windows.fetch(windows, id),
         {^buffer, path, offer, index, total} <- TaskReview.selected_position(review) do
      if WindowTree.member?(windows.tree, id), do: {id, buffer, path, offer, index, total}
    else
      _ -> nil
    end
  end

  @doc "The special Review pane's buffer name."
  @spec buffer_name() :: String.t()
  def buffer_name, do: @buffer_name

  @doc "Returns review modeline facts for the focused pane that owns them."
  @spec modeline_review(State.t()) ::
          {TaskReview.t(), :review | :source, source_selection() | nil} | nil
  def modeline_review(%State{workspace: %{windows: windows} = workspace}) do
    case mounted_review(workspace) do
      {review, {_, id, _, _, _}, _, _, _} when id == windows.active ->
        {review, :review, source_selection(workspace)}

      _ ->
        source_modeline(workspace)
    end
  end

  @doc "Binds a modeline action to the presented Review offer and its exact mounted source."
  @spec modeline_selection_target(State.t(), source_selection()) ::
          Segment.task_review_selection()
  def modeline_selection_target(state, {source, buffer, _, _, _, _}) do
    {_, {_, window, _, _, _}, _, view, _} = mounted_review(state.workspace)
    {:ok, pane} = Windows.fetch(state.workspace.windows, source)
    {version, sequence} = Buffer.sync_revision(buffer)

    {window, view.generation, view.offer, source, pane.accessibility_generation, version,
     sequence}
  end

  @doc "Activates a native modeline action only while its presented selection and source are current."
  @spec activate_modeline_selection(
          State.t(),
          :task_review_next | :diagnostics_list,
          Segment.task_review_selection()
        ) :: State.t()
  def activate_modeline_selection(
        state,
        command,
        {window, generation, offer, source, source_generation, version, sequence}
      ) do
    with %{surface: :editor} <- FocusOwner.derive(state),
         :normal <- Minga.Editing.mode(state),
         {_, {_, ^window, _, _, _}} <- focused_current(state),
         {_, _, _, %{generation: ^generation, offer: ^offer}, _} <-
           mounted_review(state.workspace),
         {^source, buffer, path, review_offer, _, _} <- source_selection(state.workspace),
         {:ok,
          %Window{accessibility_generation: ^source_generation, content: {:buffer, ^buffer}} =
            pane} <-
           Windows.fetch(state.workspace.windows, source),
         ^path <- Buffer.file_path(buffer),
         :ok <- Buffer.review_offer_current(buffer, {version, sequence}, review_offer) do
      case command do
        :task_review_next -> MingaEditor.Commands.execute(state, :task_review_next)
        :diagnostics_list -> DiagnosticsDrawerWorkflow.open(state, pane)
      end
    else
      _stale -> state
    end
  catch
    :exit, {:noproc, _} -> state
  end

  @spec source_modeline(SessionState.t()) ::
          {TaskReview.t(), :source, source_selection() | nil} | nil
  defp source_modeline(%SessionState{windows: windows} = workspace) do
    # The mounted Review owns its bound source even while another conversation is selected.
    # Source-selection actions still require their current connection; only the modeline's task identity is independent.
    case mounted_review(workspace) do
      {review, _pane, _version, _view, {id, buffer}} when id == windows.active ->
        if WindowTree.member?(windows.tree, id) and
             match?({:ok, %Window{content: {:buffer, ^buffer}}}, Windows.fetch(windows, id)),
           do: {review, :source, source_selection(workspace)}

      _ ->
        nil
    end
  end

  @doc "Returns terminal frame labels for the mounted Review and its bound source, not other splits."
  @spec frame_labels(SessionState.t()) :: %{optional(Window.id()) => frame_labels()}
  def frame_labels(%SessionState{windows: windows} = workspace) do
    case mounted_review(workspace) do
      {review, {_, review_window, _, _, _}, _, _, _} ->
        {footer, keys} = ReviewPresentation.footer(review)

        frame_title =
          if review.multiple_agents?,
            do: @buffer_name <> " · " <> AgentLabel.short(review.title) <> "  Review",
            else: @buffer_name <> "  Review"

        labels = %{review_window => {frame_title, footer, keys}}

        with false <- empty_review?(review),
             {_, _, {id, buffer}} <- mounted_source(workspace),
             {:ok, %Window{content: {:buffer, ^buffer}}} <- Windows.fetch(windows, id) do
          Map.put(labels, id, {"", "", ""})
        else
          _ -> labels
        end

      nil ->
        %{}
    end
  end

  @spec mounted_source(SessionState.t()) :: {TaskReview.t(), pane(), source() | nil} | nil
  defp mounted_source(%SessionState{agent_ui: %{connection: connection}} = workspace) do
    case mounted_review(workspace) do
      {review, {_, _, _, target, _} = pane, _, _, source} ->
        if match?(%{target: ^target}, connection), do: {review, pane, source}

      nil ->
        nil
    end
  end

  @spec mounted_review(SessionState.t()) ::
          {TaskReview.t(), pane(), non_neg_integer(), ReviewPresentation.t(), source() | nil}
          | nil
  defp mounted_review(%SessionState{windows: windows, feature_state: feature_state}) do
    mounted_review_in(windows, feature_state)
  end

  @spec mounted_review_in(Windows.t() | nil, FeatureState.t() | nil) ::
          {TaskReview.t(), pane(), non_neg_integer(), ReviewPresentation.t(), source() | nil}
          | nil
  defp mounted_review_in(%Windows{} = windows, %FeatureState{} = feature_state) do
    with {_, {buffer, id, _, _, _}, _, _, _} = mounted <-
           FeatureState.get(feature_state, :builtin, :task_review),
         {:ok, %Window{content: {:buffer, ^buffer}}} <- Windows.fetch(windows, id) do
      if WindowTree.member?(windows.tree, id), do: mounted
    else
      _ -> nil
    end
  end

  defp mounted_review_in(_windows, _feature_state), do: nil

  @doc "Displays the source header only on the window and history revision that own it."
  @spec source_header(source_selection() | nil, Window.id(), pid(), RenderSnapshot.t()) ::
          RenderWindow.review_source() | nil
  def source_header(
        {id, buffer, path, offer, ordinal, total},
        id,
        buffer,
        %RenderSnapshot{file_path: path} = snapshot
      ) do
    if BufferProcess.review_offer_observed?(offer, buffer, snapshot),
      do: %{path: path, ordinal: ordinal, total: total}
  end

  def source_header(_selection, _id, _buffer, %RenderSnapshot{}), do: nil

  @doc "Returns the projection only while its exact source selection is mounted."
  @spec source_projection(SessionState.t()) :: TaskReview.SourceProjection.t() | nil
  def source_projection(workspace) do
    case SessionState.get_feature_state(workspace, :builtin, :task_review_source) do
      {selection, _, %TaskReview.SourceProjection{} = projection} ->
        if selection == source_selection(workspace), do: projection

      _ ->
        nil
    end
  end

  @spec refresh_projection(State.t(), boolean()) :: State.t()
  defp refresh_projection(state, force? \\ false) do
    selection = source_selection(state.workspace)
    prior = SessionState.get_feature_state(state.workspace, :builtin, :task_review_source)

    cond do
      is_nil(selection) ->
        clear_source_projection(state, prior)

      not force? and match?({^selection, _, _}, prior) ->
        state

      is_nil(state.effect_scheduler) ->
        state

      true ->
        {review, _, _, _, _} = mounted(state.workspace)
        {:ok, window} = Windows.fetch(state.workspace.windows, elem(selection, 0))
        token = make_ref()

        effect = %{
          capture(state, window, review)
          | action: {:source_projection, selection, token}
        }

        previous =
          case prior do
            {^selection, _, projection} -> projection
            _ -> nil
          end

        case EffectScheduler.schedule(state.effect_scheduler, request(effect)) do
          {:ok, _, _} ->
            put_source_projection(state, selection, token, previous)

          {:error, reason} ->
            failure(put_source_projection(state, selection, token, nil), reason)
        end
    end
  end

  @spec clear_source_projection(State.t(), term()) :: State.t()
  defp clear_source_projection(state, nil), do: state

  defp clear_source_projection(state, _prior) do
    _ = EffectScheduler.cancel_resource(state.effect_scheduler, {:task_review_source, tab(state)})

    workspace = SessionState.drop_feature_state(state.workspace, :builtin, :task_review_source)
    %{state | workspace: workspace}
  end

  @spec apply_source_projection(State.t(), Outcome.t(), t()) :: {State.t(), Outcome.t()}
  defp apply_source_projection(
         state,
         outcome,
         %{action: {:source_projection, selection, token}} = effect
       ) do
    current = SessionState.get_feature_state(state.workspace, :builtin, :task_review_source)

    if effect.tab == tab(state) and selection == source_selection(state.workspace) and
         match?({^selection, ^token, _}, current) do
      case outcome.value do
        {:completed, {:source_projection, projection}} ->
          {_, _, previous} = current

          projection = retain_projection(previous, projection)

          {put_source_projection(state, selection, token, projection), outcome}

        {:failed, _reason} ->
          {put_source_projection(state, selection, token, nil), outcome}

        _ ->
          {state, outcome}
      end
    else
      {state, Outcome.stale(outcome, :review_source_changed)}
    end
  end

  @spec retain_projection(
          TaskReview.SourceProjection.t() | nil,
          TaskReview.SourceProjection.t() | nil
        ) ::
          TaskReview.SourceProjection.t() | nil
  defp retain_projection(
         %TaskReview.SourceProjection{version: version} = previous,
         %TaskReview.SourceProjection{version: version}
       ),
       do: previous

  defp retain_projection(_previous, projection), do: projection

  @spec put_source_projection(
          State.t(),
          source_selection(),
          reference(),
          TaskReview.SourceProjection.t() | nil
        ) ::
          State.t()
  defp put_source_projection(state, selection, token, projection) do
    workspace =
      SessionState.put_feature_state(
        state.workspace,
        :builtin,
        :task_review_source,
        {selection, token, projection}
      )

    %{state | workspace: workspace}
  end

  @doc """
  Returns the committed logical document and its pane disclosure/selection.

  Body fields use half-open UTF-8 byte ranges within `node.line`; stationary
  chrome fields use reserved line IDs starting at 0xFFFFFFF0, with the same
  range convention relative to their own chrome row, never buffer bytes.
  Document generation identifies the installed rows, while `document.offer`
  identifies the exact selection/inventory shown when a decision was offered.
  Neither is a row identity or a source history revision.
  """
  @spec document(SessionState.t()) ::
          {Window.id(), Buffer.t(), non_neg_integer(), ReviewPresentation.t(), FoldMap.t(),
           TaskReview.key() | nil}
          | nil
  def document(workspace) do
    with {review, {buffer, id, _, target, _}, version, view, _} <- mounted_review(workspace),
         {:ok, window} <- Windows.fetch(workspace.windows, id) do
      view =
        if match?(%{target: ^target}, workspace.agent_ui.connection),
          do: view,
          else: ReviewPresentation.reoffer(view, 0)

      {id, buffer, version, view, window.fold_map, review.selected}
    else
      _ -> nil
    end
  end

  @doc "Accepts measured body fit only for the exact still-mounted Review document and pane."
  @spec fit(State.t(), Window.id(), pos_integer(), pos_integer(), pos_integer()) :: State.t()
  def fit(state, id, generation, columns, rows)
      when columns > 0 and columns <= 0xFFFF and rows > 0 and rows <= 0xFFFF do
    case document(state.workspace) do
      {^id, _, _, %{generation: ^generation}, _, _} ->
        {:ok, window} = Windows.fetch(state.workspace.windows, id)
        fitted = Window.report_content_fit(window, columns, rows)
        %{state | workspace: SessionState.replace_window(state.workspace, id, fitted)}

      _ ->
        state
    end
  end

  def fit(state, _id, _generation, _columns, _rows), do: state

  @doc "Applies an action from an exact committed Review field; stale consent never moves focus."
  @spec press(
          State.t(),
          Window.id(),
          pos_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) :: State.t()
  def press(state, window, generation, line, field, offer)
      when line >= 0 and field >= 0 do
    case mounted(state.workspace) do
      {review, {_buffer, ^window, _, _, _} = pane, _, %{generation: ^generation} = view, _} ->
        press_current_generation(state, review, pane, view, line, field, offer)

      {review, {_buffer, ^window, _, target, _}, _, %{generation: current_gen}, _}
      when current_gen != generation and is_integer(offer) and offer > 0 ->
        if stale_feedback_eligible?(state, review, target) and
             stale_decision_press?(state.workspace, generation, line, field, offer),
           do: stale_review_feedback(state),
           else: state

      _ ->
        state
    end
  end

  @spec press_current_generation(
          State.t(),
          TaskReview.t(),
          pane(),
          ReviewPresentation.t(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) :: State.t()
  defp press_current_generation(
         state,
         review,
         {buffer, window, _, _, _} = pane,
         view,
         line,
         field,
         offer
       ) do
    with {:ok, %Window{content: {:buffer, ^buffer}} = review_window} <-
           Windows.fetch(state.workspace.windows, window),
         action when action != nil <- ReviewPresentation.field_action(view, line, field) do
      dispatch_pressed_action(state, review, pane, view, review_window, line, action, offer)
    else
      _ -> state
    end
  end

  @spec dispatch_pressed_action(
          State.t(),
          TaskReview.t(),
          pane(),
          ReviewPresentation.t(),
          Window.t(),
          non_neg_integer(),
          ReviewPresentation.action(),
          non_neg_integer()
        ) :: State.t()
  defp dispatch_pressed_action(
         state,
         review,
         {_, _, _, target, _} = pane,
         view,
         review_window,
         line,
         action,
         offer
       ) do
    folds = review_window.fold_map

    cond do
      FoldMap.folded?(folds, line) ->
        state

      not action_offered?(view, action, offer) ->
        if native_gui?(state) and decision_action?(action) and
             stale_feedback_eligible?(state, review, target),
           do: stale_review_feedback(state),
           else: state

      action_available?(review, view, folds, action) ->
        press_action(state, review, pane, action, 1)

      missing_tour_preview?(review, view, folds, action) ->
        preview_unavailable_notice(state, review, action)

      true ->
        state
    end
  end

  @doc "Routes a captured decision key to a pending sequence, or applies it to the exact displayed Review offer."
  @spec decide_presented(State.t(), Window.id(), pos_integer(), pos_integer(), atom()) ::
          State.t()
  def decide_presented(state, window, generation, offer, command)
      when command in [
             :task_review_keep,
             :task_review_reject,
             :task_review_keep_all,
             :task_review_diff
           ] do
    case {focused_current(state), mounted(state.workspace)} do
      {{review, {_, ^window, _, _, _}},
       {_, _, _, %{generation: ^generation, offer: ^offer} = view, _}}
      when is_integer(offer) and offer > 0 ->
        {:ok, review_window} = Windows.fetch(state.workspace.windows, window)

        if Minga.Editing.mode(state) == :normal and
             match?(%{surface: :editor}, FocusOwner.derive(state)),
           do: decide_editor_key(state, review, view, review_window, command),
           else: state

      {{_review, {_, ^window, _, _, _}},
       {_, _, _, %{generation: current_gen, offer: current_offer}, _}}
      when is_integer(offer) and offer > 0 ->
        handle_stale_decision_key(state, current_gen, generation, current_offer, offer, command)

      _ ->
        state
    end
  end

  @spec handle_stale_decision_key(
          State.t(),
          pos_integer(),
          pos_integer(),
          pos_integer(),
          pos_integer(),
          atom()
        ) :: State.t()
  defp handle_stale_decision_key(state, current_gen, generation, current_offer, offer, command)
       when command in [:task_review_keep, :task_review_reject, :task_review_keep_all] do
    normal_editor? =
      Minga.Editing.mode(state) == :normal and
        match?(%{surface: :editor}, FocusOwner.derive(state))

    stale_refresh? = current_gen != generation or (native_gui?(state) and current_offer != offer)

    if normal_editor? and stale_refresh?, do: stale_review_feedback(state), else: state
  end

  defp handle_stale_decision_key(
         state,
         _current_gen,
         _generation,
         _current_offer,
         _offer,
         _command
       ),
       do: state

  @spec decide_editor_key(State.t(), TaskReview.t(), map(), Window.t(), atom()) :: State.t()
  defp decide_editor_key(state, review, view, review_window, command) do
    action = {:command, command}

    cond do
      sequence_pending?(state) ->
        # The frontend can capture a key before the frame acknowledging the preceding key arrives.
        Input.Router.route_key(state, decision_key(command), 0)

      action_available?(review, view, review_window.fold_map, action) ->
        activate_decision(state, command)

      missing_tour_preview?(review, view, review_window.fold_map, action) ->
        preview_unavailable_notice(state, review, action)

      true ->
        state
    end
  end

  @spec stale_feedback_eligible?(State.t(), TaskReview.t(), ConnectionTarget.t()) :: boolean()
  defp stale_feedback_eligible?(state, review, target) do
    action_current?(state, review, target, {:command, :task_review_keep}) and
      Minga.Editing.mode(state) in [:normal, :insert] and
      match?(%{surface: surface} when surface in [:editor, :agent], FocusOwner.derive(state))
  end

  @spec remember_prior_decisions(
          SessionState.t(),
          ReviewPresentation.t() | nil,
          ReviewPresentation.t()
        ) :: SessionState.t()
  defp remember_prior_decisions(
         workspace,
         %ReviewPresentation{generation: prior_gen} = prior_view,
         %ReviewPresentation{generation: gen}
       )
       when is_integer(prior_gen) and prior_gen != gen do
    coords = decision_field_coords(prior_view)

    if MapSet.size(coords) == 0 do
      workspace
    else
      existing =
        SessionState.get_feature_state(workspace, :builtin, :task_review_prior_decisions) || []

      updated =
        [{prior_gen, prior_view.offer, coords} | existing]
        |> Enum.take(@max_prior_decision_views)

      SessionState.put_feature_state(workspace, :builtin, :task_review_prior_decisions, updated)
    end
  end

  defp remember_prior_decisions(workspace, _prior_view, _view), do: workspace

  @spec decision_field_coords(ReviewPresentation.t()) ::
          MapSet.t({non_neg_integer(), non_neg_integer()})
  defp decision_field_coords(%ReviewPresentation{nodes: nodes}) do
    for %{line: line, fields: fields} <- nodes,
        {%{action: action}, idx} <- Enum.with_index(fields),
        decision_action?(action),
        into: MapSet.new() do
      {line, idx}
    end
  end

  @spec stale_decision_press?(
          SessionState.t(),
          pos_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) :: boolean()
  defp stale_decision_press?(workspace, generation, line, field, offer) do
    prior =
      SessionState.get_feature_state(workspace, :builtin, :task_review_prior_decisions) || []

    Enum.any?(prior, fn {gen, prior_offer, coords} ->
      gen == generation and prior_offer == offer and MapSet.member?(coords, {line, field})
    end)
  end

  @spec decision_action?(ReviewPresentation.action()) :: boolean()
  defp decision_action?({:command, command})
       when command in [:task_review_keep, :task_review_reject, :task_review_keep_all],
       do: true

  defp decision_action?(_action), do: false

  @spec missing_tour_preview?(
          TaskReview.t(),
          ReviewPresentation.t(),
          FoldMap.t(),
          ReviewPresentation.action()
        ) :: boolean()
  defp missing_tour_preview?(review, view, folds, {:command, command})
       when command in [:task_review_keep, :task_review_reject],
       do:
         tour_view?(review, view) and selected_visible?(view, folds, review.selected) and
           not TaskReview.has_preview?(review, review.selected)

  defp missing_tour_preview?(review, view, _folds, {:command, :task_review_keep_all}),
    do:
      tour_view?(review, view) and review.unavailable == [] and
        map_size(review.file_diff_errors) > 0

  defp missing_tour_preview?(_review, _view, _folds, _action), do: false

  @spec stale_review_feedback(State.t()) :: State.t()
  defp stale_review_feedback(state) do
    NoticeWorkflow.publish(
      state,
      "Review updated after a background change. Reload to inspect the latest diff.",
      [%Action{id: "task_review", label: "Reload", key: ""}]
    )
  end

  @spec preview_unavailable_notice(State.t(), TaskReview.t(), ReviewPresentation.action()) ::
          State.t()
  defp preview_unavailable_notice(state, _review, {:command, :task_review_keep_all}) do
    NoticeWorkflow.publish(
      state,
      "Keep all is unavailable while a change's diff preview cannot be shown."
    )
  end

  defp preview_unavailable_notice(
         state,
         %TaskReview{selected: key, file_diff_errors: errors},
         _action
       ) do
    reason =
      case Map.fetch(errors, key) do
        {:ok, text} -> text
        :error -> "Diff preview is not available for this change yet."
      end

    NoticeWorkflow.publish(state, "#{reason} Press ↩ to inspect the file.")
  end

  @spec sequence_pending?(State.t()) :: boolean()
  defp sequence_pending?(state) do
    Input.key_sequence_pending?(state) or Input.CUA.TUISpaceLeader.pending?(state) or
      state.shell_runtime.state.whichkey.node != nil
  end

  @spec decision_key(atom()) :: non_neg_integer()
  defp decision_key(:task_review_keep), do: ?y
  defp decision_key(:task_review_reject), do: ?n
  defp decision_key(:task_review_keep_all), do: ?Y
  defp decision_key(:task_review_diff), do: ?=

  @doc "Rejects a decision command not accompanied by an exact semantic offer."
  @spec unwitnessed_decision(State.t()) :: State.t()
  def unwitnessed_decision(state),
    do: NoticeWorkflow.publish(state, "Choose a decision on the presented Review")

  @spec activate_decision(State.t(), atom()) :: State.t()
  defp activate_decision(state, :task_review_keep), do: decide(state, :keep)
  defp activate_decision(state, :task_review_reject), do: decide(state, :reject)
  defp activate_decision(state, :task_review_keep_all), do: confirm_keep_all(state)
  defp activate_decision(state, :task_review_diff), do: toggle_diff(state)

  @spec action_offered?(ReviewPresentation.t(), ReviewPresentation.action(), non_neg_integer()) ::
          boolean()
  defp action_offered?(view, {:command, command}, offer)
       when command in [
              :task_review_keep,
              :task_review_reject,
              :task_review_keep_all,
              :task_review_jump,
              :task_review_diff
            ],
       do: view.offer == offer and is_integer(offer) and offer > 0

  defp action_offered?(_view, _action, _offer), do: true

  @spec action_available?(
          TaskReview.t(),
          ReviewPresentation.t(),
          FoldMap.t(),
          ReviewPresentation.action()
        ) :: boolean()
  defp action_available?(review, view, folds, {:command, command})
       when command in [:task_review_keep, :task_review_reject],
       do:
         selected_visible?(view, folds, review.selected) and
           (not tour_view?(review, view) or TaskReview.has_preview?(review, review.selected))

  defp action_available?(review, view, folds, {:command, :task_review_diff}),
    do: selected_visible?(view, folds, review.selected)

  defp action_available?(review, view, _folds, {:command, :task_review_keep_all}),
    do:
      review.pending != [] and review.unavailable == [] and
        (not tour_view?(review, view) or map_size(review.file_diff_errors) == 0)

  defp action_available?(
         %TaskReview{pending: [], unavailable: [], decisions: [_ | _]},
         _view,
         _folds,
         {:command, :task_review_jump}
       ),
       do: true

  defp action_available?(review, view, folds, {:command, :task_review_jump}),
    do:
      match?({_, _, {_, _}, _, _}, TaskReview.selected(review)) and
        selected_visible?(view, folds, review.selected)

  defp action_available?(_review, _view, _folds, _action), do: true

  @doc "Applies a painted source hit only to the exact mounted buffer revision that advertised it."
  @spec press(State.t(), TextTarget.t(), pos_integer()) :: {:handled, State.t()} | :passthrough
  def press(
        state,
        %TextTarget{
          painted_source?: true,
          buffer: buffer,
          window_id: window,
          source_version: version,
          line: line,
          byte: byte
        },
        click_count
      ) do
    case mounted(state.workspace) do
      {review, {^buffer, ^window, _, _, _} = pane, ^version, view, _} ->
        action = ReviewPresentation.action_at(view.targets, line, byte)
        press_painted_action(state, review, pane, view, line, action, click_count)

      _ ->
        :passthrough
    end
  end

  def press(_state, %TextTarget{}, _click_count), do: :passthrough

  @spec press_painted_action(
          State.t(),
          TaskReview.t(),
          pane(),
          ReviewPresentation.t(),
          non_neg_integer(),
          ReviewPresentation.action() | nil,
          pos_integer()
        ) :: {:handled, State.t()} | :passthrough
  defp press_painted_action(_state, _review, _pane, _view, _line, nil, _count),
    do: :passthrough

  defp press_painted_action(state, _review, _pane, _view, _line, {:command, command}, _count)
       when command in [:task_review_keep, :task_review_reject, :task_review_keep_all],
       do: {:handled, state}

  defp press_painted_action(
         state,
         review,
         {_, window, _, _, _} = pane,
         view,
         line,
         action,
         count
       ) do
    case Windows.fetch(state.workspace.windows, window) do
      {:ok, review_window} ->
        if action_available?(review, view, review_window.fold_map, action) and
             not FoldMap.folded?(review_window.fold_map, line),
           do: {:handled, press_action(state, review, pane, action, count)},
           else: {:handled, state}

      _ ->
        :passthrough
    end
  end

  @spec press_action(
          State.t(),
          TaskReview.t(),
          pane(),
          ReviewPresentation.action(),
          pos_integer()
        ) ::
          State.t()
  defp press_action(state, review, pane, action, click_count) do
    if Minga.Editing.mode(state) in [:normal, :insert],
      do:
        press_focused_action(FocusOwner.derive(state), state, review, pane, action, click_count),
      else: state
  end

  @spec press_focused_action(
          Minga.RenderModel.UI.FocusOwner.t(),
          State.t(),
          TaskReview.t(),
          pane(),
          ReviewPresentation.action(),
          pos_integer()
        ) :: State.t()
  defp press_focused_action(%{surface: :editor}, state, review, pane, action, click_count),
    do: press_editor_action(state, review, pane, action, click_count)

  defp press_focused_action(
         %{surface: :agent, window_id: window},
         state,
         _review,
         {_, _, _, target, _} = pane,
         {:command, :task_review_close},
         _click_count
       ) do
    # Tab already put focus in Talk. Close the matched pane without taking focus back.
    if Conversations.window_id(state.workspace.windows, window) == target.session_id,
      do: remove_pane(state, pane),
      else: state
  end

  defp press_focused_action(
         %{surface: :agent, window_id: window},
         state,
         review,
         {_, _, _, target, _} = pane,
         action,
         click_count
       ) do
    if Conversations.window_id(state.workspace.windows, window) == target.session_id do
      press_editor_action(state, review, pane, action, click_count)
    else
      state
    end
  end

  defp press_focused_action(_focus, state, _review, _pane, _action, _click_count), do: state

  @spec press_editor_action(
          State.t(),
          TaskReview.t(),
          pane(),
          ReviewPresentation.action(),
          pos_integer()
        ) :: State.t()
  defp press_editor_action(
         state,
         review,
         {buffer, window, _, target, _} = pane,
         action,
         click_count
       ) do
    if action_current?(state, review, target, action) do
      {press, mouse} =
        MouseState.press_buffer_control(
          state.workspace.mouse,
          window,
          buffer,
          action,
          click_count,
          System.monotonic_time(:millisecond)
        )

      state = %{state | workspace: SessionState.set_mouse(state.workspace, mouse)}

      with :first <- press,
           {:ok, focused} <- WindowFocus.focus_buffer_result(state, window, buffer) do
        focused = WhichKeyWorkflow.abandon_sequence(focused)

        workspace =
          focused.workspace
          |> SessionState.transition_mode(:normal)
          |> SessionState.drop_feature_state(:builtin, :task_review_prefix)

        activate_action(%{focused | workspace: workspace}, review, pane, action)
      else
        _ -> state
      end
    else
      state
    end
  end

  # Closing is local to the exact mounted pane; it does not act on its task.
  @spec action_current?(
          State.t(),
          TaskReview.t(),
          ConnectionTarget.t(),
          ReviewPresentation.action()
        ) ::
          boolean()
  defp action_current?(_state, _review, _target, {:command, :task_review_close}), do: true

  defp action_current?(state, review, target, _action) do
    target == connection_target(state) and
      review.task == UIState.task_id(state.workspace.agent_ui)
  end

  @spec activate_action(State.t(), TaskReview.t(), pane(), ReviewPresentation.action()) ::
          State.t()
  defp activate_action(state, review, _pane, {:select, key}) when key == review.selected,
    do: state

  defp activate_action(state, review, pane, {:select, key}),
    do: display(state, pane, TaskReview.select(review, key), false)

  defp activate_action(state, _review, {_, window, _, _, _}, {:disclose, group}) do
    {_, _, _, view, _} = mounted(state.workspace)

    case Map.fetch(view.groups, group) do
      {:ok, range} ->
        state
        |> MingaEditor.Commands.Folding.execute_at_line(window, range.start_line)
        |> sync_cursor()

      :error ->
        state
    end
  end

  defp activate_action(state, review, _pane, {:command, :task_review_quickfix}) do
    list = review_quickfix(state, quickfix_source(state, review), review)
    QuickfixDrawerWorkflow.show(state, list)
  end

  defp activate_action(state, review, {_, _, _, target, _}, {:command, :task_review_verification}) do
    open_verification_output(state, review, target)
  end

  defp activate_action(state, _review, _pane, {:command, command})
       when command in [:task_review_keep, :task_review_reject, :task_review_keep_all],
       do: activate_decision(state, command)

  defp activate_action(state, _review, _pane, {:command, command}),
    do: MingaEditor.Commands.execute(state, command)

  @spec focused_pane(State.t()) :: presentation() | nil
  defp focused_pane(state) do
    case presentation(state) do
      {_, {buffer, window, _, _, _}} = presentation ->
        case Windows.active_struct(state.workspace.windows) do
          %Window{id: ^window, content: {:buffer, ^buffer}} -> presentation
          _ -> nil
        end

      nil ->
        nil
    end
  end

  @spec focused_current(State.t()) :: presentation() | nil
  defp focused_current(state) do
    case focused_pane(state) do
      {review, {_, _, _, target, _}} = presentation ->
        if target == connection_target(state) and
             review.task == UIState.task_id(state.workspace.agent_ui),
           do: presentation

      nil ->
        nil
    end
  end

  @spec mounted_current(State.t()) :: presentation() | nil
  defp mounted_current(state) do
    case presentation(state) do
      {review, {_, _, _, target, _}} = presentation ->
        if target == connection_target(state) and
             review.task == UIState.task_id(state.workspace.agent_ui),
           do: presentation

      nil ->
        nil
    end
  end

  @doc "Synchronizes logical Review selection after Vim motion, search, or folding."
  @spec sync_cursor(State.t()) :: State.t()
  def sync_cursor(state) do
    state = reconcile_open(state)

    with {review, {buffer, id, _, _, _} = pane} <- focused_current(state),
         {_, ^pane, _, view, _} <- mounted(state.workspace),
         {:ok, window} <- Windows.fetch(state.workspace.windows, id) do
      {line, col} = review_cursor(review, view, buffer)
      node = ReviewPresentation.node_at(view, line)
      key = cursor_selection(review, view, window.fold_map, node)
      window = Window.unfold_containing(window, [line])

      workspace =
        SessionState.replace_window(state.workspace, id, Window.set_cursor(window, {line, col}))

      state = %{state | workspace: workspace}

      if key == review.selected do
        state
      else
        display(state, pane, TaskReview.select(review, key), false, node_anchor(node, col))
      end
    else
      _ -> state
    end
  end

  @spec review_cursor(TaskReview.t(), ReviewPresentation.t(), Buffer.t()) ::
          Buffer.Document.position()
  defp review_cursor(review, view, buffer) do
    {line, _col} = cursor = Buffer.cursor(buffer)

    if empty_review?(review) do
      # The caret is the selection in an empty Review; the committed action rows
      # constrain ordinary buffer motion, including arrows, without another cursor.
      rows = for %{kind: :empty_action, line: row} <- view.nodes, do: row
      position = {Enum.min_by(rows, &abs(&1 - line)), 0}
      if position != cursor, do: :ok = Buffer.move_to(buffer, position)
      position
    else
      cursor
    end
  end

  # Moving the text caret through stationary controls or summary text does not
  # pick a different review offer. Only a change (or its signed preview) does.
  # A file header, including the landing row of a newly closed fold, clears it.
  @spec cursor_selection(
          TaskReview.t(),
          ReviewPresentation.t(),
          FoldMap.t(),
          ReviewPresentation.document_node() | nil
        ) :: TaskReview.key() | nil
  defp cursor_selection(_review, _view, _folds, %{id: {:change, key}}), do: key
  defp cursor_selection(_review, _view, _folds, %{parent: {:change, key}}), do: key

  defp cursor_selection(review, view, folds, %{kind: :file, id: id}) do
    if Map.has_key?(view.groups, id) do
      nil
    else
      if selected_visible?(view, folds, review.selected), do: review.selected
    end
  end

  defp cursor_selection(review, view, folds, _node) do
    if selected_visible?(view, folds, review.selected), do: review.selected
  end

  @spec selected_visible?(ReviewPresentation.t(), FoldMap.t(), TaskReview.key() | nil) ::
          boolean()
  defp selected_visible?(view, folds, key) do
    case Map.fetch(view.changes, key) do
      {:ok, line} -> not FoldMap.folded?(folds, line)
      :error -> false
    end
  end

  @doc "Moves the cursor and selection by one visible selectable row."
  @spec step_row(State.t(), :next | :previous) :: State.t()
  def step_row(state, direction) when direction in [:next, :previous] do
    with {review, {buffer, window, _, _, _} = pane} <- focused_current(state),
         {_, ^pane, _, view, _} <- mounted(state.workspace),
         {:ok, review_window} <- Windows.fetch(state.workspace.windows, window) do
      step_visible_row(state, review, pane, review_window, buffer, view, direction)
    else
      _ -> state
    end
  end

  @spec step_visible_row(
          State.t(),
          TaskReview.t(),
          pane(),
          Window.t(),
          Buffer.t(),
          ReviewPresentation.t(),
          :next | :previous
        ) :: State.t()
  defp step_visible_row(state, review, pane, review_window, buffer, view, direction) do
    lines = selectable_lines(review, view, review_window.fold_map)
    {cur_line, _col} = Buffer.cursor(buffer)
    target_line = find_step_target(lines, cur_line, direction)

    position = {target_line, 0}

    if position != Buffer.cursor(buffer) do
      :ok = Buffer.move_to(buffer, position)
    end

    node = ReviewPresentation.node_at(view, target_line)
    key = cursor_selection(review, view, review_window.fold_map, node)
    review_window = Window.set_cursor(review_window, position)
    workspace = SessionState.replace_window(state.workspace, review_window.id, review_window)
    state = %{state | workspace: workspace}

    if key == review.selected do
      state
    else
      display(state, pane, TaskReview.select(review, key), false, node_anchor(node, 0))
    end
  end

  @spec find_step_target([non_neg_integer()], non_neg_integer(), :next | :previous) ::
          non_neg_integer()
  defp find_step_target([], cur_line, _direction), do: cur_line

  defp find_step_target(lines, cur_line, :next) do
    case Enum.find(lines, &(&1 > cur_line)) do
      nil -> List.first(Enum.reverse(lines))
      line -> line
    end
  end

  defp find_step_target(lines, cur_line, :previous) do
    lines
    |> Enum.reverse()
    |> Enum.find(&(&1 < cur_line))
    |> Kernel.||(List.first(lines))
  end

  @spec selectable_lines(TaskReview.t(), ReviewPresentation.t(), FoldMap.t()) ::
          [non_neg_integer()]
  defp selectable_lines(review, view, folds) do
    if empty_review?(review) do
      empty_action_lines(view)
    else
      tour? = tour_view?(review, view)

      rows =
        for %{kind: kind, line: line} <- view.nodes,
            kind == :change or (kind == :file and not tour?),
            line < @chrome_first,
            not FoldMap.folded?(folds, line),
            do: line

      if rows == [], do: empty_action_lines(view), else: rows
    end
  end

  @spec tour_view?(TaskReview.t(), ReviewPresentation.t()) :: boolean()
  defp tour_view?(%TaskReview{pending: [_ | _]}, view),
    do: not Enum.any?(Map.keys(view.groups), &match?({:file, :unreviewed, _}, &1))

  defp tour_view?(_review, _view), do: false

  @spec empty_action_lines(ReviewPresentation.t()) :: [non_neg_integer()]
  defp empty_action_lines(view) do
    for %{kind: :empty_action, line: line} <- view.nodes, line < @chrome_first, do: line
  end

  @doc "Expands every foldable section and file in the mounted Review."
  @spec expand_all(State.t()) :: State.t()
  def expand_all(state) do
    with {_review, {_, window, _, _, _} = pane} <- mounted_current(state),
         {_, ^pane, _, view, _} <- mounted(state.workspace),
         {:ok, review_window} <- Windows.fetch(state.workspace.windows, window) do
      unfolded =
        review_window
        |> Window.unfold_all()
        |> Window.set_extension_fold_ranges(Map.values(view.groups), [])

      %{state | workspace: SessionState.replace_window(state.workspace, window, unfolded)}
    else
      _ -> state
    end
  end

  @doc "Collapses settled Kept and Rejected sections in the mounted Review."
  @spec collapse_settled(State.t()) :: State.t()
  def collapse_settled(state) do
    with {_review, {buffer, window, _, _, _} = pane} <- mounted_current(state),
         {_, ^pane, _, view, _} <- mounted(state.workspace),
         {:ok, review_window} <- Windows.fetch(state.workspace.windows, window) do
      folded =
        Enum.reduce(view.groups, review_window, fn
          {{:section, section}, range}, acc when section in [:kept, :rejected] ->
            Window.fold_at(acc, range.start_line, [])

          _other, acc ->
            acc
        end)

      folded = clamp_folded_cursor(folded, buffer, view)
      %{state | workspace: SessionState.replace_window(state.workspace, window, folded)}
    else
      _ -> state
    end
  end

  @spec clamp_folded_cursor(Window.t(), Buffer.t(), ReviewPresentation.t()) :: Window.t()
  defp clamp_folded_cursor(window, buffer, view) do
    {cur_line, _col} = Buffer.cursor(buffer)

    if FoldMap.folded?(window.fold_map, cur_line) do
      safe_line = first_unfolded_line(view, window.fold_map)
      :ok = Buffer.move_to(buffer, {safe_line, 0})
      Window.set_cursor(window, {safe_line, 0})
    else
      window
    end
  end

  @spec first_unfolded_line(ReviewPresentation.t(), FoldMap.t()) :: non_neg_integer()
  defp first_unfolded_line(view, fold_map) do
    case Enum.find(
           view.nodes,
           &(&1.line < @chrome_first and not FoldMap.folded?(fold_map, &1.line))
         ) do
      %{line: line} -> line
      nil -> 0
    end
  end

  @spec navigate(State.t(), :next | :previous) :: State.t()
  def navigate(state, direction) do
    case focused_current(state) do
      {review, pane} ->
        next = TaskReview.navigate(review, direction)

        state
        |> display(pane, next)
        |> maybe_preload_stop_diffs(next, pane)

      nil ->
        state
    end
  end

  @doc "Advances the Guided Review Tour to the next pending file stop, wrapping around."
  @spec skip_file(State.t()) :: State.t()
  def skip_file(state) do
    case focused_current(state) do
      {review, pane} ->
        next = TaskReview.skip_file(review)

        if next == review do
          state
        else
          state
          |> display(pane, next)
          |> maybe_preload_stop_diffs(next, pane)
        end

      nil ->
        state
    end
  end

  @spec decide(State.t(), TaskReview.decision()) :: State.t()
  defp decide(state, decision) do
    with {review, {_, id, _, _, _} = pane} <- focused_current(state),
         {_, ^pane, _, view, _} <- mounted(state.workspace),
         {:ok, %Window{fold_map: folds}} <- Windows.fetch(state.workspace.windows, id),
         {{buffer, _}, _, _, target, _} <- TaskReview.selected(review) do
      cond do
        not selected_visible?(view, folds, review.selected) ->
          state

        tour_view?(review, view) and not TaskReview.has_preview?(review, review.selected) ->
          preview_unavailable_notice(state, review, {:command, :task_review_keep})

        true ->
          schedule_action(state, review, pane, {:decide, pane, decision, [{buffer, target}]})
      end
    else
      _ -> state
    end
  end

  @doc "Decides the exact review units listed in quickfix, not the other changes on their lines."
  @spec decide_quickfix(State.t(), TaskReview.decision()) :: State.t()
  def decide_quickfix(state, decision) do
    list = state.interaction.quickfix
    tab_id = tab(state)
    task = UIState.task_id(state.workspace.agent_ui)
    target = connection_target(state)

    with {:task_review, ^task, ^tab_id, ^target} <- list.source,
         %Window{} = parent <- anchor(state),
         [_ | _] = entries <- Quickfix.entries(list) do
      jobs = quickfix_decision_jobs(entries, decision)

      pane =
        case presentation(state) do
          {%TaskReview{task: ^task}, {_, _, _, ^target, _} = pane} -> pane
          _ -> nil
        end

      effect = capture(state, parent, current_or_new(state, task))
      schedule(state, %{effect | action: {:decide, pane, decision, jobs}})
    else
      [] -> NoticeWorkflow.publish(state, "The quickfix list is empty")
      _ -> NoticeWorkflow.publish(state, "The quickfix review belongs to a different task or tab")
    end
  end

  @spec quickfix_decision_jobs([Quickfix.entry()], TaskReview.decision()) :: [decision_job()]
  defp quickfix_decision_jobs(entries, :keep) do
    for {path, _, {:review_unit, buffer, unit, _target}} <- entries,
        do: {:at, buffer, path, unit}
  end

  defp quickfix_decision_jobs(entries, :reject) do
    entries
    |> Enum.chunk_by(fn {_, _, {:review_unit, buffer, _, _}} -> buffer end)
    |> Enum.map(fn [{path, _, {:review_unit, buffer, _, _}} | _] = rows ->
      targets = for {_, _, {:review_unit, _, _, target}} <- rows, do: target
      {:listed, buffer, path, BufferProcess.combine_review_targets(targets)}
    end)
  end

  @spec confirm_keep_all(State.t()) :: State.t()
  defp confirm_keep_all(state) do
    case {focused_current(state), mounted(state.workspace)} do
      {{%TaskReview{pending: [_ | _], unavailable: []} = review, pane}, {_, pane, _, view, _}} ->
        confirm_available_keep_all(state, review, pane, view)

      {{%TaskReview{unavailable: [_ | _]}, _}, _} ->
        NoticeWorkflow.publish(
          state,
          "Keep all is unavailable while some files lack review history"
        )

      _ ->
        state
    end
  end

  @spec confirm_available_keep_all(State.t(), TaskReview.t(), pane(), ReviewPresentation.t()) ::
          State.t()
  defp confirm_available_keep_all(state, review, pane, view) do
    cond do
      not native_gui?(state) ->
        open_keep_all_prompt(state)

      map_size(review.file_diff_errors) > 0 ->
        NoticeWorkflow.publish(
          state,
          "Keep all is unavailable while a change's diff preview cannot be shown."
        )

      true ->
        case uncached_preview_entries(review) do
          [] ->
            open_keep_all_prompt(state)

          missing ->
            schedule_action(state, review, pane, {:verify_keep_all, pane, view.offer, missing})
        end
    end
  end

  @spec uncached_preview_entries(TaskReview.t()) :: [TaskReview.entry()]
  defp uncached_preview_entries(%TaskReview{
         pending: pending,
         file_diffs: file_diffs,
         file_diff_errors: file_diff_errors
       }) do
    Enum.reject(pending, fn {key, _, _, _, _} ->
      Map.has_key?(file_diffs, key) or Map.has_key?(file_diff_errors, key)
    end)
  end

  @spec open_keep_all_prompt(State.t()) :: State.t()
  defp open_keep_all_prompt(state) do
    {{review, pane}, {_, _, _, view, _}} = {focused_current(state), mounted(state.workspace)}
    changes = Plural.count(length(review.pending), "change", "changes")
    files = Plural.count(length(review.all), "file", "files")

    PromptUI.open(state, KeepTaskReview,
      kind: :review_confirm,
      label: "Keep all #{changes} in #{files}? Kept changes stay marked until your next commit.",
      context: %{tab: tab(state), offer: view.offer, pane: pane}
    )
  end

  @spec keep_confirmed(State.t(), map()) :: State.t()
  def keep_confirmed(state, %{tab: tab_id, offer: offer, pane: pane}) do
    case {focused_current(state), mounted(state.workspace)} do
      {{review, ^pane}, {_, ^pane, _, %{offer: ^offer}, _}} when offer > 0 ->
        cond do
          tab_id != tab(state) ->
            NoticeWorkflow.publish(state, "The review changed. Confirm Keep all again.")

          native_gui?(state) and not TaskReview.all_previews_ready?(review) ->
            NoticeWorkflow.publish(
              state,
              "Keep all is unavailable while a change's diff preview cannot be shown."
            )

          true ->
            schedule_action(state, review, pane, {:decide, pane, :keep, review.all})
        end

      _ ->
        NoticeWorkflow.publish(state, "The review changed. Confirm Keep all again.")
    end
  end

  @doc "Confirms rejecting every remaining pending change in the mounted Review."
  @spec confirm_reject_all(State.t()) :: State.t()
  def confirm_reject_all(state) do
    with {%TaskReview{pending: [_ | _]} = review, pane} <- mounted_current(state),
         {_, ^pane, _, view, _} <- mounted(state.workspace) do
      changes = Plural.count(length(review.pending), "change", "changes")
      files = Plural.count(length(review.all), "file", "files")

      PromptUI.open(state, RejectTaskReview,
        kind: :review_confirm,
        label: "Reject remaining #{changes} in #{files}? Your edits stay.",
        context: %{tab: tab(state), offer: view.offer, pane: pane}
      )
    else
      _ -> state
    end
  end

  @doc "Applies confirmed Reject remaining across the exact presented Review offer."
  @spec reject_confirmed(State.t(), map()) :: State.t()
  def reject_confirmed(state, %{tab: tab_id, offer: offer, pane: pane}) do
    case {mounted_current(state), mounted(state.workspace)} do
      {{review, ^pane}, {_, ^pane, _, %{offer: ^offer}, _}} when offer > 0 ->
        if tab_id == tab(state),
          do: schedule_action(state, review, pane, {:decide, pane, :reject, review.all}),
          else:
            NoticeWorkflow.publish(state, "The review changed. Confirm Reject remaining again.")

      _ ->
        NoticeWorkflow.publish(state, "The review changed. Confirm Reject remaining again.")
    end
  end

  @spec toggle_diff(State.t()) :: State.t()
  def toggle_diff(state) do
    case mounted_current(state) do
      {%TaskReview{} = review, pane} ->
        if native_gui?(state) do
          toggled = TaskReview.set_diffs_hidden(review, not review.diffs_hidden?)

          state
          |> display(pane, toggled)
          |> maybe_preload_stop_diffs(toggled, pane)
        else
          toggle_terminal_diff(state, review, pane)
        end

      nil ->
        state
    end
  end

  @spec toggle_terminal_diff(State.t(), TaskReview.t(), pane()) :: State.t()
  defp toggle_terminal_diff(state, %TaskReview{inline_diff: {_, _}} = review, pane),
    do: display(state, pane, TaskReview.hide_diff(review))

  defp toggle_terminal_diff(state, review, pane) do
    case TaskReview.selected(review) do
      nil -> state
      entry -> schedule_action(state, review, pane, {:diff, pane, entry})
    end
  end

  @spec maybe_preload_stop_diffs(State.t(), TaskReview.t(), pane()) :: State.t()
  defp maybe_preload_stop_diffs(state, %TaskReview{} = review, pane) do
    if native_gui?(state), do: preload_stop_if_missing(state, review, pane), else: state
  end

  @spec preload_stop_if_missing(State.t(), TaskReview.t(), pane()) :: State.t()
  defp preload_stop_if_missing(state, review, pane) do
    case TaskReview.active_stop(review) do
      {_idx, _total, path, entries} ->
        missing =
          Enum.reject(entries, fn {key, _, _, _, _} ->
            Map.has_key?(review.file_diffs, key) or Map.has_key?(review.file_diff_errors, key)
          end)

        if missing == [],
          do: state,
          else: schedule_action(state, review, pane, {:file_diffs, pane, path, missing})

      nil ->
        state
    end
  end

  @doc "Dismisses the inline preview first, otherwise closes the focused review."
  @spec escape(State.t()) :: State.t()
  def escape(state) do
    case {focused_current(state), focused_pane(state)} do
      {{%TaskReview{inline_diff: {_, _}} = review, pane}, _} ->
        display(state, pane, TaskReview.hide_diff(review))

      {_, {_, pane}} ->
        remove_pane(state, pane)

      {_, nil} ->
        state
    end
  end

  @spec jump(State.t()) :: State.t()
  def jump(state) do
    case focused_current(state) do
      {%TaskReview{pending: [], unavailable: [], decisions: []} = review, pane} ->
        activate_empty_action(state, review, pane)

      {%TaskReview{pending: [], unavailable: [], decisions: [_ | _]}, {_, _, _, target, _}} ->
        reply_to_task(state, target)

      {review, {_, _, parent, target, origin}} ->
        case TaskReview.selected(review) do
          {{_, _}, _, _, _, _} = entry ->
            source = selected_source_id(state, parent)
            jump_to_source(state, source, target, origin, entry)

          nil ->
            NoticeWorkflow.publish(state, "The review location is unavailable")
        end

      nil ->
        NoticeWorkflow.publish(state, "The review location is unavailable")
    end
  end

  @spec activate_empty_action(State.t(), TaskReview.t(), pane()) :: State.t()
  defp activate_empty_action(state, review, {buffer, _, _, _, _} = pane) do
    with {^review, ^pane, _, view, _} <- mounted(state.workspace),
         {line, _} <- Buffer.cursor(buffer),
         %{kind: :empty_action, fields: fields} <- ReviewPresentation.node_at(view, line),
         {:command, _} = action <- Enum.find_value(fields, & &1.action) do
      activate_action(state, review, pane, action)
    else
      _ -> state
    end
  end

  @spec selected_source_id(State.t(), Window.id()) :: Window.id()
  defp selected_source_id(state, fallback) do
    case source_selection(state.workspace) do
      {id, _, _, _, _, _} -> id
      nil -> fallback
    end
  end

  @spec jump_to_source(State.t(), Window.id(), ConnectionTarget.t(), origin(), TaskReview.entry()) ::
          State.t()
  defp jump_to_source(state, parent, target, origin, {{buffer, _unit}, _, _, _, _} = entry) do
    if InFileReview.rejecting_buffer?(state, buffer),
      do: NoticeWorkflow.publish(state, "The review location is unavailable"),
      else: visit_review_source(state, parent, target, origin, entry)
  end

  @spec visit_review_source(
          State.t(),
          Window.id(),
          ConnectionTarget.t(),
          origin(),
          TaskReview.entry()
        ) ::
          State.t()
  defp visit_review_source(state, parent, _target, :manual, {{buffer, unit}, _, _, _, _}) do
    state |> QuickfixWorkflow.jump_unit(parent, buffer, unit) |> bind_source(buffer)
  end

  defp visit_review_source(
         state,
         parent,
         target,
         {:conversation, _, _},
         {{buffer, unit}, path, _, _, _}
       ) do
    case BufferRegistry.present_task_review_source(state, {target, parent}, buffer, path, unit) do
      {:ok, opened} ->
        bind_source(opened, buffer)

      {:error, :conversation_unavailable} ->
        NoticeWorkflow.publish(state, "That task's conversation is no longer available")

      {:error, :review_source_timeout} ->
        NoticeWorkflow.publish(state, "The review source did not respond. Try Enter again.")

      {:error, _reason} ->
        NoticeWorkflow.publish(state, "The review location is unavailable")
    end
  end

  @spec bind_source(State.t(), pid()) :: State.t()
  defp bind_source(state, buffer) do
    with %Window{id: id, content: {:buffer, ^buffer}} <-
           Windows.active_struct(state.workspace.windows),
         {review, pane, version, targets, _} <- mounted(state.workspace) do
      workspace =
        SessionState.put_feature_state(
          state.workspace,
          :builtin,
          :task_review,
          {review, pane, version, targets, {id, buffer}}
        )

      refresh_projection(%{state | workspace: workspace})
    else
      _ -> state
    end
  end

  @spec reply_to_task(State.t(), ConnectionTarget.t()) :: State.t()
  defp reply_to_task(state, %ConnectionTarget{session: session, session_id: id}) do
    case Conversations.fetch(state, id) do
      {:ok, %Conversation{session: ^session}} ->
        opened = state |> close() |> AgentCommands.open_session(id)

        if Conversations.focused_id(opened) == id,
          do: AgentCommands.scope_focus_input(opened),
          else: opened

      _unavailable ->
        NoticeWorkflow.publish(state, "That task's conversation is no longer available")
    end
  end

  @spec close(State.t()) :: State.t()
  def close(state) do
    case focused_pane(state) do
      {_, pane} -> remove_pane(state, pane)
      nil -> state
    end
  end

  @doc "Closes the review pane before its parent split is removed."
  @spec close_for_parent(State.t(), Window.id()) :: State.t()
  def close_for_parent(state, parent) do
    case presentation(state) do
      {_, {_, _, ^parent, _, _} = pane} -> remove_pane(state, pane)
      _ -> state
    end
  end

  @spec remove_pane(State.t(), pane()) :: State.t()
  defp remove_pane(state, {_, window, _, _, _} = pane) do
    case Windows.remove_window(state.workspace.windows, window) do
      {:ok, windows} ->
        close_pane(state, pane, windows)

      :error ->
        state
    end
  end

  @spec close_pane(State.t(), pane(), Windows.t()) :: State.t()
  defp close_pane(state, {buffer, review_window, parent, target, origin}, windows) do
    focused =
      if state.workspace.windows.active != review_window do
        %{state | workspace: SessionState.set_windows(state.workspace, windows)}
      else
        return = conversation_return(state, windows, target, origin) || parent
        WindowFocus.focus_surviving_window(state, windows, return)
      end

    _ =
      EffectScheduler.cancel_resource(
        focused.effect_scheduler,
        {:task_review_source, tab(focused)}
      )

    workspace =
      focused.workspace
      |> SessionState.drop_feature_state(:builtin, :task_review)
      |> SessionState.drop_feature_state(:builtin, :task_review_source)
      |> SessionState.drop_feature_state(:builtin, :task_review_prefix)
      |> SessionState.drop_feature_state(:builtin, :task_review_open)
      |> SessionState.drop_feature_state(:builtin, :task_review_prior_decisions)
      |> SessionState.put_feature_state(:builtin, :task_review_mount_epoch, make_ref())

    DynamicSupervisor.terminate_child(Minga.Buffer.Supervisor, buffer)
    Layout.invalidate(%{focused | workspace: workspace})
  end

  @spec conversation_return(State.t(), Windows.t(), ConnectionTarget.t(), origin()) ::
          Window.id() | nil
  defp conversation_return(
         state,
         windows,
         %ConnectionTarget{session_id: task},
         {:conversation, id, generation}
       ) do
    with {:ok, %Conversation{}} <- Conversations.fetch(state, task),
         {:ok, %Window{content: {:agent_chat, ^task}, accessibility_generation: ^generation}} <-
           Windows.fetch(windows, id) do
      id
    else
      _unavailable -> nil
    end
  end

  defp conversation_return(_state, _windows, _target, :manual), do: nil

  @spec capture(State.t(), Window.t(), TaskReview.t()) :: t()
  defp capture(state, %Window{id: anchor, content: content}, review) do
    timeline = review_timeline(state, review.task)
    root = SessionState.project_root(state.workspace)
    buffers = state.workspace.buffers.list

    buffers =
      case content do
        {:buffer, buffer} -> [buffer | buffers]
        {:agent_chat, _} -> buffers
      end

    %__MODULE__{
      tab: tab(state),
      editor: self(),
      target: connection_target(state),
      generation: timeline.generation,
      mount_epoch: mount_epoch(state),
      focus_origin: state.workspace.windows.active,
      anchor: anchor,
      anchor_content: content,
      review: describe_review(state, review, root),
      buffers: buffers,
      paths: Enum.map(EditTimeline.file_summaries(timeline), &Path.expand(&1.path, root || ".")),
      project_root: root,
      preload_file_diffs?: native_gui?(state),
      file_options:
        [
          allow_missing: true,
          history_attribution: :caller_managed,
          options_server: state.interaction.options_server,
          events_registry: state.extension_surfaces.events_registry
        ] ++ MingaEditor.State.Session.swap_opts(state.session)
    }
  end

  @spec review_timeline(State.t(), String.t()) :: EditTimeline.t()
  defp review_timeline(state, task) do
    case Conversations.fetch(state, task) do
      {:ok, %Conversation{ui: %{edit_timeline: timeline}}} ->
        timeline

      :error ->
        ui = state.workspace.agent_ui
        if UIState.task_id(ui) == task, do: ui.edit_timeline, else: EditTimeline.new()
    end
  end

  @spec schedule_action(State.t(), TaskReview.t(), pane(), action()) :: State.t()
  defp schedule_action(state, review, {_, _, parent, target, _}, action) do
    case mounted_anchor(state.workspace.windows, parent, target) do
      %Window{} = window ->
        schedule(state, %{capture(state, window, review) | action: action})

      nil ->
        failure(state, :review_anchor_unavailable)
    end
  end

  @spec schedule(State.t(), t()) :: State.t()
  defp schedule(%State{effect_scheduler: nil} = state, _effect),
    do: failure(state, :scheduler_unavailable)

  defp schedule(%State{effect_scheduler: scheduler} = state, effect) do
    case reserve_reject_writer(state, effect) do
      {:ok, state, effect} -> admit_effect(state, scheduler, effect)
      {:error, reason} -> failure(state, reason)
    end
  end

  @spec admit_effect(State.t(), EffectScheduler.server(), t()) :: State.t()
  defp admit_effect(state, scheduler, effect) do
    case EffectScheduler.schedule(scheduler, request(effect)) do
      {:ok, _, _} -> state
      {:error, reason} -> failure(close_reject_writer(state, effect, :reported), reason)
    end
  end

  @spec reserve_reject_writer(State.t(), t()) :: {:ok, State.t(), t()} | {:error, term()}
  defp reserve_reject_writer(state, %{action: {:decide, _, :reject, jobs}} = effect) do
    writes = Enum.flat_map(jobs, &admitted_write/1)

    case writes do
      [] -> {:ok, state, effect}
      _ -> start_reject_writer(state, effect, jobs, writes)
    end
  end

  defp reserve_reject_writer(state, effect), do: {:ok, state, effect}

  @spec admitted_write(decision_job()) :: [ReviewWriteRelay.write()]
  defp admitted_write({buffer, target}), do: [{buffer, target, :reject_preserving_cursor}]

  defp admitted_write({:listed, buffer, _, {:ok, target}}), do: [{buffer, target, :reject_listed}]
  defp admitted_write({:listed, _, _, {:error, :stale_review}}), do: []

  @spec start_reject_writer(State.t(), t(), [decision_job()], [ReviewWriteRelay.write()]) ::
          {:ok, State.t(), t()} | {:error, term()}
  defp start_reject_writer(state, effect, jobs, writes) do
    if Enum.any?(writes, fn {buffer, _, _} ->
         InFileReview.document_write_pending?(state, buffer)
       end) do
      {:error, :review_write_pending}
    else
      supervisor = EffectScheduler.task_supervisor(state.effect_scheduler)

      with {:ok, relay} <- ReviewWriteRelay.start(supervisor, effect.editor, writes) do
        files = admitted_file_paths(effect, jobs, writes)
        {:ok, State.reserve_review_writer(state, relay, files), %{effect | writer: relay}}
      end
    end
  end

  @spec admitted_file_paths(t(), [decision_job()], [ReviewWriteRelay.write()]) :: %{
          pid() => Path.t()
        }
  defp admitted_file_paths(effect, jobs, writes) do
    paths =
      Enum.reduce(jobs, review_paths(effect), fn
        {:listed, buffer, path, _}, paths -> Map.put(paths, buffer, path)
        _selected, paths -> paths
      end)

    for {buffer, _, _} <- writes, into: %{}, do: {buffer, Map.fetch!(paths, buffer)}
  end

  @spec close_reject_writer(State.t(), t(), :reported | :unconfirmed) :: State.t()
  defp close_reject_writer(state, %{writer: nil}, _status), do: state

  defp close_reject_writer(state, %{writer: relay}, status) do
    if Map.has_key?(state.interaction.review_writers, relay) do
      case ReviewWriteRelay.close(relay) do
        {:released, receipts} when status == :unconfirmed ->
          writer_settled(state, relay, receipts)

        {:released, _receipts} ->
          InFileReview.settle_writer(state, relay)

        {:draining, active, receipts} ->
          files = Map.fetch!(state.interaction.review_writers, relay)
          state = log_writer_receipts(state, files, receipts)
          InFileReview.restrict_writer(state, relay, %{active => Map.fetch!(files, active)})
      end
    else
      state
    end
  end

  @doc "Records late exact Reject outcomes after the scheduler retired their effect."
  @spec writer_settled(State.t(), pid(), [ReviewWriteRelay.receipt()]) :: State.t()
  def writer_settled(state, relay, receipts) do
    case Map.fetch(state.interaction.review_writers, relay) do
      {:ok, files} ->
        state |> log_writer_receipts(files, receipts) |> InFileReview.settle_writer(relay)

      :error ->
        state
    end
  end

  @spec log_writer_receipts(State.t(), %{pid() => Path.t()}, [ReviewWriteRelay.receipt()]) ::
          State.t()
  defp log_writer_receipts(state, files, receipts) do
    Enum.reduce(receipts, state, fn {buffer, result}, current ->
      late_reject_message(current, Map.fetch!(files, buffer), result)
    end)
  end

  @spec late_reject_message(State.t(), Path.t(), term()) :: State.t()
  defp late_reject_message(state, path, result) do
    state =
      case result do
        {:ok, [_ | _]} ->
          MessageLog.append_to_store(state, "Rejected Minga changes in #{path}.", :info)

        {:listed, [_ | _], _} ->
          MessageLog.append_to_store(state, "Rejected Minga changes in #{path}.", :info)

        _ ->
          state
      end

    Enum.reduce(decision_refusals(result), state, fn refusal, current ->
      MessageLog.append_to_store(
        current,
        "Reject: #{path}. #{decision_failure_reason(refusal)}",
        :warning
      )
    end)
  end

  @spec schedule_open(State.t(), t()) :: State.t()
  defp schedule_open(%State{effect_scheduler: nil} = state, effect), do: schedule(state, effect)

  defp schedule_open(state, effect) do
    case pending_open(state) do
      {:running, %{action: action} = previous} when action == effect.action ->
        if current?(state, previous), do: state, else: start_open(state, effect)

      _ ->
        start_open(state, effect)
    end
  end

  @spec start_open(State.t(), t()) :: State.t()
  defp start_open(state, effect) do
    state = clear_open(state)

    case EffectScheduler.schedule(state.effect_scheduler, request(effect)) do
      {:ok, _, _} ->
        state

      {:error, :queue_full} ->
        witness =
          {make_ref(), FocusOwner.derive(state), Minga.Editing.mode(state),
           focused_content(state)}

        put_open(state, {:waiting, %{effect | deferred_open: witness}})

      {:error, reason} ->
        failure(state, reason)
    end
  end

  @spec admit_deferred_open(State.t(), t()) :: State.t()
  defp admit_deferred_open(state, effect) do
    {:ok, anchor} = Windows.fetch(state.workspace.windows, effect.anchor)

    next = %{
      capture(state, anchor, current_or_new(state, effect.review.task))
      | action: effect.action,
        origin: effect.origin,
        deferred_open: effect.deferred_open
    }

    case EffectScheduler.schedule(state.effect_scheduler, request(next)) do
      {:ok, _, _} ->
        put_open(state, {:running, next})

      {:error, :queue_full} ->
        state

      {:error, reason} ->
        failure(clear_open(state), reason)
    end
  end

  @spec pending_open(State.t()) :: {:waiting | :running, t()} | nil
  defp pending_open(state),
    do: SessionState.get_feature_state(state.workspace, :builtin, :task_review_open)

  @spec waiting_open?(State.t()) :: boolean()
  defp waiting_open?(state) do
    case pending_open(state) do
      {:waiting, effect} -> current?(state, effect)
      _ -> false
    end
  end

  @spec put_open(State.t(), {:waiting | :running, t()}) :: State.t()
  defp put_open(state, pending) do
    workspace =
      SessionState.put_feature_state(state.workspace, :builtin, :task_review_open, pending)

    %{state | workspace: workspace}
  end

  @doc "Discards explicit reopen intent before leaving the originating tab."
  @spec clear_open(State.t()) :: State.t()
  def clear_open(state) do
    workspace = SessionState.drop_feature_state(state.workspace, :builtin, :task_review_open)
    %{state | workspace: workspace}
  end

  @spec clear_open(State.t(), t()) :: State.t()
  defp clear_open(state, %{deferred_open: {token, _, _, _}, tab: tab_id}) do
    if tab(state) == tab_id and
         match?({_, %{deferred_open: {^token, _, _, _}}}, pending_open(state)),
       do: clear_open(state),
       else: state
  end

  defp clear_open(state, _effect), do: state

  @spec reconcile_open(State.t()) :: State.t()
  defp reconcile_open(state) do
    case pending_open(state) do
      {_, effect} -> if current?(state, effect), do: state, else: clear_open(state)
      nil -> state
    end
  end

  @spec request(t()) :: Request.t()
  defp request(%{action: {:source_projection, _, _}} = effect),
    do:
      Request.new(effect, {:task_review_source, effect.tab}, Policy.latest_wins(),
        timeout_ms: 30_000,
        activity: :task_review_source
      )

  defp request(effect),
    do:
      Request.new(effect, {:task_review, effect.tab}, Policy.fifo(0),
        timeout_ms: 30_000,
        activity: :task_review
      )

  @impl true
  @spec run(t()) :: {:ok, result()} | {:error, term()}
  def run(%__MODULE__{action: :open} = effect) do
    review = inventory(effect)

    review =
      if effect.review.pending == [],
        do: select_anchor_change(review, effect.anchor_content),
        else: review

    {:ok, {:opened, maybe_preload_review_diffs(review, effect.preload_file_diffs?)}}
  end

  def run(%__MODULE__{action: :open_with_quickfix} = effect),
    do: {:ok, {:opened, inventory(effect)}}

  def run(%__MODULE__{action: {:open_file, path}} = effect) do
    path = Path.expand(path, effect.project_root || ".")
    review = inventory(effect)

    case Enum.find(review.pending, fn {_, entry_path, _, _, _} -> entry_path == path end) do
      {_key, _, _, _, _} = entry ->
        open_pending_file(review, entry, effect.preload_file_diffs?)

      nil ->
        {:ok,
         {:open_settled_file, path,
          maybe_preload_review_diffs(review, effect.preload_file_diffs?)}}
    end
  end

  def run(%__MODULE__{action: {:refresh, _}} = effect),
    do:
      {:ok, {:opened, maybe_preload_review_diffs(inventory(effect), effect.preload_file_diffs?)}}

  def run(%__MODULE__{action: {:source_projection, selection, _}}) do
    {:ok, {:source_projection, TaskReview.SourceProjection.fetch(selection)}}
  end

  def run(%__MODULE__{action: {:diff, _, entry}}), do: preview_entry(entry)

  def run(%__MODULE__{action: {:file_diffs, _, path, entries}}) do
    {:ok, {:file_diffs, path, load_entry_previews(entries)}}
  end

  def run(%__MODULE__{action: {:verify_keep_all, _, offer, entries}}) do
    {:ok, {:verified_keep_all, offer, load_entry_previews(entries)}}
  end

  def run(%__MODULE__{action: {:decide, _, decision, jobs}} = effect) do
    paths = review_paths(effect)

    failures =
      for job <- jobs,
          {file, refusals} = decide_job(job, decision, paths, effect.writer),
          refusal <- refusals,
          do: {file, refusal}

    review = maybe_preload_review_diffs(inventory(effect), effect.preload_file_diffs?)
    {:ok, {:decided, review, failures}}
  end

  @spec open_pending_file(TaskReview.t(), TaskReview.entry(), boolean()) ::
          {:ok, result()} | {:error, term()}
  defp open_pending_file(review, {key, _, _, _, _}, true) do
    review =
      review
      |> TaskReview.select(key)
      |> TaskReview.set_diffs_hidden(false)
      |> maybe_preload_review_diffs(true)

    {:ok, {:opened, review}}
  end

  defp open_pending_file(review, {key, _, _, _, _} = entry, false) do
    with {:ok, {:diff, ^key, _, lines}} <- preview_entry(entry) do
      review = review |> TaskReview.select(key) |> TaskReview.show_diff(key, lines)
      {:ok, {:opened, review}}
    end
  end

  @max_eager_file_diffs 50

  @spec maybe_preload_review_diffs(TaskReview.t(), boolean()) :: TaskReview.t()
  defp maybe_preload_review_diffs(review, false), do: review
  defp maybe_preload_review_diffs(%TaskReview{pending: []} = review, true), do: review

  defp maybe_preload_review_diffs(%TaskReview{pending: pending} = review, true) do
    entries =
      if length(pending) <= @max_eager_file_diffs do
        pending
      else
        {_idx, _total, _path, stop_entries} = TaskReview.active_stop(review)
        stop_entries
      end

    {diffs, errors} = load_entry_previews(entries)

    review
    |> TaskReview.put_file_diffs(diffs)
    |> TaskReview.put_file_diff_errors(errors)
  end

  @spec load_entry_previews([TaskReview.entry()]) :: file_previews()
  defp load_entry_previews(entries) do
    Enum.reduce(entries, {%{}, %{}}, fn {key, _, _, target, _} = entry, {diffs, errors} ->
      case preview_entry(entry) do
        {:ok, {:diff, ^key, ^target, lines}} ->
          {Map.put(diffs, key, {target, lines}), errors}

        {:error, refusal} ->
          {diffs, Map.put(errors, key, {target, preview_failure_reason(refusal)})}
      end
    end)
  end

  @spec preview_failure_reason(term()) :: String.t()
  defp preview_failure_reason({:blocked, {:overlaps, :you}}),
    do: "Preview unavailable: your edit overlaps this change."

  defp preview_failure_reason({:blocked, {:overlaps, _key}}),
    do: "Preview unavailable: another Minga change overlaps this change."

  defp preview_failure_reason({:error, :review_in_progress}),
    do: "Preview unavailable: a review decision is in progress for this file."

  defp preview_failure_reason({:error, :stale_review}),
    do: "Preview unavailable: the file or its review changed."

  defp preview_failure_reason(_reason),
    do: "Preview unavailable for this change."

  @spec review_paths(t()) :: %{pid() => Path.t()}
  defp review_paths(effect),
    do: Map.new(effect.review.pending, fn {{buffer, _}, path, _, _, _} -> {buffer, path} end)

  @spec select_anchor_change(TaskReview.t(), anchor_content()) :: TaskReview.t()
  defp select_anchor_change(review, {:buffer, buffer}) do
    case Enum.find(review.pending, fn {{candidate, _}, _, _, _, _} -> candidate == buffer end) do
      {key, _, _, _, _} -> TaskReview.select(review, key)
      nil -> review
    end
  end

  defp select_anchor_change(review, {:agent_chat, _}), do: review

  @spec preview_entry(TaskReview.entry()) :: {:ok, result()} | {:error, term()}
  defp preview_entry({{buffer, _} = key, path, _, target, _}) do
    case Buffer.preview_review(buffer, target) do
      {:ok, before, after_text} ->
        {:ok, {:diff, key, target, diff_lines(DiffReview.new(path, before, after_text))}}

      refusal ->
        {:error, refusal}
    end
  end

  @spec decide_job(
          decision_job(),
          TaskReview.decision(),
          %{optional(Buffer.t()) => Path.t()},
          pid() | nil
        ) ::
          {failed_file(), [term()]}
  defp decide_job({:at, buffer, path, unit}, decision, _paths, writer) do
    result =
      case Buffer.prepare_review(buffer, {:review_unit, unit}) do
        {:ok, target, _, _} -> decide_buffer(buffer, target, decision, writer)
        _ -> {:error, :stale_review}
      end

    {path, decision_refusals(result)}
  catch
    :exit, reason -> {path, [{:buffer_unavailable, reason}]}
  end

  defp decide_job({:listed, buffer, path, target}, :reject, _paths, writer) do
    result =
      with {:ok, target} <- target,
           do: decide_buffer(buffer, target, :reject_listed, writer)

    {path, decision_refusals(result)}
  end

  defp decide_job({buffer, target}, decision, paths, writer),
    do:
      {Map.get(paths, buffer, buffer),
       decision_refusals(decide_buffer(buffer, target, decision, writer))}

  @spec decision_refusals(term()) :: [term()]
  defp decision_refusals(:ok), do: []
  defp decision_refusals({:ok, _rejected}), do: []
  defp decision_refusals({:listed, _rejected, refusals}), do: refusals
  defp decision_refusals(refusal), do: [refusal]

  @spec decide_buffer(
          Buffer.t(),
          BufferProcess.review_target(),
          TaskReview.decision() | :reject_listed,
          pid() | nil
        ) :: term()
  defp decide_buffer(buffer, target, decision, writer) do
    case decision do
      :keep -> Buffer.decide_review(buffer, target, :keep)
      :reject -> ReviewWriteRelay.reject(writer, {buffer, target, :reject_preserving_cursor})
      :reject_listed -> ReviewWriteRelay.reject(writer, {buffer, target, :reject_listed})
    end
  catch
    :exit, {:timeout, _details} -> :decision_unresolved
    :exit, reason -> {:buffer_unavailable, reason}
  end

  @spec diff_lines(DiffReview.t() | nil) :: [TaskReview.diff_line()]
  defp diff_lines(nil), do: [{:note, "No visible text differences."}]

  defp diff_lines(%DiffReview{hunks: hunks, after_lines: lines}) do
    Enum.flat_map(hunks, fn hunk ->
      old = Enum.map(hunk.old_lines, &{:removed, &1})
      new = Enum.map(Enum.slice(lines, hunk.start_line, hunk.count), &{:added, &1})

      header =
        "-#{hunk.old_start + 1},#{hunk.old_count} +#{hunk.start_line + 1},#{hunk.count} @@"

      [{:hunk, header} | old ++ new]
    end)
  end

  @spec inventory(t()) :: TaskReview.t()
  defp inventory(%__MODULE__{buffers: buffers, paths: paths, review: review} = effect) do
    {path_buffers, unavailable} =
      Enum.reduce(paths, {%{}, []}, fn path, {found, unavailable} ->
        started? = Buffer.pid_for_file(path) == :not_found

        case find_file_buffer(path, effect.file_options) do
          {:ok, buffer} ->
            {Map.put_new(found, buffer, {path, started?}), unavailable}

          {:error, _reason} ->
            {found, [path | unavailable]}
        end
      end)

    files = Enum.reduce(Map.keys(path_buffers) ++ buffers, MapSet.new(), &MapSet.put(&2, &1))

    observed =
      Enum.reduce(files, {[], unavailable, MapSet.new()}, fn buffer, acc ->
        case Map.get(path_buffers, buffer) do
          {path, started?} ->
            observe_path_file(acc, buffer, path, started?, review, effect)

          nil ->
            observe_file(acc, buffer, nil, review)
        end
      end)

    {offers, unavailable, pending_tasks} = listed_offers(effect, files, observed)

    review
    |> TaskReview.refresh(offers, unavailable)
    |> TaskReview.with_multiple_agents(MapSet.size(pending_tasks) >= 2)
  end

  @spec observe_path_file(inventory(), Buffer.t(), Path.t(), boolean(), TaskReview.t(), t()) ::
          inventory()
  defp observe_path_file(
         {offers, unavailable, pending_tasks},
         buffer,
         path,
         started?,
         review,
         effect
       ) do
    pending_tasks = record_buffer_pending_tasks(pending_tasks, buffer)

    case observe_buffer(buffer, path, review) do
      {:ok, offer} ->
        send(effect.editor, {:task_review_source_opened, effect.tab, buffer})
        {[offer | offers], unavailable, pending_tasks}

      {:unavailable, path} ->
        close_listed(buffer, started?)
        {offers, [path | unavailable], pending_tasks}

      :skip ->
        close_listed(buffer, started?)
        {offers, unavailable, pending_tasks}
    end
  end

  # Files the project's review index lists that neither the task's timeline nor an open buffer brought in, such as
  # files Minga changed before a restart that nobody has opened since. Opening one restores its marks from the
  # session store. A file with nothing of this task's in it is closed again, since the index covers every task.
  # The session's start runs the index when the session store is on (`MingaEditor.Session.Recovery`).
  @typep inventory :: {[TaskReview.file_offer()], [Path.t()], MapSet.t(String.t())}

  @spec listed_offers(t(), MapSet.t(Buffer.t()), inventory()) :: inventory()
  defp listed_offers(%__MODULE__{project_root: root, paths: paths} = effect, seen, observed)
       when is_binary(root) do
    seen_paths =
      seen
      |> MapSet.new(&safe_file_path/1)
      |> MapSet.union(MapSet.new(paths))

    Enum.reduce(ReviewIndex.project_files(root), observed, fn path, acc ->
      if MapSet.member?(seen_paths, path), do: acc, else: listed_offer(acc, path, effect)
    end)
  end

  defp listed_offers(_effect, _seen, observed), do: observed

  @spec listed_offer(inventory(), Path.t(), t()) :: inventory()
  defp listed_offer({offers, unavailable, pending_tasks} = observed, path, effect) do
    started? = Buffer.pid_for_file(path) == :not_found

    case find_file_buffer(path, effect.file_options) do
      {:ok, buffer} ->
        pending_tasks = record_buffer_pending_tasks(pending_tasks, buffer)

        case observe_buffer(buffer, nil, effect.review) do
          {:ok, {_, _, {[], nil, {0, 0, _}}}} ->
            close_listed(buffer, started?)
            {offers, unavailable, pending_tasks}

          {:ok, offer} ->
            send(effect.editor, {:task_review_source_opened, effect.tab, buffer})
            {[offer | offers], unavailable, pending_tasks}

          _unavailable ->
            close_listed(buffer, started?)
            {offers, unavailable, pending_tasks}
        end

      {:error, _reason} ->
        observed
    end
  end

  @spec close_listed(Buffer.t(), boolean()) :: :ok
  defp close_listed(buffer, true) do
    _result = DynamicSupervisor.terminate_child(Minga.Buffer.Supervisor, buffer)
    :ok
  end

  defp close_listed(_buffer, false), do: :ok

  @spec safe_file_path(Buffer.t()) :: String.t() | nil
  defp safe_file_path(buffer) do
    Buffer.file_path(buffer)
  catch
    :exit, _reason -> nil
  end

  @spec find_file_buffer(String.t(), keyword()) :: {:ok, pid()} | {:error, term()}
  defp find_file_buffer(path, opts) do
    case Buffer.pid_for_file(path) do
      {:ok, buffer} ->
        {:ok, buffer}

      :not_found ->
        MingaEditor.Commands.start_buffer(path, Keyword.fetch!(opts, :options_server), opts)
    end
  end

  @impl true
  @spec apply(State.t(), Outcome.t()) :: {State.t(), Outcome.t()}
  def apply(
        state,
        %Outcome{request: %Request{effect: %{action: {:source_projection, _, _}} = effect}} =
          outcome
      ),
      do: apply_source_projection(state, outcome, effect)

  def apply(state, %Outcome{request: %Request{effect: effect}} = outcome) do
    current? = current?(state, effect)
    state = close_terminal_writer(state, effect, outcome, current?)

    if Outcome.terminal?(outcome) and effect.tab == tab(state) and
         (waiting_open?(state) or refresh_needed?(state)) do
      send(self(), {:retry_task_review_refresh, effect.tab})
    end

    if current? do
      case outcome.value do
        {:completed, result} -> apply_completed(state, outcome, effect, result)
        {:failed, :timeout} -> timeout(clear_open(state, effect), outcome, effect)
        {:failed, reason} -> {failure(clear_open(state, effect), reason), outcome}
        _ -> {state, outcome}
      end
    else
      state =
        state
        |> clear_open(effect)
        |> reconcile_hidden_decision(effect, outcome.value)

      {state, Outcome.stale(outcome, :review_context_changed)}
    end
  end

  @spec close_terminal_writer(State.t(), t(), Outcome.t(), boolean()) :: State.t()
  defp close_terminal_writer(state, effect, %Outcome{value: {:completed, _}}, true),
    do: close_reject_writer(state, effect, :reported)

  defp close_terminal_writer(state, effect, outcome, _current?) do
    if Outcome.terminal?(outcome),
      do: close_reject_writer(state, effect, :unconfirmed),
      else: state
  end

  @spec reconcile_hidden_decision(State.t(), t(), Outcome.value()) :: State.t()
  defp reconcile_hidden_decision(state, effect, {:completed, {:decided, review, _}}) do
    source = {:task_review, review.task, effect.tab, effect.target}

    if state.interaction.quickfix.source == source do
      State.put_quickfix(state, review_quickfix(state, source, review))
    else
      state
    end
  end

  defp reconcile_hidden_decision(state, _effect, _done), do: state

  @spec review_quickfix(State.t(), Quickfix.source(), TaskReview.t()) :: Quickfix.t()
  defp review_quickfix(state, source, review) do
    rows = for location <- TaskReview.locations(review), do: {location, "Minga change"}
    Quickfix.replace(source, ":Minga review", rows, SessionState.project_root(state.workspace))
  end

  @spec timeout(State.t(), Outcome.t(), t()) :: {State.t(), Outcome.t()}
  defp timeout(state, outcome, %{action: {:decide, pane, _, _}} = effect) do
    state =
      NoticeWorkflow.publish(
        state,
        "Some review decisions are unresolved. Refreshing confirmed results."
      )

    followup(state, outcome, effect, {:refresh, pane})
  end

  defp timeout(state, outcome, _effect), do: {failure(state, :timeout), outcome}

  @spec apply_completed(State.t(), Outcome.t(), t(), result()) :: {State.t(), Outcome.t()}
  defp apply_completed(state, outcome, effect, result) do
    generation = review_timeline(state, effect.review.task).generation

    if elem(result, 0) not in [:diff, :file_diffs, :verified_keep_all] and
         generation != effect.generation do
      case {result, effect.action} do
        {{:decided, _, failures}, {:decide, pane, _, jobs}} ->
          followup(decision_feedback(state, failures, jobs), outcome, effect, {:refresh, pane})

        _ ->
          followup(state, outcome, effect, effect.action)
      end
    else
      {install_result(clear_open(state, effect), effect, result), outcome}
    end
  end

  @spec followup(State.t(), Outcome.t(), t(), action()) :: {State.t(), Outcome.t()}
  defp followup(state, outcome, effect, {:refresh, _} = action) do
    if waiting_open?(state),
      do: {mark_refresh(state, true), outcome},
      else: schedule_followup(state, outcome, effect, action)
  end

  defp followup(state, outcome, effect, action),
    do: schedule_followup(state, outcome, effect, action)

  @spec schedule_followup(State.t(), Outcome.t(), t(), action()) :: {State.t(), Outcome.t()}
  defp schedule_followup(state, outcome, effect, action) do
    {:ok, anchor} = Windows.fetch(state.workspace.windows, effect.anchor)

    next = %{
      capture(state, anchor, effect.review)
      | action: action,
        origin: effect.origin,
        deferred_open: effect.deferred_open
    }

    case EffectScheduler.finalize_and_schedule(state.effect_scheduler, outcome, request(next)) do
      {:ok, _, _} ->
        {state, outcome}

      {:error, reason} ->
        {failure(clear_open(state, effect), reason), Outcome.failed(outcome.request, reason)}
    end
  end

  @spec install_result(State.t(), t(), result()) :: State.t()
  defp install_result(state, %{action: {:refresh, pane}}, {:opened, review}),
    do: publish_inventory(state, review, pane)

  # `:Minga review` lists the unreviewed changes in the quickfix drawer instead of the review pane.
  defp install_result(state, %{action: :open_with_quickfix}, {:opened, review}) do
    list = review_quickfix(state, quickfix_source(state, review), review)
    QuickfixDrawerWorkflow.show(state, list)
  end

  defp install_result(state, effect, {:opened, review}) do
    review = describe_review(state, review, review.root)
    retain? = not match?({:open_file, _}, effect.action)
    state = mount(state, effect.anchor, review, effect.target, effect.origin, retain?)
    publish_quickfix(state, review)
  end

  defp install_result(state, _effect, {:open_settled_file, path, review}) do
    state =
      case presentation(state) do
        {_, pane} -> publish_inventory(state, review, pane)
        nil -> state
      end

    case BufferRegistry.open_or_activate_path(state, path) do
      {:ok, opened, _pid, _status} ->
        NoticeWorkflow.publish(
          opened,
          "No pending changes in #{Path.basename(path)}; opened the file."
        )

      {:error, _reason} ->
        NoticeWorkflow.publish(state, "No pending changes in #{Path.basename(path)}.")
    end
  end

  defp install_result(state, %{action: {:decide, pane, _, jobs}}, {:decided, review, failures}) do
    state |> publish_inventory(review, pane) |> decision_feedback(failures, jobs)
  end

  defp install_result(state, %{action: {:diff, pane, _}}, {:diff, key, target, lines}) do
    case presentation(state) do
      {review, ^pane} ->
        case TaskReview.selected(review) do
          {^key, _, _, ^target, _} ->
            display(state, pane, TaskReview.show_diff(review, key, lines), false)

          _ ->
            state
        end

      _ ->
        state
    end
  end

  defp install_result(
         state,
         %{action: {:file_diffs, pane, path, _}},
         {:file_diffs, path, {diffs, errors}}
       ) do
    case presentation(state) do
      {review, ^pane} ->
        updated =
          review
          |> TaskReview.put_file_diffs(diffs)
          |> TaskReview.put_file_diff_errors(errors)

        if updated == review, do: state, else: display(state, pane, updated, false)

      _ ->
        state
    end
  end

  defp install_result(
         state,
         %{action: {:verify_keep_all, pane, offer, _}} = effect,
         {:verified_keep_all, offer, {diffs, errors}}
       ) do
    case mounted(state.workspace) do
      {review, ^pane, _version, _view, _source} = current ->
        updated =
          review
          |> TaskReview.put_file_diffs(diffs)
          |> TaskReview.put_file_diff_errors(errors)

        timeline_current? =
          review_timeline(state, effect.review.task).generation == effect.generation

        finish_verified_keep_all(state, current, updated, offer, timeline_current?)

      _ ->
        state
    end
  end

  @spec finish_verified_keep_all(
          State.t(),
          {TaskReview.t(), pane(), non_neg_integer(), ReviewPresentation.t(), source() | nil},
          TaskReview.t(),
          pos_integer(),
          boolean()
        ) :: State.t()
  defp finish_verified_keep_all(
         state,
         {review, pane, _version, view, _source} = current,
         updated,
         offer,
         timeline_current?
       ) do
    focused? = match?({_, ^pane}, focused_current(state))
    offer_current? = timeline_current? and view.offer == offer and offer > 0
    exact_offer? = focused? and offer_current?

    cond do
      map_size(updated.file_diff_errors) > 0 ->
        publish_keep_all_preview_error(state, review, pane, updated, exact_offer?)

      not exact_offer? ->
        finish_stale_verified_keep_all(state, current, updated, focused? and not offer_current?)

      true ->
        open_verified_keep_all(state, current, updated)
    end
  end

  @spec publish_keep_all_preview_error(
          State.t(),
          TaskReview.t(),
          pane(),
          TaskReview.t(),
          boolean()
        ) ::
          State.t()
  defp publish_keep_all_preview_error(state, review, pane, updated, exact_offer?) do
    state = if updated == review, do: state, else: display(state, pane, updated, false)

    if exact_offer?,
      do:
        NoticeWorkflow.publish(
          state,
          "Keep all is unavailable while a change's diff preview cannot be shown."
        ),
      else: state
  end

  @spec finish_stale_verified_keep_all(
          State.t(),
          {TaskReview.t(), pane(), non_neg_integer(), ReviewPresentation.t(), source() | nil},
          TaskReview.t(),
          boolean()
        ) :: State.t()
  defp finish_stale_verified_keep_all(state, current, updated, notify_stale?) do
    state = store_cached_previews(state, current, updated)

    if notify_stale?,
      do: NoticeWorkflow.publish(state, "The review changed. Confirm Keep all again."),
      else: state
  end

  @spec open_verified_keep_all(
          State.t(),
          {TaskReview.t(), pane(), non_neg_integer(), ReviewPresentation.t(), source() | nil},
          TaskReview.t()
        ) :: State.t()
  defp open_verified_keep_all(state, current, updated) do
    state = store_cached_previews(state, current, updated)

    cond do
      not TaskReview.all_previews_ready?(updated) ->
        NoticeWorkflow.publish(state, "The review changed. Confirm Keep all again.")

      Minga.Editing.mode(state) == :normal and
          match?(%{surface: :editor}, FocusOwner.derive(state)) ->
        open_keep_all_prompt(state)

      true ->
        state
    end
  end

  @spec store_cached_previews(
          State.t(),
          {TaskReview.t(), pane(), non_neg_integer(), ReviewPresentation.t(), source() | nil},
          TaskReview.t()
        ) :: State.t()
  defp store_cached_previews(state, {review, _pane, _version, _view, _source}, updated)
       when updated == review,
       do: state

  defp store_cached_previews(state, {review, pane, version, view, source}, updated) do
    if TaskReview.has_preview?(review, review.selected) !=
         TaskReview.has_preview?(updated, updated.selected) do
      display(state, pane, updated, false)
    else
      workspace =
        SessionState.put_feature_state(
          state.workspace,
          :builtin,
          :task_review,
          {updated, pane, version, view, source}
        )

      %{state | workspace: workspace}
    end
  end

  @spec publish_inventory(State.t(), TaskReview.t(), pane() | nil) :: State.t()
  defp publish_inventory(state, review, pane) do
    review = describe_review(state, review, review.root)

    state =
      if pane_present?(state, pane) do
        {current, ^pane} = presentation(state)

        refreshed =
          review
          |> retain_current_selection(current)
          |> TaskReview.retain_preview(current)

        if refreshed == current do
          refresh_projection(state, true)
        else
          state
          |> display(pane, refreshed, false)
          |> maybe_preload_stop_diffs(refreshed, pane)
        end
      else
        state
      end

    publish_quickfix(state, review)
  end

  @spec retain_current_selection(TaskReview.t(), TaskReview.t()) :: TaskReview.t()
  defp retain_current_selection(review, %TaskReview{pending: []}), do: review
  defp retain_current_selection(review, current), do: TaskReview.select(review, current.selected)

  @spec decision_feedback(State.t(), [{failed_file(), term()}], [decision_job()]) :: State.t()
  defp decision_feedback(state, [], _jobs), do: state

  defp decision_feedback(state, failures, jobs) do
    files = Enum.group_by(failures, &elem(&1, 0), &decision_failure_reason(elem(&1, 1)))
    count = Plural.count(map_size(files), "file", "files")
    root = SessionState.project_root(state.workspace)

    details =
      files
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {file, actions} ->
        "#{decision_file_label(file, root)}: #{actions |> Enum.uniq() |> Enum.join(" ")}"
      end)

    case jobs do
      [{kind, _, _, _} | _] when kind in [:at, :listed] ->
        details
        |> Enum.reduce(state, &MessageLog.append_to_store(&2, &1, :warning))
        |> NoticeWorkflow.publish("Review not confirmed in #{count}.", [
          %Action{id: "view_messages", label: "View Messages", key: ""}
        ])

      _pane ->
        NoticeWorkflow.publish(
          state,
          "Review decisions not confirmed in #{count}. #{Enum.join(details, " ")}"
        )
    end
  end

  @spec decision_file_label(failed_file(), Path.t() | nil) :: String.t()
  defp decision_file_label(file, root) when is_binary(file) and is_binary(root),
    do: Path.relative_to(file, root)

  defp decision_file_label(file, _root) when is_binary(file), do: file
  defp decision_file_label(_buffer, _root), do: "Original buffer"

  @spec decision_failure_reason(term()) :: String.t()
  defp decision_failure_reason({:error, :unsaved_edits}),
    do: "The file has unsaved edits. Save the file and try Reject again."

  defp decision_failure_reason({:error, :review_move_in_progress}),
    do: "The file is being moved or reviewed. Try Reject again."

  defp decision_failure_reason({:error, :stale_review}),
    do: "The file or its review changed. Review the current changes and try again."

  defp decision_failure_reason({:blocked, {:overlaps, :you}}),
    do: "Your edit overlaps a selected change. Resolve the overlap before retrying."

  defp decision_failure_reason({:blocked, {:overlaps, _key}}),
    do: "Another Minga change overlaps a selected change. Review the blocker before retrying."

  defp decision_failure_reason(reason)
       when reason in [:decision_unresolved, {:error, :write_outcome_unconfirmed}],
       do: "Could not confirm the write. Check the file before retrying."

  defp decision_failure_reason(reason), do: inspect(reason)

  @impl true
  @spec render?(Outcome.t()) :: boolean()
  def render?(%Outcome{value: {tag, _}}) when tag in [:completed, :failed], do: true
  def render?(%Outcome{}), do: false

  @spec publish_quickfix(State.t(), TaskReview.t()) :: State.t()
  defp publish_quickfix(state, review) do
    source = quickfix_source(state, review)

    if state.interaction.quickfix.source == source do
      State.put_quickfix(state, review_quickfix(state, source, review))
    else
      state
    end
  end

  @spec quickfix_source(State.t(), TaskReview.t()) :: Quickfix.source()
  defp quickfix_source(state, review),
    do: {:task_review, review.task, tab(state), connection_target(state)}

  @spec observe_file(inventory(), Buffer.t(), Path.t() | nil, TaskReview.t()) :: inventory()
  defp observe_file({offers, unavailable, pending_tasks}, buffer, path, review) do
    pending_tasks = record_buffer_pending_tasks(pending_tasks, buffer)

    case observe_buffer(buffer, path, review) do
      {:ok, offer} -> {[offer | offers], unavailable, pending_tasks}
      {:unavailable, path} -> {offers, [path | unavailable], pending_tasks}
      :skip -> {offers, unavailable, pending_tasks}
    end
  end

  @spec record_buffer_pending_tasks(MapSet.t(String.t()), Buffer.t()) :: MapSet.t(String.t())
  defp record_buffer_pending_tasks(pending_tasks, buffer) do
    buffer
    |> Buffer.pending_task_ids()
    |> Enum.reduce(pending_tasks, &MapSet.put(&2, &1))
  catch
    :exit, _reason -> pending_tasks
  end

  @spec observe_buffer(Buffer.t(), Path.t() | nil, TaskReview.t()) ::
          {:ok, TaskReview.file_offer()}
          | {:unavailable, Path.t()}
          | :skip
  defp observe_buffer(buffer, path, review) do
    file = Buffer.file_path(buffer) || path

    if is_binary(file) do
      case Buffer.task_review_entries(buffer, review.task) do
        {[], nil, {0, 0, _}} when is_binary(path) ->
          {:unavailable, path}

        offer ->
          {:ok, {buffer, file, offer}}
      end
    else
      :skip
    end
  catch
    :exit, _reason -> if is_binary(path), do: {:unavailable, path}, else: :skip
  end

  @spec current_or_new(State.t(), String.t()) :: TaskReview.t()
  defp current_or_new(state, task) do
    case presentation(state) do
      {%TaskReview{task: ^task} = review, {_, _, _, target, _}}
      when target == state.workspace.agent_ui.connection.target ->
        review

      _ ->
        TaskReview.new(task, "Minga task")
    end
  end

  @spec describe_review(State.t(), TaskReview.t(), Path.t() | nil) :: TaskReview.t()
  defp describe_review(state, review, root) do
    session = state.workspace.agent_ui.connection.target.session

    case Tasks.fetch(state.agent_connection.tasks, session, review.task) do
      {:ok, entry} ->
        describe_entry(state, review, root, entry)

      _ ->
        TaskReview.describe(review, review.title, root, review.status)
    end
  end

  @spec describe_entry(State.t(), TaskReview.t(), Path.t() | nil, Entry.t()) :: TaskReview.t()
  defp describe_entry(state, review, root, entry) do
    age = max(TaskWorkflow.task_time(state) - entry.changed_at, 0)

    review
    |> TaskReview.describe(Entry.title(entry), root, {Entry.state(entry), age})
    |> TaskReview.with_verification(derive_verification(entry))
  end

  @doc "Opens the active task review's verification output without changing accepted edits."
  @spec open_verification(State.t()) :: State.t()
  def open_verification(state) do
    case focused_current(state) do
      {review, {_, _, _, target, _}} -> open_verification_output(state, review, target)
      nil -> state
    end
  end

  @spec open_verification_output(State.t(), TaskReview.t(), ConnectionTarget.t()) ::
          State.t()
  defp open_verification_output(
         state,
         %TaskReview{verification: verification} = review,
         %ConnectionTarget{session: session}
       ) do
    case verification do
      %{job_id: job_id, job_epoch: job_epoch, output_ref: %OutputReference{} = ref}
      when is_binary(job_id) and is_integer(job_epoch) and job_epoch > 0 ->
        if node(session) == node() and Process.alive?(session) do
          AgentRetainedOutputSource.open_job(state, session, review.task, job_id, job_epoch, ref)
        else
          open_verification_fallback(state, session, review.task, verification)
        end

      _ ->
        open_verification_fallback(state, session, review.task, verification)
    end
  end

  @spec open_verification_fallback(
          State.t(),
          pid(),
          String.t(),
          TaskReview.verification() | nil
        ) :: State.t()
  defp open_verification_fallback(state, _session, task_id, %{preview: preview} = verification)
       when is_binary(preview) and preview != "" do
    buffer_name = verification_preview_buffer_name(task_id, verification)

    case Enum.find(state.workspace.buffers.list, fn buf ->
           Process.alive?(buf) and safe_buffer_name(buf) == buffer_name
         end) do
      buf when is_pid(buf) ->
        BufferRegistry.add_buffer(state, buf, stay_in_conversation: true)

      nil ->
        case Buffer.start_link(
               content: preview,
               read_only: true,
               buffer_name: buffer_name,
               events_registry: state.extension_surfaces.events_registry
             ) do
          {:ok, buf} ->
            BufferRegistry.add_buffer(state, buf, stay_in_conversation: true)

          {:error, _reason} ->
            NoticeWorkflow.publish(state, "Could not open verification output preview.")
        end
    end
  end

  defp open_verification_fallback(state, session, task_id, _verification) do
    case Tasks.fetch(state.agent_connection.tasks, session, task_id) do
      {:ok, _entry} ->
        TasksDrawerWorkflow.open_task_output(state, session, task_id)

      :error ->
        NoticeWorkflow.publish(state, "No verification output is available for this task.")
    end
  end

  @spec verification_preview_buffer_name(String.t(), TaskReview.verification()) :: String.t()
  defp verification_preview_buffer_name(task_id, %{job_id: job_id, job_epoch: epoch})
       when is_binary(job_id) and is_integer(epoch),
       do: "*job-output:#{task_id}:#{job_id}:#{epoch}*"

  defp verification_preview_buffer_name(task_id, %{job_id: job_id}) when is_binary(job_id),
    do: "*job-output:#{task_id}:#{job_id}*"

  defp verification_preview_buffer_name(task_id, _verification),
    do: "*verification-output:#{task_id}*"

  @spec safe_buffer_name(Buffer.t()) :: String.t() | nil
  defp safe_buffer_name(buffer) do
    Buffer.buffer_name(buffer)
  catch
    :exit, _reason -> nil
  end

  @spec derive_verification(Entry.t()) :: TaskReview.verification() | nil
  defp derive_verification(%Entry{} = entry) do
    unresolved = entry.jobs |> JobLedger.unresolved_failed_records() |> Map.values()

    cond do
      unresolved != [] ->
        ids = MapSet.new(unresolved, & &1.id)

        case latest_matching_job(entry.jobs, &MapSet.member?(ids, &1.id)) do
          %JobRecord{} = record -> verification_from_record(record, :failed)
          nil -> nil
        end

      entry.check_failed? ->
        %{
          status: :failed,
          label: "Verification failed",
          summary: "shell check failed",
          job_id: nil,
          job_epoch: nil,
          output_ref: nil,
          preview: nil,
          exit_code: nil
        }

      running = latest_matching_job(entry.jobs, &JobRecord.running?/1) ->
        verification_from_record(running, :running)

      latest = latest_matching_job(entry.jobs, &terminal_verdict_job?/1) ->
        case latest.status do
          {:terminal, :completed, 0} -> verification_from_record(latest, :passed)
          {:terminal, :cancelled, _} -> verification_from_record(latest, :unknown)
          {:interrupted, _} -> verification_from_record(latest, :unknown)
        end

      true ->
        nil
    end
  end

  @spec terminal_verdict_job?(JobRecord.t()) :: boolean()
  defp terminal_verdict_job?(%JobRecord{status: {:terminal, :completed, 0}}), do: true
  defp terminal_verdict_job?(%JobRecord{status: {:terminal, :cancelled, _}}), do: true
  defp terminal_verdict_job?(%JobRecord{status: {:interrupted, _}}), do: true
  defp terminal_verdict_job?(%JobRecord{}), do: false

  @spec latest_matching_job([JobRecord.t()], (JobRecord.t() -> boolean())) :: JobRecord.t() | nil
  defp latest_matching_job(jobs, predicate) do
    jobs |> Enum.reverse() |> Enum.find(predicate)
  end

  @spec verification_from_record(JobRecord.t(), TaskReview.verification_status()) ::
          TaskReview.verification()
  defp verification_from_record(%JobRecord{} = record, status) do
    {label, exit_code} = verification_label(record.status, status)

    %{
      status: status,
      label: label,
      summary: record.name || record.command,
      job_id: record.id,
      job_epoch: record.epoch,
      output_ref: record.output_ref,
      preview: record.preview,
      exit_code: exit_code
    }
  end

  @spec verification_label(JobRecord.status(), TaskReview.verification_status()) ::
          {String.t(), integer() | nil}
  defp verification_label({:terminal, :failed, code}, _status) when is_integer(code),
    do: {"Verification failed · exit #{code}", code}

  defp verification_label({:terminal, :timeout, code}, _status),
    do: {"Verification timed out", code}

  defp verification_label({:terminal, :crashed, code}, _status),
    do: {"Verification crashed", code}

  defp verification_label({:terminal, :completed, 0}, :passed),
    do: {"Checks passed · exit 0", 0}

  defp verification_label(:running, :running), do: {"Checks running", nil}
  defp verification_label({:terminal, :cancelled, _}, :unknown), do: {"Verification stopped", nil}
  defp verification_label({:interrupted, _}, :unknown), do: {"Verification interrupted", nil}
  defp verification_label(_status, :failed), do: {"Verification failed", nil}
  defp verification_label(_status, _kind), do: {"Verification status unknown", nil}

  @spec connection_target(State.t()) :: ConnectionTarget.t() | nil
  defp connection_target(%State{workspace: %{agent_ui: %{connection: %{target: target}}}}),
    do: target

  defp connection_target(%State{}), do: nil

  @spec current?(State.t(), t()) :: boolean()
  defp current?(state, effect) do
    tab(state) == effect.tab and connection_target(state) == effect.target and
      UIState.task_id(state.workspace.agent_ui) == effect.review.task and
      action_current?(state, effect) and deferred_open_current?(state, effect)
  end

  @spec deferred_open_current?(State.t(), t()) :: boolean()
  defp deferred_open_current?(_state, %{deferred_open: nil}), do: true

  defp deferred_open_current?(state, %{deferred_open: {token, owner, mode, content}}) do
    match?({_, %{deferred_open: {^token, _, _, _}}}, pending_open(state)) and
      FocusOwner.derive(state) == owner and Minga.Editing.mode(state) == mode and
      focused_content(state) == content
  end

  @spec focused_content(State.t()) :: Window.Content.t() | nil
  defp focused_content(state) do
    case SessionState.active_window_struct(state.workspace) do
      %Window{content: content} -> content
      nil -> nil
    end
  end

  @spec action_current?(State.t(), t()) :: boolean()
  defp action_current?(state, %{action: action} = effect)
       when action in [:open, :open_with_quickfix] or elem(action, 0) == :open_file do
    windows = state.workspace.windows

    windows.active == effect.focus_origin and
      mount_epoch(state) == effect.mount_epoch and
      open_origin_current?(state, effect) and
      match?(
        {:ok, %Window{content: content}} when content == effect.anchor_content,
        Windows.fetch(windows, effect.anchor)
      )
  end

  defp action_current?(state, %{action: action} = effect)
       when elem(action, 0) in [:decide, :refresh] do
    anchor = mounted_anchor(state.workspace.windows, effect.anchor, effect.target)

    same_anchor_kind?(anchor, effect.anchor_content) and
      (pane_present?(state, elem(action, 1)) or
         state.interaction.quickfix.source ==
           {:task_review, effect.review.task, effect.tab, effect.target})
  end

  defp action_current?(state, %{action: {:diff, pane, _}}), do: pane_present?(state, pane)

  defp action_current?(state, %{action: {:file_diffs, pane, _, _}}),
    do: pane_present?(state, pane)

  defp action_current?(state, %{action: {:verify_keep_all, pane, _, _}}),
    do: pane_present?(state, pane)

  @spec open_origin_current?(State.t(), t()) :: boolean()
  defp open_origin_current?(_state, %{origin: :manual}), do: true

  defp open_origin_current?(state, %{target: target, origin: origin}),
    do: conversation_return(state, state.workspace.windows, target, origin) != nil

  @spec same_anchor_kind?(Window.t() | nil, anchor_content()) :: boolean()
  defp same_anchor_kind?(%Window{content: {:buffer, _}}, {:buffer, _}), do: true
  defp same_anchor_kind?(%Window{content: content}, content), do: true
  defp same_anchor_kind?(_anchor, _content), do: false

  @spec mount_epoch(State.t()) :: reference() | nil
  defp mount_epoch(state),
    do: SessionState.get_feature_state(state.workspace, :builtin, :task_review_mount_epoch)

  @spec pane_present?(State.t(), pane() | nil) :: boolean()
  defp pane_present?(_state, nil), do: false

  defp pane_present?(state, {buffer, window, _, _, _} = pane) do
    match?({_, ^pane}, presentation(state)) and
      match?(
        {:ok, %Window{content: {:buffer, ^buffer}}},
        Windows.fetch(state.workspace.windows, window)
      )
  end

  @spec anchor(State.t()) :: Window.t() | nil
  defp anchor(state) do
    case presentation(state) do
      {_, {_, _, parent, target, _}} ->
        mounted_anchor(state.workspace.windows, parent, target) || file_window(state)

      nil ->
        focused_anchor(state, Conversations.focused_id(state))
    end
  end

  @spec focused_anchor(State.t(), Conversation.id() | nil) :: Window.t() | nil
  defp focused_anchor(state, nil), do: file_window(state)

  defp focused_anchor(state, task) do
    windows = state.workspace.windows

    case Windows.find_conversation(windows, task) do
      {_, conversation} -> conversation_review_source(windows, conversation)
      nil -> nil
    end
  end

  @spec mounted_anchor(Windows.t(), Window.id(), ConnectionTarget.t()) :: Window.t() | nil
  defp mounted_anchor(windows, id, %ConnectionTarget{session_id: task}) do
    case Windows.fetch(windows, id) do
      {:ok, %Window{content: {:buffer, _}} = window} -> window
      {:ok, %Window{content: {:agent_chat, ^task}} = window} -> window
      _unavailable -> nil
    end
  end

  @spec file_window(State.t()) :: Window.t() | nil
  defp file_window(%{workspace: %{windows: windows}}) do
    case Windows.active_struct(windows) do
      %Window{content: {:buffer, _}, buffer_role: :ordinary} = window ->
        window

      _ ->
        Enum.find(
          Map.values(windows.map),
          &match?(%Window{content: {:buffer, _}, buffer_role: :ordinary}, &1)
        )
    end
  end

  @spec mount(State.t(), Window.id(), TaskReview.t(), ConnectionTarget.t(), origin(), boolean()) ::
          State.t()
  defp mount(state, anchor, review, target, origin, retain?) do
    with {current, {buffer, window, _, _, _} = mounted} <- presentation(state),
         {:ok, %Window{content: {:buffer, ^buffer}}} <-
           Windows.fetch(state.workspace.windows, window) do
      pane = {buffer, window, anchor, target, origin}
      next_review = if retain?, do: retain_selection(review, pane, current, mounted), else: review
      display(state, pane, next_review, :reopen)
    else
      _ -> mount_new(state, anchor, review, target, origin)
    end
  end

  @spec retain_selection(TaskReview.t(), pane(), TaskReview.t(), pane()) :: TaskReview.t()
  defp retain_selection(
         %TaskReview{task: task} = review,
         pane,
         %TaskReview{task: task} = current,
         pane
       ),
       do: retain_current_selection(review, current)

  defp retain_selection(review, _pane, _current, _mounted), do: review

  @spec mount_new(State.t(), Window.id(), TaskReview.t(), ConnectionTarget.t(), origin()) ::
          State.t()
  defp mount_new(state, anchor, review, target, origin) do
    {id, windows} = Windows.allocate_id(state.workspace.windows)
    viewport = state.frontend.terminal_viewport

    with {:ok, tree} <- review_split(state, windows.tree, anchor, id),
         {:ok, buffer} <- start_buffer(state) do
      windows =
        windows
        |> Windows.set_tree(tree)
        |> Windows.add_window(Window.new_task_review(id, buffer, viewport.rows, viewport.cols))

      state = %{state | workspace: SessionState.set_windows(state.workspace, windows)}

      state
      |> BufferRegistry.monitor_buffer(buffer)
      |> display({buffer, id, anchor, target, origin}, review)
      |> Layout.invalidate()
    else
      error -> failure(state, error)
    end
  end

  # Review opens before the file launcher, or before Talk if it has no source pane.
  @spec review_split(State.t(), WindowTree.t(), Window.id(), Window.id()) ::
          {:ok, WindowTree.t()} | :error
  defp review_split(state, tree, anchor, id),
    do:
      WindowTree.split(tree, anchor, :vertical, id, :before, {:capped_half, review_width(state)})

  # The macOS board fits the action labels and longer paths in a wider pane; the terminal board uses 52 cells.
  @spec review_width(State.t()) :: pos_integer()
  defp review_width(%State{frontend: %{capabilities: %{frontend_type: :native_gui}}}),
    do: @native_review_width

  defp review_width(_state), do: @terminal_review_width

  @spec empty_review?(TaskReview.t()) :: boolean()
  defp empty_review?(%TaskReview{pending: [], unavailable: [], decisions: []}), do: true
  defp empty_review?(%TaskReview{}), do: false

  @spec fit_review_split(State.t(), Window.id(), Window.id()) :: State.t()
  defp fit_review_split(state, parent, id) do
    case presentation(state) do
      {%TaskReview{}, {_, ^id, old_parent, _, _}} when old_parent != parent ->
        move_review_split(state, parent, id)

      _other ->
        state
    end
  end

  @spec move_review_split(State.t(), Window.id(), Window.id()) :: State.t()
  defp move_review_split(state, parent, id) do
    windows = state.workspace.windows

    with {:ok, siblings} <- WindowTree.close(windows.tree, id),
         {:ok, tree} <- review_split(state, siblings, parent, id) do
      workspace = SessionState.set_windows(state.workspace, Windows.set_tree(windows, tree))
      Layout.invalidate(%{state | workspace: workspace})
    else
      _ -> state
    end
  end

  @spec start_buffer(State.t()) :: {:ok, Buffer.t()} | {:error, term()}
  defp start_buffer(state) do
    with {:ok, buffer} <-
           DynamicSupervisor.start_child(
             Minga.Buffer.Supervisor,
             {Buffer,
              buffer_name: @buffer_name,
              buffer_type: :nofile,
              content: "",
              read_only: true,
              unlisted: true,
              options_server: state.interaction.options_server}
           ) do
      {:ok, :none} = Buffer.set_option(buffer, :line_numbers, :none)
      {:ok, false} = Buffer.set_option(buffer, :wrap, false)
      {:ok, buffer}
    end
  end

  @spec display(
          State.t(),
          pane(),
          TaskReview.t(),
          boolean() | :reopen,
          {ReviewPresentation.node_id(), non_neg_integer()} | nil
        ) :: State.t()
  defp display(state, {buffer, window, parent, _, _} = pane, review, focus \\ true, anchor \\ nil) do
    state = fit_review_split(state, parent, window)
    {:ok, review_window} = Windows.fetch(state.workspace.windows, window)

    {prior, prior_view, prior_source, prior_version} =
      case mounted(state.workspace) do
        {prior, ^pane, version, view, source} -> {prior, view, source, version}
        _ -> {nil, nil, nil, nil}
      end

    {view, revision} = update_review_view(prior, prior_view, review, native_gui?(state))
    anchor = display_anchor(anchor, prior, prior_view, review, revision, review_window.cursor)
    position = review_position(view, anchor)

    version =
      display_document(buffer, view, position, state.appearance.theme, revision, prior_version)

    review_window =
      if revision in [:rebuilt, :description],
        do: restore_disclosure(review_window, prior_view, view, review.selected),
        else: review_window

    review_window =
      review_window
      |> Window.unfold_containing([elem(position, 0)])
      |> Window.set_cursor(position)

    selected = TaskReview.selected(review)
    prior_selected = if prior, do: TaskReview.selected(prior)

    source =
      if revision == :description,
        do: prior_source,
        else: resolve_source(state.workspace.windows, parent, prior_source, selected)

    workspace =
      state.workspace
      |> SessionState.replace_window(window, review_window)
      |> remember_prior_decisions(prior_view, view)
      |> SessionState.put_feature_state(
        :builtin,
        :task_review,
        {review, pane, version, view, source}
      )

    state = %{state | workspace: workspace}
    state = if source != prior_source, do: Layout.invalidate(state), else: state
    state = if focus == false, do: state, else: WindowFocus.focus(state, window)

    if focus == :reopen or selected != prior_selected or source != prior_source do
      state
      |> reveal_mounted_source(source, selected)
      |> refresh_projection(focus == :reopen)
    else
      refresh_projection(state)
    end
  end

  @typep view_revision :: :rebuilt | :description | :selection | :unchanged

  @spec update_review_view(
          TaskReview.t() | nil,
          ReviewPresentation.t() | nil,
          TaskReview.t(),
          boolean()
        ) ::
          {ReviewPresentation.t(), view_revision()}
  defp update_review_view(nil, nil, review, pin_summary?),
    do: rebuild_review_view(review, nil, :rebuilt, pin_summary?)

  defp update_review_view(prior, view, review, pin_summary?) do
    cond do
      %{prior | selected: review.selected} != review ->
        if TaskReview.describe(prior, review.title, review.root, review.status) == review,
          do: rebuild_review_view(review, view.offer, :description, pin_summary?),
          else: rebuild_review_view(review, nil, :rebuilt, pin_summary?)

      prior.selected != review.selected and pin_summary? and
          ((not is_nil(review.selected) and not Map.has_key?(view.changes, review.selected)) or
             TaskReview.has_preview?(prior, prior.selected) !=
               TaskReview.has_preview?(review, review.selected)) ->
        rebuild_review_view(review, nil, :rebuilt, pin_summary?)

      prior.selected != review.selected ->
        view =
          view
          |> ReviewPresentation.select(review.selected)
          |> ReviewPresentation.reoffer(next_identity())

        {view, :selection}

      true ->
        {view, :unchanged}
    end
  end

  @spec native_gui?(State.t()) :: boolean()
  defp native_gui?(%State{frontend: %{capabilities: %{frontend_type: :native_gui}}}), do: true
  defp native_gui?(_state), do: false

  @spec rebuild_review_view(TaskReview.t(), pos_integer() | nil, view_revision(), boolean()) ::
          {ReviewPresentation.t(), view_revision()}
  defp rebuild_review_view(review, offer, revision, pin_summary?) do
    view = ReviewPresentation.build(review, pin_summary?: pin_summary?)
    view = ReviewPresentation.commit(view, next_identity(), offer || next_identity())
    {view, revision}
  end

  @spec display_anchor(
          {ReviewPresentation.node_id(), non_neg_integer()} | nil,
          TaskReview.t() | nil,
          ReviewPresentation.t() | nil,
          TaskReview.t(),
          view_revision(),
          Buffer.Document.position()
        ) :: {ReviewPresentation.node_id(), non_neg_integer()} | nil
  defp display_anchor(nil, %TaskReview{} = prior, prior_view, review, revision, {line, col}) do
    cond do
      empty_review?(review) ->
        if empty_review?(prior),
          do: node_anchor(ReviewPresentation.node_at(prior_view, line), col)

      revision == :description or (is_nil(review.selected) and prior.pending != []) ->
        node_anchor(ReviewPresentation.node_at(prior_view, line), col)

      true ->
        nil
    end
  end

  defp display_anchor(anchor, _prior, _prior_view, _review, _revision, _cursor), do: anchor

  @spec node_anchor(ReviewPresentation.document_node() | nil, non_neg_integer()) ::
          {ReviewPresentation.node_id(), non_neg_integer()} | nil
  defp node_anchor(%{id: id}, col), do: {id, col}
  defp node_anchor(nil, _col), do: nil

  @spec display_document(
          Buffer.t(),
          ReviewPresentation.t(),
          Buffer.Document.position(),
          MingaEditor.UI.Theme.t(),
          view_revision(),
          non_neg_integer() | nil
        ) :: non_neg_integer()
  defp display_document(buffer, view, position, theme, revision, _prior_version)
       when revision in [:rebuilt, :description] do
    :ok =
      Buffer.replace_content_with_decorations(
        buffer,
        view.text,
        &Minga.Core.Decorations.batch(&1, fn decs ->
          ReviewPresentation.decorate(decs, view, theme)
        end),
        cursor: position
      )

    {version, _sequence} = Buffer.sync_revision(buffer)
    version
  end

  defp display_document(buffer, view, position, theme, revision, prior_version) do
    if revision == :selection do
      :ok =
        Buffer.batch_decorations(
          buffer,
          &ReviewPresentation.decorate_backgrounds(&1, view, theme)
        )
    end

    :ok = Buffer.move_to(buffer, position)
    prior_version
  end

  @spec next_identity() :: pos_integer()
  defp next_identity, do: System.unique_integer([:positive, :monotonic])

  @spec review_position(
          ReviewPresentation.t(),
          {ReviewPresentation.node_id(), non_neg_integer()} | nil
        ) ::
          Buffer.Document.position()
  defp review_position(view, nil), do: {view.cursor_row, 0}

  defp review_position(view, {id, col}) do
    case Map.fetch(view.by_id, id) do
      {:ok, line} -> {line, col}
      :error -> {view.cursor_row, 0}
    end
  end

  @spec restore_disclosure(
          Window.t(),
          ReviewPresentation.t() | nil,
          ReviewPresentation.t(),
          TaskReview.key() | nil
        ) :: Window.t()
  defp restore_disclosure(window, prior_view, view, selected) do
    selected_line = Map.get(view.changes, selected)
    prior_fold_map = window.fold_map
    old_top = FoldMap.visible_to_buffer(prior_fold_map, window.viewport.top)
    top_node = if prior_view, do: ReviewPresentation.node_at(prior_view, old_top)

    window =
      window
      |> Window.unfold_all()
      |> Window.set_extension_fold_ranges(Map.values(view.groups), [])

    folded =
      Enum.reduce(view.groups, window, fn {id, range}, acc ->
        closed? = previously_closed?(prior_view, id, prior_fold_map)

        selected_group? =
          is_integer(selected_line) and range.start_line <= selected_line and
            selected_line <= range.end_line

        if closed? and not selected_group?,
          do: Window.fold_at(acc, range.start_line, []),
          else: acc
      end)

    restore_review_top(folded, view, top_node)
  end

  @spec previously_closed?(
          ReviewPresentation.t() | nil,
          ReviewPresentation.node_id(),
          FoldMap.t()
        ) ::
          boolean()
  defp previously_closed?(nil, {:section, _}, _fold_map), do: false
  defp previously_closed?(nil, _id, _fold_map), do: true

  defp previously_closed?(prior_view, {:section, _} = id, fold_map) do
    case Map.get(prior_view.groups, id) do
      nil -> false
      old -> FoldMap.fold_start?(fold_map, old.start_line)
    end
  end

  defp previously_closed?(prior_view, id, fold_map) do
    case Map.get(prior_view.groups, id) do
      nil -> true
      old -> FoldMap.fold_start?(fold_map, old.start_line)
    end
  end

  @spec restore_review_top(
          Window.t(),
          ReviewPresentation.t(),
          ReviewPresentation.document_node() | nil
        ) ::
          Window.t()
  defp restore_review_top(window, _view, nil), do: window

  defp restore_review_top(window, view, %{id: id}) do
    case Map.fetch(view.by_id, id) do
      {:ok, line} ->
        top = FoldMap.buffer_to_visible(window.fold_map, line)

        viewport =
          if FoldMap.folded?(window.fold_map, line),
            do: Viewport.put_top(window.viewport, top),
            else: Viewport.renumber_top(window.viewport, top)

        Window.set_viewport(window, viewport)

      :error ->
        window
    end
  end

  @spec resolve_source(Windows.t(), Window.id(), source() | nil, TaskReview.entry() | nil) ::
          source() | nil
  defp resolve_source(windows, parent, prior, nil) do
    case Windows.fetch(windows, parent) do
      {:ok, %Window{content: {:buffer, buffer}}} -> {parent, buffer}
      _missing -> prior
    end
  end

  defp resolve_source(windows, parent, prior, {{buffer, _}, _, _, _, _}) do
    preferred =
      case prior do
        {id, ^buffer} -> [id, parent]
        _ -> [parent]
      end

    for_id = fn id ->
      if match?({:ok, %Window{content: {:buffer, ^buffer}}}, Windows.fetch(windows, id)) and
           WindowTree.member?(windows.tree, id),
         do: {id, buffer}
    end

    Enum.find_value(preferred, for_id) ||
      Enum.find_value(WindowTree.leaves(windows.tree), for_id)
  end

  @spec reveal_mounted_source(State.t(), source() | nil, TaskReview.entry() | nil) :: State.t()
  defp reveal_mounted_source(
         %State{workspace: %{windows: %{active: id}}} = state,
         {id, _},
         _entry
       ),
       do: state

  defp reveal_mounted_source(state, {id, buffer}, {{buffer, _}, path, {line, byte}, offer, _}) do
    with {:ok, window} <- Windows.fetch(state.workspace.windows, id),
         %RenderSnapshot{file_path: ^path, lines: [text]} = snapshot <-
           Buffer.render_snapshot(buffer, line, 1) do
      if BufferProcess.review_offer_observed?(offer, buffer, snapshot) do
        window = Window.unfold_containing(window, [line])
        visible_line = FoldMap.buffer_to_visible(window.fold_map, line)
        column = Minga.Core.Unicode.display_col(text, byte)
        viewport = Viewport.scroll_to_cursor(window.viewport, {visible_line, column}, 0)
        window = Window.set_viewport(window, viewport)
        %{state | workspace: SessionState.replace_window(state.workspace, id, window)}
      else
        state
      end
    else
      _unavailable -> state
    end
  catch
    :exit, {:noproc, _} -> state
  end

  defp reveal_mounted_source(state, _source, _entry), do: state

  @spec presentation(State.t()) :: presentation() | nil
  defp presentation(state) do
    case mounted(state.workspace) do
      {review, pane, _, _, _} -> {review, pane}
      nil -> nil
    end
  end

  @spec mounted(SessionState.t()) ::
          {TaskReview.t(), pane(), non_neg_integer(), ReviewPresentation.t(), source() | nil}
          | nil
  defp mounted(workspace), do: SessionState.get_feature_state(workspace, :builtin, :task_review)

  @spec tab(State.t()) :: Tab.id()
  defp tab(state), do: Runtime.state(state.shell_runtime).tab_bar.active_id

  @spec failure(State.t(), term()) :: State.t()
  defp failure(state, :review_write_pending),
    do: NoticeWorkflow.publish(state, "A review decision is still pending for one of these files")

  defp failure(state, reason),
    do: NoticeWorkflow.publish_failure(state, "Task review failed: #{inspect(reason)}")
end
