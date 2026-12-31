----------------------- MODULE ExtensionPublication -----------------------
EXTENDS Naturals, Sequences, FiniteSets

(* Action to code map (sources.txt tracks the existing paths).
 * A row value stands for the exact published action semantics, including its handler, enablement and payload rules. Changing those semantics changes this value even when the visible text and row ID stay the same. Incarnation changes on hide/reopen, independent of row value.
 * Activate, ReplaceChild, BeginWithdrawal, FinishWithdrawal, QueueSource, DeliverSource: Minga.Extension.Instance, Instance.RuntimeTransition, Instance.QuiescenceTransition, Instance.Contributions and ContributionCleanup. The queued envelope stands for work or a monitor signal already dispatched by the outgoing source.
 * DeliverSiblingVisibility: Panel.set default SDK/host routing can deliver a queued write to the other editor. The receiving publication owner checks the envelope against its own editor and contribution identity before applying the same visibility update.
 * Stage, Publish, WakeEditor: the new generation-owned publication owner. SDK Panel.set and SemanticUI.Registry.register_many route here; only the owner stages indexes, replaces the version head, and sends the typed Minga.Events wakeup. BeginWithdrawal uses the same write authority to remove its exact activation and retire admission before lease drain.
 * Capture: MingaEditor.State.ExtensionSurfaces, RenderPipeline.FrameIntent and Layout.FooterOverlays. Editor captures a version and binds the projected card and control identities for its intent.
 * Render, Discard: MingaEditor.Renderer, ExtensionPanelBuilder and PopoverCardBuilder. Look up the pinned rows/placement, or discard and request recapture. Cache identity includes the same publication/offer binding. Stable card IDs use the complete contribution identity.
 * Commit: PopoverCardEncoder, rust/minga-frontend-core Chrome's popover card staging, macOS PopoverCardCollectionState and GTK popover_card. Frontend.Manager and Manager.OutputHandler correlate accepted frame_applied and subsequent input in subscriber order. One frontend installs the complete frame; the shared frame protocol separately models ACK/transport/cache recovery.
 * QueueClick: macOS PopoverCardView and GTK popover_card emit surface 131 action intent from the committed card. Click history below represents what the user saw; it is never sent to or consulted by the resolver.
 * AdmitClick: GuiActionHandler routes surface 131 to PanelOffers.displayed_action/dispatch_target; Publication checks live activation, visibility and target; CallbackInvoker and CodeLease acquire the source lease before invocation.
 * StartJob, FinishJob, DeliverResult: MingaEditor.EffectScheduler and CallbackInvoker. The effect result records the job's original binding and generation at completion, independently of its eventual delivery.
 * LoseOwner, StartOwner: MingaEditor.GenerationSupervisor and ExtensionSurfaces. Teardown invalidates the table, Editor offers and workers together. The frontend and its already-queued input may survive. Start empty under a fresh epoch and reactivate through trusted source lifetime.
 * ClickSibling: the same commit, click and admission path witnessed in a separate editor while editor 1 changes. The sibling starts with the same contributor label, local action, contribution ID, and numeric activation value.
 *)

CONSTANT Defect
VARIABLE publication

P == publication
No == [present |-> FALSE]
PanelKinds == {"plain", "panel", "dashboard_section"}
InitialOrder == <<"plain", "panel", "dashboard_section">>
SemanticKinds == {"panel", "dashboard_section", "transcript_enrichment"}
Kinds == PanelKinds \cup SemanticKinds
RowSlots == Kinds \cup {"old-entry", "other-source"}
SourceOps == {"visibility", "publication", "cleanup", "down"}
Surface == 131

Source(editor, epoch, activation) == [editor |-> editor, epoch |-> epoch, activation |-> activation]
SlotKind(slot) == CASE slot = "old-entry" -> "transcript_enrichment"
                    [] slot = "other-source" -> "dashboard_section"
                    [] OTHER -> slot

