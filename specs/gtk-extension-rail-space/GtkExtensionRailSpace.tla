----------------------- MODULE GtkExtensionRailSpace -----------------------
EXTENDS Naturals, Sequences

CONSTANTS Defect, Scenarios
VARIABLE s
vars == <<s>>

(* Produce | GTK app window key/focus observation, shell focus and surface panels decide whether the exact extension rail responder owns physical Space.
 *         | Compare macOS SpaceLeaderChord for the phase order. A pending or repeating press cancels on a changed responder, offer, or eligibility. Consume its remaining repeat and release.
 * Send    | GTK IntentSink preserves the existing space_leader_gesture order alongside native focus observations and input.
 * Receive | GuiActionHandler and Input.CUA.SpaceLeader bind Begin to the current Editor owner and resolve the same press. Input.Ordered and NativeExtensionCardFocus cover shortcut admission and parked keys.
 * Release | NativeFocus.release retires Editor authority before GTK settles Escape from a committed frame. Keep the last native observation until leave or a newer enter. A stale rail gesture cannot bind a different effective owner in that interval.
 *         | Here host outcomes stand for accepted phases, Vim leader entry, the scoped suffix, or ordinary input to the current widget. The model does not implement Which-key or key parsing.
 *)

Scope(kind, offer, occurrence) == [kind |-> kind, offer |-> offer, occurrence |-> occurrence]
Rail == Scope("rail", 1, 1)
NoScope == Scope("none", 0, 0)
NextScope(kind) ==
    CASE kind = "renew" -> Scope("rail", 2, 1)
      [] kind = "reentry" -> Scope("rail", 1, 2)
      [] OTHER -> Scope(kind, 1, 2)

Moves == {"document", "filter", "sessions", "modal", "renew", "reentry"}
FocusLossCases == {"document", "filter", "sessions", "modal", "renew", "reentry"}
ModifiedDown == {"shift-down", "control-down", "alt-down", "super-down"}
Eligible(scope) == scope.kind = "rail" \/ (Defect = "capture-filter" /\ scope.kind = "filter")
Token(kind, scope) == [kind |-> kind, scope |-> scope]
RawSpace(scope) ==
    CASE scope.kind = "document" -> "document-space"
      [] scope.kind = "filter" -> "filter-space"
      [] scope.kind = "sessions" -> "sessions-activate"
      [] scope.kind = "modal" -> "modal-space"
      [] OTHER -> "rail-activate"

Plan(scenario) ==
    CASE scenario = "tap" -> <<"down", "up">>
      [] scenario = "suffix" -> <<"prefix", "down", "up">>
      [] scenario = "chord" -> <<"down", "key", "repeat", "up", "down", "up">>
      [] scenario = "repeat" -> <<"down", "repeat", "repeat", "up">>
      [] scenario = "repeat-then-key" -> <<"down", "repeat", "key", "repeat", "up", "down", "up">>
      [] scenario = "repeat-focus-loss" -> <<"down", "repeat", "document", "repeat", "up", "down", "up">>
      [] scenario = "modified-start" -> <<"shift-down", "up", "control-down", "up", "alt-down", "up", "super-down", "up">>
      [] scenario = "modified-repeat" -> <<"down", "repeat-modified", "up-modified">>
      [] scenario = "modified-release" -> <<"down", "up-modified">>
      [] scenario = "enter" -> <<"enter", "down", "enter", "repeat", "up">>
      [] scenario \in FocusLossCases -> <<"down", scenario, "repeat", "up", "down", "up">>
      [] scenario = "filter-to-rail" -> <<"filter", "down", "renew", "repeat", "up", "down", "up">>
      [] scenario = "filter-repeat" -> <<"filter", "down", "repeat", "up">>
      [] scenario = "document-repeat" -> <<"document", "down", "repeat", "up">>
      [] scenario = "escape-space-gap" -> <<"escape", "down", "up", "settled-return", "down", "up">>
      [] scenario = "escape-repeat-gap" -> <<"escape", "down", "repeat", "repeat", "up", "settled-return", "down", "up">>
      [] scenario = "escape-new-rail" -> <<"escape", "down", "up", "renew", "down", "up">>
      [] scenario = "escape-valid-document-gesture" -> <<"escape", "down", "up", "settled-return", "document-begin", "document-tap">>
      [] scenario = "modal-space-gap" -> <<"cover", "down", "up", "modal", "down", "up">>

