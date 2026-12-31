---- MODULE NativeDrawerKeyOrder ----
EXTENDS Naturals, Sequences, TLC

(*
Action-to-code mapping. The fence and key stamp are #6659's target contract;
the owners below are from the frozen #6446 candidate, not a claim it conforms.

Render             | RenderModel.UI.Builder / StructuredListBuilder and FocusOwner
                   | project the drawer and its keyboard ownership from one intent.
                   | Frontend.Emit.emit_encoded_frame -> Manager.PendingFrame.from_commands
                   | -> OutputPressure admission associates the projection with the
                   | one Port-admitted frame. An omitted drawer command inherits it;
                   | StructuredListEncoder can instead update selected_id with
                   | replace_rows = 0 under the same offer and resident rows.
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
RestartManager,    | Manager.start_port(:connected) opens the inherited fd and
Reconnect          | probes without a prior flight; AppKit retains its projection.
                   | Supervisor's rest_for_one restarts the downstream Editor too;
                   | Ready reports dimensions/capabilities and the epoch, not a drawer.
                   | CommandDispatcher.replaceConnection/GUIState.resetProtocolConnection
                   | clear AppKit's projection on true transport replacement. But
                   | Manager.start_port(:connected) and ready_origin :new_connection
                   | do not prove which attachment this is. Either connected
                   | startup has unknown evidence until an exact applied ACK.
                   | Manager knows a freshly spawned GTK child has empty chrome.
EnableMacInput     | On true AppKit replacement, EditorNSView.invalidateConnection
                   | rejects user input and beginHandshake only installs a handshake
                   | encoder. MingaApp.installStartupFrameCallback installs the raw
                   | encoder on first publication. That callback is in MacEffects,
                   | after ACK enqueue in the target fence. On a surviving socket
                   | this gate never closes merely because Manager restarted.
StartOwner,        | Earlier input in the new Editor can open a modal sequence; no
FinishWait,        | pending sequence is inherited from a crashed Editor. Completion
Dispatch           | of an Ordered wait can also change the owner before dispatch.
                   | Input.Router/WhichKey and Vim Describe Key take the next key
                   | before drawer arbitration and keep ownership on a prefix.
                   | Ctrl-G keeps its existing interrupt route. A confirmed unowned
                   | key follows its usual route. Unknown evidence neither grants
                   | a drawer action nor implies normal fallback for an ambiguous
                   | drawer key. Input.Router's drawer path must resolve against the
                   | stamped projection and validate its original offer/action/row,
                   | not the current selection. Native keys must not take the
                   | eager snapshotShortcut / activate_snapshot_shortcut route.
Pointer            | StructuredListView.emit / DrawerActions.send_for_offer emit the
                   | pointer's own displayed offer/action/row on writer acceptance.
                   | GuiActionHandler delegates to the drawer workflows' click/4
                   | (Extensions, Hosts, MCP Setup, Tools). Pointer packets keep
                   | those checks and FIFO order; they are not keyboard input.

The #6446 implementation moves drawer key routing to Input.SnapshotDrawer
and shared action validation to Shell.Traditional.SnapshotDrawer. These
modules are not source-list entries until their files exist.

This slice refines FrameProtocol's ClientApply/ClientAcknowledge only where
raw input can observe their ordering. Its FIFO collapses writer + live Port;
its bound starts at an acknowledged scene, or models one startup handshake
after at most one Manager/transport replacement. On a surviving socket, the
new Manager and Editor can see identical Ready and raw key bytes whether
AppKit retained a focused drawer with no eligible action or was unowned.
Neither process can choose ordinary routing from that evidence. Retire only
ambiguous drawer attempts in that interval (including after Ready), until the
first exact applied keyframe.
On that surviving socket, leave the raw path open: proven pending owners and
independent routes such as Ctrl-G still run. On true AppKit replacement, the
existing startup gate admits no raw packet until the first committed frame's
callback; its ACK is ahead of the first accepted key even if still buffered.
A freshly spawned GTK child is independently known empty. No new startup
gate, first-attachment flag or wire field is required.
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

CONSTANTS Frontends, InitialViews, Frames, Owners, Waits, MaxInputs, Recovery, Fault
VARIABLES native, manager, frame, editor, wire, captures
vars == <<native, manager, frame, editor, wire, captures>>

\* A blurred drawer can still receive actual clicks; an empty projection has no rows.
Unowned(view) == view \in {"unowned", "empty"}
PendingOwners == {"describe", "leader", "pending"}
PrefixLen(owner) == IF owner \in {"describe", "leader"} THEN 2 ELSE IF owner = "pending" THEN 1 ELSE 0
RowA == <<17, "old-action", 1>>
RowB == <<17, "old-action", 2>>
NewRow == <<21, "new-action", 2>>
Aim(view) == CASE view = "old-hit" -> RowA
                  [] view = "old-selection" -> RowB
                  [] OTHER -> NewRow
Offered(view) == CASE view = "empty" -> {}
                      [] view = "new-hit" -> {NewRow}
                      [] OTHER -> {RowA, RowB}
PointerAim(view) == IF view = "new-hit" THEN NewRow ELSE RowA
AppliedFrameKinds == {"same", "selection", "replace", "clear"}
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
                    accepted |-> <<>>, replied |-> FALSE, inputEnabled |-> TRUE]
      /\ manager = [shown |-> v, last |-> OldFrame, flight |-> FALSE, origin |-> "steady",
                     renderBase |-> OldFrame, probe |-> "none", injected |-> FALSE]
      /\ frame = NoFrame
      /\ editor = [live |-> v, waiting |-> w, owner |-> p, remaining |-> PrefixLen(p),
                    queue |-> <<>>, done |-> <<>>]
      /\ wire = <<>>
      /\ captures = <<>>

