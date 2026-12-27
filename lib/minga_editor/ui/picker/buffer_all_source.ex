defmodule MingaEditor.UI.Picker.BufferAllSource do
  @moduledoc """
  Picker source for switching between all open buffers, including special
  buffers like `*Messages*`, and open agent conversations.

  This is the `SPC b B` variant. For the filtered default (`SPC b b`), see
  `MingaEditor.UI.Picker.BufferSource`.
  """

  @behaviour MingaEditor.UI.Picker.Source

  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Conversation
  alias MingaEditor.State.Conversations
  alias MingaEditor.UI.Picker.BufferSource
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Item

  @impl true
  @spec opens_in_window?() :: boolean()
  def opens_in_window?, do: true

  @impl true
  @spec title() :: String.t()
  def title, do: "Switch buffer (all)"

  @impl true
  @spec row_layout() :: MingaEditor.UI.Picker.Source.row_layout()
  def row_layout, do: :aligned_rail

  @impl true
  @spec label_style() :: MingaEditor.UI.Picker.Source.label_style()
  def label_style, do: :monospaced

  @impl true
  @spec placeholder() :: String.t()
  def placeholder, do: "Filter buffers…"

  @impl true
  @spec confirm_word() :: String.t()
  def confirm_word, do: "switch"

  @impl true
  @spec preview?() :: boolean()
  def preview?, do: true

  @impl true
  @spec gui_preview?() :: boolean()
  def gui_preview?, do: true

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(ctx) do
    BufferSource.build_candidates(ctx, include_special: true) ++ conversation_candidates(ctx)
  end

  @impl true
  @spec on_select(Item.t(), term()) :: term()
  def on_select(%Item{id: {:conversation, id}}, state) when is_binary(id) do
    case EditorState.take_preview(state) do
      {true, state} -> state
      {false, state} -> Conversations.open_in_split(state, id)
    end
  end

  def on_select(item, state), do: BufferSource.on_select(item, state)

  @impl true
  @spec actions(Item.t()) :: [MingaEditor.UI.Picker.Source.action_entry()]
  def actions(%Item{id: {:conversation, _id}}), do: [{"Switch", :switch}]
  def actions(item), do: BufferSource.actions(item)

  @impl true
  @spec on_action(term(), Item.t(), term()) :: term()
  def on_action(:switch, %Item{id: {:conversation, _id}} = item, state),
    do: on_select(item, state)

  def on_action(_action, %Item{id: {:conversation, _id}}, state), do: state
  def on_action(action, item, state), do: BufferSource.on_action(action, item, state)

  @impl true
  @spec action_disposition(term(), Item.t()) :: MingaEditor.UI.Picker.Source.action_disposition()
  def action_disposition(action, item), do: BufferSource.action_disposition(action, item)

  @spec conversation_candidates(Context.t()) :: [Item.t()]
  defp conversation_candidates(%Context{conversations: conversations, tasks: tasks})
       when is_map(conversations) and map_size(conversations) > 0 do
    titles = Map.new(tasks, fn task -> {task.id, task.title} end)

    conversations
    |> Map.values()
    |> Enum.sort_by(& &1.opened_order)
    |> Enum.map(&format_conversation(&1, titles))
  end

  defp conversation_candidates(_ctx), do: []

  @spec format_conversation(Conversation.t(), %{String.t() => String.t()}) :: Item.t()
  defp format_conversation(%Conversation{id: id} = conversation, titles) do
    title =
      case Map.get(titles, id) do
        name when is_binary(name) and name != "" -> name
        _missing -> id
      end

    %Item{
      id: {:conversation, id},
      label: "*agent* #{title}",
      description: conversation_description(conversation)
    }
  end

  @spec conversation_description(Conversation.t()) :: String.t()
  defp conversation_description(%Conversation{
         remote_session: %{server_name: server},
         status: status
       })
       when is_binary(server) and server != "" do
    "Agent [#{server}] (#{status})"
  end

  defp conversation_description(%Conversation{status: status}), do: "Agent (#{status})"
end
