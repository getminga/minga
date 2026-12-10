# Rust client: does a newer frame replace an unread one in the slot, or does the reader wait?

Status: settled. The reader waits, and it owns the slot before it reads. The decision is at the end.

## The question

The Rust reader thread hands each decoded frame to the main loop through a slot that holds one unread frame. When the reader has decoded another frame and the main loop has not taken the first, the reader can do one of two things:

- **Wait.** The reader keeps its frame until the main loop takes the unread one, and reads nothing more meanwhile. This is what the macOS app does (#2824, #3466).
- **Replace.** The reader puts its frame in the slot in place of the unread one, when the new frame is a keyframe of a newer generation (`CanReplace` in `FrameProtocol.tla`), and waits in every other case.

The ticket (#5401) asks for the second, "only when that is safe for delta bases". The model was asked whether the rule is safe, and what it buys.

## What the model shows

These results come from the model as it stood before the decision, when the reader could read one frame ahead of the slot and a `SlotPolicy` constant chose between replacing (`"replace-keyframe"`) and waiting (`"wait"`). Both policies were run on the bounds of `checks/rust-client.cfg` (three intents, two faults), and both passed every rule: neither broke `BaseIsApplied`, `NoWrongBase`, `StaleStatusIsInert`, `SlotKeepsNewest` or `Progress`. The replace policy reached 1,804,368 distinct states and the wait policy 1,800,445. That version of the model was never committed, so its definitions are copied under "The earlier definitions" below.

An invariant named `OnlyKeyframeOvertakes` also held, in both. It said that whenever the reader holds a frame behind an unread one, the held frame is a keyframe of a newer generation, and the BEAM is no longer waiting for the unread frame's status. That follows from the BEAM's single frame credit: it sends a second frame before the first is acknowledged only after it has given up on the first, and then the second is a recovery keyframe in a new generation. Three things follow:

1. The condition in the replace rule is always true when it is asked. A reader that replaced any unread frame would behave the same under today's BEAM. The condition is a guard against a later BEAM change (more than one frame credit, for example), not something today's runs exercise.
2. With the replace rule the reader never waits on a full slot for a frame. With the waiting rule it waits exactly in the case where the unread frame is already dead: the BEAM has abandoned it, its status will be ignored as stale, and the keyframe behind it carries everything.
3. The replaced frame needs no status. The model sends none for it and `Progress` still holds.

So the two rules are equally correct, and they differ in cost. Waiting makes the main loop validate and publish a frame nobody wants, then queue a status the BEAM discards, before it reaches the keyframe. Replacing skips that work.

## The earlier definitions

`ClientRead` had no admission guard, only `cHeld = NoFrame`. `ClientHandoff` filled the slot when `cSlot = NoFrame \/ (SlotPolicy = "replace-keyframe" /\ CanReplace(cHeld, cSlot))` and was otherwise not enabled.

```
CanReplace(new, unread) == new.b = 0 /\ new.g > unread.g

OnlyKeyframeOvertakes ==
    (cHeld # NoFrame /\ cSlot # NoFrame) =>
        (CanReplace(cHeld, cSlot) /\ ~(rCredit = "awaiting" /\ LeaseFrame(cSlot)))
```

## What the model does not show

- It does not tie a waiting reader to a full pipe. In the model a stall is a separate fault. In the real system a reader that waits stops reading, the pipe fills, and the frontend manager's 50 ms unwritable budget drops its retained frames and asks for keyframe recovery (`MingaEditor.Frontend.Manager` moduledoc). The replace rule never makes the reader wait for a frame, so it adds no such stall; the waiting rule can.
- It models frame transactions only. Commands outside a transaction (window title, clipboard) also come through the reader. The model does not say how they cross to the main loop or how they are ordered against a frame that replaces another.

## Options

1. Replace, with the `CanReplace` condition, and commands outside a transaction cross in wire order through their own queue and are never replaced.
2. Wait, as macOS does.
3. Replace any unread frame, with no condition.

## Decision

Decided on 2026-12-09 by a design review from an agent that did not write the model.

**The reader waits, and it does so before it reads.** The reader must own the slot before it reads the next packet. It gets the slot back only when the main loop's handler for the previous item has returned: after the publish, after the status is queued, and after the frame's effects have run. Nothing is ever replaced, so no frame goes without a status except the existing silent drop of an older generation. This is a fourth option, stricter than "wait" above, and it is what the macOS app does.

Why:

- The epic (#5396) requires it. Its list of what the macOS history requires says the handoff is "taken before the next read (#2787, #2824)", and `macos/Sources/Protocol/ProtocolEventHandoff.swift` holds admission until consumption returns so nested loops cannot reorder events (#3466). Replacing needs the reader to read a second frame while the slot is full, which that rule forbids. Both policies above broke it, because both let the reader read ahead. The authority order puts the macOS app's behavior above a review, and no design doc overrides it.
- The BEAM is built around this reader. `MingaEditor.Frontend.Manager` treats a full pipe as a frontend that is behind, not gone (#4695). A reader that stops reading is the back-pressure the manager expects.
- Replacing buys almost nothing. `OnlyKeyframeOvertakes` showed the reader holds a frame behind an unread one only after the BEAM has already given up on the unread frame, which means the main loop has been stuck for a long time. It saves one wasted apply in that rare case and never helps the normal path.
- Replacing makes commands outside a transaction worse. The title, window background and link cursor follow a frame as separate packets and must apply after it. Replacing would need a second queue merged back into wire order, and a title behind a full slot could not replace anything anyway.

What the model has now: `ClientRead` is enabled only when `ReaderAdmitted` holds (the slot is empty and the main loop has finished the frame before). `ReaderWaitsForAdmission` checks it, and `bugs/rust-reader-reads-ahead.cfg` reintroduces a reader that reads ahead. `SlotKeepsNewest` stays, with `bugs/rust-full-slot-drops-newest.cfg`. `CanReplace`, `OnlyKeyframeOvertakes` and the wait variant are gone. `checks/rust-client.cfg` passes with 1,576,365 distinct states, and it also checks `SlowReaderKeepsConnection` under the #4695 back-pressure rule.

Conditions for the ticket that builds the reader, handoff and writer threads:

- The slot holds one decoded packet: a whole transaction, a batch of commands outside a transaction, or a decode failure. All three cross through the same slot in wire order. A command of that kind inside an open transaction is staged into it.
- `Slot::acquire` blocks the reader before each read, and the slot is released only when the main loop's handler returns. Delivery runs as a GLib source on the default main context so it keeps working inside nested main loops, and a second item is never applied while one is being applied.
- No effect may block on, or spin a nested loop waiting for, a later BEAM message.
- The writer queue has no bound, on purpose: accepted input is never dropped (#3340).

This replaces the sentence in #5401's notes that asks for a newer frame to replace an unread one when that is safe for delta bases.
