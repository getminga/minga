defmodule Minga.RenderModel.UI.Onboarding.Nav do
  @moduledoc false

  @type t :: %__MODULE__{
          can_back?: boolean(),
          can_next?: boolean(),
          next_label: String.t(),
          next_key: String.t(),
          back_label: String.t(),
          back_key: String.t(),
          skip_label: String.t(),
          skip_key: String.t(),
          footer_move_key: String.t(),
          footer_move_label: String.t(),
          footer_next_key: String.t(),
          footer_next_label: String.t()
        }

  defstruct can_back?: false,
            can_next?: false,
            next_label: "",
            next_key: "",
            back_label: "",
            back_key: "",
            skip_label: "",
            skip_key: "",
            footer_move_key: "",
            footer_move_label: "",
            footer_next_key: "",
            footer_next_label: ""
end
