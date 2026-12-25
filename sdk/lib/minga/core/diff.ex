defmodule Minga.Core.Diff do
  @moduledoc """
  Compile-time SDK stub for in-memory line diffing and hunk operations.

  At runtime, Minga provides the pure implementation. Extensions can call these functions to diff lines, compute character-level change ranges, map hunks to signs, locate hunks, and revert hunks in memory.
  """

  @typedoc """
  A contiguous region of change.

  * `:added`: new lines not in the base
  * `:modified`: lines that differ from the base
  * `:deleted`: lines removed from the base (rendered on the line above)
  """
  @type hunk_type :: :added | :modified | :deleted

  @typedoc """
  A hunk represents a contiguous group of changed lines.

  * `type`: the kind of change
  * `start_line`: first buffer line affected (0-indexed)
  * `count`: number of buffer lines in this hunk (0 for pure deletions)
  * `old_start`: first line in the base content (0-indexed)
  * `old_count`: number of base lines replaced/deleted
  * `old_lines`: the original lines from base (for revert and preview)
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

  @doc "Diffs base lines against current lines and returns a list of hunks."
  @spec diff_lines([String.t()], [String.t()]) :: [hunk()]
  def diff_lines(_base_lines, _current_lines), do: raise("minga_sdk is compile-time only")

  @doc "Returns the hunks of `diff_lines/2` when at most `max_edits` lines differ, and `:over_budget` otherwise."
  @spec diff_lines_within([String.t()], [String.t()], non_neg_integer()) ::
          {:ok, [hunk()]} | :over_budget
  def diff_lines_within(_base_lines, _current_lines, _max_edits),
    do: raise("minga_sdk is compile-time only")

  @doc "Counts inserted and deleted lines without building a diff, up to the given total edit budget."
  @spec edit_counts_within([String.t()], [String.t()], non_neg_integer()) ::
          {added :: non_neg_integer(), removed :: non_neg_integer()} | :over_budget
  def edit_counts_within(_base_lines, _current_lines, _max_edits),
    do: raise("minga_sdk is compile-time only")

  @doc "Computes character-level differences between two strings."
  @spec word_diff(String.t(), String.t()) :: [word_segment()]
  def word_diff(_old_line, _new_line), do: raise("minga_sdk is compile-time only")

  @doc "Extracts character ranges for changed segments from a word-level diff."
  @spec word_diff_ranges(String.t(), String.t()) :: {[char_range()], [char_range()]}
  def word_diff_ranges(_old_line, _new_line), do: raise("minga_sdk is compile-time only")

  @doc "Converts hunks to a per-line sign map for the gutter renderer."
  @spec signs_for_hunks([hunk()]) :: %{non_neg_integer() => hunk_type()}
  def signs_for_hunks(_hunks), do: raise("minga_sdk is compile-time only")

  @doc "Finds the hunk containing or nearest to the given buffer line."
  @spec hunk_at_line([hunk()], non_neg_integer()) :: hunk() | nil
  def hunk_at_line(_hunks, _line), do: raise("minga_sdk is compile-time only")

  @doc "Returns buffer lines with the given hunk reverted to base content."
  @spec revert_hunk([String.t()], hunk()) :: [String.t()]
  def revert_hunk(_current_lines, _hunk), do: raise("minga_sdk is compile-time only")
end
