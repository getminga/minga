-------------------------- MODULE ParserLifecycle --------------------------
\* First-principles TLA+ specification of Minga's tree-sitter parser pool, worker lifecycle, incremental synchronization, sequence-fenced requests, budget isolation, crash/restart containment, and buffer syntax correlation.
\*
\* Design boundary (docs/PROTOCOL.md, docs/ARCHITECTURE.md):
\*   - The BEAM pool (`Minga.Parser.Pool` + `Minga.Parser.Manager`) routes each buffer deterministically by PID to one owning worker, while pool-wide operations (grammar loads, `prepare_language`, `set_visible`, `evict_inactive`, `restart`) fan out to every worker.
\*   - Each BEAM worker (`Worker`, `ParseSync`, `BufferLifecycle`, `BufferRegistry`, `RequestHandler`, `InFlight`, `PortLifecycle`, `EventRouter`) exclusively owns buffer registrations, unique generation identity, `:syntax_off` containment policy, global parse admission, sequence-fenced requests, and crash/restart replay.
\*   - The `minga-parser` OS process (`rust/minga-parser`, `rust/minga-parser-core`) owns per-buffer source mirrors, tree-sitter parse trees, dynamic grammar loading, budget enforcement, and FIFO command execution followed by `query_language_at(0xFFFFFFFF, barrier_id)` barriers. The parser process never owns `:syntax_off` policy and never silently drops lower-version `parse_buffer`/`edit_buffer` commands.
\*   - Each buffer process (`Buffer.Process`, `Buffer.Syntax`) exclusively accepts or rejects syntax deliveries by registration generation, strictly positive parse version, and monotonic ChangeLog sequence.
\*   - `seq` is ChangeLog's monotonically increasing text identity, including across undo, redo, and restore; `ver` is a Port-local parse attempt ID, not the undoable document version. An empty parse completion after failed activation or parsing must not establish a usable incremental tree base.
\*
\* Action to code map (BEAM paths under `lib/minga/`, Rust paths under `rust/`):
\*   Shipped Port entry:          rust/minga-parser/src/main.rs main -> rust/minga-parser/src/port.rs ParserRuntime::run_stream, run_packet; ParserRuntime owns the BufferState table keyed by buffer ID.
\*   OpenOrRegisterBuffer:        parser/pool.ex workers/1; parser/manager.ex worker_for/2, register_buffer_correlated/3, prepare_languages/2; parser/buffer_config.ex; parser/worker.ex handle_call({:register_buffer_correlated, ...}), handle_cast({:prepare_language, ...}); parser/buffer_lifecycle.ex register/5, finish_registration/4; parser/buffer_registry.ex register/5; parser/parse_sync.ex pump/3
\*   BufferEdit:                  buffer/process.ex edit mutations; buffer/change_log.ex monotonic sequence across edit/undo/redo/restore; parser/worker.ex handle_info({:minga_event, :buffer_changed, ...}); parser/parse_sync.ex mark_dirty/4, pump/3
\*   RequestParse:                parser/manager.ex request_parse/2; parser/worker.ex handle_cast({:request_parse, ...}); parser/parse_sync.ex force_parse/3
\*   SetVisible:                  parser/manager.ex set_visible/2; parser/worker.ex handle_cast({:set_visible, ...}); parser/parse_scheduler.ex set_visible/2
\*   BufferSnapshotReplyOk / PortClosed: buffer/process.ex request_sync_snapshot/4; parser/worker.ex handle_info({:buffer_sync_snapshot, ...}); parser/parse_sync.ex handle_snapshot/3, apply_snapshot/5, snapshot_commands/4
\*   SnapshotTimeout:             parser/worker.ex handle_info({:parse_admission_timeout, ...}), handle_parse_timeout/3; parser/parse_sync.ex handle_timeout/3; parser/buffer_lifecycle.ex unregister/4
\*   CloseBuffer / EvictBuffer:   parser/manager.ex unregister_buffer/2, evict_inactive/4; parser/worker.ex handle_call(:unregister_buffer, ...), handle_call(:evict_inactive, ...), handle_info({:DOWN, ...}); parser/buffer_lifecycle.ex unregister/4, handle_down/4, evict_inactive/5; parser/port_lifecycle.ex close_buffer/3
\*   WorkerConfigureGrammar:      parser/manager.ex load_grammar/3; parser/worker.ex load_grammar/3, handle_cast({:send_setup, ...}); parser/port_lifecycle.ex write_unit/5; parser/in_flight.ex; parser/protocol.ex
\*   EnqueueRequest:              parser/manager.ex request_*; parser/worker.ex request_* -> enqueue_request/5; parser/request_handler.ex enqueue/7, defer/6
\*   BufferRequestFenceReply:     buffer/process.ex request_sync_snapshot/4; parser/request_handler.ex handle_snapshot/3; parser/request_state.ex satisfy_fence/4
\*   FlushReadyRequests:          parser/request_handler.ex flush_ready/6, emit_or_reject_request/5, emit_request/5; parser/buffer_registration.ex settled_through?/2 drains requests, but synchronized?/2 requires the exact completed sequence; parser/port_lifecycle.ex write_unit/5 records the request and its completed tree in the FIFO.
\*   ProbeUnusableIndent:         model-only caller probing the raw Port boundary (rust/minga-parser/src/port.rs ParserRuntime::run_packet, handle_request_indent) after tree invalidation
\*   WorkerTimeoutRequest:        parser/worker.ex handle_info({:request_timeout, ...}), handle_info({:buffer_request_timeout, ...}); parser/request_handler.ex timeout/2
\*   StartSnippet / SnippetTimeout: parser/manager.ex highlight_source/3; parser/worker.ex handle_call({:highlight_source, ...}), handle_info({:highlight_source_timeout, ...}); parser/event_router.ex start_highlight/7, timeout_highlight/4; parser/snippet_state.ex
\*   ParserHandleSetup / CrashOnBadGrammar: rust/minga-parser/src/port.rs ParserRuntime::dispatch_command LoadGrammar; rust/minga-parser/src/highlighter.rs Highlighter::load_grammar; rust/minga-parser-core/src/types.rs GrammarLoaded
\*   ParserHandlePrepareLanguage: rust/minga-parser/src/port.rs ParserRuntime::dispatch_command PrepareLanguage; rust/minga-parser/src/highlighter.rs Highlighter::prepare_language
\*   ParserHandleParse* / Unavailable / StaleEdit: rust/minga-parser/src/port.rs ParserRuntime::dispatch_command SetLanguage, handle_parse_buffer, handle_edit_buffer, send_parse_results, stop_parse; BufferState::apply_edits; rust/minga-parser/src/budget.rs Budget::check.
\*     The modeled ExactEditBase is not a Port version check: parser/parse_sync.ex request_snapshot/3 and snapshot_commands/4 build edits from the cursor in parser/buffer_registration.ex snapshot_cursor/1. The Port gets no base version; handle_edit_buffer requires a usable tree and valid byte ranges or requests a full reparse.
\*     ParserHandleParseIgnoredLowerVersion is a model-only regression branch; ParserRuntime has no lower-version rejection gate.
\*   ParserHandleCloseBuffer:     rust/minga-parser/src/port.rs ParserRuntime::dispatch_command CloseBuffer removes the slot; handle_edit_buffer requests a full reparse if a later edit finds no slot.
\*   ParserHandleRequest*:        rust/minga-parser/src/port.rs ParserRuntime::run_packet, dispatch_command RequestIndent/RequestTextobject/RequestTextobjectTarget/RequestDocumentSymbols/RequestMatchItem/RequestStructuralNav/RequestAncestorChain; handle_request_indent, handle_ancestor_chain, activate_tree. The Port queries the usable tree for the buffer ID in FIFO order and replies by request ID; it does not check the required BEAM sequence.
\*   ParserHandleSnippet*:        rust/minga-parser/src/port.rs handle_parse_buffer, send_highlight_completion, stop_parse
\*   ParserHandleBarrier:         rust/minga-parser/src/port.rs ParserRuntime::dispatch_command QueryLanguageAt(BARRIER_BUFFER_ID) replies using the barrier's request ID.
\*   WorkerRecvFromPort:          parser/worker.ex handle_info({port, {:data, data}}), share_injected_languages/2; parser/event_router.ex route/5, deliver_registered/4, complete_parse/5, exceed_budget/6, complete_unit_or_broadcast/5; parser/event_correlation.ex; parser/buffer_registration.ex correlation_for/2; parser/parse_sync.ex complete_parse/4, exceed_parse_budget/3, report_stop/1, complete_unit/3, hold_in_place/4
\*   WorkerRecvFromPort (request result): parser/event_router.ex complete_head_request/3 matches the request ID and recorded tree at the parser/in_flight.ex head. parser/request_handler.ex complete_result/6 and live_result/5 accept only the same buffer registration and tree (parser/buffer_registration.ex current_tree?/2), at the live sequence from buffer/render_revision.ex read/2.
\*   ParserRandomCrash / WorkerPortExit / WorkerStallTimeout: parser/worker.ex handle_info({port, {:exit_status, _}}), handle_info({:EXIT, port, _}), handle_info({:parser_stalled, _}), handle_parser_failure/2, contain/3; parser/parse_sync.ex port_lost/1, hold/2; parser/port_lifecycle.ex kill/3, close/1, reset_units/1, fail_pending/2; parser/os_process.ex kill/2
\*   WorkerScheduledRestart* / BeginManualRestart / WorkerHandleManualRestart: parser/pool.ex init/1; parser/manager.ex restart/1, call_all/3; parser/worker.ex handle_info(:restart_parser, _), handle_call(:restart, _), handle_manual_restart/1, finish_restart/1; parser/port_lifecycle.ex attempt_restart/3, manual_restart/2; parser/port_state.ex; parser/parse_sync.ex restart_pumps/2, turn_syntax_on/1
\*   BufferRecvSyntax:            buffer/process.ex handle_info({:deliver_syntax, _}), receive_syntax/2, next_syntax/2; buffer/syntax.ex for_registration/1, accept_names/3, accept_result/4, accept_injections/3, accept_completion/2, clear_syntax/2, reset_parser_version/1

EXTENDS Integers, Sequences, FiniteSets

CONSTANTS
    Workers,                      \* Non-empty finite set of pool worker indices, e.g. {0} or {0, 1}
    Buffers,                      \* Non-empty finite set of buffer IDs (subset of Nat), e.g. {1, 2}
    Configs,                      \* Non-empty finite set of buffer configs, e.g. {"c1", "c2"} \cup GrammarSet
    Grammars,                     \* Sequence of dynamic grammar keys, e.g. <<"g1", "g2">>
    CrashingGrammars,             \* Subset of GrammarSet that crashes the parser OS process on load
    MaxRegs,                      \* Maximum buffer open / register / re-register operations
    MaxEdits,                     \* Maximum buffer edit operations
    MaxCloses,                    \* Maximum buffer close / eviction operations
    MaxRequests,                  \* Maximum synchronous requests (indent / query)
    MaxSnippets,                  \* Maximum synchronous snippet highlight requests
    MaxCrashes,                   \* Maximum non-grammar-load parser crashes or watchdog stalls
    MaxBudgetStops,               \* Maximum budget_exceeded faults (parse, request, or snippet)
    MaxStaleEdits,                \* Maximum non-deterministic StaleEdit faults on edit_buffer
    MaxSnapshotTimeouts,          \* Maximum snapshot admission timeouts
    MaxMissingBinaries,           \* Maximum failed Port spawns (:binary_not_found)
    MaxManualRestarts,            \* Maximum manual :parser-restart calls
    MaxVisibleChanges,            \* Maximum set_visible priority updates
    MaxForceParses,               \* Maximum forced full-reparse requests
    CheckVersionAndGen,           \* TRUE: enforce generation/version checks; FALSE: stale-highlight bug
    BudgetReleasesAndAnswers,     \* TRUE: budget_exceeded releases admission and answers barrier; FALSE: wedges in_flight
    RestartFiltersClosed,         \* TRUE: restart replays only open registered buffers; FALSE: replays closed buffers too
    RestartFiltersDisabled,       \* TRUE: scheduled restart leaves :syntax_off buffers disabled; FALSE: replays them
    HoldRequiresParsingPhase,     \* TRUE: ParseSync.hold requires active matching (gen, phase="parsing", ver); FALSE: lib bug
    FreshGenOnReregister,         \* TRUE: every registration allocates fresh generation and bufId; FALSE: :existing bug
    StrictUnversionedCorrelation, \* TRUE: :unversioned requires parsing phase and Syntax requires ver > 0; FALSE: lib bug
    NotifyBufferOnSnapshotTimeout,\* TRUE: snapshot timeout drop sends :unregistered to buffer; FALSE: lib bug
    IndentRepliesWhenMissing,     \* TRUE: request_indent replies when tree/buffer missing; FALSE: Rust port.rs/state.rs bug
    ParserAcceptsLowerVersion,    \* TRUE: parser processes lower-version parse/edit; FALSE: Rust state.rs IgnoredStaleVersion bug
    AllowLowerVerReset,           \* TRUE: allows fresh registration keeping closed-idle bufId to restart parse version from 1
    LiveSequenceCheckOnAccept,    \* TRUE: caller acceptance checks live Buffer sequence and current tree (`RequestHandler.live_result/5`); FALSE: accepts stale sequence at reply
    AttributeUnversionedFromFifo  \* TRUE: attributes :unversioned metadata to producing InFlight parse unit before registration check; FALSE: lib EventRouter bug

NoGrammars == <<>>
OneGrammar == <<"g1">>
TwoGrammars == <<"g1", "g2">>
GrammarSet == {Grammars[i] : i \in 1..Len(Grammars)}

ASSUME IsFiniteSet(Workers) /\ Workers # {} /\ Workers \subseteq Nat
ASSUME IsFiniteSet(Buffers) /\ Buffers # {} /\ Buffers \subseteq Nat
ASSUME IsFiniteSet(Configs) /\ Configs # {}
ASSUME CrashingGrammars \subseteq GrammarSet
ASSUME MaxRegs \in Nat /\ MaxEdits \in Nat /\ MaxCloses \in Nat
ASSUME MaxRequests \in Nat /\ MaxSnippets \in Nat /\ MaxCrashes \in Nat
ASSUME MaxBudgetStops \in Nat /\ MaxStaleEdits \in Nat /\ MaxSnapshotTimeouts \in Nat
ASSUME MaxMissingBinaries \in Nat /\ MaxManualRestarts \in Nat /\ MaxVisibleChanges \in Nat /\ MaxForceParses \in Nat
ASSUME CheckVersionAndGen \in BOOLEAN /\ BudgetReleasesAndAnswers \in BOOLEAN
ASSUME RestartFiltersClosed \in BOOLEAN /\ RestartFiltersDisabled \in BOOLEAN
ASSUME HoldRequiresParsingPhase \in BOOLEAN /\ FreshGenOnReregister \in BOOLEAN
ASSUME StrictUnversionedCorrelation \in BOOLEAN /\ NotifyBufferOnSnapshotTimeout \in BOOLEAN
ASSUME IndentRepliesWhenMissing \in BOOLEAN /\ ParserAcceptsLowerVersion \in BOOLEAN
ASSUME AllowLowerVerReset \in BOOLEAN
ASSUME LiveSequenceCheckOnAccept \in BOOLEAN /\ AttributeUnversionedFromFifo \in BOOLEAN

MaxBufIds == MaxRegs + 1
InjLang == "inj"

