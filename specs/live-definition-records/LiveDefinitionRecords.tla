---------------------- MODULE LiveDefinitionRecords ----------------------
EXTENDS Naturals

(* The action map names planned code for #6554 and #6555. Existing code is listed where it supplies an input, a consumer or the storage comparison.
 * Action | Production owner
 * ------ | ----------------
 * Capture, Dispatch | Minga.LiveDefinition.Admission (lib/minga/live_definition/admission.ex) approves the exact operation. Minga.LiveDefinition.RecordStore (lib/minga/live_definition/record_store.ex) persists and marks the exact intent before host dispatch.
 * Commit, RejectStale, FailWrite | RecordStore alone compares and updates the kept head or the individual instance and writes the terminal receipt. Compare lib/minga/extension/storage.ex, whose rename alone cannot do the conditional transaction.
 * Retire, Replace | Admission owns closure, drain and replacement. RecordStore retires durable write authority through the same database used by Commit.
 * OwnerDies, FenceDead, Restart, Reauthorize | Admission monitors its owner and closes dispatch. RecordStore durably fences the old incarnation; Admission reopens only with new verified authority.
 * MarkUncertain, LookupPending, ObserveTerminal | RecordStore looks up the exact operation evidence. Admission reports it without installing source or reopening callbacks. Existing discovery and invocation consume Admission state through lib/minga_editor/command_findings_workflow.ex.
 * Admission!Next | DefinitionAdmission.tla maps the save, grant and executable lifecycle actions to the planned Admission and save coordinator and their existing inputs and consumers.
 *)

CONSTANTS Scenarios, Defect
VARIABLES scenario, r, a

Admission == INSTANCE DefinitionAdmission

Processes == {1, 2}
Instances == {1, 2}
OperationIds == {<<1, 1>>, <<2, 1>>, <<2, 2>>}
NoOperation == [phase |-> "empty"]
ClosedFence == <<0, 0, 0, 0, "none", <<"none", "none", 0>>>>
Terminal == {"committed", "conflict", "failed"}
Pending == {"intent", "dispatched"}
HeadKinds == {"keep", "restore", "disable"}

Source(definition) == [revision |-> definition, bytes |-> <<"source", definition>>, origin |-> "local-origin"]
Head(generation, definition, scope, enabled) ==
    [generation |-> generation, source |-> Source(definition), scope |-> scope, enabled |-> enabled]
Instance(revision, producer, schema, bytes) ==
    [revision |-> revision, producer |-> producer, schema |-> schema, bytes |-> bytes]
InitialInstance(i) == Instance(1, "A", 1, <<"original", i>>)
Schema(definition) == CASE definition = "A" -> 1 [] definition = "B" -> 2 [] definition = "C" -> 3
InstanceVersion(row) == <<row.revision, row.schema, row.producer>>
HeadVersion(head) == <<head.generation, head.source.revision>>

VM(definition) == [incarnation |-> 1, epoch |-> 1, grant |-> 1, active |-> definition, phase |-> "open"]
Authority(p, vm) == <<p, vm.incarnation, vm.grant, vm.epoch, vm.active, <<"local-origin", "declaration", p>>>>
InitialVM(p) == VM(CASE scenario = "kept-head-migration" -> IF p = 1 THEN "B" ELSE "C"
                     [] scenario = "migration" \/ (scenario = "head" /\ p = 2) -> "B"
                     [] OTHER -> "A")
InitialRecords ==
    [head |-> Head(1, IF scenario \in {"migration", "kept-head-migration"} THEN "B" ELSE "A", {1, 2}, TRUE),
     instances |-> [i \in Instances |-> InitialInstance(i)],
     vm |-> [p \in Processes |-> InitialVM(p)],
     fence |-> [p \in Processes |-> Authority(p, InitialVM(p))],
     ops |-> [id \in OperationIds |-> NoOperation]]

Init ==
    /\ scenario \in Scenarios
    /\ IF scenario \in Admission!Scenarios
       THEN /\ r = "unused"
            /\ Admission!Init
       ELSE /\ r = InitialRecords
            /\ a = "unused"

Owner(id) == id[1]
Open(p) == r.vm[p].phase = "open" /\ r.fence[p] = Authority(p, r.vm[p])
Present(id) == r.ops[id].phase # "empty"
InPhase(id, phases) == Present(id) /\ r.ops[id].phase \in phases

