# Runs inside a live editor VM; started by bench/run_buffer_live.exs. Do not run it directly.
#
# A appends, B adds an unfolded middle writer, D uses decoration folds, and E adds one middle eviction to D.
# Bindings: scenario, hz, seconds, mid (for B). The measured viewport stays on the run buffer despite writes elsewhere.
#
# Reported times:
#   pipeline_us              the [:minga, :render, :pipeline] span: the BEAM builds and writes the frame.
#   frame_us                 from pipeline start to frame_applied for the same emitted frame sequence.
#   emit_to_acknowledged_us  from preparation of the bytes to the real frontend acknowledgement, not display pixels.
#   edit_to_acknowledged_us  from a buffer write returning to the acknowledgement of the first frame whose
#                            pipeline started after it. Includes the debounce wait; an upper bound.
alias Minga.Buffer.EditSource
alias Minga.Buffer.Process, as: BP
alias Minga.Core.Decorations

editor = Process.whereis(MingaEditor)

%{workspace: %{buffers: %{active: buffer}, windows: %{active: run_window}}} =
  :sys.get_state(editor)

line_count0 = BP.line_count(buffer)
folded? = scenario in ["D", "E"]
evict_rows = min(10_000, div(line_count0 - 1, 5))

table = :ets.new(:live_bench, [:public, :duplicate_bag])
now = fn -> BenchProbe.now() end
parent = self()

collector =
  spawn(fn ->
    :ok = MingaEditor.Frontend.Manager.subscribe(manager)
    send(parent, :collector_ready)

    loop = fn loop ->
      receive do
        {:minga_input, {:frame_applied, generation, seq}} ->
          at = BenchProbe.now()
          :ets.insert(table, [{:ack, seq, at}, {:ack_generation, generation, seq, at}])
          send(parent, :bench_progress)
          loop.(loop)

        :stop ->
          :ok

        _other ->
          loop.(loop)
      end
    end

    loop.(loop)
  end)

receive do
  :collector_ready -> :ok
after
  1000 -> raise "frontend collector registration timed out"
end

handler = {:live_bench, make_ref()}

:telemetry.attach_many(
  handler,
  [
    [:minga, :render, :pipeline, :start],
    [:minga, :render, :pipeline, :stop],
    [:minga, :render, :pipeline, :exception],
    [:minga, :render, :emit_prepare, :start],
    [:minga, :render, :full_hydration],
    [:minga, :render, :line_fetch],
    [:minga, :render, :work],
    [:minga, :render, :buffer_deltas],
    [:minga, :render, :coalesced]
  ],
  fn event, measurements, metadata, t ->
    at = System.monotonic_time(:microsecond)

    case event do
      [:minga, :render, :pipeline, :start] ->
        :ets.insert(t, {:start, metadata[:frame_seq], at})

      [:minga, :render, :pipeline, :stop] ->
        :ets.insert(
          t,
          {:stop, metadata[:frame_seq], at,
           System.convert_time_unit(measurements.duration, :native, :microsecond)}
        )
        if is_integer(metadata[:frame_seq]), do: send(parent, :bench_progress)

      [:minga, :render, :pipeline, :exception] ->
        error = metadata[:reason]
        target? = match?(%MingaEditor.Renderer.StaleBufferError{buffer: ^buffer}, error)
        :ets.insert(t, {:exception, metadata[:frame_seq], at, target?, %{kind: if(is_exception(error), do: Atom.to_string(error.__struct__), else: "non_exception"), expected_version: if(target?, do: error.expected_version, else: nil), stack: BenchProbe.stack(metadata[:stacktrace] || [])}})
      [:minga, :render, :emit_prepare, :start] ->
        :ets.insert(t, {:emit, metadata[:frame_seq], at, metadata[:byte_count]})
        if metadata[:keyframe?], do: :ets.insert(t, {:keyframe, metadata[:frame_seq], at})

      [:minga, :render, :full_hydration] ->
        :ets.insert(t, {:hydration, metadata[:reason], at})

      [:minga, :render, :coalesced] ->
        :ets.insert(t, {:coalesced, metadata.dropped_seq, metadata.new_seq, at})

      [:minga, :render, :work] ->
        :ets.insert(t, {:work, metadata[:frame_seq], measurements.rows_composed, at})

      [:minga, :render, :buffer_deltas] when metadata.buffer == buffer ->
        :ets.insert(t, {:deltas, measurements.deltas_consumed, metadata.reset_required?, at})
        :ets.insert(t, {:delta_version, metadata.version, measurements.deltas_consumed, at})

      [:minga, :render, :buffer_deltas] ->
        :ok

      [:minga, :render, :line_fetch] when metadata.buffer == buffer ->
        :ets.insert(t, {:fetch, measurements.lines_fetched, at, metadata.full_residence?})

      [:minga, :render, :line_fetch] ->
        :ok
    end
  end,
  table
)

