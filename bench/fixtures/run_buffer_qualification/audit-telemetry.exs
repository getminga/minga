for dir <- System.argv() do
  result = JSON.decode!(File.read!(Path.join(dir, "result.json")))
  startup = JSON.decode!(File.read!(Path.join(dir, "startup-ready.json")))
  final = JSON.decode!(File.read!(Path.join(dir, "final-ready.json")))
  rows = :erlang.binary_to_term(File.read!(Path.join(dir, "telemetry.term")))
  startup_rows = :erlang.binary_to_term(File.read!(Path.join(dir, "startup-telemetry.term")))
  since = result["measurement_started_us"]
  writes = for {:write_version, writer, n, v, at} <- rows, at >= since, do: {v, writer, n, at}
  consumed = for {:delta_version, v, n, at} <- rows, n > 0 and at >= since, do: {v, n, at}
  consumed_versions = Enum.flat_map(Enum.sort(consumed), fn {v,n,_} -> Enum.to_list((v-n+1)..v) end)
  expected_versions = Enum.to_list((result["initial_version"]+1)..result["final_version"])
  actual_versions = Enum.map(Enum.sort(writes), &elem(&1,0))
  emits = for {:emit, seq, at, bytes} <- rows, at >= since, do: {seq, at, bytes}
  acks = for {:ack_generation, generation, seq, at} <- rows, at >= since, do: {generation, seq, at}
  ack_map = Map.new(acks, fn {g, seq, at} -> {seq, {g, at}} end)
  starts = Map.new(for {:start, seq, at} <- rows, is_integer(seq) and at >= since, do: {seq, at})
  stops = Map.new(for {:stop, seq, at, _} <- rows, is_integer(seq) and at >= since, do: {seq, at})
  unmatched = for {seq,emit_at,_} <- emits,
    {generation, ack_at} = Map.get(ack_map, seq, {nil, -1}),
    generation != startup["generation"] or ack_at < emit_at or not is_integer(starts[seq]) or not is_integer(stops[seq]), do: seq
  marker = startup["setup_marker_us"]
  startup_matched = Enum.any?(startup_rows, fn
    {:ack_generation, g, seq, at} -> g == startup["generation"] and seq == startup["ack_seq"] and Enum.any?(startup_rows,&match?({:emit,^seq,t,_} when t >= marker and t <= at,&1))
    _ -> false
  end)
  # No false pass for empty writes or acknowledgements.
  coverage = %{writes: length(writes), emitted_frames: length(emits), acknowledged_frames: length(acks), unacknowledged_or_unmatched: unmatched, ack_without_emit: MapSet.difference(MapSet.new(acks, &elem(&1,1)), MapSet.new(emits, &elem(&1,0))) |> MapSet.to_list(), consumed: length(consumed_versions), exact_consumed_version_coverage: writes != [] and actual_versions == consumed_versions and actual_versions == expected_versions, consumption_batch_sizes: Enum.frequencies_by(consumed,&elem(&1,1)), startup_matched_ack: startup_matched, startup_hydrations: Enum.frequencies(for {:hydration, reason, _} <- startup_rows, do: reason), startup_keyframes: for({:keyframe, seq, _} <- startup_rows, do: seq), final_matched_ack: Enum.any?(acks, fn {g,seq,_} -> g == final["generation"] and seq == final["ack_seq"] end), measured_bytes: Enum.sum_by(emits,&elem(&1,2)), measured_keyframes: Enum.count(rows,&match?({:keyframe,_,t} when t >= since,&1)), measured_faults: Enum.count(rows, fn
    {:exception,_,t,_,_} -> t >= since
    {:hydration,_,t} -> t >= since
    {:deltas,_,true,t} -> t >= since
    {:fetch,_,t,false} -> t >= since
    _ -> false
  end)}
  File.write!(Path.join(dir,"coverage.json"),JSON.encode!(coverage))
end
