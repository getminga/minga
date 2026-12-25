defmodule Minga.RenderModel.UI.Onboarding.FinishResult do
  @moduledoc false

  @type phase :: :idle | :running | :completed | :failed
  @type apply_outcome ::
          :pending | :applied | :rejected | :partially_applied | :saved_for_next_launch

  @type t :: %__MODULE__{
          phase: phase(),
          apply_outcome: apply_outcome(),
          status_text: String.t(),
          recovery_text: String.t(),
          restart_summary: String.t(),
          can_retry?: boolean(),
          can_open_home?: boolean(),
          can_continue_to_home?: boolean()
        }

  defstruct phase: :idle,
            apply_outcome: :pending,
            status_text: "",
            recovery_text: "",
            restart_summary: "",
            can_retry?: false,
            can_open_home?: false,
            can_continue_to_home?: false
end
