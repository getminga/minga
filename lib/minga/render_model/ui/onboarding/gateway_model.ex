defmodule Minga.RenderModel.UI.Onboarding.GatewayModel do
  @moduledoc false

  @type t :: %__MODULE__{
          id: String.t(),
          selected?: boolean(),
          tools?: boolean(),
          context_window: non_neg_integer(),
          max_output: non_neg_integer()
        }

  defstruct id: "",
            selected?: false,
            tools?: false,
            context_window: 0,
            max_output: 0
end