ApplyDelta(shown) == IF frame.delta = "unchanged" THEN shown ELSE frame.delta
AwaitingReady == manager.probe \in {"waiting", "restart"}
InitialIdentity == IF manager.origin = "steady" THEN OldFrame ELSE NoFrame.id
ConnectedStartup == manager.origin \in {"restart", "connected-fresh"}
KnownInputView == ~ConnectedStartup \/ manager.last # NoFrame.id

Render ==
    /\ frame = NoFrame
    /\ ~AwaitingReady
    /\ \E k \in Frames :
         /\ k = "selection" => editor.live = "old-hit"
         /\ manager.origin # "steady" => k \in {"replace", "clear", "reject"}
         /\ LET delta == CASE k = "same" -> "unchanged"
                             [] k = "selection" -> "old-selection"
                             [] k = "clear" -> "empty"
                             [] OTHER -> "new-hit"
            IN /\ frame' = [kind |-> k, id |-> NextFrame, delta |-> delta]
               /\ editor' = [editor EXCEPT !.live = IF k = "same" THEN @ ELSE delta]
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

EnableMacInput ==
    /\ native.stage \in {"mac-effects", "mac-early-effects"}
    /\ ~native.inputEnabled
    /\ native' = [native EXCEPT !.inputEnabled = TRUE]
    /\ UNCHANGED <<manager, frame, editor, wire, captures>>

MacEffects ==
    /\ native.stage \in {"mac-effects", "mac-early-effects"}
    /\ native.inputEnabled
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

NativeStep == StartNative \/ MacPublish \/ MacAck \/ EnableMacInput \/ MacEffects
              \/ GtkAck \/ GtkEffects \/ GtkPresent \/ RejectFrame

SendProbe ==
    /\ "probe" \in Recovery
    /\ manager.flight
    /\ manager.probe = "none"
    /\ manager' = [manager EXCEPT !.probe = "waiting"]
    /\ UNCHANGED <<native, frame, editor, wire, captures>>

StartReplacement ==
    /\ frame = NoFrame
    /\ manager.probe = "none"
    /\ captures = <<>>
    /\ wire = <<>>

RestartManager ==
    /\ "restart" \in Recovery
    /\ native.frontend = "macos"
    /\ StartReplacement
    /\ manager' = [manager EXCEPT !.shown = "unknown", !.last = NoFrame.id,
                     !.renderBase = NoFrame.id, !.probe = "restart", !.origin = "restart"]
    /\ editor' = [editor EXCEPT !.live = "empty", !.owner = "none", !.remaining = 0, !.waiting = FALSE]
    /\ UNCHANGED <<native, frame, wire, captures>>

Reconnect ==
    /\ "reconnect" \in Recovery
    /\ StartReplacement
    /\ LET spawned == native.frontend = "gtk" IN
         /\ manager' = [manager EXCEPT !.shown = IF spawned THEN "empty" ELSE "unknown",
                          !.last = NoFrame.id, !.renderBase = NoFrame.id, !.probe = "restart",
                          !.origin = IF spawned THEN "reconnect" ELSE "connected-fresh"]
         /\ native' = [native EXCEPT !.shown = "empty", !.replied = spawned, !.inputEnabled = spawned]
         /\ wire' = IF spawned THEN <<Ready(ProbeEpoch)>> ELSE <<>>
    /\ editor' = [editor EXCEPT !.live = "empty", !.owner = "none", !.remaining = 0, !.waiting = FALSE]
    /\ UNCHANGED <<frame, captures>>

