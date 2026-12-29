------------------------- MODULE MacOSCoreLifecycle -------------------------
EXTENDS Naturals, FiniteSets

(***************************************************************************
Action                         Source boundary (bundle mode, #6468/#6469)
Init, Launch, Install          BEAMProcessManager.start, handleTermination;
                               ProtocolConnection.replacing, start;
                               MingaApp.startProtocolConnection;
                               EditorCoreLifecycle.replaceConnection
Commit                         MingaApp.installStartupFrameCallback;
                               EditorCoreLifecycle.firstFrameDidCommit
Resync, Probe                  MingaApp.handleResetProbe; RecoveryManager.transportDidReconnect
Writer, Reader                 MingaApp.handleOutboundTransportFailure,
                               handleOutboundReaderDisconnect;
                               EditorCoreLifecycle.transportDidFail, readerDidClose
Deadline, Retired              EditorCoreLifecycle.waitForFirstFrame, awaitCoreTermination,
                               scheduleDeadline, failStartup; ProtocolConnection.stop
Exit                           EditorCoreLifecycle.coreDidExit;
                               BEAMProcessManager.handleTermination, terminationOutcome;
                               MingaApp.onTermination and onNormalExit callbacks
Restart, StopDeadline          RecoveryManager.presentTransportFailure, presentEditorCoreStopped;
                               BEAMProcessManager.retryStartup, restartTransportAfterFailure,
                               restartAfterRecovery; MingaApp.retryStartup
Capture, Flush, Output         ProtocolConnection.isCurrent callback; OutboundConnectionState.retire;
                               BEAMProcessManager.CoreOutputRelay.relay (attempt-tagged in target)
RequestQuit, Decide, Queue,    ApplicationQuitCoordinator.begin, receive, coreDidExit,
Drain, QuitNow, NormalQuit     transportDidDisconnect, transportRecoveryDidExpire;
                               MingaApp.applicationShouldTerminate, quitDuringStartup;
                               BEAMProcessManager.beginAppShutdown
  rust/minga-macos-core/src/quit.rs: ApplicationQuit.begin, receive, core_did_exit,
                                      transport_did_disconnect, replace_connection
  rust/minga-frontend-core/src/quit.rs: QuitHandshake.begin, receive_transition

Commit is the publication event from specs/frame-protocol, not an ACK or
an accepted write. Request correlation and wire ordering belong to Rust and
the frame model. Queue holds one matching final answer ahead of ordered EOF;
process notifications have their own queue.
***************************************************************************)
CONSTANTS Slice, Defect
VARIABLES core, live, quit, lag, transcript
vars == <<core, live, quit, lag, transcript>>
MaxGen == IF Slice = "repeated" THEN 3 ELSE 2
Gen == core.gen
Committed == core.frame = Gen
Transport == {"installed", "ready", "sync", "keyframe"}
Recovering == {"prompt", "stop", "failed", "delay"}
Retired == core.phase \in Recovering \cup {"terminated"}
Awaiting == quit.phase \in {"pending", "deciding"}
InitialQuit == [phase |-> "none", final |-> "none"]
Empty == [gen |-> 0, kind |-> "none"]
Attempt(g, frame, safe) == [gen |-> g, phase |-> "launch", frame |-> frame, safe |-> safe,
                            timer |-> "none", best |-> "none", reason |-> "none", eof |-> FALSE]
Init == /\ core = Attempt(1, 0, FALSE) /\ live = {1}
        /\ quit = InitialQuit /\ lag = Empty /\ transcript = {}

Install ==
    /\ core.phase = "launch"
    /\ core' = [core EXCEPT !.phase = IF Defect = "socket-is-ready" /\ core.frame > 0
                                      THEN "ready" ELSE "installed"]
    /\ UNCHANGED <<live, quit, lag, transcript>>
