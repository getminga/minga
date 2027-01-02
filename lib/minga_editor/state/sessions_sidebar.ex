defmodule MingaEditor.State.SessionsSidebar do
  @moduledoc """
  Single-writer presentation state for the left Sessions sidebar.

  Owns visibility, focus, offer counter, scope tabs, project scope, filter query, cursor selection, stable logical-key to wire row-ID assignments, expanded subagents, collapsed project groups, pending inline rename key, pending key sequence prefix, read-only cross-project peek key, and notification arming deadline.
  """

  alias Minga.Keymap.Bindings

  @typedoc "Filter tab controlling which sessions appear in the sidebar."
  @type scope :: :all | :active | :archived

  @typedoc "Whether the sidebar lists only the active project or all projects."
  @type project_scope :: :current | :all

  @typedoc "Window and buffer/conversation location captured when opening the sidebar."
  @type origin :: %{
          :window => MingaEditor.Window.id(),
          :content => MingaEditor.Window.Content.t(),
          :buffer => pid() | nil,
          :cursor => Minga.Buffer.Cursor.checkpoint() | nil,
          :conversation_id => String.t() | nil,
          :had_chat_window? => boolean(),
          optional(:chat_window_id) => MingaEditor.Window.id() | nil,
          optional(:chat_tree) => MingaEditor.WindowTree.t() | nil,
          optional(:chat_launched_from) => MingaEditor.Window.id() | nil,
          optional(:chat_fills_editor?) => boolean()
        }

  @type t :: %__MODULE__{
          visible?: boolean(),
          focused?: boolean(),
          offer: non_neg_integer(),
          offer_seq: non_neg_integer(),
          catalog_version: MingaAgent.SessionCatalog.version() | nil,
          offer_minute_bucket: non_neg_integer() | nil,
          scope: scope(),
          project_scope: project_scope(),
          filter_open?: boolean(),
          filter_offer: non_neg_integer() | nil,
          query: String.t(),
          selected_key: String.t() | nil,
          previewed?: boolean(),
          origin: origin() | nil,
          ephemeral_peeks: MapSet.t(String.t()),
          ephemeral_order: [String.t()],
          saved_sessions_cache: [map()] | nil,
          remote_sessions_cache: [map()] | nil,
          config_dir: String.t() | nil,
          peeking_key: String.t() | nil,
          peeking_project: String.t() | nil,
          peeking_session_id: String.t() | nil,
          peeked_sessions: %{String.t() => %{key: String.t(), project: String.t() | nil}},
          row_ids: %{String.t() => pos_integer()},
          next_row_id: pos_integer(),
          offered_rows: %{pos_integer() => String.t()},
          offered_approvals: %{
            pos_integer() => {pid(), MingaAgent.ToolApproval.Target.t(), non_neg_integer()}
          },
          expanded_subagents: MapSet.t(String.t()),
          collapsed_jobs: MapSet.t(String.t()),
          collapsed_projects: MapSet.t(String.t()),
          section_overrides: %{String.t() => :expanded | :collapsed},
          renaming_key: String.t() | nil,
          pending_review_session_id: String.t() | nil,
          awaited_key: Bindings.node_t() | nil,
          armed_until_ms: integer() | nil,
          retry_countdown_timer: {reference(), reference()} | nil
        }

  defstruct visible?: false,
            focused?: false,
            offer: 0,
            offer_seq: 0,
            catalog_version: nil,
            offer_minute_bucket: nil,
            scope: :all,
            project_scope: :current,
            filter_open?: false,
            filter_offer: nil,
            query: "",
            selected_key: nil,
            previewed?: false,
            origin: nil,
            ephemeral_peeks: MapSet.new(),
            ephemeral_order: [],
            saved_sessions_cache: nil,
            remote_sessions_cache: nil,
            config_dir: nil,
            peeking_key: nil,
            peeking_project: nil,
            peeking_session_id: nil,
            peeked_sessions: %{},
            row_ids: %{},
            next_row_id: 1,
            offered_rows: %{},
            offered_approvals: %{},
            expanded_subagents: MapSet.new(),
            collapsed_jobs: MapSet.new(),
            collapsed_projects: MapSet.new(),
            section_overrides: %{},
            renaming_key: nil,
            pending_review_session_id: nil,
            awaited_key: nil,
            armed_until_ms: nil,
            retry_countdown_timer: nil

  @scopes [:all, :active, :archived]

  @doc "Opens and focuses the sidebar, advancing its offer identity."
  @spec open(t(), keyword()) :: t()
  def open(%__MODULE__{} = state, opts \\ []) do
    selected_key = Keyword.get(opts, :selected_key, state.selected_key)
    armed_until_ms = Keyword.get(opts, :armed_until_ms, state.armed_until_ms)
    offer = next_offer(state)

    origin =
      if Keyword.has_key?(opts, :origin), do: Keyword.get(opts, :origin), else: state.origin

    config_dir =
      if Keyword.has_key?(opts, :config_dir),
        do: Keyword.get(opts, :config_dir),
        else: state.config_dir

    saved_sessions_cache =
      if Keyword.has_key?(opts, :saved_sessions_cache),
        do: Keyword.get(opts, :saved_sessions_cache),
        else: state.saved_sessions_cache

    remote_sessions_cache =
      if Keyword.has_key?(opts, :remote_sessions_cache),
        do: Keyword.get(opts, :remote_sessions_cache),
        else: state.remote_sessions_cache

    previewed? = if state.visible?, do: state.previewed?, else: false

    %{
      state
      | visible?: true,
        focused?: true,
        offer: offer,
        offer_seq: offer,
        filter_offer: nil,
        selected_key: selected_key,
        origin: origin,
        config_dir: config_dir,
        saved_sessions_cache: saved_sessions_cache,
        remote_sessions_cache: remote_sessions_cache,
        previewed?: previewed?,
        pending_review_session_id: nil,
        awaited_key: nil,
        armed_until_ms: armed_until_ms
    }
  end

  @doc "Returns keyboard focus to the sidebar without closing it."
  @spec focus(t()) :: t()
  def focus(%__MODULE__{visible?: true} = state), do: %{state | focused?: true, awaited_key: nil}
  def focus(%__MODULE__{} = state), do: state

  @doc "Releases keyboard focus from the sidebar while leaving it visible."
  @spec release_focus(t()) :: t()
  def release_focus(%__MODULE__{filter_open?: true} = state) do
    {offer, offer_seq} = bump_if_visible(state)

    %{
      state
      | focused?: false,
        filter_open?: false,
        filter_offer: nil,
        awaited_key: nil,
        offer: offer,
        offer_seq: offer_seq
    }
  end

  def release_focus(%__MODULE__{} = state),
    do: %{state | focused?: false, filter_offer: nil, awaited_key: nil}

  @doc "Retires native input offers when another provider takes the sidebar surface."
  @spec withdraw_offer(t()) :: t()
  def withdraw_offer(%__MODULE__{} = state) do
    {offer, offer_seq} = bump_if_visible(state)
    %{state | offer: offer, offer_seq: offer_seq, filter_offer: nil}
  end

  @doc "Updates the cached saved-session metadata list while the sidebar is open."
  @spec set_saved_sessions_cache(t(), [map()] | nil) :: t()
  def set_saved_sessions_cache(%__MODULE__{} = state, cache)
      when is_list(cache) or is_nil(cache),
      do: %{state | saved_sessions_cache: cache}

  @doc "Updates the cached unattached remote-session listing while the sidebar is open."
  @spec set_remote_sessions_cache(t(), [map()] | nil) :: t()
  def set_remote_sessions_cache(%__MODULE__{} = state, cache)
      when is_list(cache) or is_nil(cache),
      do: %{state | remote_sessions_cache: cache}

  @doc "Marks that live preview changed the main pane since opening."
  @spec mark_previewed(t()) :: t()
  def mark_previewed(%__MODULE__{previewed?: true} = state), do: state
  def mark_previewed(%__MODULE__{} = state), do: %{state | previewed?: true}

  @doc "Clears the captured origin and previewed flag once a session is committed."
  @spec clear_origin(t()) :: t()
  def clear_origin(%__MODULE__{origin: nil, previewed?: false} = state), do: state
  def clear_origin(%__MODULE__{} = state), do: %{state | origin: nil, previewed?: false}

  @doc "Stores `origin` only when no origin is currently captured."
  @spec capture_origin_if_missing(t(), origin() | nil) :: t()
  def capture_origin_if_missing(%__MODULE__{origin: nil} = state, origin) when is_map(origin),
    do: %{state | origin: origin}

  def capture_origin_if_missing(%__MODULE__{} = state, _origin), do: state

  @doc "Tracks a read-only conversation entry created solely for previewing a saved session (most recent first)."
  @spec record_ephemeral_peek(t(), String.t()) :: t()
  def record_ephemeral_peek(%__MODULE__{ephemeral_peeks: set, ephemeral_order: order} = state, id)
      when is_binary(id) do
    next_order = [id | List.delete(order, id)]
    %{state | ephemeral_peeks: MapSet.put(set, id), ephemeral_order: next_order}
  end

  @doc "Removes an ephemeral peek ID once promoted or closed."
  @spec drop_ephemeral_peek(t(), String.t()) :: t()
  def drop_ephemeral_peek(%__MODULE__{ephemeral_peeks: set, ephemeral_order: order} = state, id)
      when is_binary(id) do
    %{state | ephemeral_peeks: MapSet.delete(set, id), ephemeral_order: List.delete(order, id)}
  end

  @doc "Clears all tracked ephemeral peek conversation IDs."
  @spec clear_ephemeral_peeks(t()) :: t()
  def clear_ephemeral_peeks(%__MODULE__{} = state),
    do: %{state | ephemeral_peeks: MapSet.new(), ephemeral_order: []}

  @doc "Hides and unfocuses the sidebar and resets its active wire offer to 0 without resetting the monotonic `offer_seq` counter."
  @spec close(t()) :: t()
  def close(%__MODULE__{} = state) do
    %{
      state
      | visible?: false,
        focused?: false,
        offer: 0,
        catalog_version: nil,
        filter_open?: false,
        filter_offer: nil,
        previewed?: false,
        origin: nil,
        ephemeral_peeks: MapSet.new(),
        ephemeral_order: [],
        saved_sessions_cache: nil,
        remote_sessions_cache: nil,
        config_dir: nil,
        renaming_key: nil,
        pending_review_session_id: nil,
        awaited_key: nil,
        armed_until_ms: nil,
        offered_rows: %{},
        offered_approvals: %{}
    }
  end

  @doc "Sets the scope tab (`:all`, `:active`, or `:archived`)."
  @spec set_scope(t(), scope()) :: t()
  def set_scope(%__MODULE__{scope: scope} = state, scope), do: state

  def set_scope(%__MODULE__{} = state, scope) when scope in @scopes do
    {offer, offer_seq} = bump_if_visible(state)
    %{state | scope: scope, filter_offer: nil, offer: offer, offer_seq: offer_seq}
  end

  @doc "Cycles the scope tab forward (`1`) or backward (`-1`)."
  @spec cycle_scope(t(), -1 | 1) :: t()
  def cycle_scope(%__MODULE__{scope: current} = state, delta) when delta in [-1, 1] do
    idx = Enum.find_index(@scopes, &(&1 == current)) || 0
    next = Enum.at(@scopes, Integer.mod(idx + delta, length(@scopes)))
    set_scope(state, next)
  end

  @doc "Toggles between current-project and all-projects scope."
  @spec toggle_project_scope(t()) :: t()
  def toggle_project_scope(%__MODULE__{project_scope: :current} = state) do
    {offer, offer_seq} = bump_if_visible(state)
    %{state | project_scope: :all, filter_offer: nil, offer: offer, offer_seq: offer_seq}
  end

  def toggle_project_scope(%__MODULE__{project_scope: :all} = state) do
    {offer, offer_seq} = bump_if_visible(state)
    %{state | project_scope: :current, filter_offer: nil, offer: offer, offer_seq: offer_seq}
  end

  @doc "Sets whether the inline filter query field is shown."
  @spec set_filter_open(t(), boolean()) :: t()
  def set_filter_open(%__MODULE__{filter_open?: open?} = state, open?), do: state

  def set_filter_open(%__MODULE__{} = state, true) do
    {next, offer_seq} = bump_if_visible(state)

    %{
      state
      | filter_open?: true,
        filter_offer: if(next > 0, do: next, else: nil),
        offer: next,
        offer_seq: offer_seq
    }
  end

  def set_filter_open(%__MODULE__{} = state, false) do
    {offer, offer_seq} = bump_if_visible(state)
    %{state | filter_open?: false, filter_offer: nil, offer: offer, offer_seq: offer_seq}
  end

  @doc "Updates the live filter query string, retaining the accepted edit's offer for rapid exits."
  @spec set_query(t(), String.t(), non_neg_integer() | nil) :: t()
  def set_query(state, query, source_offer \\ nil)

  def set_query(%__MODULE__{query: query} = state, query, source_offer) do
    if is_integer(source_offer) and source_offer > 0 do
      %{state | filter_offer: source_offer}
    else
      state
    end
  end

  def set_query(%__MODULE__{} = state, query, source_offer) when is_binary(query) do
    filter_offer =
      if is_integer(source_offer) and source_offer > 0 do
        source_offer
      else
        state.filter_offer || if(state.visible? and state.offer > 0, do: state.offer, else: nil)
      end

    {offer, offer_seq} = bump_if_visible(state)
    %{state | query: query, filter_offer: filter_offer, offer: offer, offer_seq: offer_seq}
  end

  @doc "Clears the filter query and closes the filter bar."
  @spec clear_filter(t()) :: t()
  def clear_filter(%__MODULE__{} = state) do
    {offer, offer_seq} = bump_if_visible(state)

    %{
      state
      | filter_open?: false,
        filter_offer: nil,
        query: "",
        offer: offer,
        offer_seq: offer_seq
    }
  end

  @doc "Moves cursor selection to a logical row key."
  @spec select(t(), String.t() | nil) :: t()
  def select(%__MODULE__{selected_key: key} = state, key), do: state

  def select(%__MODULE__{} = state, key) when is_binary(key) or is_nil(key),
    do: %{state | selected_key: key}

  @doc "Records which session key is currently being peeked (read-only cross-project indicator)."
  @spec set_peeking(t(), String.t() | nil, String.t() | nil, String.t() | nil) :: t()
  def set_peeking(state, key, project \\ nil, session_id \\ nil)

  def set_peeking(%__MODULE__{} = state, nil, _project, _session_id),
    do: %{state | peeking_key: nil, peeking_project: nil, peeking_session_id: nil}

  def set_peeking(%__MODULE__{} = state, key, project, session_id)
      when is_binary(key) and (is_binary(project) or is_nil(project)) and
             (is_binary(session_id) or is_nil(session_id)) do
    peeked_entry = %{key: key, project: project}

    if state.peeking_key == key and state.peeking_project == project and
         state.peeking_session_id == session_id and
         (is_nil(session_id) or Map.get(state.peeked_sessions, session_id) == peeked_entry) do
      state
    else
      peeked =
        if is_binary(session_id),
          do: Map.put(state.peeked_sessions, session_id, peeked_entry),
          else: state.peeked_sessions

      %{
        state
        | peeking_key: key,
          peeking_project: project,
          peeking_session_id: session_id,
          peeked_sessions: peeked
      }
    end
  end

  @doc "Clears read-only peek tracking for `session_id` (e.g. after switching projects or opening same-project)."
  @spec clear_peeked(t(), String.t()) :: t()
  def clear_peeked(%__MODULE__{} = state, session_id) when is_binary(session_id) do
    next = %{state | peeked_sessions: Map.delete(state.peeked_sessions, session_id)}
    if next.peeking_session_id == session_id, do: set_peeking(next, nil), else: next
  end

  @doc "Sets whether the sidebar lists only the active project or all projects."
  @spec set_project_scope(t(), project_scope()) :: t()
  def set_project_scope(%__MODULE__{project_scope: scope} = state, scope), do: state

  def set_project_scope(%__MODULE__{} = state, scope) when scope in [:current, :all] do
    {offer, offer_seq} = bump_if_visible(state)
    %{state | project_scope: scope, filter_offer: nil, offer: offer, offer_seq: offer_seq}
  end

  @doc "Ensures a parent session's subagents are expanded."
  @spec expand_subagents(t(), String.t()) :: t()
  def expand_subagents(%__MODULE__{expanded_subagents: set} = state, parent_key)
      when is_binary(parent_key) do
    if MapSet.member?(set, parent_key) do
      state
    else
      {offer, offer_seq} = bump_if_visible(state)

      %{
        state
        | expanded_subagents: MapSet.put(set, parent_key),
          offer: offer,
          offer_seq: offer_seq
      }
    end
  end

  @doc "Ensures a project group header is expanded."
  @spec expand_project(t(), String.t()) :: t()
  def expand_project(%__MODULE__{collapsed_projects: set} = state, project_key)
      when is_binary(project_key) do
    if MapSet.member?(set, project_key) do
      {offer, offer_seq} = bump_if_visible(state)

      %{
        state
        | collapsed_projects: MapSet.delete(set, project_key),
          offer: offer,
          offer_seq: offer_seq
      }
    else
      state
    end
  end

  @doc "Returns a copy with all project groups expanded (for probe indexing without losing state)."
  @spec expand_all_projects(t()) :: t()
  def expand_all_projects(%__MODULE__{} = state),
    do: %{state | collapsed_projects: MapSet.new()}

  @doc "Ensures a time-bucket section header is expanded."
  @spec expand_section(t(), String.t()) :: t()
  def expand_section(%__MODULE__{section_overrides: overrides} = state, section_key)
      when is_binary(section_key) do
    if Map.get(overrides, section_key) == :expanded do
      state
    else
      {offer, offer_seq} = bump_if_visible(state)

      %{
        state
        | section_overrides: Map.put(overrides, section_key, :expanded),
          offer: offer,
          offer_seq: offer_seq
      }
    end
  end

  @doc "Toggles expanded state for a parent session's subagents."
  @spec toggle_subagents(t(), String.t()) :: t()
  def toggle_subagents(%__MODULE__{expanded_subagents: set} = state, parent_key)
      when is_binary(parent_key) do
    next =
      if MapSet.member?(set, parent_key),
        do: MapSet.delete(set, parent_key),
        else: MapSet.put(set, parent_key)

    {offer, offer_seq} = bump_if_visible(state)
    %{state | expanded_subagents: next, offer: offer, offer_seq: offer_seq}
  end

  @doc "Toggles collapsed state for a parent session's background job rows."
  @spec toggle_jobs(t(), String.t()) :: t()
  def toggle_jobs(%__MODULE__{collapsed_jobs: set} = state, parent_key)
      when is_binary(parent_key) do
    next =
      if MapSet.member?(set, parent_key),
        do: MapSet.delete(set, parent_key),
        else: MapSet.put(set, parent_key)

    {offer, offer_seq} = bump_if_visible(state)
    %{state | collapsed_jobs: next, offer: offer, offer_seq: offer_seq}
  end

  @doc "Toggles collapsed state for a project group header."
  @spec toggle_project(t(), String.t()) :: t()
  def toggle_project(%__MODULE__{collapsed_projects: set} = state, project_key)
      when is_binary(project_key) do
    next =
      if MapSet.member?(set, project_key),
        do: MapSet.delete(set, project_key),
        else: MapSet.put(set, project_key)

    {offer, offer_seq} = bump_if_visible(state)
    %{state | collapsed_projects: next, offer: offer, offer_seq: offer_seq}
  end

  @doc "Sets the user's explicit expand/collapse override for a time-bucket section header."
  @spec toggle_section(t(), String.t(), boolean()) :: t()
  def toggle_section(%__MODULE__{section_overrides: overrides} = state, section_key, collapsed?)
      when is_binary(section_key) and is_boolean(collapsed?) do
    override = if collapsed?, do: :expanded, else: :collapsed
    {offer, offer_seq} = bump_if_visible(state)

    %{
      state
      | section_overrides: Map.put(overrides, section_key, override),
        offer: offer,
        offer_seq: offer_seq
    }
  end

  @doc "Sets the row key currently awaiting rename input, or nil."
  @spec set_renaming(t(), String.t() | nil) :: t()
  def set_renaming(%__MODULE__{} = state, key) when is_binary(key) or is_nil(key),
    do: %{state | renaming_key: key}

  @doc "Records or clears a saved session ID awaiting async attachment before opening Review."
  @spec set_pending_review(t(), String.t() | nil) :: t()
  def set_pending_review(%__MODULE__{pending_review_session_id: id} = state, id), do: state

  def set_pending_review(%__MODULE__{} = state, id) when is_binary(id) or is_nil(id),
    do: %{state | pending_review_session_id: id}

  @doc "Stores or clears a pending multi-key sequence prefix."
  @spec await_key(t(), Bindings.node_t() | nil) :: t()
  def await_key(%__MODULE__{} = state, node), do: %{state | awaited_key: node}

  @doc "Returns true when notification arming suppresses bare single-letter actions."
  @spec armed?(t(), integer()) :: boolean()
  def armed?(%__MODULE__{armed_until_ms: nil}, _now_ms), do: false
  def armed?(%__MODULE__{armed_until_ms: deadline}, now_ms), do: now_ms < deadline

  @doc "Assigns stable ascending non-zero numeric row IDs to a list of logical keys."
  @spec assign_row_ids(t(), [String.t()]) :: {t(), %{String.t() => pos_integer()}}
  def assign_row_ids(%__MODULE__{} = state, keys) when is_list(keys) do
    {row_ids, next_id} =
      Enum.reduce(keys, {state.row_ids, state.next_row_id}, fn key, {acc, next} ->
        if Map.has_key?(acc, key) do
          {acc, next}
        else
          {Map.put(acc, key, next), next + 1}
        end
      end)

    {%{state | row_ids: row_ids, next_row_id: next_id}, row_ids}
  end

  @doc "Records the exact row-key, approval-target, optional `catalog_version`, and optional `offer_minute_bucket` snapshot bound to the current offer."
  @spec record_offer(
          t(),
          %{pos_integer() => String.t()},
          %{pos_integer() => {pid(), MingaAgent.ToolApproval.Target.t(), non_neg_integer()}},
          MingaAgent.SessionCatalog.version() | nil | :unchanged,
          non_neg_integer() | nil | :unchanged
        ) :: t()
  def record_offer(
        state,
        offered_rows,
        offered_approvals,
        catalog_version \\ :unchanged,
        offer_minute_bucket \\ :unchanged
      )

  def record_offer(
        %__MODULE__{} = state,
        offered_rows,
        offered_approvals,
        catalog_version,
        offer_minute_bucket
      )
      when is_map(offered_rows) and is_map(offered_approvals) do
    next_version =
      if catalog_version == :unchanged, do: state.catalog_version, else: catalog_version

    next_bucket =
      if offer_minute_bucket == :unchanged,
        do: state.offer_minute_bucket,
        else: offer_minute_bucket

    %{
      state
      | offered_rows: offered_rows,
        offered_approvals: offered_approvals,
        catalog_version: next_version,
        offer_minute_bucket: next_bucket
    }
  end

  @doc "Updates the offered row/approval snapshot (and optional `catalog_version` and `offer_minute_bucket`) and bumps the monotonic offer when rows or approvals change."
  @spec publish_offer(
          t(),
          %{pos_integer() => String.t()},
          %{pos_integer() => {pid(), MingaAgent.ToolApproval.Target.t(), non_neg_integer()}},
          MingaAgent.SessionCatalog.version() | nil | :unchanged,
          non_neg_integer() | nil | :unchanged
        ) :: t()
  def publish_offer(
        state,
        offered_rows,
        offered_approvals,
        catalog_version \\ :unchanged,
        offer_minute_bucket \\ :unchanged
      )

  def publish_offer(
        %__MODULE__{} = state,
        offered_rows,
        offered_approvals,
        catalog_version,
        offer_minute_bucket
      )
      when is_map(offered_rows) and is_map(offered_approvals) do
    next_version =
      if catalog_version == :unchanged, do: state.catalog_version, else: catalog_version

    next_bucket =
      if offer_minute_bucket == :unchanged,
        do: state.offer_minute_bucket,
        else: offer_minute_bucket

    if state.offered_rows == offered_rows and state.offered_approvals == offered_approvals do
      %{state | catalog_version: next_version, offer_minute_bucket: next_bucket}
    else
      {offer, offer_seq} = bump_if_visible(state)

      %{
        state
        | offer: offer,
          offer_seq: offer_seq,
          offered_rows: offered_rows,
          offered_approvals: offered_approvals,
          catalog_version: next_version,
          offer_minute_bucket: next_bucket
      }
    end
  end

  @doc "Stores or clears the correlated 1-second retry countdown timer."
  @spec set_retry_countdown_timer(t(), {reference(), reference()} | nil) :: t()
  def set_retry_countdown_timer(%__MODULE__{} = state, timer),
    do: %{state | retry_countdown_timer: timer}

  @spec next_offer(t()) :: pos_integer()
  defp next_offer(%__MODULE__{offer: current, offer_seq: seq}) do
    floor = max(current, seq) + 1
    max(floor, System.unique_integer([:positive, :monotonic]))
  end

  @spec bump_if_visible(t()) :: {non_neg_integer(), non_neg_integer()}
  defp bump_if_visible(%__MODULE__{visible?: true} = state) do
    next = next_offer(state)
    {next, next}
  end

  defp bump_if_visible(%__MODULE__{offer: offer, offer_seq: seq}), do: {offer, seq}
end
