defmodule MingaAgent.Session.ConnectionSnapshot do
  @moduledoc """
  Secret-free connection facts derived from Session's existing authorities.

  Configured means local credential availability, not remote authentication.
  Running means an attached provider, not a completed or verified user task.
  Construction and presentation perform no I/O.
  """

  alias MingaAgent.Credentials
  alias MingaAgent.Event
  alias MingaAgent.ModelResolver
  alias MingaAgent.ModelSelection
  alias MingaAgent.Session.ConnectionTarget
  alias MingaAgent.Session.ProviderLifecycle

  @unreported_thinking_levels ~w(off low medium high)

  @type problem ::
          {:resolution, ModelResolver.resolution_error()}
          | {:provider, Event.Error.kind() | :startup_failed}
  @type operation :: :idle | {:connecting, reference()}
  @type presentation ::
          :unconfigured
          | :checking
          | :connecting
          | :ready
          | :unsupported
          | :credential_failure
          | :provider_failure
  @type t :: %__MODULE__{
          target: ConnectionTarget.t(),
          conversation: reference() | nil,
          created_at: DateTime.t() | nil,
          credential_readiness: Credentials.readiness(),
          model_selection: ModelSelection.t() | nil,
          queued_model_selection: ModelSelection.t() | nil,
          provider_id: String.t() | nil,
          provider_display_name: String.t() | nil,
          provider_model_name: String.t() | nil,
          provider_model_label: String.t() | nil,
          provider_thinking_level: String.t() | nil,
          provider_thinking_levels: [String.t()],
          provider_queued_thinking_level: String.t() | nil,
          provider_images?: boolean(),
          provider_phase: :stopped | :starting | :running | :retrying | :terminal_failure,
          operation: operation(),
          problem: problem() | nil,
          persistent_drafts?: boolean(),
          remote_composer_drafts?: boolean()
        }

  @enforce_keys [
    :target,
    :credential_readiness,
    :model_selection,
    :provider_phase,
    :operation,
    :problem
  ]
  defstruct [
    :target,
    :conversation,
    :created_at,
    :credential_readiness,
    :model_selection,
    :queued_model_selection,
    :provider_id,
    :provider_display_name,
    :provider_model_name,
    :provider_model_label,
    :provider_thinking_level,
    :provider_queued_thinking_level,
    :provider_phase,
    :operation,
    :problem,
    provider_thinking_levels: [],
    provider_images?: false,
    persistent_drafts?: false,
    remote_composer_drafts?: false
  ]

  @doc "Identifies this live conversation instance independently of model selection."
  @spec project_conversation(t(), reference()) :: t()
  def project_conversation(%__MODULE__{} = snapshot, conversation),
    do: %{snapshot | conversation: conversation}

  @doc "Projects the recorded creation time of the live conversation, or nil if unknown."
  @spec project_creation_time(t(), DateTime.t() | nil) :: t()
  def project_creation_time(%__MODULE__{} = snapshot, created_at),
    do: %{snapshot | created_at: created_at}

  @doc """
  Projects already-owned facts without discovery or credential acquisition.

  For an extension provider, `provider_model_name` is the model id it runs, `provider_model_label` the name it reported for that model, and `provider_thinking_levels` the levels that model offers with `provider_thinking_level` the one in use; a model that offers none has no level.
  """
  @spec new(
          ConnectionTarget.t(),
          Credentials.readiness(),
          ModelSelection.t() | nil,
          ProviderLifecycle.t(),
          operation(),
          problem() | nil
        ) :: t()
  def new(target, readiness, selection, provider, operation, problem) do
    %__MODULE__{
      target: target,
      credential_readiness: readiness,
      model_selection: selection,
      provider_id: provider.id,
      provider_display_name: if(provider.id != "native", do: provider.provider_name, else: nil),
      provider_model_name: if(provider.id != "native", do: provider.model_name, else: nil),
      provider_model_label: if(provider.id != "native", do: provider.model_label, else: nil),
      provider_thinking_level: external_thinking_level(provider),
      provider_thinking_levels:
        if(provider.id != "native", do: provider.thinking_levels, else: []),
      provider_queued_thinking_level:
        if(provider.id != "native", do: provider.queued_thinking_level, else: nil),
      provider_images?:
        if(provider.id != "native", do: ProviderLifecycle.images?(provider), else: false),
      provider_phase: ProviderLifecycle.phase(provider),
      operation: operation,
      problem: problem
    }
  end

  @doc "Projects the model selection waiting for the next model request, or nil when none waits."
  @spec project_queued_selection(t(), ModelSelection.t() | nil) :: t()
  def project_queued_selection(%__MODULE__{} = snapshot, selection),
    do: %{snapshot | queued_model_selection: selection}

  @doc "Projects whether this Session can durably save composer presentation."
  @spec project_draft_persistence(t(), boolean()) :: t()
  def project_draft_persistence(%__MODULE__{} = snapshot, enabled?) when is_boolean(enabled?),
    do: %{snapshot | persistent_drafts?: enabled?, remote_composer_drafts?: enabled?}

  @doc "Returns canonical presentation; idle turn status is never connection evidence."
  @spec status(t()) :: presentation()
  def status(%__MODULE__{credential_readiness: :checking}), do: :checking
  def status(%__MODULE__{operation: {:connecting, _operation_ref}}), do: :connecting

  def status(%__MODULE__{problem: {:resolution, {:credential_unavailable, _}}}),
    do: :credential_failure

  def status(%__MODULE__{problem: {:resolution, :no_available_model}}), do: :unconfigured
  def status(%__MODULE__{problem: {:resolution, _}}), do: :unsupported
  def status(%__MODULE__{problem: {:provider, :auth_failed}}), do: :credential_failure
  def status(%__MODULE__{problem: {:provider, _}}), do: :provider_failure

  def status(%__MODULE__{provider_phase: phase}) when phase in [:starting, :retrying],
    do: :connecting

  def status(%__MODULE__{provider_phase: :terminal_failure}), do: :provider_failure

  def status(%__MODULE__{credential_readiness: :configured, provider_phase: :running}),
    do: :ready

  def status(%__MODULE__{credential_readiness: :configured}), do: :connecting
  def status(%__MODULE__{}), do: :unconfigured

  @doc "Returns true when the active model or external provider accepts image input."
  @spec images?(t()) :: boolean()
  def images?(%__MODULE__{model_selection: %ModelSelection{} = selection}),
    do: ModelSelection.images?(selection)

  def images?(%__MODULE__{model_selection: nil, provider_images?: true}), do: true
  def images?(%__MODULE__{}), do: false

  @doc "Returns the session's explanation when it could not resolve a model, otherwise nil."
  @spec resolution_message(t()) :: String.t() | nil
  def resolution_message(%__MODULE__{model_selection: nil, problem: {:resolution, reason}}),
    do: ModelResolver.message(reason)

  def resolution_message(%__MODULE__{}), do: nil

  @doc """
  The thinking levels an extension provider's model offers, lowest first.

  A model the extension reported offers exactly the levels it listed, possibly none. A model it said nothing about, from an extension that reports no models or predates levels, keeps the four levels Minga always offered it, which the provider's own `set_thinking_level/2` interprets.
  """
  @spec provider_thinking_options(t()) :: [String.t()]
  def provider_thinking_options(%__MODULE__{provider_id: id}) when id in [nil, "native"], do: []

  def provider_thinking_options(%__MODULE__{provider_model_label: nil}),
    do: @unreported_thinking_levels

  def provider_thinking_options(%__MODULE__{provider_thinking_levels: levels}), do: levels

  @spec external_thinking_level(ProviderLifecycle.t()) :: String.t() | nil
  defp external_thinking_level(%ProviderLifecycle{id: "native"}), do: nil
  defp external_thinking_level(%ProviderLifecycle{thinking_levels: []}), do: nil
  defp external_thinking_level(provider), do: ProviderLifecycle.thinking_level(provider)
end