Key(source, slot) == [source |-> source, kind |-> SlotKind(slot),
                      id |-> IF slot = "old-entry" THEN "old-id" ELSE "shared-id"]
Row(source, slot, value, incarnation, visible) ==
    [key |-> Key(source, slot), value |-> value, incarnation |-> incarnation, visible |-> visible]
EmptyRows == [slot \in RowSlots |-> No]
Rows(source) == [slot \in RowSlots |-> IF slot = "other-source" THEN No ELSE Row(source, slot, 1, 1, TRUE)]
OtherSource(epoch) == Source(1, epoch, 3)
OtherSourceRow(epoch) == Row(OtherSource(epoch), "other-source", 1, 1, TRUE)
Snapshot(epoch, rev, rows, order) == [epoch |-> epoch, rev |-> rev, rows |-> rows, order |-> order]
Version(snapshot) == <<snapshot.epoch, snapshot.rev>>
CurrentSource == Source(1, P.head.epoch, P.activation)
Sibling == Snapshot(1, 1, Rows(Source(2, 1, 1)), InitialOrder)
InitialHead == Snapshot(1, 1, Rows(Source(1, 1, 1)), InitialOrder)

Initial ==
    [ up |-> TRUE, phase |-> "inactive", activation |-> 0, child |-> 0, childSeq |-> 0,
      head |-> Snapshot(1, 0, EmptyRows, InitialHead.order), staged |-> No, wakeup |-> FALSE, due |-> FALSE, dirty |-> TRUE,
      offerSeq |-> Len(InitialOrder), binding |-> No, intent |-> No, frame |-> No, display |-> No,
      click |-> No, attempts |-> 0, job |-> No, result |-> No, effect |-> No,
      sibling |-> Sibling, siblingReceipt |-> No,
      message |-> No, sent |-> FALSE, rejected |-> FALSE,
      batch |-> FALSE, plainWrite |-> FALSE, visibility |-> 0 ]

PublicationInit == P = Initial

Visible(snapshot, kind) == IF snapshot.rows[kind] = No THEN FALSE ELSE snapshot.rows[kind].visible
VisibleOrder(snapshot) == SelectSeq(snapshot.order, LAMBDA kind: Visible(snapshot, kind))
Control(row, name, form, rowID, aux, payload, enabled) ==
    [key |-> row.key, incarnation |-> row.incarnation, value |-> row.value,
     name |-> name, form |-> form, rowID |-> rowID, aux |-> aux, payload |-> payload, enabled |-> enabled]
Controls(row) ==
    <<Control(row, "apply", "simple", 0, 0, "", TRUE),
      Control(row, "apply", "payload", 1, 7, <<"one", "two", "three">>[row.value], TRUE),
      Control(row, "disabled", "simple", 0, 0, "", FALSE),
      Control(row, "apply", "payload", 0, 0, "", TRUE)>>

CardIdentity(key) == IF Defect = "native-card-alias" THEN [key EXCEPT !.kind = "same-kind"] ELSE key

Cards(snapshot, firstOffer) ==
    LET order == VisibleOrder(snapshot) IN
    [i \in DOMAIN order |-> LET row == snapshot.rows[order[i]] IN
         [cardID |-> CardIdentity(row.key), offer |-> firstOffer + i - 1, controls |-> Controls(row)]]

\* Chrome retains the last card staged for each presentation ID on this surface.
NativeCards(cards) ==
    LET survivors == SelectSeq([i \in DOMAIN cards |-> i], LAMBDA i:
        ~\E j \in DOMAIN cards: j > i /\ cards[j].cardID = cards[i].cardID)
    IN [i \in DOMAIN survivors |-> cards[survivors[i]]]

ReplacementRow(rows, source, kind, value) ==
    Row(source, kind, value,
        IF rows[kind] = No THEN 1 ELSE rows[kind].incarnation,
        IF rows[kind] = No THEN TRUE ELSE rows[kind].visible)

