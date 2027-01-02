# Semantic UI Protocol Specification

The file tree, pickers, status bar and agent conversation look and behave the same in the macOS app and in the terminal. That is because the editor core sends each frontend a description of what to show (which rows, what is selected), and the frontend draws it in its own native way. This page specifies those descriptions. It is for people building or debugging a frontend; you do not need it to use or configure Minga.

This document specifies Minga's structured Semantic UI protocol for frontend-visible chrome and editor surfaces. It covers the wire format historically named `GUI` chrome opcodes, the `gui_action` input opcode, theme color slots, and the behavioral contract a semantic frontend must satisfy.

The `GUI_*` opcode and module names are historical wire names from the Swift frontend. They are not a statement that only native GUI clients may consume the contract. GUI, terminal, web, and future clients should consume the same Semantic UI models when their capabilities say they support them.

For the cell-grid rendering protocol (draw_text, set_cursor, clear, etc.), see [PROTOCOL.md](PROTOCOL.md). Cell-grid commands are not the shared UI extension point. They remain only for legacy terminal rendering and explicitly tracked compatibility work. New shared UI must be added as Semantic UI.

## Architecture Overview

Minga's rendering pipeline produces two categories of output:

1. **Legacy cell-grid commands** (opcodes 0x10-0x1B): draw_text, set_cursor, clear, batch_end, etc. These paint terminal-shaped content for legacy paths and temporary compatibility boundaries. They must not be used for new shared chrome.

2. **Semantic UI commands** (opcodes 0x70+): structured data for chrome and editor surfaces (file tree sidebar, status bar, bottom panel, which-key popup, cursorline, gutter, buffer window content, agent surfaces, etc.). Semantic-capable frontends render these models using their own surface primitives.

Both categories may appear within the same render cycle while compatibility remains. New product UI should be represented by Semantic UI. Non-semantic shared UI frontend work is stale scope unless a ticket explicitly deletes old support or narrows a temporary compatibility boundary.

## Capability Negotiation

When a frontend sends the `ready` event (opcode 0x03), it includes a capabilities payload:

```
ready: opcode(1) + width(2) + height(2) + caps_version(1) + caps_len(1) + caps_data
caps_data: frontend_type(1) + color_depth(1) + unicode_width(1) + image_support(1) + float_support(1) + text_rendering(1)
```

`width`/`height` are **content cells at the current presentation metrics**, not pixels. A native GUI computes rows-that-fit with a single floor where the pixels live (`rows = floor(content_pixels / (cell_height × line_spacing))`) and reports that in `ready` and every `resize` (0x02). The BEAM lays out in exactly those rows and performs no line-spacing arithmetic of its own. See the `0x02 resize` section in `PROTOCOL.md` and `docs/adr/0001-frontend-owns-row-fit.md`.

The `frontend_type` byte describes the rendering surface, not the product implementation:

| Value | Type | Description |
|-------|------|-------------|
| 0x00 | TUI | Terminal frontend |
| 0x01 | native_gui | Native desktop GUI frontend (SwiftUI, GTK4) |
| 0x02 | web | Web frontend (future) |

The `semantic_ui` capability decides whether a non-GUI frontend can consume Semantic UI opcodes. Native GUI frontends are expected to consume Semantic UI. Product behavior should adapt through capability helpers such as semantic UI support, text measurement, color depth, float support, image support, and surface type. It should not branch on Swift, Go, GTK, or another implementation identity.

## Semantic UI Opcodes (BEAM → Frontend)

Semantic UI opcodes start at 0x70. Older positional commands live in 0x70-0x8F, and newer forward-compatible commands live in 0x90+. Semantic buffer rendering and overlay opcodes start at 0x80. Frontends can classify an opcode as Semantic UI by checking `opcode >= 0x70`; existing code may still call this range "GUI" for compatibility.

### Forward-Compatible Opcodes (0x90+)

Most opcodes at 0x90 and above use a 16-bit length-prefixed envelope:

```
opcode(1) + payload_length(2, big-endian) + payload(payload_length)
```

This allows old frontends to skip unknown opcodes without crashing. When a frontend encounters an unrecognized opcode >= 0x90, it reads the 2-byte length, advances past the payload, and continues decoding the rest of the batch.

For known opcodes, the generated `command_size` uses the framing declared in the schema. For example, `0x80 gui_window_content` and `0x86 gui_agent_transcript` use 32-bit lengths, while `0x87 gui_request` uses a 16-bit length. An unknown opcode below 0x90 has no reliable size; stop decoding the batch. Known opcodes at or above 0x90 may also declare a wider envelope for payloads larger than 64 KB, as `clipboard_write` and `gui_file_tree` do.

The BEAM-side encoder must use a documented length-prefixed envelope for all new opcodes (0x90+). Currently defined 0x90+ opcodes:

