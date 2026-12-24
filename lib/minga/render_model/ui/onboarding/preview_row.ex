defmodule Minga.RenderModel.UI.Onboarding.PreviewRow do
  @moduledoc false
  @type t :: %__MODULE__{description: String.t(), key: String.t()}
  defstruct description: "", key: ""
end
