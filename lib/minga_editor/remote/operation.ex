defmodule MingaEditor.Remote.Operation do
  @moduledoc "Editor-generation ownership of remote requests. Only the exact admitted continuation receives a reply."
  alias Minga.Distribution.Work
  alias MingaEditor.State
  alias MingaEditor.State.Remote
  alias MingaEditor.Remote.SessionClient
  alias MingaEditor.Effect.{Outcome, Request}

  @callback remote_result(State.t(), term(), term()) :: State.t()

  @spec start(State.t(), Work.target(), module(), term(), (-> term()), keyword()) :: State.t()
  def start(state, target, handler, context, work, opts \\ []) do
    case Work.start(target, :editor, work, opts) do
      {:ok, ref} -> %{state | remote: Remote.track(state.remote, ref, handler, context, target)}
      {:error, _} = error -> handler.remote_result(state, context, error)
    end
  end

  @spec session(State.t(), pid(), module(), term(), (-> term()), keyword()) :: State.t()
  def session(state, session, handler, context, work, opts \\ []) do
    driver = SessionClient.driver(state, session)
    target = if driver, do: driver.destination || node(session), else: node(session)
    start(state, target, __MODULE__, {session, driver, handler, context}, work, opts)
  end

  @spec remote_result(State.t(), term(), term()) :: State.t()
  def remote_result(state, {session, driver, handler, context}, result) do
    if driver == SessionClient.driver(state, session),
      do: handler.remote_result(state, context, result),
      else: state
  end

  @doc "Registers the one admitted candidate for a host resource, including the endpoint that authorized it."
  @spec track_effect(State.t(), Request.t(), Work.target()) :: State.t()
  def track_effect(state, request, target) do
    %{state | remote: Remote.put_effect(state.remote, request.resource, request.id, target)}
  end

  @spec finish_effect(State.t(), Outcome.t(), (State.t() -> State.t())) ::
          {State.t(), Outcome.t()}
  def finish_effect(state, %Outcome{request: %{resource: key, id: id}} = outcome, install) do
    case state.remote.effects[key] do
      {^id, target} ->
        if Outcome.terminal?(outcome) do
          next = %{state | remote: Remote.finish_effect(state.remote, key)}
          finish_current(next, outcome, target, install)
        else
          {state, outcome}
        end

      _ ->
        {state, Outcome.stale(outcome, :superseded)}
    end
  end

  defp finish_current(state, outcome, target, install) do
    if Work.current?(target),
      do: {install.(state), outcome},
      else:
        {retire_effect(state, outcome.request.resource), Outcome.stale(outcome, :disconnected)}
  end

  defp retire_effect(state, {:remote_upgrade, name}) do
    %{state | feedback: MingaEditor.State.Feedback.finish_remote_upgrade(state.feedback, name)}
  end

  defp retire_effect(state, _), do: state

  @spec complete(State.t(), reference(), term()) :: State.t()
  def complete(state, ref, result) do
    case Remote.take(state.remote, ref) do
      {nil, _} ->
        state

      {{handler, context, target}, remote} ->
        result =
          if is_nil(target) or Work.current?(target), do: result, else: {:error, :disconnected}

        handler.remote_result(%{state | remote: remote}, context, result)
    end
  end
end
