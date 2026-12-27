defmodule Minga.Remote.CredentialTransfer.Plan do
  @moduledoc """
  Secret-free preflight plan and explicit consent state machine for sending or removing one provider credential on a verified remote headless Minga server.

  Lifecycle:
  - `:send`: `:pending_transfer` -> `confirm/1` -> `:pending_replacement` (if remote already has a key for this provider) or `:confirmed`; `:pending_replacement` -> `confirm_replacement/1` -> `:confirmed`.
  - `:remove`: `:pending_removal` -> `confirm/1` -> `:confirmed`.
  - Any state -> `cancel/1` -> `:cancelled`.
  """

  alias Minga.Remote.CredentialPolicy
  alias Minga.Remote.HostTrust
  alias Minga.Remote.Target

  @type action :: :send | :remove
  @type consent_state ::
          :pending_transfer | :pending_replacement | :pending_removal | :confirmed | :cancelled
  @type daemon_status ::
          :configured_file | :configured_env | :unconfigured | :path_mismatch | :unreachable

  @enforce_keys [
    :action,
    :target,
    :host_trust,
    :provider,
    :label,
    :remote_node,
    :remote_user,
    :remote_hostname,
    :remote_os,
    :remote_config_dir,
    :remote_data_dir,
    :existing_in_file?,
    :daemon_status,
    :requires_replacement_confirmation?,
    :state
  ]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          action: action(),
          target: Target.t(),
          host_trust: HostTrust.t(),
          provider: String.t(),
          label: String.t(),
          remote_node: node(),
          remote_user: String.t(),
          remote_hostname: String.t(),
          remote_os: String.t(),
          remote_config_dir: String.t(),
          remote_data_dir: String.t(),
          existing_in_file?: boolean(),
          daemon_status: daemon_status(),
          requires_replacement_confirmation?: boolean(),
          state: consent_state()
        }

  @doc "Builds a new `:send` or `:remove` plan awaiting explicit user confirmation."
  @spec new(action(), map()) :: t()
  def new(action, attrs) when action in [:send, :remove] and is_map(attrs) do
    existing? = Map.fetch!(attrs, :existing_in_file?)

    %__MODULE__{
      action: action,
      target: Map.fetch!(attrs, :target),
      host_trust: Map.fetch!(attrs, :host_trust),
      provider: Map.fetch!(attrs, :provider),
      label: Map.fetch!(attrs, :label),
      remote_node: Map.fetch!(attrs, :remote_node),
      remote_user: Map.fetch!(attrs, :remote_user),
      remote_hostname: Map.fetch!(attrs, :remote_hostname),
      remote_os: Map.fetch!(attrs, :remote_os),
      remote_config_dir: Map.fetch!(attrs, :remote_config_dir),
      remote_data_dir: Map.fetch!(attrs, :remote_data_dir),
      existing_in_file?: existing?,
      daemon_status: Map.get(attrs, :daemon_status, :unreachable),
      requires_replacement_confirmation?: action == :send and existing?,
      state: if(action == :send, do: :pending_transfer, else: :pending_removal)
    }
  end

  @doc "Records initial explicit confirmation. Transitions `:send` to `:pending_replacement` when a remote key already exists, otherwise `:confirmed`."
  @spec confirm(t()) :: {:ok, t()} | {:error, :invalid_consent_transition}
  def confirm(
        %__MODULE__{state: :pending_transfer, requires_replacement_confirmation?: true} = p
      ),
      do: {:ok, %{p | state: :pending_replacement}}

  def confirm(%__MODULE__{state: s} = p) when s in [:pending_transfer, :pending_removal],
    do: {:ok, %{p | state: :confirmed}}

  def confirm(%__MODULE__{}), do: {:error, :invalid_consent_transition}

  @doc "Records the separate confirmation required before replacing an existing remote credential."
  @spec confirm_replacement(t()) :: {:ok, t()} | {:error, :invalid_consent_transition}
  def confirm_replacement(%__MODULE__{state: :pending_replacement} = p),
    do: {:ok, %{p | state: :confirmed}}

  def confirm_replacement(%__MODULE__{}), do: {:error, :invalid_consent_transition}

  @doc "Cancels the plan so it can never be executed."
  @spec cancel(t()) :: t()
  def cancel(%__MODULE__{} = plan), do: %{plan | state: :cancelled}

  @doc "Returns `:ok` if the plan has every required confirmation, or an explicit rejection reason."
  @spec check_authorized(t()) ::
          :ok
          | {:error,
             :confirmation_required
             | :replacement_confirmation_required
             | :transfer_cancelled
             | :removal_cancelled}
  def check_authorized(%__MODULE__{state: :confirmed}), do: :ok

  def check_authorized(%__MODULE__{state: :pending_replacement}),
    do: {:error, :replacement_confirmation_required}

  def check_authorized(%__MODULE__{state: s}) when s in [:pending_transfer, :pending_removal],
    do: {:error, :confirmation_required}

  def check_authorized(%__MODULE__{action: :remove, state: :cancelled}),
    do: {:error, :removal_cancelled}

  def check_authorized(%__MODULE__{state: :cancelled}), do: {:error, :transfer_cancelled}

  @doc "Formats the secret-free summary shown to the user before confirming."
  @spec summary_lines(t()) :: [String.t()]
  def summary_lines(%__MODULE__{action: :send} = plan) do
    [
      "Destination: #{plan.host_trust.server_name} (#{plan.remote_user}@#{plan.remote_hostname}, node #{plan.remote_node})",
      "Verified SSH host key: #{plan.host_trust.key_type} #{plan.host_trust.primary_fingerprint}",
      "Credential: #{plan.label} API key (local credentials.json)",
      "Access granted: #{CredentialPolicy.access_summary(plan.provider)}",
      "Remote status: #{remote_status_description(plan)}",
      "Secret value is never displayed and is sent only over verified SSH stdin."
    ]
  end

  def summary_lines(%__MODULE__{action: :remove} = plan) do
    [
      "Destination: #{plan.host_trust.server_name} (#{plan.remote_user}@#{plan.remote_hostname}, node #{plan.remote_node})",
      "Verified SSH host key: #{plan.host_trust.key_type} #{plan.host_trust.primary_fingerprint}",
      "Action: remove stored #{plan.label} API key from remote credentials.json (local login unchanged)."
    ]
  end

  @spec remote_status_description(t()) :: String.t()
  defp remote_status_description(%__MODULE__{
         existing_in_file?: true,
         daemon_status: :configured_env,
         label: label
       }),
       do:
         "Already has a stored #{label} key in remote credentials.json (replacement requires a second confirmation), and an environment variable also overrides it."

  defp remote_status_description(%__MODULE__{existing_in_file?: true, label: label}),
    do:
      "Already has a stored #{label} credential in remote credentials.json (replacing it requires a separate confirmation)."

  defp remote_status_description(%__MODULE__{daemon_status: :configured_env, label: label}),
    do:
      "No stored #{label} key in remote credentials.json yet, though the running daemon currently sees an environment variable."

  defp remote_status_description(%__MODULE__{daemon_status: :path_mismatch}),
    do:
      "No stored key in SSH credentials.json yet, and the running daemon reads a different config directory."

  defp remote_status_description(%__MODULE__{daemon_status: :unreachable}),
    do:
      "No stored key in remote credentials.json yet (running daemon is currently unreachable to check live status)."

  defp remote_status_description(%__MODULE__{}),
    do: "No existing credential for this provider on the remote host."
end
