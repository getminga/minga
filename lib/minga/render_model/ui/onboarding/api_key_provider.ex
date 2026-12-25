defmodule Minga.RenderModel.UI.Onboarding.ApiKeyProvider do
  @moduledoc false

  @type t :: %__MODULE__{
          id: String.t(),
          label: String.t(),
          placeholder: String.t()
        }

  defstruct id: "",
            label: "",
            placeholder: ""
end
