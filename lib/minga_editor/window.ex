defmodule MingaEditor.Window do
  @moduledoc """
  A window is a viewport into a buffer.

  Each window holds a reference to a buffer process and its own independent
  viewport (scroll position and dimensions). Multiple windows can reference
  the same buffer; edits in one are visible in all.

  `render_cache` contains only bounded input-domain observations. Durable
  render state is owned by `MingaEditor.Renderer.State`.
  """

  alias Minga.Buffer
  alias Minga.Buffer.{ChangeLog, Cursor, CursorShift, EditDelta}
  alias MingaEditor.FoldMap
  alias MingaEditor.JumpList
  alias Minga.Editing.Fold.Range, as: FoldRange
  alias MingaEditor.Viewport
  alias MingaEditor.Window.Content
  alias MingaEditor.Window.RenderCache
  alias MingaEditor.Window.ScrollVelocity
  alias MingaEditor.UI.Popup.Active, as: PopupActive

  @typedoc "Unique identifier for a window."
  @type id :: pos_integer()

  @type t :: %__MODULE__{
          id: id(),
          accessibility_generation: pos_integer(),
          content: Content.t(),
          viewport: Viewport.t(),
          content_fit: {pos_integer(), pos_integer()} | nil,
          row_fit: {pos_integer(), pos_integer(), boolean(), pos_integer()} | nil,
          cursor: Buffer.position(),
          cursor_sequence: ChangeLog.sequence() | nil,
          last_jump_pos: Buffer.position() | nil,
          jump_list: JumpList.t(),
          pinned: boolean(),
          launched_from: id() | nil,
          fills_editor: boolean(),
          fold_map: FoldMap.t(),
          extension_fold_ranges: [FoldRange.t()],
          suspended_folds: [FoldRange.t()],
          popup_meta: PopupActive.t() | nil,
          render_cache: RenderCache.t(),
          scroll_velocity: ScrollVelocity.t(),
          scroll_detach_cursor: Buffer.position() | nil,
          scroll_echo_anchor: Viewport.scroll_anchor() | nil,
          authoritative_scroll_seq: non_neg_integer(),
          scroll_ack: non_neg_integer(),
          fold_generation: non_neg_integer(),
          horizontal_pan_ack: non_neg_integer()
        }

  @enforce_keys [:id, :content, :viewport]
  defstruct [
    :id,
    :content,
    :viewport,
    :launched_from,
    :content_fit,
    :row_fit,
    accessibility_generation: 0,
    cursor: {0, 0},
    cursor_sequence: nil,
    last_jump_pos: nil,
    jump_list: %JumpList{},
    pinned: false,
    fills_editor: false,
    fold_map: %FoldMap{folds: []},
    extension_fold_ranges: [],
    suspended_folds: [],
    popup_meta: nil,
    render_cache: %RenderCache{
      viewport_top: 0,
      viewport_left: 0,
      cursor_line: 0,
      cursor_col: 0,
      buffer_version: 0
    },
    scroll_velocity: %ScrollVelocity{},
    scroll_detach_cursor: nil,
    scroll_echo_anchor: nil,
    authoritative_scroll_seq: 0,
    scroll_ack: 0,
    fold_generation: 0,
    horizontal_pan_ack: 0
  ]

  @doc "Creates a new window with the given id, buffer, and viewport dimensions."
  @spec new(id(), pid(), pos_integer(), pos_integer()) :: t()
  def new(id, buffer, rows, cols)
      when is_integer(id) and id > 0 and is_pid(buffer) and
             is_integer(rows) and rows > 0 and is_integer(cols) and cols > 0 do
    %__MODULE__{
      id: id,
      accessibility_generation: new_accessibility_generation(),
      content: Content.buffer(buffer),
      viewport: Viewport.new(rows, cols)
    }
  end

  @doc "Creates a pane showing an exact conversation, beside its launching pane."
  @spec new_agent_chat(id(), String.t(), Viewport.t(), id() | nil) :: t()
  def new_agent_chat(id, session_id, %Viewport{} = viewport, launching_id)
      when is_binary(session_id) do
    %__MODULE__{
      id: id,
      accessibility_generation: new_accessibility_generation(),
      content: Content.agent_chat(session_id),
      viewport: Viewport.new(viewport.rows, viewport.cols),
      launched_from: launching_id,
      pinned: true
    }
  end

  @doc "Records the pane a conversation returns to when it closes."
  @spec set_launched_from(t(), id()) :: t()
  def set_launched_from(%__MODULE__{} = window, launching_id)
      when is_integer(launching_id) and launching_id > 0,
      do: %{window | launched_from: launching_id}

  @doc "Makes the pane cover the whole editor area while it has focus. The other panes stay in the tree, hidden, until focus leaves."
  @spec fill_editor(t()) :: t()
  def fill_editor(%__MODULE__{} = window), do: %{window | fills_editor: true}

  @doc "Returns a pane that filled the editor to its place among the others."
  @spec tile(t()) :: t()
  def tile(%__MODULE__{} = window), do: %{window | fills_editor: false}

  @doc "Creates a peek as a separate semantic window."
  @spec new_subagent_peek(id(), Content.peek_ref(), Viewport.t()) :: t()
  def new_subagent_peek(id, ref, %Viewport{} = viewport) do
    %__MODULE__{
      id: id,
      content: Content.subagent_peek(ref),
      viewport: Viewport.new(viewport.rows, viewport.cols),
      accessibility_generation: new_accessibility_generation(),
      pinned: true
    }
  end

  @doc "Changes the child shown in this peek without moving the pane."
  @spec show_subagent(t(), Content.peek_ref()) :: t()
  def show_subagent(%__MODULE__{content: {:subagent_peek, ref}} = window, ref), do: window

  def show_subagent(
        %__MODULE__{content: {:subagent_peek, {parent, _old}}} = window,
        {parent, _new} = ref
      ) do
    %{
      window
      | content: Content.subagent_peek(ref),
        accessibility_generation: new_accessibility_generation()
    }
  end

  @doc "Creates a new window showing the zero-buffers launchpad surface (#2689)."
  @spec new_empty_state(id(), pos_integer(), pos_integer()) :: t()
  def new_empty_state(id, rows, cols)
      when is_integer(id) and id > 0 and is_integer(rows) and rows > 0 and is_integer(cols) and
             cols > 0 do
    %__MODULE__{
      id: id,
      accessibility_generation: new_accessibility_generation(),
      content: Content.empty(),
      viewport: Viewport.new(rows, cols)
    }
  end

  @doc """
  Switches the window to the zero-buffers launchpad surface (#2689).

  The window stays open (the window tree never drops its last leaf); only
  its content changes, mirroring how agent chat panes host non-buffer
  content. Any cached buffer rendering is invalidated.
  """
  @spec show_empty_state(t()) :: t()
  def show_empty_state(%__MODULE__{content: {:empty, :semantic}} = window), do: window

  def show_empty_state(%__MODULE__{} = window) do
    %{
      window
      | content: Content.empty(),
        accessibility_generation: new_accessibility_generation(),
        content_fit: nil,
        row_fit: nil
    }
  end

  @doc "Shows a different buffer without retaining the previous buffer's cursor or folds."
  @spec show_buffer(t(), pid()) :: t()
  def show_buffer(%__MODULE__{content: {:buffer, buffer}} = window, buffer), do: window

  def show_buffer(%__MODULE__{} = window, buffer) when is_pid(buffer) do
    %{
      window
      | content: Content.buffer(buffer),
        accessibility_generation: new_accessibility_generation(),
        cursor: {0, 0},
        cursor_sequence: nil,
        content_fit: nil,
        row_fit: nil,
        fold_map: FoldMap.new(),
        extension_fold_ranges: [],
        suspended_folds: []
    }
  end

  @doc "Creates a new window with the given id, buffer, viewport dimensions, and cursor position."
  @spec new(id(), pid(), pos_integer(), pos_integer(), Buffer.position()) :: t()
  def new(id, buffer, rows, cols, cursor)
      when is_integer(id) and id > 0 and is_pid(buffer) and
             is_integer(rows) and rows > 0 and is_integer(cols) and cols > 0 and
             is_tuple(cursor) do
    %__MODULE__{
      id: id,
      accessibility_generation: new_accessibility_generation(),
      content: Content.buffer(buffer),
      viewport: Viewport.new(rows, cols),
      cursor: cursor
    }
  end

  @doc "Returns the durable accessibility generation for this pane content."
  @spec accessibility_generation(t()) :: pos_integer()
  def accessibility_generation(%__MODULE__{accessibility_generation: generation}), do: generation

  @doc "Binds the pane-generation source to this editor owner."
  @spec bind_generation_allocator((-> pos_integer())) :: :ok
  def bind_generation_allocator(allocator) when is_function(allocator, 0) do
    Process.put({__MODULE__, :generation_allocator}, allocator)
    :ok
  end

  @spec new_accessibility_generation() :: pos_integer()
  defp new_accessibility_generation do
    case Process.get({__MODULE__, :generation_allocator}) do
      nil -> :erlang.unique_integer([:positive, :monotonic])
      allocator -> allocator.()
    end
  end

  @doc "Remembers the buffer cursor at the edit sequence observed when the window was active."
  @spec remember_cursor(t(), Cursor.checkpoint()) :: t()
  def remember_cursor(%__MODULE__{} = window, {cursor, sequence}),
    do: %{window | cursor: cursor, cursor_sequence: sequence}

  @doc "Copies the source pane's navigation history into a new split."
  @spec inherit_navigation(t(), t()) :: t()
  def inherit_navigation(%__MODULE__{} = window, %__MODULE__{} = source) do
    %{window | jump_list: source.jump_list, last_jump_pos: source.last_jump_pos}
  end

  @doc "Records where a jump started, including a jump between buffers."
  @spec record_jump(t(), pid(), Buffer.position()) :: t()
  def record_jump(%__MODULE__{} = window, buffer, pos) when is_pid(buffer) do
    %{window | last_jump_pos: pos, jump_list: JumpList.record(window.jump_list, buffer, pos)}
  end

  @doc "Sets the previous-context mark for this pane."
  @spec set_last_jump_pos(t(), Buffer.position() | nil) :: t()
  def set_last_jump_pos(%__MODULE__{} = window, pos), do: %{window | last_jump_pos: pos}

  @doc "Installs this pane's jump list after a walk through it."
  @spec walk_jump_list(t(), JumpList.t()) :: t()
  def walk_jump_list(%__MODULE__{} = window, %JumpList{} = jump_list),
    do: %{window | jump_list: jump_list}

  @doc "Carries an inactive window's saved cursor through an edit it has not yet seen."
  @spec follow_cursor_edit(t(), CursorShift.t() | nil, ChangeLog.sequence()) :: t()
  def follow_cursor_edit(%__MODULE__{cursor_sequence: seen} = window, _shift, sequence)
      when is_integer(seen) and sequence <= seen,
      do: window

  def follow_cursor_edit(%__MODULE__{} = window, shift, sequence),
    do: remember_cursor(window, {CursorShift.move(shift, window.cursor), sequence})

  @doc """
  Updates the viewport dimensions for this window and keeps its scroll position.

  A frontend reports its grid again whenever its row fit or chrome changes, so a resize keeps the committed top line.
  """
  @spec resize(t(), non_neg_integer(), non_neg_integer(), boolean() | nil) :: t()
  def resize(window, rows, cols, label_visible? \\ nil)

  def resize(%__MODULE__{content_fit: {cols, rows}} = window, _rows, _cols, _label_visible?),
    do: set_viewport(window, Viewport.fit_content(window.viewport, cols, rows))

  def resize(
        %__MODULE__{row_fit: {cols, rows, fit_label?, measured_rows}} = window,
        rows,
        cols,
        label_visible?
      )
      when is_integer(rows) and rows > 0 and is_integer(cols) and cols > 0 and
             (is_nil(label_visible?) or fit_label? == label_visible?) do
    set_viewport(window, Viewport.fit_content(window.viewport, cols, measured_rows))
  end

  def resize(%__MODULE__{} = window, rows, cols, _label_visible?)
      when is_integer(rows) and rows > 0 and is_integer(cols) and cols > 0 do
    %{window | row_fit: nil}
    |> set_viewport(Viewport.resize(window.viewport, rows, cols))
  end

  # When a window is squeezed to zero dimensions (e.g., terminal resized
  # too small with splits active), clamp to 1x1 to avoid downstream crashes.
  def resize(%__MODULE__{} = window, rows, cols, label_visible?)
      when is_integer(rows) and is_integer(cols) do
    resize(window, max(rows, 1), max(cols, 1), label_visible?)
  end

  @doc "Installs the frontend-measured content fit for this pane, retaining its scroll anchor."
  @spec report_content_fit(t(), pos_integer(), pos_integer()) :: t()
  def report_content_fit(%__MODULE__{content_fit: {cols, rows}} = window, cols, rows),
    do: window

  def report_content_fit(%__MODULE__{} = window, cols, rows)
      when cols > 0 and rows > 0 do
    viewport =
      window.viewport
      |> Viewport.resize(rows, cols)
      |> Viewport.fit_content(cols, rows)

    %{window | content_fit: {cols, rows}, viewport: viewport}
  end

  @doc """
  Installs the frontend-measured vertical row capacity for this pane, keyed on the
  allocated content dimensions and split-header visibility so stale measurements invalidate.
  """
  @spec report_row_fit(t(), pos_integer(), pos_integer(), boolean(), pos_integer()) :: t()
  def report_row_fit(
        %__MODULE__{row_fit: {cols, rows, label_visible?, measured_rows}} = window,
        cols,
        rows,
        label_visible?,
        measured_rows
      ),
      do: window

  def report_row_fit(%__MODULE__{} = window, cols, rows, label_visible?, measured_rows)
      when cols > 0 and rows > 0 and is_boolean(label_visible?) and measured_rows > 0 do
    viewport =
      window.viewport
      |> Viewport.resize(measured_rows, cols)
      |> Viewport.fit_content(cols, measured_rows)

    %{window | row_fit: {cols, rows, label_visible?, measured_rows}, viewport: viewport}
  end

  @doc "Fits content using the measured pane metrics when present, otherwise the allocated grid."
  @spec fit_content(
          %{
            required(:viewport) => Viewport.t(),
            required(:content_fit) => {pos_integer(), pos_integer()} | nil,
            optional(:row_fit) => {pos_integer(), pos_integer(), boolean(), pos_integer()} | nil,
            optional(atom()) => term()
          },
          pos_integer(),
          pos_integer(),
          boolean() | nil
        ) :: Viewport.t()
  def fit_content(window, width, height, label_visible? \\ nil)

  def fit_content(%{content_fit: {cols, rows}, viewport: viewport}, _width, _height, _label),
    do: Viewport.fit_content(viewport, cols, rows)

  def fit_content(
        %{row_fit: {width, height, fit_label?, measured_rows}, viewport: viewport},
        width,
        height,
        label_visible?
      )
      when is_nil(label_visible?) or fit_label? == label_visible?,
      do: Viewport.fit_content(viewport, width, measured_rows)

  def fit_content(%{viewport: viewport}, width, height, _label_visible?),
    do: Viewport.fit_content(viewport, width, height)

  # ── Scroll helpers ──────────────────────────────────────────────────────────

  @doc "Sets the window cursor."
  @spec set_cursor(t(), Buffer.position()) :: t()
  def set_cursor(%__MODULE__{} = window, {line, col} = cursor)
      when is_integer(line) and line >= 0 and is_integer(col) and col >= 0,
      do: %{window | cursor: cursor, cursor_sequence: nil}

  @doc "Stores the computed viewport for this window."
  @spec set_viewport(t(), Viewport.t()) :: t()
  def set_viewport(%__MODULE__{} = window, %Viewport{} = viewport) do
    %{window | viewport: viewport}
  end

  @doc "Commits bounded viewport/cursor input metadata from an accepted render."
  @spec observe_render(
          t(),
          Viewport.t(),
          non_neg_integer(),
          {:reanchored, non_neg_integer()} | nil
        ) :: t()
  def observe_render(window, viewport, buffer_version, reanchor \\ nil)

  def observe_render(%__MODULE__{} = window, %Viewport{} = viewport, buffer_version, reanchor) do
    {cursor_line, cursor_col} = window.cursor

    window = %{
      window
      | viewport: viewport,
        render_cache:
          RenderCache.new(
            viewport.top,
            viewport.left,
            cursor_line,
            cursor_col,
            buffer_version
          )
    }

    case reanchor do
      {:reanchored, new_auth_seq} when new_auth_seq > window.authoritative_scroll_seq ->
        %{
          window
          | authoritative_scroll_seq: new_auth_seq,
            scroll_detach_cursor: nil,
            scroll_echo_anchor: nil,
            scroll_velocity: ScrollVelocity.new()
        }

      _ ->
        window
    end
  end

  @doc """
  Scrolls the window's viewport by `delta` lines and updates pinned state.

  Scrolling up always unpins. Scrolling down re-pins only when the viewport
  reaches the bottom. `total_lines` is the buffer's line count.

  Returns the updated window.
  """
  @spec scroll_viewport(t(), integer(), non_neg_integer()) :: t()
  def scroll_viewport(%__MODULE__{} = window, 0, _total_lines), do: window

  def scroll_viewport(%__MODULE__{viewport: vp} = window, delta, total_lines) do
    visible = Viewport.content_rows(vp)

    max_top = max(total_lines - visible, 0)

    new_top = (vp.top + delta) |> max(0) |> min(max_top)
    pinned = delta > 0 and new_top >= max_top

    %{window | viewport: Viewport.put_top(vp, new_top), pinned: pinned}
  end

  @doc """
  Scrolls a buffer window's viewport by `delta` visible lines, as far as the last line of text at the top of the pane.

  A buffer scrolls past the end of the file like Neovim, Zed and VS Code, until `last_top` is the top line
  (`Viewport.last_scroll_top/3`). It pins when the last line comes into view. `total_lines` counts visible lines.
  """
  @spec scroll_buffer_viewport(t(), integer(), non_neg_integer(), non_neg_integer()) :: t()
  def scroll_buffer_viewport(%__MODULE__{} = window, 0, _total_lines, _last_top), do: window

  def scroll_buffer_viewport(%__MODULE__{viewport: vp} = window, delta, total_lines, last_top) do
    bottom_page = max(total_lines - Viewport.content_rows(vp), 0)
    new_top = Viewport.scroll_top(vp.top, delta, last_top)

    %{
      window
      | viewport: Viewport.put_top(vp, new_top),
        pinned: delta > 0 and new_top >= bottom_page
    }
  end

  @doc "Pans without moving the caret or changing the vertical gesture's velocity."
  @spec pan_horizontally(t(), integer(), Buffer.position(), non_neg_integer()) :: t()
  def pan_horizontally(%__MODULE__{viewport: viewport} = window, delta, cursor, input_seq) do
    # A clamped or coalesced pan still acknowledges intent, even if left did not change.
    window = if input_seq == 0, do: window, else: %{window | horizontal_pan_ack: input_seq}
    panned = Viewport.pan(viewport, delta)

    if panned.left == viewport.left do
      window
    else
      %{window | viewport: panned, scroll_detach_cursor: cursor}
      |> mark_scroll_echo()
    end
  end

  @doc "Sets whether the window should stay pinned to the bottom while content streams."
  @spec set_pinned(t(), boolean()) :: t()
  def set_pinned(%__MODULE__{} = window, pinned?) when is_boolean(pinned?) do
    %{window | pinned: pinned?}
  end

  @doc """
  Records a wheel/trackpad scroll event so the render pipeline can tell a scroll
  gesture is in progress.

  The renderer uses the scroll-rate estimator to suppress cursor re-anchoring during a gesture.
  The detachment marker holds the viewport at the recorded cursor position even after the gesture becomes idle.
  """
  @spec record_scroll_event(t(), integer(), Buffer.position()) :: t()
  def record_scroll_event(%__MODULE__{} = window, now_ms, cursor_pos) do
    %{
      window
      | scroll_velocity: ScrollVelocity.record(window.scroll_velocity, now_ms),
        scroll_detach_cursor: cursor_pos
    }
  end

  @doc """
  Holds the view a scroll command set until the cursor leaves `cursor`, as a wheel scroll's view is held.

  Like Vim's ⌃e, a scroll command may leave the cursor inside the scroll margin: at the end of the file the cursor
  cannot move down far enough to keep it, so following the cursor would pull the view back from the end.
  """
  @spec hold_view(t(), Buffer.position()) :: t()
  def hold_view(%__MODULE__{} = window, cursor), do: %{window | scroll_detach_cursor: cursor}

  @doc """
  Records the full committed pane position as one that is not a jump.

  It is an echo of frontend scroll input, or the same top line under a new row number after a fold change.
  The scroll sequence does not advance for a position recorded here.
  """
  @spec mark_scroll_echo(t()) :: t()
  def mark_scroll_echo(%__MODULE__{viewport: viewport} = window) do
    %{window | scroll_echo_anchor: Viewport.scroll_anchor(viewport)}
  end

  @doc """
  Records that an authoritative BEAM-initiated viewport jump must discard any
  frontend-held local scroll offset, even if the committed top is unchanged (#2652).
  The jump also replaces any earlier wheel detachment, even when the cursor stays
  at the same position. A later wheel event can detach the viewport again.

  Command handlers call this on the live window (editor process): at dispatch
  for the always-authoritative viewport commands, and from the success branches
  of failable jumps (search hits, mark jumps, bracket match, LSP goto). The
  `MingaEditor.Commands` `@authoritative_scroll_commands` comment documents the
  policy and is the source of truth for the command set.
  It is an editor-owned, top-level `Window` field (never in the render cache), a
  monotonic request counter incremented once per authoritative jump. Like
  `scroll_echo_anchor`, only the editor writes it, on the live window, so the async
  render writeback (which copies back only the render cache) cannot clobber it.

  `settle_scroll_seq/1` consumes it: the render cache remembers the last request
  count it settled against and advances `scroll_seq` whenever this counter moved
  past that baseline. Because the baseline (in the render cache) is overwritten to
  the observed counter every settle rather than the counter being cleared here, a
  single increment produces exactly one bump per rendered lineage and cannot latch
  (see `MingaEditor.Window.RenderCache.settle_scroll_seq/4`). This closes the
  same-top gap that the settle-time top comparison alone cannot see (a `zz` while
  already centered, a search hit already on screen).
  """
  @spec mark_authoritative_scroll(t()) :: t()
  def mark_authoritative_scroll(%__MODULE__{authoritative_scroll_seq: seq} = window) do
    %{
      window
      | authoritative_scroll_seq: seq + 1,
        scroll_detach_cursor: nil,
        scroll_echo_anchor: nil,
        scroll_velocity: ScrollVelocity.new()
    }
  end

  @doc "Returns the editor-owned authoritative-scroll request counter (#2652)."
  @spec authoritative_scroll_seq(t()) :: non_neg_integer()
  def authoritative_scroll_seq(%__MODULE__{authoritative_scroll_seq: seq}), do: seq

  @doc "Records the latest vertical wheel intent sequence processed for this window."
  @spec acknowledge_scroll(t(), non_neg_integer()) :: t()
  def acknowledge_scroll(%__MODULE__{} = window, 0), do: window

  def acknowledge_scroll(%__MODULE__{scroll_ack: ack} = window, seq)
      when is_integer(seq) and seq > ack do
    %{window | scroll_ack: seq}
  end

  def acknowledge_scroll(%__MODULE__{} = window, _seq), do: window

  @doc "Returns the latest acknowledged client vertical scroll sequence."
  @spec scroll_ack(t()) :: non_neg_integer()
  def scroll_ack(%__MODULE__{scroll_ack: ack}), do: ack

  @doc "Returns the monotonic fold generation counter for fencing fold-sensitive scroll intents."
  @spec fold_generation(t()) :: non_neg_integer()
  def fold_generation(%__MODULE__{fold_generation: gen}), do: gen

  @doc """
  Forces a frontend scroll resync when a wheel intent arrived under a stale fold generation.

  Keeps `viewport` and `scroll_detach_cursor` untouched, advances `authoritative_scroll_seq`,
  clears `scroll_echo_anchor`, and acknowledges `seq` so the client settles onto BEAM truth.
  """
  @spec force_scroll_resync(t(), non_neg_integer()) :: t()
  def force_scroll_resync(%__MODULE__{authoritative_scroll_seq: auth_seq} = window, seq) do
    %{
      window
      | authoritative_scroll_seq: auth_seq + 1,
        scroll_echo_anchor: nil
    }
    |> acknowledge_scroll(seq)
  end

  # ── Popup queries ──────────────────────────────────────────────────────────

  @doc "Returns true if this window is a popup (has popup metadata attached)."
  @spec popup?(t()) :: boolean()
  def popup?(%__MODULE__{popup_meta: nil}), do: false
  def popup?(%__MODULE__{popup_meta: %PopupActive{}}), do: true

  # ── Fold operations ────────────────────────────────────────────────────────
  #
  # A window keeps the user's closed folds (`fold_map`) and the fold ranges an extension gave it. The parser's fold
  # ranges belong to the buffer, and the Editor's copy of its syntax holds them, so the operations that fold by a range
  # take them as `parser_ranges` and fold by `fold_ranges/2`.
  #
  # `fold_map` holds only closed folds that one of the window's ranges still names, so every fold it holds is drawn and
  # hit. A closed fold whose range is gone while no parse has said which ranges exist (a new registration, a parser
  # restart, syntax turned off) waits in `suspended_folds`: it is drawn open and follows edits, and the next completed
  # parse closes it again if it reports the same range (`reconcile_folds/3`).

  @doc "Returns true if this window has any active folds."
  @spec has_folds?(t()) :: boolean()
  def has_folds?(%__MODULE__{fold_map: fm}), do: not FoldMap.empty?(fm)

  @doc """
  Returns the ranges this window can fold by: the extension ranges it holds and `parser_ranges`, the fold ranges of the parser's syntax of the buffer it shows.

  This is the one place the two are combined; an Editor reader takes them through `MingaEditor.HighlightSync.fold_ranges/2`.
  """
  @spec fold_ranges(t(), [FoldRange.t()]) :: [FoldRange.t()]
  def fold_ranges(%__MODULE__{extension_fold_ranges: []}, parser_ranges), do: parser_ranges
  def fold_ranges(%__MODULE__{extension_fold_ranges: extension}, []), do: extension

  def fold_ranges(%__MODULE__{extension_fold_ranges: extension}, parser_ranges),
    do: Enum.uniq(extension ++ parser_ranges)

  @doc "Toggles the fold at the given buffer line, folding by one of the window's fold ranges."
  @spec toggle_fold(t(), non_neg_integer(), [FoldRange.t()]) :: t()
  def toggle_fold(%__MODULE__{fold_map: fm} = window, line, parser_ranges),
    do: refold(window, FoldMap.toggle(fm, line, fold_ranges(window, parser_ranges)))

  @doc "Folds the innermost of the window's fold ranges containing the given buffer line."
  @spec fold_at(t(), non_neg_integer(), [FoldRange.t()]) :: t()
  def fold_at(%__MODULE__{fold_map: fm} = window, line, parser_ranges) do
    case FoldMap.innermost_range(fold_ranges(window, parser_ranges), line) do
      nil -> window
      range -> refold(window, FoldMap.fold(fm, range))
    end
  end

  @doc "Unfolds the range containing the given buffer line, and forgets a suspended fold there."
  @spec unfold_at(t(), non_neg_integer()) :: t()
  def unfold_at(%__MODULE__{fold_map: fm} = window, line),
    do:
      window
      |> forget_suspended(&FoldRange.contains?(&1, line))
      |> refold(FoldMap.unfold_at(fm, line))

  @doc "Folds the outermost of the window's fold ranges containing the given buffer line and every range nested inside it."
  @spec fold_recursive_at(t(), non_neg_integer(), [FoldRange.t()]) :: t()
  def fold_recursive_at(%__MODULE__{fold_map: fm} = window, line, parser_ranges),
    do: refold(window, FoldMap.fold_recursive(fm, line, fold_ranges(window, parser_ranges)))

  @doc "Unfolds every active fold inside the outermost of the window's fold ranges containing the given buffer line."
  @spec unfold_recursive_at(t(), non_neg_integer(), [FoldRange.t()]) :: t()
  def unfold_recursive_at(%__MODULE__{fold_map: fm} = window, line, parser_ranges),
    do: refold(window, FoldMap.unfold_recursive(fm, line, fold_ranges(window, parser_ranges)))

  @doc "Folds all of the window's fold ranges."
  @spec fold_all(t(), [FoldRange.t()]) :: t()
  def fold_all(%__MODULE__{} = window, parser_ranges),
    do: refold(window, FoldMap.fold_all(FoldMap.new(), fold_ranges(window, parser_ranges)))

  @doc "Unfolds all folds, the suspended ones included."
  @spec unfold_all(t()) :: t()
  def unfold_all(%__MODULE__{fold_map: fm} = window),
    do: window |> forget_suspended(fn _fold -> true end) |> refold(FoldMap.unfold_all(fm))

  # The user opened these folds, so the next parse does not close them again.
  @spec forget_suspended(t(), (FoldRange.t() -> boolean())) :: t()
  defp forget_suspended(%__MODULE__{suspended_folds: []} = window, _opened?), do: window

  defp forget_suspended(%__MODULE__{suspended_folds: suspended} = window, opened?),
    do: %{window | suspended_folds: Enum.reject(suspended, opened?)}

  # Installs a changed fold map and keeps the same line on top.
  #
  # The viewport's top counts visible lines, so a fold that opens or closes above it changes which line that count
  # names. The line is found through the old folds and placed through the new ones, and the row inside it (a wrapped
  # row, or a decoration row above it) is kept. A top line the change hides becomes the first row of its fold.
  #
  # The stored cursor leaves a hidden line the same way. An inactive window is drawn from it. The active window's
  # cursor is the buffer's, and the fold commands move that one.
  @spec refold(t(), FoldMap.t()) :: t()
  defp refold(%__MODULE__{fold_map: unchanged} = window, unchanged), do: window

  defp refold(
         %__MODULE__{
           fold_map: old,
           viewport: viewport,
           cursor: {line, col},
           scroll_detach_cursor: detach,
           scroll_echo_anchor: echo,
           authoritative_scroll_seq: auth_seq,
           fold_generation: fold_gen
         } = window,
         new
       ) do
    top_line = FoldMap.visible_to_buffer(old, viewport.top)
    top = FoldMap.buffer_to_visible(new, top_line)

    new_detach =
      case detach do
        {d_line, d_col} -> {FoldMap.shown_line(new, d_line), d_col}
        nil -> nil
      end

    window = %{
      window
      | fold_map: new,
        fold_generation: fold_gen + 1,
        cursor: {FoldMap.shown_line(new, line), col},
        scroll_detach_cursor: new_detach
    }

    if FoldMap.shown_line(new, top_line) == top_line do
      new_vp = Viewport.renumber_top(viewport, top)

      new_echo =
        case echo do
          nil -> nil
          {_echo_top, echo_off, echo_left} -> {top, echo_off, echo_left}
        end

      %{window | viewport: new_vp, scroll_echo_anchor: new_echo}
    else
      %{
        window
        | viewport: Viewport.put_top(viewport, top),
          scroll_echo_anchor: nil,
          authoritative_scroll_seq: auth_seq + 1
      }
    end
  end

  @doc """
  Replaces the fold ranges an extension gave this window (`Minga.API.set_fold_ranges/2`). `parser_ranges` are the parser's ranges for the buffer it shows.

  A closed fold that matches no range of either is opened, and a suspended fold that one of the new ranges names is closed again. Suspended folds that still match nothing keep waiting for the next completed parse.
  """
  @spec set_extension_fold_ranges(t(), [FoldRange.t()], [FoldRange.t()]) :: t()
  def set_extension_fold_ranges(%__MODULE__{} = window, ranges, parser_ranges)
      when is_list(ranges) do
    window = %{window | extension_fold_ranges: ranges}
    {active, _opened, unmatched_suspended} = sort_folds(window, parser_ranges)
    install_folds(window, active, unmatched_suspended)
  end

  @doc """
  Fits the closed folds to the window's fold ranges after the parser's ranges for its buffer changed to `parser_ranges`.

  A closed fold, or a suspended one, matches a range with its first and its last line; a match is closed. When `settled?`, the ranges are a completed parse's own (`Minga.Buffer.Syntax.folds_settled?/1`), so a fold that matches none is opened for good: a reparse that no longer reports its text, or a new language. Otherwise no parse has said which ranges exist yet (a new registration, a parser restart, syntax turned off), so a fold that matches none is suspended: drawn open, still following edits, and closed again by the next completed parse that reports the same range.
  """
  @spec reconcile_folds(t(), [FoldRange.t()], boolean()) :: t()
  def reconcile_folds(
        %__MODULE__{fold_map: %FoldMap{folds: []}, suspended_folds: []} = window,
        _parser_ranges,
        _settled?
      ),
      do: window

  def reconcile_folds(%__MODULE__{} = window, parser_ranges, true) do
    {active, _opened, _forgotten} = sort_folds(window, parser_ranges)
    install_folds(window, active, [])
  end

  def reconcile_folds(%__MODULE__{} = window, parser_ranges, false) do
    {active, unmatched_active, unmatched_suspended} = sort_folds(window, parser_ranges)
    install_folds(window, active, unmatched_active ++ unmatched_suspended)
  end

  # The closed and the suspended folds that one of the window's ranges names, and those of each kind that none names.
  @spec sort_folds(t(), [FoldRange.t()]) :: {[FoldRange.t()], [FoldRange.t()], [FoldRange.t()]}
  defp sort_folds(%__MODULE__{fold_map: fm, suspended_folds: suspended} = window, parser_ranges) do
    spans = MapSet.new(fold_ranges(window, parser_ranges), &fold_span/1)
    named? = &MapSet.member?(spans, fold_span(&1))
    {active, unmatched_active} = Enum.split_with(FoldMap.folds(fm), named?)
    {restored, unmatched_suspended} = Enum.split_with(suspended, named?)
    {active ++ restored, unmatched_active, unmatched_suspended}
  end

  # Closes exactly `active` and suspends exactly `suspended`; any other fold is open.
  @spec install_folds(t(), [FoldRange.t()], [FoldRange.t()]) :: t()
  defp install_folds(%__MODULE__{fold_map: fm} = window, active, suspended) do
    window =
      if suspended == window.suspended_folds,
        do: window,
        else: %{window | suspended_folds: suspended}

    if active == FoldMap.folds(fm),
      do: window,
      else: refold(window, FoldMap.from_ranges(active))
  end

  @spec fold_span(FoldRange.t()) :: {non_neg_integer(), non_neg_integer()}
  defp fold_span(%FoldRange{start_line: first, end_line: last}), do: {first, last}

  @doc """
  Carries closed folds, suspended folds, extension fold ranges, viewport, detach cursor, echo anchor, and jump target through one buffer edit.

  `mode` is `:reveal` for the window the writer is typing in and `:move` for every other window; see `t:MingaEditor.FoldMap.edit_mode/0`.
  """
  @spec apply_edit(t(), EditDelta.t() | nil, FoldMap.edit_mode()) :: t()
  def apply_edit(%__MODULE__{} = window, delta, mode) do
    apply_buffer_edit(window, delta, mode, CursorShift.from_delta(delta), {nil, nil})
  end

  @doc """
  Carries folds and all scroll anchors through one buffer change, including `CursorShift` and EOF contraction bounds.
  """
  @spec apply_buffer_edit(
          t(),
          EditDelta.t() | nil,
          FoldMap.edit_mode(),
          CursorShift.t() | nil,
          {non_neg_integer() | nil, non_neg_integer() | nil}
        ) :: t()
  def apply_buffer_edit(%__MODULE__{} = window, nil, _mode, nil, {_old_last, nil}), do: window

  def apply_buffer_edit(%__MODULE__{} = window, nil, _mode, nil, {old_last, new_last})
      when is_integer(new_last) do
    window
    |> shift_window_anchors(
      {window.fold_map, window.extension_fold_ranges, window.suspended_folds,
       window.fold_generation},
      nil,
      nil,
      {old_last, new_last}
    )
    |> mark_authoritative_scroll()
  end

  def apply_buffer_edit(%__MODULE__{} = window, delta, mode, shift, bounds) do
    shift = shift || if(delta, do: CursorShift.from_delta(delta))
    {new_fm, new_ranges, new_suspended, new_fold_gen} = shift_folds(window, delta, mode)

    if anchors_shift?(delta, shift, bounds) do
      shift_window_anchors(
        window,
        {new_fm, new_ranges, new_suspended, new_fold_gen},
        delta,
        shift,
        bounds
      )
    else
      commit_fold_shift(window, new_fm, new_ranges, new_suspended, new_fold_gen)
    end
  end

  @spec shift_folds(t(), EditDelta.t() | nil, FoldMap.edit_mode()) ::
          {FoldMap.t(), [FoldRange.t()], [FoldRange.t()], non_neg_integer()}
  defp shift_folds(
         %__MODULE__{
           fold_map: fm,
           extension_fold_ranges: ranges,
           suspended_folds: suspended,
           fold_generation: gen
         },
         nil,
         _mode
       ),
       do: {fm, ranges, suspended, gen}

  defp shift_folds(
         %__MODULE__{
           fold_map: %FoldMap{folds: []},
           extension_fold_ranges: [],
           suspended_folds: [],
           fold_generation: gen
         } = window,
         _delta,
         _mode
       ),
       do: {window.fold_map, [], [], gen}

  defp shift_folds(
         %__MODULE__{
           fold_map: fm,
           extension_fold_ranges: ranges,
           suspended_folds: suspended,
           fold_generation: gen
         },
         delta,
         mode
       ) do
    new_fm = FoldMap.apply_edit(fm, delta, mode)
    new_ranges = FoldRange.apply_edits(ranges, delta)
    new_suspended = FoldRange.apply_edits(suspended, delta)
    new_gen = if new_fm != fm, do: gen + 1, else: gen
    {new_fm, new_ranges, new_suspended, new_gen}
  end

  @spec commit_fold_shift(
          t(),
          FoldMap.t(),
          [FoldRange.t()],
          [FoldRange.t()],
          non_neg_integer()
        ) :: t()
  defp commit_fold_shift(
         %__MODULE__{fold_map: fm, extension_fold_ranges: ranges, suspended_folds: suspended} =
           window,
         fm,
         ranges,
         suspended,
         _gen
       ),
       do: window

  defp commit_fold_shift(window, new_fm, new_ranges, new_suspended, new_gen) do
    %{
      window
      | fold_map: new_fm,
        extension_fold_ranges: new_ranges,
        suspended_folds: new_suspended,
        fold_generation: new_gen
    }
  end

  @spec anchors_shift?(
          EditDelta.t() | nil,
          CursorShift.t() | nil,
          {non_neg_integer() | nil, non_neg_integer() | nil}
        ) :: boolean()
  defp anchors_shift?(nil, nil, {_old_last, new_last}), do: is_integer(new_last)
  defp anchors_shift?(nil, %CursorShift{}, _bounds), do: true

  defp anchors_shift?(
         %EditDelta{old_end_position: {line, _}, new_end_position: {line, _}},
         _shift,
         {old_last, new_last}
       ),
       do: old_last != new_last

  defp anchors_shift?(%EditDelta{}, _shift, _bounds), do: true

  @spec shift_window_anchors(
          t(),
          {FoldMap.t(), [FoldRange.t()], [FoldRange.t()], non_neg_integer()},
          EditDelta.t() | nil,
          CursorShift.t() | nil,
          {non_neg_integer() | nil, non_neg_integer() | nil}
        ) :: t()
  defp shift_window_anchors(
         window,
         {new_fm, new_ranges, new_suspended, new_fold_gen},
         delta,
         shift,
         bounds
       ) do
    old_fm = window.fold_map
    new_vp = shift_viewport_anchor(window.viewport, old_fm, new_fm, delta, shift, bounds)
    new_echo = shift_echo_anchor(window.scroll_echo_anchor, old_fm, new_fm, delta, shift, bounds)
    new_detach = shift_detach_cursor(window.scroll_detach_cursor, shift, elem(bounds, 1))
    new_jump = shift_jump_pos(window.last_jump_pos, delta, shift, bounds)

    if {new_fm, new_ranges, new_suspended, new_vp, new_echo, new_detach, new_jump} ==
         {old_fm, window.extension_fold_ranges, window.suspended_folds, window.viewport,
          window.scroll_echo_anchor, window.scroll_detach_cursor, window.last_jump_pos} do
      window
    else
      %{
        window
        | fold_map: new_fm,
          fold_generation: new_fold_gen,
          extension_fold_ranges: new_ranges,
          suspended_folds: new_suspended,
          viewport: new_vp,
          scroll_echo_anchor: new_echo,
          scroll_detach_cursor: new_detach,
          last_jump_pos: new_jump
      }
    end
  end

  @spec shift_viewport_anchor(
          Viewport.t(),
          FoldMap.t(),
          FoldMap.t(),
          EditDelta.t() | nil,
          CursorShift.t() | nil,
          {non_neg_integer() | nil, non_neg_integer() | nil}
        ) :: Viewport.t()
  defp shift_viewport_anchor(viewport, old_fm, new_fm, delta, shift, bounds) do
    {new_top, keep_offset?} =
      shift_visible_line(viewport.top, old_fm, new_fm, delta, shift, bounds)

    cond do
      new_top == viewport.top and keep_offset? -> viewport
      keep_offset? -> Viewport.renumber_top(viewport, new_top)
      true -> Viewport.put_top(viewport, new_top)
    end
  end

  @spec shift_echo_anchor(
          Viewport.scroll_anchor() | nil,
          FoldMap.t(),
          FoldMap.t(),
          EditDelta.t() | nil,
          CursorShift.t() | nil,
          {non_neg_integer() | nil, non_neg_integer() | nil}
        ) :: Viewport.scroll_anchor() | nil
  defp shift_echo_anchor(nil, _old_fm, _new_fm, _delta, _shift, _bounds), do: nil

  defp shift_echo_anchor({echo_top, echo_off, echo_left}, old_fm, new_fm, delta, shift, bounds) do
    {new_top, keep_offset?} = shift_visible_line(echo_top, old_fm, new_fm, delta, shift, bounds)
    {new_top, if(keep_offset?, do: echo_off, else: 0), echo_left}
  end

  @spec shift_visible_line(
          non_neg_integer(),
          FoldMap.t(),
          FoldMap.t(),
          EditDelta.t() | nil,
          CursorShift.t() | nil,
          {non_neg_integer() | nil, non_neg_integer() | nil}
        ) :: {non_neg_integer(), boolean()}
  defp shift_visible_line(vis_line, old_fm, new_fm, delta, shift, {old_last, new_last}) do
    buf_line = FoldMap.visible_to_buffer(old_fm, vis_line)
    shifted = shift_scroll_line_value(buf_line, delta, shift, old_last, new_last)
    new_vis = FoldMap.buffer_to_visible(new_fm, shifted)
    line_survived? = is_nil(delta) or EditDelta.line_unchanged_by_edit?(buf_line, delta)
    fold_survived? = FoldMap.shown_line(new_fm, shifted) == shifted
    {new_vis, line_survived? and fold_survived?}
  end

  @spec shift_scroll_line_value(
          non_neg_integer(),
          EditDelta.t() | nil,
          CursorShift.t() | nil,
          non_neg_integer() | nil,
          non_neg_integer() | nil
        ) :: non_neg_integer()
  defp shift_scroll_line_value(line, %EditDelta{} = delta, _shift, old_last, new_last),
    do: EditDelta.shift_scroll_line(line, delta, old_last, new_last)

  defp shift_scroll_line_value(line, nil, %CursorShift{} = shift, _old_last, new_last) do
    {shifted_line, _col} = CursorShift.move(shift, {line, 0})
    clamp_to_last(shifted_line, new_last)
  end

  defp shift_scroll_line_value(line, nil, nil, _old_last, new_last),
    do: clamp_to_last(line, new_last)

  @spec shift_detach_cursor(
          Buffer.position() | nil,
          CursorShift.t() | nil,
          non_neg_integer() | nil
        ) :: Buffer.position() | nil
  defp shift_detach_cursor(nil, _shift, _new_last), do: nil

  defp shift_detach_cursor(pos, shift, new_last) do
    {line, col} = CursorShift.move(shift, pos)
    if is_integer(new_last) and line > new_last, do: {new_last, 0}, else: {line, col}
  end

  @spec shift_jump_pos(
          Buffer.position() | nil,
          EditDelta.t() | nil,
          CursorShift.t() | nil,
          {non_neg_integer() | nil, non_neg_integer() | nil}
        ) :: Buffer.position() | nil
  defp shift_jump_pos(nil, _delta, _shift, _bounds), do: nil

  defp shift_jump_pos({line, col}, %EditDelta{} = delta, _shift, {old_last, new_last}) do
    shifted = EditDelta.shift_scroll_line(line, delta, old_last, new_last)
    if EditDelta.line_unchanged_by_edit?(line, delta), do: {shifted, col}, else: {shifted, 0}
  end

  defp shift_jump_pos({line, col}, nil, %CursorShift{} = shift, {_old_last, new_last}) do
    {shifted_line, shifted_col} = CursorShift.move(shift, {line, col})

    if is_integer(new_last) and shifted_line > new_last,
      do: {new_last, 0},
      else: {shifted_line, shifted_col}
  end

  defp shift_jump_pos({line, col}, nil, nil, {_old_last, new_last}) do
    if is_integer(new_last) and line > new_last, do: {new_last, 0}, else: {line, col}
  end

  @spec clamp_to_last(non_neg_integer(), non_neg_integer() | nil) :: non_neg_integer()
  defp clamp_to_last(line, new_last) when is_integer(new_last), do: min(line, new_last)
  defp clamp_to_last(line, nil), do: line

  @doc "Unfolds any folds that contain the given lines (used by search auto-unfold)."
  @spec unfold_containing(t(), [non_neg_integer()]) :: t()
  def unfold_containing(%__MODULE__{fold_map: fm} = window, lines) do
    refold(window, FoldMap.unfold_containing(fm, lines))
  end
end
