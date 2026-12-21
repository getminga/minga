defmodule Minga.LSP.Supervisor do
  @moduledoc """
  DynamicSupervisor managing `LSP.Client` processes.

  One Client per `{server_name, root_path}` — multiple buffers of the same
  filetype in the same project share a single language server instance.
  Deduplication is handled by `ensure_client/2`: if a client already exists
  for the given server+root combination, the existing pid is returned.

  When starting this supervisor outside the application services tree, start
  `Minga.LSP.Client.Metadata` before starting any clients.

  ## Example

      config = %{name: :expert, command: "expert", ...}
      {:ok, client} = LSP.Supervisor.ensure_client(config, "/path/to/project")

      # Second call returns the same pid:
      {:ok, ^client} = LSP.Supervisor.ensure_client(config, "/path/to/project")
  """

  use DynamicSupervisor

  alias Minga.Events
  alias Minga.LSP.Client
  alias Minga.LSP.Client.Metadata
  alias Minga.LSP.ServerRegistry

  # ── Client API ─────────────────────────────────────────────────────────────

  @doc "Starts the LSP supervisor."
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    DynamicSupervisor.start_link(__MODULE__, opts, name: name)
  end

  @doc """
  Ensures a Client exists for the given server config and root path.

  If a Client for this `{server_name, root_path}` is already running,
  returns its pid. Otherwise starts a new one under this supervisor.

  Returns `{:error, :not_available}` if the server binary is not on PATH.
  """
  @spec ensure_client(
          GenServer.server(),
          ServerRegistry.server_config(),
          String.t(),
          keyword()
        ) :: {:ok, pid()} | {:error, :not_available | term()}
  def ensure_client(supervisor \\ __MODULE__, server_config, root_path, opts \\ [])
      when is_struct(server_config, Minga.LSP.ServerConfig) and is_binary(root_path) do
    key = {server_config.name, root_path}

    case find_client(supervisor, key) do
      {:ok, pid} ->
        {:ok, pid}

      :not_found ->
        start_client(supervisor, server_config, root_path, opts)
    end
  end

  @doc """
  Returns the pid of an existing Client for a server+root, or `:not_found`.
  """
  @spec find_client(GenServer.server(), {atom(), String.t()}) :: {:ok, pid()} | :not_found
  def find_client(supervisor \\ __MODULE__, {_server_name, _root_path} = key) do
    supervisor
    |> all_clients()
    |> Enum.find_value(:not_found, fn pid ->
      if Metadata.server_key(Metadata.lifecycle(pid)) == key and Process.alive?(pid),
        do: {:ok, pid}
    end)
  end

  @doc """
  Returns all running Client pids.
  """
  @spec all_clients(GenServer.server()) :: [pid()]
  def all_clients(supervisor \\ __MODULE__) do
    supervisor
    |> DynamicSupervisor.which_children()
    |> Enum.filter(fn {_, pid, _, _} -> is_pid(pid) end)
    |> Enum.map(fn {_, pid, _, _} -> pid end)
  end

  @doc """
  Returns the names of all active LSP servers (e.g., `[:expert, :gopls]`).

  Safe to call from the render pipeline. Returns an empty list if the
  supervisor is not running or no clients are active.
  """
  @spec active_servers(GenServer.server()) :: [atom()]
  def active_servers(supervisor \\ __MODULE__) do
    supervisor
    |> all_clients()
    |> Enum.map(fn pid ->
      try do
        Client.server_name(pid)
      catch
        :exit, _ -> nil
      end
    end)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  @doc """
  Stops an LSP client by sending shutdown + exit, then terminating the child.

  Returns `:ok` on success, `{:error, :not_found}` if no matching client exists.
  """
  @spec stop_client(GenServer.server(), {atom(), String.t()}) :: :ok | {:error, :not_found}
  def stop_client(supervisor \\ __MODULE__, key) do
    case find_client(supervisor, key) do
      {:ok, pid} ->
        # The supervisor waits for Client.terminate/2 and removes the child without restarting it.
        case DynamicSupervisor.terminate_child(supervisor, pid) do
          :ok ->
            :ok

          {:error, :not_found} ->
            # An abnormal exit may already have created a replacement for this key.
            stop_client(supervisor, key)
        end

      :not_found ->
        {:error, :not_found}
    end
  end

  @doc "Replaces a running client and returns the new and retired PIDs. An already-stopped client is not restarted."
  @spec restart_client(GenServer.server(), {atom(), String.t()}, keyword()) ::
          {:ok, pid(), pid()} | {:error, term()}
  def restart_client(supervisor, {_server_name, root_path} = key, opts) do
    with {:ok, old} <- find_client(supervisor, key),
         {:ok, config} <- restart_config(old),
         :ok <- DynamicSupervisor.terminate_child(supervisor, old),
         {:ok, replacement} <- ensure_client(supervisor, config, root_path, opts) do
      {:ok, replacement, old}
    else
      :not_found -> {:error, :not_found}
      {:error, _reason} = error -> error
    end
  end

  # ── Supervisor Callbacks ───────────────────────────────────────────────────

  @impl true
  @spec init(keyword()) :: {:ok, DynamicSupervisor.sup_flags()}
  def init(_opts) do
    :ok = Metadata.start_idle_journal()
    DynamicSupervisor.init(strategy: :one_for_one)
  end

  # ── Private ────────────────────────────────────────────────────────────────

  @spec restart_config(pid()) :: {:ok, ServerRegistry.server_config()} | {:error, :not_found}
  defp restart_config(client) do
    {:ok, GenServer.call(client, :server_config)}
  catch
    :exit, _ -> {:error, :not_found}
  end

  @spec start_client(
          GenServer.server(),
          ServerRegistry.server_config(),
          String.t(),
          keyword()
        ) :: {:ok, pid()} | {:error, :not_available | term()}
  defp start_client(supervisor, server_config, root_path, opts) do
    if ServerRegistry.available?(server_config) do
      client_opts =
        [server_config: server_config, root_path: root_path] ++
          Keyword.take(opts, [:diagnostics, :events_registry])

      child_spec = {Client, client_opts}

      case DynamicSupervisor.start_child(supervisor, child_spec) do
        {:ok, pid} ->
          Minga.Log.info(:lsp, "Started LSP client #{server_config.name} for #{root_path}")

          {:ok, pid}

        {:error, reason} ->
          Minga.Log.error(
            :lsp,
            "Failed to start LSP client #{server_config.name}: #{inspect(reason)}"
          )

          Events.LspStatusEvent.publish(
            {server_config.name, root_path},
            :crashed,
            Keyword.get(opts, :events_registry, Events.default_registry()),
            {:start_failed, reason}
          )

          {:error, reason}
      end
    else
      {:error, :not_available}
    end
  end
end
