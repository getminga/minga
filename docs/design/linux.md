# Linux

This page holds the few rules where the GTK4 frontend on Linux differs from macOS. Everything not named here follows the macOS board and the rule for that surface: the GTK window draws the same semantic UI model, so its structure, order and words match the macOS boards. Where this page and a macOS board disagree, this page wins on Linux.

The Linux boards are `Linux_WindowFrame`, `Linux_FocusLost`, `Linux_NeedsYou`, `Linux_Keys`, and `Composer_Image_Gtk` in [`design/boards/`](https://github.com/getminga/minga/blob/main/design/boards/README.md).

## Keys

Linux uses the terminal's keys. There is no ⌘ on Linux, so a macOS ⌘ alias has no Linux chord of its own; the action uses the binding the alias points at. This follows from [key grammar rule 5](keys.md#the-key-grammar), which makes every ⌘ key an alias of a binding that needs no modifier, and from [ADR-0007](../adr/0007-cua-is-a-key-profile.md), which already gives every CUA and Diff Review ⌘ chord its ⌃ twin. Someone on Linux types the same keys in the GTK window as in the TUI. `Linux_Keys` lists each alias and where it goes.

- **Default profile.** `⌘K` is `:`, `⌘S` is `⌃S` or `SPC f s`, `⌘Z` is `u`, `⌘W` is `SPC w d` or `:q`, `⌘Q` is `SPC q q`, `⌘.` is `SPC a s`, `⌘1` to `⌘4` are `SPC 1` to `SPC 4`, `⌘[` and `⌘]` are `⌃O` and `⌃I`, and `⌘↩` is `↩` (Normal mode in the composer, Submit on a question card). `⌥↩` stays `⌥↩`.
- **CUA profile and Diff Review.** The ⌃ forms in ADR-0007: `⌃C`, `⌃X`, `⌃V`, `⌃Z`, `⌃Y`, `⌃A`, `⌃P` (Find a file), `⌃⇧P` (Command palette), `⌃N` (New buffer), `⌃⇧N` (New project), `⌃B` (Toggle File Tree), `⌃⇧R` (Review Minga's edits), `⌥.` (Stop an active agent turn from the agent pane or editor, avoiding `⌃.` Act Menu and `⌃C` copy), and in the review `⌃↩`, `⌃⌫`, `⌃⇧↩`, `⌃⇧⌫`. All six desktop workspace chords work across `Editor`, `Agent`, `FileTree`, and `GitStatus`, and `⌥.` stops an active turn even when `space_leader` is `:off`. `⌃O` stays unbound on Linux because the GTK4 frontend does not support native OS file dialogs.
- **The clipboard, in every profile and mode.** `⌃⇧C` copies and `⌃⇧V` pastes, as in every Linux terminal. The frontend handles them before the keymap, so they are not bindings and they never shadow one. Selecting text sets the primary selection, and middle-click pastes it.
- **Super.** The desktop owns Super. The GTK frontend still reports it as ⌘, so a macOS alias works where the desktop passes Super through, but no Linux key, board or hint depends on it.
- **Never on Linux:** a ⌃⇧ chord on punctuation (its keysym changes with the layout: ⌃⇧. arrives as ⌃> on a US keyboard and as ⌃: on a German one), `⌃⇧Z` (redo in every other Linux app, so Minga gives it no meaning), and `⌃⇧U`, `⌃⇧E` and `⌃Space`, which input methods use.
- **No hold-to-reveal.** macOS shows shortcuts on controls while you hold ⌘ ([principle 10](principles.md#10-the-keyboard-is-how-you-discover)). Linux has no equivalent: Vim users hold Ctrl all the time and the desktop owns Super. Which-key and the transient surfaces already show every key.

**Remappers.** Omarchy, Toshy and Kinto turn Super+C and Super+V into ⌃C and ⌃V, which in Vim Normal mode are not copy and paste. Each of them sends ⌃⇧C and ⌃⇧V to the windows on its terminal list instead, so the install notes give the window class to add there: `dev.mingacode.Minga`.

## The window frame

The desktop decides the frame; Minga adapts its window-scoped header bar and modeline automatically via `has_header_bar`. `Linux_WindowFrame` shows the three cases.

- **GNOME and other client-side desktops (`Frame::HeaderBar`, `has_header_bar = true`):** a `38 px` GTK header bar with clickable `minga ⌄` (`pack_start`, toggling root Which-Key), the centered `Radius.md` (`6 px`) `24 px` Project and Agents segmented control (`title_widget`), and the Connected Nodes `[server] N` popover trigger plus three quiet monochrome `24×24 px` pane toggles (`SPC o p`, `SPC ~`, `SPC a v`) in `pack_end`. A `1 px × 14 px` vertical divider (`border` at 25%) with `8 px` padding on each side separates the toggles from the native window close button GNOME shows by default. All interactive header-bar buttons use `focus_on_click(false)` and `can_focus(false)` so editor and IME focus are never stolen, draw icons as 16×16 Cairo vectors (never desktop icon-theme symbolic names), and gate fade or orbit animations on `reduce_motion()` (`gtk-enable-animations`). Project, Agents, and Connected Nodes are omitted from the modeline while displayed in the header bar; when a `Frame::HeaderBar` window narrows below `240 px` and hides the centered control, the protected compact `needs_you` chip (`◉ N`, clicking opens Sessions `SPC a l`) surfaces automatically in the modeline's protected prefix. `popover.nodes` and `popover.mcp` anchor to their displayed controls via the shared `chrome_anchor` contract ([surfaces.md](surfaces.md#title-bar)).
- **KDE Plasma (`Frame::Desktop`, `has_header_bar = false`):** no header bar. KWin draws the frame in the user's decoration theme, with the title text (`set_title` `0x16`) and Minga's app icon from the `.desktop` file. The wordmark does not appear: KWin's frame holds no app content, and KDE's default frame wins over it. Every file, conversation, and terminal pane still shows its persistent `32 px` Jump Bar, and the modeline automatically carries Project, Agents, and Connected Nodes (when `N > 0` or degraded).
- **Tiling window managers (`Frame::Desktop`, `has_header_bar = false`)** (Hyprland, Sway, i3 and the like): no frame. The window manager draws the border and the gaps. The persistent `32 px` Jump Bar meets the compositor border directly, and the modeline automatically carries Project, Agents, and Connected Nodes (when `N > 0` or degraded).
- A setting turns the header bar off on any desktop (`has_header_bar = false`). Where Minga draws the header bar, off means the window has no frame at all, because GTK's only other title bar is its own default header bar; the window then moves and resizes only with the desktop's Super-drag shortcuts, since GTK's resize edges go with the frame, and closes with `:q` or `SPC q q`. Where the desktop already draws the frame, the setting changes nothing.

**How Minga tells the cases apart.** Minga asks the desktop which frame it wants instead of reading `XDG_CURRENT_DESKTOP`. On Wayland, KWin and Sway advertise the KDE server-decoration global, `org_kde_kwin_server_decoration_manager`, and Mutter does not. GTK4 uses that global, not `xdg-decoration`, to ask for a frame drawn by the compositor, and it asks only for a window that has no title bar widget of its own. So the GTK window checks `gdk_wayland_display_query_registry` for that global. When it is there, Minga sets no title bar and the desktop draws the frame; when it is missing, Minga sets its header bar with `gtk_window_set_titlebar`. On X11 the window manager always draws the frame, so Minga sets no title bar there. A tiling compositor that offers only `xdg-decoration` would get a header bar under this rule; none was found, and one that turns up is added by name to the no-title-bar case. KWin finds the app icon through the desktop entry named after the app ID, `dev.mingacode.Minga.desktop` (seen on X11; the Wayland run had no entry installed). These calls exist from GTK 4.0, and the behavior was checked on GTK 4.22 and 4.24 with GNOME Shell 51, KWin 6.8 on Wayland, KWin 6.6 on X11 and Sway 1.12; Hyprland and i3 were not run (#5397).

## No menu bar

Linux has no OS menu bar. On `Frame::HeaderBar` (GNOME), clicking `minga ⌄` opens the top-level which-key, alongside the mode pill. On `Frame::Desktop` (KDE Plasma, X11, and tiling window managers), the mode pill remains the mouse path to every command, as in the TUI ([mouse pattern 1](surfaces.md#mouse)): clicking it opens the top-level which-key, and every row in it is clickable. `:` runs a command by name. Right-click opens the act menu, as on every frontend; there is no stock context menu. Quitting by mouse is the window's close button, or the `q Quit` row in which-key.

Because nothing in the desktop frame lists the commands, `minga ⌄`, the header-bar controls, the mode pill, which-key, the act menu, and the modeline segments are accessible widgets with labels, descriptions, and pressed/expanded states, so Orca reaches every command the way VoiceOver reaches the macOS menu bar. A window-level Orca announcer owns `needs_you` `0 -> >0` speech independent of whether `needs_you` sits in the header bar or the modeline.

## Settings

Run `:settings` or press `SPC f p` to open `config.exs` in the editor. To reopen guided setup, run `:setup` or press `SPC h s`. Linux does not open a separate Settings window.

## Messages and Warnings

`SPC b m` opens Messages and `SPC b W` opens Warnings in a drawer below the editor. The shortcut for each filter appears beside its label. Click the filter or press its key with the drawer focused. Press `q` or click Close to return to the editor or drawer you were using.

## Focus lost

The same rule as macOS (`Batch8_windows_focus_lost`): the cursor turns hollow and the chrome rests, and nothing moves or closes. The unfocused look of the frame belongs to whoever draws it: GTK's backdrop state for the header bar, KWin on KDE, the window manager when tiled. Minga never draws its own focus border. See `Linux_FocusLost`.

## In-app popups

In-app notifications appear at the lower right, above the modeline or an open bottom drawer. The newest three show their details and actions. Click ✕ to dismiss just that card without moving focus, or press Esc in Normal mode to dismiss the newest error. The card leaves as soon as the editor confirms dismissal, so it does not cover the next card. The error stays in Messages, and dismissing the card does not clear an ongoing problem.

While a floating popup still uses a placeholder, click ✕ to close it. Press Esc to close hover, signature help, or completion.

## Minga needs you, in the background

The [macOS rule](surfaces.md#notifications-and-background) holds: only needs-you escalates, nothing steals focus, and the notification says "Minga needs you" and "A task is waiting for your answer." with no project, task, tool or path. `Linux_NeedsYou` shows it.

- The notification goes through the desktop's notification service and has no buttons. Approve and Deny are only inside Minga, so notification daemons that hide buttons (mako, dunst and others) lose nothing.
- Clicking the notification asks the desktop to raise Minga and opens Tasks, as on macOS. Whether the window comes forward is the desktop's decision.
- Linux has no Dock badge or bounce, so the window title stands in for them: while a task needs you, the title leads with "Minga needs you · ", and it goes back when nothing does. Window lists, task managers and tiling bars all show the title.
- Answering withdraws the notification. Task completion posts nothing.

## Extensions installing on the first launch

Today the GTK window does not open until a new extension finishes installing, because the install runs before the frontend starts. With background installs the window opens at once, exactly as on macOS, and Linux shows the same chip, list rows and failed-install card from `Batch12_edit_extensions_installing`, `Batch12_settings_extensions_installing` and `Batch12_errors_extension_install_failed` ([surfaces.md](surfaces.md#extensions)). There is no Linux board, because nothing about them differs from macOS except the following.

- **The icon.** The chip's extension icon is the GTK symbolic icon `package-x-generic-symbolic` in the muted chrome colour, where macOS uses an SF Symbol. The words, order and click are the same.
- **The hover.** The chip's explanation is a GTK tooltip, with the same text and key as the macOS hover.
- **No startup screen.** macOS keeps its startup screen for the case where every extension is already installed and loads before the first frame. The GTK frontend has no startup screen; that case simply opens when the load finishes, as it does today.
- **No desktop notification.** A failed install is an error card inside the window and never posts a notification, as on macOS: only needs-you escalates.

## Composer image attachments

The GTK4 app follows `Composer_Image`, `Composer_Image_Preview`, and `Composer_Image_Sent`, with the GTK-specific details shown on `Composer_Image_Gtk`:

- **Drag and drop (`GtkDropTargetAsync`).** The conversation overlay accepts both local file lists (`gdk::FileList` / `text/uri-list` -> `drop_files`) and raw image data with no backing file (`image/png`, `image/webp`, `image/gif`, `image/jpeg`, or `gdk::Texture` -> `drop_image_data` `0xB1`, capped at 5 MB). Only the conversation split outlines using GTK's `:drop(active)` state and theme colour tokens (`@minga_focus` and `@minga_failure`); editor panes beside or behind it keep their own file-open drop target (`drop_files` target `0`).
- **Thumbnails and decode fallback.** Assets arrive over `asset_put` (`0xBF`) and decode off the main thread with `gdk-pixbuf` (applying EXIF orientation and taking frame 0 for animated GIFs). If the system lacks a loader for a format (for example WebP) or decoding fails, the capsule keeps the GTK symbolic icon `image-x-generic-symbolic` in the same 2-cell slot without shifting width or blocking sending.
- **Preview popover and Open image.** Resting the pointer on a capsule for 400 ms, or pressing `K` in composer Normal mode, opens a `GtkPopover` with a `GtkPicture` (fitted within 320 × 240 pt, never upscaled) clear of the cursor line. When opened with `K`, `Return` opens the stored copy through `xdg-open`, `x` removes the marker, and `Esc` dismisses back to the composer. Newly attached capsules fade in over 160 ms and refusal flashes animate once unless `gtk-enable-animations` is false, in which case both appear without animation.
- **Orca accessibility.** Each inline object capsule exposes its spoken description (including pixel dimensions once decoded) as an accessible widget, and `gui_drop_result` announcements speak through GTK accessibility announcements.
