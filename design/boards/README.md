# Design boards

These are the accepted design boards for the Spine ([ADR-0006](../../docs/adr/0006-the-spine.md)): the target picture of every designed screen on macOS and in the terminal UI, plus the few screens that differ on Linux. They are the acceptance target for a migration change, for people and for agents. When a pull request changes a surface, the reviewer compares the rendered frame with the board that [`scenarios.toml`](../../docs/design/scenarios.toml) names for that scenario.

Each board is one self-contained HTML file. Open it in any browser; it needs no server, no script and no network except Google Fonts for one display face. Boards are drawn at real editor metrics (13 px text on 18 px lines on macOS, the cell grid in the TUI), so a screenshot of a board is a fair comparison with a screenshot of the app. Render any board to a gitignored PNG on demand under `_build/boards/` with `python3 design/tools/storyboard/review.py board <board>`.

## Which board is which

| Files | What they show |
|---|---|
| `V41*` | The core of the design: editing, which-key, the tasks drawer, review, talk and find file, the terminal, the subagent peek, and the TUI version of each. `V41Keys` is the key map at a glance. |
| `V3Diagnostics`, `V3NeedsYou` | Diagnostics in the code and the native notification. They come from an earlier round and still match the rules in [`marks.md`](../../docs/design/marks.md). |
| `Batch1_*` to `Batch12_*` | The storyboard batches: every screen the inventory found missing, named after its scenario id (`Batch4_git_blame` is `git.blame`). `Batch7_*` holds the act menu and hover. `Batch8_*` completes the two scenarios whose boards covered one frontend only. `Batch9_*` is the question card Minga shows when it asks you something (`minga.question`), on macOS and in the TUI. `Batch10_*` covers remote hosts and task attribution, `Batch11_*` covers the code diagnostics list, and `Batch12_*` covers extensions that install in the background: the modeline chip, the list with live stages and the failed-install card. |
| `Startup_Recovery` | macOS before the first frame: a failed launch, narrow and safe-mode windows, and the editable report. |
| `Mouse_*` | The seven mouse patterns as stills. `Mouse_Video_*` are CSS animations of the same patterns playing. |
| `ActMenu_DirectionA`, `ActMenu_Compare` | The chosen act menu design and the comparison that chose it. |
| `Fold_Capsule` | A closed fold on macOS and in the terminal: the capsule, the closer, a decoration fold's count, the gutter mark, the open and close motion, and a Tuning table that names the file and symbol owning every value. |
| `Composer_Image` | Images attached to an agent message: the numbered marker as a macOS capsule and as terminal text, its editing states, refusals, the macOS drag states, and the direction for thumbnails and the preview popover. Planned work, epic #5295. |
| `Composer_Image_Preview` | macOS composer image thumbnails, hover preview popover, keyboard `K` preview popover, and `SPC a x l` draft attachments list (#5298). |
| `Composer_Image_Sent` | macOS sent transcript messages and queued messages with inline image capsules, preview popover, and restored missing-copy fallback (#5299). |
| `Composer_Image_Gtk` | Linux GTK4 conversation drag-and-drop (file lists and raw image data), thumbnail capsules, `GtkPopover` preview, decode fallback, and sent transcript capsules (#5300). |
| `MCP_Control` | The modeline while a tool connected over MCP can run commands (`:mcp_commands`), on macOS and in the TUI, at full width and narrow. |
| `LSP_Modeline` | The modeline as a language server starts, runs and stops, on macOS and in the TUI. |
| `Output_Drawer` | The same output list with recent Messages, an error with its stack trace, an empty Warnings preset and the filters after one changes, on macOS and in the TUI. |
| `Chrome_Type` | Acceptance board for the 32 pt modeline (`#5430`) and Messages / Diagnostics drawer chrome (`#5529`, `#5538`). |
| `Chrome_Chat` | Acceptance board for the agent pane (`#5432`, `#5547`) with comfortable type, icons, turn cards, and composer proportions. |
| `Chrome_Chat_States` | Acceptance board for the model pill (`#5433`), thinking steps, tool calls, and `*minga-queue*` outbox strips (`#5570`). |
| `Chrome_Chat_Complete` | Acceptance board for slash command, model, thinking level, and file mention completion above the composer (`#5434`). |
| `Chrome_Skills` | A proposal, not yet an acceptance target: the skills page and `/skill:` completion. |
| `Chrome_Home` | Static acceptance board for `*home*` (`#6092`, `#5996`): Outside Home, Project Home, plain folder Home, narrow `480 pt` stack, `840 pt` pane-width wrap, and exact Frappé, Latte, and AstroDark theme checks. |
| `Chrome_Home_Dialog` | Static acceptance board for the window-level `New project` modal dialog (`start.new_project`, `MingaEditor.State.ModalOverlay`). |
| `Chrome_Onboarding_Core` | Static acceptance board for the 2-step Slice 1 `Servus.` onboarding shell (`start.onboarding.keys`, `start.onboarding.appearance`). |
| `Chrome_Onboarding_Full` | Static acceptance board for the full 5-step `Servus.` onboarding shell (`start.onboarding.ai`, `start.onboarding.integrations`, `start.onboarding.extras`). |
| `Chrome_Guided_Review` | Static acceptance board for the zero-protocol Guided Review Tour and composer Changes popover (`#6697`, `#6696`, `#6695`): active tour stop, anchored popover, `] F` picker across 24 files, saved-overlap preview guard and stale Reload notice, settled `Passt.` state, narrow `480 pt`, and Frappé, AstroDark, and Latte theme checks. |
| `Chrome_Header_And_Modeline` | Static acceptance board for the three-band scope split (`#6804`, `#6805`): window-scoped header bar (`minga ⌄`, `Radius.md` Project and Agents control, `[server] N` Connected Nodes popover, quiet pane toggles), persistent `32 pt` Jump Bar across single-pane and multi-agent split layouts, calm busy modeline with icon-only semantic tinting and grouped `N notices`, narrow collapse ladder (`1100 pt`, `420 pt`, `160 pt`), and Frappé, AstroDark, and Latte theme checks. |
| `Linux_*` | The four places Linux differs from macOS: the window frame on GNOME, KDE and a tiling window manager, focus lost, the background needs-you notice, and where each ⌘ key goes. Every other surface on Linux follows its macOS board; see [`linux.md`](../../docs/design/linux.md). |
| `Theme_frappe_*`, `Theme_latte_*` | Four core boards in Catppuccin Frappé (the default) and Latte, to show every colour is a theme role. |
| `StoryboardInventory`, `StoryboardFlow` | The scenario inventory as a grid, and the design-time flow map. Both are generated from `scenarios.toml`. |

Most boards are in Frappé, the default theme. The `V41*` boards keep the darker palette they were drawn in; their Frappé versions are the `Theme_frappe_*` boards.

## Changing a board

Do not edit a generated board by hand. Change its generator in [`design/tools/`](../tools/README.md) and run:

```bash
sh design/tools/rebuild_boards.sh
```

The script regenerates generated boards, themes them, and writes the standalone copies here. The hand-made boards (`V41Review`, `V41Open`, `V41Talk`, `V41Terminal`, `V3Diagnostics`, `V3NeedsYou`, `Fold_Capsule`, `Output_Drawer`, `MCP_Control`, `LSP_Modeline`, `Composer_Image`, `Composer_Image_Preview`, `Composer_Image_Sent`, `Composer_Image_Gtk`, `Chrome_Type`, `Chrome_Chat`, `Chrome_Chat_States`, `Chrome_Chat_Complete`, `Chrome_Skills`, `Chrome_Home`, `Chrome_Home_Dialog`, `Chrome_Onboarding_Core`, `Chrome_Onboarding_Full`, `Chrome_Sessions_Sidebar`, `Chrome_Guided_Review`, `Chrome_Header_And_Modeline`) have no generator; edit those files directly.

When a board changes a rule, change the rule in [`docs/design/`](../../docs/design/README.md) in the same pull request. `python3 design/tools/storyboard/check.py` fails when a scenario names a board that is not in this folder, and when a designed scenario has no board for a frontend it lists.

Boards show which parts a surface has, their order and their words. Compare their structure with the frames from [a local Storyboard run](../../docs/design/storyboard.md#run-storyboard-on-a-mac). The audit measures the rendered frames against [`docs/design/anatomy.md`](../../docs/design/anatomy.md).
