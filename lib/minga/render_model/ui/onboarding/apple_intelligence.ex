defmodule Minga.RenderModel.UI.Onboarding.AppleIntelligence do
  @moduledoc false

  @type status :: :checking | :available | :unavailable

  @type t :: %__MODULE__{
          visible?: boolean(),
          status: status(),
          reason: String.t(),
          selected?: boolean(),
          can_toggle?: boolean(),
          source_label: String.t(),
          label: String.t()
        }

  defstruct visible?: false,
            status: :checking,
            reason: "",
            selected?: false,
            can_toggle?: false,
            source_label: "",
            label: ""
end
