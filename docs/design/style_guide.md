# Design style guide

How Minga sizes text, spaces elements, groups containers, and scales interactive controls across every new feature or branded surface. Where [`anatomy.md`](anatomy.md) records the per-surface token tables and [`principles.md`](principles.md) states product rules, this guide defines the visual system to apply whenever you design or polish a screen so Minga feels like one cohesive application.

## 1. Typography and reading hierarchy

Chrome typography draws from the shared step scale in `ChromeTokens.swift` on macOS and collapses to bold, normal, and faint weight roles in the TUI. Hierarchy comes from clear step separation, weight, and colour role contrast rather than arbitrary intermediate sizes or oversized widgets.

- **Reserve `title` (`14 pt`) for primary reading prose.** Use `title` with generous `21 pt` line height for multi-sentence agent messages, explanations, composer writing input, and reading-first cards so longer copy scans comfortably.
- **Use `emphasis` (`13 pt`, ~19 pt leading) for primary interactive rows and spacious cards.** Menu items, action rows, queue items, dialog summaries, and active headers live at `emphasis` when scanning a rich grid or drawer; reserve `body` (`12 pt`) for compact dense lists such as file trees and sidebar pickers.
- **Use `body` (`12 pt`) for secondary controls and chrome.** Button labels, status badges, counters, attachment names, model pickers, and modeline items belong at `body` so chrome stays lighter than the prose above it.
- **Target `small` (`11 pt`) as the floor for new readable chrome labels.** Section headings (tracked uppercase at `11 pt` semibold), composer key hints, timestamps, footers, and quiet inline hints sit at `small`. Avoid shrinking legible text to `10 pt`; reserve `caption` (`10 pt`) for tiny micro-badges or geometric indicators where a single digit or mark needs tight framing.
- **Pair monospace cleanly.** Put key bindings, ordinals, coordinates, and code snippets in monospaced type one step tighter (`11 pt` monospaced small or `body` `12 pt`) inside or beside `13 pt` proportional labels so aligned key columns never bloat a row.

## 2. Spacing rhythm and alignment

Every point gap expresses a relationship between elements (`Spacing` in `ChromeTokens.swift`, mapped to terminal cells by `floor(points / 8)` horizontally and `floor(points / 18)` vertically). Related things sit closer together than separate groups.

- **Couple tightly at `xs` (`4 pt`) and `sm` (`6 pt`).** Pair a key with its hint word at `xs` (`4 pt`), an icon with its label at `sm` (`6 pt`), and stacked sibling cards within one group at `sm` (`6 pt`). Never stretch `8 pt` or `12 pt` between a glyph and the label it names.
- **Cushion cards and writing areas generously (`lg` `12 pt`, `14 pt` component padding).** Standard card and header padding sits at `lg` (`12 pt`), and writing-heavy conversation turns and input capsules step slightly roomier (`14 pt` padding via surface metrics) so wrapped text stays cleanly off borders and control bars.
- **Lock onto the `xl` (`16 pt`) horizontal pane rail.** Align the left and right edges of pane chrome (modeline edge inset, docked tray internal padding, transcript turns, queue cards, outbox strips, and composers) onto one shared `16 pt` vertical rail inside a pane. When every stacked element shares that leading and trailing edge, splitting a workspace never looks fragmented.
- **Separate independent groups at `xl` (`16 pt`) to `section` (`32 pt`).** Use `xl` (`16 pt`) between inline hint groups, `panel` (`24 pt`) between multi-column grid sections (reinforced by a quiet hairline vertical divider), and `28–32 pt` between distinct conversation exchanges while keeping turns within one exchange tighter (`8–12 pt`).

## 3. Surface hierarchy and container grammar

