----------------------- MODULE SidebarPlacement -----------------------
EXTENDS Naturals, FiniteSets, Sequences
(* #6732 target contract. Paths in sources.txt. Spec checks settled frames.
   Activate/Hide | Sidebar.register, focus, set_visible; SidebarWorkflow.select
   Focus/Cover   | FocusOwner and Input.Router, abstracting ModalFSM.RailKeyOwner
   Fit/Drag      | SidebarSizing.presentedLeadingWidth, SidebarSplitLayout and
                 | GTK surface::panels (two-column allocation to be implemented)
   Encode/Decode | StructuredListBuilder.build_extension_sidebar, StructuredListEncoder.encode,
                 | generated encode_structured_list_placement and StructuredListPlacement::from_wire
   Presented     | stage_structured_list, ActiveSidebarSlot and active_leading_sidebar
   Selection     | StructuredListView and GTK DrawerActions via Sidebar.Offers
   Relocate      | Sidebar.register(:config, ...) and SidebarWorkflow.apply_selection
   Resize        | accepted pre-sidebar capacity only (proposed native report)
   PairStep      | OutputPressure.acknowledge and OutputHandler.frame_applied
                 | install ExtensionSurfaces bindings; GuiActionHandler and
                 | Sidebar.Offers resolve clicks. SidebarAdmission owns ACK races.
*)
CONSTANT Fault
VARIABLES slots, target, covered, room, configEdge, receipt
layout == <<slots, target, covered, room, configEdge>>
vars == <<layout, receipt>>
Sides == {"left", "right"}
Other(e) == IF e = "left" THEN "right" ELSE "left"
Empty == [id |-> 0, width |-> 2, row |-> 0]
Init == /\ slots = [e \in Sides |-> Empty]
        /\ target = "editor" /\ covered = FALSE /\ room = 4
        /\ configEdge \in Sides /\ receipt = 0

\* Two resident providers and one mobile trusted-config contribution.
Resident(e) == IF e = "left" THEN 1 ELSE 2
AtEdge(e, placement) == {Resident(e)} \cup (IF e = placement THEN {3} ELSE {})
Candidates(e) == AtEdge(e, configEdge)
Relocate ==
    LET src == configEdge
        dst == Other(src)
        displaced == slots[src].id = 3
        occupied == slots[dst].id # 0
    IN /\ configEdge' = dst
       /\ slots' = [slots EXCEPT
              ![src].id = IF displaced THEN Resident(src) ELSE @,
              ![src].row = IF displaced THEN 1 ELSE @,
              ![dst].id = IF occupied /\ Fault # "evict" THEN @ ELSE 3,
              ![dst].row = IF occupied THEN @ ELSE 1]
       /\ target' = IF displaced /\ target = src THEN "editor" ELSE target
       /\ UNCHANGED <<covered, room>>
