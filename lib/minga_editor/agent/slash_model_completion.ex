defmodule MingaEditor.Agent.SlashModelCompletion do
  @moduledoc "Discovers model argument candidates outside the Editor, once per active completion."
  @behaviour MingaEditor.Effect

  alias MingaAgent.Session
  alias MingaEditor.Agent.SlashCommand
  alias MingaEditor.Commands.AgentSubStates
  alias MingaEditor.Effect.{Outcome, Policy, Request}
  alias MingaEditor.EffectScheduler
  alias MingaEditor.State, as: EditorState

  @enforce_keys [:session]
  defstruct [:session]

  @type t :: %__MODULE__{session: pid()}

  @doc "Schedules inventory discovery and returns the exact request identity."
  @spec request(EditorState.t(), pid()) :: {:ok, Request.id()} | :error
  def request(%EditorState{effect_scheduler: nil}, _session), do: :error

  def request(%EditorState{effect_scheduler: scheduler}, session) do
    request =
      Request.new(
        %__MODULE__{session: session},
        {:slash_model_completion, session},
        Policy.latest_wins()
      )

    case EffectScheduler.schedule(scheduler, request) do
      {:ok, _id, _disposition} -> {:ok, request.id}
      {:error, _reason} -> :error
    end
  catch
    :exit, _reason -> :error
  end

  @impl true
  @spec run(t()) :: {:ok, {[map()], :atomics.atomics_ref() | nil}} | {:error, term()}
  def run(%__MODULE__{session: session}) when node(session) == node() do
    # minga:allow-blocking — discovery runs in the scheduler worker.
    with {:ok, candidates, _notice, validity} <- Session.discover_available_models(session) do
      {:ok, {SlashCommand.model_entries(candidates), validity}}
    end
  catch
    :exit, reason -> {:error, reason}
  end

  def run(%__MODULE__{session: session}) do
    # minga:allow-blocking — remote inventory reads run in the scheduler worker.
    with {:ok, candidates} <- Session.get_available_models(session) do
      {:ok, {SlashCommand.model_entries(candidates), nil}}
    end
  catch
    :exit, reason -> {:error, reason}
  end

  @impl true
  @spec apply(EditorState.t(), Outcome.t()) :: {EditorState.t(), Outcome.t()}
  def apply(
        state,
        %Outcome{
          value: {:completed, {entries, validity}},
          request: %{effect: %{session: session}}
        } = outcome
      ) do
    entries =
      if is_nil(validity) or Session.model_discovery_current?(session, validity),
        do: entries,
        else: []

    finish(state, outcome, entries)
  end

  def apply(state, %Outcome{value: {status, _reason}} = outcome)
      when status in [:failed, :canceled],
      do: finish(state, outcome, [])

  def apply(state, %Outcome{} = outcome), do: {state, outcome}

  @spec finish(EditorState.t(), Outcome.t(), [map()]) :: {EditorState.t(), Outcome.t()}
  defp finish(state, %Outcome{request: %{id: id, effect: %{session: session}}} = outcome, entries) do
    case AgentSubStates.finish_model_lookup(state, session, id, entries) do
      {:ok, updated} -> {updated, outcome}
      :stale -> {state, Outcome.stale(outcome, :model_argument_changed)}
    end
  end

  @impl true
  @spec render?(Outcome.t()) :: boolean()
  def render?(%Outcome{value: {:completed, _entries}}), do: true
  def render?(%Outcome{}), do: false
end
