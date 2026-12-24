defmodule MingaEditor.Agent.ProviderChoices do
  @moduledoc """
  The agent providers that extensions register, as `/model` offers them.

  The `/model` chooser and the list shown while typing `/model ` both read this module, so they offer the same providers. A provider that reports models is offered once per model; one that reports none is offered as itself. A Session on another node cannot switch to a provider registered here, so it is offered none.

  A choice's `/model` argument is the provider id, such as `antigravity`, or the provider id and a reported model id joined by a colon, such as `antigravity:carbon`. Typing `/model ` inserts that argument, and `find/2` turns it back into the choice, so accepting the list entry switches the conversation the same way selecting the chooser row does.

  A catalog model that the same argument names always wins, so an extension cannot shadow one: `/model openai:gpt-4o` stays the catalog model even if an extension registers an `openai` provider that reports `gpt-4o`. `catalog_match?/2` decides that collision. When the list sees one, it inserts the explicit `agent:` form instead (`agent:openai:gpt-4o`), which always names the provider. The catalog may not be loaded when the user submits a bare argument, so that switch is decided off the Editor once the catalog can be read (see `MingaEditor.Agent.ConnectionAction`).
  """

  alias MingaAgent.ModelSelection
  alias MingaAgent.Provider.Status, as: ProviderStatus
  alias MingaAgent.ProviderRegistry

  defmodule Choice do
    @moduledoc "One provider, or one model a provider reported, that `/model` can switch to."

    @enforce_keys [:provider_id, :provider_name, :label, :status]
    defstruct [
      :provider_id,
      :provider_name,
      :label,
      :status,
      model_id: nil,
      model_description: nil
    ]

    @type t :: %__MODULE__{
            provider_id: String.t(),
            provider_name: String.t(),
            label: String.t(),
            status: ProviderStatus.t(),
            model_id: String.t() | nil,
            model_description: String.t() | nil
          }
  end

  @typedoc "The connection change that switches a conversation to a choice."
  @type intent :: {:provider, String.t()} | {:provider_model, String.t(), String.t()}

  @argument_prefix "agent:"

  @doc "Lists the provider choices a Session or Home can switch to, in registry order."
  @spec list(pid() | :local | nil) :: [Choice.t()]
  def list(:local), do: Enum.flat_map(registered(), &entry_choices/1)

  def list(session) when is_pid(session) and node(session) == node() do
    Enum.flat_map(registered(), &entry_choices/1)
  end

  def list(_session), do: []

  @doc "The connection change that selecting the choice asks the Session for."
  @spec intent(Choice.t()) :: intent()
  def intent(%Choice{provider_id: id, model_id: nil}), do: {:provider, id}
  def intent(%Choice{provider_id: id, model_id: model_id}), do: {:provider_model, id, model_id}

  @doc "The `/model` argument that names the choice: `provider` or `provider:model`."
  @spec argument(Choice.t()) :: String.t()
  def argument(%Choice{provider_id: id, model_id: nil}), do: id
  def argument(%Choice{provider_id: id, model_id: model_id}), do: id <> ":" <> model_id

  @doc "The argument that names the choice even where a catalog model has the same name."
  @spec explicit_argument(Choice.t()) :: String.t()
  def explicit_argument(%Choice{} = choice), do: @argument_prefix <> argument(choice)

  @doc """
  The argument the `/model ` list inserts for the choice: the plain form, or the explicit `agent:` form when one of the catalog `selections` already answers to the plain form.
  """
  @spec completion_argument(Choice.t(), [ModelSelection.t()]) :: String.t()
  def completion_argument(%Choice{} = choice, selections) do
    plain = argument(choice)
    if catalog_match?(plain, selections), do: explicit_argument(choice), else: plain
  end

  @doc """
  Finds the listed choice a `/model` argument names.

  An `agent:` argument names a provider choice outright, or is `:unlisted` when none matches. A plain argument that names a listed choice returns `{:plain, choice}`, because a catalog model with the same name still wins. Anything else is `:not_choice`, a catalog model name.
  """
  @spec find(pid() | nil, String.t()) ::
          {:explicit, Choice.t()} | {:plain, Choice.t()} | :not_choice | :unlisted
  def find(session, @argument_prefix <> plain) do
    case find_plain(session, plain) do
      %Choice{} = choice -> {:explicit, choice}
      nil -> :unlisted
    end
  end

  def find(session, argument) do
    case find_plain(session, argument) do
      %Choice{} = choice -> {:plain, choice}
      nil -> :not_choice
    end
  end

  @spec find_plain(pid() | nil, String.t()) :: Choice.t() | nil
  defp find_plain(session, argument),
    do: Enum.find(list(session), &(argument(&1) == argument))

  @doc """
  Whether a catalog model answers to `argument` the way `/model <argument>` resolves catalog names: its exact selection id, its bare model id, `provider:model`, or `model@provider`. Provider names compare without case, as the resolver does.
  """
  @spec catalog_match?(String.t(), [ModelSelection.t()]) :: boolean()
  def catalog_match?(argument, selections) do
    Enum.any?(selections, fn %ModelSelection{route: route} = selection ->
      provider = String.downcase(to_string(route.model_provider))
      model = route.model_id

      argument == ModelSelection.id(selection) or argument == model or
        downcase_provider(argument, ":", :provider_first) == "#{provider}:#{model}" or
        downcase_provider(argument, "@", :model_first) == "#{model}@#{provider}"
    end)
  end

  @spec downcase_provider(String.t(), String.t(), :provider_first | :model_first) :: String.t()
  defp downcase_provider(argument, separator, order) do
    case {String.split(argument, separator, parts: 2), order} do
      {[provider, model], :provider_first} -> String.downcase(provider) <> separator <> model
      {[model, provider], :model_first} -> model <> separator <> String.downcase(provider)
      {_other, _order} -> argument
    end
  end

  @doc "Whether the choice is what the conversation runs now."
  @spec active?(Choice.t(), String.t() | nil, String.t() | nil) :: boolean()
  def active?(%Choice{provider_id: id, model_id: nil}, active_provider, _active_model),
    do: id == active_provider

  def active?(%Choice{provider_id: id, model_id: model_id}, active_provider, active_model),
    do: id == active_provider and model_id == active_model

  @doc "Whether the provider has reported that it cannot run."
  @spec unavailable?(Choice.t()) :: boolean()
  def unavailable?(%Choice{status: %ProviderStatus{availability: {:unavailable, _, _}}}), do: true
  def unavailable?(%Choice{}), do: false

  @doc "The words typing filters on: the provider's name and id, and the model's name and id."
  @spec search_terms(Choice.t()) :: [String.t()]
  def search_terms(%Choice{} = choice) do
    Enum.reject(
      [
        choice.provider_name,
        choice.provider_id,
        choice.label,
        choice.model_id,
        explicit_argument(choice)
      ],
      &is_nil/1
    )
  end

  @doc "The provider's own words for its state: its ready label, its remedy, or that it has not reported yet."
  @spec status_detail(ProviderStatus.t()) :: String.t()
  def status_detail(%ProviderStatus{availability: {:ready, label}}), do: label
  def status_detail(%ProviderStatus{availability: {:unavailable, _reason, remedy}}), do: remedy
  def status_detail(%ProviderStatus{availability: :unknown}), do: "External agent provider"

  @spec entry_choices(ProviderRegistry.Entry.t()) :: [Choice.t()]
  defp entry_choices(%ProviderRegistry.Entry{spec: spec, status: status, models: []}) do
    [
      %Choice{
        provider_id: spec.id,
        provider_name: spec.display_name,
        label: spec.display_name,
        status: status
      }
    ]
  end

  defp entry_choices(%ProviderRegistry.Entry{spec: spec, status: status, models: models}) do
    Enum.map(models, fn model ->
      %Choice{
        provider_id: spec.id,
        provider_name: spec.display_name,
        label: model.name,
        status: status,
        model_id: model.id,
        model_description: Map.get(model, :description)
      }
    end)
  end

  # The registry answers from memory without I/O, so the Editor may read it while the user types.
  @spec registered() :: [ProviderRegistry.Entry.t()]
  defp registered do
    ProviderRegistry.all()
    |> Enum.filter(fn entry -> entry.enabled? and entry.spec.id != "native" end)
  catch
    :exit, _reason -> []
  end
end
