defmodule Minga.Core.DiffView do
  @moduledoc """
  Compile-time SDK stub for building unified and side-by-side diff views.

  At runtime, Minga provides the pure calculation module that produces interleaved diff text and per-line metadata for rendering as a read-only buffer with decorations.
  """

  alias Minga.Core.Diff

  @type line_type :: :context | :added | :removed | :header | :fold
  @type pane_line_type :: :context | :added | :removed | :blank | :fold

  @typedoc "Metadata for a single display line in the diff view."
  @type line_meta :: %{
          required(:type) => line_type(),
          required(:original_line) => non_neg_integer() | nil,
          required(:fold_count) => non_neg_integer() | nil,
          required(:word_changes) => [Diff.char_range()] | nil,
          optional(:left_type) => pane_line_type(),
          optional(:right_type) => pane_line_type(),
          optional(:left_width) => pos_integer(),
          optional(:separator_col) => non_neg_integer(),
          optional(:left_word_changes) => [Diff.char_range()] | nil,
          optional(:right_word_changes) => [Diff.char_range()] | nil
        }

  @typedoc "Result of building a diff view: the text content and per-line metadata."
  @type diff_view_result :: %{
          text: String.t(),
          line_metadata: [line_meta()],
          hunk_lines: [non_neg_integer()]
        }

  @doc "Builds a unified diff view from base and current content."
  @spec build(String.t(), String.t()) :: diff_view_result()
  def build(_base_content, _current_content), do: raise("minga_sdk is compile-time only")

  @doc "Builds a unified diff view from pre-computed hunks."
  @spec build_from_hunks([String.t()], [String.t()], [Diff.hunk()]) :: diff_view_result()
  def build_from_hunks(_base_lines, _current_lines, _hunks),
    do: raise("minga_sdk is compile-time only")

  @doc "Builds a GUI side-by-side diff view from base and current content."
  @spec build_side_by_side(String.t(), String.t(), pos_integer()) :: diff_view_result()
  def build_side_by_side(_base_content, _current_content, _pane_width \\ 80),
    do: raise("minga_sdk is compile-time only")

  @doc "Builds a GUI side-by-side diff view from pre-computed hunks."
  @spec build_side_by_side_from_hunks([String.t()], [String.t()], [Diff.hunk()], pos_integer()) ::
          diff_view_result()
  def build_side_by_side_from_hunks(_base_lines, _current_lines, _hunks, _pane_width),
    do: raise("minga_sdk is compile-time only")
end
