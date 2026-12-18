defmodule MingaEditor.Shell.Traditional.TaskRejectWrite do
  @moduledoc "Confirmed task writes await their exact Buffer receipts without an Editor deadline."

  @behaviour MingaEditor.Effect

  alias Minga.Buffer.CancellationGate
  alias Minga.Buffer.TaskReject
  alias Minga.Buffer.TextSnapshot
  alias MingaEditor.Commands.BufferManagement
  alias MingaEditor.Effect.{Outcome, Policy, Request}
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Shell.Traditional.RejectWorkflow
  alias MingaEditor.State, as: EditorState

  @enforce_keys [:halt, :job, :owner]
  defstruct @enforce_keys

  @typep job ::
           {:save, TaskReject.offer(), TextSnapshot.identity(), keyword(),
            BufferManagement.save_then()}
           | {:decide, [TaskReject.entry()], TaskReject.offer() | nil, [TaskReject.option()],
              [TaskReject.result()], RejectWorkflow.task_context()}
  @typep t :: %__MODULE__{halt: CancellationGate.task_halt() | nil, job: job(), owner: pid()}

  @doc "Starts the next serial confirmed write phase. No observation timeout applies."
  @spec schedule(EditorState.t(), CancellationGate.task_halt() | nil, job()) ::
          :ok | {:error, :write_not_started | :write_outcome_unconfirmed}
  def schedule(state, halt, job) do
    effect = %__MODULE__{halt: halt, job: job, owner: self()}
    request = Request.new(effect, {__MODULE__, make_ref()}, Policy.fifo(1))

    case EffectScheduler.schedule(state.effect_scheduler, request) do
      {:ok, _, _} -> :ok
      {:error, _reason} -> {:error, :write_not_started}
    end
  catch
    :exit, _reason -> {:error, :write_outcome_unconfirmed}
  end

  @impl true
  @spec run(t()) :: {:ok, term()}
  def run(%__MODULE__{job: {:save, offer, snapshot, opts, _then}, halt: halt, owner: owner}) do
    step = CancellationGate.reject_step(halt, owner)
    {:ok, BufferManagement.run_task_reject_save(offer, snapshot, opts, step)}
  end

  def run(%__MODULE__{job: {:decide, entries, last, opts, _held, _context}} = effect) do
    {:ok, TaskReject.decide_confirmed(entries, last, opts, {effect.owner, effect.halt})}
  end

  @impl true
  @spec apply(EditorState.t(), Outcome.t()) :: {EditorState.t(), Outcome.t()}
  def apply(state, %Outcome{request: %{effect: effect}} = outcome) do
    if Outcome.terminal?(outcome) and
         CancellationGate.task_halt_current?(effect.halt, effect.owner) do
      {settle(state, effect, outcome.value), outcome}
    else
      {state, outcome}
    end
  end

  @spec settle(EditorState.t(), t(), Outcome.value()) :: EditorState.t()
  defp settle(state, %{job: {:save, offer, _snapshot, _opts, then}}, {:completed, result}) do
    BufferManagement.finish_task_reject_save(state, offer.buffer, then, result)
  end

  defp settle(state, %{job: {:decide, _, _, _, held, context}}, {:completed, results}) do
    RejectWorkflow.task_rejected(state, context, results ++ held)
  end

  defp settle(state, effect, _failure), do: RejectWorkflow.task_write_lost(state, effect.halt)

  @impl true
  @spec render?(Outcome.t()) :: boolean()
  def render?(outcome), do: Outcome.terminal?(outcome)
end
