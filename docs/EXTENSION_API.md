# Extension API

This guide is for anyone who wants Minga to do something it does not do yet: a new command, a key, a modeline segment, a language, or a model route. You will write a small Elixir package, load it from your config, and run it inside the editor.

If a few lines in `config.exs` would do the job, start there. [Configuration](CONFIGURATION.md) covers options, keybindings, custom commands and advice, and [Extending Minga](https://mingacode.dev/extending) explains when a package is worth writing. To install an extension someone else wrote, see [Optional extensions](CONFIGURATION.md#optional-extensions).

## Try a review command on an unsaved buffer

A live review check is a small Elixir definition that receives the captured text of the open buffer and returns Quickfix findings. Use this form when you want to try an agent-written check, edit it and restore a previous revision in the same running editor. A regular config command or extension uses its usual loading rules.

For a new check, put a declaration and its source in the same workspace. Keep the full set of files, entry point and module names stable across revisions. For example, save this declaration as `notes.review.json`:

```json
{
  "kind": "buffer_check",
  "command": "review_notes",
  "description": "Find review notes in this buffer",
  "files": ["review_notes.ex"],
  "modules": ["Elixir.Minga.LiveDefinition.Units.ReviewNotes"],
  "entry": ["Elixir.Minga.LiveDefinition.Units.ReviewNotes", "check", 1]
}
```

Save the implementation as `review_notes.ex`:

```elixir
defmodule Minga.LiveDefinition.Units.ReviewNotes do
  def check(text) do
    rows =
      text
      |> String.split("\n", [])
      |> Enum.with_index()
      |> Enum.filter(fn {line, _row} -> String.contains?(line, "REVIEW") end)
      |> Enum.map(fn {_line, row} -> %{line: row, column: 0, message: "Review note"} end)

    {:ok, "Review notes", rows}
  end
end
```

Open the saved `.review.json` file and select **Inspect saved review check** in **Execute command**. Read the source, origin, workspace and revision. Select **Try inspected review check** to confirm or decline the exact proposal. Approval allows compilation and execution with your OS user privileges in this editor session, so approve sources and authors you trust. Opening or saving the files does not grant that authority.

Return to the buffer to check and select **Find review notes in this buffer** from the **Review checks** section of **Execute command**. The command name identifies the check in Help. The picker label is the invocation route. The check reads the captured buffer text, including edits that you have not saved. Each finding uses a zero-based line and byte column. The returned data is `{:ok, title, rows}` with maps shaped like the example. A failed check may return `{:error, :check_failed}` or `{:error, :unsupported_input}`.

The source may use named, fixed-arity functions, inert values and patterns, `if` and `case`, and helpers in the declared modules. Supported text operations are `String.split/3` with a nonempty literal separator and literal options, and `String.contains?/2` with a literal needle. Supported traversals are `Enum.with_index/1`, `Enum.map/2`, `Enum.filter/2`, `Enum.find/2`, and `Enum.all?/2`. Traversals take a single inline function where required. Helpers cannot recurse. Live checks cannot load dependencies, use compiler hooks, start processes, perform I/O, or pass callbacks to the host.

Once authorized, save a changed source file in Minga to try the next revision inside the same grant. For edits across several declared files, open **Manage review check trials**, choose **Begin grouped source save** after making the changes, save each changed file and select **Activate completed source group**. Save All records source writes for an open group. To activate an ungrouped revision, save the source individually or use Save All when it is the only modified buffer. Saving the files and activating their behavior are reported separately. Manage the same trial to restore its previous valid revision or remove it. Removal retires its findings and command offer. A trial expires with its session and is local to the issuing editor.

## Your first extension

Extensions are Elixir packages that run inside the editor. They have full access to the BEAM VM, the same way Emacs Lisp packages have full access to the Emacs runtime. The smallest useful one is a single file that adds a command and a key for it.

Create a directory with one file in it:

```elixir
# ~/code/minga_hello/extension.ex
defmodule MingaHello do
  use Minga.Extension.Editor

  command :hello_greet, "Say hello in *Messages*", execute: {__MODULE__, :greet}

  keybind :normal, "SPC o h", :hello_greet, "Say hello"

  @impl true
  def name, do: :minga_hello

  @impl true
  def description, do: "Says hello from a key"

  @impl true
  def version, do: "0.1.0"

  @impl true
  def init(_config), do: {:ok, %{}}

  def greet(state) do
    Minga.API.message("Hello from MingaHello")
    state
  end
end
```

Then declare it in `~/.config/minga/config.exs`, replacing the path with your directory:

```elixir
extension :minga_hello, path: "~/code/minga_hello"
```

Restart Minga. Press `SPC o h` in normal mode, then `SPC b m` to open `*Messages*` and read the greeting.

Here is what you wrote. `use Minga.Extension.Editor` brings in the `command` and `keybind` macros, which describe your contributions at compile time. The four callbacks (`name/0`, `description/0`, `version/0` and `init/1`) identify the extension and run its setup. The command's function receives the editor state and returns it.

Minga compiles a path extension when it starts, so restart Minga after you edit the file. [Loading extensions](CONFIGURATION.md#loading-extensions) covers Git and Hex sources and how users pass options to your extension. [ADR-0003](adr/0003-extension-code-updates-require-a-new-vm-generation.md) explains why changed code needs a restart.

The rest of this page is the reference: every public API an extension can use, with copy-pasteable examples. Read the trust model first, because an extension can do anything Minga can.

---

## Trust Model

Extensions run in the same BEAM VM as the editor. They can call any module, access any ETS table, and exec system commands. There's no sandboxing, no capability system, no permission flags. This is the same trust model as Emacs and Vim: the security boundary is at install time, not runtime.

When a user writes `extension :my_ext, git: "..."` in their config, they're choosing to trust that code. First-time installs run automatically at boot for declared `git:` and `hex:` sources because the config declaration is the explicit consent. Updates (`SPC h e u`) prompt for confirmation with a git log inspection before applying. Pin git extensions to a specific `ref:` for reproducibility.

Runtime containment is not a sandbox. Minga does contain failures when extension-owned code enters an Editor callback surface, which keeps one broken optional callback from crashing the Editor process. Built-in and core callbacks do not use that containment and keep normal OTP supervision behavior.

---

## The Extension Behaviour

Every extension implements four callbacks. `use Minga.Extension` gives you a default `child_spec/1` (an Agent holding your validated config), declarative macros for contributions, and generated schema functions the framework reads at load time. Override `child_spec/1` if you need a custom GenServer, persistent runtime state, or a supervision tree.

```elixir
defmodule MingaOrg do
  use Minga.Extension

  # Declare typed config options (validated at load time)
  option :conceal, :boolean,
    default: true,
    description: "Hide markup delimiters and show styled content"

  option :pretty_bullets, :boolean,
    default: true,
    description: "Replace heading stars with Unicode bullets"

  option :heading_bullets, :string_list,
    default: ["◉", "○", "◈", "◇"],
    description: "Unicode bullets for heading levels"

  @impl true
  def name, do: :minga_org

  @impl true
  def description, do: "Org-mode support"

  @impl true
  def version, do: "0.1.0"

  @impl true
  def init(config) do
    # config is the keyword list from the user's extension declaration.
    # Options declared above are already validated and stored in ETS.
    MingaOrg.Commands.register()
    MingaOrg.Keybindings.register()
    {:ok, %{}}
  end
end
```

The `option` macro follows the same pattern as Ecto's `field`: you declare it at the module level, and `use Minga.Extension` generates a `__option_schema__/0` function from the accumulated declarations. You never write the introspection function yourself.

**Lifecycle:** The user declares the extension in `config.exs`. Minga resolves the source to one admitted current-generation artifact, introspects its manifest, validates config options against the schema, calls `init/1`, then starts `child_spec/1` beneath that extension's runtime supervisor. Runtime lifecycle and code activation are separate: Minga can stop, disable, lazily start, or restart an extension in the current session, but changed extension code activates only after Minga starts a fresh BEAM OS process. See [ADR-0003](adr/0003-extension-code-updates-require-a-new-vm-generation.md) for the accepted contract and migration scope.

`init/1` is setup-only. It may register runtime-dynamic source-owned contributions and return `{:ok, state}` to report success, but the default child process does not receive that returned state. The default child stores the validated config keyword list so existing extensions keep working. If your extension has runtime state, put that state in your own GenServer or supervision tree and return it from your custom `child_spec/1`.

Each declaration has one stable `Minga.Extension.Instance` process beneath `Minga.Extension.RootSupervisor`. Calls through the compatible `Minga.Extension.Supervisor` facade route start, stop, lazy activation, deferred activation, failure, restart, and unload through that Instance mailbox. The current runtime PID is not the extension's identity. It is a projection of the Instance's current phase, along with status, module, manifest, and last error, in `Minga.Extension.Registry`.

The per-extension `Minga.Extension.Root` uses `rest_for_one` and starts `Minga.Extension.RuntimeSupervisor` before the Instance. A runtime supervisor failure therefore replaces the Instance after a new empty runtime supervisor exists. An Instance failure leaves its local runtime supervisor in place, so the replacement Instance can recover only that extension's child. Other extensions and the editor remain unaffected.

### Lifecycle ordering and cleanup

The lifecycle contract is intentionally boring:

1. **Source resolution:** module, Hex/application, and bundled sources identify a trusted resident application inventory. Resolved Git and path sources identify an immutable source snapshot. A path with no Elixir source may use the deterministic JSON fallback.
2. **Artifact admission:** the complete module inventory establishes current-generation ownership before host loading. Path and resolved Git source compiles in a standalone disposable BEAM OS process with byte-only standard streams. Resident application sources are adopted rather than overwritten.
3. **Manifest:** Minga records the extension name, version, source type, commands, keybindings, modeline segments, and declared capabilities before `init/1` runs.
4. **Options:** declared options are validated and registered.
5. **Init:** `init/1` runs. If it returns `{:error, reason}` or raises, startup fails.
6. **Child start:** the child spec is normalized to `:temporary` and starts under the extension's local runtime supervisor. The Instance alone preserves and interprets the extension's declared `:permanent`, `:transient`, or `:temporary` restart policy.
7. **DSL registration:** declarative commands, keybindings, modeline segments, and runtime event handlers are registered with source `{:extension, name}`.

Stop, failed start, and reload all converge through the Instance's source-owned cleanup transition. Concurrent starts join one start and receive the same runtime PID. Concurrent stops finalize once, and a start that reaches the mailbox during stop waits for safe cleanup before starting one replacement. A cleanup failure retains retry state rather than allowing a new start to bypass unfinished work. Cleanup families are aggregated: a failure in one family is logged and returned, but later cleanup families still run. This prevents a bad command cleanup from leaving stale keymaps, themes, languages, tool recipes, or modeline segments behind.

Editor-owned finalization is asynchronous. The Instance casts effect cancellation, unload, and presentation cleanup requests to the Editor and waits for explicit acknowledgements without occupying the Editor mailbox. This ordering keeps config reload and effect-worker initiated reload paths from forming an Editor/Instance call cycle.

Runtime disable closes new source-owned work, invokes source-unload handlers with unload-only authority, removes dispatch-visible contributions, cancels or settles source-owned effects, stops the runtime subtree, runs source cleanup, and removes Editor-owned presentation state. Loaded modules remain resident. A later start in the same session may use only the exact artifact admitted for that extension in the current VM generation; installing, updating, or editing extension code reports that a Minga restart is required.

Isolated compiler artifacts, not source-syntax prediction, are the module inventory. Ordinary direct and nested modules, atom-targeted declarations, macro output, runtime-generated modules, and modules generated by spawned compiler processes are supported when their emitted artifacts are valid and conflict-free. Duplicate emissions are rejected before one output can overwrite another. Duplicate identities, malformed internal names, filename/metadata disagreement, incomplete or corrupt caches, and collisions with Minga, OTP applications, or another extension are rejected before loading.

Source files are opened as regular files with descriptor identity and size checks, copied into a private immutable snapshot, and then hashed and compiled from that same snapshot. Source count, per-file, and total-byte limits apply before subprocess launch. Fresh and cached BEAM directories are likewise copied through bounded regular-file descriptors before a separate standalone validator process structurally parses BEAM atom tables and compressed Attr/LitT ETF. Inflation is streaming and bounded, actual output must equal its declaration, and malformed or trailing terms are rejected. The host receives only bounded UTF-8 metadata, checks artifact count, per-artifact and total bytes and atoms, manifest bytes, and host atom headroom, and only then creates module atoms or loads code. Compressed manifests are not accepted.

This isolation protects the host VM's validation boundary; it is not a sandbox for extension authority. Extensions remain trusted code and compiler execution retains the OS user's filesystem and network authority. Review extension source accordingly.

Git updates stage the accepted checkout and report that restart is required. Development source edits follow the same rule; there is no same-VM hot-reload compiler path.

### Declaring SDK compatibility

Extensions declare which version of `minga_sdk` they need so Minga can pick a compatible Hex release at install time and refuse incompatible git or path extensions before starting them.

For a Mix package extension, add `:minga_sdk` to `deps/0` in `mix.exs`:

```elixir
def deps do
  [
    {:minga_sdk, "~> 0.2", only: [:dev, :test], runtime: false}
  ]
end
```

When Minga installs Hex extensions, it pins `minga_sdk` to the exact version the running editor implements, so Hex selects the newest release whose requirement matches. For git and path extensions, Minga reads that `:minga_sdk` requirement from `mix.exs` before compiling or starting the extension.

For a single-file extension without a `mix.exs`, define an optional `sdk_version/0` callback on your extension module:

```elixir
def sdk_version, do: "~> 0.2"
```

If the running Minga does not satisfy the declared requirement, the extension is not started and Minga reports both the version the extension needs and the version Minga provides.

### Load Policies

By default, every extension loads eagerly at boot: compile, init, start child process, register contributions. This is correct for extensions that contribute first-paint UI (modeline segments, themes, dashboard widgets), but it means every installed extension adds to startup time, even ones the user rarely invokes.

The `load_policy` macro lets an extension declare when it should load. Minga registers lightweight stub commands and keybindings at boot without calling `init/1` or starting the child process. The first time a stub is triggered, the extension loads fully and the real handler takes over, all transparently within the same command dispatch.

```elixir
defmodule MingaTasks do
  use Minga.Extension

  # Load only when the user invokes :open_tasks
  load_policy {:on_command, [:open_tasks]}

  command :open_tasks, "Open task list",
    requires_buffer: false,
    execute: {MingaTasks.Commands, :open}

  keybind :normal, "SPC t t", :open_tasks, "Open tasks"

  @impl true
  def name, do: :minga_tasks
  # ...
end
```

**Available policies:**

| Policy | When it loads | Use for |
|--------|-------------|---------|
| `:eager` (default) | At boot, on the startup critical path | First-paint UI: modeline segments, themes, dashboard. Extensions that must be ready before the first frame. |
| `:deferred` | In the background, shortly after first paint | Extensions that should be ready soon but don't need to block the first frame. |
| `{:on_command, [atoms]}` | When any listed command is first invoked | Most extensions. Commands and keybindings appear in which-key at boot; the extension loads on first use. |
| `{:on_filetype, [atoms]}` | When a buffer with a matching filetype opens | Language-specific extensions (org-mode, markdown tools). *Reserved; stub commands autoload on invocation but filetype-open events do not yet trigger autoload automatically.* |
| `{:on_key, [{mode, key_string}]}` | When a matching key sequence is pressed | Extensions activated by a specific key chord. *Reserved; stub commands autoload on invocation but key-press events do not yet trigger autoload automatically.* |

**How it works:**

1. At boot, Minga admits the extension's isolated compiler artifact (via the validated compile cache, so this is fast for unchanged sources) and reads its schema callbacks (`__command_schema__/0`, `__keybind_schema__/0`, etc.).
2. For non-eager extensions, the Instance registers stub commands whose execute function triggers synchronous autoload through the same mailbox, then re-dispatches the command. Keybindings are registered normally because they reference command names.
3. `init/1` and `child_spec/1` are not called until the trigger fires.
4. Racing triggers join one Instance start and receive the same runtime. The stub is replaced with real handlers before the original command executes.
5. Deferred activation also uses the same Instance and checks that its captured declaration identity is still current. Stale deferred work does not activate a re-registered extension.

**What must stay eager:**

Extensions that contribute modeline segments (`modeline_segment/2`) or other first-paint UI must use `:eager`. If a lazy extension declared a modeline segment, the segment would be missing from the first frame and pop in when the extension loads, violating the "no flash of missing-then-appearing UI" guarantee. Minga does not enforce this at compile time, but the visual result of getting it wrong is obvious.

**Setting load policy from config:**

Users can also set the load policy from their config declaration, overriding the extension module's default:

```elixir
# In config.exs: make a normally-eager extension lazy
extension :my_ext, path: "~/.config/minga/extensions/my_ext",
  load_policy: {:on_command, [:my_cmd]}
```

The config `load_policy:` option takes precedence over the module's `load_policy` macro. This lets users tune loading behavior without forking the extension.

**Tradeoffs:**

- Lazy extensions still admit and load their exact VM-generation artifact at boot. First activation never recompiles the current checkout; the savings come from skipping `init/1` and the child process tree.
- First-trigger latency includes init time. For most extensions this is sub-millisecond. Extensions with expensive init (network calls, large file reads) should consider a `:deferred` policy instead, which loads in the background after first paint.
- An extension with a deliberate runtime error in `init/1` or a command handler will register its commands/keybindings normally at boot. The error surfaces only when the extension is first triggered, which is the intended behavior.

### Manifest and capabilities

Use the normal contribution macros to make declarations visible before runtime side effects run:

```elixir
command :org_cycle_todo, "Cycle TODO keyword", execute: {MingaOrg.Todo, :cycle}
keybind :normal, "SPC m t", :org_cycle_todo, "Cycle TODO", filetype: :org
modeline_segment :org_status, side: :right do
  nil
end
capability :ui, [:modeline]
```

Capabilities stay in declaration order. If you declare the same capability more than once, the manifest keeps every entry.

`Minga.Extension.manifest(MyExtension, :path)` returns a `%Minga.Extension.Manifest{}` with `:name`, `:description`, `:version`, `:source`, `:commands`, `:keybindings`, `:modeline_segments`, and `:capabilities`. Capabilities are stored as an ordered list of `{family, value}` tuples, so duplicate declarations stay visible. The shape is append-only. Future Minga releases may add fields, but existing fields keep their meaning.

`Minga.Extension.manifest/2` and `Minga.Extension.Manifest.from_module/2` call declaration callbacks directly, so callback failures can raise or exit. The extension supervisor catches those failures during startup and turns them into load errors instead.

### Lifecycle telemetry

Minga emits lifecycle telemetry for extension load, init, child start, stop, reload, cleanup, and crash/restart count. Handlers should listen for `[:minga, :extension, :lifecycle, :stop]` span events and read `metadata.extension` and `metadata.phase`. Crash/restart count uses `[:minga, :extension, :lifecycle, :crash_restart_count]` with `%{count: count}`.

Slow lifecycle phases are logged through `Minga.Log` with the extension name and phase. This gives users a path to answer "which extension slowed startup or reload?" without putting arbitrary extension callbacks in render or input hot paths.

### Runtime callback boundary

Commands, modeline segments, picker source callbacks, sidebar action MFAs, declared editor events, and extension-owned typed effect execution callbacks enter through one extension-only invocation contract. A callback that returns normally is different from a callback that could not run or failed while running. Minga reports exceptions, throws, exits, unavailable source code, and invalid domain returns before applying the adapter's documented fallback. Typed effects remain isolated in scheduler workers; callback containment becomes an explicit failed effect outcome rather than a worker crash.

That distinction matters most for ordered events. Declare one handler module and the families it accepts:

```elixir
defmodule MingaGitTools do
  use Minga.Extension

  editor_event_handler MingaGitTools.Events,
    [:buffer_saved, :editor_action, :source_unload],
    priority: 200
end
```

The handler implements `MingaEditor.Extension.EventHandler.handle_editor_event/2` and returns either `{:handled, state}` or `:not_matched`.

- `:editor_action` is first match. A successful `:not_matched` tries the next lower-priority handler. A failure stops dispatch, so a broken high-priority handler cannot accidentally hand the action to another extension.
- `:buffer_saved` fans out in priority order. Successful handlers thread their state forward. A later failure is reported, and remaining handlers still run from the last successful state.
- `:source_unload` runs only handlers owned by the source being stopped. It has the same state-preserving fan-out behavior and runs before registrations disappear.

These are the only public runtime event families. Worker results and process-down messages stay inside the effects and OTP owners that created them. Do not route arbitrary mailbox messages through a generic extension event wrapper.

An extension failure fallback may keep prior state, return an empty collection, or hide one malformed modeline segment, depending on the domain. It never means the callback declined. `:not_matched` is reserved for an event callback that actually ran and chose not to handle the event. Lifecycle schema callbacks and `init/1` remain load-time operations and do not use this runtime contract.

### Hot-path rule

Extensions must publish cached data, snapshots, or declarative registrations. Input and render paths read registries and snapshots; they do not call arbitrary extension code per keystroke or frame.

The current `modeline_segment/3` callback is the narrow compatibility exception: it runs from a render path, so it must be cheap and read cached state only. Stateful or slow modeline data should be computed by the extension process ahead of time and exposed as a cached value. Future richer status/sidebar APIs should publish semantic snapshots instead of render callbacks.

Rich GUI features should publish semantic payloads that Minga's central protocol encoders and native frontend adapters understand, not raw GUI opcodes or raw terminal cells.

### Feature-owned UI state

Use feature-owned state when a UI feature needs per-workspace state but should not add a permanent field to `MingaEditor.Session.State`. Good examples are sidebar visibility, selected tree rows, drag state, panel filters, or cached UI projections. This state lives with the current workspace or tab snapshot, so switching tabs restores it with the rest of the editing context.

Feature state is keyed by source and feature id. Built-in code uses `:builtin` or `:config`. Extensions use `{:extension, extension_name}`. The feature id is an atom owned by that source.

```elixir
@source {:extension, :my_sidebar}
@feature :sidebar

def toggle_sidebar(state) do
  MingaEditor.State.update_feature_state(
    state,
    @source,
    @feature,
    %{visible?: false, selected: nil},
    fn sidebar -> %{sidebar | visible?: not sidebar.visible?} end
  )
end

def selected_path(state) do
  case MingaEditor.State.get_feature_state(state, @source, @feature) do
    nil -> nil
    sidebar -> sidebar.selected
  end
end

def close_sidebar(state) do
  MingaEditor.State.drop_feature_state(state, @source, @feature)
end
```

Missing state means inactive. Layout, input routing, render, GUI emit, and command code should treat `nil` as "this feature is not present" and fall back to normal buffer space. Do not pattern match on raw feature-state maps in random modules. Use the helpers on `MingaEditor.State` when you are transforming editor state, or `MingaEditor.Session.State` when you are already working with a workspace snapshot.

Feature state is not daemon-global runtime state. If your extension needs a long-lived process, cache, worker queue, connection, or subscription, keep that in your extension's own GenServer or supervision tree via `child_spec/1`. Use feature state only for UI state that belongs to a workspace or tab.

Disable and cleanup are source-owned. When an extension stops, fails, or is disabled, Minga removes only feature state owned by `{:extension, extension_name}` from the live workspace and saved workspace snapshots. State owned by other extensions, config, or built-in features remains intact. Config reload removes config-owned presentation when replacing config declarations; extension presentation follows the owning extension lifecycle rather than a competing reload path.

### Panel contributions

Publish a panel from `init/1` or a callback Minga invokes for your extension. The call selects the Editor and activation from that invocation, not from the focused window or the name alone. A process your extension starts does not inherit the invocation. Use `AsyncJob` for slow work and publish updates from its Editor result callback.

```elixir
:ok = Minga.Extension.Panel.set(:build_health, "status", %{
  title: "Build health",
  position: :right,
  size: {:percent, 28},
  content: [{:key_value, [{"Unit tests", "Passing"}]}],
  actions: [
    %{id: "refresh", label: "Refresh build", kind: :primary},
    %{id: "rerun", label: "Run tests", enabled?: false}
  ],
  action_handler: {BuildHealth, :handle_panel_action}
})
```

A handler receives `(state, action_id, context)` plus any declared extra arguments. A plain footer action receives `context.contribution_id`, `context.row_id` set to `0`, and the action's private metadata in `context.payload`. For an enabled footer button that needs to send a payload, declare `native_input: {:payload, row_id, aux_id, bytes}`. Use unsigned 64-bit IDs and 0 to 65,535 bytes of valid UTF-8. The handler receives that exact tuple in `context.native_input` and its row ID in `context.row_id`. An empty string still uses the declared payload input. The original `context.payload` map stays in the Editor for both forms.

Return the updated Editor state or an `AsyncJob.propose/4` result. An action with `editor_action` may use a registered Editor command instead. An extension command must belong to the panel's activation in the same Editor. A displayed action cannot invoke a replacement command registration, so publish a new panel revision after changing the command. Two panels can both declare `"refresh"` and still invoke their own handlers. Disabled controls remain visible but cannot invoke a handler. Hiding a panel invalidates its displayed actions, even if you immediately show it again.

`set/3`, `show/2`, `hide/2`, `remove/2` and `remove_all/1` return `:ok` on success or `{:error, reason}`. A missing or different invocation returns `:publication_context_unavailable`; a retired activation returns `:stale_activation`; an ended Editor host returns `:publication_host_unavailable`. A concurrent replacement may return `:stale_contribution` instead of editing the replacement. A malformed publication returns a validation error and leaves the last good contents and actions intact.

Use UTF-8 strings without NULs for IDs and presentation text. Sizes are `{:lines, 1..65_535}` or `{:percent, 1..100}`. Titles, action labels and table cells use at most 65,535 bytes each. Action IDs use 1–255 bytes, must be unique within the card and cannot be `"link"` for a footer action. Each card accepts up to 255 actions, 255 cells per table row, and 4,096 projected content blocks. Minga also bounds nested data and the total publication to 1 MiB. Positions are `:bottom`, `:right` and `:float`.

`agent_ui` declares semantic panels, dashboard sections and transcript enrichments. Minga replaces that source's semantic declarations as a batch; a rejected batch leaves the previous batch untouched. Local IDs may repeat across contribution families and sources. In `MingaEditor.Agent.SemanticUI.Registry.publish` and `unregister`, use `{surface, id}` if your source uses an ID on multiple semantic surfaces. A bare ambiguous ID returns `{:error, {:ambiguous_agent_ui_id, id}}`. An unscoped `get` returns `nil` when several entries share its ID.

Restarting the extension's supervised child keeps the same activation and current publications. Disabling or reactivating the extension withdraws its old panels and actions. If the Editor generation restarts, its old offers and publications are retired; the live extension can publish under the replacement scope from a fresh Minga callback.

<a id="focused-panel-shortcuts"></a>

#### Focused panel shortcuts

Use the publication ID from `Panel.set/3` or the semantic `agent_ui` declaration. Ordinary and semantic panels have different scopes even when both use `"status"` and both offer `"refresh"`:

```elixir
keybind {{:panel, "status"}, :normal}, "r", :refresh_build, "Refresh build",
  panel_action: "refresh", default: true

keybind {{:semantic_panel, "status"}, :normal}, "r", :refresh_review, "Refresh review",
  panel_action: "refresh", default: true
```

Minga runs the action the focused panel displays, with the same context as clicking its enabled button. A shortcut cannot invoke a payload-bearing action. It also cannot target an unacknowledged panel, another panel with the same action ID, or a replacement that appeared after the key was pressed. Moving focus to a different panel changes which keys Which-key and `SPC h k` report. Users can override a key with `bind {{:panel, "status"}, :normal}, "x", :refresh_build, "Refresh build"` without changing the semantic panel's bindings.

### Sidebar contributions

Use sidebar contributions for persistent left-side UI such as file trees, symbol outlines, bookmarks, search results, and source-control lists. A sidebar contribution has two parts: stable metadata registered once, and cached snapshots published whenever the extension state changes.

```elixir
source = {:extension, :my_outline}

:ok = MingaEditor.Extension.Sidebar.register(source, %{
  id: "my_outline",
  display_name: "Outline",
  description: "Symbols in the current file",
  placement: :left,
  priority: 40,
  preferred_width: 32,
  visible?: true,
  focused?: false,
  semantic_kind: "generic_tree",
  icon: "list.bullet",
  action_handler: {MyOutline.Actions, :handle_sidebar_action}
})

:ok = MingaEditor.Extension.Sidebar.publish_snapshot(source, "my_outline", %{
  rows: [
    %{id: "mod", text: "MyModule", icon: "symbol", indent: 0, selected?: true},
    %{id: "fun", text: "render/1", indent: 1, badge: "2"}
  ]
})
```

Call `Sidebar.focus(source, "my_outline")` to show the sidebar and request keyboard focus. The Editor updates the visible rail, File Tree focus and keymap scope together. An open modal keeps its keyboard input, and dismissing it reveals the current rail selection. Call `set_visible/3` to show a sidebar without requesting focus or to hide and unfocus it. Call `set_focused/3` to focus a visible sidebar or release its focus without hiding it.

Publish semantic rows with optional string IDs, text, icons, indentation, selection and active flags, badges, git status, and diagnostics. Use `selected_id` and `active_id` to refer to unique logical row IDs, or mark a row with `selected?: true` or `active?: true`. Use `status: :empty` or `status: :error` and a `message` for an empty or failed fetch. Minga derives the fingerprints and assigns strictly increasing positive native row IDs in display order. A native action carries the displayed offer and row ID. A supplied unique string ID appears as `context.item_id`. A row without an ID still has a `context.row_id` within that offer. Ambiguous IDs, retired offers and unknown or disabled controls cannot trigger a callback.

Use `Snapshot.control/1` for toolbar, filter, footer and row-action controls. A `:filter` control named `"set_query"` accepts UTF-8 query text, including an empty query, in `context.payload`. Row actions receive `context.control_value` when the displayed row declares a matching control. Return the new editor state or return `{:schedule, state, async_job}` to run slow work in a supervised worker. Pointer input continues through the sidebar action handler. Set `:notify_on_close?` to receive `"close"` once after the Editor hides and unfocuses the sidebar.

<a id="focused-sidebar-shortcuts"></a>

#### Focused sidebar shortcuts

Bind a key to the same action that a user can click. Inside the extension module that registers the sidebar, declare static entries in the existing `keybind` DSL:

```elixir
keybind {{:sidebar, "my_outline"}, :normal}, "q", :outline_close, "Close outline",
  sidebar_action: "close", default: true

keybind {{:sidebar, "my_outline"}, :normal}, "r", :outline_refresh, "Refresh outline",
  sidebar_action: "refresh", default: true
```

Use the ID you passed to `Sidebar.register/2`. The command atoms name bindings for config and Help; don't register separate command callbacks for them. Minga supplies Close. To offer Refresh, publish `%{action_id: "refresh", label: "Refresh"}` in the snapshot's `controls` and handle `"refresh"` in the same action handler used for a click. If Refresh is disabled or absent from the displayed snapshot, its shortcut cannot run. Close hides the sidebar before calling the opt-in notification; the handler does not need to hide it again.

These bindings apply to the rail that has the Editor's keyboard focus. Which-key and `SPC h k` show the effective scoped bindings. Users can replace a key with `bind {{:sidebar, "my_outline"}, :normal}, "r", :outline_close, "Close outline"`. The leader starts with unmodified Space. `TAB`, `S-TAB`, `RET`, and `ESC` belong to the host on extension sidebars and panels, so declarations and overrides reject them anywhere in a focused shortcut. Pending input and text entry retain their normal owners. A delayed key or unfinished sequence cannot acquire a different sidebar or a later snapshot.

Use SDK 0.3.0 or later for these declarations. Upgrade the extension before upgrading from a host that forwards raw sidebar `"key"` actions. If you support SDK 0.2.2 and 0.3.0 in one extension, select the static declarations once at admission using the running host's SDK version. Keep the raw handler for the 0.2.2 host only; the 0.3.0 host does not forward it. Test both with the same extension revision installed through Git or a path. Maintainers releasing an extension that requires the new SDK should publish that SDK first, following [the SDK release instructions](https://github.com/getminga/minga/blob/main/docs/RELEASING.md#sdk).

If your extension's SDK requirement still accepts 0.2.2 or you omit the requirement, every sidebar with an action handler needs a focused declaration for its own ID or an explicit `pointer_only?: true` in `Sidebar.register/2`. Choose pointer-only for a sidebar whose actions are available through pointer controls and need no extension shortcuts. Host controls such as Escape still work. A missing declaration fails setup with the sidebar ID and both ways to fix it.

Users can find your sidebar with `SPC o s` or **Open → Sidebars**, even when it is hidden. Selecting it sends `"activate"` to show or focus it. Selecting it again while it is active sends `"toggle"`. One source owns each public sidebar ID in an Editor. A different source cannot take that ID, and unregistering or retiring a contribution affects only the editor and activation that owned it.

A snapshot accepts up to 4,096 rows, 255 header controls, 255 controls per row and 1 MiB of serialized input. Indentation accepts 0 through 255. Icons, control keys and control action IDs accept up to 255 UTF-8 bytes. Other text fields accept up to 65,535 UTF-8 bytes. A sidebar title accepts up to 65,529 UTF-8 bytes so its close hint can include the title. Width accepts 1 through 65,535 columns and badge and diagnostic counts accept 0 through 4,294,967,295. Invalid data returns `{:error, reason}` and leaves the last valid publication in place. Common errors include `{:invalid, field}`, `{:duplicate_sidebar_id, id, owner}`, `{:reserved_sidebar_id, id}`, `{:owned_by, owner}`, `:sidebar_hidden`, `:not_found`, `:stale_activation`, `:stale_contribution` and `:publication_context_unavailable`.

Select a replacement by ID from trusted config with `MingaEditor.Extension.Sidebar.replace("sessions", "my_sidebar")`. You can select it before an installed extension starts. Launches use the default until the provider registers its sidebar and action handler. Sessions is the first built-in slot to support replacement. Use `nil` as the second argument to restore the default, or remove the selection and reload config. The replacement publishes rows under its own ID. Actions on a displayed row stay tied to that sidebar's current offer.

The replacement receives `"activate"`, `"toggle"`, and targeted `"reveal"` actions through its normal handler. A notification reveal includes `item_id` and `origin: :notification`. Return `:unhandled` before changing state to delegate a logical action to the stock implementation. For approval review, put the exact approval offer in the row control's `value`. The handler receives it as `context.control_value` from the displayed row. Changing the value rotates the sidebar's offer, and Minga's review workflow checks that the approval offer is still current.

Use `advise` with `{:sidebar, id, action}` to change a single named action. The three-argument around callback receives the continuation, editor state, and action context. It can call the same implementation Minga selected.

```elixir
advise :around, {:sidebar, "sessions", "view_diff"}, fn review, editor, context ->
  Minga.Log.info(:editor, "Opening the approval review for #{context.item_id}")
  review.(editor)
end
```

---

## Commands

Commands are named functions that users invoke via keybindings or the command palette (`SPC :`). Every command is a `fn(state) -> state` function: it receives the full editor state, does something, and returns the (possibly modified) state.

```elixir
Minga.Command.Registry.register(
  Minga.Command.Registry,
  :org_cycle_todo,                     # unique atom name
  "Cycle TODO keyword on heading",     # shown in command palette
  &MyExtension.Todo.cycle/1            # fn(state) -> state
)
```

The state map contains `buffers.active` (the active buffer's PID), `vim.mode`, window layout, and everything else. You'll mostly interact with the buffer through `Buffer` (covered below).

**Naming convention:** Prefix your command names with your extension's domain to avoid collisions. `:org_cycle_todo`, not `:cycle_todo`.

---

Set `agent_help: true` on a command with a literal name and public description to let an admitted agent find it with `minga_help`. The provider can receive those two labels, the generic admitted extension origin, effective keys and dispatch eligibility. Local Help still includes commands that do not opt in. Looking up a lazy command reads the declaration admitted by this Minga process. The lookup leaves the extension dormant and follows the running extension's lifecycle when it is removed or replaced.

## Keybindings

Bind key sequences to commands. Bindings can be scoped to a filetype so they only activate (and only appear in which-key) when the right kind of file is focused.

```elixir
bind = &Minga.Keymap.Active.bind/5

# SPC m is the conventional "local leader" for filetype-specific commands
bind.(:normal, "SPC m t", :org_cycle_todo, "Cycle TODO", filetype: :org)
bind.(:normal, "SPC m x", :org_toggle_checkbox, "Toggle checkbox", filetype: :org)

# Alt+hjkl for structural editing (evil-org convention)
bind.(:normal, "M-h", :org_promote_heading, "Promote heading", filetype: :org)
bind.(:normal, "M-l", :org_demote_heading, "Demote heading", filetype: :org)

# Global bindings (no filetype: option)
bind.(:normal, "SPC X", :quick_capture, "Quick capture")
```

**Key notation:** `SPC` (space), `C-` (ctrl), `M-` (alt/meta), `TAB`, `S-TAB` (Shift+Tab), `RET` (enter), `ESC`. Multi-key sequences are space-separated: `"SPC m e h"`.

**Filetype scoping** is the key feature here. Without it, your org-mode bindings would shadow global bindings for every file. With `filetype: :org`, they only exist in the org context.

In Normal mode, a filetype-scoped `S-TAB` binding runs when you press Shift+Tab in that filetype. Use `SPC m S-TAB` if you want it under the local leader instead.

Use `default: true` when an extension key should yield to the same key in the user's config. The command still registers and can be invoked from Help or bound to another key.

Use `native_gui_group:` when a global Normal-mode leader command needs a group of related choices on native GUIs. The following declares `SPC V` as a command in the terminal and as the View group on native GUIs. The short keys in the group are relative to `SPC V`. A key users bind explicitly inside the group keeps its binding.

```elixir
keybind :normal, "SPC V", :viewer_open, "Open viewer",
  default: true,
  native_gui_group: {"View", [
    {"f", :viewer_open, "Open viewer"},
    {"s", :viewer_toggle_split, "Toggle split"}
  ]}
```

---

## Config Advice

The advice system lets you wrap, intercept, or replace any existing command. This is how extensions add filetype-specific behavior without forking the command. If you've used Emacs's `define-advice`, this is the same idea.

```elixir
# Run something after every save
Minga.Config.Advice.register(:after, :save, fn state ->
  Minga.Editor.log_to_messages("Saved!")
  state
end)

# Let the normal newline run outside an Org list, then refresh the marker.
Minga.Config.Advice.register(:around, :insert_newline, fn execute, state, on_completion ->
  if org_list_context?(state) do
    insert_list_continuation(state)
  else
    on_completion.(execute.(state), &refresh_line_marker/1)
  end
end)
```

Four phases are available:

| Phase | Arity | What it does |
|-------|-------|--------------|
| `:before` | 1 | Transforms state before the command runs |
| `:after` | 1 | Transforms state after the command finishes |
| `:around` | 2 or 3 | Receives `(execute_fn, state)` and, for editor commands, optionally `on_completion`. You decide if and how the command runs |
| `:override` | 1 | Replaces the command entirely. The original never executes |

Editor command advice receives and returns editor state. A synchronous command returns its completed state from `execute.(state)`. A parser-backed command, such as `:insert_newline`, may return before it has applied the edit. If your advice needs the result, return `on_completion.(execute.(state), callback)`. The callback receives the completed state before later input runs. It runs immediately for a synchronous command and is skipped if a suspended command is canceled or its target becomes stale. In the example, `refresh_line_marker/1` can read the newline and its indentation.

Tool advice uses the same registration API, but `:around` still takes two arguments and both `:around` and `:override` return an explicit invocation result:

```elixir
Minga.Config.Advice.register(:around, :read_file, fn execute, state ->
  case execute.(state) do
    {:returned, next_state, {:ok, content}} ->
      {:returned, Map.put(next_state, :bytes_read, byte_size(content)), {:ok, content}}

    {:returned, next_state, result} ->
      {:returned, next_state, result}

    {:skipped, _next_state} = skipped ->
      skipped
  end
end)
```

The complete tool outcome is `{:returned, advice_state, result}` or `{:skipped, advice_state}`. A bare state map from tool `:around` or `:override` advice means skipped; it is never interpreted as a tool result. A skipped invocation returns `{:error, :no_result}` to the tool caller. The core always receives the arguments that passed approval and hook checks, even if before or around advice transforms its separate advice-state map.

Existing tool `:before` and `:after` callbacks do not need a signature change. They still receive and return only the advice-state map:

```elixir
Minga.Config.Advice.register(:before, :read_file, fn state ->
  Map.put(state, :started_at, System.monotonic_time())
end)

Minga.Config.Advice.register(:after, :read_file, fn state ->
  Map.put(state, :finished_at, System.monotonic_time())
end)
```

Tool-specific around callbacks that previously treated `execute.(state)` as a bare state map must pattern-match and return the tagged outcome as shown above. Editor command callbacks continue to use the original bare-map contract.

Advice callbacks are crash-isolated. Failed editor advice retains its existing behavior. Failed or invalid tool before/after advice preserves the prior advice state and tool result; failed or invalid tool around/override advice skips the invocation without retrying an already executed core.

---

## Config Options

Extension options are declared with the `option/3` macro in your module (see [The Extension Behaviour](#the-extension-behaviour) above) and configured by users in the extension declaration. No flat `set` calls, no namespace collisions, no separate DSL.

**Declaring options** (in your extension module):

```elixir
option :conceal, :boolean,
  default: true,
  description: "Hide markup delimiters and show styled content"

option :pretty_bullets, :boolean,
  default: true,
  description: "Replace heading stars with Unicode bullets"

option :heading_bullets, :string_list,
  default: ["◉", "○", "◈", "◇"],
  description: "Unicode bullets for heading levels"
```

**User configuration** (in `config.exs`, grouped under the extension):

```elixir
extension :minga_org, git: "https://github.com/getminga/minga-org",
  conceal: false,
  pretty_bullets: true,
  heading_bullets: ["•", "◦"]
```

Values are validated against your declared types at load time. Setting `:conceal` to `"yes"` gives a clear error telling the user it must be a boolean. Unknown keys produce a warning log.

Two extensions can both declare a `:conceal` option without conflict. Options are namespaced under the extension name in ETS.

**Supported types:** `:boolean`, `:pos_integer`, `:non_neg_integer`, `:integer`, `:string`, `:string_or_nil`, `:string_list`, `:atom`, `{:enum, [atoms]}`, `:map_or_nil`, `:any`.

**Reading values at runtime:**

```elixir
Minga.Config.Options.get_extension_option(:minga_org, :conceal)
# => false

# With filetype override support:
Minga.Config.Options.get_extension_option_for_filetype(:minga_org, :conceal, :org)
```

**Setting values at runtime** (e.g., from a toggle command):

```elixir
Minga.Config.Options.set_extension_option(:minga_org, :conceal, false)
```

**Overriding per filetype** (e.g., disable conceal only for org files):

```elixir
Minga.Config.Options.set_extension_option_for_filetype(:minga_org, :org, :conceal, false)
```

**Overriding at runtime** (e.g., from a toggle command):

```elixir
Minga.Config.Options.set_extension_option(:minga_org, :conceal, false)
```

---

## Picker

Use a picker when an extension needs the user to choose from a list. Implement `MingaEditor.Extension.Picker.Source` and open it from an extension command. The editor handles filtering, keyboard and mouse input, and presentation on both frontends.

This picker opens one of the note files supplied by the command:

```elixir
defmodule MyExtension.NotesPicker do
  @behaviour MingaEditor.Extension.Picker.Source

  alias MingaEditor.Extension.EditorAPI
  alias MingaEditor.Extension.Picker.Item

  @impl true
  def title, do: "Open note"

  @impl true
  def candidates(paths, :start) do
    items = Enum.map(paths, fn path -> %Item{id: path, label: Path.basename(path)} end)
    {:ok, items, :done}
  end

  @impl true
  def preview(%Item{id: path}, _paths), do: {:file, path}

  @impl true
  def on_select(state, %Item{id: path}, _paths), do: EditorAPI.open_file(state, path)
end
```

From a command callback, call `MingaEditor.Extension.Picker.open(state, MyExtension.NotesPicker, absolute_paths)`. The picker passes the original arguments to the source. Capture the path or repository at open time, not after the user selects an item.

`candidates/2` and `preview/2` run outside the editor process. For a long list, return `{:more, cursor, item}` instead of `:done`. The editor requests `{:continue, cursor}` only when the user activates that row. It keeps the existing results. Selection and alternative actions run after dismissal. See [`Picker.Source`](https://hexdocs.pm/minga_sdk/MingaEditor.Extension.Picker.Source.html) for preview, fallback, and the secondary actions (`actions/2`) the picker's act menu (`⌃.`) lists.

---

## Prompt

Use a text prompt when the user must enter a value, or a confirmation when you need an explicit Yes or No. The editor closes the prompt before calling the handler with the original arguments.

This text prompt jumps to a line in the file captured by the command, even if another buffer becomes active in the meantime:

```elixir
defmodule MyExtension.JumpPrompt do
  @behaviour MingaEditor.Extension.Prompt.Handler

  alias MingaEditor.Extension.EditorAPI
  alias MingaEditor.Extension.Prompt

  def open(state, path) do
    case Prompt.text(state, __MODULE__, path, label: "Go to line: ", default: "1") do
      {:ok, updated} -> updated
      {:error, _reason} -> EditorAPI.notice(state, "Could not open the line prompt")
    end
  end

  @impl true
  def on_submit(state, text, path) do
    case Integer.parse(text) do
      {line, ""} when line > 0 -> EditorAPI.navigate_to(state, path, line - 1)
      _ -> EditorAPI.notice(state, "Enter a positive line number")
    end
  end
end
```

For a Yes/No prompt, call `Prompt.confirm/4` and implement `on_confirm(state, decision, args)`. Only `:accepted` authorizes the operation. A No or Escape produces `:canceled`; unloading the extension dismisses the prompt without invoking the handler. Use `admission: :if_idle` when a background result should not replace an active modal.

## Virtual buffers

Use `MingaEditor.Extension.VirtualBuffer` to create and maintain source-owned read-only buffers without managing process lifecycles or internal decoration structs directly. Pass a `%MingaEditor.Extension.VirtualBuffer.Spec{}` with required `:title` and `:content`, plus optional `:key`, `:filetype`, `:filename_hint`, `:decorations`, `:cursor`, `:activate?`, and `:meta`.

```elixir
alias MingaEditor.Extension.VirtualBuffer
alias MingaEditor.Extension.VirtualBuffer.Decoration
alias MingaEditor.Extension.VirtualBuffer.Spec

spec = %Spec{
  title: "Report [preview]",
  key: :my_report,
  filename_hint: "report.ex",
  content: "ok\nwarn\n",
  decorations: [
    Decoration.highlight({0, 0}, {0, 2}, :diff_added),
    Decoration.annotation(1, "check", kind: :inline_pill, role: :warning),
    Decoration.row_background(0, :diff_added)
  ],
  activate?: false,
  meta: %{version: 1}
}

{:ok, state, buffer_pid} = VirtualBuffer.open(state, spec)
```

Keys are scoped to the calling extension source. Calling `VirtualBuffer.open/2` with a matching live key reuses the buffer in place when the title matches, and opens a replacement before closing the old buffer when the title changes. `VirtualBuffer.update/3` accepts either a pid or a key and updates content and decorations atomically without stealing focus; when passed a keyword list or map that omits `:decorations`, existing decorations are preserved, while passing `decorations: [...]` or a `%Spec{}` replaces them. Invalid titles, content, decorations, or cursors return `{:error, {:invalid_title, _}}`, `{:error, {:invalid_content, _}}`, `{:error, {:invalid_decoration, _}}`, or `{:error, {:invalid_cursor, _}}` before touching any buffer process. Because `:editor_action` and `:buffer_saved` handlers run in a short-lived worker process, open virtual buffers from registered commands or `AsyncJob.on_result/3` (which run on the editor process and keep buffer monitors and ownership attached to the editor) rather than directly inside an event handler worker. `VirtualBuffer.find/2`, `VirtualBuffer.get_meta/2`, `VirtualBuffer.list/1`, and `VirtualBuffer.close/2` only expose buffers owned by the calling extension. Unloading the extension automatically stops and retires every virtual buffer it owns.

`MingaEditor.Extension.VirtualBuffer.Decoration` supports semantic theme roles (`:diff_added`, `:diff_added_word`, `:diff_removed`, `:diff_removed_word`, `:fold`, `:muted`, `:accent`, `:warning`, `:error`), explicit keyword or map face styles on highlights, `:inline_pill`, `:inline_text`, and `:gutter_icon` line annotations, and full-row backgrounds keyed by role or 24-bit RGB integer.

## Async jobs

Use `MingaEditor.Extension.AsyncJob` for general background work that should run outside the editor mailbox. Implement `MingaEditor.Extension.AsyncJob.Handler` (`run/1` and `on_result/3`, plus optional `on_start/2` and `on_stale/3`), then call `AsyncJob.propose/4` and return `{:schedule, state, job}` from an extension command, `:editor_action`, or `:buffer_saved` callback.

`run/1` cannot publish panels or semantic UI. Publish from the Editor callbacks instead. A job launched from a panel action, including a command-backed action, can start and deliver its result only while its originating panel revision is current. If another publisher replaces or hides that card during the result callback, further publication and the returned Editor state are discarded. The callback can refresh its own panel before returning; other side effects it has already performed are not rolled back.

```elixir
alias MingaEditor.Extension.AsyncJob

case AsyncJob.propose(state, MyExt.Worker, %{path: path},
       key: {:scan, path},
       policy: :single_flight,
       scope: :workspace,
       timeout_ms: 15_000,
       busy_message: "Scan is already running"
     ) do
  {:ok, job} -> {:schedule, state, job}
  {:error, _reason} -> state
end
```

Both arguments and keys must be plain immutable data (atoms, numbers, bitstrings, lists, tuples, and non-struct maps). Supported policies are `:single_flight` (default), `{:fifo, 0..64}`, `:latest_wins`, and `{:coalescing, 1..64}`. Supported scopes are `:none`, `:workspace` (default), `:active_buffer`, and `:active_path_or_workspace`. Timeouts default to `30_000` ms and are capped at `300_000` ms. When a completed job's scope no longer matches, the result is marked stale and `on_stale/3` runs if exported while the extension activation is still live. Call `AsyncJob.cancel/2` to cancel a caller-owned job by key.

## Notifications

Use `MingaEditor.Extension.Notification` to publish structured notifications scoped to your extension source. IDs are automatically namespaced as `"ext:<extension_name>:<id>"` and tagged with `owner_source` so unloading the extension removes only its own notifications.

```elixir
alias MingaEditor.Extension.Notification

state =
  Notification.publish(state, "Sync failed",
    id: :sync_status,
    level: :error,
    body: "Could not reach remote host",
    actions: [%{id: :retry, label: "Retry", dispatch: {:job, retry_job}}],
    notice?: true
  )
```

Supported levels are `:info` (default), `:success`, `:warning`, and `:error`. Options include `:id`, `:level`, `:body`, `:source_label`, `:auto_dismiss_ms`, `:actions`, and `:notice?`. Action dispatches accept `{:command, command}`, `{:event, event, payload}`, `{:job, proposal}` (validated to belong to the calling extension source), or `nil`. Clicking a `{:job, proposal}` action dismisses the notification and submits the job. Call `Notification.dismiss/2` to remove one of your extension's notifications by its local ID. Both `Notification.publish/3` and `Notification.dismiss/2` raise `ArgumentError` when called outside an extension callback or given an invalid level, invalid options, or a foreign or invalid `{:job, proposal}` dispatch, matching `Picker.open/3`.

`EditorAPI.viewport_cols/1` returns the active frontend viewport width in columns, and `EditorAPI.gui?/1` reports whether the active frontend is a native GUI.

## Repository operations

For repository operations that can block, propose a `MingaEditor.Extension.RepositoryJob` with an absolute repository root and immutable arguments. Return the proposal from the command or editor action. `run/2` performs the work in a supervised process. `on_result/4` updates the editor only while the same extension activation and project are current. The host owns the Git sidebar and rendered diff buffers; [`GitStatus`](https://hexdocs.pm/minga_sdk/MingaEditor.Extension.GitStatus.html) and [`GitDiff`](https://hexdocs.pm/minga_sdk/MingaEditor.Extension.GitDiff.html) provide their public operations.

A Git diff origin also identifies the comparison: `:unstaged` uses the index and working text, and `:staged` uses HEAD and the index. For an unmerged path, pass HEAD and worktree text as a `:conflict` preview. Do not stage or revert hunks from a conflict preview.

---

## Buffer Operations

Use `EditorAPI.active_buffer/1` to get the active buffer PID. It returns `nil` when there is no live buffer. Do not read fields from editor state. Read and write through `Minga.Buffer`:

```elixir
buf = MingaEditor.Extension.EditorAPI.active_buffer(state)

# Reading
{line, col} = Minga.Buffer.cursor(buf)
lines = Minga.Buffer.lines(buf, start_line, count)
total = Minga.Buffer.line_count(buf)
filetype = Minga.Buffer.filetype(buf)
path = Minga.Buffer.file_path(buf)

# Writing (use apply_edit for all text changes)
Minga.Buffer.apply_edit(buf, start_line, start_col, end_line, end_col, new_text)

# Batch edits (multiple ranges, applied as one undo entry)
Minga.Buffer.apply_edits(buf, [
  {{start_line, start_col}, {end_line, end_col}, new_text},
  {{other_start_line, other_start_col}, {other_end_line, other_end_col}, other_text}
])

# Move the cursor
Minga.Buffer.move_to(buf, {line, col})
```

**Use `apply_edit/6` for all text changes**, even single characters. Don't loop over `insert_char` for multi-character text; that creates pathological undo stack growth and is O(n²) on the gap buffer.

`apply_edit/6` and `apply_edits/2` take zero-based line indices and byte columns, not character counts or display columns. The range includes the character at its end. A line past the buffer means the final line; a column past the line means the line end. An endpoint at the line end includes its line break, if present, but an endpoint at EOF does not consume anything past it. For example, in `* éx`, `é` starts at byte column 2 and `x` starts at byte column 4.

Both functions return `:ok` on success or `{:error, :read_only}` if the buffer is read-only. A single edit returns `{:error, :malformed_edit}` for malformed positions or text, or `{:error, :invalid_utf8}` if the result would not be valid UTF-8.

The batch sorts edits from the end of the document toward the start and applies each to the result of the previous edit. The whole batch records one undo entry. If any edit fails, the buffer stays unchanged and the error is `{:error, {:edit_failed, index, reason}}`. The zero-based `index` refers to the original input list, and `reason` is either `:malformed_edit` or `:invalid_utf8`.

**Create a wrapper module.** Put all your `Buffer` calls behind a thin delegator module (e.g., `MyExtension.Buffer`). This isolates you from API changes and gives you a natural seam for [test stubs](#testing).

---

## Decorations

Decorations are visual overlays that don't modify buffer content: highlight ranges (bold, colored text), conceal ranges (hide delimiters, show replacement characters), and virtual text (inline or end-of-line annotations).

Always use `batch_decorations` for bulk updates. It defers tree rebuilding until the batch completes, preventing frame stutter when replacing many decorations at once.

```elixir
Minga.Buffer.batch_decorations(buf, fn decs ->
  # Clear your previous decorations
  decs = Minga.Buffer.Decorations.remove_group(decs, :org_markup)

  # Highlight: styled content (bold, italic, colored)
  {_id, decs} = Minga.Buffer.Decorations.add_highlight(
    decs,
    {line, start_col},
    {line, end_col},
    style: [bold: true, fg: 0x61AFEF],
    group: :org_markup
  )

  # Conceal: hide text, optionally show a replacement character
  {_id, decs} = Minga.Buffer.Decorations.add_conceal(
    decs,
    {line, start_col},
    {line, end_col},
    replacement: "•",
    group: :org_markup
  )

  decs
end)
```

**Always use a group.** The group atom (`:org_markup`, `:org_links`, `:org_pretty`) is how you clear and re-apply your decorations without touching other extensions' decorations. Each `remove_group` + batch add cycle replaces exactly your decorations. Groups are cheap; use a separate one for each visual concern.

**Style properties:** `:fg`, `:bg` (24-bit RGB integers like `0x61AFEF`), `:bold`, `:italic`, `:underline`, `:strikethrough`, `:reverse`.

### Line Annotations

Line annotations attach visual metadata to buffer lines: colored pill badges, inline dimmed text, and gutter icons. Each frontend renders them natively (GUI renders pill badges with rounded rect backgrounds; TUI renders styled text at end of line).

Three annotation kinds are supported:

| Kind | Description | Example use |
|------|-------------|-------------|
| `:inline_pill` | Colored pill badge after line content | Org tags (`:work:`, `:urgent:`), diagnostic counts |
| `:inline_text` | Styled text after line content (no background) | Git blame, inline hints |
| `:gutter_icon` | Symbol in the gutter sign column | Bookmarks, breakpoints |

```elixir
# Add annotations inside a batch_decorations call
Minga.Buffer.batch_decorations(buf, fn decs ->
  # Clear previous annotations from this group
  decs = Minga.Buffer.Decorations.remove_group(decs, :org_tags)

  # Pill badge: colored background + contrasting text
  {_id, decs} = Minga.Buffer.Decorations.add_annotation(decs, line, "work",
    kind: :inline_pill, fg: 0xFFFFFF, bg: 0x6366F1, group: :org_tags)

  {_id, decs} = Minga.Buffer.Decorations.add_annotation(decs, line, "urgent",
    kind: :inline_pill, fg: 0xFFFFFF, bg: 0xDC2626, group: :org_tags)

  # Inline text: dimmed annotation (git blame style)
  {_id, decs} = Minga.Buffer.Decorations.add_annotation(decs, line, "J. Smith, 2d ago",
    kind: :inline_text, fg: 0x888888, group: :git_blame)

  decs
end)
```

**Options:**

- `:kind` (default `:inline_pill`) -- `:inline_pill`, `:inline_text`, or `:gutter_icon`
- `:fg` (default `0xFFFFFF`) -- foreground color, 24-bit RGB
- `:bg` (default `0x6366F1`) -- background color, 24-bit RGB (only used by `:inline_pill`)
- `:group` -- atom for bulk removal via `remove_group/2`
- `:priority` (default `0`) -- ordering when multiple annotations share a line (lower first)

Annotations are line-anchored: they automatically shift when lines are inserted or deleted above them. Deleting the line an annotation is on removes the annotation.

---

## Language Packs

Language support is owned by language packs. A pack is a normal extension module that lists language definition modules and registers their `%Minga.Language{}` structs with a source tag. That source tag is what makes disable safe: unloading the pack removes the whole language record, so the language name, file extensions, exact filenames, shebang mappings, devicon, grammar metadata, formatter, and LSP defaults disappear together.

```elixir
defmodule MyLanguages do
  use Minga.Extension

  @languages [MyLanguages.Astro]

  @impl true
  def name, do: :my_languages

  @impl true
  def description, do: "Project language definitions"

  @impl true
  def version, do: "0.1.0"

  @impl true
  def init(_config) do
    case Minga.Extensions.LanguagePacks.register_pack(__MODULE__) do
      :ok -> {:ok, %{languages: length(@languages)}}
      {:error, reason} -> {:error, reason}
    end
  end

  def language_modules, do: @languages
end

defmodule MyLanguages.Astro do
  def definition do
    %Minga.Language{
      name: :astro,
      label: "Astro",
      comment_token: "// ",
      extensions: ["astro"],
      icon: "\u{E6B3}",
      icon_color: 0xFF5D01,
      grammar: "astro"
    }
  end
end
```

If you add a language to Minga itself, create a language module inside the bundled pack and add that module to the pack's `language_modules/0` list. Do not edit a central registry list or add hardcoded filetype maps in core.

---

## Tree-Sitter Grammars

Extensions can ship tree-sitter grammar source files and have Minga compile and load them at runtime. One call does everything: compile, cache, load, register filetype, send highlight query.

```elixir
Minga.Language.register(
  "org",
  "/path/to/tree-sitter-org/src",
  highlights: "/path/to/queries/org/highlights.scm",
  injections: "/path/to/queries/org/injections.scm",
  filetype_extensions: [".org"],
  filetype_atom: :org
)
```

This single call handles the full pipeline:

1. **Compiles** the grammar's `parser.c` (and optional `scanner.c`) into a platform-appropriate shared library (`.dylib` on macOS, `.so` on Linux) using the system C compiler (`$CC`, or `cc`/`gcc`/`clang`).
2. **Caches** the compiled library at `~/.local/share/minga/grammars/` (respects `$XDG_DATA_HOME`). Subsequent startups skip recompilation when the cache is newer than sources.
3. **Loads** the shared library into the parser Port via the `load_grammar` protocol message.
4. **Sends** highlight and injection queries to the parser.
5. **Registers** filetype mappings so `Minga.Language.detect_filetype/1` recognizes the new file extensions.
6. **Registers** the filetype-to-grammar mapping in `Minga.Language.Grammar` so buffers with the new filetype get syntax highlighting.

`Minga.Language.register/3` returns `{:error, reason}` for compilation or other synchronous setup failures. A successful `:ok` means the parser load request was accepted, not that every parser process has already applied it. Your `init/1` decides whether that should fail the extension or continue without highlighting.

The dynamic grammar registry is an ETS table (`read_concurrency: true`) initialized at application startup. Dynamic mappings take precedence over registered language definitions, so extensions can override bundled grammars when needed.

---

## Model routes

Your company runs an LLM gateway, or you already pay for a model subscription that has its own sign-in tool. You want that model in `/model` without giving up what Minga's agent does well: tool approvals, retries, compaction, live attributed edits, and saved history. A model route is the seam for that. Your extension supplies model replies; Minga keeps running the turn.

### What a route does, and what it never does

A route answers one question: given these messages and tools, what does the model say next? It receives a `MingaAgent.InferenceRoute.Request` and streams back `MingaAgent.InferenceRoute.Event` values: text, thinking, complete tool calls, usage, and a finish reason. It never runs a tool. When the model asks for a tool, Minga executes it through its normal executor and approval flow, then sends the result back to your route in the next request. A denied tool reaches your route as an error tool result. This holds for every route, so trusting a route is trusting it with the conversation text, not with your machine.

The route contract is Minga's own. Every value a route sees or returns lives under `MingaAgent.InferenceRoute.*`, so your route keeps working when Minga changes the model library it uses internally.

### A complete example

This route forwards requests to a company proxy. It reads its token from the route credential Minga passes in, turns Minga's messages into the proxy's wire format, and turns the proxy's replies back into Minga events.

```elixir
defmodule CompanyProxy.Route do
  @behaviour MingaAgent.InferenceRoute

  alias MingaAgent.InferenceRoute.{Credential, Model, Request, Response, ToolCall, Usage}

  @impl true
  def models(_config) do
    {:ok, model} =
      Model.new(
        id: "fast",
        display_name: "Company Proxy (fast)",
        context_window: 128_000,
        max_output: 8_192,
        reasoning_levels: ["off", "low", "high"],
        tools?: true,
        images_in?: false,
        tool_result_images?: false,
        compaction: :native,
        usage: :tokens,
        cost: :subscription
      )

    [model]
  end

  @impl true
  def availability(_route_id, %Credential{env: %{"COMPANY_PROXY_TOKEN" => _token}}),
    do: {:ready, "company proxy"}

  def availability(_route_id, _credential),
    do:
      {:unavailable, :missing_token,
       "No proxy token. Add routes.company_proxy.env.COMPANY_PROXY_TOKEN to credentials.json."}

  @impl true
  def stream(%Request{} = request) do
    token = request.credential && request.credential.env["COMPANY_PROXY_TOKEN"]

    body = %{
      model: request.model.id,
      system: request.system,
      messages: Enum.map(request.messages, &CompanyProxy.Wire.message/1),
      tools: Enum.map(request.tools, &%{name: &1.name, description: &1.description, schema: &1.input_schema}),
      max_tokens: request.options.max_output_tokens,
      reasoning: request.options.reasoning
    }

    with {:ok, connection} <- CompanyProxy.Client.open(token, body) do
      events =
        connection
        |> CompanyProxy.Client.chunks()
        |> Stream.map(fn
          %{"type" => "text", "text" => text} -> {:text, text}
          %{"type" => "thinking", "text" => text} -> {:thinking, text}
          %{"type" => "tool", "id" => id, "name" => name, "input" => input} ->
            {:ok, call} = ToolCall.new(id: id, name: name, arguments: input)
            {:tool_call, call}
          %{"type" => "usage", "in" => input, "out" => output} ->
            {:ok, usage} = Usage.new(input_tokens: input, output_tokens: output)
            {:usage, usage}
          %{"type" => "done", "reason" => "tool_use"} -> {:finish, :tool_calls}
          %{"type" => "done"} -> {:finish, :stop}
          %{"type" => "error", "status" => status} -> {:finish, {:error, {:http, status}}}
        end)

      {:ok, %Response{events: events, cancel: fn -> CompanyProxy.Client.close(connection) end}}
    end
  end

  @impl true
  def classify_error({:http, 429}), do: {:rate_limited, "The company proxy is busy. Wait a moment, then try again."}
  def classify_error({:http, 401}), do: {:auth_failed, "The proxy token was rejected. Update routes.company_proxy.env in credentials.json."}
  def classify_error(_reason), do: {:provider_error, "The company proxy failed. Open *Messages* for details."}
end

defmodule CompanyProxy do
  use Minga.Extension

  @impl true
  def name, do: :company_proxy

  @impl true
  def description, do: "Company LLM proxy as a Minga model route"

  @impl true
  def version, do: "0.1.0"

  @impl true
  def init(_config) do
    {:ok, reporter} =
      Minga.Extension.ModelRoutes.register(
        id: "company_proxy",
        module: CompanyProxy.Route,
        display_name: "Company Proxy"
      )

    {:ok, %{reporter: reporter}}
  end
end
```

After the extension loads, `/model` lists **Company Proxy (fast)** with the route's readiness text, context size, thinking levels, and tool support, all taken from the `Model` you declared. Users can also select it with `/model company_proxy:fast`.

### What a request contains

`Request.messages` holds `MingaAgent.InferenceRoute.Message` values with role `:user`, `:assistant`, or `:tool`, and content parts that are plain tagged tuples:

- `{:text, text}`
- `{:image, media_type, data}` with raw bytes
- `{:thinking, text, signature}`, where `signature` is nil unless your route supplied one
- `{:tool_call, %ToolCall{}}` on assistant messages, with decoded `arguments`
- `{:tool_result, tool_call_id, parts, is_error}` on tool messages; a tool the user denied arrives with `is_error: true`

The system prompt is in `Request.system`. `Request.tools` lists `ToolDeclaration` values with a JSON Schema `input_schema` that uses string keys. `Request.options` carries `max_output_tokens` and the selected `reasoning` level from your `Model.reasoning_levels`. Content your route cannot receive, such as video or file attachments, never reaches it: Minga rejects the request with a clear message instead.

### What a response contains

`stream/1` returns `{:ok, %Response{events: events, cancel: cancel}}`. `events` is a lazy enumerable that Minga consumes once. Emit `{:text, text}` and `{:thinking, text}` as they arrive, `{:tool_call, call}` once a call's arguments are final, `{:usage, usage}` when you know token counts, and finally `{:finish, reason}` with `:stop`, `:tool_calls`, `:length`, `:refusal`, or `{:error, term}`. Minga passes the `term` of an error finish to your `classify_error/1`. If the stream ends without a finish event, Minga treats it as `:stop`. An event that is not one of these shapes stops the turn with a clear "invalid response" error. `cancel` must stop the work behind the stream. Minga calls it exactly once whenever it stops reading before your events end: the user stops the turn, the process reading your events exits or crashes, or Minga ends the stream early because of an invalid event or a failure while reading. Minga does not call it after your events end, including when they end with `{:finish, {:error, term}}`. In the example above, that is what closes the proxy connection when the user presses Stop. If `cancel` raises, Minga logs the failure to `*Messages*` and carries on.

If enumerating your `events` raises, exits, or throws, Minga ends the turn instead of crashing. When the reply has not started, Minga passes `{:inference_route_failed, route_id, failure}` to your `classify_error/1` and shows its sentence; when a partial reply is already on screen, Minga keeps it and marks the stream as interrupted.

### Registration and ownership

`Minga.Extension.ModelRoutes.register/2` takes the route id, the module, and a display name, plus an optional `:config` keyword passed to `models/1`. Call it from `init/1`: Minga takes the owning extension from the call context, not from your arguments. Route ids use lowercase letters, digits, `_`, and `-`, and cannot reuse a built-in provider name. If another extension already owns the id, registration returns `{:error, {:duplicate_route_id, ...}}` and the first route keeps working. When your extension stops, its routes disappear from `/model`, and the next send on a removed route reports it as unavailable.

### Reporting status with a reporter

Minga calls `availability/2` off the editor process when the user opens `/model`, with a deadline. A route that raises or times out shows as unavailable with diagnostics in `*Messages*`. To push a change yourself, for example right after the user signs in, keep the `MingaAgent.InferenceRoute.Reporter` that `register/2` returned and call `Minga.Extension.ModelRoutes.report_status(reporter, {:ready, "me@example.com"})` from any process. A reporter from an earlier registration, or for a removed route, is rejected with `{:error, :stale_reporter}` or `{:error, :unknown_route}`.

An unavailable route cannot become the active model. Selecting it shows your remedy text and leaves the current model unchanged. The account label you report is part of the selection's identity, so switching accounts changes which saved selection matches.

### Models that change after registration

Your route's model list can depend on things outside Minga. The user installs your CLI, signs in, or upgrades a plan, and new models become available. You do not need to re-register. Every time Minga checks your route's availability, for example when the user opens `/model`, it calls `models/1` again with the `:config` you registered, in the same worker and under the same deadline as `availability/2`. If the new list is invalid or the call fails, Minga keeps the previous list and writes the reason to `*Messages*`. A saved selection whose model disappears restores as unavailable instead of falling back.

If one request checks the connection and discovers its models, implement `discover(config, credential)` instead of `availability/2`. It returns `{availability, models}`, where `models` can be `[]` to clear the list or `:keep_models` to retain the previous list on failure. Minga still calls `models/1` at registration for the initial list, which can be empty on a route that implements `discover/2`. If your route keeps a local catalog and wants to defer reading it at startup, implement `saved_catalog(config)` to return `{availability, models}` without a network request. Minga can call it when restoring an exact saved model without opening the picker. The configuration you registered is also available as `Request.config` when your route streams a reply.

### A setup row in `/model`

A subscription route has states an API-key model does not: the CLI might be missing, or the user might be signed out. Declare a setup action and `/model` shows a row for your route while it is registered:

```elixir
Minga.Extension.ModelRoutes.register(
  id: "claude_subscription",
  module: ClaudeBridge.Route,
  display_name: "Claude (subscription)",
  short_name: "Claude",
  setup_action: [
    label: "Use Claude subscription (Claude Code)",
    description: "Sign in with the Claude Code CLI. Minga never sees your login."
  ]
)
```

The row shows your route's current readiness. Selecting it runs your `availability/2` check off the editor process and shows "Checking Claude…" while it runs. Minga uses `short_name` inside sentences like this one and `display_name` for picker rows and model labels; without a `short_name`, sentences use the display name. The result is your own text: `{:ready, account}` shows the account label, so put the plan in it if you know it ("me@example.com · Max plan"), and `{:unavailable, reason, remedy}` shows your remedy, so make it the exact command to run ("Not signed in. Run: claude auth login"). The row never asks for a secret.

### Reporting plan usage

Subscription plans have limit windows, such as five hours and seven days. When your route learns how much of a window is used, report it through the reporter:

```elixir
Minga.Extension.ModelRoutes.report_usage(reporter, [
  %{kind: "five_hour", utilization: 0.82, resets_at: ~U[2026-11-21 23:40:00Z], status: :warning},
  %{kind: "seven_day", utilization: 0.31, resets_at: nil, status: :allowed}
])
```

Each window has a `kind` (`"five_hour"` and `"seven_day"` read as 5h and 7d), `utilization` from 0 to 1, `resets_at` as a `DateTime` or nil, and `status`: `:allowed`, `:warning` as the limit approaches, or `:rejected` once requests are refused. Usage is kept separately from availability, so neither report erases the other. Report an empty list when you have no data; Minga then shows nothing rather than a guess.

Minga uses the busiest window to show usage on your model's row in `/model`, ignoring any window whose reset time has passed, for example "82% of 5h limit · resets 3:40 PM". When a turn fails and your `classify_error/1` returns `:rate_limited` or `:usage_limit_reached` while a window is `:rejected` and its reset time has not passed, Minga treats the failure as a usage limit: it does not retry, and the chat says "Your Claude usage limit is reached. It resets at 3:40 PM. Choose another model with /model to continue now." The reset is left out when the window has none, and it names the day when it is not today. Return `:usage_limit_reached` without a rejected window only when your route knows the plan refused the request; Minga then shows your own sentence. A plain `:rate_limited` with no rejected window keeps your sentence and reads as a transient rate limit. In both usage-limit cases the macOS app shows a "Choose another model" notification action that opens `/model` and keeps the draft. In the terminal, run `/model` to switch. Each report also publishes an `:inference_route_status_changed` event so editor chrome can update.

### Conversation identity

Every request carries `Request.conversation`, a `MingaAgent.InferenceRoute.ConversationRef`. For a normal turn, `purpose` is `:turn` and `session_id`, `epoch_id`, `conversation_revision`, and `request_id` come from Minga's session. `epoch_id` changes on branch, reset, or compaction, and the revision changes when the saved history changes. Tool follow-ups inside one turn keep the same `request_id`, epoch, and revision; tell them apart by the messages you receive. Use these values to decide whether you are continuing a conversation you already know or starting fresh. Minga does not try to guess that for you.

Compaction sends a request with `purpose: :summary` and no tools. Treat `:summary` and `:title` requests as isolated queries: do not continue or record a session from them. If you declare `compaction: :unsupported`, Minga refuses to compact for your route instead: `/compact` says so, automatic compaction is skipped, and a request that does not fit is reported without a retry.

### Credentials

Minga passes a `MingaAgent.InferenceRoute.Credential` holding the `routes.<route_id>.env` map from `credentials.json` as `Request.credential` and as the second argument of `availability/2`. Core never interprets it and never logs its values. See [Configuration](CONFIGURATION.md#route-credentials) for the file format. If your route signs in through its own tool, keep that login in the tool; Minga never reads or copies another tool's login.

### Usage and cost

With `usage: :tokens`, the counts in your `{:usage, usage}` event appear in Minga's usage totals. The last usage event in a stream wins. With `cost: :subscription`, Minga shows no per-request dollar cost.

`MingaAgent.InferenceRoute.Usage` splits the prompt the way Anthropic's API does, so the input counts never overlap:

- `input_tokens` is the part of the prompt the model read without the prompt cache. It does not include cache reads or writes.
- `cache_read_tokens` is the part of the prompt read from the cache.
- `cache_write_tokens` is the part of the prompt this request wrote to the cache.
- `output_tokens` is what the model generated.

Minga shows how full the context is, and decides when to compact automatically, from the sum of all four counts on the latest response. That is the same total it uses for a built-in provider, so a route reaches the compaction threshold at the same point. Report the whole prompt across the three input counts. If your upstream counts cached tokens inside its input, as OpenAI's API does, subtract them from `input_tokens` before you report it, or Minga counts them twice. Minga reads the counts as the size of the request's final prompt, so if your route makes several model calls to answer one request, report the last call's prompt rather than the sum of every call's prompt, which would overstate the context.

---

## Agent providers

Use a model route when Minga should own the agent loop, tools, approvals, and history. Use an agent provider when an external harness (such as an Agent Client Protocol server like `agy acp`) owns its own loop and tools and translates its events into `MingaAgent.Event` structs.

Register your `MingaAgent.Provider` implementation from `init/1` with `Minga.Extension.Providers.register/2`:

```elixir
defmodule MyAcpExtension do
  use Minga.Extension

  @impl true
  def name, do: :my_acp

  @impl true
  def description, do: "External ACP agent provider"

  @impl true
  def version, do: "0.1.0"

  @impl true
  def init(_config) do
    {:ok, reporter} =
      Minga.Extension.Providers.register(
        id: "my_acp",
        module: MyAcpExtension.Provider,
        display_name: "My ACP Agent"
      )

    :ok = Minga.Extension.Providers.report_status(reporter, {:ready, "signed in"})
    {:ok, %{reporter: reporter}}
  end
end
```

Registered external providers appear in `/model` under their own section with their display name and last reported readiness. Selecting a ready provider switches the idle session to that provider; selecting an unavailable provider (`{:unavailable, reason, remedy}`) shows the remedy message and leaves the current model unchanged. Include `:images` in `capabilities` on `register/2` when your provider accepts image content parts, so Minga allows pasted image attachments and `@file` image mentions while your provider is active. When your extension stops or is unloaded, Minga removes its provider from `/model` and stops any active provider processes owned by that extension.

The list that appears while the user types `/model ` offers the same providers, filtered by display name, id or model, and inserts `<id>` or `<id>:<model id>`, so `/model antigravity` or `/model antigravity:carbon` switches to your provider just as choosing it in the chooser does. A catalog model that answers to the same argument always wins, so an `openai` provider reporting `gpt-4o` cannot take over `/model openai:gpt-4o`; in that collision the list inserts `agent:<id>:<model id>` instead, and the `agent:` prefix always names your provider. Set the thinking level with `/thinking`, which reaches your provider's optional `set_thinking_level/2` while it is the active provider. When your provider reports that it is unavailable, `*Messages*` and the Messages drawer show a warning with its display name and your remedy. Reporting the same reason again stays quiet, so you can report on every check; a new reason, or becoming unavailable again after being ready, warns again.

To advertise individual models under your provider's section in `/model`, call `Minga.Extension.Providers.report_models/3` with the same `reporter` and a list of maps (`%{id: String.t(), name: String.t(), description: String.t() | nil}`, plus the optional thinking level keys below):

```elixir
:ok =
  Minga.Extension.Providers.report_models(reporter, [
    %{id: "claude-sonnet-4", name: "Claude Sonnet 4", description: "Fast coding model"},
    %{id: "claude-opus-4", name: "Claude Opus 4", description: nil}
  ])
```

A model can also list its thinking levels with `:thinking_levels`, from Minga's vocabulary (`off`, `none`, `minimal`, `low`, `medium`, `high`, `xhigh`, `max`), and name the one a conversation starts on with `:default_thinking_level` (default: `medium` when listed, otherwise the lowest). An agent that exposes each level as its own model, such as `gemini-4-carbon-high` and `gemini-4-carbon-low`, should report the model once with its levels and map a model and level back to its own id itself:

```elixir
:ok =
  Minga.Extension.Providers.report_models(reporter, [
    %{id: "gemini-4-carbon", name: "Gemini 4 Carbon", thinking_levels: ["low", "medium", "high"]},
    %{id: "gemini-pro-orchestrator", name: "Orchestrator"}
  ])
```

Minga lists such a model once, shows its `name` in the chat header and its level in the thinking control, and offers only its levels in the thinking menu and `/thinking`. A model with no levels shows no level and no thinking menu. An unknown level, a repeated level or a default the model does not list rejects the whole report with `{:error, :invalid_models}`. For a model with levels, Minga owns the level in use and tells your provider:

- Starting the provider on the model passes `thinking_level: level` in `start_link/1` options beside `model:`.
- Switching to it while running calls `set_model/2` with the model id, then `set_thinking_level/2` with the level: the level in use when the model offers it, otherwise the nearest level it offers, or its default when no level was in use. A failed `set_thinking_level/2` leaves the model switched and the level unknown, with an error in the transcript.
- Picking a level, from the thinking menu, `/thinking <level>` or `/thinking` to cycle, calls `set_thinking_level/2`. Minga refuses a level the model does not list before calling you. A level picked while a turn runs waits, as a native one does: the header keeps the level in use and says "Next request: thinking <level>", and Minga calls `set_thinking_level/2` when the next turn starts.

Minga saves the level with the conversation and passes it again on restore, also when your extension has not reported its models yet; once it does, the header shows the model's name and levels. A model id saved as the model and a level joined by `-` (`gemini-4-carbon-high`, from before your extension reported levels) is read as that model (`gemini-4-carbon`) on that level, when you report the model with that level. A provider whose models carry no levels, or that reports no models, keeps the previous behaviour: `/thinking` reaches its `set_thinking_level/2` unchecked, and the header offers off, low, medium and high for a model it did not report.

When models are reported, `/model` emits one selectable item per model under your provider's `display_name` group. Selecting a model starts the provider with `model: model.id` in `start_link/1` options, or calls the optional `set_model/2` callback with `model.id` when the provider is already running. Passing `[]` clears the dynamic model list and reverts `/model` to the single provider row.

When `MingaAgent.Session` starts your provider via `start_link/1`, `opts` includes `session_id: session_id` (Minga's stable session identifier) alongside `:subscriber`, optional `:workdir`, and optional `:model`. Minga persists `provider_id` with the session record so `/resume` can restore your provider with `session_id` and `model`. Minga restarts your provider when the conversation changes, for example on `/new`, so read `session_id` at every start.

Users can branch an external provider's conversation only from its latest answer, because `fork_session/1` does not say where to cut. To keep your remote state separate for the new branch, implement the optional `c:MingaAgent.Provider.fork_session/1` callback (`fork_session(pid) :: {:ok, String.t()} | {:error, term()}`). Minga calls it before committing the branch.

Minga refuses to switch to a saved branch for a registered external provider because the provider contract cannot reattach the conversation behind that branch. The current transcript and provider conversation stay unchanged. This restriction does not apply to model routes, where Minga owns the conversation history.

### Installed Help for external providers

A registered provider can offer the same installed Help lookup as Minga's native agent. Save the `:subscriber` and opaque `:help_binding` from each `start_link/1` call in the provider process. Renew them when Minga starts the provider again.

From a transport worker after startup, call `MingaAgent.Provider.Help.list_for_session(subscriber, binding)` and publish only the returned tool descriptors. For each Help request, use `MingaAgent.Provider.Help.call_for_session(subscriber, binding, request.request_id, name, arguments)` with the active Minga request supplied to `send_prompt/2` or `continue/2`. Use your transport's request identifier to correlate replies to your client. Keep the binding in the Minga process that owns the provider or its workers.

```elixir
alias MingaAgent.Provider.Help

with {:ok, tools} <- Help.list_for_session(subscriber, binding),
     %{"name" => name} <- Enum.find(tools, &(&1["name"] == "minga_help")) do
  Help.call_for_session(subscriber, binding, request.request_id, name, %{
    "query" => "Minga.Config.command/3"
  })
end
```

The call can wait for Minga's approval card, so run it outside the provider's mailbox. The response contains a `status` and bounded `text`, including a distinct status when installed Help is unavailable. Session restrictions, denial, and revocation apply throughout. The provider can offer Help with the standalone MCP server off. Current editor availability is unverified.

### Interactive questions from external providers

During an active turn (after emitting `%MingaAgent.Event.AgentStart{}`), a provider can ask the user structured multiple-choice or free-text questions through Minga's native question card by delivering `{:agent_provider_event, request_id, %MingaAgent.Event.QuestionRequest{tool_call_id: id, question: question, reply_to: self()}}` to its subscriber. `question` may be a `MingaAgent.Question.t()` or a raw argument map matching `MingaAgent.Question.from_arguments/1` (either `%{"questions" => [...]}` with 1 to 4 steps and 2 to 8 options per step, or `%{"prompt" => ..., "choices" => [...]}` for a legacy single prompt with optional choices). `Session` validates both struct and map payloads via `MingaAgent.Question.validate/1` before publishing a card.

When the user answers or cancels, `MingaAgent.Session` sends `{:question_response, tool_call_id, outcome}` to `reply_to`, where `outcome` is `{:answered, String.t()}` (legacy), `{:answered, [resolved_answer]}` (structured), `:cancelled`, or `:declined`. If the request cannot be shown (no subscriber supports questions, invalid payload, inactive turn, another interaction is already pending, or stale `request_id`), or if the turn is interrupted, `Session` sends `{:question_error, tool_call_id, reason}` to `reply_to` with reasons including `:no_question_driver`, `{:invalid_question, message}`, `:turn_not_active`, `:interaction_pending`, `:stale_request`, and `:question_interrupted`.

Each admitted card receives a fresh Session-owned `question_id` on `MingaAgent.Question.Target`, so a stale driver answer can never resolve a replacement card even if a provider reuses `tool_call_id` sequentially. Providers should still assign a distinct `tool_call_id` to each emitted request so concurrent `:interaction_pending` or `:stale_request` errors cannot collide with an active wait in the provider. Provider `ToolStart` and `ToolEnd` events continue independently while a provider question is pending, and both `Event.AgentEnd` (even if a provider tool has not settled) and orderly Session shutdown retire the pending card and send `{:question_error, tool_call_id, :question_interrupted}` to a still-live `reply_to`.

---

## Editor Utilities

```elixir
# Open a file in the editor (from a link-follow command, for example)
Minga.Editor.open_file("/path/to/file.org")

# Log to *Messages* (visible via SPC b m). Use for lifecycle events:
# file opened, export complete, LSP connected, etc.
Minga.Editor.log_to_messages("Exported to ~/notes.html")
```

---

## Folding

Provide custom fold ranges for your filetype. Org-mode headings, Markdown sections, whatever structure makes sense.

```elixir
alias Minga.Editing.Fold.Range, as: FoldRange

# Compute fold ranges from your content
ranges = [
  FoldRange.new!(0, 15),
  FoldRange.new!(17, 30)
]

# Give them to the active window
Minga.API.set_fold_ranges(ranges)

# Toggle the fold at the cursor line
Minga.API.fold_toggle()

# Fold or unfold everything
Minga.API.fold_all()
Minga.API.unfold_all()
```

Fold ranges are `{start_line, end_line}` pairs (both inclusive, 0-indexed). A range must span at least two lines. The start line is the "summary" line that stays visible when folded.

Your ranges sit beside the ones the parser reports for the buffer's language; `za`, `zM` and the gutter fold by both. Calling `set_fold_ranges/1` again replaces only your ranges. A closed fold stays closed while your ranges or the parser's still include it, and the window moves your ranges with each edit until you send new ones.

---

## Agent Session Observation (`Minga.Extension.AgentAPI`)

`Minga.Extension.AgentAPI` is the stable, read-only facade that extensions use to query agent session state. Extensions should not import `MingaAgent.Session` or `MingaAgent.SessionManager` directly; the facade shields them from internal refactors while providing a stable map-based contract.

All functions are safe to call with dead PIDs, stopped sessions, or when no session manager is running. They return empty results rather than crashing.

### Runtime callbacks and source-owned work

Use `editor_event_handler/3` for the retained callback families: `:buffer_saved`, `:editor_action`, and `:source_unload`. Buffer-save handlers run as an ordered fan-out. Editor actions stop at the first `{:handled, state}` and continue only after `:not_matched`. Source-unload handlers run only for the extension being disabled.

Dynamic extension callbacks cross `Minga.Extension.CallbackInvoker`. Exceptions, throws, exits, unavailable modules, and invalid return values become explicit callback failures and are reported without turning into a second callback protocol. Core callbacks execute directly and retain normal OTP crash behavior. Extension commands and editor handlers should return the documented state shape rather than rescuing framework failures themselves.

Slow picker, Git, and similar work must be represented as a typed `MingaEditor.Effect` request. `MingaEditor.EffectScheduler` owns worker supervision, resource ordering, cancellation, and result application. Tag requests with the extension source so disable can cancel them before presentation and callback registrations are removed. Do not spawn an untracked task and send a custom result message to the Editor.

### Listing sessions

`list_sessions/0` returns a summary for every registered agent session. Available sessions include their observed metadata:

```elixir
sessions = Minga.Extension.AgentAPI.list_sessions()
# => [%{id: "1", pid: #PID<0.1234.0>, status: :thinking, label: "refactor auth",
#       model: "claude-4", active_tool: "edit_file", created_at: ~U[2026-05-23 ...]}]
```

When a registered session cannot return metadata, its entry remains visible with a safe reason. Metadata-dependent fields are absent rather than invented:

```elixir
[%{id: "1", pid: #PID<0.1234.0>, availability: :unavailable,
   reason: :timeout | :unreachable | :invalid_details}]
```

Returns `[]` when no sessions are registered or the session manager is unavailable.

### Getting session details

`session_info/1` returns detailed info for a single session, including cost, token usage, turn count, and files touched.

```elixir
case Minga.Extension.AgentAPI.session_info(pid) do
  {:ok, info} ->
    IO.inspect(info.cost)
    IO.inspect(info.files_touched)
    # info keys: id, pid, status, label, model, active_tool, created_at,
    #            cost, input_tokens, output_tokens, turn_count, files_touched

  {:error, :not_found} ->
    IO.puts("Session not found or PID is dead")
end
```

### Subscribing to lifecycle and edit events

`subscribe/0` subscribes the calling process to agent lifecycle events, and `subscribe_edits/0` subscribes to buffer edit events in the standard `{:minga_event, topic, payload}` format:

```elixir
Minga.Extension.AgentAPI.subscribe()
Minga.Extension.AgentAPI.subscribe_edits()

receive do
  {:minga_event, :agent_session_stopped, %MingaAgent.SessionManager.SessionStoppedEvent{} = event} ->
    IO.inspect(event.session_id)

  {:minga_event, :buffer_changed, %Minga.Events.BufferChangedEvent{source: {:minga, task_id, step}} = event} ->
    IO.inspect({event.buffer, task_id, step})
end
```

An edit Minga makes during a task carries the author key `{:minga, task_id, step}` (see `Minga.Buffer.Author`): the task is the agent session, and the step is the tool call that made the edit. An agent edit made outside a task carries the legacy `{:agent, pid, call_id}` source.

- `topic` is an atom such as `:agent_session_stopped`, `:agent_hook`, or `:buffer_changed`.
- `payload` is a typed struct specific to the topic (see `Minga.Events` for the full list of payload structs).

---

## Compatibility Notes

The following removed Layer 2 delegates and deprecated theme keys were retired during core cleanups. Update existing extension or config code to use the canonical modules and keys:

- `MingaEditor.UI.Popup.Registry` has been removed. Use `Minga.Config.popup/2` for normal popup declarations, or `Minga.Popup.Registry` for direct registry operations.
- `MingaEditor.UI.Popup.Rule` has been removed. Use `Minga.Popup.Rule.new/2`, `%Minga.Popup.Rule{}`, or `Minga.Config.popup/2` for normal declarations.
- `MingaEditor.UI.Highlight.InjectionRange` has been removed. Construct injection ranges with `Minga.Language.Highlight.InjectionRange.new/3` or `%Minga.Language.Highlight.InjectionRange{}` directly.
- `MingaEditor.UI.Highlight.Grammar` has been removed. Use `Minga.Language.Grammar` for grammar registry initialization, runtime filetype registration, unregistering, filetype lookup, query lookup, query reading, and dynamic grammar paths (`Minga.Language.Grammar.query_path/1` replaces `highlight_query_path/1`).
- Theme override sections `:picker` and `:minibuffer` have been removed. Configure picker and minibuffer chrome through `:popup` colors instead.
- Theme fields `editor.tilde_fg`, `tree.modified_fg`, and `tree.git_conflict_fg` have been removed. Valid overrides for those deprecated keys are still parsed and ignored while invalid values still fail color validation; use live popup, tree, git, or gutter fields instead.

---

## Testing

In unit tests you don't want a running Minga instance. The solution is the same pattern Minga itself uses for `Git.Backend`:

**1. Separate pure logic from editor integration.** Parse text, transform strings, compute fold ranges as pure functions. Test these with zero dependencies.

**2. Create a buffer wrapper with a swappable backend.** Put all `Buffer` calls behind a behaviour module. Use the real backend in production, an in-memory stub in tests.

```elixir
# lib/my_ext/buffer.ex (behaviour + delegator)
defmodule MyExt.Buffer do
  @backend Application.compile_env(:my_ext, :buffer_backend, MyExt.Buffer.Minga)
  def cursor(buf), do: @backend.cursor(buf)
  def line_at(buf, n), do: @backend.line_at(buf, n)
  # ...
end

# test/support/buffer_stub.ex (in-memory Agent)
# config/test.exs: config :my_ext, buffer_backend: MyExt.Buffer.Stub
```

The stub must actually apply text edits (not just record them), because functions like heading-move read, write, then read again in sequence.

**3. Extract registration data.** Put "what to register" in `*_definitions()` functions that return pure data. Test the data (right names, right filetype scoping, right function arities) without calling Minga APIs:

```elixir
# Test that all keybindings are scoped to the right filetype
for {_mode, _keys, _cmd, _desc, opts} <- Keybindings.binding_definitions() do
  assert Keyword.get(opts, :filetype) == :org
end
```

See [minga-org](https://github.com/getminga/minga-org) for a complete real-world example of this architecture.
