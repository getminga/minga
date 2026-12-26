defmodule Minga.RenderModel.UI.Onboarding.ExtrasSection do
  @moduledoc "Step 5 (`Extras`) semantic render section of `gui_onboarding` (`0xBE`)."

  alias Minga.RenderModel.UI.Onboarding.ExtensionOption
  alias Minga.RenderModel.UI.Onboarding.FinishTask

  @type approval_mode :: :none | :destructive | :all_preserved
  @type extension_source :: :hex | :git

  @type t :: %__MODULE__{
          install_cli?: boolean(),
          cli_already_installed?: boolean(),
          cli_status_note: String.t(),
          approval_mode: approval_mode(),
          sandbox_enabled?: boolean(),
          sandbox_available?: boolean(),
          sandbox_status_note: String.t(),
          sandbox_tooltip: String.t(),
          extension_source: extension_source(),
          extensions: [ExtensionOption.t()],
          finish_tasks: [FinishTask.t()]
        }

  defstruct install_cli?: false,
            cli_already_installed?: false,
            cli_status_note: "",
            approval_mode: :none,
            sandbox_enabled?: false,
            sandbox_available?: false,
            sandbox_status_note: "",
            sandbox_tooltip: "",
            extension_source: :hex,
            extensions: [],
            finish_tasks: []
end
