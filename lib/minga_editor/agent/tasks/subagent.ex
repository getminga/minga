defmodule MingaEditor.Agent.Tasks.Subagent do
  @moduledoc """
  A child agent as the subagent peek shows it: one the parent task started with its `task` tool.

  The child is a task of its own (`MingaEditor.Agent.Tasks.Entry`, with `parent` and `spawn` set); this is a read-only view of that entry. The peek names a child by its parent task and the id the parent knows it by (`identity/0`), and treats the children one `task` call started as siblings.
  """

  alias MingaAgent.Tool.Invocation
  alias MingaEditor.Agent.Tasks.Entry

  @typedoc "The state a child shows in the peek."
  @type state :: :working | :done | :failed | :stopped

  @typedoc "A child by its parent task's id and the id the parent knows it by, which `task_message` takes."
  @type identity :: {parent_task :: String.t(), child_id :: String.t()}

  @type t :: %__MODULE__{
          id: String.t(),
          pid: pid(),
          call: Invocation.key() | nil,
          entry_id: pos_integer() | nil,
          title: String.t(),
          brief: String.t(),
          kickoff: String.t() | nil,
          host: String.t() | nil,
          model: String.t() | nil,
          thinking_level: String.t() | nil,
          thinking_options: [String.t()] | nil,
          state: state(),
          started_at: integer(),
          changed_at: integer(),
          result: String.t() | nil
        }

  @enforce_keys [:id, :pid, :title, :state, :started_at, :changed_at]
  defstruct @enforce_keys ++
              [
                :call,
                :entry_id,
                :result,
                :kickoff,
                :model,
                :thinking_level,
                :thinking_options,
                host: nil,
                brief: ""
              ]

  @doc "Views a child entry, finding the parent transcript row its `task` call drew."
  @spec from_entry(Entry.t(), Entry.t()) :: t()
  def from_entry(%Entry{spawn: %{child_id: id} = spawn} = child, %Entry{} = parent) do
    request = Map.get(parent.child_activity, id)

    %__MODULE__{
      id: id,
      pid: child.pid,
      call: spawn.call,
      entry_id: Map.get(parent.task_calls, spawn.call),
      title: Entry.title(child),
      brief: spawn.brief,
      kickoff: Map.get(spawn, :kickoff),
      host: child.host,
      model: resolved_model(child.connection_model, child.model),
      thinking_level: child.thinking_level,
      thinking_options: child.thinking_options,
      state: if(request, do: request_state(request.status), else: state(Entry.state(child))),
      started_at: child.started_at,
      changed_at: child.changed_at,
      result: if(request, do: request.result)
    }
  end

  @doc "Lists the children the same `task` call started as the child `id`, in the order it started them."
  @spec siblings([t()], String.t()) :: [t()]
  def siblings(subagents, id) do
    case Enum.find(subagents, &(&1.id == id)) do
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

  @doc "Returns the opaque frontend activation token for the exact child."
  @spec action_token(identity()) :: String.t()
  def action_token({parent, child} = identity) when is_binary(parent) and is_binary(child),
    do: Base.url_encode64(:erlang.term_to_binary(identity), padding: false)

  # A child whose call is unknown stands alone.
  @spec group(t()) :: Invocation.key() | {:child, String.t()}
  defp group(%__MODULE__{call: nil, id: id}), do: {:child, id}
  defp group(%__MODULE__{call: call}), do: call

  @doc "The parent ledger decides when a child request has actually ended."
  @spec request_state(MingaAgent.Session.ChildLedger.Record.status()) :: state()
  def request_state({:ended, :completed}), do: :done
  def request_state({:ended, :failed}), do: :failed
  def request_state({:ended, :cancelled}), do: :stopped
  def request_state(status) when status in [:queued, :running], do: :working

  # A child waiting on you, on a retry or on its limit is still working, as far as its parent is concerned.
  @spec resolved_model(String.t() | nil, String.t() | nil) :: String.t() | nil
  defp resolved_model(model, _fallback)
       when is_binary(model) and model != "" and model != "unknown",
       do: model

  defp resolved_model(_missing, model)
       when is_binary(model) and model != "" and model != "unknown",
       do: model

  defp resolved_model(_missing, _also_missing), do: nil

  @spec state(Entry.state() | nil) :: state()
  defp state(state) when state in [:done, :failed, :stopped], do: state
  defp state(_working), do: :working
end
