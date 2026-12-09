defmodule MingaEditor.Effects.TodoSearch.Port do
  @moduledoc """
  Executes the bounded git and grep Ports used by TODO search.

  Commands have a five-second timeout and an 8 MiB total-output ceiling. When
  either bound is crossed, the direct child is killed and its Port is closed and
  drained before the result is returned (`Minga.ExternalCommand.Port`). Workspace authorization remains
  in `MingaEditor.Effects.TodoSearch` and must complete before this module is
  called.
  """

  alias Minga.ExternalCommand

  @command_timeout_ms 5_000
  @max_timeout_ms 4_294_967_295
  @max_output_bytes 8 * 1_024 * 1_024
  @output_limit_status 125

  @typedoc "A completed TODO-search command result."
  @type result :: {String.t(), non_neg_integer()}

  @typedoc "`command_backend:` names the `Minga.ExternalCommand` backend for this call; production uses a Port."
  @type run_opts :: [command_backend: ExternalCommand.backend() | module()]

  @doc "Runs one TODO-search command through a Port with bounded time and output."
  @callback run(String.t(), [String.t()]) :: result()

  @doc "Runs the command with an absolute deadline. Defaults to 5 seconds."
  @spec run(String.t(), [String.t()], 1..4_294_967_295, run_opts()) :: result()
  def run(command, args, timeout_ms \\ @command_timeout_ms, opts \\ [])
      when is_binary(command) and is_list(args) and is_integer(timeout_ms) and
             timeout_ms > 0 and timeout_ms <= @max_timeout_ms do
    case System.find_executable(command) do
      nil ->
        {"#{command} executable not found", 127}

      executable ->
        start(ExternalCommand.backend(opts, ExternalCommand.Port), executable, args, timeout_ms)
    end
  rescue
    error -> {Exception.message(error), 1}
  end

  @spec start(ExternalCommand.backend(), String.t(), [String.t()], pos_integer()) :: result()
  defp start(backend, executable, args, timeout_ms) do
    case ExternalCommand.start(backend, executable, args, stderr_to_stdout: true) do
      {:ok, handle} ->
        deadline = System.monotonic_time(:millisecond) + timeout_ms
        collect(backend, handle, [], 0, deadline)

      {:error, %{__exception__: true} = error} ->
        {Exception.message(error), 1}

      {:error, reason} ->
        {inspect(reason), 1}
    end
  end

  # The deadline is the wait the backend is given; a backend that reports the wait passed has reached it.
  @spec collect(
          ExternalCommand.backend(),
          ExternalCommand.handle(),
          iodata(),
          non_neg_integer(),
          integer()
        ) ::
          result()
  defp collect({module, _opts} = backend, handle, acc, byte_count, deadline) do
    case module.next(handle, remaining_timeout(deadline)) do
      {:data, chunk, handle} ->
        collect_chunk(backend, handle, acc, byte_count + byte_size(chunk), chunk, deadline)

      {:exit_status, status, _handle} ->
        {acc |> Enum.reverse() |> IO.iodata_to_binary(), status}

      {:timeout, handle} ->
        stop(backend, handle, {"command timed out", 124})

      {:error, reason, handle} ->
        stop(backend, handle, {"command failed: #{inspect(reason)}", 1})
    end
  end

  @spec collect_chunk(
          ExternalCommand.backend(),
          ExternalCommand.handle(),
          iodata(),
          non_neg_integer(),
          binary(),
          integer()
        ) :: result()
  defp collect_chunk(backend, handle, _acc, byte_count, _chunk, _deadline)
       when byte_count > @max_output_bytes do
    stop(
      backend,
      handle,
      {"command output exceeded #{@max_output_bytes} bytes", @output_limit_status}
    )
  end

  defp collect_chunk(backend, handle, acc, byte_count, chunk, deadline),
    do: collect(backend, handle, [chunk | acc], byte_count, deadline)

  @spec stop(ExternalCommand.backend(), ExternalCommand.handle(), result()) :: result()
  defp stop({module, _opts}, handle, result) do
    module.stop(handle)
    result
  end

  @spec remaining_timeout(integer()) :: non_neg_integer()
  defp remaining_timeout(deadline) do
    max(deadline - System.monotonic_time(:millisecond), 0)
  end
end