Commit(g) ==
    /\ core.phase \in {"installed", "keyframe"}
    /\ core' = [core EXCEPT !.phase = "ready", !.frame = g]
    /\ UNCHANGED <<live, quit, transcript>>
Resync ==
    /\ core.phase = "ready"
    /\ core' = [core EXCEPT !.phase = "sync"]
    /\ UNCHANGED <<live, quit, lag, transcript>>
Probe ==
    /\ core.phase = "sync" \/ (Defect = "retired-probe" /\ core.phase = "prompt" /\ Committed)
    /\ core' = [core EXCEPT !.phase = "keyframe"]
    /\ UNCHANGED <<live, quit, transcript>>

\* Keep the first timer, but update evidence independently. Unexpected bytes
\* outrank a failed write, ordinary EOF, a timeout and a generic child exit.
Best(old, new) == CASE "protocol" \in {old, new} -> "protocol"
                    [] "writer" \in {old, new} -> "writer"
                    [] OTHER -> new
Closing(cause) == [core EXCEPT !.phase = "closing", !.best = Best(@, cause),
                       !.timer = IF @ = "none" THEN cause ELSE @,
                       !.eof = @ \/ cause # "writer"]
Writer ==
    /\ core.phase \in Transport \cup {"closing"}
    /\ core' = Closing("writer")
    /\ UNCHANGED <<live, quit, transcript>>
Termination == [core EXCEPT !.phase = "terminated"]
Approve == /\ core' = Termination /\ quit' = [quit EXCEPT !.phase = "approved", !.final = "none"]
Reader(cause) ==
    /\ core.phase \in Transport \cup {"closing", "drain"}
    /\ ~core.eof /\ quit.final = "none"
    /\ IF core.phase = "drain" THEN Approve
       ELSE /\ core' = Closing(cause) /\ UNCHANGED quit
    /\ UNCHANGED <<live, transcript>>

Failure(reason) == [core EXCEPT !.phase = "prompt", !.reason = reason]
CancelRequest == IF Awaiting \/ quit.phase = "proceeding" THEN [InitialQuit EXCEPT !.phase = "canceled"] ELSE quit
Deadline ==
    /\ core.phase \in {"launch", "installed", "closing", "drain", "sync", "keyframe"}
    /\ quit.final = "none"
    /\ IF core.phase = "drain" \/ (Defect = "approve-live" /\ Awaiting /\ core.eof) THEN Approve
       ELSE /\ core' = Failure(CASE core.best = "none" -> "timeout"
                                 [] Defect = "writer-timer" /\ ~Committed -> core.timer
                                 [] OTHER -> core.best)
            /\ quit' = CancelRequest
    /\ UNCHANGED <<live, transcript>>

\* An explicit handshake survives independent process exit. A pending quit
\* with an open reader must drain its final answer before inferring consent.
Exit(status) ==
    /\ Gen \in live /\ core.phase # "terminated"
    /\ live' = live \ {Gen}
    /\ CASE core.phase = "stop" -> /\ core' = [core EXCEPT !.phase = "delay"] /\ UNCHANGED quit
         [] Retired /\ status = 0 /\ Committed /\ core.timer # "none" /\ Defect = "forge-approval" -> Approve
         [] Retired -> /\ core' = IF Defect = "clean-exit" /\ status = 0 /\ Committed /\ core.timer # "none"
                                  THEN Termination ELSE core
                       /\ UNCHANGED quit
         [] quit.phase = "pending" /\ ~core.eof /\ Defect # "skip-drain" ->
              /\ core' = [core EXCEPT !.phase = "drain"] /\ UNCHANGED quit
         [] Awaiting \/ quit.phase = "proceeding" -> Approve
         [] OTHER -> /\ core' = Failure(IF core.best = "none" \/ (Defect = "fast-exit" /\ ~Committed)
                                         THEN "exit" ELSE core.best)
                     /\ UNCHANGED quit
    /\ UNCHANGED transcript

