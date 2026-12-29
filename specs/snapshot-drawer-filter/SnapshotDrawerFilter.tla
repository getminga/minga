------------------------- MODULE SnapshotDrawerFilter -------------------------
EXTENDS Naturals, Sequences

(* Surface 8, instance 0. ADR-0013's row lease and the frame protocol's ordered
 * commit/transport rules stay unchanged. One frame can be in flight while the
 * Editor advances; two callbacks can be captured before delivery. Row identity
 * stands for the complete authorized target map. `mode` abstracts visibility,
 * committed drawer focus, modal cover, and presence of one enabled field.
 * Row and filter IDs come from disjoint ranges in the bounded model solely so
 * a trace shows which authority was used. Neither is an ordered admission range.
 * Each frame carries the effective keyboard owner after the ordinary focus
 * precedence checks. Act Menu and picker represent higher-priority owners,
 * and Install Output represents displacement. Other priorities are unchanged
 * and modeled separately by ModalFSM. Existing unchanged-owner deltas are
 * abstracted to their effective owner, not a second command emission.
 *
 * Action             | Current anchors and #6446 implementation boundary
 * -------------------+---------------------------------------------------
 * Refresh            | GroupedDrawer.set_query / assign_wire_ids and feature workflow refreshes update the row snapshot; the Traditional filter owner preserves the eligible filter offer.
 * ChangeEligibility  | Traditional.State.open_drawer / close_drawer and Traditional.Drawers.open / close / blur / focus; the Traditional filter owner retires authority also on disable and modal cover.
 * Emit               | FocusOwner.derive and FocusOwnerEncoder plus StructuredListBuilder / StructuredListEncoder project the same Editor snapshot; the renderer can hold it behind newer Editor state.
 * Commit             | Shared Chrome::stage, check_focus_owner and chrome::drawers::{check,stage}_structured_list validate before publish; minga-macos-core's drawer FFI, Swift CommandDispatcher / EditorFocusPolicy, and the GTK app present only committed chrome. EditorNSView+IME / +Keyboard and GTK editor / task_review use the committed owner for document IME and Review.
 * Activate, Capture  | Swift StructuredListView queryFilterBar, keyboard host and field editor; GTK StructuredListDrawer::present_query_and_banner, entry focus and route_query_entry_key_press. An explicit keyboard or pointer activation binds the displayed offer, not the renderer's pending frame.
 * OtherText          | EditorFocusPolicy defers responder moves during native text input; GTK entry and shell focus distinguish the current native field from the BEAM owner.
 * BeginLeader, Chord | EditorNSView+Keyboard / SpaceLeaderChord and GTK app/native key handling send the gesture; GuiActionHandler and Input.CUA.SpaceLeader run it without substituting the document owner.
 * Deliver            | GuiActionHandler.dispatch -> the shown Traditional drawer and GroupedDrawer filter/edit operations. The dedicated Traditional filter owner in #6446 checks exact filter authority; ordinary actions still resolve the current row offer.
 * RetireConnection   | Frontend.Manager retires the connection; Swift CommandDispatcher.replaceConnection and the GTK app connection teardown retire presentation. Old captured callbacks cannot cross to the new connection.
 *)

CONSTANTS MaxSteps, Scenarios, Defect
VARIABLES ed, shown, native, input, wire, pending, conn, rowSeq, filterSeq,
          check, reply, step, scenario
vars == <<ed, shown, native, input, wire, pending, conn, rowSeq, filterSeq,
          check, reply, step, scenario>>

(* TLC cannot represent u64 integers. Their canonical byte sequences are an
 * injective stand-in for typed IDs. No arithmetic uses the parsed offer. *)
NoFilter == <<>>
RECURSIVE EncodeDecimal(_)
EncodeDecimal(n) ==
    IF n < 10 THEN <<48 + n>> ELSE Append(EncodeDecimal(n \div 10), 48 + (n % 10))

