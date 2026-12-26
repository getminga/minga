defmodule Minga.RenderModel.UI.Onboarding.FinishTask do
  @moduledoc "One ordered `ON FINISH` checklist row in `gui_onboarding` (`0xBE`)."

  @type status ::
          :pending
          | :running
          | :done
          | :background
          | :saved_for_next_launch
          | :blocked
          | :failed

  @type t :: %__MODULE__{
          id: String.t(),
          label: String.t(),
          status: status(),
          detail: String.t()
        }

  @enforce_keys [:id, :label]
  defstruct id: "",
            label: "",
            status: :pending,
            detail: ""
end
