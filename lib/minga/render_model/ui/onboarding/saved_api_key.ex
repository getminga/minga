defmodule Minga.RenderModel.UI.Onboarding.SavedApiKey do
  @moduledoc false

  @type t :: %__MODULE__{
          provider_id: String.t(),
          provider_label: String.t(),
          masked_value: String.t()
        }

  defstruct provider_id: "",
            provider_label: "",
            masked_value: ""
end
