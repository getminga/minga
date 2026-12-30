------------------------ MODULE PopoverPayloadActions ------------------------
EXTENDS Naturals, Sequences, FiniteSets

(* Stage and Replay model MingaEditor.State.ExtensionSurfaces' future action map, ExtensionPanelBuilder and PopoverCardBuilder projecting the offered controls, and PopoverCardEncoder staging a candidate or replaying an old frame.
 * Decide models the transaction in minga-model's model.rs and minga-frontend-core Chrome's popover_cards.rs. Native card identity is (surface, card ID). Valid checks declaration eligibility before publishing any staged card. The macOS FFI popover_cards.rs and MingaChromeSnapshot+PopoverCards.swift project that committed card to FrameCommitAuthority and CommandDispatcher while retaining the control and its exact input together.
 * Capture and Fire model PopoverCardView and GTK's build_action_button. They treat an empty action ID as a disabled extension-panel footer. For an enabled button they read the concrete control from the presented card and enqueue its captured input through the existing outbound action encoder. Forge represents a packet with a tampered field at the input boundary.
 * ObserveStatus models Frontend.Manager and OutputHandler delivering the frame status before following clicks. Admit and Block model GUIActionHandler applying that accepted binding and the existing Editor modal and source gates. ExtensionPublication checks source teardown and freshness beyond this slice.
 * The TLA+ sequence position is one-based. On the wire action_index holds the same position starting at zero.
 *)

CONSTANTS Defect, Faults, MaxFrame, ForgedInputs
VARIABLE state

S == state
None == [present |-> FALSE]
Surface == 131
MaxPayloadBytes == 65535

Control(id) == [id |-> id, label |-> "Run"]
Enabled(control) == control.id # ""
Declaration(slot, row, aux, bytes, length, utf8) ==
    [slot |-> slot, row |-> row, aux |-> aux, bytes |-> bytes,
     length |-> length, utf8 |-> utf8]
Card(id, offer, controls, records) ==
    [id |-> id, surface |-> Surface, offer |-> offer, controls |-> controls,
     tail |-> Len(records) > 0, records |-> records]

OldCard == Card(1, 1, <<Control("apply"), Control("refresh"), Control("clear"), Control("")>>,
    <<Declaration(1, 42, 7, "old bytes", 9, TRUE), Declaration(3, 0, 0, "", 0, TRUE)>>)
OtherCard == Card(2, 2, <<Control("apply")>>,
    <<Declaration(1, 43, 8, "other bytes", 11, TRUE)>>)
NewCard(n) == Card(1, n + 1, <<Control("clear"), Control("refresh"), Control("apply"), Control("")>>,
    <<Declaration(1, 0, 0, "", 0, TRUE), Declaration(3, 42, 7, "new bytes", 9, TRUE)>>)

Frame(id, cards, framed) == [id |-> id, cards |-> cards, framed |-> framed]
Base == Frame(1, <<OldCard, OtherCard>>, TRUE)

Damage(card, fault) ==
    CASE fault = "duplicate" -> [card EXCEPT !.records = Append(@, @[1])]
      [] fault = "missing-target" -> [card EXCEPT !.records[1].slot = Len(card.controls) + 1]
      [] fault = "wrong-surface" -> [card EXCEPT !.surface = 128]
      [] fault = "hidden" -> [card EXCEPT !.offer = 0]
      [] fault = "missing-card" -> [card EXCEPT !.id = 0]
      [] fault = "zero-count" -> [card EXCEPT !.records = <<>>]
      [] fault = "missing-tail-bit" -> [card EXCEPT !.tail = FALSE]
      [] fault = "duplicate-action" -> [card EXCEPT !.controls[2].id = card.controls[1].id]
      [] fault = "disabled-target" -> [card EXCEPT !.records[1].slot = 4]
      [] fault = "invalid-utf8" -> [card EXCEPT !.records[1].utf8 = FALSE]
      [] fault = "overflow" -> [card EXCEPT !.records[1].length = MaxPayloadBytes + 1]
      [] fault = "offer-alias" -> [card EXCEPT !.offer = OtherCard.offer]
      [] OTHER -> card

Candidate(display, n, fault) ==
    Frame(n, <<Damage(NewCard(n), fault), display.cards[2]>>, fault \notin {"truncated", "trailing"})

