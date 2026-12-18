defmodule MingaEditor.Agent.Tasks do
  @moduledoc """
  Every task Minga is working on, as the editor sees it: one place for the tasks drawer, the modeline's needs-you count and notifications.

  A task is an agent session the editor follows, whichever workspace or tab shows it. The editor feeds every session event through `observe/4`, before it routes the event to the active conversation or a background tab, so a background task's approval is kept here instead of being dropped. Each session remains the authority: an approval answered anywhere is cleared here by the session's `{:approval_resolved, ...}` event, and a late answer is refused by the session.

  Pure: callers pass wall-clock times, and the owning workflow does all process work.
  """

  alias MingaEditor.Agent.PendingApproval
  alias MingaEditor.Agent.Tasks.Entry
  alias MingaEditor.Agent.Tasks.Starting
  alias MingaEditor.Agent.Tasks.Subagent
  alias MingaAgent.Session.JobLedger.Record, as: JobRecord

  @typedoc "A row of the task tree: a task, or a child agent, shell job or service beneath one."
  @type node_t :: %{
          required(:item) => Entry.t() | Starting.t() | JobRecord.t(),
          required(:depth) => non_neg_integer(),
          required(:parent) => pid() | nil,
          required(:parent_seq) => non_neg_integer() | nil,
          optional(:parent_task_id) => String.t() | nil
        }

  @type t :: %__MODULE__{
          entries: %{pid() => Entry.t()},
          starting: %{(reference() | String.t()) => Starting.t()},
          next_seq: non_neg_integer()
        }

  defstruct entries: %{}, starting: %{}, next_seq: 0

  # Rows are ordered needs-you first (docs/design/surfaces.md, "Tasks"), then in the design tokens' state order.
  @state_rank %{
    needs_you: 0,
    working: 1,
    waiting: 2,
    stopped: 3,
    failed: 4,
    done: 5,
    nil: 6
  }

  @doc "No tasks."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc """
  Starts following a session, or updates what is known about one already followed.

  Options: `:title` (the task's goal; a task keeps its first goal), `:parent` (the task that started it, for a child agent), `:model` (the model a child agent runs on) and `:spawn` (how its parent's `task` call started it, `t:Entry.spawn/0`).
  """
  @spec follow(t(), pid(), integer(), keyword()) :: t()
  def follow(%__MODULE__{} = tasks, pid, now, opts \\ []) when is_pid(pid) do
    {tasks, entry} = ensure(tasks, pid, now)

    entry =
      entry
      |> maybe(Keyword.get(opts, :session_id), &Entry.bind_conversation/2)
      |> maybe(Keyword.get(opts, :title), &Entry.name/2)
      |> maybe(Keyword.get(opts, :parent), &Entry.adopt/2)
      |> maybe(Keyword.get(opts, :model), &Entry.put_model/2)
      |> maybe(Keyword.get(opts, :host), &Entry.put_host/2)
      |> maybe(Keyword.get(opts, :remote_token), &Entry.put_remote_token/2)
      |> maybe(spawn_in(tasks, opts), &Entry.put_spawn/2)

    put(tasks, entry)
  end

  # A child belongs to the parent record it started in; a new record on that session does not inherit it.
  @spec spawn_in(t(), keyword()) :: Entry.spawn() | nil
  defp spawn_in(%__MODULE__{entries: entries}, opts) do
    with %{} = spawn <- Keyword.get(opts, :spawn) do
      parent_task =
        case Map.fetch(entries, Keyword.get(opts, :parent)) do
          {:ok, %Entry{task_id: task}} -> task
          :error -> nil
        end

      Map.put(spawn, :parent_task, parent_task)
    end
  end

  @doc """
  Applies one session event.

  A session the editor subscribes to says so first (`{:credentials_status, _}` and `{:connection_changed, _}` are sent to every new subscriber), and that starts following it. Any other event from a session not followed is ignored, so a late event from a session that already stopped, or from a dismissed inline session, cannot bring a task back.
  """
  @spec observe(t(), pid(), term(), integer()) :: t()
  # A parent reports its child's final answer; the child's own entry shows it.
  def observe(
        %__MODULE__{} = tasks,
        parent,
        {:child_agent_settled, session_id, _outcome, text},
        _now
      )
      when is_pid(parent) and is_binary(session_id) and is_binary(text) do
    case child_entry(tasks, parent, session_id) do
      %Entry{} = child -> put(tasks, Entry.settle_child(child, text))
      nil -> tasks
    end
  end

  def observe(%__MODULE__{entries: entries} = tasks, pid, event, now) when is_pid(pid) do
    case Map.fetch(entries, pid) do
      {:ok, entry} -> observe_bound(tasks, entry, Entry.observe(entry, event, now))
      :error -> observe_unfollowed(tasks, pid, event, now)
    end
  end

  @spec observe_bound(t(), Entry.t(), Entry.t()) :: t()
  defp observe_bound(
         %__MODULE__{next_seq: seq} = tasks,
         %Entry{task_id: previous},
         %Entry{task_id: current} = entry
       )
       when is_binary(previous) and previous != current do
    # A new conversation in the same session must not accept activation of the old row.
    put(%{tasks | next_seq: seq + 1}, Entry.renew_row_identity(entry, seq))
  end

  defp observe_bound(tasks, _previous, entry), do: put(tasks, entry)

  @spec observe_unfollowed(t(), pid(), term(), integer()) :: t()
  defp observe_unfollowed(tasks, pid, {kind, _detail} = event, now)
       when kind in [:credentials_status, :connection_changed] do
    {tasks, entry} = ensure(tasks, pid, now)
    put(tasks, Entry.observe(entry, event, now))
  end

  defp observe_unfollowed(tasks, _pid, _event, _now), do: tasks

  @doc "Shows a task the drawer started before its session binds. Returns the tasks and the new row's sequence number."
  @spec start(t(), reference(), String.t(), integer()) :: {t(), non_neg_integer()}
  def start(%__MODULE__{next_seq: seq} = tasks, id, title, now)
      when is_reference(id) and is_binary(title) do
    starting = %Starting{id: id, seq: seq, title: title, started_at: now}
    # A new start clears the starts that failed before it; their reasons were shown on their rows.
    kept = Map.reject(tasks.starting, fn {_id, start} -> Starting.state(start) == :failed end)
    {%{tasks | next_seq: seq + 1, starting: Map.put(kept, id, starting)}, seq}
  end

  @doc "Turns a starting task into the task of the session that bound for it."
  @spec bind(t(), reference(), pid(), integer()) :: t()
  def bind(%__MODULE__{} = tasks, id, session, now) when is_pid(session) do
    case Map.pop(tasks.starting, id) do
      {nil, _starting} ->
        follow(tasks, session, now)

      {%Starting{title: title, seq: seq}, starting} ->
        {tasks, entry} = ensure(%{tasks | starting: starting}, session, now)
        put(tasks, entry |> Entry.name(title) |> Entry.renew_row_identity(seq))
    end
  end

  @doc "Shows that a starting task's session could not start."
  @spec start_failed(t(), reference(), String.t()) :: t()
  def start_failed(%__MODULE__{} = tasks, id, message) do
    case Map.fetch(tasks.starting, id) do
      {:ok, starting} ->
        %{tasks | starting: Map.put(tasks.starting, id, Starting.fail(starting, message))}

      :error ->
        tasks
    end
  end

  @doc "Includes a failed conversation without a task row in the drawer's read-only projection."
  @spec project_failed_conversation(t(), String.t(), String.t(), String.t()) :: t()
  def project_failed_conversation(%__MODULE__{} = tasks, id, title, reason) do
    start = %Starting{id: id, seq: tasks.next_seq, title: title, started_at: nil, failure: reason}
    %{tasks | starting: Map.put(tasks.starting, id, start), next_seq: tasks.next_seq + 1}
  end

  @doc "Names a followed task by its goal, when it has none yet."
  @spec name(t(), pid(), String.t()) :: t()
  def name(%__MODULE__{} = tasks, pid, title),
    do: update_entry(tasks, pid, &Entry.name(&1, title))

  @doc "Carries a task over to the session that replaced its crashed one, at wall-clock time `now`."
  @spec replace(t(), pid(), pid(), integer()) :: t()
  def replace(%__MODULE__{entries: entries} = tasks, old, new, now)
      when is_pid(old) and is_pid(new) do
    case Map.pop(entries, old) do
      {nil, _entries} ->
        tasks

      {entry, entries} ->
        entries =
          entries
          |> Map.put(new, Entry.restart(entry, new, now))
          |> Map.new(fn {pid, child} -> {pid, Entry.reparent(child, old, new)} end)

        %{tasks | entries: entries}
    end
  end

  @doc "Stops following a session that ended."
  @spec forget(t(), pid()) :: t()
  def forget(%__MODULE__{entries: entries} = tasks, pid),
    do: %{tasks | entries: Map.delete(entries, pid)}

  @doc "Stops following every top-level session on a node that disconnected, while keeping remote subagents of surviving parents visibly marked disconnected."
  @spec forget_node(t(), node()) :: t()
  def forget_node(%__MODULE__{entries: entries} = tasks, node) when is_atom(node) do
    updated =
      Enum.reduce(entries, %{}, fn {pid, entry}, acc ->
        cond do
          node(pid) != node ->
            Map.put(acc, pid, entry)

          is_pid(entry.parent) and node(entry.parent) != node ->
            Map.put(acc, pid, Entry.disconnect_remote(entry))

          true ->
            acc
        end
      end)

    %{tasks | entries: updated}
  end

  @doc "Clears a task's approval once its session accepted an answer, or said none is pending."
  @spec resolve_approval(t(), pid(), MingaAgent.ToolApproval.Target.t()) :: t()
  def resolve_approval(%__MODULE__{} = tasks, pid, target),
    do: update_entry(tasks, pid, &Entry.resolve_approval(&1, target))

  @doc "The task a session belongs to."
  @spec fetch(t(), pid()) :: {:ok, Entry.t()} | :error
  def fetch(%__MODULE__{entries: entries}, pid), do: Map.fetch(entries, pid)

  @doc "Fetches only the task still bound to this exact conversation record."
  @spec fetch(t(), pid(), String.t()) :: {:ok, Entry.t()} | :error
  def fetch(%__MODULE__{} = tasks, pid, task_id) when is_binary(task_id) do
    case fetch(tasks, pid) do
      {:ok, %Entry{task_id: ^task_id}} = bound -> bound
      _other -> :error
    end
  end

  @doc "Returns the known goal for this conversation, without consulting the selected session."
  @spec title_for(t(), String.t()) :: String.t() | nil
  def title_for(%__MODULE__{entries: entries}, task_id) when is_binary(task_id) do
    Enum.find_value(entries, fn
      {_pid, %Entry{task_id: ^task_id, title: title}} -> title
      _another_task -> nil
    end)
  end

  @doc """
  Every session with a turn that can be stopped now, with that turn, whichever workspace shows it.
  """
  @spec stoppable(t()) :: [{pid(), Entry.stop_target()}]
  def stoppable(%__MODULE__{entries: entries}) do
    for {pid, %Entry{stop_target: {_, _} = target}} <- entries, do: {pid, target}
  end

  @doc "The running turn of the task `task_id`, with its session, or nil when the task is not running."
  @spec stoppable_task(t(), String.t()) :: {pid(), Entry.stop_target()} | nil
  def stoppable_task(%__MODULE__{entries: entries}, task_id) when is_binary(task_id) do
    Enum.find_value(entries, fn
      {pid, %Entry{task_id: ^task_id, stop_target: {_, _} = target}} -> {pid, target}
      _other -> nil
    end)
  end

  @doc "The approval a task is waiting on, bound to its session."
  @spec approval(t(), pid()) :: PendingApproval.t() | nil
  def approval(%__MODULE__{entries: entries}, pid) do
    case Map.fetch(entries, pid) do
      {:ok, %Entry{approval: approval}} -> approval
      :error -> nil
    end
  end

  @doc """
  Whether the task of `pid` started or stopped needing you between `before` and `now`.

  `:started` when it needs you now and did not before (it was not followed, or it was in another state); `:ended` when it needed you before and no longer does; `:unchanged` otherwise. A task that keeps needing you, for example a question that arrives while an approval is pending, is `:unchanged`, so it alerts once.
  """
  @spec attention(t(), t(), pid()) :: :started | :ended | :unchanged
  def attention(%__MODULE__{} = before, %__MODULE__{} = now, pid) when is_pid(pid) do
    was? = needs_you?(before, pid)
    is? = needs_you?(now, pid)

    cond do
      is? and not was? -> :started
      was? and not is? -> :ended
      true -> :unchanged
    end
  end

  @doc "Records the \"needs you\" alert just posted for the task of `pid`."
  @spec post_alert(t(), pid(), <<_::128>>) :: t()
  def post_alert(%__MODULE__{} = tasks, pid, <<_::128>> = id),
    do: update_entry(tasks, pid, &Entry.post_alert(&1, id))

  @doc "Records that the alert posted for the task of `pid` was withdrawn."
  @spec withdraw_alert(t(), pid()) :: t()
  def withdraw_alert(%__MODULE__{} = tasks, pid),
    do: update_entry(tasks, pid, &Entry.withdraw_alert/1)

  @doc "The identity of the alert posted for the task of `pid` and not withdrawn yet, or nil."
  @spec posted_alert(t(), pid()) :: <<_::128>> | nil
  def posted_alert(%__MODULE__{entries: entries}, pid) do
    case Map.fetch(entries, pid) do
      {:ok, %Entry{alert: {:posted, id}}} -> id
      _none -> nil
    end
  end

  @doc "The session of the task alert `id` was posted for, posted or withdrawn since, while the task is followed."
  @spec alerted_session(t(), <<_::128>>) :: {:ok, pid()} | :error
  def alerted_session(%__MODULE__{entries: entries}, <<_::128>> = id) do
    Enum.find_value(entries, :error, fn
      {pid, %Entry{alert: {_posted_or_withdrawn, ^id}}} -> {:ok, pid}
      _other -> nil
    end)
  end

  @doc """
  The tasks that have a task id, in drawer order, as the switcher groups Minga's changes under them: the id, the title and the state word (empty for a task that has not started work).
  """
  @spec with_task_ids(t()) :: [%{id: String.t(), title: String.t(), state: String.t()}]
  def with_task_ids(%__MODULE__{} = tasks) do
    for %{item: %Entry{task_id: id} = entry} <- tree(tasks), is_binary(id) do
      %{id: id, title: Entry.title(entry), state: state_word(Entry.state(entry))}
    end
  end

  @spec state_word(Entry.state() | nil) :: String.t()
  defp state_word(nil), do: ""
  defp state_word(state), do: Minga.Design.Tokens.state_word(state)

  @doc "How many tasks need you."
  @spec needs_you_count(t()) :: non_neg_integer()
  def needs_you_count(%__MODULE__{} = tasks) do
    Enum.count(tree(tasks), &attention_node?/1)
  end

  @doc "Whether a visible row needs attention, including a task that could not start."
  @spec attention_node?(node_t()) :: boolean()
  def attention_node?(%{item: %Starting{} = start}), do: Starting.state(start) == :failed
  def attention_node?(node), do: node_state(node) == :needs_you

  @doc "How many tasks and child agents show each state, for the drawer header. Shell jobs are rows, not tasks, so they are not counted."
  @spec counts(t()) :: %{Entry.state() => pos_integer()}
  def counts(%__MODULE__{} = tasks) do
    tasks
    |> tree()
    |> Enum.reject(&match?(%{item: %JobRecord{}}, &1))
    |> Enum.map(&node_state/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.frequencies()
  end

  @doc """
  The tasks as a tree, flattened in display order.

  Top-level tasks come needs-you first, then working, waiting, stopped, failed and done, the most recently changed first within a state. Each task is followed by its child agents, oldest first, then the shell jobs and services its session runs, oldest first, all at depth 1. A session without a goal yet (`Entry.goal?/1`) is not shown.
  """
  @spec tree(t()) :: [node_t()]
  def tree(%__MODULE__{starting: starting} = tasks) do
    shown = shown(tasks)
    children = Enum.group_by(Map.values(shown), & &1.parent)

    shown
    |> Map.values()
    |> Enum.filter(&root?(&1, shown))
    |> Enum.concat(Map.values(starting))
    |> Enum.sort_by(&sort_key/1)
    |> Enum.flat_map(fn
      %Starting{} = start ->
        [%{item: start, depth: 0, parent: nil, parent_seq: nil}]

      entry ->
        [%{item: entry, depth: 0, parent: nil, parent_seq: nil} | subagent_nodes(entry, children)]
    end)
  end

  @doc "True when there is no task to show: no session with a goal and no task starting."
  @spec empty?(t()) :: boolean()
  def empty?(%__MODULE__{starting: starting} = tasks),
    do: map_size(shown(tasks)) == 0 and map_size(starting) == 0

  @doc "Whether the task is waiting for an approval, question, or save."
  @spec needs_you?(t(), pid()) :: boolean()
  def needs_you?(%__MODULE__{entries: entries}, pid) do
    case Map.fetch(entries, pid) do
      {:ok, entry} -> Entry.state(entry) == :needs_you
      :error -> false
    end
  end

  @spec shown(t()) :: %{pid() => Entry.t()}
  defp shown(%__MODULE__{entries: entries}),
    do: Map.filter(entries, fn {_pid, entry} -> Entry.goal?(entry) end)

  @spec subagent_nodes(Entry.t(), %{(pid() | nil) => [Entry.t()]}) :: [node_t()]
  defp subagent_nodes(%Entry{pid: pid, seq: seq, task_id: task, jobs: jobs}, children) do
    children
    |> Map.get(pid, [])
    |> Enum.sort_by(&admission/1)
    |> Enum.concat(jobs)
    |> Enum.map(fn item ->
      %{item: item, depth: 1, parent: pid, parent_seq: seq, parent_task_id: task}
    end)
  end

  @spec node_state(node_t()) :: Entry.state() | nil
  defp node_state(%{item: %Entry{} = entry}), do: Entry.state(entry)
  defp node_state(%{item: %Starting{} = start}), do: Starting.state(start)
  defp node_state(%{item: %JobRecord{}}), do: :working

  @spec root?(Entry.t(), %{pid() => Entry.t()}) :: boolean()
  defp root?(%Entry{parent: nil}, _entries), do: true
  defp root?(%Entry{parent: parent}, entries), do: not Map.has_key?(entries, parent)

  @spec sort_key(Entry.t() | Starting.t()) :: {non_neg_integer(), integer(), integer()}
  defp sort_key(%Starting{} = start),
    do: {Map.fetch!(@state_rank, Starting.state(start)), -(start.started_at || 0), -start.seq}

  defp sort_key(entry),
    do: {Map.fetch!(@state_rank, Entry.state(entry)), -entry.changed_at, -entry.seq}

  @spec ensure(t(), pid(), integer()) :: {t(), Entry.t()}
  defp ensure(%__MODULE__{entries: entries, next_seq: seq} = tasks, pid, now) do
    case Map.fetch(entries, pid) do
      {:ok, entry} -> {tasks, entry}
      :error -> {%{tasks | next_seq: seq + 1}, Entry.new(pid, seq, now)}
    end
  end

  @doc """
  The child agents a parent task started with `task`, oldest first, as the subagent peek shows them.
  """
  @spec subagents(t(), Entry.t()) :: [Subagent.t()]
  def subagents(%__MODULE__{entries: entries}, %Entry{pid: parent, task_id: task} = parent_entry) do
    entries
    |> Map.values()
    |> Enum.filter(
      &match?(
        %Entry{parent: ^parent, spawn: %{child_id: id, parent_task: ^task}} when is_binary(id),
        &1
      )
    )
    |> Enum.sort_by(&admission/1)
    |> Enum.map(&Subagent.from_entry(&1, parent_entry))
  end

  # Children start concurrently, so the editor may hear of them in any order.
  # The parent's ledger numbers ids in admission order ("agent-1", "agent-2", ...), so shorter ids come first.
  # A child without a ledger id keeps the order the editor followed it in.
  @spec admission(Entry.t()) :: {non_neg_integer(), String.t(), non_neg_integer()}
  defp admission(%Entry{spawn: %{child_id: id}, seq: seq}) when is_binary(id),
    do: {byte_size(id), id, seq}

  defp admission(%Entry{seq: seq}), do: {0, "", seq}

  @doc "The child agent the subagent peek names, while its parent task and the child are both followed."
  @spec subagent(t(), Subagent.identity()) :: Subagent.t() | nil
  def subagent(%__MODULE__{} = tasks, identity) do
    case exact_child_entries(tasks, identity) do
      {child, parent} -> Subagent.from_entry(child, parent)
      nil -> nil
    end
  end

  @doc "Captures the parent route and the exact published child the peek is displaying."
  @spec child_action(t(), Subagent.identity()) ::
          {pid(), MingaAgent.Session.child_action_target()} | nil
  def child_action(%__MODULE__{} = tasks, {_task, id, pid} = identity) do
    case exact_child_entries(tasks, identity) do
      {_child, %Entry{pid: parent}} -> {parent, {id, pid}}
      nil -> nil
    end
  end

  @spec exact_child_entries(t(), Subagent.identity()) :: {Entry.t(), Entry.t()} | nil
  defp exact_child_entries(%__MODULE__{entries: entries}, {task, id, pid}) do
    with %Entry{parent: parent, spawn: %{child_id: ^id, parent_task: ^task}} = child <-
           Map.get(entries, pid),
         %Entry{task_id: ^task} = parent <- Map.get(entries, parent) do
      {child, parent}
    else
      _unavailable -> nil
    end
  end

  @spec child_entry(t(), pid(), String.t()) :: Entry.t() | nil
  defp child_entry(%__MODULE__{entries: entries}, parent, session_id) do
    Enum.find_value(entries, fn
      {_pid, %Entry{parent: ^parent, spawn: %{session_id: ^session_id}} = child} -> child
      _other -> nil
    end)
  end

  @spec put(t(), Entry.t()) :: t()
  defp put(%__MODULE__{entries: entries} = tasks, %Entry{pid: pid} = entry),
    do: %{tasks | entries: Map.put(entries, pid, entry)}

  @spec update_entry(t(), pid(), (Entry.t() -> Entry.t())) :: t()
  defp update_entry(%__MODULE__{entries: entries} = tasks, pid, fun) do
    case Map.fetch(entries, pid) do
      {:ok, entry} -> put(tasks, fun.(entry))
      :error -> tasks
    end
  end

  @spec maybe(Entry.t(), term(), (Entry.t(), term() -> Entry.t())) :: Entry.t()
  defp maybe(entry, nil, _fun), do: entry
  defp maybe(entry, value, fun), do: fun.(entry, value)
end
