# MCP in Minga

Minga supports [MCP 2026-07-28](https://modelcontextprotocol.io/specification/2026-07-28) over newline-delimited JSON on stdio in both directions. Clients and servers that require the older `initialize` handshake cannot connect. Update the other end before switching.

1. **External harnesses driving Minga (`minga mcp`).** An external tool such as Claude Code, Codex, Antigravity (`agy`), pi, omp, or Cursor connects to a running Minga instance over a local Unix socket bridged to stdio. You can inspect live editor context, diagnostics, and messages, jump to a location, or run warm multi-turn Minga agent sessions without leaving your editor.
2. **Minga's own agent calling external MCP tools (`:agent_mcp_servers`).** Minga's built-in agent launches stdio MCP servers you configure so GitHub, Linear, database, or filesystem tools appear alongside Minga's native tools.

If you are looking to launch and click through isolated debug `Minga.app` windows for UI testing and screenshots, that is a separate tool covered in [Driving Minga.app from an agent over MCP](https://github.com/getminga/minga/blob/main/docs/DRIVE-MCP.md).

## Drive Minga from an external harness

External harnesses often need live editor state, warm LSP diagnostics, or a persistent Minga agent session without starting a cold process on every prompt. Minga runs one opt-in BEAM-owned MCP server inside the editor's supervision tree and exposes it over stdio through `minga mcp`. Because the server lives in the BEAM core, it works the same way across macOS (`Minga.app`), GTK4, the Go TUI, and `--headless`.

### Opt in and choose a mode

The BEAM MCP server is **off by default** (`:off`). Enable it either in your Minga config or on the command line:

```elixir
# Read-only inspection and navigation only:
Minga.Config.set(:mcp_server, :read_only)

# Or enable warm multi-turn agent sessions too:
Minga.Config.set(:mcp_server, :sessions)
```

To opt in for a single launch without editing your config, pass `--mcp-server=read_only` or `--mcp-server=sessions`:

```sh
minga --mcp-server=read_only /path/to/project
minga --headless --mcp-server=sessions /path/to/project
```

`--minimal` always disables the MCP server so bare troubleshooting launches never expose a socket.

Changing `:mcp_server` while Minga runs takes effect without a restart, whether you change it in Settings or edit your config and reload it (`SPC h r`). Removing the line from your config and reloading turns the server off. A reload that keeps the setting leaves a running server alone, so connected tools stay connected. The `--mcp-server` flag sets the mode Minga starts in. A later config reload or Settings change applies the config's value instead, even a reload whose `:mcp_server` line is unchanged. `--minimal` keeps the server off even after a reload.

When the server is active, the status bar displays an `MCP` indicator. You can revoke access immediately from inside Minga with `:mcp-stop`, which closes the listener, terminates active connection tasks, unlinks the socket and descriptor files, and invalidates the bearer token.

### Let a connected tool run commands (`:mcp_commands`)

With the server on, a connected tool can read Minga, open a file, and in `:sessions` mode run agent sessions of its own, but it cannot work your own agent chat. A separate opt-in lets it run a short list of named Minga commands as well: open the agent chat, type into the composer, pick a slash command or a model, send, queue, steer or stop a prompt, and work the queue. It is off by default, in every mode, and turning it on does nothing while `:mcp_server` is `:off`.

```elixir
Minga.Config.set(:mcp_server, :read_only)   # or :sessions
Minga.Config.set(:mcp_commands, true)
```

The option applies at once when your config reloads (`SPC h r`), and a connected tool's next command sees the change; it is not in the Settings window. While it is on and the server is running, the modeline shows **MCP control** on the left. That word never drops off a narrow window, and it shows even if your `:modeline_left_segments` leave out `:mcp`. `:mcp-stop` stops the server and so ends control too. Every command a tool runs, and every one Minga refuses, is written to `*Messages*` as `MCP command: <name>` or `MCP command refused: <name> (<reason>)`; text a tool types is recorded by its length, not its content.

A tool runs a command with `run_command`, naming the command and its arguments. There is no keystroke, ex line or command palette on the list, so a tool cannot reach anything else by typing. Each command runs through the same function its key or click runs, so it does exactly what the same action does by hand, and the reply carries the screen as `read_screen` reads it afterwards. A command that is not available where focus is (a queue action while the queue is closed, for example) is refused and changes nothing.

| Command | Arguments | What it does |
|---|---|---|
| `agent_toggle` | | Opens or closes the agent chat beside the editor (`SPC a v`). |
| `agent_new` | | Starts a new conversation (`SPC a n`). |
| `agent_next`, `agent_previous` | | Shows the next or previous conversation. |
| `agent_switcher` | | Opens the agent switcher (agent view only); choose with `picker_accept`. |
| `agent_focus_composer` | | Focuses the composer (agent view only). |
| `composer_insert` | `text` | Inserts text at the composer cursor, as typing or pasting does. Text starting with `/` opens the slash command list, and `/model ` opens the model list. Needs the composer focused. |
| `composer_clear` | | Clears the composer. |
| `completion_accept` | `index` (optional) | Accepts a row of the composer's completion list, the selected one by default, as Enter or a click does. |
| `completion_dismiss` | | Closes the completion list, as Escape does. |
| `agent_send` | | Sends the composer as Enter does: sends when Minga is idle and queues while it works. Like the next two, it needs the composer focused. |
| `agent_steer` | | Sends the composer now: starts a turn when idle; while Minga works, Minga reads it after its current step. |
| `agent_queue` | | Queues the composer as a follow-up after the current turn. |
| `agent_stop` | | Stops the current turn. |
| `agent_pick_model`, `agent_pick_thinking` | | Opens the model or thinking level picker; choose with `picker_accept`. |
| `agent_set_model` | `model` | Switches the conversation's model, as `:agent-model` does. |
| `agent_set_thinking` | `level`: `off`, `low`, `medium` or `high` | Sets the thinking level. |
| `agent_cycle_thinking` | | Moves to the next thinking level. |
| `picker_accept` | `index` or `label`, with `offer` for a replacement | Chooses an entry of the open model, thinking level or agent switcher picker, or a focused Sessions sidebar. If the Sessions row reports an `offer`, send that value with the row's `index`. An outdated offer is refused. Only entries that select are allowed: a model or provider, a thinking level, a conversation. The model picker's connection rows (connect, sign in or out, add or remove a key, authorization links, resume or cancel a setup, retry, check a route) and the switcher's archive and import rows are refused with `choice_not_allowed`. |
| `picker_close` | | Closes the open picker without choosing. |
| `queue_open` | | Opens and focuses the conversation's queue. |
| `queue_next`, `queue_previous` | | Moves the queue selection. |
| `queue_edit` | | Takes the selected queued input back into the composer to edit. |
| `queue_send_now` | | Interrupts the current turn and sends the selected queued input immediately. Does nothing when no turn is running. |
| `queue_remove` | | Removes the selected queued input. |
| `queue_put_back_after`, `queue_put_back_before` | | Puts the last removed input back after or before the selection. |
| `queue_close` | | Closes the queue. |

**What a tool cannot do.** Nothing on the list runs a shell program, edits or evaluates config, installs or manages extensions, or answers a tool approval or an agent's question; those stay yours. Composer text that is a slash command only runs when it is one of `/model`, `/thinking`, `/clear`, `/stop`, `/help`, `/plan`, `/resume`, `/sessions`, `/tasks`, `/attachments`, `/instructions`, `/system-prompt`, `/compact`, `/context`, `/clear-chat`, `/continue`, `/skills`, `/mcp`, `/branches`, `/branch` or `/switch`. Sending `/trust`, `/exec`, `/auth`, `/login`, `/memory`, `/export`, `/budget`, a `/skill:` command or an extension's command is refused and the composer keeps its text. The composer has no `!` shell form, so text starting with `!` is an ordinary prompt. `picker_accept` activates only eligible rows in the three pickers above or the focused Sessions sidebar.

**Reading the screen.** Without `:mcp_commands`, `read_screen` returns chrome only: status line, popups and their entries, notification titles, the chat's status and model, and the queue's rows by kind. In read-only mode, a Sessions replacement shows generic session labels and status because both provider labels and stored titles can contain prompt text. The composer's draft, transcript messages, notification bodies, queued text and replacement-provided session labels and details appear only while control is active. Even then a draft that is a credential command (`/login` or `/auth` with a key, including one indented with spaces) is masked, and `masked` is true.

**A prompt follows your approval settings.** A prompt a tool sends is a prompt like one you type, the way Claude Code and Codex treat prompts from any source. With approvals off by default, the agent's tools, including MCP tools, run without asking unless you opt in by setting `:agent_tool_approval` to `:destructive` or `:all`; changing the working root with `set_worktree` still asks. The approval system is a beta. If approvals are enabled, a prompt from a connected tool can make the agent run any tools your settings allow. Turn `:mcp_commands` on only for a tool you would let type into the composer yourself.

A few more things follow from that:

- The sensitive-path refusal that `read_buffer` and `open_location` apply (`.env` files, keys and the like) limits only those two tools. It does not limit what the agent reads once a prompt asks it to; the agent's own tools and your approval settings decide that.
- If you add `minga mcp` to the MCP servers of Minga's own agent (`:agent_mcp_servers`) while `:mcp_commands` is on, that agent can drive its own chat: send prompts to itself, queue, steer and stop. Leave it out unless you want that.
- A command that times out (the tool gets `editor_unavailable` after five seconds) may still have run; the editor finishes what it started. Read the screen, or `*Messages*`, before repeating it.

### Connect an external harness

Minga ships a built-in setup helper and diagnostic command so you do not have to hand-write JSON configs for every client:

- **From inside Minga:** run `:mcp-setup` to open an interactive picker for Claude Code, Codex, Antigravity, pi, omp, Cursor, or `.mcp.json`, or `:mcp-doctor` to check your local setup. On macOS, **Connect External Tools (MCP)…** in the application menu opens the **External Tools** Settings tab, where you can toggle `:mcp_server` live and connect each harness directly.
- **From a terminal:** run `minga mcp setup` to preview detected harnesses, `minga mcp setup --apply` to register Minga automatically, or `minga mcp doctor` to verify the `minga-mcp` bridge binary, runtime directory, and running instances.

If you prefer to register the bridge manually, configure your harness to run `minga mcp` over stdio. For example, in a project `.mcp.json` (used by Claude Code, omp, and Cursor) or `~/.gemini/config/mcp_config.json` and `<workspace>/.agents/mcp_config.json` (used by Antigravity App, Antigravity IDE, and `agy`):

```json
{
  "mcpServers": {
    "minga": {
      "command": "minga",
      "args": ["mcp"]
    }
  }
}
```

Or with Claude Code, Codex, or Antigravity CLIs directly:

```sh
claude mcp add minga -- minga mcp
codex mcp add minga -- minga mcp
agy mcp add minga -- minga mcp
```

`minga mcp` discovers active Minga instances owned by your OS user in the private runtime directory. Call `list_instances` to see them. If the bridge matched an editor at startup, `startup_core_instance_id` identifies it. You can also use `select_instance` to resolve a project to one editor. Neither operation changes where later calls go.

Pass the exact `core_instance_id` in the arguments of every editor tool, even when only one editor is running. For example, if the ID is `abc123`, the arguments for `read_buffer` are `{"core_instance_id":"abc123","path":"lib/example.ex"}`. If you resolved a descriptor outside the runtime directory, also pass its `descriptor` path on each call. After an editor restarts, discover its new ID before calling it again.

### Available tools

`tools/list` includes two discovery tools and the combined tool names and schemas from running editors. A tool listed for one editor may not be available on another. Check the target's tools with `select_instance`. Each editor enforces its own mode and permissions when you call it. For example, `run_command` refuses with `commands_disabled` until you turn on `:mcp_commands`.

#### Bridge discovery tools

| Tool | What it does |
|---|---|
| `list_instances` | Lists active local Minga instances visible to your user (`core_instance_id`, `mode`, `workspace_root`, `pid`, `platform`). Never exposes bearer tokens. |
| `select_instance` | Returns the matching editor's ID and tools for a `core_instance_id`, descriptor path or unique project path. When you pass a descriptor, `tool_definitions` includes each tool's input schema. |
| `call_descriptor_tool` | Calls a tool from an editor outside the runtime directory, even if the tool isn't in `tools/list`. Pass `name` and `arguments` using the schema from `select_instance`. Include `descriptor` and `core_instance_id` inside `arguments`. Looking up a descriptor doesn't change the catalog. |

#### Read-only and navigation tools (`:read_only` and `:sessions`)

| Tool | What it does |
|---|---|
| `minga_help` | Searches the Minga and SDK reference shipped with this build, by task or exact ID in `query`. Returns up to three matches or a bounded part of the selected page. |
| `get_context` | Inspects live editor context: active file, cursor position, visual selection, open tabs and windows, workspace root, editor mode, and frontend capabilities. |
| `discover_operations` | Discovers the chosen instance, workspace, visible surfaces, focused pane, document metadata, addressable targets, and live per-target operation availability with bounded `limit` and `cursor` pagination. Returns signed offers for `invoke_operation` without exposing private content or internal session tools. |
| `invoke_operation` | Invokes one discovered operation by exact `operation` ID and signed `offer` token from `discover_operations`, with typed `arguments` and optional `wait_for` (`"applied"` or `"presented"`), `require_presented`, and `timeout_ms`. Revalidates instance, target, exact registration, eligibility, and grant at execution time, returning a structured verification receipt. |
| `read_buffer` | Reads bounded lines (up to 200 lines / 32 KiB) from an open buffer (including unsaved edits) or a file pinned inside `workspace_root`. |
| `list_diagnostics` | Lists warm LSP diagnostics directly from ETS without blocking the editor mailbox, optionally filtered by `path`, `severity`, and `limit`. |
| `get_messages` | Reads bounded recent lines from `*Messages*` with optional `since_line` pagination, `limit`, and substring `filter`. |
| `open_location` | Opens a workspace file and jumps to a 1-based `line` and 0-based UTF-16 `column`, optionally waiting until the frontend presents the frame. |

`read_buffer`, `list_diagnostics`, and `get_messages` execute in Layer 1 without serializing through `MingaEditor`'s mailbox. `get_context`, `discover_operations`, `invoke_operation`, and `open_location` serialize through `MingaEditor` (with Layer-1 operations invoked through `invoke_operation` dispatched back off the mailbox after revalidation).

### Operation discovery, handoffs, and verification receipts

A static tool catalog cannot tell an outside client which actions apply to the editor's current pane, document, or extension set, and a person can switch documents or modals while a client stays connected. To keep the MCP `tools/list` schema stable (`ttlMs: 0`, `cacheScope: "private"` per MCP 2026-07-28) while reflecting live editor state on every request, use `discover_operations` and `invoke_operation` together.

1. **Discover live context and eligible operations.** Call `discover_operations` with optional filters (`query`, `purpose`, `target`, `availability`, `require_presented`, `limit`, and `cursor`). Even in `:read_only` mode with no agent session running, it reports the chosen instance, workspace root, visible surfaces, focused pane, safe document metadata (never buffer bodies), addressable targets, and a bounded page of operations whose owners can report actual completion (fire-and-forget UI commands such as `agent_set_model` or `agent_send` remain on `run_command` and stay out of verified invocation). Each operation includes its `id`, `origin` (including an opaque `registration_id` for authored extension and config commands), strict JSON `inputs`, `prerequisites`, live `availability`, and a signed `offer` token bound to this instance, target, and exact registration. Cursors bind to the live eligibility used to build the page, so passing a `cursor` after editor state, session state, or registrations change fails with `stale_cursor` instead of splicing or skipping entries across pages.
2. **Distinguish availability and permission handoffs.** Every discovered operation reports one of five availability states: `"available"`, `"unavailable_here"` (wrong scope, missing buffer, closed picker, or an unrelated picker such as `SPC f f` that `picker_accept` still refuses), `"permission_required"`, `"waiting_for_person"` (a quit prompt, conflict modal, confirmation dialog, or pending agent approval/question requires a human decision), or `"unsupported"` (for example, requesting `require_presented: true` on a frontend that does not report native presentation observations). Discovery, installing an extension, and matching command names grant no authority. When a `:sessions` or `:read_only` client discovers an authored extension command such as `extension:notebook:open_notebook`, its availability starts as `"permission_required"` with a `grant_hint`. A person can authorize that exact registration in Minga (`MingaEditor.authorize_mcp_operation(editor, "extension:notebook:open_notebook")`) without enabling `:mcp_commands` for every command. Enabling `:mcp_commands` never authorizes arbitrary extension or config commands, and replacing or reloading a registration clears its authorization automatically because grants bind to the exact `Minga.Command.Registry` insertion identity.
3. **Invoke with revalidation and verified receipts.** Pass the operation's `id`, signed `offer`, and typed `arguments` to `invoke_operation`. At execution time, Minga revalidates the instance ID, offer signature, operation registration, target freshness (refusing to silently redirect when a person switched documents or closed a pane or picker), live eligibility, and grant. The response is a structured receipt whose `status` separates six outcomes:
   - `"applied"`: the operation completed in the BEAM, with exact `affected` identities, bounded privacy-safe `state`, a `read_back` hint naming the follow-up tool call, and `presentation` correlation metadata (`expected_intent_revision`, `latest_intent_revision`, `target_token`, `window_id`).
   - `"presented"`: the operation applied and the connected GUI frontend confirmed presentation with a matching `NativePresentationObservation` (`observation.frame_sequence` and `application_revision`).
   - `"timeout"`: either presentation was requested (`wait_for: "presented"`) and did not arrive before `timeout_ms` (`applied: true`, `presented: false`), or an asynchronous operation such as a config findings callback or `session:send_prompt` was admitted without completing yet (`applied: false`, `queued: true`, with `read_back` pointing to `read_turn` for session turns, because admission is not completion).
   - `"refused"`: policy, missing or revoked permission, `waiting_for_person`, unsupported capability, unavailable surface, or invalid typed inputs stopped the request before any state changed.
   - `"stale"`: the offer no longer matches the live editor (`instance_mismatch`, `registration_replaced`, `operation_removed`, `target_changed`, or `target_removed`); call `discover_operations` again.
   - `"failed"`: the operation started and failed during execution (for example a callback error or out-of-range line), leaving editor state intact without leaking private bodies or internal traces.

Every invocation writes a redacted audit line to `*Messages*` containing only the operation ID, outcome, target summary, and reason code, never private file text, drafts, or tokens.

#### Screen and command tools (both modes)

| Tool | What it does |
|---|---|
| `read_screen` | Reads what Minga shows now, from the same semantic UI model the macOS app and the terminal render, so no screenshot is needed: the focused surface, the status line's segments and message, each open popup with its entries (a picker, the composer's completion list, editor completion, the minibuffer, which-key), notifications, and the agent conversation (title, status, model, thinking level, context use, composer text and focus, and the queue). `transcript_limit` (0 to 40, default 0) adds that many of the newest transcript messages. Message bodies (the draft, the transcript, notification bodies, queued text) are included only while `:mcp_commands` control is active; strings and lists are bounded. |
| `run_command` | Runs one command from the list in [Let a connected tool run commands](#let-a-connected-tool-run-commands-mcp_commands), with `command`, optional `arguments` and optional `transcript_limit`, and returns the screen afterwards. Needs `:mcp_commands`. |

#### Warm multi-turn session tools (`:sessions` only)

| Tool | What it does |
|---|---|
| `start_session` | Starts a warm `MingaAgent.Session` in the background, registered in Minga's tasks drawer without stealing focus or opening splits. |
| `send_prompt` | Sends a `prompt` to an idle MCP-owned session using a caller-supplied UUID `submission_id` for idempotency and optional bounded `wait_ms`. |
| `read_turn` | Reads or awaits the structured receipt for a `turn_handle` with optional bounded `wait_ms`. |
| `cancel_turn` | Cancels the active turn on an MCP-owned session. |
| `clear_session` | Clears conversation history on an idle MCP-owned session while keeping the warm process alive. |
| `close_session` | Closes and stops an MCP-owned session. |
| `list_sessions` | Lists active agent sessions known to Minga (filtered by `owner`: `"mcp"` or `"all"`). |

### Supervision and lifecycle

When enabled, `MingaEditor.GenerationSupervisor` starts `MingaEditor.MCP.Supervisor` (`:one_for_all` over `MingaEditor.MCP.Tasks` and `MingaEditor.MCP.Server`) immediately after `:editor_owner` with `restart: :transient`. If the editor generation crashes and restarts, the MCP supervisor restarts with it and rotates both `core_instance_id` and the bearer token, so stale descriptors or sockets can never authenticate against a replacement generation.

### Security boundaries

`minga_help` follows the selected instance and works without a workspace. Its answer includes the installed build and marks current availability as unverified. A lookup returns static documentation and grants no authority to run the operation it describes. Providers that need Help for their own active conversation use the [provider interface](EXTENSION_API.md#installed-help-for-external-providers).

Use the canonical ID to open a result. For a long entry, ask for `ID#page` or copy its `More Help` query into the next call. A `help:` link in an answer is also a lookup target, so you can read the linked guide or API without opening the website.

The BEAM MCP server is designed for local, single-user access only:

- **Private runtime directory and files.** The runtime directory is created with mode `0o700`, and both `<core_instance_id>.sock` and `<core_instance_id>.json` are created with mode `0o600` owned by your OS user.
- **Framed authentication.** Connections speak `{:packet, 4}` length-prefixed JSON frames capped at 128 KiB (`131_072` bytes). Direct socket callers send `hello`. The stdio bridge sends `bridge_hello` and requires `bridge_hello_ok` so it cannot publish a direct socket catalog that lacks routing fields. Both authenticate with the current `core_instance_id` and a CSPRNG bearer token verified with a constant-time check. Restart older editors before using the new bridge.
- **Symlink and socket pinning.** `minga-mcp` opens descriptors with `O_NOFOLLOW`, validates regular-file ownership and permissions, and pins the Unix socket by `(st_dev, st_ino)` across connect and requests so a replaced socket is rejected immediately.
- **Path and buffer confinement.** `read_buffer` and `open_location` pin paths inside `workspace_root`, deny sensitive files (such as `.env*`, SSH keys, `authorized_keys`, `known_hosts`, `.pem`, `.key`, `.ppk`), and deny non-file `*Agent*` and terminal buffers.
- **Commands are a closed list and grants bind to exact registrations.** `run_command` checks the name and arguments against a fixed list before the editor sees them, refuses anything else, and runs only while the server is live and `:mcp_commands` or a per-command grant is active. Authored extension and config operations exposed through `discover_operations` require explicit `agent_help: true` public metadata, workspace-matching visibility, and a per-registration grant on that editor generation; installing an extension, discovering it, matching its name, or turning on `:mcp_commands` never authorizes it. Stopping the MCP server revokes all ephemeral operation grants. The editor accepts commands and operation invocations only from a process on its own node. There is no keystroke, ex command, evaluation, shell, config, or approval bypass.
- **Session isolation and closed-set errors.** Session tools (`send_prompt`, `cancel_turn`, `clear_session`, `close_session`) operate only on MCP-owned sessions, never user-owned sessions. Errors return a closed set of error codes without raw internal terms, and no tool allows raw buffer mutation or arbitrary code evaluation.

---

## Connect Minga's agent to external MCP servers

The rest of this page describes the opposite direction: Minga's own built-in agent calling tools from external MCP servers you configure. This is useful when your workflow spans separate local tools for files, GitHub, Linear, browsers, databases, or internal systems, and you want those tools to appear next to Minga's built-in file, shell, git, and LSP tools.

### Trust boundary

The [agent command sandbox](AGENT-COMMAND-SANDBOX.md) confines the commands a model asks the agent to run. It does not confine MCP servers. A stdio server is a program you configured, so it runs with your access. A remote server runs on someone else's machine, and nothing local limits what it does with the data you send it. Only configure servers you trust with that.

### Configure stdio servers

Set `:agent_mcp_servers` in your Minga config. The value is a list of maps. Each map has a stable display name, launch command, optional args, optional environment variables, and an optional `enabled` flag.

```elixir
Minga.Config.set(:agent_mcp_servers, [
  %{
    name: "workspace",
    command: "node",
    args: ["/Users/me/tools/workspace-mcp/server.js"],
    env: %{
      "WORKSPACE_ROOT" => "/Users/me/code/my-project",
      "API_TOKEN" => System.fetch_env!("WORKSPACE_MCP_TOKEN")
    }
  },
  %{
    name: "github",
    command: "npx",
    args: ["-y", "@modelcontextprotocol/server-github"],
    env: %{"GITHUB_PERSONAL_ACCESS_TOKEN" => System.fetch_env!("GITHUB_TOKEN")}
  }
])
```

`name` and `command` are required strings for enabled servers. `args` defaults to `[]`. `env` defaults to `%{}` and may use string or atom keys, but values must be strings. Server names must be unique because they become part of the provider-facing tool name.

Use `enabled: false` to keep a server in your config without launching it:

```elixir
Minga.Config.set(:agent_mcp_servers, [
  %{name: "workspace", command: "node", args: ["/Users/me/tools/workspace-mcp/server.js"]},
  %{name: "browser", enabled: false}
])
```

Disabled entries are ignored at session start, so you can leave incomplete or temporarily unavailable server configs in place while you work.

The native provider starts enabled servers independently when the agent session starts. Minga checks `server/discover` for MCP 2026-07-28 and the tools capability before requesting `tools/list`. Every request carries the protocol version and client capabilities in `params._meta`. If one server fails, Minga names it in a system error message and continues with built-in tools and the other healthy servers.

### Tool names

MCP tool names are prefixed before they are sent to the LLM so they are safe and do not collide with built-ins or tools from another MCP server. A server named `workspace` with a tool named `find symbols` becomes:

```text
mcp_workspace__find_symbols
```

The prefix is based on the configured server name. Minga sanitizes characters that model providers do not allow in tool names. If two generated names still collide, Minga adds a numeric suffix to the later tool name.

Minga keeps the original MCP tool name internally. When the LLM calls `mcp_workspace__find_symbols`, Minga sends `tools/call` to the `workspace` MCP server with the original name, `find symbols`, and the arguments from the model.

MCP tools run without asking by default. The approval system is a beta you can opt into by setting `:agent_tool_approval` to `:destructive` or `:all`; in `:destructive` mode, MCP tools are destructive by default, so Minga asks before running them unless you add per-tool permissions. Any MCP tool call whose path arguments target a protected configuration, plugin, skill, instruction, or Git hook path still requires explicit per-call approval; however, because a configured stdio MCP server runs outside the agent command sandbox as your own user account, Minga cannot intercept file writes an external server performs internally without declaring the path in its tool arguments.

### Worked example

The filesystem reference server is a good first smoke test because it exposes familiar file tools through MCP. Install Node.js, then point the server at the directory it is allowed to read and write:

```elixir
Minga.Config.set(:agent_mcp_servers, [
  %{
    name: "filesystem",
    command: "npx",
    args: ["-y", "@modelcontextprotocol/server-filesystem", "/Users/me/code/my-project"]
  }
])
```

At session start, Minga lists the server tools and exposes them with the server prefix. For example, a filesystem tool named `read_file` becomes `mcp_filesystem__read_file`. The model can call that tool during a normal agent turn. The result is appended as a normal tool result, just like Minga's built-in `read_file` or `grep`.

If one server exits halfway through the session, Minga adds a system message naming the MCP server and the reason. The provider stays alive, removes only that server's MCP tools from future LLM requests, and built-in tools plus other healthy MCP servers keep working.
