defmodule Minga.RenderModel.UI.Onboarding.Header do
  @moduledoc false
  @type t :: %__MODULE__{
          header_subtitle: String.t(),
          config_path_display: String.t(),
          save_error: String.t(),
          status_label: String.t()
        }
  defstruct header_subtitle: "", config_path_display: "", save_error: "", status_label: ""
end
