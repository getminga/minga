defmodule MingaEditor.Input.Ordered do
  @moduledoc """
  The Editor's durable input stream. A wait suspends its head, not the mailbox.

  The tail's keyboard scope is projected by executing predecessors, never by
  trying to interpret a key twice. Only ordered effects may advance that
  projection. A change by another producer retires the old focus epoch;
  position-bearing input also has to match what was on screen at admission.
  """

  import MingaEditor.Input.Interrupt, only: [is_interrupt_key: 2]

  alias MingaEditor.Input.Router
  alias MingaEditor.Input.Target
  alias MingaEditor.State
  alias MingaEditor.State.Interaction

  @type wait_key :: {:navigation | :clipboard, reference()}
  @type abandon_reason :: :cancelled | :timeout | :stale
  @type focus_stamp :: {non_neg_integer(), Target.focus()}
  @type continuation :: (State.t() -> State.t())
  @typep dispatch :: (tuple(), State.t() -> State.t())
  @typep wait :: %{
           key: wait_key(),
           timer: reference(),
           abandon: (State.t(), abandon_reason() -> State.t()),
           resume: continuation() | nil
         }
  @typep item :: {tuple(), Target.stamp(), non_neg_integer()}
  @type t :: %__MODULE__{
          queue: :queue.queue(item()),
          wait: wait() | nil,
          epoch: non_neg_integer(),
          focus_epoch: non_neg_integer(),
          focus: Target.focus() | nil,
          dispatching?: boolean()
        }
  @enforce_keys [:queue]
  defstruct [:queue, wait: nil, epoch: 0, focus_epoch: 0, focus: nil, dispatching?: false]

  @doc "Creates an empty durable input stream."
  @spec new() :: t()
  def new, do: %__MODULE__{queue: :queue.new()}

  @doc "Admits durable frontend input, or dispatches it immediately when the stream is free."
  @spec admit(State.t(), tuple(), dispatch()) :: State.t()
  def admit(state, event, dispatch) do
    state = state |> observe_focus() |> drain(dispatch)
    order = state.interaction.ordered_input

    case order.wait do
      nil -> run(state, &dispatch.(event, &1))
      _wait -> admit_behind_wait(state, event, order, dispatch)
    end
  end

  @spec admit_behind_wait(State.t(), tuple(), t(), dispatch()) :: State.t()
  defp admit_behind_wait(state, event, order, dispatch) do
    case event do
      key when elem(key, 0) == :key_press and is_interrupt_key(elem(key, 1), elem(key, 2)) ->
        state
        |> retire_epoch()
        |> abandon(:cancelled)
        |> run(&dispatch.(key, &1))
        |> drain(dispatch)

      _event ->
        {event, stamp} = Target.capture(state, event)
        put(state, %{order | queue: :queue.in({event, stamp, order.epoch}, order.queue)})
    end
  end

  @doc "Suspends the current ordered command under its exact reply key. Backend calls do not gate frontend input."
  @spec await(State.t(), wait_key(), pos_integer(), (State.t(), abandon_reason() -> State.t())) ::
          State.t()
  def await(
        %{interaction: %{ordered_input: %{dispatching?: true, wait: nil} = order}} = state,
        key,
        timeout,
        abandon
      ) do
    timer = Process.send_after(self(), {:ordered_input_timeout, key}, timeout)
    put(state, %{order | wait: %{key: key, timer: timer, abandon: abandon, resume: nil}})
  end

  def await(state, _key, _timeout, _abandon), do: state

  @doc "Returns the exact outstanding reply key, if the stream is suspended."
  @spec waiting_for(State.t()) :: wait_key() | nil
  def waiting_for(%{interaction: %{ordered_input: %{wait: %{key: key}}}}), do: key
  def waiting_for(_state), do: nil

  @doc "Whether the current playback step suspended the ordered stream."
  @spec suspended_replay?(State.t()) :: boolean()
  def suspended_replay?(%{interaction: %{ordered_input: %{dispatching?: true, wait: wait}}}),
    do: wait != nil

  def suspended_replay?(_state), do: false

  @doc "Wraps a suspended replay so nested tails resume inside their original replay phases."
  @spec continue_replay(State.t(), (State.t(), continuation() -> State.t())) :: State.t()
  def continue_replay(%{interaction: %{ordered_input: %{wait: wait} = order}} = state, wrap) do
    inner = wait.resume || fn state -> state end
    put(state, %{order | wait: %{wait | resume: &wrap.(&1, inner)}})
  end

  @doc "Completes only the matching wait; the consumer applies a reply before replay and queued input."
  @spec complete(State.t(), wait_key(), (State.t() -> {:resume | :abort, State.t()})) ::
          {:handled, State.t()} | :unrelated
  def complete(%{interaction: %{ordered_input: %{wait: %{key: key}}}} = state, key, apply) do
    state = observe_focus(state)

    case state.interaction.ordered_input.wait do
      nil ->
        {:handled, state}

      wait ->
        state = clear_wait(state, wait)

        {:handled,
         run(state, fn state ->
           epoch = state.interaction.ordered_input.epoch

           case apply.(state) do
             {:resume, %{interaction: %{ordered_input: %{epoch: ^epoch}}} = state}
             when is_function(wait.resume, 1) ->
               state |> track_replay_focus() |> resume_or_transfer(wait.resume)

             {_outcome, state} ->
               state
           end
         end)}
    end
  end

  def complete(_state, _key, _apply), do: :unrelated

  @spec resume_or_transfer(State.t(), continuation()) :: State.t()
  defp resume_or_transfer(%{interaction: %{ordered_input: %{wait: nil}}} = state, resume) do
    snapshot = Router.capture_snapshot(state)
    state |> resume.() |> Router.post_action_housekeeping(snapshot)
  end

  defp resume_or_transfer(state, resume),
    do: continue_replay(state, fn state, inner -> resume_or_transfer(inner.(state), resume) end)

  @doc "Starts observing exact navigation focus, including for non-gating backend requests."
  @spec track_focus(State.t()) :: State.t()
  def track_focus(%{interaction: %{ordered_input: order}} = state) do
    case record_focus(order, Target.focus(state)) do
      ^order -> state
      updated -> put(state, updated)
    end
  end

  @doc "Observes focus at each replay step and tells the expansion when its input epoch retired."
  @spec replay_step(State.t(), continuation()) :: {:continue | :retired, State.t()}
  def replay_step(state, action) do
    epoch = state.interaction.ordered_input.epoch
    state = state |> action.() |> track_replay_focus()

    if state.interaction.ordered_input.epoch == epoch,
      do: {:continue, state},
      else: {:retired, state}
  end

  @spec track_replay_focus(State.t()) :: State.t()
  defp track_replay_focus(%{interaction: %{ordered_input: %{focus: nil}}} = state), do: state
  defp track_replay_focus(state), do: track_focus(state)

  @doc "Returns the current pane, scope and monotonic focus epoch."
  @spec focus_stamp(State.t()) :: focus_stamp()
  def focus_stamp(state), do: {state.interaction.ordered_input.focus_epoch, Target.focus(state)}

  @doc "Times out a matching wait, leaving later physical input eligible to run."
  @spec expire(State.t(), wait_key()) :: State.t()
  def expire(%{interaction: %{ordered_input: %{wait: %{key: key}}}} = state, key),
    do: state |> observe_focus() |> abandon(:timeout)

  def expire(state, _key), do: state

  @doc "Retires dependents of a picker transition that failed instead of routing them into the old scope."
  @spec picker_failed(State.t()) :: State.t()
  def picker_failed(%{interaction: %{ordered_input: %{dispatching?: true}}} = state) do
    state
    |> retire_epoch()
    |> MingaEditor.ChangeTracking.abort_replay()
    |> MingaEditor.MacroReplay.abort()
  end

  def picker_failed(state), do: state

  @doc "Recognizes a focus change outside the stream, even if a later call switches back."
  @spec observe_focus(State.t()) :: State.t()
  def observe_focus(%{interaction: %{ordered_input: %{focus: nil}}} = state), do: state

  def observe_focus(%{interaction: %{ordered_input: %{focus: expected} = order}} = state) do
    case Target.focus(state) do
      ^expected -> state
      actual -> state |> put(record_focus(order, actual)) |> retire_epoch() |> abandon(:stale)
    end
  end

  @doc "Runs the eligible tail until empty or another wait starts."
  @spec drain(State.t(), dispatch()) :: State.t()
  def drain(%{interaction: %{ordered_input: %{wait: nil} = order}} = state, dispatch) do
    case :queue.out(order.queue) do
      {{:value, {event, stamp, epoch}}, queue} ->
        state = put(state, %{order | queue: queue})

        state =
          if Target.current?(state, event, stamp, epoch == order.epoch),
            do: run(state, &dispatch.(event, &1)),
            else: state

        drain(state, dispatch)

      {:empty, _queue} ->
        state
    end
  end

  def drain(state, _dispatch), do: state

  @spec run(State.t(), continuation()) :: State.t()
  defp run(state, action) do
    order = state.interaction.ordered_input
    next = action.(put(state, %{order | dispatching?: true}))
    current = next.interaction.ordered_input

    current =
      if current.focus || current.wait,
        do: record_focus(current, Target.focus(next)),
        else: current

    next = put(next, %{current | dispatching?: false})

    if not :queue.is_empty(current.queue) and Target.closed?(order.focus, next),
      do: retire_epoch(next),
      else: next
  end

  @spec record_focus(t(), Target.focus()) :: t()
  defp record_focus(%{focus: focus} = order, focus), do: order
  defp record_focus(%{focus: nil} = order, focus), do: %{order | focus: focus}

  defp record_focus(order, focus),
    do: %{order | focus: focus, focus_epoch: order.focus_epoch + 1}

  @spec retire_epoch(State.t()) :: State.t()
  defp retire_epoch(%{interaction: %{ordered_input: order}} = state),
    do: put(state, %{order | epoch: order.epoch + 1})

  @spec abandon(State.t(), abandon_reason()) :: State.t()
  defp abandon(%{interaction: %{ordered_input: %{wait: nil}}} = state, _reason), do: state

  defp abandon(%{interaction: %{ordered_input: %{wait: wait}}} = state, reason),
    do: wait.abandon.(clear_wait(state, wait), reason)

  @spec clear_wait(State.t(), wait()) :: State.t()
  defp clear_wait(%{interaction: %{ordered_input: order}} = state, wait) do
    Process.cancel_timer(wait.timer)
    put(state, %{order | wait: nil})
  end

  @spec put(State.t(), t()) :: State.t()
  defp put(state, order),
    do: %{state | interaction: Interaction.put_ordered_input(state.interaction, order)}
end
