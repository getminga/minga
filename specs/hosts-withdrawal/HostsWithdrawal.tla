---------------------------- MODULE HostsWithdrawal ----------------------------
EXTENDS Naturals, Sequences

(* v148 reservation for #6446. The snapshot-drawer-filter, surface-revisions,
 * modal-fsm and frame-protocol models own their respective wider contracts.
 * Here two Hosts rows can trade positions, and one held input spans Editor
 * changes, publication, or transport retirement. Issued identities and
 * receipt history are model evidence, not a proposed grant format, wire
 * field, or requirement to store old offers in production.
 *
 * Action             | Current anchors and #6446 cutover boundary
 * -------------------+-------------------------------------------------------
 * Reorder            | HostsDrawerWorkflow.receive_result / refresh_if_shown -> HostsDrawer.refresh and GroupedDrawer.assign_wire_ids.
 * AutomaticStart,   | ConnectionManager publishes retry start and completion; HostsDrawer refreshes the rows without retiring the still-visible grant or its eligible withdrawals.
 * AutomaticComplete  |
 * ChangeHost         | ConnectionManager publishes a changed grant or status; HostsDrawerWorkflow receives the new inventory and HostsDrawer rebuilds shown rows and actions.
 * ChangeScope        | HostsDrawerWorkflow.refresh / set_filter / set_query / clear_filter; explicitly retire receipts rather than taking the automatic projection path.
 * Show, SetInput     | Traditional.State and Traditional.Drawers own open/close/displace/restore and focus; GuiActionHandler.Admission preserves modal priority.
 * Emit               | UI.Builder and StructuredListBuilder.build_hosts call HostsDrawer.wire_action/3; StructuredListEncoder projects the result. #6446 uses the registered snapshot slot, not the existing surface-3 cascade.
 * Commit             | Shared Chrome::stage and chrome::drawers stage the list before publication; macOS drawer FFI and CommandDispatcher, and the GTK app, present the committed list only.
 * CaptureReceipt,    | Swift StructuredListView row controls and GTK StructuredListDrawer row controls echo the committed coordinates through their ordinary sinks. Injected variants are boundary checks, not client behavior.
 * CaptureOther       |
 * Deliver            | GuiActionHandler.dispatch / Admission -> shown Hosts descriptor -> HostsDrawerWorkflow.click and HostsDrawer.withdrawal/4 -> ConnectionManager.disconnect and handle_cast({:disconnect, row}, ...). A successful effect abstracts exact grant admission and retirement, not the scheduling of the manager mailbox.
 * Reset              | Manager.OutputHandler issues an in-place reset_probe; Swift CommandDispatcher.resetProbe and GTK apply_reset_probe_state retire frame identity, not the transport/presentation.
 * Reconnect          | Frontend.Manager actual connection replacement; Swift CommandDispatcher.replaceConnection and GTK connection teardown retire the old committed presentation and input transport.
 *)

CONSTANTS MaxSteps, Scenarios, Defect
VARIABLES ed, frame, screen, issued, pending, effect, checks, step, scenario
vars == <<ed, frame, screen, issued, pending, effect, checks, step, scenario>>

Hosts == {"A", "B"}
Verbs == {"cancel", "disconnect"}
Modes == {"visible", "disabled", "filtered", "removed"}
Occupants == {"hosts", "other", "install", "closed"}
Plain == 137
Payload == 138
Slot == 8
Installer == 3
NoAction == <<0, 0>>
NoGrant == [host |-> "none", revision |-> 0]
NoEffect == [kind |-> "none", grant |-> NoGrant]
Passed == [admission |-> TRUE, target |-> TRUE, availability |-> TRUE]

Host(name, verb) == [grant |-> [host |-> name, revision |-> 1], verb |-> verb,
                     eligible |-> {verb} \cap Verbs, mode |-> "visible", eligibility |-> 1]
InitialEditor(verb, occupant) ==
    [hosts |-> [name \in Hosts |-> Host(name, verb)], first |-> "A",
     occupant |-> occupant, modal |-> FALSE, focused |-> TRUE,
     offer |-> 1, filter |-> 101, scope |-> 1, presentation |-> 2,
     transport |-> 1, delta |-> 1]

