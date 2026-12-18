defmodule MingaAgent.Tools.Shell do
  @moduledoc """
  Runs a shell command in the project root directory.

  Commands execute via a BEAM Port for incremental output streaming.
  When an `on_output` callback is provided, output is debounced and
  flushed at most every 200ms to avoid flooding the UI. If the command
  produces no output for 3 seconds, a "running..." indicator is sent.
  Stdout and stderr are merged. The exit code is included in the result
  so the caller knows if the command succeeded.

  With the sandbox on (`:agent_sandbox_enabled`) a command runs confined. The
  caller must pass a `:sandbox` `MingaAgent.Tools.SandboxPolicy`; without one the
  command is refused and never started. When no backend can confine, the command
  is refused too, or, unless `:agent_sandbox_fail_if_unavailable` is set, runs
  unconfined after the Session has warned and had it approved. A command that
  matches `:agent_sandbox_excluded_commands` also runs unconfined, through
  approval. With the sandbox off, commands start exactly as they did before the
  sandbox existed. A confined command that exits nonzero with output showing the
  sandbox blocked it gets a `[sandbox: ...]` notice appended.

  The output the model reads is bounded by `MingaAgent.Tools.OutputSink`: the
  first 20 KiB and a rolling tail within 50 KiB, with a marker where the middle
  was left out, and lines over 768 bytes cut. A command keeps running however
  much it prints. With an artifact store, the full output is retained as well:
  the first 3 MiB stream to the store as they arrive, later output is held as a
  rolling tail, and the stored capture is at most 16 MiB. A capture that had to
  leave out the middle holds the first 3 MiB, a marker naming how many bytes
  were left out, and the tail, and is recorded as incomplete
  (`:capture_byte_limit`). The exit code is reported through `:on_exit_status`,
  separately from the output text.
  """

  @typedoc "Options for shell execution."
  @type execute_opts :: [
          on_output: (String.t() -> :ok),
          on_exit_status: (integer() -> :ok),
          on_data: (binary() -> :ok),
          input?: boolean(),
          on_input_ready: (Minga.ExternalCommand.input_writer() -> :ok),
          running_indicator_ms: pos_integer(),
          env: [{String.t(), String.t()}],
          artifact_store: GenServer.server() | nil,
          capture_key: term() | nil,
          helper_path: String.t(),
          register_group: MingaAgent.Tools.Shell.Operation.register_group(),
          sandbox: MingaAgent.Tools.SandboxPolicy.t(),
          sandbox_backend: module(),
          monotonic_ms: (-> integer()),
          command_backend: Minga.ExternalCommand.backend() | module()
        ]

  alias Minga.ExternalCommand
  alias MingaAgent.ArtifactStore.Capture
  alias MingaAgent.Tool.Output
  alias MingaAgent.Tools.OutputCapture
  alias MingaAgent.Tools.SandboxBackend.Resolver, as: SandboxResolver
  alias MingaAgent.Tools.SandboxDenial
  alias MingaAgent.Tools.SandboxPolicy
  alias MingaAgent.Tools.OutputLimit
  alias MingaAgent.Tools.OutputSink
  alias MingaAgent.Tools.RollingTail
  alias MingaAgent.Tools.Shell.OutputReader

  @typedoc "Seconds the command may run, or `:infinity` for a command that runs until it is stopped (a service)."
  @type timeout_secs :: pos_integer() | :infinity

  @type result :: {:ok, String.t() | Output.t()} | {:error, term()}
  @typep capture :: {GenServer.server(), Capture.t()} | nil
  @typep transport :: ExternalCommand.handle()

  @debounce_ms 200
  @running_indicator_ms 3_000
  @max_output_bytes OutputLimit.default_max_bytes()

  # The retained capture: the first 3 MiB stream to the store, then a rolling tail keeps the capture within 16 MiB
  # (the artifact store's default per-capture limit), leaving room for the omission marker.
  @spill_head_bytes 3 * 1024 * 1024
  @spill_max_bytes 16 * 1024 * 1024
  @spill_tail_bytes @spill_max_bytes - @spill_head_bytes - 256

  # A command with no deadline still has to start within this long.
  @startup_ms 60_000

  @doc """
  Runs `command` in the given `cwd` with a `timeout_secs` limit.

  The command is passed to `/bin/sh -c` for shell expansion (pipes, globs, etc.).
  Returns `{:ok, output}` with the combined stdout/stderr and exit code.

  Options:
    - `:on_output` — callback function invoked with batched output chunks.
      Debounced to at most one call every #{@debounce_ms}ms. If the command
      produces no output for #{@running_indicator_ms}ms, a "running..."
      indicator is sent.
    - `:on_exit_status` — callback invoked once with the command's exit code when it
      finishes before the deadline. Not invoked on timeout or start failure.
    - `:on_data` — callback invoked with every raw output chunk as it arrives,
      undebounced and uncapped, for a caller that keeps its own bounded view.
    - `:input?` — when true, the command reads standard input from a pipe instead
      of `/dev/null`, and `:on_input_ready` is invoked once with the writer for
      that input (`t:Minga.ExternalCommand.input_writer/0`).
    - `:running_indicator_ms` — override the silence threshold before sending
      a "running..." indicator (default: #{@running_indicator_ms})
    - `:monotonic_ms` — clock for output collection: the deadline, debounce and
      running indicator are measured on it. Startup and teardown always use the
      VM clock.
    - `:command_backend` — the `Minga.ExternalCommand` backend that runs the
      command, as `{module, opts}`. Defaults to `Shell.OutputReader`.
    - `:env` — additional environment variables for the command. With the
      sandbox on they join the policy's environment (the host environment minus
      credential-looking names); with it off they are added to the host
      environment.
    - `:sandbox` — the `SandboxPolicy` confining the command and every
      descendant (required while the sandbox is on).
    - `:sandbox_backend` — names a real backend explicitly (enforcement tests).
  """
  @spec execute(String.t(), String.t(), timeout_secs(), execute_opts()) :: result()
  def execute(command, cwd, timeout_secs, opts \\ [])
      when is_binary(command) and is_binary(cwd) and
             (is_integer(timeout_secs) or timeout_secs == :infinity) do
    run(command, cwd, timeout_secs, opts, nil)
  end

  @doc """
  Admits durable retention before running the command once. Raw stdout/stderr
  stream directly to ArtifactStore; only the model/UI preview is capped at 51KB.
  Quota, timeout and storage failures stop the producer and cannot report a
  complete capture. The returned reference addresses only raw producer bytes,
  including trailing whitespace, never status text or presentation markers.
  """
  @spec capture(String.t(), String.t(), timeout_secs(), execute_opts()) :: result()
  def capture(command, cwd, timeout_secs, opts)
      when is_binary(command) and is_binary(cwd) and
             (is_integer(timeout_secs) or timeout_secs == :infinity) do
    store = Keyword.get(opts, :artifact_store)

    with {:ok, capture} <- OutputCapture.begin_stream(store, Keyword.get(opts, :capture_key)) do
      run(command, cwd, timeout_secs, opts, {store, capture})
    end
  end

  @spec run(String.t(), String.t(), timeout_secs(), execute_opts(), capture()) :: result()
  defp run(command, cwd, timeout_secs, opts, capture) do
    clock = Keyword.get(opts, :monotonic_ms, fn -> System.monotonic_time(:millisecond) end)
    now = clock.()
    backend = ExternalCommand.backend(opts, OutputReader)

    state = %{
      backend: backend,
      deadline: deadline(now, timeout_secs),
      clock: clock,
      on_output: Keyword.get(opts, :on_output),
      on_exit_status: Keyword.get(opts, :on_exit_status),
      on_data: Keyword.get(opts, :on_data),
      sandbox: denial_policy(command, opts),
      indicator_ms: Keyword.get(opts, :running_indicator_ms, @running_indicator_ms),
      sink: OutputSink.new(),
      pending: empty_output_state(),
      last_flush: now,
      last_data: now,
      stream_state: {0, false, ""},
      capture: capture,
      stored_bytes: 0,
      spill: empty_spill()
    }

    vm_now = System.monotonic_time(:millisecond)
    startup_deadline = startup_deadline(vm_now, deadline(vm_now, timeout_secs))
    env = Keyword.get(opts, :env, [])

    case open_output(backend, command, cwd, env, startup_deadline, opts) do
      {:ok, handle} ->
        announce_input(backend, handle, opts)
        collect_output(handle, state)

      {:error, message} ->
        failed_start(state, message)
    end
  after
    SandboxResolver.release()
  end

  @spec deadline(integer(), timeout_secs()) :: integer() | :infinity
  defp deadline(_now, :infinity), do: :infinity
  defp deadline(now, timeout_secs), do: now + timeout_secs * 1_000

  @spec startup_deadline(integer(), integer() | :infinity) :: integer()
  defp startup_deadline(now, :infinity), do: now + @startup_ms
  defp startup_deadline(_now, deadline), do: deadline

  # Integers sort before atoms, so `now >= :infinity` is false: a command without a deadline never times out.
  @spec remaining_ms(collect_state()) :: non_neg_integer() | :infinity
  defp remaining_ms(%{deadline: :infinity}), do: :infinity
  defp remaining_ms(state), do: max(state.deadline - state.clock.(), 0)

  @spec announce_input(ExternalCommand.backend(), transport(), execute_opts()) :: :ok
  defp announce_input({module, _backend_opts}, handle, opts) do
    case {Keyword.get(opts, :input?, false), Keyword.get(opts, :on_input_ready)} do
      {true, ready} when is_function(ready, 1) -> ready.(module.input_writer(handle))
      _no_input -> :ok
    end
  end

  @spec open_output(
          ExternalCommand.backend(),
          String.t(),
          String.t(),
          [{String.t(), String.t()}],
          integer(),
          execute_opts()
        ) :: {:ok, transport()} | {:error, term()}
  defp open_output(backend, command, cwd, env, deadline, opts) do
    case apply_sandbox(command, env, opts) do
      {:ok, {wrapped, transport}} ->
        # With the sandbox on, the policy carries the environment (the backend clears the host's).
        # With it off, the command starts exactly as it always did:
        # the host environment plus the pager and terminal settings.
        port_env =
          if SandboxResolver.enabled?(resolver_opts(opts)), do: [], else: normalized_env() ++ env

        start_opts =
          opts
          |> Keyword.take([:input?, :helper_path, :register_group])
          |> Keyword.merge(
            cd: cwd,
            env: safe_env_charlist(port_env),
            deadline: deadline,
            lifetime_transport: transport
          )

        ExternalCommand.start(backend, "/bin/sh", ["-c", wrapped], start_opts)

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    error -> {:error, Exception.message(error)}
  end

  # With the sandbox on, the command never reaches the spawn without a policy and a working backend (or an explicit,
  # approved unconfined fallback).
  # The caller-supplied and normalized environment become part of the policy,
  # because the backend clears the host environment before starting the command.
  @spec apply_sandbox(String.t(), [{String.t(), String.t()}], execute_opts()) ::
          {:ok, {String.t(), SandboxResolver.shell_transport()}} | {:error, String.t()}
  defp apply_sandbox(command, env, opts) do
    ropts = resolver_opts(opts)

    case Keyword.get(opts, :sandbox) do
      %SandboxPolicy{} = policy ->
        policy = %{policy | env: normalized_env() ++ policy.env ++ env}

        case wrap_shell(policy, command, ropts, opts) do
          {:ok, _wrapped} = result -> result
          {:error, refusal} -> {:error, SandboxResolver.refusal_message(refusal)}
        end

      nil ->
        if SandboxResolver.enabled?(ropts) do
          {:error,
           "Command not run: no sandbox policy was supplied, and the sandbox is on, so Minga does not run agent commands without one."}
        else
          {:ok, {command, :group}}
        end
    end
  end

  @spec wrap_shell(SandboxPolicy.t(), String.t(), [SandboxResolver.option()], execute_opts()) ::
          {:ok, {String.t(), SandboxResolver.shell_transport()}}
          | {:error, {SandboxResolver.refusal(), String.t()}}
  defp wrap_shell(policy, command, resolver_opts, opts) do
    if Keyword.has_key?(opts, :register_group) do
      SandboxResolver.wrap_tracked_shell(
        policy,
        command,
        resolver_opts,
        Keyword.get(opts, :input?, false)
      )
    else
      with {:ok, wrapped} <- SandboxResolver.wrap(policy, command, resolver_opts),
           do: {:ok, {wrapped, :group}}
    end
  end

  # Denial detection explains what the sandbox blocked.
  # A command that ran unconfined (sandbox off, unavailable, or excluded) was blocked by nothing the sandbox did,
  # so it must not get a sandbox notice.
  @spec denial_policy(String.t(), execute_opts()) :: SandboxPolicy.t() | nil
  defp denial_policy(command, opts) do
    case Keyword.get(opts, :sandbox) do
      %SandboxPolicy{} = policy ->
        if SandboxResolver.confined?(policy, command, resolver_opts(opts)), do: policy, else: nil

      nil ->
        nil
    end
  end

  @spec resolver_opts(execute_opts()) :: keyword()
  defp resolver_opts(opts) do
    case Keyword.get(opts, :sandbox_backend) do
      nil -> []
      backend -> [backend: backend]
    end
  end

  @spec failed_start(collect_state(), term()) :: result()
  defp failed_start(%{capture: nil}, :timeout), do: {:error, {:incomplete, :timeout, ""}}

  defp failed_start(state, :timeout),
    do: finish_capture(state, {:incomplete, :timeout}, "\n[command timed out]")

  defp failed_start(%{capture: nil}, message), do: {:error, message}

  defp failed_start(state, message),
    do:
      finish_capture(
        state,
        {:incomplete, :capture_failed},
        "\n[command failed: #{inspect(message)}]"
      )

  @typep output_state ::
           {chunks :: [binary()], retained_bytes :: non_neg_integer(), truncated? :: boolean()}
  @typep stream_state ::
           {sent_bytes :: non_neg_integer(), truncated? :: boolean(), utf8_tail :: binary()}
  @typep spill :: RollingTail.t()
  @typep collect_state :: %{
           backend: ExternalCommand.backend(),
           deadline: integer() | :infinity,
           clock: (-> integer()),
           on_output: (String.t() -> :ok) | nil,
           on_exit_status: (integer() -> :ok) | nil,
           on_data: (binary() -> :ok) | nil,
           sandbox: SandboxPolicy.t() | nil,
           indicator_ms: pos_integer(),
           sink: OutputSink.t(),
           pending: output_state(),
           last_flush: integer(),
           last_data: integer(),
           stream_state: stream_state(),
           capture: capture(),
           stored_bytes: non_neg_integer(),
           spill: spill()
         }

  @spec collect_output(transport(), collect_state()) :: result()
  defp collect_output(reader, state) do
    remaining = remaining_ms(state)

    if remaining == 0 do
      timeout_result(reader, state)
    else
      {module, _backend_opts} = state.backend

      case module.next(reader, min(remaining, wait_ms(state))) do
        {:data, data, reader} -> handle_port_data(reader, data, state)
        {:exit_status, status, reader} -> handle_port_exit(reader, status, state)
        {:timeout, reader} -> handle_port_wait(reader, state)
        {:error, reason, reader} -> transport_failure(reader, reason, state)
      end
    end
  end

  # Pending output is due one debounce window after the previous flush, not after its own arrival.
  # Waiting a full window from arrival would hold the first chunk for up to two windows.
  @spec wait_ms(collect_state()) :: non_neg_integer()
  defp wait_ms(%{on_output: nil}), do: @debounce_ms

  defp wait_ms(state) do
    if output_state_empty?(state.pending) do
      @debounce_ms
    else
      max(state.last_flush + @debounce_ms - state.clock.(), 0)
    end
  end

  @spec transport_failure(transport(), term(), collect_state()) :: result()
  defp transport_failure(reader, reason, %{capture: nil} = state) do
    close_output(reader, state)
    flush_if_needed(state)
    {:error, reason}
  end

  defp transport_failure(reader, reason, state) do
    close_output(reader, state)
    flush_if_needed(state)

    finish_capture(
      state,
      {:incomplete, :capture_failed},
      "\n[output transport failed: #{inspect(reason)}]"
    )
  end

  @spec close_output(transport(), collect_state()) :: :ok
  defp close_output(handle, %{backend: {module, _backend_opts}}), do: module.stop(handle)

  @spec handle_port_data(transport(), binary(), collect_state()) :: result()
  defp handle_port_data(port, data, state) do
    now = state.clock.()

    if now >= state.deadline do
      timeout_result(port, state)
    else
      if state.on_data, do: state.on_data.(data)
      state = %{state | sink: OutputSink.write(state.sink, data), last_data: now}

      case capture_data(state, data) do
        {:ok, state} ->
          state = retain_pending(data, state)
          continue_after_append(port, state)

        {:error, reason} ->
          close_output(port, state)
          flush_if_needed(state)

          finish_capture(
            state,
            {:incomplete, reason},
            "\n[capture incomplete: #{inspect(reason)}]"
          )
      end
    end
  end

  @spec continue_after_append(transport(), collect_state()) :: result()
  defp continue_after_append(port, state) do
    now = state.clock.()

    if now >= state.deadline do
      timeout_result(port, state)
    else
      maybe_flush_pending_and_continue(port, now, state)
    end
  end

  # The first #{@spill_head_bytes} bytes stream to the store as they arrive; later bytes wait in a rolling tail
  # that `flush_spill/2` appends when the command ends.
  @spec capture_data(collect_state(), binary()) :: {:ok, collect_state()} | {:error, term()}
  defp capture_data(%{capture: nil} = state, _data), do: {:ok, state}

  defp capture_data(state, data) do
    take = min(max(@spill_head_bytes - state.stored_bytes, 0), byte_size(data))
    <<head::binary-size(^take), rest::binary>> = data

    with :ok <- append_capture(state.capture, head) do
      {:ok, %{state | stored_bytes: state.stored_bytes + take, spill: spill(state.spill, rest)}}
    end
  end

  @spec empty_spill() :: spill()
  defp empty_spill, do: RollingTail.new(@spill_tail_bytes)

  @spec spill(spill(), binary()) :: spill()
  defp spill(spill, data), do: RollingTail.push(spill, data)

  # Appends the held tail. When the middle was left out, a marker says how much, and the capture is incomplete.
  @spec flush_spill(collect_state(), :complete | {:incomplete, term()}) ::
          :complete | {:incomplete, term()}
  defp flush_spill(%{spill: %RollingTail{size: 0, dropped: 0}}, status), do: status

  defp flush_spill(%{capture: capture, spill: %RollingTail{dropped: dropped} = spill}, status) do
    marker =
      if dropped > 0,
        do: "\n\n[... #{dropped} bytes of output omitted ...]\n\n",
        else: ""

    bytes = marker <> RollingTail.to_binary(spill)

    case append_capture(capture, bytes) do
      :ok when dropped > 0 and status == :complete -> {:incomplete, :capture_byte_limit}
      :ok -> status
      {:error, reason} -> {:incomplete, reason}
    end
  end

  @spec append_capture({GenServer.server(), Capture.t()}, binary()) :: :ok | {:error, term()}
  defp append_capture({store, capture}, data),
    do: OutputCapture.append_stream(store, capture, data)

  @spec handle_port_exit(transport(), integer(), collect_state()) :: result()
  defp handle_port_exit(port, exit_code, state) do
    if state.clock.() >= state.deadline do
      timeout_result(port, state)
    else
      if state.on_exit_status, do: state.on_exit_status.(exit_code)
      finish_exit(state, exit_code)
    end
  end

  @spec finish_exit(collect_state(), integer()) :: result()
  defp finish_exit(%{capture: nil} = state, exit_code) do
    flush_if_needed(state)
    output = sink_text(state)

    case sandbox_outcome(state, exit_code, output) do
      :backend_failed -> {:error, SandboxDenial.backend_failure_message(output)}
      outcome -> {:ok, exit_text(output, exit_code, outcome)}
    end
  end

  defp finish_exit(state, exit_code) do
    flush_if_needed(state)
    output = sink_text(state)

    case sandbox_outcome(state, exit_code, output) do
      :backend_failed ->
        finish_capture(
          state,
          {:incomplete, :capture_failed},
          "\n[" <> SandboxDenial.backend_failure_message(output) <> "]"
        )

      outcome ->
        finish_capture(state, :complete, exit_status_text(exit_code, outcome))
    end
  end

  @spec sandbox_outcome(collect_state(), integer(), String.t()) ::
          :ordinary | :backend_failed | SandboxDenial.t()
  defp sandbox_outcome(%{sandbox: nil}, _exit_code, _output), do: :ordinary

  defp sandbox_outcome(state, exit_code, output) do
    cond do
      SandboxDenial.backend_failure?(exit_code, output) ->
        :backend_failed

      denial = SandboxDenial.classify(state.sandbox, exit_code, output) ->
        denial

      true ->
        :ordinary
    end
  end

  @spec exit_text(String.t(), integer(), :ordinary | SandboxDenial.t()) :: String.t()
  defp exit_text(output, 0, _outcome), do: output
  defp exit_text(output, exit_code, outcome), do: output <> exit_status_text(exit_code, outcome)

  @spec exit_status_text(integer(), :ordinary | SandboxDenial.t()) :: String.t()
  defp exit_status_text(0, _outcome), do: ""
  defp exit_status_text(exit_code, :ordinary), do: "\n[exit code: #{exit_code}]"

  defp exit_status_text(exit_code, %SandboxDenial{} = denial),
    do: "\n[exit code: #{exit_code}]\n" <> SandboxDenial.notice(denial)

  @spec finish_capture(collect_state(), :complete | {:incomplete, term()}, String.t()) :: result()
  defp finish_capture(%{capture: {store, capture}} = state, status, status_text) do
    if status_text != "" and state.on_output != nil, do: state.on_output.(status_text)
    status = flush_spill(state, status)
    summary = OutputSink.summary(state.sink)

    omitted =
      if OutputSink.truncated?(state.sink),
        do: max(summary.total_bytes - summary.shown_bytes, 1),
        else: 0

    OutputCapture.finish_stream_view(
      store,
      capture,
      OutputSink.view(state.sink),
      omitted,
      status,
      status_text
    )
  end

  @spec sink_text(collect_state()) :: String.t()
  defp sink_text(state), do: state.sink |> OutputSink.view() |> String.trim_trailing()

  @spec handle_port_wait(transport(), collect_state()) :: result()
  defp handle_port_wait(port, state) do
    now = state.clock.()

    if now >= state.deadline do
      timeout_result(port, state)
    else
      {pending, last_flush, last_data, stream_state} =
        maybe_flush_or_indicate(
          state.on_output,
          state.pending,
          state.last_flush,
          state.last_data,
          now,
          state.indicator_ms,
          state.stream_state
        )

      collect_output(port, %{
        state
        | pending: pending,
          last_flush: last_flush,
          last_data: last_data,
          stream_state: stream_state
      })
    end
  end

  @spec timeout_result(transport(), collect_state()) :: result()
  defp timeout_result(port, %{capture: nil} = state) do
    flush_if_needed(state)
    close_output(port, state)
    {:error, {:incomplete, :timeout, sink_text(state)}}
  end

  defp timeout_result(port, state) do
    flush_if_needed(state)
    close_output(port, state)
    finish_capture(state, {:incomplete, :timeout}, "\n[command timed out]")
  end

  @spec flush_if_needed(collect_state()) :: :ok
  defp flush_if_needed(%{on_output: nil}), do: :ok
  defp flush_if_needed(%{pending: pending}) when pending == {[], 0, false}, do: :ok

  defp flush_if_needed(state) do
    _stream_state = flush_pending(state.on_output, state.pending, state.stream_state)
    :ok
  end

  @spec retain_pending(binary(), collect_state()) :: collect_state()
  defp retain_pending(_data, %{on_output: nil} = state), do: state

  defp retain_pending(data, state) do
    %{state | pending: retain_output(state.pending, data, pending_limit(state.stream_state))}
  end

  @spec maybe_flush_pending_and_continue(transport(), integer(), collect_state()) :: result()
  defp maybe_flush_pending_and_continue(port, now, state) do
    if state.on_output != nil and now - state.last_flush >= @debounce_ms do
      stream_state = flush_pending(state.on_output, state.pending, state.stream_state)

      collect_output(port, %{
        state
        | pending: empty_output_state(),
          last_flush: now,
          stream_state: stream_state
      })
    else
      collect_output(port, state)
    end
  end

  @spec maybe_flush_or_indicate(
          (String.t() -> :ok) | nil,
          output_state(),
          integer(),
          integer(),
          integer(),
          pos_integer(),
          stream_state()
        ) :: {output_state(), integer(), integer(), stream_state()}
  defp maybe_flush_or_indicate(
         nil,
         pending,
         last_flush,
         last_data,
         _now,
         _indicator_ms,
         stream_state
       ) do
    {pending, last_flush, last_data, stream_state}
  end

  defp maybe_flush_or_indicate(
         on_output,
         pending,
         last_flush,
         last_data,
         now,
         indicator_ms,
         stream_state
       ) do
    if not output_state_empty?(pending) and now - last_flush >= @debounce_ms do
      stream_state = flush_pending(on_output, pending, stream_state)
      {empty_output_state(), now, last_data, stream_state}
    else
      if output_state_empty?(pending) and now - last_data >= indicator_ms do
        stream_state = emit_stream_chunk(on_output, "[running...]\n", stream_state)
        {empty_output_state(), now, now, stream_state}
      else
        {pending, last_flush, last_data, stream_state}
      end
    end
  end

  @spec flush_pending((String.t() -> :ok), output_state(), stream_state()) :: stream_state()
  defp flush_pending(on_output, pending, stream_state) do
    stream_state = emit_stream_chunk(on_output, output_state_content(pending), stream_state)
    maybe_emit_stream_truncation(on_output, stream_state, elem(pending, 2))
  end

  @spec maybe_emit_stream_truncation((String.t() -> :ok), stream_state(), boolean()) ::
          stream_state()
  defp maybe_emit_stream_truncation(_on_output, stream_state, false), do: stream_state

  defp maybe_emit_stream_truncation(_on_output, {_sent_bytes, true, _tail} = stream_state, true),
    do: stream_state

  defp maybe_emit_stream_truncation(on_output, _stream_state, true) do
    on_output.("\n\n[stream truncated at #{div(@max_output_bytes, 1000)}KB]\n")
    {@max_output_bytes, true, ""}
  end

  @spec emit_stream_chunk((String.t() -> :ok), binary(), stream_state()) :: stream_state()
  defp emit_stream_chunk(_on_output, _batch, {_sent_bytes, true, _tail} = stream_state),
    do: stream_state

  defp emit_stream_chunk(on_output, batch, {sent_bytes, false, tail}) do
    {batch, tail} = split_valid_prefix(tail <> batch)
    remaining = @max_output_bytes - sent_bytes

    if byte_size(batch) <= remaining do
      prefix = batch
      if prefix != "", do: on_output.(prefix)
      {sent_bytes + byte_size(prefix), false, tail}
    else
      chunk = OutputLimit.utf8_prefix(batch, remaining)
      if chunk != "", do: on_output.(chunk)
      on_output.("\n\n[stream truncated at #{div(@max_output_bytes, 1000)}KB]\n")
      {@max_output_bytes, true, ""}
    end
  end

  @spec split_valid_prefix(binary()) :: {String.t(), binary()}
  defp split_valid_prefix(batch) do
    case :unicode.characters_to_binary(batch) do
      text when is_binary(text) -> {text, ""}
      {:incomplete, text, tail} -> {text, tail}
      {:error, _text, _rest} -> {String.replace_invalid(batch), ""}
    end
  end

  @spec empty_output_state() :: output_state()
  defp empty_output_state, do: {[], 0, false}

  @spec output_state_empty?(output_state()) :: boolean()
  defp output_state_empty?({[], 0, false}), do: true
  defp output_state_empty?(_output_state), do: false

  @spec pending_limit(stream_state()) :: non_neg_integer()
  defp pending_limit({sent_bytes, _truncated?, _tail}), do: max(@max_output_bytes - sent_bytes, 0)

  @spec retain_output(output_state(), binary(), non_neg_integer()) :: output_state()
  defp retain_output({_chunks, _retained_bytes, true} = output_state, _data, _max_bytes),
    do: output_state

  defp retain_output({chunks, retained_bytes, false}, data, max_bytes) do
    remaining = max(max_bytes - retained_bytes, 0)

    if byte_size(data) <= remaining do
      {[data | chunks], retained_bytes + byte_size(data), false}
    else
      prefix = data |> binary_part(0, remaining) |> :binary.copy()
      chunks = if prefix == "", do: chunks, else: [prefix | chunks]
      {chunks, max_bytes, true}
    end
  end

  @spec output_state_content(output_state()) :: binary()
  defp output_state_content({chunks, _retained_bytes, _truncated?}) do
    chunks |> Enum.reverse() |> IO.iodata_to_binary()
  end

  # Normalization for usability (no pager, dumb terminal).
  # It is not a confinement mechanism: the sandbox backend is what clears the inherited environment.
  @spec normalized_env() :: [{String.t(), String.t()}]
  defp normalized_env, do: [{"PAGER", "cat"}, {"GIT_PAGER", "cat"}, {"TERM", "dumb"}]

  @spec safe_env_charlist([{String.t(), String.t()}]) :: [{charlist(), charlist()}]
  defp safe_env_charlist(extra_env) do
    Enum.map(extra_env, fn {key, value} ->
      {String.to_charlist(key), String.to_charlist(value)}
    end)
  end
end
