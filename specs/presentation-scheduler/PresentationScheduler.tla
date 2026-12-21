------------------------- MODULE PresentationScheduler -------------------------
EXTENDS Naturals, Sequences, FiniteSets

(* Start at FrameProtocol.ClientApply on one live connection. Frame zero is
 * already visible. Publish numbers complete editor revisions, not packets,
 * inputs, acknowledgements or draw attempts. An input need not produce a
 * frame. A publication may cover several inputs or come from other work.
 * No speculation about editor semantics or scroll reconciliation here.
 *
 * Action                | Owner (paths in sources.txt)
 * ----------------------+-----------------------------------------------------
 * Insert, Reject        | EditorNSView+IME.swift insertText: IMEComposition.clear
 *                       | before the suppression, stale target and empty guards.
 *                       | GTK app.rs Shell::install_keys, shell/composition.rs
 *                       | Ime::connect: committed clears preedit even on Drop.
 * Mark, Unmark          | EditorNSView+IME.swift setMarkedText, unmarkText and
 *                       | cancelIMEComposition; GTK Ime::show_preedit through
 *                       | surface/editor.rs to widget.rs EditorView::set_preedit.
 * LocalChange           | Other local invalidations, e.g. EditorNSView.swift
 *                       | cursor animation and GTK editor/widget.rs blink.
 * Publish (macOS)       | CommandDispatcher.swift publishApplied -> publish,
 *                       | MingaApp.swift onFrameReady -> EditorNSView.renderFrame
 *                       | sets needsDisplay. StatusBarUpdate goes to SwiftUI.
 * Publish (GTK)         | app.rs Shell::handle -> present -> surface/editor.rs
 *                       | present -> EditorView::set_source -> queue_draw;
 *                       | surface/modeline.rs present -> rebuild.
 * MacDraw, NativeBusy   | EditorNSView.draw reads committedEditorSnapshot and
 *                       | local state. CoreTextMetalRenderer.render reserves via
 *                       | NativeRenderResources.swift NativePresentationGeneration
 *                       | .issue (LineTextureAtlas.textureGenerationCount).
 * RenderFinished        | Offscreen completion in render: take nextDrawable
 *                       | for the copy or onDrawableCapacityDeferred. Like
 *                       | handleSubmissionOutcome(.deferredCapacity), retain
 *                       | one retry until onPresentationCapacityAvailable ->
 *                       | schedulePendingCapacityRedraw -> renderFrame.
 * CopyFinished, Failed  | Copy completion in render checks result and generation
 *                       | before present, releases drawable and retires slot.
 *                       | A failure alone does NOT schedule a retry today.
 * GtkSnapshot           | GTK frame-clock paint: WidgetImpl::snapshot calls
 *                       | EditorView::draw. GSK submits the root snapshot.
 * Present               | Environment: Core Animation displays a drawable
 *                       | (addPresentedHandler observes it), or the compositor
 *                       | displays GTK's submission. Neither a successful
 *                       | present call nor after-paint proves visibility.
 * ShowModeline          | ContentView.swift StatusBarHost / StatusBarView.swift
 *                       | can appear independently of the Metal drawable.
 * Refresh               | Environment: eligible refresh boundary, not a callback.
 *
 * The pair (frame, local) identifies the demand selected at draw. local is a
 * serial for changes, including preedit updates and clears, not a claim that
 * Metal paints marked glyphs. For the chrome comparison each publication also
 * changes the modeline. GTK installs both sources before the root snapshot;
 * no publication interleaves within a paint. Ignore animations within chrome.
 *
 * Service envelope, not a prediction of physical latency:
 * - One awake, visible, configured view with valid geometry and resources.
 *   Refreshes recur. Allow at most one draw and one display per interval,
 *   in either order. A request present at a boundary gets a callback before
 *   the next boundary. Both platforms coalesce requests. A retained retry
 *   is not a second snapshot; capacity notification includes the main-actor
 *   retry turn. New input and publication can interleave with all stages.
 * - Each GPU stage observed at a boundary completes by the next if it can
 *   acquire its credit. Completions may reorder. Model waiting on the layer
 *   before acquiring a drawable, not main-thread execution inside nextDrawable.
 *   An occupied layer is serviced within DisplayPeriods complete intervals
 *   after observation or the previous display. Showing a newer submission
 *   permanently skips older ones and releases those credits by that show.
 *   The Swift interaction callback fence alone cannot ensure this ordering.
 * - Metal has three native slots and a three-drawable pool with one visible.
 *   GTK has no application reservation queue. Its two submission credits are
 *   a matched frame-clock/backend assumption, not a GSK guarantee.
 * - Healthy runs assume successful commands. Recovery runs allow one failed
 *   attempt and assume an independent redraw request by the next draw turn.
 *   This additional service is neither today's failure path nor implied by
 *   the marked-only input change. No progress claim for permanent failure.
 *)
