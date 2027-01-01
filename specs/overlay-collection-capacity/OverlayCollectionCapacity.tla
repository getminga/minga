---- MODULE OverlayCollectionCapacity ----
EXTENDS Naturals, FiniteSets, Sequences

(* Action/source map (new behavior is specified, not implemented here):
   Refresh/Withdraw  Publication.handle_call({:mutate, ...}) before commit; one owner
   Split/Scroll      Movement.split_window and ExtensionOverlayBuilder's captured visual rows
   Stage             Frontend.Emit, Manager.OutputHandler; one write/credit, then native ingress
   Ingress/Classify  connection reader and macOS PacketAssembler/ProtocolReader; command spans via minga-wire
   Assemble          connection Assembler; ordinary TransactionLimits and limits.rs::FrameLimits
   Finish/Abort      Model::handle_checked and shared Chrome::stage
   Observe           GTK app, FramePreparer.prepare and committed macOS install
*)
CONSTANT Bug
VARIABLES layout, sources, revision, publicationStatus, committed, wanted, shownLayout, wantedLayout,
          pending, hasBase, status, step
vars == <<layout, sources, revision, publicationStatus, committed, wanted, shownLayout, wantedLayout,
          pending, hasBase, status, step>>

MaxSources == 128
MaxSourceBytes == 65534
MaxPaneIDs == 65535
OrdinaryHardLimit == 67108864
OrdinaryCommands == 131072
OrdinaryText == 67108864
OrdinaryMarks == 2097152  \* StructuralWeight.overlays for ordinary window sections, not extension placements.
BeginBytes == 13
CommitBytes == 9
PlacementBytes == 5
PaneHeaderBytes == 12
CommandBytes(sourceBytes, panes, placements) == 9 + sourceBytes + PaneHeaderBytes * panes + PlacementBytes * placements
OverlayLimit == CommandBytes(MaxSourceBytes, MaxPaneIDs, MaxSources * MaxPaneIDs)
SourceAdmission(n, b) == n <= MaxSources /\ b <= MaxSourceBytes

OrdinaryLimit(advertised) ==
    IF advertised = 0 \/ advertised > OrdinaryHardLimit THEN OrdinaryHardLimit ELSE advertised
Packet(ordinary, commands, collection) ==
    [total |-> ordinary + collection, ordinary |-> ordinary, commands |-> commands,
     collection |-> collection, announced |-> collection, negotiated |-> TRUE,
     tags |-> IF collection = 0 THEN <<"begin", "commit">> ELSE <<"begin", "collection", "commit">>,
     framed |-> TRUE, openBefore |-> FALSE, advertised |-> 0,
     text |-> 0, marks |-> 0, dictionary |-> 0, positions |-> 0]
NoCollection == Packet(BeginBytes + CommitBytes, 0, 0)
FullPacket == [Packet(OrdinaryHardLimit, OrdinaryCommands, 2721) EXCEPT
                 !.marks = OrdinaryMarks, !.dictionary = 1408, !.positions = 256]
FullEnvelope == Packet(OrdinaryHardLimit, OrdinaryCommands, OverlayLimit)
OrdinaryOneOver == Packet(OrdinaryHardLimit + 1, OrdinaryCommands, 9)
AdvertisedOneOver == [Packet(257, 0, 9) EXCEPT !.advertised = 256]
OverlayOneOver == Packet(1024, 0, OverlayLimit + 1)
CommandOneOver == Packet(OrdinaryHardLimit - 1, OrdinaryCommands + 1, 9)
FalseAnnouncement == [OrdinaryOneOver EXCEPT !.announced = 10]
WrongPrefix == [FullEnvelope EXCEPT !.tags = <<"begin", "body", "collection", "commit">>]
LateCollection == [Packet(22, 0, 9) EXCEPT !.tags = <<"begin", "commit", "collection">>]
LeadingControl == [LateCollection EXCEPT !.tags = <<"control", "begin", "collection", "commit">>]
TextAtLimit == [FullPacket EXCEPT !.text = OrdinaryText]
TextOneOver == [FullPacket EXCEPT !.text = OrdinaryText + 1]
MarksOneOver == [FullPacket EXCEPT !.marks = OrdinaryMarks + 1]

