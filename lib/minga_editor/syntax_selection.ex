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

  # Syntax trees nest far less deeply than this; the bound only stops a runaway walk.
  @max_depth 64

  @typep range_result(a) :: {:ok, a} | {:error, :stale | :unavailable | :timeout}
  @typep apply_result(a) :: (State.t(), range_result(a) -> {Ordered.outcome(), State.t()})

  @doc "Builds the enclosing selection chain without changing the caret between rounds."
  @spec ranges(State.t(), ParserQuery.origin(), selection(), apply_result([range()])) :: State.t()
  def ranges(state, origin, selection, apply) do
    {_, state} = ancestors(state, origin, selection, 0, [], apply)
    state
  end

  @spec ancestors(
          State.t(),
          ParserQuery.origin(),
          selection(),
          non_neg_integer(),
          [range()],
          apply_result([range()])
        ) :: {Ordered.outcome(), State.t()}
  defp ancestors(state, origin, {cursor, _} = selection, depth, seen, apply) do
    query = {:structural_nav, cursor, Protocol.ancestor_action(depth)}

    ParserQuery.step(state, origin, query, fn
      state, {:ok, %StructuralNavResult{} = node} ->
        seen = keep_nested(to_range(origin.buffer, node), seen)

        if depth == @max_depth,
          do: apply.(state, {:ok, enclosing(seen, selection)}),
          else: ancestors(state, origin, selection, depth + 1, seen, apply)

      state, {:ok, nil} ->
        apply.(state, {:ok, enclosing(seen, selection)})

      state, {:error, _} = failure ->
        apply.(state, failure)
    end)
  end

  @doc "Asks for the first named child for a shrink without an existing selection chain."
  @spec first_child(State.t(), ParserQuery.origin(), apply_result(range() | nil)) :: State.t()
  def first_child(state, %{marker: {_, _, cursor}} = origin, apply) do
    ParserQuery.ask(state, origin, {:structural_nav, cursor, 1}, fn
      state, {:ok, %StructuralNavResult{} = node} ->
        apply.(state, {:ok, to_range(origin.buffer, node)})

      state, result ->
        apply.(state, result)
    end)
  end

  # Tree-sitter ends are exclusive byte columns; a Visual selection ends on the first byte of its last character.
  @spec to_range(pid(), StructuralNavResult.t()) :: range()
  defp to_range(buffer, %StructuralNavResult{} = node) do
    {end_line, end_col} = inclusive_end(buffer, node)

    %{
      start_line: node.start_row,
      start_col: node.start_col,
      end_line: end_line,
      end_col: end_col
    }
  end

  @spec inclusive_end(pid(), StructuralNavResult.t()) :: Buffer.position()
  defp inclusive_end(buffer, %StructuralNavResult{end_row: row, end_col: col}) when col > 0,
    do: {row, last_character_start(buffer, row, col)}

  defp inclusive_end(buffer, %StructuralNavResult{start_row: start_row, end_row: row})
       when row > start_row do
    {row - 1, last_character_start(buffer, row - 1, :line_end)}
  end

  defp inclusive_end(_buffer, %StructuralNavResult{start_row: row, start_col: col}),
    do: {row, col}

  # The byte column where the character before `exclusive_end` starts, so a multibyte last character is not split.
  @spec last_character_start(pid(), non_neg_integer(), non_neg_integer() | :line_end) ::
          non_neg_integer()
  defp last_character_start(buffer, row, exclusive_end) do
    line =
      case Buffer.lines(buffer, row, 1) do
        [text | _] -> text
        _ -> ""
      end

    exclusive_end = if exclusive_end == :line_end, do: byte_size(line), else: exclusive_end
    Cursor.caret_column(line, max(exclusive_end - 1, 0))
  end

  @spec keep_nested(range(), [range()]) :: [range()]
  defp keep_nested(range, []), do: [range]

  defp keep_nested(range, [inner | _] = seen),
    do: if(contains?(range, inner) and range != inner, do: [range | seen], else: seen)

  @spec enclosing([range()], selection()) :: [range()]
  defp enclosing(seen, selection) do
    Enum.reduce(seen, [], fn range, acc ->
      if strictly_encloses?(range, selection), do: [range | acc], else: acc
    end)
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
