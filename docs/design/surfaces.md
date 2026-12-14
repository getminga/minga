# Surfaces

The resting screen has three parts: a plain title bar, your text, and the modeline. Everything else is a buffer that appears when you ask for it, in a bottom drawer or a split, and goes away with `q` or `esc`. The same surfaces exist on macOS and in the TUI; [tui.md](tui.md) covers how the terminal draws them. This file says what each surface contains and how it behaves; [anatomy.md](anatomy.md) gives every part's measurements in tokens on both frontends.

## Title bar

No rule is drawn under the title bar or above the modeline on macOS. The bar surface is a different tone from the editor, and that is the separation. Lines stay between panes and drawers, where both sides share a surface.

Traffic lights, the small `minga` wordmark, and the centred file name followed by its project-relative directory in a secondary colour: `retry.ex  lib/minga_agent`. Never the full path after the name, which repeats it. Nothing else: no capsule, no buttons, no tabs.

The title names the focused window, which is what macOS shows in the Window menu, Mission Control and ``⌘` `` switching. There is one modeline, and it follows focus as the title does: its file segment names the focused window's buffer ([ADR-0009](../adr/0009-one-modeline-and-window-labels.md)). While two or more buffer or conversation panes are visible, each one shows a top split header (a shared `32 pt` chrome rail on macOS, or one row in the terminal) with its buffer or conversation name, so a pane you are not in is still named; with a single pane there is no split header. Terminal windows show the buffer and its working directory: `*terminal 2*  ~/code/minga`. The TUI has no title bar; the terminal tab title (OSC 2) carries `retry.ex · minga`.

On Linux the frame belongs to the desktop: a GTK header bar with the same wordmark and title on GNOME, KWin's frame on KDE, and no frame on a tiling window manager ([linux.md](linux.md#the-window-frame)).

When the conversation has focus and no file of its own, leave the title bar's centre and the modeline's file slot empty. The wordmark, mode and task status stay.

When the Review pane has focus on macOS, the title and modeline describe the selected source change instead of repeating the Review buffer name. The TUI still names the focused Review buffer in its modeline, as shown on the terminal review board.

## Modeline

The modeline is the spine. It is the one place state is always visible.

**Order, left to right:**

1. Mode pill (NORMAL, INSERT, VISUAL, TERM, ...). One style everywhere: inset and rounded.
2. Needs-you, only when non-zero, right next to the mode pill, shown once and without a key hint.
3. File: its name, a dot when unsaved, then its folder in a dimmer colour ("server.ex lib/minga/mcp"). The folder is the project-relative directory; outside the project it is enough of the parent directory to tell files that share a name apart.
4. Minga's edit, only when the cursor is inside one of Minga's changes: "Minga's edit 1 of 2".
5. Git branch: "main". The number of changed lines is in its tooltip, not a bare "+11".
6. Minga: the state glyph and words, in regular weight in the state's colour role. "Minga here 2/3" when Minga is working in this file, "Minga editing retry.ex 2/3" when it is working in another, and the state's word when it is not editing a file ("Minga working", "Minga stopped"). When Minga needs you, this segment shows only the needs-you glyph and "Minga" (with "2/3" if there is a plan), because segment 2 already says it; its tooltip says "Minga is waiting for you".
   The state, file, plan and tooltip describe the same conversation: the remembered conversation in ordinary source, the task under Review (including its bound source), or the parent conversation in a peek. The tooltip names the task's goal and explains a wait, failure or retry when the task has reported one. The separate needs-you segment counts all tasks requiring attention, including failed starts. `SPC a v` and the Minga segment open that same conversation; a click from a superseded conversation does nothing.
7. Diagnostics: error and warning marks with counts, the error count in the failure role. While a checker is broken, a persistent problem segment takes this slot instead ("elixir-ls failed", "config: defaults"), so a clean count is never shown when nothing is checking.
8. MCP, only while Minga's MCP server is on: "MCP on · 1 client" or "MCP on · no clients", the first item of the right cluster.
9. Filetype.
10. Position as `Ln 240, Col 31` when the focused surface has a source caret. Conversation, queue and subagent peek omit source filetype and position; their own composer and transcript already show focus. A board that shows a source position while these surfaces have focus is not a position contract.

**Outside control.** While a tool connected over MCP can run Minga's commands (`:mcp_server` and `:mcp_commands` both on), the left side ends with **MCP control** in the warning role, with the MCP icon, in place of the `MCP on` item wherever the config places `:mcp`. It shows even when the configured segments leave `:mcp` out, it never drops, and its hover says "An outside tool can run commands in Minga · :mcp-stop to stop". It goes away as soon as either option is off. Board: `MCP_Control`.

**Truncation**, dropped first to last when the window narrows: optional segments, filetype, position, git, then Minga's words down to the glyph and plan step, then warnings. Mode, needs-you, the file name, change position, diagnostics with errors, persistent problems and MCP control take precedence over all of these. If they still do not fit, use the compact labels the BEAM supplied. The filename keeps the distinguishing directory and unsaved dot; the needs-you mark keeps its count.

**Narrow windows.** Narrowing changes presentation only; every key keeps its meaning. At 600 pt on macOS (the modeline's 13 pt and 12 pt type and 16 pt side insets need that much) and 80 columns in the TUI, the compact forms fit a full editing modeline; the file drops its folder and Minga's edit shortens to "edit 1 of 2". There is no fixed width that can fit arbitrarily long labels or arbitrarily many problems. If the measured essentials exceed the available width, or pending keys are shortened, show whole chips in their original order as far as they fit, with `More ›` at the trailing edge (`More` at 20 columns). Click it, press `SPC h m` (also in Visual mode), or choose Inspect modeline from Help in which-key or the command palette. More names the active shortcut when one is available. The existing focused hover opens at the caret with every configured fact's full explanation and key, including complete file identity and pending keys. Actions are underlined inline, even if they have no bound key. `Tab` / `Shift-Tab` select one fact at a time and scroll it into view; `↩` or a click on any visible part runs the exact offered action if it is still current. Use `j` / `k` or the wheel to read all continuations, and `q` or `esc` to return to the same selection and caret. No extra modeline row or action footer, and no clipped chip becomes a click target. The inspection control is supported down to 160 pt on macOS and 20 columns in the TUI. Drawers truncate task goals before they drop states.

**Icons.** Every item except the mode pill and the position starts with an icon or state mark, so it can be found at a glance; [anatomy.md](anatomy.md#modeline-segments) lists them with the words each item reads. Optional items say what they count in words too: "MCP on · 1 client", "2 background agents", "3 merge conflicts".

**Accessibility.** Each segment is an accessibility element with a label and an action, for example "1 agent needs you. Press SPC a l." VoiceOver announces only when needs-you goes from zero to non-zero.

The resting modeline shows no key hints. Clicking any segment does what its key does.

## Which-key

Pause after `SPC`, or any prefix, and which-key opens as one full-width docked tray anchored above the modeline.

- On macOS, the tray docks edge-to-edge flush above the modeline (`0 pt` outer horizontal and bottom gaps, crisp `1 pt` top border, upward soft shadow) with a `16 pt` internal horizontal content inset matching the modeline, so its left and right edges stay anchored across every prefix. A 40 pt tinted header band (`1 pt` bottom divider) carries clickable breadcrumb chips (`SPC › a Agent`) and live counts on the left, and 24 pt rounded key pills (`⌫ back`, `esc close`) on the right. In the TUI, the panel spans the full terminal width with the breadcrumb in the top border and the panel's keys in the bottom border.
- Groups and actions sit in balanced columns across the tray separated by subtle vertical column dividers, with tracked uppercase section names above each column. Top-level `SPC` splits groups across four balanced sections (`Core`, `Workspace`, `Often`, `Pinned & App`) so every column holds 5 to 6 rows cleanly, and smaller submenus (`SPC f`, `SPC a q`, `SPC q`) distribute evenly across columns inside the same full-width tray.
- On macOS, each entry row is a single 26 pt rounded soft pill (`8 pt` corners, `6 pt` vertical gap, `10 pt` inner horizontal padding) showing a leading BEAM-authored semantic icon, its label, optional live count or plain `⌘` equivalent, and a trailing bold monospaced accent key (with no nested keycap box). In the TUI, each entry is `key  Label` with counts after the label. Counts update while the panel is open.
- The ⌘ equivalent appears beside an entry when one exists, so the menu bar and the leader teach each other.
- `⌫` goes back up one group and keeps the panel open (`SPC a` to `SPC`); at `SPC` it closes the panel, like `esc`.
- Timing: appears after the pause (`timeoutlen`), fades in within 120 ms, no fade with Reduce Motion, and never paints a frame if you type through the sequence.
- **Groups read like leaves.** A group is written in Title Case like an action ("Agent", "Queue") in primary text, with a chevron in the group colour role (an SF Symbol chevron on macOS, trailing `›` in the TUI), and may show a dim count of what is inside ("Agent › 7"). Leaves are plain text. Colour plus the chevron, never colour alone, so groups still read in 16 colours. Group labels never start with `+`; the which-key builder adds the chevron. The macOS menu bar's submenus use the same `›`.

## Closing things

One rule everywhere, so nothing traps you:

- **`q` closes Minga's special buffers and splits** and returns focus to the window you came from: the agent split (in Normal mode, outside the composer), the queue, the subagent peek, the review buffer, the agents drawer, the checklist, draft attachments, retained history and the observatory. This is the Emacs `special-mode` convention (`q` runs `quit-window` in help, Dired, `*Messages*` and Magit) and what Doom does for popups. In a file, `q` stays Vim's macro key.
- **`esc` closes anything transient**: prompts and confirmations cancel, pickers and menus close, overlays such as the protocol error dismiss (its Reload action stays available in the notice it leaves). In a terminal in TERM mode, `esc` goes to the shell; use `⌃\ ⌃N` first.

## Drawers

Lists open in a bottom drawer: the agents list, diagnostics, the switcher and the terminal. The review is not a drawer: it opens in a sidebar beside the file. A drawer is a real split of the window, not an overlay that hides code.

- 1 pt divider with a 5 pt hit area; height remembered per kind of buffer; double-click the divider to reset to 40%.
- The header carries the title and the drawer's key hints. There is no second hint line above the modeline.
- `esc` leaves a filter first, then closes. `q` closes, except in the switcher, where letters type into the prompt. ⌘W closes the focused drawer. Focus returns to the window you came from.
- One drawer at a time. Opening another drawer replaces the current one, and closing it returns to the drawer it replaced, the way Doom's popups behave. To see two things at once, use a split.
- When a drawer opens on its own (for example from a notification), single-letter actions are ignored for 300 ms, so a letter you were typing cannot approve something.
- Selection uses the system accent while the list is focused, the muted selection when it is not.
- Messages and Warnings are the output drawer. Each row is its own area: a severity icon, the message, and its source and time dimmed at the right, with warnings and errors tinted and marked at their leading edge and a stack trace in its own inset block ([anatomy](anatomy.md#output-row)). Its filters say what they show in words, such as `Info and up` and `All sources`, next to their keys, and `Reset filters` appears only once you have changed one. It first opens at 40% of the editor column, tall enough in a 900 pt window for six rows, or four and a stack trace; once you resize it, it reopens at that height for the rest of the session.

## Live prompts

While a prompt has focus (find file, project search, new background agent, rename, the command line), typing always edits the query. Actions are reached by moving into the list: `⌃J` / `⌃K` or the arrows to move, `↩` to run, or a click. Prompts never use chords that collide with text editing (`⌃A`, `⌃E`, `⌃H`, `⌃W`, `⌃U`, `⌃K` beyond list movement).

- **No results become next steps.** When project search finds nothing, the result list shows rows such as "Search ignored files too  `-- -u`", "Search hidden files too  `--hidden`", "Search all files  `-- -uu`". The first is preselected. Each row shows the ripgrep flag it adds, so the menu teaches the Doom/consult syntax (`query -- -uu`), which also works typed directly.
- The project search picker keeps its query editable after a scan and reruns it as you type. An empty result names the completed scan's file count, the authorized root and what coverage excluded, then tells you to keep typing. If the search tool cannot report a file count, say so instead of guessing.
- **Only widen what was skipped.** A search that included ignored files offers to include hidden files, not to repeat the same scan under another name. If both were included, the result offers to edit the search. The `grep` fallback includes both and requires `rg` for queries with options.
- **Search and Create use the open directory workspace.** A file-only session does not authorize a recursive search. Create accepts paths relative to the workspace and refuses paths that would leave it, including through a symlink.
- **No match in the switcher** says what it searched (the project's file count and root, and whether ignored files were skipped, or only the open buffers when there is no project) and offers Create with the exact path, "Search the project for it" and, when ignored files were skipped, "Search ignored files too" as rows.
- **No extensions installed** offers "Browse documented extensions" first, which opens the shipped configuration documentation in read-only Help, and "Open your config" second. Browse is a row action, not the `SPC h e l` installed-list chord.

## Hover

One surface answers "what is this?" for everything: code, diagnostics, Minga's lines, blame lines, state glyphs and modeline segments.

- **Opening:** `K` from the keyboard, or resting the pointer on something for about 400 ms. A grace area lets the pointer travel into the popover.
- **Two levels:** the first `K` shows a compact peek. `K` again focuses the hover. Use `j` / `k` and `⌃D` / `⌃U` to scroll, `Tab` / `Shift-Tab` to select a documentation link, `↩` to open it, `y` to copy, and `q` or `esc` to return. This is the Neovim `K K` model.
- **Pointer focus:** when a compact hover has more documentation, click **Focus** on macOS or click the documentation body in the terminal. On macOS the document itself stays selectable and links remain clickable.
- **Terminal wrapping:** long documentation wraps to the width of the card. Focus the hover to scroll through every continuation, including a paragraph taller than the card. `y` copies the original text without adding the on-screen line breaks. The hover closes if a resize invalidates its source view.
- **Order:** the most urgent first: the diagnostic, then the signature, then the docs, then attribution ("Minga · 4 min ago · task · change 1 of 2 · unreviewed"). The diagnostic starts with its severity word in the matching role and the checker name in secondary text when provided, above its message.
- **Calm:** fixed position with no jitter, never covers the cursor line, a maximum size and then scrolling, no animation under Reduce Motion.
- **It teaches keys:** hovering a modeline segment or a glyph shows its meaning and its key ("1 agent needs you · SPC a l"). In the terminal the modeline hint goes to the echo area when it fits. If it does not, the echo names Inspect modeline or its active shortcut when it can fit; otherwise open it from Help in the mode pill. Free pointer motion never opens an overlay over the editor.
- **One source of actions:** the footer offers "Actions `g.`", which opens the act menu, plus at most one direct Open action such as "Open agent `↩`", rather than repeating the act menu's actions. Each item is a clickable verb with its key beside it ([anatomy](anatomy.md#hover-popover)). Content arrives as BEAM-styled spans, so markdown renders identically in both frontends.

## Act menu

One menu answers "what can I do with this?" for whatever is under the cursor or the pointer: a Minga change, a diagnostic, a file row, a task row, a terminal command block, a quickfix item, a symbol, a link or a selection. It replaces the separate twist-head menu, the failed-block menu, the hover action row and the picker's old `C-o` menu.

- **Entry:** `g.` in Normal mode and special buffers, `⌃.` wherever you type (Insert, the composer, the terminal, pickers), and right-click. The precedent is Embark's `embark-act`.
- **The BEAM decides what is on offer;** frontends only draw it. Target-specific actions come first, generic ones after ("Copy file:line link", "Ask Minga about this").
- **It leads with the decision.** When the target asks a yes or no question (Minga's change, an approval, a pending shell command), the top of the menu is a decision bar split into two equal halves: `y` Keep and `n` Reject, or the decision's own words, each with its consequence underneath ("accept 4 lines" / "removes 4 lines, restores 1"). Keep is preselected; the no half never is. A target without a decision puts its single most likely action there instead (`f` Fix on a diagnostic, `↩` Open on a file). Everything else follows as a quieter list grouped by what it acts on ("This change", "This file", "Anywhere"). The yes/no grammar is Minga's signature, so the same bar appears wherever Minga asks you something.
- **The header names the target in words with its state glyph**, never with a twist. A contiguous twist is one change to the reader, even if it covers several underlying edits. Its menu shows the total number of written source lines, including lines off-screen ("○ Minga’s change · 48 lines · unreviewed"). When two or more agents are active or have pending edits in the same buffer, the twist handle menu names the owning agent's short goal label ("○ Minga · Fix auth lookup · 48 lines · unreviewed") alongside Keep, Reject, Show Diff and Open Agent. If the offer only removed text, it gives the amount removed instead of counting the surviving line at the deletion point. The filter lives in the header as a dim "› filter" and becomes an input only once you type.
- **Review consequences name what actually changes.** The count of written source lines is the Minga contribution, not a count of whole lines Reject will delete. Keep accepts that text or leaves removed text absent; Reject removes Minga's text, restores the exact retained preimage when available, or reports an overlapping edit that blocks the rejection. A Visual Act menu separately names the total selected lines, the whole pending changes contained in the selection, and the lines containing your authored bytes. Partially selected changes are not offered for Keep or Reject. Your own edits stay.
- **The edge carries the target's role colour:** minga for Minga's change, failure for a diagnostic, neutral for a file. The selection tint follows the same role.
- **The most likely action is preselected,** so `↩` does the obvious thing. Typing filters.
- **Two keys per row:** the letter that runs it inside the menu on the left, and, only when it runs the same action on the same target, the key that runs it without the menu on the right. Open agent opens the captured agent's transcript; the remembered-agent shortcut toggles a split and focuses input instead, so it is not shown. The macOS panel uses this same layout for keyboard and right-click.
- **Consequences are written out** for actions that change things ("Reject · removes 4 lines, restores 1"). Destructive actions sit last and are never preselected. They are not drawn in red, because red means failure; the consequence text carries the warning.
- **Selections and many items:** on a visual selection the actions apply to everything in it, with the count ("Keep 2 changes") for decisions and the existing Visual commands for Comment (`gc`), Format selection (`=`, reindent selected lines), and Copy (`y`). In a picker, the menu offers "Open all 12 matches" (act on all) and "Export 12 to a buffer", where Vim selection picks a subset and `g.` acts on it.
- **Pickers do not mark.** `Tab` only completes; there is no Helm-style marking mode.

On macOS the panel puts both decision cards on the same grid. Keys align to the left, headings and consequences share an inset, and direct shortcuts have their own bottom-right line. In the TUI the rounded border uses the target's role colour, with the header and "› filter" at the top and help at the bottom. The decision bar has two equal halves, each at least two rows high, with additional rows when the consequence needs to wrap. The selected half uses reverse video, and the editor behind the menu dims, its text drawn in the theme's text_muted role. Both frontends group actions under ruled section headings and fit the panel to its content. The reference boards are `ActMenu_DirectionA` and `ActMenu_Compare` on the design canvas; the strand-anchored alternative (direction B) did not fit targets beyond Minga's changes.

## Mouse

Every screen can be reached and left by mouse, and every click teaches its key. The design was done keyboard first, then each scenario got a mouse path from one of seven patterns. Watch them playing on the design canvas: `Mouse_Video_ModePill`, `Mouse_Video_Modeline_MenuBar`, `Mouse_Video_ActMenu_Chips` and `Mouse_Video_TUI`.

1. **The mode pill is the front door.** Clicking the mode pill opens the top-level which-key; every group, row and breadcrumb in it is clickable, so anything under `SPC` is two or three clicks away. This one pattern covers most leader-only screens.
2. **The macOS menu bar mirrors the `SPC` groups.** The Minga menu and its siblings list the same groups and actions as which-key, with the key sequence dimmed in each item title (a native menu cannot draw a key sequence as a shortcut). Both come from the same scope tries, so they cannot drift. The terminal and Linux have no menu bar; the mode pill is their path ([linux.md](linux.md#no-menu-bar)).
3. **Every actionable modeline segment is clickable.** Needs-you opens the agents drawer, the file name opens the switcher, `Minga's edit 1 of 2` jumps to the change, Minga opens the agent view, diagnostics open the list, git opens status. On macOS a hover shows what the segment means and its key ("1 agent needs you · SPC a l"); in the terminal the echo line says it instead when it fits. More opens the same focused inspection as `SPC h m`.
4. **Right-click opens the act menu,** the same menu as `g.` and `⌃.`, on whatever is under the pointer. There is no separate context menu.
5. **Prompts show clickable chips.** Confirmations and minibuffer prompts draw their answers as chips (`y Reject`, `n Keep it`, `esc Cancel`, `s` / `d` on quit). Prompts are transient, so showing keys there keeps principle 10.
6. **Drawer header hints are buttons,** and lists get `‹ ›` arrows for next and previous (quickfix, search matches, command blocks). Clicking outside a transient closes it.
7. **Quitting by mouse:** the window close button, ⌘Q or Minga › Quit on macOS; the `q Quit` row in which-key in the terminal; the window close button or the `q Quit` row on Linux.

