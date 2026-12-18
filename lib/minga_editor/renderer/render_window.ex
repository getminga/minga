defmodule MingaEditor.Renderer.RenderWindow do
  @moduledoc """
  Renderer-owned working window materialized from `WindowIntent` plus a `WindowCache`.

  The editor owns live window construction, content switching, popup, fold,
  textobject, and viewport gesture mutations. This carrier keeps only the
  per-frame fields and cache-facing operations the render pipeline needs.

  ## Render cache and full invalidation

  The cache tracks full invalidation for frame classification. The semantic
  `RenderModel.Window.Builder` decides row reuse independently.

  Tracking fields (`last_viewport_top`, `last_viewport_cache_key`,
  `last_gutter_w`, `last_line_count`, `last_cursor_line`, `last_buf_version`)
  store the values from the previous frame. The Scroll stage compares current
  values against these to detect full-invalidation triggers automatically.
  """

  alias Minga.Buffer
  alias Minga.Buffer.ChangeLog
  alias MingaEditor.FoldMap
  alias Minga.Editing.Fold.Range, as: FoldRange
  alias MingaEditor.Viewport
  alias MingaEditor.Window, as: EditorWindow
  alias MingaEditor.Window.Content
  alias MingaEditor.RenderPipeline.WindowIntent
  alias MingaEditor.Renderer.WindowCache, as: RenderCache
  alias MingaEditor.Window.ScrollVelocity
  alias Minga.RenderModel.Window.ScrollAuthority
  alias MingaEditor.UI.Popup.Active, as: PopupActive

  @typedoc "Unique identifier for a window."
  @type id :: pos_integer()

  @fields [
    :id,
    :accessibility_generation,
    :content,
    :fills_editor,
    :viewport,
    :cursor,
    :fold_map,
    :fold_ranges,
    :popup_meta,
    :render_cache,
    :scroll_velocity,
    :scroll_detach_cursor,
    :scroll_echo_anchor,
    :authoritative_scroll_seq,
    :scroll_ack,
    :fold_generation,
    :horizontal_pan_ack
  ]

  @type t :: %__MODULE__{
          id: id(),
          accessibility_generation: pos_integer(),
          fills_editor: boolean(),
          content: Content.t(),
          viewport: Viewport.t(),
          content_fit: {pos_integer(), pos_integer()} | nil,
          row_fit: {pos_integer(), pos_integer(), boolean(), pos_integer()} | nil,
          cursor: Buffer.position(),
          fold_map: FoldMap.t(),
          fold_ranges: [FoldRange.t()],
          popup_meta: PopupActive.t() | nil,
          render_cache: RenderCache.t(),
          source_authorship: MingaEditor.Renderer.SourceAuthorship.t() | nil,
          scroll_velocity: ScrollVelocity.t(),
          scroll_detach_cursor: Buffer.position() | nil,
          scroll_echo_anchor: Viewport.scroll_anchor() | nil,
          authoritative_scroll_seq: non_neg_integer(),
          scroll_ack: non_neg_integer(),
          fold_generation: non_neg_integer(),
          horizontal_pan_ack: non_neg_integer(),
          editor_content_epoch: non_neg_integer(),
          anchor_sequence: ChangeLog.sequence() | nil,
          cursor_sequence: ChangeLog.sequence() | nil,
          wheel_gen: non_neg_integer(),
          last_wheel_auth_seq: non_neg_integer(),
          geometry_gen: non_neg_integer(),
          reattached?: boolean(),
          stale_pre_reanchor?: boolean()
        }

  @enforce_keys @fields
  defstruct @fields ++
              [
                content_fit: nil,
                row_fit: nil,
                source_authorship: nil,
                editor_content_epoch: 0,
                anchor_sequence: nil,
                cursor_sequence: nil,
                wheel_gen: 0,
                last_wheel_auth_seq: 0,
                geometry_gen: 0,
                reattached?: false,
                stale_pre_reanchor?: false
              ]

  @spec materialize(
          MingaEditor.Window.id(),
          WindowIntent.t(),
          RenderCache.t(),
          MingaEditor.Renderer.SourceAuthorship.t() | nil
        ) :: t()
  def materialize(id, %WindowIntent{} = carrier, %RenderCache{} = cache, source \\ nil) do
    %__MODULE__{
      id: id,
      accessibility_generation: carrier.accessibility_generation,
      content: carrier.content,
      fills_editor: carrier.fills_editor,
      viewport: carrier.viewport,
      content_fit: carrier.content_fit,
      row_fit: carrier.row_fit,
      cursor: carrier.cursor,
      fold_map: carrier.fold_map,
      fold_ranges: carrier.fold_ranges,
      popup_meta: carrier.popup_meta,
      render_cache: cache,
      source_authorship: source,
      scroll_velocity: carrier.scroll_velocity,
      scroll_detach_cursor: carrier.scroll_detach_cursor,
      scroll_echo_anchor: carrier.scroll_echo_anchor,
      authoritative_scroll_seq: carrier.authoritative_scroll_seq,
      scroll_ack: carrier.scroll_ack,
      fold_generation: carrier.fold_generation,
      horizontal_pan_ack: carrier.horizontal_pan_ack,
      editor_content_epoch: carrier.editor_content_epoch,
      anchor_sequence: carrier.anchor_sequence,
      cursor_sequence: carrier.cursor_sequence,
      wheel_gen: carrier.wheel_gen,
      last_wheel_auth_seq: carrier.last_wheel_auth_seq,
      geometry_gen: carrier.geometry_gen
    }
  end

  # ── Viewport ────────────────────────────────────────────────────────────────

  @doc "Stores the computed viewport for this window."
  @spec set_viewport(t(), Viewport.t()) :: t()
  def set_viewport(%__MODULE__{} = window, %Viewport{} = viewport) do
    %{window | viewport: viewport}
  end

  @doc "Stores the renderer-local cursor for this window."
  @spec set_cursor(t(), Buffer.position()) :: t()
  def set_cursor(%__MODULE__{} = window, cursor), do: %{window | cursor: cursor}

  @doc """
  Records whether this window is a full-document resident window (#2653/#2658).

  Stored in the render cache because residence is a renderer-computed value and
  the render cache is the only per-window struct copied back from the async
  render pipeline (see `MingaEditor.State.merge_renderer_window/2`). The input
  layer (mouse wheel/trackpad handling) reads it via `resident?/1` so it can
  branch on residence without recomputing it. Stale by at most one frame, which
  is harmless: residence is a document-size property that doesn't flip mid-gesture.
  """
  @spec set_resident(t(), boolean()) :: t()
  def set_resident(%__MODULE__{render_cache: cache} = window, resident?)
      when is_boolean(resident?) do
    %{window | render_cache: RenderCache.set_resident(cache, resident?)}
  end

  @doc "Returns whether this window was a full-document resident window as of the last rendered frame."
  @spec resident?(t()) :: boolean()
  def resident?(%__MODULE__{render_cache: cache}), do: RenderCache.resident?(cache)

  @doc "Arms or disarms residence promotion for the next frame (#2679 first-paint-then-promote)."
  @spec set_residence_armed(t(), boolean()) :: t()
  def set_residence_armed(%__MODULE__{render_cache: cache} = window, armed?)
      when is_boolean(armed?) do
    %{window | render_cache: RenderCache.set_residence_armed(cache, armed?)}
  end

  @doc "Returns whether residence was armed by the previous eligible frame (#2679)."
  @spec residence_armed?(t()) :: boolean()
  def residence_armed?(%__MODULE__{render_cache: cache}), do: RenderCache.residence_armed?(cache)

  @doc "Returns the renderer-owned monotonic scroll-authority sequence."
  @spec scroll_seq(t()) :: non_neg_integer()
  def scroll_seq(%__MODULE__{render_cache: cache}), do: RenderCache.scroll_seq(cache)

  @doc "Returns the window's authoritative scroll token (`Minga.RenderModel.Window.ScrollAuthority`)."
  @spec authoritative_scroll_seq(t()) :: non_neg_integer()
  def authoritative_scroll_seq(%__MODULE__{authoritative_scroll_seq: seq}), do: seq

  @doc "Returns the latest acknowledged client vertical scroll sequence."
  @spec scroll_ack(t()) :: non_neg_integer()
  def scroll_ack(%__MODULE__{scroll_ack: ack}), do: ack

  @doc "Returns the monotonic fold generation counter for this window."
  @spec fold_generation(t()) :: non_neg_integer()
  def fold_generation(%__MODULE__{fold_generation: gen}), do: gen

  @doc "Clears any stale per-frame cursor-follow reanchor or reattach marker at the start of scroll prefetch."
  @spec clear_reanchor_observation(t()) :: t()
  def clear_reanchor_observation(%__MODULE__{render_cache: cache} = window) do
    %{
      window
      | render_cache: RenderCache.put_reanchor_auth_seq(cache, nil),
        reattached?: false,
        stale_pre_reanchor?: false
    }
  end

  @doc """
  Records a cursor-follow re-anchor on the render window and propagates it via observation.

  The renderer issues its own token (`ScrollAuthority.next_renderer/2`, `NextRendAuth` in the scroll model) above both the editor's token and the last token this cache settled, so it never repeats a token the editor issued or will issue.
  """
  @spec record_cursor_follow_reanchor(t()) :: t()
  def record_cursor_follow_reanchor(
        %__MODULE__{authoritative_scroll_seq: auth_seq, render_cache: cache} = window
      ) do
    next_auth = ScrollAuthority.next_renderer(auth_seq, RenderCache.last_authoritative_seq(cache))

    %{
      window
      | authoritative_scroll_seq: next_auth,
        scroll_echo_anchor: nil,
        scroll_detach_cursor: nil,
        render_cache: RenderCache.put_reanchor_auth_seq(cache, next_auth)
    }
  end

  @doc """
  Records that a buffer edit forced this render window to a new top line while the renderer stepped it through edits the editor had not yet applied.

  It drops the wheel detachment like an editor jump, but the renderer issues the token (`ScrollAuthority.next_renderer/2`), as `StepRecEdit` does for the renderer in the scroll model, so it cannot repeat a token the editor issues.
  """
  @spec record_edit_reanchor(t()) :: t()
  def record_edit_reanchor(
        %__MODULE__{authoritative_scroll_seq: auth_seq, render_cache: cache} = window
      ) do
    %{
      window
      | authoritative_scroll_seq:
          ScrollAuthority.next_renderer(auth_seq, RenderCache.last_authoritative_seq(cache)),
        scroll_detach_cursor: nil,
        scroll_echo_anchor: nil,
        scroll_velocity: ScrollVelocity.new()
    }
  end

  @doc """
  Raises the frame's token to the last token this cache settled when the editor has not caught up with it yet.

  A frame never carries a token below one the renderer already sent for this window, even when the receipt that would have taught the editor that token was superseded (`AuthMax(s.auth, r.lastAuth)` in the scroll model). Otherwise the frontend would stamp its next wheel report with the older token and the renderer would treat that report as sent before its own re-anchor.

  When the editor's token is older than that one (`pre_last_auth?`), the wheel echo is dropped as well, as the model's `echoEff` does: the top this frame keeps was set by a wheel sent before the renderer's last move, so the frontend must be told about it as a renderer move and not have it pass as its own echo.
  """
  @spec adopt_settled_authority(t(), boolean()) :: t()
  def adopt_settled_authority(
        %__MODULE__{authoritative_scroll_seq: auth_seq, render_cache: cache} = window,
        pre_last_auth?
      )
      when is_boolean(pre_last_auth?) do
    window = %{
      window
      | authoritative_scroll_seq: max(auth_seq, RenderCache.last_authoritative_seq(cache))
    }

    if pre_last_auth?, do: %{window | scroll_echo_anchor: nil}, else: window
  end

  @doc """
  Issues a renderer token for a frame that moves the view away from the last anchor this cache settled, while the editor has not caught up with the last token.

  This is `anchorSuperseded` in the scroll model's `RenderStep`. The frame is not the stale one (the pane's facts changed, for example a resize), so it keeps its own top, and that top differs from where the frontend last drew this window. The move needs a token of its own, because a wheel the frontend sent while it showed the earlier frame carries the last token and the editor only rejects strictly older ones. The wheel echo is dropped for the same reason `adopt_settled_authority/2` drops it.
  """
  @spec supersede_settled_anchor(t()) :: t()
  def supersede_settled_anchor(
        %__MODULE__{authoritative_scroll_seq: auth_seq, render_cache: cache} = window
      ) do
    %{
      window
      | authoritative_scroll_seq:
          ScrollAuthority.next_renderer(auth_seq, RenderCache.last_authoritative_seq(cache)),
        scroll_echo_anchor: nil
    }
  end

  @doc "Marks whether the active cursor moved away from the wheel detach marker this frame."
  @spec put_reattached(t(), boolean()) :: t()
  def put_reattached(%__MODULE__{} = window, reattached?) when is_boolean(reattached?),
    do: %{window | reattached?: reattached?}

  @doc "Records a stale pre-reanchor frame whose observation carries rebased lastAnchor forward."
  @spec mark_stale_pre_reanchor(t(), non_neg_integer()) :: t()
  def mark_stale_pre_reanchor(%__MODULE__{} = window, cache_auth_seq)
      when is_integer(cache_auth_seq) do
    %{
      window
      | authoritative_scroll_seq: max(window.authoritative_scroll_seq, cache_auth_seq),
        scroll_detach_cursor: nil,
        scroll_echo_anchor: nil,
        stale_pre_reanchor?: true
    }
  end

  @doc "Steps unseen buffer edits onto this render window before fitting or cursor-following."
  @spec step_changes(
          t(),
          [ChangeLog.bounded_delta()] | :reset_required,
          boolean(),
          ChangeLog.sequence() | nil,
          non_neg_integer() | nil,
          boolean()
        ) :: t()
  def step_changes(
        %__MODULE__{} = window,
        changes,
        active?,
        final_sequence,
        fallback_last_line,
        follow_inactive_cursor?
      ) do
    EditorWindow.step_changes(
      window,
      changes,
      active?,
      final_sequence,
      fallback_last_line,
      follow_inactive_cursor?
    )
  end

  @spec settle_scroll_seq(t(), keyword()) :: t()
  def settle_scroll_seq(
        %__MODULE__{
          render_cache: cache,
          viewport: %Viewport{} = viewport,
          scroll_echo_anchor: echo_anchor,
          authoritative_scroll_seq: auth_seq,
          fold_map: fold_map
        } = window,
        opts \\ []
      ) do
    anchor = Viewport.scroll_anchor(viewport)

    opts =
      opts
      |> Keyword.put_new(:fold_map, fold_map)
      |> Keyword.put_new(:pane, scroll_pane(window))

    %{
      window
      | render_cache: RenderCache.settle_scroll_seq(cache, anchor, echo_anchor, auth_seq, opts)
    }
  end

  @spec scroll_pane(t()) :: RenderCache.scroll_pane()
  defp scroll_pane(%__MODULE__{} = window),
    do: {window.editor_content_epoch, window.geometry_gen, window.fold_generation, window.cursor}

  @doc "Tests whether this frame should follow the cursor without changing the editor's gesture."
  @spec scroll_follow_cursor?(t(), Buffer.position(), integer()) :: boolean()
  def scroll_follow_cursor?(%__MODULE__{scroll_detach_cursor: nil}, _cursor_pos, _now_ms),
    do: true

  def scroll_follow_cursor?(
        %__MODULE__{scroll_detach_cursor: detach_cursor},
        cursor_pos,
        _now_ms
      ) do
    detach_cursor !== cursor_pos
  end

  # ── Full invalidation ─────────────────────────────────────────────────────

  @doc "Marks the window fully dirty without discarding retained rows or requesting a reset."
  @spec mark_fully_dirty(t()) :: t()
  def mark_fully_dirty(%__MODULE__{render_cache: cache} = window) do
    %{window | render_cache: RenderCache.mark_fully_dirty(cache)}
  end

  @doc """
  Fully invalidates the window's render cache.

  Clears all caches and resets tracking fields to sentinels so the next
  render pass starts from scratch. Use this when the window's buffer
  changes, on resize, or any other event that makes all cached draws
  invalid.
  """
  @spec invalidate(t()) :: t()
  def invalidate(%__MODULE__{render_cache: cache} = window) do
    %{window | render_cache: RenderCache.reset(cache)}
  end

  @doc "Returns the retained composed rows from the previous semantic content build (#2287)."
  @spec retained_rows(t()) :: %{optional(non_neg_integer()) => RenderCache.retained_row()}
  def retained_rows(%__MODULE__{render_cache: cache}), do: RenderCache.retained_rows(cache)

  @doc "Stores the current frame's retained composed rows for upstream reuse next frame (#2287)."
  @spec put_retained_rows(t(), %{optional(non_neg_integer()) => RenderCache.retained_row()}) ::
          t()
  def put_retained_rows(%__MODULE__{render_cache: cache} = window, rows) do
    %{window | render_cache: RenderCache.put_retained_rows(cache, rows)}
  end

  @doc "Returns the retained wrapped logical lines from the previous semantic content build (#2287)."
  @spec retained_wrap_lines(t()) ::
          %{optional(non_neg_integer()) => RenderCache.retained_wrap_line()}
  def retained_wrap_lines(%__MODULE__{render_cache: cache}),
    do: RenderCache.retained_wrap_lines(cache)

  @doc "Stores the current frame's retained wrapped logical lines for upstream reuse next frame (#2287)."
  @spec put_retained_wrap_lines(
          t(),
          %{optional(non_neg_integer()) => RenderCache.retained_wrap_line()}
        ) :: t()
  def put_retained_wrap_lines(%__MODULE__{render_cache: cache} = window, lines) do
    %{window | render_cache: RenderCache.put_retained_wrap_lines(cache, lines)}
  end

  @doc "Reconciles durable logical-line identities from an atomic buffer snapshot."
  @spec sync_line_identity(t(), Minga.Buffer.RenderSnapshot.t()) :: t()
  def sync_line_identity(
        %__MODULE__{render_cache: cache, content: {:buffer, buffer}} = window,
        snapshot
      ) do
    %{window | render_cache: RenderCache.sync_line_identity(cache, buffer, snapshot)}
  end

  @doc "Overlays renderer-owned committed lineage onto a window snapshot."
  @spec put_lineage(
          t(),
          Minga.RenderModel.Window.LineIdentity.t(),
          non_neg_integer()
        ) :: t()
  def put_lineage(
        %__MODULE__{render_cache: cache, content: {:buffer, buffer}} = window,
        identity,
        sequence
      ) do
    %{window | render_cache: RenderCache.put_lineage(cache, buffer, identity, sequence)}
  end

  @doc "Returns the renderer-consumed `{version, sequence}` pinned for bounded line fetches."
  @spec expected_buffer_revision(t()) :: {non_neg_integer(), non_neg_integer()} | nil
  def expected_buffer_revision(%__MODULE__{render_cache: cache}),
    do: RenderCache.fetch_revision(cache)

  @doc "Returns the producer-owned stable row-slot allocator."
  @spec row_slot_allocator(t()) :: Minga.RenderModel.Window.RowSlotAllocator.t()
  def row_slot_allocator(%__MODULE__{render_cache: cache}) do
    RenderCache.row_slot_allocator(cache)
  end

  @doc "Stores the producer-owned stable row-slot allocator."
  @spec put_row_slot_allocator(t(), Minga.RenderModel.Window.RowSlotAllocator.t()) :: t()
  def put_row_slot_allocator(%__MODULE__{render_cache: cache} = window, allocator) do
    %{window | render_cache: RenderCache.put_row_slot_allocator(cache, allocator)}
  end

  @doc "Returns the applied buffer change sequence for durable line identity."
  @spec applied_change_sequence(t()) :: non_neg_integer()
  def applied_change_sequence(%__MODULE__{render_cache: cache}) do
    RenderCache.applied_change_sequence(cache)
  end

  @doc "Explicitly rebuilds durable content identity in a fresh epoch."
  @spec reset_content_identity(t(), Minga.Buffer.RenderSnapshot.t()) :: t()
  def reset_content_identity(
        %__MODULE__{render_cache: cache, content: {:buffer, buffer}} = window,
        snapshot
      ) do
    %{window | render_cache: RenderCache.reset_content_identity(cache, buffer, snapshot)}
  end

  @doc "Returns the window's durable content epoch."
  @spec content_epoch(t()) :: non_neg_integer()
  def content_epoch(%__MODULE__{render_cache: cache}), do: RenderCache.content_epoch(cache)

  @doc "Returns the window's durable logical-line identity sequence."
  @spec line_identity(t()) :: Minga.RenderModel.Window.LineIdentity.t() | nil
  def line_identity(%__MODULE__{render_cache: cache}), do: RenderCache.line_identity(cache)

  @doc "Returns the explicit reason for the next resident hydration."
  @spec hydration_reason(t()) :: atom() | nil
  def hydration_reason(%__MODULE__{render_cache: cache}), do: RenderCache.hydration_reason(cache)

  @doc "Returns renderer-consumed edit deltas pending resident composition."
  @spec pending_edit_deltas(t()) :: [Minga.Buffer.EditDelta.t()]
  def pending_edit_deltas(%__MODULE__{render_cache: cache}),
    do: RenderCache.pending_edit_deltas(cache)

  @doc "Returns the atomic bounded snapshot for pending resident deltas."
  @spec changed_snapshot(t()) :: Minga.Buffer.RenderSnapshot.t() | nil
  def changed_snapshot(%__MODULE__{render_cache: cache}),
    do: RenderCache.changed_snapshot(cache)

  @doc "Returns the persistent full-document residence build state (#2658)."
  @spec resident_build(t()) :: MingaEditor.RenderModel.Window.ResidentBuild.t() | nil
  def resident_build(%__MODULE__{render_cache: cache}), do: RenderCache.resident_build(cache)

  @doc "Returns the persistent resident semantic state."
  @spec resident_semantic_state(t()) ::
          MingaEditor.RenderModel.Window.ResidentSemanticState.t() | nil
  def resident_semantic_state(%__MODULE__{render_cache: cache}),
    do: RenderCache.resident_semantic_state(cache)

  @doc "Records the completed resident build and consumes its pending inputs."
  @spec complete_resident_build(
          t(),
          MingaEditor.RenderModel.Window.ResidentBuild.t(),
          MingaEditor.RenderModel.Window.ResidentSemanticState.t()
        ) :: t()
  @spec complete_resident_build(t(), nil, nil) :: t()
  def complete_resident_build(%__MODULE__{render_cache: cache} = window, build, semantics) do
    %{window | render_cache: RenderCache.complete_resident_build(cache, build, semantics)}
  end

  @doc "Returns the renderer-owned immutable text presentation for this window."
  @spec text_presentation(t()) :: MingaEditor.Renderer.TextPresentation.t() | nil
  def text_presentation(%__MODULE__{render_cache: cache}),
    do: RenderCache.text_presentation(cache)

  @doc "Stores the immutable text presentation produced by the semantic content build."
  @spec put_text_presentation(t(), MingaEditor.Renderer.TextPresentation.t()) :: t()
  def put_text_presentation(%__MODULE__{render_cache: cache} = window, presentation) do
    %{window | render_cache: RenderCache.put_text_presentation(cache, presentation)}
  end

  @doc "Retains the authored gutter emitted by the semantic window build."
  @spec put_gutter_authorship(t(), Minga.RenderModel.Window.Gutter.t() | nil) :: t()
  def put_gutter_authorship(%__MODULE__{render_cache: cache} = window, gutter) do
    authorship = if gutter, do: gutter.authorship
    %{window | render_cache: RenderCache.put_gutter_authorship(cache, authorship)}
  end

  @doc """
  Checks current frame parameters against last-frame tracking fields
  and marks the cache fully dirty if any structural input changed.

  Structural triggers (checked here): viewport scroll, gutter width,
  line count, buffer version, first frame (sentinel values).

  Context triggers (checked separately via `detect_context_change/2`):
  visual selection, search matches, syntax highlights, diagnostic signs,
  git signs, viewport horizontal scroll, active status, theme colors.
  """
  @spec detect_invalidation(
          t(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer()
        ) :: t()
  def detect_invalidation(
        %__MODULE__{render_cache: cache} = window,
        viewport_top,
        gutter_w,
        line_count,
        buf_version
      ) do
    %{
      window
      | render_cache:
          RenderCache.detect_invalidation(cache, viewport_top, gutter_w, line_count, buf_version)
    }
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
        %__MODULE__{render_cache: cache} = window,
        viewport_top,
        gutter_w,
        line_count,
        buf_version,
        cursor_line
      ) do
    %{
      window
      | render_cache:
          RenderCache.detect_invalidation(
            cache,
            viewport_top,
            viewport_top,
            gutter_w,
            line_count,
            buf_version,
            cursor_line
          )
    }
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
        %__MODULE__{render_cache: cache} = window,
        viewport_top,
        viewport_cache_key,
        gutter_w,
        line_count,
        buf_version,
        cursor_line
      ) do
    %{
      window
      | render_cache:
          RenderCache.detect_invalidation(
            cache,
            viewport_top,
            viewport_cache_key,
            gutter_w,
            line_count,
            buf_version,
            cursor_line
          )
    }
  end

  @doc """
  Compares the current render context fingerprint against the last frame's.

  Marks the cache fully dirty when visual selection, search matches, syntax
  highlights, diagnostic signs, git signs, horizontal scroll, active status,
  or theme colors change.
  """
  @spec detect_context_change(t(), RenderCache.context_fingerprint()) :: t()
  def detect_context_change(%__MODULE__{render_cache: cache} = window, fingerprint) do
    %{window | render_cache: RenderCache.detect_context_change(cache, fingerprint)}
  end

  @doc "Marks the next retained GUI frame as a frontend-state reset without discarding TUI draw caches."
  @spec mark_frontend_reset_pending(t()) :: t()
  def mark_frontend_reset_pending(%__MODULE__{render_cache: cache} = window) do
    %{window | render_cache: RenderCache.mark_reset_pending(cache)}
  end

  @doc "Prepares the retained GUI content epoch and scroll reset flag for the current frame."
  @spec prepare_render_epoch(t(), term(), term()) ::
          {t(), non_neg_integer(), boolean(), boolean()}
  def prepare_render_epoch(
        %__MODULE__{render_cache: cache} = window,
        reset_fingerprint,
        scroll_reset_fingerprint \\ nil
      ) do
    {cache, epoch, full_refresh?, scroll_reset_required?} =
      RenderCache.prepare_scroll_epoch(cache, reset_fingerprint, scroll_reset_fingerprint)

    {%{window | render_cache: cache}, epoch, full_refresh?, scroll_reset_required?}
  end

  @doc "Returns a cached wrapped visual row total when the key matches."
  @spec cached_total_visual_rows(t(), term()) :: non_neg_integer() | nil
  def cached_total_visual_rows(%__MODULE__{render_cache: cache}, key) do
    RenderCache.cached_total_visual_rows(cache, key)
  end

  @doc "Stores the wrapped visual row total for the current cache key."
  @spec put_total_visual_rows(t(), term(), non_neg_integer()) :: t()
  def put_total_visual_rows(%__MODULE__{render_cache: cache} = window, key, total) do
    %{window | render_cache: RenderCache.put_total_visual_rows(cache, key, total)}
  end

  @doc """
  Snapshots tracking fields after a successful render pass.

  Clears full invalidation and records the current frame's parameters so the
  next frame can detect what changed, including changes to its render context.
  """
  @spec snapshot_after_render(
          t(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          RenderCache.context_fingerprint()
        ) :: t()
  def snapshot_after_render(
        %__MODULE__{render_cache: cache} = window,
        viewport_top,
        gutter_w,
        line_count,
        cursor_line,
        buf_version,
        ctx_fingerprint
      ) do
    %{
      window
      | render_cache:
          RenderCache.snapshot(
            cache,
            viewport_top,
            viewport_top,
            gutter_w,
            line_count,
            cursor_line,
            buf_version,
            ctx_fingerprint
          )
    }
  end

  @spec snapshot_after_render(
          t(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          RenderCache.context_fingerprint()
        ) :: t()
  def snapshot_after_render(
        %__MODULE__{render_cache: cache} = window,
        viewport_top,
        viewport_cache_key,
        gutter_w,
        line_count,
        cursor_line,
        buf_version,
        ctx_fingerprint
      ) do
    %{
      window
      | render_cache:
          RenderCache.snapshot(
            cache,
            viewport_top,
            viewport_cache_key,
            gutter_w,
            line_count,
            cursor_line,
            buf_version,
            ctx_fingerprint
          )
    }
  end
end
