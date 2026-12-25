defmodule Minga.RenderModel.UI.Onboarding.OAuthState do
  @moduledoc false

  @type status :: :idle | :waiting | :signed_in | :failed

  @type t :: %__MODULE__{
          status: status(),
          error: String.t(),
          status_label: String.t(),
          action_label: String.t()
        }

  defstruct status: :idle,
            error: "",
            status_label: "",
            action_label: ""
end
