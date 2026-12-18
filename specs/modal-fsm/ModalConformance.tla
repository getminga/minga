-------------------------- MODULE ModalConformance --------------------------
EXTENDS Naturals, Sequences

\* Concrete conformance slices of ModalFSM. Each config keeps the broad FSM frozen, and each slice explores its own interleavings rather than multiplying independent bounds.
\* Action to code map (sources.txt tracks these files):
\* QuitRequest, QuitDecide: macos/Sources/ApplicationQuitCoordinator.swift (begin/receive), macos/Sources/EditorCoreLifecycle.swift, macos/Sources/MingaApp.swift (lifecycle hooks), macos/Sources/Protocol/ProtocolEncoder.swift; lib/minga_editor.ex (native quit input dispatch); lib/minga_editor/input/target.ex; lib/minga_editor/commands/buffer_management.ex (handle_application_quit_request/2, handle_application_quit_decision/3, begin_application_quit_resolution/2, show_application_quit_prompt/3); lib/minga_editor/state/session.ex; lib/minga_editor/state.ex (accept_application_quit_transition/2); lib/minga_editor/state/quit_prompt.ex; lib/minga_editor/input/prompt.ex.
\* QuitOpenOverlay, QuitCloseOverlay: lib/minga_editor/shell/traditional/modal_workflow.ex (cancel_superseded_quit, resolve_conflict); lib/minga_editor/commands/buffer_management.ex (cancel_pending_quit/1, quit_prompt_blocked?/1); lib/minga_editor/file_watcher_helpers.ex; lib/minga_editor/state/modal_overlay.ex; lib/minga_editor/input/conflict_prompt.ex.
\* QuitPressure, QuitSend, QuitReceive, QuitReplay: lib/minga_editor/commands/buffer_management.ex (prepare/deliver/complete/retry_application_quit_response, finish_application_quit_response/3); lib/minga_editor.ex (retry mailbox); lib/minga_editor/frontend.ex; lib/minga_editor/frontend/manager.ex; lib/minga_editor/frontend/manager/output_handler.ex; lib/minga_editor/frontend/protocol.ex; rust/minga-wire/src/hand/application_quit_response.rs (the shared core's decode of application_quit_response); rust/minga-frontend-core/src/chrome.rs (effect_of, Effect::QuitResponse); macos/Sources/Renderer/CommandDispatcher.swift (drains the quit response effect); macos/Sources/EditorCoreLifecycle.swift; macos/Sources/ApplicationQuitCoordinator.swift (receive); macos/Packages/MingaRustCore/Sources/MingaRustCore/MingaCoreSession.swift (quitReceive); rust/minga-macos-core/src/ffi.rs (minga_core_quit_receive); rust/minga-macos-core/src/quit.rs (ApplicationQuit::receive).
\* WorkOpen, WorkRefresh, WorkContext: lib/minga_editor/picker_ui.ex (open/3, open_loading/3, admit_picker_open, update_picker); lib/minga_editor/state/picker.ex (begin_fetch/current_fetch?); lib/minga_editor/shell/traditional/modal_workflow.ex (admit_open/2); lib/minga_editor/shell/traditional/todo_search_workflow.ex; lib/minga_editor/effects/todo_search.ex; lib/minga_editor/completion_handling.ex; lib/minga_editor/completion_trigger.ex; lib/minga_editor/commands/extensions.ex; lib/minga_editor/prompt_ui.ex; lib/minga_editor/commands/buffer_management.ex.
\* WorkArrival: lib/minga_editor/ui/picker/fetch_effect.ex; lib/minga_editor/ui/picker/file_source.ex; lib/minga_editor/ui/picker/switcher_source.ex; lib/minga_editor/picker_ui.ex (apply_fetch_result, live_fetch/current_source_fetch?); lib/minga_editor/shell/traditional/todo_search_workflow.ex; lib/minga_editor/effects/todo_search.ex; lib/minga_editor/handlers/event_dispatcher.ex (deferred extension updates); lib/minga_editor/handlers/lsp_event_handler.ex (completion_debounce, dispatch_pending_response); lib/minga_editor/completion_handling.ex (handle_completion_result); lib/minga_editor/state/lsp.ex. Identity fields below stand for the envelope correlation, not separate models of debounce, item resolve, snapshot and provider aggregation.
\* WorkMode, WorkDismiss, WorkResolve: lib/minga_editor/input.ex; lib/minga_editor/input/router.ex; lib/minga_editor/input/interrupt.ex; lib/minga_editor/input/conflict_prompt.ex; lib/minga_editor/mode_transitions.ex; lib/minga_editor/shell/traditional/deactivation_workflow.ex; lib/minga_editor/file_watcher_helpers.ex; lib/minga_editor/shell/traditional/modal_workflow.ex; lib/minga_editor/shell/traditional/state.ex; lib/minga_editor/state/modal_overlay.ex. Only a valid conflict answer authorizes closure.
\* KeyPress, KeyOpenWhich: lib/minga_editor/input.ex; lib/minga_editor/input/router.ex; lib/minga_editor/input/ordered.ex; lib/minga_editor/input/mode_fsm.ex; lib/minga_editor/input/which_key.ex; lib/minga_editor/key_dispatch.ex; lib/minga_editor/commands.ex (leader commands); lib/minga_editor/shell/traditional/which_key_workflow.ex; lib/minga_editor/state/whichkey.ex; lib/minga_editor/vim_state.ex; lib/minga/editing/model/vim.ex; lib/minga/mode.ex (resolve_mode_binding/2); lib/minga/mode/{normal,insert,visual,operator_pending,command}.ex; lib/minga/keymap/{active,bindings,normal_prefixes}.ex.
\* KeySupplyEscapes, KeyDispatchEscape: environment supplies two Escape inputs; the same KeyPress resolver handles both. This is not a production macro or a delivery-order proof.
\* DebounceArm, DebounceDismiss, DebounceTimeout: lib/minga_editor/completion_handling.ex (trigger and dismiss); lib/minga_editor/completion_trigger.ex (arm and flush_debounce/2); lib/minga_editor/handlers/lsp_event_handler.ex (timeout envelope and tracking); lib/minga_editor/shell/traditional/modal_workflow.ex (bridge ownership).
\* InputPicker, InputKey: lib/minga_editor/picker_ui.ex (picker admission and cancellation); lib/minga_editor/input/router.ex, lib/minga_editor/input/interrupt.ex (Ctrl-G), lib/minga_editor/input/completion.ex (candidate-sensitive Enter), lib/minga/mode/insert.ex.
\* InputBeginCompletion, InputFlushCompletion, InputSettleCompletion: lib/minga_editor/completion_handling.ex; lib/minga_editor/completion_trigger.ex; lib/minga_editor/handlers/lsp_event_handler.ex; lib/minga_editor/shell/traditional/modal_workflow.ex; lib/minga_editor/shell/traditional/state.ex; lib/minga_editor/state/modal_overlay.ex.
\* InputOfferExtension, InputResumeExtension: lib/minga_editor/handlers/event_dispatcher.ex; lib/minga_editor/commands/extensions.ex (offer_updates/2 and resume_update_confirmation/1); lib/minga_editor/state/session.ex; lib/minga_editor/state.ex; lib/minga_editor/input/router.ex; lib/minga_editor.ex.
\* InputAcceptOrdered, InputQueueOrdered, InputResumeOrdered, InputDrainOrdered: lib/minga_editor/input/ordered.ex (idle?/1, admission and draining). One suspended head and one accepted queued tail represent outstanding input at the extension promotion boundary.
\*
\* Scope: one live macOS connection and one active quit, no saves, inventory dirtiness changes, core exits, transport replacement, or numeric ID reuse. Picker pages and completion batches collapse to commits of correlated envelopes; debounce checks timer identity, not elapsed time or other deadlines. Key input uses a fixture trie on one editor, not installed user keymaps. ActMenu, inline edit/ask, paste, native text fields, and scheduler resources are not modeled.

CONSTANT Fault
VARIABLE conformance

-----------------------------------------------------------------------------
(* Native quit: a retained response and its wire frame carry the same request ID. *)

Q == conformance
QuitIDs == 1..2
QuitRefusalBound == 2
\* "local-quit" abstracts a session-owned editor quit prompt, not a shell modal.
QuitBlockers == {"conflict", "picker", "prompt", "local-quit"}
\* Current connection-lifetime bounds: at most Max(QuitIDs) accepted requests, QuitRefusalBound overlapping admission refusals, and one QuitPressure transport refusal per reserved reply.
QuitInit ==
    Q = [next |-> 1, beam |-> 0, native |-> 0, client |-> "idle",
         overlay |-> "none", prompt |-> 0, response |-> "none", intent |-> "none", send |-> "none",
         retry |-> {}, wire |-> <<>>, received |-> {},
         owesCancel |-> {}, owesProceed |-> {}, owesDecision |-> {}, refusals |-> 0]

ReserveQuit(q, outcome, intent) ==
    LET owed == CASE outcome = "proceeding" -> [q EXCEPT !.owesProceed = @ \cup {q.beam}]
                  [] outcome = "needs_decision" -> [q EXCEPT !.owesDecision = @ \cup {q.beam}]
                  [] OTHER -> q
    IN IF Fault = "drop_proceeding" /\ outcome = "proceeding"
       THEN [owed EXCEPT !.prompt = 0, !.response = "none", !.intent = "none", !.send = "none"]
       ELSE [owed EXCEPT !.prompt = 0, !.response = outcome, !.intent = intent, !.send = "fresh"]

ReserveCancel(q, cause) ==
    LET owed == [q EXCEPT !.owesCancel = @ \cup {q.beam}]
    IN IF (Fault = "drop_cancel" /\ cause = "blocked")
          \/ (Fault = "drop_superseded_cancel" /\ cause = "conflict" /\ q.send = "held")
       THEN [owed EXCEPT !.beam = 0, !.prompt = 0, !.response = "none", !.intent = "none", !.send = "none"]
       ELSE [owed EXCEPT !.prompt = 0, !.response = "cancelled",
                           !.intent = IF cause = "decision" THEN "cancel" ELSE "inventory",
                           !.send = "fresh"]

QuitRequest(needsDecision) ==
    /\ Q.client = "idle"
    /\ Q.beam = 0
    /\ Q.next \in QuitIDs
    /\ LET started == [Q EXCEPT !.next = @ + 1, !.beam = Q.next,
                                 !.native = Q.next, !.client = "waiting"]
       IN Q' = IF Q.overlay \in QuitBlockers THEN ReserveCancel(started, "blocked")
               ELSE ReserveQuit(started, IF needsDecision THEN "needs_decision" ELSE "proceeding", "inventory")

\* An overlapping quit request while an attempt is active in the current lifetime is refused (or joins the waiting attempt) without allocating an ID or mutating active state.
QuitRefuseRequest ==
    /\ (Q.client # "idle" \/ Q.beam # 0)
    /\ Q.refusals < QuitRefusalBound
    /\ Q' = [Q EXCEPT !.refusals = @ + 1]

QuitOpenOverlay(target) ==
    /\ Q.send # "fresh"
    /\ \/ (target = "conflict" /\ Q.overlay # "conflict")
       \/ (target # "conflict" /\ Q.overlay = "none" /\ Q.prompt = 0)
    /\ LET opened == [Q EXCEPT !.overlay = target]
       IN Q' = IF target = "conflict" /\ (Q.prompt # 0 \/ Q.response = "needs_decision")
               THEN ReserveCancel(opened, "conflict")
               ELSE opened

QuitCloseOverlay(input) ==
    /\ Q.overlay # "none"
    /\ (Q.overlay = "conflict" <=> input = "r")
    /\ Q' = [Q EXCEPT !.overlay = "none"]

QuitDecide(id, choice) ==
    Q' = IF id = Q.prompt /\ id = Q.beam
         THEN IF choice = "cancel" THEN ReserveCancel(Q, "decision") ELSE ReserveQuit(Q, "proceeding", "discard")
         ELSE Q

CurrentReply == <<Q.beam, Q.response>>

QuitPressure ==
    /\ Q.send = "fresh"
    /\ Q' = [Q EXCEPT !.send = "held", !.retry = @ \cup {CurrentReply}]

QuitSend(msg) ==
    \/ /\ msg = CurrentReply
       /\ Q.send = "fresh" \/ (Q.send = "held" /\ msg \in Q.retry)
       /\ LET attempted == [Q EXCEPT !.retry = @ \ {msg}]
              sent == [attempted EXCEPT !.send = "none", !.wire = Append(@, msg), !.response = "none", !.intent = "none"]
              mustRecheck == msg[2] = "needs_decision" \/
                             (msg[2] = "proceeding" /\ Q.intent = "inventory" /\ Q.send = "held" /\
                               Fault # "skip_inventory_revalidation")
          IN Q' = CASE mustRecheck /\ Q.overlay \in QuitBlockers ->
                           ReserveCancel(attempted, "retry-blocked")
                    [] msg[2] = "needs_decision" ->
                         [sent EXCEPT !.prompt = IF Fault = "drop_quit_prompt" THEN 0 ELSE Q.beam]
                    [] msg[2] = "cancelled" -> [sent EXCEPT !.beam = 0]
                    [] OTHER -> sent
    \/ /\ msg \in Q.retry
       /\ msg # CurrentReply
       /\ Q' = [Q EXCEPT !.retry = @ \ {msg}]

ApplyQuitReply(q, msg) ==
    IF msg[1] # q.native THEN q
    ELSE CASE msg[2] = "needs_decision" /\ q.client = "waiting" ->
                   [q EXCEPT !.client = "deciding"]
           [] msg[2] = "cancelled" /\ q.client \in {"waiting", "deciding"} ->
                   [q EXCEPT !.client = "idle", !.native = 0]
           [] msg[2] = "proceeding" /\ q.client \in {"waiting", "deciding"} ->
                   [q EXCEPT !.client = "proceeding"]
           [] OTHER -> q

QuitReceive ==
    /\ Len(Q.wire) > 0
    /\ LET msg == Head(Q.wire)
       IN Q' = ApplyQuitReply([Q EXCEPT !.wire = Tail(@), !.received = @ \cup {msg}], msg)

\* Re-observing a delivered reply exercises the frontend fence after a later attempt starts; it cannot reorder the real FIFO.
QuitReplay(msg) ==
    /\ msg \in Q.received
    /\ Q' = ApplyQuitReply(Q, msg)

QuitNext ==
    \/ \E choice \in BOOLEAN : QuitRequest(choice)
    \/ QuitRefuseRequest
    \/ \E target \in QuitBlockers : QuitOpenOverlay(target)
    \/ \E input \in {"r", "dismiss"} : QuitCloseOverlay(input)
    \/ \E id \in QuitIDs, choice \in {"cancel", "discard"} : QuitDecide(id, choice)
    \/ QuitPressure
    \/ \E msg \in {CurrentReply} \cup Q.retry : QuitSend(msg)
    \/ QuitReceive
    \/ \E msg \in Q.received : QuitReplay(msg)

QuitFairness == WF_conformance(QuitSend(CurrentReply)) /\ WF_conformance(QuitReceive)

ReplyInPipe(msg) == \E i \in 1..Len(Q.wire) : Q.wire[i] = msg
QuitPromptAfterAdmission ==
    /\ (Q.prompt # 0 =>
           /\ Q.prompt = Q.native
           /\ Q.prompt = Q.beam
           /\ Q.overlay = "none"
           /\ (ReplyInPipe(<<Q.prompt, "needs_decision">>) \/ <<Q.prompt, "needs_decision">> \in Q.received))
    /\ \A id \in QuitIDs :
           (/\ (ReplyInPipe(<<id, "needs_decision">>) \/ <<id, "needs_decision">> \in Q.received)
            /\ Q.beam = id
            /\ Q.response = "none"
            /\ id \notin Q.owesCancel
            /\ id \notin Q.owesProceed)
           => Q.prompt = id

QuitCancelAccounted ==
    \A id \in Q.owesCancel :
        \/ (Q.beam = id /\ Q.response = "cancelled" /\ Q.send \in {"fresh", "held"})
        \/ ReplyInPipe(<<id, "cancelled">>)
        \/ <<id, "cancelled">> \in Q.received

QuitRetainedReplyCanSend ==
    Q.send # "none" => ENABLED QuitSend(CurrentReply)

QuitBlockersRequireCancel ==
    [][ /\ ((Q.overlay \in QuitBlockers /\ Q'.next > Q.next) => Q.next \in Q'.owesCancel)
        /\ ((Q.overlay # "conflict" /\ Q'.overlay = "conflict" /\
               (Q.prompt # 0 \/ Q.response = "needs_decision")) => Q.beam \in Q'.owesCancel)
        /\ ((Q.overlay \in QuitBlockers /\ Q.response = "needs_decision" /\ QuitSend(CurrentReply))
               => Q.beam \in Q'.owesCancel)
      ]_conformance

QuitHeldProceedingRespectsIntent ==
    [][ (Q.send = "held" /\ Q.response = "proceeding" /\ Q.overlay \in QuitBlockers /\ QuitSend(CurrentReply)) =>
          IF Q.intent = "inventory"
          THEN Q'.beam = Q.beam /\ Q'.response = "cancelled" /\ Q.beam \in Q'.owesCancel /\ Q'.wire = Q.wire
          ELSE Q.intent = "discard" /\ Q'.wire = Append(Q.wire, CurrentReply)
      ]_conformance

QuitCancelDelivered ==
    \A id \in QuitIDs : (id \in Q.owesCancel) ~> (<<id, "cancelled">> \in Q.received /\ Q.native # id)

QuitProceedDelivered ==
    \A id \in QuitIDs :
        (id \in Q.owesProceed) ~>
            \/ (<<id, "proceeding">> \in Q.received /\ Q.client = "proceeding")
            \/ (id \in Q.owesCancel /\ <<id, "cancelled">> \in Q.received /\ Q.native # id)

QuitDecisionDelivered ==
    \A id \in QuitIDs :
        (id \in Q.owesDecision) ~>
            \/ (Q.prompt = id /\ <<id, "needs_decision">> \in Q.received /\ Q.client = "deciding")
            \/ (id \in Q.owesCancel /\ <<id, "cancelled">> \in Q.received /\ Q.native # id)
            \/ (<<id, "proceeding">> \in Q.received /\ Q.client = "proceeding")

QuitRefusalKeepsActive ==
    [][ QuitRefuseRequest =>
           UNCHANGED <<Q.next, Q.beam, Q.native, Q.client, Q.overlay, Q.prompt,
                       Q.response, Q.intent, Q.send, Q.retry, Q.wire, Q.received,
                       Q.owesCancel, Q.owesProceed, Q.owesDecision>> ]_conformance

QuitStaleMessagesInert ==
    [][ /\ (\A id \in QuitIDs, d \in {"cancel", "discard"} :
                 (id # Q.prompt /\ QuitDecide(id, d)) => Q' = Q)
        /\ (\A msg \in Q.retry :
                 (msg # CurrentReply /\ QuitSend(msg)) => Q' = [Q EXCEPT !.retry = @ \ {msg}])
        /\ (\A msg \in Q.received : (msg[1] # Q.native /\ QuitReplay(msg)) => Q' = Q)
      ]_conformance

-----------------------------------------------------------------------------
(* Async work: old callbacks can still arrive after their local lease is retired. *)

W == conformance
WorkKinds == {"completion", "picker"}
WorkOpenKinds == WorkKinds \cup {"todo", "prompt", "conflict", "quit"}
NoJob == <<"none", 0, 0, 0>>
WorkInit ==
    W = [mode |-> "normal", overlay |-> "none", id |-> 0, gen |-> 0, job |-> NoJob,
         context |-> 1, published |-> NoJob, mail |-> {}, next |-> 1,
         conflicts |-> {}, resolved |-> {}, attempts |-> 0, outcome |-> "none", submitted |-> {}]

WorkVacate(w) == [w EXCEPT !.overlay = "none", !.id = 0, !.gen = 0, !.job = NoJob, !.published = NoJob]

\* Revision tuple: <<kind, session_or_owner_id, local_gen, context_snapshot>>.
\* Reopening completion starts a new session id with local_gen = 1; refreshing a picker keeps its owner id and advances local_gen.
WorkIssue(w, kind, localGen) ==
    LET revision == <<kind, w.id, localGen, w.context>>
    IN [w EXCEPT !.gen = localGen, !.job = revision, !.mail = @ \cup {revision}, !.next = @ + 1]

WorkAdmitted(target) ==
    CASE target = "conflict" -> W.overlay # "conflict"
      [] target = "completion" -> W.mode = "insert" /\ W.overlay \in {"none", "completion"}
      [] target = "quit" -> W.overlay \in {"none", "completion"}
      [] OTHER -> W.overlay = "none"

\* Count API calls independently of admission and effects. An identical erroneous return is still observable.
WorkOpen(target) ==
    /\ W.attempts < 4
    /\ (~WorkAdmitted(target) \/ W.next <= 3)
    /\ LET attempted == [W EXCEPT !.attempts = @ + 1]
       IN W' = IF WorkAdmitted(target)
               THEN LET kind == IF target = "todo" THEN "picker" ELSE target
                        opened == [WorkVacate(attempted) EXCEPT !.overlay = kind, !.id = W.next, !.outcome = "opened"]
                    IN CASE target = "todo" -> [WorkIssue(opened, kind, 1) EXCEPT !.submitted = @ \cup {W.next}]
                          [] target \in WorkKinds -> WorkIssue(opened, kind, 1)
                          [] target = "conflict" -> [opened EXCEPT !.next = @ + 1, !.conflicts = @ \cup {W.next}]
                          [] OTHER -> [opened EXCEPT !.next = @ + 1]
               ELSE LET refused == [attempted EXCEPT !.outcome = "refused"]
                    IN CASE Fault = "refusal_clobbers" -> [refused EXCEPT !.job = NoJob]
                          [] Fault = "refused_todo_submits" /\ target = "todo" ->
                                 [refused EXCEPT !.submitted = @ \cup {W.next}]
                          [] Fault = "false_prompt_success" /\ target = "prompt" /\
                               W.overlay = "conflict" /\ W.outcome = "opened" ->
                                 [refused EXCEPT !.outcome = "opened"]
                          [] OTHER -> refused

\* Existing picker's query changes without a second overlay admission; old and new revisions share one picker owner.
WorkRefresh ==
    /\ W.overlay = "picker"
    /\ W.next <= 3
    /\ W' = WorkIssue(W, "picker", W.gen + 1)

\* A changed source context/snapshot can invalidate a job without changing the visible overlay.
WorkContext ==
    /\ W.context = 1
    /\ W' = [W EXCEPT !.context = 2]

WorkCurrent(msg) ==
    /\ W.overlay = msg[1]
    /\ W.job = msg
    /\ W.context = msg[4]

WorkObsoleteCurrentCompletion(msg) ==
    /\ msg[1] = "completion"
    /\ W.overlay = "completion"
    /\ W.job = msg
    /\ W.context # msg[4]

WorkArrival(msg) ==
    /\ msg \in W.mail
    /\ LET drained == [W EXCEPT !.mail = @ \ {msg}]
           skipsRevision ==
               \/ (Fault = "stale_picker_fetch" /\ msg[1] = "picker" /\
                   W.overlay = "picker" /\ W.job # NoJob /\ W.job # msg)
               \/ (Fault = "stale_completion_batch" /\ msg[1] = "completion" /\
                   W.overlay = "completion" /\ W.job # NoJob /\ W.job # msg /\
                   msg[3] = W.job[3] /\ msg[4] = W.job[4])
           retiresWrongOwner ==
               Fault = "obsolete_retires_new_owner" /\ msg[1] = "completion" /\
               W.context # msg[4] /\ W.job # msg /\ W.overlay # "none"
       IN W' = CASE WorkCurrent(msg) \/ skipsRevision ->
                      [drained EXCEPT !.published = msg, !.job = NoJob]
                 [] WorkObsoleteCurrentCompletion(msg) /\ Fault # "retain_obsolete_completion" ->
                      WorkVacate(drained)
                 [] retiresWrongOwner ->
                      WorkVacate(drained)
                 [] OTHER ->
                      drained

WorkMode ==
    /\ W.overlay \in {"none", "completion"}
    /\ W' = [WorkVacate(W) EXCEPT !.mode = IF W.mode = "normal" THEN "insert" ELSE "normal"]

WorkDismiss ==
    /\ W.overlay # "none"
    /\ W.overlay # "conflict" \/ Fault = "generic_conflict_close"
    /\ W' = WorkVacate(W)

\* A plain reload answer stands for the successful resolution actions; Escape, Ctrl-G, and generic close are not answers.
WorkResolve(key) ==
    /\ key = "r"
    /\ W.overlay = "conflict"
    /\ W' = [WorkVacate(W) EXCEPT !.resolved = @ \cup {W.id}]

WorkNext ==
    \/ \E target \in WorkOpenKinds : WorkOpen(target)
    \/ WorkRefresh
    \/ WorkContext
    \/ \E msg \in W.mail : WorkArrival(msg)
    \/ WorkMode
    \/ WorkDismiss
    \/ \E key \in {"r", "Escape", "Ctrl-G"} : WorkResolve(key)

WorkConflictOnlyByResolution ==
    W.conflicts = W.resolved \cup (IF W.overlay = "conflict" THEN {W.id} ELSE {})

WorkStaleArrivalIsInert ==
    [][ \A msg \in W.mail : (WorkArrival(msg) /\ ~WorkCurrent(msg) /\ ~WorkObsoleteCurrentCompletion(msg))
                           => W' = [W EXCEPT !.mail = @ \ {msg}] ]_conformance

WorkObsoleteCurrentRetires ==
    [][ \A msg \in W.mail : (WorkArrival(msg) /\ WorkObsoleteCurrentCompletion(msg))
                           => W' = WorkVacate([W EXCEPT !.mail = @ \ {msg}]) ]_conformance

WorkRefusalKeepsOwner ==
    [][ \A target \in WorkOpenKinds : (WorkOpen(target) /\ ~WorkAdmitted(target)) =>
           W' = [W EXCEPT !.attempts = @ + 1, !.outcome = W'.outcome, !.submitted = W'.submitted] ]_conformance

WorkRefusalReported ==
    [][ \A target \in WorkOpenKinds : (WorkOpen(target) /\ ~WorkAdmitted(target)) => W'.outcome = "refused" ]_conformance

WorkRefusalStartsNothing ==
    [][ \A target \in WorkOpenKinds : (WorkOpen(target) /\ ~WorkAdmitted(target)) =>
           /\ W'.mail = W.mail
           /\ W'.submitted = W.submitted ]_conformance

WorkTodoSubmitsOnlyAfterOpening ==
    [][ (WorkOpen("todo") /\ WorkAdmitted("todo")) =>
           W'.outcome = "opened" /\ W'.overlay = "picker" /\ W'.submitted = W.submitted \cup {W'.id} ]_conformance

WorkCurrentArrivalCommits ==
    [][ \A msg \in W.mail : (WorkArrival(msg) /\ WorkCurrent(msg))
                           => (W'.published = msg /\ W'.overlay = W.overlay /\ W'.id = W.id /\ W'.job = NoJob) ]_conformance

-----------------------------------------------------------------------------
(* Physical input: one fixture has real collisions with built-ins. *)

K == conformance
KeyTrieModes == {"insert", "visual", "operator", "command"}
Keys == {"i", "v", "d", ":", "2", "h", "j", "k", "g", "f", "b", "x", "Space", "Backspace", "Escape"}
KeyInit ==
    K = [mode |-> "normal", prefix |-> "none", count |-> 0, opCount |-> 0,
         vim |-> "none", shown |-> "none", parents |-> <<>>, route |-> "none",
         result |-> "none", escapes |-> 0]

KeyResting ==
    /\ K.mode = "normal"
    /\ K.prefix = "none"
    /\ K.count = 0
    /\ K.opCount = 0
    /\ K.shown = "none"
    /\ K.vim = "none"
    /\ K.parents = <<>>

ClearKeyLeader(s) ==
    [s EXCEPT !.vim = "none", !.shown = "none", !.parents = <<>>, !.count = 0]

KeyModeTo(s, m) ==
    [ClearKeyLeader(s) EXCEPT !.mode = m, !.prefix = "none", !.opCount = IF m = "operator" THEN s.count ELSE 0]

KeyLeaderRoot(m) == IF m = "visual" THEN "visual-root" ELSE "normal-root"

KeyLeaderChild(node, key) ==
    CASE key = "f" /\ node = "normal-root" -> "normal-files"
      [] key = "b" /\ node = "normal-root" -> "normal-buffers"
      [] key = "f" /\ node = "visual-root" -> "visual-files"
      [] key = "b" /\ node = "visual-root" -> "visual-buffers"
      [] key = "b" /\ node = "normal-files" -> "normal-recent"
      [] key = "b" /\ node = "visual-files" -> "visual-recent"
      [] OTHER -> "none"

KeyStartLeader(s, owner) ==
    LET root == KeyLeaderRoot(IF owner = "vim" THEN s.mode ELSE "normal")
    IN [s EXCEPT !.vim = IF owner = "vim" THEN root ELSE "none", !.shown = root,
                 !.parents = <<>>, !.result = "leader-start"]

\* Backspace at root cancels even if a user binding exists there; in a group it restores the exact parent's different bindings.
KeyLeader(s, key) ==
    LET route == IF key = "Escape" \/ s.vim = "none" THEN "which-key" ELSE "vim"
        node == IF s.vim = "none" THEN s.shown ELSE s.vim
        routed == [s EXCEPT !.route = route]
        child == KeyLeaderChild(node, key)
        parent == IF Len(s.parents) > 0 THEN Head(s.parents) ELSE "none"
        leaf == CASE key = "x" -> node
                   [] key = "Backspace" /\ parent = "none" -> "root-backspace-binding"
                   [] OTHER -> "leader-miss"
    IN CASE key = "Backspace" /\ parent # "none" ->
               LET restored == IF Fault = "pop_to_root" THEN s.parents[Len(s.parents)] ELSE parent
               IN [routed EXCEPT !.shown = restored, !.vim = IF route = "vim" THEN restored ELSE "none",
                                 !.parents = Tail(@), !.result = "leader-pop"]
          [] key \in {"Escape", "Backspace"} ->
               [ClearKeyLeader(routed) EXCEPT !.result = "leader-cancel",
                   !.count = IF Fault = "escape_keeps_count" /\ key = "Escape" THEN s.count ELSE 0]
          [] child # "none" ->
               [routed EXCEPT !.shown = child, !.vim = IF route = "vim" THEN child ELSE "none",
                              !.parents = <<node>> \o @, !.result = "leader-descend"]
          [] OTHER ->
               [ClearKeyLeader(routed) EXCEPT !.result = leaf]

KeyBuiltin(s, key) ==
    LET m == s.mode
        b == [s EXCEPT !.route = "builtin", !.result = "ignored"]
    IN CASE key = "Escape" -> [KeyModeTo(b, "normal") EXCEPT !.result = "escape"]
          [] key = "2" /\ m \in {"normal", "visual", "operator"} -> [b EXCEPT !.count = 2, !.result = "count"]
          [] key = "Space" /\ m \in {"normal", "visual"} ->
                KeyStartLeader(b, IF Fault = "space_owned_by_pill" THEN "which-key" ELSE "vim")
          [] key = "g" /\ m = "normal" -> [b EXCEPT !.prefix = "normal-g", !.result = "normal-prefix"]
          [] m = "normal" /\ key \in {"i", "v", "d", ":"} ->
                KeyModeTo(b, CASE key = "i" -> "insert" [] key = "v" -> "visual"
                               [] key = "d" -> "operator" [] OTHER -> "command")
          [] m = "operator" /\ key \in {"h", "d"} -> [KeyModeTo(b, "normal") EXCEPT !.result = "operator-motion"]
          [] m = "visual" /\ key = "d" -> [KeyModeTo(b, "normal") EXCEPT !.result = "visual-delete"]
          [] m = "visual" /\ key = "h" -> [b EXCEPT !.count = 0, !.result = "motion"]
          [] m \in {"insert", "command"} /\ key \notin {"Backspace"} -> [b EXCEPT !.result = "text"]
          [] OTHER -> b

KeyPrefixMiss(s, key) ==
    LET cleared == [s EXCEPT !.prefix = "none", !.route = "mode-trie", !.result = "prefix-miss"]
    IN CASE s.mode \in {"insert", "command"} -> KeyBuiltin(cleared, key)
          [] s.mode = "operator" -> KeyModeTo(cleared, "normal")
          [] OTHER -> [cleared EXCEPT !.count = 0]

KeyResolve(s, key) ==
    CASE s.shown # "none" ->
            LET handled == KeyLeader(s, key)
            IN IF s.vim = "none" /\ handled.result = "leader-miss" /\ Fault # "swallow_pill_miss"
               THEN KeyBuiltin(handled, key)
               ELSE handled
      [] s.prefix = "normal-g" ->
            [s EXCEPT !.prefix = "none", !.count = 0, !.route = "normal-prefix",
                      !.result = IF key = "g" THEN "document-start" ELSE "prefix-miss"]
      [] s.prefix # "none" ->
            IF key = "h" /\ Fault # "skip_prefix_leaf"
            THEN [s EXCEPT !.prefix = "none", !.route = "mode-trie", !.result = s.prefix]
            ELSE KeyPrefixMiss(s, key)
      [] s.mode \in KeyTrieModes /\ key \in {"j", "k"} ->
            [s EXCEPT !.prefix = key, !.route = "mode-trie", !.result = "trie-prefix"]
      [] s.mode \in KeyTrieModes /\ key = "h" ->
            [s EXCEPT !.route = "mode-trie", !.result = "root-binding"]
      [] OTHER -> KeyBuiltin(s, key)

KeyPress(key) ==
    /\ K.escapes = 0
    /\ K' = KeyResolve(K, key)

KeyOpenWhich ==
    /\ K.mode \in {"normal", "visual"}
    /\ K.shown = "none" /\ K.prefix = "none" /\ K.escapes = 0
    /\ K' = KeyStartLeader([ClearKeyLeader(K) EXCEPT !.route = "which-key"], "which-key")

KeySupplyEscapes ==
    /\ K.escapes = 0 /\ ~KeyResting
    /\ K' = [K EXCEPT !.escapes = 2]

KeyDispatchEscape ==
    /\ K.escapes > 0
    /\ ~(Fault = "drop_queued_escape" /\ K.escapes = 1)
    /\ K' = [KeyResolve(K, "Escape") EXCEPT !.escapes = @ - 1]

KeyNext ==
    \/ \E key \in Keys : KeyPress(key)
    \/ KeyOpenWhich
    \/ KeySupplyEscapes
    \/ KeyDispatchEscape

KeyFairness == WF_conformance(KeyDispatchEscape)

KeyModeTrieWins ==
    [][ /\ (\A key \in {"j", "k"} :
              ((K.mode \in KeyTrieModes /\ K.shown = "none" /\ K.prefix = "none" /\ KeyPress(key)) =>
                  K'.prefix = key /\ K'.mode = K.mode /\ K'.count = K.count /\ K'.opCount = K.opCount))
        /\ ((K.mode \in KeyTrieModes /\ K.shown = "none" /\ KeyPress("h")) =>
              /\ K'.route = "mode-trie"
              /\ K'.result = IF K.prefix = "none" THEN "root-binding" ELSE K.prefix
              /\ K'.prefix = "none" /\ K'.mode = K.mode
              /\ K'.count = K.count /\ K'.opCount = K.opCount)
        /\ ((K.prefix = "normal-g" /\ KeyPress("Space")) =>
              K'.shown = "none" /\ K'.prefix = "none" /\ K'.count = 0)
        /\ ((K.prefix \in {"j", "k"} /\ KeyPress("d")) =>
              /\ K'.prefix = "none"
              /\ CASE K.mode = "visual" -> K'.mode = "visual" /\ K'.count = 0 /\ K'.result = "prefix-miss"
                    [] K.mode = "operator" -> K'.mode = "normal" /\ K'.result = "prefix-miss"
                    [] OTHER -> K'.result = "text")
      ]_conformance

KeyLeaderParentAndOwner ==
    [][ /\ ((K.shown # "none" /\ \E key \in {"f", "b", "x", "Backspace"} :
                  KeyPress(key) /\ (K.vim # "none" \/ K'.result # "ignored")) =>
               K'.route = IF K.vim = "none" THEN "which-key" ELSE "vim")
        /\ ((K.shown # "none" /\ Len(K.parents) > 0 /\ KeyPress("Backspace")) =>
               /\ K'.shown = Head(K.parents) /\ K'.parents = Tail(K.parents) /\ K'.count = K.count
               /\ K'.vim = IF K.vim = "none" THEN "none" ELSE Head(K.parents))
        /\ ((K.shown # "none" /\ KeyPress("x")) => K'.result = K.shown /\ K'.shown = "none")
        /\ ((K.shown # "none" /\ (KeyPress("Escape") \/ KeyDispatchEscape \/
               (K.parents = <<>> /\ KeyPress("Backspace")))) =>
               /\ K'.result = "leader-cancel"
               /\ K'.shown = "none" /\ K'.vim = "none" /\ K'.parents = <<>> /\ K'.count = 0)
        /\ ((K.shown # "none" /\ (KeyPress("Escape") \/ KeyDispatchEscape)) => K'.route = "which-key")
      ]_conformance

KeyLeaderEntryAndMiss ==
    [][ /\ ((K.mode \in {"normal", "visual"} /\ K.shown = "none" /\ K.prefix = "none" /\ KeyPress("Space")) =>
               K'.vim = KeyLeaderRoot(K.mode) /\ K'.shown = K'.vim)
        /\ (KeyOpenWhich => K'.vim = "none" /\ K'.shown = "normal-root")
        /\ ((K.mode = "normal" /\ K.shown # "none" /\ KeyPress("i")) =>
               /\ K'.shown = "none" /\ K'.vim = "none"
               /\ IF K.vim = "none" THEN K'.mode = "insert" /\ K'.route = "builtin"
                  ELSE K'.mode = "normal" /\ K'.route = "vim")
      ]_conformance

KeyEscapesReachNormal ==
    (K.escapes > 0) ~> (K.escapes = 0 /\ KeyResting)

KeyEscapesFinishClean ==
    [][ (K.escapes = 1 /\ KeyDispatchEscape) => KeyResting' ]_conformance

-----------------------------------------------------------------------------
(* Debounce bridge lifetimes: the first arm in each new bridge can have the same generation. *)

D == conformance
DebounceRefs == 1..2
NoTimer == <<0, 0>>

DebounceInit ==
    D = [next |-> 1, armed |-> NoTimer, mail |-> {}, sent |-> {}]

DebounceArm ==
    /\ D.next \in DebounceRefs
    /\ D.armed = NoTimer
    /\ LET timer == <<D.next, 1>>
       IN D' = [D EXCEPT !.next = @ + 1, !.armed = timer, !.mail = @ \cup {timer}]

\* A canceled timer can already be in the mailbox. Its reference is still distinct from the next arm.
DebounceDismiss ==
    /\ D.armed # NoTimer
    /\ D' = [D EXCEPT !.armed = NoTimer]

DebounceTimeout(timer) ==
    /\ timer \in D.mail
    /\ LET drained == [D EXCEPT !.mail = @ \ {timer}]
           matches == timer = D.armed \/
                     (Fault = "debounce_matches_generation" /\ timer[2] = D.armed[2])
       IN D' = IF matches
               THEN [drained EXCEPT !.armed = NoTimer, !.sent = @ \cup {D.armed[1]}]
               ELSE drained

DebounceNext ==
    \/ DebounceArm
    \/ DebounceDismiss
    \/ \E timer \in D.mail : DebounceTimeout(timer)

DebounceStaleTimeoutInert ==
    [][ \A timer \in D.mail : (timer # D.armed /\ DebounceTimeout(timer)) =>
           D' = [D EXCEPT !.mail = @ \ {timer}] ]_conformance

DebounceCurrentTimeoutSends ==
    [][ (D.armed # NoTimer /\ DebounceTimeout(D.armed)) =>
           D'.armed = NoTimer /\ D'.sent = D.sent \cup {D.armed[1]} ]_conformance

-----------------------------------------------------------------------------
(* Ownership during interrupt, completion retirement, and deferred background confirmation. *)

I == conformance
InputInit ==
    I = [mode |-> "normal", pending |-> "none", overlay |-> "none",
         ordered |-> "idle", extension |-> "none", routed |-> "none"]

InputRestingEditor ==
    I.mode = "normal" /\ I.pending = "none" /\ I.overlay = "none"

InputResting ==
    InputRestingEditor /\ I.ordered = "idle"

InputMayPromote ==
    InputResting \/ (Fault = "extension_overtakes_queued_input" /\ InputRestingEditor /\ I.ordered = "queued")

InputHiddenCompletion ==
    I.overlay \in {"completion_debouncing", "completion_pending", "completion_hidden", "completion_idle"}

InputBoundaryBlocked ==
    I.extension = "queued" /\ InputResting /\ Fault # "extension_skips_boundary"

InputPicker ==
    /\ I.mode # "extension_confirm"
    /\ ~InputBoundaryBlocked
    /\ I' = IF I.overlay = "none"
            THEN [I EXCEPT !.overlay = "picker", !.pending = "none", !.routed = "picker-opened"]
            ELSE [I EXCEPT !.routed = "picker-refused"]

InputBeginCompletion ==
    /\ I.mode = "insert"
    /\ I.overlay = "none"
    /\ I' = [I EXCEPT !.overlay = "completion_debouncing", !.routed = "completion-armed"]

InputFlushCompletion ==
    /\ I.overlay = "completion_debouncing"
    /\ I' = [I EXCEPT !.overlay = "completion_pending"]

\* A provider snapshot can contain no visible rows while more results or an incomplete provider's retrigger are still possible.
InputSettleCompletion(result) ==
    /\ I.overlay \in {"completion_pending", "completion_hidden"}
    /\ I' = CASE result = "visible" ->
                 [I EXCEPT !.routed = "candidates-ready", !.overlay = "completion_ready"]
              [] result \in {"outstanding", "retriggerable"} ->
                 [I EXCEPT !.routed = "candidates-hidden", !.overlay = "completion_hidden"]
              [] result = "finished-empty" ->
                 [I EXCEPT !.routed = "completion-empty",
                           !.overlay = IF Fault = "retain_empty_completion" THEN "completion_idle" ELSE "none"]

InputKey(key) ==
    /\ ~InputBoundaryBlocked
    /\ CASE key = "Ctrl-G" /\ I.overlay = "picker" ->
               I' = [I EXCEPT !.overlay = "none", !.routed = "picker",
                              !.mode = IF Fault = "picker_interrupt_resets_vim" THEN "normal" ELSE I.mode]
         [] key = "Enter" /\ I.mode = "insert" /\ I.overlay # "picker" ->
               LET claimed == I.overlay = "completion_ready" \/
                              (Fault = "empty_completion_claims_enter" /\ I.overlay = "completion_pending") \/
                              (Fault = "hidden_completion_claims_enter" /\ I.overlay = "completion_hidden")
               IN I' = [I EXCEPT !.routed = IF claimed THEN "completion" ELSE "editor",
                                 !.overlay = IF claimed THEN "none" ELSE I.overlay]
         [] key = "Escape" /\ I.overlay \in {"picker", "completion_ready"} ->
               I' = [I EXCEPT !.overlay = "none", !.routed = "cancel-overlay"]
         [] key = "Escape" /\ I.mode # "extension_confirm" ->
               IF InputHiddenCompletion /\ Fault = "hidden_completion_claims_escape"
               THEN I' = [I EXCEPT !.overlay = "none", !.routed = "cancel-overlay"]
               ELSE I' = [I EXCEPT !.mode = "normal", !.pending = "none", !.overlay = "none", !.routed = "vim"]
         [] key \in {"i", "v", "2", "g", "Space"} /\ InputResting ->
               I' = [I EXCEPT !.mode = CASE key = "i" -> "insert" [] key = "v" -> "visual" [] OTHER -> "normal",
                              !.pending = CASE key = "2" -> "count" [] key = "g" -> "sequence"
                                            [] key = "Space" -> "which-key" [] OTHER -> "none",
                              !.routed = "vim"]
         [] OTHER -> FALSE

EnterExtension(i) ==
    [i EXCEPT !.mode = "extension_confirm", !.extension = "active"]

InputOfferExtension ==
    /\ I.extension = "none"
    /\ I' = IF InputMayPromote \/ Fault = "extension_steals_input"
            THEN EnterExtension(I)
            ELSE [I EXCEPT !.extension = "queued"]

InputResumeExtension ==
    /\ I.extension = "queued"
    /\ InputMayPromote
    /\ Fault # "extension_never_resumes"
    /\ I' = EnterExtension(I)

InputFinishExtension ==
    /\ I.extension = "active"
    /\ I' = [I EXCEPT !.extension = "none", !.mode = "normal"]

InputAcceptOrdered ==
    /\ InputResting
    /\ ~InputBoundaryBlocked
    /\ I' = [I EXCEPT !.ordered = "suspended"]

InputQueueOrdered ==
    /\ I.ordered = "suspended"
    /\ I' = [I EXCEPT !.ordered = "suspended-with-tail"]

InputResumeOrdered ==
    /\ I.ordered \in {"suspended", "suspended-with-tail"}
    /\ I' = [I EXCEPT !.ordered = IF I.ordered = "suspended-with-tail" THEN "queued" ELSE "idle"]

InputDrainOrdered ==
    /\ I.ordered = "queued"
    /\ \/ I' = [I EXCEPT !.ordered = "idle", !.routed = "ordered-tail"]
       \/ I' = [I EXCEPT !.ordered = "idle", !.mode = "insert", !.routed = "ordered-tail"]
       \/ I' = [I EXCEPT !.ordered = "idle", !.overlay = "picker", !.routed = "ordered-tail"]

InputNext ==
    \/ /\ I.ordered = "idle"
       /\ (InputPicker \/ \E key \in {"Ctrl-G", "Enter", "Escape", "i", "v", "2", "g", "Space"} : InputKey(key))
    \/ InputBeginCompletion
    \/ InputFlushCompletion
    \/ \E result \in {"visible", "outstanding", "retriggerable", "finished-empty"} : InputSettleCompletion(result)
    \/ InputAcceptOrdered
    \/ InputQueueOrdered
    \/ InputResumeOrdered
    \/ InputDrainOrdered
    \/ InputOfferExtension
    \/ InputResumeExtension
    \/ InputFinishExtension

InputFairness == WF_conformance(InputResumeExtension)

InputPickerInterruptPreservesVim ==
    [][ (I.overlay = "picker" /\ InputKey("Ctrl-G")) =>
           I'.overlay = "none" /\ I'.mode = I.mode /\ I'.pending = I.pending ]_conformance

InputEmptyCompletionDoesNotClaimEnter ==
    [][ (I.overlay \in {"completion_debouncing", "completion_pending", "completion_hidden", "completion_idle"} /\
          InputKey("Enter")) => I'.routed = "editor" ]_conformance

InputVisibleCompletionClaimsEnter ==
    [][ (I.overlay = "completion_ready" /\ InputKey("Enter")) =>
           I'.routed = "completion" /\ I'.overlay = "none" ]_conformance

InputEmptyCompletionReleasesPickerSlot ==
    [][ InputSettleCompletion("finished-empty") => I'.overlay = "none" ]_conformance

InputPickerAfterEmptyOpens ==
    [][ (I.routed = "completion-empty" /\ InputPicker) =>
           I'.overlay = "picker" /\ I'.routed = "picker-opened" ]_conformance

InputVisibleCompletionOwnsEscape ==
    [][ (I.mode = "insert" /\ I.overlay = "completion_ready" /\ InputKey("Escape")) =>
           I'.overlay = "none" /\ I'.mode = "insert" /\ I'.routed = "cancel-overlay" ]_conformance

InputHiddenCompletionPassesEscapeToVim ==
    [][ (I.mode = "insert" /\ InputHiddenCompletion /\ InputKey("Escape")) =>
           I'.mode = "normal" /\ I'.overlay = "none" /\ I'.pending = "none" /\ I'.routed = "vim" ]_conformance

InputExtensionDefersWhileBusy ==
    [][ (~InputResting /\ InputOfferExtension) =>
           I' = [I EXCEPT !.extension = "queued"] ]_conformance

InputExtensionOnlyEntersAtRest ==
    [][ (I.extension # "active" /\ I'.extension = "active") => InputResting ]_conformance

InputDeferredExtensionCanResume ==
    (I.extension = "queued" /\ InputResting) => ENABLED InputResumeExtension

InputPromotesAtFirstBoundary ==
    [][ (I.extension = "queued" /\ InputResting) => I'.extension = "active" ]_conformance

InputDeferredExtensionResumes ==
    (I.extension = "queued" /\ InputResting) ~> (I.extension = "active")

=============================================================================
