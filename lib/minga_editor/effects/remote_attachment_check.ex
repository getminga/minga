defmodule MingaEditor.Effects.RemoteAttachmentCheck do
  @moduledoc "Rechecks a selected destination off the Editor mailbox after delivery of a staged driver."
  @behaviour MingaEditor.Effect

  alias Minga.Distribution.ConnectionManager
  alias MingaEditor.Agent.ConversationRestore
  alias MingaEditor.Effect.{Outcome, Policy, Request}
  alias MingaEditor.EffectScheduler
  alias MingaEditor.State
  alias MingaEditor.State.Remote

  @enforce_keys [:row]
  defstruct [:row]

  @type t :: %__MODULE__{row: ConnectionManager.destination()}

  @spec schedule(State.t(), Outcome.t(), ConnectionManager.destination()) ::
          {:ok, State.t()} | :error
  def schedule(state, candidate, row) do
    request =
      Request.new(
        %__MODULE__{row: row},
        {:confirm, candidate.request.resource},
        Policy.latest_wins(),
        timeout_ms: 5_000
      )

    case EffectScheduler.schedule(state.effect_scheduler, request) do
      {:ok, _, _} ->
        # Keep the snapshot and private driver in the Editor, not in the registry worker.
        remote = Remote.await_confirmation(state.remote, request.id, candidate)
        {:ok, %{state | remote: remote}}

      {:error, _} ->
        :error
    end
  end

  @impl true
  @spec run(t()) :: {:ok, :current} | {:error, :destination_changed}
  def run(%__MODULE__{row: row}) do
    with :ok <- ConnectionManager.revalidate(row), do: {:ok, :current}
  end

  @impl true
  @spec apply(State.t(), Outcome.t()) :: {State.t(), Outcome.t()}
  def apply(state, outcome) do
    if Outcome.terminal?(outcome) do
      {candidate, remote} = Remote.take_confirmation(state.remote, outcome.request.id)
      state = %{state | remote: remote}

      {ConversationRestore.confirm(state, candidate, outcome.value == {:completed, :current}),
       outcome}
    else
      {state, outcome}
    end
  end

  @impl true
  @spec render?(Outcome.t()) :: boolean()
  def render?(outcome), do: Outcome.terminal?(outcome)
end
