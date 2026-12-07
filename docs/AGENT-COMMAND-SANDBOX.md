# Agent command sandbox

When the sandbox is on, the commands the agent runs run inside an operating-system sandbox. Approval answers "do you want the agent to do this?". The sandbox answers a different question: "even if you said yes, what is this process able to touch?". You need both, because a command you approved can still start a program that posts your files to a server.

Minga follows the documented behaviour of Claude Code ([sandboxing](https://code.claude.com/docs/en/sandboxing)) and Codex ([sandboxing](https://developers.openai.com/codex/concepts/sandboxing)) and adds nothing of its own to it. Setting names mirror Claude Code's.

## Turning it on

The sandbox is off by default, like Claude Code's `sandbox.enabled`. With it off, commands run exactly as they did before the sandbox existed, with the approvals they always had, and you see no warning about the sandbox.

```elixir
set :agent_sandbox_enabled, true
```

Everything below describes the sandbox when it is on. There is no setting that turns confinement off for one kind of command while the sandbox is on, except `:agent_sandbox_excluded_commands`, which names specific commands and still asks for approval.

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
| Write | The project directory and a per-user temporary directory that `TMPDIR` points to (`minga-agent-<uid>` under the system temporary folder). Nothing else, including the rest of `/tmp` and your home directory. Extra paths come from `:agent_sandbox_allow_write` |
| Never written | Inside the project: `.git/hooks`, `.git/config`, shell startup files (`.bashrc`, `.bash_profile`, `.bash_login`, `.bash_logout`, `.profile`, `.zshrc`, `.zshenv`, `.zprofile`, `.zlogin`, `.zlogout`), `.gitconfig`, `.minga.exs` and `.minga/`. Add more with `:agent_sandbox_deny_write` |
| Network | None. DNS lookups and connections to `localhost` fail too |
| Environment | Your environment, minus any variable whose name contains `KEY`, `SECRET` or `TOKEN` (any case) and minus the names in `:agent_sandbox_credential_env_vars`, plus `PAGER`, `GIT_PAGER` and `TERM` set for readable output |

The protected files are the ones where a write today becomes code that runs with your full access later: a hook, a shell startup file, your Minga configuration. On Linux a protected file that does not exist yet is not protected, so a command can still create it. On macOS the protection also covers files that don't exist yet.

On Linux a path you deny for reading is replaced by an empty directory or file, so the command sees an empty listing or "No such file or directory". On macOS the sandbox can't hide a file, only refuse it, so the command sees "Operation not permitted".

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
| `:agent_sandbox_excluded_commands` | Commands that run outside the sandbox, through approval |
| `:agent_sandbox_credential_env_vars` | Environment variable names to remove from commands |

Claude Code also has `sandbox.credentials.files`. Its `deny` mode blocks reads of a path, which is `:agent_sandbox_deny_read`, so Minga has no second setting for it. Its `mask` mode, which swaps a credential for a placeholder, is not supported.

### Excluded commands

A command that cannot work inside the sandbox, such as `docker`, can be listed so it runs outside it:

```elixir
set :agent_sandbox_excluded_commands, ["docker *", "npm run test"]
```

Matching follows Claude Code. An entry without a wildcard matches that exact command. `docker *` matches `docker` with or without arguments. A compound command (`a && b`) is excluded only when every part is covered. A call that uses `sudo`, `eval`, `xargs`, `cd`, a command substitution, a subshell, a redirection (other than `2>&1`) or a command name from a variable stays sandboxed. Matching is on the text of the call, so a script that runs `docker` inside it does not match.

An excluded command goes through the normal approval flow like any other command that runs unconfined: it asks under `:destructive` approval, even if it only reads. Exclusion is a convenience, not a security boundary.

### Git

The agent's Git tools run under the same sandbox, hooks included. A `pre-commit` hook that tries to write outside the project or use the network fails the same way a shell command would. Because reads are allowed, Git sees your own configuration (`~/.gitconfig`, `~/.config/git/` and what they include), so your identity and your signing settings carry over to agent commits.

Your signing key is readable by default, like every credential file. If you put it under `:agent_sandbox_deny_read`, commit signing still works without the key entering the sandbox, because a repository's hooks run there and could otherwise read it. For each Git call Minga points `gpg.ssh.program`, `gpg.program` or `gpg.x509.program` at a small shim that is visible inside the sandbox. The shim hands the payload and arguments to Minga through a private directory that is mounted into that one call only. Minga then runs the program you configured, outside the sandbox, with the same arguments, and returns its output and exit status. Your key file stays outside. The broker only answers real signing requests (for SSH, `ssh-keygen -Y sign`), signs a payload that looks like a commit or tag, and signs once per call. It takes the program to run from your global configuration, so a repository can't choose it. Verification calls need no secret and run inside the sandbox.

One limit: a hook that runs before Git's signing step can't be told apart from Git, so it could obtain one signature over a commit-shaped payload. It can't read the key or sign anything else. A key protected by a passphrase with no agent can't be unlocked, because the broker has no way to prompt you.

A command can run `git status`, `git add` and `git commit` in the project. Two parts of `.git` are read-only to it: `hooks/` and `config`. Both run code the next time Git runs outside the sandbox, so a command that could edit them would be planting something that runs with your full access. The cost is that `git config` and `git remote add` fail inside the sandbox. Run those yourself.

If the project is a linked Git worktree, its objects and refs live in the main repository's `.git` directory. That directory is writable too, so commits from a worktree work. It is the only access the sandbox grants because of where a project lives, and it is listed in the scope the sandbox reports.

## What you see when something is blocked

A command that fails because of the sandbox ends with a line like this:

```
[exit code: 1]
[sandbox: this command exited nonzero and its output shows "Read-only file system". It may have tried to write outside the project and its temporary directory, or to read a path your sandbox settings deny, which the sandbox does not allow. A path the sandbox denied was not modified. Anything the command did before that point was kept; nothing was rolled back.]
```

Read that last sentence literally. If a command created three files and then hit a denial, the three files are still there. Minga doesn't undo them, and it never says it did.

The sandbox reports a denial from the command's own error text, because neither Bubblewrap nor sandbox-exec reports denials separately. So the line says "may have". An ordinary failure that happens to print "Operation not permitted" can look the same. The reverse also happens: a denial whose error text the sandbox doesn't recognize gets no notice and shows only its exit code.

If the sandbox starts but fails to build for one command, that command is not run and you see "Command not run: ..." with the reason. Minga does not run it unconfined.

## When the sandbox is unavailable

"Unavailable" means Minga cannot confine a command on this machine. Minga finds out by running one real confined command the first time it needs a sandbox, and remembers the answer until you restart. A sandbox binary that exists but cannot start a sandbox (a container without user namespaces, an app that is itself sandboxed) counts as unavailable. A sandbox that works is never skipped.

By default Minga then follows Claude Code: it tells you once per session, in the agent panel and in `*Messages*`, that agent commands are running without the sandbox, and it runs each command unconfined through the normal approval flow. Every command that starts a process asks first, including the read-only ones (`grep`, `find`, `git_status`, `git_log`, `git_diff`) that would not normally ask, because nothing is limiting what they can touch. A per-tool permission rule you wrote (`"allow"`) still covers that tool, and `:agent_tool_approval` set to `:none` still means no prompts. Unconfined commands get the same environment as sandboxed ones, with credential-looking variable names removed. This only applies while `:agent_sandbox_enabled` is on; with it off there is no sandbox to be unavailable.

To refuse instead of falling back, set `:agent_sandbox_fail_if_unavailable` to `true`. Commands are then not run and you see "Command not run: ..." with the reason. It has no effect while the sandbox works.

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
- **Files the agent writes through its file tools.** `write_file` and `edit_file` are governed by approval, not by the command sandbox.

## What isn't built yet

A command can't currently ask for more than the default, such as network access or a path outside the project. When it needs one, it fails inside the sandbox and you run it yourself. Per-command widening with its own approval card is tracked in the agent approval work.
