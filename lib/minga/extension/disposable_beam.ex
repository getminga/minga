defmodule Minga.Extension.DisposableBeam do
  @moduledoc false

  alias Minga.Extension.ArtifactValidator
  alias Minga.Extension.HexIsolatedInstall
  alias Minga.Extension.IsolatedCompiler
  alias Minga.Extension.OSProcessTree
  alias Minga.SecureFile

  @max_request_bytes 256 * 1024
  @max_output_bytes 64 * 1024
  # The Hex installer streams Mix's own output so a background install can show it live.
  @max_installer_output_bytes 16 * 1024 * 1024
  @line_bytes 1_024
  # The longest line handed to `:on_line`. A longer one is dropped whole, because cutting it could split a credential
  # in two pieces that a redaction can no longer recognise.
  @max_record_bytes 16 * 1024
  @startup_attempts 2

  @type mode :: :compiler | :validator | :hex_installer
  @type run_error ::
          :executable_unavailable
          | :output_limit_exceeded
          | :request_too_large
          | :timeout
          | {:exit_status, non_neg_integer()}
          | {:port_failed, term()}
          | {:request_write_failed, term()}

  @typedoc """
  Called with each whole line the worker prints, newline included when the line ended. A line longer than the record limit is replaced by a note that it was left out.
  """
  @type on_line :: (String.t() -> term())

  @typedoc "Options for `run/5`."
  @type run_option ::
          {:on_line, on_line()}
          | {:executable, String.t()}
          | {:output_limit, pos_integer()}
          | {:max_record_bytes, pos_integer()}

  @doc """
  Runs one allowlisted worker in a standalone disposable BEAM OS process.

  Options: `:on_line` is called with each whole line the worker prints while it runs; `:executable` replaces the `erl` found on the path, and `:output_limit` and `:max_record_bytes` replace the output budget and the longest line, for tests. Every byte the worker prints counts against the budget, line ends included, and the deadline is checked before each line is handed over, so a backlog of output can never hold a timeout off.
  """
  @spec run(mode(), map(), String.t(), timeout(), [run_option()]) ::
          :ok | {:error, run_error()}
  def run(mode, request, request_parent, timeout, opts \\ [])
      when mode in [:compiler, :validator, :hex_installer] and is_map(request) and
             is_binary(request_parent) and
             is_integer(timeout) and timeout > 0 and is_list(opts) do
    request_path = Path.join(request_parent, ".beam-request-#{unique_suffix()}.json")
    binary = JSON.encode!(request)

    result =
      with :ok <- request_size(binary),
           :ok <- write_request(request_path, binary),
           {:ok, executable} <- executable(opts) do
        run_port(executable, mode, request_path, timeout, @startup_attempts, opts)
      end

    File.rm(request_path)
    result
  end

  @doc false
  @spec main() :: no_return()
  def main do
    status =
      case :init.get_plain_arguments() do
        [mode, request_path] -> run_worker(to_string(mode), to_string(request_path))
        _other -> 64
      end

    :erlang.halt(status)
  end

  @spec run_worker(String.t(), String.t()) :: non_neg_integer()
  defp run_worker(mode, request_path) do
    with {:ok, binary} <- SecureFile.read(request_path, @max_request_bytes),
         {:ok, request} when is_map(request) <- JSON.decode(binary),
         :ok <- dispatch(mode, request) do
      0
    else
      _other -> 65
    end
  rescue
    _error -> 70
  catch
    _kind, _reason -> 70
  end

  @spec dispatch(String.t(), map()) :: :ok
  defp dispatch("compiler", request), do: IsolatedCompiler.run_disposable(request)
  defp dispatch("validator", request), do: ArtifactValidator.run_disposable(request)
  defp dispatch("hex_installer", request), do: HexIsolatedInstall.run_disposable(request)
  defp dispatch(_mode, _request), do: :invalid_mode

  @spec request_size(binary()) :: :ok | {:error, :request_too_large}
  defp request_size(binary) when byte_size(binary) <= @max_request_bytes, do: :ok
  defp request_size(_binary), do: {:error, :request_too_large}

  @spec write_request(String.t(), binary()) :: :ok | {:error, run_error()}
  defp write_request(path, binary) do
    case File.write(path, binary, [:binary, :exclusive]) do
      :ok -> :ok
      {:error, reason} -> {:error, {:request_write_failed, reason}}
    end
  end

  @spec executable(keyword()) :: {:ok, String.t()} | {:error, :executable_unavailable}
  defp executable(opts) do
    case Keyword.get_lazy(opts, :executable, fn -> System.find_executable("erl") end) do
      nil -> {:error, :executable_unavailable}
      path -> {:ok, path}
    end
  end

  @spec open_port(String.t(), mode(), String.t()) ::
          {:ok, port()} | {:error, {:port_failed, term()}}
  defp open_port(executable, mode, request_path) do
    arguments = beam_arguments(mode, request_path)

    port =
      Port.open(
        {:spawn_executable, executable},
        [
          :binary,
          :exit_status,
          :use_stdio,
          :stderr_to_stdout,
          :hide,
          {:line, @line_bytes},
          {:env, child_env(mode)},
          {:args, arguments}
        ]
      )

    {:ok, port}
  rescue
    error -> {:error, {:port_failed, Exception.message(error)}}
  end

  # Package compile-time code runs in the Hex installer, so it gets no Minga provider secrets.
  @spec child_env(mode()) :: [{charlist(), false}]
  defp child_env(:hex_installer), do: HexIsolatedInstall.child_env()
  defp child_env(_mode), do: []

  @spec run_port(String.t(), mode(), String.t(), timeout(), pos_integer(), keyword()) ::
          :ok | {:error, run_error()}
  defp run_port(executable, mode, request_path, timeout, attempts, opts) do
    watch = %{
      limit: Keyword.get(opts, :output_limit, output_limit(mode)),
      max_record: Keyword.get(opts, :max_record_bytes, @max_record_bytes),
      on_line: Keyword.get(opts, :on_line),
      record: []
    }

    with {:ok, port} <- open_port(executable, mode, request_path) do
      case await_exit(port, timeout, watch) do
        {:error, {:exit_status, _status}} when attempts > 1 ->
          safe_close(port)
          flush_port(port)
          run_port(executable, mode, request_path, timeout, attempts - 1, opts)

        result ->
          result
      end
    end
  end

  @spec beam_arguments(mode(), String.t()) :: [String.t()]
  defp beam_arguments(mode, request_path) do
    code_paths =
      :code.get_path()
      |> Enum.map(&(&1 |> to_string() |> Path.expand()))
      |> Enum.uniq()
      |> Enum.flat_map(&["-pa", &1])

    ["+S", "2:2", "+A", "1", "-noshell", "-noinput"] ++
      release_boot_arguments() ++
      code_paths ++
      [
        "-eval",
        "'Elixir.Minga.Extension.DisposableBeam':main().",
        "-extra",
        Atom.to_string(mode),
        request_path
      ]
  end

  @spec release_boot_arguments() :: [String.t()]
  defp release_boot_arguments do
    case {System.get_env("RELEASE_ROOT"), System.get_env("RELEASE_VSN")} do
      {root, version} when is_binary(root) and is_binary(version) ->
        [
          "-boot",
          Path.join([root, "releases", version, "start_clean"]),
          "-boot_var",
          "RELEASE_LIB",
          Path.join(root, "lib")
        ]

      _development ->
        []
    end
  end

  @spec output_limit(mode()) :: pos_integer()
  defp output_limit(:hex_installer), do: @max_installer_output_bytes
  defp output_limit(_mode), do: @max_output_bytes

  @spec await_exit(port(), timeout(), map()) :: :ok | {:error, run_error()}
  defp await_exit(port, timeout, watch) do
    deadline = System.monotonic_time(:millisecond) + timeout
    await_port(port, deadline, 0, watch)
  end

  @spec await_port(port(), integer(), non_neg_integer(), map()) :: :ok | {:error, run_error()}
  defp await_port(port, deadline, output_bytes, watch) do
    remaining = deadline - System.monotonic_time(:millisecond)

    # Checked before anything is taken from the mailbox: a worker that floods its output would otherwise keep a
    # message waiting on every turn, and the `after` clause below would never fire.
    if remaining <= 0 do
      kill(port)
      {:error, :timeout}
    else
      receive_port(port, deadline, output_bytes, watch, remaining)
    end
  end

  @spec receive_port(port(), integer(), non_neg_integer(), map(), pos_integer()) ::
          :ok | {:error, run_error()}
  defp receive_port(port, deadline, output_bytes, watch, remaining) do
    receive do
      {^port, {:data, data}} ->
        next = output_bytes + output_size(data)
        continue_after_output(port, deadline, next, watch, data)

      {^port, {:exit_status, 0}} ->
        flush_record(watch)
        :ok

      {^port, {:exit_status, status}} ->
        {:error, {:exit_status, status}}

      {^port, :eof} ->
        await_port(port, deadline, output_bytes, watch)

      {:EXIT, ^port, reason} ->
        {:error, {:port_failed, reason}}
    after
      remaining ->
        kill(port)
        {:error, :timeout}
    end
  end

  @spec continue_after_output(port(), integer(), non_neg_integer(), map(), term()) ::
          :ok | {:error, run_error()}
  defp continue_after_output(port, _deadline, output_bytes, %{limit: limit}, _data)
       when output_bytes > limit do
    kill(port)
    {:error, :output_limit_exceeded}
  end

  defp continue_after_output(port, deadline, output_bytes, watch, data),
    do: await_port(port, deadline, output_bytes, collect(watch, data))

  # The port splits a long line into pieces of `@line_bytes`; the pieces are put back together into the whole line
  # before anyone sees it, up to the record limit.
  @spec collect(map(), binary() | {:eol | :noeol, binary()}) :: map()
  defp collect(%{on_line: nil} = watch, _data), do: watch

  defp collect(watch, {:noeol, piece}), do: add_piece(watch, piece)

  defp collect(watch, {:eol, piece}) do
    watch = add_piece(watch, piece)

    case watch.record do
      :overflow ->
        report_text(
          watch.on_line,
          "[a line longer than #{watch.max_record} bytes was left out]\n"
        )

      pieces ->
        report_text(watch.on_line, IO.iodata_to_binary([pieces, "\n"]))
    end

    %{watch | record: []}
  end

  defp collect(watch, text) when is_binary(text), do: add_piece(watch, text)

  @spec add_piece(map(), binary()) :: map()
  defp add_piece(%{record: :overflow} = watch, _piece), do: watch

  defp add_piece(watch, piece) do
    record = [watch.record, piece]

    if IO.iodata_length(record) > watch.max_record,
      do: %{watch | record: :overflow},
      else: %{watch | record: record}
  end

  # The last line, when the worker exited without ending it.
  @spec flush_record(map()) :: :ok
  defp flush_record(%{on_line: on_line, record: pieces})
       when is_list(pieces) and on_line != nil do
    case IO.iodata_to_binary(pieces) do
      "" -> :ok
      text -> report_text(on_line, text)
    end
  end

  defp flush_record(_watch), do: :ok

  @spec report_text(on_line(), binary()) :: :ok
  defp report_text(on_line, text) do
    _ = on_line.(text)
    :ok
  end

  # Every byte the worker sent, the line end the port strips included.
  @spec output_size(binary() | {:eol | :noeol, binary()}) :: non_neg_integer()
  defp output_size(binary) when is_binary(binary), do: byte_size(binary)
  defp output_size({:eol, binary}), do: byte_size(binary) + 1
  defp output_size({:noeol, binary}), do: byte_size(binary)

  # Stops the worker and the build tools it started; see OSProcessTree for why a process-group signal is not enough.
  #
  # Stopping the tree runs `kill` and `ps` through their own ports, and each wait for their output scans this
  # process's whole mailbox. A flooding worker adds lines faster than those scans get through them, so the stop would
  # take seconds while the mailbox grew to tens of millions of lines. So the port first goes to a process that drops
  # its output, the backlog already here is dropped, and only then is the tree stopped. The port stays open until the
  # tree is stopped, because closing it first could let the worker exit and leave its build tools running.
  @spec kill(port()) :: :ok
  defp kill(port) do
    case Port.info(port, :os_pid) do
      {:os_pid, os_pid} -> kill_tree(port, os_pid)
      nil -> flush_port(port)
    end
  end

  @spec kill_tree(port(), pos_integer()) :: :ok
  defp kill_tree(port, os_pid) do
    owner = self()
    {sink, sink_ref} = spawn_monitor(fn -> discard_output(owner) end)
    hand_over(port, sink)
    flush_port(port)
    OSProcessTree.kill(os_pid)
    safe_close(port)

    # Killed rather than asked to stop, so the output it has not yet dropped goes with it instead of being read first.
    Process.exit(sink, :kill)

    receive do
      {:DOWN, ^sink_ref, :process, ^sink, _reason} -> :ok
    end
  end

  # The port may exit between the caller's last look and the hand-over, and then there is nothing left to hand over.
  @spec hand_over(port(), pid()) :: :ok
  defp hand_over(port, sink) do
    Port.connect(port, sink)
    Process.unlink(port)
    :ok
  rescue
    ArgumentError -> :ok
  end

  # Owns the worker's port while its tree is stopped and drops whatever arrives, always from the head of the mailbox,
  # so each line costs the same however far behind it falls. It exits if the caller dies, and the port, linked to its
  # owner, closes with it.
  @spec discard_output(pid()) :: :ok
  defp discard_output(owner) do
    owner_ref = Process.monitor(owner)
    discard_until_owner_down(owner, owner_ref)
  end

  @spec discard_until_owner_down(pid(), reference()) :: :ok
  defp discard_until_owner_down(owner, owner_ref) do
    receive do
      {:DOWN, ^owner_ref, :process, ^owner, _reason} -> :ok
      _output -> discard_until_owner_down(owner, owner_ref)
    end
  end

  @spec safe_close(port()) :: :ok
  defp safe_close(port) do
    if Port.info(port) != nil, do: Port.close(port)
    :ok
  rescue
    _error -> :ok
  end

  @spec flush_port(port()) :: :ok
  defp flush_port(port) do
    receive do
      {^port, _message} -> flush_port(port)
      {:EXIT, ^port, _reason} -> flush_port(port)
    after
      0 -> :ok
    end
  end

  @spec unique_suffix() :: String.t()
  defp unique_suffix do
    12
    |> :crypto.strong_rand_bytes()
    |> Base.url_encode64(padding: false)
  end
end
