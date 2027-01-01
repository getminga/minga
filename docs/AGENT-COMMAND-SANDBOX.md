# Agent command sandbox

When the sandbox is on, the commands the agent runs run inside an operating-system sandbox. The approval beta, which is off by default, answers "do you want the agent to do this?". The sandbox answers a different question: "even if you said yes, what is this process able to touch?". Use the sandbox to limit what commands can touch even when you have not enabled approval prompts.

Minga follows the documented behaviour of Claude Code ([sandboxing](https://code.claude.com/docs/en/sandboxing)) and Codex ([sandboxing](https://developers.openai.com/codex/concepts/sandboxing)) and adds nothing of its own to it. Setting names mirror Claude Code's.

## Turning it on

The sandbox is off by default, like Claude Code's `sandbox.enabled`. With it off, commands run with the current `:agent_tool_approval` setting, which defaults to no prompts, and you see no warning about the sandbox.

```elixir
set :agent_sandbox_enabled, true
```

Everything below describes the sandbox when it is on. There is no setting that turns confinement off for one kind of command while the sandbox is on, except `:agent_sandbox_excluded_commands`, which names specific commands to run unconfined. Excluded commands and requests to run without the sandbox follow your `:agent_tool_approval` setting, which defaults to no prompts (see [When a command needs more](#when-a-command-needs-more)).

## What is confined

Everything the native agent starts on your behalf, and every process those commands start in turn:

- the `shell` tool, in the foreground and as a background job
- the `find` and `grep` tools
- the agent's Git tools (`git_status`, `git_diff`, `git_log`, `git_stage`, `git_commit`), including the repository hooks a commit runs
- commands run by agents that another agent started

Subagents and background jobs go through the same code path as a foreground command, so they get the same sandbox. Running in a Git worktree does not grant anything extra. A worktree is just a directory, and a command in it gets the same access as a command in the main checkout, plus the one addition described under "Git" below.

## What a command can do by default

| | Default |
|---|---|
| Read | Most of the machine, credential files included (`~/.ssh`, `~/.aws` and so on). This is Claude Code's and Codex's default. Use `:agent_sandbox_deny_read` to withhold paths |
| Write | The project directory and a per-user temporary directory that `TMPDIR` points to (`$XDG_RUNTIME_DIR/minga-agent` when that is set, otherwise `minga-agent-<uid>` under the system temporary folder; Minga creates it with mode 0700 and refuses one that is not a real directory you own). Nothing else, including the rest of `/tmp` and your home directory. Extra paths come from `:agent_sandbox_allow_write` |
| Never written | Inside the project: `.git/hooks`, `.git/config`, `.git/commondir`, `.git/gitdir` and `.git/config.worktree` (also in every linked worktree's directory, submodule and nested repository), shell startup files (`.bashrc`, `.bash_profile`, `.profile`, `.zshrc`, `.zprofile`), `.gitconfig`, `.gitmodules`, `.ripgreprc`, `.vscode/`, `.idea/`, `.minga.exs`, `.minga/`, `AGENTS.md` (and subdirectory `AGENTS.md`), `.agents/skills/` (or `.agents/` when absent), and resolved symlink targets of project config, MCP, plugin, and skill sources. Outside the project: the active user configuration (`--config`, `$XDG_CONFIG_HOME`, or `~/.config/minga/config.exs`) and its companion user config files stay read-only even when inside a writable root or `write_paths`. Add more with `:agent_sandbox_deny_write` |
| Network | None. DNS lookups and connections to `localhost` fail too. On Linux a command can still listen on and connect to its own private loopback; on macOS it can't listen on `localhost` until you set `:agent_sandbox_allow_local_binding` (see below) |
| Unix sockets | None. A command can't connect to D-Bus, Docker, X11 or any other socket file. On macOS `:agent_sandbox_allow_unix_sockets` lists the ones it may; `:agent_sandbox_allow_all_unix_sockets` opens all of them on either system |
| Environment | Your environment, minus any variable whose name contains `KEY`, `SECRET` or `TOKEN` (any case) and minus the names in `:agent_sandbox_credential_env_vars`, with `RELEASE_COOKIE` removed as well. The `shell` tool also sets `PAGER`, `GIT_PAGER` and `TERM` for readable output |

The protected files are the ones where a write today becomes code that runs with your full access later: a hook, a shell startup file, your Minga configuration. They stay protected when they do not exist yet, so a command can't create a `.minga.exs` or a `.minga/mcp.json` either.

On Linux Bubblewrap can only block a missing path by mounting something on it, so **while a command runs you will see empty folders in your project** (such as `.minga.exs/`, `.bashrc/` or `.vscode/`) that were not there before, and inside `.git` an extra `commondir` file holding `.` and an empty `config.worktree`. Git ignores them and behaves the same. Minga counts the commands using each one and removes it when the last has ended; if Minga itself is killed, the next start removes what was left. A missing protected path inside a missing directory is blocked at the first missing directory. In a project with no `.git` at all, nothing is mounted for it, as in Claude Code's runtime, because a mount there would stop `git init`; so a single command that runs `git init` can also write that new repository's hooks and config, and the next command finds them protected. On macOS the profile names the paths whether or not they exist, including `hooks`, `config`, `commondir`, `gitdir` and `config.worktree` of any `.git` below the project and of any submodule directory under `.git/modules`, so nothing is created, and `git init` or `git clone` inside the project can't write the new repository's config.

`.git` itself can't be renamed, deleted or replaced, because that would let a command move the protected `hooks` and `config` aside and put its own in their place. On Linux each repository's `.git` is a mount point, and so is every directory between a writable directory and a protected, `:agent_sandbox_deny_write` or read-denied path, so none of them can be renamed or removed either. On macOS the profile refuses renaming, deleting or creating `.git` and every directory above a protected or `:agent_sandbox_deny_write` path, which includes the directory holding a nested repository and the project directory itself, so a command can't move the project into the temporary directory and edit its hooks there. Only those directories are held in place, so files and other directories beside them can still be renamed and deleted. `rm -rf .git` still deletes what Git itself writes (objects, refs, the index), as it would on Linux, but it fails at `hooks`, `config` and `.git`, and a command could delete any other file in the project the same way.

A hard link can't be used to get around either rule: on macOS `link` needs read and write access to the file it links, so `ln .git/config c` and a link to a read-denied file are refused.

On Linux a path you deny for reading is replaced by an empty directory or file, so the command sees an empty listing or "No such file or directory". On macOS the sandbox can't hide a file, only refuse it, so the command sees "Operation not permitted". Because the rule matches the path a file is reached by, a read-denied path inside a writable directory, and every directory above it, can't be renamed or deleted on macOS either; otherwise `mv secrets s2 && cat s2/key` would read it under its new name. New files can still be created inside it.

On Linux a Unix socket is refused by a seccomp filter on `socket(AF_UNIX, ...)` (the same approach as Claude Code's sandbox runtime), also for `AF_VSOCK`, and `io_uring` is refused so it can't be used to go around the filter. `socketpair()` and pipes still work, but a program that makes its own Unix socket fails with "Operation not permitted" (for example Python's `multiprocessing.Pool`, `tmux` and some language servers). The sandbox notice mentions Unix sockets, and `:agent_sandbox_allow_all_unix_sockets` is the way out. The filter can't tell sockets apart by path, so Linux ignores `:agent_sandbox_allow_unix_sockets` (Minga logs a warning once), as Claude Code's runtime does. macOS checks the path: a command can make a Unix socket and use `socketpair()`, but can connect to or create one at a path only when that path, or a directory above it, is listed. With the network allowed there is no filter. A command also can't create another user namespace, where the installed Bubblewrap supports `--disable-userns` (0.8.0 or later, not the setuid build), so it can't rearrange its own mounts.

Listening on `localhost` differs between the two systems. On Linux each command runs in its own network namespace with a private loopback, so a command can start a server on `localhost` and connect to it, and still reach nothing on your machine's loopback. macOS has no private loopback, so with the network off the profile refuses listening on `localhost` as well. That means **on macOS `mix compile` fails** in Elixir 1.18 and later, with `failed to acquire filesystem lock using TCP, reason: :eperm`, because Mix takes its compile lock over a loopback TCP socket, and so does any other tool that listens on `localhost`, such as a test suite that starts a local server. Set `:agent_sandbox_allow_local_binding` to `true` to let commands listen on `localhost` ports, as Claude Code's `allowLocalBinding` does ([sandboxing](https://code.claude.com/docs/en/sandboxing)); it is off by default there too. It allows listening and incoming connections on `localhost` only. A command still can't connect to anything on `localhost`, not even its own listener, because the macOS sandbox can't tell that apart from a service on your machine, so a test that starts a server and then connects to it still fails. When a command fails this way the sandbox notice names the setting. Linux ignores it.

A command can't type into the terminal Minga was started from (`bin/minga` or the terminal frontend) by pushing input with the `TIOCSTI` ioctl. Linux starts it in a new session with Bubblewrap's `--new-session`. On macOS Seatbelt checks that ioctl as a separate operation the profile refuses, so it fails with "Operation not permitted", while ordinary terminal use such as `stty` and writing to `/dev/tty` still works.

On macOS the command can't ask other parts of the system to act for it either. It can't reach the keychain, the clipboard or LaunchServices (so `open` fails), and `launchctl` can't start a job, because any of those would run outside the sandbox. `:agent_sandbox_allow_mach_lookup` adds specific services when a tool needs one; Linux ignores it.

For the environment, Claude Code passes yours through unchanged and Codex's `shell_environment_policy` drops names containing `KEY`, `SECRET` or `TOKEN` by default. Minga follows Codex. Variables such as `SSH_AUTH_SOCK` and `GNUPGHOME` are not matched by those words and are passed on; list any you want removed in `:agent_sandbox_credential_env_vars`.

## Settings

All of these go in your `config.exs` with `set`. Paths use Claude Code's prefixes: `/path` is absolute, `~/path` is under your home directory, and `./path` or a bare `path` is under the project. A trailing `/**` means the directory. Other wildcards are not supported, and an entry that uses one is ignored.

| Option | Meaning |
|---|---|
| `:agent_sandbox_enabled` | Turn the sandbox on. Default `false` |
| `:agent_sandbox_fail_if_unavailable` | Refuse commands when the sandbox can't start, instead of the fallback below. Default `false` |
| `:agent_sandbox_deny_read` | Paths a command can't read |
| `:agent_sandbox_allow_read` | Paths re-allowed inside a denied region |
| `:agent_sandbox_allow_write` | Extra paths a command can write |
| `:agent_sandbox_deny_write` | Paths a command can't write even inside a writable directory |
| `:agent_sandbox_allow_mach_lookup` | macOS only: extra system services a command may look up |
| `:agent_sandbox_allow_unix_sockets` | macOS only: Unix socket paths a command may connect to or create; a directory covers the sockets inside it |
| `:agent_sandbox_allow_all_unix_sockets` | Allow every Unix socket (Claude Code's `allowAllUnixSockets`) |
| `:agent_sandbox_allow_local_binding` | macOS only: let a command listen on `localhost` ports while the network is off (Claude Code's `allowLocalBinding`). Default `false`. Linux ignores it |
| `:agent_sandbox_excluded_commands` | Commands that run outside the sandbox, through approval |
| `:agent_sandbox_credential_env_vars` | Environment variable names to remove from commands |
| `:agent_allow_unsandboxed_commands` | Let a command ask to run without the sandbox (Claude Code's `allowUnsandboxedCommands`). Default `true`; `false` refuses those requests |

Claude Code also has `sandbox.credentials.files`. Its `deny` mode blocks reads of a path, which is `:agent_sandbox_deny_read`, so Minga has no second setting for it. Its `mask` mode, which swaps a credential for a placeholder, is not supported.

### Excluded commands

A command that cannot work inside the sandbox, such as `docker`, can be listed so it runs outside it:

```elixir
set :agent_sandbox_excluded_commands, ["docker *", "npm run test"]
```

Matching follows Claude Code. An entry without a wildcard matches that exact command. `docker *` matches `docker` with or without arguments. A compound command (`a && b`) is excluded only when every part is covered. A call that uses `sudo`, `eval`, `xargs`, `cd`, a command substitution, a subshell, a redirection (other than `2>&1`) or a command name from a variable stays sandboxed. Matching is on the text of the call, so a script that runs `docker` inside it does not match.

An excluded command runs unconfined. With `:agent_tool_approval` set to `:destructive`, it prompts even if it only reads, because unconfined commands are treated as destructive. With the default `:none`, it runs without an approval prompt. Exclusion is a convenience, not a security boundary.

### Git

The agent's Git tools run under the same sandbox, hooks included. A `pre-commit` hook that tries to write outside the project or use the network fails the same way a shell command would. Because reads are allowed, Git sees your own configuration (`~/.gitconfig`, `~/.config/git/` and what they include), so your identity and your signing settings carry over to agent commits.

Signing uses your own configuration. With a key file that needs no agent, it works as in your terminal: your signing key is readable like every credential file, so Git (and `ssh-keygen`, `gpg` or `gpgsm`) signs the commit inside the sandbox, and Minga does not rewrite `gpg.ssh.program`, `gpg.program` or `gpg.x509.program`. This matches Claude Code, which has no separate signing channel. If you put the key's directory under `:agent_sandbox_deny_read`, signing fails inside the sandbox, as it does in Claude Code, and the commit is not made. A repository hook can read the key too while it is readable; deny it if you do not want that.

Signing through an agent (ssh-agent, 1Password, gpg-agent, or a passphrase-protected key one of them unlocks) needs that agent's Unix socket, which the sandbox refuses by default. On macOS list the socket in `:agent_sandbox_allow_unix_sockets`; on Linux set `:agent_sandbox_allow_all_unix_sockets`.

A command can run `git status`, `git add` and `git commit` in the project. Two parts of `.git` are read-only to it: `hooks/` and `config`. Both run code the next time Git runs outside the sandbox, so a command that could edit them would be planting something that runs with your full access. The cost is that `git config` and `git remote add` fail inside the sandbox. Run those yourself.

If the project is a linked Git worktree, its objects and refs live in the main repository's `.git` directory. As Claude Code does ([sandboxing](https://code.claude.com/docs/en/sandboxing)), the sandbox makes that whole shared directory writable, so commands such as `git commit`, `git branch -d`, `git pack-refs` and `git gc` work, while writes to `hooks/` and `config` inside it stay denied. Because `config` is read-only, `git branch -d` deletes the branch and then prints `could not write config file`; that is harmless unless the branch had settings of its own, which stay behind. Minga also keeps `commondir`, `gitdir` and `config.worktree` read-only there and in every worktree's directory, including the sibling worktrees', because Git follows them to find configuration and hooks. The main checkout's files stay read-only. The shared directory is the only thing the sandbox grants because of where a project lives, and it is listed in the scope the sandbox reports.

Minga works out where a repository's Git data lives by running `git rev-parse` outside the sandbox, not by reading `.git` in the project, because a command can rewrite that file. It remembers the answer until `.git` changes. A `.git` file that names `/`, your home directory or a parent of the project, or a linked worktree that its main repository doesn't list, grants nothing, and the `.git` file itself stays read-only. So `echo 'gitdir: /' > .git` can't turn into write access to the whole disk. A repository that a command creates mid-session (`git init`) gets its protection on the next command. Nested repositories are looked for three directories down, everywhere but `node_modules`, for a limited time (see below). On Linux, Bubblewrap accepts at most 9000 arguments, about 3000 mounts, and each repository inside the project takes several; a project past that has its commands refused with that reason rather than run with less protection.

**Known limit, shared with Claude Code: a nested `.git` can be pointed elsewhere.** A command can create a `sub/.git` file that names a Git directory the command wrote itself, or make a directory that Git would treat as a bare repository (`HEAD`, `objects`, `refs` and a `config` of its own). Nothing protects a repository that did not exist when the command started, so a later Git command you run yourself in that directory, outside the sandbox, uses that configuration. Claude Code's sandbox runtime denies a `.git` file only for the working directory itself and not below it, because Git rewrites those during submodule checkouts (see the comment in `linuxGetCwdMandatoryDenyPaths`, `src/sandbox/linux-sandbox-utils.ts`). Minga does keep a nested `.git` file it finds read-only from the next command on, but that does not undo what it already points at. Look at a repository an agent created before you run Git in it.

**The search for nested repositories stops after 10 seconds.** What it had not reached by then is not protected, and Minga logs a warning naming the project.

## What you see when something is blocked

A command that fails because of the sandbox ends with a line like this. The same notice is added to the error of a failed `find` or `grep`, and of a Git tool whose command or hook was blocked:

```
[exit code: 1]
[sandbox: this command exited nonzero and its output shows "Read-only file system". It may have tried to write outside the project and its temporary directory, to read a path your sandbox settings deny, or to open a Unix socket, which the sandbox refuses unless your sandbox settings allow it. A path the sandbox denied was not modified. Anything the command did before that point was kept; nothing was rolled back.]
```

Read that last sentence literally. If a command created three files and then hit a denial, the three files are still there. Minga doesn't undo them, and it never says it did.

The sandbox reports a denial from the command's own error text, because neither Bubblewrap nor sandbox-exec reports denials separately. So the line says "may have". An ordinary failure that happens to print "Operation not permitted" can look the same. The reverse also happens: a denial whose error text the sandbox doesn't recognize gets no notice and shows only its exit code.

If the sandbox starts but fails to build for one command, that command is not run and you see "Command not run: ..." with the reason. Minga does not run it unconfined.

## When the sandbox is unavailable

"Unavailable" means Minga cannot confine a command on this machine. Minga finds out by running one real confined command when it starts (or at the first command, when the sandbox is switched on later), and remembers the answer until you restart. Until that first check has finished, a command that would run unconfined follows your `:agent_tool_approval` setting: it runs without asking by default, or prompts when the approval beta is enabled. A sandbox binary that exists but cannot start a sandbox (a container without user namespaces, an app that is itself sandboxed) counts as unavailable. A sandbox that works is never skipped.

By default Minga then follows Claude Code: it tells you once per session, in the agent panel and in `*Messages*`, that agent commands are running without the sandbox, and runs them unconfined. Commands follow your `:agent_tool_approval` setting: they run without asking by default, or prompt when the approval beta is enabled. A per-tool permission rule you wrote (`"allow"`) still covers that tool. Unconfined commands get the same environment as sandboxed ones, with credential-looking variable names removed. This only applies while `:agent_sandbox_enabled` is on; with it off there is no sandbox to be unavailable.

To refuse instead of falling back, set `:agent_sandbox_fail_if_unavailable` to `true`. Commands are then not run and you see "Command not run: ..." with the reason, without being asked to approve them first. It has no effect while the sandbox works.

- On **Linux**, install Bubblewrap (`bwrap`) from your distribution (`sudo dnf install bubblewrap`, `sudo apt install bubblewrap`). Some containers and hardened hosts disable the unprivileged user namespaces Bubblewrap needs, and the fix is on the host.
- On **macOS**, the sandbox uses `/usr/bin/sandbox-exec`, which ships with the system.
- On any other operating system there is no sandbox, so the fallback applies.

Setting `:agent_tool_approval` to `:none` only stops Minga from asking you. It does not change what a sandboxed command can access.

Plan-mode and read-only restrictions, and `PreToolUse` hook vetoes, still apply before a command starts. The sandbox is a second, independent layer behind them.

## What the sandbox does not control

The sandbox confines processes Minga starts for the agent. These sit outside it:

- **Hooks.** Your `PreToolUse` and other hook commands run as you, unconfined, because you wrote them. See [Agent hooks](HOOKS.md).
- **MCP servers.** A stdio server you configure is a program you chose to run, and it runs with your access. A remote server is a service on someone else's machine, and no local sandbox governs what it does with what you send it. See [MCP servers](MCP.md).
- **Language servers and extensions.** They start from your configuration, not from a model's command.
- **Git operations the editor runs for you**, such as the status shown in the sidebar. Only the agent's own Git tools are confined.
- **Network tools that are not commands.** `fetch_url` makes an HTTP request from Minga, not from a sandboxed process.
- **Files the agent writes through its file tools.** `write_file`, `edit_file`, `delete_file`, and `rename` are governed by approval rather than by the command sandbox, and any call touching a protected path (user config, `.minga.exs`, `.minga/mcp.json`, `.minga/plugins/`, root or directory `AGENTS.md`, `.agents/skills/`, `.minga/AGENTS.md`, `.minga/skills/`, or `.git/hooks`) always prompts per call regardless of `:agent_tool_approval`, per-tool `"allow"` rules, or session/turn trust.

**Limit of the boundary.** Protected-path prompts stop unapproved file tools and sandboxed `write_paths` requests, and the sandbox keeps protected paths read-only inside confined commands. However, once you approve an unconfined `shell` command (for example via `unconfined: true`, an excluded command, or when the sandbox is off or unavailable), that process runs with your own user permissions and can write anywhere your account can.

## What runs without asking

With the sandbox on, a `shell` command that stays inside the defaults above runs without an approval card, as Claude Code's auto-allow mode and Codex's default sandbox mode do: the sandbox, not a card, is what limits it. That covers commands that read, build and test in the project, and commands that edit project files.

An edit a shell command makes is not a Minga file edit. It has no review marks, Keep or Reject, and does not wait for you to save the buffer; when the file changes on disk, an open buffer takes the new text as an untracked change ([ADR-0012](adr/0012-live-edits.md), decision 10). The agent is told to use `write_file`, `edit_file` and `delete_file` for edits you should review, and to keep shell for running programs.

The other approval settings keep their meaning: `:agent_tool_approval` set to `:all` asks for every command, and `:destructive` prompts for commands classified as destructive. A per-tool permission for `shell` (`"ask"` or `"deny"`) still wins. Commands in `:agent_sandbox_excluded_commands` and commands that run while the sandbox is unavailable follow the same approval setting; they are not confined, but they do not prompt unless approvals are enabled. With the sandbox off, shell commands follow `:agent_tool_approval` too.

## When a command needs more

A command that needs more than the defaults asks for it in the call. When the approval beta is enabled, Minga shows a card that names the requested access and reason. With the default `:agent_tool_approval` value of `:none`, it runs without an approval prompt. The agent's `shell` tool has four arguments for this, following Claude Code's `dangerouslyDisableSandbox` and Codex's escalation request:

| Argument | Meaning |
|---|---|
| `network` | Allow network access for this command |
| `write_paths` | Extra paths this command may write, with the same prefixes as the settings above. Wildcards are refused |
| `unconfined` | Run this command without the sandbox |
| `reason` | One line saying why, shown on the card |

When approvals are enabled, the card lists what the command needs ("Network access", "Write ~/.cache/foo", or "Runs without the sandbox: it can read, write and reach anything you can") and the reason. Approving runs that one command with that access and nothing more. An extra write path works like an entry in `:agent_sandbox_allow_write` for that one command, so the protected paths and `:agent_sandbox_deny_write` still apply inside it. If a `write_paths` argument targets a protected path (or a directory containing one, such as your user config directory), the call always prompts with a single-request card naming what the protected path does and when changes take effect, and offers no reusable rule or session/turn trust.

A command that fails because the sandbox blocked it gets the notice above, which also tells the agent to call `shell` again with `network: true` or `write_paths` and a reason. That retry is the request: Minga does not rerun anything on its own. When approvals are enabled, the card for the retry starts with a line saying the sandbox blocked the command's last run. This follows Claude Code, where the model retries with the sandbox lifted, rather than Codex, which asks on the failure itself.

To refuse every request to run without the sandbox, as Claude Code's `allowUnsandboxedCommands: false` does, set:

```elixir
set :agent_allow_unsandboxed_commands, false
```

The command is then not run, and the agent is told to work within the sandbox. Requests for network or extra write paths also follow `:agent_tool_approval`; by default, they run without an approval prompt. `:agent_sandbox_excluded_commands` is unaffected.

## Trusting a kind of command

When Minga can tell what kind of command it is, the card offers a rule as well as **Allow once** (`y`) and **Deny** (`n`):

- **Trust like this** (`l`) runs commands of this kind with this access without asking, for the rest of the session. The button shows the rule, for example "Trust `gh pr` with network for this session".
- **Always for this project** (`a`) saves the same rule for this project.

A rule is a program and its subcommand (`git push`, `gh pr`, `cargo build`, `npm run test`), never its arguments, as in Codex's prefix rules, plus the access it was granted. It covers a later command only when every part of that command matches a trusted rule and the command asks for no more access than the rule allows. A command chained with `&&`, `||`, `;` or `|` needs a rule for each part, and the card offers the rules that are missing. `bash -c '...'` is looked through to the commands inside.

Minga offers no rule for a command it can't account for: one that uses `$`, backticks, redirection, a subshell, a background `&`, a glob or brace in the program or subcommand, or a runner such as `sudo`, `env`, `xargs` or `timeout`. That command gets the standard card, where **Always for this session** and **This turn** trust only that exact command.

Trust for shell commands is tied to the sandbox settings it was granted under. When any of them changes mid-session (turning the sandbox on or off, `:agent_sandbox_fail_if_unavailable`, `:agent_allow_unsandboxed_commands`, `:agent_sandbox_allow_local_binding`, the Unix socket settings or any path list above), session rules and exact-command trust for shell are dropped, so the next matching command asks again, and a card still waiting is not run if you answer it: the agent is told to ask again. Rules saved for the project stay, and are checked against the current settings every time they are used.

`/trust list` shows what is trusted, numbered, with the project's saved rules marked. `/trust revoke <number>` removes one, and `/trust clear` clears the session's trust but keeps the project's rules.

### Rules saved for a project

**Always for this project** writes the rule to `.minga/permissions.local.toml` in the project, like Claude Code's `.claude/settings.local.json`. The file is meant for you alone: when Minga creates it in a Git repository it adds it to the repository's `.git/info/exclude`, so it is never committed. Like Codex, Minga reads it only for a project whose configuration it trusts, the same check `.minga.exs` passes, and a file anyone else can write is refused. A command can't write the file, because `.minga/` is protected. You can edit or delete rules in it by hand; an entry Minga can't read is skipped, never widened.

The card offers **Always for this project** only when the project's configuration is trusted, because a rule saved anywhere else would never load.
