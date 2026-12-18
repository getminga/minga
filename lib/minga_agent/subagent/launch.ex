defmodule MingaAgent.Subagent.Launch do
  @moduledoc "Exact runner ownership for one prepare attempt at a hosting SessionManager."

  @enforce_keys [:ref, :parent, :runner, :child_id, :run_seq]
  defstruct @enforce_keys ++ [:manager, :child]

  @type t :: %__MODULE__{
          ref: reference(),
          parent: pid(),
          runner: pid(),
          child_id: String.t(),
          run_seq: pos_integer(),
          manager: pid() | nil,
          child: pid() | nil
        }

  @doc "Names a new attempt. A fallback gets a different reference even for the same child run."
  @spec new(pid(), String.t(), pos_integer()) :: t()
  def new(parent, id, seq) do
    %__MODULE__{ref: make_ref(), parent: parent, runner: self(), child_id: id, run_seq: seq}
  end

  @doc "Binds a prepared child to its hosting manager and exact Session process."
  @spec prepared(t(), pid(), pid()) :: t()
  def prepared(%__MODULE__{} = launch, manager, child),
    do: %{launch | manager: manager, child: child}
end
