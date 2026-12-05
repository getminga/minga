defmodule MingaEditor.Shell.Traditional.SpaceLeader do
  @moduledoc """
  Pure lifecycle owner for the TUI CUA space-leader timeout window.

  Each installation advances a generation. Timeout delivery carries that
  generation, so cancellation and replacement remain safe even when an old
  timer message is already in the Editor mailbox.

  The window records an inserted space's buffer, a selection awaiting a literal space, or nil when the focused surface took no text.

  The GUI path has no window: the frontend holds SPC, sends it as an ordinary key when the hold outlasts its grace period, and sends a retract with the next key. `held_space` records where that ordinary space went, independently of the TUI window, until the next key consumes or clears it.
  """

  alias MingaEditor.Input.CUA.SpaceTarget

  @type generation :: non_neg_integer()
  @type target :: pid() | MingaEditor.Input.DocumentSelection.t() | nil
  @type t :: %__MODULE__{
          pending: boolean(),
          generation: generation(),
          timer: reference() | nil,
          target: target(),
          held_space: SpaceTarget.held() | nil
        }

  defstruct pending: false, generation: 0, timer: nil, target: nil, held_space: nil

  @doc "Begins a new pending leader window for its original editing target."
  @spec begin(t(), target()) :: {generation(), t()}
  def begin(%__MODULE__{} = leader, target) do
    generation = leader.generation + 1

    {generation, %__MODULE__{pending: true, generation: generation, target: target}}
  end

  @doc "Records the timer handle only for the current pending generation."
  @spec install_timer(t(), generation(), reference()) :: t()
  def install_timer(
        %__MODULE__{pending: true, generation: generation} = leader,
        generation,
        timer
      )
      when is_reference(timer),
      do: %{leader | timer: timer}

  def install_timer(%__MODULE__{} = leader, _generation, _timer), do: leader

  @doc "Expires only the current pending generation."
  @spec expire(t(), generation()) :: {:expired | :stale, t()}
  def expire(%__MODULE__{pending: true, generation: generation} = leader, generation),
    do: {:expired, reset(leader)}

  def expire(%__MODULE__{} = leader, _generation), do: {:stale, leader}

  @doc "Cancels or consumes the current pending window without changing identity."
  @spec reset(t()) :: t()
  def reset(%__MODULE__{} = leader),
    do: %{leader | pending: false, timer: nil, target: nil}

  @doc "Returns whether a space-leader window is pending."
  @spec pending?(t()) :: boolean()
  def pending?(%__MODULE__{pending: pending}), do: pending

  @doc "Returns the text target of the current space gesture."
  @spec target(t()) :: target()
  def target(%__MODULE__{target: target}), do: target

  @doc "Returns the timer handle for best-effort cancellation by a handler."
  @spec timer(t()) :: reference() | nil
  def timer(%__MODULE__{timer: timer}), do: timer

  @doc "Records where a frontend-sent space went, or nil when the last key was not a space."
  @spec hold_space(t(), SpaceTarget.held() | nil) :: t()
  def hold_space(%__MODULE__{} = leader, target), do: %{leader | held_space: target}

  @doc "Returns where the last frontend-sent space went, or nil."
  @spec held_space(t()) :: SpaceTarget.held() | nil
  def held_space(%__MODULE__{held_space: target}), do: target
end
