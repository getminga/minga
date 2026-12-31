defmodule Minga.Command.Registry do
  @moduledoc """
  ETS-backed registry for named editor commands.

  Commands and their contribution sources share one ETS row keyed by command name. Lookups read the table directly; the registry process serializes writes and source removal.

  ## Sources

  A command can be owned by `:builtin`, `:config`, or `{:extension, name}`. Registering the same command name from the same source replaces that source's previous value. Registering a duplicate name from a different source is rejected deterministically.

  Built-in command providers are seeded through the same source-owned registration path used by config and extensions.
  """

  use GenServer

  alias Minga.Command

  @ready_key {:command_registry, :ready}

  @typedoc "Registry server name or pid. Used as the ETS table name."
  @type server :: GenServer.server()

  @typedoc "Source that contributed registry entries."
  @type contribution_source :: :builtin | :config | {:extension, atom()}

  @typedoc "The editor workspace a registration may be described in. This is independent of cleanup ownership."
  @type visibility :: :builtin | :user | {:project, String.t()} | :unknown

  @typedoc "The reader and its authorized workspace."
  @type subject :: {:native | :agent, project_root :: String.t() | nil}

  @type detail :: %{
          id: String.t(),
          name: atom(),
          description: String.t(),
          origin: String.t(),
          registration: registration_id(),
          scope: atom() | nil,
          requires_buffer: boolean()
        }

  @type external_detail :: %{
          id: String.t(),
          name: atom(),
          description: String.t(),
          source: contribution_source(),
          origin: String.t(),
          registration: registration_id(),
          visibility: visibility(),
          scope: atom() | nil,
          requires_buffer: boolean(),
          input_schema: Command.input_schema()
        }

  @typedoc "Identifies one insertion, even when the same command is registered again."
  @type registration_id :: reference()
  @typep registration_row ::
           {atom(), contribution_source(), Command.t(), registration_id(), visibility(),
            boolean()}

  @typedoc "The exact command registrations an already published config panel may still use."
  @opaque panel_commands :: :none | {pid(), reference()}

  @typep state :: {atom(), {pid(), reference(), [registration_row()]} | nil}

  @typedoc "Command registration failure reason."
  @type register_error ::
          {:duplicate_name, atom(), existing_source :: contribution_source(),
           attempted_source :: contribution_source()}
          | {:duplicate_names, [atom()]}

  @command_modules [
    MingaEditor.Commands.Movement,
    MingaEditor.Commands.Editing,
    MingaEditor.Commands.Operators,
    MingaEditor.Commands.Visual,
    MingaEditor.Commands.Search,
    MingaEditor.Commands.Marks,
    MingaEditor.Commands.BufferManagement,
    MingaEditor.Commands.Folding,
    MingaEditor.Commands.Diagnostics,
    MingaEditor.Commands.EditTimeline,
    MingaEditor.Commands.Autobiography,
    MingaEditor.Commands.Lsp,
    MingaEditor.Commands.Project,
    MingaEditor.Commands.Agent,
    MingaEditor.Commands.InlineAsk,
    MingaEditor.Commands.InlineEdit,
    MingaEditor.Commands.RemoteFiles,
    MingaEditor.Commands.RemoteHosts,
    MingaEditor.Commands.RemoteMessages,
    MingaEditor.Commands.RemoteCredentials,
    MingaEditor.Commands.FileTree,
    MingaEditor.Commands.Testing,
    MingaEditor.Commands.Extensions,
    MingaEditor.Commands.ErrorCard,
    MingaEditor.Commands.Macros,
    MingaEditor.Commands.Formatting,
    MingaEditor.Commands.Health,
    MingaEditor.Commands.Help,
    MingaEditor.Commands.Launchpad,
    MingaEditor.Commands.Onboarding,
    MingaEditor.Commands.Tutor,
    MingaEditor.Commands.Tasks,
    MingaEditor.Commands.UI,
    MingaEditor.Commands.Tool,
    MingaEditor.Commands.MCP
  ]

  # ── Client API ──────────────────────────────────────────────────────────────

  @doc "Starts the command registry as a named GenServer that owns the ETS table."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    {name, _opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, name, name: name)
  end

  @doc "Registers a config-owned command with the given name, description, and execute function."
  @spec register(server(), atom(), String.t(), function()) :: :ok | {:error, register_error()}
  def register(server, name, description, execute),
    do: register(server, :config, name, description, execute)

  @doc "Registers a command with an explicit source."
  @spec register(server(), contribution_source(), atom(), String.t(), function()) ::
          :ok | {:error, register_error()}
  def register(server, source, name, description, execute)
      when is_atom(name) and is_binary(description) and is_function(execute) do
    cmd = %Command{name: name, description: description, execute: execute}
    register_command(server, source, cmd)
  end

  @doc "Registers a config-owned pre-built `%Command{}` struct."
  @spec register_command(server(), Command.t()) :: :ok | {:error, register_error()}
  def register_command(server, %Command{} = cmd), do: register_command(server, :config, cmd)

  @doc "Registers a pre-built `%Command{}` struct with an explicit source."
  @spec register_command(server(), contribution_source(), Command.t()) ::
          :ok | {:error, register_error()}
  def register_command(server, source, %Command{} = cmd) do
    register_commands(server, source, [cmd])
  end

  @doc "Registers a pre-built command with independent Help attribution."
  @spec register_command(server(), contribution_source(), Command.t(), visibility()) ::
          :ok | {:error, register_error()}
  def register_command(server, source, %Command{} = cmd, visibility) do
    GenServer.call(server, {:register_commands, source, [cmd], visibility})
  end

  @doc "Registers every command returned by a provider module for one source."
  @spec register_provider(server(), contribution_source(), module()) ::
          :ok | {:error, register_error()}
  def register_provider(server, source, module) when is_atom(module) do
    register_commands(server, source, module.__commands__())
  end

  @doc "Registers multiple commands for one source as a group."
  @spec register_commands(server(), contribution_source(), [Command.t()]) ::
          :ok | {:error, register_error()}
  def register_commands(server, source, commands) when is_list(commands) do
    GenServer.call(server, {:register_commands, source, commands, :unknown})
  end

  @doc "Removes a command by name regardless of source."
  @spec unregister(server(), atom()) :: :ok
  def unregister(server, name) when is_atom(name) do
    GenServer.call(server, {:unregister, name})
  end

  @doc "Removes every command contributed by a source."
  @spec unregister_source(contribution_source()) :: :ok
  @spec unregister_source(server(), contribution_source()) :: :ok
  def unregister_source(source), do: unregister_source(__MODULE__, source)

  def unregister_source(server, source) do
    GenServer.call(server, {:unregister_source, source})
  end

  @doc "Looks up a command by name."
  @spec lookup(server(), atom()) :: {:ok, Command.t()} | :error
  def lookup(server, name) when is_atom(name) do
    table = ets_table_name(server)

    case :ets.lookup_element(table, name, 3, nil) do
      nil -> :error
      cmd -> {:ok, cmd}
    end
  rescue
    ArgumentError -> :error
  end

  @doc "Looks up the command and the identity of that exact registration in one read."
  @spec lookup_registered(server(), atom()) :: {:ok, Command.t(), registration_id()} | :error
  def lookup_registered(server, name) when is_atom(name) do
    case lookup_owned(server, name) do
      {:ok, _source, command, id} -> {:ok, command, id}
      :error -> :error
    end
  end

  @doc "Reads an exact registration together with its contribution source."
  @spec lookup_owned(server(), atom()) ::
          {:ok, contribution_source(), Command.t(), registration_id()} | :error
  def lookup_owned(server, name) when is_atom(name) do
    case :ets.lookup(ets_table_name(server), name) do
      [{^name, source, command, id, _visibility, _approved}] -> {:ok, source, command, id}
      [] -> :error
    end
  rescue
    ArgumentError -> :error
  end

  @doc "Checks whether the earlier registration for this name is still current."
  @spec current_registration?(server(), atom(), registration_id()) :: boolean()
  def current_registration?(server, name, id),
    do: match?({:ok, _command, ^id}, lookup_registered(server, name))

  @doc "Returns all registered commands as a list."
  @spec all(server()) :: [Command.t()]
  def all(server) do
    server
    |> ets_table_name()
    |> :ets.select([{{:_, :_, :"$1", :_, :_, :_}, [], [:"$1"]}])
  rescue
    ArgumentError -> []
  end

  @doc "Reads the inert Help fields for one command when visible to the subject."
  @spec detail(server(), subject(), String.t()) :: {:ok, detail()} | :error
  def detail(server, subject, name) when is_binary(name) do
    command = String.to_existing_atom(name)

    case :ets.lookup(ets_table_name(server), command) do
      [{^command, source, cmd, registration, visibility, approved}] ->
        if visible?(subject, visibility, approved),
          do: {:ok, project_detail(source, cmd, registration, visibility)},
          else: :error

      [] ->
        :error
    end
  rescue
    ArgumentError -> :error
  end

  @doc "Reads inert Help fields for the subject's visible commands."
  @spec details(server(), subject()) :: [detail()]
  def details(server, subject) do
    table = ets_table_name(server)

    :ets.foldl(
      fn
        {@ready_key, true}, acc ->
          acc

        {_, source, cmd, registration, visibility, approved}, acc ->
          if visible?(subject, visibility, approved) do
            [project_detail(source, cmd, registration, visibility) | acc]
          else
            acc
          end
      end,
      [],
      table
    )
  end

  @doc "Reads externally discoverable authored commands (`:config` and `{:extension, _}`) admitted for `project_root`."
  @spec external_details(server(), String.t() | nil) :: [external_detail()]
  def external_details(server, project_root) do
    table = ets_table_name(server)
    subject = {:agent, project_root}

    :ets.foldl(
      fn
        {@ready_key, true}, acc ->
          acc

        {_name, :builtin, _cmd, _registration, _visibility, _approved}, acc ->
          acc

        {_name, source, cmd, registration, visibility, approved}, acc ->
          if visible?(subject, visibility, approved) do
            [project_external_detail(source, cmd, registration, visibility) | acc]
          else
            acc
          end
      end,
      [],
      table
    )
  rescue
    ArgumentError -> []
  end

  @doc "Looks up one externally discoverable authored command by exact source and command name."
  @spec lookup_external(server(), String.t() | nil, contribution_source(), atom()) ::
          {:ok, external_detail(), Command.t()} | :error
  def lookup_external(server, project_root, source, name)
      when source != :builtin and is_atom(name) do
    case :ets.lookup(ets_table_name(server), name) do
      [{^name, ^source, cmd, registration, visibility, approved}] ->
        if visible?({:agent, project_root}, visibility, approved) do
          {:ok, project_external_detail(source, cmd, registration, visibility), cmd}
        else
          :error
        end

      _other ->
        :error
    end
  rescue
    ArgumentError -> :error
  end

  @doc "Reads the insertion identities of only the selected, visible rows."
  @spec visible_registrations(server(), subject(), :all | {:name, String.t()}) ::
          [{String.t(), registration_id()}]
  def visible_registrations(server, subject, :all) do
    server |> details(subject) |> Enum.map(&{&1.id, &1.registration}) |> Enum.sort()
  end

  def visible_registrations(server, subject, {:name, name}) do
    case detail(server, subject, name) do
      {:ok, row} -> [{row.id, row.registration}]
      :error -> []
    end
  end

  @doc "Checks that the registry is available for direct Help reads."
  @spec available?(server()) :: boolean()
  def available?(server) do
    :ets.member(ets_table_name(server), @ready_key)
  rescue
    ArgumentError -> false
  end

  @spec visible?(subject(), visibility(), boolean()) :: boolean()
  defp visible?({:agent, _root}, :unknown, _approved), do: false
  defp visible?({:agent, _root}, _visibility, false), do: false
  defp visible?({_reader, root}, {:project, project}, _approved), do: root == project
  defp visible?({_reader, _root}, _visibility, _approved), do: true

  @spec project_detail(contribution_source(), Command.t(), registration_id(), visibility()) ::
          detail()
  defp project_detail(source, command, registration, visibility) do
    %{
      id: "command:" <> Atom.to_string(command.name),
      name: command.name,
      description: command.description,
      origin: origin(source, visibility),
      registration: registration,
      scope: command.scope,
      requires_buffer: command.requires_buffer
    }
  end

  @spec project_external_detail(
          contribution_source(),
          Command.t(),
          registration_id(),
          visibility()
        ) :: external_detail()
  defp project_external_detail(source, command, registration, visibility) do
    %{
      id: external_operation_id(source, command.name),
      name: command.name,
      description: command.description,
      source: source,
      origin: origin(source, visibility),
      registration: registration,
      visibility: visibility,
      scope: command.scope,
      requires_buffer: command.requires_buffer,
      input_schema: command.input_schema
    }
  end

  @spec external_operation_id(contribution_source(), atom()) :: String.t()
  defp external_operation_id({:extension, ext_name}, command_name),
    do: "extension:#{ext_name}:#{command_name}"

  defp external_operation_id(:config, command_name),
    do: "config:#{command_name}"

  @spec origin(contribution_source(), visibility()) :: String.t()
  defp origin(:builtin, _visibility), do: "Built-in"
  defp origin({:extension, _name}, :unknown), do: "Extension"
  defp origin({:extension, _name}, _visibility), do: "Admitted extension"
  defp origin(:config, :user), do: "User config"
  defp origin(:config, {:project, _root}), do: "Project config"
  defp origin(:config, _visibility), do: "Local registration"

  @doc "Resets the registry to built-in commands only without interrupting built-in lookups."
  @spec reset() :: :ok
  @spec reset(server()) :: :ok
  def reset, do: reset(__MODULE__)

  def reset(server) do
    GenServer.call(server, :reset)
  end

  @doc "Binds declared config panel actions to their current built-in or config command registrations."
  @spec bind_panel_commands(server(), MapSet.t(atom())) :: %{atom() => registration_id()}
  def bind_panel_commands(server, names) do
    for name <- names,
        {:ok, source, _command, id} <- [lookup_owned(server, name)],
        source in [:builtin, :config],
        into: %{},
        do: {name, id}
  end

  @doc "Captures the exact command registrations that an accepted config panel batch can use."
  @spec snapshot_panel_commands(server(), %{atom() => registration_id()}) :: panel_commands()
  def snapshot_panel_commands(server, bindings) do
    if map_size(bindings) == 0,
      do: :none,
      else: GenServer.call(server, {:snapshot_panel_commands, bindings})
  end

  @doc "Settles the captured registrations after a config reload. Rejection restores them."
  @spec finish_panel_commands(panel_commands(), {:restore, String.t() | nil} | :discard) :: :ok
  def finish_panel_commands(:none, _result), do: :ok

  def finish_panel_commands({owner, token}, result) do
    GenServer.call(owner, {:finish_panel_commands, token, result})
  catch
    :exit, {reason, {GenServer, :call, _}}
    when reason in [:noproc, :normal, :shutdown, :killed] ->
      :ok
  end

  # ── GenServer callbacks ──────────────────────────────────────────────────

  @impl true
  @spec init(atom()) :: {:ok, state(), {:continue, :populate}}
  def init(name) do
    table = ets_table_name(name)
    :ets.new(table, [:named_table, :set, :protected, read_concurrency: true])
    {:ok, {table, nil}, {:continue, :populate}}
  end

  @impl true
  def handle_continue(:populate, {table, _snapshot} = state) do
    :ets.insert(table, [{@ready_key, true} | builtin_rows()])
    {:noreply, state}
  end

  @impl true
  def handle_call(
        {:register_commands, source, commands, visibility},
        _from,
        {table, _snapshot} = state
      ) do
    reply = insert_commands(table, source, commands, visibility)
    {:reply, reply, state}
  end

  @impl true
  def handle_call({:unregister, name}, _from, {table, _snapshot} = state) do
    :ets.delete(table, name)
    {:reply, :ok, state}
  end

  def handle_call({:unregister_source, source}, _from, {table, _snapshot} = state) do
    :ets.select_delete(table, [
      {{:_, :"$1", :_, :_, :_, :_}, [{:"=:=", :"$1", {:const, source}}], [true]}
    ])

    {:reply, :ok, state}
  end

  def handle_call({:snapshot_panel_commands, bindings}, {caller, _tag}, {table, _snapshot}) do
    rows =
      for {name, id} <- bindings,
          {^name, source, _, ^id, _, _} = row <- :ets.lookup(table, name),
          source in [:builtin, :config],
          do: row

    token = make_ref()
    {:reply, {self(), token}, {table, {caller, token, rows}}}
  end

  def handle_call(
        {:finish_panel_commands, token, {:restore, project_root}},
        {caller, _tag},
        {table, {caller, token, rows}}
      ) do
    matching =
      Enum.filter(rows, fn {name, source, _, _, visibility, _} ->
        panel_command_admitted?(visibility, project_root) and
          restorable_panel_slot?(table, name, source, visibility)
      end)

    :ets.insert(table, matching)
    {:reply, :ok, {table, nil}}
  end

  def handle_call(
        {:finish_panel_commands, token, :discard},
        {caller, _tag},
        {table, {caller, token, _rows}}
      ),
      do: {:reply, :ok, {table, nil}}

  def handle_call({:finish_panel_commands, _token, _result}, _from, state),
    do: {:reply, :ok, state}

  def handle_call(:reset, _from, {table, _snapshot} = state) do
    rows = builtin_rows()

    builtin_names =
      Map.new(rows, fn {name, :builtin, _command, _id, :builtin, true} -> {name, true} end)

    # Lookups read ETS directly, so install the defaults before removing other commands.
    :ets.insert(table, rows)

    :ets.select_delete(table, [
      {{:"$1", :_, :_, :_, :_, :_}, [{:not, {:is_map_key, :"$1", {:const, builtin_names}}}],
       [true]}
    ])

    {:reply, :ok, state}
  end

  # ── Private helpers ──────────────────────────────────────────────────────

  @spec panel_command_admitted?(visibility(), String.t() | nil) :: boolean()
  defp panel_command_admitted?({:project, root}, root) when is_binary(root), do: true
  defp panel_command_admitted?(visibility, _root), do: visibility in [:builtin, :user]

  @spec restorable_panel_slot?(atom(), atom(), contribution_source(), visibility()) :: boolean()
  defp restorable_panel_slot?(table, name, source, visibility) do
    case :ets.lookup(table, name) do
      [] -> true
      [{^name, ^source, _, _, ^visibility, _}] -> true
      _ -> false
    end
  end

  @spec ets_table_name(server()) :: atom()
  defp ets_table_name(name) when is_atom(name), do: :"#{name}_ets"

  defp ets_table_name(pid) when is_pid(pid) do
    case Process.info(pid, :registered_name) do
      {:registered_name, name} when is_atom(name) -> :"#{name}_ets"
      _ -> raise ArgumentError, "Registry must be started with a name"
    end
  end

  @spec builtin_rows() :: [registration_row()]
  defp builtin_rows do
    commands = Enum.flat_map(@command_modules, & &1.__commands__())

    case validate_command_names(commands) do
      :ok ->
        Enum.map(commands, fn %Command{name: name} = cmd ->
          {name, :builtin, cmd, make_ref(), :builtin, true}
        end)

      {:error, reason} ->
        raise CompileError, description: "Invalid built-in commands: #{inspect(reason)}"
    end
  end

  @spec insert_commands(atom(), contribution_source(), [Command.t()], visibility()) ::
          :ok | {:error, register_error()}
  defp insert_commands(table, source, commands, visibility) do
    with :ok <- validate_command_names(commands),
         :ok <- validate_no_foreign_duplicates(table, source, commands) do
      rows =
        Enum.map(commands, &registration_row(source, &1, visibility))

      :ets.insert(table, rows)

      :ok
    end
  end

  @spec registration_row(contribution_source(), Command.t(), visibility()) :: registration_row()
  defp registration_row(:builtin, command, _visibility),
    do: {command.name, :builtin, command, make_ref(), :builtin, true}

  defp registration_row(source, command, visibility) do
    approved =
      command.agent_help and
        Minga.CommandHelpMetadata.public_labels?(command.name, command.description)

    {command.name, source, command, make_ref(), visibility, approved}
  end

  @spec validate_command_names([Command.t()]) :: :ok | {:error, register_error()}
  defp validate_command_names(commands) do
    names = Enum.map(commands, & &1.name)
    duplicates = names -- Enum.uniq(names)

    case Enum.uniq(duplicates) do
      [] -> :ok
      duplicate_names -> {:error, {:duplicate_names, duplicate_names}}
    end
  end

  @spec validate_no_foreign_duplicates(atom(), contribution_source(), [Command.t()]) ::
          :ok | {:error, register_error()}
  defp validate_no_foreign_duplicates(table, source, commands) do
    Enum.reduce_while(commands, :ok, fn %Command{name: name}, :ok ->
      case conflicting_source(table, name, source) do
        nil -> {:cont, :ok}
        existing_source -> {:halt, {:error, {:duplicate_name, name, existing_source, source}}}
      end
    end)
  end

  @spec conflicting_source(atom(), atom(), contribution_source()) :: contribution_source() | nil
  defp conflicting_source(table, name, source) do
    case :ets.lookup_element(table, name, 2, nil) do
      ^source -> nil
      existing_source -> existing_source
    end
  end
end
