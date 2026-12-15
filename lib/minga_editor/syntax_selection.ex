defmodule MingaEditor.SyntaxSelection do
  @moduledoc """
  Smart selection from the syntax tree, for buffers no language server serves.

  `SPC c v` and `SPC c V` (and their aliases `⌥h` and `⌥l`) expand and shrink the selection by syntax node. A language server answers that with `textDocument/selectionRange`. Without one, this module builds the same chain from tree-sitter: the named nodes around the selection, innermost first, each strictly larger than the last. `MingaEditor.LspActions` stores the chain and walks it exactly as it walks a language server's.

  Ranges use buffer coordinates with an inclusive end, so the end is where the cursor sits in a Visual selection.
  """

  alias Minga.Buffer
  alias Minga.Buffer.Cursor
  alias Minga.Parser.Protocol
  alias MingaEditor.Input.Ordered
  alias MingaEditor.Input.ParserQuery
  alias MingaEditor.State
  alias Minga.Parser.StructuralNavResult

  @typedoc "One selection step: an inclusive range in buffer coordinates."
  @type range :: %{
          start_line: non_neg_integer(),
          start_col: non_neg_integer(),
          end_line: non_neg_integer(),
          end_col: non_neg_integer()
        }

  @typedoc "The current selection as inclusive start and end positions, or the cursor when nothing is selected."
  @type selection :: {Buffer.position(), Buffer.position()}

  @typep range_result(a) :: {:ok, a} | {:error, :stale | :unavailable | :timeout}
  @typep apply_result(a) :: (State.t(), range_result(a) -> {Ordered.outcome(), State.t()})
  @typep end_position :: {non_neg_integer(), non_neg_integer() | :line_end} | :at_start

  @doc "Builds the enclosing selection chain from one parser reply."
  @spec ranges(State.t(), ParserQuery.origin(), selection(), apply_result([range()])) :: State.t()
  def ranges(state, origin, {start, _} = selection, apply) do
    ParserQuery.ask(state, origin, {:ancestor_chain, start}, fn
      state, {:ok, ranges} ->
        apply.(state, {:ok, enclosing(origin.buffer, ranges, selection)})

      state, {:error, _} = failure ->
        apply.(state, failure)
    end)
  end

  @doc "Asks for the first named child for a shrink without an existing selection chain."
  @spec first_child(State.t(), ParserQuery.origin(), apply_result(range() | nil)) :: State.t()
  def first_child(state, %{marker: {_, _, cursor}} = origin, apply) do
    ParserQuery.ask(state, origin, {:structural_nav, cursor, 1}, fn
      state, {:ok, %StructuralNavResult{} = node} ->
        range = {node.start_row, node.start_col, node.end_row, node.end_col}
        lines = end_lines(origin.buffer, [range])
        apply.(state, {:ok, to_range(range, lines)})

      state, result ->
        apply.(state, result)
    end)
  end

  @spec end_lines(pid(), [Protocol.ancestor_range()]) :: %{non_neg_integer() => String.t()}
  defp end_lines(buffer, ranges) do
    rows =
      Enum.reduce(ranges, MapSet.new(), fn range, rows ->
        case end_position(range) do
          {row, _} -> MapSet.put(rows, row)
          :at_start -> rows
        end
      end)

    case MapSet.to_list(rows) do
      [] -> %{}
      rows -> Buffer.lines_at(buffer, rows)
    end
  end

  # Tree-sitter ends are exclusive byte columns; Visual ends at the start of the last grapheme.
  @spec to_range(Protocol.ancestor_range(), %{non_neg_integer() => String.t()}) :: range()
  defp to_range({sr, sc, _, _} = range, lines) do
    {er, ec} =
      case end_position(range) do
        :at_start ->
          {sr, sc}

        {row, exclusive_end} ->
          {row, last_character_start(Map.get(lines, row, ""), exclusive_end)}
      end

    %{start_line: sr, start_col: sc, end_line: er, end_col: ec}
  end

  @spec end_position(Protocol.ancestor_range()) :: end_position()
  defp end_position({_, _, row, col}) when col > 0, do: {row, col}
  defp end_position({start_row, _, row, 0}) when row > start_row, do: {row - 1, :line_end}
  defp end_position(_), do: :at_start

  @spec last_character_start(String.t(), non_neg_integer() | :line_end) :: non_neg_integer()
  defp last_character_start(line, exclusive_end) do
    exclusive_end = if exclusive_end == :line_end, do: byte_size(line), else: exclusive_end
    Cursor.caret_column(line, max(exclusive_end - 1, 0))
  end

  @spec keep_nested(range(), [range()]) :: [range()]
  defp keep_nested(range, []), do: [range]

  defp keep_nested(range, [inner | _] = seen),
    do: if(contains?(range, inner) and range != inner, do: [range | seen], else: seen)

  @spec enclosing(pid(), [Protocol.ancestor_range()], selection()) :: [range()]
  defp enclosing(buffer, ranges, selection) do
    lines = end_lines(buffer, ranges)

    ranges
    |> Enum.reduce([], fn raw_range, seen ->
      range = to_range(raw_range, lines)
      if strictly_encloses?(range, selection), do: keep_nested(range, seen), else: seen
    end)
    |> Enum.reverse()
  end

  @spec contains?(range(), range()) :: boolean()
  defp contains?(outer, inner) do
    {outer.start_line, outer.start_col} <= {inner.start_line, inner.start_col} and
      {outer.end_line, outer.end_col} >= {inner.end_line, inner.end_col}
  end

  @spec strictly_encloses?(range(), selection()) :: boolean()
  defp strictly_encloses?(range, {sel_start, sel_end}) do
    range_start = {range.start_line, range.start_col}
    range_end = {range.end_line, range.end_col}

    range_start <= sel_start and range_end >= sel_end and
      {range_start, range_end} != {sel_start, sel_end}
  end
end
