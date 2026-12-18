defmodule MingaAgent.Tools.Shell.OutputReader do
  @moduledoc """
  Demand-driven transport for retained shell output.

  A native companion reads a private FIFO only after one request. The original
  producer Port keeps its PID, cwd, environment and exit-status ownership. While
  ArtifactStore admits an append, no further read is requested, so a fast
  producer is backpressured by the finite FIFO rather than the BEAM mailbox.

  It is the `Minga.ExternalCommand` backend `MingaAgent.Tools.Shell` uses by
  default: `start("/bin/sh", ["-c", command], opts)` takes `:cd`, `:env`,
  `:deadline` (the absolute monotonic time startup must finish by), `:input?`
  and `:helper_path`.
  """

  @behaviour Minga.ExternalCommand

  alias MingaAgent.Tools.Shell.Operation

  @helper_name "minga-shell-output-reader"
  @bootstrap ~S(exec 3>&1; exec >"$1" 2>&1 || exit 125; printf '\001' >&3; exec 3>&-; exec "$2" -c "$3")
  @bubblewrap_bootstrap ~S(exec 5>&1; exec >"$1" 2>&1 || exit 125; printf '\001' >&5; exec "$2" -c "$3")
  @max_namespace_info 2_048
  @max_data_bytes 65_536
  @max_error_bytes 1_024

  @opaque t :: %__MODULE__{
            helper: port(),
            producer: port(),
            outstanding?: boolean(),
            eof?: boolean(),
            exit_status: non_neg_integer() | nil
          }
  @type next_result ::
          {:data, binary(), t()}
          | {:exit_status, non_neg_integer(), t()}
          | {:timeout, t()}
          | {:error, term(), t()}
  @type env :: [{charlist(), charlist() | false}]
  @typep bootstrap_phase ::
           :producer
           | {:bubblewrap, Operation.namespace_grant()}
           | {:namespace_info, Operation.namespace_grant(), binary()}

  @enforce_keys [:helper, :producer]
  defstruct [:helper, :producer, :exit_status, outstanding?: false, eof?: false]

  @impl Minga.ExternalCommand
  @spec start(String.t(), [String.t()], keyword()) :: {:ok, t()} | {:error, term()}
  def start("/bin/sh", ["-c", command], opts) do
    open(
      command,
      Keyword.fetch!(opts, :cd),
      Keyword.get(opts, :env, []),
      Keyword.fetch!(opts, :deadline),
      opts
    )
  end

  @doc "Starts the companion and validates bootstrap within the existing absolute deadline."
  @spec open(String.t(), String.t(), env(), integer(), keyword()) ::
          {:ok, t()} | {:error, term()}
  def open(command, cwd, env, deadline, opts \\ []) do
    path = Keyword.get(opts, :helper_path, Path.join(:code.priv_dir(:minga), @helper_name))

    with {:ok, helper} <- open_helper(path) do
      case ready(helper, deadline) do
        {:ok, fifo} ->
          open_before_deadline(helper, fifo, command, cwd, env, deadline, opts)

        {:error, reason} ->
          close_port(helper)
          {:error, reason}
      end
    end
  end

  @spec open_before_deadline(
          port(),
          String.t(),
          String.t(),
          String.t(),
          env(),
          integer(),
          keyword()
        ) :: {:ok, t()} | {:error, term()}
  defp open_before_deadline(helper, fifo, command, cwd, env, deadline, opts) do
    if remaining(deadline) == 0 do
      close_port(helper)
      {:error, :timeout}
    else
      open_producer(helper, fifo, command, cwd, env, deadline, opts)
    end
  end

  @doc """
  Writes the command's standard input through `MingaAgent.Tools.Shell.Operation.send_input/2`.

  Only a reader opened with `input?: true` has a command that reads it; any other command reads `/dev/null`.
  """
  @impl Minga.ExternalCommand
  @spec input_writer(t()) :: Minga.ExternalCommand.input_writer()
  def input_writer(%__MODULE__{producer: producer}) do
    fn data, close? ->
      with :ok <- Operation.send_input(producer, data), do: close_input(producer, close?)
    end
  end

  @spec close_input(port(), boolean()) :: :ok | {:error, :closed}
  defp close_input(producer, true), do: Operation.close_input(producer)
  defp close_input(_producer, false), do: :ok

  @doc "Requests at most one bounded chunk, preserving an outstanding demand across idle waits."
  @impl Minga.ExternalCommand
  @spec next(t(), non_neg_integer()) :: next_result()
  def next(%__MODULE__{eof?: true, exit_status: status} = reader, _wait_ms)
      when is_integer(status) do
    close(reader)
    {:exit_status, status, reader}
  end

  def next(%__MODULE__{} = reader, wait_ms) when is_integer(wait_ms) and wait_ms >= 0 do
    case demand(reader) do
      {:ok, reader} -> receive_next(reader, System.monotonic_time(:millisecond) + wait_ms)
      {:error, reason} -> {:error, reason, reader}
    end
  end

  @doc "Cancels an unfinished producer before closing the FIFO reader."
  @impl Minga.ExternalCommand
  @spec stop(t()) :: :ok
  def stop(%__MODULE__{} = reader), do: close(reader)

  @spec close(t()) :: :ok
  defp close(%__MODULE__{producer: producer, helper: helper, exit_status: status}) do
    close_producer(producer, status)
    close_port(helper)
  end

  # Always cancel the operation regardless of exit status. Even after the shell
  # exits, orphaned background children may remain in the process group. The
  # cancel path sends the cleanup signal to the hook runner (or is a no-op if
  # the hook runner already exited after its own group cleanup).
  @spec close_producer(port(), non_neg_integer() | nil) :: :ok
  defp close_producer(producer, _status), do: Operation.cancel(producer)

  @spec open_helper(String.t()) :: {:ok, port()} | {:error, term()}
  defp open_helper(path) do
    {:ok, Port.open({:spawn_executable, path}, [:binary, :exit_status, :hide, packet: 4])}
  rescue
    error -> {:error, {:output_reader_unavailable, Exception.message(error)}}
  end

  @spec ready(port(), integer()) :: {:ok, String.t()} | {:error, term()}
  defp ready(helper, deadline) do
    receive do
      {^helper, {:data, <<1, path::binary>>}} -> validate_path(path)
      {^helper, {:data, <<4, reason::binary>>}} -> reader_error(reason)
      {^helper, {:data, _frame}} -> {:error, :invalid_output_reader_ready}
      {^helper, {:exit_status, status}} -> {:error, {:output_reader_exit, status}}
      {:EXIT, ^helper, reason} -> {:error, {:output_reader_closed, reason}}
    after
      remaining(deadline) -> {:error, :timeout}
    end
  end

  @spec validate_path(binary()) :: {:ok, String.t()} | {:error, term()}
  defp validate_path(path) when byte_size(path) > 0 and byte_size(path) <= 4_096 do
    if String.valid?(path) and :binary.match(path, <<0>>) == :nomatch and
         Path.type(path) == :absolute do
      {:ok, path}
    else
      {:error, :invalid_output_reader_path}
    end
  end

  defp validate_path(_path), do: {:error, :invalid_output_reader_path}

  @spec open_producer(port(), String.t(), String.t(), String.t(), env(), integer(), keyword()) ::
          {:ok, t()} | {:error, term()}
  defp open_producer(helper, fifo, command, cwd, env, deadline, opts) do
    case producer_port(fifo, command, cwd, env, Keyword.put(opts, :deadline, deadline)) do
      {:ok, producer} ->
        finish_bootstrap(%__MODULE__{helper: helper, producer: producer}, deadline, :producer)

      {:awaiting_namespace, producer, grant} ->
        finish_bootstrap(
          %__MODULE__{helper: helper, producer: producer},
          deadline,
          {:bubblewrap, grant}
        )

      {:error, reason} ->
        close_port(helper)
        {:error, {:producer_start_failed, reason}}
    end
  end

  @spec finish_bootstrap(t(), integer(), bootstrap_phase()) :: {:ok, t()} | {:error, term()}
  defp finish_bootstrap(reader, deadline, phase) do
    case bootstrap(reader, deadline, phase) do
      :ok ->
        {:ok, reader}

      {:error, reason, reader} ->
        close(reader)
        {:error, reason}
    end
  end

  @spec producer_port(String.t(), String.t(), String.t(), env(), keyword()) ::
          Operation.open_result()
  defp producer_port(fifo, command, cwd, env, opts) do
    bootstrap =
      if Keyword.get(opts, :lifetime_transport) == :bubblewrap,
        do: @bubblewrap_bootstrap,
        else: @bootstrap

    args = [bootstrap, "minga-shell-output", fifo, "/bin/sh", command]

    Operation.open(args, cwd, env, [:eof], opts)
  end

  @spec bootstrap(t(), integer(), bootstrap_phase()) :: :ok | {:error, term(), t()}
  defp bootstrap(%__MODULE__{producer: producer, helper: helper} = reader, deadline, phase) do
    receive do
      {^producer, {:data, bytes}} ->
        bootstrap_bytes(reader, deadline, phase, bytes)

      {^producer, :eof} ->
        {:error, :output_bootstrap_closed, reader}

      {^producer, {:exit_status, status}} ->
        {:error, {:output_bootstrap_exit, status}, %{reader | exit_status: status}}

      {^helper, {:data, <<4, reason::binary>>}} ->
        {:error, error} = reader_error(reason)
        {:error, error, reader}

      {^helper, {:data, _frame}} ->
        {:error, :unexpected_output_reader_frame, reader}

      {^helper, {:exit_status, status}} ->
        {:error, {:output_reader_exit, status}, reader}

      {:EXIT, ^helper, reason} ->
        {:error, {:output_reader_closed, reason}, reader}

      {:EXIT, ^producer, reason} ->
        {:error, {:producer_closed, reason}, reader}
    after
      remaining(deadline) -> {:error, :timeout, reader}
    end
  end

  @spec bootstrap_bytes(t(), integer(), bootstrap_phase(), binary()) ::
          :ok | {:error, term(), t()}
  defp bootstrap_bytes(_reader, _deadline, :producer, <<1>>), do: :ok

  defp bootstrap_bytes(reader, deadline, {:bubblewrap, grant}, <<1, rest::binary>>),
    do: namespace_info(reader, deadline, grant, rest)

  defp bootstrap_bytes(reader, deadline, {:namespace_info, grant, prefix}, bytes)
       when byte_size(prefix) + byte_size(bytes) <= @max_namespace_info,
       do: namespace_info(reader, deadline, grant, prefix <> bytes)

  defp bootstrap_bytes(reader, _deadline, _phase, _bytes),
    do: {:error, :invalid_output_bootstrap, reader}

  @spec namespace_info(t(), integer(), Operation.namespace_grant(), binary()) ::
          :ok | {:error, term(), t()}
  defp namespace_info(reader, deadline, grant, info)
       when byte_size(info) <= @max_namespace_info do
    # The private descriptor supplies a single JSON document, never program output.
    case :binary.match(info, "}\n") do
      {offset, 2} when offset + 2 == byte_size(info) ->
        grant_namespace(reader, deadline, grant, info)

      :nomatch ->
        bootstrap(reader, deadline, {:namespace_info, grant, info})

      _extra ->
        {:error, :invalid_sandbox_namespace, reader}
    end
  end

  defp namespace_info(reader, _deadline, _grant, _info),
    do: {:error, :invalid_sandbox_namespace, reader}

  @spec grant_namespace(t(), integer(), Operation.namespace_grant(), binary()) ::
          :ok | {:error, term(), t()}
  defp grant_namespace(reader, deadline, grant, info) do
    with {:ok, %{"child-pid" => pid}} when is_integer(pid) and pid > 1 <- JSON.decode(info),
         :ok <- grant.(pid, deadline) do
      :ok
    else
      {:error, reason} when is_atom(reason) -> {:error, reason, reader}
      _invalid -> {:error, :invalid_sandbox_namespace, reader}
    end
  end

  @spec demand(t()) :: {:ok, t()} | {:error, term()}
  defp demand(%__MODULE__{eof?: true} = reader), do: {:ok, reader}
  defp demand(%__MODULE__{outstanding?: true} = reader), do: {:ok, reader}

  defp demand(%__MODULE__{helper: helper} = reader) do
    if Port.command(helper, <<5>>) do
      {:ok, %{reader | outstanding?: true}}
    else
      {:error, :output_reader_closed}
    end
  rescue
    ArgumentError -> {:error, :output_reader_closed}
  end

  @spec receive_next(t(), integer()) :: next_result()
  defp receive_next(%__MODULE__{eof?: true, exit_status: status} = reader, _deadline)
       when is_integer(status) do
    close(reader)
    {:exit_status, status, reader}
  end

  defp receive_next(%__MODULE__{helper: helper, producer: producer} = reader, deadline) do
    receive do
      {^helper, {:data, frame}} ->
        frame(reader, frame, deadline)

      {^helper, {:exit_status, 0}} when reader.eof? ->
        receive_next(reader, deadline)

      {^helper, {:exit_status, status}} ->
        {:error, {:output_reader_exit, status}, reader}

      {^producer, {:exit_status, status}} ->
        receive_next(%{reader | exit_status: status}, deadline)

      {^producer, :eof} ->
        receive_next(reader, deadline)

      {^producer, {:data, _data}} ->
        {:error, :unexpected_producer_output, reader}

      {:EXIT, ^helper, :normal} when reader.eof? ->
        receive_next(reader, deadline)

      {:EXIT, ^helper, reason} ->
        {:error, {:output_reader_closed, reason}, reader}

      {:EXIT, ^producer, :normal} ->
        receive_next(reader, deadline)

      {:EXIT, ^producer, reason} ->
        {:error, {:producer_closed, reason}, reader}
    after
      remaining(deadline) -> {:timeout, reader}
    end
  end

  @spec frame(t(), binary(), integer()) :: next_result()
  defp frame(%__MODULE__{outstanding?: true} = reader, <<2, bytes::binary>>, _deadline)
       when byte_size(bytes) > 0 and byte_size(bytes) <= @max_data_bytes do
    {:data, bytes, %{reader | outstanding?: false}}
  end

  defp frame(%__MODULE__{outstanding?: true, producer: producer} = reader, <<3>>, deadline) do
    Port.command(producer, <<2>>)
    receive_next(%{reader | outstanding?: false, eof?: true}, deadline)
  rescue
    ArgumentError -> {:error, :producer_closed_before_output_eof, reader}
  end

  defp frame(reader, <<4, reason::binary>>, _deadline) do
    {:error, error} = reader_error(reason)
    {:error, error, reader}
  end

  defp frame(reader, _frame, _deadline), do: {:error, :invalid_output_reader_frame, reader}

  @spec reader_error(binary()) :: {:error, term()}
  defp reader_error(reason) when byte_size(reason) <= @max_error_bytes do
    {:error, {:output_reader_error, String.replace_invalid(reason)}}
  end

  defp reader_error(_reason), do: {:error, :invalid_output_reader_error}

  @spec close_port(port()) :: :ok
  defp close_port(port) do
    try do
      Port.close(port)
    rescue
      ArgumentError -> :ok
    end

    drain_port(port)
  end

  @spec drain_port(port()) :: :ok
  defp drain_port(port) do
    receive do
      {^port, _message} -> drain_port(port)
      {:EXIT, ^port, _reason} -> drain_port(port)
    after
      0 -> :ok
    end
  end

  @spec remaining(integer()) :: non_neg_integer()
  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)
end
