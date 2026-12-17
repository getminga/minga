--------------------------- MODULE CompositorTiming ---------------------------
EXTENDS Integers, Sequences, FiniteSets

(* Refine the successful macOS path in PresentationScheduler. One foreground
 * layer, one visible drawable and two remaining credits. Frame IDs are in
 * handoff order, NOT input or publication order. Assume no drop or bypass
 * within this FIFO. Neither FIFO display nor any lead is a promise by macOS.
 *
 * Action         | Owner or observation (paths in sources.txt)
 * ---------------+------------------------------------------------------------
 * Acquire        | CoreTextMetalRenderer.swift render, offscreen completion:
 *                | drawableProvider() from EditorNSView.swift draw calls
 *                | CAMetalLayer.nextDrawable(). Ready is the first cycle in
 *                | which a candidate wants a drawable.
 * Handoff        | render, copy completion: factories.present(drawable),
 *                | NativeRenderResources.swift default calls present().
 *                | MetalPresentationSubmit marks the copy commit, not this.
 * Cutoff, Accept | Environment: freeze eligibility, then accept up to Batch
 *                | requests and reserve distinct slots. No app timestamp.
 * Display        | Environment: consume the oldest reservation, releasing a
 *                | credit. render's addPresentedHandler reports presentedTime,
 *                | not the target and not the time the handler ran.
 * Slip, Advance  | Environment: miss a due display, advance one refresh.
 *
 * Compare the SAME ready sequence: isolated, three together, quiet, isolated.
 * Each cycle first services any due display. Acquisition and successful copy
 * take less than a cycle here: handoffs can straddle Cutoff but must finish
 * this cycle once a credit is taken. Missing the cutoff costs one cycle of
 * eligibility. Acceptance can be later; a prior reservation can then displace
 * the target. Display service may run late without rewriting that target.
 *
 * In healthy runs the environment loses at most one due service over the
 * whole trace (MaxSlips) and weak fairness prevents indefinite stuttering.
 * Stalled misses every due service without consuming the transient slip
 * budget. Acquisition and selection continue until both credits are held.
 * End leaves room for a missed cutoff, two periods of lead and a slip after
 * the last isolated arrival. QuietDrain checks that it really is isolated.
 * Only the timestamp saturates at End: service and sampling keep cycling.
 *
 * Read frames[i] as a timeline, not a latency sample. eligible is the first
 * possible selection; eligible + Lead is the first display absent contention.
 * Example executions (one entry per Ready, all handoffs before Cutoff except
 * the indicated miss, Batch = 2 except the single-acceptance control):
 *
 * Scenario            eligible       accepted       target         shown
 * Lead 1              0 5 5 6 14     0 5 5 6 14     1 6 7 8 15     1 6 7 8 15
 * Lead 2              0 5 5 7 14     0 5 5 7 14     2 7 8 9 16     2 7 8 9 16
 * Lead 1, miss first  1 5 5 6 14     1 5 5 6 14     2 6 7 8 15     2 6 7 8 15
 * Lead 1, Batch 1     0 5 5 6 14     0 5 6 7 14     1 6 7 8 15     1 6 7 8 15
 * Lead 1, slip at 6   0 5 5 7 14     0 5 5 7 14     1 6 7 8 15     1 7 8 9 15
 *
 * The fourth candidate is ready at 5 but cannot acquire a drawable until
 * service frees a credit. The third one's reservation (or later acceptance
 * under Batch = 1) can cost a refresh without any late display.
 *)
CONSTANTS Lead, Batch, MaxSlips, Stalled
ASSUME /\ Lead \in 1..2 /\ Batch \in 1..2
       /\ MaxSlips \in 0..1 /\ Stalled \in BOOLEAN

Ready == <<0, 5, 5, 5, 14>>
Ids == DOMAIN Ready
Capacity == 2
End == 19
None == -1

VARIABLES now, phase, slips, frames
vars == <<now, phase, slips, frames>>

Acquired == DOMAIN frames
Offered == {i \in Acquired : frames[i].handoff # None}
Accepted == {i \in Offered : frames[i].accepted # None}
Shown == {i \in Accepted : frames[i].shown # None}
Pending == Acquired \ Shown
NextAcquire == Len(frames) + 1
NextHandoff == Cardinality(Offered) + 1
NextAccept == Cardinality(Accepted) + 1
HeadOfQueue == Cardinality(Shown) + 1

CanAcquire == /\ NextAcquire \in Ids /\ Ready[NextAcquire] <= now
              /\ Cardinality(Pending) < Capacity
CanAccept == /\ NextAccept \in Offered /\ frames[NextAccept].eligible <= now
             /\ Cardinality({i \in Accepted : frames[i].accepted = now}) < Batch
Due == HeadOfQueue \in Accepted /\ frames[HeadOfQueue].target <= now

Init == now = 0 /\ phase = "service" /\ slips = 0 /\ frames = <<>>

Display ==
    /\ phase = "service" /\ (~Due \/ ~Stalled)
    /\ frames' = IF Due THEN [frames EXCEPT ![HeadOfQueue].shown = now] ELSE frames
    /\ phase' = "open"
    /\ UNCHANGED <<now, slips>>

Slip ==
    /\ phase = "service" /\ Due /\ (Stalled \/ slips < MaxSlips)
    /\ slips' = IF Stalled THEN slips ELSE slips + 1
    /\ phase' = "open"
    /\ UNCHANGED <<now, frames>>

Acquire ==
    /\ phase # "service" /\ CanAcquire
    /\ frames' = Append(frames, [acquired |-> now, handoff |-> None, eligible |-> None,
                                 accepted |-> None, target |-> None, shown |-> None])
    /\ UNCHANGED <<now, phase, slips>>

Handoff ==
    /\ phase # "service" /\ NextHandoff \in Acquired
    /\ frames' = [frames EXCEPT ![NextHandoff].handoff = now,
                               ![NextHandoff].eligible = IF phase = "open" THEN now ELSE now + 1]
    /\ UNCHANGED <<now, phase, slips>>