Choices(id) ==
    CASE scenario = "race" -> IF id[2] = 1 THEN {<<"write", 1>>} ELSE {}
      [] scenario = "migration" -> IF id[2] = 1 THEN {<<"upgrade", Owner(id)>>} ELSE {}
      [] scenario = "kept-head-migration" ->
           IF id = <<2, 1>> THEN {<<"keep", 0>>} ELSE {<<"upgrade", 1>>}
      [] scenario = "head" ->
           CASE id = <<1, 1>> -> {<<"keep", 0>>}
             [] id = <<2, 1>> -> {<<"keep", 0>>, <<"disable", 0>>}
             [] OTHER -> IF InPhase(<<2, 1>>, {"committed"}) /\ r.head.source.revision = "B"
                         THEN {<<"restore", 0>>} ELSE {}

NewPayload(id, kind, target) ==
    LET p == Owner(id)
        chosen == IF kind = "restore" THEN "A" ELSE r.vm[p].active
    IN CASE kind = "disable" -> [r.head EXCEPT !.generation = @ + 1, !.enabled = FALSE]
         [] kind \in HeadKinds -> Head(r.head.generation + 1, chosen, IF chosen = "A" THEN {1, 2} ELSE {2}, TRUE)
         [] OTHER -> Instance(r.instances[target].revision + 1, chosen,
                               Schema(chosen),
                               <<"candidate", id, chosen>>)

CanPrepare(kind, target, p) ==
    IF kind \in HeadKinds THEN TRUE
    ELSE /\ r.head.enabled /\ p \in r.head.scope
         /\ r.vm[p].active = r.head.source.revision
         /\ IF kind = "write"
            THEN r.vm[p].active = r.instances[target].producer
            ELSE r.instances[target].schema < Schema(r.vm[p].active)

Capture(id, kind, target) ==
    LET p == Owner(id) IN
    /\ <<kind, target>> \in Choices(id)
    /\ ~Present(id)
    /\ Open(p)
    /\ CanPrepare(kind, target, p)
    /\ r' = [r EXCEPT !.ops[id] =
              [kind |-> kind, target |-> target, expectedHead |-> HeadVersion(r.head),
               expectedRecord |-> IF kind \in HeadKinds THEN <<0, 0, "none">> ELSE InstanceVersion(r.instances[target]),
               authority |-> Authority(p, r.vm[p]), payload |-> NewPayload(id, kind, target),
               phase |-> "intent", report |-> "waiting", absent |-> FALSE]]

CurrentRecord(id) ==
    LET op == r.ops[id] IN
    IF op.kind \in HeadKinds THEN TRUE
    ELSE InstanceVersion(r.instances[op.target]) = op.expectedRecord

CurrentAuthority(id) == r.ops[id].authority = r.fence[Owner(id)]
CurrentHead(id) == r.ops[id].expectedHead = HeadVersion(r.head)
ExactExpectation(id) == CurrentRecord(id) /\ CurrentHead(id) /\ CurrentAuthority(id)

Dispatch(id) ==
    /\ InPhase(id, {"intent"})
    /\ Open(Owner(id)) /\ CurrentAuthority(id)
    /\ CurrentHead(id)
    /\ r' = [r EXCEPT !.ops[id].phase = "dispatched"]

CanCommit(id) ==
    /\ CurrentAuthority(id)
    /\ (CurrentRecord(id) \/ Defect = "ignore-record-version")
    /\ (CurrentHead(id) \/ (Defect = "ignore-head-generation" /\ r.ops[id].expectedHead[2] = r.head.source.revision))

Compatible(id) == r.ops[id].kind # "upgrade" \/ r.ops[id].target = 1

Commit(id) ==
    /\ InPhase(id, {"dispatched"})
    /\ CanCommit(id)
    /\ Compatible(id)
    /\ LET op == r.ops[id]
           settled == [r EXCEPT !.ops[id].phase = "committed"]
       IN r' = IF op.kind \in HeadKinds
               THEN [settled EXCEPT !.head = op.payload]
               ELSE [settled EXCEPT !.instances[op.target] = op.payload]

RejectStale(id) ==
    /\ InPhase(id, Pending)
    /\ ~CanCommit(id)
    /\ r' = [r EXCEPT !.ops[id].phase = "conflict"]

FailWrite(id) ==
    /\ InPhase(id, {"dispatched"})
    /\ CanCommit(id)
    /\ (~Compatible(id) \/ scenario = "race")
    /\ r' = [r EXCEPT !.ops[id].phase = "failed"]

