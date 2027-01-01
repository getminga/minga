defmodule MingaEditor.Frontend.Manager.OutputPressure do
  @moduledoc "Bounded frontend output retention and acknowledgement correlation state."

  alias MingaEditor.Extension.PanelOffers
  alias MingaEditor.Frontend.Manager.PendingFrame
  alias MingaEditor.Input.SnapshotDrawer.KeyBinding

  defstruct current: nil,
            replacement: nil,
            in_flight: nil,
            in_flight_timeout_token: nil,
            controls: %{},
            frame_unwritable: nil,
            retry_token: nil,
            minimum_ack_generation: 0,
            last_admitted_generation: 0,
            last_admitted_frame_seq: 0,
            last_applied_generation: 0,
            last_applied_frame_seq: 0,
            last_rejected_generation: 0,
            displayed_panel_version: nil

  @type control_key :: non_neg_integer() | {non_neg_integer(), non_neg_integer()}
  @type frame_unwritable :: {non_neg_integer(), non_neg_integer(), integer()}
  @type in_flight :: %{
          generation: non_neg_integer(),
          frame_seq: non_neg_integer(),
          base_frame_seq: non_neg_integer(),
          panel_binding: PanelOffers.frame_binding(),
          drawer_binding: KeyBinding.frame_binding(),
          editor_epoch: non_neg_integer()
        }
  @type recovery_context ::
          {generation :: pos_integer(), next_frame_seq :: pos_integer()}
  @type rejection_disposition ::
          :retryable_recovery
          | :targeted_replacement
          | :adapted_retry
          | :terminal_frontend_failure

  @type t :: %__MODULE__{
          current: PendingFrame.t() | nil,
          replacement: PendingFrame.t() | nil,
          in_flight: in_flight() | nil,
          in_flight_timeout_token: reference() | nil,
          controls: %{control_key() => binary()},
          frame_unwritable: frame_unwritable() | nil,
          retry_token: reference() | nil,
          minimum_ack_generation: non_neg_integer(),
          last_admitted_generation: non_neg_integer(),
          last_admitted_frame_seq: non_neg_integer(),
          last_applied_generation: non_neg_integer(),
          last_applied_frame_seq: non_neg_integer(),
          last_rejected_generation: non_neg_integer(),
          displayed_panel_version: PanelOffers.binding_version()
        }

  @type stats :: %{
          current_frame_seq: non_neg_integer() | nil,
          replacement_frame_seq: non_neg_integer() | nil,
          in_flight:
            %{
              generation: non_neg_integer(),
              frame_seq: non_neg_integer(),
              base_frame_seq: non_neg_integer()
            }
            | nil,
          current_bytes: non_neg_integer(),
          replacement_bytes: non_neg_integer(),
          retained_bytes: non_neg_integer(),
          control_batches: non_neg_integer(),
          control_bytes: non_neg_integer(),
          total_retained_bytes: non_neg_integer(),
          minimum_ack_generation: non_neg_integer(),
          last_admitted_generation: non_neg_integer(),
          last_admitted_frame_seq: non_neg_integer(),
          last_applied_generation: non_neg_integer(),
          last_applied_frame_seq: non_neg_integer()
        }

  @doc "Returns empty pressure state."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "Retains a first unwritable frame or replaces the single coalesced successor."
  @spec enqueue(t(), PendingFrame.t()) :: {:attempt, t()} | {:coalesced, t()}
  def enqueue(%__MODULE__{current: nil} = pressure, %PendingFrame{} = frame),
    do: {:attempt, %{pressure | current: frame}}

  def enqueue(%__MODULE__{} = pressure, %PendingFrame{} = frame),
    do: {:coalesced, %{pressure | replacement: frame}}

  @doc "Coalesces the latest unwritable out-of-band control batch by resource key."
  @spec retain_control(t(), control_key(), binary()) :: t()
  def retain_control(%__MODULE__{} = pressure, key, batch)
      when is_integer(key) and key >= 0 and is_binary(batch),
      do: put_control(pressure, key, batch)

  def retain_control(%__MODULE__{} = pressure, {opcode, resource} = key, batch)
      when is_integer(opcode) and opcode >= 0 and is_integer(resource) and resource >= 0 and
             is_binary(batch),
      do: put_control(pressure, key, batch)

  @doc """
  Queues a control batch that must not replace an earlier one of the same opcode.

  Batches are keyed `{opcode, seq}`, so they drain in ascending `seq` order. When more than `limit` batches of the opcode are queued, the oldest is dropped.
  """
  @spec queue_control(t(), non_neg_integer(), pos_integer(), binary(), pos_integer()) :: t()
  def queue_control(%__MODULE__{} = pressure, opcode, seq, batch, limit)
      when is_integer(opcode) and opcode >= 0 and is_integer(seq) and seq > 0 and
             is_binary(batch) and is_integer(limit) and limit > 0 do
    pressure = put_control(pressure, {opcode, seq}, batch)

    queued =
      pressure.controls
      |> Map.keys()
      |> Enum.filter(&match?({^opcode, _seq}, &1))
      |> Enum.sort()

    dropped = Enum.take(queued, max(length(queued) - limit, 0))
    %{pressure | controls: Map.drop(pressure.controls, dropped)}
  end

  @doc "Returns the next retained control batch in deterministic resource-key order."
  @spec next_control(t()) :: {control_key(), binary()} | nil
  def next_control(%__MODULE__{controls: controls}) when map_size(controls) == 0, do: nil

  def next_control(%__MODULE__{controls: controls}) do
    key = controls |> Map.keys() |> Enum.min()
    {key, Map.fetch!(controls, key)}
  end

  @doc "Drops one admitted control batch."
  @spec control_admitted(t(), control_key()) :: t()
  def control_admitted(%__MODULE__{} = pressure, key),
    do: %{pressure | controls: Map.delete(pressure.controls, key)}

  @doc "Drops retained frames while preserving controls and active retry scheduling."
  @spec revoke_frames(t()) :: t()
  def revoke_frames(%__MODULE__{} = pressure),
    do: %{pressure | current: nil, replacement: nil, frame_unwritable: nil}

  @doc "Reserves a generation and sequence floor, revoking superseded retained frames."
  @spec reserve_recovery_context(t()) :: {recovery_context(), t()}
  def reserve_recovery_context(%__MODULE__{} = pressure) do
    generation =
      max(
        pressure.minimum_ack_generation,
        max(pressure.last_admitted_generation, pressure.last_applied_generation)
      ) + 1

    in_flight_seq =
      case pressure.in_flight do
        %{frame_seq: seq} -> seq
        nil -> 0
      end

    next_frame_seq =
      max(max(pressure.last_admitted_frame_seq, pressure.last_applied_frame_seq), in_flight_seq) +
        1

    {{generation, next_frame_seq},
     %{
       pressure
       | current: nil,
         replacement: nil,
         frame_unwritable: nil,
         minimum_ack_generation: generation
     }}
  end

  @doc "Rejects output from generations superseded by a recovery reservation."
  @spec obsolete_frame?(t(), PendingFrame.t()) :: boolean()
  def obsolete_frame?(%__MODULE__{} = pressure, %PendingFrame{} = frame),
    do: frame.generation < pressure.minimum_ack_generation

  @doc "Clears retry tracking after every retained batch drains."
  @spec settled(t()) :: t()
  def settled(%__MODULE__{current: nil, replacement: nil, controls: controls} = pressure)
      when map_size(controls) == 0,
      do: %{pressure | frame_unwritable: nil, retry_token: nil}

  def settled(%__MODULE__{} = pressure), do: pressure

  @doc "Returns whether any control batch is retained."
  @spec controls_pending?(t()) :: boolean()
  def controls_pending?(%__MODULE__{controls: controls}), do: map_size(controls) > 0

  @doc "Returns whether a retry timer is already correlated."
  @spec retry_scheduled?(t()) :: boolean()
  def retry_scheduled?(%__MODULE__{retry_token: token}), do: is_reference(token)

  @doc "Marks the exact current frame attempt unwritable and correlates one retry token."
  @spec mark_frame_unwritable(t(), PendingFrame.t(), integer(), reference()) :: t()
  def mark_frame_unwritable(
        %__MODULE__{frame_unwritable: {generation, frame_seq, since}} = pressure,
        %PendingFrame{generation: generation, frame_seq: frame_seq},
        now,
        retry_token
      )
      when is_integer(now) and is_reference(retry_token),
      do: %{pressure | frame_unwritable: {generation, frame_seq, since}, retry_token: retry_token}

  def mark_frame_unwritable(
        %__MODULE__{} = pressure,
        %PendingFrame{generation: generation, frame_seq: frame_seq},
        now,
        retry_token
      )
      when is_integer(now) and is_reference(retry_token),
      do: %{pressure | frame_unwritable: {generation, frame_seq, now}, retry_token: retry_token}

  @doc "Correlates a control retry token without starting or advancing any frame's unwritable deadline."
  @spec mark_control_unwritable(t(), reference()) :: t()
  def mark_control_unwritable(%__MODULE__{} = pressure, retry_token)
      when is_reference(retry_token),
      do: %{pressure | retry_token: retry_token}

  @doc "Consumes the matching retry token and rejects stale timer messages."
  @spec consume_retry(t(), reference()) :: {:ok, t()} | :stale
  def consume_retry(%__MODULE__{retry_token: token} = pressure, token) when is_reference(token),
    do: {:ok, %{pressure | retry_token: nil}}

  def consume_retry(%__MODULE__{}, _token), do: :stale

  @doc "Associates the live in-flight timeout token with the admitted frame."
  @spec arm_in_flight_timeout(t(), reference()) :: t()
  def arm_in_flight_timeout(%__MODULE__{in_flight: %{}} = pressure, token)
      when is_reference(token),
      do: %{pressure | in_flight_timeout_token: token}

  def arm_in_flight_timeout(%__MODULE__{} = pressure, _token), do: pressure

  @doc "Consumes the active in-flight timeout token only if both the token and in-flight frame still match."
  @spec consume_in_flight_timeout(t(), reference(), non_neg_integer(), non_neg_integer()) ::
          {:ok, t()} | :stale
  def consume_in_flight_timeout(
        %__MODULE__{
          in_flight: %{generation: generation, frame_seq: frame_seq},
          in_flight_timeout_token: token
        } = pressure,
        token,
        generation,
        frame_seq
      )
      when is_reference(token),
      do: {:ok, %{pressure | in_flight_timeout_token: nil}}

  def consume_in_flight_timeout(%__MODULE__{}, _token, _generation, _frame_seq), do: :stale

  @doc """
  Returns the current frame to recover once its own unwritable interval reaches the frame budget and no controls remain.

  Retained controls keep waiting for admission regardless of elapsed time.
  """
  @spec expired_frame(t(), integer(), non_neg_integer()) :: PendingFrame.t() | nil
  def expired_frame(
        %__MODULE__{
          in_flight: nil,
          current: %PendingFrame{generation: generation, frame_seq: frame_seq} = frame,
          frame_unwritable: {generation, frame_seq, since},
          controls: controls
        },
        now,
        recovery_ms
      )
      when map_size(controls) == 0 and is_integer(since) and now - since >= recovery_ms,
      do: frame

  def expired_frame(%__MODULE__{}, _now, _recovery_ms), do: nil

  @doc "Advances after the current frame is admitted and returns the admitted frame."
  @spec admitted(t()) :: {PendingFrame.t(), t()}
  def admitted(%__MODULE__{current: %PendingFrame{} = current} = pressure) do
    {generation, frame_seq} = admission_watermark(pressure, current)

    in_flight = %{
      generation: current.generation,
      frame_seq: current.frame_seq,
      base_frame_seq: current.base_frame_seq,
      panel_binding: current.panel_binding,
      drawer_binding: current.drawer_binding,
      editor_epoch: current.editor_epoch
    }

    {current,
     %{
       pressure
       | current: pressure.replacement,
         replacement: nil,
         frame_unwritable: nil,
         in_flight: in_flight,
         in_flight_timeout_token: nil,
         last_admitted_generation: generation,
         last_admitted_frame_seq: frame_seq
     }}
  end

  @doc "Drops retained output and requires acknowledgements from the next generation."
  @spec require_recovery(t(), PendingFrame.t()) :: t()
  def require_recovery(
        %__MODULE__{controls: controls} = pressure,
        %PendingFrame{} = failed
      )
      when map_size(controls) == 0 do
    %{
      pressure
      | current: nil,
        replacement: nil,
        frame_unwritable: nil,
        retry_token: nil,
        minimum_ack_generation: max(pressure.minimum_ack_generation, failed.generation + 1)
    }
  end

  @doc "Accepts an acknowledgement only when it matches the exact Port-admitted in-flight frame."
  @spec acknowledge(t(), non_neg_integer(), non_neg_integer()) :: {:accepted, t()} | :stale
  def acknowledge(
        %__MODULE__{in_flight: %{generation: generation, frame_seq: frame_seq} = frame} = pressure,
        generation,
        frame_seq
      )
      when is_integer(generation) and generation >= 0 and is_integer(frame_seq) and frame_seq >= 0 do
    {:accepted,
     %{
       pressure
       | in_flight: nil,
         in_flight_timeout_token: nil,
         last_applied_generation: generation,
         last_applied_frame_seq: frame_seq,
         last_rejected_generation: 0,
         displayed_panel_version: PanelOffers.binding_version(frame.panel_binding)
     }}
  end

  def acknowledge(%__MODULE__{}, _generation, _frame_seq), do: :stale

  @doc "Accepts a typed frame rejection only for the exact in-flight frame and observed publication base."
  @spec accept_rejection(
          t(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          rejection_disposition()
        ) :: {:accepted, t()} | :stale
  def accept_rejection(
        pressure,
        generation,
        frame_seq,
        last_applied_frame_seq,
        disposition \\ :retryable_recovery
      )

  def accept_rejection(
        %__MODULE__{
          in_flight: %{generation: generation, frame_seq: frame_seq},
          last_applied_frame_seq: last_applied_frame_seq
        } = pressure,
        generation,
        frame_seq,
        last_applied_frame_seq,
        disposition
      )
      when is_integer(generation) and generation >= 0 and is_integer(frame_seq) and frame_seq >= 0 and
             is_integer(last_applied_frame_seq) and last_applied_frame_seq >= 0 do
    rejected_generation =
      if disposition == :terminal_frontend_failure, do: 0, else: generation

    {:accepted,
     %{
       pressure
       | in_flight: nil,
         in_flight_timeout_token: nil,
         last_rejected_generation: rejected_generation
     }}
  end

  def accept_rejection(
        %__MODULE__{},
        _generation,
        _frame_seq,
        _last_applied_frame_seq,
        _disposition
      ),
      do: :stale

  @doc "Accepts a window reference miss only for an in-flight delta whose nonzero wire base matches observed publication."
  @spec accept_window_ref_miss(t(), non_neg_integer(), non_neg_integer(), non_neg_integer()) ::
          {:accepted, t()} | :stale
  def accept_window_ref_miss(
        %__MODULE__{
          in_flight: %{
            generation: generation,
            frame_seq: frame_seq,
            base_frame_seq: base_frame_seq
          },
          last_applied_frame_seq: last_applied_frame_seq
        } = pressure,
        generation,
        frame_seq,
        last_applied_frame_seq
      )
      when is_integer(base_frame_seq) and base_frame_seq > 0 and
             last_applied_frame_seq == base_frame_seq do
    {:accepted,
     %{pressure | in_flight: nil, in_flight_timeout_token: nil, last_rejected_generation: 0}}
  end

  def accept_window_ref_miss(%__MODULE__{}, _generation, _frame_seq, _last_applied_frame_seq),
    do: :stale

  @doc "Correlates a manual request_keyframe against the live in-flight or pending-recovery rejected generation and observed publication base."
  @spec correlate_recovery_request(t(), non_neg_integer(), non_neg_integer()) :: :ok | :stale
  def correlate_recovery_request(
        %__MODULE__{
          in_flight: %{generation: generation},
          last_applied_frame_seq: last_applied_frame_seq
        },
        generation,
        last_applied_frame_seq
      )
      when is_integer(generation) and generation > 0 and
             is_integer(last_applied_frame_seq) and last_applied_frame_seq >= 0,
      do: :ok

  def correlate_recovery_request(
        %__MODULE__{
          last_rejected_generation: rejected_generation,
          last_applied_frame_seq: last_applied_frame_seq
        },
        rejected_generation,
        last_applied_frame_seq
      )
      when is_integer(rejected_generation) and rejected_generation > 0 and
             is_integer(last_applied_frame_seq) and last_applied_frame_seq >= 0,
      do: :ok

  def correlate_recovery_request(%__MODULE__{}, _generation, _last_applied_frame_seq), do: :stale

  @doc "Returns whether the given `{generation, frame_seq}` matches the sole in-flight Port frame."
  @spec in_flight?(t(), non_neg_integer(), non_neg_integer()) :: boolean()
  def in_flight?(
        %__MODULE__{in_flight: %{generation: generation, frame_seq: frame_seq}},
        generation,
        frame_seq
      ),
      do: true

  def in_flight?(%__MODULE__{}, _generation, _frame_seq), do: false

  @doc "Clears write-budget tracking when queued frames are blocked solely on an active in-flight frame."
  @spec settle_in_flight_blocked(t()) :: t()
  def settle_in_flight_blocked(%__MODULE__{controls: controls, in_flight: in_flight} = pressure)
      when map_size(controls) == 0 and not is_nil(in_flight),
      do: %{pressure | frame_unwritable: nil, retry_token: nil}

  def settle_in_flight_blocked(%__MODULE__{} = pressure), do: pressure

  @doc "Resets live frontend in-flight and publication tracking after a Ready handshake while keeping admission floors."
  @spec reset_connection_state(t(), MingaEditor.Frontend.Adapter.ready_origin()) :: t()
  def reset_connection_state(%__MODULE__{} = pressure, origin) do
    %{
      pressure
      | in_flight: nil,
        in_flight_timeout_token: nil,
        frame_unwritable: nil,
        last_applied_generation: 0,
        last_applied_frame_seq: 0,
        last_rejected_generation: 0,
        displayed_panel_version:
          if(origin == :in_place_reset, do: pressure.displayed_panel_version)
    }
  end

  @doc "Returns bounded retained-byte and acknowledgement diagnostics."
  @spec stats(t()) :: stats()
  def stats(%__MODULE__{} = pressure) do
    current_bytes = frame_bytes(pressure.current)
    replacement_bytes = frame_bytes(pressure.replacement)

    control_bytes =
      pressure.controls
      |> Map.values()
      |> Enum.reduce(0, fn batch, total -> total + byte_size(batch) end)

    %{
      current_frame_seq: frame_seq(pressure.current),
      replacement_frame_seq: frame_seq(pressure.replacement),
      in_flight:
        pressure.in_flight && Map.drop(pressure.in_flight, [:panel_binding, :drawer_binding]),
      current_bytes: current_bytes,
      replacement_bytes: replacement_bytes,
      retained_bytes: current_bytes + replacement_bytes,
      control_batches: map_size(pressure.controls),
      control_bytes: control_bytes,
      total_retained_bytes: current_bytes + replacement_bytes + control_bytes,
      minimum_ack_generation: pressure.minimum_ack_generation,
      last_admitted_generation: pressure.last_admitted_generation,
      last_admitted_frame_seq: pressure.last_admitted_frame_seq,
      last_applied_generation: pressure.last_applied_generation,
      last_applied_frame_seq: pressure.last_applied_frame_seq
    }
  end

  @spec admission_watermark(t(), PendingFrame.t()) ::
          {non_neg_integer(), non_neg_integer()}
  defp admission_watermark(pressure, %PendingFrame{generation: generation, frame_seq: frame_seq})
       when generation > pressure.last_admitted_generation,
       do: {generation, frame_seq}

  defp admission_watermark(pressure, %PendingFrame{generation: generation, frame_seq: frame_seq})
       when generation == pressure.last_admitted_generation and
              frame_seq > pressure.last_admitted_frame_seq,
       do: {generation, frame_seq}

  defp admission_watermark(pressure, %PendingFrame{}),
    do: {pressure.last_admitted_generation, pressure.last_admitted_frame_seq}

  @spec put_control(t(), control_key(), binary()) :: t()
  defp put_control(pressure, key, batch),
    do: %{pressure | controls: Map.put(pressure.controls, key, batch)}

  @spec frame_bytes(PendingFrame.t() | nil) :: non_neg_integer()
  defp frame_bytes(nil), do: 0
  defp frame_bytes(frame), do: PendingFrame.byte_size(frame)

  @spec frame_seq(PendingFrame.t() | nil) :: non_neg_integer() | nil
  defp frame_seq(nil), do: nil
  defp frame_seq(%PendingFrame{frame_seq: frame_seq}), do: frame_seq
end