NativeReady ==
    /\ AwaitingReady
    /\ native.stage = "idle"
    /\ ~native.replied
    /\ wire' = Append(wire, Ready(ProbeEpoch))
    /\ native' = [native EXCEPT !.replied = TRUE]
    /\ UNCHANGED <<manager, frame, editor, captures>>

\* Model a possible old data envelope delivered to Manager as a merged receive
\* event; its trusted Port tag is not part of its status bytes.
InjectStatus ==
    /\ frame # NoFrame \/ manager.origin # "steady"
    /\ ~manager.injected
    /\ \/ \E id \in {<<3, 2>>, <<4, 3>>, OldFrame} :
               wire' = Append(wire, LiveStatus("applied", id))
       \/ (manager.origin \in {"reconnect", "connected-fresh"}
           /\ wire' = Append(wire, Status("applied", NextFrame, "retired")))
       \/ (frame # NoFrame /\ manager.last = frame.id /\ wire' = Append(wire, LiveStatus("applied", frame.id)))
       \/ (AwaitingReady /\ wire' = Append(wire, Ready(ProbeEpoch - 1)))
    /\ manager' = [manager EXCEPT !.injected = TRUE]
    /\ UNCHANGED <<native, frame, editor, captures>>

\* The existing startup gate is independent of commit-turn exclusion. Once
\* enabled, the commit turn excludes reentry; it does not discard a raw key.
InputTurn ==
    /\ native.inputEnabled
    /\ \/ native.stage \in {"idle", "inbound", "mac-effects", "mac-early-effects"}
       \/ (Fault = "gtk-key-inside-presentation" /\ native.stage \in {"gtk-effects", "gtk-present"})
CanCapture == Len(captures) < MaxInputs

CaptureKey ==
    /\ CanCapture
    /\ native.key = 0
    /\ InputTurn
    /\ \E key \in IF Recovery \cap {"restart", "reconnect"} # {} THEN {"candidate", "interrupt"} ELSE {"candidate"} :
          captures' = Append(captures, [kind |-> "key", key |-> key, view |-> native.shown, at |-> native.stage])
    /\ native' = [native EXCEPT !.key = Len(captures')]
    /\ UNCHANGED <<manager, frame, editor, wire>>

EnqueueKey ==
    /\ native.key # 0
    /\ InputTurn
    /\ wire' = Append(wire, [kind |-> "key", id |-> native.key, key |-> captures[native.key].key])
    /\ native' = [native EXCEPT !.key = 0, !.accepted = Append(@, native.key)]
    /\ UNCHANGED <<manager, frame, editor, captures>>

\* Captures is the test oracle, not a wire field. The key packet represents
\* one fixed physical shortcut; the ID only links it to the oracle. Unlike
\* a key, a legitimate click carries the target it got from its actual row.
Pointer ==
    /\ CanCapture
    /\ InputTurn
    /\ native.frontend # "gtk" \/ native.key = 0
    /\ native.shown # "empty"
    /\ captures' = Append(captures, [kind |-> "pointer", view |-> native.shown, at |-> native.stage])
    /\ wire' = Append(wire, [kind |-> "pointer", id |-> Len(captures'), target |-> PointerAim(native.shown)])
    /\ native' = [native EXCEPT !.accepted = Append(@, Len(captures'))]
    /\ UNCHANGED <<manager, frame, editor>>

ReceiveStatus(p) ==
    CASE p.port # "live" /\ Fault # "retired-port-promotes" -> manager
      [] p.kind = "ready" ->
         IF AwaitingReady /\ p.epoch = ProbeEpoch
         THEN [manager EXCEPT !.probe = "done", !.flight = FALSE, !.renderBase = NoFrame.id,
                 !.shown = IF @ = "unknown" /\ Fault = "ready-is-unowned" THEN "empty" ELSE @]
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
                     known |-> KnownInputView, key |-> IF p.kind = "key" THEN p.key ELSE "pointer",
                     binding |-> IF p.kind = "key" THEN manager.shown ELSE p.target])]
              /\ UNCHANGED manager
         ELSE /\ manager' = ReceiveStatus(p)
              /\ UNCHANGED editor
    /\ wire' = Tail(wire)
    /\ UNCHANGED <<native, frame, captures>>

\* An earlier independent command can establish a prefix in the new Editor.
StartOwner ==
    /\ ConnectedStartup
    /\ manager.probe = "done"
    /\ captures = <<>>
    /\ editor.owner = "none"
    /\ \E p \in Owners \cap PendingOwners :
         editor' = [editor EXCEPT !.owner = p, !.remaining = PrefixLen(p)]
    /\ UNCHANGED <<native, manager, frame, wire, captures>>

