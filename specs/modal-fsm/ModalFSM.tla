------------------------------ MODULE ModalFSM ------------------------------
\* Broad structural model of modal modes, pending state, overlay exclusion and focus in the absence of ActMenu and inline surfaces. RailConformance composes the modal and leader transitions with left-rail focus. ModalConformance supplies concrete keyboard and asynchronous identity checks; this module does not model paste or prove the complete focus order.
\*
\* Modes modeled explicitly:
\*   "normal", "insert", "visual", "operator_pending", "replace",
\*   "command", "eval", "search", "search_prompt", "delete_confirm", "multi_confirm"
\*
\* Isomorphic multi-item confirmation modes grouped under "multi_confirm":
\*   - :substitute_confirm, :extension_confirm, and :tool_confirm share the same confirm lifecycle:
\*     non-final y/n decisions advance to the next item while staying in confirm mode, and the final decision or Escape returns to "normal".
\*
\* Action to code map. Elixir paths are under lib/minga/ or lib/minga_editor/; sources.txt lists every file named here.
\*   NormalDigit, NormalStartPending, NormalCompletePending, NormalInvalidPendingKey, NormalStartPrefix, NormalCompletePrefix, NormalEnterOperator, NormalEnterMode: lib/minga/mode/normal.ex; lib/minga/mode/state.ex; lib/minga/mode/describe_key.ex; lib/minga/editing.ex; lib/minga/editing/model/vim.ex; lib/minga_editor/key_dispatch.ex
\*   EnterLeader, LeaderDescend, LeaderBackspace, LeaderCompleteOrMiss: lib/minga/mode.ex; lib/minga/mode/normal.ex; lib/minga/mode/visual.ex; lib/minga/keymap.ex; lib/minga_editor/state/whichkey.ex; lib/minga_editor/input/which_key.ex; lib/minga_editor/shell/traditional/which_key_workflow.ex; lib/minga_editor/shell/traditional/space_leader.ex
\*   ArriveBoundKey, ModeTrieMatch: lib/minga/mode/insert.ex; lib/minga/mode/visual.ex; lib/minga/mode/operator_pending.ex; lib/minga/mode/command.ex; lib/minga/keymap.ex; lib/minga/keymap/bindings.ex; lib/minga/keymap/scope.ex; lib/minga/keymap/scope/prompt.ex; lib/minga/keymap/prompt_keys.ex; lib/minga/keymap/active.ex; lib/minga_editor/input/scoped.ex; lib/minga_editor/key_dispatch.ex; docs/KEYMAP-SCOPES.md
\*   InsertDefault: lib/minga/mode/insert.ex; lib/minga/mode/state.ex; lib/minga_editor/input.ex; lib/minga_editor/input/agent_panel.ex
\*   VisualDigit, VisualMotion, VisualStartG, VisualStartFind, VisualStartTextObj, VisualOperator, VisualEnterPrompt: lib/minga/mode/visual.ex; lib/minga/mode/visual_state.ex; lib/minga/mode/text_object_keys.ex
\*   OperatorDigit, OperatorComplete, OperatorStartG, OperatorStartFind, OperatorStartTextObj: lib/minga/mode/operator_pending.ex; lib/minga/mode/operator_pending_state.ex; lib/minga/mode/text_object_keys.ex
\*   SubModeComplete, SubModeUnrelatedKey: lib/minga/mode/visual.ex; lib/minga/mode/operator_pending.ex; lib/minga/mode/text_object_keys.ex
\*   ReplaceChar: lib/minga/mode/replace.ex; lib/minga/mode/replace_state.ex
\*   CommandEdit, OpenCommandCompletion, CommandCommit: lib/minga/mode/command.ex; lib/minga/mode/command_state.ex; lib/minga_editor/state/modal_overlay/command_completion.ex
\*   PromptEdit, PromptCommit: lib/minga/mode/eval.ex; lib/minga/mode/eval_state.ex; lib/minga/mode/search_prompt.ex; lib/minga/mode/search_prompt_state.ex; lib/minga/keymap/prompt_keys.ex; lib/minga_editor/input/prompt.ex; lib/minga_editor/prompt_ui.ex
\*   SearchEdit, SearchCommit: lib/minga/mode/search.ex; lib/minga/mode/search_state.ex; lib/minga_editor/commands/search.ex
\*   ConfirmStep, ConfirmFinish: lib/minga/mode/delete_confirm.ex; lib/minga/mode/delete_confirm_state.ex; lib/minga/mode/substitute_confirm.ex; lib/minga/mode/substitute_confirm_state.ex; lib/minga/mode/extension_confirm.ex; lib/minga/mode/extension_confirm_state.ex; lib/minga/mode/tool_confirm.ex; lib/minga/mode/tool_confirm_state.ex; lib/minga_editor/shell/traditional/tool_prompt_workflow.ex; lib/minga_editor/commands/file_tree.ex; lib/minga_editor/input/file_tree_handler.ex
\*   ClearPending, EscapeCancelPending, EscapeExitMode: lib/minga/mode.ex; lib/minga_editor/vim_state.ex; lib/minga_editor/mode_transitions.ex; lib/minga_editor/state/tab/context.ex; lib/minga_editor/shell/traditional/deactivation_workflow.ex; lib/minga_editor/input/interrupt.ex
\*   OpenOverlay, CompletionArrives, CloseOverlay, ResolveConflict, PickerNavigate, CompletionNavigate, CompletionAccept: lib/minga_editor/state/modal_overlay.ex; lib/minga_editor/state/modal_overlay/conflict.ex; lib/minga_editor/state/modal_overlay/picker.ex; lib/minga_editor/state/modal_overlay/prompt.ex; lib/minga_editor/state/modal_overlay/completion.ex; lib/minga_editor/completion_handling.ex; lib/minga_editor/completion_trigger.ex; lib/minga_editor/handlers/lsp_event_handler.ex; lib/minga_editor/picker_ui.ex; lib/minga_editor/file_watcher_helpers.ex; lib/minga_editor/focus_owner.ex; lib/minga_editor/input/router.ex; lib/minga_editor/input/mode_fsm.ex; lib/minga_editor/input/conflict_prompt.ex; lib/minga_editor/input/picker.ex; lib/minga_editor/input/completion.ex; lib/minga_editor/shell/traditional/modal_workflow.ex; lib/minga_editor/shell/traditional/state.ex
\*   RequestQuit, DecideQuit: lib/minga_editor/state/session.ex; lib/minga_editor/session/state.ex; lib/minga_editor/state/quit_prompt.ex; lib/minga_editor/commands/buffer_management.ex; lib/minga_editor/shell/traditional/modal_workflow.ex
\*   RailShow, RailSDKFocus, RailSDKBlur, RailHide, RailWithdraw: sdk/lib/minga_editor/extension/sidebar.ex (focus, set_focused, set_visible, unregister); lib/minga_editor/extension/sidebar.ex; lib/minga_editor/extension/source_finalizer.ex (finalize); lib/minga_editor/shell/traditional/sidebar_workflow.ex; lib/minga_editor/shell/traditional/sessions_sidebar_workflow.ex; lib/minga_editor/sidebar/builtin_surfaces.ex; lib/minga_editor/file_tree/feature.ex (sync_sidebar).
\*   RailPickerSelect: lib/minga_editor/input/picker.ex and lib/minga_editor/picker_ui.ex (close before on_select); lib/minga_editor/ui/picker/sidebar_source.ex (on_select); lib/minga_editor/extension/sidebar.ex (select); lib/minga_editor/sidebar/builtin_surfaces.ex (built-in actions); lib/minga_editor/shell/traditional/sessions_sidebar_workflow.ex (toggle closes only when focused).
\*   RailPointerFocus: lib/minga_editor/input/router.ex (dispatch_mouse); lib/minga_editor/focus_tree.ex (left sidebar hit path); lib/minga_editor/input/sidebar.ex (extension mouse handler); lib/minga_editor/handlers/gui_action_handler.ex and lib/minga_editor/handlers/gui_action_handler/admission.ex (admitted built-in GUI actions).
\*   RailPointerBlur, RailReleaseDocument: lib/minga_editor/mouse.ex (focus_target for raw document clicks); lib/minga_editor/commands/file_tree.ex (leave_focus); lib/minga_editor/shell/traditional/sessions_sidebar_workflow.ex (release); lib/minga_editor/extension/sidebar.ex (leave_extension_focus preserves Observatory).
\*   RailPickerWindowBlur: lib/minga_editor/handlers/gui_action_handler/admission.ex (picker_background); lib/minga_editor/handlers/gui_action_handler.ex (focus_window); lib/minga_editor/window_focus.ex (focus_result for the active window).
\*   RailTakeFocus: lib/minga_editor/commands/file_tree.ex (focus_tree and leave_text_entry); lib/minga_editor/shell/traditional/sessions_sidebar_workflow.ex (open and leave_text_entry); lib/minga_editor/completion_handling.ex (dismiss); lib/minga_editor/session/state.ex (transition_mode).
\*   RailKeyOwner, RailScope, RailLayout: lib/minga_editor/focus_owner.ex; lib/minga_editor/input/router.ex; lib/minga_editor/input/completion.ex (completion keys and passthrough); lib/minga_editor/input/sidebar.ex (Space and leader passthrough); lib/minga_editor/input/sessions_sidebar.ex; lib/minga_editor/input/file_tree_handler.ex (browse and lazy scope reconciliation); lib/minga_editor/state/file_tree.ex; lib/minga_editor/focus_tree.ex; lib/minga_editor/render_model/ui/builder.ex (sidebar projection).

EXTENDS ModalConformance

CONSTANTS
    MaxLeaderDepth,  \* Maximum nested leader trie depth (0 = inactive)
    MaxCount,        \* Maximum bounded repeat count (<<>> = nil, <<1..MaxCount>> = positive)
    MaxModals        \* Maximum overlay open events per run

