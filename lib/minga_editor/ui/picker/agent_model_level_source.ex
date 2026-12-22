defmodule MingaEditor.UI.Picker.AgentModelLevelSource do
  @moduledoc """
  The thinking levels of one model in the model chooser, opened from its row in `MingaEditor.UI.Picker.AgentModelSource`.

  The rows are the model's levels from `MingaEditor.Agent.ModelChoices`, under a heading that names the model and its provider, lowest first, with the level the model would use marked. Choosing a level sets the model and the level together for the chooser's captured conversation; Escape returns to the models.
  """

  @behaviour MingaEditor.UI.Picker.Source

  alias MingaEditor.Agent.ConnectionAction
  alias MingaEditor.Agent.ModelChoices
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Item

  @impl true
  @spec title() :: String.t()
  def title, do: "Thinking level"

  @impl true
  @spec layout() :: MingaEditor.UI.Picker.Source.layout()
  def layout, do: :centered

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(%Context{
        picker_ui: %{context: %{target: target, choice: %ModelChoices{} = choice}}
      }) do
    heading = ModelChoices.levels_title(choice)

    choice.levels
    |> Enum.map(fn level ->
      %Item{
        id: level.level,
        label: level.label,
        group: heading,
        search_text: "#{level.level} #{choice.name}",
        active: level.chosen?,
        meta: %{target: target, selection: choice.selection, level: level.level}
      }
    end)
  end

  def candidates(_context), do: []

  @impl true
  @spec on_select(Item.t(), term()) :: term()
  def on_select(%Item{meta: %{target: target, selection: selection, level: level}}, state),
    do: ConnectionAction.schedule(state, target, {:model_level, selection, level})

  def on_select(%Item{}, state), do: state
end
