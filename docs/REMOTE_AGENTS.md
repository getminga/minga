# Remote Agents

Remote agents let a headless Minga process keep working after every editor window disconnects. The model is closer to tmux than SSH foreground jobs: the server owns provider credentials, configuration, durable session state, and running agent work. Clients attach, catch up, drive or observe the session, and detach without stopping the work.

## Bootstrap and manage remote hosts with `minga remote`

Use `minga remote` to install, configure, inspect, upgrade, restart, and stop a headless Minga daemon over SSH without manually downloading tarballs, writing service units, or copying cookies.

```sh
minga remote setup user@devbox         # Install, configure service, and register host
minga remote status [host]             # Check connection, versions, API compatibility, active tasks, uptime
minga remote upgrade devbox [--now]    # Stage new release, drain active turns, and restart
minga remote restart devbox            # Restart the remote user service over SSH
minga remote stop devbox               # Stop the remote user service over SSH
minga remote logs devbox [-n 100] [-f] # Tail remote daemon logs over SSH
```

### How `minga remote setup` works

1. Probes the remote host over SSH for OS (`Linux` or `Darwin`), architecture (`x86_64` or `aarch64`), libc (`glibc` on Linux, `system` on macOS), and private network IP (preferring Tailscale IPv4, then private LAN IPv4). Targets without a prebuilt artifact (such as Alpine/musl) fail immediately naming the detected OS, architecture, and libc.
2. Downloads the matching release tarball, verifies its SHA256 digest, and unpacks it atomically into `~/.local/share/minga/server/<version>` before flipping the `current` symlink. If the remote host has no outbound internet access, Minga downloads and verifies the tarball locally and streams it over SSH stdin.
3. Generates a mode-`0600` 32-byte cookie at `~/.local/state/minga/cookie` if absent.
4. Writes `~/.config/systemd/user/minga-headless.service` (on Linux, with `TimeoutStopSec=30` and `loginctl enable-linger`) or `~/Library/LaunchAgents/com.minga.headless.plist` (on macOS), starts the service, and emits a JSON handshake (`node`, `cookie`, `version`, `remote_api_version`).
5. Atomically upserts the host entry into local `~/.config/minga/servers.exs` with mode `0600` without clobbering existing hosts.

### Connect from the editor

Setup registers the host. Opening a local file or restoring a workspace does not read `servers.exs` or contact a server. Safe mode disables remote access.

Press `SPC a h` or run `:remote-hosts` to list registered hosts without connecting. Check the address next to the name. Move with `j` and `k`, then click the row action or press its key: `c` Connect, `p` Cancel, `r` Retry or `d` Disconnect. `R` reads the list again. `q` or `Esc` closes the list. Disconnect leaves work running on the server.

A restored remote pane remembers the host, session and replay position. Choose **Connect** in that pane to resume just that conversation. If the address changed or an older workspace saved only a host name, check the destination before choosing Connect. If the session no longer exists, Minga keeps the reference rather than starting a replacement.

An empty list means no hosts are registered. If Minga cannot read the list, check the owner and permissions of `$XDG_CONFIG_HOME/minga/servers.exs` (normally `~/.config/minga/servers.exs`). The file must be a literal list of maps with `name`, `node` and `cookie` fields. Code, variables and interpolated values are not evaluated. Keep a private backup, move an invalid file aside, and run `minga remote setup` for each trusted host to rebuild it. Never paste the file into a bug report.

The editor opens an outbound connection only. It needs access to the server’s port mapper (EPMD), not one on your laptop. This connection does not create a terminal control endpoint. Use `minga detach` only for a session opened with `minga attach` and the same preloaded cookie.

### Private-interface binding

The generated service pins both EPMD (`ERL_EPMD_ADDRESS`) and Erlang distribution (`-kernel inet_dist_use_interface` and `MINGA_DIST_INTERFACE`) to the remote host's private network IP (such as its Tailscale address) and starts the node as `minga_server@<private-ip>`. Wildcard binds (`0.0.0.0` or `::`) are rejected so distribution ports are never exposed on a public interface.

### Drain-and-restart upgrade flow