Retire(p) ==
    /\ scenario = "migration" /\ p = 1
    /\ Open(p) /\ r.vm[p].active = "B"
    /\ r' = [r EXCEPT !.vm[p].phase = "retired", !.fence[p] = ClosedFence]

Replace(p) ==
    /\ r.vm[p].phase = "retired"
    /\ LET next == [r.vm[p] EXCEPT !.active = "C", !.phase = "open", !.epoch = @ + 1]
       IN r' = [r EXCEPT !.vm[p] = next, !.fence[p] = Authority(p, next)]

OwnerDies(p) ==
    /\ p = 1 /\ scenario \in {"race", "migration"}
    /\ Open(p)
    /\ r.vm[p].incarnation = 1
    /\ r' = [r EXCEPT !.vm[p].phase = "dead"]

FenceDead(p) ==
    /\ r.vm[p].phase = "dead"
    /\ r.fence[p] # ClosedFence
    /\ r' = [r EXCEPT !.fence[p] = ClosedFence,
               !.ops = [id \in OperationIds |->
                   IF Owner(id) = p /\ InPhase(id, Pending)
                   THEN [r.ops[id] EXCEPT !.phase = "failed"] ELSE r.ops[id]]]

Restart(p) ==
    /\ r.vm[p].phase = "dead"
    /\ r.fence[p] = ClosedFence
    /\ r' = [r EXCEPT !.vm[p] = [incarnation |-> 2, epoch |-> 0, grant |-> 0,
                                 active |-> "none", phase |-> "closed"]]

Reauthorize(p) ==
    /\ r.vm[p].phase = "closed" /\ r.head.enabled /\ p \in r.head.scope
    /\ LET next == [r.vm[p] EXCEPT !.phase = "open", !.active = r.head.source.revision, !.grant = 2, !.epoch = 1]
       IN r' = [r EXCEPT !.vm[p] = next, !.fence[p] = Authority(p, next)]