ExactRequestSequence == TRUE
ThroughSequenceIsEnough == FALSE
CompleteWithoutTree == FALSE
AcknowledgeEmptyParse == TRUE
RequestFrames == {"valid"}
IndentRequestFrames == {"valid", "unavailable", "malformed_with_id", "malformed_without_id"}
ProbeUnusableTree == FALSE
ProbeEnabled == TRUE
AllowReregister == TRUE
NoReregister == FALSE
EmitHighlightDetails == TRUE
OmitHighlightDetails == FALSE
PoolRoutes == [Buffers -> Workers]
SplitPoolRoutes == {f \in [Buffers -> Workers] :
                       /\ \A w \in Workers : \E b \in Buffers : f[b] = w
                       /\ \A b1, b2 \in Buffers : (b1 < b2 /\ f[b1] # f[b2]) => f[b1] <= f[b2]}
AllocGen(w, n) == (MaxRegs + 2) * w + n

VARIABLES
    \* Topology & Buffer processes (`Buffer.Process` + `Buffer.Syntax`)
    bufWorker,         \* [b \in Buffers -> Workers] (immutable pool hash affinity)
    bufOpen,           \* [b \in Buffers -> BOOLEAN]
    bufSeq,            \* [b \in Buffers -> 0..MaxEdits]
    bufConfig,         \* [b \in Buffers -> Configs]
    bufSyntax,         \* [b \in Buffers -> syntax state record]
    toBuffer,          \* [b \in Buffers -> Seq(delivery)]

    \* Per-worker BEAM Manager state (`Worker`, `ParseSync`, `BufferRegistry`, `ParseScheduler`, `InFlight`)
    portAlive,         \* [w \in Workers -> BOOLEAN]
    portRestartPending,\* [w \in Workers -> BOOLEAN]
    portMissing,       \* [w \in Workers -> BOOLEAN]
    portEpoch,         \* [w \in Workers -> Nat]
    restartPendingWorkers, \* SUBSET Workers with pending Manager.restart/1 worker call
    workerSetup,       \* [w \in Workers -> SUBSET GrammarSet]
    triedGrammars,     \* [w \in Workers -> SUBSET GrammarSet]
    prepared,          \* [w \in Workers -> SUBSET (Configs \cup {InjLang})]
    nextBufId,         \* [w \in Workers -> Nat]
    nextGen,           \* [w \in Workers -> Nat] next per-worker registration generation offset
    nextParseVer,      \* [w \in Workers -> Nat]
    reg,               \* [w \in Workers -> [b \in Buffers -> NoReg or RegRec]]
    lastClosedReg,     \* [w \in Workers -> [b \in Buffers -> NoReg or RegRec]]
    visible,           \* [w \in Workers -> SUBSET Buffers]
    schedActive,       \* [w \in Workers -> Buffers \cup {0}]
    schedVisibleQueue, \* [w \in Workers -> Seq(Buffers)]
    schedHiddenQueue,  \* [w \in Workers -> Seq(Buffers)]
    inFlight,          \* [w \in Workers -> Seq(unit)]
    nextBarrierId,     \* [w \in Workers -> Nat]
    pendingReqs,       \* SUBSET active request record
    reqOutcome,        \* [id \in 1..MaxRequests -> caller settlement outcome record]
    nextReqId,         \* Nat
    pendingSnips,      \* [w \in Workers -> SUBSET Nat]

    \* Per-worker Port channels
    toParser,          \* [w \in Workers -> Seq(command)]
    fromParser,        \* [w \in Workers -> Seq(event)]

    \* Per-worker `minga-parser` OS process (note: NO `syntax_off` lives here)
    parserAlive,       \* [w \in Workers -> BOOLEAN]
    parserGrammars,    \* [w \in Workers -> SUBSET GrammarSet]
    parserBuffers,     \* [w \in Workers -> [id \in 1..MaxBufIds -> ParserBufRec]]
    parserWedgedBudget,\* [w \in Workers -> BOOLEAN]
    uncorrelatableRequests, \* SUBSET Nat (request IDs whose indent frame had no complete ID)

    \* Bounded workload and fault counters
    regOps, edits, closeOps, reqCount, snipCount, crashes, budgetStops,
    staleEdits, snapTimeouts, missingBinOps, manualRestarts, visChanges, forceParses

bufferVars     == <<bufWorker, bufOpen, bufSeq, bufConfig, bufSyntax, toBuffer>>
workerVars     == <<portAlive, portRestartPending, portMissing, portEpoch, restartPendingWorkers,
                    workerSetup, triedGrammars, prepared, nextBufId, nextGen, nextParseVer, reg,
                    lastClosedReg, visible, schedActive, schedVisibleQueue, schedHiddenQueue,
                    inFlight, nextBarrierId, pendingReqs, reqOutcome, nextReqId, pendingSnips>>
channelVars    == <<toParser, fromParser>>
parserProcVars == <<parserAlive, parserGrammars, parserBuffers, parserWedgedBudget>>
parserVars     == <<parserProcVars, uncorrelatableRequests>>
boundVars      == <<regOps, edits, closeOps, reqCount, snipCount, crashes, budgetStops,
                    staleEdits, snapTimeouts, missingBinOps, manualRestarts, visChanges, forceParses>>
vars           == <<bufferVars, workerVars, channelVars, parserVars, boundVars>>

-----------------------------------------------------------------------------
(* Data constructors and pure helpers *)

AnyConfig == CHOOSE c \in Configs : TRUE

NoReg == [present |-> FALSE]

EmptyFence == [bufId |-> 0, gen |-> 0, ver |-> 0, seq |-> 0, epoch |-> 0]

EmptyReqOutcome ==
    [status      |-> "none",
     buf         |-> 0,
     validAccept |-> TRUE]

SettleSet(outMap, rqSet, st) ==
    [id \in 1..MaxRequests |->
       IF \E rq \in rqSet : rq.rid = id
       THEN LET rq == CHOOSE r \in rqSet : r.rid = id
            IN [EmptyReqOutcome EXCEPT !.status = st, !.buf = rq.buf]
       ELSE outMap[id]]

EmptySyntax ==
    [status          |-> "none",
     gen             |-> 0,
     ver             |-> 0,
     seq             |-> 0,
     linesVer        |-> 0,
     linesOriginVer  |-> 0,
     linesGen        |-> 0,
     hasNames        |-> FALSE,
     namesVer        |-> 0,
     namesOriginVer  |-> 0,
     namesGen        |-> 0,
     hasInject       |-> FALSE,
     injectVer       |-> 0,
     injectOriginVer |-> 0,
     injectGen       |-> 0,
     settled         |-> FALSE]

EmptyParserBuf ==
    [active    |-> FALSE,
     lang      |-> "none",
     sourceSeq |-> 0,
     hasTree   |-> FALSE,
     ver       |-> 0,
     lastVer   |-> 0,
     hasInj    |-> FALSE]

ExactEditBase(msg, slot) ==
    /\ slot.hasTree
    /\ msg.baseSeq = slot.sourceSeq
    /\ msg.seq > msg.baseSeq

AdmitsParse(msg, slot) ==
    IF msg.kind = "edits" THEN ExactEditBase(msg, slot)
    ELSE msg.seq >= slot.sourceSeq

EmptyParserBufMap == [id \in 1..MaxBufIds |-> EmptyParserBuf]

NewReg(id, gen, trueGen, cfg, dirty) ==
    [present          |-> TRUE,
     id               |-> id,
     gen              |-> gen,
     trueGen          |-> trueGen,
     config           |-> cfg,
     phase            |-> "idle",
     parseVer         |-> 0,
     parseSeq         |-> 0,
     syncedSeq        |-> 0,
     dirtySeq         |-> dirty,
     lastCompletedVer |-> 0,
     forceFull        |-> TRUE,
     freshReg         |-> TRUE,
     abandons         |-> 0]

Pumpable(r) ==
    /\ r.present
    /\ r.phase = "idle"
    /\ (r.forceFull \/ r.dirtySeq > r.syncedSeq)

PreDispatchPumpable(rMap, b, nextActive) ==
    LET r == rMap[b]
    IN /\ r.present
       /\ (r.phase = "idle" \/ (b = nextActive /\ r.phase = "awaiting_snapshot"))
       /\ (r.forceFull \/ r.dirtySeq > r.syncedSeq)

Synchronized(r, reqSeq) ==
    /\ r.present
    /\ r.phase = "idle"
    /\ ~r.forceFull
    /\ r.syncedSeq >= reqSeq

InSeq(x, s) == \E i \in 1..Len(s) : s[i] = x

RemoveFromSeq(x, s) == SelectSeq(s, LAMBDA y : y # x)

EnqueueQueues(vq, hq, vis, b, active) ==
    IF active = b \/ InSeq(b, vq) \/ InSeq(b, hq)
    THEN [vq |-> vq, hq |-> hq]
    ELSE IF b \in vis
         THEN [vq |-> Append(vq, b), hq |-> hq]
         ELSE [vq |-> vq, hq |-> Append(hq, b)]

\* Dispatches head of visible queue first, then hidden queue; skips any non-pumpable entry.
RECURSIVE DispatchFrom(_, _, _, _)
DispatchFrom(rMap, vq, hq, active) ==
    IF active # 0 \/ (vq = <<>> /\ hq = <<>>)
    THEN [reg |-> rMap, vq |-> vq, hq |-> hq, active |-> active]
    ELSE IF vq # <<>>
         THEN LET b == Head(vq)
              IN IF Pumpable(rMap[b])
                 THEN [reg    |-> [rMap EXCEPT ![b].phase = "awaiting_snapshot"],
                       vq     |-> Tail(vq),
                       hq     |-> hq,
                       active |-> b]
                 ELSE DispatchFrom(rMap, Tail(vq), hq, 0)
         ELSE LET b == Head(hq)
              IN IF Pumpable(rMap[b])
                 THEN [reg    |-> [rMap EXCEPT ![b].phase = "awaiting_snapshot"],
                       vq     |-> <<>>,
                       hq     |-> Tail(hq),
                       active |-> b]
                 ELSE DispatchFrom(rMap, <<>>, Tail(hq), 0)

PumpOne(rMap, vq, hq, vis, active, pAlive, b) ==
    IF ~pAlive
    THEN [reg |-> rMap, vq |-> vq, hq |-> hq, active |-> active]
    ELSE LET qs == IF Pumpable(rMap[b]) THEN EnqueueQueues(vq, hq, vis, b, active) ELSE [vq |-> vq, hq |-> hq]
         IN DispatchFrom(rMap, qs.vq, qs.hq, active)

ReleaseOnly(rMap, vq, hq, active, b) ==
    [reg    |-> rMap,
     vq     |-> RemoveFromSeq(b, vq),
     hq     |-> RemoveFromSeq(b, hq),
     active |-> IF active = b THEN 0 ELSE active]

ReleaseAndDispatch(rMap, vq, hq, active, pAlive, b) ==
    LET nextActive == IF active = b THEN 0 ELSE active
        nextVq     == RemoveFromSeq(b, vq)
        nextHq     == RemoveFromSeq(b, hq)
    IN IF pAlive
       THEN DispatchFrom(rMap, nextVq, nextHq, nextActive)
       ELSE [reg |-> rMap, vq |-> nextVq, hq |-> nextHq, active |-> nextActive]

ResetRegState(r) ==
    [r EXCEPT !.syncedSeq = 0, !.lastCompletedVer = 0, !.forceFull = TRUE, !.freshReg = FALSE]

TurnSyntaxOffReg(r) ==
    [ResetRegState(r) EXCEPT !.phase = "syntax_off"]

TurnSyntaxOnReg(r) ==
    IF r.present /\ r.phase = "syntax_off"
    THEN [ResetRegState(r) EXCEPT !.phase = "idle", !.abandons = 0]
    ELSE r

RestartReg(r) ==
    IF ~r.present THEN r
    ELSE IF r.phase = "syntax_off"
         THEN ResetRegState(r)
         ELSE [ResetRegState(r) EXCEPT !.phase = "idle"]

ResolveBufId(rMap, bid) ==
    IF \E b \in Buffers : rMap[b].present /\ rMap[b].id = bid
    THEN CHOOSE b \in Buffers : rMap[b].present /\ rMap[b].id = bid
    ELSE 0

GrammarLoaded(gSet, cfg) ==
    (cfg \in GrammarSet) => (cfg \in gSet)

ReplayGrammarSeq(S) == SelectSeq(Grammars, LAMBDA g : g \in S)

RECURSIVE BuildReplay(_, _, _)
BuildReplay(gSeq, bidStart, curFrames) ==
    IF gSeq = <<>>
    THEN [frames |-> curFrames, units |-> <<>>, nextBid |-> bidStart]
    ELSE LET g    == Head(gSeq)
             rest == BuildReplay(Tail(gSeq), bidStart + 1,
                                 curFrames \o <<[t |-> "setup", grammar |-> g],
                                                [t |-> "barrier", bid |-> bidStart]>>)
             unit == [bid |-> bidStart, owner |-> [kind |-> "replay", grammar |-> g], reported |-> FALSE]
         IN [frames  |-> rest.frames,
             units   |-> <<unit>> \o rest.units,
             nextBid |-> rest.nextBid]

\* Deterministic sequence over any finite subset of Buffers (Nat), independent of buffer count or IDs.
RECURSIVE SortedSeq(_)
SortedSeq(S) ==
    IF S = {} THEN <<>>
    ELSE LET m == CHOOSE b \in S : \A x \in S : b <= x
         IN <<m>> \o SortedSeq(S \ {m})

RECURSIVE BuildClosedReplay(_, _, _, _, _)
BuildClosedReplay(cSeq, rMap, seqMap, bidStart, curFrames) ==
    IF cSeq = <<>>
    THEN [frames |-> curFrames, units |-> <<>>, nextBid |-> bidStart]
    ELSE LET cb   == Head(cSeq)
             cr   == rMap[cb]
             f1   == [t |-> "parse", kind |-> "full", bufId |-> cr.id, cfg |-> cr.config,
                      gen |-> cr.gen, trueGen |-> cr.trueGen, ver |-> 1, seq |-> seqMap[cb]]
             f2   == [t |-> "barrier", bid |-> bidStart]
             u    == [bid |-> bidStart,
                      owner |-> [kind |-> "parse", buf |-> cb, bufId |-> cr.id, gen |-> cr.gen,
                                 trueGen |-> cr.trueGen, ver |-> 1, seq |-> seqMap[cb]],
                      reported |-> FALSE]
             rest == BuildClosedReplay(Tail(cSeq), rMap, seqMap, bidStart + 1, curFrames \o <<f1, f2>>)
         IN [frames  |-> rest.frames,
             units   |-> <<u>> \o rest.units,
             nextBid |-> rest.nextBid]

RECURSIVE EnqueueAll(_, _, _, _, _, _)
EnqueueAll(bSeq, rMap, vq, hq, vis, pAlive) ==
    IF bSeq = <<>>
    THEN [vq |-> vq, hq |-> hq]
    ELSE LET b  == Head(bSeq)
             qs == IF pAlive /\ Pumpable(rMap[b])
                   THEN EnqueueQueues(vq, hq, vis, b, 0)
                   ELSE [vq |-> vq, hq |-> hq]
         IN EnqueueAll(Tail(bSeq), rMap, qs.vq, qs.hq, vis, pAlive)

BarrierIdsInSeq(s, tag) ==
    LET filtered == SelectSeq(s, LAMBDA m : m.t = tag)
    IN [i \in 1..Len(filtered) |-> filtered[i].bid]

InFlightBarrierIds(inf) ==
    [i \in 1..Len(inf) |-> inf[i].bid]

HasWorkForBufId(w, bid) ==
    \/ (\E i \in 1..Len(toParser[w]) : toParser[w][i].t = "parse" /\ toParser[w][i].bufId = bid)
    \/ (\E i \in 1..Len(fromParser[w]) : fromParser[w][i].t \in {"highlight_names", "highlight_line_spans", "injection_ranges", "parse_complete", "budget_exceeded", "request_reparse"} /\ fromParser[w][i].bufId = bid)
    \/ (\E i \in 1..Len(inFlight[w]) : inFlight[w][i].owner.kind = "parse" /\ inFlight[w][i].owner.bufId = bid)

Max(a, b) == IF a >= b THEN a ELSE b

-----------------------------------------------------------------------------
(* Initial state *)

Init ==
    /\ bufWorker \in PoolRoutes
    /\ bufOpen = [b \in Buffers |-> FALSE]
    /\ bufSeq = [b \in Buffers |-> 0]
    /\ bufConfig = [b \in Buffers |-> AnyConfig]
    /\ bufSyntax = [b \in Buffers |-> EmptySyntax]
    /\ toBuffer = [b \in Buffers |-> <<>>]
    /\ portAlive = [w \in Workers |-> TRUE]
    /\ portRestartPending = [w \in Workers |-> FALSE]
    /\ portMissing = [w \in Workers |-> FALSE]
    /\ portEpoch = [w \in Workers |-> 1]
    /\ restartPendingWorkers = {}
    /\ workerSetup = [w \in Workers |-> {}]
    /\ triedGrammars = [w \in Workers |-> {}]
    /\ prepared = [w \in Workers |-> {}]
    /\ nextBufId = [w \in Workers |-> 1]
    /\ nextGen = [w \in Workers |-> 1]
    /\ nextParseVer = [w \in Workers |-> 0]
    /\ reg = [w \in Workers |-> [b \in Buffers |-> NoReg]]
    /\ lastClosedReg = [w \in Workers |-> [b \in Buffers |-> NoReg]]
    /\ visible = [w \in Workers |-> {}]
    /\ schedActive = [w \in Workers |-> 0]
    /\ schedVisibleQueue = [w \in Workers |-> <<>>]
    /\ schedHiddenQueue = [w \in Workers |-> <<>>]
    /\ inFlight = [w \in Workers |-> <<>>]
    /\ nextBarrierId = [w \in Workers |-> 1]
    /\ pendingReqs = {}
    /\ reqOutcome = [id \in 1..MaxRequests |-> EmptyReqOutcome]
    /\ nextReqId = 1
    /\ pendingSnips = [w \in Workers |-> {}]
    /\ toParser = [w \in Workers |-> <<>>]
    /\ fromParser = [w \in Workers |-> <<>>]
    /\ parserAlive = [w \in Workers |-> TRUE]
    /\ parserGrammars = [w \in Workers |-> {}]
    /\ parserBuffers = [w \in Workers |-> EmptyParserBufMap]
    /\ parserWedgedBudget = [w \in Workers |-> FALSE]
    /\ uncorrelatableRequests = {}
    /\ regOps = 0
    /\ edits = 0
    /\ closeOps = 0
    /\ reqCount = 0
    /\ snipCount = 0
    /\ crashes = 0
    /\ budgetStops = 0
    /\ staleEdits = 0
    /\ snapTimeouts = 0
    /\ missingBinOps = 0
    /\ manualRestarts = 0
    /\ visChanges = 0
    /\ forceParses = 0

-----------------------------------------------------------------------------
(* Buffer & Pool/Worker actions *)

OpenOrRegisterBuffer(b, cfg) ==
    /\ regOps < MaxRegs
    /\ LET w          == bufWorker[b]
           isNew      == ~reg[w][b].present
           sameConfig == reg[w][b].present /\ reg[w][b].config = cfg
           newSeq     == IF bufOpen[b] THEN bufSeq[b] ELSE 0
           reuseIdOpt == AllowLowerVerReset /\ sameConfig /\ reg[w][b].phase = "idle" /\ ~HasWorkForBufId(w, reg[w][b].id)
       IN
       /\ (AllowReregister \/ isNew)
       /\ nextBufId[w] <= MaxBufIds
       /\ bufOpen' = [bufOpen EXCEPT ![b] = TRUE]
       /\ bufSeq' = [bufSeq EXCEPT ![b] = newSeq]
       /\ bufConfig' = [bufConfig EXCEPT ![b] = cfg]
       /\ bufSyntax' = IF bufOpen[b] THEN bufSyntax ELSE [bufSyntax EXCEPT ![b] = EmptySyntax]
       /\ regOps' = regOps + 1
       /\ IF isNew
          THEN LET newId   == nextBufId[w]
                   newGen  == AllocGen(w, nextGen[w])
                   r0      == NewReg(newId, newGen, newGen, cfg, newSeq)
                   rMap1   == [reg[w] EXCEPT ![b] = r0]
                   disp    == PumpOne(rMap1, schedVisibleQueue[w], schedHiddenQueue[w], visible[w], schedActive[w], portAlive[w], b)
                   mbox    == IF bufOpen[b]
                              THEN Append(toBuffer[b], [t |-> "registered", gen |-> newGen, trueGen |-> newGen])
                              ELSE <<[t |-> "registered", gen |-> newGen, trueGen |-> newGen]>>
               IN /\ nextBufId' = [nextBufId EXCEPT ![w] = newId + 1]
                  /\ nextGen' = [nextGen EXCEPT ![w] = @ + 1]
                  /\ reg' = [reg EXCEPT ![w] = disp.reg]
                  /\ schedVisibleQueue' = [schedVisibleQueue EXCEPT ![w] = disp.vq]
                  /\ schedHiddenQueue' = [schedHiddenQueue EXCEPT ![w] = disp.hq]
                  /\ schedActive' = [schedActive EXCEPT ![w] = disp.active]
                  /\ lastClosedReg' = [lastClosedReg EXCEPT ![w][b] = NoReg]
                  /\ toBuffer' = [toBuffer EXCEPT ![b] = mbox]
                  /\ pendingReqs' = pendingReqs
                  /\ reqOutcome' = reqOutcome
                  /\ prepared' = [w2 \in Workers |-> IF w2 = w \/ portAlive[w2] THEN prepared[w2] \cup {cfg} ELSE prepared[w2]]
                  /\ toParser' = [w2 \in Workers |->
                                    IF w2 # w /\ portAlive[w2] /\ cfg \notin prepared[w2]
                                    THEN toParser[w2] \o <<[t |-> "prepare_language", lang |-> cfg],
                                                           [t |-> "barrier", bid |-> nextBarrierId[w2]]>>
                                    ELSE toParser[w2]]
                  /\ inFlight' = [w2 \in Workers |->
                                    IF w2 # w /\ portAlive[w2] /\ cfg \notin prepared[w2]
                                    THEN Append(inFlight[w2], [bid |-> nextBarrierId[w2], owner |-> [kind |-> "command"], reported |-> FALSE])
                                    ELSE inFlight[w2]]
                  /\ nextBarrierId' = [w2 \in Workers |->
                                         IF w2 # w /\ portAlive[w2] /\ cfg \notin prepared[w2]
                                         THEN nextBarrierId[w2] + 1
                                         ELSE nextBarrierId[w2]]
          ELSE IF sameConfig /\ ~FreshGenOnReregister
               THEN \* Historical pre-#5759 `:existing` bug: reuses generation and parser bufId without turning syntax on, failing requests, or closing oldId
                    LET trueG == AllocGen(w, nextGen[w])
                        r1    == RestartReg(reg[w][b])
                        rMap1 == [reg[w] EXCEPT ![b] = [r1 EXCEPT !.dirtySeq = newSeq, !.trueGen = trueG]]
                        rel   == ReleaseOnly(rMap1, schedVisibleQueue[w], schedHiddenQueue[w], schedActive[w], b)
                        disp  == PumpOne(rel.reg, rel.vq, rel.hq, visible[w], rel.active, portAlive[w], b)
                    IN /\ nextBufId' = nextBufId
                       /\ nextGen' = [nextGen EXCEPT ![w] = @ + 1]
                       /\ reg' = [reg EXCEPT ![w] = disp.reg]
                       /\ schedVisibleQueue' = [schedVisibleQueue EXCEPT ![w] = disp.vq]
                       /\ schedHiddenQueue' = [schedHiddenQueue EXCEPT ![w] = disp.hq]
                       /\ schedActive' = [schedActive EXCEPT ![w] = disp.active]
                       /\ lastClosedReg' = lastClosedReg
                       /\ pendingReqs' = pendingReqs
                       /\ reqOutcome' = reqOutcome
                       /\ toBuffer' = [toBuffer EXCEPT ![b] = Append(@, [t |-> "registered", gen |-> r1.gen, trueGen |-> trueG])]
                       /\ prepared' = [w2 \in Workers |-> IF w2 = w \/ portAlive[w2] THEN prepared[w2] \cup {cfg} ELSE prepared[w2]]
                       /\ toParser' = [w2 \in Workers |->
                                         IF w2 # w /\ portAlive[w2] /\ cfg \notin prepared[w2]
                                         THEN toParser[w2] \o <<[t |-> "prepare_language", lang |-> cfg],
                                                                [t |-> "barrier", bid |-> nextBarrierId[w2]]>>
                                         ELSE toParser[w2]]
                       /\ inFlight' = [w2 \in Workers |->
                                         IF w2 # w /\ portAlive[w2] /\ cfg \notin prepared[w2]
                                         THEN Append(inFlight[w2], [bid |-> nextBarrierId[w2], owner |-> [kind |-> "command"], reported |-> FALSE])
                                         ELSE inFlight[w2]]
                       /\ nextBarrierId' = [w2 \in Workers |->
                                              IF w2 # w /\ portAlive[w2] /\ cfg \notin prepared[w2]
                                              THEN nextBarrierId[w2] + 1
                                              ELSE nextBarrierId[w2]]
               ELSE \* Clean replacement / re-registration: allocates fresh generation, rotates bufId (or reuses idle bufId when AllowLowerVerReset), closes oldId, fails requests
                    LET oldId   == reg[w][b].id
                        keepId  == reuseIdOpt
                        newId   == IF keepId THEN oldId ELSE nextBufId[w]
                        newGen  == AllocGen(w, nextGen[w])
                        r0      == NewReg(newId, newGen, newGen, cfg, newSeq)
                        rMap1   == [reg[w] EXCEPT ![b] = r0]
                        rel     == ReleaseOnly(rMap1, schedVisibleQueue[w], schedHiddenQueue[w], schedActive[w], b)
                        disp    == PumpOne(rel.reg, rel.vq, rel.hq, visible[w], rel.active, portAlive[w], b)
                        closeW  == (~keepId) /\ portAlive[w]
                        failSet == {rq \in pendingReqs : rq.buf = b}
                    IN /\ nextBufId' = IF keepId THEN nextBufId ELSE [nextBufId EXCEPT ![w] = newId + 1]
                       /\ nextGen' = [nextGen EXCEPT ![w] = @ + 1]
                       /\ reg' = [reg EXCEPT ![w] = disp.reg]
                       /\ schedVisibleQueue' = [schedVisibleQueue EXCEPT ![w] = disp.vq]
                       /\ schedHiddenQueue' = [schedHiddenQueue EXCEPT ![w] = disp.hq]
                       /\ schedActive' = [schedActive EXCEPT ![w] = disp.active]
                       /\ lastClosedReg' = [lastClosedReg EXCEPT ![w][b] = NoReg]
                       /\ pendingReqs' = pendingReqs \ failSet
                       /\ reqOutcome' = SettleSet(reqOutcome, failSet, "rejected")
                       /\ toBuffer' = [toBuffer EXCEPT ![b] = Append(@, [t |-> "registered", gen |-> newGen, trueGen |-> newGen])]
                       /\ prepared' = [w2 \in Workers |-> IF w2 = w \/ portAlive[w2] THEN prepared[w2] \cup {cfg} ELSE prepared[w2]]
                       /\ toParser' = [w2 \in Workers |->
                                         IF w2 = w
                                         THEN IF closeW
                                              THEN toParser[w] \o <<[t |-> "close_buffer", bufId |-> oldId],
                                                                    [t |-> "barrier", bid |-> nextBarrierId[w]]>>
                                              ELSE toParser[w]
                                         ELSE IF portAlive[w2] /\ cfg \notin prepared[w2]
                                              THEN toParser[w2] \o <<[t |-> "prepare_language", lang |-> cfg],
                                                                     [t |-> "barrier", bid |-> nextBarrierId[w2]]>>
                                              ELSE toParser[w2]]
                       /\ inFlight' = [w2 \in Workers |->
                                         IF w2 = w
                                         THEN IF closeW
                                              THEN Append(inFlight[w], [bid |-> nextBarrierId[w], owner |-> [kind |-> "command"], reported |-> FALSE])
                                              ELSE inFlight[w]
                                         ELSE IF portAlive[w2] /\ cfg \notin prepared[w2]
                                              THEN Append(inFlight[w2], [bid |-> nextBarrierId[w2], owner |-> [kind |-> "command"], reported |-> FALSE])
                                              ELSE inFlight[w2]]
                       /\ nextBarrierId' = [w2 \in Workers |->
                                              IF w2 = w
                                              THEN IF closeW THEN nextBarrierId[w] + 1 ELSE nextBarrierId[w]
                                              ELSE IF portAlive[w2] /\ cfg \notin prepared[w2]
                                                   THEN nextBarrierId[w2] + 1
                                                   ELSE nextBarrierId[w2]]
    /\ UNCHANGED <<bufWorker, portAlive, portRestartPending, portMissing, portEpoch, restartPendingWorkers,
                   workerSetup, triedGrammars, nextParseVer, visible, nextReqId,
                   pendingSnips, fromParser, parserVars,
                   edits, closeOps, reqCount, snipCount, crashes, budgetStops,
                   staleEdits, snapTimeouts, missingBinOps, manualRestarts, visChanges, forceParses>>

