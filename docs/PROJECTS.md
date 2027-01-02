# Projects

Minga automatically detects your project root when you open a file, remembers projects you've visited, and scopes file finding and search to the current project. If you've used projectile in Doom Emacs, this will feel familiar.

## How project detection works

When you open a file, Minga walks up from that file's directory looking for marker files that signal a project root. The first match wins. These markers are checked in order:

| Marker | Project type |
|--------|-------------|
| `.git` | Git repository |
| `mix.exs` | Elixir/Mix |
| `Cargo.toml` | Rust/Cargo |
| `package.json` | Node.js |
| `go.mod` | Go |
| `pyproject.toml` | Python |
| `setup.py` | Python |
| `Gemfile` | Ruby |
| `build.zig` | Zig |
| `.minga` | Manual sentinel |

The `.minga` sentinel is useful for directories that don't have a standard build tool marker. Drop an empty `.minga` file in any directory and Minga will treat it as a project root. A `.minga` directory marks a project root too: that is where a project keeps its own `AGENTS.md` and skills for Minga. The one place it does not count is a folder too broad to be a project (your home directory, `/`, the top of a mounted volume), because Minga keeps its own data in a `.minga` directory in your home directory.

Once detected, the project root is stored for the current session and used to scope file finding (`SPC p f`, `SPC f f`) and project search (`SPC s p`, `SPC /`).

## Where Minga works when there is no project

Not every file lives in a project. A note in a scratch folder, a config file, a script on the desktop: none of them has a marker above it. When you start a conversation, Minga picks one folder to read, search, edit and run commands in, in this order:

1. The detected project, if there is one.
2. The folder you opened the editor on.
3. The folder of the file you started from.
4. An isolated per-conversation scratch workspace under `Minga.UserPaths.data_dir()/scratch/<session_id>` (mode `0o700`).

When a conversation starts in a loose folder, it says where it landed: "Minga is working in ~/notes. No project was detected there." When it starts in a scratch workspace (for example from `*home*`, a Finder/Dock launch, or `$HOME`), it says: "Minga is working in a scratch folder. Move it to a project anytime with SPC m p." File reads, writes, and sandboxed shell commands work inside that scratch directory, while project config (`.minga.exs`, `.minga/plugins`, `.minga/mcp.json`), instructions, and folder MCP servers stay off until the conversation moves into a real project or folder.

Minga still never falls back to the directory the editor process happened to start in (such as `/` on Finder or Dock launch) and never uses your home directory (`$HOME`), a folder above it, `/`, or the top of a mounted volume as a workspace root, unless it is under version control. Minga never loads `.minga.exs` or `.minga/mcp.json` from `$HOME` or `/`. Another name for the same broad place does not get around this: the folder is compared by its real canonical path and directory identity, so a symlink, a different case, or a second mount of the same volume is just as broad.

Closing an unused chat whose scratch directory is empty removes that empty directory automatically.

### Creating a new project

Run `:project_new` from the command palette and enter a path (such as `~/code/my-new-app`). If the directory does not yet exist, Minga creates it (`mkdir_p`), runs `git init`, adds it to known projects, and activates it as the editor's active project. Paths that are too broad (`~`, `/`, volume roots), relative, or point to an existing file are refused.

### Moving a chat into a project

From inside any idle conversation with no unreviewed diffs, press `SPC m p` (or run `:agent_move_to_project`) to pick an existing project/folder or enter a brand-new directory path. Minga moves the conversation in place:

- The full conversation history stays intact and a single system notice announces the new working folder.
- Folder-scoped provider state (sandbox root, project instructions, skills, and folder MCP servers) rebinds to the target directory.
- If the destination directory does not yet exist, Minga creates it, runs `git init`, registers it in known projects, and activates it in the editor.
- If moving out of an empty scratch workspace, Minga removes the empty scratch directory without prompting.
- If moving out of a non-empty scratch workspace, Minga asks once (`y/n`) whether to move the scratch files into the target directory. If any filename already exists in the target, Minga refuses without overwriting and names the colliding path.

Moving is refused with one clear message when:

- A turn is actively running: "Stop the current turn before moving this chat."
- The chat has unreviewed edits in its current project: "Keep or reject pending changes in `<project>` before moving this chat."

