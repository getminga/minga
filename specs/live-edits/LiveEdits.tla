----------------------------- MODULE LiveEdits -----------------------------
(***************************************************************************)
(* A bounded model of ADR-0012 (docs/adr/0012-live-edits.md), decisions 4  *)
(* to 8 and 12: Minga's live buffer call, parked requests, stop, keep and  *)
(* reject, and the per-file checkpoint record, with a crash and an outside *)
(* writer at every step.                                                   *)
(*                                                                         *)
(* This model verifies the ordering, durability, and cancellation rules  *)
(* of ADR-0012 (decisions 4 to 8 and 12) across the Elixir implementation.*)
(*                                                                         *)
(* How text is represented. A file's text is a set of atoms, one per edit. *)
(* M1 and M2 are Minga's edits, U1 and U2 are yours, and O1 is an outside  *)
(* change (a git checkout or a formatter in your terminal). Each atom sits *)
(* in one file and one region of it; Init explores every placement. The   *)
(* buffer keeps an author map from atom to author, and its text is the set *)
(* of atoms with an author. A digest is the text itself, which is an exact *)
(* hash with no collisions. A Minga edit "still matches" when the text of  *)
(* its region equals the text it read, which is the abstract form of       *)
(* decision 5's "each old text still matches exactly once".               *)
(*                                                                         *)
(* Three kinds of state are kept apart so a crash loses exactly what it    *)
(* would really lose:                                                      *)
(*   disk  the file bytes, which survive a crash;                          *)
(*   rec   the session store record per file, which survives a crash: one *)
(*         committed and at most one pending checkpoint, each an author    *)
(*         map whose text is its digest key (decision 7);                  *)
(*   buf   everything in the buffer process (text, saved point, mailbox,   *)
(*         parked queue, the call in progress), which a crash loses.       *)
(*                                                                         *)
(* Map from each action to the ADR-0012 decision it represents and to the *)
(* code.                                                                   *)
(*                                                                         *)
(* Action            | ADR-0012                     | Code                 *)
(* ------------------+------------------------------+--------------------- *)
(* TaskIssue         | 3, 12 multi-file order       | WorkspaceEditApplier.apply/4 (workspace_edit_applier.ex:65), Session.plan_workspace_edit/3 (session.ex:596), Tools.mutate_file/3 (tools.ex:522), Tool.Context.conditional_mutate/4 (context.ex:247), ToolRouter.conditional_mutate/5 (tool_router.ex:74) *)
(* HEdit (park)      | 4, 5 the wait is a parked call | Buffer.Process.conditional_mutate/6 (process.ex:618), minga_write/3 (process.ex:5230), MingaWaits.park/2 (minga_waits.ex:45) *)
(* HEdit, TryEdit    | 5 match, 7 checks in one call | Buffer.Process.write_checked/5 (process.ex:5379), CancellationGate.check_mutation/3 (cancellation_gate.ex:278), Buffer.EffectAdmission.claim/1 (effect_admission.ex:59) *)
(* StartWrite        | 7 pending checkpoint first  | Buffer.Process.write_minga_file/6 (process.ex:5691), write_pending_minga_record/2 (process.ex:5727), write_clean_record/3 (process.ex:6634), stage_save_checkpoint/3 (process.ex:9807), Swap.put_checkpoint/4 (swap.ex:168) *)
(* PhaseStep         | 7 pre-rename check, atomic rename, commit | Persistence.LocalWriter.write/5 (local_writer.ex:24), Buffer.Process.disk_check/4 (process.ex:5614), write_minga_file/6 (process.ex:5691), settle_minga_write/5 (process.ex:5769), publish_saved_checkpoint/3 (process.ex:9889) *)
(* RetryStep         | 5 retry in arrival order     | Buffer.Process.retry_minga_waits/1 (process.ex:5285), CancellationGate.wait_cancelled?/2 (cancellation_gate.ex:289), MingaWaits.take_all/1 (minga_waits.ex:50) *)
(* HUndo, HRetryWake | 5, 6 undo to saved text posts a FIFO retry before replying | Buffer.Process.restore_swap/1, retry_minga_waits_soon/1, handle_info(:retry_minga_waits) (process.ex); UndoHistory.flip/5 (undo_history.ex) *)
(* HSave, AutoSaveFires | 4 save releases wait, one-shot auto-save | Buffer.Process.save_current_reply/1 (process.ex:5091), write_and_mark_saved/4 (process.ex:9789), auto_save_file/2 (process.ex:9963), handle_info({:auto_save, _}) (process.ex:6280,6298), raise_auto_save_conflict/3 (process.ex:9992), Persistence.changed_since_saved?/3 (persistence.ex:193), LocalWriter.write/5 (local_writer.ex:24) *)
(* AnswerPrompt      | 6 conflict prompt recovery   | FileEventHandler.handle/2 (file_event_handler.ex:79), ConflictPrompt.handle_key/3 (conflict_prompt.ex:29,53,79), Buffer.Process :force_save/:reload (process.ex:3210,3217) *)
(* PressStop, TaskHandleStop, HStop | 5, 12 stop seals gate and drops waits | Session.stop_turn/2 (session.ex:444), stop_active_turn/1 (session.ex:6550), abort_turn/2 (session.ex:6561), CancellationGate.cancel_turn/2 (cancellation_gate.ex:117), cancel_session/1 (cancellation_gate.ex:141), interrupt_live_effects/2 (session.ex:9455), stop_save_waits/1 (session.ex:9512), LiveEffects.seal/1 (live_effects.ex:51), settle_claimed/1 (live_effects.ex:62), Buffer.Process.drop_minga_waits/2 (process.ex:654,2995), MingaWaits.drop_task/2 (minga_waits.ex:63) *)
(* StartRejectHere, HDropY | 6 SPC a d holds reject gate | RejectWorkflow.reject_change/3 (reject_workflow.ex:85), confirm_change/2 (reject_workflow.ex:143), CancellationGate.begin_reject_save/2 (cancellation_gate.ex:178), end_reject_save/1 (cancellation_gate.ex:202) *)
(* HDropSave         | 6 y drops and saves in one call | BufferManagement.save_then_reject/4 (buffer_management.ex:2529), save_then_now/5 (buffer_management.ex:2584), Buffer.Process.save_task_reject/4 (process.ex:2093,3191 -> save_task_reject_reply/3:5049 -> save_transformed_task_reject/3:5060) *)
(* StartUndoTask     | 6 SPC a u stops, saves offered, rejects | RejectWorkflow.confirm_task/2 (reject_workflow.ex:335), save_next/2 (reject_workflow.ex:367), reject_everywhere/2 (reject_workflow.ex:375), stop_running/2 (reject_workflow.ex:476), TaskReject.decide/3 (task_reject.ex:118) *)
(* HReject           | 6 reject checks offer and restores file | Buffer.Process.reject_to_disk/4 (process.ex:5810), authorize_task_reject/2 (process.ex:5931), check_reject_disk/1 (process.ex:5966), InFileReview.decide/5 (in_file_review.ex:149) *)
(* CaptureReviewBufferTarget, DispatchReviewBufferReject, HReviewBufferReject, FinishWrite | 6 exact units and revision, dirty refusal or clean write with task/file fence (#5869) | TaskReviewWorkflow.decide_job/2 and decide_buffer/3 (task_review_workflow.ex), BlockedReviewWorkflow.decide_prepared/2 (blocked_review_workflow.ex), Buffer.Process :prepare_review, :decide_review, drop_task_waits/2, minga_write/3 and retry_minga_wait/2 (process.ex) *)
(* HKeep             | 6 keep writes checkpoint     | Buffer.Process.finish_keep/4 (process.ex:9091), commit_review_swap/3 (process.ex:9339), InFileReview.decide/5 (in_file_review.ex:149) *)
(* Reload, Watcher   | 7 digest disk check, 10 reload | UndoHistory.reload/3 (undo_history.ex:303), Buffer.Process.reload_text/3 (process.ex:5172) *)
(* HRevert           | 10 :e! takes the reload path | Buffer.Process :reload (process.ex:3217), UndoHistory.reload/3 (undo_history.ex:303) *)
(* HUndo             | 2 undo by author (#4048)     | Buffer.Process :undo/:redo (process.ex:4312), move_history/3 (process.ex:8617), restore_swap/1 (process.ex:9024), SaveState.restore_version/2 (save_state.ex:64) *)
(* OutsideWrite      | 7 outside change             | the environment *)
(* OrderlyTerminate  | 8, 7 buffer close/terminate   | Buffer.Process.terminate/2 (process.ex:6678), discard_configured_swap/1 (process.ex:6864), flush_swap_for_crash/2 (process.ex:6758) *)
(* Crash             | 7 abrupt OS death             | disk and Minga.Session.Swap (swap.ex) survive without running terminate/2 *)
(* Restart, Reopen   | 7 "Opening a file"           | Swap.Recovery.clean_for/3 (recovery.ex:301), UndoHistory.restore_snapshot/3 (undo_history.ex:422), Buffer.Process.attach_saved_review/2 (process.ex:6790), commit_saved_review_takeover/2 (process.ex:6883) *)
(*                                                                         *)
(* Switches. The reversed orderings of AC 4 are FileBeforePending,         *)
(* SaveBeforeDrop and StopWaitsForSave. MatchBeforeReload,                 *)
(* CancelOnlyParked, AutoSaveSkipsOnConflict, ClearYGateOnSave,           *)
(* HoldOriginOnUndoFail=FALSE, MarkPendingOnStagedFail=FALSE and           *)
(* MarkPendingOnUnstagedFail=FALSE guard the model's bug checks. The       *)
(* resolution switches (RetryOnClean, CommitOnOpen, RestoreNearest,        *)
(* DropAndSaveAtomic, CancelFlags, UndoWaitsForHalt, HoldOriginOnUndoFail, *)
(* MarkPendingOnStagedFail, MarkPendingOnUnstagedFail) are all enabled in  *)
(* every must-pass config (LiveEdits.cfg, checks/*.cfg, simulate.cfg).     *)
(* Turning any one off (or setting ClearYGateOnSave=TRUE) is checked under *)
(* bugs/*.cfg.                                                             *)
(*                                                                         *)
(* Both Stop (Cmd-.) and reject confirmation (y on SPC a d or SPC a u)     *)
(* enforce press-time cancellation (CancelFlags). OfferRejectHere and      *)
(* OfferUndoTask capture presented file revisions before y confirmation.   *)
(* SPC a d holds yPending across save and reject completion or refusal so  *)
(* newly clean buffers still drop queued edits. SPC a u waits for Stop,    *)
(* finishes required saves before any reject, skips failed saves and holds *)
(* the origin file whenever any file fails while permitting partial        *)
(* rejection of succeeded non-origin files (UndoTaskContract, checking at  *)
(* actual reject writes and retaining the outcome across completion). Both *)
(* reject paths refuse stale revisions or external disk changes in HReject.*)
(* Task review and blocked review share one exact-unit decision. The      *)
(* captured target carries both the units and their review revision. A    *)
(* dirty file visibly refuses without changing bytes, review, or waits.   *)
(* Undo back to saved text invalidates the earlier revision and queues a   *)
(* retry before the buffer can serve a fresh observation. A clean current *)
(* target therefore has no parked work in these schedules. On disk       *)
(* success the reject affects only the named units, settles matching      *)
(* parked waits if any, and fences queued and later requests before       *)
(* replying. Failure and stale targets arm no fence. The fence belongs to  *)
(* the selected task and file, survives save and buffer reopen while the   *)
(* task can issue work, and leaves other files and tasks alone. Merely     *)
(* dispatching another edit is not explicit reapproval.                   *)
(* AutoSaveFires clears a one-shot autoSaveArmed timer on failure or       *)
(* conflict, and HForce clears blocked only after the force-save succeeds. *)
(* Minga writes distinguish pre-rename cancellation checks from OS rename, *)
(* checkpoint rollback on failure/cancellation is fallible and carries     *)
(* surviving pending records until deferred dirty swap republish, next     *)
(* write, or termination, and OrderlyTerminate (which can flush cpPending  *)
(* on close or BEAM crash) is distinct from abrupt OS Crash. CrashSafeNow  *)
(* splits DirtySwapSeed unpersisted memory windows into InMemCpUnreviewed  *)
(* (staged save pending+saved failures) and InMemCpKeptUnstaged (dirty     *)
(* Keep followed by an intentionally unstaged save before checkpoint       *)
(* publish, matching process.ex:10015-10017 and recovery.ex:471) plus      *)
(* per-atom lostCpAtoms, so all live writes, kept attributions with a      *)
(* prior saved checkpoint, and post-reopen writes remain checked.          *)
(***************************************************************************)
EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    AutoSave,             \* auto-save is on (the default, decision 4)
    MaxCrash,             \* abrupt crashes of the whole OS process (no terminate/2 flush)
    MaxClose,             \* orderly buffer terminations that can run terminate/2 flush
    MaxOutside,           \* outside writes
    MaxFail,              \* failed atomic file writes
    MaxReview,            \* keep / SPC a d / SPC a u commands
    DirtySwapSeed,        \* allow a dirty-only swap with Minga attribution and no saved checkpoint (#5780 witness)
    Shapes,               \* the task's call shapes: "multi" sends the second edit only after the first is done; "parallel"
                          \* may send it at any time, so its runs include every "multi" run
    AtomFiles,            \* the files edits may be placed in: {"f1"} or {"f1", "f2"}
    UserNearEdits,        \* place your edits only in files that a Minga edit or the outside change also touches
    M2Files,              \* the files Minga's second edit may start in; a slice that is too big splits its initial states by this (and M2Regions, U1Files, U1Regions, U2Files, U2Regions, O1Files, O1Regions), and the slices together cover them all
    M2Regions,            \* the regions Minga's second edit may start in
    U1Files,              \* the files your first edit may start in
    U1Regions,            \* the regions your first edit may start in
    U2Files,              \* the files your second edit may start in
    U2Regions,            \* the regions your second edit may start in
    O1Files,              \* the files an outside change may start in (when MaxOutside > 0)
    O1Regions,            \* the regions an outside change may start in (when MaxOutside > 0)
    \* Reversed orderings (AC 4). FALSE is the ADR's ordering.
    FileBeforePending,    \* write the file before the pending checkpoint
    SaveBeforeDrop,       \* SPC a d's y saves before it drops parked requests
    StopWaitsForSave,     \* stop leaves parked requests waiting for a save
    \* Regressions that guard the model's own checks. FALSE in every other config.
    MatchBeforeReload,    \* a Minga edit is matched against the buffer from before the disk check's reload
    CancelOnlyParked,     \* with CancelFlags, stop marks only requests already parked at the press
    AutoSaveSkipsOnConflict, \* auto-save skips silently when disk changed instead of raising the conflict prompt
    ClearYGateOnSave,     \* SPC a d clears yPending right after save completion before reject runs
    \* Proposed resolutions. FALSE is ADR-0012 as written.
    RetryOnClean,         \* retry parked requests whenever the buffer becomes clean, not only after a save
    CommitOnOpen,         \* opening a file writes what the buffer restored as the committed checkpoint and clears pending
    RestoreNearest,       \* when neither checkpoint matches the disk, restore the nearer one, not always the committed one
    DropAndSaveAtomic,    \* SPC a d's y drops the parked requests and saves in one buffer call, so nothing parks in between
    CancelFlags,          \* the alternative stop resolution: stop and y mark the request cancelled at the press
    UndoWaitsForHalt,     \* SPC a u's y waits until the stopped task has halted before rejecting
    HoldOriginOnUndoFail, \* SPC a u holds the origin file whenever any file's save or reject fails
    MarkPendingOnStagedFail, \* failed staged-save checkpoint promotion sets cpPending=TRUE (#5780)
    MarkPendingOnUnstagedFail, \* failed unstaged-save checkpoint promotion sets cpPending=TRUE (process.ex:10108)
    UserAnswersPrompts    \* liveness assumes you eventually save (:w when auto-save is off or disk changed) and answer save prompts (:w! or :e!)

\* Check the review-buffer entry point in its own slice and simulation; the existing slices still cover SPC a d and SPC a u.
ExploreReviewBuffer == FALSE
ExploreOtherReviewTask == FALSE
ExerciseReviewBuffer == TRUE
ReviewBufferFault == "none"
MemoryOnlyReviewReject == "memory_only"
MissingReviewFence == "missing_fence"
FileWideReviewFence == "file_wide"
TaskWideReviewFence == "task_wide"
ForgetReviewFenceOnReopen == "forget_on_reopen"
IgnoreReviewRevision == "ignore_revision"
RejectUnselectedUnits == "unselected_units"

Files   == {"f1", "f2"}
Regions == {"ra", "rb"}
MAtoms  == {"M1", "M2"} \cup (IF ExploreOtherReviewTask THEN {"M3"} ELSE {})
UAtoms  == {"U1", "U2"}
Atoms   == MAtoms \cup UAtoms \cup {"O1"}
Reqs    == {"r1", "r2"} \cup (IF ExploreOtherReviewTask THEN {"r3"} ELSE {})
Authors == {"none", "user", "minga", "kept", "untracked"}

Atom(r) == [r1 |-> "M1", r2 |-> "M2", r3 |-> "M3"][r]
Owner(a) == IF a = "M3" THEN "other" ELSE "task"

\* Terminal request states.
Done == {"applied", "refused", "dropped", "skipped", "lost", "failed"}

\* Eager record representation avoids TLC's lazy FcnLambdaValue EXCEPT-chain evaluation bug in -simulate mode.
AuthRec(m1, m2, m3, u1, u2, o1) == [M1 |-> m1, M2 |-> m2, M3 |-> m3, U1 |-> u1, U2 |-> u2, O1 |-> o1]
EmptyAuth == AuthRec("none", "none", "none", "none", "none", "none")
NoCp == [has |-> FALSE, au |-> EmptyAuth]
Cp(au) == [has |-> TRUE, au |-> au]
Text(au) == {a \in Atoms : au[a] # "none"}

IdlePh == [st |-> "idle", kind |-> "none", nxt |-> EmptyAuth, r |-> "none", from |-> "none", staged |-> FALSE]

\* Once a request reaches Done, nothing reads its target text, cancel flag, or per-request ghost flags.
RetireReq(st) == [st |-> st, read |-> {}, cancel |-> FALSE]
RetireG(gg, rs) ==
    [gg EXCEPT !.stopSeen = [r \in Reqs |-> @[r] /\ r \notin rs],
               !.yPark = [r \in Reqs |-> @[r] /\ r \notin rs],
               !.pressPark = [r \in Reqs |-> @[r] /\ r \notin rs],
               !.yReleased = [r \in Reqs |-> @[r] /\ r \notin rs]]

ClosedBuf == [open |-> FALSE, au |-> EmptyAuth, saved |-> {}, rev |-> 0, inbox |-> <<>>,
              parked |-> <<>>, retryQ |-> <<>>, ph |-> IdlePh, blocked |-> FALSE,
              autoSaveArmed |-> FALSE, memCp |-> NoCp, cpPending |-> FALSE]

NoReviewTarget == [f |-> "none", rev |-> 0, units |-> {}]
IdleEditor == [prog |-> <<>>, wait |-> FALSE, mode |-> "none", skip |-> {}, hold |-> FALSE,
               offered |-> {}, origin |-> "none", offerRev |-> [f \in Files |-> 0], unsaved |-> {}, units |-> {}]
NormEd(ed) == IF ~ed.wait /\ ed.prog = <<>> THEN IdleEditor ELSE ed

VARIABLES
    cfg,     \* [place, shape]: where each atom lands, and whether the task's two edits are one multi-file call or two parallel calls
    disk,    \* [Files -> SUBSET Atoms]
    rec,     \* [Files -> [committed, pending, dirty]]
    buf,     \* [Files -> buffer process state]
    editor,  \* [prog, wait, mode, ...]: the editor's current offer or command, one synchronous call at a time
    task,    \* [alive, pressed, handled]
    req,     \* [Reqs -> [st, read, cancel]]
    cnt,     \* bounded counters
    typed,   \* [UAtoms -> BOOLEAN]
    g        \* ghost state for the properties

vars == <<cfg, disk, rec, buf, editor, task, req, cnt, typed, g>>

FileOf(a) == cfg.place[a][1]
RegOf(a)  == cfg.place[a][2]
ReqFile(r) == FileOf(Atom(r))
ReqPair(r) == <<Owner(Atom(r)), ReqFile(r)>>
UnitPairs(f, units) == {<<Owner(a), f>> : a \in units}

RegionText(au, r) == {a \in Text(au) : RegOf(a) = RegOf(Atom(r))}
Dirty(b) == Text(b.au) # b.saved
Busy(b) == b.ph.st # "idle" \/ b.retryQ # <<>>
EditorIdle == ~editor.wait /\ editor.prog = <<>> /\ editor.mode = "none"
HasOffer(ed, f) == f \in ed.offered \/ (\E i \in 1..Len(ed.prog) : ed.prog[i].f = f)
\* Only equality to a single observation matters: 0 is current and 1 is stale until the next capture.
BumpRev(f, ed) == IF HasOffer(ed, f) \/ g.reviewTarget.f = f THEN 1 ELSE 0

\* Decision 7, "Opening a file".
\* Restoring a checkpoint against its stored text and recording the difference to the disk as untracked.
RestoreAt(au, a, d) == IF a \in d THEN IF au[a] # "none" THEN au[a] ELSE "untracked" ELSE "none"
RestoreAgainst(au, d) ==
    AuthRec(RestoreAt(au, "M1", d), RestoreAt(au, "M2", d), RestoreAt(au, "M3", d),
            RestoreAt(au, "U1", d), RestoreAt(au, "U2", d), RestoreAt(au, "O1", d))

\* Decision 10: reload is a history edit. Text the buffer and the new disk share keeps its author; new text is untracked.
Reload(f, b, d, ed) == [b EXCEPT !.au = RestoreAgainst(b.au, d), !.saved = d, !.rev = BumpRev(f, ed), !.autoSaveArmed = FALSE]

\* :e! drops your unsaved edits, then reloads (decision 10).
DropUnsaved(b) ==
    [b EXCEPT !.au = AuthRec(b.au.M1, b.au.M2, b.au.M3, IF "U1" \in b.saved THEN b.au.U1 ELSE "none",
                             IF "U2" \in b.saved THEN b.au.U2 ELSE "none", b.au.O1)]

\* How far a checkpoint's text is from the disk: the size of the difference.
Dist(cp, d) == Cardinality((Text(cp.au) \ d) \cup (d \ Text(cp.au)))

OpenAuth(r, d) ==
    IF r.committed.has /\ Text(r.committed.au) = d THEN r.committed.au
    ELSE IF r.pending.has /\ Text(r.pending.au) = d THEN r.pending.au
    \* Proposed (RestoreNearest heuristic): when neither checkpoint matches disk, restore whichever checkpoint is nearer
    \* the disk by edit distance. Ties fall back to the committed checkpoint, which can leave surviving pending text untracked
    \* when an external edit puts the file equidistant between committed and pending checkpoints.
    ELSE IF RestoreNearest /\ r.pending.has /\ (~r.committed.has \/ Dist(r.pending, d) < Dist(r.committed, d))
         THEN RestoreAgainst(r.pending.au, d)
    \* Otherwise restore the committed checkpoint (an absent one has no text and no authors).
    ELSE RestoreAgainst(r.committed.au, d)

KeepAt(x) == IF x = "minga" THEN "kept" ELSE x
RejectAt(au, units, a) == IF a \in units /\ au[a] = "minga" THEN "none" ELSE au[a]
Relabel(au) == AuthRec(KeepAt(au.M1), KeepAt(au.M2), KeepAt(au.M3), au.U1, au.U2, au.O1)
RejectAu(au, units) == AuthRec(RejectAt(au, units, "M1"), RejectAt(au, units, "M2"), RejectAt(au, units, "M3"),
                              au.U1, au.U2, au.O1)

\* Who really wrote each atom, kept independently of the buffer and the record: Minga's edits are Minga's (kept once you keep
\* them), yours are yours, and the outside change is untracked.
Truth(a) ==
    IF a \in MAtoms THEN IF a \in g.kept THEN "kept" ELSE "minga"
    ELSE IF a \in UAtoms THEN "user"
    ELSE "untracked"

\* The text of a request's target region in a given text.
RegionOf(t, r) == {a \in t : RegOf(a) = RegOf(Atom(r))}

\* Ghost updates when a write puts text on disk. disk[f] is the text being replaced.
LandG(gg, f, kind, nxt, r) ==
    LET g1 == [gg EXCEPT
                 !.userSaved[f] = IF kind \in {"save", "force"} THEN gg.userSaved[f] \cup (Text(nxt) \cap UAtoms)
                                  ELSE gg.userSaved[f],
                 !.rejected = IF kind = "reject" THEN gg.rejected \cup ((disk[f] \cap MAtoms) \ Text(nxt))
                              ELSE gg.rejected,
                 !.undoRejected = IF kind = "reject" /\ editor.mode = "undo_task"
                                  THEN [gg.undoRejected EXCEPT ![f] = TRUE]
                                  ELSE gg.undoRejected,
                 !.badReviewSelection = @ \/ (kind = "reject" /\ editor.mode = "review_buffer" /\
                     (\E a \in MAtoms : nxt[a] # (IF a \in editor.units THEN "none" ELSE buf[f].au[a]))),
                 !.blind = gg.blind \/ (kind # "force" /\ "O1" \in disk[f] /\ "O1" \notin Text(nxt) /\ ~gg.windowHit[f]),
                 !.windowHit[f] = FALSE]
    IN IF kind = "minga"
       THEN [g1 EXCEPT !.landed[r] = TRUE,
                       \* AC 1: the region Minga's edit replaces is the text Minga read, unless an outside write took the
                       \* window decision 7 accepts.
                       !.stale = g1.stale \/ (~gg.windowHit[f] /\ RegionOf(disk[f], r) # req[r].read),
                       !.lateStop[r] = g1.stopSeen[r],
                       !.lateY[r] = g1.yPark[r],
                       !.lateYSave[r] = g1.yReleased[r],
                       !.latePress[r] = g1.pressPark[r],
                       !.lateUndo[r] = g1.undoPassed[f],
                       !.lateReviewBuffer = @ \/ ReqPair(r) \in g1.reviewBufferSuccesses]
       ELSE g1

\* Replies to the editor. Under SPC a d (reject_here), a failure or prompt stops the command and clears yPending[f].
\* Under SPC a u (undo_task), a failed save or reject records skip/hold so remaining files finish and origin is held.
Bad == {"prompt", "fail", "refused"}

EdDone(ed, res, f, kind, gg) ==
    IF ed.mode = "reject_here"
    THEN IF res \in Bad \/ kind = "reject"
         THEN /\ editor' = IdleEditor
              /\ g' = [gg EXCEPT !.yPending[f] = FALSE,
                                 !.yPark = [r \in Reqs |-> @[r] /\ ~(ReqFile(r) = f /\ req[r].st = "sent")]]
         ELSE IF ClearYGateOnSave /\ kind \in {"save", "drop_save"}
         THEN /\ editor' = NormEd([ed EXCEPT !.wait = FALSE])
              /\ g' = [gg EXCEPT !.yPending[f] = FALSE]
         ELSE /\ editor' = NormEd([ed EXCEPT !.wait = FALSE])
              /\ g' = gg
    ELSE IF ed.mode = "undo_task"
         THEN LET skip1 == IF res \in Bad THEN ed.skip \cup {f} ELSE ed.skip
                  hold1 == ed.hold \/ (res \in Bad)
                  edNext == NormEd([ed EXCEPT !.wait = FALSE, !.skip = skip1, !.hold = hold1])
                  gg1 == [gg EXCEPT !.undoSkip = skip1, !.undoHold = hold1]
                  gg2 == IF kind = "save" THEN [gg1 EXCEPT !.yPending[f] = FALSE]
                         ELSE IF kind = "reject"
                              THEN [gg1 EXCEPT !.undoPassed[f] = TRUE,
                                                !.undoRejected[f] = gg1.undoRejected[f] \/ (res \notin Bad \cup {"noop"})]
                         ELSE gg1
              IN /\ editor' = edNext
                 /\ g' = IF edNext = IdleEditor THEN [gg2 EXCEPT !.undoRejectStarted = FALSE] ELSE gg2
         ELSE /\ editor' = IdleEditor
              /\ g' = gg

\* The call returns now.
EdNow(from, ed, res, f, kind, gg) ==
    IF from = "editor" THEN EdDone(ed, res, f, kind, gg)
    ELSE /\ g' = gg
         /\ UNCHANGED editor

\* The call started a write; the editor waits for its commit.
EdWait(from, ed) == IF from = "editor" THEN editor' = ed ELSE UNCHANGED editor

\* The write the editor waited on finished.
EdLater(from, res, f, kind, gg) ==
    IF from = "editor" THEN EdDone(editor, res, f, kind, gg)
    ELSE /\ g' = gg
         /\ UNCHANGED editor

HasMingaAu(au) == \E a \in MAtoms : au[a] = "minga"
BaseCp(f, b) == IF CommitOnOpen THEN b.memCp ELSE rec[f].committed

InflightPreCheck(r) ==
    req[r].st = "inflight" /\ buf[ReqFile(r)].ph.st \in {"pend", "fileFirst"}

ReviewBufferFenced(r) ==
    CASE ReviewBufferFault = FileWideReviewFence -> \E pair \in g.reviewBufferFence : pair[2] = ReqFile(r)
      [] ReviewBufferFault = TaskWideReviewFence -> \E pair \in g.reviewBufferFence : pair[1] = Owner(Atom(r))
      [] OTHER -> ReqPair(r) \in g.reviewBufferFence

Cancelled(f, r) ==
    \/ ReviewBufferFenced(r)
    \/ (task.handled /\ ~StopWaitsForSave)
    \/ (CancelFlags /\ ~StopWaitsForSave /\ ((~CancelOnlyParked /\ task.pressed) \/ req[r].cancel))
    \/ (CancelFlags /\ ~SaveBeforeDrop /\ g.yPending[f])

(***************************************************************************)
(* Decision 7, the order inside one buffer call: compute the next state,   *)
(* write the pending checkpoint, write the file atomically, commit. This   *)
(* is the first I/O step, after the checks.                                *)
(***************************************************************************)
StartWrite(f, b, kind, nxt, r, from, gg, ed) ==
    LET baseCp == BaseCp(f, b)
        isStaged == kind \in {"save", "force"} /\ (HasMingaAu(b.au) \/ HasMingaAu(baseCp.au))
        pendRec == [committed |-> baseCp, pending |-> Cp(nxt), dirty |-> IF Dirty(b) THEN Cp(b.au) ELSE NoCp]
    IN IF ~FileBeforePending
       THEN IF kind \in {"minga", "reject"}
            THEN \/ /\ rec' = [rec EXCEPT ![f] = pendRec]
                    /\ buf' = [buf EXCEPT ![f] = [b EXCEPT !.ph = [st |-> "pend", kind |-> kind, nxt |-> nxt, r |-> r, from |-> from, staged |-> FALSE]]]
                    /\ g' = gg
                    /\ EdWait(from, ed)
                    /\ UNCHANGED <<disk, cnt>>
                    /\ IF kind = "minga" THEN req' = [req EXCEPT ![r].st = "inflight"] ELSE UNCHANGED req
                 \/ \* Pending checkpoint write fails before touching disk.
                    /\ cnt.fails < MaxFail
                    /\ cnt' = [cnt EXCEPT !.fails = @ + 1]
                    /\ buf' = [buf EXCEPT ![f] = IF kind = "reject" THEN [b EXCEPT !.rev = 0] ELSE b]
                    /\ IF kind = "minga"
                       THEN /\ req' = [req EXCEPT ![r] = RetireReq("failed")]
                            /\ g' = RetireG(gg, {r})
                            /\ UNCHANGED editor
                       ELSE /\ EdNow(from, ed, "fail", f, kind, gg)
                            /\ UNCHANGED req
                    /\ UNCHANGED <<disk, rec>>
            ELSE IF isStaged
                 THEN \/ /\ rec' = [rec EXCEPT ![f] = pendRec]
                         /\ buf' = [buf EXCEPT ![f] = [b EXCEPT !.ph = [st |-> "pend", kind |-> kind, nxt |-> nxt, r |-> r, from |-> from, staged |-> TRUE]]]
                         /\ g' = gg
                         /\ EdWait(from, ed)
                         /\ UNCHANGED <<disk, cnt>>
                      \/ \* A failed pending write does not stop your save (process.ex:9820).
                         /\ cnt.fails < MaxFail
                         /\ cnt' = [cnt EXCEPT !.fails = @ + 1]
                         /\ buf' = [buf EXCEPT ![f] = [b EXCEPT !.ph = [st |-> "pend", kind |-> kind, nxt |-> nxt, r |-> r, from |-> from, staged |-> TRUE]]]
                         /\ g' = gg
                         /\ EdWait(from, ed)
                         /\ UNCHANGED <<disk, rec>>
                 ELSE /\ buf' = [buf EXCEPT ![f] = [b EXCEPT !.ph = [st |-> "pend", kind |-> kind, nxt |-> nxt, r |-> r, from |-> from, staged |-> FALSE]]]
                      /\ g' = gg
                      /\ EdWait(from, ed)
                      /\ UNCHANGED <<disk, rec, cnt>>
       ELSE /\ disk' = [disk EXCEPT ![f] = Text(nxt)]
            /\ buf' = [buf EXCEPT ![f] = [b EXCEPT !.ph = [st |-> "fileFirst", kind |-> kind, nxt |-> nxt, r |-> r, from |-> from, staged |-> FALSE]]]
            /\ g' = LandG(gg, f, kind, nxt, r)
            /\ EdWait(from, ed)
            /\ UNCHANGED <<rec, cnt>>
            /\ (kind = "minga" => req' = [req EXCEPT ![r].st = "inflight"])

(***************************************************************************)
(* Decision 5: a Minga edit, first try or retry. The disk check by digest  *)
(* reloads and retries once (decision 7); then the edit applies only when  *)
(* its region still matches what Minga read.                               *)
(***************************************************************************)
TryEdit(f, b, r, fromRetry) ==
    LET b2 == IF disk[f] # b.saved THEN Reload(f, b, disk[f], editor) ELSE b
        gg == IF fromRetry THEN [g EXCEPT !.resolveLog[f] = Append(g.resolveLog[f], r)] ELSE g
    IN IF Cancelled(f, r)
       THEN /\ buf' = [buf EXCEPT ![f] = b]
            /\ req' = [req EXCEPT ![r] = RetireReq("dropped")]
            /\ g' = RetireG([gg EXCEPT !.badReviewCancel =
                                     @ \/ (ReviewBufferFenced(r) /\ ReqPair(r) \notin gg.reviewBufferSuccesses)], {r})
            /\ UNCHANGED <<disk, rec, editor, cnt>>
       ELSE IF RegionText(IF MatchBeforeReload THEN b.au ELSE b2.au, r) = req[r].read
            THEN StartWrite(f, b2, "minga", [b2.au EXCEPT ![Atom(r)] = "minga"], r, "task",
                            [gg EXCEPT !.pressPark[r] = @ \/ task.pressed,
                                       !.yPark[r] = @ \/ g.yPending[f]],
                            editor)
            ELSE /\ buf' = [buf EXCEPT ![f] = b2]
                 /\ req' = [req EXCEPT ![r] = RetireReq("refused")]
                 /\ g' = RetireG(gg, {r})
                 /\ UNCHANGED <<disk, rec, editor, cnt>>

\* The task's requests parked in a buffer.
TaskParked(b) == {b.parked[i] : i \in 1..Len(b.parked)}

RetryAll(b) == [b EXCEPT !.retryQ = b.parked, !.parked = <<>>]

MaybeRetryOnClean(b) == IF RetryOnClean /\ ~Dirty(b) /\ b.parked # <<>> THEN RetryAll(b) ELSE b

---------------------------------------------------------------------------
(* Init *)

Order(p) == (IF p[1] = "f1" THEN 0 ELSE 2) + (IF p[2] = "ra" THEN 0 ELSE 1)

\* M1 is fixed and U1 comes no later than U2: the other placements are the same runs with names swapped.
Placements ==
    {p \in [Atoms -> AtomFiles \X Regions] :
        /\ p["M1"] = <<"f1", "ra">>
        /\ p["M2"] \in {<<"f1", "ra">>, <<"f1", "rb">>, <<"f2", "ra">>}
        /\ p["M2"][1] \in M2Files
        /\ ExploreOtherReviewTask => p["M3"] = <<"f1", "ra">>
        /\ p["M2"][2] \in M2Regions
        /\ p["U1"][1] \in U1Files
        /\ p["U1"][2] \in U1Regions
        /\ p["U2"][1] \in U2Files
        /\ p["U2"][2] \in U2Regions
        /\ Order(p["U1"]) <= Order(p["U2"])
        \* Without an outside write, O1 never appears, so where it would go makes no difference.
        /\ MaxOutside = 0 => p["O1"] = <<"f1", "ra">>
        /\ MaxOutside > 0 => p["O1"][1] \in O1Files /\ p["O1"][2] \in O1Regions
        \* UserNearEdits: your edits go only into files a Minga edit or the outside change touches. A buffer nothing else
        \* touches has no Minga or outside edits, so with MaxFail = 0 in durability-*.cfg its saves cannot fail or prompt
        \* and its reload/recovery is independent of the rest. LiveEdits.cfg and ordering-other-file.cfg keep UserNearEdits
        \* = FALSE with MaxFail = 1 and MaxReview = 1 to cover cross-file save/review interaction on untouched buffers.
        \* Regions are compared only with a Minga edit's region in the same file, so in a file with no Minga edit the region
        \* an edit sits in makes no difference.
        /\ \A a \in UAtoms \cup {"O1"} : p[a][1] \notin {p["M1"][1], p["M2"][1]} => p[a][2] = "ra"
        /\ UserNearEdits =>
               \A u \in UAtoms : p[u][1] \in {p["M1"][1], p["M2"][1]} \cup (IF MaxOutside > 0 THEN {p["O1"][1]} ELSE {})}

Init ==
    LET initAu == [EmptyAuth EXCEPT !["M1"] = "minga"]
    IN /\ cfg \in [place : Placements, shape : Shapes]
       /\ disk = [f \in Files |-> {}]
       /\ rec = [f \in Files |-> IF DirtySwapSeed /\ f = "f1"
                                  THEN [committed |-> NoCp, pending |-> NoCp, dirty |-> Cp(initAu)]
                                  ELSE [committed |-> NoCp, pending |-> NoCp, dirty |-> NoCp]]
       /\ buf = [f \in Files |-> IF DirtySwapSeed /\ f = "f1"
                                  THEN [ClosedBuf EXCEPT !.open = TRUE, !.au = initAu, !.autoSaveArmed = AutoSave]
                                  ELSE [ClosedBuf EXCEPT !.open = TRUE]]
       /\ editor = IdleEditor
       /\ task = [alive |-> TRUE, pressed |-> FALSE, handled |-> FALSE]
       /\ req = [r \in Reqs |-> IF DirtySwapSeed /\ r = "r1"
                                  THEN RetireReq("skipped")
                                  ELSE [st |-> "idle", read |-> {}, cancel |-> FALSE]]
       /\ cnt = [crashes |-> 0, closes |-> 0, outsides |-> 0, fails |-> 0, reviews |-> 0]
       /\ typed = [u \in UAtoms |-> FALSE]
    /\ g = [kept |-> {},
            stale |-> FALSE,
            yPending |-> [f \in Files |-> FALSE],
            yReleased |-> [r \in Reqs |-> FALSE],
            lateYSave |-> [r \in Reqs |-> FALSE],
            landed |-> [r \in Reqs |-> FALSE],
            userSaved |-> [f \in Files |-> {}],
            rejected |-> {},
            outRemoved |-> {},
            windowHit |-> [f \in Files |-> FALSE],
            blind |-> FALSE,
            stopSeen |-> [r \in Reqs |-> FALSE],
            yPark |-> [r \in Reqs |-> FALSE],
            pressPark |-> [r \in Reqs |-> FALSE],
            undoPassed |-> [f \in Files |-> FALSE],
            undoOrigin |-> "none",
            undoHold |-> FALSE,
            undoSkip |-> {},
            undoRejectStarted |-> FALSE,
            undoRejected |-> [f \in Files |-> FALSE],
            reviewTarget |-> NoReviewTarget,
            reviewBufferSuccesses |-> {},
            reviewBufferFence |-> {},
            badDirtyReviewBuffer |-> FALSE,
            cleanReviewHadWaits |-> FALSE,
            badReviewSelection |-> FALSE,
            badReviewCancel |-> FALSE,
            lateReviewBuffer |-> FALSE,
            lostCpAtoms |-> {},
            lateStop |-> [r \in Reqs |-> FALSE],
            lateY |-> [r \in Reqs |-> FALSE],
            latePress |-> [r \in Reqs |-> FALSE],
            lateUndo |-> [r \in Reqs |-> FALSE],
            parkLog |-> [f \in Files |-> <<>>],
            resolveLog |-> [f \in Files |-> <<>>]]

---------------------------------------------------------------------------
(* The buffer process. It handles one call at a time; a write in progress *)
(* or a pending retry keeps it busy, so no keystroke lands between a       *)
(* check and the write (decision 7).                                       *)
(*                                                                         *)
(* The editor's calls are synchronous, so each is handled in the step that *)
(* makes it, whenever the buffer is not busy. Only the task's messages     *)
(* queue in the mailbox. Handling an editor call ahead of a queued task    *)
(* message is the same as the editor having called before the task sent   *)
(* it, which is a real order, so this loses no behaviour.                  *)
(*                                                                         *)
(* Handle(f, b, m, from, ed) handles message m in buffer f, whose state is *)
(* b. It sets buf, disk, rec, g, req and editor.                           *)

HType(f, b, m, from, ed) ==
    LET b1 == [b EXCEPT !.au[m.a] = "user", !.rev = BumpRev(f, ed)]
        b2 == [b1 EXCEPT !.autoSaveArmed = AutoSave /\ Dirty(b1) /\ ~b1.blocked]
    IN /\ buf' = [buf EXCEPT ![f] = b2]
       /\ EdNow(from, ed, "ok", f, "type", g)
       /\ UNCHANGED <<disk, rec, req, cnt>>

\* Undo by author (#4048) takes out your own unsaved edit. The buffer can become clean without a save.
HUndo(f, b, m, from, ed) ==
    LET b1 == [b EXCEPT !.au[m.a] = "none", !.rev = BumpRev(f, ed)]
        b2 == [b1 EXCEPT !.blocked = b.blocked /\ Dirty(b1),
                          !.autoSaveArmed = AutoSave /\ Dirty(b1) /\ ~b1.blocked]
    IN /\ buf' = [buf EXCEPT ![f] =
                      IF ExploreReviewBuffer /\ RetryOnClean /\ ~Dirty(b2) /\ b2.parked # <<>>
                      THEN [b2 EXCEPT !.inbox = Append(@, [k |-> "retry_wake"])]
                      ELSE MaybeRetryOnClean(b2)]
       /\ EdNow(from, ed, "ok", f, "undo", g)
       /\ UNCHANGED <<disk, rec, req, cnt>>

\* Your save, from :w or auto-save. The save path stops at its prompt when the file changed on disk (decision 6).
HSaveWith(f, b, from, ed, gg) ==
    LET bExit == IF from = "editor" /\ ed.mode = "reject_here" THEN [b EXCEPT !.rev = 0] ELSE b
    IN IF ~Dirty(b)
       THEN /\ buf' = [buf EXCEPT ![f] = bExit]
            /\ EdNow(from, ed, "noop", f, "save", gg)
            /\ UNCHANGED <<disk, rec, cnt>>
       ELSE IF disk[f] # b.saved
       THEN /\ buf' = [buf EXCEPT ![f] = [bExit EXCEPT !.blocked = TRUE, !.autoSaveArmed = FALSE]]
            /\ EdNow(from, ed, "prompt", f, "save", gg)
            /\ UNCHANGED <<disk, rec, cnt>>
       ELSE StartWrite(f, b, "save", b.au, "none", from, gg, ed)

HSave(f, b, m, from, ed) ==
    /\ HSaveWith(f, b, from, ed, g)
    /\ UNCHANGED req

\* Your save inside SPC a u: drops parked requests atomically when DropAndSaveAtomic holds, and activates yPending during the save.
HUndoSave(f, b, m, from, ed) ==
    LET P == IF DropAndSaveAtomic THEN TaskParked(b) ELSE {}
        b1 == IF DropAndSaveAtomic THEN [b EXCEPT !.parked = <<>>] ELSE b
        gg == RetireG([g EXCEPT !.yPending[f] = (CancelFlags /\ ~SaveBeforeDrop)], P)
    IN /\ req' = [r \in Reqs |-> IF r \in P THEN RetireReq("dropped") ELSE req[r]]
       /\ HSaveWith(f, b1, from, ed, gg)

\* Answering the save prompt by writing anyway; blocked clears only after the write succeeds.
HForce(f, b, m, from, ed) ==
    /\ StartWrite(f, b, "force", b.au, "none", from, g, ed)
    /\ UNCHANGED req

\* Answering the save prompt with :e! (decision 10).
HRevert(f, b, m, from, ed) ==
    /\ buf' = [buf EXCEPT ![f] = MaybeRetryOnClean([Reload(f, DropUnsaved(b), disk[f], ed) EXCEPT !.blocked = FALSE])]
    /\ EdNow(from, ed, "ok", f, "revert", g)
    /\ UNCHANGED <<disk, rec, req, cnt>>

\* SPC a y: marks the change kept, writes the checkpoint (which may fail under MaxFail), writes no project bytes (decision 6).
HKeep(f, b, m, from, ed) ==
    LET relAu == Relabel(b.au)
        baseCp == BaseCp(f, b)
        relBase == IF baseCp.has THEN Cp(Relabel(baseCp.au)) ELSE NoCp
        dirtyRec == [committed |-> relBase, pending |-> NoCp, dirty |-> Cp(relAu)]
        cleanRec == [committed |-> Cp(relAu), pending |-> NoCp, dirty |-> NoCp]
        newMem == IF b.memCp.has THEN Cp(Relabel(b.memCp.au)) ELSE NoCp
    IN \/ /\ cnt' = [cnt EXCEPT !.reviews = @ + 1]
          /\ rec' = [rec EXCEPT ![f] = IF Dirty(b) THEN dirtyRec ELSE cleanRec]
          /\ buf' = [buf EXCEPT ![f] = [b EXCEPT !.au = relAu, !.rev = BumpRev(f, ed),
                                                 !.memCp = IF Dirty(b) THEN newMem ELSE Cp(relAu),
                                                 !.cpPending = IF Dirty(b) THEN b.cpPending ELSE FALSE]]
          /\ EdNow(from, ed, "ok", f, "keep", [g EXCEPT !.kept = @ \cup {a \in MAtoms : b.au[a] = "minga"}])
          /\ UNCHANGED <<disk, req>>
       \/ /\ cnt.fails < MaxFail
          /\ cnt' = [cnt EXCEPT !.reviews = @ + 1, !.fails = @ + 1]
          /\ buf' = [buf EXCEPT ![f] = b]
          /\ EdNow(from, ed, "fail", f, "keep", g)
          /\ UNCHANGED <<disk, rec, req>>

\* Reject in one buffer (decision 6), written in decision 7's order.
\* If disk_ready reloads an external change, refuse the stale target while keeping the reload.
RejectFile(f, b, from, ed, units, gg) ==
    LET changed == disk[f] # b.saved
        \* Exact review keeps the observed history revision visible until the write completes.
        b2 == IF changed THEN Reload(f, b, disk[f], IdleEditor)
              ELSE IF ed.mode = "review_buffer" THEN b ELSE [b EXCEPT !.rev = 0]
        nxt == RejectAu(b2.au, units)
    IN IF Dirty(b) \/ changed \/ nxt = b2.au
       THEN /\ buf' = [buf EXCEPT ![f] = IF Dirty(b) THEN [b EXCEPT !.rev = 0] ELSE b2]
            /\ EdNow(from, ed, IF Dirty(b) \/ changed THEN "refused" ELSE "noop", f, "reject", gg)
            /\ UNCHANGED <<disk, rec, req, cnt>>
       ELSE /\ StartWrite(f, b2, "reject", nxt, "none", from, gg, ed)
            /\ UNCHANGED req

HReject(f, b, m, from, ed) ==
    RejectFile(f, b, from, ed, MAtoms,
               IF from = "editor" /\ ed.mode = "undo_task" THEN [g EXCEPT !.undoRejectStarted = TRUE] ELSE g)

PendingUnits(b) == {a \in MAtoms : b.au[a] = "minga"}

HReviewBufferReject(f, b) ==
    IF (b.rev # editor.offerRev[f] /\ ReviewBufferFault # IgnoreReviewRevision)
       \/ ~ (editor.units \subseteq PendingUnits(b))
    THEN /\ buf' = [buf EXCEPT ![f] = [b EXCEPT !.rev = 0]]
         /\ EdNow("editor", editor, "refused", f, "reject", g)
         /\ UNCHANGED <<disk, rec, req, cnt>>
    ELSE IF Dirty(b)
         THEN LET memoryOnly == ReviewBufferFault = MemoryOnlyReviewReject
                  normal == [b EXCEPT !.rev = 0]
                  next == IF memoryOnly THEN [normal EXCEPT !.au = RejectAu(b.au, editor.units)] ELSE normal
                  reply == IF memoryOnly THEN "ok" ELSE "unsaved_edits"
              IN /\ buf' = [buf EXCEPT ![f] = next]
                 /\ EdNow("editor", editor, reply, f, "reject",
                          [g EXCEPT !.badDirtyReviewBuffer = @ \/ reply # "unsaved_edits" \/ next # normal])
                 /\ UNCHANGED <<disk, rec, req, cnt>>
         ELSE RejectFile(f, b, "editor", editor, IF ReviewBufferFault = RejectUnselectedUnits THEN MAtoms ELSE editor.units,
                         [g EXCEPT !.cleanReviewHadWaits = @ \/ b.parked # <<>>])

\* SPC a d's y drops the task's parked requests in this buffer (decision 6), keeping yPending active through reject completion.
HDropY(f, b, m, from, ed) ==
    /\ LET P == TaskParked(b)
       IN /\ buf' = [buf EXCEPT ![f] = [b EXCEPT !.parked = <<>>]]
          /\ req' = [r \in Reqs |-> IF r \in P THEN RetireReq("dropped") ELSE req[r]]
          /\ EdNow(from, ed, "ok", f, "drop_y", RetireG(g, P))
    /\ UNCHANGED <<disk, rec, cnt>>

\* Proposed (DropAndSaveAtomic): SPC a d / SPC a u save_task_reject drops parked requests and saves in one buffer call,
\* while CancellationGate keeps yPending active through reject completion or refusal in SPC a d.
HDropSave(f, b, m, from, ed) ==
    LET P == TaskParked(b)
    IN /\ req' = [r \in Reqs |-> IF r \in P THEN RetireReq("dropped") ELSE req[r]]
       /\ HSaveWith(f, [b EXCEPT !.parked = <<>>], from, ed, RetireG(g, P))

\* The task's stop reaches the buffer (decisions 5 and 12). Under StopWaitsForSave it leaves them parked instead.
HStop(f, b, m, from, ed) ==
    /\ LET P == TaskParked(b)
       IN IF StopWaitsForSave
          THEN /\ buf' = [buf EXCEPT ![f] = b]
               /\ g' = [g EXCEPT !.stopSeen = [r \in Reqs |-> @[r] \/ r \in P]]
               /\ UNCHANGED req
          ELSE /\ buf' = [buf EXCEPT ![f] = [b EXCEPT !.parked = <<>>]]
               /\ req' = [r \in Reqs |-> IF r \in P THEN RetireReq("dropped") ELSE req[r]]
               /\ g' = RetireG(g, P)
    /\ UNCHANGED <<disk, rec, editor, cnt>>

\* A Minga edit arrives (decisions 4, 5, 7): it parks behind your unsaved edits, or runs the one buffer call.
HEdit(f, b, m, from, ed) ==
    IF ~ReviewBufferFenced(m.r) /\ (Dirty(b) \/ b.parked # <<>>)
    THEN /\ buf' = [buf EXCEPT ![f] = [b EXCEPT !.parked = Append(b.parked, m.r)]]
         \* A request that parks after Cmd-. or after a y on this file is covered by them too.
         /\ req' = [req EXCEPT ![m.r].st = "parked",
                               ![m.r].cancel = @ \/ (CancelFlags /\ ~CancelOnlyParked /\ ~StopWaitsForSave /\ task.pressed)
                                              \/ (CancelFlags /\ ~SaveBeforeDrop /\ g.yPending[f])]
         /\ g' = [g EXCEPT !.parkLog[f] = Append(@, m.r),
                           !.pressPark[m.r] = @ \/ task.pressed,
                           !.yPark[m.r] = @ \/ g.yPending[f]]
         /\ UNCHANGED <<disk, rec, editor, cnt>>
    ELSE TryEdit(f, b, m.r, FALSE)

Handle(f, b, m, from, ed) ==
    CASE m.k = "type"        -> HType(f, b, m, from, ed)
      [] m.k = "undo"        -> HUndo(f, b, m, from, ed)
      [] m.k = "save"        -> HSave(f, b, m, from, ed)
      [] m.k = "undo_save"   -> HUndoSave(f, b, m, from, ed)
      [] m.k = "force"       -> HForce(f, b, m, from, ed)
      [] m.k = "revert"      -> HRevert(f, b, m, from, ed)
      [] m.k = "keep"        -> HKeep(f, b, m, from, ed)
      [] m.k = "reject"      -> HReject(f, b, m, from, ed)
      [] m.k = "undo_reject" -> HReject(f, b, m, from, ed)
      [] m.k = "drop_y"      -> HDropY(f, b, m, from, ed)
      [] m.k = "drop_save"   -> HDropSave(f, b, m, from, ed)
      [] m.k = "stop"        -> HStop(f, b, m, from, ed)
      [] m.k = "edit"        -> HEdit(f, b, m, from, ed)

\* Unlike post-save handle_continue, the undo wake-up is an ordinary FIFO message.
HRetryWake(f, b) ==
    /\ buf' = [buf EXCEPT ![f] = MaybeRetryOnClean(b)]
    /\ UNCHANGED <<disk, rec, editor, req, cnt, g>>

BufMsg(f) ==
    /\ buf[f].open /\ ~Busy(buf[f]) /\ buf[f].inbox # <<>>
    /\ LET m == Head(buf[f].inbox)
           b == [buf[f] EXCEPT !.inbox = Tail(@)]
       IN CASE m.k = "retry_wake" -> HRetryWake(f, b)
            [] m.k = "review_buffer" -> HReviewBufferReject(f, b)
            [] OTHER -> Handle(f, b, m, "task", editor)
    /\ UNCHANGED <<cfg, task, typed>>

\* The ready requests retry one at a time in arrival order (decision 5).
RetryStep(f) ==
    /\ buf[f].open /\ buf[f].ph.st = "idle" /\ buf[f].retryQ # <<>>
    /\ LET r == Head(buf[f].retryQ)
           b == [buf[f] EXCEPT !.retryQ = Tail(buf[f].retryQ)]
       IN IF CancelFlags /\ req[r].cancel
          THEN /\ buf' = [buf EXCEPT ![f] = b]
               /\ req' = [req EXCEPT ![r] = RetireReq("dropped")]
               /\ g' = RetireG(g, {r})
               /\ UNCHANGED <<disk, rec, editor, cnt>>
          ELSE TryEdit(f, b, r, TRUE)
    /\ UNCHANGED <<cfg, task, typed>>

\* Pre-rename cancellation check vs atomic OS rename vs checkpoint promotion (decision 7 & #5762).
MaybeRetryAfterCommit(kind, b) ==
    IF kind \in {"save", "force"} THEN RetryAll(b) ELSE MaybeRetryOnClean(b)

\* The success history is only evidence for the checks. Admission uses the separate active fence,
\* so losing that fence on reopen does not also erase the evidence of a later violation.
\* Drop parked calls before a successful reject can release a retry. New and mailbox-queued calls meet the fence at admission.
FinishWrite(f, b, ph, gg) ==
    LET reviewReject == ph.kind = "reject" /\ ph.from = "editor" /\ editor.mode = "review_buffer"
        pairs == IF reviewReject THEN UnitPairs(f, editor.units) ELSE {}
        dropped == IF reviewReject /\ ReviewBufferFault # MissingReviewFence
                   THEN {r \in TaskParked(b) : ReqPair(r) \in pairs} ELSE {}
        next == IF dropped = {} THEN b ELSE [b EXCEPT !.parked = SelectSeq(@, LAMBDA r : r \notin dropped)]
        doneG == IF reviewReject
                 THEN [gg EXCEPT !.reviewBufferSuccesses = @ \cup pairs,
                                 !.reviewBufferFence = IF ReviewBufferFault = MissingReviewFence THEN @ ELSE @ \cup pairs]
                 ELSE gg
    IN /\ buf' = [buf EXCEPT ![f] = MaybeRetryAfterCommit(ph.kind, next)]
       /\ IF ph.kind = "minga"
          THEN /\ req' = [req EXCEPT ![ph.r] = RetireReq("applied")]
               /\ g' = RetireG(g, {ph.r})
               /\ UNCHANGED editor
          ELSE /\ IF dropped = {} THEN UNCHANGED req
                  ELSE req' = [r \in Reqs |-> IF r \in dropped THEN RetireReq("dropped") ELSE req[r]]
               /\ EdLater(ph.from, "ok", f, ph.kind, IF dropped = {} THEN doneG ELSE RetireG(doneG, dropped))

PhaseStep(f) ==
    LET b == buf[f]
        ph == b.ph
        baseCp == BaseCp(f, b)
        fallbackRec == [committed |-> baseCp, pending |-> NoCp, dirty |-> NoCp]
        newCp == Cp(ph.nxt)
        targetRec == [committed |-> newCp, pending |-> NoCp, dirty |-> NoCp]
        revBump == IF ph.kind = "minga" THEN BumpRev(f, editor) ELSE IF ph.kind = "reject" THEN 0 ELSE b.rev
        revFail == IF ph.kind = "reject" \/ (ph.from = "editor" /\ editor.mode = "reject_here") THEN 0 ELSE b.rev
        bCore == [b EXCEPT !.au = ph.nxt, !.saved = Text(ph.nxt), !.rev = revBump, !.ph = IdlePh,
                           !.autoSaveArmed = FALSE,
                           !.blocked = IF ph.kind \in {"save", "force"} THEN FALSE ELSE b.blocked,
                           !.memCp = IF CommitOnOpen THEN newCp ELSE b.memCp]
        gSave == IF ph.kind = "save" /\ ph.from = "editor" /\ editor.prog # <<>>
                 THEN [g EXCEPT !.yReleased = [r \in Reqs |-> @[r] \/ r \in TaskParked(b)]]
                 ELSE g
        markUncommitted == IF ph.staged THEN MarkPendingOnStagedFail ELSE MarkPendingOnUnstagedFail
    IN /\ b.open
       /\ \/ /\ ph.st = "pend" /\ ph.kind = "minga"
             /\ \/ \* LocalWriter before_commit cancellation check catches stop or active reject gate before rename.
                   \* Rollback I/O (publish_saved_checkpoint / delete_swap_file) is itself fallible under MaxFail.
                   /\ Cancelled(f, ph.r)
                   /\ IF FileBeforePending
                      THEN /\ rec' = rec
                           /\ buf' = [buf EXCEPT ![f].ph = IdlePh]
                           /\ UNCHANGED cnt
                      ELSE \/ /\ rec' = [rec EXCEPT ![f] = fallbackRec]
                              /\ buf' = [buf EXCEPT ![f].ph = IdlePh,
                                                    ![f].cpPending = IF baseCp.has THEN FALSE ELSE b.cpPending]
                              /\ UNCHANGED cnt
                           \/ /\ cnt.fails < MaxFail
                              /\ cnt' = [cnt EXCEPT !.fails = @ + 1]
                              /\ rec' = rec
                              /\ buf' = [buf EXCEPT ![f].ph = IdlePh,
                                                    ![f].cpPending = IF baseCp.has THEN TRUE ELSE b.cpPending]
                   /\ req' = [req EXCEPT ![ph.r] = RetireReq("dropped")]
                   /\ g' = RetireG([g EXCEPT !.windowHit[f] = FALSE], {ph.r})
                   /\ UNCHANGED <<disk, editor>>
                \/ /\ ~Cancelled(f, ph.r)
                   /\ buf' = [buf EXCEPT ![f].ph.st = "readyRename"]
                   /\ UNCHANGED <<disk, rec, editor, req, cnt, g>>
                \/ /\ cnt.fails < MaxFail
                   /\ IF FileBeforePending
                      THEN /\ cnt' = [cnt EXCEPT !.fails = @ + 1]
                           /\ rec' = rec
                           /\ buf' = [buf EXCEPT ![f].ph = IdlePh]
                      ELSE \/ /\ cnt' = [cnt EXCEPT !.fails = @ + 1]
                              /\ rec' = [rec EXCEPT ![f] = fallbackRec]
                              /\ buf' = [buf EXCEPT ![f].ph = IdlePh,
                                                    ![f].cpPending = IF baseCp.has THEN FALSE ELSE b.cpPending]
                           \/ /\ cnt.fails + 2 <= MaxFail
                              /\ cnt' = [cnt EXCEPT !.fails = @ + 2]
                              /\ rec' = rec
                              /\ buf' = [buf EXCEPT ![f].ph = IdlePh,
                                                    ![f].cpPending = IF baseCp.has THEN TRUE ELSE b.cpPending]
                   /\ req' = [req EXCEPT ![ph.r] = RetireReq("failed")]
                   /\ g' = RetireG([g EXCEPT !.windowHit[f] = FALSE], {ph.r})
                   /\ UNCHANGED <<disk, editor>>
          \/ /\ ph.st = "pend" /\ ph.kind # "minga"
             /\ \/ \* check_reject_disk in reject_task_offer refuses if disk changed before rename (process.ex:5966).
                   /\ ph.kind = "reject" /\ ph.from = "editor" /\ editor.mode = "undo_task" /\ disk[f] # b.saved
                   /\ IF FileBeforePending
                      THEN /\ rec' = rec
                           /\ buf' = [buf EXCEPT ![f].ph = IdlePh, ![f].rev = 0]
                           /\ UNCHANGED cnt
                      ELSE \/ /\ rec' = [rec EXCEPT ![f] = fallbackRec]
                              /\ buf' = [buf EXCEPT ![f].ph = IdlePh, ![f].rev = 0,
                                                    ![f].cpPending = IF baseCp.has THEN FALSE ELSE b.cpPending]
                              /\ UNCHANGED cnt
                           \/ /\ cnt.fails < MaxFail
                              /\ cnt' = [cnt EXCEPT !.fails = @ + 1]
                              /\ rec' = rec
                              /\ buf' = [buf EXCEPT ![f].ph = IdlePh, ![f].rev = 0,
                                                    ![f].cpPending = IF baseCp.has THEN TRUE ELSE b.cpPending]
                   /\ EdLater(ph.from, "refused", f, ph.kind, [g EXCEPT !.windowHit[f] = FALSE])
                   /\ UNCHANGED <<disk, req>>
                \/ /\ ~(ph.kind = "reject" /\ ph.from = "editor" /\ editor.mode = "undo_task" /\ disk[f] # b.saved)
                   /\ disk' = [disk EXCEPT ![f] = Text(ph.nxt)]
                   /\ g' = LandG(g, f, ph.kind, ph.nxt, ph.r)
                   /\ buf' = [buf EXCEPT ![f].ph.st = "file"]
                   /\ UNCHANGED <<rec, editor, req, cnt>>
                \/ /\ cnt.fails < MaxFail
                   /\ IF ph.kind = "reject" /\ ~FileBeforePending
                      THEN \/ /\ cnt' = [cnt EXCEPT !.fails = @ + 1]
                              /\ rec' = [rec EXCEPT ![f] = fallbackRec]
                              /\ buf' = [buf EXCEPT ![f].ph = IdlePh, ![f].rev = revFail,
                                                    ![f].cpPending = IF baseCp.has THEN FALSE ELSE b.cpPending]
                           \/ /\ cnt.fails + 2 <= MaxFail
                              /\ cnt' = [cnt EXCEPT !.fails = @ + 2]
                              /\ rec' = rec
                              /\ buf' = [buf EXCEPT ![f].ph = IdlePh, ![f].rev = revFail,
                                                    ![f].cpPending = IF baseCp.has THEN TRUE ELSE b.cpPending]
                      ELSE /\ cnt' = [cnt EXCEPT !.fails = @ + 1]
                           \* Failed staged save leaves any surviving pending checkpoint on disk and schedules deferred swap write.
                           /\ rec' = rec
                           /\ buf' = [buf EXCEPT ![f].ph = IdlePh, ![f].rev = revFail]
                   /\ EdLater(ph.from, "fail", f, ph.kind, [g EXCEPT !.windowHit[f] = FALSE])
                   /\ UNCHANGED <<disk, req>>
          \/ /\ ph.st = "readyRename"
             /\ disk' = [disk EXCEPT ![f] = Text(ph.nxt)]
             /\ g' = LandG(g, f, ph.kind, ph.nxt, ph.r)
             /\ buf' = [buf EXCEPT ![f].ph.st = "file"]
             /\ UNCHANGED <<rec, editor, req, cnt>>
          \/ /\ ph.st = "fileFirst"
             /\ rec' = [rec EXCEPT ![f].pending = newCp]
             /\ buf' = [buf EXCEPT ![f].ph.st = "file"]
             /\ UNCHANGED <<disk, g, editor, req, cnt>>
          \/ /\ ph.st = "file"
             /\ \/ /\ rec' = [rec EXCEPT ![f] = targetRec]
                   /\ FinishWrite(f, [bCore EXCEPT !.cpPending = FALSE], ph, gSave)
                   /\ UNCHANGED <<disk, cnt>>
                \/ \* Checkpoint promotion fails after file write: keeps previous swap record and sets cpPending when MarkPendingOnStagedFail holds (#5780).
                   /\ cnt.fails < MaxFail
                   /\ rec[f] # targetRec
                   /\ cnt' = [cnt EXCEPT !.fails = @ + 1]
                   /\ rec' = rec
                   /\ FinishWrite(f, [bCore EXCEPT !.cpPending = markUncommitted \/ b.cpPending], ph, gSave)
                   /\ UNCHANGED disk
       /\ UNCHANGED <<cfg, task, typed>>

\* Deferred dirty swap publication (admit_current_swap / write_swap): replaces any surviving pending record on a dirty buffer, or fails.
WriteDirtySwap(f) ==
    /\ buf[f].open /\ ~Busy(buf[f]) /\ Dirty(buf[f])
    /\ (rec[f].pending.has \/ (DirtySwapSeed /\ rec[f].dirty # Cp(buf[f].au)))
    /\ LET dirtyRec == [committed |-> BaseCp(f, buf[f]), pending |-> NoCp, dirty |-> Cp(buf[f].au)]
       IN \/ /\ rec' = [rec EXCEPT ![f] = dirtyRec]
             /\ UNCHANGED cnt
          \/ /\ cnt.fails < MaxFail
             /\ cnt' = [cnt EXCEPT !.fails = @ + 1]
             /\ UNCHANGED rec
    /\ UNCHANGED <<cfg, disk, buf, editor, task, req, typed, g>>

\* The file watcher takes an outside change into a clean buffer (decision 10).
Watcher(f) ==
    /\ buf[f].open /\ ~Busy(buf[f]) /\ ~Dirty(buf[f]) /\ disk[f] # buf[f].saved
    /\ buf' = [buf EXCEPT ![f] = Reload(f, buf[f], disk[f], editor)]
    /\ UNCHANGED <<cfg, disk, rec, editor, task, req, cnt, typed, g>>

\* The auto-save timer fires once per armed dirty cycle (Minga.Buffer.Process, {:auto_save, token}).
\* Firing clears autoSaveArmed; on write failure it does not rearm itself, and on external conflict it raises the save prompt (blocked' = TRUE).
AutoSaveFires(f) ==
    /\ AutoSave
    /\ buf[f].open /\ ~Busy(buf[f]) /\ Dirty(buf[f]) /\ ~buf[f].blocked /\ buf[f].autoSaveArmed
    /\ ~AutoSaveSkipsOnConflict \/ disk[f] = buf[f].saved
    /\ Handle(f, [buf[f] EXCEPT !.autoSaveArmed = FALSE], [k |-> "save"], "timer", editor)
    /\ UNCHANGED <<cfg, task, typed>>

BufStep(f) == BufMsg(f) \/ RetryStep(f) \/ PhaseStep(f)

---------------------------------------------------------------------------
(* The task: two Minga edits, as one multi-file call (written in order) or *)
(* two parallel calls (decision 12).                                       *)

TaskIssue(r) ==
    /\ task.alive /\ ~task.handled
    /\ req[r].st = "idle"
    /\ buf[ReqFile(r)].open
    /\ cfg.shape = "parallel" \/ r # "r2" \/ req["r1"].st \in Done
    /\ req' = [req EXCEPT ![r].st = "sent", ![r].read = RegionText(buf[ReqFile(r)].au, r)]
    /\ buf' = [buf EXCEPT ![ReqFile(r)].inbox = Append(@, [k |-> "edit", r |-> r])]
    /\ UNCHANGED <<cfg, disk, rec, editor, task, cnt, typed, g>>

\* The task handles Cmd-. after sealing/settling claimed in-flight mutations: unsent edits are skipped and stop goes to buffers holding waits.
TaskHandleStop ==
    /\ task.alive /\ task.pressed /\ ~task.handled
    /\ \A r \in Reqs : req[r].st # "inflight"
    /\ task' = [task EXCEPT !.handled = TRUE]
    /\ req' = [r \in Reqs |-> IF req[r].st = "idle" THEN RetireReq("skipped") ELSE req[r]]
    /\ LET Hit == {ReqFile(r) : r \in {s \in Reqs : req[s].st \in {"sent", "parked"}}}
       IN buf' = [f \in Files |-> IF f \in Hit /\ buf[f].open
                                  THEN [buf[f] EXCEPT !.inbox = Append(@, [k |-> "stop"])]
                                  ELSE buf[f]]
    /\ g' = IF StopWaitsForSave THEN g
            ELSE [g EXCEPT !.stopSeen = [r \in Reqs |-> @[r] \/ req[r].st \in {"sent", "parked"}]]
    /\ UNCHANGED <<cfg, disk, rec, editor, cnt, typed>>

TaskHalted ==
    \/ ~task.alive
    \/ /\ task.handled
       /\ \A r \in Reqs : req[r].st \notin {"sent", "inflight"}
       /\ StopWaitsForSave \/ \A r \in Reqs : req[r].st # "parked"

---------------------------------------------------------------------------
(* You, through the editor. The editor makes one synchronous call at a    *)
(* time, and waits for a write it started to commit.                       *)

Call(f, m, ed) ==
    /\ buf[f].open /\ ~Busy(buf[f])
    /\ Handle(f, buf[f], m, "editor", [ed EXCEPT !.wait = TRUE])

Type(u) ==
    /\ EditorIdle /\ ~typed[u]
    /\ (u = "U2" /\ cfg.place["U1"] = cfg.place["U2"]) => typed["U1"]
    /\ typed' = [typed EXCEPT ![u] = TRUE]
    /\ Call(FileOf(u), [k |-> "type", a |-> u], editor)
    /\ UNCHANGED <<cfg, task, cnt>>

Undo(u) ==
    /\ EditorIdle
    /\ buf[FileOf(u)].au[u] = "user" /\ u \notin buf[FileOf(u)].saved
    /\ (u = "U2" /\ cfg.place["U1"] = cfg.place["U2"] /\ buf[FileOf("U1")].au["U1"] = "user")
          => ("U1" \in buf[FileOf("U1")].saved)
    /\ Call(FileOf(u), [k |-> "undo", a |-> u], editor)
    /\ UNCHANGED <<cfg, task, cnt, typed>>

\* Explicit manual :w runs when auto-save is off, after a failed auto-save cleared the one-shot timer, or under AutoSaveSkipsOnConflict.
ManualSaveEligible(f) ==
    ~AutoSave \/ (~AutoSaveSkipsOnConflict /\ ~buf[f].autoSaveArmed)

Save(f) ==
    /\ (ManualSaveEligible(f) \/ (AutoSaveSkipsOnConflict /\ disk[f] # buf[f].saved))
    /\ EditorIdle /\ Dirty(buf[f]) /\ ~buf[f].blocked
    /\ Call(f, [k |-> "save"], editor)
    /\ UNCHANGED <<cfg, task, typed>>

RecoverSave(f) ==
    ManualSaveEligible(f) /\ Save(f)

AnswerPrompt(f) ==
    /\ EditorIdle /\ buf[f].blocked
    /\ \E x \in {"force", "revert"} : Call(f, [k |-> x], editor)
    /\ UNCHANGED <<cfg, task, typed>>

HasMinga(f) == \E a \in MAtoms : buf[f].au[a] = "minga"

Keep(f) ==
    /\ EditorIdle /\ HasMinga(f) /\ cnt.reviews < MaxReview
    /\ Call(f, [k |-> "keep"], editor)
    /\ UNCHANGED <<cfg, task, typed>>

StartExactFileReject(f, mode) ==
    /\ EditorIdle /\ buf[f].open /\ HasMinga(f) /\ cnt.reviews < MaxReview
    /\ cnt' = [cnt EXCEPT !.reviews = @ + 1]
    /\ LET r0 == buf[f].rev
       IN editor' = [IdleEditor EXCEPT !.prog = <<[k |-> "reject", f |-> f, rev |-> r0]>>,
                                      !.mode = mode, !.offered = {f}, !.origin = f,
                                      !.offerRev = [x \in Files |-> IF x = f THEN r0 ELSE 0]]
    /\ UNCHANGED <<cfg, disk, rec, buf, task, req, typed, g>>

\* SPC a d on a clean buffer rejects immediately without a y prompt (InFileReview.decide).
StartRejectHereClean(f) == ~Dirty(buf[f]) /\ StartExactFileReject(f, "reject_here")

\* The buffer observes a target before the caller decides it. A fresh observation cannot overtake
\* a previously enqueued retry wake-up or a continuation already draining the parked queue.
CaptureReviewBufferTarget(f) ==
    /\ ExploreReviewBuffer /\ EditorIdle /\ g.reviewTarget = NoReviewTarget
    /\ buf[f].open /\ ~Busy(buf[f]) /\ buf[f].inbox = <<>>
    /\ cnt.reviews < MaxReview
    /\ \E units \in SUBSET PendingUnits(buf[f]) :
         /\ Cardinality(UnitPairs(f, units)) = 1
         /\ g' = [g EXCEPT !.reviewTarget = [f |-> f, rev |-> 0, units |-> units]]
    /\ cnt' = [cnt EXCEPT !.reviews = @ + 1]
    /\ buf' = [buf EXCEPT ![f].rev = 0]
    /\ UNCHANGED <<cfg, disk, rec, editor, task, req, typed>>

DispatchReviewBufferReject ==
    /\ EditorIdle /\ g.reviewTarget # NoReviewTarget
    /\ LET target == g.reviewTarget
           f == target.f
       IN /\ buf' = [buf EXCEPT ![f].inbox = Append(@, [k |-> "review_buffer"])]
          /\ editor' = [IdleEditor EXCEPT !.mode = "review_buffer", !.wait = TRUE, !.origin = f,
                                         !.offered = {f}, !.offerRev[f] = target.rev, !.units = target.units]
    /\ g' = [g EXCEPT !.reviewTarget = NoReviewTarget]
    /\ UNCHANGED <<cfg, disk, rec, task, req, cnt, typed>>

\* SPC a d on a dirty buffer shows the SaveAndRejectChange offer first, capturing the offered file and revision when shown.
OfferRejectHere(f) ==
    /\ EditorIdle /\ buf[f].open /\ Dirty(buf[f]) /\ HasMinga(f) /\ cnt.reviews < MaxReview
    /\ cnt' = [cnt EXCEPT !.reviews = @ + 1]
    /\ LET r0 == buf[f].rev
       IN editor' = [IdleEditor EXCEPT !.mode = "offer_reject_here", !.offered = {f}, !.origin = f,
                                      !.offerRev = [x \in Files |-> IF x = f THEN r0 ELSE 0],
                                      !.unsaved = {f}]
    /\ UNCHANGED <<cfg, disk, rec, buf, task, req, typed, g>>

\* Answering y on SPC a d: validates the presented offer, records queued requests independently of yPending, and starts save+reject.
ConfirmRejectHere ==
    /\ editor.mode = "offer_reject_here" /\ ~editor.wait /\ editor.prog = <<>>
    /\ LET f == editor.origin
           r0 == editor.offerRev[f]
           P == TaskParked(buf[f])
           yAtPress == {r \in Reqs : ReqFile(r) = f /\ (req[r].st \in {"sent", "parked"} \/ InflightPreCheck(r))}
           drop == [k |-> "drop_y", f |-> f, rev |-> r0]
           dropsave == [k |-> "drop_save", f |-> f, rev |-> r0]
           save == [k |-> "save", f |-> f, rev |-> r0]
           rej == [k |-> "reject", f |-> f, rev |-> r0]
       IN IF ~buf[f].open \/ buf[f].rev # r0 \/ ~HasMinga(f)
          THEN /\ editor' = IdleEditor
               /\ buf' = [buf EXCEPT ![f].rev = 0]
               /\ UNCHANGED <<g, req>>
          ELSE /\ editor' = [editor EXCEPT !.prog = IF SaveBeforeDrop THEN <<save, drop, rej>>
                                                    ELSE IF DropAndSaveAtomic THEN <<dropsave, rej>>
                                                    ELSE <<drop, save, rej>>,
                                           !.mode = "reject_here"]
               /\ g' = [g EXCEPT !.yPark = [r \in Reqs |-> @[r] \/ (r \in yAtPress)],
                                 !.yPending[f] = (CancelFlags /\ ~SaveBeforeDrop)]
               /\ req' = [r \in Reqs |-> IF CancelFlags /\ ~SaveBeforeDrop /\ r \in P
                                         THEN [req[r] EXCEPT !.cancel = TRUE] ELSE req[r]]
               /\ UNCHANGED buf
    /\ UNCHANGED <<cfg, disk, rec, task, cnt, typed>>

\* Cmd-. The task hears it asynchronously. Under CancelFlags its requests are marked cancelled at once.
PressStopG ==
    [g EXCEPT !.pressPark = [r \in Reqs |-> @[r] \/ req[r].st \in {"sent", "parked"} \/ InflightPreCheck(r)]]
PressStopReq ==
    [r \in Reqs |-> IF CancelFlags /\ ~StopWaitsForSave /\ req[r].st \notin Done /\ (~CancelOnlyParked \/ req[r].st = "parked")
                    THEN [req[r] EXCEPT !.cancel = TRUE] ELSE req[r]]

PressStop ==
    /\ task.alive /\ ~task.pressed /\ \E r \in Reqs : req[r].st \notin Done
    /\ task' = [task EXCEPT !.pressed = TRUE]
    /\ g' = PressStopG
    /\ req' = PressStopReq
    /\ UNCHANGED <<cfg, disk, rec, buf, editor, cnt, typed>>

\* SPC a u offer: observes offered files, dirty set, and revisions when the RejectTask prompt is presented.
OfferUndoTask ==
    /\ EditorIdle /\ (\A f \in Files : buf[f].open) /\ (\E f \in Files : HasMinga(f))
    /\ cnt.reviews < MaxReview
    /\ cnt' = [cnt EXCEPT !.reviews = @ + 1]
    /\ \E origin \in {f \in Files : HasMinga(f)} :
         LET offered == {f \in Files : HasMinga(f)}
             unsaved == {f \in offered : Dirty(buf[f])}
             offerRev == [f \in Files |-> IF f \in offered THEN buf[f].rev ELSE 0]
         IN editor' = [IdleEditor EXCEPT !.mode = "offer_undo_task", !.offered = offered,
                                        !.origin = origin, !.offerRev = offerRev, !.unsaved = unsaved]
    /\ UNCHANGED <<cfg, disk, rec, buf, task, req, typed, g>>

StartUndoG(gg, origin, yAtPress) ==
    [gg EXCEPT !.yPark = [r \in Reqs |-> @[r] \/ yAtPress[r]],
               !.undoOrigin = origin,
               !.undoHold = FALSE,
               !.undoSkip = {},
               !.undoRejectStarted = FALSE,
               !.undoRejected = [x \in Files |-> FALSE]]

\* Answering y on SPC a u: checks origin offer currency, stops any live task, waits for halt under UndoWaitsForHalt,
\* saves all offered unsaved files first, then rejects non-origin files and rejects origin iff all succeeded.
ConfirmUndoTask ==
    /\ editor.mode = "offer_undo_task" /\ ~editor.wait /\ editor.prog = <<>>
    /\ LET origin == editor.origin
           offered == editor.offered
       IN IF ~buf[origin].open \/ buf[origin].rev # editor.offerRev[origin] \/ ~HasMinga(origin)
          THEN /\ editor' = IdleEditor
               /\ buf' = [f \in Files |-> [buf[f] EXCEPT !.rev = 0]]
               /\ UNCHANGED <<task, req, g>>
          ELSE /\ LET other == CHOOSE x \in Files : x # origin
                      order == IF other \in offered THEN <<other, origin>> ELSE <<origin>>
                      saves == SelectSeq([i \in 1..Len(order) |-> [k |-> "undo_save", f |-> order[i], rev |-> editor.offerRev[order[i]]]],
                                         LAMBDA c : c.f \in editor.unsaved)
                      rejects == [i \in 1..Len(order) |-> [k |-> "undo_reject", f |-> order[i], rev |-> editor.offerRev[order[i]]]]
                  IN editor' = [editor EXCEPT !.prog = <<[k |-> "halt", f |-> "none", rev |-> 0]>> \o saves \o rejects,
                                              !.mode = "undo_task"]
               /\ LET yAtPress == [r \in Reqs |-> req[r].st \in {"sent", "parked"} \/ InflightPreCheck(r)]
                  IN IF task.alive /\ ~task.pressed
                     THEN /\ task' = [task EXCEPT !.pressed = TRUE]
                          /\ g' = StartUndoG(PressStopG, origin, yAtPress)
                          /\ req' = PressStopReq
                     ELSE /\ g' = StartUndoG(g, origin, yAtPress)
                          /\ UNCHANGED <<task, req>>
               /\ UNCHANGED buf
    /\ UNCHANGED <<cfg, disk, rec, cnt, typed>>

\* Answering n / Esc on a presented SPC a d or SPC a u offer dismisses the prompt without acting.
CancelOffer ==
    /\ editor.mode \in {"offer_reject_here", "offer_undo_task"} /\ ~editor.wait /\ editor.prog = <<>>
    /\ editor' = IdleEditor
    /\ buf' = [f \in Files |-> [buf[f] EXCEPT !.rev = 0]]
    /\ UNCHANGED <<cfg, disk, rec, task, req, cnt, typed, g>>

\* The editor runs the next step of a multi-step command.
EditorStep ==
    /\ ~editor.wait /\ editor.prog # <<>>
    /\ LET c == Head(editor.prog)
           rest == [editor EXCEPT !.prog = Tail(editor.prog)]
       IN CASE c.k = "halt" ->
                 /\ ~UndoWaitsForHalt \/ TaskHalted
                 /\ editor' = NormEd(rest)
                 /\ g' = [g EXCEPT !.undoPassed = [f \in Files |-> @[f] \/ f \notin editor.offered]]
                 /\ UNCHANGED <<buf, disk, rec, task, req, cnt>>
            [] c.k = "undo_save" ->
                 IF ~buf[c.f].open
                 THEN /\ editor' = NormEd([rest EXCEPT !.skip = @ \cup {c.f}, !.hold = TRUE])
                      /\ g' = [g EXCEPT !.undoSkip = @ \cup {c.f}, !.undoHold = TRUE]
                      /\ UNCHANGED <<buf, disk, rec, task, req, cnt>>
                 ELSE /\ ~Busy(buf[c.f])
                      /\ IF buf[c.f].rev # c.rev
                         THEN /\ editor' = NormEd([rest EXCEPT !.skip = @ \cup {c.f}, !.hold = TRUE])
                              /\ g' = [g EXCEPT !.undoSkip = @ \cup {c.f}, !.undoHold = TRUE]
                              /\ UNCHANGED <<buf, disk, rec, task, req, cnt>>
                         ELSE /\ Handle(c.f, buf[c.f], [k |-> "undo_save"], "editor", [rest EXCEPT !.wait = TRUE])
                              /\ UNCHANGED task
            [] c.k = "undo_reject" ->
                 IF c.f \in editor.skip \/ (HoldOriginOnUndoFail /\ c.f = editor.origin /\ editor.hold)
                 THEN LET edNext == NormEd(rest)
                          gg1 == [g EXCEPT !.undoPassed[c.f] = TRUE]
                      IN /\ editor' = edNext
                         /\ buf' = [buf EXCEPT ![c.f].rev = 0]
                         /\ g' = IF edNext = IdleEditor THEN [gg1 EXCEPT !.undoRejectStarted = FALSE] ELSE gg1
                         /\ UNCHANGED <<disk, rec, task, req, cnt>>
                 ELSE IF ~buf[c.f].open
                 THEN LET edNext == NormEd([rest EXCEPT !.skip = @ \cup {c.f}, !.hold = TRUE])
                          gg1 == [g EXCEPT !.undoPassed[c.f] = TRUE, !.undoSkip = @ \cup {c.f}, !.undoHold = TRUE]
                      IN /\ editor' = edNext
                         /\ g' = IF edNext = IdleEditor THEN [gg1 EXCEPT !.undoRejectStarted = FALSE] ELSE gg1
                         /\ UNCHANGED <<buf, disk, rec, task, req, cnt>>
                 ELSE /\ ~Busy(buf[c.f])
                      /\ IF buf[c.f].rev # c.rev
                         THEN LET edNext == NormEd([rest EXCEPT !.skip = @ \cup {c.f}, !.hold = TRUE])
                                  gg1 == [g EXCEPT !.undoPassed[c.f] = TRUE, !.undoSkip = @ \cup {c.f}, !.undoHold = TRUE]
                              IN /\ editor' = edNext
                                 /\ buf' = [buf EXCEPT ![c.f].rev = 0]
                                 /\ g' = IF edNext = IdleEditor THEN [gg1 EXCEPT !.undoRejectStarted = FALSE] ELSE gg1
                                 /\ UNCHANGED <<disk, rec, task, req, cnt>>
                         ELSE /\ Call(c.f, [k |-> "undo_reject"], rest)
                              /\ UNCHANGED task
            [] OTHER ->
                 \* reject_here steps: save / drop_y / drop_save / reject
                 LET aborted == IF editor.mode = "reject_here"
                                THEN [g EXCEPT !.yPending[c.f] = FALSE,
                                               !.yPark = [r \in Reqs |-> @[r] /\ ~(ReqFile(r) = c.f /\ req[r].st = "sent")]]
                                ELSE g
                 IN IF ~buf[c.f].open
                    THEN /\ editor' = IdleEditor
                         /\ g' = aborted
                         /\ UNCHANGED <<buf, disk, rec, task, req, cnt>>
                    ELSE /\ ~Busy(buf[c.f])
                         /\ IF buf[c.f].rev # c.rev
                            THEN /\ editor' = IdleEditor
                                 /\ buf' = [buf EXCEPT ![c.f].rev = 0]
                                 /\ g' = aborted
                                 /\ UNCHANGED <<disk, rec, task, req, cnt>>
                            ELSE /\ Call(c.f, [k |-> c.k], rest)
                                 /\ UNCHANGED task
    /\ UNCHANGED <<cfg, typed>>
---------------------------------------------------------------------------
(* The world: an outside writer, orderly buffer close, abrupt OS crash, restart. *)

\* A git checkout or a formatter in your terminal. It adds O1, and a checkout may also take Minga's lines out.
OutsideWrite ==
    /\ cnt.outsides < MaxOutside
    /\ cnt' = [cnt EXCEPT !.outsides = @ + 1]
    /\ LET f == FileOf("O1")
       IN \E removeMinga \in {rm \in BOOLEAN : rm => (disk[f] \cap MAtoms # {})} :
            LET d == (IF removeMinga THEN disk[f] \ MAtoms ELSE disk[f]) \cup {"O1"}
            IN /\ disk' = [disk EXCEPT ![f] = d]
               /\ g' = [g EXCEPT
                          !.outRemoved = @ \cup ((disk[f] \cap MAtoms) \ d),
                          \* It lands between a call's check and its atomic rename: decision 7 accepts losing it.
                          !.windowHit[f] = @ \/ (buf[f].ph.st \in {"pend", "readyRename"})]
    /\ UNCHANGED <<cfg, rec, buf, editor, task, req, typed>>

HasDurableCp(f, a) ==
    \/ (rec[f].committed.has /\ rec[f].committed.au[a] \in {"minga", "kept"})
    \/ (rec[f].pending.has /\ rec[f].pending.au[a] \in {"minga", "kept"})

\* Under DirtySwapSeed (a dirty-only swap with no saved checkpoint):
\* 1. InMemCpUnreviewed: a staged save of unreviewed "minga" text failed both pending and saved checkpoint writes (MaxFail = 2).
\* 2. InMemCpKeptUnstaged: Keep cleared unreviewed? while dirty with no prior saved checkpoint, so save/auto-save runs unstaged
\*    (process.ex:10015-10017) and holds "kept" only in memory between file rename and publish_saved_checkpoint (recovery.ex:471).
InMemCpUnreviewed(f, a) ==
    /\ DirtySwapSeed
    /\ buf[f].open
    /\ ~HasDurableCp(f, a)
    /\ \/ (buf[f].cpPending /\ buf[f].memCp.has /\ buf[f].memCp.au[a] = "minga")
       \/ (buf[f].ph.st = "file" /\ buf[f].ph.kind \in {"save", "force"} /\ buf[f].ph.nxt[a] = "minga")

InMemCpKeptUnstaged(f, a) ==
    /\ DirtySwapSeed
    /\ buf[f].open
    /\ ~HasDurableCp(f, a)
    /\ \/ (buf[f].cpPending /\ buf[f].memCp.has /\ buf[f].memCp.au[a] = "kept")
       \/ (buf[f].ph.st = "file" /\ buf[f].ph.kind \in {"save", "force"} /\ buf[f].ph.nxt[a] = "kept")

InMemCpAtom(f, a) == InMemCpUnreviewed(f, a) \/ InMemCpKeptUnstaged(f, a)

NeedCrashFlush(f) ==
    buf[f].open /\ buf[f].ph.st = "idle" /\ ~Dirty(buf[f]) /\ buf[f].cpPending /\ buf[f].memCp.has /\ CommitOnOpen
    /\ rec[f] # [committed |-> buf[f].memCp, pending |-> NoCp, dirty |-> NoCp]

\* Orderly buffer termination (GenServer.stop or BEAM terminate/2): flushes uncommitted clean checkpoints or dirty/saved swap unless swap I/O fails.
OrderlyTerminate(f) ==
    /\ f \in AtomFiles
    /\ cnt.closes < MaxClose
    /\ buf[f].open /\ ~Busy(buf[f])
    /\ LET b == buf[f]
           baseCp == BaseCp(f, b)
           closedG == RetireG([g EXCEPT !.reviewTarget = IF @.f = f THEN NoReviewTarget ELSE @,
                                         !.windowHit[f] = FALSE, !.yPending[f] = FALSE,
                                         !.parkLog[f] = <<>>, !.resolveLog[f] = <<>>],
                               {r \in Reqs : ReqFile(r) = f})
       IN /\ IF NeedCrashFlush(f)
             THEN \/ /\ rec' = [rec EXCEPT ![f] = [committed |-> b.memCp, pending |-> NoCp, dirty |-> NoCp]]
                     /\ cnt' = [cnt EXCEPT !.closes = @ + 1]
                     /\ g' = closedG
                  \/ /\ cnt.fails < MaxFail
                     /\ cnt' = [cnt EXCEPT !.closes = @ + 1, !.fails = @ + 1]
                     /\ UNCHANGED rec
                     /\ g' = [closedG EXCEPT !.lostCpAtoms = @ \cup {a \in MAtoms : InMemCpAtom(f, a)}]
             ELSE IF Dirty(b)
             THEN \/ /\ rec' = [rec EXCEPT ![f] = [committed |-> baseCp, pending |-> NoCp, dirty |-> Cp(b.au)]]
                     /\ cnt' = [cnt EXCEPT !.closes = @ + 1]
                     /\ g' = closedG
                  \/ /\ rec' = [rec EXCEPT ![f] = [committed |-> baseCp, pending |-> NoCp, dirty |-> NoCp]]
                     /\ cnt' = [cnt EXCEPT !.closes = @ + 1]
                     /\ g' = closedG
                  \/ /\ cnt.fails < MaxFail
                     /\ cnt' = [cnt EXCEPT !.closes = @ + 1, !.fails = @ + 1]
                     /\ UNCHANGED rec
                     /\ g' = [closedG EXCEPT !.lostCpAtoms = @ \cup {a \in MAtoms : InMemCpAtom(f, a)}]
             ELSE /\ cnt' = [cnt EXCEPT !.closes = @ + 1]
                  /\ UNCHANGED rec
                  /\ g' = closedG
          /\ buf' = [buf EXCEPT ![f] = ClosedBuf]
          /\ req' = [r \in Reqs |-> IF ReqFile(r) = f /\ req[r].st \notin Done \cup {"idle"}
                                    THEN RetireReq("refused") ELSE req[r]]
    \* An exact review target belongs to the closed buffer, not a later buffer for the same file.
    /\ editor' = IF editor.mode = "review_buffer" /\ editor.origin = f THEN IdleEditor ELSE editor
    /\ UNCHANGED <<cfg, disk, task, typed>>

\* Abrupt OS process death (SIGKILL / power loss). Disk and records survive as written; terminate/2 cannot run to flush memCp.
Crash ==
    /\ cnt.crashes < MaxCrash
    /\ cnt' = [cnt EXCEPT !.crashes = @ + 1]
    /\ g' = RetireG([g EXCEPT !.reviewTarget = NoReviewTarget,
                              !.windowHit = [f \in Files |-> FALSE], !.yPending = [f \in Files |-> FALSE],
                              !.undoPassed = [f \in Files |-> FALSE],
                              !.undoOrigin = "none",
                              !.undoHold = FALSE,
                              !.undoSkip = {},
                              !.undoRejectStarted = FALSE,
                              !.undoRejected = [f \in Files |-> FALSE],
                              !.lostCpAtoms = @ \cup {a \in MAtoms : \E f \in Files : InMemCpAtom(f, a)},
                              !.parkLog = [f \in Files |-> <<>>], !.resolveLog = [f \in Files |-> <<>>]], Reqs)
    /\ buf' = [f \in Files |-> ClosedBuf]
    /\ editor' = IdleEditor
    /\ task' = [alive |-> FALSE, pressed |-> FALSE, handled |-> FALSE]
    /\ req' = [r \in Reqs |-> IF req[r].st \in Done THEN req[r] ELSE RetireReq("lost")]
    /\ UNCHANGED <<cfg, disk, rec, typed>>

\* Decision 7, "Opening a file". Takeover checkpoint publish can fail under MaxFail, leaving cpPending = TRUE until flushed or replaced.
Restart ==
    /\ \A f \in Files : ~buf[f].open
    /\ (cnt.crashes > 0 \/ cnt.closes > 0)
    /\ LET openAu == [f \in Files |-> OpenAuth(rec[f], disk[f])]
           target == [f \in Files |-> [committed |-> Cp(openAu[f]), pending |-> NoCp, dirty |-> NoCp]]
           needTakeover == {f \in AtomFiles : CommitOnOpen /\ rec[f] # target[f]}
       IN \E failSet \in SUBSET needTakeover :
            /\ cnt.fails + Cardinality(failSet) <= MaxFail
            /\ cnt' = [cnt EXCEPT !.fails = @ + Cardinality(failSet)]
            /\ buf' = [f \in Files |->
                         [ClosedBuf EXCEPT !.open = TRUE, !.au = openAu[f], !.saved = disk[f],
                                           !.memCp = IF CommitOnOpen THEN Cp(openAu[f]) ELSE rec[f].committed,
                                           !.cpPending = (f \in failSet)]]
            /\ rec' = [f \in Files |->
                         IF CommitOnOpen /\ f \notin failSet THEN target[f] ELSE rec[f]]
    /\ g' = IF ReviewBufferFault = ForgetReviewFenceOnReopen THEN [g EXCEPT !.reviewBufferFence = {}] ELSE g
    /\ UNCHANGED <<cfg, disk, editor, task, req, typed>>

Reopen(f) ==
    /\ f \in AtomFiles
    /\ ~buf[f].open /\ (\E x \in Files : buf[x].open)
    /\ cnt.closes > 0
    /\ LET openAu == OpenAuth(rec[f], disk[f])
           target == [committed |-> Cp(openAu), pending |-> NoCp, dirty |-> NoCp]
           needTakeover == CommitOnOpen /\ rec[f] # target
       IN \/ /\ buf' = [buf EXCEPT ![f] = [ClosedBuf EXCEPT !.open = TRUE, !.au = openAu, !.saved = disk[f],
                                                            !.memCp = IF CommitOnOpen THEN Cp(openAu) ELSE rec[f].committed,
                                                            !.cpPending = FALSE]]
             /\ rec' = [rec EXCEPT ![f] = IF needTakeover THEN target ELSE rec[f]]
             /\ UNCHANGED cnt
          \/ /\ needTakeover /\ cnt.fails < MaxFail
             /\ cnt' = [cnt EXCEPT !.fails = @ + 1]
             /\ buf' = [buf EXCEPT ![f] = [ClosedBuf EXCEPT !.open = TRUE, !.au = openAu, !.saved = disk[f],
                                                            !.memCp = Cp(openAu), !.cpPending = TRUE]]
             /\ UNCHANGED rec
    /\ g' = IF ReviewBufferFault = ForgetReviewFenceOnReopen
            THEN [g EXCEPT !.reviewBufferFence = {pair \in @ : pair[2] # f}]
            ELSE g
    /\ UNCHANGED <<cfg, disk, editor, task, req, typed>>

---------------------------------------------------------------------------

UserStep ==
    \/ \E u \in UAtoms : Type(u) \/ Undo(u)
    \/ \E f \in Files : Save(f) \/ AnswerPrompt(f) \/ CaptureReviewBufferTarget(f)
    \/ DispatchReviewBufferReject
    \/ /\ ~ExploreOtherReviewTask
       /\ \/ PressStop
          \/ /\ g.reviewTarget = NoReviewTarget
             /\ \/ \E f \in Files : Keep(f) \/ StartRejectHereClean(f) \/ OfferRejectHere(f)
                \/ OfferUndoTask \/ ConfirmRejectHere \/ ConfirmUndoTask \/ CancelOffer

AnswerReviewPrompt == ConfirmRejectHere \/ ConfirmUndoTask \/ CancelOffer

Next ==
    \/ \E f \in Files : BufStep(f) \/ Watcher(f) \/ AutoSaveFires(f) \/ WriteDirtySwap(f) \/ OrderlyTerminate(f) \/ Reopen(f)
    \/ \E r \in Reqs : TaskIssue(r)
    \/ TaskHandleStop
    \/ EditorStep
    \/ UserStep
    \/ OutsideWrite
    \/ Crash
    \/ Restart

Fairness ==
    /\ \A f \in AtomFiles : WF_vars(BufStep(f))
    /\ MaxOutside > 0 => \A f \in AtomFiles : WF_vars(Watcher(f))
    /\ AutoSave => \A f \in AtomFiles : WF_vars(AutoSaveFires(f))
    /\ \A r \in Reqs : WF_vars(TaskIssue(r))
    /\ WF_vars(TaskHandleStop)
    /\ WF_vars(EditorStep)
    /\ ExploreReviewBuffer => WF_vars(DispatchReviewBufferReject)
    /\ (MaxCrash > 0 \/ MaxClose > 0) => WF_vars(Restart)
    /\ MaxClose > 0 => \A f \in AtomFiles : WF_vars(Reopen(f))
    /\ UserAnswersPrompts => (\A f \in AtomFiles : WF_vars(AnswerPrompt(f)) /\ WF_vars(RecoverSave(f))) /\ WF_vars(AnswerReviewPrompt)

Spec == Init /\ [][Next]_vars /\ Fairness

\* TLC VIEW for the safety-only configs. Once a request is done, nothing reads the text it read, its cancel mark or its per-request ghost flags (which RetireReq/RetireG already clear), and non-applied terminal outcomes are indistinguishable. cpPending is unobservable once termination/crashes cannot occur or rec already matches memCp, and user atoms absent from disk and buffer state cannot violate UnsavedNeverOnDisk again.
DoneR(r) == req[r].st \in Done
FileDone(f) == \A r \in Reqs : ReqFile(r) = f => DoneR(r)
ActiveUser(f, u) == ~typed[u] \/ u \in disk[f] \/ buf[f].au[u] # "none" \/ buf[f].ph.nxt[u] # "none"
PreserveCpPending(f) ==
    /\ buf[f].open
    /\ rec[f] # [committed |-> buf[f].memCp, pending |-> NoCp, dirty |-> NoCp]
    /\ DirtySwapSeed \/ ((cnt.crashes < MaxCrash \/ cnt.closes < MaxClose) /\ CommitOnOpen)
UndoValid ==
    /\ \A f \in g.undoSkip : ~g.undoRejected[f]
    /\ (g.undoHold /\ g.undoOrigin \in Files) => ~g.undoRejected[g.undoOrigin]
KeepUndoGhost == editor.mode = "undo_task" \/ ~UndoValid
View ==
    <<cfg, disk, rec,
      [f \in Files |->
          [buf[f] EXCEPT !.cpPending = IF PreserveCpPending(f) THEN buf[f].cpPending ELSE FALSE]],
      editor, task, cnt, typed,
      [r \in Reqs |-> IF DoneR(r) THEN [st |-> IF req[r].st = "applied" THEN "applied" ELSE "other"] ELSE req[r]],
      [g EXCEPT !.userSaved = [f \in Files |-> {u \in @[f] : ActiveUser(f, u)}],
                !.undoPassed = [f \in Files |-> @[f] /\ ~FileDone(f)],
                !.undoOrigin = IF KeepUndoGhost THEN @ ELSE "none",
                !.undoHold = IF KeepUndoGhost THEN @ ELSE FALSE,
                !.undoSkip = IF KeepUndoGhost THEN @ ELSE {},
                !.undoRejected = IF KeepUndoGhost THEN @ ELSE [f \in Files |-> FALSE],
                !.parkLog = [f \in Files |-> IF buf[f].parked = <<>> /\ buf[f].retryQ = <<>> THEN <<>> ELSE @[f]],
                !.resolveLog = [f \in Files |-> IF buf[f].parked = <<>> /\ buf[f].retryQ = <<>> THEN <<>> ELSE @[f]]]>>

---------------------------------------------------------------------------
(* Properties. AC numbers refer to #4722.                                 *)

\* AC 1, decisions 4 and 6: text you typed and have not saved never reaches the disk through a Minga write or a reject.
UnsavedNeverOnDisk ==
    \A f \in Files : disk[f] \cap UAtoms \subseteq g.userSaved[f]

\* AC 1, decisions 6 and 12: no queued or parked request lands after the task owner handles Stop.
NoLandAfterStop == \A r \in Reqs : ~g.lateStop[r]

\* ADR-0012 as written, decisions 6 and 12: no queued or parked request lands after you pressed Cmd-. or answered y (including a clean-buffer edit via TryEdit or one that parks after the press).
NoLandAfterStopPressed == \A r \in Reqs : ~g.latePress[r]
NoLandAfterY == \A r \in Reqs : ~g.lateY[r]

\* Decision 6 under the owner's wording: the y's own save never releases a parked edit, because y drops them first.
NoLandFromYSave == \A r \in Reqs : ~g.lateYSave[r]

\* AC 1, decision 5: an edit applies only when the text it targets is still the text Minga read.
AppliesOnlyWhenTargetMatches == ~g.stale

\* Decision 6: SPC a u's y stops the task first, "so it cannot write files the reject has already passed".
NoLandAfterUndoPassed == \A r \in Reqs : ~g.lateUndo[r]

\* #5869: a dirty exact-target reject visibly refuses without changing buffer text, attribution, or waits.
ReviewBufferDirtyRefusal == ~g.badDirtyReviewBuffer

\* Even if all selected units are still pending, no stale revision may enter the reject write.
ReviewBufferRejectsStaleRevision ==
    editor.mode = "review_buffer" =>
        LET f == editor.origin IN buf[f].ph.kind = "reject" => buf[f].rev = editor.offerRev[f]

\* #5869: clean reject success settles the parked calls and seals the file against any later write of that task.
ReviewBufferDropsParked ==
    /\ \A f \in Files : \A r \in TaskParked(buf[f]) : ReqPair(r) \notin g.reviewBufferSuccesses
    /\ \A r \in Reqs : ReqPair(r) \in g.reviewBufferSuccesses => req[r].st # "parked"

ReviewBufferCleanAdmissionDrained == ~g.cleanReviewHadWaits
ReviewBufferKeepsUnselectedUnits == ~g.badReviewSelection
ReviewBufferFenceIsScoped == ~g.badReviewCancel
NoLandAfterReviewBufferReject == ~g.lateReviewBuffer

\* Bug witnesses only: isolate a live write changing the revision, with both units still pending.
StaleRevisionWitness == \A u \in UAtoms : ~typed[u]

\* Show the other task can write f1 after rejection before the original task is wrongly stopped in f2.
TaskWideFenceWitness ==
    /\ req["r3"].st # "idle" => <<"task", "f1">> \in g.reviewBufferSuccesses
    /\ req["r2"].st # "idle" => req["r3"].st = "applied"

\* Decision 6: SPC a u runs all required saves before any reject, skips files whose save failed, holds origin whenever any file fails, and allows succeeded non-origin files to reject cleanly.
UndoTaskContract ==
    /\ (editor.mode = "undo_task" /\ (\E i \in 1..Len(editor.prog) : editor.prog[i].k = "undo_save")) => ~g.undoRejectStarted
    /\ \A f \in g.undoSkip : ~g.undoRejected[f]
    /\ (g.undoHold /\ g.undoOrigin \in Files) => ~g.undoRejected[g.undoOrigin]

\* AC 1, decision 5: parked requests are retried in the order they parked.
PosIn(s, x) == CHOOSE i \in 1..Len(s) : s[i] = x
ArrivalOrder ==
    \A f \in Files : \A i, j \in 1..Len(g.resolveLog[f]) :
        i < j => PosIn(g.parkLog[f], g.resolveLog[f][i]) < PosIn(g.parkLog[f], g.resolveLog[f][j])

\* AC 1, decision 12: a task's result names exactly the edits that reached the disk.
ResultNamesWrites ==
    \A r \in Reqs : task.alive /\ req[r].st \in Done => (req[r].st = "applied" <=> g.landed[r])

\* AC 1, decisions 5 and 12: once Stop is handled and buffers have drained their mailboxes and in-flight work, no parked waits remain and every request has reached a terminal state.
StopHaltsCleanly ==
    (task.alive /\ task.handled /\ \A f \in Files : buf[f].inbox = <<>> /\ ~Busy(buf[f]))
    => /\ \A f \in Files : buf[f].parked = <<>>
       /\ \A r \in Reqs : req[r].st \in Done

\* AC 2, decision 7: if the process died now, opening each file would attribute every line correctly.
\* Under DirtySwapSeed (no prior saved checkpoint), a seeded dirty-only atom stays solely in memory until publish/OrderlyTerminate
\* in two cases: InMemCpUnreviewed (staged save failed pending+saved writes) and InMemCpKeptUnstaged (dirty Keep followed by
\* intentionally unstaged save/auto-save per process.ex:10015-10017 before publish_saved_checkpoint). Only that specific seeded
\* atom is exempted while in memory or if lost on abrupt Crash/failed flush; all live writes and saved-checkpoint kept edits stay checked.
CrashSafeNow ==
    \A f \in Files :
        LET o == OpenAuth(rec[f], disk[f])
        IN \A a \in disk[f] :
              /\ o[a] \in {"minga", "kept"} => a \in MAtoms
              /\ o[a] = "user" => a \in UAtoms
              /\ ~(InMemCpAtom(f, a) \/ a \in g.lostCpAtoms) =>
                    (/\ Truth(a) = "minga" => o[a] = "minga"
                     /\ Truth(a) = "kept" => o[a] = "kept")

\* AC 2: no Minga write is lost. It stays on disk until you reject it or an outside change takes it out.
NoMingaWriteLost ==
    \A r \in Reqs : g.landed[r] =>
        Atom(r) \in disk[ReqFile(r)] \/ Atom(r) \in g.rejected \/ Atom(r) \in g.outRemoved

\* AC 3, decision 7: a Minga write, reject or save never writes over an outside change it could have seen.
\* The one window the ADR accepts (an outside write between the check and the rename) is excluded.
OutsideNotOverwritten == ~g.blind

\* AC 1: with auto-save on, every parked request eventually applies or is refused (or is dropped by a stop or y).
ParkedResolves == \A r \in Reqs : (req[r].st = "parked") ~> (req[r].st \in Done)

=============================================================================
