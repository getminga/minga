defmodule Minga.EtsTableRegistry do
  @moduledoc """
  Lock-free PID-to-ETS table registry backed by an Elixir `Registry`.

  Allows read-mostly ETS services (`Minga.Config.Options`, `Minga.Keymap.Active`, and `Minga.Diagnostics`) to resolve a server PID to its backing ETS table(s) without sending a `GenServer.call/2`. Registered entries are automatically removed by `Registry` when the owning process exits or is killed.
  """

  @registry __MODULE__

  @doc "Registers `value` as the ETS table metadata owned by the calling process under `owner`."
  @spec register(module(), term()) :: :ok
  def register(owner, value) when is_atom(owner) do
    {:ok, _} = Registry.register(@registry, {owner, self()}, value)
    :ok
  end

  @doc "Looks up the registered ETS table metadata for `owner` and `pid`, or returns `nil`."
  @spec lookup(module(), pid()) :: term() | nil
  def lookup(owner, pid) when is_atom(owner) and is_pid(pid) do
    if Process.alive?(pid) do
      case Registry.lookup(@registry, {owner, pid}) do
        [{^pid, value}] -> value
        [] -> nil
      end
    else
      nil
    end
  end

  @doc "Starts an ETS-backed GenServer with optional `:name` (`nil` for anonymous) and `:events_registry`."
  @spec start_server(module(), keyword()) :: GenServer.on_start()
  def start_server(module, opts) when is_atom(module) and is_list(opts) do
    events_registry = Keyword.get(opts, :events_registry, Minga.Events.default_registry())

    case Keyword.fetch(opts, :name) do
      {:ok, nil} -> GenServer.start_link(module, {:anonymous, events_registry}, [])
      {:ok, name} -> GenServer.start_link(module, {name, events_registry}, name: name)
      :error -> GenServer.start_link(module, {module, events_registry}, name: module)
    end
  end

  @doc "Resolves a named server atom or PID to its ETS table reference, exiting with `:noproc` if missing."
  @spec table_name(module(), GenServer.server()) :: :ets.table()
  def table_name(_owner, name) when is_atom(name), do: :"#{name}_ets"

  def table_name(owner, pid) when is_atom(owner) and is_pid(pid) do
    case lookup(owner, pid) do
      nil -> exit({:noproc, {owner, :table_name, [pid]}})
      table -> table
    end
  end
end
