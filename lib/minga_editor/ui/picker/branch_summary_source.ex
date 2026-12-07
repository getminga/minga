defmodule MingaEditor.UI.Picker.BranchSummarySource do
  @moduledoc """
  Offers to summarize the branch of an agent conversation that a `/branch` or `/switch` leaves, as pi's `/tree` does.

  Choosing a row moves to the other branch, with or without a summary of the work on the branch being left. Cancelling the picker cancels the move.
  """

  @behaviour MingaEditor.UI.Picker.Source

  alias MingaAgent.Session
  alias MingaEditor.Agent.SlashCommand
  alias MingaEditor.PickerUI
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State
  alias MingaEditor.UI.Picker.{Context, Item}

  @doc "Opens the offer for a move to `target` that leaves `leaving` messages behind."
  @spec open(State.t(), Session.branch_target(), pos_integer()) :: State.t()
  def open(state, target, leaving) when is_integer(leaving) and leaving > 0 do
    PickerUI.open(state, __MODULE__, %{target: target, leaving: leaving})
  end

  @impl true
  @spec title() :: String.t()
  def title, do: "Summarize the branch you are leaving?"

  @impl true
  @spec layout() :: MingaEditor.UI.Picker.Source.layout()
  def layout, do: :centered

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(%Context{picker_ui: %{context: %{target: target, leaving: leaving}}}) do
    [
      %Item{
        id: {target, :summarize},
        label: "Summarize and #{move_words(target)}",
        description:
          "Carries the work on the branch you leave (#{Minga.Core.Plural.count(leaving, "message", "messages")}) into the one you go to"
      },
      %Item{
        id: {target, :skip},
        label: "#{String.capitalize(move_words(target))} without a summary",
        description: "The branch you leave stays saved; its work is not carried over"
      }
    ]
  end

  def candidates(_context), do: []

  @impl true
  @spec on_select(Item.t(), State.t()) :: State.t()
  def on_select(%Item{id: {target, choice}}, state) when choice in [:summarize, :skip] do
    case SlashCommand.move_branch(state, target, summarize: choice == :summarize) do
      {:ok, state} -> state
      {:error, message} -> NoticeWorkflow.publish(state, message)
    end
  end

  @spec move_words(Session.branch_target()) :: String.t()
  defp move_words({:turn, turn}), do: "branch at turn #{turn}"
  defp move_words({:branch, index}), do: "switch to branch #{index}"
end
