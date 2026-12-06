defmodule MingaEditor.UI.Picker.NoticeSource do
  @moduledoc "Inspect the full explanation and ordered actions of an opened echo notice."

  @behaviour MingaEditor.UI.Picker.Source

  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.Commands.Search, as: SearchCommands
  alias MingaEditor.State
  alias MingaEditor.UI.Picker.{Context, Empty, Item}

  @impl true
  @spec title() :: String.t()
  def title, do: "Notice and next steps"

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(_context), do: []

  @impl true
  @spec empty(Empty.request()) :: Empty.t()
  def empty(%{context: %{id: id, message: message, actions: actions, project_query: query}}) do
    rows =
      Enum.map(actions, fn action ->
        ["notice_action", _, command] = String.split(action.id, ":", parts: 3)

        step =
          if command == "search_project", do: {:project_search, query}, else: {:command, command}

        Empty.row({id, step}, action.label, action.key)
      end)

    %Empty{title: message, rows: rows, typing?: false}
  end

  @impl true
  @spec on_select(Item.t(), State.t()) :: State.t()
  def on_select(
        %Item{id: {:next_step, {id, step}}},
        %{shell_runtime: %{state: %{notice: %{id: id}}}} = state
      ) do
    run_step(state, step)
  end

  def on_select(_item, state), do: state

  @spec run_step(State.t(), {:project_search, String.t() | nil} | {:command, String.t()}) ::
          State.t()
  defp run_step(state, {:project_search, query}),
    do: SearchCommands.open_project_search(state, query)

  defp run_step(state, {:command, command}),
    do: GuiActionHandler.dispatch(state, {:execute_command, command})
end
