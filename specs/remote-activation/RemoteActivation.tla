-------------------------- MODULE RemoteActivation --------------------------
EXTENDS Naturals, Sequences, FiniteSets

(***************************************************************************
Action                         Source boundary (target rules, #6467/#6470)
LocalStep boot                 Minga.CLI.main, maybe_start_configured_distribution;
                               Minga.Services.Independent.init; Distribution.ConnectionManager.init
LocalStep restore              MingaEditor.Session.Recovery.recover_conversations;
                               Handlers.SessionRestore.surviving_layout
LocalStep edit/save/quit       Minga.Buffer.Process.apply_edit, save;
                               MingaEditor.Commands.BufferManagement.execute
Lookup, LookupDone, Repoint    Minga.Distribution.Config.load, upsert
Grant, Start, Dial             Minga.Distribution.ConnectionManager.connect_to_server,
                               start_connect_task, run_connect; CLI.start_node_if_needed
ImplicitSend                   MingaEditor.Remote.SessionClient.drive (stale pid),
                               Minga.Distribution.File.read (RPC to a node)
Enqueue, Deliver               ConnectionManager.handle_connect_result, mark_connected;
                               Handlers.EventDispatcher.handle_node_connected,
                               discover_remote_sessions, reconnect_remote_conversations;
                               State.Remote.begin_attach, finish_attach
Cancel, Disconnect, Deadline,  ConnectionManager.handle_info, handle_node_down,
Restart, Cleanup               mark_disconnected, init; State.Remote.disconnect_attaches
Admit, Complete                MingaEditor.EffectScheduler.schedule, cancel
Write, EditB, Resolve, Replay  Minga.Buffer.Process.save_if_snapshot, apply_edit, mark_saved
Inventory, Decide, FinishSave  BufferManagement.handle_application_quit_request,
                               dirty_quit_buffers, decide_application_quit,
                               cancel_pending_quit, complete_quit_save
***************************************************************************)
CONSTANT Defect
VARIABLES solo, editor, service, requests, physical, replies, slots, file
vars == <<solo, editor, service, requests, physical, replies, slots, file>>
remote == <<service, requests, physical, replies>>
Hosts == {"A", "B"}
Sessions == {"one", "two"}  \* two disconnected references saved against A's original endpoint
Ids == 1..2
Issued == DOMAIN requests
Pending == {"granted", "starting", "dialing", "discovering"}
Online == {"discovering", "connected"}
Endpoint(h) == IF h = "A" /\ ~service.changed THEN "alpha" ELSE "beta"
Active(i) == requests[i].phase # "retired"
RetireAll == [i \in Issued |-> [requests[i] EXCEPT !.phase = "retired", !.attached = "none"]]
Running == editor.phase = "ready"
Cold == [phase |-> "cold", rev |-> 0, disk |-> 0]

Init ==
    /\ solo = Cold /\ editor = Cold
    /\ \E safe \in BOOLEAN : service = [safe |-> safe, lookup |-> "none",
           owner |-> 1, changed |-> FALSE, network |-> FALSE,
           reads |-> 0, asked |-> 0, implicit |-> "none"]
    /\ requests = <<>> /\ physical = {} /\ replies = {}
    /\ slots = {}
    /\ file = [rev |-> 1, sent |-> 0, ack |-> 0, dirty |-> TRUE,
                write |-> "idle", quit |-> "idle", discarded |-> FALSE]

\* The standalone machine has no reference to the service, queues or slots.
Commands == {"boot", "restore", "edit", "save", "quit"}
Allowed(s, c) == CASE c = "boot" -> s.phase = "cold"
                   [] c = "restore" -> s.phase = "starting"
                   [] c = "edit" -> s.phase = "ready" /\ s.rev < 2
                   [] c = "save" -> s.phase = "ready" /\ s.rev # s.disk
                   [] c = "quit" -> s.phase = "ready" /\ s.rev = s.disk
Reference(c) == [phase |-> CASE c = "boot" -> "starting" [] c = "restore" -> "ready"
                            [] c = "quit" -> "done" [] OTHER -> solo.phase,
                 rev |-> IF c = "edit" THEN solo.rev + 1 ELSE solo.rev,
                 disk |-> IF c = "save" THEN solo.rev ELSE solo.disk]
Busy == service.lookup = "reading" \/ \E i \in Issued : requests[i].phase \in Pending
LocalStep(c) ==
    /\ Allowed(solo, c) /\ Allowed(editor, c)
    /\ ~(Defect = "gate-boot" /\ c = "boot" /\ ~service.network)
    /\ ~(Defect = "block-input" /\ Busy /\ c = "edit")
    /\ ~(Defect = "block-quit" /\ Busy /\ c = "quit")
    /\ ~(Defect = "global-cap" /\ "A" \in slots /\ c \in {"edit", "save"})
    /\ ~(Defect = "block-after-dial" /\ c = "save" /\
           \E i \in Issued : requests[i].phase = "discovering")
    /\ solo' = Reference(c)
    /\ editor' = CASE c = "boot" -> [editor EXCEPT !.phase = "starting"]
                   [] c = "restore" -> [editor EXCEPT !.phase = "ready"]
                   [] c = "edit" -> [editor EXCEPT !.rev = @ + 1]
                   [] c = "save" -> [editor EXCEPT !.disk = editor.rev]
                   [] c = "quit" -> [editor EXCEPT !.phase = "done"]
    /\ service' = CASE c = "boot" /\ Defect = "auto-start" -> [service EXCEPT !.network = TRUE]
                    [] c = "restore" /\ Defect = "passive-load" ->
                         [service EXCEPT !.reads = @ + 1]
                    [] c = "quit" -> [service EXCEPT !.lookup = "none"]
                    [] OTHER -> service
    /\ requests' = IF c = "quit" THEN RetireAll ELSE requests
    /\ UNCHANGED <<physical, replies, slots, file>>

NoLocalChange == UNCHANGED <<solo, editor, slots, file>>
Lookup ==
    /\ Running /\ service.lookup = "none"
    /\ ~service.safe \/ Defect = "read-safe"
    /\ service' = [service EXCEPT !.lookup = "reading", !.reads = @ + 1, !.asked = @ + 1]
    /\ NoLocalChange /\ UNCHANGED <<requests, physical, replies>>
LookupDone(result) ==
    /\ service.lookup = "reading"
    /\ result # "error" \/ Defect # "no-lookup-deadline"
    /\ service' = [service EXCEPT !.lookup = result]
    /\ NoLocalChange /\ UNCHANGED <<requests, physical, replies>>

\* Selecting a saved conversation is not the same action as selecting its host.
\* Reusing A's name for B's peer needs a new explicit destination choice.
Grant(h, s) ==
    /\ Running /\ service.lookup = "listed" /\ ~service.safe
    /\ Len(requests) < 2
    /\ s = "none" \/ (h = "A" /\ (~service.changed \/ Defect = "reuse-alias"))
    /\ \A i \in Issued : Active(i) => requests[i].host # h
    /\ requests' = Append(requests, [host |-> h, owner |-> service.owner,
           endpoint |-> IF s = "none" THEN Endpoint(h) ELSE "alpha", session |-> s,
           peer |-> "none", phase |-> "granted", attached |-> "none"])
    /\ NoLocalChange /\ UNCHANGED <<service, physical, replies>>
