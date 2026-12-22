defmodule MingaAgent.Session.ChildLedger.Record do
  @moduledoc """
  One child agent as its parent Session knows it.

  A child is admitted `:queued`, runs while a slot is free, and ends with an outcome after each request it was given. Its session stays open after it ends, so a follow-up message moves it back to `:queued` and then `:running`. Each end leaves the child's final answer in `output` and a pending notice for the parent agent.

  `MingaAgent.Session.ChildLedger` is the only caller of the transitions.
  """

  alias MingaAgent.Subagent.AgentType

  @typedoc "Stable child identifier, unique within the parent conversation."
  @type id :: String.t()

  @typedoc "How a child's latest request ended."
  @type outcome :: :completed | :failed | :cancelled

  @typedoc "Child lifecycle status."
  @type status :: :queued | :running | {:ended, outcome()}

  @typedoc "Delivery state of the latest result for the parent agent."
  @type notice :: :none | :pending | :delivered

  @type t :: %__MODULE__{
          id: id(),
          agent: AgentType.t(),
          task: String.t(),
          context: String.t(),
          call: MingaAgent.Tool.Invocation.key() | nil,
          host: :auto | :local | {:remote, String.t()},
          platform: :any | :linux | :macos,
          worktree: boolean() | nil,
          remote_host: String.t() | nil,
          worktree_path: String.t() | nil,
          branch: String.t() | nil,
          status: status(),
          prompt: String.t() | nil,
          runner: pid() | nil,
          session_id: String.t() | nil,
          model: String.t() | nil,
          output: String.t() | nil,
          started_at: DateTime.t(),
          finished_at: DateTime.t() | nil,
          notice: notice(),
          pending_notice_count: non_neg_integer(),
          run_seq: pos_integer()
        }

  @enforce_keys [:id, :agent, :task, :context, :started_at]
  defstruct [
    :id,
    :agent,
    :task,
    :context,
    :started_at,
    :call,
    :runner,
    :session_id,
    :model,
    :output,
    :finished_at,
    host: :auto,
    platform: :any,
    worktree: nil,
    remote_host: nil,
    worktree_path: nil,
    branch: nil,
    prompt: nil,
    status: :queued,
    notice: :none,
    pending_notice_count: 0,
    run_seq: 1
  ]

  @doc "Builds a queued child for an admitted task. `call` is the `task` tool call that started it, when one did."
  @spec admit(
          id(),
          AgentType.t(),
          String.t(),
          String.t(),
          MingaAgent.Tool.Invocation.key() | nil,
          DateTime.t(),
          keyword()
        ) :: t()
  def admit(id, agent, task, context, call, %DateTime{} = now, opts \\ [])
      when is_binary(id) and is_binary(task) and is_binary(context) and is_list(opts) do
    %__MODULE__{
      id: id,
      agent: agent,
      task: task,
      context: context,
      call: call,
      started_at: now,
      host: Keyword.get(opts, :host, :auto),
      platform: Keyword.get(opts, :platform, :any),
      worktree: Keyword.get(opts, :worktree),
      run_seq: Keyword.get(opts, :run_seq, 1)
    }
  end

  @doc "Marks a queued child running. The prompt it was queued with is handed to the caller and cleared."
  @spec run(t()) :: {String.t() | nil, t()}
  def run(%__MODULE__{status: :queued, prompt: prompt} = record),
    do: {prompt, %{record | status: :running, prompt: nil}}

  @doc "Records the runner that drives the child and the session it started."
  @spec attach(t(), pid(), String.t(), String.t() | nil, map()) :: t()
  def attach(%__MODULE__{} = record, runner, session_id, model, meta \\ %{})
      when is_pid(runner) and is_binary(session_id) and is_map(meta) do
    %{
      record
      | runner: runner,
        session_id: session_id,
        model: model,
        remote_host: Map.get(meta, :remote_host, record.remote_host),
        worktree_path: Map.get(meta, :worktree_path, record.worktree_path),
        branch: Map.get(meta, :branch, record.branch)
    }
  end

  @doc "Binds the runner process before the queued child starts. Non-queued or already-bound records are unchanged."
  @spec bind_runner(t(), pid()) :: t()
  def bind_runner(%__MODULE__{status: :queued, runner: nil} = record, runner) when is_pid(runner),
    do: %{record | runner: runner}

  def bind_runner(%__MODULE__{} = record, _runner), do: record

  @doc """
  Records how the child's latest request ended, with its final answer, and owes the parent a notice.

  A child that already ended is unchanged, so exactly one end takes effect per request.
  """
  @spec settle(t(), outcome(), String.t(), DateTime.t()) :: t()
  def settle(%__MODULE__{status: status} = record, outcome, output, %DateTime{} = now)
      when status in [:queued, :running] and outcome in [:completed, :failed, :cancelled] and
             is_binary(output) do
    %{
      record
      | status: {:ended, outcome},
        prompt: nil,
        output: output,
        finished_at: now,
        notice: :pending,
        pending_notice_count: record.pending_notice_count + 1
    }
  end

  def settle(%__MODULE__{} = record, _outcome, _output, _now), do: record

  @doc "Queues a follow-up for an ended child that still has its session, preserving any unconsumed notice and recording its new run sequence."
  @spec follow_up(t(), String.t(), pos_integer()) :: t()
  def follow_up(%__MODULE__{status: {:ended, _outcome}} = record, prompt, run_seq)
      when is_binary(prompt) and is_integer(run_seq) and run_seq >= 1,
      do: %{record | status: :queued, prompt: prompt, finished_at: nil, run_seq: run_seq}

  @doc "Marks one pending notice delivered. Other notice states are unchanged."
  @spec deliver_notice(t()) :: t()
  def deliver_notice(%__MODULE__{pending_notice_count: count} = record) when count > 1,
    do: %{record | pending_notice_count: count - 1, notice: :pending}

  def deliver_notice(%__MODULE__{pending_notice_count: 1} = record),
    do: %{record | pending_notice_count: 0, notice: :delivered}

  def deliver_notice(%__MODULE__{status: {:ended, _outcome}, notice: :pending} = record),
    do: %{record | notice: :delivered}

  def deliver_notice(%__MODULE__{} = record), do: record

  @doc "Returns true while the child owes at least one pending notice to the parent."
  @spec pending_notice?(t()) :: boolean()
  def pending_notice?(%__MODULE__{pending_notice_count: count}) when count > 0, do: true
  def pending_notice?(%__MODULE__{status: {:ended, _outcome}, notice: :pending}), do: true
  def pending_notice?(%__MODULE__{}), do: false

  @doc "Returns true while the child occupies a running slot."
  @spec running?(t()) :: boolean()
  def running?(%__MODULE__{status: :running}), do: true
  def running?(%__MODULE__{}), do: false

  @doc "Returns true once the child's latest request has ended."
  @spec ended?(t()) :: boolean()
  def ended?(%__MODULE__{status: {:ended, _outcome}}), do: true
  def ended?(%__MODULE__{}), do: false

  @doc "Returns true when the record may be evicted: it ended and owes no notice. Evicting it ends any session it still holds."
  @spec evictable?(t()) :: boolean()
  def evictable?(%__MODULE__{status: {:ended, _outcome}, notice: notice, pending_notice_count: 0})
      when notice != :pending,
      do: true

  def evictable?(%__MODULE__{}), do: false

  @doc "Returns the user-visible status name."
  @spec status_name(t()) :: :queued | :running | outcome()
  def status_name(%__MODULE__{status: {:ended, outcome}}), do: outcome
  def status_name(%__MODULE__{status: status}), do: status

  @doc "Returns the first line of the task, bounded for one-line displays."
  @spec title(t()) :: String.t()
  def title(%__MODULE__{task: task}) do
    line = task |> String.split("\n", parts: 2) |> hd() |> String.trim()
    if String.length(line) > 80, do: String.slice(line, 0, 77) <> "...", else: line
  end
end
