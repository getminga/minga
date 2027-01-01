----------------------- MODULE DefinitionAdmission -----------------------
EXTENDS Naturals

(* Action | Production owner
 * ------ | ----------------
 * EditOffer, Try, RefuseTry, Supersede, Revoke, FinishPreparation | Minga.LiveDefinition.Admission (lib/minga/live_definition/admission.ex) binds the inspected bytes and live grant, consumes Try, and checks preparation evidence. lib/minga/extension/isolated_compiler.ex supplies the disposable compiler.
 * BeginGroup, SaveMember, ChangeMember, Disconnect, CompleteGroup, AbortGroup | Planned Minga.LiveDefinition.SaveCoordinator (lib/minga/live_definition/save_coordinator.ex) owns explicit completion and exact member receipts. lib/minga/extension/source_snapshot.ex verifies and freezes the members.
 * AdmitCallback, CloseForInstall, DrainDeadline, FinishCallback, DeliverCallback | Admission mediates entry, tracks termination, and retires the dispatch epoch. lib/minga_editor/command_findings_workflow.ex consumes eligible results, and lib/minga_editor/quickfix_workflow.ex owns navigation.
 * StartInstall, LoadCandidate, ValidateCandidate, InstallerDown, Publish, RefuseInstall, LoadPredecessor, VerifyRestoration | Admission owns the monitored installer, validation, complete verified restoration, and publication. lib/minga/extension/artifact_admission.ex retains ordinary extension inventory checks at the shared namespace boundary.
 * Die, LoadRecoveryPredecessor, Recover | Admission aborts collecting groups, reconciles the surviving installer, and verifies the independently retained acceptance and loaded artifact before reopening.
 * QueuePolicy, ConsumePolicy, RejectPolicy, RetirePolicy, SettlePolicy | Admission consumes once at host admission. lib/minga_agent/session.ex and lib/minga_agent/session/{turn_execution,children,job_ledger}.ex start and settle the exact existing operation.
 *)

CONSTANT Defect
VARIABLES scenario, a

Scenarios == {"try", "group", "install", "policy"}
Members == {1, 2}
None == "none"
InstallIdentity(snapshot, preparation, installation, grant, epoch) ==
    [snapshot |-> snapshot, preparation |-> preparation, installation |-> installation, grant |-> grant, epoch |-> epoch]
NoInstall == InstallIdentity(None, 0, 0, 0, 0)
Validation(result, install) == [result |-> result, install |-> install]
NoValidation == Validation("missing", NoInstall)
Initial ==
    [saved |-> IF scenario = "install" THEN "B" ELSE "A", offer |-> IF scenario = "try" THEN "A" ELSE None,
     grant |-> IF scenario = "try" THEN 0 ELSE 1,
     group |-> None, receipts |-> {}, members |-> [i \in Members |-> "A"], disconnected |-> FALSE,
     attempt |-> IF scenario = "install" THEN "B" ELSE None,
     stage |-> IF scenario = "install" THEN "preparing" ELSE "idle",
     accepted |-> IF scenario = "try" THEN None ELSE "A", loaded |-> IF scenario = "try" THEN None ELSE "A",
     epoch |-> 1, open |-> scenario # "try", callback |-> "idle", callbackEpoch |-> 0,
     phase |-> "live", installer |-> FALSE, collision |-> FALSE, install |-> NoInstall, validation |-> NoValidation,
     policy |-> "idle", policyToken |-> <<None, 0, 0, "task", "assessed-change", "selected-operation">>]

Init ==
    \/ a = Initial
    \/ scenario = "install" /\ a = [Initial EXCEPT !.collision = TRUE]
Live == a.phase = "live"
CurrentAttempt == a.attempt = a.saved /\ a.grant = 1
AllReceiptsMatch == a.receipts = Members /\ a.members = [i \in Members |-> IF i = 1 THEN "B" ELSE "A"]

EditOffer ==
    /\ scenario = "try" /\ a.saved = "A" /\ a.offer = "A"
    /\ a' = [a EXCEPT !.saved = "B"]

Try ==
    /\ scenario = "try" /\ a.offer # None /\ a.offer = a.saved
    /\ a' = [a EXCEPT !.offer = None, !.grant = 1, !.attempt = a.saved, !.stage = "preparing"]

RefuseTry ==
    /\ scenario = "try" /\ a.offer # None
    /\ a' = [a EXCEPT !.offer = None]

Supersede ==
    /\ scenario = "install" /\ a.phase \notin {"dead", "recovered"} /\ a.saved = "B"
    /\ a.stage \in {"preparing", "prepared", "installing"}
    /\ a' = [a EXCEPT !.saved = "C"]

Revoke ==
    /\ a.phase # "dead" /\ a.grant = 1
    /\ a' = [a EXCEPT !.grant = 0, !.open = FALSE]

FinishPreparation ==
    /\ Live /\ a.stage = "preparing"
    /\ a' = [a EXCEPT !.stage = IF CurrentAttempt THEN "prepared" ELSE "discarded"]

