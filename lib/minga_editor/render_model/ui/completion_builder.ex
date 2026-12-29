defmodule MingaEditor.RenderModel.UI.CompletionBuilder do
  @moduledoc false

  alias Minga.Editing.Completion, as: EditingCompletion
  alias Minga.RenderModel.UI.Completion
  alias Minga.RenderModel.UI.Completion.Item
  alias Minga.RenderModel.UI.HoverPopup.Line
  alias MingaAgent.Markdown
  alias MingaEditor.RenderModel.UI.HoverPopupBuilder
  alias MingaEditor.FoldMap
  alias MingaEditor.Frontend.Emit.Context
  alias MingaEditor.Renderer.Gutter
  alias MingaEditor.Viewport

  # Cap the selected item's documentation at 4 KiB of UTF-8. Docs re-emit on
  # every selection move, so a small cap keeps the per-keystroke payload bounded.
  # The cap applies to the Markdown source, before it is split into styled lines.
  @doc_byte_cap 4096

  @spec build(Context.t()) :: Completion.t()
  def build(%{completion: comp} = ctx) do
    if EditingCompletion.has_candidates?(comp) do
      {cursor_row, cursor_col} = current_cursor_screen_pos(ctx)
      completion_model(comp, completion_generation(ctx), cursor_row, cursor_col)
    else
      %Completion{}
    end
  end

  @spec completion_generation(map()) :: non_neg_integer()
  defp completion_generation(%{intent: %{frame: %{shell_state: shell_state}}}) do
    shell_state
    |> MingaEditor.Shell.Traditional.State.modal()
    |> MingaEditor.State.ModalOverlay.completion_generation()
  end

  defp completion_generation(_ctx), do: 0

  @spec completion_model(
          EditingCompletion.t(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) ::
          Completion.t()
  defp completion_model(%EditingCompletion{} = comp, generation, cursor_row, cursor_col) do
    {items, selected_offset} = EditingCompletion.visible_items(comp)

    %Completion{
      visible?: true,
      generation: generation,
      cursor_row: cursor_row,
      cursor_col: cursor_col,
      selected_offset: selected_offset,
      selected_item_id: selected_wire_id(comp),
      items: Enum.map(items, &item_model/1),
      documentation: selected_documentation(comp),
      total_count: comp.total_count,
      matched_count: comp.matched_count,
      incomplete?: comp.incomplete?
    }
  end

  # The selected item's Markdown, capped at @doc_byte_cap and styled like hover documentation.
  @spec selected_documentation(EditingCompletion.t()) :: [Line.t()]
  defp selected_documentation(%EditingCompletion{} = comp) do
    case EditingCompletion.selected_item(comp) do
      %{documentation: doc} when is_binary(doc) and doc != "" ->
        doc |> truncate_utf8(@doc_byte_cap) |> Markdown.parse() |> HoverPopupBuilder.lines()

      _ ->
        []
    end
  end

  @spec truncate_utf8(String.t(), non_neg_integer()) :: String.t()
  defp truncate_utf8(text, cap) when byte_size(text) <= cap, do: text

  defp truncate_utf8(text, cap) do
    # Take whole codepoints up to the byte cap; never split a multi-byte char.
    text
    |> binary_part(0, cap)
    |> trim_to_valid_utf8()
  end

  # Drop any trailing bytes that form an incomplete (split) UTF-8 codepoint after
  # a hard byte-length cut, so the result is always valid UTF-8.
  @spec trim_to_valid_utf8(binary()) :: String.t()
  defp trim_to_valid_utf8(bin) when byte_size(bin) == 0, do: ""

  defp trim_to_valid_utf8(bin) do
    if String.valid?(bin) do
      bin
    else
      trim_to_valid_utf8(binary_part(bin, 0, byte_size(bin) - 1))
    end
  end

  @spec item_model(EditingCompletion.item()) :: Item.t()
  defp item_model(item) do
    %Item{
      id: EditingCompletion.Item.wire_id(item),
      source: item.source,
      kind: completion_kind(Map.get(item, :kind, :text)),
      label: Map.get(item, :label, ""),
      detail: Map.get(item, :detail, "") || "",
      match_ranges:
        Enum.map(item.match_ranges, fn {start, length} -> %{start: start, length: length} end)
    }
  end

  @spec selected_wire_id(EditingCompletion.t()) :: String.t()
  defp selected_wire_id(%EditingCompletion{} = completion) do
    case EditingCompletion.selected_item(completion) do
      %EditingCompletion.Item{} = item -> EditingCompletion.Item.wire_id(item)
      nil -> ""
    end
  end

  @spec completion_kind(atom()) :: Item.kind()
  defp completion_kind(kind)
       when kind in [
              :function,
              :method,
              :variable,
              :field,
              :module,
              :keyword,
              :snippet,
              :constant,
              :struct,
              :enum
            ],
       do: kind

  defp completion_kind(_kind), do: :text

  @spec current_cursor_screen_pos(Context.t()) :: {non_neg_integer(), non_neg_integer()}
  defp current_cursor_screen_pos(ctx) do
    active = ctx.windows.active
    layout = ctx.layout

    case {Map.get(layout.window_layouts, active), Map.get(ctx.windows.map, active)} do
      {%{content: {row, col, _w, _h}}, %{content: {:buffer, buf}, viewport: viewport} = window}
      when is_pid(buf) ->
        {{line, column}, gutter_width} = cursor_and_gutter(ctx, window, buf)
        visible_line = visible_cursor_line(window, line)

        {
          max(row + visible_line - viewport.top, 0),
          max(col + column + gutter_width - viewport.left, 0)
        }

      {%{content: {row, col, _w, _h}}, _window} ->
        {row, col}

      _ ->
        {0, 0}
    end
  end

  @spec cursor_and_gutter(
          map(),
          MingaEditor.Window.t() | MingaEditor.Renderer.RenderWindow.t(),
          pid()
        ) ::
          {{non_neg_integer(), non_neg_integer()}, non_neg_integer()}
  defp cursor_and_gutter(
         %{
           intent: %{
             frame: %{
               status_bar_data: %{
                 common: %{
                   completion_anchor: {buf, cursor, total_lines, line_number_style}
                 }
               }
             }
           }
         },
         _window,
         buf
       ) do
    number_width =
      if line_number_style == :none, do: 0, else: Viewport.gutter_width(total_lines)

    {cursor, Gutter.total_width(number_width)}
  end

  defp cursor_and_gutter(_ctx, %{cursor: cursor, render_cache: cache}, _buf) do
    gutter_width =
      case cache do
        %{last_gutter_w: width} when is_integer(width) and width >= 0 ->
          width

        %{last_line_count: count} when is_integer(count) and count > 0 ->
          Gutter.total_width(Viewport.gutter_width(count))

        _other ->
          Gutter.total_width(Viewport.gutter_width(1))
      end

    {cursor, gutter_width}
  end

  @spec visible_cursor_line(MingaEditor.Window.t(), non_neg_integer()) :: non_neg_integer()
  defp visible_cursor_line(%{fold_map: fold_map}, line) do
    if FoldMap.empty?(fold_map), do: line, else: FoldMap.buffer_to_visible(fold_map, line)
  end
end