| Opcode | Name | Description |
|--------|------|-------------|
| 0x90 | clipboard_write | Write text to the system clipboard. Uses a 32-bit payload length for content beyond 64KB. |
| 0x91 | gui_indent_guides | Indent guide positions per window |
| 0x92 | gui_line_spacing | Line spacing multiplier for the renderer |
| 0x93 | gui_file_tree | Semantic file tree rows for the native sidebar view. Uses a 32-bit payload length because expanded project trees can exceed 64KB. |
| 0x94 | gui_file_tree_selection | Lightweight file tree selection and focus update. |
| 0x95 | gui_cursor_animation | Cursor movement animation preference for GUI renderers. |
| 0xA3 | gui_extension_runtime | Generic frontend-extension runtime envelope. Uses a 32-bit payload length so extension-owned payloads can grow without changing the shared envelope. |
| 0xA6 | gui_completion_selection | Narrow completion selection and documentation update. |
| 0xA7 | gui_picker_selection | Narrow picker item selection update. |
| 0xA9 | gui_resident_semantics | Atomic absolute-rank semantics for retained editor rows. |
| 0xAA | gui_focus_owner | Authoritative keyboard responder and owning surface, changed frames and every keyframe. |
| 0xAB | gui_agent_help | Independent Agent Help groups. Uses a 32-bit payload length and remains available while Chat is hidden. |
| 0xB1 | gui_act_menu | Shared menu offer and its current filter, selection, and rows. |
| 0xB2 | gui_file_location_action | macOS-only effect, outside frame transactions. Reveals a path in Finder or opens a directory in Terminal after validating the exact file-tree offer. |
| 0xB6 | gui_task_review | The Review pane's structured task, file tree, actions and stable logical row mappings. |
| 0xB7 | gui_drop_result | The BEAM's answer to one `drop_files` or `drop_image_data` action: what happened to the drop and the sentence a screen reader speaks. |
| 0xB8 | gui_which_key_panel | Shows or hides the native which-key panel (`len32`), with BEAM-authored semantic icon names per entry. |
| 0xBB | gui_structured_list | Shared resident structured list surface for drawers, sidebars, strips, and chrome-anchored popovers (Diagnostics, Quickfix, Output, Install Output, Observatory, Edit Timeline, Git Status, Extension Sidebars, Remote Nodes Popover), with controls, banner, header hints, optional empty state, keep/replace/append retention, hierarchical rows, and semantic `chrome_anchor`. |
| 0xBC | gui_popover_card | Shared popover card surface for hover, signature help, float popups, extension panels, and MCP status popovers, with placement, sizing hints, actions, rich inline/block content, and semantic `chrome_anchor`. |
| 0xBD | gui_new_project_modal | Window-level New project modal (`ModalOverlay`) rendered over any surface, with live path preview, existing-git notice, submitting state, inline error guardrail, and creation steps. |
| 0xBE | gui_onboarding | `Servus.` first-run and `:setup` onboarding wizard with extensible ordered step list, live workflow preview, theme and font drafts, Step 3 AI and models state, shared Finish result, Step 4 Integrations state, Step 5 Extras and `ON FINISH` checklist rows, `ConfigPreviewLine`, macOS-only `font_zoom_hint`, and inline `save_error`. |
| 0xBF | asset_put | One chunk (at most 256 KiB) of a content-addressed binary asset identified by `sha256` (`len32`), carrying `sha256`, `total_bytes`, `offset`, `media_type`, and raw `data` bytes (#5298, #5300; consumed by macOS and Linux GTK). |
| 0xC0 | asset_release | Releases a content-addressed binary asset from frontend caches when no live row references its `sha256` (`len16`, #5298, #5300; consumed by macOS and Linux GTK). |
| 0xC1 | gui_inline_object_assets | Binds inline objects in one `window_id` to their `sha256`, `media_type`, `byte_size`, and `filename` metadata (`len16`, #5298, #5299, #5300; consumed by macOS and Linux GTK). |
| 0xC2 | gui_inline_object_preview | Opens (`object_id > 0`, with keyboard focus) or dismisses (`object_id == 0`) an inline object preview popover (`len16`, #5298, #5300; consumed by macOS and Linux GTK). |
| 0xC3 | gui_message_images | Replaces inline image attachment spans and stored-copy availability for sent transcript messages (`surface = 0`) or queued messages (`surface = 1`) (`len32`, #5299, #5300; consumed by macOS and Linux GTK). Outbound `open_image` uses `surface_action_payload` (`0x8A`) on singleton `surface_id = 195`, `offer = 1`, `row_id = message_id`, `aux_id = surface`, `payload = sha256`. |
| 0xC4 | gui_subagent_peek_details | Window- and token-matched subagent peek details carrying the child's assignment, effective model and thinking level with explicit source enums, and structured assignment-first `brief_blocks` including v150 GFM tables (`len32`, protocol version 155, #6521; consumed by macOS and Linux GTK). |
| 0xC5 | gui_sidebar_layout_context | Committed shell identity for measuring sidebar fit before allocating either edge (`len16`, protocol version 158). |
| 0xC7 | gui_header_bar | Window-scoped header bar state for desktops advertising `has_header_bar` in `Capabilities` v4 (`len32`, protocol version 160, #6812; `0xC6` stays reserved for #6459). |

### 0xC5 — gui_sidebar_layout_context

Inside a frame transaction, the BEAM can publish `window_token(u64) + layout_epoch(u64)`, both nonzero, independent of any sidebar instance. The token identifies a window incarnation on the active transport. The epoch identifies the acknowledged layout root, unrelated reservations and sizing contract. Sidebar visibility and ordinary frame churn do not change it. Both native clients use this context for [`sidebar_capacity`](PROTOCOL.md#0x5f-sidebar_capacity) observations. This is a wire reservation; production publication and observation start in #6728.

### 0xC7 `gui_header_bar`

`gui_header_bar` (`len32`, protocol version 160, #6812) carries window-scoped header bar state for native GUI desktops that advertise `has_header_bar` (bit `0x01` of `chrome_flags` in `Capabilities` v4). Opcode `0xC6` remains reserved for `#6459`.

The envelope is `opcode(1) + payload_length(4, big-endian) + payload`: `offer(u64) + hide_interactive_controls(u8) + project_kind(u8, header_bar_project_kind) + project_label(string16) + agent_items(u8 count of header_bar_agent_item) + connected_count(u16) + degraded_severity(u8, header_bar_nodes_severity) + has_configured_hosts(u8) + pane_toggle_flags(u8)`.

- `header_bar_project_kind`: `0` `none` ("No project"), `1` `project`, `2` `folder`.
- `header_bar_agent_state`: `0` `needs_you`, `1` `working`, `2` `failed`, `3` `waiting`, `4` `to_review`.
- `header_bar_nodes_severity`: `0` `healthy`, `1` `warning`, `2` `failure`.
- `header_bar_agent_item`: `item_id(u64) + state(u8, header_bar_agent_state) + label(string16) + compact_label(string16) + count(u32) + command(string16)`.
- `pane_toggle_flags`: bit 0 (`0x01`) `left_sidebar`, bit 1 (`0x02`) `bottom_drawer`, bit 2 (`0x04`) `agent_split`.
- `hide_interactive_controls`: non-zero during Onboarding so frontends render only the bare non-interactive wordmark.

Outbound clicks reuse `surface_action` (`0x89`) on singleton `surface_id = 200` (`header_bar`, echoing `offer`): `"open_agents"` carries the clicked item's displayed `item_id` in `row_id` (`0` falls back to `SPC a l` only for a combined single chip; unknown `item_id` values are ignored by the BEAM), while `"toggle_which_key"`, `"open_project_switcher"`, `"toggle_nodes_popover"`, `"toggle_left_sidebar"`, `"toggle_bottom_drawer"`, and `"toggle_right_sidebar"` require `row_id == 0`.

### 0xA3 — gui_extension_runtime

Frontend extensions receive opaque runtime messages through a generic envelope. The shared protocol identifies the extension and channel; the payload bytes are owned by that extension's frontend adapter and must not require shared protocol structs or generated extension-specific frontend paths.

```
opcode(1) + payload_len(4) + payload(payload_len)

Payload:
  extension_id_len(2) + extension_id(extension_id_len) + channel_len(2) + channel(channel_len) + extension_payload
```

`extension_id` is the stable bundled or installed extension id, for example `minga_tasks`. `channel` is an extension-owned routing key, for example `tasks`. `extension_payload` is intentionally opaque to shared frontend code; a frontend that has a registered runtime decoder for the extension may decode it, and a frontend without one should ignore the message without crashing.

This envelope is for extension-owned runtime state. New shared chrome should still use a normal Semantic UI opcode instead of hiding shared product contracts inside extension payloads.

### 0x9A, 0x9B, 0x9F: retired sidebar, observatory, and edit timeline opcodes

Protocol version 136 (#6045, #6056) retires `gui_observatory` (`0x9A`), `gui_edit_timeline` (`0x9B`), `gui_sidebars` (`0x9F`), and `observatory_inspect` (`0x4D`). Observatory, Edit Timeline, and extension sidebars now render exclusively through `gui_structured_list` (`0xBB`) and `surface_action` (`0x89`).

### 0x93 — gui_file_tree

The native file tree receives the same semantic row model that the TUI renderer uses. The BEAM remains the source of truth for row identity, depth, expansion state, git status, diagnostics, guide columns, icons, labels, focus context, inline editing state, and committed file actions. Semantic frontends are not dumb terminals: they may own zero-latency local interaction state, such as transient row selection while the user navigates the already committed row model. On activation, toggle, rename, delete, drag/drop, or another committed intent, the frontend sends a semantic action with stable row identity and the BEAM validates it against the current model.

Legacy note: early GUI prototypes used the low 0x70 chrome range and inferred hidden state from an empty entry list. New frontends must ignore that sentinel behavior. `0x93` v4 is the canonical file-tree protocol, and `tree_state` is the only source of truth for hidden, loading, empty, ready, and error states.

```
opcode(1) + payload_len(4) + payload(payload_len)

Payload v4:
  version(1) + tree_flags(1) + tree_state(1) + generation(4) + selected_id_len(2) + selected_id(selected_id_len) + root_len(2) + root(root_len) + tree_width(2) + row_count(2) + error_reason_len(2) + error_reason(error_reason_len) + rows... + empty_list? + close_hint?

`empty_list` (see gui_picker) follows the rows only when `tree_state` is 2 (empty) and there are no rows. It says the folder is empty and offers its next steps in the tree's own keys: New file (`a`) and New folder (`A`). While the tree has focus, j/k move `selected` and ↩ runs it; a click sends `execute_command` (0x16) with the generation and action id as `tree_empty_action:<generation>:<id>`. The empty list can be followed by `close_hint`, an `empty_list_action` (id, key, label). The renderer displays this in the header or border, outside the selectable rows, and echoes the offered command id (including generation) through `execute_command` on click. It does not change the selected creation row.

Payload v3 omitted `generation`. Payload v2 also omitted the per-row `editing_token`. Payload v1 omitted `tree_state` and `error_reason`. Frontends should derive v1 state from `visible` and `empty`, but all new BEAM payloads use v4.

Per row:
  path_hash(4) + row_flags(2) + depth(1) + git_status(1) + diagnostic_error_count(2) + diagnostic_warning_count(2) + diagnostic_info_count(2) + diagnostic_hint_count(2) + guide_count(1) + guides(guide_count) + id_len(2) + id(id_len) + path_len(2) + path(path_len) + rel_path_len(2) + rel_path(rel_path_len) + name_len(2) + name(name_len) + icon_len(1) + icon(icon_len) + editing_type(1) + editing_token(4) + editing_text_len(2) + editing_text(editing_text_len) + icon_color(3) + heat_level(1)

`heat_level` is an extension-contributed familiarity or heat bucket. Values `0..4` represent cold to warm, and `0xFF` means no heat decoration.

Tree flag bits:
  bit 0: visible
  bit 1: focused
  bit 4: empty
  bit 5: frontend-local navigation eligible

Tree state values:
  0 = hidden
  1 = loading
  2 = empty
  3 = ready
  4 = error

Row flag bits:
  bit 0: is_dir
  bit 1: is_expanded
  bit 2: is_selected
  bit 3: is_focused
  bit 4: is_active
  bit 5: is_dirty
  bit 6: is_editing
  bit 7: is_last_child

Git status values:
  0 = none, 1 = modified, 2 = staged, 3 = untracked, 4 = conflict, 5 = renamed, 6 = deleted

Editing type values:
  0 = new_file, 1 = new_folder, 2 = rename, 255 = none
```

When `tree_state == 0`, the frontend should hide the file tree. Hidden payloads still include the root path when the BEAM knows it, so Swift can preserve context while clearing visible rows.

`row_count == 0` only means the payload contains no entry rows. It does not imply hidden. Use `tree_state` to distinguish hidden (`0`), loading (`1`), visible-empty (`2`), and error (`4`) states. The `empty` flag bit is retained for compatibility and is set only for `tree_state == 2`.

When `tree_state == 4`, `error_reason` contains a short user-displayable reason. For all other states, `error_reason` is an empty string.

When tree flag bit 5 is set, a semantic frontend may apply zero-latency local row navigation over the last committed row model while still forwarding the key to the BEAM. This is an **identity transform** in the local-presentation taxonomy (see ARCHITECTURE.md "Frontend-local interaction state"): the frontend stores the previewed `{generation, item_id}` in its local-presentation container and resolves the effective selection by stable ID. A same-generation full frame or selection echo preserves the preview when that ID remains in the model, even if the row moved. A generation change or retained-item miss discards it. The BEAM clears this bit for modes where row navigation is not safe to predict, such as inline editing, filtering, or help. Cursor motion and selection extension are out of bounds for local presentation; they are operands the BEAM hit-tests and encodes, not client-decided.

### 0x94 — gui_file_tree_selection

Selection and focus changes can still originate from the BEAM, for example after focus restoration, reveal-active-file, stale-row resync, or compatibility paths that still route navigation through the editor. The BEAM sends this small update when the row model itself has not changed, so the native sidebar can update selection without receiving or decoding the full tree payload again. This opcode is not a requirement that every transient navigation step round-trip through the BEAM.

```
opcode(1) + payload_len(2) + payload(payload_len)

Payload:
  flags(1) + generation(4) + selected_id_len(2) + selected_id(selected_id_len)
```

Flag bits:
  bit 0: focused

Frontends should apply this only when `generation` matches the current file-tree model. If no full `gui_file_tree` payload has been received yet, or the generation is stale, the update is safe to ignore.

### 0x72 — retired BEAM-to-frontend command

Protocol version 156 retires `gui_which_key`. This slot is unavailable for reuse. An inbound `0x72` now stops the packet under the unknown-command rule; the `gui_action` sub-opcode `0x72` still opens notifications.

<a id="gui-which-key-panel"></a>

### 0xB8 — gui_which_key_panel

This is the only command that shows or hides the native which-key panel. The BEAM decides the words, order, and sections; the frontend decides how many columns a section takes to fit its window (`docs/design/surfaces.md`, `docs/design/anatomy.md`).

```
opcode(1) + payload_len(4) + visible(1)
  [+ path(string16) + crumbs(u8 array of which_key_crumb) + count(string16) + count_tone(1)
   + hints(u8 array of which_key_hint) + entries(u16 array of which_key_panel_entry)]
```

A hidden panel has `visible = 0` and no fields after it. A visible panel has `visible = 1` and all the fields above. Each entry ends in `icon(string8)`.

- `path` is the formatted prefix (`SPC a`) and the panel's identity. Each crumb carries the key, the group label it opened (empty for `SPC`) and the `path` a click on it returns to.
- `count` is the open group's live count, drawn after the breadcrumb. An entry's `count` is drawn after its label (`· 1 needs you`, `· 3`). Both are final display text. `count_tone` is `0` muted (secondary colour), `1` needs you (`needs_you` role), or `2` error (`failure` role). A frontend reads an unknown tone as muted.
- `hints` are the panel's own keys (`⌫ back`, `esc close`).
- Entries arrive in display order. Consecutive entries with the same `section` form one section, headed by its name in the secondary colour; an empty `section` has no heading. A frontend may split a long section into several columns, filling each column top to bottom.
- `kind` alone says whether a row is a command (`0`) or group (`1`); frontends never infer it from the text. A group's `label` is final display text: a Title Case label with a trailing chevron, such as `Session ›`, never a `+label`. Frontends render labels verbatim and draw group rows in the `group` colour role (`docs/design/keys.md`, "Groups read like leaves").
- `codepoint` and `modifiers` are the raw key the row stands for, in the `key_press` encoding.
- `platform_key` is the macOS ⌘ equivalent (`⌘S`), sent only to native GUI frontends; empty when there is none.
- `icon` is the BEAM-authored semantic icon name (such as `agent`, `search`, `file`), or empty when there is none. Native GUI frontends map it to a platform symbol and never guess icons from labels.

### 0x73 — gui_completion

Completion popup with LSP/buffer completion items.

```
When visible:
  opcode(1) + 1(1) + anchor_row(2) + anchor_col(2) + selected_offset(2) + item_count(2) + items... + selected_item_id_len(1) + selected_item_id(selected_item_id_len) + total_count(4) + matched_count(4) + incomplete(1) + generation(4)

Per item:
  kind(1) + label_len(2) + label(label_len) + detail_len(2) + detail(detail_len) + item_id_len(1) + item_id(item_id_len) + source_len(2) + source(source_len) + match_range_count(1) + match_ranges(match_range_count * 4)

Kind values:
  0 = unknown, 1 = function, 2 = method, 3 = variable, 4 = field,
  5 = module, 7 = keyword, 8 = snippet, 9 = constant, 11 = struct, 12 = enum

When hidden:
  opcode(1) + 0(1)
```

`anchor_row` and `anchor_col` are the screen coordinates of the cursor at the time of completion, for positioning the popup. `generation` and each opaque `item_id` are authored by the completion owner. Frontends keep local preview as `{generation, item_id}`, resolve it after same-generation reorder, and discard it on a generation change or retained-item miss. Activation uses `semantic_item_activate`; row offsets are not activation authority.

### 0xA6 — gui_completion_selection

The selected item's identity and documentation. It follows every visible `gui_completion`, and is sent alone when only the selection changes, so labels, details, sources and match ranges are not resent.

```
opcode(1) + payload_len(2) + generation(4) + selected_item_id_len(1) + selected_item_id(selected_item_id_len) + documentation_len(2) + documentation(documentation_len)
```

`documentation` is `line_count(2) + lines...`, where each line is `line_type(1) + segment_count(2) + segments...` and each segment starts with `style(1)`: style `13` adds `rgb(3) + flags(1)` before the text, styles `14` and `15` add `link_id(2)`, and every segment ends with `text_len(2) + text`. A `documentation_len` of 0 means the item has no documentation. The length lets a decoder that does not draw documentation skip the field whole. The BEAM caps the Markdown source at 4 KiB.

Apply the update only to the matching completion generation. A frontend may retain a different local preview when its item ID remains in the committed same-generation item set.

### 0x74 — gui_theme

Theme color slots for styling native chrome views.

```
opcode(1) + count(1) + slots...

Per slot:
  slot_id(1) + r(1) + g(1) + b(1)
```

Sent when the theme changes. The frontend should apply these colors to all chrome views. See the "Theme Color Slots" section below for the full slot ID table.

### 0x75: retired file path bar

Protocol version 69 retires this BEAM-to-frontend command. Window section `0x0E` identifies files in the focused title and split labels. The Back control in which-key belongs to that menu, not to the retired file bar. The separate `gui_action` input namespace is unchanged.

### 0x76 — gui_status_bar (sectioned format)

Status bar data for the focused window. Uses a sectioned wire format where each field group is wrapped in a self-describing section. Unknown sections are skipped by the frontend, enabling forward/backward compatibility when new fields are added.

**Envelope:**
```
opcode(1) + section_count(1) + [section_id(1) + section_len(2) + payload(section_len)]*
```

**Sections:**

| ID | Name | Payload |
|----|------|---------|
| 0x01 | Identity | content_kind(1) + mode(1) + flags(1) |
| 0x02 | Cursor | cursor_line(4) + cursor_col(4) + line_count(4) |
| 0x03 | Diagnostics | error_count(2) + warning_count(2) + info_count(2) + hint_count(2). The cursor-line message travels in `gui_gutter` instead. |
| 0x04 | Language | lsp_status(1) + parser_status(1) |
| 0x05 | Git | branch_len(1) + branch + added(2) + modified(2) + deleted(2) |
| 0x06 | File | icon_len(1) + icon + icon_r(1) + icon_g(1) + icon_b(1) + filename_len(2) + filename + filetype_len(1) + filetype |
| 0x07 | Message | msg_len(2) + msg |
| 0x08 | Recording | macro_recording(1) |
| 0x09 | Agent | custom: payload depends on `content_kind` (buffer variant: agent_status(1) + background_count(2) + background_label_len(2) + background_label + active_tool_name_len(1) + active_tool_name. Agent variant: model_name_len(1) + model_name + message_count(4) + session_status(1) + agent_status(1) + background_count(2) + background_label_len(2) + background_label + active_tool_name_len(1) + active_tool_name) |
| 0x0A | Indent | indent_type(1: 0=spaces, 1=tabs) + indent_size(1) |
| 0x0B | ModelineSegments | version(1, currently 2) + left_count(2) + right_count(2) + left segments + right segments. Each v2 segment is name_len(1) + name + fg(3) + bg(3) + attrs(1) + text_len(2) + text + target_len(2) + target. |
| 0x0C | Selection | selection_mode(1: 0=none, 1=chars, 2=lines) + selection_size(4) |
| 0x0E | PendingKeys | keys_len(2) + keys |
| 0x0F | Operation | operation_id(8) + kind(1) + status(1) + flags(1) + message_len(2) + message + queue_position(2) + queue_total(2) + progress_current(4) + progress_total(4) |
| 0x10 | Review | path_len(2) + path + freshness(1: 0=current, 1=stale) + generation(4) + item_id_len(2) + item_id |
| 0x11 | ReviewConflict | `conflict_index:u32` (one-based). Requires a Review section in the same update with a nonzero generation and nonempty item ID. |
| 0x12 | ReviewConflictKeys | `keep_mine_key:string16` + `use_agent_key:string16`. Sent with every ReviewConflict section. The BEAM-authored key hints for the two conflict decisions in the active editing model (`x`/`y` in Vim; `Cmd+Backspace`/`Cmd+Enter` in a native GUI and `Ctrl+Backspace`/`Ctrl+Enter` in a terminal in CUA). Frontends label the decisions with these strings and never author key hints. A frontend that predates the section skips it. |
| 0x13 | MessageActions | count(1) + `empty_list_action` entries (`id:string8` + `key:string16` + `label:string16`). Present only while the Message section shows a notice that names next steps, such as "No code actions at 3:7" with "SPC a ? ask Minga". Frontends draw each as `key label` after the message, and a click sends `execute_command` (0x16) with the action's `id`. A frontend that predates the section skips it. |
| 0x14 | NeedsYou | `needs_you_count:u16`. How many tasks need you, the same count as the modeline's needs-you segment and the tasks drawer. Present only while at least one does. The macOS app shows it on the Dock badge while it is in the background. A frontend that predates the section skips it. |

The Operation section is omitted when the Editor-global operation store is empty. It is independent of the Message section, so a structured-only payload remains discoverable. Operation selection prefers the newest active (`pending`, `queued`, or `running`) record and otherwise the newest retained terminal record. An older terminal outcome never displaces a newer active operation.

Operation kind values: 0=unknown, 1=external_format, 2=git_stage, 3=git_unstage, 4=git_discard, 5=git_stage_all, 6=git_unstage_all, 7=git_commit, 8=lsp_references, 9=lsp_rename.

Operation status values: 1=pending, 2=queued, 3=running, 4=success, 5=error, 6=timeout, 7=canceled, 8=stale. Flags: bit 0=cancelable, bit 1=queue values present, bit 2=progress values present. Queue and progress integer fields are zero placeholders when their presence flag is clear. Message punctuation has no semantic meaning; clients must use the generated status value.

The optional Review section identifies a read-only review, not an editable buffer. Omission clears the previous Review offer. Reserve Back to chat, Review latest and Help before optional path or ordinary status metadata. Keep the Refresh slot disabled while current, and keep all three controls in place when the review becomes stale. Back and Refresh activate the exact committed offer through `semantic_item_activate` surface 6; neither control derives a file from current selection.

When the conflict marker is present, show **Keep mine (x)** and **Use Agent version (y)** for the current conflict, before optional path metadata. Both controls echo the exact Review offer using surface 6, intent 3 or 4 respectively. The offer changes when a different conflict hunk is selected. On a stale conflict, disable both decisions and offer Review latest. Only the existing revision-checked conflict workflow can apply a decision.

Back resumes the retained draft without changing its text, cursor, selection or editing mode. It restores input focus through the BEAM owner; frontends do not infer draft focus from the displayed mode label.

`content_kind`: 0 = buffer window, 1 = agent chat window. When `content_kind == 1`, the standard sections (cursor, git, diagnostics, etc.) contain background buffer data and section 0x09 includes agent-specific fields. `background_count` is the number of currently running background sub-agents. `background_label` is the active background child label when focused, otherwise the first running child label. `active_tool_name` names the executing tool for `tool_executing` or the waiting invocation for `approval_waiting`; it is empty otherwise.

`cursor_line` and `cursor_col` are 1-indexed on the wire.

Mode values: 0=normal, 1=insert, 2=visual, 3=command, 4=operator_pending, 5=search, 6=replace

Flags bits: bit 0=has_lsp, bit 1=has_git, bit 2=is_dirty, bit 3=safe_mode, bit 4=cua_document_input. Bit 4 admits native text composition for the focused desktop document, including a selection. It is clear when a prompt, leader sequence, or other surface owns the keyboard. The displayed Vim mode alone cannot distinguish a CUA selection from Vim Visual mode.

When bit 3 is set, the frontend should surface safe mode in the native status bar, for example with a small `[SAFE]` badge next to the mode indicator.

LSP status: 0=none, 1=ready, 2=initializing, 3=starting, 4=error

Parser status: 0=available, 1=unavailable, 2=restarting

Agent status: 0=idle, 1=thinking, 2=tool_executing, 3=error, 4=plan, 5=approval_waiting, 6=needs_you, 7=stopped, 8=needs_review, 9=done

The `[[agent_statuses]]` table in `docs/design_tokens.toml` maps these bytes to display states: thinking and tool_executing mean Working; approval_waiting, needs_you and needs_review mean Needs you; error means Failed; stopped means Stopped; done means Done. Idle and plan show no state because plan mode is reported independently of a running turn. Frontends use `SpineState(agentStatus:)` (Swift) and `generated.SpineStateForAgentStatus` (Go) so the conversation and modeline agree.

Session status (agent variant): the same Agent status bytes, 0=idle through 9=done. A failed Agent start reports `needs_you`, not `error`.

Macro recording: 0=not recording, 1-26=recording register a-z

`icon` is a UTF-8 encoded Nerd Font glyph for the filetype (e.g., "" for Elixir). `icon_color` is 24-bit RGB split into 3 bytes. `filename` is the display name of the active buffer (for accessibility/tooltip use). `git_added`, `git_modified`, `git_deleted` are line counts from the buffer's diff against HEAD.

`ModelineSegments` (format 4) is the modeline, segment by segment, in the order the frontend draws it: the left cluster, then the right cluster. Each segment carries `name`, `fg`, `bg`, `attrs`, `text` and `target` (as in format 2), then `drop` (u8), `flags` (u8), `state` (u8), `compact` (string16), `key` (string8), `label` (string16), `icon` (string8) and `detail` (string16).

- `name` is the segment id: `mode`, `needs_you`, `filename`, `change`, `git`, `minga`, `errors`, `warnings`, `problem`, `filetype`, `position`, an optional built-in (`indent`, `percent`, `background_agent`, `plan_limit`, `merge_conflict`, `parser`) or a custom segment's name.
- `text` is the segment's words without padding; the frontend owns insets and gaps (`docs/design/anatomy.md`, Modeline segments). Errors and warnings send their count; the frontend draws the severity's mark before it (an SF Symbol on macOS, `E` and `W` in the TUI).
- `fg` and `bg` are colours the BEAM resolved from the segment's design-token role. `attrs` uses the same low bits as `draw_text`: bit 0 bold, bit 1 underline, bit 2 italic.
- `target` is empty for a segment without a click. The frontend echoes this string unchanged in the `execute_command` GUI action. In-file `change` targets include the displayed window, buffer, text version, review revision, and cursor; the BEAM ignores the click if any changed. A valid click moves as `]h` would from that cursor. In native Task Review, the change and diagnostic targets instead name the presented Review document, selection offer, exact source pane generation and source text version. A valid change click selects the next pending change as `]h` does in Review; diagnostic clicks open that source's list. Stale targets do nothing.
- The `minga` segment's `toggle_agent_conversation:<conversation_id>` target names the conversation it describes. The BEAM checks that the same conversation still owns the modeline before toggling it. The frontend treats the entire target as an opaque string.
- `drop` is the segment's rank when the window narrows. The frontend measures its own width (ADR-0001) and applies ranks in ascending order until the modeline fits: every segment at the current rank goes at once. `0` never drops.
- `flags` bit 0 marks a segment with a compact form: at its rank it collapses to its state mark and `compact` text instead of dropping (Minga's words become the mark and "2/3"; an empty `compact` leaves the mark alone). Rank-zero compact labels are used only after the ordinary ranks give way; they keep the original label and target. If the measured essential forms still cannot fit together, the frontend shows a whole prefix and More, which sends the ordinary `execute_command` action with `inspect_modeline`.
- `state` is the byte of a design-token state (`[[states]]` in `docs/design_tokens.toml`; `0` means none). The frontend draws the state's mark before the words: the token shape on macOS, the token glyph in the TUI.
- `key` is the key that does what a click does (`SPC a l`), empty when there is none or the editing model cannot reach the leader. `label` says what the segment means in words ("1 agent needs you"). macOS shows `label · key` as the tooltip and reads `label` to VoiceOver with the key as the hint; the TUI shows the same text in the echo line when it fits. The BEAM's Inspect modeline command presents full labels and keys through the existing focused hover protocol.
- `icon` names what the item is (`file`, `minga` (Minga's status words with no state), `minga_edit`, `branch`, `error`, `warning`, `problem`, `filetype`, `mcp`, `notices` (grouped system notices when 2+ items from config/LSP/parser/remote-host-upgrade/installing/plan-limit are active), `background_agents`, `plan_limit`, `scroll`, `indent`, `merge_conflict`, `results`, `package` (extensions installing in the background)), empty for none. A segment with a `state` draws its state mark instead. Because `icon` remains `string8` in format 4, `"notices"` and `mcp` require no wire layout change and preserve Aeneas translation. When `:mcp_commands` is enabled, the BEAM emits `name = "mcp"`, `icon = "mcp"`, `text = "MCP control"`, `drop = 0` inside the protected prefix, and frontends render the distinct warning-role plug icon with the explicit `"MCP control"` label (never relying on color alone). Each frontend picks its own picture for the name (an SF Symbol on macOS) and draws it before `text`; an unknown name draws nothing. In its compact form a segment keeps its icon.
- `detail` is secondary text drawn after `text` in a dimmer colour and a smaller size, such as the file's folder after its name. It is empty for none and is not drawn in the compact form.
- A final right-cluster record named `modeline_inspection`, with empty text and target `inspect_modeline`, carries the active inspection shortcut in `key` when one is available. It is metadata for the frontend's local More control, not a modeline fact or a measured chip.

Frontends ignore a modeline section in any other format.

The `plan_limit` built-in deliberately has no native control: frontends render it like any other segment. The BEAM decides whether it appears (80% or more of a subscription limit window, or a reached limit), its complete text (`Claude 82% · 5h`, `Claude limit · resets 3:40 PM`), and its color, and sets its target to `agent_pick_model` so a click opens the model picker. Frontends apply no threshold or formatting of their own.

Section `0x0B` is omitted when the BEAM has no GUI modeline data for this frame. A present section with zero left and right segments is explicit and tells the frontend not to synthesize fallback built-ins.

`PendingKeys` (`0x0E`) is vim's `showcmd`: the pending key sequence typed in normal/operator-pending mode that has not yet resolved into a command (an accumulated count, a register prefix like `"a`, an operator like `d`, or a pending single-key op like `f`/`r`/`m`). The frontend renders it as a dim, right-aligned status-bar segment so every keypress is acknowledged instantly, underneath the delayed which-key popup. The section is omitted when the string is empty, so it clears automatically when the sequence resolves or is aborted (Esc). It stays while which-key is open, so the modeline names the prefix the panel waits on (the BEAM derives an empty string once the sequence ends, and this section specifically omits empty payloads — unlike e.g. `Message` 0x07, which is always emitted). It renders purely from BEAM FSM state per frame with no frontend timers.

### 0x77 — gui_picker (sectioned format)

Fuzzy finder / command palette state. Uses sectioned envelope: `opcode(1) + section_count(1) + sections...`. Hidden picker: section_count=0.

| Section ID | Name | Content |
|-----------|------|--------|
| 0x01 | Header | visible, selected_index, filtered_count, total_count, has_preview, title, activation_generation, list_revision, presentation |
| 0x02 | Query | query string, native editing generation, acknowledged native edit sequence |
| 0x03 | Items | item_count + items (positional per item) |
| 0x04 | Reserved | Picker actions now use `gui_act_menu` (wire version 60). |
| 0x05 | ModePrefix | mode prefix string |
| 0x06 | LoadStatus | ready, loading, or an error message |
| 0x07 | Empty | the empty-state header (an `empty_list`), list_keys and the footer's key hints, present only while the picker offers next steps instead of results |
| 0x08 | Keys | resolved single-key commands and the local preview each permits |
| 0x09 | EnterSelection | permission for plain Enter to activate the locally previewed row |
| 0x0A | Hints | the switcher's resolved action hints when it has no Empty section |
| 0x0B | PickerPresentation | optional source-declared row column layout, label font style, and filter placeholder |
| 0x0C | ItemColumns | optional per-row comparable right-side detail columns keyed by `item_index` |
| 0x0D | GroupNotices | optional group-level status chips and instructions rendered once under matching group headers |

```
When visible:
  opcode(1) + section_count(1) + sections...

Each section:
  section_id(1) + payload_len(4) + payload(payload_len)

Header section 0x01 payload:
  visible(1) + selected_index(2) + filtered_count(2) + total_count(2)
  + has_preview(1) + title_len(2) + title(title_len)
  + activation_generation(4) + list_revision(4) + presentation(1, optional)

Query section 0x02 payload:
  query_len(2) + query(query_len) + generation(4) + acknowledged_edit_seq(4)

Items section 0x03 payload:
  item_count(2) + items...

Per item:
  icon_color(3) + flags(1) + label_len(2) + label(label_len)
  + desc_len(2) + desc(desc_len) + annotation_len(2) + annotation(annotation_len)
  + match_pos_count(1) + match_positions(match_pos_count * 2) + activation_id(4)
  + status_len(2) + status(status_len) + status_tone(1)
  + group_len(2) + group(group_len)
  + subgroup_len(2) + subgroup(subgroup_len)

ModePrefix section 0x05 payload:
  mode_prefix_len(2) + mode_prefix(mode_prefix_len)

Empty section 0x07 payload (hint_count and key_hint since protocol_version 54):
  empty_list + list_keys(1) + hint_count(1) + key_hint * hint_count

key_hint:
  keys:string16 + word:string16

empty_list (shared by every surface that shows an empty state):
  glyph_len(1) + glyph + title_len(2) + title + why_len(2) + why
  + selected(1) + action_count(1) + actions...
  Per action: id_len(1) + id + key_len(2) + key + label_len(2) + label

Keys section 0x08 payload (keys added in protocol_version 63, query completion in 65):
  key_count(4) + keys...
  Per key: codepoint(4) + modifiers(1) + preview(1: 0 none, 1 next, 2 previous, 3 query completion)
  A native query field defers subsequent keys after a completion key until its committed `input_seq` is acknowledged, then adopts the resulting query before replay. The frontend never computes the completion.

EnterSelection section 0x09 payload (protocol_version 54):
  selects(1: 1 when unmodified Enter resolves to picker_select, otherwise 0)
  A frontend may activate a local preview with unmodified Enter only when this flag is set, the picker owns keyboard input, and the preview still resolves inside the offered window. For input that the frontend cannot predict, such as paging or a move beyond that window, forward raw keys until a committed frame's `input_seq` acknowledges the latest forwarded key. An older selection frame cannot resume local activation. A native query edit also waits for its query acknowledgment; terminal paste has no sequence, so use the next accepted key's receipt.

Hints section 0x0A payload (protocol_version 84):
  hint_count(1) + key_hint * hint_count

PickerPresentation section 0x0B payload (protocol_version 137):
  row_layout(1: 0 inline, 1 aligned_rail, 2 aligned_value_rail)
  + label_style(1: 0 proportional, 1 monospaced)
  + placeholder(string16)
  Omitted when all three fields are at their defaults (inline, proportional, "Filter…"). When absent, frontends use those defaults.

ItemColumns section 0x0C payload (protocol_version 148):
  entry_count(2) + entries...
  Per entry:
    item_index(2) + primary(string16) + secondary(string16) + tertiary(string16)
  Omitted when empty. Presence of section 0x0C drives aligned right-side detail columns without changing `gui_picker_row_layout`. `item_index` is the 0-based position in `items` (section 0x03) rather than `activation_id`, because unavailable rows share `activation_id == 0` while keeping distinct detail columns. Any slot (`primary`, `secondary`, `tertiary`) may be empty to leave that column blank without shifting the remaining columns left. `picker_item.annotation`, `status`, and `status_tone` remain unchanged.

GroupNotices section 0x0D payload (protocol_version 148):
  notice_count(2) + notices...
  Per notice:
    group(string16) + status(string16) + status_tone(1) + message(string16)
  Omitted when empty. `group` matches `picker_item.group` and `status_tone` reuses `picker_status_tone` (0 none, 1 ready, 2 warn, 3 error, 4 checking, 5 neutral). Frontends render a group's notice once under the matching group header when filtering leaves at least one matching item in that group, and hide it when no items in that group match. Like group headers, notices are non-selectable presentation rows.

icon_color is a 24-bit RGB value for the item's icon.
flags bits:
  bit 0: reserved, written as 0 (was two_line before protocol_version 41)
  bit 1: reserved, written as 0 (was the multi-select mark)
  bit 2: reserved, written as 0 (was keep_description_start before protocol_version 41)
  bit 3: active (the item is the current value, such as the current model; frontends draw a current-value marker)
annotation is a right-aligned string (e.g., keybinding "SPC f s", or "★ favorite" on a model row).
status is a short status chip (at most 24 display columns), such as a model row's readiness and plan usage ("Ready · 45%", "Limit reached"). It is empty when the item has no chip. Frontends render the text verbatim and never parse it.
status_tone is the chip's tone: 0 none (no chip), 1 ready, 2 warn, 3 error, 4 checking, 5 neutral. Frontends map the tone to their own colors and also show it as text or a glyph, never by color alone.
Row layout: a row with a non-empty status always shows the chip. It keeps the start of its description (macOS stacks the description on a second line; the terminal shortens the description's end). A row without a status keeps today's inline layout and keeps the end of a long description, because paths matter most at their end.
group is the section the item belongs to, such as a model's route ("ChatGPT"). It is empty when the item has no section. A frontend draws a section header row before an item whose group is not empty and differs from the previous item's group, and before the first drawn item when its group is not empty (so a scrolled list still names the section at its top). Headers are presentation only: they are not items, they have no activation_id, and selection, keyboard movement, clicks, scroll-to-selection and the "N/M" count address items only. The BEAM sends the items of one group next to each other, so each group has one header; a group with no matching item has no header. Pickers whose items have no group render exactly as before.
subgroup is a sub-section inside the item's group, such as one Minga task's files under "Changed" in the `SPC ,` switcher (protocol_version 74). It is empty when the item has none. A frontend draws a quieter, non-selectable sub-header row (regular weight, indented under the section header) before an item whose subgroup is not empty and differs from the previous item's, or whose group changed, and before the first drawn item when its subgroup is not empty. Like section headers, sub-headers are presentation only and are never addressed by selection, movement, clicks or counts. The BEAM keeps a subgroup's items next to each other inside their group.
match_positions is a list of uint16 character indices for highlighting matched characters.
has_preview indicates whether the picker source supports preview (triggers split layout).
`presentation` is 0 for an ordinary popup, or 1 for the file switcher drawer. It defaults to 0 when absent or unrecognized. The switcher covers the existing drawer slot, has no code preview, and draws the BEAM's resolved action hints from section 0x0A or, when empty, section 0x07. No title or row labels determine placement. The same query, offered row identities and row-fit report apply to both presentations.
filtered_count and total_count enable "X/Y" display in the search field.
The shared act menu owns actions for the exact offered item. For a source with bulk actions, the menu also captures the full filtered set. The count in the action label can exceed the retained navigation window.
activation_generation and activation IDs form opaque source-owned identities. Retained semantic items keep their IDs across reorder and refilter within the same activation generation. Native frontends must return those values unchanged and must not derive authority from row positions, labels, paths, or source action names.
mode prefix badges show switched picker sources like command, buffer, or project search.
The empty section says what happened when nothing matches (docs/design/anatomy.md, "Empty state"): the title (with the state glyph if there is one) and one muted why line, drawn on the row labels' leading edge above the items. Its items are then the source's next steps ("Search ignored files too", annotation "-- -u"), selected, moved, run and clicked like any row; frontends draw no file icon on them. A picker sends an empty_list with no actions because its next steps are items. list_keys is 1 when the picker has nothing to filter: it takes no text, the BEAM moves keyboard focus to the editor view, frontends hide the query field, and plain keys go to the BEAM. With list_keys 0 the field stays live. The footer draws `hints` in order, each as "keys word" ("j k move", "↩ run", "q close" in a list; "⌃J ⌃K move", "↩ run", "esc close" in a prompt with the default keys). The BEAM resolves them from the live picker keymap, so a rebind shows; frontends hold no key literals.
An empty_list action's id is the registered command it runs; a surface that draws actions sends a click as the `execute_command` gui_action (0x16) with that id. `selected` is the preselected action.

The `keys` section lists every resolved single-key command in the active `:picker` scope, including user overrides. A text picker uses the insert scope and keeps ordinary text, system editing shortcuts and IME composition with the native query field. A list-only picker uses the normal scope, so `j` and `k` can move there. Each entry is the exact codepoint and modifiers from `key_press`. Its preview byte controls only the local highlight, not the command; an unknown value means no preview. A one-row move wraps only when the frontend holds the whole list.

`list_revision` changes when the offered rows are added, removed, reordered, or shown in a different result window. It also changes when matching rows outside the window appear or disappear and make local wrapping start or stop. It does not change when only selection moves within the window. Keep a local preview only under its original generation and list revision. Plain Enter may activate that exact preview only while the picker still has keyboard ownership and its Enter permission is set.

Native frontends may optimistically edit the query with a platform text control so caret movement, selection, paste, cut, copy, undo, and IME composition remain local and immediate. Query semantics remain BEAM-owned. The frontend sends each complete field value with the current `generation` and a monotonically increasing edit sequence. The BEAM echoes the accepted sequence as `acknowledged_edit_seq`; the frontend must not replace a newer unacknowledged local value with an older echo. A new generation replaces all pending local edits.

When hidden:
  opcode(1) + 0(1)
```

### 0xA7 — gui_picker_selection

Selection-only picker updates do not resend the result list.

```
opcode(1) + payload_len(2) + activation_generation(4) + selected_item_id(4) + reserved_zero(4)
```

Apply the update only to the matching activation generation. Resolve the selected item by opaque ID, not by its previous position.

### 0xB1 `gui_act_menu`

The BEAM commits one menu offer at a time. When it is visible, it owns keyboard events and pointer hit testing above its parent surface. Closing it restores the parent focus. Wire version 80 adds `bound_keys` for menus that can answer a task's request.

```
opcode(1) + payload_len(4) + visible(1)
When visible == 1:
  offer_id(8) + role(1) + bound_keys(1) + anchor_row(2) + anchor_column(2) + selected(2)
  + title(string16) + query(string16) + lead_count(1) + lead_rows
  + row_count(2) + rows
Per row:
  action_id(2) + key(string8) + label(string16) + direct_key(string16)
  + consequence(string16) + section(string16) + destructive(1)
```

`role` is 0 neutral, 1 Minga, or 2 failure. `selected` is zero when no row is selected. The anchor is a grid point from the click; `0xFFFE` in both fields follows the committed caret, and `0xFFFF` in both fields centers the menu. A visible menu leads with at most two rows (`lead_count` is 0, 1 or 2), and its `offer_id` is never 0. A frontend refuses the frame that carries a menu breaking these rules, or one whose `visible` or `bound_keys` is above 1, whose role is unknown, or whose anchor puts `0xFFFE` or `0xFFFF` in only one field. Row IDs belong to this offer only. On activation, return the offer ID and action ID exactly as displayed. The BEAM rejects an old offer or an action no longer in its filtered rows.

When `bound_keys` is 1, key and pointer choices must name the displayed menu's offer. They mark `target_visible` only if the complete request title was displayed; the BEAM permits filtering and navigation but does not answer the request without that mark. Composed or pasted text names the originating offer and filters without choosing an action.

### 0xB2 `gui_file_location_action`

`opcode(1) + payload_len(2) + kind(1) + path(string16)`. Kind 0 reveals the validated absolute path in Finder. Kind 1 opens Terminal at the validated absolute directory. This native effect does not update a committed frame. Go does not offer either action.

### 0x7D — gui_picker_preview

Preview content for the currently selected picker item. Sent alongside gui_picker when has_preview is true.

```
When visible:
  opcode(1) + 1(1) + line_count(2) + lines...

Per line:
  segment_count(1) + segments...

Per segment:
  fg_color(3) + flags(1) + text_len(2) + text(text_len)

flags bits:
  bit 0: bold

When hidden:
  opcode(1) + 0(1)
```

### 0x78 — gui_agent_chat (sectioned format)

Agent conversation view state. Uses sectioned envelope: `opcode(1) + section_count(1) + sections...`. Hidden frames use `section_count=0`.

Each section uses `section_id(1) + section_len(2) + payload(section_len)`. Section payloads must fit in 65,535 bytes.

| Section ID | Name | Content |
|-----------|------|--------|
| 0x01 | Header | `visible(1) + status(1)` |
| 0x02 | Model | `model_len(2) + model` |
| 0x03 | Prompt | `prompt_len(2) + prompt + line_count(1) + cursor_line(2) + cursor_col(2) + vim_mode(1) + visible_rows(1)` |
| 0x04 | Pending | legacy pending approval banner payload. Current BEAM frames send `0` and render approvals inline as transcript message type `0x09`. |
| 0x07 | Completion | `visible(1)`, then when visible `type(1) + selected(1) + anchor_line(2) + anchor_col(2) + count(1)`, per candidate `name(string16) + detail(string16) + id(string16) + tag(string16) + group(string16) + match_count(1) + match(2) * match_count` (group and matches since protocol_version 108), then `note(string16)`. `type` is `0` for an `@` file mention and `1` for a slash command. The BEAM sends at most 8 candidates, a moving window that keeps the selection in view, and `selected` indexes that window; it keeps, searches and counts the full list itself. A file row's `name` is the file name and its `detail` the project-relative directory, empty at the project root; a folder's `name` ends in `/`. A slash row's `name` is the command without its slash, or a thinking level after `/thinking `, and its `detail` is one line saying what it does. `tag` is a quiet word on the right: why a file ranked (`open`, `edited` or `M`), or `current` on the thinking level in use; empty for none. `group` is the heading the row sits under, such as `Conversation` or `Thinking · Claude Sonnet 5 on Anthropic`, empty for none; the BEAM sends a group's rows next to each other. A frontend draws a heading row before a candidate whose group is not empty and differs from the candidate above it, and before the first candidate drawn; headings are not candidates, so selection, `selected` and clicks address candidates only. `match` values are the grapheme indices of `name` that the typed letters matched, ascending, which frontends highlight. `note` is one quiet line under the rows, empty for none: `+N more` when matches were left out, or `Type to search files` when a bare `@` has nothing likely to offer, in which case `count` is `0`. Frontends show `name` first, `detail` after it in the secondary colour and `tag` right-aligned, truncating a file row's directory in the middle and never the name, and render `note` exactly as sent; the note is not selectable. Clicking a row sends `semantic_item_activate` surface 7, intent 1, generation 0, with the row's `id`, which accepts it as Enter does. The popup floats over the transcript above the composer and never changes the size or position of the transcript or the composer. |
| 0x08 | Thinking | `level_len(2) + level`, where level is `off`, `low`, `medium`, or `high` |
| 0x09 | InputFocused | `input_focused(1)` |
| 0x0A | DraftAttachments | `count(1) + offer(8)`. The offer is opaque and binds the exact composer and attachment set, including an empty set. Absence means no offer and zero attachments. |
| 0x0B | PendingQuestion | Inline question card (see below). Absence clears the card. |
| 0x0C | StopTarget | `session_id(string16) + request_id(string16)`. Both IDs are nonempty. Absence clears the target and disables the displayed Stop control. |
| 0x0D | PromptPresentation | `generation(8)`. The nonzero ID names the retained prompt displayed by both frontends and binds its workspace, saved conversation, source buffer and content revision. For a disconnected remote conversation (lifecycle kind `4`), the same field instead identifies the displayed connection action, not a Send target. Absence means neither action is available by pointer. |
| 0x0E | QueueTarget | `session_id(string16) + request_id(string16) + sequence(8)`. The target names one insertion position of the active saved-session queue. Absence disables Send while Minga works, where it queues the draft. |
| 0x0F | ChatLifecycle | `kind(1) + reason(string16) + remedy(1) + action_label(string16) + key_hint(string16) + headline(string16) + note(string16)`. Omitted for a live conversation. `1` means starting, `2` means failed, `3` means unavailable, and `4` means a disconnected remote conversation. Kind `4` uses remedy `0`; `headline`, `note`, `action_label` and `key_hint` describe the saved destination and its current action. Clicking that action sends `surface_action` (`0x89`) with surface `196`, the offer in `0x0D`, action ID `activate_remote`, and row ID `0`. The same Cancel offer spans lookup, connection and attachment. The editor rejects offers for hidden panes, completed attempts or superseded requests. A failed lifecycle's `reason` is one plain sentence about the cause. `remedy` is the one action a failed start offers: `0` none, `1` retry, `2` set up provider. `action_label` is the button text and `key_hint` the key that runs the same action; frontends render both exactly as sent and never author remedy copy. Activating the action sends `agent_start_remedy` with the same remedy byte. Starting and unavailable send an empty reason, remedy `0` and empty remedy strings. `headline` names what happened to the tab, for example "Agent could not start", "Agent session stopped" or "Starting Agent", and is sent for every lifecycle in this section. `note` is the draft note shown under the notice when the composer is visible, for example "Your draft is saved. SPC a n starts a new session."; it names the new-session key bound for the current editing model, and an empty note means no note line. Frontends render `headline` and `note` exactly as sent. Neither frontend shows approval controls while the conversation is not live. A zero-row prompt means the composer is unavailable. |
| 0x10 | ComposerHints | `count(1)`, then per hint `keys(string16) + action(string16)`. The keys the focused composer answers to, most important first, for example `⌥↩` "queue" or `esc ↩` "send" in a terminal. The BEAM takes them from the Agent scope that binds them and sends the section only while the composer has focus; frontends render them exactly as sent, in the composer's border, and never author composer key hints. |
| 0x11 | ContinueTarget | `session_id(string16) + request_id(string16)`. Both IDs are nonempty. Presence enables Continue in place of Send, even for an empty composer. Absence clears the target. |
| 0x12 | ConversationTitle | `title(string16)`. The exact conversation's title. Absent while the conversation has none. |
| 0x13 | ContextUsage | `label(string16) + detail(string16)`. How full the conversation's context is, authored by the BEAM. `label` is the short form, for example "62k / 200k context · 31%", with a leading "~" when no provider-reported usage is current, or "~900 context · limit unknown" when the model's window is unknown. `detail` separates the provider-reported tokens from the estimated ones. Frontends show `label` in the chat chrome and `detail` as its help or accessibility value, and never compute usage themselves. Absent before the conversation has any context. `/context` shows the full breakdown, including the compaction threshold. |
| 0x14 | PendingModelChange | `label(string16)`. The model and thinking level the next model request will use, authored by the BEAM, for example "Next request: Sonnet 4.5 · thinking high" or "Next request: thinking low". Sent only while a model or thinking change made during a turn waits for that request; the model and thinking sections keep naming what is in use now. Frontends render `label` exactly as sent beside the header's model controls. |
| 0x15 | ThinkingOptions | `count(1)`, then per option `level(string16) + label(string16)`. The thinking levels the model in use offers, lowest first: a catalog model's reasoning options, or the levels an extension reported for its model. `label` is the name the BEAM gives the level, for example "XHigh". The header's thinking menu offers exactly these, marks the one equal to the thinking section's level, and sends `agent_thinking_<level>` for a pick. Absent when the model offers no levels; the header then shows no thinking control. |
| 0x16 | PaneLabel | `focused(1)`: 1 when the conversation's pane is the focused window, else 0. Present only while the layout reserves the conversation pane's one-row label (ADR-0009), which happens when it shares the window with another pane; the label row is the row above the conversation rect. Absent while the conversation fills the window, which then draws no label. The frontend draws the label like a file pane's: the state mark, "Minga" and the conversation's goal on the soft label fill, tinted while focused. Added in protocol 107 (#5432). |
| 0x17 | ModelPill | `label(string16)`: the prompt box's one model control, the model's short name and the thinking level it runs at ("Sonnet 5 · Low"), as the BEAM writes it. Frontends draw it as sent; its tooltip names the provider and full model from section 0x02, the thinking level, and the context from section 0x13. A click runs `agent_pick_model`, the provider-grouped model list where each model opens its levels. Omitted when the chat names no model yet. Added in protocol 109 (#5433). |

Question card section `0x0B` (protocol version 88):

```
offer(u64) + focused(u8) + step(u8) + step_count(u8)
  repeated step_count: header(string16) + answered(u8)
prompt(string16) + multi_select(u8) + option_count(u8)
  repeated option_count: label(string16) + description(string16) + recommended(u8) + checked(u8)
highlight(u8) + typed(string16) + editing(u8) + cursor(u16) + submit_label(string16) + queue_note(string16)
```

The nonzero offer identifies the exact request. Steps and rows are zero-based: `step == step_count` names Submit for several questions; `highlight == option_count` names the typed answer. All booleans are 0 or 1. The full current question and options are resident; headers and answered flags describe every step. There are one to four steps and up to eight options; the typed answer is always available. The cursor is a grapheme offset in the typed answer. The BEAM authors the selection, checked flags, focus, editing state, and Submit label; frontends wrap and scroll the presented card. The header, step strip, actions and composer remain visible while the body scrolls. An invalid or duplicate card section must not grant an answer target.

The Prompt section's `vim_mode` uses the status bar's mode values (0=normal, 1=insert, 2=visual, 3=command, 4=operator_pending, 5=search, 6=replace), because both indicators show the same editing mode. Frontends decode both bytes with one mapping.

Status values: the Agent status bytes of gui_status_bar section 0x09, 0 = idle through 9 = done

Needs you marks an Agent whose start failed and is waiting for the user's action. It is not an execution error and not an active turn: render it with the amber needs-you treatment, without an execution animation and without Stop.

Approval waiting is a presentation status, not a new execution or busy state. Render it without an execution animation, but keep Stop available because the turn is still active.

Section `0x18` (PaneTarget) carries `window_id(u16) + generation(u64)` for the displayed Talk pane, with or without a split header. The split header uses it with `focus_window`. The reply footer sends the reserved `task_review_open:<window_id>:<generation>` action through `execute_command` (`0x16`), using the same pair in decimal. The editor opens Review only if that pane still shows the current conversation. A delayed click from a replaced conversation has no effect.

Section `0x19` (ReplyChrome) carries `session_started_at_unix_ms(u64) + review_key(string16)`. A nonzero clock anchor is sent only for a live conversation split. The frontend displays elapsed time in that split header, not in a full-window conversation. An empty review key means no shortcut is reachable; clicking Review still uses the pane target. Omitting the section clears both fields.

Section `0x1A` (StopKeyHint) carries `key(string16)` only when the active keyboard scope routes that chord to Stop. It annotates the `0x0C` Stop target; omitting it leaves the Stop button available but removes the keyboard hint independently of transcript updates.

Section `0x1B` (TranscriptFocus) carries `focused_entry_id(u32) + focused_block_index(u32) + rail_toggle_entry_id(u32) + rail_toggle_gen(u32) + scroll_cmd(u8) + scroll_gen(u32)`. `focused_entry_id` is `0` when no transcript item holds keyboard focus, or the stable transcript entry ID when one does. `focused_block_index` is encoded as a two's-complement 32-bit signed integer inside the `u32` slot (because the schema primitive set is unsigned): `0xFFFFFFFF` (`-1`) selects the whole entry or activity rail, and `0` through `0x7FFFFFFF` selects that 0-based fenced code block inside an assistant reply. `rail_toggle_entry_id` and `rail_toggle_gen` carry a one-shot expand/collapse signal for the activity rail anchored at `rail_toggle_entry_id` whenever `rail_toggle_gen` increments above the frontend's last applied generation for that conversation. Because the counter is stored per conversation and resent in every snapshot, the first `rail_toggle_gen` a frontend observes for a conversation (upon connecting or switching to it) is only a baseline and must not trigger a toggle. `scroll_cmd` and `scroll_gen` carry a one-shot transcript scroll command (`0` = none, `1` = `page_down`, `2` = `page_up`, `3` = `bottom`, `4` = `top`) whenever `scroll_gen` increments above the frontend's last applied scroll generation for that conversation; using the exact same per-conversation baseline rule as `rail_toggle_gen`, the first `scroll_gen` observed on connect or conversation switch is only a baseline and must not trigger a scroll. `page_down` (`1`) and `page_up` (`2`) scroll the transcript viewport by half of the visible transcript viewport height (`0.5 * viewport_height`), clamped to the scroll bounds. Because section `0x1B` carries only the latest `scroll_cmd`, when `scroll_gen` advances by more than one between applied snapshots (coalesced input), frontends execute `scroll_cmd` once for that snapshot and advance their stored baseline to the new `scroll_gen` rather than guessing intermediate commands. The encoder omits section `0x1B` when `focused_entry_id == 0 and rail_toggle_gen == 0 and scroll_gen == 0`, so omitting it clears focus and carries no toggle or scroll command.

Section `0x1C` (WorkingFolder, protocol version 151, #6524) carries `kind(u8) + label(string16) + path(string16) + detail(string16) + can_move(u8) + remote_host(string16) + remote_status(u8)`. Omitting section `0x1C` clears both the working folder badge and its remote attribution. `kind` uses the closed `agent_working_folder_kind` enum (`0` = `unavailable`, `1` = `scratch`, `2` = `project`, `3` = `folder`). `label` is BEAM-authored display text (for example, `"Scratch"`, `"Project · minga"`, or `"Folder · notes"`). `path` carries the full folder path for pointer hover, keyboard inspection, and accessibility. `detail` carries the isolated-folder explanation for Scratch chats or the unavailable reason when `kind` is `unavailable`. `can_move` is `1` when the chat may expose **Move chat to project…** (reusing the existing `agent_move_to_project` command) and `0` otherwise. `remote_host` is `""` for local chats, and `remote_status` uses the closed `agent_remote_connection_status` enum (`0` = `local`, `1` = `connected`, `2` = `reconnecting`, `3` = `disconnected`, `4` = `ended`, `5` = `unavailable`), which is `local` (`0`) when the chat is local.

Section `0x1D` (SendErrorRecovery, protocol version 157, #6515) carries `message_id(u32) + offer(u64) + kind(u8) + action_label(string16) + pending(u8)`. Omitting section `0x1D` clears any active recovery offer. When present, `message_id` must be nonzero and match the `gui_agent_transcript` error row (`0x05`, `level = 1`) that displays the action. `offer` must be nonzero and is an opaque BEAM-issued token (never constant `1`), so stale clicks cannot match a replacement offer. `kind` uses the closed `agent_send_error_recovery_kind` enum (`0` = `none`, `1` = `retry`, `2` = `sign_in`, `3` = `choose_model`, `4` = `open_messages`) and must be in `1..=4` when section `0x1D` is present (`0` is rejected). `action_label` is non-empty valid UTF-8 copy authored by the BEAM (`"Retry"`, `"Retrying…"`, `"Sign in"`, `"Choose model"`, or `"Open Messages"`), and frontends render it as sent without inventing copy. `pending` must be in `0..=1` (values above `1` are rejected); `1` marks an in-flight recovery action. Activating the button emits `surface_action` (`0x89`) on singleton `surface_id = 198` (`SURFACE_AGENT_ERROR_RECOVERY`) with `offer = section_0x1D.offer`, `action_id` matching `kind` (`"retry"`, `"sign_in"`, `"choose_model"`, or `"open_messages"`), and `row_id = u64(message_id)`. This reserves zero new `gui_action` opcodes.

Section `0x1E` (Stopping, protocol version 159, #3449) carries `pending(u8)`. Omitting section `0x1E` clears the stopping indicator. When present, `pending` must be in `0..=1` (values above `1` are rejected); `1` indicates that a `{:stop, target}` request for the displayed active turn is awaiting settlement, so frontends disable repeated Stop activations and show `"Stopping..."`.

Section `0x1F` (ModelRouting, protocol version 162, #1070) carries `route_label(string16) + credential_profile(string16) + capabilities_label(string16) + context_pressure_percent(u8) + context_pressure_high(u8) + session_details_hint(string16)`. Omitting section `0x1F` clears the active routing and pressure metadata. `route_label`, `credential_profile`, and `capabilities_label` are secret-free BEAM-authored summaries shown when inspecting the active model; `context_pressure_percent` is `0..=100` (or `255` when the model's context limit is unknown), and `context_pressure_high` is `0` or `1` (`> 1` rejected), driving the quiet ambient percentage cue beside the model pill at `>= 75%`. `session_details_hint` names the active key hint for opening Session Details (empty when unbound).

Section `0x20` (DraftAttachmentItems, protocol version 161, #6700) carries a `u8`-counted array of `draft_attachment_item` records: `row_id(u64) + kind(u8) + label(string16) + byte_size(u32)`. Omitting section `0x20` clears the displayed snapshot list. `kind` uses the closed `draft_attachment_kind` enum (`0` = `selection`, `1` = `buffer`, `2` = `file`, `3` = `diagnostics`). `row_id` is a 1-based index bound to section `0x0A`'s `draft_attachments.offer`. Clicking Remove emits `surface_action` (`0x89`) on singleton `surface_id = 201` (`SURFACE_AGENT_DRAFT_ATTACHMENTS`) with `offer = section_0x0A.offer`, `action_id = "remove_snapshot"`, and `row_id = item.row_id`.

Pending approval payload:
```
0(1) — no pending approval
1(1) + name_len(2) + name(name_len) + summary_len(2) + summary(summary_len)
```

### 0xAB: gui_agent_help

Help must remain usable when the user is reviewing a file and Chat is hidden. This independent model replaces the former `gui_agent_chat` Help section 0x05; no Help state remains in Chat.

The envelope is `opcode(1) + payload_length(4, big-endian) + payload`. The payload starts with `version(1=1) + visible(1)`. Hidden payloads end there. Visible payloads continue with `group_count(1)`, then each group contains `title_len(2) + title + binding_count(1)` and each binding contains `key_len(1) + key + description_len(2) + description`. Lengths count UTF-8 bytes. Zero groups is valid. Reject unsupported versions, invalid visibility, truncated fields, count mismatches and trailing payload bytes.

Help overlays the existing body without reserving editor rows or changing the draft, selection, input method, mode or keyboard owner. The Go frontend uses the BEAM-authored `agent_help` surface placement, numeric ID 27, with the active pane's fitted content rectangle, or the editor area when the pane is too narrow or short to read Help. Picker and completion retain higher precedence. Native frontends use their existing body allocation. Scrolling is discardable local presentation.

The Help button sends named command `agent_toggle_help`; Close Help sends directional command `agent_dismiss_help`. They do not synthesize question-mark or Escape typing. Covered editing input cannot change or submit the draft, and dismissal restores the same underlying context.


### 0xB6 `gui_task_review`

Review is a special buffer with a native semantic pane on macOS and a tree on the terminal. The editor owns its document, cursor, folds, selection and decisions. The frontend uses the matching committed window for placement, scroll anchor, logical row visibility and input focus. The source pane remains an ordinary editor window.

This `len32` command carries `window_id(u16) + generation(u64) + offer(u64) + selected_line(u32) + closed_groups + replace_nodes(u8) + nodes`. Window and generation zero hide the mounted Review, with no offer, selection, groups or nodes. Selected line `0xFFFFFFFF` means no change is selected. A keyframe or new generation replaces the resident document; changes of selection or disclosure send the same generation with an empty node array. Closed groups are a `u32` count followed by their logical start lines (`u32` each). The independent decision offer changes when the exact eligible target changes.

Each node carries an opaque stable ID, optional parent ID (both `string16`), kind (`u8` enum), logical line (`u32`), flags (`u8`, bit 0 expandable, bit 1 new file), and a `u16`-counted field array. Fields carry role and state (`u8` each), action kind (`u8`), inclusive/exclusive UTF-8 byte bounds (`u32` each) and display text (`string32`). Stationary header and action nodes use reserved logical IDs starting at `0xFFFFFFF0`; these are semantic chrome, not duplicate buffer rows. Body lines start at zero and use the ordinary editor's logical range and fold mapping. The vocabulary is declared in `protocol_schema.toml`.

The `task_review_action` GUI action (`0x80`) carries `window_id(u16) + generation(u64) + offer(u64) + kind(u8)`. Kind 0 presses a displayed field (`line(u32) + field_index(u16)`, zero-based). Close may dismiss that exact document while its Talk pane has keyboard focus; it does not grant permission to act on a decision. Kinds 1, 2, 3 and 5 invoke the focused Review's Keep, Reject, Keep All and Diff keys on the exact offer, with no trailing fields. Keyboard Diff (5) follows the keyboard command path, not the pointer double-click policy. Kind 4 supplies a positive measured column and body-row count (`u16` each) with offer zero. The editor rejects obsolete document identity or decision offers before any focus or data mutation. A fit report applies only to the mounted Review pane; it excludes stationary chrome and does not set scroll position.

### 0xB7 `gui_drop_result`

The BEAM answers each `drop_files` (`0x84`) or `drop_image_data` (`0xB1`) gui_action with one `gui_drop_result` once it has attached, refused or opened the dropped files or raw image bytes. The command is `len32` framed. Its payload is `drop_id(u32) + outcome(u8) + announcement(string16)`. `drop_id` echoes the action's, so a frontend can match the answer to the drop it sent. Outcome `0` means the drop was attached to the composer or Home draft, `1` that the drop was refused and nothing was attached or opened, and `2` that dropped files were opened in an editor pane. `announcement` is the sentence a screen reader speaks, such as "Attached 2 images" or the refusal notice; the frontend posts it as written and decides nothing from it. Only native GUI frontends (macOS and Linux GTK) consume this opcode: a terminal receives dropped files as a paste and never sends `drop_files` or `drop_image_data`.

### 0xBB `gui_structured_list`

`gui_structured_list` (`len32`) is the shared resident list surface introduced for Diagnostics and Quickfix drawers (#6045, #6046) and extended in `protocol_version = 126` to cover Output and Install Output (#6054), Observatory, Edit Timeline and Extension Sidebars (#6056), and `minga_git_extended` Git Status (#6057). The BEAM owns all titles, subtitles, status copy, footer captions, controls, banners, hints, row text, hierarchy, glyphs, tones, flags, sparkline samples, empty-state remedies, selection, current/marked markers and scroll acknowledgement metadata; frontends lay the surface out natively according to the "Drawer", "List row" and "Empty state" anatomy in `docs/design/anatomy.md`.

The envelope is `opcode(1) + payload_length(4, big-endian) + payload`, with fields generated from `docs/protocol_schema.toml`: `surface_id(u8, structured_list_surface) + instance_id(u64) + placement(u8, structured_list_placement) + offer(u64) + focused(u8) + flags(u8) + status(u8, structured_list_status) + status_label(string16) + height_percent(u8) + selected_id(u64) + current_id(u64) + marked_id(u64) + anchor_id(u64) + resume_generation(u32) + scroll_sequence(u32) + title(string16) + subtitle(string16) + footer_caption(string16) + hints(u8 count of structured_list_hint) + controls(u8 count of structured_list_control) + banner(structured_list_banner) + empty(empty_list) + replace_rows(u8) + first_retained_id(u64) + rows(u32 count of structured_list_row) + chrome_anchor(u8, chrome_anchor)`.

**Enums.**
- `structured_list_surface`: `0` `diagnostics`, `1` `quickfix`, `2` `output`, `3` `install_output`, `4` `observatory`, `5` `edit_timeline`, `7` `extension_sidebar`, `8` `snapshot_drawer` (reserved in v142; `6` `git_status` remains retired), `9` `remote_nodes_popover` (v160, #6812).
- `structured_list_placement`: `0` `drawer`, `1` `sidebar` (left), `2` `strip`, `3` `sidebar_right` (version 158, only for surface `7`), `4` `popover` (v160, #6812, chrome-anchored popover). Placement does not participate in action identity. Neither client should infer it from an instance ID, offer, or focus. Production right placement starts in #6728.
- `chrome_anchor`: `0` `none`, `1` `modeline_mcp`, `2` `header_nodes`, `3` `modeline_nodes` (v160, #6812; shared with `gui_popover_card` `0xBC` so popovers anchor to displayed native chrome controls instead of editor cells).
- `structured_list_status`: `0` `ready`, `1` `loading`, `2` `empty`, `3` `error`, `4` `waiting`, `5` `working`.
- `structured_list_control_kind`: `0` `toolbar`, `1` `filter`, `2` `footer`, `3` `row_action`.
- `structured_list_tone`: `0` `none`, `1` `accent`, `2` `error`, `3` `warning`, `4` `info`, `5` `hint`, `6` `success`, `7` `muted`.
- `structured_list_glyph`: `0` `none`, `1` `error`, `2` `warning`, `3` `info`, `4` `hint`, `5` `current_arrow`, `6` `waiting`, `7` `working`, `8` `done`, `9` `failed`, `10` `supervisor`, `11` `buffer`, `12` `agent_session`, `13` `lsp`, `14` `service`, `15` `worker`, `16` `git_modified`, `17` `git_added`, `18` `git_deleted`, `19` `git_renamed`, `20` `git_copied`, `21` `git_untracked`, `22` `git_conflicted`, `23` `debug`.

**Surface flags.** Bit 0 (`0x01`) `requires_focus_for_hit_testing` blocks pointer clicks while `focused == 0` (Diagnostics uses this; Quickfix stays clickable after a jump). Bit 1 (`0x02`) `selection_only_when_focused` shows the selection edge and highlight only while `focused == 1`. Bit 2 (`0x04`) `show_current_arrow` makes `current_id` the sole authority for the leading current-entry arrow on every row (ignoring `row.glyph`), so stepping `current_id` on a `replace_rows == 0` update never leaves a stale arrow on an older retained row. Bit 3 (`0x08`) `follow` keeps the newest row in view when rows append. Bit 4 (`0x10`) `resizable` allows the user to resize the drawer height (`height_percent`). Bit 5 (`0x20`) `contiguous_ids` requires append updates (`replace_rows == 2`) to advance row IDs by exactly 1 with no gaps (used by Install Output). Bit 6 (`0x40`) `selectable_text` allows native text selection inside row text (disabled for Install Output). Bit 7 (`0x80`) `filters_changed` indicates that active surface filters differ from defaults, enabling Reset filters controls.

**Header hints, controls and banner.**
- Each `structured_list_hint` is unchanged (`key(string8) + label(string16) + action_id(string8) + accessibility_label(string16)`). Empty `action_id` is a passive display hint; non-empty `action_id` (such as `"close"`) emits `surface_action` with `row_id = 0`.
- Each `structured_list_control` is `kind(u8, structured_list_control_kind) + key(string8) + label(string16) + value(string16) + action_id(string8) + accessibility_label(string16) + tone(u8, structured_list_tone) + flags(u8)`. Control flags are bit 0 (`0x01`) `active/changed` and bit 1 (`0x02`) `disabled`.
- `structured_list_banner` is `id(u64) + tone(u8, structured_list_tone) + message(string16) + action_id(string8) + action_label(string16)`. `id == 0` means no banner is displayed.

**Rows and retention.** Each `structured_list_row` is `id(u64) + parent_id(u64) + depth(u8) + glyph(u8, structured_list_glyph) + tone(u8, structured_list_tone) + flags(u8) + icon(string8) + title(string32) + subtitle(string32) + badge(string32) + meta(string16) + samples(u8 count of structured_list_sample { value(u16) }) + actions(u8 count of structured_list_control)`. Row flags are bit 0 (`0x01`) `title_accent`, bit 1 (`0x02`) `title_truncate_head`, bit 2 (`0x04`) `tinted`, bit 3 (`0x08`) `edge_mark`, bit 4 (`0x10`) `actionable`, bit 5 (`0x20`) `expandable`, bit 6 (`0x40`) `expanded` and bit 7 (`0x80`) `section_header`.

- Each `(surface_id, instance_id)` retains and hides independently. Singleton surfaces use `instance_id == 0`; `extension_sidebar` may assign distinct non-zero `instance_id` values per sidebar instance. Because `surface_action` (`0x89`) and `surface_action_payload` (`0x8A`) omit `instance_id`, the BEAM must assign distinct non-zero `offer` values across all concurrently displayed structured list instances sharing the same `surface_id` (such as multiple `extension_sidebar` instances) so `(surface_id, offer)` uniquely identifies the target instance. `offer == 0` hides only that `(surface_id, instance_id)` surface. A hidden command carries `replace_rows = 1`, `first_retained_id = 0`, empty `rows`, `hints` and `controls`, blank `banner` and `empty`, and zeroed numeric/string presentation fields.
- `replace_rows == 1` (**replace**): required for a new offer and every keyframe. `rows` holds the complete row list in strictly ascending non-zero `id` order and replaces any retained rows for `(surface_id, instance_id)`.
- `replace_rows == 0` (**keep**): metadata-only update within the same `(surface_id, instance_id, offer)`. The frontend retains its previously committed rows and updates only metadata (focus, flags, status, height, selection, current/marked/anchor IDs, scroll acknowledgements, title, subtitle, footer caption, hints, controls, banner, empty state). If `replace_rows == 0` arrives for a different `(surface_id, instance_id, offer)` or before any rows are resident, the frontend holds no rows; any rows attached to a `replace_rows == 0` command are ignored.
- `replace_rows == 2` (**append**): incremental retention/append update within the same `(surface_id, instance_id, offer)`. The frontend drops retained rows whose `id < first_retained_id` and appends `rows` in strictly ascending order. Requires an already-displayed resident list matching the exact `(surface_id, instance_id, offer)`; an append arriving before any replace, after a hide, or for a different offer is malformed and rejects the frame with `frame_rejected` (`decode_failure`, `retryable_recovery`) so the BEAM responds with a keyframe replace.
- **Per-surface retention invariants:**
  - *Diagnostics and Quickfix (`0`, `1`):* snapshot-oriented (`replace_rows` `1` on new offer/keyframe, `0` on metadata updates).
  - *Output (`2`):* gap-tolerant append (`contiguous_ids` clear). `replace_rows == 2` drops rows with `id < first_retained_id` and appends newly matching rows whose IDs are `>= first_retained_id` and strictly greater than the last retained row ID (if any), ignoring replays with `id <= last_retained_id`.
  - *Install Output (`3`):* strict append (`contiguous_ids` set). On `replace_rows == 2`, after dropping rows with `id < first_retained_id`, the first appended row ID must equal `last_retained_id + 1` (or `first_retained_id`, which must be `>= 1`, when no retained rows remain), and each subsequent row ID must equal `previous_id + 1`.
  - *Observatory, Edit Timeline and Extension Sidebars (`4`, `5`, `7`):* snapshot-oriented (`replace_rows` `1` on snapshot/keyframe, `0` on metadata updates).
  - *Snapshot drawer (`8`):* see [Snapshot drawers](#snapshot-drawers). It never appends.
- Non-zero values in `focused` are treated as set; unknown bits in surface, control and row `flags` are ignored, except for the exact flag byte on snapshot drawer filter metadata below.
- A command whose rows are out of order, carry `id == 0` (any row `id == 0` or `id <= previous_id`), or violate `replace_rows == 2` retention/contiguity invariants is malformed and rejects the frame with `frame_rejected` (`decode_failure`, `retryable_recovery`). Any `replace_rows` value in `3..255` is also malformed and rejects the frame with `frame_rejected` (`decode_failure`, `retryable_recovery`); valid `replace_rows` values are strictly `0` (`keep`), `1` (`replace`), and `2` (`append`).
- `selected_id`, `current_id`, `marked_id`, `anchor_id`, and `banner.id` equal to `0` mean none. An `empty_list` whose `title` is empty means no empty state is shown.

**Actions.** Simple controls emit `surface_action` (`0x89`). For resizable surfaces (`flags & 0x10`, such as Output `surface_id == 2`), dragging or adjusting the drawer divider emits `surface_action` (`0x89`) with `action_id = "resize"` and `row_id` equal to the clamped integer height percentage (`10..60`; values outside `10..60` are malformed). Controls carrying an auxiliary identifier or UTF-8 payload (such as Output `set_query`/`scroll_away`/`observe_viewport`, Git `commit`/`amend`, and custom extension sidebars) emit `surface_action_payload` (`0x8A`). There is no Go TUI placement because the Go TUI was removed in #5639.

<a id="snapshot-drawers"></a>

#### Snapshot drawers

`surface_id = 8` names the ordinary snapshot drawer slot, not the individual feature it displays. A drawer uses `instance_id = 0` and `placement = 0` (`drawer`). This wire ID is not a `gui_surface_layout` surface ID or a `gui_focus_owner` ID; those are separate vocabularies for placement and keyboard focus. The Swift mapping for #6446 is `case snapshotDrawer = 8` in the handwritten `Wire.StructuredListSurface`. The v142 reservation does not change what production sends or what the native views draw until #6446.

Rows arrive in strictly ascending nonzero ID order but need not be contiguous. Grouped drawers use even data-row IDs and reserve `id - 1` for a section header; a header is not an action target. Keep `contiguous_ids` clear and `first_retained_id = 0`. `replace_rows = 2` is malformed on surface `8` and rejects the frame with `frame_rejected` (`decode_failure`, `retryable_recovery`). Output (`2`) still permits gaps when appending; Install Output (`3`) still requires a contiguous log.

| When | Snapshot command |
|---|---|
| Nothing changed since the acknowledged frame | Omit `gui_structured_list` for this slot on the delta. |
| Metadata changed but rows and offer are unchanged | Send the same nonzero offer, `replace_rows = 0`, and no rows. Keep the resident rows and apply the new metadata. |
| Any row content changed, even at the same offer | Send `replace_rows = 1` with the complete snapshot. An open empty list has a nonzero offer, `replace_rows = 1`, and zero rows. |
| The offer changed, or the frame is a keyframe | Send `replace_rows = 1` with the complete snapshot, including an empty snapshot. A keyframe alone does not rotate an unchanged offer. |
| The drawer was hidden or displaced by a different wire surface | Send the hidden command on the delta for the outgoing surface (`offer = 0`, `replace_rows = 1`, blank presentation metadata, no rows). Switching between `8` and Install Output (`3`) hides the outgoing surface independently. |

A new occupant, a close and reopen, restoration after displacement, a remap of a row ID to a different logical target, or a change in the authorized targets gets a fresh, monotonically increasing nonzero offer. A rejected frame does not publish any of its changes to the resident list. A reconnect must not retain a hidden drawer or admit clicks from the retired connection.

Both surface intents target the displayed drawer by `(surface_id, offer)` and carry no `instance_id`. Use `0x89` for a plain click and `0x8A` when the control needs an auxiliary ID or payload. On either opcode, `offer` is a nonzero `u64`, `action_id` is 1 to 255 bytes, and `row_id = 0` means a drawer-level control. A row action uses the positive ID of the offered data row, not its index or the selected row. On `0x8A`, `aux_id` is a `u64` and `payload` is 0 to 65,535 bytes. The drawer defines how to interpret these fields for each action. Unknown actions, disabled controls, headers, missing targets, malformed action payloads and actions blocked by a modal have no effect. All actions require the current row offer from `gui_structured_list.offer`, including `close` and navigation from inside the filter, except the exact Hosts withdrawal and the three filter operations specified below.

**Hosts withdrawals (v149, reserved until #6446).** A displayed Cancel or Disconnect button in the registered Remote Hosts drawer on surface `8` carries an opaque `action_id`. The frontend echoes it unchanged with its original nonzero offer and positive data row ID on plain `surface_action` (`0x89`). The row ID is part of the receipt: it is not a lookup into the current rows. The Editor accepts it only in the same visible Hosts presentation on the same frontend transport, only while the exact originally granted connection is still visible and the original withdrawal is still eligible, and only if modal admission allows it. The withdrawal targets that grant, not the current occupant of the old row or a replacement under the same host name.

An automatic refresh can move the host and rotate the ordinary row offer without invalidating the receipt. If a connection is lost and an automatic retry starts under the same grant, the old Disconnect can still withdraw that grant even when the new row advertises Cancel. If the automatic retry completes under the same grant, the old Cancel can still withdraw that grant even when the new row advertises Disconnect. Accept the originally issued action as captured; do not match it against the new button or rewrite it. This does not restore authority to a retired action.

Removal or loss of eligibility, a Hosts filter change, explicit Refresh, close, displacement, and transport replacement retire the affected receipts. Restoring or reopening a drawer, clearing a filter, and reconnecting cannot reauthorize a retired receipt. A duplicate after grant retirement is inert. An in-place frame reset on the same transport does not by itself retire a still-live Hosts presentation. A blurred but visible drawer remains distinct from a hidden or displaced one; modal priority still applies.

This exception does not admit a payload action, another drawer, Connect, Retry, passive row selection, filter intents, or other stale row actions. It adds no fields, opcode, or grant format. Existing surface-3 Hosts production behavior is unchanged by this reservation; #6446 moves Hosts to surface `8` and removes its surface-3 path. Install Output keeps its separate stale-close rule below.

**Filter identity (v144, reserved until #6446).** The Editor advertises a separate filter offer so a refresh can change the row offer without ending an edit. An open, focused snapshot drawer with one enabled top-level `filter` control named `set_query` must include exactly one `filter_offer` record in the same top-level `controls` array, even while the field is inactive and before any text is typed. No other snapshot drawer command carries that record. The `set_query` control still carries the query and its own active flag; its `value` does not carry the offer.

| `structured_list_control` field | Required metadata value |
|---|---|
| `kind` | `filter` (`1`) |
| `action_id` | `filter_offer` |
| `value` | Canonical ASCII decimal for a nonzero `u64`: `[1-9][0-9]*`, at most `18446744073709551615` |
| `flags` | Exactly `0x02` (disabled as an action) |
| `tone` | `none` (`0`) |
| `key`, `label`, `accessibility_label` | Empty |

On surface `8`, `filter_offer` is reserved for this metadata, not an action name in rows, hints, banners, or other controls. A missing required record, an unexpected or duplicate record, or a record with any wrong field (including zero, leading zeros, a sign, whitespace, non-ASCII digits, or overflow) rejects the whole frame with `frame_rejected` (`decode_failure`, `retryable_recovery`). Shared Rust chrome validates it before commit and projects only the typed nonzero offer to Swift and GTK. The metadata never appears as a button, accessibility element, or shortcut and is never sent back as an action.

Text changes send `0x8A` with `"set_query"`, `row_id = 0`, `aux_id = 0`, and UTF-8 query text in `payload` (which can be empty). Finishing or clearing sends `0x89` with `"finish_filter"` or `"clear_filter"` and `row_id = 0`; `0x89` does not carry text. These operations echo exactly the filter offer that authorized the captured callback, not a row offer and not an offer read from a newer presentation. The Editor requires its exact current filter offer and still checks focus, modal ownership, and payload. Return can finish an activated field even if no query was sent.

Ordinary row refreshes and unchanged keyframes keep the filter offer, even when the Editor has advanced beyond the last frame the client committed. Blur, disabling the field, finish, clear, close, displacement, and retirement of the connection end the offer; the next eligible edit receives a fresh one, even if the field looks identical and remains available after finish. On a valid commit with the same filter offer, a native field already activated by keyboard or pointer keeps its edit state. A valid loss or change of offer retires its local focus, draft, and callback authority. A new offer alone never takes native focus. Delayed callbacks are discarded or keep their original captured authority and are rejected at delivery; they must never acquire the replacement offer. See `specs/snapshot-drawer-filter/` for the ordering model and native handoff.

Install Output has a different exception: a plain `0x89` `"close"` addressed to surface `3`, with `row_id = 0` and a nonzero offer, can close the displayed installer log even if its offer advanced. Retry, selection and other installer actions still require the current offer. That exception does not apply to snapshot drawers or to Output.

### 0xBC `gui_popover_card`

`gui_popover_card` (`len32`) is the shared popover card surface introduced for hover, signature help, float popups and extension panels (#6045, #6058). The BEAM owns all titles, subtitles, badges, actions, block content, tones, flags, placement and sizing hints; frontends lay the surface out natively.

The envelope is `opcode(1) + payload_length(4, big-endian) + payload`, with fields generated from `docs/protocol_schema.toml`: `surface_id(u8, popover_card_surface) + card_id(u64) + offer(u64) + placement(u8, popover_placement) + size_hint(u8, popover_size) + extent_kind(u8, popover_extent_kind) + extent_value(u16) + anchor_row(u16) + anchor_col(u16) + focused(u8) + flags(u8) + scroll_offset(u16) + title(string16) + subtitle(string16) + badge(string16) + actions(u8 count of popover_action) + blocks(u32 count of popover_block) + chrome_anchor(u8, chrome_anchor)`.

**Enums.**
- `popover_card_surface`: `128` `hover`, `129` `signature_help`, `130` `float_popup`, `131` `extension_panel`, `132` `mcp_status` (v160, #6812). These values are disjoint from `structured_list_surface` (`0..127`) so `surface_action` (`0x89`) unambiguously names a single archetype.
- `popover_placement`: `0` `anchored_above`, `1` `anchored_below`, `2` `floating`, `3` `dock_bottom`, `4` `dock_right`, `5` `anchored_chrome` (v160, #6812).
- `chrome_anchor`: `0` `none`, `1` `modeline_mcp`, `2` `header_nodes`, `3` `modeline_nodes` (v160, #6812; placed at the end of the base fields before the optional `flags >= 128` `payload_actions` tail).
- `popover_size`: `0` `compact`, `1` `medium`, `2` `large`.
- `popover_extent_kind`: `0` `auto`, `1` `percent`, `2` `lines`.
- `popover_tone`: `0` `none`, `1` `accent`, `2` `muted`, `3` `error`, `4` `warning`, `5` `info`, `6` `hint`, `7` `done`, `8` `minga`, `16` `syntax_keyword`, `17` `syntax_function`, `18` `syntax_type`, `19` `syntax_string`, `20` `syntax_number`, `21` `syntax_comment`, `22` `syntax_operator`, `23` `syntax_constant`, `24` `syntax_variable`, `25` `syntax_punctuation`, `26` `syntax_attribute`, `27` `syntax_module`.
- `popover_block_kind`: `0` `paragraph`, `1` `heading`, `2` `code`, `3` `code_header`, `4` `blockquote`, `5` `list_item`, `6` `rule`, `7` `key_value`, `8` `table_header`, `9` `table_row`, `10` `progress`, `11` `tree_row`, `12` `empty`.

**Surface flags.** Bit 0 (`0x01`) `selectable_text`, bit 1 (`0x02`) `protect_caret`, bit 2 (`0x04`) `dismiss_on_outside_click`, bit 3 (`0x08`) `occlude_pointer`, bit 4 (`0x10`) `no_shadow`. Bit 7 (`0x80`) signals a payload action tail. Unknown flag bits are ignored, and non-zero values in `focused` are treated as set.

**Actions.** Each `popover_action` is `action_id(string8) + label(string16) + key(string8) + accessibility_label(string16) + tone(u8, popover_tone)`. An enabled footer action without a declaration emits `surface_action` (`0x89`) with the displayed `surface_id`, `offer`, `action_id`, and `row_id = 0`. Footer presentation, shortcuts, and accessibility labels use the same fields with either input form.

**Blocks and spans.** Each `popover_block` is `kind(u8, popover_block_kind) + tone(u8, popover_tone) + flags(u8) + level(u8) + value(u16) + id(u64) + label(string16) + text(string32) + spans(u16 count of popover_span) + cells(u8 count of popover_cell { text(string16) })`. Block flags are bit 0 (`0x01`) `selected`, bit 1 (`0x02`) `expandable`, bit 2 (`0x04`) `expanded` and bit 3 (`0x08`) `compact_hide`. `level` is heading level `1..6` for `heading` and zero-based depth for `tree_row`. `value` is basis points `0..10000` (`0.00%..100.00%`) for `progress`, with frontends clamping values above `10000` to `100%`, and is unused (reserved) on other block kinds. When rendering a block's inline body, frontends render `spans` when non-empty and otherwise fall back to `text`. For `label` and `text`, `key_value` uses `label` as the key and `text` as the value, `progress` uses `label` as the caption and `text` as the formatted value or fallback, `empty` uses `label` as the heading and `text` as the explanation, and `code_header` uses `label` as the language. Each `popover_span` is `tone(u8, popover_tone) + flags(u8) + link_id(u64) + text(string32)`. Span flags are bit 0 (`0x01`) `bold`, bit 1 (`0x02`) `italic`, bit 2 (`0x04`) `monospace`, bit 3 (`0x08`) `underline` and bit 4 (`0x10`) `selected_link`. A `link_id` of `0` marks a non-interactive span; `link_id > 0` makes the span clickable and routes `surface_action` (`0x89`) with `action_id = "link"` and `row_id = link_id`, and multiple wrapped fragments sharing the same `link_id` highlight together when `selected_link` is set.

**Hiding and identity.** `offer == 0` hides only the card matching the exact `(surface_id, card_id)` key. The singleton surfaces (`hover`, `signature_help` and `float_popup`) use `card_id == 0`. The `extension_panel` assigns a non-zero `card_id` to each panel instance, so hiding a panel affects only that instance. A hidden command uses zero and empty presentation values and clears the tail bit. Both action forms omit `card_id`, so the BEAM assigns distinct non-zero offers to cards on the same surface. On surface `131`, an offer stays tied to its exact authorized controls, including their input forms, until it retires. A new binding or reopened card gets a fresh offer.

**Declared footer payloads (v154, reserved until #6457).** The base fields end with `blocks` followed by `chrome_anchor(u8, chrome_anchor)` (v160, #6812). When bit 7 is set, append `payload_actions(u8 count of popover_payload_action)` after `chrome_anchor`. Each entry is `action_index(u8) + row_id(u64) + aux_id(u64) + payload(string16)`. With bit 7 clear, the body ends after `chrome_anchor`. The tail is inside the existing `len32` envelope.

The typed BEAM producer derives bit 7 from whether validated declarations are present. A producer that accepts the flag and declarations separately must reject a disagreement before calling the generated encoder, which reads the bit to decide whether to write the tail.

Only a visible `extension_panel` card with a nonzero `card_id` and `offer` may carry the tail. Its count must be in `1..length(actions)`. Each index is a distinct zero-based position in that command's footer `actions` array. The target must be an offered footer button with a unique, nonempty UTF-8 `action_id` in that array. An extension-panel footer entry with an empty `action_id` presents a disabled button. It retains its presentation fields and cannot emit either action form or carry a payload declaration. Headings, links, generated chrome controls, and omitted actions are also ineligible. Labels may repeat, and a second card may use the same action ID under its own offer. The payload is valid UTF-8 encoded in 0 to 65,535 bytes. A declaration with zero payload bytes still selects `surface_action_payload` (`0x8A`).

Decode the entire command and validate all its declarations before publishing the frame. Check `(surface_id, offer)` uniqueness across the resulting set of visible extension-panel cards, including cards a delta retains. If two cards share the same pair, reject the entire frame. A missing or truncated tail, unexpected trailing bytes, duplicate index, missing or ineligible target, wrong surface, invalid UTF-8, or other invalid declaration also rejects the entire frame with `frame_rejected` (`decode_failure`, `retryable_recovery`). Keep the last good presentation and its action map. An encoder must reject a payload above 65,535 bytes before publishing the frame.

Pointer, accessibility, and keyboard activation capture the same control in the same committed native presentation. A declared control sends `0x8A` with the captured `surface_id`, `offer`, and `action_id`, plus the declared `row_id`, `aux_id`, and original payload bytes. A delayed callback may be discarded or send that exact captured input. It cannot read a replacement card, use mutable defaults, infer input from presentation text, or retry a refused payload as `0x89`. The Editor checks the committed card and control binding, including the wire form and exact fields, and requires the live source, visibility, eligibility, and modal state. An action that changed input form or declaration needs a fresh offer even if its control still looks the same.

### 0xBD `gui_new_project_modal`

`gui_new_project_modal` (`len32`) is the window-level New project dialog carried on `MingaEditor.State.ModalOverlay` (#6092, #6093). It renders over any active surface rather than only inside `*home*`. The BEAM owns path resolution, existing-git detection, `Trust.broad?/1` guardrails, submitting state, button labels, shortcut hints, and creation steps.

The envelope is `opcode(1) + payload_length(4, big-endian) + payload`, with fields generated from `docs/protocol_schema.toml`: `visible(u8) + is_existing_git(u8) + submitting(u8) + can_submit(u8) + title(string16) + path_text(string16) + resolved_path(string16) + error(string16) + status_text(string16) + create_hint(string16) + submit_label(string16) + submit_key(string8) + cancel_label(string16) + cancel_key(string8) + steps(u8 count of new_project_step { label(string16) }) + generation(u32) + acknowledged_edit_seq(u32)` (mirroring `gui_picker`).

**Edit-echo reconciliation.** Ordinary validation updates (`update_path`) keep `generation` unchanged and echo `acknowledged_edit_seq` from `aux_id` on `surface_action_payload` (`0x8A`, `surface_id = 193`, `action_id = "change"`), so frontends ignore delayed validation errors while newer edits are in flight. Deliberate authoritative changes (open, entering `submitting`, async submit failure) increment `generation` so frontends immediately adopt the BEAM's authoritative `path_text` even if a keystroke raced ahead.

**Visibility and booleans.** `visible == 0` hides the modal; for hidden commands the BEAM emits zero and empty values for all remaining fields, and decoders and frontends treat `visible == 0` as hidden regardless of trailing fields. Non-zero values in `visible`, `is_existing_git`, `submitting`, and `can_submit` are treated as true.

**State mapping (`start.new_project`).** For a valid new path, `resolved_path` is the normalized display path (for example `"~/code/pulse-cli"`), `status_text` is the preview line (for example `"Creates ~/code/pulse-cli"`), `steps` holds the step pills (for example `"1. mkdir -p"`, `"2. git init"`, `"3. Register and open Home"`), `submit_label` is `"Create project"`, `submit_key` is `"↩"`, and `can_submit` is `1`. When an existing git repository is detected, `is_existing_git` is `1`, `status_text` explains the existing repo, `create_hint` notes that `git init` will be skipped, `submit_label` is `"Open project"`, and `steps` is empty. While creating, `submitting` is `1`, `can_submit` is `0`, `submit_label` is `"Creating…"`, and `submit_key` is empty. When validation fails (empty path, `~`, `/`, or broad path), `error` carries the inline guardrail message and `can_submit` is `0`.

**Emitted actions.** Editing the input emits `new_project_modal_change` (`0x91`), confirming emits `new_project_modal_submit` (`0x92`), and cancelling or pressing Escape emits `new_project_modal_cancel` (`0x93`). This opcode is inert during the spec step: Swift skips `0xBD` by its `len32` framing and the Rust wire crate decodes it with the generated decoder. There is no Go TUI placement because the Go TUI was removed in #5639.

### 0xBE `gui_onboarding`

`gui_onboarding` (`len32`) is the semantic payload for the `Servus.` onboarding wizard (#6085, `start.onboarding.keys` and `start.onboarding.appearance` in Slice 1, extensible to `:ai`, `:integrations`, and `:extras` in Slices 2 through 4 without re-versioning the shell protocol). The BEAM owns the ordered step list, draft options, rollback snapshot, shortcut formatting via `Minga.Keymap.ShortcutDisplay`, `custom_font_status`, `ConfigPreviewLine` tokens, inline `save_error`, and platform-gated copy.

The envelope is `opcode(1) + payload_length(4, big-endian) + payload`, generated from `docs/protocol_schema.toml`. Top-level fields are `visible`, `step_index`, `steps`, `header` (`onboarding_header`), `keys` (`onboarding_keys_section`), `appearance` (`onboarding_appearance_section`), `config_preview_lines`, `nav` (`onboarding_nav`), `ai` (`onboarding_ai_section`), `finish` (`onboarding_finish_result`), `font_selection_seq` (`u32`, `0` until acknowledged from `surface_action_payload` `194` `"set_font_family"`), `integrations` (`onboarding_integrations_section`), and `extras` (`onboarding_extras_section`), with `ai`, `finish`, `font_selection_seq`, `integrations`, and `extras` strictly appended after the earlier fields so the wire layout stays append-only. Grouping into sub-structs adds zero wire framing bytes and keeps every generated struct at 14 fields or fewer so Aeneas elaborates derived `PartialEq` impls cleanly. All nested arrays use flat named structs (`onboarding_step`, `onboarding_key_hint`, `onboarding_editing_model_option`, `onboarding_preview_row`, `onboarding_palette_item`, `onboarding_theme_option`, `onboarding_font_option`, `onboarding_token`, `onboarding_config_preview_line`, `onboarding_ai_plugin`, `onboarding_api_key_provider`, `onboarding_saved_api_key`, `onboarding_gateway_model`, `onboarding_mcp_harness`, `onboarding_remote_host`, `onboarding_extension_option`, `onboarding_finish_task`).

**Visibility and booleans.** `visible == 0` hides the wizard; for hidden commands the BEAM emits zero and empty values for all remaining fields, and decoders and frontends treat `visible == 0` as hidden regardless of trailing fields. Non-zero values in `visible`, `completed`, `selected`, `muted`, `bundled`, `installed`, `custom_font_selected`, `custom_font_focused`, `is_active_step`, `font_ligatures`, `can_back`, `can_next`, `can_toggle`, `tools`, `expanded`, `has_existing`, `has_token`, `can_verify`, `has_draft`, `can_retry`, `can_open_home`, `can_continue_to_home`, `detected`, `selectable`, `has_port`, `can_add_remote`, `install_cli`, `cli_already_installed`, `sandbox_enabled`, `sandbox_available`, `recommended`, and `supports_hex` are treated as true.

**Semantic roles only.** No raw RGB hex values and no raw secret values cross the wire in `gui_onboarding`. `theme_options` carry semantic theme IDs (`catppuccin_frappe`, `catppuccin_latte`, `astrodark`) so frontends render swatches from their theme palettes, and leaving all three unselected preserves a custom active `theme` on `:setup`. `onboarding_key_hint` and `onboarding_token` carry `onboarding_tone` values (`0` none, `1` accent, `2` muted, `3` error, `4` warning, `5` info, `6` hint, `7` done, `8` minga, `16..27` syntax roles).

**Step 1 and Step 2 details.** Step 1 carries `editing_model` (`0` vim, `1` cua), `editing_model_options`, `preview_title`, `preview_badge`, `preview_rows`, `palette_title`, `palette_crumb`, and `palette_items` with live-trie shortcuts (Linux CUA uses `⌃` chords with zero `⌘` glyphs). Step 2 carries `theme`, `theme_options`, `font_family`, `font_options` (`u16` count to accommodate >255 installed monospace families), `custom_font_selected`, `custom_font_text`, `custom_font_focused` (driving text-input focus isolation), `custom_font_status` (`0` empty, `1` found, `2` not_found), `custom_font_status_text`, `font_size` (clamped by the BEAM to `6..72` pt), `font_ligatures`, `font_zoom_hint` (`"⌘+ and ⌘- zoom live anytime"` on `:macos`, `""` on `:gtk4` / non-macOS), `ligature_sample`, `config_preview_lines` (`config.exs` preview), and `sample_lines` (Step 2 code sample reusing `onboarding_config_preview_line` with `twist_kind`: `0` none, `1` single, `2` head, `3` body, `4` last).

**Step 3 (`ai`) and shared Finish (`finish`) details (#6181).** Step 3 carries official plugin rows (`plugins` with `cli_status`: `0` unknown, `1` detected, `2` missing, `cli_status_text`, `install_guidance`, `selected`, and ADR-0003 `restart_hint`), `apple_intelligence` (`visible == 0` omits the row on Linux/non-macOS; `status`: `0` checking, `1` available, `2` unavailable; `reason`, `selected` for drafting `apple:system` as the new-conversation default, `can_toggle`, `source_label` when another config source already selects Apple, and `label`), `oauth` (`status`: `0` idle, `1` waiting, `2` signed_in, `3` failed; inline `error`, `status_label`, and `action_label`), `api_key_providers` and BEAM-masked `saved_api_keys` (`masked_value` only, zero raw secrets), `gateway` (`expanded`, `has_existing`, `existing_guidance` pointing users to `config.exs` for endpoint edits/removal and `/model` for token replacement/reconnect, new-gateway draft `name`, `base_url`, `has_token` presence flag only, `verify_status`: `0` idle, `1` verifying, `2` verified, `3` failed, `verify_error`, `validation_error`, `discovered_models`, `manual_models` with `context_window` and `max_output` in `u32` where `0` means catalog default, `can_verify`, and `has_draft`), `credentials_note` (explaining that immediate API key saves and completed OAuth sign-ins survive wizard cancel), and `config_preview_footnote` (truthfully naming `credentials.json`, `oauth.json`, and immediate actions surviving cancel). `gateway.can_verify` reflects the BEAM-known prerequisites (valid unused name, valid HTTPS `base_url`, and not currently verifying); frontends enable `Verify /models` when `gateway.can_verify && (hasLocalNonEmptyToken || gateway.has_token)` so the button can become enabled before the raw bearer token crosses the wire. Outside the step sections, `finish` carries `phase` (`0` idle, `1` running, `2` completed, `3` failed), `apply_outcome` (`0` pending, `1` applied, `2` rejected, `3` partially_applied, `4` saved_for_next_launch), BEAM-owned `status_text`, `recovery_text`, and `restart_summary`, plus `can_retry`, `can_open_home`, and `can_continue_to_home`. A save failure leaves `apply_outcome == 0` (`pending`) because reload/Apply never ran, sets `phase == 3` (`failed`), and keeps `can_open_home == 0` and `can_continue_to_home == 0` so Home actions stay disabled; `apply_outcome == 2` (`rejected`) is reserved strictly for Apply after a successful Save. Existing `nav` flags cover editing and dismissal.

**Step 4 (`integrations`) details (#6182).** Step 4 is strictly appended after `font_selection_seq` and carries `mcp_mode` (`onboarding_mcp_mode`: `0` off, `1` read_only, `2` sessions), BEAM-owned plain-English `mcp_summary`, `harnesses` (`u8` count of `onboarding_mcp_harness` entries carrying `id`, `label`, `detected`, `selectable`, `selected`, `install_hint`, latest Finish `result` as `onboarding_mcp_harness_result`: `0` none, `1` configured, `2` failed, `3` skipped, and `result_detail`; file-backed targets keep `selectable == 1` even when `detected == 0`, while missing CLI-backed targets carry their `install_hint`), `remote_hosts` (`u16` count of `onboarding_remote_host` entries carrying `id`, `display`, `host`, `user`, `has_port`, and `port`, where `has_port == 0` distinguishes an unspecified port such as `dev@box` from explicit ports such as `dev@box:22` or `dev@box:2222` so they stay distinct endpoint identities), `remote_draft`, `can_add_remote`, and inline SSH validation `remote_error`. Overall Finish progress, restart status, and recovery actions (including selective retry) stay on the shared `finish` struct from #6181.

**Step 5 (`extras`) details (#6183).** Step 5 is strictly appended after `integrations` and carries `Install minga CLI` state (`install_cli`, `cli_already_installed`, and BEAM-owned `cli_status_note` so Homebrew or distro package-managed launchers report as already installed), `Agent safety` state (`approval_mode` as `onboarding_approval_mode`: `0` none, `1` destructive, `2` all_preserved, preserving `:all` from existing configs without forcing a silent downgrade; `sandbox_enabled`; `sandbox_available`; and BEAM-owned `sandbox_status_note` and `sandbox_tooltip` explaining Seatbelt/bwrap rules and effective unconfined fallback behavior when unavailable), optional editor extension controls (`extension_source` as `onboarding_extension_source`: `0` hex, `1` git; and `extensions`, a `u8`-counted array of `onboarding_extension_option` entries carrying `id`, `label`, `recommended`, `selected`, `supports_hex`, and `supported_sources_note`), and ordered `finish_tasks` (`u8`-counted array of `onboarding_finish_task` entries carrying stable `id`, `label`, `status` as `onboarding_finish_task_status`: `0` pending, `1` running, `2` done, `3` background, `4` saved_for_next_launch, `5` blocked, `6` failed, and inline `detail`). The overall Finish phase, `apply_outcome`, message copy, restart summary, retry availability, and Home permissions remain on the shared top-level `finish` struct from #6181.

**Emitted actions.** Onboarding navigation, editing model, theme, preview copy, available fonts, and the [checked onboarding clicks](#checked-onboarding-clicks) use `surface_action` (`0x89`) or `surface_action_payload` (`0x8A`) on singleton surface `194` (`SURFACE_ONBOARDING`, `offer = 1`). Frontends report detected monospace families using `set_available_fonts` so the BEAM populates `font_options` and computes `custom_font_status` (`empty`, `found`, `not_found`) case-insensitively. Inline font-size text entry stays local until `↩` or blur commits `set_font_size`. Native zoom and the Swift View menu keep their dedicated action.

Step 4 sends `set_mcp_server` (`0x89`, `row_id` = `onboarding_mcp_mode` in `0..2`), `remote_host_focus` (`0x89`, `row_id` = `focused ? 1 : 0`), and `remote_host_add` (`0x89`, `row_id = 0`). It sends `toggle_mcp_harness`, `remote_host_change`, and `remote_host_remove` on `0x8A` with `row_id = 0` and `aux_id = 0`; their payloads are the harness ID, draft host text, and host ID respectively. Step 5 sends `set_install_cli` and `set_sandbox_enabled` on `0x89` with `row_id = enabled ? 1 : 0`, `set_agent_approval` with `row_id` = `onboarding_approval_mode` in `0..2`, and `set_extension_source` with `row_id` = `onboarding_extension_source` in `0..1`. `toggle_extension` uses `0x8A` with `row_id = 0`, `aux_id = 0`, and the extension ID as `payload`. The shared Finish result uses `retry_failed` and `open_home` from the same checked clicks table.

Step 3 keeps its dedicated OAuth, API key, gateway update, verify and discard, and AI input focus actions. Raw secrets cross the wire only on the explicitly submitted write-only API key save and gateway `set_token` actions. The `0xAB` entry in the GUI action table specifies when to send or omit a token.

### 0xAC: gui_tasks_drawer

`*minga-tasks*` lists every task Minga is working on, so one place can show and answer all of them. The BEAM decides every word, the order (needs-you first), the selection, each row's actions and the drawer's views; frontends lay it out by the "Drawer" and "List row" anatomy in `docs/design/anatomy.md` and draw the state marks from the design tokens.

The envelope is `opcode(1) + payload_length(4, big-endian) + payload`, with the fields generated from `docs/protocol_schema.toml`: `visible(1) + focused(1) + name(string8) + title(string16) + note(string16) + counts(u8 count of state(1) + count(2)) + hints(u8 count of key(string8) + label(string16)) + rows(u16 count of row) + view(1) + view_title(string16) + view_lines(u16 count of line) + view_offset(2) + prompt(string16) + has_empty(u8) + empty(empty_list) + key_offer(u64)`. A row is `id(string8) + depth(1) + flags(1) + state(1) + title(string16) + words(string16) + age(string8) + detail(u8 count of line) + actions(u8 count of key(string8) + label(string16)) + approval_offer(u64)`. A line is `text(string16) + number(u32)`: `number` is the line's number in the file a request's diff changes, `0` when the line is not a file line (always `0` in a row's detail).

- `state` is the design-token state wire byte (`docs/design_tokens.toml`, `[[states]].wire`); `0` is no state.
- Row flags: bit 0 marks the last subagent of its task (draw `└─`), bit 1 the selected row.
- `note` names a drawer this one hid ("Messages hidden · q returns"); `prompt` is a question the drawer is asking (a stop to confirm, or the shown request's question naming its operation and exact path, such as "Create lib/a.ex?"). Both are empty when there is none.
- `view` is `0` for the list, `1` for the selected request's diff and `2` for a task's output; a diff or output shows `view_title` over `view_lines` from `view_offset`.
- A hidden drawer sends `visible = 0` and empty fields.
- `approval_offer` names the request shown by that row, not the row itself. `key_offer` names the request shown by the selection or open diff, or the separate Stop confirmation. Zero indicates no decision offer. A diff cannot show a replacement request.

The terminal reserves the drawer's rows: the Go frontend draws it in the `tasks_drawer` surface placement, numeric ID 28, a real split above the timeline and footer. Native frontends draw it as a view beneath the editor, so the reported grid shrinks. The frontend sends the hit row and its displayed offer for a click, or the raw key and the committed key offer when `gui_focus_owner` assigns Tasks the keyboard (surface 14). The BEAM resolves the key binding and rejects missing or stale offers for decisions.

### 0xAE: gui_agent_queue

The conversation queue sits above the composer. The BEAM ships all pending and recently removed messages, even if only a few rows fit. The frontend owns the block height and local scroll offset. Keyboard focus is the `gui_focus_owner` surface `15` with the editor-view responder, not the composer.

The envelope is `opcode(1) + payload_length(u32) + payload`. A hidden queue sends exactly `visible = 0` and nothing else. A visible queue sends these fields in order, with big-endian numbers:

| Field | Encoding |
|---|---|
| Visibility, focus | `visible(u8) = 1 + focused(u8)` |
| Conversation | `workspace_id(u32) + record_id(string16)` |
| Header | `title(string16) + summary(string16) + removed_note(string16)` |
| Selection | `selected_id(u64)`, `0` for no pending selection |
| Hints | `count(u8)` then `action(u8) + key(string8) + label(string16)` for each |
| Pending and removed lists | Each has its own `count(u8)`, then `id(u64) + revision(u64) + kind(u8) + label(string8) + preview(string16) + attachment_count(u16) + more_lines(u16) + send_now(u8) + attachments` per row, where `attachments` is `count(u8)` then `label(string16)` for each |
| Empty state | Shared `empty_list`; a blank title means absent |

Row kind is `0` for steering and `1` for a future turn. A row's label is display text, never an activation target. `preview` is the message's first lines as typed, at most four, separated by `\n` with indentation kept; `more_lines` counts the lines it leaves out, which frontends show as "N more lines". `attachments` names what goes with the message, in order, at most 32, and frontends draw each label as written. `send_now` is 1 on a row that can be sent now (a message waiting for the turn to end while Minga works): frontends offer its send-now control only then. The row fields after `attachment_count` were added in protocol 109 (#5433). `agent_queue_action` carries the exact conversation, selected or clicked pending row, and the removed row to put back. Put back into a queue with nothing waiting carries no pending row. Follow the selected pending row when its identity changes. Wheel movement within the block is local and does not scroll the transcript.

### 0xAF: gui_subagent_peek

The parent remains an ordinary Agent conversation. This `len32` command adds subagent activity rows and at most one child pane. A step label is a single assignment or a batch count. Starting at version 141, the report begins with the delegated request's state word and may append counts after ` · `. The ordinary transcript tool summary supplies the role label for a single assignment. The full fields and lengths are in `docs/protocol_schema.toml`. The parent window ID and each step's transcript entry ID identify the row. The child token, not its title or sibling index, identifies the exact invocation. An empty token offers no child to inspect.

The pane names both window rectangles and carries the immutable result separately from live activity. Brief carries the child's original instructions and shared context. If the first user message matches that prompt, the frontend presents it in Brief instead of repeating it in activity. A different first message remains visible. Flag bits `0` through `4` mean focused, composer editing, Brief open, send pending, and Result present. Cursor coordinates are a zero-based line and UTF-8 byte column.

### 0xB0: gui_subagent_peek_transcript

The child uses the `gui_agent_transcript` payload (0x86) with its own epoch and base. When a frame changes or closes the pane token, the frontend drops the previous child store. A new child may be visible with no transcript while its reader attaches. Its first transcript update must be a full replace, even if its epoch and message IDs match the previous child. The BEAM sends changed peek metadata before its child transcript update, and a rejected frame changes neither transcript.

### 0xC4: gui_subagent_peek_details

This `len32` schema-generated command (protocol version 155, #6521) delivers the selected child's structured metadata and brief markdown separately from `gui_subagent_peek` (`0xAF`), which stays unchanged. Its fields are `window_id(u16)`, `token(string16)`, `assignment(string32)`, `model(string16)`, `model_source(u8, subagent_setting_source)`, `thinking_level(string16)`, `thinking_source(u8, subagent_setting_source)`, and `brief_blocks(counted_array<u16, brief_markdown_block>)`. The full struct layouts live in `docs/protocol_schema.toml`.

Frontends match details strictly by `(window_id, token)` against the currently displayed child pane from `0xAF`; a stale or non-matching `token` is ignored so delayed details never paint over another child. `subagent_setting_source` is closed: `0 = unavailable`, `1 = unsupported`, `2 = inherited`, and `3 = explicit`. When `model_source` is `unavailable` (`0`), `model` must be empty (`""`) and frontends never fall back to displaying the parent session's model. When `thinking_source` is `unavailable` (`0`) or `unsupported` (`1`), `thinking_level` must be empty (`""`).

`brief_blocks` is ordered assignment-first and uses `brief_markdown_block_kind`, which matches the `0x86`/`0xB0` markdown block kind bytes 1:1: `1 = paragraph`, `2 = heading`, `3 = list_item`, `4 = blockquote`, `5 = rule`, `6 = spacer`, `7 = code_block`, and `8 = table`. Each `brief_markdown_block` carries `block_id(u32)`, `kind(u8)`, `level(u8)`, `flags(u8)`, `number(u32)`, `language(string16)`, `code(string32)`, `runs(counted_array<u16, brief_styled_run>)`, `lines(counted_array<u16, brief_styled_line>)`, `header_cells(counted_array<u8, brief_table_header_cell>)`, and `rows(counted_array<u16, brief_table_row>)`.

Per-kind field semantics match `0x86`/`0xB0`: `level` carries heading level (`1..=6`) for `heading`, nesting/indent depth for `list_item`, spacer height for `spacer`, and `0` otherwise. `flags` uses bit `0x01` to mean ordered (versus unordered) for `list_item` and complete (versus streaming or incomplete) for `code_block`, and is `0` otherwise. `number` carries the `u32` ordinal for `list_item` (matching `0x86`/`0xB0`'s `ordinal(u32)`) and is `0` otherwise. For `code_block`, `language` carries the syntax language label, `lines` carries syntax-highlighted lines and is authoritative for display whenever non-empty, and `code` carries the raw literal source text for selection, copy, and plain fallback when `lines` is empty. For text blocks (`paragraph`, `heading`, `list_item`, `blockquote`), `lines` is used when non-empty and `runs` otherwise.

Each `brief_styled_run` carries `text(string32)`, `fg(rgb)`, `bg(rgb)`, `flags(u8)`, and `url(string16)`. `text` is `string32` so long runs do not require splitting. `flags` reuses the `0x86`/`0xB0` styled-run bit definitions: `0x01` = bold, `0x02` = italic, `0x04` = underline, `0x08` = link URL present, and `0x10` = code run (monospaced, preserve whitespace; a run-level hint only that must never infer fenced block boundaries). Because `brief_styled_run` is a fixed schema struct, `url` is always present on the wire: empty (`""`) when `flags & 0x08 == 0`, and carrying the link target when `flags & 0x08 != 0`.

Table blocks (`kind = 8`) mirror the v150 GFM table contract using `header_cells` and `rows` (`rows` may be empty for header-only GFM tables). Each `brief_table_header_cell` carries `alignment(u8, brief_table_alignment)` (`0 = none`, `1 = left`, `2 = center`, `3 = right`; out-of-range bytes are rejected as a closed enum) and `runs(counted_array<u16, brief_styled_run>)`, so alignments and header cells cannot diverge in length. Each `brief_table_row` carries `cells(counted_array<u16, brief_styled_line>)` (using a `u16` wire count so every counted-array element struct has `min_size >= 2` for automatic round-trip proofs). Validation enforces `column_count` (`header_cells.len()`) in `1..=64`, rectangular rows (`row.cells.len() == header_cells.len()`), and `MAX_TABLE_CELLS = 1024` (`column_count * (1 + row_count) <= 1024`, checked overflow-safely as `row_count >= 1024 || row_count + 1 > 1024 / column_count`).


### 0x79 — gui_gutter_separator

Gutter separator column position and color.

```
opcode(1) + col(2) + r(1) + g(1) + b(1)
```

`col` is the cell column at the right edge of the gutter (0 = no separator visible). Color is 24-bit RGB.

### 0x7A — retired BEAM-to-frontend command

Protocol version 156 retires standalone `gui_cursorline`. This slot is unavailable for reuse. An inbound `0x7A` now stops the packet under the unknown-command rule; the `gui_action` sub-opcode `0x7A` still targets Act menu items. The cursorline still travels in window content and overlay delta sections.

### 0x7B — gui_gutter (sectioned format)

Structured gutter data for line numbers, signs, and authorship. Each editor pane receives its own window ID and screen position. The sectioned envelope is `opcode(1) + section_count(1) + sections...`. Each section starts with `id:u8 + size:u16`.

| Section ID | Name | Content |
|-----------|------|--------|
| 0x01 | Window | window_id, content_row, content_col, content_height, is_active, content_width |
| 0x02 | Config | cursor_line, line_number_style, line_number_width, sign_col_width |
| 0x03 | Entries | entry_count + entries (positional per entry) |
| 0x04 | Resident | content_epoch:u32, line_count:u32, retain_overrides:u8 |
| 0x05 | Resident overrides | entry_count:u16 + gutter entries, repeated as needed |
| 0x06 | Authorship revision | kind:u8, base_revision:u64, revision:u64 |
| 0x07 | Authored regions added | region_count:u16 + authored regions, repeated as needed |
| 0x08 | Authored regions removed | region_count:u16 + authored regions, repeated as needed |
| 0x09 | Cursor diagnostic | message:string16, present only when the active window has a cursor-line diagnostic |
| 0x0A | Diagnostic overview | revision:u64, retain:u8; present only when the document has diagnostics (protocol_version 74) |
| 0x0B | Diagnostic overview marks | mark_count:u16 + marks, each line:u32 + severity:u8, repeated as needed |
| 0x0C | Selected Review row marks | mark_count:u16 + marks, each visual row_id:u64 + kind:u8 (1 removed, 2 added), repeated as needed |
| 0x0D | Authorship labels | label_count:u16 + labels, each unit:u64 + label:string16 |
| 0x0E | Blame column | mode:u8, content_epoch:u32, buffer_sequence:u64, source_line_count:u32, width_cells:u16, base_revision:u64, revision:u64, offer:u64, part_count:u32 |
| 0x0F | Blame chunks | part_count:u16 + splice parts, repeated as needed |

A section marked "repeated as needed" is a chunk, and each copy adds its entries after the ones before it. Any other section that a command sends more than once takes its last copy, and the frontend checks and commits the command as read that way, so a repeat is not by itself a decode failure (`rust/reference/README.md`, "Repeated gutter sections").

```
opcode(1) + window_id(2) + content_row(2) + content_col(2) + content_height(2) + is_active(1) + content_width(2)
+ cursor_line(4) + line_number_style(1) + line_number_width(1)
+ sign_col_width(1) + line_count(2) + entries...

Per entry:
  buf_line(4) + display_type(1) + sign_type(1) + fold_end_line(4)
```

`window_id` identifies the corresponding `gui_window_content` (0x80). `content_row` and `content_col` give the zero-based screen origin of the window's content area; `content_height` and `content_width` are its size in rows and columns. The frontend clips gutter effects to that pane. `is_active` is 1 for the focused window. `cursor_line` is the zero-based source line. `line_number_width` reserves the line-number cells, including one spacing cell when numbers are shown. `sign_col_width` reserves 0 cells for no signs, 2 for signs, or 3 for signs and a dedicated fold control. Render the number first, then the fold control if present, then the sign and the authorship mark nearest the text. The dense `line_count` is the number of visible entries. `fold_end_line` is the inclusive zero-based source end line, or `0xFFFFFFFF` when there is no fold range.

Content header flags `0x04` and `0x08` mark a resident row store: the complete document in visual-row order. A row's current buffer line is the sum of the source-line counts of the rows before it (see [the resident source-line rule](#resident-source-lines)); embedded `buf_line` positions on retained payloads are historical after structural splices. Frontends validate splice bounds, identity, and counts and project current positions from the counts without rewriting retained rows. Windowed stores keep explicit buffer-line positions and ordering checks. Each full `0x80` snapshot replaces the row-store mode, including windowed-to-resident promotion within the same durable content epoch. `A1` and `A2` deltas inherit the committed mode and cannot change it. In a final resident store the source-line counts sum to `viewport.total_lines` and the row count equals `viewport.total_visual_rows`, even when the gutter is hidden. Flag `0x04` claims an unwrapped presentation, so a `wrap_continuation` row under it rejects the frame.

Resident gutters use sections `0x04` and `0x05` instead of dense section `0x03`. They require a complete resident row store and use its source-line extent, not its visual row count. For example, a three-line buffer that wraps to five visual rows still sends `line_count = 3`. Every source line below `line_count` has an implicit normal entry with no sign or fold. Overrides carry the complete set of exceptional entries, keyed by source line. Each section payload is limited to 65,535 bytes; producers split larger override sets into repeated `0x05` chunks without dropping entries.

`retain_overrides = 0` replaces the exceptions and requires at least one `0x05` section, including an explicit zero-count section to clear all exceptions. `retain_overrides = 1` carries no `0x05` section and retains the previously committed exceptions. Producers may retain only after the snapshot frame has been acknowledged. Frontends reject mixed dense/resident entries, malformed chunks, duplicate or out-of-range exception lines, and missing replacement sections.

The frame transaction checks the gutter's window, epoch, and source-line count against the final staged resident presentation. Retention additionally requires an exact match to the previously committed resident gutter and is invalid in a recovery keyframe. A rejected frame publishes neither its text nor its gutter. A new epoch, changed source-line count, or recovery sends a replacement snapshot. The sparse gutter is independent of text insertion payloads; an empty text delta never means an empty gutter.

Authorship has its own revision because Keep changes the gutter without changing file bytes. A snapshot (`kind = 0`) carries a nonzero revision, a zero base, and the complete region set in `0x07`. No `0x07` sections means the set is empty. Retain (`kind = 1`) requires equal nonzero base and revision and has no region sections. A patch (`kind = 2`) carries a nonzero base and a strictly newer revision, then exact removals and additions. Both reference the previous committed resident gutter with the same window and content epoch. An unacknowledged base or a recovery keyframe uses a snapshot. Invalid references reject the frame without replacing its text, signs, or authorship.

Each authored region is `role:u8 + unit:u64 + first_line:u32 + first_column:u32 + last_line:u32`. Lines are inclusive and zero-indexed. The first column is a zero-indexed source byte offset. Pending text (`role = 0`) and a pending deletion (`role = 1`) carry a nonzero whole-unit ID. A deletion spans one source line and marks an anchor, not visible text. Kept (`role = 2`), human (`role = 3`), and shared replacement (`role = 4`) strands carry unit zero and have no review action. A shared replacement draws both strands even when the human edit covers all pending text on its line. If a pending head is still present, it keeps its identity. Frontends use the current presentation transform to draw these facts, including a pinned head at the gutter top when the first visible code row continues an earlier region.

Review row marks are a complete sparse replacement scoped to the exact window's committed visual row IDs. The absence of section `0x0C` clears the marks. Removed virtual rows carry no source lines and show a minus glyph rather than a line number; added rows retain their source line numbers in the added colour. These marks do not create source positions, review offers, or clickable ribbon heads. Authorship remains independently revisioned as above.

The scrollbar uses pane viewport geometry plus the frontend's local scroll transform. Gutter entries identify document lines and must never supply viewport position.

The cursor diagnostic updates independently of retained signs and authorship. Its message is one line of UTF-8 (at most 4096 bytes, no control characters) and applies to `cursor_line` in the same active gutter command. In a resident gutter, that line must be below `line_count`. Omitting section `0x09` clears the message, even when `retain_overrides = 1`. The frontend draws it after the last text segment of that source line or its visible fold header, clipped to the pane. It does not put the message into the resident text or move the cursor.

The diagnostic overview is the whole document's diagnostics for the native scrollbar, in windowed and resident panes alike: one mark per source line where a diagnostic starts, with the most severe severity there (0 error, 1 warning, 2 info, 3 hint), in strictly ascending line order across all `0x0B` chunks. `revision` is the diagnostics publication the marks come from and is never zero. `retain = 0` replaces the window's committed overview and requires at least one `0x0B` section; `retain = 1` carries none and keeps the committed overview of the same window and revision, which producers send only after the frame that carried the snapshot was acknowledged. A retain that names another revision, or a window with no committed overview, rejects the frame. Omitting `0x0A` clears the overview. A mark's line can lie past the current line count when the publication predates an edit; the frontend places it on the last line. The Go TUI validates these sections and draws nothing from them: the terminal keeps underlines, `]e` / `[e` and the Diagnostics drawer instead.

Line number style values:
| Value | Style |
|-------|-------|
| 0 | hybrid (relative + absolute on cursor line) |
| 1 | absolute |
| 2 | relative |
| 3 | none (line numbers hidden) |

Display type values:
| Value | Type |
|-------|------|
| 0 | normal line |
| 1 | fold start |
| 2 | fold continuation |
| 3 | wrap continuation |
| 4 | fold open |
| 5 | blank gutter row |

Sign type values:
| Value | Sign |
|-------|------|
| 0 | none |
| 1 | git added |
| 2 | git modified |
| 3 | git deleted |
| 8 | annotation |
| 9 | git removed |

Values 4 to 7 and 10 were diagnostic signs; protocol_version 74 retired them, because diagnostics never take the sign column (`docs/design/marks.md`, "Diagnostics"). They are underlines in the text and marks on the native scrollbar (sections `0x0A` and `0x0B`). The GUI frontend renders line numbers natively using its font engine, computing relative/absolute display from `buf_line` and `cursor_line`. Git added, modified, and deleted signs are drawn as colored bars; git removed signs are rendered as `-` text for diff-view removed lines. Fold indicators render in the dedicated fold column: a solid `▸` on every `fold_start` entry, and a solid `▾` on a `fold_open` entry only when its `buf_line` is `cursor_line` (macOS also shows it while the pointer is over the gutter). A `fold_open` entry keeps its click target whether or not its mark shows. Both frontends order the gutter number, sign, fold column. On macOS the fold column is the last of the `sign_col_width` cells, after the line numbers and the sign, and it is the cell the window geometry's `fold_control` hit region names; the TUI spends the gutter's last cell on the padding before the text (where the authorship twist draws), so its fold column is one cell earlier, right after the sign, whose glyph keeps the same cell as on macOS. Blank gutter rows and wrap continuations do not render line numbers.

This opcode carries the authoritative semantic line-number, sign, and fold-entry path. The BEAM builds and encodes that model and retains shared gutter geometry helpers; the macOS GUI and Go TUI render the entries directly, with no gutter cell draws emitted.

#### Blame column

Blame sends the whole source file's ordered run store for one editor pane, not the visible slice and not its authored-region ribbon. The BEAM groups the source and authors each label and its offered actions. The frontend projects the committed groups through that pane's current row-to-source mapping; it does not compute blame or regroup by equal labels. Real blank source lines count like any other source line. A wrapped continuation does not advance the source line and never repeats the label. Hidden lines keep their places in the store but get no hit targets. A fold header can show a hairline and label only if its own source line starts a group. Virtual rows with no source line have no blame group.

**Context and layout.** Section `0x01` supplies `window_id`. The `content_epoch`, `buffer_sequence` and `source_line_count` in `0x0E` must match the final staged window's content epoch, `ScrollPresentation.buffer_sequence` and viewport `total_lines`, respectively. Use the staged viewport's full source extent even when the pane has only windowed rows, including when wrapping and folding are both present. This does not require section `0x04` or change the scroll protocol.

`width_cells` is the positive, additional reservation in editor cells for the column. The BEAM reserves these cells in the pane's gutter geometry to the left of the existing gutter and excludes them from the text/clip rectangles and wrapping width. The existing gutter stays adjacent to the source text, and its line numbers, signs, fold controls and authorship ribbon keep their order and offsets within that gutter.

Blame uses one existing native pane header rail (`chrome_metrics.pane_header.height`, 32 pt on macOS through `PaneHeaderMetrics.height` and 32 logical pixels on GTK4). On an open request, the BEAM first sets the pane file identity's existing label-visible bit (`0x04`) to request the rail on a standalone pane. A split pane keeps its existing rail and identity; it never gets a second rail. When the column is published, show Blame and Close at the leading end of the rail, aligned with the column. Closing blame releases only a rail requested for blame alone.

The frontend measures how many whole source rows fit in the native body below the rail. The existing `gui_action` `pane_row_fit` (`0x86`) reports this count, including an explicit zero when the rail leaves no whole row. The BEAM uses the resulting capacity for a fitted blame presentation; it does not convert the rail height into grid rows or deduct it again. `0x01.content_row` and `0x01.content_height` describe the committed source body in editor cells, not the rail. The frontend positions the fixed rail and clips scrolling rows to the body using native pane geometry, not `content_row - 1` or a synthetic grid row.

**Fit freshness.** The `pane_row_fit` report names the exact published `window_id` and its existing accessibility `generation`. The fit belongs to that pane's allocated outer rectangle, rail visibility and reservation, and the metrics known for that publication, including the editor font and line spacing. Retire cached and pending measurements on changes to those facts or pane identity. Publish a fresh generation for a new blame request and whenever a change could let an older report for another allocation, rail or metric context pass admission. The BEAM uses only fits for the active published context. The frontend measures against the newly published allocation and stamps its generation; it never relabels an earlier measurement. Send the first report for that generation and later changed counts, including a change to zero. If only local pixel metrics change and the published context does not, discard unsent obsolete measurements and send changed fits in measurement order on the existing input stream. Accepting a fit, updating the fitted body, or publishing the column within the same outer allocation and rail does not by itself advance the generation or request another fit. Identical measurements for the same fit context do not cause new reports or frames.

- **Waiting.** A requested rail without a current report is waiting, not a zero. Leave the source intact and omit `0x0E` and `0x0F`; there is no blame column or offer. An open column whose fit is invalidated by a resize or other allocation change is likewise withdrawn while waiting for a fresh fit, with its old offer retired. The keyboard toggle can cancel the request.
- **Positive fit.** Publish blame only with `rows > 0` for the active rail and enough width for the blame column, the existing gutter, and at least one text cell. While the frontend waits for delivery after a local resize, clip to the actual native body. If zero whole rows fit now, suppress stale blame drawing, its detail card, Close and group hit targets. Even with source rows, do not expose a pointer Close offer unless its full 24 by 24 pt target (GTK4: logical pixels) fits.
- **Too small.** An exact zero for the active rail, or a resize that leaves the pane too narrow for the column, refuses or closes blame with `pane_too_small`. Cancel the request, retire any offer, and release only the blame reservation and any rail used solely by blame. Do not write zero to the ordinary editor viewport or change source state. A late report, retired generation or later growth must not reopen blame after refusal; opening again takes an explicit toggle.

For example, a horizontal split with only 18 pt of outer pane height at an 18 pt row pitch cannot fit a whole source row under the 32 pt rail. Starting blame on it first publishes the fit request at a fresh generation, without blame sections. The native report of zero refuses the request and leaves the split rail in place. If the same pane shrinks to that size while blame is open, the frontend immediately stops exposing the old blame, and the current zero report closes it. An older positive report cannot substitute for either zero.

**Groups and chunks.** The integers here are unsigned and big-endian. Each `0x0F` section starts with a `u16` count of complete parts. A section can carry more than one part, but cannot split a part or group across sections.

```
part  = start_line:u32 + delete_line_count:u32 + part:u16 + group_count:u16 + groups...
group = group_id:u64 + line_count:u32 + role:u8 + flags:u8 + label:string16
```

The header's `part_count` is the sum of the part counts across all chunks. Read the parts in wire order. An empty chunk contributes no parts; a retain or a zero-part update omits `0x0F` entirely. The existing 65,535-byte section limit and the command's `u8` section count still apply; pack parts within these limits without truncating coverage or labels at a chunk boundary.

A group is a nonempty contiguous span of source lines, starting where the preceding group ends. The first group starts at zero. Each `line_count` and `group_id` is positive, and group IDs are unique in the resulting store. All groups together must cover exactly `[0, source_line_count)`, without gaps or overlap. An ID identifies one group, not its current start, ordinal, label or destination. A group that survives an edit keeps its ID even when its start moves. When a run splits, at most one successor keeps the old ID. A removed ID is not reassigned to a different group during the lifetime of that open column.

| Role | Meaning |
|------|---------|
| 0 (`unavailable`) | No reliable Git or writing evidence |
| 1 (`commit`) | Committed Git authorship |
| 2 (`uncommitted`) | Known uncommitted human authorship, labeled `You · now` |
| 3 (`minga`) | Exact Minga writing evidence, drawn in the Minga role |
| 4 (`stale`) | Blame or writing evidence is no longer current |
| 5 (`mixed`) | Evidence is mixed and has no exact destination |

The label is final display text, for example `Zoë · 2d` or `Minga · 4h`. `string16` is a byte count followed by UTF-8; labels must contain 1 through 1,024 bytes with no Unicode control characters or line/paragraph separators (U+2028 or U+2029). `flags & 0x01` offers `detail` and `flags & 0x02` offers `activate`; all other bits must be zero. Only `commit` and `minga` may offer activation, and only when the BEAM has an exact, current destination. Interpret roles and flags as presented; for example, a display-only explanation is not authority to open anything.

**Modes and revisions.** The blame revision is independent of the text, signs, diagnostic overview and ribbon revisions. `revision` and `offer` are nonzero. An open column's revision increases without wrapping whenever its contents, source sequence, reservation or action authority changes, even if the source bytes did not change. Each new publication has a fresh `offer`, distinct from all other column publications on the connection, including earlier opens of the same pane. A retransmission of the same still-live publication may reuse its revision and offer.

- **Snapshot (`mode = 0`).** `base_revision = 0`. For nonzero source extent, send one logical splice whose parts all have `start_line = 0` and `delete_line_count = 0`, against an empty base. It supplies every group. For zero extent send zero parts. An open column in a full keyframe must use a snapshot, and a keyframe starts with no retained columns. A new pane, content epoch or reopened column also starts with a snapshot. If no accepted base is available, send a snapshot instead of a retain or splice.
- **Retain (`mode = 1`).** `base_revision = revision`, with zero parts. The previous committed column must match `window_id`, content epoch, buffer sequence, source extent, width, revision and offer. Neither scroll/cursor movement nor an unrelated gutter change needs to resend groups.
- **Splice (`mode = 2`).** `base_revision` must be the exact nonzero revision of the previously committed column for this window and content epoch. `revision` must be strictly newer and `offer` fresh. All ranges are expressed in the **same immutable base**, not the partially edited result. The final buffer sequence may advance but must not go backward. Zero parts is allowed for an update that changes publication metadata without changing groups; its source extent must equal the base's.

A retain or splice may only be produced against the column in the frame base accepted with `frame_applied`. Another gutter update staged in the same frame is not a base. At most one gutter command addresses a pane in a frame. A snapshot in a delta for a still-open column in the same epoch cannot move its revision backward or use an equal revision for different content or authority.

**Splicing.** For each logical splice, the first part has `part = 0`; further immediately following parts with the same `(start_line, delete_line_count)` have consecutive `part` values. The replacement is their groups concatenated in order. An empty replacement is allowed only as a single part and only when deleting a nonempty range. Each logical splice starts at a strictly greater base `start_line` than the previous one and may not overlap its half-open deletion range. Both ends of `[start_line, start_line + delete_line_count)` must be group boundaries, including the end of the base. If an edit touches a group internally, replace the affected group, not the untouched suffix. For example, base groups `(ID 21, 2 lines), (ID 22, 3 lines)` and a one-line insertion at `start_line = 2` can send one part with `delete_line_count = 0` and `(ID 35, 1 line)`. Group 22 now starts at line 3 and is not on the wire. Producers and consumers must not re-encode or rebuild surviving suffix groups just to shift positions; derive their starts from the preceding lengths.

**Presentation limits.** Before publishing a column, the BEAM must be able to send its complete snapshot, including in a recovery keyframe, within the existing `u16` section sizes, `u8` gutter section count, and applicable packet and frame limits. Pack at least 10,000 groups even when all labels are 1,024 bytes: one group takes 1,040 bytes, so a section carrying one complete part can hold 63 of them (65,534 bytes including both counts and the part fields). A 10,000-group snapshot then needs 159 chunks plus the header, adding 10,402,753 bytes to the gutter command. That does not override the combined limits of the otherwise valid editor frame.

If the complete snapshot cannot fit alongside that editor presentation, return the typed BEAM refusal `presentation_limit` and show the normal editor notice `This file’s blame exceeds presentation limits.` This is not a new opcode, a blame role or a frame rejection. Publish the otherwise valid text, signs, diagnostic and ribbon state with blame inactive. Release the extra cells and any rail requested only for blame, preserving an existing split pane rail. Send an ordinary gutter without `0x0E` or `0x0F` to clear an already visible column and retire its offer. Do not drop groups, clip another section, publish a partial column, increase the generic limits, or send blame over another transport. A pane that is too small similarly refuses blame with the typed BEAM outcome `pane_too_small` and the notice `Make the pane larger to show blame.`

**Clear and rejection.** A complete `gui_gutter` for the pane without `0x0E` clears its column, even when the command retains other gutter sections. A pane that leaves the presentation also loses its column. Closing the column, hiding it or replacing its pane retires the offer and any detail card owned by it. In a delta that omits the gutter command entirely, an unchanged eligible pane keeps its committed column. If the pane remains eligible but its source context or column reservation changes without a replacement, splice or clear, reject the frame rather than keep a misaligned column.

Reject the whole frame for malformed blame data. This includes orphan chunks, a missing required part, a mismatched part count, skipped or repeated parts, empty insertion or continuation parts, inconsistent ranges, wrong base or pane context, unknown role/mode values or flag bits, zero or duplicate identities, invalid labels, and truncated values or extra bytes in a known section. Check counts and bounds before allocating or indexing. Check addition and the final coverage without overflow: neither wrapping a range nor clipping a run is a repair. Reject invalid column state as `invalid_retained_rows`; existing wire decode and missing-window errors keep their established handling. Rejection publishes none of the staged text, geometry, other gutter fields, blame or effects, and does not advance the accepted base. Recovery uses the normal frame transaction rules.

**Actions.** Send `surface_action` (`0x89`) on `surface_id = 197` with the `offer` captured from the pane whose column the user acted on. `detail` and `activate` send that group's positive `group_id` as `row_id`; `close` sends zero. No action uses a source line or ordinal as authority, and this surface has no `surface_action_payload` actions. Keyboard and pointer target the same offered group. The BEAM admits an action only for the actual published pane, current source and evidence, and (for a group action) the exact offered group and action bit. Wrong-pane, stale, closed and superseded offers are inert, including for `close`. A delayed callback never picks up the replacement offer. Exact commit IDs, worktrees and task destinations stay on the BEAM side of this boundary; display text is not an activation key.

Detail uses the existing `gui_popover_card` hover singleton (`surface_id = 128`, `card_id = 0`), positioned at the offered group. It replaces the current hover card, without a parallel blame popup. Card actions use the card's own generic offer, which the BEAM binds to the originating column offer and group. A replaced card, a retired column or invalidated evidence cannot be revived by a late detail result or authorize a card action.

### 0x7F — gui_minibuffer

Native minibuffer state with inline completion candidates. Replaces the cell-grid minibuffer row for GUI frontends. The input bar shows the prompt, typed text, and cursor; the candidate list (when present) expands above it.

```
When visible:
  opcode(1) + 1(1) + mode(1) + cursor_pos(2)
  + prompt_len(1) + prompt(prompt_len)
  + input_len(2) + input(input_len)
  + context_len(2) + context(context_len)
  + selected_index(2) + candidate_count(2) + total_candidates(2) + candidates...
  + generation(4) + candidate_ids...

Per candidate:
  match_score(1) + label_len(2) + label(label_len) + desc_len(2) + desc(desc_len)
  + annotation_len(2) + annotation(annotation_len)
  + match_position_count(1) + match_positions(match_position_count * 2)

Per candidate ID (same order as candidates):
  id_len(2) + id(id_len)

When hidden:
  opcode(1) + 0(1)
```

Mode values:

| Value | Mode | Prompt Example | Has Cursor | Context Example |
|-------|------|----------------|------------|-----------------|
| 0 | command | `:` | yes | (empty) |
| 1 | search_forward | `/` | yes | `"3 of 42"` |
| 2 | search_backward | `?` | yes | `"3 of 42"` |
| 3 | search_prompt | `"Search: "` | yes | (empty) |
| 4 | eval | `"Eval: "` | yes | (empty) |
| 5 | substitute_confirm | `"replace with foo?"` | no | `"y/n/a/q (2 of 15)"` |
| 6 | extension_confirm | (plugin prompt) | no | (empty) |
| 7 | describe_key | `"Press key: "` | no | (accumulated keys) |
| 8 | delete_confirm | `"Delete 'file.txt'? (y/n)"` | no | (empty) |
| 9 | reserved | | | |
| 10 | text_prompt | `"Add project: "` | yes | (empty) |
| 11 | review_confirm | `"Reject all 3 changes in 2 files from “Clarify the plan limit message”? Your edits stay."` | no | (empty) |

`cursor_pos` is the 0-indexed character position within `input` for the beam cursor. `0xFFFF` means no cursor (prompt-only modes 5-9). `context` is right-aligned supplementary text. `match_score` is 0-255 fuzzy match quality. `candidate_count == 0` naturally represents "input visible, no completions."

Command candidates use their complete candidate text as `id`. The owning command-completion overlay advances `generation` when input changes and when the overlay reopens. Activate a candidate with `semantic_item_activate` surface 4, intent 1, and the observed generation and ID. Do not derive a target from `selected_index`.

Review confirmations draw `prompt` followed by the read-only `input` value, if any, before Yes and No. The string8 prompt contains the scope and consequences; the existing string16 input can carry the full title when it exceeds the label's byte budget. The value is not editable. Affirmative answers require the complete presented question and its generation.

<a id="gui-window-content"></a>

### 0x80 — gui_window_content (len32 sectioned format)

Semantic rendering data for a buffer window. Replaces draw_text commands for buffer content. The BEAM pre-resolves all layout (word wrap, folding, virtual text splicing, conceal ranges) and all styling (syntax highlighting colors). The frontend renders directly from this data via CoreText, with selection/search/diagnostics as overlay quads (not baked into text colors).

A full 0x80 message is sent for the first frame, epoch changes, full refreshes, and recovery frames. Cursor-only frames may use `gui_window_overlay_delta` (0xA0), while viewport and visible-row snapshots may use 0xA1 or 0xA2. Agent chat windows do not use this opcode. Uses len32 command framing and u32 section lengths: `opcode(1) + payload_len(4) + section_count(1) + sections...`. Each section is `section_id(1) + section_len(4) + payload(section_len)`.

| Section ID | Name | Content |
|-----------|------|--------|
| 0x01 | Header | window_id, flags, cursor_row, cursor_col, cursor_shape, scroll_left, content_epoch |
| 0x02 | Rows | row_count + rows (positional per row with spans) |
| 0x03 | Selection | selection_type + coordinates |
| 0x04 | SearchMatches | match_count + matches |
| 0x05 | Diagnostics | range_count + diagnostic ranges |
| 0x06 | DocumentHighlights | highlight_count + highlights |
| 0x07 | LineAnnotations | annotation_count + annotations |
| 0x08 | PaneGeometry | window-scoped pane geometry, viewport summary, gutter metrics, and hit regions |
| 0x09 | Cursorline | window-local cursorline row and background color |
| 0x0A | ScrollPresentation | metadata for safe client-local presentation scrolling and reconciliation |
| 0x0C | Accessibility | BEAM-owned pane generation, UTF-16 cursor and selection ranges, and label |
| 0x0D | HiddenRows | range_count + ranges of store rows closed folds hide, only in an unwrapped resident store (protocol_version 66; see [Resident source lines](#resident-source-lines)) |
| 0x0E | FileIdentity | Focus, modified state and display names for the pane title and split label (protocol version 69). |
| 0x11 | MingaCursor | The task's current edit caret, trailing label placement, accessible task name and exact activation target (protocol version 93). |

MingaCursor (`0x11`, on `0x80`, `0xA1` and `0xA2`): `row_id(8) + column(4) + label_column(4) + title(string16) + target(string16) + label(string16)`. Columns are display cells in the identified visual row, before horizontal scrolling. The caret is at `column`; the label starts no earlier than `label_column` and must not cover code or trailing annotations. Draw neither when the caret is outside the presented pane; omit the label if it cannot fit. `title` is the task's accessible name and `target` is the opaque existing `execute_command` action for its exact conversation. `label` (protocol version 97) is the text drawn at `label_column`, for example "Minga". All-zero fields and empty strings clear the cursor; omission in a full window clears it, omission in a rows or viewport delta retains it. Cursor-only `0xA0` retains it.

```
opcode(1) + payload_len(4) + section_count(1) + sections...

Each section:
  section_id(1) + section_len(4) + payload(section_len)

Header section:
  window_id(2) + flags(1) + cursor_row(2) + cursor_col(2) + cursor_shape(1) + scroll_left(2) + content_epoch(4)

Flags:
  bit 0: full_refresh (1 = all rows changed, 0 = incremental)
  bit 2: resident rows (a row's source line is the sum of the source-line counts before it; full 0x80 replaces mode, A1/A2 inherit it)
  bit 1: cursor_visible (1 = show cursor, 0 = hide cursor)
  bit 3: resident rows with wrapped presentation (mutually exclusive with bit 2; same source-line rule; full 0x80 replaces mode, A1/A2 inherit it)

Cursor shape: 0 = block, 1 = beam, 2 = underline

scroll_left: horizontal scroll offset in display columns. When > 0, the frontend
shifts line textures and overlay quads left by scroll_left * cell_width so that
content past the viewport's left edge becomes visible. The gutter stays fixed.

content_epoch: BEAM-authored version for retained frontend resources owned by this window. A frontend must discard retained row state for a window when the epoch changes or when `full_refresh` is set.

Per visual row:
  row_type(1) + row_id(8) + buf_line(4) + content_hash(4) + source_lines(4) + text_len(4) + text(text_len) + span_count(2) + spans... + inline_object_count(2) + inline objects...

Row types:
  0 = normal, 1 = fold_start, 2 = virtual_line, 3 = block_decoration, 4 = wrap_continuation

source_lines (protocol_version 64): the number of buffer lines a row stands for. Every full row carries it, in every store mode.
  normal = 1; wrap_continuation, virtual_line and block_decoration = 0.
  fold_start in a windowed or wrapped resident store = at least 1 and at most 67,108,862: the header's own line plus the lines the closed fold hides. Lines hidden by the fold have no rows.
  fold_start in an unwrapped resident store (header flag 0x04, protocol_version 66) = exactly 1. Every hidden line keeps its own row, and section 0x0D hides it.
  A decoder rejects a row whose count does not fit its row type and store mode.

content_hash covers what a row reference (`row_id + content_hash`) leaves out and the row id does not fix: the text, the spans, the inline objects, and a fold_start row's source_lines. A row id never changes its row type, so two rows with the same row_id and content_hash are the same row.

Per highlight span:
  start_col(2) + end_col(2) + fg(3) + bg(3) + attrs(1) + font_weight(1) + font_id(1)

Attrs bits: 0=bold, 1=italic, 2=underline, 3=strikethrough, 4=curl_underline

Per inline object (protocol_version 98):
  start_col(2) + end_col(2) + kind(1) + object_id(4) + label_len(2) + label(label_len) + accessibility_label_len(2) + accessibility_label(accessibility_label_len)

An inline object is something a row draws in place of its text between two display columns, `start_col` inclusive and `end_col` exclusive, in the same column coordinates as spans. Kind 1 is an image: the agent composer sends one for each image marker in the draft (`󰋩 [Image 1]`). Kind 2 is a collapsed paste: the agent composer sends one for each collapsed multi-line paste placeholder (`󰆏 [pasted 12 lines]`). Kind 3 is a locked file mention: the agent composer sends one for each matched `@file` mention locked in the draft (`󰈔  lib/minga/buffer/author.ex`). The row text still holds the object's label, so wrapping, cursor columns and a frontend that draws only text are unchanged; `label` repeats that text, and `accessibility_label` is the sentence a screen reader speaks for the object, such as "Image 2, shot.png, PNG, 412 kilobytes", "Pasted 12 lines", or "File mention: lib/minga/buffer/author.ex". `object_id` names the object in the BEAM's draft; for image markers and locked file mentions, a frontend sends it back in `inline_object_action` (`0x85`) to remove the object (and to open or move images). Collapsed pastes use ids starting at `0x10000`, and locked file mentions use ids starting at `0x20001` (`0x20001..0x27FFD`), so all three stay disjoint from image marker ids (`1..0xFFFD`). GUI frontends draw collapsed pastes as the same capsule with a paste icon and without the image remove slot or image-only actions (`Tab` expands and collapses them in the BEAM), and draw locked file mentions as the same rounded capsule with a file icon and the hover `×` remove slot (without image thumbnails or preview popovers). The macOS and GTK frontends draw a capsule over the object's columns; the terminal keeps drawing the label text with its span tint and maps clicks on image marker columns to the object. A frontend skips an object whose kind it does not know, keeps its label as ordinary text, and still decodes the rest of the row. Rows outside the composer carry an empty list.

Span columns are in display column coordinates (CJK/fullwidth = 2 columns).
Colors are pre-resolved 24-bit RGB from the BEAM's theme/highlight resolver.
A `bg` of 0 means no span background. A nonzero `bg` paints the span's whole column range, including columns past the end of the row text; foreground and attributes apply only to text. The staged Diff Review uses this to tint added, removed, and hunk-header rows to the pane edge while keeping syntax foreground colors.

Selection section:
  selection_type(1): 0=none, 1=char, 2=line, 3=block
  If type != 0: start_row(2) + start_col(2) + end_row(2) + end_col(2)
  All coordinates are display-relative (within the window's content area).

Search matches section:
  match_count(2)
  Per match: row(2) + start_col(2) + end_col(2) + is_current(1)

Diagnostic ranges section:
  diag_count(2)
  Per range: start_row(2) + start_col(2) + end_row(2) + end_col(2) + severity(1)
  Severity: 0=error, 1=warning, 2=info, 3=hint

Document highlights section:
  highlight_count(2)
  Per highlight: start_row(2) + start_col(2) + end_row(2) + end_col(2) + kind(1)
  Kind: 1=text, 2=read, 3=write, 4=hover source. Hover source segments follow reference highlights, are single-row and ordered by display row, and remain separate from resident text spans.

Line annotations section:
  annotation_count(2)
  Per annotation: row(2) + kind(1) + fg(3) + bg(3) + text_len(2) + text(text_len)
  Kind: 0=inline_pill, 1=inline_text, 2=gutter_icon
  fg/bg are 24-bit RGB. text is UTF-8, text_len is byte length.
  The frontend renders inline_pill as rounded-rect pills, inline_text as styled
  text after line content, and gutter_icon in the sign column.

Cursorline section:
  local_row(2) + r(1) + g(1) + b(1)

ScrollPresentation section:
  window_id(2) + flags(1) + anchor_top(4) + anchor_left(2) + anchor_visual_row_offset(2)
  + visible_start_line(4) + visible_end_line(4) + overscan_start_line(4) + overscan_end_line(4)
  + content_epoch(4) + layout_generation(4) + scroll_seq(4) + horizontal_pan_ack(4) + horizontal_pan_limit(2)
  + scroll_ack(4) + authoritative_scroll_seq(8) + fold_generation(4) + buffer_sequence(8)

ScrollPresentation flags:
  bit 0: reset_required. The client must discard any local presentation offset, velocity, and reconciliation target before using this frame as a new anchor.
  bit 1: effective wrapping is active. If the store is windowed, whole-row vertical motion follows commits. Wrapped resident stores can present it locally.
  bit 2: the BEAM accepts horizontal pan intents for this pane. False for wrapped panes and non-buffer surfaces.

Pane geometry section:
  window_id(2)
  total_rect(8) + content_rect(8) + text_rect(8) + gutter_rect(8) + clip_rect(8)
  viewport_top(4) + viewport_left(2) + viewport_rows(2) + viewport_cols(2) + total_lines(4) + visual_row_offset(4) + total_visual_rows(4)
  line_number_width(2) + sign_col_width(2) + hit_region_count(1)
  Per hit region: kind(1) + rect(8) + window_id(2)

Rects are cell-space tuples encoded as row(2), col(2), width(2), height(2). Hit region kinds are 1=text, 2=gutter, 3=fold_control, 4=modeline, 5=divider, 6=status_bar and 7=pane_label. In a layout with a logical pane label, the `pane_label` region names one grid row inside `total_rect` and outside `content_rect`. A native pane header is instead a fixed-height rail laid out in native coordinates above the measured body; the legacy grid region does not reserve or size it. Pane labels and rails do not scroll with the buffer. Clicking the pane identity sends `focus_window` with the displayed window ID and accessibility generation, not a text event.

Accessibility label section:
  generation(8) + cursor_row(2) + cursor_utf16(4)
  selection_range_count(2)
  Per selection range: row(2) + start_utf16(4) + end_utf16(4)
  label_len(2) + label(label_len)
```

File identity section `0x0E` carries `flags:u8`, then three `string16` values: `basename`, `directory` and `qualifier`. The flags are `0x01` for focused, `0x02` for modified and `0x04` for a visible pane header rail. A native split uses the bit for its label. On a standalone pane it can request the rail while awaiting a blame fit, before the blame column is present, and keeps it set while blame is open. A single window still carries its identity for the title when the rail is hidden. `directory` is the project-relative parent. `qualifier` is the shortest directory suffix needed to distinguish the open file from others with its basename. For `apps/api/config/config.exs` and `apps/web/config/config.exs`, a narrow label can use `api/config` and `web/config` without losing the distinction.

An `0x80` snapshot with no file identity clears the previous one. An `0xA1` or `0xA2` delta with no file identity retains it. To clear it in a delta, send zero flags and three empty strings. A change to focus, pane header visibility or filename must reach the frontend even when no document row changes; `0xA0` carries no file identity.

Review source section `0x0F` carries `ordinal:u32`, `total:u32` and the source file's exact absolute path (`string16`). Both counts are one-based in the task's pending review order, and the ordinal cannot exceed the total. It belongs only to the committed source pane. Zero counts and an empty path clear it; do not substitute `file_identity.qualifier` or infer an ordinal from the displayed text.

Terminal Review frame section `0x10` carries `flags:u8` followed by three `string16` values: `title`, `footer` and the compact `keys`. Flag `0x01` names a reserved frame, and `0x02` marks its focus. The outline uses the cells between `content_rect` and `total_rect`, never editable rows. Zero flags and empty strings clear the frame. Both Review sections clear when omitted from a full `0x80` snapshot, and retain when omitted from an `0xA1` or `0xA2` delta. `0xA0` carries neither.

Minibuffer mode `11` presents a Keep-all or Reject-all Review confirmation with the committed question and choices. The choice IDs and generation are the same semantic prompt activation contract as mode `10`; the new mode changes layout only.

The accessibility label names the pane's BEAM-owned buffer identity. It uses the buffer display name, a read-only suffix when applicable, and `[no file]` when the pane has no file identity. `generation` changes when a pane ID presents different content, so the BEAM can reject a queued native focus action for a stale pane lifetime. The cursor uses `0xFFFF` and `0xFFFFFFFF` when absent. Cursor and selection offsets are row-local UTF-16 boundaries resolved by the BEAM from the exact composed visual rows. This mapping covers zero-width tabs and does not ask native clients to reinterpret source positions. Native frontends expose one virtual text area for each visible pane. They derive its value, selection, bounds, and active-pane state from the exact visible presentation snapshot, never from a newer committed but unpresented frame. The editor container is an accessibility group and must not repeat the pane text.

For an unwrapped, windowed buffer, the source cursor position may also be present when only the committed horizontal clip hides the caret. It lets the frontend draw the caret if a local pan reveals it. The committed cursor-visibility flag remains unchanged.

The `ScrollPresentation` section is the shared contract for local scroll feel (an **offset transform** in the local-presentation taxonomy; see ARCHITECTURE.md "Frontend-local interaction state"). The BEAM commits an anchor (`anchor_top`, `anchor_left`, `anchor_visual_row_offset`) in the buffer snapshot `buffer_sequence` under `authoritative_scroll_seq` and `fold_generation`, and echoes the latest processed vertical wheel intent sequence in `scroll_ack`. `authoritative_scroll_seq` is an opaque 64-bit ordered token: frontends compare it only for order and echo it unchanged in `scroll_batch`, and never compute with its value. The frontend may keep discardable local offsets, velocity, or a pending reconciliation target `(seq, line, offset, buffer_sequence, authoritative_scroll_seq, fold_generation)`. Genuine structural resets (`reset_required`) or an authoritative `scroll_seq` / `authoritative_scroll_seq` advance invalidate stale offsets, while non-authoritative `layout_generation` or content edits preserve the user's presented text (`Scroll.tla` `TextStays` and `NoBackstep`) and reconcile once `scroll_ack` reaches the latest pending `seq`. The visible and overscan line ranges are half-open: `start_line <= line < end_line`. Local scrolling must stay inside `clip_rect` and must not expose uncached rows outside `overscan_start_line..overscan_end_line`.

`scroll_seq` (#2661, #2652) is a monotonic scroll-authority sequence, additive to the reconciliation key above. It advances on either of two signals: (a) the BEAM commits a viewport top that differs from both the previous committed top and the frontend-reported free-scroll top (a genuine BEAM-initiated anchor move: a cursor-must-stay-visible re-attach, or a jump that moved the top); or (b) an authoritative viewport-jump command explicitly marked the window, which bumps even when the committed top is unchanged. Always-authoritative commands (view centering `zz`/`zt`/`zb`, line/page scrolls `ctrl-e`/`ctrl-y`/`ctrl-d`/`ctrl-u`/`ctrl-f`/`ctrl-b`, document jumps `gg`/`G`, goto-line, search cancel) mark at dispatch; failable jumps (search hits `n`/`N`/`/`/`?`, mark jumps `'`/`` ` ``, bracket match `%`, the LSP goto family) mark only in their success branch, so a no-op (failed search, no matching bracket, unset mark, LSP miss) never discards a local offset. The authoritative set lives in `MingaEditor.Commands` (`@authoritative_scroll_commands`) plus those success-branch marks — that code, not this paragraph, is the source of truth. A frontend must discard its local offset whenever `scroll_seq` increases, even if `anchorTop`/`anchorLeft`/`layoutGeneration`/`contentEpoch` happen to be unchanged. This resolves the race where a BEAM-initiated jump lands on the same top the frontend was showing under its local offset (a `zz` while already centered, a search hit already on screen): the anchor-key check alone cannot tell that apart from a routine echo, but the explicit sequence bump does. A jump that also moves the top bumps `scroll_seq` exactly once. `H`/`M`/`L` are pure cursor motion within the visible screen and deliberately do not mark; they bump only through signal (a) when they move the committed top.

The reconciliation rules in this section are model-checked by `specs/scroll/Scroll.tla`, which checks every ordering within each slice's bounds across wheel input, keyboard jumps, ordinary and horizontal cursor moves, resizes, folds, edits above or inside the view, non-reset row-store epoch bumps, buffer replacements on the same pane ID, and frames across the macOS Swift and Linux Rust contracts (`Scroll.cfg` and `specs/scroll/checks/*.cfg`). Historical regressions and model self-guards live under `specs/scroll/bugs/*.cfg`, and verified open implementation divergences live under `specs/scroll/findings/*.cfg`.

**Free-scroll zone (#2661).** For a window with full-document residence (#2653/#2658), the frontend applies wheel/trackpad input as an immediate local pixel offset over the resident row textures on the same frame the input arrives, with no BEAM round trip on the render path. It reports scroll intent promptly on the existing scroll-intent channel (the `scroll_batch` opcode) so the BEAM can track cursor position and resolve viewport-relative commands (`H`, `M`, `L`, `zt`, `zz`, `zb`) against the reported top; because scroll reports and key events share the same ordered input channel, later commands always resolve against the most recent report. Every wheel/trackpad report is an *echo*: the committed top matches the top the frontend already reported, so it never advances `scroll_seq`. Wheel/trackpad scrolling is VSCode-style (#2684): it moves only the viewport and never the cursor, at any distance or velocity. The cursor may scroll out of view; when it does, the caret and cursorline disappear (see the cursorline note below) and the next cursor-moving keypress re-anchors the view via the existing cursor-follow. Explicit scroll commands (`ctrl-e`/`ctrl-y`, `ctrl-d`/`ctrl-u`/`ctrl-f`/`ctrl-b`, `zz` family) keep their vim cursor semantics; only wheel/trackpad input is viewport-only. Because the committed top always equals the reported top, `scroll_seq` stays put — advancing it on every wheel frame would prescribe a frontend discard per frame during a long scroll gesture, i.e. a re-anchor storm. Only BEAM-initiated anchor moves (jumps, `ctrl-d`/`ctrl-u`, `zz`, cursor-must-stay-visible re-attach) advance `scroll_seq`. This is windowed-window- and residence-off-safe: the free-scroll zone activates only where the BEAM's overscan range already covers the motion (`overscan_start_line..overscan_end_line`), which the existing local-offset compositor already gates on, so windowed windows and residence-off configurations keep today's behavior unchanged.

Horizontal gestures send `horizontal_pan` (0x12) with a pane ID, signed display columns, and a nonzero intent sequence. The BEAM sets `anchor_left` and echoes the latest processed intent sequence in `horizontal_pan_ack` without moving the caret or advancing `scroll_seq`. Frontends keep the displayed position stable across intermediate echoes. They retire the offset when the latest sent intent is acknowledged, not merely when the echoed column matches the prediction. A BEAM re-anchor that changes either axis advances `scroll_seq` and discards the prediction.

The BEAM computes `horizontal_pan_limit` from the widest composed row in the visible pane, excluding overscan, and the usable viewport width. A terminal scrollbar leaves one fewer column for text. Both frontends use this limit for rightward prediction; the BEAM uses the same limit when committing a pan. If the limit shrinks below the current left column, a leftward gesture can still return progressively.

**Drag-defers rule (#2661).** During an active selection drag (left mouse button held down over buffer content, not a pane-divider or scrollbar-thumb drag), local presentation scrolling defers to BEAM-authoritative anchors: the frontend suppresses its local pixel offset and renders the plain committed frame instead. Drag-autoscroll (crossing the top/bottom edge while dragging a selection) is entirely BEAM-owned. Scroll-intent reports keep going out normally during a drag; only the local offset *presentation* is suppressed, so there is no visible conflict between the two scroll mechanisms. This means scrolling while dragging a selection intentionally feels heavier than free-scroll: it waits on the BEAM round trip rather than rendering locally on the same frame. That extra latency is by design (selection extent and autoscroll are BEAM-owned, so the frontend must not layer a local offset on top), not a bug to be "fixed" by re-enabling the local offset during a drag.

Pointer input during local scroll must be normalized through the current presentation transform before it is sent to the BEAM. If a frontend cannot normalize locally, it must carry enough frame and presentation-offset information in the input path before enabling local scroll. The BEAM continues to interpret input against its committed viewport and hit regions, so there is no undefined middle state for click, drag, wheel, or hover. This includes cursorline: the 0xA0 overlay delta's `local_row` is drawn through the same offset transform as text rows, so cursorline highlighting stays visually consistent with the live local scroll. When the cursor is scrolled outside the viewport, the BEAM encodes it as not-visible (the `cursor_visible` flag is clear and the `cursorline_present` flag is clear, so no `local_row` is sent); the caret and cursorline then simply disappear rather than clamping to an edge row, and reappear when the cursor's line scrolls back into view (#2684).

The scroll compositor state machine is: start with the last clean committed frame as the anchor, apply local presentation offsets only while the clip and overscan contract can cover the motion, send fenced scroll intent to the BEAM (the `scroll_batch` opcode carrying `(seq, line, off, buffer_sequence, authoritative_scroll_seq, fold_generation, content_epoch)`), preserve local presentation across concurrent edits and non-authoritative `layout_generation` or `content_epoch` updates, settle pending local offsets when `scroll_ack` reaches the latest sent `seq` without stepping backward, and reset immediately on `reset_required`, a newer `scroll_seq` or `authoritative_scroll_seq`, keyframe/base-frame mismatch, file switch, font or line-spacing change, or unrecoverable retained-row miss.

The overscan range is BEAM-sized and never requested by the frontend. For a resident window (#2653/#2679) it spans the whole document, so a scroll can never outrun cached rows and the free-scroll zone always covers the motion. For the windowed remnant (wrapped buffers with folds or row decorations, buffers with block decorations, buffers over the residence budget, and the one pre-promotion arming frame) the BEAM emits the viewport plus a fixed overscan. There is no frontend-to-BEAM overscan-prefetch request and no velocity-adaptive refill: the `scroll_prefetch_hint` opcode (0x0A) and the velocity-aware overscan machinery were deleted in #2680 (epic #2652), because residence removes the runway-exhaustion problem and the surviving windowed cases either ignore overscan (wrapped with folds or decorations) or render a single idle first-paint frame (arming). A frontend that runs the windowed remnant out of cached rows still resets to the committed frame per the rules above; it just no longer asks for more overscan ahead of time. This scroll-path "no reconciliation, no prefetch" ruling is distinct from the content-addressed 0xA2 ref-miss recovery guard below, which stays in v1.

The frontend renders selection and search matches as Metal quads behind text (not baked into line textures). This enables zero re-rasterization when the selection changes. Diagnostic underlines are rendered as quads after text.

`row_id` is a BEAM-authored stable identity for the durable visual row, and each row ID must be unique within a window frame. `content_hash` is a per-row hash computed by the BEAM. The frontend keys retained CTLine textures by `window_id + content_epoch + row_id + content_hash`, so scrolling can reuse the same logical row even when its display row changes.

When `gui_window_content` is present for a window, the BEAM does not send draw_text commands for that window's buffer content. Overlays (hover popups, signature help, float popups, and extension panels) travel through `gui_popover_card` (0xBC) and are rendered natively by SwiftUI and GTK4. Gutter data (0x7B) continues through its existing opcode, while cursor position and window-local cursorline are carried in gui_window_content section 0x09 or in overlay deltas (0xA0).

### 0xA0 - gui_window_overlay_delta

Retained update for a window's cursor, cursorline, and transient source highlight. The BEAM can send this without replacing durable rows. It may also send the same minimal payload as a liveness marker for an unchanged window, so the frontend does not prune retained content during clear-backed batches.

```
opcode(1) + window_id(2) + content_epoch(4) + flags(1) + cursor_row(2) + cursor_col(2) + cursor_shape(1) + optional_cursorline + accessibility_cursor_utf16(4) + optional_hover_source

Flags:
  bit 0: cursor_visible
  bit 1: cursorline_present
  bit 2: hover_source_present

Cursor shape: 0 = block, 1 = beam, 2 = underline

If cursorline_present:
  local_row(2) + r(1) + g(1) + b(1)

accessibility_cursor_utf16 is the BEAM-resolved row-local UTF-16 cursor offset. 0xFFFFFFFF means no accessible cursor.
```

The frontend applies the delta only when it already has `gui_window_content` for the same `window_id` and `content_epoch`. If the epoch is missing or stale, it ignores the delta and waits for the next full 0x80 refresh.

The accessibility cursor trailer is mandatory even for terminal consumers. Without hover source, A0 is exactly 17 bytes without cursorline and 22 bytes with cursorline. If bit 2 is set, the trailer is followed by the `0x06` document-highlight section payload (without its section header), containing the resident window's hover ranges. Each range is one committed viewport row. An absent payload clears the resident hover source. On windowed content the `0x06` section of the row update carries the source alongside any ordinary document highlights.

### 0xA1 - gui_window_viewport_delta and 0xA2 - gui_window_rows_delta

`gui_window_viewport_delta` (A1) remains a complete ordered row snapshot for viewport-only changes. `gui_window_rows_delta` (A2) evolves in protocol v11 to carry bounded structural splices. This is an evolution of A2, not a new opcode or semantic surface.

```
opcode(1) + section_count(1) + sections...

Each section is `section_id(1) + section_len(4) + payload(section_len)`. Decoders validate every declared section length before allocating or staging it.

Header section 0x01:
  window_id(2) + content_epoch(4) + flags(1) + cursor_row(2) + cursor_col(2) + cursor_shape(1) + scroll_left(2)

A1 Rows section 0x02 (complete snapshot):
  row_count(4) + row_entries...

Legacy protocol-v10 A2 Rows section 0x02 (complete snapshot, decode/replay only):
  row_count(4) + row_entries...

Protocol-v11 A2 RowSplices section 0x0B:
  base_row_count(4) + result_row_count(4) + splice_count(4) + splices...

Per splice:
  start_index(4) + delete_count(4) + insert_count(4) + insert_entries...

Per row or insert entry:
  entry_type(1)
  if entry_type == 0: row_id(8) + content_hash(4)
  if entry_type == 1: full row payload, same row encoding used by 0x80 section 0x02

Sections 0x03-0x0A and 0x0C:
  same selection, search, diagnostics, document highlights, annotations, geometry, cursorline, scroll-presentation, and accessibility sections used by 0x80

HiddenRows section 0x0D (protocol_version 66, unwrapped resident stores only):
  range_count(4) + ranges...
  Per range: start_row(4) + row_count(4)
```

Section 0x0D carries the same list on 0x80, A1 and A2: the store rows closed folds hide, as store indices in the store that results from the frame. Every row-carrying frame of an unwrapped resident window carries the whole list, and an absent section means no row is hidden. So a frame whose only change is the list is still an A2, with no splice if no row changed. The overlay delta (A0) never carries the list and leaves the retained one unchanged. A decoder rejects section 0x0D in a wrapped or windowed store. For example, one fold that hides store rows 11 to 30 is `0D 0000000C 00000001 0000000B 00000014`: section id, section length 12, one range, start row 11, row count 20.

A v11 producer emits section 0x0B for A2 and omits section 0x02. Decoders keep the v10 section 0x02 form for replay, but reject an A2 command that carries both forms. All splice coordinates address the same immutable base sequence. Splices must be strictly ascending and non-overlapping, each deletion must fit within `base_row_count`, and applying the exact arithmetic `base - deleted + inserted` must equal `result_row_count`. Empty or trailing bytes, duplicate row identities, invalid buffer-line ordering, and malformed entry tags reject the staged frame.

The frontend applies a delta only when it has retained content for the same `window_id` and `content_epoch`, and its retained row count equals `base_row_count`. It validates all splices and resolves every ref by `row_id + content_hash` against the immutable base before mutating a staged store. A missing ref retains the typed `window_ref_miss` outcome. Any malformed splice reports `invalid_row_splice`; neither failure partially publishes the frame. A1 and full 0x80 remain complete snapshots.

### 0xA5 — gui_empty_state

The project home, `*home*` (#4056, #6093): the resting view a window shows when there is nothing to restore or when you press `SPC p h`. It keeps `len16` framing so existing frontends continue to frame and skip or decode version `2` payloads during the transition from version `2` to version `3`.

Activation of any project, file, chat, or action row is echoed back with `empty_state_activate` (`0x5B`, payload `string8` item id). In version `3`, composer focus, edits, submission, newline insertion, model selection, and header review invocation use `empty_state_composer_focus` (`0x8B`), `empty_state_composer_change` (`0x8C`), `empty_state_composer_submit` (`0x8D`), `empty_state_composer_insert_newline` (`0x8E`), `empty_state_pick_model` (`0x8F`), and `empty_state_review` (`0x90`).

#### Version 3 (Home Hub, current spec)

```
opcode(1 = 0xA5) + payload_len(2, big-endian) + payload

Payload:
  version(u8): 0 = hidden (payload ends here), 3 = visible Home Hub v3
  place(u8): 0 = outside, 1 = project, 2 = folder
  title: string16                   (project or folder name, or "Minga" outside a project)
  path: string16                    (home-relative root; empty outside a project)
  project_icon: string8             (icon glyph/name for the hero well; empty = default)
  git_branch: string16              (branch name; empty when not a git repo)
  git_changed_count: u32            (changed file count; 0 when clean or non-git)
  last_commit_age: string8          (relative age such as "2 h ago"; empty when unavailable)
  folder_note: string16             (plain-folder note such as "Not a project folder · no .git or mix.exs marker found"; empty otherwise)
  needs_you_count: u16              (total active needs-you count for Home summary)
  working_count: u16                (total active working count for Home summary)
  review_label: string16            ("Review 1 file", "Review N files", or "" when 0)
  review_shortcut: string8          (live-keymap shortcut for :task_review, or "")
  status: string16                  (optional summary status line; may be empty in v3)
  note: string16                    (optional muted second line)
  focused_id: string8               (authoritative focused row id; empty = none or composer focused)

  composer_focused(u8): 0 = list navigation focus, 1 = composer focused (nonzero = true)
  composer_text: string16           (current draft prompt text)
  composer_target_label: string8    ("Scratch" or project/folder name)
  composer_is_scratch(u8): 0 = project/folder target, 1 = Scratch target (nonzero = true)
  composer_placeholder: string16    (prompt placeholder copy)
  composer_focus_hint: string8      (for example "i" in Vim while unfocused; empty in CUA or when focused)

  model_label: string16             (active model label, e.g. "Sonnet 5"; empty when provider_status = 0)
  thinking_label: string8           (thinking level label, e.g. "Low"; empty when none)
  provider_status(u8): 0 = none, 1 = connected, 2 = installing
  installing_label: string16        ("Installing N extensions…" or "Installing…"; empty when not installing)

  section_count(u8), per section:
    section_id(u8): 1 = recent_files, 4 = recent_projects, 5 = tasks (legacy), 6 = next_actions, 7 = recent_chats
    title: string8                  ("Recent files", "Recent projects", "Recent chats", etc.)
    empty: string16                 (calm empty-card copy when items is empty)
    active_count: u16               (active item count, e.g. 2 for "Recent chats · 2 active"; 0 otherwise)
    item_count(u8), per item:
      kind(u8): 1 = recent_file, 2 = action, 4 = project, 5 = task, 6 = recent_chat
      id: string8
      label: string16               (row title, filename, project name, or chat prompt)
      detail: string16              (muted secondary text)
      meta: string16                (muted trailing text)
      jump_key: string8             ("1".."9" or "")
      chord: string8                (live-keymap resolved shortcut, e.g. "SPC SPC", "⌘P", "⌃P", or "")
      icon: string8                 (glyph/icon string; may be empty)
      icon_color: u32               (0xRRGGBB, 0 = theme default)
      icon_kind(u8): 0 = none, 1 = file, 2 = folder, 3 = project, 4 = chat, 5 = action, 6 = add, 7 = git, 8 = search, 9 = tree, 10 = switch, 11 = sessions, 12 = review
      state(u8): 0 = none, 1 = needs_you, 2 = working, 3 = done
      group(u8): 0 = none, 1 = active, 2 = earlier
      flags(u8): bit 0 (0x01) = unsaved_recovery, bit 1 (0x02) = pinned, bit 2 (0x04) = minga_edit, bit 3 (0x08) = is_scratch
      needs_you_count: u16          (project row badge count; 0 otherwise)
      working_count: u16            (project row badge count; 0 otherwise)
      branch: string8               (project row git branch; empty otherwise)
      changed_count: u32            (project row changed count; 0 otherwise)
      open_files_count: u16         (project row open files count; 0 otherwise)
      git_status: string8           (file row git status code, e.g. "M", "A", "?", ""; empty otherwise)
      line_hint: string8            (file row line hint, e.g. "Ln 142"; empty otherwise)
      dir_path: string16            (file row directory path separate from filename)
      filename: string16            (file row basename)
      error_count: u16              (file row diagnostic error count; 0 otherwise)
      recency_label: string8        (relative age label, e.g. "now", "2m", "today", "yesterday", "3d ago")
      target_label: string8         (chat row target label, e.g. "Scratch" or "minga")
      snippet: string16             (chat row live status or summary snippet)

  [optional trailing, edit-echo reconciliation; omitted when both are 0 and the image offer is absent]
  composer_generation: u32          (defaults to 0 when omitted; bumps on deliberate reset or open)
  composer_acknowledged_edit_seq: u32 (defaults to 0 when omitted; echoes aux_id edit_seq from 0x8A surface_id 192 "composer_change")

  [optional trailing, Home images, since protocol version 143]
  composer_image_offer: u64         (nonzero offer for drop_files target 2)
  composer_image_count: u8
  Per image: image_id(u64) + filename(string8)
```

When the Home image offer is present, it identifies the draft that can receive `drop_files` or `drop_image_data` target `2`. A drop against an old offer is refused, not applied to the current draft. To remove a displayed image, send `surface_action` on surface `192`, offer `1`, action `"composer_remove_image"`, with the image ID as `row_id`. Only display filenames cross the wire in the Home frame. The BEAM holds the image bytes.

For a file promise, send `surface_action_payload` on surface `192`, offer `1`, with action `"composer_image_promise"`, the drop ID as `row_id`, the Home image offer as `aux_id`, and an empty payload before receiving the file. This prevents Send from overtaking the drop while macOS writes it. Resolve the promise with `drop_files` for the same drop ID and offer, or release it with `"composer_image_cancel"` and the same payload fields. Unresolved reservations expire.

Section ids `0`, `2`, and `3` and item kinds `0` and `3` belong to the retired version `1` launchpad and remain reserved. Unknown flag bits are ignored. Every displayed shortcut in `review_shortcut` and `chord` is resolved exclusively by the BEAM from the active live keymap (`Minga.Keymap.ShortcutDisplay`), staying blank where unbound in CUA mode. The model selector carries no shortcut on `*home*`. `focused_id` and `composer_focused` are authoritative; frontends reconcile local focus echo to them.

Frame and row budgets (#6126): because `payload_len` is `u16` and each section's `item_count` is `u8`, the entire Home v3 payload is bounded to `65,535` bytes and each section is bounded to at most `255` items. The BEAM enforces a `32,768`-byte limit on `composer_text` and reserves the remaining `32,767` bytes for Home chrome, header, and sections (`<= 9` recent files or projects, `<= 50` recent chats within the remaining non-composer byte budget with active chats prioritized ahead of earlier chats, and `All sessions` always kept as the final `recent_chats` item) so the largest supported snapshot encodes within one `65,535`-byte `gui_empty_state` frame.

#### Version 2 (deprecated, transition compatibility)

Retained while live BEAM encoders migrate from version `2` to version `3` (#6093).

```
opcode(1) + payload_len(2) + payload

Payload:
  version(1): 0 = hidden (payload ends here), 2 = visible (version 1 was the retired launchpad)
  title: string16 (project or folder name, "Minga" outside a project)
  path: string16 (home-relative root; empty outside a project)
  status: string16 (branch and change count, or why there is no project; may be empty)
  note: string16 (optional muted second line)
  focused_id: string8 (empty = no focus)
  section_count(1), per section:
    section_id(1): 1 = recent files, 4 = recent projects, 5 = Minga tasks, 6 = next actions
    title: string8
    empty: string16 (muted line shown when the section has no rows)
    item_count(1), per item:
      kind(1): 1 = recent_file, 2 = action, 4 = project, 5 = task
      id: string8
      label: string16
      detail: string16 (muted: a directory, a path, a state word)
      meta: string16 (muted trailing text, such as an age)
      jump_key: string8 (the number key that opens the row; empty = none)
      chord: string8 (the leader sequence an action runs, e.g. "SPC SPC")
      icon: string8 (Nerd Font glyph for file rows, may be empty)
      icon_color: u32 (0xRRGGBB, 0 = theme default)
      state: string8 (design-token state name for a task row, e.g. "needs_you"; empty otherwise)
```

The key column shows the jump key, the chord, or a task's state mark, at one fixed width per section. `focused_id` is authoritative; frontends may locally echo focus movement between frames but reconcile to it.

### 0x84 — gui_split_separators

Split pane separator lines for Metal rendering. Sent as a Metal-critical command bundled with gutter, cursorline, and gutter separator. One message per frame when splits are active.

Vertical and horizontal separators mark the boundary between panes. They carry geometry only. Each pane owns its name through window section `0x0E`, so changing focus does not move a name onto another pane's divider.

```
opcode(1) + border_color_rgb(3) + vertical_count(1) + verticals... + horizontal_count(1) + horizontals...

Per vertical:
  col(2) + start_row(2) + end_row(2)

Per horizontal:
  row(2) + col(2) + width(2)

border_color_rgb is 24-bit RGB from theme.editor.split_border_fg.
When no splits are active, the BEAM sends counts of 0 for both separator types.
```

### 0x85: retired `gui_git_status`

Protocol version 136 (#6045, #6057) retires `gui_git_status` (`0x85`), the 12 legacy `git_*` outbound actions (`0x18..0x1E`, `0x38..0x3A`, `0x3C`, `0x42`), and the legacy alias `git_commit_amend` (`0x3B`). Git Status now lives in the external `minga_git_extended` extension and renders through `gui_structured_list` (`0xBB`), `surface_action` (`0x89`), and `surface_action_payload` (`0x8A`).

### 0x86 — gui_agent_transcript

Resident agent-chat transcript stream (#2654). Carries the conversation as resident data so a frontend scrolls it from local state without a BEAM round-trip, decoupled from the `gui_agent_chat` (0x78) chrome model. Framing is `len32` (opcode + u32 payload length), so the payload can exceed 64KB and any frontend that recognizes the opcode sizes and skips it via the schema's generated `command_size`. Message bodies use the shared agent-chat message body codec.

The semantic-model builder scopes the resident set by `display_start_index` and bounds it with `agent_transcript_resident_max_bytes` as a contiguous most-recent suffix. It retains every selected message whole, and the `truncated` flag signals when older complete messages sit outside the window. The GUI adapter serializes that selected model exactly and never applies its own cap.

```
opcode(1) + payload_len(4) + payload

payload:
  version(1) = 1
  mode(1)              # 0 = full_replace, 1 = append
  epoch(4)
  truncated(1)         # 1 when older messages sit outside the resident window
  # full_replace (mode 0):
  count(4)
  # append (mode 1):
  trim_front(4)        # leading messages evicted from the store front this delta
  base_count(4)        # unchanged leading messages of the remainder to keep
  count(4)
  # both modes:
  count * message

message:
  id(4) + body_len(4) + body(body_len)   # body is the shared agent-chat message codec
```

This update can be preceded by `0xB9 gui_agent_transcript_details` in the same packet. The companion has no independent resident state; see its contract below.

Typed body payloads:
```
0x01 (user):      type(1) + text_len(4) + text
0x02 (assistant): type(1) + text_len(4) + text
0x03 (thinking):  type(1) + collapsed(1) + text_len(4) + text + duration_ms(4)
0x04 (tool_call): type(1) + status(1) + error(1) + collapsed(1) + duration_ms(4) + name_len(2) + name + summary_len(2) + summary + state(1) + step_len(2) + step + result_len(4) + result + auto_approved(1) + optional tool_preview_payload
0x05 (system):    type(1) + level(1) + text_len(4) + text
0x06 (usage):     type(1) + input(4) + output(4) + cache_read(4) + cache_write(4) + cost_micros(4)
0x07 (styled_assistant): type(1) + line_count(2), per line: run_count(2), per run: text_len(2) + text + fg(3) + bg(3) + flags(1), and if flags bit 0x08 is set: url_len(2) + url. Link URLs are limited to http, https, and mailto.
0x08 (styled_tool_call): type(1) + status(1) + error(1) + collapsed(1) + duration_ms(4) + name_len(2) + name + summary_len(2) + summary + state(1) + step_len(2) + step + line_count(2), per line: run_count(2), per run: text_len(2) + text + fg(3) + bg(3) + flags(1), and if flags bit 0x08 is set: url_len(2) + url, auto_approved(1) + optional tool_preview_payload. The summary uses a UTF-8-safe preview budget so the styled payload and appended auto-approval/preview bytes still fit. Link URLs are limited to http, https, and mailto.
0x09 (approval_tool_call): type(1) + status(1) + name_len(2) + name + summary_len(2) + summary + tool_call_id_len(2) + tool_call_id + session_id_len(2) + session_id + request_id_len(2) + request_id + preview_kind(1) + preview_line_count(2), per line: line_len(2) + line, then access_line_count(2), per line: line_len(2) + line, then rule_text(string16) + action_count(1), per action: key(string8) + decision(1) + label(string16), then key_hint_keys(string16) + key_hint_action(string16) once after the actions
0x0A (assistant_markdown): type(1) + block_count(2) + blocks...
0x0B (tool_call_with_retained_output): type(1) + retained_output_offer(16) + fields from `0x04` after its type byte.
0x0C (styled_tool_call_with_retained_output): type(1) + retained_output_offer(16) + fields from `0x08` after its type byte.
0x0D (tool_call_with_folder_recovery): type(1) + folder_recovery_offer(16) + action_label(string16) + key_hint(string16) + fields from `0x04` after its type byte.
0x0E (tool_call_with_source): type(1) + source_offer(16) + source_label(string16) + retained_output_present(1: 0/1) + retained_output_offer(16 if present) + fields from `0x04` after its type byte.
0x0F (styled_tool_call_with_source): type(1) + source_offer(16) + source_label(string16) + retained_output_present(1: 0/1) + retained_output_offer(16 if present) + fields from `0x08` after its type byte.
0x10 (user_sent_now): type(1) + text_len(4) + text. Your message sent into a working turn, which Minga read after a step (protocol 109, #5433). Same layout as `0x01`; frontends draw it inside Minga's reply, under a "You ↑ sent now" line, not as a new turn of yours.
```

For `thinking` (`0x03`, duration added in protocol 114 for #5494), `duration_ms` is the big-endian `u32` number of milliseconds the thought remained live before folding. `0` means unrecorded (live or legacy session without timing), `1..999` renders as `"Thought for <1 s"`, and `>= 1000` renders as `"Thought for N s"` where `N` is whole seconds (`duration_ms / 1000`). While thinking is still live and `duration_ms == 0`, frontends continue to draw `"Thinking…"`.

For `0x0D`, draw the stopped step and the action even when the card is collapsed. The BEAM supplies the full reason in `step`. Keep the action readable when the pane narrows and omit an empty key hint. Activating the action sends the exact message ID and offer from the displayed row; the frontend does not choose or grant folder access.

For `0x0E` and `0x0F`, `step` contains the completed action's words without the filename. Draw the source label as an in-app file link beside it, including while collapsed. The label is the BEAM's verified local filename, not a Markdown URL or a line number. The stable nonzero message ID and source offer are echoed by `agent_open_transcript_source`; the two offers are independent if retained output is also present. The frontend never sends a pathname. A malformed or zero source offer, empty label, or invalid retained-output presence byte is rejected.

Folder review uses the text prompt's scrollable input for the canonical path. Return (without modifiers) and clicking Confirm send the same `semantic_item_activate` action with surface 4, intent 1, the presented minibuffer generation, and item ID `Confirm`. A bare Return cannot submit a value review: it can be in flight from the previous prompt. Ordinary text prompts continue to accept a bare Return.

For `approval_tool_call` (`0x09`), `summary` is the card's headline: the question the BEAM asks in the decision's own words ("Write notes.txt?", "Run `mix test`?"). Frontends draw it as the card's title, add no words of their own, and never show `name`, the tool's raw name.

The card's controls and what it asks for come from the BEAM, never from the frontend (version 95):

- `access_lines` say what the call needs beyond the agent command sandbox's defaults, one line per kind: "Network access", "Write ~/Downloads", or "Runs without the sandbox: ..." for a command that runs unconfined, then "Why: ..." with the model's one-line reason. A rerun after a sandbox denial starts with a line saying the sandbox blocked it. Draw every line under the preview, as sent; an empty list draws nothing.
- `rule_text` is the trust rule a rule decision grants, for example "`gh pr view` with network", or empty when the card offers none. The same words already appear in the rule actions' labels; it is carried separately so a frontend can show it beside the preview without parsing a label.
- `actions` are the card's controls in display order. `key` is the key that answers the card (the BEAM resolves keys, so a frontend never maps a key to a decision itself), `decision` is the `agent_approval_decision` byte the control sends in `agent_tool_approval` (`0x68`), and `label` is its words. Draw each as `[key] label`, make each one clickable, and send its decision byte with the displayed session, request and tool-call IDs. A standard card sends `y` Allow once (1), `a` Always for this session (2), `t` This turn (3) and `n` Deny (4). A shell command that needs more than the sandbox's defaults and that the BEAM can derive a rule for sends `y` Allow once (1), `l` "Trust `<rule>` for this session" (5), `a` Always for this project (6, only when the project's rules can be saved) and `n` Deny (4). A shell command the BEAM cannot classify keeps the standard card, whose session and turn trust cover only that exact command.
- `key_hint_keys` and `key_hint_action` (version 99) are empty while the actions' keys answer the card. While the composer has focus its keys type into the draft instead, so they say how to leave it, for example `esc esc` and "answer with keys" from Vim Insert, or `esc` from Normal and in the CUA composer, with a leading `esc` for each completion list or picker open over the composer. Then draw each action as its `label` alone, still clickable, and show the hint as keys followed by the action; draw `[key] label` again once the hint is empty.

In an approval card, a command preview (`preview_kind` 2) is the decision itself, not a sample (a finished tool call keeps a sample of at most 300 characters). Its first line is `$ ` followed by the whole command with the command's own line breaks, up to 16,000 bytes; when the command is longer, the next line says how many characters are left out. A `cwd:` line follows when the session has a working folder. Frontends draw every line of a command preview wrapped to the card and never cut one at the card's edge: a part that is not drawn is a part approved unread. Diff, target and args previews are samples under a question that already names the file, so a frontend may show only their first lines.

For `tool_call` (`0x04`) and `styled_tool_call` (`0x08`), `step` is the one line the conversation shows for the call. The BEAM writes the sentence ("Waiting to run `mix test`", "Running `mix test`", "Read native.ex") and its shared `state` byte (`Minga.Design.Tokens.state_wire/1`: 1 working, 3 waiting, 4 stopped, 5 failed, 6 done). Frontends draw that state's glyph and render the sentence exactly as sent. `status` is authoritative for terminal outcomes: 0 = unfinished, 1 = complete, 2 = error, 3 = denied, 4 = cancelled, 5 = approval_expired. An unfinished call is working or waiting according to `state`. The retained `error` flag does not override the outcome.

Waiting for an earlier call or for approval does not count as execution time. Denial, known cancellation, approval expiry, and errors known to have occurred without execution carry no execution duration (`duration_ms = 0`). An admitted effect with an unknown result is an error with its retained explanation and output, not a fabricated cancellation or completion.

Markdown block payloads are BEAM-authored semantic structure. Frontends must render these blocks directly and must not infer code cards from styled-run flags, decorative rails, or all-code lines. Each block starts with `block_id(4) + kind(1) + flags(1)` and then a kind-specific payload:

- `0x01 paragraph`: `line_count(2) + styled_lines`
- `0x02 heading`: `level(1) + line_count(2) + styled_lines`
- `0x03 list_item`: `indent(1) + ordered(1) + ordinal(4) + line_count(2) + styled_lines`
- `0x04 blockquote`: `line_count(2) + styled_lines`
- `0x05 rule`: no payload
- `0x06 spacer`: `height(1)`
- `0x07 code_block`: `language_len(2) + language + label_len(2) + label + target_path_len(2) + target_path + capability_flags(1) + line_count(2) + styled_lines`
- `0x08 table`: `column_count(1) + alignments(column_count * 1) + header_cells(column_count * table_cell) + row_count(2) + rows(row_count * [column_count * table_cell])`

For code blocks, block flag `0x01` means complete; absence means streaming or incomplete. Capability flags are `0x01=copy`, `0x02=open`, and `0x04=apply`; frontends should only expose actions they actually implement. `block_id` is stable for a message and block index so streaming updates preserve identity.

For `0x08 table` (protocol 150, #6513), the block header is unchanged (`block_id(u32 BE) + kind(u8 = 0x08) + flags(u8 = 0)`), followed by `column_count(u8)` in `1..=64` (0 or `> 64` rejects with `ErrorKind::UnknownEnumValue`), `alignments(column_count * u8)` where `0=none`, `1=left`, `2=center`, `3=right` (`> 3` rejects with `ErrorKind::UnknownEnumValue`), `header_cells(column_count * table_cell)`, `row_count(u16 BE)` (`0` allowed for a header-only GFM table), and rectangular body `rows(row_count * [column_count * table_cell])`. Each `table_cell` is `run_count(u16 BE) + styled_runs` (reusing `styled_run`: `text(string16) + fg(u24 BE) + bg(u24 BE) + flags(u8) + [url(string16) if flags & 0x08 != 0]`) with no `line_count(u16)` wrapper around a cell. Total cells are capped at `1024` (`MAX_TABLE_CELLS = 1024`, `column_count * (1 + row_count) <= 1024`); exceeding the cap rejects on the wire with `ErrorKind::CountExceedsWindow` (checked overflow-safely as `row_count >= MAX_TABLE_CELLS || row_count + 1 > MAX_TABLE_CELLS / column_count`), raises `ArgumentError` in `AgentChatMessageCodec`, and falls back to readable paragraph lines with no padding in `MingaAgent.Markdown`.

`auto_approved`: 0=not auto-approved, 1=session trust, 2=turn trust.

`tool_preview_payload` is appended to current `tool_call` and `styled_tool_call` messages after `auto_approved`: `preview_kind(1) + preview_line_count(2) + lines...`, with each line encoded as `line_len(2) + line`. Preview kinds match approval previews: 0=args, 1=diff, 2=command, 3=target. Tool-call previews are inline context only; `approval_tool_call` keeps the same preview payload fields as part of its required approval card shape.

Styled run flags: 0x01=bold, 0x02=italic, 0x04=underline, 0x08=link URL present, 0x10=code run (monospaced, preserve whitespace). The 0x10 bit is a run-level hint only and must not be used to infer fenced block boundaries, code-card containers, or language labels.

`epoch` is an opaque change token; a frontend that receives an `epoch` different from the one its store was built under must treat the frame as authoritative for that epoch. `mode`:

- **full_replace** — clear the store, then set it to the `count` messages in order. Emitted on first frame of an epoch, on epoch change, or on a non-prefix divergence (e.g. compaction).
- **append** — an incremental delta within the current epoch. Apply in this order: drop `trim_front` messages from the **front** of the store (cap eviction of older messages); of the remainder, keep the first `base_count` messages unchanged; then upsert each of the `count` messages by `id` (a new `id` appends; a matching `id` patches the streaming last message in place).

`base_count` is the count of unchanged leading messages **of the remainder** (after the `trim_front` drop), i.e. keep `[0, base_count)` and upsert from there. It is **not** the store's resident count, and is normally less than it on every streaming patch (the patched last message is part of the upserted suffix). A frontend desyncs (drops the delta and requests / awaits the next `full_replace`) only when its resident count is **less than** `trim_front + base_count`, meaning the delta cannot be applied against what the store holds. Because eviction rides `trim_front`, an over-cap session in steady streaming keeps emitting bounded appends rather than degrading to a full replace per frame.

### 0xB9 — gui_agent_transcript_details

This optional `len32` command immediately precedes the `0x86` or `0xB0` update whose emitted entries it annotates, in the same packet. Its epoch must equal the update's epoch. Each detail identifies a distinct message in the emitted suffix, in the order those messages appear. A resent row with no detail has none; untouched prefix rows retain all their facts. A frontend that draws these details attaches them before applying the transcript update. It rejects the frame when the epoch differs from the update's or a detail names a message the update does not emit, or names it out of order, because those are details it cannot place. A companion no update follows is ignored, and a second companion before the update replaces the first.

The payload is `epoch(u32) + count(u32)`, then `count` records: `id(u32) + has_diff(u8) + lines_added(u32) + lines_removed(u32) + edit_filename(string16) + started_at_unix_ms(u64) + stop_key(string16) + timestamp(string16) + footer_kind(u8) + footer_label(string16) + footer_duration(string16) + occurred_at_unix_ms(u64) + turn_number(u32)`. `has_diff = 1` means show the exact counts, including zero; `0` means there are no recorded counts. The filename is for an edit approval header. A nonzero start time is a Unix-millisecond clock anchor for a running tool; zero means absent. Draw the stop shortcut only when the conversation has an active Stop target and the current keyboard scope advertises its hint. The failure summary is part of the existing step sentence, not an interpretation of output by the frontend.

`timestamp` is a BEAM-formatted local time, or empty when not recorded (kept for compatibility and the TUI). `occurred_at_unix_ms` is the entry's Unix-millisecond wall-clock timestamp, or `0` when absent, so native frontends format relative gap dividers and exact hover times locally. `turn_number` is the authoritative 1-based user turn number in the full active transcript (before display cuts, pinned-row reordering, or resident byte-cap truncation), or `0` for non-user entries or when unset. Footer kind `0` has two empty strings and no strip. Kind `1` carries the waiting label on the active approval row and an empty duration. Kind `2` carries the changed-file label and elapsed duration on the last substantive row of a completed reply. The frontend draws the footer inside that reply. The active Review shortcut comes separately from chat section `0x19`, so changing bindings does not rewrite saved transcript rows.

### 0x87 — gui_request

Requests a native Open, Save As, or Attach Files panel. The BEAM owns the request lifecycle, target buffer, or initiating conversation draft. The frontend owns only native panel presentation and returns the selected filesystem paths through `file_dialog_result`. `request_type` is `0` for Open, `1` for Save As, and `2` for Attach Files (multi-select composer chooser with `Attach` as the confirmation button and `suggested_path` naming the conversation's working directory when available).

```
opcode(1) + payload_len(2) + request_id(4) + request_type(1) + suggested_path_len(2) + suggested_path
```

`request_type` is 0 for Open and 1 for Save As. Open uses an empty suggested path and permits multiple file selections. Save As carries the current full path when one exists, otherwise the buffer display name. The frontend must return the same `request_id`, including on cancel. A result for a stale request is ignored. Save As completion always applies to the originating buffer, even if the user changes tabs before the panel completes.

This command is an out-of-band lifecycle command. It is not retained or coalesced with render frames. The native frontend must suspend editor focus reclamation while the panel is open and restore the editor as first responder after acceptance or cancellation.

### 0x99 — gui_notifications

Structured notification center state for native frontends. The BEAM owns the model and sends full snapshots. Native frontends render the stack as bottom-right chrome and send dismiss or action clicks back through `gui_action`.

```
opcode(1) + payload_len(2) + payload(payload_len)

Payload:
  version(1) + notification_count(2) + notifications...

Per notification:
  id_len(2) + id + level(1) + flags(1) + created_at(8) + updated_at(8)
  + auto_dismiss_ms(4) + title_len(2) + title + body_len(2) + body
  + source_len(2) + source + repeat_count(2) + action_count(1) + actions...

Per action:
  id_len(2) + id + label_len(2) + label + key_len(2) + key
```

`version` is currently 2 (protocol version 102 added `repeat_count` and each action's `key`). `level`: 0 = info, 1 = warning, 2 = error, 3 = success, 4 = progress. Flags: bit 0 = dismissable; bit 1 = chip actions, the error card anatomy of an extension install failure (docs/design/anatomy.md, "Error card"): the frontend draws each action as a button chip with its `key` (a short `SPC !` sequence such as `SPC ! r`) and the card carries no Messages action. `created_at` and `updated_at` are Unix seconds; a repeated failure keeps its `created_at` and moves `updated_at`. `auto_dismiss_ms` uses `0xFFFFFFFF` for no auto-dismiss; error cards never auto-dismiss. `repeat_count` is how often the same failure was reported while its card showed, 1 the first time; frontends show "×N" after the title when it is above 1. `key` is the leader sequence that runs the action (for example `SPC b m`), shown beside its label, and empty when no key runs it.

The order of `notifications` is oldest first, so the last one is the newest. Every error card without the chip-actions flag ends with an action whose id is `messages`: it opens `*Messages*` on the card's error entry and closes the card. A chip-actions card leaves that action off the wire, and the BEAM still answers it. A click anywhere on an error card's title or body, chip-actions or not, sends `notification_action(id, "messages")`, so frontends need no extra opcode for it. A "+N more" control for cards the frontend does not show sends `execute_command("view_messages")`.

macOS draws the newest three cards at the bottom right (docs/design/anatomy.md, "Error card"). The Go TUI draws only the newest notification as one card inside its registry placement, which the BEAM right-aligns and sizes with `MingaEditor.Layout.NotificationCard`; each action is a clickable "Label key" that sends the same `notification_action` as the macOS button, and `x` sends `notification_dismiss`. The BEAM records every error card in `*Messages*` at error level, so the error survives after its card is dismissed.

## GUI Action Input Opcode (Frontend → BEAM)

The frontend sends user interactions with native chrome back to the BEAM using the `gui_action` opcode (0x07). This opcode lives in the input event range, not the GUI chrome range.

The blame column in `gui_gutter` uses `surface_action` (`0x89`) with pane-scoped surface `197`. Unlike a constant singleton offer, its offer names the actual column publication.

```
opcode(1) + action_type(1) + payload...
```

<a id="extension-card-focus"></a>
### Native extension focus

The macOS and GTK frontends report extension focus through `surface_action` (`0x89`) on host-owned surface `199` (`extension_card_focus`). Use `enter` or `leave` for a card on surface `131`, and `rail_enter` or `rail_leave` for the extension-provider sidebar on surface `7`. Each observation carries `row_id = 0` and the exact nonzero offer of the committed surface. A card and sidebar with the same offer number are distinct. Sessions and native filter text entry do not use the extension rail verbs. These observations have no payload and never invoke an extension action; pointer actions still use their original surface, action ID, and payload.

Send an enter for a different surface or a replacement offer on a responder that retains focus, and a leave for the current offer when that surface loses focus. Moving between controls within the same surface does not send an edge. Discard teardown of an older local focus occurrence even if it names the same offer. Send observations and subsequent physical keys through the same ordered writer. An observed focus edge takes effect before queued input drains, but a shortcut requires the exact acknowledged live extension offer.

Send bare Escape as an ordinary `key_press` with its nonzero input sequence. The Editor first gives it to pending input; otherwise it releases the exact captured extension focus without hiding the surface or invoking Close. The committed card or list's `focused` field reports the decision. Return keyboard focus to the editor only when a committed frame covers the Escape input sequence, still includes the exact captured surface and offer with `focused = 0`, and the same local focus occurrence is current. Use the existing wrap-aware input sequence comparison; a coalesced frame may cover a later input. A rejected frame, missing surface, replacement offer, or modal takeover does not prove release.

Send the native `leave` before a Space gesture from the new responder. If the Editor has already released or covered the reported extension occurrence, a Space Begin cannot bind the document or modal until the corresponding native focus transition reaches the Editor. The retained observation has no display or shortcut authority.

### Retained multiline agent prompt

The editable draft lives only in the BEAM PromptBuffer. Window 65534 uses the existing styled window transport as a **windowed**, soft-wrapped row store, never a resident document. Logical positions are UTF-8 byte positions; `buf_line` is a logical line and `visual_index` is its continuation index. The viewport top names the logical source line, with `visual_row_offset` naming its continuation. Cursor and selection overlays are viewport-relative display cells. Source-backed `gui_text_presentation` identities support the ordinary retained text-input lifecycle.

Prompt accessibility section `0x0C` names the surface **Agent prompt** and uses its retained TextPresentation ID as the accessibility generation. Cursor and selection ranges use row-local composed UTF-16 offsets mapped from canonical source bytes, including wrapped rows and paste replacements. `focus_window` for the prompt validates that generation against the exact active lease and current prompt owner before focusing the real agent pane; it never creates a WindowTree buffer or replaces a draft from a stale accessibility observation.

Actions 0x66 and 0x67 must echo that exact committed TextPresentation generation (u64), not an accessibility generation or frontend counter. Physical fit admits an exact published, retained lease for the current prompt-buffer owner, including before the frontend's ordered text-activation event; it does not admit editing or scrolling. Scroll and text input still require the exact active lease. Unknown, discarded and replacement-owner observations are rejected. Fit dimensions must be positive u16 values. Capacity comes from the **maximum available** inner text allocation after controls/padding, not the collapsed composer height. The BEAM chooses `max(1, min(total_visual_rows, 8, max_rows))`, subject to advertised resource limits. Learned fit survives ordinary edits to the same owner, but not a replacement prompt.

Scrolling changes only the BEAM-owned logical/continuation viewport anchor, never draft content or cursor. Editing and cursor motion restore caret-follow. Frontends draw only committed wrapped rows, keep Send/Stop outside the scrolling aperture, and do not independently wrap the read-only `AgentChat.prompt` metadata. `AgentChat.prompt_visible_rows`, window geometry and rows are published atomically from the same projection. Obsolete active gutter ownership is retired with ordinary inactive gutter metadata, without weakening snapshot validation or forcing recovery keyframes.

| Action Type | Name | Payload | Description |
|-------------|------|---------|-------------|
| 0x07 | toggle_panel | panel(1) | User toggled a panel |
| 0x0C | open_file | path_len(2) + path(path_len) | Open or switch to a file |
| 0x0F | file_tree_collapse_all | (empty) | Collapse all directories in tree |
| 0x10 | file_tree_refresh | (empty) | Refresh file tree |
| 0x15 | agent_tool_toggle | message_id(4) | Toggle collapse/expand of the agent tool or thinking entry with the stable transcript message ID |
| 0x16 | execute_command | name_len(2) + name(name_len) | Execute a named command or editor-owned semantic input request |
| 0x18–0x1E | retired | - | Legacy `git_status` sidebar actions retired in protocol v136 in favor of `surface_action` (`0x89`) / `surface_action_payload` (`0x8A`) |
| 0x22–0x23 | retired | — | Replaced by `space_leader_gesture`; rejected by protocol v85 |
| 0x82 | space_leader_gesture | phase(1), plus codepoint(4) + modifiers(1) for phase 4 | Begin (0), tap (1), initial repeat (2), subsequent repeat (3), chord (4), or cancel (5) a physical Space press. Begin binds the original BEAM owner without an edit; resolutions from a changed or interrupted owner are ignored. |
| 0x83 | text_commit | origin(1), plus window_id(2) + presentation_id(8) for origin 1, then text_len(2) + UTF-8 text | One committed native string. Ordered input (0) is resolved by the current keyboard owner; marked document composition (1) is admitted only against its original displayed source. CUA document text is a single bulk edit, not separate key presses. |
| 0x24 | find_pasteboard_search | direction(1) + text_len(2) + text(text_len) | Search from the macOS find pasteboard |
| 0x2D | file_tree_edit_confirm | edit_token(4) + text_len(2) + text(text_len) | Confirm the matching admitted file tree inline edit |
| 0x2E | file_tree_edit_cancel | (empty) | Cancel file tree inline edit |
| 0x2F | scroll_to_line | window_id(2) + generation(8) + line(4) | Scroll the named window without changing focus |
| 0x40 | file_tree_drop | target_index(2) + target_path_hash(4) + target_kind(1) + modifiers(1) + target_id_len(2) + target_id + target_path_len(2) + target_path + source_count(2) + sources... + generation(4) | Report an identity-bound drag/drop intent |
| 0x41 | fold_toggle_at_line | window_id(2) + generation(8) + buffer_line(4) | Toggle the fold in the named window without moving focus or cursor |
| 0x43 | config_update | key_len(1) + key + type_tag(1) + value_payload | Update a typed config option from the native Settings UI |
| 0x44 | config_query | (empty) | Request the current native Settings state |
| 0x45 | notification_dismiss | id_len(2) + id | Dismiss one notification |
| 0x46 | notification_action | id_len(2) + id + action_id_len(2) + action_id | Invoke one inline notification action |
| 0x47 | power_thermal_state | low_power(1) + thermal_state(1) | Report low power mode and thermal pressure changes. `thermal_state` is 0 nominal, 1 fair, 2 serious, 3 critical, 255 unknown. |
| 0x4D | retired | - | `observatory_inspect` retired in protocol v136 in favor of `surface_action` (`0x89`) |
| 0x58 | extension_action | extension_id_len(2) + extension_id + action_len(2) + action + extension_payload | Invoke an extension-owned frontend action through the active shell; the trailing payload is opaque to shared GUI action decoding |
| 0x5A | system_will_unmount | path_len(2) + path | A volume is about to unmount; BEAM protects buffers under the mount path |
| 0x5C | chat_scrolled_away_from_bottom | (empty) | Reader left the transcript bottom; pauses BEAM-side auto-follow (pin flag only, no offset move) |
| 0x5D | chat_returned_to_bottom | (empty) | Reader returned to the transcript bottom; re-pins auto-follow (pin flag only, no offset move) |
| 0x5F | picker_query_changed | generation(4) + edit_seq(4) + query_len(2) + query | Replace the native picker's complete query when the edit belongs to the active generation and is newer than the last acknowledged edit |
| 0x60 | picker_item_activate | activation_generation(4) + activation_id(4) | Activate the exact picker item offered by the current BEAM-owned picker snapshot |
| 0x62 | search_focus | replace_mode(1) | Open or focus the native search toolbar |
| 0x63 | file_dialog_result | request_id(4) + outcome(1) + path_count(2) + paths | Complete a correlated native file-dialog request |
| 0x64 | focus_window | window_id(2) + generation(8) | Request semantic activation of the exact accessible pane; the BEAM ignores a stale pane generation |
| 0x65 | semantic_item_activate | surface(1) + intent(1) + generation(4) + item_id_len(2) + item_id | Activate an exact completion, picker, file-tree, command-completion, timeline or Review item |
| 0x66 | agent_prompt_fit | window_id(2) + generation(8) + columns(2) + max_rows(2) [+ metric_kind(1 = 1) + width_dpt(2) + fallback_narrow_dpt(2) + fallback_wide_dpt(2) + ascii_advances(190)] | Report the maximum physical inner text allocation for committed prompt window 65534; frontends rendering proportional composer text append decipoint width metrics (211 bytes total) so the BEAM wraps to measured text width while keeping display columns unchanged |
| 0x67 | agent_prompt_scroll | window_id(2) + generation(8) + delta_rows(4, signed) | Scroll the committed prompt by wrapped visual rows; positive is down |
| 0x68 | agent_tool_approval | session_id(string16) + request_id(string16) + tool_call_id(string16) + decision(1) | Resolve only the displayed session's admitted request and pending tool call |
| 0x69 | scroll_to_visual_rank | window_id(2) + presentation_id(8) + rank(4) | Scroll the named wrapped resident pane to a visual row without moving its cursor or focus. The BEAM ignores stale presentations. |
| 0x6A | agent_read_retained_output | message_id(4) + retained_output_offer(16) | Read the capture offered by this tool occurrence. Echo the opaque offer from its committed message. Unrelated transcript updates leave the offer valid. A changed result, workspace, or conversation makes it stale. |
| 0x6B | agent_composer_submit | prompt_generation(8) + attachment_offer(8) | Send the displayed draft now. Echo the committed prompt generation and attachment offer, or zero when no attachment offer was shown. A changed workspace, conversation, draft, attachment set or active turn refuses the action without clearing the draft or queuing it. |
| 0x6C | agent_question_action | offer(8) + step(1) + action(1) + index(1) | Act on the exact displayed question card and step. Actions: 0 choose row (index, including typed row), 1 visit step (index), 2 submit, 3 decline, 4 later, 5 previous row, 6 next row, 7 type, 8 confirm. Other actions use index 0. The BEAM rejects stale offers and steps. |
| 0x6D | agent_stop_turn | session_id(string16) + request_id(string16) | Stop only the active request identified by the committed Stop control. A stale or repeated action must not recall prompts from, or stop, a replacement turn. |
| 0x6E | agent_composer_queue | `prompt_generation(8) + attachment_offer(8) + kind(1) + session_id(string16) + request_id(string16) + sequence(8)` | Queue the displayed draft for the exact active turn. Kind `0` steers; kind `1` queues a follow-up. Echo the committed prompt, attachment, and queue identities from the same frame. A stale action does not send, queue, or clear the draft. |
| 0x6F | agent_start_remedy | `remedy(1)` | Run the remedy the displayed failed start offers: `1` retry, `2` set up provider. The BEAM runs it only while the active Agent tab still offers that remedy, so a click on a stale notice does nothing. |
| 0x70 | picker_fit | generation(4) + rows(2) | Report how many result rows the frontend's picker list shows. `generation` is the picker's `activation_generation`; `rows` is positive. The BEAM moves a picker page (PageDown, PageUp) by `rows`. |
| 0x71 | tasks_drawer_action | `flags(u8) + offer(u64) + payload` | Bit 0 clear: pointer `row_id(string8) + action(string8)`, with the row's `approval_offer`. `select` selects the row; `q` and `focus` use an empty row ID. An empty-list action uses an empty row ID and `empty:<command_id>` from the presented empty list (version 91). Bit 0 set: key `codepoint(u32) + modifiers(u8)`, with `key_offer`. Bit 1 says the full request (or Stop prompt) was visible. The BEAM resolves keys. An exact offer permits revealing a request; decisions also require visibility. |
| 0x72 | agent_notification_open | `identity(16)` | A click on a "needs you" notification. `identity` is the `agent_desktop_notification` (`0x61`) identity of the clicked alert. The BEAM opens the tasks drawer with the keyboard on that alert's task, selected by identity, and answers nothing: the row shows the task as it is now, and single-letter keys are ignored for 300 ms. An identity the BEAM no longer knows opens the drawer on the first task that needs you. |
| 0x73 | which_key_press | `path(string16) + codepoint(4) + modifiers(1)` | Press a which-key row's key, as if typed. Echo `path` from the committed `gui_which_key_panel` (`0xB8`) that drew the row. The BEAM presses the key only while the open panel still matches that path, so a click on a stale panel does nothing. |
| 0x74 | which_key_back | `path(string16)` | Go back up to a breadcrumb crumb's `path`. The BEAM goes up only while the open panel is below that path. |
| 0x75 | agent_continue_turn | `session_id(string16) + request_id(string16)` | Continue the interrupted request shown by the stopped conversation. A stale action cannot continue a replacement turn. This action does not send or clear the draft or advance the queue. |
| 0x76 | agent_queue_action | `action(u8) + workspace_id(u32) + record_id(string16) + row_id(u64) + row_revision(u64) + removed_id(u64) + removed_revision(u64)` | `0` select, `1` remove, `2` put back after, `3` put back before, `4` edit, `5` close, `6` return to the composer from empty, `7` send now (protocol 109, #5433): the pending message goes after Minga's current step, inside its reply. Send the displayed pending pair for select, remove, edit, send now and both placement actions. A row's own icon button sends its own pair, whatever is selected. Placement also names the displayed removed pair. When the queue was drawn with nothing waiting, placement sends an absent pending pair and the removed pair; select, remove and edit always require the pending pair. Close and empty use no pairs. An absent pair is two zeroes. A stale conversation or row leaves the queue unchanged. |
| 0x77 | subagent_peek_action | `kind(u8) + window_id(u16) + displayed(string16) + target(string16) + row(u32) + column(u32)` | `0` pointer Started and `7` keyboard Return: parent window and target token. Return opens the selection only while the parent transcript owns input. If the same conversation's composer took focus, Return goes to that composer with the attachment offer the frontend saw (`displayed`, decimal or empty). `1` sibling: child window, displayed token and target token. `2` Brief, `3` composer cursor, `4` send, `5` close and `6` inspect: child window and displayed token, no target token. Only `3` includes a nonzero cursor coordinate. `8` commits UTF-8 text from `target` to the exact focused composer: child window and displayed child token, or reserved window `65534` and the parent composer presentation in decimal. Stale windows or tokens cannot retarget an action. |
| 0x78 | act_menu_action | Pointer: `offer_id(u64) + action_id(u16) [ + target_visible(u8) ]`; bound key: `offer_id(u64) + codepoint(u32) + modifiers(u8) + target_visible(u8)`; bound text: `offer_id(u64) + 0xFF(u8) + size(u32) + utf8` | A bound menu sends target visibility (0 or 1) for pointer and key choices. Pointer action `0` dismisses; `0xFFFF` opens the filter. Nonempty bound text filters that menu only. |
| 0x79 | review_ribbon_act | `window(u16) + gutter_revision(u64) + kind(u8) + unit(u64) + source_line(u32) + byte_column(u32) + screen_row(u16) + screen_column(u16)` | Offer actions for the exact painted ribbon head (`kind`: 0 text, 1 deletion). A frontend uses the head it painted, including a sticky head. The BEAM validates the committed revision and exact review group. |
| 0x7A | act_menu_target | `kind(u8) + target` | Open a menu for an exact chrome target. Picker (0): generation(u32) + activation ID(u32). Fold (1): window(u16) + generation(u64) + source line(u32). File tree (2): generation(u64) + item ID(string16). Approval (3): session, request, and tool-call IDs (each string16). Tasks row (4): row ID(string16) + displayed approval offer(u64). |
| 0x34 | system_will_sleep | (empty) | System is about to sleep |
| 0x35 | system_did_wake | (empty) | System woke and BEAM should refresh external state |
| 0x36 | cmd_copy | (empty) | Execute mode-aware copy from the macOS menu or the Linux ⌃⇧C chord |
| 0x37 | cmd_cut | (empty) | Execute mode-aware cut from the macOS menu |
| 0x38–0x3C, 0x42 | retired | - | Legacy `git_status` sidebar actions retired in protocol v136 in favor of `surface_action` (`0x89`) / `surface_action_payload` (`0x8A`) |
| 0x7F | agent_folder_recovery | message_id(4) + folder_recovery_offer(16) | Choose a folder from the exact blocked step. Both fields must be nonzero (protocol version 79). |
| 0x81 | agent_open_transcript_source | message_id(4) + source_offer(16) | Open the exact verified local file offered by the displayed completed step; both fields must be nonzero (protocol version 83). |
| 0x84 | drop_files | drop_id(4) + target(1) + target fields + path_count(2) + paths(string16 each) | Files dropped on the frontend. `gui_drop_result` (`0xB7`) echoes `drop_id`. Target `0` is a text position, followed by window_id(2) + presentation_id(8) + row_index(4) + row_id(8) + utf16_offset(4), as `editor_text_event` names one. Target `1` is the agent transcript, with no further fields, and attaches at the composer's cursor. Target `2` is the Home composer, followed by its nonzero image offer(u64), since protocol version 143. The BEAM decides which files to attach, open, or refuse. |
| 0x85 | inline_object_action | object_id(4) + action(1) [ + window_id(2) + presentation_id(8) + row_index(4) + row_id(8) + utf16_offset(4) ] | Act on an inline object a row drew, named by its `object_id`. Action `0` opens the object, `1` removes it, `2` shows its Act menu and `3` moves it to the text position that follows, named as `editor_text_event` names one; only a move carries the position. The terminal sends `0` for a left click on an object's columns in the composer, `2` for a right click, and `3` when a left press on an object is released on other composer text. The BEAM ignores an object id its draft no longer has (protocol version 98). |
| 0x86 | pane_row_fit | window_id(2) + generation(8) + rows(2) | Native measured body rows for the exact presented pane allocation. Version 152 defines `rows = 0` under an active native rail as a measurement, not a missing report. Zero resolves a pending or open blame presentation as too small and is inert for ordinary editor layout. Positive fits retain their existing behavior. The payload is unchanged. Zero reporting and handling activate with the blame implementation. |
| 0x88 | chat_visible_anchor | epoch(u32) + entry_id(u32) + block_index(u32) | Report the navigable transcript item (prompt card, activity rail, assistant reply prose, or individual fenced code block) intersecting the vertical center of the transcript viewport, falling back to the nearest navigable item if the center lands on a gap or divider. `epoch` is the `0x86 gui_agent_transcript` presentation epoch displayed by the frontend. `entry_id == 0` clears the anchor without moving scroll; nonzero stores `{entry_id, block_index}`, unpins auto-follow, and syncs the BEAM scroll offset when that entry has a start line. `block_index` is encoded as a two's-complement 32-bit signed integer inside `u32` (`0xFFFFFFFF` = `-1` whole entry or rail, `0..0x7FFFFFFF` = 0-based fenced code block). Frontends send it whenever scrolling leaves the bottom and once scrolling settles while unpinned, including after executing `page_down` (`1`) or `page_up` (`2`), and must cancel any pending debounced anchor report when switching conversations (epoch change) or returning to bottom. The BEAM rejects any anchor whose `epoch` does not match the active `TranscriptProjection.presentation_epoch/1`. |
| 0x89 | surface_action | surface_id(u8) + offer(u64) + action_id(string8) + row_id(u64) | Semantic intent from a shared or singleton UI surface (`gui_structured_list`, `0xBB`, `gui_popover_card`, `0xBC`, or singleton surfaces `192..194`, `196..200`). `surface_id` is disjoint across archetypes: `0..127` belong to `structured_list_surface` (`0` diagnostics, `1` quickfix, `2` output, `3` install_output, `4` observatory, `5` edit_timeline, `7` extension_sidebar, `8` [snapshot_drawer](#snapshot-drawers), `9` `remote_nodes_popover`; `6` git_status retired in v138), `128..191` belong to `popover_card_surface` (`128` hover, `129` signature_help, `130` float_popup, `131` extension_panel, `132` `mcp_status`), and `192..255` belong to dedicated singleton surfaces (`192` empty_state, `193` new_project_modal, and `194` onboarding use constant `offer = 1`, while `196` remote conversation, `197` blame column, `198` agent send-error recovery, and `200` `header_bar` use their actual published opaque nonzero `offer`, never constant `1`). On `remote_nodes_popover` (`9`, v160, #6812), per-row `"open_file"`, `"new_agent"`, `"retry_host"`, and `"connect_host"` require `row_id > 0`, and footer `"manage_all_hosts"` and `"dismiss"` require `row_id == 0`. On `mcp_status` (`132`, v160, #6812), `"mcp_setup"`, `"mcp_stop"`, and `"dismiss"` require `row_id == 0`. On `header_bar` (`200`, v160, #6812), `"open_agents"` carries the clicked item's displayed `item_id` in `row_id` (`0` falls back to `SPC a l` only for a combined single chip; unknown `item_id` values are ignored by the BEAM), while `"toggle_which_key"`, `"open_project_switcher"`, `"toggle_nodes_popover"`, `"toggle_left_sidebar"`, `"toggle_bottom_drawer"`, and `"toggle_right_sidebar"` require `row_id == 0`. For structured lists, `offer(u64)` uniquely identifies the displayed list instance among all concurrently displayed instances sharing `surface_id` (because `surface_action` omits `instance_id`); Diagnostics and Quickfix reserve `"close"`, `"lsp_restart"`, `"lsp_info"` and `"tool_manage"` for `row_id == 0`, and `"visit"` for `row_id > 0`. Output uses `"resize"` with `row_id` in `10..60`, carrying the clamped integer height percentage. For popover cards, `offer(u64)` uniquely identifies the displayed card instance among all concurrently displayed cards sharing `surface_id` (because `surface_action` omits `card_id`); well-known `action_id` values `"open"`, `"actions"`, `"focus"`, `"copy"` and `"close"` require `row_id == 0`, `"link"` requires `row_id > 0`, and extension panels may send custom non-empty `action_id` values with optional `row_id`. For singleton surfaces, Home Hub unit actions (`"composer_submit"`, `"composer_insert_newline"`, `"pick_model"`, `"review"`) require `row_id == 0` and `"composer_focus"` requires `row_id` in `0..1`; New project modal actions (`"submit"`, `"cancel"`) require `row_id == 0`; onboarding unit actions (`"next"`, `"back"`, `"finish"`, `"skip"`, `"cancel"`, `"copy_config_preview"`, `"remote_host_add"`) require `row_id == 0`, boolean/model actions (`"set_editing_model"`, `"custom_font_focus"`, `"set_font_ligatures"`, `"remote_host_focus"`, `"set_install_cli"`, `"set_sandbox_enabled"`, `"set_extension_source"`) require `row_id` in `0..1` (where `"set_extension_source"` maps to `onboarding_extension_source`: `0` hex, `1` git), `"set_mcp_server"` requires `row_id` in `0..2` (`onboarding_mcp_mode`: `0` off, `1` read_only, `2` sessions), `"set_agent_approval"` requires `row_id` in `0..2` (`onboarding_approval_mode`: `0` none, `1` destructive, `2` all_preserved), and `"set_font_size"` requires `row_id` in `0..255`; agent send-error recovery (`198`, v157, #6515) requires opaque nonzero `offer`, `action_id` in `{"retry", "sign_in", "choose_model", "open_messages"}`, and positive `row_id` matching the `gui_agent_transcript` error row `message_id` (`u32`). [Native extension card focus](#extension-card-focus) uses host surface `199` and the committed offer from surface `131`. Payloads with `offer == 0`, an empty `action_id`, or a mismatched `row_id` on a known action are malformed. Unknown non-empty `action_id` values (including invalid UTF-8) decode and are dropped by the BEAM handler unless handled by the target surface (such as extension panels). The BEAM validates `surface_id` and `offer` against the displayed surface. The [snapshot drawer rules](#snapshot-drawers) define the exceptions to a current offer: exact filter offers, eligible Hosts Cancel and Disconnect receipts (live on surface `3`, reserved on surface `8` in v149 until #6446), and Install Output's stale close. Constant-offer singleton surfaces (`192..194`) check only that the sender matches the singleton contract and do not distinguish a reopened display (Home Hub and New project modal reconcile text edits with `generation` and `edit_seq`, and onboarding font selection with `font_selection_seq`). |
| 0x8A | surface_action_payload | surface_id(u8) + offer(u64) + action_id(string8) + row_id(u64) + aux_id(u64) + payload(string16) | Payload-bearing semantic intent from a shared or singleton UI surface (`gui_structured_list`, `0xBB`, `gui_popover_card`, `0xBC`, or singleton surfaces `192..194` since `protocol_version = 130`). Carries `aux_id(u64)` and `payload(string16)` in addition to the `surface_action` (`0x89`) identity fields. Because `surface_action_payload` also omits `instance_id` (and `card_id`), `(surface_id, offer)` uniquely identifies the target instance across all concurrently displayed instances sharing `surface_id`. Payloads with `offer == 0` or an empty `action_id` are malformed. Used by Output (`set_query` with query in `payload`, `scroll_away` with `row_id` = first visible row and `aux_id` = scroll sequence, `observe_viewport` with `row_id` = first visible row and `aux_id` = resume generation), Git Status (`commit` and `amend` with commit message in `payload`), custom extension sidebars, Home Hub (`composer_change` with `row_id == 0` and `aux_id` = edit sequence in `0..0xFFFF_FFFF`, `0` = unsequenced default; `act_menu` with `row_id == 0`, `aux_id == 0`, and `payload` = non-empty Home item ID such as `project-1`, `recent-1`, or `task-<id>` to focus that actionable row and open its shared Act Menu), New project modal (`change` with `row_id == 0` and `aux_id` = edit sequence in `0..0xFFFF_FFFF`, `0` = unsequenced default), and onboarding (`select_step` with a 1..255 byte payload, `set_theme`, `custom_font_change`, `set_available_fonts`, `toggle_mcp_harness` with `harness_id` in `payload`, `remote_host_change` with draft host text in `payload`, `remote_host_remove` with `host_id` in `payload`, and `toggle_extension` with `extension_id` in `payload` require `row_id == 0` and `aux_id == 0`; `set_font_family` requires `row_id == 0` and carries `font_selection_seq` in `aux_id` `0..0xFFFF_FFFF`, where `0` preserves the current sequence and `1..0xFFFF_FFFF` updates `gui_onboarding.font_selection_seq`). |
| 0xA5 | onboarding_oauth_start | (none) | Start or retry a fresh ChatGPT OAuth browser sign-in flow (#6181). |
| 0xA6 | onboarding_oauth_cancel | (none) | Cancel an in-flight waiting ChatGPT OAuth attempt via the serialized commit owner (#6181). |
| 0xA7 | onboarding_oauth_sign_out | (none) | Sign out of ChatGPT OAuth and revoke the stored `oauth.json` credential (#6181). |
| 0xA8 | onboarding_api_key_save | provider_id(string8) + api_key(string16) | Write-only explicit save of a Direct API key directly to `credentials.json` (#6181). Survives wizard cancel; never echoed in `gui_onboarding`. |
| 0xA9 | onboarding_api_key_delete | provider_id(string8) | Immediately revoke a Direct API key from `credentials.json` (#6181). |
| 0xAB | onboarding_gateway_update | kind(u8) + payload | Update one new-gateway draft field or model entry (`0` set_name: `name(string16)`, `1` set_base_url: `base_url(string16)`, `2` set_token: `token(string16)` write-only and never echoed, never sent per keystroke or on blur: send immediately before `onboarding_gateway_verify` when clicking `Verify /models` with a newly entered nonempty local token (first token or replacement), omit when `gateway.has_token == 1` and no new token was entered locally, and send `""` only for an explicit user action clearing the saved draft token, `3` toggle_model: `model_id(string16) + selected(u8)`, `4` upsert_manual_model: `model_id(string16) + tools(u8) + context_window(u32) + max_output(u32)`, `5` remove_manual_model: `model_id(string16)`) (#6181). |
| 0xAC | onboarding_gateway_verify | (none) | Verify the current new-gateway draft against `/models` off the Editor GenServer without storing credentials (#6181). |
| 0xAD | onboarding_gateway_discard_draft | (none) | Discard the unsaved new-gateway draft without touching any existing saved gateway (#6181). |
| 0xAE | onboarding_ai_input_focus | focused(u8) | Focus or blur a Step 3 text or password input field so wizard shortcuts pause while typing (`0` blur, non-zero focus) (#6181). |
| 0xB1 | drop_image_data | drop_id(4) + target(1) + target fields + media_type(string16) + suggested_name(string16) + source_label(string16) + data(string32) | Raw image bytes dropped on the frontend without a backing file on disk (protocol version 145, #5300). `gui_drop_result` (`0xB7`) echoes `drop_id`. Target encoding matches `drop_files` (`0x84`): `0` is a text position (`window_id(2) + presentation_id(8) + row_index(4) + row_id(8) + utf16_offset(4)`), `1` is the agent transcript (attaches at the composer's cursor), and `2` is the Home composer (`offer(8)`, nonzero). `media_type` is an advisory UTF-8 MIME type (may be empty); the BEAM validates the raw bytes by magic-byte sniffing (PNG, JPEG, GIF, WebP) and ignores the advisory type when choosing the attachment format. `suggested_name` is an optional UTF-8 filename (may be empty; the BEAM falls back to `"image.png"`, `"image.jpg"`, `"image.gif"`, `"image.webp"`, or `"image"`). `source_label` is an optional UTF-8 dragging app name (may be empty; `*Messages*` logs `<name> from <source_label>` when present and `<name> (dropped image data)` when absent). `data` is `u32` byte count followed by raw bytes. Frontends and the BEAM both cap raw input payloads at 25 MB (`26,214,400` bytes), and the BEAM prepares images locally to fit within 1568 px on the long edge and 3.5 MB before storage; the wire decoder rejects empty `data` (`0` bytes), trailing bytes, non-UTF-8 string fields, and payloads over 25 MiB (`26,214,400` bytes) as malformed. Non-composer editor panes refuse raw image data because there is no file on disk to open. |

See [Snapshot drawers](#snapshot-drawers) for surface `8` on both `0x89` and `0x8A`.

See [Native extension card focus](#extension-card-focus) for host singleton `199` on `0x89`.

Send the observation before any later key on the same connection. Report a focus edge, or report `enter` for a new committed offer when the same responder retains focus. Moving between controls within one card does not produce an edge. A native teardown for an older local focus occurrence must not report a `leave`, even if the offer is unchanged. In the Editor, a newer `enter` supersedes the previous focus before any queued effect or next key is admitted. Only the matching acknowledged, still-live offer can give a shortcut authority.

<a id="checked-onboarding-clicks"></a>

**Checked onboarding clicks**

Swift and GTK send the shared actions described here. They use `gui_action` (`0x07`), singleton `surface_id = 194` and `offer = 1`. A dash means the field is absent, not an encoded zero or empty string. Version 156 retires sub-opcodes `0xA3`, `0xA4`, `0xAA`, `0xAF`, and `0xB0` from `gui_action`; the BEAM rejects them and they are unavailable for reuse.

| Sub-opcode | `action_id` | `row_id` | `aux_id` | `payload` | Existing operation (`Commands.Onboarding`) |
|---|---|---|---|---|---|
| `0x89` | `adjust_font_size` | `0` decrease, `1` increase | — | — | `set_font_size(state, current_draft_size ± 1)` |
| `0x8A` | `set_ai_plugin_selected` | `0` deselect, `1` select | `0` | Exact offered catalog plugin ID, 1–255 UTF-8 bytes | `toggle_ai_plugin(state, plugin_id, selected?)` |
| `0x89` | `set_apple_intelligence` | `0` clear, `1` select | — | — | `set_apple_intelligence(state, selected?)` |
| `0x89` | `set_gateway_expanded` | `0` collapse, `1` expand | — | — | `gateway_toggle(state, expanded?)` |
| `0x89` | `retry_failed` | `0` | — | — | `retry_failed(state, async?: true)` |
| `0x89` | `open_home` | `0` | — | — | `open_home(state)` |

- **Malformed bytes:** The decoder rejects a non-`1` onboarding offer, the wrong sub-opcode for a name in the table, out-of-range flags, nonzero reserved fields, and malformed framing (including trailing bytes). For plugin selection it also rejects empty, oversized or non-UTF-8 IDs. The catalog lookup is a separate domain check: a syntactically valid ID does not grant permission to select an unknown or Extras-only extension.
- **Admission and stale controls:** The new routes belong to `GuiActionHandler` under `Admission`'s onboarding scope, not global or service scope. A different exclusive modal rejects them; with no active onboarding modal there is no wizard to act on. A different `surface_id` cannot dispatch to onboarding. `offer = 1` identifies the singleton, not a frame or a reopened wizard. Senders use the committed control, and the receiver checks current eligibility rather than treating a well-formed packet as evidence that the control is still offered.
- **Appearance:** Only the Swift wizard's decrement and increment buttons move off `0x4E`. Apply their delta to the current BEAM draft on the Appearance step, keep the save lock and the `6..72` point clamp, and do not accept Reset on this route. A late stepper click must not fall through to the global action. View menu and native zoom gestures keep the globally admitted `0x4E` route. When onboarding is active, that existing route still adjusts the wizard draft; Reset still restores its snapshot font size. GTK's wizard steppers already use `set_font_size`, the absolute setter also used for numeric entry.
- **Step 3:** The AI plugin setter uses the exact offered ID and requested selection, never a blind invert or a row index. Apple Intelligence remains macOS-only when offered; preserve the visibility, source-override and availability checks, including restoration of the prior default on clear. Gateway expansion is a presentation choice, not a credential action. Collapsing still invalidates an in-flight verification reference so a late result cannot reopen or update the card. The three setters require the current AI step and preserve the onboarding owner's save/edit locks.
- **Finish:** Retry and Open Home are tied to the current Finish result, not to the final step. Both clients can offer them elsewhere in the wizard when that result permits. Retry is inert when `can_retry` is false or work is already running. It keeps the displaced-Finish guard and the save-versus-retry-apply split and stays asynchronous. Both Open Home and Continue to Home use the same intent; either `can_open_home` or `can_continue_to_home` must still hold. Keep the existing onboarding teardown and transition rather than issuing an unconditional editor command.
- **Credentials and native entry:** OAuth start/cancel/sign-out, API key save/delete, gateway update (every kind), gateway verify and gateway draft discard stay dedicated. The typed AI text/password focus event also stays separate. Neither generic sub-opcode offers a credential alias; a string payload here is a catalog ID, not a serialization of any typed action. `Frontend.Manager` still redacts the dedicated secret packets and seals API keys and gateway tokens before broadcast.

<a id="checked-home-clicks"></a>

**Checked Home click replacement**

Swift and GTK Next controls (including Add as project), All sessions and conversation rows send `gui_action` (`0x07`) sub-opcode `0x8A` with `(surface_id, offer, action_id, row_id, aux_id, payload) = (192, 1, "activate_item", 0, 0, item_id)`. The payload is the exact offered UTF-8 ID, at most 255 bytes: `action-` plus a nonempty command identifier or `task-` plus a nonempty conversation identifier. This is not a command execution endpoint. `0x89`, missing or invalid IDs, nonzero row/aux fields and non-`1` Home offers reject at the wire boundary.

The receiving route belongs to `GuiActionHandler` with ordinary surface admission and the existing `EmptyStateBuilder.home_actionable?/1` guard. Under a covering modal or when Home is no longer the active surface, do nothing. Resolve a command ID against the Home owner's current offered next actions (and the All sessions footer), preserving current project/folder and command availability. Do not fall back to the broader known-command list from `Launchpad.activation/2`. For a conversation, require exact membership in `EmptyStateBuilder.retained_chat_ids/1`; a stale task row cannot open a different session. Call `Commands.Launchpad.activate/2` only after this admission. `offer = 1` is the existing Home singleton marker, not a per-frame token.

Keep `0x5B` for `project-N` and `recent-N`: that index can name a different path after a list changes, and this singleton does not publish an offer identifying the list snapshot. This does not move the Home actions already sent through `0x89` or `0x8A`, and does not change New Project's modal actions.

The `gui_action` sub-opcodes `0x72` (`agent_notification_open`) and `0x7A` (`act_menu_target`) remain live despite retirement of the inbound commands with the same numeric values. Both uses of `0x73` remain live: BEAM-to-frontend `gui_completion` and the `which_key_press` action in the opposite direction.

Native Cmd+V and the Edit menu send `execute_command("paste_system_clipboard")` instead of sampling the general pasteboard in the frontend. The editor resolves the focused paste through its ordered system clipboard owner; later durable input, text-presentation lifecycle events and input barriers follow it in order. Native field editors keep their own Paste selector, and terminal and IME text still use their payload-bearing paste events.

Git Status Copy Path sends `execute_command("copy_git_path:<panel_id>:<section>:<path>")`. The first two fields are decimal integers and the remainder is the exact offered path, which may contain colons. The editor verifies the row against the installed panel before copying through the same general clipboard owner.

`semantic_item_activate` surfaces are `1 = completion`, `2 = picker`, `3 = file_tree`, `4 = command_completion`, `5 = timeline`, `6 = review`, and `7 = agent_prompt_completion`. Agent prompt completion intent `1` accepts the offered candidate whose `id` matches, as Enter does; it uses generation `0` and is ignored when no current candidate has that `id`. Completion and command-completion intent `1` accepts the item. Picker intents are `1 = activate item`, `2 = activate action`, and `3 = dismiss`. Dismissal sends the visible picker's activation generation and an empty item ID. A stale dismissal cannot close a replacement picker. File-tree intents are `1 = primary`, `2 = toggle`, `3 = open in split`, `4 = delete`, `5 = rename`, `6 = duplicate`, `7 = new file`, and `8 = new folder`. Creation names the parent entry; an empty ID means the project root, not the cursor entry. Timeline intent `1` navigates to the named entry; intent `2` reviews the exact offered full file path. Review intents are `1 = back to chat` and `2 = review latest`. Review uses the opaque item ID and generation from status section 0x10, bound to the shell registration, workspace/session, tab, pane incarnation and selected source. Refresh is offered only while stale.

All targeted handling resolves the BEAM-issued identity before applying the action. A stale generation or missing target leaves editor semantics unchanged, logs a warning with the surface, generation, ID, and reason, and resets frontend render observations so the next frame is authoritative.

The BEAM decoder constructs `%MingaEditor.Target{surface: surface, intent: intent, generation: generation, item_id: item_id}` for semantic activations. Handlers pass this value through resolution and application; they do not replace it with an index or reselect the subject from active editor state. EX9015 enforces this source contract without changing the wire format.

Buffer-picker choices retain the buffer process identity, not its current list position. Removing an earlier buffer cannot redirect a queued selection or Kill action. Named file-tree mutations preserve the current selected path when their asynchronous refresh arrives, including a selection made while the refresh was pending.
Approval decisions use `1 = allow once`, `2 = trust for session` (the tool, or one exact shell command), `3 = trust for this turn`, `4 = deny`, `5 = trust the card's rule for this session` and `6 = trust the card's rule always in this project`; `0` and unknown values are rejected. A decision the displayed card did not offer is refused (`decision_not_offered`), and a rule decision grants exactly the rule the card showed. The admitted `Request.request_id`, not a display turn counter, is the request identity. The Session validates all three IDs and caller authority in one serialized resolution. Stale or unauthorized actions leave the current approval and draft intact.


Picker row fit follows [ADR-0001](adr/0001-frontend-owns-row-fit.md): how many result rows fit is a presentation fact, so the frontend counts the rows it draws and reports them with `picker_fit`. It sends the action after it draws a picker and again when the count changes (a resize, a preview that takes rows, section headers). The BEAM accepts a report only for the open picker's generation, keeps the last accepted count across pickers so a key typed before the next report still pages by what the frontend last showed, and forgets it when a frontend attaches. Until a frontend reports, a page is one row: a page never passes a row the user has not seen. The BEAM never derives the page size from terminal rows.

Protocol version 28 retires `file_tree_click` (0x03), `file_tree_toggle` (0x04), `completion_select` (0x05), `breadcrumb_click` (0x06), `panel_switch_tab` (0x09), `file_tree_new_file` (0x0D), `file_tree_new_folder` (0x0E), `minibuffer_select` (0x17), `file_tree_delete` (0x30), `file_tree_rename` (0x31), `file_tree_duplicate` (0x32), `file_tree_move` (0x33), `file_tree_open_in_split` (0x3D), and `timeline_navigate` (0x4F). These sub-opcodes reject all payloads. Breadcrumb and panel-tab actions had no behavior and have no replacement.

Git Status panel and file actions echo the nonzero big-endian `u64` panel ID from the snapshot that offered the control or commit draft. The BEAM rejects the action before scheduling work or dispatching a remote event if that exact panel is no longer installed, even if the replacement shows the same repository. File actions also echo the path and section of the exact offered row. Unscoped payloads are invalid. Commit messages are UTF-8 bytes preceded by their big-endian `u16` byte length. For `git_commit`, `amend` is exactly `0` or `1`.

For `file_tree_drop`, `target_kind` is `1` for a directory and `0` for a file. Each source is encoded as `path_len(2) + path(path_len)`. The BEAM validates the generation and resolves the stable target ID before handling the drop. The retained target index is observation metadata, not an activation target. Drops onto files resolve to that named file's parent directory.

For `extension_action`, shared decoding stops after `extension_id` and `action`; the remaining bytes are passed unchanged to the active shell or extension adapter. Frontends should use this only for extension-owned actions, not for shared chrome interactions that need a durable cross-frontend contract.

For `file_dialog_result`, `outcome` is 0 for cancel, 1 for Open, and 2 for Save As. Cancel requires zero paths, Open requires one or more `string16` paths, and Save As requires exactly one `string16` path. The BEAM clears the matching request before applying the result. Cancel and write failure preserve buffer contents and dirty state.

## Settings State (0x97)

`gui_config_state` uses the standard 0x90+ envelope: `opcode(1) + payload_len(2) + payload`. The payload is `option_count(2) + options + theme_preview_count(2) + theme_previews + keybinding_count(2) + keybindings`.

Each option is `name_len(1) + name + type_tag(1) + value_payload`. Type tags are `0x01` boolean, `0x02` signed integer, `0x03` string, `0x04` atom encoded as a string, and `0x05` float64. Strings use a 16-bit byte length. Theme previews are `display_name_len(1) + display_name + atom_len(1) + atom + editor_bg(3) + editor_fg(3) + accent(3)`. Keybindings are `mode_len(1) + mode + key_len(2) + key + command_len(2) + command + description_len(2) + description`.

The frontend sends `config_query` when the Settings window appears. It sends `config_update` for each changed control. The BEAM applies the option immediately and persists GUI-originated changes to `~/.config/minga/gui_settings.exs`, loaded after `config.exs` and `.minga.exs` but before `after.exs`.

## Menu Bar (0xAD)

`gui_menu_bar` is the leader keymap the macOS menu bar mirrors (docs/design/surfaces.md, Mouse, pattern 2). It uses the standard envelope: `opcode(1) + payload_len(2) + payload`, and the payload is `item_count(2) + items`. Each item is `path(string16) + label(string16) + section(string16) + kind(1) + command(string16) + platform_key(string8)`.

- Items arrive in which-key order, a group before its contents. `path` is the formatted sequence after `SPC` (`a q f`); its key count is the item's depth. The menu shows `SPC` and the path dimmed after the label, because a native menu cannot draw a key sequence in its shortcut column.
- `kind` is `0` for a command and `1` for a group, whose contents become a submenu below the top level. `section` is the which-key section; a change of section starts a new menu section.
- `command` is the command a click runs through `execute_command`; it is empty for a group and for a command that takes arguments. `platform_key` is the ⌘ equivalent (`⌘S`) the menu puts in its shortcut column, or empty.

The BEAM sends it at connect and whenever the keymap changes (config reload), only when it changed. The TUI has no menu bar and does not consume it; the mode pill and which-key are its mouse path.

## Theme Color Slots

Theme colors are sent as `{slot_id, r, g, b}` tuples in the `gui_theme` opcode. The slot IDs are organized by UI domain:

The "Source" column shows which `Theme.t()` field each slot reads from (see `lib/minga_editor/ui/theme/slots.ex`). Slots that share a source will always have the same color value. Frontends that need fallback colors before the first `gui_theme` arrives can use the Doom One defaults listed below.

### Editor + Tree (0x01-0x0F)

| Slot | Name | Source | Usage |
|------|------|--------|-------|
| 0x01 | editor_bg | `editor.bg` | Editor content background |
| 0x02 | editor_fg | `editor.fg` | Editor content foreground |
| 0x03 | tree_bg | `tree.bg` | File tree sidebar background |
| 0x04 | tree_fg | `tree.fg` | File tree default text color |
| 0x05 | tree_selection_bg | `tree.cursor_bg` | Selected entry background |
| 0x06 | tree_dir_fg | `tree.dir_fg` | Directory name color |
| 0x07 | tree_active_fg | `tree.active_fg` | Currently open file highlight |
| 0x08 | tree_header_bg | `tree.header_bg` | Tree header background |
| 0x09 | tree_header_fg | `tree.header_fg` | Tree header text color |
| 0x0A | tree_separator_fg | `tree.separator_fg` | Tree border/separator color |
| 0x0B | tree_git_modified | `tree.git_modified_fg` | Modified file indicator |
| 0x0C | tree_git_staged | `tree.git_staged_fg` | Staged file indicator |
| 0x0D | tree_git_untracked | `tree.git_untracked_fg` | Untracked file indicator |
| 0x0E | tree_selection_fg | `editor.fg` | Selected entry foreground (same as editor fg) |
| 0x0F | tree_guide_fg | `tree.separator_fg` | Indentation guide (same as tree separator) |

### Tab Bar (0x10-0x17)

| Slot | Name | Source | Usage |
|------|------|--------|-------|
| 0x10 | tab_bg | `tab_bar.bg` | Tab bar background |
| 0x11 | tab_active_bg | `tab_bar.active_bg` | Active tab background |
| 0x12 | tab_active_fg | `tab_bar.active_fg` | Active tab text |
| 0x13 | tab_inactive_fg | `tab_bar.inactive_fg` | Inactive tab text |
| 0x14 | tab_modified_fg | `tab_bar.modified_fg` | Modified indicator color |
| 0x15 | tab_separator_fg | `tab_bar.separator_fg` | Tab separator color |
| 0x16 | tab_close_hover_fg | `tab_bar.close_hover_fg` | Close button hover color |
| 0x17 | tab_attention_fg | `tab_bar.attention_fg` | Attention indicator (agent activity) |

Tab bar slots are nil when the theme has no `tab_bar` section. Frontends should fall back to editor bg/fg.

### Popups and secondary surfaces (0x20-0x2A)

| Slot | Name | Source | Usage |
|------|------|--------|-------|
| 0x20 | popup_bg | `popup.bg` | Popup background |
| 0x21 | popup_fg | `popup.fg` | Popup text |
| 0x22 | popup_border | `popup.border_fg` | Popup border |
| 0x23 | popup_sel_bg | `popup.sel_bg` | Selected item background |
| 0x24 | popup_key_fg | `popup.key_fg` | Key binding text color |
| 0x25 | popup_group_fg | `popup.group_fg` | Group heading color |
| 0x26 | popup_desc_fg | `popup.fg` | Description text (same as popup fg) |
| 0x27 | surface_alt | `modeline.bar_bg` | Secondary terminal surface background |
| 0x2A | popup_sel_fg | `popup.sel_fg` | Selected item foreground |

### Modeline + Status Bar (0x30-0x3A)

| Slot | Name | Source | Usage |
|------|------|--------|-------|
| 0x30 | modeline_bar_bg | `modeline.bar_bg` | Status bar background |
| 0x31 | modeline_bar_fg | `modeline.bar_fg` | Status bar text |
| 0x32 | modeline_info_bg | `modeline.info_bg` | Info section background |
| 0x33 | modeline_info_fg | `modeline.info_fg` | Info section text |
| 0x34 | mode_normal_bg | `modeline.mode_colors[:normal]` bg | Normal mode indicator bg |
| 0x35 | mode_normal_fg | `modeline.mode_colors[:normal]` fg | Normal mode indicator fg |
| 0x36 | mode_insert_bg | `modeline.mode_colors[:insert]` bg | Insert mode indicator bg |
| 0x37 | mode_insert_fg | `modeline.mode_colors[:insert]` fg | Insert mode indicator fg |
| 0x38 | mode_visual_bg | `modeline.mode_colors[:visual]` bg | Visual mode indicator bg |
| 0x39 | mode_visual_fg | `modeline.mode_colors[:visual]` fg | Visual mode indicator fg |
| 0x3A | statusbar_accent_fg | `tree.active_fg` | Accent for status segments (same as tree active) |

Mode color slots fall back to `modeline.bar_fg` / `modeline.bar_bg` when a mode isn't defined in the theme's `mode_colors` map.

### Accent (0x40)

| Slot | Name | Source | Usage |
|------|------|--------|-------|
| 0x40 | accent | `tree.active_fg` | Global accent color (same as tree active) |

### Gutter + Git (0x50-0x58, 0x62)

| Slot | Name | Source | Usage |
|------|------|--------|-------|
| 0x50 | gutter_fg | `gutter.fg` | Line number foreground (non-current lines) |
| 0x51 | gutter_current_fg | `gutter.current_fg` | Current line number foreground |
| 0x52 | gutter_error_fg | `gutter.error_fg` | Diagnostic error sign color |
| 0x53 | gutter_warning_fg | `gutter.warning_fg` | Diagnostic warning sign color |
| 0x54 | gutter_info_fg | `gutter.info_fg` | Diagnostic info sign color |
| 0x55 | gutter_hint_fg | `gutter.hint_fg` | Diagnostic hint sign color |
| 0x56 | git_added_fg | `git.added_fg` | Git added sign color |
| 0x57 | git_modified_fg | `git.modified_fg` | Git modified sign color |
| 0x58 | git_deleted_fg | `git.deleted_fg` | Git deleted sign color |
| 0x59 | highlight_read_bg | `editor.highlight_read_bg` | Document highlight background for read references |
| 0x5A | highlight_write_bg | `editor.highlight_write_bg` | Document highlight background for write references |
| 0x5B | selection_bg | `editor.selection_bg` | Selection background and text highlight fallback |
| 0x62 | gutter_fold_fg | `gutter.fold_fg` | Fold indicator color |

### Agent status (0x5C-0x61)

Each agent status slot carries the colour of the design token state it shows, resolved through the state's colour role (see `docs/design_tokens.toml`).

| Slot | Name | Source | Usage |
|------|------|--------|-------|
| 0x5C | agent_status_idle | waiting state, `waiting` role | Idle status |
| 0x5D | agent_status_working | working state, `minga` role | Thinking and tool execution |
| 0x5E | agent_status_iterating | working state, `minga` role | Iterating |
| 0x5F | agent_status_needs_you | needs_you state, `needs_you` role | Approval, questions, failed start |
| 0x60 | agent_status_done | done state, `done` role | Completed |
| 0x61 | agent_status_errored | failed state, `failure` role | Errors |

### Design token colour roles (0x70-0x8F)

One slot per colour role in `docs/design_tokens.toml`. The slot IDs, role names and sources are generated: `Minga.Design.Tokens.color_role_slot/1` on the BEAM, `ColorRole` raw values in Swift, and `generated.ColorRole` in Go. Frontends draw a role through these slots instead of a colour literal. The Go TUI requires every role slot in each `gui_theme`.

| Slot | Role | Source |
|------|------|--------|
| 0x70 | you | `agent.user_label` |
| 0x71 | minga | `agent.minga_fg` |
| 0x72 | minga_shade | minga mixed over surface at 25% |
| 0x73 | needs_you | `agent.attention_fg` |
| 0x74 | failure | `gutter.error_fg` |
| 0x75 | done | `agent.status_done` |
| 0x76 | warning | `gutter.warning_fg` |
| 0x77 | waiting | `agent.status_idle` |
| 0x78 | info | `gutter.info_fg` |
| 0x79 | group | `popup.group_fg`, else `popup.fg` |
| 0x7A | text | `editor.fg` |
| 0x7B | text_muted | `gutter.fg` |
| 0x7C | surface | `editor.bg` |
| 0x7D | surface_raised | `popup.bg` |
| 0x7E | surface_bar | `modeline.bar_bg` |
| 0x7F | border | `popup.border_fg` |
| 0x80 | focus | `popup.title_fg`, else `modeline.filetype_fg` |
| 0x81 | you_shade | you mixed over surface at 23% |
| 0x82 | minga_kept | minga mixed over surface at 75% |

## Forward-Compatibility: Skip-Length for Unknown Opcodes

Standard new opcodes >= 0x90 use a 2-byte big-endian length prefix after the opcode byte:

```
<<opcode::8, payload_length::16-big, payload::binary-size(payload_length)>>
```

This allows older frontends to skip unknown standard-envelope opcodes gracefully without crashing. When a decoder encounters an opcode >= 0x90 that it doesn't recognize, it:

1. Reads the 2-byte length field
2. Skips `length` bytes forward
3. Continues decoding the next command

For opcodes < 0x90 that are unknown, the decoder must throw an error (it cannot determine the payload size). Known opcodes may document a wider envelope when the payload can exceed 64KB. `clipboard_write` (0x90) and `gui_file_tree` (0x93) are such exceptions and use a 4-byte length field.

**Example:** A BEAM running version 0.3.0 introduces a new `OP_GUI_NEW_FEATURE = 0x91`. A macOS frontend running 0.2.0 receives this opcode. Because 0x91 >= 0x90 and uses the standard envelope, it reads the length prefix, skips that many bytes, and continues. The frontend remains functional even though it doesn't render the new feature.

This convention is enforced on the BEAM side: all new opcodes >= 0x90 must use a documented length-prefixed encoding. See `lib/minga_editor/frontend/protocol/gui.ex` for the encoder implementation.

**Current 0x90+ opcodes:**
- `OP_CLIPBOARD_WRITE (0x90)` — clipboard write command (32-bit length-prefixed)
- `OP_GUI_INDENT_GUIDES (0x91)` — indent guide positions per window (16-bit length-prefixed)
- `OP_GUI_LINE_SPACING (0x92)` — renderer line spacing multiplier (16-bit length-prefixed)
- `OP_GUI_FILE_TREE (0x93)` — semantic file tree rows (32-bit length-prefixed)
- `OP_GUI_CURSOR_ANIMATION (0x95)` — cursor movement animation preference (16-bit length-prefixed)
- `OP_GUI_FOCUS_OWNER (0xAA)`: authoritative keyboard owner (16-bit length-prefixed).

### 0x95 — gui_cursor_animation

Sends whether GUI renderers should animate cursor movement. The frontend must still disable animation when the platform Reduce Motion accessibility setting is active.

```
opcode(1=0x95) + payload_length(2=0x0001) + enabled(1)
```

Fields:
- `enabled`: `1` enables smooth cursor movement, `0` snaps the cursor directly to the BEAM-reported position.

### 0xAA: gui_focus_owner

This is keyboard focus inside the editor. Whether the frontend itself is in the foreground (the terminal window has the focus, or the macOS app is active) is a separate fact the frontend reports with `frontend_foreground`; see [`PROTOCOL.md`](PROTOCOL.md#0x13-frontend_foreground).

When a picker opens while Minga is in the background, bringing its window forward must focus the picker query, not the editor. The BEAM names the keyboard owner so native lifecycle events restore the right responder without guessing from the view hierarchy.

Protocol version 30 adds focused hover and the empty launchpad to the existing surface table below. Version 29 native clients reject values 12 and 13, so the exact `ready` version handshake rejects those clients before any frames are streamed. The opcode and ten-byte payload shape are unchanged.

```
opcode(1=0xAA) + payload_length(2=10) + responder(1) + surface(1) + window_id(4) + generation(4)
```

All integers use big-endian byte order. The payload is exactly 10 bytes; frontends reject other payload lengths.

| Field | Meaning |
|-------|---------|
| `responder` | `0` editor view, `1` picker query, `2` search query, `3` inline edit field |
| `surface` | `0` editor, `1` file tree, `2` agent, `3` Git status, `4` conflict, `5` inline edit, `6` inline ask, `7` prompt, `8` picker, `9` completion, `10` command completion, `11` search, `12` focused hover popup, `13` empty launchpad, `14` the tasks drawer, `15` the conversation queue, `16` the act menu, `17` the diagnostics drawer, `18` the output drawer, `19` the quickfix drawer, `20` the install output drawer, `21` the snapshot drawer (reserved in v146) |
| `window_id` | Active BEAM editor window ID, unsigned 32-bit |
| `generation` | Prompt activation, picker activation, insert completion, command-completion presentation, or admitted file-tree edit generation; zero for surfaces without a source generation, unsigned 32-bit |

The owner follows keyboard dispatch precedence: conflict, active inline edit, active inline ask, prompt, picker, populated insert-mode completion, command completion, active native search, focused hover, then the active keymap scope. A pending completion trigger without a populated popup does not claim input. A file-tree scope with an admitted edit token names the inline edit field; confirm and cancel restore the editor responder with file-tree surface. Other file-tree, agent, Git status, hover, launchpad, and editor input uses the editor view. Prompt, conflict, inline ask, completion, and command-completion keys also route through that view to the BEAM. Search keys remain in the native search field.

Every scope, including agent, yields command-line input (Escape included) to the command handler, so command completion names the command-completion surface in all scopes.

Normal-mode leader sequences name `editor_view / editor` when the underlying source yields to the leader FSM: the launchpad, file-tree browse, Git status, and agent chat or file viewer navigation. This decision comes from BEAM input admission, not which-key visibility. Native file-tree edits and focused hover keep their earlier handler priority. Focused agent composer input remains agent-owned.

**Snapshot drawer ownership (v146, reserved until #6446).** The owner is `(responder = 0, surface = 21, window_id = active BEAM window, generation = 0)` when the ordinary snapshot drawer owns keyboard input. It is not document ownership (`0`, `0`) or Install Output ownership (`0`, `20`). The editor-view responder carries keyboard events to the BEAM; it does not admit document IME, document Review shortcuts, or automatically focus a native filter field. A different responder or a nonzero generation with `21` is malformed. A rejected frame leaves the committed owner unchanged.

For active window `70000`, the complete reserved command is `AA 00 0A 00 15 00 01 11 70 00 00 00 00`. The wire golden checks the ten-byte payload independently of live chrome admission.

The same frame marks [StructuredList surface `8`](#snapshot-drawers) focused when it assigns owner `21`. Existing higher-priority owners still win: a covering Act Menu claims `16` and a picker claims `8` in the **focus** vocabulary, even while the drawer remains visible underneath. On dismissal the Editor derives ownership from the current state. An uncovered drawer that is still focused regains `21`; a blurred, closed, or displaced drawer does not. A focused Install Output drawer claims `20`, and otherwise the existing focus rules pick the next owner.

When a focused snapshot drawer in normal mode yields a leader chord to the Editor, owner `21` and its active window stay the logical keyboard origin through that chord. Yielding to the leader scopes the handling of those keys, not the drawer's native focus or document-editing authority. The row offer still names row targets. Only the separately committed filter offer and an eligible field can authorize filter callbacks.

The semantic UI encoder sends exactly one command when the owner changes and on every keyframe, before window content. It sends none when the owner is unchanged in a delta frame. The command belongs to the frame transaction: a rejected frame must not change focus. A recovery keyframe restores the authoritative owner even when the previous frontend state was lost.

Native frontends apply the named responder; they never choose a responder the frame did not name. If a field is not registered yet, they retain the owner and apply it when the field enters the hierarchy. Native modals and active native text editing, including input method composition, defer owner application until editing ends. Window activation, hierarchy rebuild, file drop, and native modal completion reapply the last committed owner.

The Go TUI retains the decoded owner in its committed chrome store and resolves its focused component from that fact, never from surface visibility. It has no native responder chain and continues sending keys to the BEAM. Agent input likewise uses the editor responder on macOS: `agent` is the BEAM-routed surface, not a separate native text field. Command input is `command_completion` or `prompt`, not a new minibuffer responder. Source generations are not a frontend-created counter; the enclosing frame identifies every committed change.

The Go keyboard dispatcher uses that resolved component to gate local navigation, retained-preview activation, agent shortcuts, and transcript-key scrolling. It checks responder and surface together: a native inline-edit owner cannot activate file-tree rows. Missing or invalid ownership falls through to BEAM input, never a visibility-derived fallback.

The generated `focus/` conformance family replays complete frame transactions on Swift, Go, and the BEAM oracle. Every step asserts `expect.focus_target = {surface, responder, window_id, generation}` derived from `MingaEditor.FocusOwner.derive/1`. Picker/search open-close, rename confirm-cancel, agent toggle, unchanged deltas, focused hover, launchpad, and reattach keyframes share the same bytes. Swift additionally hosts production `ContentView` and its registered native fields in `NSWindow`, asserting responder and focused accessibility identity. Activation-dependent AX checks require `NSApp.isActive && window.isKeyWindow`; first-responder checks are unconditional. See the [corpus format](https://github.com/getminga/minga/blob/main/test/conformance/corpus/README.md).

The reattach keyframe carries `reset_frontend: true` as corpus input. Shared runners replace their consumer before decoding it; the native replay also replaces the entire production window hierarchy. Assertions therefore cannot reuse the picker owner or responder established by the preceding frame. Responder waits are observational only, with no repeated focus-policy calls to repair the outcome.

### 0x91 — gui_indent_guides

Sends indent guide column positions and per-line indent levels for one window. Each guide is a vertical line the frontend draws at the given character column. The active guide (containing the cursor) is identified so the frontend can highlight it. Per-line indent levels let the frontend draw guide segments only in leading whitespace, preventing guides from bleeding through text content.

```
opcode(1=0x91) + payload_length(2) + window_id(2) + tab_width(1) + active_guide_col(2) + guide_count(1) + guide_cols... + line_count(2) + indent_levels...

Per guide:
  col(2)

Per line:
  indent_level(1)
```

Fields:
- `window_id`: which editor window these guides belong to
- `tab_width`: the tab width used for indent computation (for frontend reference)
- `active_guide_col`: the character column of the active guide (0xFFFF = no active guide)
- `guide_count`: number of guide columns that follow
- `col`: character column offset from content start (not screen left). The frontend converts to pixel position using `col * cellWidth + gutterPixelWidth`
- `line_count`: number of visible lines with indent level data that follow
- `indent_level`: effective indent level for this visible line (0-255, capped). A guide at column `col` should only be drawn on a line whose `indent_level > col / tab_width` (strict greater-than, so guides appear only in whitespace, not at the text-start column). Blank lines inherit the indent level of the next non-blank line below them so guides span through blank lines

The `line_count` + `indent_levels` section is optional for backward compatibility. If `payload_length` does not leave room for it after the guide columns, the frontend should fall back to drawing full-height guide columns (the pre-v0.4 behavior).

The BEAM sends this per frame as part of the atomic Metal command batch. Guides are gated by the `indent_guides` config option (default `true`). When disabled, no opcode is sent.

### 0x92 — gui_line_spacing

Sends the line spacing multiplier to the GUI frontend. Sent once during startup (alongside `set_font`) and again if the user changes the config at runtime.

```
opcode(1=0x92) + payload_length(2=0x0002) + spacing_x100(2)
```

Fields:
- `spacing_x100`: the spacing multiplier times 100 as a 16-bit unsigned integer. For example, 1.0 is 100, 1.2 is 120, 1.5 is 150.

The frontend uses this to compute `displayCellH = cellH * (spacing_x100 / 100.0)` for all row positioning. Line spacing is a **draw-time rendering hint only**: it has zero influence on BEAM-side layout, viewport, or scroll math. When the spacing changes at runtime the frontend recomputes its own rows-that-fit (`floor(content_pixels / (cell_height × line_spacing))`, one floor, where the pixels live) and sends an ordinary `resize` (0x02) carrying the new content row count. The BEAM lays out in exactly those rows and never divides by the multiplier itself. This resize does not re-trigger `0x92` (the emit is fingerprint-gated on the spacing value), so there is no feedback loop. See `docs/adr/0001-frontend-owns-row-fit.md`.

## Editor Text Presentation (0xA8)

`gui_text_presentation` binds a window's committed row store to an immutable input presentation. Fixed 11 bytes: `opcode:u8 = 0xA8, window_id:u16, presentation_id:u64`, all integers big endian. The command is staged inside a frame transaction after window data. Each frame supplies the current ID for every source-backed editor window; unchanged interaction data may reuse its ID.

A client reports text hits using that presentation ID, the row's store index, the row ID, and row-local composed UTF-16 offset. See `editor_text_event` and `text_presentation_state` in [PROTOCOL.md](PROTOCOL.md). Native drawing must publish its row hit geometry together with the exact snapshot that produced the displayed pixels. Committing a newer snapshot does not replace the input geometry of an older visible snapshot.

For a windowed wrapped payload, `ScrollPresentation.anchor_visual_row_offset` counts continuation rows retained before the visible anchor in that payload. Rows already trimmed from the payload are not counted again. The document viewport's visual-row offset can therefore differ from the payload-relative offset.

<a id="resident-source-lines"></a>
**Resident source lines (protocol_version 64, hidden rows in 66).** Both resident modes use one rule. Every row stands for the number of source lines in its `source_lines` field: 1 for a normal row, 0 for a wrap continuation, virtual line or block row, and for a `fold_start` row 1 in an unwrapped store or the fold's length in a wrapped store. A row that stands for at least one line starts a group, and the rows after it that stand for none (its wrap continuations, virtual lines and block rows) belong to that group. A row's current source line is the sum of the counts before its group's count-bearing row, so the embedded `buf_line` can be historical. The frontend never decides what a fold hides: it holds the rows it was sent, sums their counts, and in an unwrapped store hides the rows the frame names.

A resident store may begin with virtual or block rows that stand for no line (for example a virtual line above line 0). That leading run belongs to line 0's group, so line 0's group begins at row 0 and its count-bearing row is not its first row. A frontend draws a gutter entry and matches the cursor line on the count-bearing row of a group, never on the group's first row, and gives virtual and block rows neither.

**Hidden rows (protocol_version 66).** An unwrapped resident store keeps a row for every line, including the lines a closed fold hides, and every virtual row, including those on hidden lines. Store order is the order without folds: for each line, its rows above, its own row, its rows below. The first line of a closed fold shows a `fold_start` row in its own row's place, with the same row id a header has always had and a count of 1. Closing a fold is a one-row A2 splice that replaces the line's row with the header; opening it replaces the header with the line's row. The hidden lines' rows are never sent again for a toggle, so a toggle costs the same for a 20-line fold and a 10,000-line fold.

Section 0x0D names the rows the frame hides. For a closed fold over lines `first..last`, the hidden rows run from the first row after the header's group (the header and its rows below) up to, but not including, the first row of line `last + 1`'s rows above, or to the end of the store. So the rows above and below the header line stay visible, every row on a hidden line is hidden, and the rows above the first line after the fold stay visible. Those rows sit in the group of line `last`, a hidden line: a source line keeps its own group even when a fold hides it, and a pointer on such a row reports line `last`.

A resident store holds two coordinate spaces:

- A **store index** is a position in the retained store. A2 splices, A9 resident semantics (cursor row, cursorline, selection, guides, diagnostics, annotations) and every other field that names a row use store indices, exactly as before version 66.
- A **visible rank** is a store index less the hidden rows before it, and only a row that is not hidden has one. Every presentation quantity uses visible ranks: the committed anchor's position, a pending local scroll offset, scroll bounds and clamps, the scrollbar's extent and thumb, which rows a viewport draws, a row's y position, the row a pointer hits, and an absolute visual scroll target. The number of visible rows is the store row count less the sum of the hidden counts.

A frontend never draws, hit-tests or gives a gutter entry to a hidden row. Semantics that land on a hidden row are not drawn: a selection, diagnostic or annotation that crosses hidden rows shows only on the rows that show. A frontend converts between the two spaces from the sorted range list with prefix sums and a binary search, so a change to the list costs nothing per row. A wrapped resident store and a windowed payload hide no rows.

A final resident store must satisfy all of the following, or the frame is rejected without publishing any of it:

- every `fold_start` count is in range for the store mode (exactly 1 in an unwrapped store), and the sum of all counts equals `viewport.total_lines` (checked without integer overflow);
- the row count equals `viewport.total_visual_rows`, which counts every store row, hidden or not;
- a `wrap_continuation` row follows a normal, `fold_start` or `wrap_continuation` row;
- a leading run of rows that stand for no line contains only virtual and block rows, and a store with `total_lines > 0` has at least one count-bearing row;
- row ids are unique;
- the resident gutter's `line_count` equals the sum of the counts;
- the anchor line is below `total_lines`, and `anchor_visual_row_offset` is less than the row count of the anchor's group;
- the hidden ranges are strictly ascending with at least one visible row between two ranges, every `row_count` is at least 1, every `start_row` is at least 1, and every range ends within the store (`start_row + row_count <= row count`);
- the anchor's row (the first row of the anchor line's group plus `anchor_visual_row_offset`) is not hidden.

These are checks on the final store. A splice does not have to be aligned to a group boundary; the BEAM aligns its splices, and a frontend judges only the store that results. A fold opening or closing never changes the row-store mode.

A2 splices and A9 layers use store indices, while sparse gutter overrides use source lines. The viewport's logical top selects the first row of the line's group, and `anchor_visual_row_offset` advances within that full group, in store rows.

Every local presentation quantity in a resident store counts visible rows, never source lines and never hidden rows. The two differ as soon as a row stands for several lines or for none, or a fold hides rows. A frontend converts the committed anchor to a store index through its store and then to a visible rank, keeps a pending local offset relative to that rank across commits, and reports a pointer's line as the line of the store row at the resulting visible rank. Like Neovim, Zed and VS Code, a local scroll may bring the last visible row to the top, with wrap on or off, so its bound is `max(visible_rows - 1, 0)`; under the wrapped flag that is `max(total_visual_rows - 1, 0)`, because a wrapped store hides no rows. Elastic presentation must not add pending row motion beyond that bound. The BEAM stops a scroll at the same row, so its echo never moves the view.

## Resident Semantics (0xA9)

`gui_resident_semantics` publishes renderer-owned semantics beside a resident row store. It uses a u32 length envelope. All row coordinates are absolute u32 store indices in the retained store (see [Resident source lines](#resident-source-lines)); a semantic that lands on a hidden row is not drawn. Clients clip and rebase the committed model for the locally displayed slice; they do not recompute indentation, diagnostics, annotations, selection, or cursor policy.

Resident `gui_window_content` commands omit the viewport selection, search, diagnostics, document highlight, annotation, and cursorline sections, and resident frame metadata omits standalone `gui_indent_guides`. Their legacy cursor and accessibility cursor fields are absent or hidden; the client projects cursor and selection accessibility from the committed resident semantics and local text slice. Search and document highlight colors remain part of each retained row's composed spans. Windowed frames keep the viewport sections and metadata.

Search span coverage uses the source-owned current search-index generation for GUI Find and line-local matching for classic Vim search. Initial residence, changed resident rows, and query-generation replacement therefore compose the correct search spans before any viewport acknowledgement. Document highlights were already retained correctly because their ranges are part of the source decoration snapshot used for resident composition.

```
opcode:u8 = 0xA9
payload_len:u32
version:u8 = 1
mode:u8                         # 0 keyframe, 1 delta
window_id:u16
content_epoch:u32
base_semantic_revision:u32      # 0 for keyframe
result_semantic_revision:u32
target_row_revision:u32          # positive current/final resident text revision
row_count:u32                   # maximum 65,536
first_row_id:u64                # 0 only when row_count is zero
last_row_id:u64                 # 0 only when row_count is zero
flags:u8
cursor_row:u32
cursor_col:u16
optional cursorline
optional selection
guide configuration
row-rank splices
guide range replacements
optional diagnostic replacement
optional annotation replacement
```

Flags are `0x01` cursor eligible, `0x02` cursorline present, `0x04` selection present, `0x08` diagnostics full replace, `0x10` annotations full replace, `0x20` annotation range replacements, and `0x40` diagnostic range replacements. Each layer's full and range replacement flags are mutually exclusive.

Cursorline is `row:u32, bg:u24`. Selection is `type:u8` (`1` character, `2` line), `start_row:u32, start_col:u16, end_row:u32, end_col:u16`. Cursor visibility is a query over the committed model: the cursor must be eligible and its absolute rank must fall inside the displayed local slice. Cursorline follows the same target rank, which prevents a committed viewport clip from creating a ghost line during local scrolling.

Guide configuration is `tab_width:u8, active_guide_col:u16, guide_col_count:u16, guide_cols:u16[]`. It is followed by `row_splice_count:u16` entries of `start_row:u32, delete_count:u32, insert_count:u32`. Splices use immutable-base coordinates, are strictly ordered, do not overlap, and must produce exactly `row_count`. Clients apply them to retained guide, diagnostic, and annotation ranks before replacements. A diagnostic whose start rank is deleted is removed. A diagnostic that starts before a splice keeps its start; its end rank shifts with an insertion or suffix deletion and maps to the nearest inserted rank when its old end is deleted. A transformed diagnostic with an endpoint outside the final resident extent is removed.

Guide replacements are `count:u16`, then `start_row:u32, end_row:u32, run_count:u32` and runs of `start_row:u32, end_row:u32, level:u16`. Ranges and runs are half-open. Runs must be ordered, non-overlapping, contained by their replacement, and completely cover the replacement. A keyframe has one replacement covering `[0, row_count)`. Compressed runs let a blank range inherit the next nonblank level without visiting or transmitting each blank row on an edit.

When flag `0x08` is set, diagnostics replace as `count:u32` followed by `start_row:u32, start_col:u16, end_row:u32, end_col:u16, severity:u8`. With flag `0x40`, the payload begins with `replace_count:u16`; each half-open start-rank replacement carries `start_row:u32, end_row:u32, diagnostic_count:u32` and its diagnostics. Producer revision changes use a full replacement. In-place edits use sparse replacements for diagnostic start groups whose start or end touches an edited row, including multiline diagnostics that start before the edit. Structural row splices shift retained diagnostics without traversing or retransmitting an unchanged suffix. Stale diagnostics outside the current resident extent are omitted.

When flag `0x10` is set, annotations replace as `count:u32` followed by `row:u32, kind:u8, fg:u24, bg:u24, text:string16`. With flag `0x20`, the payload begins with `replace_count:u16`; each half-open replacement carries `start_row:u32, end_row:u32, annotation_count:u32` and its annotations. Structural row splices shift retained annotation ranks, then bounded replacements reconcile the edited ranges.

The command is part of the existing frame transaction. The frontend stages text and semantics, validates the complete candidate, and publishes both in one commit. `base_semantic_revision` is zero for a keyframe, while `target_row_revision` names the positive revision of the staged or retained resident text store and can be greater than one during recovery. The frontend rejects the entire candidate and requests a keyframe for an unsupported version or mode, missing resident window, epoch or base revision mismatch, invalid row revision transition, row count or boundary row ID mismatch, malformed or overlapping splices, overflow, out-of-range sparse entry, or invalid guide coverage. Rejection preserves both previously committed stores. A semantic-only delta retains text row objects and hashes.

## Behavioral Contract

A GUI frontend must satisfy these requirements:

1. **Send `ready` with `frontend_type = 0x01`** (native_gui) in the capabilities payload. This tells the BEAM to send GUI chrome opcodes.

2. **Render GUI chrome natively.** Use native UI frameworks such as SwiftUI or GTK4 for file trees, status bars, which-key, completion, pickers, agent chat, structured lists, and popover cards.

3. **Send `gui_action` events for user interactions with chrome.** When a user clicks a tab, selects a completion item, or toggles a panel, encode the action and send it to the BEAM on stdout.

4. **Follow the [forward-compatible opcode rules](#forward-compatible-opcodes-0x90).** An unknown BEAM-to-frontend opcode below `0x90` stops decoding the packet. Only an unknown opcode at `0x90` or above with the standard 16-bit length-prefixed envelope can be skipped. Frame transaction validation still applies.

5. **Use the committed theme to render chrome.** Stage `gui_theme` as part of the frame so the chrome appears with its colors when that frame is published.

## Sequencing

Stage semantic editor content and native chrome, including `gui_which_key_panel` (`0xB8`), together between `begin_frame` and `commit_frame`. Publish the complete frame only on a valid, matching `commit_frame`. See [Render Frame Lifecycle](PROTOCOL.md#render-frame-lifecycle) and [Frame Transactions](PROTOCOL.md#frame-transactions).

## Implementation References

### Schema and generation

| Component | File | Language |
|-----------|------|----------|
| Opcode schema | `docs/protocol_schema.toml` | TOML |
| Opcode generator | `mix/protocol_generator.ex` and `mix/tasks/protocol.gen.ex` | Elixir |
| Generated Elixir opcodes | `generated/elixir/opcodes.ex` | Elixir |
| Generated Swift opcodes | `macos/Packages/MingaProtocol/Sources/MingaProtocol/ProtocolOpcodes.generated.swift` | Swift |
| Generated Rust opcodes | `rust/minga-wire/src/generated/mod.rs` | Rust |

`docs/protocol_schema.toml` is the source of truth. After editing it, run `mix codegen` and commit the refreshed Elixir and Rust files. Swift protocol build inputs remain ignored. A fresh checkout can run `(cd rust && cargo test --locked --workspace)` without code generation. Review the schema, generator, tests, and consumer code instead of editing generated files by hand.

### BEAM GUI protocol implementation

| Component | File | Language |
|-----------|------|----------|
| Encoder | `lib/minga_editor/frontend/protocol/gui.ex` | Elixir |
| Theme slot mapping | `lib/minga_editor/ui/theme/slots.ex` | Elixir |
| Encoder tests | `test/minga/frontend/adapter/gui/` | Elixir |
| Golden fixtures | `test/fixtures/protocol_golden/` | JSON |

### macOS GUI

| Component | File | Language |
|-----------|------|----------|
| Decoder, frame commit and outbound encoder (the only protocol path) | `rust/minga-macos-core`, over `minga-wire`, `minga-model` and `minga-frontend-core` | Rust |
| Swift wrapper for the core | `macos/Packages/MingaRustCore/` | Swift |
| Committed-state golden tests | `rust/minga-macos-core/src/committed_golden_tests.rs` | Rust |
| Transport writer | `macos/Sources/Protocol/ProtocolWriter.swift` | Swift |
| Generated opcode constants and enums | `macos/Packages/MingaProtocol/Sources/MingaProtocol/ProtocolOpcodes.generated.swift`, `ProtocolEnums.generated.swift` | Swift |
| Non-opcode constants | `macos/Packages/MingaProtocol/Sources/MingaProtocol/ProtocolConstants.swift` | Swift |

### Linux GUI

The GTK4 editor (`rust/minga-gtk`) decodes the protocol with `minga-wire` (`rust/minga-wire`) and manages frame transactions and resident state with `minga-model` (`rust/minga-model`), using GTK4 widgets and Pango/Cairo drawing. The terminal frontend (`go/tui`) uses the Go decoder in `go/internal/port`, the frame transaction and resident rows in `go/internal/frame`, `go/internal/review`, `go/internal/tasks`, `go/internal/transcript`, and `go/internal/drawerfollow`, and renders with Bubble Tea and Lip Gloss. GTK publishes frame acknowledgements when a complete snapshot is installed and activates text presentation IDs when the corresponding rows are drawn and available for pointer input.