Following ADR-0003, remote upgrades replace the BEAM VM generation via side-by-side versioned releases rather than hot code loading:

1. `minga remote upgrade <host>` stages the new release into `~/.local/share/minga/server/<version>`, verifies its SHA256 digest, flips the `current` symlink, and prunes older releases (retaining `current` and one previous version for rollback).
2. The client calls `MingaAgent.RemoteAPI.drain/1` on the running daemon. The daemon refuses new sessions and new prompts (`{:error, :draining}`), waits for active turns to finish and persist their durable boundary (or pauses active multi-round turns at the next tool-round checkpoint when `--now` is passed), flushes the event log, and calls `System.stop(0)`.
3. Once the old VM exits, `minga remote upgrade` restarts the systemd or launchd service so the new generation boots from `current`.

When a local editor connects to a remote node whose `MingaAgent.RemoteAPI.remote_api_version/0` does not match, `Minga.Distribution.ConnectionManager` disconnects and marks the server `:upgrade_required` instead of failing with runtime RPC errors. Long-lived headless daemons also run periodic retention cleanup for expired sessions, artifacts, and old server release directories.

### Hosts drawer

Run `:remote-hosts` (or click the modeline `upgrade required` segment) to open the bottom-docked **Hosts** drawer. It groups connected hosts into **Upgrade Required** and **Connected**, showing live status, version drift, and inline actions (`Upgrade` or `Copy cmd`, `Messages`, and `Start Agent`).

### Package-managed remote hosts

If a remote host installed Minga through an OS package manager (`dnf`, `apt`, `pacman`, or Homebrew), Minga fails closed on `minga remote upgrade`, `:when_idle` auto-upgrades, the Hosts drawer `Upgrade` action, and `minga remote setup` instead of staging a tarball or shadowing the system package.

When a package-managed host lags behind or is API-incompatible, Minga checks whether the companion desktop package (`minga` with the GTK renderer on Linux, or `Minga.app` on macOS) is installed and surfaces the exact command to run on that host:

- **Desktop package installed (`minga`):** `sudo dnf upgrade minga && systemctl --user restart minga-headless.service` (or the matching `apt`, `pacman`, or Homebrew cask command). Do not swap a desktop package host to a remote tarball, because the `minga` desktop package depends on `minga-headless` at the exact same version and the remote tarball does not include the GTK renderer.
- **Headless-only package installed (`minga-headless`):** `sudo dnf upgrade minga-headless && systemctl --user restart minga-headless.service` (or the matching `apt`, `pacman`, or Homebrew command).

If you installed `minga-headless` only to run a headless server and want one-click or `:when_idle` upgrades managed by Minga from your local machine, you can swap that host to a user-space tarball install (your config in `~/.config/minga`, sessions in `~/.local/share/minga`, and cookie in `~/.local/state/minga` stay intact):

1. On the remote host, remove the package first so `minga remote setup` does not refuse to shadow it (for example, `sudo dnf remove minga-headless`).
2. From your local machine, run `minga remote setup user@host` to install under `~/.local/share/minga/server/current` and rewrite `~/.config/systemd/user/minga-headless.service`.
3. Optionally, if you also run `minga` in an SSH shell on that host, symlink `~/.local/bin/minga` to `~/.local/share/minga/server/current/launchers/minga` so the CLI and daemon stay on the same version.

Do not follow this swap recipe on a host that has the desktop `minga` GTK package installed.

## Run the headless daemon manually

Start the daemon with `minga --headless`. In headless mode Minga starts the runtime, distribution, services, and agent supervisor without opening a frontend port.

### Linux systemd user service

Copy `rel/systemd/minga-headless.service` to `~/.config/systemd/user/minga-headless.service`, edit `ExecStart`, `WorkingDirectory`, `RELEASE_COOKIE`, and provider environment variables, then run:

```sh
systemctl --user daemon-reload
systemctl --user enable --now minga-headless.service
loginctl enable-linger "$USER"
```

`loginctl enable-linger` is what lets the user service keep running across logout and login. Without linger, most Linux systems stop user services when the last login session exits.

### macOS launchd agent

