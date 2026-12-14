------------------------------ MODULE ModalFSM ------------------------------
\* First-principles TLA+ specification of Minga's modal finite-state machine, per-mode keymap lookup, leader key walk, modal overlays, focus-owner priority, and VimState struct normalization.
\*
\* Modes modeled explicitly:
\*   "normal", "insert", "visual", "operator_pending", "replace", "command", "search", "delete_confirm"
\*
\* Isomorphic prompt/confirm modes grouped by behavioral equivalence:
\*   - :eval and :search_prompt are isomorphic to "command" / "search" (text prompt modes: printable input edits the prompt buffer under the :prompt keymap scope, Enter commits and transitions to "normal", Escape or Backspace on empty input cancels to "normal").
\*   - :substitute_confirm, :extension_confirm, and :tool_confirm are isomorphic to "delete_confirm" (confirm modes: decision keys accept/skip/advance or finish, Escape cancels to "normal").
\*
\* Action to code map. Elixir paths are under lib/minga/ or lib/minga_editor/; sources.txt lists every file named here.
\*   NormalDigit, NormalStartPending, NormalStartPrefix, NormalEnterInsert, NormalEnterVisual, NormalEnterReplace, NormalEnterCommand, NormalEnterSearch, NormalEnterDeleteConfirm, NormalEnterOperator, NormalCompletePending, NormalCompletePrefix: lib/minga/mode/normal.ex; lib/minga/mode/state.ex; lib/minga/mode/describe_key.ex
\*   EnterLeader, LeaderDescend, LeaderBackspace, LeaderCompleteOrMiss: lib/minga/mode.ex; lib/minga/mode/normal.ex; lib/minga/mode/visual.ex; lib/minga/mode/operator_pending.ex; lib/minga/mode/replace.ex; lib/minga/mode/command.ex; lib/minga_editor/state/whichkey.ex; lib/minga_editor/input/which_key.ex
\*   ModeTrieMatch: lib/minga/mode/insert.ex; lib/minga/mode/visual.ex; lib/minga/mode/operator_pending.ex; lib/minga/keymap/scope.ex; lib/minga_editor/input/scoped.ex; docs/KEYMAP-SCOPES.md
\*   InsertDefault: lib/minga/mode/insert.ex; lib/minga/mode/state.ex
\*   VisualDigit, VisualMotion, VisualStartG, VisualStartFind, VisualStartTextObj, VisualOperator, VisualEnterCommand, VisualEnterSearch: lib/minga/mode/visual.ex; lib/minga/mode/visual_state.ex; lib/minga/mode/text_object_keys.ex
\*   OperatorDigit, OperatorDouble, OperatorCompleteMotion, OperatorStartG, OperatorStartFind, OperatorStartTextObj: lib/minga/mode/operator_pending.ex; lib/minga/mode/operator_pending_state.ex; lib/minga/mode/text_object_keys.ex
\*   SubModeCompleteG, SubModeCompleteFind, SubModeCompleteTextObj, SubModeUnrelatedKey: lib/minga/mode/visual.ex; lib/minga/mode/operator_pending.ex; lib/minga/mode/text_object_keys.ex
\*   ReplaceChar: lib/minga/mode/replace.ex; lib/minga/mode/replace_state.ex
\*   CommandEdit, CommandCommit, OpenCommandCompletion: lib/minga/mode/command.ex; lib/minga/mode/command_state.ex; lib/minga/mode/eval.ex; lib/minga/mode/eval_state.ex; lib/minga_editor/state/modal_overlay/command_completion.ex
\*   SearchEdit, SearchCommit: lib/minga/mode/search.ex; lib/minga/mode/search_state.ex; lib/minga/mode/search_prompt.ex; lib/minga/mode/search_prompt_state.ex
\*   ConfirmDecide: lib/minga/mode/delete_confirm.ex; lib/minga/mode/delete_confirm_state.ex; lib/minga/mode/substitute_confirm.ex; lib/minga/mode/substitute_confirm_state.ex; lib/minga/mode/extension_confirm.ex; lib/minga/mode/extension_confirm_state.ex; lib/minga/mode/tool_confirm.ex; lib/minga/mode/tool_confirm_state.ex
\*   ClearPending: lib/minga/mode.ex; lib/minga_editor/vim_state.ex
\*   EscapeCancelPending, EscapeExitMode: lib/minga/mode.ex; lib/minga/mode/normal.ex; lib/minga/mode/visual.ex; lib/minga/mode/operator_pending.ex; lib/minga/mode/replace.ex; lib/minga/mode/command.ex; lib/minga/mode/search.ex; lib/minga/mode/delete_confirm.ex
\*   UnnormalizedTransition, NormalizeVimState: lib/minga_editor/vim_state.ex; lib/minga_editor/state/session.ex
\*   OpenOverlay, CompletionArrives, CloseOverlay, ResolveConflict, PickerNavigate, CompletionNavigate, CompletionAccept: lib/minga_editor/state/modal_overlay.ex; lib/minga_editor/state/modal_overlay/conflict.ex; lib/minga_editor/state/modal_overlay/picker.ex; lib/minga_editor/state/modal_overlay/prompt.ex; lib/minga_editor/state/modal_overlay/completion.ex; lib/minga_editor/focus_owner.ex; lib/minga_editor/input/router.ex; lib/minga_editor/input/mode_fsm.ex; lib/minga_editor/input/conflict_prompt.ex; lib/minga_editor/input/picker.ex; lib/minga_editor/input/prompt.ex; lib/minga_editor/input/completion.ex