VARIABLES
    mode,                 \* Active modal FSM mode
    mode_struct,          \* Active mode state struct name
    pending,              \* Normal-mode single-key pending operation
    has_prefix,           \* Normal-mode non-leader prefix trie active (g/z/[/])
    leader_depth,         \* Active leader nesting depth (0..MaxLeaderDepth)
    leader_stack,         \* Parent stack tracking leader levels
    operator,             \* Active operator in operator_pending mode
    op_count,             \* Operator prefix count (<<>> = nil, <<n>> with n >= 1 = positive)
    count,                \* Current mode count (<<>> = nil, <<n>> with n >= 1 = positive)
    pending_g,            \* Sub-mode g-prefix pending in visual / operator_pending
    pending_find,         \* Sub-mode find-char pending in visual / operator_pending
    text_object_mod,      \* Text-object modifier ("none", "inner", "around")
    modal_overlay,        \* Active modal overlay tag
    pending_quit,         \* Whether an unsaved/working quit confirmation prompt is active
    focus_owner,          \* Keyboard focus owner before the left-rail fallback (see RailEffectiveOwner)
    incoming_key,         \* Whether a key bound in mode_trie has arrived for dispatch ("idle" or "bound")
    last_resolution,      \* Resolution path of the last ModeTrieModes key step ("none", "mode_trie", "builtin")
    last_pending_outcome, \* Outcome of the last Normal pending resolution ("none", "target", "cancel")
    last_open_target,     \* Target of the last OpenOverlay attempt ("none", "conflict", "picker", "prompt", "completion_pending")
    modal_ops             \* Bounded count of overlay open transitions

vars == <<
    mode, mode_struct, pending, has_prefix,
    leader_depth, leader_stack, operator, op_count, count,
    pending_g, pending_find, text_object_mod, modal_overlay,
    pending_quit, focus_owner, incoming_key, last_resolution,
    last_pending_outcome, last_open_target, modal_ops
>>

-----------------------------------------------------------------------------
(* Domain sets and pure mapping functions *)

Modes == {
    "normal", "insert", "visual", "operator_pending", "replace",
    "command", "eval", "search", "search_prompt", "delete_confirm", "multi_confirm"
}

ModeStructs == {
    "Mode.State", "VisualState", "OperatorPendingState", "ReplaceState",
    "CommandState", "EvalState", "SearchState", "SearchPromptState",
    "DeleteConfirmState", "MultiConfirmState"
}

LeaderCapableModes == {"normal", "visual"}

ModeTrieModes == {"insert", "visual", "operator_pending", "command"}

PromptModes == {"command", "eval", "search_prompt"}

ConfirmModes == {"delete_confirm", "multi_confirm"}

PromptAndConfirmModes == PromptModes \cup ConfirmModes

NormalPendingKinds == {"none", "find", "replace", "register", "mark", "macro", "describe_key"}

Operators == {"delete", "change", "yank", "comment", "indent", "dedent", "reindent"}

AllOperators == {"none"} \cup Operators

TextObjectMods == {"none", "inner", "around"}

ModalOverlays == {"none", "conflict", "picker", "prompt", "completion_pending", "completion_ready", "command_completion"}

FocusOwners == {"conflict", "picker", "prompt", "completion", "search", "editor"}

ExpectedStruct(m) ==
    CASE m = "normal"           -> "Mode.State"
      [] m = "insert"           -> "Mode.State"
      [] m = "visual"           -> "VisualState"
      [] m = "operator_pending" -> "OperatorPendingState"
      [] m = "replace"          -> "ReplaceState"
      [] m = "command"          -> "CommandState"
      [] m = "eval"             -> "EvalState"
      [] m = "search"           -> "SearchState"
      [] m = "search_prompt"    -> "SearchPromptState"
      [] m = "delete_confirm"   -> "DeleteConfirmState"
      [] m = "multi_confirm"    -> "MultiConfirmState"

\* Target mode upon completing an operator: :change -> "insert", all other 6 operators -> "normal".
OperatorTargetMode(op) == IF op = "change" THEN "insert" ELSE "normal"

Min(a, b) == IF a < b THEN a ELSE b

SubPendingActive == pending_g \/ pending_find \/ text_object_mod # "none"

PendingClean ==
    /\ pending = "none"
    /\ ~has_prefix
    /\ leader_depth = 0
    /\ leader_stack = <<>>
    /\ operator = "none"
    /\ op_count = <<>>
    /\ count = <<>>
    /\ ~pending_g
    /\ ~pending_find
    /\ text_object_mod = "none"

RestingNormal ==
    /\ mode = "normal"
    /\ mode_struct = "Mode.State"
    /\ PendingClean
    /\ modal_overlay = "none"
    /\ ~pending_quit
    /\ focus_owner = "editor"
    /\ incoming_key = "idle"

-----------------------------------------------------------------------------
(* Initial state and transition helpers *)

Init ==
    /\ mode = "normal"
    /\ mode_struct = "Mode.State"
    /\ pending = "none"
    /\ has_prefix = FALSE
    /\ leader_depth = 0
    /\ leader_stack = <<>>
    /\ operator = "none"
    /\ op_count = <<>>
    /\ count = <<>>
    /\ pending_g = FALSE
    /\ pending_find = FALSE
    /\ text_object_mod = "none"
    /\ modal_overlay = "none"
    /\ pending_quit = FALSE
    /\ focus_owner = "editor"
    /\ incoming_key = "idle"
    /\ last_resolution = "none"
    /\ last_pending_outcome = "none"
    /\ last_open_target = "none"
    /\ modal_ops = 0

\* Dismiss insert completion overlays when leaving "insert" mode, and dismiss command_completion when leaving "command".
OverlayOnExit(from_mode, next_mode, ov) ==
    IF from_mode = "insert" /\ next_mode # "insert" /\ ov \in {"completion_pending", "completion_ready"} THEN "none"
    ELSE IF from_mode = "command" /\ next_mode # "command" /\ ov = "command_completion" THEN "none"
    ELSE ov

TransitionToNormal(next_ov, next_pq) ==
    LET resolved_ov == OverlayOnExit(mode, "normal", next_ov)
    IN /\ mode' = "normal"
       /\ mode_struct' = "Mode.State"
       /\ pending' = "none"
       /\ has_prefix' = FALSE
       /\ leader_depth' = 0
       /\ leader_stack' = <<>>
       /\ operator' = "none"
       /\ op_count' = <<>>
       /\ count' = <<>>
       /\ pending_g' = FALSE
       /\ pending_find' = FALSE
       /\ text_object_mod' = "none"
       /\ modal_overlay' = resolved_ov
       /\ pending_quit' = next_pq
       /\ focus_owner' = IF resolved_ov = "conflict" THEN "conflict"
                         ELSE IF resolved_ov = "picker" THEN "picker"
                         ELSE IF resolved_ov = "prompt" \/ next_pq THEN "prompt"
                         ELSE "editor"
       /\ incoming_key' = "idle"
       /\ UNCHANGED modal_ops

ClearLocalPendingFields ==
    /\ pending' = "none"
    /\ has_prefix' = FALSE
    /\ leader_depth' = 0
    /\ leader_stack' = <<>>
    /\ count' = <<>>
    /\ pending_g' = FALSE
    /\ pending_find' = FALSE
    /\ text_object_mod' = "none"

EditorCanReceiveKeys ==
    /\ focus_owner = "editor"
    /\ ~pending_quit
    /\ modal_overlay \in {"none", "completion_pending"}
    /\ incoming_key = "idle"

ModeTrieHostReady ==
    /\ ~pending_quit
    /\ leader_depth = 0
    /\ ~SubPendingActive
    /\ \/ (mode \in {"insert", "visual", "operator_pending"}
           /\ focus_owner = "editor"
           /\ modal_overlay \in {"none", "completion_pending"})
       \/ (mode = "command"
           /\ focus_owner = "prompt"
           /\ modal_overlay \in {"none", "command_completion"})

-----------------------------------------------------------------------------
(* Leader key walk across leader-capable modes (normal and visual only) *)

EnterLeader ==
    /\ EditorCanReceiveKeys
    /\ mode \in LeaderCapableModes
    /\ MaxLeaderDepth >= 1
    /\ leader_depth = 0
    /\ pending = "none"
    /\ ~has_prefix
    /\ ~SubPendingActive
    /\ leader_depth' = 1
    /\ leader_stack' = <<mode>>
    /\ last_resolution' = IF mode \in ModeTrieModes THEN "builtin" ELSE "none"
    /\ last_pending_outcome' = "none"
    /\ last_open_target' = "none"
    /\ UNCHANGED <<mode, mode_struct, pending, has_prefix,
                   operator, op_count, count, pending_g, pending_find,
                   text_object_mod, modal_overlay, pending_quit, focus_owner,
                   incoming_key, modal_ops>>

LeaderDescend ==
    /\ EditorCanReceiveKeys
    /\ mode \in LeaderCapableModes
    /\ leader_depth > 0
    /\ leader_depth < MaxLeaderDepth
    /\ leader_depth' = leader_depth + 1
    /\ leader_stack' = Append(leader_stack, mode)
    /\ last_resolution' = IF mode \in ModeTrieModes THEN "builtin" ELSE "none"
    /\ last_pending_outcome' = "none"
    /\ last_open_target' = "none"
    /\ UNCHANGED <<mode, mode_struct, pending, has_prefix,
                   operator, op_count, count, pending_g, pending_find,
                   text_object_mod, modal_overlay, pending_quit, focus_owner,
                   incoming_key, modal_ops>>

LeaderBackspace ==
    /\ EditorCanReceiveKeys
    /\ mode \in LeaderCapableModes
    /\ leader_depth > 0
    /\ leader_depth' = leader_depth - 1
    /\ leader_stack' = SubSeq(leader_stack, 1, leader_depth - 1)
    /\ count' = IF leader_depth = 1 THEN <<>> ELSE count
    /\ last_resolution' = IF mode \in ModeTrieModes THEN "builtin" ELSE "none"
    /\ last_pending_outcome' = "none"
    /\ last_open_target' = "none"
    /\ UNCHANGED <<mode, mode_struct, pending, has_prefix,
                   operator, op_count, pending_g, pending_find,
                   text_object_mod, modal_overlay, pending_quit, focus_owner,
                   incoming_key, modal_ops>>

