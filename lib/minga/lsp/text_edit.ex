defmodule Minga.LSP.TextEdit do
  @moduledoc """
  Applies LSP text edits to one immutable content snapshot.

  Ranges are converted with the negotiated position encoding, validated against the original content, checked for overlap, and assembled in one pass. Invalid server output never produces partial content.
  """

  alias Minga.LSP.PositionEncoding

  @enforce_keys [:start_offset, :end_offset, :new_text, :response_index]
  defstruct [:start_offset, :end_offset, :new_text, :response_index]

  @type t :: %__MODULE__{
          start_offset: non_neg_integer(),
          end_offset: non_neg_integer(),
          new_text: String.t(),
          response_index: non_neg_integer()
        }

  @type line_meta :: %{start_offset: non_neg_integer(), text: String.t()}
  @type error :: :invalid_edit | :overlapping_edits
  @typep text_parts :: {binary(), binary()}
  @typep separator :: {non_neg_integer(), 1 | 2} | nil

  @doc "Encodes one absolute byte offset or two ordered endpoints using the line coordinates used to decode edits."
  @spec positions_at(text_parts(), nonempty_list(non_neg_integer()), PositionEncoding.encoding()) ::
          [map()]
  def positions_at({before, after_cursor}, points, encoding) do
    limit =
      case points do
        [point] -> point
        [_start, finish] -> finish
      end

    pattern = :binary.compile_pattern(["\r", "\n"])
    source = {before, after_cursor, byte_size(before), limit, pattern}

    encode_positions(points, source, 0, 0, next_separator(source, 0), encoding)
  end

  @doc "Reads an exclusive LSP range from one document snapshot."
  @spec text_at_range(String.t(), map(), PositionEncoding.encoding()) ::
          {:ok, String.t()} | {:error, error()}
  def text_at_range(content, range, encoding) do
    case normalize(%{"range" => range, "newText" => ""}, 0, index_lines(content), encoding) do
      {:ok, %{start_offset: start, end_offset: finish}} ->
        {:ok, binary_part(content, start, finish - start)}

      {:error, _} = error ->
        error
    end
  end

  @doc "Applies a list of LSP TextEdit maps to `content` using `encoding`."
  @spec apply(String.t(), [map()], PositionEncoding.encoding()) ::
          {:ok, String.t()} | {:error, error()}
  def apply(content, edits, encoding)
      when is_binary(content) and is_list(edits) and encoding in [:utf8, :utf16, :utf32] do
    with {:ok, replacements} <- replacements(content, edits, encoding) do
      {:ok, assemble(content, replacements)}
    end
  end

  @doc "Returns validated byte replacements in the original document's coordinates."
  @spec replacements(String.t(), [map()], PositionEncoding.encoding()) ::
          {:ok, [{non_neg_integer(), non_neg_integer(), String.t()}]} | {:error, error()}
  def replacements(content, edits, encoding) do
    lines = index_lines(content)

    with {:ok, normalized} <- normalize_all(edits, lines, encoding, 0, []),
         :ok <- validate_non_overlapping(normalized) do
      {:ok,
       Enum.map(normalized, &{&1.start_offset, &1.end_offset - &1.start_offset, &1.new_text})}
    end
  end

  @spec normalize_all([map()], tuple(), PositionEncoding.encoding(), non_neg_integer(), [t()]) ::
          {:ok, [t()]} | {:error, :invalid_edit}
  defp normalize_all([], _lines, _encoding, _index, normalized) do
    {:ok, Enum.sort_by(normalized, &{&1.start_offset, &1.end_offset, &1.response_index})}
  end

  defp normalize_all([edit | rest], lines, encoding, index, normalized) do
    case normalize(edit, index, lines, encoding) do
      {:ok, value} -> normalize_all(rest, lines, encoding, index + 1, [value | normalized])
      {:error, :invalid_edit} = error -> error
    end
  end

  @spec normalize(map(), non_neg_integer(), tuple(), PositionEncoding.encoding()) ::
          {:ok, t()} | {:error, :invalid_edit}
  defp normalize(
         %{
           "range" => %{
             "start" => %{"line" => start_line, "character" => start_character},
             "end" => %{"line" => end_line, "character" => end_character}
           },
           "newText" => new_text
         },
         response_index,
         lines,
         encoding
       )
       when is_integer(start_line) and start_line >= 0 and is_integer(start_character) and
              start_character >= 0 and is_integer(end_line) and end_line >= 0 and
              is_integer(end_character) and end_character >= 0 and is_binary(new_text) do
    with {:ok, start_offset} <- absolute_offset(lines, start_line, start_character, encoding),
         {:ok, end_offset} when start_offset <= end_offset <-
           absolute_offset(lines, end_line, end_character, encoding) do
      {:ok,
       %__MODULE__{
         start_offset: start_offset,
         end_offset: end_offset,
         new_text: new_text,
         response_index: response_index
       }}
    else
      _ -> {:error, :invalid_edit}
    end
  end

  defp normalize(_edit, _response_index, _lines, _encoding), do: {:error, :invalid_edit}

  @spec absolute_offset(
          tuple(),
          non_neg_integer(),
          non_neg_integer(),
          PositionEncoding.encoding()
        ) ::
          {:ok, non_neg_integer()} | {:error, :invalid_edit}
  defp absolute_offset(lines, line, character, encoding) when line < tuple_size(lines) do
    %{start_offset: start_offset, text: line_text} = elem(lines, line)

    with {:ok, byte_col} <- byte_column(line_text, character, encoding) do
      {:ok, start_offset + byte_col}
    end
  end

  defp absolute_offset(_lines, _line, _character, _encoding), do: {:error, :invalid_edit}

  @spec byte_column(String.t(), non_neg_integer(), PositionEncoding.encoding()) ::
          {:ok, non_neg_integer()} | {:error, :invalid_edit}
  defp byte_column(line, character, :utf8) when character > byte_size(line),
    do: {:ok, byte_size(line)}

  defp byte_column(line, character, :utf8) when character <= byte_size(line) do
    prefix = binary_part(line, 0, character)
    if String.valid?(prefix), do: {:ok, character}, else: {:error, :invalid_edit}
  end

  defp byte_column(_line, _character, :utf8), do: {:error, :invalid_edit}
  defp byte_column(line, character, :utf32), do: walk_units(line, character, :utf32, 0)
  defp byte_column(line, character, :utf16), do: walk_units(line, character, :utf16, 0)

  @spec walk_units(String.t(), integer(), :utf16 | :utf32, non_neg_integer()) ::
          {:ok, non_neg_integer()} | {:error, :invalid_edit}
  defp walk_units(_line, 0, _encoding, byte_offset), do: {:ok, byte_offset}
  defp walk_units(<<>>, _remaining, _encoding, byte_offset), do: {:ok, byte_offset}

  defp walk_units(<<codepoint::utf8, rest::binary>>, remaining, encoding, byte_offset) do
    units = units(codepoint, encoding)

    if remaining < units do
      {:error, :invalid_edit}
    else
      bytes = byte_size(<<codepoint::utf8>>)
      walk_units(rest, remaining - units, encoding, byte_offset + bytes)
    end
  end

  @spec units(non_neg_integer(), :utf16 | :utf32) :: 1 | 2
  defp units(_codepoint, :utf32), do: 1
  defp units(codepoint, :utf16) when codepoint <= 0xFFFF, do: 1
  defp units(_codepoint, :utf16), do: 2

  @typep line_source ::
           {binary(), binary(), non_neg_integer(), non_neg_integer(), :binary.cp()}

  @doc "Indexes `content` into external lines separated by CRLF, CR, or LF."
  @spec index_lines(String.t()) :: tuple()
  def index_lines(content) when is_binary(content) do
    # A flat document and the two halves of the editor's gap buffer use the same
    # separator scanner, including when the gap falls between CR and LF.
    size = byte_size(content)
    source = {content, "", size, size, :binary.compile_pattern(["\r", "\n"])}

    source
    |> index_lines(0, [])
    |> Enum.reverse()
    |> List.to_tuple()
  end

  @doc "Resolves an external `{line, character}` in an `index_lines/1` table to `{:ok, byte_offset, character_byte_col}` or `:error`."
  @spec exact_external_offset(tuple(), integer(), integer(), PositionEncoding.encoding()) ::
          {:ok, non_neg_integer(), non_neg_integer()} | :error
  def exact_external_offset(indexed, line, character, encoding)
      when is_tuple(indexed) and is_integer(line) and line >= 0 and line < tuple_size(indexed) and
             is_integer(character) and character >= 0 and encoding in [:utf8, :utf16, :utf32] do
    %{start_offset: start_offset, text: line_text} = elem(indexed, line)

    case Minga.Core.PositionEncoding.exact_byte_column(line_text, character, encoding) do
      {:ok, byte_col} -> {:ok, start_offset + byte_col, byte_col}
      {:error, _reason} -> :error
    end
  end

  def exact_external_offset(_indexed, _line, _character, _encoding), do: :error

  @spec index_lines(line_source(), non_neg_integer(), [line_meta()]) :: [line_meta()]
  defp index_lines({content, _, _, size, _} = source, start, lines) do
    case next_separator(source, start) do
      {stop, width} ->
        line = %{start_offset: start, text: binary_part(content, start, stop - start)}
        index_lines(source, stop + width, [line | lines])

      nil ->
        [%{start_offset: start, text: binary_part(content, start, size - start)} | lines]
    end
  end

  @spec next_separator(line_source(), non_neg_integer()) :: separator()
  defp next_separator({_, _, _, limit, _}, start) when start >= limit, do: nil

  defp next_separator({before, after_cursor, gap, limit, pattern} = source, start)
       when start < gap do
    case :binary.match(before, pattern, scope: {start, min(gap, limit) - start}) do
      {point, 1} when point + 1 == gap ->
        {point, separator_width(:binary.at(before, point), first_byte(after_cursor))}

      {point, 1} ->
        {point, separator_width(:binary.at(before, point), :binary.at(before, point + 1))}

      :nomatch ->
        next_separator(source, gap)
    end
  end

  defp next_separator({_, after_cursor, gap, limit, pattern}, start) do
    case :binary.match(after_cursor, pattern, scope: {start - gap, limit - start}) do
      {point, 1} ->
        next = if point + 1 < byte_size(after_cursor), do: :binary.at(after_cursor, point + 1)
        {gap + point, separator_width(:binary.at(after_cursor, point), next)}

      :nomatch ->
        nil
    end
  end

  @spec separator_width(byte(), byte() | nil) :: 1 | 2
  defp separator_width(?\r, ?\n), do: 2
  defp separator_width(_separator, _next), do: 1

  @spec first_byte(binary()) :: byte() | nil
  defp first_byte(<<byte, _::binary>>), do: byte
  defp first_byte(<<>>), do: nil

  @spec encode_positions(
          [non_neg_integer()],
          line_source(),
          non_neg_integer(),
          non_neg_integer(),
          separator(),
          PositionEncoding.encoding()
        ) :: [map()]
  defp encode_positions([], _source, _line, _start, _separator, _encoding), do: []

  defp encode_positions([point | _] = points, source, line, _start, {stop, width}, encoding)
       when stop + width <= point do
    start = stop + width
    encode_positions(points, source, line + 1, start, next_separator(source, start), encoding)
  end

  defp encode_positions([point | rest], source, line, start, separator, encoding) do
    # A point inside CRLF belongs to the preceding line, at its end.
    finish = if separator, do: min(point, elem(separator, 0)), else: point
    col = finish - start

    position =
      case encoding do
        :utf8 ->
          %{"line" => line, "character" => col}

        _ ->
          PositionEncoding.to_lsp({line, col}, slice_text(source, start, finish), encoding)
      end

    [position | encode_positions(rest, source, line, start, separator, encoding)]
  end

  @spec slice_text(line_source(), non_neg_integer(), non_neg_integer()) :: binary()
  defp slice_text({before, _, gap, _, _}, start, finish) when finish <= gap,
    do: binary_part(before, start, finish - start)

  defp slice_text({_, after_cursor, gap, _, _}, start, finish) when start >= gap,
    do: binary_part(after_cursor, start - gap, finish - start)

  defp slice_text({before, after_cursor, gap, _, _}, start, finish),
    do: binary_part(before, start, gap - start) <> binary_part(after_cursor, 0, finish - gap)

  @spec validate_non_overlapping([t()]) :: :ok | {:error, :overlapping_edits}
  defp validate_non_overlapping([%{end_offset: left_end}, %{start_offset: right_start} | _])
       when right_start < left_end,
       do: {:error, :overlapping_edits}

  defp validate_non_overlapping([_ | rest]), do: validate_non_overlapping(rest)
  defp validate_non_overlapping([]), do: :ok

  @spec assemble(String.t(), [{non_neg_integer(), non_neg_integer(), String.t()}]) :: String.t()
  defp assemble(content, edits) do
    {chunks, cursor} =
      Enum.reduce(edits, {[], 0}, fn {start, length, text}, {chunks, cursor} ->
        untouched = binary_part(content, cursor, start - cursor)
        {[text, untouched | chunks], start + length}
      end)

    suffix = binary_part(content, cursor, byte_size(content) - cursor)
    [suffix | chunks] |> Enum.reverse() |> IO.iodata_to_binary()
  end
end
