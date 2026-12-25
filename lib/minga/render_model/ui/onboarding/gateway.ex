defmodule Minga.RenderModel.UI.Onboarding.Gateway do
  @moduledoc false

  alias Minga.RenderModel.UI.Onboarding.GatewayModel

  @type verify_status :: :idle | :verifying | :verified | :failed

  @type t :: %__MODULE__{
          expanded?: boolean(),
          has_existing?: boolean(),
          existing_guidance: String.t(),
          name: String.t(),
          base_url: String.t(),
          has_token?: boolean(),
          verify_status: verify_status(),
          verify_error: String.t(),
          validation_error: String.t(),
          discovered_models: [GatewayModel.t()],
          manual_models: [GatewayModel.t()],
          can_verify?: boolean(),
          has_draft?: boolean()
        }

  defstruct expanded?: false,
            has_existing?: false,
            existing_guidance: "",
            name: "",
            base_url: "",
            has_token?: false,
            verify_status: :idle,
            verify_error: "",
            validation_error: "",
            discovered_models: [],
            manual_models: [],
            can_verify?: false,
            has_draft?: false
end
