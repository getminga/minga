# Key reference

This page is for anyone using Minga who wants to know what a key does. It lists the keys in the build you can install today, grouped by where you are when you press them: in a file, in the agent view, in a list or picker, in a prompt or the composer, and in the terminal client. By the end you can find any command from the keyboard and know which keys answer in each place.

You do not have to memorise any of it. Press `SPC` and pause to see what comes next: a menu lists every key you can press from there, and it keeps narrowing as you type. `SPC h k` followed by any key tells you what that key does where you are, and `SPC h b` lists every binding.

## How to read this page

Keys are written the way Minga shows them. `SPC f f` means press Space, then `f`, then `f`, one after the other. `gg` and `]c` are also sequences. Modifiers use the Mac symbols: `⌃` is Control, `⌥` is Option (Alt), `⇧` is Shift and `⌘` is Command, so `⌃D` means hold Control and press `d`. `↩` is Enter and `esc` is Escape.

The tables describe the default Vim keys. Where the desktop shortcut profile (`set :editing_model, :cua` in your [configuration](CONFIGURATION.md)) uses different keys, the section says so.

**This page is what ships today.** The [design keymap](design/keys.md) lists where keys are going for v0.1.0, including keys that do not work yet. When the two differ, this page describes your build. The same pull request that ships a key updates this reference, so a key appears here only once it works.

