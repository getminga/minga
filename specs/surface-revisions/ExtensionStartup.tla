------------------------- MODULE ExtensionStartup -------------------------
EXTENDS Naturals

(* Action to code map. This slice starts after private contribution staging.
 * Begin, QueueDecision, Abort, FenceStop, Withdraw: Minga.Extension.Instance.StartTransition and Instance.Projection own startup and rollback. Instance.StopTransition and Instance.QuiescenceTransition close admission and withdraw the accepted activation.
 * Arm, Open, StartCallback: Minga.Extension.CodeLease prepares the exact readiness cell and checks it for ordinary admission through CallbackInvoker. Publication opens that cell locally after commit, or Instance opens it on the editorless path.
 * Decide: Instance.Projection and Minga.Extension.Registry guard the transition to running in the Registry owner's turn. A queued request retains the original Instance, finalizer, activation and runtime child.
 * Commit, Notify, CompleteCanceled: Minga.Extension.Publication finalizes the protected ETS sidebar and sends the Editor wakeup on success. Instance.StartTransition replies to start waiters. The editorless finalizer still completes the local readiness step. A fenced finalizer only completes its own work so withdrawal can proceed.
 * Lose, ChangeChild: Instance.TransitionHandler, Instance.RuntimeTransition, and MingaEditor.GenerationSupervisor. Loss of the startup identities can race with a queued Registry request or an accepted decision.
 * Recover: Instance.Recovery reads the Registry and the source's readiness before adopting a child.
 * QueueNotice and DeliverNotice stand for an operation retaining old authority across withdrawal and replacement. An old readiness attempt carries the old cell even if the caller invokes it locally.
 *)

CONSTANT Defect
VARIABLE startup

S == startup
No == [present |-> FALSE]
Peers == {"instance", "finalizer", "lease owner", "declaration"}
Notices == {"abort", "open", "notify"}
Scope(n, mode) ==
    [activation |-> n, instance |-> <<"instance", n>>,
     finalizer |-> <<IF mode = "editorless" THEN "instance" ELSE "publication", n>>, child |-> <<n, 1>>]

Empty(n, mode, request, notice) ==
    [sequence |-> n, mode |-> mode, scope |-> No, live |-> {}, child |-> <<0, 0>>,
     cell |-> "absent", request |-> request, notice |-> notice,
     accepted |-> No, registry |-> No, committed |-> No, sidebar |-> No,
     receipt |-> No, called |-> No, adopted |-> No]

Init == \E mode \in {"editor", "editorless"}: S = Empty(0, mode, No, No)

Begin ==
    /\ S.scope = No /\ S.sequence < 2
    /\ LET scope == Scope(S.sequence + 1, S.mode) IN
       S' = [S EXCEPT !.sequence = @ + 1, !.scope = scope, !.live = Peers,
                     !.child = scope.child, !.cell = "preparing"]

Arm ==
    /\ S.cell = "preparing" /\ "lease owner" \in S.live
    /\ S' = [S EXCEPT !.cell = "armed"]

PrematureDisclosure ==
    /\ Defect = "startup-publish-before-arm"
    /\ S.cell = "preparing" /\ S.registry = No
    /\ S' = [S EXCEPT !.registry = S.scope,
                     !.sidebar = IF S.mode = "editor" THEN S.scope ELSE @]

Abort ==
    /\ S.cell \in {"preparing", "armed"}
    /\ S' = [S EXCEPT !.cell = "canceled"]

QueueDecision ==
    /\ S.cell = "armed" /\ S.request = No /\ "finalizer" \in S.live
    /\ S' = [S EXCEPT !.request = S.scope]

Decide ==
    /\ S.request # No
    /\ LET exact == S.request = S.scope
           live == IF Defect = "startup-ignore-instance" THEN Peers \ {"instance"} ELSE Peers
           accept == exact /\ S.cell = "armed" /\ live \subseteq S.live /\ S.child = S.request.child
       IN S' = [S EXCEPT !.request = No,
                        !.accepted = IF accept THEN S.request ELSE @,
                        !.registry = IF accept THEN S.request ELSE @,
                        !.cell = IF accept THEN "accepted"
                                 ELSE IF exact /\ @ = "armed" THEN "canceled" ELSE @]

Commit ==
    /\ S.accepted # No /\ S.committed = No /\ "finalizer" \in S.live
    /\ S' = [S EXCEPT !.committed = S.accepted,
                     !.sidebar = IF S.mode = "editor" THEN S.accepted ELSE @]

OpenFor(scope) ==
    IF scope = S.scope /\ S.cell = "accepted" /\ S.committed = scope /\ "finalizer" \in S.live
    THEN [S EXCEPT !.cell = "ready"] ELSE S

NotifyFor(scope) ==
    IF /\ scope = S.scope /\ S.committed = scope /\ S.receipt = No /\ "finalizer" \in S.live
       /\ S.cell = "ready" \/ (Defect = "startup-notify-fenced" /\ S.cell = "canceled")
    THEN [S EXCEPT !.receipt = [scope |-> scope, result |-> "started"]] ELSE S