TapOutcome(model) == IF model = "vim" THEN <<"leader">> ELSE <<>>

ExpectedWire(scenario) ==
    CASE scenario = "tap" -> <<"begin", "tap">>
      [] scenario = "suffix" -> <<"prefix", "begin", "tap">>
      [] scenario = "chord" -> <<"begin", "chord", "begin", "tap">>
      [] scenario = "repeat" -> <<"begin", "repeat-initial", "repeat-next", "cancel">>
      [] scenario = "repeat-then-key" -> <<"begin", "repeat-initial", "key", "begin", "tap">>
      [] scenario = "repeat-focus-loss" -> <<"begin", "repeat-initial", "cancel", "observe", "document-space">>
      [] scenario = "modified-start" -> <<"modified-space", "modified-space", "modified-space", "modified-space">>
      [] scenario = "modified-repeat" -> <<"begin", "repeat-initial", "cancel">>
      [] scenario = "modified-release" -> <<"begin", "tap">>
      [] scenario = "enter" -> <<"enter", "begin", "cancel", "enter">>
      [] scenario \in {"document", "filter", "sessions", "modal"} ->
           <<"begin", "cancel", "observe", RawSpace(NextScope(scenario))>>
      [] scenario = "renew" -> <<"begin", "cancel", "observe", "begin", "tap">>
      [] scenario = "reentry" -> <<"begin", "cancel", "observe", "observe", "begin", "tap">>
      [] scenario = "filter-to-rail" -> <<"observe", "filter-space", "observe", "begin", "tap">>
      [] scenario = "filter-repeat" -> <<"observe", "filter-space", "filter-space">>
      [] scenario = "document-repeat" -> <<"observe", "document-space", "document-space">>
      [] scenario = "escape-space-gap" -> <<"escape", "begin", "tap", "observe", "document-space">>
      [] scenario = "escape-repeat-gap" -> <<"escape", "begin", "repeat-initial", "repeat-next", "cancel", "observe", "document-space">>
      [] scenario = "escape-new-rail" -> <<"escape", "begin", "tap", "observe", "begin", "tap">>
      [] scenario = "escape-valid-document-gesture" -> <<"escape", "begin", "tap", "observe", "begin", "tap">>
      [] scenario = "modal-space-gap" -> <<"cover", "begin", "tap", "observe", "modal-space">>

ExpectedEffects(scenario, model) ==
    CASE scenario = "tap" -> TapOutcome(model)
      [] scenario = "suffix" -> <<"suffix">>
      [] scenario = "chord" -> <<"chord">> \o TapOutcome(model)
      [] scenario = "repeat" -> <<"repeat-initial", "repeat-next">>
      [] scenario = "repeat-then-key" -> <<"repeat-initial", "key">> \o TapOutcome(model)
      [] scenario = "repeat-focus-loss" -> <<"repeat-initial", "document-space">>
      [] scenario = "modified-start" -> <<"modified-space", "modified-space", "modified-space", "modified-space">>
      [] scenario = "modified-repeat" -> <<"repeat-initial">>
      [] scenario = "modified-release" -> TapOutcome(model)
      [] scenario = "enter" -> <<"enter", "enter">>
      [] scenario \in {"document", "filter", "sessions", "modal"} -> <<RawSpace(NextScope(scenario))>>
      [] scenario \in {"renew", "reentry"} -> TapOutcome(model)
      [] scenario = "filter-to-rail" -> <<"filter-space">> \o TapOutcome(model)
      [] scenario = "filter-repeat" -> <<"filter-space", "filter-space">>
      [] scenario = "document-repeat" -> <<"document-space", "document-space">>
      [] scenario \in {"escape-space-gap", "escape-repeat-gap"} -> <<"document-space">>
      [] scenario = "escape-new-rail" -> TapOutcome(model)
      [] scenario = "escape-valid-document-gesture" -> IF model = "cua" THEN <<"document-space">> ELSE <<"leader">>
      [] scenario = "modal-space-gap" -> <<"modal-space">>

ExpectedBegins(scenario) ==
    CASE scenario \in {"chord", "repeat-then-key"} -> <<Rail, Rail>>
      [] scenario \in {"renew", "reentry"} -> <<Rail, NextScope(scenario)>>
      [] scenario \in {"filter-to-rail", "escape-new-rail"} -> <<NextScope("renew")>>
      [] scenario = "escape-valid-document-gesture" -> <<NextScope("document")>>
      [] scenario \in {"modified-start", "filter-repeat", "document-repeat", "escape-space-gap", "escape-repeat-gap", "modal-space-gap"} -> <<>>
      [] OTHER -> <<Rail>>

