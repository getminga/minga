defmodule MingaEditor.Extension.VirtualBuffer.Decoration do
  @moduledoc """
  Pure decoration descriptors for extension-owned virtual buffers.

  Decorations reference semantic roles from the active editor theme or explicit style overrides so extensions never depend on `Minga.Core.Decorations` or `MingaEditor.UI.Theme` internals.
  """

  @type role ::
          :diff_added
          | :diff_added_word
          | :diff_removed
          | :diff_removed_word
          | :fold
          | :muted
          | :accent
          | :warning
          | :error

  @type pos :: {non_neg_integer(), non_neg_integer()}
  @type style_or_role :: role() | keyword() | map()
  @type role_or_rgb :: role() | non_neg_integer()
  @type annotation_kind :: :inline_pill | :inline_text | :gutter_icon

  @type t ::
          {:highlight, pos(), pos(), style_or_role(), keyword()}
          | {:annotation, non_neg_integer(), String.t(), keyword()}
          | {:row_background, non_neg_integer(), role_or_rgb()}

  @doc "Builds a highlight range decoration from `start_pos` (inclusive) to `end_pos` (exclusive)."
  @spec highlight(pos(), pos(), style_or_role(), keyword()) :: t()
  def highlight({sl, sc} = start_pos, {el, ec} = end_pos, style_or_role, opts \\ [])
      when is_integer(sl) and sl >= 0 and is_integer(sc) and sc >= 0 and
             is_integer(el) and el >= 0 and is_integer(ec) and ec >= 0 and
             (is_atom(style_or_role) or is_list(style_or_role) or is_map(style_or_role)) and
             is_list(opts) do
    {:highlight, start_pos, end_pos, style_or_role, opts}
  end

  @doc "Builds a line annotation decoration (`:inline_pill`, `:inline_text`, or `:gutter_icon`)."
  @spec annotation(non_neg_integer(), String.t(), keyword()) :: t()
  def annotation(line, text, opts \\ [])
      when is_integer(line) and line >= 0 and is_binary(text) and is_list(opts) do
    {:annotation, line, text, opts}
  end

  @doc "Builds a full-row background decoration for a generated virtual buffer line."
  @spec row_background(non_neg_integer(), role_or_rgb()) :: t()
  def row_background(line, role_or_rgb)
      when is_integer(line) and line >= 0 and
             (is_atom(role_or_rgb) or (is_integer(role_or_rgb) and role_or_rgb in 0..0xFFFFFF)) do
    {:row_background, line, role_or_rgb}
  end
end
