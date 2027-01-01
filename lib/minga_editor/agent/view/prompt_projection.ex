defmodule MingaEditor.Agent.View.PromptProjection do
  @moduledoc """
  One source-backed, byte-correct projection for prompt wrapping, geometry and input.

  Row topology depends on source content and physical capacity, never the cursor.
  A full final row reserves an EOF insertion continuation even away from EOF.
  Explicit newlines already provide subsequent source rows; interior line ends retain the ordinary wrapped-editor right-edge position without extra blank rows.
  """

  alias Minga.Buffer
  alias Minga.Core.Decorations
  alias Minga.Core.Plural
  alias Minga.Core.Unicode
  alias Minga.Core.WidthOracle
  alias Minga.Core.WidthOracle.Monospace
  alias Minga.Core.WrapMap
  alias Minga.RenderModel.Window.InlineObject
  alias MingaAgent.DraftFileMentions
  alias MingaAgent.DraftImages
  alias MingaEditor.Agent.PromptViewport
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Agent.UIState.Panel
  alias MingaEditor.RenderModel.Window.SourceOffsetMap

  @type position :: PromptViewport.position()

  @typedoc "An inline object drawn in place of a marker or collapsed paste, in display columns of the composed logical line."
  @type inline_object :: %{
          kind: InlineObject.kind(),
          source_col: non_neg_integer(),
          start_col: non_neg_integer(),
          end_col: non_neg_integer(),
          object_id: non_neg_integer(),
          label: String.t(),
          accessibility_label: String.t()
        }

  @type visual_row :: %{
          text: String.t(),
          logical_line: non_neg_integer(),
          visual_index: non_neg_integer(),
          offset_map: SourceOffsetMap.t(),
          start_col: non_neg_integer(),
          end_col: non_neg_integer(),
          pill?: boolean(),
          objects: [inline_object()]
        }
  # The composer grows with a multi-line draft to about ten lines, then scrolls inside itself.
  @max_visible_rows 10
  # Paste ids start above DraftImages' 0xFFFD cap so paste and image capsules never share an atlas or hover identity.
  @paste_object_id_base 0x10000

  @enforce_keys [
    :buffer,
    :version,
    :sequence,
    :lines,
    :cursor,
    :columns,
    :visible_rows,
    :rows,
    :scroll,
    :oracle
  ]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          buffer: pid(),
          version: non_neg_integer(),
          sequence: non_neg_integer(),
          lines: [String.t()],
          cursor: position(),
          columns: pos_integer(),
          visible_rows: pos_integer(),
          rows: [visual_row()],
          scroll: non_neg_integer(),
          oracle: WidthOracle.t()
        }

  @spec build(Panel.t(), pos_integer(), keyword()) :: t()
  def build(%Panel{} = panel, fallback_columns, opts \\ []) do
    # The range is clamped by Buffer's line store, not allocated at this size.
    buffer = Panel.input_buffer(panel)
    snapshot = Buffer.render_snapshot(buffer, 0, 0xFFFFFFFF)
    {columns, capacity} = PromptViewport.capacity(panel.prompt_viewport, fallback_columns)
    oracle = Keyword.get(opts, :oracle, %Monospace{})

    {wrap_width, wrap_oracle} =
      PromptViewport.wrap_budget(panel.prompt_viewport, fallback_columns, oracle)

    rows =
      snapshot.lines
      |> Enum.with_index()
      |> Enum.flat_map(fn {source, line} ->
        {text, offset_map, pill?, objects, unbreakable} = compose_line(source, line, panel)

        [wrapped] =
          WrapMap.compute([text], wrap_width,
            breakindent: false,
            oracle: wrap_oracle,
            unbreakable: unbreakable
          )

        wrapped =
          if line == snapshot.line_count - 1,
            do: insertion_row(wrapped, text, wrap_width, wrap_oracle),
            else: wrapped

        {segments, _end_position} =
          Enum.map_reduce(wrapped, {0, 0, 0}, fn row, {visual_index, utf16, column} ->
            end_utf16 = utf16 + utf16_length(row.source_text)
            end_col = column + WidthOracle.display_width(oracle, row.source_text)
            segment = {row.source_text, visual_index, utf16, end_utf16, column, end_col}
            {segment, {visual_index + 1, end_utf16, end_col}}
          end)

        boundaries =
          Enum.flat_map(segments, fn {_text, _index, start, stop, _col, _end_col} ->
            [{start, :start}, {stop, :end}]
          end)

        source_bytes =
          offset_map
          |> SourceOffsetMap.composed_utf16_to_source_bytes(boundaries)
          |> Enum.chunk_every(2)

        Enum.zip_with(segments, source_bytes, fn {row_text, visual_index, start, stop, column,
                                                  end_col},
                                                 [source_start, source_end] ->
          %{
            text: row_text,
            logical_line: line,
            visual_index: visual_index,
            offset_map: SourceOffsetMap.slice(offset_map, source_start, source_end, start, stop),
            start_col: column,
            end_col: end_col,
            pill?: pill?,
            objects: objects
          }
        end)
      end)

    row_count = length(rows)
    visible = max(1, min(row_count, min(capacity, @max_visible_rows)))

    projection = %__MODULE__{
      buffer: buffer,
      version: snapshot.version,
      sequence: snapshot.change_sequence,
      lines: snapshot.lines,
      cursor: snapshot.cursor,
      columns: columns,
      visible_rows: visible,
      rows: rows,
      scroll: 0,
      oracle: oracle
    }

    marker = {snapshot.version, snapshot.cursor}
    reading_anchor = PromptViewport.reading_anchor(panel.prompt_viewport, marker)
    scroll = min(scroll_top(projection, reading_anchor), max(row_count - visible, 0))

    %{projection | scroll: scroll}
  end

  @spec visible(t()) :: [visual_row()]
  def visible(%__MODULE__{} = projection),
    do: Enum.slice(projection.rows, projection.scroll, projection.visible_rows)

  @spec anchor(t(), non_neg_integer()) :: PromptViewport.anchor()
  def anchor(%__MODULE__{} = projection, index) do
    row = Enum.at(projection.rows, index)
    {row.logical_line, row.visual_index}
  end

  @doc """
  Snaps an interior byte offset on a collapsed paste line to `0` (`:start`) or `byte_size(source)` (`:end`).

  Leaves non-paste lines and offsets at or past the end of the placeholder unchanged.
  """
  @spec snap_paste_byte(String.t(), non_neg_integer(), :start | :end) :: non_neg_integer()
  def snap_paste_byte(source, byte, side \\ :start)

  def snap_paste_byte(source, byte, side)
      when is_binary(source) and is_integer(byte) and byte >= 0 and side in [:start, :end] do
    if UIState.paste_block_index(source) != nil and byte < byte_size(source) do
      if side == :start, do: 0, else: byte_size(source)
    else
      byte
    end
  end

  @doc """
  Widens a characterwise selection `{anchor, cursor}` across any collapsed paste placeholder touched by either end.

  Returns ordered inclusive `{from, to}` positions for both selection highlighting and Visual commands.
  """
  @spec characterwise_selection_bounds([String.t()], position(), position()) ::
          {position(), position()}
  def characterwise_selection_bounds(lines, anchor, cursor) do
    {from, to} = if anchor <= cursor, do: {anchor, cursor}, else: {cursor, anchor}

    snap_characterwise_endpoints(
      from,
      Enum.at(lines, elem(from, 0), ""),
      to,
      Enum.at(lines, elem(to, 0), "")
    )
  end

  @doc """
  Resolves characterwise `{anchor, cursor}` against a prompt buffer, widening touched collapsed paste placeholders.
  """
  @spec buffer_characterwise_selection_bounds(pid(), position(), position()) ::
          {position(), position()}
  def buffer_characterwise_selection_bounds(buffer, anchor, cursor) when is_pid(buffer) do
    {{from_line, _} = from, {to_line, _} = to} =
      if anchor <= cursor, do: {anchor, cursor}, else: {cursor, anchor}

    from_source = buffer_line(buffer, from_line)
    to_source = if to_line == from_line, do: from_source, else: buffer_line(buffer, to_line)
    snap_characterwise_endpoints(from, from_source, to, to_source)
  end

  @spec buffer_line(pid(), non_neg_integer()) :: String.t()
  defp buffer_line(buffer, line) do
    case Buffer.lines(buffer, line, 1) do
      [text] -> text
      _ -> ""
    end
  end

  @spec snap_characterwise_endpoints(position(), String.t(), position(), String.t()) ::
          {position(), position()}
  defp snap_characterwise_endpoints(
         {from_line, from_byte},
         from_source,
         {to_line, to_byte},
         to_source
       ) do
    snapped_from = {from_line, snap_paste_byte(from_source, from_byte, :start)}
    snapped_end = snap_paste_byte(to_source, to_byte, :end)

    snapped_to =
      if snapped_end > to_byte,
        do: {to_line, snapped_end - 1},
        else: {to_line, to_byte}

    {snapped_from, snapped_to}
  end

  @spec position(t(), position()) :: {non_neg_integer(), non_neg_integer()}
  def position(%__MODULE__{} = projection, {line, byte}) do
    {[%{offset_map: offset_map} | _] = line_rows, index} =
      rows_from_line(projection.rows, line, 0)

    byte = snap_paste_byte(offset_map.source_text, byte)

    composed = SourceOffsetMap.source_to_composed_utf16(offset_map, byte, :start)
    {row, index} = row_at_composed_utf16(line_rows, line, composed, index)

    local = max(composed - row.offset_map.composed_start_utf16, 0)
    prefix = utf16_prefix(row.text, local)
    {index, WidthOracle.display_width(projection.oracle, prefix)}
  end

  @spec rows_from_line([visual_row()], non_neg_integer(), non_neg_integer()) ::
          {nonempty_list(visual_row()), non_neg_integer()}
  defp rows_from_line([%{logical_line: line} | _] = rows, line, index), do: {rows, index}

  defp rows_from_line([%{logical_line: current} | rest], line, index) when current < line,
    do: rows_from_line(rest, line, index + 1)

  defp rows_from_line(_rows, line, _index),
    do: raise(ArgumentError, "prompt projection has no logical line #{line}")

  @spec row_at_composed_utf16(
          nonempty_list(visual_row()),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) :: {visual_row(), non_neg_integer()}
  defp row_at_composed_utf16(
         [_ | [%{logical_line: line, offset_map: %{composed_start_utf16: start}} | _] = rest],
         line,
         composed,
         index
       )
       when start <= composed,
       do: row_at_composed_utf16(rest, line, composed, index + 1)

  defp row_at_composed_utf16([row | _], _line, _composed, index), do: {row, index}

  @spec scroll_top(t(), PromptViewport.anchor() | nil) :: non_neg_integer()
  defp scroll_top(projection, nil) do
    {cursor_row, _column} = position(projection, projection.cursor)
    max(cursor_row - projection.visible_rows + 1, 0)
  end

  defp scroll_top(projection, anchor) do
    # The anchored continuation may no longer exist after rewrapping.
    anchor_predecessor(projection.rows, anchor, 0)
  end

  @spec anchor_predecessor([visual_row()], PromptViewport.anchor(), non_neg_integer()) ::
          non_neg_integer()
  defp anchor_predecessor(
         [_ | [%{logical_line: line, visual_index: visual_index} | _] = rest],
         {anchor_line, anchor_continuation} = anchor,
         row_index
       )
       when line < anchor_line or (line == anchor_line and visual_index <= anchor_continuation),
       do: anchor_predecessor(rest, anchor, row_index + 1)

  defp anchor_predecessor(_rows, _anchor, row_index), do: row_index

  @spec compose_line(String.t(), non_neg_integer(), Panel.t()) ::
          {String.t(), SourceOffsetMap.t(), boolean(), [inline_object()],
           [WrapMap.unbreakable_range()]}
  defp compose_line(source, line, panel) do
    case UIState.paste_block_index(source) do
      nil ->
        if DraftImages.markers?(source) or DraftFileMentions.markers?(source) do
          compose_markers(source, line, panel.draft_images, panel.draft_file_mentions)
        else
          text = expand_tabs(source)

          {text, SourceOffsetMap.new(source, text, Decorations.new(), line, tab_width: 2), false,
           [], []}
        end

      index ->
        count = UIState.paste_block_line_count(panel.pasted_blocks, index)
        count_label = Plural.count(count, "line", "lines")
        text = "󰆏 [pasted #{count_label}]"

        {_id, decorations} =
          Decorations.add_conceal(
            Decorations.new(),
            {line, 0},
            {line, Unicode.display_width(source)},
            replacement: text
          )

        {objects, unbreakable} =
          if stored_paste_block?(panel.pasted_blocks, index) do
            object = %{
              kind: :paste,
              source_col: 0,
              start_col: 0,
              end_col: Unicode.display_width(text),
              object_id: @paste_object_id_base + index,
              label: text,
              accessibility_label: "Pasted #{count_label}"
            }

            {[object], [{0, byte_size(text)}]}
          else
            {[], []}
          end

        {text, SourceOffsetMap.new(source, text, decorations, line), true, objects, unbreakable}
    end
  end

  @spec stored_paste_block?([Panel.paste_block()], non_neg_integer()) :: boolean()
  defp stored_paste_block?(blocks, index) when is_list(blocks) and is_integer(index) do
    @paste_object_id_base + index <= 0xFFFFFFFF and Enum.at(blocks, index) != nil
  end

  # A marker character is concealed behind its label, so cursor placement and click
  # mapping resolve to its edges. A marker the draft doesn't know is drawn as a
  # replacement character, untinted, and dropped on send. Marks typed after a marker
  # join its grapheme and are concealed with it.
  @marker_grapheme ~r/(?:[\x{100000}-\x{10FFFD}]|[\x{F8001}-\x{FFFFD}])\p{M}*/u

  @spec compose_markers(
          String.t(),
          non_neg_integer(),
          DraftImages.t(),
          DraftFileMentions.t()
        ) ::
          {String.t(), SourceOffsetMap.t(), false, [inline_object()],
           [WrapMap.unbreakable_range()]}
  defp compose_markers(source, line, images, file_mentions) do
    initial = %{
      pieces: [],
      decorations: Decorations.new(),
      source_col: 0,
      col: 0,
      bytes: 0,
      objects: [],
      unbreakable: []
    }

    composed =
      @marker_grapheme
      |> Regex.split(source, include_captures: true, trim: true)
      |> Enum.reduce(initial, &compose_piece(&1, &2, line, images, file_mentions))

    text = composed.pieces |> Enum.reverse() |> IO.iodata_to_binary()
    offset_map = SourceOffsetMap.new(source, text, composed.decorations, line, tab_width: 2)
    {text, offset_map, false, Enum.reverse(composed.objects), Enum.reverse(composed.unbreakable)}
  end

  @spec compose_piece(
          String.t(),
          map(),
          non_neg_integer(),
          DraftImages.t(),
          DraftFileMentions.t()
        ) :: map()
  defp compose_piece(
         <<codepoint::utf8, _marks::binary>> = piece,
         acc,
         line,
         images,
         file_mentions
       ) do
    case DraftImages.object_id(codepoint) do
      {:ok, object_id} ->
        compose_marker(piece, :image, object_id, acc, line, images, file_mentions)

      :error ->
        case DraftFileMentions.object_id(codepoint) do
          {:ok, object_id} ->
            compose_marker(piece, :file, object_id, acc, line, images, file_mentions)

          :error ->
            compose_text(piece, acc)
        end
    end
  end

  @spec compose_marker(
          String.t(),
          :image | :file,
          non_neg_integer(),
          map(),
          non_neg_integer(),
          DraftImages.t(),
          DraftFileMentions.t()
        ) ::
          map()
  defp compose_marker(piece, kind, object_id, acc, line, images, file_mentions) do
    {label, object, spoken} =
      case kind do
        :image ->
          case DraftImages.fetch(images, object_id) do
            {:ok, image} ->
              {DraftImages.display_label(image), object_id, DraftImages.spoken_label(image)}

            :error ->
              {"\u{FFFD}", nil, nil}
          end

        :file ->
          case DraftFileMentions.fetch(file_mentions, object_id) do
            {:ok, path} ->
              {DraftFileMentions.display_label(path), object_id,
               DraftFileMentions.spoken_label(path)}

            :error ->
              {"\u{FFFD}", nil, nil}
          end
      end

    source_width = Unicode.display_width(piece)
    width = Unicode.display_width(label)

    {_id, decorations} =
      Decorations.add_conceal(
        acc.decorations,
        {line, acc.source_col},
        {line, acc.source_col + source_width},
        replacement: label
      )

    objects =
      if object,
        do: [
          %{
            kind: kind,
            source_col: acc.source_col,
            start_col: acc.col,
            end_col: acc.col + width,
            object_id: object,
            label: label,
            accessibility_label: spoken
          }
          | acc.objects
        ],
        else: acc.objects

    %{
      acc
      | pieces: [label | acc.pieces],
        decorations: decorations,
        source_col: acc.source_col + source_width,
        col: acc.col + width,
        bytes: acc.bytes + byte_size(label),
        objects: objects,
        unbreakable: [{acc.bytes, acc.bytes + byte_size(label)} | acc.unbreakable]
    }
  end

  @spec compose_text(String.t(), map()) :: map()
  defp compose_text(piece, acc) do
    {expanded, col} = expand_tabs(piece, acc.col)

    %{
      acc
      | pieces: [expanded | acc.pieces],
        source_col: acc.source_col + Unicode.display_width(piece),
        col: col,
        bytes: acc.bytes + byte_size(expanded)
    }
  end

  @spec insertion_row(
          WrapMap.wrap_entry(),
          String.t(),
          pos_integer(),
          WidthOracle.t()
        ) :: WrapMap.wrap_entry()
  defp insertion_row(rows, text, columns, oracle) do
    [last | _] = reversed = Enum.reverse(rows)

    if byte_size(text) > 0 and WidthOracle.display_width(oracle, last.text) >= columns do
      eof = %{text: "", source_text: "", byte_offset: byte_size(text), indent_width: 0}
      Enum.reverse([eof | reversed])
    else
      rows
    end
  end

  @spec expand_tabs(String.t()) :: String.t()
  defp expand_tabs(text), do: text |> expand_tabs(0) |> elem(0)

  @spec expand_tabs(String.t(), non_neg_integer()) :: {String.t(), non_neg_integer()}
  defp expand_tabs(text, start_col) do
    {pieces, col} =
      Enum.map_reduce(String.graphemes(text), start_col, fn
        "\t", col ->
          width = 2 - rem(col, 2)
          {String.duplicate(" ", width), col + width}

        grapheme, col ->
          {grapheme, col + Unicode.grapheme_width(grapheme)}
      end)

    {Enum.join(pieces), col}
  end

  @spec utf16_length(String.t()) :: non_neg_integer()
  defp utf16_length(text),
    do: div(byte_size(:unicode.characters_to_binary(text, :utf8, {:utf16, :little})), 2)

  @spec utf16_prefix(String.t(), non_neg_integer()) :: String.t()
  defp utf16_prefix(text, offset) do
    text
    |> String.graphemes()
    |> Enum.reduce_while({[], 0}, fn grapheme, {acc, length} ->
      next = length + utf16_length(grapheme)
      if next <= offset, do: {:cont, {[grapheme | acc], next}}, else: {:halt, {acc, length}}
    end)
    |> elem(0)
    |> Enum.reverse()
    |> Enum.join()
  end
end
