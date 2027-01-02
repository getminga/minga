defmodule MingaEditor.Shell.Traditional.SessionsSidebarWorkflow do
  @moduledoc """
  Owns all transitions, approval gating, cross-project read-only peeks, and Act Menu actions for the left Sessions sidebar (`SPC a l`).

  Surface actions arrive from the generic `StructuredList` sidebar via `surface_action` (`0x89`) and `surface_action_payload` (`0x8A`) on `surface_id: :extension_sidebar` (`7`), gated against the exact active `offer`.
  """

  alias Minga.Buffer
  alias Minga.Distribution.ConnectionManager
  alias Minga.Project
  alias Minga.Project.Root
  alias Minga.Project.WorkspaceSnapshot
  alias MingaAgent.Session
  alias MingaAgent.Session.Transcript
  alias MingaAgent.SessionCatalog
  alias MingaAgent.SessionManager
  alias MingaAgent.SessionStore
  alias MingaAgent.ToolApproval.Offer
  alias MingaEditor.Agent.ConversationRestore
  alias MingaEditor.Agent.ConversationWorkflow
  alias MingaEditor.Agent.DraftWorkflow
  alias MingaEditor.Agent.SessionFollowUp
  alias MingaEditor.Agent.SessionOrganization
  alias MingaEditor.Agent.StartFailure
  alias MingaEditor.Agent.Tasks
  alias MingaEditor.Agent.Tasks.Entry
  alias MingaEditor.Agent.TaskWorkflow
  alias MingaEditor.Agent.TurnRequest
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Agent.UIState.Panel
  alias MingaEditor.Agent.UIState.TranscriptProjection
  alias MingaEditor.Agent.WorkspaceStatus
  alias MingaEditor.AgentLifecycle
  alias MingaEditor.BufferActivation
  alias MingaEditor.Commands.Agent, as: AgentCommands
  alias MingaEditor.Commands.AgentSession, as: AgentSessionCommands
  alias MingaEditor.Extension.Sidebar
  alias MingaEditor.Extension.Sidebar.{Dispatch, Offers}
  alias MingaEditor.FileTree.Freshness, as: FileTreeFreshness
  alias MingaEditor.Layout
  alias MingaEditor.PromptUI
  alias MingaEditor.Remote.Discovery
  alias MingaEditor.RenderModel.UI.SessionsSidebarBuilder
  alias MingaEditor.Shell.Runtime

  alias MingaEditor.Shell.Traditional.{
    ActMenu,
    ActMenuWorkflow,
    NoticeWorkflow,
    SidebarWorkflow,
    TaskReviewWorkflow,
    TasksDrawerWorkflow
  }

  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.{Buffers, Conversation, Conversations, SessionsSidebar, Windows}

  alias MingaEditor.UI.Prompt.{
    AgentSessionDeleteConfirm,
    AgentSessionRename,
    AgentSessionStopConfirm
  }

  alias MingaEditor.Window
  alias MingaEditor.WindowFocus

  @slot "sessions"

  @keyboard_actions %{
    sessions_next: "select_next",
    sessions_prev: "select_prev",
    sessions_peek: "peek",
    sessions_open: "visit",
    sessions_open_split_vertical: "open_split_vertical",
    sessions_open_split_horizontal: "open_split_horizontal",
    sessions_prev_scope: "previous_scope",
    sessions_next_scope: "next_scope",
    sessions_toggle_projects: "toggle_projects",
    sessions_filter: "toggle_filter",
    sessions_toggle_expand: "toggle_expand",
    sessions_new: "new_session",
    sessions_rename: "rename",
    sessions_toggle_archive: "toggle_archive",
    sessions_stop: "stop_session",
    sessions_review: "review",
    sessions_approve: "approve_once",
    sessions_approve_session: "approve_session",
    sessions_approve_turn: "approve_turn",
    sessions_approve_rule: "approve_rule",
    sessions_show_diff: "view_diff",
    sessions_deny: "deny_once",
    sessions_act_menu: "act_menu",
    sessions_close: "close",
    sessions_escape: "escape"
  }

  @arming_ms 300
  @max_ephemeral_peeks 5
  @retry_tick_ms 1_000

  @typedoc "A command atom bound in `Minga.Keymap.Scope.SessionsSidebar`."
  @type command ::
          :sessions_next
          | :sessions_prev
          | :sessions_peek
          | :sessions_open
          | :sessions_open_split_vertical
          | :sessions_open_split_horizontal
          | :sessions_prev_scope
          | :sessions_next_scope
          | :sessions_toggle_projects
          | :sessions_filter
          | :sessions_toggle_expand
          | :sessions_new
          | :sessions_rename
          | :sessions_toggle_archive
          | :sessions_stop
          | :sessions_review
          | :sessions_approve
          | :sessions_approve_session
          | :sessions_approve_turn
          | :sessions_approve_rule
          | :sessions_show_diff
          | :sessions_deny
          | :sessions_act_menu
          | :sessions_close
          | :sessions_escape

  @approval_decisions %{
    sessions_approve: "y",
    sessions_approve_session: "a",
    sessions_approve_turn: "t",
    sessions_approve_rule: "l",
    sessions_deny: "n"
  }

  @single_letter_commands Map.keys(@approval_decisions) ++
                            [
                              :sessions_show_diff,
                              :sessions_new,
                              :sessions_rename,
                              :sessions_toggle_archive,
                              :sessions_stop,
                              :sessions_review,
                              :sessions_peek,
                              :sessions_open,
                              :sessions_open_split_vertical,
                              :sessions_open_split_horizontal
                            ]

  @doc "Returns true when the Sessions sidebar is visible and owns keyboard focus."
  @spec focused?(EditorState.t()) :: boolean()
  def focused?(%EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}}),
    do: TraditionalState.sessions_sidebar_focused?(shell)

  def focused?(%EditorState{}), do: false

  @doc "Returns true when the Sessions sidebar filter input owns keyboard focus."
  @spec filter_open?(EditorState.t()) :: boolean()
  def filter_open?(%EditorState{} = editor), do: state(editor).filter_open?

  @doc "Appends a printable character to the inline filter query while keeping filter editing active."
  @spec append_filter_char(EditorState.t(), String.t(), keyword()) :: EditorState.t()
  def append_filter_char(%EditorState{} = editor, char, opts \\ []) when is_binary(char) do
    editor
    |> update(fn sidebar ->
      sidebar
      |> SessionsSidebar.set_filter_open(true)
      |> SessionsSidebar.set_query(sidebar.query <> char)
    end)
    |> sync_registry(opts)
    |> maybe_follow_peek(opts)
  end

  @doc "Removes the last grapheme from the inline filter query."
  @spec backspace_filter(EditorState.t(), keyword()) :: EditorState.t()
  def backspace_filter(%EditorState{} = editor, opts \\ []) do
    editor
    |> update(fn sidebar ->
      next =
        sidebar.query
        |> String.graphemes()
        |> Enum.drop(-1)
        |> Enum.join()

      SessionsSidebar.set_query(sidebar, next)
    end)
    |> sync_registry(opts)
    |> maybe_follow_peek(opts)
  end

  @doc "Clears the inline filter text while keeping the filter input open."
  @spec clear_filter_query(EditorState.t(), keyword()) :: EditorState.t()
  def clear_filter_query(%EditorState{} = editor, opts \\ []) do
    editor
    |> update(&SessionsSidebar.set_query(&1, ""))
    |> sync_registry(opts)
    |> maybe_follow_peek(opts)
  end

  @doc "Deletes the trailing word from the inline filter query while keeping the filter open."
  @spec delete_filter_word(EditorState.t(), keyword()) :: EditorState.t()
  def delete_filter_word(%EditorState{} = editor, opts \\ []) do
    editor
    |> update(fn sidebar ->
      next = Regex.replace(~r/\S+\s*$/, sidebar.query, "")
      SessionsSidebar.set_query(sidebar, next)
    end)
    |> sync_registry(opts)
    |> maybe_follow_peek(opts)
  end

  @doc "Moves selection while keeping the inline filter active, following live preview."
  @spec move_while_filtering(EditorState.t(), -1 | 1, keyword()) :: EditorState.t()
  def move_while_filtering(%EditorState{} = editor, delta, opts \\ []) when delta in [-1, 1] do
    move(editor, delta, opts)
  end

  @doc "Exits inline filter editing while retaining the current filter query."
  @spec finish_filter(EditorState.t(), keyword()) :: EditorState.t()
  def finish_filter(%EditorState{} = editor, opts \\ []) do
    editor
    |> update(&SessionsSidebar.set_filter_open(&1, false))
    |> sync_registry(opts)
  end

  @doc "Clears the inline filter query and exits inline filter editing."
  @spec clear_filter(EditorState.t(), keyword()) :: EditorState.t()
  def clear_filter(%EditorState{} = editor, opts \\ []) do
    editor
    |> update(&SessionsSidebar.clear_filter/1)
    |> sync_registry(opts)
    |> maybe_follow_peek(opts)
  end

  @doc "Returns the current logical sidebar entries for the active editor state."
  @spec entries(EditorState.t()) :: [SessionsSidebarBuilder.row_entry()]
  def entries(%EditorState{} = editor), do: current_index(editor, []).entries

  @doc "Returns the sidebar's selectable session rows in activation order."
  @spec selectable_sessions(EditorState.t()) :: [SessionsSidebarBuilder.row_entry()]
  def selectable_sessions(%EditorState{} = editor), do: elem(control_session_choices(editor), 1)

  @doc """
  Returns the replacement offer, if any, and the Sessions rows that editor control can select.
  A Sessions replacement can expose its labels and details when the caller can read message bodies.
  Without body access, even stored session titles can come from prompts. Use a generic label and the session state.
  """
  @spec control_session_choices(EditorState.t(), boolean()) ::
          {pos_integer() | nil, [SessionsSidebarBuilder.row_entry()]}
  def control_session_choices(%EditorState{} = editor, bodies? \\ false) do
    index = current_index(editor, [])

    case active_replacement(editor) do
      nil -> {nil, Enum.filter(index.entries, &control_session?/1)}
      provider -> {provider.offer, presented_control_sessions(index, provider, bodies?)}
    end
  end

  @spec presented_control_sessions(SessionsSidebarBuilder.index(), Sidebar.entry(), boolean()) ::
          [SessionsSidebarBuilder.row_entry()]
  defp presented_control_sessions(index, provider, bodies?) do
    by_key = index.sessions |> Enum.filter(&control_session?/1) |> Map.new(&{&1.key, &1})

    for {%{id: id, text: _label} = row, row_id} <- Enum.with_index(provider.snapshot.rows, 1),
        %{title: _title} = session <- [Map.get(by_key, id)] do
      control_session_text(%{session | row_id: row_id}, row, bodies?)
    end
  end

  @spec control_session_text(
          SessionsSidebarBuilder.row_entry(),
          Sidebar.Snapshot.row(),
          boolean()
        ) :: SessionsSidebarBuilder.row_entry()
  defp control_session_text(session, %{text: label} = row, true),
    do: %{session | title: label, subtitle: Map.get(row, :subtitle) || ""}

  defp control_session_text(session, _row, false),
    do: %{session | title: "Session", subtitle: SessionsSidebarBuilder.state_label(session.state)}

  @spec control_session?(SessionsSidebarBuilder.row_entry()) :: boolean()
  defp control_session?(row), do: row.kind == :session and is_binary(row.session_id)

  @doc "Reports whether the stock Sessions sidebar or its replacement holds keyboard focus."
  @spec control_focused?(EditorState.t()) :: boolean()
  def control_focused?(editor), do: focused?(editor) or active_replacement(editor) != nil

  @spec active_replacement(EditorState.t()) :: Sidebar.entry() | nil
  defp active_replacement(editor) do
    table = Sidebar.table_for(editor)

    with %Sidebar.Entry{id: id} <- Sidebar.replacement(table, @slot),
         %Sidebar.Entry{id: ^id, focused?: true} = active <- Sidebar.active_in_editor(editor) do
      active
    else
      _inactive -> nil
    end
  end

  @doc "Returns the current `SessionsSidebar` state."
  @spec state(EditorState.t()) :: SessionsSidebar.t()
  def state(%EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}}),
    do: TraditionalState.sessions_sidebar(shell)

  def state(%EditorState{}), do: %SessionsSidebar{}

  @doc "Returns any pending multi-key prefix awaited by the sidebar."
  @spec awaited_key(EditorState.t()) :: Minga.Keymap.Bindings.node_t() | nil
  def awaited_key(%EditorState{} = editor), do: state(editor).awaited_key

  @doc "Records or clears a pending multi-key prefix."
  @spec await_key(EditorState.t(), Minga.Keymap.Bindings.node_t() | nil) :: EditorState.t()
  def await_key(%EditorState{} = editor, node),
    do: update(editor, &SessionsSidebar.await_key(&1, node))

  @doc "`SPC a l`: toggles and focuses the Sessions sidebar."
  @spec toggle(EditorState.t()) :: EditorState.t()
  def toggle(%EditorState{} = editor) do
    route_activation(editor, "toggle", %{}, fn current ->
      if focused?(current), do: do_close(current), else: do_open(current, [])
    end)
  end

  @doc "Rebinds the visible Sessions sidebar's pinned `offered_rows` and `catalog_version` when `:session_catalog_changed` arrives."
  @spec on_session_catalog_changed(EditorState.t(), SessionCatalog.ChangedEvent.t(), keyword()) ::
          EditorState.t()
  def on_session_catalog_changed(
        %EditorState{} = editor,
        %SessionCatalog.ChangedEvent{dir: _dir, epoch: epoch, revision: rev},
        opts \\ []
      ) do
    sidebar = state(editor)

    if sidebar.visible? and sidebar.catalog_version != {epoch, rev} do
      {ver, bucket, idx} = current_snapshot_index(editor, opts)
      {offered_rows, offered_approvals} = offer_snapshot_from_index(idx)

      editor
      |> update(&SessionsSidebar.publish_offer(&1, offered_rows, offered_approvals, ver, bucket))
      |> sync_registry_only()
    else
      refresh_replacement(editor, :catalog)
    end
  end

  @doc "Rebinds the visible Sessions sidebar if ETS `SessionCatalog.version/1` moved past its pinned `catalog_version` or the minute bucket rolled over."
  @spec rebind_if_catalog_stale(EditorState.t(), keyword()) :: EditorState.t()
  def rebind_if_catalog_stale(%EditorState{} = editor, opts \\ []) do
    sidebar = state(editor)

    if sidebar.visible? do
      dir = Keyword.get(opts, :config_dir)
      current_ver = SessionCatalog.version(dir)
      current_bucket = offer_minute_bucket(editor, opts)
      catalog_stale? = current_ver != nil and current_ver != sidebar.catalog_version
      bucket_stale? = current_bucket != sidebar.offer_minute_bucket

      if catalog_stale? or bucket_stale? do
        {ver, bucket, idx} = current_snapshot_index(editor, opts)
        {offered_rows, offered_approvals} = offer_snapshot_from_index(idx)

        editor
        |> update(
          &SessionsSidebar.publish_offer(&1, offered_rows, offered_approvals, ver, bucket)
        )
        |> sync_registry_only()
      else
        editor
      end
    else
      editor
    end
  end

  @doc "Refreshes the offer and sidebar badge when tracked tasks can change the sidebar's rows."
  @spec on_tasks_changed(EditorState.t(), Tasks.t(), keyword()) :: EditorState.t()
  def on_tasks_changed(%EditorState{} = editor, %Tasks{} = before, opts \\ []) do
    after_tasks = editor.agent_connection.tasks

    if before == after_tasks or live_row_signature(before) == live_row_signature(after_tasks) do
      editor
    else
      sidebar = state(editor)

      if sidebar.visible? do
        {ver, bucket, idx} = current_snapshot_index(editor, opts)
        {offered_rows, offered_approvals} = offer_snapshot_from_index(idx)

        next =
          update(
            editor,
            &SessionsSidebar.publish_offer(&1, offered_rows, offered_approvals, ver, bucket)
          )

        sync_registry_only(next)
      else
        editor |> sync_registry_only() |> refresh_replacement(:tasks)
      end
    end
  end

  @doc "Reports a rejected explicit legacy copy."
  @spec imported(EditorState.t(), {:error, term()}) :: EditorState.t()
  def imported(%EditorState{} = state, {:error, :stale_session}),
    do: NoticeWorkflow.publish(state, "Conversation changed. Reopen Sessions.")

  def imported(%EditorState{} = state, {:error, reason}),
    do: NoticeWorkflow.publish(state, legacy_import_failure_message(reason))

  @spec legacy_import_failure_message(term()) :: String.t()
  defp legacy_import_failure_message({:legacy_import_persistence_failed, _reason}),
    do: "Could not save the imported history. The original legacy record remains unchanged."

  defp legacy_import_failure_message({:legacy_import_saved_but_restore_failed, _reason}),
    do:
      "The imported copy was saved but could not be opened. The original legacy record remains unchanged."

  defp legacy_import_failure_message(_reason),
    do: "Could not import legacy agent history. The original record remains unchanged."

  @doc "Opens and focuses the Sessions sidebar, defaulting to the first Needs you row when newly opened."
  @spec open(EditorState.t(), keyword()) :: EditorState.t()
  def open(%EditorState{} = editor, opts \\ []) do
    context = %{item_id: opts[:selected_key], config_dir: opts[:config_dir]}
    route_activation(editor, "activate", context, &do_open(&1, opts))
  end

  @spec do_open(EditorState.t(), keyword()) :: EditorState.t()
  defp do_open(%EditorState{} = editor, opts) do
    editor = editor |> leave_text_entry() |> SidebarWorkflow.apply_selection(@slot)
    current = state(editor)
    bucket = offer_minute_bucket(editor, opts)
    now = Keyword.get_lazy(opts, :now, fn -> bucket * 60_000 end)
    config_dir = Keyword.get(opts, :config_dir)
    idx_opts = maybe_put(opts, :config_dir, config_dir)

    {catalog_version, saved} =
      if Keyword.has_key?(idx_opts, :saved_sessions) do
        {current.catalog_version, Keyword.fetch!(idx_opts, :saved_sessions)}
      else
        reconciled = reconcile_saved_sessions(idx_opts)

        if SessionCatalog.running?() do
          {ver, recoverable} = SessionCatalog.recoverable_snapshot(config_dir)
          {ver, Enum.map(recoverable, &SessionsSidebarBuilder.recoverable_to_meta/1)}
        else
          {nil, reconciled}
        end
      end

    {editor, remote_sessions} = refresh_remote(editor, idx_opts)

    idx = SessionsSidebarBuilder.index(editor, current, now, saved, remote_sessions)

    selected_key =
      cond do
        Keyword.has_key?(opts, :selected_key) ->
          Keyword.get(opts, :selected_key)

        not current.visible? ->
          preferred_open_key(idx)

        true ->
          current.selected_key
      end

    open_opts =
      [
        selected_key: selected_key,
        config_dir: config_dir,
        saved_sessions_cache: saved,
        remote_sessions_cache: remote_sessions
      ]
      |> maybe_put(:armed_until_ms, Keyword.get(opts, :armed_until_ms))
      |> maybe_put(
        :origin,
        if(not current.visible? or is_nil(current.origin), do: capture_origin(editor))
      )

    editor
    |> update(fn sidebar ->
      {sidebar, _ids} = SessionsSidebar.assign_row_ids(sidebar, Enum.map(idx.entries, & &1.key))

      sidebar
      |> SessionsSidebar.open(open_opts)
      |> record_offer_from_index(idx, catalog_version, bucket)
    end)
    |> sync_retry_countdown()
    |> sync_registry_only()
    |> Layout.invalidate()
  end

  @doc "Opens the Sessions sidebar focused on a specific session PID with a 300 ms arming guard."
  @spec open_on(EditorState.t(), pid(), keyword()) :: EditorState.t()
  def open_on(%EditorState{} = editor, session_pid, opts \\ []) when is_pid(session_pid) do
    now_ms = Keyword.get_lazy(opts, :now_ms, fn -> System.monotonic_time(:millisecond) end)
    opts = Keyword.put(opts, :armed_until_ms, now_ms + @arming_ms)

    case Map.get(editor.agent_connection.tasks.entries, session_pid) do
      %Entry{} = task ->
        id =
          if is_binary(task.task_id),
            do: "session:#{task.task_id}",
            else: "live:#{inspect(task.pid)}"

        context = %{
          item_id: id,
          label: task.title,
          armed_until_ms: opts[:armed_until_ms],
          origin: Keyword.get(opts, :origin_kind, :navigation)
        }

        route_activation(editor, "reveal", context, &do_open_on(&1, session_pid, opts))

      nil ->
        reveal_without_target(editor, opts)
    end
  end

  @spec do_open_on(EditorState.t(), pid(), keyword()) :: EditorState.t()
  defp do_open_on(editor, session_pid, opts) do
    {editor, target_key} = reveal_task(editor, session_pid, opts)

    open_opts =
      opts
      |> maybe_put(:selected_key, target_key)

    do_open(editor, open_opts)
  end

  @doc "Opens the Sessions sidebar focused on the task entry owning `alert_id`, or opens normally."
  @spec open_alert(EditorState.t(), binary(), keyword()) :: EditorState.t()
  def open_alert(%EditorState{} = editor, alert_id, opts \\ []) when is_binary(alert_id) do
    now_ms = Keyword.get_lazy(opts, :now_ms, fn -> System.monotonic_time(:millisecond) end)

    opts =
      opts
      |> Keyword.put(:origin_kind, :notification)
      |> Keyword.put_new(:armed_until_ms, now_ms + @arming_ms)

    case alert_id do
      <<_::128>> ->
        case Tasks.alerted_session(editor.agent_connection.tasks, alert_id) do
          {:ok, matching_pid} -> open_on(editor, matching_pid, opts)
          :error -> reveal_without_target(editor, opts)
        end

      _other ->
        reveal_without_target(editor, opts)
    end
  end

  @spec reveal_without_target(EditorState.t(), keyword()) :: EditorState.t()
  defp reveal_without_target(editor, opts) do
    base = %{item_id: nil, origin: Keyword.get(opts, :origin_kind, :navigation)}

    context =
      case opts[:armed_until_ms] do
        armed when is_integer(armed) -> Map.put(base, :armed_until_ms, armed)
        _none -> base
      end

    route_activation(editor, "reveal", context, &do_open(&1, opts))
  end

  @spec route_activation(EditorState.t(), String.t(), map(), (EditorState.t() -> EditorState.t())) ::
          EditorState.t()
  defp route_activation(editor, action, context, stock) do
    Dispatch.route(editor, @slot, action, context, stock, &close_stock_if_visible/1)
  end

  @doc "Reconciles stock Sessions when the active sidebar takes focus."
  @spec sidebar_focused(EditorState.t(), String.t()) :: EditorState.t()
  def sidebar_focused(editor, @slot), do: editor

  def sidebar_focused(editor, id) do
    case Sidebar.replacement(Sidebar.table_for(editor), @slot) do
      %Sidebar.Entry{id: ^id} -> close_stock_if_visible(editor)
      _other -> if focused?(editor), do: release(editor), else: editor
    end
  end

  @doc "Retires stock input when an extension takes the native sidebar surface."
  @spec withdraw_offer(EditorState.t()) :: EditorState.t()
  def withdraw_offer(%EditorState{} = editor),
    do: update(editor, &SessionsSidebar.withdraw_offer/1)

  @spec close_stock_if_visible(EditorState.t()) :: EditorState.t()
  defp close_stock_if_visible(editor) do
    if state(editor).visible?, do: do_close(editor), else: editor
  end

  @doc "Checks whether an action still belongs to the presented stock Sessions sidebar."
  @spec accepts_offer?(EditorState.t(), pos_integer(), String.t(), non_neg_integer()) :: boolean()
  def accepts_offer?(editor, offer, action, row) do
    case Sidebar.active_in_editor(editor) do
      %{id: id} when id != @slot -> false
      _stock -> matches_surface_offer?(state(editor), offer, action, row)
    end
  end

  @spec reveal_task(EditorState.t(), pid(), keyword()) :: {EditorState.t(), String.t() | nil}
  defp reveal_task(editor, session_pid, opts) do
    entries = editor.agent_connection.tasks.entries

    case Map.get(entries, session_pid) do
      %Entry{} = task_entry ->
        reveal_entry_task(editor, entries, task_entry, session_pid, opts)

      nil ->
        {editor, nil}
    end
  end

  @spec reveal_entry_task(
          EditorState.t(),
          %{pid() => Entry.t()},
          Entry.t(),
          pid(),
          keyword()
        ) :: {EditorState.t(), String.t() | nil}
  defp reveal_entry_task(editor, entries, task_entry, session_pid, opts) do
    {_ver, _bucket, now, saved, remote_sessions} = resolve_index_inputs(editor, opts)
    idx = SessionsSidebarBuilder.index(editor, state(editor), now, saved, remote_sessions)
    target_entry = Enum.find(idx.sessions, &(&1.pid == session_pid))
    resting_earlier? = resting_earlier?(entries, task_entry, saved, now)
    target_project = target_entry && target_entry.project
    expanded_editor = expand_resting_groups(editor, target_project, resting_earlier?)

    if target_entry != nil and SessionsSidebarBuilder.archived_visibility?(target_entry) do
      reveal_in_scope(expanded_editor, entries, task_entry, session_pid, :archived, opts)
    else
      find_or_reveal_in_all(expanded_editor, entries, task_entry, session_pid, opts)
    end
  end

  @spec find_or_reveal_in_all(
          EditorState.t(),
          %{pid() => Entry.t()},
          Entry.t(),
          pid(),
          keyword()
        ) :: {EditorState.t(), String.t() | nil}
  defp find_or_reveal_in_all(editor, entries, task_entry, session_pid, opts) do
    idx = current_index(editor, opts)

    case find_pid_key(idx, session_pid) do
      key when is_binary(key) -> {editor, key}
      nil -> reveal_in_scope(editor, entries, task_entry, session_pid, :all, opts)
    end
  end

  @spec resting_earlier?(%{pid() => Entry.t()}, Entry.t(), [map()], integer()) :: boolean()
  defp resting_earlier?(entries, %Entry{} = task_entry, saved, now) do
    root_entry =
      case task_entry.parent do
        parent_pid when is_pid(parent_pid) -> Map.get(entries, parent_pid, task_entry)
        _none -> task_entry
      end

    saved_meta =
      if is_binary(root_entry.task_id) do
        Enum.find(saved, &(Map.get(&1, :id) == root_entry.task_id))
      end

    SessionsSidebarBuilder.resting_bucket(root_entry, saved_meta, now) == :earlier
  end

  @spec expand_resting_groups(EditorState.t(), String.t() | nil, boolean()) :: EditorState.t()
  defp expand_resting_groups(editor, project, resting_earlier?) do
    update(editor, fn sidebar ->
      sidebar =
        if resting_earlier?,
          do: SessionsSidebar.expand_section(sidebar, "section:earlier"),
          else: sidebar

      if is_binary(project) and project != "",
        do: SessionsSidebar.expand_project(sidebar, "project:#{project}"),
        else: sidebar
    end)
  end

  @spec reveal_in_scope(
          EditorState.t(),
          %{pid() => Entry.t()},
          Entry.t(),
          pid(),
          SessionsSidebar.scope(),
          keyword()
        ) :: {EditorState.t(), String.t() | nil}
  defp reveal_in_scope(editor, entries, task_entry, session_pid, scope, opts) do
    scoped_editor = reveal_task_filters_and_parent(editor, entries, task_entry, scope)
    idx = current_index(scoped_editor, opts)

    case find_pid_key(idx, session_pid) do
      key when is_binary(key) ->
        {scoped_editor, key}

      nil ->
        reveal_task_project(scoped_editor, session_pid, opts)
    end
  end

  @spec reveal_task_filters_and_parent(
          EditorState.t(),
          %{pid() => Entry.t()},
          Entry.t(),
          SessionsSidebar.scope()
        ) :: EditorState.t()
  defp reveal_task_filters_and_parent(editor, entries, %Entry{} = task_entry, scope) do
    update(editor, fn sidebar ->
      sidebar =
        if sidebar.query != "" or sidebar.filter_open?,
          do: SessionsSidebar.clear_filter(sidebar),
          else: sidebar

      sidebar =
        if sidebar.scope != scope,
          do: SessionsSidebar.set_scope(sidebar, scope),
          else: sidebar

      expand_parent_subagents(sidebar, entries, task_entry.parent)
    end)
  end

  @spec expand_parent_subagents(SessionsSidebar.t(), %{pid() => Entry.t()}, pid() | nil) ::
          SessionsSidebar.t()
  defp expand_parent_subagents(sidebar, entries, parent_pid) when is_pid(parent_pid) do
    case Map.get(entries, parent_pid) do
      %Entry{} = parent ->
        parent_key =
          if is_binary(parent.task_id),
            do: "session:#{parent.task_id}",
            else: "live:#{inspect(parent.pid)}"

        SessionsSidebar.expand_subagents(sidebar, parent_key)

      nil ->
        sidebar
    end
  end

  defp expand_parent_subagents(sidebar, _entries, _parent_pid), do: sidebar

  @spec reveal_task_project(EditorState.t(), pid(), keyword()) ::
          {EditorState.t(), String.t() | nil}
  defp reveal_task_project(editor, session_pid, opts) do
    editor = update(editor, &SessionsSidebar.set_project_scope(&1, :all))
    {_ver, _bucket, now, saved, remote_sessions} = resolve_index_inputs(editor, opts)

    probe_sidebar = SessionsSidebar.expand_all_projects(state(editor))
    probe_idx = SessionsSidebarBuilder.index(editor, probe_sidebar, now, saved, remote_sessions)

    editor =
      case Enum.find(probe_idx.entries, &(&1.pid == session_pid)) do
        %{project: project} when is_binary(project) and project != "" ->
          update(editor, &SessionsSidebar.expand_project(&1, "project:#{project}"))

        _other ->
          editor
      end

    idx_b = SessionsSidebarBuilder.index(editor, state(editor), now, saved, remote_sessions)
    {editor, find_pid_key(idx_b, session_pid)}
  end

  @spec find_pid_key(SessionsSidebarBuilder.index(), pid()) :: String.t() | nil
  defp find_pid_key(idx, session_pid) do
    Enum.find_value(idx.entries, fn entry ->
      if entry.pid == session_pid, do: entry.key
    end)
  end

  @doc "Closes the Sessions sidebar, restores origin if a live preview changed the main pane, and releases focus."
  @spec close(EditorState.t()) :: EditorState.t()
  def close(%EditorState{} = editor) do
    case active_replacement(editor) do
      %Sidebar.Entry{id: id} -> Sidebar.Offers.close_active(editor, id)
      nil -> Dispatch.run(editor, @slot, "close", %{}, &do_close/1)
    end
  end

  @spec do_close(EditorState.t()) :: EditorState.t()
  defp do_close(%EditorState{} = editor) do
    sidebar = state(editor)

    editor =
      if sidebar.previewed? do
        editor
        |> restore_origin(sidebar.origin, [])
        |> close_ephemeral_peeks(sidebar.ephemeral_peeks)
      else
        editor
      end

    editor
    |> release_selection()
    |> update(&SessionsSidebar.close/1)
    |> sync_retry_countdown()
    |> sync_registry_only()
    |> Layout.invalidate()
  end

  @doc "Ensures a 1-second render tick is armed if and only if the Sessions sidebar is visible with an active retry wait."
  @spec sync_retry_countdown(EditorState.t()) :: EditorState.t()
  def sync_retry_countdown(
        %EditorState{shell_runtime: %Runtime{state: %TraditionalState{}}} = editor
      ) do
    sidebar = state(editor)
    should_tick? = sidebar.visible? and active_retry?(editor)

    case {should_tick?, sidebar.retry_countdown_timer} do
      {true, nil} ->
        token = make_ref()

        timer =
          Process.send_after(self(), {:sessions_retry_countdown_tick, token}, @retry_tick_ms)

        update(editor, &SessionsSidebar.set_retry_countdown_timer(&1, {timer, token}))

      {true, {_timer, _token}} ->
        editor

      {false, {timer, _token}} ->
        _ = Process.cancel_timer(timer)
        update(editor, &SessionsSidebar.set_retry_countdown_timer(&1, nil))

      {false, nil} ->
        editor
    end
  end

  def sync_retry_countdown(%EditorState{} = editor), do: editor

  @doc "Handles a 1-second retry countdown tick, re-arming the next tick and requesting a render when current."
  @spec handle_retry_countdown_tick(EditorState.t(), reference()) ::
          {:render, EditorState.t()} | {:stale, EditorState.t()}
  def handle_retry_countdown_tick(
        %EditorState{shell_runtime: %Runtime{state: %TraditionalState{}}} = editor,
        token
      )
      when is_reference(token) do
    case state(editor).retry_countdown_timer do
      {_timer, ^token} ->
        next =
          editor
          |> update(&SessionsSidebar.set_retry_countdown_timer(&1, nil))
          |> sync_retry_countdown()

        if state(next).visible? and active_retry?(next),
          do: {:render, next},
          else: {:stale, next}

      _other ->
        {:stale, editor}
    end
  end

  def handle_retry_countdown_tick(%EditorState{} = editor, _token), do: {:stale, editor}

  @spec active_retry?(EditorState.t()) :: boolean()
  defp active_retry?(%EditorState{} = editor) do
    tasks = WorkspaceStatus.tasks_for_drawer(editor)
    Enum.any?(tasks.entries, fn {_pid, entry} -> Entry.retrying?(entry) end)
  end

  @doc "Releases keyboard focus from the sidebar without closing it."
  @spec release(EditorState.t(), keyword()) :: EditorState.t()
  def release(%EditorState{} = editor, opts \\ []) do
    if focused?(editor) do
      Dispatch.run(editor, @slot, "release", %{}, &do_release(&1, opts))
    else
      Sidebar.leave_extension_focus(editor)
    end
  end

  @spec do_release(EditorState.t(), keyword()) :: EditorState.t()
  defp do_release(editor, opts) do
    if focused?(editor) do
      editor
      |> update(&SessionsSidebar.release_focus/1)
      |> release_selection()
      |> sync_registry(opts)
    else
      editor
    end
  end

  @spec release_selection(EditorState.t()) :: EditorState.t()
  defp release_selection(editor) do
    if SidebarWorkflow.active_id(editor) == @slot,
      do: SidebarWorkflow.apply_selection(editor, nil),
      else: editor
  end

  @doc "Dispatches a keymap command inside `:sessions_sidebar`."
  @spec run(EditorState.t(), command(), keyword()) :: EditorState.t()
  def run(%EditorState{} = editor, command, opts \\ []) do
    now_ms = Keyword.get_lazy(opts, :now_ms, fn -> System.monotonic_time(:millisecond) end)
    sidebar = state(editor)

    if command in @single_letter_commands and SessionsSidebar.armed?(sidebar, now_ms) do
      editor
    else
      run_key_action(editor, sidebar, command, opts)
    end
  end

  @spec run_key_action(EditorState.t(), SessionsSidebar.t(), command(), keyword()) ::
          EditorState.t()
  defp run_key_action(editor, sidebar, command, opts)
       when is_map_key(@approval_decisions, command) or command == :sessions_show_diff do
    idx = current_index(editor, opts)
    key = resolved_selected_key(sidebar, idx)

    case Map.get(idx.by_key, key) do
      %{row_id: row} = entry ->
        if offered_approval_matches?(sidebar, row, entry) do
          Dispatch.run(
            editor,
            @slot,
            Map.fetch!(@keyboard_actions, command),
            %{origin: :keyboard, item_id: key},
            &run_presented_key_approval(&1, sidebar, entry, command)
          )
        else
          editor
        end

      nil ->
        editor
    end
  end

  defp run_key_action(editor, sidebar, command, opts) do
    action = Map.fetch!(@keyboard_actions, command)
    context = %{origin: :keyboard, item_id: sidebar.selected_key}

    Dispatch.run(editor, @slot, action, context, fn current ->
      dispatch_command(current, state(current), command, opts)
    end)
  end

  @spec run_presented_key_approval(
          EditorState.t(),
          SessionsSidebar.t(),
          SessionsSidebarBuilder.row_entry(),
          command()
        ) :: EditorState.t()
  defp run_presented_key_approval(editor, sidebar, entry, command) do
    presented = state(editor)
    approval = Tasks.approval(editor.agent_connection.tasks, entry.pid)

    if presented.offer == sidebar.offer and presented.selected_key == sidebar.selected_key and
         match?(%{offer: offer} when offer == entry.approval_offer, approval) do
      run_key_approval(editor, entry, command)
    else
      editor
    end
  end

  @doc "Runs `fun` unless the active Chat is a cross-project read-only peek, in which case it notifies and skips `fun`."
  @spec guard_read_only_peek(EditorState.t(), (EditorState.t() -> EditorState.t())) ::
          EditorState.t()
  def guard_read_only_peek(%EditorState{} = editor, fun) when is_function(fun, 1) do
    case read_only_peek_notice(editor) do
      {:read_only, message} ->
        editor
        |> MingaEditor.Handlers.Notifications.conversation_read_only(message)
        |> NoticeWorkflow.publish(message)

      :writable ->
        fun.(editor)
    end
  end

  @doc "Returns `{:read_only, notice}` when the active Chat is a cross-project read-only peek."
  @spec read_only_peek_notice(EditorState.t()) :: {:read_only, String.t()} | :writable
  def read_only_peek_notice(%EditorState{} = editor) do
    sidebar = state(editor)
    id = Conversations.focused_id(editor) || editor.last_conversation

    if is_binary(id) and cross_project_conversation?(editor, id) do
      case peeked_project(editor, sidebar, id) do
        {:peeked, name} when is_binary(name) and name != "" ->
          {:read_only, "Read-only peek · switch to #{name} to send prompts"}

        {:peeked, _name} ->
          {:read_only, "Read-only peek · switch projects to send prompts"}

        :not_peeked ->
          :writable
      end
    else
      :writable
    end
  end

  @spec peeked_project(EditorState.t(), SessionsSidebar.t(), String.t()) ::
          {:peeked, String.t() | nil} | :not_peeked
  defp peeked_project(editor, sidebar, id) do
    case Conversations.fetch(editor, id) do
      {:ok, %Conversation{read_only_peek: project}} when is_binary(project) ->
        {:peeked, project}

      _not_marked ->
        peeked_project_from_sidebar(sidebar, id)
    end
  end

  @spec peeked_project_from_sidebar(SessionsSidebar.t(), String.t()) ::
          {:peeked, String.t() | nil} | :not_peeked
  defp peeked_project_from_sidebar(sidebar, id) do
    case Map.fetch(sidebar.peeked_sessions, id) do
      {:ok, %{project: project}} ->
        {:peeked, project}

      :error ->
        if sidebar.peeking_session_id == id or
             (is_nil(sidebar.peeking_session_id) and sidebar.peeking_key == "session:#{id}") do
          {:peeked, sidebar.peeking_project}
        else
          :not_peeked
        end
    end
  end

  @spec active_peek_key(EditorState.t(), SessionsSidebar.t()) :: String.t() | nil
  defp active_peek_key(editor, sidebar) do
    active_id = Conversations.focused_id(editor) || editor.last_conversation

    (is_binary(active_id) && get_in(sidebar.peeked_sessions, [active_id, :key])) ||
      sidebar.peeking_key
  end

  @spec cross_project_conversation?(EditorState.t(), String.t()) :: boolean()
  defp cross_project_conversation?(editor, id) do
    active_root = canonical_root(editor.workspace.file_tree.project_root)

    case Conversations.fetch(editor, id) do
      {:ok, %Conversation{project_root: conv_root}} ->
        conv_canonical = canonical_root(conv_root)
        is_nil(conv_canonical) or is_nil(active_root) or conv_canonical != active_root

      :error ->
        true
    end
  end

  @spec canonical_root(String.t() | nil) :: String.t() | nil
  defp canonical_root(root) when is_binary(root) and root != "" do
    case Root.canonical_path(root) do
      {:ok, canonical} -> canonical
      {:error, _reason} -> nil
    end
  end

  defp canonical_root(_root), do: nil

  @doc "Dispatches native Sessions input through its acknowledged action and logical row."
  @spec dispatch_acknowledged(EditorState.t(), Offers.wire_action()) :: EditorState.t()
  def dispatch_acknowledged(editor, event) do
    case Offers.sessions_action(editor, event) do
      {:ok, action, target, context} ->
        advised =
          if action == "toggle" and target.item_id != nil, do: "toggle_expand", else: action

        Dispatch.run(editor, @slot, advised, context, fn current ->
          run_current_acknowledged(current, event, action, target)
        end)

      :error ->
        editor
    end
  end

  @spec run_current_acknowledged(
          EditorState.t(),
          Offers.wire_action(),
          String.t(),
          Offers.stock_action()
        ) ::
          EditorState.t()
  defp run_current_acknowledged(editor, event, action, target) do
    case Offers.sessions_action(editor, event) do
      {:ok, ^action, ^target, context} -> run_acknowledged(editor, action, target, context)
      _stale -> editor
    end
  end

  @spec run_acknowledged(EditorState.t(), String.t(), Offers.stock_action(), map()) ::
          EditorState.t()
  defp run_acknowledged(editor, "set_query", _target, %{payload: query, offer: offer}) do
    editor
    |> update(&SessionsSidebar.set_query(&1, query, offer))
    |> sync_registry([])
    |> maybe_follow_peek([])
  end

  defp run_acknowledged(editor, action, _target, _context)
       when action in ["finish_filter", "clear_filter"],
       do: dispatch_filter_exit(editor, action, [])

  defp run_acknowledged(editor, action, _target, _context)
       when action in ["select_next", "select_prev"],
       do: dispatch_filter_nav(editor, action, [])

  defp run_acknowledged(editor, action, %{item_id: key, row_id: row_id} = target, _context) do
    sidebar = state(editor)
    idx = current_index(editor, [])
    entry = if key, do: Map.get(idx.by_key, key)

    cond do
      key != nil and entry == nil ->
        editor

      row_id > 0 and entry.row_id != row_id ->
        editor

      approval_action?(action) and not exact_acknowledged_approval?(target.approval, entry) ->
        editor

      true ->
        dispatch_surface_action(editor, sidebar, action, entry, idx, [])
    end
  end

  @spec exact_acknowledged_approval?(term(), map() | nil) :: boolean()
  defp exact_acknowledged_approval?({pid, target, offer}, %{
         pid: pid,
         approval: %{approval: %{target: target}},
         approval_offer: offer
       })
       when is_pid(pid) and offer > 0, do: true

  defp exact_acknowledged_approval?(_target, _entry), do: false

  @doc "Handles a generic `surface_action` (`0x89`) targeting the Sessions sidebar."
  @spec handle_surface_action(
          EditorState.t(),
          non_neg_integer(),
          String.t(),
          non_neg_integer(),
          keyword()
        ) ::
          EditorState.t()
  def handle_surface_action(%EditorState{} = editor, offer, action_id, row_id, opts \\ []) do
    sidebar = state(editor)

    cond do
      filter_exit_action?(action_id, row_id) and filter_offer_matches?(sidebar, offer) ->
        Dispatch.run(
          editor,
          @slot,
          action_id,
          %{origin: :surface},
          &dispatch_filter_exit(&1, action_id, opts)
        )

      filter_nav_action?(action_id, row_id) and filter_offer_matches?(sidebar, offer) ->
        Dispatch.run(
          editor,
          @slot,
          action_id,
          %{origin: :surface},
          &dispatch_filter_nav(&1, action_id, opts)
        )

      sidebar.visible? and offer == sidebar.offer and offer > 0 ->
        run_offered_surface_action(editor, sidebar, offer, action_id, row_id, opts)

      true ->
        editor
    end
  end

  @spec run_offered_surface_action(
          EditorState.t(),
          SessionsSidebar.t(),
          pos_integer(),
          String.t(),
          non_neg_integer(),
          keyword()
        ) :: EditorState.t()
  defp run_offered_surface_action(editor, sidebar, offer, action_id, row_id, opts) do
    entry = resolve_offered_entry(sidebar, current_index(editor, opts), row_id)

    if offered_action_matches?(sidebar, row_id, action_id, entry) do
      action = if action_id == "toggle" and is_map(entry), do: "toggle_expand", else: action_id
      context = %{origin: :surface, item_id: entry && entry.key}

      Dispatch.run(editor, @slot, action, context, fn current ->
        execute_offered_surface_action(current, offer, action_id, row_id, opts)
      end)
    else
      editor
    end
  end

  @spec execute_offered_surface_action(
          EditorState.t(),
          pos_integer(),
          String.t(),
          non_neg_integer(),
          keyword()
        ) :: EditorState.t()
  defp execute_offered_surface_action(editor, offer, action_id, row_id, opts) do
    if accepts_offer?(editor, offer, action_id, row_id) do
      sidebar = state(editor)
      idx = current_index(editor, opts)
      entry = resolve_offered_entry(sidebar, idx, row_id)

      if offered_action_matches?(sidebar, row_id, action_id, entry),
        do: dispatch_surface_action(editor, sidebar, action_id, entry, idx, opts),
        else: editor
    else
      editor
    end
  end

  @spec offered_action_matches?(
          SessionsSidebar.t(),
          non_neg_integer(),
          String.t(),
          SessionsSidebarBuilder.row_entry() | nil
        ) :: boolean()
  defp offered_action_matches?(sidebar, row_id, action_id, entry) do
    not approval_action?(action_id) or offered_approval_matches?(sidebar, row_id, entry)
  end

  @doc "Returns true when `offer` is valid for the given Sessions sidebar action."
  @spec matches_surface_offer?(
          SessionsSidebar.t(),
          non_neg_integer(),
          String.t(),
          non_neg_integer()
        ) :: boolean()
  def matches_surface_offer?(%SessionsSidebar{} = sidebar, offer, action_id, row_id) do
    if row_id == 0 and
         action_id in ["set_query", "finish_filter", "clear_filter", "select_next", "select_prev"] do
      filter_offer_matches?(sidebar, offer)
    else
      sidebar.visible? and offer == sidebar.offer and offer > 0
    end
  end

  @doc "Handles a generic `surface_action_payload` (`0x8A`) targeting the Sessions sidebar."
  @spec handle_surface_action_payload(
          EditorState.t(),
          non_neg_integer(),
          String.t(),
          non_neg_integer(),
          non_neg_integer(),
          String.t(),
          keyword()
        ) :: EditorState.t()
  def handle_surface_action_payload(
        %EditorState{} = editor,
        offer,
        action_id,
        row_id,
        aux_id,
        payload,
        opts \\ []
      ) do
    sidebar = state(editor)

    if row_id == 0 and aux_id == 0 and Minga.Extension.PublicationValidation.text?(payload) and
         filter_offer_matches?(sidebar, offer) and action_id == "set_query" do
      Dispatch.run(
        editor,
        @slot,
        action_id,
        %{origin: :surface, payload: payload},
        &set_offered_query(&1, payload, offer, opts)
      )
    else
      editor
    end
  end

  @spec set_offered_query(EditorState.t(), String.t(), non_neg_integer(), keyword()) ::
          EditorState.t()
  defp set_offered_query(editor, payload, offer, opts) do
    if filter_offer_matches?(state(editor), offer) do
      editor
      |> update(&SessionsSidebar.set_query(&1, payload, offer))
      |> sync_registry(opts)
      |> maybe_follow_peek(opts)
    else
      editor
    end
  end

  @spec dispatch_filter_exit(EditorState.t(), String.t(), keyword()) :: EditorState.t()
  defp dispatch_filter_exit(editor, "finish_filter", opts), do: finish_filter(editor, opts)
  defp dispatch_filter_exit(editor, "clear_filter", opts), do: clear_filter(editor, opts)

  @spec dispatch_filter_nav(EditorState.t(), String.t(), keyword()) :: EditorState.t()
  defp dispatch_filter_nav(editor, "select_next", opts), do: move_while_filtering(editor, 1, opts)

  defp dispatch_filter_nav(editor, "select_prev", opts),
    do: move_while_filtering(editor, -1, opts)

  @spec filter_exit_action?(String.t(), non_neg_integer()) :: boolean()
  defp filter_exit_action?(action_id, 0) when action_id in ["finish_filter", "clear_filter"],
    do: true

  defp filter_exit_action?(_action_id, _row_id), do: false

  @spec filter_nav_action?(String.t(), non_neg_integer()) :: boolean()
  defp filter_nav_action?(action_id, 0) when action_id in ["select_next", "select_prev"],
    do: true

  defp filter_nav_action?(_action_id, _row_id), do: false

  @spec filter_offer_matches?(SessionsSidebar.t(), non_neg_integer()) :: boolean()
  defp filter_offer_matches?(%SessionsSidebar{} = sidebar, offer) do
    sidebar.visible? and offer > 0 and
      (offer == sidebar.offer or
         (is_integer(sidebar.filter_offer) and offer == sidebar.filter_offer))
  end

  @doc "Opens the neutral `gui_act_menu` (`0xB1`) for the given row key (or selected row)."
  @spec open_act_menu(EditorState.t(), String.t() | :selected, keyword()) :: EditorState.t()
  def open_act_menu(%EditorState{} = editor, target_key, opts \\ []) do
    sidebar = state(editor)
    idx = current_index(editor, opts)
    key = if target_key == :selected, do: resolved_selected_key(sidebar, idx), else: target_key

    case Map.get(idx.by_key, key) do
      nil ->
        editor

      %{kind: kind} = entry when kind in [:session, :subagent] ->
        {lead, choices} = act_menu_choices(entry, :sessions_sidebar, editor)

        menu =
          ActMenu.new(
            entry.title,
            :neutral,
            nil,
            {:sessions_sidebar, entry.key, entry_meta(entry)},
            lead,
            choices
          )

        ActMenuWorkflow.replace(editor, menu)

      _header ->
        editor
    end
  end

  @doc "Executes a chosen action from a Sessions sidebar Act Menu."
  @spec run_act_menu_action(EditorState.t(), String.t(), map(), atom(), keyword()) ::
          EditorState.t()
  def run_act_menu_action(%EditorState{} = editor, row_key, meta, action, opts \\ []) do
    action_id = if action == :open, do: "visit", else: Atom.to_string(action)

    Dispatch.run(editor, @slot, action_id, %{origin: :menu, item_id: row_key}, fn current ->
      idx = current_index(current, opts)
      entry = Map.get(idx.by_key, row_key) || meta_to_entry(meta, row_key)
      dispatch_session_action(current, entry, action, opts)
    end)
  end

  @doc """
  Returns the shared Session Act Menu entries (`{label, action_id}`) for a session.

  Shared by the Sessions sidebar and `*home*`.
  """
  @spec session_action_entries(map()) :: [MingaEditor.UI.Picker.Source.action_entry()]
  def session_action_entries(entry) do
    cross? = Map.get(entry, :cross_project?, false)
    project = Map.get(entry, :project, "project")
    unreviewed? = Map.get(entry, :unreviewed?, false)
    archived? = Map.get(entry, :archived?, false)
    subagent? = Map.get(entry, :kind) == :subagent

    lead = if cross?, do: {"Peek read-only", :peek}, else: {"Open session", :open}
    splits = [{"Open side by side", :open_split_vertical}, {"Open below", :open_split_horizontal}]
    cross = if cross?, do: [{"Switch to #{project}", :switch_project}], else: []
    review = if unreviewed? and not cross?, do: [{"Review changes", :review}], else: []

    archive =
      cond do
        subagent? -> []
        archived? -> [{"Restore", :restore}]
        true -> [{"Archive", :archive}]
      end

    [lead] ++ splits ++ cross ++ review ++ [{"Rename", :rename}] ++ archive
  end

  @doc "Builds `{lead, choices}` for a session Act Menu from a session metadata map."
  @spec session_act_menu_choices(map(), atom()) :: {[ActMenu.choice()], [ActMenu.choice()]}
  def session_act_menu_choices(meta, action_tag \\ :sessions_sidebar)
      when is_map(meta) and is_atom(action_tag) do
    key = Map.get(meta, :key) || "session:#{Map.get(meta, :session_id, "")}"
    act_menu_choices(meta_to_entry(meta, key), action_tag, nil)
  end

  @doc "Executes a shared Session Act Menu action for a session metadata map."
  @spec run_session_action(EditorState.t(), map(), atom(), keyword()) :: EditorState.t()
  def run_session_action(%EditorState{} = editor, meta, action, opts \\ []) when is_map(meta) do
    key = Map.get(meta, :key) || "session:#{Map.get(meta, :session_id, "")}"
    entry = meta_to_entry(meta, key)
    dispatch_session_action(editor, entry, action, opts)
  end

  @spec dispatch_session_action(
          EditorState.t(),
          SessionsSidebarBuilder.row_entry(),
          atom(),
          keyword()
        ) :: EditorState.t()
  defp dispatch_session_action(editor, entry, :open, opts), do: commit_entry(editor, entry, opts)
  defp dispatch_session_action(editor, entry, :peek, opts), do: peek_entry(editor, entry, opts)

  defp dispatch_session_action(editor, entry, action, opts)
       when action in [:open_split, :open_split_vertical],
       do: open_in_split(editor, entry, :vertical, opts)

  defp dispatch_session_action(editor, entry, :open_split_horizontal, opts),
    do: open_in_split(editor, entry, :horizontal, opts)

  defp dispatch_session_action(editor, entry, :review, opts),
    do: review_entry(editor, entry, opts)

  defp dispatch_session_action(editor, entry, :rename, opts),
    do: start_rename(editor, entry, opts)

  defp dispatch_session_action(editor, entry, :archive, opts),
    do: set_archived(editor, entry, true, opts)

  defp dispatch_session_action(editor, entry, :restore, opts),
    do: set_archived(editor, entry, false, opts)

  defp dispatch_session_action(editor, entry, :delete, opts),
    do: start_delete(editor, entry, opts)

  defp dispatch_session_action(editor, entry, :stop, opts),
    do: ask_stop(editor, entry, opts)

  defp dispatch_session_action(editor, entry, :switch_project, opts),
    do: switch_project_for_entry(editor, entry, opts)

  defp dispatch_session_action(editor, _entry, _other, _opts), do: editor

  # ── Command dispatch ────────────────────────────────────────────────────────

  @spec dispatch_command(EditorState.t(), SessionsSidebar.t(), command(), keyword()) ::
          EditorState.t()
  defp dispatch_command(editor, _sidebar, :sessions_next, opts), do: move(editor, 1, opts)
  defp dispatch_command(editor, _sidebar, :sessions_prev, opts), do: move(editor, -1, opts)

  defp dispatch_command(editor, _sidebar, :sessions_prev_scope, opts),
    do: cycle_scope(editor, -1, opts)

  defp dispatch_command(editor, _sidebar, :sessions_next_scope, opts),
    do: cycle_scope(editor, 1, opts)

  defp dispatch_command(editor, _sidebar, :sessions_toggle_projects, opts) do
    editor
    |> update(&SessionsSidebar.toggle_project_scope/1)
    |> sync_registry(opts)
  end

  defp dispatch_command(editor, _sidebar, :sessions_filter, opts) do
    editor
    |> update(&SessionsSidebar.set_filter_open(&1, true))
    |> sync_registry(opts)
  end

  defp dispatch_command(editor, _sidebar, :sessions_new, _opts),
    do: start_new_session(editor)

  defp dispatch_command(editor, sidebar, :sessions_review, opts),
    do: with_selected(editor, sidebar, opts, &review_entry(&1, &2, opts))

  defp dispatch_command(editor, _sidebar, :sessions_close, _opts), do: do_close(editor)

  defp dispatch_command(editor, sidebar, :sessions_escape, opts) do
    if sidebar.query != "" or sidebar.filter_open? do
      cleared =
        editor
        |> update(&SessionsSidebar.clear_filter/1)
        |> sync_registry(opts)

      if sidebar.query != "", do: maybe_follow_peek(cleared, opts), else: cleared
    else
      close(editor)
    end
  end

  defp dispatch_command(editor, sidebar, :sessions_peek, opts),
    do: with_selected(editor, sidebar, opts, &peek_entry(&1, &2, opts))

  defp dispatch_command(editor, sidebar, :sessions_open, opts),
    do: with_selected(editor, sidebar, opts, &commit_entry(&1, &2, opts))

  defp dispatch_command(editor, sidebar, :sessions_open_split_vertical, opts),
    do: with_selected(editor, sidebar, opts, &open_in_split(&1, &2, :vertical, opts))

  defp dispatch_command(editor, sidebar, :sessions_open_split_horizontal, opts),
    do: with_selected(editor, sidebar, opts, &open_in_split(&1, &2, :horizontal, opts))

  defp dispatch_command(editor, sidebar, :sessions_toggle_expand, opts),
    do: with_selected(editor, sidebar, opts, &toggle_expand(&1, &2, opts))

  defp dispatch_command(editor, sidebar, :sessions_rename, opts),
    do: with_selected(editor, sidebar, opts, &start_rename(&1, &2, opts))

  defp dispatch_command(editor, sidebar, :sessions_toggle_archive, opts),
    do: with_selected(editor, sidebar, opts, &toggle_archive_entry(&1, &2, opts))

  defp dispatch_command(editor, sidebar, :sessions_stop, opts),
    do: with_selected(editor, sidebar, opts, &ask_stop(&1, &2, opts))

  defp dispatch_command(editor, sidebar, :sessions_act_menu, opts),
    do: open_act_menu(editor, resolved_selected_key(sidebar, current_index(editor, opts)), opts)

  @spec start_new_session(EditorState.t()) :: EditorState.t()
  defp start_new_session(editor) do
    ephemeral = state(editor).ephemeral_peeks

    editor
    |> close_ephemeral_peeks(ephemeral)
    |> update(fn sidebar ->
      sidebar
      |> SessionsSidebar.clear_ephemeral_peeks()
      |> SessionsSidebar.clear_origin()
      |> SessionsSidebar.set_peeking(nil)
    end)
    |> AgentCommands.new_agent_session()
  end

  @spec run_key_approval(EditorState.t(), SessionsSidebarBuilder.row_entry(), command()) ::
          EditorState.t()
  defp run_key_approval(editor, entry, :sessions_show_diff) do
    if entry.state == :needs_you do
      editor
      |> do_release([])
      |> TasksDrawerWorkflow.open_approval_diff(entry.pid, entry.approval_offer)
    else
      editor
    end
  end

  defp run_key_approval(editor, entry, command),
    do: answer_approval(editor, entry, Map.fetch!(@approval_decisions, command))

  # ── Surface action dispatch ─────────────────────────────────────────────────

  @spec dispatch_surface_action(
          EditorState.t(),
          SessionsSidebar.t(),
          String.t(),
          SessionsSidebarBuilder.row_entry() | nil,
          SessionsSidebarBuilder.index(),
          keyword()
        ) :: EditorState.t()
  defp dispatch_surface_action(editor, _sidebar, "close", _entry, _idx, _opts),
    do: do_close(editor)

  defp dispatch_surface_action(editor, _sidebar, "new_session", _entry, _idx, _opts),
    do: start_new_session(editor)

  defp dispatch_surface_action(editor, sidebar, "toggle_filter", _entry, _idx, opts) do
    editor
    |> update(&SessionsSidebar.set_filter_open(&1, not sidebar.filter_open?))
    |> sync_registry(opts)
  end

  defp dispatch_surface_action(editor, _sidebar, "finish_filter", _entry, _idx, opts),
    do: finish_filter(editor, opts)

  defp dispatch_surface_action(editor, _sidebar, "clear_filter", _entry, _idx, opts),
    do: clear_filter(editor, opts)

  defp dispatch_surface_action(editor, _sidebar, "toggle_projects", _entry, _idx, opts) do
    editor
    |> update(&SessionsSidebar.toggle_project_scope/1)
    |> sync_registry(opts)
  end

  defp dispatch_surface_action(editor, _sidebar, "scope_all", _entry, _idx, opts),
    do: editor |> update(&SessionsSidebar.set_scope(&1, :all)) |> sync_registry(opts)

  defp dispatch_surface_action(editor, _sidebar, "scope_active", _entry, _idx, opts),
    do: editor |> update(&SessionsSidebar.set_scope(&1, :active)) |> sync_registry(opts)

  defp dispatch_surface_action(editor, _sidebar, "scope_archived", _entry, _idx, opts),
    do: editor |> update(&SessionsSidebar.set_scope(&1, :archived)) |> sync_registry(opts)

  defp dispatch_surface_action(editor, _sidebar, action_id, %{} = entry, _idx, opts)
       when action_id in ["toggle", "toggle_expand"],
       do: toggle_expand(editor, entry, opts)

  defp dispatch_surface_action(editor, _sidebar, "visit", %{} = entry, _idx, opts) do
    cond do
      entry.kind in [:project_header, :section_header] ->
        toggle_expand(editor, entry, opts)

      entry.kind == :job ->
        open_job_output(editor, entry)

      Map.get(entry, :remote_unattached?, false) or Map.get(entry, :legacy_import?, false) ->
        commit_entry(editor, entry, opts)

      true ->
        visit_session_entry(editor, entry, opts)
    end
  end

  defp dispatch_surface_action(editor, _sidebar, "archive", %{} = entry, _idx, opts),
    do: set_archived(editor, entry, true, opts)

  defp dispatch_surface_action(editor, _sidebar, "restore", %{} = entry, _idx, opts),
    do: set_archived(editor, entry, false, opts)

  defp dispatch_surface_action(editor, _sidebar, "switch_project", %{} = entry, _idx, opts),
    do: switch_project_for_entry(editor, entry, opts)

  defp dispatch_surface_action(editor, sidebar, "switch_project", nil, idx, opts) do
    case active_peek_key(editor, sidebar) && Map.get(idx.by_key, active_peek_key(editor, sidebar)) do
      %{} = entry -> switch_project_for_entry(editor, entry, opts)
      _missing -> editor
    end
  end

  defp dispatch_surface_action(editor, _sidebar, "act_menu", %{} = entry, _idx, opts),
    do: open_act_menu(editor, entry.key, opts)

  defp dispatch_surface_action(editor, _sidebar, "open_split_menu", %{} = entry, _idx, opts),
    do: open_split_menu(editor, entry.key, opts)

  defp dispatch_surface_action(editor, sidebar, "open_split_menu", nil, idx, opts),
    do: open_split_menu(editor, resolved_selected_key(sidebar, idx), opts)

  defp dispatch_surface_action(editor, _sidebar, "open_split_vertical", %{} = entry, _idx, opts),
    do: open_in_split(editor, entry, :vertical, opts)

  defp dispatch_surface_action(editor, sidebar, "open_split_vertical", nil, _idx, opts),
    do: with_selected(editor, sidebar, opts, &open_in_split(&1, &2, :vertical, opts))

  defp dispatch_surface_action(
         editor,
         _sidebar,
         "open_split_horizontal",
         %{} = entry,
         _idx,
         opts
       ),
       do: open_in_split(editor, entry, :horizontal, opts)

  defp dispatch_surface_action(editor, sidebar, "open_split_horizontal", nil, _idx, opts),
    do: with_selected(editor, sidebar, opts, &open_in_split(&1, &2, :horizontal, opts))

  defp dispatch_surface_action(editor, _sidebar, "view_diff", %{} = entry, _idx, _opts) do
    if entry.state == :needs_you and is_pid(entry.pid) and entry.approval_offer > 0 do
      editor
      |> do_release([])
      |> TasksDrawerWorkflow.open_approval_diff(entry.pid, entry.approval_offer)
    else
      editor
    end
  end

  defp dispatch_surface_action(editor, _sidebar, "approve_once", %{} = entry, _idx, _opts),
    do: answer_approval(editor, entry, "y")

  defp dispatch_surface_action(editor, _sidebar, "approve_session", %{} = entry, _idx, _opts),
    do: answer_approval(editor, entry, "a")

  defp dispatch_surface_action(editor, _sidebar, "approve_turn", %{} = entry, _idx, _opts),
    do: answer_approval(editor, entry, "t")

  defp dispatch_surface_action(editor, _sidebar, "approve_rule", %{} = entry, _idx, _opts),
    do: answer_approval(editor, entry, "l")

  defp dispatch_surface_action(editor, _sidebar, "deny_once", %{} = entry, _idx, _opts),
    do: answer_approval(editor, entry, "n")

  defp dispatch_surface_action(editor, _sidebar, "open_session", %{} = entry, _idx, opts),
    do: commit_entry(editor, entry, opts)

  defp dispatch_surface_action(editor, _sidebar, "stop_session", %{} = entry, _idx, opts),
    do: ask_stop(editor, entry, opts)

  defp dispatch_surface_action(editor, _sidebar, "open_job_output", %{} = entry, _idx, _opts),
    do: open_job_output(editor, entry)

  defp dispatch_surface_action(editor, _sidebar, "stop_job", %{} = entry, _idx, _opts),
    do: stop_job(editor, entry)

  defp dispatch_surface_action(editor, _sidebar, "retry", %{} = entry, _idx, opts),
    do: retry_entry(editor, entry, opts)

  defp dispatch_surface_action(editor, _sidebar, _unknown, _entry, _idx, _opts), do: editor

  @spec visit_session_entry(EditorState.t(), SessionsSidebarBuilder.row_entry(), keyword()) ::
          EditorState.t()
  defp visit_session_entry(editor, entry, opts) do
    focus_chat? =
      not entry.cross_project? and entry.state == :needs_you and has_question?(editor, entry)

    case live_recall_session(editor, entry) do
      :stale ->
        NoticeWorkflow.publish(editor, "Session changed. Reopen Sessions.")

      session when is_pid(session) ->
        editor
        |> update(fn s ->
          s
          |> SessionsSidebar.select(entry.key)
          |> SessionsSidebar.clear_origin()
        end)
        |> open_entry(entry, focus_chat?, opts)
        |> DraftWorkflow.recover_recall_conflict(session, entry.session_id)

      nil ->
        editor
        |> update(fn s ->
          s
          |> SessionsSidebar.select(entry.key)
          |> SessionsSidebar.clear_origin()
        end)
        |> open_entry(entry, focus_chat?, opts)
    end
  end

  # ── Helpers ─────────────────────────────────────────────────────────────────

  @spec move(EditorState.t(), -1 | 1, keyword()) :: EditorState.t()
  defp move(editor, delta, opts) do
    sidebar = state(editor)
    idx = current_index(editor, opts)

    case idx.selectable_keys do
      [] ->
        editor

      keys ->
        current = resolved_selected_key(sidebar, idx)
        pos = Enum.find_index(keys, &(&1 == current)) || 0
        next_pos = min(max(pos + delta, 0), length(keys) - 1)
        next_key = Enum.at(keys, next_pos)

        editor
        |> update(fn s ->
          {s, _ids} = SessionsSidebar.assign_row_ids(s, Enum.map(idx.entries, & &1.key))
          SessionsSidebar.select(s, next_key)
        end)
        |> maybe_follow_peek_entry(Map.get(idx.by_key, next_key), opts)
        |> Layout.invalidate()
    end
  end

  @spec maybe_follow_peek(EditorState.t(), keyword()) :: EditorState.t()
  defp maybe_follow_peek(editor, opts) do
    sidebar = state(editor)
    idx = current_index(editor, opts)
    key = resolved_selected_key(sidebar, idx)
    maybe_follow_peek_entry(editor, key && Map.get(idx.by_key, key), opts)
  end

  @spec maybe_follow_peek_entry(
          EditorState.t(),
          SessionsSidebarBuilder.row_entry() | nil,
          keyword()
        ) :: EditorState.t()
  defp maybe_follow_peek_entry(editor, %{kind: :job}, _opts), do: editor
  defp maybe_follow_peek_entry(editor, %{} = entry, opts), do: peek_entry(editor, entry, opts)
  defp maybe_follow_peek_entry(editor, _entry, _opts), do: editor

  @spec cycle_scope(EditorState.t(), -1 | 1, keyword()) :: EditorState.t()
  defp cycle_scope(editor, delta, opts) do
    editor
    |> update(&SessionsSidebar.cycle_scope(&1, delta))
    |> sync_registry(opts)
  end

  @spec toggle_expand(EditorState.t(), SessionsSidebarBuilder.row_entry(), keyword()) ::
          EditorState.t()
  defp toggle_expand(editor, %{kind: :project_header, key: key}, opts),
    do: editor |> update(&SessionsSidebar.toggle_project(&1, key)) |> sync_registry(opts)

  defp toggle_expand(editor, %{kind: :section_header, key: key, detail: detail}, opts)
       when detail in ["collapsed", "expanded"],
       do:
         editor
         |> update(&SessionsSidebar.toggle_section(&1, key, detail == "collapsed"))
         |> sync_registry(opts)

  defp toggle_expand(editor, %{key: key, child_count: count} = entry, opts) when count > 0 do
    has_jobs? = Map.get(entry, :has_jobs?, false)
    has_subagents? = Map.get(entry, :has_subagents?, false)

    editor
    |> update(&toggle_parent_children(&1, key, has_jobs?, has_subagents?))
    |> sync_registry(opts)
  end

  defp toggle_expand(editor, _entry, _opts), do: editor

  @spec toggle_parent_children(SessionsSidebar.t(), String.t(), boolean(), boolean()) ::
          SessionsSidebar.t()
  defp toggle_parent_children(sidebar, key, true, false),
    do: SessionsSidebar.toggle_jobs(sidebar, key)

  defp toggle_parent_children(sidebar, key, true, true) do
    if MapSet.member?(sidebar.expanded_subagents, key) or
         not MapSet.member?(sidebar.collapsed_jobs, key) do
      sidebar |> collapse_subagents(key) |> collapse_jobs(key)
    else
      sidebar |> SessionsSidebar.expand_subagents(key) |> expand_jobs(key)
    end
  end

  defp toggle_parent_children(sidebar, key, false, _has_subagents?),
    do: SessionsSidebar.toggle_subagents(sidebar, key)

  @spec answer_approval(EditorState.t(), SessionsSidebarBuilder.row_entry(), String.t()) ::
          EditorState.t()
  defp answer_approval(
         editor,
         %{
           state: :needs_you,
           pid: pid,
           approval: %{approval: %{target: target, offer: %Offer{} = offer}}
         },
         key
       )
       when is_pid(pid) do
    case Offer.decision_for_key(offer, key) do
      nil -> editor
      decision -> TaskWorkflow.answer_presented(editor, pid, target, decision)
    end
  end

  defp answer_approval(editor, _entry, _key), do: editor

  @doc "Previews a session read-only in Chat without starting a live Session or leaving the sidebar."
  @spec peek_entry(EditorState.t(), SessionsSidebarBuilder.row_entry(), keyword()) ::
          EditorState.t()
  def peek_entry(editor, entry, opts \\ [])

  def peek_entry(editor, %{kind: kind}, _opts) when kind in [:project_header, :section_header],
    do: editor

  def peek_entry(editor, %{kind: :job} = entry, _opts), do: open_job_output(editor, entry)

  def peek_entry(editor, %{legacy_import?: true, session_id: id} = entry, _opts)
      when is_binary(id) do
    editor
    |> ensure_origin()
    |> install_ephemeral_peek(
      entry,
      id,
      [
        {:system, "Legacy saved session · press Enter to import into your active local session",
         :info}
      ]
    )
  end

  def peek_entry(
        editor,
        %{remote_unattached?: true, remote_server: server, session_id: id} = entry,
        _opts
      )
      when is_binary(server) and is_binary(id) do
    editor
    |> ensure_origin()
    |> install_ephemeral_peek(
      entry,
      "remote-peek:#{server}:#{id}",
      [
        {:system, "Remote session on #{server} · press Enter to attach", :info}
      ]
    )
  end

  def peek_entry(editor, %{session_id: nil}, _opts), do: editor

  def peek_entry(editor, %{session_id: id} = entry, opts) when is_binary(id) do
    editor = ensure_origin(editor)
    sidebar = state(editor)
    config_dir = Keyword.get(opts, :config_dir) || sidebar.config_dir

    case Conversations.fetch(editor, id) do
      {:ok, %Conversation{}} ->
        editor
        |> show_peeked_conversation(entry, id)

      :error ->
        peek_saved_session(editor, entry, id, config_dir)
    end
  end

  @spec ensure_origin(EditorState.t()) :: EditorState.t()
  defp ensure_origin(editor) do
    origin = capture_origin(editor)
    update(editor, &SessionsSidebar.capture_origin_if_missing(&1, origin))
  end

  @spec peek_saved_session(
          EditorState.t(),
          SessionsSidebarBuilder.row_entry(),
          String.t(),
          String.t() | nil
        ) :: EditorState.t()
  defp peek_saved_session(editor, entry, id, config_dir) do
    case SessionStore.load_preview(id, config_dir) do
      {:ok, :draft_only} ->
        install_ephemeral_peek(
          editor,
          entry,
          id,
          [{:system, "Unsent draft saved · press Enter to open", :info}]
        )

      {:ok, %{messages: messages}} when is_list(messages) ->
        shown =
          if messages == [],
            do: [{:system, "No messages yet · press Enter to open", :info}],
            else: messages

        install_ephemeral_peek(editor, entry, id, shown)

      {:error, _reason} ->
        editor
    end
  end

  @spec install_ephemeral_peek(
          EditorState.t(),
          SessionsSidebarBuilder.row_entry(),
          String.t(),
          [MingaAgent.Message.t()]
        ) :: EditorState.t()
  defp install_ephemeral_peek(editor, entry, id, messages) do
    transcript = Transcript.new(messages, DateTime.utc_now(), make_ref())
    {:snapshot, snapshot} = Transcript.since(transcript, :snapshot)

    ui =
      editor.interaction.options_server
      |> UIState.new()
      |> UIState.transition_chat(:unavailable)

    context = {nil, editor.appearance.theme.syntax, &AgentLifecycle.style_message/3}

    projection =
      TranscriptProjection.replace(
        ui.panel.transcript,
        snapshot.entries,
        snapshot.pinned_ids,
        snapshot.cursor,
        context,
        nil
      )

    panel = Panel.install_transcript(ui.panel, projection, :follow)
    ui = UIState.replace_panel(ui, panel)

    conversation =
      id
      |> Conversation.new(ui, entry.project_path)
      |> Conversation.set_read_only_peek(
        if(entry.cross_project?, do: entry.project || "", else: "")
      )

    editor
    |> Conversations.open(conversation)
    |> update(&SessionsSidebar.record_ephemeral_peek(&1, id))
    |> prune_ephemeral_peeks()
    |> show_peeked_conversation(entry, id)
  end

  @spec show_peeked_conversation(EditorState.t(), SessionsSidebarBuilder.row_entry(), String.t()) ::
          EditorState.t()
  defp show_peeked_conversation(editor, entry, id) do
    editor =
      if entry.cross_project? do
        editor
        |> update(fn sidebar ->
          sidebar
          |> SessionsSidebar.set_pending_review(nil)
          |> SessionsSidebar.set_peeking(entry.key, entry.project, id)
          |> SessionsSidebar.select(entry.key)
        end)
        |> Conversations.update(id, &Conversation.set_read_only_peek(&1, entry.project))
      else
        editor
        |> update(fn sidebar ->
          sidebar
          |> SessionsSidebar.set_pending_review(nil)
          |> SessionsSidebar.clear_peeked(id)
          |> SessionsSidebar.set_peeking(nil)
          |> SessionsSidebar.select(entry.key)
        end)
      end

    editor
    |> maybe_refresh_ephemeral_lru(id)
    |> ConversationWorkflow.open(id)
    |> update(fn sidebar ->
      sidebar
      |> SessionsSidebar.mark_previewed()
      |> SessionsSidebar.focus()
    end)
  end

  @spec maybe_refresh_ephemeral_lru(EditorState.t(), String.t()) :: EditorState.t()
  defp maybe_refresh_ephemeral_lru(editor, id) do
    if MapSet.member?(state(editor).ephemeral_peeks, id) do
      update(editor, &SessionsSidebar.record_ephemeral_peek(&1, id))
    else
      editor
    end
  end

  @doc "Visits the Sessions row selected by an editor-control client through action advice."
  @spec accept_session(EditorState.t(), SessionsSidebarBuilder.row_entry(), pos_integer() | nil) ::
          EditorState.t()
  def accept_session(editor, entry, offer) do
    context = %{origin: :control, item_id: entry.key}

    case active_replacement(editor) do
      %Sidebar.Entry{offer: ^offer} = provider ->
        context = Map.merge(context, %{offer: offer, row_id: entry.row_id})
        Sidebar.dispatch_action_for_entry(editor, provider, "visit", context)

      nil when is_nil(offer) ->
        Dispatch.run(editor, @slot, "visit", context, &commit_entry(&1, entry))

      _changed ->
        editor
    end
  end

  @doc "Commits a selected session entry: opens or restores it, handles legacy imports, and finishes quick-switch."
  @spec commit_entry(EditorState.t(), SessionsSidebarBuilder.row_entry(), keyword()) ::
          EditorState.t()
  def commit_entry(editor, entry, opts \\ [])

  def commit_entry(editor, %{kind: :job} = entry, _opts), do: open_job_output(editor, entry)

  def commit_entry(editor, %{legacy_import?: true, session_id: source}, opts)
      when is_binary(source) do
    case active_local_conversation(editor) do
      {id, session} ->
        ephemeral = state(editor).ephemeral_peeks

        editor
        |> close_ephemeral_peeks(ephemeral)
        |> update(&SessionsSidebar.clear_ephemeral_peeks/1)
        |> ConversationWorkflow.open(id)
        |> finish_after_commit(opts)
        |> SessionFollowUp.run(id, session, {:import, source})

      nil ->
        NoticeWorkflow.publish(editor, "Open a local session, then reopen Sessions.")
    end
  end

  def commit_entry(
        editor,
        %{
          remote_unattached?: true,
          remote_server: server,
          session_id: id,
          pid: remote_pid,
          remote_token: token
        } = entry,
        opts
      )
      when is_binary(server) and is_binary(id) and is_pid(remote_pid) and is_binary(token) do
    if is_nil(Map.get(entry, :destination)) or ConnectionManager.offered?(entry.destination) do
      ephemeral = state(editor).ephemeral_peeks

      editor
      |> close_ephemeral_peeks(ephemeral)
      |> update(&SessionsSidebar.clear_ephemeral_peeks/1)
      |> AgentCommands.connect_remote_session(server, id, remote_pid, token)
      |> finish_after_commit(opts)
    else
      NoticeWorkflow.publish(editor, "Refresh Sessions before connecting")
    end
  end

  def commit_entry(editor, %{remote_unattached?: true}, _),
    do: NoticeWorkflow.publish(editor, "Refresh Sessions before connecting")

  def commit_entry(editor, %{session_id: nil}, _opts), do: editor

  def commit_entry(editor, %{cross_project?: true, session_id: id} = entry, opts) do
    editor
    |> close_other_ephemeral_peeks(id)
    |> update(fn sidebar ->
      sidebar
      |> SessionsSidebar.drop_ephemeral_peek(id)
      |> SessionsSidebar.clear_origin()
    end)
    |> open_entry(entry, true, opts)
  end

  def commit_entry(editor, %{session_id: id} = entry, opts) when is_binary(id) do
    editor =
      editor
      |> close_other_ephemeral_peeks(id)
      |> update(fn sidebar ->
        sidebar
        |> SessionsSidebar.drop_ephemeral_peek(id)
        |> SessionsSidebar.set_pending_review(nil)
        |> SessionsSidebar.clear_peeked(id)
        |> SessionsSidebar.set_peeking(nil)
      end)
      |> Conversations.update(id, &Conversation.set_read_only_peek(&1, nil))

    case live_recall_session(editor, entry) do
      session when is_pid(session) ->
        editor
        |> AgentCommands.open_session(id)
        |> TasksDrawerWorkflow.release()
        |> DraftWorkflow.recover_recall_conflict(session, id)
        |> maybe_focus_question(entry)
        |> finish_after_commit(opts)

      :stale ->
        NoticeWorkflow.publish(editor, "Session changed. Reopen Sessions.")

      nil ->
        editor
        |> open_saved_or_live(id, opts)
        |> TasksDrawerWorkflow.release()
        |> maybe_focus_question(entry)
        |> finish_after_commit(opts)
    end
  end

  @spec open_saved_or_live(EditorState.t(), String.t(), keyword()) :: EditorState.t()
  defp open_saved_or_live(editor, id, opts) do
    config_dir = effective_config_dir(editor, opts)

    case {config_dir, Conversations.fetch(editor, id)} do
      {dir, :error} when is_binary(dir) ->
        ConversationRestore.schedule_reload(editor, id, session_store_dir: dir)

      {dir, {:ok, %Conversation{session: nil, ui: %{chat_lifecycle: :unavailable}}}}
      when is_binary(dir) ->
        ConversationRestore.schedule_reload(editor, id, session_store_dir: dir)

      _other ->
        AgentCommands.open_session(editor, id)
    end
  end

  @spec effective_config_dir(EditorState.t(), keyword()) :: String.t() | nil
  defp effective_config_dir(editor, opts) do
    Keyword.get(opts, :config_dir) || state(editor).config_dir
  end

  @spec live_recall_session(EditorState.t(), SessionsSidebarBuilder.row_entry()) ::
          pid() | :stale | nil
  defp live_recall_session(editor, %{session_id: id, pid: pid})
       when is_binary(id) and is_pid(pid) do
    case Conversations.fetch(editor, id) do
      {:ok, %Conversation{session: ^pid}} -> pid
      {:ok, %Conversation{session: other}} when is_pid(other) -> :stale
      _other -> nil
    end
  end

  defp live_recall_session(_editor, _entry), do: nil

  @spec active_local_conversation(EditorState.t()) :: {String.t(), pid()} | nil
  defp active_local_conversation(editor) do
    focused_local(editor, Conversations.focused_id(editor)) ||
      focused_local(editor, origin_conversation_id(editor))
  end

  @spec focused_local(EditorState.t(), String.t() | nil) :: {String.t(), pid()} | nil
  defp focused_local(editor, id) when is_binary(id) do
    case Conversations.fetch(editor, id) do
      {:ok, %Conversation{session: session, remote_session: nil}} when is_pid(session) ->
        {id, session}

      _other ->
        nil
    end
  end

  defp focused_local(_editor, _id), do: nil

  @spec origin_conversation_id(EditorState.t()) :: String.t() | nil
  defp origin_conversation_id(editor) do
    case state(editor).origin do
      %{conversation_id: id} when is_binary(id) -> id
      _other -> nil
    end
  end

  @spec finish_after_commit(EditorState.t(), keyword()) :: EditorState.t()
  defp finish_after_commit(editor, opts) do
    editor
    |> update(&SessionsSidebar.clear_origin/1)
    |> do_release(opts)
  end

  @spec prune_ephemeral_peeks(EditorState.t()) :: EditorState.t()
  defp prune_ephemeral_peeks(editor) do
    order = state(editor).ephemeral_order
    {_keep, to_drop} = Enum.split(order, @max_ephemeral_peeks)

    if to_drop == [] do
      editor
    else
      editor
      |> close_ephemeral_peeks(to_drop)
      |> update(fn sidebar ->
        Enum.reduce(to_drop, sidebar, &SessionsSidebar.drop_ephemeral_peek(&2, &1))
      end)
    end
  end

  @spec close_other_ephemeral_peeks(EditorState.t(), String.t()) :: EditorState.t()
  defp close_other_ephemeral_peeks(editor, keep_id) do
    ephemeral = state(editor).ephemeral_peeks

    to_close =
      ephemeral
      |> Enum.reject(&(&1 == keep_id))

    if to_close == [] do
      editor
    else
      editor
      |> close_ephemeral_peeks(to_close)
      |> update(fn sidebar ->
        Enum.reduce(to_close, sidebar, &SessionsSidebar.drop_ephemeral_peek(&2, &1))
      end)
    end
  end

  @spec close_ephemeral_peeks(EditorState.t(), Enumerable.t()) :: EditorState.t()
  defp close_ephemeral_peeks(editor, ids) do
    Enum.reduce(ids, editor, fn id, acc ->
      case Conversations.fetch(acc, id) do
        {:ok, %Conversation{session: nil}} ->
          acc
          |> MingaEditor.Agent.DraftWorkflow.flush_held_image_attaches(id, :not_ready)
          |> ConversationWorkflow.close_conversation(id)
          |> Conversations.close(id)

        _live_or_missing ->
          acc
      end
    end)
  end

  @spec capture_origin(EditorState.t()) :: SessionsSidebar.origin() | nil
  defp capture_origin(%EditorState{workspace: %{windows: windows}}) do
    active_window = Windows.active_struct(windows)
    content = active_window && active_window.content

    buffer =
      case content do
        {:buffer, buf} when is_pid(buf) -> buf
        _other -> nil
      end

    cursor = safe_cursor_checkpoint(buffer)
    visible_chat = visible_conversation_window(windows)
    visible_chat_id = visible_chat && elem(visible_chat, 1)

    {chat_window_id, chat_tree, chat_launched_from, chat_fills_editor?} =
      case visible_chat do
        {win_id, _id, launched_from, fills?} ->
          {win_id, windows.tree, launched_from, fills?}

        nil ->
          {nil, nil, nil, false}
      end

    %{
      window: windows.active,
      content: content,
      buffer: buffer,
      cursor: cursor,
      conversation_id: visible_chat_id,
      had_chat_window?: is_binary(visible_chat_id),
      chat_window_id: chat_window_id,
      chat_tree: chat_tree,
      chat_launched_from: chat_launched_from,
      chat_fills_editor?: chat_fills_editor?
    }
  end

  @spec visible_conversation_window(Windows.t()) ::
          {MingaEditor.Window.id(), String.t(), MingaEditor.Window.id() | nil, boolean()} | nil
  defp visible_conversation_window(%Windows{map: map}) do
    Enum.find_value(map, fn {win_id,
                             %Window{
                               content: content,
                               launched_from: launched_from,
                               fills_editor: fills?
                             }} ->
      case content do
        {:agent_chat, id} when is_binary(id) -> {win_id, id, launched_from, fills?}
        _other -> nil
      end
    end)
  end

  @spec safe_cursor_checkpoint(pid() | nil) :: Minga.Buffer.Cursor.checkpoint() | nil
  defp safe_cursor_checkpoint(nil), do: nil

  defp safe_cursor_checkpoint(buffer) when is_pid(buffer) do
    if Process.alive?(buffer), do: Buffer.cursor_checkpoint(buffer), else: nil
  catch
    :exit, _ -> nil
  end

  @spec restore_origin(EditorState.t(), SessionsSidebar.origin() | nil, keyword()) ::
          EditorState.t()
  defp restore_origin(editor, nil, _opts), do: editor

  defp restore_origin(editor, %{conversation_id: conv_id, had_chat_window?: true} = origin, opts)
       when is_binary(conv_id) do
    editor =
      if Map.has_key?(editor.conversations, conv_id) do
        editor
        |> ConversationWorkflow.open(conv_id)
        |> restore_chat_layout(conv_id, origin)
      else
        ConversationWorkflow.close_visible(editor)
      end

    if match?({:agent_chat, _}, origin.content) do
      editor
    else
      restore_origin_window(editor, origin, opts)
    end
  end

  defp restore_origin(editor, origin, opts) do
    editor
    |> ConversationWorkflow.close_visible()
    |> restore_origin_window(origin, opts)
  end

  @spec restore_chat_layout(EditorState.t(), String.t(), SessionsSidebar.origin()) ::
          EditorState.t()
  defp restore_chat_layout(editor, conv_id, origin) do
    case Windows.find_conversation(editor.workspace.windows, conv_id) do
      {win_id, win} ->
        windows = editor.workspace.windows

        tree =
          restore_chat_tree(
            windows.tree,
            Map.get(origin, :chat_tree),
            Map.get(origin, :chat_window_id),
            win_id
          )

        updated =
          windows
          |> Windows.set_tree(tree)
          |> restore_chat_launcher(win_id, win, Map.get(origin, :chat_launched_from))
          |> restore_chat_fill(win_id, Map.get(origin, :chat_fills_editor?, false))

        if updated == windows do
          editor
        else
          editor
          |> Map.update!(:workspace, &MingaEditor.Session.State.set_windows(&1, updated))
          |> Layout.fit_windows()
        end

      nil ->
        editor
    end
  end

  @spec restore_chat_tree(
          MingaEditor.WindowTree.t() | nil,
          MingaEditor.WindowTree.t() | nil,
          MingaEditor.Window.id() | nil,
          MingaEditor.Window.id()
        ) :: MingaEditor.WindowTree.t() | nil
  defp restore_chat_tree(nil, _origin_tree, _old_id, _new_id), do: nil
  defp restore_chat_tree(current_tree, nil, _old_id, _new_id), do: current_tree

  defp restore_chat_tree(current_tree, origin_tree, old_id, new_id) when is_integer(old_id) do
    remapped = remap_tree_leaf(origin_tree, old_id, new_id)

    if MapSet.equal?(
         MapSet.new(MingaEditor.WindowTree.leaves(remapped)),
         MapSet.new(MingaEditor.WindowTree.leaves(current_tree))
       ) do
      remapped
    else
      current_tree
    end
  end

  defp restore_chat_tree(current_tree, _origin_tree, _old_id, _new_id), do: current_tree

  @spec remap_tree_leaf(
          MingaEditor.WindowTree.t(),
          MingaEditor.Window.id(),
          MingaEditor.Window.id()
        ) :: MingaEditor.WindowTree.t()
  defp remap_tree_leaf({:leaf, old_id}, old_id, new_id), do: {:leaf, new_id}
  defp remap_tree_leaf({:leaf, other}, _old_id, _new_id), do: {:leaf, other}

  defp remap_tree_leaf({:split, dir, left, right, size}, old_id, new_id) do
    {:split, dir, remap_tree_leaf(left, old_id, new_id), remap_tree_leaf(right, old_id, new_id),
     size}
  end

  @spec restore_chat_launcher(
          Windows.t(),
          MingaEditor.Window.id(),
          Window.t(),
          MingaEditor.Window.id() | nil
        ) :: Windows.t()
  defp restore_chat_launcher(windows, win_id, win, launcher)
       when is_integer(launcher) and launcher > 0 do
    if Map.has_key?(windows.map, launcher) do
      Windows.replace_window(windows, win_id, Window.set_launched_from(win, launcher))
    else
      windows
    end
  end

  defp restore_chat_launcher(windows, _win_id, _win, _launcher), do: windows

  @spec restore_chat_fill(Windows.t(), MingaEditor.Window.id(), boolean()) :: Windows.t()
  defp restore_chat_fill(windows, win_id, true), do: Windows.fill_editor(windows, win_id)
  defp restore_chat_fill(windows, win_id, false), do: Windows.tile(windows, win_id)

  @spec restore_origin_window(EditorState.t(), SessionsSidebar.origin(), keyword()) ::
          EditorState.t()
  defp restore_origin_window(editor, %{window: window, buffer: buffer, cursor: cursor}, opts) do
    case WindowFocus.focus_result(editor, window) do
      {:ok, focused} ->
        if is_pid(buffer) and Process.alive?(buffer) and cursor != nil do
          Buffer.restore_cursor(buffer, cursor)

          focused
          |> BufferActivation.activate(
            Buffers.switch_to_pid(focused.workspace.buffers, buffer),
            Keyword.put(opts, :record_jump?, false)
          )
          |> WindowFocus.remember_active_cursor()
        else
          focused
        end

      {:error, _reason} ->
        editor
    end
  catch
    :exit, _ -> editor
  end

  @spec open_split_menu(EditorState.t(), String.t() | nil, keyword()) :: EditorState.t()
  defp open_split_menu(editor, nil, _opts),
    do: NoticeWorkflow.publish(editor, "Select a session to open it in a split.")

  defp open_split_menu(editor, target_key, opts) do
    idx = current_index(editor, opts)

    case Map.get(idx.by_key, target_key) do
      %{} = entry ->
        case validate_split_target(entry) do
          :ok ->
            choices = [
              {"Open in split", "v", "Open side by side", "", "", false,
               {:sessions_sidebar, :open_split_vertical}},
              {"Open in split", "s", "Open below", "", "", false,
               {:sessions_sidebar, :open_split_horizontal}}
            ]

            menu =
              ActMenu.new(
                entry.title,
                :neutral,
                nil,
                {:sessions_sidebar, entry.key, entry_meta(entry)},
                [],
                choices
              )

            ActMenuWorkflow.replace(editor, menu)

          {:error, message} ->
            NoticeWorkflow.publish(editor, message)
        end

      nil ->
        NoticeWorkflow.publish(editor, "Select a session to open it in a split.")
    end
  end

  @doc "Opens the given session in a vertical or horizontal split without replacing the original pane or creating a new conversation."
  @spec open_in_split(
          EditorState.t(),
          SessionsSidebarBuilder.row_entry(),
          MingaEditor.WindowTree.direction(),
          keyword()
        ) :: EditorState.t()
  def open_in_split(editor, entry, direction, opts \\ [])
      when direction in [:vertical, :horizontal] do
    case validate_split_target(entry) do
      :ok -> do_open_in_split(editor, entry, direction, opts)
      {:error, message} -> NoticeWorkflow.publish(editor, message)
    end
  end

  @spec validate_split_target(SessionsSidebarBuilder.row_entry()) :: :ok | {:error, String.t()}
  defp validate_split_target(entry) do
    cond do
      entry.kind not in [:session, :subagent] or is_nil(entry.session_id) ->
        {:error, "Select a session to open it in a split."}

      Map.get(entry, :remote_unattached?, false) ->
        {:error, "Attach this remote session before opening it in a split."}

      Map.get(entry, :legacy_import?, false) ->
        {:error, "Import this legacy session before opening it in a split."}

      true ->
        :ok
    end
  end

  @spec do_open_in_split(
          EditorState.t(),
          SessionsSidebarBuilder.row_entry(),
          MingaEditor.WindowTree.direction(),
          keyword()
        ) :: EditorState.t()
  defp do_open_in_split(editor, %{session_id: id} = entry, direction, opts)
       when is_binary(id) do
    case live_recall_session(editor, entry) do
      :stale ->
        NoticeWorkflow.publish(editor, "Session changed. Reopen Sessions.")

      _live_or_nil ->
        do_open_verified_split(editor, entry, id, direction, opts)
    end
  end

  @spec do_open_verified_split(
          EditorState.t(),
          SessionsSidebarBuilder.row_entry(),
          String.t(),
          MingaEditor.WindowTree.direction(),
          keyword()
        ) :: EditorState.t()
  defp do_open_verified_split(editor, entry, id, direction, opts) do
    sidebar = state(editor)
    origin = sidebar.origin

    prepared =
      if sidebar.previewed? and is_map(origin) do
        restore_origin(editor, origin, opts)
      else
        editor
      end

    case existing_chat_window(prepared.workspace.windows, id) do
      {:same, existing_win_id} ->
        case apply_existing_chat_split(prepared, existing_win_id, entry, id, direction, opts) do
          {:ok, next} ->
            next

          {:error, message} ->
            prepared
            |> cleanup_preview_for_refusal(sidebar, origin)
            |> NoticeWorkflow.publish(message)
        end

      {:other, _other_win_id} ->
        prepared
        |> cleanup_preview_for_refusal(sidebar, origin)
        |> NoticeWorkflow.publish(
          "Cannot open another chat in a split while a chat pane is already open."
        )

      :none ->
        mount_session_in_split(prepared, origin, entry, id, direction, opts)
    end
  end

  @spec apply_existing_chat_split(
          EditorState.t(),
          MingaEditor.Window.id(),
          SessionsSidebarBuilder.row_entry(),
          String.t(),
          MingaEditor.WindowTree.direction(),
          keyword()
        ) :: {:ok, EditorState.t()} | {:error, String.t()}
  defp apply_existing_chat_split(prepared, existing_win_id, entry, id, direction, opts) do
    case reorient_split(prepared.workspace.windows.tree, existing_win_id, direction) do
      :already_oriented ->
        tiled_windows = Windows.tile(prepared.workspace.windows, existing_win_id)

        next =
          prepared
          |> Map.update!(
            :workspace,
            &MingaEditor.Session.State.set_windows(&1, tiled_windows)
          )
          |> Layout.fit_windows()
          |> close_other_ephemeral_peeks(id)
          |> apply_split_peek_state(entry, id)
          |> focus_split_window(existing_win_id, entry, id, opts)

        {:ok, next}

      {:ok, new_tree} ->
        reoriented_windows =
          prepared.workspace.windows
          |> Windows.set_tree(new_tree)
          |> Windows.tile(existing_win_id)

        next =
          prepared
          |> Map.update!(
            :workspace,
            &MingaEditor.Session.State.set_windows(&1, reoriented_windows)
          )
          |> Layout.fit_windows()
          |> close_other_ephemeral_peeks(id)
          |> apply_split_peek_state(entry, id)
          |> focus_split_window(existing_win_id, entry, id, opts)

        {:ok, next}

      reason when reason in [:solo, :cannot_reorient] ->
        {:error, cannot_reorient_message(reason, direction)}
    end
  end

  @spec cleanup_preview_for_refusal(
          EditorState.t(),
          SessionsSidebar.t(),
          SessionsSidebar.origin() | nil
        ) :: EditorState.t()
  defp cleanup_preview_for_refusal(prepared, %{previewed?: true}, origin)
       when is_map(origin) do
    prepared
    |> close_other_ephemeral_peeks(origin.conversation_id)
    |> update(fn s ->
      s
      |> SessionsSidebar.set_peeking(nil)
      |> SessionsSidebar.clear_origin()
    end)
  end

  defp cleanup_preview_for_refusal(prepared, _sidebar, _origin), do: prepared

  @spec cannot_reorient_message(:solo | :cannot_reorient, MingaEditor.WindowTree.direction()) ::
          String.t()
  defp cannot_reorient_message(:solo, direction),
    do:
      "This session is already the only open pane. Open a file or close it first to open it #{orientation_label(direction)}."

  defp cannot_reorient_message(:cannot_reorient, direction),
    do:
      "This session is already open in another layout. Close it first to open it #{orientation_label(direction)}."

  @spec reorient_split(
          MingaEditor.WindowTree.t() | nil,
          MingaEditor.Window.id(),
          MingaEditor.WindowTree.direction()
        ) :: :already_oriented | {:ok, MingaEditor.WindowTree.t()} | :solo | :cannot_reorient
  defp reorient_split({:leaf, target_id}, target_id, _direction), do: :solo

  defp reorient_split({:split, _dir, _left, _right, _size} = tree, target_id, direction),
    do: do_reorient_split(tree, target_id, direction)

  defp reorient_split(_tree, _target_id, _direction), do: :cannot_reorient

  @spec do_reorient_split(
          MingaEditor.WindowTree.t(),
          MingaEditor.Window.id(),
          MingaEditor.WindowTree.direction()
        ) :: :already_oriented | {:ok, MingaEditor.WindowTree.t()} | :cannot_reorient
  defp do_reorient_split({:leaf, _id}, _target_id, _direction), do: :cannot_reorient

  defp do_reorient_split({:split, dir, {:leaf, a}, {:leaf, b}, _size}, target_id, direction)
       when a == target_id or b == target_id do
    if dir == direction do
      :already_oriented
    else
      {:ok, {:split, direction, {:leaf, a}, {:leaf, b}, 0}}
    end
  end

  defp do_reorient_split({:split, dir, left, right, size}, target_id, direction) do
    cond do
      MingaEditor.WindowTree.member?(left, target_id) ->
        left
        |> do_reorient_split(target_id, direction)
        |> wrap_reoriented(&{:split, dir, &1, right, size})

      MingaEditor.WindowTree.member?(right, target_id) ->
        right
        |> do_reorient_split(target_id, direction)
        |> wrap_reoriented(&{:split, dir, left, &1, size})

      true ->
        :cannot_reorient
    end
  end

  @spec wrap_reoriented(
          :already_oriented | {:ok, MingaEditor.WindowTree.t()} | :cannot_reorient,
          (MingaEditor.WindowTree.t() -> MingaEditor.WindowTree.t())
        ) :: :already_oriented | {:ok, MingaEditor.WindowTree.t()} | :cannot_reorient
  defp wrap_reoriented({:ok, subtree}, wrap), do: {:ok, wrap.(subtree)}
  defp wrap_reoriented(other, _wrap), do: other

  @spec orientation_label(MingaEditor.WindowTree.direction()) :: String.t()
  defp orientation_label(:vertical), do: "side by side"
  defp orientation_label(:horizontal), do: "below"

  @spec existing_chat_window(Windows.t(), String.t()) ::
          {:same, MingaEditor.Window.id()} | {:other, MingaEditor.Window.id()} | :none
  defp existing_chat_window(%Windows{map: map}, target_id) do
    Enum.reduce_while(map, :none, fn
      {win_id, %Window{content: {:agent_chat, ^target_id}}}, _acc ->
        {:halt, {:same, win_id}}

      {win_id, %Window{content: {:agent_chat, _other_id}}}, _acc ->
        {:cont, {:other, win_id}}

      _other, acc ->
        {:cont, acc}
    end)
  end

  @spec mount_session_in_split(
          EditorState.t(),
          SessionsSidebar.origin() | nil,
          SessionsSidebarBuilder.row_entry(),
          String.t(),
          MingaEditor.WindowTree.direction(),
          keyword()
        ) :: EditorState.t()
  defp mount_session_in_split(editor, origin, entry, id, direction, opts) do
    windows = editor.workspace.windows
    target_id = split_anchor_window(windows, origin)

    if is_integer(target_id) and windows.tree != nil do
      {new_id, next_windows} = Windows.allocate_id(windows)

      case MingaEditor.WindowTree.split(next_windows.tree, target_id, direction, new_id, :after) do
        {:ok, new_tree} ->
          viewport = editor.frontend.terminal_viewport
          new_window = Window.new_agent_chat(new_id, id, viewport, target_id)

          mounted_windows =
            next_windows
            |> Windows.set_tree(new_tree)
            |> Windows.add_window(new_window)

          editor
          |> close_other_ephemeral_peeks(id)
          |> apply_split_peek_state(entry, id)
          |> Map.update!(
            :workspace,
            &MingaEditor.Session.State.set_windows(&1, mounted_windows)
          )
          |> Layout.fit_windows()
          |> focus_split_window(new_id, entry, id, opts)

        :error ->
          NoticeWorkflow.publish(editor, "Could not open a split for this session.")
      end
    else
      NoticeWorkflow.publish(editor, "Could not open a split for this session.")
    end
  end

  @spec split_anchor_window(Windows.t(), SessionsSidebar.origin() | nil) ::
          MingaEditor.Window.id() | nil
  defp split_anchor_window(%Windows{} = windows, origin) do
    origin_win =
      with %{window: win_id} when is_integer(win_id) <- origin,
           {:ok, %Window{} = win} <- Windows.fetch(windows, win_id) do
        if Windows.ordinary?(win), do: win_id
      else
        _other -> nil
      end

    active_ordinary =
      case Windows.active_struct(windows) do
        %Window{id: win_id} = win -> if Windows.ordinary?(win), do: win_id
        nil -> nil
      end

    origin_win || active_ordinary || Windows.first_ordinary(windows)
  end

  @spec apply_split_peek_state(
          EditorState.t(),
          SessionsSidebarBuilder.row_entry(),
          String.t()
        ) :: EditorState.t()
  defp apply_split_peek_state(editor, %{cross_project?: true} = entry, id) do
    editor
    |> update(fn s ->
      s
      |> SessionsSidebar.drop_ephemeral_peek(id)
      |> SessionsSidebar.set_pending_review(nil)
      |> SessionsSidebar.set_peeking(entry.key, entry.project, id)
      |> SessionsSidebar.select(entry.key)
      |> SessionsSidebar.clear_origin()
    end)
    |> Conversations.update(id, &Conversation.set_read_only_peek(&1, entry.project))
    |> NoticeWorkflow.publish("Read-only peek · belongs to #{entry.project}")
  end

  defp apply_split_peek_state(editor, entry, id) do
    editor
    |> update(fn s ->
      s
      |> SessionsSidebar.drop_ephemeral_peek(id)
      |> SessionsSidebar.set_pending_review(nil)
      |> SessionsSidebar.clear_peeked(id)
      |> SessionsSidebar.set_peeking(nil)
      |> SessionsSidebar.select(entry.key)
      |> SessionsSidebar.clear_origin()
    end)
    |> Conversations.update(id, &Conversation.set_read_only_peek(&1, nil))
  end

  @spec focus_split_window(
          EditorState.t(),
          MingaEditor.Window.id(),
          SessionsSidebarBuilder.row_entry(),
          String.t(),
          keyword()
        ) :: EditorState.t()
  defp focus_split_window(editor, win_id, entry, id, opts) do
    focused =
      case WindowFocus.focus_result(editor, win_id) do
        {:ok, next} -> next
        {:error, _reason} -> editor
      end

    opened =
      case live_recall_session(focused, entry) do
        :stale ->
          focused

        session when is_pid(session) ->
          focused
          |> open_saved_or_live(id, opts)
          |> DraftWorkflow.recover_recall_conflict(session, id)

        nil ->
          open_saved_or_live(focused, id, opts)
      end

    opened
    |> TasksDrawerWorkflow.release()
    |> maybe_focus_question(entry)
    |> do_release(opts)
  end

  @spec open_entry(EditorState.t(), SessionsSidebarBuilder.row_entry(), boolean(), keyword()) ::
          EditorState.t()
  defp open_entry(editor, %{session_id: nil}, _focus_chat?, _opts), do: editor

  defp open_entry(editor, %{cross_project?: true, session_id: id} = entry, focus_chat?, opts) do
    # Cross-project peeks open read-only in Chat without switching the window's active project.
    editor =
      editor
      |> close_other_ephemeral_peeks(id)
      |> update(fn sidebar ->
        sidebar
        |> SessionsSidebar.drop_ephemeral_peek(id)
        |> SessionsSidebar.set_pending_review(nil)
        |> SessionsSidebar.set_peeking(entry.key, entry.project, id)
      end)
      |> open_saved_or_live(id, opts)
      |> Conversations.update(id, &Conversation.set_read_only_peek(&1, entry.project))
      |> NoticeWorkflow.publish("Read-only peek · belongs to #{entry.project}")

    if focus_chat? do
      do_release(editor, opts)
    else
      update(editor, &SessionsSidebar.select(&1, entry.key))
    end
  end

  defp open_entry(editor, %{session_id: id} = entry, focus_chat?, opts) do
    editor =
      editor
      |> close_other_ephemeral_peeks(id)
      |> update(fn sidebar ->
        sidebar
        |> SessionsSidebar.drop_ephemeral_peek(id)
        |> SessionsSidebar.set_pending_review(nil)
        |> SessionsSidebar.clear_peeked(id)
        |> SessionsSidebar.set_peeking(nil)
      end)
      |> open_saved_or_live(id, opts)
      |> Conversations.update(id, &Conversation.set_read_only_peek(&1, nil))

    if focus_chat? do
      editor
      |> do_release(opts)
      |> maybe_focus_question(entry)
    else
      update(editor, &SessionsSidebar.select(&1, entry.key))
    end
  end

  @spec review_entry(EditorState.t(), SessionsSidebarBuilder.row_entry(), keyword()) ::
          EditorState.t()
  defp review_entry(editor, %{session_id: id, cross_project?: true, project: project}, _opts)
       when is_binary(id) do
    editor
    |> update(&SessionsSidebar.set_pending_review(&1, nil))
    |> NoticeWorkflow.publish("Switch to #{project} to review its changes")
  end

  defp review_entry(editor, %{session_id: id, pid: pid} = entry, opts) when is_binary(id) do
    will_restore? = will_restore_session?(editor, id)
    focused = open_entry(editor, entry, true, opts)

    case focused.workspace.agent_ui.connection do
      %{target: %{session_id: ^id, session: session}} when is_nil(pid) or session == pid ->
        TaskReviewWorkflow.open(focused)

      _unavailable ->
        if will_restore? or
             match?(
               %MingaEditor.Agent.Arrival{conversation: ^id},
               focused.agent_connection.arrival
             ) do
          update(focused, &SessionsSidebar.set_pending_review(&1, id))
        else
          NoticeWorkflow.publish(focused, "That agent's review is not connected")
        end
    end
  end

  defp review_entry(editor, _entry, _opts) do
    editor
    |> update(&SessionsSidebar.set_pending_review(&1, nil))
    |> NoticeWorkflow.publish("That agent's review is not connected")
  end

  @doc "Opens a deferred Review changes request once the target session finishes attaching."
  @spec continue_pending_review(EditorState.t(), String.t()) :: EditorState.t()
  def continue_pending_review(%EditorState{} = editor, id) when is_binary(id) do
    if state(editor).pending_review_session_id == id do
      cond do
        match?(%{target: %{session_id: ^id}}, editor.workspace.agent_ui.connection) ->
          editor
          |> update(&SessionsSidebar.set_pending_review(&1, nil))
          |> TaskReviewWorkflow.open()

        match?(%MingaEditor.Agent.Arrival{conversation: ^id}, editor.agent_connection.arrival) ->
          editor

        true ->
          editor
          |> update(&SessionsSidebar.set_pending_review(&1, nil))
          |> NoticeWorkflow.publish("That agent's review is not connected")
      end
    else
      editor
    end
  end

  @doc "Clears a deferred Review changes request when attachment fails or times out."
  @spec fail_pending_review(EditorState.t(), String.t()) :: EditorState.t()
  def fail_pending_review(%EditorState{} = editor, id) when is_binary(id) do
    if state(editor).pending_review_session_id == id do
      editor
      |> update(&SessionsSidebar.set_pending_review(&1, nil))
      |> NoticeWorkflow.publish("That agent's review is not connected")
    else
      editor
    end
  end

  @spec will_restore_session?(EditorState.t(), String.t()) :: boolean()
  defp will_restore_session?(%EditorState{effect_scheduler: nil}, _id), do: false

  defp will_restore_session?(%EditorState{} = editor, id) do
    case Conversations.fetch(editor, id) do
      :error ->
        true

      {:ok, %{session: nil, ui: %{chat_lifecycle: :unavailable}}} ->
        true

      {:ok, %{remote_session: %{connection_status: status}}} when status != :connected ->
        true

      {:ok, _entry} ->
        false
    end
  end

  @spec maybe_focus_question(EditorState.t(), SessionsSidebarBuilder.row_entry()) ::
          EditorState.t()
  defp maybe_focus_question(editor, %{session_id: id, pid: pid}) when is_pid(pid) do
    has_question? =
      match?(
        %{question: {_, _}},
        Map.get(editor.agent_connection.tasks.entries, pid)
      )

    if has_question? and MingaEditor.State.Conversations.focused_id(editor) == id do
      AgentCommands.scope_unfocus_input(editor)
    else
      editor
    end
  end

  defp maybe_focus_question(editor, _entry), do: editor

  @spec switch_project_for_entry(
          EditorState.t(),
          SessionsSidebarBuilder.row_entry(),
          keyword()
        ) :: EditorState.t()
  defp switch_project_for_entry(
         editor,
         %{project: project, project_path: path, session_id: id},
         opts
       )
       when is_binary(path) and path != "" and is_binary(id) do
    with {:ok, %Root{} = root} <- Root.directory(path),
         {:ok, %WorkspaceSnapshot{root: installed_root}} <-
           Project.activate(editor.interaction.project_server, root) do
      matching_ids =
        editor.conversations
        |> Enum.filter(fn {_conv_id, %Conversation{project_root: conv_root}} ->
          canonical_root(conv_root) == installed_root.path
        end)
        |> Enum.map(&elem(&1, 0))

      editor =
        editor
        |> FileTreeFreshness.update_project_root(installed_root.path)
        |> update(&clear_peeked_ids(&1, [id | matching_ids]))

      editor =
        Enum.reduce(matching_ids, editor, fn conv_id, acc ->
          Conversations.update(acc, conv_id, &Conversation.set_read_only_peek(&1, nil))
        end)

      # Close any stale cross-project peek entry so reload attaches a fresh writable session
      # under the switched project instead of reusing a read-only SessionManager process.
      editor =
        case Conversations.fetch(editor, id) do
          {:ok, %Conversation{project_root: conv_root}}
          when conv_root != installed_root.path ->
            editor
            |> MingaEditor.Agent.DraftWorkflow.flush_held_image_attaches(id, :not_ready)
            |> Conversations.close(id)

          {:ok, _conv} ->
            Conversations.update(editor, id, &Conversation.set_read_only_peek(&1, nil))

          _other ->
            editor
        end

      restore_opts =
        maybe_put([], :session_store_dir, effective_config_dir(editor, opts))

      editor
      |> ConversationRestore.schedule_reload(id, restore_opts)
      |> do_release(opts)
    else
      {:error, _reason} ->
        NoticeWorkflow.publish(editor, "Could not switch to #{project}.")
    end
  end

  defp switch_project_for_entry(editor, %{project: project}, _opts) when is_binary(project),
    do: NoticeWorkflow.publish(editor, "Could not switch to #{project}.")

  defp switch_project_for_entry(editor, _entry, _opts), do: editor

  @spec clear_peeked_ids(SessionsSidebar.t(), [String.t()]) :: SessionsSidebar.t()
  defp clear_peeked_ids(sidebar, ids) do
    ids
    |> Enum.reduce(sidebar, &SessionsSidebar.clear_peeked(&2, &1))
    |> SessionsSidebar.set_peeking(nil)
  end

  @spec start_rename(EditorState.t(), SessionsSidebarBuilder.row_entry(), keyword()) ::
          EditorState.t()
  defp start_rename(editor, %{session_id: id} = entry, opts) when is_binary(id) do
    context =
      case live_organization_origin(editor, entry) do
        %{target: _} = origin -> origin
        nil -> {:saved, id, effective_config_dir(editor, opts)}
      end

    editor
    |> update(&SessionsSidebar.set_renaming(&1, entry.key))
    |> PromptUI.open(AgentSessionRename, context: context)
  end

  defp start_rename(editor, entry, _opts),
    do: NoticeWorkflow.publish(editor, "Open a saved local session to rename \"#{entry.title}\".")

  @spec toggle_archive_entry(EditorState.t(), SessionsSidebarBuilder.row_entry(), keyword()) ::
          EditorState.t()
  defp toggle_archive_entry(editor, %{kind: :subagent} = entry, opts),
    do: set_archived(editor, entry, false, opts)

  defp toggle_archive_entry(editor, entry, opts),
    do: set_archived(editor, entry, not entry.archived?, opts)

  @spec set_archived(EditorState.t(), SessionsSidebarBuilder.row_entry(), boolean(), keyword()) ::
          EditorState.t()
  defp set_archived(editor, %{kind: :subagent} = entry, _archived?, _opts) do
    verb = if Map.get(entry, :parent_archived?, false), do: "Restore", else: "Archive"
    NoticeWorkflow.publish(editor, "#{verb} the parent session instead.")
  end

  defp set_archived(editor, %{session_id: id} = entry, archived?, opts) when is_binary(id) do
    case live_organization_origin(editor, entry) do
      %{target: _} = origin ->
        editor
        |> SessionOrganization.start(origin, {:archive, archived?})
        |> sync_registry(opts)

      nil ->
        archive_saved_session(editor, id, archived?, opts)
    end
  end

  defp set_archived(editor, _entry, _archived?, _opts), do: editor

  @spec start_delete(EditorState.t(), SessionsSidebarBuilder.row_entry(), keyword()) ::
          EditorState.t()
  defp start_delete(editor, %{session_id: id} = entry, opts) when is_binary(id) do
    if Map.get(entry, :remote_unattached?, false) or remote_conversation?(editor, id, entry.pid) do
      NoticeWorkflow.publish(editor, "Remote conversations cannot be deleted from this editor.")
    else
      context = %{
        session_id: id,
        title: entry.title,
        pid: entry.pid,
        config_dir: effective_config_dir(editor, opts)
      }

      PromptUI.open(editor, AgentSessionDeleteConfirm,
        label: AgentSessionDeleteConfirm.label(entry.title),
        context: context
      )
    end
  end

  defp start_delete(editor, _entry, _opts),
    do: NoticeWorkflow.publish(editor, "Open a saved session to delete it.")

  @spec ask_stop(EditorState.t(), SessionsSidebarBuilder.row_entry(), keyword()) ::
          EditorState.t()
  defp ask_stop(editor, %{kind: :job} = entry, _opts), do: stop_job(editor, entry)

  defp ask_stop(editor, %{pid: pid, key: key, title: title} = entry, _opts) when is_pid(pid) do
    case Tasks.fetch(editor.agent_connection.tasks, pid) do
      {:ok, %Entry{stop_target: {_, _} = target} = task_entry} when node(pid) == node() ->
        if is_nil(entry.session_id) or entry.session_id == task_entry.task_id do
          PromptUI.open(editor, AgentSessionStopConfirm,
            kind: :confirm,
            label: AgentSessionStopConfirm.label(title),
            context: %{
              key: key,
              title: title,
              target: {:turn, pid, task_entry.task_id, target}
            }
          )
        else
          NoticeWorkflow.publish(editor, "That agent is no longer running")
        end

      {:ok, %Entry{parent: parent, spawn: %{child_id: child_id}} = task_entry}
      when is_pid(parent) and node(parent) == node() and is_binary(child_id) ->
        if Entry.state(task_entry) in [:working, :needs_you, :waiting] do
          PromptUI.open(editor, AgentSessionStopConfirm,
            kind: :confirm,
            label: AgentSessionStopConfirm.label(title),
            context: %{
              key: key,
              title: title,
              target: {:child, pid, parent, child_id}
            }
          )
        else
          NoticeWorkflow.publish(editor, "This agent is not running")
        end

      {:ok, %Entry{}} when node(pid) != node() ->
        NoticeWorkflow.publish(editor, "Stop a remote agent from its own view")

      _not_running ->
        NoticeWorkflow.publish(editor, "This agent is not running")
    end
  end

  defp ask_stop(editor, _entry, _opts),
    do: NoticeWorkflow.publish(editor, "This agent is not running")

  @doc "Stops the exact session turn or child subagent captured when the stop prompt opened."
  @spec confirm_stop(EditorState.t(), AgentSessionStopConfirm.context()) :: EditorState.t()
  def confirm_stop(%EditorState{} = editor, %{target: {:turn, pid, task_id, target}})
      when is_pid(pid) do
    case Tasks.fetch(editor.agent_connection.tasks, pid) do
      {:ok, %Entry{task_id: ^task_id, stop_target: ^target}} when node(pid) == node() ->
        stop_verified_turn(editor, pid, target)

      _stale_or_gone ->
        NoticeWorkflow.publish(editor, "That agent is no longer running")
    end
  end

  def confirm_stop(%EditorState{} = editor, %{target: {:child, pid, parent, child_id}})
      when is_pid(pid) and is_pid(parent) do
    case Tasks.fetch(editor.agent_connection.tasks, pid) do
      {:ok, %Entry{parent: ^parent, spawn: %{child_id: ^child_id}} = task_entry}
      when node(parent) == node() ->
        if Entry.state(task_entry) in [:working, :needs_you, :waiting] do
          stop_verified_child(editor, parent, child_id)
        else
          NoticeWorkflow.publish(editor, "That agent is no longer running")
        end

      _stale_or_gone ->
        NoticeWorkflow.publish(editor, "That agent is no longer running")
    end
  end

  def confirm_stop(%EditorState{} = editor, _context),
    do: NoticeWorkflow.publish(editor, "That agent is no longer running")

  @spec stop_verified_turn(EditorState.t(), pid(), {String.t(), String.t()}) :: EditorState.t()
  defp stop_verified_turn(editor, pid, target), do: TurnRequest.stop(editor, pid, target)

  @spec stop_verified_child(EditorState.t(), pid(), String.t()) :: EditorState.t()
  defp stop_verified_child(editor, parent, child_id) do
    TurnRequest.stop_child(editor, parent, child_id)
  end

  @spec retry_entry(EditorState.t(), SessionsSidebarBuilder.row_entry(), keyword()) ::
          EditorState.t()
  defp retry_entry(editor, %{pid: pid, session_id: id} = entry, opts)
       when is_pid(pid) and node(pid) == node() do
    case SessionFollowUp.retry_attached_task(editor, pid, id) do
      {:handled, retried} -> retried
      :unrelated -> retry_failed_conversation(editor, entry, opts)
    end
  end

  defp retry_entry(editor, entry, opts), do: retry_failed_conversation(editor, entry, opts)

  @spec retry_failed_conversation(
          EditorState.t(),
          SessionsSidebarBuilder.row_entry(),
          keyword()
        ) :: EditorState.t()
  defp retry_failed_conversation(editor, %{session_id: id}, opts) when is_binary(id) do
    case Conversations.fetch(editor, id) do
      {:ok, %Conversation{ui: %UIState{chat_lifecycle: {:failed, %StartFailure{}}} = ui}} ->
        if UIState.start_remedy(ui) == :retry do
          editor
          |> AgentCommands.open_session(id)
          |> do_release(opts)
          |> AgentSessionCommands.retry_start()
        else
          editor
        end

      _not_retryable ->
        editor
    end
  end

  defp retry_failed_conversation(editor, _entry, _opts), do: editor

  @doc """
  Deletes a saved conversation after confirmation.

  Rejects remote conversations before any local stop or disk deletion so a missing local record cannot falsely report success. For local conversations, stops any matching live local session first so it cannot write its transcript back to disk after removal, then deletes the transcript from `SessionStore`. Only removes the conversation and sidebar row on `:ok` so disk failures leave the row visible with an error notice.
  """
  @spec delete_session(EditorState.t(), AgentSessionDeleteConfirm.context()) :: EditorState.t()
  def delete_session(%EditorState{} = editor, %{session_id: id} = context) when is_binary(id) do
    entry_pid = Map.get(context, :pid)

    if remote_conversation?(editor, id, entry_pid) do
      NoticeWorkflow.publish(editor, "Remote conversations cannot be deleted from this editor.")
    else
      delete_local_session(editor, id, entry_pid, context)
    end
  end

  @spec delete_local_session(EditorState.t(), String.t(), pid() | nil, map()) :: EditorState.t()
  defp delete_local_session(editor, id, entry_pid, context) do
    config_dir = Map.get(context, :config_dir)
    refresh_opts = if is_binary(config_dir), do: [config_dir: config_dir], else: []
    live_pids = collect_live_session_pids(editor, id, entry_pid)

    case live_delete_origin(editor, id, live_pids) do
      %{target: target} ->
        case call_session_delete(target) do
          :ok ->
            editor
            |> detach_deleted_conversation(id, live_pids)
            |> refresh_after_session_change(refresh_opts)
            |> NoticeWorkflow.publish("Deleted conversation.")

          {:error, _reason} ->
            NoticeWorkflow.publish(editor, "Could not delete conversation.")
        end

      nil ->
        case SessionStore.delete(id, config_dir, []) do
          :ok ->
            stop_live_sessions(id, live_pids)

            editor
            |> detach_deleted_conversation(id, live_pids)
            |> refresh_after_session_change(refresh_opts)
            |> NoticeWorkflow.publish("Deleted conversation.")

          {:error, _reason} ->
            NoticeWorkflow.publish(editor, "Could not delete conversation.")
        end
    end
  end

  @spec live_delete_origin(EditorState.t(), String.t(), [pid()]) ::
          SessionOrganization.origin() | nil
  defp live_delete_origin(editor, id, live_pids) do
    Enum.find_value(live_pids, fn pid ->
      if node(pid) == node(), do: SessionOrganization.origin_for(editor, id, pid)
    end)
  end

  @spec call_session_delete(MingaAgent.Session.ConnectionTarget.t()) :: :ok | {:error, term()}
  defp call_session_delete(target) do
    Session.delete_conversation(target)
  catch
    :exit, _reason -> {:error, :stale_target}
  end

  @spec remote_conversation?(EditorState.t(), String.t() | nil, pid() | nil) :: boolean()
  defp remote_conversation?(editor, id, entry_pid) do
    remote_pid? = is_pid(entry_pid) and node(entry_pid) != node()

    remote_conv? =
      is_binary(id) and
        case Conversations.fetch(editor, id) do
          {:ok, %Conversation{remote_session: nil}} -> false
          {:ok, %Conversation{}} -> true
          :error -> false
        end

    remote_task? =
      is_binary(id) and
        (Tasks.remote_task?(editor.agent_connection.tasks, id) or
           Enum.any?(editor.agent_connection.tasks.entries, fn
             {_pid, %Entry{task_id: ^id, host: host}} -> is_binary(host) and host != ""
             _other -> false
           end))

    remote_pid? or remote_conv? or remote_task?
  end

  @spec collect_live_session_pids(EditorState.t(), String.t(), pid() | nil) :: [pid()]
  defp collect_live_session_pids(editor, id, entry_pid) do
    conv_pid =
      case Conversations.fetch(editor, id) do
        {:ok, %Conversation{session: pid}} when is_pid(pid) -> pid
        _other -> nil
      end

    [entry_pid, conv_pid]
    |> Enum.filter(&is_pid/1)
    |> Enum.uniq()
  end

  @spec stop_live_sessions(String.t(), [pid()]) :: :ok
  defp stop_live_sessions(id, live_pids) do
    Enum.each(live_pids, fn pid ->
      if node(pid) == node() do
        try do
          _ = SessionManager.stop_session_by_pid(pid)
        catch
          :exit, _reason -> :ok
        end
      end
    end)

    try do
      _ = SessionManager.stop_session(id)
    catch
      :exit, _reason -> :ok
    end

    :ok
  end

  @spec detach_deleted_conversation(EditorState.t(), String.t(), [pid()]) :: EditorState.t()
  defp detach_deleted_conversation(editor, id, live_pids) do
    editor =
      editor
      |> MingaEditor.Agent.DraftWorkflow.flush_held_image_attaches(id, :not_ready)
      |> ConversationWorkflow.close_conversation(id)
      |> Conversations.close(id)
      |> update(fn sidebar ->
        sidebar = SessionsSidebar.clear_peeked(sidebar, id)

        if sidebar.peeking_session_id == id,
          do: SessionsSidebar.set_peeking(sidebar, nil),
          else: sidebar
      end)

    Enum.reduce(live_pids, editor, &EditorState.forget_agent_task(&2, &1))
  end

  @spec refresh_replacement(EditorState.t(), atom()) :: EditorState.t()
  defp refresh_replacement(editor, origin) do
    case Sidebar.replacement(Sidebar.table_for(editor), @slot) do
      %Sidebar.Entry{visible?: true} = provider ->
        Sidebar.dispatch_action_for_entry(editor, provider, "refresh", %{origin: origin})

      _inactive ->
        editor
    end
  end

  @doc "Refreshes the visible Sessions sidebar row snapshot and offer after a rename or archive mutation."
  @spec refresh_after_session_change(EditorState.t(), keyword()) :: EditorState.t()
  def refresh_after_session_change(%EditorState{} = editor, opts \\ []) do
    editor
    |> update(&SessionsSidebar.set_renaming(&1, nil))
    |> refresh_after_conversation_change(opts)
  end

  @doc "Refreshes the visible Sessions sidebar row snapshot and offer after a conversation lifecycle change."
  @spec refresh_after_conversation_change(EditorState.t(), keyword()) :: EditorState.t()
  def refresh_after_conversation_change(%EditorState{} = editor, opts \\ []) do
    sidebar = state(editor)

    if sidebar.visible? do
      idx_opts =
        maybe_put(opts, :config_dir, Keyword.get(opts, :config_dir) || sidebar.config_dir)

      {editor, remote_sessions} = refresh_remote(editor, idx_opts)

      refresh_opts = Keyword.put(idx_opts, :remote_sessions, remote_sessions)
      {ver, bucket, idx} = current_snapshot_index(editor, refresh_opts)
      {offered_rows, offered_approvals} = offer_snapshot_from_index(idx)

      editor
      |> update(fn s ->
        s
        |> SessionsSidebar.set_remote_sessions_cache(remote_sessions)
        |> SessionsSidebar.publish_offer(offered_rows, offered_approvals, ver, bucket)
      end)
      |> sync_registry_only()
    else
      editor |> sync_registry_only() |> refresh_replacement(:conversations)
    end
  end

  @doc "Reconciles `SessionCatalog` against disk when running (or reads disk directly when stopped) and returns saved session metadata maps."
  @spec reconcile_saved_sessions(keyword()) :: [map()]
  def reconcile_saved_sessions(opts \\ []) do
    dir = Keyword.get(opts, :config_dir)

    dir
    |> SessionStore.list_recoverable()
    |> Enum.map(&SessionsSidebarBuilder.recoverable_to_meta/1)
  rescue
    _ -> []
  end

  defp refresh_remote(editor, opts) do
    case Keyword.fetch(opts, :remote_sessions) do
      {:ok, rows} ->
        {editor, rows}

      :error ->
        next = Discovery.refresh(editor)
        {next, Discovery.entries(next.remote)}
    end
  end

  @doc "Lists live sessions for standalone callers. Editor surfaces use the asynchronous Discovery projection."
  @spec load_remote_sessions(keyword()) :: [map()]
  def load_remote_sessions(opts \\ []) do
    Keyword.get_lazy(opts, :remote_sessions, fn ->
      for %{status: :connected} = row <- ConnectionManager.destinations(),
          {:ok, entries} <- [
            Minga.Distribution.Work.run(row, fn ->
              MingaEditor.Remote.SessionClient.list_sessions(row.node)
            end)
          ],
          ConnectionManager.offered?(row),
          entry <- entries do
        %{
          server_name: row.name,
          session_id: entry.session_id,
          pid: entry.pid,
          token: entry.token,
          details: entry.details
        }
      end
    end)
  end

  @spec archive_saved_session(EditorState.t(), String.t(), boolean(), keyword()) ::
          EditorState.t()
  defp archive_saved_session(editor, id, archived?, opts) do
    config_dir = effective_config_dir(editor, opts)

    case SessionStore.set_archived(id, archived?, config_dir, []) do
      :ok ->
        word = if archived?, do: "Archived", else: "Restored"
        editor |> refresh_after_session_change(opts) |> NoticeWorkflow.publish("#{word} session.")

      {:error, _reason} ->
        NoticeWorkflow.publish(editor, "Could not update session archive state.")
    end
  end

  @spec live_organization_origin(EditorState.t(), SessionsSidebarBuilder.row_entry()) ::
          SessionOrganization.origin() | nil
  defp live_organization_origin(editor, %{session_id: id, pid: pid})
       when is_binary(id) and is_pid(pid) and node(pid) == node() do
    SessionOrganization.origin_for(editor, id, pid)
  end

  defp live_organization_origin(_editor, _entry), do: nil

  @spec act_menu_choices(SessionsSidebarBuilder.row_entry(), atom(), EditorState.t() | nil) ::
          {[ActMenu.choice()], [ActMenu.choice()]}
  defp act_menu_choices(%{remote_unattached?: true}, action_tag, _editor) do
    {[{"This session", "↩", "Attach remote session", "", "", false, {action_tag, :open}}], []}
  end

  defp act_menu_choices(entry, action_tag, editor) do
    {lead_action, lead_label} =
      if entry.cross_project?, do: {:peek, "Peek read-only"}, else: {:open, "Open session"}

    lead = [{"This session", "↩", lead_label, "", "", false, {action_tag, lead_action}}]

    splits = [
      {"This session", "v", "Open side by side", "", "", false,
       {action_tag, :open_split_vertical}},
      {"This session", "s", "Open below", "", "", false, {action_tag, :open_split_horizontal}}
    ]

    cross =
      if entry.cross_project?,
        do: [
          {"This session", "p", "Switch to #{entry.project}", "p",
           "Opens project and continues session", false, {action_tag, :switch_project}}
        ],
        else: []

    review =
      if entry.unreviewed? and not entry.cross_project?,
        do: [{"This session", "R", "Review changes", "R", "", false, {action_tag, :review}}],
        else: []

    choices =
      splits ++
        cross ++
        review ++
        [{"This session", "r", "Rename", "r", "", false, {action_tag, :rename}}] ++
        archive_act_menu_choices(entry, action_tag) ++
        trailing_act_menu_choices(entry, action_tag, editor)

    {lead, choices}
  end

  @spec archive_act_menu_choices(SessionsSidebarBuilder.row_entry(), atom()) :: [ActMenu.choice()]
  defp archive_act_menu_choices(%{kind: :subagent}, _action_tag), do: []

  defp archive_act_menu_choices(%{archived?: true}, action_tag),
    do: [{"This session", "A", "Restore", "A", "", false, {action_tag, :restore}}]

  defp archive_act_menu_choices(_entry, action_tag),
    do: [{"This session", "A", "Archive", "A", "", false, {action_tag, :archive}}]

  @spec trailing_act_menu_choices(
          SessionsSidebarBuilder.row_entry(),
          atom(),
          EditorState.t() | nil
        ) :: [ActMenu.choice()]
  defp trailing_act_menu_choices(entry, action_tag, editor) do
    remote? =
      Map.get(entry, :remote?, false) or
        (not is_nil(editor) and remote_conversation?(editor, entry.session_id, entry.pid))

    if remote? do
      []
    else
      stop_choice =
        if stoppable_for_menu?(editor, entry),
          do: [
            {"This session", "x", "Stop", "x", "Stops the running turn", true,
             {action_tag, :stop}}
          ],
          else: []

      delete_choice = [
        {"This session", "D", "Delete…", "D", "Removes saved transcript", true,
         {action_tag, :delete}}
      ]

      stop_choice ++ delete_choice
    end
  end

  @spec stoppable_for_menu?(EditorState.t() | nil, SessionsSidebarBuilder.row_entry()) ::
          boolean()
  defp stoppable_for_menu?(%EditorState{} = editor, %{pid: pid}) when is_pid(pid) do
    case Tasks.fetch(editor.agent_connection.tasks, pid) do
      {:ok, %Entry{stop_target: {_, _}}} when node(pid) == node() ->
        true

      {:ok, %Entry{parent: parent, spawn: %{child_id: child_id}} = task_entry}
      when is_pid(parent) and node(parent) == node() and is_binary(child_id) ->
        Entry.state(task_entry) in [:working, :needs_you, :waiting]

      _not_stoppable ->
        false
    end
  end

  defp stoppable_for_menu?(_editor, entry), do: Map.get(entry, :stoppable?, false)

  @spec entry_meta(SessionsSidebarBuilder.row_entry()) :: map()
  defp entry_meta(entry) do
    Map.take(entry, [
      :kind,
      :title,
      :project,
      :project_path,
      :cross_project?,
      :archived?,
      :parent_archived?,
      :parent_key,
      :session_id,
      :pid,
      :legacy_import?,
      :remote_unattached?,
      :remote_server,
      :remote_token
    ])
  end

  @spec meta_to_entry(map(), String.t()) :: SessionsSidebarBuilder.row_entry()
  defp meta_to_entry(meta, key) do
    %{
      key: key,
      kind: Map.get(meta, :kind, :session),
      row_id: 1,
      title: Map.get(meta, :title, "Session"),
      project: Map.get(meta, :project, "minga"),
      project_path: Map.get(meta, :project_path),
      cross_project?: Map.get(meta, :cross_project?, false),
      read_only?: Map.get(meta, :cross_project?, false),
      archived?: Map.get(meta, :archived?, false),
      parent_archived?: Map.get(meta, :parent_archived?, false),
      legacy_import?: Map.get(meta, :legacy_import?, false),
      remote_unattached?: Map.get(meta, :remote_unattached?, false),
      remote_server: Map.get(meta, :remote_server),
      remote_token: Map.get(meta, :remote_token),
      state: :idle,
      session_id: Map.get(meta, :session_id),
      pid: Map.get(meta, :pid),
      approval: nil,
      approval_offer: 0,
      unreviewed?: Map.get(meta, :unreviewed?, false),
      child_count: 0,
      parent_key: Map.get(meta, :parent_key),
      depth: 0,
      subtitle: "",
      detail: "",
      meta: "",
      icon: "",
      bucket: :today,
      sort_at: 0
    }
  end

  @spec with_selected(
          EditorState.t(),
          SessionsSidebar.t(),
          keyword(),
          (EditorState.t(), SessionsSidebarBuilder.row_entry() -> EditorState.t())
        ) :: EditorState.t()
  defp with_selected(editor, sidebar, opts, fun) do
    idx = current_index(editor, opts)
    key = resolved_selected_key(sidebar, idx)

    case Map.get(idx.by_key, key) do
      nil -> editor
      entry -> fun.(editor, entry)
    end
  end

  @spec offer_minute_bucket(EditorState.t(), keyword()) :: non_neg_integer()
  defp offer_minute_bucket(editor, opts) do
    now = Keyword.get_lazy(opts, :now, fn -> TaskWorkflow.task_time(editor) end)
    max(div(now, 60_000), 0)
  end

  @spec current_index(EditorState.t(), keyword()) :: SessionsSidebarBuilder.index()
  defp current_index(editor, opts) do
    {_ver, _bucket, idx} = current_snapshot_index(editor, opts)
    idx
  end

  @spec current_snapshot_index(EditorState.t(), keyword()) ::
          {SessionCatalog.version() | nil | :unchanged, non_neg_integer(),
           SessionsSidebarBuilder.index()}
  defp current_snapshot_index(editor, opts) do
    {ver, bucket, now, saved, remote_sessions} = resolve_index_inputs(editor, opts)

    {ver, bucket,
     SessionsSidebarBuilder.index(editor, state(editor), now, saved, remote_sessions)}
  end

  @spec resolve_index_inputs(EditorState.t(), keyword()) ::
          {SessionCatalog.version() | nil | :unchanged, non_neg_integer(), integer(), [map()],
           [map()]}
  defp resolve_index_inputs(editor, opts) do
    sidebar = state(editor)
    config_dir = Keyword.get(opts, :config_dir) || sidebar.config_dir
    bucket = offer_minute_bucket(editor, opts)
    now = Keyword.get_lazy(opts, :now, fn -> bucket * 60_000 end)

    {ver, saved} =
      cond do
        Keyword.has_key?(opts, :saved_sessions) ->
          {:unchanged, Keyword.fetch!(opts, :saved_sessions)}

        SessionCatalog.running?() ->
          {v, recoverable} = SessionCatalog.recoverable_snapshot(config_dir)
          {v, Enum.map(recoverable, &SessionsSidebarBuilder.recoverable_to_meta/1)}

        is_list(sidebar.saved_sessions_cache) ->
          {:unchanged, sidebar.saved_sessions_cache}

        is_binary(config_dir) ->
          {:unchanged, reconcile_saved_sessions(config_dir: config_dir)}

        true ->
          {:unchanged, []}
      end

    remote_sessions =
      Keyword.get_lazy(opts, :remote_sessions, fn ->
        sidebar.remote_sessions_cache || []
      end)

    {ver, bucket, now, saved, remote_sessions}
  end

  @spec resolved_selected_key(SessionsSidebar.t(), SessionsSidebarBuilder.index()) ::
          String.t() | nil
  defp resolved_selected_key(sidebar, idx),
    do: SessionsSidebarBuilder.resolve_selected_key(sidebar.selected_key, idx)

  @spec preferred_open_key(SessionsSidebarBuilder.index()) :: String.t() | nil
  defp preferred_open_key(idx) do
    Enum.find_value(
      idx.entries,
      SessionsSidebarBuilder.resolve_selected_key(nil, idx),
      fn entry ->
        if entry.state == :needs_you, do: entry.key
      end
    )
  end

  @spec update(EditorState.t(), (SessionsSidebar.t() -> SessionsSidebar.t())) :: EditorState.t()
  defp update(
         %EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell} = runtime} =
           editor,
         fun
       ) do
    next_sidebar = fun.(TraditionalState.sessions_sidebar(shell))
    next_shell = TraditionalState.put_sessions_sidebar(shell, next_sidebar)
    %{editor | shell_runtime: Runtime.install_traditional_state(runtime, next_shell)}
  end

  defp update(editor, _fun), do: editor

  @spec sync_registry(EditorState.t(), keyword()) :: EditorState.t()
  defp sync_registry(%EditorState{} = editor, opts) do
    editor =
      if state(editor).visible? do
        {ver, bucket, idx} = current_snapshot_index(editor, opts)
        update(editor, &record_offer_from_index(&1, idx, ver, bucket))
      else
        editor
      end

    sync_registry_only(editor)
  end

  @spec sync_registry_only(EditorState.t()) :: EditorState.t()
  defp sync_registry_only(%EditorState{} = editor), do: editor

  # Check the inputs to grouping, not just the relative order of live tasks:
  # even one live row can cross a section or move past a saved row.
  @spec live_row_signature(Tasks.t()) :: {%{pid() => tuple()}, map()}
  @spec collapse_subagents(SessionsSidebar.t(), String.t()) :: SessionsSidebar.t()
  defp collapse_subagents(sidebar, key) do
    if MapSet.member?(sidebar.expanded_subagents, key),
      do: SessionsSidebar.toggle_subagents(sidebar, key),
      else: sidebar
  end

  @spec collapse_jobs(SessionsSidebar.t(), String.t()) :: SessionsSidebar.t()
  defp collapse_jobs(sidebar, key) do
    if MapSet.member?(sidebar.collapsed_jobs, key),
      do: sidebar,
      else: SessionsSidebar.toggle_jobs(sidebar, key)
  end

  @spec expand_jobs(SessionsSidebar.t(), String.t()) :: SessionsSidebar.t()
  defp expand_jobs(sidebar, key) do
    if MapSet.member?(sidebar.collapsed_jobs, key),
      do: SessionsSidebar.toggle_jobs(sidebar, key),
      else: sidebar
  end

  @spec stop_job(EditorState.t(), SessionsSidebarBuilder.row_entry()) :: EditorState.t()
  defp stop_job(
         editor,
         %{
           kind: :job,
           pid: pid,
           session_id: session_id,
           job_id: job_id,
           job_epoch: job_epoch,
           title: title
         } = entry
       )
       when is_pid(pid) and is_binary(session_id) and is_binary(job_id) and
              is_integer(job_epoch) and job_epoch > 0 do
    label = if Map.get(entry, :job_is_service?, false), do: "service #{title}", else: job_id

    if node(pid) != node() do
      NoticeWorkflow.publish(editor, "Stop a remote job from its own session.")
    else
      case Session.cancel_job(pid, session_id, job_id, job_epoch) do
        :ok ->
          NoticeWorkflow.publish(editor, "Stopped #{label}")

        {:error, :already_terminal} ->
          NoticeWorkflow.publish(editor, "#{String.capitalize(label)} already ended")

        {:error, reason} when reason in [:stale_session, :stale_job, :job_not_found] ->
          NoticeWorkflow.publish(editor, "#{String.capitalize(label)} is no longer running")
      end
    end
  catch
    :exit, _reason -> NoticeWorkflow.publish(editor, "That agent's session is not running")
  end

  defp stop_job(editor, _entry),
    do: NoticeWorkflow.publish(editor, "This job is no longer running")

  @spec open_job_output(EditorState.t(), SessionsSidebarBuilder.row_entry()) :: EditorState.t()
  defp open_job_output(
         editor,
         %{
           kind: :job,
           pid: pid,
           session_id: session_id,
           job_id: job_id,
           job_epoch: job_epoch,
           job_output_ref: %MingaAgent.Tool.Output.Reference{} = ref
         }
       )
       when is_pid(pid) and is_binary(session_id) and is_binary(job_id) and
              is_integer(job_epoch) and job_epoch > 0 do
    MingaEditor.UI.Picker.AgentRetainedOutputSource.open_job(
      editor,
      pid,
      session_id,
      job_id,
      job_epoch,
      ref
    )
  end

  defp open_job_output(
         editor,
         %{
           kind: :job,
           session_id: session_id,
           job_id: job_id,
           job_epoch: job_epoch,
           job_preview: preview
         }
       )
       when is_binary(preview) and preview != "" do
    buffer_name = job_preview_buffer_name(session_id, job_id, job_epoch)

    case find_job_output_buffer(editor, buffer_name) do
      buf_pid when is_pid(buf_pid) ->
        editor
        |> MingaEditor.Handlers.BufferRegistry.add_buffer(buf_pid, stay_in_conversation: true)
        |> NoticeWorkflow.publish("Showing preview for #{job_id}.")

      nil ->
        open_new_job_preview_buffer(editor, job_id, buffer_name, preview)
    end
  end

  defp open_job_output(editor, %{kind: :job, job_id: job_id}) do
    NoticeWorkflow.publish(editor, "No retained output available for #{job_id}.")
  end

  defp open_job_output(editor, _entry), do: editor

  @spec job_preview_buffer_name(String.t() | nil, String.t(), pos_integer() | nil) :: String.t()
  defp job_preview_buffer_name(session_id, job_id, job_epoch)
       when is_binary(session_id) and is_integer(job_epoch),
       do: "*job-output:#{session_id}:#{job_id}:#{job_epoch}*"

  defp job_preview_buffer_name(_session_id, job_id, job_epoch) when is_integer(job_epoch),
    do: "*job-output:#{job_id}:#{job_epoch}*"

  defp job_preview_buffer_name(_session_id, job_id, _job_epoch), do: "*job-output:#{job_id}*"

  @spec find_job_output_buffer(EditorState.t(), String.t()) :: pid() | nil
  defp find_job_output_buffer(editor, buffer_name) do
    Enum.find(editor.workspace.buffers.list, fn buf_pid ->
      Process.alive?(buf_pid) and
        safe_buffer_name(buf_pid) == buffer_name
    end)
  end

  @spec safe_buffer_name(pid()) :: String.t() | nil
  defp safe_buffer_name(buf_pid) do
    Minga.Buffer.buffer_name(buf_pid)
  catch
    :exit, _reason -> nil
  end

  @spec open_new_job_preview_buffer(EditorState.t(), String.t(), String.t(), String.t()) ::
          EditorState.t()
  defp open_new_job_preview_buffer(editor, job_id, buffer_name, preview) do
    case Minga.Buffer.start_link(
           content: preview,
           buffer_name: buffer_name,
           read_only: true
         ) do
      {:ok, buf_pid} ->
        editor
        |> MingaEditor.Handlers.BufferRegistry.add_buffer(buf_pid, stay_in_conversation: true)
        |> NoticeWorkflow.publish("Opened preview for #{job_id}.")

      {:error, _reason} ->
        NoticeWorkflow.publish(editor, "Could not open output for #{job_id}.")
    end
  end

  defp live_row_signature(%Tasks{entries: entries, starting: starting}) do
    rows =
      Map.new(entries, fn {pid, %Entry{} = entry} ->
        approval_offer =
          case entry.approval do
            %{offer: offer} when is_integer(offer) -> offer
            _other -> 0
          end

        jobs_sig =
          Enum.map(entry.jobs, fn job ->
            {job.id, job.epoch, job.status, job.readiness, job.output_ref != nil}
          end)

        {pid,
         {entry.task_id, entry.seq, entry.parent, Entry.goal?(entry), Entry.state(entry),
          Entry.outcome(entry), entry.check_failed?, jobs_sig, approval_offer, entry.changed_at,
          entry.last_message_at}}
      end)

    {rows, starting}
  end

  @spec record_offer_from_index(
          SessionsSidebar.t(),
          SessionsSidebarBuilder.index(),
          SessionCatalog.version() | nil | :unchanged,
          non_neg_integer() | nil | :unchanged
        ) :: SessionsSidebar.t()
  defp record_offer_from_index(%SessionsSidebar{} = sidebar, idx, catalog_version, bucket) do
    {offered_rows, offered_approvals} = offer_snapshot_from_index(idx)

    SessionsSidebar.record_offer(
      sidebar,
      offered_rows,
      offered_approvals,
      catalog_version,
      bucket
    )
  end

  @spec offer_snapshot_from_index(SessionsSidebarBuilder.index()) ::
          {%{pos_integer() => String.t()},
           %{pos_integer() => {pid(), MingaAgent.ToolApproval.Target.t(), non_neg_integer()}}}
  defp offer_snapshot_from_index(idx) do
    offered_rows = Map.new(idx.entries, fn entry -> {entry.row_id, entry.key} end)

    offered_approvals =
      for entry <- idx.entries,
          is_pid(entry.pid),
          %{approval: %{target: target}} <- [entry.approval],
          entry.approval_offer > 0,
          into: %{} do
        {entry.row_id, {entry.pid, target, entry.approval_offer}}
      end

    {offered_rows, offered_approvals}
  end

  @spec resolve_offered_entry(
          SessionsSidebar.t(),
          SessionsSidebarBuilder.index(),
          non_neg_integer()
        ) :: SessionsSidebarBuilder.row_entry() | nil
  defp resolve_offered_entry(_sidebar, _idx, 0), do: nil

  defp resolve_offered_entry(%SessionsSidebar{offered_rows: offered}, idx, row_id)
       when map_size(offered) > 0 do
    with key when is_binary(key) <- Map.get(offered, row_id),
         %{row_id: ^row_id} = entry <- Map.get(idx.by_key, key) do
      entry
    else
      _stale -> nil
    end
  end

  defp resolve_offered_entry(_sidebar, idx, row_id), do: Map.get(idx.by_id, row_id)

  @spec approval_action?(String.t()) :: boolean()
  defp approval_action?(action_id) do
    action_id in [
      "approve_once",
      "approve_session",
      "approve_turn",
      "approve_rule",
      "deny_once",
      "view_diff"
    ]
  end

  @spec offered_approval_matches?(
          SessionsSidebar.t(),
          non_neg_integer(),
          SessionsSidebarBuilder.row_entry() | nil
        ) :: boolean()
  defp offered_approval_matches?(
         %SessionsSidebar{offered_rows: offered_rows, offered_approvals: offered_approvals},
         row_id,
         %{pid: pid, approval: %{approval: %{target: target}}, approval_offer: approval_offer}
       )
       when is_pid(pid) and approval_offer > 0 do
    if map_size(offered_rows) > 0 do
      Map.get(offered_approvals, row_id) == {pid, target, approval_offer}
    else
      true
    end
  end

  defp offered_approval_matches?(_sidebar, _row_id, _entry), do: false

  @spec has_question?(EditorState.t(), SessionsSidebarBuilder.row_entry()) :: boolean()
  defp has_question?(editor, %{pid: pid}) when is_pid(pid) do
    match?(%{question: {_, _}}, Map.get(editor.agent_connection.tasks.entries, pid))
  end

  defp has_question?(_editor, _entry), do: false

  # The sidebar takes keys only in Normal/CUA state, so leave the composer, Insert, Replace, and Visual first.
  @spec leave_text_entry(EditorState.t()) :: EditorState.t()
  defp leave_text_entry(
         %EditorState{workspace: %{agent_ui: %{panel: %{input_focused: true}}}} = state
       ) do
    state
    |> MingaEditor.CompletionHandling.dismiss()
    |> AgentCommands.scope_unfocus_input()
  end

  defp leave_text_entry(%EditorState{workspace: %{editing: %{mode: mode}}} = state)
       when mode in [:insert, :replace, :visual] do
    state = MingaEditor.CompletionHandling.dismiss(state)

    %{
      state
      | workspace: MingaEditor.Session.State.transition_mode(state.workspace, :normal)
    }
  end

  defp leave_text_entry(state), do: MingaEditor.CompletionHandling.dismiss(state)

  @spec maybe_put(keyword(), atom(), term()) :: keyword()
  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, key, value), do: Keyword.put(opts, key, value)
end
