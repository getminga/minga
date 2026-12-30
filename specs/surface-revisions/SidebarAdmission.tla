------------------------- MODULE SidebarAdmission -------------------------
EXTENDS Naturals
CONSTANT Defect
VARIABLE sidebar

(* Surface 7 only. FrameProtocol owns transport, ModalFSM owns focus.
 * Action             | Source (see sources.txt)
 * -------------------+---------------------------------------------------
 * Switch/Hide/Reopen  | Traditional.SidebarWorkflow/Sidebars, SessionsSidebarWorkflow,
 *                    | State.SessionsSidebar and Extension.Sidebar/Entry allocate offers.
 * Reorder/Disable    | SessionsSidebarWorkflow pins offered rows; SessionsSidebarBuilder
 *                    | and StructuredListBuilder project extension snapshot rows and controls.
 * Write/Present      | Renderer.Server and Frontend.Manager.OutputPressure write a frame;
 *                    | CommandDispatcher, ProtocolWriter, frontend-core Chrome and GTK app.rs
 *                    | stage/commit it and queue its result on the native outbound path.
 * ReceiveAck         | OutputHandler.frame_applied + OutputPressure.acknowledge correlate
 *                    | the in-flight generation/sequence; sidebar binding is the new rule.
 * RejectFrame        | OutputHandler and OutputPressure settle rejection without commit.
 * Emit               | StructuredListView.emit/emitPayload, GTK DrawerActions.
 * Deliver            | GUI protocol decoder, GuiActionHandler.Admission + GuiActionHandler;
 *                    | SessionsSidebarWorkflow.matches_surface_offer? and extension dispatch.
 * EarlierQuery/Exit  | SessionsSidebarWorkflow handles filter edits and exits;
 *                    | SessionsSidebar.set_query/set_filter_open/clear_filter pin or retire the alias.
 * Cover/Dismiss      | ModalFSM RailCover/RailDismiss and RailInputPrecedence; cover
 *                    | leaves selection intact, withdrawal must not restore stale focus.
 *)

None == [absent |-> TRUE]
Other(p) == IF p = "sessions" THEN "extension" ELSE "sessions"
View(p, n) == [provider |-> p, contribution |-> p, offer |-> n, life |-> n, first |-> "a", enabled |-> TRUE,
               filterOpen |-> TRUE, queryVisible |-> TRUE]
Frame(n, v) == [generation |-> n, seq |-> n + 1, view |-> v]
Wire(v, code, verb, row, aux, text) ==
    [surface |-> 7, offer |-> v.offer, opcode |-> code, action |-> verb,
     row |-> row, aux |-> aux, payload |-> text]

Init(slice) ==
    \E p \in IF slice = "filter" THEN {"sessions"} ELSE {"sessions", "extension"} :
        sidebar = [start |-> p, live |-> View(p, 1), clock |-> 1,
                   written |-> None, presented |-> None, acked |-> None,
                   bound |-> None, frames |-> 0, noise |-> "none",
                   alias |-> None, rolledFrom |-> None, exit |-> None, packet |-> None, result |-> None,
                   modal |-> FALSE, covered |-> FALSE, selected |-> p,
                   focus |-> p, changed |-> 0]

Focus(s) == IF s.modal THEN "picker" ELSE s.selected
Select(s, p) == [s EXCEPT !.selected = p, !.focus = IF s.modal THEN "picker" ELSE p]
SameLife(a, b) ==
    IF a = None \/ b = None THEN FALSE
    ELSE <<a.provider, a.life>> = <<b.provider, b.life>>

Write(limit) ==
    /\ sidebar.written = None
    /\ sidebar.frames < limit
    /\ sidebar' = [sidebar EXCEPT !.frames = @ + 1,
                                   !.written = Frame(sidebar.frames + 1, sidebar.live)]

Present ==
    /\ sidebar.written # None
    /\ sidebar.presented # sidebar.written
    /\ sidebar' = [sidebar EXCEPT !.presented = sidebar.written]

ExactAck(frame, g, n) == <<g, n>> = <<frame.generation, frame.seq>>

AcceptsAck(frame, g, n) ==
    /\ (Defect = "sidebar-ack-ignores-generation" \/ g = frame.generation)
    /\ (Defect = "sidebar-ack-ignores-seq" \/ n = frame.seq)

