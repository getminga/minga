-------------------------- MODULE ParserLifecycle --------------------------
\* Lifecycle, incremental parsing, budget isolation, crash recovery, and Port barrier protocol between the BEAM parser worker (`Minga.Parser.Worker`) and the `minga-parser` Port process (`zig/src/parser_main.zig`, target Rust `minga-parser`).
\*
\* The BEAM worker (`Worker`, `ParseSync`, `BufferLifecycle`, `RequestHandler`, `InFlight`, `PortLifecycle`, `EventRouter`) owns buffer registrations, generation identity, global parse admission, sequence-fenced requests, and crash/restart recovery. The `minga-parser` Port owns per-buffer source mirrors, tree-sitter parse trees, dynamic grammar state, budget enforcement, and FIFO execution of command frames followed by `query_language_at(0xFFFFFFFF, barrier_id)` barrier frames.
\*
\* Channels: `toParser` is the Port stdin pipe (command frames and barrier frames written by `PortLifecycle.write_unit/5`), `fromParser` is the Port stdout pipe (parse results, `budget_exceeded`, `request_reparse`, `grammar_loaded`, `request_result`, and `language_at_response` barriers), and `toBuffer[b]` is the per-buffer Erlang mailbox delivery channel from `Buffer.deliver_syntax/2`.
\*
\* Action to code map (BEAM paths under `lib/minga/`, current Zig under `zig/src/parser_main.zig`, and target Rust `minga-parser` daemon responsibilities):
\* | Action | BEAM (`lib/minga/`) | Current Zig & Target Rust `minga-parser` |
\* |---|---|---|
\* | OpenOrRegisterBuffer | `parser/worker.ex` `handle_call({:register_buffer_correlated, ...})`; `parser/buffer_lifecycle.ex` `register/5`, `finish_registration/4`; `parser/buffer_registry.ex` `register/5`; `parser/parse_sync.ex` `pump/3` | Current Zig: `handleCloseBuffer` (`close_buffer(old_id)` on `{:replaced, old_id}`); Target Rust: remove `old_id` from `BufferMap` and drop its `SourceMirror` + `TSTree` when replaced |
\* | BufferEdit | `buffer/process.ex` edit mutations bumping `ChangeLog` sequence and broadcasting `:buffer_changed`; `parser/worker.ex` `handle_info({:minga_event, :buffer_changed, ...})`; `parser/parse_sync.ex` `mark_dirty/4`, `pump/3` | Not on Port directly; advances editor ground-truth sequence and queues pumpable buffers without re-enabling `:syntax_off` buffers |
\* | BufferSnapshotReply | `buffer/process.ex` `request_sync_snapshot/4`; `parser/worker.ex` `handle_info({:buffer_sync_snapshot, ...})`; `parser/parse_sync.ex` `handle_snapshot/3`, `apply_snapshot/5`, `snapshot_commands/4` | Receives `set_language` + queries + `parse_buffer` (`forceFull`) or `edit_buffer` (incremental) followed by `query_language_at(0xFFFFFFFF, barrier_id)` |
\* | CloseOrEvictBuffer | `parser/worker.ex` `handle_call(:unregister_buffer, ...)`, `handle_call(:evict_inactive, ...)`, `handle_info({:DOWN, ...})`; `parser/buffer_lifecycle.ex` `unregister/4`, `evict_inactive/5`; `parser/port_lifecycle.ex` `close_buffer/3` | Current Zig: `handleCloseBuffer`; Target Rust: `close_buffer(buffer_id)` removes buffer entry and frees source mirror, outer tree, and injection layers |
\* | WorkerConfigureGrammar | `parser/worker.ex` `load_grammar/3`, `configure_dynamic_grammar/4`, `handle_cast({:send_setup, ...})`; `parser/port_lifecycle.ex` `write_unit/5` | Current Zig: `handleCommand` `.load_grammar` / `.set_language(0, ...)`; Target Rust: register dynamic grammar / default language and reply `grammar_loaded` |
\* | EnqueueRequest | `parser/worker.ex` `request_*` -> `enqueue_request/5`; `parser/request_handler.ex` `enqueue/7`, `defer/6`, `satisfy_fence/4` | Not on Port yet; request waits on sequence fence until `BufferRegistration.synchronized?/2` holds |
\* | FlushReadyRequests | `parser/request_handler.ex` `flush_buffer/6`, `flush_ready/6`, `emit_request/5`; `parser/budgets.ex` `limit/2` | Receives `set_budget` + `request_*` + `query_language_at` barrier once buffer tree reflects `required_sequence` |
\* | ParserHandleSetup | `parser/event_router.ex` `route/5` (`:grammar_loaded`) | Current Zig: `handleCommand` `.load_grammar`; Target Rust: load shared grammar into `Highlighter`, emit `grammar_loaded` |
\* | CrashOnBadGrammar | `parser/worker.ex` `handle_info({port, {:exit_status, _}})`, `handle_parser_failure/2`, `contain/3` (`{:setup, key}` / `{:replay, key}`) | Current Zig / Target Rust: grammar load crash exits OS process; BEAM drops crashing grammar from `setup` and schedules restart |
\* | ParserParseComplete | `parser/event_router.ex` `route/5` (`:highlight_line_spans`, `:parse_complete`) | Current Zig: `handleCommand` `.parse_buffer`, `handleEditBuffer`, `sendParseResults`, `sendParseComplete`; Target Rust: full or incremental parse within budget, emit `highlight_line_spans` + `parse_complete` |
\* | ParserParseBudgetExceeded | `parser/budgets.ex`; `parser/event_router.ex` `exceed_budget/6` (`:parse`) | Current Zig: `stopParse`, `sendBudgetExceeded`; Target Rust: abort parse on `BudgetExceeded`, discard that buffer's trees, emit `budget_exceeded(:parse, id, version)` while keeping process and other buffers alive |
\* | ParserStaleEdit | `parser/event_router.ex` `route/5` (`:request_reparse`); `parser/parse_sync.ex` `force_parse/3` | Current Zig: `handleEditBuffer` (`error.StaleEdit`), `discardTrees`, `encodeRequestReparse`; Target Rust: detect out-of-sync byte range in `apply_edits`, drop that buffer's trees/source, emit `request_reparse(buffer_id)` |
\* | ParserHandleCloseBuffer | `parser/port_lifecycle.ex` `close_buffer/3` | Current Zig: `handleCloseBuffer`; Target Rust: remove `buffer_id` from `BufferMap`, freeing trees and source |
\* | ParserHandleRequest | `parser/event_router.ex` `route/5` (`*_result`, `:budget_exceeded` `:request`) | Current Zig: `handleCommand` `.request_*`; Target Rust: query buffer's active tree (or emit `budget_exceeded(:request, ...)`), never disabling buffer syntax |
\* | ParserHandleBarrier | `parser/in_flight.ex` `barrier_command/1`, `answer/2`; `parser/parse_sync.ex` `complete_unit/3` | Current Zig: `handleCommand` `.query_language_at`; Target Rust: answer `0xFFFFFFFF` barrier with `language_at_response(barrier_id, null)` after preceding frame commands |
\* | WorkerRecvFromPort | `parser/worker.ex` `handle_info({port, {:data, data}})`; `parser/event_router.ex` `route/5`, `deliver_registered/4`, `complete_parse/5`, `exceed_budget/6`, `complete_unit_or_broadcast/5`; `parser/parse_sync.ex` `complete_parse/4`, `exceed_parse_budget/3`, `report_stop/1`, `complete_unit/3`, `hold_in_place/4` | Consumes FIFO responses from parser stdout and routes syntax results or budget/barrier/reparse events |
\* | RandomParserFailure | `parser/worker.ex` `handle_info({port, {:exit_status, _}})`, `handle_info({:EXIT, port, _})`, `handle_info({:parser_stalled, _})`, `handle_parser_failure/2`, `contain/3`; `parser/parse_sync.ex` `port_lost/1`, `hold/2`; `parser/port_lifecycle.ex` `kill/3`, `close/1`, `reset_units/1`, `fail_pending/2` | Current Zig / Target Rust: unexpected OS exit, signal, or hang requiring OS kill; worker isolates culprit (`:parse` -> `:syntax_off`, `:setup` -> removed) and schedules restart |
\* | WorkerScheduledRestart | `parser/worker.ex` `handle_info(:restart_parser, _)`, `handle_scheduled_restart/1`, `finish_restart/1`; `parser/port_lifecycle.ex` `attempt_restart/3`; `parser/parse_sync.ex` `restart_pumps/2` | Spawns fresh `minga-parser` OS process, replays surviving `setup` grammars first, notifies buffers `:parser_restarted`, re-enqueues only open syntax-enabled buffers, sends `:unavailable` to `:syntax_off` buffers |
\* | WorkerManualRestart | `parser/worker.ex` `handle_call(:restart, _)`, `handle_manual_restart/1`, `finish_restart/1`; `parser/parse_sync.ex` `turn_syntax_on/1`; `parser/port_lifecycle.ex` `manual_restart/2` | Stops old `minga-parser` if open, spawns fresh process, turns `:syntax_off` buffers back on, replays `setup`, and re-parses all open registered buffers |
\* | BufferRecvSyntax | `buffer/process.ex` `handle_info({:deliver_syntax, _})`, `receive_syntax/2`, `next_syntax/2`; `buffer/syntax.ex` `for_registration/1`, `accept_result/4`, `accept_completion/2`, `clear_syntax/2`, `reset_parser_version/1` | Buffer process validates `(generation, version, sequence)` monotonicity and publishes accepted highlights/completion |

EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    Buffers,                  \* Set of editor buffer IDs, e.g. {1, 2}
    Grammars,                 \* Sequence of dynamic grammar keys, e.g. <<"g1", "g2">>
    CrashingGrammars,         \* Subset of grammar keys that crash the parser on load
    MaxEdits,                 \* Maximum buffer edit operations across the run
    MaxRegs,                  \* Maximum open/register/re-register operations
    MaxCrashes,               \* Maximum non-grammar-load parser crashes or stalls
    MaxBudgetStops,           \* Maximum budget_exceeded faults (parse or request)
    MaxStaleEdits,            \* Maximum StaleEdit desync faults on edit_buffer
    MaxManualRestarts,        \* Maximum manual :parser-restart calls
    MaxRequests,              \* Maximum sequence-fenced synchronous requests
    MaxCloses,                \* Maximum buffer close/eviction operations
    CheckVersionAndGen,       \* TRUE: enforce generation/version checks; FALSE: stale-highlight bug
    BudgetReleasesAndAnswers, \* TRUE: budget_exceeded releases admission and parser answers barrier; FALSE: wedges in_flight/admission
    RestartFiltersClosed,     \* TRUE: restart replays only open registered buffers; FALSE: replays closed buffers too
    RestartFiltersDisabled    \* TRUE: restart leaves :syntax_off buffers disabled; FALSE: replays disabled buffers too

ASSUME IsFiniteSet(Buffers) /\ Buffers # {}
ASSUME MaxEdits \in Nat /\ MaxRegs \in Nat /\ MaxCrashes \in Nat
ASSUME MaxBudgetStops \in Nat /\ MaxStaleEdits \in Nat /\ MaxManualRestarts \in Nat
ASSUME MaxRequests \in Nat /\ MaxCloses \in Nat
ASSUME CheckVersionAndGen \in BOOLEAN
ASSUME BudgetReleasesAndAnswers \in BOOLEAN
ASSUME RestartFiltersClosed \in BOOLEAN
ASSUME RestartFiltersDisabled \in BOOLEAN

NoGrammars == <<>>
OneGrammar == <<"g1">>
TwoGrammars == <<"g1", "g2">>

GrammarSet == {Grammars[i] : i \in 1..Len(Grammars)}

VARIABLES
    \* Editor / buffer processes (`Buffer.Process` + `Buffer.Syntax`)
    bufOpen,        \* [b \in Buffers -> BOOLEAN]
    bufSeq,         \* [b \in Buffers -> 0..MaxSeq]
    bufConfig,      \* [b \in Buffers -> {1, 2}]
    bufSyntax,      \* [b \in Buffers -> accepted syntax record]
    toBuffer,       \* [b \in Buffers -> Seq(delivery)]

    \* Parser worker (`Minga.Parser.Worker`, `ParseSync`, `BufferRegistry`, `ParseScheduler`, `InFlight`)
    portAlive,          \* BOOLEAN
    portRestartPending, \* BOOLEAN
    portEpoch,          \* Nat (1..)
    workerSetup,        \* SUBSET GrammarSet
    triedGrammars,      \* SUBSET GrammarSet
    nextBufId,          \* Nat
    nextGen,            \* Nat
    nextParseVer,       \* Nat
    reg,                \* [b \in Buffers -> NoReg or registration record]
    lastClosedReg,      \* [b \in Buffers -> NoReg or last closed registration (only used when ~RestartFiltersClosed)]
    schedActive,        \* Buffers \cup {0}
    schedQueue,         \* Seq(Buffers)
    inFlight,           \* Seq(unit)
    nextBarrierId,      \* Nat
    pendingReqs,        \* SUBSET request record
    nextReqId,          \* Nat

    \* Port channels (stdin / stdout)
    toParser,           \* Seq(frame)
    fromParser,         \* Seq(event)

    \* Running `minga-parser` OS process state
    parserBuffers,      \* Function mapping active parser buffer IDs to [has, sourceSeq, hasTree]
    parserGrammars,     \* SUBSET GrammarSet
    parserWedgedBudget, \* BOOLEAN (bug mode: sticky budget drops barrier after budget_exceeded)

    \* Bounded fault / workload counters
    regOps, edits, crashes, budgetStops, staleEdits, manualRestarts, reqCount, closeOps,

    \* Ghost state for properties
    staleAccepted,             \* BOOLEAN
    otherDisabledOnBudget,     \* BOOLEAN
    budgetCausedRestart,       \* BOOLEAN
    disabledReplayedOnRestart, \* BOOLEAN
    closedReplayedAfterClose,  \* BOOLEAN
    closedIds                  \* SUBSET Nat (parser buffer IDs whose close_buffer was emitted or closed on restart)

bufferVars  == <<bufOpen, bufSeq, bufConfig, bufSyntax, toBuffer>>
workerVars  == <<portAlive, portRestartPending, portEpoch, workerSetup, triedGrammars,
                 nextBufId, nextGen, nextParseVer, reg, lastClosedReg, schedActive,
                 schedQueue, inFlight, nextBarrierId, pendingReqs, nextReqId>>
channelVars == <<toParser, fromParser>>
parserVars  == <<parserBuffers, parserGrammars, parserWedgedBudget>>
boundVars   == <<regOps, edits, crashes, budgetStops, staleEdits, manualRestarts, reqCount, closeOps>>
ghostVars   == <<staleAccepted, otherDisabledOnBudget, budgetCausedRestart,
                 disabledReplayedOnRestart, closedReplayedAfterClose, closedIds>>
vars        == <<bufferVars, workerVars, channelVars, parserVars, boundVars, ghostVars>>

-----------------------------------------------------------------------------
(* Data constructors and helpers *)

NoReg == [present |-> FALSE]

EmptySyntax == [status |-> "none", gen |-> 0, epoch |-> 0, ver |-> 0, seq |-> 0, settled |-> FALSE]

EmptyParserBuf == [has |-> FALSE, sourceSeq |-> 0, hasTree |-> FALSE]

MaxBufIds == MaxRegs + 1

NewReg(id, gen, cfg, dirty) ==
    [present          |-> TRUE,
     id               |-> id,
     gen              |-> gen,
     config           |-> cfg,
     phase            |-> "idle",
     parseVer         |-> 0,
     parseSeq         |-> 0,
     syncedSeq        |-> 0,
     dirtySeq         |-> dirty,
     lastCompletedVer |-> 0,
     forceFull        |-> TRUE,
     abandons         |-> 0]

Pumpable(r) ==
    /\ r.present
    /\ r.phase = "idle"
    /\ (r.forceFull \/ r.dirtySeq > r.syncedSeq)

Synchronized(r, reqSeq) ==
    /\ r.present
    /\ r.phase = "idle"
    /\ ~r.forceFull
    /\ r.syncedSeq >= reqSeq

InSeq(x, s) == \E i \in 1..Len(s) : s[i] = x

