---- MODULE NativeDrawerKeyOrder ----
EXTENDS Naturals, Sequences, TLC

(*
Action-to-code mapping. The fence and key stamp are #6659's target contract;
the owners below are from the frozen #6446 candidate, not a claim it conforms.

Render             | RenderModel.UI.Builder / StructuredListBuilder and FocusOwner
                   | project the drawer and its keyboard ownership from one intent.
                   | Frontend.Emit.emit_encoded_frame -> Manager.PendingFrame.from_commands
                   | -> OutputPressure admission associates the projection with the
                   | one Port-admitted frame. No drawer change inherits the projection.
StartNative,       | AppKit: CommandDispatcher.install / settleDeliveries call settle.
MacPublish,        | Split synchronous input-visible publication (publishApplied,
MacAck, MacEffects | publish, applyListDrawers and the focus-owner projection) from
                   | anything that can reenter: publish's replay(effects), publication
                   | callbacks and settle's effect loop. In both prepared and fallback
                   | paths, enqueue the successful status between those halves via
                   | FrameCommitAuthority.write / acknowledge. In particular,
                   | EditorFocusPolicy must publish decoded ownership before that
                   | enqueue and run AppKit responder/focus callbacks afterward;
                   | moving just the later core effect loop is not sufficient.
                   | Reentry may send a key before the writer has flushed the ACK.
GtkAck, GtkEffects,| GTK: Connection::deliver calls Shell::handle, queues the status,
GtkPresent         | then runs run_effects and present, then releases the slot. The
                   | frame path is synchronous: dialogs/locations are ignored in
                   | run_effects, and Shell::pump has no GLib iteration or await
                   | between status and present. Synchronous widget signals don't
                   | dispatch keys. The slot alone excludes a second delivery, not input;
                   | reentering GDK key dispatch in this interval would break the fence.
RejectFrame        | Both use the shared core's validation. No projection publishes;
                   | frame_rejected or window_ref_miss settles only matching credit.
CaptureKey,        | EditorNSView.keyDown/sendKeyPress + ProtocolWriter.send/sendCoreStatus;
EnqueueKey         | GTK app's key controller/send_key + IntentSink.key/Connection.send.
                   | A raw callback captures and admits its key on the same UI turn
                   | as observed input, before a frame can publish across it. If AppKit
                   | frame delivery reenters such a callback, leave the existing
                   | ProtocolEventHandoff admission occupied until the callback returns.
                   | Any callback translating a captured physical key into raw input
                   | must honor that turn; independent IME text commits aren't raw keys.
                   | The existing writer FIFO accepts both key and status; a writer
                   | that cannot admit a durable status cannot admit later raw keys.
Receive            | Manager.handle_info Port data -> handle_decoded_event ->
                   | OutputHandler.frame_applied / OutputPressure.acknowledge. Stamp
                   | raw input at ingress from the exact ACKed frame, before broadcast;
                   | the stamp is BEAM-local and distinguishes unowned from an owned
                   | projection whose lookup may miss. Wrong gen/seq, replay and
                   | reject do not promote the attempt. A native key is not 0x89.
SendProbe,         | OutputHandler.issue_reset_probe revokes unwritten work but
NativeReady        | OutputPressure.revoke_frames retains the exact Port-written
                   | flight. While waiting for Ready, Manager may observe that
                   | one frame as input presentation only, on the surviving Port.
                   | No credit, render base, recovery gate or Ready rule changes.
                   | The native ResetProbe handler queues Ready behind older ACKs;
                   | Manager's in-place reset preserves the input display evidence.
                   | Manager.handle_info's exact Port match excludes retired Ports.
FinishWait,        | MingaEditor durable input -> Input.Ordered.admit/drain; completion
Dispatch           | of an earlier wait can change the modal owner before dispatch.
                   | Input.Router/WhichKey and Input.key_sequence_pending? (Vim includes
                   | Describe Key) run first. Then Input.SnapshotDrawer may resolve
                   | against the stamped projection and require its offer to remain
                   | current before using the existing drawer action validator
                   | (SnapshotDrawer.click / allowed?). Remove the
                   | eager native snapshotShortcut / activate_snapshot_shortcut route.
Pointer            | StructuredListView.emit / DrawerActions.send_for_offer emit the
                   | pointer's own displayed offer/action/row on writer acceptance.
                   | GuiActionHandler + SnapshotDrawer.click keep existing authority
                   | checks and FIFO order; neither takes the keyboard path.

This slice refines FrameProtocol's ClientApply/ClientAcknowledge only where
raw input can observe their ordering. Its FIFO collapses writer + live Port;
its bound starts at an acknowledged scene. The live reset slice covers the
ordered Ready handoff and rejects input authority from a retired Port packet.
A new Port starts empty; a Ready alone cannot supply a new drawer projection.
FrameProtocol also models a deliberately dropped result. A sender that silently
drops an applied status and keeps sending raw keys on that same Port would
make attribution impossible; the live writer must admit the durable ACK
before accepting those keys, or close the transport as it already does.
"Displayed" is the toolkit projection at native event capture, not a GPU/WM
scan-out receipt. ModalFSM's PendingExcludesLeader supplies the disjoint Vim
cases: `owner` denotes the higher-priority handler that takes this key (not
which-key visibility). The sidebar admission model supplies the independent
offer/filter alias checks. This slice uses an ordinary pointer row: it neither
changes nor re-proves the special held-row or filter receipt predicates.
*)