FinishWait ==
    /\ editor.waiting
    /\ \E p \in Owners : editor' = [editor EXCEPT !.waiting = FALSE, !.owner = p, !.remaining = PrefixLen(p)]
    /\ UNCHANGED <<native, manager, frame, wire, captures>>

Route(p) ==
    CASE p.kind = "pointer" -> IF p.binding \in Offered(editor.live) THEN p.binding ELSE <<"inert">>
      [] p.key = "interrupt" -> <<"normal">>
      [] /\ editor.owner # "none" /\ Fault # "drawer-before-modal-owner"
         /\ ~(Fault = "lose-prefix-owner" /\ PrefixLen(editor.owner) = 2 /\ editor.remaining = 1)
         -> <<editor.owner>>
      [] OTHER ->
         LET v == IF Fault = "resolve-against-live-drawer" /\ p.waited /\ manager.last = NextFrame
                  THEN editor.live ELSE p.binding
         IN CASE Unowned(v) -> <<"normal">>
              [] v \in {"unknown", "old-miss"} \/ Unowned(editor.live)
                 \/ Aim(v) \notin Offered(editor.live) -> <<"inert">>
              [] OTHER -> Aim(v)

Dispatch ==
    /\ ~editor.waiting
    /\ editor.queue # <<>>
    /\ LET p == Head(editor.queue) IN
         editor' = [editor EXCEPT !.queue = Tail(@),
                       !.done = Append(@, [id |-> p.id, kind |-> p.kind, view |-> editor.live,
                                           owner |-> editor.owner, remaining |-> editor.remaining,
                                           waited |-> p.waited, known |-> p.known, key |-> p.key, result |-> Route(p)]),
                       !.owner = IF p.kind = "key" /\ (editor.remaining = 1 \/ p.key = "interrupt") THEN "none" ELSE @,
                       !.remaining = CASE p.key = "interrupt" -> 0
                                        [] p.kind = "key" /\ @ > 0 -> @ - 1
                                        [] OTHER -> @]
    /\ UNCHANGED <<native, manager, frame, wire, captures>>

Next == Render \/ NativeStep \/ CaptureKey \/ EnqueueKey \/ Pointer \/ InjectStatus
        \/ SendProbe \/ RestartManager \/ Reconnect \/ NativeReady \/ Receive
        \/ StartOwner \/ FinishWait \/ Dispatch
Spec == Init /\ [][Next]_vars
        /\ WF_vars(NativeStep) /\ WF_vars(NativeReady) /\ WF_vars(EnqueueKey) /\ WF_vars(Receive)
        /\ WF_vars(FinishWait) /\ WF_vars(Dispatch)

Expected(d) ==
    LET view == captures[d.id].view IN
      CASE d.kind = "pointer" -> IF PointerAim(view) \in Offered(d.view) THEN PointerAim(view) ELSE <<"inert">>
        [] d.key = "interrupt" -> <<"normal">>
        [] d.owner \in PendingOwners -> <<d.owner>>
        [] ~d.known -> <<"inert">>
        [] Unowned(view) -> <<"normal">>
        [] view \in {"old-hit", "old-selection", "new-hit"} /\ ~Unowned(d.view)
           /\ Aim(view) \in Offered(d.view) -> Aim(view)
        [] OTHER -> <<"inert">>

UsesDisplayedFrame ==
    /\ \A p \in ToSet(editor.queue) : p.kind = "key" =>
         p.binding = IF p.known THEN captures[p.id].view ELSE "unknown"
    /\ \A d \in ToSet(editor.done) : d.result = Expected(d)
    /\ \A i \in DOMAIN editor.done : editor.done[i].id = native.accepted[i]

StatusKeepsPublication ==
    /\ ~AwaitingReady =>
         manager.last = IF ~manager.flight /\ frame.kind \in AppliedFrameKinds THEN frame.id ELSE InitialIdentity
    /\ manager.probe = "restart" => ~manager.flight /\ manager.last = NoFrame.id
    /\ manager.probe = "waiting" => manager.flight /\ manager.renderBase = OldFrame
    /\ manager.probe = "done" /\ manager.origin = "steady" =>
         ~manager.flight /\ manager.renderBase = NoFrame.id

\* The writer may still hold the ACK when the callback first enables keys.
FreshAppKitInputFollowsAck ==
    (manager.origin = "connected-fresh" /\ native.inputEnabled) =>
      (frame.kind \in AppliedFrameKinds /\
       (manager.last = frame.id \/ LiveStatus("applied", frame.id) \in ToSet(wire)))

NoLostInput ==
    \A i \in 1..MaxInputs : (i \in DOMAIN captures) ~> (\E d \in ToSet(editor.done) : d.id = i)
====