Batch(rows, source, value) ==
    [slot \in RowSlots |-> CASE slot \in SemanticKinds -> ReplacementRow(rows, source, slot, value)
                             [] slot = "old-entry" /\ Defect # "retain-omitted-entry" -> No
                             [] slot = "other-source" /\ Defect = "drop-other-source" -> No
                             [] OTHER -> rows[slot]]

NextSnapshot(rows, order) == Snapshot(P.head.epoch, P.head.rev + 1, rows, order)
Staged(reason, rows, order) == [reason |-> reason, snapshot |-> NextSnapshot(rows, order)]

Stage(which) ==
    /\ P.up /\ P.phase = "active" /\ P.staged = No
    /\ CASE which = "valid" -> /\ ~P.batch
                               /\ P' = [P EXCEPT !.batch = TRUE,
                                        !.staged = Staged("valid", Batch(P.head.rows, CurrentSource, 2), <<"panel", "plain", "dashboard_section">>),
                                        !.due = @ \/ Defect = "early-wakeup"]
         [] which = "invalid" -> /\ ~P.rejected
                                 /\ P' = [P EXCEPT !.rejected = TRUE,
                                          !.staged = IF Defect = "partial-rejection"
                                                     THEN Staged("invalid", [P.head.rows EXCEPT !["panel"].value = 3], P.head.order)
                                                     ELSE No]
         [] which = "plain" -> /\ ~P.plainWrite
                               /\ P' = [P EXCEPT !.plainWrite = TRUE,
                                        !.staged = Staged("plain", [P.head.rows EXCEPT !["plain"] = No], P.head.order)]
         [] OTHER -> /\ P.visibility < 2 /\ P.head.rows["panel"] # No
                      /\ LET rows == [P.head.rows EXCEPT !["panel"].visible = ~@, !["panel"].incarnation = @ + 1]
                         IN P' = [P EXCEPT !.visibility = @ + 1, !.staged = Staged("visibility", rows, P.head.order)]

Publish ==
    /\ P.staged # No
    /\ P' = [P EXCEPT !.head = P.staged.snapshot, !.staged = No,
             !.due = @ \/ Defect \notin {"missing-wakeup", "early-wakeup"}]

WakeEditor ==
    /\ P.due
    /\ P' = [P EXCEPT !.due = FALSE, !.wakeup = TRUE]

Capture ==
    /\ P.up /\ P.intent = No /\ P.frame = No
    /\ P.dirty \/ P.wakeup
    /\ LET ver == Version(P.head)
           first == P.offerSeq + 1
           cards == Cards(P.head, first)
           reuse == IF P.binding = No THEN FALSE ELSE P.binding.ver = ver
           binding == IF reuse THEN P.binding ELSE [ver |-> ver, first |-> first, cards |-> cards]
       IN P' = [P EXCEPT !.dirty = FALSE, !.wakeup = FALSE,
                !.offerSeq = IF reuse THEN @ ELSE @ + Len(cards), !.intent = binding]

Render ==
    /\ P.intent # No
    /\ P.intent.ver = Version(P.head) \/ Defect = "render-unpinned"
    /\ P' = [P EXCEPT !.frame = [ver |-> P.intent.ver, actual |-> Version(P.head), binding |-> P.intent,
                                cards |-> Cards(P.head, P.intent.first)], !.intent = No]

Discard ==
    /\ P.intent # No
    /\ P.intent.ver # Version(P.head)
    /\ P' = [P EXCEPT !.intent = No, !.dirty = TRUE]

Commit ==
    /\ P.frame # No
    /\ P' = [P EXCEPT !.display = [P.frame EXCEPT !.cards = NativeCards(@)],
             !.binding = IF Defect = "drop-committed-binding" THEN No ELSE P.frame.binding,
             !.frame = No]

SimpleWire(offer, ctl) == [surface |-> Surface, offer |-> offer, name |-> ctl.name,
                           rowID |-> ctl.rowID, form |-> "simple"]

