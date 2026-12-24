defmodule Minga.RenderModel.UI.Onboarding.FontOption do
  @moduledoc false
  @type t :: %__MODULE__{
          name: String.t(),
          bundled?: boolean(),
          installed?: boolean(),
          selected?: boolean()
        }
  defstruct name: "", bundled?: false, installed?: false, selected?: false
end