Copy `rel/launchd/com.minga.headless.plist` to `~/Library/LaunchAgents/com.minga.headless.plist`, edit the absolute binary path, working directory, cookie, and provider environment variables, then run:

```sh
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.minga.headless.plist
launchctl enable gui/$(id -u)/com.minga.headless
launchctl kickstart -k gui/$(id -u)/com.minga.headless
```

Use `launchctl bootout gui/$(id -u)/com.minga.headless` to stop the agent.

## Network and trust boundary

Remote control uses Erlang distribution. Set a long random `RELEASE_COOKIE` (at least 32 random bytes) on the daemon and every trusted client that needs to connect. The release launcher consumes this value before the VM boots; `MINGA_COOKIE` remains a supported CLI-facing alias only when a wrapper maps it to `RELEASE_COOKIE` before startup. Treat the cookie like a password: any node with the cookie can reach the trusted broker API.

The installed TUI launcher reads `--cookie-file` and exports `RELEASE_COOKIE` before the VM starts. The file takes precedence over inherited cookie variables.

The attach command uses SSH as the bootstrap channel. It asks the remote host to start the user daemon with `systemctl --user start minga-headless.service`, falling back to the launchd agent command on macOS, then connects to the conventional distributed node `minga_server@host`. If bootstrap fails, the CLI prints the SSH command failure so you can install the service file, enable linger, or fix the cookie/node setup.

Bind the server on a private network such as Tailscale or a locked-down LAN. Do not expose Erlang distribution ports directly to the public internet.

Provider credentials live on the server. For a quick local setup you can put keys in the systemd `Environment=` lines or the launchd `EnvironmentVariables` dictionary, but prefer a `0600` systemd `EnvironmentFile`, systemd credentials, macOS Keychain, or another local secret manager on shared machines. Attaching clients do not push provider credentials or config into the daemon.

## Sign in on a headless server

From an attached GUI session, run `/login` (or `/login openai`) to sign that remote server into OpenAI using your local browser. Minga starts its local OAuth callback listener (`localhost:1455`, falling back to `1457`), asks the remote server to generate its own PKCE authorize URL for that port, opens your local browser, catches the redirect automatically, and sends only the one-time authorization code back to the server. The PKCE verifier and the resulting access and refresh tokens never leave the remote host, so each server mints its own independent refresh token instead of sharing rotating refresh tokens across machines. If both local callback ports are busy or the local browser cannot be opened, `/login` falls back automatically to the manual paste-back flow.

When you finish signing into OpenAI locally while one or more remote servers are already connected, Minga prompts you to sign them in too (a single confirmation prompt when one server is connected, or a picker offering "All connected servers" plus each host individually when two or more are connected). Disconnected servers in `servers.exs` are never dialed or included. Multi-server sign-ins run sequentially, one browser tab per server, so each host mints its own token; immediate per-host failures (such as a disconnect or an older daemon that needs `minga remote upgrade`) move on to the next server, while a browser timeout or cancellation stops the remaining queue.

For explicit manual paste-back without a local browser callback, use `minga login --manual` directly on the server or `/login --manual` in an attached GUI. Minga prints an authorize URL and waits for one pasted value (the full failed redirect URL, the bare authorization code, or `code#state`) via `/login --complete <ref> <redirect-url-or-code>`, then writes the resulting tokens to the server's `oauth.json`. The PKCE verifier never leaves the server.

## Send provider credentials to a trusted headless server

Connecting to a remote server, attaching to a session, or retrying a prompt never sends local credentials automatically. When a headless server refuses agent prompts with `credentials_not_configured`, you can either sign in directly on that host or explicitly authorize sending one exportable local API key to one registered, verified server.

### Entry points

- **Registered remote server actions:** Open the remote server picker (`RemoteServerSource`, action menu `⌃.`) and choose **Send provider credentials…** or **Remove remote provider credential…**, or run `:send_remote_credentials` / `:remove_remote_credentials`.
- **Missing-credential recovery in a remote session:** When a remote session reports `credentials_not_configured`, your draft is preserved without automatic transfer. Open `/model` to choose **Send provider credentials…**, **Remove remote provider credential…**, or direct **Sign in with ChatGPT manually** (`/login --manual`).