\* The environment supplies status identities independently of the matcher.
\* The genuine reply is available after commit; wrong statuses are injected.
ReceiveAck(status) ==
    /\ sidebar.written # None
    /\ IF status = "exact" THEN sidebar.presented = sidebar.written ELSE sidebar.noise = "none"
    /\ LET frame == sidebar.written
           g == frame.generation + (IF status = "generation" THEN 1 ELSE 0)
           n == frame.seq + (IF status = "seq" THEN 1 ELSE 0)
           accepted == AcceptsAck(frame, g, n)
       IN sidebar' = [sidebar EXCEPT
                         !.noise = IF status = "exact" THEN @ ELSE status,
                         !.acked = IF ExactAck(frame, g, n) THEN frame ELSE @,
                         !.bound = IF accepted THEN frame ELSE @,
                         !.written = IF accepted THEN None ELSE @]

RejectFrame ==
    /\ sidebar.written # None
    /\ sidebar.presented # sidebar.written
    /\ sidebar.noise = "none"
    /\ (Defect = "sidebar-reject-clears" =>
          /\ sidebar.packet # None
          /\ sidebar.packet.atAck
          /\ sidebar.packet.wire.action = "set_query"
          /\ sidebar.alias # None
          /\ sidebar.written.view = sidebar.live
          /\ sidebar.written.view # sidebar.alias.view)
    /\ sidebar' = [sidebar EXCEPT !.written = None, !.noise = "rejected",
                    !.bound = IF Defect = "sidebar-reject-clears" THEN None ELSE @]

Reuse == Defect \in {"sidebar-reuse-close", "sidebar-reuse-query"}
Switch(slice) ==
    /\ sidebar.changed = 0 \/ (slice = "filter" /\ sidebar.live.provider = sidebar.start)
    /\ (~Reuse \/ (sidebar.packet # None /\ sidebar.acked = sidebar.packet.frame))
    /\ (Defect = "sidebar-use-latest" => (sidebar.acked # None /\ sidebar.acked.view = sidebar.live))
    /\ LET p == Other(sidebar.start)
           next == View(p, sidebar.clock + 1)
           view == IF Reuse THEN [next EXCEPT !.offer = sidebar.live.offer] ELSE next
       IN sidebar' = Select([sidebar EXCEPT !.live = view, !.clock = @ + 1,
                                             !.changed = @ + 1, !.alias = None], p)

Reorder ==
    /\ sidebar.changed = 0
    /\ (Defect = "sidebar-reorder-reuse" => (sidebar.packet # None /\ sidebar.acked = sidebar.packet.frame))
    /\ sidebar' = [sidebar EXCEPT !.live.first = "b", !.clock = @ + 1,
                   !.live.offer = IF Defect = "sidebar-reorder-reuse" THEN @ ELSE sidebar.clock + 1,
                   !.changed = 1]

Hide ==
    /\ sidebar.changed < 2
    /\ sidebar.live # None
    /\ (Defect = "sidebar-reopen-reuse" => (sidebar.packet # None /\ sidebar.acked = sidebar.packet.frame))
    /\ sidebar' = Select([sidebar EXCEPT !.live = None, !.alias = None,
                                         !.changed = 2], "editor")

Reopen ==
    /\ sidebar.changed = 2
    /\ LET v == View(sidebar.start, sidebar.clock + 1)
           reopened == IF Defect = "sidebar-reopen-reuse"
                       THEN [v EXCEPT !.offer = sidebar.packet.wire.offer] ELSE v
       IN sidebar' = Select([sidebar EXCEPT !.live = reopened,
                                             !.clock = @ + 1, !.changed = 3], sidebar.start)

Disable ==
    /\ sidebar.changed = 0
    /\ sidebar' = [sidebar EXCEPT !.live.enabled = FALSE, !.live.offer = sidebar.clock + 1,
                                   !.clock = @ + 1, !.changed = 1]

Cover ==
    /\ ~sidebar.covered
    /\ sidebar' = [sidebar EXCEPT !.covered = TRUE, !.modal = TRUE, !.focus = "picker"]

Dismiss ==
    /\ sidebar.modal
    /\ sidebar' = [sidebar EXCEPT !.modal = FALSE, !.focus = sidebar.selected]

FilterAction(w) == w.row = 0 /\ w.action \in
    {"set_query", "finish_filter", "clear_filter", "select_next", "select_prev"}

Declarations(v) ==
    {Wire(v, 137, "close", 0, 0, "")} \cup
    (IF v.enabled THEN {Wire(v, 137, "visit", 1, 0, "")} ELSE {}) \cup
    (IF v.queryVisible THEN {Wire(v, 138, "set_query", 0, 0, text) : text \in {"", "abc"}} ELSE {}) \cup
    (IF v.provider = "sessions" /\ v.filterOpen THEN
        {Wire(v, 137, a, 0, 0, "") : a \in {"finish_filter", "clear_filter", "select_next", "select_prev"}}
     ELSE {})