BufferEdit(b) ==
    /\ bufOpen[b]
    /\ edits < MaxEdits
    /\ LET w       == bufWorker[b]
           nextSeq == bufSeq[b] + 1
       IN /\ bufSeq' = [bufSeq EXCEPT ![b] = nextSeq]
          /\ edits' = edits + 1
          /\ IF reg[w][b].present /\ reg[w][b].dirtySeq < nextSeq
             THEN LET rMap1 == [reg[w] EXCEPT ![b].dirtySeq = nextSeq]
                      disp  == PumpOne(rMap1, schedVisibleQueue[w], schedHiddenQueue[w], visible[w], schedActive[w], portAlive[w], b)
                  IN /\ reg' = [reg EXCEPT ![w] = disp.reg]
                     /\ schedVisibleQueue' = [schedVisibleQueue EXCEPT ![w] = disp.vq]
                     /\ schedHiddenQueue' = [schedHiddenQueue EXCEPT ![w] = disp.hq]
                     /\ schedActive' = [schedActive EXCEPT ![w] = disp.active]
             ELSE UNCHANGED <<reg, schedVisibleQueue, schedHiddenQueue, schedActive>>
    /\ UNCHANGED <<bufWorker, bufOpen, bufConfig, bufSyntax, toBuffer,
                   portAlive, portRestartPending, portMissing, portEpoch, restartPendingWorkers, workerSetup,
                   triedGrammars, prepared, nextBufId, nextGen, nextParseVer, lastClosedReg,
                   visible, inFlight, nextBarrierId, pendingReqs, reqOutcome, nextReqId, pendingSnips,
                   channelVars, parserVars,
                   regOps, closeOps, reqCount, snipCount, crashes, budgetStops,
                   staleEdits, snapTimeouts, missingBinOps, manualRestarts, visChanges, forceParses>>

SetVisible(w, visSet) ==
    /\ visChanges < MaxVisibleChanges
    /\ \E b \in Buffers : bufWorker[b] = w /\ reg[w][b].present
    /\ visSet \subseteq {b \in Buffers : bufWorker[b] = w /\ reg[w][b].present}
    /\ visSet # visible[w]
    /\ LET combined == schedVisibleQueue[w] \o schedHiddenQueue[w]
       IN /\ visible' = [visible EXCEPT ![w] = visSet]
          /\ schedVisibleQueue' = [schedVisibleQueue EXCEPT ![w] = SelectSeq(combined, LAMBDA b : b \in visSet)]
          /\ schedHiddenQueue' = [schedHiddenQueue EXCEPT ![w] = SelectSeq(combined, LAMBDA b : b \notin visSet)]
          /\ visChanges' = visChanges + 1
    /\ UNCHANGED <<bufferVars, portAlive, portRestartPending, portMissing, portEpoch, restartPendingWorkers,
                   workerSetup, triedGrammars, prepared, nextBufId, nextGen, nextParseVer,
                   reg, lastClosedReg, schedActive, inFlight, nextBarrierId, pendingReqs, reqOutcome,
                   nextReqId, pendingSnips, channelVars, parserVars,
                   regOps, edits, closeOps, reqCount, snipCount, crashes, budgetStops,
                   staleEdits, snapTimeouts, missingBinOps, manualRestarts, forceParses>>

RequestParse(b) ==
    LET w == bufWorker[b]
        r == reg[w][b]
    IN /\ forceParses < MaxForceParses
       /\ bufOpen[b]
       /\ r.present
       /\ r.phase # "syntax_off"
       /\ forceParses' = forceParses + 1
       /\ LET rMap1 == [reg[w] EXCEPT ![b] = RestartReg(r)]
              rel   == ReleaseOnly(rMap1, schedVisibleQueue[w], schedHiddenQueue[w], schedActive[w], b)
              disp  == PumpOne(rel.reg, rel.vq, rel.hq, visible[w], rel.active, portAlive[w], b)
          IN /\ reg' = [reg EXCEPT ![w] = disp.reg]
             /\ schedVisibleQueue' = [schedVisibleQueue EXCEPT ![w] = disp.vq]
             /\ schedHiddenQueue' = [schedHiddenQueue EXCEPT ![w] = disp.hq]
             /\ schedActive' = [schedActive EXCEPT ![w] = disp.active]
       /\ UNCHANGED <<bufferVars, portAlive, portRestartPending, portMissing, portEpoch, restartPendingWorkers,
                      workerSetup, triedGrammars, prepared, nextBufId, nextGen, nextParseVer,
                      lastClosedReg, visible, inFlight, nextBarrierId, pendingReqs, reqOutcome, nextReqId,
                      pendingSnips, channelVars, parserVars,
                      regOps, edits, closeOps, reqCount, snipCount, crashes, budgetStops,
                      staleEdits, snapTimeouts, missingBinOps, manualRestarts, visChanges>>

EmitSnapshotParse(w, b, r, kind, curSeq, ver, nextWorkerVer) ==
    LET rNext == [r EXCEPT !.phase = "parsing",
                           !.parseVer = ver,
                           !.parseSeq = curSeq,
                           !.forceFull = (r.forceFull /\ kind # "full")]
        cmd   == [t |-> "parse", kind |-> kind, bufId |-> r.id, cfg |-> r.config,
                  gen |-> r.gen, trueGen |-> r.trueGen, ver |-> ver, seq |-> curSeq, baseSeq |-> r.syncedSeq]
        bar   == [t |-> "barrier", bid |-> nextBarrierId[w]]
        unit  == [bid |-> nextBarrierId[w],
                  owner |-> [kind |-> "parse", buf |-> b, bufId |-> r.id, gen |-> r.gen,
                             trueGen |-> r.trueGen, ver |-> ver, seq |-> curSeq],
                  reported |-> FALSE]
    IN /\ nextParseVer' = [nextParseVer EXCEPT ![w] = nextWorkerVer]
       /\ reg' = [reg EXCEPT ![w][b] = rNext]
       /\ toParser' = [toParser EXCEPT ![w] = @ \o <<cmd, bar>>]
       /\ inFlight' = [inFlight EXCEPT ![w] = Append(@, unit)]
       /\ nextBarrierId' = [nextBarrierId EXCEPT ![w] = @ + 1]
       /\ UNCHANGED <<schedVisibleQueue, schedHiddenQueue, schedActive>>

BufferSnapshotReplyOk(b) ==
    LET w == bufWorker[b]
        r == reg[w][b]
    IN /\ r.present
       /\ r.phase = "awaiting_snapshot"
       /\ schedActive[w] = b
       /\ LET curSeq == bufSeq[b]
          IN IF ~r.forceFull /\ curSeq <= r.syncedSeq
             THEN LET rDone == [r EXCEPT !.phase = "idle", !.syncedSeq = curSeq]
                      rMap1 == [reg[w] EXCEPT ![b] = rDone]
                      rel   == ReleaseOnly(rMap1, schedVisibleQueue[w], schedHiddenQueue[w], schedActive[w], b)
                      disp  == PumpOne(rel.reg, rel.vq, rel.hq, visible[w], rel.active, portAlive[w], b)
                  IN /\ reg' = [reg EXCEPT ![w] = disp.reg]
                     /\ schedVisibleQueue' = [schedVisibleQueue EXCEPT ![w] = disp.vq]
                     /\ schedHiddenQueue' = [schedHiddenQueue EXCEPT ![w] = disp.hq]
                     /\ schedActive' = [schedActive EXCEPT ![w] = disp.active]
                     /\ UNCHANGED <<nextParseVer, toParser, inFlight, nextBarrierId>>
             ELSE IF ~portAlive[w]
                  THEN LET rMap1 == [reg[w] EXCEPT ![b] = RestartReg(r)]
                           rel   == ReleaseAndDispatch(rMap1, schedVisibleQueue[w], schedHiddenQueue[w], schedActive[w], FALSE, b)
                       IN /\ reg' = [reg EXCEPT ![w] = rel.reg]
                          /\ schedVisibleQueue' = [schedVisibleQueue EXCEPT ![w] = rel.vq]
                          /\ schedHiddenQueue' = [schedHiddenQueue EXCEPT ![w] = rel.hq]
                          /\ schedActive' = [schedActive EXCEPT ![w] = rel.active]
                          /\ UNCHANGED <<nextParseVer, toParser, inFlight, nextBarrierId>>
                  ELSE \E kind \in (IF r.forceFull THEN {"full"} ELSE {"full", "edits"}) :
                       IF AllowLowerVerReset /\ kind = "full" /\ r.freshReg /\ r.forceFull /\ r.lastCompletedVer = 0 /\ nextParseVer[w] >= 1
                       THEN \/ EmitSnapshotParse(w, b, r, kind, curSeq, nextParseVer[w] + 1, nextParseVer[w] + 1)
                            \/ EmitSnapshotParse(w, b, r, kind, curSeq, 1, nextParseVer[w])
                       ELSE EmitSnapshotParse(w, b, r, kind, curSeq, nextParseVer[w] + 1, nextParseVer[w] + 1)
       /\ UNCHANGED <<bufferVars, portAlive, portRestartPending, portMissing, portEpoch, restartPendingWorkers,
                      workerSetup, triedGrammars, prepared, nextBufId, nextGen, lastClosedReg,
                      visible, pendingReqs, reqOutcome, nextReqId, pendingSnips, fromParser, parserVars, boundVars>>

\* Write to a Port whose OS process just died before `{:exit_status, _}` reached the Worker mailbox (`parse_sync.ex:397-405`).
BufferSnapshotReplyPortClosed(b) ==
    LET w == bufWorker[b]
        r == reg[w][b]
    IN /\ portAlive[w]
       /\ ~parserAlive[w]
       /\ r.present
       /\ r.phase = "awaiting_snapshot"
       /\ schedActive[w] = b
       /\ (r.forceFull \/ bufSeq[b] > r.syncedSeq)
       /\ reg' = [reg EXCEPT ![w][b] = RestartReg(r)]
       /\ schedActive' = [schedActive EXCEPT ![w] = 0]
       /\ schedVisibleQueue' = [schedVisibleQueue EXCEPT ![w] = <<>>]
       /\ schedHiddenQueue' = [schedHiddenQueue EXCEPT ![w] = <<>>]
       /\ UNCHANGED <<bufferVars, portAlive, portRestartPending, portMissing, portEpoch, restartPendingWorkers,
                      workerSetup, triedGrammars, prepared, nextBufId, nextGen, nextParseVer,
                      lastClosedReg, visible, inFlight, nextBarrierId, pendingReqs, reqOutcome, nextReqId,
                      pendingSnips, channelVars, parserVars, boundVars>>

SnapshotTimeout(b) ==
    LET w == bufWorker[b]
        r == reg[w][b]
    IN /\ snapTimeouts < MaxSnapshotTimeouts
       /\ r.present
       /\ r.phase = "awaiting_snapshot"
       /\ schedActive[w] = b
       /\ snapTimeouts' = snapTimeouts + 1
       /\ LET oldId   == r.id
              rMap1   == [reg[w] EXCEPT ![b] = NoReg]
              rel     == ReleaseAndDispatch(rMap1, schedVisibleQueue[w], schedHiddenQueue[w], schedActive[w], portAlive[w], b)
              failSet == {rq \in pendingReqs : rq.buf = b}
          IN /\ reg' = [reg EXCEPT ![w] = rel.reg]
             /\ schedVisibleQueue' = [schedVisibleQueue EXCEPT ![w] = rel.vq]
             /\ schedHiddenQueue' = [schedHiddenQueue EXCEPT ![w] = rel.hq]
             /\ schedActive' = [schedActive EXCEPT ![w] = rel.active]
             /\ pendingReqs' = pendingReqs \ failSet
             /\ reqOutcome' = SettleSet(reqOutcome, failSet, "rejected")
             /\ toBuffer' = IF NotifyBufferOnSnapshotTimeout /\ bufOpen[b]
                            THEN [toBuffer EXCEPT ![b] = Append(@, [t |-> "unregistered"])]
                            ELSE toBuffer
             /\ IF portAlive[w]
                THEN /\ toParser' = [toParser EXCEPT ![w] = @ \o <<[t |-> "close_buffer", bufId |-> oldId],
                                                                  [t |-> "barrier", bid |-> nextBarrierId[w]]>>]
                     /\ inFlight' = [inFlight EXCEPT ![w] = Append(@, [bid |-> nextBarrierId[w], owner |-> [kind |-> "command"], reported |-> FALSE])]
                     /\ nextBarrierId' = [nextBarrierId EXCEPT ![w] = @ + 1]
                ELSE UNCHANGED <<toParser, inFlight, nextBarrierId>>
       /\ UNCHANGED <<bufWorker, bufOpen, bufSeq, bufConfig, bufSyntax,
                      portAlive, portRestartPending, portMissing, portEpoch, restartPendingWorkers, workerSetup,
                      triedGrammars, prepared, nextBufId, nextGen, nextParseVer, lastClosedReg,
                      visible, nextReqId, pendingSnips, fromParser, parserVars,
                      regOps, edits, closeOps, reqCount, snipCount, crashes, budgetStops,
                      staleEdits, missingBinOps, manualRestarts, visChanges, forceParses>>

UnregisterBufferCommon(b, isClose) ==
    LET w == bufWorker[b]
        r == reg[w][b]
    IN /\ closeOps < MaxCloses
       /\ r.present
       /\ LET oldId   == r.id
              rMap1   == [reg[w] EXCEPT ![b] = NoReg]
              rel     == ReleaseAndDispatch(rMap1, schedVisibleQueue[w], schedHiddenQueue[w], schedActive[w], portAlive[w], b)
              failSet == {rq \in pendingReqs : rq.buf = b}
          IN /\ closeOps' = closeOps + 1
             /\ reg' = [reg EXCEPT ![w] = rel.reg]
             /\ schedVisibleQueue' = [schedVisibleQueue EXCEPT ![w] = rel.vq]
             /\ schedHiddenQueue' = [schedHiddenQueue EXCEPT ![w] = rel.hq]
             /\ schedActive' = [schedActive EXCEPT ![w] = rel.active]
             /\ lastClosedReg' = [lastClosedReg EXCEPT ![w][b] = r]
             /\ pendingReqs' = pendingReqs \ failSet
             /\ reqOutcome' = SettleSet(reqOutcome, failSet, "rejected")
             /\ IF isClose
                THEN /\ bufOpen' = [bufOpen EXCEPT ![b] = FALSE]
                     /\ bufSyntax' = [bufSyntax EXCEPT ![b] = EmptySyntax]
                     /\ toBuffer' = [toBuffer EXCEPT ![b] = <<>>]
                ELSE /\ UNCHANGED <<bufOpen, bufSyntax>>
                     /\ toBuffer' = [toBuffer EXCEPT ![b] = Append(@, [t |-> "unregistered"])]
             /\ IF portAlive[w]
                THEN /\ toParser' = [toParser EXCEPT ![w] = @ \o <<[t |-> "close_buffer", bufId |-> oldId],
                                                                  [t |-> "barrier", bid |-> nextBarrierId[w]]>>]
                     /\ inFlight' = [inFlight EXCEPT ![w] = Append(@, [bid |-> nextBarrierId[w], owner |-> [kind |-> "command"], reported |-> FALSE])]
                     /\ nextBarrierId' = [nextBarrierId EXCEPT ![w] = @ + 1]
                ELSE UNCHANGED <<toParser, inFlight, nextBarrierId>>
       /\ UNCHANGED <<bufWorker, bufSeq, bufConfig, portAlive, portRestartPending, portMissing,
                      portEpoch, restartPendingWorkers, workerSetup, triedGrammars, prepared, nextBufId, nextGen,
                      nextParseVer, visible, nextReqId, pendingSnips, fromParser, parserVars,
                      regOps, edits, reqCount, snipCount, crashes, budgetStops, staleEdits,
                      snapTimeouts, missingBinOps, manualRestarts, visChanges, forceParses>>