RemoveFromSeq(x, s) == SelectSeq(s, LAMBDA y : y # x)

EnqueueSeq(q, b, active) ==
    IF active = b \/ InSeq(b, q) THEN q ELSE Append(q, b)

\* Dispatches the head of schedQueue if scheduler is idle; skips any non-pumpable entry.
RECURSIVE DispatchFrom(_, _, _)
DispatchFrom(rMap, q, active) ==
    IF active # 0 \/ q = <<>>
    THEN [reg |-> rMap, queue |-> q, active |-> active]
    ELSE LET b == Head(q)
         IN IF Pumpable(rMap[b])
            THEN [reg    |-> [rMap EXCEPT ![b].phase = "awaiting_snapshot"],
                  queue  |-> Tail(q),
                  active |-> b]
            ELSE DispatchFrom(rMap, Tail(q), 0)

PumpOne(rMap, q, active, pAlive, b) ==
    IF ~pAlive
    THEN [reg |-> rMap, queue |-> q, active |-> active]
    ELSE LET q1 == IF Pumpable(rMap[b]) THEN EnqueueSeq(q, b, active) ELSE q
         IN DispatchFrom(rMap, q1, active)

ReleaseAndDispatch(rMap, q, active, pAlive, b) ==
    LET nextActive == IF active = b THEN 0 ELSE active
        nextQueue  == RemoveFromSeq(b, q)
    IN IF pAlive
       THEN DispatchFrom(rMap, nextQueue, nextActive)
       ELSE [reg |-> rMap, queue |-> nextQueue, active |-> nextActive]

ResetRegState(r) ==
    [r EXCEPT !.syncedSeq = 0, !.lastCompletedVer = 0, !.forceFull = TRUE]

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

\* Lookup buffer ID in current registrations. Returns 0 if not registered.
ResolveBufId(rMap, bid) ==
    IF \E b \in Buffers : rMap[b].present /\ rMap[b].id = bid
    THEN CHOOSE b \in Buffers : rMap[b].present /\ rMap[b].id = bid
    ELSE 0

\* Deterministic sequence of grammars currently in S, ordered by Grammars sequence.
ReplayGrammarSeq(S) == SelectSeq(Grammars, LAMBDA g : g \in S)

\* Build setup replay frames and in-flight units in deterministic order.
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

\* Ordered list of buffer IDs to replay on restart.
RECURSIVE BufOrder(_, _)
BufOrder(S, idx) ==
    IF idx > MaxBufIds THEN <<>>
    ELSE IF \E b \in S : b = idx
         THEN <<idx>> \o BufOrder(S, idx + 1)
         ELSE BufOrder(S, idx + 1)

OrderedBuffers(S) == SelectSeq(<<1, 2>>, LAMBDA b : b \in S)

\* Helpers for InFlightConsistentWithChannel
BarrierIdsInSeq(s, tag) ==
    LET filtered == SelectSeq(s, LAMBDA m : m.t = tag)
    IN [i \in 1..Len(filtered) |-> filtered[i].bid]

InFlightBarrierIds(inf) ==
    [i \in 1..Len(inf) |-> inf[i].bid]

-----------------------------------------------------------------------------
(* Initial state *)

Init ==
    /\ bufOpen = [b \in Buffers |-> FALSE]
    /\ bufSeq = [b \in Buffers |-> 0]
    /\ bufConfig = [b \in Buffers |-> 1]
    /\ bufSyntax = [b \in Buffers |-> EmptySyntax]
    /\ toBuffer = [b \in Buffers |-> <<>>]
    /\ portAlive = TRUE
    /\ portRestartPending = FALSE
    /\ portEpoch = 1
    /\ workerSetup = {}
    /\ triedGrammars = {}
    /\ nextBufId = 1
    /\ nextGen = 1
    /\ nextParseVer = 0
    /\ reg = [b \in Buffers |-> NoReg]
    /\ lastClosedReg = [b \in Buffers |-> NoReg]
    /\ schedActive = 0
    /\ schedQueue = <<>>
    /\ inFlight = <<>>
    /\ nextBarrierId = 1
    /\ pendingReqs = {}
    /\ nextReqId = 1
    /\ toParser = <<>>
    /\ fromParser = <<>>
    /\ parserBuffers = [id \in 1..MaxBufIds |-> EmptyParserBuf]
    /\ parserGrammars = {}
    /\ parserWedgedBudget = FALSE
    /\ regOps = 0
    /\ edits = 0
    /\ crashes = 0
    /\ budgetStops = 0
    /\ staleEdits = 0
    /\ manualRestarts = 0
    /\ reqCount = 0
    /\ closeOps = 0
    /\ staleAccepted = FALSE
    /\ otherDisabledOnBudget = FALSE
    /\ budgetCausedRestart = FALSE
    /\ disabledReplayedOnRestart = FALSE
    /\ closedReplayedAfterClose = FALSE
    /\ closedIds = {}

-----------------------------------------------------------------------------
(* Buffer & Worker actions *)

OpenOrRegisterBuffer(b, cfg) ==
    /\ regOps < MaxRegs
    /\ nextBufId <= MaxBufIds
    /\ (~reg[b].present => (cfg = 1 /\ (b = 1 \/ nextBufId > 1)))
    /\ LET isNew      == ~reg[b].present
           sameConfig == reg[b].present /\ reg[b].config = cfg
           newSeq     == IF bufOpen[b] THEN bufSeq[b] ELSE 0
       IN
       /\ bufOpen' = [bufOpen EXCEPT ![b] = TRUE]
       /\ bufSeq' = [bufSeq EXCEPT ![b] = newSeq]
       /\ bufConfig' = [bufConfig EXCEPT ![b] = cfg]
       /\ bufSyntax' = IF bufOpen[b] THEN bufSyntax ELSE [bufSyntax EXCEPT ![b] = EmptySyntax]
       /\ regOps' = regOps + 1
       /\ IF isNew
          THEN LET newId  == nextBufId
                   newGen == nextGen
                   r0     == NewReg(newId, newGen, cfg, newSeq)
                   rMap1  == [reg EXCEPT ![b] = r0]
                   disp   == PumpOne(rMap1, schedQueue, schedActive, portAlive, b)
                   mbox   == IF bufOpen[b] THEN Append(toBuffer[b], [t |-> "registered", gen |-> newGen])
                             ELSE <<[t |-> "registered", gen |-> newGen]>>
               IN /\ nextBufId' = nextBufId + 1
                  /\ nextGen' = nextGen + 1
                  /\ reg' = disp.reg
                  /\ schedQueue' = disp.queue
                  /\ schedActive' = disp.active
                  /\ lastClosedReg' = [lastClosedReg EXCEPT ![b] = NoReg]
                  /\ toBuffer' = [toBuffer EXCEPT ![b] = mbox]
                  /\ UNCHANGED <<toParser, inFlight, nextBarrierId, pendingReqs, closedIds>>
          ELSE IF sameConfig
               THEN LET r1    == RestartReg(TurnSyntaxOnReg(reg[b]))
                        rMap1 == [reg EXCEPT ![b] = [r1 EXCEPT !.dirtySeq = newSeq]]
                        rel   == ReleaseAndDispatch(rMap1, schedQueue, schedActive, portAlive, b)
                        disp  == PumpOne(rel.reg, rel.queue, rel.active, portAlive, b)
                    IN /\ reg' = disp.reg
                       /\ schedQueue' = disp.queue
                       /\ schedActive' = disp.active
                       /\ toBuffer' = [toBuffer EXCEPT ![b] = Append(@, [t |-> "registered", gen |-> r1.gen])]
                       /\ UNCHANGED <<nextBufId, nextGen, lastClosedReg, toParser, inFlight, nextBarrierId, pendingReqs, closedIds>>
               ELSE \* Replaced registration (config changed)
                    LET oldId  == reg[b].id
                        newId  == nextBufId
                        newGen == nextGen
                        r0     == NewReg(newId, newGen, cfg, newSeq)
                        rMap1  == [reg EXCEPT ![b] = r0]
                        rel    == ReleaseAndDispatch(rMap1, schedQueue, schedActive, portAlive, b)
                        disp   == PumpOne(rel.reg, rel.queue, rel.active, portAlive, b)
                    IN /\ nextBufId' = nextBufId + 1
                       /\ nextGen' = nextGen + 1
                       /\ reg' = disp.reg
                       /\ schedQueue' = disp.queue
                       /\ schedActive' = disp.active
                       /\ lastClosedReg' = [lastClosedReg EXCEPT ![b] = NoReg]
                       /\ pendingReqs' = {rq \in pendingReqs : rq.buf # b}
                       /\ toBuffer' = [toBuffer EXCEPT ![b] = Append(@, [t |-> "registered", gen |-> newGen])]
                       /\ closedIds' = closedIds \cup {oldId}
                       /\ IF portAlive
                          THEN /\ toParser' = toParser \o <<[t |-> "close_buffer", bufId |-> oldId],
                                                            [t |-> "barrier", bid |-> nextBarrierId]>>
                               /\ inFlight' = Append(inFlight, [bid |-> nextBarrierId, owner |-> [kind |-> "command"], reported |-> FALSE])
                               /\ nextBarrierId' = nextBarrierId + 1
                          ELSE UNCHANGED <<toParser, inFlight, nextBarrierId>>
    /\ UNCHANGED <<portAlive, portRestartPending, portEpoch, workerSetup, triedGrammars,
                   nextParseVer, nextReqId, fromParser, parserBuffers, parserGrammars, parserWedgedBudget,
                   edits, crashes, budgetStops, staleEdits, manualRestarts, reqCount, closeOps,
                   staleAccepted, otherDisabledOnBudget, budgetCausedRestart,
                   disabledReplayedOnRestart, closedReplayedAfterClose>>

BufferEdit(b) ==
    /\ bufOpen[b]
    /\ edits < MaxEdits
    /\ LET nextSeq == bufSeq[b] + 1
       IN /\ bufSeq' = [bufSeq EXCEPT ![b] = nextSeq]
          /\ edits' = edits + 1
          /\ IF reg[b].present /\ reg[b].dirtySeq < nextSeq
             THEN LET rMap1 == [reg EXCEPT ![b].dirtySeq = nextSeq]
                      disp  == PumpOne(rMap1, schedQueue, schedActive, portAlive, b)
                  IN /\ reg' = disp.reg
                     /\ schedQueue' = disp.queue
                     /\ schedActive' = disp.active
             ELSE UNCHANGED <<reg, schedQueue, schedActive>>
    /\ UNCHANGED <<bufOpen, bufConfig, bufSyntax, toBuffer, portAlive, portRestartPending,
                   portEpoch, workerSetup, triedGrammars, nextBufId, nextGen, nextParseVer,
                   lastClosedReg, inFlight, nextBarrierId, pendingReqs, nextReqId,
                   channelVars, parserVars, regOps, crashes, budgetStops, staleEdits,
                   manualRestarts, reqCount, closeOps, ghostVars>>

BufferSnapshotReply(b) ==
    /\ reg[b].present
    /\ reg[b].phase = "awaiting_snapshot"
    /\ schedActive = b
    /\ LET curSeq == bufSeq[b]
           r      == reg[b]
       IN IF ~r.forceFull /\ curSeq <= r.syncedSeq
          THEN \* :unchanged snapshot
               LET rDone == [r EXCEPT !.phase = "idle", !.syncedSeq = curSeq]
                   rMap1 == [reg EXCEPT ![b] = rDone]
                   rel   == ReleaseAndDispatch(rMap1, schedQueue, schedActive, portAlive, b)
                   disp  == PumpOne(rel.reg, rel.queue, rel.active, portAlive, b)
               IN /\ reg' = disp.reg
                  /\ schedQueue' = disp.queue
                  /\ schedActive' = disp.active
                  /\ UNCHANGED <<nextParseVer, toParser, inFlight, nextBarrierId>>
          ELSE IF ~portAlive
               THEN \* Port died before snapshot write
                    LET rMap1 == [reg EXCEPT ![b] = RestartReg(r)]
                        rel   == ReleaseAndDispatch(rMap1, schedQueue, schedActive, FALSE, b)
                    IN /\ reg' = rel.reg
                       /\ schedQueue' = rel.queue
                       /\ schedActive' = rel.active
                       /\ UNCHANGED <<nextParseVer, toParser, inFlight, nextBarrierId>>
               ELSE \* Write parse_buffer (full) or edit_buffer (incremental) + barrier
                    LET kind  == IF r.forceFull THEN "full" ELSE "edits"
                        ver   == nextParseVer + 1
                        rNext == [r EXCEPT !.phase = "parsing",
                                           !.parseVer = ver,
                                           !.parseSeq = curSeq,
                                           !.forceFull = (r.forceFull /\ kind # "full")]
                        cmd   == [t |-> "parse", kind |-> kind, bufId |-> r.id, ver |-> ver, seq |-> curSeq]
                        bar   == [t |-> "barrier", bid |-> nextBarrierId]
                        unit  == [bid |-> nextBarrierId,
                                  owner |-> [kind |-> "parse", buf |-> b, gen |-> r.gen, ver |-> ver, seq |-> curSeq],
                                  reported |-> FALSE]
                    IN /\ nextParseVer' = ver
                       /\ reg' = [reg EXCEPT ![b] = rNext]
                       /\ toParser' = toParser \o <<cmd, bar>>
                       /\ inFlight' = Append(inFlight, unit)
                       /\ nextBarrierId' = nextBarrierId + 1
                       /\ UNCHANGED <<schedQueue, schedActive>>
    /\ UNCHANGED <<bufferVars, portAlive, portRestartPending, portEpoch, workerSetup, triedGrammars,
                   nextBufId, nextGen, lastClosedReg, pendingReqs, nextReqId, fromParser,
                   parserVars, boundVars, ghostVars>>

CloseOrEvictBuffer(b) ==
    /\ closeOps < MaxCloses
    /\ reg[b].present
    /\ LET oldId  == reg[b].id
           rMap1  == [reg EXCEPT ![b] = NoReg]
           rel    == ReleaseAndDispatch(rMap1, schedQueue, schedActive, portAlive, b)
       IN /\ bufOpen' = [bufOpen EXCEPT ![b] = FALSE]
          /\ reg' = rel.reg
          /\ schedQueue' = rel.queue
          /\ schedActive' = rel.active
          /\ lastClosedReg' = [lastClosedReg EXCEPT ![b] = reg[b]]
          /\ pendingReqs' = {rq \in pendingReqs : rq.buf # b}
          /\ toBuffer' = [toBuffer EXCEPT ![b] = Append(@, [t |-> "unregistered"])]
          /\ closeOps' = closeOps + 1
          /\ closedIds' = closedIds \cup {oldId}
          /\ IF portAlive
             THEN /\ toParser' = toParser \o <<[t |-> "close_buffer", bufId |-> oldId],
                                               [t |-> "barrier", bid |-> nextBarrierId]>>
                  /\ inFlight' = Append(inFlight, [bid |-> nextBarrierId, owner |-> [kind |-> "command"], reported |-> FALSE])
                  /\ nextBarrierId' = nextBarrierId + 1
             ELSE UNCHANGED <<toParser, inFlight, nextBarrierId>>
    /\ UNCHANGED <<bufSeq, bufConfig, bufSyntax, portAlive, portRestartPending, portEpoch,
                   workerSetup, triedGrammars, nextBufId, nextGen, nextParseVer, nextReqId,
                   fromParser, parserVars, regOps, edits, crashes, budgetStops, staleEdits,
                   manualRestarts, reqCount, staleAccepted, otherDisabledOnBudget,
                   budgetCausedRestart, disabledReplayedOnRestart, closedReplayedAfterClose>>

WorkerConfigureGrammar(g) ==
    /\ g \in GrammarSet
    /\ g \notin triedGrammars
    /\ triedGrammars' = triedGrammars \cup {g}
    /\ workerSetup' = workerSetup \cup {g}
    /\ IF portAlive
       THEN /\ toParser' = toParser \o <<[t |-> "setup", grammar |-> g],
                                         [t |-> "barrier", bid |-> nextBarrierId]>>
            /\ inFlight' = Append(inFlight, [bid |-> nextBarrierId, owner |-> [kind |-> "setup", grammar |-> g], reported |-> FALSE])
            /\ nextBarrierId' = nextBarrierId + 1
       ELSE UNCHANGED <<toParser, inFlight, nextBarrierId>>
    /\ UNCHANGED <<bufferVars, portAlive, portRestartPending, portEpoch, nextBufId, nextGen,
                   nextParseVer, reg, lastClosedReg, schedActive, schedQueue, pendingReqs,
                   nextReqId, fromParser, parserVars, boundVars, ghostVars>>

EnqueueRequest(b) ==
    /\ reqCount < MaxRequests
    /\ portAlive
    /\ reg[b].present
    /\ reg[b].phase # "syntax_off"
    /\ LET curSeq == bufSeq[b]
           rMap1  == IF curSeq > reg[b].dirtySeq THEN [reg EXCEPT ![b].dirtySeq = curSeq] ELSE reg
           disp   == PumpOne(rMap1, schedQueue, schedActive, portAlive, b)
       IN /\ reg' = disp.reg
          /\ schedQueue' = disp.queue
          /\ schedActive' = disp.active
          /\ pendingReqs' = pendingReqs \cup {[rid |-> nextReqId, buf |-> b, reqSeq |-> curSeq, state |-> "deferred"]}
          /\ nextReqId' = nextReqId + 1
          /\ reqCount' = reqCount + 1
    /\ UNCHANGED <<bufferVars, portAlive, portRestartPending, portEpoch, workerSetup, triedGrammars,
                   nextBufId, nextGen, nextParseVer, lastClosedReg, inFlight, nextBarrierId,
                   channelVars, parserVars, regOps, edits, crashes, budgetStops, staleEdits,
                   manualRestarts, closeOps, ghostVars>>

FlushReadyRequests(b) ==
    /\ portAlive
    /\ reg[b].present
    /\ \E rq \in pendingReqs :
          /\ rq.buf = b
          /\ rq.state = "deferred"
          /\ Synchronized(reg[b], rq.reqSeq)
          /\ pendingReqs' = (pendingReqs \ {rq}) \cup {[rq EXCEPT !.state = "in_flight"]}
          /\ toParser' = toParser \o <<[t |-> "request", bufId |-> reg[b].id, reqId |-> rq.rid],
                                       [t |-> "barrier", bid |-> nextBarrierId]>>
          /\ inFlight' = Append(inFlight,
                                [bid |-> nextBarrierId,
                                 owner |-> [kind |-> "request", buf |-> b, reqId |-> rq.rid],
                                 reported |-> FALSE])
          /\ nextBarrierId' = nextBarrierId + 1
    /\ UNCHANGED <<bufferVars, portAlive, portRestartPending, portEpoch, workerSetup, triedGrammars,
                   nextBufId, nextGen, nextParseVer, reg, lastClosedReg, schedActive, schedQueue,
                   nextReqId, fromParser, parserVars, boundVars, ghostVars>>

-----------------------------------------------------------------------------
(* Parser Port (`minga-parser`) actions *)

ParserHandleSetup ==
    /\ portAlive
    /\ toParser # <<>>
    /\ Head(toParser).t = "setup"
    /\ Head(toParser).grammar \notin CrashingGrammars
    /\ LET msg == Head(toParser)
       IN /\ toParser' = Tail(toParser)
          /\ parserGrammars' = parserGrammars \cup {msg.grammar}
          /\ fromParser' = Append(fromParser, [t |-> "grammar_loaded", ok |-> TRUE, grammar |-> msg.grammar])
    /\ UNCHANGED <<bufferVars, workerVars, parserBuffers, parserWedgedBudget, boundVars, ghostVars>>

CrashOnBadGrammar ==
    /\ portAlive
    /\ fromParser = <<>>
    /\ toParser # <<>>
    /\ Head(toParser).t = "setup"
    /\ Head(toParser).grammar \in CrashingGrammars
    /\ inFlight # <<>>
    /\ LET culprit == Head(inFlight)
       IN /\ culprit.owner.kind \in {"setup", "replay"}
          /\ workerSetup' = workerSetup \ {culprit.owner.grammar}
          /\ portAlive' = FALSE
          /\ portRestartPending' = TRUE
          /\ toParser' = <<>>
          /\ fromParser' = <<>>
          /\ inFlight' = <<>>
          /\ nextBarrierId' = 1
          /\ schedActive' = 0
          /\ schedQueue' = <<>>
          /\ pendingReqs' = {}
          /\ parserBuffers' = [id \in 1..MaxBufIds |-> EmptyParserBuf]
          /\ parserGrammars' = {}
          /\ parserWedgedBudget' = FALSE
    /\ UNCHANGED <<bufferVars, portEpoch, triedGrammars, nextBufId, nextGen, nextParseVer,
                   reg, lastClosedReg, nextReqId, boundVars, ghostVars>>

ParserParseComplete ==
    /\ portAlive
    /\ toParser # <<>>
    /\ Head(toParser).t = "parse"
    /\ LET msg == Head(toParser)
           id  == msg.bufId
       IN /\ toParser' = Tail(toParser)
          /\ parserBuffers' = [parserBuffers EXCEPT ![id] = [has |-> TRUE, sourceSeq |-> msg.seq, hasTree |-> TRUE]]
          /\ fromParser' = Append(fromParser, [t |-> "parse_done", bufId |-> id, ver |-> msg.ver, seq |-> msg.seq])
    /\ UNCHANGED <<bufferVars, workerVars, parserGrammars, parserWedgedBudget, boundVars, ghostVars>>

ParserParseBudgetExceeded ==
    /\ portAlive
    /\ budgetStops < MaxBudgetStops
    /\ toParser # <<>>
    /\ Head(toParser).t = "parse"
    /\ LET msg == Head(toParser)
           id  == msg.bufId
       IN /\ toParser' = Tail(toParser)
          /\ parserBuffers' = [parserBuffers EXCEPT ![id].hasTree = FALSE]
          /\ fromParser' = Append(fromParser, [t |-> "budget_exceeded", subject |-> "parse", bufId |-> id, id |-> msg.ver])
          /\ budgetStops' = budgetStops + 1
          /\ parserWedgedBudget' = ~BudgetReleasesAndAnswers
    /\ UNCHANGED <<bufferVars, workerVars, parserGrammars, regOps, edits, crashes, staleEdits,
                   manualRestarts, reqCount, closeOps, ghostVars>>

ParserStaleEdit ==
    /\ portAlive
    /\ staleEdits < MaxStaleEdits
    /\ toParser # <<>>
    /\ Head(toParser).t = "parse"
    /\ Head(toParser).kind = "edits"
    /\ LET msg == Head(toParser)
           id  == msg.bufId
       IN /\ toParser' = Tail(toParser)
          /\ parserBuffers' = [parserBuffers EXCEPT ![id] = EmptyParserBuf]
          /\ fromParser' = Append(fromParser, [t |-> "request_reparse", bufId |-> id])
          /\ staleEdits' = staleEdits + 1
    /\ UNCHANGED <<bufferVars, workerVars, parserGrammars, parserWedgedBudget,
                   regOps, edits, crashes, budgetStops, manualRestarts, reqCount, closeOps, ghostVars>>

ParserHandleCloseBuffer ==
    /\ portAlive
    /\ toParser # <<>>
    /\ Head(toParser).t = "close_buffer"
    /\ LET id == Head(toParser).bufId
       IN /\ toParser' = Tail(toParser)
          /\ parserBuffers' = [parserBuffers EXCEPT ![id] = EmptyParserBuf]
    /\ UNCHANGED <<bufferVars, workerVars, fromParser, parserGrammars, parserWedgedBudget, boundVars, ghostVars>>

ParserHandleRequest ==
    /\ portAlive
    /\ toParser # <<>>
    /\ Head(toParser).t = "request"
    /\ LET msg == Head(toParser)
       IN /\ toParser' = Tail(toParser)
          /\ \/ /\ fromParser' = Append(fromParser, [t |-> "request_result", reqId |-> msg.reqId])
                /\ UNCHANGED budgetStops
             \/ /\ budgetStops < MaxBudgetStops
                /\ fromParser' = Append(fromParser, [t |-> "budget_exceeded", subject |-> "request", bufId |-> msg.bufId, id |-> msg.reqId])
                /\ budgetStops' = budgetStops + 1
    /\ UNCHANGED <<bufferVars, workerVars, parserBuffers, parserGrammars, parserWedgedBudget,
                   regOps, edits, crashes, staleEdits, manualRestarts, reqCount, closeOps, ghostVars>>

ParserHandleBarrier ==
    /\ portAlive
    /\ toParser # <<>>
    /\ Head(toParser).t = "barrier"
    /\ LET msg == Head(toParser)
       IN /\ toParser' = Tail(toParser)
          /\ IF parserWedgedBudget
             THEN /\ parserWedgedBudget' = FALSE
                  /\ UNCHANGED fromParser
             ELSE /\ fromParser' = Append(fromParser, [t |-> "barrier_resp", bid |-> msg.bid])
                  /\ UNCHANGED parserWedgedBudget
    /\ UNCHANGED <<bufferVars, workerVars, parserBuffers, parserGrammars, boundVars, ghostVars>>

-----------------------------------------------------------------------------
(* Worker receives responses from Port (`EventRouter` + `ParseSync`) *)

WorkerRecvFromPort ==
    /\ portAlive
    /\ fromParser # <<>>
    /\ LET ev == Head(fromParser)
       IN /\ fromParser' = Tail(fromParser)
          /\ CASE ev.t = "parse_done" ->
               LET b == ResolveBufId(reg, ev.bufId)
               IN /\ IF b # 0
                     THEN LET r        == reg[b]
                              curMatch == (r.phase = "parsing" /\ r.parseVer = ev.ver)
                          IN IF CheckVersionAndGen
                             THEN IF curMatch
                                  THEN LET rDone == [r EXCEPT !.phase = "idle",
                                                              !.syncedSeq = r.parseSeq,
                                                              !.lastCompletedVer = ev.ver,
                                                              !.forceFull = FALSE,
                                                              !.abandons = 0]
                                           rMap1 == [reg EXCEPT ![b] = rDone]
                                           rel   == ReleaseAndDispatch(rMap1, schedQueue, schedActive, portAlive, b)
                                           disp  == PumpOne(rel.reg, rel.queue, rel.active, portAlive, b)
                                       IN /\ reg' = disp.reg
                                          /\ schedQueue' = disp.queue
                                          /\ schedActive' = disp.active
                                          /\ toBuffer' = [toBuffer EXCEPT ![b] = Append(@, [t |-> "result", kind |-> "complete", gen |-> r.gen, epoch |-> portEpoch, ver |-> ev.ver, seq |-> r.parseSeq])]
                                          /\ UNCHANGED staleAccepted
                                  ELSE UNCHANGED <<reg, schedQueue, schedActive, toBuffer, staleAccepted>>
                             ELSE \* Bug mode: deliver and/or complete without checking active version
                                  /\ toBuffer' = [toBuffer EXCEPT ![b] = Append(@, [t |-> "result", kind |-> "complete", gen |-> r.gen, epoch |-> portEpoch, ver |-> ev.ver, seq |-> ev.seq])]
                                  /\ IF curMatch
                                     THEN LET rDone == [r EXCEPT !.phase = "idle",
                                                                 !.syncedSeq = r.parseSeq,
                                                                 !.lastCompletedVer = ev.ver,
                                                                 !.forceFull = FALSE,
                                                                 !.abandons = 0]
                                              rMap1 == [reg EXCEPT ![b] = rDone]
                                              rel   == ReleaseAndDispatch(rMap1, schedQueue, schedActive, portAlive, b)
                                              disp  == PumpOne(rel.reg, rel.queue, rel.active, portAlive, b)
                                          IN /\ reg' = disp.reg
                                             /\ schedQueue' = disp.queue
                                             /\ schedActive' = disp.active
                                             /\ UNCHANGED staleAccepted
                                     ELSE /\ staleAccepted' = TRUE
                                          /\ UNCHANGED <<reg, schedQueue, schedActive>>
                     ELSE UNCHANGED <<reg, schedQueue, schedActive, toBuffer, staleAccepted>>
                  /\ UNCHANGED <<bufOpen, bufSeq, bufConfig, bufSyntax, portAlive, portRestartPending,
                                 portEpoch, workerSetup, triedGrammars, nextBufId, nextGen, nextParseVer,
                                 lastClosedReg, inFlight, nextBarrierId, pendingReqs, nextReqId,
                                 toParser, parserVars, boundVars, otherDisabledOnBudget,
                                 budgetCausedRestart, disabledReplayedOnRestart,
                                 closedReplayedAfterClose, closedIds>>

             [] ev.t = "budget_exceeded" ->
               /\ IF ev.subject = "parse"
                     /\ inFlight # <<>>
                     /\ Head(inFlight).owner.kind = "parse"
                     /\ Head(inFlight).owner.ver = ev.id
                  THEN LET b == Head(inFlight).owner.buf
                           g == Head(inFlight).owner.gen
                       IN /\ IF BudgetReleasesAndAnswers
                             THEN inFlight' = [inFlight EXCEPT ![1].reported = TRUE]
                             ELSE UNCHANGED inFlight
                          /\ IF reg[b].present /\ reg[b].gen = g /\ reg[b].phase = "parsing" /\ reg[b].parseVer = ev.id
                             THEN LET rHeld == TurnSyntaxOffReg(reg[b])
                                      rMap1 == [reg EXCEPT ![b] = rHeld]
                                  IN IF BudgetReleasesAndAnswers
                                     THEN LET rel == ReleaseAndDispatch(rMap1, schedQueue, schedActive, portAlive, b)
                                          IN /\ reg' = rel.reg
                                             /\ schedQueue' = rel.queue
                                             /\ schedActive' = rel.active
                                             /\ pendingReqs' = {rq \in pendingReqs : rq.buf # b}
                                             /\ toBuffer' = [toBuffer EXCEPT ![b] = Append(@, [t |-> "unavailable", gen |-> g])]
                                     ELSE \* Bug mode: turns syntax off without releasing admission/requests
                                          /\ reg' = rMap1
                                          /\ toBuffer' = [toBuffer EXCEPT ![b] = Append(@, [t |-> "unavailable", gen |-> g])]
                                          /\ UNCHANGED <<schedQueue, schedActive, pendingReqs>>
                             ELSE UNCHANGED <<reg, schedQueue, schedActive, pendingReqs, toBuffer>>
                  ELSE IF ev.subject = "request"
                          /\ inFlight # <<>>
                          /\ Head(inFlight).owner.kind = "request"
                          /\ Head(inFlight).owner.reqId = ev.id
                       THEN /\ inFlight' = [inFlight EXCEPT ![1].reported = TRUE]
                            /\ pendingReqs' = {rq \in pendingReqs : rq.rid # ev.id}
                            /\ UNCHANGED <<reg, schedQueue, schedActive, toBuffer>>
                       ELSE UNCHANGED <<inFlight, reg, schedQueue, schedActive, pendingReqs, toBuffer>>
               /\ UNCHANGED <<bufOpen, bufSeq, bufConfig, bufSyntax, portAlive, portRestartPending,
                              portEpoch, workerSetup, triedGrammars, nextBufId, nextGen, nextParseVer,
                              lastClosedReg, nextBarrierId, nextReqId, toParser, parserVars, boundVars, ghostVars>>

             [] ev.t = "request_reparse" ->
               LET b == ResolveBufId(reg, ev.bufId)
               IN /\ IF b # 0
                     THEN LET r1    == RestartReg(reg[b])
                              rMap1 == [reg EXCEPT ![b] = r1]
                              rel   == ReleaseAndDispatch(rMap1, schedQueue, schedActive, portAlive, b)
                              disp  == PumpOne(rel.reg, rel.queue, rel.active, portAlive, b)
                          IN /\ reg' = disp.reg
                             /\ schedQueue' = disp.queue
                             /\ schedActive' = disp.active
                     ELSE UNCHANGED <<reg, schedQueue, schedActive>>
                  /\ UNCHANGED <<bufferVars, portAlive, portRestartPending, portEpoch, workerSetup,
                                 triedGrammars, nextBufId, nextGen, nextParseVer, lastClosedReg,
                                 inFlight, nextBarrierId, pendingReqs, nextReqId, toParser,
                                 parserVars, boundVars, ghostVars>>

             [] ev.t = "barrier_resp" ->
               /\ IF inFlight # <<>> /\ Head(inFlight).bid = ev.bid
                  THEN LET hd   == Head(inFlight)
                           rest == Tail(inFlight)
                       IN /\ inFlight' = rest
                          /\ IF hd.owner.kind = "parse" /\ ~hd.reported
                             THEN LET b == hd.owner.buf
                                      g == hd.owner.gen
                                      v == hd.owner.ver
                                  IN IF reg[b].present /\ reg[b].gen = g /\ reg[b].phase = "parsing" /\ reg[b].parseVer = v
                                     THEN LET ab == reg[b].abandons + 1
                                              r1 == [RestartReg(reg[b]) EXCEPT !.abandons = ab]
                                          IN IF ab >= 2
                                             THEN LET rOff  == [r1 EXCEPT !.phase = "syntax_off"]
                                                      rMap1 == [reg EXCEPT ![b] = rOff]
                                                      rel   == ReleaseAndDispatch(rMap1, schedQueue, schedActive, portAlive, b)
                                                  IN /\ reg' = rel.reg
                                                     /\ schedQueue' = rel.queue
                                                     /\ schedActive' = rel.active
                                                     /\ pendingReqs' = {rq \in pendingReqs : rq.buf # b}
                                                     /\ toBuffer' = [toBuffer EXCEPT ![b] = Append(@, [t |-> "unavailable", gen |-> g])]
                                             ELSE LET rMap1 == [reg EXCEPT ![b] = r1]
                                                      rel   == ReleaseAndDispatch(rMap1, schedQueue, schedActive, portAlive, b)
                                                      disp  == PumpOne(rel.reg, rel.queue, rel.active, portAlive, b)
                                                  IN /\ reg' = disp.reg
                                                     /\ schedQueue' = disp.queue
                                                     /\ schedActive' = disp.active
                                                     /\ UNCHANGED <<pendingReqs, toBuffer>>
                                     ELSE UNCHANGED <<reg, schedQueue, schedActive, pendingReqs, toBuffer>>
                             ELSE UNCHANGED <<reg, schedQueue, schedActive, pendingReqs, toBuffer>>
                  ELSE UNCHANGED <<inFlight, reg, schedQueue, schedActive, pendingReqs, toBuffer>>
               /\ UNCHANGED <<bufOpen, bufSeq, bufConfig, bufSyntax, portAlive, portRestartPending,
                              portEpoch, workerSetup, triedGrammars, nextBufId, nextGen, nextParseVer,
                              lastClosedReg, nextBarrierId, nextReqId, toParser, parserVars, boundVars, ghostVars>>

             [] ev.t = "request_result" ->
               /\ pendingReqs' = {rq \in pendingReqs : rq.rid # ev.reqId}
               /\ UNCHANGED <<bufferVars, portAlive, portRestartPending, portEpoch, workerSetup,
                              triedGrammars, nextBufId, nextGen, nextParseVer, reg, lastClosedReg,
                              schedActive, schedQueue, inFlight, nextBarrierId, nextReqId,
                              toParser, parserVars, boundVars, ghostVars>>

             [] ev.t = "grammar_loaded" ->
               /\ UNCHANGED <<bufferVars, workerVars, toParser, parserVars, boundVars, ghostVars>>

-----------------------------------------------------------------------------
(* Random parser crash / stall & scheduled / manual restarts *)

RandomParserFailure ==
    /\ portAlive
    /\ fromParser = <<>>
    /\ crashes < MaxCrashes
    /\ crashes' = crashes + 1
    /\ portAlive' = FALSE
    /\ portRestartPending' = TRUE
    /\ toParser' = <<>>
    /\ fromParser' = <<>>
    /\ parserBuffers' = [id \in 1..MaxBufIds |-> EmptyParserBuf]
    /\ parserGrammars' = {}
    /\ parserWedgedBudget' = FALSE
    /\ schedActive' = 0
    /\ schedQueue' = <<>>
    /\ pendingReqs' = {}
    /\ inFlight' = <<>>
    /\ nextBarrierId' = 1
    /\ IF inFlight = <<>>
       THEN UNCHANGED <<workerSetup, reg>>
       ELSE LET hd == Head(inFlight)
            IN IF hd.reported
               THEN UNCHANGED <<workerSetup, reg>>
               ELSE IF hd.owner.kind \in {"setup", "replay"}
                    THEN /\ workerSetup' = workerSetup \ {hd.owner.grammar}
                         /\ UNCHANGED reg
                    ELSE IF hd.owner.kind = "parse"
                         THEN LET b == hd.owner.buf
                                  g == hd.owner.gen
                              IN /\ IF reg[b].present /\ reg[b].gen = g
                                    THEN reg' = [reg EXCEPT ![b] = TurnSyntaxOffReg(@)]
                                    ELSE UNCHANGED reg
                                 /\ UNCHANGED workerSetup
                         ELSE UNCHANGED <<workerSetup, reg>>
    /\ UNCHANGED <<bufferVars, portEpoch, triedGrammars, nextBufId, nextGen, nextParseVer,
                   lastClosedReg, nextReqId, regOps, edits, budgetStops, staleEdits, manualRestarts,
                   reqCount, closeOps, ghostVars>>

\* Shared restart completion helper: replays surviving setups, notifies buffers, restarts pumps.
FinishRestart(rBase, isManual) ==
    LET replay   == BuildReplay(ReplayGrammarSeq(workerSetup), 1, <<>>)
        openBufs == {b \in Buffers : rBase[b].present}
        rReset   == [b \in Buffers |->
                        IF rBase[b].present
                        THEN IF ~RestartFiltersDisabled /\ rBase[b].phase = "syntax_off"
                             THEN [RestartReg(rBase[b]) EXCEPT !.phase = "idle"]
                             ELSE RestartReg(rBase[b])
                        ELSE rBase[b]]
        \* Normal mode: enqueue only open, non-syntax_off buffers. Bug mode (~RestartFiltersClosed): also enqueue closed buffers with prior registration.
        toEnq    == OrderedBuffers({b \in Buffers : Pumpable(rReset[b]) \/ (~RestartFiltersClosed /\ ~rBase[b].present /\ lastClosedReg[b].present)})
        disp     == DispatchFrom(rReset, toEnq, 0)
        \* If ~RestartFiltersClosed and DispatchFrom couldn't activate a closed buffer because Pumpable checked .present, explicitly emit stale parse_buffer frames for closed buffers!
        closedToReplay == IF RestartFiltersClosed THEN {} ELSE {b \in Buffers : ~rBase[b].present /\ lastClosedReg[b].present}
        closedFrames == IF closedToReplay = {}
                        THEN <<>>
                        ELSE LET cb == CHOOSE b \in closedToReplay : TRUE
                                 cr == lastClosedReg[cb]
                             IN <<[t |-> "parse", kind |-> "full", bufId |-> cr.id, ver |-> 1, seq |-> bufSeq[cb]],
                                  [t |-> "barrier", bid |-> replay.nextBid]>>
        closedUnits  == IF closedToReplay = {}
                        THEN <<>>
                        ELSE LET cb == CHOOSE b \in closedToReplay : TRUE
                                 cr == lastClosedReg[cb]
                             IN <<[bid |-> replay.nextBid, owner |-> [kind |-> "parse", buf |-> cb, gen |-> cr.gen, ver |-> 1, seq |-> bufSeq[cb]], reported |-> FALSE]>>
    IN /\ portAlive' = TRUE
       /\ portRestartPending' = FALSE
       /\ portEpoch' = portEpoch + 1
       /\ nextParseVer' = 0
       /\ toParser' = replay.frames \o closedFrames
       /\ fromParser' = <<>>
       /\ inFlight' = replay.units \o closedUnits
       /\ nextBarrierId' = replay.nextBid + IF closedToReplay = {} THEN 0 ELSE 1
       /\ reg' = disp.reg
       /\ schedQueue' = disp.queue
       /\ schedActive' = disp.active
       /\ toBuffer' = [b \in Buffers |->
                        IF rReset[b].present
                        THEN LET afterRestart == Append(toBuffer[b], [t |-> "parser_restarted", epoch |-> portEpoch + 1])
                             IN IF rReset[b].phase = "syntax_off"
                                THEN Append(afterRestart, [t |-> "unavailable", gen |-> rReset[b].gen])
                                ELSE afterRestart
                        ELSE toBuffer[b]]
       /\ closedReplayedAfterClose' = (closedReplayedAfterClose \/ (closedToReplay # {}))
       /\ disabledReplayedOnRestart' = (disabledReplayedOnRestart \/ (~isManual /\ ~RestartFiltersDisabled /\ \E b \in Buffers : rBase[b].present /\ rBase[b].phase = "syntax_off"))

WorkerScheduledRestart ==
    /\ ~portAlive
    /\ portRestartPending
    /\ FinishRestart(reg, FALSE)
    /\ UNCHANGED <<bufOpen, bufSeq, bufConfig, bufSyntax, workerSetup, triedGrammars,
                   nextBufId, nextGen, lastClosedReg, pendingReqs, nextReqId,
                   parserVars, boundVars, staleAccepted, otherDisabledOnBudget,
                   budgetCausedRestart, closedIds>>

WorkerManualRestart ==
    /\ manualRestarts < MaxManualRestarts
    /\ (~portAlive \/ \E b \in Buffers : reg[b].present /\ reg[b].phase = "syntax_off")
    /\ manualRestarts' = manualRestarts + 1
    /\ parserBuffers' = [id \in 1..MaxBufIds |-> EmptyParserBuf]
    /\ parserGrammars' = {}
    /\ parserWedgedBudget' = FALSE
    /\ pendingReqs' = {}
    /\ LET rTurnedOn == [b \in Buffers |-> TurnSyntaxOnReg(reg[b])]
       IN FinishRestart(rTurnedOn, TRUE)
    /\ UNCHANGED <<bufOpen, bufSeq, bufConfig, bufSyntax, workerSetup, triedGrammars,
                   nextBufId, nextGen, lastClosedReg, nextReqId,
                   regOps, edits, crashes, budgetStops, staleEdits, reqCount, closeOps,
                   staleAccepted, otherDisabledOnBudget, budgetCausedRestart, closedIds>>

-----------------------------------------------------------------------------
(* Buffer process consumes syntax deliveries from `toBuffer[b]` *)

BufferRecvSyntax(b) ==
    /\ toBuffer[b] # <<>>
    /\ LET d == Head(toBuffer[b])
       IN /\ toBuffer' = [toBuffer EXCEPT ![b] = Tail(@)]
          /\ IF ~bufOpen[b] /\ d.t # "unregistered"
             THEN UNCHANGED <<bufSyntax, staleAccepted>>
             ELSE CASE d.t = "registered" ->
                    /\ bufSyntax' = [bufSyntax EXCEPT ![b] = [EmptySyntax EXCEPT !.gen = d.gen, !.epoch = portEpoch]]
                    /\ UNCHANGED staleAccepted

                  [] d.t = "unregistered" ->
                    /\ bufSyntax' = [bufSyntax EXCEPT ![b] = EmptySyntax]
                    /\ UNCHANGED staleAccepted

                  [] d.t = "parser_restarted" ->
                    /\ bufSyntax' = [bufSyntax EXCEPT ![b] =
                                        IF @.gen > 0
                                        THEN [@ EXCEPT !.epoch = d.epoch, !.ver = 0, !.settled = FALSE]
                                        ELSE @]
                    /\ UNCHANGED staleAccepted

                  [] d.t = "unavailable" ->
                    /\ IF bufSyntax[b].gen = d.gen
                       THEN bufSyntax' = [bufSyntax EXCEPT ![b] = [@ EXCEPT !.status = "unavailable", !.settled = FALSE]]
                       ELSE UNCHANGED bufSyntax
                    /\ UNCHANGED staleAccepted

                  [] d.t = "result" ->
                    LET cur   == bufSyntax[b]
                        valid == /\ d.gen = cur.gen
                                 /\ d.seq <= bufSeq[b]
                                 /\ d.seq >= cur.seq
                                 /\ d.epoch = cur.epoch
                                 /\ d.ver >= cur.ver
                    IN IF CheckVersionAndGen
                       THEN IF valid
                            THEN /\ bufSyntax' = [bufSyntax EXCEPT ![b] =
                                                    [status  |-> "valid",
                                                     gen     |-> d.gen,
                                                     epoch   |-> d.epoch,
                                                     ver     |-> d.ver,
                                                     seq     |-> d.seq,
                                                     settled |-> (d.kind = "complete")]]
                                 /\ UNCHANGED staleAccepted
                            ELSE UNCHANGED <<bufSyntax, staleAccepted>>
                       ELSE \* Bug mode: accept even if stale
                            /\ bufSyntax' = [bufSyntax EXCEPT ![b] =
                                                [status  |-> "valid",
                                                 gen     |-> d.gen,
                                                 epoch   |-> d.epoch,
                                                 ver     |-> d.ver,
                                                 seq     |-> d.seq,
                                                 settled |-> (d.kind = "complete")]]
                            /\ IF ~valid
                               THEN staleAccepted' = TRUE
                               ELSE UNCHANGED staleAccepted
    /\ UNCHANGED <<bufOpen, bufSeq, bufConfig, workerVars, channelVars, parserVars, boundVars,
                   otherDisabledOnBudget, budgetCausedRestart, disabledReplayedOnRestart,
                   closedReplayedAfterClose, closedIds>>