Target(v, w) == [provider |-> v.provider, contribution |-> v.contribution, life |-> v.life,
                 key |-> CASE w.row = 1 -> v.first
                           [] FilterAction(w) -> "filter"
                           [] OTHER -> "sidebar",
                 wire |-> w]

\* Only a committed native view emits. Capture frame/provider/lifetime/target as
\* oracle evidence; Deliver's resolver sees the wire, never the capture record.
Emit ==
    /\ sidebar.presented # None
    /\ sidebar.presented.view # None
    /\ ~sidebar.modal
    /\ LET v == sidebar.presented.view IN
       \E w \in Declarations(v) :
          /\ CASE Defect = "sidebar-reuse-close" -> w.action = "close"
               [] Defect = "sidebar-reuse-query" -> w.action = "set_query"
               [] Defect = "sidebar-reorder-reuse" -> w.action = "visit"
               [] OTHER -> TRUE
          /\ sidebar' = [sidebar EXCEPT !.packet = [wire |-> w, source |-> v, frame |-> sidebar.presented,
                                                     atAck |-> sidebar.acked = sidebar.presented]]

\* Separate ingress probes, not falsely attributed to a native emitter.
Malformed ==
    /\ sidebar.presented # None
    /\ sidebar.presented.view # None
    /\ LET v == sidebar.presented.view IN
       \E w \in {Wire(v, 138, "close", 0, 0, ""), Wire(v, 137, "set_query", 0, 0, ""),
                 Wire(v, 138, "set_query", 0, 1, "abc"), Wire(v, 138, "set_query", 1, 0, "abc"),
                 Wire(v, 137, "visit", 2, 0, ""), Wire(v, 137, "unknown", 0, 0, ""),
                 [Wire(v, 137, "close", 0, 0, "") EXCEPT !.surface = 6]} \cup
                 (IF v.enabled THEN {} ELSE {Wire(v, 137, "visit", 1, 0, "")}) :
            sidebar' = [sidebar EXCEPT !.packet = [wire |-> w, source |-> None, frame |-> None, atAck |-> FALSE]]

\* Compress one earlier accepted 0x8A query edit (the ACKed view is still
\* displayed) to its material effect. Only the filter verbs may use its old offer.
EarlierQuery ==
    /\ sidebar.changed = 0
    /\ sidebar.live # None
    /\ sidebar.live.provider = "sessions"
    /\ sidebar.live.filterOpen
    /\ sidebar.acked # None
    /\ sidebar.acked = sidebar.presented
    /\ sidebar.acked.view = sidebar.live
    /\ ~sidebar.modal
    /\ sidebar' = [sidebar EXCEPT !.alias = sidebar.acked, !.rolledFrom = sidebar.acked,
                                   !.live.offer = sidebar.clock + 1, !.clock = @ + 1, !.changed = 1]

AliasMatches(f, w) ==
    IF f = None \/ sidebar.live = None THEN FALSE
    ELSE /\ sidebar.live.provider = "sessions"
         /\ SameLife(f.view, sidebar.live)
         /\ f.view.offer = w.offer
         /\ FilterAction(w)

OfferedAt(f, w) ==
    IF f = None THEN FALSE
    ELSE IF f.view = None THEN FALSE ELSE w \in Declarations(f.view)

CurrentBinding(bound, live) ==
    IF bound = None \/ live = None THEN FALSE ELSE bound.view = live

\* Exact shared offer resolver, excluding the Sessions-only filter alias.
ResolveBound(bound, live, w) ==
    IF CurrentBinding(bound, live) /\ OfferedAt(bound, w) THEN Target(live, w) ELSE None

AcknowledgedAlias(w) ==
    IF sidebar.bound = None \/ sidebar.live = None THEN None
    ELSE IF AliasMatches(sidebar.alias, w) /\ OfferedAt(sidebar.alias, w) THEN sidebar.alias.view
    ELSE None