Visual weight tells the user whether something is workspace framing, committed history, an unsent draft, or a temporary overlay before they read a single word. Colours below refer to token roles from [`themes.md`](themes.md) and [`design_tokens.toml`](https://github.com/getminga/minga/blob/main/docs/design_tokens.toml).

- **Conversation turns separate asymmetrically without repeated labels.** User prompts sit in calm neutral raised cards (`surface_raised` tinted fill with a hairline neutral `border`, no `you` blue left edge, and no visual `You` header), reserving `focus` blue exclusively for active keyboard focus. Minga replies sit directly on the canvas with no outer box, no purple fill or edge bar, and no visual `Minga` header, while VoiceOver keeps explicit speaker labels. Answer prose softens to 85% opacity at `13.5 pt` (`21.5 pt` line height) so bold anchors and headings pop at 100%, and lists use a `16 pt` hanging indent with muted markers (35%).
- **Unsent drafts use dashed borders so they never read as sent history.** Pending queue drafts, queued strips, and unsubmitted containers sit on `surface` inside a `1 pt` dashed border (`border` at ~55% opacity) with `clock` semantics. When a pending collection is unfocused and nothing requires immediate triage, collapse it into one dashed capsule strip with a `5 pt` bottom-rounded stepped peek edge underneath whenever multiple drafts wait, and expand on click. Only the actively focused or selected item in an expanded list promotes to a `1 pt` solid `focus` border on a soft ~10% `focus` tint.
- **Bottom trays dock flush edge-to-edge above the modeline with a `40–42 pt` tonal header band.** Transient bottom trays such as Which-Key span the full available width (`0 pt` outer margin) cleanly above the modeline with rounded `lg` (`8 pt`) top corners, a `40 pt` `surface_raised` header band closed by a `1 pt` hairline rule (matching the `42 pt` Messages and Diagnostics drawer headers), and `16 pt` internal horizontal insets. Never float a bottom tray with partial side margins over scrolling code where clipped gutter line numbers peek around the outer gaps.
- **Keep the composer capsule unified and calm.** Inside the `12 pt` rounded composer capsule, the writing zone and quiet `22 pt` control row (with `24 pt` circular Send/Continue/Stop buttons) share one uninterrupted `surface` fill with no internal divider or footer wash.
- **Adjacent split panes share one flat `32 pt` Xcode-style Jump Bar (`#5571`).** When two or more panes are open, place a flat `32 pt` bar along the top of each pane with progressive breadcrumbs, a `1 pt` bottom hairline divider, unbroken `+` split intersections, and a `2 pt` bottom focus accent underline (`accent` for file panes, `minga` for session panes) on the active bar, preserving ADR-0009's rule that a single-pane resting screen stays headerless.

## 4. Controls, shapes, and optical alignment

Buttons, inputs, tags, and status badges speak one geometric language across the whole window so a user can tell what is clickable, what is technical metadata, and what is passive status before reading a label.

### Shape contract

- **`Radius.md` (`6 pt`) for every clickable rectangular control.** Primary, secondary, and toggle buttons, text inputs, segmented controls, drawer header action and filter buttons, decision buttons, composer toolbar buttons (including the active attachments count button and model selector hover fill), and removable attachment chips use `Radius.md` (`6 pt`) rounded rectangles. Never use `Capsule` for standalone clickable text buttons, because full-round ends read as passive labels next to rectangular buttons. Call `6 pt` controls buttons, not pills, in specs and code.
- **`Radius.sm` (`4 pt`) for non-clickable technical tags and micro-controls.** Mode labels (`NORMAL`, `CUA`), branch names (`main`), workspace tags (`Scratch`, `minga`), inline code tokens, source chips, and checkboxes use `Radius.sm` (`4 pt`) so compact technical metadata sits quietly inside rows without competing with clickable buttons.
- **`Capsule` (full-round) strictly for passive status badges and circular icon controls.** Reserve capsules for two roles: non-clickable `20 pt` status, count, or attribute badges (`Needs you`, `Working`, `Done`, `Minga edit`, `unsaved recovery`, `2 active`, `Recommended`), and circular single-icon controls or indicators (`24x24 pt` Send, Stop, Attach, Edit, and Remove buttons, `20x20 pt` stepper markers, and `13 pt` hairline info anchors).
- **`Radius.lg` (`8 pt`) and `Radius.xl` (`12 pt`) for containers.** Cards, trays, dialogs, popovers, and the composer frame use `8` to `12 pt` corners so container radii always step larger than the `6 pt` controls inside them.

#### Explicit shape exceptions

Three documented surfaces intentionally depart from the four rules above so they read cleanly in context:

- **Clickable inline objects inside text lines:** closed fold ellipses (`⋯`, [`marks.md`](marks.md#folds)) and composer inline image markers (`[Image N]`, [`anatomy.md`](anatomy.md#inline-attachment)) stay clickable capsules so they read as atomic objects embedded inside a line of code or prose rather than standalone chrome buttons.
- **Collapsed `*minga-queue*` dashed outbox strips:** the unfocused single-line dashed queue strip and slim empty-queue strip ([`anatomy.md`](anatomy.md#conversation-queue), [`surfaces.md`](surfaces.md#conversation-and-composer)) stay clickable dashed capsules with a stepped peek edge so collapsed unsent drafts stand apart from sent cards and action buttons.
- **Full-width selectable rows:** Which-Key entry rows keep `Radius.lg` (`8 pt`) corners ([`anatomy.md`](anatomy.md#which-key-panel)), and full-width menu or picker row selection highlights keep their surface row radius, while standalone text buttons (including Which-Key's header breadcrumb and action buttons) use `Radius.md` (`6 pt`).

### Inline key glyphs only

[Principle 3](principles.md#3-every-key-has-a-click-and-every-click-teaches-its-key) forbids boxed keycaps everywhere. Shortcuts never receive their own background fill, border, or recessed container inside buttons, headers, menus, error cards, or review bars; separate keys from labels with spacing, typeface, and colour contrast alone.

- **Inside clickable buttons:** place the verb label first and the shortcut trailing after an `md` (`8 pt`) gap in `small` (`11 pt`) monospaced semibold. Use `text_muted` on resting neutral buttons, `focus` on promoted or drawer header buttons, and `70%` ink on tinted or solid primary buttons.
- **In menus, jump lists, and pickers:** give the shortcut its own aligned leading or trailing column with at least `md` (`8 pt`) gap from the label so labels and keys line up vertically without visual boxes.
- **In transient footer legends and prompts:** pair `key` and `verb` with `xs` (`4 pt`) inside each pair and `xl` (`16 pt`) between pairs, using monospaced `focus` or `text_muted` ink for the key.
- **macOS modifier clusters:** render modifier symbols such as `⇧⌘N`, `⌘⌫`, and `⌘↩` in proportional system text with roughly `2 pt` between glyphs rather than tight monospace so modifier symbols never collide.

### Segmented controls, proportions, and alignment

- **Segmented controls sit flush edge-to-edge.** Use `28 pt` standard height (`24 pt` compact inside dense headers) inside a `Radius.md` (`6 pt`) container clipped cleanly to its border. The active segment fills the full inner height flush against the outer border with zero top or bottom gap, and `1 pt` vertical dividers appear only between adjacent inactive segments.
- **Proportion controls to neighbouring chrome, never in isolation.** Compare every control height against nearby text, hints, and the `32 pt` modeline. Compact toolbar, header, and queue row buttons sit at `24 pt` (`24x24 pt` circles for single icons, `24 pt` tall `Radius.md` buttons for text actions), composer toolbar controls sit at `22 pt` with `24x24 pt` circular send and stop actions, standalone primary and decision buttons sit at `28 pt`, and hero CTAs in onboarding or empty states sit at `32 pt`. Avoid placing heavily bordered tall boxes right next to `11 pt` hint lines.
- **Make resting interactivity honest.** Actions the user is meant to act on at rest (`↑ Send`, primary confirmations, header buttons) carry a visible resting fill (`~16%` `focus` wash or soft neutral surface fill with a hairline border) rather than bare floating glyphs. Quiet secondary icon controls inside a bounded toolbar or card (attach, overflow, edit, remove) keep full `24x24 pt` circular hit targets, stay borderless at rest, and reveal a `~8%` circular hover wash with a pointing-hand cursor.
- **Reserve semantic colour for real meaning.** Neutral surfaces and monochrome icons carry 85 to 90% of a screen so role colours from [`themes.md`](themes.md) stay meaningful: `focus` owns selections, checkboxes, toggles, segmented controls, keyboard focus, and the single primary CTA per screen; `done` is strictly for verified reality and completed outcomes (detected tools, verified endpoints, saved credentials, completed checks, finished tasks), never for ordinary selections; `minga` owns the Minga wordmark, twist marks, and active agent work; `needs_you` is strictly for running agents blocked on your decision; `warning` marks diagnostic warnings and genuine data-loss caution such as unsaved recovery; and `failure` marks errors and failed actions.
- **Use fixed-width centred icon slots before text labels.** Icon glyphs across SF Symbols and Nerd Fonts differ substantially in width (for example terminal, code, and toggle glyphs versus clock or info marks). Place row icons inside a centred fixed-width slot (`18 x 14 pt` on macOS at `12 pt` icon size), and use uniform monochrome `28x28 pt` `Radius.md` icon wells in hub and setup cards so every icon centre lines up vertically and every text label starts on one crisp vertical axis.
- **Keep badges and buttons single-line in narrow splits.** Multi-word counters, status badges, and buttons (`+2 queued`, attachment names, `Always for this session`) must truncate or tighten on a single line rather than wrapping onto two rows and breaking row pitch inside a narrow split pane.

## 5. Theme parity and visual verification

A layout fix is not verified until an engineer or agent looks at rendered images of both frontends and the real themes Minga ships.

- **Verify every bundled theme.** Inspect visual changes across all three shipping themes: **Catppuccin Latte** (light), **Catppuccin Frappé** (default dark), and **AstroDark** (high-contrast dark). Borders, `3%` washes, dashed strokes, and badge fills behave differently on Latte than on AstroDark.
- **Keep `design/boards/` in HTML as the spec, and render board PNGs on demand.** Committed `.dc.html` files keep exact tokens, widths, SVG geometry, and reviewable text diffs as the single source of truth without raster churn in git. Before opening a PR or running visual review, render the target board to a gitignored PNG with `python3 design/tools/storyboard/review.py board <board>` and place it side by side with Storyboard PNGs from `scripts/check_storyboard`.
- **Judge proportions with your own eyes, not just the layout audit.** `design/tools/storyboard/audit.py` proves bounds, baselines, and zero clipping; it cannot tell whether buttons dwarf nearby text, whether icons drift horizontally, or whether a queued draft looks too much like a sent message. Look at the rendered AstroDark, Frappé, and Latte PNGs yourself before declaring work ready for review.

## macOS implementation notes

- **Never branch light vs dark contrast on `@Environment(\.colorScheme)`.** Headless Storyboard and preview captures render light themes like Catppuccin Latte while the host Mac may be in Dark Mode; compute luminance directly from the active `ThemeColors` surface slot instead.
- **Keep composer surfaces clear of the Metal text aperture.** In SwiftUI views wrapping an `eoFill` Metal cutout (`AgentPromptView`), never paint an opaque background or clip across the whole capsule; let the unified `eoFill` path surround the aperture cleanly so Metal text remains unobstructed.
- **Avoid hardcoded SwiftUI symbols for generic rules.** Keep shared design prose in [`themes.md`](themes.md) role terms (`focus`, `surface`, `surface_raised`, `border`), and use `RoundedRectangle(cornerRadius: Radius.md)` for buttons, `RoundedRectangle(cornerRadius: Radius.sm)` for technical tags, `Capsule()` strictly for passive status badges, circular icon controls, and the explicit exceptions above, `.lineLimit(1)` / `.fixedSize()` clamping, `Radius`, `Spacing`, and `Typography` in Swift views to realise them cleanly.
