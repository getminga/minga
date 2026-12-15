defmodule MingaEditor.Supervisor do
  @moduledoc """
  Supervises the editor runtime: parser, renderer server, and Editor generation.

  Uses `rest_for_one` to enforce the dependency chain:

      MingaEditor.Supervisor (rest_for_one)
      ├── Minga.Parser.Pool (one_for_all) tree-sitter parser programs
      │   └── Minga.Parser.Worker × n     one minga-parser Port each
      ├── MingaEditor.Frontend.Manager    frontend Port
      ├── MingaEditor.Renderer.Server     Async render pipeline
      ├── MingaEditor.GenerationSupervisor (one_for_all)
      │   ├── MingaEditor.EffectTaskSupervisor
      │   ├── MingaEditor.EffectScheduler
      │   ├── MingaEditor                 Editor orchestration GenServer
      │   └── MingaEditor.MCP.Supervisor  optional BEAM MCP endpoint (read_only | sessions)
      └── MingaEditor.NativeIPC.Supervisor bundled macOS control socket (GUI only)

  A parser program that dies or stalls is restarted inside its worker. If a
  worker crashes, the pool stops (it allows no restarts) and everything below
  restarts with it, so the Editor registers its buffers again. A spawned Manager
  crash restarts Renderer.Server and the Editor generation. A connected Manager
  restarts inside its own one-for-one supervisor, leaving the live workspace and
  Renderer.Server in place while the frontend handshakes again. If
  Renderer.Server crashes, the generation restarts because the Editor holds a
  resolved renderer pid. An Editor crash tears down its scheduler and every old
  effect worker before replacement authority starts.

  This supervisor is conditionally started: it only appears in the
  supervision tree when the editor UI is active (not in test mode or
  headless operation).
  """

  use Supervisor

  alias MingaEditor.Frontend.Manager
  alias MingaEditor.Frontend.Resolve

  @typedoc "Options for starting the editor supervisor."
  @type start_opt ::
          {:name, GenServer.name() | nil}
          | {:editor_supervisor_name, GenServer.name() | nil}
          | {:generation_name, GenServer.name() | nil}
          | {:options_server, GenServer.server()}
          | {:project_root, String.t() | nil}
          | {:minimal, boolean()}
          | {:redirect_console, boolean()}
          | {:mode, :interactive | :headless_mcp}
          | {:backend, MingaEditor.Frontend.Manager.backend()}
          | {:mcp_server, Minga.CLI.mcp_server_mode() | :from_config | keyword() | nil}

  @spec start_link([start_opt()]) :: Supervisor.on_start()
  def start_link(opts \\ []) do
    case Keyword.get(opts, :name, __MODULE__) do
      nil -> Supervisor.start_link(__MODULE__, opts)
      name -> Supervisor.start_link(__MODULE__, opts, name: name)
    end
  end

  @impl true
  @spec init(keyword()) :: {:ok, {Supervisor.sup_flags(), [Supervisor.child_spec()]}}
  def init(opts) do
    Minga.Telemetry.StartupTimer.mark(:editor_supervisor_init)
    init_for_mode(Keyword.get(opts, :mode, :interactive), opts)
  end

  @spec init_for_mode(:interactive | :headless_mcp, keyword()) ::
          {:ok, {Supervisor.sup_flags(), [Supervisor.child_spec()]}}
  defp init_for_mode(:headless_mcp, opts) do
    gen_name = Keyword.get(opts, :generation_name, MingaEditor.GenerationSupervisor)
    generation_id = make_ref()

    base_editor_opts = [
      backend: :headless,
      rendering: :disabled,
      port_manager: nil,
      redirect_console: false,
      suppress_tool_prompts: true,
      swap_dir: Minga.Session.swap_dir(),
      session_dir: Path.dirname(Minga.Session.session_file())
    ]

    editor_opts =
      base_editor_opts
      |> maybe_put_opt(opts, :options_server)
      |> maybe_put_opt(opts, :project_root)
      |> maybe_put_unnamed_editor_name(gen_name)

    gen_opts =
      [
        name: gen_name,
        mcp_server: Keyword.get(opts, :mcp_server, :from_config),
        editor: {MingaEditor, editor_opts}
      ]
      |> maybe_put_opt(opts, :options_server)
      |> maybe_put_opt(opts, :minimal)
      |> maybe_put_unnamed_gen_names(gen_name, generation_id)

    Supervisor.init([{MingaEditor.GenerationSupervisor, gen_opts}], strategy: :one_for_one)
  end

  defp init_for_mode(:interactive, opts) do
    backend = Keyword.get(opts, :backend, Resolve.default_backend())
    # Copies of composer images opened for viewing belong to drafts that ended with the last run.
    :ok = MingaEditor.Agent.ImageOpen.clear()
    port_mode = port_mode(backend)
    frontend_opts = frontend_options(backend, port_mode)

    children =
      [
        Minga.Parser.Pool,
        manager_child(frontend_opts, port_mode),
        {MingaEditor.Renderer.Server, connected_frontend: port_mode == :connected}
      ]
      |> Enum.concat(
        generation_children(
          backend,
          Keyword.get(opts, :mcp_server),
          port_mode,
          opts
        )
      )
      |> Enum.concat(native_ipc_children(backend))

    Supervisor.init(children, strategy: :rest_for_one)
  end

  @spec maybe_put_opt(keyword(), keyword(), atom()) :: keyword()
  defp maybe_put_opt(target, source, key) do
    case Keyword.fetch(source, key) do
      {:ok, value} -> Keyword.put(target, key, value)
      :error -> target
    end
  end

  @spec maybe_put_unnamed_editor_name(keyword(), GenServer.name() | nil) :: keyword()
  defp maybe_put_unnamed_editor_name(editor_opts, nil) do
    Keyword.put(editor_opts, :name, {:global, {__MODULE__, make_ref(), :editor}})
  end

  defp maybe_put_unnamed_editor_name(editor_opts, _name), do: editor_opts

  @spec maybe_put_unnamed_gen_names(keyword(), GenServer.name() | nil, reference()) :: keyword()
  defp maybe_put_unnamed_gen_names(gen_opts, nil, generation_id) do
    gen_opts
    |> Keyword.put(:task_supervisor_name, {:global, {__MODULE__, generation_id, :tasks}})
    |> Keyword.put(:scheduler_name, {:global, {__MODULE__, generation_id, :scheduler}})
  end

  defp maybe_put_unnamed_gen_names(gen_opts, _name, _generation_id), do: gen_opts

  @spec port_mode(Manager.backend()) :: :spawn | :connected
  defp port_mode(:gtk), do: :spawn
  defp port_mode(_backend), do: Application.get_env(:minga, :port_mode, :spawn)

  @spec frontend_options(Manager.backend(), :spawn | :connected) :: [Manager.start_opt()]
  defp frontend_options(:gtk, :spawn) do
    path = Resolve.renderer_path(:gtk)

    if not File.regular?(path) do
      raise "GTK4 renderer not found at #{path}. Install minga or run `make native.gtk`."
    end

    [backend: :gtk, renderer_path: path, port_mode: :spawn, renderer_env: fn -> [] end]
  end

  defp frontend_options(backend, :spawn) do
    [
      backend: backend,
      renderer_path: Resolve.renderer_path(backend),
      tty_path: Resolve.tty_path()
    ]
  end

  defp frontend_options(backend, :connected),
    do: [backend: backend, renderer_path: "", port_mode: :connected]

  @spec manager_child([Manager.start_opt()], :spawn | :connected) ::
          {module(), keyword()} | Supervisor.child_spec()
  defp manager_child(opts, :spawn), do: {Manager, opts}

  defp manager_child(opts, :connected) do
    %{
      id: Manager,
      type: :supervisor,
      start: {Supervisor, :start_link, [[{Manager, opts}], [strategy: :one_for_one]]}
    }
  end

  @spec generation_children(
          MingaEditor.Frontend.Manager.backend(),
          Minga.CLI.mcp_server_mode() | nil,
          :spawn | :connected,
          keyword()
        ) ::
          [{module(), keyword()}]
  defp generation_children(backend, mcp_server, port_mode, opts) do
    editor_opts =
      [
        backend: backend,
        connected_frontend: port_mode == :connected,
        swap_dir: Minga.Session.swap_dir(),
        session_dir: Path.dirname(Minga.Session.session_file())
      ]
      |> maybe_put_opt(opts, :options_server)
      |> maybe_put_opt(opts, :redirect_console)

    [
      {MingaEditor.GenerationSupervisor,
       mcp_server: mcp_server, editor: {MingaEditor, editor_opts}}
    ]
  end

  @spec native_ipc_children(MingaEditor.Frontend.Manager.backend()) :: [module()]
  defp native_ipc_children(:gui) do
    if System.get_env("MINGA_PORT_MODE") == "connected" and :os.type() == {:unix, :darwin} do
      [MingaEditor.NativeIPC.Supervisor]
    else
      []
    end
  end

  defp native_ipc_children(_backend), do: []
end
