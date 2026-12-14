------------------------------ MODULE ModalFSM ------------------------------
(* Vim modal FSM, mode_state struct normalization, modal overlay lifecycle, and keyboard focus ownership in Minga. Reflects #5649 and #5668. *)
(*
Action                               | Elixir owner (paths relative to lib/)
-------------------------------------+-------------------------------------------------------------------------
NormalCount                          | minga/mode/normal.ex:422-432 handle_key/2 (digits 1..9 and 0 continuation)
NormalStartPending                   | minga/mode/normal.ex:563-576 (f/F/t/T), :703-705 (r), :844-846 ("), :853-865 (m/'/`)
NormalCompleteOrCancelPending        | minga/mode/normal.ex:243-255 (:replace), :278-380 (:register, :mark, :macro, :find)
NormalSpace                          | minga/mode/normal.ex:171-193 (SPC in leader), :258-269 (SPC starts leader; #5649 guards on pending: nil)
NormalLeaderStep                     | minga/mode/normal.ex:214-239 handle_key/2 (leader trie lookup)
NormalStartPrefix                    | minga/mode/normal.ex:388-401 handle_key/2 (g/z/[/] prefix trie start)
NormalResolvePrefix                  | minga/mode/normal.ex:404-417, :930-947 dispatch_prefix_command/2
NormalEscape                         | minga/mode/normal.ex:216-226 (leader cancel), :254-255, :295-297, :328-330, :373-380, :414-416, :871-873
NormalEnterInsert                    | minga/mode/normal.ex:440-462, :734-746 handle_key/2
NormalEnterVisual                    | minga/mode/normal.ex:520-527 handle_key/2 (v and V both enter :visual)
NormalEnterOperatorPending           | minga/mode/normal.ex:635-648, :759-774 handle_key/2
NormalEnterReplace                   | minga/mode/normal.ex:754-756 handle_key/2
NormalEnterCommand                   | minga/mode/normal.ex:910-912 handle_key/2
NormalEnterSearch                    | minga/mode/normal.ex:878-885 handle_key/2
EnterDeleteConfirm                   | minga_editor/vim_state.ex:163-166 transition/3 (:delete_confirm)
VisualStartPendingG                  | minga/mode/visual.ex:184-186 handle_key/2
VisualResolvePendingG                | minga/mode/visual.ex:87-98 handle_key/2 (gg, gc, g.)
VisualStartTextObj                   | minga/mode/visual.ex:303-310 handle_key/2 (i / a)
VisualCompleteTextObj                | minga/mode/visual.ex:108-112 handle_key/2
VisualUnrelatedKey                   | minga/mode/visual.ex:103-104, :118-120 handle_key/2 (#5649 clears pending_g / text_object_modifier)
VisualExecuteOperator                | minga/mode/visual.ex:316-348 handle_key/2 (d/x/c/y/>/</=)
VisualEnterCommand                   | minga/mode/visual.ex:350 handle_key/2
VisualEscape                         | minga/mode/visual.ex:100-101, :114-116, :354-356 handle_key/2
OpPendingStartPendingG               | minga/mode/operator_pending.ex:165-167 handle_key/2
OpPendingStartTextObj                | minga/mode/operator_pending.ex:113-120 handle_key/2 (i / a)
OpPendingComplete                    | minga/mode/operator_pending.ex:126-129, :138-140, :148-297, :313-380; minga/mode/operator_pending_state.ex:63-65 to_base_state/1
OpPendingUnrelatedKey                | minga/mode/operator_pending.ex:131-134, :142-144 handle_key/2 (#5649 clears pending_g / text_object_modifier and transitions to :normal)
OpPendingEscape                      | minga/mode/operator_pending.ex:301-303 handle_key/2
InsertEscape                         | minga/mode/insert.ex:49-55 handle_key/2
ReplaceEscape                        | minga/mode/replace.ex:46-53 handle_key/2
DeleteConfirmDecide                  | minga/mode/delete_confirm.ex:34-52 handle_key/2 (y / n / Escape)
CommandFinish                        | minga/mode/command.ex:64-79 run/2 (Enter / Escape)
SearchFinish                         | minga/mode/search.ex:52-65 handle_key/2 (Enter / Escape)
NormalizeVimState                    | minga/mode.ex:316-347 apply_result/2; minga_editor/vim_state.ex:83-89 normalize/1, :130-142 expected_struct/1; minga_editor/mode_transitions.ex:55-60 adjust/4
ModalOpen                            | minga_editor/state/modal_overlay.ex:75-92 open/2
ModalTransition                      | minga_editor/state/modal_overlay.ex:95-100 transition/2
ModalPutCompletionTrigger            | minga_editor/state/modal_overlay.ex:205-239 put_completion_trigger/4
ModalResolveCompletion               | minga_editor/state/modal_overlay.ex:152-166 put_completion/2, update_completion/2
ModalCloseOrDismiss                  | minga_editor/state/modal_overlay.ex:103-118 close/1, dismiss/1, :285-289 dismiss_if_stale/2
FocusOwner (derived on every state)  | minga_editor/focus_owner.ex:20-31 derive/1, :122-188 overlay_owner/3, modal_owner/3 (#5649 matches any modal tag for :delete_confirm)
*)

EXTENDS Naturals

CONSTANTS
    MaxModals,                              \* bound on overlay open/transition/trigger events for finite-state checking
    GuardSpaceLeaderOnPending,              \* TRUE on main (#5649, normal.ex:258); FALSE = historical bug where f<Space> enters leader while pending="find"
    ClearStuckSubModePending,               \* TRUE on main (#5649, visual.ex:103,118; operator_pending.ex:131,142); FALSE = historical bug leaving pending_g / text_object_mod stuck
    DeleteConfirmOverridesPendingCompletion \* TRUE on main (#5649, focus_owner.ex:179); FALSE = historical bug where :delete_confirm misses when modal_overlay="completion_pending"

VARIABLES
    mode,
    mode_struct,
    normalized,
    pending,
    has_count,
    has_prefix,
    has_leader,
    pending_g,
    text_object_mod,
    operator,
    modal_overlay,
    focus_owner,
    unrelated_key_in_submode,
    conflict_broken,
    modal_ops

vars == <<
    mode, mode_struct, normalized,
    pending, has_count, has_prefix, has_leader,
    pending_g, text_object_mod, operator,
    modal_overlay, focus_owner,
    unrelated_key_in_submode, conflict_broken, modal_ops
>>

\* #5668 removed :visual_line and :visual_block from Mode.mode() and VimState.leave_pane/1.
Modes == {
    "normal", "insert", "visual",
    "operator_pending", "replace", "delete_confirm", "command", "search"
}
ModeStructs == {
    "State", "VisualState", "OperatorPendingState",
    "ReplaceState", "DeleteConfirmState", "CommandState", "SearchState", "none"
}
PendingOps == {"none", "replace", "find", "register", "mark"}
TextObjMods == {"none", "inner", "around"}
Operators == {"none", "delete", "change"}
Overlays == {"none", "conflict", "picker", "prompt", "completion_pending", "completion_ready"}
FocusOwners == {"editor", "conflict", "picker", "prompt", "completion", "search"}

ExpectedStruct(m) ==
    CASE m = "normal"           -> "State"
      [] m = "insert"           -> "State"
      [] m = "visual"           -> "VisualState"
      [] m = "operator_pending" -> "OperatorPendingState"
      [] m = "replace"          -> "ReplaceState"
      [] m = "delete_confirm"   -> "DeleteConfirmState"
      [] m = "command"          -> "CommandState"
      [] m = "search"           -> "SearchState"
      [] OTHER                  -> "none"

\* FocusOwner.derive/1 precedence (focus_owner.ex:122-188).
DeriveFocusOwner(m, ov) ==
    CASE ov = "conflict" -> "conflict"
      [] ov = "prompt"   -> "prompt"
      [] ov = "picker"   -> "picker"
      [] ov = "completion_ready" /\ m = "insert" -> "completion"
      [] ov = "none" /\ m = "delete_confirm" -> "prompt"
      [] DeleteConfirmOverridesPendingCompletion /\ ov = "completion_pending" /\ m = "delete_confirm" -> "prompt"
      [] m = "search"    -> "search"
      [] OTHER           -> "editor"

TypeOK ==
    /\ mode \in Modes
    /\ mode_struct \in ModeStructs
    /\ normalized \in BOOLEAN
    /\ pending \in PendingOps
    /\ has_count \in BOOLEAN
    /\ has_prefix \in BOOLEAN
    /\ has_leader \in BOOLEAN
    /\ pending_g \in BOOLEAN
    /\ text_object_mod \in TextObjMods
    /\ operator \in Operators
    /\ modal_overlay \in Overlays
    /\ focus_owner \in FocusOwners
    /\ unrelated_key_in_submode \in BOOLEAN
    /\ conflict_broken \in BOOLEAN
    /\ modal_ops \in 0..MaxModals

Init ==
    /\ mode = "normal"
    /\ mode_struct = "State"
    /\ normalized = TRUE
    /\ pending = "none"
    /\ has_count = FALSE
    /\ has_prefix = FALSE
    /\ has_leader = FALSE
    /\ pending_g = FALSE
    /\ text_object_mod = "none"
    /\ operator = "none"
    /\ modal_overlay = "none"
    /\ focus_owner = "editor"
    /\ unrelated_key_in_submode = FALSE
    /\ conflict_broken = FALSE
    /\ modal_ops = 0

NormalIdle == mode = "normal" /\ normalized /\ pending = "none" /\ ~has_leader /\ ~has_prefix

\* ---------------------------------------------------------------------------
\* Normal mode actions
\* ---------------------------------------------------------------------------

NormalCount ==
    /\ mode = "normal" /\ normalized /\ pending = "none" /\ ~has_leader /\ ~has_prefix
    /\ ~has_count
    /\ has_count' = TRUE
    /\ UNCHANGED <<mode, mode_struct, normalized, pending, has_prefix, has_leader,
                   pending_g, text_object_mod, operator, modal_overlay, focus_owner,
                   unrelated_key_in_submode, conflict_broken, modal_ops>>

NormalStartPending ==
    /\ NormalIdle
    /\ \E p \in {"replace", "find", "register", "mark"} : pending' = p
    /\ UNCHANGED <<mode, mode_struct, normalized, has_count, has_prefix, has_leader,
                   pending_g, text_object_mod, operator, modal_overlay, focus_owner,
                   unrelated_key_in_submode, conflict_broken, modal_ops>>

NormalCompleteOrCancelPending ==
    /\ mode = "normal" /\ normalized /\ pending # "none" /\ ~has_leader
    /\ pending' = "none"
    /\ has_count' = IF pending \in {"replace", "find"} THEN FALSE ELSE has_count
    /\ UNCHANGED <<mode, mode_struct, normalized, has_prefix, has_leader,
                   pending_g, text_object_mod, operator, modal_overlay, focus_owner,
                   unrelated_key_in_submode, conflict_broken, modal_ops>>

NormalSpace ==
    /\ mode = "normal" /\ normalized /\ pending # "replace"
    /\ IF ~has_leader
       THEN IF GuardSpaceLeaderOnPending /\ pending # "none"
            THEN /\ pending' = "none"
                 /\ has_count' = IF pending = "find" THEN FALSE ELSE has_count
                 /\ UNCHANGED <<has_leader, has_prefix>>
            ELSE /\ has_leader' = TRUE
                 /\ has_prefix' = FALSE
                 /\ UNCHANGED <<pending, has_count>>
       ELSE \E restart \in BOOLEAN :
                /\ has_leader' = restart
                /\ has_count' = FALSE
                /\ UNCHANGED <<pending, has_prefix>>
    /\ UNCHANGED <<mode, mode_struct, normalized,
                   pending_g, text_object_mod, operator, modal_overlay, focus_owner,
                   unrelated_key_in_submode, conflict_broken, modal_ops>>

NormalLeaderStep ==
    /\ mode = "normal" /\ normalized /\ has_leader
    /\ \E not_found \in BOOLEAN :
           /\ has_leader' = FALSE
           /\ has_count' = FALSE
           /\ pending' = IF not_found THEN "none" ELSE pending
    /\ UNCHANGED <<mode, mode_struct, normalized, has_prefix,
                   pending_g, text_object_mod, operator, modal_overlay, focus_owner,
                   unrelated_key_in_submode, conflict_broken, modal_ops>>

NormalStartPrefix ==
    /\ NormalIdle
    /\ has_prefix' = TRUE
    /\ UNCHANGED <<mode, mode_struct, normalized, pending, has_count, has_leader,
                   pending_g, text_object_mod, operator, modal_overlay, focus_owner,
                   unrelated_key_in_submode, conflict_broken, modal_ops>>

NormalResolvePrefix ==
    /\ mode = "normal" /\ normalized /\ has_prefix /\ ~has_leader
    /\ has_prefix' = FALSE
    /\ has_count' = FALSE
    /\ UNCHANGED <<mode, mode_struct, normalized, pending, has_leader,
                   pending_g, text_object_mod, operator, modal_overlay, focus_owner,
                   unrelated_key_in_submode, conflict_broken, modal_ops>>

NormalEscape ==
    /\ mode = "normal" /\ normalized
    /\ (has_leader \/ has_prefix \/ pending # "none" \/ has_count)
    /\ has_leader' = FALSE
    /\ has_prefix' = FALSE
    /\ pending' = "none"
    /\ has_count' = FALSE
    /\ UNCHANGED <<mode, mode_struct, normalized,
                   pending_g, text_object_mod, operator, modal_overlay, focus_owner,
                   unrelated_key_in_submode, conflict_broken, modal_ops>>

NormalEnterInsert ==
    /\ NormalIdle
    /\ mode' = "insert"
    /\ mode_struct' = "State"
    /\ normalized' = TRUE
    /\ has_count' = FALSE
    /\ focus_owner' = DeriveFocusOwner("insert", modal_overlay)
    /\ UNCHANGED <<pending, has_prefix, has_leader,
                   pending_g, text_object_mod, operator, modal_overlay,
                   unrelated_key_in_submode, conflict_broken, modal_ops>>

NormalEnterVisual ==
    /\ NormalIdle
    /\ mode' = "visual"
    /\ mode_struct' = "VisualState"
    /\ normalized' = TRUE
    /\ has_count' = FALSE
    /\ pending_g' = FALSE
    /\ text_object_mod' = "none"
    /\ focus_owner' = DeriveFocusOwner("visual", modal_overlay)
    /\ UNCHANGED <<pending, has_prefix, has_leader, operator, modal_overlay,
                   unrelated_key_in_submode, conflict_broken, modal_ops>>

NormalEnterOperatorPending ==
    /\ NormalIdle
    /\ \E op \in {"delete", "change"} : operator' = op
    /\ mode' = "operator_pending"
    /\ mode_struct' = "OperatorPendingState"
    /\ normalized' = TRUE
    /\ has_count' = FALSE
    /\ pending_g' = FALSE
    /\ text_object_mod' = "none"
    /\ focus_owner' = DeriveFocusOwner("operator_pending", modal_overlay)
    /\ UNCHANGED <<pending, has_prefix, has_leader, modal_overlay,
                   unrelated_key_in_submode, conflict_broken, modal_ops>>

NormalEnterReplace ==
    /\ NormalIdle
    /\ mode' = "replace"
    /\ mode_struct' = "ReplaceState"
    /\ normalized' = TRUE
    /\ has_count' = FALSE
    /\ focus_owner' = DeriveFocusOwner("replace", modal_overlay)
    /\ UNCHANGED <<pending, has_prefix, has_leader,
                   pending_g, text_object_mod, operator, modal_overlay,
                   unrelated_key_in_submode, conflict_broken, modal_ops>>

\* Normal.handle_key({?:, 0}) returns {:transition, :command, %State{}} before ModeTransitions.adjust/4 installs CommandState.
NormalEnterCommand ==
    /\ NormalIdle
    /\ mode' = "command"
    /\ mode_struct' = "State"
    /\ normalized' = FALSE
    /\ has_count' = FALSE
    /\ focus_owner' = DeriveFocusOwner("command", modal_overlay)
    /\ UNCHANGED <<pending, has_prefix, has_leader,
                   pending_g, text_object_mod, operator, modal_overlay,
                   unrelated_key_in_submode, conflict_broken, modal_ops>>

NormalEnterSearch ==
    /\ NormalIdle
    /\ mode' = "search"
    /\ mode_struct' = "SearchState"
    /\ normalized' = TRUE
    /\ has_count' = FALSE
    /\ focus_owner' = DeriveFocusOwner("search", modal_overlay)
    /\ UNCHANGED <<pending, has_prefix, has_leader,
                   pending_g, text_object_mod, operator, modal_overlay,
                   unrelated_key_in_submode, conflict_broken, modal_ops>>

EnterDeleteConfirm ==
    /\ NormalIdle
    /\ mode' = "delete_confirm"
    /\ mode_struct' = "DeleteConfirmState"
    /\ normalized' = TRUE
    /\ has_count' = FALSE
    /\ focus_owner' = DeriveFocusOwner("delete_confirm", modal_overlay)
    /\ UNCHANGED <<pending, has_prefix, has_leader,
                   pending_g, text_object_mod, operator, modal_overlay,
                   unrelated_key_in_submode, conflict_broken, modal_ops>>

\* ---------------------------------------------------------------------------
\* Visual mode actions
\* ---------------------------------------------------------------------------

VisualStartPendingG ==
    /\ mode = "visual" /\ normalized /\ ~pending_g
    /\ pending_g' = TRUE
    /\ UNCHANGED <<mode, mode_struct, normalized, pending, has_count, has_prefix, has_leader,
                   text_object_mod, operator, modal_overlay, focus_owner,
                   unrelated_key_in_submode, conflict_broken, modal_ops>>

VisualResolvePendingG ==
    /\ mode = "visual" /\ normalized /\ pending_g
    /\ \E exit_to_normal \in BOOLEAN :
           IF exit_to_normal
           THEN /\ mode' = "normal"
                /\ mode_struct' = "VisualState"
                /\ normalized' = FALSE
                /\ pending_g' = FALSE
                /\ text_object_mod' = "none"
                /\ unrelated_key_in_submode' = FALSE
                /\ focus_owner' = DeriveFocusOwner("normal", modal_overlay)
           ELSE /\ pending_g' = FALSE
                /\ unrelated_key_in_submode' = FALSE
                /\ UNCHANGED <<mode, mode_struct, normalized, text_object_mod, focus_owner>>
    /\ UNCHANGED <<pending, has_count, has_prefix, has_leader, operator,
                   modal_overlay, conflict_broken, modal_ops>>

VisualStartTextObj ==
    /\ mode = "visual" /\ normalized /\ text_object_mod = "none"
    /\ \E mod \in {"inner", "around"} : text_object_mod' = mod
    /\ UNCHANGED <<mode, mode_struct, normalized, pending, has_count, has_prefix, has_leader,
                   pending_g, operator, modal_overlay, focus_owner,
                   unrelated_key_in_submode, conflict_broken, modal_ops>>

VisualCompleteTextObj ==
    /\ mode = "visual" /\ normalized /\ text_object_mod # "none"
    /\ text_object_mod' = "none"
    /\ unrelated_key_in_submode' = FALSE
    /\ UNCHANGED <<mode, mode_struct, normalized, pending, has_count, has_prefix, has_leader,
                   pending_g, operator, modal_overlay, focus_owner,
                   conflict_broken, modal_ops>>

VisualUnrelatedKey ==
    /\ mode = "visual" /\ normalized /\ (pending_g \/ text_object_mod # "none")
    /\ IF ClearStuckSubModePending
       THEN /\ pending_g' = FALSE
            /\ text_object_mod' = "none"
            /\ unrelated_key_in_submode' = FALSE
       ELSE /\ unrelated_key_in_submode' = TRUE
            /\ UNCHANGED <<pending_g, text_object_mod>>
    /\ UNCHANGED <<mode, mode_struct, normalized, pending, has_count, has_prefix, has_leader,
                   operator, modal_overlay, focus_owner, conflict_broken, modal_ops>>

VisualExecuteOperator ==
    /\ mode = "visual" /\ normalized
    /\ \E next_mode \in {"normal", "insert"} :
           /\ mode' = next_mode
           /\ mode_struct' = "VisualState"
           /\ normalized' = FALSE
           /\ pending_g' = FALSE
           /\ text_object_mod' = "none"
           /\ unrelated_key_in_submode' = FALSE
           /\ focus_owner' = DeriveFocusOwner(next_mode, modal_overlay)
    /\ UNCHANGED <<pending, has_count, has_prefix, has_leader, operator,
                   modal_overlay, conflict_broken, modal_ops>>

VisualEnterCommand ==
    /\ mode = "visual" /\ normalized
    /\ mode' = "command"
    /\ mode_struct' = "VisualState"
    /\ normalized' = FALSE
    /\ pending_g' = FALSE
    /\ text_object_mod' = "none"
    /\ unrelated_key_in_submode' = FALSE
    /\ focus_owner' = DeriveFocusOwner("command", modal_overlay)
    /\ UNCHANGED <<pending, has_count, has_prefix, has_leader, operator,
                   modal_overlay, conflict_broken, modal_ops>>

VisualEscape ==
    /\ mode = "visual" /\ normalized
    /\ mode' = "normal"
    /\ mode_struct' = "VisualState"
    /\ normalized' = FALSE
    /\ pending_g' = FALSE
    /\ text_object_mod' = "none"
    /\ unrelated_key_in_submode' = FALSE
    /\ focus_owner' = DeriveFocusOwner("normal", modal_overlay)
    /\ UNCHANGED <<pending, has_count, has_prefix, has_leader, operator,
                   modal_overlay, conflict_broken, modal_ops>>

\* ---------------------------------------------------------------------------
\* OperatorPending mode actions
\* ---------------------------------------------------------------------------

OpPendingStartPendingG ==
    /\ mode = "operator_pending" /\ normalized /\ ~pending_g
    /\ pending_g' = TRUE
    /\ UNCHANGED <<mode, mode_struct, normalized, pending, has_count, has_prefix, has_leader,
                   text_object_mod, operator, modal_overlay, focus_owner,
                   unrelated_key_in_submode, conflict_broken, modal_ops>>

OpPendingStartTextObj ==
    /\ mode = "operator_pending" /\ normalized /\ text_object_mod = "none"
    /\ \E mod \in {"inner", "around"} : text_object_mod' = mod
    /\ UNCHANGED <<mode, mode_struct, normalized, pending, has_count, has_prefix, has_leader,
                   pending_g, operator, modal_overlay, focus_owner,
                   unrelated_key_in_submode, conflict_broken, modal_ops>>

OpPendingComplete ==
    /\ mode = "operator_pending" /\ normalized
    /\ LET next_mode == IF operator = "change" THEN "insert" ELSE "normal"
       IN /\ mode' = next_mode
          /\ mode_struct' = "State"
          /\ normalized' = TRUE
          /\ pending_g' = FALSE
          /\ text_object_mod' = "none"
          /\ operator' = "none"
          /\ unrelated_key_in_submode' = FALSE
          /\ focus_owner' = DeriveFocusOwner(next_mode, modal_overlay)
    /\ UNCHANGED <<pending, has_count, has_prefix, has_leader,
                   modal_overlay, conflict_broken, modal_ops>>

OpPendingUnrelatedKey ==
    /\ mode = "operator_pending" /\ normalized /\ (pending_g \/ text_object_mod # "none")
    /\ IF ClearStuckSubModePending
       THEN /\ mode' = "normal"
            /\ mode_struct' = "State"
            /\ normalized' = TRUE
            /\ pending_g' = FALSE
            /\ text_object_mod' = "none"
            /\ operator' = "none"
            /\ unrelated_key_in_submode' = FALSE
            /\ focus_owner' = DeriveFocusOwner("normal", modal_overlay)
       ELSE /\ unrelated_key_in_submode' = TRUE
            /\ UNCHANGED <<mode, mode_struct, normalized, pending_g, text_object_mod, operator, focus_owner>>
    /\ UNCHANGED <<pending, has_count, has_prefix, has_leader,
                   modal_overlay, conflict_broken, modal_ops>>

OpPendingEscape ==
    /\ mode = "operator_pending" /\ normalized
    /\ mode' = "normal"
    /\ mode_struct' = "State"
    /\ normalized' = TRUE
    /\ pending_g' = FALSE
    /\ text_object_mod' = "none"
    /\ operator' = "none"
    /\ unrelated_key_in_submode' = FALSE
    /\ focus_owner' = DeriveFocusOwner("normal", modal_overlay)
    /\ UNCHANGED <<pending, has_count, has_prefix, has_leader,
                   modal_overlay, conflict_broken, modal_ops>>

\* ---------------------------------------------------------------------------
\* Insert, Replace, DeleteConfirm, Command, Search exit transitions
\* ---------------------------------------------------------------------------

InsertEscape ==
    /\ mode = "insert" /\ normalized
    /\ mode' = "normal"
    /\ mode_struct' = "State"
    /\ normalized' = TRUE
    /\ focus_owner' = DeriveFocusOwner("normal", modal_overlay)
    /\ UNCHANGED <<pending, has_count, has_prefix, has_leader,
                   pending_g, text_object_mod, operator, modal_overlay,
                   unrelated_key_in_submode, conflict_broken, modal_ops>>

ReplaceEscape ==
    /\ mode = "replace" /\ normalized
    /\ mode' = "normal"
    /\ mode_struct' = "ReplaceState"
    /\ normalized' = FALSE
    /\ focus_owner' = DeriveFocusOwner("normal", modal_overlay)
    /\ UNCHANGED <<pending, has_count, has_prefix, has_leader,
                   pending_g, text_object_mod, operator, modal_overlay,
                   unrelated_key_in_submode, conflict_broken, modal_ops>>

DeleteConfirmDecide ==
    /\ mode = "delete_confirm" /\ normalized
    /\ mode' = "normal"
    /\ mode_struct' = "DeleteConfirmState"
    /\ normalized' = FALSE
    /\ focus_owner' = DeriveFocusOwner("normal", modal_overlay)
    /\ UNCHANGED <<pending, has_count, has_prefix, has_leader,
                   pending_g, text_object_mod, operator, modal_overlay,
                   unrelated_key_in_submode, conflict_broken, modal_ops>>

CommandFinish ==
    /\ mode = "command" /\ normalized
    /\ mode' = "normal"
    /\ mode_struct' = "CommandState"
    /\ normalized' = FALSE
    /\ focus_owner' = DeriveFocusOwner("normal", modal_overlay)
    /\ UNCHANGED <<pending, has_count, has_prefix, has_leader,
                   pending_g, text_object_mod, operator, modal_overlay,
                   unrelated_key_in_submode, conflict_broken, modal_ops>>

SearchFinish ==
    /\ mode = "search" /\ normalized
    /\ mode' = "normal"
    /\ mode_struct' = "SearchState"
    /\ normalized' = FALSE
    /\ focus_owner' = DeriveFocusOwner("normal", modal_overlay)
    /\ UNCHANGED <<pending, has_count, has_prefix, has_leader,
                   pending_g, text_object_mod, operator, modal_overlay,
                   unrelated_key_in_submode, conflict_broken, modal_ops>>

\* ---------------------------------------------------------------------------
\* VimState.normalize/1 & ModeTransitions.adjust/4
\* ---------------------------------------------------------------------------

NormalizeVimState ==
    /\ ~normalized
    /\ mode_struct' = ExpectedStruct(mode)
    /\ normalized' = TRUE
    /\ UNCHANGED <<mode, pending, has_count, has_prefix, has_leader,
                   pending_g, text_object_mod, operator, modal_overlay, focus_owner,
                   unrelated_key_in_submode, conflict_broken, modal_ops>>

\* ---------------------------------------------------------------------------
\* ModalOverlay lifecycle
\* ---------------------------------------------------------------------------

ModalOpen ==
    /\ normalized /\ modal_ops < MaxModals
    /\ \E m \in {"picker", "prompt", "completion_ready", "conflict"} :
           LET next == IF modal_overlay = "conflict" /\ m # "conflict"
                       THEN "conflict"
                       ELSE m
           IN /\ modal_overlay' = next
              /\ conflict_broken' = (conflict_broken \/ (modal_overlay = "conflict" /\ m # "conflict" /\ next # "conflict"))
              /\ focus_owner' = DeriveFocusOwner(mode, next)
              /\ modal_ops' = modal_ops + 1
    /\ UNCHANGED <<mode, mode_struct, normalized, pending, has_count, has_prefix, has_leader,
                   pending_g, text_object_mod, operator, unrelated_key_in_submode>>

ModalTransition ==
    /\ normalized /\ modal_ops < MaxModals
    /\ \E m \in {"picker", "prompt", "completion_ready", "conflict"} :
           /\ modal_overlay' = m
           /\ focus_owner' = DeriveFocusOwner(mode, m)
           /\ modal_ops' = modal_ops + 1
    /\ UNCHANGED <<mode, mode_struct, normalized, pending, has_count, has_prefix, has_leader,
                   pending_g, text_object_mod, operator, unrelated_key_in_submode, conflict_broken>>

ModalPutCompletionTrigger ==
    /\ normalized /\ modal_ops < MaxModals /\ modal_overlay = "none"
    /\ modal_overlay' = "completion_pending"
    /\ focus_owner' = DeriveFocusOwner(mode, "completion_pending")
    /\ modal_ops' = modal_ops + 1
    /\ UNCHANGED <<mode, mode_struct, normalized, pending, has_count, has_prefix, has_leader,
                   pending_g, text_object_mod, operator, unrelated_key_in_submode, conflict_broken>>

ModalResolveCompletion ==
    /\ normalized /\ modal_overlay = "completion_pending"
    /\ modal_overlay' = "completion_ready"
    /\ focus_owner' = DeriveFocusOwner(mode, "completion_ready")
    /\ UNCHANGED <<mode, mode_struct, normalized, pending, has_count, has_prefix, has_leader,
                   pending_g, text_object_mod, operator, unrelated_key_in_submode, conflict_broken, modal_ops>>

ModalCloseOrDismiss ==
    /\ normalized /\ modal_overlay # "none"
    /\ modal_overlay' = "none"
    /\ focus_owner' = DeriveFocusOwner(mode, "none")
    /\ UNCHANGED <<mode, mode_struct, normalized, pending, has_count, has_prefix, has_leader,
                   pending_g, text_object_mod, operator, unrelated_key_in_submode, conflict_broken, modal_ops>>

\* ---------------------------------------------------------------------------
\* Next-state relation & fairness
\* ---------------------------------------------------------------------------

EscapeToNormal ==
    \/ VisualEscape
    \/ OpPendingEscape
    \/ InsertEscape
    \/ ReplaceEscape
    \/ DeleteConfirmDecide
    \/ CommandFinish
    \/ SearchFinish

Next ==
    \/ NormalCount
    \/ NormalStartPending
    \/ NormalCompleteOrCancelPending
    \/ NormalSpace
    \/ NormalLeaderStep
    \/ NormalStartPrefix
    \/ NormalResolvePrefix
    \/ NormalEscape
    \/ NormalEnterInsert
    \/ NormalEnterVisual
    \/ NormalEnterOperatorPending
    \/ NormalEnterReplace
    \/ NormalEnterCommand
    \/ NormalEnterSearch
    \/ EnterDeleteConfirm
    \/ VisualStartPendingG
    \/ VisualResolvePendingG
    \/ VisualStartTextObj
    \/ VisualCompleteTextObj
    \/ VisualUnrelatedKey
    \/ VisualExecuteOperator
    \/ VisualEnterCommand
    \/ VisualEscape
    \/ OpPendingStartPendingG
    \/ OpPendingStartTextObj
    \/ OpPendingComplete
    \/ OpPendingUnrelatedKey
    \/ OpPendingEscape
    \/ InsertEscape
    \/ ReplaceEscape
    \/ DeleteConfirmDecide
    \/ CommandFinish
    \/ SearchFinish
    \/ NormalizeVimState
    \/ ModalOpen
    \/ ModalTransition
    \/ ModalPutCompletionTrigger
    \/ ModalResolveCompletion
    \/ ModalCloseOrDismiss

Spec ==
    Init /\ [][Next]_vars
         /\ WF_vars(NormalizeVimState)
         /\ WF_vars(EscapeToNormal)
         /\ WF_vars(NormalEscape)
         /\ WF_vars(ModalCloseOrDismiss)

\* ---------------------------------------------------------------------------
\* Invariants & Temporal Properties
\* ---------------------------------------------------------------------------

\* #5668 removed :visual_line and :visual_block from Mode.mode(); keep them excluded.
NoDeadVisualSubmodes == mode \notin {"visual_line", "visual_block"}

\* #5649: NormalSpace must not enter leader mode while a single-key pending operation (e.g. f) is active.
NoLeaderDuringPending == ~(has_leader /\ pending # "none")

\* #5649: an unrelated key in Visual or OperatorPending must not leave pending_g or text_object_mod stuck.
NoStuckPendingAfterUnrelatedKey == ~unrelated_key_in_submode

\* #5649: DeleteConfirm must own prompt focus even if a completion trigger is pending (completion_pending).
DeleteConfirmHasPromptFocus ==
    (mode = "delete_confirm" /\ modal_overlay \notin {"conflict", "prompt", "picker", "completion_ready"})
        => focus_owner = "prompt"

\* ModalOverlay.open/2 preserves an active conflict modal against non-conflict opens.
ConflictStickyOnOpen == ~conflict_broken

\* A normalized VimState always holds the expected struct for its mode.
NormalizedStructMatchesMode == normalized => mode_struct = ExpectedStruct(mode)

\* Every non-normal or unnormalized state has an enabled recovery step toward resting normal mode.
CanAlwaysReturnToNormal ==
    (mode # "normal" \/ ~normalized) => ENABLED (NormalizeVimState \/ EscapeToNormal)

\* Under weak fairness of normalization and escape, the editor always returns to resting normal mode.
Progress == []<>(mode = "normal" /\ normalized)

=============================================================================
