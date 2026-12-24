defmodule Minga.RenderModel.UI.Onboarding.AppearanceSection do
  @moduledoc false

  alias Minga.RenderModel.UI.Onboarding.ConfigPreviewLine
  alias Minga.RenderModel.UI.Onboarding.FontOption
  alias Minga.RenderModel.UI.Onboarding.ThemeOption

  @type custom_font_status :: :empty | :found | :not_found

  @type t :: %__MODULE__{
          theme: String.t(),
          theme_options: [ThemeOption.t()],
          font_family: String.t(),
          font_options: [FontOption.t()],
          custom_font_selected?: boolean(),
          custom_font_text: String.t(),
          custom_font_focused?: boolean(),
          custom_font_status: custom_font_status(),
          custom_font_status_text: String.t(),
          font_size: non_neg_integer(),
          font_ligatures?: boolean(),
          font_zoom_hint: String.t(),
          ligature_sample: String.t(),
          sample_lines: [ConfigPreviewLine.t()]
        }

  defstruct theme: "",
            theme_options: [],
            font_family: "",
            font_options: [],
            custom_font_selected?: false,
            custom_font_text: "",
            custom_font_focused?: false,
            custom_font_status: :empty,
            custom_font_status_text: "",
            font_size: 0,
            font_ligatures?: false,
            font_zoom_hint: "",
            ligature_sample: "",
            sample_lines: []
end
