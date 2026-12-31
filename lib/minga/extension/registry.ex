defmodule Minga.Extension.Registry do
  @moduledoc """
  Agent-based registry for declared extensions.

  Tracks which extensions have been declared in config, their source
  (path, git, or hex), config options, runtime status, and supervisor
  pids. Other modules query this registry to list, start, or stop
  extensions.
  """

  use Agent

  alias Minga.Extension.Entry

  @typedoc "Registry entry for a single extension."
  @type entry :: Entry.t()

  @typedoc "Internal state: extension name to entry, and the names newest first, the reverse of the order the config declared them."
  @type state :: %{entries: %{atom() => entry()}, order: [atom()]}

  # ── Client API ──────────────────────────────────────────────────────────────

  @doc "Starts the extension registry."
  @spec start_link(keyword()) :: Agent.on_start()
  def start_link(opts \\ []) do
    {name, _opts} = Keyword.pop(opts, :name, __MODULE__)
    Agent.start_link(fn -> empty() end, name: name)
  end

  @doc """
  Registers a path-based extension declaration.

  Called by the config DSL when `extension :name, path: "..."` is evaluated.
  The extension is not started yet; it's just recorded for later loading.
  """
  @spec register(atom(), String.t(), keyword()) :: :ok
  @spec register(GenServer.server(), atom(), String.t(), keyword()) :: :ok
  def register(name, path, config) when is_atom(name) and is_binary(path),
    do: register(__MODULE__, name, path, config)

  def register(server, name, path, config)
      when is_atom(name) and is_binary(path) and is_list(config) do
    declare_from_config(server, name, Entry.from_path(path, config))
  end

  @doc """
  Registers a module-based built-in extension declaration.

  Called by the config DSL when `extension Minga.Extensions.SomeFeature` is evaluated.
  The module is already on the Minga code path, so no source compilation is needed.
  """
  @spec register_module(atom(), module(), keyword()) :: :ok
  @spec register_module(GenServer.server(), atom(), module(), keyword()) :: :ok
  def register_module(name, module, config) when is_atom(name) and is_atom(module),
    do: register_module(__MODULE__, name, module, config)

  def register_module(server, name, module, config)
      when is_atom(name) and is_atom(module) and is_list(config) do
    declare_from_config(server, name, Entry.from_module(module, config))
  end

  @doc """
  Registers a git-based extension declaration.

  Called by the config DSL when `extension :name, git: "..."` is evaluated.
  """
  @spec register_git(atom(), String.t(), keyword()) :: :ok
  @spec register_git(GenServer.server(), atom(), String.t(), keyword()) :: :ok
  def register_git(name, url, opts) when is_atom(name) and is_binary(url),
    do: register_git(__MODULE__, name, url, opts)

  def register_git(server, name, url, opts)
      when is_atom(name) and is_binary(url) and is_list(opts) do
    declare_from_config(server, name, Entry.from_git(url, opts))
  end

  @doc """
  Registers a hex-based extension declaration.

  Called by the config DSL when `extension :name, hex: "..."` is evaluated.
  """
  @spec register_hex(atom(), String.t(), keyword()) :: :ok | {:error, term()}
  @spec register_hex(GenServer.server(), atom(), String.t(), keyword()) :: :ok | {:error, term()}
  def register_hex(name, package, opts) when is_atom(name) and is_binary(package),
    do: register_hex(__MODULE__, name, package, opts)

  def register_hex(server, name, package, opts)
      when is_atom(name) and is_binary(package) and is_list(opts) do
    case resolve_hex_app(name, package, opts) do
      {:ok, app} -> declare_from_config(server, name, Entry.from_hex(package, app, opts))
      {:error, reason} -> {:error, reason}
    end
  end

  @spec declare_from_config(GenServer.server(), atom(), entry()) :: :ok
  defp declare_from_config(server, name, entry) do
    entry = Entry.with_command_visibility(entry, Minga.Config.Loader.command_visibility())
    Agent.update(server, &declare(&1, name, entry))
  end

  @spec resolve_hex_app(atom(), String.t(), keyword()) :: {:ok, atom()} | {:error, term()}
  defp resolve_hex_app(name, package, opts) do
    case Keyword.fetch(opts, :app) do
      {:ok, app} when is_atom(app) and not is_nil(app) -> {:ok, app}
      {:ok, app} -> {:error, {:invalid_hex_app, app}}
      :error -> default_hex_app(name, package)
    end
  end

  @spec default_hex_app(atom(), String.t()) :: {:ok, atom()} | {:error, term()}
  defp default_hex_app(name, package) do
    if package == Atom.to_string(name) do
      {:ok, name}
    else
      {:error, {:hex_app_required, name, package}}
    end
  end

  @doc "Removes an extension from the registry."
  @spec unregister(atom()) :: :ok
  @spec unregister(GenServer.server(), atom()) :: :ok
  def unregister(name) when is_atom(name), do: unregister(__MODULE__, name)

  def unregister(server, name) when is_atom(name) do
    Agent.update(server, fn %{entries: entries, order: order} ->
      %{entries: Map.delete(entries, name), order: List.delete(order, name)}
    end)
  end

  @doc "Returns all registered extensions as a list of `{name, entry}` tuples."
  @spec all() :: [{atom(), entry()}]
  @spec all(GenServer.server()) :: [{atom(), entry()}]
  def all, do: all(__MODULE__)

  def all(server) do
    Agent.get(server, &Map.to_list(&1.entries))
  end

  @doc "Returns all registered extensions as `{name, entry}` tuples in the order the config declared them."
  @spec in_config_order() :: [{atom(), entry()}]
  @spec in_config_order(GenServer.server()) :: [{atom(), entry()}]
  def in_config_order, do: in_config_order(__MODULE__)

  def in_config_order(server) do
    Agent.get(server, fn %{entries: entries, order: order} ->
      for name <- Enum.reverse(order), do: {name, Map.fetch!(entries, name)}
    end)
  end

  @doc "Returns the entry for a single extension, or `:error` if not registered."
  @spec get(atom()) :: {:ok, entry()} | :error
  @spec get(GenServer.server(), atom()) :: {:ok, entry()} | :error
  def get(name) when is_atom(name), do: get(__MODULE__, name)

  def get(server, name) when is_atom(name) do
    Agent.get(server, &Map.fetch(&1.entries, name))
  end

  @doc "Updates an existing declaration or reports that projection authority disappeared."
  @spec update(atom(), keyword()) :: :ok | {:error, {:extension_not_declared, atom()}}
  @spec update(GenServer.server(), atom(), keyword()) ::
          :ok | {:error, {:extension_not_declared, atom()}}
  def update(name, updates) when is_atom(name) and is_list(updates),
    do: update(__MODULE__, name, updates)

  def update(server, name, updates) when is_atom(name) and is_list(updates) do
    Agent.get_and_update(server, &apply_updates(&1, name, updates))
  end

  @doc "Applies lifecycle fields only while their captured declaration remains current."
  @spec update_current(GenServer.server(), atom(), keyword(), (Entry.t() -> boolean()), timeout()) ::
          :ok | {:error, term()}
  def update_current(server, name, updates, current?, timeout \\ 5_000) do
    Agent.get_and_update(server, &apply_current_updates(&1, name, updates, current?), timeout)
  end

  @spec apply_current_updates(state(), atom(), keyword(), (Entry.t() -> boolean())) ::
          {:ok | {:error, term()}, state()}
  defp apply_current_updates(state, name, updates, current?) do
    case Map.fetch(state.entries, name) do
      {:ok, entry} ->
        if current?.(entry),
          do: {:ok, put_in(state.entries[name], struct!(entry, updates))},
          else: {{:error, {:extension_declaration_changed, name}}, state}

      :error ->
        {{:error, {:extension_not_declared, name}}, state}
    end
  end

  @doc "Transforms an existing entry through a function, returning the entry owner's result."
  @spec update_entry(atom(), (Entry.t() -> Entry.t())) ::
          :ok | {:error, {:extension_not_declared, atom()}}
  @spec update_entry(GenServer.server(), atom(), (Entry.t() -> Entry.t())) ::
          :ok | {:error, {:extension_not_declared, atom()}}
  def update_entry(name, fun) when is_atom(name) and is_function(fun, 1),
    do: update_entry(__MODULE__, name, fun)

  def update_entry(server, name, fun) when is_atom(name) and is_function(fun, 1) do
    Agent.get_and_update(server, fn state ->
      case Map.fetch(state.entries, name) do
        {:ok, entry} -> {:ok, put_in(state.entries[name], fun.(entry))}
        :error -> {{:error, {:extension_not_declared, name}}, state}
      end
    end)
  end

  @spec apply_updates(state(), atom(), keyword()) ::
          {:ok | {:error, {:extension_not_declared, atom()}}, state()}
  defp apply_updates(state, name, updates) do
    case Map.fetch(state.entries, name) do
      {:ok, entry} ->
        updated = struct!(entry, updates)
        {:ok, put_in(state.entries[name], updated)}

      :error ->
        {{:error, {:extension_not_declared, name}}, state}
    end
  end

  @doc """
  Puts back entries taken from this registry earlier, replacing any declaration made since under the same name.

  A config reload uses this for extensions it left running: they keep the declaration, resolved source and projection they are running with, whatever the re-evaluated config declared.
  """
  @spec restore_entries(GenServer.server(), [{atom(), entry()}]) :: :ok
  def restore_entries(server, entries) when is_list(entries) do
    Agent.update(server, fn state ->
      Enum.reduce(entries, state, fn {name, entry}, acc -> declare(acc, name, entry) end)
    end)
  end

  @doc "Removes all registered extensions."
  @spec reset() :: :ok
  @spec reset(GenServer.server()) :: :ok
  def reset, do: reset(__MODULE__)
  def reset(server), do: Agent.update(server, fn _ -> empty() end)

  @spec empty() :: state()
  defp empty, do: %{entries: %{}, order: []}

  # A name declared again keeps its place; a new name goes last.
  @spec declare(state(), atom(), entry()) :: state()
  defp declare(%{entries: entries, order: order}, name, entry) do
    order = if Map.has_key?(entries, name), do: order, else: [name | order]
    %{entries: Map.put(entries, name, entry), order: order}
  end
end