-----------------------------------------------------------------------------
(* Next-state relation and fairness *)

Quiescent ==
    /\ portAlive
    /\ toParser = <<>>
    /\ fromParser = <<>>
    /\ inFlight = <<>>
    /\ schedActive = 0
    /\ schedQueue = <<>>
    /\ pendingReqs = {}
    /\ \A b \in Buffers :
          /\ toBuffer[b] = <<>>
          /\ (bufOpen[b] /\ reg[b].present /\ reg[b].phase # "syntax_off") =>
                (reg[b].phase = "idle" /\ ~reg[b].forceFull /\ reg[b].syncedSeq = bufSeq[b])
    /\ UNCHANGED vars

Next ==
    \/ \E b \in Buffers, cfg \in {1, 2} : OpenOrRegisterBuffer(b, cfg)
    \/ \E b \in Buffers : BufferEdit(b)
    \/ \E b \in Buffers : BufferSnapshotReply(b)
    \/ \E b \in Buffers : CloseOrEvictBuffer(b)
    \/ \E g \in GrammarSet : WorkerConfigureGrammar(g)
    \/ \E b \in Buffers : EnqueueRequest(b)
    \/ \E b \in Buffers : FlushReadyRequests(b)
    \/ ParserHandleSetup
    \/ CrashOnBadGrammar
    \/ ParserParseComplete
    \/ ParserParseBudgetExceeded
    \/ ParserStaleEdit
    \/ ParserHandleCloseBuffer
    \/ ParserHandleRequest
    \/ ParserHandleBarrier
    \/ WorkerRecvFromPort
    \/ RandomParserFailure
    \/ WorkerScheduledRestart
    \/ WorkerManualRestart
    \/ \E b \in Buffers : BufferRecvSyntax(b)
    \/ Quiescent

Fairness ==
    /\ \A b \in Buffers : WF_vars(BufferSnapshotReply(b))
    /\ \A b \in Buffers : WF_vars(FlushReadyRequests(b))
    /\ \A b \in Buffers : WF_vars(BufferRecvSyntax(b))
    /\ WF_vars(ParserHandleSetup)
    /\ WF_vars(CrashOnBadGrammar)
    /\ WF_vars(ParserParseComplete)
    /\ WF_vars(ParserHandleCloseBuffer)
    /\ WF_vars(ParserHandleRequest)
    /\ WF_vars(ParserHandleBarrier)
    /\ WF_vars(WorkerRecvFromPort)
    /\ WF_vars(WorkerScheduledRestart)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* Safety invariants *)

