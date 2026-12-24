defmodule Minga.RenderModel.UI.Onboarding.ThemeOption do
  @moduledoc false
  @type t :: %__MODULE__{
          id: String.t(),
          label: String.t(),
          description: String.t(),
          selected?: boolean()
        }
  defstruct id: "", label: "", description: "", selected?: false
end