Drawer(row, mode, filter, query) ==
    [row |-> row, mode |-> mode, filter |-> filter, query |-> query]
Hidden == Drawer(0, "closed", NoFilter, "")
Field(method, filter, draft) == [method |-> method, filter |-> filter, draft |-> draft]
Inactive == Field("none", NoFilter, "")
ActiveWindow == 70000
Owner(responder, surface, generation) ==
    [responder |-> responder, surface |-> surface, window |-> ActiveWindow, generation |-> generation]
NoOwner == Owner(0, 255, 0)
Document == Owner(0, 0, 0)
Snapshot == Owner(0, 21, 0)
InstallOutput == Owner(0, 20, 0)
ActMenu == Owner(0, 16, 0)
Picker == Owner(1, 8, 1)
Client(owner) == [owner |-> owner, origin |-> NoOwner, localText |-> FALSE]
NoFrame == [view |-> Hidden, owner |-> NoOwner, metadata |-> <<>>, fieldCount |-> 0,
            misplaced |-> FALSE, sample |-> "none"]
Covers == {"modal", "picker"}
Modes == {"live", "blurred", "disabled", "closed", "displaced"} \cup Covers
Eligible(view) == view.row # 0 /\ view.mode = "live"
Visible(mode) == mode \notin {"closed", "displaced"}
Focused(view) == view.mode \in {"live", "disabled"}
EnabledFields(view) ==
    IF view.row # 0 /\ view.mode \in ({"live", "blurred"} \cup Covers) THEN 1 ELSE 0
NewFilter(n) == EncodeDecimal(100 + n)

FocusFor(view) ==
    CASE view.mode = "modal" -> ActMenu
      [] view.mode = "picker" -> Picker
      [] view.mode = "displaced" -> InstallOutput
      [] Focused(view) -> Snapshot
      [] OTHER -> Document

Initial(alreadyShown) ==
    /\ ed = Drawer(1, "live", NewFilter(1), "")
    /\ shown = IF alreadyShown THEN ed ELSE Hidden
    /\ native = Inactive
    /\ input = Client(FocusFor(shown))
    /\ wire = NoFrame
    /\ pending = <<>>
    /\ conn = 1 /\ rowSeq = 1 /\ filterSeq = 1
    /\ check = [delivery |-> TRUE, commit |-> TRUE, focus |-> TRUE]
    /\ reply = "none" /\ step = 0

Refresh ==
    /\ ed.row # 0
    /\ ed' = [ed EXCEPT !.row = rowSeq + 1]
    /\ rowSeq' = rowSeq + 1
    /\ UNCHANGED <<shown, native, input, wire, pending, conn, filterSeq, check, reply>>

ChangeEligibility(mode) ==
    /\ ed.mode # mode
    /\ IF mode = "live"
       THEN /\ filterSeq' = filterSeq + 1
            /\ rowSeq' = IF ed.row = 0 THEN rowSeq + 1 ELSE rowSeq
            /\ ed' = Drawer(rowSeq', mode, NewFilter(filterSeq'), ed.query)
       ELSE /\ UNCHANGED <<rowSeq, filterSeq>>
            /\ ed' = Drawer(IF Visible(mode) THEN ed.row ELSE 0, mode, NoFilter,
                            IF mode = "closed" THEN "" ELSE ed.query)
            /\ ed.row # 0
    /\ UNCHANGED <<shown, native, input, wire, pending, conn, check, reply>>

MaxU64 ==
    LET digits == <<1, 8, 4, 4, 6, 7, 4, 4, 0, 7, 3, 7, 0, 9, 5, 5, 1, 6, 1, 5>>
    IN [i \in 1..20 |-> digits[i] + 48]
FitsU64(bytes) ==
    \/ Len(bytes) < 20
    \/ /\ Len(bytes) = 20
       /\ \/ bytes = MaxU64
          \/ \E i \in 1..20 :
                bytes[i] < MaxU64[i] /\ \A j \in 1..(i - 1) : bytes[j] = MaxU64[j]