CONSTANTS Frontend, MarkedOnly, MaxInputs, MaxFrames, DisplayPeriods,
          RefreshLimit, Failure, Mutation

Mac == Frontend = "macos"
NativeSlots == IF Mac THEN 3 ELSE 0
LayerSlots == 2
ASSUME /\ Frontend \in {"macos", "gtk"}
       /\ Failure \in {"none", "retire", "recover"}
       /\ Mutation \in {"none", "reorder", "starveDisplay", "loseRetry", "loseNative", "unfenced", "stale"}
       /\ MaxFrames > 0 /\ DisplayPeriods > 0 /\ RefreshLimit > 0

VARIABLES inputs, committed, marked, local, dirty, native, layer, offered,
          visible, modeline, failed, drew, showed, drawDue, displayWait,
          watched, waited

source == <<inputs, committed, marked, local>>
clock == <<drew, showed, drawDue, displayWait, watched, waited>>
vars == <<source, dirty, native, layer, offered, visible, modeline, failed, clock>>
Current == [frame |-> committed, local |-> local]
Indices(s) == 1..Len(s)
Remove(s, i) == SubSeq(s, 1, i - 1) \o SubSeq(s, i + 1, Len(s))
Held == Cardinality({i \in Indices(native) : native[i].stage = "copy"})
Occupied == Held + Len(layer)
CanRender == Held = LayerSlots \/ Occupied < LayerSlots
Requested == dirty \in {"request", "ordinary"}
\* Keep the cause separate from whether a callback is ready. Combining two
\* ordinary requests cannot create a real invalidation, or erase one.
Request(ordinary) ==
    IF ordinary /\ dirty \notin {"request", "retry"} THEN "ordinary" ELSE "request"
Eligible == Requested /\ (Mac \/ Occupied < LayerSlots)
Chosen == IF Mutation = "stale" THEN visible ELSE Current

Init ==
    /\ inputs = 0 /\ committed = 0 /\ marked = FALSE /\ local = 0
    /\ dirty = "clean" /\ native = <<>> /\ layer = <<>> /\ failed = FALSE
    /\ offered = Current /\ visible = Current /\ modeline = 0
    /\ drew = FALSE /\ showed = FALSE /\ drawDue = FALSE /\ displayWait = 0
    /\ watched \in 1..MaxFrames /\ waited = 0

Input ==
    /\ inputs < MaxInputs /\ inputs' = inputs + 1
    /\ UNCHANGED <<committed, native, layer, offered, visible, modeline, failed, clock>>

(* A supported replacement, not an unsupported object that returns before
 * clearing composition. Routed means past insertText's guards, not that the
 * BEAM accepted an edit. GTK invalidates only for changed preedit. *)
Replace(routed) ==
    /\ Input /\ marked' = FALSE
    /\ local' = IF marked THEN local + 1 ELSE local
    /\ LET request == IF Mac /\ ~MarkedOnly THEN routed ELSE marked
       IN dirty' = IF request THEN Request(~marked) ELSE dirty

Insert == Replace(TRUE)
Reject == Replace(FALSE)

Change(value) ==
    /\ Input /\ marked' = value /\ local' = local + 1 /\ dirty' = "request"

Mark == Change(TRUE)
Unmark == marked /\ Change(FALSE)
LocalChange == Change(marked)

