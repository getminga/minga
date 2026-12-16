defmodule Minga.Mode.EvalState do
  @moduledoc """
  FSM state for Eval (`SPC ;`) mode.

  Carries the eval input string typed so far, plus the standard
  count/leader fields.
  """

  defstruct input: "",
            count: nil

  @type t :: %__MODULE__{
          input: String.t(),
          count: non_neg_integer() | nil
        }
end
