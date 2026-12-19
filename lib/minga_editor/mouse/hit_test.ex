defmodule MingaEditor.Mouse.HitTest do
  @moduledoc "Resolves mouse screen coordinates to editor targets."

  alias Minga.Buffer
  alias Minga.Buffer.RenderSnapshot
  alias Minga.Core.Decorations
  alias Minga.Core.Unicode
  alias MingaEditor.BufferDecorations
  alias MingaEditor.DisplayMap
  alias MingaEditor.FoldMap
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.HighlightSync
  alias MingaEditor.Layout
  alias MingaEditor.Mouse.Target.Buffer, as: BufferTarget
  alias MingaEditor.RenderModel.Window.Builder, as: WindowModelBuilder
  alias MingaEditor.RenderModel.Window.RowLayout
  alias MingaEditor.RenderModel.Window.SourceOffsetMap
  alias MingaEditor.Renderer.Composition
  alias MingaEditor.Renderer.Context
  alias MingaEditor.Renderer.Gutter
  alias MingaEditor.Renderer.MixedLayout
  alias MingaEditor.Renderer.WrapLayout
  alias MingaEditor.Shell.Traditional.InFileReview
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.Viewport
  alias MingaEditor.Window
  alias MingaEditor.WindowTree

  @type state :: EditorState.t()
  @type target :: {:buffer, BufferTarget.t()} | {:command, term()} | :block_noop | :miss
  @type position_result ::
          {:position, BufferTarget.position()} | {:command, term()} | :block_noop | :miss
  @type click_target ::
          target()
          | {:window_fold, Window.id(), non_neg_integer()}
          | {:decoration_fold, pid(), reference()}
  @typep fold_position :: {:window_fold, non_neg_integer()} | {:decoration_fold, reference()}
  @typep row_result :: position_result() | fold_position()

  @spec resolve_buffer(state(), integer(), integer()) :: target()
  def resolve_buffer(state, row, col), do: resolve(state, row, col, :buffer)

  @doc "Resolves a raw text hover without projecting gutter cells onto the first text column."
  @spec resolve_text(state(), integer(), integer()) :: target()
  def resolve_text(state, row, col), do: resolve(state, row, col, :text)

  @doc "Resolves a plain press, including fold indicators in the fold gutter."
  @spec resolve_click(state(), integer(), integer()) :: click_target()
  def resolve_click(state, row, col), do: resolve(state, row, col, :click)

  defp resolve(_state, row, col, _mode) when row < 0 or col < 0, do: :miss

  defp resolve(state, row, col, mode) do
    with %{id: id, window: window, buffer: buffer, content: content} <-
           window_context_at(state, row, col),
         false <- InFileReview.rejecting_buffer?(state, buffer),
         {content_row, content_col, content_width, content_height} = content,
         snapshot = Buffer.render_snapshot(buffer, 0, 0),
         total_lines = snapshot.line_count,
         gutter_width = buffer_gutter_width(buffer, total_lines),
         local_col when mode != :text or local_col >= 0 <- col - content_col - gutter_width,
         {cursor_line, _cursor_col} = window.cursor,
         top = scroll_top(window, content_height, content_width, cursor_line, buffer),
         local_row = row - content_row,
         local_col = max(local_col, 0),
         fold_gutter? =
           mode == :click and not Capabilities.semantic_ui?(state.frontend.capabilities) and
             col == content_col + Gutter.fold_column_offset(gutter_width),
         position_result <-
           position_for_target(
             state,
             buffer,
             window,
             {local_row, local_col},
             top,
             {content_height, content_width, total_lines},
             fold_gutter?,
             snapshot
           ) do
      target_from_position_result(
        position_result,
        id,
        {buffer, {snapshot.file_path, snapshot.version, snapshot.change_sequence}},
        local_row,
        local_col,
        window
      )
    else
      _ -> :miss
    end
  catch
    :exit, _ -> :miss
  end

  @spec target_from_position_result(
          row_result(),
          term(),
          {pid(), Minga.Buffer.TextSnapshot.identity()},
          non_neg_integer(),
          non_neg_integer(),
          Window.t()
        ) :: click_target()
  defp target_from_position_result(
         {:position, {line, target_col}},
         id,
         {buffer, snapshot},
         local_row,
         local_col,
         window
       ) do
    {:buffer,
     BufferTarget.new(%{
       window_id: id,
       buffer: buffer,
       snapshot: snapshot,
       line: line,
       col: target_col,
       local_row: local_row,
       local_col: local_col,
       viewport: window.viewport
     })}
  end

  defp target_from_position_result({:window_fold, line}, id, _buffer, _row, _col, _window),
    do: {:window_fold, id, line}

  defp target_from_position_result(
         {:decoration_fold, id},
         _win_id,
         {buffer, _},
         _row,
         _col,
         _window
       ),
       do: {:decoration_fold, buffer, id}

  defp target_from_position_result(
         {:command, command},
         _id,
         _buffer,
         _local_row,
         _local_col,
         _window
       ),
       do: {:command, command}

  defp target_from_position_result(:block_noop, _id, _buffer, _local_row, _local_col, _window),
    do: :block_noop

  defp target_from_position_result(:miss, _id, _buffer, _local_row, _local_col, _window),
    do: :miss

  @spec position(
          state() | nil,
          pid(),
          Window.t() | nil,
          integer(),
          non_neg_integer(),
          non_neg_integer(),
          {pos_integer(), pos_integer(), non_neg_integer()}
        ) :: position_result()
  def position(
        _state,
        _buf,
        _window,
        local_row,
        _visible_col,
        _scroll_top,
        {win_h, _content_w, _total_lines}
      )
      when local_row < 0 or local_row >= win_h,
      do: :miss

  def position(state, buf, window, local_row, visible_col, scroll_top, dimensions) do
    snapshot = Buffer.render_snapshot(buf, 0, 0)

    position_for_target(
      state,
      buf,
      window,
      {local_row, visible_col},
      scroll_top,
      dimensions,
      false,
      snapshot
    )
  end

  defp position_for_target(
         state,
         buf,
         window,
         {local_row, visible_col},
         scroll_top,
         {win_h, content_w, total_lines},
         fold_gutter?,
         snapshot
       ) do
    {decs, _, _} = presentation = grid_presentation(state, buf, window, snapshot)
    fold_map = if window, do: window.fold_map, else: FoldMap.new()
    display_col = visible_col + viewport_left(window)

    first_line = display_map_scroll_top(fold_map, scroll_top)

    text_width =
      Layout.text_width(state, window, content_w, buffer_gutter_width(buf, total_lines))

    params = %{
      local_row: local_row,
      win_h: win_h,
      scroll_top: scroll_top,
      display_col: display_col,
      text_width: text_width,
      total_lines: total_lines,
      presentation: presentation,
      fold_gutter?: fold_gutter?,
      fold_ranges: available_fold_ranges(state, window, fold_gutter?)
    }

    cond do
      window == nil or not DisplayMap.required?(fold_map, decs) ->
        display_map_or_direct_position(
          state,
          buf,
          window,
          {decs, first_line, visible_col},
          params
        )

      snapshot.options.wrap ->
        mixed_position(state, buf, window, visible_col, params)

      Decorations.has_block_decorations?(decs) ->
        viewport = Viewport.fit_content(window.viewport, content_w, win_h)

        viewport =
          if viewport.top == scroll_top,
            do: viewport,
            else: Viewport.put_top(viewport, scroll_top)

        {entries, _viewport} =
          DisplayMap.unwrapped_page({fold_map, decs}, viewport, {total_lines, text_width}, nil)

        entries |> Enum.at(local_row) |> entry_position(buf, visible_col, params)

      true ->
        row_layout_position(buf, window, decs, visible_col, params)
    end
  catch
    :exit, _ -> :miss
  end

  # The display map of the rows below the top line's first row, or no map for a pane with one row per line.
  @spec display_map_or_direct_position(
          state() | nil,
          pid(),
          Window.t() | nil,
          {Decorations.t(), non_neg_integer(), non_neg_integer()},
          position_params()
        ) :: row_result()
  defp display_map_or_direct_position(state, buf, window, {decs, first_line, visible_col}, params) do
    fold_map = if window, do: window.fold_map, else: FoldMap.new()

    case DisplayMap.compute(
           fold_map,
           decs,
           first_line,
           params.win_h,
           params.total_lines,
           params.text_width
         ) do
      nil ->
        direct_or_wrapped_position(state, buf, window, params)

      %DisplayMap{entries: entries} ->
        entries
        |> Enum.at(params.local_row)
        |> entry_position(buf, visible_col, params)
    end
  end

  # An unwrapped pane with closed folds or virtual lines and no block decoration. Its top can rest on any row of a
  # line's display group, so the row is found in the same row layout the scroll stage anchors the top with, from
  # the top's rank rather than from the first row of the top line's group.
  @spec row_layout_position(
          pid(),
          Window.t(),
          Decorations.t(),
          non_neg_integer(),
          position_params()
        ) ::
          row_result()
  defp row_layout_position(buf, window, decs, visible_col, params) do
    layout = RowLayout.new(window.fold_map, decs, params.total_lines)
    viewport = window.viewport
    last = max(RowLayout.total_rows(layout) - 1, 0)
    rank = min(RowLayout.top_rank(layout, viewport, window.fold_map), last) + params.local_row

    layout
    |> RowLayout.row_at(rank)
    |> layout_entry(layout, decs)
    |> entry_position(buf, visible_col, params)
  end

  # The display map entry a row layout's row stands for, so both layouts resolve a row the same way.
  @spec layout_entry(
          {non_neg_integer(), RowLayout.group_row()} | nil,
          RowLayout.t(),
          Decorations.t()
        ) :: DisplayMap.entry() | :virtual_row | nil
  defp layout_entry(nil, _layout, _decs), do: nil
  defp layout_entry({_line, {:above, _row}}, _layout, _decs), do: :virtual_row
  defp layout_entry({_line, {:below, _row}}, _layout, _decs), do: :virtual_row

  defp layout_entry({line, :source_head}, layout, decs) do
    case RowLayout.wire_group(layout, line) do
      {_leading, :line, _below, _next} ->
        {line, :normal}

      {_leading, {:window_fold, hidden}, _below, _next} ->
        {line, {:fold_start, hidden}}

      # `DisplayMap.closed_folds/2` keeps the first closed decoration fold that starts on a line.
      {_leading, {:decoration_fold, _hidden}, _below, _next} ->
        region =
          Enum.find(Decorations.closed_fold_regions(decs), &(&1.start_line == line))

        {line, {:decoration_fold, region}}
    end
  end

  @spec entry_position(
          DisplayMap.entry() | :virtual_row | nil,
          pid(),
          non_neg_integer(),
          position_params()
        ) :: row_result()
  defp entry_position(:virtual_row, _buf, _visible_col, _params), do: :miss

  defp entry_position(entry, buf, visible_col, params) do
    fold_position(entry, params) ||
      display_map_position(entry, buf, visible_col, params)
  end

  @spec viewport_left(Window.t() | nil) :: non_neg_integer()
  defp viewport_left(%Window{viewport: viewport}), do: viewport.left
  defp viewport_left(nil), do: 0

  @typep presentation :: {Decorations.t(), non_neg_integer(), map()}

  @spec grid_presentation(state() | nil, pid(), Window.t() | nil, RenderSnapshot.t()) ::
          presentation()
  defp grid_presentation(nil, _buffer, _window, snapshot),
    do: {snapshot.decorations, elem(snapshot.cursor, 0), snapshot.options}

  defp grid_presentation(state, buffer, nil, snapshot) do
    {BufferDecorations.compose(state, buffer, snapshot.decorations), elem(snapshot.cursor, 0),
     snapshot.options}
  end

  defp grid_presentation(state, buffer, window, snapshot) do
    cursor =
      case state do
        %{workspace: %{windows: %{active: id}, buffers: %{active: ^buffer}}}
        when id == window.id ->
          snapshot.cursor

        _other ->
          window.cursor
      end

    {BufferDecorations.compose_window(state, window, snapshot), elem(cursor, 0), snapshot.options}
  end

  @spec scroll_top(Window.t() | nil, pos_integer(), pos_integer(), non_neg_integer(), pid()) ::
          non_neg_integer()
  def scroll_top(%Window{viewport: viewport}, _height, _width, _cursor_line, _buffer),
    do: viewport.top

  def scroll_top(nil, content_height, content_width, cursor_line, buffer) do
    viewport =
      Viewport.new(content_height, content_width, 0)
      |> Viewport.scroll_to_cursor({cursor_line, 0}, buffer)

    # Clamp to EOF so a click near the last line doesn't resolve through an
    # overscrolled top. Tolerate a dead buffer (same as Viewport.scroll_to_cursor/3's
    # internal scroll_margin lookup).
    case safe_line_count(buffer) do
      nil -> viewport.top
      total_lines -> Viewport.clamp_top_to_eof(viewport, total_lines).top
    end
  end

  @spec safe_line_count(pid()) :: pos_integer() | nil
  defp safe_line_count(buffer) do
    Buffer.line_count(buffer)
  catch
    :exit, _ -> nil
  end

  @spec buffer_gutter_width(pid() | nil, non_neg_integer()) :: non_neg_integer()
  def buffer_gutter_width(buffer, total_lines) do
    line_number_style = if buffer, do: Buffer.get_option(buffer, :line_numbers), else: :none

    Gutter.total_width(
      if line_number_style == :none, do: 0, else: Viewport.gutter_width(total_lines)
    )
  end

  @doc "Resolves an unwrapped display column to a selectable source byte on that line."
  @spec source_byte_at_display_col(
          state(),
          pid(),
          Window.t(),
          non_neg_integer(),
          non_neg_integer()
        ) ::
          non_neg_integer()
  def source_byte_at_display_col(state, buffer, window, line, col) do
    snapshot = Buffer.render_snapshot(buffer, 0, 0)

    source_byte_at_display_col(
      buffer,
      line,
      col,
      grid_presentation(state, buffer, window, snapshot)
    )
  end

  @spec source_byte_at_display_col(pid(), non_neg_integer(), non_neg_integer(), presentation()) ::
          non_neg_integer()
  defp source_byte_at_display_col(buffer, line, display_col, {decorations, cursor_line, options}) do
    case Buffer.lines(buffer, line, 1) do
      [text] when byte_size(text) > 0 ->
        decorations =
          if line == cursor_line and Decorations.has_conceal_ranges?(decorations),
            do: Decorations.without_conceals(decorations),
            else: decorations

        byte = hit_source_byte(line, display_col, text, decorations, options)

        if byte == byte_size(text), do: Unicode.last_grapheme_byte_offset(text), else: byte

      _ ->
        0
    end
  end

  @spec hit_source_byte(non_neg_integer(), non_neg_integer(), String.t(), Decorations.t(), map()) ::
          non_neg_integer()
  defp hit_source_byte(line, col, text, decorations, options) do
    if :binary.match(text, "\t") == :nomatch and
         Decorations.inline_virtual_texts_for_line(decorations, line) == [] and
         Decorations.conceals_for_line(decorations, line) == [] do
      Unicode.display_col_to_byte(text, col)
    else
      tab_width = Map.fetch!(options, :tab_width)

      composed =
        Composition.compose_text(text, line, decorations, tab_width, options.show_invisible)

      map = SourceOffsetMap.new(text, composed, decorations, line, tab_width: tab_width)
      SourceOffsetMap.source_byte_at_display_col(map, composed, col)
    end
  end

  defp window_context_at(state, row, col) do
    layout = Layout.get(state)

    if MingaEditor.Session.State.split?(state.workspace) do
      with {:ok, id, _rect} <-
             WindowTree.window_at(
               MingaEditor.State.Windows.visible_tree(state.workspace.windows),
               layout.editor_area,
               row,
               col
             ) do
        context_from_window(state, layout, id, row, col)
      end
    else
      context_from_window(state, layout, state.workspace.windows.active, row, col)
    end
  end

  defp context_from_window(state, layout, id, row, col) do
    with %{content: {r, c, w, h} = content}
         when row >= r and row < r + h and col >= c and col < c + w <-
           Map.get(layout.window_layouts, id),
         %Window{content: {:buffer, buffer}} = window when is_pid(buffer) <-
           Map.get(state.workspace.windows.map, id) do
      %{id: id, window: window, buffer: buffer, content: content}
    else
      _ -> nil
    end
  end

  defp display_map_scroll_top(%FoldMap{folds: []}, scroll_top), do: scroll_top

  defp display_map_scroll_top(fold_map, scroll_top),
    do: FoldMap.visible_to_buffer(fold_map, scroll_top)

  @spec fold_position(DisplayMap.entry() | nil, position_params()) :: fold_position() | nil
  defp fold_position({line, {:fold_start, _hidden}}, %{fold_gutter?: true}),
    do: {:window_fold, line}

  defp fold_position({_line, {:decoration_fold, %{id: id}}}, %{fold_gutter?: true}),
    do: {:decoration_fold, id}

  defp fold_position({line, kind}, %{fold_gutter?: true, fold_ranges: ranges})
       when kind == :normal or kind == {:wrapped, 0} do
    if Enum.any?(ranges, &(&1.start_line == line)), do: {:window_fold, line}
  end

  defp fold_position(_entry, _params), do: nil

  defp display_map_position(entry, buffer, visible_col, params) do
    case entry do
      {_line, {:virtual_line, _}} ->
        :miss

      {_line, {:block, block, line_index}} ->
        click_block(block, line_index, visible_col)

      {target_line, _entry_type} ->
        direct_position(buffer, target_line, params)

      nil ->
        :miss
    end
  end

  defp click_block(block, line_index, col) do
    case block.on_click && block.on_click.(line_index, col) do
      {:command, command} -> {:command, command}
      :ok -> :block_noop
      _other -> :miss
    end
  end

  @typep position_params :: %{
           required(:local_row) => integer(),
           required(:win_h) => pos_integer(),
           required(:scroll_top) => non_neg_integer(),
           required(:display_col) => non_neg_integer(),
           required(:text_width) => pos_integer(),
           required(:total_lines) => non_neg_integer(),
           required(:presentation) => presentation(),
           required(:fold_gutter?) => boolean(),
           required(:fold_ranges) => [Minga.Editing.Fold.Range.t()]
         }

  # Only a press in the fold gutter reads the ranges a line can fold by.
  @spec available_fold_ranges(state() | nil, Window.t() | nil, boolean()) ::
          [Minga.Editing.Fold.Range.t()]
  defp available_fold_ranges(%EditorState{} = state, %Window{} = window, true),
    do: HighlightSync.fold_ranges(state, window)

  defp available_fold_ranges(_state, _window, _fold_gutter?), do: []

  defp mixed_position(state, buffer, window, visible_col, params) do
    snapshot = Buffer.render_snapshot(buffer, 0, 0)
    {decorations, cursor, preview} = mixed_source(state, buffer, window, snapshot)
    width = params.text_width
    oracle = width_oracle(state)
    viewport = Window.fit_content(window, width, params.win_h)

    case MixedLayout.page(
           buffer,
           snapshot,
           {window.fold_map, decorations},
           viewport,
           {width, oracle, cursor},
           0,
           preview
         ) do
      {:ok, page, viewport, _bottom?, _matches} ->
        entry = Enum.at(page.entries, params.local_row)

        case fold_position(entry, params) do
          nil ->
            ctx = %Context{
              viewport: viewport,
              gutter_w:
                Gutter.total_width(Map.get(snapshot.options, :line_numbers), snapshot.line_count),
              content_w: width,
              decorations: decorations,
              cursor_line: elem(cursor, 0),
              tab_width: Map.get(snapshot.options, :tab_width, 2),
              show_invisible: Map.get(snapshot.options, :show_invisible, false),
              wrap_on: true,
              width_oracle: oracle
            }

            mixed_page_position(entry, page, buffer, visible_col, params, ctx)

          target ->
            target
        end

      :stale ->
        :miss
    end
  end

  defp mixed_source(nil, _buffer, _window, snapshot),
    do: {snapshot.decorations, snapshot.cursor, nil}

  defp mixed_source(state, _buffer, window, snapshot) do
    decorations = BufferDecorations.compose_window(state, window, snapshot)

    if window.id == state.workspace.windows.active,
      do: {decorations, snapshot.cursor, state},
      else: {decorations, window.cursor, nil}
  end

  defp mixed_page_position(entry, page, buffer, col, params, ctx) do
    case entry do
      {line, {:wrapped, index}} ->
        source = DisplayMap.source(page, line)
        result = WindowModelBuilder.mixed_source_position(source, line, index, col, ctx)

        case result do
          {:ok, line, byte} ->
            buffer_position(
              buffer,
              params.local_row,
              params.win_h,
              line,
              byte,
              params.total_lines
            )

          :error ->
            :miss
        end

      entry ->
        display_map_position(entry, buffer, col, %{params | display_col: col})
    end
  end

  @spec direct_or_wrapped_position(state() | nil, pid(), Window.t() | nil, position_params()) ::
          row_result()
  defp direct_or_wrapped_position(state, buf, %Window{} = window, params) do
    {_, _, options} = params.presentation

    if options.wrap do
      wrapped_position(state, buf, window, params)
    else
      line = params.local_row + params.scroll_top

      target =
        if params.fold_gutter? and line < params.total_lines,
          do: fold_position({line, :normal}, params)

      target || direct_position(buf, line, params)
    end
  end

  defp direct_or_wrapped_position(_state, buf, _window, params) do
    direct_position(buf, params.local_row + params.scroll_top, params)
  end

  @spec wrapped_position(state() | nil, pid(), Window.t(), position_params()) :: row_result()
  defp wrapped_position(_state, _buf, _window, %{local_row: local_row, win_h: win_h})
       when local_row < 0 or local_row >= win_h,
       do: :miss

  defp wrapped_position(state, buf, window, params) do
    viewport = Viewport.source_rows(window.viewport)
    visual_row = viewport.visual_row_offset + params.local_row
    fetch_count = max(params.win_h + viewport.visual_row_offset + 1, 1)
    snapshot = Buffer.render_snapshot(buf, params.scroll_top, fetch_count)
    ctx = wrapped_position_context(state, buf, window, snapshot, params.text_width)

    case wrapped_fold_position(params, visual_row, snapshot, ctx) do
      nil ->
        case WindowModelBuilder.wrapped_source_position(
               snapshot.lines,
               params.scroll_top,
               visual_row,
               params.display_col,
               ctx,
               snapshot.options
             ) do
          {:ok, line, col} ->
            buffer_position(buf, params.local_row, params.win_h, line, col, params.total_lines)

          :error ->
            :miss
        end

      target ->
        target
    end
  end

  defp wrapped_fold_position(
         %{fold_gutter?: true, fold_ranges: [_ | _], scroll_top: top} = params,
         visual_row,
         snapshot,
         ctx
       ) do
    opts = WrapLayout.options(ctx.content_w, ctx.width_oracle, snapshot.options)
    cursor_line = ctx.cursor_line || snapshot.line_count
    entry = wrapped_first_segment(snapshot.lines, top, visual_row, {ctx, opts, cursor_line})
    fold_position(entry, params)
  end

  defp wrapped_fold_position(_params, _visual_row, _snapshot, _ctx), do: nil

  defp wrapped_first_segment([], _line, _visual_row, _layout), do: nil
  defp wrapped_first_segment([_ | _], line, 0, _layout), do: {line, {:wrapped, 0}}

  defp wrapped_first_segment([text | rest], line, visual_row, {ctx, opts, cursor_line} = layout) do
    count =
      WrapLayout.row_count(text, line, ctx.decorations, cursor_line, opts, ctx.show_invisible)

    if visual_row >= count, do: wrapped_first_segment(rest, line + 1, visual_row - count, layout)
  end

  @spec wrapped_position_context(
          state() | nil,
          pid(),
          Window.t(),
          Minga.Buffer.RenderSnapshot.t(),
          pos_integer()
        ) :: Context.t()
  defp wrapped_position_context(state, buf, window, snapshot, text_width) do
    decorations = BufferDecorations.compose_window(state, window, snapshot)
    options = snapshot.options

    %Context{
      viewport: window.viewport,
      gutter_w: buffer_gutter_width(buf, snapshot.line_count),
      content_w: text_width,
      decorations: decorations,
      tab_width: Map.get(options, :tab_width, 2),
      show_invisible: Map.get(options, :show_invisible, false),
      wrap_on: true,
      width_oracle: width_oracle(state)
    }
  end

  @spec width_oracle(state() | nil) :: Minga.Core.WidthOracle.t()
  defp width_oracle(%{frontend: %{capabilities: capabilities}}),
    do: Capabilities.width_oracle(capabilities)

  defp width_oracle(_state), do: %Minga.Core.WidthOracle.Monospace{}

  @spec direct_position(pid(), integer(), position_params()) :: position_result()
  defp direct_position(_buffer, _line, %{local_row: row, win_h: visible_rows})
       when row < 0 or row >= visible_rows,
       do: :miss

  defp direct_position(_buffer, line, %{total_lines: total_lines})
       when line < 0 or line >= total_lines,
       do: :miss

  defp direct_position(buffer, line, %{display_col: col, presentation: presentation}) do
    {:position, {line, source_byte_at_display_col(buffer, line, col, presentation)}}
  end

  defp buffer_position(_buffer, row, visible_rows, _line, _col, _total_lines)
       when row < 0 or row >= visible_rows,
       do: :miss

  defp buffer_position(_buffer, _row, _visible_rows, target_line, _col, total_lines)
       when target_line < 0 or target_line >= total_lines,
       do: :miss

  defp buffer_position(buffer, _row, _visible_rows, line, byte, _total_lines) do
    byte =
      case Buffer.lines(buffer, line, 1) do
        [text] -> min(byte, Unicode.last_grapheme_byte_offset(text))
        [] -> 0
      end

    {:position, {line, byte}}
  end
end