Open == {e \in Sides : slots[e].id # 0}
\* room counts minimum rail widths AFTER protecting the content allocation.
FitPriority == IF target \in Open THEN target ELSE IF "left" \in Open THEN "left" ELSE "right"
Fit == IF room >= Cardinality(Open) THEN Open ELSE IF room = 0 THEN {} ELSE {FitPriority}
Owner == IF covered THEN "modal" ELSE IF target \in Fit THEN target ELSE "editor"
\* Native clients see the committed owner and fitted sides, not the saved target.
SurplusPriority == CASE Fault = "savedWidth" -> FitPriority
                     [] Owner \in Fit -> Owner
                     [] "left" \in Fit -> "left"
                     [] OTHER -> "right"
Spare == room - Cardinality(Fit)
Extra(e) == IF e \in Fit THEN slots[e].width - 1 ELSE 0
Width(e) == IF e \notin Fit THEN 0 ELSE
            IF Extra(e) = 0 \/ Spare = 0 \/ (e # SurplusPriority /\ Spare <= Extra(SurplusPriority)) THEN 1 ELSE 2

\* One spare unit: right wins only while it actually owns the keyboard.
SurplusOrder == (Fit = Sides /\ room = 3 /\ slots["left"].width = 2 /\ slots["right"].width = 2)
    => <<Width("left"), Width("right")>> =
       (IF ~covered /\ target = "right" THEN <<1, 2>> ELSE <<2, 1>>)

Activate(e, i) ==
    /\ i \in Candidates(e)
    /\ slots' = [slots EXCEPT ![e].id = i, ![e].row = IF slots[e].id = i THEN @ ELSE 1]
    /\ target' = e /\ UNCHANGED <<covered, room, configEdge>>
Hide(e) ==
    /\ e \in Open
    /\ slots' = [slots EXCEPT ![e].id = 0, ![e].row = 0]
    /\ target' = IF target = e THEN "editor" ELSE target
    /\ UNCHANGED <<covered, room, configEdge>>
Selection(e) ==
    /\ e \in Fit /\ ~covered
    /\ slots' = [slots EXCEPT ![e].row = 3 - @]
    /\ UNCHANGED <<target, covered, room, configEdge>>
Drag(e) ==
    /\ e \in Fit /\ ~covered
    /\ slots' = [slots EXCEPT ![IF Fault = "shared" THEN Other(e) ELSE e].width = 3 - @]
    /\ UNCHANGED <<target, covered, room, configEdge>>
Focus == /\ target' \in Fit \cup {"editor"} /\ ~covered
         /\ UNCHANGED <<slots, covered, room, configEdge>>
Cover == /\ covered' = ~covered /\ UNCHANGED <<slots, target, room, configEdge>>
Resize == /\ room' \in 0..4 /\ UNCHANGED <<slots, target, covered, configEdge>>
Next == /\ UNCHANGED receipt
        /\ (Focus \/ Cover \/ Resize \/ Relocate \/
            (\E e \in Sides : Hide(e) \/ Selection(e) \/ Drag(e) \/ (\E i \in Candidates(e) : Activate(e,i))))
Spec == Init /\ [][Next]_vars

Encode(e) == IF e = "left" THEN 1 ELSE 3
Decode(client, p, i) == IF client = "gtk" /\ Fault = "byId" THEN IF i % 2 = 1 THEN "left" ELSE "right"
                       ELSE CASE p = 1 -> "left" [] p = 3 -> "right" [] OTHER -> "invalid"
Presented(client,e) == {s \in Fit : Decode(client, Encode(s), slots[s].id) = e}
Agreement == \A client \in {"mac", "gtk"}, e \in Sides :
                 Presented(client,e) = (IF e \in Fit THEN {e} ELSE {})
Focused == {e \in Fit : ~covered /\ (e = target \/ (Fault = "dual" /\ target \in Fit /\ Fit = Sides))}
SingleOwner == /\ target \in Open \cup {"editor"}
               /\ Focused = (IF Owner \in Sides THEN {Owner} ELSE {})
Bounds == /\ Width("left") + Width("right") <= room
          /\ Cardinality(Fit) = (IF room < Cardinality(Open) THEN room ELSE Cardinality(Open))
          /\ (target \in Open /\ room > 0 => target \in Fit)
          /\ \A e \in Sides : /\ Width(e) \in 0..slots[e].width
                               /\ (Width(e) > 0 <=> e \in Fit)
                               /\ (room >= 4 /\ e \in Open => Width(e) = slots[e].width)
Isolation == [][\A e \in Sides :
    (Hide(e) \/ Selection(e) \/ Drag(e) \/ (\E i \in Candidates(e) : Activate(e,i)))
        => slots'[Other(e)] = slots[Other(e)]]_vars
PassiveMove == [][Relocate =>
    LET src == configEdge
        dst == Other(src)
    IN /\ 3 \in AtEdge(dst, configEdge') /\ 3 \notin AtEdge(src, configEdge')
       /\ (slots[dst].id # 0 => slots'[dst] = slots[dst])
       /\ (slots[src].id # 3 => slots'[src] = slots[src])
       /\ (slots[src].id = 3 => slots'[src].id = Resident(src))
       /\ (slots[src].id = 3 /\ target = src => target' = "editor")]_vars

\* PairSpec: one connection, enabled pointer targets, no cover. Exact ACKs
\* only. Each provider appears once, so its one offer doubles as incarnation.
Binding(i) == [provider |-> i, item |-> i + 10, packet |-> <<7, <<501, 503, 502>>[i], "visit", 1>>]
Live == {Binding(slots[e].id) : e \in Fit}
Frame(n) == [generation |-> 1, seq |-> n, bindings |-> Live]
Ack(frame, n) == IF frame.generation = 1 /\ frame.seq = n THEN frame.bindings ELSE {}
Invoke(packet) == {<<b.provider, b.item>> : b \in
    {v \in receipt.ack \cap Live : v.packet = packet \/
       (Fault = "retarget" /\ packet = Binding(3).packet /\ v = Binding(2))}}
PairInit == /\ configEdge = "right" /\ target = "right" /\ covered = FALSE /\ room = 4
            /\ slots = [e \in Sides |-> [id |-> IF e = "left" THEN 1 ELSE 3, width |-> 2, row |-> 1]]
            /\ receipt = [step |-> 0, flight |-> Frame(1), ack |-> {}, held |-> <<>>, calls |-> <<>>]
PairStep ==
    LET n == receipt.step IN
    CASE n \in {0, 4} ->
           /\ UNCHANGED layout
           /\ LET installed == Ack(receipt.flight, IF n = 0 THEN 1 ELSE 2) IN
              receipt' = [receipt EXCEPT !.step = n + 1,
                 !.ack = IF Fault = "losePeer" /\ n = 4 THEN installed \ {Binding(1)} ELSE installed]
      [] n = 1 -> /\ UNCHANGED layout
                  /\ receipt' = [receipt EXCEPT !.step = 2, !.held = Binding(slots["right"].id).packet,
                       !.calls = <<Invoke(Binding(1).packet), Invoke(Binding(3).packet)>>]
      [] n = 2 -> /\ Relocate /\ receipt' = [receipt EXCEPT !.step = 3]
      [] n = 3 -> /\ UNCHANGED layout
                  /\ receipt' = [receipt EXCEPT !.step = 4, !.flight = Frame(2)]
      [] n = 5 -> /\ UNCHANGED layout
                  /\ receipt' = [receipt EXCEPT !.step = 6,
                       !.calls = @ \o <<Invoke(receipt.held), Invoke(Binding(1).packet), Invoke(Binding(2).packet)>>]
      [] OTHER -> UNCHANGED vars
PairSpec == PairInit /\ [][PairStep]_vars /\ WF_vars(PairStep)
PairComplete == <>(receipt.step = 6 /\ receipt.calls =
    <<{<<1,11>>}, {<<3,13>>}, {}, {<<1,11>>}, {<<2,12>>}>>)
=======================================================================
