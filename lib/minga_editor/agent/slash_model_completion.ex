defmodule MingaEditor.Agent.SlashModelCompletion do
  @moduledoc "Worker-only model lookup for a slash argument whose Session has no local resident snapshot."
  @behaviour MingaEditor.Effect

  alias MingaAgent.Session
  alias MingaEditor.Agent.SlashCommand
  alias MingaEditor.Commands.AgentSubStates
  alias MingaEditor.Effect.{Outcome, Policy, Request}
  alias MingaEditor.EffectScheduler
  alias MingaEditor.State, as: EditorState

  @enforce_keys [:session, :remote?]
  defstruct [:session, :remote?]

  @type t :: %__MODULE__{session: pid(), remote?: boolean()}
  @type result :: {[SlashCommand.model_entry()], pos_integer() | nil}

  @doc "Builds a latest-wins request scoped to the authoritative Session."
  @spec request(pid(), boolean()) :: Request.t()
  def request(session, remote?) do
    request =
      Request.new(
        %__MODULE__{session: session, remote?: remote?},
        {:slash_model_completion, session},
        Policy.latest_wins()
      )

    if remote?, do: Request.remote(request, node(session)), else: request
  end

  @doc "Admits the lookup without blocking on the Session or provider."
  @spec admit(EditorState.t(), Request.t()) :: :ok | :error
  def admit(%EditorState{effect_scheduler: nil}, _request), do: :error

  def admit(%EditorState{effect_scheduler: scheduler} = state, request) do
    request =
      if request.effect.remote? do
        session = request.effect.session

        Request.for_session(
          request,
          session,
          MingaEditor.Remote.SessionClient.driver(state, session)
        )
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

  @impl true
  @spec run(t()) :: {:ok, result()} | {:error, term()}
  def run(%__MODULE__{session: session, remote?: true}) do
    # minga:allow-blocking — reads the authoritative remote snapshot in the scheduler worker.
    case Session.remote_cached_available_models(session) do
      {:ok, candidates, _notice, revision} ->
        {:ok, {SlashCommand.model_entries(candidates), revision}}

      :unavailable ->
        legacy_entries(session)
    end
  catch
    :exit, reason -> {:error, reason}
  end

  def run(%__MODULE__{session: session}), do: legacy_entries(session)

  @spec legacy_entries(pid()) :: {:ok, result()} | {:error, term()}
  defp legacy_entries(session) do
    # minga:allow-blocking — only scheduler workers call the legacy backend query.
    with {:ok, candidates} <- Session.get_available_models(session) do
      {:ok, {SlashCommand.model_entries(candidates), nil}}
    end
  catch
    :exit, reason -> {:error, reason}
  end

  @impl true
  @spec apply(EditorState.t(), Outcome.t()) :: {EditorState.t(), Outcome.t()}
  def apply(state, %Outcome{value: {:completed, entries}} = outcome),
    do: finish(state, outcome, entries)

  def apply(state, %Outcome{value: {status, _reason}} = outcome)
      when status in [:failed, :canceled],
      do: finish(state, outcome, :unavailable)

  def apply(state, %Outcome{} = outcome), do: {state, outcome}

  @spec finish(EditorState.t(), Outcome.t(), result() | :unavailable) ::
          {EditorState.t(), Outcome.t()}
  defp finish(state, %Outcome{request: %{id: id, effect: %{session: session}}} = outcome, entries) do
    case AgentSubStates.finish_model_lookup(state, session, id, entries) do
      {:ok, state} -> {state, outcome}
      {:stale, state} -> {state, Outcome.stale(outcome, :model_argument_changed)}
    end
  end

  @impl true
  @spec render?(Outcome.t()) :: boolean()
  def render?(%Outcome{value: {:completed, _entries}}), do: true
  def render?(%Outcome{}), do: false
end