CONSTANTS Frontends, InitialViews, Frames, Owners, Waits, MaxInputs, Probes, Fault
VARIABLES native, manager, frame, editor, wire, captures
vars == <<native, manager, frame, editor, wire, captures>>

\* Unowned can be a visible, blurred drawer: pointer hits don't require keyboard focus.
Views == {"unowned", "old-miss", "old-hit", "new-hit"}
PendingOwners == {"describe", "leader", "pending"}
Aim(view) == IF view = "old-hit" THEN <<17, "old-action", 1>> ELSE <<21, "new-action", 2>>
PointerAim(view) == IF view = "new-hit" THEN <<21, "new-action", 2>> ELSE <<17, "old-action", 1>>
OldFrame == <<4, 1>>
NextFrame == <<4, 2>>
NoFrame == [kind |-> "none", id |-> <<0, 0>>, delta |-> "unchanged"]
ProbeEpoch == 2
Status(kind, id, port) == [kind |-> kind, identity |-> id, port |-> port]
LiveStatus(kind, id) == Status(kind, id, "live")
Ready(epoch) == [kind |-> "ready", epoch |-> epoch, port |-> "live"]
ToSet(seq) == {seq[i] : i \in DOMAIN seq}

Init ==
    \E f \in Frontends, v \in InitialViews, w \in Waits, p \in Owners :
      /\ native = [frontend |-> f, shown |-> v, stage |-> "idle", key |-> 0,
                    accepted |-> <<>>, replied |-> FALSE]
      /\ manager = [shown |-> v, last |-> OldFrame, flight |-> FALSE,
                     renderBase |-> OldFrame, probe |-> "none", injected |-> FALSE]
      /\ frame = NoFrame
      /\ editor = [live |-> v, waiting |-> w, owner |-> p, queue |-> <<>>, done |-> <<>>]
      /\ wire = <<>>
      /\ captures = <<>>

ApplyDelta(shown) == IF frame.delta = "unchanged" THEN shown ELSE frame.delta

Render ==
    /\ frame = NoFrame
    /\ \E k \in Frames :
         /\ frame' = [kind |-> k, id |-> NextFrame,
                      delta |-> IF k = "same" THEN "unchanged" ELSE "new-hit"]
         /\ editor' = [editor EXCEPT !.live = IF k = "same" THEN @ ELSE "new-hit"]
    /\ manager' = [manager EXCEPT !.flight = TRUE]
    /\ native' = [native EXCEPT !.stage = "inbound"]
    /\ UNCHANGED <<wire, captures>>

StartNative ==
    /\ native.stage = "inbound"
    /\ native.key = 0 \/ Fault = "overtake-captured-key"
    /\ native' = [native EXCEPT !.stage =
         CASE frame.kind \in {"reject", "miss"} -> "reject"
           [] native.frontend = "macos" -> "mac-publish"
           [] OTHER -> "gtk-ack"]
    /\ UNCHANGED <<manager, frame, editor, wire, captures>>

MacPublish ==
    /\ native.stage = "mac-publish"
    /\ native' = [native EXCEPT !.shown = ApplyDelta(@), !.stage =
         IF Fault = "mac-replay-before-ack" THEN "mac-early-effects" ELSE "mac-ack"]
    /\ UNCHANGED <<manager, frame, editor, wire, captures>>

MacAck ==
    /\ native.stage = "mac-ack"
    /\ wire' = Append(wire, LiveStatus("applied", frame.id))
    /\ native' = [native EXCEPT !.stage = IF Fault = "mac-replay-before-ack" THEN "idle" ELSE "mac-effects"]
    /\ UNCHANGED <<manager, frame, editor, captures>>

MacEffects ==
    /\ native.stage \in {"mac-effects", "mac-early-effects"}
    /\ native' = [native EXCEPT !.stage = IF @ = "mac-early-effects" THEN "mac-ack" ELSE "idle"]
    /\ UNCHANGED <<manager, frame, editor, wire, captures>>