CanonicalOffer(bytes) ==
    IF Len(bytes) > 0 /\ bytes[1] # 48 /\ FitsU64(bytes)
       /\ (\A i \in 1..Len(bytes) : bytes[i] \in 48..57)
    THEN bytes ELSE NoFilter

(* The sequence contains every control named filter_offer, regardless of kind.
 * `misplaced` covers the reserved name anywhere outside the top-level controls. *)
Meta(value) == [kind |-> "filter", flags |-> 2, tone |-> "none", key |-> "",
                label |-> "", a11y |-> "", value |-> value]
MetadataOffer(m) ==
    IF m.kind = "filter" /\ m.flags = 2 /\ m.tone = "none" /\ m.key = ""
       /\ m.label = "" /\ m.a11y = ""
    THEN CanonicalOffer(m.value) ELSE NoFilter
BadValues ==
    [zero |-> <<48>>, empty |-> <<>>, leadingZero |-> <<48, 49>>,
     sign |-> <<43, 49>>, space |-> <<49, 32>>, nonAscii |-> <<217, 161>>,
     overflow |-> [MaxU64 EXCEPT ![20] = 54]]
BadFields == {"kind", "flags", "tone", "key", "label", "a11y"}
BadSamples == DOMAIN BadValues \cup BadFields \cup
              {"missing", "duplicate", "extra", "misplaced", "multipleFields"}
Metadata(sample) ==
    LET m == Meta(ed.filter) IN
    CASE sample = "missing" -> <<>>
      [] sample = "extra" -> <<Meta(MaxU64)>>
      [] sample = "duplicate" -> <<m, m>>
      [] sample = "kind" -> <<[m EXCEPT !.kind = "toolbar"]>>
      [] sample = "flags" -> <<[m EXCEPT !.flags = 3]>>
      [] sample = "tone" -> <<[m EXCEPT !.tone = "accent"]>>
      [] sample = "key" -> <<[m EXCEPT !.key = "/"]>>
      [] sample = "label" -> <<[m EXCEPT !.label = "Filter"]>>
      [] sample = "a11y" -> <<[m EXCEPT !.a11y = "Filter"]>>
      [] sample \in DOMAIN BadValues -> <<[m EXCEPT !.value = BadValues[sample]]>>
      [] OTHER -> IF Eligible(ed) THEN <<m>> ELSE <<>>

BadResponders == [pickerResponder |-> 1, searchResponder |-> 2, inlineResponder |-> 3]
BadOwners == DOMAIN BadResponders \cup {"otherGeneration", "unfocusedOwner"}
OwnerToEmit(sample) ==
    CASE sample \in DOMAIN BadResponders -> [Snapshot EXCEPT !.responder = BadResponders[sample]]
      [] sample = "otherGeneration" -> [Snapshot EXCEPT !.generation = 1]
      [] sample = "unfocusedOwner" -> Snapshot
      [] Defect = "documentAlias" /\ FocusFor(ed) = Snapshot -> Document
      [] OTHER -> FocusFor(ed)

Emit(sample) ==
    /\ wire = NoFrame
    /\ CASE sample \in {"valid", "misplaced"} -> TRUE
         [] sample = "unfocusedOwner" -> ~Focused(ed)
         [] sample \in BadOwners -> Focused(ed)
         [] sample = "extra" -> ~Eligible(ed)
         [] OTHER -> Eligible(ed)
    /\ wire' = [view |-> ed, owner |-> OwnerToEmit(sample),
                metadata |-> Metadata(sample), sample |-> sample,
                fieldCount |-> IF sample = "multipleFields" THEN 2 ELSE EnabledFields(ed),
                misplaced |-> sample = "misplaced"]
    /\ UNCHANGED <<ed, shown, native, input, pending, conn, rowSeq, filterSeq, check, reply>>

