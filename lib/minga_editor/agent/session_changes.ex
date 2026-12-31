defmodule MingaEditor.Agent.SessionChanges do
  @moduledoc """
  Projects an Agent session's attributed file changes with honest review status.

  Shared by the composer Changes control and popover (`:edit_timeline` structured list)
  and the searchable Changes picker (`] F`, `AgentChangesSource`). Uses lock-free
  `ReviewIndex` ETS reads plus mounted `TaskReview` state on the render path, and
  supplements with live buffer inspection for interactive opens and clicks so settled
  or historical files never advertise a dead-end Review action.
  """

  alias Minga.Buffer
  alias Minga.Core.Plural
  alias Minga.Session.ReviewIndex
  alias MingaEditor.Agent.EditTimeline
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.TaskReviewWorkflow
  alias MingaEditor.State, as: EditorState

  @type status :: :pending | :kept | :rejected | :settled | :history
  @type tone :: :accent | :success | :error | :muted

  @type review_state :: %{
          project_root: String.t() | nil,
          pending_counts: %{optional(String.t()) => pos_integer()},
          decision_counts: %{optional(String.t()) => {non_neg_integer(), non_neg_integer()}},
          index_pending_paths: MapSet.t(String.t()) | nil,
          mounted_for_task?: boolean()
        }

  @type file_entry :: %{
          timeline_index: pos_integer(),
          path: String.t(),
          expanded_path: String.t(),
          display_path: String.t(),
          entry_count: pos_integer(),
          lines_added: non_neg_integer(),
          lines_removed: non_neg_integer(),
          review_status: EditTimeline.review_status(),
          status: status(),
          pending_count: non_neg_integer(),
          kept_count: non_neg_integer(),
          rejected_count: non_neg_integer(),
          reviewable?: boolean(),
          status_label: String.t(),
          meta: String.t(),
          tone: tone(),
          group: String.t()
        }

  @type summary :: %{
          entries: [file_entry()],
          total_count: non_neg_integer(),
          pending_file_count: non_neg_integer(),
          button_label: String.t(),
          compact_label: String.t()
        }

  @doc "Captures O(1), non-blocking review status facts for the render path."
  @spec render_review_state(SessionState.t(), [ReviewIndex.option()]) :: review_state() | nil
  def render_review_state(workspace, index_opts \\ [])

  def render_review_state(
        %SessionState{agent_ui: %{edit_timeline: %EditTimeline{} = timeline}} = workspace,
        index_opts
      )
      when map_size(timeline.entries) > 0 or map_size(timeline.recovered_files) > 0 do
    root = SessionState.project_root(workspace)
    task_id = UIState.task_id(workspace.agent_ui)

    {mounted?, pending_counts, decision_counts} =
      TaskReviewWorkflow.review_counts_for_task(workspace, task_id)

    %{
      project_root: root,
      pending_counts: pending_counts,
      decision_counts: decision_counts,
      index_pending_paths: pending_index_paths(root, timeline_paths(timeline), index_opts),
      mounted_for_task?: mounted?
    }
  end

  def render_review_state(_workspace, _index_opts), do: nil

  @doc "Projects timeline file summaries with honest review status, ordering pending files first."
  @spec build(EditTimeline.t(), review_state() | nil) :: summary()
  def build(%EditTimeline{} = timeline, review_state \\ nil) do
    raw = EditTimeline.file_summaries(timeline)
    root = if is_map(review_state), do: Map.get(review_state, :project_root), else: nil

    entries =
      raw
      |> Enum.with_index(1)
      |> Enum.map(fn {file_summary, index} ->
        build_entry(file_summary, index, root, review_state)
      end)
      |> order_pending_first()

    total = length(entries)
    pending_files = Enum.count(entries, & &1.reviewable?)
    compact_label = Plural.count(total, "file", "files")

    button_label =
      if pending_files > 0 do
        "#{compact_label} · #{pending_files} pending"
      else
        compact_label
      end

    %{
      entries: entries,
      total_count: total,
      pending_file_count: pending_files,
      button_label: button_label,
      compact_label: compact_label
    }
  end

  @doc "Projects timeline file summaries interactively, consulting live buffers when needed."
  @spec from_editor_state(EditorState.t()) :: summary()
  def from_editor_state(%EditorState{workspace: workspace}) do
    timeline = workspace.agent_ui.edit_timeline
    review_state = interactive_review_state(workspace, timeline)
    build(timeline, review_state)
  end

  @doc "Reports whether `path` currently holds pending reviewable changes for the active task."
  @spec file_reviewable?(EditorState.t(), String.t()) :: boolean()
  def file_reviewable?(%EditorState{workspace: workspace}, path) when is_binary(path) do
    root = SessionState.project_root(workspace)
    expanded = expand_path(path, root)
    task_id = UIState.task_id(workspace.agent_ui)

    {mounted?, pending_counts, _decision_counts} =
      TaskReviewWorkflow.review_counts_for_task(workspace, task_id)

    cond do
      Map.get(pending_counts, expanded, 0) > 0 ->
        true

      mounted? ->
        false

      true ->
        live_buffer_pending?(expanded, task_id, root)
    end
  end

  @doc "Formats a path in path-then-file order relative to the project root or sibling worktree."
  @spec display_path(String.t(), String.t() | nil) :: String.t()
  def display_path(path, nil) when is_binary(path), do: one_line(path)

  def display_path(path, root) when is_binary(path) and is_binary(root) do
    expanded = expand_path(path, root)

    label =
      case ReviewIndex.root_for_path(expanded) do
        sibling when is_binary(sibling) and sibling != root ->
          Path.basename(sibling) <> ":" <> Path.relative_to(expanded, sibling)

        _ ->
          Path.relative_to(expanded, root)
      end

    one_line(label)
  end

  @doc "Formats a file summary's compact diff or edit count metadata."
  @spec format_meta(EditTimeline.file_summary()) :: String.t()
  def format_meta(%{review_status: :counts_unavailable, entry_count: count}),
    do: Plural.count(count, "edit", "edits")

  def format_meta(%{lines_added: 0, lines_removed: 0, entry_count: count}),
    do: Plural.count(count, "edit", "edits")

  def format_meta(%{lines_added: added, lines_removed: removed}),
    do: "+#{added} −#{removed}"

  @spec interactive_review_state(SessionState.t(), EditTimeline.t()) :: review_state()
  defp interactive_review_state(workspace, timeline) do
    root = SessionState.project_root(workspace)
    task_id = UIState.task_id(workspace.agent_ui)

    {mounted?, pending_counts, decision_counts} =
      TaskReviewWorkflow.review_counts_for_task(workspace, task_id)

    index_pending_paths = pending_index_paths(root, timeline_paths(timeline))

    {pending_counts, decision_counts, authoritative?} =
      if mounted? or not is_binary(task_id) do
        {pending_counts, decision_counts, mounted?}
      else
        observe_open_buffers(timeline, root, task_id, pending_counts, decision_counts)
      end

    %{
      project_root: root,
      pending_counts: pending_counts,
      decision_counts: decision_counts,
      index_pending_paths: index_pending_paths,
      mounted_for_task?: authoritative?
    }
  end

  @spec timeline_paths(EditTimeline.t()) :: [String.t()]
  defp timeline_paths(%EditTimeline{entries: entries, recovered_files: recovered}),
    do: Enum.uniq(Map.keys(entries) ++ Map.keys(recovered))

  # Reads only lock-free ETS snapshots (`ReviewIndex.files/2`) across the project
  # root and any already-started sibling worktree indices discovered via
  # `Registry.lookup` (`ReviewIndex.root_for_path/2`), never spawning Git.
  @spec pending_index_paths(String.t() | nil, [String.t()], [ReviewIndex.option()]) ::
          MapSet.t(String.t()) | nil
  defp pending_index_paths(root, raw_paths, index_opts \\ []) do
    roots =
      raw_paths
      |> Enum.map(fn path ->
        path |> expand_path(root) |> ReviewIndex.root_for_path(index_opts)
      end)
      |> then(&[root | &1])
      |> Enum.filter(&(is_binary(&1) and ReviewIndex.running?(&1, index_opts)))
      |> Enum.uniq()

    case roots do
      [] ->
        nil

      running_roots ->
        running_roots
        |> Enum.flat_map(&ReviewIndex.files(&1, index_opts))
        |> MapSet.new()
    end
  end

  @spec observe_open_buffers(
          EditTimeline.t(),
          String.t() | nil,
          String.t(),
          %{optional(String.t()) => pos_integer()},
          %{optional(String.t()) => {non_neg_integer(), non_neg_integer()}}
        ) ::
          {%{optional(String.t()) => pos_integer()},
           %{optional(String.t()) => {non_neg_integer(), non_neg_integer()}}, boolean()}
  defp observe_open_buffers(timeline, root, task_id, pending_counts, decision_counts) do
    summaries = EditTimeline.file_summaries(timeline)

    {pending, decisions, observed_all?} =
      Enum.reduce(summaries, {pending_counts, decision_counts, true}, fn %{path: path}, acc ->
        merge_buffer_counts(expand_path(path, root), task_id, acc)
      end)

    {pending, decisions, observed_all? and summaries != []}
  end

  @spec merge_buffer_counts(
          String.t(),
          String.t(),
          {%{optional(String.t()) => pos_integer()},
           %{optional(String.t()) => {non_neg_integer(), non_neg_integer()}}, boolean()}
        ) ::
          {%{optional(String.t()) => pos_integer()},
           %{optional(String.t()) => {non_neg_integer(), non_neg_integer()}}, boolean()}
  defp merge_buffer_counts(expanded, task_id, {p_acc, d_acc, all?}) do
    case buffer_review_counts(expanded, task_id) do
      {:ok, pending_n, kept_n, rejected_n} ->
        p_acc = if pending_n > 0, do: Map.put(p_acc, expanded, pending_n), else: p_acc

        d_acc =
          if kept_n + rejected_n > 0,
            do: Map.put(d_acc, expanded, {kept_n, rejected_n}),
            else: d_acc

        {p_acc, d_acc, all?}

      :not_open ->
        {p_acc, d_acc, false}
    end
  end

  @spec buffer_review_counts(String.t(), String.t()) ::
          {:ok, non_neg_integer(), non_neg_integer(), non_neg_integer()} | :not_open
  defp buffer_review_counts(expanded_path, task_id) do
    case Buffer.pid_for_file(expanded_path) do
      {:ok, pid} ->
        case Buffer.task_review_entries(pid, task_id) do
          {entries, _all_target, {kept, rejected, _lines}} ->
            {:ok, length(entries), kept, rejected}
        end

      :not_found ->
        :not_open
    end
  catch
    :exit, _reason -> :not_open
  end

  @spec live_buffer_pending?(String.t(), String.t() | nil, String.t() | nil) :: boolean()
  defp live_buffer_pending?(expanded, task_id, root) when is_binary(task_id) do
    case buffer_review_counts(expanded, task_id) do
      {:ok, pending_n, _kept, _rejected} ->
        pending_n > 0

      :not_open ->
        case pending_index_paths(root, [expanded]) do
          %MapSet{} = paths -> MapSet.member?(paths, expanded)
          nil -> true
        end
    end
  end

  defp live_buffer_pending?(_expanded, _task_id, _root), do: false

  @spec build_entry(
          EditTimeline.file_summary(),
          pos_integer(),
          String.t() | nil,
          review_state() | nil
        ) :: file_entry()
  defp build_entry(summary, index, root, review_state) do
    expanded = expand_path(summary.path, root)
    {status, pending_n, kept_n, rejected_n} = resolve_status(summary, expanded, review_state)
    {status_label, tone, reviewable?, group} = status_presentation(status, pending_n)

    %{
      timeline_index: index,
      path: summary.path,
      expanded_path: expanded,
      display_path: display_path(summary.path, root),
      entry_count: summary.entry_count,
      lines_added: summary.lines_added,
      lines_removed: summary.lines_removed,
      review_status: summary.review_status,
      status: status,
      pending_count: pending_n,
      kept_count: kept_n,
      rejected_count: rejected_n,
      reviewable?: reviewable?,
      status_label: status_label,
      meta: format_meta(summary),
      tone: tone,
      group: group
    }
  end

  @spec resolve_status(EditTimeline.file_summary(), String.t(), review_state() | nil) ::
          {status(), non_neg_integer(), non_neg_integer(), non_neg_integer()}
  defp resolve_status(summary, _expanded, nil) do
    case summary.review_status do
      :counts_unavailable -> {:history, 0, 0, 0}
      :pending -> {:pending, 1, 0, 0}
    end
  end

  defp resolve_status(summary, expanded, %{
         pending_counts: pending_counts,
         decision_counts: decision_counts,
         index_pending_paths: index_pending_paths,
         mounted_for_task?: mounted_for_task?
       }) do
    pending_n = Map.get(pending_counts, expanded, 0)
    {kept_n, rejected_n} = Map.get(decision_counts, expanded, {0, 0})

    case resolve_observed_counts(pending_n, kept_n, rejected_n) do
      {:ok, result} ->
        result

      :unobserved ->
        resolve_unobserved_status(summary, expanded, mounted_for_task?, index_pending_paths)
    end
  end

  @spec resolve_observed_counts(non_neg_integer(), non_neg_integer(), non_neg_integer()) ::
          {:ok, {status(), non_neg_integer(), non_neg_integer(), non_neg_integer()}}
          | :unobserved
  defp resolve_observed_counts(pending_n, kept_n, rejected_n) when pending_n > 0,
    do: {:ok, {:pending, pending_n, kept_n, rejected_n}}

  defp resolve_observed_counts(0, kept_n, 0) when kept_n > 0,
    do: {:ok, {:kept, 0, kept_n, 0}}

  defp resolve_observed_counts(0, 0, rejected_n) when rejected_n > 0,
    do: {:ok, {:rejected, 0, 0, rejected_n}}

  defp resolve_observed_counts(0, kept_n, rejected_n) when kept_n > 0 and rejected_n > 0,
    do: {:ok, {:settled, 0, kept_n, rejected_n}}

  defp resolve_observed_counts(0, 0, 0), do: :unobserved

  @spec resolve_unobserved_status(
          EditTimeline.file_summary(),
          String.t(),
          boolean(),
          MapSet.t(String.t()) | nil
        ) :: {status(), non_neg_integer(), non_neg_integer(), non_neg_integer()}
  defp resolve_unobserved_status(summary, _expanded, true, _index_pending_paths),
    do: settled_fallback(summary)

  defp resolve_unobserved_status(summary, expanded, false, %MapSet{} = index_pending_paths) do
    if MapSet.member?(index_pending_paths, expanded) do
      {:pending, 1, 0, 0}
    else
      settled_fallback(summary)
    end
  end

  defp resolve_unobserved_status(%{review_status: :counts_unavailable}, _expanded, false, nil),
    do: {:history, 0, 0, 0}

  defp resolve_unobserved_status(_summary, _expanded, false, nil), do: {:pending, 1, 0, 0}

  @spec settled_fallback(EditTimeline.file_summary()) ::
          {status(), non_neg_integer(), non_neg_integer(), non_neg_integer()}
  defp settled_fallback(%{review_status: :counts_unavailable}), do: {:history, 0, 0, 0}
  defp settled_fallback(_summary), do: {:settled, 0, 0, 0}

  @spec status_presentation(status(), non_neg_integer()) ::
          {String.t(), tone(), boolean(), String.t()}
  defp status_presentation(:pending, count) when count > 1,
    do: {"#{count} pending", :accent, true, "Pending"}

  defp status_presentation(:pending, _count),
    do: {"1 pending", :accent, true, "Pending"}

  defp status_presentation(:kept, _count),
    do: {"reviewed", :success, false, "Reviewed"}

  defp status_presentation(:settled, _count),
    do: {"reviewed", :success, false, "Reviewed"}

  defp status_presentation(:rejected, _count),
    do: {"rejected", :error, false, "Reviewed"}

  defp status_presentation(:history, _count),
    do: {"history", :muted, false, "Reviewed"}

  @spec order_pending_first([file_entry()]) :: [file_entry()]
  defp order_pending_first(entries) do
    {pending, rest} = Enum.split_with(entries, & &1.reviewable?)
    pending ++ rest
  end

  @spec expand_path(String.t(), String.t() | nil) :: String.t()
  defp expand_path(path, root), do: Path.expand(path, root || ".")

  @spec one_line(String.t()) :: String.t()
  defp one_line(text), do: text |> String.replace(~r/[\x00-\x1F\x7F]+/, " ") |> String.trim()
end
