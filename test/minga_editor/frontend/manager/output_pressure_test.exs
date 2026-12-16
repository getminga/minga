defmodule MingaEditor.Frontend.Manager.OutputPressureTest do
  use ExUnit.Case, async: true

  alias Minga.Protocol.Opcodes
  alias MingaEditor.Frontend.Manager.OutputPressure
  alias MingaEditor.Frontend.Manager.PendingFrame
  alias MingaEditor.Frontend.Protocol

  test "retains one current frame and coalesces one latest replacement" do
    first = frame(10, 9, 1)
    second = frame(11, 10, 1)
    latest = frame(12, 11, 1)

    assert {:attempt, pressure} = OutputPressure.enqueue(OutputPressure.new(), first)
    assert {:coalesced, pressure} = OutputPressure.enqueue(pressure, second)
    assert {:coalesced, pressure} = OutputPressure.enqueue(pressure, latest)

    stats = OutputPressure.stats(pressure)
    assert stats.current_frame_seq == 10
    assert stats.replacement_frame_seq == 12
    assert stats.current_bytes == PendingFrame.byte_size(first)
    assert stats.replacement_bytes == PendingFrame.byte_size(latest)
    assert stats.retained_bytes == stats.current_bytes + stats.replacement_bytes
  end

  test "admission promotes the coalesced replacement and preserves frame ordering metadata" do
    first = frame(10, 9, 1)
    replacement = frame(11, 10, 1)

    {:attempt, pressure} = OutputPressure.enqueue(OutputPressure.new(), first)
    {:coalesced, pressure} = OutputPressure.enqueue(pressure, replacement)
    assert {^first, pressure} = OutputPressure.admitted(pressure)
    assert pressure.current == replacement
    assert PendingFrame.follows?(replacement, first)
    refute PendingFrame.follows?(frame(12, 9, 1), first)
    assert PendingFrame.follows?(frame(12, 0, 2), first)
  end

  test "recovery raises the acknowledgement floor and only exact in-flight frames can acknowledge" do
    failed = frame(11, 10, 3)
    {:attempt, pressure} = OutputPressure.enqueue(OutputPressure.new(), failed)
    pressure = OutputPressure.require_recovery(pressure, failed)

    assert OutputPressure.acknowledge(pressure, 3, 11) == :stale
    assert OutputPressure.acknowledge(pressure, 4, 12) == :stale

    recovery = frame(12, 0, 4)
    {:attempt, pressure} = OutputPressure.enqueue(pressure, recovery)
    assert {^recovery, pressure} = OutputPressure.admitted(pressure)
    assert OutputPressure.acknowledge(pressure, 4, 11) == :stale
    assert {:accepted, pressure} = OutputPressure.acknowledge(pressure, 4, 12)
    assert OutputPressure.acknowledge(pressure, 4, 12) == :stale

    stats = OutputPressure.stats(pressure)
    assert stats.minimum_ack_generation == 4
    assert stats.last_admitted_generation == 4
    assert stats.last_admitted_frame_seq == 12
    assert stats.last_applied_generation == 4
    assert stats.last_applied_frame_seq == 12
    assert stats.in_flight == nil
    assert stats.retained_bytes == 0
  end

  test "exact in_flight rejects earlier sequence after newer write and allows genuine late acknowledgement" do
    first = frame(21, 0, 2)
    {:attempt, pressure} = OutputPressure.enqueue(OutputPressure.new(), first)
    {^first, pressure} = OutputPressure.admitted(pressure)

    second = frame(22, 0, 2)
    {:attempt, pressure} = OutputPressure.enqueue(pressure, second)
    {^second, pressure} = OutputPressure.admitted(pressure)

    assert OutputPressure.acknowledge(pressure, 2, 21) == :stale
    assert {:accepted, pressure} = OutputPressure.acknowledge(pressure, 2, 22)

    late = frame(80, 0, 1)
    {:attempt, pressure} = OutputPressure.enqueue(pressure, late)
    {^late, pressure} = OutputPressure.admitted(pressure)
    assert {{3, 81}, pressure} = OutputPressure.reserve_recovery_context(pressure)
    assert {:accepted, pressure} = OutputPressure.acknowledge(pressure, 1, 80)
    assert pressure.in_flight == nil
    assert pressure.last_applied_generation == 1
    assert pressure.last_applied_frame_seq == 80
  end

  test "rejections, window misses, and manual recovery requests validate exact in-flight origin" do
    keyframe = frame(10, 0, 1)
    {:attempt, pressure} = OutputPressure.enqueue(OutputPressure.new(), keyframe)
    {^keyframe, pressure} = OutputPressure.admitted(pressure)
    {:accepted, pressure} = OutputPressure.acknowledge(pressure, 1, 10)

    # Keyframe in flight (base_frame_seq == 0) never accepts window_ref_miss
    kf_next = frame(11, 0, 1)
    {:attempt, pressure} = OutputPressure.enqueue(pressure, kf_next)
    {^kf_next, pressure} = OutputPressure.admitted(pressure)
    assert OutputPressure.accept_window_ref_miss(pressure, 1, 11, 10) == :stale
    assert :ok = OutputPressure.correlate_recovery_request(pressure, 1, 10)
    assert :stale = OutputPressure.correlate_recovery_request(pressure, 2, 10)
    assert :stale = OutputPressure.correlate_recovery_request(pressure, 1, 9)
    assert OutputPressure.accept_rejection(pressure, 1, 11, 9) == :stale
    assert {:accepted, pressure} = OutputPressure.accept_rejection(pressure, 1, 11, 10)

    # Delta in flight accepts window_ref_miss only with exact nonzero wire base == last_applied
    delta = frame(12, 10, 1)
    {:attempt, pressure} = OutputPressure.enqueue(pressure, delta)
    {^delta, pressure} = OutputPressure.admitted(pressure)
    assert OutputPressure.accept_window_ref_miss(pressure, 1, 12, 9) == :stale
    assert {:accepted, pressure} = OutputPressure.accept_window_ref_miss(pressure, 1, 12, 10)
    assert pressure.in_flight == nil
  end

  test "recovery contexts exceed connection watermarks and revoke retained old frames" do
    admitted = frame(50, 0, 5)
    retained = frame(51, 50, 5)
    replacement = frame(52, 51, 5)

    {:attempt, pressure} = OutputPressure.enqueue(OutputPressure.new(), admitted)
    assert {^admitted, pressure} = OutputPressure.admitted(pressure)
    assert {:accepted, pressure} = OutputPressure.acknowledge(pressure, 5, 50)
    {:attempt, pressure} = OutputPressure.enqueue(pressure, retained)
    {:coalesced, pressure} = OutputPressure.enqueue(pressure, replacement)
    pressure = OutputPressure.retain_control(pressure, 1, <<1>>)

    assert {{6, 51}, pressure} = OutputPressure.reserve_recovery_context(pressure)
    assert pressure.current == nil
    assert pressure.replacement == nil
    assert pressure.controls == %{1 => <<1>>}
    assert pressure.last_admitted_generation == 5
    assert pressure.last_applied_generation == 5
    assert OutputPressure.acknowledge(pressure, 5, 50) == :stale
    assert OutputPressure.obsolete_frame?(pressure, admitted)
    refute OutputPressure.obsolete_frame?(pressure, frame(51, 0, 6))

    assert {{7, 51}, pressure} = OutputPressure.reserve_recovery_context(pressure)
    assert pressure.minimum_ack_generation == 7
  end

  test "a fresh connection reserves generation one and wire sequence one" do
    assert {{1, 1}, pressure} = OutputPressure.reserve_recovery_context(OutputPressure.new())
    assert pressure.minimum_ack_generation == 1
  end

  test "the sequence floor exceeds both admitted and applied output independently" do
    for {admitted, applied} <- [{80, 70}, {70, 80}] do
      pressure = %{
        OutputPressure.new()
        | last_admitted_generation: 5,
          last_admitted_frame_seq: admitted,
          last_applied_generation: 4,
          last_applied_frame_seq: applied
      }

      assert {{6, 81}, _reserved} = OutputPressure.reserve_recovery_context(pressure)
    end
  end

  test "frame admission bounds acknowledgements without future acknowledgements moving diagnostics" do
    first = frame(10, 9, 1)
    {:attempt, pressure} = OutputPressure.enqueue(OutputPressure.new(), first)
    assert {^first, pressure} = OutputPressure.admitted(pressure)
    assert {:accepted, pressure} = OutputPressure.acknowledge(pressure, 1, 10)

    assert OutputPressure.acknowledge(pressure, 1, 11) == :stale
    assert OutputPressure.acknowledge(pressure, 0xFFFFFFFF, 1) == :stale

    stats = OutputPressure.stats(pressure)
    assert stats.last_admitted_generation == 1
    assert stats.last_admitted_frame_seq == 10
    assert stats.last_applied_generation == 1
    assert stats.last_applied_frame_seq == 10
  end

  test "control batches coalesce by opcode" do
    first_font = Protocol.encode_set_font("First", 14, true, :regular)
    latest_font = Protocol.encode_set_font("Latest", 16, true, :regular)
    title = Protocol.encode_set_title("Minga")
    pressure = OutputPressure.new()
    pressure = OutputPressure.retain_control(pressure, Opcodes.set_font(), first_font)
    pressure = OutputPressure.retain_control(pressure, Opcodes.set_font(), latest_font)
    pressure = OutputPressure.retain_control(pressure, Opcodes.set_title(), title)

    stats = OutputPressure.stats(pressure)
    assert stats.control_batches == 2
    assert stats.control_bytes == byte_size(latest_font) + byte_size(title)
  end

  test "the frame budget starts on the first blocked write and retries use the latest token" do
    pending = frame(7, 6, 1)
    {:attempt, pressure} = OutputPressure.enqueue(OutputPressure.new(), pending)
    first_token = make_ref()
    second_token = make_ref()
    pressure = OutputPressure.mark_frame_unwritable(pressure, pending, 100, first_token)
    pressure = OutputPressure.mark_frame_unwritable(pressure, pending, 120, second_token)

    assert OutputPressure.expired_frame(pressure, 149, 50) == nil
    assert OutputPressure.expired_frame(pressure, 150, 50) == pending
    assert OutputPressure.consume_retry(pressure, first_token) == :stale
    assert {:ok, pressure} = OutputPressure.consume_retry(pressure, second_token)
    assert pressure.retry_token == nil
  end

  test "control retries never start or advance a frame unwritable deadline" do
    pending = frame(7, 6, 1)
    control = Protocol.encode_set_title("Minga")
    control_token = make_ref()
    frame_token = make_ref()

    pressure =
      OutputPressure.new()
      |> OutputPressure.retain_control(Opcodes.set_title(), control)
      |> OutputPressure.mark_control_unwritable(control_token)

    assert pressure.frame_unwritable == nil
    {:attempt, pressure} = OutputPressure.enqueue(pressure, pending)
    assert OutputPressure.expired_frame(pressure, 10_000, 50) == nil

    pressure = OutputPressure.control_admitted(pressure, Opcodes.set_title())
    assert pressure.frame_unwritable == nil

    pressure = OutputPressure.mark_frame_unwritable(pressure, pending, 500, frame_token)
    assert OutputPressure.expired_frame(pressure, 549, 50) == nil
    assert OutputPressure.expired_frame(pressure, 550, 50) == pending
  end

  test "revoking frames or reserving recovery clears frame unwritable while preserving controls" do
    first = frame(7, 6, 1)
    replacement = frame(8, 7, 1)
    control = Protocol.encode_set_title("Minga")
    token = make_ref()

    {:attempt, pressure} = OutputPressure.enqueue(OutputPressure.new(), first)
    {:coalesced, pressure} = OutputPressure.enqueue(pressure, replacement)

    pressure =
      pressure
      |> OutputPressure.retain_control(Opcodes.set_title(), control)
      |> OutputPressure.mark_frame_unwritable(first, 100, token)
      |> OutputPressure.revoke_frames()

    assert pressure.current == nil
    assert pressure.replacement == nil
    assert pressure.controls == %{Opcodes.set_title() => control}
    assert pressure.frame_unwritable == nil
    assert pressure.retry_token == token
  end

  test "in_flight timeout tokens and rejected generations track live, unwritten, and acknowledged recovery" do
    first = frame(10, 0, 1)
    recovery = frame(11, 0, 2)
    token = make_ref()
    stale_token = make_ref()

    {:attempt, pressure} = OutputPressure.enqueue(OutputPressure.new(), first)
    {^first, pressure} = OutputPressure.admitted(pressure)

    assert {:accepted, pressure} =
             OutputPressure.accept_rejection(pressure, 1, 10, 0, :retryable_recovery)

    assert pressure.in_flight == nil
    assert pressure.last_rejected_generation == 1

    # Unwritten replacement: correlation works before enqueue and while queued in current without settling credit
    assert OutputPressure.correlate_recovery_request(pressure, 1, 0) == :ok
    assert OutputPressure.correlate_recovery_request(pressure, 1, 1) == :stale
    assert OutputPressure.correlate_recovery_request(pressure, 2, 0) == :stale

    {:attempt, queued} = OutputPressure.enqueue(pressure, recovery)
    assert queued.in_flight == nil
    assert queued.current == recovery
    assert OutputPressure.correlate_recovery_request(queued, 1, 0) == :ok
    assert OutputPressure.correlate_recovery_request(queued, 2, 0) == :stale
    assert OutputPressure.correlate_recovery_request(queued, 1, 1) == :stale

    {^recovery, admitted} = OutputPressure.admitted(queued)
    admitted = OutputPressure.arm_in_flight_timeout(admitted, token)

    assert OutputPressure.correlate_recovery_request(admitted, 1, 0) == :ok
    assert OutputPressure.correlate_recovery_request(admitted, 2, 0) == :ok
    assert OutputPressure.correlate_recovery_request(admitted, 1, 10) == :stale
    assert OutputPressure.consume_in_flight_timeout(admitted, stale_token, 2, 11) == :stale
    assert OutputPressure.consume_in_flight_timeout(admitted, token, 1, 10) == :stale
    assert {:ok, cleared} = OutputPressure.consume_in_flight_timeout(admitted, token, 2, 11)
    assert cleared.in_flight_timeout_token == nil

    assert {:accepted, acked} = OutputPressure.acknowledge(cleared, 2, 11)
    assert acked.last_rejected_generation == 0
    assert OutputPressure.correlate_recovery_request(acked, 1, 11) == :stale
    assert OutputPressure.correlate_recovery_request(acked, 1, 0) == :stale
  end

  test "terminal rejection clears last_rejected_generation so old retry requests stay stale" do
    first = frame(10, 0, 1)
    recovery = frame(11, 0, 2)

    {:attempt, pressure} = OutputPressure.enqueue(OutputPressure.new(), first)
    {^first, pressure} = OutputPressure.admitted(pressure)

    assert {:accepted, terminal} =
             OutputPressure.accept_rejection(pressure, 1, 10, 0, :terminal_frontend_failure)

    assert terminal.in_flight == nil
    assert terminal.last_rejected_generation == 0
    assert OutputPressure.correlate_recovery_request(terminal, 1, 0) == :stale

    {:attempt, retryable} =
      OutputPressure.enqueue(OutputPressure.new(), first)
      |> then(fn {:attempt, p} ->
        {^first, p} = OutputPressure.admitted(p)
        {:accepted, p} = OutputPressure.accept_rejection(p, 1, 10, 0, :retryable_recovery)
        OutputPressure.enqueue(p, recovery)
      end)

    {^recovery, retryable} = OutputPressure.admitted(retryable)

    assert {:accepted, terminal_after_retry} =
             OutputPressure.accept_rejection(retryable, 2, 11, 0, :terminal_frontend_failure)

    assert terminal_after_retry.last_rejected_generation == 0
    assert OutputPressure.correlate_recovery_request(terminal_after_retry, 1, 0) == :stale
    assert OutputPressure.correlate_recovery_request(terminal_after_retry, 2, 0) == :stale
  end

  test "queued controls keep their order and drop the oldest past the limit" do
    opcode = Opcodes.gui_file_location_action()

    pressure =
      Enum.reduce(1..4, OutputPressure.new(), fn seq, pressure ->
        OutputPressure.queue_control(pressure, opcode, seq, <<seq>>, 3)
      end)
      |> OutputPressure.retain_control(Opcodes.set_title(), "title")

    assert Map.keys(pressure.controls) |> Enum.sort() ==
             [Opcodes.set_title(), {opcode, 2}, {opcode, 3}, {opcode, 4}]

    assert {{^opcode, 2}, <<2>>} =
             pressure
             |> OutputPressure.control_admitted(Opcodes.set_title())
             |> OutputPressure.next_control()
  end

  defp frame(frame_seq, base_frame_seq, generation) do
    commands = [
      Protocol.encode_begin_frame(frame_seq, base_frame_seq, generation),
      Protocol.encode_commit_frame(frame_seq)
    ]

    assert {:ok, frame} = PendingFrame.from_commands(commands)
    frame
  end
end