GtkAck ==
    /\ native.stage = "gtk-ack"
    /\ wire' = Append(wire, LiveStatus("applied", frame.id))
    /\ native' = [native EXCEPT !.stage = "gtk-effects"]
    /\ UNCHANGED <<manager, frame, editor, captures>>

GtkEffects ==
    /\ native.stage = "gtk-effects"
    /\ native' = [native EXCEPT !.stage = "gtk-present"]
    /\ UNCHANGED <<manager, frame, editor, wire, captures>>

GtkPresent ==
    /\ native.stage = "gtk-present"
    /\ native' = [native EXCEPT !.shown = ApplyDelta(@), !.stage = "idle"]
    /\ UNCHANGED <<manager, frame, editor, wire, captures>>

RejectFrame ==
    /\ native.stage = "reject"
    /\ wire' = Append(wire, LiveStatus(frame.kind, frame.id))
    /\ native' = [native EXCEPT !.stage = "idle"]
    /\ UNCHANGED <<manager, frame, editor, captures>>

NativeStep == StartNative \/ MacPublish \/ MacAck \/ MacEffects
              \/ GtkAck \/ GtkEffects \/ GtkPresent \/ RejectFrame

SendProbe ==
    /\ Probes
    /\ manager.flight
    /\ manager.probe = "none"
    /\ manager' = [manager EXCEPT !.probe = "waiting"]
    /\ UNCHANGED <<native, frame, editor, wire, captures>>

NativeReady ==
    /\ manager.probe = "waiting"
    /\ native.stage = "idle"
    /\ ~native.replied
    /\ wire' = Append(wire, Ready(ProbeEpoch))
    /\ native' = [native EXCEPT !.replied = TRUE]
    /\ UNCHANGED <<manager, frame, editor, captures>>

\* Model a possible old data envelope delivered to Manager as a merged receive
\* event; its trusted Port tag is not part of its status bytes.
InjectStatus ==
    /\ frame # NoFrame
    /\ ~manager.injected
    /\ \/ \E id \in {<<3, 2>>, <<4, 3>>, OldFrame} :
               wire' = Append(wire, LiveStatus("applied", id))
       \/ (wire' = Append(wire, Status("applied", frame.id, "retired")))
       \/ (manager.last = frame.id /\ wire' = Append(wire, LiveStatus("applied", frame.id)))
       \/ (manager.probe = "waiting" /\ wire' = Append(wire, Ready(ProbeEpoch - 1)))
    /\ manager' = [manager EXCEPT !.injected = TRUE]
    /\ UNCHANGED <<native, frame, editor, captures>>

\* No desktop key callback runs inside the safe commit interval. This is
\* exclusion, not eventual scheduling or a transition that discards a key.
InputTurn == native.stage \in {"idle", "inbound", "mac-effects", "mac-early-effects"}
             \/ (Fault = "gtk-key-inside-presentation" /\ native.stage \in {"gtk-effects", "gtk-present"})
CanCapture == Len(captures) < MaxInputs

CaptureKey ==
    /\ CanCapture
    /\ native.key = 0
    /\ InputTurn
    /\ captures' = Append(captures, [kind |-> "key", view |-> native.shown, at |-> native.stage])
    /\ native' = [native EXCEPT !.key = Len(captures')]
    /\ UNCHANGED <<manager, frame, editor, wire>>

EnqueueKey ==
    /\ native.key # 0
    /\ InputTurn
    /\ wire' = Append(wire, [kind |-> "key", id |-> native.key])
    /\ native' = [native EXCEPT !.key = 0, !.accepted = Append(@, native.key)]
    /\ UNCHANGED <<manager, frame, editor, captures>>

\* Captures is the test oracle, not a wire field. The key packet represents
\* one fixed physical shortcut; the ID only links it to the oracle. Unlike
\* a key, a legitimate click carries the target it got from its actual row.
Pointer ==
    /\ CanCapture
    /\ InputTurn
    /\ captures' = Append(captures, [kind |-> "pointer", view |-> native.shown, at |-> native.stage])
    /\ wire' = Append(wire, [kind |-> "pointer", id |-> Len(captures'), target |-> PointerAim(native.shown)])
    /\ native' = [native EXCEPT !.accepted = Append(@, Len(captures'))]
    /\ UNCHANGED <<manager, frame, editor>>