EXTENDS Naturals, Sequences

CONSTANTS
    MaxLeaderDepth,  \* Maximum nested leader trie depth (0 = inactive)
    MaxCount,        \* Maximum bounded repeat count (0 = nil, 1..MaxCount = positive)
    MaxModals,       \* Maximum overlay open events per run
    MaxUnnorm        \* Maximum unnormalized transition events per run

VARIABLES
    mode,            \* Active modal FSM mode
    mode_struct,     \* Active mode state struct name
    normalized,      \* Whether mode and mode_struct are reconciled
    pending,         \* Normal-mode single-key pending operation
    has_prefix,      \* Normal-mode non-leader prefix trie active (g/z/[/])
    leader_depth,    \* Active leader nesting depth (0..MaxLeaderDepth)
    leader_stack,    \* Parent stack tracking leader levels
    operator,        \* Active operator in operator_pending mode
    op_count,        \* Operator prefix count (0 = nil, 1..MaxCount = positive)
    count,           \* Current mode count (0 = nil, 1..MaxCount = positive)
    pending_g,       \* Sub-mode g-prefix pending in visual / operator_pending
    pending_find,    \* Sub-mode find-char pending in visual / operator_pending
    text_object_mod, \* Text-object modifier ("none", "inner", "around")
    modal_overlay,   \* Active modal overlay tag
    focus_owner,     \* Deterministic keyboard focus owner
    modal_ops,       \* Bounded count of overlay open transitions
    unnorm_ops       \* Bounded count of unnormalized transition events

vars == <<
    mode, mode_struct, normalized, pending, has_prefix,
    leader_depth, leader_stack, operator, op_count, count,
    pending_g, pending_find, text_object_mod, modal_overlay,
    focus_owner, modal_ops, unnorm_ops
>>

-----------------------------------------------------------------------------
(* Domain sets and pure mapping functions *)

Modes == {"normal", "insert", "visual", "operator_pending", "replace", "command", "search", "delete_confirm"}

ModeStructs == {"Mode.State", "VisualState", "OperatorPendingState", "ReplaceState", "CommandState", "SearchState", "DeleteConfirmState"}

LeaderCapableModes == {"normal", "visual", "operator_pending", "replace", "command"}

ModeTrieModes == {"insert", "visual", "operator_pending"}

NormalPendingKinds == {"none", "find", "replace", "register", "mark", "macro"}

Operators == {"delete", "change", "yank", "comment", "indent", "dedent", "reindent"}

AllOperators == {"none"} \cup Operators

TextObjectMods == {"none", "inner", "around"}

ModalOverlays == {"none", "conflict", "picker", "prompt", "completion_pending", "completion_ready", "command_completion"}

FocusOwners == {"conflict", "prompt", "picker", "completion", "search", "editor"}

ExpectedStruct(m) ==
    CASE m = "normal"           -> "Mode.State"
      [] m = "insert"           -> "Mode.State"
      [] m = "visual"           -> "VisualState"
      [] m = "operator_pending" -> "OperatorPendingState"
      [] m = "replace"          -> "ReplaceState"
      [] m = "command"          -> "CommandState"
      [] m = "search"           -> "SearchState"
      [] m = "delete_confirm"   -> "DeleteConfirmState"

\* Strictly deterministic focus-owner priority:
\*   conflict > prompt / delete_confirm (even under completion_pending) > picker > completion (insert /\ completion_ready) > search > editor
ExpectedFocusOwner(m, ov) ==
    IF ov = "conflict" THEN "conflict"
    ELSE IF ov \in {"prompt", "command_completion"} \/ m \in {"command", "delete_confirm"} THEN "prompt"
    ELSE IF ov = "picker" THEN "picker"
    ELSE IF m = "insert" /\ ov = "completion_ready" THEN "completion"
    ELSE IF m = "search" THEN "search"
    ELSE "editor"

\* Positive count arithmetic: 0 represents nil (implicit 1).
OpMul(c) == IF c = 0 THEN 1 ELSE c
EffectiveCount(oc, c) == OpMul(oc) * OpMul(c)

\* Target mode upon completing an operator: :change -> "insert", all other 6 operators -> "normal".
OperatorTargetMode(op) == IF op = "change" THEN "insert" ELSE "normal"

Min(a, b) == IF a < b THEN a ELSE b

SubPendingActive == pending_g \/ pending_find \/ text_object_mod # "none"

