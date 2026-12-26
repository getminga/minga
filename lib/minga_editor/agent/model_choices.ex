defmodule MingaEditor.Agent.ModelChoices do
  @moduledoc """
  The provider-grouped model list and each model's thinking levels, as every surface that lets you choose a model shows them.

  This is the one owner of what the list says: which provider heads each model, the level a model would use if you switched to it now, and the levels it offers. The model pill's chooser (`MingaEditor.UI.Picker.AgentModelSource` and `MingaEditor.UI.Picker.AgentModelLevelSource`) renders it today, and `/model` completion can render the same `t:choice/0` and `t:level/0` values without the pill.

  The level a model would use follows the switch rule (`MingaAgent.Session.ModelSwitch.thinking_level/4`): the level you last picked for that model, then your default level, then the level in use, limited to what the model supports. The model in use shows the level it runs at. Choosing a level from a model's levels sets the model and the level together and remembers the level for that model.

  It also writes the model pill's label, "Sonnet 5 · Low": the model's short name and the level it runs at.

  Pure: values in, values out.
  """

  alias MingaAgent.ModelCandidate
  alias MingaAgent.ModelSelection
  alias MingaAgent.Session.ModelSwitch

  @enforce_keys [:id, :selection, :name, :provider, :level, :levels, :current?]
  defstruct @enforce_keys

  @typedoc "One thinking level a model offers: its id, the name shown for it, and whether the model would use it."
  @type level :: %{level: String.t(), label: String.t(), chosen?: boolean()}

  @typedoc """
  One model in the list.

  `provider` heads the model's group ("Anthropic API", "ChatGPT", a contributed route's name), and `level` is the level it would use if chosen now, nil when it has no thinking control. `levels` is empty or a single level when there is nothing to choose.
  """
  @type choice :: %__MODULE__{
          id: String.t(),
          selection: ModelSelection.t(),
          name: String.t(),
          provider: String.t(),
          level: String.t() | nil,
          levels: [level()],
          current?: boolean()
        }

  @typedoc "What the level a model would use depends on: remembered levels by `\"provider/model\"`, the default level, and the level in use."
  @type remembered :: %{
          required(:overrides) => %{String.t() => String.t()},
          required(:default) => String.t() | nil,
          required(:in_use) => String.t() | nil
        }

  @doc "Lists the candidates in their order, each with its provider and the level it would use."
  @spec choices([ModelCandidate.t()], remembered()) :: [choice()]
  def choices(candidates, %{} = remembered) when is_list(candidates),
    do: Enum.map(candidates, &choice(&1, remembered))

  @doc "One candidate as the list shows it."
  @spec choice(ModelCandidate.t(), remembered()) :: choice()
  def choice(%ModelCandidate{selection: selection, current: current?} = candidate, remembered) do
    supported = selection.policy.reasoning.options
    level = level_for(selection, current?, supported, remembered)

    %__MODULE__{
      id: ModelSelection.id(selection),
      selection: selection,
      name: selection.route.display_name,
      provider: provider(candidate),
      level: level,
      levels: Enum.map(supported, &%{level: &1, label: level_label(&1), chosen?: &1 == level}),
      current?: current?
    }
  end

  @doc "Whether choosing the model asks for a level first: it offers more than one."
  @spec choose_level?(choice()) :: boolean()
  def choose_level?(%__MODULE__{levels: [_, _ | _]}), do: true
  def choose_level?(%__MODULE__{}), do: false

  @doc "The heading of a model's levels: which model and provider you are setting."
  @spec levels_title(choice()) :: String.t()
  def levels_title(%__MODULE__{name: name, provider: provider}),
    do: "Thinking · #{name} on #{provider}"

  @doc ~s{The name a thinking level is shown by ("XHigh", "Low").}
  @spec level_label(String.t()) :: String.t()
  def level_label("xhigh"), do: "XHigh"
  def level_label(level) when is_binary(level), do: String.capitalize(level)

  @doc """
  The model pill's label: the model's short name, then the level it runs at, as "Sonnet 5 · Low". A model without thinking levels shows its short name alone.
  """
  @spec pill_label(String.t(), String.t() | nil) :: String.t()
  def pill_label(model_name, level) when level in [nil, ""], do: short_name(model_name)
  def pill_label(model_name, level), do: "#{short_name(model_name)} · #{level_label(level)}"

  @doc """
  A model's short name for the pill: its display name without the family name a provider puts first ("Claude Sonnet 5" is "Sonnet 5"). A name the family word alone would leave meaningless, or a name with none, is kept whole.
  """
  @spec short_name(String.t()) :: String.t()
  def short_name("Claude " <> rest) when rest != "", do: rest
  def short_name(name) when is_binary(name), do: name

  @doc "The heading a model is grouped under: a contributed route's own name, otherwise the catalog provider."
  @spec provider(ModelCandidate.t()) :: String.t()
  def provider(%ModelCandidate{inference_route: %{display_name: route_name}}), do: route_name

  def provider(%ModelCandidate{selection: %ModelSelection{route: route}}),
    do: catalog_provider(route.request_provider)

  @spec catalog_provider(ModelSelection.Route.request_provider()) :: String.t()
  defp catalog_provider(:apple), do: "On device"
  defp catalog_provider(:openai_codex), do: "ChatGPT"
  defp catalog_provider(:anthropic), do: "Anthropic API"
  defp catalog_provider(:openai), do: "OpenAI API"
  defp catalog_provider(:google), do: "Google API"
  defp catalog_provider(provider), do: "#{String.capitalize(Atom.to_string(provider))} API"

  @spec level_for(ModelSelection.t(), boolean(), [String.t()], remembered()) :: String.t() | nil
  defp level_for(_selection, _current?, [], _remembered), do: nil

  defp level_for(%ModelSelection{} = selection, true, supported, %{in_use: in_use}),
    do: if(in_use in supported, do: in_use, else: selection.policy.reasoning.effort)

  defp level_for(%ModelSelection{route: route}, _current?, supported, remembered) do
    ModelSwitch.thinking_level(
      supported,
      Map.get(remembered.overrides, "#{route.model_provider}/#{route.model_id}"),
      remembered.default,
      remembered.in_use
    )
  end
end
