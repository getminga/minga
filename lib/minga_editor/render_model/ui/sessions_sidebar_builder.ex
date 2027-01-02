defmodule MingaEditor.RenderModel.UI.SessionsSidebarBuilder do
  @moduledoc """
  Pure semantic projection of live, saved, and remote sessions into the generic `StructuredList` sidebar surface (`surface_id: :extension_sidebar`, `instance_id: StructuredList.extension_sidebar_instance_id("sessions")`, `placement: :sidebar`).

  Both `SessionsSidebarWorkflow` and frame rendering call `index/2` / `build_for_editor/2` so row order, numeric row IDs, and logical keys never drift.
  """

  import Bitwise, only: [bor: 2]

  alias Minga.RenderModel.UI.EmptyList
  alias Minga.RenderModel.UI.StructuredList
  alias Minga.RenderModel.UI.StructuredList.{Banner, Control, Row}
  alias MingaAgent.Session.JobLedger.Record, as: JobRecord
  alias MingaAgent.SessionCatalog
  alias MingaAgent.ToolApproval.{Offer, Preview}
  alias MingaAgent.WorkingFolder

  alias MingaEditor.Agent.{
    EditTimeline,
    PendingApproval,
    SessionFollowUp,
    StartFailure,
    TaskWorkflow,
    Tasks,
    UIState,
    WorkspaceStatus
  }

  alias MingaEditor.Agent.Tasks.{Entry, Starting}
  alias MingaEditor.RenderModel.UI.TasksDrawerBuilder
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.{Conversation, Conversations, SessionsSidebar}

  @sidebar_id "sessions"
  @instance_id StructuredList.extension_sidebar_instance_id(@sidebar_id)

  @typedoc "Logical row metadata shared between builder projection and workflow dispatch."
  @type entry_kind :: :session | :subagent | :job | :project_header | :section_header
  @type state_kind ::
          :needs_you
          | :working
          | :failed
          | :verification_failed
          | :stopped
          | :waiting
          | :blocked
          | :interrupted
          | :unknown
          | :needs_review
          | :done
          | :idle

  @type row_entry :: %{
          required(:key) => String.t(),
          required(:kind) => entry_kind(),
          required(:row_id) => pos_integer(),
          required(:title) => String.t(),
          required(:project) => String.t(),
          required(:project_path) => String.t() | nil,
          required(:cross_project?) => boolean(),
          required(:read_only?) => boolean(),
          required(:archived?) => boolean(),
          optional(:parent_archived?) => boolean(),
          optional(:legacy_import?) => boolean(),
          optional(:draft_only?) => boolean(),
          optional(:remote_unattached?) => boolean(),
          optional(:remote_list_state) => state_kind(),
          optional(:remote_server) => String.t() | nil,
          optional(:remote_token) => String.t() | nil,
          optional(:destination) => Minga.Distribution.ConnectionManager.destination() | nil,
          optional(:search_text) => String.t(),
          optional(:expanded_detail) => String.t(),
          optional(:stoppable?) => boolean(),
          optional(:retryable?) => boolean(),
          optional(:failed_start?) => boolean(),
          optional(:job_id) => String.t(),
          optional(:job_epoch) => pos_integer(),
          optional(:job_output_ref) => MingaAgent.Tool.Output.Reference.t() | nil,
          optional(:job_preview) => String.t() | nil,
          optional(:job_running?) => boolean(),
          optional(:job_is_service?) => boolean(),
          optional(:job_readiness) => JobRecord.readiness(),
          optional(:has_jobs?) => boolean(),
          optional(:has_subagents?) => boolean(),
          required(:state) => state_kind(),
          required(:session_id) => String.t() | nil,
          required(:pid) => pid() | nil,
          required(:approval) => PendingApproval.t() | nil,
          required(:approval_offer) => non_neg_integer(),
          required(:unreviewed?) => boolean(),
          required(:child_count) => non_neg_integer(),
          required(:parent_key) => String.t() | nil,
          required(:depth) => non_neg_integer(),
          required(:subtitle) => String.t(),
          required(:detail) => String.t(),
          required(:meta) => String.t(),
          required(:icon) => String.t(),
          required(:bucket) => :attention | :today | :yesterday | :earlier,
          required(:sort_at) => integer()
        }

  @type index :: %{
          entries: [row_entry()],
          sessions: [row_entry()],
          by_key: %{String.t() => row_entry()},
          by_id: %{pos_integer() => row_entry()},
          selectable_keys: [String.t()],
          active_count: non_neg_integer(),
          needs_you_count: non_neg_integer(),
          failed_count: non_neg_integer(),
          working_count: non_neg_integer()
        }

  @doc "Returns the deterministic FNV-1a instance ID for the Sessions sidebar."
  @spec instance_id() :: pos_integer()
  def instance_id, do: @instance_id

  @doc "Builds the Sessions sidebar `StructuredList` from a compact `FrameIntent` slice, enforcing `SessionCatalog` version pinning on cache misses."
  @spec build_from_slice(map(), keyword()) :: StructuredList.t()
  def build_from_slice(%{visible?: false}, _opts), do: hidden()

  def build_from_slice(
        %{
          visible?: true,
          sidebar: %SessionsSidebar{} = sidebar,
          focused?: focused?,
          project_root: project_root,
          last_conversation: last_conversation,
          tasks: tasks,
          conversations: conversations,
          minute_bucket: minute_bucket,
          catalog_version: expected_ver
        } = slice,
        opts
      ) do
    {ver, saved} =
      if Keyword.has_key?(opts, :saved_sessions) do
        {expected_ver, Keyword.fetch!(opts, :saved_sessions)}
      else
        {v, recoverable} =
          SessionCatalog.recoverable_snapshot(
            sidebar.config_dir || Keyword.get(opts, :config_dir),
            Keyword.take(opts, [:table])
          )

        {v, Enum.map(recoverable, &recoverable_to_meta/1)}
      end

    if expected_ver != nil and ver != expected_ver do
      raise MingaEditor.Renderer.StaleIntentError,
        surface: :sessions_sidebar,
        intent_version: expected_ver,
        ets_version: ver
    end

    remote_sessions =
      Keyword.get_lazy(opts, :remote_sessions, fn ->
        sidebar.remote_sessions_cache || []
      end)

    now = minute_bucket * 60_000

    reason_now =
      case Map.get(slice, :second_bucket) do
        sec when is_integer(sec) -> sec * 1_000
        _other -> now
      end

    retryable_starts = Map.get(slice, :retryable_starts, MapSet.new())

    synthetic_state = %EditorState{
      workspace: %MingaEditor.Session.State{
        file_tree: %MingaEditor.State.FileTree{project_root: project_root}
      },
      interaction: %MingaEditor.State.Interaction{project_server: nil},
      agent_connection: %MingaEditor.State.AgentConnection{tasks: tasks},
      conversations: conversations,
      last_conversation: last_conversation
    }

    synthetic_state
    |> build(sidebar, focused?, %{
      now: now,
      reason_now: reason_now,
      saved: saved,
      remote: remote_sessions,
      bind?: true,
      retryable_starts: retryable_starts
    })
    |> Map.put(:dep_key, Map.get(slice, :dep_key))
  end

  @doc "Computes the compact dependency key for `SessionsSidebar` from a `FrameIntent` slice."
  @spec slice_dep_key(map()) :: term()
  def slice_dep_key(
        %{
          sidebar: %SessionsSidebar{} = sidebar,
          focused?: focused?,
          project_root: project_root,
          last_conversation: last_conversation,
          tasks_sig: tasks_sig,
          conversations_sig: conversations_sig,
          minute_bucket: minute_bucket,
          catalog_version: catalog_version
        } = slice
      ) do
    {
      :sessions_sidebar,
      sidebar.visible?,
      focused?,
      sidebar.offer,
      catalog_version,
      minute_bucket,
      Map.get(slice, :second_bucket),
      project_root,
      last_conversation,
      sidebar.scope,
      sidebar.project_scope,
      sidebar.filter_open?,
      sidebar.query,
      sidebar.selected_key,
      sidebar.peeking_key,
      sidebar.peeked_sessions,
      sidebar.expanded_subagents,
      sidebar.collapsed_jobs,
      sidebar.collapsed_projects,
      sidebar.section_overrides,
      sidebar.config_dir,
      sidebar.remote_sessions_cache,
      Map.get(slice, :retryable_starts),
      tasks_sig,
      conversations_sig
    }
  end

  @doc "Builds the Sessions sidebar `StructuredList` from full editor state."
  @spec build_for_editor(EditorState.t(), boolean(), keyword()) :: StructuredList.t()
  def build_for_editor(state, focused?, opts \\ [])

  def build_for_editor(
        %EditorState{shell_runtime: %Runtime{state: %TraditionalState{} = shell}} = state,
        focused?,
        opts
      ) do
    sidebar = TraditionalState.sessions_sidebar(shell)

    if sidebar.visible? do
      saved =
        Keyword.get_lazy(opts, :saved_sessions, fn -> resolve_saved_sessions(sidebar, opts) end)

      remote_sessions =
        Keyword.get_lazy(opts, :remote_sessions, fn ->
          sidebar.remote_sessions_cache || []
        end)

      now = Keyword.get_lazy(opts, :now, fn -> TaskWorkflow.task_time(state) end)
      retryable_starts = SessionFollowUp.retryable_attached_tasks(state)

      build(state, sidebar, focused?, %{
        now: now,
        reason_now: now,
        saved: saved,
        remote: remote_sessions,
        bind?: false,
        retryable_starts: retryable_starts
      })
    else
      hidden()
    end
  end

  def build_for_editor(%EditorState{}, _focused?, _opts), do: hidden()

  @spec resolve_saved_sessions(SessionsSidebar.t(), keyword()) :: [map()]
  defp resolve_saved_sessions(sidebar, opts) do
    saved_opts = maybe_put_config_dir(opts, sidebar.config_dir)

    if SessionCatalog.running?() do
      load_saved_sessions(saved_opts)
    else
      sidebar.saved_sessions_cache || []
    end
  end

  @doc "Returns the hidden `StructuredList` model for the Sessions sidebar."
  @spec hidden() :: StructuredList.t()
  def hidden do
    %StructuredList{
      surface_id: :extension_sidebar,
      instance_id: @instance_id,
      placement: :sidebar,
      offer: 0,
      focused?: false
    }
  end

  @doc "Builds the logical row index and wire ID map for workflow actions and rendering."
  @spec index(EditorState.t(), SessionsSidebar.t(), integer(), [map()], [map()]) :: index()
  def index(
        %EditorState{} = state,
        %SessionsSidebar{} = sidebar,
        now,
        saved_sessions,
        remote_sessions \\ []
      )
      when is_integer(now) do
    do_index(state, sidebar, now, now, saved_sessions, remote_sessions, MapSet.new())
  end

  @spec do_index(
          EditorState.t(),
          SessionsSidebar.t(),
          integer(),
          integer(),
          [map()],
          [map()],
          MapSet.t({pid(), String.t()})
        ) :: index()
  defp do_index(
         %EditorState{} = state,
         %SessionsSidebar{} = sidebar,
         now,
         reason_now,
         saved_sessions,
         remote_sessions,
         retryable_starts
       ) do
    project_root = current_project_root(state)
    project_name = project_basename(project_root)

    saved_by_id =
      Map.new(saved_sessions, fn meta -> {Map.get(meta, :id), meta} end)

    live_entries =
      collect_live_entries(
        state,
        project_root,
        project_name,
        now,
        reason_now,
        saved_by_id,
        retryable_starts
      )

    live_session_ids =
      live_entries |> Enum.map(& &1.session_id) |> Enum.reject(&is_nil/1) |> MapSet.new()

    remote_entries =
      remote_sessions
      |> Enum.reject(
        &(Map.has_key?(&1, :status) or MapSet.member?(live_session_ids, Map.get(&1, :session_id)))
      )
      |> Enum.map(&remote_to_entry(&1, now))

    saved_entries =
      saved_sessions
      |> Enum.reject(&MapSet.member?(live_session_ids, Map.get(&1, :id)))
      |> Enum.map(&saved_to_entry(&1, project_root, project_name, now))

    all_sessions = live_entries ++ remote_entries ++ saved_entries
    countable_sessions = Enum.reject(all_sessions, &(&1.kind == :job))
    needs_you_count = Enum.count(countable_sessions, &(&1.state == :needs_you))

    failed_count =
      Enum.count(
        countable_sessions,
        &(&1.state in [:failed, :verification_failed] and not archived_visibility?(&1))
      )

    working_count =
      Enum.count(countable_sessions, &(&1.state == :working and not archived_visibility?(&1)))

    active_count = Enum.count(countable_sessions, &active_entry?/1)

    filtered =
      all_sessions
      |> filter_project(sidebar.project_scope, project_name)
      |> filter_scope(sidebar.scope)
      |> filter_query(sidebar.query)

    {entries_without_ids, _} =
      build_grouped_entries(filtered, state, sidebar, project_name, now)

    # Wire contract (`docs/protocol_schema.toml`, `gui_structured_list`) requires strictly
    # ascending non-zero row IDs. Logical `key` / `selected_key` holds stable identity across
    # re-sorts, filter changes, and project-group toggles.
    entries =
      entries_without_ids
      |> Enum.with_index(1)
      |> Enum.map(fn {entry, row_id} ->
        Map.put(entry, :row_id, row_id)
      end)

    filtering? = String.trim(sidebar.query) != ""

    selectable_keys =
      entries
      |> Enum.reject(fn entry ->
        (entry.kind == :project_header and filtering?) or
          (entry.kind == :section_header and
             (filtering? or entry.detail not in ["collapsed", "expanded"]))
      end)
      |> Enum.map(& &1.key)

    %{
      entries: entries,
      sessions: all_sessions,
      by_key: Map.new(entries, &{&1.key, &1}),
      by_id: Map.new(entries, &{&1.row_id, &1}),
      selectable_keys: selectable_keys,
      active_count: active_count,
      needs_you_count: needs_you_count,
      failed_count: failed_count,
      working_count: working_count
    }
  end

  @doc "Counts active `Needs you` rows across live sessions for the sidebar badge."
  @spec needs_you_count(EditorState.t()) :: non_neg_integer()
  def needs_you_count(%EditorState{} = state), do: WorkspaceStatus.needs_you_count(state)

  @typep build_opts :: %{
           now: integer(),
           reason_now: integer(),
           saved: [map()],
           remote: [map()],
           bind?: boolean(),
           retryable_starts: MapSet.t({pid(), String.t()})
         }

  @spec build(EditorState.t(), SessionsSidebar.t(), boolean(), build_opts()) ::
          StructuredList.t()
  defp build(state, sidebar, focused?, opts) do
    project_root = current_project_root(state)

    idx =
      do_index(
        state,
        sidebar,
        opts.now,
        opts.reason_now,
        opts.saved,
        opts.remote,
        opts.retryable_starts
      )

    selected_key = resolve_selected_key(sidebar.selected_key, idx)
    selected_entry = selected_key && Map.get(idx.by_key, selected_key)
    selected_id = row_id_for(idx, selected_key)
    current_id = current_row_id(state, idx)

    status =
      cond do
        idx.needs_you_count > 0 -> :waiting
        idx.working_count > 0 -> :working
        true -> :ready
      end

    {title, subtitle} = header_titles(sidebar.project_scope, project_root)
    rows = Enum.map(idx.entries, &to_wire_row(&1, idx, selected_id, focused?))
    empty = build_empty(idx, sidebar)
    banner = peek_banner(state, sidebar, idx) || remote_banner(opts.remote)

    model = %StructuredList{
      surface_id: :extension_sidebar,
      instance_id: @instance_id,
      placement: :sidebar,
      offer: max(sidebar.offer, 1),
      focused?: focused?,
      flags: StructuredList.flag_selection_only_when_focused(),
      status: status,
      status_label: "",
      selected_id: selected_id,
      current_id: current_id,
      title: title,
      subtitle: subtitle,
      controls: build_controls(sidebar, idx, selected_entry),
      banner: banner,
      empty: empty,
      rows: rows
    }

    if opts.bind? do
      %{
        model
        | native_binding: MingaEditor.Extension.Sidebar.Offers.bind_sessions(model, idx.by_id)
      }
    else
      model
    end
  end

  @spec build_controls(SessionsSidebar.t(), index(), row_entry() | nil) :: [Control.t()]
  defp build_controls(sidebar, idx, selected_entry) do
    all_projects_flag =
      if sidebar.project_scope == :all, do: StructuredList.control_active(), else: 0

    filter_flag =
      if sidebar.filter_open? or sidebar.query != "", do: StructuredList.control_active(), else: 0

    active_tone =
      cond do
        idx.needs_you_count > 0 -> :warning
        idx.failed_count > 0 -> :error
        true -> :accent
      end

    active_value = if idx.active_count > 0, do: Integer.to_string(idx.active_count), else: ""

    toolbar = [
      %Control{
        kind: :toolbar,
        key: "/",
        label: "Filter sessions",
        action_id: "toggle_filter",
        flags: filter_flag
      },
      %Control{
        kind: :toolbar,
        key: "F",
        label: "All projects",
        action_id: "toggle_projects",
        flags: all_projects_flag
      },
      %Control{kind: :toolbar, key: "c", label: "New session", action_id: "new_session"},
      %Control{kind: :toolbar, key: "q", label: "Close", action_id: "close"}
    ]

    filter_query_flag = if sidebar.filter_open?, do: StructuredList.control_active(), else: 0

    filters = [
      %Control{
        kind: :filter,
        label: "Filter sessions...",
        value: sidebar.query,
        action_id: "set_query",
        flags: filter_query_flag
      },
      %Control{
        kind: :filter,
        label: "All",
        action_id: "scope_all",
        flags: scope_flag(sidebar.scope == :all)
      },
      %Control{
        kind: :filter,
        key: "[",
        label: "Active",
        value: active_value,
        action_id: "scope_active",
        tone: active_tone,
        flags: scope_flag(sidebar.scope == :active)
      },
      %Control{
        kind: :filter,
        key: "]",
        label: "Archived",
        action_id: "scope_archived",
        flags: scope_flag(sidebar.scope == :archived)
      }
    ]

    footer = build_footer_controls(idx, selected_entry)

    toolbar ++ filters ++ footer
  end

  @spec build_footer_controls(index(), row_entry() | nil) :: [Control.t()]
  defp build_footer_controls(%{entries: []}, _selected_entry), do: []

  defp build_footer_controls(_idx, selected_entry) do
    disabled? =
      is_nil(selected_entry) or
        selected_entry.kind not in [:session, :subagent] or
        is_nil(selected_entry.session_id) or
        Map.get(selected_entry, :remote_unattached?, false) or
        Map.get(selected_entry, :legacy_import?, false)

    flags = if disabled?, do: StructuredList.control_disabled(), else: 0

    [
      %Control{
        kind: :footer,
        label: "Open in split…",
        accessibility_label: "Open selected session in split",
        action_id: "open_split_menu",
        flags: flags
      }
    ]
  end

  @spec to_wire_row(row_entry(), index(), non_neg_integer(), boolean()) :: Row.t()
  defp to_wire_row(%{kind: :section_header} = entry, _idx, _selected_id, _focused?) do
    flags =
      if entry.detail in ["collapsed", "expanded"] do
        expanded? = entry.detail != "collapsed"

        StructuredList.row_section_header()
        |> bor(StructuredList.row_expandable())
        |> bor(if expanded?, do: StructuredList.row_expanded(), else: 0)
      else
        StructuredList.row_section_header()
      end

    %Row{
      id: entry.row_id,
      parent_id: 0,
      depth: 0,
      flags: flags,
      title: entry.title,
      meta: entry.meta
    }
  end

  defp to_wire_row(%{kind: :project_header} = entry, _idx, _selected_id, _focused?) do
    expanded? = entry.detail != "collapsed"

    flags =
      StructuredList.row_section_header()
      |> bor(StructuredList.row_expandable())
      |> bor(if expanded?, do: StructuredList.row_expanded(), else: 0)

    %Row{
      id: entry.row_id,
      parent_id: 0,
      depth: 0,
      flags: flags,
      title: entry.title,
      subtitle: entry.subtitle,
      meta: entry.meta
    }
  end

  @max_request_bytes 65_535

  defp to_wire_row(%{kind: :job} = entry, idx, selected_id, focused?) do
    selected? = focused? and selected_id == entry.row_id
    parent_id = if entry.parent_key, do: row_id_for(idx, entry.parent_key), else: 0
    {glyph, tone, state_flags} = job_row_presentation(entry)

    flags =
      StructuredList.row_actionable()
      |> bor(state_flags)

    %Row{
      id: entry.row_id,
      parent_id: parent_id,
      depth: entry.depth,
      glyph: glyph,
      tone: tone,
      flags: flags,
      icon: entry.icon,
      title: entry.title,
      subtitle: entry.subtitle,
      badge: "",
      meta: entry.meta,
      actions: job_row_actions(entry, selected?)
    }
  end

  defp to_wire_row(entry, idx, selected_id, focused?) do
    selected? = focused? and selected_id == entry.row_id
    needs_you_expanded? = selected? and entry.state == :needs_you
    parent_id = if entry.parent_key, do: row_id_for(idx, entry.parent_key), else: 0
    {glyph, tone, state_flags} = row_presentation(entry.state)

    flags =
      StructuredList.row_actionable()
      |> bor(state_flags)
      |> bor(expand_flags(entry))

    %Row{
      id: entry.row_id,
      parent_id: parent_id,
      depth: entry.depth,
      glyph: glyph,
      tone: tone,
      flags: flags,
      icon: entry.icon,
      title: entry.title,
      subtitle: wire_row_subtitle(entry, needs_you_expanded?),
      badge: wire_row_badge(entry, needs_you_expanded?),
      meta: entry.meta,
      actions: wire_row_actions(entry, selected?, needs_you_expanded?)
    }
  end

  @spec wire_row_badge(row_entry(), boolean()) :: String.t()
  defp wire_row_badge(_entry, false), do: ""

  defp wire_row_badge(entry, true) do
    expanded_detail = Map.get(entry, :expanded_detail, "")

    cond do
      expanded_detail != "" -> expanded_detail
      entry.detail not in ["", "collapsed_children"] -> entry.detail
      true -> ""
    end
  end

  @spec wire_row_subtitle(row_entry(), boolean()) :: String.t()
  defp wire_row_subtitle(%{state: :needs_you, detail: detail}, false)
       when detail not in ["", "collapsed_children"],
       do: "Needs you · #{detail}"

  defp wire_row_subtitle(entry, _needs_you_expanded?), do: entry.subtitle

  @spec wire_row_actions(row_entry(), boolean(), boolean()) :: [Control.t()]
  defp wire_row_actions(entry, _selected?, true), do: approval_controls(entry.approval, entry)

  defp wire_row_actions(%{state: :failed} = entry, true, false) do
    if Map.get(entry, :failed_start?, false),
      do: non_approval_controls(entry),
      else: hover_controls(entry)
  end

  defp wire_row_actions(entry, _selected?, false), do: hover_controls(entry)

  @spec job_row_presentation(row_entry()) ::
          {StructuredList.glyph(), StructuredList.tone(), byte()}
  defp job_row_presentation(%{job_running?: true, job_is_service?: true, job_readiness: :ready}),
    do: {:service, :success, 0}

  defp job_row_presentation(%{
         job_running?: true,
         job_is_service?: true,
         job_readiness: :timed_out
       }),
       do: {:warning, :warning, bor(StructuredList.row_tinted(), StructuredList.row_edge_mark())}

  defp job_row_presentation(%{job_running?: true}),
    do: {:working, :accent, bor(StructuredList.row_tinted(), StructuredList.row_edge_mark())}

  defp job_row_presentation(%{state: state}), do: row_presentation(state)

  @spec job_row_actions(row_entry(), boolean()) :: [Control.t()]
  defp job_row_actions(entry, _selected?) do
    has_output? =
      not is_nil(Map.get(entry, :job_output_ref)) or
        (is_binary(Map.get(entry, :job_preview)) and Map.get(entry, :job_preview) != "")

    output_actions =
      if has_output? do
        [
          %Control{
            kind: :row_action,
            key: "o",
            label: "Output",
            accessibility_label: "Open output",
            action_id: "open_job_output",
            tone: :none
          }
        ]
      else
        []
      end

    stop_actions =
      if Map.get(entry, :job_running?, false) do
        [
          %Control{
            kind: :row_action,
            key: "x",
            label: "Stop",
            accessibility_label: "Stop job",
            action_id: "stop_job",
            tone: :error
          }
        ]
      else
        []
      end

    output_actions ++ stop_actions
  end

  @spec row_presentation(state_kind()) :: {StructuredList.glyph(), StructuredList.tone(), byte()}
  defp row_presentation(:needs_you),
    do: {:waiting, :warning, bor(StructuredList.row_tinted(), StructuredList.row_edge_mark())}

  defp row_presentation(:working),
    do: {:working, :accent, bor(StructuredList.row_tinted(), StructuredList.row_edge_mark())}

  defp row_presentation(:failed),
    do: {:failed, :error, bor(StructuredList.row_tinted(), StructuredList.row_edge_mark())}

  defp row_presentation(:verification_failed),
    do: {:failed, :error, bor(StructuredList.row_tinted(), StructuredList.row_edge_mark())}

  defp row_presentation(:blocked),
    do: {:waiting, :warning, bor(StructuredList.row_tinted(), StructuredList.row_edge_mark())}

  defp row_presentation(:interrupted),
    do: {:warning, :warning, bor(StructuredList.row_tinted(), StructuredList.row_edge_mark())}

  defp row_presentation(:unknown), do: {:waiting, :muted, 0}
  defp row_presentation(:needs_review), do: {:done, :warning, 0}
  defp row_presentation(:done), do: {:done, :success, 0}
  defp row_presentation(:waiting), do: {:waiting, :muted, 0}
  defp row_presentation(:stopped), do: {:agent_session, :muted, 0}
  defp row_presentation(:idle), do: {:agent_session, :info, 0}

  @spec expand_flags(row_entry()) :: byte()
  defp expand_flags(%{child_count: count, detail: detail}) when count > 0 do
    expanded? = detail != "collapsed_children"

    bor(
      StructuredList.row_expandable(),
      if(expanded?, do: StructuredList.row_expanded(), else: 0)
    )
  end

  defp expand_flags(_entry), do: 0

  @spec approval_controls(PendingApproval.t() | nil, row_entry()) :: [Control.t()]
  defp approval_controls(
         %PendingApproval{approval: %{offer: %Offer{} = offer}} = approval,
         _entry
       ) do
    if approval_request_fits?(approval) do
      offer_controls(offer)
    else
      [open_session_control()]
    end
  end

  defp approval_controls(%PendingApproval{}, _entry), do: [open_session_control()]

  defp approval_controls(nil, entry), do: non_approval_controls(entry)

  @spec approval_request_fits?(PendingApproval.t()) :: boolean()
  defp approval_request_fits?(%PendingApproval{approval: %{preview: %Preview{summary: summary}}})
       when is_binary(summary),
       do: byte_size(summary) <= @max_request_bytes

  defp approval_request_fits?(_approval), do: true

  @spec offer_controls(Offer.t()) :: [Control.t()]
  defp offer_controls(%Offer{actions: actions}) do
    {leading, trailing} = Enum.split_with(actions, &(&1.decision != :reject))
    diff = diff_control()

    Enum.map(leading, &offer_action_control/1) ++
      [diff] ++ Enum.map(trailing, &offer_action_control/1)
  end

  @spec offer_action_control(Offer.action()) :: Control.t()
  defp offer_action_control(%{key: key, decision: :approve, label: label}) do
    %Control{
      kind: :row_action,
      key: key,
      label: label,
      accessibility_label: label,
      action_id: "approve_once",
      tone: :success
    }
  end

  defp offer_action_control(%{key: key, decision: decision, label: label})
       when decision in [:approve_session, :approve_rule_project] do
    %Control{
      kind: :row_action,
      key: key,
      label: "Always",
      accessibility_label: label,
      action_id: "approve_session",
      tone: :none
    }
  end

  defp offer_action_control(%{key: key, decision: :approve_turn, label: label}) do
    %Control{
      kind: :row_action,
      key: key,
      label: label,
      accessibility_label: label,
      action_id: "approve_turn",
      tone: :none
    }
  end

  defp offer_action_control(%{key: key, decision: :approve_rule_session, label: label}) do
    %Control{
      kind: :row_action,
      key: key,
      label: "Trust rule",
      accessibility_label: label,
      action_id: "approve_rule",
      tone: :none
    }
  end

  defp offer_action_control(%{key: key, decision: :reject, label: label}) do
    %Control{
      kind: :row_action,
      key: key,
      label: label,
      accessibility_label: label,
      action_id: "deny_once",
      tone: :error
    }
  end

  @spec diff_control() :: Control.t()
  defp diff_control do
    %Control{
      kind: :row_action,
      key: "=",
      label: "Diff",
      accessibility_label: "Diff",
      action_id: "view_diff",
      tone: :none
    }
  end

  @spec non_approval_controls(row_entry()) :: [Control.t()]
  defp non_approval_controls(entry) do
    open =
      if is_binary(entry.session_id),
        do: [open_session_control()],
        else: []

    retry =
      if Map.get(entry, :retryable?, false),
        do: [
          %Control{
            kind: :row_action,
            key: "",
            label: "Retry",
            accessibility_label: "Retry",
            action_id: "retry",
            tone: :none
          }
        ],
        else: []

    stop =
      if Map.get(entry, :stoppable?, false),
        do: [
          %Control{
            kind: :row_action,
            key: "x",
            label: "Stop",
            accessibility_label: "Stop",
            action_id: "stop_session",
            tone: :error
          }
        ],
        else: []

    open ++ retry ++ stop
  end

  @spec open_session_control() :: Control.t()
  defp open_session_control do
    %Control{
      kind: :row_action,
      key: "↩",
      label: "Open session",
      accessibility_label: "Open session",
      action_id: "open_session",
      tone: :none
    }
  end

  @spec hover_controls(row_entry()) :: [Control.t()]
  defp hover_controls(%{session_id: nil}), do: []

  defp hover_controls(%{remote_unattached?: true}) do
    [
      %Control{kind: :toolbar, key: "⌃.", label: "Actions", action_id: "act_menu"}
    ]
  end

  defp hover_controls(%{kind: :subagent}) do
    [
      %Control{kind: :toolbar, key: "⌃.", label: "Actions", action_id: "act_menu"}
    ]
  end

  defp hover_controls(entry) do
    archive_action = if entry.archived?, do: "restore", else: "archive"
    archive_label = if entry.archived?, do: "Restore session", else: "Archive session"

    [
      %Control{kind: :toolbar, key: "A", label: archive_label, action_id: archive_action},
      %Control{kind: :toolbar, key: "⌃.", label: "Actions", action_id: "act_menu"}
    ]
  end

  defp remote_banner(entries) do
    states = for %{status: phase, host: name} <- entries, do: {name, phase}

    if states != [] do
      text = Enum.map_join(states, " · ", &remote_status/1)

      caution = Enum.any?(states, fn {_, phase} -> phase in [:stale, :unavailable] end)
      %Banner{id: 1, tone: if(caution, do: :warning, else: :info), message: text}
    end
  end

  defp remote_status({name, :pending}), do: "#{name}: checking…"
  defp remote_status({name, :empty}), do: "#{name}: no active sessions"
  defp remote_status({name, :unavailable}), do: "#{name}: unavailable"
  defp remote_status({name, :stale}), do: "#{name}: last known sessions"

  @spec peek_banner(EditorState.t(), SessionsSidebar.t(), index()) :: Banner.t() | nil
  defp peek_banner(state, %SessionsSidebar{} = sidebar, idx) do
    active_id = Conversations.focused_id(state) || state.last_conversation

    key =
      (is_binary(active_id) && get_in(sidebar.peeked_sessions, [active_id, :key])) ||
        sidebar.peeking_key

    case key && Map.get(idx.by_key, key) do
      %{cross_project?: true, project: project, row_id: row_id} ->
        %Banner{
          id: row_id,
          tone: :warning,
          message: "Read-only peek · belongs to #{project}",
          action_id: "switch_project",
          action_label: "Switch to #{project}"
        }

      _other ->
        nil
    end
  end

  @spec build_empty(index(), SessionsSidebar.t()) :: EmptyList.t() | nil
  defp build_empty(%{entries: [_ | _]}, _sidebar), do: nil

  defp build_empty(_idx, %SessionsSidebar{query: query}) when query != "" do
    %EmptyList{
      title: "No sessions match \"#{query}\".",
      why: "Try a different filter or clear the search.",
      actions: [
        %EmptyList.Action{id: "clear_filter", key: "esc", label: "Clear filter"},
        %EmptyList.Action{id: "new_session", key: "c", label: "New session"}
      ]
    }
  end

  defp build_empty(_idx, %SessionsSidebar{scope: :archived}) do
    %EmptyList{
      title: "No archived sessions.",
      why: "Archived sessions appear here when you tuck them away.",
      actions: [
        %EmptyList.Action{id: "scope_all", key: "[", label: "Show all sessions"}
      ]
    }
  end

  defp build_empty(_idx, %SessionsSidebar{project_scope: :current}) do
    %EmptyList{
      title: "No sessions yet.",
      why: "Start a session or browse sessions from other projects.",
      actions: [
        %EmptyList.Action{id: "new_session", key: "c", label: "New session"},
        %EmptyList.Action{id: "toggle_projects", key: "F", label: "All projects"}
      ]
    }
  end

  defp build_empty(_idx, _sidebar) do
    %EmptyList{
      title: "No sessions yet.",
      why: "Start a new session to begin a conversation.",
      actions: [
        %EmptyList.Action{id: "new_session", key: "c", label: "New session"}
      ]
    }
  end

  @spec collect_live_entries(
          EditorState.t(),
          String.t(),
          String.t(),
          integer(),
          integer(),
          %{optional(String.t() | nil) => map()},
          MapSet.t({pid(), String.t()})
        ) :: [row_entry()]
  defp collect_live_entries(
         state,
         project_root,
         project_name,
         now,
         reason_now,
         saved_by_id,
         retryable_starts
       ) do
    tasks = WorkspaceStatus.tasks_for_drawer(state)
    shown = Tasks.tree(tasks)
    children_by_parent = Enum.group_by(shown, & &1.parent)

    task_rows =
      shown
      |> Enum.filter(&(&1.depth == 0))
      |> Enum.flat_map(fn
        %{item: %Entry{} = entry} ->
          subagents =
            children_by_parent
            |> Map.get(entry.pid, [])
            |> Enum.filter(&match?(%{item: %Entry{}}, &1))

          session_id = entry.task_id
          conv = session_id && Map.get(state.conversations, session_id)
          saved_meta = session_id && Map.get(saved_by_id, session_id)

          {entry_project_path, entry_project_name, cross?, ro?} =
            entry_project(conv, saved_meta, project_root, project_name)

          {state_kind, failed_start?, failure_reason, retryable?} =
            resolve_entry_status(entry, conv, saved_meta, retryable_starts)

          sort_at = live_sort_at(entry, state_kind, saved_meta)
          remote_host = remote_host(entry)
          diff_part = conversation_diff_part(conv)

          state_kind =
            if state_kind == :done and is_binary(diff_part), do: :needs_review, else: state_kind

          {detail, expanded_detail} =
            entry_details(entry, state_kind, failed_start?, failure_reason)

          key =
            if is_binary(session_id),
              do: "session:#{session_id}",
              else: "live:#{inspect(entry.pid)}"

          parent_archived? = live_archived?(entry, saved_by_id)

          icon =
            cond do
              ro? -> "lock"
              remote_host != nil -> "server.rack"
              true -> ""
            end

          parent_row = %{
            key: key,
            kind: :session,
            row_id: 1,
            title: entry_title(entry, conv, saved_meta),
            project: entry_project_name,
            project_path: entry_project_path,
            cross_project?: cross?,
            read_only?: ro?,
            archived?: parent_archived?,
            state: state_kind,
            session_id: session_id,
            pid: entry.pid,
            approval: entry.approval,
            approval_offer: approval_offer(entry.approval),
            unreviewed?: entry.worked? and state_kind in [:done, :needs_review],
            child_count: length(subagents) + length(entry.jobs),
            has_jobs?: entry.jobs != [],
            has_subagents?: subagents != [],
            parent_key: nil,
            depth: 0,
            subtitle:
              entry_subtitle(
                entry,
                state_kind,
                cross?,
                entry_project_name,
                saved_meta,
                diff_part,
                reason_now,
                failure_reason
              ),
            detail: detail,
            expanded_detail: expanded_detail,
            stoppable?: stoppable_entry?(entry, state_kind),
            retryable?: retryable?,
            failed_start?: failed_start?,
            meta: relative_time(sort_at, now),
            icon: icon,
            bucket: time_bucket(state_kind, sort_at, now),
            sort_at: sort_at
          }

          job_rows = Enum.map(entry.jobs, &job_entry_row(&1, parent_row, now))

          child_rows =
            Enum.flat_map(subagents, fn %{item: %Entry{} = child} ->
              child_state = normalize_entry_state(Entry.outcome(child))
              child_sort = child.changed_at

              {child_detail, child_expanded} =
                entry_details(child, child_state, false, child.failure)

              child_row = %{
                key: "subagent:#{key}:#{child.task_id || inspect(child.pid)}",
                kind: :subagent,
                row_id: 1,
                title: child.title || "Subagent",
                project: entry_project_name,
                project_path: entry_project_path,
                cross_project?: cross?,
                read_only?: ro?,
                archived?: false,
                parent_archived?: parent_archived?,
                state: child_state,
                session_id: child.task_id,
                pid: child.pid,
                approval: child.approval,
                approval_offer: approval_offer(child.approval),
                unreviewed?: false,
                child_count: length(child.jobs),
                has_jobs?: child.jobs != [],
                has_subagents?: false,
                parent_key: key,
                depth: 1,
                subtitle: child_subtitle(child, child_state, reason_now),
                detail: child_detail,
                expanded_detail: child_expanded,
                stoppable?: stoppable_entry?(child, child_state),
                retryable?: false,
                failed_start?: false,
                meta: relative_time(child_sort, now),
                icon: "",
                bucket: :attention,
                sort_at: child_sort
              }

              [child_row | Enum.map(child.jobs, &job_entry_row(&1, child_row, now))]
            end)

          [parent_row | child_rows ++ job_rows]

        %{item: %Starting{} = start} ->
          [starting_row_entry(state, start, saved_by_id, project_root, project_name, now)]

        _other ->
          []
      end)

    task_session_ids =
      task_rows
      |> Enum.map(& &1.session_id)
      |> Enum.reject(&is_nil/1)
      |> MapSet.new()

    extra_rows =
      collect_untracked_live_conversations(
        state,
        task_session_ids,
        saved_by_id,
        project_root,
        project_name,
        now
      )

    task_rows ++ extra_rows
  end

  @spec resolve_entry_status(
          Entry.t(),
          Conversation.t() | nil,
          map() | nil,
          MapSet.t({pid(), String.t()})
        ) ::
          {state_kind(), boolean(), String.t() | nil, boolean()}
  defp resolve_entry_status(entry, conv, saved_meta, retryable_starts) do
    raw_state =
      case normalize_entry_state(Entry.outcome(entry)) do
        :idle -> saved_entry_state(saved_meta)
        other -> other
      end

    attached_retry? = Entry.retry_action(entry, retryable_starts) == :retry_start

    case {raw_state, conv_failed_start(conv)} do
      {s, {msg, conv_retry?}}
      when s in [:idle, :done, :failed, :verification_failed, :blocked, :interrupted, :unknown] ->
        {:failed, true, msg, conv_retry? or attached_retry?}

      _other ->
        {raw_state, attached_retry?, entry.failure, attached_retry?}
    end
  end

  @spec job_entry_row(JobRecord.t(), row_entry(), integer()) :: row_entry()
  defp job_entry_row(%JobRecord{} = job, parent, now) do
    running? = JobRecord.running?(job)
    service? = JobRecord.service?(job)
    sort_at = DateTime.to_unix(job.finished_at || job.started_at, :millisecond)
    title = if is_binary(job.name), do: job.name, else: job_first_line(job.command)

    %{
      key: "job:#{parent.key}:#{job.id}:#{job.epoch}",
      kind: :job,
      row_id: 1,
      title: title,
      project: parent.project,
      project_path: parent.project_path,
      cross_project?: parent.cross_project?,
      read_only?: parent.read_only?,
      archived?: false,
      parent_archived?: parent.archived?,
      search_text: "#{job.id} #{job.name} #{job.command}",
      state: job_state_kind(job),
      session_id: parent.session_id,
      pid: parent.pid,
      approval: nil,
      approval_offer: 0,
      unreviewed?: false,
      child_count: 0,
      parent_key: parent.key,
      depth: parent.depth + 1,
      subtitle: TasksDrawerBuilder.job_words(job),
      detail: "",
      expanded_detail: "",
      stoppable?: running?,
      retryable?: false,
      failed_start?: false,
      job_id: job.id,
      job_epoch: job.epoch,
      job_output_ref: job.output_ref,
      job_preview: job.preview,
      job_running?: running?,
      job_is_service?: service?,
      job_readiness: job.readiness,
      meta: relative_time(sort_at, now),
      icon: "",
      bucket: :attention,
      sort_at: sort_at
    }
  end

  @spec job_state_kind(JobRecord.t()) :: state_kind()
  defp job_state_kind(%JobRecord{status: :running, readiness: :timed_out}), do: :waiting
  defp job_state_kind(%JobRecord{status: :running}), do: :working
  defp job_state_kind(%JobRecord{status: {:terminal, :completed, _code}}), do: :done
  defp job_state_kind(%JobRecord{status: {:terminal, :cancelled, _code}}), do: :stopped
  defp job_state_kind(%JobRecord{status: {:terminal, _other, _code}}), do: :failed
  defp job_state_kind(%JobRecord{status: {:interrupted, _reason}}), do: :interrupted

  @spec job_first_line(String.t()) :: String.t()
  defp job_first_line(text), do: text |> String.split("\n", parts: 2) |> hd() |> String.trim()

  @spec conv_failed_start(Conversation.t() | nil) :: {String.t(), boolean()} | nil
  defp conv_failed_start(%Conversation{
         ui: %UIState{chat_lifecycle: {:failed, %StartFailure{message: msg}}} = ui
       }) do
    {msg, UIState.start_remedy(ui) == :retry}
  end

  defp conv_failed_start(_conv), do: nil

  @spec stoppable_entry?(Entry.t(), state_kind()) :: boolean()
  defp stoppable_entry?(%Entry{pid: pid, stop_target: {_, _}}, _state_kind)
       when is_pid(pid) and node(pid) == node(),
       do: true

  defp stoppable_entry?(
         %Entry{parent: parent, spawn: %{child_id: child_id}},
         state_kind
       )
       when is_pid(parent) and node(parent) == node() and is_binary(child_id) and
              state_kind in [:working, :needs_you, :waiting],
       do: true

  defp stoppable_entry?(_entry, _state_kind), do: false

  @spec child_subtitle(Entry.t(), state_kind(), integer()) :: String.t()
  defp child_subtitle(%Entry{} = child, :waiting, reason_now) do
    case Entry.reason(child, reason_now, :countdown_first) do
      reason when is_binary(reason) and reason != "" -> "Waiting · #{reason}"
      _none -> state_label(:waiting)
    end
  end

  defp child_subtitle(_child, state_kind, _reason_now), do: state_label(state_kind)

  @spec collect_untracked_live_conversations(
          EditorState.t(),
          MapSet.t(String.t()),
          %{optional(String.t() | nil) => map()},
          String.t(),
          String.t(),
          integer()
        ) :: [row_entry()]
  defp collect_untracked_live_conversations(
         state,
         task_session_ids,
         saved_by_id,
         project_root,
         project_name,
         now
       ) do
    for {id, %Conversation{session: session} = conv} <- state.conversations,
        is_pid(session),
        not MapSet.member?(task_session_ids, id) do
      saved_meta = Map.get(saved_by_id, id)

      {entry_project_path, entry_project_name, cross?, ro?} =
        entry_project(conv, saved_meta, project_root, project_name)

      diff_part = conversation_diff_part(conv)

      title =
        (is_map(saved_meta) && (Map.get(saved_meta, :custom_title) || Map.get(saved_meta, :title))) ||
          "Session"

      subtitle =
        [diff_part, if(cross?, do: entry_project_name)]
        |> Enum.reject(&(&1 in [nil, ""]))
        |> case do
          [] -> state_label(:idle)
          parts -> Enum.join(parts, " · ")
        end

      %{
        key: "session:#{id}",
        kind: :session,
        row_id: 1,
        title: title,
        project: entry_project_name,
        project_path: entry_project_path,
        cross_project?: cross?,
        read_only?: ro?,
        archived?: is_map(saved_meta) and Map.get(saved_meta, :archived?, false) == true,
        state: :idle,
        session_id: id,
        pid: session,
        approval: nil,
        approval_offer: 0,
        unreviewed?: false,
        child_count: 0,
        parent_key: nil,
        depth: 0,
        subtitle: subtitle,
        detail: "",
        meta: "now",
        icon: if(ro?, do: "lock", else: ""),
        bucket: :today,
        sort_at: now
      }
    end
  end

  @spec starting_row_entry(
          EditorState.t(),
          Starting.t(),
          %{optional(String.t() | nil) => map()},
          String.t(),
          String.t(),
          integer()
        ) :: row_entry()
  defp starting_row_entry(
         state,
         %Starting{} = start,
         saved_by_id,
         project_root,
         project_name,
         now
       ) do
    state_kind = Starting.state(start)
    session_id = if is_binary(start.id), do: start.id, else: nil
    conv = session_id && Map.get(state.conversations, session_id)
    saved_meta = session_id && Map.get(saved_by_id, session_id)

    {entry_project_path, entry_project_name, cross?, ro?} =
      entry_project(conv, saved_meta, project_root, project_name)

    {key, sort_at, meta} = starting_key_and_meta(start, session_id, now)
    failed_start? = state_kind == :failed
    detail = if failed_start?, do: start.failure || "", else: ""

    %{
      key: key,
      kind: :session,
      row_id: 1,
      title: starting_title(start),
      project: entry_project_name,
      project_path: entry_project_path,
      cross_project?: cross?,
      read_only?: ro?,
      archived?: false,
      state: state_kind,
      session_id: session_id,
      pid: nil,
      approval: nil,
      approval_offer: 0,
      unreviewed?: false,
      child_count: 0,
      parent_key: nil,
      depth: 0,
      subtitle: starting_subtitle(start, cross?, entry_project_name),
      detail: detail,
      expanded_detail: detail,
      stoppable?: false,
      retryable?: starting_retryable?(failed_start?, conv),
      failed_start?: failed_start?,
      meta: meta,
      icon: if(ro?, do: "lock", else: ""),
      bucket: :attention,
      sort_at: sort_at
    }
  end

  @spec starting_key_and_meta(Starting.t(), String.t() | nil, integer()) ::
          {String.t(), integer(), String.t()}
  defp starting_key_and_meta(start, session_id, now) do
    key = if is_binary(session_id), do: "session:#{session_id}", else: "starting:#{start.seq}"
    sort_at = start.started_at || now
    meta = if is_integer(start.started_at), do: relative_time(start.started_at, now), else: ""
    {key, sort_at, meta}
  end

  @spec starting_title(Starting.t()) :: String.t()
  defp starting_title(%Starting{title: ""}), do: "Starting agent"
  defp starting_title(%Starting{title: title}), do: title

  @spec starting_subtitle(Starting.t(), boolean(), String.t()) :: String.t()
  defp starting_subtitle(start, true, project_name),
    do: "#{Starting.words(start)} · #{project_name}"

  defp starting_subtitle(start, false, _project_name), do: Starting.words(start)

  @spec starting_retryable?(boolean(), Conversation.t() | nil) :: boolean()
  defp starting_retryable?(true, %Conversation{ui: %UIState{} = ui}),
    do: UIState.start_remedy(ui) == :retry

  defp starting_retryable?(_failed_start?, _conv), do: false

  @spec live_archived?(Entry.t(), %{optional(String.t() | nil) => map()}) :: boolean()
  defp live_archived?(%Entry{task_id: id}, saved_by_id) when is_binary(id) do
    case Map.get(saved_by_id, id) do
      %{archived?: archived?} -> archived? == true
      _missing -> false
    end
  end

  defp live_archived?(_entry, _saved_by_id), do: false

  @doc "Returns the time bucket an entry will occupy once any attention state resolves."
  @spec resting_bucket(Entry.t(), map() | nil, integer()) :: :today | :yesterday | :earlier
  def resting_bucket(%Entry{} = entry, saved_meta, now) when is_integer(now) do
    sort_at = live_sort_at(entry, :idle, saved_meta)
    time_bucket(:idle, sort_at, now)
  end

  @spec live_sort_at(Entry.t(), state_kind(), map() | nil) :: integer()
  defp live_sort_at(entry, state, _saved_meta)
       when state in [:needs_you, :working, :failed, :waiting],
       do: entry.changed_at

  defp live_sort_at(%Entry{last_message_at: at}, _state, _saved_meta) when is_integer(at), do: at

  defp live_sort_at(entry, _state, saved_meta), do: saved_sort_at(saved_meta, entry.changed_at)

  @spec saved_sort_at(map() | nil, integer()) :: integer()
  defp saved_sort_at(nil, fallback), do: fallback

  defp saved_sort_at(meta, fallback),
    do: parse_unix_ms(Map.get(meta, :last_message_at) || Map.get(meta, :timestamp), fallback)

  @spec saved_to_entry(map(), String.t(), String.t(), integer()) :: row_entry()
  defp saved_to_entry(meta, project_root, project_name, now) do
    id = Map.fetch!(meta, :id)
    folder = Map.get(meta, :project_path) || Map.get(meta, :working_dir)
    {entry_project, cross?, ro?} = saved_project_info(meta, folder, project_root, project_name)
    sort_at = saved_sort_at(meta, now)
    model = short_model_name(Map.get(meta, :model_name))

    turns =
      case Map.get(meta, :turn_count) do
        n when is_integer(n) and n > 0 -> n
        _ -> 0
      end

    legacy_import? = Map.get(meta, :continuation_kind) == :legacy_import_required
    draft_only? = Map.get(meta, :draft_only?, false)
    state = saved_entry_state(meta)

    subtitle =
      saved_entry_subtitle(
        state,
        legacy_import?,
        draft_only?,
        cross?,
        entry_project,
        model,
        turns
      )

    search_text =
      [Map.get(meta, :preview), Map.get(meta, :recent_messages)]
      |> Enum.filter(&is_binary/1)
      |> Enum.join(" ")

    %{
      key: "session:#{id}",
      kind: :session,
      row_id: 1,
      title: Map.get(meta, :title) || "Untitled session",
      project: entry_project,
      project_path: folder,
      cross_project?: cross?,
      read_only?: ro?,
      archived?: Map.get(meta, :archived?, false),
      legacy_import?: legacy_import?,
      draft_only?: draft_only?,
      search_text: search_text,
      state: state,
      session_id: id,
      pid: nil,
      approval: nil,
      approval_offer: 0,
      unreviewed?: false,
      child_count: 0,
      parent_key: nil,
      depth: 0,
      subtitle: subtitle,
      detail: "",
      meta: relative_time(sort_at, now),
      icon: if(ro?, do: "lock", else: ""),
      bucket: time_bucket(:idle, sort_at, now),
      sort_at: sort_at
    }
  end

  @spec saved_entry_state(map() | nil) :: state_kind()
  defp saved_entry_state(%{saved_outcome: :interrupted}), do: :interrupted
  defp saved_entry_state(%{saved_outcome: :blocked}), do: :blocked
  defp saved_entry_state(%{saved_outcome: :unknown}), do: :unknown
  defp saved_entry_state(_meta), do: :idle

  @spec saved_entry_subtitle(
          state_kind(),
          boolean(),
          boolean(),
          boolean(),
          String.t(),
          String.t(),
          non_neg_integer()
        ) :: String.t()
  defp saved_entry_subtitle(_state, true, _draft_only?, cross?, project, _model, turns),
    do: saved_subtitle(cross?, project, "Legacy import", turns)

  defp saved_entry_subtitle(_state, false, true, cross?, project, _model, turns),
    do: saved_subtitle(cross?, project, "Unsent draft", turns)

  defp saved_entry_subtitle(state, false, false, cross?, project, model, turns)
       when state in [:interrupted, :blocked, :unknown],
       do: saved_subtitle_with_state(state, cross?, project, model, turns)

  defp saved_entry_subtitle(_state, false, false, cross?, project, model, turns),
    do: saved_subtitle(cross?, project, model, turns)

  @spec saved_subtitle_with_state(
          state_kind(),
          boolean(),
          String.t(),
          String.t(),
          non_neg_integer()
        ) ::
          String.t()
  defp saved_subtitle_with_state(state, cross?, project, model, turns) do
    info =
      cond do
        model != "" -> model
        turns > 0 -> format_turns(turns)
        true -> nil
      end

    [state_label(state), if(cross?, do: project), info]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(" · ")
  end

  @spec saved_subtitle(boolean(), String.t(), String.t(), non_neg_integer()) :: String.t()
  defp saved_subtitle(cross?, project, model, turns) do
    info =
      cond do
        model != "" -> model
        turns > 0 -> format_turns(turns)
        true -> ""
      end

    case {cross?, info} do
      {true, ""} -> project
      {true, text} -> "#{project} · #{text}"
      {false, ""} -> state_label(:idle)
      {false, text} -> text
    end
  end

  @spec short_model_name(term()) :: String.t()
  defp short_model_name(nil), do: ""

  defp short_model_name(name) when is_binary(name) do
    cleaned = clean_model_name(name)

    if cleaned == "" do
      ""
    else
      cleaned
      |> String.split("/")
      |> List.last()
      |> format_known_model()
    end
  end

  defp short_model_name(_other), do: ""

  @spec format_known_model(String.t()) :: String.t()
  defp format_known_model(name) do
    case String.downcase(name) do
      "claude-sonnet-4-6" <> _ -> "Sonnet 4.6"
      "claude-sonnet-4-5" <> _ -> "Sonnet 4.5"
      "claude-sonnet-4" <> _ -> "Sonnet 4"
      "claude-opus-4-6" <> _ -> "Opus 4.6"
      "claude-opus-4-5" <> _ -> "Opus 4.5"
      "claude-opus-4" <> _ -> "Opus 4"
      "claude-haiku-4-5" <> _ -> "Haiku 4.5"
      "claude-haiku-3-5" <> _ -> "Haiku 3.5"
      "gpt-5.6-luna" <> _ -> "GPT-5.6 Luna"
      _ -> name
    end
  end

  @spec clean_model_name(String.t()) :: String.t()
  defp clean_model_name("ms2_" <> _opaque), do: ""
  defp clean_model_name("unknown"), do: ""

  defp clean_model_name(name) when is_binary(name) do
    if String.starts_with?(name, "ms") and String.length(name) > 20 and
         String.contains?(name, "_") do
      ""
    else
      name
    end
  end

  @spec saved_project_info(map(), term(), String.t(), String.t()) ::
          {String.t(), boolean(), boolean()}
  defp saved_project_info(meta, folder, project_root, project_name) do
    has_folder? = is_binary(folder) and folder != ""
    entry_project = if has_folder?, do: Path.basename(folder), else: project_name
    cross? = has_folder? and project_root != "" and folder != project_root
    ro? = cross? or WorkingFolder.read_only?(Map.get(meta, :working_folder))
    {entry_project, cross?, ro?}
  end

  @spec build_grouped_entries(
          [row_entry()],
          EditorState.t(),
          SessionsSidebar.t(),
          String.t(),
          integer()
        ) ::
          {[row_entry()], map()}
  defp build_grouped_entries(filtered, _state, sidebar, _project_name, _now) do
    {roots, subagents} = Enum.split_with(filtered, &(&1.kind == :session))
    children_by_parent = Enum.group_by(subagents, & &1.parent_key)

    {attention, rest} = Enum.split_with(roots, &(&1.bucket == :attention))

    sorted_attention =
      Enum.sort_by(attention, fn e -> {urgency_rank(list_state(e)), -e.sort_at} end)

    attention_rows = expand_subagents(sorted_attention, children_by_parent, sidebar)

    grouped_rows =
      case sidebar.project_scope do
        :all ->
          rest
          |> Enum.group_by(& &1.project)
          |> Enum.sort_by(fn {proj, _} -> proj end)
          |> Enum.flat_map(&project_group_rows(&1, children_by_parent, sidebar))

        :current ->
          [{:today, "Today"}, {:yesterday, "Yesterday"}, {:earlier, "Earlier"}]
          |> Enum.flat_map(&time_bucket_rows(&1, rest, children_by_parent, sidebar))
      end

    {attention_rows ++ grouped_rows, %{}}
  end

  @spec project_group_rows(
          {String.t(), [row_entry()]},
          %{String.t() => [row_entry()]},
          SessionsSidebar.t()
        ) :: [row_entry()]
  defp project_group_rows({proj, items}, children_by_parent, sidebar) do
    proj_key = "project:#{proj}"
    filtering? = String.trim(sidebar.query) != ""
    collapsed? = not filtering? and MapSet.member?(sidebar.collapsed_projects, proj_key)
    has_cross? = Enum.any?(items, & &1.cross_project?)

    header = %{
      key: proj_key,
      kind: :project_header,
      row_id: 1,
      title: proj,
      project: proj,
      project_path: nil,
      cross_project?: has_cross?,
      read_only?: has_cross?,
      archived?: false,
      state: :idle,
      session_id: nil,
      pid: nil,
      approval: nil,
      approval_offer: 0,
      unreviewed?: false,
      child_count: 0,
      parent_key: nil,
      depth: 0,
      subtitle: if(has_cross?, do: "peek", else: ""),
      detail: if(collapsed?, do: "collapsed", else: "expanded"),
      meta: Integer.to_string(length(items)),
      icon: "",
      bucket: :today,
      sort_at: 0
    }

    if collapsed? do
      [header]
    else
      sorted = Enum.sort_by(items, &(-&1.sort_at))
      [header | expand_subagents(sorted, children_by_parent, sidebar)]
    end
  end

  @earlier_collapse_threshold 5

  @spec time_bucket_rows(
          {atom(), String.t()},
          [row_entry()],
          %{String.t() => [row_entry()]},
          SessionsSidebar.t()
        ) :: [row_entry()]
  defp time_bucket_rows({bucket, label}, rest, children_by_parent, sidebar) do
    case Enum.filter(rest, &(&1.bucket == bucket)) do
      [] ->
        []

      items ->
        section_key = "section:#{bucket}"
        count = length(items)
        collapsible? = bucket == :earlier
        default_collapsed? = collapsible? and count > @earlier_collapse_threshold

        filtering? = String.trim(sidebar.query) != ""

        collapsed? =
          section_collapsed?(
            collapsible?,
            filtering?,
            Map.get(sidebar.section_overrides, section_key),
            default_collapsed?
          )

        detail =
          cond do
            not collapsible? -> ""
            collapsed? -> "collapsed"
            true -> "expanded"
          end

        header = %{
          key: section_key,
          kind: :section_header,
          row_id: 1,
          title: label,
          project: "",
          project_path: nil,
          cross_project?: false,
          read_only?: false,
          archived?: false,
          state: :idle,
          session_id: nil,
          pid: nil,
          approval: nil,
          approval_offer: 0,
          unreviewed?: false,
          child_count: 0,
          parent_key: nil,
          depth: 0,
          subtitle: "",
          detail: detail,
          meta: Integer.to_string(count),
          icon: "",
          bucket: bucket,
          sort_at: 0
        }

        if collapsed? do
          [header]
        else
          sorted = Enum.sort_by(items, &(-&1.sort_at))
          [header | expand_subagents(sorted, children_by_parent, sidebar)]
        end
    end
  end

  @spec section_collapsed?(boolean(), boolean(), :expanded | :collapsed | nil, boolean()) ::
          boolean()
  defp section_collapsed?(false, _filtering?, _override, _default), do: false
  defp section_collapsed?(true, true, _override, _default), do: false
  defp section_collapsed?(true, false, :expanded, _default), do: false
  defp section_collapsed?(true, false, :collapsed, _default), do: true
  defp section_collapsed?(true, false, nil, default), do: default

  @spec expand_subagents([row_entry()], %{String.t() => [row_entry()]}, SessionsSidebar.t()) ::
          [row_entry()]
  defp expand_subagents(rows, children_by_parent, sidebar) do
    filtering? = String.trim(sidebar.query) != ""

    Enum.flat_map(rows, fn row ->
      children = Map.get(children_by_parent, row.key, [])
      {jobs, subagents} = Enum.split_with(children, &(&1.kind == :job))
      subagents_expanded? = filtering? or MapSet.member?(sidebar.expanded_subagents, row.key)

      jobs_visible? =
        jobs != [] and (filtering? or not MapSet.member?(sidebar.collapsed_jobs, row.key))

      shown_children =
        if(subagents_expanded?,
          do: expand_subagents(subagents, children_by_parent, sidebar),
          else: []
        ) ++
          if jobs_visible?, do: jobs, else: []

      cond do
        children == [] ->
          [row]

        shown_children != [] ->
          [row | shown_children]

        true ->
          [%{row | detail: if(row.detail == "", do: "collapsed_children", else: row.detail)}]
      end
    end)
  end

  @spec filter_project([row_entry()], SessionsSidebar.project_scope(), String.t()) :: [
          row_entry()
        ]
  defp filter_project(entries, :all, _project_name), do: entries

  defp filter_project(entries, :current, _project_name),
    do: Enum.reject(entries, & &1.cross_project?)

  @doc "Returns true when an entry is archived or inherits archive visibility from its parent."
  @spec archived_visibility?(row_entry()) :: boolean()
  def archived_visibility?(entry),
    do: entry.archived? or Map.get(entry, :parent_archived?, false)

  @spec filter_scope([row_entry()], SessionsSidebar.scope()) :: [row_entry()]
  defp filter_scope(entries, :all) do
    needs_you_keys =
      for entry <- entries, entry.state == :needs_you, into: MapSet.new(), do: entry.key

    needs_you_parents = ancestor_keys(entries, needs_you_keys)

    Enum.filter(entries, fn entry ->
      not archived_visibility?(entry) or entry.state == :needs_you or
        MapSet.member?(needs_you_parents, entry.key)
    end)
  end

  defp filter_scope(entries, :active) do
    active_keys = for entry <- entries, active_entry?(entry), into: MapSet.new(), do: entry.key
    active_parents = ancestor_keys(entries, active_keys)

    Enum.filter(entries, fn entry ->
      active_entry?(entry) or MapSet.member?(active_parents, entry.key)
    end)
  end

  defp filter_scope(entries, :archived), do: Enum.filter(entries, &archived_visibility?/1)

  @spec ancestor_keys([row_entry()], MapSet.t(String.t())) :: MapSet.t(String.t())
  defp ancestor_keys(entries, seed_keys) do
    parent_by_key =
      for entry <- entries,
          is_binary(entry.parent_key),
          into: %{},
          do: {entry.key, entry.parent_key}

    expand_ancestors(MapSet.to_list(seed_keys), parent_by_key, MapSet.new())
  end

  @spec expand_ancestors([String.t()], %{String.t() => String.t()}, MapSet.t(String.t())) ::
          MapSet.t(String.t())
  defp expand_ancestors([], _parent_by_key, acc), do: acc

  defp expand_ancestors([key | rest], parent_by_key, acc) do
    case Map.get(parent_by_key, key) do
      parent when is_binary(parent) ->
        if MapSet.member?(acc, parent) do
          expand_ancestors(rest, parent_by_key, acc)
        else
          expand_ancestors([parent | rest], parent_by_key, MapSet.put(acc, parent))
        end

      nil ->
        expand_ancestors(rest, parent_by_key, acc)
    end
  end

  @spec filter_query([row_entry()], String.t()) :: [row_entry()]
  defp filter_query(entries, ""), do: entries

  defp filter_query(entries, query) do
    terms =
      query
      |> String.downcase()
      |> String.split(~r/\s+/, trim: true)

    if terms == [] do
      entries
    else
      matched_keys =
        for entry <- entries,
            entry_matches_terms?(entry, terms),
            into: MapSet.new(),
            do: entry.key

      matched_parents = ancestor_keys(entries, matched_keys)

      Enum.filter(entries, fn entry ->
        MapSet.member?(matched_keys, entry.key) or MapSet.member?(matched_parents, entry.key)
      end)
    end
  end

  @spec entry_matches_terms?(row_entry(), [String.t()]) :: boolean()
  defp entry_matches_terms?(entry, terms) do
    search_text = Map.get(entry, :search_text, "")
    haystack = String.downcase("#{entry.title} #{entry.subtitle} #{entry.project} #{search_text}")
    hay_chars = String.graphemes(haystack)

    Enum.all?(terms, fn term ->
      String.contains?(haystack, term) or fuzzy_subsequence?(hay_chars, String.graphemes(term))
    end)
  end

  @spec fuzzy_subsequence?([String.t()], [String.t()]) :: boolean()
  defp fuzzy_subsequence?(_hay, []), do: true
  defp fuzzy_subsequence?([], _needle), do: false

  defp fuzzy_subsequence?([char | hay_rest], [char | needle_rest]),
    do: fuzzy_subsequence?(hay_rest, needle_rest)

  defp fuzzy_subsequence?([_other | hay_rest], needle),
    do: fuzzy_subsequence?(hay_rest, needle)

  # Membership and ordering reflect the last listing, not a claim that cached work is still live.
  @spec list_state(row_entry()) :: state_kind()
  defp list_state(%{remote_list_state: state}), do: state
  defp list_state(entry), do: entry.state

  @spec active_entry?(row_entry()) :: boolean()
  defp active_entry?(%{kind: :job, job_running?: true}), do: true
  defp active_entry?(%{kind: :job, state: state}) when state in [:failed, :interrupted], do: true

  defp active_entry?(entry) do
    list_state(entry) == :needs_you or
      (not archived_visibility?(entry) and
         (list_state(entry) in [:working, :failed, :verification_failed, :waiting] or
            (entry.pid != nil and list_state(entry) in [:blocked, :interrupted])))
  end

  @spec urgency_rank(state_kind()) :: non_neg_integer()
  defp urgency_rank(:needs_you), do: 0
  defp urgency_rank(:working), do: 1
  defp urgency_rank(:failed), do: 2
  defp urgency_rank(:verification_failed), do: 2
  defp urgency_rank(:interrupted), do: 2
  defp urgency_rank(:blocked), do: 3
  defp urgency_rank(:waiting), do: 3
  defp urgency_rank(_state), do: 4

  @spec normalize_entry_state(atom() | nil) :: state_kind()
  defp normalize_entry_state(:needs_you), do: :needs_you
  defp normalize_entry_state(:working), do: :working
  defp normalize_entry_state(:failed), do: :failed
  defp normalize_entry_state(:verification_failed), do: :verification_failed
  defp normalize_entry_state(:stopped), do: :stopped
  defp normalize_entry_state(:waiting), do: :waiting
  defp normalize_entry_state(:blocked), do: :blocked
  defp normalize_entry_state(:interrupted), do: :interrupted
  defp normalize_entry_state(:done), do: :done
  defp normalize_entry_state(_other), do: :idle

  @spec time_bucket(state_kind(), integer(), integer()) ::
          :attention | :today | :yesterday | :earlier
  defp time_bucket(state, _sort_at, _now)
       when state in [
              :needs_you,
              :working,
              :failed,
              :verification_failed,
              :waiting,
              :blocked,
              :interrupted
            ],
       do: :attention

  defp time_bucket(_state, sort_at, now) do
    age_s = max(0, div(now - sort_at, 1_000))

    cond do
      age_s < 86_400 -> :today
      age_s < 172_800 -> :yesterday
      true -> :earlier
    end
  end

  @spec relative_time(integer(), integer()) :: String.t()
  defp relative_time(sort_at, now) do
    age_s = max(0, div(now - sort_at, 1_000))

    cond do
      age_s < 60 -> "now"
      age_s < 3_600 -> "#{div(age_s, 60)}m"
      age_s < 86_400 -> "#{div(age_s, 3_600)}h"
      true -> "#{div(age_s, 86_400)}d"
    end
  end

  @spec entry_title(Entry.t(), Conversation.t() | nil, map() | nil) :: String.t()
  defp entry_title(_entry, _conv, %{custom_title: title})
       when is_binary(title) and title != "",
       do: title

  defp entry_title(%Entry{title: title}, _conv, _saved_meta)
       when is_binary(title) and title != "",
       do: title

  defp entry_title(_entry, _conv, _saved_meta), do: "New session"

  @spec entry_subtitle(
          Entry.t(),
          state_kind(),
          boolean(),
          String.t(),
          map() | nil,
          String.t() | nil,
          integer(),
          String.t() | nil
        ) :: String.t()
  defp entry_subtitle(
         %Entry{} = _entry,
         :needs_you,
         _cross?,
         _proj,
         _saved_meta,
         _diff,
         _now,
         _failure
       ),
       do: "Needs you"

  defp entry_subtitle(%Entry{} = entry, :waiting, cross?, proj, _saved_meta, _diff, now, _failure) do
    reason = Entry.reason(entry, now, :countdown_first)
    host_part = if host = remote_host(entry), do: "on #{host}"
    cross_part = if cross?, do: proj
    base = if is_binary(reason) and reason != "", do: "Waiting · #{reason}", else: "Waiting"

    [base, host_part, cross_part]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join(" · ")
  end

  defp entry_subtitle(
         %Entry{},
         :failed,
         _cross?,
         _proj,
         _saved_meta,
         _diff,
         _now,
         failure_reason
       )
       when is_binary(failure_reason) and failure_reason != "",
       do: "Failed · #{failure_reason}"

  defp entry_subtitle(_entry, :failed, _cross?, _proj, _saved_meta, _diff, _now, _failure),
    do: "Failed"

  defp entry_subtitle(
         _entry,
         :verification_failed,
         _cross?,
         _proj,
         _saved_meta,
         _diff,
         _now,
         _failure
       ),
       do: "Failed · verification failed"

  defp entry_subtitle(_entry, :blocked, _cross?, _proj, _saved_meta, _diff, _now, _failure),
    do: "Blocked · checklist item blocked"

  defp entry_subtitle(_entry, :interrupted, _cross?, _proj, _saved_meta, _diff, _now, _failure),
    do: "Interrupted"

  defp entry_subtitle(_entry, :unknown, _cross?, _proj, _saved_meta, _diff, _now, _failure),
    do: "Unknown"

  defp entry_subtitle(
         %Entry{activity: %{active_action: text}},
         :working,
         _cross?,
         _proj,
         _saved_meta,
         _diff,
         _now,
         _failure
       )
       when is_binary(text) and text != "",
       do: text

  defp entry_subtitle(_entry, :working, _cross?, _proj, _saved_meta, _diff, _now, _failure),
    do: "Working…"

  defp entry_subtitle(
         %Entry{} = entry,
         state,
         cross?,
         proj,
         saved_meta,
         diff_part,
         _now,
         _failure
       ),
       do: resting_subtitle(entry, state, cross?, proj, saved_meta, diff_part)

  @spec resting_subtitle(
          Entry.t(),
          state_kind(),
          boolean(),
          String.t(),
          map() | nil,
          String.t() | nil
        ) :: String.t()
  defp resting_subtitle(entry, :needs_review, cross?, proj, saved_meta, diff_part) do
    host_part = if host = remote_host(entry), do: "on #{host}"
    cross_part = if cross?, do: proj

    parts =
      [
        state_label(:needs_review),
        diff_part,
        host_part,
        cross_part,
        entry_fallback_meta(entry, saved_meta)
      ]
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.take(2)

    Enum.join(parts, " · ")
  end

  defp resting_subtitle(entry, state, cross?, proj, saved_meta, diff_part) do
    host_part = if host = remote_host(entry), do: "on #{host}"
    cross_part = if cross?, do: proj
    fallback = entry_fallback_meta(entry, saved_meta)

    parts =
      [host_part, diff_part, cross_part, fallback]
      |> Enum.reject(&(&1 in [nil, ""]))
      |> Enum.take(2)

    if parts == [], do: state_label(state), else: Enum.join(parts, " · ")
  end

  @spec entry_fallback_meta(Entry.t(), map() | nil) :: String.t() | nil
  defp entry_fallback_meta(entry, saved_meta) do
    raw_model = entry.model || (is_map(saved_meta) && Map.get(saved_meta, :model_name)) || nil
    model = short_model_name(raw_model)

    cond do
      model != "" -> model
      entry.turns > 0 -> format_turns(entry.turns)
      true -> nil
    end
  end

  @spec remote_host(Entry.t()) :: String.t() | nil
  defp remote_host(%Entry{host: host}) when is_binary(host) and host != "", do: host
  defp remote_host(_entry), do: nil

  @spec conversation_diff_part(Conversation.t() | nil) :: String.t() | nil
  defp conversation_diff_part(%Conversation{ui: %{edit_timeline: %EditTimeline{} = timeline}}) do
    case EditTimeline.file_summaries(timeline) do
      [] -> nil
      summaries -> summarize_diff_parts(summaries)
    end
  end

  defp conversation_diff_part(_conv), do: nil

  @spec summarize_diff_parts([EditTimeline.file_summary()]) :: String.t()
  defp summarize_diff_parts(summaries) do
    if Enum.any?(summaries, &(&1.review_status == :counts_unavailable)) do
      format_diff_stat(0, 0, length(summaries))
    else
      {added, removed} =
        Enum.reduce(summaries, {0, 0}, fn summary, {a, r} ->
          {a + summary.lines_added, r + summary.lines_removed}
        end)

      format_diff_stat(added, removed, length(summaries))
    end
  end

  @spec format_diff_stat(non_neg_integer(), non_neg_integer(), pos_integer()) :: String.t()
  defp format_diff_stat(added, removed, _files) when added > 0 and removed > 0,
    do: "+#{added} \u2212#{removed}"

  defp format_diff_stat(added, 0, _files) when added > 0, do: "+#{added}"
  defp format_diff_stat(0, removed, _files) when removed > 0, do: "\u2212#{removed}"
  defp format_diff_stat(0, 0, 1), do: "1 file"
  defp format_diff_stat(0, 0, count), do: "#{count} files"

  @spec format_turns(pos_integer()) :: String.t()
  defp format_turns(1), do: "1 turn"
  defp format_turns(count), do: "#{count} turns"

  @doc "Returns the display label derived only from the session state."
  @spec state_label(state_kind()) :: String.t()
  def state_label(:needs_you), do: "Needs you"
  def state_label(:working), do: "Working…"
  def state_label(:failed), do: "Failed"
  def state_label(:verification_failed), do: "Failed · verification"
  def state_label(:waiting), do: "Waiting"
  def state_label(:blocked), do: "Blocked"
  def state_label(:interrupted), do: "Interrupted"
  def state_label(:unknown), do: "Unknown"
  def state_label(:needs_review), do: "Needs review"
  def state_label(:stopped), do: "Stopped"
  def state_label(:done), do: "Done"
  def state_label(:idle), do: "Saved"

  @spec approval_offer(PendingApproval.t() | nil) :: non_neg_integer()
  defp approval_offer(%PendingApproval{offer: offer}) when is_integer(offer), do: offer
  defp approval_offer(_other), do: 0

  @spec entry_details(Entry.t(), state_kind(), boolean(), String.t() | nil) ::
          {String.t(), String.t()}
  defp entry_details(
         %Entry{approval: %PendingApproval{} = approval},
         :needs_you,
         _failed_start?,
         _failure
       ) do
    compact = approval_detail(approval)
    expanded = expanded_approval_detail(approval, compact)
    {compact, expanded}
  end

  defp entry_details(%Entry{question: {_, _}} = entry, :needs_you, _failed_start?, _failure) do
    case Entry.request(entry) do
      prompt when is_binary(prompt) and prompt != "" ->
        {prompt, "Waiting for your answer: #{prompt}"}

      _none ->
        {"Agent has a question", "Waiting for your answer"}
    end
  end

  defp entry_details(%Entry{} = entry, :needs_you, _failed_start?, _failure) do
    text = Entry.save_wait_words(entry) || "Waiting for you to save"
    {text, text}
  end

  defp entry_details(_entry, :failed, true, failure_reason)
       when is_binary(failure_reason) and failure_reason != "",
       do: {failure_reason, failure_reason}

  defp entry_details(_entry, _state_kind, _failed_start?, _failure), do: {"", ""}

  @spec approval_detail(PendingApproval.t() | nil) :: String.t()
  defp approval_detail(%PendingApproval{
         approval: %{offer: %{access_lines: [first | _]}}
       })
       when is_binary(first) and first != "" do
    first
  end

  defp approval_detail(%PendingApproval{approval: %{preview: %Preview{} = preview, name: name}}),
    do: preview_headline(preview, name)

  defp approval_detail(_other), do: ""

  @spec preview_headline(Preview.t(), String.t()) :: String.t()
  defp preview_headline(%Preview{lines: [first | _]}, _name)
       when is_binary(first) and first != "",
       do: first

  defp preview_headline(%Preview{summary: s}, _name) when is_binary(s) and s != "", do: s
  defp preview_headline(_preview, name), do: name

  @spec expanded_approval_detail(PendingApproval.t(), String.t()) :: String.t()
  defp expanded_approval_detail(
         %PendingApproval{
           approval: %{preview: %Preview{} = preview, name: name, offer: %Offer{} = offer}
         },
         _compact
       ) do
    headline = preview_headline(preview, name)
    access = access_lines_for_display(preview, name, offer)
    rule = if offer.rule_text != "", do: ["Rule: #{offer.rule_text}"], else: []

    extras =
      case access do
        [] -> rule
        lines -> [Enum.join(lines, " · ") | rule]
      end

    [headline | extras]
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq()
    |> Enum.join("\n")
  end

  defp expanded_approval_detail(_approval, compact), do: compact

  @spec access_lines_for_display(Preview.t(), String.t(), Offer.t()) :: [String.t()]
  defp access_lines_for_display(preview, "move_to_project", %Offer{access_lines: []}) do
    case preview do
      %Preview{move_status: :create, summary: summary} ->
        ["Destination: #{summary}", "Will create and initialize with git init"]

      %Preview{move_status: :existing, summary: summary} ->
        ["Destination: #{summary}", "Existing directory"]

      %Preview{move_status: :refused, summary: summary} ->
        ["Destination: #{summary}", "Refused destination"]

      %Preview{lines: lines} ->
        lines
    end
  end

  defp access_lines_for_display(_preview, _name, %Offer{access_lines: lines}), do: lines

  @spec entry_project(Conversation.t() | nil, map() | nil, String.t(), String.t()) ::
          {String.t() | nil, String.t(), boolean(), boolean()}
  defp entry_project(nil, saved_meta, project_root, project_name) when is_map(saved_meta),
    do: saved_meta_project(saved_meta, project_root, project_name, false)

  defp entry_project(nil, _saved_meta, project_root, project_name),
    do: {if(project_root == "", do: nil, else: project_root), project_name, false, false}

  defp entry_project(
         %Conversation{project_root: conv_root, launch_folder: {folder, _}},
         _saved_meta,
         project_root,
         _project_name
       )
       when is_binary(conv_root) and conv_root != "" do
    cross? = project_root != "" and conv_root != project_root
    {conv_root, Path.basename(conv_root), cross?, cross? or WorkingFolder.read_only?(folder)}
  end

  defp entry_project(
         %Conversation{launch_folder: {{:ok, path}, _}},
         _saved_meta,
         project_root,
         _project_name
       )
       when is_binary(path) do
    cross? = project_root != "" and path != project_root
    {path, Path.basename(path), cross?, cross?}
  end

  defp entry_project(
         %Conversation{launch_folder: {{:unavailable, {:elsewhere, path}}, _}},
         _saved_meta,
         _project_root,
         _project_name
       )
       when is_binary(path),
       do: {path, Path.basename(path), true, true}

  defp entry_project(
         %Conversation{launch_folder: {folder, _}},
         saved_meta,
         project_root,
         project_name
       )
       when is_map(saved_meta),
       do:
         saved_meta_project(
           saved_meta,
           project_root,
           project_name,
           WorkingFolder.read_only?(folder)
         )

  defp entry_project(
         %Conversation{launch_folder: {folder, _}},
         _saved_meta,
         project_root,
         project_name
       ),
       do:
         {if(project_root == "", do: nil, else: project_root), project_name, false,
          WorkingFolder.read_only?(folder)}

  @spec saved_meta_project(map(), String.t(), String.t(), boolean()) ::
          {String.t() | nil, String.t(), boolean(), boolean()}
  defp saved_meta_project(saved_meta, project_root, project_name, extra_ro?) do
    saved_folder = Map.get(saved_meta, :project_path) || Map.get(saved_meta, :working_dir)

    {entry_proj, cross?, ro?} =
      saved_project_info(saved_meta, saved_folder, project_root, project_name)

    path = if is_binary(saved_folder) and saved_folder != "", do: saved_folder, else: nil
    {path, entry_proj, cross?, ro? or extra_ro?}
  end

  @spec header_titles(SessionsSidebar.project_scope(), String.t()) :: {String.t(), String.t()}
  defp header_titles(:all, _project_root), do: {"All projects", "· Sessions"}
  defp header_titles(_scope, ""), do: {"Sessions", ""}
  defp header_titles(_scope, root), do: {Path.basename(root), "· Sessions"}

  @spec current_project_root(EditorState.t()) :: String.t()
  defp current_project_root(%EditorState{} = state) do
    WorkspaceStatus.active_project_root(state) || ""
  end

  @spec project_basename(String.t()) :: String.t()
  defp project_basename(""), do: "minga"
  defp project_basename(root), do: Path.basename(root)

  @doc "Resolves the effective selected row key, falling back to the first session row before any selectable header."
  @spec resolve_selected_key(String.t() | nil, index()) :: String.t() | nil
  def resolve_selected_key(selected, %{entries: entries, selectable_keys: selectable_keys}) do
    if is_binary(selected) and selected in selectable_keys do
      selected
    else
      first_session_key(entries) || List.first(selectable_keys)
    end
  end

  @spec first_session_key([row_entry()]) :: String.t() | nil
  defp first_session_key(entries) do
    Enum.find_value(entries, fn entry ->
      if entry.kind in [:session, :subagent], do: entry.key
    end)
  end

  @spec row_id_for(index(), String.t() | nil) :: non_neg_integer()
  defp row_id_for(_idx, nil), do: 0

  defp row_id_for(idx, key) do
    case Map.get(idx.by_key, key) do
      %{row_id: id} -> id
      nil -> 0
    end
  end

  @spec current_row_id(EditorState.t(), index()) :: non_neg_integer()
  defp current_row_id(%EditorState{last_conversation: id}, idx) when is_binary(id) do
    Enum.find_value(idx.entries, 0, fn entry ->
      if entry.session_id == id, do: entry.row_id
    end)
  end

  defp current_row_id(_state, _idx), do: 0

  @spec scope_flag(boolean()) :: byte()
  defp scope_flag(true), do: StructuredList.control_active()
  defp scope_flag(false), do: 0

  @spec parse_unix_ms(term(), integer()) :: integer()
  defp parse_unix_ms(value, _now) when is_integer(value), do: value

  defp parse_unix_ms(value, now) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, dt, _offset} -> DateTime.to_unix(dt, :millisecond)
      _other -> now
    end
  end

  defp parse_unix_ms(_value, now), do: now

  @spec remote_to_entry(map(), integer()) :: row_entry()
  defp remote_to_entry(
         %{
           server_name: server_name,
           session_id: session_id,
           pid: remote_pid,
           token: token,
           details: details
         } = remote,
         now
       ) do
    {title, subtitle, state_kind, sort_at} =
      remote_entry_facts(server_name, session_id, details, now)

    retained? = Map.get(remote, :phase) in [:pending, :stale]

    %{
      key: "remote:#{server_name}:#{session_id}",
      kind: :session,
      row_id: 1,
      title: title,
      project: server_name,
      project_path: nil,
      cross_project?: false,
      read_only?: false,
      archived?: false,
      remote_unattached?: true,
      remote_server: server_name,
      remote_token: token,
      destination: Map.get(remote, :destination),
      search_text: "#{server_name} #{session_id}",
      state: if(retained?, do: :idle, else: state_kind),
      remote_list_state: state_kind,
      session_id: session_id,
      pid: remote_pid,
      approval: nil,
      approval_offer: 0,
      unreviewed?: false,
      child_count: 0,
      parent_key: nil,
      depth: 0,
      subtitle: subtitle,
      detail: "",
      meta: if(retained?, do: "Last known", else: relative_time(sort_at, now)),
      icon: "server.rack",
      bucket: time_bucket(state_kind, sort_at, now),
      sort_at: sort_at
    }
  end

  @spec remote_entry_facts(String.t(), String.t(), term(), integer()) ::
          {String.t(), String.t(), state_kind(), integer()}
  defp remote_entry_facts(server_name, session_id, {:available, meta}, now) when is_map(meta) do
    raw_title = Map.get(meta, :title) || Map.get(meta, :first_prompt) || session_id
    title = first_non_empty_line(raw_title, session_id)
    model = short_model_name(Map.get(meta, :model_name))

    subtitle =
      [model, "on #{server_name}"]
      |> Enum.reject(&(&1 == ""))
      |> Enum.join(" · ")

    state_kind = normalize_remote_status(Map.get(meta, :status))
    sort_at = remote_sort_at(meta, now)
    {title, subtitle, state_kind, sort_at}
  end

  defp remote_entry_facts(server_name, session_id, _unavailable, now) do
    {session_id, "Metadata unavailable · on #{server_name}", :idle, now}
  end

  @spec first_non_empty_line(term(), String.t()) :: String.t()
  defp first_non_empty_line(text, fallback) when is_binary(text) do
    text
    |> String.split(~r/\r?\n/)
    |> Enum.map(&String.trim/1)
    |> Enum.find(fallback, &(&1 != ""))
  end

  defp first_non_empty_line(_text, fallback), do: fallback

  @spec normalize_remote_status(term()) :: state_kind()
  defp normalize_remote_status(status) when status in [:thinking, :tool_executing, :working],
    do: :working

  defp normalize_remote_status(status) when status in [:error, :failed], do: :failed
  defp normalize_remote_status(status) when status in [:waiting, :approval], do: :waiting
  defp normalize_remote_status(_status), do: :idle

  @spec remote_sort_at(map(), integer()) :: integer()
  defp remote_sort_at(meta, now) do
    case Map.get(meta, :last_message_at) || Map.get(meta, :created_at) do
      %DateTime{} = dt -> DateTime.to_unix(dt, :millisecond)
      value -> parse_unix_ms(value, now)
    end
  end

  @doc "Reads recoverable saved sessions from the `SessionCatalog` ETS store with zero disk I/O."
  @spec load_saved_sessions(keyword()) :: [map()]
  def load_saved_sessions(opts \\ []) do
    dir = Keyword.get(opts, :config_dir)
    {_version, recoverable} = SessionCatalog.recoverable_snapshot(dir)
    Enum.map(recoverable, &recoverable_to_meta/1)
  end

  @spec maybe_put_config_dir(keyword(), String.t() | nil) :: keyword()
  defp maybe_put_config_dir(opts, dir) when is_binary(dir) do
    if Keyword.has_key?(opts, :config_dir), do: opts, else: Keyword.put(opts, :config_dir, dir)
  end

  defp maybe_put_config_dir(opts, _dir), do: opts

  @doc "Converts a `SessionCatalog` recovery entry tuple into a sidebar metadata map."
  @spec recoverable_to_meta(term()) :: map()
  def recoverable_to_meta({:conversation, meta}), do: meta

  def recoverable_to_meta({:draft_only, id, timestamp}) do
    %{
      id: id,
      timestamp: timestamp,
      last_message_at: timestamp,
      title: "Unsent draft",
      custom_title: nil,
      archived?: false,
      project_path: nil,
      model_name: "unknown",
      provider_name: "unknown",
      preview: "Unsent draft",
      recent_messages: "",
      message_count: 0,
      turn_count: 0,
      cost: 0.0,
      continuation_kind: :lossless,
      draft_only?: true
    }
  end
end
