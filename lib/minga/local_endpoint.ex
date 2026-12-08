defmodule Minga.LocalEndpoint do
  @moduledoc """
  Hardened private `AF_UNIX` endpoint lifecycle and bounded concurrent acceptor.

  Owns private directory verification, `0o600` socket listening, exclusive
  descriptor staging and atomic publication, generation-matched cleanup, and a
  `Task.Supervisor`-backed connection acceptor bounded by a configurable
  concurrent client cap (16 by default).
  """

  import Bitwise

  alias Minga.RuntimeEntry

  @default_max_frame 65_536
  @default_backlog 64
  @default_max_connections 16

  @enforce_keys [:listener, :socket_path, :descriptor_path, :euid]
  defstruct [
    :listener,
    :socket_path,
    :descriptor_path,
    :euid,
    :generation_key,
    :generation_id
  ]

  @typedoc "Published local `AF_UNIX` endpoint."
  @type t :: %__MODULE__{
          listener: port(),
          socket_path: String.t(),
          descriptor_path: String.t(),
          euid: non_neg_integer(),
          generation_key: String.t() | nil,
          generation_id: String.t() | nil
        }

  @typedoc "Options accepted by `open/1`."
  @type open_opt ::
          {:runtime_dir, String.t()}
          | {:euid, non_neg_integer()}
          | {:descriptor, map() | (String.t() -> map())}
          | {:socket_path, String.t()}
          | {:descriptor_path, String.t()}
          | {:generation, {String.t(), String.t()} | nil}
          | {:max_frame, pos_integer()}
          | {:backlog, pos_integer()}
          | {:socket_opts, keyword()}
          | {:validate_runtime_dir, boolean()}

  @typedoc "Options accepted by `start_acceptor/4` and `accept_loop/4`."
  @type accept_opt ::
          {:max_connections, pos_integer()}
          | {:on_reject, (port() -> any()) | nil}

  @doc "Returns the default maximum concurrent connection cap."
  @spec default_max_connections() :: pos_integer()
  def default_max_connections, do: @default_max_connections

  @doc "Returns a URL-safe cryptographic random secret with the given byte length."
  @spec random_secret(pos_integer()) :: String.t()
  def random_secret(bytes) when is_integer(bytes) and bytes > 0 do
    RuntimeEntry.random_secret(bytes)
  end

  @doc "Returns the current OS effective user ID, cached per VM."
  @spec current_euid() :: non_neg_integer()
  def current_euid do
    case :persistent_term.get({__MODULE__, :euid}, :unset) do
      euid when is_integer(euid) and euid >= 0 ->
        euid

      :unset ->
        euid = resolve_euid()
        :persistent_term.put({__MODULE__, :euid}, euid)
        euid
    end
  end

  @spec resolve_euid() :: non_neg_integer()
  defp resolve_euid do
    with {output, 0} <- System.cmd("id", ["-u"], stderr_to_stdout: true),
         {euid, ""} when euid >= 0 <- output |> String.trim() |> Integer.parse() do
      euid
    else
      _error -> fallback_euid()
    end
  rescue
    _error -> fallback_euid()
  end

  @spec fallback_euid() :: non_neg_integer()
  defp fallback_euid do
    case File.stat(System.user_home!()) do
      {:ok, %File.Stat{uid: uid}} when is_integer(uid) and uid >= 0 -> uid
      _other -> 0
    end
  end

  @doc "Validates that a parent runtime directory exists, is not a symlink, is owned by `euid`, and has no group/other permissions."
  @spec validate_private_parent(String.t(), non_neg_integer()) :: :ok | {:error, term()}
  def validate_private_parent(path, euid)
      when is_binary(path) and is_integer(euid) and euid >= 0 do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :directory, uid: ^euid, mode: mode}}
      when (mode &&& 0o077) == 0 ->
        :ok

      {:ok, %File.Stat{} = stat} ->
        {:error, {:insecure_runtime_parent, path, stat.type, stat.uid, stat.mode &&& 0o777}}

      {:error, reason} ->
        {:error, {:runtime_parent, path, reason}}
    end
  end

  @doc "Ensures a `0o700` symlink-safe runtime directory exists and is owned by `euid`."
  @spec prepare_runtime_dir(String.t(), non_neg_integer()) :: :ok | {:error, term()}
  def prepare_runtime_dir(path, euid) when is_binary(path) and is_integer(euid) and euid >= 0 do
    case File.lstat(path) do
      {:ok, _stat} -> RuntimeEntry.validate_private(path, :directory, euid, 0o700)
      {:error, :enoent} -> create_runtime_dir(path, euid)
      {:error, reason} -> {:error, {:runtime_directory, reason}}
    end
  end

  @doc "Opens a private `AF_UNIX` listener, verifies permissions, and atomically publishes its descriptor."
  @spec open([open_opt()]) :: {:ok, t()} | {:error, term()}
  def open(opts) when is_list(opts) do
    euid = Keyword.fetch!(opts, :euid)
    descriptor_spec = Keyword.fetch!(opts, :descriptor)
    runtime_dir = Keyword.get(opts, :runtime_dir)

    socket_path =
      Keyword.get_lazy(opts, :socket_path, fn ->
        Path.join(Keyword.fetch!(opts, :runtime_dir), "control-#{random_secret(12)}.sock")
      end)

    descriptor_path =
      Keyword.get_lazy(opts, :descriptor_path, fn ->
        Path.join(Keyword.fetch!(opts, :runtime_dir), "current.json")
      end)

    validate_dir? = Keyword.get(opts, :validate_runtime_dir, true)
    max_frame = Keyword.get(opts, :max_frame, @default_max_frame)
    backlog = Keyword.get(opts, :backlog, @default_backlog)
    socket_opts = Keyword.get(opts, :socket_opts, [])
    {generation_key, generation_id} = generation_pair(Keyword.get(opts, :generation))

    dir_to_validate = runtime_dir || Path.dirname(socket_path)

    with :ok <- maybe_validate_runtime_dir(validate_dir?, dir_to_validate, euid),
         {:ok, listener} <- RuntimeEntry.listen(socket_path, max_frame, backlog) do
      endpoint = %__MODULE__{
        listener: listener,
        socket_path: socket_path,
        descriptor_path: descriptor_path,
        euid: euid,
        generation_key: generation_key,
        generation_id: generation_id
      }

      descriptor_contents = resolve_descriptor(descriptor_spec, socket_path)

      with :ok <- apply_socket_opts(listener, socket_opts),
           :ok <- File.chmod(socket_path, 0o600),
           :ok <- RuntimeEntry.validate_private(socket_path, :other, euid, 0o600),
           :ok <- publish_descriptor(endpoint, descriptor_contents) do
        {:ok, endpoint}
      else
        {:error, _reason} = error ->
          close(endpoint)
          error
      end
    end
  end

  @doc "Idempotently closes the listener, removes its socket, and removes the descriptor only if its generation matches."
  @spec close(t()) :: :ok
  def close(%__MODULE__{} = endpoint) do
    remove_descriptor_if_current(
      endpoint.descriptor_path,
      endpoint.generation_key,
      endpoint.generation_id
    )

    _ = :gen_tcp.close(endpoint.listener)
    _ = File.rm(endpoint.socket_path)
    :ok
  end

  @doc "Spawns and links a bounded concurrent acceptor loop backed by `task_supervisor`."
  @spec start_acceptor(t() | port(), Supervisor.supervisor(), (port() -> term()), [accept_opt()]) ::
          pid()
  def start_acceptor(endpoint_or_listener, task_supervisor, handler, opts \\ [])

  def start_acceptor(%__MODULE__{listener: listener}, task_supervisor, handler, opts)
      when is_function(handler, 1) do
    start_acceptor(listener, task_supervisor, handler, opts)
  end

  def start_acceptor(listener, task_supervisor, handler, opts)
      when is_port(listener) and is_function(handler, 1) and is_list(opts) do
    spawn_link(fn ->
      accept_loop(listener, task_supervisor, handler, opts)
    end)
  end

  @doc "Accepts incoming connections on `listener` up to `max_connections` (16 by default), shedding excess load cleanly."
  @spec accept_loop(port(), Supervisor.supervisor(), (port() -> term()), [accept_opt()]) ::
          no_return()
  def accept_loop(listener, task_supervisor, handler, opts \\ [])
      when is_port(listener) and is_function(handler, 1) and is_list(opts) do
    max_connections = Keyword.get(opts, :max_connections, @default_max_connections)

    if not (is_integer(max_connections) and max_connections > 0) do
      raise ArgumentError, "max_connections must be a positive integer"
    end

    on_reject = Keyword.get(opts, :on_reject)
    accept_step(listener, task_supervisor, handler, max_connections, on_reject, %{})
  end

  @spec accept_step(
          port(),
          Supervisor.supervisor(),
          (port() -> term()),
          pos_integer(),
          (port() -> any()) | nil,
          %{optional(reference()) => pid()}
        ) :: no_return()
  defp accept_step(listener, task_supervisor, handler, max_connections, on_reject, active) do
    case :gen_tcp.accept(listener) do
      {:ok, socket} ->
        active = drain_completed_connections(active)

        next_active =
          admit_or_shed(socket, task_supervisor, handler, max_connections, on_reject, active)

        accept_step(listener, task_supervisor, handler, max_connections, on_reject, next_active)

      {:error, :closed} ->
        exit(:normal)

      {:error, reason} ->
        exit({:accept_failed, reason})
    end
  end

  @spec admit_or_shed(
          port(),
          Supervisor.supervisor(),
          (port() -> term()),
          pos_integer(),
          (port() -> any()) | nil,
          %{optional(reference()) => pid()}
        ) :: %{optional(reference()) => pid()}
  defp admit_or_shed(socket, _task_supervisor, _handler, max_connections, on_reject, active)
       when map_size(active) >= max_connections do
    reject_socket(socket, on_reject)
    active
  end

  defp admit_or_shed(socket, task_supervisor, handler, _max_connections, _on_reject, active) do
    acceptor = self()

    case Task.Supervisor.start_child(task_supervisor, fn ->
           serve_accepted_socket(acceptor, socket, handler)
         end) do
      {:ok, pid} ->
        ref = Process.monitor(pid)
        handoff_socket(socket, pid, ref, active)

      {:error, _reason} ->
        _ = :gen_tcp.close(socket)
        active
    end
  end

  @spec serve_accepted_socket(pid(), port(), (port() -> term())) :: term()
  defp serve_accepted_socket(acceptor, socket, handler) do
    acceptor_monitor = Process.monitor(acceptor)

    receive do
      {:serve, ^socket} ->
        Process.demonitor(acceptor_monitor, [:flush])

        try do
          handler.(socket)
        after
          _ = :gen_tcp.close(socket)
        end

      {:abort, ^socket} ->
        Process.demonitor(acceptor_monitor, [:flush])
        _ = :gen_tcp.close(socket)

      {:DOWN, ^acceptor_monitor, :process, ^acceptor, _reason} ->
        _ = :gen_tcp.close(socket)
    end
  end

  @spec handoff_socket(port(), pid(), reference(), %{optional(reference()) => pid()}) ::
          %{optional(reference()) => pid()}
  defp handoff_socket(socket, pid, ref, active) do
    case :gen_tcp.controlling_process(socket, pid) do
      :ok ->
        send(pid, {:serve, socket})
        Map.put(active, ref, pid)

      {:error, _reason} ->
        send(pid, {:abort, socket})
        _ = :gen_tcp.close(socket)
        Map.put(active, ref, pid)
    end
  end

  @spec reject_socket(port(), (port() -> any()) | nil) :: :ok
  defp reject_socket(socket, nil) do
    _ = :gen_tcp.close(socket)
    :ok
  end

  defp reject_socket(socket, on_reject) when is_function(on_reject, 1) do
    try do
      on_reject.(socket)
    rescue
      _error -> :ok
    catch
      _kind, _reason -> :ok
    after
      _ = :gen_tcp.close(socket)
    end

    :ok
  end

  @spec drain_completed_connections(%{optional(reference()) => pid()}) ::
          %{optional(reference()) => pid()}
  defp drain_completed_connections(active) do
    receive do
      {:DOWN, ref, :process, _pid, _reason} when is_map_key(active, ref) ->
        drain_completed_connections(Map.delete(active, ref))
    after
      0 -> active
    end
  end

  @spec create_runtime_dir(String.t(), non_neg_integer()) :: :ok | {:error, term()}
  defp create_runtime_dir(path, euid) do
    with :ok <- File.mkdir(path),
         :ok <- File.chmod(path, 0o700),
         :ok <- RuntimeEntry.validate_private(path, :directory, euid, 0o700) do
      :ok
    else
      {:error, :eexist} -> RuntimeEntry.validate_private(path, :directory, euid, 0o700)
      {:error, reason} -> {:error, {:runtime_directory, reason}}
    end
  end

  @spec maybe_validate_runtime_dir(boolean(), String.t(), non_neg_integer()) ::
          :ok | {:error, term()}
  defp maybe_validate_runtime_dir(false, _dir, _euid), do: :ok

  defp maybe_validate_runtime_dir(true, dir, euid) do
    RuntimeEntry.validate_private(dir, :directory, euid, 0o700)
  end

  @spec apply_socket_opts(port(), keyword()) :: :ok | {:error, term()}
  defp apply_socket_opts(_listener, []), do: :ok
  defp apply_socket_opts(listener, socket_opts), do: :inet.setopts(listener, socket_opts)

  @spec resolve_descriptor(map() | (String.t() -> map()), String.t()) :: map()
  defp resolve_descriptor(fun, socket_path) when is_function(fun, 1), do: fun.(socket_path)
  defp resolve_descriptor(map, _socket_path) when is_map(map), do: map

  @spec generation_pair({String.t(), String.t()} | nil) :: {String.t() | nil, String.t() | nil}
  defp generation_pair({key, id}) when is_binary(key) and is_binary(id), do: {key, id}
  defp generation_pair(nil), do: {nil, nil}

  @spec publish_descriptor(t(), map()) :: :ok | {:error, term()}
  defp publish_descriptor(%__MODULE__{} = endpoint, contents) do
    path = endpoint.descriptor_path
    temp = path <> ".tmp-#{random_secret(8)}"

    case RuntimeEntry.stage_descriptor(temp, contents, endpoint.euid) do
      :ok -> publish_current_descriptor(endpoint, temp)
      {:error, _reason} = error -> remove_temp_descriptor(temp, error)
    end
  end

  @spec publish_current_descriptor(t(), String.t()) :: :ok | {:error, term()}
  defp publish_current_descriptor(%__MODULE__{} = endpoint, temp) do
    case File.rename(temp, endpoint.descriptor_path) do
      :ok -> validate_published_descriptor(endpoint)
      {:error, _reason} = error -> remove_temp_descriptor(temp, error)
    end
  end

  @spec validate_published_descriptor(t()) :: :ok | {:error, term()}
  defp validate_published_descriptor(%__MODULE__{} = endpoint) do
    case RuntimeEntry.validate_private(endpoint.descriptor_path, :regular, endpoint.euid, 0o600) do
      :ok ->
        :ok

      {:error, _reason} = error ->
        remove_descriptor_if_current(
          endpoint.descriptor_path,
          endpoint.generation_key,
          endpoint.generation_id
        )

        error
    end
  end

  @spec remove_temp_descriptor(String.t(), {:error, term()}) :: {:error, term()}
  defp remove_temp_descriptor(temp, error) do
    _ = File.rm(temp)
    error
  end

  @spec remove_descriptor_if_current(String.t(), String.t() | nil, String.t() | nil) :: :ok
  defp remove_descriptor_if_current(path, nil, nil) do
    _ = File.rm(path)
    :ok
  end

  defp remove_descriptor_if_current(path, generation_key, generation_id)
       when is_binary(generation_key) and is_binary(generation_id) do
    with {:ok, contents} <- File.read(path),
         {:ok, %{^generation_key => ^generation_id}} <- JSON.decode(contents) do
      _ = File.rm(path)
    end

    :ok
  end
end