To change a key, see [Keybindings](CONFIGURATION.md#keybindings). To learn why the same key can mean different things in different places, see [Keymap Scopes](KEYMAP-SCOPES.md).

## In a file

You are here when the cursor is in a file's text. Printable keys keep their Vim meaning: motions, operators, text objects, registers, marks and macros work as they do in Vim, so this section lists only what Minga adds on top.

### Leader keys

Press `SPC` in Normal mode. These sequences also work from the agent view, the file tree and the Git status list, whenever you are not typing text.

| Keys | Action |
|------|--------|
| `SPC SPC` | Find a file in the project |
| `SPC ,` | Switch file: pinned, changed and recent files, then the project |
| `SPC /` | Search the project |
| `SPC :` | Run a command by name |
| `SPC ;` | Evaluate an Elixir expression |
| `SPC 1` to `SPC 4` | Open pinned file 1 to 4 (⌘1 to ⌘4 on macOS) |

**Files (`SPC f`)**

| Keys | Action |
|------|--------|
| `SPC f f` | Find a file |
| `SPC f F` | Find a file and open it in the other window |
| `SPC f o` | Open a file on a remote machine |
| `SPC f s` | Save the file |
| `SPC f p` | Open your config file |

**Buffers (`SPC b`)**

| Keys | Action |
|------|--------|
| `SPC b b` | Switch buffer |
| `SPC b B` | Switch buffer, including hidden ones and open conversations |
| `SPC b n` | Next buffer or open conversation |
| `SPC b p` | Previous buffer or open conversation |
| `SPC b N` | New buffer |
| `SPC b d` | Close the buffer |
| `SPC b X` | Close the buffer and drop unsaved changes |
| `SPC b D` | Close the other buffers |
| `SPC b K` | Close all buffers |
| `SPC b m` | Open and focus Messages below the editor. While an error card shows, open the drawer on that error and close the card. |
| `Esc` in Normal mode | Dismiss the newest error card without clearing the problem. In the desktop apps, click ✕ to dismiss a specific card. |
| `SPC b W` | Open the same drawer with only warnings and errors. Use `q` or the drawer's Close button to return to where you were. |
| `SPC b l` | Set the buffer's language |

Help pages open below the current pane. Press `q`, `Esc`, or `SPC b d` in Help to return to the pane you opened it from.

**Windows (`SPC w`)**

| Keys | Action |
|------|--------|
| `SPC w h` | Move to the window on the left |
| `SPC w j` | Move to the window below |
| `SPC w k` | Move to the window above |
| `SPC w l` | Move to the window on the right |
| `SPC w v` | Split side by side |
| `SPC w s` | Split top and bottom |
| `SPC w d` | Close the window |

**Search (`SPC s`)**

| Keys | Action |
|------|--------|
| `SPC s p` | Search the project |
| `SPC s s` | Search in this buffer |
| `SPC s r` | Search and replace |
| `SPC s t` | Search TODO comments |
| `SPC s i` | Symbols in this file |
| `SPC s w` | Symbols in the workspace |
| `SPC s j` | Jump list |
| `SPC s u` | Edit timeline |

**Code (`SPC c`)**

| Keys | Action |
|------|--------|
| `SPC c a` | Code actions |
| `SPC c d` | Go to definition |
| `SPC c D` | Find references |
| `SPC c i` | Go to implementation |
| `SPC c t` | Go to type definition |
| `SPC c k` | Hover documentation |
| `SPC c r` | Rename the symbol |
| `SPC c f` | Format the buffer |
| `SPC c x` | Open the current file's Diagnostics drawer |
| `SPC c h` | Call hierarchy, incoming |
| `SPC c H` | Call hierarchy, outgoing |
| `SPC c v` | Expand the selection to the enclosing syntax node |
| `SPC c V` | Shrink the selection |
| `SPC c l i` | Language server info |
| `SPC c l r` | Restart the language server |
| `SPC c l s` | Stop the language server |
| `SPC c l S` | Start the language server |
| `SPC c l I` | Manage language tools |

**Project (`SPC p`)**

| Keys | Action |
|------|--------|
| `SPC p f` | Find a file in the project |
| `SPC p p` | Switch project |
| `SPC p r` | Recent files in the project |
| `SPC p .` | Browse the project |
| `SPC p a` | Add a known project |
| `SPC p n` | New project |
| `SPC p d` | Remove a known project |
| `SPC p i` | Rebuild the project file cache |
| `SPC p t` | Inspect or change project trust |
| `SPC p T` | Run the project's tests |
| `SPC p h` | The project home, `*home*` |

[Projects](PROJECTS.md) explains how Minga finds the project these keys act on.

**Open (`SPC o`)**

| Keys | Action |
|------|--------|
| `SPC o p` | Show or hide the file tree |
| `SPC o r` | Reveal this file in the file tree |
| `SPC o b` | Open the BEAM observatory |
| `SPC o s` | Find and open a sidebar, or close the active sidebar |

Press `SPC o s` or click the mode pill and choose **Open → Sidebars**. Type a sidebar name, then press Enter or click its row. Hidden sidebars from enabled extensions appear in the list. Select the active sidebar again to close it.

When an extension sidebar or panel has keyboard focus, Which-key shows its declared keys, and `SPC h k` describes a particular key. A sidebar can bind `q` to Close or `r` to Refresh; these are not global keys. Your scoped bindings take priority. The Close button remains available even if you unbind the keyboard shortcut.

**Agent (`SPC a`)**

| Keys | Action |
|------|--------|
| `SPC a a` / `SPC '` | Open and focus the left [Sessions sidebar](#in-the-sessions-sidebar) |
| `SPC a l` | Open the left [Sessions sidebar](#in-the-sessions-sidebar), or close it when it has the keyboard |
| `SPC a v` | Open the [agent split](#in-the-agent-split) beside your file, or close the focused agent view. With no file in front, such as on the project home, the agent view fills the window, and closing it returns to the home. From a source jump, reopen the same agent and its unsent draft |
| `SPC a h` | Open [Hosts](#in-hosts) to check destinations or connect to a remote host |
| `SPC a i` | Inspect the subagents of the agent's latest `task` call beside it |
| `SPC a n` | New agent: a new, empty agent with the composer focused. It always fills the window; a file behind it shows again when you close it. With no file in front, `SPC a v` does the same |
| `SPC a t` | New background agent: start beside what you are doing, with any Visual selection captured as context |
| `SPC a ]` / `SPC a [` | Next or previous agent, in the order they were opened. With none on screen, either brings back the last one |
| `SPC a s` | Stop the agent's current turn; queued messages stay queued. It works from any buffer: with a file in front it stops the agent shown last (the one the modeline speaks for), or the only one working. With several working and none shown last it stops nothing and says so. On macOS, `⌘.` does the same from a file too; with desktop shortcuts on Linux and in terminals, `⌥.` stops the active turn |
| `SPC a ?` | Ask about the current line or the selection, inline |
| `SPC a e` | Rewrite the selection, inline |
| `SPC a r` | Open the connected agent's [review buffer](#in-the-agent-review) beside the file |
| `SPC a u` | Confirm rejection of the latest Minga agent's changes in this buffer, in every file it edited, open or not. Your edits stay, and each file on disk is restored. With unsaved files it asks "Save N files and reject the changes? (y/n)" first |
| `SPC a d` | Reject the pending Minga change at the cursor or all changes touched by the Visual selection (`⌘⌫` on macOS, `⌃⌫` in terminals and on Linux), and restore the file on disk. With unsaved edits it asks "Save <file> and reject the change? (y/n)" first |
| `SPC a y` | Keep the pending Minga change at the cursor or all changes touched by the Visual selection (`⌘↩` on macOS, `⌃↩` in terminals and on Linux) |
| `.` | Repeat the last successful file Keep or Reject at a new cursor position. A count such as `2SPC a y` applies to distinct changes in file order, and a count on `.` overrides the original count |
| `SPC a W` | Why is this line like this? |
| `SPC a A` | Code autobiography |
| `SPC a x b` | Attach this buffer to your next message |
| `SPC a x f` | Attach a project file |
| `SPC a x d` | Attach this file's diagnostics |
| `SPC a x l` | List the attachments on your draft |

In a file, the crossing in the gutter marks the start of a pending Minga change. Use `]h` or `[h` to move between changes, `ih` for the changed text itself, or `ah` for the surrounding lines. `:'<,'>Minga keep` keeps the changes touched by selected lines; `:%Minga reject` rejects pending changes across the file. A Keep leaves a dim mark until a later commit on the same branch includes that saved change. If a commit includes only part of an insertion, the rest stays marked.

Hover over the pending source to see its available file keys. Inspect the modeline (`SPC h m` with the default Vim leader) for Keep, Reject, Next and Show Diff without moving the caret. Show Diff opens the Act menu on that change; choose Show diff there.

**In a subagent peek**

Each `task` call draws an activity row in the parent conversation. The row names the assignment or batch and shows its state. Click it to inspect the first subagent from that call, or press `Tab` to select a visible row and `↩` to open it. In the peek, click a sibling mark, Brief, Message this subagent, or Close to use the same actions as the keys below. Return sends only while editing the child draft.

| Keys | Action |
|------|--------|
| `]]` / `[[` | Inspect the next or previous subagent the same `task` call started, without opening another pane |
| `za` | Fold or unfold the parent's brief |
| `i` | Write to this subagent. Your message reaches it the way the parent's `task_message` does: within its current request while it works, or as a follow-up once it is done |
| `↩` | Send from the child composer |
| `⌥↩` | Add a line to the child draft |
| `Esc` | Leave the child composer without discarding its draft |
| `q` | Close the peek and return focus to the parent conversation |

**Toggles (`SPC t`)**

| Keys | Action |
|------|--------|
| `SPC t l` | Cycle line number styles |
| `SPC t w` | Word wrap |
| `SPC t i` | Invisible characters |

**Help (`SPC h`) and Quit (`SPC q`)**

| Keys | Action |
|------|--------|
| `SPC h k` | Describe the next key you press |
| `SPC h b` | List every binding |
| `SPC h c` | Describe a command |
| `SPC h f` | Browse supported APIs and general Elixir symbols |
| `SPC h v` | Describe an option |
| `SPC h a` | Search commands, options, and supported operations by task, name, or key |
| `SPC h l` | Show your recent keystrokes |
| `SPC h m` | Inspect the complete modeline, including facts that do not fit and their keys; also works in Visual mode. `Tab` / `Shift-Tab` select an actionable fact; `↩` activates it. Scroll with `j` / `k`, return with `q` or `esc` |
| `SPC h r` | Reload your config |
| `SPC h s` | Open the setup guide (`:setup`), even when `config.exs` already exists |
| `SPC h t` | Pick a theme |
| `SPC h T` | Start the interactive tutorial |
| `SPC h e l` | Open the Extensions bottom drawer (grouped by Installing, Failed, and Installed, with each background install's stage); the modeline's Installing chip opens it too. Filter with `1`/`a` (All), `2`/`i` (Installing), `3`/`f` (Failed), or `Tab` (cycle); use `o` (or `↩`) for output, `r` to retry a failed install, `e` to open your config, and `q` or `esc` to close |
| `SPC h e u` | Update all extensions |
| `SPC h e U` | Update one extension |
| `SPC q q` | Quit Minga |
| `SPC q r` | Restart Minga (starts a fresh BEAM process and restores your session) |
| `SPC q n` | Start fresh: close the files the last session restored and go to the project home |
| `SPC q u` | List unsaved text kept after a crash, to recover or discard it |

In **Apropos**, try `read unsaved text` to find the buffer reader or `make a new command` to find a copyable config example. Each **Supported operations** row shows the public name and where to use it. The context label says **Config**, **Custom command**, or **Extension**. Extension rows tell you when you need to restart Minga. Press Enter or click a row to read its Help page. Both `Minga.API.content/0` and `Minga.API.content/1` open the same page.

Press `SPC h c` to browse registered commands directly. In either picker, a command page shows the origin, effective keys in the pane that opened Help, and whether the command passes the scope and buffer checks. Choosing a command here opens its Help page without running it.

Search for `Quickfix findings` to open `Minga.API.findings/3` and its copyable config command. The command checks the text in the open buffer, including unsaved edits, and names the revision in Quickfix. Return or a row click visits that revision, and `]q` and `[q` step through the same results.

In **Describe function**, browse **Supported configuration** for the functions and macros available to your config and custom commands, and **Supported extensions** for extension APIs. Use **General symbols** to browse the other loaded Elixir modules and functions.

**Mode leader (`SPC m`)**

`SPC m` holds mode-local keys for the active view: the active scope's localleader bindings first (labeled with the scope's display name in which-key), then filetype bindings for code buffers.

Inside an active Agent chat, `SPC m` is labeled **Agent** and holds:

| Keys | Action |
|------|--------|
| `SPC m m` | Pick the model |
| `SPC m t` | Pick the thinking level |
| `SPC m r` | Rename the agent |
| `SPC m a` | Archive or unarchive the current saved session |
| `SPC m p` | Move the current chat into a new or existing project |
| `SPC m k` | Inspect the checklist |
| `SPC m q` | Focus `*minga-queue*` inside the agent view |
| `SPC m h` | Read retained messages |
| `SPC m l` | Pick where the agent runs, on this machine or a remote one |
| `SPC m u` | Inspect session usage, cost, and pre-send context budget |
| `SPC m x` | Stop the agent |

In code buffers, `SPC m` holds keys for the language of the current file. Elixir, Ruby, TypeScript, JavaScript, C, C++ and Swift files ship with these, and you can [add your own](CONFIGURATION.md#filetype-scoped-bindings-spc-m).

| Keys | Action |
|------|--------|
| `SPC m a` | Switch between a file and its test |
| `SPC m t t` | Run this file's tests |
| `SPC m t p` | Run the test at the cursor |
| `SPC m t a` | Run all tests |
| `SPC m t r` | Rerun the last test |
| `SPC m t o` | Show the test output |

**Git (`SPC g`)** is empty until you install [GitExtended](CONFIGURATION.md#optional-extensions), which adds the status list, staging, commits and branches. In Normal mode, use `]d` / `[d` to jump between Git hunks in files and GitExtended diffs, or `]c` / `[c` for the same jumps. Use `]x` / `[x` to jump between merge conflicts.

Open a Git diff with `SPC g d` in the terminal or `SPC g d f` in a native GUI. In a native GUI diff, `SPC g d s` switches between unified and side-by-side layouts.

### Jumps, folds and code navigation

These work in Normal mode without the leader.

| Keys | Action |
|------|--------|
| `]e` / `[e` | Next / previous diagnostic |
| `]h` / `[h` | Next / previous pending change Minga made |
| `]f` / `[f` | Next / previous function |
| `]t` / `[t` | Next / previous class or module |
| `]a` / `[a` | Next / previous parameter |
| `]n` / `[n` | Next / previous sibling in the syntax tree |
| `⌥J` / `⌥K` | Same as `]n` / `[n` |
| `⌥H` / `⌥L` | Expand / shrink the selection, same as `SPC c v` / `SPC c V` |
| `gd` | Go to definition |
| `gr` | Find references |
| `gi` | Go to implementation |
| `gy` | Go to type definition |
| `g.` | Open the act menu at the cursor, including actions for a Minga change or code actions |
| `gc` | Comment or uncomment, followed by a motion |
| `K` / `K K` | Show / focus hover for code, diagnostics, and Minga’s edits |
| `gj` / `gk` | Down / up one line of the file when a long line is wrapped |
| `g0` / `g$` | Start / end of the line of the file when it is wrapped |
| `za` | Toggle the fold at the cursor |
| `zc` / `zo` | Close / open the fold |
| `zC` / `zO` | Close / open the fold and the folds inside it |
| `zM` / `zR` | Close / open every fold |
| `zz` / `zt` / `zb` | Scroll so the cursor is in the middle / at the top / at the bottom |
| `⌃O` / `⌃I` | Back / forward in the jump list |

In a focused hover, `j` / `k` and `⌃D` / `⌃U` scroll. `Tab` / `Shift-Tab` select documentation links, `↩` opens the selected link, `y` copies the full hover, and `q` or `esc` returns to the editor. `g.` opens the normal Act menu for the hovered source. On a Minga edit, `↩` without a selected link opens the original conversation.

On macOS, click **Focus** in a compact hover with more documentation instead of pressing `K` again. In the terminal, click the documentation body.

If signature help shows `PgDn details` while you type arguments, press `Page Down` to open the current overload’s documentation. Use the focused hover’s scroll keys, then press `q` or `esc` to resume typing at the same caret.

### Any time

| Keys | Action |
|------|--------|
| `⌃S` or `⌘S` | Save the file, in any mode. `⌘S` needs the macOS app or a terminal that reports `⌘` |
| `⌃Q` | Close the window, like `:q`. On the last window, quit Minga. With desktop shortcuts, quit Minga |

### While the completion menu is open

The menu opens as you type in Insert mode.

| Keys | Action |
|------|--------|
| `⌃N` or Down | Next suggestion |
| `⌃P` or Up | Previous suggestion |
| `Tab` or `↩` | Accept the suggestion |
| `esc` | Close the menu |

### Earlier prompts in the agent composer

Up and Down move within the draft, then step through earlier prompts at the first or last line. Down past the newest prompt returns to the unsent draft. In Vim Insert, `⌃P` and `⌃N` also move up and down.

### While a list is open in the agent composer

Typing `/` at the start of the draft lists commands, `/thinking` and a space lists thinking levels, `/model` and a space lists models, and `@` lists files. The composer's border names these keys while the list is open.

| Keys | Action |
|------|--------|
| Down / Up | Move the highlight |
| `Tab` | Select: put the highlighted row in the draft without running it; a folder keeps completing inside it |
| `Shift-Tab` | Move the highlight up |
| `↩` | Attach a file, set a thinking level or switch model; on a command, fill it in like `Tab` |
| `esc` | Close the list and keep the draft |

### With desktop shortcuts

With `set :editing_model, :cua`, letters type text in a file at all times, as in a desktop text field. The leader is still there. Hold Space and press the next key, for example hold Space and press `f`, then press `f` again for Find file. On macOS, the menu shortcuts below (`⌘P`, `⇧⌘P`, `⌘N`, `⇧⌘N`, `⌘O`, `⌘B`, `⇧⌘R`) also work in Vim mode. On Linux and in a terminal, the `⌃` desktop chords apply when `:editing_model` is `:cua`, and `⌘O` stays unbound on Linux because the GTK4 app does not open native OS file dialogs.

| macOS app | Linux and terminal | Action |
|-----------|--------------------|--------|
| `⌘C` | `⌃C` | Copy |
| `⌘X` | | Cut |
| `⌘V` | `⌃V` | Paste |
| `⌘Z` | `⌃Z` | Undo |
| `⇧⌘Z` | `⌃Y` | Redo |
| `⌘A` | `⌃A` | Select all |
| `⌘S` | `⌃S` | Save |
| `⌘↩` | `⌃↩` | Keep Minga change at the cursor or selection |
| `⌘⌫` | `⌃⌫` | Reject Minga change at the cursor or selection |
| `⌘P` | `⌃P` | Find a file (falls back outside a project) |
| `⇧⌘P` | `⌃⇧P` | Command palette (run a command by name) |
| `⌘N` | `⌃N` | New buffer |
| `⇧⌘N` | `⌃⇧N` | New project |
| `⌘O` | | Open… (macOS only) |
| `⌘B` | `⌃B` | Toggle File Tree |
| `⇧⌘R` | `⌃⇧R` | Review Minga's edits |
| `⌘.` | `⌥.` | Stop the active agent turn |

## In the agent review

Open Agent review (`*minga-review*`) with `SPC a r` to go through the connected agent's changes across files. In the desktop apps (macOS and Linux GTK), Review runs as a Guided Review Tour that walks one pending file stop at a time with all of that file's pending hunks expanded inside one continuous diff box separated by `@@` headers. Each file header uses an Xcode-style path-then-file breadcrumb (`dir › file`). Keep records the decision without changing the text. Reject restores only the offered change and refuses when it would overwrite someone else's work.

In the agent conversation composer, a neutral Changes button (`N files · M pending` when edits await review, or `N files` once settled) sits right before Send when the session has changed files. Click it to open an anchored popover listing every changed file in the session with inline filtering, honest per-file status badges, and an **All files `] F`** footer that opens the full file picker. Clicking a pending file opens the Guided Review Tour on that file; clicking a settled file opens the file buffer directly. A completed reply that changed files also keeps the active Review shortcut in its footer. If the conversation fills the window and no file is open, Review opens beside the conversation instead.

The cumulative file comparison in the agent view is read-only. Use the agent review to decide changes already applied to files. An unapplied proposal or an actual fork conflict keeps its own controls.

| Keys | Action |
|------|--------|
| `y` / `n` | Keep or reject the selected change |
| `s` | Skip the current file stop and advance to the next pending file |
| `=` | Show or hide the inline diff |
| `]h` / `[h` | Move to the next or previous change |
| `]F` | Browse all changed files in the session (`AgentChangesSource` picker) |
| `↩` | Jump to the selected change without deciding it, return to the agent once all changes are decided, or run the selected recovery action when the review is empty |
| `Y` | Keep all pending changes after confirmation |
| `q` | Close the review and return to the file |
| `Esc` | Dismiss the inline diff if it is open, otherwise close the review |

With mouse reporting enabled, click a change to select it or click a shortcut's key or label to run its action. Keep all still asks for confirmation. The file split keeps its normal Vim bindings.

When there is nothing to review, **Show agents** is selected first. Use `j` or `↓` and `k` or `↑` to move between it and **New background agent**, then press `↩` to run the selected action. The direct shortcuts `SPC a l` and `SPC a t` still work.

In a terminal, press `?` or click **More** when the bottom border shows a compact set of hints. The temporary list shows every offered action with its complete key and label. When the list needs more than one page, press `>` or click **Next** (or `>`) to cycle through the pages. Press `Esc` or `?` to return to the same selected change, or use `q` to close the review.

If you opened the review from an agent view, `↩` on a pending local change takes you to the ordinary editor. It focuses the file's existing split if one is open. Press `SPC a v` to return to the agent and its draft. If you opened the review from a file, `↩` jumps to the change beside the review instead.

A jump from an agent view opens any folds covering the change. Window folds open only in the destination pane. Buffer decoration folds open in every pane showing that buffer.

Use `:Minga review` to put the unreviewed changes in the shared quickfix list and show them in the `*quickfix*` drawer instead of the review pane. After you close the drawer, `]q` and `[q` still visit those changes. For example, `:cdo normal x` deletes the character at each listed location. To delete the first character of each listed line instead, use `:cdo .normal x`. Quickfix stops rather than running the command at a stale location.

## In the agent split

Press `SPC a v` to open the agent beside your source. The split shows the agent's name, transcript and composer. While you read the transcript, single letters are commands. Press `?` to see the keys that apply there.

Click the underlined filename in a completed edit, or use `gf` from Normal mode in the transcript to choose an exact edit step. To open another local file, use [Find file in project](PROJECTS.md#open-a-project-file-from-an-agent) (`SPC p f`). From the file, `SPC a v` returns to this agent and its draft.

A restored remote conversation starts disconnected. Press `c` or choose **Connect** to resume just this conversation. If Minga asks you to choose a destination, check the address in [Hosts](#in-hosts) before connecting. Press `c` again during connection to cancel.

### Reading the agent transcript

Hovering or keyboard-focusing a user prompt in the transcript reveals its authoritative turn number (for example `Turn 3`) alongside its timestamp on both macOS and Linux GTK4; at rest the pill stays hidden. Run `/branch` with no arguments to open the turn picker without counting raw messages, or pass an explicit 0-based message index (`/branch <number>`). Branching rewinds conversation history only and leaves file edits on disk; use Review (`SPC a r` / `SPC a u`) to revert edits.

These apply while the composer is not focused.

| Keys | Action |
|------|--------|
| `j` / `k` | Move keyboard focus to the next / previous conversation item (user prompt, activity rail, Minga reply, code block) and scroll it into view |
| `⌃D` / `⌃U` | Scroll down / up ten lines and clear item focus while paging |
| `gg` / `G` | Focus the first / last conversation item and scroll to top / bottom |
| `/` | Search the agent transcript |
| `n` / `N` | Next / previous match |
| `za` | Expand or fold the focused activity rail |
| `zA` | Expand or collapse every tool call and thinking block |
| `]c` / `[c` | Next / previous code block |
| `]f` / `[f` | Next / previous file the agent changed |
| `]F` | Browse all the files the agent changed |
| `y` | Copy the focused code block (or first block of a focused reply) |
| `Y` | Copy the focused message |
| `gf` | Choose a verified completed edit step and open its exact local file |
| `go` | Open the retained output of the focused step, or choose a completed run from the output picker (**View output** on a card opens that run directly) |
| `ga` | Apply the focused code block to its file |
| `gp` | Pin or unpin the focused message |
| `gd` | Go to definition |
| `gb` | Go back to the source line, after `SPC a W` brought you here |
| `↩` | Expand or fold a focused activity rail; otherwise focus the composer |
| `i`, `a`, `A` | Focus the composer |
| `s` | Sessions |
| `Tab` | Open the agent's review |
| `⌘.` | Stop the agent's turn on macOS; the queue is kept (`SPC a s` in Vim, `⌥.` with desktop shortcuts on Linux and in terminals) |
| `r` | Retry or set up a provider, when the agent failed to start |
| `?` | Show or hide Help |
| `q` | Close the conversation and return to the pane that opened it |
| `esc` | Close whatever is open on top (Help, search). From composer Normal mode, enter transcript item navigation focusing the latest item (or the visible item when scrolled up). With nothing open, return to where you were |

Leader keys work here too, and `:` opens the command line, so `:w`, `:qa` and `:agent-models` work from the conversation. While a leader sequence, the command line or a search is waiting for input, every key goes to it: `SPC h k` followed by `q` describes `q` and does not close the view, and `:x` never rejects a change.

When the composer shows **Continue**, press `↩` in the composer, press `⌘↩` on macOS, or click **Continue**. Minga resumes the interrupted request without sending the draft or taking the next queued message. With `:chat_enter_sends` off, plain Return in Insert mode adds a new line instead.

Any other key does nothing. The conversation is not a file, so a stray key never edits, or moves focus to, the file behind it. The same holds with desktop shortcuts: an undo or paste key pressed here is ignored. On macOS, `⌘S`, `⌘Z`, `⌘X`, `⌘C` and `⌘V` are menu commands and act as they do everywhere else.

### In the queue

When Minga is working, `↩` in the Vim composer adds a next-turn message, as in Claude Code (`⌥↩` with `:chat_enter_sends` off). Leave the composer and press `SPC m q`, or pick **Queue** from the More menu at the foot of the composer (in the TUI, click **Queue** in the conversation header), to manage the waiting messages.

| Keys | Action |
|---|---|
| `j` / `k` or Down / Up | Move the selection without moving the composer |
| `s` | Interrupt the current turn and send the selected queued message immediately |
| `dd` | Remove the selected message. It will not be sent |
| `p` / `P` | Put the most recently removed message after / before the selected message in its own queue. If that queue has no other messages, put it back at the end |
| `↩` | Move the selected message and its attachments into the local composer for editing. In a remote conversation, open its separate editor; the message stays queued |
| `q` | Leave the queue and restore its previous focus |
| `esc` | Cancel a partial key sequence without closing the queue |

Each row is one whole message: its first four lines as you typed them, "N more lines" when it is longer, and its attachments by name. In the macOS app every waiting row also has buttons to send it now, edit it and remove it. In the terminal the selected row is marked at the start and shows its lines; the keys in the queue's header are clicks too. The queue's header shows `p` and `P` only when there is a removed message that can go back beside the selection; with nothing waiting, `p` or a click on put back returns it to its empty queue. Removed messages stay out of the queue until you put them back. Minga keeps up to eight removed messages in memory and tells you when an older removal is gone for good. Removed messages do not survive closing Minga.

### In the changed-file view

Press `Tab` from the conversation to focus it.

| Keys | Action |
|------|--------|
| `j` / `k` | Scroll down / up one line |
| `⌃D` / `⌃U` | Scroll down / up ten lines |
| `gg` / `G` | Go to the top / bottom |
| `Tab` | Back to the conversation |
| `}` / `{` / `=` | Resize or reset the split |
| `q` or `esc` | Return to where you were |

### Reviewing a change

Choose **Review** on a changed file to inspect it. Agent writes record changes without selecting another file or moving you out of your draft. The timeline keeps the same space before and after the first write, so incoming files do not move Send or the Review controls.

For example, if you are reviewing `checkout.ex` when the agent changes `shipping.ex`, your selected file and reading position stay unchanged. If the agent changes `checkout.ex` again, the old review stays visible with a **Stale** label. Choose **Review latest** to load the new revision before accepting or rejecting changes. **Back to chat** resumes your draft, including its editing mode and selection.

![Native Agent draft after background edits](images/agent-background-draft.png)

![Native read-only Review awaiting an explicit refresh](images/agent-review-stale.png)

While the review has focus, these keys replace their reading meaning:

| Keys | Action |
|------|--------|
| `]c` / `[c` | Next / previous change |
| `y` | Accept this change (**Use Agent version**) |
| `x` | Reject this change (**Keep mine**) |
| `Y` | Accept all remaining changes |
| `X` | Reject all remaining changes |

When every change is accepted or rejected, the view returns to the plain file.

With desktop shortcuts the review uses modifier keys, so nothing you press while reviewing can be mistaken for typing. They apply only while the review has focus; with the composer focused, the same keys keep their composer meaning. Both columns work in the macOS app.

| macOS app | Linux and terminal | Action |
|-----------|--------------------|--------|
| `⌥↓` | `⌥↓` | Next change |
| `⌥↑` | `⌥↑` | Previous change |
| `⌘↩` | `⌃↩` | Accept this change (**Use Agent version**) |
| `⌘⌫` | `⌃⌫` | Reject this change (**Keep mine**) |
| `⇧⌘↩` | `⌃⇧↩` | Accept all remaining changes |
| `⇧⌘⌫` | `⌃⇧⌫` | Reject all remaining changes |

Help (`?`) and the **Keep mine** and **Use Agent version** buttons always show the keys of your editing model.

### Approving a tool

An approval can arrive while you are writing the next message. Keep typing: the composer keeps its focus, selection and text, and the approval card stays available without turning your draft into a decision.

Use the card's buttons directly, or leave the composer to use the keys. While the composer has focus, the card's buttons show no keys, because a key you press goes into your draft, and the card names the keys that leave the composer: `esc esc` from Insert (the first `esc` goes to Normal mode), or `esc` from Normal and with desktop shortcuts, with one more `esc` first for each @-mention list, slash-command list or picker open over the composer. Once the composer has lost focus, each button shows its key, such as `[y] Allow once`, and the keys answer the card:

| Keys | Action |
|------|--------|
| `y` or `↩` | Approve this call once |
| `a` | Trust this tool for the rest of the session |
| `t` | Trust this tool for the rest of the turn |
| `n` | Deny this call |
| `esc` | Defer: the request stays pending and answerable |

Trust applies to the named tool, not to every tool the agent might use. Turn trust ends before your next message. A key held with a modifier, such as `⌃A`, is never an approval decision.

Writes, edits, deletes, or renames touching protected files that Minga, the Agent, or Git later load as code or instructions (your active user configuration, `.minga.exs`, `.minga/mcp.json`, `.minga/plugins/`, root or directory `AGENTS.md`, `.agents/skills/`, `.minga/AGENTS.md`, `.minga/skills/`, and `.git/hooks/`) always ask per call regardless of `:agent_tool_approval`, per-tool `"allow"` rules, or earlier session/turn trust. Their card explains what the file does and when changes take effect, and offers only **Allow once** (`y` or `↩`) and **Deny** (`n`).

With the [agent command sandbox](AGENT-COMMAND-SANDBOX.md) on, a shell command that stays inside the sandbox runs without a card. A command that needs more, such as network access or a write outside the project, asks with a card that names what it needs and why. When Minga can tell what kind of command it is, the card offers a trust rule instead of the session and turn keys:

| Keys | Action |
|------|--------|
| `y` or `↩` | Approve this command once |
| `l` | **Trust like this**: run commands of this kind with this access, without asking, for the rest of the session. The button shows the exact rule, such as "Trust `gh pr` with network for this session" |
| `a` | **Always for this project**: save the same rule for this project. Offered only when the project's configuration is trusted |
| `n` | Deny this command |
| `esc` | Defer: the request stays pending and answerable |

A rule names a program and its subcommand (`gh pr`, `cargo build`), never its arguments, and the access it was granted. It never covers a command that asks for more access. A command Minga cannot break into programs, such as one that uses `$`, redirects or backticks, keeps the standard card, whose `a` and `t` trust only that exact command. `/trust list` shows session trust and the rules saved for the project, and `/trust revoke <number>` removes one.

Each card belongs to one request in one conversation. A stale or duplicate activation cannot approve a different request; Minga explains the refusal instead. When a request completes or expires, its card retires and can no longer grant trust. Entering plan mode, losing the provider, resetting the conversation or restoring another one also retires the card.

While a tool waits for a decision, the conversation shows **Awaiting approval**, and Stop remains available. Denied, Cancelled and Expired are separate outcomes, not tool errors. Stopping a tool that has already started may leave its outcome unknown: Minga keeps the output it captured and does not claim that Stop undid anything. The Stop button applies only to the turn shown in the workspace.

A running tool row on macOS shows its elapsed time and the Stop shortcut for the turn; on Linux GTK with desktop shortcuts, a running tool row shows `⌥. stop`. Completed edit rows and edit approvals show how many lines were added and removed.

While Help is open, `esc` or `?` closes Help before anything else, and typing, Enter and paste cannot edit or send the draft underneath.

See [Agent tool approval](CONFIGURATION.md#agent-tool-approval) to choose which tools ask first.

### Answering a question

When Minga pauses for a clarification, a card opens between the conversation and the composer. Read the entire question and each option's description, then click an option or choose it by number. When the composer has focus, `esc esc` returns to the card without changing your draft.

| Keys | Action |
|---|---|
| `1` to `9` | Choose an option; for several questions, record the answer and move on |
| `j` / `k`, `↓` / `↑` | Move between options and the typed answer |
| `space` | Tick or untick the highlighted option in a multi-select question |
| `↩` | Choose the highlighted option, confirm the ticks, keep a typed answer, or Submit |
| `i` | Type your own answer |
| `Tab` / `⇧Tab` | Move between questions and Submit |
| `⌘↩` | Submit all answers on macOS |
| `n` | Decline the question and continue the turn |
| `esc` | Return to options when typing, or to the composer to answer later |

The question stays pending until you answer or decline it. Several questions share one Submit control, and an unanswered step is reported as not answered. Anything you send from the composer while a question waits is queued until the question is resolved.

An answer gives the agent information, not permission. If the agent later needs approval for a tool, it asks separately. See [Remote Agents](REMOTE_AGENTS.md#answer-a-remote-agent-question) for what happens across a disconnect or restart.

### After approving a file edit

Approval lets Minga write the project file. If that buffer has your unsaved work, Tasks names the file it is waiting for. This is not a second approval. Save with `:w` or let auto-save run, and Minga writes the edit if it still fits the saved text. Denying the tool or stopping it while it waits leaves the file unchanged.

Git and tests read the agent's finished writes right away. Use [agent review](#in-the-agent-review) to inspect them, or Keep (`⌘↩`, `⌃↩`, or `SPC a y`) and Reject (`⌘⌫`, `⌃⌫`, or `SPC a d`) at the change in the file. Keep changes no bytes. Reject restores the file without undoing your edits. An unreviewed write stays on disk and can be reviewed after quitting, even if you used `:q!`, `:qa!` or `:cq`.

If you used a build that kept old edits staged, `*Messages*` names the directory where they remain. Minga does not apply or delete them. [Buffer-Aware Agents](BUFFER-AWARE-AGENTS.md) explains how the live write works.

## In the Show output drawer

You are here after Show output on a failed install's card (`SPC ! o`), or `↩` on an extension in `SPC h e l`. The drawer at the bottom of the window shows that extension's installer output, live while the install runs. It is not a text buffer: single letters act on the drawer, leader keys still work, and there is no search.

| Keys | Action |
|------|--------|
| `j` / `k` or the arrows | Move the selection between lines |
| `y` | Copy the selected line |
| `r` | Retry a failed install; the output clears and follows the new run |
| `q` or `esc` | Close the drawer |

Click a line to select it.

## In the Sessions sidebar

You are here after `SPC a l`. The left sidebar lists live and saved sessions, Needs you first, with subagents collapsible beneath the session that started them. A sidebar that opens while a session needs you starts on that row, so its keys answer it at once. Outside the inline filter input, single letters act on the selected session, and leader keys still work.

| Keys | Action |
|------|--------|
| `j` / `k` or the arrows | Move between sessions |
| `o` | Peek the selected session in Chat without leaving the sidebar |
| `↩` | Open the selected session and focus Chat |
| `v` | Open the selected session side by side in a vertical split |
| `s` | Open the selected session below in a horizontal split |
| `[` / `]` | Cycle scope between All, Active, and Archived |
| `F` | Toggle between the current project and All projects |
| `/` | Open the inline session filter |
| `Tab` | Expand or collapse subagents or a project group |
| `c` | Start a new session |
| `r` | Rename the selected session |
| `A` | Archive or restore the selected session |
| `R` | Review Minga's changes |
| `y` | Allow the selected Needs you approval once |
| `a` | Always allow for the session, or save the offered shell rule for the project |
| `t` | Allow the tool for the rest of the turn |
| `l` | Trust the offered shell rule for the session |
| `=` | Open the diff preview for the selected Needs you approval |
| `n` | Deny the selected Needs you approval |
| `x` | Stop the selected running or save-waiting session, after asking |
| `⌃.` / `g.` | Open the neutral Actions menu for the selected session |
| `esc` | Clear the filter, then close the sidebar |
| `q` | Close the sidebar |

Click a row to preview it (or open its project group chevron to expand or collapse it), right-click a row (or press `⌃.` / `g.`) to open its actions menu with **Open side by side** and **Open below**, or click an offered action button on a selected Needs you row. Cross-project rows show a read-only peek banner with a button to switch to that project and continue the session. An answer in the sidebar and an answer in the session view are the same answer: whichever comes second says "Already answered in Minga".

The filter keeps matching subagents beneath their parent agent. Press `esc` or click Clear filter to restore the full tree, or open Filter again to edit the query. While the prompt is open, letters type into it, not into the drawer's actions.

Read the retained results of a failed agent with `o`, then scroll with `j` and `k`. When the record names a local source location, press `↩` or click Open file:line to visit it. Use `]]` and `[[` to move between local failure references. Press `f` to put the exact retained result and failure in that agent's unsent draft, or `q` to return to the agent list. If the agent failed after its turn started, the drawer does not offer Retry. Minga retains at most the last five tool results (up to 16 KiB each), rather than the complete command stream; the record tells you when some earlier output was omitted.

One drawer shows at a time. Opening Agents while Messages is open covers Messages. Press `q` in Agents to return to Messages.

## In Messages or Warnings

Press `SPC b m` to read recent editor output. Press `SPC b W` or run `:warnings` to see only warnings and errors. Both open the same drawer. New output follows the last matching row but never opens the drawer on its own.

## Error cards

When something you asked for fails, such as a save or a config reload, or something you rely on stops, such as a language server, a card appears at the bottom right of the window, above the modeline. In the terminal it is a rounded box on the rows above the modeline. The card does not take focus, so you keep typing, and it stays until you dismiss it or the problem is fixed. The same failure again updates the card and counts the repeats (`×3`). Every error is also recorded in Messages.

| Keys | Action |
|------|--------|
| `esc` in Normal mode | Dismiss the newest card |
| `SPC b m` | Open Messages on the newest card's error and close the card |
| The leader key shown on a button | Run that next step, such as `SPC c l r` to restart a language server |
| `SPC !` then the letter on a button | Run that action of the newest card, such as `SPC ! r` to retry a failed extension install or `SPC ! o` to show its output; a letter the card does not show does nothing |

Click the card, or its Messages button, to open Messages on that error. A failed extension install's card has no Messages button; clicking it still opens Messages. Click ✕ (`x` in the terminal) to dismiss a card. macOS shows the newest three cards and the terminal shows the newest one; the rest are counted in "+N more", which opens Messages.

| Keys | Action |
|------|--------|
| `j` / `k` or the arrows | Move between matching messages |
| `↩` | Visit the selected message's source, when it has one |
| `/` | Search the message text |
| `l` / `s` | Choose which levels or sources to show; each filter says what it shows, such as `Info and up` or `All sources` |
| `r` | Reset filters to this view's defaults; offered only after you change one |
| `H` / `G` | Hold your reading position or follow the latest matching message |
| `q` | Return to the pane or drawer you were using |

## In a list or picker

You are here when Minga shows rows to choose from: a picker with a query line, the file tree, or the Git status list.

### In Hosts

Press `SPC a h` or run `:remote-hosts`. Listing a host does not connect to it. Check the address beside its name before connecting.

| Keys | Action |
|------|--------|
| `j` / `k` | Select the next or previous host |
| `c` / `p` | Connect to the selected destination or cancel a pending connection |
| `r` / `R` | Retry a failed connection or refresh the host list. If the list is empty or could not load, `r` reads it again |
| `d` | Disconnect this client. Work on the server keeps running |
| `1` / `2` / `3` | Show all hosts, hosts that need an upgrade or connected hosts. `Tab` cycles the filters |
| `/` | Filter by text. `↩` keeps the filter, `Esc` clears it |
| `u` | Upgrade a connected host, or copy the terminal command for a package install or incompatible host |
| `m` / `s` | Read messages or start an agent on a connected host |
| `q` / `Esc` | Close Hosts |

### Pickers

Find file, project search, the file switcher and every other list with a query line. Typing always edits the query, so only these keys are commands:

The file switcher (`SPC ,` or **Switch file** in the mode pill) opens just above the modeline, covering any open drawer. Press `esc` to restore that drawer and its selection. Unlike `SPC SPC`, the switcher does not preview files as you move through the list.

| Keys | Action |
|------|--------|
| `⌃J` or Down | Next row |
| `⌃K` or Up | Previous row |
| Page Down / Page Up | Next / previous page |
| `↩` | Open the highlighted row |
| `Tab` | Complete the query from the highlighted row without opening it |
| `⌃.` | Open the shared act menu for the highlighted row |
| `⌃V` | Open the highlighted file in a split (file switcher only) |
| `⌃T` | Pin or unpin the highlighted file (file switcher and Find file) |
| `⌃Q` | Send file or location matches to the `*quickfix*` drawer |
| `esc` | Close the picker |

In the terminal model picker, if an unavailable model's explanation is too tall to fit, `⇧↑` and `⇧↓` page through its details without moving the selected model. You can also click the previous and next controls.

In a conversation, `/model` also lets you [connect a configured model gateway](CONFIGURATION.md#connect-an-openai-compatible-gateway). Choose **Connect** for its name, under **Connect another provider…** if models are already available. Reopen `/model` after saving the token and choose the model under that gateway's name.

Find file and file-location pickers put bulk actions in the same menu. Use `A` to open every match or `E` to export the results. File results open in `*file-list*`; locations open in `*quickfix*`. To send the matches to the quickfix list instead, press `⌃Q` or choose **Send matches to Quickfix**.

In the exported buffer, `↩` opens the current row and `q` or `esc` closes the list. Select rows with `V` and a motion, then use `g.` or right-click inside the selection to act on those rows only. `Q` sends the selected rows to quickfix.

### The quickfix drawer

Sending results to quickfix opens the `*quickfix*` drawer below the editor. Its header names the count and where the list came from, such as "Quickfix 4 · from :Minga review".

| Key | Action |
|---|---|
| `j` / `k` | Move the highlight |
| `↩` | Jump to the highlighted item; the drawer stays open and the keyboard goes to the file |
| `]q` / `[q` | Next / previous item, also after the drawer closes |
| `q`, `esc` | Close the drawer; the list stays for `]q` / `[q` |
| `⌃W j` | From the file, return the keyboard to the drawer after a jump |

Click a row to jump to it, even after the keyboard has gone back to the file. A click outside the focused drawer closes it.

### File tree

Open it with `SPC o p`. `j`, `k`, `gg`, `G`, `⌃D` and `⌃U` move as they do in a file.

| Keys | Action |
|------|--------|
| `↩` | Open the file, or expand or collapse the folder |
| `Tab` | Expand or collapse the folder |
| `l` / `h` | Expand / collapse the folder |
| `a` | New file |
| `A` | New folder |
| `R` | Rename |
| `d` | Delete |
| `y` | Copy the path |
| `c` / `m` | Mark to copy / to move |
| `p` | Paste the marked entry here |
| `H` | Show or hide hidden files |
| `r` | Refresh |
| `-` | Show the parent folder as the root |
| `.` | Show the selected folder as the root |
| `~` | Show the project as the root again |
| `/` | Filter the tree as you type. `↩` keeps the filter, `esc` clears it |
| `?` | Show or hide Help |
| `q` or `esc` | Close the file tree |

With desktop shortcuts, Up and Down move, Right and Left expand and collapse, `↩` opens and `esc` closes.

An empty folder lists its next steps, New file and New folder. `j` and `k` (or Up and Down) move between them, `↩` runs the highlighted one, and a click runs either.

### Git status list

This list comes with the optional GitExtended extension ([Optional extensions](CONFIGURATION.md#optional-extensions)). Without the extension there is nothing to open, and these keys do nothing.

| Keys | Action |
|------|--------|
| `j` / `k` | Next / previous file |
| `J` / `K` | Next / previous section |
| `Tab` | Collapse or expand the section |
| `s` | Stage the file, or unstage it if it is already staged |
| `u` | Unstage the file |
| `S` / `U` | Stage all / unstage all |
| `d` | Discard the file's changes. Asks first: `y` confirms, `n` cancels |
| `p` | Preview the diff |
| `o` | Open the file |
| `↩` | Open the file. On a clean tree, run the highlighted next step |
| `cc` | Start a commit |
| `cg` | Write a commit message with the agent |
| `L` | Show local log, when the command is registered |
| `B` | Blame line, when the command is registered |
| `e` | Edit config |
| `f` | Fetch, including checking for updates on a synchronized tree |
| `l` | Pull |
| `P` | Push |
| `r` | Pull, then retry a push that failed |
| `q` or `esc` | Close the list |

A clean, synchronized tree offers local history and blame when their commands are available. If neither is available, it names the limitation and offers Edit config. When commits are ahead of or behind the upstream, the first selected action is the remote operation that would synchronize them. `j` and `k` move between the offered actions, `↩` runs the highlighted one, and a click runs any of them. The explicit remote keys remain available, even when the tree is clean and synchronized. Desktop shortcuts use the same action keys.

## In a prompt or the composer

You are here when a text field has focus. Letters type text, so commands use Enter, Escape, Tab and a few modifier keys.

### Prompts and the command line

A prompt is a one-line question at the bottom of the window, such as a new name for a file. The command line opens with `:`.

| Keys | Action |
|------|--------|
| `↩` | Run or confirm |
| `esc` | Cancel |
| `Tab` | Complete |
| `⌃J` / `⌃K` or Down / Up | Move through the completions, on the command line |

The usual line-editing keys work in prompts and in the picker's query line: `⌃A` and `⌃E` go to the start and end of the line, `⌃H` deletes a character, `⌃W` deletes the word before the cursor and `⌃U` deletes everything before it. `⌃K` deletes everything after the cursor in a prompt that has no list.

On macOS you can also drop a floating screenshot thumbnail or an image file onto the Home prompt before starting a chat. The image appears inside the draft. Click its Remove button to leave it out, or send the prompt to include it in the first message.

### The agent composer

The composer is where you write to the agent. `SPC a v` opens the conversation with the composer focused; from the conversation, focus it with `i`, `a` or `↩`. It is a small Vim buffer: you start in Insert mode, and `esc` takes you to Normal mode, where motions, operators and Visual mode edit your draft.

In Insert mode:

| Keys | Action |
|------|--------|
| `↩` or `⌘↩` | Send the message. While the agent is working, queue it for after the agent's turn instead, as Claude Code does. A second `↩` on the empty composer sends the first queued message now |
| `⌃↩` or `⌃X ⌃S` | Send now: while the agent is working, it reads the message after its current step, inside its reply. `⌃X ⌃S` works from any terminal |
| `⌥↩`, `⇧↩` or `⌃J` | Start a new line |
| `⌘.` | Stop the agent's turn on macOS. The queue and your draft are kept |
| Up / Down | Move within the draft. At its first or last line, recall earlier messages |
| `⌃U`, `⌃W`, `⌃A`, `⌃E`, `⌃H`, `⌃K` | Edit the line, as in every prompt: `⌃U` deletes to the start of the line, `⌃W` the word before the cursor |
| `⌃C` | Go to Normal mode. While the agent is working, also stop its turn |
| `esc` | Go to Normal mode |
| `SPC` | Types a space while you are in Insert mode. Press `esc` first to use leader keys |

In Normal mode:

| Keys | Action |
|------|--------|
| `↩` or `⌘↩` | Send the message. While the agent is working, queue it for after the agent's turn; on an empty composer, send the first queued message now |
| `⌘.` | Stop the agent's turn on macOS (`SPC a s` everywhere). The queue and your draft are kept |
| `q` | Record a macro, as in any buffer |
| `esc` | Leave the composer for the conversation, where `q` closes the view |

To attach an image, paste its file path (or drop the file on a terminal window, which pastes the path). In the macOS app, drag image files or the screenshot thumbnail onto the conversation: they land where you drop them in the composer, or at its cursor if you drop them on the transcript. It becomes a numbered marker such as `[Image 1]`, and the model sees the image at that point in the message. In Normal mode a marker is one character: `h` and `l` step over it, `x`, `d`, `c` and Visual remove it whole, `u` brings it back with its image, and `y` then `p` moves it. PNG, JPEG, GIF and WebP files up to 25 MB raw attach (images over 1568 px on the long edge or 3.5 MB are downscaled locally to fit within 3.5 MB); anything else is refused with a notice, and `*Messages*` records every attempt. Click a marker to open the image in your default image app, click its × (macOS) to remove it, right-click for the Act menu, or drag it to move it.

If you would rather `↩` start a new line while you type, add `set :chat_enter_sends, false` to your [configuration](CONFIGURATION.md). Then `↩` in Insert mode starts a new line, `⌥↩` queues, and you send with `↩` in Normal mode or `⌘↩`, which send now while the agent is working.

Shift with an arrow key keeps its Vim meaning here and does not start a selection. To select, press `esc`, then `v`, and use Vim motions. With desktop shortcuts, `↩` sends (and queues while the agent works, as in Insert), `⌃↩` sends now, `⇧↩`, `⌥↩` and `⌃J` start a new line, Up and Down recall earlier messages, and `⌘.` stops Minga while it works (macOS). To edit one waiting message, open [the queue](#in-the-queue) and press `↩` on its row.

## In the terminal

You are here when you run Minga in a terminal instead of the macOS app. Every table above applies. Most terminals cannot send `⌘` and do not report every modified key, so a few keys change:

- **Use `⌃` where the macOS app uses `⌘`.** The desktop shortcut tables above list both columns. In the default Vim keys nothing needs `⌘`.
- **`⌘S` and `⌘Z` work where the terminal reports `⌘`.** With the Kitty keyboard protocol (Ghostty, kitty, WezTerm), `⌘S` saves in any mode and `⌘Z` undoes in Normal mode, unless the terminal keeps the key for itself. Everywhere else use `⌃S` and `u`.
- **Modified Enter and Backspace need a modern terminal.** `⌃↩`, `⌃⌫` and their Shift forms reach Minga only from a terminal that reports them (the Kitty keyboard protocol, as in Ghostty, kitty and WezTerm). Elsewhere they arrive as plain Enter and Backspace, which never accept or reject a change.
- **`⇧↩` and `⌃↩` depend on the terminal too.** `↩` sends (or queues while the agent works) and `⌥↩` and `⌃J` start a new line in the composer from any terminal. `⌃↩` sends now only from a terminal that reports it (the Kitty keyboard protocol); elsewhere it arrives as `↩` and queues, so nothing is interrupted by mistake. To send now from any terminal, press `⌃X` and then `⌃S`, as in Claude Code. `⌘↩` and `⌘.` reach Minga only from a terminal that reports `⌘` and does not keep the key for itself; stop with `SPC a s` everywhere.
- **`esc` then `↩` sends, also when you type it fast.** Without the Kitty keyboard protocol a terminal sends Esc and Alt as the same byte, so Minga reads an `esc` that arrives on its own as Esc and what follows as a separate key. Inside tmux older than 3.5, set `escape-time` to 10 so tmux does not join the two keys into `⌥↩` itself.
- **Long Help scrolls with the keyboard.** In the agent view's Help, Up, Down, Page Up, Page Down, Home and End scroll, and so does the mouse wheel.
- **Leader keys with desktop shortcuts.** A terminal cannot tell that Space is held, so press Space and then the leader key quickly. Minga removes the space it typed.

Minga does not ship a built-in terminal pane yet. The keys planned for one are in the [design keymap](design/keys.md).

## Keeping this page honest

A key belongs on this page only when it works in the build you can install. The [design keymap](design/keys.md) is the plan: it lists where keys are going, and some of its rows are not built. The same pull request that ships a key, moves one or removes one updates this reference. If a key here does something else on your machine, that is a bug in Minga or in this page; please [report it](https://github.com/getminga/minga/issues).