Inside a scratch or local chat, the agent also has an approval-gated `move_to_project` builtin tool that proposes a destination path. The approval card shows the resolved canonical target path (and whether it will be created). After approval, it runs the exact same validation, confirmation prompt, directory creation, `git init`, and project activation flow as `SPC m p`.

A marker does not make a too-broad folder acceptable to Minga's Agent, with one exception: version control. If your home directory is a Git repository (a dotfiles setup, for example), it is a project and the Agent works in it, because the whole tree really is one project. A stray `package.json`, a `mix.exs` or a `.minga` file in your home directory is not that kind of evidence, and the Agent still says the folder is too broad. The file tree and project search are not affected: they follow the detected project as before.

### The same rule for project config

A project's own configuration (`.minga.exs`, `.minga/plugins`, `.minga/mcp.json`), project `AGENTS.md` instructions, project skills (`.agents/skills`, `.minga/skills`), and `.minga/permissions.local.toml` also require your explicit trust before Minga runs or loads them, recorded by canonical root and SHA-256 content hash in your user data directory (`:trust` or `SPC p t` to inspect and allow, `:untrust` to revoke). A folder that is too broad never loads any config unless it is under version control. [Configuration](CONFIGURATION.md#which-project-config-is-loaded) has the details, including what a start without a terminal does.

### A conversation keeps its folder

The folder is part of the conversation, not of the editor window. A saved conversation records it. When you restore a saved project or folder conversation while that folder is the one you have open, it picks up where it left off.

A saved scratch conversation remains writable and resumable through `SPC a a` / `SPC '` even when the editor is on `*home*` or has another project open, as long as its scratch directory still exists.

You can move a writable conversation explicitly with `SPC m p` (or `:agent_move_to_project`), which updates the conversation's folder, rebinds provider state, and appends a transition notice. Restoring a saved project or folder conversation somewhere else never moves it silently: you can read it, and it tells you where it belongs. "This conversation can only be read here. Start a new conversation, or restore it in ~/code/api." A notification offers **New conversation** (click it, or press the key it names). If you send a message anyway, you get the same sentence and your draft is kept.

Conversations saved before Minga recorded the folder still carry it, because the instructions they ran with were saved with them. Minga reads the folder from those saved instructions, never from your messages or from tool output, and records it from then on.

A few restored conversations cannot continue anywhere:

- **The folder is gone.** The record keeps the path, so the conversation works again once the folder is back.
- **It ran somewhere too broad.** A conversation from before these rules may have run in your home directory or in `/`. Minga does not work there any more, unless the folder is under version control.
- **Its record names no folder.** Rare: the saved instructions do not name one.

Legacy conversations saved without a folder continue only where they started without one: with nothing open, or from the same place that was too broad. When restored elsewhere, or when a saved record names no folder, they stay read-only with their existing history and explain the restriction. A tool that needs your files stops with its folder refusal without offering to start a replacement chat; writable chats can move into a project in place with `SPC m p` (`:agent_move_to_project`).

## Known projects

When you switch to a project, Minga remembers its root so you can return to it with `SPC p p`. The list survives restarts in `$XDG_CONFIG_HOME/minga/known-projects`, or `~/.config/minga/known-projects` if `XDG_CONFIG_HOME` is not set. Development builds use `known-projects-dev` in the same directory, so source launches don't change the installed editor's list.

The file is plain text, one absolute path per line. Quit Minga before editing the list by hand so a running editor can't write its old list back. Minga skips directories that no longer exist when it loads the list.

## Keybindings

All project commands live under the `SPC p` prefix. These bindings are aligned with Doom Emacs:

| Binding | Command | What it does |
|---------|---------|-------------|
| `SPC SPC` | Find file in project | Opens the file finder scoped to the current project root |
| `SPC p f` | Find file in project | Same as `SPC SPC` |
| `SPC p p` | Switch project | Shows all known projects; selecting one switches the root and opens the file finder |
| `SPC p r` | Recent files | Shows recently opened files in the current project, most recent first |
| `SPC p .` | Browse project | Opens or focuses the file tree for the current project |
| `SPC p T` | Test project | Runs the project test command if a test runner is detected |
| `SPC p i` | Invalidate cache | Clears the cached file list and rebuilds it from disk |
| `SPC p a` | Add project | Adds the current project root to the known-projects list |
| `SPC p d` | Remove project | Removes the current project root from the known-projects list |

`SPC f f` and `SPC s p` are also project-aware. They scope to the detected project root instead of the working directory.