LeaderCompleteOrMiss ==
    /\ EditorCanReceiveKeys
    /\ mode \in LeaderCapableModes
    /\ leader_depth > 0
    /\ leader_depth' = 0
    /\ leader_stack' = <<>>
    /\ count' = <<>>
    /\ last_resolution' = IF mode \in ModeTrieModes THEN "builtin" ELSE "none"
    /\ last_pending_outcome' = "none"
    /\ last_open_target' = "none"
    /\ UNCHANGED <<mode, mode_struct, pending, has_prefix,
                   operator, op_count, pending_g, pending_find,
                   text_object_mod, modal_overlay, pending_quit, focus_owner,
                   incoming_key, modal_ops>>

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
    /\ \/ (d = 0 /\ count = <<>> /\ count' = <<>>)
       \/ (d = 0 /\ count # <<>> /\ count' = <<Min(MaxCount, Head(count) * 10)>>)
       \/ (d >= 1 /\ count' = (IF count = <<>> THEN <<d>> ELSE <<Min(MaxCount, Head(count) * 10 + d)>>))
    /\ last_resolution' = "none"
    /\ last_pending_outcome' = "none"
    /\ last_open_target' = "none"
    /\ UNCHANGED <<mode, mode_struct, pending, has_prefix,
                   leader_depth, leader_stack, operator, op_count,
                   pending_g, pending_find, text_object_mod,
                   modal_overlay, pending_quit, focus_owner, incoming_key, modal_ops>>

NormalStartPending(p) ==
    /\ NormalBaseReady
    /\ p \in (NormalPendingKinds \ {"none"})
    /\ pending' = p
    /\ last_resolution' = "none"
    /\ last_pending_outcome' = "none"
    /\ last_open_target' = "none"
    /\ UNCHANGED <<mode, mode_struct, has_prefix,
                   leader_depth, leader_stack, operator, op_count, count,
                   pending_g, pending_find, text_object_mod,
                   modal_overlay, pending_quit, focus_owner, incoming_key, modal_ops>>

\* Valid target key completes pending; only "register" preserves an accumulated prefix count (e.g. 2"adw).
NormalCompletePending ==
    /\ EditorCanReceiveKeys
    /\ mode = "normal"
    /\ leader_depth = 0
    /\ pending # "none"
    /\ pending' = "none"
    /\ count' = IF pending = "register" THEN count ELSE <<>>
    /\ last_resolution' = "none"
    /\ last_pending_outcome' = "target"
    /\ last_open_target' = "none"
    /\ UNCHANGED <<mode, mode_struct, has_prefix,
                   leader_depth, leader_stack, operator, op_count,
                   pending_g, pending_find, text_object_mod,
                   modal_overlay, pending_quit, focus_owner, incoming_key, modal_ops>>

\* Invalid or cancelling key while Normal pending is active clears count even for "register".
NormalInvalidPendingKey ==
    /\ EditorCanReceiveKeys
    /\ mode = "normal"
    /\ leader_depth = 0
    /\ pending # "none"
    /\ pending' = "none"
    /\ count' = <<>>
    /\ last_resolution' = "none"
    /\ last_pending_outcome' = "cancel"
    /\ last_open_target' = "none"
    /\ UNCHANGED <<mode, mode_struct, has_prefix,
                   leader_depth, leader_stack, operator, op_count,
                   pending_g, pending_find, text_object_mod,
                   modal_overlay, pending_quit, focus_owner, incoming_key, modal_ops>>

NormalStartPrefix ==
    /\ NormalBaseReady
    /\ has_prefix' = TRUE
    /\ last_resolution' = "none"
    /\ last_pending_outcome' = "none"
    /\ last_open_target' = "none"
    /\ UNCHANGED <<mode, mode_struct, pending,
                   leader_depth, leader_stack, operator, op_count, count,
                   pending_g, pending_find, text_object_mod,
                   modal_overlay, pending_quit, focus_owner, incoming_key, modal_ops>>

NormalCompletePrefix ==
    /\ EditorCanReceiveKeys
    /\ mode = "normal"
    /\ leader_depth = 0
    /\ pending = "none"
    /\ has_prefix
    /\ has_prefix' = FALSE
    /\ count' = <<>>
    /\ last_resolution' = "none"
    /\ last_pending_outcome' = "none"
    /\ last_open_target' = "none"
    /\ UNCHANGED <<mode, mode_struct, pending,
                   leader_depth, leader_stack, operator, op_count,
                   pending_g, pending_find, text_object_mod,
                   modal_overlay, pending_quit, focus_owner, incoming_key, modal_ops>>

NormalEnterOperator(op) ==
    /\ NormalBaseReady
    /\ op \in Operators
    /\ mode' = "operator_pending"
    /\ mode_struct' = "OperatorPendingState"
    /\ pending' = "none"
    /\ has_prefix' = FALSE
    /\ leader_depth' = 0
    /\ leader_stack' = <<>>
    /\ operator' = op
    /\ op_count' = count
    /\ count' = <<>>
    /\ pending_g' = FALSE
    /\ pending_find' = FALSE
    /\ text_object_mod' = "none"
    /\ focus_owner' = "editor"
    /\ last_resolution' = "none"
    /\ last_pending_outcome' = "none"
    /\ last_open_target' = "none"
    /\ UNCHANGED <<modal_overlay, pending_quit, incoming_key, modal_ops>>

NormalEnterMode(m) ==
    /\ NormalBaseReady
    /\ m \in (Modes \ {"normal", "operator_pending"})
    /\ mode' = m
    /\ mode_struct' = ExpectedStruct(m)
    /\ ClearLocalPendingFields
    /\ operator' = "none"
    /\ op_count' = <<>>
    /\ focus_owner' = IF m \in PromptAndConfirmModes THEN "prompt"
                      ELSE IF m = "search" THEN "search"
                      ELSE "editor"
    /\ last_resolution' = "none"
    /\ last_pending_outcome' = "none"
    /\ last_open_target' = "none"
    /\ UNCHANGED <<modal_overlay, pending_quit, incoming_key, modal_ops>>

-----------------------------------------------------------------------------
(* Per-mode keymap precedence: mode_trie runs BEFORE built-in fallback *)

\* A key that matches mode_trie arrives in a ModeTrieMode; while incoming_key = "bound", all built-in mode actions are disabled.
ArriveBoundKey ==
    /\ ModeTrieHostReady
    /\ mode \in ModeTrieModes
    /\ incoming_key = "idle"
    /\ incoming_key' = "bound"
    /\ last_resolution' = "none"
    /\ last_pending_outcome' = "none"
    /\ last_open_target' = "none"
    /\ UNCHANGED <<mode, mode_struct, pending, has_prefix,
                   leader_depth, leader_stack, operator, op_count, count,
                   pending_g, pending_find, text_object_mod,
                   modal_overlay, pending_quit, focus_owner, modal_ops>>

ModeTrieMatch ==
    /\ ModeTrieHostReady
    /\ mode \in ModeTrieModes
    /\ incoming_key = "bound"
    /\ incoming_key' = "idle"
    /\ last_resolution' = "mode_trie"
    /\ last_pending_outcome' = "none"
    /\ last_open_target' = "none"
    /\ \/ (mode = "insert"
           /\ UNCHANGED <<mode, mode_struct, pending, has_prefix, leader_depth, leader_stack,
                          operator, op_count, count, pending_g, pending_find, text_object_mod,
                          modal_overlay, pending_quit, focus_owner, modal_ops>>)
       \/ (mode = "insert"
           /\ TransitionToNormal(modal_overlay, pending_quit))
       \/ (mode = "visual"
           /\ UNCHANGED <<mode, mode_struct, pending, has_prefix, leader_depth, leader_stack,
                          operator, op_count, count, pending_g, pending_find, text_object_mod,
                          modal_overlay, pending_quit, focus_owner, modal_ops>>)
       \/ (mode = "visual"
           /\ TransitionToNormal(modal_overlay, pending_quit))
       \/ (mode = "operator_pending"
           /\ UNCHANGED <<mode, mode_struct, pending, has_prefix, leader_depth, leader_stack,
                          operator, op_count, count, pending_g, pending_find, text_object_mod,
                          modal_overlay, pending_quit, focus_owner, modal_ops>>)
       \/ (mode = "operator_pending" /\ operator = "change"
           /\ mode' = "insert"
           /\ mode_struct' = "Mode.State"
           /\ ClearLocalPendingFields
           /\ operator' = "none"
           /\ op_count' = <<>>
           /\ focus_owner' = "editor"
           /\ UNCHANGED <<modal_overlay, pending_quit, modal_ops>>)
       \/ (mode = "operator_pending" /\ operator # "change"
           /\ TransitionToNormal(modal_overlay, pending_quit))
       \/ (mode = "operator_pending"
           /\ TransitionToNormal(modal_overlay, pending_quit))
       \/ (mode = "command"
           /\ UNCHANGED <<mode, mode_struct, pending, has_prefix, leader_depth, leader_stack,
                          operator, op_count, count, pending_g, pending_find, text_object_mod,
                          modal_overlay, pending_quit, focus_owner, modal_ops>>)
       \/ (mode = "command"
           /\ TransitionToNormal(modal_overlay, pending_quit))

-----------------------------------------------------------------------------
(* Insert, Visual, and OperatorPending built-in actions (only when incoming_key = "idle") *)

InsertDefault ==
    /\ EditorCanReceiveKeys
    /\ mode = "insert"
    /\ last_resolution' = "builtin"
    /\ last_pending_outcome' = "none"
    /\ last_open_target' = "none"
    /\ UNCHANGED <<mode, mode_struct, pending, has_prefix,
                   leader_depth, leader_stack, operator, op_count, count,
                   pending_g, pending_find, text_object_mod,
                   modal_overlay, pending_quit, focus_owner, incoming_key, modal_ops>>

VisualBaseReady ==
    /\ EditorCanReceiveKeys
    /\ mode = "visual"
    /\ leader_depth = 0
    /\ ~SubPendingActive

VisualDigit(d) ==
    /\ VisualBaseReady
    /\ d \in 0..MaxCount
    /\ \/ (d = 0 /\ count = <<>> /\ count' = <<>>)
       \/ (d = 0 /\ count # <<>> /\ count' = <<Min(MaxCount, Head(count) * 10)>>)
       \/ (d >= 1 /\ count' = (IF count = <<>> THEN <<d>> ELSE <<Min(MaxCount, Head(count) * 10 + d)>>))
    /\ last_resolution' = "builtin"
    /\ last_pending_outcome' = "none"
    /\ last_open_target' = "none"
    /\ UNCHANGED <<mode, mode_struct, pending, has_prefix,
                   leader_depth, leader_stack, operator, op_count,
                   pending_g, pending_find, text_object_mod,
                   modal_overlay, pending_quit, focus_owner, incoming_key, modal_ops>>

VisualMotion ==
    /\ VisualBaseReady
    /\ count' = <<>>
    /\ last_resolution' = "builtin"
    /\ last_pending_outcome' = "none"
    /\ last_open_target' = "none"
    /\ UNCHANGED <<mode, mode_struct, pending, has_prefix,
                   leader_depth, leader_stack, operator, op_count,
                   pending_g, pending_find, text_object_mod,
                   modal_overlay, pending_quit, focus_owner, incoming_key, modal_ops>>

VisualStartG ==
    /\ VisualBaseReady
    /\ pending_g' = TRUE
    /\ last_resolution' = "builtin"
    /\ last_pending_outcome' = "none"
    /\ last_open_target' = "none"
    /\ UNCHANGED <<mode, mode_struct, pending, has_prefix,
                   leader_depth, leader_stack, operator, op_count, count,
                   pending_find, text_object_mod,
                   modal_overlay, pending_quit, focus_owner, incoming_key, modal_ops>>

VisualStartFind ==
    /\ VisualBaseReady
    /\ pending_find' = TRUE
    /\ last_resolution' = "builtin"
    /\ last_pending_outcome' = "none"
    /\ last_open_target' = "none"
    /\ UNCHANGED <<mode, mode_struct, pending, has_prefix,
                   leader_depth, leader_stack, operator, op_count, count,
                   pending_g, text_object_mod,
                   modal_overlay, pending_quit, focus_owner, incoming_key, modal_ops>>

VisualStartTextObj(mod) ==
    /\ VisualBaseReady
    /\ mod \in {"inner", "around"}
    /\ text_object_mod' = mod
    /\ last_resolution' = "builtin"
    /\ last_pending_outcome' = "none"
    /\ last_open_target' = "none"
    /\ UNCHANGED <<mode, mode_struct, pending, has_prefix,
                   leader_depth, leader_stack, operator, op_count, count,
                   pending_g, pending_find,
                   modal_overlay, pending_quit, focus_owner, incoming_key, modal_ops>>

VisualOperator(op) ==
    /\ VisualBaseReady
    /\ op \in Operators
    /\ last_resolution' = "builtin"
    /\ last_pending_outcome' = "none"
    /\ last_open_target' = "none"
    /\ IF op = "change"
       THEN /\ mode' = "insert"
            /\ mode_struct' = "Mode.State"
            /\ ClearLocalPendingFields
            /\ operator' = "none"
            /\ op_count' = <<>>
            /\ focus_owner' = "editor"
            /\ UNCHANGED <<modal_overlay, pending_quit, incoming_key, modal_ops>>
       ELSE TransitionToNormal(modal_overlay, pending_quit)

VisualEnterPrompt(m) ==
    /\ VisualBaseReady
    /\ m \in {"command", "search", "search_prompt", "eval"}
    /\ mode' = m
    /\ mode_struct' = ExpectedStruct(m)
    /\ ClearLocalPendingFields
    /\ operator' = "none"
    /\ op_count' = <<>>
    /\ focus_owner' = IF m = "search" THEN "search" ELSE "prompt"
    /\ last_resolution' = "builtin"
    /\ last_pending_outcome' = "none"
    /\ last_open_target' = "none"
    /\ UNCHANGED <<modal_overlay, pending_quit, incoming_key, modal_ops>>

OperatorBaseReady ==
    /\ EditorCanReceiveKeys
    /\ mode = "operator_pending"
    /\ leader_depth = 0
    /\ ~SubPendingActive

OperatorDigit(d) ==
    /\ OperatorBaseReady
    /\ d \in 0..MaxCount
    /\ \/ (d = 0 /\ count # <<>> /\ count' = <<Min(MaxCount, Head(count) * 10)>>
           /\ UNCHANGED <<mode, mode_struct, pending, has_prefix, leader_depth, leader_stack,
                          operator, op_count, pending_g, pending_find, text_object_mod,
                          modal_overlay, pending_quit, focus_owner, incoming_key, modal_ops>>)
       \/ (d = 0 /\ count = <<>>
           /\ IF operator = "change"
              THEN /\ mode' = "insert"
                   /\ mode_struct' = "Mode.State"
                   /\ ClearLocalPendingFields
                   /\ operator' = "none"
                   /\ op_count' = <<>>
                   /\ focus_owner' = "editor"
                   /\ UNCHANGED <<modal_overlay, pending_quit, incoming_key, modal_ops>>
              ELSE TransitionToNormal(modal_overlay, pending_quit))
       \/ (d >= 1 /\ count' = (IF count = <<>> THEN <<d>> ELSE <<Min(MaxCount, Head(count) * 10 + d)>>)
           /\ UNCHANGED <<mode, mode_struct, pending, has_prefix, leader_depth, leader_stack,
                          operator, op_count, pending_g, pending_find, text_object_mod,
                          modal_overlay, pending_quit, focus_owner, incoming_key, modal_ops>>)
    /\ last_resolution' = "builtin"
    /\ last_pending_outcome' = "none"
    /\ last_open_target' = "none"

OperatorComplete ==
    /\ OperatorBaseReady
    /\ last_resolution' = "builtin"
    /\ last_pending_outcome' = "none"
    /\ last_open_target' = "none"
    /\ IF operator = "change"
       THEN /\ mode' = "insert"
            /\ mode_struct' = "Mode.State"
            /\ ClearLocalPendingFields
            /\ operator' = "none"
            /\ op_count' = <<>>
            /\ focus_owner' = "editor"
            /\ UNCHANGED <<modal_overlay, pending_quit, incoming_key, modal_ops>>
       ELSE TransitionToNormal(modal_overlay, pending_quit)

OperatorStartG ==
    /\ OperatorBaseReady
    /\ pending_g' = TRUE
    /\ last_resolution' = "builtin"
    /\ last_pending_outcome' = "none"
    /\ last_open_target' = "none"
    /\ UNCHANGED <<mode, mode_struct, pending, has_prefix,
                   leader_depth, leader_stack, operator, op_count, count,
                   pending_find, text_object_mod,
                   modal_overlay, pending_quit, focus_owner, incoming_key, modal_ops>>

OperatorStartFind ==
    /\ OperatorBaseReady
    /\ pending_find' = TRUE
    /\ last_resolution' = "builtin"
    /\ last_pending_outcome' = "none"
    /\ last_open_target' = "none"
    /\ UNCHANGED <<mode, mode_struct, pending, has_prefix,
                   leader_depth, leader_stack, operator, op_count, count,
                   pending_g, text_object_mod,
                   modal_overlay, pending_quit, focus_owner, incoming_key, modal_ops>>

OperatorStartTextObj(mod) ==
    /\ OperatorBaseReady
    /\ mod \in {"inner", "around"}
    /\ text_object_mod' = mod
    /\ last_resolution' = "builtin"
    /\ last_pending_outcome' = "none"
    /\ last_open_target' = "none"
    /\ UNCHANGED <<mode, mode_struct, pending, has_prefix,
                   leader_depth, leader_stack, operator, op_count, count,
                   pending_g, pending_find,
                   modal_overlay, pending_quit, focus_owner, incoming_key, modal_ops>>

SubModeComplete ==
    /\ EditorCanReceiveKeys
    /\ mode \in {"visual", "operator_pending"}
    /\ leader_depth = 0
    /\ SubPendingActive
    /\ last_resolution' = "builtin"
    /\ last_pending_outcome' = "none"
    /\ last_open_target' = "none"
    /\ \/ (mode = "visual"
           /\ pending_g' = FALSE
           /\ pending_find' = FALSE
           /\ text_object_mod' = "none"
           /\ count' = <<>>
           /\ UNCHANGED <<mode, mode_struct, pending, has_prefix,
                          leader_depth, leader_stack, operator, op_count,
                          modal_overlay, pending_quit, focus_owner, incoming_key, modal_ops>>)
       \/ (mode = "operator_pending" /\ operator = "change"
           /\ mode' = "insert"
           /\ mode_struct' = "Mode.State"
           /\ ClearLocalPendingFields
           /\ operator' = "none"
           /\ op_count' = <<>>
           /\ focus_owner' = "editor"
           /\ UNCHANGED <<modal_overlay, pending_quit, incoming_key, modal_ops>>)
       \/ (mode = "operator_pending" /\ operator # "change"
           /\ TransitionToNormal(modal_overlay, pending_quit))

SubModeUnrelatedKey ==
    /\ EditorCanReceiveKeys
    /\ mode \in {"visual", "operator_pending"}
    /\ leader_depth = 0
    /\ SubPendingActive
    /\ last_resolution' = "builtin"
    /\ last_pending_outcome' = "none"
    /\ last_open_target' = "none"
    /\ \/ (mode = "visual"
           /\ pending_g' = FALSE
           /\ pending_find' = FALSE
           /\ text_object_mod' = "none"
           /\ count' = <<>>
           /\ UNCHANGED <<mode, mode_struct, pending, has_prefix,
                          leader_depth, leader_stack, operator, op_count,
                          modal_overlay, pending_quit, focus_owner, incoming_key, modal_ops>>)
       \/ (mode = "operator_pending"
           /\ TransitionToNormal(modal_overlay, pending_quit))

-----------------------------------------------------------------------------
(* Replace, Command, Eval, Search, SearchPrompt, and Confirm modes *)

ReplaceChar ==
    /\ EditorCanReceiveKeys
    /\ mode = "replace"
    /\ last_resolution' = "none"
    /\ last_pending_outcome' = "none"
    /\ last_open_target' = "none"
    /\ UNCHANGED <<mode, mode_struct, pending, has_prefix,
                   leader_depth, leader_stack, operator, op_count, count,
                   pending_g, pending_find, text_object_mod,
                   modal_overlay, pending_quit, focus_owner, incoming_key, modal_ops>>

\* Only text-changing command edits clear command_completion; cursor/candidate navigation preserves it.
CommandEdit(clears_completion) ==
    /\ mode = "command"
    /\ focus_owner = "prompt"
    /\ ~pending_quit
    /\ incoming_key = "idle"
    /\ modal_overlay \in {"none", "command_completion"}
    /\ clears_completion \in BOOLEAN
    /\ LET next_ov == IF clears_completion THEN "none" ELSE modal_overlay
       IN /\ modal_overlay' = next_ov
          /\ focus_owner' = "prompt"
          /\ last_resolution' = "builtin"
          /\ last_pending_outcome' = "none"
          /\ last_open_target' = "none"
          /\ UNCHANGED <<mode, mode_struct, pending, has_prefix,
                         leader_depth, leader_stack, operator, op_count, count,
                         pending_g, pending_find, text_object_mod, pending_quit,
                         incoming_key, modal_ops>>

OpenCommandCompletion ==
    /\ mode = "command"
    /\ focus_owner = "prompt"
    /\ ~pending_quit
    /\ incoming_key = "idle"
    /\ modal_overlay = "none"
    /\ modal_ops < MaxModals
    /\ modal_overlay' = "command_completion"
    /\ focus_owner' = "prompt"
    /\ modal_ops' = modal_ops + 1
    /\ last_resolution' = "builtin"
    /\ last_pending_outcome' = "none"
    /\ last_open_target' = "none"
    /\ UNCHANGED <<mode, mode_struct, pending, has_prefix,
                   leader_depth, leader_stack, operator, op_count, count,
                   pending_g, pending_find, text_object_mod, pending_quit, incoming_key>>

CommandCommit ==
    /\ mode = "command"
    /\ focus_owner = "prompt"
    /\ ~pending_quit
    /\ incoming_key = "idle"
    /\ modal_overlay \in {"none", "command_completion"}
    /\ last_resolution' = "builtin"
    /\ last_pending_outcome' = "none"
    /\ last_open_target' = "none"
    /\ TransitionToNormal(modal_overlay, pending_quit)

PromptEdit ==
    /\ mode \in {"eval", "search_prompt"}
    /\ focus_owner = "prompt"
    /\ ~pending_quit
    /\ incoming_key = "idle"
    /\ modal_overlay = "none"
    /\ last_resolution' = "none"
    /\ last_pending_outcome' = "none"
    /\ last_open_target' = "none"
    /\ UNCHANGED <<mode, mode_struct, pending, has_prefix,
                   leader_depth, leader_stack, operator, op_count, count,
                   pending_g, pending_find, text_object_mod,
                   modal_overlay, pending_quit, focus_owner, incoming_key, modal_ops>>

PromptCommit ==
    /\ mode \in {"eval", "search_prompt"}
    /\ focus_owner = "prompt"
    /\ ~pending_quit
    /\ incoming_key = "idle"
    /\ modal_overlay = "none"
    /\ last_resolution' = "none"
    /\ last_pending_outcome' = "none"
    /\ last_open_target' = "none"
    /\ TransitionToNormal(modal_overlay, pending_quit)

SearchEdit ==
    /\ mode = "search"
    /\ focus_owner = "search"
    /\ incoming_key = "idle"
    /\ last_resolution' = "none"
    /\ last_pending_outcome' = "none"
    /\ last_open_target' = "none"
    /\ UNCHANGED <<mode, mode_struct, pending, has_prefix,
                   leader_depth, leader_stack, operator, op_count, count,
                   pending_g, pending_find, text_object_mod,
                   modal_overlay, pending_quit, focus_owner, incoming_key, modal_ops>>

SearchCommit ==
    /\ mode = "search"
    /\ focus_owner = "search"
    /\ incoming_key = "idle"
    /\ last_resolution' = "none"
    /\ last_pending_outcome' = "none"
    /\ last_open_target' = "none"
    /\ TransitionToNormal(modal_overlay, pending_quit)

ConfirmStep ==
    /\ mode = "multi_confirm"
    /\ focus_owner = "prompt"
    /\ ~pending_quit
    /\ incoming_key = "idle"
    /\ modal_overlay = "none"
    /\ last_resolution' = "none"
    /\ last_pending_outcome' = "none"
    /\ last_open_target' = "none"
    /\ UNCHANGED <<mode, mode_struct, pending, has_prefix,
                   leader_depth, leader_stack, operator, op_count, count,
                   pending_g, pending_find, text_object_mod,
                   modal_overlay, pending_quit, focus_owner, incoming_key, modal_ops>>

ConfirmFinish ==
    /\ mode \in ConfirmModes
    /\ focus_owner = "prompt"
    /\ ~pending_quit
    /\ incoming_key = "idle"
    /\ modal_overlay = "none"
    /\ last_resolution' = "none"
    /\ last_pending_outcome' = "none"
    /\ last_open_target' = "none"
    /\ TransitionToNormal(modal_overlay, pending_quit)

-----------------------------------------------------------------------------
(* Cancellation, Escape, and Quit prompt *)

ClearPending ==
    /\ EditorCanReceiveKeys
    /\ mode \in {"normal", "visual", "operator_pending"}
    /\ ~PendingClean
    /\ last_resolution' = IF mode \in ModeTrieModes THEN "builtin" ELSE "none"
    /\ last_pending_outcome' = IF mode = "normal" /\ pending # "none" THEN "cancel" ELSE "none"
    /\ last_open_target' = "none"
    /\ \/ (mode = "operator_pending" /\ TransitionToNormal(modal_overlay, pending_quit))
       \/ (mode \in {"normal", "visual"}
           /\ ClearLocalPendingFields
           /\ UNCHANGED <<mode, mode_struct, operator, op_count,
                          modal_overlay, pending_quit, focus_owner, incoming_key, modal_ops>>)

EscapeCancelPending ==
    /\ ~pending_quit
    /\ modal_overlay \notin {"conflict", "picker", "prompt"}
    /\ EditorCanReceiveKeys
    /\ \/ (mode = "normal" /\ ~PendingClean)
       \/ (mode = "visual" /\ (leader_depth > 0 \/ SubPendingActive))
    /\ ClearLocalPendingFields
    /\ last_resolution' = IF mode \in ModeTrieModes THEN "builtin" ELSE "none"
    /\ last_pending_outcome' = IF mode = "normal" /\ pending # "none" THEN "cancel" ELSE "none"
    /\ last_open_target' = "none"
    /\ UNCHANGED <<mode, mode_struct, operator, op_count,
                   modal_overlay, pending_quit, focus_owner, incoming_key, modal_ops>>

EscapeExitMode ==
    /\ ~pending_quit
    /\ modal_overlay \notin {"conflict", "picker", "prompt"}
    /\ incoming_key = "idle"
    /\ \/ (mode = "visual" /\ EditorCanReceiveKeys /\ leader_depth = 0 /\ ~SubPendingActive)
       \/ (mode = "operator_pending" /\ EditorCanReceiveKeys)
       \/ (mode = "insert" /\ EditorCanReceiveKeys)
       \/ (mode = "replace" /\ EditorCanReceiveKeys)
       \/ (mode = "command" /\ focus_owner = "prompt" /\ modal_overlay \in {"none", "command_completion"})
       \/ (mode \in {"eval", "search_prompt", "delete_confirm", "multi_confirm"}
           /\ focus_owner = "prompt" /\ modal_overlay = "none")
       \/ (mode = "search" /\ focus_owner = "search")
    /\ last_resolution' = IF mode \in ModeTrieModes THEN "builtin" ELSE "none"
    /\ last_pending_outcome' = "none"
    /\ last_open_target' = "none"
    /\ TransitionToNormal(modal_overlay, pending_quit)

\* Quit prompt rejects arrival while conflict/picker/prompt holds; otherwise dismisses completions and takes prompt focus.
RequestQuit ==
    /\ ~pending_quit
    /\ incoming_key = "idle"
    /\ IF modal_overlay \in {"conflict", "picker", "prompt"}
       THEN /\ pending_quit' = FALSE
            /\ modal_overlay' = modal_overlay
            /\ focus_owner' = focus_owner
       ELSE /\ pending_quit' = TRUE
            /\ modal_overlay' = "none"
            /\ focus_owner' = "prompt"
    /\ last_resolution' = "none"
    /\ last_pending_outcome' = "none"
    /\ last_open_target' = "none"
    /\ UNCHANGED <<mode, mode_struct, pending, has_prefix,
                   leader_depth, leader_stack, operator, op_count, count,
                   pending_g, pending_find, text_object_mod, incoming_key, modal_ops>>

DecideQuit(decision) ==
    /\ pending_quit
    /\ focus_owner = "prompt"
    /\ modal_overlay = "none"
    /\ incoming_key = "idle"
    /\ decision \in {"confirm", "cancel"}
    /\ last_resolution' = "none"
    /\ last_pending_outcome' = "none"
    /\ last_open_target' = "none"
    /\ IF decision = "confirm"
       THEN TransitionToNormal("none", FALSE)
       ELSE /\ pending_quit' = FALSE
            /\ focus_owner' = IF mode \in PromptAndConfirmModes THEN "prompt"
                              ELSE IF mode = "search" THEN "search"
                              ELSE "editor"
            /\ UNCHANGED <<mode, mode_struct, pending, has_prefix,
                           leader_depth, leader_stack, operator, op_count, count,
                           pending_g, pending_find, text_object_mod,
                           modal_overlay, incoming_key, modal_ops>>

-----------------------------------------------------------------------------
(* Modal overlays and focus routing *)

\* Unresolved conflict rejects all opens (including duplicate conflict).
\* Pending quit rejects picker/prompt/completion_pending; conflict supersedes pending_quit.
\* Picker and prompt only open over a clean modal_overlay = "none" without pending_quit, rejecting stacking attempts.
\* completion_pending only opens in insert mode without pending_quit or higher-priority overlays, and explicitly rejects otherwise.
OpenOverlay(target) ==
    /\ modal_ops < MaxModals
    /\ incoming_key = "idle"
    /\ target \in {"conflict", "picker", "prompt", "completion_pending"}
    /\ LET accepted ==
               \/ (target = "conflict" /\ modal_overlay # "conflict")
               \/ (target \in {"picker", "prompt"} /\ ~pending_quit /\ modal_overlay = "none")
               \/ (target = "completion_pending"
                   /\ mode = "insert"
                   /\ ~pending_quit
                   /\ modal_overlay \in {"none", "completion_pending", "completion_ready"})
           next_ov == IF accepted THEN target ELSE modal_overlay
           next_pq == IF accepted /\ target = "conflict" THEN FALSE ELSE pending_quit
       IN /\ modal_overlay' = next_ov
          /\ pending_quit' = next_pq
          /\ focus_owner' = IF ~accepted THEN focus_owner
                            ELSE IF target = "conflict" THEN "conflict"
                            ELSE IF target = "picker" THEN "picker"
                            ELSE IF target = "prompt" THEN "prompt"
                            ELSE "editor"
          /\ modal_ops' = modal_ops + 1
          /\ last_resolution' = "none"
          /\ last_pending_outcome' = "none"
          /\ last_open_target' = target
          /\ UNCHANGED <<mode, mode_struct, pending, has_prefix,
                         leader_depth, leader_stack, operator, op_count, count,
                         pending_g, pending_find, text_object_mod, incoming_key>>

\* Async completion response is accepted ONLY while still in insert mode (and without pending_quit).
CompletionArrives ==
    /\ modal_overlay = "completion_pending"
    /\ mode = "insert"
    /\ ~pending_quit
    /\ incoming_key = "idle"
    /\ modal_overlay' = "completion_ready"
    /\ focus_owner' = "completion"
    /\ last_resolution' = "none"
    /\ last_pending_outcome' = "none"
    /\ last_open_target' = "none"
    /\ UNCHANGED <<mode, mode_struct, pending, has_prefix,
                   leader_depth, leader_stack, operator, op_count, count,
                   pending_g, pending_find, text_object_mod, pending_quit,
                   incoming_key, modal_ops>>

PickerNavigate ==
    /\ focus_owner = "picker"
    /\ incoming_key = "idle"
    /\ last_resolution' = "none"
    /\ last_pending_outcome' = "none"
    /\ last_open_target' = "none"
    /\ UNCHANGED <<mode, mode_struct, pending, has_prefix,
                   leader_depth, leader_stack, operator, op_count, count,
                   pending_g, pending_find, text_object_mod,
                   modal_overlay, pending_quit, focus_owner, incoming_key, modal_ops>>

CompletionNavigate ==
    /\ focus_owner = "completion"
    /\ incoming_key = "idle"
    /\ last_resolution' = "none"
    /\ last_pending_outcome' = "none"
    /\ last_open_target' = "none"
    /\ UNCHANGED <<mode, mode_struct, pending, has_prefix,
                   leader_depth, leader_stack, operator, op_count, count,
                   pending_g, pending_find, text_object_mod,
                   modal_overlay, pending_quit, focus_owner, incoming_key, modal_ops>>

CompletionAccept ==
    /\ focus_owner = "completion"
    /\ incoming_key = "idle"
    /\ modal_overlay' = "none"
    /\ focus_owner' = "editor"
    /\ last_resolution' = "none"
    /\ last_pending_outcome' = "none"
    /\ last_open_target' = "none"
    /\ UNCHANGED <<mode, mode_struct, pending, has_prefix,
                   leader_depth, leader_stack, operator, op_count, count,
                   pending_g, pending_find, text_object_mod, pending_quit,
                   incoming_key, modal_ops>>

CloseOverlay ==
    /\ modal_overlay \in {"picker", "prompt", "completion_pending", "completion_ready", "command_completion"}
    /\ incoming_key = "idle"
    /\ modal_overlay' = "none"
    /\ focus_owner' = IF pending_quit \/ mode \in PromptAndConfirmModes THEN "prompt"
                      ELSE IF mode = "search" THEN "search"
                      ELSE "editor"
    /\ last_resolution' = "none"
    /\ last_pending_outcome' = "none"
    /\ last_open_target' = "none"
    /\ UNCHANGED <<mode, mode_struct, pending, has_prefix,
                   leader_depth, leader_stack, operator, op_count, count,
                   pending_g, pending_find, text_object_mod, pending_quit,
                   incoming_key, modal_ops>>

ResolveConflict ==
    /\ modal_overlay = "conflict"
    /\ incoming_key = "idle"
    /\ modal_overlay' = "none"
    /\ focus_owner' = IF pending_quit \/ mode \in PromptAndConfirmModes THEN "prompt"
                      ELSE IF mode = "search" THEN "search"
                      ELSE "editor"
    /\ last_resolution' = "none"
    /\ last_pending_outcome' = "none"
    /\ last_open_target' = "none"
    /\ UNCHANGED <<mode, mode_struct, pending, has_prefix,
                   leader_depth, leader_stack, operator, op_count, count,
                   pending_g, pending_find, text_object_mod, pending_quit,
                   incoming_key, modal_ops>>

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
    \/ NormalInvalidPendingKey
    \/ NormalStartPrefix
    \/ NormalCompletePrefix
    \/ \E op \in Operators : NormalEnterOperator(op)
    \/ \E m \in (Modes \ {"normal", "operator_pending"}) : NormalEnterMode(m)
    \/ ArriveBoundKey
    \/ ModeTrieMatch
    \/ InsertDefault
    \/ \E d \in 0..MaxCount : VisualDigit(d)
    \/ VisualMotion
    \/ VisualStartG
    \/ VisualStartFind
    \/ \E mod \in {"inner", "around"} : VisualStartTextObj(mod)
    \/ \E op \in Operators : VisualOperator(op)
    \/ \E m \in {"command", "search", "search_prompt", "eval"} : VisualEnterPrompt(m)
    \/ \E d \in 0..MaxCount : OperatorDigit(d)
    \/ OperatorComplete
    \/ OperatorStartG
    \/ OperatorStartFind
    \/ \E mod \in {"inner", "around"} : OperatorStartTextObj(mod)
    \/ SubModeComplete
    \/ SubModeUnrelatedKey
    \/ ReplaceChar
    \/ \E clears \in BOOLEAN : CommandEdit(clears)
    \/ OpenCommandCompletion
    \/ CommandCommit
    \/ PromptEdit
    \/ PromptCommit
    \/ SearchEdit
    \/ SearchCommit
    \/ ConfirmStep
    \/ ConfirmFinish
    \/ ClearPending
    \/ EscapeCancelPending
    \/ EscapeExitMode
    \/ RequestQuit
    \/ \E decision \in {"confirm", "cancel"} : DecideQuit(decision)
    \/ \E target \in {"conflict", "picker", "prompt", "completion_pending"} : OpenOverlay(target)
    \/ CompletionArrives
    \/ PickerNavigate
    \/ CompletionNavigate
    \/ CompletionAccept
    \/ CloseOverlay
    \/ ResolveConflict

\* A constructive path of at most four steps, not fairness of user choices. Dispatch an admitted key, answer a conflict or cancel the current surface, then press Escape as needed.
RecoveryStep ==
    CASE incoming_key = "bound" -> ModeTrieMatch
      [] modal_overlay = "conflict" -> ResolveConflict
      [] modal_overlay # "none" -> CloseOverlay
      [] pending_quit -> DecideQuit("cancel")
      [] ENABLED EscapeCancelPending -> EscapeCancelPending
      [] OTHER -> EscapeExitMode

RecoveryDistance ==
    (IF incoming_key = "bound" THEN 1 ELSE 0) +
    (IF modal_overlay # "none" \/ pending_quit THEN 1 ELSE 0) +
    (IF mode # "normal" THEN 1 ELSE 0) +
    (IF PendingClean THEN 0 ELSE 1)

AllVars == <<vars, conformance>>

Spec == (Init /\ conformance = 0) /\ [][Next /\ UNCHANGED conformance]_AllVars /\ WF_AllVars(ModeTrieMatch /\ UNCHANGED conformance)

QuitConformance == (Init /\ QuitInit) /\ [][QuitNext /\ UNCHANGED vars]_AllVars /\ QuitFairness
WorkConformance == (Init /\ WorkInit) /\ [][WorkNext /\ UNCHANGED vars]_AllVars
KeyConformance == (Init /\ KeyInit) /\ [][KeyNext /\ UNCHANGED vars]_AllVars /\ KeyFairness
DebounceConformance == (Init /\ DebounceInit) /\ [][DebounceNext /\ UNCHANGED vars]_AllVars
InputConformance == (Init /\ InputInit) /\ [][InputNext /\ UNCHANGED vars]_AllVars /\ InputFairness

-----------------------------------------------------------------------------
(* Left-rail selection and keyboard precedence *)

\* One admitted default-priority extension and three always-admitted built-ins. Priority values stand for the existing 10/20/30/100 defaults; picker order and layout need only the relative order here. The admitted set abstracts the result of lifecycle cleanup (ADR-0003). Offer identity, row actions, and publication versions belong to surface-revisions (ADR-0013).
RailBuiltins == {"file_tree", "sessions", "observatory"}
RailIDs == RailBuiltins \cup {"extension"}
RailLeaveInsertOnFocus == {"file_tree", "sessions"}
Rail == conformance

RailInit == Rail = [admitted |-> RailIDs, visible |-> {}, selected |-> "none", fileTreeScope |-> FALSE, saved |-> "none"]

\* Layout uses the registry selection when present and the first visible candidate otherwise. File Tree's workspace browse flag and scope change together in this slice, but are independent of the registry selection. The intended Editor transition reconciles them together, even under modal cover.
RailLayout ==
    CASE Rail.selected # "none" -> Rail.selected
      [] "file_tree" \in Rail.visible -> "file_tree"
      [] "sessions" \in Rail.visible -> "sessions"
      [] "observatory" \in Rail.visible -> "observatory"
      [] "extension" \in Rail.visible -> "extension"
      [] OTHER -> "none"

RailFileTreeFocused == Rail.fileTreeScope
RailScope == IF RailFileTreeFocused THEN "file_tree" ELSE "editor"

\* Router walks exclusive overlays and claimed completion keys first, then WhichKey
\* and surface handlers. Editing.owns_next_key? protects pending Normal input
\* (Minga.Mode.Normal); unmodified Normal Space can instead enter the leader.
\* The exact extension ID and shortcut prefix witness live in FocusedSidebarAdmission.
RailDocumentSequence == pending # "none" \/ has_prefix

RailKeyOwner(key) ==
    CASE focus_owner = "completion" /\ (key = "completion_key" \/ Fault = "rail_completion_owns_space") -> "completion"
      [] focus_owner \notin {"editor", "completion"} /\ Fault # "rail_bypasses_modal" -> focus_owner
      [] leader_depth > 0 \/ RailDocumentSequence \/ (key = "space" /\ mode = "normal") -> "editor"
      [] Rail.selected # "none" -> Rail.selected
      [] OTHER -> RailScope

RailEffectiveOwner == RailKeyOwner("completion_key")
RailSpaceOwner == RailKeyOwner("space")
RailBrowseOwner == RailKeyOwner("browse_key")

RailSelect(rail, id) == [rail EXCEPT !.visible = @ \cup {id}, !.selected = id, !.fileTreeScope = (id = "file_tree")]
RailClear(rail, id) == [rail EXCEPT !.selected = IF @ = id THEN "none" ELSE @,
                                  !.fileTreeScope = IF id = "file_tree" THEN FALSE ELSE @]
RailRemove(rail, id) == [RailClear(rail, id) EXCEPT !.visible = @ \ {id}]

RailShow(id) ==
    /\ id \in Rail.admitted
    /\ Rail' = [Rail EXCEPT !.visible = @ \cup {id}]
    /\ UNCHANGED vars

RailSDKFocus ==
    /\ LET selection == RailSelect(Rail, "extension") IN
       Rail' = IF "extension" \notin Rail.admitted THEN Rail
               ELSE IF Fault = "rail_stale_file_tree_scope" /\ modal_overlay = "picker"
                    THEN [selection EXCEPT !.fileTreeScope = Rail.fileTreeScope]
               ELSE selection
    /\ UNCHANGED vars

RailSDKBlur ==
    /\ Rail' = RailClear(Rail, "extension")
    /\ UNCHANGED vars

RailHide(id) ==
    /\ id \in Rail.visible
    /\ Rail' = RailRemove(Rail, id)
    /\ UNCHANGED vars

RailWithdraw ==
    /\ "extension" \in Rail.admitted
    /\ Rail' = [RailRemove(Rail, "extension") EXCEPT !.admitted = @ \ {"extension"}]
    /\ UNCHANGED vars

\* The File Tree and Sessions focus workflows dismiss document completion and leave Insert mode. The other modes that can enter those workflows are outside this slice.
RailTakeFocus(id, retainMode) ==
    /\ Rail' = RailSelect(Rail, id)
    /\ LET keepsInsert == (Fault = "rail_picker_focus_keeps_insert" /\ modal_overlay = "picker")
                           \/ (Fault = "rail_pointer_focus_keeps_completion" /\ modal_overlay \in {"completion_pending", "completion_ready"})
       IN IF id \in RailLeaveInsertOnFocus /\ mode = "insert" /\ ~keepsInsert
          THEN /\ TransitionToNormal("none", pending_quit)
               /\ last_resolution' = "none"
               /\ last_pending_outcome' = "none"
               /\ last_open_target' = "none"
          ELSE retainMode

RailPickerCloses(id) ==
    IF id = "sessions" /\ Fault # "rail_closes_unfocused_sessions"
    THEN Rail.selected = id
    ELSE RailLayout = id

\* A picker item accepts and closes in one Editor transition. The item can still name an extension withdrawn after opening the picker. The extension fixture supplies a handler that successfully toggles or activates its rail.
RailPickerSelect(id) ==
    /\ modal_overlay = "picker"
    /\ incoming_key = "idle"
    /\ CASE id \notin Rail.admitted -> CloseOverlay /\ UNCHANGED Rail
         [] RailPickerCloses(id) -> CloseOverlay /\ Rail' = RailRemove(Rail, id)
         [] OTHER -> RailTakeFocus(id, CloseOverlay)

\* A built-in can take focus from nonexclusive Insert completion. Row action admission belongs to surface-revisions.
RailPointerFocus(id) ==
    /\ focus_owner = "editor" \/ (focus_owner = "completion" /\ id \in RailLeaveInsertOnFocus)
    /\ incoming_key = "idle"
    /\ id \in RailIDs
    /\ id = RailLayout
    /\ RailTakeFocus(id, UNCHANGED vars)

\* The document releases File Tree scope and other sidebar selections while leaving Observatory selected.
RailReleaseDocument ==
    [Rail EXCEPT !.selected = IF @ = "observatory" /\ Fault # "rail_pointer_blurs_observatory" THEN @ ELSE "none",
                 !.fileTreeScope = FALSE]

RailPointerBlur ==
    /\ focus_owner = "editor"
    /\ Rail' = RailReleaseDocument
    /\ UNCHANGED vars

\* The picker admits a semantic focus_window for the current document as background input. It releases the rail's keyboard selection and leaves the picker open.
RailPickerWindowBlur ==
    /\ modal_overlay = "picker"
    /\ Rail.selected \in {"file_tree", "sessions", "extension"} \/ RailFileTreeFocused
    /\ Rail' = RailReleaseDocument
    /\ UNCHANGED vars

RailCover ==
    /\ \/ \E target \in {"conflict", "picker", "prompt", "completion_pending"} : OpenOverlay(target)
       \/ RequestQuit
       \/ CompletionArrives
    /\ Rail' = IF focus_owner = "editor" /\ focus_owner' # "editor"
               THEN CASE Fault = "rail_forgets_selection" -> [Rail EXCEPT !.selected = "none"]
                      [] Fault \in {"rail_restores_removed", "rail_restores_replaced"} -> [Rail EXCEPT !.saved = Rail.selected]
                      [] OTHER -> Rail
               ELSE Rail

RailDismiss ==
    /\ \/ CloseOverlay
       \/ ResolveConflict
       \/ DecideQuit("cancel")
       \/ CompletionAccept
    /\ LET replaysRemoved == Fault = "rail_restores_removed" /\ Rail.saved \in RailIDs /\ Rail.saved \notin Rail.visible
           replaysReplaced == Fault = "rail_restores_replaced" /\ Rail.saved \in Rail.visible /\ Rail.selected \in RailIDs /\ Rail.selected # Rail.saved
       IN Rail' = IF replaysRemoved \/ replaysReplaced
                  THEN [Rail EXCEPT !.selected = Rail.saved, !.saved = "none"]
                  ELSE [Rail EXCEPT !.saved = "none"]

RailNext ==
    \/ \E id \in RailIDs : RailShow(id) \/ RailHide(id) \/ RailPickerSelect(id) \/ RailPointerFocus(id)
    \/ RailSDKFocus
    \/ RailSDKBlur
    \/ RailWithdraw
    \/ RailPointerBlur
    \/ RailPickerWindowBlur
    \/ RailCover
    \/ RailDismiss
    \/ /\ UNCHANGED Rail
       /\ \/ RailSpaceOwner = "editor" /\ EnterLeader
          \/ RailEffectiveOwner = "editor" /\ (LeaderCompleteOrMiss \/ EscapeExitMode)
          \/ RailEffectiveOwner = "editor" /\ NormalEnterMode("insert")
          \/ Rail.selected = "none" /\ (NormalStartPending("replace") \/ NormalStartPrefix)
          \/ RailBrowseOwner = "editor" /\ (NormalCompletePending \/ NormalInvalidPendingKey \/ NormalCompletePrefix)

RailConformance == (Init /\ RailInit) /\ [][RailNext]_AllVars

RailSelectionVisible ==
    /\ Rail.visible \subseteq Rail.admitted
    /\ Rail.selected = "none" \/ Rail.selected \in Rail.visible
    /\ RailLayout = "none" <=> Rail.visible = {}

RailInputPrecedence ==
    /\ (focus_owner \notin {"editor", "completion"} => RailEffectiveOwner = focus_owner /\ RailSpaceOwner = focus_owner /\ RailBrowseOwner = focus_owner)
    /\ (focus_owner = "editor" /\ (leader_depth > 0 \/ RailDocumentSequence \/ Rail.selected = "none")
        => RailEffectiveOwner = "editor" /\ RailBrowseOwner = "editor")
    /\ (focus_owner = "editor" /\ leader_depth = 0 /\ ~RailDocumentSequence /\ Rail.selected # "none"
        => RailEffectiveOwner = RailLayout /\ RailBrowseOwner = RailLayout)
    /\ (focus_owner = "editor" /\ mode = "normal" => RailSpaceOwner = "editor")

RailFileTreeScopeMatches ==
    /\ (RailFileTreeFocused <=> Rail.selected = "file_tree")
    /\ (RailFileTreeFocused => RailLayout = "file_tree")

RailCompletionPassesSpace ==
    focus_owner = "completion" =>
        /\ RailEffectiveOwner = "completion"
        /\ (Rail.selected = "extension" => RailSpaceOwner = "extension")

RailDocumentClickKeepsObservatory ==
    [][(RailPointerBlur /\ Rail.selected = "observatory") => Rail.selected' = "observatory"]_AllVars

\* #6458: after File Tree, picker, SDK extension focus and withdrawal, the first browse key belongs to the document. Before the Editor owns this transition the SDK can leave the workspace in File Tree scope while the picker covers the registry change.
RailPickerWithdrawReturnsDocument ==
    [][(RailDismiss /\ modal_overlay = "picker" /\ "extension" \notin Rail.admitted /\ Rail.selected = "none" /\ focus_owner' = "editor")
        => RailBrowseOwner' = "editor"]_AllVars

RailCoverPreservesSelection ==
    [][RailCover => UNCHANGED <<Rail.admitted, Rail.visible, Rail.selected, Rail.fileTreeScope>>]_AllVars

RailDismissUsesCurrentSelection ==
    [][RailDismiss => UNCHANGED <<Rail.admitted, Rail.visible, Rail.selected, Rail.fileTreeScope>>]_AllVars

RailSDKFocusSelectsAdmitted ==
    [][RailSDKFocus =>
        IF "extension" \in Rail.admitted
        THEN RailLayout' = "extension" /\ Rail.selected' = "extension" /\ ~RailFileTreeFocused' /\ RailScope' = "editor"
        ELSE UNCHANGED Rail]_AllVars

RailPickerRefocusesSessions ==
    [][(RailPickerSelect("sessions") /\ RailLayout = "sessions" /\ Rail.selected # "sessions")
       => Rail.selected' = "sessions" /\ "sessions" \in Rail.visible']_AllVars

RailBuiltinFocusLeavesInsert ==
    [][\A id \in RailLeaveInsertOnFocus :
       (mode = "insert" /\ (RailPickerSelect(id) \/ RailPointerFocus(id)) /\ Rail.selected' = id)
       => mode' = "normal" /\ modal_overlay' = "none" /\ RailSpaceOwner' = "editor"]_AllVars

-----------------------------------------------------------------------------
(* First-principles safety invariants and temporal properties *)

TypeOK ==
    /\ mode \in Modes
    /\ mode_struct \in ModeStructs
    /\ pending \in NormalPendingKinds
    /\ has_prefix \in BOOLEAN
    /\ leader_depth \in 0..MaxLeaderDepth
    /\ operator \in AllOperators
    /\ op_count \in ({<<>>} \cup {<<n>> : n \in 0..MaxCount})
    /\ count \in ({<<>>} \cup {<<n>> : n \in 0..MaxCount})
    /\ pending_g \in BOOLEAN
    /\ pending_find \in BOOLEAN
    /\ text_object_mod \in TextObjectMods
    /\ modal_overlay \in ModalOverlays
    /\ pending_quit \in BOOLEAN
    /\ focus_owner \in FocusOwners
    /\ incoming_key \in {"idle", "bound"}
    /\ last_resolution \in {"none", "mode_trie", "builtin"}
    /\ last_pending_outcome \in {"none", "target", "cancel"}
    /\ last_open_target \in {"none", "conflict", "picker", "prompt", "completion_pending"}
    /\ modal_ops \in 0..MaxModals

StructuralMatch ==
    mode_struct = ExpectedStruct(mode)

PendingExcludesLeader ==
    (pending # "none" => leader_depth = 0) /\ (has_prefix => leader_depth = 0)

OperatorPendingCountPositive ==
    /\ (count # <<>> => (Len(count) = 1 /\ Head(count) >= 1))
    /\ (op_count # <<>> => (Len(op_count) = 1 /\ Head(op_count) >= 1))
    /\ (mode # "operator_pending" => op_count = <<>>)
    /\ ((mode = "operator_pending") <=> (operator # "none"))

LeaderDepthRequiresLeaderMode ==
    leader_depth > 0 => mode \in LeaderCapableModes

LeaderStackMatchesDepth ==
    /\ Len(leader_stack) = leader_depth
    /\ \A i \in 1..Len(leader_stack) : leader_stack[i] = mode

SubModePendingValid ==
    /\ SubPendingActive => (mode \in {"visual", "operator_pending"} /\ leader_depth = 0)
    /\ ~(pending_g /\ pending_find)
    /\ (pending_g \/ pending_find) => text_object_mod = "none"

CompletionOnlyInInsert ==
    modal_overlay \in {"completion_pending", "completion_ready"} => mode = "insert"

CommandCompletionOnlyInCommand ==
    modal_overlay = "command_completion" => mode = "command"

QuitPromptAndOverlayDisjoint ==
    ~(pending_quit /\ modal_overlay # "none")

BoundKeyOnlyInModeTrieModes ==
    incoming_key = "bound" => mode \in ModeTrieModes

FocusPriorityLaws ==
    /\ (focus_owner = "conflict"   <=> (modal_overlay = "conflict"))
    /\ (focus_owner = "picker"     <=> (modal_overlay = "picker"))
    /\ (focus_owner = "prompt"     <=> (modal_overlay \notin {"conflict", "picker"}
                                        /\ (modal_overlay \in {"prompt", "command_completion"}
                                            \/ pending_quit
                                            \/ mode \in PromptAndConfirmModes)))
    /\ (focus_owner = "completion" <=> (mode = "insert"
                                        /\ modal_overlay = "completion_ready"
                                        /\ ~pending_quit))
    /\ (focus_owner = "search"     <=> (modal_overlay \notin {"conflict", "picker", "prompt", "command_completion"}
                                        /\ ~pending_quit
                                        /\ mode = "search"))
    /\ (focus_owner = "editor"     <=> (mode \notin (PromptAndConfirmModes \cup {"search"})
                                        /\ ~pending_quit
                                        /\ modal_overlay \notin {"conflict", "picker", "prompt", "command_completion"}
                                        /\ ~(mode = "insert" /\ modal_overlay = "completion_ready")))

CanAlwaysReturnToNormal ==
    (RecoveryDistance = 0 <=> RestingNormal) /\ (~RestingNormal => ENABLED RecoveryStep)

RecoveryStepDecreasesDistance ==
    [][ (~RestingNormal /\ RecoveryStep) => RecoveryDistance' < RecoveryDistance ]_vars

ConflictSticky ==
    [][ modal_overlay = "conflict" => (modal_overlay' = "conflict" \/ ResolveConflict) ]_vars

ConflictBlocksOpen ==
    [][ (modal_overlay = "conflict" /\ modal_ops' > modal_ops) => modal_overlay' = "conflict" ]_vars

PickerAndPromptBlockCompletion ==
    [][ (modal_overlay \in {"picker", "prompt", "command_completion"}
         /\ last_open_target' = "completion_pending")
        => modal_overlay' = modal_overlay ]_vars

QuitBlocksCompletion ==
    [][ (pending_quit /\ last_open_target' = "completion_pending")
        => (pending_quit' /\ modal_overlay' = modal_overlay) ]_vars

QuitBlocksPickerAndPrompt ==
    [][ (pending_quit /\ last_open_target' \in {"picker", "prompt"})
        => (pending_quit' /\ modal_overlay' = modal_overlay) ]_vars

OverlayBlocksQuit ==
    [][ (modal_overlay \in {"conflict", "picker", "prompt"}) => pending_quit' = FALSE ]_vars

OverlayNoSilentOverwrite ==
    [][ /\ ((last_open_target' \in {"picker", "prompt"})
            => ((modal_overlay # "none" \/ pending_quit)
                => (modal_overlay' = modal_overlay /\ pending_quit' = pending_quit)))
        /\ ((last_open_target' = "completion_pending")
            => ((mode # "insert" \/ pending_quit \/ modal_overlay \in {"conflict", "picker", "prompt", "command_completion"})
                => (modal_overlay' = modal_overlay /\ pending_quit' = pending_quit)))
        /\ ((modal_overlay \in {"picker", "prompt", "completion_ready", "command_completion"}
             /\ last_open_target' \in {"picker", "prompt"})
            => modal_overlay' = modal_overlay) ]_vars

ConflictAndPickerFreezeEditor ==
    [][ (focus_owner \in {"conflict", "picker"}
         => UNCHANGED <<mode, mode_struct, pending, has_prefix, leader_depth, leader_stack,
                        operator, op_count, count, pending_g, pending_find, text_object_mod>>) ]_vars

LeaderStepDiscipline ==
    [][ (leader_depth' > leader_depth)
        => (leader_depth' = leader_depth + 1 /\ mode \in LeaderCapableModes /\ pending = "none" /\ ~has_prefix /\ ~SubPendingActive) ]_vars

LeaderStackTruncatesOnPop ==
    [][ /\ ((leader_depth > 0 /\ leader_depth' = leader_depth - 1)
            => (/\ leader_stack' = SubSeq(leader_stack, 1, leader_depth - 1)
                /\ (leader_depth' = 0 => count' = <<>>)
                /\ (leader_depth' > 0 => count' = count)))
        /\ ((leader_depth > 0 /\ leader_depth' = 0)
            => count' = <<>>) ]_vars

SubModePendingIsOneShot ==
    [][ (SubPendingActive /\ focus_owner = "editor" /\ UNCHANGED <<modal_overlay, pending_quit, modal_ops>>)
        => (~pending_g' /\ ~pending_find' /\ text_object_mod' = "none") ]_vars

EnteringNormalIsClean ==
    [][ (mode # "normal" /\ mode' = "normal") => PendingClean' ]_vars

RegisterPreservesCount ==
    [][ (mode = "normal" /\ pending = "register" /\ pending' = "none" /\ last_pending_outcome' = "target")
        => count' = count ]_vars

NonRegisterTargetClearsCount ==
    [][ (mode = "normal" /\ pending \notin {"none", "register"} /\ pending' = "none")
        => count' = <<>> ]_vars

CancelPendingClearsCount ==
    [][ (mode = "normal" /\ pending # "none" /\ pending' = "none" /\ last_pending_outcome' = "cancel")
        => count' = <<>> ]_vars

ModeOrDispatchChanged ==
    \/ mode' # mode
    \/ mode_struct' # mode_struct
    \/ pending' # pending
    \/ has_prefix' # has_prefix
    \/ leader_depth' # leader_depth
    \/ leader_stack' # leader_stack
    \/ operator' # operator
    \/ op_count' # op_count
    \/ count' # count
    \/ pending_g' # pending_g
    \/ pending_find' # pending_find
    \/ text_object_mod' # text_object_mod

AdmittedBindingNoFallthrough ==
    [][ incoming_key = "bound"
        => /\ last_resolution' # "builtin"
           /\ incoming_key' \in {"idle", "bound"}
           /\ (incoming_key' = "idle" => last_resolution' = "mode_trie")
           /\ (ModeOrDispatchChanged => (last_resolution' = "mode_trie" /\ incoming_key' = "idle")) ]_vars

AdmittedBindingDispatches ==
    /\ AdmittedBindingNoFallthrough
    /\ ((incoming_key = "bound") ~> (incoming_key = "idle" /\ last_resolution = "mode_trie"))

=============================================================================
