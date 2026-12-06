defmodule BenchProbe do
  @diagnostic_limit 4096

  def now, do: System.monotonic_time(:microsecond)

  def stack(frames) do
    Enum.take(frames, 4)
    |> Enum.map(fn {mod, fun, arity, loc} ->
      %{module: Atom.to_string(mod), function: Atom.to_string(fun), arity: if(is_list(arity), do: length(arity), else: arity), line: loc[:line]}
    end)
  end

  def process(pid) when is_pid(pid) do
    case Process.info(pid, [:status, :message_queue_len, :current_stacktrace]) do
      nil -> %{status: :gone}
      info -> %{status: info[:status], queue: info[:message_queue_len], stack: stack(info[:current_stacktrace])}
    end
  end
  def process(_), do: %{status: :not_started}

  def diagnostic(path, scalars) do
    data = JSON.encode!(scalars)
    if byte_size(data) > @diagnostic_limit, do: raise("diagnostic exceeded 4096-byte scalar budget")
    File.write!(path, data <> "\n")
  end

  # Independent deadline, including application startup, setup commands, and readiness checks.
  def startup_watchdog(dir, milliseconds) do
    deadline = now() + milliseconds * 1000
    spawn(fn -> startup_loop(dir, deadline, :boot, %{}) end)
  end

  defp startup_loop(dir, deadline, stage, pids) do
    receive do
      {:stage, next, new_pids} -> startup_loop(dir, deadline, next, Map.merge(pids, new_pids))
      {:done, caller} -> send(caller, :startup_watchdog_done)
    after
      max(0, div(deadline - now() + 999, 1000)) ->
        processes = Map.new(pids, fn {name, pid} -> {name, process(pid)} end)
        diagnostic(Path.join(dir, "startup-failure.json"), %{reason: :startup_deadline, stage: stage, processes: processes})
        System.halt(71)
    end
  end

  def stop_startup(watchdog) do
    send(watchdog, {:done, self()})
    receive do
      :startup_watchdog_done -> :ok
    after
      1000 -> raise "startup watchdog did not finish"
    end
  end

  def remaining(deadline), do: max(1, div(deadline - now() + 999, 1000))

  # Never fetch a renderer state while the cheap rendering? API reports occupied credit.
  # The single idle snapshot is projected immediately; no credit/lease/model is returned or serialized.
  def idle_snapshot(renderer, window_id, deadline) do
    if GenServer.call(renderer, :rendering?, remaining(deadline)) do
      nil
    else
      case :sys.get_state(renderer, remaining(deadline)) do
        %{frame_credit: :idle, caches: caches, resident_windows: windows} ->
          case windows[window_id] do
            %{render_cache: cache} = window ->
              %{idle: true, generation: caches.recovery_generation, ack_seq: caches.last_acknowledged_frame_seq, resident: cache.resident, buffer_matches: window.buffer, acknowledged_version: cache.last_buf_version, observed_version: window.last_version, change_sequence: window.change_sequence, pending_deltas: length(cache.pending_edit_deltas), hydration: window.hydration}
            nil -> nil
          end
        _ -> nil
      end
    end
  end

  def await_idle(ctx, since, version, change_sequence, timeout_ms) do
    deadline = now() + timeout_ms * 1000
    await_idle_loop(ctx, since, version, change_sequence, deadline)
  end

  defp await_idle_loop(ctx, since, version, change_sequence, deadline) do
    rows = :ets.tab2list(ctx.table)
    # The manager accepted this real frontend ack, and its sequence has a matching
    # emitted frame and pipeline start after the setup/measurement marker.
    eligible = for {:ack_generation, generation, seq, at} <- rows,
      at >= since,
      Enum.any?(rows, &match?({:start, ^seq, t} when t >= since, &1)),
      Enum.any?(rows, &match?({:emit, ^seq, t, _} when t >= since and t <= at, &1)),
      do: {generation, seq}

    snapshot = if eligible != [] do
      # The manager has broadcast the ack to all subscribers before answering
      # this call. The Editor mailbox barrier then forwards that ack to Renderer.
      true = GenServer.call(ctx.manager, :ready?, remaining(deadline))
      _ = GenServer.call(ctx.editor, :api_mode, remaining(deadline))
      idle_snapshot(ctx.renderer, ctx.window, deadline)
    end

    ready = snapshot != nil and snapshot.resident and snapshot.buffer_matches == ctx.buffer and
      snapshot.acknowledged_version == version and snapshot.observed_version == version and
      snapshot.change_sequence == change_sequence and snapshot.pending_deltas == 0 and
      snapshot.hydration == nil and {snapshot.generation, snapshot.ack_seq} in eligible

    cond do
      ready -> Map.delete(snapshot, :buffer_matches)
      now() >= deadline ->
        diagnostic(Path.join(ctx.dir, "readiness-failure.json"), %{reason: :no_exact_acknowledged_resident_idle, version: version, sequence: change_sequence, eligible_acks: length(eligible), idle_snapshot: if(snapshot, do: Map.delete(snapshot, :buffer_matches), else: nil), editor: process(ctx.editor), renderer: process(ctx.renderer), buffer: process(ctx.buffer)})
        File.write!(Path.join(ctx.dir, "readiness-telemetry.term"), :erlang.term_to_binary(rows))
        raise "exact acknowledged resident idle not reached before deadline"
      true ->
        receive do
          :bench_progress -> await_idle_loop(ctx, since, version, change_sequence, deadline)
        after
          remaining(deadline) -> await_idle_loop(ctx, since, version, change_sequence, deadline)
        end
    end
  end
end
