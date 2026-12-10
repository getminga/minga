# MCP in Minga

Minga speaks the Model Context Protocol (MCP) in two directions, and knowing which one you want saves setup time.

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

`minga mcp` discovers active Minga instances owned by your OS user in the private runtime directory. When one instance matches the current working directory (or only one instance is running), the bridge attaches automatically. When multiple instances are running, use `list_instances` and `select_instance` to choose the target.

### Available tools

The `minga-mcp` bridge always exposes two discovery tools, and the BEAM server adds 5 read-only tools in `:read_only` mode plus 7 session tools in `:sessions` mode.

#### Bridge discovery tools

| Tool | What it does |
|---|---|
| `list_instances` | Lists active local Minga instances visible to your user (`core_instance_id`, `mode`, `workspace_root`, `pid`, `platform`). Never exposes bearer tokens. |
| `select_instance` | Attaches the bridge to a specific running instance by `core_instance_id`. |

#### Read-only and navigation tools (`:read_only` and `:sessions`)

| Tool | What it does |
|---|---|
| `get_context` | Inspects live editor context: active file, cursor position, visual selection, open tabs and windows, workspace root, editor mode, and frontend capabilities. |
| `read_buffer` | Reads bounded lines (up to 200 lines / 32 KiB) from an open buffer (including unsaved edits) or a file pinned inside `workspace_root`. |
| `list_diagnostics` | Lists warm LSP diagnostics directly from ETS without blocking the editor mailbox, optionally filtered by `path`, `severity`, and `limit`. |
| `get_messages` | Reads bounded recent lines from `*Messages*` with optional `since_line` pagination, `limit`, and substring `filter`. |
| `open_location` | Opens a workspace file and jumps to a 1-based `line` and 0-based UTF-16 `column`, optionally waiting until the frontend presents the frame. |

`read_buffer`, `list_diagnostics`, and `get_messages` execute in Layer 1 without serializing through `MingaEditor`'s mailbox. Only `get_context` and `open_location` touch `MingaEditor`.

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

The BEAM MCP server is designed for local, single-user access only:

- **Private runtime directory and files.** The runtime directory is created with mode `0o700`, and both `<core_instance_id>.sock` and `<core_instance_id>.json` are created with mode `0o600` owned by your OS user.
- **Framed authentication.** Connections speak `{:packet, 4}` length-prefixed JSON frames capped at 128 KiB (`131_072` bytes). Every connection must send a `"hello"` frame with the current `core_instance_id` and a CSPRNG bearer token verified with a constant-time check.
- **Symlink and socket pinning.** `minga-mcp` opens descriptors with `O_NOFOLLOW`, validates regular-file ownership and permissions, and pins the Unix socket by `(st_dev, st_ino)` across connect and requests so a replaced socket is rejected immediately.
- **Path and buffer confinement.** `read_buffer` and `open_location` pin paths inside `workspace_root`, deny sensitive files (such as `.env*`, SSH keys, `authorized_keys`, `known_hosts`, `.pem`, `.key`, `.ppk`), and deny non-file `*Agent*` and terminal buffers.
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

The native provider starts enabled servers when the agent session starts. Each server launches independently. For every healthy server, Minga speaks MCP over JSON lines on stdio, sends `initialize`, sends `notifications/initialized`, then calls `tools/list`. If one server fails, Minga adds a system error message naming that server and continues with built-in tools plus tools from the other healthy MCP servers.

### Tool names

MCP tool names are prefixed before they are sent to the LLM so they are safe and do not collide with built-ins or tools from another MCP server. A server named `workspace` with a tool named `find symbols` becomes:

```text
mcp_workspace__find_symbols
```

The prefix is based on the configured server name. Minga sanitizes characters that model providers do not allow in tool names. If two generated names still collide, Minga adds a numeric suffix to the later tool name.

Minga keeps the original MCP tool name internally. When the LLM calls `mcp_workspace__find_symbols`, Minga sends `tools/call` to the `workspace` MCP server with the original name, `find symbols`, and the arguments from the model.

MCP tools are treated as destructive by default when `:agent_tool_approval` is `:destructive`, so Minga asks before running them unless you add per-tool permissions.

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
