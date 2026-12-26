defmodule Minga.RenderModel.UI.Onboarding.ExtensionOption do
  @moduledoc "One optional editor extension row on Step 5 (`Extras`) of `gui_onboarding` (`0xBE`)."

  @type t :: %__MODULE__{
          id: String.t(),
          label: String.t(),
          recommended?: boolean(),
          selected?: boolean(),
          supports_hex?: boolean(),
          supported_sources_note: String.t()
        }

  @enforce_keys [:id, :label]
  defstruct id: "",
            label: "",
            recommended?: false,
            selected?: false,
            supports_hex?: false,
            supported_sources_note: ""
end
