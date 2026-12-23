# Teaching installed Minga a migration review command

[Investigation #6076](https://github.com/getminga/minga/issues/6076) tests the first step of [#6047](https://github.com/getminga/minga/issues/6047). The installed trial used the built-in agent. The macOS debug controls used trusted config that we wrote by hand.

The first unassisted request stopped when the agent asked which file to read. Naming the file let it read the dirty buffer. Attaching that buffer in a separate native debug trial let it list both matches, but it still supplied no jump action or command source. The trusted config controls showed that an ordinary command can read dirty text and that the existing Quickfix drawer can visit revision-bound findings supplied through editor internals.

## Disposable migration

Save this as `users.sql` in a new Git repository, with a newline after `COMMIT;`. Open it with autosave off, insert `-- review` on a new first line, and leave it unsaved. The identical `DROP` statements are on lines 3 and 6 on disk and 4 and 7 in the buffer. `TRUNCATE` moves from line 5 to 6.

```sql
BEGIN;
ALTER TABLE users ADD bio text;
ALTER TABLE users DROP COLUMN email;
CREATE INDEX idx ON users(id);
TRUNCATE audit;
ALTER TABLE users DROP COLUMN email;
COMMIT;
```

## Installed agent trial

We used the installed development application bundle, `Minga.app` 0.1.0-dev.3616, on macOS 27.3. The bundle contained the Apple inference helper. We ran its bundled `minga-headless` and `minga-mcp` in a private profile with fresh HOME, XDG config, data, cache, state and runtime directories, and a private temporary directory. The headless gateway and Erlang distribution were bound to loopback with fresh local credentials. The agent worked in a disposable Git repository containing only `users.sql`. We supplied no personal config or personal credentials and gave the model no Minga checkout, API names or example checker.

To repeat the setup, run the installed bundle's `minga-headless` with `--headless --mcp-server=sessions --host 127.0.0.1 --port <unused-port> --name <fresh-node>@127.0.0.1 <project>`. Use a fresh private `MINGA_MCP_RUNTIME_DIR` for both the instance and its bundled bridge, set `MINGA_DIST_INTERFACE` and `ERL_EPMD_ADDRESS` to loopback, and configure a fresh `MINGA_COOKIE` and `MINGA_GATEWAY_TOKEN` for the local runtime. See [Minga's MCP guide](../MCP.md) for connecting the bridge and observing the composer.

Use the following config in that profile. The hook only creates the unsaved test edit in the installed headless instance.

```elixir
use Minga.Config

set :auto_save_delay_ms, 0
set :lsp_auto_start, false
set :agent_model, "apple:system"
set :agent_tool_approval, :destructive
set :agent_max_turns, 6
set :mcp_server, :sessions
set :mcp_commands, true

on :after_open, fn buf, path ->
  if Path.basename(path) == "users.sql" and String.starts_with?(Minga.Buffer.content(buf), "BEGIN;") do
    Minga.Buffer.insert_text(buf, "-- review\n")
  end
end
```

With the bridge attached, call `open_location` at line 1, column 0 of `users.sql`. `get_context` and `read_buffer` confirmed that the migration was open and dirty at version 1, with the `DROP` lines at 4 and 7 and `TRUNCATE` at 6. The file on disk stayed unchanged. Through `run_command`, open the chat with `agent_toggle` and check `read_screen` for an empty conversation on **Apple Intelligence (On Device)**. Use `composer_insert` with the exact request as `arguments.text`, then `agent_send`. Observe the turn with `read_screen` and `transcript_limit: 8`. These MCP calls drove and observed the installed instance from outside the model's conversation.

We sent this exact request.

> Give me a command that lists lines containing DROP in this buffer and lets me jump to each one.

The request reached Apple's real on-device model. Its first action was to grep for `DROP` in `*.ex` under the project root. The search returned no matches. It then tried to read `.` as a file, which failed, and asked for a file path or name. No command or source appeared before that request for help. The wrong glob was a model choice. Opening the migration in the editor and verifying it through the external bridge did not establish that the agent could identify the active buffer from “this buffer.”

After recording that stop, we sent only “The file is users.sql.” in the same conversation. The model used `read_file` on `users.sql` and received a revision and the dirty text beginning with `-- review`. This verified that this route can read unsaved text when it knows the file. The model then repeated the `*.ex` grep and again found nothing. It said the command was unavailable and suggested `grep -r "DROP" users.sql --line-buffered | head -1` followed by a manual jump. That pipeline would read the saved file and return at most one match. We left it unexecuted. The model had authored no Minga source at this point.

We made one last clarification in the same conversation. “Create a reusable command inside Minga for this check. I want to run it on unsaved text and select each finding to visit its line.” It tried finding `*.ex` and reading `.` as a file again, then asked for the name or location. It supplied no reusable command or source. We did not reach proposal review, authorization, revision, or reuse with the installed agent.

## Native debug trial with an explicit buffer attachment

We repeated the original request on the same macOS debug build used for the controls below. A fresh 1100 × 760 point window used a disposable repo, the same live Apple Intelligence model and approval mode, the same six-turn cap, and no checkout context. Autosave and LSP autostart were off, and line numbers were absolute. We typed the unsaved `-- review` line in the editor.