ExactTarget(card, slot) ==
    IF slot \notin DOMAIN card.controls THEN FALSE ELSE
    LET control == card.controls[slot] IN
    /\ Enabled(control)
    /\ \A i \in DOMAIN card.controls: card.controls[i].id = control.id => i = slot

ValidCard(card) ==
    IF ~card.tail THEN Len(card.records) = 0 ELSE
    /\ card.surface = Surface /\ card.id > 0 /\ card.offer > 0
    /\ Len(card.records) \in 1..Len(card.controls)
    /\ \A i \in DOMAIN card.records:
        LET declaration == card.records[i] IN
        /\ ExactTarget(card, declaration.slot)
        /\ declaration.utf8 /\ declaration.length \in 0..MaxPayloadBytes
        /\ \A j \in DOMAIN card.records: card.records[j].slot = declaration.slot => j = i

Valid(frame) ==
    /\ frame.framed
    /\ \A i \in DOMAIN frame.cards:
        LET card == frame.cards[i] IN
        /\ ValidCard(card)
        /\ \A j \in DOMAIN frame.cards:
            (card.surface = frame.cards[j].surface /\ card.offer = frame.cards[j].offer) => j = i

Plain(card, index) == [surface |-> card.surface, offer |-> card.offer,
    action |-> card.controls[index].id, row |-> 0, form |-> "0x89", aux |-> 0, bytes |-> ""]
Range(seq) == {seq[i] : i \in DOMAIN seq}

Wire(card, index) ==
    LET target == {r \in Range(card.records): r.slot = index}
        plain == Plain(card, index)
    IN IF target = {} THEN plain ELSE
        LET r == CHOOSE record \in target: TRUE IN
        [plain EXCEPT !.form = "0x8A", !.row = r.row, !.aux = r.aux, !.bytes = r.bytes]

Binding(frame, cardIndex, slot) ==
    LET card == frame.cards[cardIndex] IN
    [id |-> card.id, card |-> cardIndex, slot |-> slot, wire |-> Wire(card, slot)]

MatchingSlots(card, wire) ==
    {j \in DOMAIN card.controls: Enabled(card.controls[j]) /\ Wire(card, j) = wire}

Matches(frame, wire) ==
    UNION {{Binding(frame, i, j): j \in MatchingSlots(frame.cards[i], wire)} : i \in DOMAIN frame.cards}

Resolve(frame, wire) ==
    LET matches == Matches(frame, wire) IN
    IF Cardinality(matches) = 1 THEN CHOOSE target \in matches: TRUE ELSE None

Init ==
    S = [display |-> Base, editor |-> Base, staged |-> None, next |-> 2, replayed |-> FALSE,
         events |-> <<>>, statusPending |-> FALSE, saved |-> None, sent |-> FALSE,
         gate |-> "open", admitted |-> None]

Stage(fault) ==
    /\ S.next <= MaxFrame /\ S.staged = None /\ ~S.statusPending
    /\ S' = [S EXCEPT !.staged = Candidate(S.display, S.next, fault), !.next = @ + 1]

Replay ==
    /\ S.display.id > 1 /\ ~S.replayed /\ S.staged = None /\ ~S.statusPending
    /\ S' = [S EXCEPT !.staged = Base, !.replayed = TRUE]

Decide ==
    /\ S.staged # None
    /\ LET fresh == S.staged.id > S.display.id
           accepted == (fresh \/ Defect = "accept-replay") /\ (Valid(S.staged) \/ Defect = "skip-validation")
           result == [kind |-> "status", frame |-> S.staged, accepted |-> accepted]
       IN S' = [S EXCEPT !.display = IF accepted \/ Defect = "show-rejected" THEN S.staged ELSE @,
                    !.staged = None, !.statusPending = TRUE, !.events = Append(@, result)]

Capture(i, j, via) ==
    /\ S.saved = None /\ ~S.sent /\ i \in DOMAIN S.display.cards
    /\ j \in DOMAIN S.display.cards[i].controls /\ Enabled(S.display.cards[i].controls[j])
    /\ S' = [S EXCEPT !.saved = [binding |-> Binding(S.display, i, j), via |-> via]]