Wire(offer, ctl) ==
    IF ctl.form = "simple" THEN SimpleWire(offer, ctl) ELSE
    [surface |-> Surface, offer |-> offer, name |-> ctl.name, rowID |-> ctl.rowID,
     form |-> "payload", aux |-> ctl.aux, payload |-> ctl.payload]

QueueClick(i, slot, variant) ==
    /\ P.display # No /\ P.click = No /\ P.attempts = 0
    /\ i \in DOMAIN P.display.cards
    /\ LET card == P.display.cards[i]
           ctl == card.controls[slot]
           wire == Wire(card.offer, ctl)
           input == CASE variant = "action" -> [wire EXCEPT !.name = "unoffered"]
                      [] variant = "row" -> [wire EXCEPT !.rowID = 2]
                      [] variant = "payload" -> [wire EXCEPT !.payload = "unoffered"]
                      [] variant = "aux" -> [wire EXCEPT !.aux = 8]
                      [] variant = "empty" -> [wire EXCEPT !.payload = ""]
                      [] variant = "simple" -> SimpleWire(card.offer, ctl)
                      [] variant = "offer" -> [wire EXCEPT !.offer = 0]
                      [] variant = "surface" -> [wire EXCEPT !.surface = 7]
                      [] OTHER -> wire
       IN P' = [P EXCEPT !.attempts = 1,
                !.click = [wire |-> input, target |-> ctl, epoch |-> P.display.ver[1],
                           offered |-> variant = "exact" /\ ctl.enabled]]

AcceptedWire(offer, ctl, input) ==
    LET wire == Wire(offer, ctl) IN
    IF Defect = "ignore-payload" /\ ctl.form = "payload" /\ input.form = "payload"
    THEN [wire EXCEPT !.payload = input.payload] = input
    ELSE wire = input

Resolve(binding, wire) ==
    IF binding = No THEN No ELSE
    LET cards == binding.cards
        input == IF Defect = "empty-payload-is-simple" /\ wire.form = "payload" /\ wire.payload = ""
                 THEN SimpleWire(wire.offer, wire) ELSE wire
        matches == UNION {LET controls == {cards[i].controls[j] : j \in DOMAIN cards[i].controls} IN
            {c \in controls : (c.enabled \/ Defect = "admit-disabled") /\ AcceptedWire(cards[i].offer, c, input)}
            : i \in DOMAIN cards}
    IN IF Cardinality(matches) # 1 THEN No ELSE
       IF Defect = "first-label-match"
       THEN CHOOSE c \in {cards[1].controls[j] : j \in DOMAIN cards[1].controls}:
                            c.enabled /\ c.name = input.name /\ c.rowID = input.rowID /\ c.form = input.form
       ELSE CHOOSE ctl \in matches: TRUE

SameAuthority(offered, current) ==
    IF Defect = "ignore-activation"
    THEN [offered EXCEPT !.source.activation = current.source.activation] = current
    ELSE offered = current

LiveTarget(snapshot, target) ==
    IF target = No THEN FALSE ELSE
    LET row == snapshot.rows[target.key.kind] IN
    IF row = No THEN FALSE ELSE
    /\ SameAuthority(target.key, row.key)
    /\ row.visible
    /\ target.value = row.value
    /\ target.incarnation = row.incarnation \/ Defect = "reuse-visibility-incarnation"

CurrentTarget(target) == P.up /\ P.phase = "active" /\ LiveTarget(P.head, target)

ResolveCurrent(binding, head, wire) ==
    LET target == Resolve(binding, wire) IN
    IF LiveTarget(head, target) THEN target ELSE No

AdmitClick ==
    /\ P.click # No /\ P.job = No
    /\ LET resolved == ResolveCurrent(P.binding, P.head, P.click.wire)
       IN P' = [P EXCEPT !.click = No,
               !.job = IF P.up /\ P.phase = "active" /\ resolved # No
                       THEN [target |-> resolved, stage |-> "queued"] ELSE No]

