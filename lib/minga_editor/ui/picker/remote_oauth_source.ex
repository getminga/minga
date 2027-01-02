defmodule MingaEditor.UI.Picker.RemoteOAuthSource do
  @moduledoc """
  Picker source opened after local OpenAI OAuth succeeds when two or more remote headless Minga servers are currently connected.

  Offers "All connected servers" (run sequentially, one browser flow per server) followed by each connected server individually. Dismissing the picker makes no remote changes.
  """

  @behaviour MingaEditor.UI.Picker.Source

  alias Minga.Distribution.ConnectionManager
  alias MingaEditor.Effects.RemoteOAuth
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.Source

  @impl true
  @spec title() :: String.t()
  def title, do: "Sign in connected servers with OpenAI"

  @impl true
  @spec row_layout() :: Source.row_layout()
  def row_layout, do: :aligned_rail

  @impl true
  @spec label_style() :: Source.label_style()
  def label_style, do: :proportional

  @impl true
  @spec confirm_word() :: String.t()
  def confirm_word, do: "sign in"

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(%Context{} = ctx) do
    picker_ctx = picker_context(ctx)
    destinations = Map.get(picker_ctx, :destinations, [])
    oauth_opts = Map.get(picker_ctx, :oauth_opts, [])

    case destinations do
      [] ->
        []

      rows ->
        all_item = %Item{
          id: :all_connected,
          label: "All connected servers",
          description: all_description(rows),
          search_text: "all connected servers " <> Enum.map_join(rows, " ", & &1.name),
          meta: %{destinations: rows, oauth_opts: oauth_opts}
        }

        individual_items =
          Enum.map(rows, fn row ->
            %Item{
              id: {:remote_oauth, row.name},
              label: row.name,
              description: "#{row.node} · opens browser once to mint its own token",
              search_text: "#{row.name} #{row.node}",
              meta: %{destinations: [row], oauth_opts: oauth_opts}
            }
          end)

        [all_item | individual_items]
    end
  end

  @impl true
  @spec on_select(Item.t(), EditorState.t()) :: EditorState.t()
  def on_select(%Item{meta: %{destinations: destinations, oauth_opts: oauth_opts}}, state)
      when is_list(destinations) and destinations != [] do
    RemoteOAuth.start(state, destinations, oauth_opts)
  end

  def on_select(_item, state), do: state

  # ── Private ─────────────────────────────────────────────────────────────────

  @spec all_description([ConnectionManager.destination()]) :: String.t()
  defp all_description(rows) do
    names = Enum.map(rows, & &1.name)

    summary =
      case names do
        [a, b] -> "#{a}, #{b}"
        [a, b, c] -> "#{a}, #{b}, #{c}"
        [a, b | rest] -> "#{a}, #{b} + #{length(rest)} more"
        other -> Enum.join(other, ", ")
      end

    "#{summary} · opens one browser tab per server sequentially"
  end

  @spec picker_context(Context.t()) :: map()
  defp picker_context(%Context{picker_ui: %{context: context}}) when is_map(context), do: context
  defp picker_context(%Context{}), do: %{}
end
