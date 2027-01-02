# Surface anatomy

The boards in `design/boards/` fix structure: which parts a surface has, their order, and what they say. They are not pixel specs, and nobody should measure them. This file fixes polish: how far apart the parts sit, how tall a row is, where the leading edge falls, and which text step each part uses, on macOS and in the TUI. When a board and this file disagree about a measurement, this file wins. When they disagree about structure, the board wins and this file is updated in the same pull request.

Every measurement here is a token. macOS draws it from `ChromeTokens.swift` (see [macOS chrome tokens](https://github.com/getminga/minga/blob/main/macos/AGENTS.md#chrome-tokens)). A part that needs a value no token has gets a new token with an intent, never a literal. The automatic layout audit in the storyboard factory checks real renders against this file, and real renders, not boards, become the baselines once they pass.

## The scale on both frontends

A terminal cell is about 8 pt wide and 18 pt tall at Minga's default font. The TUI converts each spacing step with one rule per axis, so it is never airier than macOS:

- **Columns:** `floor(points / 8)`, with a minimum of 1 for any step of 4 pt or more. A gap between two pieces of content never vanishes.
- **Rows:** `floor(points / 18)`. A row is the smallest vertical unit, so padding inside a row does not exist in the terminal.

| Token | macOS | TUI columns | TUI rows | Intent |
|---|---|---|---|---|
| `pixel` | 1 pt | 0 | 0 | Optical separation. The TUI draws a glyph or a tint instead. |
| `hairline` | 2 pt | 0 | 0 | Badge internals, tight vertical rhythm. |
| `xs` | 4 pt | 1 | 0 | Tight inline groups: a key and its label, a glyph and its word. |
| `sm` | 6 pt | 1 | 0 | Compact row gaps, chip padding. |
| `md` | 8 pt | 1 | 0 | Default gaps and insets. |
| `lg` | 12 pt | 1 | 0 | Panel insets, label to meta. |
| `xl` | 16 pt | 2 | 0 | Between groups on one line: hints, chips. |
| `xxl` | 20 pt | 2 | 1 | Between blocks of a panel. |
| `panel` | 24 pt | 3 | 1 | Empty-state and dialog insets, which-key column gap. |
| `section` | 32 pt | 4 | 1 | Major section breaks. |

**What collapses in the TUI.** Horizontally, `xs`, `sm`, `md` and `lg` are all one column, and `xl` and `xxl` are both two. Vertically, everything up to `xl` is zero rows, and `xxl`, `panel` and `section` are all one blank row. The collapse is the point: the TUI keeps the same order of gaps (a key sits closer to its label than one hint sits to the next) without inventing half cells.

**Radius.** The terminal has no corners except border glyphs. `accent`, `sm` and `md` collapse to square: rows, chips and pills are tinted blocks without a border. `lg` and `xl` become Lip Gloss's rounded border.

| Token | macOS | TUI |
|---|---|---|
| `accent` | 1 pt | square |
| `sm` | 4 pt | square |
| `md` | 6 pt | square |
| `lg` | 8 pt | rounded border |
| `xl` | 12 pt | rounded border |

**Text.** The terminal has one size, so the typography steps collapse to a one-cell glyph or one of three text treatments: faint, normal and bold. Hierarchy comes from weight and colour role, never from size.

| Steps | macOS | TUI treatment |
|---|---|---|
| `tiny`, `symbol`, `micro` | 7 to 9 pt glyphs | one-cell glyph |
| `caption` | 10 pt | faint (`text.faint` role) |
| `small`, `body` | 11 and 12 pt | normal |
| `emphasis`, `title`, `toolbar`, `heading` | 13 to 16 pt | bold |
| `illustration`, `action` | 20 and 24 pt | one-cell glyph |
| `completion` | 22 pt | bold completion word (`Batch1_minga_review_all_decided`) |

**Row pitch.** On macOS every clickable row is 24 pt from the top of one row to the top of the next, which keeps every hit target at least 24 pt tall. Rows are frame metrics owned by their view, not spacing steps. In the TUI every single-line row is one row.

## Rules every surface follows

These are what the layout audit measures.

1. **One leading edge per panel.** The header text, section labels, the glyph column of rows and the first line of an empty state start at the same x position (macOS) or column (TUI). Indented content aligns with the text it belongs to, not with the glyph before it.
2. **Fixed key columns.** Wherever keys sit in a column (which-key, menus, action lists, hints in a list), the column is as wide as the widest key in that panel plus `md`, so every label starts at the same edge.
3. **One baseline per row.** Text in a row shares a baseline; glyphs are centred on the line.
4. **Right-hand meta is right-aligned** with the panel's trailing inset, and keeps at least `xl` from the label before it. When space runs out, the label truncates with `…` before the meta drops.
5. **Nothing clips.** Text either fits, truncates with `…` at a word boundary, or wraps where the part allows wrapping. A clipped glyph or half a key is a failure.
6. **The same part measures the same everywhere.** A list row in the agents drawer and a list row in the diagnostics drawer have identical insets, gaps and pitch.

## Title bar

The window-scoped header bar on macOS and GTK `Frame::HeaderBar` (GNOME and other client-side desktops); the TUI and GTK `Frame::Desktop` have no app header bar ([linux.md](linux.md#the-window-frame)). Shared measurements live under `[chrome_metrics.header_bar]` in `docs/design_tokens.toml` (`HeaderBarMetrics` on macOS, `metrics::header_bar` on GTK).

| Part | Token | macOS | GTK `Frame::HeaderBar` |
|---|---|---|---|
| Bar height | `HeaderBarMetrics.fullscreenHeight` / `gtkHeight` | Native title area (`>= 12 pt` below traffic lights); `32 pt` in full screen (bumped from `30 pt` so `24 pt` controls keep `4 pt` vertical breathing room) | `38 px` (`section + sm`) |
| Leading and trailing inset | `HeaderBarMetrics.leadingInset` / `trailingInset` (`lg`) | `12 pt` after measured traffic lights (`12 pt` in full screen) | `12 px` |
| Control height and radius | `HeaderBarMetrics.controlHeight` / `controlRadius` | `24 pt`, `Radius.md` (`6 pt`, never `Capsule`) | `24 px`, `radius::MD` (`6 px`) |
| Control horizontal padding | `HeaderBarMetrics.controlPaddingH` (`md`) | `8 pt` (`6 pt` on `minga ⌄` and `[server] N`) | `8 px` |
| Icon to label / icon to count | `iconToLabelGap` (`sm`) / `iconToCountGap` (`xs`) | `6 pt` / `4 pt` | `6 px` / `4 px` |
| Toggle button size and gap | `controlHeight` / `toggleGap` (`xs`) | `24×24 pt`, `4 pt` gap | `24×24 px`, `4 px` gap |
| Cluster gap | `HeaderBarMetrics.clusterGap` (`md`) | `8 pt` minimum clearance around centered control | `8 px` |
| GNOME close-button divider | `HeaderBarMetrics.gnomeDividerHeight` (`title`) | n/a | `1 px × 14 px` `border` (25%) with `8 px` padding on each side |
| Bottom border | `pixel` | None (surface tone separates bar from editor) | `1 px` `text` (6%) hairline |

Anatomy parts (tagged with `.anatomyPart`; `titleBar.basename` and `titleBar.directory` are retired when `pane_header_active?` moves file and session names to the persistent Jump Bar):

- `headerBar.menu`: clickable `minga ⌄` in Instrument Serif italic at `toolbar` (`15 pt`), `text_muted` promoting to `text` on hover, plus `xs` (`4 pt`) gap and `caption` (`10 pt`) `chevron.down`. Hit area is `24 pt` tall, `Radius.md` (`6 pt`), `sm` (`6 pt`) horizontal padding, borderless at rest with `text` 8% hover wash. Bare non-interactive `minga` during Onboarding. Sends `surface_action` (`0x89`, `surface_id = 200`, `action_id = "toggle_which_key"`).
- `headerBar.project`: leading half of the centered `24 pt` `Radius.md` segmented control (`surface` or `text` 4% wash over `surface_bar`, `1 pt` `border` at 35% dark / 42% Latte), `12 pt` folder icon in `text_muted` + `sm` (`6 pt`) gap + `body` (`12 pt`) semibold `text` project name (or `text_muted` regular `No project` / plain folder basename outside a project). Sends `surface_action` (`0x89`, `surface_id = 200`, `action_id = "open_project_switcher"`).
- `headerBar.agents`: trailing half of the centered segmented control after a `1 pt` vertical `border` (30%) divider, hidden completely along with the divider when all agents are idle and zero unreviewed edits remain. Uses `10 pt` `StateMark` inside a `12 pt` box + `xs` (`4 pt`) gap + neutral `body` (`12 pt`) text (`semibold` `text` for `needs_you` with `needs_you` halo dot, regular `text` otherwise). Sends `surface_action` (`0x89`, `surface_id = 200`, `action_id = "open_agents"`, `row_id = item_id`) for the exact displayed chip clicked (`needs_you`, `working`, `failed`, `waiting`, or `to_review`).
- `headerBar.nodes`: right-side Connected Nodes button sitting `md` (`8 pt`) left of the pane toggles (`24×24 pt` bare `12 pt` server icon at `0` remote nodes; adds `xs` `4 pt` gap + `12 pt` tabular digit `N` when `N > 0`; overlays a `6 pt` cutout status dot in `warning` or `failure` when degraded). Omitted at `0` healthy nodes in the `Frame::Desktop` modeline fallback. Sends `surface_action` (`0x89`, `surface_id = 200`, `action_id = "toggle_nodes_popover"`).
- `headerBar.toggle`: three `24×24 pt` monochrome `Radius.md` toggle buttons (`13 pt` icons, `text_muted` resting, `text` 8% hover wash, `text` + `text` 10% subtle fill when active) for Left sidebar (`SPC o p`, `"toggle_left_sidebar"`), Bottom drawer (`SPC ~`, `"toggle_bottom_drawer"`), and Agent split (`SPC a v`, `"toggle_right_sidebar"`) on `surface_action` (`0x89`, `surface_id = 200`).
- `popover.mcp`: anchored MCP popover (`gui_popover_card` `0xBC`, `surface_id = 132`, `placement = 5`, `chrome_anchor = modeline_mcp`, `280-340 pt` wide, `Radius.lg` `8 pt`), positioned `xs` (`4 pt`) above its displayed trigger and horizontally clamped with `lg` (`12 pt`) inset (falling back to the trailing edge above the modeline when off-screen), body on `surface` with `36 pt` `surface_bar` header (`14 pt` `title` semibold `MCP Server` + `20 pt` status badge in `done` or `warning` 14% wash) and `surface_bar` footer with `24 pt` `Radius.md` `Stop MCP` button and plain trailing `11 pt` monospaced `:mcp-stop` (`"mcp_setup"`, `"mcp_stop"`, `"dismiss"` on `surface_id = 132`).
- `popover.nodes`: anchored Connected Nodes popover (`gui_structured_list` `0xBB`, `surface_id = 9`, `placement = 4`, `chrome_anchor = header_nodes | modeline_nodes`, `340-420 pt` wide, `Radius.lg` `8 pt`), positioned `xs` (`4 pt`) below `headerBar.nodes` or above the modeline trigger and horizontally clamped with `lg` (`12 pt`) inset (falling back to the owning chrome band's trailing edge when collapsed or off-screen), body on `surface` with `36 pt` `surface_bar` header (`14 pt` `title` semibold `Connected Nodes` + tabular count), rows `>= 44 pt` tall (`12 pt` H / `6 pt` V padding, `10 pt` state dot, `13 pt` `emphasis` semibold name, `11 pt` `small` tabular `text_muted` meta, `24 pt` `Radius.md` inline action buttons bound to `row_id`), and `36 pt` `surface_bar` footer (`Manage all hosts…` + plain trailing `11 pt` monospaced `SPC a h`).

Narrow collapse ladder (`HeaderBarMetrics`): `>= 900 pt` full; `640-899 pt` compact agent counts and `160 pt` max project width; `480-639 pt` top-priority agent plus `+N` and `64 pt` min project width; `420-479 pt` drop pane toggles and bare `0`-node icon; `< 420 pt` drop healthy nodes then project name; `< 240 pt` hide centered control so `200 pt` windows never clip and release the compact protected `needs_you` chip (`◉ N`, opening Sessions `SPC a l`) into the modeline's protected prefix.

## Window labels

On native GUI frontends, every file buffer, unnamed/scratch buffer, outside-project file, conversation pane, and terminal pane shows the persistent `32 pt` (`PaneHeaderMetrics.height`) Xcode-style Jump Bar whether one pane or several are visible, aligned flush with `SidebarSizing.headerHeight` (`32 pt`) ([ADR-0009](../adr/0009-one-modeline-and-window-labels.md)). `*home*`, Onboarding, Subagent Peek, `*minga-review*`, and bottom drawers remain excluded. In the TUI, labels appear only when at least two buffer or conversation windows are visible, so single-pane terminal windows keep row 0.

On macOS and GTK4, every Jump Bar is a flat `32 pt` (`PaneHeaderMetrics.height`) bar spanning the pane width edge to edge. Content starts at a `16 pt` (`railPaddingH`) leading inset, and both focused and unfocused headers carry a `1 pt` bottom hairline divider in `divider`. The unfocused bar sits on `surface_bar`; the focused bar steps up to an intermediate shade between `surface_bar` and `surface` and adds a crisp `2 pt` bottom focus underline (`accent` on file/terminal panes, `minga` on session panes). Vertical split dividers run unbroken through the `32 pt` bar from top to bottom so they intersect the bar's bottom hairline cleanly as a `+`, and horizontal split dividers sit flush above the lower pane's Jump Bar. Clicking an unfocused Jump Bar focuses its pane; clicking an already-focused file Jump Bar opens the File Switcher (`SPC ,`), and clicking an already-focused session Jump Bar opens Sessions (`SPC a l`).

In a file header, progressive Xcode breadcrumbs protect the leaf filename across narrow widths via `ViewThatFits`: wide panes show `[folder] seg0 › ... › segN › [devicon] basename` with an optional unsaved dot and Review change badge (`change N of M` / `N/M` in `minga`); medium paths (`>= 3` folders) collapse middle folders (`first › … › last`); tight paths show `… › [folder] last`; and the narrowest fallback keeps `[devicon] basename` (middle-truncating only when narrower than the filename itself). In a session header, the leading `14 pt` icon shows the live agent `StateMark` when active or `cpu` (`minga` when focused, `text_muted` when unfocused) when idle, followed by `Session › <goal>` (dropping `Session ›` when narrow so the goal gets the full bar width, or showing `New agent` alone when untitled, unified across macOS and GTK4). Leaf titles use `13 pt` semibold `text` when focused and regular `text_muted` when unfocused; folder crumbs and `Session` prefixes use `12 pt` `text_muted`.

In the TUI, each split header occupies one row at the row pitch, aligned to the leading edge of its text. The focused pane lifts to the editor background (`editorBg`) and unfocused panes stay on `surface_bar`; the focused basename or `Minga` title is bold and unfocused titles are regular muted.

The gap between breadcrumb segments and chevrons is `xs` (`4 pt`), between an icon and title is `md` (`8 pt`), and before a Review change position is `md` (`8 pt`) on macOS (`xl`, 2 columns in the TUI). The unsaved dot is `5 pt`.

Gutter numbers use the editor's monospaced font and cell pitch, not a fixed chrome size. Ordinary numbers use the gutter's secondary text colour; the current line uses the theme's current-number colour and bold in absolute and hybrid numbering. This keeps the code and its numbers aligned when the editor font changes.

## Drawer

A real split along the bottom of the window. Structure: divider, header, body.

| Part | Token | macOS | TUI |
|---|---|---|---|
| Divider | `pixel` | 1 pt line, 5 pt hit area (`ListDrawerMetrics.dividerHitHeight`) | the drawer's top border row |
| Header height | `ListDrawerMetrics.headerHeight` | 42 pt tinted band (`ListDrawerFill.header`), no rule under it | in the top border |
| Header leading and trailing inset | `xl` (`ListDrawerMetrics.sideInset`) | 16 pt | 1 column |
| Gap between header items | `md` + `hairline` (`ListDrawerMetrics.headerGap`) | 10 pt | 1 column |
| Count group to next count group | `lg` | 12 pt | 2 columns |
| Hint button | `ListDrawerMetrics.pillHeight`, `Radius.md` | 24 pt tall, 6 pt corners, 10 pt side padding, `md` (`8 pt`) between label and trailing plain key | key and words in the bottom border |
| Body leading and trailing inset | `0` on list scroll, `xl` on diff/output views | 16 pt inside each row and diff/output body | 1 column |
| Body top inset | `sm` | 6 pt | 0 rows |

The title uses `emphasis` semibold without repeating raw buffer prefixes such as `*minga-tasks*` or `*quickfix*`. Counts, header notes, and hint buttons use `body` (`12 pt`), and hint keys use `small` (`11 pt`) monospaced semibold in the accent colour with no keycap backdrop. On macOS, the count numerals use the panel foreground and the adjacent marks carry the state colours. In the TUI the title and counts sit in the top border and the hints in the bottom border, only while the drawer has focus. There is no second hint line on either frontend.

## Sidebar

The leading sidebar column (File Tree, Git Status, BEAM Observatory, and generic `StructuredList` sidebars including Sessions). All sidebars share one column header (`SidebarSizing`) and aligned row insets. Board for the Sessions sidebar: `Chrome_Sessions_Sidebar`.

| Part | Token | macOS | TUI |
|---|---|---|---|
| Header height | `SidebarSizing.headerHeight` | 32 pt (aligned with `PaneHeaderMetrics.height`) | top border row |
| Header focus underline | `Spacing.hairline` | 2 pt bottom bar (`minga` on working/waiting/agent sidebars, `focus` on others) with 60/40 `surfaceBar`/`surface` focused blend | bold title |
| Header leading inset | `SidebarSizing.headerLeadingInset` (`lg`) | 12 pt | 1 column |
| Header trailing inset | `md` / `sm` | 8 pt (6 pt with `SidebarHeaderButton` strip) | 1 column |
| Header text and action icons | `body` | 12 pt (`body` semibold title, `body` muted subtitle/branch, 28 pt wide `SidebarHeaderButton` controls) | normal / bold in top border |
| Default width (Sessions) | `preferredWidth = 36` | 288 pt, draggable 180 to 560 pt via existing 8 pt overlay sash | split width |
| `StructuredList` sidebar row rail | `xs` outer + `md` inner | single 12 pt leading rail, `Radius.md` (6 pt) corners, `sm` (6 pt) vertical padding, flush clipped 2.5 pt state bar (`2 pt` `focus` open tick when unfocused) | `▌` in column 0 |
| `StructuredList` icon slot | frame | fixed 18 × 19 pt centred slot | 1 or 2 columns |
| `StructuredList` row title | `emphasis` | 13 pt (19 pt leading), wraps up to 2 lines | normal |
| `StructuredList` row metadata | `small` | 11 pt full-opacity `text_muted` with tabular timestamps; uppercase tracked section labels with 1 pt hairline | normal / faint |
| `StructuredList` inline row actions | `Radius.md` | 24 pt tall buttons with plain inline 11 pt monospaced key glyphs (`#6082` / `#6104`), hover-only 24 × 24 pt row icon actions | inline key hints |
| File tree and Git file row height | `FileTreeView.rowHeight` / frame | 26 pt | 1 row |
| Git section header height | frame | 28 pt | 1 row |
| Row leading and trailing inset | `lg` | 12 pt (plus 14 pt per nested tree level, 55% past depth 4) | 1 column |
| Disclosure chevron slot | frame | 14 pt wide, `caption` (10 pt) semibold chevron | `▾` / `▸` cell |
| File or status glyph slot | frame | 18 pt wide (`emphasis` 13 pt Nerd Font icon in File Tree; `body` 12 pt bold monospaced letter in Git Status) | 1 or 2 columns |
| Glyph to filename gap | `sm` | 6 pt | 1 column |
| Row filename | `emphasis` | 13 pt | normal |
| Row status, directory, and section text | `body` | 12 pt (File Tree diagnostics; Git section labels, counts, directories, and action buttons) | normal / faint |
| Git commit-box padding and gap | `lg` / `md` | 12 pt outer padding, 8 pt vertical stack gap, `body` (12 pt) Amend, draft, counter, and remote buttons, 28 pt Commit button | bordered commit prompt |
| Observatory header and rows | `lg` / `md` / `sm` | `lg` by `md` header on a 4.5% foreground wash (no divider rule), `emphasis` (13 pt) semibold title and process names, `body` (12 pt) tabular-digit counts, memory, and PIDs, 32 by 14 pt sparkline, 20 by 24 pt info button | tree buffer / sidebar |

## List row

One row of a list buffer: tasks, review, diagnostics, the switcher, quickfix.

| Part | Token | macOS | TUI |
|---|---|---|---|
| Minimum row height | `ListDrawerMetrics.rowHeight` | 32 pt (wrapped or expanded rows grow) | 1 row |
| Inter-row gap | `hairline` (`ListDrawerMetrics.rowGap`) | 2 pt of the drawer background | none |
| Row fill | `ListDrawerFill.row` / `ListDrawerFill.tint` | full-width `0.035` subtle fill (`0.12` role tint on attention, warning, and error rows) | alternating surface fill |
| Leading edge | `ListDrawerMetrics.selectionEdgeWidth` | 3 pt bar flush at the leading edge on selected and attention rows | `▌` in the row's role colour, column 0 |
| Leading and trailing inset | `xl` (`ListDrawerMetrics.sideInset`) | 16 pt | 1 column |
| Glyph or mark to title | `sm` / `lg` | 6 pt after the task state mark, 12 pt after a 14 pt severity or current-row column | 1 column |
| Title to meta | `xl` minimum | 16 pt | 2 columns |
| Expanded sub-lines | aligned to the title | the title's x position, `12 pt` monospaced on an `18 pt` line (`ListDrawerMetrics.monoLineSpacing`) | the title's column |

The primary title, goal, or location uses `emphasis` (`13 pt`); state words, ages, and secondary details use `body` (`12 pt`) in the secondary colour. In Agents diff and output views (`*minga-approval*` and task output), diff and log lines render at `body` (`12 pt`) monospaced on an `18 pt` line height. A needs-you row that expands shows its request and its 24 pt `Radius.md` action buttons on sub-lines aligned with the title, with generous vertical padding (`sm` above the request, `md` before the action buttons).

In Agents, keep the selected row readable when the drawer loses focus. The fill changes from the active selection to a muted one, but the state words, age and action key use the same readable text colour as the title. The mark and the selection edge keep the state colour.

Agents counts label Waiting and Stopped because those marks are intentionally identical. The selected goal and the full approval request take precedence over secondary activity and age. Fit whole state words and retry numbers with their units before ellipsizing secondary text; wrap the selected goal or use a word-safe ellipsis with the full goal available from the row's actions or accessible name.

In `*minga-review*`, macOS uses the shared `32 pt` split header rail (`PaneHeaderMetrics.height`) with `16 pt` horizontal insets and a `2 pt` `minga` bottom focus underline, followed by a pinned recessed Task Summary card (`Radius.lg`, `12 pt` outer inset) and pinned `25 pt` clickable `Radius.md` decision buttons (`Keep`, `Reject`, `Diff`, `Keep all`) carrying plain trailing `small` (`11 pt`) monospaced keys separated by `md` (`8 pt`) with no keycap backdrops. Body tree rows step up to a `28 pt` row pitch (`TaskReviewFit.rowPitch`, measured against remaining height below the pinned chrome per ADR-0001) and `16 pt` horizontal insets. Primary labels (file paths, change descriptions, and empty-state action labels) use `emphasis` (`13 pt`), section headings use `small` (`11 pt`), summary metadata and button labels use `body` (`12 pt`) / `small` (`11 pt`), and expanded inline diff lines render at `small` (`11 pt`) monospaced on a `20 pt` line height inside a single full-width recessed `Radius.md` container with bottom-edge horizontal scrolling.

## Output row

One row of Messages or Warnings. It reads in this order: a severity icon, the message, then its source and time dimmed at the right, so the eye finds the message first and the metadata only when it looks for it. The macOS numbers are the Chrome_Type proposal's.

| Part | Token | macOS | TUI |
|---|---|---|---|
| Header height | none | 42 pt | the top border row and one filter row |
| Header side inset | `xl` | 16 pt | 1 column |
| Gap between header items | `md` + `hairline` | 10 pt | 2 columns |
| Title | `emphasis` semibold | 13 pt | bold |
| Filter button | none, `Radius.md` | 24 pt tall, also when compact; 6 pt corners | key and words, no button |
| Button side inset | `md` + `hairline` | 10 pt | none |
| Gap between a button's icon, words and key | `md` | 8 pt | 1 column between key and words |
| Button text and icon | `body` | 12 pt; the key is `small` (`11 pt`) monospaced semibold in the accent colour with no keycap backdrop | the key bold |
| Row height | none | at least 32 pt; a wrapped message grows it | 1 row |
| Row side inset | `xl` | 16 pt | 1 column |
| Gap between a row's parts | `lg` | 12 pt | 1 or 2 columns |
| Gap between rows | `hairline` | 2 pt of the drawer background | none: the alternating fill separates rows |
| Row fill | none | a faint fill of the text colour, the full width of the drawer | the drawer surface, alternating with a faint fill of the text colour |
| Severity icon | `title` | a 14 pt SF Symbol in a 14 pt column, in the level colour: ant, info circle, triangle, octagon | the level word, `DEBUG`, `INFO`, `WARN` or `ERROR`, padded to five columns |
| Message | `emphasis` | 13 pt, the system proportional font, wrapping in its own column | one line, with later lines joined after a space, word-clipped with an ellipsis |
| Source chip | `small`, `Radius.sm` | 11 pt text, 2 pt (`hairline`) by 7 pt (`md` − `pixel`) padding, 4 pt corners, secondary colour | the source in the muted colour |
| Time | `body` | 12 pt with tabular digits, secondary colour | the time in the muted colour, right-aligned with the source |
| Stack trace | `body` monospaced, `Radius.md` | 12 pt on an 18 pt line, 8 pt (`md`) by 12 pt (`lg`) padding, 6 pt corners; 42 pt from the row's leading edge (the side inset, the icon column and the gap, so it lines up under the message), 16 pt (`xl`) from the trailing edge and 10 pt (`md` + `hairline`) above the row's bottom | not shown; the terminal row keeps one line |
| Leading edge | `ListDrawerMetrics.selectionEdgeWidth` | 3 pt in the level colour | `▌` in the level colour, column 0 |

Warning and error rows are tinted with their level colour at about 12% and carry the leading edge in that colour. The tint stays under the selection fill, so a selected warning is still a warning. Debug and info rows take the edge only when selected. Rows are separated by fills and the 2 pt gap, never by rules, and a row's own height does the spacing.

Messages, Diagnostics, Agents, Quickfix, and the Switcher drawer all share these `ListDrawerMetrics` drawer header and row measurements on macOS (42 pt header with 24 pt `Radius.md` hint buttons, 16 pt horizontal insets, 32 pt minimum row height, 2 pt inter-row gap, subtle row fills, and 3 pt leading edge). Diagnostics keeps single-line message truncation before the metadata so every row fits on one line.

The drawer header holds the title and then the filters, each a `Radius.md` button with an icon, its words and its real plain key: the levels (`Info and up` `l`), the sources (`All sources` `s`) and the search (`Search` `/`, or the query in quotes once there is one). The BEAM names the filters, so every frontend reads them the same way. `Reset filters` `r` appears only while a filter differs from the preset's defaults. Following (or Latest while held) `G` and Close `q` sit at the trailing end as buttons too. When the header is too narrow, each button drops its words and keeps its icon and key at the same 24 pt height, with the words in its tooltip. The TUI writes the same filters as key and words, `l Info and up  s All sources  / Search`, with `r Reset filters` only after a change. The header has a subtle fill of its own instead of a rule under it.

## Conversation and composer

The conversation pane, transcript, tool steps, approval card, question card, composer, and completion popup follow the Chrome_Chat boards (`Chrome_Chat`, `Chrome_Chat_States`, `Chrome_Chat_Complete`). On macOS, frame metrics and 10 pt card radii live in `ConversationMetrics` (`ChromeTokens.swift`) so shared drawer, tree, and picker tokens stay unchanged.

| Part | Token | macOS | TUI |
|---|---|---|---|
| Shared reading column | `ConversationMetrics.readingMaxWidth` / `outerInset` (`xl`) | centered `760 pt` max-width column across transcript, sticky prompt bar, queue, question card, completion popup, and composer; full width minus `16 pt` side insets in narrow splits | 0 columns; full pane width |
| Pane label text | `emphasis` | 13 pt (semibold `Minga` or basename when focused, regular muted otherwise), 12 pt directory/goal, 14 pt leading icon/state mark in 32 pt rail | bold / normal in top label row |
| User prompt card | `ConversationMetrics.cardRadius` / `turnPaddingH` / `turnPaddingTop` / `turnPaddingBottom` | 10 pt corners, `surface_raised` tinted fill (52%), whisper hairline neutral `border` (18%), no blue left edge, no visual `You` header, 16 pt horizontal / 12 pt vertical padding (VoiceOver keeps `You`) | 1-column coloured leading edge |
| Minga reply framing | unboxed canvas | directly on the canvas with no outer box, no purple fill or left bar, and no visual `Minga` header (VoiceOver keeps `Minga`) | 1-column coloured leading edge |
| Conversation prose | `ConversationMetrics.proseFontSize` / `proseLineHeight` / `proseOpacity` | 13.5 pt on a 21.5 pt line height at 78% foreground opacity; semibold spans and headings remain at 100% brightness | normal text |
| Markdown vertical rhythm | `ConversationMetrics.paragraphGap` / `listItemGap` / `listBeforeGap` / `listAfterGap` / `headingBeforeGap` / `headingAfterGap` | 12 pt between paragraphs (single-line spacers collapse), 6 pt between list items, 10 pt before a list, 14 pt after a list, 16 pt before headings, 8 pt after headings; heading levels 1/2/3+ step 16 / 15 / 14 pt | blank line between blocks |
| Folded completed activity rail | `small` regular | 11 pt muted ink with a 10 pt muted-green checkmark, tight 6 pt spacing, and inline `· <duration> ›` immediately after the summary when folded and done (`working`, `failed`, and expanded rails keep medium weight and trailing step counts) | compact summary line |
| List items | `ConversationMetrics.listIndentStep` / `listMarkerOpacity` | 3 pt leading optical inset, 16 pt base hanging indent and nested step, muted bullet/ordinal markers (35% opacity) | indented list rows |
| Inline code in prose | `ConversationMetrics.inlineCodeScale` | 12 pt monospaced in rounded 4 pt padded pills on recessed dark code surface (`agentCodeBg`, Catppuccin `crust` / Latte `mantle`) at 100% opacity | styled code span |
| Sticky prompt bar | `ConversationMetrics.stickyBarPaddingV` / `stickyBarPaddingH` | aligned to `760 pt` column, `surface_raised` fill with hairline neutral border, omits `You` label | not shown |
| Thinking header | `emphasis` medium | 13 pt, at least 24 pt tall, 12 pt mark column, 10 pt mark gap, tinted in `minga` while live | normal / bold in `minga` while live |
| Thinking body | `emphasis` | 13 pt on a 20 pt line height, 2 pt left rule inset 5 pt with 16 pt inner leading padding | muted text |
| Tool step row | `emphasis` | 13 pt sentence, at least 26 pt tall, 12 pt mark column, 10 pt mark gap, 12 pt duration | 1 row per step |
| Expanded tool output | `body` monospaced, `Radius.md` | 12 pt monospaced on an 18 pt line height in a rounded dark inset card (6 pt corners, 8 pt vertical by 10 pt horizontal padding, 22 pt leading margin) | indented output lines |
| Approval card | `ConversationMetrics.cardRadius` / `approvalEdgeWidth` | 10 pt corners, 12 pt vertical / 14 pt horizontal padding, translucent `needs-you` canvas wash (6.5%), 2.5 pt `needs-you` leading bar, warm `needs-you` border (55% when focused, 38% while composer holds focus); 13 pt semibold headline with `needs-you` icon, 12 pt access lines, no duplicate footer strip | rounded border in `needs-you` |
| Approval diff preview | `body` monospaced, `Radius.md` | 12 pt monospaced on a 22 pt line height, 6 pt corners, 10 pt horizontal row padding | shaded diff rows |
| Approval buttons | `ConversationMetrics.pillHeight` | 26 pt tall 6 pt rounded rectangles (`Radius.md`), 12 pt medium text, 10 pt horizontal padding, 8 pt gap to trailing plain monospaced key when focused, tinted `done` primary, quiet translucent secondary, tinted `failure` Deny, 12 pt below preview | `[key] label` chips |
| Question card | `ConversationMetrics.cardRadius` | aligned to `760 pt` column, 10 pt corners, `surface_bar` fill, calmer `needs-you` focus border (45%), 12 pt header, 13.5 pt prompt, 12.5 pt semibold option labels, 11 pt key hints | bordered panel above composer |
| Reply footer chip | `Radius.md` | compact bottom-left chip (`1 file changed · SPC a r review · 12 s`) on subtle `surface_bar` wash (55%) with hairline border | compact footer line |
| Relative-time gap divider | `ConversationMetrics.timeGapThresholdMs` / `dividerRuleOpacity` | centered `caption` muted label (`18m ago`, `2h ago`, `Yesterday, 4:12 PM`, `Dec 18`) between 1 pt hairlines (11% foreground opacity) shown only across gaps > 15 min or local midnight; omitted when either timestamp is absent | not shown |
| Turn hover metadata pill | `ConversationMetrics.hoverMetaPillOpacity` / `hoverMetaBorderOpacity` | non-layout-shifting bottom-trailing capsule (`caption` muted text, 6 pt by 2 pt padding, 92% `editorBg` fill, 35% hairline border) anchored outside the turn body so it never covers content (straddling the bottom-trailing border inset 8 pt on prompt cards, and hanging 2 pt below the bottom-trailing edge on replies and activity rails); shows exact local time on prompts and exact local time + token usage + non-zero cost on replies | existing inline fallback |
| Transcript keyboard focus highlight | `ConversationMetrics.focusBarWidth` / `focusWashOpacity` / `focusBorderOpacity` | `focus` blue border (65% opacity) + 6% wash on focused user prompts; 2.5 pt clipped `focus` leading bar + 6 pt rounded corners with 6% wash and 6 pt V / 10 pt H padding on focused activity rails, 6% wash and 8 pt V / 12 pt H padding on focused Minga replies; inline `↩ / za expand` or `↩ / za fold` hint on focused rails and hairline-separated key + metadata strip on focused prompts, replies, and code blocks; clears completely when focus returns to the composer | existing inline fallback |
| Agent help sheet | `ConversationMetrics.cardRadius` | 14 pt title, 13 pt semibold group headings and descriptions, 12 pt monospaced keys, 10 pt corners | help buffer |
| Composer capsule | `ConversationMetrics.composerRadius` (`Radius.xl`), `composerTextPaddingTop` / `composerTextPaddingBottom` / `composerTextPaddingH` / `composerControlsPaddingV`, `proseFontSize` | aligned to `760 pt` column (4 pt top, 6 pt bottom), 12 pt corners, single unified surface with no internal divider or footer tint, proportional draft and placeholder wrapped with measured proportional advances on both macOS (SF Pro Text) and GTK (desktop interface font; inset 10 pt on the leading edge in Normal mode and 4 pt in Insert mode so placeholders clear the cursor), 10 pt top / 4 pt bottom / 14 pt horizontal writing-zone padding, quiet control bar (5 pt vertical by 12 pt horizontal padding), 4 pt hint gap with 11 pt muted key hints | bordered prompt above modeline |
| Composer controls | `ConversationMetrics.composerControlHeight` / `sendButtonSize` | 22 pt borderless attachments and overflow buttons (hover-tinted; subtle `Radius.md` fill when attachments > 0), persistent working-folder badge placed **before the model selector** (never next to Send; same placement as Home; non-truncating kind prefix `Scratch`, `Project`, or `Folder`, dashed border for Scratch, focus tint for project/folder, warning tint with status word when a remote host is reconnecting/offline/unavailable; click opens selectable full path, Scratch isolation explanation, and `Move chat to project…`), 22 pt flat borderless model selector in secondary text (12 pt text, 8 pt horizontal padding, hover-only `Radius.md` fill, truncates before the folder kind), quiet monospaced ambient context pressure cue beside the model pill only at `>= 75%` (`opens Session Details`), 6 pt left control gaps, 24 pt circular Send/Continue/Stop buttons (12 pt Send/Continue icon, 10 pt Stop icon, 6 pt gap; borderless ghost circle when disabled; disabled Send hidden while Minga works with an empty draft) | inline model label and hints |
| Model hover card | `ConversationMetrics.cardRadius` | 340 pt min width, 10 pt corners, 13 pt detail rows (Provider, Model, Thinking, Route, Credential, Capabilities, Context), 12 pt footer with `SPC m m`, `SPC m t`, and `SPC m u` | echo / inspect |
| Session Details popover | `PopoverCard` `:float_popup` (`0xBC`) | Large floating card opened by `SPC m u`, `/usage`, `/session`, composer overflow menu, or context pressure cue; shows Session stats, Model & Routing, Usage & Cost with explicit provenance, Pre-Send Context Budget progress bar and breakdown, and `Close` (`esc / q`) | `/usage` / `SPC m u` |
| Completion popup | `ConversationMetrics.cardRadius` | aligned to `760 pt` column, 10 pt corners, 28 pt row height, 10 pt column gaps, 13 pt candidate names, 12 pt descriptions and tags | floating candidate list |
| Subagent peek | `xl` (`16 pt`) panel H inset, `ConversationMetrics.pillHeight` | 16 pt horizontal insets, 13 pt (`emphasis`) section headings (`Brief`, `So far`, `Result`), body labels, and child composer text, 12 pt (`body`) breadcrumbs, elapsed times, and sibling-strip hints, 28 pt action, close, and sibling controls | split subagent pane |

## Conversation queue

A bounded outbox list inside the conversation, after the transcript and before the composer (`Chrome_Chat_States`). Its outer horizontal inset matches the transcript and composer (`Spacing.xl` on macOS) without a heavy outer wrapper box. While unfocused with pending entries and no removals, macOS collapses the queue into a single dashed capsule outbox strip (with a stepped peek edge underneath when more than one draft waits) that expands into focus when clicked. When focused, empty, or holding removed entries, a lightweight header (`"Queued"` and summary on the left, quiet clickable hints on the right) sits above rounded `Radius.xl` dashed draft cards.

| Part | Token | macOS | TUI |
|---|---|---|---|
| Horizontal inset from pane | `xl` | 16 pt from pane edges | 1 column inside the agent body margin |
| Collapsed outbox strip | `Capsule`, `lg` + `hairline` H, `sm` V | `editorBg` fill, 1 pt dashed border (`[4, 3]`), 14 by 6 pt padding, `clock` icon, single-line preview, `+N queued` pill, and 24 pt controls | compact rows |
| Collapsed peek edge | `xl` + `hairline` inset, `md` + `sm` corner | 5 pt tall bottom-rounded strip below the capsule when `count > 1` | none |
| Expanded card spacing and shape | `sm` gap, `Radius.xl` | 6 pt between cards, 12 pt rounded cards (`lg` + `hairline` H by `md` V padding) | 1 row per item |
| Container maximum height | frame | `min(260, spareHeight * 0.55)` | `min(budget - composer, max(budget / 2, 2))` |
| Header title and summary | `small` | `clock` icon, semibold title (`md` gap to summary), both in muted ink | `emphasis` bold title, `body` muted summary |
| Header hints | `xs` inside, `md` between | inline clickable `small` hints (accent key + muted label), wrapping via `TasksActionFlow` | `xs` inside each hint, `xl` between hints |
| Preview text | `emphasis` | 13 pt (`xs` line spacing), with monospaced `agentCodeBg` inset for multi-line/indented code | normal |
| More lines and attachment chips | `body` / `small` | 12 pt `+N more lines` in accent; `small` capsule attachment chips (`hairline` by `md` padding) | normal (`+ attachments` / `N more lines` when selected) |
| Row action controls | frame | 24 pt `Radius.md` `Send` button on selected row (`24x24` `↑` circle otherwise), plus borderless `24x24` `✎` and `×` (`xs` apart) | hints in header |
| Selection treatment | `accent` | 1 pt solid `accent` border on a ~10% `accent` tint (`1 pt` dashed border otherwise) | accent `›` marker on `AccentWash` |

The ordinal is muted, and the removal note uses `small` on macOS and `body` in the TUI in the secondary text colour. Selected cards keep their text, chips, and action icons in normal readable colours in both light and dark themes rather than inverting to a solid foreground fill. When explicitly opened while empty, macOS renders a slim 1-line dashed capsule (`Nothing queued` with `q close`) instead of a tall empty box.

Keep the composer visible at the narrowest size. Fit what remains inside the queue's block and scroll its rows there. Do not grow the block with the number of messages. A hint with no selected row cannot act.

Record `queue.title`, `queue.summary`, `queue.hintKey`, `queue.hintLabel`, `queue.rowLabel`, `queue.rowPreview` and `queue.removedNote` from the displayed content. The layout audit checks that a focused queue's header parts are present and that title and summary share a row without overlapping.

## Section label with rule

Groups inside a menu, a hover or a long list.

| Part | Token | macOS | TUI |
|---|---|---|---|
| Label | `caption` semibold, Title Case | 10 pt, secondary colour | faint |
| Label to rule | `md` | 8 pt | 1 column |
| Rule | `pixel` | 1 pt line in the quiet border colour, to the trailing inset | `─` in the quiet border colour, to the border |
| Space above the label | `xl` | 16 pt | 0 rows |
| Space below the label | `xs` | 4 pt | 0 rows |

## Decision bar

The top of the act menu and every surface where Minga asks a yes or no question. Two equal halves.

| Part | Token | macOS | TUI |
|---|---|---|---|
| Inset from the panel edge | `md` | 8 pt | 1 column |
| Gap between halves | `xs` | 4 pt | 1 column |
| Half corner | `Radius.md` | 6 pt | square |
| Half vertical padding | `md` | 8 pt | 0 rows |
| Key to label | `sm` | 6 pt | 1 column |
| Label to consequence | `hairline` | 2 pt | next row |
| Height | content | label plus consequence, at least 48 pt | at least 2 rows, wrap consequence as needed |

On macOS both cards share the same top edge, heading baseline and bottom shortcut baseline. The consequence starts below the heading and aligns with its text, not its key. The label uses `emphasis` (13 pt) semibold, and the key, consequence, and shortcut use `body` (12 pt) (`body` monospaced semibold for the key and shortcut, `body` regular for the consequence). The selected half uses a light tint and outline in the target's role. The TUI centers consequences and aligns headings and shortcuts to their own columns when both shortcuts fit. When space is tight, it centers both headings and omits both shortcuts. The TUI uses reverse video in the target's role. The no half is never preselected.

## Popover and menu

The act menu, the twist-head menu's successor, and any compact panel at a target.

| Part | Token | macOS | TUI |
|---|---|---|---|
| Corner | `Radius.lg` | 8 pt | rounded border |
| Edge colour | role | target's role colour on the leading edge | the border in the target's role colour |
| Header | frame metric | 28 pt minimum height with `lg` (12 pt) inset: `title` (14 pt) semibold target words; "› filter" right-aligned | in the top border |
| Header to first block | `md` | 8 pt | 0 rows |
| Row pitch | frame metric | 28 pt (`sm` 6 pt vertical padding) | 1 row |
| Row leading and trailing inset | `lg` | 12 pt | 1 column |
| Menu key column | fixed | widest key plus `md` | widest key plus 1 column |
| Label to direct key | `xl` minimum | 16 pt, direct key right-aligned | 2 columns, right-aligned |
| Width | content | 280 to 420 pt | 36 to 64 columns |
| Panel vertical padding | `xs` | 4 pt | 0 rows |

On macOS, action labels use `emphasis` (13 pt) medium, section headers use `small` (11 pt) semibold, and menu keys, direct keys, and descriptions use `body` (12 pt) (`body` semibold monospaced for keys and direct keys so single glyphs stay legible on non-Retina displays). In the TUI, labels use `body` and keys use `small`. The storyboard audit checks that the menu's text drew visible ink. Help sits in the bottom border in the TUI and is absent on macOS. The panel fits its content and stays within the viewport.

## Which-key panel

One full-width edge-to-edge docked tray anchored flush above the modeline.

| Part | Token | macOS | TUI |
|---|---|---|---|
| Corner | `Radius.lg` top, square bottom | 8 pt top corners, 0 pt bottom corners | rounded border |
| Margin from the window edges | `0` horizontal and above modeline | 0 pt sides, 0 pt above modeline (flush) | 0 columns, full width |
| Inset | `xl` horizontal, `lg` top, `xl` bottom | 16 pt internal horizontal (matching `StatusBarView.sideInset`), 12 pt top, 16 pt bottom | `lg` (1 column), 0 rows |
| Header band | frame metric | 40 pt tinted header band (surface bar on dark, translucent editor background on light, 1 pt bottom divider) with 24 pt `Radius.md` breadcrumb and action buttons | in the top border (`⌫ back`, `esc close` in the bottom border) |
| Column gap | `panel` | 24 pt with centered 1 pt vertical column divider | 3 columns |
| Group name to first entry | `sm` | 6 pt | 0 rows |
| Entry pitch | frame metric | 26 pt minimum full-row button height (`Radius.lg` 8 pt corners, 10 pt horizontal padding) with 6 pt (`sm`) spacing between rows (32 pt pitch) | 1 row |
| Entry key | `small` monospaced | Trailing bold monospaced key in `focus` on the right edge of the row (no nested keycap box) | plain key in `focus` |
| Icon to label | `md` | 12 pt (`body` regular centered in 18 pt box) icon to label, 8 pt gap (omit icon slot when a panel has no icons) | 1 column, in a fixed key column |
| Label to ⌘ equivalent, count, or key | `md` minimum | 8 pt minimum, right-aligned inside the row | 1 column |

On macOS, every entry row is a single full-row selectable button (`26 pt` tall, `Radius.lg` 8 pt corners per the explicit full-width row exception in [`style_guide.md`](https://github.com/getminga/minga/blob/main/docs/design/style_guide.md#explicit-shape-exceptions), `10 pt` inner horizontal padding, subtle resting fill and 1 pt hairline border, `focus`-tinted hover fill). Semantic icons on macOS are 12 pt SF Symbols (`body` regular centered in an 18 pt wide slot) authored by the BEAM, tinted in the `needs_you`, `group`, or `text_muted` role. Leaves use `emphasis` (13 pt) on macOS (`body` in the TUI); groups keep their name in primary foreground with a `9 pt` semibold `chevron.right` SF Symbol tinted in the `group` role on macOS (`group` colour role and `›` on the TUI). Group names use `small` (11 pt) semibold uppercase tracked (`0.6`) in the secondary colour; live counts use `body` (12 pt) on macOS (`caption` in the TUI) with a 6 pt haloed `needs_you` status dot beside needs-you counts (without a duplicate `·`); `⌘` shortcut badges use `small` (11 pt) plain muted monospaced text inside the row; and entry keys use `small` (11 pt) semibold monospaced in `focus` right-aligned at the trailing edge of the row (`small` leading key in the TUI). On macOS, columns divide the full-width tray into a balanced 3-to-4-column grid with subtle 1 pt vertical dividers centered in the 24 pt column gaps, distributing smaller submenus evenly across columns. The panel's own keys (`⌫ back`, `esc close`) and breadcrumb buttons sit as 24 pt `Radius.md` buttons in the 40 pt header band on macOS and in the borders in the TUI. In the TUI, each column is as wide as its longest entry, and columns that do not fit side by side wrap onto a second band under their own group names, truncating labels with `…` only when even that does not fit.

## Modeline segments

| Part | Token | macOS | TUI |
|---|---|---|---|
| Height | frame metric | 32 pt | 1 row |
| Leading and trailing inset | `xl` | 16 pt, clear of the window's rounded corners | 1 column |
| Gap between segments | `md` | 8 pt | 1 column |
| Icon or state mark | `body` box | 12 pt box; the state mark is 10 pt inside it | the state glyph, or `E` and `W`; other icons are not drawn |
| Icon to words | `sm` | 6 pt | 1 column |
| Words to detail | `sm` | 6 pt | 1 column |
| Mode pill padding | `sm` horizontal, `hairline` vertical | 6 pt, 2 pt | 1 column each side, 0 rows |
| Mode pill corner | `Radius.sm` | 4 pt | square, reverse video |
| Icon-only button min width | `ModelineMetrics.iconButtonMinWidth` (`panel`) | 24 pt (matches `24 pt` control hit target) | 1 cell |
| Hit area | row pitch | the modeline's full height, 32 pt | the segment's cells |

The modeline height is a frame metric owned by the status bar. Only the `Mode` pill (`body` `12 pt` semibold) carries a filled background at rest; every other segment sits flat and borderless on `surface_bar` with a `text` 8% hover wash. Primary surface text (when `pane_header_active? == false`, such as `*minga-queue*`, prompts, modals, Onboarding `Welcome`, focused drawers, and the TUI) uses `emphasis` (`13 pt`) semibold. Every other word uses `body` (`12 pt`) in neutral `text` or `text_muted`, while semantic role colours tint only the `10-12 pt` mark or icon (with `needs_you` in `body` semibold `text` paired with the `needs_you` halo dot, clearing 6.57:1 on Catppuccin Latte). The bar is set apart from the editor by its surface fill, with no rule above it. The left cluster starts at the leading inset and the right cluster (Nodes fallback on `Frame::Desktop`, MCP icon, filetype, position) is right-aligned at the trailing inset. Truncation and `has_header_bar` deduplication follow [surfaces.md](surfaces.md#modeline) and never changes the gaps.

Every item except the mode pill, the position and the plain LSP starting and running labels has an icon before its words, so it can be told apart at a glance: a state's mark for needs-you and Minga, and otherwise the icon the BEAM names (a document for the file, a pencil for Minga's edit, a branch for git, a cross and a triangle for errors and warnings, a failure octagon or warning triangle for grouped `N notices`, a server rack for Connected Nodes, a plug for MCP, a package box for extensions installing, code brackets for the filetype). Marks take their semantic role colour while words stay neutral `text` / `text_muted` so busy bars stay calm and legible on light themes.

| Item | Reads |
|---|---|
| Surface label (`pane_header_active? == false` only) | `server.ex` then its folder `lib/minga/mcp` in the detail colour, with `●` after the name when unsaved; or `*minga-queue*`, prompt/modal title, or `Welcome` |
| Minga's edit | `Minga's edit 1 of 2` |
| Git | the branch, `main`; the count of changed lines is in its tooltip |
| Agents (`has_header_bar == false`, plus compact protected `needs_you` whenever `headerBar.agents` is hidden below `240 pt`) | session-wide top-level conversation counts at uniform 12 pt: `1 needs you`, `2 working`, `1 failed`, `1 waiting`, or `3 to review` when nothing is in flight and unreviewed files remain; absent when all agents are idle and settled |
| Diagnostics | the error icon and count, then the warning icon and count |
| System notices (2+ active) | `2 notices` (`failure` octagon + `drop: 0` if any failure is inside, else `warning` triangle + inherited drop rank); unfolds inside `SPC h m` |
| Installing (single) | `Installing 3 extensions` or `Installing 1 extension`, and `Installing 3` when the window narrows; absent while nothing installs |
| Connected Nodes (`has_header_bar == false` only) | `[server] N` when `N > 0` or degraded; absent at `0` healthy nodes |
| MCP (`:mcp_server` only) | compact `24 pt` outline plug icon in `done` role on GUI (tooltip + popover); `MCP on · 1 client` / `MCP on · no clients` in the TUI |
| MCP control (`:mcp_commands` on) | distinct filled/warning plug icon in `warning` role (never `needs_you`) + explicit `MCP control` words (`drop: 0`, protected prefix); opens `popover.mcp` |
| Position | `Ln 240, Col 31` |

The terminal uses the same words; it draws the folder in the faint text colour.

## Prompt and minibuffer

The command line, confirmations, and the query row of a picker.

| Part | Token | macOS | TUI |
|---|---|---|---|
| Input bar height | frame metric | 32 pt, aligned with the modeline | 1 row |
| Candidate row and new-task control bar height | frame metric | 25 pt popup picker row (48 pt stacked popup picker row; 24 pt popup section header; 28 pt minibuffer/new-task bar; 32 pt switcher drawer row) | 1 row |
| Leading inset | `lg` (minibuffer and centered picker) / `xl` (switcher drawer) | 12 pt (minibuffer and centered picker) / 16 pt (switcher drawer) | 1 column |
| Prompt label to query | `md` | 8 pt | 1 column |
| Popup panel corner | `ConversationMetrics.cardRadius` | 10 pt | rounded border |
| Chip padding | `sm` horizontal, `hairline` vertical | 6 pt, 2 pt | 0 columns; the key is a reverse-video cell |
| Chip corner | `Radius.sm` | 4 pt | square |
| Key to label inside a chip | `xs` | 4 pt | 1 column |
| Chip to chip | `xl` | 16 pt | 2 columns |
| Query row to results | `xs` | 4 pt | 0 rows |

On macOS the minibuffer prompt label (`emphasis` 13 pt semibold), input text (`emphasis` 13 pt monospaced), and candidate labels (`emphasis` 13 pt monospaced) sit above `body` (12 pt) candidate descriptions, shortcut annotations, `newTaskControls` context and actions, and candidate counts. Centered popup pickers (`PickerOverlay`) use a `740 pt` max width, `8 pt` panel corners (`Radius.lg`), `surface` body fill, `34 pt` `surface_bar` query header with a persistent `body` (`12 pt`) semibold `text_muted` title, `1 pt` vertical divider, `emphasis` (`13 pt`) query field, and trailing tabular count, `24 pt` uppercase tracked section headers with a trailing `1 pt` hairline, `25 pt` single-line rows (`48 pt` when stacking a status chip and description) with a `12%` `focus` selection wash and `3 pt` flush-left `focus` edge bar, `12 pt` (`lg`) horizontal insets, and a `26 pt` `surface_bar` footer bar with unboxed `focus` keys and `text_muted` verbs. In `Commands`, rows align three rails: description (`flex-1`), monospaced command identifier with a leading colon (`185 pt` desktop / `165 pt` narrow, `body` 12 pt monospaced), and unboxed left-aligned `focus` shortcut (`74 pt`). The Switcher bottom drawer uses the shared `ListDrawerMetrics` scale (`42 pt` tinted header, `16 pt` horizontal insets, `24 pt` `Radius.md` header action buttons with plain trailing monospaced keys and no keycap backdrops, `32 pt` minimum row height with `2 pt` inter-row gaps, `emphasis` 13 pt file names, and `body` 12 pt directory details). In the TUI the prompt label uses `body` semibold and the query uses `body`. Picker results are list rows.

When the selected picker row reports an error, the terminal wraps its explanation above the ordinary key hints, leaving room for the selected row and its section headers. If the explanation is taller than the available space, the footer pages it with `⇧↑` and `⇧↓` or the clickable previous and next controls. Paging changes only the reading position, not the selected model or item fit. A current-value mark keeps its column across the whole offered list, including when the marked row scrolls out of view.

## Inline attachment

An image marker, a collapsed multi-line paste, or a locked file mention in a composer draft, drawn where it sits as an icon and label: `󰋩 [Image 1]` for an image, `󰆏 [pasted 12 lines]` for a collapsed paste, `󰈔  lib/minga/buffer/author.ex` for a locked file mention. An image marker or locked file mention is one character in the text, so motions, operators, undo and Visual selections take it whole ([surfaces.md](surfaces.md#conversation-and-composer)); a locked file mention expands back to `@path` on send so the file is read freshly rather than snapshotted early. A collapsed paste keeps its `\0PASTE:N` whole-line placeholder in the buffer so `Tab` expands and collapses it and saved drafts restore without migration, while its display projection and Visual selection treat it as one whole object. The board is `Composer_Image`. All three are measured in cells, because the BEAM lays them out in the composer's text.

| Part | Token | macOS | TUI |
|---|---|---|---|
| Icon to label | one cell | one cell | 1 column |
| Label | `[Image N]`, `[pasted N lines]`, or the relative file path | the cells of the label | the columns of the label |
| Tint | the fold capsule's | the capsule's background behind the icon and label | the capsule's background on every cell |
| Wrapping | never split | the whole object moves to the next row | the whole object moves to the next row |

The icon and label use the fold capsule's colours (`Theme.fold_summary_colors`), so attached images, collapsed pastes, and locked file mentions share one consistent object style and do not read as typed text. A cursor on an object or a selection that touches it colours all of its cells. An image marker whose image is unknown, from an old register, is drawn as `�` and is left out when the message is sent. On macOS and GTK, all three kinds draw as capsules over exactly their label's cells: the fold capsule's tint, a 2-cell icon slot (`photo` or a square thumbnail on macOS and `image-x-generic-symbolic` on GTK for images; `doc.on.clipboard` on macOS and `edit-paste-symbolic` on GTK for collapsed pastes; `doc.text` on macOS and `text-x-generic-symbolic` on GTK for locked file mentions) and the caption ("Image N", "pasted N lines", or the project-relative file path) in the composer font, with one padding cell on each side so each wraps identically to the terminal's label. A Normal-mode cursor on a capsule fills the whole capsule with the cursor colour, and a Visual selection fills it with the selection colour. Hovering lightens a capsule; on an image capsule it also shows the pointing hand and turns the icon slot into × in the same 2 cells, on a locked file-mention capsule it turns the icon slot into × (showing the pointing hand over the remove slot, with no thumbnail or image preview popover), while a paste capsule keeps its paste icon and expands or collapses with `Tab`. A capsule that appears after a drop, paste, or lock fades in over 160 ms on macOS, except with Reduce Motion. VoiceOver reads an image marker as "Image 2, shot.png, PNG, 412 kilobytes" with Open and Remove actions, a locked file mention as "File mention: lib/minga/buffer/author.ex" with a Remove action, and a collapsed paste as "Pasted 12 lines".

## Empty state

Every empty state and every notice with actions, as listed in [surfaces.md](surfaces.md#empty-states-and-notices-with-actions).

| Part | Token | macOS | TUI |
|---|---|---|---|
| Inset from the panel | `panel` | 24 pt | 3 columns, 1 row |
| Trailing inset of the text and action labels | `lg` | 12 pt | 1 column |
| Glyph to title | `sm` | 6 pt | 1 column |
| Title to why line | `xs` | 4 pt | 0 rows |
| Why line to action list | `xxl` | 20 pt | 1 row |
| Action pitch | row pitch | 24 pt | 1 row |
| Action key column | fixed | widest key plus `lg` | widest key plus 1 column |

The title uses `emphasis` semibold; the why line uses `body` in the secondary colour; action keys use `Typography.monospacedSmall` in the accent colour; labels use `body`. The first action is preselected with a list-row selection.
In the macOS Agents drawer, the selected action uses the panel foreground for both key and label on a softer selection fill to keep both readable.

## Home (*home*)

The resting launch hub outside a project (`start.empty`, `start.empty.cua`, `start.empty.composer`, `start.empty.fresh`, `start.empty.no_provider`), inside a project (`start.open_dir.home`, `start.open_dir.home.cua`), in a plain directory without project markers (`start.open_dir.not_project`), and the window-level `New project` dialog (`start.new_project`). Boards: `Chrome_Home` and `Chrome_Home_Dialog`. On macOS, frame metrics live in `HomeMetrics` (`ChromeTokens.swift`).

Every colour maps strictly to shipping [themes.md](themes.md) roles: canvas uses `surface`; card body uses plain `surface` with a `border` hairline (no tint formula, keeping `text_muted` at 4.53:1 in Frappé, 4.77:1 in AstroDark, and 5.53:1 in Latte at 11 pt); card header and footer, composer, and code blocks use `surface_bar`; primary text uses `text`; secondary text, paths, timestamps, and muted shortcuts use `text_muted`; and states and accents use `focus`, `minga`, `done`, `needs_you`, `warning`, `failure`, `info`, `waiting`, `group`, and `border`.

| Part | Token | macOS | TUI |
|---|---|---|---|
| Resting max width | `HomeMetrics.maxWidth` | `1100 pt` centered inside the pane | full width |
| Two-column ratio and gap | `HomeMetrics.columnLeadingRatio` / `columnTrailingRatio` / `columnGap` | `7:5` (`grid-template-columns: 7fr 5fr`) with `20 pt` gap | single column |
| Collapse breakpoint | `HomeMetrics.collapseWidth` | `840 pt` **Home-pane** width (not window width) collapses to stacked layout while keeping `All sessions` in the `36 pt` footer | single column |
| Card corner radius | `Radius.xl` (`HomeMetrics.cardRadius`) | `12 pt`, plain `surface` body with `border` hairline | rounded border |
| Card header and footer height | `HomeMetrics.cardHeaderHeight` / `cardFooterHeight` | `36 pt`, `surface_bar` fill with `border` hairline | top and bottom border rows |
| Row icon well | `HomeMetrics.rowWellSize` | `28 × 28 pt`, `Radius.md` (`6 pt`), monochrome icon in `text_muted` | 1–2 columns |
| Project Home hero icon well | `HomeMetrics.heroWellSize` | `36 × 36 pt`, `Radius.md` (`6 pt`), monochrome icon in `text_muted` | 1–2 columns |
| `Recent chats` min height | `HomeMetrics.chatsMinHeight` | `420 pt` on both Outside Home and Project Home | remaining rows |
| Leading focus and attention bar | `HomeMetrics.leadingBarWidth` | `3 pt` flush leading bar (`focus` when selected, `needs_you` on attention rows) | `▌` in column 0 |
| Composer padding | `HomeMetrics.composerPadding*` | `14 pt` top, `16 pt` right, `6 pt` bottom, `16 pt` left; `24 pt` circular Send button | bordered prompt |
| Composer auto-grow | `HomeMetrics.composerMinLines` / `composerMaxLines` | `2` to `6` lines (`~58 pt` to `~142 pt`), then scrolls inside itself | `2` to `6` rows |
| Composer image attachment | `Radius.md`, `Spacing.sm`, `Typography.body` | Removable filename chip between the writing area and controls, with a photo icon, a `24 pt` remove button, and middle truncation for long names. Chips wrap within the composer. | not shown |
| Composer target badge | `Radius.sm` | `24 pt` tall (`4 pt` radius), dashed `border` for `Scratch`, subtle `focus` for projects | `[Scratch]` / `[project]` |
| Quick action strip | `HomeMetrics.actionHeight` | `28 pt` tall `Radius.md` (`6 pt`) buttons wrapping cleanly at `840 pt` pane width | inline key hints |
| `New project` dialog | `HomeMetrics.dialogMaxWidth` / `dialogHeaderHeight` | Window-level `MingaEditor.State.ModalOverlay`, `560 pt` max width, `40 pt` `surface_bar` header, `12 pt` radius, `16 pt` body padding, `28 pt` compact primary button | centered popup |
| CUA modifier spacing | `HomeMetrics.modifierGap` | `2 pt` gap between stacked modifier glyphs (`⇧ ⌘ N` on macOS, `⌃ ⇧ N` on Linux with zero `⌘` glyphs) | plain ASCII/glyphs |
| Motion | Reduce Motion | Static orbit ring SVG when spinning state marks appear with Reduce Motion enabled | static glyph |

## Onboarding (Servus.)

First-run setup wizard covering the 2-step Slice 1 shell (`start.onboarding.keys`, `start.onboarding.appearance`) and the full 5-step shell (`start.onboarding.ai`, `start.onboarding.integrations`, `start.onboarding.extras`). Boards: `Chrome_Onboarding_Core` and `Chrome_Onboarding_Full`. On macOS, frame metrics live in `OnboardingMetrics`.

Colours follow the exact same shipping [themes.md](themes.md) role mapping as [Home (*home*)](#home-home): plain `surface` card body with `border` hairline, `surface_bar` card headers/footers and `config.exs` code block, `text` primary, `text_muted` secondary, and state/accent roles (`focus`, `minga`, `done`, `needs_you`, `warning`, `failure`, `info`, `waiting`, `group`, `border`).

| Part | Token | macOS | TUI |
|---|---|---|---|
| Wizard max width | `OnboardingMetrics.maxWidth` | `1080 pt` centered inside the pane | full width |
| Stepper and content grid | `OnboardingMetrics.columnLeadingRatio` / `columnTrailingRatio` / `columnGap` | `7:5` content split with `20 pt` gap; single column below `840 pt` | single column |
| Step card opacity ladder | `OnboardingMetrics.stepOpacity*` | `100%` current, `76%` completed, `36%` future | normal / faint |
| Card corner radius | `Radius.xl` (`OnboardingMetrics.cardRadius`) | `12 pt`, plain `surface` body with `border` hairline | rounded border |
| Header and code block header | `OnboardingMetrics.headerHeight` | `36 pt`, `surface_bar` fill with `border` hairline | top border row |
| Segmented controls | `OnboardingMetrics.segmentedHeight` | Flush edge-to-edge `28 pt` standard (`12 pt` label), `24 pt` compact (`11 pt` label), `Radius.md` (`6 pt`) | bracketed options |
| Font zoom hint | macOS only | `⌘+ and ⌘- zoom live anytime` on Step 2 (macOS only; omitted on Linux) | omitted |
| Action buttons | `OnboardingMetrics.buttonHeight` | `32 pt` primary (`Finish ↩`, `Next`), `28 pt` secondary, `24 pt` compact toggle, `Radius.md` (`6 pt`) | `[key] label` |
| CUA modifier spacing | `OnboardingMetrics.modifierGap` | `2 pt` gap between macOS modifier glyphs; Linux uses `⌃` with zero `⌘` glyphs | plain ASCII/glyphs |
| Motion | Reduce Motion | Static orbit rings for OAuth waiting, gateway verifying, and `ON FINISH` running/background tasks | static glyph |

## Fold summary

The tail of a closed fold's header row: a capsule that stands for the hidden lines, then the fold's closing word when it has one; a decoration fold's row is the capsule and how many lines it hides (see [marks.md](marks.md#folds)). All are measured in cells because the BEAM lays them out in the row's text.

| Part | Token | macOS | TUI |
|---|---|---|---|
| Line text to capsule | one cell | one unpainted cell | 1 column |
| Capsule padding | one cell each side of the ellipsis | one cell each side | 1 column each side |
| Capsule height | text line | 0.62 of a text line, centred on the row | 1 row |
| Capsule corner | fully round | half the capsule's height | square, a tinted block |
| Capsule to closer, or to a decoration fold's count | one cell | one unpainted cell | 1 column |

The ellipsis is primary text on the capsule's tint; the count is `text_muted` text on the editor background.

Record `editor.foldCapsule` (the ellipsis on the capsule's tint), `editor.foldCloser` (the cells of the fold's closing word, when the header keeps one) and `editor.foldCount` (the count's cells over the row, on a decoration fold only). A fold whose last line closes it, with a closing delimiter or a closing word such as `end`, keeps that word after the capsule. `editor.foldCount` applies to decoration folds only, because a window fold's line, closer and line numbers already say what it hides, while a decoration fold's row has no other text ([Marks, Folds](marks.md#folds)). Both frontends mark a decoration fold's capsule with `fold: decoration`, found as a capsule that starts its row. Metal draws all three, so on macOS the renderer reports their frames with the frame's other presented geometry, and the storyboard export samples the ellipsis in the capsule's middle cell, clear of the round ends. Both frontends find the capsule as the tinted span that holds the row's last `⋯`, the count as the last span when its text is a count, and the closer as the spans between them. The layout audit checks that any frame whose fold header row tags a capsule, a closer or a count shows the capsule (a frame with no fold header row is not judged), that a decoration fold's capsule has its count after it on its row and a window fold's capsule has none, that the capsule stays within its row on macOS, and on macOS that the capsule and the count drew visible ink. In the TUI a tail cut by the pane edge is not found in the cells, so it is a missing part; macOS reports frames already clipped to the pane and has no clip rule yet.

## Notice

Routine notices live in the echo line on both frontends. A failure is an [error card](#error-card) instead, and a problem that lasts also keeps a persistent modeline segment (see [surfaces.md](surfaces.md#errors-and-notices)).

| Part | Token | macOS | TUI |
|---|---|---|---|
| Leading inset | `sm` | 6 pt | 1 column |
| Message to first action | `md` around a `·` | 8 pt each side | 1 column each side |
| Echo lane to adjacent modeline cluster | `xl` | 16 pt | 2 columns |
| Action to action | `md` around a `·` | 8 pt each side | 1 column each side |
| Key to its action word | `xs` | 4 pt | 1 column |

The message uses `body`; keys use `Typography.monospacedSmall` in the accent colour; action words use `body` in the chrome text colour (78% on macOS), because the next step is what the notice is for. Only the `·` separators are muted. A notice with next steps may take up to three quarters of the modeline, so droppable segments give way to it. When space runs out, the steps drop their words first and then the explanation shortens with an ellipsis in the middle, retaining the outcome and its qualifier alongside the complete keys in their original order. Click the explanation to inspect the full notice and its next steps. When even the complete keys cannot fit, `Actions…` opens the same inspection. Reserve this smallest complete recovery control before fitting essential segments, so hidden facts remain accessible through More. If More and Actions… cannot share the row with mode and attention, one More opens the complete modeline with an explicit entry for the exact notice and its next steps.
The echo lane starts at its leading edge, just after the retained left modeline cluster and its wider boundary gap. It does not center a short notice in spare width. The right cluster stays trailing-aligned; no extra row is reserved. In the TUI, a boundary gap is only needed beside a retained cluster, and a clipped plain notice can use the extra cell of the trailing gap. When the minimum recovery control would otherwise not fit, ordinary chip spacing takes precedence over the wider gap.

## Error card

A failure that waits for you, at the bottom right of the window. The rules for which errors get one are in [surfaces.md](surfaces.md#errors-and-notices).

**The card from #5792 on** (`Batch12_errors_extension_install_failed`) is the error card anatomy going forward. It has three parts: the title row (the Failed mark in an 18 × 14 pt slot, the title in `emphasis` semibold, ✕ at the trailing end), one reason line in `body` secondary text aligned with the title, and a footer row under a 1 pt rule. The footer holds the actions as `Radius.md` buttons, right-aligned on one row: each button is 24 pt tall with 6 pt corners, tinted with the accent at 14%, its label `small` medium in the accent colour, `md` (8 pt) before a plain trailing shortcut that shows `SPC !` and the action's letter in `small` monospaced muted text with no keycap backdrop. Buttons sit `sm` (6 pt) apart, and the footer is inset `lg` (12 pt). There is no source and time line and no Messages button; clicking the card opens Messages. With the short keys, three actions fit on one row at 360 pt. The width, corner, edge colour, placement and stacking in the table below still apply.

The language server and config cards (`Batch3_errors_notice`, `Batch3_errors_lsp_failed`, `Batch3_errors_config_error`) still ship the older layout that the table and paragraph below describe, until they move to this one.

| Part | Token | macOS | TUI |
|---|---|---|---|
| Corner | `Radius.lg` | 8 pt | rounded border |
| Edge colour | role | the failed colour at 58% on a 1 pt border | the border in the failed colour |
| Width | fixed | 360 pt | 72 columns; the window width less 1 column when narrower |
| Trailing inset from the window edge | `xl` | 16 pt | 1 column |
| Gap above the modeline or an open bottom drawer | `md` | 8 pt | 0 rows |
| Inset | `lg` | 12 pt | 1 column |
| Failed mark to title | `md` | 8 pt | 1 column |
| Title to source and time | `hairline` | 2 pt, on the next line | in the top border, right-aligned before `x` |
| Header to body, body to actions | `md` | 8 pt | 0 rows |
| Action to action | `sm` | 6 pt, wrapping to a new row | 1 column around a `·`, wrapping to a new row |
| Label to its key | `xs` | 4 pt | 1 column |
| Card to card | `md` | 8 pt | one card only |

The title uses `emphasis` semibold, with the repeat count (`×3`) after it in `small` monospaced secondary text. The source and time use `caption`. The body uses `body` and wraps. Each action is a button tinted with the accent at 14% on `Radius.md`, its label `small` medium in the accent colour and its key `Typography.monospacedSmall` in the muted colour with no keycap backdrop; in the TUI the label is bold accent text and the key muted. The Failed mark is the same glyph as the modeline's failed segment ([marks.md](marks.md)), never a platform symbol. The dismiss ✕ (`x` in the TUI) sits at the trailing end of the title row. Hovering the card on macOS lightens its background one step and shows "Open in Messages `SPC b m`" beside it. "+N more · `SPC b m`" is a `caption` pill above the stack on macOS and sits in the card's bottom border in the TUI.

## Hover popover

`K` and the pointer resting on a target.

| Part | Token | macOS | TUI |
|---|---|---|---|
| Corner | `Radius.lg` | 8 pt | rounded border |
| Inset | `lg` horizontal, `md` vertical | 12 pt, 8 pt | 1 column, 0 rows |
| Offset from the target line | `xs` | 4 pt, never over the cursor line | the next free row, never over the cursor line |
| Between sections | `pixel` rule with `md` above and below | 1 pt rule, 8 pt each side | a `─` row |
| Maximum size | frame | 480 by 320 pt, then scrolling | 72 columns by 12 rows, then scrolling |
| Footer | `body` | actions right-aligned, `lg` apart | in the bottom border, 3 columns apart |
| Label to its key | `xs` | 4 pt | 1 column |

The footer row lists the hover's actions, for example "Open agent `↩`" and "Actions `g.`". Each action is a verb label followed by its key, the way menus show their shortcuts on the right. The label is what you click: it uses the accent colour, and on macOS it takes a hover highlight and the pointing-hand cursor. The key is a plain glyph, never a boxed keycap, in `body` monospace and the secondary colour on macOS, dimmed in the TUI; an action that no key runs shows only its label ("Open location"). A click on the label runs the same action as its key on both frontends. In the TUI an action that does not fit the bottom border is left out whole.

An unfocused hover with more documentation on macOS includes **Focus `K`** before **Actions `g.`**. The control disappears after it reveals the full documentation. It does not change the hit targets inside the documentation.

The focused code hover keeps its scroll and link-navigation guidance visible above the scrolling document (`body`, 12 pt). Copy `y` and Close `q/Esc` are clickable footer actions; Tab and Return are only named when the document actually contains links. A short attribution card fits the longer of its document and its footer, bounded by the same maximum width as a documentation card.

The section order is diagnostic, signature, docs, attribution, as in [surfaces.md](surfaces.md#hover). On macOS, headings, prose, and attribution use `emphasis` (13 pt, with `title` 14 pt and `heading` 16 pt for top-level markdown headings), code uses `body` (12 pt) monospaced, and focused scroll guidance and footer actions/keys use `body` (12 pt). Pointer tooltips in the TUI normally go to the echo line.

On a narrow terminal, optional modeline segments can give way to a full hover hint. If the complete explanation still does not fit, the compact labels can replace essential labels, but every fact remains visible, and the pointer must still sit on the segment it explains. If the hint cannot fit, the echo area names Inspect modeline or its active key where there is room. The More control and `SPC h m` open the existing focused hover document, with its normal placement, focus, scrolling and hit containment. The document wraps long labels and keys without cutting them. Actionable facts are underlined, and the selected fact is bold across its continuations; Tab selects one fact, Enter or a click runs it. There is no action footer in this document, so even a one-row body remains usable. No separate modeline overlay paints on pointer motion.
The same wider gap separates a pointer explanation from adjacent facts. The hint uses only the existing echo lane; Escape or moving the pointer away restores the resting row.

The macOS card uses a border without a shadow, so it does not darken the text outside the card. Documentation and footer actions use the popup's text colour; links and actions are underlined.

On macOS the documentation is one selectable native text area. A selection can cross styles, links and lines; selecting link text does not activate the link.

## The layout audit

`design/tools/storyboard/audit.py` measures every rendered storyboard scenario against this file. [The local Storyboard check](storyboard.md#run-storyboard-on-a-mac) fails when the audit finds a violation without an exception. The audit reads shared native measurements from `docs/design_tokens.toml`, macOS-only measurements from Swift, and the minimum clickable row pitch from this file.

What it measures, per frontend, theme and size:

| Rule | macOS | TUI |
|---|---|---|
| Grid alignment: insets, gaps and row pitch equal their token | frames of the views tagged with `anatomyPart` | cell positions of the parts, found in the grid by the text the semantic model gave them |
| One leading edge per key column; one baseline per row | within 0.5 pt, baselines from the font's ascender | exact, in cells |
| Nothing clips; truncated text ends in `…` | a part outside its container | a label shown as a prefix without `…` |
| Hit targets at least one row pitch tall | the modeline and its controls | not applicable |
| Every part the semantic model shows is found | not applicable (the view reports its own frame) | a which-key panel or entry not found in the cells is a finding; an essential modeline segment is found either as a whole chip or behind a visible More control |
| The same part measures the same everywhere | across scenarios at one theme and size | the same |

Parts measured today: the which-key panel and its entries, and the modeline with its segments and controls. A closed fold's capsule and count are measured once a built storyboard scenario shows a fold; none does yet. A surface ticket that builds a part tags it on macOS (`.anatomyPart`), teaches the TUI locator in `go/tui/internal/ui/storyboard_parts_test.go` to find it by its semantic text, and adds its rules to the audit. The local check runs the audit after drawing both frontends.

**Exceptions.** A violation that a later ticket fixes is listed in `test/storyboard/audit_exceptions.toml` with its scenarios, frontend, part, rule, reason and the issue that removes it. Every listed scenario that no longer matches a finding fails the audit, so the list only shrinks.

## Changing a measurement

1. Change the token or the part here first, with the intent.
2. For a shared native measurement, edit `docs/design_tokens.toml` and run `mix codegen` to refresh the Swift and GTK declarations. Keep measurements specific to one frontend in that frontend.
3. Run `scripts/check_storyboard` on a Mac. Inspect the affected frames and include the audit result and visible changes in the pull request.