Publish ==
    /\ committed < MaxFrames /\ committed' = committed + 1
    /\ dirty' = "request"
    /\ UNCHANGED <<inputs, marked, local, native, layer, offered, visible, modeline, failed, clock>>

DrawTurn ==
    /\ Eligible /\ ~drew /\ drew' = TRUE /\ drawDue' = FALSE
    /\ UNCHANGED <<source, visible, modeline, failed, showed, displayWait, watched, waited>>

MacDraw ==
    /\ Mac /\ DrawTurn /\ Len(native) < NativeSlots
    /\ native' = Append(native, [pick |-> Chosen, ordinary |-> dirty = "ordinary",
                                  stage |-> "render", obsolete |-> FALSE, due |-> FALSE])
    /\ dirty' = "clean" /\ UNCHANGED <<layer, offered>>

NativeBusy ==
    /\ Mac /\ DrawTurn /\ Len(native) = NativeSlots
    /\ dirty' = IF Mutation = "loseNative" THEN "clean"
                ELSE IF dirty = "ordinary" THEN "ordinaryRetry" ELSE "retry"
    /\ UNCHANGED <<native, layer, offered>>

GtkSnapshot ==
    /\ ~Mac /\ DrawTurn
    /\ offered' = Chosen /\ layer' = Append(layer, [pick |-> offered', chrome |-> committed])
    /\ dirty' = "clean" /\ UNCHANGED native

(* Removing a holder can wake one pending capacity retry. A fresh request
 * can also draw before that retry; a successful draw consumes both. *)
Released == IF dirty \in {"retry", "ordinaryRetry"} /\ (Len(native) = NativeSlots \/ Held = LayerSlots)
            THEN Request(dirty = "ordinaryRetry") ELSE dirty

FinishRender(i) ==
    /\ native[i].stage = "render" /\ CanRender
    /\ IF Held = LayerSlots THEN
           /\ native' = Remove(native, i)
           \* Both copies plus this render fill all three native slots.
           \* Retiring the render itself triggers the capacity notification.
           /\ dirty' = IF Mutation = "loseRetry" THEN dirty ELSE Request(native[i].ordinary)
       ELSE
           /\ native' = [native EXCEPT ![i].stage = "copy", ![i].due = FALSE]
           /\ UNCHANGED dirty
    /\ UNCHANGED <<source, layer, offered, visible, modeline, failed, clock>>

(* Sequence order is reservation order, even for redraws of one revision.
 * A successful handoff fences earlier reservations, not just earlier frames. *)
FinishCopy(i) ==
    /\ native[i].stage = "copy" /\ dirty' = Released
    /\ IF native[i].obsolete /\ Mutation # "unfenced" THEN
           /\ native' = Remove(native, i) /\ UNCHANGED <<layer, offered>>
       ELSE
           /\ LET fenced == [j \in Indices(native) |->
                                IF j < i THEN [native[j] EXCEPT !.obsolete = TRUE] ELSE native[j]]
              IN native' = Remove(fenced, i)
           /\ offered' = native[i].pick /\ layer' = Append(layer, [pick |-> offered', chrome |-> 0])
    /\ UNCHANGED <<source, visible, modeline, failed, clock>>

FailCopy(i) ==
    /\ Failure # "none" /\ ~failed /\ failed' = TRUE
    /\ native[i].stage = "copy" /\ native' = Remove(native, i)
    /\ dirty' = IF Failure = "recover" THEN Request(native[i].ordinary) ELSE Released
    /\ UNCHANGED <<source, layer, offered, visible, modeline, clock>>

Show(i) ==
    /\ ~showed /\ showed' = TRUE /\ displayWait' = 0
    /\ visible' = layer[i].pick
    /\ modeline' = IF Mac THEN modeline ELSE layer[i].chrome
    /\ layer' = IF Mutation = "reorder" THEN Remove(layer, i) ELSE SubSeq(layer, i + 1, Len(layer))
    /\ waited' = IF visible'.frame >= watched THEN 0 ELSE waited
    /\ UNCHANGED <<source, dirty, native, offered, failed, drew, drawDue, watched>>

ShowModeline ==
    /\ Mac /\ modeline < committed /\ modeline' = committed
    /\ UNCHANGED <<source, dirty, native, layer, offered, visible, failed, clock>>

ServiceDue ==
    \/ drawDue /\ Eligible
    \/ Mutation # "starveDisplay" /\ displayWait = DisplayPeriods /\ Len(layer) > 0
    \/ \E i \in Indices(native) : native[i].due /\ (native[i].stage = "copy" \/ CanRender)

Refresh ==
    /\ ~ServiceDue
    /\ drew' = FALSE /\ showed' = FALSE /\ drawDue' = Eligible
    /\ displayWait' = IF Len(layer) > 0 /\ displayWait < DisplayPeriods
                       THEN displayWait + 1 ELSE displayWait
    /\ native' = [i \in Indices(native) |-> [native[i] EXCEPT !.due = TRUE]]
    /\ waited' = IF visible.frame < watched /\ watched <= committed /\ waited < RefreshLimit
                 THEN waited + 1 ELSE waited
    /\ UNCHANGED <<source, dirty, layer, offered, visible, modeline, failed, watched>>

RenderFinished == \E i \in Indices(native) : FinishRender(i)
CopyFinished == \E i \in Indices(native) : FinishCopy(i)
Failed == \E i \in Indices(native) : FailCopy(i)
Present == \E i \in Indices(layer) : Show(i)
SchedulerStep == Refresh \/ MacDraw \/ NativeBusy \/ GtkSnapshot \/ RenderFinished \/ CopyFinished \/ Present
\* The capacity slice isolates longer bursts of local updates, without IME.
LocalBurst == SchedulerStep \/ Failed \/ ShowModeline \/ LocalChange \/ Publish
Next == LocalBurst \/ Insert \/ Reject \/ Mark \/ Unmark
\* No other invalidation can justify a draw in these ordinary-key slices.
\* Let callbacks interleave for capacity pressure or hold one until both keys arrive.
OrdinaryTraffic == Insert \/ SchedulerStep
InsertBurst == Insert \/ (inputs = MaxInputs /\ SchedulerStep)
OrdinaryCausePreserved == dirty \in {"clean", "ordinary", "ordinaryRetry"}

(* Refresh may stutter when idle. While work is owed, every interval admits
 * only finitely many actions and cannot deadlock waiting for another input. *)
\* Only the macOS refinement below uses the callback state. The original
\* contract and its Next overrides keep a constant, unobserved component.
VARIABLE owner
allVars == <<vars, owner>>
Spec == Init /\ owner = FALSE /\ [][Next /\ UNCHANGED owner]_allVars /\ WF_vars(SchedulerStep)
SchedulerCanAdvance == ENABLED SchedulerStep

States == [frame : 0..committed, local : 0..local]
TypeOK ==
    /\ inputs \in 0..MaxInputs /\ committed \in 0..MaxFrames /\ local \in 0..inputs
    /\ dirty \in {"clean", "ordinary", "request", "retry", "ordinaryRetry"}
    /\ native \in Seq([pick : States, ordinary : BOOLEAN, stage : {"render", "copy"}, obsolete : BOOLEAN, due : BOOLEAN])
    /\ layer \in Seq([pick : States, chrome : 0..committed])
    /\ offered \in States /\ visible \in States /\ modeline \in 0..committed
    /\ {marked, failed, drew, showed, drawDue} \subseteq BOOLEAN
    /\ displayWait \in 0..DisplayPeriods /\ watched \in 1..MaxFrames /\ waited \in 0..RefreshLimit

BoundedBacklog ==
    /\ Len(native) <= NativeSlots /\ Occupied <= LayerSlots
    /\ (IF dirty = "clean" THEN 0 ELSE 1) + Len(native) + Len(layer) <= 1 + NativeSlots + LayerSlots

Covers(a, b) == a.frame >= b.frame /\ a.local >= b.local
NoObsoleteHandoff == [][Covers(offered', offered)]_vars
NoObsoleteDisplay == [][Covers(visible', visible)]_vars
DrawStarted == IF Mac THEN Len(native') > Len(native) ELSE Len(layer') > Len(layer)
LatestAtDraw == [][DrawStarted =>
                     (IF Mac THEN native'[Len(native')].pick ELSE layer'[Len(layer')].pick) = Current]_vars
PriorInvalidationPreserved ==
    [][inputs' > inputs /\ dirty # "clean" =>
        IF dirty \in {"request", "retry"} THEN dirty' \in {"request", "retry"} ELSE dirty' # "clean"]_vars
MarkedClearInvalidates == [][marked /\ ~marked' => dirty' = "request"]_vars
NoRedundantOrdinaryDraw == [][DrawStarted => dirty # "ordinary"]_vars

(* A dirty bit alone does not prove that a consumed local change survives.
 * Its exact version or a superseding one must still have an owner. *)
LatestAccountedFor ==
    \/ dirty # "clean" \/ visible = Current
    \/ \E i \in Indices(native) : ~native[i].obsolete /\ native[i].pick = Current
    \/ \E i \in Indices(layer) : layer[i].pick = Current

ModelineNotAhead == modeline <= visible.frame

(* Watch each publication, not just the last. Neither supersession nor input
 * resets its clock. A covering display must precede boundary RefreshLimit. *)
WithinRefreshBound == waited < RefreshLimit
EventualCoverage == (committed >= watched) ~> (visible.frame >= watched)
LocalProgress == <>[](visible.local = local)

(***************************************************************************
 * macOS redraw owner (#5861). Proposed transitions for #5862, NOT a claim
 * that today's callbacks recover from failure or viewDidHide. The decision
 * in #6001 keeps AppKit and the offscreen copy. EarlyKey is a separate
 * experiment: the isolated-key gain did not qualify the other workloads.
 *
 * Event                 | Owner / change relative to the table above
 * ----------------------+--------------------------------------------------
 * Commit, EchoCommit    | MingaApp.onFrameReady -> EditorNSView.renderFrame.
 *                       | Only a new snapshot echoing the latest accepted
 *                       | EditorNSView+Keyboard key sequence can open early.
 * Invalidate            | EditorNSView+Scroll local transform, +IME clear,
 *                       | blink, resize or exposure advances local, not frame.
 * Callback, EarlyDraw   | EditorNSView.draw and proposed synchronous key
 *                       | offer share one take. Never capture pixels in a
 *                       | queued closure. A repeated notification is not an
 *                       | exposure. A draw reserves before any next update.
 * Complete, Refuse      | CoreTextMetalRenderer.render, offscreen and copy
 *                       | completions, nextDrawable and preSubmit failure.
 *                       | On failure #5862 must re-arm the current request;
 *                       | a superseded attempt can release capacity only.
 * Defer, Repost         | Proposed EditorNSView.draw: if the interval's
 *                       | draw was spent, consume the AppKit callback but
 *                       | arm one window display-link wakeup. At the next
 *                       | eligible tick disarm it and call renderFrame().
 *                       | Never repost recursively in the same interval.
 * Retry, Cancelled      | onPresentationCapacityAvailable -> EditorNSView
 *                       | schedulePendingCapacityRedraw. Check task identity
 *                       | BEFORE clearing the slot, including after yield.
 * Suspend, Return       | viewDidHide/cleanupWindowResources and proposed
 *                       | viewDidUnhide/reattach: invalidate availability,
 *                       | preserve demand and request one fresh exposure.
 * Boundary, Display     | Shared Refresh and Show. As in CompositorTiming,
 *                       | handoff and observed display are distinct. Use
 *                       | its ordered service, not an inferred CA cutoff.
 *
 * One pending pair, not a queue. posted is an AppKit invalidation, task a
 * yielded retry and deferred a one-shot next-interval wakeup. cancelled
 * witnesses late delivery of any invalidated token. None owns a snapshot.
 * A busy draw waits for a credit. Release queues one task. A new revision
 * may supersede that task before it runs. A retry does not mint a revision.
 * Render/copy may complete in any order across suspension. Already handed
 * off layer contents can drain; no stale completion can hand off again.
 *
 * A refresh here is an eligible interval while attached. Assume eventual
 * return, one transient failed attempt at most, and the shared GPU and
 * layer service envelope. A queued task and AppKit service together take
 * at most the shared callback turn. No assumption of further user input.
 * age counts boundaries of continuous uncovered demand, NOT reset by
 * supersession, retry or suspension. This stronger bound depends on the
 * finite burst sizes. Neither this clock nor WF predicts AppKit latency,
 * drawable availability under persistent faults or physical scanout.
 ***************************************************************************)

\* Configs select an independent slice, never a second production scheduler.
EarlyKey == FALSE
AllowSuspend == TRUE
Defect == "none"

RedrawInit ==
    /\ Init /\ Mac /\ MarkedOnly
    /\ owner = [view |-> "live", exposure |-> 0, posted |-> FALSE, task |-> FALSE,
                deferred |-> FALSE, cancelled |-> FALSE, echo |-> FALSE, age |-> 0]

Awake == owner.view # "hidden"
CancelTask == owner.cancelled \/ owner.task
Arm(key) ==
    [owner EXCEPT !.posted = Awake /\ ~owner.deferred, !.task = FALSE, !.cancelled = CancelTask,
                   !.echo = key /\ Awake /\ ~drew /\ ~owner.deferred]

Commit == Publish /\ owner' = Arm(FALSE)
EchoCommit == EarlyKey /\ Publish /\ owner' = Arm(TRUE)
Invalidate == LocalChange /\ owner' = Arm(FALSE)

\* The exposure revision is reserved at hide so a return needs no input
\* budget. Old native slots remain occupied until their completions arrive.
Suspend ==
    /\ AllowSuspend /\ owner.view = "live" /\ inputs < MaxInputs
    /\ inputs' = inputs + 1 /\ local' = local + 1 /\ dirty' = "request"
    /\ native' = IF Defect = "unfencedView" THEN native
                 ELSE [i \in Indices(native) |-> [native[i] EXCEPT !.obsolete = TRUE]]
    /\ owner' = [Arm(FALSE) EXCEPT !.view = "hidden", !.exposure = local', !.posted = FALSE,
                                   !.deferred = FALSE, !.cancelled = CancelTask \/ owner.deferred]
    /\ UNCHANGED <<committed, marked, layer, offered, visible, modeline, failed, clock>>

Return ==
    /\ ~Awake
    /\ owner' = [owner EXCEPT !.view = "returned", !.posted = TRUE]
    /\ UNCHANGED vars

\* One permission exists before the first tick. Refresh replenishes it,
\* never another key echo or a return within the same interval. A tick
\* racing the synchronous offer expires the offer, not the AppKit request.
Take(early) ==
    /\ Awake /\ Requested
    /\ MacDraw \/ NativeBusy
    \* A second AppKit callback may already be queued. One stale callback
    \* represents any number of identical deliveries without another change.
    /\ \E queued \in BOOLEAN :
           owner' = [owner EXCEPT !.posted = early \/ queued, !.echo = FALSE,
                                  !.cancelled = CancelTask, !.task = FALSE]

EarlyDraw == owner.echo /\ Take(TRUE)

\* Delivery consumes needsDisplay even if admission fails. An outstanding
\* retry already owns a wakeup; otherwise retain exactly one until a tick.
Defer ==
    /\ owner' = [owner EXCEPT !.posted = FALSE,
                              !.deferred = ~owner.task /\ Defect # "loseWakeup"]
    /\ UNCHANGED vars

Repost ==
    /\ owner.deferred /\ Awake /\ ~drew
    /\ owner' = [owner EXCEPT !.deferred = FALSE, !.posted = TRUE]
    /\ UNCHANGED vars

Callback ==
    /\ owner.posted /\ Awake
    /\ IF Requested THEN IF drew THEN Defer ELSE Take(FALSE)
       ELSE /\ owner' = [owner EXCEPT !.posted = (Defect = "duplicate")]
            /\ dirty' = IF Defect = "duplicate" THEN "request" ELSE dirty
            /\ UNCHANGED <<source, native, layer, offered, visible, modeline, failed, clock>>

Retry ==
    /\ owner.task /\ Awake
    /\ owner' = [owner EXCEPT !.task = FALSE, !.posted = TRUE]
    /\ UNCHANGED vars

Cancelled ==
    /\ owner.cancelled
    /\ owner' = [owner EXCEPT !.cancelled = FALSE,
                             !.task = IF Defect = "cancelNew" THEN FALSE ELSE @]
    /\ UNCHANGED vars

\* Delegate successful acquisition and handoff to the shared scheduler.
\* Only a still-current, unhanded attempt can create new retry demand.
Retire(i) ==
    /\ native' = Remove(native, i)
    /\ dirty' = IF native[i].pick = Current /\ ~native[i].obsolete
                THEN IF Defect = "lose" THEN "clean" ELSE "request"
                ELSE Released
    /\ UNCHANGED <<source, layer, offered, visible, modeline, clock>>

Finish(i) ==
    /\ UNCHANGED failed
    /\ IF ~Awake \/ native[i].obsolete \/ (native[i].stage = "render" /\ Held = LayerSlots)
       THEN Retire(i)
       ELSE FinishRender(i) \/ FinishCopy(i)

Refuse(i) ==
    /\ Failure = "recover" /\ ~failed /\ failed' = TRUE
    /\ Retire(i)

Complete ==
    /\ \E i \in Indices(native) : Finish(i) \/ Refuse(i)
    /\ owner' = IF dirty # "request" /\ dirty' = "request" /\ Awake
                THEN [owner EXCEPT !.task = TRUE] ELSE owner

Boundary ==
    /\ Awake /\ Refresh
    /\ owner' = [owner EXCEPT !.echo = FALSE,
                 !.age = IF visible # Current /\ @ < RefreshLimit THEN @ + 1 ELSE @]

Display ==
    /\ Present
    /\ owner' = IF visible' = Current THEN [owner EXCEPT !.age = 0] ELSE owner

RedrawService == Callback \/ EarlyDraw \/ Retry \/ Repost \/ Cancelled \/ Complete \/ Display \/ Boundary \/ Return
RedrawNext == RedrawService \/ Commit \/ EchoCommit \/ Invalidate \/ Suspend
RedrawSpec == RedrawInit /\ [][RedrawNext]_allVars /\ WF_allVars(RedrawService)

RedrawCanAdvance == ENABLED RedrawService
CallbackBound ==
    /\ (owner.task => Awake /\ Requested)
    /\ (owner.echo => EarlyKey /\ Awake /\ ~drew /\ owner.posted /\ Requested)
    /\ (owner.deferred => Awake /\ Requested /\ ~owner.posted /\ ~owner.task)
    /\ (Awake /\ Requested => owner.posted \/ owner.task \/ owner.deferred)
    /\ (~Awake => ~owner.task /\ ~owner.posted /\ ~owner.echo /\ ~owner.deferred)
    /\ (dirty = "retry" => Len(native) = NativeSlots)

RedrawWithinBound == owner.age < RefreshLimit

\* A monotonic handoff can still belong to a retired view. Check against
\* the exposure serial independently of the renderer's obsolete bit.
NoRetiredHandoff ==
    [][Len(layer') > Len(layer) => (Awake /\ offered'.local >= owner.exposure)]_allVars

\* A cancelled continuation can arrive after the replacement retry was
\* queued. Forgetting the witness must be its only observable effect.
CancelledIsInert ==
    [][owner.cancelled /\ ~owner'.cancelled =>
       (UNCHANGED vars /\ owner' = [owner EXCEPT !.cancelled = FALSE])]_allVars

\* A failed or capacity-deferred attempt may be retried, but not while a
\* reservation or an accepted handoff for that exact pair still exists.
NoDuplicateDraw ==
    [][DrawStarted => (offered # Current /\ \A i \in Indices(native) : native[i].pick # Current)]_allVars
Idle ==
    /\ Awake /\ visible = Current /\ dirty = "clean" /\ native = <<>> /\ layer = <<>>
    /\ ~owner.posted /\ ~owner.task /\ ~owner.cancelled /\ ~owner.deferred
EventuallyIdle == <>[]Idle
=============================================================================
