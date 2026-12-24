defmodule Minga.RenderModel.UI.Onboarding.EditingModelOption do
  @moduledoc false

  alias Minga.RenderModel.UI.Onboarding.KeyHint

  @type t :: %__MODULE__{
          id: :vim | :cua,
          title: String.t(),
          badge: String.t(),
          description: String.t(),
          selected?: boolean(),
          hints: [KeyHint.t()]
        }

  defstruct id: :vim,
            title: "",
            badge: "",
            description: "",
            selected?: false,
            hints: []
end
