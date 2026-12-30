---------------------- MODULE FocusedSidebarAdmission ----------------------
EXTENDS Naturals, Sequences
CONSTANT Defect
VARIABLE shortcut

(* #6660, sidebar surface 7 and extension card surface 131. The input carries
 * a BEAM witness, not a new wire field.
 * Action/source table (paths in sources.txt; keyboard witness is the #6460 contract):
 * BeginOwner/Admit     | Input.Router walks overlay then surface handlers; Input.WhichKey,
 *                      | traditional SpaceLeader and Editing.owns_next_key? preserve ownership.
 *                      | ModalFSM RailKeyOwner and Normal pending/prefix/Describe transitions
 *                      | own these rules. Unclaimed input passes through to its underlying
 *                      | binding; sidebar field/Insert text is not a declared command.
 * Admit/TakeSuffix     | Input.Target.capture, Input.Ordered.admit/admit_behind_wait, and the
 * DrainQueued          | scoped key sequence owner capture once before draining predecessors.
 * OpenHelp/PressHelp   | State.WhichKey.open_scope/path and Input.WhichKey.press use the existing
 *                      | path as a presentation token, preserving the displayed key witness.
 * Select/Blur/Cover    | SidebarWorkflow and FocusOwner (derived focus/exclusive owner);
 *                      | ModalFSM RailCover/RailDismiss retain selection, not keyboard authority.
 * Hide/Reopen/Retire   | SidebarWorkflow, Sidebar/Entry/View, Publication and
 *                      | Extension.Instance.Contributions/ContributionCleanup.
 * ChangeOffer          | Sidebar.View/Offers.bind pin immutable row/control declarations.
 * Write/Present/ACK    | SidebarAdmission and FrameProtocol own transport; OutputPressure and
 *                      | OutputHandler.frame_applied install State.ExtensionSurfaces.displayed_sidebar_offer.
 * EmitPointer          | StructuredListView/PopoverCardView and GTK DrawerActions/popover_card
 *                      | emit from the committed presentation; GuiActionHandler routes by surface.
 * Resolve/Invoke       | Sidebar.Offers resolves both origins and repeats admission after
 *                      | Sidebar.Dispatch.run advice; Sidebar.invoke_bound/CallbackInvoker
 *                      | invoke the exact publication. Only pointers may acquire focus here.
 * ResolveCards         | PanelOffers.capture/frame_applied/displayed_action/dispatch_target;
 *                      | Publication.current? and CodeLease fence the trusted activation.
 *                      | ExtensionPublication models both ordinary bottom and semantic right cards;
 *                      | PopoverCardBuilder projects both onto surface 131.
 *)

Shared == INSTANCE SidebarAdmission WITH sidebar <- shortcut
Panel == INSTANCE ExtensionPublication WITH publication <- shortcut
None == Shared!None
Rails == {"rail-a", "rail-b"}
Cards == {"plain", "panel"}
IDs == Rails \cup Cards
Other(id) == CHOOSE other \in (IF id \in Cards THEN Cards ELSE Rails) : other # id

(* Two surface-7 contributions share the publisher, activation, action and wire
 * row number. Their IDs and logical items differ. Only one rail is displayed. *)
View(id, offer, life, activation) ==
    [provider |-> "extension", contribution |-> id, owner |-> "same_extension",
     offer |-> offer, life |-> life, activation |-> activation, first |-> <<id, "item1">>,
     enabled |-> TRUE, filterOpen |-> FALSE, queryVisible |-> FALSE]

SidebarAction(v) == Shared!Wire(v, 137, "visit", 1, 0, "")
Effect(v, target) == [target |-> target, owner |-> v.owner, activation |-> v.activation]

FocusCases == {"steady", "switch", "blur-reselect", "hidden", "reopen", "withdrawn", "replaced",
               "disabled", "reordered", "covered", "modal-roundtrip", "advice", "ordered-predecessor",
               "help-reopen", "help-blur"}
AckCases == {"staged", "wrong-generation", "wrong-sequence", "late-ack", "disabled-at-press"}
CardCases == {"card-steady", "card-switch", "card-activation"}
OwnerCases == {"picker", "completion", "pending", "normal-prefix", "describe", "leader-claim",
               "leader-miss", "cua-miss", "cua-unbound-miss", "space", "text", "unbound"}
HelpCases == {"help-reopen", "help-blur"}

(* Counterexample configs each select one real ordering and remove one rule. *)
Cases(slice) ==
    CASE Defect = "shortcut-owner-rebind" -> {"switch"}
      [] Defect = "shortcut-ignore-lineage" -> {"blur-reselect"}
      [] Defect = "shortcut-reacquire-life" -> {"replaced"}
      [] Defect = "shortcut-rebind-offer" -> {"reordered"}
      [] Defect = "shortcut-bind-at-drain" -> {"late-ack"}
      [] Defect = "shortcut-capture-after-predecessor" -> {"ordered-predecessor"}
      [] Defect = "shortcut-help-title-alias" -> {"help-reopen"}
      [] Defect = "shortcut-help-recaptures" -> {"help-blur"}
      [] Defect \in {"shortcut-use-staged", "sidebar-ack-ignores-generation", "sidebar-ack-ignores-seq"} ->
            {CASE Defect = "shortcut-use-staged" -> "staged"
                [] Defect = "sidebar-ack-ignores-generation" -> "wrong-generation"
                [] OTHER -> "wrong-sequence"}
      [] Defect = "shortcut-skip-advice-recheck" -> {"advice"}
      [] Defect = "shortcut-ignore-pending" -> {"pending", "normal-prefix"}
      [] Defect = "shortcut-ignore-leader" -> {"leader-miss"}
      [] Defect = "shortcut-ignore-modal" -> {"picker"}
      [] Defect = "shortcut-swallow-unbound" -> {"unbound", "cua-unbound-miss"}
      [] Defect = "shortcut-claimed-falls-through" -> {"blur-reselect"}
      [] Defect = "shortcut-raw-after-owner" -> {"describe", "leader-claim", "picker"}
      [] Defect = "shortcut-normal-after-success" -> {"steady"}
      [] Defect = "shortcut-drop-text" -> {"text"}
      [] Defect = "shortcut-card-rebind" -> {"card-switch"}
      [] Defect = "ignore-activation" -> {"card-activation"}
      [] Defect = "shortcut-focus-gates-pointer" -> {"steady"}
      [] Defect = "shortcut-double-dispatch" -> {"steady"}
      [] slice = "focus" -> FocusCases
      [] slice = "cards" -> CardCases
      [] slice = "ack" -> AckCases
      [] OTHER -> OwnerCases

Setup(c) ==
    CASE c = "staged" -> <<"write">>
      [] c = "wrong-generation" -> <<"write", "present", "bad-generation">>
      [] c = "wrong-sequence" -> <<"write", "present", "bad-sequence">>
      [] c = "late-ack" -> <<"write", "present">>
      [] c = "disabled-at-press" -> <<"disable", "write", "present", "ack">>
      [] c \in OwnerCases -> <<"write", "present", "ack", "begin-owner">>
      [] c \in HelpCases -> <<"write", "present", "ack", "open-help">>
      [] OTHER -> <<"write", "present", "ack">>

Disruption(c) ==
    CASE c = "switch" -> <<"switch", "write", "present", "ack">>
      [] c \in {"blur-reselect", "advice", "help-blur", "ordered-predecessor"} -> <<"blur", "reselect">>
      [] c = "help-reopen" -> <<"close-help", "open-help">>
      [] c \in {"cua-miss", "cua-unbound-miss"} -> <<"leader-passthrough">>
      [] c = "card-switch" -> <<"switch-card">>
      [] c = "card-activation" -> <<"replace-card-activation">>
      [] c = "hidden" -> <<"hide">>
      [] c = "reopen" -> <<"hide", "reopen", "write", "present", "ack">>
      [] c = "withdrawn" -> <<"withdraw">>
      [] c = "replaced" -> <<"withdraw", "replace", "write", "present", "ack">>
      [] c = "disabled" -> <<"disable", "write", "present", "ack">>
      [] c = "reordered" -> <<"reorder", "write", "present", "ack">>
      [] c = "covered" -> <<"cover">>
      [] c = "modal-roundtrip" -> <<"cover", "dismiss">>
      [] c = "late-ack" -> <<"ack">>
      [] OTHER -> <<>>

Recovery(c) ==
    CASE c = "staged" -> <<"present", "ack">>
      [] c \in {"wrong-generation", "wrong-sequence"} -> <<"ack">>
      [] c = "hidden" -> <<"reopen", "write", "present", "ack">>
      [] c = "withdrawn" -> <<"replace", "write", "present", "ack">>
      [] c \in {"disabled", "disabled-at-press"} -> <<"enable", "write", "present", "ack">>
      [] c = "covered" -> <<"dismiss">>
      [] c = "help-blur" -> <<"close-help", "open-help">>
      [] c = "card-activation" -> <<"reoffer-cards", "write", "present", "ack">>
      [] c \in OwnerCases -> <<"settle-owner">>
      [] OTHER -> <<>>

(* Release can race each step of the active disturbance, including the native
 * commit and BEAM ACK. Keep exact witnesses for the disabled-rule configs,
 * the in-admission predecessor, and the prior-help and advice boundaries. *)
CutPoints(c) ==
    IF Defect # "none" \/ c \in HelpCases \cup {"advice", "ordered-predecessor", "cua-miss", "cua-unbound-miss"}
    THEN {Len(Disruption(c))}
    ELSE 0..Len(Disruption(c))

HoldForms(c) ==
    CASE c \in HelpCases -> {"help"}
      [] c = "ordered-predecessor" -> {"queued"}
      [] OTHER -> {"queued", "prefix"}

CardOrder == <<"plain", "panel">>
CardOffer(id, first) == first + (IF id = "plain" THEN 0 ELSE 1)
CardView(id, first, activation) == View(id, CardOffer(id, first), 1, activation)
CardPlacement(kind) == IF kind = "plain" THEN "dock_bottom" ELSE "dock_right"
IsPanel(s) == s.initialID \in Cards

\* Both cards use ExtensionPublication's real composite keys and share a source,
\* even the same local ID. Card order is not the action resolver's lookup key.
PanelHead(activation) ==
    Panel!Snapshot(1, activation, Panel!Rows(Panel!Source(1, 1, activation)), CardOrder)
PanelActivation(s) == s.cardHead.rows[s.live.contribution].key.source.activation
PanelBinding(s) ==
    LET cards == Panel!Cards(s.cardHead, s.cardFirst)
    IN [cards |-> [i \in DOMAIN cards |->
           [cardID |-> cards[i].cardID, offer |-> cards[i].offer, controls |-> cards[i].controls,
            placement |-> CardPlacement(cards[i].cardID.kind)]]]

CardInput(s, frame) ==
    LET cards == frame.view.cards
        card == cards[IF s.live.contribution = "plain" THEN 1 ELSE 2]
        target == card.controls[1]
    IN [target |-> target, wire |-> Panel!Wire(card.offer, target)]

ResolveCards(s, frame, wire) ==
    IF frame = None THEN None
    ELSE LET target == Panel!ResolveCurrent(frame.view, s.cardHead, wire)
         IN IF target = Panel!No THEN None ELSE target

Init(slice) ==
    \E c \in Cases(slice) :
      \E id \in IF c \in CardCases THEN Cards ELSE Rails :
       \E form \in HoldForms(c), cut \in CutPoints(c) :
        shortcut = [scenario |-> c, initialID |-> id, form |-> form, cut |-> cut, cardFirst |-> 1,
                   stage |-> "setup", step |-> 1,
                   live |-> IF id \in Cards THEN CardView(id, 1, 1) ELSE View(id, 1, 1, 1),
                   cardHead |-> IF id \in Cards THEN PanelHead(1) ELSE None,
                   selected |-> id, lineage |-> 1, blocker |-> "none", serial |-> 0,
                   written |-> None, presented |-> None, acked |-> None, bound |-> None,
                   help |-> None, helpToken |-> 0, freshHelp |-> None,
                   request |-> None, checked |-> None, first |-> None, fresh |-> None, pointer |-> None]

Select(s, id) == IF s.selected = id THEN s
                 ELSE [s EXCEPT !.selected = id, !.lineage = @ + 1]

(* Cover interrupts the effective focus even though the registry still selects the
 * rail. Scope prefixes and physical keys do not inherit permission on dismissal. *)
Cover(s) == [s EXCEPT !.blocker = "picker", !.lineage = @ + 1]
Dismiss(s) == [s EXCEPT !.blocker = "none", !.lineage = @ + 1]

Ack(s, status) ==
    LET f == s.written
        g == f.generation + (IF status = "bad-generation" THEN 1 ELSE 0)
        n == f.seq + (IF status = "bad-sequence" THEN 1 ELSE 0)
    IN [s EXCEPT !.acked = IF Shared!ExactAck(f, g, n) THEN f ELSE @,
                 !.bound = IF Shared!AcceptsAck(f, g, n) THEN f ELSE @,
                 !.written = IF Shared!AcceptsAck(f, g, n) THEN None ELSE @]

ReadyFor(s, op) ==
    CASE op = "write" -> s.written = None
      [] op = "present" -> s.written # None
      [] op = "ack" -> s.written # None /\ s.presented = s.written
      [] op \in {"bad-generation", "bad-sequence"} -> s.written # None
      [] OTHER -> TRUE

Active(s, frame) ==
    IF frame = None \/ s.live = None THEN FALSE
    ELSE /\ s.selected = s.live.contribution
         /\ IF IsPanel(s)
            THEN ResolveCards(s, frame, CardInput(s, frame).wire) # None
            ELSE Shared!ResolveBound(frame, s.live, SidebarAction(s.live)) # None

Stamp(s, frame) ==
    IF IsPanel(s)
    THEN LET sample == CardInput(s, frame) IN
         [view |-> s.live, lineage |-> s.lineage, wire |-> sample.wire, target |-> sample.target]
    ELSE [view |-> frame.view, lineage |-> s.lineage, wire |-> SidebarAction(frame.view),
          target |-> Shared!Target(frame.view, SidebarAction(frame.view))]

(* A CUA leader miss closes the WhichKey walk and passes through. A Vim
 * leader miss is resolved in the mode instead. Neither grants new authority
 * to a key that was already stale. *)
CuaMiss(s) == s.blocker \in {"cua-miss", "cua-unbound-miss"}
SurfaceCandidate(s) == s.blocker = "none" \/ CuaMiss(s)

(* Projection of RailKeyOwner plus the focused field text path. "completion"
 * stands for a claimed completion key. Normal's unmodified Space is not
 * Insert/field text. *)
ShortcutOwnsKey(s) ==
    /\ s.selected \in IDs
    /\ CASE SurfaceCandidate(s) -> TRUE
         [] s.blocker \in {"pending", "normal-prefix", "describe"} -> Defect = "shortcut-ignore-pending"
         [] s.blocker \in {"leader-claim", "leader-miss", "space"} -> Defect = "shortcut-ignore-leader"
         [] s.blocker = "picker" -> Defect = "shortcut-ignore-modal"
         [] OTHER -> FALSE

Capture(s) ==
    LET frame == IF Defect = "shortcut-use-staged" THEN s.written ELSE s.bound IN
    IF ShortcutOwnsKey(s) /\ Active(s, frame) THEN Stamp(s, frame) ELSE None

\* The oracle uses genuine ACK history, not the installed binding or its matcher.
AdmissionTruth(s) ==
    IF ~SurfaceCandidate(s) \/ s.acked = None \/ s.live = None \/ s.selected # s.live.contribution
    THEN None
    ELSE IF IsPanel(s)
         THEN LET sample == CardInput(s, s.acked) IN
              IF sample.target.key.source.activation = PanelActivation(s) /\ sample.wire.offer = s.live.offer
              THEN Stamp(s, s.acked) ELSE None
         ELSE IF s.acked.view = s.live /\ s.live.enabled
              THEN Stamp(s, s.acked) ELSE None

OpenHelp(s) ==
    [s EXCEPT !.helpToken = @ + 1,
              !.help = [title |-> "Sidebar", path |-> s.helpToken + 1,
                        stamp |-> Capture(s), truth |-> AdmissionTruth(s)]]

Change(s, op) ==
    CASE op = "write" -> [s EXCEPT !.serial = @ + 1,
         !.written = Shared!Frame(s.serial + 1, IF IsPanel(s) THEN PanelBinding(s) ELSE s.live)]
      [] op = "present" -> [s EXCEPT !.presented = s.written]
      [] op \in {"ack", "bad-generation", "bad-sequence"} -> Ack(s, op)
      [] op = "begin-owner" -> [s EXCEPT !.blocker = IF s.scenario = "unbound" THEN "none" ELSE s.scenario]
      [] op \in {"leader-passthrough", "settle-owner"} -> [s EXCEPT !.blocker = "none"]
      [] op = "switch-card" -> LET id == Other(s.initialID) IN
           Select([s EXCEPT !.live = CardView(id, s.cardFirst, s.live.activation)], id)
      \* Withdraw and re-admit in Publication without accepting another frame.
      \* The old display and input focus still name their prior card.
      [] op = "replace-card-activation" -> [s EXCEPT !.cardHead = PanelHead(PanelActivation(s) + 1)]
      [] op = "reoffer-cards" ->
           [s EXCEPT !.cardFirst = @ + Len(CardOrder),
                     !.live = CardView(s.selected, s.cardFirst + Len(CardOrder), PanelActivation(s))]
      [] op = "open-help" -> OpenHelp(s)
      [] op = "close-help" -> [s EXCEPT !.help = None]
      [] op = "switch" -> LET id == Other(s.initialID) IN
           Select([s EXCEPT !.live = View(id, 2, 1, 1)], id)
      [] op = "blur" -> Select(s, "editor")
      [] op = "reselect" -> Select(s, s.initialID)
      [] op \in {"hide", "withdraw"} -> Select([s EXCEPT !.live = None, !.bound = None], "editor")
      [] op \in {"reopen", "replace"} ->
           Select([s EXCEPT !.live = View(s.initialID, 2, 2, IF op = "replace" THEN 2 ELSE 1)], s.initialID)
      [] op \in {"disable", "enable"} ->
           [s EXCEPT !.live.enabled = (op = "enable"), !.live.offer = @ + 1]
      [] op = "reorder" ->
           [s EXCEPT !.live.first = <<s.initialID, "item2">>, !.live.offer = @ + 1]
      [] op = "cover" -> Cover(s)
      [] op = "dismiss" -> Dismiss(s)

ApplyPlan(plan) ==
    /\ shortcut.step <= Len(plan)
    /\ LET op == plan[shortcut.step]
       IN /\ ReadyFor(shortcut, op)
          /\ shortcut' = [Change(shortcut, op) EXCEPT !.step = @ + 1]

KeyRequest(s, boundKey) ==
    LET claim == IF ShortcutOwnsKey(s) THEN (IF boundKey THEN "shortcut" ELSE "underlying") ELSE s.blocker
        expected == IF SurfaceCandidate(s) THEN (IF boundKey THEN "shortcut" ELSE "underlying") ELSE s.blocker
    IN [origin |-> "key",
        stamp |-> IF claim = "shortcut" THEN Capture(s) ELSE None,
        truth |-> IF expected = "shortcut" THEN AdmissionTruth(s) ELSE None,
        owner |-> claim, expectedOwner |-> expected, cuaMiss |-> CuaMiss(s)]

HelpRequest(s) ==
    [origin |-> "help", stamp |-> s.help.stamp, truth |-> s.help.truth,
     owner |-> "shortcut", expectedOwner |-> "shortcut", cuaMiss |-> FALSE,
     path |-> s.help.path, title |-> s.help.title]

\* For ordered-predecessor, this is Ordered.admit entry, before the internal
\* drain. For prefix it is the first key, not the suffix. No case changes the
\* generic ordered stream or re-captures the witness at routing.
Admit ==
    /\ shortcut.stage = "setup"
    /\ shortcut.step > Len(Setup(shortcut.scenario))
    /\ shortcut' = [shortcut EXCEPT !.request = IF shortcut.form = "help" THEN HelpRequest(shortcut)
                         ELSE KeyRequest(shortcut, shortcut.scenario \notin {"unbound", "cua-unbound-miss"}),
                     !.step = 1,
                    !.stage = IF shortcut.scenario = "advice" THEN "held-after-plan" ELSE "held"]

