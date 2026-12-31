defmodule Minga.Keymap.Active do
  @moduledoc """
  Mutable keymap store backed by ETS for lock-free reads.

  Holds the active leader trie, per-mode binding overrides, filetype-scoped
  bindings, and per-scope overrides. Initialized from `Minga.Keymap.Defaults`
  on startup, then mutated by user config via `bind/4` and `bind/5`.

  Backed by ETS with `read_concurrency: true` so keystroke processing reads
  bindings without a GenServer round-trip. The GenServer exists only to own
  the ETS table lifecycle. Writes go directly to ETS (no serialization
  needed since binds only happen during config evaluation, which is
  single-threaded).

  ## Binding modes

  User bindings can target any vim mode:

  * `:normal` — leader sequences (SPC ...) and single-key overrides
  * `:insert` — single-key or multi-key sequences in insert mode
  * `:visual` — bindings active in visual mode
  * `:operator_pending` — bindings active in operator-pending mode
  * `:command` — bindings active in command mode

  ## Filetype-scoped bindings

  Bindings scoped to a filetype appear under the `SPC m` leader prefix. Pass
  `filetype: :elixir` to `bind/5` to register a binding that only activates
  when the active buffer's filetype matches.

  ## Per-scope overrides

  Bindings scoped to a keymap scope (`:agent`, `:file_tree`) override the
  defaults declared in the scope module. Pass a `{scope, vim_state}` tuple
  as the mode to target a specific scope.
  """

  use GenServer

  alias Minga.Keymap.Bindings
  alias Minga.Keymap.Defaults
  alias Minga.Keymap.ExtensionShortcuts
  alias Minga.Keymap.KeyParser
  alias Minga.Keymap.NativeLeaderGroup
  alias Minga.Keymap.NormalPrefixes
  alias Minga.Keymap.Scope

  @typedoc """
  Per-scope, per-vim-state binding overrides from user config.

  Outer key is the scope name, inner key is the vim state.
  """
  @type scope_overrides :: %{
          (Scope.scope_name() | ExtensionShortcuts.scope()) => %{
            Scope.vim_state() => Bindings.node_t()
          }
        }

  @typedoc "Per-filetype binding tries for SPC m."
  @type filetype_tries :: %{atom() => Bindings.node_t()}

  @typedoc "Per-{filetype, mode} binding tries for direct filetype-scoped overrides."
  @type filetype_mode_tries :: %{{atom(), atom()} => Bindings.node_t()}

  @typedoc "Per-mode binding tries for insert, visual, operator_pending, command."
  @type mode_tries :: %{atom() => Bindings.node_t()}

  # ETS keys
  @leader_trie_key :leader_trie
  @native_gui_leader_trie_key :native_gui_leader_trie
  @native_gui_leader_groups_key :native_gui_leader_groups
  @normal_overrides_key :normal_overrides
  @routing_revision_key :routing_revision
  @scope_overrides_key :scope_overrides
  @focused_shortcuts_key :focused_shortcuts
  @normal_prefix_trie_key :normal_prefix_trie
  @filetype_tries_key :filetype_tries
  @filetype_mode_tries_key :filetype_mode_tries
  @mode_tries_key :mode_tries
  @source_bindings_key :source_bindings
  @scope_modules_key :scope_modules

  @typedoc "An explicit scope or a Vim binding mode."
  @type binding_mode :: atom() | {Scope.scope_name() | ExtensionShortcuts.scope(), atom()}

  require ExtensionShortcuts

  defguardp bindable_scope(scope)
            when is_atom(scope) or ExtensionShortcuts.focused_scope?(scope)

  @typedoc "Source that contributed registry entries."
  @type contribution_source :: :builtin | :config | {:extension, atom()}

  @typedoc "Source-owned binding identity targeting the actual trie entry."
  @type binding_identity ::
          {:normal_leader, [Bindings.key()]}
          | {:normal_single, Bindings.key()}
          | {:filetype_normal, atom(), [Bindings.key()]}
          | {:filetype_mode, atom(), atom(), [Bindings.key()]}
          | {:mode, atom(), [Bindings.key()]}
          | {:scope, Scope.scope_name() | ExtensionShortcuts.scope(), atom(), [Bindings.key()]}

  @type source_binding :: {contribution_source(), binding_identity()}

  @type start_opt ::
          {:name, atom() | nil}
          | {:scope_modules, :registered | [module()]}

  # Shifted named keys are direct. Keep the existing bare chords as local-leader shorthand.
  defguardp is_direct_normal_key(key)
            when elem(key, 1) == 0x01 and elem(key, 0) in [?\s, ?\t, ?\r, 27, 127]

  # ── GenServer (table lifecycle only) ────────────────────────────────────────

  @doc """
  Starts the keymap store and creates the backing ETS table.

  Pass `name: nil` to start anonymously (no registered name, unnamed ETS
  table). Useful for isolated test fixtures: pass the returned pid to
  server-aware functions instead of generating per-test atoms.

  `scope_modules: []` projects no scope declarations. A fixed module list uses
  those declarations only; `:registered` (the default) follows the live scope
  registry, including registered names that differ from their module's name.
  Reset removes binding overrides without changing this scope source.
  """
  @spec start_link([start_opt()]) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    scopes = Keyword.get(opts, :scope_modules, :registered)
    source = if is_nil(name), do: :anonymous, else: name
    gen_opts = if is_nil(name), do: [], else: [name: name]
    GenServer.start_link(__MODULE__, {source, scopes}, gen_opts)
  end

  @impl GenServer
  def init({:anonymous, scopes}) do
    table = :ets.new(:keymap_active, [:set, :public, read_concurrency: true])
    seed_defaults(table)
    :ets.insert(table, [{@scope_modules_key, scopes}, {@routing_revision_key, make_ref(), 0, 0}])
    :ok = Minga.EtsTableRegistry.register(__MODULE__, table)
    {:ok, %{table: table}}
  end

  def init({name, scopes}) do
    table = :ets.new(table_name(name), [:set, :public, :named_table, read_concurrency: true])
    seed_defaults(table)
    :ets.insert(table, [{@scope_modules_key, scopes}, {@routing_revision_key, make_ref(), 0, 0}])
    :ok = Minga.EtsTableRegistry.register(__MODULE__, table)
    {:ok, %{table: table}}
  end

  @impl GenServer
  def handle_call(:table_name, _from, %{table: table} = state) do
    {:reply, table, state}
  end

  # ── Client API (reads go directly to ETS) ───────────────────────────────────

  @doc """
  Returns the current leader trie (defaults + user overrides).
  """
  @spec leader_trie() :: Bindings.node_t()
  @spec leader_trie(GenServer.server()) :: Bindings.node_t()
  def leader_trie, do: leader_trie(__MODULE__)

  def leader_trie(server), do: stored_leader_trie(server)

  @doc "Returns the leader trie for a native GUI or the default frontend."
  @spec leader_trie(GenServer.server(), atom()) :: Bindings.node_t()
  def leader_trie(server, :native_gui) do
    case :ets.lookup(table_name(server), @native_gui_leader_trie_key) do
      [{@native_gui_leader_trie_key, trie}] -> trie
      [] -> leader_trie(server)
    end
  end

  def leader_trie(server, _frontend), do: leader_trie(server)

  @doc """
  Returns the command the leader sequence `keys` (without the leader key) runs, or nil.

  Reads one row of an index kept beside the leader trie, so a caller on the render path does not copy the whole trie.
  """
  @spec leader_command_at(GenServer.server(), [Bindings.key()]) :: atom() | tuple() | nil
  def leader_command_at(server, keys) when is_list(keys) do
    ets_get(server, {:leader_command_at, keys}, nil)
  end

  @doc "Returns the shortest leader sequence (without the leader key) bound to `command`, or nil."
  @spec leader_keys_for(GenServer.server(), atom() | tuple()) :: [Bindings.key()] | nil
  def leader_keys_for(server, command) do
    ets_get(server, {:leader_keys_for, command}, nil)
  end

  @doc """
  The leader key sequence that runs `command`, as the design writes it (`SPC s p`), or `""` when no leader key runs it.

  A command bound twice (`SPC s p` and its alias `SPC /`) is taught by its mnemonic sequence, the one spelled in letters. Reads one row of the index kept beside the live trie, so a user override is what gets taught and a caller on the render path does not copy the trie.
  """
  @spec leader_key(atom(), GenServer.server()) :: String.t()
  def leader_key(command, server \\ __MODULE__) when is_atom(command) do
    case ets_get(server, {:leader_key_taught, command}, nil) do
      nil -> ""
      keys -> "SPC " <> Bindings.format_sequence(keys)
    end
  end

  @spec mnemonic?([Bindings.key()]) :: boolean()
  defp mnemonic?(keys) do
    Enum.all?(keys, fn
      {codepoint, 0} -> codepoint in ?a..?z or codepoint in ?A..?Z
      _modified -> false
    end)
  end

  @typedoc "Changes when key routing is rebuilt, including changes that restore identical bindings."
  @type routing_revision :: {reference(), non_neg_integer(), reference() | nil}

  @doc "Observes a settled routing revision without waiting for a binding mutation to complete."
  @spec routing_revision(GenServer.server()) :: {:ok, routing_revision()} | :unavailable
  def routing_revision(server) do
    table = table_name(server)

    case :ets.lookup(table, @routing_revision_key) do
      [{@routing_revision_key, epoch, revision, 0}] ->
        scope_revision =
          case :ets.lookup(table, @scope_modules_key) do
            [{@scope_modules_key, :registered}] -> Minga.Keymap.Scope.Registry.snapshot().revision
            _fixed -> nil
          end

        {:ok, {epoch, revision, scope_revision}}

      _changing ->
        :unavailable
    end
  rescue
    ArgumentError -> :unavailable
  catch
    :exit, _ -> :unavailable
  end

  @doc "Reads routing data only if the same settled revision brackets the entire read."
  @spec read_routing(GenServer.server(), (-> result)) ::
          {:ok, routing_revision(), result} | :unavailable
        when result: term()
  def read_routing(server, read) do
    with {:ok, revision} = observed <- routing_revision(server),
         data = read.(),
         ^observed <- routing_revision(server) do
      {:ok, revision, data}
    else
      _changed -> :unavailable
    end
  end

  @doc "Returns this owner's named scope declarations from its required source selector."
  @spec scope_declarations(GenServer.server()) :: %{Scope.scope_name() => module()}
  def scope_declarations(server) do
    [{@scope_modules_key, source}] = :ets.lookup(table_name(server), @scope_modules_key)

    case source do
      :registered -> Scope.registered_declarations()
      modules when is_list(modules) -> Map.new(modules, &{&1.name(), &1})
    end
  end

  @doc """
  Returns normal-mode binding overrides as a map.

  These are merged on top of `Defaults.normal_bindings()` at lookup time.
  """
  @spec normal_overrides() :: %{Bindings.key() => {atom(), String.t()}}
  @spec normal_overrides(GenServer.server()) :: %{Bindings.key() => {atom(), String.t()}}
  def normal_overrides, do: normal_overrides(__MODULE__)
  def normal_overrides(server), do: ets_get(server, @normal_overrides_key, %{})

  @doc """
  Returns the merged normal-mode bindings (defaults + user overrides).
  """
  @spec normal_bindings() :: %{Bindings.key() => {atom(), String.t()}}
  @spec normal_bindings(GenServer.server()) :: %{Bindings.key() => {atom(), String.t()}}
  def normal_bindings, do: normal_bindings(__MODULE__)

  def normal_bindings(server) do
    overrides = normal_overrides(server)
    Map.merge(Defaults.normal_bindings(), overrides)
  end

  @doc """
  Returns the binding trie for a specific mode (insert, visual, etc.).

  Returns an empty trie if no user bindings have been defined for that mode.
  """
  @spec mode_trie(atom()) :: Bindings.node_t()
  @spec mode_trie(GenServer.server(), atom()) :: Bindings.node_t()
  def mode_trie(mode), do: mode_trie(__MODULE__, mode)

  def mode_trie(server, mode) when is_atom(mode) do
    tries = ets_get(server, @mode_tries_key, %{})
    Map.get(tries, mode, Bindings.new())
  end

  @doc """
  Returns the filetype-scoped binding trie for SPC m.

  Returns an empty trie if no bindings have been defined for the filetype.
  """
  @spec filetype_trie(atom()) :: Bindings.node_t()
  @spec filetype_trie(GenServer.server(), atom()) :: Bindings.node_t()
  def filetype_trie(filetype), do: filetype_trie(__MODULE__, filetype)

  def filetype_trie(server, filetype) when is_atom(filetype) do
    tries = ets_get(server, @filetype_tries_key, %{})
    Map.get(tries, filetype, Bindings.new())
  end

  @doc """
  Returns the filetype-scoped binding trie for a specific mode.

  Used to check for direct filetype-specific key overrides before global bindings.
  Returns an empty trie if no bindings exist for the combination.
  """
  @spec filetype_mode_trie(atom(), atom()) :: Bindings.node_t()
  @spec filetype_mode_trie(GenServer.server(), atom(), atom()) :: Bindings.node_t()
  def filetype_mode_trie(filetype, mode),
    do: filetype_mode_trie(__MODULE__, filetype, mode)

  def filetype_mode_trie(server, filetype, mode)
      when is_atom(filetype) and is_atom(mode) do
    tries = ets_get(server, @filetype_mode_tries_key, %{})
    Map.get(tries, {filetype, mode}, Bindings.new())
  end

  @doc """
  Resolves a key binding for a mode with filetype priority.

  Checks the filetype-scoped trie first, then falls back to the global
  mode trie, preserving `{:prefix, sub_node}` entries and merging shared
  prefix subtrees when both layers bind beneath the same key.

  This is the single lookup function mode modules should use instead of
  calling `mode_trie/1` directly.
  """
  @spec resolve_mode_binding(atom(), atom() | nil, Bindings.key()) ::
          {:command, atom() | tuple()} | {:prefix, Bindings.node_t()} | :not_found
  @spec resolve_mode_binding(GenServer.server(), atom(), atom() | nil, Bindings.key()) ::
          {:command, atom() | tuple()} | {:prefix, Bindings.node_t()} | :not_found
  def resolve_mode_binding(mode, filetype, key),
    do: resolve_mode_binding(__MODULE__, mode, filetype, key)

  def resolve_mode_binding(server, mode, nil, key)
      when is_atom(mode) and (is_atom(key) or is_tuple(key)),
      do: lookup_global_mode(server, mode, key)

  def resolve_mode_binding(server, mode, filetype, key)
      when is_atom(mode) and is_atom(filetype) and (is_atom(key) or is_tuple(key)) do
    ft_trie = filetype_mode_trie(server, filetype, mode)

    case {Bindings.lookup(ft_trie, key), lookup_global_mode(server, mode, key)} do
      {{:command, _} = match, _global} -> match
      {{:prefix, ft_sub}, {:prefix, global_sub}} -> {:prefix, Bindings.merge(global_sub, ft_sub)}
      {{:prefix, _} = match, :not_found} -> match
      # A partial prefix in the filetype trie does not block a direct command in the global trie.
      {{:prefix, _ft_sub}, {:command, _} = match} -> match
      {:not_found, global_result} -> global_result
    end
  end

  @spec lookup_global_mode(GenServer.server(), atom(), Bindings.key()) ::
          {:command, atom() | tuple()} | {:prefix, Bindings.node_t()} | :not_found
  defp lookup_global_mode(server, mode, key) do
    trie = mode_trie(server, mode)
    Bindings.lookup(trie, key)
  end

  @doc """
  Returns scope-specific binding overrides from user config.
  """
  @spec scope_overrides() :: scope_overrides()
  @spec scope_overrides(GenServer.server()) :: scope_overrides()
  def scope_overrides, do: scope_overrides(__MODULE__)
  def scope_overrides(server), do: ets_get(server, @scope_overrides_key, %{})

  @doc """
  Returns the override trie for a specific scope and vim state.

  Returns an empty trie if no user overrides exist for that combination.
  """
  @spec scope_trie(Scope.scope_name() | ExtensionShortcuts.scope(), Scope.vim_state()) ::
          Bindings.node_t()
  @spec scope_trie(
          GenServer.server(),
          Scope.scope_name() | ExtensionShortcuts.scope(),
          Scope.vim_state()
        ) ::
          Bindings.node_t()
  def scope_trie(scope, vim_state), do: scope_trie(__MODULE__, scope, vim_state)

  def scope_trie(server, scope, vim_state) do
    server
    |> ets_get(@scope_overrides_key, %{})
    |> Map.get(scope, %{})
    |> Map.get(vim_state, Bindings.new())
  end

  @doc "Returns the defaults and command identities for this exact source and focused scope."
  @spec focused_shortcuts(
          GenServer.server(),
          contribution_source(),
          ExtensionShortcuts.scope()
        ) ::
          ExtensionShortcuts.defaults() | nil
  def focused_shortcuts(server, source, scope),
    do: ets_get(server, {@focused_shortcuts_key, {source, scope}}, nil)

  @doc "Returns the compiled editor-scope Normal prefix trie, including configured bindings."
  @spec normal_prefix_trie(GenServer.server()) :: Bindings.node_t()
  def normal_prefix_trie(server),
    do: ets_get(server, @normal_prefix_trie_key, NormalPrefixes.trie())

  # ── Bind API ────────────────────────────────────────────────────────────────

  @doc """
  Binds a key sequence to a command in the given mode.

  For normal mode, leader sequences (starting with `SPC`) are added to
  the leader trie. Single-key bindings override defaults. For other modes
  (insert, visual, operator_pending, command), bindings are stored in
  per-mode tries.

  Returns `:ok` on success or `{:error, reason}` on failure.

  ## Examples

      bind(:normal, "SPC g s", :git_status, "Git status")
      bind(:normal, "Q", :replay_macro_q, "Replay macro q")
      bind(:insert, "C-j", :next_line, "Next line")
      bind(:visual, "SPC x", :custom_delete, "Custom delete")
  """
  @spec bind(binding_mode(), String.t(), atom(), String.t()) ::
          :ok | {:error, String.t()}
  @spec bind(GenServer.server(), binding_mode(), String.t(), atom(), String.t()) ::
          :ok | {:error, String.t()}
  def bind(mode, key_str, command, description),
    do: bind(__MODULE__, mode, key_str, command, description)

  def bind(server, mode, key_str, command, description)
      when is_binary(key_str) and is_atom(command) and is_binary(description) do
    bind_and_track(server, mode, key_str, command, description, [], :config)
  end

  @doc """
  Binds a key sequence to a command with options.

  Supports `filetype:` for bindings under SPC m and `native_gui_group:` to replace a global leader binding with a group on native GUIs.

  ## Examples

      bind(:normal, "SPC m t", :mix_test, "Run tests", filetype: :elixir)
      bind(:normal, "SPC m p", :markdown_preview, "Preview", filetype: :markdown)
  """
  @spec bind(binding_mode(), String.t(), atom(), String.t(), keyword()) ::
          :ok | {:error, String.t()}
  @spec bind(
          GenServer.server(),
          binding_mode(),
          String.t(),
          atom(),
          String.t(),
          keyword()
        ) :: :ok | {:error, String.t()}
  def bind(mode, key_str, command, description, opts),
    do: bind(__MODULE__, mode, key_str, command, description, opts)

  def bind(server, mode, key_str, command, description, opts)
      when (is_atom(mode) or is_tuple(mode)) and is_binary(key_str) and is_atom(command) and
             is_binary(description) and is_list(opts) do
    source = Keyword.get(opts, :source, :config)
    clean_opts = Keyword.delete(opts, :source)
    bind_and_track(server, mode, key_str, command, description, clean_opts, source)
  end

  @doc """
  Removes a key binding from the given mode.

  Mirrors the dispatch logic of `bind/4`: for normal mode, leader
  sequences are removed from the leader trie and single-key bindings
  are removed from normal overrides. For other modes, the binding is
  removed from the per-mode trie.

  Returns `:ok` on success or `{:error, reason}` on failure.

  ## Examples

      unbind(:normal, "SPC g s")
      unbind(:insert, "C-j")
  """
  @spec unbind(binding_mode(), String.t()) :: :ok | {:error, String.t()}
  @spec unbind(GenServer.server(), binding_mode(), String.t()) ::
          :ok | {:error, String.t()}
  def unbind(mode, key_str), do: unbind_binding(__MODULE__, mode, key_str, [])

  def unbind(server, mode, key_str)
      when (is_atom(mode) or is_tuple(mode)) and is_binary(key_str) do
    unbind_binding(server, mode, key_str, [])
  end

  @doc """
  Removes a filetype-scoped key binding.

  ## Examples

      unbind(:normal, "SPC m t", filetype: :org)
  """
  @spec unbind(binding_mode(), String.t(), keyword()) :: :ok | {:error, String.t()}
  @spec unbind(GenServer.server(), binding_mode(), String.t(), keyword()) ::
          :ok | {:error, String.t()}
  def unbind(mode, key_str, opts), do: unbind(__MODULE__, mode, key_str, opts)

  def unbind(server, mode, key_str, opts)
      when (is_atom(mode) or is_tuple(mode)) and is_binary(key_str) and is_list(opts) do
    clean_opts = Keyword.delete(opts, :source)
    unbind_binding(server, mode, key_str, clean_opts)
  end

  @doc "Registers an admitted extension's complete binding set; a rejected declaration writes nothing."
  @spec register_extension_bindings(
          GenServer.server(),
          contribution_source(),
          [Minga.Extension.keybind_spec()],
          ExtensionShortcuts.scopes()
        ) :: :ok | {:error, ExtensionShortcuts.error()}
  def register_extension_bindings(server, source, regular, focused) do
    with {:ok, prepared} <- prepare_extension_bindings(server, source, regular) do
      routing_mutation(server, fn ->
        install_extension_bindings(server, source, prepared, focused)
      end)
    end
  end

  @typep prepared_binding ::
           {binding_mode(), [Bindings.key()], atom(), String.t(), keyword(), binding_identity(),
            NativeLeaderGroup.t() | nil}

  @spec install_extension_bindings(
          GenServer.server(),
          contribution_source(),
          [prepared_binding()],
          ExtensionShortcuts.scopes()
        ) :: :ok
  defp install_extension_bindings(server, source, prepared, focused) do
    Enum.each(prepared, fn {mode, keys, command, description, opts, identity, group} ->
      put_native_leader_group(server, identity, group)

      :ok =
        do_bind_with_opts(server, mode, keys, command, description, opts)
        |> track_mutation(server, {:bind, source, identity})
    end)

    rows =
      for {scope, shortcuts} <- focused,
          do: {{@focused_shortcuts_key, {source, scope}}, shortcuts}

    :ets.insert(table_name(server), rows)

    :ok
  end

  @spec prepare_extension_bindings(GenServer.server(), contribution_source(), [
          Minga.Extension.keybind_spec()
        ]) ::
          {:ok, [prepared_binding()]} | {:error, ExtensionShortcuts.error()}
  defp prepare_extension_bindings(server, source, regular) do
    Enum.reduce_while(regular, {:ok, []}, fn {mode, key, command, description, opts},
                                             {:ok, acc} ->
      with {:ok, keys} <- KeyParser.parse(key),
           {:ok, identity} <- binding_identity_from_keys(mode, keys, opts),
           {:ok, group} <- parse_native_leader_group(identity, opts),
           :ok <- validate_binding_source(server, source, identity, mode, key, keys, opts) do
        {:cont, {:ok, [{mode, keys, command, description, opts, identity, group} | acc]}}
      else
        :keep_config -> {:cont, {:ok, acc}}
        {:error, reason} -> {:halt, {:error, {:keybind_registration_failed, key, reason}}}
      end
    end)
    |> case do
      {:ok, prepared} -> {:ok, Enum.reverse(prepared)}
      error -> error
    end
  end

  @doc "Removes every keybinding contributed by a source."
  @spec unregister_source(contribution_source()) :: :ok
  @spec unregister_source(GenServer.server(), contribution_source()) :: :ok
  def unregister_source(source), do: unregister_source(__MODULE__, source)

  def unregister_source(server, source) do
    routing_mutation(server, fn -> remove_source_bindings(server, source) end)
  end

  @spec remove_source_bindings(GenServer.server(), contribution_source()) :: :ok
  defp remove_source_bindings(server, source) do
    :ets.match_delete(table_name(server), {{@focused_shortcuts_key, {source, :_}}, :_})
    bindings = ets_get(server, @source_bindings_key, [])

    Enum.each(bindings, fn
      {^source, binding_identity} -> do_unbind_identity(server, binding_identity)
      _entry -> :ok
    end)

    ets_update(server, @source_bindings_key, [], fn entries ->
      Enum.reject(entries, fn {entry_source, _binding_identity} -> entry_source == source end)
    end)

    :ok
  end

  @doc """
  Resets all bindings to defaults (removes user overrides).
  """
  @spec reset() :: :ok
  @spec reset(GenServer.server()) :: :ok
  def reset, do: reset(__MODULE__)

  def reset(server) do
    routing_mutation(server, fn ->
      seed_defaults(table_name(server))
      :ok
    end)
  end

  @spec routing_mutation(GenServer.server(), (-> result)) :: result when result: term()
  defp routing_mutation(server, fun) do
    table = table_name(server)
    :ets.update_counter(table, @routing_revision_key, [{3, 1}, {4, 1}])

    try do
      fun.()
    after
      :ets.update_counter(table, @routing_revision_key, [{3, 1}, {4, -1}])
    end
  end

  # ── Private: ETS helpers ────────────────────────────────────────────────────

  @default_table :"#{__MODULE__}_ets"

  @spec table_name(GenServer.server()) :: :ets.table()
  defp table_name(__MODULE__), do: @default_table
  defp table_name(server), do: Minga.EtsTableRegistry.table_name(__MODULE__, server)

  @spec ets_get(GenServer.server(), atom() | {atom(), term()}, term()) :: term()
  defp ets_get(server, key, default) do
    table = table_name(server)

    case :ets.lookup(table, key) do
      [{^key, value}] -> value
      [] -> default
    end
  end

  # The defaults are built only when the table has no trie yet. The render path reads the trie every frame, and
  # building the default trie as a fallback argument on every read would rebuild every leader binding each time.
  @spec stored_leader_trie(GenServer.server()) :: Bindings.node_t()
  defp stored_leader_trie(server) do
    case :ets.lookup(table_name(server), @leader_trie_key) do
      [{@leader_trie_key, trie}] -> trie
      [] -> Defaults.leader_trie()
    end
  end

  @spec update_leader_trie(GenServer.server(), (Bindings.node_t() -> Bindings.node_t())) :: :ok
  defp update_leader_trie(server, fun) do
    table = table_name(server)
    trie = fun.(stored_leader_trie(server))
    put_leader_trie(table, trie)

    case ets_get(server, @native_gui_leader_groups_key, %{}) do
      groups when map_size(groups) == 0 ->
        :ets.delete(table, @native_gui_leader_trie_key)

      groups ->
        :ets.insert(table, {@native_gui_leader_trie_key, NativeLeaderGroup.project(trie, groups)})
    end

    :ok
  end

  # The trie and its index change together: a row per bound sequence, and rows per command.
  # A command's rows hold its shortest sequence and the one empty states teach.
  # New rows go in before stale rows come out, so a reader mid-update sees the old or the new binding, never none.
  @spec put_leader_trie(:ets.table(), Bindings.node_t()) :: :ok
  defp put_leader_trie(table, trie) do
    commands = Bindings.commands(trie)

    # The first sequence of each command is its shortest: `Bindings.commands/1` sorts by length.
    shortest =
      Enum.reduce(commands, %{}, fn {keys, command}, acc -> Map.put_new(acc, command, keys) end)

    # A command bound twice is taught by its first sequence spelled in letters (`s p` over the alias `/`).
    taught =
      Enum.reduce(commands, shortest, fn {keys, command}, acc ->
        if mnemonic?(keys) and not mnemonic?(Map.fetch!(acc, command)),
          do: Map.put(acc, command, keys),
          else: acc
      end)

    rows =
      Enum.map(commands, fn {keys, command} -> {{:leader_command_at, keys}, command} end) ++
        Enum.map(shortest, fn {command, keys} -> {{:leader_keys_for, command}, keys} end) ++
        Enum.map(taught, fn {command, keys} -> {{:leader_key_taught, command}, keys} end)

    current = MapSet.new(rows, &elem(&1, 0))

    stale =
      for {key, _value} <-
            :ets.match_object(table, {{:leader_command_at, :_}, :_}) ++
              :ets.match_object(table, {{:leader_keys_for, :_}, :_}) ++
              :ets.match_object(table, {{:leader_key_taught, :_}, :_}),
          not MapSet.member?(current, key),
          do: key

    :ets.insert(table, [{@leader_trie_key, trie} | rows])
    Enum.each(stale, &:ets.delete(table, &1))
  end

  @spec ets_update(GenServer.server(), atom(), term(), (term() -> term())) :: :ok
  defp ets_update(server, key, default, fun) do
    table = table_name(server)
    current = ets_get(server, key, default)
    :ets.insert(table, {key, fun.(current)})
    :ok
  end

  @spec seed_defaults(:ets.table()) :: true
  defp seed_defaults(table) do
    put_leader_trie(table, Defaults.leader_trie())
    :ets.delete(table, @native_gui_leader_trie_key)
    :ets.match_delete(table, {{@focused_shortcuts_key, :_}, :_})

    :ets.insert(table, [
      {@native_gui_leader_groups_key, %{}},
      {@normal_overrides_key, %{}},
      {@scope_overrides_key, %{}},
      {@normal_prefix_trie_key, NormalPrefixes.trie()},
      {@filetype_tries_key, build_default_filetype_tries()},
      {@filetype_mode_tries_key, %{}},
      {@mode_tries_key, %{}},
      {@source_bindings_key, []}
    ])
  end

  @spec build_default_filetype_tries() :: filetype_tries()
  defp build_default_filetype_tries do
    bindings = Defaults.filetype_bindings()
    group_prefixes = Defaults.filetype_group_prefixes()

    bindings
    |> Enum.group_by(fn {ft, _keys, _cmd, _desc} -> ft end)
    |> Enum.into(%{}, fn {ft, ft_bindings} ->
      trie =
        Enum.reduce(ft_bindings, Bindings.new(), fn {_ft, keys, cmd, desc}, acc ->
          Bindings.bind(acc, keys, cmd, desc)
        end)

      trie =
        Enum.reduce(group_prefixes, trie, fn {keys, desc}, acc ->
          Bindings.bind_prefix(acc, keys, desc)
        end)

      {ft, trie}
    end)
  end

  @spec bind_and_track(
          GenServer.server(),
          binding_mode(),
          String.t(),
          atom(),
          String.t(),
          keyword(),
          contribution_source()
        ) :: :ok | {:error, String.t()}
  defp bind_and_track(server, mode, key_str, command, description, opts, source) do
    with {:ok, keys} <- KeyParser.parse(key_str),
         {:ok, identity} <- binding_identity_from_keys(mode, keys, opts),
         {:ok, gui_group} <- parse_native_leader_group(identity, opts),
         :ok <- validate_binding_source(server, source, identity, mode, key_str, keys, opts) do
      routing_mutation(server, fn ->
        put_native_leader_group(server, identity, gui_group)

        do_bind_with_opts(server, mode, keys, command, description, opts)
        |> track_mutation(server, {:bind, source, identity})
      end)
    else
      :keep_config -> :ok
      {:error, _reason} = error -> error
    end
  end

  @spec parse_native_leader_group(binding_identity(), keyword()) ::
          {:ok, NativeLeaderGroup.t() | nil} | {:error, String.t()}
  defp parse_native_leader_group(identity, opts) do
    case Keyword.fetch(opts, :native_gui_group) do
      :error ->
        {:ok, nil}

      {:ok, group} when elem(identity, 0) == :normal_leader ->
        NativeLeaderGroup.parse(group)

      {:ok, _group} ->
        {:error, "native_gui_group requires a global Normal-mode leader key"}
    end
  end

  @spec put_native_leader_group(
          GenServer.server(),
          binding_identity(),
          NativeLeaderGroup.t() | nil
        ) ::
          :ok
  defp put_native_leader_group(server, {:normal_leader, keys}, nil),
    do: ets_update(server, @native_gui_leader_groups_key, %{}, &Map.delete(&1, keys))

  defp put_native_leader_group(server, {:normal_leader, keys}, group),
    do: ets_update(server, @native_gui_leader_groups_key, %{}, &Map.put(&1, keys, group))

  defp put_native_leader_group(_server, _identity, nil), do: :ok

  @spec unbind_native_leader_child(GenServer.server(), binding_identity()) :: :ok
  defp unbind_native_leader_child(server, {:normal_leader, keys}) do
    {parent, [child]} = Enum.split(keys, -1)
    groups = ets_get(server, @native_gui_leader_groups_key, %{})

    case Map.fetch(groups, parent) do
      {:ok, {label, children}} ->
        group = {label, Map.delete(children, child)}
        put_native_leader_group(server, {:normal_leader, parent}, group)

      :error ->
        :ok
    end
  end

  defp unbind_native_leader_child(_server, _identity), do: :ok

  @spec validate_binding_source(
          GenServer.server(),
          contribution_source(),
          binding_identity(),
          binding_mode(),
          String.t(),
          [Bindings.key()],
          keyword()
        ) :: :ok | :keep_config | {:error, String.t()}
  defp validate_binding_source(server, source, identity, mode, key_str, keys, opts) do
    default? = Keyword.get(opts, :default, false) == true

    case source_binding_source(server, identity) do
      ^source ->
        :ok

      :config when default? and is_tuple(source) ->
        :keep_config

      nil ->
        validate_untracked_binding_source(server, source, mode, key_str, keys, opts)

      existing_source ->
        {:error,
         "key binding #{inspect(key_str)} for #{inspect(mode)} is already registered by #{inspect(existing_source)}"}
    end
  end

  @spec validate_untracked_binding_source(
          GenServer.server(),
          contribution_source(),
          binding_mode(),
          String.t(),
          [Bindings.key()],
          keyword()
        ) :: :ok | {:error, String.t()}
  defp validate_untracked_binding_source(_server, :config, _mode, _key_str, _keys, _opts), do: :ok

  defp validate_untracked_binding_source(server, source, mode, key_str, keys, opts) do
    if binding_resolves_keys?(server, mode, keys, opts) do
      {:error,
       "key binding #{inspect(key_str)} for #{inspect(mode)} already exists and cannot be replaced by #{inspect(source)}"}
    else
      :ok
    end
  end

  @spec do_bind_with_opts(
          GenServer.server(),
          binding_mode(),
          [Bindings.key()],
          atom(),
          String.t(),
          keyword()
        ) :: :ok | {:error, String.t()}
  defp do_bind_with_opts(server, mode, keys, command, description, opts) do
    filetype = Keyword.get(opts, :filetype)

    # A false filetype is tracked as scoped but written globally.
    if filetype && is_atom(mode) do
      bind_filetype(server, mode, filetype, keys, command, description)
    else
      do_bind(server, mode, keys, command, description)
    end
  end

  @spec remember_source_binding(
          GenServer.server(),
          contribution_source(),
          binding_identity()
        ) :: :ok
  defp remember_source_binding(server, source, identity) do
    entry = {source, identity}

    ets_update(server, @source_bindings_key, [], fn entries ->
      [
        entry
        | Enum.reject(entries, fn {_entry_source, entry_identity} ->
            entry_identity == identity
          end)
      ]
    end)
  end

  @spec source_binding_source(GenServer.server(), binding_identity()) ::
          contribution_source() | nil
  defp source_binding_source(server, identity) do
    server
    |> ets_get(@source_bindings_key, [])
    |> Enum.find_value(fn
      {source, ^identity} -> source
      _entry -> nil
    end)
  end

  @spec binding_identity_from_keys(binding_mode(), [Bindings.key()], keyword()) ::
          {:ok, binding_identity()} | {:error, String.t()}
  defp binding_identity_from_keys(:normal, [{32, 0} | rest] = keys, opts) when rest != [] do
    case Keyword.get(opts, :filetype) do
      nil -> {:ok, {:normal_leader, rest}}
      filetype -> {:ok, {:filetype_normal, filetype, strip_spc_m_prefix(keys)}}
    end
  end

  defp binding_identity_from_keys(:normal, [single_key] = keys, opts) do
    case Keyword.get(opts, :filetype) do
      nil ->
        {:ok, {:normal_single, single_key}}

      filetype when filetype != false and is_direct_normal_key(single_key) ->
        {:ok, {:filetype_mode, filetype, :normal, keys}}

      filetype ->
        {:ok, {:filetype_normal, filetype, keys}}
    end
  end

  defp binding_identity_from_keys(:normal, keys, opts) do
    case Keyword.get(opts, :filetype) do
      nil -> {:error, "unsupported key sequence for normal mode"}
      filetype -> {:ok, {:filetype_normal, filetype, keys}}
    end
  end

  defp binding_identity_from_keys(mode, keys, opts) when mode in [:insert, :visual] do
    case Keyword.get(opts, :filetype) do
      nil -> {:ok, {:mode, mode, keys}}
      filetype -> {:ok, {:filetype_mode, filetype, mode, keys}}
    end
  end

  defp binding_identity_from_keys(mode, keys, opts) when mode in [:operator_pending, :command] do
    case Keyword.get(opts, :filetype) do
      nil -> {:ok, {:mode, mode, keys}}
      _filetype -> {:error, "filetype-scoped bindings not supported for #{mode} mode"}
    end
  end

  defp binding_identity_from_keys({scope, vim_state}, _keys, _opts)
       when ExtensionShortcuts.focused_scope?(scope) and vim_state != :normal,
       do: {:error, "focused extension bindings require Normal mode"}

  defp binding_identity_from_keys({scope, :normal}, keys, _opts)
       when ExtensionShortcuts.focused_scope?(scope) do
    with :ok <- ExtensionShortcuts.validate_sequence(keys),
         do: {:ok, {:scope, scope, :normal, keys}}
  end

  defp binding_identity_from_keys({scope, vim_state}, keys, _opts)
       when bindable_scope(scope) and is_atom(vim_state) do
    {:ok, {:scope, scope, vim_state, keys}}
  end

  defp binding_identity_from_keys(mode, _keys, _opts) do
    {:error, "keybinding for mode #{inspect(mode)} not yet supported"}
  end

  @spec unbind_binding(GenServer.server(), binding_mode(), String.t(), keyword()) ::
          :ok | {:error, String.t()}
  defp unbind_binding(server, mode, key_str, opts) do
    with {:ok, keys} <- KeyParser.parse(key_str),
         {:ok, identity} <- binding_identity_from_keys(mode, keys, opts) do
      routing_mutation(server, fn -> unbind_prepared_binding(server, identity) end)
    end
  end

  @spec unbind_prepared_binding(GenServer.server(), binding_identity()) ::
          :ok | {:error, String.t()}
  defp unbind_prepared_binding(server, {:scope, scope, vim_state, keys} = identity)
       when ExtensionShortcuts.focused_scope?(scope) do
    update_scope_trie(server, scope, vim_state, fn trie ->
      Bindings.bind(Bindings.unbind(trie, keys), keys, {:focused_unbound}, "")
    end)

    remember_source_binding(server, :config, identity)
  end

  defp unbind_prepared_binding(server, identity) do
    unbind_native_leader_child(server, identity)
    do_unbind_identity(server, identity) |> track_mutation(server, {:unbind, identity})
  end

  @spec track_mutation(
          :ok | {:error, String.t()},
          GenServer.server(),
          {:bind, contribution_source(), binding_identity()} | {:unbind, binding_identity()}
        ) :: :ok | {:error, String.t()}
  defp track_mutation(:ok, server, {:bind, source, identity}),
    do: remember_source_binding(server, source, identity)

  defp track_mutation(:ok, server, {:unbind, identity}),
    do: forget_source_binding(server, identity)

  defp track_mutation({:error, _} = error, _server, _mutation), do: error

  @spec do_unbind_identity(GenServer.server(), binding_identity()) :: :ok | {:error, String.t()}
  defp do_unbind_identity(server, {:normal_leader, keys} = identity) do
    put_native_leader_group(server, identity, nil)
    do_unbind(server, :normal, [{32, 0} | keys])
  end

  defp do_unbind_identity(server, {:normal_single, single_key}) do
    do_unbind(server, :normal, [single_key])
  end

  defp do_unbind_identity(server, {:filetype_normal, filetype, keys}) do
    ets_update(server, @filetype_tries_key, %{}, fn tries ->
      trie = Map.get(tries, filetype, Bindings.new())
      updated = Bindings.unbind(trie, keys)
      Map.put(tries, filetype, updated)
    end)
  end

  defp do_unbind_identity(server, {:filetype_mode, filetype, mode, keys}) do
    ets_update(server, @filetype_mode_tries_key, %{}, fn tries ->
      trie = Map.get(tries, {filetype, mode}, Bindings.new())
      updated = Bindings.unbind(trie, keys)
      Map.put(tries, {filetype, mode}, updated)
    end)
  end

  defp do_unbind_identity(server, {:mode, mode, keys})
       when mode in [:insert, :visual, :operator_pending, :command] do
    do_unbind(server, mode, keys)
  end

  defp do_unbind_identity(server, {:scope, scope, vim_state, keys}) do
    do_unbind(server, {scope, vim_state}, keys)
  end

  defp do_unbind_identity(_server, _identity) do
    {:error, "unsupported binding identity"}
  end

  @spec binding_resolves_keys?(
          GenServer.server(),
          binding_mode(),
          [Bindings.key()],
          keyword()
        ) ::
          boolean()
  defp binding_resolves_keys?(server, :normal, [{32, 0} | rest] = keys, opts) when rest != [] do
    case Keyword.get(opts, :filetype) do
      nil ->
        case Bindings.lookup_sequence(leader_trie(server), rest) do
          {:prefix, %Bindings.Node{description: nil}} ->
            not Keyword.has_key?(opts, :native_gui_group)

          :not_found ->
            false

          _ ->
            true
        end

      filetype ->
        sequence_bound?(filetype_trie(server, filetype), strip_spc_m_prefix(keys))
    end
  end

  defp binding_resolves_keys?(server, :normal, [single_key] = keys, opts) do
    case Keyword.get(opts, :filetype) do
      nil ->
        Map.has_key?(normal_bindings(server), single_key)

      filetype when filetype != false and is_direct_normal_key(single_key) ->
        sequence_bound?(filetype_mode_trie(server, filetype, :normal), keys)

      filetype ->
        sequence_bound?(filetype_trie(server, filetype), keys)
    end
  end

  defp binding_resolves_keys?(server, mode, keys, opts) when mode in [:insert, :visual] do
    case Keyword.get(opts, :filetype) do
      nil -> sequence_bound?(mode_trie(server, mode), keys)
      filetype -> sequence_bound?(filetype_mode_trie(server, filetype, mode), keys)
    end
  end

  defp binding_resolves_keys?(server, mode, keys, _opts)
       when mode in [:operator_pending, :command] do
    sequence_bound?(mode_trie(server, mode), keys)
  end

  defp binding_resolves_keys?(server, {scope, vim_state}, keys, _opts)
       when bindable_scope(scope) and is_atom(vim_state) do
    sequence_bound?(scope_trie(server, scope, vim_state), keys)
  end

  # Bare multi-key normal bindings skip the untracked filetype probe.
  defp binding_resolves_keys?(_server, _mode, _keys, _opts), do: false

  @spec sequence_bound?(Bindings.node_t(), [Bindings.key()]) :: boolean()
  defp sequence_bound?(trie, keys) do
    case Bindings.lookup_sequence(trie, keys) do
      :not_found -> false
      _result -> true
    end
  end

  @spec forget_source_binding(GenServer.server(), binding_identity()) :: :ok
  defp forget_source_binding(server, identity) do
    ets_update(server, @source_bindings_key, [], fn entries ->
      Enum.reject(entries, fn {_source, entry_identity} -> entry_identity == identity end)
    end)
  end

  # ── Private: bind dispatch ──────────────────────────────────────────────────

  @spec do_bind(
          GenServer.server(),
          binding_mode(),
          [Bindings.key()],
          atom(),
          String.t()
        ) ::
          :ok | {:error, String.t()}

  # Normal mode: leader sequences (SPC + more keys)
  defp do_bind(server, :normal, [{32, 0} | rest], command, description) when rest != [] do
    update_leader_trie(server, &bind_configured(&1, rest, command, description))
  end

  # Normal mode: single-key binding
  defp do_bind(server, :normal, [single_key], command, description) do
    ets_update(server, @normal_overrides_key, %{}, fn overrides ->
      Map.put(overrides, single_key, {command, description})
    end)
  end

  # Normal mode: unsupported multi-key (not SPC-prefixed)
  defp do_bind(_server, :normal, keys, _command, _description) do
    Minga.Log.warning(:config, "Unsupported key sequence for normal mode: #{inspect(keys)}")
    {:error, "unsupported key sequence for normal mode"}
  end

  # Insert, visual, operator_pending, command modes: store in per-mode tries
  defp do_bind(server, mode, keys, command, description)
       when mode in [:insert, :visual, :operator_pending, :command] do
    ets_update(server, @mode_tries_key, %{}, fn tries ->
      trie = Map.get(tries, mode, Bindings.new())
      updated = bind_configured(trie, keys, command, description)
      Map.put(tries, mode, updated)
    end)
  end

  # Scope-specific bindings: {scope, vim_state} tuple
  defp do_bind(server, {scope, vim_state}, keys, command, description)
       when bindable_scope(scope) and is_atom(vim_state) do
    update_scope_trie(server, scope, vim_state, &bind_configured(&1, keys, command, description))
  end

  defp do_bind(_server, mode, _keys, _command, _description) do
    Minga.Log.warning(:config, "Keybinding for mode #{inspect(mode)} not yet supported")
    {:error, "keybinding for mode #{inspect(mode)} not yet supported"}
  end

  @spec update_scope_trie(
          GenServer.server(),
          Scope.scope_name() | ExtensionShortcuts.scope(),
          atom(),
          (Bindings.node_t() -> Bindings.node_t())
        ) :: :ok
  defp update_scope_trie(server, scope, vim_state, update) do
    overrides = scope_overrides(server)
    scope_tries = Map.get(overrides, scope, %{})
    updated = scope_tries |> Map.get(vim_state, Bindings.new()) |> update.()

    rows = [
      {@scope_overrides_key, Map.put(overrides, scope, Map.put(scope_tries, vim_state, updated))}
    ]

    rows =
      if scope == :editor and vim_state == :normal do
        [{@normal_prefix_trie_key, NormalPrefixes.with_overrides(updated)} | rows]
      else
        rows
      end

    :ets.insert(table_name(server), rows)
    :ok
  end

  @spec bind_configured(Bindings.node_t(), [Bindings.key(), ...], atom(), String.t()) ::
          Bindings.node_t()
  defp bind_configured(trie, keys, command, description) do
    case Bindings.overlap_warning(trie, keys, command) do
      nil -> :ok
      warning -> Minga.Log.warning(:config, warning)
    end

    Bindings.bind(trie, keys, command, description)
  end

  # ── Private: filetype bind ─────────────────────────────────────────────────

  @spec bind_filetype(GenServer.server(), atom(), atom(), [Bindings.key()], atom(), String.t()) ::
          :ok
  defp bind_filetype(server, :normal, filetype, [key] = keys, command, description)
       when is_direct_normal_key(key) do
    bind_filetype_mode(server, :normal, filetype, keys, command, description)
  end

  defp bind_filetype(server, :normal, filetype, keys, command, description) do
    sub_keys = strip_spc_m_prefix(keys)

    ets_update(server, @filetype_tries_key, %{}, fn tries ->
      trie = Map.get(tries, filetype, Bindings.new())
      updated = bind_configured(trie, sub_keys, command, description)
      Map.put(tries, filetype, updated)
    end)
  end

  defp bind_filetype(server, mode, filetype, keys, command, description)
       when mode in [:insert, :visual] do
    bind_filetype_mode(server, mode, filetype, keys, command, description)
  end

  @spec bind_filetype_mode(
          GenServer.server(),
          atom(),
          atom(),
          [Bindings.key()],
          atom(),
          String.t()
        ) ::
          :ok
  defp bind_filetype_mode(server, mode, filetype, keys, command, description) do
    ets_update(server, @filetype_mode_tries_key, %{}, fn tries ->
      trie = Map.get(tries, {filetype, mode}, Bindings.new())
      updated = bind_configured(trie, keys, command, description)
      Map.put(tries, {filetype, mode}, updated)
    end)
  end

  # Strip "SPC m" prefix from key sequences so filetype tries store only
  # the sub-keys. If the sequence doesn't start with SPC m, store as-is.
  @spec strip_spc_m_prefix([Bindings.key()]) :: [Bindings.key()]
  defp strip_spc_m_prefix([{32, 0}, {?m, 0} | rest]) when rest != [], do: rest
  defp strip_spc_m_prefix(keys), do: keys

  # ── Private: unbind dispatch ────────────────────────────────────────────────

  @spec do_unbind(GenServer.server(), atom() | {atom(), atom()}, [Bindings.key()]) ::
          :ok | {:error, String.t()}

  # Normal mode: leader sequences (SPC + more keys)
  defp do_unbind(server, :normal, [{32, 0} | rest]) when rest != [] do
    update_leader_trie(server, &Bindings.unbind(&1, rest))
  end

  # Normal mode: single-key binding
  defp do_unbind(server, :normal, [single_key]) do
    ets_update(server, @normal_overrides_key, %{}, fn overrides ->
      Map.delete(overrides, single_key)
    end)
  end

  # Normal mode: unsupported multi-key
  defp do_unbind(_server, :normal, _keys) do
    {:error, "unsupported key sequence for normal mode unbind"}
  end

  # Insert, visual, operator_pending, command modes
  defp do_unbind(server, mode, keys)
       when mode in [:insert, :visual, :operator_pending, :command] do
    ets_update(server, @mode_tries_key, %{}, fn tries ->
      trie = Map.get(tries, mode, Bindings.new())
      updated = Bindings.unbind(trie, keys)
      Map.put(tries, mode, updated)
    end)
  end

  defp do_unbind(server, {scope, vim_state}, keys)
       when bindable_scope(scope) and is_atom(vim_state) do
    update_scope_trie(server, scope, vim_state, &Bindings.unbind(&1, keys))
  end

  defp do_unbind(_server, mode, _keys) do
    {:error, "unbind not supported for mode #{inspect(mode)}"}
  end
end
