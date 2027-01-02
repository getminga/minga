defmodule MingaEditor.RenderModel.UI.TasksDrawerBuilder do
  @moduledoc """
  Builds the tasks drawer's semantic model (`Minga.RenderModel.UI.TasksDrawer`) from the editor's tasks and the drawer's presentation state.

  The caller supplies the tasks, drawer state, covered title and frame time. TaskOutput shares the active record's captured source evidence with input dispatch.
  """

  alias Minga.Design.Tokens
  alias Minga.RenderModel.UI.EmptyList
  alias Minga.RenderModel.UI.TasksDrawer
  alias Minga.RenderModel.UI.TasksDrawer.Row
  alias MingaEditor.Agent.PendingApproval
  alias MingaEditor.Agent.SessionFollowUp
  alias MingaEditor.Agent.Tasks
  alias MingaEditor.Agent.TaskFiles
  alias MingaEditor.Agent.TaskOutput
  alias MingaEditor.Agent.TaskWorkflow
  alias MingaEditor.Agent.Tasks.Entry
  alias MingaEditor.Agent.Tasks.Starting
  alias MingaEditor.Agent.WorkspaceStatus
  alias MingaAgent.Session.JobLedger.Record, as: JobRecord
  alias MingaEditor.RenderModel.UI.EmptyStateBuilder
  alias MingaEditor.Shell.Traditional.Drawers
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State, as: EditorState
  alias MingaAgent.ToolApproval.Preview

  # A request's decisions come from the card the Session offered; these follow them.
  @request_actions [{"=", "Show diff"}, {"↩", "Open agent"}]

  @save_wait_actions [{"↩", "Open agent"}, {"x", "Stop"}]

  # A child agent's row inspects it beside its parent's view, or opens its own view.
  @child_actions [{"i", "Inspect"}, {"↩", "Open agent"}]

  # Each state offers its one relevant action (docs/design/surfaces.md, "Agents").
  @state_actions %{
    working: [{"i", "Inspect"}, {"↩", "Open"}],
    failed: [{"o", "Output"}],
    stopped: [{"o", "Output"}],
    done: [{"↩", "Review"}]
  }

  @list_hints [
    {"/", "Filter"},
    {"j/k", "move"},
    {"↩", "open"},
    {"c", "new agent"},
    {"x", "stop"},
    {"q", "close"}
  ]

  # The empty state (docs/design/surfaces.md, "Agents"; board Batch1_minga_tasks_empty): what happened, why, next steps.
  @empty_title "No one's at the table yet."
  @empty_why "Start an agent. Each one gets its own review and place in the modeline."
  @empty_steps [
    {:agent_new_task, "New background agent", "c"},
    {:agent_session_history, "Resume an earlier agent"}
  ]
  @empty_hints [{"j/k", "move"}, {"↩", "run"}, {"q", "close"}]

  # Titles and words come from goals, tool names and provider errors, so their length is the user's or the
  # provider's. A row shows at most this many characters, then "…"; the conversation keeps the whole text.
  @max_text 400
  @max_request_bytes 65_535

  # A diff or output view shows at most this many lines, then says how many more there are, and each line at most
  # this many bytes; provider errors are not bounded upstream.
  @max_view_lines 5_000
  @max_line_bytes 16_384

  @doc "Builds the Tasks drawer from a compact `FrameIntent` slice."
  @spec build_from_slice(map() | nil, non_neg_integer() | nil) :: TasksDrawer.t()
  def build_from_slice(nil, _second_bucket), do: TasksDrawer.hidden()

  def build_from_slice(
        %{
          tasks: tasks,
          drawers: drawers,
          now_ms: now_ms,
          focused?: focused?,
          covered_title: covered_title,
          conversations: conversations,
          width: width,
          retryable_starts: retryable_starts
        },
        second_bucket
      ) do
    effective_now = if is_integer(second_bucket), do: second_bucket * 1_000, else: now_ms

    build(tasks, drawers, effective_now, focused?, covered_title,
      conversations: conversations,
      width: width,
      retryable_starts: retryable_starts
    )
  end

  @doc "Computes a compact dependency key for `TasksDrawer` from a `FrameIntent` slice."
  @spec slice_dep_key(map() | nil, non_neg_integer() | nil) :: term()
  def slice_dep_key(nil, _second_bucket), do: :hidden

  def slice_dep_key(
        %{
          tasks: tasks,
          drawers: drawers,
          focused?: focused?,
          covered_title: covered_title,
          width: width,
          retryable_starts: retryable_starts,
          ticking?: ticking?
        } = slice,
        second_bucket
      ) do
    {
      :tasks_drawer,
      focused?,
      covered_title,
      width,
      retryable_starts,
      if(ticking?, do: second_bucket, else: nil),
      Map.get(slice, :conversation_scopes),
      drawers,
      tasks
    }
  end

  @doc "Builds the drawer using the editor's current tasks, conversations and refused starts."
  @spec build_for_editor(EditorState.t(), boolean()) :: TasksDrawer.t()
  def build_for_editor(
        %EditorState{shell_runtime: %{state: %TraditionalState{} = shell}} = state,
        focused?
      ) do
    drawers = TraditionalState.drawers(shell)

    if Drawers.showing?(drawers, :tasks) do
      build(
        WorkspaceStatus.tasks_for_drawer(state),
        drawers,
        TaskWorkflow.task_time(state),
        focused?,
        TraditionalState.tasks_cover_title(shell),
        conversations: state.conversations,
        width: TaskOutput.width(state.frontend),
        retryable_starts: SessionFollowUp.retryable_attached_tasks(state)
      )
    else
      TasksDrawer.hidden()
    end
  end

  def build_for_editor(%EditorState{}, _focused?), do: TasksDrawer.hidden()

  @doc "Builds the drawer with the frame's effective keyboard focus and covered title."
  @spec build(
          Tasks.t(),
          Drawers.t(),
          integer(),
          boolean(),
          String.t() | nil,
          keyword()
        ) ::
          TasksDrawer.t()
  def build(
        %Tasks{} = tasks,
        %Drawers{} = drawers,
        now,
        focused?,
        covered_title,
        opts \\ []
      )
      when is_integer(now) do
    if Drawers.showing?(drawers, :tasks) do
      nodes = visible_nodes(tasks, drawers.task_filter)
      selected = selected_id(nodes, drawers.selected)
      view = current_view(tasks, drawers.view)
      empty = list_empty(nodes, drawers)
      retryable_starts = Keyword.get(opts, :retryable_starts, MapSet.new())

      %TasksDrawer{
        visible?: true,
        focused?: focused?,
        note: note(covered_title, drawers.task_filter),
        counts: counts(tasks),
        rows: rows(nodes, selected, now, retryable_starts),
        hints: if(focused?, do: hints(view, empty, drawers.task_filter), else: []),
        prompt: prompt(tasks, drawers.pending),
        empty: empty
      }
      |> with_view(tasks, view, {drawers.offset, drawers.reference}, now, opts, retryable_starts)
      |> with_key_offer(drawers.pending)
    else
      TasksDrawer.hidden()
    end
  end

  @doc "The task entry a row id names, or nil for a subagent row or a row that is gone."
  @spec entry_for(Tasks.t(), String.t() | nil) :: Entry.t() | nil
  def entry_for(%Tasks{} = tasks, row_id) when is_binary(row_id) do
    Enum.find_value(Tasks.tree(tasks), fn
      %{item: %Entry{} = entry} = node -> if row_id(node) == row_id, do: entry
      _subagent -> nil
    end)
  end

  def entry_for(%Tasks{}, nil), do: nil

  @doc "Finds a row's approval only when it still matches the displayed offer."
  @spec approval_for(Tasks.t(), String.t() | nil, non_neg_integer()) :: Entry.t() | nil
  def approval_for(%Tasks{} = tasks, row, offer) when offer > 0 do
    case entry_for(tasks, row) do
      %Entry{approval: %PendingApproval{offer: ^offer}} = entry -> entry
      _changed -> nil
    end
  end

  def approval_for(%Tasks{}, _row, 0), do: nil

  @doc "A stale diff or output no longer owns the drawer's presentation."
  @spec current_view(Tasks.t(), Drawers.view()) :: Drawers.view()
  def current_view(tasks, {:diff, row, offer} = view),
    do: if(approval_for(tasks, row, offer), do: view, else: :list)

  def current_view(tasks, {:output, row} = view),
    do: if(entry_for(tasks, row), do: view, else: :list)

  def current_view(_tasks, :list), do: :list

  @doc "The task a row belongs to."
  @spec owner_for(Tasks.t(), String.t() | nil) :: Entry.t() | nil
  def owner_for(%Tasks{} = tasks, row_id) when is_binary(row_id) do
    Enum.find_value(Tasks.tree(tasks), fn node ->
      if row_id(node) == row_id, do: owner(tasks, node)
    end)
  end

  def owner_for(%Tasks{}, nil), do: nil

  @spec owner(Tasks.t(), Tasks.node_t()) :: Entry.t() | nil
  defp owner(_tasks, %{item: %Entry{} = entry}), do: entry

  defp owner(tasks, %{item: %JobRecord{}, parent: parent}) do
    case Tasks.fetch(tasks, parent) do
      {:ok, entry} -> entry
      :error -> nil
    end
  end

  defp owner(_tasks, %{item: %Starting{}}), do: nil

  @doc "The session and shell job a job row names, or nil for any other row or a job that ended."
  @spec job_for(Tasks.t(), String.t() | nil) :: {pid(), JobRecord.t()} | nil
  def job_for(%Tasks{} = tasks, row_id) when is_binary(row_id) do
    Enum.find_value(Tasks.tree(tasks), fn
      %{item: %JobRecord{} = job, parent: parent} = node ->
        if row_id(node) == row_id, do: {parent, job}

      _other ->
        nil
    end)
  end

  def job_for(%Tasks{}, nil), do: nil

  @doc "Resolves an Inspect action: a child agent opens in the peek beside its parent, any other task opens its conversation."
  @spec inspect_target(Tasks.t(), String.t() | nil) ::
          Entry.t() | {pid(), MingaEditor.Agent.Tasks.Subagent.identity()} | nil
  def inspect_target(%Tasks{}, nil), do: nil

  def inspect_target(%Tasks{} = tasks, row_id) when is_binary(row_id) do
    case Enum.find(Tasks.tree(tasks), &(row_id(&1) == row_id)) do
      # The child names the parent record it was started in, so an older record's child never resolves to a newer one's.
      %{item: %Entry{spawn: %{child_id: child, parent_task: task}}, parent: parent}
      when is_binary(child) and is_binary(task) ->
        {parent, {task, child}}

      %{item: %Entry{} = entry} ->
        entry

      _missing ->
        nil
    end
  end

  @doc """
  The lines a request's diff view shows: the preview's lines, within `bound/1`. The header names the file, so a diff's `file: path` line is not repeated.

  The drawer's scrolling, change jumps and the view itself all read these lines, so they agree on what is on screen.
  """
  @spec diff_lines(Entry.t()) :: [String.t()]
  def diff_lines(%Entry{} = entry), do: entry |> diff_rows() |> Enum.map(&elem(&1, 1))

  # Each line the diff view shows with its file line number, 0 for a line that is not a file line.
  @spec diff_rows(Entry.t()) :: [{non_neg_integer(), String.t()}]
  defp diff_rows(%Entry{approval: %PendingApproval{approval: %{preview: preview}}}) do
    rows = Enum.zip(Preview.line_numbers(preview), preview.lines)

    rows =
      case rows do
        [{0, "file: " <> path} | rest] when preview.kind == :diff and path == preview.summary ->
          rest

        rows ->
          rows
      end

    {numbers, lines} = Enum.unzip(rows)
    lines = bound(lines)
    numbers = Enum.take(numbers, @max_view_lines)
    Enum.zip(numbers ++ List.duplicate(0, length(lines) - length(numbers)), lines)
  end

  defp diff_rows(%Entry{approval: nil}), do: []

  @doc "The reading rows of a task's retained output record."
  @spec output_lines(Entry.t()) :: [String.t()]
  def output_lines(%Entry{} = entry), do: Enum.map(TaskOutput.rows(entry), &elem(&1, 0))

  @doc "The identity of a tree node, as rows and clicks carry it."
  @spec row_id(Tasks.node_t()) :: String.t()
  def row_id(%{item: %Entry{seq: seq}}), do: "t#{seq}"
  def row_id(%{item: %Starting{id: id}}) when is_binary(id), do: "failed-conversation:" <> id
  def row_id(%{item: %Starting{seq: seq}}), do: "t#{seq}"

  def row_id(%{item: %JobRecord{id: id}, parent_seq: seq}) when is_integer(seq),
    do: "t#{seq}.#{id}"

  @doc "The row ids in display order, for moving the selection."
  @spec row_ids(Tasks.t()) :: [String.t()]
  def row_ids(%Tasks{} = tasks), do: tasks |> Tasks.tree() |> Enum.map(&row_id/1)

  @doc "The visible tree in display order, retaining a matching child's parent."
  @spec visible_nodes(Tasks.t(), String.t()) :: [Tasks.node_t()]
  def visible_nodes(tasks, ""), do: Tasks.tree(tasks)

  def visible_nodes(tasks, query) do
    query = String.downcase(query)

    tasks
    |> Tasks.tree()
    |> Enum.chunk_while(
      [],
      fn
        %{depth: 0} = node, [] -> {:cont, [node]}
        %{depth: 0} = node, group -> {:cont, Enum.reverse(group), [node]}
        node, group -> {:cont, [node | group]}
      end,
      fn
        [] -> {:cont, []}
        group -> {:cont, Enum.reverse(group), []}
      end
    )
    |> Enum.flat_map(fn [parent | children] ->
      matches = Enum.filter(children, &matches?(&1, query))
      if matches != [] or matches?(parent, query), do: [parent | matches], else: []
    end)
  end

  @spec matches?(Tasks.node_t(), String.t()) :: boolean()
  defp matches?(%{item: %Entry{} = entry}, query) do
    text = [
      Entry.title(entry),
      Entry.request(entry),
      entry.activity.active_action,
      entry.host,
      state_text(Entry.state(entry))
    ]

    files = TaskFiles.paths(entry.activity.task_files)
    waits = Enum.map(entry.save_waits, &elem(&1, 1))
    matches_text?(text ++ files ++ waits, query)
  end

  defp matches?(%{item: %Starting{} = start}, query),
    do:
      matches_text?(
        [start.title, Starting.words(start), state_text(Starting.state(start))],
        query
      )

  defp matches?(%{item: %JobRecord{} = job}, query),
    do: matches_text?([job.name, job.command, job.id, job_words(job)], query)

  @spec state_text(Entry.state() | nil) :: String.t()
  defp state_text(nil), do: "Starting"
  defp state_text(state), do: Tokens.state_word(state)

  @spec matches_text?([String.t() | nil], String.t()) :: boolean()
  defp matches_text?(texts, query),
    do: Enum.any?(texts, &(is_binary(&1) and String.contains?(String.downcase(&1), query)))

  @doc "The id of the row the drawer selects: the remembered one while it exists, else the first."
  @spec selected_id([Tasks.node_t()], String.t() | nil) :: String.t() | nil
  def selected_id([], _remembered), do: nil

  def selected_id([first | _rest] = nodes, remembered) do
    if Enum.any?(nodes, &(row_id(&1) == remembered)), do: remembered, else: row_id(first)
  end

  @spec rows([Tasks.node_t()], String.t() | nil, integer(), MapSet.t({pid(), String.t()})) ::
          [Row.t()]
  defp rows(nodes, selected, now, retryable_starts) do
    last_children = last_children(nodes)
    mixed_parents = mixed_host_parents(nodes)

    Enum.map(nodes, fn node ->
      id = row_id(node)
      mixed? = MapSet.member?(mixed_parents, Map.get(node, :parent))

      row(
        node,
        id,
        id == selected,
        MapSet.member?(last_children, id),
        mixed?,
        now,
        retryable_starts
      )
    end)
  end

  @spec mixed_host_parents([Tasks.node_t()]) :: MapSet.t(pid())
  defp mixed_host_parents(nodes) do
    nodes
    |> Enum.filter(&match?(%{depth: 1, item: %Entry{}, parent: p} when is_pid(p), &1))
    |> Enum.group_by(& &1.parent, & &1.item)
    |> Enum.reduce(MapSet.new(), fn {parent, children}, acc ->
      has_remote? = Enum.any?(children, &is_binary(&1.host))
      has_local? = Enum.any?(children, &is_nil(&1.host))
      if has_remote? and has_local?, do: MapSet.put(acc, parent), else: acc
    end)
  end

  # A subagent row names its model and host after what it is doing; top-level remote tasks add "on <host>".
  @spec entry_words(Entry.t(), 0 | 1, boolean(), integer()) :: String.t()
  defp entry_words(%Entry{} = entry, 0, _mixed?, now) do
    host_word = if is_binary(entry.host), do: "on #{entry.host}", else: nil
    join_words([Entry.words(entry, now), host_word])
  end

  defp entry_words(%Entry{model: model, host: host} = entry, 1, mixed_hosts?, now) do
    host_word =
      cond do
        is_binary(host) -> host
        mixed_hosts? -> "local"
        true -> nil
      end

    join_words([Entry.words(entry, now), model, host_word])
  end

  @spec join_words([String.t() | nil]) :: String.t()
  defp join_words(parts) do
    parts
    |> Enum.reject(&(&1 == "" or is_nil(&1)))
    |> Enum.join(" · ")
  end

  @spec row(
          Tasks.node_t(),
          String.t(),
          boolean(),
          boolean(),
          boolean(),
          integer(),
          MapSet.t({pid(), String.t()})
        ) :: Row.t()
  defp row(
         %{item: %Entry{} = entry, depth: depth},
         id,
         selected?,
         last?,
         mixed_hosts?,
         now,
         retries
       ) do
    state = Entry.state(entry)

    %Row{
      id: id,
      depth: depth,
      last?: last?,
      state: state,
      title: fit(Entry.title(entry)),
      words: fit(entry_words(entry, depth, mixed_hosts?, now)),
      age: age(now - entry.changed_at),
      detail: detail(state, entry, selected?),
      actions: actions(state, entry, selected?, retries),
      approval_offer:
        if(selected? and request_fits?(entry), do: PendingApproval.offer(entry.approval), else: 0),
      selected?: selected?
    }
  end

  defp row(%{item: %Starting{} = start}, id, selected?, _last?, _mixed_hosts?, now, _retries) do
    %Row{
      id: id,
      state: Starting.state(start),
      title: fit(start.title),
      words: fit(Starting.words(start)),
      age: if(start.started_at, do: age(now - start.started_at), else: ""),
      actions: if(is_binary(start.id), do: [{"↩", "Open agent"}], else: []),
      selected?: selected?
    }
  end

  defp row(
         %{item: %JobRecord{} = job, depth: depth},
         id,
         selected?,
         last?,
         _mixed_hosts?,
         now,
         _retries
       ) do
    %Row{
      id: id,
      depth: depth,
      last?: last?,
      state: job_state(job),
      title: fit(job_title(job)),
      words: job_words(job),
      age: age(now - DateTime.to_unix(job.finished_at || job.started_at, :millisecond)),
      actions: if(JobRecord.running?(job), do: [{"x", "Stop"}], else: []),
      selected?: selected?
    }
  end

  @spec job_state(JobRecord.t()) :: Entry.state()
  defp job_state(%JobRecord{status: :running, readiness: :timed_out}), do: :waiting
  defp job_state(%JobRecord{status: :running}), do: :working
  defp job_state(%JobRecord{status: {:terminal, :completed, _code}}), do: :done
  defp job_state(%JobRecord{status: {:terminal, :cancelled, _code}}), do: :stopped
  defp job_state(%JobRecord{status: {:terminal, _other, _code}}), do: :failed
  defp job_state(%JobRecord{status: {:interrupted, _reason}}), do: :stopped

  # A service shows its name; a job shows the first line of its command.
  @spec job_title(JobRecord.t()) :: String.t()
  defp job_title(%JobRecord{name: name}) when is_binary(name), do: name
  defp job_title(%JobRecord{command: command}), do: first_line(command)

  @doc """
  What a shell job or service is doing or how it ended, in words: "Job · job-3", "Service · ready · job-4", "Job · failed (exit 1) · job-5".
  """
  @spec job_words(JobRecord.t()) :: String.t()
  def job_words(%JobRecord{name: nil, id: id, status: :running}), do: "Job · #{id}"

  def job_words(%JobRecord{readiness: readiness, id: id, status: :running}) do
    case readiness do
      :none -> "Service · #{id}"
      :waiting -> "Service · starting · #{id}"
      :ready -> "Service · ready · #{id}"
      :timed_out -> "Service · not ready · #{id}"
    end
  end

  def job_words(%JobRecord{name: name, id: id, status: {:terminal, outcome, code}}) do
    kind = if is_binary(name), do: "Service", else: "Job"
    label = terminal_job_label(outcome, code)
    "#{kind} · #{label} · #{id}"
  end

  def job_words(%JobRecord{name: name, id: id, status: {:interrupted, :restart}}) do
    kind = if is_binary(name), do: "Service", else: "Job"
    "#{kind} · interrupted (restart) · #{id}"
  end

  def job_words(%JobRecord{name: name, id: id, status: {:interrupted, _reason}}) do
    kind = if is_binary(name), do: "Service", else: "Job"
    "#{kind} · interrupted · #{id}"
  end

  @spec terminal_job_label(JobRecord.outcome(), integer() | nil) :: String.t()
  defp terminal_job_label(:completed, nil), do: "completed"
  defp terminal_job_label(:completed, code), do: "completed (exit #{code})"
  defp terminal_job_label(:failed, nil), do: "failed"
  defp terminal_job_label(:failed, code), do: "failed (exit #{code})"
  defp terminal_job_label(:timeout, nil), do: "timed out"
  defp terminal_job_label(:timeout, code), do: "timed out (exit #{code})"
  defp terminal_job_label(:cancelled, _code), do: "stopped"
  defp terminal_job_label(:crashed, nil), do: "crashed"
  defp terminal_job_label(:crashed, code), do: "crashed (exit #{code})"

  @spec first_line(String.t()) :: String.t()
  defp first_line(text), do: text |> String.split("\n", parts: 2) |> hd() |> String.trim()

  # The needs-you row expands, while selected, to show what it is asking.
  @spec detail(Entry.state() | nil, Entry.t(), boolean()) :: [String.t()]
  defp detail(:needs_you, entry, true) do
    case Entry.request(entry) do
      nil ->
        []

      request ->
        # What a shell command needs beyond the sandbox's defaults is part of what is approved here.
        if request_fits?(entry),
          do: [request | access_lines(entry)],
          else: ["Open the agent to inspect its request."]
    end
  end

  defp detail(_state, _entry, _selected?), do: []

  @spec access_lines(Entry.t()) :: [String.t()]
  defp access_lines(%Entry{
         approval: %PendingApproval{approval: %{name: "move_to_project"} = approval}
       }) do
    lines =
      case approval.offer.access_lines do
        [_ | _] = offered -> offered
        [] -> move_status_lines(approval.preview)
      end

    Enum.map(lines, &fit/1)
  end

  defp access_lines(%Entry{approval: %PendingApproval{approval: approval}}),
    do: Enum.map(approval.offer.access_lines, &fit/1)

  defp access_lines(_entry), do: []

  @spec move_status_lines(Preview.t()) :: [String.t()]
  defp move_status_lines(%Preview{move_status: :create, summary: summary}),
    do: ["Destination: #{summary}", "Will create and initialize with git init"]

  defp move_status_lines(%Preview{move_status: :existing, summary: summary}),
    do: ["Destination: #{summary}", "Existing directory"]

  defp move_status_lines(%Preview{move_status: :refused, summary: summary}),
    do: ["Destination: #{summary}", "Refused destination"]

  defp move_status_lines(%Preview{lines: lines}), do: lines

  @spec request_fits?(Entry.t()) :: boolean()
  defp request_fits?(entry) do
    case Entry.request(entry) do
      request when is_binary(request) -> byte_size(request) in 1..@max_request_bytes
      nil -> false
    end
  end

  # A task that waits for you to save a file asks nothing to answer here: you save the file, or stop the task.
  @spec actions(Entry.state() | nil, Entry.t(), boolean(), MapSet.t({pid(), String.t()})) ::
          [TasksDrawer.hint()]
  defp actions(
         :needs_you,
         %Entry{approval: %PendingApproval{approval: approval}} = entry,
         true,
         _retries
       ) do
    if request_fits?(entry),
      do: Enum.map(approval.offer.actions, &{&1.key, &1.label}) ++ @request_actions,
      else: [{"↩", "Open agent"}]
  end

  defp actions(:needs_you, %Entry{approval: %PendingApproval{}}, false, _retries), do: []

  defp actions(:needs_you, %Entry{question: {_, _}}, _selected?, _retries),
    do: [{"↩", "Answer"}, {"x", "Stop"}]

  defp actions(:needs_you, %Entry{approval: nil}, _selected?, _retries), do: @save_wait_actions

  defp actions(_state, %Entry{spawn: %{child_id: child}}, _selected?, _retries)
       when is_binary(child),
       do: @child_actions

  defp actions(state, entry, _selected?, retries) do
    actions = Map.get(@state_actions, state, [])
    retry = entry |> Entry.retry_action(retries) |> retry_hint()
    if state == :failed, do: actions ++ retry, else: retry ++ actions
  end

  @spec retry_hint(Entry.retry_action() | nil) :: [TasksDrawer.hint()]
  defp retry_hint(:retry_start), do: [{"r", "Retry"}]
  defp retry_hint({:retry_waiting, _target}), do: [{"r", "Retry now"}]
  defp retry_hint({:continue, _target}), do: [{"r", "Continue"}]
  defp retry_hint(nil), do: []

  @spec counts(Tasks.t()) :: [TasksDrawer.count()]
  # Needs-you first, like the rows, then the design tokens' state order.
  defp counts(tasks) do
    counts = Tasks.counts(tasks)
    order = [:needs_you | List.delete(Tokens.state_ids(), :needs_you)]

    for state <- order, count = Map.get(counts, state), do: {state, count}
  end

  @filter_hints [{"/", "Filter"}, {"esc", "Clear filter"}]

  @spec hints(Drawers.view(), EmptyList.t() | nil, String.t()) :: [TasksDrawer.hint()]
  defp hints(:list, %EmptyList{}, query) when query != "",
    do: @filter_hints ++ [{"c", "new agent"}, {"q", "close"}]

  defp hints(:list, _empty, query) when query != "",
    do: @filter_hints ++ Enum.drop(@list_hints, 1)

  defp hints(:list, %EmptyList{}, ""), do: [{"/", "Filter"} | @empty_hints]
  defp hints(:list, nil, ""), do: @list_hints
  defp hints({:diff, _row, _offer}, _empty, _query), do: []
  defp hints({:output, _row}, _empty, _query), do: []

  @spec list_empty([Tasks.node_t()], Drawers.t()) :: EmptyList.t() | nil
  defp list_empty([], %Drawers{task_filter: ""} = drawers), do: empty_list(drawers.empty_selected)

  defp list_empty([], %Drawers{}),
    do: %EmptyList{title: "No matching agents.", why: "Esc clears the filter."}

  defp list_empty(_nodes, _drawers), do: nil

  @doc "The empty state of a drawer with no tasks, with the next step at `selected` preselected."
  @spec empty_list(non_neg_integer()) :: EmptyList.t()
  def empty_list(selected) when is_integer(selected) and selected >= 0 do
    EmptyStateBuilder.empty_list(@empty_title, @empty_why, @empty_steps,
      selected: min(selected, length(@empty_steps) - 1)
    )
  end

  @doc "The commands the empty state's next steps run, in order."
  @spec empty_commands() :: [atom()]
  def empty_commands, do: Enum.map(@empty_steps, &elem(&1, 0))

  @spec prompt(Tasks.t(), Drawers.pending_stop() | nil) :: String.t()
  defp prompt(_tasks, nil), do: ""

  defp prompt(tasks, {:stop, row_id, _target, _offer}) do
    case entry_for(tasks, row_id) do
      %Entry{} = entry -> "Stop “#{fit(Entry.title(entry))}”? y stop · n keep it running"
      nil -> ""
    end
  end

  @spec with_view(
          TasksDrawer.t(),
          Tasks.t(),
          Drawers.view(),
          TaskOutput.position(),
          integer(),
          keyword(),
          MapSet.t({pid(), String.t()})
        ) ::
          TasksDrawer.t()
  # The approval document (board Batch2_minga_approval_diff): who asks and that it needs you, the operation on the
  # exact path with its exact size, the numbered lines, and the question the answer keys answer.
  defp with_view(drawer, tasks, {:diff, row, offer}, {offset, _}, _now, _opts, _retries) do
    entry = entry_for(tasks, row)
    {numbers, lines} = entry |> diff_rows() |> Enum.unzip()
    hints = if drawer.focused?, do: diff_hints(entry), else: []

    %{
      drawer
      | name: TasksDrawer.approval_buffer_name(),
        title: fit(Entry.title(entry)),
        counts: [{:needs_you, 1}],
        hints: hints,
        view: :diff,
        view_title: approval_header(entry),
        view_lines: lines,
        view_numbers: numbers,
        view_offset: min(offset, max(length(lines) - 1, 0)),
        key_offer: offer,
        prompt: if(drawer.prompt == "", do: approval_question(entry), else: drawer.prompt)
    }
  end

  defp with_view(drawer, tasks, {:output, row}, {offset, reference}, now, opts, retries) do
    entry = entry_for(tasks, row)
    conversation = Map.get(Keyword.get(opts, :conversations, %{}), entry.task_id)
    rows = TaskOutput.rows(entry, conversation, Keyword.get(opts, :width))
    lines = Enum.map(rows, &elem(&1, 0))
    offset = min(offset, max(length(lines) - 1, 0))
    retry = Entry.retry_action(entry, retries)
    offer = TaskOutput.offer(entry, {offset, reference}, conversation, rows, retry)
    state = Entry.state(entry)

    location =
      case offer.location do
        {path, _, line, _source_line} -> "Open #{path}:#{line}"
        nil -> "No valid local file:line in the remaining output"
      end

    summary =
      if state == :failed do
        token = Tokens.state(:failed)
        "#{token.tui_glyph} #{token.word}"
      else
        Entry.words(entry, now)
      end

    summary = "#{summary} · #{fit(Entry.title(entry))}"

    summary =
      if state == :failed and not offer.ask?, do: "#{summary} · Ask unavailable", else: summary

    actions =
      for {true, action} <- [
            {offer.ask?, {"f", "Ask Minga to fix"}},
            {not is_nil(offer.location), {"↩", "Open file:line"}}
          ],
          do: action

    navigation = if drawer.focused?, do: [{"j/k", "scroll"}, {"q", "Back"}], else: [{"q", "Back"}]
    hints = retry_hint(offer.retry) ++ actions ++ navigation

    %{
      drawer
      | name: TasksDrawer.output_buffer_name(),
        title: "Read only",
        counts: if(state, do: [{state, 1}], else: []),
        hints: hints,
        view: :output,
        view_title: summary <> "\n" <> location,
        view_lines: lines,
        view_offset: offset,
        key_offer: offer.identity
    }
  end

  defp with_view(drawer, _tasks, :list, _position, _now, _opts, _retries), do: drawer

  @spec diff_hints(Entry.t()) :: [TasksDrawer.hint()]
  defp diff_hints(%Entry{approval: %PendingApproval{approval: %{offer: offer}}}) do
    Enum.map(offer.actions, &diff_action_hint/1) ++ [{"]h", "next"}, {"esc", "back"}]
  end

  @spec diff_action_hint(MingaAgent.ToolApproval.Offer.action()) :: TasksDrawer.hint()
  defp diff_action_hint(%{key: key, decision: :approve}), do: {key, "once"}
  defp diff_action_hint(%{key: key, decision: :approve_session}), do: {key, "always"}
  defp diff_action_hint(%{key: key, decision: :approve_turn}), do: {key, "this turn"}
  defp diff_action_hint(%{key: key, decision: :approve_rule_session}), do: {key, "trust"}
  defp diff_action_hint(%{key: key, decision: :approve_rule_project}), do: {key, "always"}
  defp diff_action_hint(%{key: key, decision: :reject}), do: {key, "deny"}

  @spec with_key_offer(TasksDrawer.t(), Drawers.pending_stop() | nil) :: TasksDrawer.t()
  defp with_key_offer(%TasksDrawer{view: :output} = drawer, _pending), do: drawer

  defp with_key_offer(%TasksDrawer{focused?: false} = drawer, _pending),
    do: %{drawer | key_offer: 0}

  defp with_key_offer(%TasksDrawer{prompt: prompt} = drawer, {:stop, _row, _target, offer})
       when prompt != "",
       do: %{drawer | key_offer: offer}

  defp with_key_offer(%TasksDrawer{view: :list} = drawer, _pending) do
    case TasksDrawer.selected(drawer) do
      %Row{approval_offer: offer} -> %{drawer | key_offer: offer}
      nil -> drawer
    end
  end

  defp with_key_offer(drawer, _pending), do: drawer

  # Three lines: the state and task, what it wants to do to which path with its exact size, and the change's scope.
  @spec approval_header(Entry.t()) :: String.t()
  defp approval_header(%Entry{approval: %PendingApproval{approval: %{preview: preview}}} = entry) do
    operation = Entry.operation(entry)

    [
      "#{Tokens.state(:needs_you).tui_glyph} #{Tokens.state_word(:needs_you)} · #{fit(Entry.title(entry))}",
      Enum.join(Enum.reject([wants(operation, preview), size(preview)], &(&1 == "")), " "),
      scope(operation, preview)
    ]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n")
    |> bound_text()
  end

  @spec wants(Entry.operation(), Preview.t()) :: String.t()
  defp wants(:create, preview), do: "wants to create #{preview.summary}"
  defp wants(:write, preview), do: "wants to write #{preview.summary}"
  defp wants(:edit, preview), do: "wants to edit #{preview.summary}"
  defp wants(:change, preview), do: "wants to change #{preview.summary}"
  defp wants(:run, _preview), do: "wants to run a command"
  defp wants(:move_create, preview), do: "wants to create #{preview.summary} and move chat"
  defp wants(:move_existing, preview), do: "wants to move chat to #{preview.summary}"

  defp wants(:move_refused, preview),
    do: "wants to move chat to #{preview.summary} (unavailable)"

  defp wants({:use, name}, _preview), do: "wants to use #{name}"

  # The exact size of a file change, counted over the whole change rather than the lines shown.
  @spec size(Preview.t()) :: String.t()
  defp size(%Preview{kind: :diff, added: 0, removed: 0}), do: ""
  defp size(%Preview{kind: :diff, added: added, removed: 0}), do: "+#{added}"
  defp size(%Preview{kind: :diff, added: 0, removed: removed}), do: "-#{removed}"
  defp size(%Preview{kind: :diff, added: added, removed: removed}), do: "+#{added} -#{removed}"
  defp size(%Preview{}), do: ""

  @spec scope(Entry.operation(), Preview.t()) :: String.t()
  defp scope(:create, preview), do: "new file · #{lines(preview.added)}"
  defp scope(:write, preview), do: "replaces the whole file · #{changed(preview)}"
  defp scope(:move_create, _preview), do: "creates directory and initializes with git init"
  defp scope(:move_existing, _preview), do: "existing directory"
  defp scope(:move_refused, _preview), do: "unavailable destination"
  defp scope(operation, preview) when operation in [:edit, :change], do: changed(preview)
  defp scope(_operation, _preview), do: ""

  @spec changed(Preview.t()) :: String.t()
  defp changed(%Preview{added: 0, removed: 0}), do: "no textual changes"

  defp changed(%Preview{added: added, removed: removed}),
    do: "#{lines(added)} added, #{removed} removed"

  @spec lines(non_neg_integer()) :: String.t()
  defp lines(1), do: "1 line"
  defp lines(count), do: "#{count} lines"

  # The question the answer keys answer, naming the operation and the exact path, so an answer is to this file.
  @spec approval_question(Entry.t()) :: String.t()
  defp approval_question(
         %Entry{approval: %PendingApproval{approval: %{preview: preview}}} = entry
       ) do
    entry
    |> Entry.operation()
    |> question(preview)
    |> bound_text()
  end

  @spec question(Entry.operation(), Preview.t()) :: String.t()
  defp question(:create, preview), do: "Create #{preview.summary}?"
  defp question(:write, preview), do: "Write #{preview.summary}?"
  defp question(:edit, preview), do: "Edit #{preview.summary}?"
  defp question(:change, preview), do: "Change #{preview.summary}?"
  defp question(:run, _preview), do: "Run this command?"

  defp question(:move_create, preview),
    do: "Create and git init #{preview.summary}, then move chat?"

  defp question(:move_existing, preview),
    do: "Move chat to existing directory #{preview.summary}?"

  defp question(:move_refused, preview), do: "Deny unavailable move to #{preview.summary}?"
  defp question({:use, name}, _preview), do: "Allow #{name}?"

  # A header or question is one wire string; a path is not bounded upstream.
  @spec bound_text(String.t()) :: String.t()
  defp bound_text(text) when byte_size(text) <= @max_request_bytes, do: text

  defp bound_text(text),
    do: String.replace_invalid(binary_part(text, 0, @max_request_bytes - 3)) <> "…"

  @doc "Text cut to what a row shows: at most #{@max_text} characters, ending in an ellipsis when cut."
  @spec fit(String.t()) :: String.t()
  def fit(text) when is_binary(text) do
    if String.length(text) > @max_text,
      do: String.slice(text, 0, @max_text - 1) <> "…",
      else: text
  end

  @doc """
  A view's lines, at most #{@max_view_lines}, each at most #{@max_line_bytes} bytes; a longer view ends with a line that says how many more there are, and a longer line ends in an ellipsis.
  """
  @spec bound([String.t()]) :: [String.t()]
  def bound(lines) when is_list(lines) do
    {shown, rest} = Enum.split(lines, @max_view_lines)
    Enum.map(shown, &cut_line/1) ++ more_lines(length(rest))
  end

  @spec cut_line(String.t()) :: String.t()
  defp cut_line(line) when byte_size(line) <= @max_line_bytes, do: line

  defp cut_line(line),
    do: String.replace_invalid(binary_part(line, 0, @max_line_bytes - 3)) <> "…"

  @spec more_lines(non_neg_integer()) :: [String.t()]
  defp more_lines(0), do: []
  defp more_lines(count), do: ["… #{count} more lines, in the agent view"]

  @spec note(String.t() | nil, String.t()) :: String.t()
  defp note(nil, ""), do: ""
  defp note(title, "") when is_binary(title), do: "#{title} hidden · q returns"
  defp note(nil, query), do: "Filter: #{fit(query)}"
  defp note(title, query), do: "Filter: #{fit(query)} · #{title} hidden · q returns"

  @spec last_children([Tasks.node_t()]) :: MapSet.t(String.t())
  defp last_children(nodes) do
    nodes
    |> Enum.filter(&(&1.depth > 0))
    |> Enum.group_by(& &1.parent)
    |> Enum.map(fn {_parent, children} -> children |> List.last() |> row_id() end)
    |> MapSet.new()
  end

  @doc ~S(A short age: "now", "40s", "4m", "2h", "3d".)
  @spec age(integer()) :: String.t()
  def age(ms) when ms < 5_000, do: "now"
  def age(ms) when ms < 60_000, do: "#{div(ms, 1000)}s"
  def age(ms) when ms < 3_600_000, do: "#{div(ms, 60_000)}m"
  def age(ms) when ms < 86_400_000, do: "#{div(ms, 3_600_000)}h"
  def age(ms), do: "#{div(ms, 86_400_000)}d"
end
