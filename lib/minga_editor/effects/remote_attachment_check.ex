defmodule MingaEditor.Effects.RemoteAttachmentCheck do
  @moduledoc "Rechecks a selected destination off the Editor mailbox after delivery of a staged driver."
  @behaviour MingaEditor.Effect

  alias Minga.Distribution.ConnectionManager
  alias MingaEditor.Agent.ConversationRestore
  alias MingaEditor.Effect.{Outcome, Policy, Request}
  alias MingaEditor.EffectScheduler
  alias MingaEditor.State
  alias MingaEditor.State.Remote

  @enforce_keys [:row, :client, :driver]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          row: ConnectionManager.destination(),
          client: {pid(), pos_integer()},
          driver: pid()
        }

  @spec schedule(State.t(), Outcome.t(), ConnectionManager.destination()) ::
          {:ok, State.t()} | :error
  def schedule(state, candidate, row) do
    {:completed, {%{remote_driver: %{pid: driver}}, _}} = candidate.value
    client = {self(), candidate.request.effect.activation.offer}

    request =
      Request.new(
        %__MODULE__{row: row, client: client, driver: driver},
        {:confirm, candidate.request.resource},
        Policy.latest_wins(),
        timeout_ms: 5_000
      )
      |> Request.remote(row.node)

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
  @spec run(t()) :: {:ok, Minga.Distribution.AttachmentGrant.t()} | {:error, term()}
  def run(%__MODULE__{row: row, client: client, driver: driver}),
    do: ConnectionManager.reserve(row, client, driver)

  @impl true
  @spec apply(State.t(), Outcome.t()) :: {State.t(), Outcome.t()}
  def apply(state, outcome) do
    if Outcome.terminal?(outcome) do
      {candidate, remote} = Remote.take_confirmation(state.remote, outcome.request.id)
      state = %{state | remote: remote}

      {ConversationRestore.confirm(state, candidate, outcome.value), outcome}
    else
      {state, outcome}
    end
  end

  @impl true
  @spec render?(Outcome.t()) :: boolean()
  def render?(outcome), do: Outcome.terminal?(outcome)
end
