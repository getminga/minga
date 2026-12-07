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
  alias MingaEditor.Agent.Tasks
  alias MingaEditor.Agent.TaskFiles
  alias MingaEditor.Agent.TaskOutput
  alias MingaEditor.Agent.Tasks.Entry
  alias MingaEditor.Agent.Tasks.Starting
  alias MingaEditor.Agent.Tasks.Subagent
  alias MingaAgent.Session.JobLedger.Record, as: JobRecord
  alias MingaEditor.RenderModel.UI.EmptyStateBuilder
  alias MingaEditor.Shell.Traditional.Drawers

  @approval_actions [
    {"y", "Approve once"},
    {"a", "Always for this session"},
    {"t", "This turn"},
    {"n", "Deny"},
    {"=", "Show diff"},
    {"↩", "Open conversation"}
  ]

  @save_wait_actions [{"↩", "Open conversation"}, {"x", "Stop"}]

  # Each state offers its one relevant action (docs/design/surfaces.md, "Tasks").
  @state_actions %{
    working: [{"i", "Inspect"}, {"↩", "Open"}],
    waiting: [{"r", "Retry now"}],
    failed: [{"o", "Output"}, {"r", "Retry"}],
    stopped: [{"r", "Continue"}, {"o", "Output"}],
    done: [{"↩", "Review"}]
  }

  @list_hints [
    {"/", "Filter"},
    {"j/k", "move"},
    {"↩", "open"},
    {"c", "new task"},
    {"x", "stop"},
    {"q", "close"}
  ]
  @diff_hints [
    {"y", "once"},
    {"a", "always"},
    {"t", "this turn"},
    {"n", "deny"},
    {"]h", "next"},
    {"esc", "back"}
  ]

  # The empty state (docs/design/surfaces.md, "Tasks"; board Batch1_minga_tasks_empty): what happened, why, next steps.
  @empty_title "No one's at the table yet."
  @empty_why "Give Minga a task. Each one gets its own conversation, review and place in the modeline."
  @empty_steps [
    {:agent_new_task, "New task", "c"},
    {:agent_session_history, "Resume an earlier session"}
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

  @doc "Builds the drawer with the frame's effective keyboard focus and covered title."
  @spec build(
          Tasks.t(),
          Drawers.t(),
          integer(),
          boolean(),
          String.t() | nil,
          map(),
          TaskOutput.width()
        ) ::
          TasksDrawer.t()
  def build(
        %Tasks{} = tasks,
        %Drawers{} = drawers,
        now,
        focused?,
        covered_title,
        conversations \\ %{},
        width \\ nil
      )
      when is_integer(now) do
    if Drawers.showing?(drawers, :tasks) do
      nodes = visible_nodes(tasks, drawers.task_filter)
      selected = selected_id(nodes, drawers.selected)
      view = current_view(tasks, drawers.view)
      empty = list_empty(nodes, drawers)

      %TasksDrawer{
        visible?: true,
        focused?: focused?,
        note: note(covered_title, drawers.task_filter),
        counts: counts(tasks),
        rows: rows(nodes, selected, now),
        hints: if(focused?, do: hints(view, empty, drawers.task_filter), else: []),
        prompt: prompt(tasks, drawers.pending),
        empty: empty
      }
      |> with_view(tasks, view, {drawers.offset, drawers.reference}, now, conversations, width)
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

  @doc "The task a row belongs to: the row's own task, or a foreground subagent's parent task."
  @spec owner_for(Tasks.t(), String.t() | nil) :: Entry.t() | nil
  def owner_for(%Tasks{} = tasks, row_id) when is_binary(row_id) do
    Enum.find_value(Tasks.tree(tasks), fn node ->
      if row_id(node) == row_id, do: owner(tasks, node)
    end)
  end

  def owner_for(%Tasks{}, nil), do: nil

  @spec owner(Tasks.t(), Tasks.node_t()) :: Entry.t() | nil
  defp owner(_tasks, %{item: %Entry{} = entry}), do: entry

  defp owner(tasks, %{item: %Subagent{}, parent: parent}) do
    case Tasks.fetch(tasks, parent) do
      {:ok, entry} -> entry
      :error -> nil
    end
  end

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

  @doc "Resolves an Inspect action without dropping a foreground child's invocation."
  @spec inspect_target(Tasks.t(), String.t() | nil) ::
          Entry.t() | {pid(), MingaAgent.SessionManager.foreground_identity()} | nil
  def inspect_target(%Tasks{}, nil), do: nil

  def inspect_target(%Tasks{} = tasks, row_id) when is_binary(row_id) do
    case Enum.find(Tasks.tree(tasks), &(row_id(&1) == row_id)) do
      %{item: %Entry{} = entry} ->
        entry

      %{item: %Subagent{invocation_key: {_, _, _} = key}, parent: parent, parent_task_id: task}
      when is_binary(task) ->
        {parent, {task, key}}

      _missing ->
        nil
    end
  end

  @doc """
  The lines a request's diff view shows: what it asks, then the preview's lines, within `bound/1`.

  The drawer's scrolling, change jumps and the view itself all read these lines, so they agree on what is on screen.
  """
  @spec diff_lines(Entry.t()) :: [String.t()]
  def diff_lines(%Entry{} = entry) do
    case entry.approval do
      %PendingApproval{approval: %{preview: preview}} -> bound(preview.lines)
      nil -> []
    end
  end

  @doc "The reading rows of a task's retained output record."
  @spec output_lines(Entry.t()) :: [String.t()]
  def output_lines(%Entry{} = entry), do: Enum.map(TaskOutput.rows(entry), &elem(&1, 0))

  @doc "The identity of a tree node, as rows and clicks carry it."
  @spec row_id(Tasks.node_t()) :: String.t()
  def row_id(%{item: %Entry{seq: seq}}), do: "t#{seq}"
  def row_id(%{item: %Starting{id: id}}) when is_binary(id), do: "failed-conversation:" <> id
  def row_id(%{item: %Starting{seq: seq}}), do: "t#{seq}"

  def row_id(%{item: %Subagent{invocation_key: key}, parent_seq: seq, parent_task_id: task})
      when is_integer(seq) and not is_nil(key) do
    digest = :crypto.hash(:sha256, :erlang.term_to_binary({task, key}))
    "t#{seq}.i.#{Base.url_encode64(digest, padding: false)}"
  end

  def row_id(%{item: %Subagent{id: id}, parent_seq: seq}) when is_integer(seq),
    do: "t#{seq}.#{id}"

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

  defp matches?(%{item: %Subagent{} = child}, query),
    do: matches_text?([child.title, child.brief, state_text(child.state)], query)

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

  @spec rows([Tasks.node_t()], String.t() | nil, integer()) :: [Row.t()]
  defp rows(nodes, selected, now) do
    last_children = last_children(nodes)

    Enum.map(nodes, fn node ->
      id = row_id(node)
      row(node, id, id == selected, MapSet.member?(last_children, id), now)
    end)
  end

  @spec row(Tasks.node_t(), String.t(), boolean(), boolean(), integer()) :: Row.t()
  defp row(%{item: %Entry{} = entry, depth: depth}, id, selected?, last?, now) do
    state = Entry.state(entry)

    %Row{
      id: id,
      depth: depth,
      last?: last?,
      state: state,
      title: fit(Entry.title(entry)),
      words: fit(Entry.words(entry, now)),
      age: age(now - entry.changed_at),
      detail: detail(state, entry, selected?),
      actions: actions(state, entry, selected?),
      approval_offer:
        if(selected? and request_fits?(entry), do: PendingApproval.offer(entry.approval), else: 0),
      selected?: selected?
    }
  end

  defp row(%{item: %Starting{} = start}, id, selected?, _last?, now) do
    %Row{
      id: id,
      state: Starting.state(start),
      title: fit(start.title),
      words: fit(Starting.words(start)),
      age: if(start.started_at, do: age(now - start.started_at), else: ""),
      actions: if(is_binary(start.id), do: [{"↩", "Open conversation"}], else: []),
      selected?: selected?
    }
  end

  defp row(
         %{item: %Subagent{} = subagent, depth: depth, parent_task_id: task},
         id,
         selected?,
         last?,
         now
       ) do
    %Row{
      id: id,
      depth: depth,
      last?: last?,
      state: subagent.state,
      title: fit(subagent.title),
      words: Tokens.state_word(subagent.state),
      age: age(now - subagent.changed_at),
      actions: child_actions(task, subagent.invocation_key),
      selected?: selected?
    }
  end

  defp row(%{item: %JobRecord{} = job, depth: depth}, id, selected?, last?, now) do
    %Row{
      id: id,
      depth: depth,
      last?: last?,
      state: :working,
      title: fit(job_title(job)),
      words: job_words(job),
      age: age(now - DateTime.to_unix(job.started_at, :millisecond)),
      actions: [{"x", "Stop"}],
      selected?: selected?
    }
  end

  # A service shows its name; a job shows the first line of its command.
  @spec job_title(JobRecord.t()) :: String.t()
  defp job_title(%JobRecord{name: name}) when is_binary(name), do: name
  defp job_title(%JobRecord{command: command}), do: first_line(command)

  @doc ~S(What a running shell job or service is doing, in words: "Job · job-3", "Service · ready · job-4".)
  @spec job_words(JobRecord.t()) :: String.t()
  def job_words(%JobRecord{name: nil, id: id}), do: "Job · #{id}"

  def job_words(%JobRecord{readiness: readiness, id: id}) do
    case readiness do
      :none -> "Service · #{id}"
      :waiting -> "Service · starting · #{id}"
      :ready -> "Service · ready · #{id}"
      :timed_out -> "Service · not ready · #{id}"
    end
  end

  @spec first_line(String.t()) :: String.t()
  defp first_line(text), do: text |> String.split("\n", parts: 2) |> hd() |> String.trim()

  @spec child_actions(String.t() | nil, MingaAgent.Tool.Invocation.key() | nil) ::
          [TasksDrawer.hint()]
  defp child_actions(task, {_, _, _}) when is_binary(task), do: [{"i", "Inspect"}]
  defp child_actions(_task, _key), do: []

  # The needs-you row expands, while selected, to show what it is asking.
  @spec detail(Entry.state() | nil, Entry.t(), boolean()) :: [String.t()]
  defp detail(:needs_you, entry, true) do
    case Entry.request(entry) do
      nil ->
        []

      request ->
        if request_fits?(entry),
          do: [request],
          else: ["Open the task to inspect its request."]
    end
  end

  defp detail(_state, _entry, _selected?), do: []

  @spec request_fits?(Entry.t()) :: boolean()
  defp request_fits?(entry) do
    case Entry.request(entry) do
      request when is_binary(request) -> byte_size(request) in 1..@max_request_bytes
      nil -> false
    end
  end

  # A task that waits for you to save a file asks nothing to answer here: you save the file, or stop the task.
  @spec actions(Entry.state() | nil, Entry.t(), boolean()) :: [TasksDrawer.hint()]
  defp actions(:needs_you, %Entry{approval: %PendingApproval{}} = entry, true) do
    if request_fits?(entry), do: @approval_actions, else: [{"↩", "Open conversation"}]
  end

  defp actions(:needs_you, %Entry{approval: %PendingApproval{}}, false), do: []

  defp actions(:needs_you, %Entry{question: {_, _}}, _selected?),
    do: [{"↩", "Answer"}, {"x", "Stop"}]

  defp actions(:needs_you, %Entry{approval: nil}, _selected?), do: @save_wait_actions
  defp actions(state, _entry, _selected?), do: Map.get(@state_actions, state, [])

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
    do: @filter_hints ++ [{"c", "new task"}, {"q", "close"}]

  defp hints(:list, _empty, query) when query != "",
    do: @filter_hints ++ Enum.drop(@list_hints, 1)

  defp hints(:list, %EmptyList{}, ""), do: [{"/", "Filter"} | @empty_hints]
  defp hints(:list, nil, ""), do: @list_hints
  defp hints({:diff, _row, _offer}, _empty, _query), do: @diff_hints
  defp hints({:output, _row}, _empty, _query), do: []

  @spec list_empty([Tasks.node_t()], Drawers.t()) :: EmptyList.t() | nil
  defp list_empty([], %Drawers{task_filter: ""} = drawers), do: empty_list(drawers.empty_selected)

  defp list_empty([], %Drawers{}),
    do: %EmptyList{title: "No matching tasks.", why: "Esc clears the filter."}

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
          map(),
          TaskOutput.width()
        ) ::
          TasksDrawer.t()
  defp with_view(drawer, tasks, {:diff, row, offer}, {offset, _}, now, _conversations, _width) do
    entry = entry_for(tasks, row)
    set_view(%{drawer | key_offer: offer}, :diff, entry, diff_lines(entry), offset, now)
  end

  defp with_view(drawer, tasks, {:output, row}, {offset, reference}, now, conversations, width) do
    entry = entry_for(tasks, row)
    conversation = Map.get(conversations, entry.task_id)
    rows = TaskOutput.rows(entry, conversation, width)
    lines = Enum.map(rows, &elem(&1, 0))
    offset = min(offset, max(length(lines) - 1, 0))
    offer = TaskOutput.offer(entry, {offset, reference}, conversation, rows)
    state = Entry.state(entry)

    location =
      case offer.location do
        {path, _, line, _source_line} -> "Open #{path}:#{line}"
        nil -> "No valid local file:line in the remaining output"
      end

    summary = if state == :failed, do: "◆ Failed", else: Entry.words(entry, now)
    summary = "#{summary} · #{fit(Entry.title(entry))}"

    summary =
      if state == :failed and not offer.ask?, do: "#{summary} · Ask unavailable", else: summary

    actions =
      for {true, action} <- [
            {offer.retry?, {"r", "Retry"}},
            {offer.ask?, {"f", "Ask Minga to fix"}},
            {not is_nil(offer.location), {"↩", "Open file:line"}}
          ],
          do: action

    navigation = if drawer.focused?, do: [{"j/k", "scroll"}, {"q", "Back"}], else: [{"q", "Back"}]
    hints = actions ++ navigation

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

  defp with_view(drawer, _tasks, :list, _position, _now, _conversations, _width), do: drawer

  @spec set_view(
          TasksDrawer.t(),
          :diff | :output,
          Entry.t(),
          [String.t()],
          non_neg_integer(),
          integer()
        ) ::
          TasksDrawer.t()
  defp set_view(drawer, kind, entry, lines, offset, now) do
    %{
      drawer
      | view: kind,
        view_title: view_title(kind, entry, now),
        view_lines: lines,
        view_offset: min(offset, max(length(lines) - 1, 0))
    }
  end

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

  @spec view_title(:diff, Entry.t(), integer()) :: String.t()
  defp view_title(:diff, entry, _now) do
    request = Entry.request(entry) || Entry.words(entry, 0)
    title = "#{fit(Entry.title(entry))} · #{request}"
    if byte_size(title) <= @max_request_bytes, do: title, else: request
  end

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
  defp more_lines(count), do: ["… #{count} more lines, in the conversation"]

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
