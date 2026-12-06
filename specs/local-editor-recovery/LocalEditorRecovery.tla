------------------------- MODULE LocalEditorRecovery -------------------------
\* The local interruption slice of FrameProtocol. The ordinary frame model checks
\* generation/sequence allocation and commit lineage. This slice abstracts a
\* complete base-zero frame as one FIFO message and checks the additional owner,
\* retained lifecycle control, exact lease and input-scope ordering.
\* LoseOwner/Attach: frontend/manager.ex begin_interruption/1, attach_editor,
\*   bind_editor and matching monitor DOWN; output_pressure.ex reservation.
\* Attempt/Retry/Write: renderer/server.ex cast_editor_reset, recovery_handler.ex,
\*   frame_handler.ex await_or_commit, manager/output_handler.ex write_control,
\*   attempt_next_output. Retained control takes precedence over retained frames.
\* ReceiveWait/Commit/ReceiveResume: go/internal/frame/local_recovery.go,
\*   state.go Commit, macos/Sources/Renderer/CommandDispatcher.swift.
\* ExactAck: renderer/ack_handler.ex, ack_lease.ex, state.ex complete_local_recovery,
\*   manager.ex replacement_committed; Notice: settle_resume/1.
\* Shutdown: Minga.Application.prep_stop/1 retires recovery before the supervisor stops children.
\* Acquire/ApplyInput: Tea View.InputScope admission and revocation at waiting,
\*   ui/local_recovery.go and Tea scoped delayed results; Swift ProtocolEncoder queue,
\*   AppDelegate native acquisition epoch, GTK input.go epoch and main context.
\* Input here is only a ghost scope/owner, never a modelled raw input queue.
EXTENDS Naturals, Sequences, FiniteSets
CONSTANT MaxInterruptions
VARIABLE recovery

None == [kind |-> "none", token |-> 0, owner |-> 0, id |-> 0]
Wait(t) == [kind |-> "wait", token |-> t, owner |-> 0, id |-> 0]
Frame(t, o, i) == [kind |-> "frame", token |-> t, owner |-> o, id |-> i]
Resume(f) == [f EXCEPT !.kind = "resume"]
NoInput == [scope |-> 0, owner |-> 0]

Init == recovery = [owner |-> 1, bound |-> 1, token |-> 0, pending |-> FALSE,
                    offered |-> FALSE,
                    control |-> None, lease |-> None, framePending |-> FALSE,
                    next |-> 1, attempts |-> 0, wire |-> <<>>, statuses |-> <<>>,
                    feToken |-> 0, fePaused |-> FALSE, feOwner |-> 0,
                    committed |-> None, scope |-> 1, acquired |-> NoInput,
                    acked |-> {}, notices |-> {}, badInput |-> FALSE, stopping |-> FALSE]

Shutdown ==
    /\ ~recovery.stopping
    /\ recovery' = [recovery EXCEPT !.stopping = TRUE, !.owner = 0, !.bound = 0,
                     !.pending = FALSE, !.control = None, !.lease = None, !.framePending = FALSE]

LoseOwner ==
    /\ recovery.owner # 0
    /\ recovery.token < MaxInterruptions
    /\ recovery' = [recovery EXCEPT !.owner = 0, !.bound = 0,
                     !.token = @ + 1, !.pending = recovery.offered,
                     !.control = IF recovery.offered THEN Wait(recovery.token + 1) ELSE None, !.lease = None,
                     !.framePending = FALSE, !.attempts = 0]

Attach ==
    /\ recovery.owner = 0
    /\ ~recovery.stopping
    /\ recovery' = [recovery EXCEPT !.owner = recovery.token + 1]

Bind ==
    /\ recovery.owner # 0 /\ recovery.bound = 0
    /\ recovery' = [recovery EXCEPT !.bound = recovery.owner]

Attempt ==
    /\ (recovery.pending \/ ~recovery.offered)
    /\ recovery.owner # 0 /\ recovery.bound = recovery.owner
    /\ recovery.lease = None /\ recovery.control.kind # "resume"
    /\ recovery.attempts < 2
    /\ recovery' = [recovery EXCEPT !.lease = Frame(recovery.token, recovery.owner, recovery.next),
                     !.framePending = TRUE, !.next = @ + 1, !.attempts = @ + 1]

