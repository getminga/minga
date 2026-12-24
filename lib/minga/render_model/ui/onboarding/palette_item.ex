defmodule Minga.RenderModel.UI.Onboarding.PaletteItem do
  @moduledoc false
  @type t :: %__MODULE__{label: String.t(), key: String.t(), muted?: boolean()}
  defstruct label: "", key: "", muted?: false
end
