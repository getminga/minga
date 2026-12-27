------------------------------- MODULE Scroll -------------------------------
(***************************************************************************)
(* First-principles specification of scroll ownership and reconciliation between the BEAM editor core and Minga's live native frontends (macOS Swift/Metal and Linux Rust/GTK4). *)
(*                                                                         *)
(* Ownership contract (docs/agents/rendering-ownership.md, ADR-0001):      *)
(* - The BEAM owns buffer content, cursor position (line and column), wheel detachment, committed viewport anchor, authoritative scroll sequencing, and cursor-follow. *)
(* - Buffer edits mutate Buffer.Process synchronously and publish asynchronous BufferChangedEvent notifications to MingaEditor while prefetch renders can read all visible panes before notifications arrive; each pane tracks anchorVer so edits apply at most once across scroll snapshots, wheel re-anchors, and notification delivery. *)
(* - Ordinary cursor moves (including horizontal moves on an offscreen line) leave wheel detachment intact until the renderer emits a reattached/reanchored receipt and MingaEditor integrates it, without clobbering any newer wheel intent or losing its detach/echo ownership. *)
(* - Replacing the buffer shown by an existing pane ID advances the pane's content epoch, attachment identity, and authoritative scroll sequence, emits reset_required on the first replacement frame, resets frontend local presentation, and rejects stale-epoch wheel intents from the prior buffer even when buffer sequences numerically match. *)
(* - Non-replacement row-store epoch changes advance content_epoch without emitting reset_required and keep frontend local presentation and valid same-attachment wheel intents intact, while renderer-only identity resets (RowSlotExhaustedError in content.ex) advance the renderer epoch and emit reset_required on the rendered frame without advancing the editor's wheel fence until Observe integrates the receipt. *)
(* - Each frontend owns pixel-native row fit (ready/resize/pane_row_fit), immediate local scroll presentation over its resident row store, and ordered, sequence-numbered, versioned, epoch/authority/fold-fenced scroll intents acknowledged in ScrollPresentation. *)
(* - Layout-generation changes that do not advance authoritative scroll_seq or trigger reset_required preserve unacknowledged local scroll motion, wrapped continuation offsets (including wide-then-narrow resize roundtrips before acknowledgement), and active gestures. *)
(* - The editor geometry generation advances on each resize even when the pane returns to its earlier dimensions. The renderer uses it to identify stale pre-reanchor snapshots, and the editor uses it to reject receipts from older geometry. It is distinct from the frontend layout generation. *)
(*                                                                         *)
(* Frontend symmetry under Defect = "none":                                *)
(*   Under Defect = "none", variable fe appears only in Init (fe \in Frontends), TypeOK (fe \in AllFrontends), and UNCHANGED <<fe, ...>> (noLocal is gated on Defect = "rust-no-local-scroll"). Therefore Frontends = {"macos"} and Frontends = {"rust"} generate bit-for-bit isomorphic reachable state graphs, so complementary slices distribute across "macos" and "rust" without duplicating identical checks. *)
(*                                                                         *)
(* Action to code map (sources.txt lists every file named here):           *)
(*   UserWheel, UserTick, UserBegin, UserEnd:                              *)
(*     macOS: macos/Sources/Views/Editor/EditorNSView+Scroll.swift         *)
(*     Rust: rust/minga-gtk/src/shell/pointer.rs, rust/minga-gtk/src/surface/editor.rs, rust/minga-gtk/src/shell/intents.rs, rust/minga-gtk/src/shell/scroll.rs, rust/minga-gtk/src/editor/widget.rs *)
(*   UserJump, UserMoveCursor: ordered input stream (key_press / gui_action) *)
(*   UserResize: macos/Sources/Views/Shared/GridFit.swift, EditorNSView.swift; rust/minga-gtk/src/surface/editor.rs, app.rs *)
(*   UserToggleFold: fold command on the ordered input stream              *)
(*   BeamWheel: lib/minga_editor.ex, gui_action_handler.ex, mouse.ex, mouse/buffer_scroll.ex, window_sync.ex, viewport.ex, window.ex *)
(*   BeamJump, BeamMoveCursor: lib/minga_editor/commands.ex, commands/movement.ex, window_sync.ex, window.ex *)
(*   BeamSwitchBuffer, BeamRowStoreEpoch: lib/minga_editor/session/state.ex (activate_buffer_surface), window.ex (show_buffer, accepted_content_epoch), renderer/window_cache.ex (prepare_scroll_epoch) *)
(*   BeamResize, BeamToggleFold: lib/minga_editor.ex, handlers/gui_action_handler.ex, state.ex, state/windows.ex, window_sync.ex, window.ex, viewport.ex *)
(*   BufPublishEdit: lib/minga/buffer/process.ex (apply_edit, BufferChangedEvent, RenderRevision) *)
(*   ConsumeEditNotification: lib/minga_editor/handlers/file_event_handler.ex, state/windows.ex, window.ex (apply_buffer_edit) *)
(*   Render, RenderIdentityReset, Coalesce: lib/minga_editor/render_pipeline/buffer_prefetch.ex, content.ex (RowSlotExhaustedError rescue), renderer/render_window.ex (reset_content_identity), window_cache.ex, window_observation.ex *)
(*   Observe: lib/minga_editor/handlers/render_handler.ex, state.ex (integrate_renderer_receipt), renderer/receipt_projection.ex, session/state.ex (observe_window), window.ex (observe_render, sync_observed_epoch) *)
(*   Receive: macos/Sources/Renderer/CommandDispatcher.swift, MingaApp.swift, EditorNSView+Scroll.swift, WindowPresentation.swift; rust/minga-model/src/model.rs, window.rs, rust/minga-gtk/src/shell/scroll.rs, source.rs, surface/editor.rs *)
(***************************************************************************)
EXTENDS Integers, Sequences, FiniteSets, TLC

CONSTANTS
    N0,             \* initial line count in buffer 1
    InitTops,       \* initial top ranks explored in Init
    RowsA,          \* initial fitted viewport row count
    RowsB,          \* post-resize fitted viewport row count
    Margin,         \* scroll_margin option
    MaxDelta,       \* maximum lines per wheel batch report
    MaxWheel,       \* bound on wheel and tick events per run
    MaxGestures,    \* bound on trackpad gestures per run
    MaxJumps,       \* bound on keyboard jumps per run
    MaxEdits,       \* bound on buffer line edits per run
    MaxResizes,     \* bound on row-fit resize reports per run
    MaxFolds,       \* bound on fold toggles per run
    MaxMoves,       \* bound on ordinary cursor move events per run
    MaxSwitches,    \* bound on same-ID buffer switch events per run
    MaxStoreBumps,  \* bound on non-replacement row-store epoch bumps per run
    MaxResets,      \* bound on explicit identity reset_required events per run
    MaxEvents,      \* combined bound on jumps, edits, resizes, fold toggles, moves, switches, store bumps, and resets
    Panes,          \* set of window/pane IDs (subset of {1, 2}, with 1 \in Panes)
    BufIds,         \* set of buffer IDs (subset of {1, 2}, with 1 \in BufIds)
    Frontends,      \* active live frontends subset of {"macos", "rust"}
    FinalNewline,   \* TRUE when trailing newline leaves an empty final line (#4687)
    Wrap,           \* TRUE to verify soft-wrapped resident visual-row anchoring
    Defect          \* "none" for the ideal contract, or a single named defect for bugs/*.cfg or findings/*.cfg

NONE == -1
Pos(l, c) == [line |-> l, col |-> c]
NoPos == [line |-> NONE, col |-> 0]
NoObs == [top |-> NONE, fresh |-> FALSE, ver |-> NONE, auth |-> [b |-> 0, r |-> 0], cursor |-> NoPos,
          detach |-> NoPos, echo |-> NONE, folds |-> [on |-> FALSE, f |-> 0, l |-> 0],
          fg |-> 0, epoch |-> 0, resetEpoch |-> 0, editorEpoch |-> 0, attachId |-> 0, geometryGen |-> 0,
          reattached |-> FALSE, reanchored |-> FALSE, wheelGen |-> 0]
NoFold == [on |-> FALSE, f |-> 0, l |-> 0]
NoPending == [seq |-> 0, line |-> NONE, off |-> 0, v |-> 0, a |-> [b |-> 0, r |-> 0]]
Deltas == {d \in -MaxDelta..MaxDelta : d # 0}
AllFrontends == {"macos", "rust"}
ActivePane == 1

Min(a, b) == IF a < b THEN a ELSE b
Max(a, b) == IF a > b THEN a ELSE b
Clamp(x, lo, hi) == Max(lo, Min(x, hi))
Sign(x) == IF x > 0 THEN 1 ELSE IF x < 0 THEN -1 ELSE 0

ScalarSharedAuth == Defect = "scalar-auth-collision"
Auth0 == [b |-> 0, r |-> 0]
AuthLt(a1, a2) == a1.b < a2.b \/ (a1.b = a2.b /\ a1.r < a2.r)
AuthLe(a1, a2) == a1 = a2 \/ AuthLt(a1, a2)
AuthGt(a1, a2) == AuthLt(a2, a1)
AuthMax(a1, a2) == IF AuthLt(a1, a2) THEN a2 ELSE a1
AuthNz(a) == a.b > 0 \/ a.r > 0
NextBeamAuth(psAuth, minAuth) ==
    IF ScalarSharedAuth THEN [b |-> psAuth.b + 1, r |-> 0]
    ELSE [b |-> Max(psAuth.b, minAuth.b) + 1, r |-> 0]
NextRendAuth(sa, minAuth) ==
    LET base == AuthMax(sa, minAuth)
    IN IF ScalarSharedAuth THEN [b |-> base.b + 1, r |-> 0]
       ELSE [b |-> base.b, r |-> base.r + 1]

-----------------------------------------------------------------------------
(* Pure visual-row and fold layout geometry.                               *)

WrapIndex(b) == IF ~Wrap THEN -1 ELSE IF \E i \in 1..Len(b) : b[i] = 3 THEN (CHOOSE i \in 1..Len(b) : b[i] = 3) - 1 ELSE -1

VisCountG(n, w, fld, narrow) ==
    IF ~Wrap THEN n - (IF fld.on THEN fld.l - fld.f ELSE 0)
    ELSE IF ~narrow \/ w < 0 THEN n
    ELSE n + 1

VisCount(b, fld, narrow) == VisCountG(Len(b), WrapIndex(b), fld, narrow)

BufToVisG(n, w, line, off, fld, narrow) ==
    LET clampedLine == Clamp(line, 0, Max(n - 1, 0))
    IN IF ~Wrap THEN
           IF ~fld.on THEN clampedLine
           ELSE IF clampedLine <= fld.f THEN clampedLine
           ELSE IF clampedLine <= fld.l THEN fld.f
           ELSE clampedLine - (fld.l - fld.f)
       ELSE IF ~narrow THEN clampedLine
       ELSE IF w < 0 \/ clampedLine < w THEN clampedLine
            ELSE IF clampedLine = w THEN w + Clamp(off, 0, 1)
            ELSE clampedLine + 1

BufToVis(b, line, off, fld, narrow) == BufToVisG(Len(b), WrapIndex(b), line, off, fld, narrow)

VisToBufG(n, w, rank, fld, narrow) ==
    LET r == Clamp(rank, 0, Max(VisCountG(n, w, fld, narrow) - 1, 0))
    IN IF ~Wrap THEN
           IF ~fld.on THEN <<r, 0>>
           ELSE IF r <= fld.f THEN <<r, 0>>
           ELSE <<r + (fld.l - fld.f), 0>>
       ELSE IF ~narrow THEN <<r, 0>>
       ELSE IF w < 0 \/ r < w THEN <<r, 0>>
            ELSE IF r = w THEN <<w, 0>>
            ELSE IF r = w + 1 THEN <<w, 1>>
            ELSE <<r - 1, 0>>

VisToBuf(b, rank, fld, narrow) == VisToBufG(Len(b), WrapIndex(b), rank, fld, narrow)

LineIdAtRank(b, rank, fld, narrow) ==
    LET lo == VisToBuf(b, rank, fld, narrow)
    IN b[lo[1] + 1]

SurvivesId(b, lid) == \E i \in 1..Len(b) : b[i] = lid

IsLineIdHidden(b, lid, fld) ==
    fld.on /\ \E i \in 1..Len(b) : b[i] = lid /\ fld.f < i - 1 /\ i - 1 <= fld.l

RankOfId(b, lid, off, fld, narrow) ==
    LET idx == CHOOSE i \in 1..Len(b) : b[i] = lid
    IN BufToVis(b, idx - 1, off, fld, narrow)

LastRow(n) == Max(n - 1, 0)
LastRowVis(b, fld, narrow) == Max(VisCount(b, fld, narrow) - 1, 0)
LastTextLine(n) == IF FinalNewline /\ n > 1 THEN n - 2 ELSE LastRow(n)

LastTopVisG(n, w, r, fld, narrow) ==
    Max(BufToVisG(n, w, LastTextLine(n), 0, fld, narrow), VisCountG(n, w, fld, narrow) - r)

LastTopVis(b, r, fld, narrow) == LastTopVisG(Len(b), WrapIndex(b), r, fld, narrow)

BeamLimitG(n, w, r, fld, narrow) ==
    IF Defect = "4669-beam-page-limit" THEN Max(VisCountG(n, w, fld, narrow) - r, 0)
    ELSE LastTopVisG(n, w, r, fld, narrow)

BeamLimit(b, r, fld, narrow) == BeamLimitG(Len(b), WrapIndex(b), r, fld, narrow)

FeLimit(f) == Max(LastTopVis(f.buf, f.rows, f.folds, f.narrow), f.top)

ScrollTo(x, t, lim) == Clamp(x, 0, Max(lim, t))

\* Viewport.scroll_to_cursor + Viewport.settle_followed_top in visible ranks.
Follow(t, c, r, total) ==
    LET m == Min(Margin, (r - 1) \div 2)
        f == IF c < t + m THEN Max(c - m, 0)
             ELSE IF c >= t + r - m THEN c - r + 1 + m
             ELSE t
        bottom == Max(total - r, 0)
        s == IF f > t THEN Min(f, Max(t, bottom)) ELSE f
    IN Min(s, Max(total - 1, 0))

ResolveAtG(n, w, topVis, c, d, r, nr, fld) ==
    LET total == VisCountG(n, w, fld, nr)
        cVis == BufToVisG(n, w, c.line, 0, fld, nr)
        cmp == IF Defect = "guard-cursor-line-only"
               THEN (d.line = NONE \/ d.line # c.line)
               ELSE (d = NoPos \/ d # c)
        t == IF cmp THEN Follow(topVis, cVis, r, total) ELSE topVis
    IN Min(t, Max(total - 1, 0))

ResolveAt(b, topVis, c, d, r, nr, fld) ==
    ResolveAtG(Len(b), WrapIndex(b), topVis, c, d, r, nr, fld)

\* Line edits: [p |-> p, sh |-> sh, len |-> newLen, oldW |-> w0, newW |-> w1].
ShiftLine(x, e) ==
    LET raw == IF e.sh = 1 THEN (IF x < e.p THEN x ELSE x + 1)
               ELSE (IF x <= e.p THEN x ELSE x - 1)
    IN Min(raw, Max(e.len - 1, 0))

ShiftScrollLine(x, e) ==
    LET shifted == ShiftLine(x, e)
        maxText == LastTextLine(e.len)
    IN IF x <= LastTextLine(e.len - e.sh) /\ shifted > maxText THEN maxText ELSE shifted

ShiftPos(pos, e) ==
    IF pos = NoPos THEN NoPos
    ELSE LET l2 == ShiftLine(pos.line, e)
             k2 == IF e.sh = -1 /\ pos.line = e.p /\ e.p > LastRow(e.len) THEN 0 ELSE pos.col
         IN Pos(l2, k2)

RECURSIVE ShiftThrough(_, _)
ShiftThrough(x, es) == IF es = <<>> THEN x ELSE ShiftThrough(ShiftScrollLine(x, Head(es)), Tail(es))

RECURSIVE ShiftCurThrough(_, _)
ShiftCurThrough(pos, es) == IF es = <<>> THEN pos ELSE ShiftCurThrough(ShiftPos(pos, Head(es)), Tail(es))

\* FoldMap.apply_edit in :move (inactive panes) and :reveal (active writer pane).
ShiftFold(fld, p, sh, reveal) ==
    IF ~fld.on THEN fld
    ELSE IF sh = 1 THEN
        IF p <= fld.f THEN [on |-> TRUE, f |-> fld.f + 1, l |-> fld.l + 1]
        ELSE IF p <= fld.l THEN (IF reveal THEN NoFold ELSE [on |-> TRUE, f |-> fld.f, l |-> fld.l + 1])
        ELSE fld
    ELSE
        IF p < fld.f THEN [on |-> TRUE, f |-> fld.f - 1, l |-> fld.l - 1]
        ELSE IF p = fld.f \/ p = fld.l THEN NoFold
        ELSE IF p < fld.l THEN
            IF reveal THEN NoFold
            ELSE IF fld.l - 1 > fld.f THEN [on |-> TRUE, f |-> fld.f, l |-> fld.l - 1] ELSE NoFold
        ELSE fld

InsertAt(s, i, x) == SubSeq(s, 1, i) \o <<x>> \o SubSeq(s, i + 1, Len(s))
RemoveAt(s, i) == SubSeq(s, 1, i) \o SubSeq(s, i + 2, Len(s))

-----------------------------------------------------------------------------

VARIABLES
    fe,                 \* Active frontend kind ("macos" or "rust")
    bufs, bufCur, edits,\* Per-buffer content, authoritative cursor, and edit ChangeLog
    editQ,              \* Async BufferChangedEvent mailbox awaiting MingaEditor consumption
    pane, refPane,      \* Per-pane BEAM editor Window state and ideal once-rebased edit oracle
    rend,               \* Per-pane Renderer (WindowCache) state and obs receipt
    inbox,              \* Ordered Frontend -> BEAM input stream
    fq,                 \* Ordered Renderer -> Frontend committed frame stream
    fc,                 \* Per-pane Frontend committed frame & local scroll presentation state
    budget,             \* Action budgets
    backstep, textSlide, localScrollLag,
    staleWheelMutated, resetMissed, staleFileApplied, ackDrift, reattachClobbered

beamState == <<bufs, bufCur, edits, editQ, pane, refPane>>
checkFlags == <<backstep, textSlide, localScrollLag, staleWheelMutated, resetMissed, staleFileApplied, ackDrift, reattachClobbered>>
vars == <<fe, beamState, rend, inbox, fq, fc, budget, checkFlags>>

Rebase(bId, line, fromV, toV) == ShiftThrough(line, SubSeq(edits[bId], fromV + 1, toV))
RebaseCur(bId, pos, fromV, toV) == ShiftCurThrough(pos, SubSeq(edits[bId], fromV + 1, toV))

InitBuf(bId) == IF bId = 1 THEN [i \in 1..N0 |-> i] ELSE [i \in 1..Max(N0 - 1, 3) |-> 20 + i]

SnapOf(ps, bId, b, ver) ==
    [bufId |-> bId, buf |-> b, top |-> ps.top, cursor |-> ps.cursor, detach |-> ps.detach,
     echo |-> ps.echo, auth |-> ps.auth, rows |-> ps.rows, narrow |-> ps.narrow, geometryGen |-> ps.geometryGen,
     folds |-> ps.folds, fg |-> ps.fg, acked |-> ps.acked, jumpTarget |-> ps.jumpTarget,
     ver |-> ver, anchorVer |-> ps.anchorVer, jn |-> ps.jn, epoch |-> ps.epoch,
     editorEpoch |-> ps.editorEpoch, fenceEpoch |-> ps.fenceEpoch, attachId |-> ps.attachId,
     wheelGen |-> ps.wheelGen, lastWheelAuth |-> ps.lastWheelAuth]

\* Advance a pane-like record through one buffer edit record e, tracking cursor/detach/echo/folds/top once.
StepRecEdit(st, e, isActive, liveBufCur, minAuth, allowDefect, isRenderer) ==
    LET len0 == e.len - e.sh
        w0 == e.oldW
        len1 == e.len
        w1 == e.newW
        oldTopLo == VisToBufG(len0, w0, st.top, st.folds, st.narrow)
        newFld == ShiftFold(st.folds, e.p, e.sh, isActive)
        fg2 == IF newFld # st.folds THEN st.fg + 1 ELSE st.fg
        keeps == allowDefect /\ Defect = "4548-edit-keeps-top-line"
        dropOff == allowDefect /\ Defect = "guard-wrap-drops-offset"
        echoNone == allowDefect /\ Defect = "guard-edit-echo-none"
        t == IF keeps THEN Min(st.top, Max(VisCountG(len1, w1, newFld, st.narrow) - 1, 0))
             ELSE BufToVisG(len1, w1, ShiftScrollLine(oldTopLo[1], e),
                            IF dropOff THEN 0 ELSE oldTopLo[2],
                            newFld, st.narrow)
        c == IF isActive /\ liveBufCur # NoPos THEN liveBufCur
             ELSE IF keeps THEN Pos(Min(st.cursor.line, LastRow(len1)), st.cursor.col)
             ELSE ShiftPos(st.cursor, e)
        d == IF st.detach = NoPos THEN NoPos
             ELSE IF keeps THEN Pos(Min(st.detach.line, LastRow(len1)), st.detach.col)
             ELSE ShiftPos(st.detach, e)
        j == IF st.jumpTarget = NONE THEN NONE
             ELSE IF keeps THEN Min(st.jumpTarget, LastRow(len1))
             ELSE ShiftLine(st.jumpTarget, e)
        postResolved == ResolveAtG(len1, w1, t, c, d, st.rows, st.narrow, newFld)
        follows == ~keeps /\ (d = NoPos \/ (IF allowDefect /\ Defect = "guard-cursor-line-only" THEN d.line # c.line ELSE d # c)) /\ postResolved # t
        t2 == IF follows THEN postResolved ELSE t
        a2 == IF follows THEN (IF isRenderer THEN NextRendAuth(st.auth, minAuth) ELSE NextBeamAuth(st.auth, minAuth)) ELSE st.auth
        ec == IF follows THEN NONE
              ELSE IF keeps \/ echoNone THEN st.echo
              ELSE IF st.echo = NONE THEN NONE
              ELSE t2
    IN [st EXCEPT !.top = t2, !.cursor = c, !.detach = d, !.echo = ec,
                  !.folds = newFld, !.fg = fg2, !.jumpTarget = j, !.auth = a2]

RECURSIVE StepThroughEdits(_, _, _, _, _, _, _, _, _)
StepThroughEdits(st, bId, idx, toV, isActive, liveCur, minAuth, allowDefect, isRenderer) ==
    IF idx > toV THEN st
    ELSE LET curForStep == IF idx = toV THEN liveCur ELSE NoPos
         IN StepThroughEdits(StepRecEdit(st, edits[bId][idx], isActive, curForStep, minAuth, allowDefect, isRenderer), bId, idx + 1, toV, isActive, liveCur, minAuth, allowDefect, isRenderer)

SyncPaneToBuf(p, ps) ==
    LET bId == ps.bufId
        vLive == Len(edits[bId])
        liveCur == IF p = ActivePane THEN bufCur[bId] ELSE NoPos
    IN IF ps.anchorVer >= vLive THEN ps
       ELSE LET stepped == StepThroughEdits(ps, bId, ps.anchorVer + 1, vLive, p = ActivePane, liveCur, rend[p].lastAuth, TRUE, FALSE)
            IN [stepped EXCEPT !.anchorVer = vLive]

InitPaneRec(p, t, c, nr) ==
    LET b == InitBuf(1)
        followed == ResolveAt(b, t, c, NoPos, RowsA, nr, NoFold)
        det == IF followed = t THEN NoPos ELSE c
        ech == IF followed = t THEN NONE ELSE t
    IN [bufId |-> 1, epoch |-> 1, editorEpoch |-> 1, fenceEpoch |-> 1, attachId |-> 1,
        top |-> t, cursor |-> c, detach |-> det, echo |-> ech,
        auth |-> Auth0, rows |-> RowsA, narrow |-> nr, geometryGen |-> 0, folds |-> NoFold, fg |-> 0, acked |-> 0,
        jumpTarget |-> NONE, jn |-> 0, anchorVer |-> 0, wheelGen |-> 0, lastWheelAuth |-> Auth0]

InitRendRec(ps) ==
    LET b == InitBuf(1)
    IN [snaps |-> <<>>, lastBuf |-> b, lastBufId |-> 1, lastAnchor |-> ps.top,
        lastAuth |-> Auth0, lastVer |-> 0, lastFolds |-> NoFold, lastNarrow |-> ps.narrow,
        lastEpoch |-> 1, lastResetEpoch |-> 1, lastAttachId |-> 1, lastFg |-> 0, lastCursor |-> ps.cursor, seq |-> 0, lgen |-> 0,
        lastRows |-> RowsA, lastGeometryGen |-> ps.geometryGen, obs |-> NoObs]

InitComRec(ps) ==
    LET b == InitBuf(1)
    IN [top |-> ps.top, seq |-> 0, lgen |-> 0, bufId |-> 1, epoch |-> 1, buf |-> b,
        rows |-> RowsA, narrow |-> ps.narrow, folds |-> NoFold, fg |-> 0, acked |-> 0,
        ver |-> 0, jn |-> 0, cur |-> ps.cursor, auth |-> Auth0, resetReq |-> FALSE, wantReset |-> FALSE]

InitFeRec(ps) ==
    [com |-> InitComRec(ps), shown |-> ps.top, inGesture |-> FALSE, nextIntentSeq |-> 1,
     pending |-> NoPending, gestureDropped |-> FALSE, unc |-> 0, lastConf |-> NONE,
     phase |-> "idle", prevAckTop |-> ps.top, wheelLog |-> <<>>, dir |-> 0, minEpoch |-> 1]

Init ==
    /\ fe \in Frontends
    /\ bufs = [b \in BufIds |-> InitBuf(b)]
    /\ \E nr \in (IF Wrap THEN BOOLEAN ELSE {FALSE}) :
       \E c1Line \in (IF N0 <= 4 THEN 0..(N0 - 1) ELSE {0, N0 \div 2, N0 - 1}) :
       \E t1 \in {t \in InitTops : t <= BeamLimit(InitBuf(1), RowsA, NoFold, nr)} :
       \E t2 \in (IF 2 \in Panes THEN {Min(2, BeamLimit(InitBuf(1), RowsA, NoFold, nr))} ELSE {0}) :
          LET c1 == Pos(c1Line, 0)
              c2 == Pos(LastRow(N0), 0)
              pInit == [p \in Panes |-> IF p = 1 THEN InitPaneRec(1, t1, c1, nr) ELSE InitPaneRec(p, t2, c2, nr)]
          IN /\ bufCur = [b \in BufIds |-> IF b = 1 THEN c1 ELSE Pos(0, 0)]
             /\ edits = [b \in BufIds |-> <<>>]
             /\ editQ = <<>>
             /\ pane = pInit
             /\ refPane = pInit
             /\ rend = [p \in Panes |-> InitRendRec(pInit[p])]
             /\ fc = [p \in Panes |-> InitFeRec(pInit[p])]
    /\ inbox = <<>>
    /\ fq = <<>>
    /\ budget = [wheel |-> 0, gesture |-> 0, jump |-> 0, edit |-> 0, resize |-> 0, fold |-> 0, move |-> 0, switch |-> 0, storeBump |-> 0, idReset |-> 0]
    /\ backstep = FALSE
    /\ textSlide = FALSE
    /\ localScrollLag = FALSE
    /\ staleWheelMutated = FALSE
    /\ resetMissed = FALSE
    /\ staleFileApplied = FALSE
    /\ ackDrift = FALSE
    /\ reattachClobbered = FALSE

-----------------------------------------------------------------------------
(* User actions and frontend input / local presentation.                   *)

Events == budget.jump + budget.edit + budget.resize + budget.fold + budget.move + budget.switch + budget.storeBump + budget.idReset

Against(dirVal, oldRank, newRank) == (newRank - oldRank) * dirVal < 0

Reconciled(cur, delta) ==
    IF delta = 0 THEN cur
    ELSE LET nx == cur - delta
         IN IF cur >= 0 /\ nx < 0 THEN 0
            ELSE IF cur <= 0 /\ nx > 0 THEN 0
            ELSE nx

Reconcile(u, lc, a) ==
    IF lc = NONE \/ lc = a THEN <<u, a>> ELSE <<Reconciled(u, a - lc), a>>

Wheel(p, d, trackpad) ==
    LET c == fc[p]
        lim == Max(LastTopVis(c.com.buf, c.com.rows, c.com.folds, c.com.narrow), c.shown)
        idealNext == Clamp(c.shown + d, 0, lim)
        dropped == Defect = "drop-gesture-tail" /\ trackpad /\ c.gestureDropped
        noLocal == Defect = "rust-no-local-scroll" /\ fe = "rust"
        r == Reconcile(c.unc, c.lastConf, c.com.top)
        elastic == (d > 0 /\ c.com.top >= lim) \/ (d < 0 /\ c.com.top <= 0)
        settling == c.phase = "settle"
        u0 == IF settling THEN c.unc ELSE 0
        lc0 == IF settling THEN c.lastConf ELSE NONE
        seeds == (d < 0 /\ c.com.top > 0) \/ (d > 0 /\ c.com.top < lim)
        sUnc == IF trackpad THEN (IF elastic THEN 0 ELSE r[1] + d)
                ELSE (IF seeds THEN u0 + d ELSE u0)
        sLc == IF trackpad THEN r[2] ELSE (IF seeds /\ lc0 = NONE THEN c.com.top ELSE lc0)
        sPhase == IF trackpad THEN c.phase ELSE (IF seeds THEN "settle" ELSE c.phase)
        newShown ==
            IF dropped THEN c.shown
            ELSE IF noLocal THEN c.shown
            ELSE IF Defect = "swift-counts-unconfirmed" THEN Clamp(c.com.top + sUnc, 0, lim)
            ELSE idealNext
        reportTarget == IF noLocal THEN idealNext ELSE newShown
        targetLo == VisToBuf(c.com.buf, reportTarget, c.com.folds, c.com.narrow)
        s == c.nextIntentSeq
        report == [seq |-> s, d |-> d, line |-> targetLo[1], off |-> targetLo[2],
                   v |-> c.com.ver, a |-> c.com.auth, cepoch |-> c.com.epoch, applied |-> FALSE]
        newPending == IF dropped \/ noLocal THEN c.pending
                      ELSE [seq |-> s, line |-> targetLo[1], off |-> targetLo[2], v |-> c.com.ver, a |-> c.com.auth]
        nextC == [c EXCEPT !.shown = newShown,
                           !.dir = Sign(d),
                           !.wheelLog = IF dropped THEN c.wheelLog ELSE Append(c.wheelLog, report),
                           !.nextIntentSeq = IF dropped THEN c.nextIntentSeq ELSE s + 1,
                           !.pending = newPending,
                           !.unc = IF ~dropped /\ Defect = "swift-counts-unconfirmed" THEN sUnc ELSE c.unc,
                           !.lastConf = IF ~dropped /\ Defect = "swift-counts-unconfirmed" THEN sLc ELSE c.lastConf,
                           !.phase = IF ~dropped /\ Defect = "swift-counts-unconfirmed" THEN sPhase ELSE c.phase]
    IN /\ budget' = [budget EXCEPT !.wheel = @ + 1]
       /\ IF dropped THEN UNCHANGED inbox
          ELSE inbox' = Append(inbox, [pane |-> p, kind |-> "wheel", seq |-> s, d |-> d,
                                       line |-> targetLo[1], off |-> targetLo[2],
                                       v |-> c.com.ver, a |-> c.com.auth, fg |-> c.com.fg,
                                       cepoch |-> c.com.epoch])
       /\ fc' = [fc EXCEPT ![p] = nextC]
       /\ localScrollLag' = (localScrollLag \/ (idealNext # c.shown /\ newShown = c.shown))
       /\ backstep' = (backstep \/ ((newShown - c.shown) * Sign(d) < 0))
       /\ UNCHANGED <<fe, beamState, rend, fq, textSlide, staleWheelMutated, resetMissed, staleFileApplied, ackDrift, reattachClobbered>>

UserWheel(p, d) == fc[p].inGesture /\ budget.wheel < MaxWheel /\ Wheel(p, d, TRUE)

UserTick(p, d) == ~fc[p].inGesture /\ budget.wheel < MaxWheel /\ d \in {-1, 1} /\ Wheel(p, d, FALSE)

UserBegin(p) ==
    LET c == fc[p]
    IN /\ ~c.inGesture /\ budget.gesture < MaxGestures
       /\ budget' = [budget EXCEPT !.gesture = @ + 1]
       /\ LET drop == Defect = "new-gesture-drops-lines"
              newShown == IF drop THEN c.com.top ELSE c.shown
              nextC == [c EXCEPT !.inGesture = TRUE, !.gestureDropped = FALSE, !.phase = "live",
                                 !.pending = IF drop THEN NoPending ELSE c.pending,
                                 !.unc = IF drop THEN 0 ELSE c.unc,
                                 !.lastConf = IF drop THEN NONE ELSE c.lastConf,
                                 !.shown = newShown]
          IN /\ fc' = [fc EXCEPT ![p] = nextC]
             /\ backstep' = (backstep \/ (drop /\ Against(c.dir, c.shown, c.com.top)))
       /\ UNCHANGED <<fe, beamState, rend, inbox, fq, textSlide, localScrollLag, staleWheelMutated, resetMissed, staleFileApplied, ackDrift, reattachClobbered>>

UserEnd(p) ==
    LET c == fc[p]
    IN /\ c.inGesture
       /\ LET nextC == IF Defect = "swift-counts-unconfirmed" THEN
                           IF c.unc # 0 THEN [c EXCEPT !.inGesture = FALSE, !.gestureDropped = FALSE,
                                                       !.phase = "settle",
                                                       !.lastConf = IF c.lastConf = NONE THEN c.com.top ELSE c.lastConf]
                           ELSE [c EXCEPT !.inGesture = FALSE, !.gestureDropped = FALSE, !.phase = "idle", !.lastConf = NONE, !.unc = 0]
                       ELSE [c EXCEPT !.inGesture = FALSE, !.gestureDropped = FALSE, !.phase = "idle"]
          IN fc' = [fc EXCEPT ![p] = nextC]
       /\ UNCHANGED <<fe, beamState, rend, inbox, fq, budget, checkFlags>>

UserJump(p, target) ==
    /\ budget.jump < MaxJumps /\ Events < MaxEvents
    /\ budget' = [budget EXCEPT !.jump = @ + 1]
    /\ inbox' = Append(inbox, [pane |-> p, kind |-> "jump", target |-> target])
    /\ UNCHANGED <<fe, beamState, rend, fq, fc, checkFlags>>

UserMoveCursor(p, target) ==
    /\ p = ActivePane
    /\ budget.move < MaxMoves /\ Events < MaxEvents
    /\ (editQ # <<>> \/ inbox # <<>> \/ target # bufCur[pane[p].bufId])
    /\ budget' = [budget EXCEPT !.move = @ + 1]
    /\ inbox' = Append(inbox, [pane |-> p, kind |-> "move", pos |-> target])
    /\ UNCHANGED <<fe, beamState, rend, fq, fc, checkFlags>>

UserResize(p) ==
    /\ budget.resize < MaxResizes /\ Events < MaxEvents
    /\ \E nr \in (IF Wrap THEN BOOLEAN ELSE {FALSE}) :
        /\ budget' = [budget EXCEPT !.resize = @ + 1]
        /\ inbox' = Append(inbox, [pane |-> p, kind |-> "resize", narrow |-> nr])
    /\ UNCHANGED <<fe, beamState, rend, fq, fc, checkFlags>>

UserToggleFold(p) ==
    LET ps == pane[p]
        b == bufs[ps.bufId]
    IN /\ budget.fold < MaxFolds /\ Events < MaxEvents /\ ~Wrap
       /\ Len(b) >= 3
       /\ \/ /\ ~ps.folds.on
             /\ \E f1 \in 0..(LastTextLine(Len(b)) - 1) :
                \E f2 \in {f1 + 1, Min(f1 + 2, LastTextLine(Len(b)))} :
                /\ budget' = [budget EXCEPT !.fold = @ + 1]
                /\ inbox' = Append(inbox, [pane |-> p, kind |-> "fold", f |-> f1, l |-> f2])
          \/ /\ ps.folds.on
             /\ budget' = [budget EXCEPT !.fold = @ + 1]
             /\ inbox' = Append(inbox, [pane |-> p, kind |-> "fold", f |-> NONE, l |-> NONE])
       /\ UNCHANGED <<fe, beamState, rend, fq, fc, checkFlags>>

-----------------------------------------------------------------------------
(* BEAM editor, buffer, and renderer processes.                            *)

EnqueueSnap(snaps, snap) == IF Len(snaps) >= 2 THEN <<snaps[1], snap>> ELSE Append(snaps, snap)

SubmitPane(p, ps, rMap) ==
    LET bId == ps.bufId
        snap == SnapOf(ps, bId, bufs[bId], Len(edits[bId]))
        r == rMap[p]
        nextObs == IF r.obs = NoObs THEN r.obs ELSE [r.obs EXCEPT !.fresh = FALSE]
    IN [rMap EXCEPT ![p] = [r EXCEPT !.snaps = EnqueueSnap(@, snap), !.obs = nextObs]]

BeamWheel ==
    /\ inbox # <<>> /\ Head(inbox).kind = "wheel"
    /\ \E msg \in {Head(inbox)} :
       \E p \in {msg.pane} :
       \E ps0 \in {pane[p]} :
       \E psPre \in {IF Defect = "wheel-syncs-before-stale" THEN SyncPaneToBuf(p, ps0) ELSE ps0} :
       \E staleEpoch0 \in {Defect # "5760-switch-accepts-old-wheel" /\ msg.cepoch < psPre.fenceEpoch} :
       \E staleAuth0 \in {Defect # "5650-beam-applies-pre-jump-wheel" /\ AuthLt(msg.a, psPre.auth)} :
          /\ IF staleEpoch0 \/ staleAuth0 THEN
                \E ps1 \in {[psPre EXCEPT !.acked = Max(psPre.acked, msg.seq)]} :
                   /\ pane' = [pane EXCEPT ![p] = ps1]
                   /\ rend' = SubmitPane(p, ps1, rend)
                   /\ refPane' = refPane
                   /\ fc' = fc
                   /\ staleWheelMutated' = (staleWheelMutated \/ ps1.top # ps0.top \/ ps1.echo # ps0.echo \/ ps1.detach # ps0.detach \/ ps1.jumpTarget # ps0.jumpTarget \/ ps1.anchorVer # ps0.anchorVer)
                   /\ staleFileApplied' = staleFileApplied
             ELSE
                \E ps \in {SyncPaneToBuf(p, ps0)} :
                \E bId \in {ps.bufId} :
                \E b \in {bufs[bId]} :
                \E vLive \in {Len(edits[bId])} :
                \E staleAuth \in {Defect # "5650-beam-applies-pre-jump-wheel" /\ AuthLt(msg.a, ps.auth)} :
                \E staleFold \in {msg.fg < ps.fg} :
                   IF staleAuth THEN
                      \E ps1 \in {[ps EXCEPT !.acked = Max(ps.acked, msg.seq)]} :
                         /\ pane' = [pane EXCEPT ![p] = ps1]
                         /\ rend' = SubmitPane(p, ps1, rend)
                         /\ refPane' = refPane
                         /\ fc' = fc
                         /\ staleWheelMutated' = (staleWheelMutated \/ ps1.top # ps.top \/ ps1.echo # ps.echo \/ ps1.detach # ps.detach \/ ps1.jumpTarget # ps.jumpTarget)
                         /\ staleFileApplied' = staleFileApplied
                   ELSE IF staleFold THEN
                      \E ps1 \in {[ps EXCEPT !.auth = NextBeamAuth(ps.auth, rend[p].lastAuth), !.echo = NONE, !.acked = Max(ps.acked, msg.seq)]} :
                         /\ pane' = [pane EXCEPT ![p] = ps1]
                         /\ rend' = SubmitPane(p, ps1, rend)
                         /\ refPane' = [refPane EXCEPT ![p].echo = NONE]
                         /\ fc' = fc
                         /\ staleWheelMutated' = staleWheelMutated
                         /\ staleFileApplied' = (staleFileApplied \/ msg.cepoch < ps0.fenceEpoch)
                   ELSE
                      \E lim \in {BeamLimit(b, ps.rows, ps.folds, ps.narrow)} :
                      \E rLine \in {IF Defect = "guard-beam-no-rebase" THEN Min(msg.line, LastRow(Len(b))) ELSE Rebase(bId, msg.line, msg.v, vLive)} :
                      \E t \in {IF Defect = "relative-wheel-report" THEN ScrollTo(ps.top + msg.d, ps.top, lim) ELSE ScrollTo(BufToVis(b, rLine, msg.off, ps.folds, ps.narrow), ps.top, lim)} :
                      \E curNow \in {IF p = ActivePane THEN bufCur[bId] ELSE ps.cursor} :
                      \E offDropped \in {Defect # "relative-wheel-report" /\ msg.off > 0 /\ VisToBuf(b, t, ps.folds, ps.narrow)[2] < msg.off} :
                      \E ps1 \in {[ps EXCEPT !.top = t, !.echo = IF offDropped THEN NONE ELSE t,
                                              !.detach = curNow, !.cursor = curNow,
                                              !.auth = IF offDropped THEN NextBeamAuth(ps.auth, rend[p].lastAuth) ELSE AuthMax(ps.auth, msg.a),
                                              !.acked = Max(ps.acked, msg.seq),
                                              !.jumpTarget = IF AuthLt(msg.a, ps.auth) THEN ps.jumpTarget ELSE NONE,
                                              !.wheelGen = ps.wheelGen + 1, !.lastWheelAuth = msg.a]} :
                         /\ pane' = [pane EXCEPT ![p] = ps1]
                         /\ rend' = SubmitPane(p, ps1, rend)
                         /\ refPane' = [refPane EXCEPT ![p] = [refPane[p] EXCEPT !.top = ps1.top, !.echo = ps1.echo, !.detach = ps1.detach, !.cursor = ps1.cursor, !.jumpTarget = ps1.jumpTarget]]
                         /\ fc' = [fc EXCEPT ![p].wheelLog[msg.seq].applied = TRUE]
                         /\ staleFileApplied' = (staleFileApplied \/ msg.cepoch < ps0.fenceEpoch)
                         /\ staleWheelMutated' = (staleWheelMutated \/ msg.cepoch < ps0.fenceEpoch \/ AuthLt(msg.a, ps0.auth))
          /\ inbox' = Tail(inbox)
       /\ UNCHANGED <<fe, bufs, bufCur, edits, editQ, fq, budget,
                      backstep, textSlide, localScrollLag, resetMissed, ackDrift, reattachClobbered>>

BeamJump ==
    /\ inbox # <<>> /\ Head(inbox).kind = "jump"
    /\ \E msg \in {Head(inbox)} :
       \E p \in {msg.pane} :
       \E ps \in {SyncPaneToBuf(p, pane[p])} :
       \E bId \in {ps.bufId} :
       \E b \in {bufs[bId]} :
       \E cLine \in {Min(msg.target, LastRow(Len(b)))} :
       \E c \in {Pos(cLine, 0)} :
       \E d2 \in {IF Defect = "4419-jump-keeps-detach" THEN ps.detach ELSE NoPos} :
       \E e2 \in {IF Defect = "4419-jump-keeps-detach" THEN ps.echo ELSE NONE} :
       \E t2 \in {ResolveAt(b, ps.top, c, d2, ps.rows, ps.narrow, ps.folds)} :
       \E ps1 \in {[ps EXCEPT !.top = t2, !.cursor = c, !.auth = NextBeamAuth(ps.auth, rend[p].lastAuth),
                               !.detach = d2, !.echo = e2, !.jumpTarget = cLine, !.jn = ps.jn + 1]} :
       \E rp1 \in {[refPane[p] EXCEPT !.top = t2, !.cursor = c, !.detach = d2, !.echo = e2, !.jumpTarget = cLine]} :
          /\ IF p = ActivePane THEN bufCur' = [bufCur EXCEPT ![bId] = c] ELSE UNCHANGED bufCur
          /\ pane' = [pane EXCEPT ![p] = ps1]
          /\ refPane' = [refPane EXCEPT ![p] = rp1]
          /\ rend' = SubmitPane(p, ps1, rend)
          /\ inbox' = Tail(inbox)
       /\ UNCHANGED <<fe, bufs, edits, editQ, fq, fc, budget, checkFlags>>

BeamMoveCursor ==
    /\ inbox # <<>> /\ Head(inbox).kind = "move"
    /\ \E msg \in {Head(inbox)} :
       \E p \in {msg.pane} :
       \E ps \in {SyncPaneToBuf(p, pane[p])} :
       \E bId \in {ps.bufId} :
       \E cLine \in {Min(msg.pos.line, LastRow(Len(bufs[bId])))} :
       \E c \in {Pos(cLine, msg.pos.col)} :
       \E ps1 \in {[ps EXCEPT !.cursor = c, !.jumpTarget = NONE]} :
       \E rp1 \in {[refPane[p] EXCEPT !.cursor = c, !.jumpTarget = NONE]} :
          /\ IF p = ActivePane THEN bufCur' = [bufCur EXCEPT ![bId] = c] ELSE UNCHANGED bufCur
          /\ pane' = [pane EXCEPT ![p] = ps1]
          /\ refPane' = [refPane EXCEPT ![p] = rp1]
          /\ rend' = SubmitPane(p, ps1, rend)
          /\ inbox' = Tail(inbox)
       /\ UNCHANGED <<fe, bufs, edits, editQ, fq, fc, budget, checkFlags>>

BeamResize ==
    /\ inbox # <<>> /\ Head(inbox).kind = "resize"
    /\ \E msg \in {Head(inbox)} :
       \E p \in {msg.pane} :
       \E nr \in {msg.narrow} :
       \E ps \in {SyncPaneToBuf(p, pane[p])} :
       \E b \in {bufs[ps.bufId]} :
       \E r \in {IF ps.rows = RowsA THEN RowsB ELSE RowsA} :
       \E curNow \in {IF p = ActivePane THEN bufCur[ps.bufId] ELSE ps.cursor} :
       \E preTop \in {ResolveAt(b, ps.top, curNow, ps.detach, ps.rows, ps.narrow, ps.folds)} :
       \E preTopLo \in {VisToBuf(b, preTop, ps.folds, ps.narrow)} :
       \E tShifted \in {BufToVis(b, preTopLo[1], preTopLo[2], ps.folds, nr)} :
       \E postTop \in {ResolveAt(b, tShifted, curNow, ps.detach, r, nr, ps.folds)} :
       \E reanchors \in {preTop # ps.top \/ postTop # tShifted \/ (ps.narrow /\ ~nr /\ preTopLo[2] > 0)} :
       \E ps1 \in {[ps EXCEPT !.rows = r, !.narrow = nr, !.geometryGen = @ + 1, !.top = postTop, !.cursor = curNow,
                               !.auth = IF reanchors THEN NextBeamAuth(ps.auth, rend[p].lastAuth) ELSE ps.auth,
                               !.echo = IF reanchors THEN NONE ELSE IF ps.echo = NONE THEN NONE ELSE tShifted]} :
       \E rp1 \in {[refPane[p] EXCEPT !.rows = r, !.narrow = nr, !.geometryGen = ps1.geometryGen, !.top = postTop, !.cursor = curNow, !.echo = ps1.echo]} :
          /\ pane' = [pane EXCEPT ![p] = ps1]
          /\ refPane' = [refPane EXCEPT ![p] = rp1]
          /\ rend' = SubmitPane(p, ps1, rend)
          /\ inbox' = Tail(inbox)
       /\ UNCHANGED <<fe, bufs, bufCur, edits, editQ, fq, fc, budget, checkFlags>>

BeamToggleFold ==
    /\ inbox # <<>> /\ Head(inbox).kind = "fold"
    /\ \E msg \in {Head(inbox)} :
       \E p \in {msg.pane} :
       \E ps \in {SyncPaneToBuf(p, pane[p])} :
       \E b \in {bufs[ps.bufId]} :
       \E newFld \in {IF msg.f = NONE THEN NoFold
                        ELSE LET f1 == Clamp(msg.f, 0, Max(LastTextLine(Len(b)) - 1, 0))
                                 f2 == Clamp(msg.l, f1 + 1, LastTextLine(Len(b)))
                             IN IF f2 > f1 THEN [on |-> TRUE, f |-> f1, l |-> f2] ELSE NoFold} :
       \E oldTopLo \in {VisToBuf(b, ps.top, ps.folds, ps.narrow)} :
       \E newTop \in {BufToVis(b, oldTopLo[1], oldTopLo[2], newFld, ps.narrow)} :
       \E hidTop \in {newFld.on /\ newFld.f < oldTopLo[1] /\ oldTopLo[1] <= newFld.l} :
       \E curNow \in {IF p = ActivePane THEN bufCur[ps.bufId] ELSE ps.cursor} :
       \E newCur \in {IF newFld.on /\ newFld.f < curNow.line /\ curNow.line <= newFld.l THEN Pos(newFld.f, 0) ELSE curNow} :
       \E newDet \in {IF ps.detach = NoPos THEN NoPos
                         ELSE IF newFld.on /\ newFld.f < ps.detach.line /\ ps.detach.line <= newFld.l THEN Pos(newFld.f, 0)
                         ELSE ps.detach} :
       \E postResolved \in {ResolveAt(b, newTop, newCur, newDet, ps.rows, ps.narrow, newFld)} :
       \E reanchors \in {hidTop \/ (~hidTop /\ (newDet = NoPos \/ newDet # newCur) /\ postResolved # newTop)} :
       \E finalTop \in {IF reanchors THEN postResolved ELSE newTop} :
       \E ps1 \in {[ps EXCEPT !.folds = newFld, !.fg = IF newFld # ps.folds THEN ps.fg + 1 ELSE ps.fg,
                               !.top = finalTop, !.cursor = newCur, !.detach = newDet,
                               !.echo = IF reanchors THEN NONE ELSE IF ps.echo = NONE THEN NONE ELSE finalTop,
                               !.auth = IF reanchors THEN NextBeamAuth(ps.auth, rend[p].lastAuth) ELSE ps.auth]} :
       \E rp1 \in {[refPane[p] EXCEPT !.folds = newFld, !.top = finalTop, !.cursor = newCur, !.detach = newDet, !.echo = ps1.echo]} :
          /\ IF p = ActivePane THEN bufCur' = [bufCur EXCEPT ![ps.bufId] = ps1.cursor] ELSE UNCHANGED bufCur
          /\ pane' = [pane EXCEPT ![p] = ps1]
          /\ refPane' = [refPane EXCEPT ![p] = rp1]
          /\ rend' = SubmitPane(p, ps1, rend)
          /\ inbox' = Tail(inbox)
       /\ UNCHANGED <<fe, bufs, edits, editQ, fq, fc, budget, checkFlags>>

\* Same-ID pane buffer replacement (e.g., Window.show_buffer switching the pane to another buffer).
BeamSwitchBuffer ==
    /\ budget.switch < MaxSwitches /\ Events < MaxEvents /\ Cardinality(BufIds) > 1
    /\ \E p \in Panes :
       \E b2 \in (BufIds \ {pane[p].bufId}) :
          LET ps == pane[p]
              b == bufs[b2]
              vLive == Len(edits[b2])
              c == bufCur[b2]
              t == ResolveAt(b, 0, c, NoPos, ps.rows, ps.narrow, NoFold)
              noFence == Defect = "5760-switch-accepts-old-wheel"
              ep2 == Max(ps.epoch, Max(ps.fenceEpoch, rend[p].lastEpoch)) + 1
              fe2 == ep2
              aid2 == ps.attachId + 1
              a2 == IF noFence THEN ps.auth ELSE NextBeamAuth(ps.auth, rend[p].lastAuth)
              fg2 == IF noFence THEN ps.fg ELSE ps.fg + 1
              ps1 == [ps EXCEPT !.bufId = b2, !.epoch = ep2, !.editorEpoch = ep2, !.fenceEpoch = fe2,
                                !.attachId = aid2,
                                !.top = t, !.cursor = c,
                                !.detach = NoPos, !.echo = NONE, !.jumpTarget = NONE,
                                !.folds = NoFold, !.fg = fg2, !.auth = a2,
                                !.anchorVer = vLive, !.wheelGen = ps.wheelGen + 1,
                                !.lastWheelAuth = a2]
          IN /\ budget' = [budget EXCEPT !.switch = @ + 1]
             /\ pane' = [pane EXCEPT ![p] = ps1]
             /\ refPane' = [refPane EXCEPT ![p] = ps1]
             /\ rend' = SubmitPane(p, ps1, rend)
    /\ UNCHANGED <<fe, bufs, bufCur, edits, editQ, inbox, fq, fc, checkFlags>>

\* Non-replacement row-store content_epoch rebuild (keeps presentation, attachId, fenceEpoch, auth, and scroll_seq).
BeamRowStoreEpoch ==
    /\ budget.storeBump < MaxStoreBumps /\ Events < MaxEvents
    /\ \E p \in Panes :
          LET ps == pane[p]
              ep2 == Max(ps.epoch, Max(ps.fenceEpoch, rend[p].lastEpoch)) + 1
              ps1 == [ps EXCEPT !.epoch = ep2]
          IN /\ budget' = [budget EXCEPT !.storeBump = @ + 1]
             /\ pane' = [pane EXCEPT ![p] = ps1]
             /\ rend' = SubmitPane(p, ps1, rend)
    /\ UNCHANGED <<fe, bufs, bufCur, edits, editQ, refPane, inbox, fq, fc, checkFlags>>

PaneEditPositions(bId, b, ps, c, oldTop, ancLine) ==
    {0, oldTop, oldTop + 1, ps.cursor.line}
    \cup (IF ps.detach # NoPos THEN {ps.detach.line} ELSE {})
    \cup (IF c.pending.seq > 0 /\ c.com.bufId = bId THEN {c.pending.line} ELSE {})
    \cup (IF ps.folds.on THEN {ps.folds.f, ps.folds.f + 1, ps.folds.l} ELSE {})
    \cup (IF ancLine # NONE THEN {ancLine} ELSE {})
    \cup (IF Wrap /\ WrapIndex(b) >= 0 THEN {WrapIndex(b)} ELSE {})

EditPositionsForPane(bId, b, p, ps) ==
    PaneEditPositions(bId, b, ps, fc[p],
        VisToBuf(b, ps.top, ps.folds, ps.narrow)[1],
        IF rend[p].lastAnchor = NONE \/ rend[p].lastBufId # bId THEN NONE
        ELSE Rebase(bId, VisToBuf(rend[p].lastBuf, rend[p].lastAnchor, rend[p].lastFolds, rend[p].lastNarrow)[1], rend[p].lastVer, Len(edits[bId])))

EditPositionsForBuf(bId, b, maxP) ==
    (UNION {EditPositionsForPane(bId, b, p, SyncPaneToBuf(p, pane[p])) : p \in {q \in Panes : pane[q].bufId = bId}} \cup {maxP}) \intersect (0..maxP)

\* Step 1 of buffer editing: mutate Buffer.Process synchronously and enqueue async BufferChangedEvent;
\* buffer prefetch reads all visible panes viewing that buffer even before the notification arrives.
BufPublishEdit ==
    /\ budget.edit < MaxEdits /\ Events < MaxEvents
    /\ \E bId \in {b \in BufIds : \E p \in Panes : pane[p].bufId = b} :
       \E insert \in BOOLEAN :
          /\ (insert \/ Len(bufs[bId]) > (IF FinalNewline THEN 2 ELSE 1))
          /\ \E b \in {bufs[bId]} :
             \E pPos \in EditPositionsForBuf(bId, b, IF insert THEN LastRow(Len(b)) ELSE LastTextLine(Len(b))) :
                LET bNew == IF insert THEN InsertAt(b, pPos, 100 + budget.edit) ELSE RemoveAt(b, pPos)
                    sh == IF insert THEN 1 ELSE -1
                    e == [p |-> pPos, sh |-> sh, len |-> Len(bNew), oldW |-> WrapIndex(b), newW |-> WrapIndex(bNew)]
                    newCur == ShiftPos(bufCur[bId], e)
                    nextBufs == [bufs EXCEPT ![bId] = bNew]
                    nextEdits == [edits EXCEPT ![bId] = Append(@, e)]
                    vNew == Len(nextEdits[bId])
                    evt == [buf |-> bId, ver |-> vNew, e |-> e]
                IN /\ bufs' = nextBufs
                   /\ bufCur' = [bufCur EXCEPT ![bId] = newCur]
                   /\ edits' = nextEdits
                   /\ editQ' = Append(editQ, evt)
                   /\ refPane' = [p \in Panes |->
                                    IF pane[p].bufId = bId THEN
                                        LET liveC == IF p = ActivePane THEN newCur ELSE NoPos
                                        IN StepRecEdit(refPane[p], e, p = ActivePane, liveC, rend[p].lastAuth, FALSE, FALSE)
                                    ELSE refPane[p]]
                   /\ rend' = [p \in Panes |->
                                 IF pane[p].bufId = bId THEN
                                     LET ps == pane[p]
                                         snap == SnapOf(ps, bId, bNew, vNew)
                                         r == rend[p]
                                         nextObs == IF r.obs = NoObs THEN r.obs ELSE [r.obs EXCEPT !.fresh = FALSE]
                                     IN [r EXCEPT !.snaps = EnqueueSnap(@, snap), !.obs = nextObs]
                                 ELSE rend[p]]
                   /\ budget' = [budget EXCEPT !.edit = @ + 1]
    /\ UNCHANGED <<fe, pane, inbox, fq, fc, checkFlags>>

\* Step 2 of buffer editing: MingaEditor consumes BufferChangedEvent and shifts each viewing pane once.
ConsumeEditNotification ==
    /\ editQ # <<>>
    /\ \E evt \in {Head(editQ)} :
       \E nextPane \in {[p \in Panes |->
           LET ps == pane[p]
               bId == evt.buf
           IN IF ps.bufId # bId THEN ps
              ELSE IF ps.anchorVer >= evt.ver THEN
                  IF Defect = "5760-edit-double-shifts" THEN
                      [StepRecEdit(ps, evt.e, p = ActivePane, NoPos, rend[p].lastAuth, TRUE, FALSE) EXCEPT !.anchorVer = evt.ver]
                  ELSE ps
              ELSE
                  LET liveC == IF p = ActivePane /\ Len(edits[bId]) = evt.ver THEN bufCur[bId] ELSE NoPos
                      stepped == StepRecEdit(ps, evt.e, p = ActivePane, liveC, rend[p].lastAuth, TRUE, FALSE)
                  IN [stepped EXCEPT !.anchorVer = evt.ver]]} :
       \E nextRend \in {[p \in Panes |->
           IF nextPane[p] # pane[p] THEN
               LET ps == nextPane[p]
                   snap == SnapOf(ps, ps.bufId, bufs[ps.bufId], Len(edits[ps.bufId]))
                   r == rend[p]
                   nextObs == IF r.obs = NoObs THEN r.obs ELSE [r.obs EXCEPT !.fresh = FALSE]
               IN [r EXCEPT !.snaps = EnqueueSnap(@, snap), !.obs = nextObs]
           ELSE rend[p]]} :
          /\ pane' = nextPane
          /\ rend' = nextRend
          /\ editQ' = Tail(editQ)
    /\ UNCHANGED <<fe, bufs, bufCur, edits, refPane, inbox, fq, fc, budget, checkFlags>>

Observe(p) ==
    /\ rend[p].obs # NoObs
    /\ \E r \in {rend[p]} :
       \E o \in {r.obs} :
       \E ps \in {pane[p]} :
       \E bId \in {ps.bufId} :
       \E vLive \in {Len(edits[bId])} :
       \E cRebased \in {RebaseCur(bId, o.cursor, o.ver, vLive)} :
       \E superseded \in {o.attachId # ps.attachId \/ o.editorEpoch # ps.editorEpoch \/ AuthLt(o.auth, ps.auth) \/ o.fg < ps.fg \/ o.geometryGen # ps.geometryGen \/ (IF p = ActivePane THEN bufCur[bId] ELSE RebaseCur(bId, ps.cursor, ps.anchorVer, vLive)) # cRebased} :
          /\ IF superseded THEN
                 /\ rend' = [rend EXCEPT ![p].obs = NoObs]
                 /\ UNCHANGED <<pane, refPane, reattachClobbered>>
             ELSE IF ps.wheelGen > o.wheelGen /\ ~AuthLt(ps.lastWheelAuth, o.auth) THEN
                 IF Defect = "5760-reattach-clobbers-wheel" /\ (o.reanchored \/ o.reattached) THEN
                     \E psSync \in {SyncPaneToBuf(p, ps)} :
                     \E ps1 \in {[psSync EXCEPT !.top = o.top, !.auth = AuthMax(ps.auth, o.auth), !.epoch = Max(psSync.epoch, o.epoch), !.fenceEpoch = Max(psSync.fenceEpoch, o.resetEpoch), !.detach = NoPos, !.echo = NONE]} :
                        /\ pane' = [pane EXCEPT ![p] = ps1]
                        /\ refPane' = refPane
                        /\ rend' = SubmitPane(p, ps1, [rend EXCEPT ![p].obs = NoObs])
                        /\ reattachClobbered' = TRUE
                 ELSE IF Defect = "guard-observe-clears-wheel-detach" /\ (o.reanchored \/ o.reattached) THEN
                     \* Faulty merge retains the newer wheel top while wrongly clearing detach and echo.
                     \E ps1 \in {[ps EXCEPT !.auth = AuthMax(ps.auth, o.auth), !.epoch = Max(ps.epoch, o.epoch), !.fenceEpoch = Max(ps.fenceEpoch, o.resetEpoch), !.detach = NoPos, !.echo = NONE]} :
                        /\ pane' = [pane EXCEPT ![p] = ps1]
                        /\ refPane' = refPane
                        /\ rend' = [rend EXCEPT ![p].obs = NoObs]
                        /\ reattachClobbered' = TRUE
                 ELSE
                     \* Newer wheel supersedes receipt reattach/reanchor: preserve wheel top, detach, echo, and anchorVer while advancing observed epoch.
                     \E ps1 \in {[ps EXCEPT !.auth = AuthMax(ps.auth, o.auth), !.epoch = Max(ps.epoch, o.epoch), !.fenceEpoch = Max(ps.fenceEpoch, o.resetEpoch)]} :
                        /\ pane' = [pane EXCEPT ![p] = ps1]
                        /\ refPane' = refPane
                        /\ rend' = [rend EXCEPT ![p].obs = NoObs]
                        /\ reattachClobbered' = (reattachClobbered \/ ps1.top # ps.top \/ ps1.detach # ps.detach \/ ps1.echo # ps.echo)
             ELSE
                 \E fenceWheel \in {ps.wheelGen > o.wheelGen /\ AuthLt(ps.lastWheelAuth, o.auth)} :
                 \E clearDet \in {fenceWheel \/ o.reanchored \/ o.reattached} :
                 \E dropDet \in {IF Defect = "guard-observe-keeps-detach" THEN o.detach ELSE NoPos} :
                 \E synced \in {SyncPaneToBuf(p, [ps EXCEPT !.top = o.top, !.folds = o.folds, !.fg = Max(ps.fg, o.fg),
                                                            !.detach = IF clearDet THEN dropDet ELSE o.detach,
                                                            !.echo = IF clearDet THEN NONE ELSE o.echo,
                                                            !.auth = AuthMax(ps.auth, o.auth),
                                                            !.epoch = Max(ps.epoch, o.epoch),
                                                            !.fenceEpoch = Max(ps.fenceEpoch, o.resetEpoch),
                                                            !.cursor = o.cursor, !.anchorVer = o.ver])} :
                 \E jLive \in {IF ps.jumpTarget = NONE THEN NONE ELSE Rebase(bId, ps.jumpTarget, ps.anchorVer, vLive)} :
                 \E ps1 \in {[synced EXCEPT !.cursor = cRebased, !.jumpTarget = jLive,
                                            !.lastWheelAuth = IF fenceWheel THEN o.auth ELSE ps.lastWheelAuth]} :
                    /\ pane' = [pane EXCEPT ![p] = ps1]
                    /\ refPane' = [refPane EXCEPT ![p] = [refPane[p] EXCEPT !.top = ps1.top, !.echo = ps1.echo, !.detach = ps1.detach, !.cursor = ps1.cursor, !.folds = ps1.folds, !.jumpTarget = ps1.jumpTarget]]
                    /\ rend' = IF o.ver < vLive \/ fenceWheel THEN SubmitPane(p, ps1, [rend EXCEPT ![p].obs = NoObs])
                               ELSE [rend EXCEPT ![p].obs = NoObs]
                    /\ reattachClobbered' = (reattachClobbered \/ (clearDet /\ (ps1.detach # NoPos \/ ps1.echo # NONE)))
          /\ UNCHANGED <<fe, bufs, bufCur, edits, editQ, inbox, fq, fc, budget,
                         backstep, textSlide, localScrollLag, staleWheelMutated, resetMissed, staleFileApplied, ackDrift>>

RenderStep(p, resetNow) ==
    \E r \in {rend[p]} :
    \E hasSnap \in {r.snaps # <<>>} :
    \E s0 \in {IF hasSnap THEN Head(r.snaps) ELSE SnapOf(pane[p], pane[p].bufId, bufs[pane[p].bufId], Len(edits[pane[p].bufId]))} :
    \E bId \in {s0.bufId} :
    \E b \in {bufs[bId]} :
    \E vLive \in {Len(edits[bId])} :
    \E s \in {IF s0.anchorVer < vLive THEN
                   LET synced == StepThroughEdits(s0, bId, s0.anchorVer + 1, vLive, p = ActivePane, NoPos, r.lastAuth, TRUE, TRUE)
                   IN [synced EXCEPT !.anchorVer = vLive, !.ver = vLive, !.buf = b]
               ELSE [s0 EXCEPT !.buf = b, !.ver = vLive]} :
    \E cNow \in {s.cursor} :
    \E resolved \in {ResolveAt(b, s.top, cNow, s.detach, s.rows, s.narrow, s.folds)} :
    \E preLastAuth \in {s.attachId = r.lastAttachId /\ AuthLt(s.auth, r.lastAuth) /\ AuthLt(s.lastWheelAuth, r.lastAuth)} :
    \E stalePreReanchor \in {preLastAuth /\ s.geometryGen = r.lastGeometryGen /\ s.fg = r.lastFg /\ s.cursor = RebaseCur(bId, r.lastCursor, r.lastVer, vLive)} :
    \E rebasedLastAnchor \in {IF r.lastAnchor = NONE \/ r.lastBufId # bId THEN NONE
                                ELSE LET oldLo == VisToBuf(r.lastBuf, r.lastAnchor, r.lastFolds, r.lastNarrow)
                                         rLine == Rebase(bId, oldLo[1], r.lastVer, vLive)
                                     IN BufToVis(b, rLine, oldLo[2], s.folds, s.narrow)} :
    \E t \in {IF stalePreReanchor /\ rebasedLastAnchor # NONE THEN rebasedLastAnchor ELSE resolved} :
    \E sameDetach \in {IF Defect = "guard-cursor-line-only" THEN s.detach.line = cNow.line ELSE s.detach = cNow} :
    \E reattached \in {~stalePreReanchor /\ (s.detach # NoPos /\ ~sameDetach)} :
    \E cursorFollow \in {~stalePreReanchor /\ (s.detach = NoPos \/ ~sameDetach) /\ t # s.top} :
    \E beamReanchorSnap \in {~stalePreReanchor /\ r.lastAnchor # NONE /\ AuthNz(s.auth) /\ AuthLe(s.auth, r.lastAuth) /\ s.echo = NONE /\ (t # rebasedLastAnchor \/ (r.lastVer = vLive /\ s.folds # r.lastFolds))} :
    \E reanchored \in {~stalePreReanchor /\ (AuthGt(s.auth, s0.auth) \/ cursorFollow)} :
    \E anchorSuperseded \in {~stalePreReanchor /\ preLastAuth /\ r.lastAnchor # NONE /\ t # rebasedLastAnchor} :
    \E a2 \in {IF stalePreReanchor THEN r.lastAuth
               ELSE IF cursorFollow \/ anchorSuperseded \/ (reanchored /\ AuthLe(s.auth, r.lastAuth)) THEN NextRendAuth(s.auth, r.lastAuth)
               ELSE AuthMax(s.auth, r.lastAuth)} :
    \E anchorRef \in {IF Defect = "5650-anchor-ignores-edits" /\ r.lastBufId = bId THEN r.lastAnchor ELSE rebasedLastAnchor} :
    \E ep2 \in {IF resetNow THEN Max(s.epoch, Max(s.fenceEpoch, r.lastEpoch)) + 1
                ELSE IF s.attachId # r.lastAttachId THEN s.epoch
                ELSE Max(s.epoch, r.lastEpoch)} :
    \E resetEpoch2 \in {IF resetNow THEN ep2
                        ELSE IF s.attachId # r.lastAttachId THEN s.fenceEpoch
                        ELSE Max(s.fenceEpoch, r.lastResetEpoch)} :
    \E wantReset \in {resetNow \/ s.attachId # r.lastAttachId} :
    \E resetReq \in {IF Defect = "switch-omits-reset-flag" THEN FALSE ELSE wantReset} :
    \E echoEff \in {IF reanchored \/ beamReanchorSnap \/ preLastAuth THEN NONE ELSE s.echo} :
    \E seq2 \in {IF a2 # r.lastAuth \/ beamReanchorSnap \/ (r.lastAnchor # NONE /\ t # anchorRef /\ (Defect = "guard-settle-ignores-echo" \/ t # echoEff)) THEN r.seq + 1 ELSE r.seq} :
    \E lgen2 \in {IF s.rows # r.lastRows \/ s.narrow # r.lastNarrow THEN r.lgen + 1 ELSE r.lgen} :
    \E faultyMaskSlide \in {Defect = "guard-stale-ack-masks-slide" /\ ~resetNow /\ ~wantReset /\ s.acked \in 1..Len(fc[p].wheelLog) /\ s.fenceEpoch > 1 /\ s.wheelGen = 0 /\ ~fc[p].wheelLog[s.acked].applied /\ s0.anchorVer < vLive} :
    \E frameTop \in {IF faultyMaskSlide
                     THEN LET wk == fc[p].wheelLog[s.acked]
                              wkL == Rebase(bId, wk.line, wk.v, vLive)
                          IN ScrollTo(BufToVis(b, wkL, wk.off, s.folds, s.narrow), t, BeamLimit(b, s.rows, s.folds, s.narrow))
                     ELSE t} :
    \E frame \in {[pane |-> p, top |-> frameTop, seq |-> seq2, lgen |-> lgen2, bufId |-> bId,
                   epoch |-> ep2, resetReq |-> resetReq, wantReset |-> wantReset,
                   buf |-> b, rows |-> s.rows,
                   narrow |-> s.narrow, folds |-> s.folds, fg |-> s.fg, acked |-> s.acked,
                   ver |-> vLive, jn |-> s.jn, cur |-> cNow, auth |-> a2]} :
    \E prevObsDetach \in {IF r.obs # NoObs THEN r.obs.detach ELSE NoPos} :
    \E prevObsReatt \in {r.obs # NoObs /\ r.obs.reattached} :
    \E prevObsReanc \in {r.obs # NoObs /\ r.obs.reanchored} :
    \E newObs \in {IF resetNow \/ reattached \/ reanchored \/ (~stalePreReanchor /\ AuthGt(a2, s.auth)) \/ resetEpoch2 > s.fenceEpoch \/ r.obs # NoObs THEN
                        [top |-> t, fresh |-> IF hasSnap THEN Len(r.snaps) = 1 ELSE TRUE, ver |-> vLive, auth |-> a2,
                         cursor |-> cNow,
                         detach |-> IF stalePreReanchor THEN prevObsDetach ELSE s.detach,
                         echo |-> echoEff, folds |-> s.folds, fg |-> s.fg, epoch |-> ep2,
                         resetEpoch |-> resetEpoch2, editorEpoch |-> s.editorEpoch, attachId |-> s.attachId,
                         geometryGen |-> s.geometryGen,
                         reattached |-> (reattached \/ (stalePreReanchor /\ prevObsReatt)),
                         reanchored |-> (reanchored \/ (stalePreReanchor /\ prevObsReanc)),
                         wheelGen |-> s.wheelGen]
                    ELSE NoObs} :
    \E nextSnaps \in {IF hasSnap THEN Tail(r.snaps) ELSE <<>>} :
    \E nextR \in {[r EXCEPT !.seq = seq2, !.lastBuf = b, !.lastBufId = bId, !.lastAnchor = t,
                             !.lastAuth = a2, !.lastVer = vLive, !.lastFolds = s.folds,
                             !.lastNarrow = s.narrow, !.lastEpoch = ep2,
                             !.lastResetEpoch = resetEpoch2, !.lastAttachId = s.attachId, !.lastFg = s.fg, !.lastCursor = cNow,
                             !.lgen = lgen2, !.lastRows = s.rows, !.lastGeometryGen = s.geometryGen, !.obs = newObs, !.snaps = nextSnaps]} :
       /\ rend' = [rend EXCEPT ![p] = nextR]
       /\ fq' = Append(fq, frame)
       /\ resetMissed' = (resetMissed \/ (wantReset /\ ~resetReq))
       /\ budget' = IF resetNow THEN [budget EXCEPT !.idReset = @ + 1] ELSE budget
       /\ UNCHANGED <<fe, beamState, inbox, fc,
                      backstep, textSlide, localScrollLag, staleWheelMutated, staleFileApplied, ackDrift, reattachClobbered>>

Render(p) ==
    /\ rend[p].snaps # <<>>
    /\ RenderStep(p, FALSE)

RenderIdentityReset(p) ==
    /\ budget.idReset < MaxResets /\ Events < MaxEvents
    /\ RenderStep(p, TRUE)

Coalesce(p) ==
    /\ Len(rend[p].snaps) > 1
    /\ rend' = [rend EXCEPT ![p].snaps = Tail(@)]
    /\ UNCHANGED <<fe, beamState, inbox, fq, fc, budget, checkFlags>>

-----------------------------------------------------------------------------
(* Frontend receives and draws committed frames.                           *)

Receive ==
    /\ fq # <<>>
    /\ \E f \in {Head(fq)} :
       \E p \in {f.pane} :
       \E c \in {fc[p]} :
       \E fileChanged \in {IF Defect = "receive-ignores-reset-required" THEN FALSE
                           ELSE IF Defect = "epoch-bump-drops-pending" THEN (f.resetReq \/ f.epoch # c.com.epoch)
                           ELSE f.resetReq} :
       \E authReset \in {f.seq > c.com.seq} :
       \E layoutReset \in {f.lgen # c.com.lgen} :
       \E baseDrop \in {fileChanged \/ authReset \/ (Defect = "layout-reset-drops-lines" /\ layoutReset)} :
       \E beamReanchor \in {f.jn > c.com.jn \/ AuthGt(f.auth, c.com.auth) \/ (authReset /\ f.fg > c.com.fg)} :
       \E r \in {IF c.phase \in {"live", "settle"} THEN Reconcile(c.unc, c.lastConf, f.top) ELSE <<c.unc, c.lastConf>>} :
       \E settled \in {c.phase = "settle" /\ r[1] = 0} :
       \E u2 \in {IF fileChanged \/ authReset \/ layoutReset THEN 0 ELSE r[1]} :
       \E sPhase \in {IF fileChanged \/ authReset \/ layoutReset THEN (IF c.inGesture THEN "live" ELSE "idle") ELSE IF settled THEN "idle" ELSE c.phase} :
       \E pendPre \in {~baseDrop /\ c.pending.seq > 0 /\ f.acked < c.pending.seq} :
       \E pendLine \in {IF pendPre THEN IF Defect = "guard-frontend-no-rebase" THEN Min(c.pending.line, LastRow(Len(f.buf))) ELSE Rebase(f.bufId, c.pending.line, c.pending.v, f.ver) ELSE NONE} :
       \E hasPending \in {pendPre /\ ~(f.folds.on /\ f.folds.f < pendLine /\ pendLine <= f.folds.l)} :
       \E pendOff \in {IF Defect = "guard-wrap-drops-offset" THEN 0 ELSE c.pending.off} :
       \E pendRank \in {IF hasPending THEN BufToVis(f.buf, pendLine, pendOff, f.folds, f.narrow) ELSE 0} :
       \E storedPendOff \in {IF Defect = "resize-roundtrip-clamps-pending-off" /\ hasPending
                             THEN VisToBuf(f.buf, pendRank, f.folds, f.narrow)[2]
                             ELSE pendOff} :
       \E newShown \in {IF fileChanged THEN f.top
                          ELSE IF Defect = "swift-counts-unconfirmed" THEN Clamp(f.top + u2, 0, FeLimit(f))
                          ELSE IF Defect = "3282-double-count" /\ c.inGesture /\ hasPending THEN Clamp(f.top + (pendRank - c.prevAckTop), 0, FeLimit(f))
                          ELSE IF hasPending THEN Clamp(pendRank, 0, FeLimit(f)) ELSE f.top} :
       \E newPending \in {IF ~hasPending THEN NoPending ELSE [seq |-> c.pending.seq, line |-> pendLine, off |-> storedPendOff, v |-> f.ver, a |-> c.pending.a]} :
       \E oldLo \in {VisToBuf(c.com.buf, c.shown, c.com.folds, c.com.narrow)} :
       \E oldLineId \in {c.com.buf[oldLo[1] + 1]} :
       \E oldSurvived \in {~f.resetReq /\ SurvivesId(f.buf, oldLineId) /\ ~IsLineIdHidden(f.buf, oldLineId, f.folds)} :
       \E truePendLine \in {IF c.pending.seq > 0 THEN Rebase(f.bufId, c.pending.line, c.pending.v, f.ver) ELSE NONE} :
       \E pendVisible \in {c.pending.seq > 0 /\ ~(f.folds.on /\ f.folds.f < truePendLine /\ truePendLine <= f.folds.l)} :
       \E ackPendingHere \in {~baseDrop /\ ~beamReanchor /\ ~f.resetReq /\ pendVisible /\ f.acked >= c.pending.seq} :
       \E ackPendRank \in {IF ackPendingHere THEN Clamp(BufToVis(f.buf, truePendLine, c.pending.off, f.folds, f.narrow), 0, FeLimit(f)) ELSE 0} :
       \E origPendOff \in {IF c.pending.seq \in 1..Len(c.wheelLog) THEN c.wheelLog[c.pending.seq].off ELSE c.pending.off} :
       \E oldExpOff \in {IF Wrap /\ f.narrow /\ oldLineId = 3 THEN oldLo[2] ELSE 0} :
       \E expOff \in {IF ~(Wrap /\ f.narrow) THEN 0
                        ELSE IF hasPending \/ ackPendingHere THEN (IF f.buf[truePendLine + 1] = 3 THEN origPendOff ELSE 0)
                        ELSE IF oldLineId = 3 THEN oldLo[2] ELSE 0} :
       \E oldRankInF \in {IF oldSurvived THEN RankOfId(f.buf, oldLineId, oldExpOff, f.folds, f.narrow) ELSE c.shown} :
       \E expLineId \in {IF hasPending \/ ackPendingHere THEN f.buf[truePendLine + 1] ELSE oldLineId} :
       \E expLineSurvived \in {~f.resetReq /\ SurvivesId(f.buf, expLineId) /\ ~IsLineIdHidden(f.buf, expLineId, f.folds)} :
       \E expRankInF \in {IF expLineSurvived THEN RankOfId(f.buf, expLineId, expOff, f.folds, f.narrow) ELSE c.shown} :
       \E backstepBase \in {IF ~oldSurvived THEN c.shown
                              ELSE IF c.dir = 1 THEN Min(oldRankInF, Min(FeLimit(f), Max(LastTopVis(f.buf, c.com.rows, f.folds, f.narrow), f.top)))
                              ELSE oldRankInF} :
       \E newLo \in {VisToBuf(f.buf, newShown, f.folds, f.narrow)} :
       \E newLineId \in {f.buf[newLo[1] + 1]} :
       \E preResetAckMatch \in {
             ~hasPending /\ ~ackPendingHere /\ f.acked > c.com.acked /\
             \E k \in (c.com.acked + 1)..Min(f.acked, Len(c.wheelLog)) :
                 LET wk == c.wheelLog[k]
                     wkL == Rebase(f.bufId, wk.line, wk.v, f.ver)
                     wkOff == IF Wrap /\ f.narrow /\ f.buf[wkL + 1] = 3 THEN wk.off ELSE 0
                     wkVis == Clamp(BufToVis(f.buf, wkL, wkOff, f.folds, f.narrow), 0, FeLimit(f))
                     wkLo == VisToBuf(f.buf, wkVis, f.folds, f.narrow)
                     wkId == f.buf[wkLo[1] + 1]
                     wkShownOff == IF Wrap /\ f.narrow /\ wkId = 3 THEN wkLo[2] ELSE 0
                 IN /\ wk.applied
                    /\ ~\E k2 \in (k + 1)..Min(f.acked, Len(c.wheelLog)) : c.wheelLog[k2].applied
                    /\ (wk.cepoch < c.minEpoch \/ AuthLt(wk.a, c.com.auth))
                    /\ ~(f.folds.on /\ f.folds.f < wkL /\ wkL <= f.folds.l)
                    /\ newLineId = wkId
                    /\ newLo[2] = wkShownOff} :
       \E textChanged \in {~f.resetReq /\ (f.buf # c.com.buf \/ f.folds # c.com.folds \/ f.narrow # c.com.narrow)} :
       \E droppedWrapOff \in {expRankInF <= FeLimit(f) /\ newLo[2] # expOff} :
       \E nextC \in {[c EXCEPT !.prevAckTop = f.top, !.pending = newPending, !.shown = newShown,
                                !.gestureDropped = (c.gestureDropped \/ ((fileChanged \/ authReset \/ layoutReset) /\ c.inGesture)),
                                !.dir = IF f.resetReq \/ beamReanchor \/ ~oldSurvived \/ oldRankInF > FeLimit(f) THEN 0 ELSE c.dir,
                                !.minEpoch = IF f.resetReq THEN f.epoch ELSE c.minEpoch,
                                !.unc = IF Defect = "swift-counts-unconfirmed" THEN u2 ELSE c.unc,
                                !.lastConf = IF Defect = "swift-counts-unconfirmed" THEN IF fileChanged \/ authReset \/ layoutReset \/ settled THEN NONE ELSE r[2] ELSE c.lastConf,
                                !.phase = IF Defect = "swift-counts-unconfirmed" THEN sPhase ELSE c.phase,
                                !.com = f]} :
          /\ fc' = [fc EXCEPT ![p] = nextC]
          /\ fq' = Tail(fq)
          /\ backstep' = (backstep \/ (~f.resetReq /\ ~beamReanchor /\ oldSurvived /\ Against(c.dir, backstepBase, newShown)))
          /\ textSlide' = (textSlide \/ (~f.resetReq /\ ~beamReanchor /\ textChanged /\ expLineSurvived /\ expRankInF <= FeLimit(f) /\ ~preResetAckMatch /\ (newLineId # expLineId \/ droppedWrapOff)))
          /\ resetMissed' = (resetMissed \/ (f.resetReq /\ (newPending # NoPending \/ newShown # f.top)))
          /\ ackDrift' = (ackDrift \/ (ackPendingHere /\ newShown # ackPendRank /\ Defect # "swift-counts-unconfirmed"))
       /\ UNCHANGED <<fe, beamState, rend, inbox, budget, localScrollLag, staleWheelMutated, staleFileApplied, reattachClobbered>>

-----------------------------------------------------------------------------

Next ==
    \/ \E p \in Panes, d \in Deltas : UserWheel(p, d)
    \/ \E p \in Panes, d \in {-1, 1} : UserTick(p, d)
    \/ \E p \in Panes : UserBegin(p) \/ UserEnd(p)
    \/ \E p \in Panes, t \in {0, N0 \div 2, N0 - 1} : UserJump(p, t)
    \/ \E p \in {ActivePane} :
       LET cur == bufCur[pane[p].bufId]
       IN \E t \in ({Pos(l, 0) : l \in {0, N0 \div 2, N0 - 1}} \cup {Pos(cur.line, 1 - cur.col)}) :
              UserMoveCursor(p, t)
    \/ \E p \in Panes : UserResize(p) \/ UserToggleFold(p)
    \/ BeamWheel \/ BeamJump \/ BeamMoveCursor \/ BeamResize \/ BeamToggleFold
    \/ BeamSwitchBuffer \/ BeamRowStoreEpoch
    \/ BufPublishEdit \/ ConsumeEditNotification
    \/ \E p \in Panes : Observe(p) \/ Render(p) \/ RenderIdentityReset(p) \/ Coalesce(p)
    \/ Receive

SystemStep ==
    \/ BeamWheel \/ BeamJump \/ BeamMoveCursor \/ BeamResize \/ BeamToggleFold
    \/ ConsumeEditNotification
    \/ \E p \in Panes : Observe(p) \/ Render(p)
    \/ Receive

drainVars == <<inbox, editQ, rend, fq>>

Spec == Init /\ [][Next]_vars /\ WF_drainVars(SystemStep)

-----------------------------------------------------------------------------
(* Invariants and temporal convergence properties.                         *)

TypeOK ==
    /\ fe \in AllFrontends
    /\ \A b \in BufIds : Len(bufs[b]) >= 1 /\ bufCur[b].line \in 0..LastRow(Len(bufs[b])) /\ bufCur[b].col \in {0, 1}
    /\ \A p \in Panes :
        LET ps == pane[p]
            b == bufs[ps.bufId]
            c == fc[p]
        IN /\ ps.bufId \in BufIds
           /\ ps.anchorVer \in 0..Len(edits[ps.bufId])
           /\ ps.top >= 0 /\ ps.cursor.line >= 0 /\ ps.cursor.col \in {0, 1}
           /\ ps.auth.b >= 0 /\ ps.auth.r >= 0 /\ c.com.auth.b >= 0 /\ c.com.auth.r >= 0
           /\ (ps.anchorVer = Len(edits[ps.bufId])) =>
                  (/\ ps.top \in 0..LastRowVis(b, ps.folds, ps.narrow)
                   /\ ps.cursor.line \in 0..LastRow(Len(b)))
           /\ c.shown \in 0..FeLimit(c.com)

Quiescent ==
    /\ inbox = <<>>
    /\ editQ = <<>>
    /\ \A p \in Panes : rend[p].snaps = <<>> /\ rend[p].obs = NoObs
    /\ fq = <<>>

RECURSIVE LatestUnfencedWheel(_, _, _, _, _)
LatestUnfencedWheel(wl, idx, minIdx, minAuth, minEpoch) ==
    IF idx <= minIdx THEN 0
    ELSE IF wl[idx].cepoch >= minEpoch /\ ~AuthLt(wl[idx].a, minAuth) THEN idx
    ELSE LatestUnfencedWheel(wl, idx - 1, minIdx, minAuth, minEpoch)

Ideal(p, f) ==
    LET idx == LatestUnfencedWheel(fc[p].wheelLog, Len(fc[p].wheelLog), f.acked, f.auth, fc[p].minEpoch)
        lim == BeamLimit(f.buf, f.rows, f.folds, f.narrow)
    IN IF idx = 0 THEN f.top
       ELSE LET last == fc[p].wheelLog[idx]
                rLine == Rebase(f.bufId, last.line, last.v, f.ver)
                tRank == BufToVis(f.buf, rLine, last.off, f.folds, f.narrow)
            IN ScrollTo(tRank, f.top, lim)

\* 1. At quiescence, frontend display matches BEAM committed state (including cursor and detach visibility) across all panes and fields.
Settles ==
    Quiescent =>
        \A p \in Panes :
            LET ps == pane[p]
                c == fc[p]
                b == bufs[ps.bufId]
                cVis == BufToVis(b, ps.cursor.line, 0, ps.folds, ps.narrow)
            IN /\ c.shown = ps.top
               /\ c.com.top = ps.top
               /\ c.com.ver = Len(edits[ps.bufId])
               /\ c.com.seq = rend[p].seq
               /\ c.com.auth = ps.auth
               /\ c.com.lgen = rend[p].lgen
               /\ c.com.acked = ps.acked
               /\ c.com.folds = ps.folds
               /\ c.com.narrow = ps.narrow
               /\ c.com.epoch = ps.epoch
               /\ c.com.bufId = ps.bufId
               /\ c.com.cur = ps.cursor
               /\ (ps.detach = NoPos \/ ps.detach = ps.cursor)
               /\ (ps.detach = NoPos => (ps.top <= cVis /\ cVis < ps.top + ps.rows))

\* 2. The displayed view never steps back against the user's scroll direction, and receipts never clobber newer wheels or drop ownership.
NoBackstep == ~backstep /\ ~reattachClobbered

\* 3. No scroll movement is double-counted or offset from its rebased anchor target.
NoDoubleCount ==
    /\ ~ackDrift
    /\ \A p \in Panes :
        LET id == Ideal(p, fc[p].com)
        IN Min(fc[p].com.top, id) <= fc[p].shown /\ fc[p].shown <= Max(fc[p].com.top, id)

\* 4. Displayed top stays within committed bounds, and BEAM bounds settle within visible buffer bounds.
InRange ==
    \A p \in Panes :
        LET ps == pane[p]
            c == fc[p]
        IN /\ 0 <= c.shown /\ c.shown <= FeLimit(c.com)
           /\ (Quiescent => (0 <= ps.top /\ ps.top <= LastRowVis(bufs[ps.bufId], ps.folds, ps.narrow)))

\* 5. Authoritative jump always wins: stale wheel admission changes only acked, and no pre-jump wheel detaches even on same-top jumps.
JumpWins ==
    /\ ~staleWheelMutated
    /\ (Quiescent =>
           \A p \in Panes :
               LET ps == pane[p]
                   c == fc[p]
               IN ps.jumpTarget # NONE =>
                      LET jRank == BufToVis(bufs[ps.bufId], ps.jumpTarget, 0, ps.folds, ps.narrow)
                      IN /\ c.shown <= jRank /\ jRank < c.shown + ps.rows
                         /\ c.com.cur = ps.cursor
                         /\ (LatestUnfencedWheel(c.wheelLog, Len(c.wheelLog), 0, ps.auth, c.minEpoch) = 0 => ps.detach = NoPos))

\* 6. Edits, folds, and non-reanchoring resizes (including wide-narrow roundtrips) keep displayed source line and continuation offset anchored.
TextStays == ~textSlide

\* 7. Every active wheel or tick event within bounds moves local presentation immediately.
LocalScrollImmediate == ~localScrollLag

\* 8. Every buffer edit shifts top and echo at most once per pane (checked directly against the once-rebased anchor) and settles anchorVer.
EditAppliedOnce ==
    /\ (editQ = <<>> => \A p \in Panes : pane[p].anchorVer = Len(edits[pane[p].bufId]))
    /\ \A p \in Panes :
           LET ps == pane[p]
               rp == refPane[p]
               synced == SyncPaneToBuf(p, ps)
           IN /\ (ps.anchorVer = Len(edits[ps.bufId]) => (ps.top = rp.top /\ ps.echo = rp.echo))
              /\ synced.top = rp.top
              /\ synced.echo = rp.echo
              /\ (ps.echo # NONE => ps.echo = ps.top)

\* 9. Same-ID pane buffer replacement and reset_required discard old presentation cleanly and reject old-epoch wheels.
OldFileRejected == ~staleFileApplied
PresentationReset ==
    /\ ~resetMissed
    /\ \A k \in 1..Len(fq) : fq[k].wantReset => fq[k].resetReq

\* 10. Every behavior eventually drains all channels and settles permanently on BEAM's committed top across all panes.
EventualConvergence == <>[](Quiescent /\ \A p \in Panes : fc[p].shown = pane[p].top)

=============================================================================
