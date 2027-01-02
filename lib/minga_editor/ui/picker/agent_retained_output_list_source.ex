defmodule MingaEditor.UI.Picker.AgentRetainedOutputListSource do
  @moduledoc "Chooses the exact verified retained output offer of a completed job or tool step."
  @behaviour MingaEditor.UI.Picker.Source

  alias Minga.RenderModel.UI.AgentChat.ToolCallView
  alias MingaAgent.ToolCall
  alias MingaAgent.Tools.OutputLimit
  alias MingaEditor.Agent.{ConnectionAction, RetainedOutputTarget, TranscriptNav}
  alias MingaEditor.Agent.UIState.TranscriptProjection
  alias MingaEditor.PickerUI
  alias MingaEditor.RenderModel.UI.{AgentChatBuilder, AgentChatResident}
  alias MingaEditor.RenderPipeline.Intent
  alias MingaEditor.Renderer.TranscriptUpdate
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.State
  alias MingaEditor.UI.Picker.{Context, Item}

  @typep output_row :: {RetainedOutputTarget.t(), String.t()}

  @doc "Opens the picker for all retained outputs in the current resident transcript."
  @spec open(State.t()) :: State.t()
  def open(state) do
    with {:ok, projection, rows} <- resident_outputs(state),
         [_ | _] = items <- Enum.map(rows, &item(&1, projection)) do
      PickerUI.open(state, __MODULE__, %{items: items})
    else
      _unavailable ->
        NoticeWorkflow.publish(state, "No retained output available in this conversation.")
    end
  end

  @doc "Opens retained output scoped to the focused activity rail when inside one, otherwise falls back to all resident retained outputs."
  @spec open_for_focus(State.t(), pos_integer()) :: State.t()
  def open_for_focus(state, message_id) when is_integer(message_id) and message_id > 0 do
    case resident_outputs(state) do
      {:ok, projection, rows} ->
        open_for_rail_ids(
          state,
          projection,
          rows,
          TranscriptNav.rail_entry_ids(projection, message_id)
        )

      :unavailable ->
        NoticeWorkflow.publish(state, "No retained output available in this conversation.")
    end
  end

  @spec open_for_rail_ids(
          State.t(),
          TranscriptProjection.t(),
          [output_row()],
          [pos_integer()]
        ) :: State.t()
  defp open_for_rail_ids(state, projection, rows, []), do: open_rows(state, projection, rows)

  defp open_for_rail_ids(state, projection, rows, rail_ids) do
    rail_set = MapSet.new(rail_ids)

    rail_rows =
      Enum.filter(rows, fn {%RetainedOutputTarget{message_id: id}, _step} ->
        MapSet.member?(rail_set, id)
      end)

    open_rail_rows(state, projection, rail_rows)
  end

  @spec open_rows(State.t(), TranscriptProjection.t(), [output_row()]) :: State.t()
  defp open_rows(state, projection, [_ | _] = rows) do
    PickerUI.open(state, __MODULE__, %{items: Enum.map(rows, &item(&1, projection))})
  end

  defp open_rows(state, _projection, []) do
    NoticeWorkflow.publish(state, "No retained output available in this conversation.")
  end

  @spec open_rail_rows(State.t(), TranscriptProjection.t(), [output_row()]) :: State.t()
  defp open_rail_rows(state, _projection, []) do
    NoticeWorkflow.publish(state, "No retained tool output in the focused activity rail.")
  end

  defp open_rail_rows(state, _projection, [{%RetainedOutputTarget{} = target, _step}]) do
    RetainedOutputTarget.open(state, target)
  end

  defp open_rail_rows(state, projection, rail_rows) do
    PickerUI.open(state, __MODULE__, %{items: Enum.map(rail_rows, &item(&1, projection))})
  end

  @doc "Returns true when `target` is a `:rail` navigation item in the current transcript."
  @spec rail_target?(State.t(), TranscriptNav.target()) :: boolean()
  def rail_target?(state, target) do
    with {:ok, _conversation, %{target: conn_target}} <- ConnectionAction.origin(state),
         {:ok, %{panel: %{transcript: projection}}} <- ConnectionAction.owner(state, conn_target) do
      projection
      |> TranscriptNav.items()
      |> TranscriptNav.kind_for(target) == :rail
    else
      _unavailable -> false
    end
  end

  @doc "Returns the verified retained output target for a specific transcript message ID, or nil."
  @spec target_for_message(State.t(), pos_integer()) :: RetainedOutputTarget.t() | nil
  def target_for_message(state, message_id) when is_integer(message_id) and message_id > 0 do
    with {:ok, _projection, rows} <- resident_outputs(state),
         {%RetainedOutputTarget{} = target, _step} <-
           Enum.find(rows, fn {%RetainedOutputTarget{message_id: id}, _step} ->
             id == message_id
           end) do
      target
    else
      _missing -> nil
    end
  end

  @impl true
  @spec title() :: String.t()
  def title, do: "View output from completed step"

  @impl true
  @spec label_style() :: MingaEditor.UI.Picker.Source.label_style()
  def label_style, do: :proportional

  @impl true
  @spec candidates(Context.t()) :: [Item.t()]
  def candidates(%Context{picker_ui: %{context: %{items: items}}}), do: items

  @impl true
  @spec on_select(Item.t(), State.t()) :: State.t()
  def on_select(%Item{id: %RetainedOutputTarget{} = target}, state) do
    with {:ok, _projection, rows} <- resident_outputs(state),
         {^target, _step} <- Enum.find(rows, fn {offered, _step} -> offered == target end) do
      RetainedOutputTarget.open(state, target)
    else
      _stale ->
        NoticeWorkflow.publish(state, "The displayed output changed or is no longer retained.")
    end
  end

  @spec resident_outputs(State.t()) ::
          {:ok, TranscriptProjection.t(), [output_row()]} | :unavailable
  defp resident_outputs(state) do
    with {:ok, _conversation, %{target: target}} <- ConnectionAction.origin(state),
         {:ok, %{panel: %{transcript: projection}}} <- ConnectionAction.owner(state, target),
         %Intent{} = intent <- Intent.from_editor_state(state),
         {:ok, resident} <-
           AgentChatBuilder.admit(nil, TranscriptUpdate.seed(projection, 0), intent) do
      {messages, _truncated?} = AgentChatResident.resident_messages(resident)
      {:ok, projection, Enum.flat_map(messages, &output_row/1)}
    else
      _unavailable -> :unavailable
    end
  end

  @spec output_row(Minga.RenderModel.UI.AgentChat.message()) :: [output_row()]
  defp output_row({id, {:tool_call, %ToolCallView{retained_output_offer: offer, step: step}}})
       when is_binary(offer),
       do: [{RetainedOutputTarget.new(offer, id), step}]

  defp output_row({id, {:styled_tool_call, tool, _lines}}),
    do: output_row({id, {:tool_call, tool}})

  defp output_row({id, body, _presentation}), do: output_row({id, body})

  defp output_row(_message), do: []

  @spec item(output_row(), TranscriptProjection.t()) :: Item.t()
  defp item({%RetainedOutputTarget{message_id: id} = target, step}, projection) do
    detail =
      case TranscriptProjection.visible_pair(projection, id) do
        {^id, {:tool_call, %ToolCall{name: "background_job", args: %{"command" => cmd}}}}
        when is_binary(cmd) and cmd != "" ->
          OutputLimit.truncate_utf8(cmd, 120, "…")

        {^id, {:tool_call, %ToolCall{name: name}}} ->
          name

        _other ->
          "step #{id}"
      end

    %Item{
      id: target,
      label: step,
      description: "#{detail} · step #{id}",
      search_text: "#{step} #{detail}"
    }
  end
end