ValidFrame(frame) ==
    /\ ~frame.misplaced
    /\ IF frame.view.row # 0 /\ Focused(frame.view) /\ frame.fieldCount = 1
       THEN Len(frame.metadata) = 1 /\ MetadataOffer(frame.metadata[1]) # NoFilter
       ELSE Len(frame.metadata) = 0

ValidOwner(frame) ==
    \* Existing owners are unchanged. A document alias has legal bytes, but
    \* admits the wrong input; the separate routing invariant catches it.
    frame.owner.surface = 21 =>
        frame.owner.responder = 0 /\ frame.owner.generation = 0 /\ Focused(frame.view)

Commit ==
    /\ wire # NoFrame
    /\ LET valid == ValidOwner(wire) /\ (ValidFrame(wire) \/ Defect = "publishMalformed")
           offer == IF Len(wire.metadata) = 1 THEN MetadataOffer(wire.metadata[1]) ELSE NoFilter
           keep == native.filter # NoFilter /\ native.filter = offer
           expectedFocus == IF native.filter # NoFilter /\ native.filter = wire.view.filter
                            THEN native ELSE Inactive
       IN /\ shown' = IF valid THEN [wire.view EXCEPT !.filter = offer] ELSE shown
          /\ input' = IF valid THEN [input EXCEPT !.owner = wire.owner] ELSE input
          /\ native' =
                IF ~valid THEN native
                ELSE IF Defect = "autofocus" /\ offer # NoFilter /\ shown.filter # offer
                     THEN Field("keyboard", offer, wire.view.query)
                ELSE IF Defect = "carryPointerAcrossOffer" /\ native.method = "pointer"
                     THEN [native EXCEPT !.filter = offer]
                ELSE IF keep /\ ~(Defect = "dropPointerFocus" /\ native.method = "pointer"
                                 /\ shown.row # wire.view.row)
                     THEN native ELSE Inactive
          /\ check' = [check EXCEPT
                    !.commit = IF wire.sample = "valid"
                               THEN valid /\ shown' = wire.view /\ input'.owner = wire.owner
                               ELSE ~valid /\ shown' = shown /\ input' = input,
                    !.focus = IF wire.sample = "valid" THEN native' = expectedFocus
                              ELSE native' = native]
    /\ wire' = NoFrame
    /\ UNCHANGED <<ed, pending, conn, rowSeq, filterSeq, reply>>

Activate(method) ==
    /\ shown.filter # NoFilter /\ native = Inactive
    /\ native' = Field(method, shown.filter, shown.query)
    /\ UNCHANGED <<ed, shown, input, wire, pending, conn, rowSeq, filterSeq, check, reply>>

OtherText(active) ==
    /\ input.localText # active
    /\ input' = [input EXCEPT !.localText = active]
    /\ UNCHANGED <<ed, shown, native, wire, pending, conn, rowSeq, filterSeq, check, reply>>

BeginLeader ==
    /\ input.owner = Snapshot /\ FocusFor(ed) = input.owner
    /\ input.origin = NoOwner /\ ~input.localText /\ native = Inactive
    /\ input' = [input EXCEPT !.origin = input.owner]
    /\ UNCHANGED <<ed, shown, native, wire, pending, conn, rowSeq, filterSeq, check, reply>>

Chord ==
    /\ input.origin # NoOwner
    /\ reply' = IF input.owner = input.origin /\ FocusFor(ed) = input.origin
                THEN "leader" ELSE "rejected"
    /\ input' = [input EXCEPT !.origin = NoOwner]
    /\ UNCHANGED <<ed, shown, native, wire, pending, conn, rowSeq, filterSeq, check>>

Text == {"x", "xy"}
FilterActions == Text \cup {"finish", "clear"}
RowActions == {"inspect", "navigate"}
Capture(action) ==
    /\ Len(pending) < 2
    /\ IF action \in FilterActions \cup {"navigate"} THEN native.filter # NoFilter ELSE shown.row # 0
    /\ LET offer == IF action \in FilterActions THEN native.filter ELSE EncodeDecimal(shown.row)
       IN pending' = Append(pending, [action |-> action, offer |-> offer, conn |-> conn])
    /\ native' = IF action \in Text THEN [native EXCEPT !.draft = action]
                 ELSE IF action \in {"finish", "clear"} THEN Inactive ELSE native
    /\ UNCHANGED <<ed, shown, input, wire, conn, rowSeq, filterSeq, check, reply>>

(* Malformed opcode/IDs/UTF-8 are abstracted to badPayload. Metadata is an
 * untrusted outbound action name here, not a native capture target. *)
Inject(action) ==
    /\ Len(pending) < 2
    /\ LET ownerAsFilter == action = "ownerAsFilter"
       IN /\ IF ownerAsFilter THEN input.owner = Snapshot ELSE shown.filter # NoFilter
          /\ pending' = Append(pending, [action |-> IF ownerAsFilter THEN "x" ELSE action,
                                         offer |-> IF ownerAsFilter THEN EncodeDecimal(input.owner.surface)
                                                   ELSE shown.filter,
                                         conn |-> conn])
    /\ UNCHANGED <<ed, shown, native, input, wire, conn, rowSeq, filterSeq, check, reply>>