Cutoff ==
    /\ phase = "open" /\ phase' = "closed"
    /\ UNCHANGED <<now, slips, frames>>

Accept ==
    /\ phase = "closed" /\ CanAccept
    /\ LET i == NextAccept
           slot == IF i > 1 /\ frames[i - 1].target >= now + Lead
                   THEN frames[i - 1].target + 1 ELSE now + Lead
       IN frames' = [frames EXCEPT ![i].accepted = now, ![i].target = slot]
    /\ UNCHANGED <<now, phase, slips>>

Advance ==
    /\ phase = "closed" /\ ~CanAcquire /\ Offered = Acquired /\ ~CanAccept
    /\ now' = IF now < End THEN now + 1 ELSE End
    /\ phase' = "service"
    /\ UNCHANGED <<slips, frames>>

Next == Display \/ Slip \/ Acquire \/ Handoff \/ Cutoff \/ Accept \/ Advance
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)

Stamp == {None} \union (0..End)
TypeOK ==
    /\ now \in 0..End /\ phase \in {"service", "open", "closed"} /\ slips \in 0..MaxSlips
    /\ Acquired \subseteq Ids
    /\ frames \in Seq([acquired : 0..End, handoff : Stamp, eligible : Stamp,
                      accepted : Stamp, target : Stamp, shown : Stamp])

Ordered ==
    /\ Offered = 1..Cardinality(Offered) /\ Accepted = 1..Cardinality(Accepted)
    /\ Shown = 1..Cardinality(Shown)
    /\ \A i \in Acquired : LET f == frames[i] IN
          /\ Ready[i] <= f.acquired
          /\ (f.handoff # None => f.handoff >= f.acquired /\ f.eligible \in f.handoff..(f.handoff + 1))
          /\ (f.accepted # None => i \in Offered /\ f.accepted >= f.eligible)
          /\ (f.target # None) = (i \in Accepted)
          /\ (f.shown # None => i \in Accepted /\ f.shown >= f.target)
    /\ \A i \in Offered \ {1} : frames[i-1].handoff <= frames[i].handoff
    /\ \A i \in Accepted \ {1} : /\ frames[i-1].accepted <= frames[i].accepted
                                  /\ frames[i-1].target < frames[i].target
    /\ \A i \in Shown \ {1} : frames[i-1].shown < frames[i].shown

Bounded == /\ Cardinality(Pending) <= Capacity
           /\ \A i \in Accepted : Cardinality({j \in Accepted : frames[j].accepted = frames[i].accepted}) <= Batch

(* Distinguish a lost cutoff, a full batch, a reserved slot and a late show.
 * Merely waiting for feedback from an older drawable proves none of these. *)
Timing ==
    \A i \in Accepted : LET f == frames[i] IN
        /\ f.target >= f.accepted + Lead
        /\ (f.accepted > f.eligible => i > 1 /\ Batch = 1 /\ frames[i-1].accepted = f.eligible)
        /\ (f.target > f.accepted + Lead => i > 1 /\ f.target = frames[i-1].target + 1)
        /\ (i \in Shown => f.shown <= f.target + slips)

FixedTargets == [][\A i \in Accepted : frames'[i].target = frames[i].target]_vars
QuietDrain == /\ (now = 14 /\ phase = "service" => Shown = 1..4)
              /\ (now = End => Shown = Ids)
Progress == \A i \in Ids : (i \in Accepted) ~> (i \in Shown)

(* The stalled witness must keep refreshing, accept the next candidate
 * after the first missed display, and fill the layer well before End. *)
StallIsolation ==
    now >= Ready[2] + 2 =>
        /\ Shown = {} /\ Accepted = 1..Capacity /\ Pending = Accepted
        /\ frames[1].target < frames[2].handoff /\ Due

(* Stronger claims to falsify, not known implementation defects. *)
FirstDeadline == 1 \in Shown => frames[1].shown = Ready[1] + Lead
NoSlotConflict == \A i \in Accepted : frames[i].target = frames[i].accepted + Lead
NoLateDisplay == \A i \in Shown : frames[i].shown = frames[i].target
===============================================================================
