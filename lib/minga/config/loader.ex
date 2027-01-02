defmodule Minga.Config.Loader do
  @moduledoc """
  Discovers and evaluates config files and user modules at startup.

  ## Load order (both startup and reload)

  1. `~/.config/minga/modules/*.ex` (compile at OS-process startup; retain on reload)
  2. `~/.config/minga/themes/*.exs` (load user themes, before config eval)
  3. `~/.config/minga/config.exs` (global config)
  4. `.minga.exs` at the project root (project-local config)
  5. `~/.config/minga/gui_settings.exs` (generated GUI settings overlay)
  6. `~/.config/minga/after.exs` (post-init hook)

  Later sources override earlier ones (last-writer-wins for options and
  keybindings). Errors at any stage are captured and stored for the
  editor to display as status bar warnings.

  ## Config file locations

  1. `$XDG_CONFIG_HOME/minga/config.exs` (if `$XDG_CONFIG_HOME` is set)
  2. `~/.config/minga/config.exs`

  If the file doesn't exist, the editor starts with defaults. No error,
  no warning.

  ## Project-local configuration

  A project can carry its own configuration: `.minga.exs` (evaluated as Elixir), `.minga/plugins` (plugin directories that are registered) and `.minga/mcp.json` (MCP servers, which are command lines Minga starts). All three are read from the project root the loader is given, never from the directory the VM runs in.

  The root is explicit data. At startup it is the project of what was launched (`Minga.CLI.startup_project_root/0`). On reload the editor passes its active project. With no project, nothing project-local is loaded.

  The root has to pass `Minga.Project.Trust.project_root/1`, the rule the Agent uses for its working folder: a folder as broad as the home directory or the filesystem root is a project only under version control. A root that is refused, or that does not resolve, loads nothing. `project_config/1` says which of these happened, and the editor prints it in `*Messages*`.
  """

  use Agent

  alias Minga.Command
  alias Minga.Command.Registry, as: CommandRegistry
  alias Minga.Config.Advice
  alias Minga.Config.Hooks
  alias Minga.Config.LoadFailure
  alias Minga.Config.ModelineSegments
  alias Minga.Config.Options
  alias Minga.Config.Writer
  alias Minga.Extension.ArtifactAdmission
  alias Minga.Extension.BackgroundInstall
  alias Minga.Extension.CodeLease
  alias Minga.Extension.ContributionCleanup
  alias Minga.Extension.InstallPlan
  alias Minga.Extension.Manifest
  alias Minga.Extension.Publication
  alias Minga.Extension.Registry, as: ExtRegistry
  alias Minga.Extension.Supervisor, as: ExtSupervisor
  alias Minga.Keymap
  alias Minga.Popup.Registry, as: PopupRegistry
  alias Minga.Project.Consent
  alias Minga.Project.Sources
  alias Minga.Project.Trust
  alias Minga.Log
  alias Minga.Telemetry.StartupProgress

  # Reloads and background activations take this lock, so neither runs in the middle of a reload.
  @reload_lock {__MODULE__, :reload}
  @generation_table_key {__MODULE__, :command_generations}
  @semantic_ui_key {__MODULE__, :semantic_ui_declarations}
  @sidebar_key {__MODULE__, :sidebar_declarations}

  @extracted_extensions [
    {:minga_adversarial, "minga-adversarial",
     [:adversarial_analyze, :adversarial_clear, :adversarial_cycle_skepticism]},
    {:minga_knowledge_graph, "minga-knowledge-graph",
     [:knowledge_briefing, :knowledge_map, :knowledge_heat_refresh]}
  ]

  @type keymap_server :: Keymap.server()
  @type options_server :: Options.server()
  @typep user_module_mode :: :compile | {:reuse, [module()], [String.t()]}

  @type reload_result :: :ok | {:error, String.t()}
  @type command_generation :: {reference(), :verified | :reloading | :partial} | :unavailable
  @typep generation_status :: :verified | :partial | {:reloading | :rebuilding, pid()}
  @type reload_outcome ::
          {:evaluated, reload_result(), LoadFailure.t() | nil,
           project_message :: String.t() | nil}
          | {:rejected, String.t()}

  @typep inputs :: %{
           keymap_server: keymap_server(),
           options_server: options_server(),
           cleanup_callbacks: %{atom() => ContributionCleanup.cleanup_fun()} | nil,
           config_home: String.t() | nil,
           path_opts: [config_path_opt()],
           gateway_registry: GenServer.server() | nil,
           project_root: String.t() | nil,
           consent_store: String.t() | nil,
           load_extensions?: boolean() | nil,
           extension_start: :immediate | :deferred | :editorless
         }

  @typedoc """
  What happened to project-local configuration in the latest load.

  `:none` means no project was given. `{:loaded, root, files, left_out}` names the trusted root and the project-local files and folders that were found and read there, possibly none. `{:untrusted, root, reason}` means the user has not consented to what the project supplies yet (or it changed since consent). `{:refused, root, reason}` means the root was not accepted as a project, so nothing was read from it.
  """
  @type project_config ::
          :none
          | {:loaded, root :: String.t(), files :: [String.t()], left_out :: [left_out()]}
          | {:untrusted, root :: String.t(), Consent.untrusted_reason()}
          | {:refused, root :: String.t(), project_refusal()}

  @typedoc "A project-local file or folder that was found and not read, with the reason."
  @type left_out ::
          {path :: String.t(), Trust.code_refusal()}

  @typedoc """
  Why a whole project's configuration was left out.

  Besides the trust rule's reasons, `:extensions_need_restart` means the project declares extensions and is not the project Minga started with. Extensions are admitted once, when Minga starts.
  """
  @type project_refusal :: Trust.config_refusal() | :extensions_need_restart

  @typep config_source :: :config | :config_managed | :project | :gui_settings | :after
  @type config_source_kind :: :cli | :config_home | :xdg | :default
  @type selected_config :: %{
          path: String.t(),
          source: config_source_kind(),
          config_dir: String.t(),
          modules_dir: String.t()
        }
  @type config_path_opt ::
          {:loader, GenServer.server() | nil}
          | {:config_home, String.t() | nil}
          | {:cli_startup_flags, map() | nil}
          | {:xdg_config_home, String.t() | nil}
          | {:home, String.t() | nil}
  @type semantic_ui_declarations :: %{{Publication.semantic_surface(), String.t()} => term()}
  @type sidebar_declarations :: %{
          entries: %{String.t() => term()},
          replacements: %{String.t() => String.t()}
        }
  @typep semantic_ui_batch :: %{
           sidebar: sidebar_declarations(),
           declarations: semantic_ui_declarations(),
           commands: Publication.command_bindings()
         }

  @typep snapshot_content :: binary() | :absent
  @typep config_snapshot :: {String.t(), snapshot_content()}
  @typep withdrawal_overrides :: %{
           config: config_snapshot(),
           gui_settings: config_snapshot(),
           after_config: config_snapshot(),
           declaration_fingerprints: declaration_fingerprints(),
           modules_fingerprint: binary(),
           blocking_restarts: [atom()]
         }

  @typep load_report :: %{
           config_path: String.t(),
           load_error: String.t() | nil,
           failures: [String.t()],
           config_eval_failure: LoadFailure.t() | nil,
           migration_notices: [String.t()],
           loaded_modules: [module()],
           modules_errors: [String.t()],
           modules_fingerprint: binary(),
           extension_declarations_fingerprints: declaration_fingerprints(),
           admitted_config_bytes: snapshot_content(),
           admitted_gui_settings_bytes: snapshot_content(),
           admitted_after_bytes: snapshot_content(),
           project_config_path: String.t() | nil,
           project_config_error: String.t() | nil,
           project_config: project_config(),
           gui_settings_path: String.t(),
           gui_settings_error: String.t() | nil,
           after_error: String.t() | nil,
           agent_model_stage: config_source() | nil,
           semantic_ui: semantic_ui_batch() | nil,
           semantic_ui_error: String.t() | nil,
           lsp_settings: %{atom() => map()},
           pending_installs: [atom()]
         }

  @typedoc """
  Loader state: runtime inputs, the latest load report, and the project Minga started with.

  `startup_project` keeps that project's root and the fingerprint of the extensions it declared, because those were admitted when the VM started and a reload cannot admit others.
  """
  @type state :: %{
          inputs: inputs(),
          report: load_report(),
          startup_pending?: boolean(),
          publication_host: Publication.t() | nil,
          startup_project: %{
            root: String.t() | nil,
            declarations: binary(),
            admitted?: boolean()
          }
        }

  # ── Client API ──────────────────────────────────────────────────────────────

  @doc """
  Starts the loader, compiles user modules, and evaluates all config files.

  When the loader is started under the application supervisor, the caller
  process is the supervisor, so the `:minga_config_keymap` process-dict
  fallback below reads the supervisor's pdict (effectively unset) and
  resolves to `Keymap.default_server/0`. To target a non-default server at
  boot, pass `:keymap_server` explicitly. The chosen keymap and options
  servers, cleanup callbacks, and configured home are retained across reloads.
  Pass `:load_extensions` to override the application's extension loading setting for this loader.
  """
  @spec start_link(keyword()) :: Agent.on_start()
  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)

    keymap_server =
      Keyword.get(
        opts,
        :keymap_server,
        Process.get(:minga_config_keymap, Keymap.default_server())
      )

    options_server =
      opts
      |> Keyword.get(
        :options_server,
        Process.get(:minga_config_options, Options.default_server())
      )
      |> Options.validate_server!()

    inputs = %{
      keymap_server: keymap_server,
      options_server: options_server,
      cleanup_callbacks: Keyword.get(opts, :cleanup_callbacks),
      config_home: Keyword.get(opts, :config_home),
      path_opts: Keyword.take(opts, [:config_home, :cli_startup_flags, :xdg_config_home, :home]),
      gateway_registry: Keyword.get(opts, :gateway_registry, default_gateway_registry(name)),
      project_root: Keyword.get(opts, :project_root),
      consent_store: Keyword.get(opts, :consent_store),
      load_extensions?: Keyword.get(opts, :load_extensions),
      extension_start:
        if(Keyword.get(opts, :defer_extension_start, false), do: :deferred, else: :immediate)
    }

    artifact_admission = Keyword.get(opts, :artifact_admission, ArtifactAdmission)

    Agent.start_link(
      fn ->
        table = :ets.new(:config_command_generations, [:protected, read_concurrency: true])
        Process.put(@generation_table_key, table)
        :ets.insert(table, {:commands, make_ref(), {:reloading, self()}})
        project = trusted_project(inputs.project_root, inputs)

        safe_mode? = Minga.SafeMode.active?()

        startup_pending? =
          inputs.extension_start == :deferred and not safe_mode? and extensions_load?(inputs)

        report =
          StartupProgress.during_config_load(fn ->
            load_all(inputs, safe_mode?, :compile, project)
          end)

        # The load only collects what failed; startup reports each failure once here, and a reload reports its
        # whole result once in the editor (`MingaEditor.ConfigReloadEffect`).
        Enum.each(report.failures, &Log.warning(:config, &1))

        :ok =
          maybe_seal_artifact_generation(
            artifact_admission,
            Application.get_env(:minga, :seal_extension_artifact_generation, true),
            startup_reservations(report.pending_installs, startup_pending?)
          )

        :ets.insert(table, {:commands, make_ref(), settled_status(report)})

        %{
          inputs: inputs,
          report: report,
          startup_pending?: startup_pending?,
          publication_host: nil,
          startup_project: %{
            root: project_identity(project, inputs.project_root),
            declarations: declarations_fingerprint(project_declarations(project)),
            admitted?: match?({:ok, _}, project)
          }
        }
      end,
      name: name
    )
  end

  # Extensions still installing were declared at startup, so they keep the right to their first admission.
  @spec maybe_seal_artifact_generation(GenServer.server(), boolean(), [atom()]) :: :ok
  defp maybe_seal_artifact_generation(server, true, pending_installs) do
    :ok =
      ArtifactAdmission.seal(
        server: server,
        reserve: Enum.map(pending_installs, &{:extension, &1})
      )
  end

  defp maybe_seal_artifact_generation(_server, false, _pending_installs), do: :ok

  @doc """
  Returns the extensions this config declares that were not installed when Minga started.

  They are declared but not started; `Minga.Extension.BackgroundInstall` installs them after the editor opens and starts each one as it finishes. Empty when everything was installed, which is when every extension loads before the first frame.
  """
  @spec pending_installs(GenServer.server()) :: [atom()]
  def pending_installs(server \\ __MODULE__), do: Agent.get(server, & &1.report.pending_installs)

  @doc "Returns pending installs once the startup extensions have been started."
  @spec background_pending() :: [atom()]
  def background_pending do
    Agent.get(__MODULE__, fn state ->
      if state.startup_pending?, do: [], else: state.report.pending_installs
    end)
  end

  @doc "Publishes config declarations and extension manifests to the exact primary owner before its first Editor frame."
  @spec start_publications(
          Publication.t(),
          (Publication.origin(), Manifest.t() -> :ok),
          GenServer.server()
        ) :: :ok
  def start_publications(%{primary?: true} = host, publish_manifest, server \\ __MODULE__) do
    first_boot? =
      between_reloads(fn ->
        state = Agent.get(server, & &1)

        config_error =
          if host != state.publication_host,
            do: publish_semantic_ui(host, state.report.semantic_ui)

        if config_error, do: Log.warning(:config, config_error)

        start_pending_extensions(server, state)

        Enum.each(ExtSupervisor.publications_for_generation(host), fn {origin, manifest} ->
          publish_manifest.(origin, manifest)
        end)

        Agent.update(server, fn current ->
          %{
            current
            | publication_host: host,
              report: record_config_publication_failure(current.report, config_error)
          }
        end)

        state.startup_pending?
      end)

    if server == __MODULE__ do
      Minga.Events.broadcast(:extension_publications_ready, %{epoch: host.epoch})
      if first_boot?, do: BackgroundInstall.start_pending()
    end

    :ok
  end

  @spec start_pending_extensions(GenServer.server(), state()) :: :ok
  defp start_pending_extensions(server, %{startup_pending?: true} = state) do
    error = start_all_extensions(state.inputs, state.report.pending_installs)
    if error, do: Log.warning(:config, error)

    Agent.update(server, fn current ->
      %{current | startup_pending?: false, report: record_load_failure(current.report, error)}
    end)
  end

  defp start_pending_extensions(_server, %{startup_pending?: false}), do: :ok

  @spec record_config_publication_failure(load_report(), String.t() | nil) :: load_report()
  defp record_config_publication_failure(report, nil), do: report

  defp record_config_publication_failure(report, error) do
    report_semantic_ui_error(%{report | semantic_ui: nil}, error)
  end

  @spec report_semantic_ui_error(load_report(), String.t() | nil) :: load_report()
  defp report_semantic_ui_error(report, nil), do: report

  defp report_semantic_ui_error(report, error) do
    %{report | semantic_ui_error: merge_error_messages([report.semantic_ui_error, error])}
  end

  @spec record_load_failure(load_report(), String.t() | nil) :: load_report()
  defp record_load_failure(report, nil), do: report

  defp record_load_failure(report, error) do
    %{
      report
      | load_error: merge_error_messages([report.load_error, error]),
        failures: List.insert_at(report.failures, -1, error)
    }
  end

  @doc "Releases extension startup when the runtime starts without an Editor."
  @spec start_without_publication(GenServer.server()) :: :ok
  def start_without_publication(server \\ __MODULE__) do
    first_boot? =
      between_reloads(fn ->
        state = Agent.get(server, & &1)
        :ok = start_pending_extensions(server, put_in(state.inputs.extension_start, :editorless))
        Agent.update(server, &put_in(&1.inputs.extension_start, :editorless))
        state.startup_pending?
      end)

    if server == __MODULE__ and first_boot? do
      Minga.Events.broadcast(:extension_publications_ready, %{epoch: nil})
      BackgroundInstall.start_pending()
    end

    :ok
  end

  @doc "Returns the publication owner for background activation once extension startup is ready."
  @spec background_publication(GenServer.server()) ::
          {:ready, Publication.t() | :editorless | nil} | :pending
  def background_publication(server \\ __MODULE__) do
    case Agent.get(server, &{&1.inputs.extension_start, &1.publication_host}) do
      {:immediate, _} -> {:ready, nil}
      {:editorless, _} -> {:ready, :editorless}
      {:deferred, %{} = host} -> exact_background_publication(host)
      {:deferred, nil} -> :pending
    end
  end

  @spec exact_background_publication(Publication.t()) :: {:ready, Publication.t()} | :pending
  defp exact_background_publication(host) do
    case Publication.host() do
      {:ok, ^host} -> {:ready, host}
      _ -> :pending
    end
  end

  @spec startup_reservations([atom()], boolean()) :: [atom()]
  defp startup_reservations(pending, false), do: pending

  defp startup_reservations(_pending, true),
    do: ExtRegistry |> ExtRegistry.all() |> Enum.map(&elem(&1, 0))

  @doc """
  Returns the resolved global config file path.

  This path is used by `SPC f p` to open the config file for editing.
  """
  @spec config_path() :: String.t()
  @spec config_path(GenServer.server()) :: String.t()
  def config_path, do: config_path(__MODULE__)
  def config_path(server), do: Agent.get(server, & &1.report.config_path)

  @doc """
  Resolves the active user configuration path using `Minga.Config.Loader` path selection (`--config`, `:config_home`, `$XDG_CONFIG_HOME`, or `~/.config/minga/config.exs`).

  Accepts `:loader` (defaulting to `Minga.Config.Loader` when running) and isolated overrides (`:cli_startup_flags`, `:config_home`, `:xdg_config_home`, `:home`) so callers and tests agree on one selection rule without mutating global state.
  """
  @spec selected_config_path() :: String.t()
  @spec selected_config_path([config_path_opt()] | GenServer.server()) :: String.t()
  def selected_config_path(opts_or_server \\ [])
  def selected_config_path(opts) when is_list(opts), do: selected_config(opts).path
  def selected_config_path(server), do: selected_config(server).path

  @doc """
  Returns the active user configuration selection (`:path`, `:source`, and `:config_dir`) using the same rules as startup and reload.
  """
  @spec selected_config() :: selected_config()
  @spec selected_config([config_path_opt()] | GenServer.server()) :: selected_config()
  def selected_config(opts_or_server \\ [])

  def selected_config(opts) when is_list(opts) do
    cond do
      has_path_override?(opts) ->
        resolve_selected_config(opts)

      server = Keyword.get(opts, :loader, __MODULE__) ->
        fetch_or_resolve_selected_config(server, opts)

      true ->
        resolve_selected_config(opts)
    end
  end

  def selected_config(server) when is_pid(server) or (is_atom(server) and not is_nil(server)) do
    fetch_or_resolve_selected_config(server, [])
  end

  @doc """
  Returns the last global config load error, or `nil` if config loaded cleanly
  (or no config file exists).
  """
  @spec load_error() :: String.t() | nil
  @spec load_error(GenServer.server()) :: String.t() | nil
  def load_error, do: load_error(__MODULE__)
  def load_error(server), do: Agent.get(server, &reported_load_error(&1.report))

  @doc """
  Returns why the global config file did not evaluate in the loaded config, or `nil` when it evaluated (or does not exist).

  Unlike `load_error/1`, this is only the failure that leaves the editor on its defaults: project config, MCP, plugin and extension errors are not in it, and a reload the loader rejects does not change it, because the last loaded config stays in place.
  """
  @spec config_eval_error() :: String.t() | nil
  @spec config_eval_error(GenServer.server()) :: String.t() | nil
  def config_eval_error, do: config_eval_error(__MODULE__)
  def config_eval_error(server), do: LoadFailure.message(config_eval_failure(server))

  @doc "Returns the failed global config file and its source location, if the latest load failed."
  @spec config_eval_failure() :: LoadFailure.t() | nil
  @spec config_eval_failure(GenServer.server()) :: LoadFailure.t() | nil
  def config_eval_failure(server \\ __MODULE__),
    do: Agent.get(server, & &1.report.config_eval_failure)

  @doc """
  Returns the startup notices about the config itself, for `*Messages*`: saved bindings that need an opt-in extension, and
  each retired option the config still sets.
  """
  @spec migration_notices() :: [String.t()]
  @spec migration_notices(GenServer.server()) :: [String.t()]
  def migration_notices(server \\ __MODULE__),
    do: Agent.get(server, & &1.report.migration_notices)

  @doc """
  Keeps a retired option's note for `*Messages*` while the config loads. Returns `:not_loading` outside a load, so the
  caller can show the note directly.
  """
  @spec record_retired_option(String.t()) :: :ok | :not_loading
  def record_retired_option(note) when is_binary(note) do
    case Process.get(:minga_config_retired_notes) do
      notes when is_list(notes) ->
        Process.put(:minga_config_retired_notes, [note | notes])
        :ok

      nil ->
        :not_loading
    end
  end

  @doc "Records a command referenced by a binding during config evaluation."
  @spec record_config_binding(atom()) :: :ok
  def record_config_binding(command) do
    if bindings = Process.get(:minga_config_bound_commands) do
      Process.put(:minga_config_bound_commands, MapSet.put(bindings, command))
    end

    :ok
  end

  @doc "Runs a semantic UI write in the calling config evaluation, recording a rejected declaration."
  @spec with_semantic_ui_declarations((-> Publication.result())) ::
          Publication.result() | :not_collecting
  def with_semantic_ui_declarations(write) do
    case Process.get(@semantic_ui_key) do
      nil -> :not_collecting
      _ -> write.() |> record_semantic_ui_result()
    end
  end

  @spec record_semantic_ui_result(Publication.result()) :: Publication.result()
  defp record_semantic_ui_result(:ok), do: :ok

  defp record_semantic_ui_result({:error, _reason} = error) do
    case Process.get(@semantic_ui_key) do
      {:ok, declarations} -> Process.put(@semantic_ui_key, {error, declarations})
      _ -> :ok
    end

    error
  end

  @doc "Applies a validated semantic UI declaration change to the calling config evaluation."
  @spec stage_semantic_ui((semantic_ui_declarations() ->
                             {:ok, semantic_ui_declarations()} | :unchanged | {:error, term()})) ::
          Publication.result()
  def stage_semantic_ui(update) do
    with {result, current} <- Process.get(@semantic_ui_key),
         {:ok, declarations} <- update.(current) do
      Process.put(@semantic_ui_key, {result, declarations})
      :ok
    else
      :cleanup -> :ok
      :unchanged -> :ok
      nil -> {:error, :publication_context_unavailable}
      error -> error
    end
  end

  @doc "Stages a sidebar declaration as part of the calling config evaluation."
  @spec stage_sidebar((sidebar_declarations() ->
                         {:ok, sidebar_declarations()} | {:error, term()})) ::
          Publication.result() | :not_collecting
  def stage_sidebar(update) do
    case Process.get(@sidebar_key) do
      nil ->
        :not_collecting

      previous ->
        case update.(previous) do
          {:ok, declarations} ->
            Process.put(@sidebar_key, declarations)
            :ok

          {:error, _reason} = error ->
            record_semantic_ui_result(error)
        end
    end
  end

  @doc "Records the active config evaluation stage that just assigned `:agent_model`."
  @spec record_agent_model_source() :: :ok
  def record_agent_model_source do
    case Process.get(:minga_config_source) do
      stage when stage in [:config, :config_managed, :project, :gui_settings, :after] ->
        Process.put(:minga_config_agent_model_stage, stage)

      _outside_load ->
        :ok
    end

    :ok
  end

  @doc "Marks entry into the onboarding-managed block inside `config.exs` during evaluation."
  @spec enter_managed_block() :: :ok
  def enter_managed_block do
    if Process.get(:minga_config_source) == :config do
      Process.put(:minga_config_source, :config_managed)
    end

    :ok
  end

  @doc "Marks exit from the onboarding-managed block inside `config.exs` during evaluation."
  @spec exit_managed_block() :: :ok
  def exit_managed_block do
    if Process.get(:minga_config_source) == :config_managed do
      Process.put(:minga_config_source, :config)
    end

    :ok
  end

  @doc "Returns the winning config stage that last set `:agent_model`, or `nil` if none set it."
  @spec agent_model_source(GenServer.server()) :: config_source() | nil
  def agent_model_source(server \\ __MODULE__) do
    Agent.get(server, & &1.report.agent_model_stage)
  end

  @doc "Returns the list of modules compiled from the user's modules directory."
  @spec loaded_modules() :: [module()]
  @spec loaded_modules(GenServer.server()) :: [module()]
  def loaded_modules, do: loaded_modules(__MODULE__)
  def loaded_modules(server), do: Agent.get(server, & &1.report.loaded_modules)

  @doc "Returns compilation errors from user modules, or an empty list if all compiled cleanly."
  @spec modules_errors() :: [String.t()]
  @spec modules_errors(GenServer.server()) :: [String.t()]
  def modules_errors, do: modules_errors(__MODULE__)
  def modules_errors(server), do: Agent.get(server, & &1.report.modules_errors)

  @doc "Returns the project-local config load error, or `nil` if clean (or no project config)."
  @spec project_config_error() :: String.t() | nil
  @spec project_config_error(GenServer.server()) :: String.t() | nil
  def project_config_error, do: project_config_error(__MODULE__)
  def project_config_error(server), do: Agent.get(server, & &1.report.project_config_error)

  @doc "Returns the generated GUI settings overlay path."
  @spec gui_settings_path() :: String.t()
  @spec gui_settings_path(GenServer.server()) :: String.t()
  def gui_settings_path, do: gui_settings_path(__MODULE__)

  def gui_settings_path(server) when is_atom(server) do
    case Process.whereis(server) do
      nil -> default_gui_settings_path()
      _pid -> Agent.get(server, & &1.report.gui_settings_path)
    end
  end

  def gui_settings_path(server), do: Agent.get(server, & &1.report.gui_settings_path)

  @doc "Returns the gui_settings.exs load error, or `nil` if clean (or no GUI overlay)."
  @spec gui_settings_error() :: String.t() | nil
  @spec gui_settings_error(GenServer.server()) :: String.t() | nil
  def gui_settings_error, do: gui_settings_error(__MODULE__)
  def gui_settings_error(server), do: Agent.get(server, & &1.report.gui_settings_error)

  @doc "Returns the after.exs load error, or `nil` if clean (or no after.exs)."
  @spec after_error() :: String.t() | nil
  @spec after_error(GenServer.server()) :: String.t() | nil
  def after_error, do: after_error(__MODULE__)
  def after_error(server), do: Agent.get(server, & &1.report.after_error)

  @doc "Returns LSP settings overrides loaded from user config."
  @spec lsp_settings() :: %{atom() => map()}
  @spec lsp_settings(GenServer.server()) :: %{atom() => map()}
  def lsp_settings, do: lsp_settings(__MODULE__)

  def lsp_settings(server) when is_atom(server) do
    case Process.whereis(server) do
      nil -> %{}
      _pid -> get_lsp_settings(server)
    end
  end

  def lsp_settings(server) when is_pid(server) do
    if Process.alive?(server), do: get_lsp_settings(server), else: %{}
  end

  def lsp_settings(server), do: get_lsp_settings(server)

  @doc """
  Reloads data declarations while keeping user modules resident.

  Resets Options, Hooks, Keymap.Active, and Command.Registry to defaults,
  then re-runs the config scripts. User module or extension source changes
  require a fresh Minga process. Returns `:ok` on success or `{:error, reason}`
  if something went wrong (errors are also stored in state).
  """
  @spec reload() :: :ok | {:error, String.t()}
  @spec reload(GenServer.server()) :: :ok | {:error, String.t()}
  def reload, do: reload(__MODULE__)

  def reload(server), do: reload_outcome(server, :same) |> result()

  @doc """
  Reloads config with `project_root` as the project whose configuration is read.

  The editor passes its active project, which may differ from the one the VM started with. `nil` means no project: nothing project-local is loaded.
  """
  @spec reload(GenServer.server(), String.t() | nil) :: :ok | {:error, String.t()}
  def reload(server, project_root) when is_binary(project_root) or is_nil(project_root),
    do: reload_outcome(server, {:root, project_root}) |> result()

  @doc "Runs a reload and reports whether the global config was evaluated. When `expected_config_digest` is provided, rejects before resetting or evaluating if `config.exs` no longer matches that SHA-256 digest."
  @spec reload_outcome(GenServer.server(), :same | {:root, String.t() | nil}, binary() | nil) ::
          reload_outcome()
  def reload_outcome(server, target, expected_config_digest \\ nil) do
    between_reloads(fn ->
      previous = command_generation(server)
      generation = make_ref()
      publish_generation(server, generation, {:reloading, self()})

      try do
        Writer.set_reloading(true)
        outcome = do_reload(server, target, expected_config_digest)
        publish_generation(server, generation, finish_generation(server, outcome, previous))
        outcome
      catch
        kind, reason ->
          publish_generation(server, generation, :partial)
          :erlang.raise(kind, reason, __STACKTRACE__)
      after
        Writer.set_reloading(false)
      end
    end)
  end

  @doc "Identifies the current config evaluation for Help, without waiting on the loader or its reload lock."
  @spec command_generation(GenServer.server()) :: command_generation()
  def command_generation(server \\ __MODULE__) do
    case :ets.lookup(generation_table(server), :commands) do
      [{:commands, generation, {status, owner}}] when status in [:reloading, :rebuilding] ->
        {generation, if(Process.alive?(owner), do: :reloading, else: :partial)}

      [{:commands, generation, status}] ->
        {generation, status}

      [] ->
        :unavailable
    end
  rescue
    ArgumentError -> :unavailable
  end

  @doc "Returns Help attribution for declarations made during this config evaluation."
  @spec command_visibility() :: Command.Registry.visibility()
  def command_visibility, do: Process.get(:minga_command_visibility, :unknown)

  @spec generation_table(GenServer.server()) :: :ets.table()
  defp generation_table(server) do
    with pid when is_pid(pid) <- GenServer.whereis(server),
         {{:dictionary, @generation_table_key}, table} <-
           Process.info(pid, {:dictionary, @generation_table_key}) do
      table
    else
      _ -> raise ArgumentError, "Config loader has no current command generation"
    end
  end

  @spec publish_generation(GenServer.server(), reference(), generation_status()) :: :ok
  defp publish_generation(server, generation, status) do
    table = generation_table(server)

    Agent.update(server, fn state ->
      :ets.insert(table, {:commands, generation, status})
      state
    end)
  end

  # Semantic UI rejection governs the panel batch. Command Help can still use the settled command registry.
  @spec settled_status(load_report()) :: :verified | :partial
  defp settled_status(report) do
    if load_errors(report, report.load_error) == [], do: :verified, else: :partial
  end

  @spec finish_generation(GenServer.server(), reload_outcome(), command_generation()) ::
          :verified | :partial
  defp finish_generation(server, {:evaluated, _result, _failure, _project_message}, _previous),
    do: Agent.get(server, &settled_status(&1.report))

  defp finish_generation(server, {:rejected, _message}, previous) do
    case :ets.lookup(generation_table(server), :commands) do
      [{:commands, _, {:reloading, _owner}}] when elem(previous, 1) == :verified -> :verified
      _ -> :partial
    end
  end

  @doc """
  Checks whether evaluating `proposed_config_source` (or the current on-disk config when `nil`) would require restarting the running VM before a config reload.

  Compares against the running VM's admitted user modules, global extension declarations, startup project declarations, and pending artifact restarts without mutating loader state.
  """
  @spec pending_restart_reason(GenServer.server(), String.t() | nil) :: String.t() | nil
  def pending_restart_reason(server \\ __MODULE__, proposed_config_source \\ nil) do
    %{report: report, inputs: inputs, startup_project: startup} = Agent.get(server, & &1)

    with nil <- user_module_restart_required(report),
         nil <- global_declaration_restart_required(report, proposed_config_source),
         {:ok, _project} <-
           admit_project(
             trusted_project(inputs.project_root, inputs),
             inputs.project_root,
             startup
           ) do
      case ExtSupervisor.pending_artifact_restarts(Minga.Extension.Registry) do
        [] ->
          nil

        changed ->
          names = Enum.map_join(changed, ", ", &Atom.to_string/1)
          "Extension restart required before config reload: #{names}"
      end
    else
      message when is_binary(message) -> message
    end
  catch
    :exit, _reason -> nil
  end

  @doc """
  Runs `fun` when no config reload is in progress, and holds the next reload off until it returns.

  A reload stops, forgets and declares again every extension, so anything that starts an extension on its own, such as `Minga.Extension.BackgroundInstall` when an install finishes, runs through here. Reloads themselves take the same lock, so they never overlap either.
  """
  @spec between_reloads((-> result)) :: result when result: term()
  def between_reloads(fun) when is_function(fun, 0),
    do: :global.trans({@reload_lock, self()}, fun, [node()])

  @spec result(reload_outcome()) :: reload_result()
  defp result({:evaluated, result, _failure, _project_message}), do: result
  defp result({:rejected, message}), do: {:error, message}

  @doc "Says what the latest load did with project-local configuration."
  @spec project_config() :: project_config()
  @spec project_config(GenServer.server()) :: project_config()
  def project_config, do: project_config(__MODULE__)
  def project_config(server), do: Agent.get(server, & &1.report.project_config)

  @doc "Returns the consent store path override configured on the loader, if any."
  @spec consent_store(GenServer.server()) :: String.t() | nil
  def consent_store(server \\ __MODULE__) do
    Agent.get(server, & &1.inputs.consent_store)
  catch
    :exit, _loader_not_running -> nil
  end

  @doc """
  The directory a process started because of config runs in, or `nil` when no project's config is in effect.

  It is the canonical root of the project the latest load used: the project that was launched, or the one that was open at the last reload. A hook acts on the project, so a relative path in its command line means "in the project". It must not depend on the directory Minga itself happens to run in, which is the source tree for a source build and whatever the shell was in for a release.
  """
  @spec project_directory() :: String.t() | nil
  @spec project_directory(GenServer.server()) :: String.t() | nil
  def project_directory(server \\ __MODULE__) do
    case project_config(server) do
      {:loaded, root, _files, _left_out} -> if File.dir?(root), do: root
      _none_or_refused -> nil
    end
  catch
    :exit, _loader_not_running -> nil
  end

  @doc "The line for `*Messages*` about project-local configuration, or `nil` when there is nothing to say."
  @spec project_config_message(project_config()) :: String.t() | nil
  def project_config_message(:none), do: nil
  def project_config_message({:loaded, _root, [], []}), do: nil

  def project_config_message({:loaded, root, files, left_out}) do
    folder = Minga.UserPaths.collapse_home(root)

    [loaded_line(folder, root, files), left_out_line(folder, root, left_out)]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end

  def project_config_message({:untrusted, root, :never_trusted}) do
    folder = Minga.UserPaths.collapse_home(root)
    "Project config in #{folder} is not trusted yet. Run :trust to inspect and load it."
  end

  def project_config_message({:untrusted, root, :changed}) do
    folder = Minga.UserPaths.collapse_home(root)

    "Project config in #{folder} changed since you trusted it. Run :trust to inspect and reload it."
  end

  def project_config_message({:refused, root, reason}) do
    folder = Minga.UserPaths.collapse_home(root)

    "Project config in #{folder} not loaded: #{refusal_text(reason, refused_name(reason, folder))}"
  end

  # The folder the rule judged, which is where a link leads, not the link's own name.
  @spec refused_name(project_refusal(), String.t()) :: String.t()
  defp refused_name({kind, path}, _folder)
       when kind in [:too_broad, :not_yours, :writable_by_others, :writable_by_group],
       do: Minga.UserPaths.collapse_home(path)

  defp refused_name(_reason, folder), do: folder

  @spec loaded_line(String.t(), String.t(), [String.t()]) :: String.t() | nil
  defp loaded_line(_folder, _root, []), do: nil

  defp loaded_line(folder, root, files),
    do: "Project config loaded from #{folder}: #{relative_names(files, root)}."

  @spec left_out_line(String.t(), String.t(), [left_out()]) :: String.t() | nil
  defp left_out_line(_folder, _root, []), do: nil

  defp left_out_line(folder, root, left_out) do
    parts =
      Enum.map_join(left_out, "; ", fn {path, reason} ->
        "#{relative_names([path], root)} (#{refusal_text(reason, Path.relative_to(path, root))})"
      end)

    "Not loaded from #{folder}: #{parts}"
  end

  @spec relative_names([String.t()], String.t()) :: String.t()
  defp relative_names(paths, root), do: Enum.map_join(paths, ", ", &Path.relative_to(&1, root))

  # Each refusal says what is wrong and what makes it loadable. The trust rule's own reasons are worded in
  # `Minga.Project.Trust`, in one place for every loader.
  @spec refusal_text(project_refusal() | Trust.code_refusal(), String.t()) :: String.t()
  defp refusal_text(:extensions_need_restart, name),
    do:
      "it declares extensions or has plugins, and those load only when Minga starts. " <>
        "Start Minga in #{name} to use its config."

  defp refusal_text(reason, name), do: Trust.explain(reason, name)

  @spec do_reload(GenServer.server(), :same | {:root, String.t() | nil}, binary() | nil) ::
          reload_outcome()
  defp do_reload(server, target, expected_config_digest) do
    %{report: report, inputs: inputs, startup_project: startup} = state = Agent.get(server, & &1)
    root = target_root(target, inputs.project_root)

    with {:ok, verified_config} <-
           read_verified_config(inputs, expected_config_digest),
         :ok <- check_reload_restart_guards(report, verified_config),
         {:ok, project} <- admit_project(trusted_project(root, inputs), root, startup) do
      # The new root becomes the loader's project only now that the reload is admitted.
      admitted = %{state | inputs: %{inputs | project_root: root}}
      reload_current_extension_generation(server, admitted, project, verified_config)
    else
      {:restart_required, message} ->
        maybe_withdraw_project_despite_restart(server, state, root, message)

      {:error, message} ->
        reject_reload(server, message)

      message when is_binary(message) ->
        reject_reload(server, message)
    end
  end

  @spec check_reload_restart_guards(load_report(), {String.t(), binary()} | nil) ::
          :ok | {:restart_required, String.t()}
  defp check_reload_restart_guards(report, verified_config) do
    case user_module_restart_required(report) ||
           global_declaration_restart_required(report, verified_bytes(verified_config)) do
      nil -> :ok
      message -> {:restart_required, message}
    end
  end

  @spec maybe_withdraw_project_despite_restart(
          GenServer.server(),
          state(),
          String.t() | nil,
          String.t()
        ) :: reload_outcome()
  defp maybe_withdraw_project_despite_restart(
         server,
         %{report: report, inputs: inputs} = state,
         root,
         message
       ) do
    project = trusted_project(root, inputs)

    if withdrawing_loaded_project?(report, project) do
      overrides = build_withdrawal_overrides(report, [])
      admitted = %{state | inputs: %{inputs | project_root: root}}

      reload_current_extension_generation(server, admitted, project, nil, overrides)
      |> merge_pending_restart_outcome(message)
    else
      reject_reload(server, message)
    end
  end

  @spec build_withdrawal_overrides(load_report(), [atom()]) :: withdrawal_overrides()
  defp build_withdrawal_overrides(report, blocking_restarts) do
    %{
      config: {report.config_path, report.admitted_config_bytes},
      gui_settings: {report.gui_settings_path, report.admitted_gui_settings_bytes},
      after_config:
        {Path.join(Path.dirname(report.config_path), "after.exs"), report.admitted_after_bytes},
      declaration_fingerprints: report.extension_declarations_fingerprints,
      modules_fingerprint: report.modules_fingerprint,
      blocking_restarts: blocking_restarts
    }
  end

  @spec merge_pending_restart_outcome(reload_outcome(), String.t()) :: reload_outcome()
  defp merge_pending_restart_outcome({:evaluated, :ok, eval_failure, project_line}, message),
    do: {:evaluated, {:error, message}, eval_failure, project_line}

  defp merge_pending_restart_outcome(
         {:evaluated, {:error, reload_error}, eval_failure, project_line},
         message
       ),
       do:
         {:evaluated, {:error, merge_error_messages([message, reload_error])}, eval_failure,
          project_line}

  defp merge_pending_restart_outcome(other, _message), do: other

  @spec withdrawing_loaded_project?(load_report(), trusted_project()) :: boolean()
  defp withdrawing_loaded_project?(
         %{project_config: {:loaded, loaded_root, _files, _left_out}},
         {:untrusted, loaded_root, _reason}
       ),
       do: true

  defp withdrawing_loaded_project?(
         %{project_config: {:loaded, loaded_root, _files, _left_out}},
         {:ok, %Sources{root: loaded_root, config: :absent, plugins: :absent}}
       ),
       do: true

  defp withdrawing_loaded_project?(_report, _project), do: false

  @spec verified_bytes({String.t(), binary()} | nil) :: binary() | nil
  defp verified_bytes({_path, bytes}) when is_binary(bytes), do: bytes
  defp verified_bytes(nil), do: nil

  @spec target_root(:same | {:root, String.t() | nil}, String.t() | nil) :: String.t() | nil
  defp target_root(:same, current), do: current
  defp target_root({:root, root}, _current), do: root

  # Extensions are admitted once, when the VM starts, for the project it started with.
  # That project must still declare what it declared then, or Minga has to restart.
  # Another project loads on reload only if it declares none and has no plugins.
  # Otherwise its config is left out, and only its config. Nothing of it is compiled.
  @spec admit_project(trusted_project(), String.t() | nil, %{
          root: String.t() | nil,
          declarations: binary(),
          admitted?: boolean()
        }) :: {:ok, trusted_project()} | String.t()
  # Revoking trust (or content changing since approval) must always withdraw project settings,
  # hooks, and extension registrations on reload rather than trapping the project active behind
  # the startup declaration fingerprint fence.
  defp admit_project({:untrusted, _canonical, _reason} = project, _root, _startup),
    do: {:ok, project}

  defp admit_project(
         {:ok, %Sources{config: :absent, plugins: :absent}} = project,
         _root,
         _startup
       ),
       do: {:ok, project}

  defp admit_project(project, root, %{root: startup_root, declarations: admitted, admitted?: true}) do
    if project_identity(project, root) == startup_root,
      do: admit_startup_project(project, admitted),
      else: admit_other_project(project)
  end

  defp admit_project(project, _root, %{admitted?: false}) do
    admit_other_project(project)
  end

  @spec admit_startup_project(trusted_project(), binary()) ::
          {:ok, trusted_project()} | String.t()
  defp admit_startup_project(project, admitted) do
    if declarations_fingerprint(project_declarations(project)) == admitted,
      do: {:ok, project},
      else: "Extension declarations changed; restart Minga before config reload"
  end

  @spec admit_other_project(trusted_project()) :: {:ok, trusted_project()}
  defp admit_other_project(project) do
    # A plugin is an extension too: it would be compiled now and refused afterwards, so it is not started at all.
    if not declares_extensions?(project_declarations(project)) and
         project_plugin_names(project) == [],
       do: {:ok, project},
       else: {:ok, {:error, :extensions_need_restart}}
  end

  # Which project this is, whatever spelling of its path the caller used.
  # A usable project is known by its canonical root, any other by the path as given.
  # The editor's name for the open project can differ from the name Minga was started with (a link, `/tmp`).
  @spec project_identity(trusted_project(), String.t() | nil) :: String.t() | nil
  defp project_identity({:ok, %Sources{root: canonical}}, _root), do: canonical
  defp project_identity({:untrusted, canonical, _reason}, _root), do: canonical
  defp project_identity(_refused_or_none, root), do: root

  # A config file that does not parse declares nothing: evaluating it reports the error and registers nothing.
  # A file whose declarations cannot be read off its source might declare anything, so it counts.
  @spec declares_extensions?([term()]) :: boolean()
  defp declares_extensions?(declarations) do
    Enum.any?(declarations, fn
      {_path, {:invalid_config, _hash}} -> false
      _declaration -> true
    end)
  end

  @spec project_plugin_names(trusted_project()) :: [String.t()]
  defp project_plugin_names({:ok, %Sources{} = sources}), do: Sources.plugin_names(sources)
  defp project_plugin_names(_no_trusted_project), do: []

  @spec reload_current_extension_generation(
          GenServer.server(),
          state(),
          trusted_project(),
          {String.t(), binary()} | nil,
          withdrawal_overrides() | nil
        ) ::
          reload_outcome()
  defp reload_current_extension_generation(
         server,
         state,
         project,
         verified_config,
         withdrawal_overrides \\ nil
       ) do
    changed = ExtSupervisor.pending_artifact_restarts(Minga.Extension.Registry)
    blocking = Enum.reject(changed, &withdrawn_project_extension?(&1, project))

    case blocking do
      [] ->
        reload_with_verified_config(
          server,
          state,
          project,
          verified_config,
          withdrawal_overrides
        )

      names ->
        handle_blocking_restarts(server, state, project, names, withdrawal_overrides)
    end
  end

  @spec handle_blocking_restarts(
          GenServer.server(),
          state(),
          trusted_project(),
          [atom()],
          withdrawal_overrides() | nil
        ) :: reload_outcome()
  defp handle_blocking_restarts(server, state, project, names, withdrawal_overrides) do
    formatted = Enum.map_join(names, ", ", &Atom.to_string/1)
    message = "Extension restart required before config reload: #{formatted}"

    if withdrawing_loaded_project?(state.report, project) do
      overrides = put_blocking_restarts(withdrawal_overrides, state.report, names)

      reload_with_verified_config(server, state, project, nil, overrides)
      |> merge_pending_restart_outcome(message)
    else
      reject_reload(server, message)
    end
  end

  @spec put_blocking_restarts(withdrawal_overrides() | nil, load_report(), [atom()]) ::
          withdrawal_overrides()
  defp put_blocking_restarts(nil, report, names), do: build_withdrawal_overrides(report, names)

  defp put_blocking_restarts(existing, _report, names),
    do: %{existing | blocking_restarts: Enum.uniq(existing.blocking_restarts ++ names)}

  @spec withdrawn_project_extension?(atom(), trusted_project()) :: boolean()
  defp withdrawn_project_extension?(name, {:untrusted, canonical, _reason}),
    do: project_extension?(name, canonical)

  defp withdrawn_project_extension?(
         name,
         {:ok, %Sources{root: canonical, config: :absent, plugins: :absent}}
       ),
       do: project_extension?(name, canonical)

  defp withdrawn_project_extension?(_name, _project), do: false

  @spec project_extension?(atom(), String.t()) :: boolean()
  defp project_extension?(name, canonical) do
    match?(
      {:ok, %{command_visibility: {:project, ^canonical}}},
      ExtRegistry.get(Minga.Extension.Registry, name)
    )
  end

  @spec user_module_restart_required(load_report()) :: String.t() | nil
  defp user_module_restart_required(%{
         config_path: config_path,
         modules_fingerprint: admitted_fingerprint
       }) do
    current_fingerprint = user_modules_fingerprint(Path.dirname(config_path))

    if current_fingerprint == admitted_fingerprint do
      nil
    else
      "User module restart required before config reload"
    end
  end

  @spec global_declaration_restart_required(load_report(), String.t() | nil) :: String.t() | nil
  defp global_declaration_restart_required(
         %{
           config_path: config_path,
           gui_settings_path: gui_settings_path,
           config_eval_failure: failure,
           extension_declarations_fingerprints: {admitted, after_syntax_repair}
         },
         proposed_config_source
       ) do
    {current, current_syntax_repair} =
      extension_declarations_fingerprints(config_path, gui_settings_path, proposed_config_source)

    repair? =
      failure != nil and after_syntax_repair != nil and
        after_syntax_repair in [current, current_syntax_repair]

    if current == admitted or repair?,
      do: nil,
      else: "Extension declarations changed; restart Minga before config reload"
  end

  @typep declaration_fingerprints :: {admitted :: binary(), after_syntax_repair :: binary() | nil}

  # A failed startup parse cannot register anything. Allow repairing that file without changing any declarations in the
  # remaining sources. A newly broken file, a new declaration, and changes to GUI settings or after.exs retain their fence.
  @spec extension_declarations_fingerprints(String.t(), String.t(), String.t() | nil) ::
          declaration_fingerprints()
  defp extension_declarations_fingerprints(
         config_path,
         gui_settings_path,
         proposed_config_source \\ nil
       ) do
    after_path = Path.join(Path.dirname(config_path), "after.exs")

    config =
      if is_binary(proposed_config_source) do
        extension_declarations(config_path, proposed_config_source)
      else
        extension_declarations(config_path)
      end

    other = extension_declarations(gui_settings_path) ++ extension_declarations(after_path)
    fingerprint = declarations_fingerprint(config ++ other)

    case config do
      [{^config_path, {:invalid_config, _hash}}] -> {fingerprint, declarations_fingerprint(other)}
      _valid_or_unreadable -> {fingerprint, nil}
    end
  end

  # A relative `path:` resolves against the file that declares it, which is part of each declaration.
  # The directory the VM runs in plays no part.
  @spec declarations_fingerprint([term()]) :: binary()
  defp declarations_fingerprint(declarations),
    do: :crypto.hash(:sha256, :erlang.term_to_binary(declarations))

  # What a project's own config declares. A project that is refused or absent declares nothing.
  @spec project_declarations(trusted_project()) :: [term()]
  defp project_declarations({:ok, %Sources{config: {:ok, %{path: path, content: content}}}}),
    do: extension_declarations(path, content)

  # A file the load refuses, or a project that is refused or absent, declares nothing.
  defp project_declarations(_no_usable_config), do: []

  @spec extension_declarations(String.t()) :: [term()]
  defp extension_declarations(path) do
    case File.read(path) do
      {:ok, source} -> extension_declarations(path, source)
      {:error, :enoent} -> []
      {:error, reason} -> [{path, {:read_error, reason}}]
    end
  end

  @spec extension_declarations(String.t(), String.t()) :: [term()]
  defp extension_declarations(path, source) do
    case Code.string_to_quoted(source, file: path) do
      {:ok, ast} ->
        declarations =
          ast
          |> Macro.prewalker()
          |> Enum.reduce_while([], fn
            {:extension, _meta, [name, opts]}, acc ->
              collect_extension_declaration(path, name, opts, acc)

            {:extension, _meta, [module]}, acc ->
              collect_extension_declaration(path, module, [], acc)

            {{:., _dot_meta, [_receiver, :extension]}, _meta, [name, opts]}, acc ->
              collect_extension_declaration(path, name, opts, acc)

            {{:., _dot_meta, [_receiver, :extension]}, _meta, [module]}, acc ->
              collect_extension_declaration(path, module, [], acc)

            _node, acc ->
              {:cont, acc}
          end)

        case declarations do
          :dynamic -> [{path, {:dynamic_source_file, :crypto.hash(:sha256, source)}}]
          literals -> Enum.reverse(literals)
        end

      {:error, _reason} ->
        [{path, {:invalid_config, :crypto.hash(:sha256, source)}}]
    end
  end

  @spec collect_extension_declaration(String.t(), Macro.t(), Macro.t(), [term()]) ::
          {:cont, [term()]} | {:halt, :dynamic}
  defp collect_extension_declaration(path, name, opts, declarations) do
    case extension_source_identity(name, opts) do
      {:ok, identity} -> {:cont, [{path, identity} | declarations]}
      :dynamic -> {:halt, :dynamic}
    end
  end

  @spec extension_source_identity(Macro.t(), Macro.t()) :: {:ok, term()} | :dynamic
  defp extension_source_identity(name_ast, opts) do
    if Keyword.keyword?(opts) do
      with {:ok, name} <- extension_name_identity(name_ast) do
        source_identity(name, opts)
      end
    else
      :dynamic
    end
  end

  @spec extension_name_identity(Macro.t()) :: {:ok, term()} | :dynamic
  defp extension_name_identity(name) when is_atom(name), do: {:ok, name}
  defp extension_name_identity({:__aliases__, _meta, parts}), do: {:ok, {:module, parts}}
  defp extension_name_identity(_name), do: :dynamic

  @spec source_identity(term(), keyword()) :: {:ok, term()} | :dynamic
  defp source_identity(name, opts) do
    source_keys = Enum.filter([:path, :git, :hex], &Keyword.has_key?(opts, &1))

    case source_keys do
      [] ->
        {:ok, {:module, name}}

      [:path] ->
        with {:ok, path} <- literal_source_value(Keyword.fetch!(opts, :path)) do
          {:ok, {:path, name, path}}
        end

      [:git] ->
        with {:ok, url} <- literal_source_value(Keyword.fetch!(opts, :git)),
             {:ok, branch} <- literal_source_value(Keyword.get(opts, :branch)),
             {:ok, ref} <- literal_source_value(Keyword.get(opts, :ref)) do
          {:ok, {:git, name, url, branch, ref}}
        end

      [:hex] ->
        with {:ok, package} <- literal_source_value(Keyword.fetch!(opts, :hex)),
             {:ok, version} <- literal_source_value(Keyword.get(opts, :version)),
             {:ok, app} <- literal_source_value(Keyword.get(opts, :app)) do
          {:ok, {:hex, name, package, version, app}}
        end

      _multiple_sources ->
        :dynamic
    end
  end

  @spec literal_source_value(Macro.t()) :: {:ok, term()} | :dynamic
  defp literal_source_value(value)
       when is_binary(value) or is_atom(value) or is_integer(value),
       do: {:ok, value}

  defp literal_source_value(_value), do: :dynamic

  @spec reject_reload(GenServer.server(), String.t()) :: reload_outcome()
  defp reject_reload(server, message) do
    Agent.update(server, fn %{report: report} = state ->
      %{state | report: %{report | load_error: message, semantic_ui_error: nil}}
    end)

    {:rejected, message}
  end

  @spec read_verified_config(inputs(), binary() | nil) ::
          {:ok, {String.t(), binary()} | nil} | {:error, String.t()}
  defp read_verified_config(_inputs, nil), do: {:ok, nil}

  defp read_verified_config(inputs, expected_digest) do
    config_path = resolve_config_path(inputs)

    case File.read(config_path) do
      {:ok, bytes} ->
        if :crypto.hash(:sha256, bytes) == expected_digest do
          {:ok, {config_path, bytes}}
        else
          {:error,
           "Config file #{config_path} changed on disk before reload; refusing to evaluate a different revision."}
        end

      {:error, reason} ->
        {:error, "Could not read #{config_path} to verify reload revision: #{inspect(reason)}"}
    end
  end

  @spec reload_with_verified_config(
          GenServer.server(),
          state(),
          trusted_project(),
          {String.t(), binary()} | nil,
          withdrawal_overrides() | nil
        ) :: reload_outcome()
  defp reload_with_verified_config(
         server,
         state,
         project,
         verified_config,
         withdrawal_overrides
       ) do
    %{inputs: inputs, report: report, publication_host: host} = state
    {generation, :reloading} = command_generation(server)
    publish_generation(server, generation, {:rebuilding, self()})

    # Stop the running extensions first, except busy ones and global extensions with pending restarts during
    # project withdrawal, which keep running and keep their admitted code and contributions in use.
    # If one fails to stop, do not tear down registries or start a new load, because the old extension tree is still
    # partially live and a reset would orphan it. Start again the extensions that did stop, so none is left stopped.
    keep_running = effective_pending_starts([], withdrawal_overrides)

    case stop_extensions_for_reload(inputs.cleanup_callbacks, keep_running) do
      {:ok, busy} ->
        previous_bindings = get_in(report, [:semantic_ui, :commands]) || %{}

        action_commands =
          CommandRegistry.snapshot_panel_commands(CommandRegistry, previous_bindings)

        # Reset all registries to defaults while preserving this VM's admitted user modules.
        options_baseline = maybe_reset_options(inputs.options_server)
        Hooks.reset()
        Advice.reset()
        Keymap.reset(inputs.keymap_server)
        Command.reset_registry()
        ExtRegistry.reset()
        PopupRegistry.clear()
        ModelineSegments.reset_warnings()

        # Reload deliberately ignores startup safe mode so fixed config can be loaded without restarting.
        new_report =
          try do
            load_all(
              inputs,
              false,
              {:reuse, report.loaded_modules, report.modules_errors},
              project,
              report,
              busy,
              verified_config,
              withdrawal_overrides
            )
          after
            maybe_publish_option_changes(inputs.options_server, options_baseline)
          end

        config_error = publish_semantic_ui(host, new_report.semantic_ui)

        batch =
          if is_nil(new_report.semantic_ui) or config_error do
            :ok =
              CommandRegistry.finish_panel_commands(
                action_commands,
                {:restore, admitted_command_project(project)}
              )

            report.semantic_ui
          else
            :ok = CommandRegistry.finish_panel_commands(action_commands, :discard)
            new_report.semantic_ui
          end

        new_report = report_semantic_ui_error(%{new_report | semantic_ui: batch}, config_error)
        Agent.update(server, &%{&1 | report: new_report, inputs: inputs})

        {:evaluated, reload_result(new_report), new_report.config_eval_failure,
         project_config_message(new_report.project_config)}

      {:error, message} ->
        restart_error = maybe_start_all_extensions(inputs, [], pending_installs_now(inputs))

        reject_reload(server, merge_error_messages([message, restart_error]))
    end
  end

  @spec reload_result(load_report()) :: :ok | {:error, String.t()}
  defp reload_result(report) do
    case load_errors(report, reported_load_error(report)) do
      [] -> :ok
      messages -> {:error, Enum.join(messages, "; ")}
    end
  end

  @spec reported_load_error(load_report()) :: String.t() | nil
  defp reported_load_error(report),
    do: merge_error_messages([report.load_error, report.semantic_ui_error])

  @spec load_errors(load_report(), String.t() | nil) :: [String.t()]
  defp load_errors(report, load_error) do
    errors =
      Enum.reject(
        [load_error, report.project_config_error, report.gui_settings_error, report.after_error],
        &is_nil/1
      )

    report.modules_errors ++ errors
  end

  @spec publish_semantic_ui(Publication.t() | nil, semantic_ui_batch() | nil) ::
          String.t() | nil
  defp publish_semantic_ui(nil, _batch), do: nil
  defp publish_semantic_ui(_host, nil), do: nil

  defp publish_semantic_ui(host, %{
         declarations: declarations,
         commands: commands,
         sidebar: sidebar
       }) do
    case Publication.publish_config_ui(host, Map.to_list(declarations), commands, sidebar) do
      :ok -> nil
      # A replacement generation replays the retained declarations after it takes the reload lock.
      {:error, :publication_host_unavailable} -> nil
      {:error, reason} -> "Config semantic UI publication failed: #{inspect(reason)}"
    end
  end

  # ── Private ─────────────────────────────────────────────────────────────────

  # The process dictionary bridges per-loader state into config DSL functions,
  # which run synchronously while `.exs` configs evaluate. Code that calls those
  # helpers from a separate process (e.g., a GenServer started by an extension
  # callback) won't see this dict and will fall back to registered defaults.
  # Extensions are skipped in test mode, so this only affects long-lived runtime
  # callers.
  @spec load_all(
          inputs(),
          boolean(),
          user_module_mode(),
          trusted_project(),
          load_report() | nil,
          [busy_extension()],
          {String.t(), binary()} | nil,
          withdrawal_overrides() | nil
        ) ::
          load_report()
  defp load_all(
         inputs,
         safe_mode?,
         user_module_mode,
         project,
         previous_report \\ nil,
         busy \\ [],
         verified_config \\ nil,
         withdrawal_overrides \\ nil
       )
       when is_boolean(safe_mode?) do
    %{keymap_server: keymap_server, options_server: options_server} = inputs
    previous_failure = if previous_report, do: previous_report.config_eval_failure
    previous_keymap_server = Process.put(:minga_config_keymap, keymap_server)
    previous_options_server = Process.put(:minga_config_options, options_server)
    previous_lsp_settings = Process.put(:minga_config_lsp_settings, %{})
    previous_bound_commands = Process.put(:minga_config_bound_commands, MapSet.new())
    previous_retired_notes = Process.put(:minga_config_retired_notes, [])
    previous_agent_model_stage = Process.put(:minga_config_agent_model_stage, nil)
    previous_semantic_ui = Process.put(@semantic_ui_key, :cleanup)
    previous_sidebar = Process.put(@sidebar_key, %{entries: %{}, replacements: %{}})

    try do
      config_cleanup_error =
        cleanup_source_owned_config_contributions(keymap_server, inputs.cleanup_callbacks)

      Process.put(@semantic_ui_key, {:ok, %{}})

      %{path: config_path, source: config_source} = selected_from_inputs(inputs)
      config_dir = Path.dirname(config_path)

      # 0. Register default popup rules (before user config so overrides work)
      register_default_popup_rules()

      if safe_mode? do
        :ok = install_model_gateways(inputs, [])
        safe_mode_report(config_path, config_dir)
      else
        alias Minga.Telemetry.StartupTimer

        StartupTimer.mark(:config_loader_start)

        # 1. Compile user modules only at OS-process startup. Reload reuses residents.
        {loaded_modules, modules_errors} = resolve_user_modules(config_dir, user_module_mode)
        modules_fingerprint = effective_modules_fingerprint(config_dir, withdrawal_overrides)
        StartupTimer.mark(:config_user_modules)

        # 2. Load user themes (before config eval so `set :theme, :my_custom` works)
        load_user_themes()
        StartupTimer.mark(:config_user_themes)

        # 3. Eval global config
        custom_config? = config_source == :cli

        {effective_config, admitted_config_bytes} =
          resolve_global_config_source(config_path, verified_config, withdrawal_overrides)

        config_eval_failure =
          with_config_source(:config, fn ->
            eval_global_config_with_gateways(
              inputs,
              config_path,
              custom_config?,
              previous_failure,
              effective_config
            )
          end)

        load_error =
          if custom_config? and config_eval_failure == nil and
               not String.ends_with?(config_path, ".exs") do
            "Custom config path does not end in .exs: #{config_path} (file was loaded, but may not be valid Elixir)"
          else
            LoadFailure.message(config_eval_failure)
          end

        StartupTimer.mark(:config_global_eval)

        # 4. Eval project-local config, from the project root the loader was given and only if it is trusted.
        project_file = with_config_source(:project, fn -> eval_project_config(project) end)
        project_mcp = load_project_mcp_json(project)
        StartupTimer.mark(:config_project_eval)

        # 5. Eval generated GUI settings overlay
        gui_settings_path = Path.join(config_dir, "gui_settings.exs")

        {gui_settings_error, admitted_gui_settings_bytes} =
          with_config_source(:gui_settings, fn ->
            eval_overlay(gui_settings_path, withdrawal_overrides, :gui_settings)
          end)

        # 6. Eval after.exs
        after_path = Path.join(config_dir, "after.exs")

        {after_error, admitted_after_bytes} =
          with_config_source(:after, fn ->
            eval_overlay(after_path, withdrawal_overrides, :after_config)
          end)

        # 7. Apply log level from config
        apply_log_level(options_server)

        StartupTimer.mark(:config_after_and_settings)

        # 8. Discover plugins and start extensions after every config source has declared them.
        {project_plugins, plugin_error} =
          discover_and_register_plugins(inputs.config_home, project)

        # A busy extension kept running, so it keeps the declaration it runs with. Whether the config declared it again,
        # declared it differently, or failed before reaching it, the extension start must not see a missing or changed
        # declaration: a missing one would terminate its tree mid-stream.
        restore_busy_declarations(busy)
        {revoked_busy, restorable_busy} = split_revoked_project_busy(busy, project)
        pending_installs = pending_installs_now(inputs)
        skipped_starts = effective_pending_starts(pending_installs, withdrawal_overrides)

        start_all_error =
          unless user_module_mode == :compile and inputs.extension_start == :deferred do
            maybe_start_all_extensions(inputs, restorable_busy, skipped_starts, revoked_busy)
          end

        StartupTimer.mark(:config_extensions_started)

        {semantic_ui, semantic_ui_error} =
          verified_semantic_ui(
            config_eval_failure || project_part_error(project_file) || gui_settings_error ||
              after_error,
            previous_report
          )

        load_errors =
          Enum.reject(
            [
              config_cleanup_error,
              load_error,
              project_part_error(project_mcp),
              plugin_error,
              start_all_error
            ],
            &is_nil/1
          )

        project_config_error = project_part_error(project_file)

        lsp_settings = Process.get(:minga_config_lsp_settings, %{})

        %{
          config_path: config_path,
          load_error: merge_error_messages(load_errors),
          failures:
            Enum.reject(
              load_errors ++
                [semantic_ui_error, project_config_error, gui_settings_error, after_error],
              &is_nil/1
            ),
          config_eval_failure: config_eval_failure,
          migration_notices: migration_notices_found(),
          loaded_modules: loaded_modules,
          modules_errors: modules_errors,
          modules_fingerprint: modules_fingerprint,
          extension_declarations_fingerprints:
            effective_declaration_fingerprints(
              config_path,
              gui_settings_path,
              withdrawal_overrides
            ),
          admitted_config_bytes: admitted_config_bytes,
          admitted_gui_settings_bytes: admitted_gui_settings_bytes,
          admitted_after_bytes: admitted_after_bytes,
          project_config_path: project_part_path(project_file),
          project_config_error: project_config_error,
          project_config:
            project_config(inputs.project_root, project, [
              project_file,
              project_mcp,
              project_plugins
            ]),
          gui_settings_path: gui_settings_path,
          gui_settings_error: gui_settings_error,
          after_error: after_error,
          agent_model_stage: Process.get(:minga_config_agent_model_stage),
          semantic_ui: semantic_ui,
          semantic_ui_error: semantic_ui_error,
          lsp_settings: lsp_settings,
          pending_installs: pending_installs
        }
      end
    after
      restore_pdict(:minga_config_keymap, previous_keymap_server)
      restore_pdict(:minga_config_options, previous_options_server)
      restore_pdict(:minga_config_lsp_settings, previous_lsp_settings)
      restore_pdict(:minga_config_bound_commands, previous_bound_commands)
      restore_pdict(:minga_config_retired_notes, previous_retired_notes)
      restore_pdict(:minga_config_agent_model_stage, previous_agent_model_stage)
      restore_pdict(@semantic_ui_key, previous_semantic_ui)
      restore_pdict(@sidebar_key, previous_sidebar)
    end
  end

  @spec safe_mode_report(String.t(), String.t()) :: load_report()
  defp safe_mode_report(config_path, config_dir) do
    gui_settings_path = Path.join(config_dir, "gui_settings.exs")

    %{
      config_path: config_path,
      load_error: nil,
      failures: [],
      config_eval_failure: nil,
      migration_notices: [],
      loaded_modules: [],
      modules_errors: [],
      modules_fingerprint: user_modules_fingerprint(config_dir),
      extension_declarations_fingerprints:
        extension_declarations_fingerprints(config_path, gui_settings_path),
      admitted_config_bytes: snapshot_file_bytes(config_path),
      admitted_gui_settings_bytes: snapshot_file_bytes(gui_settings_path),
      admitted_after_bytes: snapshot_file_bytes(Path.join(config_dir, "after.exs")),
      project_config_path: nil,
      project_config_error: nil,
      project_config: :none,
      gui_settings_path: gui_settings_path,
      gui_settings_error: nil,
      after_error: nil,
      agent_model_stage: nil,
      semantic_ui: %{
        declarations: %{},
        commands: %{},
        sidebar: %{entries: %{}, replacements: %{}}
      },
      semantic_ui_error: nil,
      lsp_settings: %{},
      pending_installs: []
    }
  end

  @spec verified_semantic_ui(term(), load_report() | nil) ::
          {semantic_ui_batch() | nil, String.t() | nil}
  defp verified_semantic_ui(eval_failure, previous_report) do
    {result, declarations} = Process.get(@semantic_ui_key)

    declaration_error =
      case result do
        :ok -> nil
        {:error, reason} -> "Config semantic UI declaration rejected: #{inspect(reason)}"
      end

    retained? = declaration_error != nil and match?(%{semantic_ui: %{}}, previous_report)

    accepted =
      if is_nil(eval_failure) and not retained? do
        names =
          for {_, entry} <- declarations,
              %{editor_action: name} <- entry.actions,
              is_atom(name) and not is_nil(name),
              into: MapSet.new(),
              do: name

        %{
          declarations: declarations,
          sidebar: Process.get(@sidebar_key),
          commands: CommandRegistry.bind_panel_commands(CommandRegistry, names)
        }
      end

    {accepted, declaration_error}
  end

  # The extension notice, then each retired option in the order the config set it.
  @spec migration_notices_found() :: [String.t()]
  defp migration_notices_found do
    retired = Process.get(:minga_config_retired_notes, []) |> Enum.reverse()

    case extension_migration_notice() do
      nil -> retired
      notice -> [notice | retired]
    end
  end

  @spec extension_migration_notice() :: String.t() | nil
  defp extension_migration_notice do
    bindings = Process.get(:minga_config_bound_commands)

    installs =
      for {name, repo, commands} <- @extracted_extensions,
          Enum.any?(commands, &MapSet.member?(bindings, &1)),
          ExtRegistry.get(name) == :error,
          do: "extension #{inspect(name)}, git: \"https://github.com/getminga/#{repo}\""

    case installs do
      [] ->
        nil

      _ ->
        "Some configured keybindings need optional extensions. Add to config.exs and restart: #{Enum.join(installs, "; ")}"
    end
  end

  # ── Plugin Discovery ──────────────────────────────────────────────────────────

  # Returns what happened to the project's plugin folder, so the report can name it, and the merged errors.
  @spec discover_and_register_plugins(String.t() | nil, trusted_project()) ::
          {project_part(), String.t() | nil}
  defp discover_and_register_plugins(config_home, project) do
    user_errors =
      with_command_visibility(:user, fn ->
        register_plugins_from_dir(user_plugins_dir(config_home))
      end)

    project_plugins = register_project_plugins(project)

    {project_plugins,
     merge_error_messages(user_errors ++ List.wrap(project_part_error(project_plugins)))}
  end

  # A plugin is code Minga loads, so the folder and each plugin in it must be the user's own.
  # Each is resolved to its canonical path first, and that path is what gets registered.
  @spec register_project_plugins(trusted_project()) :: project_part()
  defp register_project_plugins(
         {:ok, %Sources{root: root, plugins: {:ok, %{folder: folder, plugins: plugins}}}}
       ) do
    errors =
      with_command_visibility({:project, root}, fn ->
        Enum.reduce(plugins, [], &register_project_plugin/2)
      end)

    {:loaded, folder, merge_error_messages(errors)}
  end

  defp register_project_plugins({:ok, %Sources{plugins: {:refused, dir, reason}}}),
    do: {:refused, dir, reason}

  defp register_project_plugins(_absent_or_no_trusted_project), do: :absent

  # The canonical root that was examined is what gets registered.
  @spec register_project_plugin(Sources.plugin(), [String.t()]) :: [String.t()]
  defp register_project_plugin({name, {:ok, canonical}}, errors),
    do: register_plugin_entry(canonical, name, errors)

  defp register_project_plugin({name, {:error, reason}}, errors),
    do: ["Plugin #{name} not loaded: #{Trust.explain(reason)}" | errors]

  @spec user_plugins_dir(String.t() | nil) :: String.t()
  defp user_plugins_dir(config_home) do
    Path.join(config_dir(config_home), "plugins")
  end

  # The project root as the trust rule sees it: accepted with its canonical path and the account that must own
  # what is read from it, refused, or absent.
  @typep trusted_project ::
           {:ok, Sources.t()}
           | {:untrusted, String.t(), Consent.untrusted_reason()}
           | {:error, project_refusal()}
           | :none

  # An extension a reload left running because something was using its code, with the leases that showed it and the
  # registry entry it runs with.
  @typep busy_extension :: %{
           extension: atom(),
           leases: [Minga.Extension.CodeLease.summary()] | :retained,
           entry: ExtRegistry.entry()
         }

  # What happened to one project-local file or folder.
  @typep project_part ::
           :absent
           | {:loaded, String.t(), error :: String.t() | nil}
           | {:refused, String.t(), Trust.code_refusal()}

  # `Minga.Project.Sources` examines the root and everything in it once. The load uses what it returns.
  @spec trusted_project(String.t() | nil, inputs()) :: trusted_project()
  defp trusted_project(nil, _inputs), do: :none

  defp trusted_project(root, inputs) when is_binary(root) do
    case Consent.check(root, consent_opts(inputs)) do
      {:ok, _status, %{sources: sources}} -> {:ok, sources}
      {:untrusted, reason, %{sources: %{root: canonical}}} -> {:untrusted, canonical, reason}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec consent_opts(inputs()) :: [Consent.option()]
  defp consent_opts(%{consent_store: nil}), do: []
  defp consent_opts(%{consent_store: store}), do: [store_path: store]

  @spec admitted_command_project(trusted_project()) :: String.t() | nil
  defp admitted_command_project({:ok, %Sources{root: root, config: {:ok, _}}}), do: root
  defp admitted_command_project(_no_project_config), do: nil

  @spec project_config(String.t() | nil, trusted_project(), [project_part()]) :: project_config()
  defp project_config(_root, :none, _parts), do: :none

  defp project_config(_root, {:untrusted, canonical, reason}, _parts),
    do: {:untrusted, canonical, reason}

  defp project_config(root, {:error, reason}, _parts), do: {:refused, root, reason}

  defp project_config(_root, {:ok, %Sources{root: canonical}}, parts) do
    loaded = for {:loaded, path, _error} <- parts, do: path
    left_out = for {:refused, path, reason} <- parts, do: {path, reason}
    {:loaded, canonical, loaded, left_out}
  end

  @spec project_part_path(project_part()) :: String.t() | nil
  defp project_part_path({:loaded, path, _error}), do: path
  defp project_part_path(_absent_or_refused), do: nil

  @spec project_part_error(project_part()) :: String.t() | nil
  defp project_part_error({:loaded, _path, error}), do: error
  defp project_part_error(_absent_or_refused), do: nil

  @spec register_plugins_from_dir(String.t()) :: [String.t()]
  defp register_plugins_from_dir(dir) do
    case File.ls(dir) do
      {:ok, entries} ->
        entries
        |> Enum.sort()
        |> Enum.reduce([], fn entry, errors ->
          plugin_path = Path.join(dir, entry)
          register_plugin_entry(plugin_path, entry, errors)
        end)

      {:error, :enoent} ->
        []

      {:error, reason} ->
        ["Plugin directory #{dir}: #{inspect(reason)}"]
    end
  end

  @plugin_name_pattern ~r/^[a-z][a-z0-9_-]*$/

  @spec register_plugin_entry(String.t(), String.t(), [String.t()]) :: [String.t()]
  defp register_plugin_entry(plugin_path, entry, errors) do
    register_plugin_dir(File.dir?(plugin_path), plugin_path, entry, errors)
  end

  @spec register_plugin_dir(boolean(), String.t(), String.t(), [String.t()]) :: [String.t()]
  defp register_plugin_dir(false, _plugin_path, _entry, errors), do: errors

  defp register_plugin_dir(true, plugin_path, entry, errors) do
    if Regex.match?(@plugin_name_pattern, entry) do
      ExtRegistry.register(String.to_atom(entry), plugin_path, [])
      errors
    else
      ["Plugin directory name must match [a-z][a-z0-9_-]*: #{entry}" | errors]
    end
  end

  @spec with_config_source(atom(), (-> term())) :: term()
  defp with_config_source(source, fun) when is_atom(source) and is_function(fun, 0) do
    previous = Process.put(:minga_config_source, source)

    try do
      visibility = if source == :project, do: :unknown, else: :user
      with_command_visibility(visibility, fun)
    after
      restore_pdict(:minga_config_source, previous)
    end
  end

  @spec with_command_visibility(Command.Registry.visibility(), (-> result)) :: result
        when result: term()
  defp with_command_visibility(visibility, fun) do
    previous = Process.put(:minga_command_visibility, visibility)

    try do
      fun.()
    after
      restore_pdict(:minga_command_visibility, previous)
    end
  end

  @spec restore_pdict(term(), term() | nil) :: term() | nil
  defp restore_pdict(key, nil), do: Process.delete(key)
  defp restore_pdict(key, value), do: Process.put(key, value)

  @spec get_lsp_settings(GenServer.server()) :: %{atom() => map()}
  defp get_lsp_settings(server) do
    Agent.get(server, & &1.report.lsp_settings)
  end

  # Skips the reset if the persisted options_server is no longer alive (anonymous
  # pid that crashed and was never restarted) or never registered. Otherwise
  # `Options.reset_for_reload/1` exits with :noproc, taking the loader Agent down with it.
  @spec maybe_reset_options(options_server()) :: Options.reload_baseline() | nil
  defp maybe_reset_options(server) do
    if options_server_alive?(server) do
      Options.reset_for_reload(server)
    else
      Log.warning(
        :config,
        "Loader.reload: options_server #{inspect(server)} not alive, skipping reset"
      )

      nil
    end
  end

  # Announces the options the reload left at their defaults, such as a `set :mcp_server` line the user removed, so
  # whatever acts on an option sees it change. It runs even when the load raised, because the reset already happened.
  @spec maybe_publish_option_changes(options_server(), Options.reload_baseline() | nil) :: :ok
  defp maybe_publish_option_changes(_server, nil), do: :ok

  defp maybe_publish_option_changes(server, baseline) do
    if options_server_alive?(server), do: Options.publish_reload_changes(server, baseline)
    :ok
  end

  # Starts the declared extensions, then gives each busy one, which kept running through the reload, back the
  # contributions the reload reset, and says why it was not reloaded.
  @spec maybe_start_all_extensions(inputs(), [busy_extension()], [atom()], [busy_extension()]) ::
          String.t() | nil
  defp maybe_start_all_extensions(inputs, busy, pending_installs, revoked_busy \\ []) do
    start_error =
      if extensions_load?(inputs) do
        start_all_extensions(inputs, pending_installs)
      end

    merge_error_messages([
      start_error,
      restore_busy_extensions(busy, inputs.cleanup_callbacks),
      busy_extensions_message(busy),
      withdraw_revoked_busy_extensions(revoked_busy, inputs.cleanup_callbacks)
    ])
  end

  @spec split_revoked_project_busy([busy_extension()], trusted_project()) ::
          {[busy_extension()], [busy_extension()]}
  defp split_revoked_project_busy(busy, {:untrusted, canonical, _reason}),
    do: split_project_busy(busy, canonical)

  defp split_revoked_project_busy(
         busy,
         {:ok, %Sources{root: canonical, config: :absent, plugins: :absent}}
       ),
       do: split_project_busy(busy, canonical)

  defp split_revoked_project_busy(busy, _trusted_or_other), do: {[], busy}

  @spec split_project_busy([busy_extension()], String.t()) ::
          {[busy_extension()], [busy_extension()]}
  defp split_project_busy(busy, canonical) do
    Enum.split_with(busy, fn %{entry: %{command_visibility: visibility}} ->
      visibility == {:project, canonical}
    end)
  end

  @spec withdraw_revoked_busy_extensions(
          [busy_extension()],
          %{atom() => ContributionCleanup.cleanup_fun()} | nil
        ) :: String.t() | nil
  defp withdraw_revoked_busy_extensions([], _cleanup_callbacks), do: nil

  defp withdraw_revoked_busy_extensions(revoked_busy, cleanup_callbacks) do
    opts = cleanup_opts(cleanup_callbacks)

    cleanup_failures =
      Enum.flat_map(revoked_busy, &withdraw_one_revoked_busy_extension(&1, opts))

    names = Enum.map_join(revoked_busy, ", ", &Atom.to_string(&1.extension))

    base =
      "Withdrew commands and contributions for untrusted project extensions (#{names}); " <>
        "running code stays resident until in-flight work finishes."

    case cleanup_failures do
      [] -> base
      failures -> base <> " Cleanup warnings: " <> Enum.join(failures, "; ")
    end
  end

  @spec withdraw_one_revoked_busy_extension(busy_extension(), keyword()) :: [String.t()]
  defp withdraw_one_revoked_busy_extension(%{extension: name}, opts) do
    source = {:extension, name}
    quiesce_error = quiesce_revoked_source(source, name)

    panel_error =
      case ContributionCleanup.finalize_source(
             source,
             :panel_publication,
             Keyword.put(opts, :context, CodeLease.retired_publication(source))
           ) do
        :ok -> []
        {:error, reason} -> ["#{inspect(name)} panel_retire_error=#{inspect(reason)}"]
      end

    unregister_error =
      case ContributionCleanup.unregister_source(source, opts) do
        :ok -> []
        {:error, failures} -> ["#{inspect(name)} cleanup_error=#{inspect(failures)}"]
      end

    quiesce_error ++ panel_error ++ unregister_error
  end

  @spec quiesce_revoked_source(ContributionCleanup.contribution_source(), atom()) :: [String.t()]
  defp quiesce_revoked_source(source, name) do
    case CodeLease.quiesce_source(source) do
      {:ok, _token} -> []
      {:error, {:source_not_active, ^source}} -> []
      {:error, {:source_inactive, ^source}} -> []
      {:error, :not_started} -> []
      {:error, reason} -> ["#{inspect(name)} quiesce_error=#{inspect(reason)}"]
    end
  end

  @spec extensions_load?(inputs()) :: boolean()
  defp extensions_load?(%{load_extensions?: override}) do
    enabled? =
      if is_nil(override), do: Application.get_env(:minga, :load_extensions, true), else: override

    Process.whereis(Minga.Extension.RootSupervisor) != nil and enabled?
  end

  # The split at startup: an extension that is not installed yet does not hold up the first frame. It is left
  # declared but not started, and the background install picks it up once the editor is open. On a reload, what the
  # background install owns decides it (`InstallPlan.reload_pending/2`).
  @spec pending_installs_now(inputs()) :: [atom()]
  defp pending_installs_now(inputs) do
    if extensions_load?(inputs) and
         Application.get_env(:minga, :background_extension_installs, true),
       do: InstallPlan.reload_pending(InstallPlan.missing(ExtRegistry), background_ownership()),
       else: []
  end

  # Not running at startup, before the editor opens; nothing is installing in the background then.
  @spec background_ownership() :: InstallPlan.ownership()
  defp background_ownership do
    BackgroundInstall.ownership()
  catch
    :exit, _not_running -> %{installing: [], installed: []}
  end

  @spec start_all_extensions(inputs(), [atom()]) :: String.t() | nil
  defp start_all_extensions(inputs, pending_installs) do
    publication_opts =
      if inputs.extension_start == :editorless, do: [publication_owner: :editorless], else: []

    case ExtSupervisor.start_all(
           Minga.Extension.Supervisor,
           Minga.Extension.Registry,
           [pending_installs: pending_installs] ++
             publication_opts ++ cleanup_opts(inputs.cleanup_callbacks)
         ) do
      :ok ->
        nil

      {:error, failures} ->
        format_start_failures(failures)
    end
  end

  @spec restore_busy_declarations([busy_extension()]) :: :ok
  defp restore_busy_declarations([]), do: :ok

  defp restore_busy_declarations(busy) do
    ExtRegistry.restore_entries(
      Minga.Extension.Registry,
      Enum.map(busy, &{&1.extension, &1.entry})
    )
  end

  # Busy extensions and retained pending-restart global extensions are left running, and failures to stop any
  # other extension reject the reload.
  @spec stop_extensions_for_reload(
          %{atom() => ContributionCleanup.cleanup_fun()} | nil,
          [atom()]
        ) ::
          {:ok, [busy_extension()]} | {:error, String.t()}
  defp stop_extensions_for_reload(cleanup_callbacks, keep_running) do
    opts =
      cleanup_callbacks
      |> cleanup_opts()
      |> Keyword.put(:keep_running, keep_running)

    case ExtSupervisor.stop_all_unless_busy(
           Minga.Extension.Supervisor,
           Minga.Extension.Registry,
           opts
         ) do
      :ok ->
        {:ok, []}

      {:error, failures} ->
        {retained, failed} = Enum.split_with(failures, &retained_extension_failure?/1)

        # The declaration each retained extension runs with is taken now, before the reload resets the registry.
        busy = collect_retained_extensions(retained)

        stop_failure_result(busy, failed)
    end
  end

  @spec retained_extension_failure?(ExtSupervisor.stop_failure()) :: boolean()
  defp retained_extension_failure?(%{reason: {:extension_busy, _leases}}), do: true
  defp retained_extension_failure?(%{reason: {:extension_retained, _name}}), do: true
  defp retained_extension_failure?(_failure), do: false

  @spec collect_retained_extensions([ExtSupervisor.stop_failure()]) :: [busy_extension()]
  defp collect_retained_extensions(failures) do
    for %{extension: name, reason: reason} <- failures,
        {:ok, entry} <- [ExtRegistry.get(Minga.Extension.Registry, name)] do
      leases =
        case reason do
          {:extension_busy, list} -> list
          {:extension_retained, _name} -> :retained
        end

      %{extension: name, leases: leases, entry: entry}
    end
  end

  @spec stop_failure_result([busy_extension()], [ExtSupervisor.stop_failure()]) ::
          {:ok, [busy_extension()]} | {:error, String.t()}
  defp stop_failure_result(busy, []), do: {:ok, busy}

  defp stop_failure_result(_busy, failed), do: {:error, format_stop_failures(failed)}

  @spec restore_busy_extensions(
          [busy_extension()],
          %{atom() => ContributionCleanup.cleanup_fun()} | nil
        ) :: String.t() | nil
  defp restore_busy_extensions(busy, cleanup_callbacks) do
    opts = cleanup_opts(cleanup_callbacks)

    busy
    |> Enum.flat_map(fn %{extension: name} ->
      case ExtSupervisor.restore_contributions(Minga.Extension.Supervisor, name, opts) do
        :ok -> []
        {:error, reason} -> ["#{inspect(name)} reason=#{inspect(reason)}"]
      end
    end)
    |> case do
      [] ->
        nil

      failures ->
        "Busy extensions kept running without their commands and keybindings: " <>
          Enum.join(failures, "; ")
    end
  end

  # Says which extensions were not reloaded, why in plain words, and how to finish reloading them.
  @spec busy_extensions_message([busy_extension()]) :: String.t() | nil
  defp busy_extensions_message(busy) do
    case Enum.reject(busy, &(&1.leases == :retained)) do
      [] -> nil
      actual_busy -> format_busy_extensions_message(actual_busy)
    end
  end

  @spec format_busy_extensions_message([busy_extension()]) :: String.t()
  defp format_busy_extensions_message(actual_busy) do
    reasons =
      Enum.map_join(actual_busy, " ", fn %{extension: name, leases: leases} ->
        "Extension #{inspect(name)} was not reloaded because it is in use (#{lease_activity(leases)}), " <>
          "so it keeps its previous settings."
      end)

    "#{reasons} The rest of the config was reloaded. " <>
      "To reload #{busy_pronoun(actual_busy)}, wait for that to finish or stop it, then reload config again."
  end

  @spec busy_pronoun([busy_extension()]) :: String.t()
  defp busy_pronoun([_one]), do: "it"
  defp busy_pronoun(_several), do: "them"

  @spec lease_activity([Minga.Extension.CodeLease.summary()]) :: String.t()
  defp lease_activity(leases) do
    leases
    |> Enum.map(&lease_reason_text(&1.reason))
    |> Enum.uniq()
    |> Enum.join(" and ")
  end

  @spec lease_reason_text(Minga.Extension.CodeLease.reason()) :: String.t()
  defp lease_reason_text(:inference_route), do: "a model response is streaming"
  defp lease_reason_text(:hook), do: "an agent hook is running"
  defp lease_reason_text(_reason), do: "its code is running"

  @spec cleanup_source_owned_config_contributions(
          keymap_server(),
          %{atom() => ContributionCleanup.cleanup_fun()} | nil
        ) :: String.t() | nil
  defp cleanup_source_owned_config_contributions(keymap_server, cleanup_callbacks) do
    cleanup_opts = Keyword.merge([keymap: keymap_server], cleanup_opts(cleanup_callbacks))

    case ContributionCleanup.unregister_source(:config, cleanup_opts) do
      :ok ->
        nil

      {:error, failures} ->
        "Config reload cleanup for :config failed: #{format_cleanup_failures(failures)}"
    end
  end

  @spec cleanup_opts(%{atom() => ContributionCleanup.cleanup_fun()} | nil) :: keyword()
  defp cleanup_opts(nil), do: []
  defp cleanup_opts(callbacks) when is_map(callbacks), do: [callbacks: callbacks]

  @spec merge_error_messages([String.t() | nil]) :: String.t() | nil
  defp merge_error_messages(messages) do
    messages
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> nil
      [msg] -> msg
      msgs -> Enum.join(msgs, "; ")
    end
  end

  @spec format_cleanup_failures([map()]) :: String.t()
  defp format_cleanup_failures(failures) do
    Enum.map_join(failures, "; ", &format_cleanup_failure/1)
  end

  @spec format_cleanup_failure(map()) :: String.t()
  defp format_cleanup_failure(%{family: family, source: source, reason: reason}) do
    "#{inspect(family)} source=#{inspect(source)} reason=#{inspect(reason)}"
  end

  @spec format_start_failures([map()]) :: String.t()
  defp format_start_failures(failures) do
    Enum.map_join(failures, "; ", fn %{extension: extension, reason: reason} ->
      "Extension #{inspect(extension)} did not start: #{inspect(reason)}"
    end)
  end

  @spec format_stop_failures([map()]) :: String.t()
  defp format_stop_failures(failures) do
    Enum.map_join(failures, "; ", fn %{extension: extension, reason: reason} ->
      "Extension #{inspect(extension)} did not stop: #{inspect(reason)}"
    end)
  end

  @spec options_server_alive?(options_server()) :: boolean()
  defp options_server_alive?(pid) when is_pid(pid), do: Process.alive?(pid)
  defp options_server_alive?(name) when is_atom(name), do: Process.whereis(name) != nil

  @spec load_user_themes() :: :ok
  defp load_user_themes do
    Minga.Events.broadcast(
      :load_user_themes,
      %Minga.Events.LoadUserThemesEvent{},
      Minga.Events.default_registry()
    )

    :ok
  end

  @spec apply_log_level(options_server()) :: :ok
  defp apply_log_level(options_server) do
    level = Options.get(options_server, :log_level)

    # Only apply the Minga log level if it is more restrictive than what
    # Mix config already set. This prevents the default :info from
    # overriding config/test.exs {:logger, level: :warning}.
    current = Logger.level()

    if Logger.compare_levels(level, current) == :gt do
      Logger.configure(level: level)
    end

    :ok
  rescue
    # The Options ETS table is not registered yet (typically the suite-wide
    # singleton hasn't booted under test). Other failure modes — wrong
    # log_level value, Logger crashes — are real bugs and should propagate.
    ArgumentError -> :ok
  end

  @spec resolve_user_modules(String.t(), user_module_mode()) :: {[module()], [String.t()]}
  defp resolve_user_modules(config_dir, :compile), do: compile_user_modules(config_dir)

  defp resolve_user_modules(_config_dir, {:reuse, loaded_modules, modules_errors}),
    do: {loaded_modules, modules_errors}

  @spec user_modules_fingerprint(String.t()) :: binary()
  defp user_modules_fingerprint(config_dir) do
    modules_dir = Path.join(config_dir, "modules")

    snapshot =
      case File.ls(modules_dir) do
        {:ok, files} ->
          files
          |> Enum.filter(&String.ends_with?(&1, ".ex"))
          |> Enum.sort()
          |> Enum.map(fn file -> {file, File.read(Path.join(modules_dir, file))} end)

        {:error, reason} ->
          {:directory_error, reason}
      end

    :crypto.hash(:sha256, :erlang.term_to_binary(snapshot, [:deterministic]))
  end

  @spec compile_user_modules(String.t()) :: {[module()], [String.t()]}
  defp compile_user_modules(config_dir) do
    modules_dir = Path.join(config_dir, "modules")

    case File.ls(modules_dir) do
      {:ok, files} ->
        compile_module_files(modules_dir, files)

      {:error, :enoent} ->
        {[], []}

      {:error, reason} ->
        msg = "Could not read modules directory #{modules_dir}: #{inspect(reason)}"
        Log.warning(:config, msg)
        {[], [msg]}
    end
  end

  @spec compile_module_files(String.t(), [String.t()]) :: {[module()], [String.t()]}
  defp compile_module_files(modules_dir, files) do
    {rev_mods, rev_errs} =
      files
      |> Enum.filter(&String.ends_with?(&1, ".ex"))
      |> Enum.sort()
      |> Enum.reduce({[], []}, fn file, {rev_mods, rev_errs} ->
        path = Path.join(modules_dir, file)

        case compile_module(path) do
          {:ok, modules} -> {Enum.reverse(modules, rev_mods), rev_errs}
          {:error, msg} -> {rev_mods, [msg | rev_errs]}
        end
      end)

    {Enum.reverse(rev_mods), Enum.reverse(rev_errs)}
  end

  @spec compile_module(String.t()) :: {:ok, [module()]} | {:error, String.t()}
  defp compile_module(path) do
    modules =
      path
      |> Code.compile_file()
      |> Enum.map(&elem(&1, 0))

    {:ok, modules}
  rescue
    e in [SyntaxError, TokenMissingError, CompileError] ->
      msg = "Module compile error in #{path}: #{Exception.message(e)}"
      Log.warning(:config, msg)
      {:error, msg}

    e ->
      msg = "Module error in #{path}: #{Exception.message(e)}"
      Log.warning(:config, msg)
      {:error, msg}
  catch
    kind, reason ->
      msg = "Module error in #{path}: #{inspect(kind)} #{inspect(reason)}"
      Log.warning(:config, msg)
      {:error, msg}
  end

  @spec has_path_override?([config_path_opt()]) :: boolean()
  defp has_path_override?(opts) do
    Enum.any?(
      [:cli_startup_flags, :config_home, :xdg_config_home, :home],
      &Keyword.has_key?(opts, &1)
    )
  end

  @spec fetch_or_resolve_selected_config(GenServer.server(), [config_path_opt()]) ::
          selected_config()
  defp fetch_or_resolve_selected_config(server, opts) do
    case GenServer.whereis(server) do
      nil ->
        resolve_selected_config(opts)

      pid ->
        try do
          {path, inputs} = Agent.get(pid, &{&1.report.config_path, &1.inputs})
          selected = selected_from_inputs(inputs)
          %{selected | path: path, modules_dir: Path.join(Path.dirname(path), "modules")}
        catch
          :exit, _reason -> resolve_selected_config(opts)
        end
    end
  end

  @spec selected_from_inputs(inputs()) :: selected_config()
  defp selected_from_inputs(%{path_opts: path_opts}), do: resolve_selected_config(path_opts)

  @spec resolve_selected_config([config_path_opt()]) :: selected_config()
  defp resolve_selected_config(opts) do
    cli_flags =
      if Keyword.has_key?(opts, :cli_startup_flags),
        do: Keyword.get(opts, :cli_startup_flags),
        else: Application.get_env(:minga, :cli_startup_flags)

    config_home = Keyword.get(opts, :config_home)

    xdg =
      if Keyword.has_key?(opts, :xdg_config_home),
        do: Keyword.get(opts, :xdg_config_home),
        else: System.get_env("XDG_CONFIG_HOME")

    home =
      if Keyword.has_key?(opts, :home),
        do: Keyword.get(opts, :home),
        else: System.user_home()

    minga_dir = resolve_minga_config_dir(config_home, xdg, home)

    case cli_flags do
      %{config_file: path} when is_binary(path) and path != "" ->
        expanded = Path.expand(path)

        %{
          path: expanded,
          source: :cli,
          config_dir: minga_dir,
          modules_dir: Path.join(Path.dirname(expanded), "modules")
        }

      _no_cli_config ->
        {path, source} = resolve_default_config(config_home, xdg, home, minga_dir)

        %{
          path: path,
          source: source,
          config_dir: minga_dir,
          modules_dir: Path.join(Path.dirname(path), "modules")
        }
    end
  end

  @spec resolve_minga_config_dir(String.t() | nil, String.t() | nil, String.t() | nil) ::
          String.t()
  defp resolve_minga_config_dir(config_home, _xdg, _home)
       when is_binary(config_home) and config_home != "",
       do: Path.join(Path.expand(config_home), "minga")

  defp resolve_minga_config_dir(_config_home, xdg, home) when is_binary(xdg) do
    if Path.type(xdg) == :absolute,
      do: Path.join(Path.expand(xdg), "minga"),
      else: resolve_minga_config_dir(nil, nil, home)
  end

  defp resolve_minga_config_dir(_config_home, _xdg, home) when is_binary(home) and home != "",
    do: Path.join([Path.expand(home), ".config", "minga"])

  defp resolve_minga_config_dir(_config_home, _xdg, _home), do: Minga.UserPaths.config_dir!()

  @spec resolve_default_config(String.t() | nil, String.t() | nil, String.t() | nil, String.t()) ::
          {String.t(), config_source_kind()}
  defp resolve_default_config(config_home, _xdg, _home, minga_dir)
       when is_binary(config_home) and config_home != "",
       do: {Path.join(minga_dir, "config.exs"), :config_home}

  defp resolve_default_config(_config_home, xdg, _home, minga_dir) when is_binary(xdg) do
    if Path.type(xdg) == :absolute,
      do: {Path.join(minga_dir, "config.exs"), :xdg},
      else: {Path.join(minga_dir, "config.exs"), :default}
  end

  defp resolve_default_config(_config_home, _xdg, _home, minga_dir),
    do: {Path.join(minga_dir, "config.exs"), :default}

  @spec resolve_config_path(inputs() | String.t() | nil) :: String.t()
  defp resolve_config_path(inputs) when is_map(inputs), do: selected_from_inputs(inputs).path

  defp resolve_config_path(config_home) do
    resolve_selected_config(if(config_home, do: [config_home: config_home], else: [])).path
  end

  @spec default_gui_settings_path(String.t() | nil) :: String.t()
  defp default_gui_settings_path(config_home \\ nil) do
    default_config_path(config_home)
    |> Path.dirname()
    |> Path.join("gui_settings.exs")
  end

  @spec default_config_path(String.t() | nil) :: String.t()
  defp default_config_path(config_home) do
    Path.join(config_dir(config_home), "config.exs")
  end

  @spec config_dir(String.t() | nil) :: String.t()
  defp config_dir(config_home) when is_binary(config_home), do: Path.join(config_home, "minga")
  defp config_dir(nil), do: Minga.UserPaths.config_dir!()

  @spec load_project_mcp_json(trusted_project()) :: project_part()
  defp load_project_mcp_json(
         {:ok, %Sources{mcp: {:ok, %{path: path, content: content}}} = sources}
       ),
       do: {:loaded, path, parse_project_mcp_json(content, path, sources)}

  defp load_project_mcp_json({:ok, %Sources{mcp: {:refused, path, reason}}}),
    do: {:refused, path, reason}

  defp load_project_mcp_json(_absent_or_no_trusted_project), do: :absent

  @spec eval_project_config(trusted_project()) :: project_part()
  defp eval_project_config(
         {:ok, %Sources{config: {:ok, %{path: path, content: content}}} = sources}
       ),
       do: {:loaded, path, eval_project_source(content, path, sources)}

  defp eval_project_config({:ok, %Sources{config: {:refused, path, reason}}}),
    do: {:refused, path, reason}

  defp eval_project_config(_absent_or_no_trusted_project), do: :absent

  # While a project's config is evaluated, an `extension ..., path:` it declares is held to the ownership rule
  # too (`Minga.Config`): the account that must own those sources travels in the process dictionary.
  # The MCP servers and hooks the file adds are processes the project declares. They are picked out afterwards,
  # by comparing the options before and after, and go through `declared_by_project/3`.
  @spec eval_project_source(binary(), String.t(), Sources.t()) :: String.t() | nil
  defp eval_project_source(source, path, %Sources{} = sources) do
    previous = Process.put(:minga_config_owner, {:owner, sources.user_id})

    try do
      options = Process.get(:minga_config_options, Options.default_server())
      servers_before = Options.get(options, :agent_mcp_servers)
      hooks_before = Options.get(options, :agent_hooks)

      error =
        with_command_visibility({:project, sources.root}, fn ->
          eval_config_source(source, path)
        end)

      declared = declared_by_project(options, {servers_before, hooks_before}, sources)
      merge_error_messages([error | declared])
    after
      restore_pdict(:minga_config_owner, previous)
    end
  end

  # An entry that was there before the project's file ran is the user's own. Every other entry is the project's:
  # a server is started from the program `Sources.process/5` returns, in the project root, and a hook runs there.
  @spec declared_by_project(GenServer.server(), {term(), term()}, Sources.t()) :: [String.t()]
  defp declared_by_project(options, {servers_before, hooks_before}, sources) do
    approved_mcp = Sources.approved_config_mcp_identities(sources)

    {servers, refused} =
      options
      |> Options.get(:agent_mcp_servers)
      |> List.wrap()
      |> Enum.map_reduce([], fn server, refused ->
        if server in List.wrap(servers_before),
          do: {server, refused},
          else: project_server_entry(server, sources, approved_mcp, refused)
      end)

    hooks =
      options
      |> Options.get(:agent_hooks)
      |> List.wrap()
      |> Enum.map(fn hook ->
        if hook in List.wrap(hooks_before), do: hook, else: project_hook_entry(hook, sources)
      end)

    [
      set_option_error(options, :agent_mcp_servers, Enum.reject(servers, &is_nil/1)),
      set_option_error(options, :agent_hooks, hooks)
      | Enum.reverse(refused)
    ]
  end

  @spec set_option_error(GenServer.server(), atom(), term()) :: String.t() | nil
  defp set_option_error(options, name, value) do
    if Options.get(options, name) == value do
      nil
    else
      case Options.set(options, name, value) do
        {:ok, _value} -> nil
        {:error, message} -> message
      end
    end
  end

  @spec project_server_entry(term(), Sources.t(), MapSet.t(tuple()), [String.t()]) ::
          {map() | nil, [String.t()]}
  defp project_server_entry(server, sources, approved_mcp, refused) do
    with {:ok, %MingaAgent.MCP.ServerConfig{} = config} <-
           MingaAgent.MCP.ServerConfig.normalize(server),
         {:ok, started} <- project_server(config, sources),
         :ok <- verify_approved_config_mcp(started, approved_mcp) do
      {Map.from_struct(started), refused}
    else
      {:error, reason} when is_binary(reason) -> {nil, [reason | refused]}
      _not_a_server -> {nil, ["MCP server entry not loaded: #{inspect(server)}" | refused]}
    end
  end

  @spec verify_approved_config_mcp(MingaAgent.MCP.ServerConfig.t(), MapSet.t(tuple())) ::
          :ok | {:error, String.t()}
  defp verify_approved_config_mcp(%MingaAgent.MCP.ServerConfig{} = server, approved_mcp) do
    identity =
      {server.name, server.command, server.args, Enum.sort(server.env), server.cwd,
       server.executable_digest}

    if MapSet.member?(approved_mcp, identity) do
      :ok
    else
      {:error,
       "MCP server #{server.name} not loaded: declaration could not be matched to approved project trust inspection."}
    end
  end

  @spec project_server(MingaAgent.MCP.ServerConfig.t(), Sources.t(), {[map()], [String.t()]}) ::
          {[map()], [String.t()]}
  defp project_server(server, sources, {started, refused}) do
    case project_server(server, sources) do
      {:ok, server} -> {[Map.from_struct(server) | started], refused}
      {:error, message} -> {started, [message | refused]}
    end
  end

  # The program and the working directory come from the owner, never from the project's own data.
  @spec project_server(MingaAgent.MCP.ServerConfig.t(), Sources.t()) ::
          {:ok, MingaAgent.MCP.ServerConfig.t()} | {:error, String.t()}
  defp project_server(%MingaAgent.MCP.ServerConfig{} = server, %Sources{} = sources) do
    with {:ok, process} <- Sources.process(sources, server.command, server.args, server.env),
         {:ok, digest} <-
           Sources.executable_digest(process.executable, sources.user_id, root: process.cwd) do
      {:ok,
       server
       |> MingaAgent.MCP.ServerConfig.started_from(process.executable, process.cwd)
       |> MingaAgent.MCP.ServerConfig.with_executable_digest(digest)}
    else
      {:error, reason} ->
        {:error, "MCP server #{server.name} not loaded: #{Trust.explain(reason)}"}
    end
  end

  # A hook is one shell line that Minga's own hook runner starts, so there is no program of the project's to
  # judge. What Minga decides is where it runs: in the project root.
  @spec project_hook_entry(term(), Sources.t()) :: term()
  defp project_hook_entry(hook, %Sources{root: root}) when is_map(hook),
    do: hook |> Map.delete("cwd") |> Map.put(:cwd, root)

  defp project_hook_entry(hook, %Sources{root: root}) when is_list(hook) do
    if Keyword.keyword?(hook), do: Keyword.put(hook, :cwd, root), else: hook
  end

  defp project_hook_entry(hook, _sources), do: hook

  @spec parse_project_mcp_json(binary(), String.t(), Sources.t()) :: String.t() | nil
  defp parse_project_mcp_json(content, path, sources) do
    case JSON.decode(content) do
      {:ok, decoded} -> register_project_mcp_servers(decoded, sources)
      {:error, reason} -> "#{path}: invalid JSON: #{inspect(reason)}"
    end
  end

  @spec register_project_mcp_servers(term(), Sources.t()) :: String.t() | nil
  defp register_project_mcp_servers(%{"mcpServers" => servers}, sources) when is_map(servers) do
    case normalize_project_mcp_server_entries(servers) do
      {:ok, entries} -> append_project_mcp_servers(entries, sources)
      {:error, reason} -> reason
    end
  end

  defp register_project_mcp_servers(%{"servers" => servers}, sources) when is_list(servers),
    do: append_project_mcp_servers(servers, sources)

  defp register_project_mcp_servers(servers, sources) when is_list(servers),
    do: append_project_mcp_servers(servers, sources)

  defp register_project_mcp_servers(_decoded, _sources) do
    ".minga/mcp.json must contain a mcpServers object, servers list, or server list"
  end

  @spec normalize_project_mcp_server_entries(map()) :: {:ok, [map()]} | {:error, String.t()}
  defp normalize_project_mcp_server_entries(servers) when is_map(servers) do
    Enum.reduce_while(servers, {:ok, []}, fn {name, config}, {:ok, acc} ->
      if is_map(config) do
        {:cont, {:ok, [Map.put(config, "name", name) | acc]}}
      else
        {:halt,
         {:error, ".minga/mcp.json mcpServers.#{name} must be a map, got: #{inspect(config)}"}}
      end
    end)
    |> case do
      {:ok, entries} -> {:ok, Enum.reverse(entries)}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec append_project_mcp_servers([map()], Sources.t()) :: String.t() | nil
  defp append_project_mcp_servers(servers, sources) do
    case MingaAgent.MCP.ServerConfig.normalize_list(servers) do
      {:ok, normalized} ->
        {started, refused} =
          Enum.reduce(Enum.reverse(normalized), {[], []}, &project_server(&1, sources, &2))

        options = Process.get(:minga_config_options, Options.default_server())
        existing = Options.get(options, :agent_mcp_servers)

        case Options.set(options, :agent_mcp_servers, existing ++ started) do
          {:ok, _servers} -> merge_error_messages(refused)
          {:error, message} -> merge_error_messages([message | refused])
        end

      {:error, reason} ->
        reason
    end
  end

  @spec default_gateway_registry(GenServer.name()) :: GenServer.server() | nil
  defp default_gateway_registry(__MODULE__), do: MingaAgent.InferenceRouteRegistry
  defp default_gateway_registry(_isolated_loader), do: nil

  @spec install_model_gateways(inputs(), [MingaAgent.ModelGateway.t()]) :: :ok
  defp install_model_gateways(%{gateway_registry: nil}, _gateways), do: :ok

  defp install_model_gateways(%{gateway_registry: registry, config_home: home}, gateways),
    do: MingaAgent.ModelGateway.install(registry, gateways, config_dir: home)

  @spec eval_global_config_with_gateways(
          inputs(),
          String.t(),
          boolean(),
          LoadFailure.t() | nil,
          config_snapshot() | nil
        ) ::
          LoadFailure.t() | nil
  defp eval_global_config_with_gateways(
         inputs,
         path,
         custom?,
         previous_failure,
         verified_config
       ) do
    previous = Process.put(:minga_config_model_gateways, %{})

    try do
      failure = eval_global_config(path, custom?, previous_failure, verified_config)
      gateways = if failure, do: [], else: Map.values(Process.get(:minga_config_model_gateways))
      :ok = install_model_gateways(inputs, gateways)
      failure
    after
      restore_pdict(:minga_config_model_gateways, previous)
    end
  end

  @spec eval_global_config(
          String.t(),
          boolean(),
          LoadFailure.t() | nil,
          config_snapshot() | nil
        ) :: LoadFailure.t() | nil
  defp eval_global_config(path, _custom?, _previous_failure, {path, :absent}), do: nil

  defp eval_global_config(path, _custom?, _previous_failure, {path, bytes})
       when is_binary(bytes) do
    instrumented = instrument_managed_block(bytes)
    eval_config(path, fn -> Code.eval_string(instrumented, [], file: path) end)
  end

  defp eval_global_config(path, custom?, previous_failure, _verified) do
    cond do
      File.exists?(path) ->
        eval_config_file_with_managed_markers(path)

      custom? or previous_failure != nil ->
        name = if custom?, do: "Custom config", else: "Config"

        LoadFailure.new(
          path,
          "#{name} not found: #{path} (using defaults)",
          nil,
          "File not found. Minga uses defaults."
        )

      true ->
        nil
    end
  end

  @spec eval_config_file_with_managed_markers(String.t()) :: LoadFailure.t() | nil
  defp eval_config_file_with_managed_markers(path) do
    case File.read(path) do
      {:ok, bytes} -> eval_config_bytes_or_file(path, bytes)
      {:error, _reason} -> eval_config_file(path)
    end
  end

  @spec eval_config_bytes_or_file(String.t(), binary()) :: LoadFailure.t() | nil
  defp eval_config_bytes_or_file(path, bytes) do
    if String.valid?(bytes) do
      instrumented = instrument_managed_block(bytes)
      eval_config(path, fn -> Code.eval_string(instrumented, [], file: path) end)
    else
      eval_config_file(path)
    end
  end

  # Wraps the wizard's managed block comment markers with runtime enter/exit calls
  # preserving exact line numbers and lexical variable scope.
  @spec instrument_managed_block(binary()) :: binary()
  defp instrument_managed_block(bytes) do
    with {:ok, _ast, comments} <- Code.string_to_quoted_with_comments(bytes, columns: true),
         {:ok, begin_line, end_line} <- find_managed_marker_lines(comments) do
      lines = String.split(bytes, "\n", trim: false)
      begin_target = resolve_marker_line(lines, begin_line, end_line, :enter)
      end_target = resolve_marker_line(lines, end_line, length(lines) + 1, :exit)

      candidate =
        lines
        |> Enum.with_index(1)
        |> Enum.map_join("\n", &instrument_marker_line(&1, begin_target, end_target))

      case Code.string_to_quoted(candidate) do
        {:ok, _ast} -> candidate
        {:error, _reason} -> bytes
      end
    else
      _no_block_or_invalid -> bytes
    end
  end

  @spec resolve_marker_line([String.t()], pos_integer(), pos_integer(), :enter | :exit) ::
          {pos_integer(), :replace_comment | :prefix_code} | nil
  defp resolve_marker_line(lines, marker_line, limit_line, _kind) do
    if previous_line_continues?(lines, marker_line) do
      first_code_line_after(lines, marker_line + 1, limit_line)
    else
      {marker_line, :replace_comment}
    end
  end

  @spec previous_line_continues?([String.t()], pos_integer()) :: boolean()
  defp previous_line_continues?(_lines, line_num) when line_num <= 1, do: false

  defp previous_line_continues?(lines, line_num) do
    prev = Enum.at(lines, line_num - 2, "")
    String.ends_with?(String.trim_trailing(prev, " \t\r"), "\\")
  end

  @spec first_code_line_after([String.t()], pos_integer(), pos_integer()) ::
          {pos_integer(), :prefix_code} | nil
  defp first_code_line_after(_lines, current, limit) when current >= limit, do: nil

  defp first_code_line_after(lines, current, limit) do
    line = Enum.at(lines, current - 1, "")
    trimmed = String.trim(line)

    if trimmed == "" or String.starts_with?(trimmed, "#") do
      first_code_line_after(lines, current + 1, limit)
    else
      {current, :prefix_code}
    end
  end

  @spec instrument_marker_line(
          {String.t(), pos_integer()},
          {pos_integer(), :replace_comment | :prefix_code} | nil,
          {pos_integer(), :replace_comment | :prefix_code} | nil
        ) :: String.t()
  defp instrument_marker_line({line, num}, {num, :replace_comment}, _end_target),
    do: "Elixir.Minga.Config.Loader.enter_managed_block() " <> String.trim_leading(line)

  defp instrument_marker_line({line, num}, {num, :prefix_code}, _end_target),
    do: "Elixir.Minga.Config.Loader.enter_managed_block(); " <> String.trim_leading(line)

  defp instrument_marker_line({line, num}, _begin_target, {num, :replace_comment}),
    do: "Elixir.Minga.Config.Loader.exit_managed_block() " <> String.trim_leading(line)

  defp instrument_marker_line({line, num}, _begin_target, {num, :prefix_code}),
    do: "Elixir.Minga.Config.Loader.exit_managed_block(); " <> String.trim_leading(line)

  defp instrument_marker_line({line, _num}, _begin_target, _end_target), do: line

  @spec find_managed_marker_lines([map()]) :: {:ok, pos_integer(), pos_integer()} | :error
  defp find_managed_marker_lines(comments) do
    begins =
      for %{line: line, text: text} <- comments,
          String.starts_with?(text, "# BEGIN minga onboarding"),
          do: line

    ends =
      for %{line: line, text: text} <- comments,
          String.trim(text) == "# END minga onboarding",
          do: line

    case {begins, ends} do
      {[b], [e]} when b < e -> {:ok, b, e}
      _other -> :error
    end
  end

  @spec resolve_global_config_source(
          String.t(),
          {String.t(), binary()} | nil,
          withdrawal_overrides() | nil
        ) :: {config_snapshot() | nil, snapshot_content()}
  defp resolve_global_config_source(_config_path, _verified, %{config: cfg_snapshot}),
    do: {cfg_snapshot, elem(cfg_snapshot, 1)}

  defp resolve_global_config_source(config_path, {config_path, bytes}, nil)
       when is_binary(bytes),
       do: {{config_path, bytes}, bytes}

  defp resolve_global_config_source(config_path, _verified, nil) do
    case snapshot_file_bytes(config_path) do
      bytes when is_binary(bytes) -> {{config_path, bytes}, bytes}
      :absent -> {nil, :absent}
    end
  end

  @spec eval_overlay(String.t(), withdrawal_overrides() | nil, :gui_settings | :after_config) ::
          {String.t() | nil, snapshot_content()}
  defp eval_overlay(path, %{} = overrides, key) do
    case Map.fetch!(overrides, key) do
      {^path, :absent} ->
        {nil, :absent}

      {^path, bytes} when is_binary(bytes) ->
        {LoadFailure.message(eval_config_bytes_or_file(path, bytes)), bytes}
    end
  end

  defp eval_overlay(path, nil, _key) do
    case snapshot_file_bytes(path) do
      bytes when is_binary(bytes) ->
        {LoadFailure.message(eval_config_bytes_or_file(path, bytes)), bytes}

      :absent ->
        {nil, :absent}
    end
  end

  @spec effective_declaration_fingerprints(
          String.t(),
          String.t(),
          withdrawal_overrides() | nil
        ) :: declaration_fingerprints()
  defp effective_declaration_fingerprints(_config_path, _gui_path, %{
         declaration_fingerprints: fps
       }),
       do: fps

  defp effective_declaration_fingerprints(config_path, gui_path, nil),
    do: extension_declarations_fingerprints(config_path, gui_path)

  @spec effective_modules_fingerprint(String.t(), withdrawal_overrides() | nil) :: binary()
  defp effective_modules_fingerprint(_config_dir, %{modules_fingerprint: fp}), do: fp
  defp effective_modules_fingerprint(config_dir, nil), do: user_modules_fingerprint(config_dir)

  @spec effective_pending_starts([atom()], withdrawal_overrides() | nil) :: [atom()]
  defp effective_pending_starts(pending_installs, %{blocking_restarts: blocking}),
    do: Enum.uniq(pending_installs ++ blocking)

  defp effective_pending_starts(pending_installs, nil), do: pending_installs

  @spec snapshot_file_bytes(String.t()) :: snapshot_content()
  defp snapshot_file_bytes(path) do
    case File.read(path) do
      {:ok, bytes} -> bytes
      {:error, _reason} -> :absent
    end
  end

  @spec register_default_popup_rules() :: :ok
  defp register_default_popup_rules do
    alias Minga.Popup.Rule

    PopupRegistry.init()

    defaults = [
      Rule.new("*Warnings*", side: :bottom, size: {:percent, 30}, focus: false),
      Rule.new("*Messages*", side: :bottom, size: {:percent, 25}, focus: false, auto_close: true),
      Rule.new("*Help*", side: :bottom, size: {:percent, 40}, focus: true),
      Rule.new("*Comparison*", side: :bottom, size: {:percent, 40}, focus: true)
    ]

    Enum.each(defaults, &PopupRegistry.register/1)
    :ok
  end

  @spec eval_config_file(String.t()) :: LoadFailure.t() | nil
  defp eval_config_file(path), do: eval_config(path, fn -> Code.eval_file(path) end)

  # Evaluates content that was already read, under the name of the file it came from.
  @spec eval_config_source(binary(), String.t()) :: String.t() | nil
  defp eval_config_source(source, path) do
    LoadFailure.message(eval_config(path, fn -> Code.eval_string(source, [], file: path) end))
  end

  @spec eval_config(String.t(), (-> term())) :: LoadFailure.t() | nil
  defp eval_config(path, evaluate) do
    # A relative `extension ..., path:` in this file resolves against the file's own folder (`Minga.Config`).
    previous = Process.put(:minga_config_file, path)

    try do
      evaluate.()
      nil
    after
      restore_pdict(:minga_config_file, previous)
    end
  rescue
    e in [SyntaxError, TokenMissingError, CompileError] ->
      detail = Exception.message(e)
      msg = "Config syntax error in #{path}: #{detail}"
      {file, line} = config_error_location(path, e, __STACKTRACE__)
      LoadFailure.new(file, msg, line, e.description)

    e ->
      detail = Exception.message(e)
      msg = "Config error in #{path}: #{detail}"
      {file, line} = config_error_location(path, e, __STACKTRACE__)
      LoadFailure.new(file, msg, line, detail)
  catch
    kind, reason ->
      detail = "#{inspect(kind)} #{inspect(reason)}"
      msg = "Config error in #{path}: #{detail}"
      {file, line} = config_stack_location(path, __STACKTRACE__)
      LoadFailure.new(file, msg, line, detail)
  end

  @spec config_error_location(String.t(), Exception.t(), Exception.stacktrace()) ::
          {String.t(), pos_integer() | nil}
  defp config_error_location(_path, %{file: file, line: line}, _trace)
       when (is_binary(file) or is_list(file)) and is_integer(line) and line > 0,
       do: {to_string(file), line}

  defp config_error_location(path, _exception, trace), do: config_stack_location(path, trace)

  @spec config_stack_location(String.t(), Exception.stacktrace()) ::
          {String.t(), pos_integer() | nil}
  defp config_stack_location(path, trace) do
    entry = Path.expand(path)

    # The compiler marks each evaluated file separately from the functions it called.
    evaluated =
      for {:elixir_compiler, :__FILE__, 1, location} <- trace,
          file when is_binary(file) or is_list(file) <- [location[:file]],
          source = to_string(file),
          Path.type(source) == :absolute,
          do: Path.expand(source)

    sources = [entry | evaluated]

    Enum.find_value(trace, {entry, nil}, fn {module, _function, _arity, location} ->
      config_script_location(sources, module, location[:file], location[:line])
    end)
  end

  @spec config_script_location([String.t()], module(), term(), term()) ::
          {String.t(), pos_integer()} | nil
  defp config_script_location(sources, module, file, line)
       when (is_binary(file) or is_list(file)) and is_integer(line) and line > 0 do
    source = to_string(file)
    path = Path.expand(source)

    # An evaluated helper can outlive its evaluation frame, but has no installed BEAM file.
    if path in sources or
         (Path.type(source) == :absolute and :code.is_loaded(module) == {:file, []}),
       do: {path, line}
  end

  defp config_script_location(_sources, _module, _file, _line), do: nil
end