sampler =
  spawn(fn ->
    loop = fn loop ->
      {:message_queue_len, n} = Process.info(editor, :message_queue_len)
      :ets.insert(table, {:queue, n, System.monotonic_time(:microsecond)})
      Process.sleep(10)
      loop.(loop)
    end

    loop.(loop)
  end)

# Preserve the authoritative fixture's unwrapped residence path. Establish and
# acknowledge the source store before applying decorations or splitting.
renderer = :sys.get_state(editor, 5000).render.renderer
fixture_dir = Path.dirname(BP.file_path(buffer))
ctx = %{table: table, editor: editor, renderer: renderer, manager: manager, buffer: buffer, window: run_window, dir: fixture_dir}
initial = BP.text_snapshot(buffer)
initial_lines = String.split(initial.content, "\n", trim: false)
if length(initial_lines) != source_rows + 1, do: raise("initial text snapshot row count mismatch")
if initial.content != File.read!(Path.join(fixture_dir, "initial.txt")), do: raise("initial text snapshot seed mismatch")
send(startup_watchdog, {:stage, :unwrapped_source_residence, %{renderer: renderer}})
unwrapped_marker = now.()
{:ok, false} = BP.set_option(buffer, :wrap, false)
if BP.get_option(buffer, :wrap) != false, do: raise("wrap must be disabled")
MingaEditor.render(editor)
unwrapped_ready = BenchProbe.await_idle(ctx, unwrapped_marker, initial.version, initial.sequence, 8_000)
BenchProbe.diagnostic(Path.join(fixture_dir, "unwrapped-ready.json"), Map.put(unwrapped_ready, :wrap, false))

{mid, evict} =
  if folded? do
    other_rows = line_count0 - 1 - evict_rows
    per_block = div(other_rows, 21)
    remainder = rem(other_rows, 21)

    {blocks, _} =
      Enum.map_reduce(1..22, 0, fn id, start ->
        count =
          case id do
            10 -> evict_rows
            22 -> per_block + remainder
            _other -> per_block
          end

        {{id, start, count}, start + count}
      end)

    {5, growing_at, growing_rows} = Enum.at(blocks, 4)
    {10, evict_at, ^evict_rows} = Enum.at(blocks, 9)

    :ok =
      BP.batch_decorations(buffer, fn decorations ->
        folded =
          Enum.reduce(blocks, decorations, fn
            {id, _start, _count}, decs when id in [5, 22] ->
              decs

            {_id, start, count}, decs ->
              {_id, next} =
                Decorations.add_fold_region(decs, start, start + count - 1,
                  closed: true,
                  group: :benchmark
                )

              next
          end)

        {_id, marked} =
          Decorations.add_virtual_text(folded, {growing_at, 0},
            segments: [{"Dropped output marker", Minga.Core.Face.new()}],
            placement: :above,
            group: :benchmark
          )

        marked
      end)

    bytes =
      buffer
      |> BP.lines(evict_at, evict_rows)
      |> Enum.reduce(0, fn line, sum -> sum + byte_size(line) + 1 end)

    {growing_at + growing_rows - 1, %{row: evict_at, rows: evict_rows, bytes: bytes}}
  else
    {mid, nil}
  end