TypeOK ==
    /\ bufOpen \in [Buffers -> BOOLEAN]
    /\ bufSeq \in [Buffers -> 0..MaxEdits]
    /\ bufConfig \in [Buffers -> {1, 2}]
    /\ portAlive \in BOOLEAN
    /\ portRestartPending \in BOOLEAN
    /\ portEpoch \in 1..(MaxCrashes + Cardinality(CrashingGrammars) + MaxManualRestarts + 2)
    /\ workerSetup \subseteq GrammarSet
    /\ triedGrammars \subseteq GrammarSet
    /\ nextBufId \in 1..(MaxBufIds + 1)
    /\ nextGen \in 1..(MaxRegs + 2)
    /\ schedActive \in Buffers \cup {0}
    /\ \A i \in 1..Len(schedQueue) : schedQueue[i] \in Buffers
    /\ regOps \in 0..MaxRegs
    /\ edits \in 0..MaxEdits
    /\ crashes \in 0..MaxCrashes
    /\ budgetStops \in 0..MaxBudgetStops
    /\ staleEdits \in 0..MaxStaleEdits
    /\ manualRestarts \in 0..MaxManualRestarts
    /\ reqCount \in 0..MaxRequests
    /\ closeOps \in 0..MaxCloses
    /\ parserGrammars \subseteq GrammarSet
    /\ staleAccepted \in BOOLEAN
    /\ otherDisabledOnBudget \in BOOLEAN
    /\ budgetCausedRestart \in BOOLEAN
    /\ disabledReplayedOnRestart \in BOOLEAN
    /\ closedReplayedAfterClose \in BOOLEAN
    /\ \A b \in Buffers :
          /\ bufSyntax[b].status \in {"none", "valid", "unavailable"}
          /\ (reg[b].present => reg[b].phase \in {"idle", "awaiting_snapshot", "parsing", "syntax_off"})

