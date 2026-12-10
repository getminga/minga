defmodule MingaEditor.MCP.Server do
  @moduledoc """
  BEAM-owned local MCP endpoint lifecycle manager under `MingaEditor.MCP.Supervisor`.

  Resolves the `MingaEditor` generation owner once via `GenerationSupervisor.editor_owner/1`, validates a `0o700` per-user runtime directory, publishes `<core_instance_id>.sock` (`0o600`) and `<core_instance_id>.json` (`0o600`), accepts bounded authenticated connections via `Minga.LocalEndpoint`, and supports immediate revocation via `stop_endpoint/1`.
  """

  use GenServer

  alias Minga.LocalEndpoint
  alias MingaEditor.GenerationSupervisor
  alias MingaEditor.MCP.Connection
  alias MingaEditor.MCP.Identity

  @max_socket_path_bytes 103

  @enforce_keys [:generation, :mode]
  defstruct generation: nil,
            mcp_supervisor: nil,
            task_supervisor_name: nil,
            mode: :read_only,
            runtime_dir: nil,
            diagnostics_server: Minga.Diagnostics,
            messages_buffer: nil,
            editor: nil,
            editor_monitor: nil,
            task_supervisor: nil,
            identity: nil,
            endpoint: nil,
            acceptor: nil,
            revoked_flag: nil,
            clients: %{},
            status: :starting

  @type status :: :starting | :active | :stopped | :failed

  @type t :: %__MODULE__{
          generation: pid(),
          mcp_supervisor: pid() | nil,
          task_supervisor_name: GenServer.name() | nil,
          mode: Identity.mode(),
          runtime_dir: String.t() | nil,
          diagnostics_server: GenServer.server(),
          messages_buffer: pid() | nil,
          editor: pid() | nil,
          editor_monitor: reference() | nil,
          task_supervisor: pid() | atom() | nil,
          identity: Identity.t() | nil,
          endpoint: LocalEndpoint.t() | nil,
          acceptor: pid() | nil,
          revoked_flag: :atomics.atomics_ref() | nil,
          clients: %{optional(reference()) => pid()},
          status: status()
        }

  @type start_opt ::
          {:name, GenServer.name() | nil}
          | {:generation, pid()}
          | {:mcp_supervisor, pid()}
          | {:task_supervisor_name, GenServer.name() | nil}
          | {:mode, Identity.mode()}
          | {:runtime_dir, String.t() | nil}
          | {:diagnostics_server, GenServer.server()}
          | {:messages_buffer, pid() | nil}

  @doc "Starts the MCP server GenServer."
  @spec start_link([start_opt()]) :: GenServer.on_start()
  def start_link(opts) when is_list(opts) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> GenServer.start_link(__MODULE__, opts)
      name -> GenServer.start_link(__MODULE__, opts, name: name)
    end
  end

  @doc """
  Immediately stops the listener, terminates active connection tasks, unlinks the socket and descriptor, and invalidates the bearer token.
  """
  @spec stop_endpoint(GenServer.server()) :: :ok
  def stop_endpoint(server \\ __MODULE__) do
    GenServer.call(server, :stop_endpoint)
  catch
    :exit, _reason -> :ok
  end

  @doc "Returns the current status and runtime metadata for this MCP server."
  @spec info(GenServer.server()) :: %{
          status: status(),
          mode: Identity.mode(),
          identity: Identity.t() | nil,
          socket_path: String.t() | nil,
          descriptor_path: String.t() | nil
        }
  def info(server \\ __MODULE__) do
    GenServer.call(server, :info)
  end

  @doc """
  Resolves the per-user MCP runtime directory according to platform and environment overrides.
  """
  @spec resolve_runtime_dir(String.t() | nil, non_neg_integer()) :: String.t()
  def resolve_runtime_dir(override \\ nil, euid \\ LocalEndpoint.current_euid())

  def resolve_runtime_dir(override, _euid) when is_binary(override) and override != "" do
    Path.expand(override)
  end

  def resolve_runtime_dir(_override, euid) do
    case non_empty_env("MINGA_MCP_RUNTIME_DIR") do
      path when is_binary(path) ->
        Path.expand(path)

      nil ->
        case non_empty_env("MINGA_DEV_PROFILE") do
          profile when is_binary(profile) ->
            Path.join(Path.expand(profile), "run/mcp")

          nil ->
            default_platform_runtime_dir(:os.type(), euid)
        end
    end
  end

  @impl true
  @spec init([start_opt()]) :: {:ok, t(), {:continue, :start_endpoint}}
  def init(opts) do
    Process.flag(:trap_exit, true)

    state = %__MODULE__{
      generation: Keyword.fetch!(opts, :generation),
      mcp_supervisor: Keyword.get(opts, :mcp_supervisor),
      task_supervisor_name: Keyword.get(opts, :task_supervisor_name),
      mode: Keyword.get(opts, :mode, :read_only),
      runtime_dir: Keyword.get(opts, :runtime_dir),
      diagnostics_server: Keyword.get(opts, :diagnostics_server, Minga.Diagnostics),
      messages_buffer: Keyword.get(opts, :messages_buffer)
    }

    {:ok, state, {:continue, :start_endpoint}}
  end

  @impl true
  def handle_continue(:start_endpoint, state) do
    case start_endpoint_pipeline(state) do
      {:ok, started_state} ->
        send(started_state.editor, {:mcp_server_started, self(), started_state.mode})
        {:noreply, started_state}

      {:error, _reason, failed_state} ->
        {:noreply, %{failed_state | status: :failed}}
    end
  end

  @impl true
  def handle_call(:stop_endpoint, _from, %__MODULE__{status: :stopped} = state) do
    {:reply, :ok, state}
  end

  def handle_call(:stop_endpoint, _from, state) do
    next_state = revoke_and_cleanup(state)
    notify_editor_stopped(next_state.editor)
    {:reply, :ok, %{next_state | status: :stopped}}
  end

  def handle_call(:info, _from, state) do
    reply = %{
      status: state.status,
      mode: state.mode,
      identity: state.identity,
      socket_path: state.identity && state.identity.socket_path,
      descriptor_path: state.identity && state.identity.descriptor_path
    }

    {:reply, reply, state}
  end

  @impl true
  def handle_info(
        {:DOWN, ref, :process, pid, reason},
        %__MODULE__{
          editor: pid,
          editor_monitor: ref
        } = state
      ) do
    next_state = revoke_and_cleanup(state)
    {:stop, {:shutdown, {:editor_down, reason}}, next_state}
  end

  # An authenticated connection: the server counts it until its process ends.
  # It tells the editor the count for the modeline.
  def handle_info({:mcp_client_connected, pid}, %__MODULE__{status: :active} = state)
      when is_pid(pid) do
    clients = Map.put(state.clients, Process.monitor(pid), pid)
    {:noreply, notify_client_count(%{state | clients: clients})}
  end

  def handle_info({:mcp_client_connected, _pid}, state), do: {:noreply, state}

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %__MODULE__{clients: clients} = state)
      when is_map_key(clients, ref) do
    {:noreply, notify_client_count(%{state | clients: Map.delete(clients, ref)})}
  end

  def handle_info({:EXIT, acceptor, _reason}, %__MODULE__{acceptor: acceptor} = state) do
    {:noreply, %{state | acceptor: nil}}
  end

  def handle_info({:EXIT, _pid, _reason}, state) do
    {:noreply, state}
  end

  @impl true
  def terminate(_reason, state) do
    next_state = revoke_and_cleanup(state)
    notify_editor_stopped(next_state.editor)
    :ok
  end

  # ── Internal Lifecycle ───────────────────────────────────────────────────────

  @spec start_endpoint_pipeline(t()) :: {:ok, t()} | {:error, term(), t()}
  defp start_endpoint_pipeline(state) do
    with {:ok, editor} <- GenerationSupervisor.editor_owner(state.generation),
         {:ok, task_sup} <- resolve_task_supervisor(state),
         editor_monitor = Process.monitor(editor),
         {:ok, runtime_info} <- fetch_runtime_info(editor) do
      state = %{
        state
        | editor: editor,
          editor_monitor: editor_monitor,
          task_supervisor: task_sup
      }

      open_authenticated_endpoint(state, runtime_info)
    else
      {:error, reason} ->
        {:error, reason, state}
    end
  end

  @spec open_authenticated_endpoint(t(), map()) :: {:ok, t()} | {:error, term(), t()}
  defp open_authenticated_endpoint(state, runtime_info) do
    euid = LocalEndpoint.current_euid()
    descriptor_dir = resolve_runtime_dir(state.runtime_dir, euid)
    core_instance_id = LocalEndpoint.random_secret(16)
    descriptor_path = Path.join(descriptor_dir, "#{core_instance_id}.json")

    with {:ok, socket_dir, socket_path} <-
           resolve_socket_location(descriptor_dir, core_instance_id, euid),
         identity =
           Identity.new(
             core_instance_id: core_instance_id,
             mode: state.mode,
             workspace_root: runtime_info.workspace_root,
             platform: runtime_info.platform,
             euid: euid,
             socket_path: socket_path,
             descriptor_path: descriptor_path
           ),
         :ok <- ensure_runtime_dir(descriptor_dir, euid),
         :ok <- ensure_socket_dir(socket_dir, descriptor_dir, euid),
         {:ok, endpoint} <-
           LocalEndpoint.open(
             runtime_dir: socket_dir,
             euid: euid,
             socket_path: socket_path,
             descriptor_path: descriptor_path,
             descriptor: Identity.descriptor(identity),
             generation: {"core_instance_id", identity.core_instance_id},
             max_frame: Connection.max_frame()
           ) do
      revoked_flag = :atomics.new(1, signed: false)

      conn_ctx = %{
        server: self(),
        identity: identity,
        editor: state.editor,
        revoked_flag: revoked_flag,
        diagnostics_server: state.diagnostics_server,
        messages_buffer: state.messages_buffer
      }

      acceptor =
        LocalEndpoint.start_acceptor(
          endpoint,
          state.task_supervisor,
          fn socket -> Connection.serve(socket, conn_ctx) end,
          max_connections: LocalEndpoint.default_max_connections()
        )

      {:ok,
       %{
         state
         | identity: identity,
           endpoint: endpoint,
           acceptor: acceptor,
           revoked_flag: revoked_flag,
           status: :active
       }}
    else
      {:error, reason} ->
        Minga.Log.warning(:editor, "MCP endpoint failed to open: #{inspect(reason)}")
        {:error, reason, state}
    end
  end

  @spec resolve_socket_location(String.t(), String.t(), non_neg_integer()) ::
          {:ok, String.t(), String.t()} | {:error, :socket_path_too_long}
  defp resolve_socket_location(descriptor_dir, core_instance_id, euid) do
    filename = "#{core_instance_id}.sock"
    primary = Path.join(descriptor_dir, filename)

    if byte_size(primary) <= @max_socket_path_bytes do
      {:ok, descriptor_dir, primary}
    else
      fallback_dirs = [
        xdg_mcp_dir(),
        Path.join(System.tmp_dir!(), "minga-mcp-#{euid}"),
        Path.join(Path.join("/", "tmp"), "minga-mcp-#{euid}")
      ]

      case Enum.find_value(fallback_dirs, &fit_socket_path(&1, filename)) do
        {:ok, dir, path} -> {:ok, dir, path}
        nil -> {:error, :socket_path_too_long}
      end
    end
  end

  @spec fit_socket_path(String.t() | nil, String.t()) ::
          {:ok, String.t(), String.t()} | nil
  defp fit_socket_path(nil, _filename), do: nil

  defp fit_socket_path(dir, filename) do
    path = Path.join(dir, filename)
    if byte_size(path) <= @max_socket_path_bytes, do: {:ok, dir, path}, else: nil
  end

  @spec xdg_mcp_dir() :: String.t() | nil
  defp xdg_mcp_dir do
    case non_empty_env("XDG_RUNTIME_DIR") do
      xdg when is_binary(xdg) -> Path.join(xdg, "minga/mcp")
      nil -> nil
    end
  end

  @spec ensure_socket_dir(String.t(), String.t(), non_neg_integer()) :: :ok | {:error, term()}
  defp ensure_socket_dir(socket_dir, socket_dir, _euid), do: :ok

  defp ensure_socket_dir(socket_dir, _descriptor_dir, euid),
    do: ensure_runtime_dir(socket_dir, euid)

  @spec ensure_runtime_dir(String.t(), non_neg_integer()) :: :ok | {:error, term()}
  defp ensure_runtime_dir(runtime_dir, euid) do
    with :ok <- ensure_parent_if_missing(Path.dirname(runtime_dir), euid) do
      LocalEndpoint.prepare_runtime_dir(runtime_dir, euid)
    end
  end

  @spec ensure_parent_if_missing(String.t(), non_neg_integer()) :: :ok | {:error, term()}
  defp ensure_parent_if_missing(dir, euid) do
    case File.lstat(dir) do
      {:ok, _stat} ->
        :ok

      {:error, :enoent} ->
        with :ok <- ensure_parent_if_missing(Path.dirname(dir), euid) do
          LocalEndpoint.prepare_runtime_dir(dir, euid)
        end

      {:error, reason} ->
        {:error, {:runtime_parent, dir, reason}}
    end
  end

  @spec resolve_task_supervisor(t()) :: {:ok, pid() | atom()} | {:error, :missing_task_supervisor}
  defp resolve_task_supervisor(%__MODULE__{task_supervisor_name: name})
       when is_atom(name) and name != nil do
    {:ok, name}
  end

  defp resolve_task_supervisor(%__MODULE__{task_supervisor_name: name})
       when is_pid(name) or is_tuple(name) do
    {:ok, name}
  end

  defp resolve_task_supervisor(%__MODULE__{mcp_supervisor: sup}) when is_pid(sup) do
    case Enum.find(Supervisor.which_children(sup), fn {id, _pid, _type, _mods} ->
           id == :mcp_tasks
         end) do
      {:mcp_tasks, pid, _type, _mods} when is_pid(pid) -> {:ok, pid}
      _other -> {:error, :missing_task_supervisor}
    end
  end

  defp resolve_task_supervisor(_state), do: {:error, :missing_task_supervisor}

  @spec fetch_runtime_info(pid()) :: {:ok, map()} | {:error, :editor_unavailable}
  defp fetch_runtime_info(editor) do
    GenServer.call(editor, :mcp_runtime_info, 5_000)
  catch
    :exit, _reason -> {:error, :editor_unavailable}
  end

  @spec revoke_and_cleanup(t()) :: t()
  defp revoke_and_cleanup(state) do
    if state.revoked_flag do
      :atomics.put(state.revoked_flag, 1, 1)
    end

    if is_pid(state.acceptor) and Process.alive?(state.acceptor) do
      Process.unlink(state.acceptor)
      Process.exit(state.acceptor, :shutdown)
    end

    if state.endpoint do
      LocalEndpoint.close(state.endpoint)
    end

    terminate_active_tasks(state.task_supervisor)
    Enum.each(Map.keys(state.clients), &Process.demonitor(&1, [:flush]))

    %{state | endpoint: nil, acceptor: nil, identity: nil, clients: %{}}
  end

  @spec notify_client_count(t()) :: t()
  defp notify_client_count(%__MODULE__{editor: editor} = state) when is_pid(editor) do
    send(editor, {:mcp_clients, self(), map_size(state.clients)})
    state
  end

  defp notify_client_count(state), do: state

  @spec terminate_active_tasks(pid() | atom() | nil) :: :ok
  defp terminate_active_tasks(nil), do: :ok

  defp terminate_active_tasks(task_sup) do
    for child <- Task.Supervisor.children(task_sup) do
      Task.Supervisor.terminate_child(task_sup, child)
    end

    :ok
  catch
    :exit, _reason -> :ok
  end

  @spec notify_editor_stopped(pid() | nil) :: :ok
  defp notify_editor_stopped(nil), do: :ok

  defp notify_editor_stopped(editor) when is_pid(editor) do
    if Process.alive?(editor) do
      send(editor, {:mcp_server_stopped, self()})
    end

    :ok
  end

  @spec default_platform_runtime_dir({atom(), atom()}, non_neg_integer()) :: String.t()
  defp default_platform_runtime_dir({:unix, :darwin}, _euid) do
    base = non_empty_env("TMPDIR") || System.tmp_dir!()
    Path.join(base, "minga-mcp")
  end

  defp default_platform_runtime_dir(_os_type, euid) do
    case non_empty_env("XDG_RUNTIME_DIR") do
      xdg when is_binary(xdg) ->
        Path.join(xdg, "minga/mcp")

      nil ->
        Path.join(System.tmp_dir!(), "minga-mcp-#{euid}")
    end
  end

  @spec non_empty_env(String.t()) :: String.t() | nil
  defp non_empty_env(var) do
    case System.get_env(var) do
      val when is_binary(val) and val != "" -> val
      _other -> nil
    end
  end
end
