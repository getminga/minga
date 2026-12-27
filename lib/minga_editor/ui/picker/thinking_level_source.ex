defmodule MingaEditor.UI.Picker.ThinkingLevelSource do
  @moduledoc """
  Picker source for reasoning controls supported by the active resolved route.

  Unsupported effort levels are never offered.
  """

  @behaviour MingaEditor.UI.Picker.Source

  alias MingaAgent.ModelSelection
  alias MingaAgent.Session.ConnectionSnapshot
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Item

  @descriptions %{
    "off" => "No additional reasoning effort",
    "low" => "Low reasoning effort",
    "medium" => "Medium reasoning effort",
    "high" => "High reasoning effort",
    "xhigh" => "Extra high reasoning effort"
  }
  @level_order ["off", "low", "medium", "high"]

  @impl true
  @spec title() :: String.t()
  def title, do: "Agent Thinking"

  @impl true
  @spec confirm_word() :: String.t()
  def confirm_word, do: "apply"

  @impl true
  @spec layout() :: MingaEditor.UI.Picker.Source.layout()
  def layout, do: :centered

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(%Context{agent_session: session} = context) when is_pid(session) do
    # The model the connection shows, never a call into a Session that may be busy.
    case shown_model_selection(context) do
      %ModelSelection{} = selection ->
        reasoning = selection.policy.reasoning
        Enum.map(reasoning.options, &format_level(&1, reasoning.effort))

      nil ->
        candidates_without_selection(context)
    end
  end

  def candidates(context), do: candidates_without_selection(context)

  @spec shown_model_selection(Context.t()) :: ModelSelection.t() | nil
  defp shown_model_selection(%Context{
         live_agent_ui: %{connection: %{model_selection: selection}}
       }),
       do: selection

  defp shown_model_selection(%Context{}), do: nil

  # An extension provider's model offers the levels its extension reported for it.
  @spec candidates_without_selection(Context.t()) :: [Item.t()]
  defp candidates_without_selection(%Context{
         live_agent_ui: %{
           connection: %ConnectionSnapshot{provider_id: id, model_selection: nil} = snapshot
         }
       })
       when is_binary(id) and id != "native" do
    snapshot
    |> ConnectionSnapshot.provider_thinking_options()
    |> Enum.map(&format_level(&1, snapshot.provider_thinking_level))
  end

  defp candidates_without_selection(%Context{
         picker_ui: %{context: %{current_level: current_level}}
       }) do
    Enum.map(@level_order, &format_level(&1, current_level))
  end

  defp candidates_without_selection(_context), do: []

  @impl true
  @spec on_select(Item.t(), term()) :: term()
  def on_select(%Item{id: level}, state) when is_binary(level) do
    MingaEditor.Commands.Agent.set_thinking_level(state, level)
  end

  @spec format_level(String.t(), String.t() | nil) :: Item.t()
  defp format_level(level, current_level) do
    %Item{
      id: level,
      label: display_name(level),
      description: description(level),
      active: level == current_level
    }
  end

  @doc "The line that says what a thinking level does, in the picker and the `/thinking` completion list."
  @spec description(String.t()) :: String.t()
  def description(level), do: Map.get(@descriptions, level, "Provider-specific reasoning control")

  @doc "The name a thinking level is shown by, in the picker and the chat header's menu."
  @spec display_name(String.t()) :: String.t()
  def display_name(level), do: MingaEditor.Agent.ModelChoices.level_label(level)
end