for {key, seq} <- Enum.with_index(if(folded?, do: ~c"#{mid + 1}G", else: ~c"gg"), 1) do
  send(editor, {:minga_input, {:key_press, key, 0, seq}})
end

command = fn name -> :ok = GenServer.call(editor, {:api_execute_command, name}) end
active = fn -> :sys.get_state(editor).workspace.windows.active end
command.(:split_vertical)
if active.() == run_window, do: command.(:window_right)
if active.() == run_window, do: command.(:window_left)
if active.() == run_window, do: raise("could not hold the run viewport in an unfocused split")
setup_marker = now.()
command.(:new_buffer)
MingaEditor.render(editor)

top = fn ->
  window = :sys.get_state(editor).workspace.windows.map[run_window]
  {:buffer, ^buffer} = window.content
  window.viewport.top
end

period = div(1_000_000, hz)
iterations = hz * seconds
if BP.get_option(buffer, :wrap) != false, do: raise("wrap changed during fixture setup")
send(startup_watchdog, {:stage, :acknowledged_resident_idle, %{renderer: renderer}})
removed = if scenario == "E", do: evict.rows, else: 0
text_for = fn writer, n -> "#{writer} #{n} a\n#{writer} #{n} b\n#{writer} #{n} c\n" end
mid_text = if folded?, do: Enum.map_join(0..(iterations - 1), &text_for.("mid", &1)), else: ""
end_text = Enum.map_join(0..(iterations - 1), &text_for.("end", &1))
source_lines = Enum.drop(initial_lines, -1)
expected =
  if folded? do
    {before_mid, rest} = Enum.split(source_lines, mid)
    {before_eviction, tail} = Enum.split(rest, evict.row - mid)
    [Enum.map(before_mid, &[&1, "\n"]), mid_text, Enum.map(before_eviction, &[&1, "\n"]),
     Enum.map(Enum.drop(tail, removed), &[&1, "\n"]), end_text]
  else
    [initial.content, end_text]
  end
  |> IO.iodata_to_binary()

wait = fn deadline ->
  us = deadline - now.()
  if us > 0, do: Process.sleep(div(us + 999, 1000))
end

write = fn recur, writer, n, position, bytes, text, remaining ->
  version = BP.version(buffer)
  row = position.()
  case BP.replace_byte_range_if_version(buffer, version, {row, 0}, bytes, text, EditSource.unknown()) do
    {:ok, v} ->
      at = now.()
      :ets.insert(table, {:edit, writer, at})
      :ets.insert(table, {:write_version, writer, n, v, at})
    {:error, :stale} when remaining > 0 ->
      :ets.insert(table, {:writer_retry, writer, now.()})
      recur.(recur, writer, n, position, bytes, text, remaining - 1)
    error ->
      raise "writer #{writer} #{n} failed: #{inspect(error)}"
  end
end

# Capture only scalar startup evidence, then mark the measured interval.
File.write!(Path.join(fixture_dir, "expected.txt"), expected)
initial_ready = BenchProbe.await_idle(ctx, setup_marker, initial.version, initial.sequence, 10_000)
viewport_before = top.()
startup_rows = :ets.tab2list(table)
File.write!(Path.join(fixture_dir, "startup-telemetry.term"), :erlang.term_to_binary(startup_rows))
BenchProbe.diagnostic(Path.join(fixture_dir, "startup-ready.json"), Map.merge(initial_ready, %{source_rows: line_count0, source_bytes: byte_size(initial.content), source_version: initial.version, source_seq: initial.sequence, viewport: viewport_before, source_beam: to_string(:code.which(BP)), scheduler_count: :erlang.system_info(:schedulers_online), setup_marker_us: setup_marker, ready_at_us: now.(), startup_hydrations: Enum.count(startup_rows, &match?({:hydration, _, _}, &1)), startup_keyframes: for({:keyframe, seq, _} <- startup_rows, do: seq), startup_exceptions: Enum.count(startup_rows, &match?({:exception, _, _, _, _}, &1)), git_stub_table: :ets.info(Minga.Git.Stub, :size)}))
if Enum.any?(startup_rows, &match?({:exception, _, _, _, _}, &1)), do: raise("render exception during startup")
BenchProbe.stop_startup(startup_watchdog)