Row(s, host) == IF s.first = host THEN 2 ELSE 4
ShownHost(s, host) == s.hosts[host].mode \in {"visible", "disabled"}
Eligible(s, host, verb) == s.hosts[host].mode = "visible" /\ verb \in s.hosts[host].eligible
Surface(s) == IF s.occupant = "install" THEN Installer ELSE Slot
Message(kind, surface, opcode, action, offer, row, transport) ==
    [kind |-> kind, surface |-> surface, opcode |-> opcode, action |-> action,
     offer |-> offer, row |-> row, transport |-> transport]
NoMessage == Message("none", 0, 0, NoAction, 0, 0, 0)

(* These distinct TLC values are compared for equality only. No reader parses
 * an action to learn the offer, row, grant, verb or any other authority. *)
IssuedAction(offer, row) == <<offer, row>>
Receipt(s, host) ==
    LET row == Row(s, host) IN
    [msg |-> Message("receipt", Slot, Plain, IssuedAction(s.offer, row), s.offer, row, s.transport),
     grant |-> s.hosts[host].grant, verb |-> s.hosts[host].verb,
     eligibility |-> s.hosts[host].eligibility, presentation |-> s.presentation, scope |-> s.scope]
Receipts(s) == IF s.occupant = "hosts" /\ ~s.modal
               THEN {Receipt(s, h) : h \in {host \in Hosts : Eligible(s, host, s.hosts[host].verb)}} ELSE {}
Projection(s) == [view |-> s, receipts |-> Receipts(s)]
NoFrame == Projection(InitialEditor("cancel", "closed"))

Initial(verb, occupant) ==
    /\ ed = InitialEditor(verb, occupant)
    /\ screen = Projection(ed) /\ issued = screen.receipts /\ frame = NoFrame
    /\ pending = NoMessage /\ effect = NoEffect /\ checks = Passed /\ step = 0

Rotate(s) == [s EXCEPT !.offer = @ + 1]
EditorChange(s) ==
    /\ ed' = s
    /\ UNCHANGED <<frame, screen, issued, pending, effect, checks>>

Swap(s) == Rotate([s EXCEPT !.first = IF @ = "A" THEN "B" ELSE "A"])

Reorder ==
    /\ ed.occupant = "hosts"
    /\ EditorChange(Swap(ed))

(* Only these two automatic transitions preserve an already eligible
 * withdrawal when A's advertised button changes under the same grant. The
 * new projection issues only its current button. ChangeHost below models
 * revocation, not a retry that retains the original withdrawal. *)
RetryTransition(from, to) ==
    /\ ed.occupant = "hosts" /\ Eligible(ed, "A", from) /\ ed.hosts["A"].verb = from
    /\ EditorChange(Swap([ed EXCEPT !.hosts["A"].verb = to, !.hosts["A"].eligible = Verbs]))

AutomaticStart == RetryTransition("disconnect", "cancel")
AutomaticComplete == RetryTransition("cancel", "disconnect")

ChangeHost(host, change) ==
    LET old == ed.hosts[host]
        next == CASE change = "replacement" -> [old EXCEPT !.grant.revision = @ + 1]
                   [] change \in Modes -> [old EXCEPT !.mode = change, !.eligibility = @ + 1]
                   [] OTHER -> [old EXCEPT !.verb = change, !.eligibility = @ + 1,
                                           !.eligible = {change} \cap Verbs]
    IN /\ ed.occupant = "hosts"
       /\ change # old.mode /\ change # old.verb
       /\ EditorChange(Rotate([ed EXCEPT !.hosts[host] = next]))

(* A real filter edit or an explicit Refresh retires the old withdrawal
 * scope, even if the same rows return. Ordinary row movement does not. *)
NewScope(s) == Rotate([s EXCEPT !.scope = @ + 1])
ChangeScope(mode) ==
    /\ ed.occupant = "hosts"
    /\ EditorChange(NewScope([ed EXCEPT !.hosts["A"].mode = mode]))

Show(occupant) ==
    /\ ed.occupant # occupant
    /\ EditorChange(Rotate([ed EXCEPT !.occupant = occupant, !.presentation = @ + 1,
                                      !.focused = TRUE, !.filter = @ + 1]))