### Consent flow and verification

1. **Select one provider and one registered destination.** The host must be registered in `~/.config/minga/servers.exs`.
2. **Check exportability before opening SSH.** Non-exportable credentials stop immediately with an explanation and manual sign-in instructions.
3. **Preflight over strict SSH.** `Minga.Remote.HostTrust` resolves effective SSH host config (`ssh -G`) and verifies the target's SSH host key against `known_hosts` (refusing unknown or `@revoked` entries), then runs a read-only preflight with `-T -o RequestTTY=no -o BatchMode=yes -o StrictHostKeyChecking=yes -o ControlMaster=no -o ControlPath=none -o ClearAllForwardings=yes -o UpdateHostKeys=no -o VerifyHostKeyDNS=no -o GlobalKnownHostsFile=/dev/null -o KnownHostsCommand=none` and the exact pinned `UserKnownHostsFile` to confirm the remote user, hostname, config/data directories, writer availability, and whether remote `credentials.json` already holds a key for that provider. Secret values are never read or printed.
4. **Explicit confirmation (never displaying the secret).** Before transferring anything, Minga shows the verified destination identity (`server_name`, `remote_user@remote_hostname`, node name, SSH key type and SHA-256 fingerprint), the selected provider/account, the access the remote host will receive, and whether the remote host already has a credential for that provider.
5. **Separate replacement confirmation.** If remote `credentials.json` already contains a key for that provider, confirming the initial transfer opens a second, separate confirmation specifically authorizing replacement. The remote install script also enforces `allow_replace=false` on fresh-server plans so a concurrent remote change cannot be overwritten silently.
6. **Cancellation preserves both ends.** Canceling at any confirmation step leaves both local and remote credentials untouched.

### Wire and storage boundaries

- **Authenticated, encrypted channel:** Secrets never cross unencrypted Erlang distribution. `Minga.Remote.CredentialTransfer` re-verifies the pinned `known_hosts` SHA-256 fingerprints immediately before execution, refuses any changed or untrusted host identity without reading the secret, and streams a single JSON line (`{"provider": ..., "key": ...}\n`) over SSH **stdin** from a process marked `Process.flag(:sensitive, true)` using `MingaAgent.Credentials.Secret`.
- **No secret leakage:** Secrets never appear in command arguments, shell strings, environment variables, temp files in `/tmp`, logs, transcripts, tool output, or UI telemetry.
- **Protected single-key storage on the destination:** The remote script verifies `user`, `hostname`, and `config_dir` still match preflight, ensures `$XDG_CONFIG_HOME/minga` (or `~/.config/minga`) has mode `0700`, follows any final symlink on `credentials.json`, merges only the one selected provider key into the existing JSON object (rejecting corrupt JSON rather than clobbering), writes exclusively to a mode-`0600` temp file in the same directory, calls `fsync`, and atomically replaces `credentials.json`. Whole config files, `oauth.json`, and keychain files are never copied.
- **Live daemon verification without reinstalling:** When the exact destination is already connected, after atomic storage succeeds Minga calls secret-free `MingaAgent.RemoteAPI.reload_credentials/1` on the running daemon to invalidate `MingaAgent.ModelDiscovery`, refresh all live sessions via `Session.refresh_credentials/1`, and confirm the daemon's canonical `credentials.json` path matches the file SSH just updated. If the paths match, Minga reports whether the daemon can immediately use the credential (including if a remote environment variable overrides `credentials.json`); if the daemon reads a different config directory, cannot confirm its path, or is unreachable, Minga reports only what was written or removed. A successful transfer never changes your local login and never automatically resubmits your draft prompt.

### Provider-by-provider export policy

