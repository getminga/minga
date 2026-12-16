defmodule MingaEditor.Renderer.AckHandler do
  @moduledoc "Owns frontend acknowledgement, rejection, and timeout transitions."

  alias MingaEditor.Renderer.{AckLease, Caches, FrameHandler, RecoveryHandler, State}

  @spec handle(State.t(), term()) :: {:noreply, State.t()}
  def handle(
        %State{frame_credit: {:awaiting_ack, %AckLease{} = lease, _successor}} = state,
        {:frame_applied, generation, seq}
      ) do
    if AckLease.matches?(lease, generation, seq) do
      AckLease.cancel_timer(lease)

      caches = Caches.acknowledge_frame(lease.output.caches, seq, generation)
      output = %{lease.output | caches: caches}

      state = State.acknowledge_text_presentations(state, output)
      FrameHandler.send_receipt(state.editor_pid, output, seq, lease.attempt.intent)

      state |> FrameHandler.commit_output(output) |> FrameHandler.advance()
    else
      {:noreply, state}
    end
  end

  def handle(
        %State{frame_credit: {:awaiting_ack, %AckLease{} = lease, _successor}} = state,
        {:frame_rejected, generation, seq, last_applied, :resource_policy, :adapted_retry}
      ) do
    if matching_base?(lease, generation, seq, last_applied) do
      RecoveryHandler.adapted(state, last_applied, :resource_policy)
    else
      {:noreply, state}
    end
  end

  def handle(
        %State{frame_credit: {:awaiting_ack, %AckLease{} = lease, _successor}} = state,
        {:frame_rejected, generation, seq, last_applied, reason, :adapted_retry}
      ) do
    if matching_base?(lease, generation, seq, last_applied) do
      RecoveryHandler.status(
        state,
        {:frame_rejected, generation, seq, last_applied, reason, :adapted_retry}
      )
    else
      {:noreply, state}
    end
  end

  def handle(state, {:frame_rejected, _, _, _, _, _} = status),
    do: RecoveryHandler.status(state, status)

  def handle(
        %State{frame_credit: {:awaiting_ack, %AckLease{} = lease, _successor}} = state,
        {:window_ref_miss, generation, seq, last_applied, window_id}
      ) do
    if matching_ref_miss?(lease, generation, seq, last_applied),
      do: RecoveryHandler.window(state, lease.attempt, last_applied, window_id),
      else: {:noreply, state}
  end

  def handle(state, _status), do: {:noreply, state}

  @doc "Starts the acknowledgement timer once Manager writes a previously retained frame to the Port."
  @spec port_admitted(State.t(), non_neg_integer(), non_neg_integer()) :: {:noreply, State.t()}
  def port_admitted(%State{} = state, generation, seq) do
    {:noreply, State.arm_lease_timer(state, generation, seq)}
  end

  @spec timeout(State.t(), non_neg_integer(), non_neg_integer()) :: {:noreply, State.t()}
  def timeout(
        %State{frame_credit: {:awaiting_ack, %AckLease{} = lease, _successor}} = state,
        generation,
        seq
      ) do
    cond do
      AckLease.matches?(lease, generation, seq) ->
        notify_timeout(state, generation, seq)
        RecoveryHandler.status(state, {:timeout, generation, seq})

      is_nil(lease.timer_ref) ->
        notify_timeout(state, generation, seq)
        {:noreply, state}

      true ->
        {:noreply, state}
    end
  end

  def timeout(state, _generation, _seq), do: {:noreply, state}

  defp notify_timeout(%State{timeout_notifier: notifier}, generation, seq)
       when is_function(notifier, 2) do
    notifier.(generation, seq)
    :ok
  end

  defp notify_timeout(%State{}, _generation, _seq), do: :ok

  defp matching_base?(lease, generation, seq, last_applied) do
    AckLease.matches_base?(
      lease,
      generation,
      seq,
      last_applied,
      lease.output.caches.last_acknowledged_frame_seq
    )
  end

  defp matching_ref_miss?(lease, generation, seq, last_applied) do
    AckLease.matches_ref_miss?(
      lease,
      generation,
      seq,
      last_applied,
      lease.output.caches.last_acknowledged_frame_seq
    )
  end
end
