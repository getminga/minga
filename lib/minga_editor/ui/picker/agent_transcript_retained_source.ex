defmodule MingaEditor.UI.Picker.AgentTranscriptRetainedSource do
  @moduledoc "Chooses one retained tool output from the focused activity rail or conversation transcript."
  @behaviour MingaEditor.UI.Picker.Source

  alias MingaAgent.Tool.Output
  alias MingaAgent.Tool.Output.Reference
  alias MingaAgent.ToolCall
  alias MingaEditor.Agent.RetainedOutputTarget
  alias MingaEditor.PickerUI
  alias MingaEditor.RenderModel.UI.AgentChatBuilder
  alias MingaEditor.State
  alias MingaEditor.UI.Picker.{Context, Item}

  @typep candidate_row :: {pos_integer(), ToolCall.t()}

  @doc "Opens a picker listing the offered retained tool outputs for the active conversation."
  @spec open(State.t(), RetainedOutputTarget.scope(), [candidate_row()]) :: State.t()
  def open(state, scope, entries) when is_list(entries) do
    items = Enum.flat_map(entries, &item(&1, scope))
    PickerUI.open(state, __MODULE__, %{items: items})
  end

  @impl true
  @spec title() :: String.t()
  def title, do: "Read retained tool output"

  @impl true
  @spec label_style() :: MingaEditor.UI.Picker.Source.label_style()
  def label_style, do: :monospaced

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(%Context{picker_ui: %{context: %{items: items}}}), do: items

  @impl true
  @spec on_select(Item.t(), State.t()) :: State.t()
  def on_select(%Item{id: %RetainedOutputTarget{} = target}, state) do
    RetainedOutputTarget.open(state, target)
  end

  @spec item(candidate_row(), RetainedOutputTarget.scope()) :: [Item.t()]
  defp item(
         {id, %ToolCall{output: %Output{reference: %Reference{bytes: bytes}}} = tool},
         scope
       ) do
    case RetainedOutputTarget.offer(scope, id, tool) do
      nil ->
        []

      offer ->
        label = AgentChatBuilder.tool_step_label(tool)

        [
          %Item{
            id: RetainedOutputTarget.new(offer, id),
            label: label,
            description: "#{bytes} retained bytes · step #{id}",
            search_text: label
          }
        ]
    end
  end
end