**Keyboard only, by design:** composed Vim grammar is not a place you go, so it has no click: operators with motions, counts and `.` repeat, text objects (`ih`, `ah`, `ic`, `ac`), ex ranges and commands (`:'<,'>Minga keep`, `:cdo`) and macros and registers. What they do is still reachable by mouse: select, then right-click and pick the action.

**Terminal caveats.** Minga asks for free pointer motion so that editor hover and modeline explanations work without dragging. The modeline uses the echo area; editor hover uses an anchored popup. If the terminal or multiplexer does not report free motion, use `K` for editor hover. Minga does not take the terminal's modifier for native text selection.

## Mockup and storyboard metrics

Mockups and storyboards draw at the app's real default metrics, so they never promise more air than the editor has: code at about 1.3 times the font size on macOS (13 px text on 17 to 18 px lines; the app uses the font's ascent plus descent with `line_spacing` 1.0), and terminal rows at about 1.25 times. `line_spacing` stays a user preference. The storyboard factory removes this problem by construction, since its frames come from the real renderers.

## Agents

`SPC a l` opens `*minga-tasks*` ("Agents"). Rows are ordered needs-you first.

- Each row: the state glyph, the agent's goal as its title, state words ("Editing chrome_state.ex · step 2 of 3", "Waiting · rate limited, retry in 40 s"), and its age.
- The header counts each state.
- The row that needs you expands to show the request ("Create test/minga_agent/usage_limit_test.exs +86") and its actions as text: "`y` Allow once  `a` Always for this session  `t` This turn  `n` Deny  `=` Show diff  `↩` Open agent". A shell command that needs more than the sandbox's defaults shows what it needs under the request ("Network access", "Why: read the PR") and, when Minga can name its rule, "`y` Allow once  `l` Trust `gh pr` with network for this session  `a` Always for this project  `n` Deny"; the actions are the card's own, as the BEAM sends them.
- `=` (or Show diff) opens the request as `*minga-approval*` (board `Batch2_minga_approval_diff`): "◉ Needs you · " and the goal, the operation on the exact path with its exact size ("wants to create test/minga_agent/usage_limit_test.exs +21"), the scope ("new file · 21 lines"), then every changed line of the preview with its file line number, scrollable with `j`/`k` and `]h`/`[h`. The question names the operation and the exact path ("Create test/minga_agent/usage_limit_test.exs?") and stays pinned in the needs-you colour while you read. `y`, `a`, `t`, `n` and their pointer targets answer that exact request once; reading, scrolling or selecting answers nothing, and `esc` or `q` returns to the list.
- An agent whose edit waits for you to save the file it edits (ADR-0012, decision 4) needs you too, and says why: "Needs you · Waiting for you to save lib/ledger.ex". It asks nothing to answer, so its actions are "`↩` Open agent  `x` Stop". It continues on its own when the file saves (auto-save or `:w`), and Stop drops the waiting edit at once.
- Every other row shows its one relevant action: `r` Retry on waiting and failed rows, `r` Continue on stopped rows, `o` Output, `i` Inspect, `↩` Review on done rows. After needs-you, rows follow the state order: working, waiting, stopped, failed, done.
- An agent that fans out shows its subagents beneath it as a tree (`├─`, `└─`), each with its state. When an agent or subagent runs on a connected remote host, its metadata appends a quiet muted host suffix ("· on basement" on the agent row, "· basement" on a subagent row); local-only agents show no host tag.
- The shell jobs and services an agent runs show beneath it in the same tree, after its subagents, while they run. A job is titled by its command's first line and says "Job · job-3"; a service is titled by its name and says whether it is ready ("Service · starting · job-4", "Service · ready · job-4", "Service · not ready · job-4"). Each offers `x` Stop, which stops that job at once (TERM to its process group, KILL a second later) and leaves the agent working. Jobs are rows, not agents, so the header counts leave them out.
- Filter: `/` or the Filter control opens the same minibuffer prompt. Enter applies the query to goals, files and state words, keeping a matching subagent beneath its parent. The header counts still describe all agents. Escape or Clear filter restores the full tree; an empty result explains this action.
- Empty state: "No one's at the table yet." with one primary next action, preselected: `c` New background agent; a second step where the board shows one, `SPC a S h` Resume an earlier agent. `q` or `esc` returns focus to the window you came from.
- New background agent: `c` in the drawer (or `SPC a t`) opens a "New background agent ›" minibuffer prompt (`n` is Deny on a needs-you row). The goal you type becomes the agent's title; the selection is attached as context, `@` adds more, `↩` starts it, `esc` cancels. The goal comes first and holds the only caret; under it, each attached snapshot is an `@file kind "preview"` chip (or "No context attached"), then the controls `@ Add context`, `Start`, `Cancel`. While the goal has the keyboard the modeline reads `INSERT` and `New background agent`, not the covered file, and the Agents drawer keeps its selected row without its keys.

