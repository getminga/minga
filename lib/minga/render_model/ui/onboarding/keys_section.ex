defmodule Minga.RenderModel.UI.Onboarding.KeysSection do
  @moduledoc false

  alias Minga.RenderModel.UI.Onboarding.EditingModelOption
  alias Minga.RenderModel.UI.Onboarding.PaletteItem
  alias Minga.RenderModel.UI.Onboarding.PreviewRow

  @type t :: %__MODULE__{
          editing_model: :vim | :cua,
          options: [EditingModelOption.t()],
          preview_title: String.t(),
          preview_badge: String.t(),
          preview_rows: [PreviewRow.t()],
          palette_title: String.t(),
          palette_crumb: String.t(),
          palette_items: [PaletteItem.t()]
        }

  defstruct editing_model: :vim,
            options: [],
            preview_title: "",
            preview_badge: "",
            preview_rows: [],
            palette_title: "",
            palette_crumb: "",
            palette_items: []
end