Retry ==
    /\ recovery.lease # None /\ recovery.attempts < 2
    /\ recovery' = [recovery EXCEPT !.lease = None, !.framePending = FALSE]

WriteControl ==
    /\ recovery.control # None
    /\ recovery' = [recovery EXCEPT !.wire = Append(@, recovery.control),
                     !.control = None,
                     !.pending = IF recovery.control.kind = "resume" THEN FALSE ELSE @,
                     !.notices = IF recovery.control.kind = "resume" THEN @ \cup {recovery.control.token} ELSE @]

WriteFrame ==
    /\ recovery.framePending /\ recovery.control = None
    /\ recovery' = [recovery EXCEPT !.wire = Append(@, recovery.lease), !.framePending = FALSE,
                     !.offered = TRUE]

ReceiveWait ==
    /\ recovery.wire # <<>> /\ Head(recovery.wire).kind = "wait"
    /\ LET t == Head(recovery.wire).token IN
       recovery' = [recovery EXCEPT !.wire = Tail(@), !.feToken = t,
                      !.fePaused = TRUE, !.committed = None]

Commit ==
    /\ recovery.wire # <<>> /\ Head(recovery.wire).kind = "frame"
    /\ LET f == Head(recovery.wire) IN
       recovery' = [recovery EXCEPT !.wire = Tail(@), !.committed = f,
                       !.feOwner = f.owner, !.statuses = Append(@, f)]

Reject ==
    /\ recovery.wire # <<>> /\ Head(recovery.wire).kind = "frame"
    /\ recovery' = [recovery EXCEPT !.wire = Tail(@)]

ExactAck ==
    /\ recovery.statuses # <<>>
    /\ LET f == Head(recovery.statuses) IN
       IF recovery.pending /\ f = recovery.lease /\ f.owner = recovery.owner /\ f.token = recovery.token
       THEN recovery' = [recovery EXCEPT !.statuses = Tail(@), !.lease = None,
                           !.control = Resume(f), !.acked = @ \cup {f.token}]
       ELSE IF f = recovery.lease /\ f.owner = recovery.owner
            THEN recovery' = [recovery EXCEPT !.statuses = Tail(@), !.lease = None]
            ELSE recovery' = [recovery EXCEPT !.statuses = Tail(@)]

ReceiveResume ==
    /\ recovery.wire # <<>> /\ Head(recovery.wire).kind = "resume"
    /\ LET f == Head(recovery.wire) IN
       IF recovery.fePaused /\ f.token = recovery.feToken /\ f = Resume(recovery.committed)
       THEN recovery' = [recovery EXCEPT !.wire = Tail(@), !.fePaused = FALSE, !.scope = f.token + 1]
       ELSE recovery' = [recovery EXCEPT !.wire = Tail(@)]

Acquire ==
    /\ recovery.acquired = NoInput
    /\ ~recovery.fePaused /\ recovery.feOwner # 0
    /\ recovery' = [recovery EXCEPT !.acquired = [scope |-> recovery.scope, owner |-> recovery.feOwner]]

ApplyInput ==
    /\ recovery.acquired # NoInput
    /\ LET admitted == ~recovery.fePaused /\ recovery.acquired.scope = recovery.scope /\ ~recovery.pending /\ recovery.owner # 0 IN
       recovery' = [recovery EXCEPT !.acquired = NoInput,
                     !.badInput = @ \/ (admitted /\ recovery.acquired.owner # recovery.owner)]

Next == Shutdown \/ LoseOwner \/ Attach \/ Bind \/ Attempt \/ Retry \/ WriteControl \/ WriteFrame \/ ReceiveWait \/ Commit \/ Reject \/ ExactAck \/ ReceiveResume \/ Acquire \/ ApplyInput

NoOldInput == ~recovery.badInput
NoticeRequiresExactAck == recovery.notices \subseteq recovery.acked
ResumeRequiresExactCommit == recovery.fePaused \/ recovery.scope = 1 \/ recovery.scope - 1 \in recovery.acked
NoRecoveryAfterShutdown == ~recovery.stopping \/ (recovery.control = None /\ ~recovery.pending)
NoColdWait == recovery.offered \/ (~recovery.pending /\ recovery.control.kind # "wait")
=============================================================================