CloseBuffer(b) == UnregisterBufferCommon(b, TRUE)
EvictBuffer(b) == UnregisterBufferCommon(b, FALSE)

WorkerConfigureGrammar(g) ==
    /\ g \in GrammarSet
    /\ \E w \in Workers : g \notin triedGrammars[w]
    /\ triedGrammars' = [w \in Workers |-> triedGrammars[w] \cup {g}]
    /\ workerSetup' = [w \in Workers |-> workerSetup[w] \cup {g}]
    /\ toParser' = [w \in Workers |->
                      IF portAlive[w]
                      THEN toParser[w] \o <<[t |-> "setup", grammar |-> g],
                                            [t |-> "barrier", bid |-> nextBarrierId[w]]>>
                      ELSE toParser[w]]
    /\ inFlight' = [w \in Workers |->
                      IF portAlive[w]
                      THEN Append(inFlight[w], [bid |-> nextBarrierId[w],
                                                owner |-> [kind |-> IF w = 0 THEN "setup" ELSE "mirror", grammar |-> g],
                                                reported |-> FALSE])
                      ELSE inFlight[w]]
    /\ nextBarrierId' = [w \in Workers |-> IF portAlive[w] THEN nextBarrierId[w] + 1 ELSE nextBarrierId[w]]
    /\ UNCHANGED <<bufferVars, portAlive, portRestartPending, portMissing, portEpoch, restartPendingWorkers,
                   prepared, nextBufId, nextGen, nextParseVer, reg, lastClosedReg,
                   visible, schedActive, schedVisibleQueue, schedHiddenQueue, pendingReqs, reqOutcome,
                   nextReqId, pendingSnips, fromParser, parserVars, boundVars>>

EnqueueRequest(b, kind) ==
    LET w == bufWorker[b]
        r == reg[w][b]
    IN /\ reqCount < MaxRequests
       /\ bufOpen[b]
       /\ portAlive[w]
       /\ r.present
       /\ r.phase # "syntax_off"
       /\ pendingReqs' = pendingReqs \cup {[rid     |-> nextReqId,
                                            worker  |-> w,
                                            buf     |-> b,
                                            kind    |-> kind,
                                            reqSeq  |-> 0,
                                            fenced  |-> FALSE,
                                            state   |-> "deferred",
                                            fence   |-> EmptyFence]}
       /\ reqOutcome' = [reqOutcome EXCEPT ![nextReqId] = [EmptyReqOutcome EXCEPT !.status = "pending", !.buf = b]]
       /\ nextReqId' = nextReqId + 1
       /\ reqCount' = reqCount + 1
       /\ UNCHANGED <<bufferVars, portAlive, portRestartPending, portMissing, portEpoch, restartPendingWorkers,
                      workerSetup, triedGrammars, prepared, nextBufId, nextGen, nextParseVer,
                      reg, lastClosedReg, visible, schedActive, schedVisibleQueue,
                      schedHiddenQueue, inFlight, nextBarrierId, pendingSnips,
                      channelVars, parserVars, regOps, edits, closeOps, snipCount,
                      crashes, budgetStops, staleEdits, snapTimeouts, missingBinOps,
                      manualRestarts, visChanges, forceParses>>

BufferRequestFenceReply(b) ==
    LET w == bufWorker[b]
    IN /\ bufOpen[b]
       /\ reg[w][b].present
       /\ \E rq \in pendingReqs :
             /\ rq.buf = b
             /\ ~rq.fenced
             /\ LET curSeq == bufSeq[b]
                    rMap1  == IF reg[w][b].dirtySeq < curSeq THEN [reg[w] EXCEPT ![b].dirtySeq = curSeq] ELSE reg[w]
                    disp   == PumpOne(rMap1, schedVisibleQueue[w], schedHiddenQueue[w], visible[w], schedActive[w], portAlive[w], b)
                IN /\ pendingReqs' = (pendingReqs \ {rq}) \cup {[rq EXCEPT !.fenced = TRUE, !.reqSeq = curSeq]}
                   /\ reg' = [reg EXCEPT ![w] = disp.reg]
                   /\ schedVisibleQueue' = [schedVisibleQueue EXCEPT ![w] = disp.vq]
                   /\ schedHiddenQueue' = [schedHiddenQueue EXCEPT ![w] = disp.hq]
                   /\ schedActive' = [schedActive EXCEPT ![w] = disp.active]
       /\ UNCHANGED <<bufferVars, portAlive, portRestartPending, portMissing, portEpoch, restartPendingWorkers,
                      workerSetup, triedGrammars, prepared, nextBufId, nextGen, nextParseVer,
                      lastClosedReg, visible, inFlight, nextBarrierId, reqOutcome, nextReqId,
                      pendingSnips, channelVars, parserVars, boundVars>>

WriteRequest(w, rq, r, sequence, version) ==
    LET fence == [bufId |-> r.id, gen |-> r.gen, ver |-> version,
                  seq |-> sequence, epoch |-> portEpoch[w]]
    IN /\ pendingReqs' = (pendingReqs \ {rq}) \cup
                         {[rq EXCEPT !.state = "in_flight", !.fence = fence]}
       /\ toParser' = [toParser EXCEPT ![w] = @ \o <<[t |-> "request", bufId |-> r.id,
                                                      reqId |-> rq.rid, kind |-> rq.kind,
                                                      reqSeq |-> rq.reqSeq, fence |-> fence],
                                                     [t |-> "barrier", bid |-> nextBarrierId[w]]>>]
       /\ inFlight' = [inFlight EXCEPT ![w] = Append(@, [bid |-> nextBarrierId[w],
                                                         owner |-> [kind |-> "request", buf |-> rq.buf, reqId |-> rq.rid, fence |-> fence],
                                                         reported |-> FALSE])]
       /\ nextBarrierId' = [nextBarrierId EXCEPT ![w] = @ + 1]

FlushReadyRequests(b) ==
    LET w == bufWorker[b]
    IN /\ portAlive[w]
       /\ reg[w][b].present
       /\ \E rq \in pendingReqs :
             /\ rq.buf = b
             /\ rq.fenced
             /\ rq.state = "deferred"
             /\ Synchronized(reg[w][b], rq.reqSeq)
             /\ IF ExactRequestSequence /\ reg[w][b].syncedSeq # rq.reqSeq
                THEN /\ pendingReqs' = pendingReqs \ {rq}
                     /\ reqOutcome' = SettleSet(reqOutcome, {rq}, "rejected")
                     /\ UNCHANGED <<toParser, inFlight, nextBarrierId>>
                ELSE /\ WriteRequest(w, rq, reg[w][b], reg[w][b].syncedSeq, reg[w][b].lastCompletedVer)
                     /\ UNCHANGED reqOutcome
       /\ UNCHANGED <<bufferVars, portAlive, portRestartPending, portMissing, portEpoch, restartPendingWorkers,
                      workerSetup, triedGrammars, prepared, nextBufId, nextGen, nextParseVer,
                      reg, lastClosedReg, visible, schedActive, schedVisibleQueue,
                      schedHiddenQueue, nextReqId, pendingSnips, fromParser, parserVars, boundVars>>

ProbeUnusableIndent(b) ==
    /\ ProbeUnusableTree
    /\ LET w == bufWorker[b]
           r == reg[w][b]
       IN /\ portAlive[w]
          /\ r.present
          /\ r.phase = "awaiting_snapshot"
          /\ LET slot == parserBuffers[w][r.id]
             IN /\ ~slot.hasTree
                /\ slot.ver > 0
                /\ \E rq \in pendingReqs :
                      /\ rq.buf = b
                      /\ rq.fenced
                      /\ rq.state = "deferred"
                      /\ rq.reqSeq = slot.sourceSeq
                      /\ WriteRequest(w, rq, r, slot.sourceSeq, slot.ver)
    /\ UNCHANGED <<bufferVars, portAlive, portRestartPending, portMissing, portEpoch, restartPendingWorkers,
                   workerSetup, triedGrammars, prepared, nextBufId, nextGen, nextParseVer,
                   reg, lastClosedReg, visible, schedActive, schedVisibleQueue,
                   schedHiddenQueue, reqOutcome, nextReqId, pendingSnips, fromParser, parserVars, boundVars>>

\* Caller timer starts at EnqueueRequest (`RequestHandler.defer/6`) and can expire at any phase, even with fence, barrier, or queued reply present.
WorkerTimeoutRequest ==
    /\ \E rq \in pendingReqs :
          /\ pendingReqs' = pendingReqs \ {rq}
          /\ reqOutcome' = SettleSet(reqOutcome, {rq}, "rejected")
    /\ UNCHANGED <<bufferVars, portAlive, portRestartPending, portMissing, portEpoch, restartPendingWorkers,
                   workerSetup, triedGrammars, prepared, nextBufId, nextGen, nextParseVer,
                   reg, lastClosedReg, visible, schedActive, schedVisibleQueue,
                   schedHiddenQueue, inFlight, nextBarrierId, nextReqId, pendingSnips,
                   channelVars, parserVars, boundVars>>

StartSnippet(w) ==
    /\ snipCount < MaxSnippets
    /\ portAlive[w]
    /\ LET sid == snipCount + 1
       IN /\ snipCount' = snipCount + 1
          /\ pendingSnips' = [pendingSnips EXCEPT ![w] = @ \cup {sid}]
          /\ toParser' = [toParser EXCEPT ![w] = @ \o <<[t |-> "snippet_parse", snipId |-> sid],
                                                        [t |-> "barrier", bid |-> nextBarrierId[w]]>>]
          /\ inFlight' = [inFlight EXCEPT ![w] = Append(@, [bid |-> nextBarrierId[w],
                                                            owner |-> [kind |-> "snippet", snipId |-> sid],
                                                            reported |-> FALSE])]
          /\ nextBarrierId' = [nextBarrierId EXCEPT ![w] = @ + 1]
    /\ UNCHANGED <<bufferVars, portAlive, portRestartPending, portMissing, portEpoch, restartPendingWorkers,
                   workerSetup, triedGrammars, prepared, nextBufId, nextGen, nextParseVer,
                   reg, lastClosedReg, visible, schedActive, schedVisibleQueue,
                   schedHiddenQueue, pendingReqs, reqOutcome, nextReqId, fromParser, parserVars,
                   regOps, edits, closeOps, reqCount, crashes, budgetStops, staleEdits,
                   snapTimeouts, missingBinOps, manualRestarts, visChanges, forceParses>>

-----------------------------------------------------------------------------
(* Parser OS process (`minga-parser`) actions *)

ParserHandleSetup(w) ==
    /\ parserAlive[w]
    /\ toParser[w] # <<>>
    /\ Head(toParser[w]).t = "setup"
    /\ Head(toParser[w]).grammar \notin CrashingGrammars
    /\ LET msg == Head(toParser[w])
       IN /\ toParser' = [toParser EXCEPT ![w] = Tail(@)]
          /\ parserGrammars' = [parserGrammars EXCEPT ![w] = @ \cup {msg.grammar}]
          /\ fromParser' = [fromParser EXCEPT ![w] = Append(@, [t |-> "grammar_loaded", ok |-> TRUE, grammar |-> msg.grammar])]
    /\ UNCHANGED <<bufferVars, workerVars, parserAlive, parserBuffers, parserWedgedBudget, uncorrelatableRequests, boundVars>>

\* OS process exits immediately on bad grammar; stdout already buffered in `fromParser` drains before Worker observes exit.
ParserCrashOnBadGrammar(w) ==
    /\ parserAlive[w]
    /\ toParser[w] # <<>>
    /\ Head(toParser[w]).t = "setup"
    /\ Head(toParser[w]).grammar \in CrashingGrammars
    /\ parserAlive' = [parserAlive EXCEPT ![w] = FALSE]
    /\ UNCHANGED <<bufferVars, workerVars, channelVars, parserGrammars, parserBuffers, parserWedgedBudget, uncorrelatableRequests, boundVars>>

ParserHandlePrepareLanguage(w) ==
    /\ parserAlive[w]
    /\ toParser[w] # <<>>
    /\ Head(toParser[w]).t = "prepare_language"
    /\ toParser' = [toParser EXCEPT ![w] = Tail(@)]
    /\ UNCHANGED <<bufferVars, workerVars, fromParser, parserVars, boundVars>>

ParserHandleParseNormal(w) ==
    /\ parserAlive[w]
    /\ toParser[w] # <<>>
    /\ Head(toParser[w]).t = "parse"
    /\ LET msg  == Head(toParser[w])
           id   == msg.bufId
           slot == parserBuffers[w][id]
           hasG == GrammarLoaded(parserGrammars[w], msg.cfg)
           dropLower == ~ParserAcceptsLowerVersion /\ slot.active /\ msg.ver < slot.lastVer
       IN /\ ~dropLower
          /\ hasG
          /\ AdmitsParse(msg, slot)
          /\ toParser' = [toParser EXCEPT ![w] = Tail(@)]
          /\ parserBuffers' = [parserBuffers EXCEPT ![w][id] =
                                  [active |-> TRUE, lang |-> msg.cfg, sourceSeq |-> msg.seq,
                                   hasTree |-> TRUE, ver |-> msg.ver, lastVer |-> msg.ver, hasInj |-> hasG]]
          /\ fromParser' = [fromParser EXCEPT ![w] = @ \o
                (IF EmitHighlightDetails
                 THEN <<[t |-> "highlight_names", bufId |-> id, originGen |-> msg.trueGen, originVer |-> msg.ver, originCfg |-> msg.cfg],
                        [t |-> "highlight_line_spans", bufId |-> id, ver |-> msg.ver, seq |-> msg.seq, originGen |-> msg.trueGen, originCfg |-> msg.cfg],
                        [t |-> "injection_ranges", bufId |-> id, originGen |-> msg.trueGen, originVer |-> msg.ver, originCfg |-> msg.cfg, hasInj |-> TRUE],
                        [t |-> "parse_complete", bufId |-> id, ver |-> msg.ver, seq |-> msg.seq, originGen |-> msg.trueGen,
                         kind |-> msg.kind, baseSeq |-> msg.baseSeq, previous |-> slot]>>
                 ELSE <<[t |-> "highlight_line_spans", bufId |-> id, ver |-> msg.ver, seq |-> msg.seq, originGen |-> msg.trueGen, originCfg |-> msg.cfg],
                        [t |-> "parse_complete", bufId |-> id, ver |-> msg.ver, seq |-> msg.seq, originGen |-> msg.trueGen,
                         kind |-> msg.kind, baseSeq |-> msg.baseSeq, previous |-> slot]>>)]
    /\ UNCHANGED <<bufferVars, workerVars, parserAlive, parserGrammars, parserWedgedBudget, uncorrelatableRequests, boundVars>>

\* Rust `state.rs` bug (`IgnoredStaleVersion`): silently drops lower-version `parse_buffer`/`edit_buffer` commands with zero emitted events.
ParserHandleParseIgnoredLowerVersion(w) ==
    /\ ~ParserAcceptsLowerVersion
    /\ parserAlive[w]
    /\ toParser[w] # <<>>
    /\ Head(toParser[w]).t = "parse"
    /\ LET msg  == Head(toParser[w])
           slot == parserBuffers[w][msg.bufId]
       IN /\ slot.active /\ msg.ver < slot.lastVer
          /\ toParser' = [toParser EXCEPT ![w] = Tail(@)]
    /\ UNCHANGED <<bufferVars, workerVars, fromParser, parserVars, boundVars>>

\* Activation (`~hasG`) or parsing fails without a usable tree; ideal Port omits `parse_complete` so the barrier forces full repair.
ParserParseUnavailable(w) ==
    /\ parserAlive[w]
    /\ toParser[w] # <<>>
    /\ Head(toParser[w]).t = "parse"
    /\ LET msg  == Head(toParser[w])
           id   == msg.bufId
           slot == parserBuffers[w][id]
           hasG == GrammarLoaded(parserGrammars[w], msg.cfg)
           dropLower == ~ParserAcceptsLowerVersion /\ slot.active /\ msg.ver < slot.lastVer
       IN /\ ~dropLower
          /\ AdmitsParse(msg, slot)
          /\ (~hasG \/ staleEdits < MaxStaleEdits)
          /\ toParser' = [toParser EXCEPT ![w] = Tail(@)]
          /\ parserBuffers' = [parserBuffers EXCEPT ![w][id] =
                                  [@ EXCEPT !.active = TRUE, !.lang = msg.cfg,
                                            !.hasTree = FALSE, !.lastVer = msg.ver, !.hasInj = FALSE]]
          /\ IF CompleteWithoutTree
             THEN fromParser' = [fromParser EXCEPT ![w] = @ \o <<
                      [t |-> "highlight_line_spans", bufId |-> id, ver |-> msg.ver, seq |-> msg.seq, originGen |-> msg.trueGen, originCfg |-> msg.cfg],
                      [t |-> "parse_complete", bufId |-> id, ver |-> msg.ver, seq |-> msg.seq, originGen |-> msg.trueGen,
                       kind |-> msg.kind, baseSeq |-> msg.baseSeq, previous |-> slot]>>]
             ELSE UNCHANGED fromParser
          /\ staleEdits' = IF hasG THEN staleEdits + 1 ELSE staleEdits
    /\ UNCHANGED <<bufferVars, workerVars, parserAlive, parserGrammars, parserWedgedBudget, uncorrelatableRequests,
                   regOps, edits, closeOps, reqCount, snipCount, crashes, budgetStops,
                   snapTimeouts, missingBinOps, manualRestarts, visChanges, forceParses>>

\* Budget exceeded either before highlights (`pre`) or in fold query after highlights (`fold`), leaving `hasTree = FALSE` and `sourceSeq = msg.seq`.
ParserHandleParseBudgetExceeded(w, stage) ==
    /\ parserAlive[w]
    /\ budgetStops < MaxBudgetStops
    /\ toParser[w] # <<>>
    /\ Head(toParser[w]).t = "parse"
    /\ LET msg  == Head(toParser[w])
           id   == msg.bufId
           slot == parserBuffers[w][id]
           hasG == GrammarLoaded(parserGrammars[w], msg.cfg)
       IN /\ hasG
          /\ ~(~ParserAcceptsLowerVersion /\ slot.active /\ msg.ver < slot.lastVer)
          /\ AdmitsParse(msg, slot)
          /\ toParser' = [toParser EXCEPT ![w] = Tail(@)]
          /\ parserBuffers' = [parserBuffers EXCEPT ![w][id] =
                                  [active |-> TRUE, lang |-> msg.cfg, sourceSeq |-> msg.seq,
                                   hasTree |-> FALSE, ver |-> slot.ver, lastVer |-> msg.ver, hasInj |-> FALSE]]
          /\ fromParser' = IF stage = "fold"
                           THEN [fromParser EXCEPT ![w] = @ \o <<
                                    [t |-> "highlight_names", bufId |-> id, originGen |-> msg.trueGen, originVer |-> msg.ver, originCfg |-> msg.cfg],
                                    [t |-> "highlight_line_spans", bufId |-> id, ver |-> msg.ver, seq |-> msg.seq, originGen |-> msg.trueGen, originCfg |-> msg.cfg],
                                    [t |-> "injection_ranges", bufId |-> id, originGen |-> msg.trueGen, originVer |-> msg.ver, originCfg |-> msg.cfg, hasInj |-> TRUE],
                                    [t |-> "budget_exceeded", subject |-> "parse", bufId |-> id, id |-> msg.ver]>>]
                           ELSE [fromParser EXCEPT ![w] = Append(@, [t |-> "budget_exceeded", subject |-> "parse", bufId |-> id, id |-> msg.ver])]
          /\ budgetStops' = budgetStops + 1
          /\ parserWedgedBudget' = [parserWedgedBudget EXCEPT ![w] = ~BudgetReleasesAndAnswers]
    /\ UNCHANGED <<bufferVars, workerVars, parserAlive, parserGrammars, uncorrelatableRequests,
                   regOps, edits, closeOps, reqCount, snipCount, crashes,
                   staleEdits, snapTimeouts, missingBinOps, manualRestarts, visChanges, forceParses>>