BeginGroup ==
    /\ scenario = "group" /\ Live /\ a.group = None
    /\ a' = [a EXCEPT !.group = "collecting"]

SaveMember(i) ==
    /\ a.group = "collecting" /\ i \notin a.receipts
    /\ a' = [a EXCEPT !.receipts = @ \cup {i}, !.members[i] = IF i = 1 THEN "B" ELSE "A"]

ChangeMember ==
    /\ a.group = "collecting" /\ 1 \in a.receipts /\ a.members[1] = "B"
    /\ a' = [a EXCEPT !.members[1] = "C"]

Disconnect ==
    /\ a.group = "collecting" /\ ~a.disconnected
    /\ a' = [a EXCEPT !.disconnected = TRUE]

CompleteGroup ==
    /\ a.group = "collecting" /\ AllReceiptsMatch
    /\ a' = [a EXCEPT !.group = "complete", !.saved = "B",
               !.attempt = IF a.grant = 1 THEN "B" ELSE None,
               !.stage = IF a.grant = 1 THEN "preparing" ELSE "idle"]

AbortGroup ==
    /\ a.group = "collecting"
    /\ a' = [a EXCEPT !.group = "aborted"]

AdmitCallback ==
    /\ scenario = "install" /\ a.open /\ a.callback = "idle"
    /\ a' = [a EXCEPT !.callback = "running", !.callbackEpoch = a.epoch]

CloseForInstall ==
    /\ scenario = "install" /\ Live
    /\ a.open /\ a.stage = "prepared" /\ CurrentAttempt
    /\ a' = [a EXCEPT !.open = FALSE, !.phase = "closing"]

DrainDeadline ==
    /\ a.phase = "closing" /\ a.callback = "running"
    /\ a' = [a EXCEPT !.phase = "refused", !.stage = "discarded"]

FinishCallback ==
    /\ a.callback = "running"
    /\ a' = [a EXCEPT !.callback = "ended"]

DeliverCallback ==
    /\ a.callback = "ended"
    /\ a' = [a EXCEPT !.callback = IF a.open /\ a.callbackEpoch = a.epoch THEN "delivered" ELSE "dropped"]

\* The installation case has one preparation and one installer slot. Both identities are separate from the snapshot and grant.
ExpectedInstall == InstallIdentity(a.attempt, 1, 1, a.grant, a.epoch)

StartInstall ==
    /\ a.phase = "closing" /\ a.callback # "running" /\ CurrentAttempt /\ ~a.collision
    /\ a' = [a EXCEPT !.phase = "installing", !.stage = "installing", !.installer = TRUE, !.install = ExpectedInstall]

LoadCandidate ==
    /\ a.installer /\ a.loaded # a.attempt
    /\ a' = [a EXCEPT !.loaded = a.attempt]

CanValidate ==
    /\ a.phase = "installing" /\ a.installer /\ ~a.open
    /\ CurrentAttempt /\ a.loaded = a.attempt /\ a.install = ExpectedInstall
    /\ a.validation = NoValidation

ValidateCandidate(result) ==
    /\ CanValidate
    /\ a' = [a EXCEPT !.validation = Validation(result, a.install)]

HasCurrentValidation ==
    /\ a.install = ExpectedInstall
    /\ a.validation = Validation("passed", a.install)

InstallerDown ==
    /\ a.installer
    /\ a' = [a EXCEPT !.installer = FALSE]

Publish ==
    /\ a.phase = "installing" /\ ~a.installer /\ a.loaded = a.attempt /\ CurrentAttempt
    /\ (HasCurrentValidation \/ Defect = "ignore-install-validation")
    /\ a' = [a EXCEPT !.phase = "published", !.stage = "accepted", !.accepted = a.attempt, !.open = TRUE, !.epoch = @ + 1]

RefuseInstall ==
    /\ a.phase \in {"closing", "installing"} /\ ~a.installer
    /\ a' = [a EXCEPT !.phase = "restoring", !.stage = IF a.collision THEN "name-conflict" ELSE "discarded"]

LoadPredecessor ==
    /\ a.phase = "restoring" /\ ~a.installer /\ a.loaded # a.accepted /\ a.callback # "running"
    /\ a' = [a EXCEPT !.phase = "verifying", !.loaded = a.accepted]

VerifyRestoration(verified) ==
    /\ a.phase \in {"restoring", "verifying", "refused"}
    /\ (verified => a.loaded = a.accepted)
    /\ a' = [a EXCEPT !.phase = "restored", !.open = verified /\ a.accepted # None /\ a.grant = 1,
               !.epoch = @ + 1]

Die ==
    /\ (scenario = "install" /\ a.phase \notin {"dead", "recovering", "recovered"}) \/ a.group = "collecting"
    /\ a' = [a EXCEPT !.phase = "dead", !.open = FALSE,
               !.group = IF a.group = "collecting" THEN "aborted" ELSE @]

LoadRecoveryPredecessor ==
    /\ a.phase = "dead" /\ ~a.installer /\ a.loaded # a.accepted /\ a.callback # "running"
    /\ a' = [a EXCEPT !.phase = "recovering", !.loaded = a.accepted]