\* No stale generation, stale version, or future sequence is ever delivered or accepted as current syntax.
NoStaleVersionDelivered ==
    /\ ~staleAccepted
    /\ \A b \in Buffers :
          (bufOpen[b] /\ bufSyntax[b].status = "valid") =>
              /\ bufSyntax[b].seq <= bufSeq[b]
              /\ (toBuffer[b] = <<>> => (reg[b].present /\ bufSyntax[b].gen = reg[b].gen))

\* A per-parse budget_exceeded disables only the offending buffer, keeps the worker Port alive, leaves other buffers intact, and keeps disabled buffers out of automatic scheduling/restart replay.
BudgetStopIsolatesOffendingBuffer ==
    /\ ~otherDisabledOnBudget
    /\ ~budgetCausedRestart
    /\ ~disabledReplayedOnRestart
    /\ \A b \in Buffers :
          (reg[b].present /\ reg[b].phase = "syntax_off") =>
              /\ schedActive # b
              /\ ~InSeq(b, schedQueue)

\* InFlight barrier IDs match the exact FIFO concatenation of barriers in fromParser and toParser, and no active/queued admission remains when the Port is closed.
InFlightConsistentWithChannel ==
    /\ InFlightBarrierIds(inFlight) = BarrierIdsInSeq(fromParser, "barrier_resp") \o BarrierIdsInSeq(toParser, "barrier")
    /\ (~portAlive) => (inFlight = <<>> /\ toParser = <<>> /\ fromParser = <<>> /\ schedActive = 0 /\ schedQueue = <<>>)
    /\ schedActive # 0 => (reg[schedActive].present /\ reg[schedActive].phase \in {"awaiting_snapshot", "parsing"})