\* Deterministic when an incremental edit has no exact usable base; non-deterministic invalid byte range otherwise.
ParserStaleEdit(w) ==
    /\ parserAlive[w]
    /\ toParser[w] # <<>>
    /\ Head(toParser[w]).t = "parse"
    /\ Head(toParser[w]).kind = "edits"
    /\ LET msg   == Head(toParser[w])
           id    == msg.bufId
           slot  == parserBuffers[w][id]
           exact == ExactEditBase(msg, slot)
       IN /\ ~(~ParserAcceptsLowerVersion /\ slot.active /\ msg.ver < slot.lastVer)
          /\ (~exact \/ staleEdits < MaxStaleEdits)
          /\ toParser' = [toParser EXCEPT ![w] = Tail(@)]
          /\ parserBuffers' = [parserBuffers EXCEPT ![w][id] =
                                  [@ EXCEPT !.hasTree = FALSE, !.lastVer = msg.ver, !.hasInj = FALSE]]
          /\ fromParser' = [fromParser EXCEPT ![w] = Append(@, [t |-> "request_reparse", bufId |-> id])]
          /\ staleEdits' = IF exact THEN staleEdits + 1 ELSE staleEdits
    /\ UNCHANGED <<bufferVars, workerVars, parserAlive, parserGrammars, parserWedgedBudget, uncorrelatableRequests,
                   regOps, edits, closeOps, reqCount, snipCount, crashes, budgetStops,
                   snapTimeouts, missingBinOps, manualRestarts, visChanges, forceParses>>

ParserHandleCloseBuffer(w) ==
    /\ parserAlive[w]
    /\ toParser[w] # <<>>
    /\ Head(toParser[w]).t = "close_buffer"
    /\ LET id == Head(toParser[w]).bufId
       IN /\ toParser' = [toParser EXCEPT ![w] = Tail(@)]
          /\ parserBuffers' = [parserBuffers EXCEPT ![w][id] = EmptyParserBuf]
    /\ UNCHANGED <<bufferVars, workerVars, fromParser, parserAlive, parserGrammars, parserWedgedBudget, uncorrelatableRequests, boundVars>>

QueryResult(w, msg, status) ==
    LET slot == parserBuffers[w][msg.bufId]
    IN [t |-> "request_result", reqId |-> msg.reqId, reqSeq |-> msg.reqSeq, fence |-> msg.fence,
        outcome |-> status, treeSeq |-> slot.sourceSeq, treeVer |-> slot.ver, treeUsable |-> slot.hasTree]

ParserHandleRequest(w, frame) ==
    /\ parserAlive[w]
    /\ toParser[w] # <<>>
    /\ Head(toParser[w]).t = "request"
    /\ LET msg     == Head(toParser[w])
           slot    == parserBuffers[w][msg.bufId]
           missing == ~slot.active \/ ~slot.hasTree
           dropInd == missing /\ msg.kind = "indent" /\ ~IndentRepliesWhenMissing
       IN /\ toParser' = [toParser EXCEPT ![w] = Tail(@)]
          /\ IF dropInd
             THEN /\ UNCHANGED <<fromParser, uncorrelatableRequests>>
             ELSE IF frame = "malformed_without_id"
                  THEN /\ uncorrelatableRequests' = uncorrelatableRequests \cup {msg.reqId}
                       /\ UNCHANGED fromParser
                  ELSE /\ UNCHANGED uncorrelatableRequests
                       /\ IF frame # "valid" \/ missing
                          THEN fromParser' = [fromParser EXCEPT ![w] = Append(@, QueryResult(w, msg, "unavailable"))]
                          ELSE fromParser' = [fromParser EXCEPT ![w] = Append(@, QueryResult(w, msg, "available"))]
    /\ UNCHANGED <<bufferVars, workerVars, parserProcVars, boundVars>>

ParserHandleRequestBudgetExceeded(w) ==
    /\ parserAlive[w]
    /\ budgetStops < MaxBudgetStops
    /\ toParser[w] # <<>>
    /\ Head(toParser[w]).t = "request"
    /\ LET msg  == Head(toParser[w])
           slot == parserBuffers[w][msg.bufId]
       IN /\ slot.active /\ slot.hasTree
          /\ toParser' = [toParser EXCEPT ![w] = Tail(@)]
          /\ fromParser' = [fromParser EXCEPT ![w] = Append(@, [t |-> "budget_exceeded", subject |-> "request", bufId |-> msg.bufId, id |-> msg.reqId])]
          /\ budgetStops' = budgetStops + 1
    /\ UNCHANGED <<bufferVars, workerVars, parserVars,
                   regOps, edits, closeOps, reqCount, snipCount, crashes,
                   staleEdits, snapTimeouts, missingBinOps, manualRestarts, visChanges, forceParses>>

ParserHandleSnippetNormal(w) ==
    /\ parserAlive[w]
    /\ toParser[w] # <<>>
    /\ Head(toParser[w]).t = "snippet_parse"
    /\ LET msg == Head(toParser[w])
       IN /\ toParser' = [toParser EXCEPT ![w] = Tail(@)]
          /\ fromParser' = [fromParser EXCEPT ![w] = Append(@, [t |-> "snippet_result", snipId |-> msg.snipId])]
    /\ UNCHANGED <<bufferVars, workerVars, parserVars, boundVars>>

ParserHandleSnippetBudgetExceeded(w) ==
    /\ parserAlive[w]
    /\ budgetStops < MaxBudgetStops
    /\ toParser[w] # <<>>
    /\ Head(toParser[w]).t = "snippet_parse"
    /\ LET msg == Head(toParser[w])
       IN /\ toParser' = [toParser EXCEPT ![w] = Tail(@)]
          /\ fromParser' = [fromParser EXCEPT ![w] = Append(@, [t |-> "budget_exceeded", subject |-> "snippet", bufId |-> 0, id |-> msg.snipId])]
          /\ budgetStops' = budgetStops + 1
    /\ UNCHANGED <<bufferVars, workerVars, parserVars,
                   regOps, edits, closeOps, reqCount, snipCount, crashes,
                   staleEdits, snapTimeouts, missingBinOps, manualRestarts, visChanges, forceParses>>

ParserHandleBarrier(w) ==
    /\ parserAlive[w]
    /\ toParser[w] # <<>>
    /\ Head(toParser[w]).t = "barrier"
    /\ LET msg == Head(toParser[w])
       IN /\ toParser' = [toParser EXCEPT ![w] = Tail(@)]
          /\ IF parserWedgedBudget[w]
             THEN /\ parserWedgedBudget' = [parserWedgedBudget EXCEPT ![w] = FALSE]
                  /\ UNCHANGED fromParser
             ELSE /\ fromParser' = [fromParser EXCEPT ![w] = Append(@, [t |-> "barrier_resp", bid |-> msg.bid])]
                  /\ UNCHANGED parserWedgedBudget
    /\ UNCHANGED <<bufferVars, workerVars, parserAlive, parserGrammars, parserBuffers, uncorrelatableRequests, boundVars>>

-----------------------------------------------------------------------------
(* Worker receives responses from Port (`EventRouter` + `ParseSync`) *)

CorrelateUnversioned(r) ==
    IF r.phase = "parsing"
    THEN [ok |-> TRUE, gen |-> r.gen, ver |-> r.parseVer, seq |-> r.parseSeq]
    ELSE IF ~StrictUnversionedCorrelation
         THEN [ok |-> TRUE, gen |-> r.gen, ver |-> r.lastCompletedVer, seq |-> r.syncedSeq]
         ELSE [ok |-> FALSE, gen |-> 0, ver |-> 0, seq |-> 0]

CorrelateVersioned(r, evVer) ==
    IF r.phase = "parsing" /\ r.parseVer = evVer
    THEN [ok |-> TRUE, gen |-> r.gen, ver |-> evVer, seq |-> r.parseSeq]
    ELSE IF r.lastCompletedVer = evVer /\ evVer > 0
         THEN [ok |-> TRUE, gen |-> r.gen, ver |-> evVer, seq |-> r.syncedSeq]
         ELSE [ok |-> FALSE, gen |-> 0, ver |-> 0, seq |-> 0]

WorkerRecvFromPort(w) ==
    /\ portAlive[w]
    /\ fromParser[w] # <<>>
    /\ LET ev == Head(fromParser[w])
       IN /\ fromParser' = [fromParser EXCEPT ![w] = Tail(@)]
          /\ CASE ev.t \in {"highlight_names", "injection_ranges"} ->
               LET b        == ResolveBufId(reg[w], ev.bufId)
                   shareInj == ev.t = "injection_ranges" /\ ev.hasInj /\ InjLang \notin prepared[w]
                   fifoOk   == /\ inFlight[w] # <<>>
                               /\ Head(inFlight[w]).owner.kind = "parse"
                               /\ Head(inFlight[w]).owner.bufId = ev.bufId
               IN /\ IF b # 0
                     THEN LET r   == reg[w][b]
                              cor == IF AttributeUnversionedFromFifo
                                     THEN IF /\ fifoOk
                                             /\ Head(inFlight[w]).owner.buf = b
                                             /\ r.present
                                             /\ r.gen = Head(inFlight[w]).owner.gen
                                             /\ r.phase = "parsing"
                                             /\ r.parseVer = Head(inFlight[w]).owner.ver
                                             /\ r.parseSeq = Head(inFlight[w]).owner.seq
                                          THEN [ok |-> TRUE, gen |-> r.gen,
                                                ver |-> Head(inFlight[w]).owner.ver,
                                                seq |-> Head(inFlight[w]).owner.seq]
                                          ELSE [ok |-> FALSE, gen |-> 0, ver |-> 0, seq |-> 0]
                                     ELSE CorrelateUnversioned(r)
                          IN IF cor.ok
                             THEN toBuffer' = [toBuffer EXCEPT ![b] = Append(@, [t |-> "result", kind |-> ev.t,
                                                                               gen |-> cor.gen, ver |-> cor.ver,
                                                                               seq |-> cor.seq, originGen |-> ev.originGen,
                                                                               originVer |-> ev.originVer])]
                             ELSE IF ~CheckVersionAndGen
                                  THEN toBuffer' = [toBuffer EXCEPT ![b] = Append(@, [t |-> "result", kind |-> ev.t,
                                                                                    gen |-> r.gen, ver |-> r.lastCompletedVer,
                                                                                    seq |-> r.syncedSeq, originGen |-> ev.originGen,
                                                                                    originVer |-> ev.originVer])]
                                  ELSE UNCHANGED toBuffer
                     ELSE UNCHANGED toBuffer
                  /\ IF shareInj
                     THEN /\ prepared' = [w2 \in Workers |-> IF w2 = w \/ portAlive[w2] THEN prepared[w2] \cup {InjLang} ELSE prepared[w2]]
                          /\ toParser' = [w2 \in Workers |->
                                            IF w2 # w /\ portAlive[w2] /\ InjLang \notin prepared[w2]
                                            THEN toParser[w2] \o <<[t |-> "prepare_language", lang |-> InjLang],
                                                                   [t |-> "barrier", bid |-> nextBarrierId[w2]]>>
                                            ELSE toParser[w2]]
                          /\ inFlight' = [w2 \in Workers |->
                                            IF w2 # w /\ portAlive[w2] /\ InjLang \notin prepared[w2]
                                            THEN Append(inFlight[w2], [bid |-> nextBarrierId[w2], owner |-> [kind |-> "command"], reported |-> FALSE])
                                            ELSE inFlight[w2]]
                          /\ nextBarrierId' = [w2 \in Workers |->
                                                 IF w2 # w /\ portAlive[w2] /\ InjLang \notin prepared[w2]
                                                 THEN nextBarrierId[w2] + 1
                                                 ELSE nextBarrierId[w2]]
                     ELSE UNCHANGED <<prepared, toParser, inFlight, nextBarrierId>>
                  /\ UNCHANGED <<bufWorker, bufOpen, bufSeq, bufConfig, bufSyntax,
                                 portAlive, portRestartPending, portMissing, portEpoch, restartPendingWorkers,
                                 workerSetup, triedGrammars, nextBufId, nextGen, nextParseVer,
                                 reg, lastClosedReg, visible, schedActive, schedVisibleQueue,
                                 schedHiddenQueue, pendingReqs, reqOutcome, nextReqId, pendingSnips,
                                 parserVars, boundVars>>

             [] ev.t = "highlight_line_spans" ->
               LET b == ResolveBufId(reg[w], ev.bufId)
               IN /\ IF b # 0
                     THEN LET r   == reg[w][b]
                              cor == CorrelateVersioned(r, ev.ver)
                          IN IF cor.ok
                             THEN toBuffer' = [toBuffer EXCEPT ![b] = Append(@, [t |-> "result", kind |-> "line_spans",
                                                                               gen |-> cor.gen, ver |-> cor.ver,
                                                                               seq |-> cor.seq, originGen |-> ev.originGen,
                                                                               originVer |-> ev.ver])]
                             ELSE IF ~CheckVersionAndGen
                                  THEN toBuffer' = [toBuffer EXCEPT ![b] = Append(@, [t |-> "result", kind |-> "line_spans",
                                                                                    gen |-> r.gen, ver |-> ev.ver,
                                                                                    seq |-> ev.seq, originGen |-> ev.originGen,
                                                                                    originVer |-> ev.ver])]
                                  ELSE UNCHANGED toBuffer
                     ELSE UNCHANGED toBuffer
                  /\ UNCHANGED <<bufWorker, bufOpen, bufSeq, bufConfig, bufSyntax,
                                 workerVars, toParser, parserVars, boundVars>>

             [] ev.t = "parse_complete" ->
               LET b == ResolveBufId(reg[w], ev.bufId)
               IN /\ IF b # 0
                     THEN LET r        == reg[w][b]
                              curMatch == (r.phase = "parsing" /\ r.parseVer = ev.ver /\ r.parseSeq = ev.seq)
                          IN IF curMatch
                             THEN LET rDone == [r EXCEPT !.phase = "idle",
                                                         !.syncedSeq = r.parseSeq,
                                                         !.lastCompletedVer = ev.ver,
                                                         !.forceFull = FALSE,
                                                         !.abandons = 0]
                                      rMap1 == [reg[w] EXCEPT ![b] = rDone]
                                      rel   == ReleaseOnly(rMap1, schedVisibleQueue[w], schedHiddenQueue[w], schedActive[w], b)
                                      disp  == PumpOne(rel.reg, rel.vq, rel.hq, visible[w], rel.active, portAlive[w], b)
                                  IN /\ reg' = [reg EXCEPT ![w] = disp.reg]
                                     /\ schedVisibleQueue' = [schedVisibleQueue EXCEPT ![w] = disp.vq]
                                     /\ schedHiddenQueue' = [schedHiddenQueue EXCEPT ![w] = disp.hq]
                                     /\ schedActive' = [schedActive EXCEPT ![w] = disp.active]
                                     /\ toBuffer' = [toBuffer EXCEPT ![b] = Append(@, [t |-> "result", kind |-> "parse_complete",
                                                                                       gen |-> r.gen, ver |-> ev.ver,
                                                                                       seq |-> r.parseSeq, originGen |-> ev.originGen,
                                                                                       originVer |-> ev.ver])]
                             ELSE IF ~CheckVersionAndGen
                                  THEN /\ toBuffer' = [toBuffer EXCEPT ![b] = Append(@, [t |-> "result", kind |-> "parse_complete",
                                                                                    gen |-> r.gen, ver |-> ev.ver,
                                                                                    seq |-> ev.seq, originGen |-> ev.originGen,
                                                                                    originVer |-> ev.ver])]
                                       /\ UNCHANGED <<reg, schedVisibleQueue, schedHiddenQueue, schedActive>>
                                  ELSE UNCHANGED <<reg, schedVisibleQueue, schedHiddenQueue, schedActive, toBuffer>>
                     ELSE UNCHANGED <<reg, schedVisibleQueue, schedHiddenQueue, schedActive, toBuffer>>
                  /\ UNCHANGED <<bufWorker, bufOpen, bufSeq, bufConfig, bufSyntax,
                                 portAlive, portRestartPending, portMissing, portEpoch, restartPendingWorkers,
                                 workerSetup, triedGrammars, prepared, nextBufId, nextGen,
                                 nextParseVer, lastClosedReg, visible, inFlight, nextBarrierId,
                                 pendingReqs, reqOutcome, nextReqId, pendingSnips, toParser, parserVars, boundVars>>

             [] ev.t = "budget_exceeded" ->
               /\ IF ev.subject = "parse"
                     /\ inFlight[w] # <<>>
                     /\ Head(inFlight[w]).owner.kind = "parse"
                     /\ Head(inFlight[w]).owner.ver = ev.id
                  THEN LET b       == Head(inFlight[w]).owner.buf
                           g       == Head(inFlight[w]).owner.gen
                           r       == reg[w][b]
                           failSet == {rq \in pendingReqs : rq.buf = b}
                       IN /\ IF BudgetReleasesAndAnswers
                             THEN inFlight' = [inFlight EXCEPT ![w][1].reported = TRUE]
                             ELSE UNCHANGED inFlight
                          /\ IF r.present /\ r.gen = g /\ r.phase = "parsing" /\ r.parseVer = ev.id
                             THEN LET rHeld == TurnSyntaxOffReg(r)
                                      rMap1 == [reg[w] EXCEPT ![b] = rHeld]
                                  IN IF BudgetReleasesAndAnswers
                                     THEN LET rel == ReleaseAndDispatch(rMap1, schedVisibleQueue[w], schedHiddenQueue[w], schedActive[w], portAlive[w], b)
                                          IN /\ reg' = [reg EXCEPT ![w] = rel.reg]
                                             /\ schedVisibleQueue' = [schedVisibleQueue EXCEPT ![w] = rel.vq]
                                             /\ schedHiddenQueue' = [schedHiddenQueue EXCEPT ![w] = rel.hq]
                                             /\ schedActive' = [schedActive EXCEPT ![w] = rel.active]
                                             /\ pendingReqs' = pendingReqs \ failSet
                                             /\ reqOutcome' = SettleSet(reqOutcome, failSet, "rejected")
                                             /\ toBuffer' = [toBuffer EXCEPT ![b] = Append(@, [t |-> "unavailable", gen |-> g])]
                                     ELSE /\ reg' = [reg EXCEPT ![w] = rMap1]
                                          /\ toBuffer' = [toBuffer EXCEPT ![b] = Append(@, [t |-> "unavailable", gen |-> g])]
                                          /\ UNCHANGED <<schedVisibleQueue, schedHiddenQueue, schedActive, pendingReqs, reqOutcome>>
                             ELSE UNCHANGED <<reg, schedVisibleQueue, schedHiddenQueue, schedActive, pendingReqs, reqOutcome, toBuffer>>
                          /\ UNCHANGED pendingSnips
                  ELSE IF ev.subject = "request"
                          /\ inFlight[w] # <<>>
                          /\ Head(inFlight[w]).owner.kind = "request"
                          /\ Head(inFlight[w]).owner.reqId = ev.id
                       THEN LET failSet == {rq \in pendingReqs : rq.rid = ev.id}
                            IN /\ inFlight' = [inFlight EXCEPT ![w][1].reported = TRUE]
                               /\ pendingReqs' = pendingReqs \ failSet
                               /\ reqOutcome' = SettleSet(reqOutcome, failSet, "rejected")
                               /\ UNCHANGED <<reg, schedVisibleQueue, schedHiddenQueue, schedActive, toBuffer, pendingSnips>>
                       ELSE IF ev.subject = "snippet"
                               /\ inFlight[w] # <<>>
                               /\ Head(inFlight[w]).owner.kind = "snippet"
                               /\ Head(inFlight[w]).owner.snipId = ev.id
                            THEN /\ inFlight' = [inFlight EXCEPT ![w][1].reported = TRUE]
                                 /\ pendingSnips' = [pendingSnips EXCEPT ![w] = @ \ {ev.id}]
                                 /\ UNCHANGED <<reg, schedVisibleQueue, schedHiddenQueue, schedActive, pendingReqs, reqOutcome, toBuffer>>
                            ELSE UNCHANGED <<inFlight, reg, schedVisibleQueue, schedHiddenQueue, schedActive, pendingReqs, reqOutcome, toBuffer, pendingSnips>>
               /\ UNCHANGED <<bufWorker, bufOpen, bufSeq, bufConfig, bufSyntax,
                              portAlive, portRestartPending, portMissing, portEpoch, restartPendingWorkers,
                              workerSetup, triedGrammars, prepared, nextBufId, nextGen,
                              nextParseVer, lastClosedReg, visible, nextBarrierId,
                              nextReqId, toParser, parserVars, boundVars>>

             [] ev.t = "request_reparse" ->
               LET b == ResolveBufId(reg[w], ev.bufId)
               IN /\ IF b # 0
                     THEN LET r1    == RestartReg(reg[w][b])
                              rMap1 == [reg[w] EXCEPT ![b] = r1]
                              rel   == ReleaseOnly(rMap1, schedVisibleQueue[w], schedHiddenQueue[w], schedActive[w], b)
                              disp  == PumpOne(rel.reg, rel.vq, rel.hq, visible[w], rel.active, portAlive[w], b)
                          IN /\ reg' = [reg EXCEPT ![w] = disp.reg]
                             /\ schedVisibleQueue' = [schedVisibleQueue EXCEPT ![w] = disp.vq]
                             /\ schedHiddenQueue' = [schedHiddenQueue EXCEPT ![w] = disp.hq]
                             /\ schedActive' = [schedActive EXCEPT ![w] = disp.active]
                     ELSE UNCHANGED <<reg, schedVisibleQueue, schedHiddenQueue, schedActive>>
                  /\ UNCHANGED <<bufferVars, portAlive, portRestartPending, portMissing, portEpoch, restartPendingWorkers,
                                 workerSetup, triedGrammars, prepared, nextBufId, nextGen,
                                 nextParseVer, lastClosedReg, visible, inFlight, nextBarrierId,
                                 pendingReqs, reqOutcome, nextReqId, pendingSnips, toParser, parserVars, boundVars>>

             [] ev.t = "request_result" ->
               LET fifoMatch == /\ inFlight[w] # <<>>
                                /\ Head(inFlight[w]).owner.kind = "request"
                                /\ Head(inFlight[w]).owner.reqId = ev.reqId
                                /\ Head(inFlight[w]).owner.fence = ev.fence
               IN /\ IF ~fifoMatch
                     THEN UNCHANGED <<pendingReqs, reqOutcome>>
                     ELSE IF ~\E rq \in pendingReqs : rq.state = "in_flight" /\ rq.rid = ev.reqId
                          THEN UNCHANGED <<pendingReqs, reqOutcome>>
                          ELSE LET rq == CHOOSE rq \in pendingReqs : rq.state = "in_flight" /\ rq.rid = ev.reqId
                                   r  == reg[w][rq.buf]
                                   currentTreeOk == /\ r.present
                                                    /\ r.id = ev.fence.bufId
                                                    /\ r.gen = ev.fence.gen
                                                    /\ ~r.forceFull
                                                    /\ r.lastCompletedVer = ev.fence.ver
                                                    /\ r.syncedSeq = ev.fence.seq
                                                    /\ r.dirtySeq <= ev.fence.seq
                                   liveSeqOk  == bufOpen[rq.buf] /\ bufSeq[rq.buf] = rq.reqSeq
                                   acceptedOk == IF LiveSequenceCheckOnAccept
                                                 THEN ev.outcome = "available" /\ currentTreeOk /\ liveSeqOk
                                                 ELSE ev.outcome = "available" /\ rq.fence = ev.fence
                                   nextStatus == IF ev.outcome = "unavailable" THEN "rejected"
                                                 ELSE IF acceptedOk THEN "accepted"
                                                 ELSE "rejected"
                                   exactOk    == /\ ev.outcome = "available"
                                                 /\ ev.treeUsable
                                                 /\ currentTreeOk
                                                 /\ liveSeqOk
                                                 /\ fifoMatch
                                                 /\ rq.reqSeq = ev.treeSeq
                                                 /\ ev.fence.seq = ev.treeSeq
                                                 /\ ev.fence.ver = ev.treeVer
                                   outcomeRec == IF nextStatus = "accepted"
                                                 THEN [status |-> "accepted", buf |-> rq.buf, validAccept |-> exactOk]
                                                 ELSE [status |-> nextStatus, buf |-> rq.buf, validAccept |-> TRUE]
                               IN /\ pendingReqs' = pendingReqs \ {rq}
                                  /\ reqOutcome' = [reqOutcome EXCEPT ![rq.rid] = outcomeRec]
                  /\ UNCHANGED <<bufferVars, portAlive, portRestartPending, portMissing, portEpoch, restartPendingWorkers,
                                 workerSetup, triedGrammars, prepared, nextBufId, nextGen,
                                 nextParseVer, reg, lastClosedReg, visible, schedActive,
                                 schedVisibleQueue, schedHiddenQueue, inFlight, nextBarrierId,
                                 nextReqId, pendingSnips, toParser, parserVars, boundVars>>

             [] ev.t = "snippet_result" ->
               /\ pendingSnips' = [pendingSnips EXCEPT ![w] = @ \ {ev.snipId}]
               /\ UNCHANGED <<bufferVars, portAlive, portRestartPending, portMissing, portEpoch, restartPendingWorkers,
                              workerSetup, triedGrammars, prepared, nextBufId, nextGen,
                              nextParseVer, reg, lastClosedReg, visible, schedActive,
                              schedVisibleQueue, schedHiddenQueue, inFlight, nextBarrierId,
                              pendingReqs, reqOutcome, nextReqId, toParser, parserVars, boundVars>>

             [] ev.t = "grammar_loaded" ->
               /\ UNCHANGED <<bufferVars, workerVars, toParser, parserVars, boundVars>>

             [] ev.t = "barrier_resp" ->
               /\ IF inFlight[w] # <<>> /\ Head(inFlight[w]).bid = ev.bid
                  THEN LET hd   == Head(inFlight[w])
                           rest == Tail(inFlight[w])
                       IN /\ inFlight' = [inFlight EXCEPT ![w] = rest]
                          /\ IF hd.owner.kind = "parse" /\ ~hd.reported
                             THEN LET b == hd.owner.buf
                                      g == hd.owner.gen
                                      v == hd.owner.ver
                                      r == reg[w][b]
                                  IN IF r.present /\ r.gen = g /\ r.phase = "parsing" /\ r.parseVer = v
                                     THEN LET ab == r.abandons + 1
                                              r1 == [RestartReg(r) EXCEPT !.abandons = ab]
                                          IN IF ab >= 2
                                             THEN LET rOff    == [r1 EXCEPT !.phase = "syntax_off"]
                                                      rMap1   == [reg[w] EXCEPT ![b] = rOff]
                                                      rel     == ReleaseAndDispatch(rMap1, schedVisibleQueue[w], schedHiddenQueue[w], schedActive[w], portAlive[w], b)
                                                      failSet == {rq \in pendingReqs : rq.buf = b}
                                                  IN /\ reg' = [reg EXCEPT ![w] = rel.reg]
                                                     /\ schedVisibleQueue' = [schedVisibleQueue EXCEPT ![w] = rel.vq]
                                                     /\ schedHiddenQueue' = [schedHiddenQueue EXCEPT ![w] = rel.hq]
                                                     /\ schedActive' = [schedActive EXCEPT ![w] = rel.active]
                                                     /\ pendingReqs' = pendingReqs \ failSet
                                                     /\ reqOutcome' = SettleSet(reqOutcome, failSet, "rejected")
                                                     /\ toBuffer' = [toBuffer EXCEPT ![b] = Append(@, [t |-> "unavailable", gen |-> g])]
                                             ELSE LET rMap1 == [reg[w] EXCEPT ![b] = r1]
                                                      rel   == ReleaseOnly(rMap1, schedVisibleQueue[w], schedHiddenQueue[w], schedActive[w], b)
                                                      disp  == PumpOne(rel.reg, rel.vq, rel.hq, visible[w], rel.active, portAlive[w], b)
                                                  IN /\ reg' = [reg EXCEPT ![w] = disp.reg]
                                                     /\ schedVisibleQueue' = [schedVisibleQueue EXCEPT ![w] = disp.vq]
                                                     /\ schedHiddenQueue' = [schedHiddenQueue EXCEPT ![w] = disp.hq]
                                                     /\ schedActive' = [schedActive EXCEPT ![w] = disp.active]
                                                     /\ UNCHANGED <<pendingReqs, reqOutcome, toBuffer>>
                                     ELSE UNCHANGED <<reg, schedVisibleQueue, schedHiddenQueue, schedActive, pendingReqs, reqOutcome, toBuffer>>
                             ELSE UNCHANGED <<reg, schedVisibleQueue, schedHiddenQueue, schedActive, pendingReqs, reqOutcome, toBuffer>>
                  ELSE UNCHANGED <<inFlight, reg, schedVisibleQueue, schedHiddenQueue, schedActive, pendingReqs, reqOutcome, toBuffer>>
               /\ UNCHANGED <<bufWorker, bufOpen, bufSeq, bufConfig, bufSyntax,
                              portAlive, portRestartPending, portMissing, portEpoch, restartPendingWorkers,
                              workerSetup, triedGrammars, prepared, nextBufId, nextGen,
                              nextParseVer, lastClosedReg, visible, nextBarrierId,
                              nextReqId, pendingSnips, toParser, parserVars, boundVars>>

