defmodule MingaAgent.Markdown do
  @moduledoc """
  Simple markdown parser for agent chat rendering.

  Parses a subset of markdown into styled line segments suitable for
  terminal rendering. This is intentionally not a full CommonMark parser;
  it handles the patterns that LLM output commonly uses.

  ## Supported syntax

  - `**bold**` and `__bold__`
  - `*italic*` and `_italic_`
  - `` `inline code` ``
  - `[link text](https://example.com)` and bare / angle-bracket `http(s)://` autolinks
  - Fenced code blocks (``` with optional language tag)
  - Indented code blocks (4 spaces, outside list continuations)
  - `# Headers` (levels 1-3)
  - `- list items` and `* list items`
  - `> blockquotes`
  - Horizontal rules (`---`, `***`, `___`)

  ## Output format

  Returns a list of `{line_segments, line_type}` tuples where each
  `line_segments` is a list of `{text, style}` pairs and `line_type`
  indicates the block context.
  """

  @url_prefixes ["http://", "https://", "HTTP://", "HTTPS://"]
  @inline_needles ["`", "*", "_", "[", "<" | @url_prefixes]
  @bold_inline_needles ["`", "[", "<" | @url_prefixes]
  @bold_inline_needles_no_links ["`", "<" | @url_prefixes]
  @italic_inline_needles ["`", "[", "<" | @url_prefixes]
  @italic_inline_needles_no_links ["`", "<" | @url_prefixes]
  @bare_url_stop_bytes [" ", "\t", "\r", "\n", "<", ">", "\"", "`"]
  @angle_autolink_stops [" ", "\t", "\r", "\n", "<", ">"]

  @typedoc "Style attributes for a text segment."
  @type style ::
          :plain
          | :bold
          | :italic
          | :bold_italic
          | :code
          | :bold_code
          | {:link, String.t()}
          | {:bold_link, String.t()}
          | {:code_link, String.t()}
          | :code_block
          | {:code_content, String.t()}
          | {:syntax, Minga.Core.Face.t()}
          | :header1
          | :header2
          | :header3
          | :blockquote
          | :list_bullet
          | :rule

  @typedoc "A styled text segment."
  @type segment :: {String.t(), style()}

  @typedoc "Line type indicating block context."
  @type line_type ::
          :text
          | :code
          | {:code_header, String.t()}
          | :header
          | :blockquote
          | :list_item
          | :rule
          | :empty

  @typedoc "A parsed line with its segments and type."
  @type parsed_line :: {[segment()], line_type()}

  @typedoc "Extracted code block with language and content."
  @type code_block :: %{language: String.t(), content: String.t()}

  @typedoc "Column alignment for a GFM pipe table."
  @type table_alignment :: :none | :left | :center | :right

  @typep prose_block ::
           %{
             kind: :paragraph,
             lines: [String.t()]
           }
           | %{
               kind: :heading,
               level: 1..3,
               text: String.t()
             }
           | %{
               kind: :list_item,
               indent: non_neg_integer(),
               ordered: boolean(),
               ordinal: non_neg_integer(),
               text: String.t()
             }
           | %{
               kind: :blockquote,
               lines: [String.t()]
             }
           | %{
               kind: :table,
               alignments: [table_alignment()],
               header: [String.t()],
               rows: [[String.t()]]
             }
           | %{kind: :rule}
           | %{kind: :spacer, height: pos_integer()}

  @typedoc "Semantic markdown block used by agent chat renderers before styling."
  @type block ::
          prose_block()
          | %{
              kind: :code_block,
              language: String.t(),
              lines: [String.t()],
              complete?: boolean(),
              target_path: String.t() | nil
            }

  @typep pending_block :: prose_block() | {:code_block, String.t(), [String.t()], boolean()}
  @typep block_mode :: {:prose, [String.t()], boolean()} | {:fence, String.t(), [String.t()]}

  @doc """
  Parses markdown into semantic blocks without decorative rendering glyphs.

  This parser intentionally keeps the same small markdown surface as `parse/1`,
  but returns structure that frontends can render directly. Fenced code blocks
  preserve blank lines and indentation, and an unclosed fence is returned as an
  incomplete code block for streaming output.

  Code block target paths use `infer_target_path/2` semantics, with ordinals
  counting both fenced and indented blocks.
  """
  @spec parse_blocks(String.t()) :: [block()]
  def parse_blocks(text) when is_binary(text) do
    lines = String.split(text, "\n")
    {blocks, code_count} = parse_block_lines(lines, [], {:prose, [], false}, 0)
    paths = infer_target_paths(lines, code_count, true, nil, [])
    reverse_blocks_with_paths(blocks, paths, [])
  end

  @spec parse_block_lines([String.t()], [pending_block()], block_mode(), non_neg_integer()) ::
          {[pending_block()], non_neg_integer()}
  defp parse_block_lines([], acc, {:prose, paragraph, _continuation?}, code_count) do
    {finish_paragraph(acc, paragraph), code_count}
  end

  defp parse_block_lines([], acc, {:fence, language, lines}, code_count) do
    {prepend_code_block(acc, language, lines, false), code_count + 1}
  end

  defp parse_block_lines([line | rest], acc, {:fence, language, lines}, code_count) do
    if fence_line?(line) do
      blocks = prepend_code_block(acc, language, lines, true)
      parse_block_lines(rest, blocks, {:prose, [], false}, code_count + 1)
    else
      parse_block_lines(rest, acc, {:fence, language, [line | lines]}, code_count)
    end
  end

  defp parse_block_lines([line | rest], acc, {:prose, paragraph, continuation?}, code_count) do
    case block_line_kind(line, String.trim(line), continuation?) do
      {:code_fence, language} ->
        blocks = finish_paragraph(acc, paragraph)
        parse_block_lines(rest, blocks, {:fence, language, []}, code_count)

      :spacer ->
        blocks = acc |> finish_paragraph(paragraph) |> prepend_spacer()
        parse_block_lines(rest, blocks, {:prose, [], false}, code_count)

      {:indented_code, code_line} ->
        {code_lines, rest} = collect_indented_code_lines(rest, [code_line])
        blocks = acc |> finish_paragraph(paragraph) |> prepend_code_block("", code_lines, true)
        parse_block_lines(rest, blocks, {:prose, [], false}, code_count + 1)

      :paragraph ->
        case parse_table(line, rest) do
          {:ok, table_block, remaining} ->
            blocks = [table_block | finish_paragraph(acc, paragraph)]
            parse_block_lines(remaining, blocks, {:prose, [], false}, code_count)

          :not_table ->
            continuation? = continuation? and indent_width(line) >= 2
            parse_block_lines(rest, acc, {:prose, [line | paragraph], continuation?}, code_count)
        end

      %{kind: kind} = block ->
        blocks = [block | finish_paragraph(acc, paragraph)]
        parse_block_lines(rest, blocks, {:prose, [], kind == :list_item}, code_count)
    end
  end

  @spec finish_paragraph([pending_block()], [String.t()]) :: [pending_block()]
  defp finish_paragraph(acc, []), do: acc

  defp finish_paragraph(acc, paragraph),
    do: [%{kind: :paragraph, lines: Enum.reverse(paragraph)} | acc]

  @spec prepend_code_block([pending_block()], String.t(), [String.t()], boolean()) ::
          [pending_block()]
  defp prepend_code_block(acc, language, lines, complete?),
    do: [{:code_block, language, Enum.reverse(lines), complete?} | acc]

  @spec reverse_blocks_with_paths([pending_block()], [String.t() | nil], [block()]) :: [block()]
  # Once every code path is assigned, the remaining blocks are already prose maps.
  defp reverse_blocks_with_paths(blocks, [], acc), do: Enum.reverse(blocks, acc)

  defp reverse_blocks_with_paths(
         [{:code_block, language, lines, complete?} | rest],
         [path | paths],
         acc
       ) do
    block = %{
      kind: :code_block,
      language: language,
      lines: lines,
      complete?: complete?,
      target_path: path
    }

    reverse_blocks_with_paths(rest, paths, [block | acc])
  end

  defp reverse_blocks_with_paths([block | rest], paths, acc) when is_map(block),
    do: reverse_blocks_with_paths(rest, paths, [block | acc])

  @spec prepend_spacer([pending_block()]) :: [pending_block()]
  defp prepend_spacer([%{kind: :spacer, height: height} = spacer | rest]),
    do: [%{spacer | height: min(height + 1, 255)} | rest]

  defp prepend_spacer(acc), do: [%{kind: :spacer, height: 1} | acc]

  @spec block_line_kind(String.t(), String.t(), boolean()) ::
          :paragraph
          | :spacer
          | {:indented_code, String.t()}
          | {:code_fence, String.t()}
          | prose_block()
  defp block_line_kind(_line, "", _continuation?), do: :spacer

  defp block_line_kind(line, trimmed, continuation?) do
    if not continuation? and indented_block_line?(line, trimmed) do
      {:indented_code, String.slice(line, 4..-1//1)}
    else
      classify_block_line(fence_line?(line), line, trimmed)
    end
  end

  @spec collect_indented_code_lines([String.t()], [String.t()]) :: {[String.t()], [String.t()]}
  defp collect_indented_code_lines([], lines), do: {lines, []}

  defp collect_indented_code_lines([line | rest] = remaining, lines) do
    case String.trim(line) do
      "" -> collect_after_blank_run(rest, remaining, 1, lines)
      trimmed -> collect_indented_line(remaining, trimmed, lines)
    end
  end

  @spec collect_indented_line([String.t()], String.t(), [String.t()]) ::
          {[String.t()], [String.t()]}
  defp collect_indented_line([line | rest] = remaining, trimmed, lines) do
    if indented_block_line?(line, trimmed) do
      collect_indented_code_lines(rest, [String.slice(line, 4..-1//1) | lines])
    else
      {lines, remaining}
    end
  end

  # Keep the original suffix until a nonblank line determines who owns the blank run.
  @spec collect_after_blank_run([String.t()], [String.t()], pos_integer(), [String.t()]) ::
          {[String.t()], [String.t()]}
  defp collect_after_blank_run([], original, _count, lines), do: {lines, original}

  defp collect_after_blank_run([line | rest], original, count, lines) do
    case String.trim(line) do
      "" ->
        collect_after_blank_run(rest, original, count + 1, lines)

      trimmed ->
        if indented_block_line?(line, trimmed) do
          lines = prepend_blank_run(original, count, lines)
          collect_indented_code_lines(rest, [String.slice(line, 4..-1//1) | lines])
        else
          {lines, original}
        end
    end
  end

  @spec prepend_blank_run([String.t()], non_neg_integer(), [String.t()]) :: [String.t()]
  defp prepend_blank_run(_source, 0, lines), do: lines

  defp prepend_blank_run([line | rest], count, lines),
    do: prepend_blank_run(rest, count - 1, [line | lines])

  @spec indented_block_line?(String.t(), String.t()) :: boolean()
  defp indented_block_line?(line, trimmed) do
    indent_width(line) >= 4 and not markdown_list_line?(trimmed)
  end

  @spec classify_block_line(boolean(), String.t(), String.t()) ::
          :paragraph | {:code_fence, String.t()} | prose_block()
  defp classify_block_line(true, line, _trimmed), do: {:code_fence, fence_language(line)}

  defp classify_block_line(false, _line, trimmed) when trimmed in ["---", "***", "___"],
    do: %{kind: :rule}

  defp classify_block_line(false, line, trimmed) do
    classify_non_fence_line(String.match?(trimmed, ~r/^[-*_]{3,}$/), line, trimmed)
  end

  @spec classify_non_fence_line(boolean(), String.t(), String.t()) :: :paragraph | prose_block()
  defp classify_non_fence_line(true, _line, _trimmed), do: %{kind: :rule}

  defp classify_non_fence_line(false, _line, ">" <> text),
    do: %{kind: :blockquote, lines: [String.trim_leading(text)]}

  defp classify_non_fence_line(false, line, "- " <> text), do: list_block(line, text, false, 0)
  defp classify_non_fence_line(false, line, "* " <> text), do: list_block(line, text, false, 0)

  defp classify_non_fence_line(false, line, trimmed) do
    cond do
      match = Regex.run(~r/^(\#{1,6})(?:\s+(.*)|$)/, trimmed) ->
        parse_atx_heading(match)

      match = Regex.run(~r/^(\d+)\.\s+(.*)$/, trimmed) ->
        [_, ordinal, text] = match
        list_block(line, text, true, String.to_integer(ordinal))

      true ->
        :paragraph
    end
  end

  @spec parse_atx_heading([String.t()]) :: prose_block()
  defp parse_atx_heading([_, hashes]),
    do: %{kind: :heading, level: min(byte_size(hashes), 3), text: ""}

  defp parse_atx_heading([_, hashes, text]),
    do: %{kind: :heading, level: min(byte_size(hashes), 3), text: String.trim(text)}

  @spec list_block(String.t(), String.t(), boolean(), non_neg_integer()) :: prose_block()
  defp list_block(line, text, ordered?, ordinal) do
    %{
      kind: :list_item,
      indent: div(indent_width(line), 2),
      ordered: ordered?,
      ordinal: ordinal,
      text: text
    }
  end

  @max_table_columns 64
  @max_table_cells 1_024

  @spec parse_table(String.t(), [String.t()]) ::
          {:ok, prose_block(), [String.t()]} | :not_table
  defp parse_table(header_line, [delim_line | rest]) do
    if has_unescaped_pipe?(delim_line) do
      parse_table_with_delimiter(header_line, delim_line, rest)
    else
      :not_table
    end
  end

  defp parse_table(_header_line, []), do: :not_table

  @spec parse_table_with_delimiter(String.t(), String.t(), [String.t()]) ::
          {:ok, prose_block(), [String.t()]} | :not_table
  defp parse_table_with_delimiter(header_line, delim_line, rest) do
    case parse_table_delimiter(delim_line) do
      {:ok, alignments} ->
        build_table_block(header_line, delim_line, alignments, rest)

      :error ->
        :not_table
    end
  end

  @spec build_table_block(String.t(), String.t(), [table_alignment()], [String.t()]) ::
          {:ok, prose_block(), [String.t()]} | :not_table
  defp build_table_block(header_line, delim_line, alignments, rest) do
    header_cells = split_table_row(header_line)
    col_count = length(alignments)

    if length(header_cells) == col_count do
      {raw_rows, row_count, remaining} = collect_table_lines(rest, 0, [])
      max_body_rows = div(@max_table_cells - col_count, col_count)

      block =
        table_or_fallback_block(
          header_line,
          delim_line,
          header_cells,
          alignments,
          raw_rows,
          col_count,
          row_count <= max_body_rows
        )

      {:ok, block, remaining}
    else
      :not_table
    end
  end

  @spec table_or_fallback_block(
          String.t(),
          String.t(),
          [String.t()],
          [table_alignment()],
          [String.t()],
          pos_integer(),
          boolean()
        ) :: prose_block()
  defp table_or_fallback_block(
         _header_line,
         _delim_line,
         header_cells,
         alignments,
         raw_rows,
         col_count,
         true
       ) do
    rows =
      Enum.map(raw_rows, fn line ->
        line |> split_table_row() |> normalize_table_row(col_count)
      end)

    %{kind: :table, alignments: alignments, header: header_cells, rows: rows}
  end

  defp table_or_fallback_block(
         header_line,
         delim_line,
         _header_cells,
         _alignments,
         raw_rows,
         _col_count,
         false
       ) do
    # Preserve readable text without eagerly padding or allocating views for oversized tables.
    %{kind: :paragraph, lines: [header_line, delim_line | raw_rows]}
  end

  @spec collect_table_lines([String.t()], non_neg_integer(), [String.t()]) ::
          {[String.t()], non_neg_integer(), [String.t()]}
  defp collect_table_lines([], count, acc), do: {Enum.reverse(acc), count, []}

  defp collect_table_lines([line | rest] = remaining, count, acc) do
    trimmed = String.trim(line)

    if table_body_row?(line, trimmed) do
      collect_table_lines(rest, count + 1, [line | acc])
    else
      {Enum.reverse(acc), count, remaining}
    end
  end

  # Per GFM Example 202, a table body line does not need a pipe; only a blank line
  # or a block-level line (backtick/tilde fence, indented code, ATX heading, rule,
  # blockquote, or bullet/ordered list marker) ends the table.
  @spec table_body_row?(String.t(), String.t()) :: boolean()
  defp table_body_row?(_line, ""), do: false

  defp table_body_row?(line, trimmed) do
    block_line_kind(line, trimmed, false) == :paragraph and
      not String.match?(trimmed, ~r/^~{3,}/) and
      not String.match?(trimmed, ~r/^([-*_])(?:\s*\1){2,}\s*$/) and
      not String.match?(trimmed, ~r/^[+]\s/) and
      not String.match?(trimmed, ~r/^\d+\)\s/)
  end

  @spec parse_table_delimiter(String.t()) :: {:ok, [table_alignment()]} | :error
  defp parse_table_delimiter(line) do
    cells = split_table_row(line)
    col_count = length(cells)

    if col_count >= 1 and col_count <= @max_table_columns do
      parse_delimiter_cells(cells, [])
    else
      :error
    end
  end

  @spec parse_delimiter_cells([String.t()], [table_alignment()]) ::
          {:ok, [table_alignment()]} | :error
  defp parse_delimiter_cells([], acc), do: {:ok, Enum.reverse(acc)}

  defp parse_delimiter_cells([cell | rest], acc) do
    case parse_delimiter_cell(cell) do
      {:ok, alignment} -> parse_delimiter_cells(rest, [alignment | acc])
      :error -> :error
    end
  end

  @spec parse_delimiter_cell(String.t()) :: {:ok, table_alignment()} | :error
  defp parse_delimiter_cell(cell) do
    if Regex.match?(~r/^:?-{1,}:?$/, cell) do
      left? = String.starts_with?(cell, ":")
      right? = String.ends_with?(cell, ":")

      alignment =
        cond do
          left? and right? -> :center
          left? -> :left
          right? -> :right
          true -> :none
        end

      {:ok, alignment}
    else
      :error
    end
  end

  @spec normalize_table_row([String.t()], pos_integer()) :: [String.t()]
  defp normalize_table_row(cells, col_count) do
    len = length(cells)

    cond do
      len == col_count -> cells
      len > col_count -> Enum.take(cells, col_count)
      true -> cells ++ List.duplicate("", col_count - len)
    end
  end

  @spec has_unescaped_pipe?(String.t()) :: boolean()
  defp has_unescaped_pipe?(line), do: scan_unescaped_pipe(line, 0)

  @spec scan_unescaped_pipe(binary(), non_neg_integer()) :: boolean()
  defp scan_unescaped_pipe(<<>>, _slashes), do: false

  defp scan_unescaped_pipe(<<?\\, rest::binary>>, slashes),
    do: scan_unescaped_pipe(rest, slashes + 1)

  defp scan_unescaped_pipe(<<?|, rest::binary>>, slashes) do
    if rem(slashes, 2) == 0, do: true, else: scan_unescaped_pipe(rest, 0)
  end

  defp scan_unescaped_pipe(<<_, rest::binary>>, _slashes), do: scan_unescaped_pipe(rest, 0)

  # Splits a GFM table row on unescaped `|` characters, drops outer empty boundary cells
  # created by leading/trailing pipes, trims each cell, and unescapes `\|` to `|`.
  @spec split_table_row(String.t()) :: [String.t()]
  defp split_table_row(line) do
    trimmed = String.trim(line)

    trimmed
    |> split_row_bytes(0, [], [])
    |> drop_outer_pipe_cell(ends_with_unescaped_pipe?(trimmed))
    |> Enum.reverse()
    |> drop_outer_pipe_cell(starts_with_unescaped_pipe?(trimmed))
    |> Enum.map(&String.trim/1)
  end

  @spec split_row_bytes(binary(), non_neg_integer(), iodata(), [String.t()]) :: [String.t()]
  defp split_row_bytes(<<>>, _slashes, current, acc) do
    [current |> Enum.reverse() |> IO.iodata_to_binary() | acc]
  end

  defp split_row_bytes(<<?\\, ?|, rest::binary>>, slashes, current, acc)
       when rem(slashes, 2) == 0 do
    # Odd backslash count overall (this backslash escapes the pipe): drop the escaping backslash.
    split_row_bytes(rest, 0, ["|" | current], acc)
  end

  defp split_row_bytes(<<?\\, rest::binary>>, slashes, current, acc) do
    split_row_bytes(rest, slashes + 1, ["\\" | current], acc)
  end

  defp split_row_bytes(<<?|, rest::binary>>, _slashes, current, acc) do
    cell = current |> Enum.reverse() |> IO.iodata_to_binary()
    split_row_bytes(rest, 0, [], [cell | acc])
  end

  defp split_row_bytes(<<byte, rest::binary>>, _slashes, current, acc) do
    split_row_bytes(rest, 0, [<<byte>> | current], acc)
  end

  @spec starts_with_unescaped_pipe?(String.t()) :: boolean()
  defp starts_with_unescaped_pipe?("|" <> _), do: true
  defp starts_with_unescaped_pipe?(_), do: false

  @spec ends_with_unescaped_pipe?(String.t()) :: boolean()
  defp ends_with_unescaped_pipe?(trimmed) do
    size = byte_size(trimmed)
    size > 0 and :binary.at(trimmed, size - 1) == ?| and even_trailing_slashes?(trimmed, size - 1)
  end

  @spec even_trailing_slashes?(binary(), non_neg_integer()) :: boolean()
  defp even_trailing_slashes?(bin, pos), do: rem(count_preceding_slashes(bin, pos, 0), 2) == 0

  @spec count_preceding_slashes(binary(), non_neg_integer(), non_neg_integer()) ::
          non_neg_integer()
  defp count_preceding_slashes(_bin, 0, count), do: count

  defp count_preceding_slashes(bin, pos, count) do
    if :binary.at(bin, pos - 1) == ?\\ do
      count_preceding_slashes(bin, pos - 1, count + 1)
    else
      count
    end
  end

  @spec drop_outer_pipe_cell([String.t()], boolean()) :: [String.t()]
  defp drop_outer_pipe_cell(["" | rest], true), do: rest
  defp drop_outer_pipe_cell(cells, _), do: cells

  @spec fence_line?(String.t()) :: boolean()
  defp fence_line?(line), do: String.starts_with?(String.trim_leading(line), "```")

  @spec fence_language(String.t()) :: String.t()
  defp fence_language(line) do
    line
    |> String.trim_leading()
    |> String.replace_prefix("```", "")
    |> String.trim()
  end

  @doc """
  Extracts fenced code blocks from markdown text.

  Returns a list of `%{language: String.t(), content: String.t()}` maps,
  one per fenced code block. The content excludes the fence markers.
  """
  @spec extract_code_blocks(String.t()) :: [code_block()]
  def extract_code_blocks(text) when is_binary(text) do
    text
    |> String.split("\n")
    |> extract_blocks([], nil, [])
    |> Enum.reverse()
  end

  @doc "Extracts code blocks in rendered order (matching `parse_blocks/1`, including both indented and fenced blocks)."
  @spec extract_rendered_code_blocks(String.t()) :: [code_block()]
  def extract_rendered_code_blocks(text) when is_binary(text) do
    text
    |> parse_blocks()
    |> Enum.flat_map(fn
      %{kind: :code_block, language: language, lines: lines} ->
        [%{language: language, content: Enum.join(lines, "\n")}]

      _other ->
        []
    end)
  end

  @doc """
  Returns 0-based `{start_line, end_line, block_index}` ranges for every code block
  produced by `parse_blocks/1` (both fenced and indented blocks) in render order.
  """
  @spec code_block_line_ranges(String.t()) :: [
          {non_neg_integer(), non_neg_integer(), non_neg_integer()}
        ]
  def code_block_line_ranges(text) when is_binary(text) do
    text
    |> String.split("\n")
    |> collect_code_block_ranges(0, {:prose, false}, 0, [])
    |> Enum.reverse()
  end

  @doc """
  Returns the 0-based `parse_blocks/1` code block ordinal covering `target_line`, or `-1`.
  """
  @spec code_block_index_at_line(String.t(), non_neg_integer()) :: integer()
  def code_block_index_at_line(text, target_line)
      when is_binary(text) and is_integer(target_line) and target_line >= 0 do
    text
    |> code_block_line_ranges()
    |> Enum.find_value(-1, fn {start_line, end_line, block_idx} ->
      if target_line >= start_line and target_line <= end_line, do: block_idx
    end)
  end

  @spec collect_code_block_ranges(
          [String.t()],
          non_neg_integer(),
          {:prose, boolean()} | {:fence, non_neg_integer()},
          non_neg_integer(),
          [{non_neg_integer(), non_neg_integer(), non_neg_integer()}]
        ) :: [{non_neg_integer(), non_neg_integer(), non_neg_integer()}]
  defp collect_code_block_ranges([], _line_idx, {:prose, _continuation?}, _code_count, acc),
    do: acc

  defp collect_code_block_ranges([], line_idx, {:fence, start_line}, code_count, acc) do
    [{start_line, max(start_line, line_idx - 1), code_count} | acc]
  end

  defp collect_code_block_ranges(
         [line | rest],
         line_idx,
         {:fence, start_line},
         code_count,
         acc
       ) do
    if fence_line?(line) do
      range = {start_line, line_idx, code_count}

      collect_code_block_ranges(rest, line_idx + 1, {:prose, false}, code_count + 1, [range | acc])
    else
      collect_code_block_ranges(rest, line_idx + 1, {:fence, start_line}, code_count, acc)
    end
  end

  defp collect_code_block_ranges(
         [line | rest],
         line_idx,
         {:prose, continuation?},
         code_count,
         acc
       ) do
    case block_line_kind(line, String.trim(line), continuation?) do
      {:code_fence, _language} ->
        collect_code_block_ranges(rest, line_idx + 1, {:fence, line_idx}, code_count, acc)

      :spacer ->
        collect_code_block_ranges(rest, line_idx + 1, {:prose, false}, code_count, acc)

      {:indented_code, code_line} ->
        {_code_lines, rest_after} = collect_indented_code_lines(rest, [code_line])
        consumed = 1 + length(rest) - length(rest_after)
        range = {line_idx, line_idx + consumed - 1, code_count}

        collect_code_block_ranges(
          rest_after,
          line_idx + consumed,
          {:prose, false},
          code_count + 1,
          [range | acc]
        )

      :paragraph ->
        advance_paragraph_or_table_lines(line, rest, line_idx, continuation?, code_count, acc)

      %{kind: kind} ->
        collect_code_block_ranges(
          rest,
          line_idx + 1,
          {:prose, kind == :list_item},
          code_count,
          acc
        )
    end
  end

  @spec advance_paragraph_or_table_lines(
          String.t(),
          [String.t()],
          non_neg_integer(),
          boolean(),
          non_neg_integer(),
          [{non_neg_integer(), non_neg_integer(), non_neg_integer()}]
        ) :: [{non_neg_integer(), non_neg_integer(), non_neg_integer()}]
  defp advance_paragraph_or_table_lines(line, rest, line_idx, continuation?, code_count, acc) do
    case parse_table(line, rest) do
      {:ok, _table_block, remaining} ->
        consumed = 1 + length(rest) - length(remaining)

        collect_code_block_ranges(
          remaining,
          line_idx + consumed,
          {:prose, false},
          code_count,
          acc
        )

      :not_table ->
        next_cont? = continuation? and indent_width(line) >= 2
        collect_code_block_ranges(rest, line_idx + 1, {:prose, next_cont?}, code_count, acc)
    end
  end

  @spec extract_blocks([String.t()], [String.t()], String.t() | nil, [code_block()]) :: [
          code_block()
        ]
  defp extract_blocks([], _current_lines, _lang, acc), do: acc

  defp extract_blocks(["```" <> _ | rest], current_lines, lang, acc) when is_binary(lang) do
    # Closing fence
    content = current_lines |> Enum.reverse() |> Enum.join("\n")
    block = %{language: lang, content: content}
    extract_blocks(rest, [], nil, [block | acc])
  end

  defp extract_blocks(["```" <> lang | rest], _current_lines, nil, acc) do
    # Opening fence
    extract_blocks(rest, [], String.trim(lang), acc)
  end

  defp extract_blocks([line | rest], current_lines, lang, acc) when is_binary(lang) do
    # Inside code block
    extract_blocks(rest, [line | current_lines], lang, acc)
  end

  defp extract_blocks([_line | rest], current_lines, nil, acc) do
    # Outside code block
    extract_blocks(rest, current_lines, nil, acc)
  end

  @doc """
  Infers the target file path for a code block from surrounding markdown text.

  Scans the text before the nth opening fence (0-indexed), or the entire text
  if that fence is absent. Returns the last backtick-wrapped file path, or nil.

  ## Examples

      iex> MingaAgent.Markdown.infer_target_path("Update `lib/foo.ex`:\\n```elixir\\ncode\\n```", 0)
      "lib/foo.ex"

      iex> MingaAgent.Markdown.infer_target_path("No file mentioned\\n```elixir\\ncode\\n```", 0)
      nil
  """
  @spec infer_target_path(String.t(), non_neg_integer()) :: String.t() | nil
  def infer_target_path(text, code_block_index) when is_binary(text) do
    lines = String.split(text, "\n")
    text_before = text_before_nth_code_block(lines, code_block_index)
    extract_last_file_path(text_before)
  end

  @doc "Infers the target file path for the 0-based rendered code block ordinal (counting both indented and fenced blocks as in `parse_blocks/1`)."
  @spec infer_rendered_target_path(String.t(), non_neg_integer()) :: String.t() | nil
  def infer_rendered_target_path(text, code_block_index)
      when is_binary(text) and is_integer(code_block_index) and code_block_index >= 0 do
    case Enum.find(code_block_line_ranges(text), fn {_start_line, _end_line, idx} ->
           idx == code_block_index
         end) do
      nil ->
        nil

      {start_line, _end_line, _idx} ->
        text
        |> String.split("\n")
        |> Enum.take(start_line)
        |> Enum.join("\n")
        |> extract_last_file_path()
    end
  end

  @spec text_before_nth_code_block([String.t()], non_neg_integer()) :: String.t()
  defp text_before_nth_code_block(lines, target_index) do
    target_fence = target_index * 2

    {before_lines, _} =
      Enum.reduce_while(lines, {[], 0}, fn line, {acc, fence_count} ->
        accumulate_before_fence(fence_line?(line), line, acc, fence_count, target_fence)
      end)

    before_lines |> Enum.reverse() |> Enum.join("\n")
  end

  @spec accumulate_before_fence(
          boolean(),
          String.t(),
          [String.t()],
          non_neg_integer(),
          non_neg_integer()
        ) ::
          {:cont | :halt, {[String.t()], non_neg_integer()}}
  defp accumulate_before_fence(true, _line, acc, fence_count, target_fence)
       when fence_count == target_fence,
       do: {:halt, {acc, fence_count}}

  defp accumulate_before_fence(true, line, acc, fence_count, _target_fence),
    do: {:cont, {[line | acc], fence_count + 1}}

  defp accumulate_before_fence(false, line, acc, fence_count, _target_fence),
    do: {:cont, {[line | acc], fence_count}}

  @file_path_pattern ~r/`([a-zA-Z0-9_\-\.\/]+\.[a-zA-Z0-9]+)`/

  # A path match cannot cross a newline, so scanning each line preserves the
  # prefix regex's non-overlapping matches. Count raw fence lines, independent
  # of how the semantic parser classifies them, and keep paths in reverse order
  # to align with the pending blocks.
  @spec infer_target_paths(
          [String.t()],
          non_neg_integer(),
          boolean(),
          String.t() | nil,
          [String.t() | nil]
        ) :: [String.t() | nil]
  defp infer_target_paths(_lines, 0, _opening?, _last_path, paths), do: paths

  defp infer_target_paths([], remaining, _opening?, last_path, paths) do
    Enum.reduce(1..remaining, paths, fn _, acc -> [last_path | acc] end)
  end

  defp infer_target_paths([line | rest], remaining, opening?, last_path, paths) do
    case fence_line?(line) do
      true when opening? and remaining == 1 ->
        [last_path | paths]

      true when opening? ->
        next_path = extract_last_file_path(line) || last_path
        infer_target_paths(rest, remaining - 1, false, next_path, [last_path | paths])

      true ->
        next_path = extract_last_file_path(line) || last_path
        infer_target_paths(rest, remaining, true, next_path, paths)

      false ->
        next_path = extract_last_file_path(line) || last_path
        infer_target_paths(rest, remaining, opening?, next_path, paths)
    end
  end

  @spec extract_last_file_path(String.t()) :: String.t() | nil
  defp extract_last_file_path(text) do
    case Regex.scan(@file_path_pattern, text) do
      [] -> nil
      matches -> matches |> Enum.at(-1) |> Enum.at(1)
    end
  end

  @doc """
  Parses markdown text into styled line segments.

  Returns a list of `{segments, line_type}` tuples, one per output line.
  """
  @spec parse(String.t()) :: [parsed_line()]
  def parse(text) when is_binary(text) do
    text
    |> String.split("\n")
    |> parse_lines([], nil)
    |> Enum.reverse()
  end

  # ── Line-level parsing ─────────────────────────────────────────────────────

  @spec parse_lines([String.t()], [parsed_line()], String.t() | nil) :: [parsed_line()]

  # End of input
  defp parse_lines([], acc, nil), do: acc

  # End of input inside a code block (unclosed)
  defp parse_lines([], acc, _lang), do: acc

  # Opening a fenced code block
  defp parse_lines(["```" <> lang | rest], acc, nil) do
    lang = String.trim(lang)
    label = if lang == "", do: "code", else: lang
    header = {[{"┌─ #{label} ", :code_block}, {"─", :code_block}], {:code_header, lang}}
    parse_lines(rest, [header | acc], lang)
  end

  # Closing a fenced code block
  defp parse_lines(["```" <> _ | rest], acc, _lang) do
    footer = {[{"└", :code_block}, {"─", :code_block}], :code}
    parse_lines(rest, [footer | acc], nil)
  end

  # Inside a code block
  defp parse_lines([line | rest], acc, lang) when is_binary(lang) do
    parsed = {[{line, {:code_content, lang}}], :code}
    parse_lines(rest, [parsed | acc], lang)
  end

  # Empty line
  defp parse_lines(["" | rest], acc, nil) do
    parse_lines(rest, [{[{"", :plain}], :empty} | acc], nil)
  end

  defp parse_lines([line | rest], acc, nil) do
    parsed = parse_indented_or_non_code_line(indented_code_line?(line, acc), line)
    parse_lines(rest, [parsed | acc], nil)
  end

  @spec parse_indented_or_non_code_line(boolean(), String.t()) :: parsed_line()
  defp parse_indented_or_non_code_line(true, line) do
    {[{String.slice(line, 4..-1//1), {:code_content, ""}}], :code}
  end

  defp parse_indented_or_non_code_line(false, line) do
    parse_non_code_line(line, String.trim(line))
  end

  @spec indented_code_line?(String.t(), [parsed_line()]) :: boolean()
  defp indented_code_line?(line, acc) do
    trimmed = String.trim(line)

    trimmed != "" and indent_width(line) >= 4 and not markdown_list_line?(trimmed) and
      not in_list_continuation?(acc)
  end

  @spec markdown_list_line?(String.t()) :: boolean()
  defp markdown_list_line?("- " <> _), do: true
  defp markdown_list_line?("* " <> _), do: true
  defp markdown_list_line?(trimmed), do: Regex.match?(~r/^\d+\.\s/, trimmed)

  @spec in_list_continuation?([parsed_line()]) :: boolean()
  defp in_list_continuation?([{_segments, :list_item} | _rest]), do: true
  defp in_list_continuation?([{_segments, :empty} | _rest]), do: false

  defp in_list_continuation?([{[{text, _style} | _rest_segments], :text} | rest]) do
    indent_width(text) >= 2 and in_list_continuation?(rest)
  end

  defp in_list_continuation?(_acc), do: false

  @spec parse_non_code_line(String.t(), String.t()) :: parsed_line()
  defp parse_non_code_line(_line, "###" <> _ = trimmed), do: parse_header_line(trimmed, :header3)
  defp parse_non_code_line(_line, "##" <> _ = trimmed), do: parse_header_line(trimmed, :header2)
  defp parse_non_code_line(_line, "#" <> _ = trimmed), do: parse_header_line(trimmed, :header1)

  defp parse_non_code_line(_line, ">" <> _ = trimmed) do
    text = trimmed |> String.replace_prefix(">", "") |> String.trim_leading()
    segments = parse_inline("│ " <> text)
    styles = Enum.map(segments, &blockquote_segment/1)
    {styles, :blockquote}
  end

  defp parse_non_code_line(line, "- " <> text), do: parse_bullet_line(line, text)
  defp parse_non_code_line(line, "* " <> text), do: parse_bullet_line(line, text)

  defp parse_non_code_line(line, trimmed) do
    parse_numbered_line(Regex.match?(~r/^\d+\.\s/, trimmed), line, trimmed)
  end

  @spec parse_header_line(String.t(), :header1 | :header2 | :header3) :: parsed_line()
  defp parse_header_line(trimmed, style) do
    text = trimmed |> String.trim_leading("#") |> String.trim()

    segments =
      case parse_inline(text) do
        [] -> [{text, style}]
        parsed -> parsed |> Enum.map(&header_segment(&1, style)) |> merge_adjacent()
      end

    {segments, :header}
  end

  @spec parse_bullet_line(String.t(), String.t()) :: parsed_line()
  defp parse_bullet_line(line, text) do
    indent_level = div(indent_width(line), 2)
    prefix = String.duplicate("  ", indent_level + 1)
    segments = parse_inline(prefix <> "• " <> text)
    {segments, :list_item}
  end

  @spec parse_numbered_line(boolean(), String.t(), String.t()) :: parsed_line()
  defp parse_numbered_line(true, line, trimmed) do
    # Numbered list: keep the number prefix, parse inline for the rest
    indent_level = div(indent_width(line), 2)
    prefix = String.duplicate("  ", indent_level + 1)
    segments = parse_inline(prefix <> trimmed)
    {segments, :list_item}
  end

  defp parse_numbered_line(false, line, trimmed) do
    parse_extended_rule_line(String.match?(trimmed, ~r/^[-*_]{3,}$/), line)
  end

  @spec parse_extended_rule_line(boolean(), String.t()) :: parsed_line()
  defp parse_extended_rule_line(true, _line), do: {[{"─────────────────────", :rule}], :rule}

  defp parse_extended_rule_line(false, line) do
    segments = parse_inline(line)
    {segments, :text}
  end

  # ── Inline parsing ─────────────────────────────────────────────────────────

  @doc """
  Parses inline markdown formatting within a single line.

  Returns a list of `{text, style}` segments.
  """
  @spec parse_inline(String.t()) :: [segment()]
  def parse_inline(text) when is_binary(text) do
    text
    |> valid_text()
    |> do_parse_inline([], [])
    |> Enum.reverse()
    |> merge_adjacent()
  end

  # Tool output can carry bytes that are not text. The Unicode-aware checks below raise on them.
  @spec valid_text(binary()) :: String.t()
  defp valid_text(text), do: if(String.valid?(text), do: text, else: String.replace_invalid(text))

  # `dead` lists the underscore marks that have no closing mark in the rest of the text, so they are plain from here on.
  @spec do_parse_inline(String.t(), [segment()], [String.t()]) :: [segment()]

  defp do_parse_inline("", acc, _dead), do: acc

  # Inline code: `...`
  defp do_parse_inline("`" <> rest, acc, dead) do
    case String.split(rest, "`", parts: 2) do
      [code, remaining] ->
        do_parse_inline(remaining, [{code, :code} | acc], dead)

      [_no_close] ->
        do_parse_inline(rest, [{"`", :plain} | acc], dead)
    end
  end

  # Link: [text](url)
  defp do_parse_inline("[" <> rest, acc, dead) do
    if "[" in dead do
      do_parse_inline(rest, [{"[", :plain} | acc], dead)
    else
      parse_inline_link(rest, acc, dead)
    end
  end

  # Angle-bracket autolink: <https://...>, <http://...>, <mailto:...>
  defp do_parse_inline("<" <> rest, acc, dead) do
    case match_angle_autolink(rest) do
      {:ok, url, remaining} ->
        do_parse_inline(remaining, [{url, {:link, url}} | acc], dead)

      :nomatch ->
        do_parse_inline(rest, [{"<", :plain} | acc], dead)
    end
  end

  # Bare URL autolink: http://... or https://...
  defp do_parse_inline(text, acc, dead)
       when binary_part(text, 0, 7) in ["http://", "HTTP://"] or
              binary_part(text, 0, 8) in ["https://", "HTTPS://"] do
    case match_bare_url(text, acc) do
      {:ok, url, remaining} ->
        do_parse_inline(remaining, [{url, {:link, url}} | acc], dead)

      {:skip, prefix, remaining} ->
        do_parse_inline(remaining, [{prefix, :plain} | acc], dead)
    end
  end

  # Bold: **...**
  defp do_parse_inline("**" <> rest, acc, dead) do
    case split_emphasis_span(rest, "**", [], "[" in dead) do
      {:ok, bold_text, remaining} ->
        do_parse_inline(remaining, parse_bold_inline(bold_text, acc), dead)

      :no_close ->
        do_parse_inline(rest, [{"**", :plain} | acc], dead)
    end
  end

  # Bold: __...__
  defp do_parse_inline("__" <> rest, acc, dead),
    do: parse_underscore_span(rest, "__", :bold, acc, dead)

  # Italic: *...*  (but not ** which is bold)
  defp do_parse_inline("*" <> rest, acc, dead) do
    case split_emphasis_span(rest, "*", [], "[" in dead) do
      {:ok, italic_text, remaining} when italic_text != "" ->
        do_parse_inline(remaining, parse_italic_inline(italic_text, acc), dead)

      _ ->
        do_parse_inline(rest, [{"*", :plain} | acc], dead)
    end
  end

  # Italic: _..._ (but not __ which is bold)
  defp do_parse_inline("_" <> rest, acc, dead),
    do: parse_underscore_span(rest, "_", :italic, acc, dead)

  # Regular character: consume up to next special delimiter or URL prefix
  defp do_parse_inline(text, acc, dead) do
    case :binary.match(text, @inline_needles) do
      {0, _len} ->
        {char, rest} = String.split_at(text, 1)
        do_parse_inline(rest, [{char, :plain} | acc], dead)

      {pos, _len} ->
        plain = binary_part(text, 0, pos)
        rest = binary_part(text, pos, byte_size(text) - pos)
        do_parse_inline(rest, [{plain, :plain} | acc], dead)

      :nomatch ->
        [{text, :plain} | acc]
    end
  end

  @spec parse_inline_link(String.t(), [segment()], [String.t()]) :: [segment()]
  defp parse_inline_link(rest, acc, dead) do
    case match_link(rest) do
      {:ok, label, url, remaining} ->
        do_parse_inline(remaining, [parse_link_segment(label, url) | acc], dead)

      :nomatch ->
        do_parse_inline(rest, [{"[", :plain} | acc], dead)

      :no_links ->
        do_parse_inline(rest, [{"[", :plain} | acc], ["[" | dead])
    end
  end

  # Finds the closing emphasis delimiter (`*` or `**`) outside complete `...` code spans and `[label](url)` links.
  @spec split_emphasis_span(String.t(), String.t(), [iodata()], boolean()) ::
          {:ok, String.t(), String.t()} | :no_close
  defp split_emphasis_span("", _delim, _acc, _no_links?), do: :no_close

  defp split_emphasis_span("`" <> after_tick, delim, acc, no_links?) do
    case String.split(after_tick, "`", parts: 2) do
      [code, remaining] ->
        split_emphasis_span(remaining, delim, [["`", code, "`"] | acc], no_links?)

      [_no_close] ->
        split_emphasis_span(after_tick, delim, ["`" | acc], no_links?)
    end
  end

  defp split_emphasis_span("[" <> after_bracket, delim, acc, false) do
    case match_link(after_bracket) do
      {:ok, label, url, remaining} ->
        split_emphasis_span(remaining, delim, [["[", label, "](", url, ")"] | acc], false)

      :nomatch ->
        split_emphasis_span(after_bracket, delim, ["[" | acc], false)

      :no_links ->
        split_emphasis_span(after_bracket, delim, ["[" | acc], true)
    end
  end

  defp split_emphasis_span(text, delim, acc, no_links?) do
    if String.starts_with?(text, delim) do
      dlen = byte_size(delim)
      remaining = binary_part(text, dlen, byte_size(text) - dlen)
      {:ok, acc |> Enum.reverse() |> IO.iodata_to_binary(), remaining}
    else
      advance_emphasis_span(text, delim, acc, no_links?)
    end
  end

  @spec advance_emphasis_span(String.t(), String.t(), [iodata()], boolean()) ::
          {:ok, String.t(), String.t()} | :no_close
  defp advance_emphasis_span(text, delim, acc, no_links?) do
    needles = if no_links?, do: ["`", delim], else: ["`", "[", delim]

    case :binary.match(text, needles) do
      {pos, _len} ->
        prefix = binary_part(text, 0, pos)
        rest = binary_part(text, pos, byte_size(text) - pos)
        split_emphasis_span(rest, delim, [prefix | acc], no_links?)

      :nomatch ->
        :no_close
    end
  end

  # Parses embedded inline code and links inside a **...** bold span.
  @spec parse_bold_inline(String.t(), [segment()], boolean()) :: [segment()]
  defp parse_bold_inline(text, acc, no_links? \\ false)
  defp parse_bold_inline("", acc, _no_links?), do: acc

  defp parse_bold_inline("`" <> rest, acc, no_links?) do
    case String.split(rest, "`", parts: 2) do
      [code, remaining] ->
        parse_bold_inline(remaining, [{code, :bold_code} | acc], no_links?)

      [_no_close] ->
        parse_bold_inline(rest, [{"`", :bold} | acc], no_links?)
    end
  end

  defp parse_bold_inline("[" <> rest, acc, false) do
    case match_link(rest) do
      {:ok, label, url, remaining} ->
        parse_bold_inline(remaining, [parse_bold_link_segment(label, url) | acc], false)

      :nomatch ->
        parse_bold_inline(rest, [{"[", :bold} | acc], false)

      :no_links ->
        parse_bold_inline(rest, [{"[", :bold} | acc], true)
    end
  end

  defp parse_bold_inline("<" <> rest, acc, no_links?) do
    case match_angle_autolink(rest) do
      {:ok, url, remaining} ->
        parse_bold_inline(remaining, [{url, {:bold_link, url}} | acc], no_links?)

      :nomatch ->
        parse_bold_inline(rest, [{"<", :bold} | acc], no_links?)
    end
  end

  defp parse_bold_inline(text, acc, no_links?)
       when binary_part(text, 0, 7) in ["http://", "HTTP://"] or
              binary_part(text, 0, 8) in ["https://", "HTTPS://"] do
    case match_bare_url(text, acc) do
      {:ok, url, remaining} ->
        parse_bold_inline(remaining, [{url, {:bold_link, url}} | acc], no_links?)

      {:skip, prefix, remaining} ->
        parse_bold_inline(remaining, [{prefix, :bold} | acc], no_links?)
    end
  end

  defp parse_bold_inline(text, acc, no_links?) do
    needles = if no_links?, do: @bold_inline_needles_no_links, else: @bold_inline_needles

    case :binary.match(text, needles) do
      {0, _len} ->
        {char, rest} = String.split_at(text, 1)
        parse_bold_inline(rest, [{char, :bold} | acc], no_links?)

      {pos, _len} ->
        prefix = binary_part(text, 0, pos)
        rest = binary_part(text, pos, byte_size(text) - pos)
        parse_bold_inline(rest, [{prefix, :bold} | acc], no_links?)

      :nomatch ->
        [{text, :bold} | acc]
    end
  end

  # Parses embedded inline code and links inside a *...* italic span.
  @spec parse_italic_inline(String.t(), [segment()], boolean()) :: [segment()]
  defp parse_italic_inline(text, acc, no_links? \\ false)
  defp parse_italic_inline("", acc, _no_links?), do: acc

  defp parse_italic_inline("`" <> rest, acc, no_links?) do
    case String.split(rest, "`", parts: 2) do
      [code, remaining] ->
        parse_italic_inline(remaining, [{code, :code} | acc], no_links?)

      [_no_close] ->
        parse_italic_inline(rest, [{"`", :italic} | acc], no_links?)
    end
  end

  defp parse_italic_inline("[" <> rest, acc, false) do
    case match_link(rest) do
      {:ok, label, url, remaining} ->
        segment =
          if safe_url?(url),
            do: parse_link_segment(label, url),
            else: {strip_link_label_delimiters(label), :italic}

        parse_italic_inline(remaining, [segment | acc], false)

      :nomatch ->
        parse_italic_inline(rest, [{"[", :italic} | acc], false)

      :no_links ->
        parse_italic_inline(rest, [{"[", :italic} | acc], true)
    end
  end

  defp parse_italic_inline("<" <> rest, acc, no_links?) do
    case match_angle_autolink(rest) do
      {:ok, url, remaining} ->
        parse_italic_inline(remaining, [{url, {:link, url}} | acc], no_links?)

      :nomatch ->
        parse_italic_inline(rest, [{"<", :italic} | acc], no_links?)
    end
  end

  defp parse_italic_inline(text, acc, no_links?)
       when binary_part(text, 0, 7) in ["http://", "HTTP://"] or
              binary_part(text, 0, 8) in ["https://", "HTTPS://"] do
    case match_bare_url(text, acc) do
      {:ok, url, remaining} ->
        parse_italic_inline(remaining, [{url, {:link, url}} | acc], no_links?)

      {:skip, prefix, remaining} ->
        parse_italic_inline(remaining, [{prefix, :italic} | acc], no_links?)
    end
  end

  defp parse_italic_inline(text, acc, no_links?) do
    needles = if no_links?, do: @italic_inline_needles_no_links, else: @italic_inline_needles

    case :binary.match(text, needles) do
      {0, _len} ->
        {char, rest} = String.split_at(text, 1)
        parse_italic_inline(rest, [{char, :italic} | acc], no_links?)

      {pos, _len} ->
        prefix = binary_part(text, 0, pos)
        rest = binary_part(text, pos, byte_size(text) - pos)
        parse_italic_inline(rest, [{prefix, :italic} | acc], no_links?)

      :nomatch ->
        [{text, :italic} | acc]
    end
  end

  # An underscore inside a word is part of the word, as in CommonMark: `usage_limit_reached`
  # is one name, not "usage", an italic "limit" and "reached". Underscores open a
  # span only at the start of a word and close it only at the end of one.
  @spec parse_underscore_span(String.t(), String.t(), :bold | :italic, [segment()], [String.t()]) ::
          [segment()]
  defp parse_underscore_span(rest, mark, style, acc, dead) do
    if mark in dead or word_before?(acc) do
      do_parse_inline(rest, [{mark, :plain} | acc], dead)
    else
      case underscore_span(rest, mark) do
        {inner, remaining} ->
          do_parse_inline(remaining, parse_emphasis_inline(style, inner, acc), dead)

        # A closing mark for any later opening mark would have closed this one too.
        # So the rest of the text is searched once, not once for each opening mark.
        nil ->
          do_parse_inline(rest, [{mark, :plain} | acc], [mark | dead])
      end
    end
  end

  @spec parse_emphasis_inline(:bold | :italic, String.t(), [segment()]) :: [segment()]
  defp parse_emphasis_inline(:bold, inner, acc), do: parse_bold_inline(inner, acc)
  defp parse_emphasis_inline(:italic, inner, acc), do: parse_italic_inline(inner, acc)

  @spec underscore_span(String.t(), String.t()) :: {String.t(), String.t()} | nil
  defp underscore_span(rest, "__") do
    case Regex.run(~r/^(.+?)__(?![\p{L}\p{N}])(.*)$/su, rest) do
      [_, inner, remaining] -> {inner, remaining}
      nil -> nil
    end
  end

  defp underscore_span(rest, "_") do
    case Regex.run(~r/^(.+?)_(?![\p{L}\p{N}_])(.*)$/su, rest) do
      [_, inner, remaining] -> {inner, remaining}
      nil -> nil
    end
  end

  # Whether the text parsed so far ends in a letter or a digit.
  @spec word_before?([segment()]) :: boolean()
  defp word_before?([{text, style} | _earlier]) when style in [:plain, :bold, :italic],
    do: String.match?(text, ~r/[\p{L}\p{N}]$/u)

  defp word_before?(_acc), do: false

  # ── Helpers ─────────────────────────────────────────────────────────────────

  @spec match_angle_autolink(String.t()) :: {:ok, String.t(), String.t()} | :nomatch
  defp match_angle_autolink(rest) do
    case :binary.match(rest, @angle_autolink_stops) do
      {pos, 1} when pos > 0 ->
        angle_autolink_at(rest, pos, :binary.at(rest, pos))

      _other ->
        :nomatch
    end
  end

  @spec angle_autolink_at(String.t(), pos_integer(), byte()) ::
          {:ok, String.t(), String.t()} | :nomatch
  defp angle_autolink_at(rest, pos, ?>) do
    candidate = binary_part(rest, 0, pos)

    if safe_url?(candidate) do
      {:ok, candidate, binary_part(rest, pos + 1, byte_size(rest) - pos - 1)}
    else
      :nomatch
    end
  end

  defp angle_autolink_at(_rest, _pos, _byte), do: :nomatch

  @spec match_bare_url(String.t(), [segment()]) ::
          {:ok, String.t(), String.t()} | {:skip, String.t(), String.t()}
  defp match_bare_url(text, acc) do
    scheme_len = if binary_part(text, 0, 7) in ["http://", "HTTP://"], do: 7, else: 8
    scheme = binary_part(text, 0, scheme_len)
    after_scheme = binary_part(text, scheme_len, byte_size(text) - scheme_len)

    if word_before?(acc) do
      {:skip, scheme, after_scheme}
    else
      raw_end =
        case :binary.match(text, @bare_url_stop_bytes) do
          {pos, _len} -> pos
          :nomatch -> byte_size(text)
        end

      raw = binary_part(text, 0, raw_end)
      url = trim_url_trailing(raw)

      if byte_size(url) > scheme_len and safe_url?(url) do
        remaining = binary_part(text, byte_size(url), byte_size(text) - byte_size(url))
        {:ok, url, remaining}
      else
        {:skip, scheme, after_scheme}
      end
    end
  end

  # Trims GFM-style trailing sentence punctuation and unmatched closing brackets from a bare URL in O(N).
  @spec trim_url_trailing(String.t()) :: String.t()
  defp trim_url_trailing(url) do
    {open_p, close_p, open_b, close_b} = count_delimiters(url, 0, 0, 0, 0)
    trim_url_end(url, byte_size(url), open_p, close_p, open_b, close_b)
  end

  @spec trim_url_end(
          String.t(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) :: String.t()
  defp trim_url_end(_url, 0, _op, _cp, _ob, _cb), do: ""

  defp trim_url_end(url, len, op, cp, ob, cb) do
    case :binary.at(url, len - 1) do
      byte when byte in [?., ?,, ?;, ?:, ?!, ??, ?*, ?~, ?'] ->
        trim_url_end(url, len - 1, op, cp, ob, cb)

      ?) when cp > op ->
        trim_url_end(url, len - 1, op, cp - 1, ob, cb)

      ?] when cb > ob ->
        trim_url_end(url, len - 1, op, cp, ob, cb - 1)

      _other ->
        binary_part(url, 0, len)
    end
  end

  @spec count_delimiters(
          binary(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) :: {non_neg_integer(), non_neg_integer(), non_neg_integer(), non_neg_integer()}
  defp count_delimiters(<<>>, op, cp, ob, cb), do: {op, cp, ob, cb}

  defp count_delimiters(<<?(, rest::binary>>, op, cp, ob, cb),
    do: count_delimiters(rest, op + 1, cp, ob, cb)

  defp count_delimiters(<<?), rest::binary>>, op, cp, ob, cb),
    do: count_delimiters(rest, op, cp + 1, ob, cb)

  defp count_delimiters(<<?[, rest::binary>>, op, cp, ob, cb),
    do: count_delimiters(rest, op, cp, ob + 1, cb)

  defp count_delimiters(<<?], rest::binary>>, op, cp, ob, cb),
    do: count_delimiters(rest, op, cp, ob, cb + 1)

  defp count_delimiters(<<_, rest::binary>>, op, cp, ob, cb),
    do: count_delimiters(rest, op, cp, ob, cb)

  @spec header_segment(segment(), :header1 | :header2 | :header3) :: segment()
  defp header_segment({text, {:link, url}}, _style), do: {text, {:bold_link, url}}

  defp header_segment({text, {kind, _url} = style}, _header_style)
       when kind in [:bold_link, :code_link],
       do: {text, style}

  defp header_segment({text, code}, _style) when code in [:code, :bold_code],
    do: {text, :bold_code}

  defp header_segment({text, _other}, style), do: {text, style}

  @spec blockquote_segment(segment()) :: segment()
  defp blockquote_segment({text, {kind, _url} = style})
       when kind in [:link, :bold_link, :code_link],
       do: {text, style}

  defp blockquote_segment({text, _style}), do: {text, :blockquote}

  @spec match_link(String.t()) ::
          {:ok, String.t(), String.t(), String.t()} | :nomatch | :no_links
  defp match_link(rest), do: scan_link_label(rest, 0)

  @spec scan_link_label(String.t(), non_neg_integer()) ::
          {:ok, String.t(), String.t(), String.t()} | :nomatch | :no_links
  defp scan_link_label(rest, offset) when offset >= byte_size(rest), do: :no_links

  defp scan_link_label(rest, offset) do
    case :binary.match(rest, ["`", "[", "]"], scope: {offset, byte_size(rest) - offset}) do
      :nomatch ->
        :no_links

      {pos, 1} ->
        handle_link_label_byte(rest, pos, :binary.at(rest, pos))
    end
  end

  @spec handle_link_label_byte(String.t(), non_neg_integer(), byte()) ::
          {:ok, String.t(), String.t(), String.t()} | :nomatch | :no_links
  defp handle_link_label_byte(rest, pos, ?`) do
    after_tick = pos + 1

    case :binary.match(rest, "`", scope: {after_tick, byte_size(rest) - after_tick}) do
      {close_tick, 1} -> scan_link_label(rest, close_tick + 1)
      :nomatch -> scan_link_label(rest, after_tick)
    end
  end

  defp handle_link_label_byte(rest, pos, ?]) when pos > 0 do
    after_bracket = binary_part(rest, pos + 1, byte_size(rest) - pos - 1)
    match_link_url(binary_part(rest, 0, pos), after_bracket)
  end

  defp handle_link_label_byte(_rest, _pos, _byte), do: :nomatch

  @spec match_link_url(String.t(), String.t()) ::
          {:ok, String.t(), String.t(), String.t()} | :nomatch | :no_links
  defp match_link_url(label, "(" <> after_paren) do
    case :binary.match(after_paren, ")") do
      :nomatch ->
        :no_links

      {close_paren, 1} when close_paren > 0 ->
        url = binary_part(after_paren, 0, close_paren)

        remaining =
          binary_part(after_paren, close_paren + 1, byte_size(after_paren) - close_paren - 1)

        {:ok, label, url, remaining}

      _empty ->
        :nomatch
    end
  end

  defp match_link_url(_label, _other), do: :nomatch

  @spec parse_link_segment(String.t(), String.t()) :: segment()
  defp parse_link_segment(label, url) do
    safe? = safe_url?(url)

    case unwrap_link_label(label) do
      {:code, code} ->
        {code, if(safe?, do: {:code_link, url}, else: :code)}

      {:bold, bold} ->
        {bold, if(safe?, do: {:bold_link, url}, else: :bold)}

      {:plain, plain} ->
        {plain, if(safe?, do: {:link, url}, else: :plain)}
    end
  end

  @spec parse_bold_link_segment(String.t(), String.t()) :: segment()
  defp parse_bold_link_segment(label, url) do
    safe? = safe_url?(url)

    case unwrap_link_label(label) do
      {:code, code} ->
        {code, if(safe?, do: {:code_link, url}, else: :bold_code)}

      {_, text} ->
        {text, if(safe?, do: {:bold_link, url}, else: :bold)}
    end
  end

  @spec unwrap_link_label(String.t()) :: {:code | :bold | :plain, String.t()}
  defp unwrap_link_label(label) do
    cond do
      wrapped_single?(label, "`") -> {:code, strip_wrapper(label, 1)}
      wrapped_single?(label, "**") -> {:bold, strip_wrapper(label, 2)}
      true -> {:plain, label}
    end
  end

  @spec strip_link_label_delimiters(String.t()) :: String.t()
  defp strip_link_label_delimiters(label) do
    {_kind, inner} = unwrap_link_label(label)
    inner
  end

  @spec wrapped_single?(String.t(), String.t()) :: boolean()
  defp wrapped_single?(text, delim) do
    dlen = byte_size(delim)

    if byte_size(text) > dlen * 2 and String.starts_with?(text, delim) and
         String.ends_with?(text, delim) do
      inner = binary_part(text, dlen, byte_size(text) - dlen * 2)
      not String.contains?(inner, delim)
    else
      false
    end
  end

  @spec strip_wrapper(String.t(), pos_integer()) :: String.t()
  defp strip_wrapper(text, dlen), do: binary_part(text, dlen, byte_size(text) - dlen * 2)

  @doc "Returns whether Markdown may expose this URI as an actionable link."
  @spec safe_url?(String.t()) :: boolean()
  def safe_url?(url) when is_binary(url) do
    if valid_percent_escapes?(url) do
      case URI.new(url) do
        {:ok, uri} -> safe_uri?(uri.scheme, uri)
        {:error, _part} -> false
      end
    else
      false
    end
  end

  @spec valid_percent_escapes?(String.t()) :: boolean()
  defp valid_percent_escapes?(<<>>), do: true

  defp valid_percent_escapes?(<<"%", first, second, rest::binary>>) do
    hex_digit?(first) and hex_digit?(second) and valid_percent_escapes?(rest)
  end

  defp valid_percent_escapes?(<<"%", _rest::binary>>), do: false
  defp valid_percent_escapes?(<<_char, rest::binary>>), do: valid_percent_escapes?(rest)

  @spec hex_digit?(byte()) :: boolean()
  defp hex_digit?(char) do
    (char >= ?0 and char <= ?9) or (char >= ?a and char <= ?f) or (char >= ?A and char <= ?F)
  end

  @spec safe_uri?(String.t() | nil, URI.t()) :: boolean()
  defp safe_uri?(scheme, %URI{host: host}) when scheme in ["http", "https"] do
    is_binary(host) and host != ""
  end

  defp safe_uri?("mailto", %URI{path: path}) do
    is_binary(path) and path != ""
  end

  defp safe_uri?(_scheme, _uri), do: false

  @spec merge_adjacent([segment()]) :: [segment()]
  defp merge_adjacent([]), do: []
  defp merge_adjacent([{text, style} | rest]), do: merge_adjacent(rest, style, [text], [])

  @spec merge_adjacent([segment()], style(), [String.t()], [segment()]) :: [segment()]
  defp merge_adjacent([], style, chunks, acc) do
    Enum.reverse([{chunks |> Enum.reverse() |> IO.iodata_to_binary(), style} | acc])
  end

  defp merge_adjacent([{text, style} | rest], style, chunks, acc) do
    merge_adjacent(rest, style, [text | chunks], acc)
  end

  defp merge_adjacent([{text, next_style} | rest], style, chunks, acc) do
    merged = {chunks |> Enum.reverse() |> IO.iodata_to_binary(), style}
    merge_adjacent(rest, next_style, [text], [merged | acc])
  end

  @spec indent_width(String.t()) :: non_neg_integer()
  defp indent_width(line) do
    line
    |> String.graphemes()
    |> Enum.take_while(&(&1 == " "))
    |> Enum.count()
  end
end