### Open a project file from an agent

Every way of opening a file from an agent, such as `SPC p f`, `SPC f f`, `:e`, the file tree or a changed-file list, opens it in the ordinary project editor, never inside the agent view. With `SPC p f` the picker shows the directory for each result, so you can tell apart files such as `apps/api/config/settings.txt` and `apps/web/config/settings.txt`. If the file is in an ordinary editor split, Minga prefers that pane over a separate single-pane tab and keeps your unsaved changes and the other pane.

Press `SPC a v` in Normal mode from that file to return to the same agent and its unsent draft. This does not start an agent or send the draft. If the agent was closed or replaced, Minga tells you it is no longer available rather than opening another one. Press `SPC a v` again to open an agent.

Previewing or canceling the picker leaves you in the agent view, as does a file that cannot be opened. The picker opens the local file with any changes Minga already wrote. To inspect which changes belong to the agent, use [agent review](AGENTIC-KEYMAP.md#in-the-agent-review).

This picker only opens files listed for the directory project you started from. To create a file, return to the project editor and use its file finder.

## Recent files

Every file you open gets recorded in a per-project recent files list. `SPC p r` shows this list with the most recently opened file at the top. Recent files are scoped per project, so switching projects shows a different list.

By default, recent file history is persisted to `~/.config/minga/recent-files` so it survives editor restarts. The file format is tab-separated: one `root<TAB>relative_path` per line.

Two config options control this behavior:

```elixir
# In ~/.config/minga/config.exs
set :recent_files_limit, 200       # max entries per project (default: 200)
set :persist_recent_files, false   # disable writing history to disk
```

When `persist_recent_files` is `false`, recent files still work within a session (tracked in memory) but nothing is written to or read from disk. This is useful if you don't want file access history on disk for privacy or cleanliness reasons.

## File cache

Minga caches the file list for the current project so the file finder opens instantly. The cache is built in the background using `fd`, `git ls-files`, or `find` (whichever is available, in that order). It respects `.gitignore` patterns when using `fd` or `git ls-files`.

The cache rebuilds automatically when you switch projects or detect a new one. Use `SPC p i` to force a rebuild, for example after creating new files outside the editor.

## Open the file tree

Use `SPC p .` to open or focus the file tree for the current project, or `SPC o p` to show or hide it. The tree shows the project root, open and modified files, Git changes and diagnostics. See [File Tree keys](AGENTIC-KEYMAP.md#file-tree) for navigation and file operations.

## Architecture

`Minga.Project` is a GenServer in the supervision tree. It holds three things in its process state:

1. The current project root and type
2. The cached file list (populated by a background `Task`)
3. The persisted known-projects list

Project root detection is handled by `Minga.Project.Detector`, a pure module with no process state. The same detection logic is shared with the LSP subsystem (via `Minga.LSP.RootDetector`), so your language server and your file finder always agree on what the project root is.

The file cache lives in GenServer state rather than ETS. Only one consumer (the picker) reads it at a time, so a GenServer is simpler and sufficient. Cache rebuilds shell out to `fd`/`git ls-files` in a separate `Task` so the GenServer stays responsive while the rebuild is in progress.

## Nested projects

In umbrella or monorepo setups, Minga finds the *nearest* project root. If you have:

```
myapp/
  mix.exs
  apps/
    web/
      mix.exs
      lib/
        router.ex
```

Opening `router.ex` detects `apps/web/` as the project root (not `myapp/`), because that's the nearest directory containing `mix.exs`. This matches projectile's behavior.

## Differences from projectile

Minga's project system covers the core projectile workflow but doesn't implement everything:

| Feature | Status |
|---------|--------|
| Auto-detect project root | ✅ |
| Persist known projects | ✅ |
| `SPC SPC` / `SPC p f` (find file) | ✅ |
| `SPC p p` (switch project) | ✅ |
| `SPC p r` (recent files in project) | ✅ |
| `SPC p .` (browse project) | ✅ |
| `SPC p T` (test project) | ✅ |
| `SPC p i` (invalidate cache) | ✅ |
| `SPC p !` / `SPC p &` (run command in root) | Planned (needs terminal integration) |
| `SPC p c` (compile project) | Planned (needs compile abstraction) |
| `SPC p k` (kill project buffers) | Planned |
| `SPC p s` (save project buffers) | Planned |
| Per-project file cache | Current project only; switching rebuilds |