SetInput(focused, modal) ==
    /\ <<focused, modal>> # <<ed.focused, ed.modal>>
    /\ EditorChange([ed EXCEPT !.focused = focused, !.modal = modal, !.filter = @ + 1])

Emit ==
    /\ frame = NoFrame
    /\ frame' = Projection(ed)
    /\ UNCHANGED <<ed, screen, issued, pending, effect, checks>>

Commit ==
    /\ frame # NoFrame
    /\ screen' = frame /\ issued' = issued \cup frame.receipts /\ frame' = NoFrame
    /\ UNCHANGED <<ed, pending, effect, checks>>

Reset ==
    /\ ed' = [ed EXCEPT !.delta = @ + 1]
    /\ frame' = NoFrame
    /\ UNCHANGED <<screen, issued, pending, effect, checks>>

Reconnect ==
    \* Even a matching presentation number on the next transport is unrelated.
    /\ ed' = Rotate([ed EXCEPT !.transport = @ + 1, !.presentation = 1,
                              !.occupant = "closed", !.filter = @ + 1])
    /\ frame' = NoFrame /\ screen' = NoFrame
    /\ UNCHANGED <<issued, pending, effect, checks>>

Capture(msg) ==
    /\ pending = NoMessage /\ pending' = msg
    /\ UNCHANGED <<ed, frame, screen, issued, effect, checks>>

CaptureReceipt(host) ==
    \E r \in screen.receipts : r.grant.host = host /\ Capture(r.msg)

CaptureOther(kind, host) ==
    LET s == screen.view
        filter == kind \in {"set_query", "finish_filter", "clear_filter"}
        row == IF filter \/ kind = "close" THEN 0 ELSE Row(s, host)
    IN Capture(Message(kind, Surface(s), IF kind = "set_query" THEN Payload ELSE Plain,
                       NoAction, IF filter THEN s.filter ELSE s.offer, row, s.transport))

(* Negative inputs differ from a real captured input in exactly one field. *)
AlterReceipt(field) ==
    /\ pending.kind = "receipt"
    /\ pending' = CASE field = "offer" -> [pending EXCEPT !.offer = @ + 1]
                      [] field = "zeroOffer" -> [pending EXCEPT !.offer = 0]
                      [] field = "row" -> [pending EXCEPT !.row = IF @ = 2 THEN 4 ELSE 2]
                      [] field = "zeroRow" -> [pending EXCEPT !.row = 0]
                      [] field = "header" -> [pending EXCEPT !.row = 1]
                      [] field = "peerAction" -> [pending EXCEPT !.action = IssuedAction(pending.offer, 4)]
                      [] field = "unissued" -> [pending EXCEPT !.action = NoAction]
                      [] field = "payload" -> [pending EXCEPT !.opcode = Payload]
                      [] OTHER -> [pending EXCEPT !.surface = Installer]
    /\ pending' # pending
    /\ UNCHANGED <<ed, frame, screen, issued, effect, checks>>

Alterations == {"offer", "zeroOffer", "row", "zeroRow", "header", "peerAction", "unissued", "payload", "wrongSurface"}

(* Independent delivery oracle: the original published message as a whole
 * must still name a currently shown, eligible grant and action. In particular
 * the published row number has no role in finding that current grant. *)
Required(m) ==
    {r \in issued : r.msg = m /\ ed.occupant = "hosts" /\ ~ed.modal
       /\ m.transport = ed.transport /\ r.presentation = ed.presentation /\ r.scope = ed.scope
       /\ \E h \in Hosts : ed.hosts[h].grant = r.grant /\ Eligible(ed, h, r.verb)
         /\ ed.hosts[h].eligibility = r.eligibility}

