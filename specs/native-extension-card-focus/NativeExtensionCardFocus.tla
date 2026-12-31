---------------------- MODULE NativeExtensionCardFocus ----------------------
EXTENDS Naturals, Sequences

CONSTANT Defect, Scenarios
VARIABLE s
vars == <<s>>

(* Native focus ingress for the surface-131 keyboard contract.
 * Action/source table:
 * Produce     | macOS EditorFocusPolicy / PopoverFooterKeyboardResponder and GTK PopoverCard focus observation emit actual focus edges.
 *             | Native view teardown must match the current local observation.
 * Receive     | ProtocolWriter and GTK IntentSink.action/key through IntentSink.send preserve focus, ACK, and key order.
 *             | Manager.handle_decoded_event forwards input.
 *             | OutputHandler.frame_applied uses OutputPressure.acknowledge before PanelOffers.frame_applied installs the acknowledged binding.
 * Observe     | MingaEditor.handle_info observes focus at input ingress even while an effect is parked.
 * Capture     | Input.Ordered.admit takes the witness before observing or draining.
 * Drain       | The ordered key queue dispatches through the focused input path.
 *             | PanelOffers.displayed_action and Publication.current? validate the same acknowledged target as the independent pointer path.
 *)

NoOffer == 0
Offers == 1..3
Replacement == 3
Other(offer) == IF offer = 1 THEN 2 ELSE 1
NoWitness == [offer |-> NoOffer, lineage |-> 0]

(* The two original cards belong to the same source and can expose the same action.
 * Offers encode their distinct publication targets for this slice.
 * Each case begins with an earlier input effect parked. The late ACK case can resume the queue before the new card is acknowledged.
 * The expected results are fixed independently of the actions below. *)
Event(kind, offer, owner) == [kind |-> kind, offer |-> offer, owner |-> owner]
Simple(kind) == Event(kind, NoOffer, 0)
Enter(offer, owner) == Event("enter", offer, owner)
Leave(offer, owner) == Event("leave", offer, owner)
Key == Simple("key")
Resume == Simple("resume")

Plan(caseName, first) ==
    LET second == Other(first) IN
    CASE caseName = "switch" ->
           <<Key, Enter(second, 2), Key, Resume>>
      [] caseName = "roundtrip" ->
           <<Key, Leave(first, 1), Enter(first, 2), Key, Resume>>
      [] caseName = "teardown" ->
           <<Leave(first, 1), Enter(first, 2), Key, Leave(first, 1), Key, Resume>>
      [] caseName = "footer" ->
           <<Key, Event("footer", first, 1), Key, Resume>>
      [] caseName = "late-ack" ->
           <<Key, Event("replace", second, 0), Enter(Replacement, 2), Key, Resume,
             Simple("ack"), Key>>
      [] caseName = "focused-replacement" ->
           <<Key, Event("replace", first, 0), Event("renew", Replacement, 1), Key,
             Simple("ack"), Key, Resume>>
      [] caseName = "wrong-ack" ->
           <<Event("replace", second, 0), Enter(Replacement, 2),
             Simple("wrong-ack"), Key, Simple("ack"), Key, Resume>>

Expected(caseName, first) ==
    CASE caseName = "switch" -> <<NoOffer, Other(first)>>
      [] caseName = "roundtrip" -> <<NoOffer, first>>
      [] caseName \in {"teardown", "footer"} -> <<first, first>>
      [] caseName \in {"late-ack", "focused-replacement"} ->
           <<NoOffer, NoOffer, Replacement>>
      [] caseName = "wrong-ack" -> <<NoOffer, Replacement>>

Init ==
    \E caseName \in Scenarios, first \in {1, 2}:
        s = [caseName |-> caseName, first |-> first,
             produced |-> 0, wire |-> <<>>, pending |-> <<>>, results |-> <<>>,
             native |-> [offer |-> first, owner |-> 1],
             observed |-> [offer |-> first, lineage |-> 1],
             deferredFocus |-> NoOffer,
             parked |-> TRUE, ack |-> {1, 2}, live |-> {1, 2}]

