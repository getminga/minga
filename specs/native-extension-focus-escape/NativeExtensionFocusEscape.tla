----------------------- MODULE NativeExtensionFocusEscape -----------------------
EXTENDS Naturals, Sequences

CONSTANTS Defect, Scenarios
VARIABLE s
vars == <<s>>

(* Press | Native EditorFocusPolicy / PopoverCardView / StructuredListView and GTK app / panels / IntentSink capture one ordered key and remember the responder occurrence, committed offer and key input sequence.
 * Move | The focus producers notify the Editor of a new occurrence or offer. FIFO observation is checked in NativeExtensionCardFocus.
 * Drain | Input.Ordered dispatches through MingaEditor and Input.Router. Pending input claims Escape first. Only unclaimed Escape on the captured, still-current host path can release it.
 * Frame | The popover or structured list builder projects host focus for the matching offer. Emit correlates commit_frame with the input sequence. FrameProtocol checks commit and rejection.
 * Publish | CommandDispatcher / EditorFocusPolicy on macOS and the GTK committed-frame present path compare the input sequence and current local responder before moving it to the editor.
 *)

Scope(kind, offer, owner) == [kind |-> kind, offer |-> offer, owner |-> owner]
NoFocus == Scope("editor", 0, 0)
Frame(seq, scope, focused) == [seq |-> seq, kind |-> scope.kind, offer |-> scope.offer, focused |-> focused]
SameOffer(left, right) == left.kind = right.kind /\ left.offer = right.offer
MoveCases == {"before-drain", "late-reentry", "late-renewal", "late-other-surface"}
PendingCases == {"pending-then-idle", "pending-rapid"}
WrongFrames == {"wrong-frame-class", "wrong-frame-offer", "missing-frame-offer"}

Init ==
    \E scenario \in Scenarios, kind \in {"card", "rail"}:
      LET initial == Scope(kind, 1, 1)
      IN s = [scenario |-> scenario, native |-> initial, host |-> initial,
              moved |-> FALSE, parked |-> TRUE, pendingOwner |-> scenario \in PendingCases,
              sent |-> 0, drained |-> 0, decided |-> 0, captured |-> NoFocus,
              reply |-> Frame(0, NoFocus, FALSE), oldPublished |-> FALSE, rejected |-> FALSE, wrongPublished |-> FALSE,
              releases |-> <<>>, invalidRelease |-> FALSE]

Escapes == IF s.scenario \in PendingCases THEN 2 ELSE 1

(* Presses enqueue separately. The rapid scenario allows both before any result is committed. *)
Press ==
    /\ s.sent < Escapes
    /\ s.sent = s.decided \/ (s.scenario = "pending-rapid" /\ s.sent = 1 /\ s.native = s.captured)
    /\ s' = [s EXCEPT !.sent = @ + 1, !.captured = s.native]

Move ==
    /\ s.scenario \in MoveCases /\ ~s.moved /\ s.sent = 1
    /\ IF s.scenario = "before-drain" THEN s.drained = 0 ELSE s.drained = 1
    /\ LET kind == s.native.kind
           next == CASE s.scenario = "late-renewal" -> Scope(kind, 2, s.native.owner)
                     [] s.scenario = "late-other-surface" -> Scope(IF kind = "rail" THEN "card" ELSE "rail", 1, 2)
                     [] OTHER -> Scope(kind, 1, 2)
       IN s' = [s EXCEPT !.moved = TRUE, !.native = next, !.host = next]

Resume ==
    /\ s.parked /\ s.sent > 0
    /\ s' = [s EXCEPT !.parked = FALSE]

Drain ==
    /\ ~s.parked /\ s.drained < s.sent
    /\ s.scenario # "before-drain" \/ s.moved
    /\ s.scenario # "old-frame" \/ s.oldPublished
    /\ LET pendingClaims == s.pendingOwner /\ Defect # "release-before-pending"
           release == ~pendingClaims /\ (s.host = s.captured \/ Defect = "release-replacement")
           next == IF release THEN NoFocus ELSE s.host
           seq == s.drained + 1
       IN s' = [s EXCEPT !.drained = seq, !.pendingOwner = FALSE,
                        !.host = next, !.reply = Frame(seq, s.captured, SameOffer(next, s.captured))]