Init ==
    \E scenario \in Scenarios, model \in {"vim", "cua"}:
        s = [scenario |-> scenario, model |-> model, produced |-> 0, native |-> Rail,
             phase |-> "idle", outside |-> NoScope, wire |-> <<>>, sent |-> <<>>, host |-> Rail, reported |-> Rail,
             held |-> NoScope, suffix |-> FALSE, effects |-> <<>>, begins |-> <<>>, mismatchedScope |-> FALSE,
             releaseLeak |-> FALSE]

Send(state, kind, scope) ==
    [state EXCEPT !.wire = Append(@, Token(kind, scope)), !.sent = Append(@, kind)]

Cancel(state) ==
    IF state.phase \in {"pending", "repeating"}
    THEN [Send(state, "cancel", state.native) EXCEPT !.phase = "spent"]
    ELSE state

SameNativeScope(a, b) ==
    IF Defect = "ignore-occurrence"
    THEN a.kind = b.kind /\ a.offer = b.offer
    ELSE a = b

SameWireOffer(a, b) == a.kind = b.kind /\ a.offer = b.offer

Capture(state, action) ==
    CASE action \in Moves ->
           LET next == NextScope(action)
               prior == IF SameNativeScope(state.native, next) \/ Defect = "omit-cancel"
                        THEN state ELSE Cancel(state)
               departed == IF action = "reentry" /\ Defect # "skip-reentry-leave"
                           THEN Send(prior, "observe", NoScope) ELSE prior
               reported == IF action = "renew" /\ Defect = "publish-old-offer" THEN state.native ELSE next
           IN [Send(departed, "observe", reported) EXCEPT !.native = next]
      [] action = "escape" -> Send(Cancel(state), "escape", state.native)
      [] action = "cover" -> Send(state, "cover", state.native)
      [] action = "settled-return" ->
           LET next == NextScope("document")
           IN [Send(Cancel(state), "observe", next) EXCEPT !.native = next]
      [] action = "document-begin" -> Send(state, "begin", state.native)
      [] action = "document-tap" -> Send(state, "tap", state.native)
      [] action = "down" \/ (action \in ModifiedDown /\ Defect = "capture-modified") ->
           IF Eligible(state.native)
           THEN LET started == [Send(state, "begin", state.native) EXCEPT !.phase = "pending"]
                IN IF Defect = "emit-raw-space" THEN Send(started, RawSpace(state.native), state.native) ELSE started
           ELSE [Send(state, RawSpace(state.native), state.native) EXCEPT !.phase = "outside", !.outside = state.native]
      [] action \in ModifiedDown -> Send(state, "modified-space", state.native)
      [] action = "repeat-modified" /\ Defect = "leak-modified-repeat" -> Send(state, "modified-space", state.native)
      [] action \in {"repeat", "repeat-modified"} ->
           CASE state.phase = "pending" ->
                  [Send(state, "repeat-initial", state.native) EXCEPT !.phase = "repeating"]
             [] state.phase = "repeating" -> Send(state, "repeat-next", state.native)
             [] state.phase = "spent" /\ Defect = "leak-cancelled-repeat" ->
                  Send(state, RawSpace(state.native), state.native)
             [] state.phase = "outside" /\ Eligible(state.native) /\ Defect = "adopt-outside-repeat" ->
                  [Send(state, "begin", state.native) EXCEPT !.phase = "pending"]
             [] state.phase = "outside" /\ state.native = state.outside /\ Defect # "drop-outside-repeat" ->
                  Send(state, RawSpace(state.native), state.native)
             [] OTHER -> state
      [] action \in {"up", "up-modified"} ->
           LET resolved == CASE state.phase = "pending" -> Send(state, "tap", state.native)
                             [] state.phase = "repeating" -> Send(state, "cancel", state.native)
                             [] state.phase = "spent" /\ Defect = "release-spent-tap" -> Send(state, "tap", state.native)
                             [] OTHER -> state
           IN [resolved EXCEPT !.phase = "idle", !.outside = NoScope]
      [] action = "key" ->
           CASE state.phase = "pending" -> [Send(state, "chord", state.native) EXCEPT !.phase = "spent"]
             [] state.phase = "repeating" /\ Defect = "drop-repeat-key" -> state
             [] state.phase = "repeating" -> [Send(state, "key", state.native) EXCEPT !.phase = "spent"]
             [] OTHER -> Send(state, "key", state.native)
      [] action = "enter" ->
           IF state.phase = "pending" /\ Defect = "chord-activation"
           THEN [Send(state, "chord", state.native) EXCEPT !.phase = "spent"]
           ELSE Send(Cancel(state), "enter", state.native)
      [] action = "prefix" -> Send(state, "prefix", state.native)