TagSet(p) == {p.tags[i] : i \in 1..Len(p.tags)}
CollectionFirst(p) == Len(p.tags) >= 2 /\ p.tags[1] = "begin" /\ p.tags[2] = "collection"
EarlyCommit(p) ==
    \E i, j \in 1..Len(p.tags): i < j /\ p.tags[i] = "commit" /\ p.tags[j] = "collection"

\* This dispatch is decided before any frame or control is delivered. These are command tags, not raw byte values.
Classify(p) ==
    CASE ~p.framed -> "reject"
      [] "collection" \notin TagSet(p) -> "ordinary"
      [] Bug = "deliver-before-classification" /\ EarlyCommit(p) -> "ordinary"
      [] /\ ~p.openBefore /\ CollectionFirst(p) /\ Len(p.tags) >= 3
         /\ p.tags[Len(p.tags)] = "commit"
         /\ \A i \in 3..(Len(p.tags) - 1): p.tags[i] \in {"body", "skipped"}
         -> "collection"
      [] OTHER -> "reject"

\* This is the permission to buffer over the existing physical limit, not permission to commit.
PrefixValid(p) ==
    /\ p.negotiated /\ CollectionFirst(p)
    /\ p.announced \in 9..OverlayLimit
    /\ p.total >= BeginBytes + p.announced + CommitBytes
    /\ p.total - p.announced <= OrdinaryLimit(p.advertised)
Ingress(p) ==
    \/ p.total <= OrdinaryHardLimit
    \/ (p.total <= OrdinaryHardLimit + OverlayLimit /\ (PrefixValid(p) \/ Bug = "trust-outer-length"))