Start(i) ==
    /\ i \in Issued /\ requests[i].phase = "granted"
    /\ service' = [service EXCEPT !.network = TRUE]
    /\ requests' = [requests EXCEPT ![i].phase = "starting"]
    /\ NoLocalChange /\ UNCHANGED <<physical, replies>>
Dial(i) ==
    LET peer == IF Defect = "other-host" /\ requests[i].host = "A" THEN "beta"
                ELSE Endpoint(requests[i].host)
    IN /\ requests[i].phase = "starting"
       /\ Defect = "ignore-physical" \/ \A j \in physical : requests[j].peer # peer
       /\ requests' = [requests EXCEPT ![i].phase = "dialing", ![i].peer = peer]
       /\ physical' = physical \cup {i}
       /\ NoLocalChange /\ UNCHANGED <<service, replies>>

\* A stale pid or ordinary RPC may try to reach B after A enables distribution.
\* Record an actual unauthorized acquisition separately from managed tokens.
ImplicitSend(kind) ==
    /\ \E i \in Issued : requests[i].phase \in Online /\ requests[i].peer = "alpha"
    /\ \A i \in Issued : Active(i) => requests[i].endpoint # "beta"
    /\ service' = [service EXCEPT !.implicit = IF Defect = kind THEN "beta" ELSE "refused"]
    /\ NoLocalChange /\ UNCHANGED <<requests, physical, replies>>