Produce ==
    LET plan == Plan(s.scenario) IN
    /\ s.produced < Len(plan)
    /\ plan[s.produced + 1] # "settled-return" \/ s.host.kind = "document"
    /\ s' = Capture([s EXCEPT !.produced = @ + 1], plan[s.produced + 1])

Apply(state, event) ==
    CASE event.kind = "observe" ->
           IF SameWireOffer(state.reported, event.scope) THEN state
           ELSE [state EXCEPT !.host = event.scope, !.reported = event.scope, !.held = NoScope, !.suffix = FALSE]
      [] event.kind = "escape" ->
           [state EXCEPT !.host = NextScope("document"), !.held = NoScope, !.suffix = FALSE]
      [] event.kind = "cover" ->
           [state EXCEPT !.host = NextScope("modal"), !.held = NoScope, !.suffix = FALSE]
      [] event.kind = "begin" ->
           IF (state.host = state.reported /\ state.host.kind \in {"rail", "document"}
                /\ (state.host.kind # "document" \/ Defect # "block-document-after-leave"))
                \/ (Defect = "bind-begin-after-release" /\ state.host.kind = "document")
                \/ (Defect = "bind-begin-under-cover" /\ state.host.kind = "modal")
           THEN [state EXCEPT !.held = state.host, !.begins = Append(@, state.host),
                             !.mismatchedScope = @ \/ event.scope # state.host]
           ELSE state
      [] event.kind = "cancel" -> [state EXCEPT !.held = NoScope]
      [] event.kind = "prefix" -> [state EXCEPT !.suffix = TRUE]
      [] event.kind = "key" -> [state EXCEPT !.held = NoScope, !.effects = Append(@, "key")]
      [] event.kind \in {"tap", "chord", "repeat-initial", "repeat-next"} ->
           IF state.held = state.host /\ state.host # NoScope
           THEN LET document == state.host.kind = "document" /\ state.model = "cua"
                    overlay == state.host.kind = "modal"
                    effect == CASE document -> <<"document-space">>
                                [] overlay -> <<"modal-space">>
                                [] event.kind # "tap" -> <<event.kind>>
                                [] state.suffix -> <<"suffix">>
                                [] OTHER -> TapOutcome(state.model)
                    keep == event.kind \in {"repeat-initial", "repeat-next"}
                IN [state EXCEPT !.effects = @ \o effect,
                                 !.held = IF keep THEN state.host ELSE NoScope, !.suffix = FALSE,
                                 !.mismatchedScope = @ \/ event.scope # state.held,
                                 !.releaseLeak = @ \/ ((document \/ overlay) /\ event.scope.kind = "rail")]
           ELSE state
      [] OTHER ->
           IF event.scope = state.host THEN [state EXCEPT !.effects = Append(@, event.kind)] ELSE state

Receive ==
    /\ Len(s.wire) > 0
    /\ s' = Apply([s EXCEPT !.wire = Tail(@)], Head(s.wire))

Next == Produce \/ Receive
Spec == Init /\ [][Next]_s /\ WF_s(Produce) /\ WF_s(Receive)
IsPrefix(xs, ys) == Len(xs) <= Len(ys) /\ xs = SubSeq(ys, 1, Len(xs))

OnlyIntendedGestures ==
    /\ IsPrefix(s.sent, ExpectedWire(s.scenario))
    /\ IsPrefix(s.effects, ExpectedEffects(s.scenario, s.model))
    /\ IsPrefix(s.begins, ExpectedBegins(s.scenario))
    /\ ~s.mismatchedScope
NoReleasedRailEdit == ~s.releaseLeak

Finished == s.produced = Len(Plan(s.scenario)) /\ s.wire = <<>>
ExpectedOutcome == Finished =>
    /\ s.sent = ExpectedWire(s.scenario)
    /\ s.effects = ExpectedEffects(s.scenario, s.model)
    /\ s.begins = ExpectedBegins(s.scenario)
    /\ s.held = NoScope
Finishes == <>Finished
=============================================================================