Fire ==
    /\ S.saved # None /\ ~S.sent
    /\ LET saved == S.saved.binding
           sent == CASE Defect = "lookup-current-slot" -> Wire(S.display.cards[saved.card], saved.slot)
                     [] Defect = "collapse-empty" /\ saved.wire.form = "0x8A" /\ saved.wire.bytes = "" ->
                        [saved.wire EXCEPT !.form = "0x89"]
                     [] OTHER -> saved.wire
           event == [kind |-> "input", captured |-> saved, packet |-> sent, display |-> S.display]
       IN S' = [S EXCEPT !.events = Append(@, event), !.sent = TRUE]

Tamper(wire, field) ==
    CASE field = "surface" -> [wire EXCEPT !.surface = 128]
      [] field = "offer" -> [wire EXCEPT !.offer = 99]
      [] field = "action" -> [wire EXCEPT !.action = "unoffered"]
      [] field = "form" -> [wire EXCEPT !.form = "0x89", !.aux = 0, !.bytes = ""]
      [] field = "row" -> [wire EXCEPT !.row = 99]
      [] field = "aux" -> [wire EXCEPT !.aux = 99]
      [] field = "bytes" -> [wire EXCEPT !.bytes = "unoffered"]
      [] OTHER -> wire

Forge(field) ==
    /\ S.saved = None /\ ~S.sent
    /\ LET wire == Wire(S.display.cards[2], 1)
           event == [kind |-> "input", captured |-> None, packet |-> Tamper(wire, field), display |-> S.display]
       IN S' = [S EXCEPT !.events = Append(@, event), !.sent = TRUE]

Block(reason) ==
    /\ S.gate = "open"
    /\ S' = [S EXCEPT !.gate = reason]

ObserveStatus ==
    /\ S.events # <<>> /\ Head(S.events).kind = "status"
    /\ LET result == Head(S.events) IN
       S' = [S EXCEPT !.editor = IF result.accepted \/ Defect = "bind-rejected" THEN result.frame ELSE @,
            !.events = Tail(@), !.statusPending = FALSE]

InputPosition ==
    IF Defect = "overtake-status" /\ Len(S.events) = 2 /\ S.events[2].kind = "input" THEN 2 ELSE 1

Admit ==
    /\ InputPosition \in DOMAIN S.events /\ S.events[InputPosition].kind = "input"
    /\ LET input == S.events[InputPosition]
           target == IF Defect = "ignore-payload" /\ input.captured = None
                     THEN Resolve(S.editor, Wire(S.editor.cards[2], 1)) ELSE Resolve(S.editor, input.packet)
       IN S' = [S EXCEPT !.admitted = IF S.gate = "open" \/ Defect = "ignore-gate" THEN target ELSE None,
                !.events = IF InputPosition = 1 THEN Tail(@) ELSE <<Head(@)>>]

Next ==
    \/ \E fault \in Faults: Stage(fault)
    \/ Replay \/ Decide
    \/ \E i \in 1..2, j \in 1..4, via \in {"pointer", "accessible", "keyboard"}: Capture(i, j, via)
    \/ Fire \/ \E f \in ForgedInputs: Forge(f)
    \/ \E reason \in {"modal", "retired-source"}: Block(reason)
    \/ ObserveStatus \/ Admit

Spec == Init /\ [][Next]_state

LastGoodFrames ==
    /\ Valid(S.display) /\ Valid(S.editor)
    /\ S.editor.id <= S.display.id

AtomicDecision ==
    [][Decide =>
        IF Valid(S.staged) /\ S.staged.id > S.display.id
        THEN S'.display = S.staged
        ELSE S'.display = S.display]_state

CommittedBindingOnly ==
    [][(ObserveStatus /\ ~Head(S.events).accepted) => S'.editor = S.editor]_state

CapturedInputIsExact ==
    [][Fire => S'.events[Len(S'.events)].packet = S.saved.binding.wire]_state

OnlyExactEligibleInput ==
    [][(Admit /\ S'.admitted # None) =>
        /\ S.gate = "open"
        /\ S'.admitted \in Matches(S.editor, S.events[InputPosition].packet)]_state

DisplayedInputFollowsStatus ==
    [][Admit =>
       LET event == S.events[InputPosition] IN
       IF event.captured = None THEN TRUE ELSE
       (S.gate = "open" /\ event.captured \in Matches(event.display, event.packet))
           => S'.admitted = event.captured]_state

=============================================================================
