defmodule Minga.Config do
  @moduledoc """
  DSL module for Minga user configuration.

  Used in `~/.config/minga/config.exs` (or `$XDG_CONFIG_HOME/minga/config.exs`)
  to declare editor options, custom keybindings, and commands. The config
  file is real Elixir code evaluated at startup.

  ## Example config file

      use Minga.Config

      # Options
      set :tab_width, 4
      set :line_numbers, :relative
      set :scroll_margin, 8

      # Custom keybindings
      bind :normal, "SPC g s", :git_status, "Git status"

      # Custom commands
      command :git_status, "Show git status" do
        {output, _} = System.cmd("git", ["status", "--short"])
        Minga.API.message(output)
      end

      # Command advice (skip formatting if buffer has errors)
      advise :around, :format_buffer, fn execute, state ->
        if error_free?(state), do: execute.(state), else: state
      end

  ## Available options

  See `Minga.Config.Options` for the full list of supported options.
  """

  alias Minga.Command
  alias Minga.Config.Advice
  alias Minga.Config.Completion
  alias Minga.Config.Loader
  alias Minga.Config.ModelineSegments
  alias Minga.Config.Options
  alias Minga.Extension.Registry, as: ExtRegistry
  alias Minga.Keymap
  alias Minga.LSP.ServerConfig
  alias Minga.LSP.ServerRegistry
  alias Minga.Popup.Registry, as: PopupRegistry
  alias Minga.Popup.Rule, as: PopupRule

  @type lsp_settings :: %{String.t() => term()}

  @spec keymap_server() :: Keymap.server()
  defp keymap_server do
    Process.get(:minga_config_keymap, Keymap.default_server())
  end

  @spec options_server() :: Options.server()
  defp options_server do
    case Process.get(:minga_config_options) do
      nil -> Options.default_server()
      server -> Options.validate_server!(server)
    end
  end

  # ── Read options ───────────────────────────────────────────────────
  #
  # Reads consult `options_server()` so callers running inside a
  # `Loader.load_all/2` window see the per-test/per-editor server and not
  # the global singleton. This matches the write path; without it, an .exs
  # snippet like `if Config.get(:foo) == :x, do: set(:foo, :y)` would read
  # from one server and write to another.

  @doc """
  Reads a config option value.

  ## Examples

      Config.get(:tab_width)    #=> 2
      Config.get(:theme)        #=> :catppuccin_frappe
  """
  @doc minga_help: :config
  @spec get(Options.option_name()) :: term()
  def get(name), do: Options.get(options_server(), name)

  @doc """
  Reads a config option, merging per-filetype overrides when present.

  Returns the filetype-specific value if one was set via `for_filetype/2`,
  otherwise falls back to the global value.
  """
  @doc minga_help: :config
  @spec get_for_filetype(Options.option_name(), atom() | nil) :: term()
  def get_for_filetype(name, filetype),
    do: Options.get_for_filetype(options_server(), name, filetype)

  @doc """
  Reads an extension option value.

  ## Examples

      Config.get_extension_option(:minga_org, :conceal)  #=> true
  """
  @doc minga_help: :config
  @spec get_extension_option(atom(), atom()) :: term()
  def get_extension_option(ext_name, opt_name),
    do: Options.get_extension_option(options_server(), ext_name, opt_name)

  @doc """
  Reads an extension option, merging per-filetype overrides when present.
  """
  @doc minga_help: :config
  @spec get_extension_option_for_filetype(atom(), atom(), atom() | nil) :: term()
  def get_extension_option_for_filetype(ext_name, opt_name, filetype),
    do: Options.get_extension_option_for_filetype(options_server(), ext_name, opt_name, filetype)

  @doc """
  Returns merged LSP settings for a server.

  Language defaults from `ServerConfig.settings` are deep-merged with user overrides from `lsp_settings/2`. User config wins when both maps define the same nested key.
  """
  @spec get_lsp_settings(ServerConfig.t() | atom()) :: lsp_settings()
  @spec get_lsp_settings(ServerConfig.t() | atom(), GenServer.server()) :: lsp_settings()
  def get_lsp_settings(server_or_name, loader \\ Loader)

  def get_lsp_settings(%ServerConfig{} = server_config, loader) do
    overrides = loader |> Loader.lsp_settings() |> Map.get(server_config.name, %{})

    server_config.settings
    |> normalize_settings()
    |> deep_merge(overrides)
  end

  def get_lsp_settings(server_name, loader) when is_atom(server_name) do
    defaults =
      case ServerRegistry.find_config(server_name) do
        %ServerConfig{} = server_config -> server_config.settings
        nil -> %{}
      end

    overrides = loader |> Loader.lsp_settings() |> Map.get(server_name, %{})

    defaults
    |> normalize_settings()
    |> deep_merge(overrides)
  end

  # ── Write options (non-raising) ────────────────────────────────────

  @doc """
  Sets an option, returning `{:ok, value}` or `{:error, message}`.

  Unlike `set/2` (used in config.exs DSL which raises on error), this
  returns the result tuple for callers that handle errors themselves.
  """
  @doc minga_help: :config
  @spec set_option(Options.option_name(), term()) :: {:ok, term()} | {:error, String.t()}
  def set_option(name, value), do: Options.set(options_server(), name, value)

  @doc """
  Sets an extension option, returning `{:ok, value}` or `{:error, message}`.
  """
  @doc minga_help: :config
  @spec set_extension_option!(atom(), atom(), term()) :: {:ok, term()} | {:error, String.t()}
  def set_extension_option!(ext_name, opt_name, value),
    do: Options.set_extension_option(options_server(), ext_name, opt_name, value)

  @doc """
  Sets an extension option override for a specific filetype.
  """
  @spec set_extension_option_for_filetype(atom(), atom(), atom(), term()) ::
          {:ok, term()} | {:error, String.t()}
  def set_extension_option_for_filetype(ext_name, filetype, opt_name, value),
    do:
      Options.set_extension_option_for_filetype(
        options_server(),
        ext_name,
        filetype,
        opt_name,
        value
      )

  # ── Extension schema ───────────────────────────────────────────────

  @doc """
  Registers an extension's option schema and applies user config.

  Called by the extension supervisor when loading an extension.
  """
  @spec register_extension_schema(atom(), [Minga.Extension.option_spec()], keyword()) ::
          :ok | {:error, String.t()}
  def register_extension_schema(ext_name, schema, user_config),
    do: Options.register_extension_schema(options_server(), ext_name, schema, user_config)

  @doc """
  Returns the registered option schema for an extension, or nil.
  """
  @spec extension_schema(atom()) :: [Minga.Extension.option_spec()] | nil
  def extension_schema(ext_name),
    do: Options.extension_schema(options_server(), ext_name)

  # ── Command advice ─────────────────────────────────────────────────

  @doc """
  Wraps a command function with any registered before/after/around/override advice.

  Returns a `(state -> state)` function that applies the full advice chain.
  """
  @spec wrap_with_advice(atom(), (term() -> term())) :: (term() -> term())
  defdelegate wrap_with_advice(command_name, execute), to: Advice, as: :wrap

  # ── Config discovery ───────────────────────────────────────────────

  @doc """
  Returns the path to the user's config file (`~/.config/minga/config.exs`).
  """
  @spec config_path() :: String.t()
  defdelegate config_path(), to: Loader

  @doc "Returns the generated GUI settings overlay path (`~/.config/minga/gui_settings.exs`)."
  @spec gui_settings_path() :: String.t()
  defdelegate gui_settings_path(), to: Loader

  @doc "Re-evaluates the user's config file. Returns `:ok` or `{:error, reason}`."
  @spec reload() :: :ok | {:error, term()}
  defdelegate reload(), to: Loader

  @doc """
  Reloads config and reads project-local configuration from `project_root`.

  The editor passes its active project. `nil` means no project, so nothing project-local is loaded. See `Minga.Config.Loader` for the trust rule a root has to pass.
  """
  @spec reload(String.t() | nil) :: :ok | {:error, term()}
  def reload(project_root) when is_binary(project_root) or is_nil(project_root),
    do: Loader.reload(Loader, project_root)

  @doc "Reloads config for the editor and returns the outcome of this attempt."
  @spec reload_outcome() :: Loader.reload_outcome()
  @spec reload_outcome(String.t() | nil) :: Loader.reload_outcome()
  def reload_outcome, do: Loader.reload_outcome(Loader, :same)

  def reload_outcome(project_root) when is_binary(project_root) or is_nil(project_root),
    do: Loader.reload_outcome(Loader, {:root, project_root})

  @doc "The line for `*Messages*` about what the latest load did with project-local configuration, if any."
  @spec project_config_message() :: String.t() | nil
  def project_config_message, do: Loader.project_config_message(Loader.project_config())

  @doc "Returns what the latest load did with project-local configuration."
  @spec project_config() :: Loader.project_config()
  defdelegate project_config(), to: Loader

  @doc "Returns the consent store path override configured on the loader, if any."
  @spec consent_store() :: String.t() | nil
  defdelegate consent_store(), to: Loader

  @doc "Returns the error from the last config load, or nil if it loaded cleanly."
  @spec load_error() :: term() | nil
  defdelegate load_error(), to: Loader

  @doc "Returns why the global config file did not evaluate, leaving the editor on its defaults, or nil."
  @spec config_eval_error() :: String.t() | nil
  defdelegate config_eval_error(), to: Loader

  @doc "Returns the failed global config file and the line to open for recovery."
  @spec config_eval_failure() :: Minga.Config.LoadFailure.t() | nil
  defdelegate config_eval_failure(), to: Loader

  # ── Completion ─────────────────────────────────────────────────────

  @doc "Completion items for `:set` option names."
  @spec option_name_completions() :: [map()]
  defdelegate option_name_completions(), to: Completion, as: :option_name_items

  @doc "Completion items for values of a specific option."
  @spec option_value_completions(Options.option_name()) :: [map()]
  defdelegate option_value_completions(name), to: Completion, as: :option_value_items

  @doc "Completion items for filetype names."
  @spec filetype_completions() :: [map()]
  defdelegate filetype_completions(), to: Completion, as: :filetype_items

  # ── Validation ──────────────────────────────────────────────────────

  @doc "Returns the set of all recognized option names."
  @spec valid_option_names() :: [Options.option_name()]
  defdelegate valid_option_names(), to: Options, as: :valid_names

  @doc "Validates an option name/value pair without storing it."
  @spec validate_option(Options.option_name(), term()) :: :ok | {:error, String.t()}
  defdelegate validate_option(name, value), to: Options, as: :validate_option

  # ── Type re-exports ────────────────────────────────────────────────

  @type option_name :: Options.option_name()
  @type type_descriptor :: Options.type_descriptor()

  # ── Config DSL ─────────────────────────────────────────────────────

  @doc """
  Injects the config DSL into the calling module or script.

  Imports `Minga.Config` so that `set/2`, `bind/4`, and `command/3` are
  available without qualification.
  """
  @doc minga_help: :config
  defmacro __using__(_opts) do
    quote do
      import Minga.Config
    end
  end

  # Options a config file may still set from an older Minga. Setting one logs why it is gone instead of raising, so the
  # rest of the config file still loads.
  @retired_options %{
    agent_flush_before_shell:
      "Agent commands see the project on disk and do not save your unsaved buffers.",
    agent_notify_on:
      "Minga alerts only when a task starts needing you while it is in the background; :agent_notify_terminal turns on the terminal's alert.",
    agent_notify_debounce:
      "Minga alerts once when a task starts needing you, so there is nothing to debounce.",
    startup_view:
      "Minga always opens into the editor at your project; press SPC a v to open the conversation."
  }

  @doc """
  Sets an editor option.

  Validates the option name and value type, then stores the value in
  `Minga.Config.Options`. Raises `ArgumentError` if the option name is
  unknown or the value has the wrong type.

  ## Examples

      set :tab_width, 4
      set :line_numbers, :relative
  """
  @doc minga_help: :config
  @spec set(Options.option_name() | atom(), term()) :: :ok
  def set(name, _value) when is_map_key(@retired_options, name) do
    note =
      "#{inspect(name)} is retired and ignored; remove it from your config. #{Map.fetch!(@retired_options, name)}"

    # While the config loads, the note waits for the editor's *Messages*; a later `set` reaches it directly.
    case Minga.Config.Loader.record_retired_option(note) do
      :ok -> :ok
      :not_loading -> Minga.API.message(note)
    end
  end

  def set(name, value) when is_atom(name) do
    server = options_server()

    case Options.set(server, name, value) do
      {:ok, _} ->
        maybe_mark_gui_explicit(server, name)
        if name == :agent_model, do: Minga.Config.Loader.record_agent_model_source()
        :ok

      {:error, msg} ->
        raise ArgumentError, msg
    end
  end

  @doc """
  Sets an extension option at runtime.

  Use this from commands, keybindings, or extension code to change an
  extension option after load. Not usable in `config.exs` (the schema
  isn't registered yet at config eval time; use the extension declaration
  syntax instead).

  ## Examples

      set_extension_option :minga_org, :conceal, false
      set_extension_option :minga_org, :heading_bullets, ["•", "◦"]
  """
  @doc minga_help: :config
  @spec set_extension_option(atom(), atom(), term()) :: :ok
  def set_extension_option(extension, name, value)
      when is_atom(extension) and is_atom(name) do
    case Options.set_extension_option(options_server(), extension, name, value) do
      {:ok, _} -> :ok
      {:error, msg} -> raise ArgumentError, msg
    end
  end

  @spec maybe_mark_gui_explicit(Options.server(), Options.option_name()) :: :ok
  defp maybe_mark_gui_explicit(server, name) do
    if Process.get(:minga_config_source) == :gui_settings do
      Options.mark_explicit(server, name)
    end

    :ok
  end

  @doc """
  Binds a key sequence to a command in the given mode.

  Supports all vim modes: `:normal`, `:insert`, `:visual`,
  `:operator_pending`, `:command`. For scope-specific bindings, pass a
  `{scope, vim_state}` tuple (e.g., `{:agent, :normal}`).

  For normal mode, leader sequences (starting with `SPC`) are added to
  the leader trie. Single-key bindings override defaults.

  Invalid key sequences log a warning but don't crash.

  ## Examples

      bind :normal, "SPC g s", :git_status, "Git status"
      bind :insert, "C-j", :next_line, "Next line"
      bind :visual, "SPC x", :custom_delete, "Custom delete"
      bind {:agent, :normal}, "y", :my_agent_copy, "Custom copy"
  """
  @doc minga_help: :config, minga_search: ["assign a key to a command", "set a keyboard shortcut"]
  @spec bind(Minga.Keymap.Active.binding_mode(), String.t(), atom(), String.t()) :: :ok
  def bind(mode, key_str, command_name, description)
      when is_binary(key_str) and is_atom(command_name) and is_binary(description) do
    # If we're inside a `keymap :filetype do ... end` block, automatically
    # scope the binding to that filetype.
    filetype = Process.get(:minga_config_filetype)

    result =
      if filetype do
        Keymap.bind(keymap_server(), mode, key_str, command_name, description, filetype: filetype)
      else
        Keymap.bind(keymap_server(), mode, key_str, command_name, description, [])
      end

    case result do
      :ok -> Loader.record_config_binding(command_name)
      {:error, reason} -> Minga.Log.warning(:config, "bind failed: #{reason}")
    end

    :ok
  end

  @doc """
  Binds a key sequence to a command with options.

  Supports the `filetype:` option for filetype-scoped bindings under
  the `SPC m` leader prefix.

  ## Examples

      bind :normal, "SPC m t", :mix_test, "Run tests", filetype: :elixir
      bind :normal, "SPC m p", :markdown_preview, "Preview", filetype: :markdown
  """
  @doc minga_help: :config, minga_search: ["bind a key for a file type"]
  @spec bind(atom(), String.t(), atom(), String.t(), keyword()) :: :ok
  def bind(mode, key_str, command_name, description, opts)
      when is_atom(mode) and is_binary(key_str) and is_atom(command_name) and
             is_binary(description) and is_list(opts) do
    case Keymap.bind(keymap_server(), mode, key_str, command_name, description, opts) do
      :ok -> Loader.record_config_binding(command_name)
      {:error, reason} -> Minga.Log.warning(:config, "bind failed: #{reason}")
    end

    :ok
  end

  @doc """
  Wraps a command or a named sidebar action with advice.

  Use `:before` or `:after` to transform editor state, `:override` to replace the operation, and `:around` to decide whether to call the original. Before, after, and override callbacks receive the editor state. Around callbacks receive the original operation and state. A third argument receives an on-completion function for commands, or the action context for sidebars. Before and after advice run in registration order, the first around advice is outermost, and the last override wins.

  Declare advice in trusted `config.exs`. For a command, pass its registered command atom, not the name of the Elixir module that implements it. For example, if Help identifies the command as `command:my_command`, this runs the original and then returns its resulting editor state:

  ```elixir
  advise :around, :my_command, fn original, editor ->
    updated_editor = original.(editor)
    Minga.API.message("Command finished")
    updated_editor
  end
  ```

  Use `{:sidebar, id, action}` to address a sidebar action. For Sessions, `"activate"` opens the sidebar, `"toggle"` toggles it, `"reveal"` follows a notification, and `"view_diff"` opens approval review. To choose another Sessions implementation, register a sidebar and call `MingaEditor.Extension.Sidebar.replace("sessions", your_id)` in trusted config.

  ## Wrap approval review

  ```elixir
  advise :around, {:sidebar, "sessions", "view_diff"}, fn review, editor, _context ->
    review.(editor)
  end
  ```
  """
  @doc minga_help: :config,
       minga_search: [
         "override a built-in command",
         "wrap an existing sidebar action",
         "run around an existing command without losing the original behavior",
         "override the built-in sessions sidebar",
         "customize how the sidebar session list looks",
         "replace the sessions sidebar launcher"
       ],
       minga_examples: [review_sidebar_approval: "Wrap approval review"]
  @spec advise(Advice.phase(), Advice.key(), function()) :: :ok
  def advise(phase, command_name, fun)
      when is_atom(phase) and is_function(fun) do
    case Advice.register(phase, command_name, fun) do
      :ok -> :ok
      {:error, reason} -> raise ArgumentError, "advise failed: #{reason}"
    end
  end

  @doc """
  Defines a named command in trusted `config.exs`.

  Add `use Minga.Config` to import the macro.
  After loading your configuration, run the command from the command palette (`SPC :`).
  Use `bind/4` or `bind/5` to assign it to a key.

  Pass a one-argument callback to read the buffer as it was when you invoked the command, including unsaved edits.
  `Minga.API.content(input)` returns `{:ok, text}` or `{:error, :no_buffer}`.
  A `do` block also works for commands that don't need a captured input.

  Use `Minga.API.message/1` to show text from a command. Config commands cannot publish selectable locations tied to the captured buffer revision yet.

  The callback runs in a supervised task. Exceptions appear in `*Messages*`.

  ## Count nonblank lines

  ```elixir
  use Minga.Config

  command :count_nonblank, "Count nonblank lines", fn input ->
    case Minga.API.content(input) do
      {:ok, text} ->
        count = text |> String.split("\\n") |> Enum.count(&(String.trim(&1) != ""))
        Minga.API.message("Nonblank lines: \#{count}")

      {:error, :no_buffer} ->
        Minga.API.message("No active buffer")
    end
  end
  ```

  A command can also return locations in that captured text. See `Minga.API.findings/3` for a complete Quickfix example.
  """
  @doc minga_help: :config,
       minga_examples: [count_nonblank: "Count nonblank lines"],
       minga_search: ["create a custom command", "define a command in config"]
  @spec command(Macro.t(), Macro.t(), Macro.t()) :: Macro.t()
  defmacro command(name, description, do: block) do
    quote do
      Minga.Config.register_command(unquote(name), unquote(description), fn ->
        unquote(block)
      end)
    end
  end

  defmacro command(name, description, callback) do
    quote do
      Minga.Config.register_command(unquote(name), unquote(description), unquote(callback))
    end
  end

  @doc """
  Defines a command with explicit dispatch requirements and optional agent Help visibility.

  Set `requires_buffer: true` to require an active buffer. Set `scope` to a registered keymap scope to restrict dispatch to that scope. The defaults allow any scope and do not require a buffer.

  By default the command's labels are local to the editor. With literal `agent_help: true`, the literal command name and short, public description may be sent to the model provider when an admitted agent asks Help about its attached editor. Help may also report the kind of origin, effective keys and dispatch eligibility. It does not send the callback, paths, config values or buffer text. Write the description as one line of plain text (up to 160 bytes) and use lowercase letters, digits and underscores in the name. Use these fields only for information you want to share with the provider.

  ## Opt in to agent Help

  ```elixir
  command :review_line_count, "Count lines for review", [agent_help: true, requires_buffer: true], fn input ->
    with {:ok, text} <- Minga.API.content(input) do
      Minga.API.message("Lines: \#{length(String.split(text, "\\n"))}")
    end
  end
  ```

  The block form also accepts these options.
  """
  @doc minga_help: :config,
       minga_examples: [agent_visible_command: "Opt in to agent Help"],
       minga_search: [
         "declare a command with agent help",
         "require a buffer for a config command"
       ]
  @spec command(Macro.t(), Macro.t(), Macro.t(), Macro.t()) :: Macro.t()
  defmacro command(name, description, opts, do: block) do
    configured_command(name, description, opts, quote(do: fn -> unquote(block) end))
  end

  defmacro command(name, description, opts, callback) do
    configured_command(name, description, opts, callback)
  end

  @spec configured_command(Macro.t(), Macro.t(), Macro.t(), Macro.t()) :: Macro.t()
  defp configured_command(name, description, opts, callback) do
    approved? = Minga.CommandHelpMetadata.declaration!(name, description, opts)
    labels = if approved?, do: {name, description}

    quote do
      options = Minga.CommandHelpMetadata.check_options!(unquote(opts), unquote(approved?))

      Minga.Config.register_declared_command(
        unquote(name),
        unquote(description),
        options,
        unquote(callback),
        unquote(Macro.escape(labels))
      )
    end
  end

  @doc """
  Defines a custom modeline segment from `config.exs`.

  The block receives `ctx`, the same context map used by built-in modeline segments, and returns a segment tuple, a list of segment tuples, `nil`, or `[]`.

  ## Examples

      modeline_segment :word_count, side: :right, priority: 50 do
        if ctx.data.filetype in [:markdown, :text, :org] do
          {" WORDS ", ctx.info_fg, ctx.bar_bg, [], nil}
        end
      end
  """
  @doc minga_help: :config
  defmacro modeline_segment(name, opts \\ [], do: block) do
    quote do
      Minga.Config.register_modeline_segment(unquote(name), unquote(opts), fn var!(ctx) ->
        unquote(block)
      end)
    end
  end

  @doc """
  Registers a custom modeline segment render function.
  """
  @spec register_modeline_segment(atom(), keyword(), Minga.Config.ModelineSegment.render_fun()) ::
          :ok
  def register_modeline_segment(name, opts, render)
      when is_atom(name) and is_list(opts) and is_function(render, 1) do
    ModelineSegments.register!(name, opts, render)
  end

  @doc "Internal registration helper for commands declared with `command/3`."
  @spec register_command(
          atom(),
          String.t(),
          (-> term()) | (Minga.Config.CommandInput.t() -> term())
        ) ::
          :ok
  def register_command(name, description, fun)
      when is_atom(name) and is_binary(description) and
             (is_function(fun, 0) or is_function(fun, 1)) do
    register_declared_command(name, description, [], fun, nil)
  end

  @doc false
  @spec register_declared_command(
          atom(),
          String.t(),
          keyword(),
          (-> term()) | (Minga.Config.CommandInput.t() -> term()),
          {atom(), String.t()} | nil
        ) :: :ok
  def register_declared_command(name, description, opts, fun, labels)
      when is_atom(name) and is_binary(description) and is_list(opts) and
             (is_function(fun, 0) or is_function(fun, 1)) do
    opts = Keyword.validate!(opts, agent_help: false, requires_buffer: false, scope: nil)
    scope = opts[:scope]

    unless is_boolean(opts[:requires_buffer]) and
             (is_nil(scope) or (is_atom(scope) and scope in Minga.Keymap.Scope.all_scopes())) do
      raise ArgumentError,
            "command requires_buffer must be a boolean and scope must be a registered keymap scope or nil"
    end

    command = %Command{
      name: name,
      description: description,
      execute: command_executor(name, fun),
      scope: scope,
      requires_buffer: opts[:requires_buffer],
      agent_help: opts[:agent_help] and labels == {name, description}
    }

    case Command.register(command, Loader.command_visibility()) do
      :ok ->
        :ok

      {:error, reason} ->
        Minga.Log.warning(:config, "command registration failed: #{inspect(reason)}")
    end

    :ok
  end

  @spec command_executor(atom(), function()) :: (term() -> term())
  defp command_executor(name, fun) when is_function(fun, 0) do
    fn state ->
      Task.Supervisor.start_child(Minga.Eval.TaskSupervisor, fn -> run_command(name, fun, []) end)
      state
    end
  end

  defp command_executor(_name, fun) when is_function(fun, 1) do
    fn state -> {:config_input_command, state, fun} end
  end

  @spec run_command(atom(), function(), [term()]) :: term()
  defp run_command(name, fun, arguments) do
    apply(fun, arguments)
  rescue
    e ->
      msg = "Command #{name} failed: #{Exception.message(e)}"
      Minga.Log.warning(:config, msg)

      try do
        Minga.API.message(msg)
      catch
        :exit, _ -> :ok
      end
  end

  @doc """
  Registers a lifecycle hook for an editor event.

  Hooks run asynchronously under a TaskSupervisor, so they won't block
  editing. Crashes are logged but don't affect the editor.

  ## Supported events

  * `:after_save` — receives `(buffer_pid, file_path)`
  * `:after_open` — receives `(buffer_pid, file_path)`
  * `:on_mode_change` — receives `(old_mode, new_mode)`

  ## Examples

      on :after_save, fn _buf, path ->
        System.cmd("mix", ["format", path])
      end
  """
  @doc minga_help: :config
  alias Minga.Config.Hooks

  @spec on(Hooks.event(), function()) :: :ok
  def on(event, fun) when is_atom(event) and is_function(fun) do
    case Hooks.register(event, fun) do
      :ok -> :ok
      {:error, reason} -> raise ArgumentError, reason
    end
  end

  @doc """
  Sets per-filetype option overrides.

  When a buffer of the given filetype is active, these values override
  the global defaults.

  ## Examples

      for_filetype :go, tab_width: 8
      for_filetype :python, tab_width: 4
      for_filetype :elixir, tab_width: 2, autopair: true
  """
  @doc minga_help: :config
  @spec for_filetype(atom(), keyword()) :: :ok
  def for_filetype(filetype, opts) when is_atom(filetype) and is_list(opts) do
    for {name, value} <- opts do
      case Options.set_for_filetype(options_server(), filetype, name, value) do
        {:ok, _} -> :ok
        {:error, msg} -> raise ArgumentError, "for_filetype #{filetype}: #{msg}"
      end
    end

    :ok
  end

  @doc """
  Sets per-server LSP settings.

  Settings are deep-merged with language defaults from `ServerConfig.settings`. Use the server name from the language definition, such as `:expert`, `:rust_analyzer`, or `:typescript_language_server`.

  ## Examples

      lsp_settings :rust_analyzer, %{"rust-analyzer" => %{"cargo" => %{"allFeatures" => false}}}
      lsp_settings :typescript_language_server, %{"typescript" => %{"format" => %{"enable" => false}}}
  """
  @doc minga_help: :config
  @spec lsp_settings(atom(), keyword() | map()) :: :ok
  def lsp_settings(server_name, settings) when is_atom(server_name) and is_list(settings) do
    put_lsp_settings(server_name, normalize_settings(settings))
  end

  def lsp_settings(server_name, settings) when is_atom(server_name) and is_map(settings) do
    put_lsp_settings(server_name, normalize_settings(settings))
  end

  @doc """
  Declares filetype-scoped keybindings.

  Bindings declared inside the block are scoped to the given filetype
  and appear under the `SPC m` leader prefix. This is the primary way
  to define language-specific key bindings.

  ## Examples

      keymap :elixir do
        bind :normal, "SPC m t", :mix_test, "Run tests"
        bind :normal, "SPC m f", :mix_format, "Format with mix"
      end

      keymap :markdown do
        bind :normal, "SPC m p", :markdown_preview, "Preview"
      end
  """
  @doc minga_help: :config
  defmacro keymap(filetype, do: block) do
    quote do
      Minga.Config.__keymap_scope__(unquote(filetype), fn ->
        unquote(block)
      end)
    end
  end

  @doc "Internal helper that evaluates the body of `keymap/2` for one filetype."
  @spec __keymap_scope__(atom(), (-> term())) :: :ok
  def __keymap_scope__(filetype, fun) when is_atom(filetype) and is_function(fun, 0) do
    # Store the filetype in process dictionary so bind/5 can pick it up
    previous = Process.get(:minga_config_filetype)
    Process.put(:minga_config_filetype, filetype)

    try do
      fun.()
    after
      if previous do
        Process.put(:minga_config_filetype, previous)
      else
        Process.delete(:minga_config_filetype)
      end
    end

    :ok
  end

  @doc """
  Declares a popup rule for a buffer name pattern.

  When a buffer whose name matches `pattern` is opened, it will be
  displayed according to the rule instead of replacing the current buffer.
  Later registrations with the same pattern override earlier ones, so user
  config overrides built-in defaults.

  ## Split mode (default)

      popup "*Warnings*", side: :bottom, size: {:percent, 30}, focus: false
      popup "*compilation*", side: :bottom, size: {:percent, 25}, focus: false
      popup ~r/\\*grep/, side: :right, size: {:percent, 40}, focus: true

  ## Float mode

      popup ~r/\\*Help/, display: :float, width: {:percent, 60},
        height: {:percent, 70}, border: :rounded, focus: true, auto_close: true

  ## Options

  See `Minga.Popup.Rule` for the full list of supported options.
  """
  @doc minga_help: :config
  @spec popup(Regex.t() | String.t(), keyword()) :: :ok
  def popup(pattern, opts \\ []) when is_binary(pattern) or is_struct(pattern, Regex) do
    rule = PopupRule.new(pattern, opts)
    PopupRegistry.unregister(pattern)
    PopupRegistry.register(rule)
  end

  @doc """
  Declares a built-in extension to load. Its module is already on Minga's code path.

  ## Examples

      extension Minga.Extensions.MCP
  """
  @doc minga_help: :config
  @spec extension(module()) :: :ok
  def extension(module) when is_atom(module), do: extension(module, [])

  @doc """
  Declares a local, Git, or Hex extension to load from `config.exs`.

  ## Your first extension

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

  Save that file as `~/code/minga_hello/extension.ex`, then add `extension :minga_hello, path: "~/code/minga_hello"` to `~/.config/minga/config.exs`. No Minga source checkout is required. Restart Minga, press `SPC o h` in normal mode, then press `SPC b m` to open `*Messages*` and read the greeting.

  Writing source in scratch does not load or activate it. Extensions run as trusted Elixir code inside the Minga VM. This build requires restarting Minga to activate new or changed extension code; configuration reload alone does not do it (ADR-0003). Help is read-only and does not grant permission to install or execute code.

  Provide exactly one source: `path:` (local folder), `git:` (with optional `branch:` or `ref:`), or `hex:` (with optional `version:` or `app:`). Built-in extension modules may omit a source. Extra keyword options are passed to `init/1`.
  """
  @doc minga_help: :config,
       minga_examples: [first_extension: "Your first extension"],
       minga_search: [
         "create an extension",
         "write a local extension",
         "load an extension from path"
       ]
  @spec extension(atom(), keyword()) :: :ok
  def extension(name, opts) when is_atom(name) and is_list(opts) do
    has_path = Keyword.has_key?(opts, :path)
    has_git = Keyword.has_key?(opts, :git)
    has_hex = Keyword.has_key?(opts, :hex)

    source_count = Enum.count([has_path, has_git, has_hex], & &1)

    if source_count > 1 do
      raise ArgumentError,
            "extension #{name}: only one of :path, :git, or :hex can be specified"
    end

    case source_count do
      0 -> register_module_extension(name, opts)
      1 -> register_extension_source(name, opts, {has_path, has_git, has_hex})
    end
  end

  # Source-free names that Minga once shipped, mapped to the declaration that replaces them.
  # Earlier releases told users to add these lines, so they warn instead of aborting the config.
  @retired_extensions %{
    git_porcelain:
      ~s(extension :minga_git_extended, git: "https://github.com/getminga/minga-git-extended")
  }

  @spec register_module_extension(module(), keyword()) :: :ok
  defp register_module_extension(name, _opts) when is_map_key(@retired_extensions, name) do
    Minga.Log.warning(
      :config,
      "extension #{inspect(name)} is no longer bundled and was skipped. Replace it with `#{@retired_extensions[name]}` and restart."
    )
  end

  defp register_module_extension(module, opts) when is_atom(module) and is_list(opts) do
    if Code.ensure_loaded?(module) and function_exported?(module, :name, 0) do
      ExtRegistry.register_module(module.name(), module, opts)
    else
      raise ArgumentError,
            "extension #{inspect(module)}: one of :path, :git, or :hex is required unless the argument is a loaded Minga.Extension module"
    end
  end

  # Only a project's config is held to the ownership rule. The user's own global config is trusted as written.
  @spec own_extension_sources(String.t(), {:owner, non_neg_integer() | nil} | nil) ::
          {:ok, String.t()} | {:error, Minga.Project.Trust.code_refusal()}
  defp own_extension_sources(expanded, nil), do: {:ok, expanded}

  # The folder is a code root: its own all the way down and safe all the way up. What is registered is the
  # canonical path that was checked, so no other spelling of it is read later.
  defp own_extension_sources(expanded, {:owner, user_id}) do
    Minga.Project.Trust.code_root(expanded, user_id)
  end

  @doc """
  Expands a path that a config file wrote.

  A relative path in a config file means "next to this file", wherever the editor was started: while a config file is being evaluated, `path` is expanded against that file's folder. Outside a config file there is no such folder, and the path is expanded as written.
  """
  @spec expand_config_path(String.t()) :: String.t()
  def expand_config_path(path) when is_binary(path),
    do: expand_extension_path(path, Process.get(:minga_config_file))

  @doc """
  Resolves a folder of code that a config file names, such as a grammar's sources.

  The path is expanded next to the config file (`expand_config_path/1`). While a project's config is evaluated, the folder is also held to the ownership rule for a folder of code (`Minga.Project.Trust.code_root/3`): what comes back is its canonical path, or the reason it is not used. `..` gains nothing, because the folder is judged where it really is. The user's own config is not held to the rule.
  """
  @spec config_code_folder(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  def config_code_folder(path) when is_binary(path) do
    expanded = expand_config_path(path)

    case own_extension_sources(expanded, Process.get(:minga_config_owner)) do
      {:ok, folder} -> {:ok, folder}
      {:error, reason} -> {:error, "#{expanded} not used: #{Minga.Project.Trust.explain(reason)}"}
    end
  end

  @doc """
  Reads a file that a config file names, such as a grammar's query file.

  The path is expanded next to the config file. While a project's config is evaluated, the file is read the way the config itself is: opened, examined as the open file, and read from that same file (`Minga.Project.Trust.read_config_file/3`).
  """
  @spec read_config_named_file(String.t()) :: {:ok, binary()} | {:error, term()}
  def read_config_named_file(path) when is_binary(path) do
    expanded = expand_config_path(path)

    case Process.get(:minga_config_owner) do
      {:owner, user_id} ->
        with {:ok, content, _canonical} <-
               Minga.Project.Trust.read_config_file(expanded, user_id),
             do: {:ok, content}

      nil ->
        File.read(expanded)
    end
  end

  @spec expand_extension_path(String.t(), String.t() | nil) :: String.t()
  defp expand_extension_path(path, config_file) when is_binary(config_file),
    do: Path.expand(path, Path.dirname(config_file))

  defp expand_extension_path(path, nil), do: Path.expand(path)

  @spec register_extension_source(atom(), keyword(), {boolean(), boolean(), boolean()}) :: :ok
  defp register_extension_source(name, opts, {true, false, false}) do
    {path, config} = Keyword.pop(opts, :path)
    expanded = expand_extension_path(path, Process.get(:minga_config_file))

    unless File.dir?(expanded) do
      Minga.Log.warning(:config, "extension #{name}: path does not exist: #{expanded}")
    end

    case own_extension_sources(expanded, Process.get(:minga_config_owner)) do
      {:ok, checked} ->
        ExtRegistry.register(name, checked, config)

      {:error, reason} ->
        # A project's config may only point at code that is the user's own. The rest of the file still applies.
        Minga.Log.warning(
          :config,
          "extension #{name}: #{expanded} not loaded: #{Minga.Project.Trust.explain(reason)}"
        )

        :ok
    end
  end

  defp register_extension_source(name, opts, {false, true, false}) do
    {url, rest} = Keyword.pop(opts, :git)

    unless is_binary(url) and url != "" do
      raise ArgumentError, "extension #{name}: :git value must be a non-empty URL string"
    end

    ExtRegistry.register_git(name, url, rest)
  end

  defp register_extension_source(name, opts, {false, false, true}) do
    {package, rest} = Keyword.pop(opts, :hex)

    unless is_binary(package) and package != "" do
      raise ArgumentError, "extension #{name}: :hex value must be a non-empty package name"
    end

    case ExtRegistry.register_hex(name, package, rest) do
      :ok ->
        :ok

      {:error, {:hex_app_required, ^name, ^package}} ->
        raise ArgumentError,
              "extension #{name}: :app is required when the extension name differs from Hex package #{inspect(package)}"

      {:error, {:invalid_hex_app, app}} ->
        raise ArgumentError,
              "extension #{name}: :app must be a non-nil atom, got: #{inspect(app)}"
    end
  end

  @doc """
  Declares an MCP stdio server for the optional MCP extension.

  The declaration is inert unless `extension Minga.Extensions.MCP` is also enabled. Servers are normalized later by the agent provider and start lazily only when the agent uses an MCP meta-tool.

  ## Examples

      mcp_server "github", command: "npx", args: ["-y", "@modelcontextprotocol/server-github"], env: %{"GITHUB_TOKEN" => "..."}
  """
  @doc minga_help: :config
  @spec mcp_server(String.t(), keyword()) :: :ok
  def mcp_server(name, opts) when is_binary(name) and is_list(opts) do
    server = options_server()
    command = Keyword.get(opts, :command)

    unless is_binary(command) and command != "" do
      raise ArgumentError, "mcp_server #{inspect(name)}: :command must be a non-empty string"
    end

    config = %{
      name: name,
      command: command,
      args: Keyword.get(opts, :args, []),
      env: Keyword.get(opts, :env, %{}),
      enabled: Keyword.get(opts, :enabled, true)
    }

    current = Options.get(server, :agent_mcp_servers)

    case Options.set(server, :agent_mcp_servers, Enum.concat(current, [config])) do
      {:ok, _servers} -> :ok
      {:error, message} -> raise ArgumentError, "mcp_server #{inspect(name)}: #{message}"
    end
  end

  @doc """
  Declares a named HTTPS gateway that you can connect from `/model`.

      model_gateway :work, base_url: "https://gateway.example.com/v1"

  The gateway discovers model IDs. Use `:models` only for IDs it omits or models that need explicit limits, tool support, or thinking levels.
  """
  @doc minga_help: :config
  @spec model_gateway(atom() | String.t(), keyword()) :: :ok
  def model_gateway(name, opts) when (is_atom(name) or is_binary(name)) and is_list(opts) do
    case Process.get(:minga_config_model_gateways) do
      gateways when is_map(gateways) ->
        case MingaAgent.ModelGateway.new(name, opts) do
          {:ok, %{name: id}} when is_map_key(gateways, id) ->
            raise ArgumentError,
                  "model_gateway #{id}: each gateway name can be declared only once"

          {:ok, gateway} ->
            Process.put(:minga_config_model_gateways, Map.put(gateways, gateway.name, gateway))
            :ok

          {:error, message} ->
            raise ArgumentError, "model_gateway: #{message}"
        end

      nil ->
        raise ArgumentError,
              "Declare model_gateway in your main config.exs, not in a project config."
    end
  end

  @spec put_lsp_settings(atom(), lsp_settings()) :: :ok
  defp put_lsp_settings(server_name, settings) do
    existing = Process.get(:minga_config_lsp_settings, %{})
    merged = Map.update(existing, server_name, settings, &deep_merge(&1, settings))
    Process.put(:minga_config_lsp_settings, merged)
    :ok
  end

  @spec normalize_settings(keyword() | map()) :: lsp_settings()
  defp normalize_settings(settings) when is_list(settings) do
    settings
    |> Map.new(fn {key, value} -> {normalize_key(key), normalize_value(value)} end)
  end

  defp normalize_settings(settings) when is_map(settings) do
    settings
    |> Map.new(fn {key, value} -> {normalize_key(key), normalize_value(value)} end)
  end

  @spec normalize_value(term()) :: term()
  defp normalize_value([]), do: []

  defp normalize_value(value) when is_list(value) do
    if Keyword.keyword?(value) do
      normalize_settings(value)
    else
      Enum.map(value, &normalize_value/1)
    end
  end

  defp normalize_value(value) when is_map(value), do: normalize_settings(value)
  defp normalize_value(value), do: value

  @spec normalize_key(term()) :: String.t()
  defp normalize_key(key) when is_atom(key), do: Atom.to_string(key)
  defp normalize_key(key) when is_binary(key), do: key
  defp normalize_key(key), do: to_string(key)

  @spec deep_merge(lsp_settings(), lsp_settings()) :: lsp_settings()
  defp deep_merge(left, right) when is_map(left) and is_map(right) do
    Map.merge(left, right, fn _key, left_value, right_value ->
      merge_lsp_setting(left_value, right_value)
    end)
  end

  @spec merge_lsp_setting(term(), term()) :: term()
  defp merge_lsp_setting(left, right) when is_map(left) and is_map(right),
    do: deep_merge(left, right)

  defp merge_lsp_setting(_left, right), do: right
end
