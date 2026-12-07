# Agent command sandbox

When the agent runs a command, that command runs inside an operating-system sandbox. Approval answers "do you want the agent to do this?". The sandbox answers a different question: "even if you said yes, what is this process able to touch?". You need both, because a command you approved can still start a program that reads your SSH keys or posts your files to a server.

This page covers what the sandbox allows by default, what happens when it can't run, and which things it does not control.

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
| Read | The project directory, the system directories (`/usr`, `/etc` and friends; on macOS also `/System`, the selected Xcode or Command Line Tools, and the Homebrew and MacPorts prefixes except their `var` data), and the language runtimes on your `PATH` |
| Write | The project directory and a private temporary directory. On Linux it disappears when the command ends. On macOS it is one directory per project under the system temporary folder, kept between commands and cleaned up by macOS; the command finds it through `TMPDIR`, and `/tmp` itself is not writable |
| Network | None. There is no network at all, so DNS lookups and connections to `localhost` fail too |
| Environment | Only `PATH`, `HOME`, `USER`, `LANG`, `LC_ALL`, `TERM` and `SHELL`, plus `PAGER`, `GIT_PAGER` and `TERM` set for readable output |

Everything else in your home directory is unreadable to the command: `~/.ssh`, `~/.aws`, `~/.config`, browser profiles, other projects. On Linux those files don't exist inside the sandbox, so a command that tries to read one sees "No such file or directory". On macOS the sandbox can't hide a file, only refuse it, so the command sees "Operation not permitted", and it can still tell that a file exists and how big it is, but not read its contents or list a directory.

On macOS the command also can't ask other parts of the system to act for it. It can't reach the keychain, the clipboard, or LaunchServices (so `open` fails), and `launchctl` can't start a job, because any of those would run outside the sandbox.

Credentials in your shell's environment (`GITHUB_TOKEN`, `AWS_SECRET_ACCESS_KEY`, API keys) do not reach the command, because the sandbox starts it with an empty environment and adds back only the variables above. Setting a token in the environment is therefore not a way to give the agent access to a service.

Language runtimes keep working because the sandbox reads your `PATH` and binds the directories on it read-only. Version managers (asdf, mise, rustup, pyenv, rbenv, nvm, volta) are bound as a whole so their shims can find their installs. The one exception inside those trees is `~/.cargo`: only `~/.cargo/bin` is visible, because `~/.cargo/credentials.toml` holds registry tokens.

### Git

The agent's Git tools run under the same sandbox, hooks included. A `pre-commit` hook that tries to write outside the project, read your private files or use the network fails the same way a shell command would. Your global Git configuration applies, read-only: `~/.gitconfig`, `~/.config/git/` and the files their `include.path` and `includeIf` entries name. So your identity and your signing settings carry over to agent commits. Minga supplies a `user.name` and `user.email` only when your configuration has none.

Commit signing works without the signing key ever entering the sandbox, because a repository's hooks run there and could otherwise read it. For each Git call Minga points `gpg.ssh.program`, `gpg.program` or `gpg.x509.program` at a small shim that is visible inside the sandbox. The shim hands the payload and arguments to Minga through a private directory that is mounted into that one call only. Minga then runs the program you configured, outside the sandbox, with the same arguments, and returns its output and exit status. Your key file, your `ssh-agent` socket (`SSH_AUTH_SOCK`) and `GNUPGHOME` stay outside. The broker only answers real signing requests (for SSH, `ssh-keygen -Y sign`), signs a payload that looks like a commit or tag, and signs once per call. It takes the program to run from your global configuration, so a repository can't choose it. Verification calls need no secret and run inside the sandbox.

One limit: a hook that runs before Git's signing step can't be told apart from Git, so it could obtain one signature over a commit-shaped payload. It can't read the key or sign anything else. A key protected by a passphrase with no agent can't be unlocked, because the broker has no way to prompt you.

A command can run `git status`, `git add` and `git commit` in the project. Two parts of `.git` are read-only to it: `hooks/` and `config`. Both run code the next time Git runs outside the sandbox, so a command that could edit them would be planting something that runs with your full access. The cost is that `git config` and `git remote add` fail inside the sandbox. Run those yourself.

If the project is a linked Git worktree, its objects and refs live in the main repository's `.git` directory. That directory is writable too, so commits from a worktree work. It is the only access the sandbox grants because of where a project lives, and it is listed in the scope the sandbox reports.

## What you see when something is blocked

A command that fails because of the sandbox ends with a line like this:

```
[exit code: 1]
[sandbox: this command exited nonzero and its output shows "Read-only file system". It may have tried to read or write outside the project directory, which the sandbox does not allow. A path the sandbox denied was not modified. Anything the command did before that point was kept; nothing was rolled back.]
```

Read that last sentence literally. If a command created three files and then hit a denial, the three files are still there. Minga doesn't undo them, and it never says it did.

The sandbox reports a denial from the command's own error text, because neither Bubblewrap nor sandbox-exec reports denials separately. So the line says "may have". An ordinary failure that happens to print "Operation not permitted" can look the same. The reverse also happens: a denial whose error text the sandbox doesn't recognize gets no notice and shows only its exit code.

If the sandbox starts but fails to build for one command, that command is not run and you see "Command not run: ..." with the reason. Minga does not run it unconfined.

## When the sandbox is unavailable

"Unavailable" means Minga cannot confine a command on this machine. Minga finds out by running one real confined command the first time it needs a sandbox, and remembers the answer until you restart. A sandbox binary that exists but cannot start a sandbox (a container without user namespaces, an app that is itself sandboxed) counts as unavailable. A sandbox that works is never skipped.

By default Minga then follows Claude Code: it tells you once per session, in the agent panel and in `*Messages*`, that agent commands are running without the sandbox, and it runs each command unconfined through the normal approval flow. Every command that starts a process asks first, including the read-only ones (`grep`, `find`, `git_status`, `git_log`, `git_diff`) that would not normally ask, because nothing is limiting what they can touch. A per-tool permission rule you wrote (`"allow"`) still covers that tool, and `:agent_tool_approval` set to `:none` still means no prompts. Unconfined commands keep the same cleared environment as sandboxed ones, so credentials in your shell environment are not passed on.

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
