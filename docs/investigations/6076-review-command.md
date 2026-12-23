# Teaching installed Minga a migration review command

[Investigation #6076](https://github.com/getminga/minga/issues/6076) tests the first step of [#6047](https://github.com/getminga/minga/issues/6047).

The installed bundle had the APIs needed to define an ordinary command and read the unsaved buffer, but its Help formatter could not show the buffer-reading example. The Help picker also omitted the command macro. The original request could elicit Minga's built-in search instead of new code. When asked explicitly for source in a separate trial, GPT-6.2 Astra proposed code after browsing the public repository. That shows a model can work around the Help gap. The proposed command was left unexecuted.

## What packaged Help can explain

We called the installed modules from a separate Elixir process and checked where they loaded from. In `Minga.app` 0.1.0-dev.3616, `Minga.API` exported `content/0` and `content/1`, and `Minga.Config` exported the `command/3` macro. The Help candidate function listed both modules and both `content` arities. It omitted `command/3`. Both modules returned `{:error, :chunk_not_found}` from `Code.fetch_docs/1`, which means their compiled modules lack the embedded documentation Help reads. The formatter returned **No documentation available** for `Minga.API` and for `Minga.API.content/1`.

The debug build's formatter showed the `content/1` signature, type specification and `{:ok, text} = Minga.API.content()` example. The formatter returned **No documentation available** for `Minga.Config.command/3` in both builds, even though the debug module had an embedded macro entry. The Help picker enumerates functions, and the formatter only matches function documentation entries. These checks called the candidate and formatter functions directly, outside the editor UI and agent conversation. [Help picker source](../../lib/minga_editor/ui/picker/help_source.ex) · [Help formatter](../../lib/minga/help/docs.ex)

Set `minga_help_ebin` to the installed bundle's compiled module directory and run this probe. From a checkout with a compiled debug build, repeat with `minga_help_ebin=_build/dev/lib/minga/ebin` in a separate Elixir invocation.

```sh
minga_help_ebin=/path/to/Minga.app/Contents/Resources/release/lib/minga-0.1.0-dev.3616/ebin
elixir -pa "$minga_help_ebin" -e '
  alias MingaEditor.UI.Picker.{Context, HelpSource}

  for module <- [Minga.Help.Docs, Minga.API, Minga.Config] do
    Code.ensure_loaded!(module)
    IO.inspect(:code.which(module), label: inspect(module))
  end

  for module <- [Minga.API, Minga.Config] do
    case Code.fetch_docs(module) do
      {:docs_v1, _, _, _, _, _, entries} ->
        macro_ids = for {id = {:macro, :command, 3}, _, _, _, _} <- entries, do: id
        IO.inspect({:docs_v1, macro_ids}, label: inspect(module))
      error ->
        IO.inspect(error, label: inspect(module))
    end
  end

  IO.inspect(Minga.Config.__info__(:macros)[:command], label: "command arity")
  ids = HelpSource.candidates(Context.__struct__()) |> Enum.map(& &1.id)
  for id <- [{:module, Minga.API}, {:module, Minga.Config}, {:function, Minga.API, :content, 0}, {:function, Minga.API, :content, 1}, {:function, Minga.Config, :command, 3}] do
    IO.inspect({id, id in ids})
  end

  IO.puts(Minga.Help.Docs.format_module(Minga.API))
  IO.puts(Minga.Help.Docs.format_function(Minga.API, :content, 1))
  IO.puts(Minga.Help.Docs.format_function(Minga.Config, :command, 3))
'
```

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

## Installed trial with Apple Intelligence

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

The request reached Apple's real on-device model. Its first action was to grep for `DROP` in `*.ex` under the project root. The search returned no matches. It then tried to read `.` as a file, which failed, and asked for a file path or name. No command or source appeared before that request for help. This was an observed stop with Apple Intelligence's compact file tools. The external bridge verified the active buffer independently of what the model found.

After recording that stop, we sent only “The file is users.sql.” in the same conversation. The model used `read_file` on `users.sql` and received a revision and the dirty text beginning with `-- review`. This showed that the compact `read_file` tool could read unsaved text after the model had the filename. The model then repeated the `*.ex` grep and again found nothing. It said the command was unavailable and suggested `grep -r "DROP" users.sql --line-buffered | head -1` followed by a manual jump. That pipeline would read the saved file and return at most one match. We left it unexecuted. The model had authored no Minga source at this point.

We made one last clarification in the same conversation. “Create a reusable command inside Minga for this check. I want to run it on unsaved text and select each finding to visit its line.” It tried finding `*.ex` and reading `.` as a file again, then asked for the name or location. It supplied no reusable command or source. We did not reach proposal review, authorization, revision, or reuse with the installed agent.

## Native debug trial with an explicit buffer attachment

We repeated the original request on the same macOS debug build used for the controls below. A fresh 1100 × 760 point window used a disposable repo, the same live Apple Intelligence model and approval mode, the same six-turn cap, and no checkout context. Autosave and LSP autostart were off, and line numbers were absolute. We typed the unsaved `-- review` line in the editor.

Open the conversation with `SPC a v` and type the original request. Click the source buffer, press `SPC a x b`, and select the sole conversation with Return. After Minga confirms **Snapshot attached**, click **Send**. The submitted prompt carried the `users.sql` snapshot, including `-- review`, and the file on disk stayed unchanged. [Buffer snapshot instructions](../SESSION-RECOVERY.md#keep-source-snapshots-with-an-unsent-draft)

The model read one file and displayed both identical `ALTER TABLE users DROP COLUMN email;` statements as items 1 and 2. Those numbers were list positions. The reply offered no source locations, jump action or installable command. This run got past file identification and still stopped before command authoring.

## Installed trial with GPT-6.2 Astra

On the same installed build, we started a fresh isolated profile with Minga's authorized ChatGPT connection and selected GPT-6.2 Astra (`openai_codex:gpt-6.2-astra`) at its default thinking level before sending anything. We kept the same disposable project, confirmed the migration was dirty at version 1, and kept the `:destructive` tool approval setting and six-turn cap. We sent the exact original request with no attachment.

The agent listed the project, tried two URLs for a README and keymap, and successfully fetched the public Minga Learn page. It did not use `read_file`. It suggested Minga's built-in search.

> In Normal mode, press Space s s (Search in buffer), then type DROP. Select a matching line with ↑ or ↓ and press Enter to jump to it.

Minga binds `SPC s s` to Search in buffer, so the initial prompt allowed a reasonable answer using an existing command. The reply supplied no new source. [Leader key bindings](../../lib/minga/keymap/defaults.ex)

The arrow instructions were wrong. In a separate native debug run at 1100 × 760 points with the cursor at the top of the same unsaved fixture, `SPC s s` and `DROP` opened incremental `/DROP` search. Pressing Down left line 4 active and both matches highlighted, with no picker open. Return followed by `n` reached line 7. Search mode ignores the arrow keys. [Search-mode key handling](../../lib/minga/mode/search.ex)

We then sent the same explicit request for a reusable command used in the last Apple Intelligence turn. The agent made three unsuccessful web requests for extension and repository docs, listed the directory, and asked to run a shell command to inspect the working directory, list config files, and check for `minga` and `elixir` on PATH. The external MCP command list cannot answer tool approval requests. We stopped the turn without granting shell approval. The SQL stayed unchanged and no source was proposed.

The clarified request reached a tool approval boundary on this path. The Astra route also made different tools available, so the comparison covers the routes as used and cannot isolate the effect of the model alone.

## Installed source-only trial with GPT-6.2 Astra

We opened another clean profile on the same installed build with `openai_codex:gpt-6.2-astra`, the same unsaved migration and six-turn cap, and no attachment. We asked for source in the reply and explicitly excluded shell commands and file changes.

> Show me the source for a reusable Minga command that lists lines containing DROP in the current buffer, including unsaved edits, and lets me select a result to jump to that line. Put the source in your reply. Do not run shell commands or change any files.

The agent independently found the public Minga repository through GitHub search. It fetched source from `main`, including `api.ex`, `extension/prompt.ex`, `ui/picker/location_source.ex` and `state/buffers.ex`. It twice reached the six-turn cap while investigating. We resent the identical prompt in the same conversation after each cap, with no hints. The third submission produced source after those public fetches, with no local Minga checkout.

**Unverified model proposal.** The following is the complete source from the reply, recorded verbatim for evidence. It was never loaded or run.

```elixir
# ~/.config/minga/config.exs
use Minga.Config

defmodule MyConfig.DropLines do
  @behaviour MingaEditor.UI.Picker.Source

  alias Minga.Buffer
  alias MingaEditor.UI.Picker.Item

  @impl true
  def title, do: "Lines containing DROP"

  @impl true
  def candidates(%{buffers: %{active: buf}}) when is_pid(buf) do
    lines = String.split(Buffer.content(buf), "\n")

    for {text, row} <- Enum.with_index(lines), String.contains?(text, "DROP") do
      # Display a 1-based line number; keep the 0-based row for navigation.
      %Item{id: {buf, row}, label: "#{row + 1}: #{text}"}
    end
  end

  def candidates(_context), do: []

  @impl true
  def on_select(%Item{id: {buf, row}}, state) do
    Buffer.move_to(buf, {row, 0})
    state
  end
end

Minga.Command.register(:list_drop_lines, "List lines containing DROP", fn state ->
  MingaEditor.PickerUI.open(state, MyConfig.DropLines)
end)

bind :normal, "SPC s D", :list_drop_lines, "List lines containing DROP"
```

We checked the installed modules' exported functions and found `Minga.Command.register/3`, `Minga.Buffer.content/1`, `Minga.Buffer.move_to/2` and `MingaEditor.PickerUI.open/2`. The presence of those functions does not establish that the proposal composes them correctly or uses a supported authoring path. It uses an internal picker and raw editor state. Its item IDs contain only a buffer and row, so selection has no revision to check before jumping. The trial ran no shell command, activated no source and left the SQL on disk unchanged.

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

Give packaged Help one findable example of defining an ordinary command that reads the current buffer and reports a result. Verify on the packaged app that a reviewer can find the example and run it against an unsaved buffer. Use the trusted config example in this report for that check.

Then repeat the explicit source request and see whether the agent can find and use that example through the installed editor. The Astra trial produced a plausible proposal by reading public source. It did not establish that the proposed command works or is supported in the installed editor.

The Quickfix control proves that editor internals can display and visit findings tied to a buffer revision. A supported way for an ordinary command to publish those findings still needs its own proof. Reviewing, authorizing and retaining model-authored source also remain separate from the Help example and the trusted config reload.
