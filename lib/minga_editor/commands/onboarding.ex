defmodule MingaEditor.Commands.Onboarding do
  @moduledoc """
  Orchestrates the `Servus.` onboarding wizard lifecycle (#6085, #6172).

  Handles strict first-run gating, `:setup` opening with managed-block hydration and pre-wizard rollback snapshots, live in-memory previews, Step 3 AI plugins/CLI detection, Apple Intelligence default-model preference, serialized ChatGPT OAuth via `OAuthOwner`, immediate Direct API key saves/removals (`credentials.json`), new-name-only company gateway verification without premature credential storage, and Finish execution through `MingaEditor.Onboarding.FinishRunner`.
  """

  use MingaEditor.Commands.Provider

  alias Minga.Config.Loader
  alias Minga.Config.OnboardingExtensions
  alias Minga.Config.OnboardingWriter
  alias Minga.Config.Options
  alias Minga.Config.Writer
  alias Minga.Project
  alias Minga.RenderModel.UI.Onboarding.FinishResult
  alias MingaAgent.Credentials
  alias MingaAgent.Credentials.Secret
  alias MingaAgent.InferenceRouteRegistry
  alias MingaAgent.ModelGateway
  alias MingaAgent.OAuth
  alias MingaAgent.OAuth.Flow, as: OAuthFlow
  alias MingaAgent.OAuth.PendingFlow
  alias MingaAgent.Providers.Apple
  alias MingaEditor.AgentLifecycle
  alias MingaEditor.Commands.BufferManagement
  alias MingaEditor.Commands.Launchpad, as: LaunchpadCommands
  alias MingaEditor.Commands.Onboarding.Extras, as: ExtrasCommands
  alias MingaEditor.Commands.Onboarding.Integrations, as: IntegrationsCommands
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Effects.OnboardingSave
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Onboarding.FinishRunner
  alias MingaEditor.Onboarding.OAuthOwner
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.Startup
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Appearance
  alias MingaEditor.State.Interaction
  alias MingaEditor.State.Launchpad
  alias MingaEditor.State.Onboarding
  alias MingaEditor.UI.Theme

  @type state :: EditorState.t()

  command(:open_setup, "Open setup guide", requires_buffer: false)

  @doc "Runs a registered onboarding command."
  @spec execute(state(), :open_setup) :: state()
  def execute(%EditorState{} = state, :open_setup), do: open(state, origin: :setup)

  @doc "Opens the onboarding wizard if none is blocked by a conflict or quit prompt."
  @spec open(state(), keyword()) :: state()
  def open(%EditorState{} = state, opts \\ []) do
    case current_onboarding(state) do
      %Onboarding{} = existing ->
        cond do
          Onboarding.finish_running?(existing) or is_reference(existing.finish_ref) ->
            state

          existing.oauth_status == :waiting ->
            state

          true ->
            teardown_oauth(existing)
            open_fresh(state, opts)
        end

      nil ->
        open_fresh(state, opts)
    end
  end

  @spec open_fresh(state(), keyword()) :: state()
  defp open_fresh(%EditorState{} = state, opts) do
    origin = Keyword.get(opts, :origin, :setup)
    platform = Keyword.get(opts, :platform, state.frontend.capabilities.platform)
    config_path = Keyword.get_lazy(opts, :config_path, &resolved_config_path/0)
    gui_settings_path = Keyword.get_lazy(opts, :gui_settings_path, &resolved_gui_settings_path/0)
    available_fonts = Keyword.get(opts, :available_fonts, [])
    cred_opts = Keyword.get(opts, :credential_opts, [])
    route_registry = Keyword.get(opts, :route_registry, InferenceRouteRegistry)
    oauth_path = Keyword.get_lazy(opts, :oauth_path, &Credentials.oauth_path/0)
    oauth_owner = Keyword.get(opts, :oauth_owner)
    loader_server = Keyword.get(opts, :loader_server, Loader)

    project_config_path =
      Keyword.get_lazy(opts, :project_config_path, fn ->
        active_project_config_path(loader_server)
      end)

    snapshot = capture_snapshot(state)
    hydrated = OnboardingWriter.hydrate_file(config_path)

    existing_gateways =
      OnboardingWriter.occupied_gateway_names(
        config_path: config_path,
        gui_settings_path: gui_settings_path,
        route_registry: route_registry,
        credential_opts: cred_opts
      )

    saved_api_keys =
      Credentials.saved_api_key_summaries(cred_opts)
      |> Enum.map(fn {provider_id, masked} ->
        %Minga.RenderModel.UI.Onboarding.SavedApiKey{
          provider_id: provider_id,
          provider_label: api_key_provider_label(provider_id),
          masked_value: masked
        }
      end)

    oauth_signed_in? = oauth_signed_in?(oauth_path)

    external_agent_model =
      case Keyword.fetch(opts, :external_agent_model) do
        {:ok, explicit} ->
          explicit

        :error ->
          resolve_external_agent_model(
            loader_server,
            config_path,
            gui_settings_path,
            project_config_path,
            hydrated,
            snapshot
          )
      end

    onboarding_opts =
      [
        origin: origin,
        platform: platform,
        config_path: config_path,
        gui_settings_path: gui_settings_path,
        rollback_snapshot: snapshot,
        available_fonts: available_fonts,
        hydrated: hydrated,
        existing_gateway_names: existing_gateways,
        saved_api_keys: saved_api_keys,
        oauth_signed_in?: oauth_signed_in?,
        oauth_owner: oauth_owner,
        project_config_path: project_config_path,
        external_agent_model: external_agent_model
      ]
      |> maybe_put_opt(opts, :steps)
      |> maybe_put_opt(opts, :remote_hosts)

    onboarding = Onboarding.new(onboarding_opts)

    case ModalWorkflow.open_result(state, {:onboarding, onboarding}) do
      {:ok, opened} ->
        opened =
          if onboarding.font_family != snapshot.font_family or onboarding.custom_font_selected? do
            preview_font(opened, onboarding, [:font_family])
          else
            opened
          end

        maybe_start_open_probes(opened, onboarding, opts)

      {:error, :modal_busy} ->
        state
    end
  end

  @spec maybe_start_open_probes(state(), Onboarding.t(), keyword()) :: state()
  defp maybe_start_open_probes(state, onboarding, opts) do
    if Keyword.get(opts, :probe_async?, true) do
      state
      |> maybe_probe_ai(onboarding.steps, opts)
      |> maybe_probe_integrations(onboarding.steps, opts)
      |> maybe_probe_extras(onboarding.steps, opts)
    else
      state
    end
  end

  @spec maybe_probe_ai(state(), [atom()], keyword()) :: state()
  defp maybe_probe_ai(state, steps, opts) do
    if :ai in steps, do: state |> start_cli_probe(opts) |> start_apple_probe(opts), else: state
  end

  @spec maybe_probe_integrations(state(), [atom()], keyword()) :: state()
  defp maybe_probe_integrations(state, steps, opts) do
    if :integrations in steps, do: start_mcp_probe(state, opts), else: state
  end

  @spec maybe_probe_extras(state(), [atom()], keyword()) :: state()
  defp maybe_probe_extras(state, steps, opts) do
    if :extras in steps,
      do: state |> start_cli_installer_probe(opts) |> start_sandbox_probe(opts),
      else: state
  end

  @doc """
  Opens first-run onboarding ONLY when all four strict conditions hold:
  GUI launch (not headless/TUI/Storyboard/driver), no CLI file/dir arg, neither `config.exs` nor `gui_settings.exs` exists at `Minga.Config.Loader` paths, and no known projects or saved sessions exist.
  """
  @spec maybe_open_first_run(state(), keyword()) :: state()
  def maybe_open_first_run(%EditorState{} = state, opts \\ []) do
    facts = build_first_run_facts(state, opts)

    if state.workspace.buffers.active == nil and state.workspace.buffers.list == [] and
         Onboarding.should_auto_open?(facts) do
      open(state,
        origin: :first_run,
        config_path: facts.config_path,
        gui_settings_path: facts.gui_settings_path,
        available_fonts: Keyword.get(opts, :available_fonts, [])
      )
    else
      state
    end
  end

  @doc "Builds the explicit facts map evaluated by `MingaEditor.State.Onboarding.should_auto_open?/1`."
  @spec build_first_run_facts(state(), keyword()) :: Onboarding.first_run_facts()
  def build_first_run_facts(%EditorState{} = state, opts \\ []) do
    infer? =
      Keyword.get_lazy(opts, :infer_startup, fn ->
        Application.get_env(:minga, :infer_startup_project_root, true)
      end)

    startup_file =
      Keyword.get_lazy(opts, :startup_file, fn ->
        if infer?, do: Minga.CLI.startup_file()
      end)

    startup_directory =
      Keyword.get_lazy(opts, :startup_directory, fn ->
        if infer?, do: Minga.CLI.startup_directory()
      end)

    config_path = Keyword.get_lazy(opts, :config_path, &resolved_config_path/0)
    gui_settings_path = Keyword.get_lazy(opts, :gui_settings_path, &resolved_gui_settings_path/0)
    known_projects = Keyword.get_lazy(opts, :known_projects, fn -> safe_known_projects(state) end)
    session_dir = Keyword.get_lazy(opts, :session_dir, &resolved_session_dir/0)

    storyboard? =
      Keyword.get_lazy(opts, :storyboard?, fn ->
        state.session.storyboard? or Application.get_env(:minga, :storyboard, false)
      end)

    env_fn = Keyword.get(opts, :env_fn, &System.get_env/1)

    driver? =
      Keyword.get_lazy(opts, :driver?, fn ->
        match?(val when is_binary(val) and val != "", env_fn.("MINGA_DRIVER_SOCKET"))
      end)

    %{
      backend: state.frontend.backend,
      gui?: Capabilities.gui?(state.frontend.capabilities),
      startup_file: startup_file,
      startup_directory: startup_directory,
      config_path: config_path,
      gui_settings_path: gui_settings_path,
      known_projects: known_projects,
      session_dir: session_dir,
      storyboard?: storyboard?,
      driver?: driver?
    }
  end

  @doc "Jumps directly to a registered step while preserving drafts."
  @spec select_step(state(), Onboarding.step_id() | String.t()) :: state()
  def select_step(state, step_id) do
    update_onboarding(state, &Onboarding.select_step(&1, step_id))
  end

  @doc "Advances to the next registered step."
  @spec next(state()) :: state()
  def next(state) do
    update_onboarding(state, &Onboarding.next/1)
  end

  @doc "Moves back to the previous registered step."
  @spec back(state()) :: state()
  def back(state) do
    update_onboarding(state, &Onboarding.back/1)
  end

  @doc "Updates the draft editing model and previews it live in memory."
  @spec set_editing_model(state(), :vim | :cua) :: state()
  def set_editing_model(state, model) when model in [:vim, :cua] do
    with_idle_onboarding(state, fn onboarding ->
      updated = Onboarding.set_editing_model(onboarding, model)

      state
      |> put_onboarding(updated)
      |> maybe_preview(onboarding, &preview_editing_model(&1, model))
    end)
  end

  @doc "Updates the draft theme and previews it live in memory."
  @spec set_theme(state(), String.t() | atom()) :: state()
  def set_theme(state, theme_id) when is_binary(theme_id) do
    case resolve_theme_atom(theme_id) do
      {:ok, theme_atom} -> set_theme(state, theme_atom)
      :error -> state
    end
  end

  def set_theme(state, theme_atom) when is_atom(theme_atom) do
    with_idle_onboarding(state, fn onboarding ->
      case Theme.get(theme_atom) do
        {:ok, %Theme{} = theme} ->
          updated = Onboarding.set_theme(onboarding, theme_atom)

          state
          |> put_onboarding(updated)
          |> maybe_preview(onboarding, &preview_theme(&1, theme_atom, theme))

        :error ->
          state
      end
    end)
  end

  @doc "Selects an installed/bundled font family, or `\"\"` for custom font mode, and previews live."
  @spec set_font_family(state(), String.t()) :: state()
  def set_font_family(state, family) when is_binary(family) do
    with_idle_onboarding(state, fn onboarding ->
      updated = Onboarding.set_font_family(onboarding, family)

      state
      |> put_onboarding(updated)
      |> maybe_preview(onboarding, &preview_font(&1, updated, [:font_family]))
    end)
  end

  @doc "Selects a font family with a frontend correlation sequence and previews live."
  @spec set_font_family(state(), String.t(), non_neg_integer()) :: state()
  def set_font_family(state, family, seq)
      when is_binary(family) and is_integer(seq) and seq >= 0 do
    with_idle_onboarding(state, fn onboarding ->
      updated = Onboarding.set_font_family(onboarding, family, seq)

      state
      |> put_onboarding(updated)
      |> maybe_preview(onboarding, &preview_font(&1, updated, [:font_family]))
    end)
  end

  @doc "Focuses or blurs the custom font text input."
  @spec set_custom_font_focus(state(), boolean()) :: state()
  def set_custom_font_focus(state, focused?) when is_boolean(focused?) do
    update_onboarding(state, &Onboarding.set_custom_font_focus(&1, focused?))
  end

  @doc "Focuses or blurs a Step 3 text/password input so wizard shortcuts pause while typing."
  @spec set_ai_input_focus(state(), boolean()) :: state()
  def set_ai_input_focus(state, focused?) when is_boolean(focused?) do
    update_onboarding(state, &Onboarding.set_ai_input_focus(&1, focused?))
  end

  @doc "Updates the custom font text input and previews matching font or monospace fallback live."
  @spec set_custom_font_change(state(), String.t()) :: state()
  def set_custom_font_change(state, text) when is_binary(text) do
    with_idle_onboarding(state, fn onboarding ->
      updated = Onboarding.set_custom_font_text(onboarding, text)

      state
      |> put_onboarding(updated)
      |> maybe_preview(onboarding, &preview_font(&1, updated, [:font_family]))
    end)
  end

  @doc "Sets the draft font size (clamped to `6..72` pt) and previews it live."
  @spec set_font_size(state(), integer()) :: state()
  def set_font_size(state, size) when is_integer(size) do
    with_idle_onboarding(state, fn onboarding ->
      updated = Onboarding.set_font_size(onboarding, size)

      state
      |> put_onboarding(updated)
      |> maybe_preview(onboarding, &preview_font(&1, updated, [:font_size]))
    end)
  end

  @doc "Sets the draft font ligatures toggle and previews it live."
  @spec set_font_ligatures(state(), boolean()) :: state()
  def set_font_ligatures(state, enabled?) when is_boolean(enabled?) do
    with_idle_onboarding(state, fn onboarding ->
      updated = Onboarding.set_font_ligatures(onboarding, enabled?)

      state
      |> put_onboarding(updated)
      |> maybe_preview(onboarding, &preview_font(&1, updated, [:font_ligatures]))
    end)
  end

  @doc "Stores frontend-reported monospace font families and updates `custom_font_status`."
  @spec set_available_fonts(state(), String.t() | [String.t()]) :: state()
  def set_available_fonts(state, families) do
    with_idle_onboarding(state, fn onboarding ->
      updated = Onboarding.set_available_fonts(onboarding, families)

      state
      |> put_onboarding(updated)
      |> maybe_preview(onboarding, &preview_font(&1, updated, [:font_family]))
    end)
  end

  # ── Step 3: Official plugins & async CLI detection ─────────────────────────

  @doc "Selects or deselects a curated official AI plugin extension on Step 3."
  @spec toggle_ai_plugin(state(), String.t() | OnboardingExtensions.extension_id(), boolean()) ::
          state()
  def toggle_ai_plugin(state, plugin_id, selected?) when is_boolean(selected?) do
    update_onboarding(state, &Onboarding.toggle_ai_plugin(&1, plugin_id, selected?))
  end

  @doc "Starts async `PATH` detection for curated AI plugin CLIs off the Editor GenServer."
  @spec start_cli_probe(state(), keyword()) :: state()
  def start_cli_probe(state, opts \\ []) do
    with_onboarding(state, fn onboarding ->
      ref = make_ref()
      caller = Keyword.get(opts, :notify_pid, self())
      finder = Keyword.get(opts, :cli_finder, &System.find_executable/1)

      _ =
        Task.start(fn ->
          statuses = OnboardingExtensions.detect_clis(finder)
          send(caller, {:onboarding_cli_probe, ref, statuses})
        end)

      put_onboarding(state, %{onboarding | cli_probe_ref: ref})
    end)
  end

  @doc "Applies an async CLI detection result message."
  @spec handle_cli_probe(state(), reference(), map()) :: state()
  def handle_cli_probe(state, ref, statuses) do
    update_onboarding(state, &Onboarding.apply_cli_probe(&1, ref, statuses))
  end

  # ── Step 4: Integrations (MCP server, harnesses, SSH remotes) ─────────────

  @doc "Updates the drafted `:mcp_server` mode (`:off | :read_only | :sessions` or `0..2`)."
  @spec set_mcp_server(state(), :off | :read_only | :sessions | 0 | 1 | 2) :: state()
  def set_mcp_server(state, mode) do
    update_onboarding(state, &IntegrationsCommands.set_mcp_server(&1, mode))
  end

  @doc "Toggles selection for a selectable Step 4 MCP harness by ID."
  @spec toggle_mcp_harness(state(), String.t()) :: state()
  def toggle_mcp_harness(state, harness_id) when is_binary(harness_id) do
    update_onboarding(state, &IntegrationsCommands.toggle_mcp_harness(&1, harness_id))
  end

  @doc "Updates focus on the Step 4 SSH target draft field."
  @spec remote_host_focus(state(), boolean()) :: state()
  def remote_host_focus(state, focused?) when is_boolean(focused?) do
    update_onboarding(state, &IntegrationsCommands.remote_host_focus(&1, focused?))
  end

  @doc "Updates the Step 4 SSH target draft text and recomputes validation state."
  @spec remote_host_change(state(), String.t()) :: state()
  def remote_host_change(state, text) when is_binary(text) do
    update_onboarding(state, &IntegrationsCommands.remote_host_change(&1, text))
  end

  @doc "Validates and appends the current Step 4 SSH target draft."
  @spec remote_host_add(state()) :: state()
  def remote_host_add(state) do
    update_onboarding(state, &IntegrationsCommands.remote_host_add/1)
  end

  @doc "Removes a Step 4 remote host by exact endpoint ID."
  @spec remote_host_remove(state(), String.t()) :: state()
  def remote_host_remove(state, host_id) when is_binary(host_id) do
    update_onboarding(state, &IntegrationsCommands.remote_host_remove(&1, host_id))
  end

  @doc "Starts an async `MingaEditor.Effects.McpSetup.inspect_setup/1` probe off the Editor GenServer."
  @spec start_mcp_probe(state(), keyword()) :: state()
  def start_mcp_probe(state, opts \\ []) do
    with_onboarding(state, fn onboarding ->
      put_onboarding(state, IntegrationsCommands.start_mcp_probe(onboarding, opts))
    end)
  end

  @doc "Applies an async Step 4 MCP harness probe result."
  @spec handle_mcp_probe(
          state(),
          reference(),
          {:ok, map(), String.t()} | {:error, String.t()}
        ) :: state()
  def handle_mcp_probe(state, ref, result) do
    update_onboarding(state, &IntegrationsCommands.handle_mcp_probe(&1, ref, result))
  end

  @doc "Publishes a post-Home per-host completion or failure notice after background `Bootstrap.setup/2` finishes."
  @spec handle_remote_bootstrap_result(state(), String.t(), {:ok, map()} | {:error, term()}) ::
          state()
  def handle_remote_bootstrap_result(state, host_id, result) do
    IntegrationsCommands.handle_remote_bootstrap_result(state, host_id, result)
  end

  # ── Step 5: Extras (CLI symlink, safety approval, sandbox, extensions) ────

  @doc "Toggles whether Finish installs the `minga` CLI symlink (`0 | 1 | boolean`)."
  @spec set_install_cli(state(), boolean() | 0 | 1) :: state()
  def set_install_cli(state, enabled?) do
    update_onboarding(state, &ExtrasCommands.set_install_cli(&1, enabled?))
  end

  @doc "Updates the drafted `:agent_tool_approval` mode (`:none | :destructive | :all_preserved` or `0..2`)."
  @spec set_agent_approval(state(), :none | :destructive | :all_preserved | 0 | 1 | 2) :: state()
  def set_agent_approval(state, mode) do
    update_onboarding(state, &ExtrasCommands.set_agent_approval(&1, mode))
  end

  @doc "Updates the drafted `:agent_sandbox_enabled` toggle (`0 | 1 | boolean`)."
  @spec set_sandbox_enabled(state(), boolean() | 0 | 1) :: state()
  def set_sandbox_enabled(state, enabled?) do
    update_onboarding(state, &ExtrasCommands.set_sandbox_enabled(&1, enabled?))
  end

  @doc "Updates the preferred optional extension source (`:hex | :git` or `0 | 1`)."
  @spec set_extension_source(state(), :hex | :git | 0 | 1) :: state()
  def set_extension_source(state, source) do
    update_onboarding(state, &ExtrasCommands.set_extension_source(&1, source))
  end

  @doc "Toggles an optional editor extension by wire ID or atom ID."
  @spec toggle_extension(state(), String.t() | OnboardingExtensions.extension_id()) :: state()
  def toggle_extension(state, extension_id) do
    update_onboarding(state, &ExtrasCommands.toggle_extension(&1, extension_id))
  end

  @doc "Starts an async `Minga.CLI.Installer.inspect_cli/1` probe off the Editor GenServer."
  @spec start_cli_installer_probe(state(), keyword()) :: state()
  def start_cli_installer_probe(state, opts \\ []) do
    with_onboarding(state, fn onboarding ->
      put_onboarding(state, ExtrasCommands.start_cli_installer_probe(onboarding, opts))
    end)
  end

  @doc "Applies an async Step 5 CLI installer probe result."
  @spec handle_cli_installer_probe(
          state(),
          reference(),
          Minga.CLI.Installer.status(),
          keyword()
        ) :: state()
  def handle_cli_installer_probe(state, ref, status, installer_opts) do
    update_onboarding(
      state,
      &ExtrasCommands.handle_cli_installer_probe(&1, ref, status, installer_opts)
    )
  end

  @doc "Starts an async `SandboxBackend.Resolver.select/1` probe off the Editor GenServer."
  @spec start_sandbox_probe(state(), keyword()) :: state()
  def start_sandbox_probe(state, opts \\ []) do
    with_onboarding(state, fn onboarding ->
      put_onboarding(state, ExtrasCommands.start_sandbox_probe(onboarding, opts))
    end)
  end

  @doc "Applies an async Step 5 sandbox availability probe result."
  @spec handle_sandbox_probe(
          state(),
          reference(),
          MingaEditor.State.Onboarding.Extras.sandbox_probe_result(),
          boolean()
        ) :: state()
  def handle_sandbox_probe(state, ref, result, fail_closed?) do
    update_onboarding(
      state,
      &ExtrasCommands.handle_sandbox_probe(&1, ref, result, fail_closed?)
    )
  end

  # ── Step 3: Apple Intelligence default-model choice ────────────────────────

  @doc "Drafts or clears Apple Intelligence (`apple:system`) as the new-conversation default on macOS."
  @spec set_apple_intelligence(state(), boolean()) :: state()
  def set_apple_intelligence(state, selected?) when is_boolean(selected?) do
    update_onboarding(state, &Onboarding.set_apple_intelligence(&1, selected?))
  end

  @doc "Starts an async Apple Intelligence availability probe off the Editor GenServer (macOS only)."
  @spec start_apple_probe(state(), keyword()) :: state()
  def start_apple_probe(state, opts \\ []) do
    with_onboarding(state, fn onboarding ->
      if onboarding.apple_visible?,
        do: spawn_apple_probe(state, onboarding, opts),
        else: state
    end)
  end

  @spec spawn_apple_probe(state(), Onboarding.t(), keyword()) :: state()
  defp spawn_apple_probe(state, onboarding, opts) do
    ref = make_ref()
    caller = Keyword.get(opts, :notify_pid, self())
    probe_fun = Keyword.get(opts, :apple_probe_fun, &Apple.availability/0)

    _ =
      Task.start(fn ->
        result = probe_fun.()
        send(caller, {:onboarding_apple_probe, ref, result})
      end)

    put_onboarding(state, %{onboarding | apple_probe_ref: ref, apple_status: :checking})
  end

  @doc "Applies an async Apple Intelligence availability probe result."
  @spec handle_apple_probe(state(), reference(), {:ok, pos_integer()} | {:error, atom()}) ::
          state()
  def handle_apple_probe(state, ref, result) do
    update_onboarding(state, &Onboarding.apply_apple_probe(&1, ref, result))
  end

  # ── Step 3: Serialized ChatGPT OAuth (oauth.json) ──────────────────────────

  @doc "Starts or retries a fresh ChatGPT OAuth browser sign-in through the single serialized `OAuthOwner`."
  @spec oauth_start(state(), keyword()) :: state()
  def oauth_start(state, opts \\ []) do
    with_onboarding(state, fn onboarding ->
      if Onboarding.finish_running?(onboarding),
        do: state,
        else: spawn_oauth_start(state, onboarding, opts)
    end)
  end

  @spec spawn_oauth_start(state(), Onboarding.t(), keyword()) :: state()
  defp spawn_oauth_start(state, onboarding, opts) do
    caller = Keyword.get(opts, :notify_pid, self())
    {owner, state} = ensure_oauth_owner(state, onboarding, opts)
    {:ok, ref} = OAuthOwner.begin(owner, caller)
    flow_fun = Keyword.get(opts, :oauth_flow_fun, &OAuthFlow.run/1)
    expire_fun = Keyword.get(opts, :expire_manual_fun, &PendingFlow.expire/1)

    {:ok, worker_pid} =
      Task.start(fn ->
        run_oauth_worker(owner, ref, caller, flow_fun, expire_fun)
      end)

    current = current_onboarding(state) || onboarding
    put_onboarding(state, Onboarding.set_oauth_waiting(current, ref, worker_pid))
  end

  @oauth_cancel_timeout 5_000

  @doc "Requests cancellation from the serialized `OAuthOwner`. A reply timeout leaves the attempt waiting for its outcome."
  @spec oauth_cancel(state(), timeout()) :: state()
  def oauth_cancel(state, timeout \\ @oauth_cancel_timeout) do
    with_onboarding(state, &do_oauth_cancel(state, &1, timeout))
  end

  @spec do_oauth_cancel(state(), Onboarding.t(), timeout()) :: state()
  defp do_oauth_cancel(state, %Onboarding{oauth_status: :waiting} = onboarding, timeout) do
    case cancel_pending_oauth(onboarding, timeout) do
      :already_committed ->
        put_onboarding(state, %{
          onboarding
          | oauth_status: :signed_in,
            oauth_error: "",
            oauth_ref: nil,
            oauth_worker_pid: nil
        })

      :ok ->
        put_onboarding(state, Onboarding.set_oauth_idle(onboarding))

      :pending_cancel ->
        put_onboarding(state, %{
          onboarding
          | oauth_error: "Cancelling sign-in; waiting for confirmation."
        })
    end
  end

  defp do_oauth_cancel(state, _onboarding, _timeout), do: state

  @doc "Signs out of ChatGPT OAuth and revokes the stored `oauth.json` credential through `OAuthOwner`."
  @spec oauth_sign_out(state(), keyword()) :: state()
  def oauth_sign_out(state, opts \\ []) do
    with_onboarding(state, fn onboarding ->
      {owner, state} = ensure_oauth_owner(state, onboarding, opts)
      current = current_onboarding(state) || onboarding

      case safe_oauth_sign_out(owner) do
        :ok ->
          put_onboarding(state, Onboarding.set_oauth_idle(current))

        {:error, _reason} ->
          put_onboarding(
            state,
            Onboarding.set_oauth_sign_out_error(
              current,
              "Could not sign out of ChatGPT. Please try again."
            )
          )
      end
    end)
  end

  @spec safe_oauth_sign_out(GenServer.server()) :: :ok | {:error, term()}
  defp safe_oauth_sign_out(owner) do
    OAuthOwner.sign_out(owner)
  catch
    :exit, reason -> {:error, reason}
  end

  @doc "Applies an async OAuth completion result message."
  @spec handle_oauth_result(state(), reference(), :ok | {:error, term()}) :: state()
  def handle_oauth_result(state, ref, result) do
    update_onboarding(state, &Onboarding.apply_oauth_result(&1, ref, result))
  end

  @doc "Handles unexpected termination of the active onboarding `OAuthOwner`."
  @spec handle_oauth_owner_down(state(), reference(), term()) ::
          {:handled, state()} | :unrelated
  def handle_oauth_owner_down(state, ref, _reason) when is_reference(ref) do
    case current_onboarding(state) do
      %Onboarding{oauth_owner_monitor: ^ref} = onboarding ->
        {:handled, put_onboarding(state, Onboarding.handle_oauth_owner_down(onboarding))}

      _other ->
        :unrelated
    end
  end

  # ── Step 3: Direct API keys (credentials.json) ─────────────────────────────

  @doc "Immediately stores a Direct API key in `credentials.json` and refreshes masked summaries."
  @spec api_key_save(state(), String.t(), String.t() | Secret.t(), keyword()) :: state()
  def api_key_save(state, provider_id, api_key, opts \\ []) when is_binary(provider_id) do
    with_onboarding(state, &store_api_key(state, &1, provider_id, api_key, opts))
  end

  @spec store_api_key(state(), Onboarding.t(), String.t(), String.t() | Secret.t(), keyword()) ::
          state()
  defp store_api_key(state, _onboarding, _provider_id, "", _opts), do: state

  defp store_api_key(state, onboarding, provider_id, api_key, opts) when is_binary(api_key) do
    case String.trim(api_key) do
      "" -> state
      trimmed -> store_api_key(state, onboarding, provider_id, Secret.new(trimmed), opts)
    end
  end

  defp store_api_key(state, onboarding, provider_id, secret, opts) do
    cred_opts = Keyword.get(opts, :credential_opts, [])

    if Onboarding.allowed_api_key_provider?(provider_id) and Secret.non_empty?(secret) do
      save_allowed_api_key(state, onboarding, provider_id, secret, cred_opts)
    else
      state
    end
  end

  @spec save_allowed_api_key(state(), Onboarding.t(), String.t(), Secret.t(), keyword()) ::
          state()
  defp save_allowed_api_key(state, onboarding, provider_id, secret, cred_opts) do
    case Secret.persist_api_key(secret, provider_id, cred_opts) do
      :ok ->
        summaries = Credentials.saved_api_key_summaries(cred_opts)
        put_onboarding(state, Onboarding.set_saved_api_keys(onboarding, summaries))

      {:error, reason} ->
        put_onboarding(
          state,
          Onboarding.set_save_error(
            onboarding,
            "Could not save #{provider_id} API key: #{inspect(reason)}"
          )
        )
    end
  end

  @doc "Immediately revokes a Direct API key from `credentials.json` and refreshes masked summaries."
  @spec api_key_delete(state(), String.t(), keyword()) :: state()
  def api_key_delete(state, provider_id, opts \\ []) when is_binary(provider_id) do
    with_onboarding(state, fn onboarding ->
      cred_opts = Keyword.get(opts, :credential_opts, [])

      if Onboarding.allowed_api_key_provider?(provider_id) do
        delete_allowed_api_key(state, onboarding, provider_id, cred_opts)
      else
        state
      end
    end)
  end

  @spec delete_allowed_api_key(state(), Onboarding.t(), String.t(), keyword()) :: state()
  defp delete_allowed_api_key(state, onboarding, provider_id, cred_opts) do
    case Credentials.revoke(provider_id, cred_opts) do
      :ok ->
        summaries = Credentials.saved_api_key_summaries(cred_opts)
        put_onboarding(state, Onboarding.set_saved_api_keys(onboarding, summaries))

      {:error, reason} ->
        put_onboarding(
          state,
          Onboarding.set_save_error(
            onboarding,
            "Could not remove #{provider_id} API key: #{inspect(reason)}"
          )
        )
    end
  end

  # ── Step 3: Company gateway (new-name-only draft & /models verification) ──

  @doc "Expands or collapses the company gateway card without altering saved gateways."
  @spec gateway_toggle(state(), boolean()) :: state()
  def gateway_toggle(state, expanded?) when is_boolean(expanded?) do
    update_onboarding(state, &Onboarding.toggle_gateway(&1, expanded?))
  end

  @doc "Updates one field or model entry on the unsaved new-gateway draft."
  @spec gateway_update(state(), term()) :: state()
  def gateway_update(state, {:set_name, name}) when is_binary(name) do
    update_onboarding(state, &Onboarding.set_gateway_name(&1, name))
  end

  def gateway_update(state, {:set_base_url, base_url}) when is_binary(base_url) do
    update_onboarding(state, &Onboarding.set_gateway_base_url(&1, base_url))
  end

  def gateway_update(state, {:set_token, token}) do
    update_onboarding(state, &Onboarding.set_gateway_token(&1, token))
  end

  def gateway_update(state, {:toggle_model, model_id, selected?})
      when is_binary(model_id) and is_boolean(selected?) do
    update_onboarding(state, &Onboarding.toggle_gateway_model(&1, model_id, selected?))
  end

  def gateway_update(state, {:upsert_manual_model, model_id, tools?, ctx, max_out}) do
    update_onboarding(
      state,
      &Onboarding.upsert_gateway_manual_model(&1, model_id, tools?, ctx, max_out)
    )
  end

  def gateway_update(state, {:remove_manual_model, model_id}) when is_binary(model_id) do
    update_onboarding(state, &Onboarding.remove_gateway_manual_model(&1, model_id))
  end

  @doc "Verifies the new-gateway draft against `/models` off the Editor GenServer without storing credentials."
  @spec gateway_verify(state(), keyword()) :: state()
  def gateway_verify(state, opts \\ []) do
    with_onboarding(state, fn onboarding ->
      if Onboarding.finish_running?(onboarding) do
        state
      else
        run_gateway_verify(state, onboarding, opts)
      end
    end)
  end

  @doc "Applies an async `/models` verification result (discarding stale ref or changed fingerprint)."
  @spec handle_gateway_verify_result(
          state(),
          reference(),
          integer(),
          {:ok, [String.t()]} | {:error, term()}
        ) :: state()
  def handle_gateway_verify_result(state, ref, fingerprint, result) do
    update_onboarding(
      state,
      &Onboarding.apply_gateway_verify_result(&1, ref, fingerprint, result)
    )
  end

  @doc "Discards the unsaved new-gateway draft without touching any existing saved gateway."
  @spec gateway_discard_draft(state()) :: state()
  def gateway_discard_draft(state) do
    update_onboarding(state, &Onboarding.discard_gateway_draft/1)
  end

  # ── Copy / Cancel / Skip / Finish / Retry / Open Home ──────────────────────

  @doc "Copies the generated `config.exs` preview text to the clipboard."
  @spec copy_config_preview(state()) :: state()
  def copy_config_preview(state) do
    with_onboarding(state, fn onboarding ->
      text =
        OnboardingWriter.preview_text(
          Onboarding.draft_options(onboarding),
          changes: Onboarding.draft_changes(onboarding)
        )

      Minga.Clipboard.write(text, state.interaction.clipboard_server)
      state
    end)
  catch
    :exit, _ -> state
  end

  @doc """
  Cancels onboarding.

  Locked while Finish is actively running. On `:setup`, immediately restores pre-wizard options in memory and leaves `config.exs` and `gui_settings.exs` untouched on disk (while immediate API key saves and completed OAuth sign-ins survive). When closing after a successful Save, publishes a clear notice that saved choices remain on disk.
  On `:first_run`, writes the minimal default `config.exs` via `skip/2` so subsequent launches never loop back into onboarding.
  """
  @spec cancel(state(), keyword()) :: state()
  def cancel(state, opts \\ []) do
    with_onboarding(state, fn onboarding ->
      cond do
        Onboarding.saving?(onboarding) ->
          state

        onboarding.origin == :first_run ->
          skip(state, opts)

        true ->
          teardown_oauth(onboarding)

          state
          |> reconcile_on_exit(onboarding)
          |> ModalWorkflow.close()
          |> maybe_publish_saved_on_exit(onboarding)
      end
    end)
  end

  @doc """
  Skips onboarding with defaults.

  Locked while Finish is running. On `:first_run`, writes a clean minimal default `config.exs` before entering `*home*`.
  If writing fails, keeps the wizard open with an inline `save_error`.
  On `:setup`, behaves as `cancel/2` without touching disk.
  """
  @spec skip(state(), keyword()) :: state()
  def skip(state, _opts \\ []) do
    with_onboarding(state, fn onboarding ->
      cond do
        Onboarding.saving?(onboarding) ->
          state

        onboarding.origin == :setup or onboarding.config_saved? or
            onboarding.finish.apply_outcome in [:applied, :partially_applied] ->
          teardown_oauth(onboarding)

          state
          |> reconcile_on_exit(onboarding)
          |> ModalWorkflow.close()
          |> maybe_publish_saved_on_exit(onboarding)

        true ->
          skip_first_run(state, onboarding)
      end
    end)
  end

  @spec skip_first_run(state(), Onboarding.t()) :: state()
  defp skip_first_run(state, onboarding) do
    case OnboardingWriter.write(%{}, path: onboarding.config_path, mode: :minimal) do
      :ok ->
        teardown_oauth(onboarding)

        state
        |> restore_snapshot(onboarding.rollback_snapshot)
        |> ModalWorkflow.close()
        |> maybe_publish_saved_on_exit(onboarding)

      {:error, reason} ->
        error = OnboardingWriter.format_error(onboarding.config_path, reason)
        put_onboarding(state, Onboarding.set_save_error(onboarding, error))
    end
  end

  @doc """
  Runs the shared Finish save/rollback/reload/restart engine.

  For the 2-step Slice 1 shell (`:ai` not in `steps`), a clean `:applied` result closes the wizard immediately (matching Slice 1 behavior). When `:ai` is enabled (or `hold_finish_result?: true`), holds on the `FinishResult` until `open_home/1`. On save failure or rejected/partial reload, always stays open with actionable recovery state.
  """
  @spec finish(state(), keyword()) :: state()
  def finish(state, opts \\ []) do
    with_onboarding(state, fn onboarding ->
      cond do
        Onboarding.saving?(onboarding) ->
          state

        quit_in_progress?(state) ->
          put_onboarding(
            state,
            Onboarding.set_save_error(
              onboarding,
              "Quit in progress. Cancel quit or wait for it to finish before saving setup."
            )
          )

        onboarding.config_saved? ->
          state

        onboarding.finish.phase == :failed and not onboarding.finish.can_retry? ->
          state

        Interaction.onboarding_save?(state.interaction) ->
          reject_overlapping_finish(state, onboarding)

        Onboarding.step3_finish?(onboarding, opts) ->
          run_finish(state, onboarding, opts)

        true ->
          run_slice1_finish(state, onboarding, opts)
      end
    end)
  end

  @doc "Retries a failed Finish when `finish.can_retry?` is true. Skips Save and re-runs only Apply when `config_saved?` is already true."
  @spec retry_failed(state(), keyword()) :: state()
  def retry_failed(state, opts \\ []) do
    with_onboarding(state, fn onboarding ->
      cond do
        not onboarding.finish.can_retry? or Onboarding.finish_running?(onboarding) ->
          state

        displaced_finish_active?(state) ->
          reject_overlapping_finish(state, onboarding)

        onboarding.config_saved? ->
          run_retry_apply(state, onboarding, opts)

        not Onboarding.step3_finish?(onboarding, opts) ->
          finish(state, opts)

        true ->
          run_finish(state, onboarding, opts)
      end
    end)
  end

  @spec displaced_finish_active?(state()) :: boolean()
  defp displaced_finish_active?(%EditorState{
         interaction: %Interaction{pending_onboarding_finish: %{ref: ref}}
       })
       when is_reference(ref),
       do: true

  defp displaced_finish_active?(_state), do: false

  @spec reject_overlapping_finish(state(), Onboarding.t()) :: state()
  defp reject_overlapping_finish(state, onboarding) do
    result = %FinishResult{
      phase: :failed,
      apply_outcome: :pending,
      status_text: "Previous save still finishing",
      recovery_text:
        "A previous setup save is still running in the background. Wait for it to finish before saving again.",
      restart_summary: "",
      can_retry?: true,
      can_open_home?: false,
      can_continue_to_home?: false
    }

    put_onboarding(
      state,
      onboarding
      |> Onboarding.set_finish_result(result)
      |> Onboarding.set_save_error(result.recovery_text)
    )
  end

  @doc "Closes the wizard and transitions to `*home*` when Finish permits (`can_open_home?` or `can_continue_to_home?`)."
  @spec open_home(state(), keyword()) :: state()
  def open_home(state, opts \\ []) do
    with_onboarding(state, fn onboarding ->
      if onboarding.finish.can_open_home? or onboarding.finish.can_continue_to_home? do
        teardown_oauth(onboarding)
        onboarding = maybe_dispatch_bootstrap(onboarding, opts)

        state
        |> reconcile_on_exit(onboarding)
        |> ModalWorkflow.close()
        |> MingaEditor.TabWorkflow.leave_to_home()
      else
        state
      end
    end)
  end

  @spec maybe_dispatch_bootstrap(Onboarding.t(), keyword()) :: Onboarding.t()
  defp maybe_dispatch_bootstrap(%Onboarding{steps: steps} = onboarding, opts) do
    if :integrations in steps and onboarding.config_saved? do
      IntegrationsCommands.dispatch_bootstrap_hosts(onboarding, opts)
    else
      onboarding
    end
  end

  @spec reconcile_on_exit(state(), Onboarding.t()) :: state()
  defp reconcile_on_exit(state, %Onboarding{config_saved?: true} = onboarding) do
    if onboarding.loader_applied? or
         onboarding.finish.apply_outcome in [:applied, :partially_applied] do
      project_effective_options(state)
    else
      restore_snapshot(state, onboarding.rollback_snapshot)
    end
  end

  defp reconcile_on_exit(state, %Onboarding{rollback_snapshot: snapshot}) do
    restore_snapshot(state, snapshot)
  end

  @spec project_effective_options(state()) :: state()
  defp project_effective_options(state) do
    opts = state.interaction.options_server
    effective_model = safe_option(opts, :editing_model, state.interaction.editing_model)
    effective_theme = safe_option(opts, :theme, nil)

    state =
      if effective_model in [:vim, :cua] do
        state
        |> EditorState.set_editing_model(effective_model)
        |> apply_committed_home_focus(effective_model)
      else
        state
      end

    state = put_font_size_override(state, nil)
    state = apply_effective_theme(state, effective_theme)
    Startup.send_font_config(state)
    EditorState.reset_frontend_render_state(state)
  end

  @spec apply_effective_theme(state(), atom() | nil) :: state()
  defp apply_effective_theme(state, effective_theme)
       when is_atom(effective_theme) and effective_theme != nil do
    case Theme.get(effective_theme) do
      {:ok, %Theme{} = theme} -> apply_theme_live(state, theme)
      :error -> state
    end
  end

  defp apply_effective_theme(state, _effective_theme), do: state

  @doc """
  Cleans up an open onboarding wizard when another modal (such as an external file conflict) preempts it.

  Cancels any active OAuth sign-in through its serialized `OAuthOwner`, stops the owned owner, and transfers any in-flight Finish worker ownership to `state.interaction.pending_onboarding_finish` so completion or crash still publishes a notice.
  """
  @spec teardown_for_preemption(state(), Onboarding.t()) :: state()
  def teardown_for_preemption(%EditorState{} = state, %Onboarding{} = onboarding) do
    teardown_oauth(onboarding)

    if is_reference(onboarding.finish_ref) do
      pending = %{
        ref: onboarding.finish_ref,
        monitor_ref: onboarding.finish_monitor_ref,
        config_path_display: onboarding.config_path_display,
        config_saved?: onboarding.config_saved?,
        gateway_saved?: onboarding.gateway_saved?,
        owns_step4_mcp?: :integrations in onboarding.steps
      }

      %{
        state
        | interaction: Interaction.put_pending_onboarding_finish(state.interaction, pending)
      }
    else
      state
    end
  end

  @doc "Records the Save milestone before Apply starts so a crash during Apply is never misreported as a failed Save."
  @spec handle_finish_saved(state(), reference(), binary(), Onboarding.saved_attempt()) :: state()
  def handle_finish_saved(state, ref, saved_digest, saved_snapshot) do
    case current_onboarding(state) do
      %Onboarding{finish_ref: ^ref} = onboarding ->
        snapshot = %{saved_snapshot | digest: saved_digest}
        next_extras = MingaEditor.State.Onboarding.Extras.mark_save_succeeded(onboarding.extras)

        put_onboarding(state, %{
          onboarding
          | config_saved?: true,
            gateway_saved?: onboarding.gateway_saved? or snapshot.gateway_saved?,
            saved_attempt: snapshot,
            extras: next_extras
        })

      _other ->
        update_displaced_finish_saved(state, ref, saved_snapshot.gateway_saved?)
    end
  end

  @spec update_displaced_finish_saved(state(), reference(), boolean()) :: state()
  defp update_displaced_finish_saved(
         %EditorState{
           interaction: %Interaction{pending_onboarding_finish: %{ref: ref} = pending}
         } = state,
         ref,
         gateway_saved?
       ) do
    updated = %{
      pending
      | config_saved?: true,
        gateway_saved?: pending.gateway_saved? or gateway_saved?
    }

    %{state | interaction: Interaction.put_pending_onboarding_finish(state.interaction, updated)}
  end

  defp update_displaced_finish_saved(state, _ref, _gateway_saved?), do: state

  @doc "Applies an async Finish result message (even if the wizard was displaced mid-Finish)."
  @spec handle_finish_result(state(), reference(), FinishRunner.outcome(), keyword()) :: state()
  @spec handle_finish_result(
          state(),
          reference(),
          FinishRunner.outcome(),
          keyword(),
          binary() | nil
        ) :: state()
  @spec handle_finish_result(
          state(),
          reference(),
          FinishRunner.outcome(),
          keyword(),
          binary() | nil,
          IntegrationsCommands.mcp_step_meta() | nil
        ) :: state()
  def handle_finish_result(
        state,
        ref,
        outcome,
        opts \\ [],
        saved_digest \\ nil,
        step_meta \\ nil
      ) do
    case current_onboarding(state) do
      %Onboarding{finish_ref: ^ref} = onboarding ->
        demonitor_finish(onboarding.finish_monitor_ref)
        apply_finish_outcome(state, onboarding, outcome, opts, saved_digest, step_meta)

      _other ->
        handle_displaced_finish_result(state, ref, outcome)
    end
  end

  @doc "Handles a monitored Finish worker `:DOWN` message, returning `{:handled, state}` or `:unrelated`."
  @spec handle_finish_down(state(), reference(), term()) :: {:handled, state()} | :unrelated
  def handle_finish_down(state, ref, reason) when is_reference(ref) do
    case current_onboarding(state) do
      %Onboarding{finish_monitor_ref: ^ref} = onboarding ->
        next =
          if reason == :normal,
            do: state,
            else: put_onboarding(state, Onboarding.set_finish_down(onboarding))

        {:handled, next}

      _other ->
        handle_displaced_finish_down(state, ref, reason)
    end
  end

  def handle_finish_down(_state, _ref, _reason), do: :unrelated

  # ── Internal Finish helpers ───────────────────────────────────────────────

  @spec handle_displaced_finish_result(state(), reference(), FinishRunner.outcome()) :: state()
  defp handle_displaced_finish_result(
         %EditorState{
           interaction: %Interaction{pending_onboarding_finish: %{ref: ref} = pending}
         } = state,
         ref,
         outcome
       ) do
    demonitor_finish(pending.monitor_ref)

    state = %{
      state
      | interaction: Interaction.put_pending_onboarding_finish(state.interaction, nil)
    }

    publish_displaced_finish_notice(state, pending, outcome)
  end

  defp handle_displaced_finish_result(state, _ref, _outcome), do: state

  @spec handle_displaced_finish_down(state(), reference(), term()) ::
          {:handled, state()} | :unrelated
  defp handle_displaced_finish_down(
         %EditorState{
           interaction: %Interaction{pending_onboarding_finish: %{monitor_ref: ref} = pending}
         } = state,
         ref,
         reason
       ) do
    state = %{
      state
      | interaction: Interaction.put_pending_onboarding_finish(state.interaction, nil)
    }

    next =
      if reason == :normal do
        state
      else
        stores = displaced_stores(pending)

        msg =
          if pending.config_saved?,
            do:
              "Setup choices remain saved in #{stores}, but reloading stopped unexpectedly after Setup closed.",
            else: "Setup saving stopped unexpectedly after Setup closed. Reopen :setup to retry."

        NoticeWorkflow.publish(state, msg)
      end

    {:handled, next}
  end

  defp handle_displaced_finish_down(_state, _ref, _reason), do: :unrelated

  @spec publish_displaced_finish_notice(state(), map(), FinishRunner.outcome()) :: state()
  defp publish_displaced_finish_notice(state, pending, outcome) do
    stores = displaced_stores(pending)

    msg =
      case outcome do
        {:ok, %FinishResult{apply_outcome: :applied}} ->
          "Setup finished saving and applied #{stores}."

        {:ok, %FinishResult{apply_outcome: :saved_for_next_launch}} ->
          "Setup choices were saved in #{stores}. Restart Minga (SPC q r) to apply pending changes."

        {:error, %FinishResult{apply_outcome: :pending}, message} ->
          "Setup save failed after Setup closed: #{message}"

        {:error, %FinishResult{}, message} ->
          "Setup choices were saved in #{stores}, but reload did not finish cleanly: #{message}"
      end

    NoticeWorkflow.publish(state, msg)
  end

  @spec displaced_stores(map()) :: String.t()
  defp displaced_stores(%{config_path_display: display, gateway_saved?: true}),
    do: "#{display} and credentials.json"

  defp displaced_stores(%{config_path_display: display}), do: display

  @spec demonitor_finish(reference() | nil) :: :ok
  defp demonitor_finish(ref) when is_reference(ref) do
    Process.demonitor(ref, [:flush])
    :ok
  end

  defp demonitor_finish(_nil), do: :ok

  @spec run_finish(state(), Onboarding.t(), keyword()) :: state()
  defp run_finish(state, onboarding, opts) do
    case Onboarding.gateway_finish_error(onboarding) do
      nil ->
        execute_finish(state, onboarding, opts)

      error_message ->
        result = %FinishResult{
          phase: :failed,
          apply_outcome: :pending,
          status_text: "Invalid gateway configuration",
          recovery_text: error_message,
          restart_summary: "",
          can_retry?: true,
          can_open_home?: false,
          can_continue_to_home?: false
        }

        put_onboarding(
          state,
          onboarding
          |> Onboarding.set_finish_result(result)
          |> Onboarding.set_save_error(error_message)
        )
    end
  end

  @spec execute_finish(state(), Onboarding.t(), keyword()) :: state()
  defp execute_finish(state, onboarding, opts) do
    changes = Onboarding.draft_changes(onboarding)
    gateway_commit = Onboarding.gateway_commit(onboarding)
    added_extensions = Onboarding.added_extensions(onboarding)
    removed_extensions = Onboarding.removed_extensions(onboarding)
    changed_extensions = Onboarding.changed_extensions(onboarding)
    switched_extensions = Onboarding.switched_extensions(onboarding)

    {onboarding, frozen_plan} =
      if :extras in onboarding.steps do
        ExtrasCommands.freeze_for_finish(onboarding)
      else
        {onboarding, nil}
      end

    request = %{
      config_path: onboarding.config_path,
      gui_settings_path: onboarding.gui_settings_path,
      changes: changes,
      overlay_keys: Onboarding.overlay_keys_to_clear(onboarding),
      gateway_commit: gateway_commit,
      changed_extensions: changed_extensions,
      added_extensions: added_extensions,
      removed_extensions: removed_extensions,
      switched_extensions: switched_extensions
    }

    saved_snapshot = %{
      config_path: onboarding.config_path,
      digest: nil,
      options: changes.options,
      clear_options: changes.clear_options,
      changed_extensions: changed_extensions,
      added_extensions: added_extensions,
      removed_extensions: removed_extensions,
      switched_extensions: switched_extensions,
      gateway_saved?: onboarding.gateway_saved? or gateway_commit != nil
    }

    step4_ctx =
      if :integrations in onboarding.steps do
        IntegrationsCommands.build_post_save_ctx(
          onboarding,
          opts
          |> Keyword.put(:retry?, false)
          |> Keyword.put_new(:options_server, state.interaction.options_server)
        )
      end

    if Keyword.get(opts, :async?, true) do
      worker_opts = Keyword.put_new(opts, :options_server, state.interaction.options_server)

      spawn_finish_worker(state, onboarding, worker_opts, fn ref, caller ->
        run_finish_with_milestone(
          request,
          worker_opts,
          ref,
          caller,
          saved_snapshot,
          step4_ctx,
          onboarding,
          frozen_plan
        )
      end)
    else
      {base_outcome, saved_digest, pre_apply_reduction} =
        run_finish_with_reduction(request, opts, step4_ctx)

      {outcome, step_meta} =
        maybe_run_step4_and_extras(
          base_outcome,
          step4_ctx,
          pre_apply_reduction,
          onboarding,
          frozen_plan,
          Keyword.put_new(opts, :options_server, state.interaction.options_server)
        )

      apply_finish_outcome(state, onboarding, outcome, opts, saved_digest, step_meta)
    end
  end

  @spec run_finish_with_milestone(
          FinishRunner.request(),
          keyword(),
          reference(),
          pid(),
          Onboarding.saved_attempt(),
          IntegrationsCommands.post_save_ctx() | nil,
          Onboarding.t(),
          MingaEditor.State.Onboarding.Extras.frozen_plan() | nil
        ) :: {FinishRunner.outcome(), binary() | nil, map() | nil}
  defp run_finish_with_milestone(
         request,
         opts,
         ref,
         caller,
         saved_snapshot,
         step4_ctx,
         onboarding,
         frozen_plan
       ) do
    caller_on_saved = Keyword.get(opts, :on_saved_fun)

    chained_on_saved = fn digest ->
      if is_function(caller_on_saved, 1), do: caller_on_saved.(digest)
      send(caller, {:onboarding_finish_saved, ref, digest, saved_snapshot})
    end

    {base_outcome, saved_digest, pre_apply_reduction} =
      run_finish_with_reduction(
        request,
        Keyword.put(opts, :on_saved_fun, chained_on_saved),
        step4_ctx
      )

    {outcome, step_meta} =
      maybe_run_step4_and_extras(
        base_outcome,
        step4_ctx,
        pre_apply_reduction,
        onboarding,
        frozen_plan,
        opts
      )

    {outcome, saved_digest, step_meta}
  end

  @spec run_finish_with_reduction(
          FinishRunner.request(),
          keyword(),
          IntegrationsCommands.post_save_ctx() | nil
        ) ::
          {FinishRunner.outcome(), binary() | nil, IntegrationsCommands.pre_apply_reduction()}
  defp run_finish_with_reduction(request, opts, nil) do
    {base_outcome, saved_digest} = FinishRunner.run_with_digest(request, opts)
    {base_outcome, saved_digest, :not_needed}
  end

  defp run_finish_with_reduction(request, opts, step4_ctx) do
    reduction_key = {__MODULE__, :step4_pre_apply_reduction, make_ref()}
    caller_on_saved = Keyword.get(opts, :on_saved_fun)

    on_saved = fn digest ->
      result = IntegrationsCommands.enforce_reduction_on_save(step4_ctx)
      Process.put(reduction_key, result)
      if is_function(caller_on_saved, 1), do: caller_on_saved.(digest)
    end

    try do
      {base_outcome, saved_digest} =
        FinishRunner.run_with_digest(request, Keyword.put(opts, :on_saved_fun, on_saved))

      {base_outcome, saved_digest, Process.delete(reduction_key) || :not_needed}
    after
      Process.delete(reduction_key)
    end
  end

  @spec maybe_run_step4_and_extras(
          FinishRunner.outcome(),
          IntegrationsCommands.post_save_ctx() | nil,
          IntegrationsCommands.pre_apply_reduction(),
          Onboarding.t(),
          MingaEditor.State.Onboarding.Extras.frozen_plan() | nil,
          keyword()
        ) :: {FinishRunner.outcome(), map() | nil}
  defp maybe_run_step4_and_extras(
         base_outcome,
         step4_ctx,
         pre_apply_reduction,
         _onboarding,
         nil,
         _opts
       ) do
    maybe_run_step4(base_outcome, step4_ctx, pre_apply_reduction)
  end

  defp maybe_run_step4_and_extras(
         base_outcome,
         step4_ctx,
         pre_apply_reduction,
         onboarding,
         frozen_plan,
         opts
       ) do
    {step4_outcome, step4_meta} = maybe_run_step4(base_outcome, step4_ctx, pre_apply_reduction)

    cli_result =
      ExtrasCommands.run_cli_install_if_needed(
        step4_outcome,
        frozen_plan,
        onboarding.extras,
        opts
      )

    ssh_dispatched? = onboarding.integrations.dispatched_remote_ids != MapSet.new()

    {final_outcome, next_extras} =
      ExtrasCommands.finalize_finish(
        onboarding,
        step4_outcome,
        frozen_plan,
        cli_result,
        step4_meta,
        ssh_dispatched?,
        base_outcome,
        Keyword.put_new(opts, :options_server, nil)
      )

    combined_meta =
      case step4_meta do
        nil -> %{extras_state: next_extras}
        meta when is_map(meta) -> Map.put(meta, :extras_state, next_extras)
      end

    {final_outcome, combined_meta}
  end

  @spec maybe_run_step4(
          FinishRunner.outcome(),
          IntegrationsCommands.post_save_ctx() | nil,
          IntegrationsCommands.pre_apply_reduction()
        ) :: {FinishRunner.outcome(), IntegrationsCommands.mcp_step_meta() | nil}
  defp maybe_run_step4(base_outcome, nil, _pre_apply_reduction), do: {base_outcome, nil}

  defp maybe_run_step4(base_outcome, step4_ctx, pre_apply_reduction) do
    IntegrationsCommands.run_post_save_integrations(base_outcome, step4_ctx, pre_apply_reduction)
  end

  @spec run_retry_apply(state(), Onboarding.t(), keyword()) :: state()
  defp run_retry_apply(state, onboarding, opts) do
    {onboarding, frozen_plan} = maybe_freeze_extras(onboarding)
    request = build_retry_request(onboarding)
    run_apply? = retry_needs_apply?(onboarding, frozen_plan)
    step4_ctx = build_retry_step4_ctx(state, onboarding, run_apply?, opts)

    retry_opts =
      opts
      |> Keyword.put(:retry?, true)
      |> Keyword.put_new(:options_server, state.interaction.options_server)

    run_retry_task = fn ->
      base_outcome =
        if run_apply?,
          do: FinishRunner.apply_saved(request, retry_opts),
          else: ExtrasCommands.synthetic_outcome_from_previous(onboarding.extras)

      maybe_run_step4_and_extras(
        base_outcome,
        step4_ctx,
        :not_needed,
        onboarding,
        frozen_plan,
        retry_opts
      )
    end

    if Keyword.get(opts, :async?, true) do
      spawn_finish_worker(state, onboarding, opts, fn _ref, _caller ->
        {outcome, step_meta} = run_retry_task.()
        {outcome, nil, step_meta}
      end)
    else
      {outcome, step_meta} = run_retry_task.()
      apply_finish_outcome(state, onboarding, outcome, opts, nil, step_meta)
    end
  end

  @spec maybe_freeze_extras(Onboarding.t()) ::
          {Onboarding.t(), MingaEditor.State.Onboarding.Extras.frozen_plan() | nil}
  defp maybe_freeze_extras(%Onboarding{steps: steps} = onboarding) do
    if :extras in steps, do: ExtrasCommands.freeze_for_finish(onboarding), else: {onboarding, nil}
  end

  @spec build_retry_request(Onboarding.t()) :: map()
  defp build_retry_request(%Onboarding{saved_attempt: saved} = onboarding) do
    %{
      config_path: saved_field(saved, :config_path, onboarding.config_path),
      expected_digest: saved && saved.digest,
      changed_extensions:
        saved_field(saved, :changed_extensions, Onboarding.changed_extensions(onboarding)),
      added_extensions:
        saved_field(saved, :added_extensions, Onboarding.added_extensions(onboarding)),
      removed_extensions:
        saved_field(saved, :removed_extensions, Onboarding.removed_extensions(onboarding)),
      switched_extensions:
        saved_field(saved, :switched_extensions, Onboarding.switched_extensions(onboarding))
    }
  end

  @spec saved_field(map() | nil, atom(), term()) :: term()
  defp saved_field(nil, _key, fallback), do: fallback
  defp saved_field(saved, key, fallback), do: Map.get(saved, key, fallback)

  @spec retry_needs_apply?(
          Onboarding.t(),
          MingaEditor.State.Onboarding.Extras.frozen_plan() | nil
        ) :: boolean()
  defp retry_needs_apply?(_onboarding, nil), do: true

  defp retry_needs_apply?(onboarding, _frozen_plan) do
    MingaEditor.State.Onboarding.Extras.retry_needs_apply?(onboarding.extras, false)
  end

  @spec build_retry_step4_ctx(state(), Onboarding.t(), boolean(), keyword()) ::
          IntegrationsCommands.post_save_ctx() | nil
  defp build_retry_step4_ctx(state, %Onboarding{steps: steps} = onboarding, run_apply?, opts) do
    if :integrations in steps and (run_apply? or ExtrasCommands.mcp_needs_retry?(onboarding)) do
      IntegrationsCommands.build_post_save_ctx(
        onboarding,
        opts
        |> Keyword.put(:retry?, true)
        |> Keyword.put_new(:options_server, state.interaction.options_server)
      )
    end
  end

  @spec spawn_finish_worker(
          state(),
          Onboarding.t(),
          keyword(),
          (reference(), pid() ->
             {FinishRunner.outcome(), binary() | nil, IntegrationsCommands.mcp_step_meta() | nil})
        ) :: state()
  defp spawn_finish_worker(state, onboarding, opts, work_fun) do
    ref = make_ref()
    caller = Keyword.get(opts, :notify_pid, self())

    {_pid, monitor_ref} =
      spawn_monitor(fn ->
        Process.flag(:sensitive, true)
        {outcome, saved_digest, step_meta} = work_fun.(ref, caller)

        if step_meta == nil do
          send(caller, {:onboarding_finish_result, ref, outcome, saved_digest})
        else
          send(caller, {:onboarding_finish_result, ref, outcome, saved_digest, step_meta})
        end
      end)

    put_onboarding(state, Onboarding.set_finish_running(onboarding, ref, monitor_ref))
  end

  @spec apply_finish_outcome(
          state(),
          Onboarding.t(),
          FinishRunner.outcome(),
          keyword(),
          binary() | nil,
          IntegrationsCommands.mcp_step_meta() | nil
        ) :: state()
  defp apply_finish_outcome(state, onboarding, outcome, opts, saved_digest, step_meta) do
    hold_result? =
      Keyword.get(
        opts,
        :hold_finish_result?,
        :ai in onboarding.steps or :integrations in onboarding.steps or
          :extras in onboarding.steps
      )

    loader_server = Keyword.get(opts, :loader_server, Loader)
    loader_ran? = loader_server != nil
    reloaded? = Keyword.get(opts, :reload_fun) != nil or loader_ran?

    {state, onboarding} = apply_step4_finish_meta(state, onboarding, step_meta)

    # Preserve the immutable saved snapshot on Save; on Apply-only Retry reuse saved_attempt.
    {apply_options, apply_clear_options, gateway_saved_now?, updated_saved_attempt} =
      resolve_attempt_snapshot(onboarding, outcome, saved_digest)

    case outcome do
      {:ok, %FinishResult{apply_outcome: :applied} = result} ->
        state =
          apply_committed_draft(
            state,
            apply_options,
            apply_clear_options,
            loader_ran?,
            reloaded?
          )

        updated = %{
          mark_finish_saved(onboarding, result, gateway_saved_now?, updated_saved_attempt)
          | loader_applied?: true
        }

        updated = maybe_dispatch_finish_bootstrap(updated, opts, hold_result?)

        if hold_result? do
          state
          |> put_onboarding(updated)
          |> BufferManagement.resume_application_quit_after_onboarding_save(:completed)
        else
          teardown_oauth(onboarding)

          state
          |> put_onboarding(Onboarding.clear_save_error(updated))
          |> ModalWorkflow.close()
          |> BufferManagement.resume_application_quit_after_onboarding_save(:completed)
        end

      {:ok, %FinishResult{} = result} ->
        # Saved for next launch: keep immutable saved options applied and hold on FinishResult.
        updated =
          onboarding
          |> mark_finish_saved(result, gateway_saved_now?, updated_saved_attempt)
          |> maybe_dispatch_finish_bootstrap(opts, true)

        state
        |> apply_committed_draft(apply_options, apply_clear_options, loader_ran?, reloaded?)
        |> put_onboarding(updated)
        |> BufferManagement.resume_application_quit_after_onboarding_save(:completed)

      {:error, %FinishResult{apply_outcome: :pending} = result, message} ->
        # Save failed: Apply never ran; keep wizard open with inline save_error and Home disabled.
        state
        |> put_onboarding(
          onboarding
          |> Onboarding.set_finish_result(result)
          |> Onboarding.set_save_error(message)
        )
        |> BufferManagement.resume_application_quit_after_onboarding_save(:failed)

      {:error, %FinishResult{apply_outcome: :partially_applied} = result, _message} ->
        loader_applied? =
          if is_map(step_meta) and result.restart_summary != "",
            do: onboarding.loader_applied?,
            else: true

        updated =
          onboarding
          |> mark_finish_saved(result, gateway_saved_now?, updated_saved_attempt)
          |> maybe_dispatch_finish_bootstrap(opts, true)

        state
        |> put_onboarding(%{updated | loader_applied?: loader_applied?})
        |> BufferManagement.resume_application_quit_after_onboarding_save(:failed)

      {:error, %FinishResult{} = result, _message} ->
        # Saved on disk, but reload rejected: stay open with FinishResult (preserving prior loader_applied?).
        state
        |> put_onboarding(
          mark_finish_saved(onboarding, result, gateway_saved_now?, updated_saved_attempt)
        )
        |> BufferManagement.resume_application_quit_after_onboarding_save(:failed)
    end
  end

  @spec apply_step4_finish_meta(state(), Onboarding.t(), map() | nil) ::
          {state(), Onboarding.t()}
  defp apply_step4_finish_meta(state, onboarding, nil), do: {state, onboarding}

  defp apply_step4_finish_meta(state, onboarding, step_meta) when is_map(step_meta) do
    onboarding =
      case Map.fetch(step_meta, :extras_state) do
        {:ok, extras_state} -> %{onboarding | extras: extras_state}
        :error -> onboarding
      end

    if Map.has_key?(step_meta, :harness_entries) do
      updated = IntegrationsCommands.apply_step_meta(onboarding, step_meta)

      next_state =
        if step_meta.live_mode == :off, do: EditorState.clear_mcp_server(state), else: state

      {next_state, updated}
    else
      {state, onboarding}
    end
  end

  @spec run_slice1_finish(state(), Onboarding.t(), keyword()) :: state()
  defp run_slice1_finish(state, onboarding, opts) do
    writer_server = Keyword.get(opts, :writer_server, Writer)
    config_write_opts = Keyword.get(opts, :config_write_opts, [])
    draft = Onboarding.draft_options(onboarding)
    overlay_keys = OnboardingWriter.overlay_keys_to_clear(draft)

    request =
      OnboardingSave.request(
        onboarding.config_path,
        onboarding.gui_settings_path,
        draft,
        writer_server,
        config_write_opts
      )

    scoped_request = %{request | effect: %{request.effect | overlay_keys: overlay_keys}}
    dispatch_finish(state, onboarding, scoped_request)
  end

  @spec quit_in_progress?(state()) :: boolean()
  defp quit_in_progress?(%{session: %{application_quit: app_quit, pending_quit: pending}}) do
    app_quit != :idle or pending != nil
  end

  defp quit_in_progress?(_state), do: false

  @spec dispatch_finish(state(), Onboarding.t(), MingaEditor.Effect.Request.t()) :: state()
  defp dispatch_finish(%EditorState{effect_scheduler: nil} = state, onboarding, request) do
    saving_onb = Onboarding.begin_save(onboarding, request.id)

    saving_state =
      state
      |> put_onboarding(saving_onb)
      |> EditorState.start_onboarding_save(request.id, saving_onb)

    outcome =
      case OnboardingSave.run(request.effect) do
        {:ok, result} -> Outcome.completed(request, result)
        {:error, reason} -> Outcome.failed(request, reason)
      end

    {next_state, _outcome} = OnboardingSave.apply(saving_state, outcome)
    next_state
  end

  defp dispatch_finish(%EditorState{effect_scheduler: scheduler} = state, onboarding, request) do
    case EffectScheduler.schedule(scheduler, request) do
      {:ok, _id, _disposition} ->
        saving_onb = Onboarding.begin_save(onboarding, request.id)

        state
        |> put_onboarding(saving_onb)
        |> EditorState.start_onboarding_save(request.id, saving_onb)

      {:error, reason} when reason in [:already_admitted, :queue_full] ->
        state

      {:error, reason} ->
        message = OnboardingWriter.format_error(onboarding.config_path, reason)
        put_onboarding(state, Onboarding.finish_save_error(onboarding, message))
    end
  catch
    :exit, reason ->
      message = OnboardingWriter.format_error(onboarding.config_path, reason)
      put_onboarding(state, Onboarding.finish_save_error(onboarding, message))
  end

  @spec resolve_attempt_snapshot(Onboarding.t(), FinishRunner.outcome(), binary() | nil) ::
          {OnboardingWriter.options_map(), [OnboardingWriter.managed_option_key()], boolean(),
           Onboarding.saved_attempt() | nil}
  defp resolve_attempt_snapshot(
         %Onboarding{saved_attempt: %{digest: digest} = saved},
         _outcome,
         digest
       )
       when is_binary(digest) do
    {saved.options, saved.clear_options, saved.gateway_saved?, saved}
  end

  defp resolve_attempt_snapshot(
         %Onboarding{saved_attempt: saved},
         _outcome,
         nil
       )
       when is_map(saved) do
    {saved.options, saved.clear_options, saved.gateway_saved?, saved}
  end

  defp resolve_attempt_snapshot(onboarding, outcome, saved_digest) do
    changes = Onboarding.draft_changes(onboarding)
    gateway_saved_now? = Onboarding.gateway_commit(onboarding) != nil

    saved_attempt =
      case outcome do
        {_tag, %FinishResult{apply_outcome: out}} when out != :pending ->
          %{
            config_path: onboarding.config_path,
            digest: saved_digest,
            options: changes.options,
            clear_options: changes.clear_options,
            changed_extensions: Onboarding.changed_extensions(onboarding),
            added_extensions: Onboarding.added_extensions(onboarding),
            removed_extensions: Onboarding.removed_extensions(onboarding),
            switched_extensions: Onboarding.switched_extensions(onboarding),
            gateway_saved?: onboarding.gateway_saved? or gateway_saved_now?
          }

        {_tag, %FinishResult{apply_outcome: out}, _msg} when out != :pending ->
          %{
            config_path: onboarding.config_path,
            digest: saved_digest,
            options: changes.options,
            clear_options: changes.clear_options,
            changed_extensions: Onboarding.changed_extensions(onboarding),
            added_extensions: Onboarding.added_extensions(onboarding),
            removed_extensions: Onboarding.removed_extensions(onboarding),
            switched_extensions: Onboarding.switched_extensions(onboarding),
            gateway_saved?: onboarding.gateway_saved? or gateway_saved_now?
          }

        _other ->
          onboarding.saved_attempt
      end

    {changes.options, changes.clear_options, gateway_saved_now?, saved_attempt}
  end

  @spec mark_finish_saved(
          Onboarding.t(),
          FinishResult.t(),
          boolean(),
          Onboarding.saved_attempt() | nil
        ) :: Onboarding.t()
  defp mark_finish_saved(onboarding, result, gateway_saved_now?, saved_attempt) do
    updated = Onboarding.set_finish_result(onboarding, result)

    %{
      updated
      | gateway_saved?: onboarding.gateway_saved? or gateway_saved_now?,
        saved_attempt: saved_attempt
    }
  end

  @spec maybe_publish_saved_on_exit(state(), Onboarding.t()) :: state()
  defp maybe_publish_saved_on_exit(state, %Onboarding{config_saved?: true} = onboarding) do
    stores =
      if onboarding.gateway_saved? do
        "#{onboarding.config_path_display} and credentials.json"
      else
        onboarding.config_path_display
      end

    NoticeWorkflow.publish(
      state,
      "Setup choices remain saved in #{stores} and will apply after reload or restart."
    )
  end

  defp maybe_publish_saved_on_exit(state, _onboarding), do: state

  # ── Internal Step 3 helpers ───────────────────────────────────────────────

  @spec ensure_oauth_owner(state(), Onboarding.t(), keyword()) :: {GenServer.server(), state()}
  defp ensure_oauth_owner(state, %Onboarding{oauth_owner: nil} = onboarding, opts) do
    oauth_path = Keyword.get_lazy(opts, :oauth_path, &Credentials.oauth_path/0)
    editor_pid = Keyword.get(opts, :editor_pid, self())
    {:ok, pid} = GenServer.start(OAuthOwner, oauth_path: oauth_path, editor_pid: editor_pid)
    monitor_ref = Process.monitor(pid)

    {pid,
     put_onboarding(state, %{
       onboarding
       | oauth_owner: pid,
         oauth_owner_owned?: true,
         oauth_owner_monitor: monitor_ref
     })}
  end

  defp ensure_oauth_owner(
         state,
         %Onboarding{oauth_owner: owner, oauth_owner_monitor: nil} = onboarding,
         _opts
       )
       when is_pid(owner) do
    monitor_ref = Process.monitor(owner)
    {owner, put_onboarding(state, %{onboarding | oauth_owner_monitor: monitor_ref})}
  end

  defp ensure_oauth_owner(state, %Onboarding{oauth_owner: owner}, _opts), do: {owner, state}

  @spec run_oauth_worker(
          GenServer.server(),
          reference(),
          pid(),
          (keyword() -> term()),
          (String.t() -> term())
        ) :: :ok
  defp run_oauth_worker(owner, ref, caller, flow_fun, expire_fun) do
    Process.flag(:sensitive, true)
    owner_monitor = Process.monitor(caller)
    session_monitor = if is_pid(owner), do: Process.monitor(owner), else: nil
    monitors = {owner_monitor, session_monitor}

    flow_opts = [
      operation_ref: ref,
      monitors: monitors,
      write_fun: fn tokens ->
        OAuthOwner.commit_oauth(owner, ref, Secret.new(tokens))
      end
    ]

    try do
      flow_fun.(flow_opts)
      |> dispatch_oauth_flow_result(owner, ref, caller, expire_fun)
    after
      Process.demonitor(owner_monitor, [:flush])
      if is_reference(session_monitor), do: Process.demonitor(session_monitor, [:flush])
    end

    :ok
  end

  @spec dispatch_oauth_flow_result(
          term(),
          GenServer.server(),
          reference(),
          pid(),
          (String.t() -> term())
        ) :: :ok
  defp dispatch_oauth_flow_result({:ok, :openai}, _owner, ref, caller, _expire_fun) do
    send(caller, {:onboarding_oauth_result, ref, :ok})
    :ok
  end

  defp dispatch_oauth_flow_result(
         {:manual_required, _url, flow_ref},
         owner,
         ref,
         caller,
         expire_fun
       ) do
    if is_binary(flow_ref), do: expire_fun.(flow_ref)
    _ = OAuthOwner.fail(owner, ref, :browser_launch_failed)
    send(caller, {:onboarding_oauth_result, ref, {:error, :browser_launch_failed}})
    :ok
  end

  defp dispatch_oauth_flow_result({:error, :cancelled}, owner, ref, caller, _expire_fun) do
    _ = OAuthOwner.fail(owner, ref, :cancelled)
    send(caller, {:onboarding_oauth_result, ref, {:error, :cancelled}})
    :ok
  end

  defp dispatch_oauth_flow_result({:error, reason}, owner, ref, caller, _expire_fun) do
    sanitized = sanitize_oauth_error(reason)
    _ = OAuthOwner.fail(owner, ref, sanitized)
    send(caller, {:onboarding_oauth_result, ref, {:error, sanitized}})
    :ok
  end

  @spec sanitize_oauth_error(term()) :: atom()
  defp sanitize_oauth_error(reason)
       when reason in [
              :browser_launch_failed,
              :timeout,
              :access_denied,
              :invalid_grant,
              :cancelled
            ],
       do: reason

  defp sanitize_oauth_error(_other), do: :failed

  @spec teardown_oauth(Onboarding.t()) :: :ok
  defp teardown_oauth(%Onboarding{} = onboarding) do
    cancel_pending_oauth(onboarding)

    if is_reference(onboarding.oauth_owner_monitor) do
      Process.demonitor(onboarding.oauth_owner_monitor, [:flush])
    end

    if onboarding.oauth_owner_owned? and is_pid(onboarding.oauth_owner) do
      safe_stop_owner(onboarding.oauth_owner)
    end

    :ok
  end

  @spec safe_stop_owner(pid()) :: :ok
  defp safe_stop_owner(pid) do
    GenServer.stop(pid, :normal)
  catch
    :exit, _reason -> :ok
  end

  @spec cancel_pending_oauth(Onboarding.t(), timeout()) ::
          :ok | :already_committed | :pending_cancel
  defp cancel_pending_oauth(onboarding, timeout \\ @oauth_cancel_timeout)

  defp cancel_pending_oauth(
         %Onboarding{oauth_worker_pid: worker, oauth_owner: owner, oauth_ref: ref},
         timeout
       )
       when is_reference(ref) do
    if is_pid(worker), do: send(worker, {:connection_cancelled, ref})
    if owner != nil, do: safe_oauth_cancel(owner, ref, timeout), else: :ok
  end

  defp cancel_pending_oauth(_onboarding, _timeout), do: :ok

  @spec safe_oauth_cancel(GenServer.server(), reference(), timeout()) ::
          :ok | :already_committed | :pending_cancel
  defp safe_oauth_cancel(owner, ref, timeout) do
    OAuthOwner.cancel(owner, ref, timeout)
  catch
    :exit, {:timeout, _call} -> :pending_cancel
    :exit, _reason -> :ok
  end

  @spec run_gateway_verify(state(), Onboarding.t(), keyword()) :: state()
  defp run_gateway_verify(state, onboarding, opts) do
    cred_opts = Keyword.get(opts, :credential_opts, [])
    route_registry = Keyword.get(opts, :route_registry, InferenceRouteRegistry)
    verify_fun = Keyword.get(opts, :verify_fun)
    caller = Keyword.get(opts, :notify_pid, self())

    secret = onboarding.gateway_token

    draft = %{
      name: onboarding.gateway_name,
      base_url: onboarding.gateway_base_url,
      manual_models: onboarding.gateway_manual_models
    }

    with {:ok, secret} <- require_gateway_token(secret),
         {:ok, %ModelGateway{} = gateway} <-
           OnboardingWriter.build_gateway(draft,
             config_path: onboarding.config_path,
             gui_settings_path: onboarding.gui_settings_path,
             route_registry: route_registry,
             credential_opts: cred_opts
           ) do
      ref = make_ref()
      fp = Onboarding.gateway_draft_fingerprint(onboarding)

      _ =
        Task.start(fn ->
          Process.flag(:sensitive, true)
          result = invoke_gateway_verify(verify_fun, secret, gateway)
          send(caller, {:onboarding_gateway_verify_result, ref, fp, result})
        end)

      put_onboarding(state, Onboarding.start_gateway_verify(onboarding, ref))
    else
      {:error, reason} ->
        put_onboarding(state, %{onboarding | gateway_validation_error: reason})
    end
  end

  @spec invoke_gateway_verify(
          (ModelGateway.t(), Secret.t() -> term()) | nil,
          Secret.t(),
          ModelGateway.t()
        ) ::
          {:ok, [String.t()]} | {:error, term()}
  defp invoke_gateway_verify(nil, secret, gateway), do: Secret.verify_gateway(secret, gateway)

  defp invoke_gateway_verify(fun, secret, gateway) when is_function(fun, 2),
    do: fun.(gateway, secret)

  @spec require_gateway_token(Secret.t() | nil) :: {:ok, Secret.t()} | {:error, String.t()}
  defp require_gateway_token(secret) do
    if Secret.non_empty?(secret),
      do: {:ok, secret},
      else: {:error, "Enter a bearer token to verify /models."}
  end

  @spec oauth_signed_in?(String.t()) :: boolean()
  defp oauth_signed_in?(path) do
    provider_key = OAuth.provider_key()

    with {:ok, bytes} when bytes != "" <- File.read(path),
         {:ok, map} when is_map(map) <- JSON.decode(bytes),
         entry when is_map(entry) <- Map.get(map, provider_key),
         access when is_binary(access) and access != "" <-
           Map.get(entry, "access") || Map.get(entry, "access_token") do
      true
    else
      _absent -> false
    end
  end

  @spec api_key_provider_label(String.t()) :: String.t()
  defp api_key_provider_label(id) do
    case Enum.find(Onboarding.api_key_providers(), &(&1.id == id)) do
      %{label: label} -> label
      nil -> String.capitalize(id)
    end
  end

  @spec maybe_put_opt(keyword(), keyword(), atom()) :: keyword()
  defp maybe_put_opt(target, source, key) do
    if Keyword.has_key?(source, key),
      do: Keyword.put(target, key, Keyword.fetch!(source, key)),
      else: target
  end

  # ── State helpers ─────────────────────────────────────────────────────────

  @spec current_onboarding(state()) :: Onboarding.t() | nil
  defp current_onboarding(%EditorState{
         shell_runtime: %Runtime{state: %ShellState{modal: {:onboarding, %Onboarding{} = onb}}}
       }),
       do: onb

  defp current_onboarding(_state), do: nil

  @spec with_idle_onboarding(state(), (Onboarding.t() -> state())) :: state()
  defp with_idle_onboarding(state, fun) do
    with_onboarding(state, fn onboarding ->
      if Onboarding.saving?(onboarding), do: state, else: fun.(onboarding)
    end)
  end

  @spec with_onboarding(state(), (Onboarding.t() -> state())) :: state()
  defp with_onboarding(
         %EditorState{
           shell_runtime: %Runtime{state: %ShellState{modal: {:onboarding, %Onboarding{} = onb}}}
         },
         fun
       ) do
    fun.(onb)
  end

  defp with_onboarding(state, _fun), do: state

  @spec update_onboarding(state(), (Onboarding.t() -> Onboarding.t())) :: state()
  defp update_onboarding(state, fun) do
    with_onboarding(state, fn
      %Onboarding{saving?: true} -> state
      onboarding -> put_onboarding(state, fun.(onboarding))
    end)
  end

  @spec put_onboarding(state(), Onboarding.t()) :: state()
  defp put_onboarding(state, %Onboarding{} = onboarding) do
    ModalWorkflow.transition(state, {:onboarding, onboarding})
  end

  @spec capture_snapshot(state()) :: Onboarding.rollback_snapshot()
  defp capture_snapshot(%EditorState{} = state) do
    opts = state.interaction.options_server
    open_seq = System.unique_integer([:monotonic, :positive])

    preview_seqs =
      Map.new(
        [:editing_model, :theme, :font_family, :font_size, :font_ligatures],
        &{&1, open_seq}
      )

    %{
      editing_model: safe_option(opts, :editing_model, state.interaction.editing_model),
      theme: safe_option(opts, :theme, state.appearance.theme.name || :catppuccin_frappe),
      font_family: safe_option(opts, :font_family, "Menlo"),
      font_size: safe_option(opts, :font_size, 13),
      font_ligatures: safe_option(opts, :font_ligatures, true),
      font_size_override: state.appearance.font_size_override,
      agent_model: safe_option(opts, :agent_model, nil),
      mcp_server: safe_option(opts, :mcp_server, :off),
      agent_tool_approval: safe_option(opts, :agent_tool_approval, :none),
      agent_sandbox_enabled: safe_option(opts, :agent_sandbox_enabled, false),
      preview_seqs: preview_seqs
    }
  end

  @spec maybe_dispatch_finish_bootstrap(Onboarding.t(), keyword(), boolean()) :: Onboarding.t()
  defp maybe_dispatch_finish_bootstrap(%Onboarding{steps: steps} = onboarding, opts, hold_result?) do
    should_dispatch? =
      :integrations in steps and
        (not hold_result? or Keyword.has_key?(opts, :bootstrap_fun))

    if should_dispatch? do
      before = onboarding.integrations.dispatched_remote_ids
      updated = IntegrationsCommands.dispatch_bootstrap_hosts(onboarding, opts)

      if updated.integrations.dispatched_remote_ids != before do
        %{
          updated
          | extras: MingaEditor.State.Onboarding.Extras.mark_ssh_dispatched(updated.extras)
        }
      else
        updated
      end
    else
      onboarding
    end
  end

  @spec restore_snapshot(state(), Onboarding.rollback_snapshot()) :: state()
  defp restore_snapshot(%EditorState{} = state, snapshot) do
    opts = state.interaction.options_server
    preview_seqs = Map.get(snapshot, :preview_seqs, %{})

    editing_model_changed? =
      option_changed_since?(opts, :editing_model, Map.get(preview_seqs, :editing_model))

    theme_changed? = option_changed_since?(opts, :theme, Map.get(preview_seqs, :theme))

    font_size_changed? =
      option_changed_since?(opts, :font_size, Map.get(preview_seqs, :font_size))

    restore_unmodified_option(opts, :editing_model, snapshot.editing_model, preview_seqs)
    restore_unmodified_option(opts, :theme, snapshot.theme, preview_seqs)
    restore_unmodified_option(opts, :font_family, snapshot.font_family, preview_seqs)
    restore_unmodified_option(opts, :font_size, snapshot.font_size, preview_seqs)
    restore_unmodified_option(opts, :font_ligatures, snapshot.font_ligatures, preview_seqs)

    editing_model =
      if editing_model_changed?,
        do: safe_option(opts, :editing_model, snapshot.editing_model),
        else: snapshot.editing_model

    theme_id =
      if theme_changed?,
        do: safe_option(opts, :theme, snapshot.theme),
        else: snapshot.theme

    font_size_override = if font_size_changed?, do: nil, else: snapshot.font_size_override

    state =
      state
      |> EditorState.set_editing_model(editing_model)
      |> put_font_size_override(font_size_override)

    state =
      case Theme.get(theme_id) do
        {:ok, %Theme{} = theme} -> apply_theme_live(state, theme)
        :error -> state
      end

    Startup.send_font_config(state)
    EditorState.reset_frontend_render_state(state)
  end

  @spec maybe_preview(state(), Onboarding.t(), (state() -> state())) :: state()
  defp maybe_preview(state, %Onboarding{config_saved?: true}, _preview_fun), do: state
  defp maybe_preview(state, _onboarding, preview_fun), do: preview_fun.(state)

  @spec restore_unmodified_option(
          Options.server(),
          Options.option_name(),
          term(),
          %{atom() => pos_integer()}
        ) :: :ok
  defp restore_unmodified_option(opts, key, value, preview_seqs) do
    unless option_changed_since?(opts, key, Map.get(preview_seqs, key)) do
      safe_set(opts, key, value)
    end

    :ok
  end

  @spec preview_editing_model(state(), :vim | :cua) :: state()
  defp preview_editing_model(%EditorState{} = state, model) do
    state
    |> safe_preview_set(:editing_model, model)
    |> EditorState.set_editing_model(model)
  end

  @spec preview_theme(state(), atom(), Theme.t()) :: state()
  defp preview_theme(%EditorState{} = state, theme_atom, %Theme{} = theme) do
    state
    |> safe_preview_set(:theme, theme_atom)
    |> apply_theme_live(theme)
  end

  @spec apply_theme_live(state(), Theme.t()) :: state()
  defp apply_theme_live(state, %Theme{} = theme) do
    state
    |> EditorState.apply_theme(theme)
    |> AgentLifecycle.restyle_transcript()
    |> MingaEditor.Shell.Traditional.TaskReviewWorkflow.restyle()
  end

  @spec preview_font(state(), Onboarding.t(), [atom()]) :: state()
  defp preview_font(%EditorState{} = state, %Onboarding{} = onboarding, keys) do
    state =
      Enum.reduce(keys, state, fn
        :font_family, acc ->
          safe_preview_set(acc, :font_family, Onboarding.effective_font_family(onboarding))

        :font_size, acc ->
          safe_preview_set(acc, :font_size, onboarding.font_size)

        :font_ligatures, acc ->
          safe_preview_set(acc, :font_ligatures, onboarding.font_ligatures?)
      end)

    font_size_override = preview_font_size_override(state, onboarding, keys)

    state = %{
      state
      | appearance: Appearance.override_font_size(state.appearance, font_size_override)
    }

    Startup.send_font_config(state)
    EditorState.reset_frontend_render_state(state)
  end

  @spec apply_committed_draft(
          state(),
          OnboardingWriter.options_map(),
          [OnboardingWriter.managed_option_key()],
          boolean(),
          boolean()
        ) :: state()
  defp apply_committed_draft(%EditorState{} = state, draft, clear_options, loader_ran?, reloaded?) do
    opts = state.interaction.options_server

    # When the real Loader ran, project its authoritative effective values (respecting after.exs)
    # instead of reapplying the wizard draft over higher-precedence config sources.
    effective_model =
      if loader_ran? do
        safe_option(opts, :editing_model, state.interaction.editing_model)
      else
        Enum.each(draft, fn {key, value} -> safe_set(opts, key, value) end)

        if :agent_model in clear_options and not Map.has_key?(draft, :agent_model) and
             not reloaded? do
          safe_set(opts, :agent_model, nil)
        end

        Map.get(draft, :editing_model)
      end

    effective_theme =
      if loader_ran?, do: safe_option(opts, :theme, nil), else: Map.get(draft, :theme)

    state =
      if effective_model in [:vim, :cua] do
        state
        |> EditorState.set_editing_model(effective_model)
        |> apply_committed_home_focus(effective_model)
      else
        state
      end

    state = put_font_size_override(state, nil)

    state =
      if is_atom(effective_theme) and effective_theme != nil do
        case Theme.get(effective_theme) do
          {:ok, %Theme{} = theme} -> apply_theme_live(state, theme)
          :error -> state
        end
      else
        state
      end

    Startup.send_font_config(state)
    EditorState.reset_frontend_render_state(state)
  end

  @spec preview_font_size_override(state(), Onboarding.t(), [atom()]) :: pos_integer() | nil
  defp preview_font_size_override(state, onboarding, keys) do
    if :font_size in keys do
      onboarding.font_size
    else
      opts = state.interaction.options_server

      if option_changed_since?(opts, :font_size, preview_seq(state, :font_size)),
        do: nil,
        else: onboarding.font_size
    end
  end

  @spec safe_preview_set(state(), atom(), term()) :: state()
  defp safe_preview_set(%EditorState{} = state, key, value) do
    opts = state.interaction.options_server

    update_onboarding_snapshot(state, fn snapshot ->
      preview_seqs = Map.get(snapshot, :preview_seqs, %{})
      snapshot = maybe_refresh_external_baseline(snapshot, opts, key, preview_seqs)
      safe_set(opts, key, value)
      seq = System.unique_integer([:monotonic, :positive])
      Map.put(snapshot, :preview_seqs, Map.put(preview_seqs, key, seq))
    end)
  end

  @spec maybe_refresh_external_baseline(
          Onboarding.rollback_snapshot(),
          Options.server(),
          atom(),
          %{atom() => pos_integer()}
        ) :: Onboarding.rollback_snapshot()
  defp maybe_refresh_external_baseline(snapshot, opts, key, preview_seqs) do
    if option_changed_since?(opts, key, Map.get(preview_seqs, key)) do
      external_val = safe_option(opts, key, Map.get(snapshot, key))

      snapshot
      |> Map.put(key, external_val)
      |> maybe_clear_snapshot_font_override(key)
    else
      snapshot
    end
  end

  @spec maybe_clear_snapshot_font_override(Onboarding.rollback_snapshot(), atom()) ::
          Onboarding.rollback_snapshot()
  defp maybe_clear_snapshot_font_override(snapshot, :font_size),
    do: Map.put(snapshot, :font_size_override, nil)

  defp maybe_clear_snapshot_font_override(snapshot, _key), do: snapshot

  @spec preview_seq(state(), atom()) :: integer() | nil
  defp preview_seq(state, key) do
    with_onboarding_snapshot(state, fn snapshot ->
      snapshot
      |> Map.get(:preview_seqs, %{})
      |> Map.get(key)
    end)
  end

  @spec update_onboarding_snapshot(
          state(),
          (Onboarding.rollback_snapshot() -> Onboarding.rollback_snapshot())
        ) :: state()
  defp update_onboarding_snapshot(state, fun) do
    with_onboarding(state, fn onboarding ->
      put_onboarding(state, %{onboarding | rollback_snapshot: fun.(onboarding.rollback_snapshot)})
    end)
  end

  @spec with_onboarding_snapshot(state(), (Onboarding.rollback_snapshot() -> term())) :: term()
  defp with_onboarding_snapshot(
         %EditorState{
           shell_runtime: %Runtime{state: %ShellState{modal: {:onboarding, %Onboarding{} = onb}}}
         },
         fun
       ) do
    fun.(onb.rollback_snapshot)
  end

  defp with_onboarding_snapshot(_state, _fun), do: nil

  @doc false
  @spec apply_committed_draft(state(), OnboardingWriter.options_map(), integer() | nil) :: state()
  def apply_committed_draft(%EditorState{} = state, draft, started_seq \\ nil) do
    opts = state.interaction.options_server

    Enum.each(OnboardingWriter.managed_keys(), fn key ->
      if Map.has_key?(draft, key) and not option_changed_since?(opts, key, started_seq) do
        safe_set(opts, key, Map.fetch!(draft, key))
      end
    end)

    editing_model = live_or_draft_option(opts, :editing_model, draft)
    theme_id = live_or_draft_option(opts, :theme, draft)

    state =
      state
      |> EditorState.set_editing_model(editing_model)
      |> apply_committed_home_focus(editing_model)
      |> put_font_size_override(nil)

    state =
      case Theme.get(theme_id) do
        {:ok, %Theme{} = theme} -> apply_theme_live(state, theme)
        :error -> state
      end

    Startup.send_font_config(state)
    EditorState.reset_frontend_render_state(state)
  end

  @spec apply_committed_home_focus(state(), :vim | :cua) :: state()
  defp apply_committed_home_focus(state, editing_model) do
    if Launchpad.default_composer_focused?(editing_model) do
      LaunchpadCommands.focus_composer(state)
    else
      state
    end
  end

  @spec option_changed_since?(Options.server(), OnboardingWriter.managed_key(), integer() | nil) ::
          boolean()
  defp option_changed_since?(_opts, _key, nil), do: false
  defp option_changed_since?(nil, _key, _started_seq), do: false

  defp option_changed_since?(opts, key, started_seq) when is_integer(started_seq) do
    Options.changed_since?(opts, key, started_seq)
  end

  @spec live_or_draft_option(
          Options.server(),
          OnboardingWriter.managed_key(),
          OnboardingWriter.options_map()
        ) :: term()
  defp live_or_draft_option(opts, key, draft) do
    Options.get(opts, key)
  rescue
    ArgumentError -> Map.get(draft, key)
  catch
    :exit, _ -> Map.get(draft, key)
  end

  @spec put_font_size_override(state(), pos_integer() | nil) :: state()
  defp put_font_size_override(%EditorState{} = state, size) do
    %{state | appearance: Appearance.override_font_size(state.appearance, size)}
  end

  @spec resolve_theme_atom(String.t()) :: {:ok, atom()} | :error
  defp resolve_theme_atom(theme_id) do
    atom = String.to_existing_atom(theme_id)

    case Theme.get(atom) do
      {:ok, _theme} -> {:ok, atom}
      :error -> :error
    end
  rescue
    ArgumentError -> :error
  end

  @spec resolved_config_path() :: String.t()
  defp resolved_config_path, do: OnboardingWriter.config_path()

  @spec resolved_gui_settings_path() :: String.t()
  defp resolved_gui_settings_path, do: Loader.gui_settings_path()

  @spec resolve_external_agent_model(
          GenServer.server() | nil,
          String.t(),
          String.t(),
          String.t() | nil,
          OnboardingWriter.hydrated_block(),
          Onboarding.rollback_snapshot()
        ) :: {:ok, String.t() | nil | :dynamic, String.t()} | :none
  defp resolve_external_agent_model(
         loader_server,
         config_path,
         gui_settings_path,
         project_config_path,
         hydrated,
         snapshot
       ) do
    case matching_loader_agent_model_stage(loader_server, config_path) do
      {:ok, :after} ->
        {:ok, Map.get(snapshot, :agent_model), "after.exs"}

      {:ok, :gui_settings} ->
        {:ok, Map.get(snapshot, :agent_model), "gui_settings.exs"}

      {:ok, :project} ->
        {:ok, Map.get(snapshot, :agent_model), ".minga.exs"}

      {:ok, :config_managed} ->
        :none

      {:ok, :config} ->
        resolve_config_stage_agent_model(config_path, hydrated, Map.get(snapshot, :agent_model))

      {:ok, nil} ->
        :none

      :unavailable ->
        OnboardingWriter.external_agent_model_source(
          config_path,
          gui_settings_path,
          project_config_path
        )
    end
  end

  @spec matching_loader_agent_model_stage(GenServer.server() | nil, String.t()) ::
          {:ok, :config | :config_managed | :project | :gui_settings | :after | nil}
          | :unavailable
  defp matching_loader_agent_model_stage(nil, _config_path), do: :unavailable

  defp matching_loader_agent_model_stage(loader_server, config_path) do
    if Path.expand(Loader.config_path(loader_server)) == Path.expand(config_path) do
      {:ok, Loader.agent_model_source(loader_server)}
    else
      :unavailable
    end
  catch
    :exit, _reason -> :unavailable
  end

  @spec resolve_config_stage_agent_model(
          String.t(),
          OnboardingWriter.hydrated_block(),
          String.t() | nil
        ) :: {:ok, String.t() | nil, String.t()} | :none
  defp resolve_config_stage_agent_model(config_path, hydrated, effective) do
    if effective == "apple:system" or OnboardingWriter.managed_block_agent_model?(hydrated) do
      {:ok, effective, OnboardingWriter.display_path(config_path)}
    else
      :none
    end
  end

  @spec active_project_config_path(GenServer.server() | nil) :: String.t() | nil
  defp active_project_config_path(nil), do: nil

  defp active_project_config_path(loader_server) do
    case Loader.project_config(loader_server) do
      {:loaded, _root, files, _left_out} ->
        Enum.find(files, &(Path.basename(&1) == ".minga.exs"))

      _other ->
        nil
    end
  catch
    :exit, _ -> nil
  end

  @spec resolved_session_dir() :: String.t()
  defp resolved_session_dir do
    Path.join(
      System.get_env("XDG_DATA_HOME") || Path.expand("~/.local/share"),
      "minga/sessions"
    )
  end

  @spec safe_known_projects(state()) :: [term()]
  defp safe_known_projects(%EditorState{interaction: %{project_server: server}}) do
    Project.known_projects(server)
  catch
    :exit, _ -> []
  end

  @spec safe_option(Options.server(), Options.option_name(), term()) :: term()
  defp safe_option(server, name, fallback) do
    Options.get(server, name)
  catch
    :exit, _ -> fallback
  end

  @spec safe_set(Options.server(), Options.option_name(), term()) :: :ok
  defp safe_set(server, name, value) do
    _ = Options.set(server, name, value)
    :ok
  catch
    :exit, _ -> :ok
  end
end