| Credential type | Exportable? | Policy and alternative |
| --- | --- | --- |
| Hosted API keys stored in local `credentials.json` (`anthropic`, `openai`, `google`, `openrouter`, `groq`, `mistral`, `deepseek`) | Yes | Stateless bearer keys owned by Minga's local credential store; copying one key does not invalidate the local login. |
| API keys present only in local environment variables (`:env`) | No | Ambient shell/secret-manager variables live outside Minga's credential store. Configure the environment variable directly on the remote host or save a key with `/auth <provider>` first. |
| OpenAI Codex OAuth (`openai_codex` / ChatGPT) | No | Uses rotating refresh tokens bound to one machine; copying them risks invalidating your local sign-in on refresh. Sign in directly on the remote host via `/login` (local-browser-assisted), the post-reauth prompt for connected servers, or `/login --manual` / `minga login --manual` to mint a distinct remote credential. |
| Model gateway credentials (`routes.gateway:*`) | No | Tied to gateway route configuration in `config.exs`; configure the gateway route and token directly on the remote host. |
| Route-owned external logins (`minga-antigravity` / `agy`, `claude_code`, Apple Intelligence) | No | Minga never reads or copies external tool logins or keychains. Install the extension/tool on the host (setup sync) and sign in directly with that tool on the remote host. |

### Removing a remote copy and provider-side revocation

Use **Remove remote provider credential…** (from `RemoteServerSource` or `/model`) or `:remove_remote_credentials` to verify the host, confirm removal, atomically delete only that single provider entry from remote `credentials.json` (preserving unrelated remote keys and leaving local credentials untouched), and reload the daemon. Preflight also checks whether the daemon reads a different config directory so Minga warns with direct-host removal guidance instead of claiming no key exists. When the daemon confirms the matching path, Minga reports that the daemon no longer reads the key; if the daemon reads a different config directory or cannot verify the path, Minga reports only the file change without claiming daemon access ended. In every case, because the API key was previously copied to that host, Minga explicitly notes that you must still rotate or revoke the key in the provider's dashboard if you no longer trust that host or suspect exposure.

### Relationship to setup sync (#6341)

Credential transfer is deliberately separate from remote setup sync (`#6341`). Setup sync handles portable settings, extensions, and required executables (such as `minga-antigravity` and `agy`) and never includes credentials, tokens, or provider sign-ins; use explicit credential transfer (for exportable Minga-stored API keys) or direct remote sign-in (for OAuth and external tools like `agy`).

## Attach, list, detach, and end

Use `minga attach ssh://devbox/work/app` to connect to the agent session anchored to `/work/app` on `devbox`. The path is a server-side checkout or worktree. Minga does not copy source code to the client.

Use `minga sessions ssh://devbox` to print live sessions without launching the editor. The output includes the session id, status, working directory, and recent prompt text when available.

Use `minga detach` to disconnect the local frontend. Detaching only removes the client subscriber. It records a `user_disconnected` event in the durable event log and leaves the agent turn running. If the laptop closes while a tool is running, the server keeps the session alive and the next attach catches up from the client's last seen event id.

Use `minga kill-session ssh://devbox/work/app` to end the session for that server-side working directory. Under the hood this calls the brokered `MingaAgent.RemoteAPI.stop_session/2`, which validates the session token and stops that session on the server.

## Send local images to a remote conversation

When your editor is connected to a headless server registered in `~/.config/minga/servers.exs`, you do not need to copy screenshots or diagrams to the remote host before asking the agent about them. Drag local image files (PNG, JPEG, GIF, or WebP up to 25 MB raw) onto the remote conversation, drop raw image data from another app such as a browser, or paste local image file paths into the composer.

Minga prepares the image on your local machine first. Images already within 1568 px on the long edge and 3.5 MB are kept byte-for-byte unchanged; larger or higher-resolution images are downscaled locally to fit within 1568 px and 3.5 MB (keeping PNG for crisp UI text when it fits, or stepping down to lossless WebP or JPEG only if needed) before uploading to the remote session's artifact store (which enforces a 5 MB storage ceiling). Minga inserts numbered markers such as `[Image 1]` where you placed them, and sending or queueing the message delivers each image to the remote model at its marker.

Thumbnails, hover and `K` previews, sent message history, queued message cards, and **Open image** work across the remote boundary too. When you inspect or open an image, Minga fetches the stored copy back from the server through the token-authorized `MingaAgent.RemoteAPI` broker, caches a read-only local copy for your system image viewer, and never dials a disconnected host implicitly. If the remote conversation disconnects and later reconnects or reattaches, Minga restores saved draft images and automatically retries any thumbnails that could not load while offline. If the remote model does not accept images, Minga keeps your draft in the composer and reports that the model cannot accept images so you can switch models with `SPC a m`.