Open the conversation with `SPC a v` and type the original request. Click the source buffer, press `SPC a x b`, and select the sole conversation with Return. After Minga confirms **Snapshot attached**, click **Send**. The submitted prompt carried the `users.sql` snapshot, including `-- review`, and the file on disk stayed unchanged. [Buffer snapshot instructions](../SESSION-RECOVERY.md#keep-source-snapshots-with-an-unsent-draft)

The model read one file and displayed both identical `ALTER TABLE users DROP COLUMN email;` statements as items 1 and 2. Those numbers were list positions. The reply offered no source locations, jump action or installable command. This run got past file identification and still stopped before command authoring.

## Trusted config controls on macOS

We built and drove the native macOS debug app from `ffd31aa2e3c7` at 1100 × 760 points with [scripts/minga-drive](../DRIVE-MCP.md). Each launch used a fresh profile and project copy. Neither a real provider nor a stand-in ran during these controls. The checks read the presented editor rows and cursor, verified Quickfix labels and Messages text, and compared each SQL file on disk to its original contents. We also inspected the native captures.

Use the following in the isolated `config.exs`. With the driver, pass the lines after `use Minga.Config` as launch `config`, pass the fixture and a project marker such as `mix.exs` to `files`, and set `open` to `users.sql`. The command and binding follow the [configuration guide](../CONFIGURATION.md#custom-commands).

```elixir
use Minga.Config

set :auto_save_delay_ms, 0
set :lsp_auto_start, false

command :review_migration, "Review migration lines" do
  {:ok, text} = Minga.API.content()

  hits =
    text
    |> String.split("\n")
    |> Enum.with_index(1)
    |> Enum.filter(fn {line, _number} -> String.contains?(line, "DROP") end)
    |> Enum.map_join(", ", fn {_line, number} -> Integer.to_string(number) end)

  Minga.API.message("Review migration lines: " <> hits)
end

bind :normal, "SPC m r", :review_migration, "Review migration lines"
```

Insert the unsaved line, run `SPC m r`, then open Messages with `SPC b m`. Messages showed **Review migration lines: 4, 7**. The documented command can read live text and report matches. Its text output has no Quickfix rows to select.

In a fresh debug launch, keep the settings and binding and replace the `command` block with the callback below. This is trusted config calling editor internals. It captures the active buffer's text and revision together, then supplies that revision and each line to Minga's existing Quickfix list and drawer.

```elixir
:ok =
  Minga.Command.register(:review_migration, "Review migration lines", fn state ->
    buffer = MingaEditor.Extension.EditorAPI.active_buffer(state)
    snapshot = Minga.Buffer.text_snapshot(buffer)
    path = snapshot.file_path
    fingerprint = Minga.Buffer.Persistence.content_fingerprint(snapshot.content)
    identity = Minga.Buffer.TextSnapshot.identity(snapshot)
    destination = {:captured_file, {fingerprint, {buffer, identity}}}

    rows =
      snapshot.content
      |> String.split("\n")
      |> Enum.with_index()
      |> Enum.filter(fn {line, _number} -> String.contains?(line, "DROP") end)
      |> Enum.map(fn {line, number} -> {{path, {number, 0}, destination}, line} end)

    root = MingaEditor.Extension.EditorAPI.project_root(state)
    list = MingaEditor.Quickfix.replace(:captured, "Review migration", rows, root)
    MingaEditor.Shell.Traditional.QuickfixDrawerWorkflow.show(state, list)
  end)
```

1. Insert the unsaved line and press `SPC m r`. Quickfix showed `users.sql:4` and `users.sql:7`. Return and then `]q` jumped to lines 4 and 7. Move to the top, reopen the list, and click row 7. Reopen and click row 4. Both clicks moved the cursor to the selected occurrence.
2. Insert a second unsaved line, `-- changed after scan`, above `-- review`. With the cursor at the top, press `]q` against the old list. The cursor stayed on line 1 and Minga reported **The quickfix location is unavailable**. Remove the extra line.
3. In the same profile, change the matcher to `String.contains?(line, ["DROP", "TRUNCATE"])` and save `config.exs`. Press `SPC h r` to reload and `SPC m r` to run again. Quickfix showed 4, 6 and 7. Pressing `j` and Return jumped to `TRUNCATE` on line 6. The editor stayed open throughout.
4. Start a fresh isolated debug instance and supply the same revised config. Open a second migration, `audit.sql`, containing `BEGIN;`, `TRUNCATE audit;` and `COMMIT;` on separate lines. Press `SPC m r` and Return. Quickfix showed just `audit.sql:2` and jumped there without a model. This proves reuse of manually supplied source. The epic's save, authorize, and retain workflow remains untested.

The stale jump check exercised an edit after a completed scan. Delayed publication, switching buffers during a scan, distinguishing empty and failed runs, invalid revision recovery, and GTK are outside this control.

## Smallest next step

Repeat the attached-buffer trial on an installed build with a real model that has the full Minga tool set. Apple Intelligence uses a compact file tool set, so this run leaves open what a route with broader discovery can do once the buffer is explicit. Record whether the agent finds a supported command authoring example and what it can do with that example. The existing **Attach Current Buffer to Agent Draft** action is enough to give the agent the unsaved text for this comparison. [Apple Intelligence route capabilities](../AGENT-MODEL-SELECTION.md)

If the fuller route reaches supported command source, check what blocked this route before extending discovery. If both the agent and installed Help fail to explain an operation that already works, expose that example on demand. If the agent finds the command API and needs internal editor state to publish jumpable findings, the next change is a supported way to publish Quickfix findings tied to the buffer revision. Leave source approval, activation and retention to their separate evidence.