-----------------------------------------------------------------------------
(* Random parser crash, Port exit containment, Stall watchdog, and Restarts *)

ParserRandomCrash(w) ==
    /\ parserAlive[w]
    /\ crashes < MaxCrashes
    /\ crashes' = crashes + 1
    /\ parserAlive' = [parserAlive EXCEPT ![w] = FALSE]
    /\ UNCHANGED <<bufferVars, workerVars, channelVars, parserGrammars, parserBuffers, parserWedgedBudget, uncorrelatableRequests,
                   regOps, edits, closeOps, reqCount, snipCount, budgetStops,
                   staleEdits, snapTimeouts, missingBinOps, manualRestarts, visChanges, forceParses>>

WorkerContainFailure(w) ==
    /\ portAlive' = [portAlive EXCEPT ![w] = FALSE]
    /\ portRestartPending' = [portRestartPending EXCEPT ![w] = TRUE]
    /\ toParser' = [toParser EXCEPT ![w] = <<>>]
    /\ fromParser' = [fromParser EXCEPT ![w] = <<>>]
    /\ parserAlive' = [parserAlive EXCEPT ![w] = FALSE]
    /\ parserBuffers' = [parserBuffers EXCEPT ![w] = EmptyParserBufMap]
    /\ parserGrammars' = [parserGrammars EXCEPT ![w] = {}]
    /\ parserWedgedBudget' = [parserWedgedBudget EXCEPT ![w] = FALSE]
    /\ prepared' = [prepared EXCEPT ![w] = {}]
    /\ schedActive' = [schedActive EXCEPT ![w] = 0]
    /\ schedVisibleQueue' = [schedVisibleQueue EXCEPT ![w] = <<>>]
    /\ schedHiddenQueue' = [schedHiddenQueue EXCEPT ![w] = <<>>]
    /\ LET failSet == {rq \in pendingReqs : rq.worker = w}
       IN /\ pendingReqs' = pendingReqs \ failSet
          /\ reqOutcome' = SettleSet(reqOutcome, failSet, "rejected")
    /\ pendingSnips' = [pendingSnips EXCEPT ![w] = {}]
    /\ inFlight' = [inFlight EXCEPT ![w] = <<>>]
    /\ nextBarrierId' = [nextBarrierId EXCEPT ![w] = 1]
    /\ IF inFlight[w] = <<>>
       THEN UNCHANGED <<workerSetup, reg>>
       ELSE LET hd == Head(inFlight[w])
            IN IF hd.reported
               THEN UNCHANGED <<workerSetup, reg>>
               ELSE IF hd.owner.kind \in {"setup", "mirror", "replay"}
                    THEN /\ workerSetup' = [workerSetup EXCEPT ![w] = @ \ {hd.owner.grammar}]
                         /\ UNCHANGED reg
                    ELSE IF hd.owner.kind = "parse"
                         THEN LET b == hd.owner.buf
                                  g == hd.owner.gen
                                  v == hd.owner.ver
                                  r == reg[w][b]
                                  match == IF HoldRequiresParsingPhase
                                           THEN r.present /\ r.gen = g /\ r.phase = "parsing" /\ r.parseVer = v
                                           ELSE r.present /\ r.gen = g
                              IN /\ IF match
                                    THEN reg' = [reg EXCEPT ![w][b] = TurnSyntaxOffReg(r)]
                                    ELSE UNCHANGED reg
                                 /\ UNCHANGED workerSetup
                         ELSE UNCHANGED <<workerSetup, reg>>

WorkerPortExit(w) ==
    /\ portAlive[w]
    /\ ~parserAlive[w]
    /\ fromParser[w] = <<>>
    /\ WorkerContainFailure(w)
    /\ UNCHANGED <<bufferVars, portMissing, portEpoch, restartPendingWorkers, triedGrammars, nextBufId, nextGen,
                   nextParseVer, lastClosedReg, visible, nextReqId, uncorrelatableRequests, boundVars>>

WorkerStallTimeout(w) ==
    /\ portAlive[w]
    /\ inFlight[w] # <<>>
    /\ crashes < MaxCrashes
    /\ crashes' = crashes + 1
    /\ WorkerContainFailure(w)
    /\ UNCHANGED <<bufferVars, portMissing, portEpoch, restartPendingWorkers, triedGrammars, nextBufId, nextGen,
                   nextParseVer, lastClosedReg, visible, nextReqId, uncorrelatableRequests,
                   regOps, edits, closeOps, reqCount, snipCount, budgetStops,
                   staleEdits, snapTimeouts, missingBinOps, manualRestarts, visChanges, forceParses>>

SeqSmall(S) ==
    IF S = {} THEN <<>>
    ELSE LET m1 == CHOOSE b \in S : \A x \in S : b <= x
             S2 == S \ {m1}
         IN IF S2 = {} THEN <<m1>>
            ELSE LET m2 == CHOOSE b \in S2 : \A x \in S2 : b <= x
                     S3 == S2 \ {m2}
                 IN IF S3 = {} THEN <<m1, m2>>
                    ELSE <<m1, m2>> \o SortedSeq(S3)

ReplayFrames(gSeq) ==
    IF gSeq = <<>> THEN <<>>
    ELSE IF Len(gSeq) = 1 THEN <<[t |-> "setup", grammar |-> gSeq[1]], [t |-> "barrier", bid |-> 1]>>
    ELSE IF Len(gSeq) = 2 THEN <<[t |-> "setup", grammar |-> gSeq[1]], [t |-> "barrier", bid |-> 1],
                                 [t |-> "setup", grammar |-> gSeq[2]], [t |-> "barrier", bid |-> 2]>>
    ELSE BuildReplay(gSeq, 1, <<>>).frames

ReplayUnits(gSeq) ==
    IF gSeq = <<>> THEN <<>>
    ELSE IF Len(gSeq) = 1 THEN <<[bid |-> 1, owner |-> [kind |-> "replay", grammar |-> gSeq[1]], reported |-> FALSE]>>
    ELSE IF Len(gSeq) = 2 THEN <<[bid |-> 1, owner |-> [kind |-> "replay", grammar |-> gSeq[1]], reported |-> FALSE],
                                [bid |-> 2, owner |-> [kind |-> "replay", grammar |-> gSeq[2]], reported |-> FALSE]>>
    ELSE BuildReplay(gSeq, 1, <<>>).units

FinishRestartFor(w, rBaseMap) ==
    LET gSeq == ReplayGrammarSeq(workerSetup[w])
        rFrames == ReplayFrames(gSeq)
        rUnits == ReplayUnits(gSeq)
        nextB0 == Len(gSeq) + 1
        rReset   == [b \in Buffers |->
                        IF rBaseMap[b].present
                        THEN IF ~RestartFiltersDisabled /\ rBaseMap[b].phase = "syntax_off"
                             THEN [RestartReg(rBaseMap[b]) EXCEPT !.phase = "idle"]
                             ELSE RestartReg(rBaseMap[b])
                        ELSE rBaseMap[b]]
        visBs == {b \in Buffers : Pumpable(rReset[b]) /\ b \in visible[w]}
        hidBs == {b \in Buffers : Pumpable(rReset[b]) /\ b \notin visible[w]}
        pickB == IF visBs # {} THEN CHOOSE b \in visBs : \A x \in visBs : b <= x
                 ELSE IF hidBs # {} THEN CHOOSE b \in hidBs : \A x \in hidBs : b <= x
                 ELSE 0
        vq == SeqSmall(visBs \ {pickB})
        hq == SeqSmall(hidBs \ {pickB})
        regNext == IF pickB = 0 THEN rReset ELSE [rReset EXCEPT ![pickB].phase = "awaiting_snapshot"]
        closedReplay == IF RestartFiltersClosed
                        THEN [frames |-> <<>>, units |-> <<>>, nextBid |-> nextB0]
                        ELSE BuildClosedReplay(SortedSeq({b \in Buffers : bufWorker[b] = w /\ ~rBaseMap[b].present /\ lastClosedReg[w][b].present}), lastClosedReg[w], bufSeq, nextB0, <<>>)
    IN [toParser      |-> rFrames \o closedReplay.frames,
        inFlight      |-> rUnits \o closedReplay.units,
        nextBarrierId |-> closedReplay.nextBid,
        reg           |-> regNext,
        schedVisQ     |-> vq,
        schedHidQ     |-> hq,
        schedActive   |-> pickB,
        deliveries    |-> [b \in Buffers |->
                             IF bufWorker[b] = w /\ rReset[b].present
                             THEN LET afterR == Append(toBuffer[b], [t |-> "parser_restarted"])
                                  IN IF rReset[b].phase = "syntax_off"
                                     THEN Append(afterR, [t |-> "unavailable", gen |-> rReset[b].gen])
                                     ELSE afterR
                             ELSE toBuffer[b]]]

WorkerScheduledRestartSuccess(w) ==
    /\ ~portAlive[w]
    /\ portRestartPending[w]
    /\ ~portMissing[w]
    /\ portAlive' = [portAlive EXCEPT ![w] = TRUE]
    /\ portRestartPending' = [portRestartPending EXCEPT ![w] = FALSE]
    /\ portMissing' = [portMissing EXCEPT ![w] = FALSE]
    /\ portEpoch' = [portEpoch EXCEPT ![w] = @ + 1]
    /\ prepared' = [prepared EXCEPT ![w] = {}]
    /\ nextParseVer' = [nextParseVer EXCEPT ![w] = 0]
    /\ fromParser' = [fromParser EXCEPT ![w] = <<>>]
    /\ parserAlive' = [parserAlive EXCEPT ![w] = TRUE]
    /\ parserBuffers' = [parserBuffers EXCEPT ![w] = EmptyParserBufMap]
    /\ parserGrammars' = [parserGrammars EXCEPT ![w] = {}]
    /\ parserWedgedBudget' = [parserWedgedBudget EXCEPT ![w] = FALSE]
    /\ LET res == FinishRestartFor(w, reg[w])
       IN /\ toParser' = [toParser EXCEPT ![w] = res.toParser]
          /\ inFlight' = [inFlight EXCEPT ![w] = res.inFlight]
          /\ nextBarrierId' = [nextBarrierId EXCEPT ![w] = res.nextBarrierId]
          /\ reg' = [reg EXCEPT ![w] = res.reg]
          /\ schedVisibleQueue' = [schedVisibleQueue EXCEPT ![w] = res.schedVisQ]
          /\ schedHiddenQueue' = [schedHiddenQueue EXCEPT ![w] = res.schedHidQ]
          /\ schedActive' = [schedActive EXCEPT ![w] = res.schedActive]
          /\ toBuffer' = res.deliveries
    /\ UNCHANGED <<bufWorker, bufOpen, bufSeq, bufConfig, bufSyntax, restartPendingWorkers,
                   workerSetup, triedGrammars, nextBufId, nextGen, lastClosedReg,
                   visible, pendingReqs, reqOutcome, nextReqId, pendingSnips, uncorrelatableRequests, boundVars>>

