defmodule MingaEditor.Renderer.RecoveryDecision do
  @moduledoc "Pure recovery policy. Source tags keep timeout/request recovery distinct from frontend dispositions."

  alias MingaEditor.Renderer.{AckLease, FrameAttempt}

  @type source ::
          {:transaction, non_neg_integer(), non_neg_integer()}
          | {:timeout, non_neg_integer(), non_neg_integer()}
          | {:write_expired, non_neg_integer(), non_neg_integer()}
          | {:adapted_retry, non_neg_integer(), non_neg_integer()}
          | MingaEditor.Frontend.Protocol.input_event()
  @type plan :: %{
          generation: non_neg_integer(),
          force_keyframe?: boolean(),
          invalidate_window: non_neg_integer() | nil,
          seq: non_neg_integer()
        }
  @type result :: {:retry, plan()} | {:terminal, atom()} | :stale

  @doc "Chooses recovery from immutable lease evidence and a state-owned sequence."
  @spec decide(AckLease.t() | nil, source(), non_neg_integer()) :: result()
  def decide(%AckLease{} = lease, {:adapted_retry, generation, seq}, next_seq) do
    if AckLease.matches?(lease, generation, seq) and lease.attempt.variant == :full,
      do: keyframe(lease, next_seq),
      else: :stale
  end

  def decide(
        %AckLease{generation: generation, attempt: %{seq: seq}} = lease,
        {:transaction, generation, seq},
        next_seq
      ),
      do: keyframe(lease, next_seq)

  def decide(%AckLease{} = lease, {:timeout, generation, seq}, next_seq) do
    if AckLease.matches?(lease, generation, seq), do: keyframe(lease, next_seq), else: :stale
  end

  def decide(%AckLease{} = lease, {:write_expired, generation, seq}, next_seq) do
    if AckLease.matches?(lease, generation, seq), do: keyframe(lease, next_seq), else: :stale
  end

  def decide(
        %AckLease{} = lease,
        {:frame_rejected, generation, seq, base, reason, disposition},
        next_seq
      ) do
    if matches?(lease, generation, seq, base) do
      rejection(lease, reason, disposition, next_seq)
    else
      :stale
    end
  end

  def decide(%AckLease{} = lease, {:window_ref_miss, generation, seq, base, window_id}, next_seq) do
    if matches_ref_miss?(lease, generation, seq, base) do
      window(lease, window_id, next_seq)
    else
      :stale
    end
  end

  def decide(_lease, _status, _next_seq), do: :stale

  defp matches?(lease, generation, seq, base),
    do:
      AckLease.matches_base?(
        lease,
        generation,
        seq,
        base,
        lease.output.caches.last_acknowledged_frame_seq
      )

  defp matches_ref_miss?(lease, generation, seq, base),
    do:
      AckLease.matches_ref_miss?(
        lease,
        generation,
        seq,
        base,
        lease.output.caches.last_acknowledged_frame_seq
      )

  defp rejection(lease, reason, :retryable_recovery, next_seq) when reason != :resource_policy,
    do: keyframe(lease, next_seq)

  defp rejection(_lease, reason, _disposition, _next_seq), do: {:terminal, reason}

  defp window(lease, window_id, next_seq) do
    if delta_window_present?(lease, window_id) do
      {:retry,
       %{
         generation: lease.generation,
         force_keyframe?: false,
         invalidate_window: window_id,
         seq: max(next_seq, lease.attempt.seq + 1)
       }}
    else
      keyframe(lease, next_seq)
    end
  end

  defp delta_window_present?(
         %AckLease{
           attempt: %FrameAttempt{intent: intent},
           output: %{caches: %{last_acknowledged_frame_seq: base}}
         },
         window_id
       )
       when is_integer(base) and base > 0 do
    not keyframe_intent?(intent) and Map.has_key?(intent.windows, window_id)
  end

  defp delta_window_present?(_lease, _window_id), do: false

  defp keyframe_intent?(%{frame: %{force_keyframe?: true}}), do: true
  defp keyframe_intent?(_intent), do: false

  defp keyframe(lease, next_seq) do
    {:retry,
     %{
       generation: lease.generation + 1,
       force_keyframe?: true,
       invalidate_window: nil,
       seq: max(next_seq, lease.attempt.seq + 1)
     }}
  end
end