Resolve(w) ==
    LET v == sidebar.live IN
    IF v = None \/ (sidebar.modal /\ Defect # "sidebar-cover-delivers") THEN None
    ELSE IF Defect = "sidebar-use-latest" /\ w \in Declarations(v) THEN Target(v, w)
    ELSE LET aliasView == AcknowledgedAlias(w)
         IN IF aliasView # None THEN Target(aliasView, w)
            ELSE ResolveBound(sidebar.bound, v, w)

KeepsAliasOn(verb) ==
    CASE verb = "finish_filter" -> Defect = "sidebar-finish-keeps-alias"
      [] OTHER -> Defect = "sidebar-clear-keeps-alias"

\* Sample an admitted native exit independently of the delayed packet. The
\* exit may itself use the old acknowledged filter offer during query rollover.
ExitFilter ==
    /\ sidebar.exit = None
    /\ sidebar.rolledFrom # None
    /\ sidebar.packet # None
    /\ sidebar.live # None
    /\ sidebar.live.filterOpen
    /\ ~sidebar.modal
    /\ sidebar.presented # None
    /\ sidebar.presented.view # None
    /\ \E verb \in {"finish_filter", "clear_filter"} :
       LET f == sidebar.presented
           w == Wire(f.view, 137, verb, 0, 0, "")
           actual == Resolve(w)
           eligible == (f = sidebar.acked /\ f.view = sidebar.live)
                       \/ (AliasMatches(sidebar.rolledFrom, w) /\ OfferedAt(sidebar.rolledFrom, w))
           exit == [wire |-> w, frame |-> f, actual |-> actual, expected |-> Target(f.view, w)]
       IN /\ w \in Declarations(f.view)
          /\ eligible
          /\ sidebar' = IF actual = None THEN [sidebar EXCEPT !.exit = exit]
                        ELSE [sidebar EXCEPT !.exit = exit, !.live.filterOpen = FALSE,
                              !.live.queryVisible = (verb = "finish_filter"),
                              !.live.offer = sidebar.clock + 1, !.clock = @ + 1,
                              !.alias = IF KeepsAliasOn(verb) THEN @ ELSE None]

\* Independent check from the captured presentation, real ACK history (not
\* .bound), and current incarnation. Equal wire bytes alone are insufficient.
Expected(packet) ==
    LET w == packet.wire v == packet.source IN
    IF v = None \/ sidebar.live = None \/ sidebar.modal THEN None
    ELSE IF /\ w \in Declarations(v)
            /\ ( (sidebar.acked # None /\ OfferedAt(sidebar.acked, w) /\ v = sidebar.live)
                 \/ (sidebar.exit = None /\ AliasMatches(sidebar.rolledFrom, w)
                     /\ OfferedAt(sidebar.rolledFrom, w) /\ SameLife(v, sidebar.live)) )
         THEN Target(v, w)
         ELSE None

Deliver ==
    /\ sidebar.packet # None
    /\ ((Reuse \/ Defect = "sidebar-reorder-reuse") =>
          (sidebar.changed = 1 /\ sidebar.acked # None /\ sidebar.acked.view = sidebar.live))
    /\ (Defect = "sidebar-use-latest" => sidebar.changed = 1)
    /\ sidebar' = [sidebar EXCEPT !.result = [actual |-> Resolve(sidebar.packet.wire),
                                                  expected |-> Expected(sidebar.packet)]]

Next(slice) ==
    /\ sidebar.result = None
    /\ \/ Write(IF slice = "lifetime" THEN 4 ELSE 3)
       \/ Present
       \/ \E status \in IF slice \in {"ack", "filter"} THEN {"exact", "generation", "seq"} ELSE {"exact"} :
             ReceiveAck(status)
       \/ (slice \in {"ack", "filter"} /\ RejectFrame)
       \/ (sidebar.packet = None /\ (Emit \/ (slice = "controls" /\ Malformed)))
       \/ Deliver
       \/ (slice \in {"switch", "ack", "filter"} /\ Switch(slice))
       \/ (slice = "lifetime" /\ (Reorder \/ Hide \/ Reopen))
       \/ (slice = "controls" /\ Disable)
       \/ (slice = "filter" /\ (EarlierQuery \/ ExitFilter))
       \/ (slice \in {"switch", "lifetime", "filter"} /\ (Cover \/ Dismiss))

ExactAction ==
    IF sidebar.result = None THEN TRUE
    ELSE sidebar.result.actual = None \/ sidebar.result.actual = sidebar.result.expected

OfferedActionAdmitted ==
    IF sidebar.result = None THEN TRUE
    ELSE sidebar.result.expected = None \/ sidebar.result.actual = sidebar.result.expected

ExitActionAdmitted == sidebar.exit = None \/ sidebar.exit.actual = sidebar.exit.expected

OnlyExactAck == sidebar.bound = sidebar.acked

FocusRestored ==
    /\ sidebar.focus = Focus(sidebar)
    /\ sidebar.selected = (IF sidebar.live = None THEN "editor" ELSE sidebar.live.provider)
=============================================================================