Admission(msg) ==
    /\ msg.conn = conn
    /\ IF msg.action \in FilterActions THEN Eligible(ed) /\ msg.offer = ed.filter
       ELSE /\ msg.action \in RowActions /\ ed.row # 0 /\ ed.mode \notin Covers
            /\ msg.offer = EncodeDecimal(ed.row)

Deliver ==
    /\ Len(pending) > 0
    /\ LET msg == Head(pending)
           action == msg.action
           onWire == IF Defect = "retag" /\ action \in FilterActions
                     THEN [msg EXCEPT !.offer = shown.filter] ELSE msg
           accept == CASE Defect = "rowGate" /\ action \in FilterActions ->
                             Admission(onWire) /\ shown.row = ed.row
                       [] Defect = "staleRow" /\ action \in RowActions ->
                             Admission([onWire EXCEPT !.offer = EncodeDecimal(ed.row)])
                       [] OTHER -> Admission(onWire)
           edits == accept /\ action \in FilterActions
           ends == edits /\ action \in {"finish", "clear"}
           query == IF edits /\ action \in Text THEN action
                    ELSE IF edits /\ action = "clear" THEN "" ELSE ed.query
       IN /\ check' = [check EXCEPT !.delivery = (accept = Admission(msg))
                                           /\ onWire.offer = msg.offer]
          /\ reply' = IF accept THEN "accepted" ELSE "rejected"
          /\ rowSeq' = IF query # ed.query THEN rowSeq + 1 ELSE rowSeq
          /\ filterSeq' = IF ends THEN filterSeq + 1 ELSE filterSeq
          /\ ed' = [ed EXCEPT !.row = IF query # ed.query THEN rowSeq' ELSE ed.row,
                              !.filter = IF ends THEN NewFilter(filterSeq') ELSE ed.filter,
                              !.query = query]
    /\ pending' = Tail(pending)
    /\ UNCHANGED <<shown, native, input, wire, conn>>

RetireConnection ==
    /\ conn' = conn + 1
    /\ ed' = Hidden /\ shown' = Hidden /\ native' = Inactive /\ wire' = NoFrame
    /\ input' = Client(NoOwner)
    /\ UNCHANGED <<pending, rowSeq, filterSeq, check, reply>>