# Independent writers and measured progress watchdog. No startup hydration is charged to writers.
started = now.() + 50_000
watchdog = spawn(fn ->
  loop = fn loop, previous_progress, progress_at ->
    receive do
      :stop -> :ok
    after
      25 ->
        events = :ets.tab2list(table)
        at = now.()
        writes_now = for {:write_version, _, _, v, t} <- events, t >= started, do: v
        consumed_now = for {:delta_version, v, n, t} <- events, n > 0 and t >= started, do: v
        ack_now = for {:ack, seq, t} <- events, t >= started, do: seq
        emits_now = for {:emit, seq, t, _} <- events, t >= started, do: seq
        last_write_v = Enum.max(writes_now, fn -> initial.version end)
        last_consumed_v = Enum.max(consumed_now, fn -> initial.version end)
        last_ack = Enum.max(ack_now, fn -> -1 end)
        last_emit = Enum.max(emits_now, fn -> -1 end)
        progress = {length(writes_now), last_consumed_v, last_ack}
        progress_at = if progress != previous_progress, do: at, else: progress_at
        failures = Enum.filter(events, fn
          {:exception, _, t, _, _} -> t >= started
          {:hydration, _, t} -> t >= started
          {:deltas, _, true, t} -> t >= started
          {:fetch, _, t, false} -> t >= started
          {:keyframe, _, t} -> t >= started
          _ -> false
        end)
        expected_writes = iterations * if(folded?, do: 2, else: 1) + if(scenario == "E", do: 1, else: 0)
        # Track acknowledgement and consumption independently of incoming writes.
        last_ack_at = Enum.max(for({:ack, _, t} <- events, t >= started, do: t), fn -> started end)
        last_consume_at = Enum.max(for({:delta_version, _, n, t} <- events, n > 0 and t >= started, do: t), fn -> started end)
        waiting = length(writes_now) < expected_writes or last_write_v > last_consumed_v or last_emit > last_ack
        reason = cond do
          failures != [] -> {:bad_render_path, failures}
          at > started + 500_000 and waiting and at - progress_at > 500_000 -> :no_progress_500ms
          at > started + 500_000 and last_write_v > last_consumed_v and at - last_consume_at > 500_000 -> :no_delta_progress_500ms
          at > started + 500_000 and (last_emit > last_ack or last_write_v > last_consumed_v) and at - last_ack_at > 500_000 -> :no_ack_progress_500ms
          true -> nil
        end
        if reason do
          File.write!(Path.join(fixture_dir, "telemetry.term"), :erlang.term_to_binary(events))
          diagnostics = %{reason: if(is_atom(reason), do: reason, else: :bad_render_path), fault_count: length(failures), offset_us: at - started, writes: length(writes_now), last_write_v: last_write_v, last_consumed_v: last_consumed_v, last_ack: last_ack, last_emit: last_emit, processes: %{editor: BenchProbe.process(editor), renderer: BenchProbe.process(renderer), buffer: BenchProbe.process(buffer)}}
          BenchProbe.diagnostic(Path.join(fixture_dir, "watchdog.json"), diagnostics)
          System.halt(70)
        else
          loop.(loop, progress, progress_at)
        end
    end
  end
  loop.(loop, {0, initial.version, -1}, started)
end)
writers =
  if folded? do
    [spawn_link(fn ->
      for n <- 0..(iterations - 1) do
        wait.(started + n * period)
        write.(write, :mid, n, fn -> mid + n * 3 end, 0, text_for.("mid", n), 10)
        if scenario == "E" and n == div(iterations, 2) do
          write.(write, :evict, n, fn -> evict.row + (n + 1) * 3 end, evict.bytes, "", 10)
        end
      end
      send(parent, {:writer_done, self()})
    end)]
  else
    []
  end