PendingClean ==
    /\ pending = "none"
    /\ ~has_prefix
    /\ leader_depth = 0
    /\ leader_stack = <<>>
    /\ count = 0
    /\ ~pending_g
    /\ ~pending_find
    /\ text_object_mod = "none"

RestingNormal ==
    /\ mode = "normal"
    /\ mode_struct = "Mode.State"
    /\ normalized
    /\ PendingClean
    /\ operator = "none"
    /\ op_count = 0
    /\ modal_overlay = "none"
    /\ focus_owner = "editor"

-----------------------------------------------------------------------------
(* Initial state and transition helpers *)

Init ==
    /\ mode = "normal"
    /\ mode_struct = "Mode.State"
    /\ normalized = TRUE
    /\ pending = "none"
    /\ has_prefix = FALSE
    /\ leader_depth = 0
    /\ leader_stack = <<>>
    /\ operator = "none"
    /\ op_count = 0
    /\ count = 0
    /\ pending_g = FALSE
    /\ pending_find = FALSE
    /\ text_object_mod = "none"
    /\ modal_overlay = "none"
    /\ focus_owner = "editor"
    /\ modal_ops = 0
    /\ unnorm_ops = 0

\* Clean transition to a target mode with its canonical struct and resting pending fields.
TransitionClean(next_mode, next_overlay) ==
    /\ mode' = next_mode
    /\ mode_struct' = ExpectedStruct(next_mode)
    /\ normalized' = TRUE
    /\ pending' = "none"
    /\ has_prefix' = FALSE
    /\ leader_depth' = 0
    /\ leader_stack' = <<>>
    /\ operator' = "none"
    /\ op_count' = 0
    /\ count' = 0
    /\ pending_g' = FALSE
    /\ pending_find' = FALSE
    /\ text_object_mod' = "none"
    /\ modal_overlay' = next_overlay
    /\ focus_owner' = ExpectedFocusOwner(next_mode, next_overlay)
    /\ UNCHANGED <<modal_ops, unnorm_ops>>

\* Clear only pending input within the current mode.
ClearAllPendingFields ==
    /\ pending' = "none"
    /\ has_prefix' = FALSE
    /\ leader_depth' = 0
    /\ leader_stack' = <<>>
    /\ count' = 0
    /\ pending_g' = FALSE
    /\ pending_find' = FALSE
    /\ text_object_mod' = "none"

EditorCanReceiveKeys ==
    /\ normalized
    /\ focus_owner = "editor"
    /\ modal_overlay \in {"none", "completion_pending"}

LeaderHostActive ==
    /\ normalized
    /\ mode \in LeaderCapableModes
    /\ modal_overlay \in {"none", "completion_pending"}
    /\ focus_owner \in {"editor", "prompt"}

-----------------------------------------------------------------------------
(* Leader key walk across all leader-capable modes *)

EnterLeader ==
    /\ LeaderHostActive
    /\ MaxLeaderDepth >= 1
    /\ leader_depth = 0
    /\ pending = "none"
    /\ ~has_prefix
    /\ ~SubPendingActive
    /\ leader_depth' = 1
    /\ leader_stack' = <<mode>>
    /\ UNCHANGED <<mode, mode_struct, normalized, pending, has_prefix,
                   operator, op_count, count, pending_g, pending_find,
                   text_object_mod, modal_overlay, focus_owner, modal_ops, unnorm_ops>>

LeaderDescend ==
    /\ LeaderHostActive
    /\ leader_depth > 0
    /\ leader_depth < MaxLeaderDepth
    /\ leader_depth' = leader_depth + 1
    /\ leader_stack' = Append(leader_stack, mode)
    /\ UNCHANGED <<mode, mode_struct, normalized, pending, has_prefix,
                   operator, op_count, count, pending_g, pending_find,
                   text_object_mod, modal_overlay, focus_owner, modal_ops, unnorm_ops>>

LeaderBackspace ==
    /\ LeaderHostActive
    /\ leader_depth > 0
    /\ leader_depth' = leader_depth - 1
    /\ leader_stack' = SubSeq(leader_stack, 1, leader_depth - 1)
    /\ UNCHANGED <<mode, mode_struct, normalized, pending, has_prefix,
                   operator, op_count, count, pending_g, pending_find,
                   text_object_mod, modal_overlay, focus_owner, modal_ops, unnorm_ops>>

LeaderCompleteOrMiss ==
    /\ LeaderHostActive
    /\ leader_depth > 0
    /\ leader_depth' = 0
    /\ leader_stack' = <<>>
    /\ count' = 0
    /\ UNCHANGED <<mode, mode_struct, normalized, pending, has_prefix,
                   operator, op_count, pending_g, pending_find,
                   text_object_mod, modal_overlay, focus_owner, modal_ops, unnorm_ops>>

-----------------------------------------------------------------------------
(* Normal mode transitions *)

NormalBaseReady ==
    /\ EditorCanReceiveKeys
    /\ mode = "normal"
    /\ leader_depth = 0
    /\ pending = "none"
    /\ ~has_prefix