\* A dial may finish while its callback sits in a mailbox. Discovery or session
\* attachment can stall forever even after successful publication of a lease.
Enqueue(i) ==
    /\ requests[i].phase \in {"dialing", "discovering"}
    /\ replies' = replies \cup {[id |-> i, kind |-> requests[i].phase]}
    /\ NoLocalChange /\ UNCHANGED <<service, requests, physical>>
Deliver(r) ==
    LET i == r.id
        req == requests[i]
        stale == req.phase # r.kind
        accept == ~stale \/ (Defect = "stale-lease" /\ r.kind = "dialing")
                         \/ (Defect = "stale-attach" /\ r.kind = "discovering" /\ req.session # "none")
        target == IF Defect = "unselected" THEN IF req.session = "one" THEN "two" ELSE "one"
                  ELSE req.session
    IN /\ replies' = replies \ {r}
       /\ requests' = CASE ~accept -> requests
                        [] r.kind = "dialing" -> [requests EXCEPT ![i].phase = "discovering"]
                        [] OTHER -> [requests EXCEPT ![i].phase = "connected", ![i].attached = target]
       /\ physical' = IF stale /\ Defect = "retire-new" THEN
                           {j \in physical : j = i \/ requests[j].peer # req.peer}
                      ELSE physical
       /\ editor' = IF stale /\ Defect = "overwrite-local" THEN [editor EXCEPT !.rev = @ + 1] ELSE editor
       /\ UNCHANGED <<solo, service, slots, file>>

Retire(i) ==
    /\ requests' = [requests EXCEPT ![i].phase = "retired", ![i].attached = "none"]
    /\ NoLocalChange /\ UNCHANGED <<physical, service, replies>>
Cancel(i) == requests[i].phase \in Pending /\ Retire(i)
Disconnect(i) == requests[i].phase \in Online /\ Retire(i)
Deadline(i) ==
    /\ i \in Issued /\ requests[i].phase \in Pending
    /\ ~(Defect = "no-deadline" /\ requests[i].phase = "dialing")
    /\ ~(Defect = "no-operation-deadline" /\ requests[i].phase = "discovering")
    /\ Retire(i)
Restart ==
    /\ Running /\ service.owner = 1
    /\ service' = [service EXCEPT !.owner = 2, !.lookup = "none",
                                  !.reads = IF Defect = "load-on-restart" THEN @ + 1 ELSE @]
    /\ requests' = RetireAll /\ NoLocalChange /\ UNCHANGED <<physical, replies>>
Repoint ==
    /\ Running /\ service.lookup = "listed" /\ ~service.changed
    /\ service' = [service EXCEPT !.changed = TRUE]
    /\ requests' = [i \in Issued |-> IF requests[i].host = "A" THEN RetireAll[i] ELSE requests[i]]
    /\ NoLocalChange /\ UNCHANGED <<physical, replies>>
Cleanup(i) ==
    /\ i \in physical /\ ~Active(i) /\ Defect # "leak"
    /\ physical' = physical \ {i} /\ NoLocalChange /\ UNCHANGED <<requests, service, replies>>

\* Saturation slice: a single slot represents the entire per-peer budget.
Lanes == Hosts \cup {"local"}
Admit(lane) ==
    /\ lane \notin slots
    /\ Defect # "global-cap" \/ "A" \notin slots
    /\ slots' = slots \cup {lane}
Complete(lane) == lane \in slots /\ slots' = slots \ {lane}

\* Save slice: a connected remote buffer starts dirty at A (1). A lost reply
\* is uncertain even when the server performed the write. Never replay it.
Write ==
    /\ file.write = "idle" /\ file.rev = 1
    /\ file' = [file EXCEPT !.sent = file.rev, !.write = "pending"]
EditB ==
    /\ file.sent = 1 /\ file.rev = 1
    /\ file' = [file EXCEPT !.rev = 2, !.dirty = TRUE]
Resolve(outcome) ==
    /\ file.write = "pending"
    /\ file' = [file EXCEPT !.write = outcome,
           !.ack = IF outcome = "ack" THEN file.sent ELSE @,
           !.dirty = IF outcome = "ack" THEN file.sent # file.rev /\ Defect # "ack-current"
                     ELSE ~(outcome = "lost" /\ Defect = "loss-is-success"),
           !.quit = IF Defect = "late-quit" /\ @ = "canceled" /\ outcome = "ack" THEN "closed" ELSE @]