CurrentStamp(s, stamp) ==
    IF stamp = None \/ s.live = None THEN FALSE
    ELSE /\ s.selected = stamp.view.contribution
         /\ <<s.live.contribution, s.live.life, s.live.offer>> =
            <<stamp.view.contribution, stamp.view.life, stamp.view.offer>>
         \* For cards, the activation in the captured offer is checked by
         \* Panel.ResolveCurrent against Publication, independently of focus.
         /\ (IsPanel(s) \/ s.live.activation = stamp.view.activation)
         /\ (Defect = "shortcut-ignore-lineage" \/ stamp.lineage = s.lineage)

EffectiveStamp(s, stamp) ==
    CASE Defect \in {"shortcut-owner-rebind", "shortcut-card-rebind"} ->
           IF stamp = None \/ s.live = None THEN None
           ELSE IF stamp.view.owner = s.live.owner THEN Capture(s) ELSE None
      [] Defect = "shortcut-reacquire-life" ->
           IF stamp = None \/ s.live = None THEN None
           ELSE IF stamp.view.contribution = s.live.contribution THEN Capture(s) ELSE None
      [] Defect = "shortcut-rebind-offer" ->
           IF stamp = None \/ s.live = None THEN None
           ELSE IF /\ stamp.lineage = s.lineage
                   /\ <<stamp.view.contribution, stamp.view.life, stamp.view.activation>> =
                      <<s.live.contribution, s.live.life, s.live.activation>>
                THEN Capture(s) ELSE None
      [] Defect = "shortcut-bind-at-drain" /\ stamp = None -> Capture(s)
      [] Defect = "shortcut-capture-after-predecessor" -> Capture(s)
      [] OTHER -> stamp

