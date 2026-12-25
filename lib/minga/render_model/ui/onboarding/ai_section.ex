defmodule Minga.RenderModel.UI.Onboarding.AiSection do
  @moduledoc false

  alias Minga.RenderModel.UI.Onboarding.AiPlugin
  alias Minga.RenderModel.UI.Onboarding.ApiKeyProvider
  alias Minga.RenderModel.UI.Onboarding.AppleIntelligence
  alias Minga.RenderModel.UI.Onboarding.Gateway
  alias Minga.RenderModel.UI.Onboarding.OAuthState
  alias Minga.RenderModel.UI.Onboarding.SavedApiKey

  @type t :: %__MODULE__{
          plugins: [AiPlugin.t()],
          apple_intelligence: AppleIntelligence.t(),
          oauth: OAuthState.t(),
          api_key_providers: [ApiKeyProvider.t()],
          saved_api_keys: [SavedApiKey.t()],
          gateway: Gateway.t(),
          credentials_note: String.t(),
          config_preview_footnote: String.t()
        }

  defstruct plugins: [],
            apple_intelligence: %AppleIntelligence{},
            oauth: %OAuthState{},
            api_key_providers: [],
            saved_api_keys: [],
            gateway: %Gateway{},
            credentials_note: "",
            config_preview_footnote: ""
end