Candidates(m) ==
    IF m.kind = "receipt" /\ m.opcode = Plain /\ m.surface = Slot /\ m.row > 0 /\ m.offer > 0
          /\ ed.occupant = "hosts" /\ ~ed.modal
          /\ (Defect = "ignore-transport" \/ m.transport = ed.transport)
          /\ (Defect # "current-offer-only" \/ m.offer = ed.offer)
    THEN {r \in issued : r.msg.action = m.action /\ r.msg.transport = m.transport
             /\ (Defect = "ignore-coordinates" \/ (r.msg.offer = m.offer /\ r.msg.row = m.row))
             /\ (Defect = "ignore-presentation" \/ r.presentation = ed.presentation) /\ r.scope = ed.scope
             /\ LET h == r.grant.host IN
                /\ Eligible(ed, h, r.verb) /\ ed.hosts[h].eligibility = r.eligibility
                /\ (Defect # "current-button-only" \/ ed.hosts[h].verb = r.verb)
                /\ (Defect = "ignore-grant" \/ ed.hosts[h].grant = r.grant)}
    ELSE {}

WithdrawalEffect(m) ==
    LET candidates == Candidates(m) IN
    IF candidates = {} THEN NoEffect
    ELSE LET r == CHOOSE r \in candidates : TRUE
             h == IF Defect = "old-row" THEN CHOOSE h \in Hosts : Row(ed, h) = m.row ELSE r.grant.host
         IN [kind |-> r.verb, grant |-> ed.hosts[h].grant]

(* Keep the other admission classes independent, without modeling their
 * product workflows or replacing snapshot-drawer-filter's filter checks. *)
OtherEffect(m) ==
    IF m.transport # ed.transport \/ ed.modal \/ m.offer = 0 THEN NoEffect
    ELSE IF m.surface = Installer /\ ed.occupant = "install" /\ m.opcode = Plain
            /\ m.kind = "close" /\ m.row = 0 THEN [NoEffect EXCEPT !.kind = "installClose"]
    ELSE IF m.surface # Slot \/ ed.occupant # "hosts" THEN NoEffect
    ELSE IF m.kind \in {"set_query", "finish_filter", "clear_filter"}
            /\ ed.focused /\ m.offer = ed.filter /\ m.row = 0
            /\ m.opcode = (IF m.kind = "set_query" THEN Payload ELSE Plain)
         THEN [NoEffect EXCEPT !.kind = m.kind]
    ELSE IF m.offer = ed.offer /\ m.opcode = Plain /\ m.kind = "close" /\ m.row = 0
         THEN [NoEffect EXCEPT !.kind = "snapshotClose"]
    ELSE IF m.offer = ed.offer /\ m.opcode = Plain
            /\ \E h \in Hosts : m.row = Row(ed, h) /\ ShownHost(ed, h)
                /\ (m.kind = "select" \/ (m.kind \in {"connect", "retry"} /\ ed.hosts[h].verb = m.kind))
         THEN [NoEffect EXCEPT !.kind = m.kind]
    ELSE NoEffect

Deliver ==
    /\ pending # NoMessage
    /\ LET required == Required(pending)
           result == IF pending.kind = "receipt" THEN WithdrawalEffect(pending) ELSE OtherEffect(pending)
           withdraw == result.kind \in Verbs
       IN /\ effect' = result
          /\ checks' = [admission |-> (withdraw => required # {}),
                         availability |-> (required # {} => withdraw),
                         target |-> ((withdraw /\ required # {}) =>
                             \A r \in required : result.grant = r.grant /\ result.kind = r.verb)]
          /\ ed' = CASE withdraw -> LET h == result.grant.host IN
                           Rotate([ed EXCEPT !.hosts[h].verb = "connect", !.hosts[h].eligible = {},
                                             !.hosts[h].grant.revision = @ + 1])
                       [] result.kind = "set_query" -> NewScope(ed)
                       [] result.kind = "clear_filter" -> NewScope([ed EXCEPT !.filter = @ + 1])
                       [] result.kind = "finish_filter" -> [ed EXCEPT !.filter = @ + 1]
                       [] result.kind \in {"snapshotClose", "installClose"} ->
                            Rotate([ed EXCEPT !.occupant = "closed", !.presentation = @ + 1, !.filter = @ + 1])
                       [] OTHER -> ed
    /\ pending' = NoMessage
    /\ UNCHANGED <<frame, screen, issued>>

WithdrawalNeedsLiveAuthority == checks.admission
WithdrawalTargetsIssuedGrant == checks.target
EligibleWithdrawalIsHonored == checks.availability

Init == \E verb \in Verbs : Initial(verb, "hosts") /\ scenario = "explore"
Next ==
    /\ step < MaxSteps
    /\ \/ Reorder \/ AutomaticStart \/ AutomaticComplete
       \/ Emit \/ Commit \/ Reset \/ Reconnect \/ Deliver
       \/ \E h \in Hosts : CaptureReceipt(h) \/ ChangeHost(h, "replacement")
       \/ \E field \in Alterations : AlterReceipt(field)
       \/ \E occupant \in Occupants : Show(occupant)
       \/ \E mode \in {"filtered", "visible"} : ChangeScope(mode)
       \/ SetInput(FALSE, FALSE) \/ SetInput(TRUE, TRUE) \/ SetInput(TRUE, FALSE)
    /\ step' = step + 1 /\ UNCHANGED scenario

(* The scripts constrain the schedule, not admission. Every observation must
 * be reached under weak fairness of the scheduled step. *)
Publish == <<"emit", "commit">>
Held == <<"capture", "reorder">>
Send == <<"deliver">>
Reject == Send \o <<"inert">>
HeldThrough(trace) == Held \o trace \o Reject
Bad(field) == <<"capture", field>> \o Reject
ObserveA == <<"originalEffect">>
Scripts == [
    cancelReordered |-> <<"reorder", "capture">> \o Publish \o <<"rowMoved">> \o Send \o ObserveA,
    cancelAutoCompletion |-> <<"capture", "automaticComplete">> \o Publish
                             \o <<"rowMoved", "showsDisconnect">> \o Send \o ObserveA,
    disconnectReordered |-> Held \o Publish \o <<"rowMoved">> \o Send \o ObserveA,
    disconnectAutoStart |-> <<"capture", "automaticStart">> \o Publish
                            \o <<"rowMoved", "showsCancel">> \o Send \o ObserveA,
    wrongOffer |-> Held \o <<"offer">> \o Reject, zeroOffer |-> Bad("zeroOffer"),
    wrongRow |-> Bad("row"), zeroRow |-> Bad("zeroRow"), header |-> Bad("header"),
    wrongAction |-> Bad("peerAction"), unissuedAction |-> Bad("unissued"),
    payload |-> Bad("payload"), wrongSurface |-> Bad("wrongSurface"),
    replacementGrant |-> HeldThrough(<<"replaceGrant">> \o Publish),
    removed |-> HeldThrough(<<"removed">>), disabled |-> HeldThrough(<<"disabled">>),
    reenabled |-> HeldThrough(<<"disabled", "visible">> \o Publish),
    changedVerb |-> HeldThrough(<<"flipVerb">>),
    changedDisconnectVerb |-> HeldThrough(<<"flipVerb">>),
    filtered |-> HeldThrough(<<"filterOut">>),
    filterRestored |-> HeldThrough(<<"filterOut", "scopeRefresh">> \o Publish),
    explicitRefresh |-> HeldThrough(<<"scopeRefresh">> \o Publish) \o <<"capture">> \o Send \o ObserveA,
    duplicate |-> Held \o Send \o ObserveA \o <<"capture">> \o Reject,
    modal |-> HeldThrough(<<"cover">>),
    modalDismissed |-> Held \o <<"cover", "dismiss">> \o Send \o ObserveA,
    blur |-> Held \o <<"blur">> \o Publish \o Send \o ObserveA,
    closed |-> HeldThrough(<<"closed">>), reopened |-> HeldThrough(<<"closed", "hosts">> \o Publish),
    otherDrawer |-> HeldThrough(<<"other">> \o Publish), displaced |-> HeldThrough(<<"install">>),
    restored |-> HeldThrough(<<"install", "hosts">> \o Publish),
    reconnected |-> HeldThrough(<<"reconnect", "hosts", "transportChanged">> \o Publish),
    inPlaceReset |-> Held \o <<"emit", "reset", "oldPresentation">> \o Publish \o Send \o ObserveA,
    staleSelect |-> <<"select", "reorder">> \o Reject \o Publish \o <<"select", "deliver", "selectedOnly">>,
    staleConnect |-> <<"offerConnect">> \o Publish \o <<"connect", "reorder">> \o Reject,
    staleRetry |-> <<"offerRetry">> \o Publish \o <<"retry", "reorder">> \o Reject,
    filterSeparate |-> <<"set_query", "reorder", "deliver", "queryAccepted", "finish_filter", "deliver", "finishAccepted",
                         "clear_filter">> \o Reject,
    staleSnapshotClose |-> <<"captureClose", "reorder">> \o Reject \o Publish
                           \o <<"captureClose", "deliver", "snapshotClosed">>,
    installerStaleClose |-> <<"captureClose", "reoffer", "deliver", "installerClosed">>
]

StartVerb ==
    IF scenario \in {"disconnectReordered", "disconnectAutoStart", "changedDisconnectVerb"}
    THEN "disconnect" ELSE "cancel"
Observe(mark) ==
    /\ CASE mark = "inert" -> effect = NoEffect
         [] mark = "rowMoved" -> pending.offer # ed.offer /\ pending.row = Row(ed, "B") /\ screen.view = ed
         [] mark \in {"showsDisconnect", "showsCancel"} ->
              \E r \in screen.receipts :
                  /\ r.grant = Host("A", StartVerb).grant
                  /\ r.verb = (IF mark = "showsDisconnect" THEN "disconnect" ELSE "cancel")
         [] mark = "oldPresentation" -> ed.delta # screen.view.delta /\ screen.view.occupant = "hosts" /\ frame = NoFrame
         [] mark = "transportChanged" -> pending.transport # ed.transport /\ ed.presentation = 2
         [] mark = "originalEffect" -> effect = [kind |-> StartVerb, grant |-> Host("A", StartVerb).grant]
              /\ ed.hosts["A"].verb = "connect" /\ ed.hosts["B"] = Host("B", StartVerb)
         [] mark = "selectedOnly" -> effect.kind = "select" /\ \A h \in Hosts : ed.hosts[h] = Host(h, StartVerb)
         [] mark = "queryAccepted" -> effect.kind = "set_query"
         [] mark = "finishAccepted" -> effect.kind = "finish_filter"
         [] mark = "snapshotClosed" -> effect.kind = "snapshotClose" /\ ed.occupant = "closed"
         [] mark = "installerClosed" -> effect.kind = "installClose" /\ ed.occupant = "closed"
    /\ UNCHANGED <<ed, frame, screen, issued, pending, effect, checks>>

Run(mark) ==
    CASE mark = "capture" -> CaptureReceipt("A")
      [] mark \in Alterations -> AlterReceipt(mark)
      [] mark = "reorder" -> Reorder
      [] mark = "automaticStart" -> AutomaticStart
      [] mark = "automaticComplete" -> AutomaticComplete
      [] mark = "replaceGrant" -> ChangeHost("A", "replacement")
      [] mark \in {"removed", "disabled", "visible"} -> ChangeHost("A", mark)
      [] mark = "flipVerb" -> ChangeHost("A", IF StartVerb = "cancel" THEN "disconnect" ELSE "cancel")
      [] mark = "offerConnect" -> ChangeHost("A", "connect")
      [] mark = "offerRetry" -> ChangeHost("A", "retry")
      [] mark = "filterOut" -> ChangeScope("filtered")
      [] mark = "scopeRefresh" -> ChangeScope("visible")
      [] mark = "cover" -> SetInput(TRUE, TRUE)
      [] mark = "dismiss" -> SetInput(TRUE, FALSE)
      [] mark = "blur" -> SetInput(FALSE, FALSE)
      [] mark \in Occupants -> Show(mark)
      [] mark = "emit" -> Emit
      [] mark = "commit" -> Commit
      [] mark = "deliver" -> Deliver
      [] mark = "reset" -> Reset
      [] mark = "reconnect" -> Reconnect
      [] mark = "captureClose" -> CaptureOther("close", "A")
      [] mark = "reoffer" -> EditorChange(Rotate(ed))
      [] mark \in {"select", "connect", "retry", "set_query", "finish_filter", "clear_filter"} -> CaptureOther(mark, "A")
      [] OTHER -> Observe(mark)

WitnessInit ==
    /\ scenario \in Scenarios
    /\ Initial(StartVerb, IF scenario = "installerStaleClose" THEN "install" ELSE "hosts")
AtEnd == step = Len(Scripts[scenario])
WitnessNext ==
    /\ ~AtEnd
    /\ Run(Scripts[scenario][step + 1])
    /\ step' = step + 1 /\ UNCHANGED scenario
WitnessSpec == WitnessInit /\ [][WitnessNext]_vars /\ WF_vars(WitnessNext)
WitnessCompletes == <>AtEnd

=============================================================================