(* Pointer and keyboard converge here. Only a keyboard origin proves focus;
 * neither branch looks up a new target from the current action text. *)
HelpPathCurrent(s, req) ==
    IF s.help = None THEN FALSE
    ELSE IF Defect = "shortcut-help-title-alias" THEN req.title = s.help.title
    ELSE req.path = s.help.path

Resolve(s, req) ==
    LET stamp == CASE req.origin = "key" -> EffectiveStamp(s, req.stamp)
                   [] req.origin = "help" /\ Defect = "shortcut-help-recaptures" -> Capture(s)
                   [] OTHER -> req.stamp
    IN IF stamp = None \/ (req.origin = "key" /\ req.owner # "shortcut") THEN None
       ELSE IF req.origin = "help" /\ ~HelpPathCurrent(s, req) THEN None
       ELSE IF s.blocker = "picker" /\ Defect # "shortcut-ignore-modal" THEN None
       ELSE IF req.origin # "pointer" /\ (~ShortcutOwnsKey(s) \/ ~CurrentStamp(s, stamp)) THEN None
       ELSE IF req.origin = "pointer" /\ Defect = "shortcut-focus-gates-pointer" /\ s.selected = "editor" THEN None
       ELSE LET bound == IF Defect = "shortcut-use-staged" THEN s.written ELSE s.bound
                target == IF IsPanel(s) THEN ResolveCards(s, bound, stamp.wire)
                          ELSE Shared!ResolveBound(bound, s.live, stamp.wire)
            IN IF target = None THEN None ELSE Effect(s.live, target)

Expected(s, req) ==
    LET atPress == req.truth IN
    IF atPress = None \/ s.live = None \/ s.blocker = "picker" THEN None
    ELSE IF req.origin = "help" /\ (IF s.help = None THEN TRUE ELSE req.path # s.help.path) THEN None
    ELSE IF /\ s.acked # None
            /\ s.live = atPress.view
            /\ (IF IsPanel(s)
                THEN /\ CardInput(s, s.acked).wire = atPress.wire
                     /\ atPress.target.key.source.activation = PanelActivation(s)
                ELSE s.acked.view = atPress.view)
            /\ s.live.enabled
            /\ (req.origin = "pointer" \/
                   (s.blocker = "none" /\ s.selected = atPress.view.contribution /\ s.lineage = atPress.lineage))
         THEN Effect(atPress.view, atPress.target)
         ELSE None

ResolveFirst ==
    /\ shortcut' = [shortcut EXCEPT !.checked = Resolve(shortcut, shortcut.request), !.stage = "advice"]

TakeSuffix ==
    /\ shortcut.stage = "held-after-plan"
    /\ shortcut.form = "prefix"
    /\ ResolveFirst

DrainQueued ==
    /\ shortcut.stage = "held-after-plan"
    /\ shortcut.form = "queued"
    /\ ResolveFirst

PressHelp ==
    /\ shortcut.stage = "held-after-plan"
    /\ shortcut.form = "help"
    /\ ResolveFirst

Runs(answer) == IF answer = None THEN <<>> ELSE <<answer>>

\* These are externally distinguishable results of the sampled key, not just
\* router labels. Each sequence also exposes a duplicate raw or normal effect.
KeyEffects(owner, cuaMiss, actions) ==
    LET before == IF cuaMiss THEN <<"close-cua-leader">> ELSE <<>>
        after == CASE owner = "shortcut" -> [i \in DOMAIN actions |-> "declared-extension-action"]
                   [] owner = "pointer" -> [i \in DOMAIN actions |-> "pointer-action"]
                   [] owner = "underlying" -> <<"underlying-binding-ran">>
                   [] owner = "picker" -> <<"picker-selected">>
                   [] owner = "completion" -> <<"completion-accepted">>
                   [] owner = "pending" -> <<"character-replaced">>
                   [] owner = "normal-prefix" -> <<"document-prefix-command-ran">>
                   [] owner = "describe" -> <<"describe-result-shown">>
                   [] owner = "leader-claim" -> <<"leader-command-ran">>
                   [] owner = "leader-miss" -> <<"vim-leader-cleared">>
                   [] owner = "space" -> <<"vim-leader-started">>
                   [] owner = "text" -> <<"field-character-inserted">>
    IN before \o after

ObservedEffects(req, actions) ==
    LET effects == KeyEffects(req.owner, req.cuaMiss, actions) IN
    CASE Defect = "shortcut-swallow-unbound" /\ req.owner = "underlying" -> <<>>
      [] Defect = "shortcut-claimed-falls-through" /\ req.owner = "shortcut" /\ actions = <<>> ->
           effects \o <<"underlying-binding-ran">>
      [] Defect = "shortcut-raw-after-owner" /\ req.owner \in {"describe", "leader-claim", "picker"} ->
           effects \o <<"raw-extension-key-ran">>
      [] Defect = "shortcut-normal-after-success" /\ req.owner = "shortcut" /\ actions # <<>> ->
           effects \o <<"underlying-binding-ran">>
      [] Defect = "shortcut-drop-text" /\ req.owner = "text" -> <<>>
      [] OTHER -> effects

Outcome(s, answer) ==
    LET req == s.request
        actual == IF answer # None /\ Defect = "shortcut-double-dispatch" THEN <<answer, answer>> ELSE Runs(answer)
        exact == Runs(Expected(s, req))
    IN [actual |-> actual, expected |-> exact, admitted |-> req.truth,
        effects |-> ObservedEffects(req, actual),
        expectedEffects |-> KeyEffects(req.expectedOwner, req.cuaMiss, exact)]

Invoke(s) == Outcome(s, Resolve(s, s.request))

InvokeFirst ==
    /\ shortcut.stage = "advice"
    /\ (shortcut.scenario # "advice" \/ shortcut.step > Len(Disruption("advice")))
    /\ LET outcome == IF shortcut.checked = None \/ Defect = "shortcut-skip-advice-recheck"
                      THEN Outcome(shortcut, shortcut.checked) ELSE Invoke(shortcut)
       IN shortcut' = [shortcut EXCEPT !.request = None, !.first = outcome, !.stage = "finish-disruption"]

StartRecovery ==
    /\ shortcut.stage = "finish-disruption"
    /\ shortcut.step > Len(Disruption(shortcut.scenario))
    /\ shortcut' = [shortcut EXCEPT !.stage = "recover", !.step = 1]

AdmitFreshKey ==
    /\ shortcut.stage = "recover"
    /\ shortcut.step > Len(Recovery(shortcut.scenario))
    /\ shortcut' = [shortcut EXCEPT !.request = KeyRequest(shortcut, TRUE), !.stage = "fresh-key"]

InvokeFreshKey ==
    /\ shortcut.stage = "fresh-key"
    /\ shortcut' = [shortcut EXCEPT !.fresh = Invoke(shortcut), !.request = None,
                    !.stage = IF shortcut.scenario \in HelpCases THEN "fresh-help" ELSE "pointer-blur"]

FreshHelp ==
    /\ shortcut.stage = "fresh-help"
    /\ LET outcome == Invoke([shortcut EXCEPT !.request = HelpRequest(shortcut)]) IN
       shortcut' = [shortcut EXCEPT !.freshHelp = outcome, !.help = None, !.stage = "pointer-blur"]

EmitPointer ==
    /\ shortcut.stage = "pointer-blur"
    /\ LET s == Select(shortcut, "editor")
           frame == s.presented
           stamp == Stamp(s, frame)
       IN shortcut' = [s EXCEPT !.request = [origin |-> "pointer", stamp |-> stamp, truth |-> stamp,
                                             owner |-> "pointer", expectedOwner |-> "pointer", cuaMiss |-> FALSE],
                       !.stage = "pointer"]

