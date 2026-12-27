defmodule MingaEditor.UI.Picker.AgentModelLevelSource do
  @moduledoc """
  The thinking levels of one model in the model chooser, opened from its row in `MingaEditor.UI.Picker.AgentModelSource`.

  The rows are the model's levels from `MingaEditor.Agent.ModelChoices`, under a heading that names the model and its provider, lowest first, with the level the model would use marked. Choosing a level sets the model and the level together for the chooser's captured conversation; Escape returns to the models.
  """

  @behaviour MingaEditor.UI.Picker.Source

  alias MingaAgent.ModelSelection
  alias MingaEditor.Agent.ConnectionAction
  alias MingaEditor.Agent.ModelChoices
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Item

  @impl true
  @spec title() :: String.t()
  def title, do: "Thinking level"

  @impl true
  @spec confirm_word() :: String.t()
  def confirm_word, do: "apply"

  @impl true
  @spec layout() :: MingaEditor.UI.Picker.Source.layout()
  def layout, do: :centered

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(%Context{
        picker_ui: %{context: %{mode: :home, choice: %ModelChoices{} = choice}}
      }) do
    level_items(choice, %{mode: :home})
  end

  def candidates(%Context{
        picker_ui: %{context: %{target: target, choice: %ModelChoices{} = choice}}
      }) do
    level_items(choice, %{target: target})
  end

  def candidates(_context), do: []

  @spec level_items(ModelChoices.choice(), map()) :: [Item.t()]
  defp level_items(%ModelChoices{} = choice, scope_meta) do
    heading = ModelChoices.levels_title(choice)

    Enum.map(choice.levels, fn level ->
      %Item{
        id: level.level,
        label: level.label,
        group: heading,
        search_text: "#{level.level} #{choice.name}",
        active: level.chosen?,
        meta: Map.merge(scope_meta, %{selection: choice.selection, level: level.level})
      }
    end)
  end

  @impl true
  @spec on_select(Item.t(), term()) :: term()
  def on_select(%Item{meta: %{mode: :home, selection: selection, level: level}}, state) do
    chosen =
      case ModelSelection.with_reasoning(selection, level) do
        {:ok, updated} -> updated
        {:error, _reason} -> selection
      end

    MingaEditor.Commands.Launchpad.select_model(state, chosen)
  end

  def on_select(%Item{meta: %{target: target, selection: selection, level: level}}, state),
    do: ConnectionAction.schedule(state, target, {:model_level, selection, level})

  def on_select(%Item{}, state), do: state
end