Assemble(p) ==
    LET kind == Classify(p)
        chargedText == p.text + IF Bug = "charge-overlay-text" THEN p.dictionary ELSE 0
        chargedMarks == p.marks + IF Bug = "charge-overlay-structure" THEN p.positions ELSE 0
    IN /\ Ingress(p)
       /\ p.total = p.ordinary + p.collection
       /\ p.commands <= OrdinaryCommands
       /\ (p.ordinary <= OrdinaryLimit(p.advertised) \/ Bug = "lend-overlay-bytes")
       /\ (chargedText <= OrdinaryText \/ Bug = "lend-overlay-text")
       /\ (chargedMarks <= OrdinaryMarks \/ Bug = "lend-overlay-structure")
       /\ CASE kind = "ordinary" -> TRUE
            [] kind = "collection" ->
                 /\ p.negotiated /\ p.announced = p.collection
                 /\ (p.collection \in 9..OverlayLimit \/ Bug = "lend-ordinary-bytes")
                 /\ p.dictionary <= MaxSourceBytes /\ p.positions <= MaxSources * MaxPaneIDs
                 /\ (Bug # "charge-overlay-command" \/ p.commands < OrdinaryCommands)
            [] OTHER -> FALSE

Placement(source, pane, row, col) == <<source, pane, row, col>>
A == Placement("old", 1, 2, 5)
B == Placement("other", 1, 3, 1)
C == Placement("old", 2, 4, 3)  \* Wrapped continuation and indent offset.
D == Placement("new", 1, 2, 5)
E == Placement("new", 2, 4, 3)
F == Placement("other", 2, 0, 1) \* Scroll into view; old/new line is now folded away.
Geometry(l) == CASE l = "single" -> {A, B, D}
                 [] l = "split" -> {A, B, C, D, E}
                 [] l = "scroll" -> {A, B, D, F}
Expected(l, s) == {p \in Geometry(l): p[1] \in s}
SourceOrder == <<"old", "other", "new">>
SourceIndex(id) == CHOOSE n \in 1..3: SourceOrder[n] = id
Encode(image) == [pane \in 1..2 |->
    {<<SourceIndex(p[1]), p[3], p[4]>> : p \in {x \in image: x[2] = pane}}]
Decode(panes) == UNION {{Placement(SourceOrder[p[1]], pane, p[2], p[3]) : p \in panes[pane]} :
                       pane \in 1..2}
Empty == [mode |-> "none", fault |-> "none", image |-> {}, payload |-> Encode({}),
          layout |-> "none", packet |-> NoCollection]
Faults == {"none", "truncated", "trailing", "duplicate", "bad-reference", "bad-coordinate",
           "bad-utf8", "mixed-form", "wrong-base", "wrong-commit"}

Init == /\ layout = "single" /\ sources = {"old", "other"}
        /\ revision = 0 /\ publicationStatus = "idle"
        /\ committed = {} /\ wanted = {} /\ shownLayout = "none" /\ wantedLayout = "none"
        /\ pending = Empty /\ hasBase = FALSE /\ status = "idle" /\ step = 0

PreserveReceiver == UNCHANGED <<committed, wanted, shownLayout, wantedLayout, pending, hasBase, status>>
Split == /\ layout = "single" /\ layout' = "split" /\ UNCHANGED <<sources, revision, publicationStatus>> /\ PreserveReceiver
Scroll == /\ layout = "split" /\ layout' = "scroll" /\ UNCHANGED <<sources, revision, publicationStatus>> /\ PreserveReceiver
Refresh(n, bytes) ==
    /\ "old" \in sources
    /\ LET accepted == SourceAdmission(n, bytes) \/ Bug = "admit-over-quota"
       IN /\ sources' = IF accepted THEN (sources \ {"old"}) \cup {"new"} ELSE sources
          /\ revision' = IF accepted THEN revision + 1 ELSE revision
          /\ publicationStatus' = IF accepted THEN "accepted" ELSE "rejected"
    /\ UNCHANGED layout /\ PreserveReceiver
Withdraw == /\ sources # {} /\ sources' = {}
            /\ revision' = revision + 1 /\ publicationStatus' = "accepted"
            /\ UNCHANGED layout /\ PreserveReceiver
Change == Split \/ Scroll \/ Refresh(MaxSources, MaxSourceBytes) \/ Withdraw

Stage(mode, fault, packet) ==
    LET image == Expected(layout, sources)
        payload == Encode(CASE Bug = "drop-second-pane" -> {p \in image: p[2] = 1}
                            [] Bug = "last-command-wins" /\ layout # "single" -> {p \in image: p[2] = 2}
                            [] OTHER -> image)
    IN /\ pending = Empty /\ mode \in {"keyframe", "replace", "omit"}
       /\ ((mode # "keyframe" /\ fault = "none") => hasBase)
       /\ ((mode = "omit" /\ fault = "none" /\ Bug # "omit-changed") => image = committed)
       /\ pending' = [mode |-> mode, fault |-> fault, image |-> image, payload |-> payload,
                      layout |-> layout, packet |-> packet]
       /\ committed' = IF Bug = "stage-visible" THEN Decode(payload) ELSE committed
       /\ shownLayout' = IF Bug = "stage-layout-visible" THEN layout ELSE shownLayout
       /\ UNCHANGED <<layout, sources, revision, publicationStatus, wanted, wantedLayout, hasBase, status>>

SmallStage(mode, fault) ==
    Stage(mode, fault, IF mode = "omit" THEN NoCollection ELSE Packet(BeginBytes + CommitBytes, 0, 65))

Finish == /\ pending # Empty
          /\ LET valid == pending.fault = "none" /\ Assemble(pending.packet)
                 admitted == valid \/ Bug = "accept-fault"
             IN /\ committed' = IF admitted
                                  THEN IF pending.mode = "omit" \/ Classify(pending.packet) = "ordinary"
                                       THEN committed ELSE Decode(pending.payload)
                                  ELSE committed
                /\ wanted' = IF valid THEN pending.image ELSE wanted
                /\ shownLayout' = IF admitted THEN pending.layout ELSE shownLayout
                /\ wantedLayout' = IF valid THEN pending.layout ELSE wantedLayout
                /\ hasBase' = (hasBase \/ admitted)
                /\ status' = IF admitted THEN "applied" ELSE "rejected"
          /\ pending' = Empty /\ UNCHANGED <<layout, sources, revision, publicationStatus>>

Abort == /\ pending # Empty /\ pending' = Empty /\ status' = "aborted"
         /\ UNCHANGED <<layout, sources, revision, publicationStatus, committed, wanted,
                       shownLayout, wantedLayout, hasBase>>

Explore == /\ step < 5 /\ step' = step + 1
           /\ (Change \/ (\E mode \in {"keyframe", "replace", "omit"}, fault \in Faults: SmallStage(mode, fault))
                       \/ Finish \/ Abort)
Spec == Init /\ [][Explore]_vars

\* Deadlock checking forces this script to reach the settled empty delta.
Ordered ==
    \/ /\ step = 22 /\ UNCHANGED vars
    \/ /\ step < 22 /\ step' = step + 1
       /\ CASE step = 0 -> SmallStage("keyframe", "none")
            [] step = 1 -> Finish
            [] step = 2 -> Split
            [] step = 3 -> Stage("replace", "none", FullPacket)
            [] step = 4 -> Finish
            [] step = 5 -> SmallStage("omit", "none")
            [] step = 6 -> Finish
            [] step = 7 -> Scroll
            [] step = 8 -> SmallStage("replace", "truncated")
            [] step = 9 -> Abort
            [] step = 10 -> Stage("replace", "none", OrdinaryOneOver)
            [] step = 11 -> Finish
            [] step = 12 -> SmallStage("replace", "none")
            [] step = 13 -> Refresh(MaxSources, MaxSourceBytes)
            [] step = 14 -> Finish
            [] step = 15 -> SmallStage("replace", "none")
            [] step = 16 -> Finish
            [] step = 17 -> Withdraw
            [] step = 18 -> SmallStage("replace", "none")
            [] step = 19 -> Finish
            [] step = 20 -> SmallStage("omit", "none")
            [] step = 21 -> Finish
OrderedSpec == Init /\ [][Ordered]_vars

ExactCommit == committed = wanted /\ shownLayout = wantedLayout
OrderedObservations ==
    /\ (step \in {2, 3, 4} => committed = {A, B})
    /\ (step \in 5..14 => committed = {A, B, C} /\ shownLayout = "split")
    /\ (step \in {10, 11} => status = "aborted")
    /\ (step \in 12..14 => status = "rejected")
    /\ (step \in {15, 16} => committed = {A, B, F} /\ shownLayout = "scroll")
    /\ (step \in 17..19 => committed = {D, B, F})
    /\ (step \in 20..22 => committed = {})

\* Oversized refreshes preserve authority, then the later split commits once at both full ordinary limits.
BudgetTrace ==
    \/ /\ step = 15 /\ UNCHANGED vars
    \/ /\ step < 15 /\ step' = step + 1
       /\ CASE step = 0 -> SmallStage("keyframe", "none")
            [] step = 1 -> Finish
            [] step = 2 -> Refresh(MaxSources + 1, MaxSourceBytes)
            [] step = 3 -> Refresh(MaxSources, MaxSourceBytes + 1)
            [] step = 4 -> Split
            [] step = 5 -> Stage("replace", "none", FullPacket)
            [] step = 6 -> Finish
            [] step = 7 -> Scroll
            [] step = 8 -> Stage("replace", "none", FalseAnnouncement)
            [] step = 9 -> Finish
            [] step = 10 -> Stage("replace", "none", OverlayOneOver)
            [] step = 11 -> Finish
            [] step = 12 -> Stage("replace", "none", LateCollection)
            [] step = 13 -> Finish
            [] step = 14 -> Refresh(MaxSources, MaxSourceBytes)
BudgetSpec == Init /\ [][BudgetTrace]_vars
BudgetObservations ==
    /\ (step \in 3..14 => sources = {"old", "other"} /\ revision = 0 /\ publicationStatus = "rejected")
    /\ (step \in 7..15 => committed = {A, B, C} /\ shownLayout = "split")
    /\ (step \in 7..9 => status = "applied")
    /\ (step \in 10..15 => status = "rejected")
    /\ (step = 15 => sources = {"new", "other"} /\ revision = 1 /\ publicationStatus = "accepted")

LegacyCount(n, panes) == n * panes
LegacyBytes(bytes, panes) == 1 + bytes * panes

Capacity == /\ LegacyCount(255, 1) = 255 /\ LegacyCount(256, 1) = 256
            /\ LegacyCount(128, 2) = 256
            /\ LegacyBytes(65534, 1) = 65535 /\ LegacyBytes(65535, 1) = 65536
            /\ LegacyBytes(32767, 2) = 65535 /\ LegacyBytes(32768, 2) = 65537
            /\ SourceAdmission(128, 128 * 11) /\ SourceAdmission(1, 32762)
            /\ SourceAdmission(128, 65534) /\ ~SourceAdmission(129, 65534)
            /\ ~SourceAdmission(128, 65535)
            /\ CommandBytes(128 * 11, 1, 128) = 2069
            /\ CommandBytes(128 * 11, 2, 256) = 2721
            /\ CommandBytes(32762, 2, 2) = 32805
            /\ OverlayLimit = 42794363 /\ FullEnvelope.total = 109903227
            /\ MaxSources * MaxPaneIDs = 8388480

IngressBoundary == /\ Ingress(FullEnvelope) /\ Assemble(FullEnvelope)
                   /\ ~Ingress([FullEnvelope EXCEPT !.total = @ + 1])
                   /\ ~Ingress(WrongPrefix)
                   /\ ~Ingress([FullEnvelope EXCEPT !.negotiated = FALSE])
                   /\ ~Ingress([FullEnvelope EXCEPT !.announced = @ + 1])
                   /\ ~Ingress([FullEnvelope EXCEPT !.announced = @ - 1])
                   /\ Ingress(FalseAnnouncement) /\ ~Assemble(FalseAnnouncement)
                   /\ ~Assemble([FullEnvelope EXCEPT !.openBefore = TRUE])
                   /\ Ingress(LateCollection) /\ ~Assemble(LateCollection)
                   /\ Classify(LeadingControl) = "reject"
                   /\ ~Assemble([FullEnvelope EXCEPT !.advertised = OrdinaryHardLimit - 1])
                   /\ Assemble([FullEnvelope EXCEPT !.advertised = OrdinaryHardLimit + 1])
                   /\ ~Assemble(CommandOneOver)
                   /\ Assemble(Packet(OrdinaryHardLimit, OrdinaryCommands, 0))
                   /\ ~Assemble(OrdinaryOneOver) /\ ~Assemble(AdvertisedOneOver)
                   /\ ~Assemble(OverlayOneOver)
                   /\ Assemble(FullPacket) /\ Assemble(TextAtLimit)
                   /\ ~Assemble(TextOneOver) /\ ~Assemble(MarksOneOver)

OrdinaryKinds == {"begin", "body", "commit", "control", "skipped", "legacy-overlay"}
OrdinaryUnchanged ==
    \A n \in 0..4, opened \in BOOLEAN:
      \A tags \in [1..n -> OrdinaryKinds]:
           Classify([NoCollection EXCEPT !.tags = tags, !.openBefore = opened]) = "ordinary"

BoundaryProbeSpec == Init /\ [][
    /\ pending = Empty /\ step = 0 /\ step' = 1
    /\ \E p \in {FullEnvelope, WrongPrefix, AdvertisedOneOver, OverlayOneOver,
                  FullPacket, TextAtLimit, TextOneOver, MarksOneOver}:
          Stage("keyframe", "none", p)
]_vars
BoundaryProbe ==
    (pending # Empty) =>
      CASE pending.packet \in {FullEnvelope, FullPacket, TextAtLimit} -> Assemble(pending.packet)
        [] pending.packet = WrongPrefix -> ~Ingress(pending.packet)
        [] OTHER -> ~Assemble(pending.packet)
====