StillCurrent ==
    /\ s.native.kind = s.captured.kind
    /\ s.native.offer = s.captured.offer \/ Defect = "ignore-renewed-offer"
    /\ s.native.owner = s.captured.owner \/ Defect = "ignore-native-occurrence"

Publish(frame, committed) ==
    LET correlated == frame.seq >= s.sent
        acceptedSeq == IF Defect = "require-exact-echo" THEN frame.seq = s.sent ELSE correlated
        applyFrame == committed \/ Defect = "apply-rejection"
        named == SameOffer(frame, s.captured)
        release == applyFrame /\ (acceptedSeq \/ Defect = "unrelated-frame")
                   /\ (named \/ Defect = "ignore-frame-offer") /\ ~frame.focused /\ StillCurrent
        illegal == ~committed \/ ~correlated \/ ~named \/ s.native # s.captured
                   \/ (s.scenario = "pending-then-idle" /\ s.sent = 1)
    IN IF release
       THEN [s EXCEPT !.native = NoFocus, !.releases = Append(@, s.sent), !.invalidRelease = @ \/ illegal]
       ELSE s

OldFrame ==
    /\ s.scenario = "old-frame" /\ s.sent = 1 /\ s.drained = 0 /\ ~s.oldPublished
    /\ s' = [Publish(Frame(0, s.captured, FALSE), TRUE) EXCEPT !.oldPublished = TRUE]

WrongSnapshot ==
    /\ s.scenario \in WrongFrames /\ s.drained = 1 /\ ~s.wrongPublished
    /\ LET kind == s.captured.kind
           other == IF kind = "rail" THEN "card" ELSE "rail"
           scope == CASE s.scenario = "wrong-frame-class" -> Scope(other, s.captured.offer, 0)
                      [] s.scenario = "wrong-frame-offer" -> Scope(kind, s.captured.offer + 1, 0)
                      [] OTHER -> NoFocus
       IN s' = [Publish(Frame(s.sent, scope, FALSE), TRUE) EXCEPT !.wrongPublished = TRUE]

Reject ==
    /\ s.scenario = "rejected-frame" /\ s.drained = 1 /\ ~s.rejected
    /\ s' = [Publish(s.reply, FALSE) EXCEPT !.rejected = TRUE]

LaterInput ==
    /\ s.scenario = "coalesced-frame" /\ s.drained = 1 /\ s.reply.seq = s.drained
    /\ s' = [s EXCEPT !.reply.seq = @ + 1]

Commit ==
    /\ s.decided < s.drained
    /\ s.scenario \notin MoveCases \/ s.moved
    /\ s.scenario # "rejected-frame" \/ s.rejected
    /\ s.scenario \notin WrongFrames \/ s.wrongPublished
    /\ s.scenario # "coalesced-frame" \/ s.reply.seq > s.drained
    /\ s.scenario # "pending-rapid" \/ s.drained = Escapes
    /\ s' = [Publish(s.reply, TRUE) EXCEPT !.decided = s.drained]

Next == Press \/ Move \/ Resume \/ Drain \/ OldFrame \/ WrongSnapshot \/ Reject \/ LaterInput \/ Commit
Spec == Init /\ [][Next]_vars /\ WF_vars(Next)

NoPrematureOrStaleRelease ==
    /\ ~s.invalidRelease
    /\ (s.scenario \in PendingCases /\ s.drained = 1) => (~s.pendingOwner /\ s.host = s.captured)
Finished == s.decided = Escapes
ExpectedReleases ==
    CASE s.scenario \in MoveCases -> <<>>
      [] s.scenario \in PendingCases -> <<2>>
      [] OTHER -> <<1>>
EscapeSettled == Finished =>
    /\ s.releases = ExpectedReleases
    /\ IF s.scenario \in MoveCases THEN s.host = s.native /\ s.native # NoFocus
       ELSE s.host = NoFocus /\ s.native = NoFocus
Finishes == <>Finished
===============================================================================
