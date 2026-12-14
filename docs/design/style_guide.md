# Design style guide

How Minga sizes text, spaces elements, groups containers, and scales interactive controls across every new feature or branded surface. Where [`anatomy.md`](anatomy.md) records the per-surface token tables and [`principles.md`](principles.md) states product rules, this guide defines the visual system to apply whenever you design or polish a screen so Minga feels like one cohesive application.

## 1. Typography and reading hierarchy

Chrome typography draws from the shared step scale in `ChromeTokens.swift` on macOS and collapses to bold, normal, and faint weight roles in the TUI. Hierarchy comes from clear step separation, weight, and colour role contrast rather than arbitrary intermediate sizes or oversized widgets.

- **Reserve `title` (`14 pt`) for primary reading prose.** Use `title` with generous `21 pt` line height for multi-sentence agent messages, explanations, composer writing input, and reading-first cards so longer copy scans comfortably.
- **Use `emphasis` (`13 pt`, ~19 pt leading) for primary interactive rows and spacious cards.** Menu items, action rows, queue items, dialog summaries, and active headers live at `emphasis` when scanning a rich grid or drawer; reserve `body` (`12 pt`) for compact dense lists such as file trees and sidebar pickers.
- **Use `body` (`12 pt`) for secondary controls and chrome.** Pill labels, counters, attachment names, model pickers, key badges, and modeline items belong at `body` so chrome stays lighter than the prose above it.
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

- **Committed history stays open and led by a stripe.** Past turns and completed blocks use a subtle fill over `surface` paired with a `3 pt` coloured leading edge (in `you` or `minga`), never heavy full-perimeter borders around every bubble.
- **Unsent drafts use dashed borders so they never read as sent history.** Pending queue drafts, queued strips, and unsubmitted containers sit on `surface` inside a `1 pt` dashed border (`border` at ~55% opacity) with `clock` semantics. When a pending collection is unfocused and nothing requires immediate triage, collapse it into one dashed capsule strip with a `5 pt` bottom-rounded stepped peek edge underneath whenever multiple drafts wait, and expand on click. Only the actively focused or selected item in an expanded list promotes to a `1 pt` solid `focus` border on a soft ~10% `focus` tint.
- **Bottom trays dock flush edge-to-edge above the modeline with a `40–42 pt` tonal header band.** Transient bottom trays such as Which-Key span the full available width (`0 pt` outer margin) cleanly above the modeline with rounded `lg` (`8 pt`) top corners, a `40 pt` `surface_raised` header band closed by a `1 pt` hairline rule (matching the `42 pt` Messages and Diagnostics drawer headers), and `16 pt` internal horizontal insets. Never float a bottom tray with partial side margins over scrolling code where clipped gutter line numbers peek around the outer gaps.
- **Separate writing zones from control toolbars inside input capsules.** Inside a large input capsule (`xl` `12 pt` corners), separate the editable writing area from the control strip below it with a full-width `1 pt` hairline rule and a subtle bottom wash (~3% foreground over `surface`). Never let action buttons float inside raw padding with no visual boundary against wrapped text.
- **Adjacent split panes share one flat `32 pt` Xcode-style Jump Bar (`#5571`).** When two or more panes are open, place a flat `32 pt` bar along the top of each pane with progressive breadcrumbs, a `1 pt` bottom hairline divider, unbroken `+` split intersections, and a `2 pt` bottom focus accent underline (`accent` for file panes, `minga` for session panes) on the active bar, preserving ADR-0009's rule that a single-pane resting screen stays headerless.

## 4. Controls, shapes, and optical alignment

Buttons and badges must feel proportional to the text around them and speak one geometric language across the whole window.

