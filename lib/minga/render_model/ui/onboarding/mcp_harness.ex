defmodule Minga.RenderModel.UI.Onboarding.McpHarness do
  @moduledoc false

  @type result :: :none | :configured | :failed | :skipped

  @type t :: %__MODULE__{
          id: String.t(),
          label: String.t(),
          detected?: boolean(),
          selectable?: boolean(),
          selected?: boolean(),
          install_hint: String.t(),
          result: result(),
          result_detail: String.t()
        }

  @enforce_keys [:id, :label]
  defstruct id: "",
            label: "",
            detected?: false,
            selectable?: false,
            selected?: false,
            install_hint: "",
            result: :none,
            result_detail: ""
end
