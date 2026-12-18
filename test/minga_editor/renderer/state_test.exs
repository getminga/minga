defmodule MingaEditor.Renderer.StateTest do
  use ExUnit.Case, async: true

  alias Minga.Core.Decorations
  alias Minga.RenderModel.Window.Row
  alias MingaEditor.Mouse.TextEvent
  alias MingaEditor.Mouse.Target.Text, as: TextTarget
  alias MingaEditor.RenderModel.Window.SourceOffsetMap
  alias MingaEditor.RenderModel.Window.VisualRow
  alias MingaEditor.Frontend.ResourcePolicy
  alias MingaEditor.RenderPipeline.Input
  alias MingaEditor.RenderPipeline.Intent
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.Renderer.AckHandler
  alias MingaEditor.Renderer.AckLease
  alias MingaEditor.Renderer.Caches
  alias MingaEditor.Renderer.FrameAttempt
  alias MingaEditor.Renderer.RecoveryHandler
  alias MingaEditor.Renderer.RejectionState
  alias MingaEditor.Renderer.State
  alias MingaEditor.Renderer.TextInteractionIndex.Reader
  alias MingaEditor.Renderer.TextPresentation
  alias MingaEditor.Renderer.TextPresentations

  test "new state starts with idle frame credit" do
    assert State.new([]).frame_credit == :idle
    refute State.rendering?(State.new([]))
  end

  test "scheduled credit consumes only exact render token" do
    state = State.new([])
    attempt = attempt(10)
    token = make_ref()

    scheduled = State.schedule_frame(state, attempt, token)

    assert State.rendering?(scheduled)
    assert scheduled.frame_credit == {:scheduled, token, attempt, 0, nil}
    assert State.consume_render_token(scheduled, make_ref()) == :stale
    assert State.consume_render_token(scheduled, token) == {:ok, scheduled, attempt, 0}
  end

  test "coalescing preserves scheduled work and reports replaced successor" do
    state = State.schedule_frame(State.new([]), attempt(10), make_ref())
    successor_11 = attempt(11)
    successor_12 = attempt(12)

    assert {:coalesced, coalesced, nil} = State.coalesce_frame(state, successor_11)
    assert {:scheduled, _token, %FrameAttempt{seq: 10}, 0, ^successor_11} = coalesced.frame_credit

    assert {:coalesced, latest, ^successor_11} = State.coalesce_frame(coalesced, successor_12)
    assert {:scheduled, _token, %FrameAttempt{seq: 10}, 0, ^successor_12} = latest.frame_credit
  end

  test "awaiting acknowledgement preserves successor" do
    state = State.schedule_frame(State.new([]), attempt(10), make_ref())
    successor = attempt(11)
    {:coalesced, state, nil} = State.coalesce_frame(state, successor)
    lease = AckLease.start(attempt(10), input(), 1_000)

    awaiting = State.await_ack(state, lease)

    assert awaiting.frame_credit == {:awaiting_ack, lease, successor}
    assert State.awaiting_lease(awaiting) == lease
  end

  test "advance credit clears busy phase and returns successor when present" do
    scheduled = State.schedule_frame(State.new([]), attempt(10), make_ref())
    assert State.advance_credit(scheduled) == {:idle, %{scheduled | frame_credit: :idle}}

    successor = attempt(11)
    {:coalesced, awaiting_source, nil} = State.coalesce_frame(scheduled, successor)
    lease = AckLease.start(attempt(10), input(), 1_000)
    awaiting = State.await_ack(awaiting_source, lease)

    assert {:schedule, cleared, ^successor} = State.advance_credit(awaiting)
    assert cleared.frame_credit == :idle
  end

  test "retry replaces only token and increments retry count" do
    new_token = make_ref()
    attempt = attempt(10)

    state =
      State.new([])
      |> State.schedule_frame(attempt, make_ref())
      |> State.retry_scheduled_frame(new_token)

    assert state.frame_credit == {:scheduled, new_token, attempt, 1, nil}
  end

  test "latest successor selects queued work or retains the fallback identity" do
    fallback = attempt(10)
    successor = attempt(11)

    state = State.schedule_frame(State.new([]), fallback, make_ref())
    {:coalesced, state, nil} = State.coalesce_frame(state, successor)

    assert State.latest_successor(state, fallback) == successor

    assert State.latest_successor(State.new([]), fallback) == fallback
  end

  test "fresh recovery context only raises the local floor and does not renumber pending work" do
    pending = attempt(20)

    for {floor, expected_next} <- [{1, 21}, {100, 100}] do
      state =
        State.new(recovery_reserver: fn -> {2, floor} end, next_frame_seq: 21)
        |> State.schedule_frame(pending, make_ref())

      assert {reserved, {2, ^floor}} = State.reserve_recovery_context(state)
      assert reserved.next_frame_seq == expected_next
      assert reserved.frame_credit == state.frame_credit
    end
  end

  test "rejection recovery preserves the visible lease until recovered activation" do
    old = presentation(1, 101, 3, "old")
    registry = TextPresentations.acknowledge(TextPresentations.new(), [old])
    assert {:ok, registry} = TextPresentations.activate(registry, 1, old.presentation_id)

    state =
      %{State.new(recovery_reserver: fn -> {2, 1} end) | text_presentations: registry}

    reader = State.text_interaction_reader(state)
    assert {:noreply, recovered} = RecoveryHandler.transaction(state, attempt(10))

    assert {:ok, %TextTarget{line: 3}} = Reader.resolve(reader, event(old))

    replacement = presentation(1, 102, 4, "recovered")

    admitted =
      TextPresentations.acknowledge(recovered.text_presentations, [replacement])

    recovered = %{recovered | text_presentations: admitted}

    assert {:ok, recovered} =
             State.text_presentation_state(
               recovered,
               1,
               replacement.presentation_id,
               :active
             )

    assert {:ok, %TextTarget{line: 4}} = Reader.resolve(reader, event(replacement))

    reset_in_place = State.reset_after_ready(recovered, 3, :in_place_reset)
    assert State.text_interaction_reader(reset_in_place) == reader
    assert {:ok, %TextTarget{line: 4}} = Reader.resolve(reader, event(replacement))

    reset = State.reset_after_ready(recovered, 3, :new_connection)
    assert State.text_interaction_reader(reset) == reader
    assert {:error, :inactive} = Reader.resolve(reader, event(replacement))
  end

  test "resident input distinguishes out-of-bounds rows from unavailable row data" do
    table = :ets.new(:resident_input, [:set])
    event = event(presentation(1, 101, 3, "text"))
    reader = Reader.new(table)
    root = make_ref()
    active_key = {:active, event.window_id}
    lease_key = {:lease, event.window_id, event.presentation_id}

    :ets.insert(table, {active_key, event.presentation_id + 1})
    assert {:error, :inactive} = Reader.resolve(reader, event)

    :ets.insert(table, {active_key, event.presentation_id})
    assert {:error, :inactive} = Reader.resolve(reader, event)

    :ets.insert(table, {lease_key, {self(), 0, 0, {:resident, root}, nil, 0}})
    assert {:error, :unavailable} = Reader.resolve(reader, %{event | row_index: 1})

    :ets.insert(table, {{:node_header, root}, {1, nil, nil, nil, nil, nil, nil, 0}})
    assert {:error, :row_not_found} = Reader.resolve(reader, %{event | row_index: 1})
  end

  test "AckHandler checks last_applied in [last_acknowledged, seq) against lease base" do
    base_input = %{
      input()
      | caches: %Caches{recovery_generation: 1, last_acknowledged_frame_seq: 18}
    }

    lease = AckLease.start(attempt(20), base_input, 60_000)
    on_exit(fn -> AckLease.cancel_timer(lease) end)

    state = %{
      State.new(recovery_reserver: fn -> {2, 21} end)
      | frame_credit: {:awaiting_ack, lease, nil},
        caches: %Caches{recovery_generation: 1, last_acknowledged_frame_seq: 18}
    }

    # Below lease base (17 < 18) and >= frame_seq (20 >= 20) are stale
    for stale_base <- [17, 20] do
      assert {:noreply, ^state} =
               AckHandler.handle(
                 state,
                 {:frame_rejected, 1, 20, stale_base, :resource_policy, :adapted_retry}
               )

      assert state.frame_credit == {:awaiting_ack, lease, nil}
      assert State.terminal_failure(state) == nil
      refute_received {:do_render, _token}
    end

    # Base 19 is in [18, 20): accepted even though state caches sit at 18
    assert {:noreply, terminal_state} =
             AckHandler.handle(
               state,
               {:frame_rejected, 1, 20, 19, :resource_policy, :adapted_retry}
             )

    assert terminal_state.frame_credit == :idle

    assert %{frame_seq: 20, last_good_frame_seq: 19, reason: :resource_policy} =
             State.terminal_failure(terminal_state)

    refute_received {:do_render, _token}
  end

  test "State blocks chained adaptations, coalesced adaptations, and re-submission of terminal origin intent" do
    base_input = input()
    policy = ResourcePolicy.new(1, 64 * 1_048_576, 0, 0)

    rejected = %{
      base_input.intent
      | frame: %{
          base_input.intent.frame
          | capabilities: %{base_input.intent.frame.capabilities | resource_policy: policy}
        }
    }

    adapted = %{
      rejected
      | frame: %{
          rejected.frame
          | capabilities: %{rejected.frame.capabilities | semantic_ui: true}
        }
    }

    descriptor = %{dimension: :frame_bytes, rejected_value: 1_000, adapted_value: 800}

    full_lease =
      AckLease.start(
        FrameAttempt.new(rejected, 20, 0),
        %{base_input | caches: %Caches{recovery_generation: 1}},
        60_000
      )

    on_exit(fn -> AckLease.cancel_timer(full_lease) end)

    # Cannot record adaptation when a newer successor was coalesced
    coalesced_state = %{
      State.new([])
      | frame_credit: {:awaiting_ack, full_lease, FrameAttempt.new(adapted, 21, 1)}
    }

    assert {:error, ^coalesced_state} =
             State.record_adaptation(coalesced_state, 1, 20, descriptor, adapted)

    # Cannot record adaptation on an already-adapted frame
    adapted_lease =
      AckLease.start(
        FrameAttempt.adapted(adapted, 21, 0, rejected),
        %{base_input | caches: %Caches{recovery_generation: 2}},
        60_000
      )

    on_exit(fn -> AckLease.cancel_timer(adapted_lease) end)
    adapted_state = %{State.new([]) | frame_credit: {:awaiting_ack, adapted_lease, nil}}

    assert {:error, ^adapted_state} =
             State.record_adaptation(adapted_state, 2, 21, descriptor, rejected)

    # Terminal failure on an adapted attempt blocks both the adapted intent and its original full intent,
    # even when force_keyframe? differs between the failed attempt and the resubmitted semantic snapshot
    assert {:idle, failed} = State.terminal_failure(adapted_state, 19, :resource_policy)
    assert {:blocked, ^failed} = State.accept_intent(failed, adapted)
    assert {:blocked, ^failed} = State.accept_intent(failed, rejected)
    assert {:blocked, ^failed} = State.accept_intent(failed, Intent.force_keyframe(adapted))
    assert {:blocked, ^failed} = State.accept_intent(failed, Intent.force_keyframe(rejected))
  end

  test "State.terminal_failure advances a distinct coalesced successor and blocks an unchanged one" do
    base_input = input()
    rejected = base_input.intent

    distinct = %{
      rejected
      | frame: %{
          rejected.frame
          | capabilities: %{rejected.frame.capabilities | semantic_ui: true}
        }
    }

    lease =
      AckLease.start(
        FrameAttempt.new(Intent.force_keyframe(rejected), 20, 0),
        %{base_input | caches: %Caches{recovery_generation: 1}},
        60_000
      )

    on_exit(fn -> AckLease.cancel_timer(lease) end)

    same_successor = FrameAttempt.new(rejected, 21, 1)
    same_state = %{State.new([]) | frame_credit: {:awaiting_ack, lease, same_successor}}
    assert {:idle, blocked_state} = State.terminal_failure(same_state, 19, :resource_policy)
    assert blocked_state.frame_credit == :idle
    assert State.terminal_failure(blocked_state).frame_seq == 20

    newer_successor = FrameAttempt.new(distinct, 22, 2)
    newer_state = %{State.new([]) | frame_credit: {:awaiting_ack, lease, newer_successor}}

    assert {:schedule, scheduled_state, ^newer_successor} =
             State.terminal_failure(newer_state, 19, :resource_policy)

    assert scheduled_state.frame_credit == :idle
    assert State.terminal_failure(scheduled_state).frame_seq == 20
    assert State.terminal_failure(State.clear_rejection(scheduled_state)) == nil
  end

  test "State.schedule_frame and State.reset_frontend clear orphaned adaptation evidence" do
    base_input = input()
    policy = ResourcePolicy.new(1, 64 * 1_048_576, 0, 0)

    rejected = %{
      base_input.intent
      | frame: %{
          base_input.intent.frame
          | capabilities: %{base_input.intent.frame.capabilities | resource_policy: policy}
        }
    }

    adapted = %{
      rejected
      | frame: %{
          rejected.frame
          | capabilities: %{rejected.frame.capabilities | semantic_ui: true}
        }
    }

    descriptor = %{dimension: :frame_bytes, rejected_value: 1_000, adapted_value: 800}

    lease =
      AckLease.start(
        FrameAttempt.new(rejected, 20, 0),
        %{base_input | caches: %Caches{recovery_generation: 1}},
        60_000
      )

    on_exit(fn -> AckLease.cancel_timer(lease) end)

    state = %{State.new([]) | frame_credit: {:awaiting_ack, lease, nil}}
    assert {:ok, with_adaptation} = State.record_adaptation(state, 1, 20, descriptor, adapted)
    assert with_adaptation.rejection_state.adaptation != nil

    reset_state = State.reset_frontend(with_adaptation, 2)
    assert reset_state.rejection_state.adaptation == nil

    scheduled_state =
      State.schedule_frame(with_adaptation, FrameAttempt.new(rejected, 21, 1), make_ref())

    assert scheduled_state.rejection_state.adaptation == nil
  end

  test "receipt-only submissions preserve recorded adaptation and adapted variant while distinct work supersedes them" do
    base_input = input()
    policy = ResourcePolicy.new(1, 64 * 1_048_576, 0, 0)

    rejected = %{
      base_input.intent
      | revision: 1,
        frame: %{
          base_input.intent.frame
          | capabilities: %{base_input.intent.frame.capabilities | resource_policy: policy}
        }
    }

    adapted = %{
      rejected
      | frame: %{
          rejected.frame
          | capabilities: %{rejected.frame.capabilities | semantic_ui: true}
        }
    }

    distinct = %{
      rejected
      | revision: 5,
        frame: %{
          rejected.frame
          | line_spacing: rejected.frame.line_spacing + 0.5
        }
    }

    descriptor = %{dimension: :frame_bytes, rejected_value: 1_000, adapted_value: 800}

    lease =
      AckLease.start(
        FrameAttempt.new(rejected, 20, 0),
        %{base_input | caches: %Caches{recovery_generation: 1}},
        60_000
      )

    on_exit(fn -> AckLease.cancel_timer(lease) end)

    state = %{State.new([]) | frame_credit: {:awaiting_ack, lease, nil}}
    assert {:ok, with_adaptation} = State.record_adaptation(state, 1, 20, descriptor, adapted)

    receipt_only = %{
      Intent.with_revision(rejected, 2)
      | frame: %{rejected.frame | last_input_seq: 77}
    }

    assert {:accepted, preserved} = State.accept_intent(with_adaptation, receipt_only)
    assert preserved.rejection_state.adaptation != nil

    assert {:coalesced, coalesced, nil} =
             State.coalesce_frame(preserved, FrameAttempt.new(receipt_only, 21, 1))

    assert {:awaiting_ack, %AckLease{} = refreshed_lease, nil} = coalesced.frame_credit
    assert refreshed_lease.attempt.seq == 20
    assert refreshed_lease.attempt.variant == :full
    assert refreshed_lease.attempt.intent.revision == 2
    assert refreshed_lease.attempt.intent.frame.last_input_seq == 77

    assert {:ok, _consumed_state, consumed_adapted} =
             State.consume_adaptation(coalesced, refreshed_lease)

    assert consumed_adapted.revision == 2
    assert consumed_adapted.frame.last_input_seq == 77
    assert consumed_adapted.frame.capabilities.semantic_ui == true

    # A materially matching queued successor is also folded on record_adaptation and consume_adaptation
    coalesced_before_adapt = %{
      state
      | frame_credit: {:awaiting_ack, lease, FrameAttempt.new(receipt_only, 21, 1)}
    }

    assert {:ok, adapted_with_folded_successor} =
             State.record_adaptation(coalesced_before_adapt, 1, 20, descriptor, adapted)

    assert {:awaiting_ack, %AckLease{} = folded_lease, nil} =
             adapted_with_folded_successor.frame_credit

    assert folded_lease.attempt.intent.revision == 2
    assert folded_lease.attempt.intent.frame.last_input_seq == 77
    assert adapted_with_folded_successor.rejection_state.adaptation.intent.revision == 2

    assert adapted_with_folded_successor.rejection_state.adaptation.intent.frame.last_input_seq ==
             77

    echo_after_adapt = %{
      Intent.with_revision(rejected, 4)
      | frame: %{rejected.frame | last_input_seq: 88}
    }

    pending_before_consume = %{
      adapted_with_folded_successor
      | frame_credit: {:awaiting_ack, folded_lease, FrameAttempt.new(echo_after_adapt, 22, 2)}
    }

    assert {:ok, consumed_with_folded, folded_adapted} =
             State.consume_adaptation(pending_before_consume, folded_lease)

    assert {:awaiting_ack, %AckLease{}, nil} = consumed_with_folded.frame_credit
    assert folded_adapted.revision == 4
    assert folded_adapted.frame.last_input_seq == 88

    # Distinct queued successor is still rejected by record_adaptation and consume_adaptation
    distinct_queued = %{
      state
      | frame_credit: {:awaiting_ack, lease, FrameAttempt.new(distinct, 22, 2)}
    }

    assert {:error, ^distinct_queued} =
             State.record_adaptation(distinct_queued, 1, 20, descriptor, adapted)

    # A scheduled :adapted attempt also stays :adapted without queueing a :full successor on receipt-only updates
    adapted_attempt = FrameAttempt.adapted(adapted, 22, 2, rejected)
    scheduled_adapted = State.schedule_frame(State.new([]), adapted_attempt, make_ref())

    echo_scheduled = %{
      Intent.with_revision(rejected, 3)
      | frame: %{rejected.frame | last_input_seq: 99}
    }

    assert {:accepted, accepted_adapted} =
             State.accept_intent(scheduled_adapted, echo_scheduled)

    assert {:coalesced, kept_adapted, nil} =
             State.coalesce_frame(
               accepted_adapted,
               FrameAttempt.new(echo_scheduled, 23, 3)
             )

    assert {:scheduled, _token, %FrameAttempt{seq: 22, variant: :adapted} = refreshed_attempt, 0,
            nil} = kept_adapted.frame_credit

    assert refreshed_attempt.intent.revision == 3
    assert refreshed_attempt.intent.frame.last_input_seq == 99
    assert refreshed_attempt.origin_intent.revision == 3
    assert refreshed_attempt.origin_intent.frame.last_input_seq == 99

    # Materially distinct work clears adaptation and queues the new successor
    assert {:accepted, cleared} = State.accept_intent(with_adaptation, distinct)
    assert cleared.rejection_state.adaptation == nil

    assert {:coalesced, superseded, nil} =
             State.coalesce_frame(cleared, FrameAttempt.new(distinct, 24, 4))

    assert {:awaiting_ack, ^lease, %FrameAttempt{seq: 24, intent: ^distinct}} =
             superseded.frame_credit
  end

  test "State.resolve_reset_attempt preserves unchanged adapted retries across reset fence and resets distinct intents" do
    base_input = input()
    policy = ResourcePolicy.new(1, 64 * 1_048_576, 0, 0)

    rejected = %{
      base_input.intent
      | revision: 1,
        frame: %{
          base_input.intent.frame
          | last_input_seq: 10,
            capabilities: %{base_input.intent.frame.capabilities | resource_policy: policy}
        }
    }

    adapted = %{
      rejected
      | frame: %{
          rejected.frame
          | capabilities: %{rejected.frame.capabilities | semantic_ui: true}
        }
    }

    distinct = %{
      rejected
      | revision: 5,
        frame: %{rejected.frame | line_spacing: rejected.frame.line_spacing + 0.5}
    }

    echo_update = %{
      Intent.with_revision(rejected, 4)
      | frame: %{rejected.frame | last_input_seq: 42}
    }

    adapted_attempt = FrameAttempt.adapted(adapted, 25, 0, rejected)

    lease =
      AckLease.start(
        adapted_attempt,
        %{base_input | caches: %Caches{recovery_generation: 2}},
        60_000
      )

    on_exit(fn -> AckLease.cancel_timer(lease) end)
    awaiting_adapted = %{State.new([]) | frame_credit: {:awaiting_ack, lease, nil}}

    assert %FrameAttempt{
             variant: :adapted,
             seq: 30,
             intent: resolved_intent,
             origin_intent: resolved_origin
           } = State.resolve_reset_attempt(awaiting_adapted, echo_update, 30, 100)

    assert resolved_intent.frame.force_keyframe? == true
    assert resolved_intent.frame.capabilities.semantic_ui == true
    assert resolved_intent.revision == 4
    assert resolved_intent.frame.last_input_seq == 42
    assert resolved_origin.revision == 4
    assert resolved_origin.frame.last_input_seq == 42

    assert %FrameAttempt{variant: :full, seq: 31, intent: reset_full} =
             State.resolve_reset_attempt(awaiting_adapted, distinct, 31, 101)

    assert reset_full.frame.force_keyframe? == true
    assert reset_full.frame.capabilities.semantic_ui == false

    # Recorded adaptation on a :full attempt also survives a reset fence for matching work
    full_lease =
      AckLease.start(
        FrameAttempt.new(rejected, 20, 0),
        %{base_input | caches: %Caches{recovery_generation: 1}},
        60_000
      )

    on_exit(fn -> AckLease.cancel_timer(full_lease) end)

    {:ok, recorded_state} =
      State.record_adaptation(
        %{State.new([]) | frame_credit: {:awaiting_ack, full_lease, nil}},
        1,
        20,
        %{dimension: :frame_bytes, rejected_value: 1_000, adapted_value: 800},
        adapted
      )

    assert %FrameAttempt{variant: :adapted, intent: fence_adapted, origin_intent: fence_origin} =
             State.resolve_reset_attempt(recorded_state, echo_update, 32, 102)

    assert fence_adapted.revision == 4
    assert fence_adapted.frame.last_input_seq == 42
    assert fence_adapted.frame.capabilities.semantic_ui == true
    assert fence_origin.frame.last_input_seq == 42
  end

  test "State.record_adaptation rejects no-op and non-positive descriptors" do
    base_input = input()
    policy = ResourcePolicy.new(1, 64 * 1_048_576, 0, 0)

    rejected = %{
      base_input.intent
      | frame: %{
          base_input.intent.frame
          | capabilities: %{base_input.intent.frame.capabilities | resource_policy: policy}
        }
    }

    adapted = %{
      rejected
      | frame: %{
          rejected.frame
          | capabilities: %{rejected.frame.capabilities | semantic_ui: true}
        }
    }

    lease =
      AckLease.start(
        FrameAttempt.new(rejected, 20, 0),
        %{base_input | caches: %Caches{recovery_generation: 1}},
        60_000
      )

    on_exit(fn -> AckLease.cancel_timer(lease) end)

    state = %{State.new([]) | frame_credit: {:awaiting_ack, lease, nil}}

    for invalid <- [
          %{dimension: :frame_bytes, rejected_value: 1_000, adapted_value: 1_000},
          %{dimension: :frame_bytes, rejected_value: 0, adapted_value: 800},
          %{dimension: :frame_bytes, rejected_value: 1_000, adapted_value: 0},
          %{dimension: :frame_bytes, rejected_value: -1, adapted_value: 800}
        ] do
      assert {:error, returned} = State.record_adaptation(state, 1, 20, invalid, adapted)
      assert returned == state
      assert returned.rejection_state.adaptation == nil
    end

    assert {:ok, updated} =
             State.record_adaptation(
               state,
               1,
               20,
               %{dimension: :frame_bytes, rejected_value: 1_000, adapted_value: 800},
               adapted
             )

    assert updated.rejection_state.adaptation.adapted_value == 800
  end

  test "RejectionState.adapt raises FunctionClauseError on no-op descriptor" do
    assert_raise FunctionClauseError, fn ->
      RejectionState.adapt(
        RejectionState.new(),
        1,
        20,
        %{dimension: :frame_bytes, rejected_value: 1_000, adapted_value: 1_000},
        intent()
      )
    end
  end

  defp presentation(window_id, row_id, line, text) do
    row = %Row{
      row_id: row_id,
      row_type: :normal,
      buf_line: line,
      text: text,
      spans: [],
      content_hash: Row.compute_hash(text, [])
    }

    visual =
      VisualRow.new(
        row,
        SourceOffsetMap.new(text, text, Decorations.new(), line),
        0,
        byte_size(text),
        0
      )

    TextPresentation.new(
      window_id,
      self(),
      7,
      {:identity, row_id},
      {:windowed, {visual}},
      System.unique_integer([:positive, :monotonic])
    )
  end

  defp event(presentation) do
    {%VisualRow{row: row}} = elem(presentation.rows, 1)

    TextEvent.new(%{
      window_id: presentation.window_id,
      presentation_id: presentation.presentation_id,
      row_index: 0,
      row_id: row.row_id,
      utf16_offset: 1,
      button: :left,
      mods: 0,
      event_type: :press,
      click_count: 1,
      scroll_x: 0,
      scroll_y: 0
    })
  end

  defp attempt(seq), do: FrameAttempt.new(intent(), seq, 0)
  defp intent, do: input().intent

  defp input do
    TestHelpers.base_state()
    |> Input.from_editor_state()
  end
end
