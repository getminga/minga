defmodule MingaEditor.Agent.ProviderChoices do
  @moduledoc """
  The agent providers that extensions register, as `/model` offers them.

  The `/model` chooser and the list shown while typing `/model ` both read this module, so they offer the same providers. A provider that reports models is offered once per model; one that reports none is offered as itself. A Session on another node cannot switch to a provider registered here, so it is offered none.

  Typing `/model ` inserts a choice's `argument/1`, such as `agent:antigravity` or `agent:antigravity/gemini-3-pro`, and `find/2` turns that argument back into the choice, so accepting the list entry switches the conversation the same way selecting the chooser row does. The `agent:` prefix keeps these arguments apart from catalog model names.
  """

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

  @doc "Lists the provider choices a Session can switch to, in registry order."
  @spec list(pid() | nil) :: [Choice.t()]
  def list(session) when is_pid(session) and node(session) == node() do
    Enum.flat_map(registered(), &entry_choices/1)
  end

  def list(_session), do: []

  @doc "The connection change that selecting the choice asks the Session for."
  @spec intent(Choice.t()) :: intent()
  def intent(%Choice{provider_id: id, model_id: nil}), do: {:provider, id}
  def intent(%Choice{provider_id: id, model_id: model_id}), do: {:provider_model, id, model_id}

  @doc "The `/model` argument that names the choice."
  @spec argument(Choice.t()) :: String.t()
  def argument(%Choice{provider_id: id, model_id: nil}), do: @argument_prefix <> id

  def argument(%Choice{provider_id: id, model_id: model_id}),
    do: @argument_prefix <> id <> "/" <> model_id

  @doc """
  Finds the listed choice a `/model` argument names.

  Returns `:not_choice` when the argument does not use the `agent:` form, so it names a catalog model, and `:unlisted` when it uses that form but no listed provider or model matches.
  """
  @spec find(pid() | nil, String.t()) :: {:ok, Choice.t()} | :not_choice | :unlisted
  def find(session, @argument_prefix <> _rest = argument) do
    case Enum.find(list(session), &(argument(&1) == argument)) do
      %Choice{} = choice -> {:ok, choice}
      nil -> :unlisted
    end
  end

  def find(_session, _argument), do: :not_choice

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
      [choice.provider_name, choice.provider_id, choice.label, choice.model_id, argument(choice)],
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