Replay ==
    /\ file.write = "lost" /\ Defect = "replay"
    /\ file' = [file EXCEPT !.write = "resent"]
Inventory ==
    /\ file.quit \in {"idle", "canceled"}
    /\ file.write # "pending" \/ Defect # "wait-inventory"
    /\ file' = [file EXCEPT !.quit = IF file.dirty /\ Defect # "silent-discard" THEN "decide" ELSE "closed"]
Decide(choice) ==
    /\ file.quit = "decide" \/ (file.quit = "saving" /\ choice = "cancel")
    /\ ~(Defect = "wait-cancel" /\ file.quit = "saving" /\ file.write = "pending" /\ choice = "cancel")
    /\ file' = [file EXCEPT !.quit = CASE choice = "cancel" -> "canceled"
                                      [] choice = "discard" -> "closed"
                                      [] OTHER -> "saving",
                            !.discarded = choice = "discard"]
FinishSave ==
    /\ file.quit = "saving"
    /\ file.write # "pending" \/ Defect = "quit-pending"
    /\ file' = [file EXCEPT !.quit = IF ~file.dirty \/ (Defect = "quit-pending" /\ file.write = "pending")
                                      THEN "closed" ELSE "decide"]

LocalAndRemote ==
    \/ \E c \in Commands : LocalStep(c)
    \/ Lookup \/ LookupDone("listed") \/ LookupDone("error") \/ Restart \/ Repoint
    \/ \E h \in Hosts, s \in Sessions \cup {"none"} : Grant(h, s)
    \/ \E kind \in {"pid", "rpc"} : ImplicitSend(kind)
    \/ \E r \in replies : Deliver(r)
    \/ \E i \in Issued : Start(i) \/ Dial(i) \/ Enqueue(i) \/ Cancel(i)
                         \/ Disconnect(i) \/ Deadline(i) \/ Cleanup(i)
CapacityStep == \/ \E c \in Commands : LocalStep(c)
                \/ /\ Running /\ UNCHANGED <<solo, editor, remote, file>>
                   /\ \E l \in Lanes : Admit(l) \/ Complete(l)
FileStep ==
    /\ UNCHANGED <<solo, editor, remote, slots>> /\ file.quit # "closed"
    /\ \/ Write \/ EditB \/ Inventory \/ FinishSave \/ Replay
       \/ \E result \in {"ack", "lost", "failed", "canceled"} : Resolve(result)
       \/ \E choice \in {"save", "cancel", "discard"} : Decide(choice)