MarkUncertain(id) ==
    /\ Present(id)
    /\ r.ops[id].report = "waiting"
    /\ (r.ops[id].phase # "intent" \/ r.vm[Owner(id)].phase = "dead")
    /\ r' = [r EXCEPT !.ops[id].report = "uncertain"]

LookupPending(id) ==
    /\ InPhase(id, Pending)
    /\ r.ops[id].report = "uncertain" /\ ~r.ops[id].absent
    /\ r' = [r EXCEPT !.ops[id].absent = TRUE]

ObserveTerminal(id) ==
    /\ InPhase(id, Terminal)
    /\ r.ops[id].report \in {"waiting", "uncertain"}
    /\ r' = [r EXCEPT !.ops[id].report = r.ops[id].phase]

RecordsNext ==
    \/ \E id \in OperationIds:
          \/ \E choice \in Choices(id): Capture(id, choice[1], choice[2])
          \/ Dispatch(id) \/ Commit(id) \/ RejectStale(id) \/ FailWrite(id)
          \/ MarkUncertain(id) \/ LookupPending(id) \/ ObserveTerminal(id)
    \/ \E p \in Processes: Retire(p) \/ Replace(p) \/ OwnerDies(p) \/ FenceDead(p) \/ Restart(p) \/ Reauthorize(p)

Next ==
    /\ UNCHANGED scenario
    /\ IF scenario \in Admission!Scenarios
       THEN Admission!Next /\ UNCHANGED r
       ELSE RecordsNext /\ UNCHANGED a

vars == <<scenario, r, a>>
Spec == Init /\ [][Next]_vars

ReportedFromReceipt ==
    scenario \in Admission!Scenarios \/
    \A id \in OperationIds:
        Present(id) /\ r.ops[id].report \in Terminal => r.ops[id].report = r.ops[id].phase

ReceiptMatchesCurrentData ==
    scenario \in Admission!Scenarios \/
    \A id \in OperationIds:
        InPhase(id, {"committed"}) =>
        LET op == r.ops[id] IN
           IF op.kind \in HeadKinds
           THEN \/ r.head.generation > op.payload.generation
                \/ r.head = op.payload
           ELSE LET row == r.instances[op.target] IN
                    \/ row.revision > op.payload.revision
                    \/ row = op.payload

IncompatibleDataStaysExact ==
    scenario # "migration" \/ r.instances[2] = InitialInstance(2)

NewCommit(id) == ~InPhase(id, {"committed"}) /\ InPhase(id, {"committed"})'

CommitHasExpectedIdentitiesStep ==
    scenario \in Admission!Scenarios \/
    \A id \in OperationIds: NewCommit(id) => InPhase(id, {"dispatched"}) /\ ExactExpectation(id)

CommitHasExpectedIdentities == [][CommitHasExpectedIdentitiesStep]_vars

ReceiptsAndIntentsStayExactStep ==
    scenario \in Admission!Scenarios \/
    \A id \in OperationIds:
        Present(id) =>
            /\ Present(id)'
            /\ LET op == r.ops[id] IN
               /\ r'.ops[id] = [op EXCEPT !.phase = r'.ops[id].phase,
                                !.report = r'.ops[id].report, !.absent = r'.ops[id].absent]
               /\ (op.phase \in Terminal => r'.ops[id].phase = op.phase)
               /\ (op.report \in Terminal => r'.ops[id].report = op.report)
               /\ (op.phase = "dispatched" => r'.ops[id].phase # "intent")
               /\ (op.report = "uncertain" /\ r'.ops[id].phase \in Pending => r'.ops[id].report = "uncertain")

ReceiptsAndIntentsStayExact == [][ReceiptsAndIntentsStayExactStep]_vars

ChangesRequireExactCommitStep ==
    scenario \in Admission!Scenarios \/
    /\ (r'.head # r.head =>
            /\ r'.head.generation = r.head.generation + 1
            /\ \E id \in OperationIds: NewCommit(id) /\ r.ops[id].kind \in HeadKinds /\ r'.head = r.ops[id].payload)
    /\ \A i \in Instances:
        r'.instances[i] # r.instances[i] =>
            /\ r'.instances[i].revision = r.instances[i].revision + 1
            /\ \E id \in OperationIds:
                 /\ NewCommit(id) /\ r.ops[id].kind \notin HeadKinds /\ r.ops[id].target = i
                 /\ r'.instances[i] = r.ops[id].payload
    /\ ((\E id \in OperationIds: NewCommit(id)) => UNCHANGED r.vm)

ChangesRequireExactCommit == [][ChangesRequireExactCommitStep]_vars

DispatchRequiresLiveCurrentAuthorityStep ==
    scenario \in Admission!Scenarios \/
    \A id \in OperationIds:
        InPhase(id, {"intent"}) /\ InPhase(id, {"dispatched"})' =>
            Open(Owner(id)) /\ CurrentAuthority(id) /\ CurrentHead(id)

DispatchRequiresLiveCurrentAuthority == [][DispatchRequiresLiveCurrentAuthorityStep]_vars

ReceiptObservationStaysPassiveStep ==
    scenario \in Admission!Scenarios \/
    \A id \in OperationIds:
        Present(id) /\ r.ops[id].report \notin Terminal /\ r'.ops[id].report \in Terminal =>
            UNCHANGED <<r.head, r.instances, r.fence, r.vm>>

ReceiptObservationStaysPassive == [][ReceiptObservationStaysPassiveStep]_vars

OtherUpgradeCanProceed ==
    scenario # "migration" \/
    LET id == <<1, 1>> IN
        /\ (~Present(id) /\ Open(1) /\ CanPrepare("upgrade", 1, 1) => ENABLED Capture(id, "upgrade", 1))
        /\ (InPhase(id, {"intent"}) /\ Open(1) /\ CurrentAuthority(id) /\ CurrentHead(id) => ENABLED Dispatch(id))
        /\ (InPhase(id, {"dispatched"}) /\ ExactExpectation(id) => ENABLED Commit(id))

CompatibleWorkEnabled ==
    LET id == <<1, 1>> IN
        \/ ENABLED Capture(id, "upgrade", 1)
        \/ ENABLED Dispatch(id)
        \/ ENABLED Commit(id)

IncompatibleFailureStaysLocalStep ==
    scenario # "migration" \/
    LET failed == <<2, 1>> IN
        InPhase(failed, {"dispatched"}) /\ InPhase(failed, {"failed"})' =>
            /\ UNCHANGED <<r.head, r.instances, r.fence, r.vm, r.ops[<<1, 1>>]>>
            /\ (CompatibleWorkEnabled => CompatibleWorkEnabled')

IncompatibleFailureStaysLocal == [][IncompatibleFailureStaysLocalStep]_vars

PublishRequiresValidation == [][scenario \notin Admission!Scenarios \/ Admission!PublishRequiresValidation]_vars

AdmissionSafe == scenario \notin Admission!Scenarios \/ Admission!Safe
AdmissionTransitionsSafe == [][scenario \notin Admission!Scenarios \/ Admission!TransitionsSafe]_vars
=============================================================================
