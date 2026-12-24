defmodule Minga.RenderModel.UI.Onboarding.Step do
  @moduledoc false
  @type t :: %__MODULE__{
          id: String.t(),
          label: String.t(),
          subtitle: String.t(),
          completed?: boolean()
        }
  defstruct id: "", label: "", subtitle: "", completed?: false
end