writers = [spawn_link(fn ->
  for n <- 0..(iterations - 1) do
    wait.(started + n * period + div(period, 2))
    write.(write, :end, n, fn -> BP.line_count(buffer) - 1 end, 0, text_for.("end", n), 10)
  end
  send(parent, {:writer_done, self()})
end) | writers]
for pid <- writers do
  receive do
    {:writer_done, ^pid} -> :ok
  after
    (seconds + 2) * 1_000 -> raise "writer did not finish"
  end
end

last_write = now.()
final = BP.text_snapshot(buffer)
# Event-driven drain, requiring the final source version to be acknowledged.
final_ready = BenchProbe.await_idle(ctx, started, final.version, final.sequence, 2000)
final_viewport = top.()
send(watchdog, :stop)
Process.exit(sampler, :kill)
send(collector, :stop)
:telemetry.detach(handler)
rows = :ets.tab2list(table)
File.write!(Path.join(fixture_dir, "final.txt"), final.content)
File.write!(Path.join(fixture_dir, "telemetry.term"), :erlang.term_to_binary(rows))
BenchProbe.diagnostic(Path.join(fixture_dir, "final-ready.json"), Map.merge(final_ready, %{viewport: final_viewport, source_bytes: byte_size(final.content), source_version: final.version, source_seq: final.sequence}))

pct = fn list, p ->
  case Enum.sort(list) do
    [] -> nil
    sorted -> Enum.at(sorted, min(length(sorted) - 1, trunc(p * length(sorted))))
  end
end

stats = fn list ->
  %{
    n: length(list),
    p50: pct.(list, 0.5),
    p95: pct.(list, 0.95),
    max: Enum.max(list, fn -> nil end)
  }
end

stops = for {:stop, seq, at, duration} <- rows, at >= started and is_integer(seq), do: {seq, at, duration}
starts = for {:start, seq, at} <- rows, at >= started and is_integer(seq), into: %{}, do: {seq, at}
acks = for {:ack, seq, at} <- rows, into: %{}, do: {seq, at}
emissions = for {:emit, seq, at, bytes} <- rows, into: %{}, do: {seq, {at, bytes}}
edits = for {:edit, _writer, at} <- rows, do: at

frames =
  for {seq, _stop_at, duration} <- stops,
      {emit_at, bytes} <- [emissions[seq]],
      ack_at = acks[seq],
      is_integer(ack_at),
      started_at = starts[seq],
      is_integer(started_at),
      ack_at >= emit_at do
    %{
      seq: seq,
      start: started_at,
      ack: ack_at,
      pipeline: duration,
      frame: ack_at - started_at,
      emit_to_ack: ack_at - emit_at,
      bytes: bytes
    }
  end
  |> Enum.sort_by(& &1.start)

{during_writes, after_writes} = Enum.split_while(frames, &(&1.start <= last_write))
frames = during_writes ++ Enum.take(after_writes, 1)
fetches = for {:fetch, n, at, resident?} <- rows, at >= started, do: {n, resident?}

# Measure until the next frame acknowledgement, not when a particular edit is drawn.
edit_latency =
  for edit_at <- edits,
      frame = Enum.find(frames, &(&1.start >= edit_at)),
      frame != nil,
      do: frame.ack - edit_at

