defmodule MingaEditor.Extension.VirtualBuffer.DecorationCompiler do
  @moduledoc false

  alias Minga.Core.Color
  alias Minga.Core.Decorations
  alias Minga.Core.Face
  alias MingaEditor.Extension.VirtualBuffer.Decoration
  alias MingaEditor.UI.Theme

  @typep compiled_highlight ::
           {Decoration.pos(), Decoration.pos(), Face.t(), atom(), integer()}
  @typep compiled_annotation :: {non_neg_integer(), String.t(), keyword()}
  @type compiled :: %{
          highlights: [compiled_highlight()],
          annotations: [compiled_annotation()],
          backgrounds: %{optional(non_neg_integer()) => non_neg_integer()}
        }
  @type error :: {:error, {:invalid_decoration, term()}}

  @roles [
    :diff_added,
    :diff_added_word,
    :diff_removed,
    :diff_removed_word,
    :fold,
    :muted,
    :accent,
    :warning,
    :error
  ]

  @face_fields [
    :fg,
    :bg,
    :bold,
    :italic,
    :underline,
    :underline_style,
    :underline_color,
    :strikethrough,
    :reverse,
    :blend
  ]

  @color_fields [:fg, :bg, :underline_color]
  @bool_fields [:bold, :italic, :underline, :strikethrough, :reverse]
  @underline_styles [:line, :curl, :dashed, :dotted, :double]
  @annotation_kinds [:inline_pill, :inline_text, :gutter_icon]

  @doc "Validates and compiles decorations against `theme` in the caller process."
  @spec compile(term(), Theme.t()) :: {:ok, compiled()} | error()
  def compile(items, %Theme{} = theme) when is_list(items) do
    initial = %{highlights: [], annotations: [], backgrounds: %{}}

    case compile_items(items, initial, theme) do
      {:ok, %{highlights: highlights, annotations: annotations} = compiled} ->
        {:ok,
         %{
           compiled
           | highlights: Enum.reverse(highlights),
             annotations: Enum.reverse(annotations)
         }}

      {:error, _reason} = error ->
        error
    end
  end

  def compile(items, %Theme{}), do: {:error, {:invalid_decoration, {:not_a_list, items}}}

  @doc "Applies already-validated compiled decorations inside a buffer decoration batch."
  @spec apply_compiled(Decorations.t(), compiled()) :: Decorations.t()
  def apply_compiled(%Decorations{} = decorations, %{
        highlights: highlights,
        annotations: annotations,
        backgrounds: backgrounds
      }) do
    decs =
      Enum.reduce(highlights, decorations, fn {start_pos, end_pos, face, group, priority}, acc ->
        Decorations.highlight_group(acc, group, start_pos, end_pos,
          style: face,
          priority: priority
        )
      end)

    decs =
      Enum.reduce(annotations, decs, fn {line, text, ann_opts}, acc ->
        {_id, updated} = Decorations.add_annotation(acc, line, text, ann_opts)
        updated
      end)

    if map_size(backgrounds) > 0 do
      Decorations.put_generated_row_backgrounds(decs, backgrounds)
    else
      decs
    end
  end

  @spec compile_items([term()], compiled(), Theme.t()) :: {:ok, compiled()} | error()
  defp compile_items([], acc, _theme), do: {:ok, acc}

  defp compile_items([item | rest], acc, theme) do
    case compile_item(item, theme) do
      {:ok, compiled_item} -> compile_items(rest, merge_item(acc, compiled_item), theme)
      {:error, _reason} = error -> error
    end
  end

  @spec merge_item(compiled(), tuple()) :: compiled()
  defp merge_item(acc, {:highlight, entry}), do: %{acc | highlights: [entry | acc.highlights]}
  defp merge_item(acc, {:annotation, entry}), do: %{acc | annotations: [entry | acc.annotations]}

  defp merge_item(acc, {:row_background, line, rgb}),
    do: %{acc | backgrounds: Map.put(acc.backgrounds, line, rgb)}

  @spec compile_item(term(), Theme.t()) :: {:ok, tuple()} | error()
  defp compile_item(
         {:highlight, {sl, sc} = start_pos, {el, ec} = end_pos, style_or_role, opts},
         theme
       )
       when is_integer(sl) and sl >= 0 and is_integer(sc) and sc >= 0 and
              is_integer(el) and el >= 0 and is_integer(ec) and ec >= 0 and
              is_list(opts) do
    with :ok <- require_keyword(opts),
         {:ok, face} <- resolve_face(style_or_role, theme),
         group when is_atom(group) <- Keyword.get(opts, :group, :extension),
         priority when is_integer(priority) <- Keyword.get(opts, :priority, 1) do
      {:ok, {:highlight, {start_pos, end_pos, face, group, priority}}}
    else
      _invalid ->
        {:error, {:invalid_decoration, {:highlight, start_pos, end_pos, style_or_role, opts}}}
    end
  end

  defp compile_item({:annotation, line, text, opts}, theme)
       when is_integer(line) and line >= 0 and is_binary(text) and is_list(opts) do
    with :ok <- require_keyword(opts),
         kind when kind in @annotation_kinds <- Keyword.get(opts, :kind, :inline_text),
         {:ok, {default_fg, default_bg}} <- annotation_colors(Keyword.get(opts, :role), theme),
         fg when is_integer(fg) and fg in 0..0xFFFFFF <- Keyword.get(opts, :fg, default_fg),
         bg when is_integer(bg) and bg in 0..0xFFFFFF <- Keyword.get(opts, :bg, default_bg),
         group when is_atom(group) <- Keyword.get(opts, :group, :extension),
         priority when is_integer(priority) <- Keyword.get(opts, :priority, 0) do
      ann_opts = [kind: kind, fg: fg, bg: bg, group: group, priority: priority]
      {:ok, {:annotation, {line, text, ann_opts}}}
    else
      _invalid -> {:error, {:invalid_decoration, {:annotation, line, text, opts}}}
    end
  end

  defp compile_item({:row_background, line, role_or_rgb}, theme)
       when is_integer(line) and line >= 0 do
    case resolve_row_bg(role_or_rgb, theme) do
      {:ok, rgb} -> {:ok, {:row_background, line, rgb}}
      :error -> {:error, {:invalid_decoration, {:row_background, line, role_or_rgb}}}
    end
  end

  defp compile_item(other, _theme), do: {:error, {:invalid_decoration, other}}

  @spec require_keyword(list()) :: :ok | :error
  defp require_keyword(opts), do: if(Keyword.keyword?(opts), do: :ok, else: :error)

  @spec resolve_face(term(), Theme.t()) :: {:ok, Face.t()} | :error
  defp resolve_face(role, theme) when role in @roles, do: {:ok, role_face(role, theme)}

  defp resolve_face(style, _theme) when is_list(style) do
    if Keyword.keyword?(style) do
      attrs = Keyword.take(style, @face_fields)
      if valid_face_attrs?(attrs), do: {:ok, Face.new(attrs)}, else: :error
    else
      :error
    end
  end

  defp resolve_face(style, _theme) when is_map(style) and not is_struct(style) do
    attrs = style |> Map.take(@face_fields) |> Map.to_list()
    if valid_face_attrs?(attrs), do: {:ok, Face.new(attrs)}, else: :error
  end

  defp resolve_face(_other, _theme), do: :error

  @spec valid_face_attrs?(keyword()) :: boolean()
  defp valid_face_attrs?(attrs) do
    Enum.all?(attrs, fn
      {_field, nil} -> true
      {field, value} when field in @color_fields -> is_integer(value) and value in 0..0xFFFFFF
      {field, value} when field in @bool_fields -> is_boolean(value)
      {:underline_style, value} -> value in @underline_styles
      {:blend, value} -> is_integer(value) and value in 0..100
      _other -> false
    end)
  end

  @spec role_face(Decoration.role(), Theme.t()) :: Face.t()
  defp role_face(:diff_added, theme),
    do: Face.new(bg: Color.interpolate(theme.editor.bg, theme.git.added_fg, 0.15))

  defp role_face(:diff_added_word, theme),
    do: Face.new(bg: Color.interpolate(theme.editor.bg, theme.git.added_fg, 0.35))

  defp role_face(:diff_removed, theme),
    do: Face.new(bg: Color.interpolate(theme.editor.bg, theme.git.deleted_fg, 0.15))

  defp role_face(:diff_removed_word, theme),
    do: Face.new(bg: Color.interpolate(theme.editor.bg, theme.git.deleted_fg, 0.35))

  defp role_face(:fold, theme), do: Face.new(fg: theme.gutter.fg, italic: true)
  defp role_face(:muted, theme), do: Face.new(fg: theme.gutter.fg)
  defp role_face(:accent, theme), do: Face.new(fg: theme.gutter.info_fg)
  defp role_face(:warning, theme), do: Face.new(fg: theme.gutter.warning_fg)
  defp role_face(:error, theme), do: Face.new(fg: theme.gutter.error_fg)

  @spec resolve_row_bg(term(), Theme.t()) :: {:ok, non_neg_integer()} | :error
  defp resolve_row_bg(rgb, _theme) when is_integer(rgb) and rgb in 0..0xFFFFFF, do: {:ok, rgb}
  defp resolve_row_bg(role, theme) when role in @roles, do: {:ok, role_row_bg(role, theme)}
  defp resolve_row_bg(_other, _theme), do: :error

  @spec role_row_bg(Decoration.role(), Theme.t()) :: non_neg_integer()
  defp role_row_bg(:diff_added, theme),
    do: Color.interpolate(theme.editor.bg, theme.git.added_fg, 0.15)

  defp role_row_bg(:diff_added_word, theme),
    do: Color.interpolate(theme.editor.bg, theme.git.added_fg, 0.35)

  defp role_row_bg(:diff_removed, theme),
    do: Color.interpolate(theme.editor.bg, theme.git.deleted_fg, 0.15)

  defp role_row_bg(:diff_removed_word, theme),
    do: Color.interpolate(theme.editor.bg, theme.git.deleted_fg, 0.35)

  defp role_row_bg(:fold, theme), do: theme.editor.cursorline_bg || theme.editor.bg
  defp role_row_bg(:muted, theme), do: theme.editor.cursorline_bg || theme.editor.bg

  defp role_row_bg(:accent, theme),
    do: Color.interpolate(theme.editor.bg, theme.gutter.info_fg, 0.15)

  defp role_row_bg(:warning, theme),
    do: Color.interpolate(theme.editor.bg, theme.gutter.warning_fg, 0.15)

  defp role_row_bg(:error, theme),
    do: Color.interpolate(theme.editor.bg, theme.gutter.error_fg, 0.15)

  @spec annotation_colors(term(), Theme.t()) ::
          {:ok, {non_neg_integer(), non_neg_integer()}} | :error
  defp annotation_colors(nil, theme),
    do: {:ok, {theme.editor.fg, theme.editor.cursorline_bg || theme.editor.bg}}

  defp annotation_colors(:diff_added, theme),
    do: {:ok, {theme.git.added_fg, Color.interpolate(theme.editor.bg, theme.git.added_fg, 0.15)}}

  defp annotation_colors(:diff_added_word, theme),
    do: {:ok, {theme.git.added_fg, Color.interpolate(theme.editor.bg, theme.git.added_fg, 0.35)}}

  defp annotation_colors(:diff_removed, theme),
    do:
      {:ok,
       {theme.git.deleted_fg, Color.interpolate(theme.editor.bg, theme.git.deleted_fg, 0.15)}}

  defp annotation_colors(:diff_removed_word, theme),
    do:
      {:ok,
       {theme.git.deleted_fg, Color.interpolate(theme.editor.bg, theme.git.deleted_fg, 0.35)}}

  defp annotation_colors(:fold, theme),
    do: {:ok, {theme.gutter.fg, theme.editor.cursorline_bg || theme.editor.bg}}

  defp annotation_colors(:muted, theme),
    do: {:ok, {theme.gutter.fg, theme.editor.cursorline_bg || theme.editor.bg}}

  defp annotation_colors(:accent, theme),
    do:
      {:ok,
       {theme.gutter.info_fg, Color.interpolate(theme.editor.bg, theme.gutter.info_fg, 0.15)}}

  defp annotation_colors(:warning, theme),
    do:
      {:ok,
       {theme.gutter.warning_fg,
        Color.interpolate(theme.editor.bg, theme.gutter.warning_fg, 0.15)}}

  defp annotation_colors(:error, theme),
    do:
      {:ok,
       {theme.gutter.error_fg, Color.interpolate(theme.editor.bg, theme.gutter.error_fg, 0.15)}}

  defp annotation_colors(_other, _theme), do: :error
end
