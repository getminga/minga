defmodule Minga.RenderModel.UI.Onboarding.KeyHint do
  @moduledoc false

  alias Minga.RenderModel.UI.Onboarding.Token

  @type t :: %__MODULE__{
          key: String.t(),
          label: String.t(),
          tone: Token.tone()
        }

  defstruct key: "", label: "", tone: :none
end