%{
  scenario: scenario,
  hz: hz,
  seconds: seconds,
  writes: length(edits),
  writers: length(writers),
  writer_counts: Enum.frequencies(for {:edit, writer, _} <- rows, do: writer),
  writer_retries: Enum.count(rows, &match?({:writer_retry, _, _}, &1)),
  writer_versions: for({:write_version, writer, n, v, at} <- rows, do: %{writer: writer, iteration: n, version: v, at_us: at - started}) |> Enum.sort_by(& &1.version),
  consumed_versions: for({:delta_version, v, n, at} <- rows, n > 0 and at >= started, do: %{version: v, count: n, at_us: at - started}) |> Enum.sort_by(& &1.version),
  initial_version: initial.version,
  final_version: final.version,
  initial_change_sequence: initial.sequence,
  final_change_sequence: final.sequence,
  final_byte_count: byte_size(final.content),
  expected_byte_count: byte_size(expected),
  exact_final_bytes: final.content == expected,
  final_sha256: Base.encode16(:crypto.hash(:sha256, final.content), case: :lower),
  acknowledged_buffer_version: final_ready.acknowledged_version,
  acknowledged_frame_seq: final_ready.ack_seq,
  renderer_observed_version: final_ready.observed_version,
  renderer_change_sequence: final_ready.change_sequence,
  renderer_pending_deltas: final_ready.pending_deltas,
  renderer_idle: final_ready.idle,
  initial_resident: initial_ready.resident,
  final_resident: final_ready.resident,
  viewport_before: viewport_before,
  viewport_after: final_viewport,
  coalesced_intents: Enum.count(rows, &match?({:coalesced, _, _, at} when at >= started, &1)),
  all_emitted_frames: map_size(Map.filter(emissions, fn {_seq, {at, _}} -> at >= started end)),
  all_acknowledged_frames: Enum.count(acks, fn {_seq, at} -> at >= started end),
  all_prepared_bytes: Enum.sum(for {:emit, _, at, n} <- rows, at >= started, do: n),
  achieved_ms: div(last_write - started, 1000),
  line_count_before: line_count0,
  line_count_after: BP.line_count(buffer),
  evicted_rows: removed,
  decoration_folds: if(folded?, do: 20, else: 0),
  viewport_held: viewport_before == final_viewport,
  pipeline_frames: length(stops),
  frames_acknowledged: length(frames),
  measured_keyframes: Enum.count(rows, &match?({:keyframe, _, at} when at >= started, &1)),
  startup_ack_sequence: initial_ready.ack_seq,
  startup_ack_generation: initial_ready.generation,
  final_ack_generation: final_ready.generation,
  measurement_started_us: started,
  pipeline_exceptions: Enum.count(rows, &match?({:exception, _, at, _, _} when at >= started, &1)),
  exception_examples: for({:exception, seq, at, target?, detail} <- rows, do: %{seq: seq, offset_ms: div(at - started, 1000), target_buffer: target?, detail: detail}),
  hydration_reasons: Enum.frequencies(for {:hydration, reason, at} <- rows, at >= started, do: reason),
  resets: Enum.count(rows, &match?({:deltas, _, true, at} when at >= started, &1)),
  deltas_consumed: Enum.sum(for {:deltas, count, _, at} <- rows, at >= started, do: count),
  rows_composed_per_ack: stats.(for {:work, seq, count, _} <- rows, Enum.any?(frames, &(&1.seq == seq)), do: count),
  ack_frames: Enum.map(frames, fn frame -> Map.drop(frame, [:start, :ack]) |> Map.put(:start_ms, div(frame.start - started, 1000)) |> Map.put(:ack_ms, div(frame.ack - started, 1000)) end),
  full_hydrations:
    Enum.count(rows, fn row -> match?({:hydration, _, at} when at >= started, row) end),
  pipeline_us: stats.(Enum.map(frames, & &1.pipeline)),
  frame_us: stats.(Enum.map(frames, & &1.frame)),
  emit_to_acknowledged_us: stats.(Enum.map(frames, & &1.emit_to_ack)),
  bytes_per_acknowledged_frame: stats.(Enum.map(frames, & &1.bytes)),
  acknowledged_bytes_per_flush: div(Enum.sum_by(frames, & &1.bytes), length(edits)),
  edit_to_acknowledged_us: stats.(edit_latency),
  edits_matched: length(edit_latency),
  lines_fetched: stats.(Enum.map(fetches, &elem(&1, 0))),
  windowed_fetches: Enum.count(fetches, &match?({_, false}, &1)),
  editor_queue: stats.(for {:queue, n, at} <- rows, at >= started, do: n),
  last_ack_after_last_write_ms:
    frames |> List.last() |> then(&if(&1, do: div(&1.ack - last_write, 1000)))
}