LocalScheduling == WF_vars(LocalStep("boot")) /\ WF_vars(LocalStep("restore"))
LookupDeadline == WF_vars(LookupDone("error"))
RequestDeadlines == \A i \in Ids : WF_vars(Deadline(i))
PhysicalCleanup == \A i \in Ids : WF_vars(Cleanup(i))
Spec == Init /\ [][LocalAndRemote]_vars
CapacitySpec == Init /\ [][CapacityStep]_vars
SaveSpec == Init /\ [][FileStep]_vars
FairSpec == Spec /\ LocalScheduling /\ LookupDeadline /\ RequestDeadlines /\ PhysicalCleanup

SameOutcome == solo = editor
LocalProgress == \A c \in Commands : Allowed(solo, c) => ENABLED LocalStep(c)
PassiveIsInert == service.reads = service.asked /\ (service.network => Issued # {})
SafeIsOffline == service.safe => service.reads = 0 /\ ~service.network /\ physical = {}
ExactGrant == \A i \in Issued : LET r == requests[i] IN
    /\ Active(i) => r.owner = service.owner /\ r.endpoint = Endpoint(r.host)
    /\ i \in physical => r.peer = r.endpoint
    /\ r.phase \in Online => i \in physical
SelectedOnly == \A i \in Issued : requests[i].attached \in {"none", requests[i].session}
ExclusivePeer == \A i,j \in physical : requests[i].peer = requests[j].peer => i = j
ExplicitOnly == service.implicit \in {"none", "refused"}
StaleInert == [][\A r \in replies \ replies' : requests[r.id].phase # r.kind =>
                       UNCHANGED <<requests, physical, service, editor, solo>>]_vars
BootSettles == <>(editor.phase \in {"ready", "done"})
LookupSettles == (service.lookup = "reading") ~> (service.lookup # "reading")
RequestSettles == \A i \in Ids : (i \in Issued /\ requests[i].phase \in Pending) ~>
                                      (i \in Issued /\ requests[i].phase \notin Pending)
CleanupSettles == \A i \in Ids : (i \in physical /\ ~Active(i)) ~> (i \notin physical)
IsolatedCapacity == Running => \A l \in Lanes \ slots : ENABLED Admit(l)
InventoryAvailable == file.quit \in {"idle", "canceled"} => ENABLED Inventory
CancelAvailable == file.quit = "saving" => ENABLED Decide("cancel")
DirtyExact == file.dirty = (file.ack # file.rev)
NoReplay == file.write # "resent"
NoDataLoss == file.quit = "closed" => file.discarded \/ file.ack = file.rev
CancelFinal == [][file.quit = "canceled" /\ file.write # file'.write => file'.quit = "canceled"]_vars

\* A separate constructive run, not a fairness assumption for FairSpec.
\* It uses the same actions and checks each prefix can actually advance.
WitnessRemote ==
    CASE service.lookup = "none" -> Lookup
      [] service.lookup = "reading" -> LookupDone("listed")
      [] Issued = {} \/ (Len(requests) = 1 /\ ~Active(1)) -> Grant("A", "one")
      [] OTHER -> LET i == Len(requests) IN
                     CASE requests[i].phase = "granted" -> Start(i)
                       [] requests[i].phase = "starting" -> Dial(i)
                       [] i = 1 -> Deadline(i)
                       [] OTHER -> Enqueue(i)
WitnessStep ==
    CASE editor.phase = "cold" -> LocalStep("boot")
      [] editor.phase = "starting" -> LocalStep("restore")
      [] 1 \in physical /\ ~Active(1) -> Cleanup(1)
      [] replies # {} -> \E r \in replies : Deliver(r)
      [] OTHER -> WitnessRemote
RetriedAndAttached == Len(requests) = 2 /\ requests[2].phase = "connected"
                       /\ requests[2].attached = "one" /\ physical = {2}
WitnessSpec == Init /\ ~service.safe /\ [][WitnessStep]_vars /\ WF_vars(WitnessStep)
SuccessReachable == <>RetriedAndAttached
=============================================================================
