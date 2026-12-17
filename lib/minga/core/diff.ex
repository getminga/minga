defmodule Minga.Core.Diff do
  @moduledoc """
  In-memory line diffing and hunk operations.

  Uses `List.myers_difference/2` for nonempty line-level comparisons and direct hunks for whole-file additions and deletions. Produces hunks consumed by git gutter rendering, hunk navigation, AI diff review, and patch generation.

  Pure computation with no side effects.
  """

  @typedoc """
  A contiguous region of change.

  * `:added` — new lines not in the base
  * `:modified` — lines that differ from the base
  * `:deleted` — lines removed from the base (rendered on the line above)
  """
  @type hunk_type :: :added | :modified | :deleted

  @typedoc """
  A hunk represents a contiguous group of changed lines.

  * `type` — the kind of change
  * `start_line` — first buffer line affected (0-indexed)
  * `count` — number of buffer lines in this hunk (0 for pure deletions)
  * `old_start` — first line in the base content (0-indexed)
  * `old_count` — number of base lines replaced/deleted
  * `old_lines` — the original lines from base (for revert and preview)
  """
  @type hunk :: %{
          type: hunk_type(),
          start_line: non_neg_integer(),
          count: non_neg_integer(),
          old_start: non_neg_integer(),
          old_count: non_neg_integer(),
          old_lines: [String.t()]
        }

  @typedoc "A word-level diff segment: equal, deleted, or inserted text."
  @type word_segment :: {:eq | :del | :ins, String.t()}

  @typedoc "A character range within a line: {start_col, end_col} (0-based, exclusive end)."
  @type char_range :: {non_neg_integer(), non_neg_integer()}

  @doc """
  Diffs base lines against current lines and returns a list of hunks.

  Both inputs should be lists of strings (one per line, without trailing newlines).
  """
  @spec diff_lines([String.t()], [String.t()]) :: [hunk()]
  def diff_lines([], []), do: []

  def diff_lines([], current_lines) when is_list(current_lines) do
    [
      %{
        type: :added,
        start_line: 0,
        count: length(current_lines),
        old_start: 0,
        old_count: 0,
        old_lines: []
      }
    ]
  end

  def diff_lines(base_lines, []) when is_list(base_lines) do
    [
      %{
        type: :deleted,
        start_line: 0,
        count: 0,
        old_start: 0,
        old_count: length(base_lines),
        old_lines: base_lines
      }
    ]
  end

  def diff_lines(base_lines, current_lines) do
    List.myers_difference(base_lines, current_lines)
    |> build_hunks(0, 0, [])
    |> Enum.reverse()
  end

  @doc """
  Returns the hunks of `diff_lines/2` when at most `max_edits` lines must be deleted or inserted to turn `base_lines` into `current_lines`, and `:over_budget` otherwise.

  A line diff costs time proportional to the line count times the number of edited lines, so reordering or rewriting a large file can take seconds. This function first measures that edit count with the same greedy algorithm and stops as soon as it passes `max_edits`, so the refusal costs at most about `(length(base_lines) + length(current_lines)) * max_edits` steps, and an accepted diff costs about the same again. A deleted line and an inserted line are one edit each, so a changed line is two.
  """
  @spec diff_lines_within([String.t()], [String.t()], non_neg_integer()) ::
          {:ok, [hunk()]} | :over_budget
  def diff_lines_within(base_lines, current_lines, max_edits)
      when is_list(base_lines) and is_list(current_lines) and is_integer(max_edits) and
             max_edits >= 0 do
    case edit_distance_within(List.to_tuple(base_lines), List.to_tuple(current_lines), max_edits) do
      :over_budget -> :over_budget
      _distance -> {:ok, diff_lines(base_lines, current_lines)}
    end
  end

  @doc "Counts inserted and deleted lines without building a diff, up to the given total edit budget."
  @spec edit_counts_within([String.t()], [String.t()], non_neg_integer()) ::
          {added :: non_neg_integer(), removed :: non_neg_integer()} | :over_budget
  def edit_counts_within(base_lines, current_lines, max_edits)
      when is_list(base_lines) and is_list(current_lines) and is_integer(max_edits) and
             max_edits >= 0 do
    base = List.to_tuple(base_lines)
    current = List.to_tuple(current_lines)
    growth = tuple_size(current) - tuple_size(base)

    case edit_distance_within(base, current, max_edits) do
      :over_budget -> :over_budget
      distance -> {div(distance + growth, 2), div(distance - growth, 2)}
    end
  end

  # Myers' greedy shortest-edit-script search, measuring only the distance.
  # Round `edits` extends the furthest-reaching path on every diagonal `k = x - y` within reach.
  # `reach` maps each diagonal to the base index its path has consumed.
  @spec edit_distance_within(tuple(), tuple(), non_neg_integer()) ::
          non_neg_integer() | :over_budget
  defp edit_distance_within(base, current, max_edits) do
    if abs(tuple_size(base) - tuple_size(current)) <= max_edits,
      do: edit_rounds(base, current, 0, max_edits, %{1 => 0}),
      else: :over_budget
  end

  @spec edit_rounds(tuple(), tuple(), non_neg_integer(), non_neg_integer(), %{
          integer() => non_neg_integer()
        }) :: non_neg_integer() | :over_budget
  defp edit_rounds(_base, _current, edits, max_edits, _reach) when edits > max_edits,
    do: :over_budget

  defp edit_rounds(base, current, edits, max_edits, reach) do
    case extend_diagonals(base, current, edits, -edits, reach) do
      :reached_end -> edits
      {:continue, reach} -> edit_rounds(base, current, edits + 1, max_edits, reach)
    end
  end

  @spec extend_diagonals(tuple(), tuple(), non_neg_integer(), integer(), %{
          integer() => non_neg_integer()
        }) :: :reached_end | {:continue, %{integer() => non_neg_integer()}}
  defp extend_diagonals(_base, _current, edits, k, reach) when k > edits, do: {:continue, reach}

  defp extend_diagonals(base, current, edits, k, reach) do
    x =
      if k == -edits or (k != edits and Map.fetch!(reach, k - 1) < Map.fetch!(reach, k + 1)),
        do: Map.fetch!(reach, k + 1),
        else: Map.fetch!(reach, k - 1) + 1

    x = follow_matches(base, current, x, x - k)

    if x >= tuple_size(base) and x - k >= tuple_size(current),
      do: :reached_end,
      else: extend_diagonals(base, current, edits, k + 2, Map.put(reach, k, x))
  end

  # Follows equal lines diagonally from `{x, y}` and returns the base index it stops at.
  @spec follow_matches(tuple(), tuple(), non_neg_integer(), integer()) :: non_neg_integer()
  defp follow_matches(base, current, x, y)
       when x < tuple_size(base) and y >= 0 and y < tuple_size(current) do
    if elem(base, x) == elem(current, y),
      do: follow_matches(base, current, x + 1, y + 1),
      else: x
  end

  defp follow_matches(_base, _current, x, _y), do: x

  @doc """
  Computes character-level differences between two strings.

  Returns a list of tagged segments indicating equal, deleted, and inserted
  character ranges. Skips computation for lines longer than 500 characters,
  returning the full old line as `:del` and full new line as `:ins`.
  """
  @spec word_diff(String.t(), String.t()) :: [word_segment()]
  def word_diff(old_line, new_line)
      when byte_size(old_line) > 500 or byte_size(new_line) > 500 do
    [{:del, old_line}, {:ins, new_line}]
  end

  def word_diff(old_line, new_line) do
    String.myers_difference(old_line, new_line)
  end

  @doc """
  Extracts character ranges for changed segments from a word-level diff.

  Returns `{del_ranges, ins_ranges}` where each range is `{start_col, end_col}`
  with 0-based start and exclusive end. Ranges track column offsets from the
  perspective of each side: `:del` ranges index into the old line, `:ins` ranges
  index into the new line.
  """
  @spec word_diff_ranges(String.t(), String.t()) :: {[char_range()], [char_range()]}
  def word_diff_ranges(old_line, new_line) do
    segments = word_diff(old_line, new_line)
    del_ranges = extract_ranges(segments, :del)
    ins_ranges = extract_ranges(segments, :ins)
    {del_ranges, ins_ranges}
  end

  @doc """
  Converts hunks to a per-line sign map for the gutter renderer.

  Returns `%{line_number => :added | :modified | :deleted}`.
  Deleted hunks are placed on the line above the deletion point
  (or line 0 if deleted at the start).
  """
  @spec signs_for_hunks([hunk()]) :: %{non_neg_integer() => hunk_type()}
  def signs_for_hunks(hunks) do
    Enum.reduce(hunks, %{}, &add_hunk_signs/2)
  end

  @spec add_hunk_signs(hunk(), %{non_neg_integer() => hunk_type()}) ::
          %{non_neg_integer() => hunk_type()}
  defp add_hunk_signs(%{type: :deleted, start_line: start}, acc) do
    sign_line = max(0, start - 1)
    Map.put_new(acc, sign_line, :deleted)
  end

  defp add_hunk_signs(%{type: type, start_line: start, count: count}, acc) do
    Enum.reduce(0..(count - 1)//1, acc, fn offset, inner_acc ->
      Map.put(inner_acc, start + offset, type)
    end)
  end

  @doc """
  Finds the hunk containing or nearest to the given buffer line.
  """
  @spec hunk_at_line([hunk()], non_neg_integer()) :: hunk() | nil
  def hunk_at_line([], _line), do: nil

  def hunk_at_line(hunks, line) do
    Enum.find(hunks, fn hunk ->
      case hunk.type do
        :deleted ->
          hunk.start_line == line or hunk.start_line - 1 == line

        _ ->
          line >= hunk.start_line and line < hunk.start_line + hunk.count
      end
    end)
  end

  @doc """
  Returns buffer lines with the given hunk reverted to base content.

  For added hunks: removes the added lines.
  For modified hunks: replaces with the old lines.
  For deleted hunks: re-inserts the old lines at the deletion point.
  """
  @spec revert_hunk([String.t()], hunk()) :: [String.t()]
  def revert_hunk(current_lines, %{type: :added, start_line: start, count: count}) do
    {before, rest} = Enum.split(current_lines, start)
    {_removed, after_} = Enum.split(rest, count)
    before ++ after_
  end

  def revert_hunk(current_lines, %{type: :modified, start_line: start, count: count} = hunk) do
    {before, rest} = Enum.split(current_lines, start)
    {_removed, after_} = Enum.split(rest, count)
    before ++ hunk.old_lines ++ after_
  end

  def revert_hunk(current_lines, %{type: :deleted, start_line: start} = hunk) do
    {before, after_} = Enum.split(current_lines, start)
    before ++ hunk.old_lines ++ after_
  end

  # ── Private: word-level diff helpers ────────────────────────────────────────

  @spec extract_ranges([word_segment()], :del | :ins) :: [char_range()]
  defp extract_ranges(segments, target_tag) do
    skip_tag = opposite_tag(target_tag)

    {ranges, _offset} =
      Enum.reduce(segments, {[], 0}, fn
        {^skip_tag, _text}, {acc, offset} ->
          # The opposite side's text doesn't advance our column offset
          {acc, offset}

        {^target_tag, text}, {acc, offset} ->
          len = String.length(text)
          {[{offset, offset + len} | acc], offset + len}

        {:eq, text}, {acc, offset} ->
          {acc, offset + String.length(text)}
      end)

    Enum.reverse(ranges)
  end

  @spec opposite_tag(:del | :ins) :: :ins | :del
  defp opposite_tag(:del), do: :ins
  defp opposite_tag(:ins), do: :del

  # ── Private: hunk building ─────────────────────────────────────────────────

  @spec build_hunks([{atom(), [String.t()]}], non_neg_integer(), non_neg_integer(), [hunk()]) ::
          [hunk()]
  defp build_hunks([], _cur, _base, acc), do: acc

  defp build_hunks([{:eq, lines} | rest], cur, base, acc) do
    len = Enum.count(lines)
    build_hunks(rest, cur + len, base + len, acc)
  end

  # Delete followed by insert = modification
  defp build_hunks([{:del, del_lines}, {:ins, ins_lines} | rest], cur, base, acc) do
    hunk = %{
      type: :modified,
      start_line: cur,
      count: Enum.count(ins_lines),
      old_start: base,
      old_count: Enum.count(del_lines),
      old_lines: del_lines
    }

    build_hunks(rest, cur + Enum.count(ins_lines), base + Enum.count(del_lines), [hunk | acc])
  end

  # Pure deletion
  defp build_hunks([{:del, del_lines} | rest], cur, base, acc) do
    hunk = %{
      type: :deleted,
      start_line: cur,
      count: 0,
      old_start: base,
      old_count: Enum.count(del_lines),
      old_lines: del_lines
    }

    build_hunks(rest, cur, base + Enum.count(del_lines), [hunk | acc])
  end

  # Pure insertion
  defp build_hunks([{:ins, ins_lines} | rest], cur, base, acc) do
    hunk = %{
      type: :added,
      start_line: cur,
      count: Enum.count(ins_lines),
      old_start: base,
      old_count: 0,
      old_lines: []
    }

    build_hunks(rest, cur + Enum.count(ins_lines), base, [hunk | acc])
  end
end