FrameCommitIsAtomic == check.commit
NativeCommitKeepsExactFocus == check.focus
DeliveryMatchesCapturedAuthority == check.delivery
EligibleHasOffer == Eligible(ed) <=> ed.filter # NoFilter
NativeUsesShownOffer ==
    native = Inactive \/ (native.filter # NoFilter /\ native.filter = shown.filter)

(* In the otherwise eligible document case, the native IME and Review routes
 * both see the editor-view/document owner pair. Sharing the responder alone
 * must not make a snapshot drawer eligible for either route. *)
DocumentInput(owner) == owner.responder = 0 /\ owner.surface = 0
SnapshotNeverClaimsDocument == Focused(shown) => ~DocumentInput(input.owner)
CommittedOwnerMatchesPresentation ==
    input.owner = FocusFor(shown) \/ (input.owner = NoOwner /\ shown = Hidden)

Init == Initial(TRUE) /\ scenario = "explore"
Next ==
    /\ step < MaxSteps
    /\ \/ Refresh
       \/ \E mode \in Modes : ChangeEligibility(mode)
       \/ \E sample \in BadSamples \cup {"valid"} : Emit(sample)
       \/ Commit
       \/ \E method \in {"pointer", "keyboard"} : Activate(method)
       \/ \E action \in FilterActions \cup RowActions : Capture(action)
       \/ \E action \in {"badPayload", "filter_offer"} : Inject(action)
       \/ Deliver
       \/ RetireConnection
    /\ step' = step + 1 /\ UNCHANGED scenario

(* The witness scripts constrain scheduling only. They use the same actions
 * above and assert both progress through the schedule and its observations. *)
Publish == <<"emit", "commit">>
RefreshScreen == <<"refresh">> \o Publish
Lag == <<"keyboard">> \o RefreshScreen \o <<"refresh">>
Endings == [finish |-> <<"finish", "deliver", "accepted", "emit", "commit", "noFocus">>,
            clear |-> <<"x", "deliver", "accepted", "queryX",
                        "clear", "deliver", "accepted", "queryEmpty", "emit", "commit", "noFocus">>]
FocusScenarios == {"focusHandoff", "focusLeader", "focusRejected"}
BadPairTrace(sample) == <<sample, "commit", "actMenuOwner">>
Scripts == [
    focusHandoff |-> <<"documentOwner", "otherTextBegin", "emit", "documentOwner", "commit",
                       "snapshotOwner", "otherTextStillFocused", "noFocus", "otherTextEnd",
                       "disabled">> \o Publish \o <<"snapshotOwner", "noFilter", "ownerAsFilter",
                       "deliver", "rejected", "blurred">> \o Publish \o <<"documentOwner", "live">> \o Publish
                   \o <<"snapshotOwner", "modal">> \o Publish \o <<"actMenuOwner", "live">> \o Publish
                   \o <<"snapshotOwner", "displaced">> \o Publish \o <<"installOwner", "live">> \o Publish
                   \o <<"snapshotOwner", "noFocus", "closed">> \o Publish \o <<"documentOwner">>,
    focusLeader |-> Publish \o <<"snapshotOwner", "leaderBegin">> \o RefreshScreen
                  \o <<"snapshotOwner", "chord", "leader", "picker">> \o Publish \o <<"pickerOwner",
                      "live">> \o Publish \o <<"snapshotOwner", "leaderBegin", "modal", "chord",
                      "rejected">> \o Publish \o <<"actMenuOwner">>,
    focusRejected |-> Publish \o <<"snapshotOwner", "modal">> \o Publish
                    \o <<"actMenuOwner", "unfocusedOwner", "commit", "actMenuOwner", "live">>
                    \o BadPairTrace("pickerResponder") \o BadPairTrace("searchResponder")
                    \o BadPairTrace("inlineResponder") \o BadPairTrace("otherGeneration")
                    \o <<"missing", "commit", "actMenuOwner">> \o Publish \o <<"snapshotOwner">>,
    keyboardLag |-> Lag \o <<"x", "deliver", "accepted", "queryX",
                            "xy", "deliver", "accepted", "queryXY">> \o Endings.finish,
    staleRow |-> Lag \o <<"inspect", "deliver", "rejected",
                          "navigate", "deliver", "rejected">> \o RefreshScreen
                     \o <<"inspect", "deliver", "accepted">>,
    pointer |-> <<"pointer", "x">> \o RefreshScreen \o <<"pointerKept", "deliver", "accepted", "queryX",
                    "blurred", "emit", "commit", "noFocus", "live", "emit", "commit", "noFocus">>,
    reopen |-> <<"pointer", "x", "finish", "closed", "live", "emit", "commit", "noFocus",
                 "deliver", "rejected", "deliver", "rejected", "queryEmpty">>,
    pointerReplacement |-> <<"pointer", "x", "closed", "live", "emit", "commit", "noFocus",
                             "deliver", "rejected", "queryEmpty">>,
    finishFirst |-> Lag \o Endings.finish,
    clear |-> <<"pointer">> \o Endings.clear,
    disabled |-> <<"keyboard", "x", "disabled", "emit", "commit", "noFocus", "deliver", "rejected",
                   "live", "emit", "commit", "noFocus", "queryEmpty">>,
    displaced |-> <<"pointer", "x", "displaced", "emit", "commit", "noFocus", "live", "emit", "commit",
                    "noFocus", "deliver", "rejected">>,
    modal |-> <<"pointer", "x", "inspect", "modal", "emit", "commit", "noFocus",
                "deliver", "rejected", "deliver", "rejected">>,
    malformed |-> <<"pointer", "refresh", "duplicate", "commit", "pointerKept",
                    "x", "deliver", "accepted", "queryX">>,
    retired |-> <<"pointer", "x", "refresh", "emit", "retire", "noFocus", "live", "emit", "commit",
                  "noFocus", "deliver", "rejected", "queryEmpty">>,
    badIntent |-> <<"badPayload", "deliver", "rejected", "filter_offer", "deliver", "rejected">>
]

Observe(mark) ==
    /\ CASE mark = "pointerKept" -> native.method = "pointer" /\ native.draft =
                     (IF scenario = "pointer" THEN "x" ELSE "")
         [] mark = "noFocus" -> native = Inactive
         [] mark = "queryX" -> ed.query = "x"
         [] mark = "queryXY" -> ed.query = "xy"
         [] mark = "queryEmpty" -> ed.query = ""
         [] mark = "snapshotOwner" -> input.owner = Snapshot
         [] mark = "documentOwner" -> input.owner = Document
         [] mark = "installOwner" -> input.owner = InstallOutput
         [] mark = "actMenuOwner" -> input.owner = ActMenu
         [] mark = "pickerOwner" -> input.owner = Picker
         [] mark = "otherTextStillFocused" -> input.localText
         [] mark = "noFilter" -> shown.filter = NoFilter /\ native = Inactive
         [] OTHER -> reply = mark
    /\ UNCHANGED <<ed, shown, native, input, wire, pending, conn, rowSeq, filterSeq, check, reply>>

Run(name) ==
    CASE name = "refresh" -> Refresh
      [] name \in Modes -> ChangeEligibility(name)
      [] name = "emit" -> Emit("valid")
      [] name \in BadSamples \cup BadOwners -> Emit(name)
      [] name = "commit" -> Commit
      [] name = "otherTextBegin" -> OtherText(TRUE)
      [] name = "otherTextEnd" -> OtherText(FALSE)
      [] name = "leaderBegin" -> BeginLeader
      [] name = "chord" -> Chord
      [] name \in {"keyboard", "pointer"} -> Activate(name)
      [] name \in FilterActions \cup RowActions -> Capture(name)
      [] name \in {"badPayload", "filter_offer", "ownerAsFilter"} -> Inject(name)
      [] name = "deliver" -> Deliver
      [] name = "retire" -> RetireConnection
      [] OTHER -> Observe(name)

WitnessInit == scenario \in Scenarios /\ Initial(scenario \notin FocusScenarios)
AtEnd == step = Len(Scripts[scenario])
WitnessNext ==
    /\ ~AtEnd
    /\ Run(Scripts[scenario][step + 1])
    /\ step' = step + 1 /\ UNCHANGED scenario
WitnessSpec == WitnessInit /\ [][WitnessNext]_vars /\ WF_vars(WitnessNext)
WitnessCompletes == <>AtEnd

=============================================================================
