defmodule MingaEditor.GenerationSupervisor do
  @moduledoc """
  Couples one Editor authority to its effect workers and panel publication.

  The `:one_for_all` generation boundary starts tasks, scheduler, and
  publication before the Editor. If any member fails, the generation tears
  down before a replacement Editor acquires authority.
  """

  use Supervisor

  alias Minga.Config.Loader
  alias Minga.Extension.Publication
  alias MingaEditor.Agent.SemanticUI.Registry, as: SemanticUIRegistry

  @typedoc "Options for the generation-owned process names and Editor child."
  @type start_opt ::
          {:name, GenServer.name() | nil}
          | {:task_supervisor_name, GenServer.name()}
          | {:scheduler_name, GenServer.name()}
          | {:max_admitted, pos_integer()}
          | {:editor, {module(), keyword()}}
          | {:mcp_server, Minga.CLI.mcp_server_mode() | :from_config | keyword() | nil}
          | {:options_server, GenServer.server()}
          | {:minimal, boolean()}
          | {:observer, pid()}
          | {:boot_publication, boolean()}
          | {:publication_loader, GenServer.server()}

  @spec start_link([start_opt()]) :: Supervisor.on_start()
  def start_link(opts) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> Supervisor.start_link(__MODULE__, opts)
      name -> Supervisor.start_link(__MODULE__, opts, name: name)
    end
  end

  @doc "Starts an Editor generation for an enclosing supervisor to own."
  @spec start_editor_generation_link(keyword()) :: Supervisor.on_start()
  def start_editor_generation_link(editor_opts) do
    generation_id = make_ref()
    {mcp_server, editor_opts} = Keyword.pop(editor_opts, :mcp_server)

    start_link(
      name: nil,
      task_supervisor_name: {:global, {__MODULE__, generation_id, :tasks}},
      scheduler_name: {:global, {__MODULE__, generation_id, :scheduler}},
      mcp_server: mcp_server,
      editor: {MingaEditor, editor_opts}
    )
  end

  @impl true
  @spec init(keyword()) :: {:ok, {Supervisor.sup_flags(), [Supervisor.child_spec()]}}
  def init(opts) do
    task_name = Keyword.get(opts, :task_supervisor_name, MingaEditor.EffectTaskSupervisor)
    scheduler_name = Keyword.get(opts, :scheduler_name, MingaEditor.EffectScheduler)
    {editor_module, editor_opts} = Keyword.get(opts, :editor, {MingaEditor, []})

    scheduler_opts =
      [
        name: scheduler_name,
        task_supervisor: task_name,
        max_admitted: Keyword.get(opts, :max_admitted, 64)
      ]
      |> maybe_put_observer(opts)

    publication_loader =
      if Keyword.get(opts, :boot_publication, false),
        do: Keyword.get(opts, :publication_loader, Minga.Config.Loader)

    publication =
      if Keyword.get(opts, :name, __MODULE__) == __MODULE__,
        do: Publication,
        else: {:global, {__MODULE__, make_ref(), :publication}}

    owner_opts =
      editor_opts
      |> Keyword.put(:effect_scheduler, scheduler_name)
      |> Keyword.put(:panel_publication, publication)

    mcp_children = mcp_server_children(opts)

    children =
      [
        Supervisor.child_spec({Task.Supervisor, name: task_name}, id: :effect_task_supervisor),
        Supervisor.child_spec({MingaEditor.EffectScheduler, scheduler_opts},
          id: :effect_scheduler
        ),
        {Publication, name: publication},
        editor_child_spec(editor_module, owner_opts, publication_loader)
      ] ++ mcp_children

    Supervisor.init(children, strategy: :one_for_all)
  end

  @doc "Returns the Editor endpoint owned by a running generation."
  @spec editor_owner(Supervisor.supervisor()) ::
          {:ok, pid()} | {:error, :editor_owner_not_started}
  def editor_owner(generation) do
    case List.keyfind(Supervisor.which_children(generation), :editor_owner, 0) do
      {:editor_owner, editor, :worker, _modules} when is_pid(editor) -> {:ok, editor}
      _missing -> {:error, :editor_owner_not_started}
    end
  end

  @doc """
  Starts, restarts, or stops the generation-owned BEAM MCP server for `mode` without restarting `:editor_owner`.
  """
  @spec reconfigure_mcp_server(Supervisor.supervisor(), Minga.CLI.mcp_server_mode(), keyword()) ::
          :ok | {:error, term()}
  def reconfigure_mcp_server(generation \\ __MODULE__, mode, extra_opts \\ [])
      when mode in [:off, :read_only, :sessions] and is_list(extra_opts) do
    case GenServer.whereis(generation) do
      nil ->
        {:error, :not_running}

      gen_pid when is_pid(gen_pid) ->
        stop_mcp_child(gen_pid)
        start_mcp_child_for_mode(gen_pid, mode, extra_opts)
    end
  end

  @doc """
  Brings the generation's BEAM MCP server to `mode`, leaving a live server already in `mode` alone.

  Unlike `reconfigure_mcp_server/3`, it does not restart a server that already serves `mode`, so its socket, identity and bearer token survive, and connected tools stay connected. A server revoked with `:mcp-stop` is not live, so it is started again.
  """
  @spec ensure_mcp_server(Supervisor.supervisor(), Minga.CLI.mcp_server_mode(), keyword()) ::
          :ok | {:error, term()}
  def ensure_mcp_server(generation \\ __MODULE__, mode, extra_opts \\ [])
      when mode in [:off, :read_only, :sessions] and is_list(extra_opts) do
    if live_mcp_mode(generation) == mode,
      do: :ok,
      else: reconfigure_mcp_server(generation, mode, extra_opts)
  end

  @doc "Returns the mode of the generation's MCP server while it starts or serves, or `nil` when there is none."
  @spec live_mcp_mode(Supervisor.supervisor()) :: MingaEditor.MCP.Identity.mode() | nil
  def live_mcp_mode(generation \\ __MODULE__) do
    with gen_pid when is_pid(gen_pid) <- GenServer.whereis(generation),
         {_id, mcp_sup, _type, _modules} when is_pid(mcp_sup) <-
           List.keyfind(Supervisor.which_children(gen_pid), MingaEditor.MCP.Supervisor, 0),
         {_id, server, _type, _modules} when is_pid(server) <-
           List.keyfind(Supervisor.which_children(mcp_sup), MingaEditor.MCP.Server, 0),
         %{status: status, mode: mode} when status in [:starting, :active] <-
           MingaEditor.MCP.Server.info(server) do
      mode
    else
      _none -> nil
    end
  catch
    :exit, _reason -> nil
  end

  @spec stop_mcp_child(pid()) :: :ok
  defp stop_mcp_child(gen_pid) do
    case Supervisor.terminate_child(gen_pid, MingaEditor.MCP.Supervisor) do
      :ok -> :ok
      {:error, :not_found} -> :ok
    end

    case Supervisor.delete_child(gen_pid, MingaEditor.MCP.Supervisor) do
      :ok -> :ok
      {:error, :not_found} -> :ok
    end

    :ok
  end

  @spec start_mcp_child_for_mode(pid(), Minga.CLI.mcp_server_mode(), keyword()) ::
          :ok | {:error, term()}
  defp start_mcp_child_for_mode(_gen_pid, :off, _extra_opts), do: :ok

  defp start_mcp_child_for_mode(gen_pid, mode, extra_opts) when mode in [:read_only, :sessions] do
    unnamed_generation? =
      Process.info(gen_pid, :registered_name) != {:registered_name, __MODULE__}

    spec = build_mcp_child(mode, extra_opts, unnamed_generation?, gen_pid)

    case Supervisor.start_child(gen_pid, spec) do
      {:ok, _pid} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc false
  @spec start_editor_owner(keyword(), GenServer.server() | nil) :: GenServer.on_start()
  def start_editor_owner(opts, publication_loader) do
    with {:ok, host} <- Publication.host(Keyword.fetch!(opts, :panel_publication)),
         :ok <- maybe_boot_publications(host, publication_loader) do
      MingaEditor.start_owner_link(Keyword.put(opts, :panel_publication, host))
    end
  end

  @spec maybe_boot_publications(Publication.t(), GenServer.server() | nil) :: :ok
  defp maybe_boot_publications(_host, nil), do: :ok

  defp maybe_boot_publications(host, loader),
    do: Loader.start_publications(host, &SemanticUIRegistry.publish_manifest/2, loader)

  @spec editor_child_spec(module(), keyword(), GenServer.server() | nil) ::
          Supervisor.child_spec()
  defp editor_child_spec(MingaEditor, owner_opts, publication_loader) do
    %{
      id: :editor_owner,
      start: {__MODULE__, :start_editor_owner, [owner_opts, publication_loader]},
      restart: :permanent,
      shutdown: 5_000,
      type: :worker,
      modules: [MingaEditor]
    }
  end

  defp editor_child_spec(editor_module, owner_opts, nil) do
    Supervisor.child_spec({editor_module, owner_opts}, id: :editor_owner)
  end

  @spec maybe_put_observer(keyword(), keyword()) :: keyword()
  defp maybe_put_observer(scheduler_opts, opts) do
    case Keyword.fetch(opts, :observer) do
      {:ok, observer} -> Keyword.put(scheduler_opts, :observer, observer)
      :error -> scheduler_opts
    end
  end

  @spec mcp_server_children(keyword()) :: [Supervisor.child_spec()]
  defp mcp_server_children(opts) do
    unnamed_generation? = Keyword.get(opts, :name, __MODULE__) == nil
    options_server = Keyword.get(opts, :options_server, Minga.Config.Options.default_server())

    if Keyword.get(opts, :minimal, false) do
      []
    else
      do_mcp_server_children(Keyword.get(opts, :mcp_server), options_server, unnamed_generation?)
    end
  end

  @spec do_mcp_server_children(term(), GenServer.server(), boolean()) :: [Supervisor.child_spec()]
  defp do_mcp_server_children(:from_config, options_server, unnamed_generation?) do
    :from_config
    |> resolve_mcp_mode(options_server)
    |> build_optional_mcp_child([], unnamed_generation?)
  end

  defp do_mcp_server_children(mode, _options_server, unnamed_generation?)
       when mode in [:read_only, :sessions] do
    [build_mcp_child(mode, [], unnamed_generation?)]
  end

  defp do_mcp_server_children(mcp_opts, options_server, unnamed_generation?)
       when is_list(mcp_opts) do
    if Keyword.get(mcp_opts, :minimal, false) do
      []
    else
      mcp_opts
      |> Keyword.get(:mode, :off)
      |> resolve_mcp_mode(options_server)
      |> build_optional_mcp_child(mcp_opts, unnamed_generation?)
    end
  end

  defp do_mcp_server_children(_disabled, _options_server, _unnamed_generation?), do: []

  @spec resolve_mcp_mode(term(), GenServer.server()) :: Minga.CLI.mcp_server_mode()
  defp resolve_mcp_mode(:from_config, options_server),
    do: Minga.CLI.effective_mcp_server(options_server)

  defp resolve_mcp_mode(mode, _options_server) when mode in [:read_only, :sessions, :off],
    do: mode

  defp resolve_mcp_mode(_other, _options_server), do: :off

  @spec build_optional_mcp_child(Minga.CLI.mcp_server_mode(), keyword(), boolean()) ::
          [Supervisor.child_spec()]
  defp build_optional_mcp_child(mode, extra_opts, unnamed_generation?)
       when mode in [:read_only, :sessions] do
    [build_mcp_child(mode, extra_opts, unnamed_generation?)]
  end

  defp build_optional_mcp_child(:off, _extra_opts, _unnamed_generation?), do: []

  @spec build_mcp_child(MingaEditor.MCP.Identity.mode(), keyword(), boolean(), pid()) ::
          Supervisor.child_spec()
  defp build_mcp_child(mode, extra_opts, unnamed_generation?, generation_pid \\ self()) do
    base_opts =
      if unnamed_generation? do
        [name: nil, task_supervisor_name: nil, server_name: nil]
      else
        []
      end

    mcp_opts =
      base_opts
      |> Keyword.merge(extra_opts)
      |> Keyword.put(:mode, mode)
      |> Keyword.put(:generation, generation_pid)

    MingaEditor.MCP.Supervisor.child_spec(mcp_opts)
  end
end
