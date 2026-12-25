defmodule Minga.RenderModel.UI.Onboarding.AiPlugin do
  @moduledoc false

  @type cli_status :: :unknown | :detected | :missing

  @type t :: %__MODULE__{
          id: String.t(),
          name: String.t(),
          description: String.t(),
          cli_name: String.t(),
          cli_status: cli_status(),
          cli_status_text: String.t(),
          install_guidance: String.t(),
          selected?: boolean(),
          restart_hint: String.t()
        }

  defstruct id: "",
            name: "",
            description: "",
            cli_name: "",
            cli_status: :unknown,
            cli_status_text: "",
            install_guidance: "",
            selected?: false,
            restart_hint: ""
end
