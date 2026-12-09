defmodule MingaAgent.Tools.OutputLimit do
  @moduledoc """
  UTF-8-safe output truncation for model-facing agent tool results.
  """

  alias Minga.ExternalCommand
  alias MingaAgent.Tools.OutputLimit.Result
  alias MingaAgent.Tools.SandboxBackend.Resolver, as: SandboxResolver
  alias MingaAgent.Tools.SandboxDenial
  alias MingaAgent.Tools.SandboxPolicy

  @default_max_bytes 51_200
  @default_timeout_ms 10_000

  @type command_status :: Result.status()
  @type command_result :: Result.t()
  @type command_opts :: [
          cd: String.t(),
          stderr_to_stdout: boolean(),
          max_bytes: pos_integer(),
          timeout_ms: pos_integer(),
          sandbox: SandboxPolicy.t(),
          sandbox_backend: module(),
          command_backend: ExternalCommand.backend() | module()
        ]

  @typep output_state ::
           {chunks :: [binary()], retained_bytes :: non_neg_integer(), truncated? :: boolean()}
  @typep collecting_output_state ::
           {chunks :: [binary()], retained_bytes :: non_neg_integer(), false}

  @doc "Returns the default byte cap used for model-facing tool output."
  @spec default_max_bytes() :: pos_integer()
  def default_max_bytes, do: @default_max_bytes

  @doc "Returns the default wall-clock timeout for bounded command collection."
  @spec default_timeout_ms() :: pos_integer()
  def default_timeout_ms, do: @default_timeout_ms

  @doc """
  Collects an explicitly non-retained utility command under a finite byte allowance.
  This allowance terminates the producer, unlike the presentation-only cap used
  by retained shell captures.

  With the sandbox on (`:agent_sandbox_enabled`) the command runs confined: `:sandbox` must be a `SandboxPolicy`. Without one, or when the backend cannot build a sandbox and the user asked for refusal, nothing is started and the result has status `:refused` and a message beginning "Command not run". With the sandbox off the command runs as it always did.
  """
  @spec collect_command(String.t(), [String.t()], command_opts()) :: command_result()
  def collect_command(cmd, args, opts \\ []) when is_binary(cmd) and is_list(args) do
    case confined_argv(cmd, args, opts) do
      {:ok, [executable | confined_args]} ->
        executable |> run_command(confined_args, opts) |> report_backend_failure()

      {:error, message} ->
        Result.new(message, :refused, {:incomplete, :capture_failed})
    end
  after
    SandboxResolver.release()
  end

  # A backend that could not start the command exits nonzero with its own error text.
  # That must not look like an empty search or an ordinary failure.
  @spec report_backend_failure(command_result()) :: command_result()
  defp report_backend_failure(%Result{status: status, output: output} = result)
       when is_integer(status) do
    if SandboxDenial.backend_failure?(status, output) do
      Result.new(
        SandboxDenial.backend_failure_message(output),
        :refused,
        {:incomplete, :capture_failed}
      )
    else
      result
    end
  end

  defp report_backend_failure(result), do: result

  @spec confined_argv(String.t(), [String.t()], command_opts()) ::
          {:ok, [String.t(), ...]} | {:error, String.t()}
  defp confined_argv(cmd, args, opts) do
    case Keyword.get(opts, :sandbox) do
      %SandboxPolicy{} = policy ->
        resolver_opts =
          case opts[:sandbox_backend] do
            nil -> []
            backend -> [backend: backend]
          end

        case SandboxResolver.wrap_argv(policy, [cmd | args], resolver_opts) do
          {:ok, argv} -> {:ok, argv}
          {:error, refusal} -> {:error, SandboxResolver.refusal_message(refusal)}
        end

      nil ->
        if SandboxResolver.enabled?(),
          do:
            {:error,
             "Command not run: no sandbox policy was supplied, and the sandbox is on, so Minga does not run agent commands without one."},
          else: {:ok, [cmd | args]}
    end
  end

  @spec run_command(String.t(), [String.t()], command_opts()) :: command_result()
  defp run_command(cmd, args, opts) do
    max_bytes = Keyword.get(opts, :max_bytes, @default_max_bytes)
    timeout_ms = Keyword.get(opts, :timeout_ms, @default_timeout_ms)
    backend = ExternalCommand.backend(opts, ExternalCommand.Port)
    start_opts = Keyword.take(opts, [:cd, :stderr_to_stdout])

    case ExternalCommand.start(backend, cmd, args, start_opts) do
      {:ok, handle} ->
        collect(backend, handle, {[], 0, false}, max_bytes, deadline(timeout_ms))

      # A command that cannot be spawned raises, as `Port.open/2` does; callers report a missing executable.
      {:error, %{__exception__: true} = error} ->
        raise error

      {:error, reason} ->
        raise ErlangError, original: reason
    end
  end

  @doc "Truncates `output` to `max_bytes` without splitting UTF-8 codepoints."
  @spec truncate_utf8(String.t(), non_neg_integer(), String.t()) :: String.t()
  def truncate_utf8(output, max_bytes, _marker) when byte_size(output) <= max_bytes, do: output

  def truncate_utf8(output, max_bytes, marker) do
    utf8_prefix(output, max_bytes) <> marker
  end

  @doc "Returns at most `max_bytes` from the front of `output` without splitting UTF-8 codepoints."
  @spec utf8_prefix(binary(), non_neg_integer()) :: String.t()
  def utf8_prefix(_output, limit) when limit <= 0, do: ""

  def utf8_prefix(output, limit) when is_binary(output) do
    prefix = binary_part(output, 0, min(limit, byte_size(output)))

    case :unicode.characters_to_binary(prefix) do
      text when is_binary(text) -> text
      {:incomplete, text, _tail} -> text
      {:error, text, _rest} -> text
    end
  end

  @doc "Splits command output into complete lines, dropping a truncated final line."
  @spec complete_lines(String.t(), boolean()) :: [String.t()]
  def complete_lines(output, true) do
    output
    |> String.split("\n", trim: true)
    |> maybe_drop_truncated_tail(String.ends_with?(output, "\n"))
  end

  def complete_lines(output, false), do: String.split(output, "\n", trim: true)

  @spec maybe_drop_truncated_tail([String.t()], boolean()) :: [String.t()]
  defp maybe_drop_truncated_tail(lines, true), do: lines
  defp maybe_drop_truncated_tail([] = lines, false), do: lines
  defp maybe_drop_truncated_tail(lines, false), do: Enum.drop(lines, -1)

  # The deadline is the wait the backend is given; a backend that reports the wait passed has reached it.
  @spec collect(
          ExternalCommand.backend(),
          ExternalCommand.handle(),
          collecting_output_state(),
          pos_integer(),
          integer()
        ) :: command_result()
  defp collect({module, _opts} = backend, handle, output_state, max_bytes, deadline_ms) do
    case module.next(handle, remaining_ms(deadline_ms)) do
      {:data, data, handle} ->
        if expired?(deadline_ms) do
          timed_out(backend, handle, output_state)
        else
          collect_after_data(
            backend,
            handle,
            retain_output(output_state, data, max_bytes),
            max_bytes,
            deadline_ms
          )
        end

      {:exit_status, exit_code, _handle} ->
        Result.new(output_state_to_binary(output_state), exit_code, :complete)

      {:timeout, handle} ->
        timed_out(backend, handle, output_state)

      {:error, _reason, handle} ->
        module.stop(handle)

        Result.new(
          output_state_to_binary(output_state),
          :terminated,
          {:incomplete, :capture_failed}
        )
    end
  end

  @spec timed_out(ExternalCommand.backend(), ExternalCommand.handle(), output_state()) ::
          command_result()
  defp timed_out({module, _opts}, handle, output_state) do
    module.stop(handle)
    Result.new(output_state_to_binary(output_state), :timeout, {:incomplete, :timeout})
  end

  @spec collect_after_data(
          ExternalCommand.backend(),
          ExternalCommand.handle(),
          output_state(),
          pos_integer(),
          integer()
        ) :: command_result()
  defp collect_after_data(
         {module, _opts},
         handle,
         {_chunks, _bytes, true} = output_state,
         _max,
         _deadline
       ) do
    module.stop(handle)

    Result.new(
      output_state_to_binary(output_state),
      :terminated,
      {:incomplete, :capture_byte_limit}
    )
  end

  defp collect_after_data(
         backend,
         handle,
         {_chunks, _bytes, false} = output_state,
         max_bytes,
         deadline_ms
       ) do
    collect(backend, handle, output_state, max_bytes, deadline_ms)
  end

  @spec retain_output(collecting_output_state(), binary(), pos_integer()) :: output_state()
  defp retain_output({chunks, retained_bytes, false}, data, max_bytes) do
    remaining = max_bytes - retained_bytes

    if byte_size(data) <= remaining do
      {[data | chunks], retained_bytes + byte_size(data), false}
    else
      prefix = binary_part(data, 0, max(remaining, 0))
      chunks = if prefix == "", do: chunks, else: [prefix | chunks]
      {chunks, max_bytes, true}
    end
  end

  @spec output_state_to_binary(output_state()) :: String.t()
  defp output_state_to_binary({chunks, _retained_bytes, truncated?}) do
    output = chunks |> Enum.reverse() |> IO.iodata_to_binary()

    if truncated? do
      utf8_prefix(output, byte_size(output))
    else
      output
    end
  end

  @spec deadline(pos_integer()) :: integer()
  defp deadline(timeout_ms), do: System.monotonic_time(:millisecond) + timeout_ms

  @spec expired?(integer()) :: boolean()
  defp expired?(deadline_ms), do: System.monotonic_time(:millisecond) >= deadline_ms

  @spec remaining_ms(integer()) :: non_neg_integer()
  defp remaining_ms(deadline_ms), do: max(deadline_ms - System.monotonic_time(:millisecond), 0)
end