## Review

Two ways to review, for two situations.

**In the file**, while you are working. The twist marks each change. `]h` moves between changes, `vah` selects one, `SPC a y` keeps and `SPC a d` rejects at the cursor or across a selection, `.` repeats, and `:'<,'>Minga keep` works on ranges. The modeline shows "Minga's edit 1 of 2" while the cursor is inside a change. Clicking the twist head, `g.`, or a right-click opens the act menu: Keep, Reject, Show Diff, Open Agent. If an unreviewed change still has an error, keeping it asks for confirmation.

**In `*minga-review*`**, when Minga is done and you want to go through everything. `SPC a r` opens it in a sidebar beside the file, the same place whether or not there is anything to review, so it never moves when work arrives or the last change is decided:

- The task with its state and summary ("Done 3 min ago · 3 files · +40 −12"). When multiple agents have reviewable changes, the `*minga-review*` header names the reviewed task's short goal (`*minga-review* · Fix auth lookup · SPC a r`); single-agent reviews keep the quiet `*minga-review*` header.
- "Unreviewed" and "Kept" sections as a tree of files and changes, each change described in words ("@@ 231 replaced 1 line with 3").
- Keys in the header: `y` keep, `n` reject, `=` diff, `Y` keep all, `]h` next, `↩` go to, `q` close.
- In the terminal, the Review keys live in the bottom border. When all offered key and label pairs cannot fit there, `? More` (or `?…` in a compact split) opens a temporary list of clickable hints inside the Review pane. When the list needs more than one page, press `>` or click **Next** (shown as `>` at very narrow widths) to cycle through the pages. Press `esc` or `?` to dismiss the list without moving the selected change.
- `:Minga review` also fills the quickfix list with unreviewed changes, so `]q` and `:cdo` work.
- On macOS, the pane header names `*minga-review*`, the title says `chrome_state.ex review · lib/minga_editor/session`, and the modeline names the selected source file and change position. The source facts disappear when no change is selected.