Produce ==
    LET plan == Plan(s.caseName, s.first) IN
    /\ s.produced < Len(plan)
    /\ LET event == plan[s.produced + 1]
           next == [s EXCEPT !.produced = @ + 1]
           send == [next EXCEPT !.wire =
               IF Defect = "key-overtakes-focus" /\ event.kind = "key"
                  /\ Len(@) > 0 /\ @[Len(@)].kind = "enter"
               THEN Append(Append(SubSeq(@, 1, Len(@) - 1), event), @[Len(@)])
               ELSE Append(@, event)]
       IN
       s' = CASE event.kind = "enter" ->
                   [send EXCEPT !.native = [offer |-> event.offer, owner |-> event.owner]]
              [] event.kind = "renew" ->
                   IF s.native.owner = event.owner
                   THEN LET current == [next EXCEPT !.native.offer = event.offer]
                        IN IF Defect = "omit-offer-renewal"
                           THEN current
                           ELSE [current EXCEPT !.wire = Append(@, Enter(event.offer, event.owner))]
                   ELSE next
              [] event.kind = "leave" ->
                   IF s.native.offer = event.offer
                      /\ (s.native.owner = event.owner \/ Defect = "stale-teardown")
                   THEN [send EXCEPT !.native = [offer |-> NoOffer, owner |-> 0]]
                   ELSE next
              [] event.kind = "footer" -> next
              [] OTHER -> send

Observe(state, offer) ==
    IF Defect = "focus-waits-for-ack" /\ offer # NoOffer /\ offer \notin state.ack
    THEN [state EXCEPT !.deferredFocus = offer]
    ELSE IF Defect = "queue-focus" /\ state.parked
    THEN [state EXCEPT !.deferredFocus = offer]
    ELSE IF offer = state.observed.offer
         THEN state
         ELSE [state EXCEPT !.observed = [offer |-> offer, lineage |-> @.lineage + 1]]

Witness(state) ==
    IF state.observed.offer \in state.ack \cap state.live
    THEN state.observed
    ELSE NoWitness

Acknowledge(state) ==
    LET acknowledged == [state EXCEPT !.ack = state.live]
    IN IF Defect = "focus-waits-for-ack" /\ state.deferredFocus \in state.live
       THEN Observe(acknowledged, state.deferredFocus)
       ELSE acknowledged

Receive ==
    /\ Len(s.wire) > 0
    /\ LET event == Head(s.wire)
           received == [s EXCEPT !.wire = Tail(@)]
       IN
       s' = CASE event.kind = "enter" -> Observe(received, event.offer)
              [] event.kind = "leave" ->
                   IF s.observed.offer = event.offer THEN Observe(received, NoOffer) ELSE received
              [] event.kind = "replace" ->
                   [received EXCEPT !.live = (@ \ {event.offer}) \cup {Replacement}]
              [] event.kind = "ack" \/ (event.kind = "wrong-ack" /\ Defect = "ignore-ack-id") ->
                   Acknowledge(received)
              [] event.kind = "wrong-ack" -> received
              [] event.kind = "key" -> [received EXCEPT !.pending = Append(@, Witness(s))]
              [] event.kind = "resume" ->
                   LET ready == [received EXCEPT !.parked = FALSE]
                   IN IF Defect = "queue-focus" THEN Observe(ready, ready.deferredFocus) ELSE ready

SelectAction(witness, current) ==
    IF Defect = "capture-at-drain"
    THEN current.offer
    ELSE IF witness.offer = current.offer
            /\ (witness.lineage = current.lineage \/ Defect = "ignore-lineage")
         THEN witness.offer
         ELSE NoOffer

Drain ==
    /\ ~s.parked
    /\ Len(s.pending) > 0
    /\ LET offer == SelectAction(Head(s.pending), Witness(s))
       IN s' = [s EXCEPT !.pending = Tail(@), !.results = Append(@, offer)]

Next == Produce \/ Receive \/ Drain
Spec == Init /\ [][Next]_vars /\ WF_vars(Produce) /\ WF_vars(Receive) /\ WF_vars(Drain)

NoRetargetOrDuplicate ==
    LET expected == Expected(s.caseName, s.first) IN
    /\ Len(s.results) <= Len(expected)
    /\ \A index \in 1..Len(s.results):
           s.results[index] = NoOffer \/ s.results[index] = expected[index]

Finished ==
    /\ s.produced = Len(Plan(s.caseName, s.first))
    /\ s.wire = <<>>
    /\ s.pending = <<>>
    /\ ~s.parked

FreshKeysConverge == Finished => s.results = Expected(s.caseName, s.first)
Finishes == <>Finished
=============================================================================
