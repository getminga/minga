# Returning from an extension surface with Escape

Escape first goes through ordered Editor input. If pending input claims it, the frontend leaves the current responder in place. If no higher-priority input owns it and the captured extension surface is still current, the Editor releases that focus. Escape does not hide the surface or notify the extension that it closed.

On macOS and GTK, send the key once and capture the input sequence, exact committed offer, surface class and local focus occurrence. The Editor projects its focus decision through the card or structured list's existing `focused` field. A frontend returns to the editor responder only after it commits a frame that covers the key's input sequence, reports the captured offer unfocused and still matches that exact local focus occurrence. Continue to report actual native focus edges through the ordered path. An input sequence tells the frontend when the frame was produced relative to the key. The committed focus field supplies the result.

This model starts with an acknowledged extension card or extension rail. It slices out ordered Escape, one pending command, a committed focus update, and one possible focus change or frame fault. It treats input sequences as increasing integers within one connection. Production uses the same nonzero, wrap-aware comparison as the existing input barrier. The native focus observation and shortcut witness model covers the ingress order. Modal priority and frame admission and recovery remain in their own models.

| Trace | Expected result |
| --- | --- |
| A register prompt is pending, then the user presses Escape twice | The first cancels the prompt and retains focus. The second returns to the editor |
| Both Escape presses enter the queue before a committed result | The Editor still owns the captured surface immediately after cancelling pending input. The result that covers the second press returns focus to the editor |
| Another focus occurrence starts while Escape is queued | A stale Escape cannot release the new occurrence |
| The frontend returns to the same offer before the release frame arrives | The old reply cannot move the new responder |
| The focused responder receives a different offer before the release frame arrives | The old reply cannot move the responder that now has the replacement offer |
| Focus moves between a card and a rail whose raw offer numbers match | The release may only affect the original surface |
| An older frame or a rejected frame reports the surface unfocused | Focus stays until there is a matching committed result |
| A committed frame covers the Escape sequence but omits the captured surface or reports a different offer or class | That frame cannot return native focus to the editor |
| The next committed update echoes a later input because the frames coalesced | The matching committed focus state still settles the release |

Run `scripts/tlc native-extension-focus-escape` and `scripts/tlc native-extension-focus-escape --bugs`. The negative controls release before pending input for each press pattern, release a replacement at drain, require sequence equality, or ignore the input sequence, rejected admission, target of the committed frame, local occurrence or renewed offer.