## Conversation and composer

`SPC a v` opens the agent view as a split buffer beside the file in front, and `SPC a v` again or `q` in Normal mode outside the composer closes it. `SPC a n` starts a new agent that fills the window even with a file in front: your splits are hidden, not closed, and show again when focus leaves the agent view or it closes. With no file in front, `SPC a v` does the same as `SPC a n`. With no file in front, such as on the project home, the agent view takes that window's place and fills it rather than leaving an empty pane beside it, and closing it brings the home back. A file opened from an agent view that fills the window opens in a new pane on its left, so the agent view stays beside it, the way the agent panel stays open in Zed and VS Code when you open a file from it. Each message you send and each reply Minga gives sits in its own box, so you can see where every question and answer starts and ends. A box is a soft fill in its speaker's role colour with a coloured leading edge, not an outline ("You" in the you role, "Minga" in the minga role, see [themes](themes.md)); its speaker label sits on its first row. A reply is one box from its first words to its last tool step. There is more space between exchanges (your message and the reply to it) than between the boxes within one. In the TUI the box is a one-column edge filled in the speaker's colour down every row of the turn, with two blank rows between exchanges and one within an exchange.

Tool steps are one row each with a state glyph and the BEAM's sentence ("Read native.ex and found where 429s are classified", "Test run failed · 1 failure"); a finished step ends with how long it took, and a step whose full output was kept ends with an icon that reads it. A running step's mark turns. A step that fails arrives with its output open; you can fold it again. A run of two or more finished reads and searches in a row shows as one step that counts them ("Read 3 files and searched for 2 patterns"); opening it lists each call's own sentence. A step that failed, is still running, is pinned, or links a file stays on its own row. Live thinking shows "Thinking…" over its last few lines as they arrive, and folds to one "Thought" row when the answer starts; clicking it, or its key, opens it again.

