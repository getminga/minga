defmodule MingaEditor.Renderer.AckLeaseTest do
  use ExUnit.Case, async: true

  alias MingaEditor.Renderer.AckLease
  alias MingaEditor.Renderer.Caches
  alias MingaEditor.RenderPipeline.Input
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.Renderer.FrameAttempt

  test "start stores attempt and output, derives generation, and schedules exact timeout" do
    attempt = FrameAttempt.new(intent(), 42, 100)
    output = input(7)

    lease = AckLease.start(attempt, output, 1)

    assert lease.attempt == attempt
    assert lease.output == output
    assert lease.generation == 7
    assert_receive {:frame_ack_timeout, 7, 42}
  end

  test "matches requires exact positive generation and sequence" do
    lease = AckLease.start(FrameAttempt.new(intent(), 42, 100), input(7), 1_000)
    on_exit(fn -> AckLease.cancel_timer(lease) end)

    assert AckLease.matches?(lease, 7, 42)
    refute AckLease.matches?(lease, 8, 42)
    refute AckLease.matches?(lease, 7, 43)

    zero_lease = AckLease.start(FrameAttempt.new(intent(), 42, 100), input(0), 1_000)
    on_exit(fn -> AckLease.cancel_timer(zero_lease) end)
    refute AckLease.matches?(zero_lease, 0, 42)
  end

  test "matches_base accepts base in [last_acknowledged_seq, seq) for positive generation" do
    lease = AckLease.start(FrameAttempt.new(intent(), 42, 100), input(7), 1_000)
    on_exit(fn -> AckLease.cancel_timer(lease) end)

    assert AckLease.matches_base?(lease, 7, 42, 41, 41)
    assert AckLease.matches_base?(lease, 7, 42, 41, 35)
    assert AckLease.matches_base?(lease, 7, 42, 35, 35)
    refute AckLease.matches_base?(lease, 7, 42, 34, 35)
    refute AckLease.matches_base?(lease, 7, 42, 42, 35)
    refute AckLease.matches_base?(lease, 7, 42, 43, 35)
    refute AckLease.matches_base?(lease, 8, 42, 41, 41)
    refute AckLease.matches_base?(lease, 7, 43, 41, 41)
  end

  test "cancel_timer accepts nil and cancels the armed timeout" do
    lease = AckLease.start(FrameAttempt.new(intent(), 42, 100), input(7), 60_000)
    assert is_integer(Process.read_timer(lease.timer_ref))

    assert AckLease.cancel_timer(nil) == :ok
    assert AckLease.cancel_timer(lease) == :ok
    assert Process.read_timer(lease.timer_ref) == false
    refute_received {:frame_ack_timeout, 7, 42}
  end

  test "start_unadmitted holds nil timer until arm_timer fires on Port admission" do
    lease = AckLease.start_unadmitted(FrameAttempt.new(intent(), 42, 100), input(7))
    assert lease.timer_ref == nil
    refute_received {:frame_ack_timeout, 7, 42}

    armed = AckLease.arm_timer(lease, 1)
    assert is_reference(armed.timer_ref)
    assert_receive {:frame_ack_timeout, 7, 42}
  end

  test "matches_ref_miss requires exact nonzero committed and wire bases" do
    delta = %{input(7) | base_frame_seq: 41}
    lease = AckLease.start_unadmitted(FrameAttempt.new(intent(), 42, 100), delta)

    assert AckLease.matches_ref_miss?(lease, 7, 42, 41, 41)
    refute AckLease.matches_ref_miss?(lease, 7, 42, 40, 41)
    refute AckLease.matches_ref_miss?(lease, 7, 42, 0, 0)
    refute AckLease.matches_ref_miss?(lease, 7, 42, 41, 35)

    keyframe_lease =
      AckLease.start_unadmitted(FrameAttempt.new(intent(), 42, 100), %{
        input(7)
        | base_frame_seq: 0
      })

    refute AckLease.matches_ref_miss?(keyframe_lease, 7, 42, 41, 41)
  end

  defp intent, do: input(1).intent

  defp input(generation) do
    TestHelpers.base_state()
    |> Input.from_editor_state()
    |> Map.put(:caches, %Caches{recovery_generation: generation})
  end
end
