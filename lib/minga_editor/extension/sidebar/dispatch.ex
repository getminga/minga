defmodule MingaEditor.Extension.Sidebar.Dispatch do
  @moduledoc "Routes sidebar actions through advice and the registered replacement."

  alias Minga.Config.Advice
  alias MingaEditor.Extension.Sidebar
  alias MingaEditor.Extension.Sidebar.Entry
  alias MingaEditor.State

  @typep operation :: (State.t() -> State.t())

  @doc "Runs the action for the current offer or logical slot through shared advice."
  @spec run(State.t(), String.t(), String.t(), map(), operation()) :: State.t()
  def run(state, slot, action, context, execute) do
    table = state.interaction.advice_table
    Advice.wrap_sidebar(table, {:sidebar, slot, action}, context, execute).(state)
  end

  @doc "Routes a logical sidebar action to its selected replacement, with the original action as fallback."
  @spec route(State.t(), String.t(), String.t(), map(), operation(), operation()) :: State.t()
  def route(state, slot, action, context, stock, retire_stock) do
    run(state, slot, action, context, fn editor ->
      table = Sidebar.table_for(editor)

      case Sidebar.replacement(table, slot) do
        %Entry{} = provider ->
          invoke_provider(provider, editor, action, context, stock, retire_stock)

        nil ->
          stock.(editor)
      end
    end)
  end

  @spec invoke_provider(Entry.t(), State.t(), String.t(), map(), operation(), operation()) ::
          State.t()
  defp invoke_provider(provider, editor, action, context, stock, retire_stock) do
    table = Sidebar.table_for(editor)

    case Sidebar.invoke(provider, editor, action, context) do
      {:ok, next} ->
        next |> retire_stock.() |> Sidebar.clear_file_tree_focus_if_superseded(table)

      _unhandled ->
        hide_unhandled_provider(table, provider, action)
        stock.(editor)
    end
  end

  @spec hide_unhandled_provider(Sidebar.table(), Entry.t(), String.t()) :: :ok
  defp hide_unhandled_provider(table, provider, action)
       when action in ["activate", "toggle", "reveal"] do
    Sidebar.set_focused(table, provider.source, provider.id, false)
    Sidebar.set_visible(table, provider.source, provider.id, false)
    :ok
  end

  defp hide_unhandled_provider(_table, _provider, _action), do: :ok
end