When the conversation shares the window with another pane, it sits in the same `32 pt` split header bar a file pane uses (see [anatomy](anatomy.md#window-labels)): on macOS, its state mark (or `cpu` when idle), `Session` prefix and the conversation's goal (`Minga` and the goal in the TUI). A conversation that fills the window has no header. Its controls (one model pill, and a menu of the rest: tasks, queue, history, keys and close) sit at the foot of the composer. The pill reads the model's short name and its thinking level, "Sonnet 5 · Low"; hovering it names the provider, the full model name, the thinking level and the context used, and the terminal shows the provider beside it where the header is wide enough. Clicking it (or `SPC a S m`) lists the models grouped under their providers, each naming the level it would use; a model with more than one level opens its levels, and choosing one sets the model and the level together. A model with one level switches at once. The level you choose is remembered for that model, so switching back to it starts there. The same list, with its levels, serves `/model`. The pill works while Minga works; a change made during a turn waits for the next model request, so the pill keeps naming what is in use and a line under it names what comes next ("Next request: thinking high", or the new model and its thinking level), which disappears once the change applies. The modeline reports Minga's state.

An approval card shows the change as a diff with its added and removed lines shaded across the card, a command or target as plain lines, and its controls in the BEAM's order: `Allow once` first, as the primary action, and `Deny` set apart after the ways to allow.

An underlined filename beside a completed edit opens that exact local project file in the editor. From transcript Normal mode, `gf` offers the same verified steps, with directories and step context to distinguish repeated filenames. `SPC a v` returns to the conversation and its draft. A filename link is not a line-number link, and an assistant's Markdown local URL is not an editor action. The TUI sends the same in-app action as macOS rather than handing a local URL to the terminal.

The composer is a real buffer. It starts in Insert; `↩` or ⌘↩ sends from Insert and Normal, and queues the next message while Minga works; a second `↩` on the emptied composer sends the first queued message now, and the hint reads "↩ send queued now" while that is what it does. `⌃↩` (or `⌃X ⌃S` from any terminal) sends the draft now in one step; `⌥↩` is a newline in Insert; ⌘. stops. Sent now means Minga reads the message after its current step, inside the reply it is giving. `:chat_enter_sends false` makes `↩` a newline in Insert, `⌥↩` the queue key and Normal-mode `↩` send now. Its key hints appear only while it has focus. Send and stop are icon buttons inside the composer, an up arrow and a square, each with a tooltip that names its key; while Minga works, send queues the draft. The composer grows with a multi-line draft to about ten lines, then scrolls inside itself.

A message sent now appears inside Minga's reply where Minga read it, under a small "You ↑ sent now" line, not as a new turn of yours.

Completion in the composer is quick to read. `/` at the start of the draft lists the commands grouped by purpose under a heading each (Conversation, Agent, Project, Account, then an extension's commands), each with one line saying what it does: no slash before the name, no usage syntax and no icon column. `/help` keeps each command's usage. `/thinking` and a space lists the levels the current model supports under a heading naming the model, with the one in use tagged `current`. `@` lists files and folders with the filename first and its folder after it. In every list the letters typed so far are highlighted in each name. While a list is open, the composer's border names its keys instead of its own: `↑↓` move, `⇥` select (the row goes into the draft and nothing runs), `↩` with the word for what it does on that list (`attach` a file, `set` a thinking level, `switch` model; on a command it only fills the command in, so it has no hint there), and `esc` close. An unknown command reports `Unknown command: /name` and suggests nothing, because a guess is noise. The board is `Chrome_Chat_Complete`.

An image goes into the draft as a numbered marker, `󰋩 [Image 1]`, where it was pasted. In the terminal, dropping image files on the window pastes their paths, and a paste whose every path names an image file (plain, quoted, backslash-escaped, `~/` or `file://`) becomes one marker per file, followed by a space when the next character isn't one; a paste with any other path stays text. The file is copied when it is attached, so moving or editing the original later changes nothing. Numbers count up in each draft and are never reused until it is sent or cleared, so removing Image 1 leaves Image 2 as it was. A marker is one character: `h`, `l`, `x`, `d`, `c`, `y` and Visual take it whole, undo brings it back with its image, a paste of several images is one undo step, and a put never adds an image the message already holds ("Image 2 is already in this message"). History and the system clipboard get the label, never the marker. On send, the model gets the text with each image right after its label, and the transcript shows the labels. Refusals are notices: "Not attached: shot.png is 7.2 MB, the limit is 5 MB", "Not attached: notes.bmp isn't a PNG, JPEG, GIF or WebP image", and at send "Not sent: this model doesn't accept images (1 attached) · SPC a m to change model", which leaves the draft as it was. `*Messages*` records every attempt by full path, as an Info line ("Attached /path/a.png as Image 1 · PNG · 412 KB") or a Warning. On macOS, dragging image files or the floating screenshot thumbnail onto the conversation attaches them. While you drag, only the conversation is outlined and a caption at the composer's top edge says what will happen ("Drop to attach shot.png", "Drop to attach 2 images", "Attach 2 · skip 1"); over the composer a caret follows the pointer and snaps to character boundaries and marker edges, and over the transcript a static caret marks the composer's cursor, where the images land. Files that can't be attached turn the outline to the error colour ("Can't attach notes.txt · PNG, JPEG, GIF or WebP only") and releasing does nothing; a refusal found after release, such as an image over 5 MB, flashes the outline once. A drop keeps focus and the composer's mode, writes one `*Messages*` line per file, attached, refused or skipped, and a file dropped on an editor pane still opens there. With the mouse, clicking a marker's × removes it (undo brings it back), clicking elsewhere on it opens the stored copy in the default image app, right-clicking gives the Act menu with Open image and Remove image, and dragging it moves it within the composer. The terminal has no hover, so a click on a marker opens it there. Opening only happens when the editor core runs on the same machine as the screen; otherwise it says why. The board is `Composer_Image`.

`*minga-queue*` sits between the transcript and the composer, aligned with their `16 pt` horizontal pane rail without a heavy outer box. While unfocused with pending entries and no removals, macOS collapses the queue into a single dashed capsule outbox strip (with a stepped peek edge underneath when multiple drafts wait) that expands into focus on click, and shows a quiet `"Queued"` status header only when focused, empty, or holding removed entries. Each expanded row is a rounded dashed card showing the message with its attachments: its first four lines as typed, line breaks and indentation kept, then "N more lines" when it is longer, and its attachments by name. On macOS each row has `24 pt` controls with tooltips and hover feedback: `↑` (or a `24 pt` `↑ Send` capsule on the focused selection) when a turn is active, plus borderless `24x24 pt` edit (pencil) and remove (×) buttons. `s` sends the selected message now, `dd` removes it, `p` or `P` puts it back after or before another row in the same queue, and `↩` moves it into the local composer for editing. In a remote conversation, `↩` opens a separate editor and keeps the message queued. `q` returns focus to the composer or transcript. The list scrolls within its block rather than pushing the composer off screen.

The selected message promotes from a dashed border to a `1 pt` solid `focus` border over a soft ~10% tint on macOS (`›` at the start of the row in the terminal) rather than an inverted solid fill, keeping text, chips, and action icons readable in both light and dark themes. In the terminal a row shows its first line until it is selected; the selected message then shows its lines, "N more lines" and its attachments by name. The expanded header teaches `s` send now (for a message waiting for the turn to end while Minga works), `dd` remove, `↩` edit and `q` close for the selected message, each a quiet clickable inline hint, and adds `p` put back after and `P` put back before only when the newest removal can go back beside it. With nothing removed, or when the removal belongs to the other queue, no put-back key is shown. With nothing waiting but a removal kept, the header reads "Nothing queued" and offers `p` put back; the key and a click on it put the newest removal back into its empty queue.

While the queue has focus, both frontends keep its name near the start of the modeline, after the mode and any needs-you segment, even if the normal filename segment is hidden or on the right. If the conversation disconnects, the queue releases keyboard focus and hides. Reconnecting shows pending messages without focusing them.

The queue labels removals "Removed, not sent." They can go back into the queue, but Minga keeps only the newest eight, subject to a combined size limit. On the ninth removal, or when that size limit removes earlier entries, Minga says which count is gone for good. Removed entries live only in memory and do not survive closing Minga.

If a removed message's original queue is empty, `p` and `P` can put it back while another queue is selected. If a new message arrives in the destination or the selected message changes before the action runs, Minga leaves the removed message alone.

Minga's replies are markdown, but the frontends never parse it. The BEAM sends styled spans (headings, emphasis, code, links) as part of the semantic model, and each frontend draws them: native text on macOS, Lip Gloss in the TUI. Glamour is not used, because parsing markdown in Go would duplicate meaning on the frontend.

## Questions

When Minga asks you something, the question is a card in the conversation pane, between the transcript and the composer. It never floats over the file. The boards are `Batch9_minga_question*`.

- **Everything is shown.** The whole question wraps, and each option is its own row: its number (`1` to `9`) in a fixed key column, its label, and its full description wrapped under the label. Nothing is cut to one line at any width. A long label wraps with a hanging indent at the label's edge; the number and the checkbox sit on its first line.
- **One bold level.** Option labels are bold, because they are what you scan and pick. The question is regular weight in the primary text colour (on macOS one step larger than the options); "Minga asks" in the needs-you colour is the only accent, and the step strip is not bold.
- **When the card does not fit,** the transcript yields first, down to no rows, then the card scrolls inside its border and the composer stays. The header and step strip stay pinned on top and the key hints and Submit pinned below; the question and options scroll between them, the highlighted option is always fully in view, and a fade at each edge with a scroll bar (in the TUI a thumb in the right border, `↑` and "↓ N more") shows there is more.
- **A recommended answer is a flag, not words in the label.** Minga may mark one option of a single-choice question as recommended; it always moves to the top, so `1` is the suggestion, and it is highlighted when the card opens, so `↩` or `1` takes it, but nothing is chosen or sent for you. In a multi-select question several options may be recommended; they move to the top and start ticked, and Send reads "Send recommended" whenever the ticks equal the recommended set, including after you change them and change them back, and otherwise names the count ("Send 3"). Nothing is sent until you press it. On macOS the label is followed by a "Recommended" pill: small regular-weight text in the secondary colour on a faint neutral fill with a hairline from the quiet border role, rounded, on the label's baseline without raising the row. In the TUI it is a dim "recommended", because a tinted chip can vanish in 16 colours. Never the accent, needs-you or mode-pill colours. The tag is glued to the label's last word, so a wrap never leaves it alone on a line, and the description carries Minga's reason. `Batch9_minga_question_recommended*` records the choice between the pill and plain text.
- **A typed answer grows up to six lines,** then the field scrolls inside itself with the caret's line in view.
- **Multi-select** draws a checkbox between the number and the label. The number or `space` ticks, and Send names how many are ticked.
- **A typed answer is always there.** The last row is a field, numbered after the options, reached with its number, `i`, `j` / `k` or a click. In a single-choice question it replaces the chosen option; in a multi-select question it is sent with the ticks.
- **Several questions are one card.** A step strip names each question by its short header, `✓` answered and `○` not yet, and the header shows the position ("3 of 4"). `Tab` and `⇧Tab` move between questions, and a click on a step goes there. One Submit sends every answer and counts them ("Submit · 1 of 4 answered"); a question left unanswered is sent as not answered.
- **Focus.** The card takes keys whenever the conversation has focus and the composer does not, as the approval keys do. It never takes focus from the composer while you type; `esc esc` from Insert lands on it. Single-key answers are ignored for 300 ms after the card appears.
- **Every action has its key and its click.** The footer shows `1–3` choose, `j k` move, `i` type, `n` Don't answer (Minga is told you declined and carries on) and `esc` later (focus goes to the composer and the question still needs you), and each hint is a click. With one single-choice question, choosing sends. See [keys](keys.md#question-card).
- **The composer queues while a question waits.** A message you send from the composer while the card waits does not reach Minga yet: it is queued until the question is answered or declined, and the composer says so ("Queued until you answer Minga's question"). Answering or declining sends the answer first, then the queued message.
- **It escalates like an approval.** While the card waits, the modeline shows needs-you, the agents drawer lists the agent first, and `↩` on its row opens the agent view with the card focused.

## Switcher

`SPC ,` (or `SPC b b`) opens a drawer with a prompt at the top: "Find file ›". You type into the prompt, so actions are rows you move to, or the few established picker keys (see [keys](keys.md#file-switcher)).

The switcher occupies the drawer slot above the modeline: on macOS it is outside the editor grid, and in the terminal it floats over dimmed code. It has no separate preview. Escape restores the covered drawer without discarding its selection or reading position. The ordinary project file picker (`SPC SPC`) still opens as a popup with preview.

Sections:

- **Pinned**: up to four files, numbered for `SPC 1` to `SPC 4` and ⌘1 to ⌘4. `⌃T` in the switcher or Find file pins the highlighted file, or unpins it; in the switcher the act menu (`⌃.` or right-click a row) has the same Pin row. Pins belong to the project and come back after a restart. A number with no pin says so in the echo area instead of doing nothing, and a pinned file that was deleted stays listed, marked gone.
- **Changed**: your unsaved files with a dot in the you role; Minga's changes grouped under their task, with its state. Because this section mixes your edits and Minga's, each row carries a thin authorship strand at its left edge (you role or minga role); see [marks](marks.md#the-twist).
- **Recent**: by last visit.
- **Terminals**: each with its cwd and last state.

Files never need closing; only unsaved or unreviewed work is called out. Back and forward are Vim's jump list, `⌃O` and `⌃I` (⌘[ and ⌘] on macOS, or a trackpad swipe).

## Opening a directory

`minga .` means "I want to work on this project".

- **The directory becomes the project root.** From a subdirectory (`minga lib/minga_agent`) the root is the nearest project marker above it (`.git`, `mix.exs` and the other markers), and the switcher opens filtered to that subdirectory; backspace widens it to the whole project. A directory with no markers still opens, with itself as the root.
- **If you worked here before, Minga picks up where you left off.** Files, splits, cursors and scroll come back, and the echo area says "Restored 3 files from last time". `SPC q n` starts fresh instead: it closes the restored files and opens the project home, and never discards unsaved edits or Minga's unreviewed changes. `SPC p h` opens the project home in this window and leaves the restored files open. The echo area names both keys after its message.
- **The first time, the project home opens.** `*home*` is a quiet resting view, not a splash screen and not a special buffer, so `q` does nothing there. It shows the project name and path, the branch and change count, "Recent in this project" numbered `1` to `9`, this project's Minga agents with their state glyphs, and the next actions as an action list. Opening a file replaces it; `SPC p h` brings it back from anywhere.
- **Minga's tasks are not part of the window session.** They keep running across windows and restarts, and show on the home buffer and in the modeline. The session restores only what the window held: open files, cursors, scroll and the active buffer.
- **`minga` with no arguments** behaves like `minga .` inside a project. Outside any project, the home lists recent projects, numbered.
- **macOS routes** (dragging a folder onto the Dock icon, File › Open Folder) take the same path. The TUI and macOS draw the same picture.

A conversation can start without a working folder. If a tool needs files, its stopped step explains why and offers **New agent in folder…** in that row. There is no warning banner. Folder choice confirms the effective root and opens a separate agent view with only the original request as an unsent draft. The first agent keeps its history and its original access.

## Empty states and notices with actions

Every empty state, and every notice that offers actions, has the same anatomy so a call to action never reads like a description:

1. **What happened:** a title line in primary text weight, with the state glyph if there is one.
2. **Why, or what it means:** one muted line.
3. **What you can do:** after a clear gap, an action list. One row per action, a fixed-width key column in the accent colour and the label in normal text ("`l`   Show log"). The first, most likely action is preselected with a selection bar: `↩` runs it, `j` and `k` move, every row can be clicked. On macOS rows behave like native list rows with a hover highlight; in the TUI the selected row's key is a reverse-video chip on a full-width selection bar.

The block is left-aligned inside its panel. Close controls are not repeated in the body: `q close` lives in the drawer header and the bottom border.

The clean Git Status sidebar selects Show log (`L`) and Blame line (`B`) only when their registered commands are applicable to the source. When neither is available, it names the limitation and offers Edit config (`e`). A clean tree with commits to synchronize retains the remote steps, with the waiting direction selected first. Close returns to the source; it never synchronizes.

## Blame

The grouped column is deferred to [GitExtended #4](https://github.com/getminga/minga-git-extended/issues/4). GitExtended currently uses `SPC g B` to show a notice for the current line. The planned view adds a narrow column on the left of the code, not a new buffer.

- **One continuous column** with its own surface tint, from the first visible line to the last.
- **Grouped by commit.** Consecutive lines from the same commit form a group; the author and relative age show on the group's first line only, with a hairline above each group. Every line belongs to a commit, blank lines included.
- **Minga as an author.** Lines Minga wrote form their own group in the minga role, labelled "Minga" with its age; `K` shows the task and review state, and `↩` opens that task's conversation. Uncommitted lines of yours read "You · now" in the you role.
- `SPC g B` again or `q` closes the column.

## Diagnostics

See [marks](marks.md#diagnostics) for underlines and signs.

- Only the cursor line shows its message, as quiet italic text after the code.
- Hover the underline or press `K` for a popover: severity, message, source, and "Fix", "Ask Minga to Fix", "Copy".
- `]e` and `[e` move between diagnostics (Doom's next-error); `g.` opens the act menu, which includes code actions; `SPC c x` or a click on the modeline's diagnostic count opens the current file's Diagnostics drawer. Enter or a click on a row visits its exact location. Close with `q`, `esc`, or a click back in the editor.
- The modeline shows counts only when there is something to report.
- **Empty answers stay in the echo area.** When there are no code actions or no references, the echo area says so and names the next step ("No code actions at 3:7 · SPC a ? ask Minga", "No references to parse · SPC c d go to definition"; without a language server, "No references to parse (no server) · SPC s p search the project", which carries the word). When you open Diagnostics explicitly, an empty drawer explains what it knows and offers actions you can select with the keyboard or mouse.

An empty Diagnostics drawer only says "No problems reported." after the current file's attached checker or checkers have actually published an empty report. Name the checker and file in the explanation. A file with no server or no report says it is not checked, including while a checker starts or fails. The selected first remedy is Install a language server when no server applies, or Restart language server when a server applies; both offer Show what ran. Use `j/k` or arrows to move, Return or a row click to activate it, `r` to restart only when offered, and the usual drawer close controls.
- If a change Minga is making produces an error, Minga fixes it as part of its work and says so in a tool step.

## Subagent peek

When a task fans out into subagents, each subagent can be inspected without leaving the parent agent view. Each `task` call draws one Started line in the parent transcript ("Started 4 subagents"). `SPC a i`, or `↩` on that line, opens the first subagent the call started as a split on the right; in the agents drawer, `i` on a subagent's row opens the same split and `↩` opens the subagent's own full agent view:

- **Header**: breadcrumb (parent task › subagent), its state and time ("Done · worked 3m"), and a sibling strip of glyphs ("◐ ◐ ● ◐  3 of 4"). The visible `]]` Next and `[[` Prev hints explain how to step through siblings in place; each glyph is clickable. `q` Close returns to the parent conversation.
- **Brief**: what the parent asked, folded by default. Its header teaches `za` and can be clicked to fold or unfold it.
- **So far**: live activity as sentences with state glyphs.
- **Result**: its final answer, which the parent also receives, once its request ends.
- **Composer**: a distinct "Message this subagent" action teaches `i` and opens the exact child's draft. Return sends only from inside the child composer; Escape returns to inspection without losing the draft.

The parent transcript reports progress as tool-step lines ("1 of 4 reports in"). There is no permanent third column of siblings; the full list is the agents drawer's tree, one key away.

## Remote hosts

`SPC a h` opens `*minga-hosts*` as a bottom drawer. Connected, healthy, or offline hosts never add a permanent pill to the resting modeline; only an API-incompatible host (`:upgrade_required`) or a host that drops mid-task takes the persistent problem slot in the modeline ("◆ dev-gpu: upgrade required"), and clicking that segment opens `*minga-hosts*` on that host. Optional version drift fires one dismissible `NotificationCenter` notice per version pair and appears as muted text inside `*minga-hosts*`. The boards are `Batch10_minga_hosts`, `Batch10_minga_hosts_empty`, and `Batch10_minga_hosts_tasks`.

- **Order:** Hosts needing attention (`upgrade required`) first, then `working`, `online`, `draining` / `reconnecting` / `upgrading`, then `offline`.
- **States reuse existing tokens:** `done` dot for Online, `working` orbit (`◐`) in `minga` for Working, `waiting` hollow dot (`○`) for Draining, `working` orbit in `waiting` for Reconnecting or Upgrading (static under Reduce Motion), muted hollow dot (`○`) for Offline, and `failure` mark (`◆`) for Upgrade required. `needs_you` stays reserved for "Minga needs you".
- **Row actions:** `u` Upgrade (stages side-by-side release, drains active work, restarts), `m` Messages (opens read-only `[host] *Messages*` and tails live entries), `d` Disconnect (confirms `y/n` in the minibuffer when tasks are running and states that remote tasks keep running), `c` Connect (on offline hosts), `x` Stop daemon (always confirms `y/n`), and `s` Setup host… (opens a `"Setup remote host ›"` minibuffer prompt). `g.` or right-click opens the standard act menu with the same actions and written consequences.
- **Empty state:** "No remote hosts configured.", one muted explanation line, and a preselected action list starting with `s` Setup a remote host… and `h` Read remote setup guide. `q` or `esc` closes the drawer and returns focus.

## Notifications and background

Only needs-you escalates, and nothing steals focus.

- In the app: the needs-you segment in the modeline.
- macOS in the background: when an agent starts needing you, Minga updates the Dock badge, requests one informational bounce, and posts a notification if macOS permits it. The notification says "Minga needs you" and "An agent is waiting for your answer." It includes no project, agent, tool, or path details.
- Clicking the macOS notification brings Minga forward and opens Agents on the associated agent if Minga still tracks it. If Minga no longer knows the alert, it opens Agents without targeting an agent. Approve and Deny are available only inside Minga.
- Linux in the background: the same notification with no buttons, and the window title leads with "Minga needs you · " in place of the Dock badge. See [linux.md](linux.md#minga-needs-you-in-the-background).
- Terminal: see [tui.md](tui.md#terminal-capabilities) for notifications from inside the terminal, the tab title and the tab progress bar.
- When you answer a request, Minga withdraws its desktop notification. Other in-app views show "Already answered in Minga". Task completion does not post a desktop notification.

## Errors and notices

The board is `Batch3_errors_notice`; `Batch3_errors_lsp_failed` and `Batch3_errors_config_error` show the card for two common failures.

- **A failure becomes a card; everything else stays a quiet notice.** A card is for a failure: something you asked for did not happen (a save, a config reload) or something you rely on stopped working (a language server, the config, a remote host). Confirmations ("Saved chrome_state.ex"), empty answers ("No references to parse") and refusals of the key you just pressed stay in the echo line with their two-second timeout, because you are looking at the result and nothing is broken. Two kinds of failure keep their own surface instead of a card: a failed run keeps its modeline segment and drawer ([runs.md](runs.md)), and an agent's error stays in its conversation.
- **Every error names its next step.** The card says what happened and what you can do, and its actions are buttons that show their keys, for example "elixir-ls failed" with Restart `SPC c l r`, Details `SPC c l i` and Manage tools `SPC c l I`. The last action on every card is Messages `SPC b m`.
- **Where it sits.** On macOS the card sits at the bottom right of the window, above the modeline, or above a bottom drawer when one is open. In the TUI it is a rounded box in the failed colour, right-aligned on the rows directly above the modeline. Nothing in the text area moves to make room for it.
- **It stays until you deal with it.** An error card has no timer. It leaves when you dismiss it or when the problem is fixed: a language server that runs again or a config that loads retires its own card, and the echo line says so ("elixir-ls is running again").
- **It never takes focus or keys.** A card appears without moving keyboard focus, the caret or the mode, so you keep typing. Its actions are leader keys and clicks, never bare keys, because bare letters stay Vim in a file. An error never posts a desktop notification; only needs-you escalates outside the window.
- **Dismissing.** `esc` in Normal mode dismisses the newest card, the same way it dismisses other transient surfaces. Clicking ✕ on macOS or `x` in the TUI dismisses that card.
- **Messages has the record.** Every card is also one error entry in `*Messages*`. Clicking the card, clicking its Messages action or pressing `SPC b m` opens Messages the way `SPC b m` does, on that error's row, and the card closes because it has done its job. A problem that lasts keeps its modeline segment. Messages never opens on its own for an error, not even for a config reload that fails while you work: that failure is a card ("Config reload failed", or "Config only partly applied" when some settings loaded) like any other, and you open Messages from it.
- **Repeats update, stacks fold.** The same failure again updates its card in place: the new text, a repeat count (×3) and the time "now". Cards stack with the newest nearest the modeline. macOS shows up to three; the TUI shows the newest one. The rest fold into "+N more · `SPC b m`" above the stack on macOS and in the card's bottom border in the TUI, and come back into view as newer cards are dismissed.
- **Problems that last stay in the modeline.** A failed language server or a config that did not load shows a persistent segment until it is fixed. It takes precedence during truncation and is always available in Inspect modeline when the row is too small.
- **Crash notices name what restarted.** After a supervised restart the frontend reconnects with your work still on screen, then says what restarted: "Minga's session restarted after a crash; your files and tasks are intact.", or the editor core. The BEAM reports which supervised part restarted.

## Quitting

`SPC q q` or ⌘Q quits at once when nothing is at stake. Otherwise a minibuffer prompt lists what is at stake ("2 unsaved files · Minga is editing chrome_state.ex") and offers `s` save all and quit, `d` discard and quit, `esc` cancel: explicit keys, no y/n ambiguity. Quitting never discards Minga's unreviewed changes: `d` drops only your unsaved edits, and Minga's work waits for review next time. The one exception is `:q!` (and `:qa!`), which gives Minga's unreviewed changes up as Vim's force quit gives up edits; when `:q!` asks because other files are unsaved or Minga is working, its prompt says the task's changes are discarded, and it neither counts nor saves the file you gave up. The farewell is one line, "Ciao.", shown in the modeline as the macOS window fades and printed after the TUI restores the terminal so it stays in scrollback.

## Colour roles

`agent.assistant_label` uses the `minga` role (not green), `agent.status_thinking` uses the working `minga` role (not yellow), and Catppuccin Latte's `needs_you`, `warning`, `waiting`, and `done` colours meet contrast thresholds against `surface`. See [themes.md](themes.md) for exact slot assignments across all three built-in themes.