ReceiveStatus(p) ==
    CASE p.port # "live" /\ Fault # "retired-port-promotes" -> manager
      [] p.kind = "ready" ->
         IF manager.probe = "waiting" /\ p.epoch = ProbeEpoch
         THEN [manager EXCEPT !.probe = "done", !.flight = FALSE, !.renderBase = NoFrame.id]
         ELSE manager
      [] ~manager.flight \/ (p.identity # frame.id /\ Fault # "wrong-status-promotes") -> manager
      [] manager.probe = "waiting" ->
         IF /\ p.kind = "applied" /\ p.identity[1] >= manager.last[1] /\ p.identity[2] > manager.last[2]
            /\ Fault # "blind-during-probe"
         THEN [manager EXCEPT !.last = p.identity, !.shown = ApplyDelta(@)]
         ELSE manager
      [] OTHER -> [manager EXCEPT !.flight = FALSE,
                     !.last = IF p.kind = "applied" THEN p.identity ELSE @,
                     !.renderBase = IF p.kind = "applied" THEN p.identity ELSE @,
                     !.shown = CASE p.kind # "applied" /\ Fault # "reject-promotes" -> @
                                  [] frame.delta = "unchanged" /\ Fault = "no-change-clears-binding" -> "unowned"
                                  [] OTHER -> ApplyDelta(@)]

Receive ==
    /\ wire # <<>>
    /\ LET p == Head(wire) IN
         IF p.kind \in {"key", "pointer"}
         THEN /\ editor' = [editor EXCEPT !.queue = Append(@,
                    [id |-> p.id, kind |-> p.kind, waited |-> editor.waiting,
                     binding |-> IF p.kind = "key" THEN manager.shown ELSE p.target])]
              /\ UNCHANGED manager
         ELSE /\ manager' = ReceiveStatus(p)
              /\ UNCHANGED editor
    /\ wire' = Tail(wire)
    /\ UNCHANGED <<native, frame, captures>>

FinishWait ==
    /\ editor.waiting
    /\ \E p \in Owners : editor' = [editor EXCEPT !.waiting = FALSE, !.owner = p]
    /\ UNCHANGED <<native, manager, frame, wire, captures>>

Route(p) ==
    IF p.kind = "pointer" THEN IF p.binding = PointerAim(editor.live) THEN p.binding ELSE <<"inert">>
    ELSE IF editor.owner # "none" /\ Fault # "drawer-before-modal-owner" THEN <<editor.owner>>
    ELSE LET v == IF Fault = "resolve-against-live-drawer" /\ p.waited /\ manager.last = NextFrame
                  THEN editor.live ELSE p.binding IN
         CASE v = "unowned" -> <<"normal">>
           [] v = "old-miss" \/ v # editor.live -> <<"inert">>
           [] OTHER -> Aim(v)

Dispatch ==
    /\ ~editor.waiting
    /\ editor.queue # <<>>
    /\ LET p == Head(editor.queue) IN
         editor' = [editor EXCEPT !.queue = Tail(@),
                       !.done = Append(@, [id |-> p.id, kind |-> p.kind, view |-> editor.live,
                                           owner |-> editor.owner, waited |-> p.waited, result |-> Route(p)]),
                       !.owner = IF p.kind = "key" THEN "none" ELSE @]
    /\ UNCHANGED <<native, manager, frame, wire, captures>>

Next == Render \/ NativeStep \/ CaptureKey \/ EnqueueKey \/ Pointer \/ InjectStatus
        \/ SendProbe \/ NativeReady \/ Receive \/ FinishWait \/ Dispatch
Spec == Init /\ [][Next]_vars
        /\ WF_vars(NativeStep) /\ WF_vars(NativeReady) /\ WF_vars(EnqueueKey) /\ WF_vars(Receive)
        /\ WF_vars(FinishWait) /\ WF_vars(Dispatch)

Expected(d) ==
    LET view == captures[d.id].view IN
      CASE d.kind = "pointer" -> IF PointerAim(view) = PointerAim(d.view) THEN PointerAim(view) ELSE <<"inert">>
        [] d.owner \in PendingOwners -> <<d.owner>>
        [] view = "unowned" -> <<"normal">>
        [] view \in {"old-hit", "new-hit"} /\ view = d.view -> Aim(view)
        [] OTHER -> <<"inert">>

UsesDisplayedFrame ==
    /\ \A p \in ToSet(editor.queue) : p.kind = "key" => p.binding = captures[p.id].view
    /\ \A d \in ToSet(editor.done) : d.result = Expected(d)
    /\ \A i \in DOMAIN editor.done : editor.done[i].id = native.accepted[i]

StatusKeepsPublication ==
    /\ manager.probe # "waiting" =>
         manager.last = IF ~manager.flight /\ frame.kind \in {"same", "replace"} THEN frame.id ELSE OldFrame
    /\ manager.probe = "waiting" => manager.flight /\ manager.renderBase = OldFrame
    /\ manager.probe = "done" => ~manager.flight /\ manager.renderBase = NoFrame.id

NoLostInput ==
    \A i \in 1..MaxInputs : (i \in DOMAIN captures) ~> (\E d \in ToSet(editor.done) : d.id = i)
====