WorkerScheduledRestartMissingBinary(w) ==
    /\ ~portAlive[w]
    /\ portRestartPending[w]
    /\ ~portMissing[w]
    /\ missingBinOps < MaxMissingBinaries
    /\ portMissing' = [portMissing EXCEPT ![w] = TRUE]
    /\ portRestartPending' = [portRestartPending EXCEPT ![w] = FALSE]
    /\ missingBinOps' = missingBinOps + 1
    /\ UNCHANGED <<bufferVars, portAlive, portEpoch, restartPendingWorkers, workerSetup, triedGrammars, prepared,
                   nextBufId, nextGen, nextParseVer, reg, lastClosedReg, visible,
                   schedActive, schedVisibleQueue, schedHiddenQueue, inFlight, nextBarrierId,
                   pendingReqs, reqOutcome, nextReqId, pendingSnips, channelVars, parserVars,
                   regOps, edits, closeOps, reqCount, snipCount, crashes, budgetStops,
                   staleEdits, snapTimeouts, manualRestarts, visChanges, forceParses>>

\* `Manager.restart/1`: fans `:restart` calls out across every worker concurrently (`call_all/3`). Works on healthy pools as well as dead/disabled ones.
BeginManualRestart ==
    /\ manualRestarts < MaxManualRestarts
    /\ restartPendingWorkers = {}
    /\ manualRestarts' = manualRestarts + 1
    /\ restartPendingWorkers' = Workers
    /\ UNCHANGED <<bufferVars, portAlive, portRestartPending, portMissing, portEpoch,
                   workerSetup, triedGrammars, prepared, nextBufId, nextGen, nextParseVer,
                   reg, lastClosedReg, visible, schedActive, schedVisibleQueue, schedHiddenQueue,
                   inFlight, nextBarrierId, pendingReqs, reqOutcome, nextReqId, pendingSnips,
                   channelVars, parserVars,
                   regOps, edits, closeOps, reqCount, snipCount, crashes, budgetStops,
                   staleEdits, snapTimeouts, missingBinOps, visChanges, forceParses>>

\* Each worker handles its `:restart` call independently (`Worker.handle_manual_restart/1`), turning `:syntax_off` back on and retrying Port spawn without disturbing sibling workers.
WorkerHandleManualRestart(w, succeed) ==
    /\ w \in restartPendingWorkers
    /\ (succeed \/ missingBinOps < MaxMissingBinaries)
    /\ restartPendingWorkers' = restartPendingWorkers \ {w}
    /\ missingBinOps' = IF succeed THEN missingBinOps ELSE missingBinOps + 1
    /\ portMissing' = [portMissing EXCEPT ![w] = ~succeed]
    /\ portRestartPending' = [portRestartPending EXCEPT ![w] = FALSE]
    /\ portAlive' = [portAlive EXCEPT ![w] = succeed]
    /\ portEpoch' = [portEpoch EXCEPT ![w] = @ + 1]
    /\ prepared' = [prepared EXCEPT ![w] = {}]
    /\ nextParseVer' = [nextParseVer EXCEPT ![w] = 0]
    /\ fromParser' = [fromParser EXCEPT ![w] = <<>>]
    /\ parserAlive' = [parserAlive EXCEPT ![w] = succeed]
    /\ parserBuffers' = [parserBuffers EXCEPT ![w] = EmptyParserBufMap]
    /\ parserGrammars' = [parserGrammars EXCEPT ![w] = {}]
    /\ parserWedgedBudget' = [parserWedgedBudget EXCEPT ![w] = FALSE]
    /\ pendingSnips' = [pendingSnips EXCEPT ![w] = {}]
    /\ LET failSet  == {rq \in pendingReqs : rq.worker = w}
           turnedOn == [b \in Buffers |-> TurnSyntaxOnReg(reg[w][b])]
       IN /\ pendingReqs' = pendingReqs \ failSet
          /\ reqOutcome' = SettleSet(reqOutcome, failSet, "rejected")
          /\ IF succeed
             THEN LET res == FinishRestartFor(w, turnedOn)
                  IN /\ toParser' = [toParser EXCEPT ![w] = res.toParser]
                     /\ inFlight' = [inFlight EXCEPT ![w] = res.inFlight]
                     /\ nextBarrierId' = [nextBarrierId EXCEPT ![w] = res.nextBarrierId]
                     /\ reg' = [reg EXCEPT ![w] = res.reg]
                     /\ schedVisibleQueue' = [schedVisibleQueue EXCEPT ![w] = res.schedVisQ]
                     /\ schedHiddenQueue' = [schedHiddenQueue EXCEPT ![w] = res.schedHidQ]
                     /\ schedActive' = [schedActive EXCEPT ![w] = res.schedActive]
                     /\ toBuffer' = res.deliveries
             ELSE /\ toParser' = [toParser EXCEPT ![w] = <<>>]
                  /\ inFlight' = [inFlight EXCEPT ![w] = <<>>]
                  /\ nextBarrierId' = [nextBarrierId EXCEPT ![w] = 1]
                  /\ reg' = [reg EXCEPT ![w] = turnedOn]
                  /\ schedVisibleQueue' = [schedVisibleQueue EXCEPT ![w] = <<>>]
                  /\ schedHiddenQueue' = [schedHiddenQueue EXCEPT ![w] = <<>>]
                  /\ schedActive' = [schedActive EXCEPT ![w] = 0]
                  /\ UNCHANGED toBuffer
    /\ UNCHANGED <<bufWorker, bufOpen, bufSeq, bufConfig, bufSyntax,
                   workerSetup, triedGrammars, nextBufId, nextGen, lastClosedReg,
                   visible, nextReqId, uncorrelatableRequests,
                   regOps, edits, closeOps, reqCount, snipCount, crashes, budgetStops,
                   staleEdits, snapTimeouts, manualRestarts, visChanges, forceParses>>

-----------------------------------------------------------------------------
(* Buffer process consumes syntax deliveries from `toBuffer[b]` *)

BufferRecvSyntax(b) ==
    /\ toBuffer[b] # <<>>
    /\ LET d == Head(toBuffer[b])
       IN /\ toBuffer' = [toBuffer EXCEPT ![b] = Tail(@)]
          /\ IF ~bufOpen[b] /\ d.t # "unregistered"
             THEN UNCHANGED bufSyntax
             ELSE CASE d.t = "registered" ->
                    bufSyntax' = [bufSyntax EXCEPT ![b] = [EmptySyntax EXCEPT !.gen = d.gen]]

                  [] d.t = "unregistered" ->
                    bufSyntax' = [bufSyntax EXCEPT ![b] = EmptySyntax]

                  [] d.t = "parser_restarted" ->
                    bufSyntax' = [bufSyntax EXCEPT ![b] =
                                    IF @.gen > 0
                                    THEN [@ EXCEPT !.ver = 0, !.hasInject = FALSE, !.injectVer = 0, !.injectOriginVer = 0, !.injectGen = 0, !.settled = FALSE]
                                    ELSE @]

                  [] d.t = "unavailable" ->
                    IF bufSyntax[b].gen = d.gen
                    THEN bufSyntax' = [bufSyntax EXCEPT ![b] =
                                         [@ EXCEPT !.status = "unavailable",
                                                   !.hasInject = FALSE,
                                                   !.injectVer = 0,
                                                   !.injectOriginVer = 0,
                                                   !.injectGen = 0,
                                                   !.settled = TRUE]]
                    ELSE UNCHANGED bufSyntax

                  [] d.t = "result" ->
                    LET cur       == bufSyntax[b]
                        verOk     == IF StrictUnversionedCorrelation
                                     THEN d.ver > 0 /\ d.ver >= cur.ver
                                     ELSE d.ver >= cur.ver
                        baseValid == /\ d.gen = cur.gen
                                     /\ d.seq <= bufSeq[b]
                                     /\ d.seq >= cur.seq
                                     /\ verOk
                        holdsRecs == /\ cur.status = "valid"
                                     /\ cur.seq = d.seq
                                     /\ cur.ver = d.ver
                                     /\ ~cur.settled
                        acceptIt  == IF ~CheckVersionAndGen
                                     THEN TRUE
                                     ELSE IF d.kind = "injection_ranges"
                                          THEN baseValid /\ holdsRecs
                                          ELSE baseValid
                    IN IF ~acceptIt
                       THEN UNCHANGED bufSyntax
                       ELSE CASE d.kind = "highlight_names" ->
                              bufSyntax' = [bufSyntax EXCEPT ![b] =
                                              [@ EXCEPT !.ver = d.ver,
                                                        !.hasNames = TRUE,
                                                        !.namesVer = d.ver,
                                                        !.namesOriginVer = d.originVer,
                                                        !.namesGen = d.originGen]]

                            [] d.kind = "line_spans" ->
                              bufSyntax' = [bufSyntax EXCEPT ![b] =
                                              [@ EXCEPT !.status = "valid",
                                                        !.ver = d.ver,
                                                        !.seq = d.seq,
                                                        !.linesVer = d.ver,
                                                        !.linesOriginVer = d.originVer,
                                                        !.linesGen = d.originGen,
                                                        !.settled = FALSE]]

                            [] d.kind = "injection_ranges" ->
                              bufSyntax' = [bufSyntax EXCEPT ![b] =
                                              [@ EXCEPT !.hasInject = TRUE,
                                                        !.injectVer = d.ver,
                                                        !.injectOriginVer = d.originVer,
                                                        !.injectGen = d.originGen]]

                            [] d.kind = "parse_complete" ->
                              bufSyntax' = [bufSyntax EXCEPT ![b] =
                                              [@ EXCEPT !.ver = d.ver,
                                                        !.hasInject = IF cur.status = "valid" /\ cur.seq = d.seq /\ cur.hasInject /\ cur.injectVer # d.ver THEN FALSE ELSE cur.hasInject,
                                                        !.injectVer = IF cur.status = "valid" /\ cur.seq = d.seq /\ cur.hasInject /\ cur.injectVer # d.ver THEN 0 ELSE cur.injectVer,
                                                        !.injectOriginVer = IF cur.status = "valid" /\ cur.seq = d.seq /\ cur.hasInject /\ cur.injectVer # d.ver THEN 0 ELSE cur.injectOriginVer,
                                                        !.injectGen = IF cur.status = "valid" /\ cur.seq = d.seq /\ cur.hasInject /\ cur.injectVer # d.ver THEN 0 ELSE cur.injectGen,
                                                        !.settled = TRUE]]
    /\ UNCHANGED <<bufWorker, bufOpen, bufSeq, bufConfig, workerVars, channelVars, parserVars, boundVars>>

-----------------------------------------------------------------------------
(* Next-state relation and fairness *)

ProtocolStep ==
    \/ \E b \in Buffers : BufferSnapshotReplyOk(b)
    \/ \E b \in Buffers : BufferRequestFenceReply(b)
    \/ \E b \in Buffers : FlushReadyRequests(b)
    \/ WorkerTimeoutRequest
    \/ \E b \in Buffers : BufferRecvSyntax(b)
    \/ \E w \in Workers : ParserHandleSetup(w)
    \/ \E w \in Workers : ParserCrashOnBadGrammar(w)
    \/ \E w \in Workers : ParserHandlePrepareLanguage(w)
    \/ \E w \in Workers : ParserHandleParseNormal(w)
    \/ \E w \in Workers : ParserHandleParseIgnoredLowerVersion(w)
    \/ \E w \in Workers :
          (toParser[w] # <<>> /\ Head(toParser[w]).t = "parse"
           /\ ~GrammarLoaded(parserGrammars[w], Head(toParser[w]).cfg))
          /\ ParserParseUnavailable(w)
    \/ \E w \in Workers :
          (toParser[w] # <<>> /\ Head(toParser[w]).t = "parse" /\ Head(toParser[w]).kind = "edits"
           /\ ~ExactEditBase(Head(toParser[w]), parserBuffers[w][Head(toParser[w]).bufId]))
          /\ ParserStaleEdit(w)
    \/ \E w \in Workers : ParserHandleCloseBuffer(w)
    \/ \E w \in Workers, frame \in RequestFrames : ParserHandleRequest(w, frame)
    \/ \E w \in Workers : ParserHandleSnippetNormal(w)
    \/ \E w \in Workers : ParserHandleBarrier(w)
    \/ \E w \in Workers : WorkerRecvFromPort(w)
    \/ \E w \in Workers : WorkerPortExit(w)
    \/ \E w \in Workers : WorkerScheduledRestartSuccess(w)
    \/ \E w \in Workers : WorkerHandleManualRestart(w, TRUE)

Next ==
    \/ ProtocolStep
    \/ \E b \in Buffers, cfg \in Configs : OpenOrRegisterBuffer(b, cfg)
    \/ \E b \in Buffers : BufferEdit(b)
    \/ \E b \in Buffers : RequestParse(b)
    \/ \E w \in Workers, visSet \in SUBSET Buffers : SetVisible(w, visSet)
    \/ \E b \in Buffers : BufferSnapshotReplyPortClosed(b)
    \/ \E b \in Buffers : SnapshotTimeout(b)
    \/ \E b \in Buffers : CloseBuffer(b)
    \/ \E b \in Buffers : EvictBuffer(b)
    \/ \E g \in GrammarSet : WorkerConfigureGrammar(g)
    \/ \E b \in Buffers, kind \in (IF IndentRepliesWhenMissing THEN {"indent"} ELSE {"indent", "query"}) : EnqueueRequest(b, kind)
    \/ \E b \in Buffers : ProbeUnusableIndent(b)
    \/ \E w \in Workers : StartSnippet(w)
    \/ \E w \in Workers : ParserParseUnavailable(w)
    \/ \E w \in Workers, stage \in {"pre", "fold"} : ParserHandleParseBudgetExceeded(w, stage)
    \/ \E w \in Workers : ParserStaleEdit(w)
    \/ \E w \in Workers : ParserHandleRequestBudgetExceeded(w)
    \/ \E w \in Workers : ParserHandleSnippetBudgetExceeded(w)
    \/ \E w \in Workers : ParserRandomCrash(w)
    \/ \E w \in Workers : WorkerStallTimeout(w)
    \/ \E w \in Workers : WorkerScheduledRestartMissingBinary(w)
    \/ BeginManualRestart
    \/ \E w \in Workers : WorkerHandleManualRestart(w, FALSE)

Fairness == WF_vars(ProtocolStep)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* Safety invariants *)

TypeOK ==
    /\ bufWorker \in [Buffers -> Workers]
    /\ bufOpen \in [Buffers -> BOOLEAN]
    /\ bufSeq \in [Buffers -> 0..MaxEdits]
    /\ bufConfig \in [Buffers -> Configs]
    /\ \A w \in Workers : nextGen[w] \in 1..(MaxRegs + 2)
    /\ uncorrelatableRequests \subseteq Nat
    /\ regOps \in 0..MaxRegs
    /\ edits \in 0..MaxEdits
    /\ closeOps \in 0..MaxCloses
    /\ reqCount \in 0..MaxRequests
    /\ snipCount \in 0..MaxSnippets
    /\ crashes \in 0..MaxCrashes
    /\ budgetStops \in 0..MaxBudgetStops
    /\ staleEdits \in 0..MaxStaleEdits
    /\ snapTimeouts \in 0..MaxSnapshotTimeouts
    /\ missingBinOps \in 0..MaxMissingBinaries
    /\ manualRestarts \in 0..MaxManualRestarts
    /\ visChanges \in 0..MaxVisibleChanges
    /\ forceParses \in 0..MaxForceParses
    /\ restartPendingWorkers \subseteq Workers
    /\ \A id \in 1..MaxRequests :
          /\ reqOutcome[id].status \in {"none", "pending", "accepted", "rejected"}
          /\ reqOutcome[id].buf \in Buffers \cup {0}
          /\ reqOutcome[id].validAccept \in BOOLEAN
    /\ \A b \in Buffers : bufSyntax[b].status \in {"none", "valid", "unavailable"}
    /\ \A w \in Workers :
          /\ portAlive[w] \in BOOLEAN
          /\ portRestartPending[w] \in BOOLEAN
          /\ portMissing[w] \in BOOLEAN
          /\ portEpoch[w] \in 1..(MaxCrashes + Cardinality(CrashingGrammars) + MaxManualRestarts + 2)
          /\ workerSetup[w] \subseteq GrammarSet
          /\ triedGrammars[w] \subseteq GrammarSet
          /\ prepared[w] \subseteq (Configs \cup {InjLang})
          /\ nextBufId[w] \in 1..(MaxBufIds + 1)
          /\ visible[w] \subseteq Buffers
          /\ schedActive[w] \in Buffers \cup {0}
          /\ \A i \in 1..Len(schedVisibleQueue[w]) : schedVisibleQueue[w][i] \in Buffers
          /\ \A i \in 1..Len(schedHiddenQueue[w]) : schedHiddenQueue[w][i] \in Buffers
          /\ parserAlive[w] \in BOOLEAN
          /\ parserGrammars[w] \subseteq GrammarSet
          /\ parserWedgedBudget[w] \in BOOLEAN
          /\ \A b \in Buffers :
                reg[w][b].present => reg[w][b].phase \in {"idle", "awaiting_snapshot", "parsing", "syntax_off"}

\* No stale generation, zero/stale version, future sequence, or cross-registration/cross-attempt unversioned metadata is ever accepted into buffer syntax.
NoStaleVersionDelivered ==
    \A b \in Buffers :
        LET w == bufWorker[b]
            s == bufSyntax[b]
        IN bufOpen[b] =>
           /\ (s.hasNames => (s.namesVer > 0 /\ s.namesOriginVer = s.namesVer))
           /\ (s.hasInject => (s.status = "valid" /\ s.injectVer > 0 /\ s.injectOriginVer = s.injectVer /\ s.injectGen = s.linesGen))
           /\ (s.status = "valid") =>
                 /\ s.seq <= bufSeq[b]
                 /\ s.linesVer > 0
                 /\ s.linesOriginVer = s.linesVer
                 /\ (s.hasNames => s.namesGen = s.linesGen)
                 /\ (s.hasNames /\ s.namesVer = s.linesVer) => s.namesOriginVer = s.linesOriginVer
                 /\ (s.settled /\ s.hasInject) => s.injectOriginVer = s.linesOriginVer
                 /\ (reg[w][b].present /\ toBuffer[b] = <<>>) => (s.gen = reg[w][b].gen /\ s.linesGen = reg[w][b].trueGen)
           /\ (s.hasNames /\ toBuffer[b] = <<>> /\ reg[w][b].present) =>
                 s.namesGen = reg[w][b].trueGen

\* An open buffer whose registration was dropped (evicted or snapshot-timed-out) must clear its syntax once its mailbox drains.
UnregisteredOpenBufferClearsSyntax ==
    \A b \in Buffers :
        LET w == bufWorker[b]
        IN (bufOpen[b] /\ ~reg[w][b].present /\ toBuffer[b] = <<>>) => bufSyntax[b].status # "valid"

\* Any buffer with :syntax_off stays out of admission queues, pending requests, and valid syntax display.
BudgetStopIsolatesOffendingBuffer ==
    \A w \in Workers, b \in Buffers :
        (reg[w][b].present /\ reg[w][b].phase = "syntax_off") =>
            /\ schedActive[w] # b
            /\ ~InSeq(b, schedVisibleQueue[w])
            /\ ~InSeq(b, schedHiddenQueue[w])
            /\ ~\E rq \in pendingReqs : rq.buf = b
            /\ (portAlive[w] /\ toBuffer[b] = <<>> /\ bufOpen[b]) => bufSyntax[b].status = "unavailable"

