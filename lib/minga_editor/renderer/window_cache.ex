defmodule MingaEditor.Renderer.WindowCache do
  @moduledoc """
  Per-window render state for incremental rendering.

  `fully_dirty?` records full invalidation for frame classification, independently
  of an epoch reset. The semantic `RenderModel.Window.Builder` decides what to
  recompose from retained rows, input fingerprints, and ordered edit deltas.

  ## Tracking fields

  `last_viewport_top`, `last_viewport_cache_key`, `last_gutter_w`,
  `last_line_count`, `last_cursor_line`, and `last_buf_version` store values
  from the previous frame. The Scroll stage compares current values against
  these to detect full-invalidation triggers. `last_context_fingerprint`
  captures all per-frame render context inputs (visual selection, search
  matches, syntax highlights, signs, etc.) for detecting context invalidation.
  """

  @typedoc """
  A retained composed row plus the cheap input fingerprint that produced it.

  The Content stage (semantic Builder) keys these by `row_id`. On the next
  frame it recomputes only the input fingerprint per row; when the fingerprint
  matches, it reuses the cached `Row.t()` verbatim instead of recomposing the
  text and spans. See `MingaEditor.RenderModel.Window.Builder` (#2287).
  """
  @type retained_row :: {input_hash :: non_neg_integer(), Minga.RenderModel.Window.Row.t()}

  @typedoc """
  A retained wrapped logical line: the cheap input fingerprint that produced its
  visual rows plus the full visual-row entry list (Rows and their wrap metadata).

  The Content stage keys these by the first visual row's durable row id. On the next
  frame, when the logical line's fingerprint (line text, highlight segments,
  compose context, and content width) is unchanged, the Builder reuses the
  entire visual-row set verbatim instead of recomposing the line and recomputing
  its wrap points. See `MingaEditor.RenderModel.Window.Builder` (#2287).
  """
  @type retained_wrap_line ::
          {input_hash :: non_neg_integer(),
           entries :: [MingaEditor.RenderModel.Window.VisualRow.t()]}

  @typedoc """
  Context fingerprint: a term derived from the render context that
  captures all per-frame inputs affecting every visible line. When
  the fingerprint changes between frames, the cache is marked fully dirty.

  Built from: visual selection, search matches, highlight version,
  diagnostic signs, git signs, viewport left scroll, active status,
  and theme color structs.
  """
  @type context_fingerprint :: term()

  alias Minga.Buffer.CursorShift
  alias Minga.Buffer.EditDelta
  alias Minga.Buffer.RenderSnapshot
  alias Minga.Buffer.RendererConsume
  alias Minga.Buffer.ReviewDamage
  alias Minga.RenderModel.Window.LineIdentity
  alias Minga.RenderModel.Window.RowSlotAllocator
  alias MingaEditor.FoldMap
  alias MingaEditor.Renderer.ContentEpoch
  alias MingaEditor.Renderer.EditHistory
  alias MingaEditor.Renderer.TextPresentation
  alias MingaEditor.RenderModel.Window.ResidentBuild
  alias MingaEditor.RenderModel.Window.ResidentSemanticState

  @typedoc """
  The pane facts the last settled frame was drawn under: the editor content epoch that names the pane's attachment, its geometry generation, its fold generation, and the cursor it drew from.

  A later frame whose editor state has not yet seen that frame's authoritative token is a stale pre-reanchor frame only when all four still match (`stalePreReanchor` in `specs/scroll/Scroll.tla`, with the cursor rebased through the edits since).
  """
  @type scroll_pane ::
          {attachment :: non_neg_integer(), geometry_gen :: non_neg_integer(),
           fold_generation :: non_neg_integer(), cursor :: Minga.Buffer.position()}

  @type t :: %__MODULE__{
          fully_dirty?: boolean(),
          last_viewport_top: integer(),
          last_viewport_cache_key: integer(),
          last_gutter_w: integer(),
          last_line_count: integer(),
          last_cursor_line: integer(),
          last_buf_version: integer(),
          fetch_revision: {non_neg_integer(), non_neg_integer()} | nil,
          review_lease: RendererConsume.review_lease() | nil,
          pending_review_damage: RendererConsume.review_damage() | nil,
          gutter_authorship: Minga.RenderModel.Window.Gutter.Authorship.t() | nil,
          last_context_fingerprint: context_fingerprint(),
          content_epoch: non_neg_integer(),
          reset_pending: boolean(),
          last_reset_fingerprint: term(),
          last_scroll_reset_fingerprint: term(),
          total_visual_rows_cache: {term(), non_neg_integer()} | nil,
          retained_rows: %{optional(non_neg_integer()) => retained_row()},
          retained_wrap_lines: %{optional(non_neg_integer()) => retained_wrap_line()},
          line_identity: LineIdentity.t() | nil,
          identity_buffer: pid() | nil,
          applied_change_sequence: non_neg_integer(),
          viewport_revision:
            {Minga.Buffer.RenderRevision.t(), Minga.Buffer.ChangeLog.sequence(),
             non_neg_integer(), RenderSnapshot.display_inputs()}
            | nil,
          row_slot_allocator: RowSlotAllocator.t(),
          resident_build: MingaEditor.RenderModel.Window.ResidentBuild.t() | nil,
          resident_semantic_state: MingaEditor.RenderModel.Window.ResidentSemanticState.t() | nil,
          text_presentation: TextPresentation.t() | nil,
          pending_edit_deltas: [Minga.Buffer.EditDelta.t()],
          changed_snapshot: RenderSnapshot.t() | nil,
          hydration_reason: atom() | nil,
          resident: boolean(),
          residence_armed: boolean(),
          scroll_seq: non_neg_integer(),
          scroll_seq_last_anchor: MingaEditor.Viewport.scroll_anchor() | nil,
          scroll_seq_last_sequence: non_neg_integer() | nil,
          scroll_seq_last_authoritative: non_neg_integer(),
          scroll_seq_last_pane: scroll_pane() | nil,
          scroll_reanchor_auth_seq: non_neg_integer() | nil
        }

  defstruct fully_dirty?: false,
            last_viewport_top: -1,
            last_viewport_cache_key: -1,
            last_gutter_w: -1,
            last_line_count: -1,
            last_cursor_line: -1,
            last_buf_version: -1,
            fetch_revision: nil,
            review_lease: nil,
            pending_review_damage: nil,
            gutter_authorship: nil,
            last_context_fingerprint: nil,
            content_epoch: 0,
            reset_pending: true,
            last_reset_fingerprint: nil,
            last_scroll_reset_fingerprint: nil,
            total_visual_rows_cache: nil,
            retained_rows: %{},
            retained_wrap_lines: %{},
            line_identity: nil,
            identity_buffer: nil,
            applied_change_sequence: 0,
            viewport_revision: nil,
            row_slot_allocator: RowSlotAllocator.new(),
            resident_build: nil,
            resident_semantic_state: nil,
            text_presentation: nil,
            pending_edit_deltas: [],
            changed_snapshot: nil,
            hydration_reason: nil,
            resident: false,
            residence_armed: false,
            scroll_seq: 0,
            scroll_seq_last_anchor: nil,
            scroll_seq_last_sequence: nil,
            scroll_seq_last_authoritative: 0,
            scroll_seq_last_pane: nil,
            scroll_reanchor_auth_seq: nil

  @doc """
  Returns a fresh, fully dirty cache with a new content epoch.

  Use after any event that invalidates render state: buffer switch,
  resize, theme change, etc.
  """
  @spec reset() :: t()
  def reset, do: reset_with_epoch(ContentEpoch.next())

  @doc "Returns a fresh, fully dirty cache initialized with an explicit editor-assigned epoch."
  @spec reset_with_epoch(non_neg_integer(), atom() | nil) :: t()
  def reset_with_epoch(epoch, reason \\ :initial)
      when is_integer(epoch) and epoch >= 0 and is_atom(reason) do
    epoch = if epoch > 0, do: epoch, else: ContentEpoch.next()

    %__MODULE__{
      fully_dirty?: true,
      content_epoch: epoch,
      hydration_reason: reason,
      reset_pending: true,
      retained_rows: %{},
      retained_wrap_lines: %{}
    }
  end

  @doc "Returns a fresh cache invalidation while preserving retained-render epoch state."
  @spec reset(t()) :: t()
  def reset(%__MODULE__{} = cache) do
    %{
      cache
      | fully_dirty?: true,
        last_viewport_top: -1,
        last_viewport_cache_key: -1,
        last_gutter_w: -1,
        last_line_count: -1,
        last_cursor_line: -1,
        last_buf_version: -1,
        viewport_revision: nil,
        last_context_fingerprint: nil,
        reset_pending: true,
        total_visual_rows_cache: nil,
        retained_rows: %{},
        retained_wrap_lines: %{},
        resident_build: nil,
        resident_semantic_state: nil,
        text_presentation: nil,
        pending_edit_deltas: [],
        changed_snapshot: nil,
        residence_armed: false,
        scroll_reanchor_auth_seq: nil
    }
  end

  @doc "Marks the cache fully dirty without discarding retained rows or requesting a reset."
  @spec mark_fully_dirty(t()) :: t()
  def mark_fully_dirty(%__MODULE__{} = cache), do: %{cache | fully_dirty?: true}

  @doc "Pins bounded line fetches to `{version, sequence}` atomically consumed by the renderer."
  @spec with_fetch_revision(t(), {non_neg_integer(), non_neg_integer()} | nil) :: t()
  def with_fetch_revision(%__MODULE__{} = cache, revision),
    do: %{cache | fetch_revision: revision}

  @doc "Returns the renderer-consumed `{version, sequence}` required by bounded fetches."
  @spec fetch_revision(t()) :: {non_neg_integer(), non_neg_integer()} | nil
  def fetch_revision(%__MODULE__{fetch_revision: revision}), do: revision

  @doc """
  Checks current frame parameters against last-frame tracking fields
  and marks the cache fully dirty if any structural input changed.

  Structural redraw triggers: viewport scroll, gutter width, line count, buffer
  version, first frame (sentinel values). Only first frame and gutter-width
  geometry changes request a retained-GUI epoch reset; ordinary text edits and
  line-count changes use row hashes without bumping the content epoch.
  """
  @spec detect_invalidation(
          t(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) :: t()
  def detect_invalidation(%__MODULE__{} = cache, viewport_top, gutter_w, line_count, buf_version) do
    detect_invalidation(
      cache,
      viewport_top,
      viewport_top,
      gutter_w,
      line_count,
      buf_version,
      cache.last_cursor_line
    )
  end

  @spec detect_invalidation(
          t(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) :: t()
  def detect_invalidation(
        %__MODULE__{} = cache,
        viewport_top,
        gutter_w,
        line_count,
        buf_version,
        cursor_line
      ) do
    detect_invalidation(
      cache,
      viewport_top,
      viewport_top,
      gutter_w,
      line_count,
      buf_version,
      cursor_line
    )
  end

  @spec detect_invalidation(
          t(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) :: t()
  def detect_invalidation(
        %__MODULE__{} = cache,
        viewport_top,
        viewport_cache_key,
        gutter_w,
        line_count,
        buf_version,
        _cursor_line
      ) do
    first_frame = cache.last_buf_version < 0

    geometry_reset = first_frame or cache.last_gutter_w != gutter_w

    needs_full =
      geometry_reset or
        cache.last_viewport_top != viewport_top or
        cache.last_viewport_cache_key != viewport_cache_key or
        cache.last_line_count != line_count

    cache = if needs_full, do: mark_fully_dirty(cache), else: cache
    cache = if geometry_reset, do: %{cache | reset_pending: true}, else: cache

    apply_version_invalidation(cache, buf_version)
  end

  @spec apply_version_invalidation(t(), non_neg_integer()) :: t()
  defp apply_version_invalidation(
         %__MODULE__{pending_edit_deltas: [_ | _]} = cache,
         _buf_version
       ),
       do: cache

  defp apply_version_invalidation(
         %__MODULE__{last_buf_version: previous} = cache,
         buf_version
       )
       when previous >= 0 and previous != buf_version,
       do: mark_fully_dirty(cache)

  defp apply_version_invalidation(cache, _buf_version), do: cache

  @doc """
  Compares the current render context fingerprint against the last frame's.

  Marks the cache fully dirty when visual selection, search matches, syntax
  highlights, diagnostic signs, git signs, active status, or theme colors change.
  """
  @spec detect_context_change(t(), context_fingerprint()) :: t()
  def detect_context_change(%__MODULE__{} = cache, fingerprint) do
    if cache.last_context_fingerprint != nil and
         cache.last_context_fingerprint != fingerprint do
      mark_fully_dirty(cache)
    else
      cache
    end
  end

  @doc "Marks the next retained GUI frame as a frontend-state reset."
  @spec mark_reset_pending(t()) :: t()
  def mark_reset_pending(%__MODULE__{} = cache) do
    %{cache | reset_pending: true}
  end

  @doc "Reconciles logical-line identity and records the source revision of the viewport."
  @spec sync_line_identity(t(), pid(), RenderSnapshot.t()) :: t()
  def sync_line_identity(%__MODULE__{} = cache, buffer, %RenderSnapshot{} = snapshot) do
    cache = reconcile_line_identity(cache, buffer, snapshot)

    %{
      cache
      | viewport_revision:
          {snapshot.revision_handle, snapshot.change_sequence, snapshot.version,
           RenderSnapshot.display_inputs(snapshot)}
    }
  end

  @spec reconcile_line_identity(t(), pid(), RenderSnapshot.t()) :: t()
  defp reconcile_line_identity(
         %__MODULE__{identity_buffer: existing_buffer} = cache,
         buffer,
         %RenderSnapshot{} = snapshot
       )
       when is_pid(existing_buffer) and existing_buffer != buffer do
    request_line_identity_reset(cache, buffer, snapshot)
  end

  defp reconcile_line_identity(
         %__MODULE__{line_identity: nil} = cache,
         buffer,
         %RenderSnapshot{} = snapshot
       ) do
    epoch = max(cache.content_epoch, 1)

    %{
      cache
      | content_epoch: epoch,
        line_identity: LineIdentity.new(snapshot.line_count, epoch),
        identity_buffer: buffer,
        applied_change_sequence: snapshot.change_sequence
    }
  end

  defp reconcile_line_identity(
         %__MODULE__{applied_change_sequence: sequence} = cache,
         buffer,
         %RenderSnapshot{change_sequence: sequence, line_count: line_count} = snapshot
       ) do
    if LineIdentity.line_count(cache.line_identity) == line_count,
      do: cache,
      else: rehydrate_line_identity(cache, buffer, snapshot, :line_count)
  end

  defp reconcile_line_identity(%__MODULE__{} = cache, buffer, %RenderSnapshot{} = snapshot) do
    # ChangeLog interpretation is renderer-owned and happens before fetching.
    # A sequence mismatch here means the consumed lineage cannot describe this
    # snapshot; never apply a non-mutating snapshot delta.
    rehydrate_line_identity(cache, buffer, snapshot, :sequence)
  end

  # Lineage that disagrees with the atomic snapshot cannot be repaired by
  # deltas. Discard it and derive fresh identity from the snapshot in a new
  # epoch, in the same frame. Leaving identity unset would fail this frame's
  # build, and because a failed frame never commits, every later frame would
  # observe the same disagreement and fail again.
  # Recovery is automatic, but a disagreement means some producer broke lineage, so it is logged.
  @spec rehydrate_line_identity(t(), pid(), RenderSnapshot.t(), :line_count | :sequence) :: t()
  defp rehydrate_line_identity(cache, buffer, snapshot, reason) do
    Minga.Log.warning(
      :render,
      "Rebuilt line identity for buffer #{inspect(buffer)} (#{reason} mismatch: " <>
        "cache sequence #{cache.applied_change_sequence}, snapshot sequence #{snapshot.change_sequence}, " <>
        "snapshot lines #{snapshot.line_count})"
    )

    cache
    |> mark_identity_reset()
    |> reconcile_line_identity(buffer, snapshot)
  end

  @doc "Overlays renderer-owned committed lineage onto a stale editor snapshot."
  @spec put_lineage(t(), pid(), LineIdentity.t(), non_neg_integer()) :: t()
  def put_lineage(%__MODULE__{} = cache, buffer, identity, sequence) do
    %{
      cache
      | line_identity: identity,
        identity_buffer: buffer,
        applied_change_sequence: sequence,
        viewport_revision: nil,
        content_epoch: LineIdentity.content_epoch(identity)
    }
  end

  @doc "Returns the persistent producer row-slot allocator."
  @spec row_slot_allocator(t()) :: RowSlotAllocator.t()
  def row_slot_allocator(%__MODULE__{row_slot_allocator: allocator}), do: allocator

  @doc "Stores the producer row-slot allocator after a successful content build."
  @spec put_row_slot_allocator(t(), RowSlotAllocator.t()) :: t()
  def put_row_slot_allocator(%__MODULE__{} = cache, %RowSlotAllocator{} = allocator) do
    %{cache | row_slot_allocator: allocator}
  end

  @doc "Applies renderer-consumed deltas and retains their atomic changed snapshot."
  @spec apply_edit_deltas(
          t(),
          pid(),
          [Minga.Buffer.EditDelta.t()],
          RenderSnapshot.t() | nil
        ) :: t()
  def apply_edit_deltas(
        %__MODULE__{line_identity: nil} = cache,
        _buffer,
        deltas,
        changed_snapshot
      ) do
    %{
      cache
      | pending_edit_deltas: cache.pending_edit_deltas ++ deltas,
        changed_snapshot: changed_snapshot || cache.changed_snapshot
    }
  end

  def apply_edit_deltas(%__MODULE__{} = cache, buffer, deltas, changed_snapshot)
      when is_pid(buffer) and is_list(deltas) do
    case LineIdentity.apply_edits(cache.line_identity, deltas) do
      {:ok, identity} ->
        %{
          cache
          | line_identity: identity,
            identity_buffer: buffer,
            applied_change_sequence: cache.applied_change_sequence + length(deltas),
            pending_edit_deltas: cache.pending_edit_deltas ++ deltas,
            changed_snapshot: changed_snapshot || cache.changed_snapshot
        }

      :reset_required ->
        mark_identity_reset(cache)
    end
  end

  @doc "Invalidates retained composition for full hydration while preserving residence promotion."
  @spec require_hydration(t(), atom()) :: t()
  def require_hydration(%__MODULE__{} = cache, reason \\ :reset_required) do
    cache
    |> mark_identity_reset()
    |> then(fn reset ->
      %{
        reset
        | fully_dirty?: true,
          retained_rows: %{},
          retained_wrap_lines: %{},
          total_visual_rows_cache: nil,
          hydration_reason: reason
      }
    end)
  end

  @doc "Forces the next hydration to establish a fresh durable content epoch."
  @spec mark_identity_reset(t()) :: t()
  def mark_identity_reset(%__MODULE__{} = cache) do
    %{
      cache
      | line_identity: nil,
        identity_buffer: nil,
        applied_change_sequence: 0,
        viewport_revision: nil,
        content_epoch: ContentEpoch.next(),
        row_slot_allocator: RowSlotAllocator.new(),
        resident_build: nil,
        resident_semantic_state: nil,
        pending_edit_deltas: [],
        changed_snapshot: nil,
        hydration_reason: :identity_reset,
        reset_pending: true
    }
  end

  @doc "Returns the sequence through which the line identity has been applied."
  @spec applied_change_sequence(t()) :: non_neg_integer()
  def applied_change_sequence(%__MODULE__{applied_change_sequence: sequence}), do: sequence

  @doc "Explicitly rebuilds durable content identity in a fresh epoch."
  @spec reset_content_identity(t(), pid(), RenderSnapshot.t()) :: t()
  def reset_content_identity(%__MODULE__{} = cache, buffer, %RenderSnapshot{} = snapshot) do
    request_line_identity_reset(cache, buffer, snapshot)
  end

  @doc "Returns the durable content epoch."
  @spec content_epoch(t()) :: non_neg_integer()
  def content_epoch(%__MODULE__{content_epoch: epoch}), do: epoch

  @doc "Returns the durable logical-line identity sequence."
  @spec line_identity(t()) :: LineIdentity.t() | nil
  def line_identity(%__MODULE__{line_identity: identity}), do: identity

  @doc "Prepares the retained GUI content epoch for the current frame."
  @spec prepare_epoch(t(), term()) :: {t(), non_neg_integer(), boolean()}
  def prepare_epoch(%__MODULE__{} = cache, reset_fingerprint) do
    {cache, epoch, full_refresh?, _scroll_reset?} =
      prepare_scroll_epoch(cache, reset_fingerprint, nil)

    {cache, epoch, full_refresh?}
  end

  @doc """
  Prepares both the retained GUI content epoch (`full_refresh?`) and the client scroll-presentation
  invalidation flag (`scroll_reset_required?`) independently.

  Geometry/gutter width changes require rebuilding and re-sending retained rows (`full_refresh?`),
  but must not reset frontend local scroll state unless `reset_pending` or a structural scroll
  identity change (`scroll_reset_fingerprint`) occurred.
  """
  @spec prepare_scroll_epoch(t(), term(), term()) ::
          {t(), non_neg_integer(), boolean(), boolean()}
  def prepare_scroll_epoch(%__MODULE__{} = cache, reset_fingerprint, scroll_reset_fingerprint) do
    full_refresh? = cache.reset_pending or cache.last_reset_fingerprint != reset_fingerprint

    scroll_reset_required? =
      cache.reset_pending or
        (not is_nil(scroll_reset_fingerprint) and
           cache.last_scroll_reset_fingerprint != scroll_reset_fingerprint)

    next_scroll_fp =
      if is_nil(scroll_reset_fingerprint),
        do: cache.last_scroll_reset_fingerprint,
        else: scroll_reset_fingerprint

    {%{
       cache
       | reset_pending: false,
         last_reset_fingerprint: reset_fingerprint,
         last_scroll_reset_fingerprint: next_scroll_fp
     }, cache.content_epoch, full_refresh?, scroll_reset_required?}
  end

  @spec request_line_identity_reset(t(), pid(), RenderSnapshot.t()) :: t()
  defp request_line_identity_reset(cache, buffer, snapshot) do
    epoch = ContentEpoch.next()

    %{
      cache
      | content_epoch: epoch,
        line_identity: LineIdentity.new(snapshot.line_count, epoch),
        identity_buffer: buffer,
        applied_change_sequence: snapshot.change_sequence,
        row_slot_allocator: RowSlotAllocator.new(),
        hydration_reason: :identity_reset,
        reset_pending: true
    }
  end

  @doc "Returns a cached wrapped visual row total when the key matches."
  @spec cached_total_visual_rows(t(), term()) :: non_neg_integer() | nil
  def cached_total_visual_rows(%__MODULE__{total_visual_rows_cache: {key, total}}, key), do: total
  def cached_total_visual_rows(%__MODULE__{}, _key), do: nil

  @doc "Stores the wrapped visual row total for the current cache key."
  @spec put_total_visual_rows(t(), term(), non_neg_integer()) :: t()
  def put_total_visual_rows(%__MODULE__{} = cache, key, total) when is_integer(total) do
    %{cache | total_visual_rows_cache: {key, total}}
  end

  @doc """
  Snapshots tracking fields after a successful render pass.

  Clears full invalidation and records the current frame's parameters so the
  next frame can detect what changed.
  """
  @spec snapshot(
          t(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          context_fingerprint()
        ) :: t()
  def snapshot(
        %__MODULE__{} = cache,
        viewport_top,
        gutter_w,
        line_count,
        cursor_line,
        buf_version,
        ctx_fingerprint
      ) do
    snapshot(
      cache,
      viewport_top,
      viewport_top,
      gutter_w,
      line_count,
      cursor_line,
      buf_version,
      ctx_fingerprint
    )
  end

  @spec snapshot(
          t(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          context_fingerprint()
        ) :: t()
  def snapshot(
        %__MODULE__{} = cache,
        viewport_top,
        viewport_cache_key,
        gutter_w,
        line_count,
        cursor_line,
        buf_version,
        ctx_fingerprint
      ) do
    %{
      cache
      | fully_dirty?: false,
        last_viewport_top: viewport_top,
        last_viewport_cache_key: viewport_cache_key,
        last_gutter_w: gutter_w,
        last_line_count: line_count,
        last_cursor_line: cursor_line,
        last_buf_version: buf_version,
        last_context_fingerprint: ctx_fingerprint
    }
  end

  # ── Retained composed rows (#2287) ─────────────────────────────────────────

  @doc """
  Returns the `{row_id => {input_hash, Row.t()}}` map captured by the last
  semantic content build. The Builder consults it to skip recomposing rows
  whose cheap input fingerprint is unchanged.
  """
  @spec retained_rows(t()) :: %{optional(non_neg_integer()) => retained_row()}
  def retained_rows(%__MODULE__{retained_rows: rows}), do: rows

  @doc """
  Replaces the retained-row map with the current frame's composed rows.

  Stored wholesale (not merged) so the map stays bounded to the visible row
  set and never accumulates rows that scrolled out of view.
  """
  @spec put_retained_rows(t(), %{optional(non_neg_integer()) => retained_row()}) :: t()
  def put_retained_rows(%__MODULE__{} = cache, rows) when is_map(rows) do
    %{cache | retained_rows: rows}
  end

  @doc """
  Returns the `{durable_row_id => {input_hash, entries}}` map captured by the last
  semantic content build for wrapped windows. The Builder consults it to skip
  recomposing and re-wrapping logical lines whose input fingerprint is unchanged.
  """
  @spec retained_wrap_lines(t()) :: %{optional(non_neg_integer()) => retained_wrap_line()}
  def retained_wrap_lines(%__MODULE__{retained_wrap_lines: lines}), do: lines

  @doc """
  Replaces the retained wrapped-line map with the current frame's logical lines.

  Stored wholesale (not merged) so the map stays bounded to the visible logical
  lines and never accumulates lines that scrolled out of view.
  """
  @spec put_retained_wrap_lines(t(), %{optional(non_neg_integer()) => retained_wrap_line()}) ::
          t()
  def put_retained_wrap_lines(%__MODULE__{} = cache, lines) when is_map(lines) do
    %{cache | retained_wrap_lines: lines}
  end

  # ── Incremental residence build state (#2658) ──────────────────────────────

  @doc """
  Returns the persistent full-document residence build state, or `nil` when the
  window has not built on the residence path since the last reset. Carries the
  resident entry list and its incremental content digest across frames.
  """
  @spec resident_build(t()) :: MingaEditor.RenderModel.Window.ResidentBuild.t() | nil
  def resident_build(%__MODULE__{resident_build: state}), do: state

  @doc "Returns the persistent resident semantic state, or nil off residence."
  @spec resident_semantic_state(t()) ::
          MingaEditor.RenderModel.Window.ResidentSemanticState.t() | nil
  def resident_semantic_state(%__MODULE__{resident_semantic_state: state}), do: state

  @doc "Returns renderer-consumed deltas pending resident composition."
  @spec pending_edit_deltas(t()) :: [Minga.Buffer.EditDelta.t()]
  def pending_edit_deltas(%__MODULE__{pending_edit_deltas: deltas}), do: deltas

  @doc "Returns the atomic bounded snapshot for pending resident deltas."
  @spec changed_snapshot(t()) :: RenderSnapshot.t() | nil
  def changed_snapshot(%__MODULE__{changed_snapshot: snapshot}), do: snapshot

  @doc "Records the exact authorship revision from the same buffer observation as text."
  @spec with_review_lease(
          t(),
          RendererConsume.review_lease() | nil,
          RendererConsume.review_damage(),
          {:ok, [Minga.Buffer.EditDelta.t()]} | :reset_required
        ) :: t()
  def with_review_lease(%__MODULE__{} = cache, lease, :reset_required, _changes),
    do: %{cache | review_lease: lease, pending_review_damage: :reset_required}

  def with_review_lease(%__MODULE__{review_lease: lease} = cache, lease, _damage, _changes),
    do: cache

  def with_review_lease(
        %__MODULE__{review_lease: prior} = cache,
        lease,
        {:since, prior, added},
        {:ok, deltas}
      ) do
    pending =
      case cache.pending_review_damage do
        {:since, base, ranges} ->
          remapped = ReviewDamage.remap_ranges(ranges, deltas)
          {:since, base, ReviewDamage.merge_ranges(remapped, added)}

        nil ->
          {:since, prior, added}

        :reset_required ->
          :reset_required
      end

    %{cache | review_lease: lease, pending_review_damage: pending}
  end

  def with_review_lease(%__MODULE__{} = cache, lease, _other, _changes),
    do: %{cache | review_lease: lease, pending_review_damage: :reset_required}

  @doc "Retains the authored ranges only when their semantic gutter is built."
  @spec put_gutter_authorship(t(), Minga.RenderModel.Window.Gutter.Authorship.t() | nil) :: t()
  def put_gutter_authorship(
        %__MODULE__{gutter_authorship: authorship, pending_review_damage: nil} = cache,
        authorship
      ),
      do: cache

  def put_gutter_authorship(%__MODULE__{} = cache, authorship),
    do: %{cache | gutter_authorship: authorship, pending_review_damage: nil}

  @doc "Records the resident build and semantic state, consuming inputs even for a windowed build."
  @spec complete_resident_build(t(), ResidentBuild.t(), ResidentSemanticState.t()) :: t()
  @spec complete_resident_build(t(), nil, nil) :: t()
  def complete_resident_build(%__MODULE__{} = cache, build, semantics)
      when (is_struct(build, ResidentBuild) and is_struct(semantics, ResidentSemanticState)) or
             (is_nil(build) and is_nil(semantics)) do
    %{
      cache
      | resident_build: build,
        resident_semantic_state: semantics,
        pending_edit_deltas: [],
        changed_snapshot: nil,
        hydration_reason: nil
    }
  end

  @doc "Returns the immutable text presentation produced by the current cache state."
  @spec text_presentation(t()) :: TextPresentation.t() | nil
  def text_presentation(%__MODULE__{text_presentation: presentation}), do: presentation

  @doc "Stores the immutable text presentation produced by the current semantic build."
  @spec put_text_presentation(t(), TextPresentation.t()) :: t()
  def put_text_presentation(%__MODULE__{} = cache, %TextPresentation{} = presentation),
    do: %{cache | text_presentation: presentation}

  @doc "Returns the explicit reason for the next full resident hydration."
  @spec hydration_reason(t()) :: atom() | nil
  def hydration_reason(%__MODULE__{hydration_reason: reason}), do: reason

  # ── Scroll authority and residence flag (#2661) ─────────────────────────────

  @doc """
  Records the render pipeline's full-document residence decision for the frame.

  Lives in the render cache (not a top-level `Window` field) because the render
  cache is the only per-window struct the async render writeback copies back to
  the live window (`MingaEditor.State.merge_renderer_window/2`). The input layer
  reads it via `resident?/1`.
  """
  @spec set_resident(t(), boolean()) :: t()
  def set_resident(%__MODULE__{} = cache, resident?) when is_boolean(resident?) do
    %{cache | resident: resident?}
  end

  @doc "Returns the residence flag captured by the last rendered frame."
  @spec resident?(t()) :: boolean()
  def resident?(%__MODULE__{resident: resident}), do: resident

  @doc """
  Arms (or disarms) full-document residence for the next frame (#2679).

  First-paint-then-promote: a resident-eligible window renders viewport-windowed
  on its first frame after becoming eligible, arming promotion; the next frame
  sees `residence_armed?/1` true and emits full residence. This keeps the
  expensive O(document) first build off file-open first paint. The flag is reset
  by `reset/1` so a layout_generation rebuild (resize, font, wrap) re-defers.
  """
  @spec set_residence_armed(t(), boolean()) :: t()
  def set_residence_armed(%__MODULE__{} = cache, armed?) when is_boolean(armed?) do
    %{cache | residence_armed: armed?}
  end

  @doc "Returns whether residence was armed by the previous eligible frame (#2679)."
  @spec residence_armed?(t()) :: boolean()
  def residence_armed?(%__MODULE__{residence_armed: armed}), do: armed

  @doc "Returns the monotonic scroll-authority sequence (#2661)."
  @spec scroll_seq(t()) :: non_neg_integer()
  def scroll_seq(%__MODULE__{scroll_seq: seq}), do: seq

  @doc "Returns the highest authoritative scroll token (`Minga.RenderModel.Window.ScrollAuthority`) settled by this cache, `lastAuth` in the scroll model."
  @spec last_authoritative_seq(t()) :: non_neg_integer()
  def last_authoritative_seq(%__MODULE__{scroll_seq_last_authoritative: seq}), do: seq

  @doc "Returns the pane facts the last settled frame was drawn under, or nil before the first settle."
  @spec last_scroll_pane(t()) :: scroll_pane() | nil
  def last_scroll_pane(%__MODULE__{scroll_seq_last_pane: pane}), do: pane

  @doc """
  Rebases the last settled frame's cursor onto `change_seq`, or returns nil when no frame has settled.

  The cursor moves through the same bounded edits `rebased_last_anchor/7` uses. When those edits are unavailable it is only clamped to `last_text_line`.
  """
  @spec rebased_last_cursor(
          t(),
          non_neg_integer() | nil,
          EditHistory.t() | nil,
          [Minga.Buffer.ChangeLog.bounded_delta() | EditDelta.t()] | nil,
          non_neg_integer() | nil
        ) :: Minga.Buffer.position() | nil
  def rebased_last_cursor(
        %__MODULE__{scroll_seq_last_pane: nil},
        _change_seq,
        _hist,
        _fallback,
        _last_text_line
      ),
      do: nil

  def rebased_last_cursor(
        %__MODULE__{
          scroll_seq_last_pane: {_attachment, _geometry, _fold_gen, cursor},
          scroll_seq_last_sequence: last_seq
        },
        change_seq,
        edit_history,
        fallback_deltas,
        last_text_line
      )
      when is_integer(last_seq) and is_integer(change_seq) and change_seq > last_seq do
    deltas =
      case EditHistory.bounded_between(edit_history, last_seq, change_seq) do
        {:ok, entries} -> entries
        :unavailable -> fallback_deltas
      end

    case deltas do
      list when is_list(list) -> Enum.reduce(list, cursor, &shift_cursor/2)
      nil -> clamp_cursor(cursor, last_text_line)
    end
  end

  def rebased_last_cursor(
        %__MODULE__{scroll_seq_last_pane: {_attachment, _geometry, _fold_gen, cursor}},
        _change_seq,
        _hist,
        _fallback,
        _last_text_line
      ),
      do: cursor

  @spec shift_cursor(
          Minga.Buffer.ChangeLog.bounded_delta() | EditDelta.t(),
          Minga.Buffer.position()
        ) :: Minga.Buffer.position()
  defp shift_cursor({%EditDelta{} = delta, _old_last, new_last, _source}, cursor) do
    delta |> CursorShift.from_delta() |> CursorShift.move(cursor) |> clamp_cursor(new_last)
  end

  defp shift_cursor(%EditDelta{} = delta, cursor),
    do: delta |> CursorShift.from_delta() |> CursorShift.move(cursor)

  @spec clamp_cursor(Minga.Buffer.position(), non_neg_integer() | nil) :: Minga.Buffer.position()
  defp clamp_cursor({line, _col}, last) when is_integer(last) and line > last, do: {last, 0}
  defp clamp_cursor(cursor, _last), do: cursor

  @doc "Rebases the cache's last settled anchor onto `change_seq` in current fold coordinates."
  @spec rebased_last_anchor(
          t(),
          non_neg_integer() | nil,
          EditHistory.t() | nil,
          [Minga.Buffer.ChangeLog.bounded_delta() | EditDelta.t()] | nil,
          non_neg_integer() | nil,
          FoldMap.t(),
          boolean()
        ) :: MingaEditor.Viewport.scroll_anchor() | nil
  def rebased_last_anchor(
        %__MODULE__{scroll_seq_last_anchor: nil},
        _change_seq,
        _hist,
        _fallback,
        _last_text_line,
        _fold_map,
        _wrap_on?
      ),
      do: nil

  def rebased_last_anchor(
        %__MODULE__{
          scroll_seq_last_anchor: {l_line, l_off, l_left},
          scroll_seq_last_sequence: l_seq
        },
        change_seq,
        edit_history,
        fallback_deltas,
        last_text_line,
        fold_map,
        wrap_on?
      ) do
    rebased_line =
      rebase_line_between(
        l_line,
        l_seq,
        change_seq,
        edit_history,
        fallback_deltas,
        last_text_line
      )

    top =
      if wrap_on? or FoldMap.empty?(fold_map),
        do: rebased_line,
        else: FoldMap.buffer_to_visible(fold_map, rebased_line)

    {top, l_off, l_left}
  end

  @doc """
  Advances the scroll-authority sequence when this frame made a genuine
  BEAM-initiated scroll, and records the new baselines.

  `scroll_seq` bumps when EITHER of two independent signals fires:

  * **Authoritative marker (#2652):** `authoritative_seq` (the window's
    `Minga.RenderModel.Window.ScrollAuthority` token) moved past the largest token
    this cache settled against. The editor issues a new token for the commands
    that must discard a frontend offset, and the renderer issues one when it
    re-anchors to follow the cursor; the two halves of the token keep their
    values apart. The editor issues one at dispatch for always-authoritative
    viewport commands, and in the success branch of failable jumps (the
    `MingaEditor.Commands` `@authoritative_scroll_commands` comment is the
    source of truth for the set). This is the only signal that catches a jump
    landing exactly on the previous or echoed top (`zz` while already centered,
    a search hit already on screen), which the top comparison below cannot see.

  * **Anchor comparison:** `anchor` differs from both the previous committed anchor
    (`scroll_seq_last_anchor`) and the `echo_anchor` (a frontend-reported scroll, or a fold change that kept the top line). A move to
    the echoed anchor is the frontend's own report reflected
    back (a wheel/trackpad free scroll, always viewport-only), so it does not
    advance the sequence. The first settle after a fresh cache (nil baseline) does
    not bump via this path (it only records the baseline).

  The two signals are OR-combined into one bump, so a jump that both marks the
  counter and moves the top advances `scroll_seq` exactly once, never twice.

  The marker cannot latch: the render cache raises `scroll_seq_last_authoritative`
  to the observed token on every settle rather than the token being cleared on
  the live window, so a single new token causes at most one bump per rendered
  lineage.

  The `:pane` option records the `t:scroll_pane/0` this frame was drawn under, so
  the next frame can tell whether it is a stale pre-reanchor frame. Because the counter (`scroll_seq`) and both baselines live here and the
  render cache is written back to the live window, the sequence is monotonic per
  rendered lineage; overlapped in-flight frames can emit duplicate or regressing
  values, which the frontend tolerates (strict greater-than check, with anchor-key
  and reset_required covering discards).
  """
  @spec settle_scroll_seq(
          t(),
          MingaEditor.Viewport.scroll_anchor(),
          MingaEditor.Viewport.scroll_anchor() | nil,
          non_neg_integer(),
          keyword()
        ) :: t()
  def settle_scroll_seq(
        %__MODULE__{} = cache,
        anchor,
        echo_anchor,
        authoritative_seq,
        opts \\ []
      ) do
    fold_map = Keyword.get(opts, :fold_map, %FoldMap{folds: []})
    wrap_on? = Keyword.get(opts, :wrap_on, false)
    change_sequence = Keyword.get(opts, :change_sequence)
    edit_history = Keyword.get(opts, :edit_history)
    fallback_deltas = Keyword.get(opts, :fallback_deltas)
    last_text_line = Keyword.get(opts, :last_text_line)
    max_anchor_offset = Keyword.get(opts, :max_anchor_offset)

    norm_anchor = normalize_source_anchor(anchor, fold_map, wrap_on?)
    norm_echo = normalize_source_anchor(echo_anchor, fold_map, wrap_on?)

    rebased_last =
      rebase_last_anchor(
        cache,
        norm_anchor,
        change_sequence,
        edit_history,
        fallback_deltas,
        last_text_line,
        max_anchor_offset
      )

    authoritative_move? = authoritative_seq > cache.scroll_seq_last_authoritative

    anchor_move? =
      not is_nil(rebased_last) and norm_anchor != rebased_last and norm_anchor != norm_echo

    seq = if authoritative_move? or anchor_move?, do: cache.scroll_seq + 1, else: cache.scroll_seq

    %{
      cache
      | scroll_seq: seq,
        scroll_seq_last_anchor: norm_anchor,
        scroll_seq_last_sequence: change_sequence || cache.scroll_seq_last_sequence,
        scroll_seq_last_authoritative:
          max(authoritative_seq, cache.scroll_seq_last_authoritative),
        scroll_seq_last_pane: Keyword.get(opts, :pane, cache.scroll_seq_last_pane)
    }
  end

  @spec normalize_source_anchor(
          MingaEditor.Viewport.scroll_anchor() | nil,
          FoldMap.t(),
          boolean()
        ) :: MingaEditor.Viewport.scroll_anchor() | nil
  defp normalize_source_anchor(nil, _fold_map, _wrap_on?), do: nil

  defp normalize_source_anchor({line, off, left}, _fold_map, true), do: {line, off, left}

  defp normalize_source_anchor({line, off, left}, %FoldMap{folds: []}, _wrap_on?),
    do: {line, off, left}

  defp normalize_source_anchor({line, off, left}, %FoldMap{} = fold_map, false),
    do: {FoldMap.visible_to_buffer(fold_map, line), off, left}

  @spec rebase_last_anchor(
          t(),
          MingaEditor.Viewport.scroll_anchor() | nil,
          non_neg_integer() | nil,
          EditHistory.t() | nil,
          [Minga.Buffer.ChangeLog.bounded_delta() | EditDelta.t()] | nil,
          non_neg_integer() | nil,
          (non_neg_integer() -> non_neg_integer()) | nil
        ) :: MingaEditor.Viewport.scroll_anchor() | nil
  defp rebase_last_anchor(
         %__MODULE__{scroll_seq_last_anchor: nil},
         _norm_anchor,
         _seq,
         _hist,
         _fallback,
         _last_line,
         _max_off
       ),
       do: nil

  defp rebase_last_anchor(
         %__MODULE__{
           scroll_seq_last_anchor: {l_line, l_off, l_left},
           scroll_seq_last_sequence: last_seq
         },
         norm_anchor,
         change_seq,
         edit_history,
         fallback_deltas,
         last_text_line,
         max_anchor_offset
       ) do
    rebased_line =
      rebase_line_between(
        l_line,
        last_seq,
        change_seq,
        edit_history,
        fallback_deltas,
        last_text_line
      )

    rebased_off =
      case norm_anchor do
        {^rebased_line, norm_off, ^l_left}
        when is_function(max_anchor_offset, 1) and l_off > norm_off ->
          min(l_off, max_anchor_offset.(rebased_line))

        _other ->
          l_off
      end

    {rebased_line, rebased_off, l_left}
  end

  @spec rebase_line_between(
          non_neg_integer(),
          non_neg_integer() | nil,
          non_neg_integer() | nil,
          EditHistory.t() | nil,
          [Minga.Buffer.ChangeLog.bounded_delta() | EditDelta.t()] | nil,
          non_neg_integer() | nil
        ) :: non_neg_integer()
  defp rebase_line_between(
         line,
         last_seq,
         change_seq,
         edit_history,
         fallback_deltas,
         last_text_line
       )
       when is_integer(last_seq) and is_integer(change_seq) and change_seq > last_seq do
    deltas =
      case EditHistory.bounded_between(edit_history, last_seq, change_seq) do
        {:ok, entries} -> entries
        :unavailable -> fallback_deltas
      end

    case deltas do
      list when is_list(list) ->
        shift_line_through_deltas(line, list, last_text_line)

      nil ->
        if is_integer(last_text_line), do: min(line, last_text_line), else: line
    end
  end

  defp rebase_line_between(line, _last_seq, _change_seq, _edit_history, _fallback, last_text_line) do
    if is_integer(last_text_line), do: min(line, last_text_line), else: line
  end

  @spec shift_line_through_deltas(
          non_neg_integer(),
          [Minga.Buffer.ChangeLog.bounded_delta() | EditDelta.t()],
          non_neg_integer() | nil
        ) ::
          non_neg_integer()
  defp shift_line_through_deltas(line, [], _final_last), do: line

  defp shift_line_through_deltas(line, deltas, final_last) do
    # Rebase directly across exact per-delta `{old_last, new_last}` bounds captured in
    # `ChangeLog`/`EditHistory`, avoiding backwards net-delta reconstruction when trailing newlines
    # toggle on single-line edits. If an entry has no explicit bounds (synthetic tests), carry
    # `EditDelta.shift_line/2` and only clamp against `final_last` if provided at the end.
    unbounded? =
      Enum.any?(deltas, fn
        {_delta, old_last, new_last, _source}
        when is_integer(old_last) and is_integer(new_last) ->
          false

        _ ->
          true
      end)

    rebased =
      Enum.reduce(deltas, line, fn
        {%EditDelta{} = delta, old_last, new_last, _source}, acc
        when is_integer(old_last) and is_integer(new_last) ->
          EditDelta.shift_scroll_line(acc, delta, old_last, new_last)

        {%EditDelta{} = delta, _old_last, _new_last, _source}, acc ->
          EditDelta.shift_line(acc, delta)

        %EditDelta{} = delta, acc ->
          EditDelta.shift_line(acc, delta)
      end)

    if unbounded? and is_integer(final_last), do: min(rebased, final_last), else: rebased
  end

  @doc "Records whether this frame cursor-follow re-anchored the viewport."
  @spec put_reanchor_auth_seq(t(), non_neg_integer() | nil) :: t()
  def put_reanchor_auth_seq(%__MODULE__{} = cache, seq),
    do: %{cache | scroll_reanchor_auth_seq: seq}
end