InvokePointer ==
    /\ shortcut.stage = "pointer"
    /\ LET outcome == Invoke(shortcut)
           s == IF outcome.actual = <<>> THEN shortcut ELSE Select(shortcut, shortcut.live.contribution)
       IN shortcut' = [s EXCEPT !.pointer = outcome, !.request = None, !.stage = "done"]

Next ==
    \/ shortcut.stage = "setup" /\ (ApplyPlan(Setup(shortcut.scenario)) \/ Admit)
    \/ shortcut.stage = "held" /\
       IF shortcut.step <= shortcut.cut THEN ApplyPlan(Disruption(shortcut.scenario))
       ELSE shortcut' = [shortcut EXCEPT !.stage = "held-after-plan"]
    \/ TakeSuffix
    \/ DrainQueued
    \/ PressHelp
    \/ shortcut.stage = "advice" /\ shortcut.scenario = "advice" /\ ApplyPlan(Disruption("advice"))
    \/ InvokeFirst
    \/ shortcut.stage = "finish-disruption" /\ ApplyPlan(Disruption(shortcut.scenario))
    \/ StartRecovery
    \/ shortcut.stage = "recover" /\ ApplyPlan(Recovery(shortcut.scenario))
    \/ AdmitFreshKey
    \/ InvokeFreshKey
    \/ FreshHelp
    \/ EmitPointer
    \/ InvokePointer

