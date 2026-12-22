---------------------------- MODULE ModelineFlush -----------------------------
EXTENDS Naturals

(* One macOS process; all requests and callbacks run on MainActor.
 * CATransaction.flush() is thread-wide, so the queue is shared across windows.
 *
 * Action      | StatusBarView.swift (path in sources.txt) or environment
 * ------------+----------------------------------------------------------------
 * Request(w)  | StatusBarView.body .onChange(of: state.mode) calls
 *             | ModelineFlush.request(). If not queued, set the static flag
 *             | and submit one DispatchQueue.main.async block.
 * Retire(w)   | Environment tears down a modeline/window. The queued block
 *             | captures no view or state; retirement cannot cancel it.
 * BeginFlush  | The main-queue block takes its slot, clears the static flag,
 *             | and calls synchronous CATransaction.flush().
 * FinishFlush | CATransaction.flush() returns and the main-queue block ends;
 *             | it does not clear or overwrite a successor's flag.
 *
 * Request/Retire steps inside BeginFlush..FinishFlush represent reentry, not
 * concurrent execution. The main queue cannot start a successor while its
 * previous block is still running.
 *
 * `armed` models the single Swift flag; `pending` counts submitted blocks not
 * yet started, so duplicate dispatches cannot hide behind the flag. `latest`,
 * `started` and `covered` are proof watermarks, not runtime window state. A
 * returned flush covers the requests made by its start, irrespective of window
 * lifetime. Requests after the start require a successor. Coverage is about
 * explicit flush calls, not Core Animation internals, pixels, frame cadence,
 * or a time bound. The process is assumed to remain running.
 *)
CONSTANTS Windows, MaxRequestsPerWindow, Defect
VARIABLES live, armed, pending, flushing, latest, started, covered

vars == <<live, armed, pending, flushing, latest, started, covered>>
Watermarks == [Windows -> 0..MaxRequestsPerWindow]

Init ==
    /\ live = Windows
    /\ armed = FALSE
    /\ pending = 0
    /\ flushing = FALSE
    /\ latest = [w \in Windows |-> 0]
    /\ started = latest
    /\ covered = latest

Request(w) ==
    /\ w \in live
    /\ latest[w] < MaxRequestsPerWindow
    /\ latest' = [latest EXCEPT ![w] = @ + 1]
    /\ IF ~armed \/ Defect = "skip-guard"
          THEN /\ armed' = TRUE
               /\ pending' = pending + 1
          ELSE UNCHANGED <<armed, pending>>
    /\ UNCHANGED <<live, flushing, started, covered>>

Retire(w) ==
    /\ w \in live
    /\ live' = live \ {w}
    /\ IF Defect = "cancel-on-last-retirement" /\ live' = {}
          THEN /\ armed' = FALSE
               /\ pending' = 0
          ELSE UNCHANGED <<armed, pending>>
    /\ UNCHANGED <<flushing, latest, started, covered>>

BeginFlush ==
    /\ pending > 0
    /\ ~flushing
    /\ pending' = pending - 1
    /\ armed' = (Defect = "clear-after-flush")
    /\ flushing' = TRUE
    /\ started' = latest
    /\ UNCHANGED <<live, latest, covered>>

FinishFlush ==
    /\ flushing
    /\ flushing' = FALSE
    /\ covered' = started
    /\ CASE Defect = "clear-after-flush" -> /\ armed' = FALSE
                                            /\ UNCHANGED pending
         [] Defect = "idle-requeue" /\ pending = 0 -> /\ armed' = TRUE
                                                     /\ pending' = 1
         [] OTHER -> UNCHANGED <<armed, pending>>
    /\ UNCHANGED <<live, latest, started>>

Next ==
    \/ \E w \in Windows : Request(w) \/ Retire(w)
    \/ BeginFlush
    \/ FinishFlush

(* Fair queue service and a returning synchronous call. Requests and window
 * retirements are optional, including when a call reenters the application. *)
Spec == Init /\ [][Next]_vars /\ WF_vars(BeginFlush) /\ WF_vars(FinishFlush)

TypeOK ==
    /\ live \subseteq Windows
    /\ armed \in BOOLEAN
    /\ pending \in Nat
    /\ flushing \in BOOLEAN
    /\ latest \in Watermarks
    /\ started \in Watermarks
    /\ covered \in Watermarks

AtMostOneQueued == pending <= 1
FlagTracksQueue == armed = (pending > 0)

CoverageOrder ==
    \A w \in Windows : covered[w] <= started[w] /\ started[w] <= latest[w]

LatestHasService ==
    \A w \in Windows :
        \/ latest[w] <= covered[w]
        \/ flushing /\ latest[w] <= started[w]
        \/ pending > 0

(* A queued block must have a request beyond the last start. An active flush
 * must have a request beyond the last return. Neither can spin without work. *)
NoIdleSpin ==
    /\ (pending > 0 => \E w \in Windows : started[w] < latest[w])
    /\ (flushing => \E w \in Windows : covered[w] < started[w])

(* A later request in the same window can cover an earlier one. Quantify over
 * all windows, not live, so even retirement of the last window cannot make
 * the obligation disappear. *)
Progress ==
    \A w \in Windows : \A r \in 1..MaxRequestsPerWindow :
        (latest[w] >= r) ~> (covered[w] >= r)
===============================================================================