## Answer a remote Agent question

If Minga needs a decision before it can continue, the attached editor shows an inline question card in the conversation. A disconnect does not answer it. Reattach as the driver to inspect the same question and choose, type, or decline. If the server restarts before it saves an answer, the recovered conversation records the interruption instead of inventing an answer or asking again automatically.

A broker client that can present questions sets `questions?: true` when it calls `MingaAgent.RemoteAPI.attach/4`. The Session sends the private question receipt directly to the attached driver PID as `{:agent_question_attachment, session_pid, receipt}`. Do not log or persist it. Detach invalidates that receipt, even if the same process reattaches.

A fresh conversation advertises `ask_user` only for a capable driver. A retained conversation keeps its original tool declaration when the driver changes. Without a capable driver, a new `ask_user` call returns an explicit refusal instead of waiting. Inspect the exact pending question with `MingaAgent.RemoteAPI.pending_question(session_id, token)`.

For example, a driver can choose the second displayed option in a single question:

```elixir
{:ok, {target, question}} = MingaAgent.RemoteAPI.pending_question(session_id, token)
# Present MingaAgent.Question.items(question), including the full descriptions.
MingaAgent.RemoteAPI.respond_to_question(session_id, token, {driver_pid, receipt}, target, {:answers, [%{choices: [1], text: ""}]})
```

Choice indexes are zero based in displayed order. Submit one entry per question, using `nil` for each unanswered question in a set, or `:cancel` to decline the whole set. The session token and the private receipt for the current driver are both required. A viewer, stale receipt, or stale target cannot change the turn. No response grants tool permission.

## Idle reclamation policy

Detached sessions are reclaimed by `:agent_session_idle_timeout_ms`. The default is four hours (`14_400_000` ms). Set it to `0` to disable idle reclamation on hosts where sessions should remain until explicitly ended.

The reclaimer only stops sessions with no attached clients and no active agent work. A session that is thinking, executing a tool, or waiting on an approval or question is never reclaimed out from under the user. When the active turn returns to idle and there are still no subscribers, the timeout starts again.

Saved session files and the durable event log are still subject to their own retention settings, such as `:agent_session_retention_days` and `:event_retention_days`.

## Recover complete shell output

A long test log must remain readable after its preview leaves model context.
Agent shell tools retain stdout and stderr as exact bytes in the session record's artifact store; the model-visible preview stays within 51,200 bytes.
That preview limit is not a capture limit.
Trailing whitespace belongs to the capture, while an exit-status annotation belongs only to the preview.
Capture reads on demand, so slow storage blocks the producer instead of accumulating an unbounded output queue in the BEAM.

In the Agent workspace, expand the native tool card and choose **Read retained output**, or select the same action on a Go terminal tool card. `Ctrl+Alt+O` opens the latest tool result in the terminal. For example, reopen a session after changing a log file, then copy a range or read the complete original capture before copying it. Minga reads the stored bytes, not the changed file. Copy actions identify partial captures and label binary data as Base64. For captures above 16 MiB, copy ranges rather than the whole capture at once.

Use `fetch_output` with the reference from the shell result, then advance the requested byte range until every retained byte has been read.
For example, after reading the first 51,200 bytes, build the next request from the decoded result without reconstructing its reference:

```elixir
args = %{
  "reference" => shell_result["reference"],
  "unit" => "bytes",
  "start" => 51_200,
  "count" => 51_200
}
```

Each fetch stays bounded.
Binary data and byte ranges that split a UTF-8 character use an explicitly labelled base64 view.
Compaction and application restart do not require rerunning the command: load the saved session and use its restored output reference.
Configured artifact quotas and explicit retention cleanup still apply.
If a quota or interruption stops capture, the result reports an incomplete capture and retains the admitted prefix; it never claims that prefix is the complete command output.
If durable storage is unavailable before execution, the tool fails without starting the command.