Recover(verified) ==
    /\ a.phase \in {"dead", "recovering"} /\ ~a.installer
    /\ (verified => a.loaded = a.accepted)
    /\ a' = [a EXCEPT !.phase = "recovered", !.open = verified /\ a.accepted # None /\ a.grant = 1,
               !.epoch = @ + 1]

PolicyAuthority == <<a.accepted, a.grant, a.epoch, "task", "assessed-change", "selected-operation">>
PolicyPermitted == a.open /\ a.grant = 1 /\ a.policyToken = PolicyAuthority

QueuePolicy ==
    /\ scenario = "policy" /\ a.open /\ a.policy = "idle"
    /\ a' = [a EXCEPT !.policy = "queued", !.policyToken = PolicyAuthority]

ConsumePolicy ==
    /\ a.policy = "queued" /\ PolicyPermitted
    /\ a' = [a EXCEPT !.policy = "admitted"]

RejectPolicy ==
    /\ a.policy = "queued" /\ ~PolicyPermitted
    /\ a' = [a EXCEPT !.policy = "refused"]

RetirePolicy ==
    /\ scenario = "policy" /\ a.open
    /\ a' = [a EXCEPT !.open = FALSE, !.epoch = @ + 1]

SettlePolicy ==
    /\ a.policy = "admitted"
    /\ a' = [a EXCEPT !.policy = "settled"]

Next ==
    \/ EditOffer \/ Try \/ RefuseTry \/ Supersede \/ Revoke \/ FinishPreparation
    \/ BeginGroup \/ (\E i \in Members: SaveMember(i)) \/ ChangeMember \/ Disconnect \/ CompleteGroup \/ AbortGroup
    \/ AdmitCallback \/ CloseForInstall \/ DrainDeadline \/ FinishCallback \/ DeliverCallback
    \/ StartInstall \/ LoadCandidate \/ (\E result \in {"passed", "failed"}: ValidateCandidate(result))
    \/ InstallerDown \/ Publish \/ RefuseInstall
    \/ LoadPredecessor \/ (\E verified \in BOOLEAN: VerifyRestoration(verified))
    \/ Die \/ LoadRecoveryPredecessor \/ (\E verified \in BOOLEAN: Recover(verified))
    \/ QueuePolicy \/ ConsumePolicy \/ RejectPolicy \/ RetirePolicy \/ SettlePolicy

Safe ==
    /\ a.open => (a.grant = 1 /\ a.accepted # None /\ a.loaded = a.accepted /\ ~a.installer /\ a.phase # "dead")
    /\ a.installer => a.callback # "running" /\ ~a.collision
    /\ a.phase \in {"installing", "restoring", "verifying", "dead", "recovering"} => ~a.open
    /\ scenario = "group" /\ a.group # "complete" => a.attempt = None
    /\ scenario = "try" /\ a.offer # None => a.stage = "idle" /\ a.grant = 0

PublishRequiresValidation == a.accepted' # a.accepted => HasCurrentValidation

TransitionsSafe ==
    /\ a.stage' = "preparing" /\ a.stage # "preparing" =>
        /\ a.grant' = 1 /\ a.attempt' = a.saved'
        /\ IF scenario = "group" THEN a.group = "collecting" /\ AllReceiptsMatch
           ELSE scenario = "try" /\ a.offer = a.saved
    /\ a.stage' = "prepared" /\ a.stage # "prepared" => CurrentAttempt
    /\ a.accepted' # a.accepted =>
        /\ a.phase = "installing" /\ CurrentAttempt /\ a.loaded = a.attempt /\ ~a.installer
    /\ a.validation' # a.validation => CanValidate /\ a'.validation.install = a.install
    /\ a.loaded' # a.loaded /\ a.loaded' # a.accepted =>
        a.installer /\ ~a.open /\ a.callback # "running"
    /\ a.open' /\ ~a.open /\ a.phase \in {"restoring", "verifying", "refused", "dead", "recovering"} =>
        /\ a.loaded = a.accepted /\ a.grant = 1 /\ ~a.installer
        /\ a.epoch' = a.epoch + 1
    /\ a.callback' = "delivered" /\ a.callback # "delivered" => a.open /\ a.callbackEpoch = a.epoch
    /\ a.policy' = "queued" /\ a.policy # "queued" =>
        /\ a.policy = "idle" /\ a.open /\ a.policyToken' = PolicyAuthority
        /\ UNCHANGED <<a.open, a.epoch, a.grant>>
    /\ a.policy' = "admitted" /\ a.policy # "admitted" => a.policy = "queued" /\ PolicyPermitted
    /\ a.policy \in {"admitted", "settled"} => a.policy' \in {"admitted", "settled"}
    /\ a.policy = "settled" => a.policy' = "settled"
    /\ a.policy = "admitted" /\ a.policy' = "settled" => UNCHANGED <<a.open, a.epoch, a.grant, a.policyToken>>
=============================================================================
