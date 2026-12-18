defmodule MingaEditor.Agent.Tasks.Subagent do
  @moduledoc """
  A child agent as the subagent peek shows it: one the parent task started with its `task` tool.

  The child is a task of its own (`MingaEditor.Agent.Tasks.Entry`, with `parent` and `spawn` set); this is a read-only view of that entry. The peek names a child by its parent task and the id the parent knows it by (`identity/0`), and treats the children one `task` call started as siblings.
  """

  alias MingaAgent.Tool.Invocation
  alias MingaEditor.Agent.Tasks.Entry

  @typedoc "The state a child shows in the peek."
  @type state :: :working | :done | :failed | :stopped

  @typedoc "How many of a call's children have reported back, of how many it started."
  @type reports :: {received :: non_neg_integer(), started :: pos_integer()}

  @typedoc "A child by its parent task, ledger slot, and exact hosted Session."
  @type identity :: {parent_task :: String.t(), child_id :: String.t(), session :: pid()}

  @type t :: %__MODULE__{
          id: String.t(),
          pid: pid(),
          call: Invocation.key() | nil,
          entry_id: pos_integer() | nil,
          title: String.t(),
          brief: String.t(),
          host: String.t() | nil,
          state: state(),
          started_at: integer(),
          changed_at: integer(),
          result: String.t() | nil
        }

  @enforce_keys [:id, :pid, :title, :state, :started_at, :changed_at]
  defstruct @enforce_keys ++ [:call, :entry_id, :result, host: nil, brief: ""]

  @doc "Views a child entry, finding the parent transcript row its `task` call drew."
  @spec from_entry(Entry.t(), Entry.t()) :: t()
  def from_entry(%Entry{spawn: %{child_id: id} = spawn} = child, %Entry{task_calls: calls}) do
    %__MODULE__{
      id: id,
      pid: child.pid,
      call: spawn.call,
      entry_id: Map.get(calls, spawn.call),
      title: Entry.title(child),
      brief: spawn.brief,
      host: child.host,
      state: state(Entry.state(child)),
      started_at: child.started_at,
      changed_at: child.changed_at,
      result: spawn.result
    }
  end

  @doc "Lists the children the same `task` call started as the child `id`, in the order it started them."
  @spec siblings([t()], {String.t(), pid()}) :: [t()]
  def siblings(subagents, {id, pid}) do
    case Enum.find(subagents, &match?(%__MODULE__{id: ^id, pid: ^pid}, &1)) do
      %__MODULE__{} = child -> Enum.filter(subagents, &(group(&1) == group(child)))
      nil -> []
    end
  end

  @doc "Groups the children by the `task` call that started them, in the order the calls started."
  @spec calls([t()]) :: [[t(), ...]]
  def calls(subagents) do
    subagents
    |> Enum.map(&group/1)
    |> Enum.uniq()
    |> Enum.map(fn key -> Enum.filter(subagents, &(group(&1) == key)) end)
  end

  @doc "How many of these siblings have reported back, of how many their call started."
  @spec reports([t(), ...]) :: reports()
  def reports(siblings), do: {Enum.count(siblings, &(&1.state == :done)), length(siblings)}

  @doc "Names a child in its parent conversation."
  @spec identity(String.t(), t()) :: identity()
  def identity(parent, %__MODULE__{id: child, pid: session}), do: {parent, child, session}

  @doc "Returns the opaque frontend activation token for the exact child."
  @spec action_token(identity()) :: String.t()
  def action_token(identity),
    do: Base.url_encode64(:erlang.term_to_binary(identity), padding: false)

  # A child whose call is unknown stands alone.
  @spec group(t()) :: Invocation.key() | {:child, String.t()}
  defp group(%__MODULE__{call: nil, id: id}), do: {:child, id}
  defp group(%__MODULE__{call: call}), do: call

  # A child waiting on you, on a retry or on its limit is still working, as far as its parent is concerned.
  @spec state(Entry.state() | nil) :: state()
  defp state(state) when state in [:done, :failed, :stopped], do: state
  defp state(_working), do: :working
end
