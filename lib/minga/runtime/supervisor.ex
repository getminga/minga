defmodule Minga.Runtime.Supervisor do
  @moduledoc """
  Supervises the interactive editor runtime: watchdog, file watcher, and the editor core.

  Uses `one_for_one` so that each child restarts independently:

      Runtime.Supervisor (one_for_one)
      ├── MingaEditor.Watchdog          SIGUSR2 recovery (independent leaf)
      ├── Minga.FileWatcher             FSEvents/inotify watcher (independent leaf)
      ├── Minga.Frontend.WaitRequests   target-aware wait tracker (independent leaf)
      └── MingaEditor.Supervisor        Parser → Port → Renderer → Editor (rest_for_one)

  A FileWatcher, Watchdog, or WaitRequests crash restarts only that process. None cascades into MingaEditor.Supervisor or another independent leaf. The tight Parser → Port → Renderer → Editor cascade is handled internally by MingaEditor.Supervisor's own `rest_for_one` strategy.

  This supervisor is conditionally started: it only appears in the tree
  when the editor UI is active (not in test mode or headless operation).
  """

  use Supervisor

  alias Minga.Config.Loader

  @typedoc "Options for starting the runtime supervisor."
  @type start_opt :: MingaEditor.Supervisor.start_opt()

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
    Minga.Telemetry.StartupTimer.mark(:runtime_init)
    init_for_mode(Keyword.get(opts, :mode, :interactive), opts)
  end

  @spec init_for_mode(:interactive | :headless_mcp, keyword()) ::
          {:ok, {Supervisor.sup_flags(), [Supervisor.child_spec()]}}
  defp init_for_mode(:headless_mcp, opts) do
    mcp_spec = Keyword.get(opts, :mcp_server, :from_config)
    minimal? = Keyword.get(opts, :minimal, false)
    options_server = Keyword.get(opts, :options_server, Minga.Config.Options.default_server())

    children =
      if resolve_headless_mcp_enabled?(mcp_spec, minimal?, options_server) do
        [headless_editor_supervisor_spec(opts)]
      else
        :ok = boot_without_editor(opts)
        []
      end

    Supervisor.init(children, strategy: :one_for_one)
  end

  defp init_for_mode(:interactive, opts) do
    editor_sup_opts =
      [mcp_server: Keyword.get(opts, :mcp_server)]
      |> maybe_put_opt(opts, :backend)
      |> maybe_put_opt(opts, :boot_publication)

    children = [
      # Watchdog starts first so it's ready to receive SIGUSR2 from the
      # moment the Editor boots. It's an independent leaf: its crash
      # restarts only itself under one_for_one.
      MingaEditor.Watchdog,
      # FileWatcher is a leaf: its ready event asks Editor to replay the current
      # watch authority after an independent restart. A filesystem watcher flake
      # therefore restarts only FileWatcher, not the renderer.
      Minga.FileWatcher,
      # Target-aware completion survives an Editor generation restart.
      Minga.Frontend.WaitRequests,
      # Editor.Supervisor groups the tightly-coupled render path with rest_for_one:
      # Parser crash → Port + Renderer restart, Port crash → Renderer + Editor restart.
      {MingaEditor.Supervisor, editor_sup_opts}
    ]

    Supervisor.init(children, strategy: :one_for_one)
  end

  @spec resolve_headless_mcp_enabled?(term(), boolean(), GenServer.server()) :: boolean()
  defp resolve_headless_mcp_enabled?(_spec, true, _options_server), do: false

  defp resolve_headless_mcp_enabled?(:from_config, false, options_server) do
    Minga.CLI.effective_mcp_server(options_server) in [:read_only, :sessions]
  end

  defp resolve_headless_mcp_enabled?(mode, false, _options_server)
       when mode in [:read_only, :sessions],
       do: true

  defp resolve_headless_mcp_enabled?(mcp_opts, false, options_server) when is_list(mcp_opts) do
    if Keyword.get(mcp_opts, :minimal, false) do
      false
    else
      case Keyword.get(mcp_opts, :mode, :off) do
        :from_config -> Minga.CLI.effective_mcp_server(options_server) in [:read_only, :sessions]
        mode when mode in [:read_only, :sessions] -> true
        _disabled -> false
      end
    end
  end

  defp resolve_headless_mcp_enabled?(_disabled, false, _options_server), do: false

  @spec boot_without_editor(keyword()) :: :ok
  defp boot_without_editor(opts) do
    if Keyword.get(opts, :boot_publication, false) do
      Loader.start_without_publication(Keyword.get(opts, :publication_loader, Loader))
    else
      :ok
    end
  end

  @spec headless_editor_supervisor_spec(keyword()) :: {module(), keyword()}
  defp headless_editor_supervisor_spec(opts) do
    sup_opts =
      [
        name: Keyword.get(opts, :editor_supervisor_name, MingaEditor.Supervisor),
        mode: :headless_mcp,
        mcp_server: Keyword.get(opts, :mcp_server, :from_config)
      ]
      |> maybe_put_opt(opts, :generation_name)
      |> maybe_put_opt(opts, :boot_publication)
      |> maybe_put_opt(opts, :publication_loader)
      |> maybe_put_opt(opts, :options_server)
      |> maybe_put_opt(opts, :project_root)
      |> maybe_put_opt(opts, :minimal)

    {MingaEditor.Supervisor, sup_opts}
  end

  @spec maybe_put_opt(keyword(), keyword(), atom()) :: keyword()
  defp maybe_put_opt(target, source, key) do
    case Keyword.fetch(source, key) do
      {:ok, value} -> Keyword.put(target, key, value)
      :error -> target
    end
  end
end
