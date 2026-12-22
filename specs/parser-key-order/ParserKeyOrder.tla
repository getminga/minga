--------------------------- MODULE ParserKeyOrder ---------------------------
\* First-principles TLA+ specification of Minga's non-blocking Editor <-> Parser / LSP request-ordering and version-correlation contract.
\*
\* Covers parser-backed motions and selections, indentation, document symbols, LSP navigation, operator-pending waits, nested macro and dot-repeat replay, multi-round queries, undo/redo with version reuse, buffer switching and closing, picker scope targeting, Ctrl-G, timeouts, and restarts.
\*
\* A complete syntax ancestor chain is one parser request and uses the single-reply parser_motion fence. The multi_query actions still exercise counted match operators and reindent, which can need several replies at a consistent revision.
\*
\* The main config and checks/*.cfg verify the non-blocking contract. The configs in bugs/ switch off parts of it to reproduce historical bugs and rejected designs; they must fail for the rule each config names.
\*
\* Action-to-code map (sources.txt lists every file named here):
\*   FrontendSend: docs/PROTOCOL.md (key_press 0x01, input_barrier 0x5E); lib/minga_editor/frontend/protocol.ex; lib/minga_editor/frontend/manager/output_handler.ex
\*   EditorReceive, EditorCancel: lib/minga_editor.ex (handle_info {:minga_input, {:key_press, ...}}); lib/minga_editor/input/router.ex; lib/minga_editor/input/ordered.ex (admit, admit_behind_wait, drain); lib/minga_editor/input/target.ex (focus, capture, current?, text_target); lib/minga_editor/mouse/target/text.ex; lib/minga_editor/input/interrupt.ex; lib/minga_editor/input/clipboard_paste.ex; lib/minga_editor/state/interaction.ex; lib/minga_editor/key_dispatch.ex
\*   EditorDispatch, ExpandMacro: lib/minga_editor/key_dispatch.ex; lib/minga_editor/input/ordered.ex (complete, replay_step, continue_replay, after_replay); lib/minga_editor/input/text_commit.ex; lib/minga_editor/macro_replay.ex; lib/minga_editor/change_tracking.ex; lib/minga/config/advice.ex (on_completion); lib/minga_editor/commands/macros.ex; lib/minga_editor/commands/operators.ex
\*   Parser request paths (parser_motion, op_wait, indent, multi_query, picker): lib/minga_editor/input/parser_query.ex (origin, file_origin, ask, step); lib/minga_editor/state/parser.ex; lib/minga_editor/commands.ex (goto_textobject); lib/minga_editor/commands/operators.ex; lib/minga_editor/commands/helpers.ex (apply_operator_motion, query_text_object, query_match_range); lib/minga_editor/commands/movement.ex; lib/minga_editor/commands/editing.ex (open_indented_line); lib/minga_editor/commands/visual.ex; lib/minga_editor/syntax_selection.ex (ranges, first_child); lib/minga_editor/indent.ex (request_line, reindent); lib/minga_editor/ui/picker/symbol_source.ex (open); lib/minga_editor/picker_ui.ex (Ordered.picker_failed); lib/minga/parser/manager.ex; lib/minga/parser/worker.ex; lib/minga/parser/protocol.ex
\*   LSP request paths (lsp_nav): lib/minga_editor/commands/lsp.ex; lib/minga_editor/lsp_actions.ex (goto_definition, peek_definition, find_references, send_navigation_request); lib/minga_editor/completion_handling.ex; lib/minga_editor/completion_trigger.ex; lib/minga/lsp/client/metadata.ex; lib/minga/lsp/document_context.ex; lib/minga/buffer/cursor_context.ex
\*   ParseSyncStep: lib/minga/parser/parse_sync.ex (request_snapshot, apply_snapshot, snapshot_commands), lib/minga/buffer/sync_snapshot.ex, lib/minga/parser/buffer_registration.ex (snapshot_cursor), lib/minga/parser/buffer_registry.ex (next_parse_version); rust/minga-parser/src/port.rs (ParserRuntime::dispatch_command SetLanguage, handle_parse_buffer, handle_edit_buffer). ParserRuntime owns the buffer slots and trees; the BEAM tracks which ChangeLog sequence each parse attempt represents.
\*   ParserAnswer (BEAM send fence): lib/minga/parser/request_state.ex (satisfy_fence); lib/minga/parser/request_handler.ex (handle_snapshot, flush_ready, emit_or_reject_request, emit_request); lib/minga/parser/buffer_registration.ex (synchronized?, completed_correlation); lib/minga/parser/port_lifecycle.ex (write_unit). Settling at a newer sequence releases the wait, but writing a request requires the exact completed sequence.
\*   ParserAnswer (Port execution): rust/minga-parser/src/port.rs (ParserRuntime::run_packet, dispatch_command, handle_request_indent, handle_ancestor_chain, activate_tree) runs commands in FIFO order against the slot's usable tree and returns a request ID, not a revision. The Port does not enforce CheckParserFence.
\*   ParserAnswer (BEAM reply fence): lib/minga/parser/event_router.ex (complete_head_request) matches the request ID and recorded lib/minga/parser/event_correlation.ex tree at the lib/minga/parser/in_flight.ex head. lib/minga/parser/request_handler.ex (complete_result, live_result) checks the original buffer and current tree via lib/minga/parser/buffer_registration.ex (current_tree?) and the live sequence in lib/minga/buffer/render_revision.ex (read).
\*   ParserDropReply: model-only lost-reply fault; see EditorTimeout for recovery.
\*   ServerRestart: lib/minga/parser/worker.ex (handle_parser_failure, handle_manual_restart); lib/minga/parser/parse_sync.ex (port_lost, restart_pumps); lib/minga/parser/port_lifecycle.ex (reset_units, fail_pending, attempt_restart, manual_restart); rust/minga-parser/src/main.rs (main starts a new ParserRuntime); mix/compilers/minga_rust_parser.ex builds the binary.
\*   LspSyncStep, LspAnswer: lib/minga/lsp/sync_server.ex; lib/minga/lsp/client.ex; lib/minga/lsp/client/metadata.ex; lib/minga/lsp/client/open_document.ex; lib/minga/lsp/document_context.ex
\*   EditorAnswer, EditorTimeout: lib/minga_editor/input/parser_query.ex (response, timeout, current?); lib/minga_editor/input/ordered.ex (expire, complete, observe_focus); lib/minga_editor/state/interaction.ex; lib/minga/config/advice.ex; lib/minga/parser/worker.ex; lib/minga/parser/request_handler.ex; lib/minga_editor/handlers/lsp_event_handler.ex (response_current?, signature_help_current?, completion_resolve_current?); lib/minga_editor/completion_handling.ex; lib/minga_editor/completion_trigger.ex; lib/minga/buffer/cursor_context.ex; lib/minga/lsp/document_context.ex; lib/minga_editor/state/lsp.ex; lib/minga_editor/state/lsp/pending_requests.ex
\*   ApplyEdit, Undo, Redo, ExternalEdit, ExternalRestore: lib/minga/buffer/process.ex (restore_candidate, record_installed, request_sync_snapshot, sync_revision); lib/minga/buffer/save_state.ex (restore_version); lib/minga/buffer/change_log.ex; lib/minga/buffer/sync_snapshot.ex; lib/minga/buffer/text_snapshot.ex
\*   SwitchBuffer, CloseBuffer: lib/minga_editor/input/ordered.ex (observe_focus, target_failed, picker_failed); lib/minga_editor/input/target.ex (closed?); lib/minga_editor/picker_ui.ex; lib/minga_editor/commands/buffer_management.ex (next_buffer, prev_buffer, switch_to_buffer, kill_active_tab, restore_after_last_buffer); lib/minga_editor/buffer_activation.ex (activate); lib/minga_editor/handlers/buffer_registry.ex (close_if_clean, remove_retired_buffer, retire_dead_buffer); lib/minga/parser/buffer_lifecycle.ex; lib/minga/parser/request_handler.ex (fail_buffer); lib/minga_editor/state/lsp/pending_requests.ex (retire_buffer)
\*     On parser buffer close, rust/minga-parser/src/port.rs (ParserRuntime::dispatch_command CloseBuffer) removes the slot. A later request with no usable tree cannot return a tree result; a later edit with no slot requests a full reparse without recreating the slot.

EXTENDS Naturals, Sequences, FiniteSets

CONSTANTS
    Buffers,               \* set of buffer IDs, e.g. {1, 2}
    AllowedKeys,           \* subset of AllKeyKinds enabled for FrontendSend
    MacroOuterChoices,     \* set of 2-step sequences for outer macro expansion
    MacroInnerBody,        \* 2-step sequence for inner nested macro expansion
    MaxInputs,             \* maximum physical inputs sent by frontend
    MaxExternalEdits,      \* maximum external edits or restores
    MaxRestarts,           \* maximum parser restarts
    MaxDrops,              \* maximum dropped parser replies, including a lost indent reply
    MaxCloses,             \* maximum buffer closes
    MaxSwitches,           \* maximum buffer switches
    MaxFaults,             \* shared total budget across external edits/restores, restarts, drops, closes, and switches
    MaxMacros,             \* maximum outer macro keys sent by frontend
    BlockingParserCalls,   \* TRUE: reintroduce synchronous parser calls that block EditorReceive
    BlockingLspCalls,      \* TRUE: synchronous blocking on LSP requests disables EditorReceive (rejected synchronous-LSP fix)
    QueueBehindWait,       \* TRUE: Editor queues later keys while a request waits (FALSE: NoOrdering / TodayLSP bug)
    ReplayAtHead,          \* TRUE: macro/dot-repeat keys expand at head of pending (FALSE: tail bug)
    FrontendBarrierOnly,   \* TRUE: frontend input_barrier holds typed keys while macros run unqueued inside Editor
    CorrelationMode,       \* Editor reply checks: "full_sequence", "version_only" (undo can restore Buffer.version), or "none"
    LspFencedWithSync,     \* TRUE: LSP client fences requests against OpenDocument.buffer_sequence (FALSE: Client.request bug)
    MultiRoundConsistent,  \* TRUE: multi-round queries require consistent sequence across rounds
    CheckParserFence,      \* TRUE: parser worker fences requests behind ParseSync for required_sequence
    FenceQueuedTargets,    \* TRUE: queued/expanded items carry target buffer/epoch/scope and retire on switch/close/failed picker
    TimeoutEnabled         \* TRUE: Editor request timeouts recover from dropped/hung replies

ASSUME Buffers # {}
ASSUME 1 \in Buffers
ASSUME CorrelationMode \in {"full_sequence", "version_only", "none"}
ASSUME BlockingParserCalls \in BOOLEAN
ASSUME BlockingLspCalls \in BOOLEAN
ASSUME QueueBehindWait \in BOOLEAN
ASSUME ReplayAtHead \in BOOLEAN
ASSUME FrontendBarrierOnly \in BOOLEAN
ASSUME LspFencedWithSync \in BOOLEAN
ASSUME MultiRoundConsistent \in BOOLEAN
ASSUME CheckParserFence \in BOOLEAN
ASSUME FenceQueuedTargets \in BOOLEAN
ASSUME TimeoutEnabled \in BOOLEAN

AllKeyKinds == {
    "edit",
    "undo",
    "redo",
    "parser_motion",
    "op_wait",
    "indent",
    "multi_query",
    "picker",
    "lsp_nav",
    "macro",
    "cancel"
}

DefaultMacroOuter == {<<"macro_inner", "edit">>}
PickerMacroOuter == {<<"picker", "edit">>}
FullMacroOuter == PickerMacroOuter \cup {
    <<"macro_inner", "edit">>,
    <<"op_wait", "edit">>,
    <<"indent", "edit">>,
    <<"multi_query", "edit">>,
    <<"lsp_nav", "edit">>
}
DefaultMacroInner == <<"parser_motion", "edit">>

CoreKeys == {"edit", "undo", "parser_motion", "op_wait", "lsp_nav", "macro", "cancel"}
Range2(s) == {s[1].id, s[2].id}

IndentPickerLspWaitKeys == {"edit", "op_wait", "indent", "lsp_nav"}
IndentPickerLspPickKeys == {"edit", "picker", "lsp_nav", "cancel"}
IndentPickerMultiKeys == {"edit", "op_wait", "indent", "picker", "multi_query", "cancel"}
MacroCrossKeys == {"edit", "macro", "cancel"}
PickerMacroKeys == {"edit", "macro"}
IndentEditKeys == {"edit", "indent"}
LspEditKeys == {"edit", "lsp_nav"}
MacroOpsKeys == {"edit", "parser_motion", "op_wait", "indent", "picker", "macro", "cancel"}
ThreeInputKeys == {"edit", "parser_motion", "op_wait", "cancel"}
LspUndoKeys == {"edit", "undo", "redo", "lsp_nav"}
MultiFaultKeys == {"edit", "undo", "redo", "multi_query", "lsp_nav"}
ParserFaultKeys == {"edit", "parser_motion", "multi_query", "cancel"}
IndentPickerKeys == {"edit", "op_wait", "indent", "picker", "cancel"}

ParserRequestKinds == {"parser_motion", "op_wait", "indent", "multi_query", "picker"}
RequestKinds == ParserRequestKinds \cup {"lsp_nav"}

NoWait == [
    active |-> FALSE,
    id |-> <<>>,
    rid |-> 0,
    kind |-> "parser_motion",
    buf |-> 1,
    originVersion |-> 0,
    originSeq |-> 0,
    originContent |-> 0,
    originCursor |-> 0,
    originScope |-> "editor",
    focusEpoch |-> 0,
    round |-> 1,
    round1EvalSeq |-> 0,
    round1EvalContent |-> 0
]

VARIABLES
    typed,          \* physical inputs sent by frontend so far (0..MaxInputs)
    expectedLeaves, \* exact set of causal leaf IDs expected to settle in log
    chan,           \* FIFO sequence of [id, kind] from frontend to Editor
    hold,           \* FrontendBarrierOnly: frontend waits for EditorEcho
    editorBlocked,  \* BlockingParserCalls / BlockingLspCalls: Editor GenServer blocked inside synchronous call
    pending,        \* Editor queue of input items with target identity and a fixed body for macro invocations
    waiting,        \* current head request gating pending (or NoWait)
    inFlight,       \* all unsettled Editor requests (1 under QueueBehindWait, >= 0 without it)
    parserReqs,     \* requests at the parser worker
    parserTree,     \* [b \in Buffers |-> [seq, content, valid]]
    lspSyncQ,       \* [b \in Buffers |-> FIFO of [seq, content]]
    lspDoc,         \* [b \in Buffers |-> [seq, content]]
    lspReqs,        \* requests at the LSP client/server
    answers,        \* replies delivered to Editor mailbox
    nextRid,        \* monotonic request ID
    nextContent,    \* monotonic buffer content identity (only fresh edits allocate; undo/redo reuse)
    nextCursor,     \* monotonic cursor position identity on motions/user-edits
    buf,            \* [b \in Buffers |-> [open, content, version, nextVersion, sequence, cursor, undo, redo]]
    activeBuf,      \* active buffer ID or 0 when none open
    focusEpoch,     \* incremented on buffer switch or close changing active buffer
    uiScope,        \* "editor" or "picker"
    log,            \* ordered sequence of settled key entries
    extEdits,       \* external edits/restores taken
    restarts,       \* parser restarts taken
    drops,          \* dropped parser replies taken
    closes,         \* buffer closes taken
    switches,       \* buffer switches taken
    macros          \* outer macro keys sent

vars == <<
    typed, expectedLeaves, chan, hold, editorBlocked, pending, waiting, inFlight,
    parserReqs, parserTree, lspSyncQ, lspDoc, lspReqs, answers,
    nextRid, nextContent, nextCursor, buf, activeBuf, focusEpoch,
    uiScope, log, extEdits, restarts, drops, closes, switches, macros
>>

----------------------------------------------------------------------------
(* Helpers *)

RECURSIVE LexLess(_, _)
LexLess(a, b) ==
    IF a = <<>> THEN b # <<>>
    ELSE IF b = <<>> THEN FALSE
    ELSE IF Head(a) < Head(b) THEN TRUE
    ELSE IF Head(a) > Head(b) THEN FALSE
    ELSE LexLess(Tail(a), Tail(b))

Range(s) == {s[i] : i \in 1..Len(s)}

Entry(id, kind, outcome, oBuf, oEpoch, oSeq, oCont, oCur, oScope, eSeq, eCont, r1Seq, r1Cont, cBuf, cEpoch, cSeq, cCont, cCur, cScope) ==
    [
        id |-> id,
        kind |-> kind,
        outcome |-> outcome,
        originBuf |-> oBuf,
        originEpoch |-> oEpoch,
        originSeq |-> oSeq,
        originContent |-> oCont,
        originCursor |-> oCur,
        originScope |-> oScope,
        evalSeq |-> eSeq,
        evalContent |-> eCont,
        round1EvalSeq |-> r1Seq,
        round1EvalContent |-> r1Cont,
        commitBuf |-> cBuf,
        commitEpoch |-> cEpoch,
        commitSeq |-> cSeq,
        commitContent |-> cCont,
        commitCursor |-> cCur,
        commitScope |-> cScope
    ]

WaitStaleEntry(w, outcome, cBuf, cEpoch, cSeq, cCont, cCur, cScope) ==
    Entry(w.id, w.kind, outcome,
          w.buf, w.focusEpoch, w.originSeq, w.originContent, w.originCursor, w.originScope,
          0, 0, w.round1EvalSeq, w.round1EvalContent,
          cBuf, cEpoch, cSeq, cCont, cCur, cScope)

EventEntry(ev, outcome, cBuf, cEpoch, cScope) ==
    Entry(ev.id, ev.kind, outcome,
          ev.targetBuf, ev.targetEpoch, 0, 0, 0, ev.targetScope,
          0, 0, 0, 0,
          cBuf, cEpoch, 0, 0, 0, cScope)

PendingEntriesWithOutcome(items, outcome, cBuf, cEpoch, cScope) ==
    [k \in 1..Len(items) |-> EventEntry(items[k], outcome, cBuf, cEpoch, cScope)]

PushUndo(bRec) ==
    [version |-> bRec.version, content |-> bRec.content, cursor |-> bRec.cursor]

ForwardEditBuf(bRec, newCursor) ==
    [bRec EXCEPT
        !.undo = Append(@, PushUndo(bRec)),
        !.redo = <<>>,
        !.version = bRec.nextVersion,
        !.nextVersion = @ + 1,
        !.content = nextContent,
        !.sequence = @ + 1,
        !.cursor = newCursor]

CanUndo(bRec) == Len(bRec.undo) > 0
TopUndo(bRec) == bRec.undo[Len(bRec.undo)]
PopUndo(bRec) == SubSeq(bRec.undo, 1, Len(bRec.undo) - 1)

UndoBuf(bRec) ==
    LET prev == TopUndo(bRec) IN
    [bRec EXCEPT
        !.undo = PopUndo(bRec),
        !.redo = Append(@, PushUndo(bRec)),
        !.version = prev.version,
        !.content = prev.content,
        !.cursor = prev.cursor,
        !.sequence = @ + 1]

CanRedo(bRec) == Len(bRec.redo) > 0
TopRedo(bRec) == bRec.redo[Len(bRec.redo)]
PopRedo(bRec) == SubSeq(bRec.redo, 1, Len(bRec.redo) - 1)

RedoBuf(bRec) ==
    LET nxt == TopRedo(bRec) IN
    [bRec EXCEPT
        !.undo = Append(@, PushUndo(bRec)),
        !.redo = PopRedo(bRec),
        !.version = nxt.version,
        !.content = nxt.content,
        !.cursor = nxt.cursor,
        !.sequence = @ + 1]

BufferOpenAndFocused == activeBuf # 0 /\ buf[activeBuf].open

NextScopeAfter(s, kind) ==
    IF s = "editor" /\ kind = "picker" THEN "picker"
    ELSE IF s = "picker" /\ kind # "edit" THEN "editor"
    ELSE s

InnerSteps(kind) ==
    IF kind = "macro_inner" THEN MacroInnerBody ELSE <<>>

\* A macro in editor scope has the same projected effect before and after expansion.
\* In picker scope the same key is picker input, so its body does not run.
RECURSIVE ScopeAfter(_, _, _)
ScopeAfter(s, kind, steps) ==
    IF s = "editor" /\ steps # <<>>
    THEN LET first == ScopeAfter(s, steps[1], InnerSteps(steps[1]))
         IN ScopeAfter(first, steps[2], InnerSteps(steps[2]))
    ELSE NextScopeAfter(s, kind)

TargetMatches(ev, scope) ==
    IF FenceQueuedTargets THEN
        /\ ev.targetBuf = activeBuf
        /\ ev.targetEpoch = focusEpoch
        /\ ev.targetScope = scope
        /\ (ev.targetBuf # 0 => buf[ev.targetBuf].open)
    ELSE
        TRUE

RECURSIVE FoldScope(_, _)
FoldScope(s, q) ==
    IF q = <<>> THEN s
    ELSE LET ev == Head(q)
             next == IF TargetMatches(ev, s) THEN ScopeAfter(s, ev.kind, ev.steps) ELSE s
         IN FoldScope(next, Tail(q))

PendingTailScope ==
    LET startScope == IF waiting.active /\ waiting.kind = "picker" THEN "picker" ELSE uiScope
    IN FoldScope(startScope, pending)

PendingItem(id, kind, steps, b, epoch, scope) ==
    [id |-> id, kind |-> kind, steps |-> steps, targetBuf |-> b, targetEpoch |-> epoch, targetScope |-> scope]

AliveAndFocused(w) ==
    /\ activeBuf = w.buf
    /\ activeBuf # 0
    /\ buf[w.buf].open
    /\ focusEpoch = w.focusEpoch
    /\ uiScope = w.originScope

SnapshotMatches(w) ==
    IF CorrelationMode = "full_sequence" THEN
        /\ AliveAndFocused(w)
        /\ buf[w.buf].sequence = w.originSeq
        /\ buf[w.buf].version = w.originVersion
        /\ buf[w.buf].cursor = w.originCursor
    ELSE IF CorrelationMode = "version_only" THEN
        /\ AliveAndFocused(w)
        /\ buf[w.buf].version = w.originVersion
        /\ buf[w.buf].cursor = w.originCursor
    ELSE
        /\ activeBuf = w.buf
        /\ activeBuf # 0
        /\ buf[w.buf].open

IsBlockingKind(kind) ==
    (BlockingParserCalls /\ kind \in ParserRequestKinds) \/ (BlockingLspCalls /\ kind = "lsp_nav")

MakeMacroItems(ev) ==
    LET steps == ev.steps
        s1 == ev.targetScope
        s2 == ScopeAfter(s1, steps[1], InnerSteps(steps[1]))
    IN [i \in 1..2 |-> PendingItem(Append(ev.id, i), steps[i], InnerSteps(steps[i]),
                                   ev.targetBuf, ev.targetEpoch, IF i = 1 THEN s1 ELSE s2)]

IsFromMacro(item, rootIdx) ==
    /\ item.id[1] = rootIdx
    /\ Len(item.id) >= 2

AbortMacroInQueue(q, rootIdx) ==
    IF q = <<>> THEN <<>> ELSE SelectSeq(q, LAMBDA item : IsFromMacro(item, rootIdx))

KeepOutsideMacro(q, rootIdx) ==
    IF q = <<>> THEN <<>> ELSE SelectSeq(q, LAMBDA item : ~IsFromMacro(item, rootIdx))

MaybeAbortMacroLog(q, keyId, baseLog, cBuf, cEpoch, cScope) ==
    IF Len(keyId) >= 2
    THEN LET aborted == AbortMacroInQueue(q, keyId[1])
         IN <<KeepOutsideMacro(q, keyId[1]), baseLog \o PendingEntriesWithOutcome(aborted, "aborted", cBuf, cEpoch, cScope)>>
    ELSE <<q, baseLog>>

ClearWaitFor(rid) ==
    IF waiting.active /\ waiting.rid = rid THEN NoWait ELSE waiting

RemainingBlocked(remInFlight) ==
    \E r \in remInFlight : IsBlockingKind(r.kind)

OpenBuffers == {b \in Buffers : buf[b].open}

TotalFaults == extEdits + restarts + drops + closes + switches

LspEnabled ==
    \/ "lsp_nav" \in AllowedKeys
    \/ /\ "macro" \in AllowedKeys
       /\ \E steps \in MacroOuterChoices :
             \/ "lsp_nav" \in Range(steps)
             \/ ("macro_inner" \in Range(steps) /\ "lsp_nav" \in Range(MacroInnerBody))

EnqueueLspSync(q, b, seq, content) ==
    IF LspEnabled
    THEN [q EXCEPT ![b] = Append(@, [seq |-> seq, content |-> content])]
    ELSE q

EditorBusy ==
    chan # <<>> \/ pending # <<>> \/ inFlight # {} \/ answers # {} \/ waiting.active \/ hold \/ (\E b \in Buffers : lspSyncQ[b] # <<>>)

EditorIdle ==
    ~EditorBusy /\ ~editorBlocked

InitBuf == [
    open |-> TRUE,
    content |-> 0,
    version |-> 0,
    nextVersion |-> 1,
    sequence |-> 0,
    cursor |-> 0,
    undo |-> <<>>,
    redo |-> <<>>
]

----------------------------------------------------------------------------
(* Initial State *)

Init ==
    /\ typed = 0
    /\ expectedLeaves = {}
    /\ chan = <<>>
    /\ hold = FALSE
    /\ editorBlocked = FALSE
    /\ pending = <<>>
    /\ waiting = NoWait
    /\ inFlight = {}
    /\ parserReqs = {}
    /\ parserTree = [b \in Buffers |-> [seq |-> 0, content |-> 0, valid |-> TRUE]]
    /\ lspSyncQ = [b \in Buffers |-> <<>>]
    /\ lspDoc = [b \in Buffers |-> [seq |-> 0, content |-> 0]]
    /\ lspReqs = {}
    /\ answers = {}
    /\ nextRid = 1
    /\ nextContent = 1
    /\ nextCursor = 1
    /\ buf = [b \in Buffers |-> InitBuf]
    /\ activeBuf = 1
    /\ focusEpoch = 0
    /\ uiScope = "editor"
    /\ log = <<>>
    /\ extEdits = 0
    /\ restarts = 0
    /\ drops = 0
    /\ closes = 0
    /\ switches = 0
    /\ macros = 0

----------------------------------------------------------------------------
(* Frontend *)

FrontendSend ==
    /\ typed < MaxInputs
    /\ ~hold
    /\ \E k \in AllowedKeys :
        /\ (k = "macro") => (macros < MaxMacros)
        /\ (k \in {"undo", "redo", "cancel"}) => (typed > 0 \/ extEdits > 0)
        /\ chan' = Append(chan, [id |-> <<typed + 1>>, kind |-> k])
        /\ typed' = typed + 1
        /\ expectedLeaves' = expectedLeaves \cup {<<typed + 1>>}
        /\ macros' = IF k = "macro" THEN macros + 1 ELSE macros
        /\ hold' = FrontendBarrierOnly
    /\ UNCHANGED <<editorBlocked, pending, waiting, inFlight, parserReqs, parserTree,
                   lspSyncQ, lspDoc, lspReqs, answers, nextRid, nextContent, nextCursor,
                   buf, activeBuf, focusEpoch, uiScope, log,
                   extEdits, restarts, drops, closes, switches>>

----------------------------------------------------------------------------
(* Editor input admission and interrupt *)

EditorReceiveQueue ==
    /\ ~editorBlocked
    /\ chan # <<>>
    /\ ~(Head(chan).kind = "cancel" /\ waiting.active)
    \* No action changes a recorded body while its invocation is queued. Choose it
    \* at admission so later inputs can use it without waiting for ExpandMacro.
    /\ LET ev == Head(chan)
           scope == PendingTailScope
           choices == IF ev.kind = "macro" THEN MacroOuterChoices ELSE {<<>>}
       IN \E steps \in choices :
             /\ pending' = Append(pending, PendingItem(ev.id, ev.kind, steps, activeBuf, focusEpoch, scope))
             /\ chan' = Tail(chan)
    /\ UNCHANGED <<typed, expectedLeaves, hold, editorBlocked, waiting, inFlight, parserReqs, parserTree,
                   lspSyncQ, lspDoc, lspReqs, answers, nextRid, nextContent, nextCursor,
                   buf, activeBuf, focusEpoch, uiScope, log,
                   extEdits, restarts, drops, closes, switches, macros>>

EditorReceiveCancel ==
    /\ ~editorBlocked
    /\ chan # <<>>
    /\ Head(chan).kind = "cancel" /\ waiting.active
    /\ LET ev == Head(chan)
           w == waiting
           curSeq == IF activeBuf # 0 THEN buf[activeBuf].sequence ELSE 0
           curCont == IF activeBuf # 0 THEN buf[activeBuf].content ELSE 0
           curCur == IF activeBuf # 0 THEN buf[activeBuf].cursor ELSE 0
           wEntry == WaitStaleEntry(w, "cancelled", activeBuf, focusEpoch, curSeq, curCont, curCur, "editor")
           qEntries == PendingEntriesWithOutcome(pending, "cancelled", activeBuf, focusEpoch, "editor")
           cEntry == Entry(ev.id, "cancel", "cancelled",
                           activeBuf, focusEpoch, curSeq, curCont, curCur, uiScope,
                           0, 0, 0, 0,
                           activeBuf, focusEpoch, curSeq, curCont, curCur, "editor")
       IN /\ chan' = Tail(chan)
          /\ waiting' = NoWait
          /\ inFlight' = inFlight \ {w}
          /\ pending' = <<>>
          /\ log' = log \o <<wEntry>> \o qEntries \o <<cEntry>>
          /\ uiScope' = "editor"
    /\ UNCHANGED <<typed, expectedLeaves, hold, editorBlocked, parserReqs, parserTree,
                   lspSyncQ, lspDoc, lspReqs, answers, nextRid, nextContent, nextCursor,
                   buf, activeBuf, focusEpoch, extEdits, restarts, drops, closes, switches, macros>>

EditorReceive == EditorReceiveQueue \/ EditorReceiveCancel

----------------------------------------------------------------------------
(* Editor command dispatch *)

RetireStaleQueued(ev) ==
    LET curSeq == IF activeBuf # 0 THEN buf[activeBuf].sequence ELSE 0
        curCont == IF activeBuf # 0 THEN buf[activeBuf].content ELSE 0
        curCur == IF activeBuf # 0 THEN buf[activeBuf].cursor ELSE 0
        entry == Entry(ev.id, ev.kind, "stale",
                       ev.targetBuf, ev.targetEpoch, 0, 0, 0, ev.targetScope,
                       0, 0, 0, 0,
                       activeBuf, focusEpoch, curSeq, curCont, curCur, uiScope)
        pair == MaybeAbortMacroLog(Tail(pending), ev.id, Append(log, entry), activeBuf, focusEpoch, uiScope)
    IN /\ pending' = pair[1]
       /\ log' = pair[2]
       /\ UNCHANGED <<typed, expectedLeaves, chan, hold, editorBlocked, waiting, inFlight, parserReqs, parserTree,
                      lspSyncQ, lspDoc, lspReqs, answers, nextRid, nextContent, nextCursor,
                      buf, activeBuf, focusEpoch, uiScope, extEdits, restarts, drops, closes, switches, macros>>

ExpandMacro(ev) ==
    /\ LET expanded == MakeMacroItems(ev) IN
       /\ pending' = IF ReplayAtHead
                     THEN expanded \o Tail(pending)
                     ELSE Tail(pending) \o expanded
       /\ expectedLeaves' = (expectedLeaves \ {ev.id}) \cup Range2(expanded)
    /\ UNCHANGED <<typed, chan, hold, editorBlocked, waiting, inFlight, parserReqs, parserTree,
                   lspSyncQ, lspDoc, lspReqs, answers, nextRid, nextContent, nextCursor,
                   buf, activeBuf, focusEpoch, uiScope, log,
                   extEdits, restarts, drops, closes, switches, macros>>

DispatchPickerInput(ev) ==
    LET b == activeBuf
        curSeq == IF b # 0 THEN buf[b].sequence ELSE 0
        curCont == IF b # 0 THEN buf[b].content ELSE 0
        curCur == IF b # 0 THEN buf[b].cursor ELSE 0
        entry == Entry(ev.id, ev.kind, "picker_input",
                       ev.targetBuf, ev.targetEpoch, curSeq, curCont, curCur, ev.targetScope,
                       0, 0, 0, 0,
                       b, focusEpoch, curSeq, curCont, curCur, uiScope)
    IN /\ pending' = Tail(pending)
       /\ log' = Append(log, entry)
       /\ uiScope' = IF ev.kind = "edit" THEN "picker" ELSE "editor"
       /\ UNCHANGED <<typed, expectedLeaves, chan, hold, editorBlocked, waiting, inFlight, parserReqs, parserTree,
                      lspSyncQ, lspDoc, lspReqs, answers, nextRid, nextContent, nextCursor,
                      buf, activeBuf, focusEpoch, extEdits, restarts, drops, closes, switches, macros>>

DispatchLocalCommand(ev) ==
    /\ pending' = Tail(pending)
    /\ IF ~BufferOpenAndFocused
       THEN
           /\ log' = Append(log, Entry(ev.id, ev.kind, IF ev.kind = "cancel" THEN "noop" ELSE "failed",
                                       ev.targetBuf, ev.targetEpoch, 0, 0, 0, ev.targetScope,
                                       0, 0, 0, 0,
                                       activeBuf, focusEpoch, 0, 0, 0, uiScope))
           /\ UNCHANGED <<nextContent, nextCursor, buf, lspSyncQ>>
       ELSE
           LET b == activeBuf
               bRec == buf[b]
           IN IF ev.kind = "edit"
              THEN
                  LET updated == ForwardEditBuf(bRec, nextCursor) IN
                  /\ buf' = [buf EXCEPT ![b] = updated]
                  /\ nextContent' = nextContent + 1
                  /\ nextCursor' = nextCursor + 1
                  /\ lspSyncQ' = EnqueueLspSync(lspSyncQ, b, updated.sequence, updated.content)
                  /\ log' = Append(log, Entry(ev.id, "edit", "edit",
                                              ev.targetBuf, ev.targetEpoch, bRec.sequence, bRec.content, bRec.cursor, ev.targetScope,
                                              0, 0, 0, 0,
                                              b, focusEpoch, bRec.sequence, bRec.content, bRec.cursor, uiScope))
              ELSE IF ev.kind = "undo"
              THEN
                  IF CanUndo(bRec)
                  THEN LET updated == UndoBuf(bRec) IN
                       /\ buf' = [buf EXCEPT ![b] = updated]
                       /\ lspSyncQ' = EnqueueLspSync(lspSyncQ, b, updated.sequence, updated.content)
                       /\ log' = Append(log, Entry(ev.id, "undo", "undo",
                                                   ev.targetBuf, ev.targetEpoch, bRec.sequence, bRec.content, bRec.cursor, ev.targetScope,
                                                   0, 0, 0, 0,
                                                   b, focusEpoch, bRec.sequence, bRec.content, bRec.cursor, uiScope))
                       /\ UNCHANGED <<nextContent, nextCursor>>
                  ELSE
                       /\ log' = Append(log, Entry(ev.id, "undo", "noop",
                                                   ev.targetBuf, ev.targetEpoch, bRec.sequence, bRec.content, bRec.cursor, ev.targetScope,
                                                   0, 0, 0, 0,
                                                   b, focusEpoch, bRec.sequence, bRec.content, bRec.cursor, uiScope))
                       /\ UNCHANGED <<nextContent, nextCursor, buf, lspSyncQ>>
              ELSE IF ev.kind = "redo"
              THEN
                  IF CanRedo(bRec)
                  THEN LET updated == RedoBuf(bRec) IN
                       /\ buf' = [buf EXCEPT ![b] = updated]
                       /\ lspSyncQ' = EnqueueLspSync(lspSyncQ, b, updated.sequence, updated.content)
                       /\ log' = Append(log, Entry(ev.id, "redo", "redo",
                                                   ev.targetBuf, ev.targetEpoch, bRec.sequence, bRec.content, bRec.cursor, ev.targetScope,
                                                   0, 0, 0, 0,
                                                   b, focusEpoch, bRec.sequence, bRec.content, bRec.cursor, uiScope))
                       /\ UNCHANGED <<nextContent, nextCursor>>
                  ELSE
                       /\ log' = Append(log, Entry(ev.id, "redo", "noop",
                                                   ev.targetBuf, ev.targetEpoch, bRec.sequence, bRec.content, bRec.cursor, ev.targetScope,
                                                   0, 0, 0, 0,
                                                   b, focusEpoch, bRec.sequence, bRec.content, bRec.cursor, uiScope))
                       /\ UNCHANGED <<nextContent, nextCursor, buf, lspSyncQ>>
              ELSE \* "cancel" when waiting is inactive
                  /\ log' = Append(log, Entry(ev.id, "cancel", "noop",
                                              ev.targetBuf, ev.targetEpoch, bRec.sequence, bRec.content, bRec.cursor, ev.targetScope,
                                              0, 0, 0, 0,
                                              b, focusEpoch, bRec.sequence, bRec.content, bRec.cursor, uiScope))
                  /\ UNCHANGED <<nextContent, nextCursor, buf, lspSyncQ>>
    /\ UNCHANGED <<typed, expectedLeaves, chan, hold, editorBlocked, waiting, inFlight, parserReqs, parserTree,
                   lspDoc, lspReqs, answers, nextRid, activeBuf, focusEpoch, uiScope,
                   extEdits, restarts, drops, closes, switches, macros>>

DispatchRequestCommand(ev) ==
    /\ IF ~BufferOpenAndFocused
       THEN
           LET entry == Entry(ev.id, ev.kind, "failed",
                              ev.targetBuf, ev.targetEpoch, 0, 0, 0, ev.targetScope,
                              0, 0, 0, 0,
                              activeBuf, focusEpoch, 0, 0, 0, uiScope)
               pair == MaybeAbortMacroLog(Tail(pending), ev.id, Append(log, entry), activeBuf, focusEpoch, uiScope)
           IN /\ pending' = pair[1]
              /\ log' = pair[2]
              /\ UNCHANGED <<editorBlocked, waiting, inFlight, parserReqs, lspReqs, nextRid>>
       ELSE
           LET b == activeBuf
               bRec == buf[b]
               rid == nextRid
               req == [
                   active |-> TRUE,
                   id |-> ev.id,
                   rid |-> rid,
                   kind |-> ev.kind,
                   buf |-> b,
                   originVersion |-> bRec.version,
                   originSeq |-> bRec.sequence,
                   originContent |-> bRec.content,
                   originCursor |-> bRec.cursor,
                   originScope |-> ev.targetScope,
                   focusEpoch |-> ev.targetEpoch,
                   round |-> 1,
                   round1EvalSeq |-> 0,
                   round1EvalContent |-> 0
               ]
               willWait == QueueBehindWait /\ ~FrontendBarrierOnly
               newInFlight == inFlight \cup {req}
           IN /\ pending' = Tail(pending)
              /\ nextRid' = nextRid + 1
              /\ inFlight' = newInFlight
              /\ waiting' = IF willWait THEN req ELSE waiting
              /\ editorBlocked' = RemainingBlocked(newInFlight)
              /\ IF ev.kind \in ParserRequestKinds
                 THEN /\ parserReqs' = parserReqs \cup {[rid |-> rid, buf |-> b, requiredSeq |-> bRec.sequence, round |-> 1]}
                      /\ UNCHANGED lspReqs
                 ELSE /\ lspReqs' = lspReqs \cup {[rid |-> rid, buf |-> b, originSeq |-> bRec.sequence, originContent |-> bRec.content, round |-> 1]}
                      /\ UNCHANGED parserReqs
              /\ UNCHANGED log
    /\ UNCHANGED <<typed, expectedLeaves, chan, hold, parserTree, lspSyncQ, lspDoc, answers,
                   nextContent, nextCursor, buf, activeBuf, focusEpoch, uiScope,
                   extEdits, restarts, drops, closes, switches, macros>>

EditorDispatch ==
    /\ pending # <<>>
    /\ ~waiting.active
    /\ ~editorBlocked
    /\ LET ev == Head(pending) IN
       IF ~TargetMatches(ev, uiScope)
       THEN RetireStaleQueued(ev)
       ELSE IF uiScope = "picker"
       THEN DispatchPickerInput(ev)
       ELSE IF ev.kind \in {"macro", "macro_inner"}
       THEN ExpandMacro(ev)
       ELSE IF ev.kind \in RequestKinds
       THEN DispatchRequestCommand(ev)
       ELSE DispatchLocalCommand(ev)

----------------------------------------------------------------------------
(* Editor receives async response or timeout *)

ResolveFailedOrStale(w, outcome) ==
    LET curSeq == IF activeBuf # 0 THEN buf[activeBuf].sequence ELSE 0
        curCont == IF activeBuf # 0 THEN buf[activeBuf].content ELSE 0
        curCur == IF activeBuf # 0 THEN buf[activeBuf].cursor ELSE 0
        entry == WaitStaleEntry(w, outcome, activeBuf, focusEpoch, curSeq, curCont, curCur, uiScope)
        pair == MaybeAbortMacroLog(pending, w.id, Append(log, entry), activeBuf, focusEpoch, uiScope)
        nextInFlight == inFlight \ {w}
    IN /\ inFlight' = nextInFlight
       /\ waiting' = ClearWaitFor(w.rid)
       /\ editorBlocked' = RemainingBlocked(nextInFlight)
       /\ pending' = pair[1]
       /\ log' = pair[2]
       /\ UNCHANGED <<nextContent, nextCursor, buf, lspSyncQ, uiScope, parserReqs, nextRid>>

ApplyIndentFallback(w) ==
    LET b == w.buf
        bRec == buf[b]
        updated == ForwardEditBuf(bRec, nextCursor)
        entry == Entry(w.id, "indent", "fallback",
                       b, w.focusEpoch, w.originSeq, w.originContent, w.originCursor, w.originScope,
                       0, 0, 0, 0,
                       b, focusEpoch, bRec.sequence, bRec.content, bRec.cursor, uiScope)
        nextInFlight == inFlight \ {w}
    IN /\ buf' = [buf EXCEPT ![b] = updated]
       /\ nextContent' = nextContent + 1
       /\ nextCursor' = nextCursor + 1
       /\ lspSyncQ' = EnqueueLspSync(lspSyncQ, b, updated.sequence, updated.content)
       /\ inFlight' = nextInFlight
       /\ waiting' = ClearWaitFor(w.rid)
       /\ editorBlocked' = RemainingBlocked(nextInFlight)
       /\ log' = Append(log, entry)
       /\ UNCHANGED <<pending, uiScope, parserReqs, nextRid>>

ApplyWaitSuccess(w, a) ==
    LET b == w.buf
        bRec == buf[b]
        entry == Entry(w.id, w.kind, "applied",
                       b, w.focusEpoch, w.originSeq, w.originContent, w.originCursor, w.originScope,
                       a.evalSeq, a.evalContent, w.round1EvalSeq, w.round1EvalContent,
                       b, focusEpoch, bRec.sequence, bRec.content, bRec.cursor, uiScope)
        nextInFlight == inFlight \ {w}
    IN /\ inFlight' = nextInFlight
       /\ waiting' = ClearWaitFor(w.rid)
       /\ editorBlocked' = RemainingBlocked(nextInFlight)
       /\ log' = Append(log, entry)
       /\ IF w.kind \in {"parser_motion", "lsp_nav"}
          THEN /\ buf' = [buf EXCEPT ![b].cursor = nextCursor]
               /\ nextCursor' = nextCursor + 1
               /\ UNCHANGED <<nextContent, lspSyncQ, uiScope>>
          ELSE IF w.kind \in {"op_wait", "indent"}
          THEN LET updated == ForwardEditBuf(bRec, nextCursor) IN
               /\ buf' = [buf EXCEPT ![b] = updated]
               /\ nextContent' = nextContent + 1
               /\ nextCursor' = nextCursor + 1
               /\ lspSyncQ' = EnqueueLspSync(lspSyncQ, b, updated.sequence, updated.content)
               /\ UNCHANGED uiScope
          ELSE IF w.kind = "picker"
          THEN /\ uiScope' = "picker"
               /\ UNCHANGED <<nextContent, nextCursor, buf, lspSyncQ>>
          ELSE \* "multi_query" round 2
               UNCHANGED <<nextContent, nextCursor, buf, lspSyncQ, uiScope>>
       /\ UNCHANGED <<pending, parserReqs, nextRid>>

AdvanceMultiQueryRound2(w, a) ==
    LET b == w.buf
        bRec == buf[b]
        rid2 == nextRid
        req2 == [w EXCEPT
                    !.rid = rid2,
                    !.round = 2,
                    !.round1EvalSeq = a.evalSeq,
                    !.round1EvalContent = a.evalContent]
        reqSeq == IF MultiRoundConsistent THEN w.originSeq ELSE bRec.sequence
        willWait == waiting.active /\ waiting.rid = w.rid
        nextInFlight == (inFlight \ {w}) \cup {req2}
    IN /\ nextRid' = nextRid + 1
       /\ inFlight' = nextInFlight
       /\ waiting' = IF willWait THEN req2 ELSE waiting
       /\ editorBlocked' = RemainingBlocked(nextInFlight)
       /\ parserReqs' = parserReqs \cup {[rid |-> rid2, buf |-> b, requiredSeq |-> reqSeq, round |-> 2]}
       /\ UNCHANGED <<pending, log, nextContent, nextCursor, buf, lspSyncQ, uiScope>>

EditorAnswer(a) ==
    /\ answers' = answers \ {a}
    /\ IF \E w \in inFlight : w.rid = a.rid
       THEN LET w == CHOOSE w \in inFlight : w.rid = a.rid IN
            IF ~a.ok
            THEN IF w.kind = "indent" /\ SnapshotMatches(w)
                 THEN ApplyIndentFallback(w)
                 ELSE ResolveFailedOrStale(w, "failed")
            ELSE IF w.kind = "multi_query" /\ w.round = 1
            THEN IF ~AliveAndFocused(w)
                 THEN ResolveFailedOrStale(w, "stale")
                 ELSE IF MultiRoundConsistent /\ ~SnapshotMatches(w)
                 THEN ResolveFailedOrStale(w, "stale")
                 ELSE AdvanceMultiQueryRound2(w, a)
            ELSE IF w.kind = "multi_query" /\ w.round = 2
            THEN IF MultiRoundConsistent
                 THEN IF SnapshotMatches(w) /\ a.evalSeq = w.round1EvalSeq /\ a.evalContent = w.round1EvalContent
                      THEN ApplyWaitSuccess(w, a)
                      ELSE ResolveFailedOrStale(w, "stale")
                 ELSE IF AliveAndFocused(w) /\ buf[w.buf].sequence = a.evalSeq
                      THEN ApplyWaitSuccess(w, a)
                      ELSE ResolveFailedOrStale(w, "stale")
            ELSE IF ~SnapshotMatches(w)
            THEN ResolveFailedOrStale(w, "stale")
            ELSE ApplyWaitSuccess(w, a)
       ELSE UNCHANGED <<editorBlocked, pending, waiting, inFlight, parserReqs,
                       nextRid, nextContent, nextCursor, buf, lspSyncQ, uiScope, log>>
    /\ UNCHANGED <<typed, expectedLeaves, chan, hold, parserTree, lspDoc, lspReqs, activeBuf, focusEpoch,
                   extEdits, restarts, drops, closes, switches, macros>>

EditorTimeout(w) ==
    /\ TimeoutEnabled
    /\ IF w.kind = "indent" /\ SnapshotMatches(w)
       THEN ApplyIndentFallback(w)
       ELSE IF ~AliveAndFocused(w) \/ ~SnapshotMatches(w)
       THEN ResolveFailedOrStale(w, "stale")
       ELSE ResolveFailedOrStale(w, "timeout")
    /\ UNCHANGED <<typed, expectedLeaves, chan, hold, parserTree, lspDoc, lspReqs, answers,
                   activeBuf, focusEpoch, extEdits, restarts, drops, closes, switches, macros>>

EditorEcho ==
    /\ FrontendBarrierOnly
    /\ hold
    /\ chan = <<>>
    /\ pending = <<>>
    /\ inFlight = {}
    /\ answers = {}
    /\ hold' = FALSE
    /\ UNCHANGED <<typed, expectedLeaves, editorBlocked, chan, pending, waiting, inFlight, parserReqs, parserTree,
                   lspSyncQ, lspDoc, lspReqs, answers, nextRid, nextContent, nextCursor,
                   buf, activeBuf, focusEpoch, uiScope, log,
                   extEdits, restarts, drops, closes, switches, macros>>

----------------------------------------------------------------------------
(* Parser Worker and LSP Client *)

\* The tree here is tracked by buffer sequence. ParseSync sends Rust the parser-owned
\* counter from BufferRegistry.next_parse_version and maps the attempt to snapshot.sequence separately.
ParseSyncStep(b) ==
    /\ buf[b].open
    /\ (~parserTree[b].valid \/ parserTree[b].seq < buf[b].sequence)
    /\ (~parserTree[b].valid \/ \E r \in parserReqs : r.buf = b)
    /\ parserTree' = [parserTree EXCEPT ![b] = [seq |-> buf[b].sequence, content |-> buf[b].content, valid |-> TRUE]]
    /\ UNCHANGED <<typed, expectedLeaves, chan, hold, editorBlocked, pending, waiting, inFlight,
                   parserReqs, lspSyncQ, lspDoc, lspReqs, answers, nextRid, nextContent, nextCursor,
                   buf, activeBuf, focusEpoch, uiScope, log,
                   extEdits, restarts, drops, closes, switches, macros>>

ParserAnswer(r) ==
    /\ CheckParserFence => (parserTree[r.buf].valid /\ parserTree[r.buf].seq >= r.requiredSeq)
    /\ parserReqs' = parserReqs \ {r}
    /\ answers' = answers \cup {[rid |-> r.rid, ok |-> TRUE,
                                 evalSeq |-> parserTree[r.buf].seq,
                                 evalContent |-> parserTree[r.buf].content,
                                 round |-> r.round]}
    /\ UNCHANGED <<typed, expectedLeaves, chan, hold, editorBlocked, pending, waiting, inFlight, parserTree,
                   lspSyncQ, lspDoc, lspReqs, nextRid, nextContent, nextCursor,
                   buf, activeBuf, focusEpoch, uiScope, log,
                   extEdits, restarts, drops, closes, switches, macros>>

ParserDropReply(r) ==
    /\ drops < MaxDrops
    /\ TotalFaults < MaxFaults
    /\ parserReqs' = parserReqs \ {r}
    /\ drops' = drops + 1
    /\ UNCHANGED <<typed, expectedLeaves, chan, hold, editorBlocked, pending, waiting, inFlight, parserTree,
                   lspSyncQ, lspDoc, lspReqs, answers, nextRid, nextContent, nextCursor,
                   buf, activeBuf, focusEpoch, uiScope, log,
                   extEdits, restarts, closes, switches, macros>>

ServerRestart ==
    /\ restarts < MaxRestarts
    /\ TotalFaults < MaxFaults
    /\ parserReqs # {}
    /\ \E answered \in SUBSET parserReqs :
          answers' = answers \cup {[rid |-> r.rid, ok |-> FALSE, evalSeq |-> 0, evalContent |-> 0, round |-> r.round] : r \in answered}
    /\ parserReqs' = {}
    /\ parserTree' = [b \in Buffers |-> [parserTree[b] EXCEPT !.valid = FALSE]]
    /\ restarts' = restarts + 1
    /\ UNCHANGED <<typed, expectedLeaves, chan, hold, editorBlocked, pending, waiting, inFlight,
                   lspSyncQ, lspDoc, lspReqs, nextRid, nextContent, nextCursor,
                   buf, activeBuf, focusEpoch, uiScope, log,
                   extEdits, drops, closes, switches, macros>>

LspSyncStep(b) ==
    /\ lspSyncQ[b] # <<>>
    /\ LET d == Head(lspSyncQ[b]) IN
       /\ lspSyncQ' = [lspSyncQ EXCEPT ![b] = Tail(@)]
       /\ lspDoc' = [lspDoc EXCEPT ![b] = [seq |-> d.seq, content |-> d.content]]
    /\ UNCHANGED <<typed, expectedLeaves, chan, hold, editorBlocked, pending, waiting, inFlight,
                   parserReqs, parserTree, lspReqs, answers, nextRid, nextContent, nextCursor,
                   buf, activeBuf, focusEpoch, uiScope, log,
                   extEdits, restarts, drops, closes, switches, macros>>

LspAnswer(r) ==
    /\ LspFencedWithSync => lspDoc[r.buf].seq >= r.originSeq
    /\ lspReqs' = lspReqs \ {r}
    /\ IF LspFencedWithSync /\ lspDoc[r.buf].seq > r.originSeq
       THEN answers' = answers \cup {[rid |-> r.rid, ok |-> FALSE, evalSeq |-> 0, evalContent |-> 0, round |-> 1]}
       ELSE answers' = answers \cup {[rid |-> r.rid, ok |-> TRUE,
                                      evalSeq |-> lspDoc[r.buf].seq,
                                      evalContent |-> lspDoc[r.buf].content,
                                      round |-> 1]}
    /\ UNCHANGED <<typed, expectedLeaves, chan, hold, editorBlocked, pending, waiting, inFlight,
                   parserReqs, parserTree, lspSyncQ, lspDoc, nextRid, nextContent, nextCursor,
                   buf, activeBuf, focusEpoch, uiScope, log,
                   extEdits, restarts, drops, closes, switches, macros>>

----------------------------------------------------------------------------
(* World around the Editor: external edits, external version restores, buffer switch, buffer close *)

ExternalEdit(b) ==
    /\ extEdits < MaxExternalEdits
    /\ TotalFaults < MaxFaults
    /\ ~(typed = MaxInputs /\ EditorIdle)
    /\ buf[b].open
    /\ b = activeBuf \/ (\E w \in inFlight : w.buf = b)
    /\ LET updated == ForwardEditBuf(buf[b], buf[b].cursor) IN
       /\ buf' = [buf EXCEPT ![b] = updated]
       /\ nextContent' = nextContent + 1
       /\ lspSyncQ' = EnqueueLspSync(lspSyncQ, b, updated.sequence, updated.content)
       /\ extEdits' = extEdits + 1
    /\ UNCHANGED <<typed, expectedLeaves, chan, hold, editorBlocked, pending, waiting, inFlight,
                   parserReqs, parserTree, lspDoc, lspReqs, answers, nextRid, nextCursor,
                   activeBuf, focusEpoch, uiScope, log,
                   restarts, drops, closes, switches, macros>>

ExternalRestore(b) ==
    /\ extEdits < MaxExternalEdits
    /\ TotalFaults < MaxFaults
    /\ ~(typed = MaxInputs /\ EditorIdle)
    /\ buf[b].open
    /\ b = activeBuf \/ (\E w \in inFlight : w.buf = b)
    /\ CanUndo(buf[b])
    /\ LET updated == UndoBuf(buf[b]) IN
       /\ buf' = [buf EXCEPT ![b] = updated]
       /\ lspSyncQ' = EnqueueLspSync(lspSyncQ, b, updated.sequence, updated.content)
       /\ extEdits' = extEdits + 1
    /\ UNCHANGED <<typed, expectedLeaves, chan, hold, editorBlocked, pending, waiting, inFlight,
                   parserReqs, parserTree, lspDoc, lspReqs, answers, nextRid, nextContent, nextCursor,
                   activeBuf, focusEpoch, uiScope, log,
                   restarts, drops, closes, switches, macros>>

SwitchBuffer(b) ==
    /\ switches < MaxSwitches
    /\ TotalFaults < MaxFaults
    /\ ~(typed = MaxInputs /\ EditorIdle)
    /\ typed > 0 \/ extEdits > 0
    /\ ~editorBlocked
    /\ b # activeBuf
    /\ buf[b].open
    /\ LET newEpoch == focusEpoch + 1
           newScope == "editor"
           w == waiting
           wLog == IF w.active
                   THEN <<WaitStaleEntry(w, "stale", b, newEpoch, buf[b].sequence, buf[b].content, buf[b].cursor, newScope)>>
                   ELSE <<>>
           nextInFlight == IF w.active THEN inFlight \ {w} ELSE inFlight
           pLog == IF FenceQueuedTargets
                   THEN PendingEntriesWithOutcome(pending, "stale", b, newEpoch, newScope)
                   ELSE <<>>
           newPending == IF FenceQueuedTargets THEN <<>> ELSE pending
       IN /\ activeBuf' = b
          /\ focusEpoch' = newEpoch
          /\ uiScope' = newScope
          /\ switches' = switches + 1
          /\ waiting' = NoWait
          /\ inFlight' = nextInFlight
          /\ pending' = newPending
          /\ log' = log \o wLog \o pLog
    /\ UNCHANGED <<typed, expectedLeaves, chan, hold, editorBlocked, parserReqs, parserTree,
                   lspSyncQ, lspDoc, lspReqs, answers, nextRid, nextContent, nextCursor,
                   buf, extEdits, restarts, drops, closes, macros>>

CloseBuffer(b) ==
    /\ closes < MaxCloses
    /\ TotalFaults < MaxFaults
    /\ ~(typed = MaxInputs /\ EditorIdle)
    /\ typed > 0 \/ extEdits > 0
    /\ buf[b].open
    /\ b = activeBuf \/ (\E w \in inFlight : w.buf = b) \/ (\E r \in parserReqs : r.buf = b) \/ (\E r \in lspReqs : r.buf = b)
    /\ (b = activeBuf => ~editorBlocked)
    /\ LET remaining == OpenBuffers \ {b}
           nextActive == IF b # activeBuf THEN activeBuf
                         ELSE IF remaining = {} THEN 0
                         ELSE CHOOSE x \in remaining : TRUE
           closedP == {r \in parserReqs : r.buf = b}
           closedL == {r \in lspReqs : r.buf = b}
           closedAll == closedP \cup closedL
           activeChanged == nextActive # activeBuf
           newEpoch == IF activeChanged THEN focusEpoch + 1 ELSE focusEpoch
           newScope == IF activeChanged THEN "editor" ELSE uiScope
           cSeq == IF nextActive # 0 THEN buf[nextActive].sequence ELSE 0
           cCont == IF nextActive # 0 THEN buf[nextActive].content ELSE 0
           cCur == IF nextActive # 0 THEN buf[nextActive].cursor ELSE 0
           w == waiting
           retireActive == activeChanged /\ FenceQueuedTargets
           wLog == IF retireActive /\ w.active
                   THEN <<WaitStaleEntry(w, "stale", nextActive, newEpoch, cSeq, cCont, cCur, newScope)>>
                   ELSE <<>>
           pLog == IF retireActive
                   THEN PendingEntriesWithOutcome(pending, "stale", nextActive, newEpoch, newScope)
                   ELSE <<>>
       IN /\ buf' = [buf EXCEPT ![b].open = FALSE]
          /\ activeBuf' = nextActive
          /\ focusEpoch' = newEpoch
          /\ uiScope' = newScope
          /\ parserReqs' = parserReqs \ closedP
          /\ lspReqs' = lspReqs \ closedL
          /\ lspSyncQ' = [lspSyncQ EXCEPT ![b] = <<>>]
          /\ answers' = answers \cup {[rid |-> r.rid, ok |-> FALSE, evalSeq |-> 0, evalContent |-> 0, round |-> r.round] : r \in closedAll}
          /\ IF retireActive
             THEN /\ waiting' = NoWait
                  /\ inFlight' = IF w.active THEN inFlight \ {w} ELSE inFlight
                  /\ pending' = <<>>
                  /\ log' = log \o wLog \o pLog
             ELSE UNCHANGED <<waiting, inFlight, pending, log>>
          /\ closes' = closes + 1
    /\ UNCHANGED <<typed, expectedLeaves, chan, hold, editorBlocked,
                   parserTree, lspDoc, nextRid, nextContent, nextCursor,
                   extEdits, restarts, drops, switches, macros>>

AnyEditorAnswer == \E a \in answers : EditorAnswer(a)
AnyEditorTimeout == \E w \in inFlight : EditorTimeout(w)
AnyParseSync == \E b \in Buffers : ParseSyncStep(b)
AnyParserAnswer == \E r \in parserReqs : ParserAnswer(r)
AnyLspSync == \E b \in Buffers : LspSyncStep(b)

Next ==
    \/ FrontendSend
    \/ EditorReceive
    \/ EditorDispatch
    \/ AnyEditorAnswer
    \/ AnyEditorTimeout
    \/ EditorEcho
    \/ AnyParseSync
    \/ AnyParserAnswer
    \/ \E r \in parserReqs : ParserDropReply(r)
    \/ ServerRestart
    \/ AnyLspSync
    \/ \E r \in lspReqs : LspAnswer(r)
    \/ \E b \in Buffers : ExternalEdit(b)
    \/ \E b \in Buffers : ExternalRestore(b)
    \/ \E b \in Buffers : SwitchBuffer(b)
    \/ \E b \in Buffers : CloseBuffer(b)

SystemProgress ==
    \/ EditorReceive
    \/ EditorDispatch
    \/ EditorEcho
    \/ AnyEditorAnswer
    \/ AnyEditorTimeout
    \/ AnyParseSync
    \/ AnyParserAnswer
    \/ AnyLspSync

Quiesce ==
    /\ EditorIdle
    /\ UNCHANGED vars

NextWithQuiesce == Next \/ Quiesce

Spec ==
    /\ Init /\ [][NextWithQuiesce]_vars
    /\ WF_vars(SystemProgress)

----------------------------------------------------------------------------
(* Properties and Invariants *)

TypeOK ==
    /\ typed \in 0..MaxInputs
    /\ hold \in BOOLEAN
    /\ editorBlocked \in BOOLEAN
    /\ activeBuf \in Buffers \cup {0}
    /\ uiScope \in {"editor", "picker"}
    /\ extEdits \in 0..MaxExternalEdits
    /\ restarts \in 0..MaxRestarts
    /\ drops \in 0..MaxDrops
    /\ closes \in 0..MaxCloses
    /\ switches \in 0..MaxSwitches
    /\ macros \in 0..MaxMacros

HasActiveWait ==
    inFlight # {} \/ waiting.active

\* Rule 1: Non-blocking input admission. Whenever any request wait (parser or LSP) is active and frontend input is in chan, EditorReceive must remain enabled.
NonBlockingInput ==
    (HasActiveWait /\ chan # <<>>) => ENABLED EditorReceive

\* Rule 2: Causal ordering. Every settled key effect in log appears in strict lexicographic causal order (typed position, with macros and nested macros expanded at their call site).
KeyOrder ==
    \A i, j \in 1..Len(log) : i < j => LexLess(log[i].id, log[j].id)

\* Rule 3: Content, cursor, buffer, epoch, and scope integrity across parser, LSP, local, and picker entries.
CommittedOutcomes == {"applied", "fallback", "edit", "undo", "redo", "picker_input"}

NoStaleContent ==
    \A i \in 1..Len(log) :
        LET e == log[i] IN
        /\ (e.outcome \in CommittedOutcomes =>
               /\ e.commitBuf # 0
               /\ e.originBuf = e.commitBuf
               /\ e.originEpoch = e.commitEpoch
               /\ e.originScope = e.commitScope)
        /\ (e.outcome \in {"applied", "fallback"} =>
               /\ e.originContent = e.commitContent
               /\ e.originCursor = e.commitCursor
               /\ (e.outcome = "applied" => e.evalContent = e.commitContent))

\* Rule 4: Monotonic sequence correlation across undo/redo and external restores. Even when Buffer.version is restored to an earlier value, ChangeLog.sequence distinguishes distinct timeline positions.
ExactSequenceCorrelation ==
    \A i \in 1..Len(log) :
        LET e == log[i] IN
        /\ (e.outcome = "applied" =>
               /\ e.originSeq = e.commitSeq
               /\ e.evalSeq = e.commitSeq)
        /\ (e.outcome = "fallback" =>
               e.originSeq = e.commitSeq)

\* Rule 5: Commands that need multiple parser replies, such as counted match operators and multi-line reindent, never mix results from different buffer revisions.
MultiQueryConsistentSnapshot ==
    \A i \in 1..Len(log) :
        LET e == log[i] IN
        (e.kind = "multi_query" /\ e.outcome = "applied") =>
            /\ e.round1EvalSeq = e.evalSeq
            /\ e.round1EvalContent = e.evalContent

\* Rule 6: No physical key or expanded macro/nested-macro leaf ID is dropped or logged twice when the Editor settles.
LoggedIds == {log[i].id : i \in 1..Len(log)}
NoLostKeys ==
    /\ Cardinality(LoggedIds) = Len(log)
    /\ (chan = <<>> /\ pending = <<>> /\ inFlight = {} /\ ~waiting.active) =>
           LoggedIds = expectedLeaves

\* The focused macro-picker slice checks that counting a follow-up as settled is not enough:
\* it must reach a successful picker in the same focus epoch, or retire if its predicted picker fails.
MacroPickerFollowup ==
    \A p, e \in Range(log) :
        (p.id = <<1, 1>> /\ p.kind = "picker" /\ e.id = <<2>> /\ e.kind = "edit" /\ e.originEpoch = p.originEpoch) =>
            /\ (p.outcome = "applied" /\ e.commitEpoch = e.originEpoch => e.outcome = "picker_input")
            /\ (p.outcome \in {"failed", "timeout", "stale"} /\ e.originScope = "picker" => e.outcome = "stale")

\* Rule 7: Liveness. Whenever inputs or async replies are pending, the Editor drains to a settled idle state even if the parser stops replying.
Progress ==
    []<>EditorIdle

\* Narrow timeout witness. With one drop and no other faults, the missing reply for
\* the waiting indent can be attributed to ParserDropReply, not a slow healthy parser.
DroppedIndentWithFollower ==
    /\ drops > 0
    /\ waiting.active
    /\ waiting.kind = "indent"
    /\ \E ev \in Range(pending) : LexLess(waiting.id, ev.id)
    /\ \A r \in parserReqs : r.rid # waiting.rid
    /\ \A a \in answers : a.rid # waiting.rid

DroppedIndentProgress ==
    DroppedIndentWithFollower ~> EditorIdle
=============================================================================