NormalDigit(d) ==
    /\ NormalBaseReady
    /\ d \in 0..MaxCount
    /\ \/ (d = 0 /\ count = 0 /\ count' = 0)
       \/ (d = 0 /\ count > 0 /\ count' = Min(MaxCount, count * 10))
       \/ (d >= 1 /\ count' = IF count = 0 THEN d ELSE Min(MaxCount, count * 10 + d))
    /\ UNCHANGED <<mode, mode_struct, normalized, pending, has_prefix,
                   leader_depth, leader_stack, operator, op_count,
                   pending_g, pending_find, text_object_mod,
                   modal_overlay, focus_owner, modal_ops, unnorm_ops>>

NormalStartPending(p) ==
    /\ NormalBaseReady
    /\ p \in (NormalPendingKinds \ {"none"})
    /\ pending' = p
    /\ UNCHANGED <<mode, mode_struct, normalized, has_prefix,
                   leader_depth, leader_stack, operator, op_count, count,
                   pending_g, pending_find, text_object_mod,
                   modal_overlay, focus_owner, modal_ops, unnorm_ops>>

NormalCompletePending ==
    /\ EditorCanReceiveKeys
    /\ mode = "normal"
    /\ leader_depth = 0
    /\ pending # "none"
    /\ pending' = "none"
    /\ count' = 0
    /\ UNCHANGED <<mode, mode_struct, normalized, has_prefix,
                   leader_depth, leader_stack, operator, op_count,
                   pending_g, pending_find, text_object_mod,
                   modal_overlay, focus_owner, modal_ops, unnorm_ops>>

NormalStartPrefix ==
    /\ NormalBaseReady
    /\ has_prefix' = TRUE
    /\ UNCHANGED <<mode, mode_struct, normalized, pending,
                   leader_depth, leader_stack, operator, op_count, count,
                   pending_g, pending_find, text_object_mod,
                   modal_overlay, focus_owner, modal_ops, unnorm_ops>>

NormalCompletePrefix ==
    /\ EditorCanReceiveKeys
    /\ mode = "normal"
    /\ leader_depth = 0
    /\ pending = "none"
    /\ has_prefix
    /\ has_prefix' = FALSE
    /\ count' = 0
    /\ UNCHANGED <<mode, mode_struct, normalized, pending,
                   leader_depth, leader_stack, operator, op_count,
                   pending_g, pending_find, text_object_mod,
                   modal_overlay, focus_owner, modal_ops, unnorm_ops>>

NormalEnterOperator(op) ==
    /\ NormalBaseReady
    /\ op \in Operators
    /\ mode' = "operator_pending"
    /\ mode_struct' = ExpectedStruct("operator_pending")
    /\ normalized' = TRUE
    /\ pending' = "none"
    /\ has_prefix' = FALSE
    /\ leader_depth' = 0
    /\ leader_stack' = <<>>
    /\ operator' = op
    /\ op_count' = count
    /\ count' = 0
    /\ pending_g' = FALSE
    /\ pending_find' = FALSE
    /\ text_object_mod' = "none"
    /\ focus_owner' = ExpectedFocusOwner("operator_pending", modal_overlay)
    /\ UNCHANGED <<modal_overlay, modal_ops, unnorm_ops>>

NormalEnterInsert ==
    /\ NormalBaseReady
    /\ TransitionClean("insert", modal_overlay)

NormalEnterVisual ==
    /\ NormalBaseReady
    /\ TransitionClean("visual", modal_overlay)

NormalEnterReplace ==
    /\ NormalBaseReady
    /\ TransitionClean("replace", modal_overlay)

NormalEnterCommand ==
    /\ NormalBaseReady
    /\ TransitionClean("command", modal_overlay)

NormalEnterSearch ==
    /\ NormalBaseReady
    /\ TransitionClean("search", modal_overlay)

NormalEnterDeleteConfirm ==
    /\ NormalBaseReady
    /\ TransitionClean("delete_confirm", modal_overlay)

-----------------------------------------------------------------------------
(* Per-mode keymap lookup (mode_trie) BEFORE built-in fallback *)

\* User bindings in mode_trie run before built-in mode defaults for insert, visual, and operator_pending.
ModeTrieMatch ==
    /\ EditorCanReceiveKeys
    /\ mode \in ModeTrieModes
    /\ leader_depth = 0
    /\ ~SubPendingActive
    /\ \/ (mode = "insert" /\ TransitionClean("insert", modal_overlay))
       \/ (mode = "insert" /\ TransitionClean("normal", modal_overlay))
       \/ (mode = "visual" /\ TransitionClean("visual", modal_overlay))
       \/ (mode = "operator_pending" /\ TransitionClean(OperatorTargetMode(operator), modal_overlay))

-----------------------------------------------------------------------------
(* Insert mode built-in fallback *)

InsertDefault ==
    /\ EditorCanReceiveKeys
    /\ mode = "insert"
    /\ UNCHANGED vars

-----------------------------------------------------------------------------
(* Visual mode and OperatorPending sub-mode actions *)

VisualBaseReady ==
    /\ EditorCanReceiveKeys
    /\ mode = "visual"
    /\ leader_depth = 0
    /\ ~SubPendingActive

VisualDigit(d) ==
    /\ VisualBaseReady
    /\ d \in 0..MaxCount
    /\ \/ (d = 0 /\ count = 0 /\ count' = 0)
       \/ (d = 0 /\ count > 0 /\ count' = Min(MaxCount, count * 10))
       \/ (d >= 1 /\ count' = IF count = 0 THEN d ELSE Min(MaxCount, count * 10 + d))
    /\ UNCHANGED <<mode, mode_struct, normalized, pending, has_prefix,
                   leader_depth, leader_stack, operator, op_count,
                   pending_g, pending_find, text_object_mod,
                   modal_overlay, focus_owner, modal_ops, unnorm_ops>>

VisualMotion ==
    /\ VisualBaseReady
    /\ count' = 0
    /\ UNCHANGED <<mode, mode_struct, normalized, pending, has_prefix,
                   leader_depth, leader_stack, operator, op_count,
                   pending_g, pending_find, text_object_mod,
                   modal_overlay, focus_owner, modal_ops, unnorm_ops>>

VisualStartG ==
    /\ VisualBaseReady
    /\ pending_g' = TRUE
    /\ UNCHANGED <<mode, mode_struct, normalized, pending, has_prefix,
                   leader_depth, leader_stack, operator, op_count, count,
                   pending_find, text_object_mod,
                   modal_overlay, focus_owner, modal_ops, unnorm_ops>>

VisualStartFind ==
    /\ VisualBaseReady
    /\ pending_find' = TRUE
    /\ UNCHANGED <<mode, mode_struct, normalized, pending, has_prefix,
                   leader_depth, leader_stack, operator, op_count, count,
                   pending_g, text_object_mod,
                   modal_overlay, focus_owner, modal_ops, unnorm_ops>>

VisualStartTextObj(mod) ==
    /\ VisualBaseReady
    /\ mod \in {"inner", "around"}
    /\ text_object_mod' = mod
    /\ UNCHANGED <<mode, mode_struct, normalized, pending, has_prefix,
                   leader_depth, leader_stack, operator, op_count, count,
                   pending_g, pending_find,
                   modal_overlay, focus_owner, modal_ops, unnorm_ops>>

VisualOperator(op) ==
    /\ VisualBaseReady
    /\ op \in Operators
    /\ TransitionClean(OperatorTargetMode(op), modal_overlay)

VisualEnterCommand ==
    /\ VisualBaseReady
    /\ TransitionClean("command", modal_overlay)

VisualEnterSearch ==
    /\ VisualBaseReady
    /\ TransitionClean("search", modal_overlay)

OperatorBaseReady ==
    /\ EditorCanReceiveKeys
    /\ mode = "operator_pending"
    /\ leader_depth = 0
    /\ ~SubPendingActive

OperatorDigit(d) ==
    /\ OperatorBaseReady
    /\ d \in 1..MaxCount
    /\ count' = IF count = 0 THEN d ELSE Min(MaxCount, count * 10 + d)
    /\ UNCHANGED <<mode, mode_struct, normalized, pending, has_prefix,
                   leader_depth, leader_stack, operator, op_count,
                   pending_g, pending_find, text_object_mod,
                   modal_overlay, focus_owner, modal_ops, unnorm_ops>>

OperatorComplete ==
    /\ OperatorBaseReady
    /\ TransitionClean(OperatorTargetMode(operator), modal_overlay)

OperatorStartG ==
    /\ OperatorBaseReady
    /\ pending_g' = TRUE
    /\ UNCHANGED <<mode, mode_struct, normalized, pending, has_prefix,
                   leader_depth, leader_stack, operator, op_count, count,
                   pending_find, text_object_mod,
                   modal_overlay, focus_owner, modal_ops, unnorm_ops>>

OperatorStartFind ==
    /\ OperatorBaseReady
    /\ pending_find' = TRUE
    /\ UNCHANGED <<mode, mode_struct, normalized, pending, has_prefix,
                   leader_depth, leader_stack, operator, op_count, count,
                   pending_g, text_object_mod,
                   modal_overlay, focus_owner, modal_ops, unnorm_ops>>

OperatorStartTextObj(mod) ==
    /\ OperatorBaseReady
    /\ mod \in {"inner", "around"}
    /\ text_object_mod' = mod
    /\ UNCHANGED <<mode, mode_struct, normalized, pending, has_prefix,
                   leader_depth, leader_stack, operator, op_count, count,
                   pending_g, pending_find,
                   modal_overlay, focus_owner, modal_ops, unnorm_ops>>

SubModeComplete ==
    /\ EditorCanReceiveKeys
    /\ mode \in {"visual", "operator_pending"}
    /\ leader_depth = 0
    /\ SubPendingActive
    /\ \/ (mode = "visual"
           /\ pending_g' = FALSE
           /\ pending_find' = FALSE
           /\ text_object_mod' = "none"
           /\ count' = 0
           /\ UNCHANGED <<mode, mode_struct, normalized, pending, has_prefix,
                          leader_depth, leader_stack, operator, op_count,
                          modal_overlay, focus_owner, modal_ops, unnorm_ops>>)
       \/ (mode = "operator_pending"
           /\ TransitionClean(OperatorTargetMode(operator), modal_overlay))

SubModeUnrelatedKey ==
    /\ EditorCanReceiveKeys
    /\ mode \in {"visual", "operator_pending"}
    /\ leader_depth = 0
    /\ SubPendingActive
    /\ \/ (mode = "visual"
           /\ pending_g' = FALSE
           /\ pending_find' = FALSE
           /\ text_object_mod' = "none"
           /\ count' = 0
           /\ UNCHANGED <<mode, mode_struct, normalized, pending, has_prefix,
                          leader_depth, leader_stack, operator, op_count,
                          modal_overlay, focus_owner, modal_ops, unnorm_ops>>)
       \/ (mode = "operator_pending"
           /\ TransitionClean("normal", modal_overlay))

-----------------------------------------------------------------------------
(* Replace, Command, Search, and Confirm modes *)

ReplaceChar ==
    /\ EditorCanReceiveKeys
    /\ mode = "replace"
    /\ leader_depth = 0
    /\ UNCHANGED vars

CommandEdit ==
    /\ normalized
    /\ mode = "command"
    /\ focus_owner = "prompt"
    /\ leader_depth = 0
    /\ modal_overlay \in {"none", "command_completion"}
    /\ modal_overlay' = "none"
    /\ focus_owner' = ExpectedFocusOwner("command", "none")
    /\ UNCHANGED <<mode, mode_struct, normalized, pending, has_prefix,
                   leader_depth, leader_stack, operator, op_count, count,
                   pending_g, pending_find, text_object_mod, modal_ops, unnorm_ops>>

OpenCommandCompletion ==
    /\ normalized
    /\ mode = "command"
    /\ modal_overlay = "none"
    /\ leader_depth = 0
    /\ modal_ops < MaxModals
    /\ modal_overlay' = "command_completion"
    /\ focus_owner' = ExpectedFocusOwner("command", "command_completion")
    /\ modal_ops' = modal_ops + 1
    /\ UNCHANGED <<mode, mode_struct, normalized, pending, has_prefix,
                   leader_depth, leader_stack, operator, op_count, count,
                   pending_g, pending_find, text_object_mod, unnorm_ops>>

CommandCommit ==
    /\ normalized
    /\ mode = "command"
    /\ focus_owner = "prompt"
    /\ leader_depth = 0
    /\ modal_overlay \in {"none", "command_completion"}
    /\ TransitionClean("normal", "none")

SearchEdit ==
    /\ normalized
    /\ mode = "search"
    /\ focus_owner = "search"
    /\ UNCHANGED vars

SearchCommit ==
    /\ normalized
    /\ mode = "search"
    /\ focus_owner = "search"
    /\ TransitionClean("normal", modal_overlay)

ConfirmDecide ==
    /\ normalized
    /\ mode = "delete_confirm"
    /\ modal_overlay # "conflict"
    /\ TransitionClean("normal", modal_overlay)

-----------------------------------------------------------------------------
(* Cancellation, Escape, and VimState normalization *)

ClearPending ==
    /\ normalized
    /\ mode \in {"normal", "visual", "operator_pending"}
    /\ ~PendingClean
    /\ ClearAllPendingFields
    /\ UNCHANGED <<mode, mode_struct, normalized, operator, op_count,
                   modal_overlay, focus_owner, modal_ops, unnorm_ops>>

EscapeCancelPending ==
    /\ normalized
    /\ modal_overlay \in {"none", "completion_pending"}
    /\ \/ (mode = "normal" /\ ~PendingClean)
       \/ (mode \in {"visual", "operator_pending", "replace", "command"}
           /\ (leader_depth > 0 \/ SubPendingActive))
    /\ ClearAllPendingFields
    /\ UNCHANGED <<mode, mode_struct, normalized, operator, op_count,
                   modal_overlay, focus_owner, modal_ops, unnorm_ops>>

EscapeExitMode ==
    /\ normalized
    /\ \/ (mode = "insert" /\ modal_overlay \in {"none", "completion_pending"})
       \/ (mode \in {"visual", "operator_pending", "replace"}
           /\ modal_overlay \in {"none", "completion_pending"}
           /\ leader_depth = 0
           /\ ~SubPendingActive)
       \/ (mode = "command"
           /\ modal_overlay \in {"none", "command_completion"}
           /\ leader_depth = 0)
       \/ (mode = "search"
           /\ modal_overlay \in {"none", "completion_pending", "completion_ready"})
       \/ (mode = "delete_confirm" /\ modal_overlay # "conflict")
    /\ LET next_ov == IF mode = "command" /\ modal_overlay = "command_completion"
                      THEN "none"
                      ELSE modal_overlay
       IN TransitionClean("normal", next_ov)

UnnormalizedTransition(m) ==
    /\ normalized
    /\ m \in Modes
    /\ ExpectedStruct(m) # mode_struct
    /\ unnorm_ops < MaxUnnorm
    /\ mode' = m
    /\ normalized' = FALSE
    /\ leader_depth' = 0
    /\ leader_stack' = <<>>
    /\ IF m # "operator_pending" THEN op_count' = 0 ELSE UNCHANGED op_count
    /\ focus_owner' = ExpectedFocusOwner(m, modal_overlay)
    /\ unnorm_ops' = unnorm_ops + 1
    /\ UNCHANGED <<mode_struct, pending, has_prefix, operator, count,
                   pending_g, pending_find, text_object_mod, modal_overlay, modal_ops>>

NormalizeVimState ==
    /\ ~normalized
    /\ mode_struct' = ExpectedStruct(mode)
    /\ normalized' = TRUE
    /\ pending' = "none"
    /\ has_prefix' = FALSE
    /\ leader_depth' = 0
    /\ leader_stack' = <<>>
    /\ IF mode = "operator_pending" /\ operator = "none"
       THEN operator' = "delete"
       ELSE IF mode # "operator_pending"
       THEN operator' = "none"
       ELSE UNCHANGED operator
    /\ IF mode # "operator_pending" THEN op_count' = 0 ELSE UNCHANGED op_count
    /\ count' = 0
    /\ pending_g' = FALSE
    /\ pending_find' = FALSE
    /\ text_object_mod' = "none"
    /\ UNCHANGED <<mode, modal_overlay, focus_owner, modal_ops, unnorm_ops>>

-----------------------------------------------------------------------------
(* Modal overlays and focus routing *)

\* Conflict stickiness: opening any non-conflict overlay while conflict is active leaves conflict intact.
OpenOverlay(target) ==
    /\ modal_ops < MaxModals
    /\ target \in {"conflict", "picker", "prompt", "completion_pending"}
    /\ target = "completion_pending" => mode = "insert"
    /\ LET next_ov == IF modal_overlay = "conflict" /\ target # "conflict"
                      THEN "conflict"
                      ELSE target
       IN /\ modal_overlay' = next_ov
          /\ focus_owner' = ExpectedFocusOwner(mode, next_ov)
          /\ modal_ops' = modal_ops + 1
          /\ UNCHANGED <<mode, mode_struct, normalized, pending, has_prefix,
                         leader_depth, leader_stack, operator, op_count, count,
                         pending_g, pending_find, text_object_mod, unnorm_ops>>

CompletionArrives ==
    /\ modal_overlay = "completion_pending"
    /\ modal_overlay' = "completion_ready"
    /\ focus_owner' = ExpectedFocusOwner(mode, "completion_ready")
    /\ UNCHANGED <<mode, mode_struct, normalized, pending, has_prefix,
                   leader_depth, leader_stack, operator, op_count, count,
                   pending_g, pending_find, text_object_mod, modal_ops, unnorm_ops>>

PickerNavigate ==
    /\ focus_owner = "picker"
    /\ UNCHANGED vars

CompletionNavigate ==
    /\ focus_owner = "completion"
    /\ UNCHANGED vars

CompletionAccept ==
    /\ focus_owner = "completion"
    /\ modal_overlay' = "none"
    /\ focus_owner' = ExpectedFocusOwner(mode, "none")
    /\ UNCHANGED <<mode, mode_struct, normalized, pending, has_prefix,
                   leader_depth, leader_stack, operator, op_count, count,
                   pending_g, pending_find, text_object_mod, modal_ops, unnorm_ops>>

CloseOverlay ==
    /\ modal_overlay \in {"picker", "prompt", "completion_pending", "completion_ready", "command_completion"}
    /\ modal_overlay' = "none"
    /\ focus_owner' = ExpectedFocusOwner(mode, "none")
    /\ UNCHANGED <<mode, mode_struct, normalized, pending, has_prefix,
                   leader_depth, leader_stack, operator, op_count, count,
                   pending_g, pending_find, text_object_mod, modal_ops, unnorm_ops>>

ResolveConflict ==
    /\ modal_overlay = "conflict"
    /\ modal_overlay' = "none"
    /\ focus_owner' = ExpectedFocusOwner(mode, "none")
    /\ UNCHANGED <<mode, mode_struct, normalized, pending, has_prefix,
                   leader_depth, leader_stack, operator, op_count, count,
                   pending_g, pending_find, text_object_mod, modal_ops, unnorm_ops>>

-----------------------------------------------------------------------------
(* Next-state relation and fairness *)

Next ==
    \/ EnterLeader
    \/ LeaderDescend
    \/ LeaderBackspace
    \/ LeaderCompleteOrMiss
    \/ \E d \in 0..MaxCount : NormalDigit(d)
    \/ \E p \in (NormalPendingKinds \ {"none"}) : NormalStartPending(p)
    \/ NormalCompletePending
    \/ NormalStartPrefix
    \/ NormalCompletePrefix
    \/ \E op \in Operators : NormalEnterOperator(op)
    \/ NormalEnterInsert
    \/ NormalEnterVisual
    \/ NormalEnterReplace
    \/ NormalEnterCommand
    \/ NormalEnterSearch
    \/ NormalEnterDeleteConfirm
    \/ ModeTrieMatch
    \/ InsertDefault
    \/ \E d \in 0..MaxCount : VisualDigit(d)
    \/ VisualMotion
    \/ VisualStartG
    \/ VisualStartFind
    \/ \E mod \in {"inner", "around"} : VisualStartTextObj(mod)
    \/ \E op \in Operators : VisualOperator(op)
    \/ VisualEnterCommand
    \/ VisualEnterSearch
    \/ \E d \in 1..MaxCount : OperatorDigit(d)
    \/ OperatorComplete
    \/ OperatorStartG
    \/ OperatorStartFind
    \/ \E mod \in {"inner", "around"} : OperatorStartTextObj(mod)
    \/ SubModeComplete
    \/ SubModeUnrelatedKey
    \/ ReplaceChar
    \/ CommandEdit
    \/ OpenCommandCompletion
    \/ CommandCommit
    \/ SearchEdit
    \/ SearchCommit
    \/ ConfirmDecide
    \/ ClearPending
    \/ EscapeCancelPending
    \/ EscapeExitMode
    \/ \E m \in Modes : UnnormalizedTransition(m)
    \/ NormalizeVimState
    \/ \E target \in {"conflict", "picker", "prompt", "completion_pending"} : OpenOverlay(target)
    \/ CompletionArrives
    \/ PickerNavigate
    \/ CompletionNavigate
    \/ CompletionAccept
    \/ CloseOverlay
    \/ ResolveConflict

NonConflictRecoveryStep ==
    /\ modal_overlay # "conflict"
    /\ \/ NormalizeVimState
       \/ CloseOverlay
       \/ EscapeCancelPending
       \/ EscapeExitMode
       \/ ConfirmDecide

Fairness ==
    /\ WF_vars(ResolveConflict)
    /\ WF_vars(NormalizeVimState)
    /\ SF_vars(CloseOverlay)
    /\ SF_vars(EscapeCancelPending)
    /\ SF_vars(EscapeExitMode)
    /\ WF_vars(ConfirmDecide)

Spec == Init /\ [][Next]_vars /\ Fairness

-----------------------------------------------------------------------------
(* First-principles safety invariants and temporal properties *)

TypeOK ==
    /\ mode \in Modes
    /\ mode_struct \in ModeStructs
    /\ normalized \in BOOLEAN
    /\ pending \in NormalPendingKinds
    /\ has_prefix \in BOOLEAN
    /\ leader_depth \in 0..MaxLeaderDepth
    /\ Len(leader_stack) = leader_depth
    /\ operator \in AllOperators
    /\ op_count \in 0..MaxCount
    /\ count \in 0..MaxCount
    /\ pending_g \in BOOLEAN
    /\ pending_find \in BOOLEAN
    /\ text_object_mod \in TextObjectMods
    /\ modal_overlay \in ModalOverlays
    /\ focus_owner \in FocusOwners
    /\ modal_ops \in 0..MaxModals
    /\ unnorm_ops \in 0..MaxUnnorm

NormalizedStructMatchesMode ==
    normalized => (mode_struct = ExpectedStruct(mode))

PendingExcludesLeader ==
    (pending # "none" => leader_depth = 0) /\ (has_prefix => leader_depth = 0)

OperatorPendingCountPositive ==
    /\ (mode = "operator_pending" => EffectiveCount(op_count, count) >= 1)
    /\ (mode # "operator_pending" => op_count = 0)

LeaderDepthRequiresLeaderMode ==
    leader_depth > 0 => mode \in LeaderCapableModes

LeaderBackspacePopsOne ==
    [][ LeaderBackspace => (leader_depth' = leader_depth - 1 /\ Len(leader_stack') = Len(leader_stack) - 1) ]_vars

SubModePendingClearsOnUnrelatedKey ==
    [][ SubModeUnrelatedKey => (~pending_g' /\ ~pending_find' /\ text_object_mod' = "none") ]_vars

ClearPendingIsComplete ==
    [][ ClearPending => PendingClean' ]_vars

ConflictStickyOnOpen ==
    [][ (\E target \in {"picker", "prompt", "completion_pending"} :
            OpenOverlay(target) /\ modal_overlay = "conflict")
        => modal_overlay' = "conflict" ]_vars

FocusOwnerFollowsPriority ==
    focus_owner = ExpectedFocusOwner(mode, modal_overlay)

CanAlwaysReturnToNormal ==
    (~RestingNormal /\ modal_overlay # "conflict") => ENABLED NonConflictRecoveryStep

Progress ==
    (~RestingNormal) ~> RestingNormal

=============================================================================
