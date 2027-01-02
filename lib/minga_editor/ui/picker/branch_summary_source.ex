defmodule MingaEditor.UI.Picker.BranchSummarySource do
  @moduledoc """
  Offers to summarize the branch of an agent conversation that a `/branch` or `/switch` leaves, as pi's `/tree` does.

  Choosing a row moves to the other branch, with or without a summary of the work on the branch being left. Cancelling the picker cancels the move.
  """

  @behaviour MingaEditor.UI.Picker.Source

  alias MingaAgent.Branch
  alias MingaAgent.Session
  alias MingaEditor.Agent.ConnectionAction
  alias MingaEditor.Agent.SlashCommand
  alias MingaEditor.PickerUI
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State
  alias MingaEditor.UI.Picker.{Context, Item}

  @doc "Opens the offer for a move to `target` that leaves `leaving` messages behind."
  @spec open(State.t(), Session.branch_target(), pos_integer(), keyword()) :: State.t()
  def open(state, target, leaving, branch_opts \\ [])
      when is_integer(leaving) and leaving > 0 and is_list(branch_opts) do
    PickerUI.open(state, __MODULE__, %{target: target, leaving: leaving, branch_opts: branch_opts})
  end

  @impl true
  @spec title() :: String.t()
  def title, do: "Summarize the branch you are leaving?"

  @impl true
  @spec layout() :: MingaEditor.UI.Picker.Source.layout()
  def layout, do: :centered

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(%Context{picker_ui: %{context: %{target: target, leaving: leaving} = context}}) do
    branch_opts = Map.get(context, :branch_opts, [])
    meta = %{branch_opts: branch_opts}

    [
      %Item{
        id: {target, :summarize},
        label: "Summarize and #{move_words(target, branch_opts)}",
        description:
          "Carries the work on the branch you leave (#{Minga.Core.Plural.count(leaving, "message", "messages")}) into the one you go to",
        meta: meta
      },
      %Item{
        id: {target, :skip},
        label: "#{String.capitalize(move_words(target, branch_opts))} without a summary",
        description: "The branch you leave stays saved; its work is not carried over",
        meta: meta
      }
    ]
  end

  def candidates(_context), do: []

  @impl true
  @spec on_select(Item.t(), State.t()) :: State.t()
  def on_select(%Item{id: {target, choice}, meta: meta}, state)
      when choice in [:summarize, :skip] do
    branch_opts = Map.get(meta || %{}, :branch_opts, [])

    move_opts =
      [summarize: choice == :summarize] ++ Keyword.take(branch_opts, [:expected, :display_turn])

    if guard_current?(state, Keyword.get(branch_opts, :guard)) do
      case SlashCommand.move_branch(state, target, move_opts) do
        {:ok, state} -> state
        {:error, message} -> publish_branch_error(state, message)
      end
    else
      NoticeWorkflow.publish_failure(state, Branch.stale_notice())
    end
  end

  @spec guard_current?(State.t(), map() | nil) :: boolean()
  defp guard_current?(_state, nil), do: true

  defp guard_current?(state, %{conversation_id: id, target: target}) do
    match?({:ok, ^id, %{target: ^target}}, ConnectionAction.origin(state))
  end

  @spec publish_branch_error(State.t(), String.t()) :: State.t()
  defp publish_branch_error(state, message) do
    if message == Branch.stale_notice(),
      do: NoticeWorkflow.publish_failure(state, message),
      else: NoticeWorkflow.publish(state, message)
  end

  @spec move_words(Session.branch_target(), keyword()) :: String.t()
  defp move_words({:turn, turn}, branch_opts),
    do: "branch at turn #{Keyword.get(branch_opts, :display_turn) || turn}"

  defp move_words({:branch, index}, _branch_opts), do: "switch to branch #{index}"
end