FirstExact ==
    IF shortcut.first = None THEN TRUE
    ELSE /\ shortcut.first.actual = shortcut.first.expected
         /\ (shortcut.first.admitted # None <=>
               shortcut.scenario \in FocusCases \cup CardCases \cup {"cua-miss"})
         /\ (shortcut.cut = Len(Disruption(shortcut.scenario)) =>
             Len(shortcut.first.expected) = (IF shortcut.scenario \in {"steady", "card-steady", "cua-miss"} THEN 1 ELSE 0))
         /\ (shortcut.scenario = "advice" => shortcut.checked # None)
OwnerExclusive == shortcut.first = None \/ shortcut.first.effects = shortcut.first.expectedEffects
FreshExact == IF shortcut.fresh = None THEN TRUE
              ELSE /\ Len(shortcut.fresh.actual) = 1
                   /\ shortcut.fresh.actual = shortcut.fresh.expected
                   /\ shortcut.fresh.effects = <<"declared-extension-action">>
                   /\ (shortcut.freshHelp # None =>
                        /\ shortcut.freshHelp.actual = shortcut.freshHelp.expected
                        /\ shortcut.freshHelp.actual = shortcut.fresh.actual
                        /\ shortcut.freshHelp.effects = <<"declared-extension-action">>)
PointerSameTarget == IF shortcut.pointer = None THEN TRUE
                     ELSE /\ shortcut.pointer.effects = <<"pointer-action">>
                          /\ shortcut.pointer.actual = shortcut.pointer.expected
                          /\ shortcut.pointer.actual = shortcut.fresh.actual
OnlyExactAck == shortcut.bound = None \/ shortcut.bound = shortcut.acked

(* The finite recovery programme plus fairness requires real post-recovery presses
 * and a visible/unfocused pointer to run. The documented sample is not an
 * implication with an unreachable antecedent: neither failed capture nor a
 * dead-ended branch can fulfill this property. *)
Finished == <>(shortcut.stage = "done")
=============================================================================
