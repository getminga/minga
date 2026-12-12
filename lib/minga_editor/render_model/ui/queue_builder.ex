defmodule MingaEditor.RenderModel.UI.QueueBuilder do
  @moduledoc false

  alias MingaAgent.Session.QueuedInputSummary
  alias Minga.RenderModel.UI.Queue
  alias MingaEditor.Agent.QueueSurface
  alias MingaEditor.Frontend.Emit.Context
  alias MingaEditor.RenderModel.UI.EmptyStateBuilder
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState

  @visual_title "Queued"
  @close_hint {"q", "close", :close}
  @send_now_hint {"s", "send now", :send_now}

  @spec build(Context.t(), boolean()) :: Queue.t()
  def build(%Context{workspace: %{agent_ui: %{queue: queue}}} = ctx, true) do
    if QueueSurface.visible?(queue), do: visible(ctx, queue), else: %Queue{}
  end

  def build(%Context{}, false), do: %Queue{}

  @spec visible(Context.t(), QueueSurface.t()) :: Queue.t()
  defp visible(ctx, %QueueSurface{origin: origin} = queue) do
    {workspace, record} = QueueSurface.control_origin(origin)

    model = %Queue{
      visible?: true,
      focused?: QueueSurface.focused?(queue),
      workspace_id: workspace,
      record_id: record,
      title: @visual_title
    }

    present_contents(model, queue, stopped?(ctx))
  end

  @spec present_contents(Queue.t(), QueueSurface.t(), boolean()) :: Queue.t()
  defp present_contents(model, %{contents: nil}, _stopped),
    do: %{model | summary: "Loading queue…", hints: [@close_hint]}

  defp present_contents(model, %{contents: :unavailable}, _stopped),
    do: %{model | summary: "Queue unavailable", hints: [@close_hint]}

  defp present_contents(model, %{contents: %{pending: [], removed: []}}, _stopped) do
    empty =
      EmptyStateBuilder.empty_list(
        "Nothing queued.",
        "Messages queued while Minga works wait here.",
        [
          {:queue_return_to_composer, "Back to the composer", "↩"}
        ]
      )

    %{model | summary: "0 queued", hints: [@close_hint], empty: empty}
  end

  defp present_contents(model, %{contents: contents, selected_id: selected} = queue, stopped) do
    %{
      model
      | summary: summary(length(contents.pending), stopped),
        removed_note: removed_note(contents.removed),
        selected_id: selected,
        hints: row_hints(model.focused?, queue, stopped),
        pending: Enum.with_index(contents.pending, &row(&1, &2 + 1, send_now?(&1, stopped))),
        removed: Enum.with_index(contents.removed, &row(&1, &2 + 1, false))
    }
  end

  @spec stopped?(Context.t()) :: boolean()
  defp stopped?(%Context{intent: %{frame: %{shell_state: %TraditionalState{} = shell}}}),
    do: TraditionalState.agent(shell).runtime.status == :stopped

  defp stopped?(%Context{}), do: false

  @spec summary(non_neg_integer(), boolean()) :: String.t()
  defp summary(0, _stopped), do: "Nothing queued"
  defp summary(count, true), do: "#{count} queued, kept"
  defp summary(count, _stopped), do: "#{count} queued"

  @spec removed_note([QueuedInputSummary.t()]) :: String.t()
  defp removed_note([]), do: ""
  defp removed_note(_removed), do: "Removed, not sent. Up to eight, until you close Minga."

  # Put back is offered only when the newest removal can go beside the selection.
  @spec row_hints(boolean(), QueueSurface.t(), boolean()) :: [Queue.hint()]
  defp row_hints(false, _queue, _stopped), do: []

  defp row_hints(true, queue, stopped) do
    selected = QueueSurface.selected(queue)
    send_now = if send_now?(selected, stopped), do: [@send_now_hint], else: []

    case {selected, QueueSurface.restorable(queue)} do
      {nil, nil} ->
        [@close_hint]

      {nil, %QueuedInputSummary{}} ->
        [{"p", "put back", :paste_after}, @close_hint]

      {%QueuedInputSummary{}, nil} ->
        send_now ++ [{"dd", "remove", :remove}, {"↩", "edit", :edit}, @close_hint]

      {%QueuedInputSummary{}, %QueuedInputSummary{}} ->
        send_now ++
          [
            {"dd", "remove", :remove},
            {"p", "put back after", :paste_after},
            {"P", "put back before", :paste_before},
            {"↩", "edit", :edit},
            @close_hint
          ]
    end
  end

  # Send now is offered while Minga works on a message that waits for the turn to end; a steering message is already
  # sent now, and with the turn stopped nothing would read it.
  @spec send_now?(QueuedInputSummary.t() | nil, boolean()) :: boolean()
  defp send_now?(%QueuedInputSummary{kind: :follow_up}, false), do: true
  defp send_now?(_row, _stopped), do: false

  @spec row(QueuedInputSummary.t(), pos_integer(), boolean()) :: Queue.row()
  defp row(%QueuedInputSummary{identity: {id, revision}} = entry, index, send_now?) do
    %{
      id: id,
      revision: revision,
      kind: entry.kind,
      label: Integer.to_string(index),
      preview: preview(entry.preview),
      more_lines: entry.more_lines,
      attachments: Enum.take(entry.attachments, 32),
      attachment_count: entry.attachment_count,
      send_now?: send_now?
    }
  end

  # Line breaks and indentation stay, so code reads as it was typed; a tab is four spaces, other control
  # characters are spaces, and each line loses the trailing spaces that draw nothing.
  @spec preview(String.t()) :: String.t()
  defp preview(text) do
    preview =
      text
      |> String.replace("\t", "    ")
      |> String.replace(~r/[\x00-\x09\x0b-\x1f\x7f-\x9f]/u, " ")
      |> String.split("\n")
      |> Enum.map_join("\n", &String.trim_trailing/1)
      |> String.trim_trailing()
      |> String.trim_leading("\n")

    if String.trim(preview) == "", do: "Attachment-only input", else: preview
  end
end
