# Native extension card focus

When two cards are displayed, a focus change in the native frontend must reach the Editor before it captures the next shortcut. The existing [focused shortcut model](../surface-revisions/sidebar-admission.md#focused-extension-shortcuts-6660-implementation-handoff-for-6460) proves what follows from a selection. This model covers the handoff that gives the Editor that selection while an earlier input effect is still parked.

Use the existing ordered `surface_action` envelope on a host-owned singleton surface for card focus observation. The host surface disambiguates the verbs from extension actions on surface 131. An enter or leave identifies the exact committed card offer and uses row zero. The native observer reports actual focus edges and a new committed offer on the responder that still holds focus. Moving between controls within one card preserves focus. A stale native teardown belongs to its previous local focus occurrence, so it must be filtered before sending even when the card still displays the same offer. Keep pointer activation on the existing card action route.

Use the same host singleton for the extension sidebar. Keep `enter` and `leave` for surface-131 cards. Use `rail_enter` and `rail_leave` for the committed surface-7 offer and row zero. Compare the surface class as part of the offer identity, since a card and a rail can have the same offer number. Keep one focus lineage across both kinds. A valid native selection changes host focus without running an extension action. Only an acknowledged, live extension-provider publication can supply a rail shortcut witness. Sessions and native filter text entry have their own input ownership.

The Editor observes the focus edge at input ingress without waiting for queued effects. Each effective transition advances the focus lineage used by #6460. An enter supersedes the previous focus immediately, even if the new offer has yet to receive its exact acknowledgement. Capture a shortcut witness only if the offer is both acknowledged and live at key ingress. At dispatch, check the captured offer and lineage again. An acknowledgement after capture cannot create authority for a queued key.

Both original cards remain distinct even though they can expose the same action. The model starts with both acknowledged and one selected, explores both selection directions, and interleaves native production with receipt on a single ordered connection. It isolates one parked effect and one replacement offer. Frame transport, modal priority, action resolution, and effect work stay in their existing models. `NoRetargetOrDuplicate` checks every dispatched key against the trace's expected target. `FreshKeysConverge` requires each trace to reach the expected fresh actions. Fair receipt and draining of the finite queues prove completion.

| Trace | Expected result |
| --- | --- |
| Park a key on A, switch to B, press again, then release the wait | Only the second key runs, and it runs on B |
| Leave and return to A without changing the offer | The original key expires and the fresh key runs on A |
| After returning to A, tear down the previous responder | The stale tear-down has no effect, and both fresh keys run on A |
| Move between two controls on A | Both admitted keys retain their target |
| Switch to an offer that has not been acknowledged, then release the wait before the ACK | The previous focus loses authority immediately, and only a key captured after the ACK runs |
| Replace the focused card's offer without moving native focus | The focused responder reports the new offer, and only a key captured after its ACK runs |
| Send a wrong ACK before the correct ACK | The wrong ACK admits no key, and a key captured after the correct ACK runs |
| Park a key on a rail and move to a card, or move from card to rail | Only a fresh key runs, even if the wire offer numbers coincide |
| Return from card to the same rail while keys are parked and its previous responder tears down | Only the key captured after the return runs |
| Replace an extension rail with Sessions and inject a host rail-enter action for its acknowledged offer | The Editor rejects the Sessions offer and no key reaches an extension |
| Switch to an extension rail before its offer has been acknowledged | The previous card loses authority immediately, and only a rail key captured after the acknowledgement runs |

Run `scripts/tlc native-extension-card-focus` and `scripts/tlc native-extension-card-focus --bugs`. The negative controls let a key overtake focus on the wire, queue focus behind the wait, release a stale local responder, ignore focus lineage, capture at drain, retain focus on the previous card until the new offer is acknowledged, fail to report a replacement offer on the still-focused responder, and accept an ACK for the wrong frame.

Two rail controls erase the surface class from offer identity or treat a Sessions publication as an extension provider. Both admit an incorrect action. The separate [Escape model](../native-extension-focus-escape/README.md) covers the return to the editor when no pending input claims the key.
