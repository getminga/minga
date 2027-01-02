defmodule MingaEditor.Frontend.Manager.OutputHandler do
  @moduledoc "Owns non-suspending Port admission, bounded frame retention, and recovery correlation."

  alias Minga.Protocol.Opcodes
  alias Minga.Telemetry
  alias MingaEditor.Frontend.FrameTransaction
  alias MingaEditor.Frontend.Manager
  alias MingaEditor.Frontend.Manager.OutputPressure
  alias MingaEditor.Frontend.Manager.PendingFrame
  alias MingaEditor.Frontend.Manager.State
  alias MingaEditor.Frontend.Protocol

  @clipboard_write Opcodes.clipboard_write()
  @file_location_action Opcodes.gui_file_location_action()
  @drop_result Opcodes.gui_drop_result()
  @asset_release Opcodes.asset_release()
  @presentation_operation Opcodes.presentation_operation()

  # File location actions, drop results, and asset releases queue in order instead of replacing
  # each other under backpressure. The bounds keep a long stall from growing without limit.
  @queued_file_location_actions 16
  @queued_drop_results 16
  @queued_asset_releases 64

  @typedoc "Output admission and the resulting Manager state."
  @type output_result :: {Manager.frame_admission(), State.t()}

  @doc """
  Attempts one command batch without suspending the Port owner.

  A frame batch sent while the frontend cannot receive it, before its `ready` handshake or after the transport disconnected, returns `{:refused, :not_ready}`: it is discarded, never retained, and will never be acknowledged. `:unwritable` is reserved for output the transport could not take now, which is retained or coalesced under output pressure, and for non-frame commands without a port.
  """
  @spec admit_commands(
          State.t(),
          [binary()],
          MingaEditor.Extension.PanelOffers.frame_binding(),
          MingaEditor.Input.SnapshotDrawer.KeyBinding.frame_binding()
        ) :: output_result()
  def admit_commands(state, commands, panel_binding \\ nil, drawer_binding \\ :unchanged)

  def admit_commands(%{port: nil} = state, commands, _panel_binding, _drawer_binding) do
    case PendingFrame.from_commands(commands) do
      {:ok, _frame} -> {{:refused, :not_ready}, state}
      {:error, _reason} -> {:unwritable, state}
    end
  end

  def admit_commands(state, commands, panel_binding, drawer_binding) do
    log_frame_transaction_violation(commands)

    case PendingFrame.from_commands(commands, panel_binding, drawer_binding, state.editor_epoch) do
      {:ok, _frame} when not state.ready -> {{:refused, :not_ready}, state}
      {:ok, frame} -> admit_frame(state, frame)
      {:error, _reason} -> admit_control(state, commands)
    end
  end

  @doc "Attempts one lifecycle command without adding it to retained output."
  @spec admit_lifecycle_command(State.t(), binary()) :: {Manager.lifecycle_admission(), State.t()}
  def admit_lifecycle_command(%{port: nil} = state, _command), do: {:disconnected, state}

  def admit_lifecycle_command(state, command) when is_binary(command) do
    if output_pending?(state.output_pressure) do
      {:unwritable, state}
    else
      {write_batch(state, command), state}
    end
  end

  @doc """
  Attempts one final command ahead of retained output.

  The stopping owner abandons retained frames, so the command does not wait
  behind them. Admission stays non-suspending.
  """
  @spec admit_final_command(State.t(), binary()) :: Manager.admission()
  def admit_final_command(%{port: nil}, _command), do: :unwritable
  def admit_final_command(state, command) when is_binary(command), do: write_batch(state, command)

  @doc "Retries retained output for the matching timer token."
  @spec retry(State.t(), reference()) :: State.t()
  def retry(state, token) do
    case OutputPressure.consume_retry(state.output_pressure, token) do
      {:ok, output_pressure} ->
        drain_output(%{state | output_pressure: output_pressure})

      :stale ->
        state
    end
  end

  @doc "Drains any retained controls or queued frames when the Port or credit opens."
  @spec drain(State.t()) :: State.t()
  def drain(state), do: drain_output(state)

  @doc "Broadcasts a correlated acknowledgement or rejects it as stale."
  @spec frame_applied(
          State.t(),
          Protocol.input_event(),
          non_neg_integer(),
          non_neg_integer()
        ) :: State.t()
  def frame_applied(state, event, generation, frame_seq) do
    previous = state.output_pressure

    case OutputPressure.acknowledge(previous, generation, frame_seq) do
      {:accepted, output_pressure} ->
        if output_pressure.displayed_panel_version != previous.displayed_panel_version do
          broadcast(
            state.subscribers,
            {:extension_panel_frame_applied, previous.in_flight.panel_binding}
          )
        end

        broadcast(state.subscribers, {:minga_input, event})

        state
        |> promote_drawer_input(previous.in_flight)
        |> clear_in_flight_timer()
        |> apply_valid_status(output_pressure)
        |> drain_output()

      :stale ->
        Minga.Log.debug(
          :port,
          "Ignored stale frontend acknowledgement generation #{generation} frame #{frame_seq}"
        )

        state
    end
  end

  @doc "Observes the written frame on a surviving Port without settling render credit."
  @spec observe_probe_drawer_ack(State.t(), non_neg_integer(), non_neg_integer()) :: State.t()
  def observe_probe_drawer_ack(
        %State{
          pending_probe: :sent,
          ready_origin: :in_place_reset,
          output_pressure: %{
            in_flight: %{generation: generation, frame_seq: frame_seq} = frame,
            last_applied_generation: last_generation,
            last_applied_frame_seq: last_seq
          }
        } = state,
        generation,
        frame_seq
      )
      when generation >= last_generation and frame_seq > last_seq,
      do: promote_drawer_input(state, frame)

  def observe_probe_drawer_ack(state, _generation, _frame_seq), do: state

  @spec promote_drawer_input(State.t(), OutputPressure.in_flight()) :: State.t()
  defp promote_drawer_input(%State{input_drawer: :legacy} = state, _frame), do: state

  defp promote_drawer_input(%State{input_frame: {generation, seq}} = state, %{
         generation: generation,
         frame_seq: seq
       }),
       do: state

  defp promote_drawer_input(%State{input_drawer: :unknown} = state, %{base_frame_seq: base})
       when base != 0,
       do: state

  defp promote_drawer_input(state, %{drawer_binding: :unchanged}), do: state

  defp promote_drawer_input(
         %State{subscribers: subscribers, editor_epoch: epoch} = state,
         %{editor_epoch: frame_epoch} = frame
       )
       when subscribers == [] or frame_epoch != epoch do
    %{
      state
      | input_drawer: :unknown,
        input_frame: {frame.generation, frame.frame_seq},
        input_drawer_epoch: nil
    }
  end

  defp promote_drawer_input(state, frame) do
    %{
      state
      | input_drawer: frame.drawer_binding,
        input_frame: {frame.generation, frame.frame_seq},
        input_drawer_epoch: frame.editor_epoch
    }
  end

  @doc "Broadcasts a correlated frame rejection or rejects it as stale."
  @spec frame_rejected(
          State.t(),
          Protocol.input_event(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          OutputPressure.rejection_disposition()
        ) :: State.t()
  def frame_rejected(
        state,
        event,
        generation,
        frame_seq,
        last_applied_frame_seq,
        disposition \\ :retryable_recovery
      ) do
    case OutputPressure.accept_rejection(
           state.output_pressure,
           generation,
           frame_seq,
           last_applied_frame_seq,
           disposition
         ) do
      {:accepted, output_pressure} ->
        broadcast(state.subscribers, {:minga_input, event})

        state
        |> clear_in_flight_timer()
        |> apply_valid_status(output_pressure)
        |> drain_output()

      :stale ->
        Minga.Log.debug(
          :port,
          "Ignored stale frontend rejection generation #{generation} frame #{frame_seq} base #{last_applied_frame_seq}"
        )

        state
    end
  end

  @doc "Broadcasts a correlated window reference miss or rejects it as stale."
  @spec window_ref_miss(
          State.t(),
          Protocol.input_event(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) :: State.t()
  def window_ref_miss(state, event, generation, frame_seq, last_applied_frame_seq) do
    case OutputPressure.accept_window_ref_miss(
           state.output_pressure,
           generation,
           frame_seq,
           last_applied_frame_seq
         ) do
      {:accepted, output_pressure} ->
        broadcast(state.subscribers, {:minga_input, event})

        state
        |> clear_in_flight_timer()
        |> apply_valid_status(output_pressure)
        |> drain_output()

      :stale ->
        Minga.Log.debug(
          :port,
          "Ignored stale window reference miss generation #{generation} frame #{frame_seq} base #{last_applied_frame_seq}"
        )

        state
    end
  end

  @doc "Broadcasts a manual request_keyframe only when correlated with the live in-flight generation and observed base."
  @spec request_keyframe(
          State.t(),
          Protocol.input_event(),
          non_neg_integer(),
          non_neg_integer()
        ) :: State.t()
  def request_keyframe(state, event, failed_generation, last_applied_frame_seq) do
    case OutputPressure.correlate_recovery_request(
           state.output_pressure,
           failed_generation,
           last_applied_frame_seq
         ) do
      :ok ->
        broadcast(state.subscribers, {:minga_input, event})
        state

      :stale ->
        Minga.Log.debug(
          :port,
          "Ignored stale manual request_keyframe generation #{failed_generation} base #{last_applied_frame_seq}"
        )

        state
    end
  end

  @doc "Fences an expired Port-admitted frame with an ordered probe instead of overwriting live flight."
  @spec report_frame_timeout(State.t(), non_neg_integer(), non_neg_integer()) :: State.t()
  def report_frame_timeout(
        %State{ready: true, pending_probe: :none} = state,
        generation,
        frame_seq
      ) do
    if OutputPressure.in_flight?(state.output_pressure, generation, frame_seq) do
      due_state = %{state | pending_probe: :due}

      if is_nil(due_state.output_pressure.current) do
        # A result already in the mailbox can still settle this frame before the probe is written.
        send(self(), {:write_due_reset_probe, state.conn_epoch, generation, frame_seq})
        due_state
      else
        issue_reset_probe(due_state)
      end
    else
      state
    end
  end

  def report_frame_timeout(state, _generation, _frame_seq), do: state

  @doc "Writes a due probe even when no subsequent frame reaches Manager."
  @spec write_due_reset_probe(State.t(), non_neg_integer(), non_neg_integer(), non_neg_integer()) ::
          State.t()
  def write_due_reset_probe(
        %State{ready: true, pending_probe: :due, conn_epoch: epoch} = state,
        epoch,
        generation,
        frame_seq
      ) do
    if OutputPressure.in_flight?(state.output_pressure, generation, frame_seq),
      do: issue_reset_probe(state),
      else: state
  end

  def write_due_reset_probe(state, _epoch, _generation, _frame_seq), do: state

  @doc "Handles Manager's own written-frame acknowledgement deadline."
  @spec in_flight_timeout(State.t(), reference(), non_neg_integer(), non_neg_integer()) ::
          State.t()
  def in_flight_timeout(state, token, generation, frame_seq) do
    case OutputPressure.consume_in_flight_timeout(
           state.output_pressure,
           token,
           generation,
           frame_seq
         ) do
      {:ok, output_pressure} ->
        state = %{state | in_flight_timer_ref: nil, output_pressure: output_pressure}
        report_frame_timeout(state, generation, frame_seq)

      :stale ->
        state
    end
  end

  @doc "Cancels any active Manager-owned in-flight frame timer."
  @spec clear_in_flight_timer(State.t()) :: State.t()
  def clear_in_flight_timer(%State{in_flight_timer_ref: nil} = state), do: state

  def clear_in_flight_timer(%State{in_flight_timer_ref: ref} = state) when is_reference(ref) do
    Process.cancel_timer(ref)
    %{state | in_flight_timer_ref: nil}
  end

  @doc "Clears retained output when the frontend transport disconnects."
  @spec disconnect(State.t()) :: State.t()
  def disconnect(state) do
    state =
      state
      |> clear_in_flight_timer()
      |> MingaEditor.Frontend.Manager.AgentNotifications.disconnect()

    %{
      state
      | port: nil,
        ready: false,
        ready_origin: :new_connection,
        pending_probe: :none,
        pending_probe_epoch: nil,
        output_pressure: OutputPressure.new(),
        input_drawer: :legacy,
        input_frame: nil,
        input_drawer_epoch: nil,
        editor_epoch: state.editor_epoch + 1,
        pending_inputs: [],
        asset_channel: MingaEditor.Frontend.AssetChannel.reset(state.asset_channel)
    }
  end

  @doc "Attempts one paced `asset_put` chunk without retaining it in the single-slot control map."
  @spec admit_asset_chunk(State.t(), binary()) :: output_result()
  def admit_asset_chunk(%{port: nil} = state, _batch), do: {:unwritable, state}
  def admit_asset_chunk(%{ready: false} = state, _batch), do: {:unwritable, state}

  def admit_asset_chunk(state, batch) when is_binary(batch) do
    if output_pending?(state.output_pressure) do
      {:unwritable, state}
    else
      case write_batch(state, batch) do
        :accepted -> {:accepted, settle_output(state)}
        :unwritable -> {:unwritable, state}
      end
    end
  end

  @doc "Attempts and, if needed, retains one out-of-band control write."
  @spec write_control(State.t(), binary()) :: output_result()
  def write_control(%{port: nil} = state, _batch), do: {:unwritable, state}
  def write_control(state, batch), do: admit_control_batch(state, first_opcode(batch), batch)

  @spec admit_frame(State.t(), PendingFrame.t()) :: output_result()
  defp admit_frame(%State{pending_probe: :due} = state, _frame) do
    {{:refused, :not_ready}, issue_reset_probe(state)}
  end

  defp admit_frame(state, frame) do
    cond do
      OutputPressure.obsolete_frame?(state.output_pressure, frame) ->
        {:unwritable, state}

      not is_nil(state.output_pressure.in_flight) ->
        {_disposition, output_pressure} = OutputPressure.enqueue(state.output_pressure, frame)
        {:unwritable, %{state | output_pressure: output_pressure}}

      true ->
        case OutputPressure.enqueue(state.output_pressure, frame) do
          {:attempt, output_pressure} ->
            attempt_output(%{state | output_pressure: output_pressure})

          {:coalesced, output_pressure} ->
            {:unwritable, %{state | output_pressure: output_pressure}}
        end
    end
  end

  @spec attempt_output(State.t()) :: output_result()
  defp attempt_output(state) do
    case OutputPressure.next_control(state.output_pressure) do
      nil -> attempt_current(state)
      {key, batch} -> attempt_control(state, key, batch)
    end
  end

  @spec attempt_current(State.t()) :: output_result()
  defp attempt_current(%{output_pressure: %{current: nil}} = state) do
    output_pressure = OutputPressure.settled(state.output_pressure)
    {:accepted, %{state | output_pressure: output_pressure}}
  end

  defp attempt_current(%{ready: false} = state), do: {:unwritable, state}

  defp attempt_current(%{pending_probe: probe} = state) when probe != :none,
    do: {:unwritable, state}

  defp attempt_current(%{output_pressure: %{in_flight: %{}}} = state) do
    output_pressure = OutputPressure.settle_in_flight_blocked(state.output_pressure)
    {:unwritable, %{state | output_pressure: output_pressure}}
  end

  defp attempt_current(%{output_pressure: %{current: current}} = state) do
    case write_batch(state, current.batch) do
      :accepted -> current_admitted(state)
      :unwritable -> retry_or_recover_frame(state, current)
    end
  end

  @spec drain_output(State.t()) :: State.t()
  defp drain_output(state) do
    before_in_flight = state.output_pressure.in_flight
    {_admission, next_state} = attempt_output(state)
    after_in_flight = next_state.output_pressure.in_flight

    if not is_nil(after_in_flight) and after_in_flight != before_in_flight do
      broadcast(
        next_state.subscribers,
        {:minga_input,
         {:frame_port_admitted, after_in_flight.generation, after_in_flight.frame_seq}}
      )
    end

    next_state
  end

  @spec apply_valid_status(State.t(), OutputPressure.t()) :: State.t()
  defp apply_valid_status(%State{pending_probe: :due} = state, output_pressure),
    do: %{state | output_pressure: output_pressure, pending_probe: :none}

  defp apply_valid_status(%State{} = state, output_pressure),
    do: %{state | output_pressure: output_pressure}

  @spec issue_reset_probe(State.t()) :: State.t()
  defp issue_reset_probe(%State{} = state) do
    epoch = next_probe_epoch(state.conn_epoch)
    state = clear_in_flight_timer(state)
    output_pressure = OutputPressure.revoke_frames(state.output_pressure)

    probed_state = %{
      state
      | ready: false,
        ready_origin: :in_place_reset,
        conn_epoch: epoch,
        pending_probe: :sent,
        pending_probe_epoch: epoch,
        output_pressure: output_pressure
    }

    {_admission, updated_state} = write_control(probed_state, Protocol.encode_reset_probe(epoch))
    updated_state
  end

  @spec next_probe_epoch(non_neg_integer()) :: pos_integer()
  defp next_probe_epoch(epoch) when is_integer(epoch) and epoch > 0 and epoch < 0xFFFF_FFFF,
    do: epoch + 1

  defp next_probe_epoch(_epoch), do: 1

  @spec current_admitted(State.t()) :: output_result()
  defp current_admitted(state) do
    {admitted, output_pressure} = OutputPressure.admitted(state.output_pressure)

    state =
      state
      |> clear_in_flight_timer()
      |> Map.put(:output_pressure, output_pressure)
      |> arm_in_flight_timer(admitted)

    case state.output_pressure.current do
      nil ->
        attempt_output(state)

      successor ->
        admit_successor(state, successor, admitted)
    end
  end

  @spec arm_in_flight_timer(State.t(), PendingFrame.t()) :: State.t()
  defp arm_in_flight_timer(%State{frame_ack_timeout_ms: timeout_ms} = state, %PendingFrame{
         generation: generation,
         frame_seq: frame_seq
       }) do
    token = make_ref()

    ref =
      Process.send_after(
        self(),
        {:in_flight_frame_timeout, token, generation, frame_seq},
        timeout_ms
      )

    output_pressure = OutputPressure.arm_in_flight_timeout(state.output_pressure, token)
    %{state | in_flight_timer_ref: ref, output_pressure: output_pressure}
  end

  @spec admit_successor(State.t(), PendingFrame.t(), PendingFrame.t()) :: output_result()
  defp admit_successor(state, successor, admitted) do
    if PendingFrame.follows?(successor, admitted) do
      {_successor_admission, state} = attempt_output(state)
      {:accepted, state}
    else
      {:accepted, require_keyframe_recovery(state, successor)}
    end
  end

  @spec retry_or_recover_frame(State.t(), PendingFrame.t()) :: output_result()
  defp retry_or_recover_frame(state, %PendingFrame{} = current) do
    now = System.monotonic_time(:millisecond)

    state =
      if OutputPressure.retry_scheduled?(state.output_pressure) do
        %{
          state
          | output_pressure:
              OutputPressure.mark_frame_unwritable(
                state.output_pressure,
                current,
                now,
                state.output_pressure.retry_token
              )
        }
      else
        state
      end

    case expired_frame(state, now) do
      nil -> {:unwritable, ensure_frame_retry(state, current, now)}
      failed -> {:unwritable, require_keyframe_recovery(state, failed)}
    end
  end

  @spec expired_frame(State.t(), integer()) :: PendingFrame.t() | nil
  defp expired_frame(state, now),
    do: OutputPressure.expired_frame(state.output_pressure, now, state.output_failure_ms)

  @spec ensure_frame_retry(State.t(), PendingFrame.t(), integer()) :: State.t()
  defp ensure_frame_retry(state, %PendingFrame{} = current, now) do
    if OutputPressure.retry_scheduled?(state.output_pressure) do
      state
    else
      token = make_ref()
      Process.send_after(self(), {:retry_frontend_output, token}, state.output_retry_ms)

      output_pressure =
        OutputPressure.mark_frame_unwritable(state.output_pressure, current, now, token)

      %{state | output_pressure: output_pressure}
    end
  end

  @spec ensure_control_retry(State.t()) :: State.t()
  defp ensure_control_retry(state) do
    if OutputPressure.retry_scheduled?(state.output_pressure) do
      state
    else
      token = make_ref()
      Process.send_after(self(), {:retry_frontend_output, token}, state.output_retry_ms)
      output_pressure = OutputPressure.mark_control_unwritable(state.output_pressure, token)
      %{state | output_pressure: output_pressure}
    end
  end

  @spec require_keyframe_recovery(State.t(), PendingFrame.t()) :: State.t()
  defp require_keyframe_recovery(state, failed) do
    output_pressure = OutputPressure.require_recovery(state.output_pressure, failed)

    Minga.Log.warning(
      :port,
      "Frontend output remained unwritable for frame #{failed.frame_seq}; expiring unwritten attempt"
    )

    broadcast(
      state.subscribers,
      {:minga_input, {:frame_write_expired, failed.generation, failed.frame_seq}}
    )

    %{state | output_pressure: output_pressure}
  end

  @spec admit_control(State.t(), [binary()]) :: output_result()
  defp admit_control(state, []), do: {write_batch(state, <<>>), state}

  defp admit_control(state, [first | _commands] = commands),
    do: admit_control_batch(state, first_opcode(first), IO.iodata_to_binary(commands))

  @spec admit_control_batch(State.t(), non_neg_integer(), binary()) ::
          output_result()
  # A presentation operation is never retained. Its caller reports `:unwritable` to the IPC client as a failed
  # operation, so delivering it later would apply an operation the client was told had failed. It also never jumps
  # ahead of output that is already waiting.
  defp admit_control_batch(state, @presentation_operation, batch) do
    if output_pending?(state.output_pressure) do
      {:unwritable, state}
    else
      case write_batch(state, batch) do
        :accepted -> {:accepted, settle_output(state)}
        :unwritable -> {:unwritable, state}
      end
    end
  end

  defp admit_control_batch(state, opcode, batch) do
    if output_pending?(state.output_pressure) do
      retain_control(state, opcode, batch)
    else
      case write_batch(state, batch) do
        :accepted -> {:accepted, settle_output(state)}
        :unwritable -> retain_control(state, opcode, batch)
      end
    end
  end

  @spec attempt_control(State.t(), OutputPressure.control_key(), binary()) ::
          output_result()
  defp attempt_control(state, key, batch) do
    case write_batch(state, batch) do
      :accepted ->
        output_pressure = OutputPressure.control_admitted(state.output_pressure, key)
        attempt_output(%{state | output_pressure: output_pressure})

      :unwritable ->
        retry_control(state)
    end
  end

  @spec retain_control(State.t(), non_neg_integer(), binary()) ::
          output_result()
  defp retain_control(state, opcode, batch) do
    output_pressure = retain(state.output_pressure, opcode, batch)
    state = %{state | output_pressure: output_pressure}
    retry_control(state)
  end

  @spec retry_control(State.t()) :: output_result()
  defp retry_control(state),
    do: {:unwritable, ensure_control_retry(state)}

  @spec settle_output(State.t()) :: State.t()
  defp settle_output(state) do
    output_pressure = OutputPressure.settled(state.output_pressure)
    %{state | output_pressure: output_pressure}
  end

  @spec output_pending?(OutputPressure.t()) :: boolean()
  defp output_pending?(%OutputPressure{current: current} = pressure),
    do: current != nil or OutputPressure.controls_pending?(pressure)

  @spec retain(OutputPressure.t(), non_neg_integer(), binary()) :: OutputPressure.t()
  defp retain(pressure, @file_location_action, batch) do
    OutputPressure.queue_control(
      pressure,
      @file_location_action,
      System.unique_integer([:monotonic, :positive]),
      batch,
      @queued_file_location_actions
    )
  end

  defp retain(pressure, @drop_result, batch) do
    OutputPressure.queue_control(
      pressure,
      @drop_result,
      System.unique_integer([:monotonic, :positive]),
      batch,
      @queued_drop_results
    )
  end

  defp retain(pressure, @asset_release, batch) do
    OutputPressure.queue_control(
      pressure,
      @asset_release,
      System.unique_integer([:monotonic, :positive]),
      batch,
      @queued_asset_releases
    )
  end

  defp retain(pressure, opcode, batch),
    do: OutputPressure.retain_control(pressure, control_key(opcode, batch), batch)

  @spec control_key(non_neg_integer(), binary()) :: OutputPressure.control_key()
  defp control_key(
         @clipboard_write,
         <<@clipboard_write, _payload_length::32, target::8, _payload::binary>>
       ),
       do: {@clipboard_write, target}

  defp control_key(opcode, _batch), do: opcode

  @spec first_opcode(binary()) :: non_neg_integer()
  defp first_opcode(<<opcode, _::binary>>), do: opcode
  defp first_opcode(<<>>), do: 0

  @spec write_batch(State.t(), binary()) :: Manager.admission()
  defp write_batch(state, batch) do
    Telemetry.span_with_stop_metadata([:minga, :port, :write], %{}, fn ->
      admission = port_admission(state, batch)
      {admission, %{byte_count: byte_size(batch), admission: admission}}
    end)
  end

  @spec port_admission(State.t(), binary()) :: Manager.admission()
  defp port_admission(state, batch) do
    if state.port_commander.(state.port, batch, [:nosuspend]),
      do: :accepted,
      else: :unwritable
  rescue
    ArgumentError -> :unwritable
  end

  @spec log_frame_transaction_violation([binary()]) :: :ok
  defp log_frame_transaction_violation(commands) do
    case FrameTransaction.validate(commands) do
      :ok ->
        :ok

      {:error, reason} ->
        Minga.Log.warning(
          :port,
          "Frontend command batch violates frame transaction: #{FrameTransaction.format_error(reason)}"
        )
    end
  end

  @spec broadcast([pid()], term()) :: :ok
  defp broadcast(subscribers, message) do
    Enum.each(subscribers, &send(&1, message))
  end
end
