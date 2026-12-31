defmodule MingaEditor.Agent.View.PromptRenderWindow do
  @moduledoc """
  Builds a `RenderWindow` from the agent prompt buffer state.

  Translates prompt buffer content, cursor position, vim mode, visual
  selection, and paste placeholder lines into the same `RenderWindow`
  struct used by the GUI window content pipeline (0x80 opcode). This
  lets the macOS Metal renderer draw the prompt with identical cursor
  shapes, selection overlays, and styled spans as regular editor buffers.

  Visual selections retain inclusive source-byte endpoints until projection.
  Their drawn end is advanced by one source grapheme before wrapping and clipping, so the published selection ends exclusively in display coordinates.

  The prompt uses a reserved window_id (65534) that the Swift renderer
  recognizes for special positioning (bottom of the agent chat panel).

  Called from the content stage when the GUI agent chat prompt is visible.
  """

  alias MingaEditor.Agent.UIState.Panel
  alias MingaAgent.FileMention
  alias MingaEditor.Agent.ViewContext
  alias MingaEditor.Agent.SlashCommand
  alias Minga.Diagnostics.Diagnostic
  alias Minga.RenderModel.Window, as: RenderWindow
  alias Minga.RenderModel.Window.DiagnosticRange
  alias Minga.RenderModel.Window.Gutter
  alias Minga.RenderModel.Window.GutterMetrics
  alias Minga.RenderModel.Window.HitRegion
  alias Minga.RenderModel.Window.IndentGuides
  alias Minga.RenderModel.Window.InlineObject
  alias Minga.RenderModel.Window.PaneGeometry
  alias Minga.RenderModel.Window.Row
  alias Minga.RenderModel.Window.Selection
  alias Minga.RenderModel.Window.Span
  alias Minga.RenderModel.Window.Viewport, as: RenderViewport
  alias MingaEditor.Agent.View.PromptProjection
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.RenderModel.Window.VisualRow
  alias MingaEditor.Renderer.TextPresentation
  alias MingaEditor.RenderModel.Window.SourceOffsetMap
  alias Minga.Core.Unicode
  alias MingaEditor.UI.Theme

  import Bitwise

  @span_attr_bold 1
  @span_attr_underline 4
  @resolved_mention_attrs @span_attr_bold ||| @span_attr_underline
  @resolved_mention_font_weight 5

  @typedoc "Agent view context."
  @type ctx :: ViewContext.t()
  @type projection :: PromptProjection.t()
  @type token_status :: :valid | :partial | :invalid | :unchecked
  @type token_range :: %{
          required(:start_col) => non_neg_integer(),
          required(:end_col) => non_neg_integer(),
          required(:status) => token_status(),
          optional(:fg) => non_neg_integer(),
          optional(:bg) => non_neg_integer(),
          optional(:attrs) => non_neg_integer(),
          optional(:font_weight) => non_neg_integer(),
          optional(:path) => String.t()
        }
  @type token_context :: %{
          required(:opts) => keyword(),
          required(:project_files) => MapSet.t(String.t()) | nil,
          required(:project_folders) => MapSet.t(String.t()) | nil,
          required(:project_root) => String.t() | nil,
          required(:resolved?) => boolean(),
          required(:mentions_by_line) => %{optional(non_neg_integer()) => [FileMention.mention()]},
          required(:completion) => map() | nil,
          optional(:mention_statuses) => %{optional(String.t()) => :valid | :invalid} | nil,
          optional(:object_colors) => Theme.fold_summary_colors()
        }

  @doc "Reserved window_id for the agent prompt RenderWindow."
  @spec prompt_window_id() :: pos_integer()
  def prompt_window_id, do: 65_534

  @doc """
  Builds a `RenderWindow` for the agent prompt buffer.

  Returns `nil` when the agent chat is not visible or the prompt buffer
  is not available.

  The `inner_width` parameter is the number of text columns available
  inside the prompt box (excluding borders and padding). The caller
  computes this from the chat panel width.
  """
  @spec build(ctx(), pos_integer(), RenderWindow.rect() | nil, keyword()) ::
          RenderWindow.t() | nil
  def build(ctx, inner_width, rect \\ nil, opts \\ [])

  def build(%ViewContext{} = ctx, inner_width, rect, opts) when inner_width > 0 do
    panel = ctx.ui_state.panel

    if is_pid(panel.prompt_buffer) do
      projection = project_prompt(ctx, panel, inner_width, opts)
      visible = PromptProjection.visible(projection)
      build_window(ctx, projection, visible, rect, opts)
    end
  end

  def build(_, _, _, _), do: nil

  @doc """
  Returns the prompt height in visual rows (excluding borders).

  This is the number of rows of text content the prompt displays,
  clamped to the canonical eight-row limit. Used by prompt layout helpers.
  """
  @spec visible_rows(Panel.t(), pos_integer()) :: pos_integer()
  def visible_rows(%Panel{prompt_buffer: nil}, _inner_width), do: 1

  def visible_rows(%Panel{} = panel, inner_width),
    do: PromptProjection.build(panel, inner_width).visible_rows

  @doc "Builds the visible window and its exact immutable source lease together."
  @spec build_presented(ctx(), pos_integer(), RenderWindow.rect() | nil, keyword()) ::
          {RenderWindow.t(), TextPresentation.t()} | nil
  def build_presented(%ViewContext{} = ctx, width, rect \\ nil, opts \\ []) do
    panel = ctx.ui_state.panel

    if is_pid(panel.prompt_buffer) do
      projection = project_prompt(ctx, panel, width, opts)
      visible = PromptProjection.visible(projection)
      model = build_window(ctx, projection, visible, rect, opts)

      entries =
        Enum.zip_with(model.rows, visible, fn row, source ->
          VisualRow.new(row, source.offset_map, source.start_col, source.end_col, 0)
        end)
        |> Enum.with_index()
        |> Enum.map(fn {entry, index} -> VisualRow.with_display_row(entry, index) end)
        |> List.to_tuple()

      identity =
        {:prompt, Keyword.get(opts, :submission_owner), projection.columns, projection.scroll,
         entries}

      id =
        Keyword.get_lazy(opts, :presentation_id, fn ->
          System.unique_integer([:positive, :monotonic])
        end)

      lease =
        TextPresentation.retain(
          Keyword.get(opts, :previous_presentation),
          prompt_window_id(),
          projection.buffer,
          projection.version,
          identity,
          {:windowed, entries},
          id,
          projection.sequence
        )

      accessibility_cursor_eligible =
        Keyword.get(
          opts,
          :accessibility_cursor_eligible,
          Keyword.get(opts, :cursor_eligible, true)
        )

      {%{
         model
         | text_presentation_id: lease.presentation_id,
           accessibility_generation: lease.presentation_id,
           accessibility_cursor:
             accessibility_cursor(accessibility_cursor_eligible, projection, entries),
           accessibility_selection_ranges: accessibility_selection(ctx, projection, entries)
       }, lease}
    end
  end

  # ── Private ─────────────────────────────────────────────────────────────

  @spec project_prompt(ctx(), Panel.t(), pos_integer(), keyword()) :: projection()
  defp project_prompt(ctx, panel, width, opts) do
    Keyword.get_lazy(opts, :projection, fn ->
      PromptProjection.build(panel, width, oracle: Capabilities.width_oracle(ctx.capabilities))
    end)
  end

  @spec build_window(
          ctx(),
          projection(),
          nonempty_list(PromptProjection.visual_row()),
          RenderWindow.rect() | nil,
          keyword()
        ) :: RenderWindow.t()
  defp build_window(ctx, projection, [first | _] = visible, rect, opts) do
    panel = ctx.ui_state.panel
    cursor = projection.cursor
    inner_width = projection.columns
    mode = ctx.editing.mode
    mode_state = ctx.editing.mode_state
    at = Theme.agent_theme(ctx.theme)
    total_visual = length(projection.rows)
    visible_count = projection.visible_rows
    scroll = projection.scroll
    {cursor_visual, cursor_visual_col} = PromptProjection.position(projection, cursor)

    token_context =
      opts
      |> token_context(projection.lines, panel.mention_completion)
      |> Map.put(:object_colors, Theme.fold_summary_colors(ctx.theme))

    # The typed text sits on the editor background, the one background inside the prompt's border (#4681).
    {visual_rows, diagnostic_ranges, mention_statuses} =
      build_visual_rows(visible, at, ctx.theme.editor.bg, token_context)

    # Cursor position relative to the visible window
    display_cursor_row = cursor_visual - scroll
    display_cursor_col = cursor_visual_col

    cursor_shape = cursor_shape_for_mode(mode)

    # Selection overlay
    selection = build_selection(mode, mode_state, cursor, projection)

    prompt_id = prompt_window_id()
    rect = rect || {0, 0, inner_width, visible_count}

    %RenderWindow{
      window_id: prompt_id,
      content_kind: :agent_prompt,
      accessibility_label: prompt_accessibility_label(mention_statuses),
      rect: rect,
      rows: visual_rows,
      cursor_row: max(display_cursor_row, 0),
      cursor_col: max(display_cursor_col, 0),
      cursor_shape: cursor_shape,
      cursor_visible:
        panel.input_focused and Keyword.get(opts, :cursor_eligible, true) and
          display_cursor_row >= 0 and display_cursor_row < visible_count,
      selection: selection,
      search_matches: [],
      diagnostic_ranges: diagnostic_ranges,
      document_highlights: [],
      annotations: [],
      gutter: prompt_gutter(prompt_id, rect, panel.input_focused),
      scroll_seq: panel.prompt_viewport.sequence,
      indent_guides: IndentGuides.empty(prompt_id),
      geometry: prompt_geometry(prompt_id, rect, projection, first, total_visual),
      content_epoch:
        prompt_content_epoch(
          prompt_id,
          rect,
          inner_width,
          visible_count,
          total_visual,
          Keyword.get(opts, :content_epoch, 0)
        ),
      full_refresh: Keyword.get(opts, :full_refresh, false)
    }
  end

  @spec prompt_content_epoch(
          pos_integer(),
          RenderWindow.rect(),
          pos_integer(),
          pos_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) :: non_neg_integer()
  defp prompt_content_epoch(
         window_id,
         rect,
         inner_width,
         visible_count,
         total_visual,
         reset_epoch
       ) do
    :erlang.phash2({window_id, rect, inner_width, visible_count, total_visual, reset_epoch})
  end

  @spec prompt_gutter(pos_integer(), RenderWindow.rect(), boolean()) :: Gutter.t()
  defp prompt_gutter(window_id, {row, col, width, height}, active?) do
    %Gutter{
      window_id: window_id,
      content_row: row,
      content_col: col,
      content_height: height,
      is_active: active?,
      content_width: width,
      cursor_line: 0,
      line_number_style: :none,
      line_number_width: 0,
      sign_col_width: 0,
      entries: []
    }
  end

  @spec prompt_geometry(
          pos_integer(),
          RenderWindow.rect(),
          projection(),
          PromptProjection.visual_row(),
          non_neg_integer()
        ) :: PaneGeometry.t()
  defp prompt_geometry(window_id, rect, projection, first, total_visual) do
    metrics = %GutterMetrics{line_number_width: 0, sign_col_width: 0}

    %PaneGeometry{
      window_id: window_id,
      total_rect: rect,
      content_rect: rect,
      text_rect: rect,
      gutter_rect: {elem(rect, 0), elem(rect, 1), 0, elem(rect, 3)},
      clip_rect: rect,
      viewport: %RenderViewport{
        top: first.logical_line,
        left: 0,
        rows: projection.visible_rows,
        cols: projection.columns,
        total_lines: length(projection.lines),
        visual_row_offset: first.visual_index,
        total_visual_rows: total_visual
      },
      gutter_metrics: metrics,
      hit_regions: [
        %HitRegion{kind: :text, rect: rect, window_id: window_id, target: %{window_id: window_id}}
      ]
    }
  end

  @spec build_visual_rows(
          [PromptProjection.visual_row()],
          Theme.Agent.t(),
          non_neg_integer(),
          token_context()
        ) :: {[Row.t()], [DiagnosticRange.t()], [{token_status(), String.t()}]}
  defp build_visual_rows(visible, at, editor_bg, ctx) do
    {rows, {_next_display_row, diagnostics, mention_statuses, _ctx}} =
      visible
      |> Enum.chunk_by(& &1.logical_line)
      |> Enum.flat_map_reduce({0, [], [], ctx}, fn [first | _] = group,
                                                   {display_row, diags, statuses, cur_ctx} ->
        # A continuation's source map still carries the whole logical line.
        {ranges, next_ctx} =
          if first.pill? do
            {[], cur_ctx}
          else
            {raw_ranges, updated_ctx} =
              token_ranges(first.offset_map.source_text, first.logical_line, cur_ctx)

            filtered =
              raw_ranges
              |> Enum.map(&composed_range(&1, first.objects))
              |> Enum.reject(&overlaps_object?(&1, first.objects))

            {filtered, updated_ctx}
          end

        line_statuses =
          for %{path: path, status: status} when is_binary(path) <- ranges,
              do: {status, path}

        # Inline objects (image markers, collapsed pastes, and locked file mentions) draw with the fold capsule tint.
        ranges =
          if first.objects == [],
            do: ranges,
            else: ranges ++ object_ranges(first.objects, next_ctx)

        Enum.map_reduce(
          group,
          {display_row, diags, Enum.reverse(line_statuses, statuses), next_ctx},
          fn visual_row, {row_idx, row_diags, acc_statuses, acc_ctx} ->
            {row, row_diagnostics} =
              build_visual_row(visual_row, row_idx, at, editor_bg, ranges)

            {row, {row_idx + 1, Enum.reverse(row_diagnostics, row_diags), acc_statuses, acc_ctx}}
          end
        )
      end)

    {rows, Enum.reverse(diagnostics), Enum.reverse(mention_statuses)}
  end

  @spec build_visual_row(
          PromptProjection.visual_row(),
          non_neg_integer(),
          Theme.Agent.t(),
          non_neg_integer(),
          [token_range()]
        ) :: {Row.t(), [DiagnosticRange.t()]}
  defp build_visual_row(vl, display_row, at, editor_bg, token_ranges) do
    logical_idx = vl.logical_line
    display_text = vl.text
    fg_color = rgb_to_int(at.text_fg)
    bg_color = rgb_to_int(editor_bg)
    text_width = Unicode.display_width(display_text)
    row_start = vl.start_col
    row_end = vl.end_col
    accent_color = rgb_to_int(at.input_border)

    span_ranges =
      clipped_token_ranges(token_ranges, :valid, row_start, row_end) ++
        clipped_token_ranges(token_ranges, :partial, row_start, row_end)

    partial_ranges = clipped_token_ranges(token_ranges, :partial, row_start, row_end)
    invalid_ranges = clipped_token_ranges(token_ranges, :invalid, row_start, row_end)

    spans = styled_spans(text_width, fg_color, bg_color, accent_color, span_ranges)

    diagnostic_ranges =
      diagnostic_ranges(display_row, partial_ranges, :info) ++
        diagnostic_ranges(display_row, invalid_ranges, :error)

    inline_objects = row_inline_objects(vl.objects, row_start, row_end)

    row = %Row{
      row_id: Row.stable_id(:normal, logical_idx, vl.visual_index),
      row_type: :normal,
      buf_line: logical_idx,
      visual_index: vl.visual_index,
      text: display_text,
      spans: spans,
      inline_objects: inline_objects,
      content_hash: Row.compute_hash(display_text, spans, inline_objects)
    }

    {row, diagnostic_ranges}
  end

  # A visual row carries its logical line's objects in line columns. A marker never wraps,
  # so each object lies wholly inside one row, whose columns start at 0.
  @spec row_inline_objects(
          [PromptProjection.inline_object()],
          non_neg_integer(),
          non_neg_integer()
        ) ::
          [InlineObject.t()]
  defp row_inline_objects(objects, row_start, row_end) do
    for object <- objects, object.start_col >= row_start, object.end_col <= row_end do
      %InlineObject{
        start_col: object.start_col - row_start,
        end_col: object.end_col - row_start,
        kind: object.kind,
        object_id: object.object_id,
        label: object.label,
        accessibility_label: object.accessibility_label
      }
    end
  end

  # Token ranges are found in the source line; a marker before them is drawn wider
  # than the one column it takes there.
  @spec composed_range(token_range(), [PromptProjection.inline_object()]) :: token_range()
  defp composed_range(range, []), do: range

  defp composed_range(range, objects) do
    shift = fn col ->
      objects
      |> Enum.filter(&(&1.source_col < col))
      |> Enum.reduce(col, fn object, shifted ->
        shifted + object.end_col - object.start_col - 1
      end)
    end

    %{range | start_col: shift.(range.start_col), end_col: shift.(range.end_col)}
  end

  @spec overlaps_object?(token_range(), [PromptProjection.inline_object()]) :: boolean()
  defp overlaps_object?(range, objects),
    do: Enum.any?(objects, &(range.start_col < &1.end_col and &1.start_col < range.end_col))

  @spec object_ranges([PromptProjection.inline_object()], token_context()) :: [token_range()]
  defp object_ranges(objects, %{object_colors: colors}) do
    Enum.map(objects, fn object ->
      %{
        start_col: object.start_col,
        end_col: object.end_col,
        status: :valid,
        fg: rgb_to_int(colors.capsule_fg),
        bg: rgb_to_int(colors.capsule_bg)
      }
    end)
  end

  @spec token_context(keyword(), [String.t()], map() | nil) :: token_context()
  defp token_context(opts, lines, completion) do
    %{
      opts: opts,
      project_root: nil,
      project_files: nil,
      project_folders: nil,
      mention_statuses: nil,
      resolved?: false,
      mentions_by_line: mentions_by_line(lines),
      completion: completion
    }
  end

  @spec mentions_by_line([String.t()]) :: %{
          optional(non_neg_integer()) => [FileMention.mention()]
        }
  defp mentions_by_line(lines) do
    full_text = Enum.join(lines, "\n")

    if :binary.match(full_text, "@") == :nomatch do
      %{}
    else
      line_starts =
        lines
        |> Enum.scan(0, fn line, acc -> acc + String.length(line) + 1 end)
        |> then(&[0 | Enum.drop(&1, -1)])
        |> Enum.with_index()

      full_text
      |> FileMention.extract_mentions(include_unclosed: true)
      |> Enum.reduce(%{}, fn mention, acc ->
        {line_idx, line_start} = line_for_col(line_starts, mention.start_col)

        local_mention = %{
          mention
          | start_col: mention.start_col - line_start,
            end_col: mention.end_col - line_start
        }

        Map.update(acc, line_idx, [local_mention], &[local_mention | &1])
      end)
      |> Map.new(fn {line_idx, list} -> {line_idx, Enum.reverse(list)} end)
    end
  end

  @spec line_for_col([{non_neg_integer(), non_neg_integer()}], non_neg_integer()) ::
          {non_neg_integer(), non_neg_integer()}
  defp line_for_col(line_starts, col) do
    line_starts
    |> Enum.take_while(fn {start_col, _idx} -> start_col <= col end)
    |> List.last()
    |> then(fn {start_col, idx} -> {idx, start_col} end)
  end

  @spec resolve_project_context(token_context()) :: token_context()
  defp resolve_project_context(%{resolved?: true} = ctx), do: ctx

  defp resolve_project_context(%{opts: opts} = ctx) do
    case Keyword.fetch(opts, :mention_statuses) do
      {:ok, statuses} when is_map(statuses) ->
        %{ctx | mention_statuses: statuses, resolved?: true}

      _missing_or_nil ->
        resolve_project_files_context(ctx, opts)
    end
  end

  @spec resolve_project_files_context(token_context(), keyword()) :: token_context()
  defp resolve_project_files_context(ctx, opts) do
    project_root = Keyword.get(opts, :project_root)

    {project_files, project_folders} =
      case Keyword.fetch(opts, :project_files) do
        {:ok, nil} ->
          {nil, nil}

        {:ok, files} ->
          normalized = normalize_file_set(files)
          folders = precomputed_or_derived_folders(opts, normalized)
          {normalized, folders}

        :error ->
          {nil, nil}
      end

    %{
      ctx
      | project_root: project_root,
        project_files: project_files,
        project_folders: project_folders,
        resolved?: true
    }
  end

  @spec normalize_file_set(Enumerable.t()) :: MapSet.t(String.t())
  defp normalize_file_set(%MapSet{} = files), do: files
  defp normalize_file_set(files), do: MapSet.new(files, &normalize_project_file/1)

  @spec precomputed_or_derived_folders(keyword(), MapSet.t(String.t())) :: MapSet.t(String.t())
  defp precomputed_or_derived_folders(opts, normalized) do
    case Keyword.fetch(opts, :project_folders) do
      {:ok, %MapSet{} = folders} -> folders
      _other -> normalized |> Enum.flat_map(&ancestor_folders/1) |> MapSet.new()
    end
  end

  @spec ancestor_folders(String.t()) :: [String.t()]
  defp ancestor_folders(path) do
    path
    |> Path.split()
    |> Enum.drop(-1)
    |> Enum.scan(&Path.join(&2, &1))
    |> Enum.map(&(&1 <> "/"))
  end

  @spec token_ranges(String.t(), non_neg_integer(), token_context()) ::
          {[token_range()], token_context()}
  defp token_ranges(line_text, logical_idx, ctx) do
    slash = slash_token_ranges(line_text, logical_idx)
    {mentions, next_ctx} = mention_token_ranges(line_text, logical_idx, ctx)
    {slash ++ mentions, next_ctx}
  end

  @spec slash_token_ranges(String.t(), non_neg_integer()) :: [token_range()]
  defp slash_token_ranges("/" <> _ = line_text, 0) do
    token_length = leading_token_length(line_text)
    token = String.slice(line_text, 0, token_length)
    [%{start_col: 0, end_col: Unicode.display_width(token), status: slash_token_status(token)}]
  end

  defp slash_token_ranges(_line_text, _logical_idx), do: []

  @spec slash_token_status(String.t()) :: token_status()
  defp slash_token_status(token) do
    if SlashCommand.known_command?(token) or SlashCommand.completions(token) != [] or
         SlashCommand.skill_argument_input?(String.trim_leading(token, "/")) do
      :valid
    else
      :invalid
    end
  end

  @spec leading_token_length(String.t()) :: non_neg_integer()
  defp leading_token_length(text) do
    text
    |> String.graphemes()
    |> Enum.take_while(&(&1 not in [" ", "\t", "\n"]))
    |> Enum.count()
  end

  @spec mention_token_ranges(String.t(), non_neg_integer(), token_context()) ::
          {[token_range()], token_context()}
  defp mention_token_ranges(line_text, logical_idx, ctx) do
    case Map.get(ctx.mentions_by_line, logical_idx, []) do
      [] -> {[], ctx}
      mentions -> extract_mention_ranges(line_text, logical_idx, mentions, ctx)
    end
  end

  @spec extract_mention_ranges(
          String.t(),
          non_neg_integer(),
          [FileMention.mention()],
          token_context()
        ) :: {[token_range()], token_context()}
  defp extract_mention_ranges(line_text, logical_idx, mentions, ctx) do
    resolved = resolve_project_context(ctx)

    ranges =
      Enum.map(mentions, fn %{path: path, start_col: start_col, end_col: end_col} ->
        status = mention_token_status(path, logical_idx, start_col, resolved)

        base = %{
          start_col: token_display_col(line_text, start_col),
          end_col: token_display_col(line_text, end_col),
          status: status,
          path: path
        }

        if status == :valid do
          Map.merge(base, %{
            attrs: @resolved_mention_attrs,
            font_weight: @resolved_mention_font_weight
          })
        else
          base
        end
      end)

    {ranges, resolved}
  end

  @spec token_display_col(String.t(), non_neg_integer()) :: non_neg_integer()
  defp token_display_col(text, graphemes) do
    text
    |> String.graphemes()
    |> Enum.take(graphemes)
    |> Enum.reduce(0, fn
      "\t", col -> col + 2 - rem(col, 2)
      grapheme, col -> col + Unicode.grapheme_width(grapheme)
    end)
  end

  @spec mention_token_status(String.t(), non_neg_integer(), non_neg_integer(), token_context()) ::
          token_status()
  defp mention_token_status(path, logical_idx, start_col, ctx) do
    case catalog_entry_status(path, ctx) do
      :valid ->
        :valid

      other ->
        if partial_completion_match?(ctx.completion, logical_idx, start_col),
          do: :partial,
          else: other
    end
  end

  @spec catalog_entry_status(String.t(), token_context()) :: :valid | :invalid | :unchecked
  defp catalog_entry_status(path, %{mention_statuses: statuses}) when is_map(statuses) do
    case Map.fetch(statuses, normalize_project_file(path)) do
      {:ok, :valid} -> :valid
      {:ok, :invalid} -> :invalid
      :error -> :unchecked
    end
  end

  defp catalog_entry_status(_path, %{project_files: nil}), do: :unchecked

  defp catalog_entry_status(path, %{project_files: files, project_folders: folders}) do
    normalized = normalize_project_file(path)
    folder = String.trim_trailing(normalized, "/") <> "/"

    if MapSet.member?(files, normalized) or MapSet.member?(folders, folder),
      do: :valid,
      else: :invalid
  end

  @spec partial_completion_match?(map() | nil, non_neg_integer(), non_neg_integer()) :: boolean()
  defp partial_completion_match?(
         %{anchor_line: line, anchor_col: col, candidates: [_ | _]} = comp,
         line,
         col
       ) do
    not Map.has_key?(comp, :slash_candidates)
  end

  defp partial_completion_match?(_comp, _line, _col), do: false

  @spec prompt_accessibility_label([{token_status(), String.t()}]) :: String.t()
  defp prompt_accessibility_label(statuses) do
    reported = Enum.reject(statuses, fn {status, _path} -> status == :unchecked end)

    case reported do
      [] -> "Agent prompt"
      list -> "Agent prompt, " <> Enum.map_join(list, ", ", &format_mention_status/1)
    end
  end

  @spec format_mention_status({token_status(), String.t()}) :: String.t()
  defp format_mention_status({:valid, path}), do: "@#{path} will attach"
  defp format_mention_status({:partial, path}), do: "@#{path} choosing file"
  defp format_mention_status({:invalid, path}), do: "@#{path} not in catalog, checked on send"

  @spec clipped_token_ranges(
          [token_range()],
          token_status(),
          non_neg_integer(),
          non_neg_integer()
        ) ::
          [token_range()]
  defp clipped_token_ranges(token_ranges, status, row_start, row_end) do
    token_ranges
    |> Enum.filter(&(&1.status == status))
    |> Enum.flat_map(&clip_token_range(&1, row_start, row_end))
  end

  @spec clip_token_range(token_range(), non_neg_integer(), non_neg_integer()) :: [token_range()]
  defp clip_token_range(range, row_start, row_end) do
    start_col = max(range.start_col, row_start)
    end_col = min(range.end_col, row_end)

    if end_col > start_col do
      [%{range | start_col: start_col - row_start, end_col: end_col - row_start}]
    else
      []
    end
  end

  @spec styled_spans(
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          [token_range()]
        ) :: [Span.t()]
  defp styled_spans(0, _fg_color, _bg_color, _accent_color, _valid_ranges), do: []

  defp styled_spans(text_width, fg_color, bg_color, accent_color, valid_ranges) do
    valid_ranges
    |> Enum.sort_by(& &1.start_col)
    |> build_styled_spans(0, text_width, fg_color, bg_color, accent_color, [])
  end

  @spec build_styled_spans(
          [token_range()],
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          [Span.t()]
        ) :: [Span.t()]
  defp build_styled_spans([], cursor, text_width, fg_color, bg_color, _accent_color, acc) do
    acc = maybe_add_span(acc, cursor, text_width, fg_color, bg_color)
    Enum.reverse(acc)
  end

  defp build_styled_spans(
         [%{start_col: start_col, end_col: end_col} = range | rest],
         cursor,
         text_width,
         fg_color,
         bg_color,
         accent_color,
         acc
       ) do
    acc = maybe_add_span(acc, cursor, start_col, fg_color, bg_color)

    acc =
      maybe_add_span(
        acc,
        start_col,
        end_col,
        Map.get(range, :fg, accent_color),
        Map.get(range, :bg, bg_color),
        Map.get(range, :attrs, 0),
        Map.get(range, :font_weight, 0)
      )

    build_styled_spans(rest, end_col, text_width, fg_color, bg_color, accent_color, acc)
  end

  @spec maybe_add_span(
          [Span.t()],
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) ::
          [Span.t()]
  defp maybe_add_span(acc, start_col, end_col, fg_color, bg_color, attrs \\ 0, font_weight \\ 0)

  defp maybe_add_span(acc, start_col, end_col, fg_color, bg_color, attrs, font_weight)
       when end_col > start_col do
    [
      %Span{
        start_col: start_col,
        end_col: end_col,
        fg: fg_color,
        bg: bg_color,
        attrs: attrs,
        font_weight: font_weight,
        font_id: 0
      }
      | acc
    ]
  end

  defp maybe_add_span(acc, _start_col, _end_col, _fg_color, _bg_color, _attrs, _font_weight),
    do: acc

  @spec diagnostic_ranges(non_neg_integer(), [token_range()], Diagnostic.severity()) ::
          [DiagnosticRange.t()]
  defp diagnostic_ranges(display_row, ranges, severity) do
    Enum.map(ranges, fn %{start_col: start_col, end_col: end_col} ->
      %DiagnosticRange{
        start_row: display_row,
        start_col: start_col,
        end_row: display_row,
        end_col: end_col,
        severity: severity
      }
    end)
  end

  @spec normalize_project_file(String.t()) :: String.t()
  defp normalize_project_file("./" <> path), do: normalize_project_file(path)
  defp normalize_project_file(path), do: path

  @spec accessibility_cursor(boolean(), projection(), tuple()) ::
          {non_neg_integer(), non_neg_integer()} | nil
  defp accessibility_cursor(false, _projection, _entries), do: nil

  defp accessibility_cursor(true, projection, entries) do
    {cursor_visual, _cursor_col} = PromptProjection.position(projection, projection.cursor)
    display_cursor_row = cursor_visual - projection.scroll

    if display_cursor_row >= 0 and display_cursor_row < tuple_size(entries) do
      entry = elem(entries, display_cursor_row)
      {_line, byte} = projection.cursor
      byte = PromptProjection.snap_paste_byte(entry.source_offset_map.source_text, byte)
      {entry.display_row, accessibility_offset(entry, byte, :start)}
    else
      nil
    end
  end

  @spec accessibility_selection(ctx(), projection(), tuple()) ::
          [{non_neg_integer(), non_neg_integer(), non_neg_integer()}]
  defp accessibility_selection(
         %{editing: %{mode: :visual, mode_state: state}},
         projection,
         entries
       ) do
    case Map.get(state, :visual_anchor, Map.get(state, :visual_start)) do
      {line, byte} = anchor when is_integer(line) and is_integer(byte) ->
        {from, to} =
          if anchor <= projection.cursor,
            do: {anchor, projection.cursor},
            else: {projection.cursor, anchor}

        linewise? = Map.get(state, :visual_type) == :line
        {from, end_exclusive} = selection_source_bounds(from, to, projection.lines, linewise?)

        entries
        |> Tuple.to_list()
        |> Enum.filter(&(&1.buf_line >= elem(from, 0) and &1.buf_line <= elem(to, 0)))
        |> Enum.flat_map(&accessibility_selection_range(&1, from, to, end_exclusive, linewise?))

      _not_a_source_selection ->
        []
    end
  end

  defp accessibility_selection(_ctx, _projection, _entries), do: []

  @spec accessibility_selection_range(
          VisualRow.t(),
          PromptProjection.position(),
          PromptProjection.position(),
          non_neg_integer(),
          boolean()
        ) :: [{non_neg_integer(), non_neg_integer(), non_neg_integer()}]
  defp accessibility_selection_range(entry, _from, _to, _end_exclusive, true),
    do: [{entry.display_row, 0, row_utf16_length(entry)}]

  defp accessibility_selection_range(
         entry,
         {start_line, start_byte},
         {end_line, _end_byte},
         end_exclusive,
         false
       ) do
    start_byte = if entry.buf_line == start_line, do: start_byte, else: entry.source_start_byte
    end_byte = if entry.buf_line == end_line, do: end_exclusive, else: entry.source_end_byte
    selected_start = max(start_byte, entry.source_start_byte)
    selected_end = min(end_byte, entry.source_end_byte)

    if selected_end > selected_start do
      start_utf16 = accessibility_offset(entry, selected_start, :start)
      end_utf16 = accessibility_offset(entry, selected_end, :end)
      if end_utf16 > start_utf16, do: [{entry.display_row, start_utf16, end_utf16}], else: []
    else
      []
    end
  end

  @spec accessibility_offset(VisualRow.t(), non_neg_integer(), SourceOffsetMap.affinity()) ::
          non_neg_integer()
  defp accessibility_offset(entry, byte, affinity) do
    entry.source_offset_map
    |> SourceOffsetMap.source_to_composed_utf16(byte, affinity)
    |> Kernel.-(entry.composed_start_utf16)
    |> Kernel.+(entry.indent_width)
    |> max(0)
    |> min(row_utf16_length(entry))
  end

  @spec row_utf16_length(VisualRow.t()) :: non_neg_integer()
  defp row_utf16_length(entry),
    do: entry.indent_width + entry.composed_end_utf16 - entry.composed_start_utf16

  @spec build_selection(atom(), term(), PromptProjection.position(), projection()) ::
          Selection.t() | nil
  defp build_selection(:visual, mode_state, cursor, projection) do
    visual_start = Map.get(mode_state, :visual_anchor, Map.get(mode_state, :visual_start))
    linewise? = Map.get(mode_state, :visual_type) == :line

    case visual_start do
      {line, byte} = anchor when is_integer(line) and is_integer(byte) ->
        {from, to} = if anchor <= cursor, do: {anchor, cursor}, else: {cursor, anchor}

        {from, to} =
          if linewise? do
            {{elem(from, 0), 0}, {elem(to, 0), byte_size(Enum.at(projection.lines, elem(to, 0)))}}
          else
            {snapped_from, end_exclusive} =
              selection_source_bounds(from, to, projection.lines, false)

            {snapped_from, {elem(to, 0), end_exclusive}}
          end

        {from_row, from_col} = PromptProjection.position(projection, from)
        {to_row, to_col} = PromptProjection.position(projection, to)
        top = projection.scroll
        bottom = top + projection.visible_rows - 1

        if to_row >= top and from_row <= bottom do
          %Selection{
            type: if(linewise?, do: :line, else: :char),
            start_row: max(from_row - top, 0),
            start_col: if(from_row < top, do: 0, else: from_col),
            end_row: min(to_row, bottom) - top,
            end_col: if(to_row > bottom, do: projection.columns, else: to_col)
          }
        end

      _ ->
        nil
    end
  end

  defp build_selection(_, _, _, _), do: nil

  # Snap character Visual bounds touching a collapsed paste so the highlight matches Visual commands.
  @spec selection_source_bounds(
          PromptProjection.position(),
          PromptProjection.position(),
          [String.t()],
          boolean()
        ) :: {PromptProjection.position(), non_neg_integer()}
  defp selection_source_bounds(from, {to_line, to_byte}, lines, true) do
    {from, Unicode.next_grapheme_byte_offset(Enum.at(lines, to_line, ""), to_byte)}
  end

  defp selection_source_bounds(from, to, lines, false) do
    {snapped_from, {to_line, snapped_to_byte}} =
      PromptProjection.characterwise_selection_bounds(lines, from, to)

    end_exclusive =
      Unicode.next_grapheme_byte_offset(Enum.at(lines, to_line, ""), snapped_to_byte)

    {snapped_from, end_exclusive}
  end

  @spec cursor_shape_for_mode(atom()) :: RenderWindow.cursor_shape()
  defp cursor_shape_for_mode(:insert), do: :beam
  defp cursor_shape_for_mode(:normal), do: :block
  defp cursor_shape_for_mode(:visual), do: :block
  defp cursor_shape_for_mode(:operator_pending), do: :underline
  defp cursor_shape_for_mode(_), do: :block

  # Convert a theme color integer to a 24-bit RGB integer.
  @spec rgb_to_int(non_neg_integer()) :: non_neg_integer()
  defp rgb_to_int(color), do: color
end
