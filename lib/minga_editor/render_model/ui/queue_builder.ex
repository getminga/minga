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
  @send_idle_hint {"s", "send", :send_now}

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

    present_contents(model, queue, stopped?(ctx), working?(ctx))
  end

  @spec present_contents(Queue.t(), QueueSurface.t(), boolean(), boolean()) :: Queue.t()
  defp present_contents(model, %{contents: nil}, _stopped, _working),
    do: %{model | summary: "Loading queue…", hints: [@close_hint]}

  defp present_contents(model, %{contents: :unavailable}, _stopped, _working),
    do: %{model | summary: "Queue unavailable", hints: [@close_hint]}

  defp present_contents(model, %{contents: %{pending: [], removed: []}}, _stopped, _working) do
    empty = EmptyStateBuilder.empty_list("Nothing queued", "", [])

    %{model | summary: "0 queued", hints: [@close_hint], empty: empty}
  end

  defp present_contents(
         model,
         %{contents: contents, selected_id: selected} = queue,
         stopped,
         working
       ) do
    pending_pairs =
      Enum.with_index(contents.pending, &row_with_images(&1, &2 + 1, send_now?(&1)))

    removed_pairs = Enum.with_index(contents.removed, &row_with_images(&1, &2 + 1, false))
    pending = Enum.map(pending_pairs, &elem(&1, 0))
    removed = Enum.map(removed_pairs, &elem(&1, 0))

    message_images =
      for {_row, entry_images} <- pending_pairs ++ removed_pairs,
          entry_images != nil do
        entry_images
      end

    %{
      model
      | summary: summary(length(contents.pending), stopped),
        removed_note: removed_note(contents.removed),
        selected_id: selected,
        hints: row_hints(model.focused?, queue, working),
        pending: pending,
        removed: removed,
        message_images: message_images
    }
  end

  @spec row_with_images(QueuedInputSummary.t(), pos_integer(), boolean()) ::
          {Queue.row(), {pos_integer(), [Minga.RenderModel.UI.AgentChat.message_image()]} | nil}
  defp row_with_images(%QueuedInputSummary{identity: {id, revision}} = entry, index, send_now?) do
    {normalized_preview, mapped_images} =
      normalize_preview_with_images(entry.preview, entry.images)

    row = %{
      id: id,
      revision: revision,
      kind: entry.kind,
      label: Integer.to_string(index),
      preview: normalized_preview,
      more_lines: entry.more_lines,
      attachments: Enum.take(entry.attachments, 32),
      attachment_count: entry.attachment_count,
      send_now?: send_now?
    }

    entry_images =
      case mapped_images do
        [] ->
          nil

        images ->
          render_images =
            Enum.map(images, fn img ->
              available? = Map.get(img, :available?, true) == true

              %{
                start_byte: img.start_byte,
                end_byte: img.end_byte,
                label: img.label,
                filename: Path.basename(img.filename),
                media_type: img.media_type,
                byte_size: img.byte_size,
                sha256: if(available?, do: img.sha256, else: ""),
                available?: available?
              }
            end)

          {id, render_images}
      end

    {row, entry_images}
  end

  @spec stopped?(Context.t()) :: boolean()
  defp stopped?(%Context{intent: %{frame: %{shell_state: %TraditionalState{} = shell}}}),
    do: TraditionalState.agent(shell).runtime.status == :stopped

  defp stopped?(%Context{}), do: false

  @spec working?(Context.t()) :: boolean()
  defp working?(%Context{intent: %{frame: %{shell_state: %TraditionalState{} = shell}}}) do
    agent = TraditionalState.agent(shell)
    agent.stop_target != nil or MingaAgent.RuntimeState.busy?(agent.runtime)
  end

  defp working?(%Context{}), do: true

  @spec summary(non_neg_integer(), boolean()) :: String.t()
  defp summary(0, _stopped), do: "Nothing queued"
  defp summary(count, true), do: "#{count} queued, kept"
  defp summary(count, _stopped), do: "#{count} queued"

  @spec removed_note([QueuedInputSummary.t()]) :: String.t()
  defp removed_note([]), do: ""
  defp removed_note(_removed), do: "Removed, not sent. Up to eight, until you close Minga."

  # Put back is offered only when the newest removal can go beside the selection.
  @spec row_hints(boolean(), QueueSurface.t(), boolean()) :: [Queue.hint()]
  defp row_hints(false, _queue, _working), do: []

  defp row_hints(true, queue, working) do
    selected = QueueSurface.selected(queue)
    send_now = if send_now?(selected), do: [send_hint(working)], else: []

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

  @spec send_hint(boolean()) :: Queue.hint()
  defp send_hint(true), do: @send_now_hint
  defp send_hint(false), do: @send_idle_hint

  # Pending queued messages can always be sent explicitly: while Minga works it interrupts and sends now;
  # while idle or stopped (for example after restart recovery) it dispatches without aborting anything.
  @spec send_now?(QueuedInputSummary.t() | nil) :: boolean()
  defp send_now?(%QueuedInputSummary{}), do: true
  defp send_now?(_row), do: false

  # Line breaks and indentation stay, so code reads as it was typed; a tab is four spaces, other control
  # characters are spaces, and each line loses the trailing spaces that draw nothing.
  # Preserves real image byte spans through normalization while keeping `{0, 0}` off-preview sentinels untouched.
  @spec normalize_preview_with_images(String.t(), [QueuedInputSummary.image()]) ::
          {String.t(), [QueuedInputSummary.image()]}
  defp normalize_preview_with_images(text, []) do
    {preview(text), []}
  end

  defp normalize_preview_with_images(text, images) do
    {expanded, images} = expand_tabs_and_controls(text, images)
    {trimmed_lines, images} = trim_lines_with_images(expanded, images)
    trimmed_end = String.trim_trailing(trimmed_lines)
    leading_newlines = count_leading_newlines(trimmed_end)

    final_preview =
      binary_part(trimmed_end, leading_newlines, byte_size(trimmed_end) - leading_newlines)

    if String.trim(final_preview) == "" do
      cleared = Enum.map(images, &%{&1 | start_byte: 0, end_byte: 0})
      {"Attachment-only input", cleared}
    else
      final_bytes = byte_size(final_preview)

      mapped =
        Enum.map(images, &finalize_image_span(&1, leading_newlines, final_preview, final_bytes))

      {final_preview, mapped}
    end
  end

  @spec finalize_image_span(
          QueuedInputSummary.image(),
          non_neg_integer(),
          String.t(),
          non_neg_integer()
        ) :: QueuedInputSummary.image()
  defp finalize_image_span(%{start_byte: start_b, end_byte: end_b} = img, leading, preview, total)
       when end_b > start_b and start_b >= leading do
    s = start_b - leading
    e = end_b - leading

    if e <= total and binary_part(preview, s, e - s) == img.label do
      %{img | start_byte: s, end_byte: e}
    else
      %{img | start_byte: 0, end_byte: 0}
    end
  end

  defp finalize_image_span(img, _leading, _preview, _total),
    do: %{img | start_byte: 0, end_byte: 0}

  @spec expand_tabs_and_controls(String.t(), [QueuedInputSummary.image()]) ::
          {String.t(), [QueuedInputSummary.image()]}
  defp expand_tabs_and_controls(text, images) do
    {out_chunks, offset_map, _in_pos, _out_pos} =
      text
      |> String.graphemes()
      |> Enum.reduce({[], %{0 => 0}, 0, 0}, &expand_grapheme/2)

    expanded = out_chunks |> Enum.reverse() |> IO.iodata_to_binary()
    mapped = Enum.map(images, &remap_expanded_image(&1, offset_map))
    {expanded, mapped}
  end

  @spec expand_grapheme(
          String.t(),
          {[String.t()], %{non_neg_integer() => non_neg_integer()}, non_neg_integer(),
           non_neg_integer()}
        ) ::
          {[String.t()], %{non_neg_integer() => non_neg_integer()}, non_neg_integer(),
           non_neg_integer()}
  defp expand_grapheme(grapheme, {chunks, map, in_pos, out_pos}) do
    replacement = normalize_grapheme(grapheme)
    next_in = in_pos + byte_size(grapheme)
    next_out = out_pos + byte_size(replacement)
    {[replacement | chunks], Map.put(map, next_in, next_out), next_in, next_out}
  end

  @spec normalize_grapheme(String.t()) :: String.t()
  defp normalize_grapheme("\t"), do: "    "

  defp normalize_grapheme(grapheme) do
    if Regex.match?(~r/\A[\x00-\x09\x0b-\x1f\x7f-\x9f]\z/u, grapheme), do: " ", else: grapheme
  end

  @spec remap_expanded_image(QueuedInputSummary.image(), %{non_neg_integer() => non_neg_integer()}) ::
          QueuedInputSummary.image()
  defp remap_expanded_image(%{start_byte: start_b, end_byte: end_b} = img, offset_map)
       when end_b > start_b do
    case {Map.fetch(offset_map, start_b), Map.fetch(offset_map, end_b)} do
      {{:ok, s}, {:ok, e}} -> %{img | start_byte: s, end_byte: e}
      _other -> %{img | start_byte: 0, end_byte: 0}
    end
  end

  defp remap_expanded_image(img, _offset_map), do: img

  @spec trim_lines_with_images(String.t(), [QueuedInputSummary.image()]) ::
          {String.t(), [QueuedInputSummary.image()]}
  defp trim_lines_with_images(text, images) do
    lines = String.split(text, "\n")

    {trimmed_lines, removed_ranges, _pos} =
      Enum.reduce(lines, {[], [], 0}, fn line, {acc_lines, acc_ranges, pos} ->
        line_len = byte_size(line)
        trimmed = String.trim_trailing(line)
        trimmed_len = byte_size(trimmed)

        next_ranges =
          if trimmed_len < line_len do
            [{pos + trimmed_len, line_len - trimmed_len} | acc_ranges]
          else
            acc_ranges
          end

        {[trimmed | acc_lines], next_ranges, pos + line_len + 1}
      end)

    joined = trimmed_lines |> Enum.reverse() |> Enum.join("\n")
    ranges = Enum.reverse(removed_ranges)

    mapped =
      Enum.map(images, fn img ->
        if img.end_byte > img.start_byte do
          s_shift = sum_removed_before(ranges, img.start_byte)
          e_shift = sum_removed_before(ranges, img.end_byte)
          %{img | start_byte: img.start_byte - s_shift, end_byte: img.end_byte - e_shift}
        else
          img
        end
      end)

    {joined, mapped}
  end

  @spec sum_removed_before([{non_neg_integer(), non_neg_integer()}], non_neg_integer()) ::
          non_neg_integer()
  defp sum_removed_before(ranges, offset) do
    Enum.reduce(ranges, 0, fn {start, len}, acc ->
      cond do
        start + len <= offset -> acc + len
        start < offset -> acc + (offset - start)
        true -> acc
      end
    end)
  end

  @spec count_leading_newlines(String.t()) :: non_neg_integer()
  defp count_leading_newlines(<<"\n", rest::binary>>), do: 1 + count_leading_newlines(rest)
  defp count_leading_newlines(_other), do: 0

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