StartJob ==
    /\ P.job # No /\ P.job.stage = "queued"
    /\ P' = [P EXCEPT !.job = IF CurrentTarget(P.job.target)
                           THEN [P.job EXCEPT !.stage = "running"] ELSE No]

FinishJob ==
    /\ P.job # No /\ P.job.stage = "running"
    /\ P' = [P EXCEPT !.job = No, !.result = P.job.target]

DeliverResult ==
    /\ P.result # No
    /\ LET apply == CurrentTarget(P.result) \/ (Defect = "stale-result" /\ P.up /\ P.phase = "active")
       IN P' = [P EXCEPT !.result = No,
                !.effect = IF apply THEN [target |-> P.result, recipient |-> CurrentSource] ELSE @]

ReplaceChild ==
    /\ P.up /\ P.phase = "active" /\ P.activation = 1 /\ P.childSeq = 1
    /\ P' = [P EXCEPT !.child = P.childSeq + 1, !.childSeq = @ + 1]

QueueSource(op) ==
    /\ P.up /\ ~P.sent
    /\ IF op = "cleanup" THEN P.phase = "quiescing" ELSE P.phase = "active"
    /\ P' = [P EXCEPT !.sent = TRUE,
             !.message = [op |-> op, source |-> CurrentSource, child |-> P.child]]

RemoveSource(snapshot, source) ==
    [k \in RowSlots |-> IF snapshot.rows[k] = No THEN No ELSE
        LET owner == snapshot.rows[k].key.source IN
        IF owner = source THEN No ELSE snapshot.rows[k]]

HidePlain(rows) ==
    IF rows["plain"] = No THEN rows ELSE
    [rows EXCEPT !["plain"].visible = FALSE, !["plain"].incarnation = @ + 1]

DeliverSource ==
    /\ P.message # No /\ P.staged = No
    /\ LET msg == P.message
           exact == msg.source = CurrentSource
           active == P.up /\ P.phase = "active"
           accepts == IF msg.op = "cleanup"
                      THEN Defect = "stale-source" /\ active
                      ELSE active /\ (exact \/ Defect = "stale-source")
           nextRows == CASE msg.op = "publication" -> Batch(P.head.rows, CurrentSource, 3)
                         [] msg.op = "visibility" -> HidePlain(P.head.rows)
                         [] OTHER -> RemoveSource(P.head, CurrentSource)
           down == msg.op = "down"
           changed == accepts /\ ~down /\ nextRows # P.head.rows
       IN P' = [P EXCEPT !.message = No,
                !.child = IF accepts /\ down /\ (msg.child = P.child \/ Defect = "stale-monitor") THEN 0 ELSE @,
                !.head = IF changed THEN NextSnapshot(nextRows, P.head.order) ELSE @,
                !.due = @ \/ changed]

DeliverSiblingVisibility ==
    /\ P.phase \in {"quiescing", "inactive"}
    /\ P.message # No /\ P.message.op = "visibility"
    /\ LET offered == Key(P.message.source, "plain")
           recipient == P.sibling.rows["plain"].key
           accepts == IF Defect = "wrong-editor"
                      THEN [offered EXCEPT !.source.editor = recipient.source.editor] = recipient
                      ELSE offered = recipient
       IN P' = [P EXCEPT !.message = No,
                !.sibling = IF accepts
                            THEN [P.sibling EXCEPT !.rows = HidePlain(@), !.rev = @ + 1]
                            ELSE @]

BeginWithdrawal ==
    /\ P.up /\ P.phase = "active" /\ P.activation = 1 /\ P.staged = No
    /\ P' = [P EXCEPT !.phase = "quiescing", !.head = NextSnapshot(RemoveSource(P.head, CurrentSource), P.head.order),
             !.due = TRUE]

FinishWithdrawal ==
    /\ P.phase = "quiescing"
    /\ P' = [P EXCEPT !.phase = "inactive", !.child = 0]