\* A closed/unregistered buffer is never scheduled, never replayed on restart, and never has a parse queued unless its close_buffer is still queued behind it.
NoClosedBufferReplayed ==
    /\ ~closedReplayedAfterClose
    /\ \A b \in Buffers :
          (~bufOpen[b] \/ ~reg[b].present) =>
              /\ schedActive # b
              /\ ~InSeq(b, schedQueue)
    /\ \A i \in 1..Len(toParser) :
          toParser[i].t = "parse" =>
              LET pid == toParser[i].bufId
                  b   == ResolveBufId(reg, pid)
              IN \/ (b # 0 /\ reg[b].present /\ bufOpen[b])
                 \/ (pid \in closedIds /\ \E j \in (i + 1)..Len(toParser) : toParser[j].t = "close_buffer" /\ toParser[j].bufId = pid)

-----------------------------------------------------------------------------
(* Liveness property *)

\* Under fair scheduling once crashes/edits stop, every open syntax-enabled buffer converges to its current sequence, all requests settle, and InFlight drains.
EventualSync ==
    <>[] ( /\ portAlive
           /\ toParser = <<>>
           /\ fromParser = <<>>
           /\ inFlight = <<>>
           /\ schedActive = 0
           /\ schedQueue = <<>>
           /\ pendingReqs = {}
           /\ \A b \in Buffers :
                 (bufOpen[b] /\ reg[b].present /\ reg[b].phase # "syntax_off") =>
                     /\ reg[b].phase = "idle"
                     /\ ~reg[b].forceFull
                     /\ reg[b].syncedSeq = bufSeq[b]
                     /\ bufSyntax[b].status = "valid"
                     /\ bufSyntax[b].gen = reg[b].gen
                     /\ bufSyntax[b].seq = bufSeq[b]
                     /\ bufSyntax[b].settled )

=============================================================================
