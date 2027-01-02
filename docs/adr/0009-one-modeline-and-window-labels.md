# ADR-0009: One modeline follows focus, and windows are labelled only when there are several

**Status:** Accepted (2026-11-27). Clarifies [ADR-0006](0006-the-spine.md) decisions 1 and 2.

## Decision

1. **There is one modeline.** It sits at the bottom of the window, under any drawer, and carries the state of the focused window: mode, needs-you, file, change position, git, Minga, diagnostics, filetype and position. When focus moves to another window, the modeline changes to that window's state. No window has a modeline of its own.
2. **The title bar follows focus too.** It names the focused window's buffer, as it does today. *(Amended 2027-01-01, #6804 / #6805: on native GUI windows, focused file and session names move out of both the visual title bar and the GUI modeline whenever a persistent `32 pt` Jump Bar is visible (`pane_header_active? == true`). The visual title bar becomes strictly window-scoped chrome (clickable `minga ⌄`, Project and Agents segmented control, Connected Nodes `[server] N`, and three quiet pane toggles) while OS window titles (`NSWindow.title` and GTK `window.set_title` via `0x16`) continue to name the focused file or session for Mission Control, the Window menu, KWin, and Orca. Non-Jump-Bar focus surfaces such as `*minga-queue*`, live prompts, modals, Onboarding `Welcome`, and focused bottom drawers retain their surface-context label in the GUI modeline.)*
3. **A window is labelled only when there is more than one.** While two or more buffer windows are visible, each one carries a label at its top edge naming its buffer: the file name followed by its project-relative directory in the secondary colour, and the unsaved dot when it applies. With a single buffer window there is no label, so the resting screen is unchanged. (Amended 2026-12-11, #5571: on native GUI frontends, adjacent split panes share one calm 32 pt recessed chrome rail where the active pane lifts seamlessly into the editor surface with rounded top corners and an open bottom seam; the terminal frontend keeps a single reserved top label row. Amended 2027-01-01, #6804 / #6805: on native GUI frontends, single-pane and split-pane file, unnamed/scratch, outside-project, conversation, and terminal windows all render the persistent `32 pt` Jump Bar aligned with the `32 pt` sidebar header rail so splitting never shifts buffer rows or flips path reading order; `*home*`, Onboarding, Subagent Peek, `*minga-review*`, and bottom drawers remain excluded. The TUI keeps its `>= 2` pane gate so single-pane terminal windows do not lose row 0.)
4. **The label is a name, not a second modeline.** It carries no mode, no position, no diagnostics and no key hints. The focused window's label uses the primary text role and the others use the secondary role. Clicking a label focuses its window. *(Amended 2027-01-01, #6804 / #6805: clicking an already-focused file Jump Bar opens the File Switcher (`SPC ,`) and clicking an already-focused session Jump Bar opens Sessions (`SPC a l`).)*
5. **A drawer that shows a buffer is a window, but a drawer with its own header is not labelled** and does not count toward "two or more buffer windows". (Amended 2026-11-28. The earlier text labelled a buffer drawer like any other window. The run drawer opens by itself on a failure, so that rule moved the file's text down a row with no key pressed, against the consequence below.) A drawer that shows a list keeps its header and has no label.
6. **A conversation beside a file is a window too.** (Amended 2026-12-10, #5432.) When the agent conversation shares the window with another pane, both panes carry a label of the same height, and the conversation's label names Minga and the conversation's goal. A conversation that fills the window has no label, as a lone file has none. *(Amended 2027-01-01, #6804 / #6805: on native GUI frontends, a single full-window conversation also renders the persistent `32 pt` Jump Bar so it aligns continuously with the `32 pt` Sessions sidebar header and uses the unified untitled label `New agent`; the TUI stays headerless for a lone conversation.)*

## Context

ADR-0006 says "The resting screen is your code, a plain title bar, and one modeline", and principle 1 repeats it. `docs/design/anatomy.md` calls the modeline height "a frame metric owned by the status bar". The code agrees: `MingaEditor.Layout.GUI` lays out every window without a modeline, and the frontends draw one status bar under everything.

One sentence in `docs/design/surfaces.md` said the opposite: "with two splits each modeline shows its own file while the title follows the one you are in". The design for the run drawer exposed the conflict, because its reviewers could not agree on where the modeline sits when a drawer opens under a split. Each reading followed from a written rule.

That sentence was covering a real gap. With one modeline and no tab strip, nothing on screen names the buffer in a window you are not in. Two files side by side are told apart only by their contents.

## Options compared

**A modeline per window (Vim's default, Emacs).** Every window shows its own state. It answers "what is in that window", but it repeats the mode pill, git, Minga's state and diagnostics once per split, and the segments that matter most (needs-you, Minga) either appear several times or have to pick one window. It contradicts ADR-0006 decision 1 and costs one row per window all the time.

**One modeline and nothing else (today).** It keeps the resting screen quiet and matches the ADR. It leaves unfocused windows unnamed.

**One modeline plus a label only when there are several windows (Neovim's global statusline with a winbar).** State is said once, in one place. The label appears only when it carries information you need, which is the test principle 1 sets for anything that stays on screen. It costs one row per window, and only while there are splits.

## Why this one

It keeps the Spine's rule that state is said once, and it closes the gap with the smallest thing that names a window. A label that appears and disappears with the split count is context, not a toggle (principle 4): nobody turns it on.

## Consequences

- `docs/design/surfaces.md` changes: the sentence about each split's modeline is replaced, and the label is described next to the title bar.
- `docs/design/anatomy.md` gains the label's metrics when it is built (on macOS, moving to a shared `32 pt` split header rail under #5571; in the terminal, one row at the row pitch with the leading inset of the text).
- On the terminal frontend, the BEAM divides the reported physical grid into panes and reserves row 0 of each split pane for its label before laying out buffer text, so opening the first split moves text down by one row and closing the last split moves it back.
- On native GUI (macOS), the `32 pt` split header rail sits outside the editor text grid (`#5571`), so the BEAM sets `pane_header` without reserving a text row and the frontend reports each pane's `pane_row_fit` after subtracting the `32 pt` header height from that pane's pixel bounds (ADR-0001).
- Designs that put a segment "in the modeline" need no change: there is one, and it follows focus. The run drawer design relies on this.
- A buffer drawer has a header and no label, so opening or closing one never adds or removes a split header row in a file window.