- **Proportion controls to neighbouring chrome, never in isolation.** Compare every control height against nearby text, hints, and the `32 pt` modeline. Compact toolbar and queue row actions sit at `24 pt` (`24x24 pt` circles or `24 pt` tall capsules), primary send/stop actions sit at `26 pt` circles, and breadcrumb or action pills inside a `40 pt` header band sit at `24 pt`. Reserve `28 pt` height for standalone primary decision/approval pills and completion candidate rows, and avoid placing `28–30 pt` heavily bordered boxes right next to `11 pt` hint lines.
- **Keep one shape language per surface.** Do not mix uneven variable-width rounded squares (where wide labels like `SPC` stretch wider than single letters like `a`) with circular pills in the same list. Use uniform full-row soft pills (`8 pt` corners at `26 pt` height) paired with capsule header chips for key trays, or uniform circular icon controls paired with capsule primary action pills (`↑ Send`) for compact strips and toolbars.
- **Make resting interactivity honest.** Actions the user is meant to act on at rest (`↑ Send`, primary confirmations, header pills) carry a visible resting fill (`~16%` `focus` wash or soft pill fill) rather than bare floating glyphs. Quiet secondary controls inside a bounded toolbar or card (attach, overflow, edit, remove) keep full `24x24 pt` circular hit targets, stay borderless at rest, and reveal a `~8%` circular hover wash with a pointing-hand cursor.
- **Use fixed-width centred icon slots before text labels.** Icon glyphs across SF Symbols and Nerd Fonts differ substantially in width (for example terminal, code, and toggle glyphs vs clock or info marks). Always place row icons inside a centred fixed-width slot (`18 x 14 pt` on macOS at `12 pt` icon size) so every icon centre lines up vertically and every text label starts on one crisp vertical axis.
- **Keep badges single-line in narrow splits.** Multi-word counters and chips (`+2 queued`, attachment labels, `Always for this session`) must truncate or tighten on a single line rather than wrapping onto two rows and breaking row pitch inside a narrow split pane.

## 5. Theme parity and visual verification

A layout fix is not verified until an engineer or agent looks at rendered images of both frontends and the real themes Minga ships.

- **Verify every bundled theme.** Inspect visual changes across all three shipping themes: **Catppuccin Latte** (light), **Catppuccin Frappé** (default dark), and **AstroDark** (high-contrast dark). Borders, `3%` washes, dashed strokes, and badge fills behave differently on Latte than on AstroDark.
- **Keep `design/boards/` in HTML as the spec, and render board PNGs on demand.** Committed `.dc.html` files keep exact tokens, widths, SVG geometry, and reviewable text diffs as the single source of truth without raster churn in git. Before opening a PR or running visual review, render the target board to a gitignored PNG with `python3 design/tools/storyboard/review.py board <board>` and place it side by side with Storyboard PNGs from `scripts/check_storyboard`.
- **Judge proportions with your own eyes, not just the layout audit.** `design/tools/storyboard/audit.py` proves bounds, baselines, and zero clipping; it cannot tell whether buttons dwarf nearby text, whether icons drift horizontally, or whether a queued draft looks too much like a sent message. Look at the rendered AstroDark, Frappé, and Latte PNGs yourself before declaring work ready for review.

## macOS implementation notes

- **Never branch light vs dark contrast on `@Environment(\.colorScheme)`.** Headless Storyboard and preview captures render light themes like Catppuccin Latte while the host Mac may be in Dark Mode; compute luminance directly from the active `ThemeColors` surface slot instead.
- **Keep composer washes below the Metal text aperture.** In SwiftUI views wrapping an `eoFill` Metal cutout (`AgentPromptView`), never paint an opaque background or clip across the whole capsule; apply the `~3%` toolbar fill strictly to the bottom control bar below the editable text aperture so Metal text remains unobstructed.
- **Avoid hardcoded SwiftUI symbols for generic rules.** Keep shared design prose in [`themes.md`](themes.md) role terms (`focus`, `surface`, `surface_raised`, `border`), and use `Capsule()` pills, `.lineLimit(1)` / `.fixedSize()` clamping, `Radius`, `Spacing`, and `Typography` in Swift views to realise them cleanly.
