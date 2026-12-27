defmodule Minga.Remote.CredentialPolicy.Candidate do
  @moduledoc "Secret-free classification of one local provider credential for remote transfer."

  @type kind :: :api_key | :oauth | :gateway | :route_owned | :unknown
  @type source :: :file | :env | :oauth | :external | :none
  @type unsupported_reason ::
          :rotating_refresh_token_unsupported
          | :external_env_not_exportable
          | :route_owned_external_login
          | :gateway_requires_remote_route_config
          | :not_configured_locally
          | :unknown_provider
          | nil

  @enforce_keys [:provider, :label, :kind, :source, :exportable?, :manual_sign_in]
  defstruct [
    :provider,
    :label,
    :kind,
    :source,
    :exportable?,
    :unsupported_reason,
    :explanation,
    :manual_sign_in
  ]

  @type t :: %__MODULE__{
          provider: String.t(),
          label: String.t(),
          kind: kind(),
          source: source(),
          exportable?: boolean(),
          unsupported_reason: unsupported_reason(),
          explanation: String.t() | nil,
          manual_sign_in: String.t()
        }
end
