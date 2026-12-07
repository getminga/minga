defmodule MingaEditor.UI.Picker.NoticeSource do
  @moduledoc "Inspect the full explanation and ordered actions of an opened echo notice."

  @behaviour MingaEditor.UI.Picker.Source

  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.Commands.Search, as: SearchCommands
  alias MingaEditor.Shell.Traditional.BlockedReviewWorkflow
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State
  alias MingaEditor.UI.Picker.{Context, Empty, Item}

  @typep step ::
           {:project_search, String.t() | nil}
           | {:blocked_review, BlockedReviewWorkflow.inspection() | nil, :keep | :reject}
           | {:command, String.t()}

  @impl true
  @spec title() :: String.t()
  def title, do: "Notice and next steps"

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(_context), do: []

  @impl true
  @spec empty(Empty.request()) :: Empty.t()
  def empty(%{context: %{id: id, message: message, actions: actions} = captured}) do
    rows =
      Enum.map(actions, fn action ->
        ["notice_action", _, command] = String.split(action.id, ":", parts: 3)

        step = captured_step(command, captured)

        Empty.row({id, captured.action_source, step}, action.label, action.key)
      end)

    %Empty{title: message, rows: rows, typing?: false}
  end

  @spec captured_step(String.t(), MingaEditor.Shell.Traditional.NoticeWorkflow.inspection()) ::
          step()
  defp captured_step("search_project", captured), do: {:project_search, captured.project_query}

  defp captured_step("reject_blocking_change", captured),
    do: {:blocked_review, captured.blocked_review, :reject}

  defp captured_step("keep_blocking_change", captured),
    do: {:blocked_review, captured.blocked_review, :keep}

  defp captured_step(command, _captured), do: {:command, command}

  @impl true
  @spec on_select(Item.t(), State.t()) :: State.t()
  def on_select(
        %Item{id: {:next_step, {id, source, step}}},
        %{shell_runtime: %{state: %{notice: %{id: id}}}} = state
      ) do
    if NoticeWorkflow.source_current?(state, source), do: run_step(state, step), else: state
  end

  def on_select(_item, state), do: state

  @spec run_step(State.t(), step()) :: State.t()
  defp run_step(state, {:project_search, query}),
    do: SearchCommands.open_project_search(state, query)

  defp run_step(state, {:blocked_review, captured, decision}),
    do: BlockedReviewWorkflow.decide_inspection(state, captured, decision)

  defp run_step(state, {:command, command}),
    do: GuiActionHandler.dispatch(state, {:execute_command, command})
end
