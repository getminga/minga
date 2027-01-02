# Keys

This page is the plan: where keys are going for v0.1.0, including keys that are not built yet. For what each key does in the build you can install today, read the [Key reference](../AGENTIC-KEYMAP.md).

Every key the Spine adds, changes or retires, by context. The status column compares with today's keymap on `main`: **kept** means the binding exists and keeps its meaning, **changed** means the key or its meaning changes, **new** means the key is free today, **retired** means the binding goes away. **shipped** marks a change or retirement that is in today's keymap; the rest of the row says what it replaced. Line references are to `lib/minga/keymap/defaults.ex` unless another file is named.

Notation: modifiers as Mac glyphs (⌃J, ⌥↩, ⌘.), leader sequences as `SPC a l`. Never `C-j`. Linux has no ⌘: each ⌘ alias uses the binding it points at, as in the terminal; see [linux.md](linux.md#keys).

Minga is pre-release, so keys move without deprecation aliases.

## The key grammar

Keys are chords and mnemonics, not shortcuts. This is [principle 11](principles.md#11-keys-are-chords-and-mnemonics), and every binding follows it, in this order:

1. **Mnemonic leader sequences first.** `SPC`, then the which-key group letter, then the action letter. The groups are `a` agent, `b` buffers, `c` code, `f` files, `g` git, `h` help, `o` open, `p` project, `q` quit and session, `s` search, `t` toggles, `w` windows.
2. **Vim grammar inside buffers.** Operators, motions, text objects, `]x` / `[x` pairs and the `g` prefix.
3. **Single mnemonic letters only in special buffers.** `y` yes or keep, `n` no or reject, `r` retry, `o` output, `q` quit, and so on, in buffers where letters are not text.
4. **Modifiers only where letters must type text,** and only from established conventions. The allow-list: `⌃J` / `⌃K` to move in a list, `⌃V` / `⌃T` / `⌃Q` in pickers (Telescope), `⌥↩`, `⌃↩`, `⌃X ⌃S` and `⌃P` / `⌃N` in the composer, `⌃↩` / `⌃⌫` to keep or reject a pending Minga change in a file on terminals and Linux, `⌃\ ⌃N` to leave the terminal, `⌃.` for the act menu. Never a chord that collides with text editing: `⌃A`, `⌃E`, `⌃H`, `⌃W`, `⌃U`, `⌃K` (outside list movement).
5. **macOS platform keys only as aliases** of a binding that needs no modifier: ⌘S, ⌘Z, ⌘W, ⌘Q, ⌘., ⌘1 to ⌘4, ⌘[ and ⌘]. In the composer only, ⌘↩ sends, as `↩` does in the composer's Normal mode. In a file, ⌘↩ and ⌘⌫ keep or reject a pending Minga change, aliasing `SPC a y` and `SPC a d`.
6. **Never** three-modifier chords, ⌃⌘ or ⌥⌘ combinations, or function keys.

**Doom first.** Where Doom Emacs has a binding, Minga matches it. Neovim and LazyVim conventions come second. A deliberate divergence is written down with its reason. The key-grammar test (`test/minga/keymap/grammar_test.exs`, with a baseline of today's violations that only ever shrinks) enforces all of this.

**The CUA profile.** With `:editing_model :cua`, an explicit list of desktop conventions (⌘C, ⌘V, ⌘X, ⌘Z, ⌃Z, and the desktop workspace chords below) is exempt from rules 4 and 5; one meaning per key, the prompt rules and rule 6 still apply. See [ADR-0007](../adr/0007-cua-is-a-key-profile.md).

| macOS menu | Linux CUA | Vim | Action |
|---|---|---|---|
| `⌘P` | `⌃P` | `SPC SPC` / `SPC f f` | Find a file (`:project_find_file`, falls back to `:find_file` outside a project) |
| `⇧⌘P` | `⌃⇧P` | `SPC :` | Command palette |
| `⌘N` | `⌃N` | `SPC b N` | New buffer |
| `⇧⌘N` | `⌃⇧N` | `SPC p n` | New project |
| `⌘O` | *(unbound)* | — | Open… (macOS native OS file dialog only) |
| `⌘B` | `⌃B` | `SPC o p` | Toggle File Tree |
| `⇧⌘R` | `⌃⇧R` | `SPC a r` | Review Minga's edits |
| `⌘.` | `⌥.` | `SPC a s` | Stop the active agent turn |

On macOS, those seven menu items work in both Vim and CUA modes. On Linux, the shared `:cua_desktop_chords` group binds the `⌃` chords in all four desktop CUA scopes (`Editor`, `Agent`, `FileTree`, and `GitStatus`). `⌃O` stays unbound on Linux until the GTK4 frontend adds native OS file dialogs.

**Overlays are their own context.** A surface that rebinds keys over its scope while it has focus, such as a focused Diff Review, is a separate grammar context. A key it rebinds is not a second meaning underneath it, and its own chords are allowed only inside it. See [Diff Review](#diff-review).

## Rules

- **One key, one meaning.** Within a context, a key does one thing on every row and every surface.
- **In a file, `y n = Y q` are always Vim.** Minga's changes are handled with leader keys, a text object and ex commands. Bare single-letter actions live only in special buffers.
- **Live prompts move into the list.** While a prompt has focus (find file, project search, new background agent, rename, the command line), actions are rows you reach with `⌃J` / `⌃K` or the arrows and run with `↩`, or click. Typing edits the query, except that `@` in New background agent opens the context chooser.
- **Bulk actions confirm.** Keep all and Reject all ask "y/n" in the minibuffer first.
- **Notices and error cards act through leader keys only.** A notice in the echo area and an error card never take bare keys or focus. An error card's actions are `SPC !` and the letter the card shows (`SPC ! r`), or clicks; a notice's are leader bindings such as `SPC b m`. A command a card runs may keep its own long binding as well (`SPC c l r` restarts the language server from anywhere), but cards show the short `SPC !` form. `esc` dismisses the newest card or notice in Normal mode only.
- **`q` closes special buffers and splits; `esc` closes anything transient.** `q` in special buffers and splits (conversation, queue, subagent peek, checklist, attachments, retained history, the observatory) returns you to the window you came from, the way `quit-window` works in Emacs `special-mode` buffers and Doom popups. `esc` cancels or dismisses any transient surface (prompts, pickers, menus, overlays). In the conversation, `q` applies in Normal mode outside the composer, where it is not text.
- **Groups read like leaves.** In which-key a group is written in Title Case like an action, in the group colour, with a trailing `›` and an optional dim count ("Session › 7"). Group labels never start with `+`. See [surfaces](surfaces.md#which-key).

## Leader

| Keys | Action | Status |
|---|---|---|
| `SPC SPC` | Find file in project | kept (122) |
| `:` | Commands; ⌘K is the macOS alias | kept (39) |
| `SPC ,` | File switcher: pinned, changed and recent files, then the rest of the project | shipped |
| `SPC b b` | Same switcher as `SPC ,` | kept (57) |
| `SPC 1` to `SPC 4` | Jump to pinned file 1 to 4 (⌘1 to ⌘4 on macOS). An empty slot says so in the echo area. Diverges from Doom's workspaces on `SPC 1` to `SPC 9`; which-key labels them "Pinned" | shipped (186 to 189, were tabs; `SPC 5` to `SPC 9` are unbound) |
| `SPC ;` | Eval | shipped; replaces ⌥: (331), which is gone |
| `SPC c x` | Diagnostics list (Doom) | shipped; was `SPC c d` (102) |
| `SPC c d` | Go to definition (Doom) | shipped; was the diagnostics list (102) |
| `SPC c g` | (retired) | shipped, retired (105); `SPC c d` is definition |
| `SPC c D` | Find references | kept (103) |
| `SPC c v` / `SPC c V` | Expand / shrink the selection by syntax node | kept |
| `SPC g g` | Git status, a magit-style buffer (Doom) | new; replaces the proposed `SPC g s`. The git extension owns `SPC g` and binds this today |
| `SPC g s` | Stage hunk (Doom), reserved for the git group | new |
| `SPC g B` | Blame for the current line or file (Doom) | new; replaces the proposed `SPC g b`. The git extension owns `SPC g`; it still binds blame on `SPC g b` |
| `SPC g b` | Switch branch (Doom), reserved for the git group | new |
| `SPC g w` / `SPC g a` | (moved to `SPC a`) | shipped, retired (203, 204) |
| `SPC s u` | Edit timeline, the undo history including Minga's steps (Doom) | shipped; opens today's timeline of Minga's edits; your own steps do not join it yet |
| `SPC s i` | Document symbols (Doom imenu) | shipped; was `SPC s j` (46) and `SPC c j` (107) |
| `SPC s j` | Jump list (Doom) | shipped; was document symbols (46) |
| `SPC c j` | (retired; duplicate of document symbols) | shipped, retired (107) |
| `SPC s q` | Quickfix group: open the list (`:copen`), with `:cdo` / `:cfdo` listed as hints in which-key | new |
| `SPC h a` | Apropos (Doom): search commands, options, and supported operations | shipped |
| `SPC !` then a letter | Run an action on the newest error card: the card shows each action as a button with its key (`SPC ! r` Retry, `SPC ! o` Show output). The card's own action list decides what each letter does, as the approval card's does, so one prefix serves every card and a letter the card does not show does nothing. A click on a button acts on its own card. `esc` still dismisses | new (#5792); `SPC !` is free in `defaults.ex` |
| `SPC h m` | Inspect modeline: read complete facts and their keys, select with Tab and activate with Enter in the focused hover, even in Visual mode | shipped |
| `SPC o s` | Find a registered sidebar; selecting the active one closes it | shipped |
| `SPC o t` | Toggle the terminal drawer (Doom) | new |
| `SPC o T` | New terminal in the current window (Doom) | new |
| `SPC p h` | Project home (`*home*`) from anywhere | shipped |
| `SPC p n` | New project (dialog to create, initialize, register, and open a project) | shipped (#6101) |
| `SPC p t` | Project trust drawer (`:trust`): inspect project config, MCP servers, plugins, instructions, and skills before trusting | shipped (#4340) |
| `SPC q n` | Start fresh instead of the restored session: closes the restored files and opens the project home | shipped |
| `SPC q u` | Unsaved text: list the text kept after a crash that no start recovered, to recover or discard it | shipped (#4257) |
| `SPC f o` | Open a remote file | shipped; was `SPC a o` (161) |
| `SPC b P`, `SPC b <`, `SPC b >` | (tabs are gone) | shipped, retired (69, 70, 71) |
| `SPC b D`, `SPC b K` | Close other buffers / close all buffers | shipped (63, 64; were described as tabs) |

## Leader `SPC a` (Agent)

Global agent keys stay flat under `SPC a` with `SPC a x` for buffer context. Switching between live, saved, and archived agents takes two keys (`SPC a a` or `SPC '`). Conversation-local actions live under `SPC m` when the Agent scope is active.

```
SPC a  Agent
  a  Sessions           l  Agents                 t  New background agent
  i  Inspect subagent   s  Stop                   n  New agent
  v  Agent split        ?  Ask about this         e  Rewrite selection
  r  Review changes     y  Keep change            d  Reject change
  u  Reject all…        x  Context ›              W  Why this line
  A  Code autobiography
```

| Keys | Action | Status |
|---|---|---|
| `SPC a a` / `SPC '` | Switch between live, saved, and archived sessions (`Sessions` switcher) | shipped (#5994), renamed (#6187) |
| `SPC a l` | Toggle and focus the left `Sessions` sidebar (`StructuredList` sidebar) | target (#6186 / #6189); replaces `*minga-tasks*` drawer on GUI |
| `SPC a n` | New agent: start a new, empty agent with the composer focused | shipped (#5293); was "New conversation" |
| `SPC a ]` / `SPC a [` | Next or previous agent, in the order they were opened | shipped (#5335) |
| `SPC a t` | New background agent (the minibuffer prompt, also from a Visual selection) | shipped (#5293); was `SPC a n` ("New task") |
| `SPC a s` | Stop; ⌘. on macOS, ⌥. in CUA on Linux and terminals | kept (141) |
| `SPC a u` | Reject all of an agent's changes, after "y/n" | kept key (166), now confirms |
| `SPC a v` | Agent split; from a window with no file (the project home), the agent fills the window | kept (140); was "Conversation split" |
| `SPC a i` | Inspect an agent or subagent in a split | shipped |
| `SPC a y` | Keep Minga's change at the cursor or in the selection (`⌘↩` on macOS, `⌃↩` in terminals and on Linux) | shipped; replaces the proposed `SPC g k` |
| `SPC a d` | Reject Minga's change at the cursor or in the selection (`⌘⌫` on macOS, `⌃⌫` in terminals and on Linux) | shipped; replaces the proposed `SPC g r`; mirrors `y` / `n` in review |
| `SPC a ?` | Ask about the line or selection | kept (145) |
| `SPC a r` | Review Minga's live changes in the agent review buffer | shipped |
| `SPC a w` | Watch Minga: a split that follows Minga's edits and shows Minga's commands in `*run*` | new |
| `SPC a e` | Rewrite selection inline | kept (146) |
| `SPC a W` | Why is this line like this? | shipped; was `SPC g w` (203) |
| `SPC a A` | Code autobiography | shipped; was `SPC g a` (204) |
| `SPC a h` | Remote hosts drawer (`*minga-hosts*`), with live host count in which-key | new (#5334); freed when Resume moved to `SPC a a` / `SPC '` |
| `SPC a p` / `SPC a P` | (retired; approved edits are live, [ADR-0012](../adr/0012-live-edits.md)) | retired (#4720) |
| `SPC a Q` | (answer a question; answered from the agents drawer row) | shipped, retired (164) |
| `SPC a o` | (moved to `SPC f o`) | shipped, retired (161) |

**What `SPC a s` stops.** One turn, never several, from any buffer:

1. the agent in front;
2. with a file in front, the agent shown last, which is the one the file's modeline speaks for;
3. otherwise the only agent that is working.

With several agents working and none of them shown last, Stop stops nothing and says so in one line. A specific agent is stopped from its row in the agents drawer (`x`). With an agent in front, Stop acts on that agent only, so it does nothing while that agent is not working. With nothing working, Stop does nothing and says nothing.

The modeline answers a stop of the agent it speaks for: it reads "Minga stopped". When Stop ends another agent (rule 3, with a different agent or none shown last), nothing in view changes, so the echo area names what was stopped by its goal: "Stopped: Write the report".

**`SPC a x` Context ›**

| Keys | Action | Status |
|---|---|---|
| `SPC a x b` | Attach this buffer | shipped; was `SPC a b` (155) |
| `SPC a x f` | Attach a project file | shipped; was `SPC a F` (156) |
| `SPC a x d` | Attach this file's diagnostics | shipped; was `SPC a D` (157) |
| `SPC a x l` | List draft attachments | shipped; was `SPC a j` (153) |

**`SPC m` Agent › (active in the `:agent` scope)**

`SPC m` resolves the active scope's localleader bindings before falling back to filetype bindings. Inside an active Agent chat, which-key labels `SPC m` as **Agent** with these conversation-local commands:

| Keys | Action | Status |
|---|---|---|
| `SPC m m` | Pick the model | shipped (#5994) |
| `SPC m t` | Pick the thinking level | shipped (#5994) |
| `SPC m r` | Rename agent | shipped (#5994) |
| `SPC m a` | Archive or unarchive the current saved session | shipped (#5994) |
| `SPC m p` | Move the current chat into a new or existing project | shipped (#5995) |
| `SPC m k` | Inspect the checklist | shipped (#5994) |
| `SPC m q` | Focus `*minga-queue*` inside the agent view | shipped (#5994) |
| `SPC m h` | Read retained messages | shipped (#5994) |
| `SPC m l` | Pick where the agent runs | shipped (#5994) |
| `SPC m u` | Inspect session usage, cost, and context budget | shipped |
| `SPC m x` | Stop the agent | shipped (#5994) |

## In a file

| Keys | Action | Status |
|---|---|---|
| `⌘↩` / `⌘⌫` (`⌃↩` / `⌃⌫` in terminals and on Linux) | Keep / reject Minga's change at the cursor or in the selection, from any editing mode | shipped; aliases `SPC a y` / `SPC a d` |
| `]h` / `[h` | Next / previous pending Minga change in the file | Replaces the virtual timeline motion; counts skip distinct region heads |
| `ih` / `ah` | Text object: one Minga change, inner or with context | new |
| `vah SPC a y` | Keep every pending change touched by the selection | applies whole units, even when a selected unit also has a region elsewhere in the file |
| `.` | Repeat the last successful file Keep or Reject at a fresh cursor position | a Normal-mode count overrides the recorded count; an exact blocked-undo notice still handles its own actions |
| `:'<,'>Minga keep` | Keep a range; `:%Minga reject` rejects a whole file | new |
| `]e` / `[e` | Next / previous diagnostic (Doom next-error) | shipped; was `]d` / `[d` |
| `]d` / `[d` | Next / previous Git hunk (Doom diff-hl) | GitExtended only, in files and GitExtended diffs |
| `]c` / `[c` | Alias for `]d` / `[d`; also next / previous change when Diff Review has focus | GitExtended owns the Git hunk aliases; Diff Review has its own keys |
| `]x` / `[x` | Next / previous merge conflict | GitExtended only |
| `]n` / `[n` | Next / previous syntax node (sibling); `SPC c v` / `SPC c V` expand and shrink | shipped; ⌥j / ⌥k alias `]n` / `[n` and ⌥h / ⌥l alias `SPC c v` / `SPC c V`, which use the language server's selection ranges and fall back to the syntax tree without one |
| `g.` | Act menu on whatever is under the cursor | changed (`normal_prefixes.ex:27`, was "Code actions"); code actions are part of the act menu |
| `K` | Hover; `K` again focuses it | kept |
| `⌃O` / `⌃I` | Back / forward in the jump list (⌘[ / ⌘] on macOS; Tab is ⌃I, as in Vim) | shipped; replaces the proposed ⌃⌘← / ⌃⌘→ |
| `u`, ⌘Z | Undo your own edits only | shipped (#4048); Minga's edits never enter your undo, and an undo that would cross text Minga later rewrote does nothing |
| `gt` / `gT` | (tabs are gone) | shipped, retired |

`SPC .` stays Doom's "find file in this directory"; the act menu lives on `g.` in Normal mode and `⌃.` wherever you type.

## Act menu

| Keys | Action |
|---|---|
| `g.` | Open on the thing under the cursor (Normal mode, special buffers) |
| `⌃.` | Open from Insert mode, the composer, the terminal and pickers |
| Right-click | Open on the thing under the pointer |
| Letter on the left of a row | Run it from inside the menu |
| Typing | Filter |
| `↩` | Run the preselected (most likely) action |
| `esc` | Close |

Each row shows two keys: the letter that works inside the menu, and on the right the key that runs the action without the menu.

## `*minga-review*`

| Keys | Action |
|---|---|
| `y` | Keep the change under the cursor |
| `n` | Reject it |
| `s` | Skip to the next pending file stop |
| `=` | Toggle the inline diff |
| `Y` | Keep all, after "Keep all 3 changes? y/n" |
| `]h` / `[h` | Next / previous change |
| `] F` | Browse all changed files in the current conversation |
| `↩` | Jump to the change in its file, reply to Minga once all changes are decided, or run the selected empty-state action |
| `j` / `↓`, `k` / `↑` | Step between review rows (or between Show agents and New background agent in an empty review) |
| `q` | Close |
| `Esc` | Dismiss the inline diff if it is open, otherwise close the review |

## `*minga-tasks*` (Agents)

| Keys | Action | Rows |
|---|---|---|
| `j` / `k` | Move | all |
| `/` | Filter by goal, file or state (Enter applies; esc clears the applied filter) | list |
| `↩` | Open: the agent, or the review for done rows | all |
| `c` | New background agent (create, as in magit) | all |
| `y` `a` `t` `n` | Allow once, always for this session, this turn, deny | needs-you |
| `l` | Trust the shell command's rule for this session, when the card offers one (`a` then saves the rule for the project) | needs-you |
| `=` | Show the diff of the request | needs-you |
| `r` | Retry now | a local waiting agent with a turn to stop |
| `r` | Retry | a failed start that can be retried |
| `r` | Continue | a local stopped agent |
| `o` | Output and log | all |
| `i` | Inspect in a split | all |
| `x` | Stop the agent, after confirming | working |
| `q` | Close | all |

`n` means deny on a needs-you row, so a new background agent is `c`. The approval keys are the same in the agent view (`MingaEditor.Input.ToolApproval`): `y` or Enter allow once, `a` session, `t` turn, `n` deny. A shell rule card offers `y`, `l` Trust like this (the rule for the session), `a` Always for this project and `n`; the card's own action list decides what each key does, so a key the card does not show does nothing. `esc` at any approval defers: the request stays pending and answerable from the agent view and the drawer.

## Agent output (`o` on a row)

| Keys | Action |
|---|---|
| `]]` / `[[` | Next / previous failure |
| `j` / `k` | Scroll the retained result |
| `↩` on a `file:line` | Open the file at that line |
| `r` | Retry or continue the agent when offered |
| `f` | Ask Minga to fix it, with the output attached |
| `q` | Close |

The Agents output record names the exact local reference selected by the current scroll position. Enter and its pointer control open that offer inside Minga, independent of terminal hyperlink support. The complete command-stream matcher belongs to Runs S1 (#4389).

`]]` / `[[` mean "next block in a read-only buffer" here, as they do for command blocks in the terminal and siblings in the subagent peek.

## Quit prompt

| Keys | Action |
|---|---|
| `s` | Save all and quit |
| `d` | Discard your unsaved edits and quit (Minga's unreviewed changes are kept) |
| `esc` | Cancel |

## Subagent peek

| Keys | Action | Status |
|---|---|---|
| `]]` / `[[` | Next / previous sibling subagent | changed; replaces the proposed `]t` / `[t`, which keep "next class/module" (`normal_prefixes.ex:54`) |
| `za` | Fold or unfold the Brief | |
| `i` | Message this subagent | |
| `q` | Close | |

## Live prompts

Every picker (find file, project search, the switcher) and every minibuffer prompt (new background agent, rename, the command line) shares these keys. They live in the `:picker` and `:prompt` keymap scopes (`lib/minga/keymap/prompt_keys.ex`), so which-key, user overrides and the grammar test see them. Typing always edits the query.

| Keys | Action | Status |
|---|---|---|
| `⌃J` / `⌃K`, `↓` / `↑` | Move through the list | shipped; `⌃N` / `⌃P` retired |
| `↩` | Run the highlighted row, or submit the prompt | kept |
| `esc` | Close | kept; `⌃G` retired |
| `Tab` | Complete | kept |
| `PageDown` / `PageUp` | Page through a picker | shipped; replaces `⌃V` / `⌥V` |
| `⌃V` | Open the highlighted file in a vertical split (the switcher; file pickers follow when files stop opening tabs, #4063) | shipped; was page down |
| `⌃.` | Act menu on the highlighted row | shipped; replaces `⌃O` |
| `⌃D` | (delete moves into the act menu) | retired |
| `⌃A` `⌃E` `⌃H` `⌃W` `⌃U` | Line start, line end, delete a character, delete a word, delete to the start | shipped; text editing, never bindings |
| `⌃K` | Move up where there is a list; delete to the end of the line in a prompt without one | shipped |
| `⌃T` | Pin or unpin the highlighted file (the switcher and Find file) | shipped |
| `⌃Q` | Send file or location matches to Quickfix | shipped |

When nothing matches, the picker says so and offers its next steps as rows in the list (see [surfaces.md](surfaces.md#empty-states-and-notices-with-actions)): move to one with `⌃J` / `⌃K` and run it with `↩`, or click it. Typing keeps editing the query. A picker with nothing to filter at all (no projects yet, no extensions installed) takes no text, so it is a list like a special buffer: `j` / `k` move, `↩` runs, and `esc` closes it like any transient picker (`q` also closes it, as in a special buffer, but the footer teaches `esc`).

## File switcher

`SPC ,` opens the switcher.

| Keys | Action |
|---|---|
| `↩` | Open; on a query with no match, the first row offers to create the file |
| `⌃V` | Open in a split |
| `⌃T` | Pin or unpin |
| `⌃J` / `⌃K` | Move |
| `⌃.` | Act menu on the highlighted row: open all matches, export to a buffer, and more |
| `esc` | Close |

`Tab` only completes. There is no marking; bulk work uses "Open all N matches" or "Export to a buffer" from the act menu, then Vim selection in that buffer. `q` or `esc` closes the result list.

## Project search (`SPC s p`)

| Keys | Action |
|---|---|
| Typing | Edits the query; ripgrep flags go after `--` (`limit_lable -- -uu`), as in Doom's consult-ripgrep |
| `⌃J` / `⌃K` | Move through results, or through the next-step rows when nothing matches |
| `↩` | Open the result, or run the next-step row ("Search ignored files too  -- -u") |
| `⌃Q` | Send the results to quickfix |
| `esc` | Close |

## Quickfix (`SPC s q`)

| Keys | Action |
|---|---|
| `j` / `k` | Move the highlight |
| `↩` | Jump to the item; the drawer stays open |
| `]q` / `[q` | Next / previous item, also after the drawer closes |
| `g.` | Act menu on the selected item: Open (`↩`), Open in split, Ask Minga about this, Copy `file:line` (also on right-click) |
| `:cdo` / `:cfdo` | Run a command on every item or file (hints in which-key) |
| `q`, `esc` | Close |
| `⌃W j` | From the file, return to the drawer after a jump, as in Vim |

## Bottom drawer act menus (`g.` / right-click)

Pressing `g.` on the selected row or right-clicking any row in a bottom drawer opens the shared act menu for that row. Pressing `g.` or right-clicking an empty drawer or section header does nothing.

| Drawer | Opening key | Act menu actions |
|---|---|---|
| Diagnostics (`SPC c x`) | `g.` / right-click | Open (`↩`), Open in split, Fix… (when an LSP client advertises `codeActionProvider`), Ask Minga to fix, Copy message, Copy `file:line` |
| Quickfix (`SPC s q`) | `g.` / right-click | Open (`↩`), Open in split, Ask Minga about this, Copy `file:line` |
| Extensions (`SPC h e l`) | `g.` / right-click | Show output (when install output is available, `o`), Retry install (when failed, `r`), Check for updates (when installed), Open config (`e`) |
| Messages / Output (`SPC b m`, `SPC b W`) | `g.` / right-click | Copy message (`↩`), Filter by `<source>` (when the row has a source) |

## Bare keys in other special buffers

Special buffers (git status, the file tree, blame) follow the same rule as Minga's: single letters act there because they are not text.

| Buffer | Keys | Action |
|---|---|---|
| Git status | `L` | Local Git log (if registered) |
| Git status | `B` | Blame line (if registered) |
| Git status | `e` | Edit config |
| Git status | `l` | Pull updates, never local Git log |
| Git status | `f` | Fetch updates (also when synchronized) |
| Git status | `P` | Push to remote |
| Git status | `q` | Close |
| File tree | `a` / `A` | New file / new folder (the dired convention) |
| File tree | `q` | Close |
| Blame (`SPC g B`) | `K` | Detail: commit, or Minga's task and review state |
| Blame | `↩` | On a Minga line, open that task's conversation; on a commit line, open the commit |
| Blame | `SPC g B`, `q` | Close |

## Conversation transcript

| Keys | Action |
|---|---|
| `j` / `k` | Move keyboard focus to the next / previous conversation item (user prompt, activity rail, Minga reply, fenced code block) and scroll it into view |
| `gg` / `G` | Focus the first / last conversation item and scroll to top / bottom |
| `⌃D` / `⌃U` | Page down / up ten lines and clear focus while paging |
| `za` | Expand or fold the focused activity rail |
| `zA` | Expand or collapse every tool call and thinking block |
| `↩` | Expand or fold a focused activity rail; otherwise focus the composer |
| `y` / `Y` | Copy the focused code block (or first block of a focused reply) / copy the focused message |
| `ga` / `gp` | Apply the focused code block / pin or unpin the focused message |
| `gf` | Choose a verified completed edit step and open its exact local file |
| `go` | Open the retained output of the focused step, or choose a completed run from the output picker (**View output** on a card opens that run directly) |
| `i`, `a`, `A` | Focus the composer and clear transcript focus |

## Composer

The composer is a buffer with Vim editing that opens in Insert when `SPC a v` opens the conversation. It sends like a chat input with Claude Code's keys: `↩` sends from Insert as well as Normal, and while Minga works it queues the draft for after the turn rather than interrupting; a second `↩` on the emptied composer interrupts the current turn and sends the first queued message immediately. `⌃↩` sends the draft now in one step. Desktop shortcuts (CUA) use the same `↩` and `⌃↩`. Vim editing is a layer over sending, not a reason for `↩` to add a line. A terminal without the Kitty keyboard protocol sends `⌃↩` as `↩`, which queues, so the key that degrades never interrupts. `set :chat_enter_sends, false` restores the #4055 keys: `↩` in Insert is a newline, `⌥↩` queues, and Normal-mode `↩` or ⌘↩ sends and steers.

| Keys | Action | Status |
|---|---|---|
| `↩` in Insert or Normal, ⌘↩ | Send; queues the next message while Minga works | shipped (#5242); `↩` in Insert was newline and Normal `↩` steered (#4055) |
| `↑` / `↓` (`⌃P` / `⌃N` in Vim Insert) | Move within the draft. At its top or bottom, step through earlier prompts; after the newest, return to the unsent draft | #6756 |
| `↩` on an empty composer while a message waits | Interrupt the current turn and send the first queued message immediately. The hint reads "↩ send queued now" | shipped (#5433) |
| `⌃↩` in Insert, and with desktop shortcuts | Send now: Minga reads the draft after its current step. Hinted only where the frontend can send it | shipped (#5242); hinted "steer" until #5433; desktop shortcuts new (#5433) |
| `⌃X ⌃S` in Insert | Send now from any terminal, as in Claude Code; the hint names it where `⌃↩` arrives as `↩` | shipped (#5242) |
| `⌥↩` in Insert | Newline (`⇧↩` and `⌃J` too) | shipped (#5242); was queue (#4055) |
| `⌘.` | Stop; the queue is kept (`SPC a s` in Vim, `⌥.` in CUA on Linux and terminals) | shipped (#4055) |
| `esc` in Normal | Leave the composer into transcript item navigation (focusing the latest item when pinned, or the visible item when scrolled up); `q` closes the split | updated (#6008) |
| `q` in Normal | Vim's macro key, as in any buffer | changed (#4055); was "leave the composer" |
| `⌃U`, `⌃W` and the other readline keys in Insert | Edit the line, as in every prompt | shipped (#4055) |
| Paste of image file paths (`⌘V`, or a drop on a terminal) | Attach each image as a numbered marker, `󰋩 [Image 1]`, at the cursor; in Normal mode after it | new (#5296) |
| `h` `l` `x` `d` `c` `y` `v` `u` `p` on a marker | Move over, delete, change, yank, select, undo and put the image as one character | new (#5296) |
| Drop of image files or raw image data on the conversation (macOS and Linux GTK) | Attach each image at the drop point, or at the composer's cursor when dropped on the transcript | shipped (#5297, #5300) |
| Click on a marker; click its × (macOS and Linux GTK); right-click; drag | Open the image in the default image app; remove it; Act menu with Open image and Remove image; move it in the composer | shipped (#5297, #5300) |
| `K` on a marker in composer Normal mode (macOS and Linux GTK) | Open the focused image preview popover (`↩` opens, `x` removes, `esc` dismisses) | shipped (#5298, #5300) |
| ⌥↑ | (dequeue moves into the queue buffer) | retired (#4055) |
| `⌃D` / `⌃U` while typing | (`⌃U` deletes to line start; scroll from Normal mode) | retired (#4055) |
| `⌃L` / `⌃S` / `⌃Q` | (clear, save and close live on `SPC a n`, `SPC f s` and `SPC a v` or `q`) | retired (#4055) |

## Question card

When Minga asks a question, the card above the composer takes keys whenever the conversation has focus and the composer does not ([surfaces](surfaces.md#questions)). It is an overlay context, like Diff Review: while it has focus, its keys replace the transcript's (`j` / `k` move between options instead of scrolling, digits choose instead of counting, `Tab` moves between questions instead of opening Review). All are new.

| Keys | Action |
|---|---|
| `1` to `9` | Choose that option. With one single-choice question, choosing sends; with several questions, it records the answer and moves to the next unanswered one; in a multi-select question, it ticks |
| `j` / `k`, `↓` / `↑` | Move the highlight; the typed answer is the last row |
| `↩` | Choose the highlighted option; in a multi-select question, confirm the ticks (send with one question, move on with several); on Submit, send. The card opens on the recommended option when Minga marked one, so `↩` right away takes it; it is still your key press, never an automatic answer |
| `space` | Tick or untick the highlighted option (multi-select) |
| `i` | Type an answer (the field's number does the same) |
| `Tab` / `⇧Tab` | Next / previous question, then Submit (several questions only) |
| `⌘↩` | Send every answer from anywhere in the card, the macOS alias of `↩` on Submit, as in the composer |
| `n` | Don't answer: Minga is told you declined and carries on |
| `esc` | Later: focus goes to the composer; the question stays pending in the modeline and the agents drawer |
| `q` | Close the conversation and return to the file; the question stays pending |

In the typed answer, typing edits and the readline keys work as in every prompt; `↩` keeps the answer (and sends it with one question), `esc` returns to the options and keeps the text, and `Tab` / `⇧Tab` still move between questions. `y` is not bound: a question is not a yes or no, so the yes and no keys stay with approvals, except `n`, which declines here as it denies there.

## Queue (`*minga-queue*`)

`SPC m q` focuses the queue inside the conversation. Each row is one complete message, not editable text.

| Keys | Action |
|---|---|
| `j` / `k`, Down / Up | Select the next / previous waiting message |
| `s` | Interrupt the current turn and send the selected queued message immediately (each row's ↑ button does the same) |
| `dd` | Remove the selected message so it will not be sent (each row's × button does the same) |
| `p` / `P` | Put the newest removed message back after / before the selected message in its own queue |
| `↩` | Recall the selected message to the local composer, or edit it in a separate buffer on a remote Session (each row's pencil button does the same). With nothing queued or removed, focus the composer |
| `q` | Leave queue focus and return to the composer or transcript |
| `esc` | Cancel a partial sequence. It does not close this special buffer |

## Diff Review

While Diff Review has focus in the Agent view, its keys replace the Agent keys underneath. For live edits, use the task review buffer or review the marked text in the file.

| Keys (Vim) | Keys (CUA) | Action |
|---|---|---|
| `]c` / `[c` | `⌥↓` / `⌥↑` | Next / previous hunk |
| `y` | `⌘↩`, `⌃↩` | Keep the hunk |
| `x` | `⌘⌫`, `⌃⌫` | Reject the hunk |
| `Y` | `⇧⌘↩`, `⌃⇧↩` | Keep every hunk |
| `X` | `⇧⌘⌫`, `⌃⇧⌫` | Reject every hunk |

The CUA chords are an allow-list for the review only, each tied to its exact command; they are not CUA conventions anywhere else. ⌘↩ keeps and ⌘⌫ undoes a change in Cursor and in VS Code agent edits, so CUA users already know them, and ⇧ widens either to every hunk. A terminal cannot send ⌘, so each ⌘ chord has a ⌃ twin. ⌥↓ and ⌥↑ step through hunks without typing text. Rule 6 still applies, which is why F7 is not bound. The allow-list lives in `test/support/key_grammar.ex` with the guard's other allow-lists; see [ADR-0007](../adr/0007-cua-is-a-key-profile.md#amendment-diff-review-chords-2026-11-24).

## Built-in terminal

| Keys | Action |
|---|---|
| `⌃\ ⌃N` | Leave TERMINAL mode for Normal |
| `i`, `a`, `↩` on the prompt | Back to TERMINAL |
| `]]` / `[[` | Next / previous command block |
| `ic` / `ac` | Text object: a command's output / the whole block |
| `↩` on a failed block | Menu: `f` ask Minga to fix, `yic` copy output, `r` rerun, `Q` send to quickfix (`q` always closes) |
| `↩` on a pending Minga command | Approval in the minibuffer: `y` once, `a` always, `t` this turn, `n` deny |
