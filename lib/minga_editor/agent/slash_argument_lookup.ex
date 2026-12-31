defmodule MingaEditor.Agent.SlashArgumentLookup do
  @moduledoc "Shared scheduling and outcome application for worker-backed slash argument lookups."

  alias MingaEditor.Effect.{Outcome, Request}
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Remote.SessionClient
  alias MingaEditor.State, as: EditorState

  @type finisher ::
          (EditorState.t(), pid(), Request.id(), term() ->
             {:ok, EditorState.t()} | {:stale, EditorState.t()})

  @doc "Admits a slash argument lookup without blocking on disk or a remote Session."
  @spec admit(EditorState.t(), Request.t()) :: :ok | :error
  def admit(%EditorState{effect_scheduler: nil}, _request), do: :error

  def admit(%EditorState{effect_scheduler: scheduler} = state, request) do
    request =
      if request.effect.remote? do
        session = request.effect.session
        Request.for_session(request, session, SessionClient.driver(state, session))
      else
        request
      end

    case EffectScheduler.schedule(scheduler, request) do
      {:ok, _id, _disposition} -> :ok
      {:error, _reason} -> :error
    end
  catch
    :exit, _reason -> :error
  end

  @doc "Applies a settled lookup outcome through `finisher`, marking stale results with `stale_reason`."
  @spec apply(EditorState.t(), Outcome.t(), finisher(), atom()) ::
          {EditorState.t(), Outcome.t()}
  def apply(state, %Outcome{value: {:completed, result}} = outcome, finisher, stale_reason),
    do: finish(state, outcome, result, finisher, stale_reason)

  def apply(state, %Outcome{value: {status, _reason}} = outcome, finisher, stale_reason)
      when status in [:failed, :canceled],
      do: finish(state, outcome, :unavailable, finisher, stale_reason)

  def apply(state, %Outcome{} = outcome, _finisher, _stale_reason), do: {state, outcome}

  @spec finish(EditorState.t(), Outcome.t(), term(), finisher(), atom()) ::
          {EditorState.t(), Outcome.t()}
  defp finish(
         state,
         %Outcome{request: %{id: id, effect: %{session: session}}} = outcome,
         result,
         finisher,
         stale_reason
       ) do
    case finisher.(state, session, id, result) do
      {:ok, state} -> {state, outcome}
      {:stale, state} -> {state, Outcome.stale(outcome, stale_reason)}
    end
  end
end
