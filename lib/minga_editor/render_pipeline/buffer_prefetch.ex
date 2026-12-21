defmodule MingaEditor.RenderPipeline.BufferPrefetch do
  @moduledoc """
  Pre-stage buffer snapshot prefetch.

  Per-window viewport adjustment and buffer data fetch. For each window
  in the layout, reads the cursor position, computes the viewport scroll,
  fetches buffer lines, and determines gutter dimensions. Also runs
  per-window invalidation detection by comparing current scroll position,
  gutter width, line count, and buffer version against the window's
  tracking fields from the previous frame.
  """

  alias Minga.Buffer
  alias Minga.Buffer.EditDelta
  alias Minga.Buffer.RenderSnapshot
  alias Minga.Config
  alias Minga.Core.Decorations
  alias Minga.Core.Unicode
  alias Minga.Core.WidthOracle
  alias Minga.Core.WrapMap
  alias Minga.Diagnostics
  alias Minga.LSP.SyncServer
  alias MingaEditor.DisplayMap
  alias MingaEditor.FoldMap
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Layout
  alias MingaEditor.BufferDecorations
  alias MingaEditor.RenderModel.Window.ResidentBuild
  alias MingaEditor.RenderModel.Window.ResidentStore
  alias MingaEditor.RenderModel.Window.RowLayout
  alias MingaEditor.RenderModel.Window.WindowDiagnostics
  alias MingaEditor.Renderer.Caches
  alias MingaEditor.Renderer.EditHistory
  alias MingaEditor.Renderer.Gutter
  alias MingaEditor.Renderer.MixedLayout
  alias MingaEditor.Renderer.SearchHighlight
  alias MingaEditor.Renderer.TextPresentation
  alias MingaEditor.Renderer.WindowCache
  alias MingaEditor.Renderer.WrapLayout
  alias MingaEditor.RenderPipeline.ContentHelpers
  alias MingaEditor.RenderPipeline.Input
  alias MingaEditor.RenderPipeline.Scroll.WindowScroll
  alias MingaEditor.Viewport
  alias MingaEditor.Renderer.RenderWindow, as: Window

  @typedoc "Render pipeline input."
  @type state :: Input.t()
  @typep wrap_geometry :: {pos_integer(), WidthOracle.t(), non_neg_integer()}

  # Fixed overscan for the surviving non-wrapped windowed fetch (the brief
  # pre-promotion arming frame, and residence-disabled configs). Matches the
  # former idle-tier value so the first-paint arming frame is byte-for-byte
  # unchanged. A wrapped window ignores it, and so does a window that reads a display map (virtual lines, block
  # rows, decoration folds, or closed folds on the frame before promotion): see resolve_fetch_range.
  # Replaces the deleted velocity-scaled tiers (50/100/300) and prefetch boost (#2680).
  @windowed_overscan_rows 50

  @doc """
  Prefetches per-window buffer snapshots before the pure render stages run.

  Returns `{scrolls, updated_state}` where `updated_state` has the
  windows map updated with invalidation results.
  """
  @spec prefetch_scrolls(state(), Layout.t()) :: {%{Window.id() => WindowScroll.t()}, state()}
  def prefetch_scrolls(input, layout) do
    {scrolls, input} =
      layout.window_layouts
      |> Enum.reduce({%{}, input}, fn {win_id, win_layout}, {acc, st} ->
        window = Map.get(st.windows.map, win_id)

        if window == nil or not match?({:buffer, _}, window.content) do
          # Skip nil and semantic windows; they have no buffer snapshot to prefetch.
          {acc, st}
        else
          scroll_and_invalidate(input, st, acc, win_id, window, win_layout)
        end
      end)

    {scrolls, prefetch_diagnostics(input, scrolls)}
  end

  # Looks up each displayed file's diagnostics once per frame, shared by every
  # split showing it. An unchanged revision keeps the retained view without
  # copying its list; files no longer displayed are dropped.
  @spec prefetch_diagnostics(state(), %{Window.id() => WindowScroll.t()}) :: state()
  defp prefetch_diagnostics(input, scrolls) do
    retained =
      scrolls
      |> Map.values()
      |> Enum.flat_map(fn
        %WindowScroll{snapshot: %{file_path: path}} when is_binary(path) -> [path]
        _scroll -> []
      end)
      |> Enum.uniq()
      |> Map.new(fn path ->
        current = Caches.diagnostics_for(input.caches, path)
        change = Diagnostics.changed_since(SyncServer.path_to_uri(path), current.revision)
        {path, WindowDiagnostics.apply_change(current, change)}
      end)

    Input.retain_diagnostics(input, retained)
  end

  @doc "Fetches the version-qualified source range needed by the resident build plan."
  @spec ensure_resident_source(state(), WindowScroll.t(), ResidentBuild.plan() | :windowed) ::
          WindowScroll.t()
  def ensure_resident_source(state, %WindowScroll{} = scroll, {:hydrate, _reason}) do
    replace_resident_source(state, scroll, 0, scroll.snapshot.line_count)
  end

  # Restyling reads its candidate lines, which can be any lines, from the whole document.
  def ensure_resident_source(state, %WindowScroll{} = scroll, {:restyle, _edit_splices}) do
    replace_resident_source(state, scroll, 0, scroll.snapshot.line_count)
  end

  def ensure_resident_source(
        state,
        %WindowScroll{wrap_on: true} = scroll,
        {:splices, [_ | _] = source_splices}
      ) do
    [{first, last} | rest] = EditDelta.inserted_line_ranges(source_splices)

    state
    |> replace_resident_source(scroll, first, last - first + 1)
    |> with_extra_sources(state, rest)
  end

  # A fold that opens needs the text of the lines it hid, and a line whose virtual lines changed needs its own text;
  # the frame's own fetch read neither. A closed fold's header also reads its closing line.
  def ensure_resident_source(
        state,
        %WindowScroll{wrap_on: false} = scroll,
        {:splices, [_ | _] = source_splices}
      ) do
    if resident_layout_in_play?(scroll) do
      [{first, last} | rest] = ranges = EditDelta.inserted_line_ranges(source_splices)

      state
      |> replace_resident_source(scroll, first, last - first + 1)
      |> with_extra_sources(state, rest)
      |> with_fold_closers(resident_closing_lines(scroll.row_layout, ranges))
    else
      scroll
    end
  end

  def ensure_resident_source(_state, scroll, _plan), do: scroll

  @doc """
  Returns true when a splice plan's lines must be fetched from the plan, not from the frame's edits.

  That holds for a wrapped window, and for an unwrapped one whose store has or had a closed fold or a virtual line:
  its splices can cover lines that no edit touched.
  """
  @spec splice_source_from_plan?(WindowScroll.t()) :: boolean()
  def splice_source_from_plan?(%WindowScroll{wrap_on: true}), do: true
  def splice_source_from_plan?(%WindowScroll{} = scroll), do: resident_layout_in_play?(scroll)

  @spec resident_layout_in_play?(WindowScroll.t()) :: boolean()
  defp resident_layout_in_play?(%WindowScroll{window: window, row_layout: layout}) do
    stored? =
      case Window.resident_build(window) do
        %ResidentBuild{layout: stored} -> not RowLayout.uniform?(stored)
        nil -> false
      end

    stored? or shaped?(layout)
  end

  defp shaped?(%RowLayout{} = layout), do: not RowLayout.uniform?(layout)
  defp shaped?(nil), do: false

  @spec replace_resident_source(state(), WindowScroll.t(), non_neg_integer(), pos_integer()) ::
          WindowScroll.t()
  defp replace_resident_source(state, scroll, first, count) do
    snapshot =
      fetch_snapshot!(
        buffer_pid(scroll.window),
        {scroll.snapshot.version, scroll.snapshot.change_sequence},
        first,
        count,
        scroll.snapshot
      )

    ensure_review_observation!(state, scroll.window, scroll.snapshot, snapshot)

    {lines, preview_matches} =
      if scroll.is_active,
        do: SearchHighlight.maybe_substitute_preview(state, snapshot.lines, first, snapshot),
        else: {snapshot.lines, []}

    %{
      scroll
      | snapshot: snapshot,
        lines: lines,
        extra_sources: [],
        preview_matches: preview_matches,
        first_line: first
    }
  end

  # Attaches the source text for every further range the frame's edits changed. A range the snapshot already
  # holds (it was read in the same buffer call as the edits) is used as it is; any other is fetched at the
  # snapshot's version.
  @spec with_extra_sources(WindowScroll.t(), state(), [EditDelta.line_range()]) ::
          WindowScroll.t()
  defp with_extra_sources(%WindowScroll{} = scroll, _state, []), do: %{scroll | extra_sources: []}

  defp with_extra_sources(%WindowScroll{snapshot: snapshot} = scroll, state, ranges) do
    primary_last = scroll.first_line + length(scroll.lines) - 1

    {sources, preview_matches} =
      ranges
      |> Enum.reject(fn {first, last} -> first >= scroll.first_line and last <= primary_last end)
      |> Enum.map_reduce(scroll.preview_matches, fn {first, last}, matches ->
        {source_first, offset, lines} = extra_range(scroll, snapshot, first, last)

        {lines, more} =
          if scroll.is_active,
            do: SearchHighlight.maybe_substitute_preview(state, lines, source_first, snapshot),
            else: {lines, []}

        {{source_first, offset, lines}, matches ++ more}
      end)

    extra_lines =
      Enum.reduce(sources, 0, fn {_first, _offset, lines}, sum -> sum + length(lines) end)

    report_line_fetch(scroll.window.id, buffer_pid(scroll.window), extra_lines, true)
    %{scroll | extra_sources: sources, preview_matches: preview_matches}
  end

  # A closed window fold's header shows the word its last line closes it with (`FoldSummary.closer/2`). Reads the
  # closing line of every header the frame composes that its own source does not hold, one line each, so a header
  # costs one more line however many lines its fold hides.
  @spec with_fold_closers(WindowScroll.t(), [non_neg_integer()]) :: WindowScroll.t()
  defp with_fold_closers(%WindowScroll{} = scroll, closing_lines) do
    case closing_lines |> Enum.reject(&held_line?(scroll, &1)) |> Enum.uniq() do
      [] ->
        %{scroll | fold_closers: %{}}

      wanted ->
        buffer = buffer_pid(scroll.window)

        texts =
          for line <- wanted,
              %RenderSnapshot{lines: [text | _]} <- [
                fetch_at_revision!(
                  buffer,
                  {scroll.snapshot.version, scroll.snapshot.change_sequence},
                  line,
                  1
                )
              ],
              into: %{},
              do: {line, text}

        report_line_fetch(scroll.window.id, buffer, map_size(texts), scroll.full_residence)
        %{scroll | fold_closers: texts}
    end
  end

  @spec held_line?(WindowScroll.t(), non_neg_integer()) :: boolean()
  defp held_line?(%WindowScroll{first_line: first, lines: lines, extra_sources: extras}, line) do
    (line >= first and line < first + length(lines)) or
      Enum.any?(extras, fn {extra_first, _offset, extra_lines} ->
        line >= extra_first and line < extra_first + length(extra_lines)
      end)
  end

  # The closing lines of the closed window folds whose headers lie in the ranges a resident frame composes.
  @spec resident_closing_lines(RowLayout.t() | nil, [EditDelta.line_range()]) :: [
          non_neg_integer()
        ]
  defp resident_closing_lines(%RowLayout{} = layout, ranges) do
    headers = for {first, last} <- ranges, line <- first..last//1, do: line
    layout |> RowLayout.closing_lines(headers) |> Map.values()
  end

  defp resident_closing_lines(nil, _ranges), do: []

  # The closing lines of the closed window folds a windowed frame shows.
  @spec visible_closing_lines([DisplayMap.entry()] | DisplayMap.t() | nil, non_neg_integer()) ::
          [non_neg_integer()]
  defp visible_closing_lines(%DisplayMap{entries: entries}, line_count),
    do: visible_closing_lines(entries, line_count)

  defp visible_closing_lines(entries, line_count) when is_list(entries) do
    for {line, {:fold_start, hidden}} <- entries,
        closing = DisplayMap.closing_line(line, hidden, line_count),
        closing != nil,
        do: closing
  end

  defp visible_closing_lines(nil, _line_count), do: []

  @spec extra_range(WindowScroll.t(), RenderSnapshot.t(), non_neg_integer(), non_neg_integer()) ::
          RenderSnapshot.extra_range()
  defp extra_range(scroll, snapshot, first, last) do
    held =
      Enum.find(snapshot.extra_ranges, fn {held_first, _offset, lines} ->
        first >= held_first and last < held_first + length(lines)
      end)

    case held do
      nil ->
        fetched =
          fetch_at_revision!(
            buffer_pid(scroll.window),
            {snapshot.version, snapshot.change_sequence},
            first,
            last - first + 1
          )

        {first, fetched.first_line_byte_offset, fetched.lines}

      range ->
        range
    end
  end

  # ── Private ──────────────────────────────────────────────────────────────

  # Scrolls a single window and detects invalidation. Guards against buffer
  # death in the race window between the process dying and the :DOWN message
  # being processed. Only scroll_window makes GenServer calls to the buffer;
  # the invalidation detection is pure computation.
  @spec scroll_and_invalidate(
          state(),
          state(),
          %{Window.id() => WindowScroll.t()},
          Window.id(),
          Window.t(),
          Layout.window_layout()
        ) :: {%{Window.id() => WindowScroll.t()}, state()}
  defp scroll_and_invalidate(state, st, acc, win_id, window, win_layout) do
    is_active = win_id == state.windows.active

    case safe_scroll_window(st, win_id, window, win_layout, is_active) do
      :skip ->
        {acc, st}

      {:ok, scroll} ->
        reattached? =
          scroll.is_active and not scroll.window.stale_pre_reanchor? and
            not is_nil(scroll.window.scroll_detach_cursor) and
            scroll.window.scroll_detach_cursor != {scroll.cursor_line, scroll.cursor_byte_col}

        updated_window =
          scroll.window
          |> Window.set_cursor({scroll.cursor_line, scroll.cursor_byte_col})
          |> Window.put_reattached(reattached?)
          |> Window.set_viewport(scroll.viewport)
          |> Window.detect_invalidation(
            scroll.viewport.top,
            Viewport.cache_key(scroll.viewport),
            scroll.gutter_w,
            scroll.snapshot.line_count,
            scroll.snapshot.version,
            scroll.cursor_line
          )

        updated_window =
          detect_gutter_invalidation(
            updated_window,
            scroll.cursor_line,
            scroll.line_number_style
          )

        updated_window =
          if scroll.cursor_follow_reanchored? and not updated_window.stale_pre_reanchor?,
            do: Window.record_cursor_follow_reanchor(updated_window),
            else: updated_window

        # Resident windows settle authority after the final composed cursor
        # and viewport are known.
        updated_window = Window.set_resident(updated_window, scroll.full_residence)
        updated_window = maybe_settle_non_resident(updated_window, st, scroll)

        {updated_window, content_epoch, full_refresh?, scroll_reset_required?} =
          Window.prepare_render_epoch(
            updated_window,
            render_reset_fingerprint(scroll),
            scroll_reset_fingerprint(scroll)
          )

        scroll = %{
          scroll
          | window: updated_window,
            content_epoch: content_epoch,
            full_refresh: full_refresh?,
            scroll_reset_required: scroll_reset_required?,
            scroll_seq: Window.scroll_seq(updated_window),
            line_identity: Window.line_identity(updated_window)
        }

        st =
          st
          |> Input.record_render_window(win_id, updated_window)
          |> request_promotion(window, updated_window)

        {Map.put(acc, win_id, scroll), st}
    end
  end

  # A window this frame armed, and did not hold armed before it, is promoted by the next frame (#2679). Asking only
  # on the arming frame gives one follow-up per arming, so a window that stays windowed (a wrapped store over the
  # limit) asks once and never again until something disarms it.
  @spec request_promotion(state(), Window.t(), Window.t()) :: state()
  defp request_promotion(st, before, rendered) do
    if Window.residence_armed?(rendered) and not Window.residence_armed?(before),
      do: Input.request_residence_promotion(st),
      else: st
  end

  # Wraps scroll_window with a catch for dead buffer processes. Returns
  # {:ok, scroll} on success, :skip if the buffer died mid-call.
  @spec safe_scroll_window(state(), Window.id(), Window.t(), Layout.window_layout(), boolean()) ::
          {:ok, WindowScroll.t()} | :skip
  defp safe_scroll_window(state, win_id, window, win_layout, is_active) do
    {:ok, scroll_window(state, window, win_layout, is_active)}
  catch
    :exit, _ ->
      Minga.Log.debug(:render, "[scroll] skipped window #{win_id}: buffer process dead")
      :skip
  end

  @spec scroll_window(
          state(),
          Window.t(),
          Layout.window_layout(),
          boolean()
        ) :: WindowScroll.t()
  defp scroll_window(state, window, win_layout, is_active) do
    {_row_off, _col_off, content_width, content_height} = win_layout.content
    window = Window.clear_reanchor_observation(window)

    # Qualify viewport resolution before reading the live cursor or refetching
    # lines by atomic `{version, sequence}` (version alone aliases across undo).
    {expected_revision, changed_snapshot, base_snapshot} = render_observation!(state, window)
    window = sync_window_unseen_edits(state, window, base_snapshot, is_active)
    window = Window.sync_line_identity(window, base_snapshot)

    # Use the cursor and display options from the same buffer observation as
    # the viewport revision. Inactive windows keep their own cursor.
    {cursor_line, cursor_byte_col} = if is_active, do: base_snapshot.cursor, else: window.cursor

    # Use the window's persistent viewport, updating dimensions from Layout.
    # This preserves the scroll position (viewport.top) across frames so that
    # Ctrl-e/y, zz/zt/zb, and mouse wheel scroll actually persist.
    # scroll_to_cursor only adjusts top when the cursor moves off-screen.
    wrap_on = Map.get(base_snapshot.options, :wrap, false)
    width_oracle = Capabilities.width_oracle(state.intent.frame.capabilities)
    scroll_margin = Map.get(base_snapshot.options, :scroll_margin, 5)
    label_visible? = MingaEditor.Layout.pane_header_visible?(win_layout)

    fitted_viewport =
      MingaEditor.Window.fit_content(window, content_width, content_height, label_visible?)

    {window, fitted_viewport} =
      maybe_apply_stale_pre_reanchor(
        state,
        window,
        {cursor_line, cursor_byte_col},
        fitted_viewport,
        base_snapshot,
        wrap_on
      )

    fold_map = window.fold_map
    viewport = fitted_viewport

    # When folds are active, scroll in visible-line coordinates.
    # The cursor's buffer line must be mapped to visible-line space
    # so the viewport doesn't try to scroll to a hidden line.
    visible_cursor_line =
      if FoldMap.empty?(fold_map) do
        cursor_line
      else
        FoldMap.buffer_to_visible(fold_map, cursor_line)
      end

    # Viewport stays where the user scrolled it until the cursor moves.
    now = System.monotonic_time(:millisecond)

    follow_cursor =
      not window.stale_pre_reanchor? and
        (not is_active or
           Window.scroll_follow_cursor?(window, {cursor_line, cursor_byte_col}, now))

    line_count = base_snapshot.line_count
    total_visible_lines = FoldMap.visible_line_count(fold_map, line_count)

    viewport =
      if follow_cursor do
        maybe_scroll_active_window_to_cursor(
          viewport,
          visible_cursor_line,
          scroll_margin,
          is_active,
          wrap_on,
          total_visible_lines
        )
      else
        viewport
      end

    # Map viewport visible range back to buffer lines
    {vis_first, _vis_last} = Viewport.visible_range(viewport)

    first_line =
      if FoldMap.empty?(fold_map) do
        vis_first
      else
        FoldMap.visible_to_buffer(fold_map, vis_first)
      end

    # Compute final gutter dimensions before building the DisplayMap.
    # Dynamic block decorations must see the same text width in scroll, content, and GUI gutter paths.
    line_number_style = Map.get(base_snapshot.options, :line_numbers)

    {has_sign_column, gutter_w} =
      if Map.get(win_layout, :review_text),
        do: {false, 0},
        else: gutter_dimensions(state, buffer_pid(window), line_number_style, line_count)

    content_w = Layout.text_width(state, window, viewport.cols, gutter_w)

    buffer = buffer_pid(window)
    decorations = fetch_decorations(state, window, base_snapshot)

    scroll = %WindowScroll{
      window: window,
      win_layout: win_layout,
      is_active: is_active,
      viewport: viewport,
      cursor_line: cursor_line,
      cursor_byte_col: cursor_byte_col,
      cursor_col: 0,
      first_line: first_line,
      lines: [],
      snapshot: base_snapshot,
      decorations: decorations,
      gutter_w: gutter_w,
      content_w: content_w,
      has_sign_column: has_sign_column,
      preview_matches: [],
      line_number_style: line_number_style,
      wrap_on: wrap_on,
      width_oracle: width_oracle,
      git_signs: ContentHelpers.signs_for_window(state, window)
    }

    if wrap_on and DisplayMap.required?(fold_map, decorations) do
      layout_snapshot =
        if changed_snapshot,
          do: fetch_at_revision!(buffer, expected_revision, 0, 0),
          else: base_snapshot

      ensure_review_observation!(state, window, base_snapshot, layout_snapshot)

      scroll =
        mixed_source(
          state,
          %{scroll | snapshot: layout_snapshot},
          decorations,
          follow_cursor,
          scroll_margin,
          fitted_viewport
        )

      with_settle_deltas(state, scroll)
    else
      scroll =
        direct_source(
          state,
          scroll,
          decorations,
          {expected_revision, changed_snapshot},
          {fitted_viewport, follow_cursor, scroll_margin}
        )

      with_settle_deltas(state, scroll)
    end
  end

  @spec sync_window_unseen_edits(state(), Window.t(), RenderSnapshot.t(), boolean()) ::
          Window.t()
  defp sync_window_unseen_edits(
         state,
         %Window{anchor_sequence: seen} = window,
         %RenderSnapshot{change_sequence: cur_seq} = snapshot,
         is_active
       )
       when is_integer(seen) and is_integer(cur_seq) and cur_seq > seen do
    buffer = buffer_pid(window)
    history = Map.get(state.edit_histories, buffer)

    changes =
      case EditHistory.bounded_between(history, seen, cur_seq) do
        {:ok, entries} ->
          entries

        :unavailable ->
          case safe_bounded_changes_since(buffer, seen, cur_seq) do
            {:ok, entries} -> entries
            :reset_required -> :reset_required
          end
      end

    Window.step_changes(
      window,
      changes,
      is_active,
      cur_seq,
      RenderSnapshot.last_text_line(snapshot),
      not is_active
    )
  end

  defp sync_window_unseen_edits(_state, window, _snapshot, _is_active), do: window

  @spec safe_bounded_changes_since(pid(), non_neg_integer(), non_neg_integer()) ::
          {:ok, [Minga.Buffer.ChangeLog.bounded_delta()]} | :reset_required
  defp safe_bounded_changes_since(buffer, seen, target_seq) do
    case Buffer.bounded_changes_since(buffer, seen) do
      {:ok, seq, entries} ->
        {:ok, Enum.take(entries, max(target_seq - max(seq - length(entries), seen), 0))}

      {:reset_required, _seq} ->
        :reset_required
    end
  catch
    :exit, _ -> :reset_required
  end

  # A stale pre-reanchor frame is one the editor submitted before it saw this window's last
  # re-anchor, drawn under the same pane facts. It keeps the re-anchored view (`t` is the
  # rebased `lastAnchor`) and carries the last token (`a2 = r.lastAuth`). Any other frame
  # carries at least the last token (`AuthMax(s.auth, r.lastAuth)`), so the frontend never
  # sees the window's token go backwards. Follows `RenderStep` in `specs/scroll/Scroll.tla`.
  @spec maybe_apply_stale_pre_reanchor(
          state(),
          Window.t(),
          Minga.Buffer.position(),
          Viewport.t(),
          RenderSnapshot.t(),
          boolean()
        ) :: {Window.t(), Viewport.t()}
  defp maybe_apply_stale_pre_reanchor(
         state,
         %Window{} = window,
         cursor,
         fitted_viewport,
         snapshot,
         wrap_on
       ) do
    cache = window.render_cache
    cache_auth = WindowCache.last_authoritative_seq(cache)

    pre_last_auth? = pre_last_auth?(window, cache, cache_auth)

    stale =
      pre_last_auth? and
        stale_pre_reanchor(
          window,
          cache,
          cache_auth,
          cursor,
          fitted_viewport,
          snapshot,
          wrap_on,
          state
        )

    case stale do
      {:ok, window, viewport} ->
        {window, viewport}

      _not_stale ->
        superseded? =
          pre_last_auth? and
            anchor_superseded?(state, window, cache, fitted_viewport, snapshot, wrap_on)

        window =
          if superseded?,
            do: Window.supersede_settled_anchor(window),
            else: Window.adopt_settled_authority(window, pre_last_auth?)

        {window, fitted_viewport}
    end
  end

  # `anchorSuperseded`: a frame that is not the stale one keeps its own top, and that top is not
  # where the last settled anchor sits once it follows the edits since. A last anchor that can no
  # longer be rebased counts as moved.
  @spec anchor_superseded?(
          state(),
          Window.t(),
          WindowCache.t(),
          Viewport.t(),
          RenderSnapshot.t(),
          boolean()
        ) :: boolean()
  defp anchor_superseded?(state, window, cache, fitted_viewport, snapshot, wrap_on) do
    {history, fallback_deltas} = stale_rebase_inputs(state, window, cache, snapshot)

    WindowCache.rebased_last_anchor(
      cache,
      snapshot.change_sequence,
      history,
      fallback_deltas,
      RenderSnapshot.last_text_line(snapshot),
      window.fold_map,
      wrap_on
    ) != Viewport.scroll_anchor(fitted_viewport)
  end

  @spec stale_pre_reanchor(
          Window.t(),
          WindowCache.t(),
          non_neg_integer(),
          Minga.Buffer.position(),
          Viewport.t(),
          RenderSnapshot.t(),
          boolean(),
          state()
        ) :: {:ok, Window.t(), Viewport.t()} | :no_anchor | false
  defp stale_pre_reanchor(
         window,
         cache,
         cache_auth,
         cursor,
         fitted_viewport,
         snapshot,
         wrap_on,
         state
       ) do
    rebase = stale_rebase_inputs(state, window, cache, snapshot)

    same_pane?(window, cache, cursor, snapshot, rebase) and
      rebase_stale_pre_reanchor(
        window,
        cache,
        cache_auth,
        fitted_viewport,
        snapshot,
        wrap_on,
        rebase
      )
  end

  # `preLastAuth`: neither the editor's token nor the token of its latest wheel report has
  # reached the last token this cache settled, under the same attachment.
  @spec pre_last_auth?(Window.t(), WindowCache.t(), non_neg_integer()) :: boolean()
  defp pre_last_auth?(%Window{editor_content_epoch: attachment} = window, cache, cache_auth) do
    attachment > 0 and
      match?({^attachment, _geometry, _folds, _cursor}, WindowCache.last_scroll_pane(cache)) and
      window.authoritative_scroll_seq < cache_auth and
      window.last_wheel_auth_seq < cache_auth and
      not is_nil(cache.scroll_seq_last_anchor)
  end

  # The rest of `stalePreReanchor`: the same rows and width, the same fold generation, and the
  # cursor still where the last frame drew it once that cursor follows the edits since.
  @spec same_pane?(
          Window.t(),
          WindowCache.t(),
          Minga.Buffer.position(),
          RenderSnapshot.t(),
          {EditHistory.t() | nil, [Minga.Buffer.ChangeLog.bounded_delta()] | nil}
        ) :: boolean()
  defp same_pane?(window, cache, cursor, snapshot, {history, fallback_deltas}) do
    {_attachment, geometry_gen, fold_generation, _cursor} = WindowCache.last_scroll_pane(cache)

    geometry_gen == window.geometry_gen and
      fold_generation == window.fold_generation and
      WindowCache.rebased_last_cursor(
        cache,
        snapshot.change_sequence,
        history,
        fallback_deltas,
        RenderSnapshot.last_text_line(snapshot)
      ) == cursor
  end

  @spec stale_rebase_inputs(state(), Window.t(), WindowCache.t(), RenderSnapshot.t()) ::
          {EditHistory.t() | nil, [Minga.Buffer.ChangeLog.bounded_delta()] | nil}
  defp stale_rebase_inputs(state, window, cache, snapshot) do
    buffer = buffer_pid(window)
    history = Map.get(state.edit_histories, buffer)

    fallback_deltas =
      stale_fallback_deltas(
        buffer,
        history,
        cache.scroll_seq_last_sequence,
        snapshot.change_sequence
      )

    {history, fallback_deltas}
  end

  @spec rebase_stale_pre_reanchor(
          Window.t(),
          WindowCache.t(),
          non_neg_integer(),
          Viewport.t(),
          RenderSnapshot.t(),
          boolean(),
          {EditHistory.t() | nil, [Minga.Buffer.ChangeLog.bounded_delta()] | nil}
        ) :: {:ok, Window.t(), Viewport.t()} | :no_anchor
  defp rebase_stale_pre_reanchor(
         window,
         cache,
         cache_auth,
         fitted_viewport,
         snapshot,
         wrap_on,
         {history, fallback_deltas}
       ) do
    case WindowCache.rebased_last_anchor(
           cache,
           snapshot.change_sequence,
           history,
           fallback_deltas,
           RenderSnapshot.last_text_line(snapshot),
           window.fold_map,
           wrap_on
         ) do
      {top, off, left} ->
        vp = viewport_at_anchor(fitted_viewport, top, off, left, wrap_on)
        {:ok, Window.mark_stale_pre_reanchor(window, cache_auth), vp}

      nil ->
        :no_anchor
    end
  end

  @spec stale_fallback_deltas(
          pid(),
          EditHistory.t() | nil,
          non_neg_integer() | nil,
          non_neg_integer()
        ) :: [Minga.Buffer.ChangeLog.bounded_delta()] | nil
  defp stale_fallback_deltas(buffer, history, last_seq, cur_seq)
       when is_integer(last_seq) and cur_seq > last_seq do
    if EditHistory.bounded_between(history, last_seq, cur_seq) == :unavailable do
      case safe_bounded_changes_since(buffer, last_seq, cur_seq) do
        {:ok, entries} -> entries
        :reset_required -> nil
      end
    end
  end

  defp stale_fallback_deltas(_buffer, _history, _last_seq, _cur_seq), do: nil

  @spec viewport_at_anchor(
          Viewport.t(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          boolean()
        ) :: Viewport.t()
  defp viewport_at_anchor(fitted_viewport, top, off, left, true),
    do: fitted_viewport |> Viewport.put_top_visual(top, off, off + 1) |> Viewport.put_left(left)

  defp viewport_at_anchor(fitted_viewport, top, _off, left, false),
    do: fitted_viewport |> Viewport.put_top(top) |> Viewport.put_left(left)

  @spec mixed_source(
          state(),
          WindowScroll.t(),
          Decorations.t(),
          boolean(),
          non_neg_integer(),
          Viewport.t()
        ) ::
          WindowScroll.t()
  defp mixed_source(state, scroll, decorations, follow_cursor, scroll_margin, fitted_viewport) do
    cursor = {scroll.cursor_line, scroll.cursor_byte_col}
    motion = if scroll.is_active and follow_cursor, do: {:follow, scroll_margin}, else: 0
    buffer = buffer_pid(scroll.window)

    case MixedLayout.page(
           buffer,
           scroll.snapshot,
           {scroll.window.fold_map, decorations},
           scroll.viewport,
           {scroll.content_w, scroll.width_oracle, cursor},
           motion,
           preview_owner(state, scroll.is_active),
           Window.text_presentation(scroll.window)
         ) do
      {:ok, %DisplayMap{entries: [{first, _} | _]} = page, viewport, _, matches} ->
        report_line_fetch(scroll.window.id, buffer, page.source_fetch_count, false)
        text = DisplayMap.source_text(page, scroll.cursor_line)

        reanchored? =
          scroll.is_active and follow_cursor and
            {viewport.top, viewport.visual_row_offset} !=
              {fitted_viewport.top, fitted_viewport.visual_row_offset}

        %{
          scroll
          | window: Window.set_residence_armed(scroll.window, false),
            viewport: Viewport.put_left(viewport, 0),
            cursor_col: Unicode.display_col(text, scroll.cursor_byte_col),
            first_line: first,
            visible_line_map: page,
            preview_matches: matches,
            cursor_follow_reanchored?: reanchored?
        }
        |> with_fold_closers(visible_closing_lines(page, scroll.snapshot.line_count))

      :stale ->
        raise MingaEditor.Renderer.StaleBufferError,
          buffer: buffer,
          expected_version: scroll.snapshot.version
    end
  end

  defp report_line_fetch(win_id, buffer, count, full_residence?) do
    Minga.Telemetry.execute(
      [:minga, :render, :line_fetch],
      %{lines_fetched: count},
      %{window_id: win_id, buffer: buffer, full_residence?: full_residence?}
    )
  end

  defp direct_source(
         state,
         %WindowScroll{} = scroll,
         decorations,
         {expected_revision, changed_snapshot},
         {fitted_viewport, follow_cursor, scroll_margin}
       ) do
    %WindowScroll{
      window: window,
      is_active: is_active,
      viewport: viewport,
      cursor_line: cursor_line,
      cursor_byte_col: cursor_byte_col,
      snapshot: base_snapshot,
      content_w: content_w,
      wrap_on: wrap_on,
      width_oracle: width_oracle
    } = scroll

    fold_map = window.fold_map
    line_count = base_snapshot.line_count
    visible_rows = Viewport.content_rows(viewport)

    # An unwrapped window lays its rows out from one row layout per frame: its closed folds, the closed decoration
    # folds and the virtual lines. Residence is admitted, the top anchored and the cursor followed in its rows, and
    # the builder lays the store out from the same value. A block decoration has no place in that layout, so a
    # window that shows one reads a display map, windowed. The layout groups virtual texts by line only when one of
    # them is a virtual line; a windowed frame that reads a display map builds that cache for it.
    layout = frame_row_layout(wrap_on, fold_map, decorations, line_count)

    {total_visual_rows, window, full_residence?} =
      admit_residence(
        state,
        window,
        base_snapshot,
        {content_w, width_oracle, cursor_line},
        {wrap_on, layout},
        is_active
      )

    {viewport, first_line, visible_line_map, visible_start, direct_reanchored?} =
      direct_vertical_layout(
        scroll,
        decorations,
        {layout, full_residence?},
        {fitted_viewport, follow_cursor, scroll_margin}
      )

    {fetch_first, fetch_count, visible_row_start_index} =
      resolve_fetch_range(%{
        window: window,
        visible_line_map: visible_line_map,
        full_residence?: full_residence? and not wrap_on,
        keyframe?: state.intent.frame.force_keyframe?,
        first_line: first_line,
        visible_start: visible_start,
        visible_rows: visible_rows,
        line_count: line_count,
        wrap_on: wrap_on
      })

    snapshot =
      fetch_snapshot!(
        buffer_pid(window),
        expected_revision,
        fetch_first,
        fetch_count,
        changed_snapshot
      )

    report_line_fetch(window.id, buffer_pid(window), length(snapshot.lines), full_residence?)

    {viewport, snapshot, wrapped_reanchored?} =
      if wrap_on do
        adjust_wrapped_viewport(%{
          window: window,
          is_active: is_active,
          follow_cursor: follow_cursor,
          viewport: viewport,
          snapshot: snapshot,
          buf: buffer_pid(window),
          cursor_line: cursor_line,
          cursor_byte_col: cursor_byte_col,
          content_w: content_w,
          visible_rows: visible_rows,
          scroll_margin: scroll_margin,
          fetch_count: fetch_count,
          oracle: width_oracle,
          preview: preview_owner(state, is_active),
          preserve_anchor?:
            preserve_resident_anchor?(full_residence?, is_active, window, viewport)
        })
      else
        {viewport, snapshot, false}
      end

    ensure_review_observation!(state, window, base_snapshot, snapshot)

    cursor_col =
      snapshot
      |> cursor_source_text(cursor_line, wrap_on)
      |> folded_cursor_text(snapshot, window, shaped?(layout) and full_residence?, cursor_line)
      |> Unicode.display_col(cursor_byte_col)

    {viewport, follow_resident_column?} =
      horizontal_follow(scroll, viewport, cursor_col, follow_cursor, full_residence?)

    {lines, preview_matches} =
      preview_lines(state, is_active, snapshot)

    %{
      scroll
      | window: window,
        viewport: viewport,
        cursor_col: cursor_col,
        first_line: snapshot.first_line,
        lines: lines,
        snapshot: snapshot,
        preview_matches: preview_matches,
        visible_line_map: visible_line_map,
        total_visual_rows: total_visual_rows,
        visible_row_start_index: visible_row_start_index,
        full_residence: full_residence?,
        follow_resident_column?: follow_resident_column?,
        cursor_follow_reanchored?: direct_reanchored? or wrapped_reanchored?,
        row_layout: layout
    }
    |> with_extra_sources(
      state,
      extra_delta_ranges(window, full_residence? and not wrap_on, line_count)
    )
    |> with_fold_closers(visible_closing_lines(visible_line_map, line_count))
  end

  @spec horizontal_follow(WindowScroll.t(), Viewport.t(), non_neg_integer(), boolean(), boolean()) ::
          {Viewport.t(), boolean()}
  defp horizontal_follow(%WindowScroll{wrap_on: true}, viewport, _col, _follow, _resident),
    do: {Viewport.put_left(viewport, 0), false}

  defp horizontal_follow(%WindowScroll{is_active: true}, viewport, _col, true, true),
    do: {viewport, true}

  defp horizontal_follow(
         %WindowScroll{is_active: true, content_w: width},
         viewport,
         col,
         true,
         false
       ),
       do: {Viewport.follow_column(viewport, col, width), false}

  defp horizontal_follow(_scroll, viewport, _col, _follow, _resident), do: {viewport, false}

  @spec direct_vertical_layout(
          WindowScroll.t(),
          Decorations.t(),
          {RowLayout.t() | nil, boolean()},
          {Viewport.t(), boolean(), non_neg_integer()}
        ) ::
          {Viewport.t(), non_neg_integer(), [DisplayMap.entry()] | nil, non_neg_integer(),
           boolean()}
  defp direct_vertical_layout(scroll, decorations, {layout, resident?}, {fitted, follow?, margin}) do
    line_count = scroll.snapshot.line_count
    fold_map = scroll.window.fold_map
    follow? = scroll.is_active and follow?

    cond do
      resident? and not scroll.wrap_on ->
        resident_row_anchor(fitted, {layout, fold_map}, {scroll.cursor_line, follow?}, margin)

      not scroll.wrap_on and DisplayMap.required?(fold_map, decorations) ->
        follow = if follow?, do: {scroll.cursor_line, margin}

        {entries, viewport} =
          DisplayMap.unwrapped_page(
            {fold_map, decorations},
            fitted,
            {line_count, scroll.content_w},
            follow
          )

        [{first, _kind} | _] = entries
        {viewport, first, entries, 0, follow? and viewport.top != fitted.top}

      true ->
        {viewport, first} =
          layout_anchor(scroll.viewport, scroll.first_line, scroll.wrap_on, line_count)

        reanchored? = follow? and not scroll.wrap_on and scroll.viewport.top != fitted.top
        {viewport, first, nil, viewport.top, reanchored?}
    end
  end

  # The changed ranges after the first one, for a resident window that reads its edits from the frame's own
  # fetch. A wrapped window fetches from its build plan instead (`ensure_resident_source/3`).
  @spec extra_delta_ranges(Window.t(), boolean(), non_neg_integer()) :: [EditDelta.line_range()]
  defp extra_delta_ranges(_window, false, _line_count), do: []

  defp extra_delta_ranges(window, true, line_count) do
    case resident_delta_ranges(window, line_count) do
      [_first | rest] -> rest
      [] -> []
    end
  end

  # A wrapped window is admitted by its visual rows once measured; an unwrapped one by the rows of its layout, which
  # is the store it would hold. A window with no layout shows a block decoration and stays windowed.
  defp admit_residence(state, window, snapshot, basis, {wrap_on, layout}, active?) do
    limit =
      if (wrap_on or rows_within_limit?(layout)) and
           not (wrap_on and active? and SearchHighlight.substitute_preview?(state)),
         do: resident_source_limit(buffer_pid(window), snapshot.line_count)

    {extent, window} = wrapped_resident_extent(window, snapshot, basis, wrap_on, limit)
    eligible? = not is_nil(limit)

    resident? =
      eligible? and Window.residence_armed?(window) and
        (not wrap_on or (is_integer(extent) and extent <= limit))

    {if(resident?, do: extent), Window.set_residence_armed(window, eligible?), resident?}
  end

  defp preserve_resident_anchor?(true, false, _window, _viewport), do: true

  defp preserve_resident_anchor?(
         true,
         true,
         %{scroll_echo_anchor: {line, offset, _left}},
         viewport
       ),
       do: {line, offset} == Viewport.vertical_anchor(viewport)

  defp preserve_resident_anchor?(true, true, _window, _viewport), do: false

  defp preserve_resident_anchor?(false, _active?, _window, _viewport), do: false

  defp preview_owner(state, true), do: if(SearchHighlight.substitute_preview?(state), do: state)
  defp preview_owner(_state, false), do: nil

  defp preview_lines(state, true, snapshot),
    do:
      SearchHighlight.maybe_substitute_preview(
        state,
        snapshot.lines,
        snapshot.first_line,
        snapshot
      )

  defp preview_lines(_state, false, snapshot), do: {snapshot.lines, []}

  @spec render_observation!(state(), Window.t()) ::
          {{non_neg_integer(), non_neg_integer()}, RenderSnapshot.t() | nil, RenderSnapshot.t()}
  defp render_observation!(state, window) do
    expected_revision =
      Window.expected_buffer_revision(window) || Buffer.sync_revision(buffer_pid(window))

    changed_snapshot = Window.changed_snapshot(window)

    # A history-only change can invalidate a review offer without a document
    # version change. Do not reuse an earlier change-consume snapshot for
    # this pane until its review revision is freshly observed.
    if changed_snapshot && review_projection_window?(state, window) do
      observed = fetch_at_revision!(buffer_pid(window), expected_revision, 0, 0)

      changed_snapshot =
        if changed_snapshot.review_revision == observed.review_revision and
             changed_snapshot.file_path == observed.file_path,
           do: changed_snapshot

      {expected_revision, changed_snapshot, observed}
    else
      base_snapshot =
        changed_snapshot || fetch_at_revision!(buffer_pid(window), expected_revision, 0, 0)

      {expected_revision, changed_snapshot, base_snapshot}
    end
  end

  @spec review_projection_window?(state(), Window.t()) :: boolean()
  defp review_projection_window?(state, window),
    do: match?(%{window: id} when id == window.id, state.workspace.review_projection)

  # Layout and row composition consume the same qualification. Refusing a
  # mixed observation avoids publishing ghosts with a newer history snapshot.
  @spec ensure_review_observation!(state(), Window.t(), RenderSnapshot.t(), RenderSnapshot.t()) ::
          :ok
  defp ensure_review_observation!(state, window, before, after_snapshot) do
    if review_projection_window?(state, window) and
         (before.review_revision != after_snapshot.review_revision or
            before.file_path != after_snapshot.file_path) do
      raise MingaEditor.Renderer.StaleBufferError,
        buffer: buffer_pid(window),
        expected_version: before.version
    end

    :ok
  end

  @spec fetch_snapshot!(
          pid(),
          {non_neg_integer(), non_neg_integer()},
          non_neg_integer(),
          non_neg_integer(),
          RenderSnapshot.t() | nil
        ) :: RenderSnapshot.t()
  defp fetch_snapshot!(
         buffer,
         {expected_version, expected_sequence} = expected_revision,
         first_line,
         count,
         %RenderSnapshot{
           version: expected_version,
           change_sequence: expected_sequence,
           first_line: first_line,
           lines: lines
         } = snapshot
       ) do
    if length(lines) == count,
      do: snapshot,
      else: fetch_at_revision!(buffer, expected_revision, first_line, count)
  end

  defp fetch_snapshot!(buffer, expected_revision, first_line, count, _changed_snapshot),
    do: fetch_at_revision!(buffer, expected_revision, first_line, count)

  @spec fetch_at_revision!(
          pid(),
          {non_neg_integer(), non_neg_integer()},
          non_neg_integer(),
          non_neg_integer()
        ) ::
          RenderSnapshot.t()
  defp fetch_at_revision!(
         buffer,
         {expected_version, _expected_sequence} = expected_revision,
         first_line,
         count
       ) do
    case Buffer.render_lines(buffer, expected_revision, first_line, count) do
      {:ok, snapshot} ->
        snapshot

      :stale ->
        raise MingaEditor.Renderer.StaleBufferError,
          buffer: buffer,
          expected_version: expected_version
    end
  end

  # Resolves the buffer line range to fetch and the visible viewport's offset
  # within it. Three cases: full-document residence (the whole document, or only what a splice needs; an unwrapped
  # window with closed folds or virtual lines is resident too), a window that reads a display map (the map's exact
  # buffer span), and the default viewport-plus-fixed-overscan window. A resident unwrapped window's offset is the
  # rank of its top row.
  @spec resolve_fetch_range(map()) ::
          {non_neg_integer(), non_neg_integer(), non_neg_integer()}
  defp resolve_fetch_range(
         %{
           visible_line_map: nil,
           full_residence?: true,
           keyframe?: true,
           window: window
         } = params
       ) do
    # A complete renderer-owned store can materialize a frontend keyframe
    # without fetching the document again. Keep only the visible source range
    # needed by the remaining viewport presentation calculations. Pending edits
    # still win: their exact rows must be fetched and spliced before materializing.
    resident_build = Window.resident_build(window)

    case {resident_delta_fetch_range(window, params.line_count), resident_build} do
      {nil, %ResidentBuild{}} ->
        count = min(params.visible_rows, max(params.line_count - params.first_line, 1))
        {params.first_line, count, params.visible_start}

      {nil, nil} ->
        {0, params.line_count, params.visible_start}

      {{fetch_first, fetch_count}, _resident_build} ->
        {fetch_first, fetch_count, params.visible_start}
    end
  end

  defp resolve_fetch_range(%{visible_line_map: nil, full_residence?: true} = params) do
    # A hydrated resident store needs only changed rows. A no-edit warm frame
    # reuses the store and fetches only bounded visible presentation data.
    case {resident_delta_fetch_range(params.window, params.line_count),
          Window.resident_build(params.window)} do
      {{fetch_first, fetch_count}, _resident_build} ->
        {fetch_first, fetch_count, params.visible_start}

      {nil, %ResidentBuild{}} ->
        count = min(params.visible_rows, max(params.line_count - params.first_line, 1))
        {params.first_line, count, params.visible_start}

      {nil, nil} ->
        {0, params.line_count, params.visible_start}
    end
  end

  defp resolve_fetch_range(%{
         visible_line_map: nil,
         first_line: first_line,
         visible_rows: visible_rows,
         line_count: line_count,
         wrap_on: wrap_on
       }) do
    # Fixed, evenly-split overscan. Wrapped windows ignore these counts
    # (the wrap_on clauses of scroll_overscan_before/after fetch a fixed span);
    # the non-wrapped arming frame renders once at idle before promoting, so
    # velocity scaling bought nothing (#2680).
    overscan_behind = div(@windowed_overscan_rows, 2)
    overscan_ahead = @windowed_overscan_rows - overscan_behind

    {overscan_before, fetch_first} =
      scroll_overscan_before(first_line, wrap_on, overscan_behind)

    overscan_after =
      scroll_overscan_after(first_line, visible_rows, line_count, wrap_on, overscan_ahead)

    fetch_rows = scroll_fetch_rows(visible_rows, overscan_before, overscan_after, wrap_on)
    {fetch_first, fetch_rows, overscan_before}
  end

  defp resolve_fetch_range(%{visible_line_map: entries, full_residence?: false})
       when entries != nil do
    {buf_first, buf_last} = buffer_range_from_entries(entries)
    {buf_first, buf_last - buf_first + 1, 0}
  end

  # The first range the frame's edits changed. The frame fetches it as its own source; the ranges after it
  # ride along as extra sources, so lines between two edits are never read.
  @spec resident_delta_fetch_range(Window.t(), non_neg_integer()) ::
          {non_neg_integer(), pos_integer()} | nil
  defp resident_delta_fetch_range(window, line_count) do
    case resident_delta_ranges(window, line_count) do
      [{first, last} | _rest] -> {first, last - first + 1}
      [] -> nil
    end
  end

  @spec resident_delta_ranges(Window.t(), non_neg_integer()) :: [EditDelta.line_range()]
  defp resident_delta_ranges(window, line_count) do
    deltas = Window.pending_edit_deltas(window)

    if Window.resident_build(window) != nil and deltas != [] do
      deltas
      |> EditDelta.line_splices()
      |> EditDelta.inserted_line_ranges()
      |> EditDelta.clamp_line_ranges(line_count)
    else
      []
    end
  end

  # Reviewed residence ceiling: cap full-document residence at 65_536 rows for
  # resident-store memory and first-build performance. GUI window-content row counts
  # and row-delta count/index fields are u32 on the wire; this policy does not widen residence.
  @resident_store_max_lines 65_536
  @default_resident_store_max_bytes 10_485_760

  # Source limits bound the admission scan. Wrapped panes must also fit the
  # visual row limit after layout.
  @spec resident_source_limit(pid(), non_neg_integer()) :: pos_integer() | nil
  defp resident_source_limit(buffer, line_count) do
    case resident_store_max_lines() do
      max_lines when is_integer(max_lines) and max_lines > 0 ->
        limit = min(max_lines, @resident_store_max_lines)
        if line_count <= limit and buffer_bytes_within_limit?(buffer), do: limit

      _disabled ->
        nil
    end
  end

  @spec buffer_bytes_within_limit?(pid()) :: boolean()
  defp buffer_bytes_within_limit?(buf) do
    Buffer.content_byte_size(buf) <= resident_store_max_bytes()
  catch
    :exit, _ -> false
  end

  @spec resident_store_max_lines() :: non_neg_integer()
  defp resident_store_max_lines do
    Config.get(:resident_store_max_lines)
  catch
    :exit, _ -> 0
  end

  @spec resident_store_max_bytes() :: pos_integer()
  defp resident_store_max_bytes do
    Config.get(:resident_store_max_bytes)
  catch
    :exit, _ -> @default_resident_store_max_bytes
  end

  @spec scroll_overscan_before(non_neg_integer(), boolean(), pos_integer()) ::
          {non_neg_integer(), non_neg_integer()}
  defp scroll_overscan_before(first_line, true, _overscan), do: {0, first_line}

  defp scroll_overscan_before(first_line, false, overscan) do
    count = min(overscan, first_line)
    {count, first_line - count}
  end

  @spec scroll_overscan_after(
          non_neg_integer(),
          pos_integer(),
          non_neg_integer(),
          boolean(),
          pos_integer()
        ) :: non_neg_integer()
  defp scroll_overscan_after(_first_line, _visible_rows, _line_count, true, _overscan), do: 0

  defp scroll_overscan_after(first_line, visible_rows, line_count, false, overscan) do
    rows_after = line_count - first_line - visible_rows
    min(overscan, max(0, rows_after))
  end

  @spec scroll_fetch_rows(pos_integer(), non_neg_integer(), non_neg_integer(), boolean()) ::
          pos_integer()
  defp scroll_fetch_rows(visible_rows, _before, _after, true),
    do: visible_rows * 3

  defp scroll_fetch_rows(visible_rows, before_count, after_count, false),
    do: visible_rows + before_count + after_count

  @spec wrapped_resident_extent(
          Window.t(),
          RenderSnapshot.t(),
          wrap_geometry(),
          boolean(),
          pos_integer() | nil
        ) :: {non_neg_integer() | nil, Window.t()}
  defp wrapped_resident_extent(
         window,
         snapshot,
         {width, oracle, cursor_line} = geometry,
         true,
         limit
       )
       when is_integer(limit) do
    basis = WrapLayout.basis(snapshot, width, oracle, cursor_line)
    key = {snapshot.version, basis, limit}

    case Window.cached_total_visual_rows(window, key) do
      nil ->
        if Window.residence_armed?(window) do
          total = measure_resident_extent(window, snapshot, geometry, basis, limit)
          {total, Window.put_total_visual_rows(window, key, total)}
        else
          {nil, window}
        end

      total ->
        {total, window}
    end
  end

  defp wrapped_resident_extent(window, _snapshot, _geometry, _wrapped, _limit),
    do: {nil, window}

  @spec measure_resident_extent(
          Window.t(),
          RenderSnapshot.t(),
          wrap_geometry(),
          tuple(),
          pos_integer()
        ) :: pos_integer()
  defp measure_resident_extent(window, snapshot, geometry, basis, limit) do
    previous_key = {window.render_cache.last_buf_version, basis, limit}

    case {Window.resident_build(window), Window.cached_total_visual_rows(window, previous_key),
          Window.pending_edit_deltas(window)} do
      {%ResidentBuild{store: store, line_count: old_count}, prior, [_ | _] = deltas}
      when is_integer(prior) and prior <= limit ->
        case spliced_extent(window, store, deltas, snapshot, old_count, geometry) do
          {:ok, change} -> prior + change
          :unmatched -> measure_wrap_chunks(buffer_pid(window), snapshot, geometry, limit, 0, 0)
        end

      _other ->
        measure_wrap_chunks(buffer_pid(window), snapshot, geometry, limit, 0, 0)
    end
  end

  # The change in visual rows from the frame's edits: rows added by the lines each splice inserts, less the
  # rows it removes. `:unmatched` when the splices do not fit the store, so the caller measures from scratch.
  @spec spliced_extent(
          Window.t(),
          ResidentStore.t(),
          [EditDelta.t()],
          RenderSnapshot.t(),
          non_neg_integer(),
          wrap_geometry()
        ) :: {:ok, integer()} | :unmatched
  defp spliced_extent(window, store, deltas, snapshot, old_count, {width, oracle, cursor_line}) do
    source_splices = EditDelta.line_splices(deltas)

    net =
      Enum.reduce(source_splices, 0, fn {_start, delete_count, insert_count}, net ->
        net + insert_count - delete_count
      end)

    removed = removed_visual_rows(store, source_splices)

    if is_integer(removed) and old_count + net == snapshot.line_count do
      added =
        source_splices
        |> EditDelta.inserted_line_ranges()
        |> Enum.reduce(0, fn {first, last}, sum ->
          range =
            fetch_at_revision!(
              buffer_pid(window),
              {snapshot.version, snapshot.change_sequence},
              first,
              last - first + 1
            )

          sum + Enum.sum(WrapLayout.row_counts(range, width, oracle, cursor_line))
        end)

      {:ok, added - removed}
    else
      :unmatched
    end
  end

  # The visual rows the splices delete from the store, or nil when a splice does not land on a known line.
  @spec removed_visual_rows(ResidentStore.t(), [EditDelta.line_splice()]) ::
          non_neg_integer() | nil
  defp removed_visual_rows(store, source_splices) do
    Enum.reduce_while(source_splices, 0, fn {start, delete_count, _insert_count}, sum ->
      case {ResidentStore.visual_rank(store, start),
            ResidentStore.visual_rank(store, start + delete_count)} do
        {old_start, old_stop}
        when is_integer(old_start) and is_integer(old_stop) and old_stop >= old_start ->
          {:cont, sum + old_stop - old_start}

        _unmatched ->
          {:halt, nil}
      end
    end)
  end

  @spec measure_wrap_chunks(
          pid(),
          RenderSnapshot.t(),
          wrap_geometry(),
          pos_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) :: pos_integer()
  defp measure_wrap_chunks(
         buffer,
         snapshot,
         {width, oracle, cursor_line} = geometry,
         limit,
         first,
         total
       ) do
    count = min(128, snapshot.line_count - first)

    range =
      fetch_at_revision!(buffer, {snapshot.version, snapshot.change_sequence}, first, count)

    total = total + Enum.sum(WrapLayout.row_counts(range, width, oracle, cursor_line))
    next = first + count

    if total > limit or next == snapshot.line_count do
      min(total, limit + 1)
    else
      measure_wrap_chunks(buffer, snapshot, geometry, limit, next, total)
    end
  end

  @doc "Builds options for `RenderWindow.settle_scroll_seq/2` from pipeline state."
  @spec settle_scroll_opts(
          state(),
          WindowScroll.t(),
          (non_neg_integer() -> non_neg_integer()) | nil
        ) ::
          keyword()
  def settle_scroll_opts(state, %WindowScroll{} = scroll, max_anchor_offset \\ nil) do
    snapshot = scroll.snapshot
    buffer = buffer_pid(scroll.window)

    [
      fold_map: scroll.window.fold_map,
      wrap_on: scroll.wrap_on,
      change_sequence: snapshot.change_sequence,
      edit_history: Map.get(state.edit_histories, buffer),
      fallback_deltas: scroll.settle_deltas,
      last_text_line: RenderSnapshot.last_text_line(snapshot),
      max_anchor_offset: max_anchor_offset
    ]
  end

  @spec with_settle_deltas(state(), WindowScroll.t()) :: WindowScroll.t()
  defp with_settle_deltas(state, %WindowScroll{} = scroll) do
    last_seq = scroll.window.render_cache.scroll_seq_last_sequence
    cur_seq = scroll.snapshot.change_sequence
    buffer = buffer_pid(scroll.window)
    history = Map.get(state.edit_histories, buffer)

    deltas =
      if is_integer(last_seq) and cur_seq > last_seq and
           EditHistory.bounded_between(history, last_seq, cur_seq) == :unavailable do
        case Buffer.bounded_changes_since(buffer, last_seq) do
          {:ok, _seq, entries} -> entries
          {:reset_required, _seq} -> nil
        end
      end

    %{scroll | settle_deltas: deltas}
  end

  @spec maybe_settle_non_resident(Window.t(), state(), WindowScroll.t()) :: Window.t()
  defp maybe_settle_non_resident(window, _st, %WindowScroll{full_residence: true}), do: window

  defp maybe_settle_non_resident(window, st, %WindowScroll{} = scroll) do
    max_off = if scroll.wrap_on, do: &wrapped_line_max_offset(scroll, &1)
    Window.settle_scroll_seq(window, settle_scroll_opts(st, scroll, max_off))
  end

  @spec wrapped_line_max_offset(WindowScroll.t(), non_neg_integer()) :: non_neg_integer()
  defp wrapped_line_max_offset(%WindowScroll{} = scroll, line) do
    snapshot = scroll.snapshot

    retained =
      retained_wrap_counts(
        scroll.window,
        snapshot,
        scroll.content_w,
        scroll.width_oracle,
        scroll.cursor_line,
        nil
      )

    case Map.get(retained, line) do
      count when is_integer(count) -> max(count - 1, 0)
      nil -> single_line_wrap_max_offset(scroll, snapshot, line)
    end
  end

  @spec single_line_wrap_max_offset(WindowScroll.t(), RenderSnapshot.t(), non_neg_integer()) ::
          non_neg_integer()
  defp single_line_wrap_max_offset(%WindowScroll{} = scroll, snapshot, line) do
    case snapshot_line_text(scroll, snapshot, line) do
      text when is_binary(text) ->
        options = WrapLayout.options(scroll.content_w, scroll.width_oracle, snapshot.options)
        show_invisible? = Map.get(snapshot.options, :show_invisible, false)

        text
        |> WrapLayout.row_count(
          line,
          snapshot.decorations,
          scroll.cursor_line,
          options,
          show_invisible?
        )
        |> Kernel.-(1)
        |> max(0)

      _ ->
        0
    end
  end

  @spec snapshot_line_text(WindowScroll.t(), RenderSnapshot.t(), non_neg_integer()) ::
          String.t() | nil
  defp snapshot_line_text(scroll, snapshot, line) do
    in_snapshot? =
      line >= snapshot.first_line and line < snapshot.first_line + length(snapshot.lines)

    if in_snapshot? do
      Enum.at(snapshot.lines, line - snapshot.first_line)
    else
      List.first(
        fetch_at_revision!(
          buffer_pid(scroll.window),
          {snapshot.version, snapshot.change_sequence},
          line,
          1
        ).lines
      )
    end
  end

  @spec scroll_reset_fingerprint(WindowScroll.t()) :: term()
  defp scroll_reset_fingerprint(%WindowScroll{} = scroll) do
    options = scroll.snapshot.options

    wrap_opts =
      if scroll.wrap_on do
        {
          Map.get(options, :breakindent, true),
          Map.get(options, :linebreak, true),
          Map.get(options, :tab_width, 2)
        }
      end

    {scroll.window.id, buffer_pid(scroll.window), scroll.wrap_on, scroll.full_residence,
     wrap_opts}
  end

  @spec render_reset_fingerprint(WindowScroll.t()) :: term()
  defp render_reset_fingerprint(%WindowScroll{} = scroll) do
    options = scroll.snapshot.options

    {
      scroll.window.id,
      buffer_pid(scroll.window),
      scroll.win_layout.total,
      scroll.win_layout.content,
      scroll.content_w,
      scroll.gutter_w,
      scroll.wrap_on,
      match?(%DisplayMap{}, scroll.visible_line_map),
      scroll.line_number_style,
      scroll.viewport.rows,
      scroll.viewport.cols,
      # A resident window follows its folds with row splices. A windowed one lays its rows out again.
      if(scroll.full_residence, do: nil, else: scroll.window.fold_map),
      # A residence toggle mid-session swaps the row set between viewport-sized
      # and full-document; force a full re-emit so no :patch frame diffs across
      # differently-sized stores.
      scroll.full_residence,
      Map.get(options, :breakindent, true),
      Map.get(options, :linebreak, true),
      Map.get(options, :tab_width, 2),
      WidthOracle.fingerprint(scroll.width_oracle)
    }
  end

  @spec adjust_wrapped_viewport(map()) :: {Viewport.t(), RenderSnapshot.t(), boolean()}
  defp adjust_wrapped_viewport(%{is_active: false} = params) do
    {vp, snap} = detached_wrapped_viewport(params)
    {vp, snap, false}
  end

  defp adjust_wrapped_viewport(%{follow_cursor: false} = params) do
    {vp, snap} = detached_wrapped_viewport(params)
    {vp, snap, false}
  end

  # A cursor that left the fetched lines puts its line at the top. A jump down then stops with the last visual row on
  # the bottom row, as `G` does; a jump up cannot reach past the end.
  defp adjust_wrapped_viewport(
         %{
           snapshot: %RenderSnapshot{first_line: first_line, lines: lines} = snapshot,
           cursor_line: cursor_line
         } = params
       ) do
    cond do
      cursor_line < first_line ->
        {vp, snap} = refetch_wrapped_viewport(Map.merge(params, %{top: cursor_line, offset: 0}))
        {vp, snap, true}

      cursor_line >= first_line + length(lines) ->
        snapshot =
          fetch_at_revision!(
            params.buf,
            {snapshot.version, snapshot.change_sequence},
            cursor_line,
            params.fetch_count
          )

        viewport = Viewport.put_top(params.viewport, cursor_line)

        {vp, snap} =
          follow_wrapped_viewport(
            %{params | viewport: viewport, snapshot: snapshot},
            0,
            :above,
            nil
          )

        {vp, snap, true}

      true ->
        adjust_wrapped_viewport_from_map(params)
    end
  end

  @spec detached_wrapped_viewport(map()) :: {Viewport.t(), RenderSnapshot.t()}
  defp detached_wrapped_viewport(%{
         preserve_anchor?: true,
         viewport: viewport,
         snapshot: snapshot
       }),
       do: {viewport, snapshot}

  defp detached_wrapped_viewport(params), do: present_free_scroll_wrapped_viewport(params)

  @spec layout_anchor(Viewport.t(), non_neg_integer(), boolean(), pos_integer()) ::
          {Viewport.t(), non_neg_integer()}
  defp layout_anchor(viewport, first, true, line_count) when first >= line_count do
    top = line_count - 1
    {Viewport.put_top(viewport, top), top}
  end

  defp layout_anchor(viewport, first, true, _line_count),
    do: {Viewport.source_rows(viewport), first}

  defp layout_anchor(viewport, _first, false, line_count) do
    viewport = Viewport.put_top(viewport, min(viewport.top, max(line_count - 1, 0)))
    {viewport, viewport.top}
  end

  # The frame's row layout of an unwrapped window. A block decoration has no rows in it, and a wrapped window lays
  # its rows out by measuring them, so neither has one.
  @spec frame_row_layout(boolean(), FoldMap.t(), Decorations.t(), non_neg_integer()) ::
          RowLayout.t() | nil
  defp frame_row_layout(true, _fold_map, _decorations, _line_count), do: nil

  defp frame_row_layout(false, fold_map, decorations, line_count) do
    if Decorations.has_block_decorations?(decorations),
      do: nil,
      else: RowLayout.new(fold_map, decorations, line_count)
  end

  # A resident unwrapped window. Its stored top names a visible line and a row of that line's display group; the
  # frame's layout turns it into the rank of the top row. The cursor is followed and the end of the file clamped in
  # rows, because virtual rows and closed folds make rows and lines differ, and the result is stored back as a line
  # and a row in its group. Ranks are never stored. With one row per line every step is the line arithmetic a plain
  # window has always had, and a frame that moves nothing stores the same top again.
  #
  # Returns the viewport, the line of the top row's group, no display map, and the top row's rank.
  @spec resident_row_anchor(
          Viewport.t(),
          {RowLayout.t(), FoldMap.t()},
          {non_neg_integer(), boolean()},
          non_neg_integer()
        ) :: {Viewport.t(), non_neg_integer(), nil, non_neg_integer(), boolean()}
  defp resident_row_anchor(viewport, {layout, fold_map}, {cursor_line, follow?}, scroll_margin) do
    stored = RowLayout.top_rank(layout, viewport, fold_map)

    followed =
      if follow?,
        do:
          follow_rank(viewport, stored, RowLayout.line_rank(layout, cursor_line), scroll_margin),
        else: stored

    rank =
      Viewport.settle_followed_top(
        stored,
        followed,
        RowLayout.total_rows(layout),
        Viewport.content_rows(viewport)
      )

    viewport = RowLayout.put_top_rank(layout, viewport, fold_map, rank)

    first_line =
      case RowLayout.row_at(layout, rank) do
        {line, _group_row} -> line
        nil -> 0
      end

    reanchored? = follow? and followed != stored and rank != stored
    {viewport, first_line, nil, rank, reanchored?}
  end

  # The top rank that keeps the cursor's row inside the scroll margin: the rule `Viewport.scroll_to_cursor/3` applies
  # to lines, applied to ranks.
  @spec follow_rank(Viewport.t(), non_neg_integer(), non_neg_integer(), non_neg_integer()) ::
          non_neg_integer()
  defp follow_rank(viewport, rank, cursor_rank, scroll_margin) do
    viewport
    |> Viewport.put_top(rank)
    |> Viewport.scroll_to_cursor({cursor_rank, 0}, scroll_margin)
    |> Map.fetch!(:top)
  end

  @doc """
  Returns true when an unwrapped pane laid out as `layout` is within the limits full residence is admitted by: the
  buffer's lines and bytes, and the layout's rows.

  Input that moves a pane's top must agree with the scroll stage on this. A resident pane can be anchored on any row
  of a line's display group; a windowed one draws from the first row of a group, so its top moves by lines.
  """
  @spec unwrapped_residence?(pid(), RowLayout.t()) :: boolean()
  def unwrapped_residence?(buffer, %RowLayout{} = layout) when is_pid(buffer),
    do:
      rows_within_limit?(layout) and
        resident_source_limit(buffer, RowLayout.line_count(layout)) != nil

  # A resident store holds a row for every line, hidden or not, so the limit counts the store's rows.
  @spec rows_within_limit?(RowLayout.t() | nil) :: boolean()
  defp rows_within_limit?(%RowLayout{} = layout),
    do: RowLayout.store_rows(layout) <= @resident_store_max_lines

  defp rows_within_limit?(nil), do: false

  # Validate a detached anchor against the current composition, not the old wheel echo. A scroll may leave it past the
  # end of the file, as far as the last visual row at the top, and it stays there. An edit that removed the lines at
  # and after the top moves it to the last line.
  @spec present_free_scroll_wrapped_viewport(map()) :: {Viewport.t(), RenderSnapshot.t()}
  defp present_free_scroll_wrapped_viewport(%{
         window: window,
         viewport: viewport,
         snapshot: %RenderSnapshot{first_line: first_line} = snapshot,
         buf: buf,
         cursor_line: cursor_line,
         content_w: width,
         oracle: oracle,
         preview: preview
       }) do
    # A top past the last line measures the last line instead.
    measured =
      if first_line < snapshot.line_count,
        do: snapshot,
        else:
          fetch_at_revision!(
            buf,
            {snapshot.version, snapshot.change_sequence},
            max(snapshot.line_count - 1, 0),
            1
          )

    retained = retained_wrap_counts(window, measured, width, oracle, cursor_line, preview)

    counts =
      measured
      |> wrapped_visible_counts(width, oracle, cursor_line, preview, retained)
      |> List.to_tuple()

    {viewport, _shows_last_row?} =
      Viewport.scroll_visual_rows(
        viewport,
        0,
        snapshot.line_count,
        &elem(counts, &1 - measured.first_line),
        {RenderSnapshot.last_text_line(snapshot), 0}
      )

    top = viewport.top

    snapshot =
      if top == first_line,
        do: snapshot,
        else:
          fetch_at_revision!(
            buf,
            {snapshot.version, snapshot.change_sequence},
            top,
            snapshot.line_count - top
          )

    {viewport, snapshot}
  end

  defp retained_wrap_counts(window, snapshot, width, oracle, cursor_line, nil) do
    TextPresentation.matching_wrap_counts(
      Window.text_presentation(window),
      buffer_pid(window),
      snapshot.version,
      snapshot.change_sequence,
      WrapLayout.basis(snapshot, width, oracle, cursor_line)
    )
  end

  defp retained_wrap_counts(_window, _snapshot, _width, _oracle, _cursor_line, _preview), do: %{}

  @spec wrapped_visible_counts(
          RenderSnapshot.t(),
          pos_integer(),
          WidthOracle.t(),
          non_neg_integer(),
          state() | nil,
          WrapLayout.counts()
        ) :: [pos_integer()]
  defp wrapped_visible_counts(snapshot, width, oracle, cursor_line, preview, retained) do
    {lines, _matches} =
      SearchHighlight.maybe_substitute_preview(
        preview,
        snapshot.lines,
        snapshot.first_line,
        snapshot
      )

    WrapLayout.row_counts(snapshot, width, oracle, cursor_line, lines, retained)
  end

  @spec adjust_wrapped_viewport_from_map(map()) :: {Viewport.t(), RenderSnapshot.t(), boolean()}
  defp adjust_wrapped_viewport_from_map(
         %{
           viewport: viewport,
           snapshot: %RenderSnapshot{first_line: first_line, lines: lines} = snapshot,
           cursor_line: cursor_line,
           cursor_byte_col: cursor_byte_col,
           content_w: content_w,
           visible_rows: visible_rows,
           scroll_margin: scroll_margin,
           oracle: oracle
         } = params
       ) do
    cursor_idx = cursor_line - first_line

    cursor_visual_row =
      if cursor_byte_col == 0 do
        0
      else
        text = Enum.fetch!(lines, cursor_idx)

        [rows] =
          WrapMap.compute(
            [text],
            content_w,
            WrapLayout.options(content_w, oracle, snapshot.options)
          )

        {index, _row} = WrapMap.row_at_byte(rows, cursor_byte_col)
        index
      end

    {rows_before_cursor, top_count, counts} = cursor_wrap_geometry(params, snapshot, cursor_idx)
    cursor_abs = rows_before_cursor + cursor_visual_row
    effective_margin = min(scroll_margin, div(visible_rows - 1, 2))
    current_start = min(viewport.visual_row_offset, top_count - 1)

    desired_start =
      desired_visual_start(current_start, cursor_abs, visible_rows, effective_margin)

    delta = desired_start - current_start

    if delta == 0 do
      {Viewport.put_top_visual(viewport, first_line, current_start, top_count), snapshot, false}
    else
      {vp, snap} = follow_wrapped_viewport(params, delta, :anchor, counts)
      {vp, snap, true}
    end
  end

  # Only the ranks up to the cursor matter until the anchor actually moves. A resident store already indexes the composed rows.
  @spec cursor_wrap_geometry(map(), RenderSnapshot.t(), non_neg_integer()) ::
          {non_neg_integer(), pos_integer(), ResidentStore.t() | tuple()}
  defp cursor_wrap_geometry(params, snapshot, cursor_idx) do
    %{window: window, content_w: width, oracle: oracle, cursor_line: line} = params
    buffer = buffer_pid(window)
    basis = WrapLayout.basis(snapshot, width, oracle, line)
    %{version: version, change_sequence: sequence, first_line: first} = snapshot

    # Highlight boundaries can change where inline text lands without changing the buffer's decoration version.
    reusable? =
      is_nil(params.preview) and not Decorations.has_virtual_texts?(snapshot.decorations)

    case Window.text_presentation(window) do
      %TextPresentation{
        buffer: ^buffer,
        source_version: ^version,
        source_sequence: ^sequence,
        identity: {:wrapped_resident, ^basis, _, _},
        rows: {:resident, store}
      }
      when is_integer(sequence) and reusable? ->
        {start, top_count} = ResidentStore.line_extent(store, first)
        {ResidentStore.visual_rank(store, line) - start, top_count, store}

      _ ->
        counts = measure_wrapped_rows(params, snapshot)
        before = counts |> Tuple.to_list() |> Enum.take(cursor_idx) |> Enum.sum()
        {before, elem(counts, 0), counts}
    end
  end

  # Moves a followed wrapped view `delta` display rows from its anchor, the first fetched line, and stops it with the
  # last visual row on the bottom row unless a scroll already put the view past there (`Viewport.follow_visual_rows/5`).
  # `counts` holds the visual rows of the fetched lines, or nil to measure them.
  @spec follow_wrapped_viewport(
          map(),
          integer(),
          :anchor | :above,
          ResidentStore.t() | tuple() | nil
        ) ::
          {Viewport.t(), RenderSnapshot.t()}
  defp follow_wrapped_viewport(params, delta, :anchor, %ResidentStore{} = store) do
    %{snapshot: snapshot, viewport: viewport} = params

    count = fn line ->
      {_rank, rows} = ResidentStore.line_extent(store, line)
      rows
    end

    viewport =
      Viewport.put_top_visual(
        viewport,
        snapshot.first_line,
        viewport.visual_row_offset,
        count.(snapshot.first_line)
      )

    {followed, _} = Viewport.follow_visual_rows(viewport, delta, snapshot.line_count, count)

    if followed.top == snapshot.first_line do
      {followed, snapshot}
    else
      {followed, fetch_wrapped_top(params, followed.top)}
    end
  end

  defp follow_wrapped_viewport(
         %{
           viewport: viewport,
           snapshot: %RenderSnapshot{first_line: first_line, line_count: line_count} = snapshot,
           buf: buf,
           visible_rows: visible_rows
         } = params,
         delta,
         from,
         counts
       ) do
    # Every line is at least one row, so these lines hold the shift and the rows the view shows after it.
    needed = min(max(delta, 0) + visible_rows + 2, line_count - first_line)

    measure = fn first, count ->
      measure_wrapped_rows(
        params,
        fetch_at_revision!(buf, {snapshot.version, snapshot.change_sequence}, first, count)
      )
    end

    counts =
      if is_tuple(counts) and tuple_size(counts) >= needed,
        do: counts,
        else: measure.(first_line, needed)

    # After a jump down, stopping at the bottom row may move the view back up to a page above the fetched lines, but
    # only when they reach the end. From the anchor it stops at or below the anchor, so the fetched lines suffice.
    base =
      if from == :above and first_line + tuple_size(counts) >= line_count,
        do: max(first_line - visible_rows, 0),
        else: first_line

    counts =
      if base < first_line,
        do:
          List.to_tuple(Tuple.to_list(measure.(base, first_line - base)) ++ Tuple.to_list(counts)),
        else: counts

    top_count = elem(counts, first_line - base)

    {followed, _shows_last_row?} =
      viewport
      |> Viewport.put_top_visual(first_line, viewport.visual_row_offset, top_count)
      |> Viewport.follow_visual_rows(delta, line_count, &elem(counts, &1 - base), from)

    if followed.top == first_line do
      {followed, snapshot}
    else
      refetch_wrapped_viewport(
        Map.merge(params, %{
          viewport: followed,
          top: followed.top,
          offset: followed.visual_row_offset
        })
      )
    end
  end

  # The visual rows of each fetched line, measured as the store lays them out: with inline decorations, conceals and
  # a live substitution preview.
  @spec measure_wrapped_rows(map(), RenderSnapshot.t()) :: tuple()
  defp measure_wrapped_rows(
         %{
           window: window,
           cursor_line: cursor_line,
           content_w: width,
           oracle: oracle,
           preview: preview
         },
         snapshot
       ) do
    retained = retained_wrap_counts(window, snapshot, width, oracle, cursor_line, preview)

    snapshot
    |> wrapped_visible_counts(width, oracle, cursor_line, preview, retained)
    |> List.to_tuple()
  end

  @spec fetch_wrapped_top(map(), non_neg_integer()) :: RenderSnapshot.t()
  defp fetch_wrapped_top(%{buf: buf, snapshot: prior, fetch_count: count}, top) do
    fetch_at_revision!(buf, {prior.version, prior.change_sequence}, top, count)
  end

  @spec refetch_wrapped_viewport(map()) :: {Viewport.t(), RenderSnapshot.t()}
  defp refetch_wrapped_viewport(
         %{
           viewport: viewport,
           snapshot: prior_snapshot,
           top: top,
           offset: offset,
           content_w: content_w,
           oracle: oracle
         } = params
       ) do
    snapshot = fetch_wrapped_top(params, top)

    top_count =
      WrapMap.count_rows(
        List.first(snapshot.lines, ""),
        content_w,
        WrapLayout.options(content_w, oracle, prior_snapshot.options)
      )

    viewport = Viewport.put_top_visual(viewport, top, offset, top_count)
    {viewport, snapshot}
  end

  @spec desired_visual_start(
          non_neg_integer(),
          non_neg_integer(),
          pos_integer(),
          non_neg_integer()
        ) ::
          non_neg_integer()
  defp desired_visual_start(current_start, cursor_abs, _visible_rows, margin)
       when cursor_abs < current_start + margin do
    if current_start > 0 and cursor_abs >= current_start do
      current_start
    else
      max(cursor_abs - margin, 0)
    end
  end

  defp desired_visual_start(current_start, cursor_abs, visible_rows, margin)
       when cursor_abs >= current_start + visible_rows - margin do
    max(cursor_abs - visible_rows + 1 + margin, 0)
  end

  defp desired_visual_start(current_start, _cursor_abs, _visible_rows, _margin), do: current_start

  @spec maybe_scroll_active_window_to_cursor(
          Viewport.t(),
          non_neg_integer(),
          non_neg_integer(),
          boolean(),
          boolean(),
          non_neg_integer()
        ) :: Viewport.t()
  defp maybe_scroll_active_window_to_cursor(
         viewport,
         _visible_cursor_line,
         _scroll_margin,
         false,
         _wrap_on,
         _total_visible_lines
       ),
       do: viewport

  defp maybe_scroll_active_window_to_cursor(
         viewport,
         _visible_cursor_line,
         _scroll_margin,
         true,
         true,
         _total_visible_lines
       ) do
    viewport
  end

  defp maybe_scroll_active_window_to_cursor(
         viewport,
         visible_cursor_line,
         scroll_margin,
         true,
         false,
         total_visible_lines
       ) do
    saved_left = viewport.left

    # Following the cursor stops with the last line on the bottom row (scroll_to_cursor applies scroll_margin without
    # knowing the buffer length), and keeps a top a scroll put past the end. The wrap path clamps separately.
    followed = Viewport.scroll_to_cursor(viewport, {visible_cursor_line, 0}, scroll_margin)

    top =
      Viewport.settle_followed_top(
        viewport.top,
        followed.top,
        total_visible_lines,
        Viewport.content_rows(viewport)
      )

    if top == viewport.top do
      viewport
    else
      followed
      |> Viewport.put_top(top)
      |> Map.put(:left, saved_left)
    end
  end

  @spec fetch_decorations(state(), Window.t(), RenderSnapshot.t()) :: Decorations.t()
  defp fetch_decorations(state, window, snapshot) do
    buf = buffer_pid(window)
    decorations = BufferDecorations.compose_window(state, window, snapshot)

    Minga.Telemetry.execute(
      [:minga, :render, :decorations],
      %{decorations_visited: decoration_count(decorations)},
      %{buffer: buf}
    )

    decorations
  end

  @spec decoration_count(Decorations.t()) :: non_neg_integer()
  defp decoration_count(%Decorations{} = decorations) do
    Decorations.highlight_count(decorations) + length(decorations.virtual_texts) +
      length(decorations.annotations) + length(decorations.fold_regions) +
      length(decorations.block_decorations) + length(decorations.conceal_ranges)
  end

  @spec buffer_range_from_entries(nonempty_list(DisplayMap.entry())) ::
          {non_neg_integer(), non_neg_integer()}
  defp buffer_range_from_entries([{first, _kind} | rest]) do
    last = Enum.reduce(rest, first, fn {line, _kind}, _previous -> line end)
    {first, last}
  end

  # Relative and hybrid numbers depend on the cursor line. Mark full
  # invalidation for classification, but keep the retained content.
  @spec detect_gutter_invalidation(Window.t(), non_neg_integer(), atom()) :: Window.t()
  defp detect_gutter_invalidation(window, cursor_line, line_number_style) do
    old_cursor = window.render_cache.last_cursor_line

    if old_cursor >= 0 and old_cursor != cursor_line and line_number_style in [:relative, :hybrid],
      do: Window.mark_fully_dirty(window),
      else: window
  end

  @spec buffer_pid(Window.t()) :: pid()
  defp buffer_pid(%Window{content: {:buffer, buffer}}), do: buffer

  @spec gutter_dimensions(state(), pid(), atom(), non_neg_integer()) ::
          {boolean(), non_neg_integer()}
  defp gutter_dimensions(_state, _buf, line_number_style, line_count) do
    {true, Gutter.total_width(line_number_style, line_count)}
  end

  # An unwrapped frame can fetch only the edited lines. Its atomic observation holds
  # the caret's text separately when the caret sits outside that slice.
  @spec cursor_source_text(RenderSnapshot.t(), non_neg_integer(), boolean()) :: String.t()
  defp cursor_source_text(
         %RenderSnapshot{
           first_line: first_line,
           lines: lines,
           cursor: {cursor_line, _col},
           cursor_text: text
         },
         cursor_line,
         false
       )
       when is_binary(text) do
    if cursor_line < first_line, do: text, else: Enum.at(lines, cursor_line - first_line, text)
  end

  defp cursor_source_text(
         %RenderSnapshot{first_line: first_line, lines: lines},
         cursor_line,
         _wrap
       ),
       do: cursor_line_text(lines, cursor_line, first_line)

  # A frame with no edit fetches as many lines as the pane has rows, from its first line. With a closed fold on
  # screen the cursor's line can be past that range though its row is in view. Its text is then read from the
  # store's row for the line. The store is current only on a frame with no edit, so a frame with edits never reads
  # it; its snapshot carries the cursor's text itself.
  @spec folded_cursor_text(
          String.t(),
          RenderSnapshot.t(),
          Window.t(),
          boolean(),
          non_neg_integer()
        ) ::
          String.t()
  defp folded_cursor_text(text, _snapshot, _window, false, _cursor_line), do: text

  defp folded_cursor_text(
         text,
         %RenderSnapshot{first_line: first, lines: lines},
         window,
         true,
         cursor_line
       ) do
    in_slice? = cursor_line >= first and cursor_line < first + length(lines)

    if in_slice? or text != "" or Window.pending_edit_deltas(window) != [] do
      text
    else
      stored_line_text(Window.resident_build(window), cursor_line, text)
    end
  end

  @spec stored_line_text(ResidentBuild.t() | nil, non_neg_integer(), String.t()) :: String.t()
  defp stored_line_text(%ResidentBuild{store: store}, line, default) do
    case ResidentStore.source_row(store, line) do
      {:ok, row} -> row.source_text
      :error -> default
    end
  end

  defp stored_line_text(nil, _line, default), do: default

  @spec cursor_line_text([String.t()], non_neg_integer(), non_neg_integer()) :: String.t()
  defp cursor_line_text(lines, cursor_line, first_line) do
    index = cursor_line - first_line

    if index >= 0 do
      case Enum.fetch(lines, index) do
        {:ok, line} -> line
        :error -> ""
      end
    else
      ""
    end
  end
end