\* InFlight barriers match exact FIFO concatenation of barrier responses in fromParser and barriers in toParser; closed port leaves zero pending admission/in-flight/requests.
InFlightConsistentWithChannel ==
    \A w \in Workers :
        /\ InFlightBarrierIds(inFlight[w]) = BarrierIdsInSeq(fromParser[w], "barrier_resp") \o BarrierIdsInSeq(toParser[w], "barrier")
        /\ (~portAlive[w]) =>
              /\ inFlight[w] = <<>>
              /\ toParser[w] = <<>>
              /\ fromParser[w] = <<>>
              /\ schedActive[w] = 0
              /\ schedVisibleQueue[w] = <<>>
              /\ schedHiddenQueue[w] = <<>>
              /\ pendingSnips[w] = {}
              /\ ~\E rq \in pendingReqs : rq.worker = w /\ rq.state = "in_flight"
        /\ schedActive[w] # 0 => (reg[w][schedActive[w]].present /\ reg[w][schedActive[w]].phase \in {"awaiting_snapshot", "parsing"})
        /\ schedActive[w] = 0 => (schedVisibleQueue[w] = <<>> /\ schedHiddenQueue[w] = <<>>)
        /\ \A i \in 1..Len(schedVisibleQueue[w]) : schedVisibleQueue[w][i] \in visible[w]
        /\ \A i \in 1..Len(schedHiddenQueue[w]) : schedHiddenQueue[w][i] \notin visible[w]
        /\ ~InSeq(schedActive[w], schedVisibleQueue[w])
        /\ ~InSeq(schedActive[w], schedHiddenQueue[w])

\* Closed/unregistered/syntax_off buffers are never admitted or replayed in toParser unless a close_buffer trails behind.
NoClosedBufferReplayed ==
    \A w \in Workers :
        /\ \A b \in Buffers :
              (~bufOpen[b] \/ ~reg[w][b].present \/ bufWorker[b] # w) =>
                  /\ schedActive[w] # b
                  /\ ~InSeq(b, schedVisibleQueue[w])
                  /\ ~InSeq(b, schedHiddenQueue[w])
        /\ \A i \in 1..Len(toParser[w]) :
              toParser[w][i].t = "parse" =>
                  LET pid == toParser[w][i].bufId
                      b   == ResolveBufId(reg[w], pid)
                  IN \/ (b # 0 /\ reg[w][b].present /\ bufOpen[b] /\ reg[w][b].phase # "syntax_off")
                     \/ (\E j \in (i + 1)..Len(toParser[w]) : toParser[w][j].t = "close_buffer" /\ toParser[w][j].bufId = pid)

\* Pool affinity: each buffer belongs strictly to its owning worker.
PoolIsolationAndAffinity ==
    \A b \in Buffers, w \in Workers :
        w # bufWorker[b] =>
            /\ ~reg[w][b].present
            /\ schedActive[w] # b
            /\ ~InSeq(b, schedVisibleQueue[w])
            /\ ~InSeq(b, schedHiddenQueue[w])
            /\ ~\E rq \in pendingReqs : rq.buf = b /\ rq.worker = w

\* Answer-once / barrier termination: an in-flight correlatable request never loses its in-flight unit before a reply arrives.
BarrierImpliesRequestAnswered ==
    \A rq \in pendingReqs :
        (rq.state = "in_flight" /\ rq.rid \notin uncorrelatableRequests) =>
            \E i \in 1..Len(inFlight[rq.worker]) :
                inFlight[rq.worker][i].owner.kind = "request" /\ inFlight[rq.worker][i].owner.reqId = rq.rid

\* The worker's acknowledged base is installed on this Port, and any applied edit used the actual source/tree for the snapshot cursor.
NoWrongEditBase ==
    /\ \A w \in Workers :
          /\ \A b \in Buffers :
                LET r == reg[w][b]
                IN (portAlive[w] /\ r.present /\ r.phase = "idle" /\ ~r.forceFull) =>
                      LET slot == parserBuffers[w][r.id]
                      IN /\ slot.active
                         /\ slot.hasTree
                         /\ slot.sourceSeq = r.syncedSeq
                         /\ slot.ver = r.lastCompletedVer
          /\ toParser[w] # <<>> =>
                LET msg == Head(toParser[w])
                IN (msg.t = "parse" /\ ~parserBuffers[w][msg.bufId].hasTree) => msg.kind = "full"
          /\ \A i \in 1..Len(fromParser[w]) :
                LET ev == fromParser[w][i]
                IN (ev.t = "parse_complete" /\ ev.kind = "edits") =>
                      /\ ev.previous.hasTree
                      /\ ev.baseSeq = ev.previous.sourceSeq
                      /\ ev.baseSeq < ev.seq

\* FIFO ownership identifies the tree read by an ID-only wire response, and caller acceptance requires the live Buffer sequence plus original FIFO owner.
ExactQueryRevision ==
    /\ \A w \in Workers :
          \A i \in 1..Len(fromParser[w]) :
          LET ev == fromParser[w][i]
          IN (ev.t = "request_result" /\ ev.outcome = "available") =>
                /\ ev.treeUsable
                /\ ev.reqSeq = ev.treeSeq
                /\ ev.fence.seq = ev.treeSeq
                /\ ev.fence.ver = ev.treeVer
    /\ \A id \in 1..MaxRequests :
          reqOutcome[id].status = "accepted" => reqOutcome[id].validAccept

-----------------------------------------------------------------------------
(* Action properties (direct state-transition laws without ghost booleans) *)

UnavailableReplyFor(w, reqId) ==
    /\ Len(fromParser'[w]) = Len(fromParser[w]) + 1
    /\ SubSeq(fromParser'[w], 1, Len(fromParser[w])) = fromParser[w]
    /\ LET reply == fromParser'[w][Len(fromParser'[w])]
       IN /\ reply.t = "request_result"
          /\ reply.reqId = reqId
          /\ reply.outcome = "unavailable"

\* Caller settlements are write-once (a late result cannot re-settle a timed-out or finished caller), and acceptance requires live Buffer sequence, current tree, and original FIFO owner.
CallerAcceptanceContract ==
    [][ \A id \in 1..MaxRequests :
           /\ (reqOutcome[id].status \notin {"none", "pending"}) => (reqOutcome'[id] = reqOutcome[id])
           /\ (reqOutcome[id].status # "accepted" /\ reqOutcome'[id].status = "accepted") =>
                 LET b == reqOutcome'[id].buf
                     w == bufWorker[b]
                     r == reg[w][b]
                 IN /\ fromParser[w] # <<>>
                    /\ LET ev == Head(fromParser[w])
                       IN /\ ev.t = "request_result"
                          /\ ev.reqId = id
                          /\ ev.outcome = "available"
                          /\ ev.treeUsable
                          /\ ev.fence.seq = ev.treeSeq
                          /\ ev.fence.ver = ev.treeVer
                          /\ bufOpen[b]
                          /\ \E rq \in pendingReqs :
                                /\ rq.rid = id
                                /\ rq.buf = b
                                /\ bufSeq[b] = rq.reqSeq
                                /\ rq.reqSeq = ev.treeSeq
                                /\ rq.fence = ev.fence
                          /\ r.present
                          /\ r.id = ev.fence.bufId
                          /\ r.gen = ev.fence.gen
                          /\ ~r.forceFull
                          /\ r.lastCompletedVer = ev.fence.ver
                          /\ r.syncedSeq = ev.fence.seq
                          /\ r.dirtySeq <= ev.fence.seq
                          /\ inFlight[w] # <<>>
                          /\ Head(inFlight[w]).owner.kind = "request"
                          /\ Head(inFlight[w]).owner.reqId = id
                          /\ Head(inFlight[w]).owner.fence = ev.fence
                          /\ reqOutcome'[id].validAccept
      ]_vars

\* Correlatable failures emit one unavailable result, incomplete indent IDs emit none, real timeouts may fire anytime, and late replies cannot re-settle a caller.
IndentFailureContract ==
    [][ \A w \in Workers :
           /\ (parserAlive[w] /\ parserAlive'[w] /\ portAlive[w] /\ portAlive'[w]
               /\ portEpoch'[w] = portEpoch[w] /\ crashes' = crashes /\ budgetStops' = budgetStops
               /\ toParser[w] # <<>> /\ Head(toParser[w]).t = "request"
               /\ toParser'[w] = Tail(toParser[w])) =>
                 LET msg     == Head(toParser[w])
                     slot    == parserBuffers[w][msg.bufId]
                     missing == ~slot.active \/ ~slot.hasTree
                 IN IF msg.reqId \in uncorrelatableRequests'
                    THEN fromParser'[w] = fromParser[w]
                    ELSE /\ Len(fromParser'[w]) = Len(fromParser[w]) + 1
                         /\ SubSeq(fromParser'[w], 1, Len(fromParser[w])) = fromParser[w]
                         /\ fromParser'[w][Len(fromParser'[w])].t = "request_result"
                         /\ fromParser'[w][Len(fromParser'[w])].reqId = msg.reqId
                         /\ missing => UnavailableReplyFor(w, msg.reqId)
           /\ (portAlive[w] /\ portAlive'[w] /\ portEpoch'[w] = portEpoch[w]
               /\ crashes' = crashes
               /\ fromParser[w] # <<>> /\ Head(fromParser[w]).t = "request_result"
               /\ fromParser'[w] = Tail(fromParser[w])) =>
                 LET ev == Head(fromParser[w])
                     fifoMatch == /\ inFlight[w] # <<>>
                                  /\ Head(inFlight[w]).owner.kind = "request"
                                  /\ Head(inFlight[w]).owner.reqId = ev.reqId
                                  /\ Head(inFlight[w]).owner.fence = ev.fence
                 IN /\ (ev.reqId \in 1..MaxRequests /\ reqOutcome[ev.reqId].status \notin {"none", "pending"}) =>
                          reqOutcome'[ev.reqId] = reqOutcome[ev.reqId]
                    /\ \A rq \in pendingReqs :
                          (rq.state = "in_flight" /\ rq.rid = ev.reqId /\ rq.fence = ev.fence /\ fifoMatch) =>
                              rq \notin pendingReqs'
      ]_vars

\* Queue admission prioritizes eligible visible buffers before hidden buffers in FIFO order.
VisibleFirstDispatch ==
    [][ \A w \in Workers :
           (schedActive'[w] # 0 /\ schedActive'[w] # schedActive[w]) =>
               /\ (schedActive'[w] \notin visible'[w]) =>
                     /\ schedVisibleQueue'[w] = <<>>
                     /\ ~\E i \in 1..Len(schedVisibleQueue[w]) :
                           PreDispatchPumpable(reg'[w], schedVisibleQueue[w][i], schedActive'[w])
                     /\ \A b \in visible'[w] : ~Pumpable(reg'[w][b])
               /\ (portEpoch'[w] = portEpoch[w]
                   /\ schedVisibleQueue[w] # <<>>
                   /\ \E i \in 1..Len(schedVisibleQueue[w]) : PreDispatchPumpable(reg'[w], schedVisibleQueue[w][i], schedActive'[w])) =>
                     LET idx == CHOOSE i \in 1..Len(schedVisibleQueue[w]) :
                                    /\ PreDispatchPumpable(reg'[w], schedVisibleQueue[w][i], schedActive'[w])
                                    /\ \A j \in 1..(i - 1) : ~PreDispatchPumpable(reg'[w], schedVisibleQueue[w][j], schedActive'[w])
                     IN schedActive'[w] = schedVisibleQueue[w][idx]
      ]_vars

\* A budget stop on parse/request/snippet never drops or restarts the Port, never disables peer buffers, and scheduled restarts never clear or replay :syntax_off.
BudgetAndRestartIsolation ==
    [][ /\ \A w \in Workers :
              (portAlive[w] /\ crashes' = crashes /\ ~(w \in restartPendingWorkers /\ w \notin restartPendingWorkers') /\ fromParser[w] # <<>> /\ Head(fromParser[w]).t = "budget_exceeded" /\ fromParser'[w] = Tail(fromParser[w])) =>
                  /\ portAlive'[w]
                  /\ portEpoch'[w] = portEpoch[w]
                  /\ ~portRestartPending'[w]
                  /\ \A w2 \in Workers \ {w} :
                        /\ portAlive'[w2] = portAlive[w2]
                        /\ reg'[w2] = reg[w2]
                  /\ \A b \in Buffers :
                        (reg[w][b].present /\ reg[w][b].phase # "syntax_off" /\ reg'[w][b].present /\ reg'[w][b].phase = "syntax_off") =>
                            \A b2 \in Buffers \ {b} :
                                /\ reg'[w][b2].present = reg[w][b2].present
                                /\ reg[w][b2].present =>
                                      /\ (reg[w][b2].phase # "syntax_off" => reg'[w][b2].phase # "syntax_off")
                                      /\ reg'[w][b2].gen = reg[w][b2].gen
                                      /\ reg'[w][b2].config = reg[w][b2].config
                                      /\ reg'[w][b2].syncedSeq = reg[w][b2].syncedSeq
                                      /\ parserBuffers'[w][reg[w][b2].id] = parserBuffers[w][reg[w][b2].id]
        /\ \A w \in Workers :
              (~portAlive[w] /\ portRestartPending[w] /\ portAlive'[w] /\ w \notin restartPendingWorkers) =>
                  \A b \in Buffers :
                      (reg[w][b].present /\ reg[w][b].phase = "syntax_off") =>
                          /\ reg'[w][b].present
                          /\ reg'[w][b].phase = "syntax_off"
                          /\ ~\E i \in 1..Len(toParser'[w]) : toParser'[w][i].t = "parse" /\ toParser'[w][i].bufId = reg'[w][b].id
      ]_vars

\* Entering :syntax_off is only justified when the buffer was actively parsing that exact generation and version.
NoSpuriousSyntaxOff ==
    [][ \A w \in Workers, b \in Buffers :
           (~(reg[w][b].present /\ reg[w][b].phase = "syntax_off") /\ reg'[w][b].present /\ reg'[w][b].phase = "syntax_off") =>
               /\ reg[w][b].present
               /\ reg[w][b].phase = "parsing"
               /\ (~portAlive'[w]) =>
                     /\ inFlight[w] # <<>>
                     /\ ~Head(inFlight[w]).reported
                     /\ Head(inFlight[w]).owner.kind = "parse"
                     /\ Head(inFlight[w]).owner.buf = b
                     /\ Head(inFlight[w]).owner.gen = reg[w][b].gen
                     /\ Head(inFlight[w]).owner.ver = reg[w][b].parseVer
      ]_vars

\* A live parser never consumes a parse command silently (`fromParser' = fromParser`) while leaving a usable tree or ignoring a lower-version command.
NoSilentParseCommandDrop ==
    [][ \A w \in Workers :
           (portAlive[w] /\ parserAlive[w] /\ parserAlive'[w]
            /\ toParser[w] # <<>> /\ Head(toParser[w]).t = "parse"
            /\ toParser'[w] = Tail(toParser[w])
            /\ fromParser'[w] = fromParser[w]) =>
               LET msg == Head(toParser[w])
                   id  == msg.bufId
               IN /\ ~parserBuffers'[w][id].hasTree
                  /\ parserBuffers'[w][id].lastVer = msg.ver
      ]_vars

\* The Worker never delivers a syntax result whose producing parse attempt and registration do not match the buffer's current parse.
WorkerDeliversOnlyCurrentParse ==
    [][ \A b \in Buffers :
           (Len(toBuffer'[b]) = Len(toBuffer[b]) + 1 /\ toBuffer'[b][Len(toBuffer'[b])].t = "result") =>
               LET d == toBuffer'[b][Len(toBuffer'[b])]
                   r == reg[bufWorker[b]][b]
               IN /\ r.present
                  /\ d.gen = r.gen
                  /\ d.originGen = r.trueGen
                  /\ (d.kind \in {"line_spans", "parse_complete"} \/ StrictUnversionedCorrelation) =>
                        /\ d.ver > 0
                        /\ d.originVer > 0
                        /\ r.phase = "parsing"
                        /\ d.ver = r.parseVer
                        /\ d.originVer = r.parseVer
      ]_vars

\* Port crashes, watchdog stalls, single-worker scheduled restarts, and per-worker manual restart steps stay isolated to that worker.
PoolFaultIsolation ==
    [][ \A w \in Workers :
           ( (portAlive[w] /\ ~portAlive'[w])
          \/ (parserAlive[w] /\ ~parserAlive'[w])
          \/ (~portAlive[w] /\ portAlive'[w])
          \/ (w \in restartPendingWorkers /\ w \notin restartPendingWorkers') ) =>
               \A w2 \in Workers \ {w} :
                   /\ portAlive'[w2] = portAlive[w2]
                   /\ portRestartPending'[w2] = portRestartPending[w2]
                   /\ portMissing'[w2] = portMissing[w2]
                   /\ portEpoch'[w2] = portEpoch[w2]
                   /\ parserAlive'[w2] = parserAlive[w2]
                   /\ reg'[w2] = reg[w2]
                   /\ parserBuffers'[w2] = parserBuffers[w2]
                   /\ inFlight'[w2] = inFlight[w2]
                   /\ schedActive'[w2] = schedActive[w2]
                   /\ schedVisibleQueue'[w2] = schedVisibleQueue[w2]
                   /\ schedHiddenQueue'[w2] = schedHiddenQueue[w2]
                   /\ pendingSnips'[w2] = pendingSnips[w2]
                   /\ toParser'[w2] = toParser[w2]
                   /\ fromParser'[w2] = fromParser[w2]
                   /\ {rq \in pendingReqs' : rq.worker = w2} = {rq \in pendingReqs : rq.worker = w2}
                   /\ \A id \in 1..MaxRequests :
                         (reqOutcome[id].status # "none" /\ bufWorker[reqOutcome[id].buf] = w2) =>
                             reqOutcome'[id] = reqOutcome[id]
                   /\ \A b \in Buffers : bufWorker[b] = w2 => toBuffer'[b] = toBuffer[b]
      ]_vars

-----------------------------------------------------------------------------
(* Liveness property *)

EventualSync ==
    <>[] ( /\ restartPendingWorkers = {}
           /\ \A id \in 1..MaxRequests : id < nextReqId => reqOutcome[id].status \in {"accepted", "rejected"}
           /\ \A w \in Workers :
                 IF portMissing[w]
                 THEN /\ ~portAlive[w]
                      /\ ~portRestartPending[w]
                      /\ toParser[w] = <<>>
                      /\ fromParser[w] = <<>>
                      /\ inFlight[w] = <<>>
                      /\ schedActive[w] = 0
                      /\ schedVisibleQueue[w] = <<>>
                      /\ schedHiddenQueue[w] = <<>>
                      /\ pendingSnips[w] = {}
                 ELSE /\ portAlive[w]
                      /\ ~portRestartPending[w]
                      /\ toParser[w] = <<>>
                      /\ fromParser[w] = <<>>
                      /\ inFlight[w] = <<>>
                      /\ schedActive[w] = 0
                      /\ schedVisibleQueue[w] = <<>>
                      /\ schedHiddenQueue[w] = <<>>
                      /\ pendingSnips[w] = {}
           /\ pendingReqs = {}
           /\ \A b \in Buffers :
                 LET w == bufWorker[b]
                 IN /\ toBuffer[b] = <<>>
                    /\ (bufOpen[b] /\ ~portMissing[w] /\ reg[w][b].present) =>
                          IF reg[w][b].phase = "syntax_off"
                          THEN /\ bufSyntax[b].status = "unavailable"
                               /\ bufSyntax[b].gen = reg[w][b].gen
                               /\ bufSyntax[b].settled
                          ELSE /\ reg[w][b].phase = "idle"
                               /\ ~reg[w][b].forceFull
                               /\ reg[w][b].syncedSeq = bufSeq[b]
                               /\ parserBuffers[w][reg[w][b].id].hasTree
                               /\ parserBuffers[w][reg[w][b].id].sourceSeq = bufSeq[b]
                               /\ parserBuffers[w][reg[w][b].id].ver = reg[w][b].lastCompletedVer
                               /\ bufSyntax[b].status = "valid"
                               /\ bufSyntax[b].gen = reg[w][b].gen
                               /\ bufSyntax[b].seq = bufSeq[b]
                               /\ bufSyntax[b].settled
                    /\ (bufOpen[b] /\ ~reg[w][b].present) =>
                          (bufSyntax[b].status = "none") )

=============================================================================