Restart(safe) ==
    /\ core.phase \in {"prompt", "failed"} /\ Gen < MaxGen
    /\ ~safe \/ (~Committed /\ ~core.safe)
    /\ core' = [core EXCEPT !.safe = @ \/ safe,
                  !.phase = IF live = {} \/ Defect = "early-replacement" THEN "delay" ELSE "stop"]
    /\ UNCHANGED <<live, quit, lag, transcript>>
StopDeadline ==
    /\ core.phase = "stop" /\ ~(Defect = "unbounded-stop" /\ Committed /\ core.timer # "none")
    /\ core' = [core EXCEPT !.phase = "failed"]
    /\ UNCHANGED <<live, quit, lag, transcript>>
Launch ==
    /\ core.phase = "delay"
    /\ core' = Attempt(Gen + 1, core.frame, core.safe)
    /\ live' = live \cup {Gen + 1} /\ quit' = InitialQuit /\ transcript' = {}
    /\ UNCHANGED lag

RequestQuit ==
    /\ core.phase \in Transport /\ Committed /\ quit.phase \in {"none", "canceled"}
    /\ quit' = [InitialQuit EXCEPT !.phase = "pending"]
    /\ UNCHANGED <<core, live, lag, transcript>>
Decide ==
    /\ quit.phase = "pending" /\ quit.final = "none" /\ Gen \in live /\ ~core.eof
    /\ quit' = [quit EXCEPT !.phase = "deciding"]
    /\ UNCHANGED <<core, live, lag, transcript>>
Queue(outcome) ==
    /\ Awaiting /\ quit.final = "none" /\ Gen \in live /\ ~core.eof
    /\ quit' = [quit EXCEPT !.final = outcome]
    /\ UNCHANGED <<core, live, lag, transcript>>
Drain ==
    /\ quit.final # "none"
    /\ IF core.phase = "drain" /\ quit.final = "proceeding" THEN Approve
       ELSE /\ quit' = [phase |-> quit.final, final |-> "none"]
            /\ core' = IF core.phase = "drain" THEN Failure(Best(core.best, "exit")) ELSE core
    /\ UNCHANGED <<live, lag, transcript>>
QuitNow ==
    /\ core.phase \in Recovering \/ (~Committed /\ core.phase # "terminated")
    /\ core' = Termination /\ quit' = [InitialQuit EXCEPT !.phase = "direct"]
    /\ UNCHANGED <<live, lag, transcript>>
NormalQuit ==
    /\ core.phase = "ready" /\ quit.phase = "none"
    /\ core' = Termination /\ quit' = [InitialQuit EXCEPT !.phase = "editor"]
    /\ live' = {} /\ UNCHANGED <<lag, transcript>>

\* Transcript entries carry the attempt, not a reusable process name. A fast
\* exit does not discard pending output while its own failure is on screen.
Output(g) ==
    /\ ~Committed /\ core.phase # "terminated"
    /\ transcript' = transcript \cup {g} /\ UNCHANGED <<core, live, quit>>
Capture(kind) ==
    /\ lag = Empty /\ core.phase \in Transport
    /\ kind # "output" \/ ~Committed
    /\ lag' = [gen |-> Gen, kind |-> kind] /\ UNCHANGED <<core, live, quit, transcript>>
Kinds == {"writer", "reader", "frame", "exit", "deadline", "probe", "output"}
Callback(kind, g) ==
    CASE kind = "writer" -> Writer
      [] kind = "reader" -> Reader("eof")
      [] kind = "frame" -> Commit(g)
      [] kind = "exit" -> Exit(0)
      [] kind = "deadline" -> Deadline
      [] kind = "probe" -> Probe
      [] kind = "output" -> Output(g)
\* Socket retirement does not retire the process observer or the output relay.
Obsolete == lag.gen # Gen \/ (Retired /\ lag.kind \notin {"output", "exit"})
Flush ==
    LET bypass == \/ Defect = "old-writer" /\ lag.kind = "writer" /\ lag.gen # Gen
                  \/ Defect = "old-frame" /\ lag.kind = "frame" /\ lag.gen # Gen
                  \/ Defect = "old-output" /\ lag.kind = "output"
                  \/ Defect = "retired-probe" /\ lag.kind = "probe" /\ lag.gen = Gen
    IN /\ lag # Empty /\ lag' = Empty
       /\ IF Obsolete /\ ~bypass THEN UNCHANGED <<core, live, quit, transcript>>
          ELSE Callback(lag.kind, lag.gen)

\* Name immediate deliveries individually so TLC prints the race in its trace.
FrameCommitted == Commit(Gen) /\ UNCHANGED lag
ResetProbe == Probe /\ UNCHANGED lag
WriterFailed == Writer /\ UNCHANGED lag
UnexpectedBytes == Reader("protocol") /\ UNCHANGED lag
ReaderEOF == Reader("eof") /\ UNCHANGED lag
CleanExit == Exit(0) /\ UNCHANGED lag
Crash == Exit(1) /\ UNCHANGED lag
TimerFires == Deadline /\ UNCHANGED lag
StartupOutput == Output(Gen) /\ UNCHANGED lag

Next == \/ Install \/ Resync \/ Restart(TRUE) \/ Restart(FALSE) \/ StopDeadline \/ Launch
        \/ RequestQuit \/ Decide \/ Queue("canceled") \/ Queue("proceeding") \/ Drain \/ QuitNow \/ NormalQuit
        \/ Flush \/ (\E kind \in Kinds : Capture(kind))
        \/ FrameCommitted \/ ResetProbe \/ WriterFailed \/ UnexpectedBytes \/ ReaderEOF
        \/ CleanExit \/ Crash \/ TimerFires \/ StartupOutput
Spec == Init /\ [][Next]_vars
FairSpec == Spec /\ WF_vars(TimerFires) /\ WF_vars(StopDeadline) /\ WF_vars(Launch) /\ WF_vars(Drain)

SingleChild == Cardinality(live) <= 1
MatchingCommit == core.phase = "ready" => Committed /\ Gen \in live
\* A label written by Approve is not evidence. Check the prior handshake
\* and whether this child just exited or its observed exit is draining.
ApprovalEvidence ==
    /\ ~Retired /\ Committed /\ Gen \notin live'
    /\ Gen \in live \/ core.phase = "drain"
    /\ quit.phase \in {"pending", "deciding", "proceeding"}
    /\ quit.phase = "pending" => IF core.phase = "drain" THEN quit.final # "canceled" ELSE core.eof
QuitAuthority == [][core.phase # "terminated" /\ core'.phase = "terminated" =>
                         QuitNow \/ NormalQuit \/ (quit'.phase = "approved" /\ ApprovalEvidence)]_vars
RecoveryQuitAvailable == Retired /\ core.phase # "terminated" => ENABLED QuitNow
SpecificReason == core.best = "protocol" /\ core.phase = "prompt" => core.reason = "protocol"
OwnTranscript == transcript \subseteq {Gen}
OldCallbacksInert == [][lag # Empty /\ lag' = Empty /\ Obsolete => UNCHANGED <<core, live, quit>>]_vars
PendingFinalWins == [][quit.phase = "pending" /\ quit.final = "canceled" => quit'.phase # "approved"]_vars
QuitFinal == [][core.phase = "terminated" => UNCHANGED <<core, live, quit>>]_vars
RestartSettles == (core.phase \in {"stop", "delay"}) ~> (core.phase \notin {"stop", "delay"})
StartupSettles == \A g \in 1..MaxGen : (Gen = g /\ ~Committed /\ ~Retired) ~>
                                        (Gen # g \/ Committed \/ Retired)
FailureSettles == (core.phase \in {"closing", "drain"}) ~> Retired
=============================================================================