Open == /\ S.scope # No /\ S' = OpenFor(S.scope) /\ S' # S
Notify == /\ S.scope # No /\ S' = NotifyFor(S.scope) /\ S' # S

CompleteCanceled ==
    /\ S.scope # No /\ S.committed = S.scope /\ S.receipt = No /\ "finalizer" \in S.live
    /\ S.cell = "canceled"
    /\ S' = [S EXCEPT !.receipt = [scope |-> S.scope, result |-> "canceled"]]

StartCallback ==
    /\ S.called = No /\ "lease owner" \in S.live
    /\ S.cell = "ready" \/ (Defect = "startup-armed-callback" /\ S.cell = "armed")
    /\ S' = [S EXCEPT !.called = S.scope]

FenceStop ==
    /\ S.cell \in {"accepted", "ready"}
    /\ S' = [S EXCEPT !.cell = "canceled"]

Withdraw ==
    /\ S.cell = "canceled" \/ (S.scope # No /\ "finalizer" \notin S.live)
    /\ S.accepted = No \/ S.receipt # No \/ "finalizer" \notin S.live
    /\ S' = Empty(S.sequence, S.mode, S.request, S.notice)

Lose(peer) ==
    /\ peer \in S.live
    /\ CASE peer = "instance" -> TRUE
         [] peer = "finalizer" -> S.cell # "ready"
         [] OTHER -> S.accepted = No
    /\ LET lost == IF S.mode = "editorless" /\ peer \in {"instance", "finalizer"}
                    THEN {"instance", "finalizer"} ELSE {peer}
       IN S' = [S EXCEPT !.live = @ \ lost,
                        !.sidebar = IF "finalizer" \in lost THEN No ELSE @]

ChangeChild(child) ==
    /\ S.scope # No /\ S.child = S.scope.child /\ S.accepted = No
    /\ S' = [S EXCEPT !.child = child]

Recover ==
    /\ S.registry # No /\ S.adopted = No /\ S.child = S.scope.child /\ "lease owner" \in S.live
    /\ "instance" \notin S.live \/ "finalizer" \notin S.live
    /\ S.cell = "ready" \/ Defect = "startup-adopt-closed"
    /\ S' = [S EXCEPT !.adopted = S.scope]

QueueNotice(op) ==
    /\ S.sequence = 1 /\ S.scope # No /\ S.notice = No
    /\ S' = [S EXCEPT !.notice = [op |-> op, scope |-> S.scope]]

DeliverNotice ==
    /\ S.notice # No
    /\ LET scope == IF Defect = "startup-ignore-notice-scope" THEN S.scope ELSE S.notice.scope
           updated == CASE S.notice.op = "open" -> OpenFor(scope)
                        [] S.notice.op = "notify" -> NotifyFor(scope)
                        [] OTHER -> IF scope = S.scope /\ S.cell \in {"preparing", "armed"}
                                    THEN [S EXCEPT !.cell = "canceled"] ELSE S
       IN S' = [updated EXCEPT !.notice = No]

Next ==
    \/ Begin \/ Arm \/ Abort \/ QueueDecision \/ Decide \/ PrematureDisclosure
    \/ Commit \/ Open \/ Notify \/ CompleteCanceled \/ StartCallback \/ FenceStop \/ Withdraw
    \/ ChangeChild(<<0, 0>>) \/ ChangeChild(<<S.sequence, 2>>) \/ Recover \/ DeliverNotice
    \/ \E peer \in Peers: Lose(peer)
    \/ \E op \in Notices: QueueNotice(op)

RegistryAndSidebarRequireAcceptance ==
    /\ S.registry # No => S.registry = S.accepted
    /\ S.sidebar # No => S.sidebar = S.accepted /\ S.sidebar = S.committed

ReadyFollowsLocalCommit ==
    S.cell = "ready" =>
        /\ S.committed = S.scope
        /\ S.mode = "editor" => S.sidebar = S.scope

DecisionChecksExactPeers ==
    [][(Decide /\ S'.accepted # S.accepted) =>
        /\ S.request = S.scope /\ S.live = Peers /\ S.child = S.request.child
        /\ S.cell = "armed"]_S

CallbackFollowsLocalCommit ==
    [][StartCallback =>
        /\ S.cell = "ready" /\ S.committed = S.scope /\ S.accepted = S.scope
        /\ S.mode = "editor" => S.sidebar = S.scope]_S

ReceiptFollowsLocalCommit ==
    [][(S.receipt = No /\ S'.receipt # No) =>
        /\ S'.receipt.scope = S.committed
        /\ IF S'.receipt.result = "started" THEN S.cell = "ready" ELSE S.cell = "canceled"]_S

RecoveryRequiresReady ==
    [][Recover => S.cell = "ready" /\ S.committed = S.scope /\ S.accepted = S.scope]_S

StaleWorkIsInert ==
    [][(DeliverNotice /\ S.notice.scope # S.scope) => S' = [S EXCEPT !.notice = No]]_S

=============================================================================