Activate ==
    /\ P.up /\ P.phase = "inactive" /\ P.activation < 2
    /\ LET nextSource == Source(1, P.head.epoch, P.activation + 1)
       IN P' = [P EXCEPT !.phase = "active", !.activation = @ + 1, !.child = 1, !.childSeq = 1,
                !.head = NextSnapshot([Rows(nextSource) EXCEPT !["other-source"] = OtherSourceRow(P.head.epoch)], InitialHead.order),
                !.due = TRUE]

LoseOwner ==
    /\ P.up /\ P.head.epoch = 1
    /\ P' = [P EXCEPT !.up = FALSE, !.phase = "inactive", !.child = 0,
             !.head = Snapshot(P.head.epoch, 0, EmptyRows, InitialHead.order),
             !.binding = No, !.intent = No, !.frame = No, !.job = No, !.effect = No,
             !.staged = No, !.dirty = FALSE, !.due = FALSE, !.wakeup = FALSE]

StartOwner ==
    /\ ~P.up
    /\ P' = [P EXCEPT !.up = TRUE, !.activation = 0, !.childSeq = 0,
             !.head = Snapshot(P.head.epoch + 1, 0, EmptyRows, InitialHead.order),
             !.offerSeq = IF Defect = "reuse-owner-offer" THEN Len(InitialOrder) ELSE @,
             !.dirty = TRUE]

SiblingCard == Cards(Sibling, 1)[1]

ClickSibling ==
    /\ P.siblingReceipt = No
    /\ (P.phase = "quiescing" \/ ~P.up \/ P.head.epoch > 1)
    /\ LET input == Wire(SiblingCard.offer, SiblingCard.controls[1])
           binding == [cards |-> Cards(P.sibling, 1)]
           target == Resolve(binding, input)
       IN P' = [P EXCEPT !.siblingReceipt = [target |-> target, applied |-> LiveTarget(P.sibling, target)]]

Pipeline == WakeEditor \/ Capture \/ Render \/ Discard \/ Commit

OfferedClick ==
    \E i \in 1..Len(InitialOrder), slot \in {1, 2, 4}: QueueClick(i, slot, "exact")

OtherClick ==
    \/ QueueClick(1, 3, "exact")
    \/ \E variant \in {"action", "row", "aux", "payload", "offer", "surface", "empty", "simple"}: QueueClick(1, 2, variant)

ProjectionNext(slice) ==
    \/ Pipeline \/ OfferedClick \/ AdmitClick \/ Activate
    \/ slice = "controls" /\ OtherClick
    \/ slice = "batch" /\ (Publish \/ \E which \in {"valid", "invalid", "plain"}: Stage(which))
    \/ slice = "visibility" /\ (Publish \/ Stage("visibility"))

LifecycleNext(slice) ==
    \/ Pipeline \/ OfferedClick \/ AdmitClick \/ StartJob \/ FinishJob \/ DeliverResult
    \/ Activate \/ ClickSibling \/ DeliverSource
    \/ slice = "activation" /\ (ReplaceChild \/ BeginWithdrawal \/ FinishWithdrawal \/ DeliverSiblingVisibility)
    \/ slice = "owner" /\ (LoseOwner \/ StartOwner)
    \/ \E op \in SourceOps: QueueSource(op)

RenderFairness ==
    /\ WF_P(WakeEditor) /\ WF_P(Capture) /\ WF_P(Render \/ Discard) /\ WF_P(Commit)

