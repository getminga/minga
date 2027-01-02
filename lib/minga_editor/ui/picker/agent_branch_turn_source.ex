defmodule MingaEditor.UI.Picker.AgentBranchTurnSource do
  @moduledoc """
  Picks an active user turn to branch from without counting raw transcript entries.

  Each candidate keeps its exact 0-based `transcript.active` entry index and a stale-conversation guard capturing the conversation origin, transcript epoch, entry count, last entry ID, and source cursor. Selecting a turn rejects stale picks, while cancelling preserves the composer draft.
  """

  @behaviour MingaEditor.UI.Picker.Source

  alias MingaAgent.Branch
  alias MingaAgent.Session.ConnectionTarget
  alias MingaEditor.Agent.ConnectionAction
  alias MingaEditor.Agent.SlashCommand
  alias MingaEditor.Agent.UIState.TranscriptProjection
  alias MingaEditor.PickerUI
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.UI.Picker.{Context, Empty, GroupNotice, Item}
  alias MingaEditor.UI.Picker.Item.Status

  @group_title "Turns"
  @snippet_max_graphemes 96

  @typedoc "Conversation snapshot identity verified when confirming a branch turn pick."
  @type guard :: %{
          conversation_id: String.t(),
          target: ConnectionTarget.t(),
          epoch: non_neg_integer(),
          entry_count: non_neg_integer(),
          last_entry_id: pos_integer() | nil,
          source_cursor: term()
        }

  @doc "Opens the branch-turn picker for the focused conversation."
  @spec open(EditorState.t()) :: EditorState.t()
  def open(%EditorState{} = state) do
    case ConnectionAction.origin(state) do
      {:ok, id, %{target: target}} ->
        projection = state.workspace.agent_ui.panel.transcript

        case TranscriptProjection.user_turns(projection) do
          [] ->
            NoticeWorkflow.publish(state, "No user turns to branch from in this conversation.")

          turns ->
            guard = transcript_guard(projection, id, target)
            PickerUI.open(state, __MODULE__, %{guard: guard, turns: turns})
        end

      {:error, _reason} ->
        NoticeWorkflow.publish(state, "Open an Agent session to branch this conversation.")
    end
  end

  @doc "Returns the history-only warning shown once above the turn rows."
  @spec group_notices(Context.t()) :: [GroupNotice.t()]
  def group_notices(_context) do
    [
      GroupNotice.new(
        @group_title,
        Status.new(:warn, "History only"),
        Branch.history_only_notice()
      )
    ]
  end

  @doc "Dismisses this picker when workspace navigation leaves its owning conversation."
  @spec dismiss_if_stale(EditorState.t()) :: EditorState.t()
  def dismiss_if_stale(
        %EditorState{
          shell_runtime: %{
            state: %{
              modal: {:picker, %{picker_ui: %{source: __MODULE__, context: %{guard: guard}}}}
            }
          }
        } = state
      ) do
    if current?(state, guard), do: state, else: PickerUI.close(state)
  end

  def dismiss_if_stale(%EditorState{} = state), do: state

  @impl true
  @spec title() :: String.t()
  def title, do: "Branch at turn"

  @impl true
  @spec layout() :: MingaEditor.UI.Picker.Source.layout()
  def layout, do: :centered

  @impl true
  @spec row_layout() :: MingaEditor.UI.Picker.Source.row_layout()
  def row_layout, do: :inline

  @impl true
  @spec placeholder() :: String.t()
  def placeholder, do: "Filter turns…"

  @impl true
  @spec confirm_word() :: String.t()
  def confirm_word, do: "branch"

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(%Context{picker_ui: %{context: %{guard: guard, turns: turns}}}) do
    Enum.map(turns, &turn_item(&1, guard))
  end

  def candidates(_context), do: []

  @impl true
  @spec empty(Empty.request()) :: Empty.t()
  def empty(_request) do
    %Empty{title: "No matching turns", why: Branch.history_only_notice(), rows: []}
  end

  @impl true
  @spec on_select(Item.t(), EditorState.t()) :: EditorState.t()
  def on_select(
        %Item{
          meta: %{
            guard: guard,
            entry_index: entry_index,
            entry_id: entry_id,
            turn_number: turn_number
          }
        },
        state
      )
      when is_integer(entry_index) and entry_index >= 0 and is_integer(entry_id) and entry_id > 0 do
    if current?(state, guard) do
      case SlashCommand.offer_turn_branch(state, entry_index, entry_id,
             guard: guard,
             turn_number: turn_number
           ) do
        {:ok, next} -> next
        {:error, message} -> NoticeWorkflow.publish_failure(state, message)
      end
    else
      NoticeWorkflow.publish_failure(state, Branch.stale_notice())
    end
  end

  def on_select(_item, state), do: state

  @spec turn_item(TranscriptProjection.Index.user_turn(), guard()) :: Item.t()
  defp turn_item(turn, guard) do
    snippet = format_snippet(turn.text)
    timestamp = format_timestamp(turn.occurred_at)
    label = "Turn #{turn.turn_number}"

    %Item{
      id: {:branch_turn, turn.entry_id, turn.entry_index},
      label: label,
      description: snippet,
      annotation: timestamp,
      group: @group_title,
      search_text: String.trim("#{label} #{snippet} #{timestamp}"),
      meta: %{
        guard: guard,
        turn_number: turn.turn_number,
        entry_id: turn.entry_id,
        entry_index: turn.entry_index
      }
    }
  end

  @spec current?(EditorState.t(), guard()) :: boolean()
  defp current?(state, %{conversation_id: id, target: target} = guard) do
    case ConnectionAction.origin(state) do
      {:ok, ^id, %{target: ^target}} ->
        transcript_guard(state.workspace.agent_ui.panel.transcript, id, target) == guard

      _other ->
        false
    end
  end

  @spec transcript_guard(TranscriptProjection.t(), String.t(), ConnectionTarget.t()) :: guard()
  defp transcript_guard(projection, id, target) do
    %{
      conversation_id: id,
      target: target,
      epoch: TranscriptProjection.presentation_epoch(projection),
      entry_count: TranscriptProjection.source_count(projection),
      last_entry_id: TranscriptProjection.last_entry_id(projection),
      source_cursor: projection.source_cursor
    }
  end

  @spec format_snippet(String.t()) :: String.t()
  defp format_snippet(text) do
    collapsed =
      text
      |> String.replace(~r/\s+/, " ")
      |> String.trim()

    cond do
      collapsed == "" ->
        "(empty prompt)"

      String.length(collapsed) > @snippet_max_graphemes ->
        String.slice(collapsed, 0, @snippet_max_graphemes - 1) <> "…"

      true ->
        collapsed
    end
  end

  @spec format_timestamp(DateTime.t() | nil) :: String.t() | nil
  defp format_timestamp(%DateTime{} = dt), do: Minga.Log.LocalTime.format(dt, "%-I:%M %p")
  defp format_timestamp(nil), do: nil
end
