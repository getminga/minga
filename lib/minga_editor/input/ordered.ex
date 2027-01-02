defmodule MingaEditor.Input.Ordered do
  @moduledoc """
  The Editor's durable input stream. A wait suspends its head, not the mailbox.

  The tail's keyboard scope is projected by executing predecessors, never by
  trying to interpret a key twice. Only ordered effects may advance that
  projection. A change by another producer retires the old focus epoch;
  position-bearing input also has to match what was on screen at admission.
  """

  import MingaEditor.Input.Interrupt, only: [is_interrupt_key: 2]

  alias MingaAgent.Credentials.Secret
  alias MingaEditor.Extension.NativeFocus
  alias MingaEditor.Input.ExtensionShortcuts
  alias MingaEditor.Input.Router
  alias MingaEditor.Input.SnapshotDrawer
  alias MingaEditor.Input.SnapshotDrawer.KeyBinding
  alias MingaEditor.Input.Target
  alias MingaEditor.State
  alias MingaEditor.State.Interaction

  @type wait_key :: {:navigation | :clipboard | :parser | :selection, reference()}
  @type outcome :: :resume | :abort
  @type command_outcome :: :rejected | :pending | outcome()
  @typep finish :: (State.t(), outcome() -> State.t())
  @type abandon_reason :: :cancelled | :timeout | :stale
  @type focus_stamp :: {non_neg_integer(), Target.focus()}
  @type continuation :: (State.t() -> State.t())
  @typep dispatch :: (tuple(), State.t() -> State.t())
  @typep wait :: %{
           key: wait_key(),
           timer: reference(),
           abandon: (State.t(), abandon_reason() -> State.t()),
           resume: continuation() | nil,
           finish: finish() | nil,
           command: reference() | nil
         }
  @typep item :: {tuple(), Target.stamp(), non_neg_integer()}
  @type t :: %__MODULE__{
          queue: :queue.queue(item()),
          wait: wait() | nil,
          epoch: non_neg_integer(),
          focus_epoch: non_neg_integer(),
          focus: Target.focus() | nil,
          dispatching?: boolean(),
          replaying_document: pid() | nil,
          command_outcome: command_outcome() | nil
        }
  @enforce_keys [:queue]
  defstruct [
    :queue,
    wait: nil,
    epoch: 0,
    focus_epoch: 0,
    focus: nil,
    dispatching?: false,
    replaying_document: nil,
    command_outcome: nil
  ]

  @doc "Creates an empty durable input stream."
  @spec new() :: t()
  def new, do: %__MODULE__{queue: :queue.new()}

  @doc "Admits durable frontend input, sealing onboarding credentials before queuing or dispatch."
  @spec admit(State.t(), tuple(), dispatch()) :: State.t()
  def admit(state, event, dispatch) do
    event = seal_event(event)
    admitted = capture_shortcut(state, event)
    state = state |> observe_focus() |> drain(dispatch)
    order = state.interaction.ordered_input

    case order.wait do
      nil -> state |> run(&dispatch.(admitted, &1)) |> drain(dispatch)
      _wait -> admit_behind_wait(state, event, admitted, order, dispatch)
    end
  end

  @spec capture_shortcut(State.t(), tuple()) :: tuple()
  defp capture_shortcut(state, event)
       when elem(event, 0) == :key_press and elem(event, 1) == 27 and elem(event, 2) == 0 do
    case NativeFocus.capture_escape(state) do
      nil -> event
      focus -> {:admitted_extension_key, event, {:native_escape, focus}}
    end
  end

  defp capture_shortcut(state, event) when elem(event, 0) == :key_press do
    codepoint = elem(event, 1)
    shortcut = ExtensionShortcuts.capture_key(state, {codepoint, elem(event, 2)})

    cond do
      codepoint == ?\s and NativeFocus.rail_reported?(state) ->
        {:admitted_extension_key, event, {:reported_rail_space, shortcut}}

      shortcut != nil ->
        {:admitted_extension_key, event, shortcut}

      true ->
        event
    end
  end

  defp capture_shortcut(state, {:gui_action, {:witnessed, witness, action}} = event) do
    verified? =
      witness in [:legacy, :unowned] or
        (match?(%KeyBinding{}, witness) and SnapshotDrawer.focused_offer?(state, witness.offer))

    if verified? do
      {:gui_action, captured} = capture_shortcut(state, {:gui_action, action})
      {:gui_action, {:witnessed, witness, captured}}
    else
      event
    end
  end

  defp capture_shortcut(state, {:gui_action, {:space_leader_gesture, :begin}}) do
    owner = NativeFocus.space_owner(state)
    suffix = if owner != :blocked, do: ExtensionShortcuts.admit_space(state)
    {:gui_action, {:space_leader_gesture, {:begin, owner, suffix}}}
  end

  defp capture_shortcut(
         state,
         {:gui_action, {:space_leader_gesture, {:chord, codepoint, modifiers}}} = event
       ) do
    case ExtensionShortcuts.capture_key(state, {codepoint, modifiers}) do
      nil -> event
      shortcut -> {:gui_action, {:space_leader_gesture, {:chord, codepoint, modifiers, shortcut}}}
    end
  end

  defp capture_shortcut(_state, event), do: event

  @doc "Returns true when the durable input queue contains a credential-bearing onboarding action."
  @spec contains_sensitive?(t()) :: boolean()
  def contains_sensitive?(%__MODULE__{queue: queue}) do
    queue
    |> :queue.to_list()
    |> Enum.any?(fn
      {event, _stamp, _epoch} -> sensitive_event?(event)
      _other -> false
    end)
  end

  @spec seal_event(tuple()) :: tuple()
  defp seal_event({:gui_action, {:onboarding_api_key_save, provider_id, api_key}})
       when is_binary(api_key) do
    {:gui_action, {:onboarding_api_key_save, provider_id, Secret.new(api_key)}}
  end

  defp seal_event({:gui_action, {:onboarding_gateway_update, {:set_token, token}}})
       when is_binary(token) and token != "" do
    {:gui_action, {:onboarding_gateway_update, {:set_token, Secret.new(token)}}}
  end

  defp seal_event(event), do: event

  @spec sensitive_event?(term()) :: boolean()
  defp sensitive_event?({:gui_action, {:onboarding_api_key_save, _, _}}), do: true
  defp sensitive_event?({:gui_action, {:onboarding_gateway_update, {:set_token, _}}}), do: true
  defp sensitive_event?({:gui_action, {:drop_files, _, {:home, _}, _}}), do: true
  defp sensitive_event?({:gui_action, {:drop_image_data, _, _, _}}), do: true
  defp sensitive_event?({:drop_image_prepared, _, _}), do: true
  defp sensitive_event?(_event), do: false

  @spec admit_behind_wait(State.t(), tuple(), tuple(), t(), dispatch()) :: State.t()
  defp admit_behind_wait(state, event, admitted, order, dispatch) do
    case event do
      key when elem(key, 0) == :key_press and is_interrupt_key(elem(key, 1), elem(key, 2)) ->
        state
        |> retire_epoch()
        |> abandon(:cancelled)
        |> run(&dispatch.(key, &1))
        |> drain(dispatch)

      _event ->
        {event, stamp} = Target.capture(state, admitted)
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

    put(state, %{
      order
      | wait: %{key: key, timer: timer, abandon: abandon, resume: nil, finish: nil, command: nil}
    })
  end

  def await(state, _key, _timeout, _abandon), do: state

  @doc "Runs an accepted exact action after input already in the stream, including nested waits."
  @spec enqueue_action(State.t(), continuation()) :: State.t()
  def enqueue_action(%{interaction: %{ordered_input: order}} = state, action) do
    event = {{:held_input, action}, :unbound, order.epoch}
    put(state, %{order | queue: :queue.in(event, order.queue)})
  end

  @type held_step :: {:stream | :unbound, continuation()}

  @doc "Identifies a released document step to distinguish it from new input."
  @spec replaying_document?(State.t(), pid() | nil) :: boolean()
  def replaying_document?(state, buffer),
    do: is_pid(buffer) and state.interaction.ordered_input.replaying_document == buffer

  @doc "Runs a released document step without treating it as newly admitted input."
  @spec replay_document(State.t(), pid(), continuation()) :: State.t()
  def replay_document(%{interaction: %{ordered_input: order}} = state, buffer, step) do
    next = step.(put(state, %{order | replaying_document: buffer}))
    put(next, %{next.interaction.ordered_input | replaying_document: order.replaying_document})
  end

  @doc "Prepends admitted physical steps and exact confirmed actions, outside command expansions."
  @spec prepend_held(State.t(), (State.t() -> boolean()), [held_step()], finish()) :: State.t()
  def prepend_held(%{interaction: %{ordered_input: order}} = state, current?, steps, finish) do
    batch = {:held_batch, current?, steps, finish}
    put(state, %{order | queue: :queue.in_r({batch, :unbound, order.epoch}, order.queue)})
  end

  @spec enqueue_held(State.t(), [held_step()], finish()) :: State.t()
  defp enqueue_held(%{interaction: %{ordered_input: order}} = state, steps, finish) do
    epoch = order.epoch

    held =
      Enum.reduce(steps, :queue.new(), fn {stamp, step}, queue ->
        :queue.in({{:held_input, step}, stamp, epoch}, queue)
      end)

    # Even if a focus/epoch change retires the input, its result still needs one settlement.
    held = :queue.in({{:held_done, finish}, :unbound, epoch}, held)
    put(state, %{order | queue: :queue.join(held, order.queue)})
  end

  @doc "Whether no accepted input is executing, suspended, or queued."
  @spec idle?(State.t()) :: boolean()
  def idle?(%{interaction: %{ordered_input: %{dispatching?: false, wait: nil, queue: queue}}}),
    do: :queue.is_empty(queue)

  def idle?(_state), do: false

  @doc "Whether a command is executing inside the ordered stream."
  @spec dispatching?(State.t()) :: boolean()
  def dispatching?(state), do: state.interaction.ordered_input.dispatching?

  @doc "Returns the exact outstanding reply key, if the stream is suspended."
  @spec waiting_for(State.t()) :: wait_key() | nil
  def waiting_for(%{interaction: %{ordered_input: %{wait: %{key: key}}}}), do: key
  def waiting_for(_state), do: nil

  @doc "Returns whether `Ordered` currently holds an active wait."
  @spec waiting?(State.t()) :: boolean()
  def waiting?(state), do: waiting_for(state) != nil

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

  @doc "Settles an outer command after the entire suspended expansion, including nested replay."
  @spec after_replay(State.t(), finish()) :: State.t()
  def after_replay(state, finish) do
    state
    |> on_settle(fn
      state, :abort -> finish.(state, :abort)
      state, :resume -> state
    end)
    |> continue_replay(&finish_replay(&1, &2, finish))
  end

  @spec finish_replay(State.t(), continuation(), finish()) :: State.t()
  defp finish_replay(state, inner, finish) do
    epoch = state.interaction.ordered_input.epoch
    next = inner.(state)

    cond do
      next.interaction.ordered_input.epoch != epoch -> finish.(next, :abort)
      suspended_replay?(next) -> after_replay(next, finish)
      true -> finish.(next, :resume)
    end
  end

  @doc "Finishes a suspended command after its last reply, before replaying later keys."
  @spec on_settle(State.t(), finish()) :: State.t()
  def on_settle(%{interaction: %{ordered_input: %{wait: wait} = order}} = state, finish) do
    previous = wait.finish

    finish =
      if previous,
        do: fn state, outcome ->
          finish_or_transfer(previous.(state, outcome), finish, outcome)
        end,
        else: finish

    put(state, %{order | wait: %{wait | finish: finish}})
  end

  @doc "Receives the result of a parser operator while its advised core is on the stack."
  @spec observe_command(State.t(), continuation()) :: {command_outcome(), State.t()}
  def observe_command(%{interaction: %{ordered_input: order}} = state, execute) do
    next = execute.(put(state, %{order | command_outcome: :rejected}))
    current = next.interaction.ordered_input

    {current.command_outcome || :rejected,
     put(next, %{current | command_outcome: order.command_outcome})}
  end

  @doc "Reports a parser command's explicit rejection, immediate result or suspension."
  @spec report_command(State.t(), command_outcome()) :: State.t()
  def report_command(%{interaction: %{ordered_input: %{command_outcome: nil}}} = state, _result),
    do: state

  def report_command(%{interaction: %{ordered_input: order}} = state, result),
    do: put(state, %{order | command_outcome: result})

  @doc "Identifies the suspension installed by an advised command's own core."
  @spec claim_command(State.t(), reference()) :: State.t()
  def claim_command(%{interaction: %{ordered_input: %{wait: wait} = order}} = state, ref),
    do: put(state, %{order | wait: %{wait | command: ref}})

  @doc "Whether the command's own core, rather than its advice alone, suspended input."
  @spec command_waiting?(State.t(), reference()) :: boolean()
  def command_waiting?(%{interaction: %{ordered_input: %{wait: %{command: ref}}}}, ref), do: true
  def command_waiting?(_state, _ref), do: false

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

           {outcome, state} = apply.(state)
           state = finish_or_transfer(state, wait.finish, outcome)

           if outcome == :resume and state.interaction.ordered_input.epoch == epoch and
                wait.resume,
              do: state |> track_replay_focus() |> resume_or_transfer(wait.resume),
              else: state
         end)}
    end
  end

  def complete(_state, _key, _apply), do: :unrelated

  @spec finish_or_transfer(State.t(), finish() | nil, outcome()) :: State.t()
  defp finish_or_transfer(state, nil, _outcome), do: state

  defp finish_or_transfer(
         %{interaction: %{ordered_input: %{wait: nil}}} = state,
         finish,
         outcome
       ),
       do: finish.(state, outcome)

  defp finish_or_transfer(state, finish, :resume), do: on_settle(state, finish)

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
  def focus_stamp(state) do
    focus = Target.focus(state)
    order = record_focus(state.interaction.ordered_input, focus)
    {order.focus_epoch, focus}
  end

  @doc "Times out a matching wait, leaving later physical input eligible to run."
  @spec expire(State.t(), wait_key()) :: State.t()
  def expire(%{interaction: %{ordered_input: %{wait: %{key: key}}}} = state, key),
    do: state |> observe_focus() |> abandon(:timeout)

  def expire(state, _key), do: state

  @doc "Aborts an invalid wait without retiring later input from the same owner."
  @spec invalidate_wait(State.t(), wait_key()) :: State.t()
  def invalidate_wait(%{interaction: %{ordered_input: %{wait: %{key: key} = wait}}} = state, key) do
    state |> clear_wait(wait) |> finish_or_transfer(wait.finish, :abort)
  end

  def invalidate_wait(state, _key), do: state

  @doc "Retires an already-dropped wait cleanly without re-running its abandon callback."
  @spec retire_wait(State.t(), wait_key()) :: State.t()
  def retire_wait(%{interaction: %{ordered_input: %{wait: %{key: key} = wait}}} = state, key) do
    state
    |> clear_wait(wait)
    |> retire_epoch()
    |> finish_or_transfer(wait.finish, :abort)
  end

  def retire_wait(state, _key), do: state

  @doc "Retires dependents of a picker transition that failed instead of routing them into the old scope."
  @spec picker_failed(State.t()) :: State.t()
  def picker_failed(state), do: target_failed(state)

  @doc "Retires queued input when its target died before the Editor received the close notification."
  @spec target_failed(State.t()) :: State.t()
  def target_failed(state) do
    state
    |> retire_epoch()
    |> MingaEditor.ChangeTracking.abort_replay()
    |> MingaEditor.MacroReplay.abort()
  end

  @doc "Recognizes a focus change outside the stream, even if a later call switches back."
  @spec observe_focus(State.t()) :: State.t()
  def observe_focus(%{interaction: %{ordered_input: %{focus: nil}}} = state), do: state

  def observe_focus(%{interaction: %{ordered_input: %{focus: expected} = order}} = state) do
    case Target.focus(state) do
      ^expected -> state
      actual -> state |> put(record_focus(order, actual)) |> retire_epoch() |> abandon(:stale)
    end
  end

  @doc "Retires input stamped for an old native responder without abandoning the same editor wait."
  @spec observe_native_handoff(State.t(), State.t()) :: State.t()
  def observe_native_handoff(%{interaction: %{ordered_input: %{wait: nil}}} = state, _previous),
    do: state

  def observe_native_handoff(%{interaction: %{ordered_input: order}} = state, previous) do
    case {order.focus, Target.focus(state)} do
      {{shell, tab, pane, buffer, scope, _} = old, {shell, tab, pane, buffer, scope, _} = next}
      when old != next ->
        if Target.focus(previous) == old,
          do: state |> put(record_focus(order, next)) |> retire_epoch(),
          else: state

      _other ->
        state
    end
  end

  @doc "Retires a closed focus owner before its successor can release parked input."
  @spec observe_closed_focus(State.t()) :: State.t()
  def observe_closed_focus(%{interaction: %{ordered_input: order}} = state) do
    if Target.closed?(order.focus, state), do: observe_focus(state), else: state
  end

  @doc "Runs the eligible tail until empty or another wait starts."
  @spec drain(State.t(), dispatch()) :: State.t()
  def drain(%{interaction: %{ordered_input: %{wait: nil} = order}} = state, dispatch) do
    case :queue.out(order.queue) do
      {{:value, {event, stamp, epoch}}, queue} ->
        state = put(state, %{order | queue: queue})

        current_epoch? = epoch == order.epoch

        state =
          if Target.current?(state, event, stamp, current_epoch?),
            do: run(state, &dispatch_queued(event, &1, current_epoch?, dispatch)),
            else: state

        drain(state, dispatch)

      {:empty, _queue} ->
        state
    end
  end

  def drain(state, _dispatch), do: state

  @spec dispatch_queued(tuple(), State.t(), boolean(), dispatch()) :: State.t()
  defp dispatch_queued({:held_batch, current?, steps, finish}, state, current_epoch?, _dispatch) do
    if current_epoch? and current?.(state) do
      enqueue_held(state, steps, finish)
    else
      exact = Enum.filter(steps, &match?({:unbound, _}, &1))
      enqueue_held(state, exact, fn current, _ -> finish.(current, :abort) end)
    end
  end

  defp dispatch_queued({:held_input, step}, state, _current_epoch?, _dispatch), do: step.(state)

  defp dispatch_queued({:held_done, finish}, state, current_epoch?, _dispatch),
    do: finish.(state, if(current_epoch?, do: :resume, else: :abort))

  defp dispatch_queued(event, state, _current_epoch?, dispatch), do: dispatch.(event, state)

  @spec run(State.t(), continuation()) :: State.t()
  defp run(state, action) do
    order = state.interaction.ordered_input
    was_dispatching? = order.dispatching?
    next = action.(put(state, %{order | dispatching?: true}))
    current = next.interaction.ordered_input

    current =
      if current.focus || current.wait,
        do: record_focus(current, Target.focus(next)),
        else: current

    next = put(next, %{current | dispatching?: was_dispatching?})

    # A transition can retire its closed owner before releasing input for the new owner.
    if current.epoch == order.epoch and not :queue.is_empty(current.queue) and
         Target.closed?(order.focus, next),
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

  defp abandon(%{interaction: %{ordered_input: %{wait: wait}}} = state, reason) do
    state = wait.abandon.(clear_wait(state, wait), reason)
    finish_or_transfer(state, wait.finish, :abort)
  end

  @spec clear_wait(State.t(), wait()) :: State.t()
  defp clear_wait(%{interaction: %{ordered_input: order}} = state, wait) do
    Process.cancel_timer(wait.timer)
    put(state, %{order | wait: nil})
  end

  @spec put(State.t(), t()) :: State.t()
  defp put(state, order),
    do: %{state | interaction: Interaction.put_ordered_input(state.interaction, order)}
end