PublishedRows(rows) == {row \in {rows[slot] : slot \in RowSlots} : row # No}

ExpectedReplacement(rows, source, value) ==
    {row \in PublishedRows(rows) : row.key.source # source \/ row.key.kind \notin SemanticKinds}
    \cup {ReplacementRow(rows, source, kind, value) : kind \in SemanticKinds}

ExactSemanticReplacement ==
    [][(Publish /\ P.staged.reason = "valid") =>
         PublishedRows(P'.head.rows) = ExpectedReplacement(P.head.rows, CurrentSource, 2)]_P

RejectedBatchPreservesPublication ==
    [][Stage("invalid") => UNCHANGED <<P.head, P.staged, P.binding, P.due>>]_P

NoTornProjection ==
    /\ IF P.frame = No THEN TRUE ELSE P.frame.ver = P.frame.actual /\ P.frame.cards = P.frame.binding.cards
    /\ IF P.display = No THEN TRUE ELSE P.display.ver = P.display.actual

NativePresentationPreservesCards ==
    IF P.display = No THEN TRUE ELSE P.display.cards = P.display.binding.cards

\* Read factual authority directly so admission defects cannot weaken the assertions.
LivePublishedControl(target) ==
    /\ P.up /\ P.phase = "active"
    /\ target.key.source = Source(1, P.head.epoch, P.activation)
    /\ \E slot \in RowSlots:
        LET row == P.head.rows[slot] IN
        IF row = No THEN FALSE ELSE
        /\ row.visible /\ target.enabled
        /\ \E i \in DOMAIN Controls(row): target = Controls(row)[i]

ExactClick ==
    [][(AdmitClick /\ P'.job # No) =>
       /\ P.click.offered /\ P.click.target = P'.job.target
       /\ P.click.epoch = P.head.epoch
       /\ LivePublishedControl(P'.job.target)]_P

DisplayedClick(click) ==
    IF P.display = No THEN FALSE ELSE
    \E i \in DOMAIN P.display.cards:
        LET card == P.display.cards[i] IN
        \E slot \in DOMAIN card.controls:
           /\ card.controls[slot] = click.target
           /\ Wire(card.offer, card.controls[slot]) = click.wire

OfferedClickAdmitted ==
    [][(AdmitClick /\ P.click.offered /\ DisplayedClick(P.click) /\ LivePublishedControl(P.click.target)) =>
        P'.job # No /\ P'.job.target = P.click.target]_P

CallbackStartsExactTarget ==
    [][(StartJob /\ P'.job # No) =>
       /\ LivePublishedControl(P.job.target)
       /\ P'.job.target = P.job.target]_P

LateSourceIsInert ==
    [][(DeliverSource /\ (P.message.source # CurrentSource \/ ~P.up \/ P.phase # "active" \/
                          (P.message.op = "down" /\ P.message.child # P.child))) =>
         UNCHANGED <<P.head, P.child, P.phase>>]_P

LateResultIsInert ==
    [][(DeliverResult /\ P'.effect # P.effect) =>
       /\ LivePublishedControl(P.result)
       /\ P'.effect.target = P.result
       /\ P'.effect.recipient = P.result.key.source]_P

ChildRestartKeepsRows == [][ReplaceChild => UNCHANGED <<P.head, P.activation>>]_P

EditorIsolation ==
    /\ P.sibling = Sibling
    /\ IF P.binding = No THEN TRUE ELSE
            \A i \in DOMAIN P.binding.cards: P.binding.cards[i].offer > Len(InitialOrder)
    /\ IF P.siblingReceipt = No THEN TRUE ELSE
            P.siblingReceipt.applied /\ P.siblingReceipt.target = SiblingCard.controls[1]
    /\ \A slot \in RowSlots: IF P.head.rows[slot] = No THEN TRUE ELSE
           P.head.rows[slot].key = Key(IF slot = "other-source" THEN OtherSource(P.head.epoch) ELSE CurrentSource, slot)

OwnerLossIsClean ==
    ~P.up => /\ P.head.rows = EmptyRows /\ P.binding = No /\ P.intent = No /\ P.frame = No /\ P.job = No

LatestDisplayed ==
    IF P.display = No THEN FALSE ELSE
        /\ P.display.ver = Version(P.head)
        /\ P.display.cards = Cards(P.head, P.display.binding.first)

IdleConvergence == (<>[](P.up)) => <>[]LatestDisplayed

=============================================================================
