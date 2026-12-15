defmodule Minga.Buffer.EffectAdmission do
  @moduledoc "Owns the one-shot gate and delivers the effect owner's outcome to the Session."

  alias Minga.Buffer.CancellationGate
  alias Minga.Buffer.FileMutation.Admission

  @spec new(
          pid(),
          String.t(),
          pid(),
          Admission.effect(),
          Admission.cursor_turn(),
          :atomics.atomics_ref() | nil,
          String.t() | nil
        ) ::
          Admission.t()
  def new(
        session,
        call,
        owner,
        effect,
        cursor_turn \\ new_cursor_turn(),
        turn_gate \\ nil,
        task_id \\ nil
      ),
      do: %Admission{
        gate: :atomics.new(1, []),
        session: session,
        call: call,
        ref: make_ref(),
        owner: owner,
        effect: effect,
        cursor_turn: cursor_turn,
        turn_gate: turn_gate,
        task_id: task_id
      }

  @doc "Creates a revocable cursor generation shared by all admitted effects of a turn."
  @spec new_cursor_turn() :: Admission.cursor_turn()
  def new_cursor_turn, do: {System.unique_integer([:positive, :monotonic]), :atomics.new(1, [])}

  @doc "Retires the cursor generation without cancelling writes that have already committed."
  @spec retire_cursor_turn(Admission.cursor_turn() | nil) :: :ok
  def retire_cursor_turn(nil), do: :ok
  def retire_cursor_turn({_generation, gate}), do: :atomics.put(gate, 1, 1)

  @doc "Returns the edit's cursor generation only while its owning turn can still show a cursor."
  @spec cursor_generation(Admission.t() | nil) :: pos_integer() | nil
  def cursor_generation(nil), do: System.unique_integer([:positive, :monotonic])

  def cursor_generation(%Admission{session: session, cursor_turn: {generation, gate}}) do
    if Process.alive?(session) and :atomics.get(gate, 1) == 0, do: generation
  end

  @doc "Claims the effect in its owner, immediately before the write or command dispatch."
  @spec claim(Admission.t() | nil) :: :ok | {:error, :stopped}
  def claim(nil), do: :ok

  def claim(%Admission{gate: gate, owner: owner} = admission) when owner == self() do
    if CancellationGate.cancelled_admission?(admission) do
      _ = :atomics.compare_exchange(gate, 1, 0, 2)
      {:error, :stopped}
    else
      case :atomics.compare_exchange(gate, 1, 0, 1) do
        :ok -> :ok
        2 -> {:error, :stopped}
      end
    end
  end

  @doc "Fences an unclaimed effect. Only an already claimed effect owes the Session a receipt."
  @spec seal(Admission.t()) :: :claimed | :not_claimed
  def seal(%Admission{gate: gate}) do
    case :atomics.compare_exchange(gate, 1, 0, 2) do
      1 -> :claimed
      _ -> :not_claimed
    end
  end

  @doc "Whether the owner could have changed disk before it disappeared."
  @spec claimed?(Admission.t() | nil) :: boolean()
  def claimed?(nil), do: false
  def claimed?(%Admission{gate: gate}), do: :atomics.get(gate, 1) == 1

  @doc "Delivers the owner's outcome independently of the tool worker."
  @spec settled(Admission.t() | nil, Admission.outcome()) :: :ok
  def settled(nil, _outcome), do: :ok

  def settled(%Admission{owner: owner} = admission, outcome) when owner == self() do
    send(admission.session, {:live_effect_settled, admission.call, admission.ref, outcome})
    :ok
  end
end
