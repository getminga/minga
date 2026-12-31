# Physical Space on a GTK extension sidebar

The native GTK window must give the Editor a physical Space press while an extension sidebar has keyboard focus. Use the existing gesture messages for press, tap, chord, repeat, and cancel. The Editor already uses those messages to start the Vim leader, resolve a scoped suffix such as `g SPC`, and handle CUA without editing the document behind the rail.

Start a gesture only on an eligible extension rail responder and only from a new unmodified Space press. The press keeps the committed offer and local focus occurrence it started with. Leaving the responder, replacing the offer, or giving a filter or modal keyboard ownership cancels a pending or repeating press. Consume the old press's remaining repeats and release. A later fresh press follows the new owner. Keep Enter and Space on non-extension controls and native text fields on their usual paths.

The model records the gesture sequence and interleaves native production with FIFO delivery to the Editor. `observe` represents the existing host focus observation, and the scope beside each gesture is an assertion aid. The gesture packets do not carry an offer. The Editor binds `begin` to its ordered current owner. The extension focus and Escape models cover focus admission and the return to the document. This model checks the producer's ordering, including interruption of a physical press.

Idle Escape can release Editor focus before GTK commits the result. A programmatically opened modal can also take authority before it is visible. Keep the last reported native extension occurrence separate from effective Editor focus until the matching native leave, a newer native enter, or a connection reset. During this gap, deny a gesture that would bind the old rail's physical Space to the document or modal. The frontend reports the real focus transition through the ordered path before sending input from the new owner. The final document-gesture trace also exercises the existing AppKit document route, so the shared Editor guard preserves legitimate document gestures.

The traces assume the active window receives the press and release. On deactivation, retire the gesture. Recovery must keep an ambiguous held repeat from starting a fresh press when the window returns. That boundary needs a native check because GTK may miss the intervening release.

| Trace | Expected result |
| --- | --- |
| Tap Space, or type `g SPC` while the extension rail holds focus | One begin and tap. A bare tap can start the Vim leader, and a declared suffix may run in either editing model |
| Hold Space and press a second key before releasing it | One begin and chord. Release and any repeat after the chord add no gesture |
| Let hardware repeat twice, then release | One begin, initial repeat, next repeat, and cancel |
| Press an ordinary key after Space begins repeating | The ordinary key passes through and ends the repeat sequence. Remaining repeats and release do nothing. A fresh Space can start another gesture |
| Leave the rail while Space is already repeating | Cancel before handing focus to the document. Only a fresh Space can type there |
| Start with modified Space, or change modifiers after an eligible press began | A modified press starts no gesture. A previously captured repeat or release still belongs to the original press |
| Activate a native control with Enter | Enter reaches the control. If a Space press was pending, cancel it before allowing Enter |
| Move into the document, a native filter, Sessions, or a modal while Space is held | The held press cancels. Its remaining events cannot type or activate, even though a fresh press can |
| Replace the rail offer or return to the same offer with a new focus occurrence | The old physical press cannot resolve on the new rail. The next press binds the new owner |
| Start Space in a filter and move into a rail before the release | A repeat from the filter cannot start a rail gesture |
| Keep Space pressed within the same filter or document | Ordinary native input still receives its repeat |
| Press and release Space on the old rail before GTK commits idle Escape's return to the document | The stale Begin and Tap cannot edit the CUA document. A fresh press after the native return uses the document |
| A Space press repeats on the old rail, or a new rail takes focus before Escape's return frame | The old press has no document authority. A fresh gesture on the newly reported rail can bind its exact occurrence |
| The native leave arrives before a legitimate document Space gesture | The gesture can now bind the document and type one CUA space |
| The Editor opens a modal and Space arrives from the still-visible rail | The old gesture cannot type into the modal. Native modal Space works after the focus observation |

Run `scripts/tlc --models gtk-extension-rail-space`. The negative controls cover native activation leaking through a gesture, Enter captured as a chord, a captured filter key, a stale offer or missing leave edge, missing cancellation, stale repeats or releases, modified input, dropped native repeats or ordinary keys, and incorrect gesture admission when the Editor leaves the rail before the native focus change.
