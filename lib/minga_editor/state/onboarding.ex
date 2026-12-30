defmodule MingaEditor.State.Onboarding do
  @moduledoc """
  BEAM-owned state machine for the `Servus.` onboarding wizard (#6085, #6172).

  Separates implementing `:ai`, `:integrations`, and `:extras` machinery from exposing them to desktop frontends via `enabled_steps/1`. Both `:macos` and `:gtk4` enable `:ai` (`#6173`, `#6175`) and `:integrations` (`#6176`, `#6178`), and `:gtk4` enables `:extras` (`#6180`). Unit tests can pass `steps: [:keys, :appearance, :ai, :integrations, :extras]` explicitly.

  Owns the active step, completion flags, pre-wizard rollback snapshot, text-input focus isolation flags, inline `save_error`, draft options, frontend-reported monospace fonts, `custom_font_status`, `6..72 pt` font-size clamping, Step 3 AI/plugin/Apple/OAuth/API-key/gateway draft state, and the shared `FinishResult`.
  """

  alias Minga.Config.OnboardingExtensions
  alias Minga.Config.OnboardingWriter
  alias Minga.RenderModel.UI.Onboarding.AiPlugin
  alias Minga.RenderModel.UI.Onboarding.ApiKeyProvider
  alias Minga.RenderModel.UI.Onboarding.AppearanceSection
  alias Minga.RenderModel.UI.Onboarding.AppleIntelligence
  alias Minga.RenderModel.UI.Onboarding.ConfigPreviewLine
  alias Minga.RenderModel.UI.Onboarding.FinishResult
  alias Minga.RenderModel.UI.Onboarding.FontOption
  alias Minga.RenderModel.UI.Onboarding.Gateway
  alias Minga.RenderModel.UI.Onboarding.GatewayModel
  alias Minga.RenderModel.UI.Onboarding.OAuthState
  alias Minga.RenderModel.UI.Onboarding.SavedApiKey
  alias Minga.RenderModel.UI.Onboarding.Token
  alias MingaAgent.Credentials
  alias MingaAgent.Credentials.Secret
  alias MingaAgent.ModelGateway

  alias MingaEditor.State.Onboarding.Extras
  alias MingaEditor.State.Onboarding.Integrations

  @steps [:keys, :appearance]
  @all_supported_steps [:keys, :appearance, :ai, :integrations, :extras]
  @min_font_size 6
  @max_font_size 72
  @bundled_fonts []
  @fallback_font "monospace"
  @bundled_themes [:catppuccin_frappe, :catppuccin_latte, :astrodark]
  @apple_model_id "apple:system"

  @api_key_providers [
    %ApiKeyProvider{id: "anthropic", label: "Anthropic", placeholder: "Anthropic API key"},
    %ApiKeyProvider{id: "openai", label: "OpenAI", placeholder: "OpenAI API key"},
    %ApiKeyProvider{id: "google", label: "Google", placeholder: "Google API key"}
  ]

  @type step_id :: :keys | :appearance | :ai | :integrations | :extras
  @type origin :: :first_run | :setup
  @type platform :: :macos | :gtk4 | atom()
  @type custom_font_status :: AppearanceSection.custom_font_status()

  @type rollback_snapshot :: %{
          required(:editing_model) => :vim | :cua,
          required(:theme) => atom(),
          required(:font_family) => String.t(),
          required(:font_size) => pos_integer(),
          required(:font_ligatures) => boolean(),
          required(:font_size_override) => pos_integer() | nil,
          optional(:agent_model) => String.t() | nil,
          optional(:mcp_server) => Integrations.mcp_mode(),
          optional(:agent_tool_approval) => :none | :destructive | :all,
          optional(:agent_sandbox_enabled) => boolean(),
          optional(:preview_seqs) => %{atom() => pos_integer()}
        }

  @type first_run_facts :: %{
          required(:backend) => atom(),
          required(:gui?) => boolean(),
          required(:startup_file) => String.t() | nil,
          required(:startup_directory) => String.t() | nil,
          required(:config_path) => String.t(),
          required(:gui_settings_path) => String.t(),
          required(:known_projects) => [term()],
          required(:session_dir) => String.t(),
          optional(:storyboard?) => boolean(),
          optional(:driver?) => boolean()
        }

  @type t :: %__MODULE__{
          steps: [step_id()],
          active_step: step_id(),
          completed_steps: MapSet.t(step_id()),
          origin: origin(),
          platform: platform(),
          config_path: String.t(),
          config_path_display: String.t(),
          gui_settings_path: String.t(),
          rollback_snapshot: rollback_snapshot(),
          editing_model: :vim | :cua,
          theme: atom(),
          font_family: String.t(),
          available_fonts: [String.t()],
          fonts_reported?: boolean(),
          custom_font_selected?: boolean(),
          custom_font_text: String.t(),
          custom_font_focused?: boolean(),
          custom_font_status: custom_font_status(),
          font_size: pos_integer(),
          font_ligatures?: boolean(),
          font_selection_seq: non_neg_integer(),
          saving?: boolean(),
          save_request_id: reference() | nil,
          save_error: String.t(),
          # AI input focus isolation
          ai_input_focused?: boolean(),
          # Curated official AI plugins
          initial_plugins: MapSet.t(OnboardingExtensions.extension_id()),
          selected_plugins: MapSet.t(OnboardingExtensions.extension_id()),
          plugin_cli_statuses: %{
            optional(OnboardingExtensions.extension_id()) => AiPlugin.cli_status()
          },
          cli_probe_ref: reference() | nil,
          # Apple Intelligence default-model option (macOS only)
          apple_visible?: boolean(),
          apple_status: AppleIntelligence.status(),
          apple_reason: String.t(),
          apple_selected?: boolean(),
          apple_source_label: String.t(),
          apple_touched?: boolean(),
          apple_probe_ref: reference() | nil,
          pre_wizard_agent_model: String.t() | nil,
          saved_wizard_agent_model: String.t() | nil,
          # ChatGPT OAuth (oauth.json)
          oauth_status: OAuthState.status(),
          oauth_error: String.t(),
          oauth_ref: reference() | nil,
          oauth_worker_pid: pid() | nil,
          oauth_owner: GenServer.server() | nil,
          oauth_owner_owned?: boolean(),
          oauth_owner_monitor: reference() | nil,
          # Direct API keys (credentials.json, BEAM-masked summaries only)
          saved_api_keys: [SavedApiKey.t()],
          # Company gateway (new-name-only draft)
          gateway_expanded?: boolean(),
          gateway_has_existing?: boolean(),
          gateway_existing_names: MapSet.t(String.t()),
          gateway_name: String.t(),
          gateway_base_url: String.t(),
          gateway_token: Secret.t() | nil,
          gateway_verify_status: Gateway.verify_status(),
          gateway_verify_error: String.t(),
          gateway_validation_error: String.t(),
          gateway_discovered_models: [GatewayModel.t()],
          gateway_manual_models: [GatewayModel.t()],
          gateway_verify_ref: reference() | nil,
          # Shared Finish execution state
          touched_options: MapSet.t(OnboardingWriter.managed_option_key()),
          saved_attempt: saved_attempt() | nil,
          finish: FinishResult.t(),
          finish_ref: reference() | nil,
          finish_monitor_ref: reference() | nil,
          config_saved?: boolean(),
          loader_applied?: boolean(),
          gateway_saved?: boolean(),
          # Integrations state
          integrations: Integrations.t(),
          # Extras state
          extras: Extras.t()
        }

  @type saved_attempt :: %{
          config_path: String.t(),
          digest: binary() | nil,
          options: OnboardingWriter.options_map(),
          clear_options: [OnboardingWriter.managed_option_key()],
          changed_extensions: [OnboardingExtensions.extension_id()],
          added_extensions: [OnboardingExtensions.extension_id()],
          removed_extensions: [OnboardingExtensions.extension_id()],
          switched_extensions: [OnboardingExtensions.extension_id()],
          gateway_saved?: boolean()
        }

  @derive {Inspect, except: [:gateway_token]}
  @enforce_keys [:config_path, :gui_settings_path, :rollback_snapshot]
  defstruct steps: @steps,
            active_step: :keys,
            completed_steps: MapSet.new(),
            origin: :setup,
            platform: :macos,
            config_path: "",
            config_path_display: "",
            gui_settings_path: "",
            rollback_snapshot: nil,
            editing_model: :vim,
            theme: :catppuccin_frappe,
            font_family: "Menlo",
            available_fonts: [],
            fonts_reported?: false,
            custom_font_selected?: false,
            custom_font_text: "",
            custom_font_focused?: false,
            custom_font_status: :empty,
            font_size: 13,
            font_ligatures?: true,
            font_selection_seq: 0,
            saving?: false,
            save_request_id: nil,
            save_error: "",
            ai_input_focused?: false,
            initial_plugins: MapSet.new(),
            selected_plugins: MapSet.new(),
            plugin_cli_statuses: %{},
            cli_probe_ref: nil,
            apple_visible?: false,
            apple_status: :checking,
            apple_reason: "",
            apple_selected?: false,
            apple_source_label: "",
            apple_touched?: false,
            apple_probe_ref: nil,
            pre_wizard_agent_model: nil,
            saved_wizard_agent_model: nil,
            oauth_status: :idle,
            oauth_error: "",
            oauth_ref: nil,
            oauth_worker_pid: nil,
            oauth_owner: nil,
            oauth_owner_owned?: false,
            oauth_owner_monitor: nil,
            saved_api_keys: [],
            gateway_expanded?: false,
            gateway_has_existing?: false,
            gateway_existing_names: MapSet.new(),
            gateway_name: "",
            gateway_base_url: "",
            gateway_token: nil,
            gateway_verify_status: :idle,
            gateway_verify_error: "",
            gateway_validation_error: "",
            gateway_discovered_models: [],
            gateway_manual_models: [],
            gateway_verify_ref: nil,
            touched_options: MapSet.new(),
            saved_attempt: nil,
            finish: %FinishResult{},
            finish_ref: nil,
            finish_monitor_ref: nil,
            config_saved?: false,
            loader_applied?: false,
            gateway_saved?: false,
            integrations: %Integrations{},
            extras: %Extras{}

  @doc "Returns the ordered list of steps exposed on desktop platforms by default."
  @spec steps() :: [step_id()]
  def steps, do: @steps

  @doc """
  Returns the ordered list of steps exposed to frontends on `platform`.

  Both `:macos` and `:gtk4` enable all five steps (`#6173`, `#6175`, `#6176`, `#6178`, `#6179`, `#6180`).
  """
  @spec enabled_steps(platform()) :: [step_id()]
  def enabled_steps(:macos), do: [:keys, :appearance, :ai, :integrations, :extras]
  def enabled_steps(:gtk4), do: [:keys, :appearance, :ai, :integrations, :extras]
  def enabled_steps(_other), do: [:keys, :appearance]

  @doc "Returns all step IDs implemented in BEAM state."
  @spec all_supported_steps() :: [step_id()]
  def all_supported_steps, do: @all_supported_steps

  @doc "Returns the default API key provider list offered on Step 3."
  @spec api_key_providers() :: [ApiKeyProvider.t()]
  def api_key_providers, do: @api_key_providers

  @doc "Returns true only for the three advertised Direct API provider IDs (`anthropic`, `openai`, `google`)."
  @spec allowed_api_key_provider?(String.t()) :: boolean()
  def allowed_api_key_provider?(provider_id) when is_binary(provider_id) do
    Enum.any?(@api_key_providers, &(&1.id == provider_id))
  end

  @doc "Returns the model spec written when Apple Intelligence is chosen as the new-conversation default."
  @spec apple_model_id() :: String.t()
  def apple_model_id, do: @apple_model_id

  @doc "Returns the bundled theme IDs rendered as cards on Step 2."
  @spec bundled_themes() :: [atom()]
  def bundled_themes, do: @bundled_themes

  @doc "Returns the coding font families bundled in the Minga distribution."
  @spec bundled_fonts() :: [String.t()]
  def bundled_fonts, do: @bundled_fonts

  @doc "Returns the minimum allowed onboarding font size in points."
  @spec min_font_size() :: pos_integer()
  def min_font_size, do: @min_font_size

  @doc "Returns the maximum allowed onboarding font size in points."
  @spec max_font_size() :: pos_integer()
  def max_font_size, do: @max_font_size

  @doc "Clamps a font size integer into `6..72` pt."
  @spec clamp_font_size(integer()) :: pos_integer()
  def clamp_font_size(size) when is_integer(size) do
    size |> max(@min_font_size) |> min(@max_font_size)
  end

  @doc """
  Evaluates the strict first-run gating rule.

  First-run onboarding opens ONLY when all four conditions hold:
  1. GUI launch (never `:headless`, never `:tui`, never Storyboard, never driver launch)
  2. No CLI file or directory argument
  3. Neither `config.exs` nor `gui_settings.exs` exists at the paths resolved by `Minga.Config.Loader`
  4. No known projects and no saved sessions exist
  """
  @spec should_auto_open?(first_run_facts()) :: boolean()
  def should_auto_open?(facts) when is_map(facts) do
    gui_launch?(facts) and
      no_cli_targets?(facts) and
      no_existing_config?(facts) and
      no_prior_usage?(facts)
  end

  @doc "Constructs a new onboarding state pre-populated from current options, rollback snapshot, and optional hydrated managed block."
  @spec new(keyword()) :: t()
  def new(opts) do
    snapshot = Keyword.fetch!(opts, :rollback_snapshot)
    config_path = Keyword.fetch!(opts, :config_path)
    gui_settings_path = Keyword.fetch!(opts, :gui_settings_path)
    origin = Keyword.get(opts, :origin, :setup)
    platform = Keyword.get(opts, :platform, :macos)
    step_list = Keyword.get_lazy(opts, :steps, fn -> enabled_steps(platform) end)
    available_fonts = normalize_fonts(Keyword.get(opts, :available_fonts, []))
    fonts_reported? = Keyword.get(opts, :fonts_reported?, available_fonts != [])
    clamped_size = clamp_font_size(snapshot.font_size)
    hydrated = Keyword.get(opts, :hydrated, OnboardingWriter.hydrate_file(config_path))
    initial_plugins = hydrated.extensions |> Map.keys() |> MapSet.new()
    saved_wizard_agent_model = Map.get(hydrated.options, :agent_model)
    pre_wizard_agent_model = Map.get(snapshot, :agent_model)

    project_config_path = Keyword.get(opts, :project_config_path)

    external_source =
      Keyword.get_lazy(opts, :external_agent_model, fn ->
        OnboardingWriter.external_agent_model_source(
          config_path,
          gui_settings_path,
          project_config_path
        )
      end)

    {apple_selected?, apple_source_label} =
      initial_apple_state(saved_wizard_agent_model, external_source, pre_wizard_agent_model)

    existing_gateways =
      Keyword.get_lazy(opts, :existing_gateway_names, fn -> MapSet.new(hydrated.gateways) end)

    saved_api_keys = Keyword.get(opts, :saved_api_keys, [])
    oauth_signed_in? = Keyword.get(opts, :oauth_signed_in?, false)
    oauth_owner = Keyword.get(opts, :oauth_owner)

    integrations =
      Integrations.new(
        saved_wizard_mcp_mode: Map.get(hydrated.options, :mcp_server),
        current_mcp_mode: Map.get(snapshot, :mcp_server),
        remote_hosts: Keyword.get(opts, :remote_hosts, [])
      )

    extras =
      Extras.new(
        saved_wizard_approval: Map.get(hydrated.options, :agent_tool_approval),
        current_approval: Map.get(snapshot, :agent_tool_approval),
        saved_wizard_sandbox: Map.get(hydrated.options, :agent_sandbox_enabled),
        current_sandbox: Map.get(snapshot, :agent_sandbox_enabled),
        sandbox_fail_if_unavailable: Keyword.get(opts, :sandbox_fail_if_unavailable, false),
        hydrated_extensions: hydrated.extensions
      )

    {font_family, custom_selected?, custom_text} =
      reconcile_font_choice(
        origin,
        snapshot.font_family,
        "",
        false,
        available_fonts,
        fonts_reported?
      )

    apple_visible? = platform == :macos

    %__MODULE__{
      steps: step_list,
      active_step: hd(step_list),
      completed_steps: MapSet.new(),
      origin: origin,
      platform: platform,
      config_path: config_path,
      config_path_display: OnboardingWriter.display_path(config_path),
      gui_settings_path: gui_settings_path,
      rollback_snapshot: snapshot,
      editing_model: snapshot.editing_model,
      theme: snapshot.theme,
      font_family: font_family,
      available_fonts: available_fonts,
      fonts_reported?: fonts_reported?,
      custom_font_selected?: custom_selected?,
      custom_font_text: custom_text,
      custom_font_focused?: false,
      custom_font_status: compute_font_status(custom_text, available_fonts),
      font_size: clamped_size,
      font_ligatures?: snapshot.font_ligatures,
      saving?: false,
      save_request_id: nil,
      save_error: "",
      initial_plugins: initial_plugins,
      selected_plugins: initial_plugins,
      plugin_cli_statuses: %{},
      apple_visible?: apple_visible?,
      apple_status: if(apple_visible?, do: :checking, else: :unavailable),
      apple_reason: if(apple_visible?, do: "", else: "Unavailable on non-macOS platforms"),
      apple_selected?: apple_selected?,
      apple_source_label: apple_source_label,
      apple_touched?: false,
      pre_wizard_agent_model: pre_wizard_agent_model,
      saved_wizard_agent_model: saved_wizard_agent_model,
      oauth_status: if(oauth_signed_in?, do: :signed_in, else: :idle),
      oauth_error: "",
      oauth_ref: nil,
      oauth_owner: oauth_owner,
      saved_api_keys: saved_api_keys,
      gateway_expanded?: false,
      gateway_has_existing?: MapSet.size(existing_gateways) > 0,
      gateway_existing_names: existing_gateways,
      integrations: integrations,
      extras: extras
    }
  end

  @doc "Returns true when a save or FinishRunner execution is currently in flight."
  @spec saving?(t()) :: boolean()
  def saving?(%__MODULE__{saving?: saving?} = state), do: saving? or finish_running?(state)

  @doc "Marks the wizard as actively saving for `request_id` and clears any stale error."
  @spec begin_save(t(), reference() | nil) :: t()
  def begin_save(%__MODULE__{} = state, request_id \\ nil)
      when is_reference(request_id) or is_nil(request_id) do
    running = %FinishResult{
      phase: :running,
      apply_outcome: :pending,
      status_text: "Saving setup...",
      recovery_text: "",
      restart_summary: "",
      can_retry?: false,
      can_open_home?: false,
      can_continue_to_home?: false
    }

    %{state | saving?: true, save_request_id: request_id, save_error: "", finish: running}
  end

  @doc "Ends an in-flight save with an inline error message and mirrors it into `finish`."
  @spec finish_save_error(t(), String.t()) :: t()
  def finish_save_error(%__MODULE__{} = state, message) when is_binary(message) do
    conflict? = rollback_conflict_error?(message)

    result = %FinishResult{
      phase: :failed,
      apply_outcome: :pending,
      status_text: if(conflict?, do: "Save failed; rollback needs review", else: "Save failed"),
      recovery_text: message,
      restart_summary: "",
      can_retry?: not conflict?,
      can_open_home?: false,
      can_continue_to_home?: false
    }

    %{state | saving?: false, save_request_id: nil, save_error: message, finish: result}
  end

  @doc "Clears the saving flag without modifying `save_error`."
  @spec clear_saving(t()) :: t()
  def clear_saving(%__MODULE__{finish: %FinishResult{phase: :running}, finish_ref: nil} = state) do
    %{state | saving?: false, save_request_id: nil, finish: %FinishResult{}}
  end

  def clear_saving(%__MODULE__{} = state) do
    %{state | saving?: false, save_request_id: nil}
  end

  @doc "Returns true when a save error reports an incomplete or ambiguous rollback conflict."
  @spec rollback_conflict_error?(String.t()) :: boolean()
  def rollback_conflict_error?(message) when is_binary(message) do
    String.contains?(message, "incomplete rollback") or
      String.contains?(message, "Recovery:") or
      String.contains?(message, "left in place")
  end

  @finish_runner_opts [
    :loader_server,
    :hold_finish_result?,
    :reload_fun,
    :restart_reason_fun,
    :claim_gateway_fun,
    :after_credential_hook,
    :on_saved_fun,
    :reconfigure_mcp_fun,
    :mcp_apply_fun,
    :cli_install_fun,
    :cli_inspect_fun,
    :sandbox_probe_fun
  ]

  @doc "Returns true when Finish should run through the shared Step 3/4/5 `FinishRunner` rather than the pure Slice 1 `OnboardingSave` path."
  @spec step3_finish?(t(), keyword()) :: boolean()
  def step3_finish?(%__MODULE__{steps: steps}, opts) do
    Enum.any?(steps, &(&1 in [:ai, :integrations, :extras])) or
      Enum.any?(@finish_runner_opts, &Keyword.has_key?(opts, &1))
  end

  @doc "Returns true while Finish is actively running (locking navigation and duplicate submissions)."
  @spec finish_running?(t()) :: boolean()
  def finish_running?(%__MODULE__{finish: %FinishResult{phase: :running}}), do: true
  def finish_running?(%__MODULE__{}), do: false

  @doc "Builds the shared Finish task-plan input map used for both idle `ON FINISH` preview and execution."
  @spec finish_plan_info(t()) :: map()
  def finish_plan_info(%__MODULE__{} = onboarding) do
    has_mcp_harnesses? =
      :integrations in onboarding.steps and
        onboarding.integrations.mcp_mode != :off and
        Integrations.selected_harness_ids(onboarding.integrations) != []

    %{
      reuse_plan?: onboarding.config_saved?,
      has_gateway?: gateway_commit(onboarding) != nil,
      changed_extensions: changed_extensions(onboarding),
      added_extensions: added_extensions(onboarding),
      removed_extensions: removed_extensions(onboarding),
      switched_extensions: switched_extensions(onboarding),
      install_cli?: onboarding.extras.install_cli?,
      cli_already_installed?: onboarding.extras.cli_already_installed?,
      has_mcp_harnesses?: has_mcp_harnesses?,
      has_ssh_bootstrap?: Integrations.pending_bootstrap_hosts(onboarding.integrations) != []
    }
  end

  @doc "Returns the 0-based index of the active step."
  @spec active_step_index(t()) :: non_neg_integer()
  def active_step_index(%__MODULE__{steps: steps, active_step: active}) do
    Enum.find_index(steps, &(&1 == active)) || 0
  end

  @doc "Returns true when the active step is the final registered step."
  @spec final_step?(t()) :: boolean()
  def final_step?(%__MODULE__{steps: steps, active_step: active}) do
    final_step_match?(steps, active)
  end

  @spec final_step_match?([step_id()], step_id()) :: boolean()
  defp final_step_match?([step], step), do: true
  defp final_step_match?([_head | rest], active), do: final_step_match?(rest, active)
  defp final_step_match?([], _active), do: false

  @doc "Returns the effective font family to preview live (falling back to monospace when custom font is empty or not found)."
  @spec effective_font_family(t()) :: String.t()
  def effective_font_family(
        %__MODULE__{custom_font_selected?: true, custom_font_status: :found} = state
      ),
      do: String.trim(state.custom_font_text)

  def effective_font_family(%__MODULE__{custom_font_selected?: true}),
    do: @fallback_font

  def effective_font_family(%__MODULE__{font_family: family}), do: family

  @doc "Returns the font family value to persist to `config.exs`."
  @spec persisted_font_family(t()) :: String.t()
  def persisted_font_family(
        %__MODULE__{custom_font_selected?: true, custom_font_text: text} = state
      ) do
    trimmed = String.trim(text)
    if trimmed == "", do: state.font_family, else: trimmed
  end

  def persisted_font_family(%__MODULE__{font_family: family}), do: family

  @doc "Returns the map of managed options to preview and persist in `config.exs`."
  @spec draft_options(t()) :: OnboardingWriter.options_map()
  def draft_options(%__MODULE__{} = state) do
    all = %{
      editing_model: state.editing_model,
      theme: state.theme,
      font_family: persisted_font_family(state),
      font_size: state.font_size,
      font_ligatures: state.font_ligatures?
    }

    base =
      if state.origin == :setup do
        Map.take(all, MapSet.to_list(state.touched_options))
      else
        all
      end

    base
    |> maybe_put_agent_model(state)
    |> maybe_put_mcp_server(state)
    |> maybe_put_extras_options(state)
  end

  @spec maybe_put_agent_model(OnboardingWriter.options_map(), t()) ::
          OnboardingWriter.options_map()
  defp maybe_put_agent_model(base, %__MODULE__{apple_touched?: false}), do: base

  defp maybe_put_agent_model(base, %__MODULE__{
         apple_selected?: true,
         apple_source_label: ""
       }) do
    Map.put(base, :agent_model, @apple_model_id)
  end

  defp maybe_put_agent_model(base, %__MODULE__{
         apple_selected?: false,
         saved_wizard_agent_model: nil,
         pre_wizard_agent_model: model
       })
       when is_binary(model) and model != @apple_model_id do
    Map.put(base, :agent_model, model)
  end

  defp maybe_put_agent_model(base, _state), do: base

  @spec maybe_put_mcp_server(OnboardingWriter.options_map(), t()) ::
          OnboardingWriter.options_map()
  defp maybe_put_mcp_server(base, %__MODULE__{} = state) do
    if :integrations in state.steps and
         (state.origin == :first_run or state.integrations.mcp_touched?) do
      Map.put(base, :mcp_server, state.integrations.mcp_mode)
    else
      base
    end
  end

  @spec maybe_put_extras_options(OnboardingWriter.options_map(), t()) ::
          OnboardingWriter.options_map()
  defp maybe_put_extras_options(base, %__MODULE__{steps: steps, extras: extras} = state) do
    if :extras in steps do
      base
      |> maybe_put_approval(state.origin, extras)
      |> maybe_put_sandbox(state.origin, extras)
    else
      base
    end
  end

  @spec maybe_put_approval(OnboardingWriter.options_map(), origin(), Extras.t()) ::
          OnboardingWriter.options_map()
  defp maybe_put_approval(base, origin, %Extras{} = extras) do
    cond do
      extras.approval_touched? ->
        Map.put(base, :agent_tool_approval, Extras.approval_mode_to_option(extras.approval_mode))

      origin == :first_run and extras.approval_mode != :all_preserved ->
        Map.put(base, :agent_tool_approval, Extras.approval_mode_to_option(extras.approval_mode))

      true ->
        base
    end
  end

  @spec maybe_put_sandbox(OnboardingWriter.options_map(), origin(), Extras.t()) ::
          OnboardingWriter.options_map()
  defp maybe_put_sandbox(base, origin, %Extras{} = extras) do
    if extras.sandbox_touched? or origin == :first_run do
      Map.put(base, :agent_sandbox_enabled, extras.sandbox_enabled?)
    else
      base
    end
  end

  @doc "Returns the complete `OnboardingWriter.managed_changes()` map for preview and Finish."
  @spec draft_changes(t()) :: OnboardingWriter.managed_changes()
  def draft_changes(%__MODULE__{} = state) do
    options = draft_options(state)

    clear_options =
      if state.apple_touched? and not state.apple_selected? and
           state.saved_wizard_agent_model == @apple_model_id do
        [:agent_model]
      else
        []
      end

    add_extensions = added_extensions(state)
    remove_extensions = removed_extensions(state)
    switch_extensions = switched_extensions(state)
    new_gateway = verified_gateway_struct(state)

    %{
      options: options,
      clear_options: clear_options,
      add_extensions: add_extensions,
      remove_extensions: remove_extensions,
      switch_extensions: switch_extensions,
      extension_source: state.extras.extension_source,
      new_gateway: new_gateway
    }
  end

  @doc "Returns curated AI/editor extension IDs newly selected in this wizard session."
  @spec added_extensions(t()) :: [OnboardingExtensions.extension_id()]
  def added_extensions(%__MODULE__{} = state) do
    state.selected_plugins
    |> MapSet.difference(state.initial_plugins)
    |> MapSet.to_list()
    |> Enum.sort()
  end

  @doc "Returns curated AI/editor extension IDs deselected in this wizard session."
  @spec removed_extensions(t()) :: [OnboardingExtensions.extension_id()]
  def removed_extensions(%__MODULE__{} = state) do
    state.initial_plugins
    |> MapSet.difference(state.selected_plugins)
    |> MapSet.to_list()
    |> Enum.sort()
  end

  @doc "Returns existing selected extensions whose source is being switched between Hex and Git."
  @spec switched_extensions(t()) :: [OnboardingExtensions.extension_id()]
  def switched_extensions(%__MODULE__{} = state) do
    Extras.switched_extensions(state.extras, state.initial_plugins, state.selected_plugins)
  end

  @doc "Returns the sorted union of added, removed, and source-switched curated extension IDs."
  @spec changed_extensions(t()) :: [OnboardingExtensions.extension_id()]
  def changed_extensions(%__MODULE__{} = state) do
    (added_extensions(state) ++ removed_extensions(state) ++ switched_extensions(state))
    |> Enum.uniq()
    |> Enum.sort()
  end

  @doc "Returns the overlay keys explicitly owned/changed by this wizard attempt."
  @spec overlay_keys_to_clear(t()) :: [OnboardingWriter.managed_option_key()]
  def overlay_keys_to_clear(%__MODULE__{} = state) do
    changes = draft_changes(state)
    OnboardingWriter.overlay_keys_to_clear(changes.options, changes.clear_options)
  end

  @doc "Returns true if any text input inside onboarding holds focus."
  @spec text_input_focused?(t()) :: boolean()
  def text_input_focused?(%__MODULE__{
        custom_font_focused?: font_focused?,
        ai_input_focused?: ai_focused?,
        integrations: %Integrations{remote_focused?: remote_focused?}
      }),
      do: font_focused? or ai_focused? or remote_focused?

  @doc "Jumps directly to a registered step (by atom or wire string id) while preserving all drafts."
  @spec select_step(t(), step_id() | String.t()) :: t()
  def select_step(%__MODULE__{} = state, step_id) do
    if finish_running?(state) do
      state
    else
      do_select_step(state, step_id)
    end
  end

  @spec do_select_step(t(), step_id() | String.t()) :: t()
  defp do_select_step(%__MODULE__{} = state, step_id) when is_binary(step_id) do
    case parse_step_id(state.steps, step_id) do
      {:ok, step} -> do_select_step(state, step)
      :error -> state
    end
  end

  defp do_select_step(%__MODULE__{steps: steps} = state, step) when is_atom(step) do
    if step in steps do
      clear_input_focus(%{state | active_step: step})
    else
      state
    end
  end

  @doc "Advances to the next registered step and marks the current step completed."
  @spec next(t()) :: t()
  def next(%__MODULE__{steps: steps, active_step: active, completed_steps: completed} = state) do
    if finish_running?(state) do
      state
    else
      idx = active_step_index(state)

      case Enum.at(steps, idx + 1) do
        nil ->
          clear_input_focus(%{state | completed_steps: MapSet.put(completed, active)})

        next_step ->
          clear_input_focus(%{
            state
            | active_step: next_step,
              completed_steps: MapSet.put(completed, active)
          })
      end
    end
  end

  @doc "Moves back to the previous registered step if one exists."
  @spec back(t()) :: t()
  def back(%__MODULE__{steps: steps} = state) do
    if finish_running?(state) do
      state
    else
      case active_step_index(state) do
        0 ->
          state

        idx ->
          clear_input_focus(%{state | active_step: Enum.at(steps, idx - 1)})
      end
    end
  end

  @spec clear_input_focus(t()) :: t()
  defp clear_input_focus(%__MODULE__{integrations: integrations} = state) do
    %{
      state
      | custom_font_focused?: false,
        ai_input_focused?: false,
        integrations: Integrations.set_remote_focus(integrations, false)
    }
  end

  @doc "Sets the draft editing model (`:vim` or `:cua`)."
  @spec set_editing_model(t(), :vim | :cua) :: t()
  def set_editing_model(%__MODULE__{} = state, model) when model in [:vim, :cua] do
    if finish_running?(state),
      do: state,
      else: %{
        state
        | editing_model: model,
          touched_options: MapSet.put(state.touched_options, :editing_model)
      }
  end

  @doc "Sets the draft theme atom."
  @spec set_theme(t(), atom()) :: t()
  def set_theme(%__MODULE__{} = state, theme) when is_atom(theme) do
    if finish_running?(state),
      do: state,
      else: %{
        state
        | theme: theme,
          touched_options: MapSet.put(state.touched_options, :theme)
      }
  end

  @doc "Selects a font option by name, or enters custom-font mode when `family` is `\"\"`."
  @spec set_font_family(t(), String.t()) :: t()
  def set_font_family(%__MODULE__{} = state, family) when is_binary(family) do
    set_font_family(state, family, state.font_selection_seq)
  end

  @doc "Selects a font option by name (or `\"\"` for custom-font mode) and records the frontend `font_selection_seq`."
  @spec set_font_family(t(), String.t(), non_neg_integer()) :: t()
  def set_font_family(%__MODULE__{} = state, "", seq) when is_integer(seq) and seq >= 0 do
    if finish_running?(state) do
      state
    else
      text = state.custom_font_text

      %{
        state
        | custom_font_selected?: true,
          custom_font_status: compute_font_status(text, state.available_fonts),
          touched_options: MapSet.put(state.touched_options, :font_family),
          font_selection_seq: seq
      }
    end
  end

  def set_font_family(%__MODULE__{} = state, family, seq)
      when is_binary(family) and is_integer(seq) and seq >= 0 do
    if finish_running?(state) do
      state
    else
      trimmed = String.trim(family)

      if trimmed == "" do
        set_font_family(state, "", seq)
      else
        %{
          state
          | font_family: trimmed,
            custom_font_selected?: false,
            custom_font_focused?: false,
            touched_options: MapSet.put(state.touched_options, :font_family),
            font_selection_seq: seq
        }
      end
    end
  end

  @doc "Updates whether the custom font text input holds focus."
  @spec set_custom_font_focus(t(), boolean()) :: t()
  def set_custom_font_focus(%__MODULE__{} = state, focused?) when is_boolean(focused?) do
    custom_selected? = state.custom_font_selected? or focused?

    %{
      state
      | custom_font_selected?: custom_selected?,
        custom_font_focused?: focused?,
        custom_font_status: compute_font_status(state.custom_font_text, state.available_fonts)
    }
  end

  @doc "Updates whether a Step 3 text/password field holds focus."
  @spec set_ai_input_focus(t(), boolean()) :: t()
  def set_ai_input_focus(%__MODULE__{} = state, focused?) when is_boolean(focused?) do
    %{state | ai_input_focused?: focused?}
  end

  @doc "Updates the custom font input text and recomputes `custom_font_status`."
  @spec set_custom_font_text(t(), String.t()) :: t()
  def set_custom_font_text(%__MODULE__{} = state, text) when is_binary(text) do
    if finish_running?(state) do
      state
    else
      %{
        state
        | custom_font_selected?: true,
          custom_font_text: text,
          custom_font_status: compute_font_status(text, state.available_fonts),
          touched_options: MapSet.put(state.touched_options, :font_family)
      }
    end
  end

  @doc "Sets the draft font size clamped to `6..72` pt."
  @spec set_font_size(t(), integer()) :: t()
  def set_font_size(%__MODULE__{} = state, size) when is_integer(size) do
    if finish_running?(state),
      do: state,
      else: %{
        state
        | font_size: clamp_font_size(size),
          touched_options: MapSet.put(state.touched_options, :font_size)
      }
  end

  @doc "Sets the draft font ligatures toggle."
  @spec set_font_ligatures(t(), boolean()) :: t()
  def set_font_ligatures(%__MODULE__{} = state, enabled?) when is_boolean(enabled?) do
    if finish_running?(state),
      do: state,
      else: %{
        state
        | font_ligatures?: enabled?,
          touched_options: MapSet.put(state.touched_options, :font_ligatures)
      }
  end

  @doc "Updates the frontend-reported monospace font families and refreshes custom font matching."
  @spec set_available_fonts(t(), String.t() | [String.t()]) :: t()
  def set_available_fonts(%__MODULE__{} = state, families) do
    normalized = normalize_fonts(families)

    {font_family, custom_selected?, custom_text} =
      reconcile_font_choice(
        state.origin,
        state.font_family,
        state.custom_font_text,
        state.custom_font_selected?,
        normalized,
        true
      )

    %{
      state
      | available_fonts: normalized,
        fonts_reported?: true,
        font_family: font_family,
        custom_font_selected?: custom_selected?,
        custom_font_text: custom_text,
        custom_font_status: compute_font_status(custom_text, normalized)
    }
  end

  # ── Step 3: AI plugin toggles & CLI detection ──────────────────────────────

  @doc "Selects or deselects a curated official AI plugin extension."
  @spec toggle_ai_plugin(t(), String.t() | OnboardingExtensions.extension_id(), boolean()) :: t()
  def toggle_ai_plugin(%__MODULE__{} = state, plugin_id, selected?) when is_boolean(selected?) do
    if finish_running?(state), do: state, else: do_toggle_ai_plugin(state, plugin_id, selected?)
  end

  @spec do_toggle_ai_plugin(t(), String.t() | OnboardingExtensions.extension_id(), boolean()) ::
          t()
  defp do_toggle_ai_plugin(state, plugin_id, selected?) do
    case OnboardingExtensions.fetch(plugin_id) do
      {:ok, %{group: :ai, id: id}} ->
        next_selected =
          if selected?,
            do: MapSet.put(state.selected_plugins, id),
            else: MapSet.delete(state.selected_plugins, id)

        %{state | selected_plugins: next_selected}

      _not_ai_plugin ->
        state
    end
  end

  @doc "Applies async CLI detection results matching `ref`."
  @spec apply_cli_probe(t(), reference(), %{
          OnboardingExtensions.extension_id() => :detected | :missing
        }) ::
          t()
  def apply_cli_probe(%__MODULE__{cli_probe_ref: ref} = state, ref, statuses)
      when is_reference(ref) and is_map(statuses) do
    %{state | plugin_cli_statuses: statuses, cli_probe_ref: nil}
  end

  def apply_cli_probe(%__MODULE__{} = state, _stale_ref, _statuses), do: state

  # ── Step 3: Apple Intelligence default-model option ────────────────────────

  @doc "Sets whether Apple Intelligence (`apple:system`) is drafted as the default model for new conversations."
  @spec set_apple_intelligence(t(), boolean()) :: t()
  def set_apple_intelligence(%__MODULE__{} = state, selected?) when is_boolean(selected?) do
    cond do
      finish_running?(state) ->
        state

      not state.apple_visible? ->
        state

      state.apple_source_label != "" ->
        state

      selected? and state.apple_status != :available ->
        state

      true ->
        %{state | apple_selected?: selected?, apple_touched?: true}
    end
  end

  @doc "Applies an async Apple Intelligence availability probe result matching `ref`."
  @spec apply_apple_probe(t(), reference(), {:ok, pos_integer()} | {:error, atom()}) :: t()
  def apply_apple_probe(%__MODULE__{apple_probe_ref: ref} = state, ref, {:ok, _context})
      when is_reference(ref) do
    %{state | apple_status: :available, apple_reason: "", apple_probe_ref: nil}
  end

  def apply_apple_probe(%__MODULE__{apple_probe_ref: ref} = state, ref, {:error, reason})
      when is_reference(ref) do
    %{
      state
      | apple_status: :unavailable,
        apple_reason: apple_unavailable_reason(reason),
        apple_selected?:
          if(state.apple_source_label == "", do: false, else: state.apple_selected?),
        apple_probe_ref: nil
    }
  end

  def apply_apple_probe(%__MODULE__{} = state, _stale_ref, _result), do: state

  @doc "Returns true when the Apple Intelligence row can be toggled by the user."
  @spec apple_can_toggle?(t()) :: boolean()
  def apple_can_toggle?(%__MODULE__{
        apple_visible?: true,
        apple_status: :available,
        apple_source_label: ""
      }),
      do: true

  def apple_can_toggle?(%__MODULE__{}), do: false

  # ── Step 3: ChatGPT OAuth ──────────────────────────────────────────────────

  @doc "Records a newly started OAuth attempt."
  @spec set_oauth_waiting(t(), reference(), pid() | nil) :: t()
  def set_oauth_waiting(%__MODULE__{} = state, ref, worker_pid \\ nil) when is_reference(ref) do
    %{
      state
      | oauth_status: :waiting,
        oauth_error: "",
        oauth_ref: ref,
        oauth_worker_pid: worker_pid
    }
  end

  @doc "Cancels any waiting OAuth attempt in local state."
  @spec set_oauth_idle(t()) :: t()
  def set_oauth_idle(%__MODULE__{} = state) do
    %{state | oauth_status: :idle, oauth_error: "", oauth_ref: nil, oauth_worker_pid: nil}
  end

  @doc "Records a retryable OAuth sign-out error while preserving `:signed_in` status."
  @spec set_oauth_sign_out_error(t(), String.t()) :: t()
  def set_oauth_sign_out_error(%__MODULE__{} = state, message) when is_binary(message) do
    %{
      state
      | oauth_status: :signed_in,
        oauth_error: message,
        oauth_ref: nil,
        oauth_worker_pid: nil
    }
  end

  @doc "Clears a dead OAuthOwner handle and resolves any pending attempt as failed."
  @spec handle_oauth_owner_down(t()) :: t()
  def handle_oauth_owner_down(%__MODULE__{oauth_status: :waiting} = state) do
    %{
      state
      | oauth_status: :failed,
        oauth_error: "ChatGPT sign-in stopped unexpectedly. Please try again.",
        oauth_ref: nil,
        oauth_worker_pid: nil,
        oauth_owner: nil,
        oauth_owner_owned?: false,
        oauth_owner_monitor: nil
    }
  end

  def handle_oauth_owner_down(%__MODULE__{} = state) do
    %{
      state
      | oauth_owner: nil,
        oauth_owner_owned?: false,
        oauth_owner_monitor: nil
    }
  end

  @doc "Applies an async OAuth completion result matching `ref`."
  @spec apply_oauth_result(t(), reference(), :ok | {:error, term()}) :: t()
  def apply_oauth_result(%__MODULE__{oauth_ref: ref} = state, ref, :ok)
      when is_reference(ref) do
    %{state | oauth_status: :signed_in, oauth_error: "", oauth_ref: nil, oauth_worker_pid: nil}
  end

  def apply_oauth_result(%__MODULE__{oauth_ref: ref} = state, ref, {:error, :cancelled})
      when is_reference(ref) do
    %{state | oauth_status: :idle, oauth_error: "", oauth_ref: nil, oauth_worker_pid: nil}
  end

  def apply_oauth_result(%__MODULE__{oauth_ref: ref} = state, ref, {:error, reason})
      when is_reference(ref) do
    %{
      state
      | oauth_status: :failed,
        oauth_error: oauth_error_text(reason),
        oauth_ref: nil,
        oauth_worker_pid: nil
    }
  end

  def apply_oauth_result(%__MODULE__{} = state, _stale_ref, _result), do: state

  # ── Step 3: Direct API keys (BEAM-masked summaries only) ───────────────────

  @doc "Refreshes BEAM-masked saved Direct API key summaries from `credentials.json`."
  @spec set_saved_api_keys(t(), [{String.t(), String.t()}]) :: t()
  def set_saved_api_keys(%__MODULE__{} = state, summaries) when is_list(summaries) do
    entries =
      Enum.map(summaries, fn {provider_id, masked} ->
        %SavedApiKey{
          provider_id: provider_id,
          provider_label: provider_label(provider_id),
          masked_value: masked
        }
      end)

    %{state | saved_api_keys: entries}
  end

  # ── Step 3: Company gateway (new-name-only draft) ──────────────────────────

  @doc "Expands or collapses the company gateway card without altering saved gateways."
  @spec toggle_gateway(t(), boolean()) :: t()
  def toggle_gateway(%__MODULE__{} = state, expanded?) when is_boolean(expanded?) do
    # Collapsing invalidates any in-flight verification so late results are discarded.
    verify_ref = if expanded?, do: state.gateway_verify_ref, else: nil

    verify_status =
      if not expanded? and state.gateway_verify_status == :verifying,
        do: :idle,
        else: state.gateway_verify_status

    %{
      state
      | gateway_expanded?: expanded?,
        gateway_verify_ref: verify_ref,
        gateway_verify_status: verify_status
    }
  end

  @doc "Updates the new-gateway draft name and invalidates any prior verification."
  @spec set_gateway_name(t(), String.t()) :: t()
  def set_gateway_name(%__MODULE__{} = state, name) when is_binary(name) do
    if finish_running?(state) do
      state
    else
      %{state | gateway_name: name}
      |> invalidate_gateway_verification()
      |> refresh_gateway_validation()
    end
  end

  @doc "Updates the new-gateway draft base URL, clearing the draft bearer token when the normalized endpoint changes."
  @spec set_gateway_base_url(t(), String.t()) :: t()
  def set_gateway_base_url(%__MODULE__{} = state, base_url) when is_binary(base_url) do
    if finish_running?(state) do
      state
    else
      endpoint_changed? =
        normalize_gateway_url(state.gateway_base_url) != normalize_gateway_url(base_url)

      next_token = if endpoint_changed?, do: nil, else: state.gateway_token

      %{state | gateway_base_url: base_url, gateway_token: next_token}
      |> invalidate_gateway_verification()
      |> refresh_gateway_validation()
    end
  end

  @doc "Sets or clears the write-only sealed new-gateway draft bearer token (never echoed on the wire)."
  @spec set_gateway_token(t(), String.t() | Secret.t()) :: t()
  def set_gateway_token(%__MODULE__{} = state, "") do
    if finish_running?(state) do
      state
    else
      %{state | gateway_token: nil}
      |> invalidate_gateway_verification()
    end
  end

  def set_gateway_token(%__MODULE__{} = state, token) when is_binary(token) do
    if finish_running?(state) do
      state
    else
      %{state | gateway_token: Secret.new(token)}
      |> invalidate_gateway_verification()
    end
  end

  def set_gateway_token(%__MODULE__{} = state, secret) do
    if finish_running?(state) do
      state
    else
      next_token = if Secret.non_empty?(secret), do: secret, else: nil

      %{state | gateway_token: next_token}
      |> invalidate_gateway_verification()
    end
  end

  @doc "Selects or deselects a discovered gateway model ID."
  @spec toggle_gateway_model(t(), String.t(), boolean()) :: t()
  def toggle_gateway_model(%__MODULE__{} = state, model_id, selected?)
      when is_binary(model_id) and is_boolean(selected?) do
    if finish_running?(state) do
      state
    else
      models =
        Enum.map(state.gateway_discovered_models, fn
          %GatewayModel{id: ^model_id} = model -> %{model | selected?: selected?}
          other -> other
        end)

      %{state | gateway_discovered_models: models}
    end
  end

  @doc "Adds or replaces a manual gateway model entry (enforcing `max_output < context_window` when explicit)."
  @spec upsert_gateway_manual_model(
          t(),
          String.t(),
          boolean(),
          non_neg_integer(),
          non_neg_integer()
        ) ::
          t()
  def upsert_gateway_manual_model(%__MODULE__{} = state, model_id, tools?, ctx, max_out)
      when is_binary(model_id) and is_boolean(tools?) and is_integer(ctx) and is_integer(max_out) do
    if finish_running?(state) do
      state
    else
      do_upsert_manual_model(state, String.trim(model_id), tools?, ctx, max_out)
    end
  end

  @spec do_upsert_manual_model(t(), String.t(), boolean(), non_neg_integer(), non_neg_integer()) ::
          t()
  defp do_upsert_manual_model(state, "", _tools?, _ctx, _max_out) do
    %{state | gateway_validation_error: "Manual gateway model ID cannot be empty."}
  end

  defp do_upsert_manual_model(state, trimmed, tools?, ctx, max_out) do
    entry = %GatewayModel{
      id: trimmed,
      selected?: true,
      tools?: tools?,
      context_window: ctx,
      max_output: max_out
    }

    updated = replace_or_append_model(state.gateway_manual_models, trimmed, entry)

    %{state | gateway_manual_models: updated}
    |> invalidate_gateway_verification()
    |> refresh_gateway_validation()
  end

  @spec replace_or_append_model([GatewayModel.t()], String.t(), GatewayModel.t()) ::
          [GatewayModel.t()]
  defp replace_or_append_model(models, id, entry) do
    case Enum.find_index(models, &(&1.id == id)) do
      nil -> Enum.reverse([entry | Enum.reverse(models)])
      idx -> List.replace_at(models, idx, entry)
    end
  end

  @doc "Removes a manual gateway model entry by ID."
  @spec remove_gateway_manual_model(t(), String.t()) :: t()
  def remove_gateway_manual_model(%__MODULE__{} = state, model_id) when is_binary(model_id) do
    if finish_running?(state) do
      state
    else
      updated = Enum.reject(state.gateway_manual_models, &(&1.id == model_id))

      %{state | gateway_manual_models: updated}
      |> invalidate_gateway_verification()
      |> refresh_gateway_validation()
    end
  end

  @doc "Discards the unsaved new-gateway draft without touching any existing saved gateway."
  @spec discard_gateway_draft(t()) :: t()
  def discard_gateway_draft(%__MODULE__{} = state) do
    if finish_running?(state) do
      state
    else
      %{
        state
        | gateway_name: "",
          gateway_base_url: "",
          gateway_token: nil,
          gateway_verify_status: :idle,
          gateway_verify_error: "",
          gateway_validation_error: "",
          gateway_discovered_models: [],
          gateway_manual_models: [],
          gateway_verify_ref: nil
      }
    end
  end

  @doc "Computes a fingerprint of the current new-gateway draft inputs using a SHA-256 digest of any sealed token."
  @spec gateway_draft_fingerprint(t()) :: integer()
  def gateway_draft_fingerprint(%__MODULE__{} = state) do
    manual_fingerprint =
      Enum.map(state.gateway_manual_models, fn %GatewayModel{} = model ->
        {model.id, model.selected?, model.tools?, model.context_window, model.max_output}
      end)

    :erlang.phash2({
      state.gateway_name,
      normalize_gateway_url(state.gateway_base_url),
      Secret.digest(state.gateway_token),
      manual_fingerprint
    })
  end

  @doc "Marks the new-gateway draft as verifying `/models` under `ref`."
  @spec start_gateway_verify(t(), reference()) :: t()
  def start_gateway_verify(%__MODULE__{} = state, ref) when is_reference(ref) do
    %{
      state
      | gateway_verify_status: :verifying,
        gateway_verify_error: "",
        gateway_validation_error: "",
        gateway_verify_ref: ref
    }
  end

  @doc "Applies an async `/models` result ONLY when both `verify_ref` and draft fingerprint still match."
  @spec apply_gateway_verify_result(
          t(),
          reference(),
          integer(),
          {:ok, [String.t()]} | {:error, term()}
        ) :: t()
  def apply_gateway_verify_result(%__MODULE__{gateway_verify_ref: ref} = state, ref, fp, result)
      when is_reference(ref) do
    if fp == gateway_draft_fingerprint(state) do
      apply_verified_gateway_outcome(state, result)
    else
      state
    end
  end

  def apply_gateway_verify_result(%__MODULE__{} = state, _stale_ref, _fp, _result), do: state

  @spec apply_verified_gateway_outcome(t(), {:ok, [String.t()]} | {:error, term()}) :: t()
  defp apply_verified_gateway_outcome(state, {:ok, ids}) do
    models =
      Enum.map(ids, fn id ->
        %GatewayModel{
          id: id,
          selected?: true,
          tools?: false,
          context_window: 0,
          max_output: 0
        }
      end)

    %{
      state
      | gateway_verify_status: :verified,
        gateway_verify_error: "",
        gateway_discovered_models: models,
        gateway_verify_ref: nil
    }
  end

  defp apply_verified_gateway_outcome(state, {:error, reason}) do
    %{
      state
      | gateway_verify_status: :failed,
        gateway_verify_error: gateway_verify_error_text(reason),
        gateway_verify_ref: nil
    }
  end

  @doc "Updates the cached set of occupied gateway names used for live duplicate-name validation."
  @spec set_existing_gateway_names(t(), MapSet.t(String.t())) :: t()
  def set_existing_gateway_names(%__MODULE__{} = state, names) do
    %{
      state
      | gateway_existing_names: names,
        gateway_has_existing?: MapSet.size(names) > 0
    }
    |> refresh_gateway_validation()
  end

  @doc "Returns true when the user has entered any new-gateway draft data."
  @spec gateway_has_draft?(t()) :: boolean()
  def gateway_has_draft?(%__MODULE__{} = state) do
    String.trim(state.gateway_name) != "" or
      String.trim(state.gateway_base_url) != "" or
      Secret.non_empty?(state.gateway_token) or
      state.gateway_discovered_models != [] or
      state.gateway_manual_models != []
  end

  @doc """
  Returns true when BEAM-known prerequisites for `Verify /models` are satisfied.

  Per the `#6181` wire contract, frontends enable `Verify /models` when `gateway.can_verify && (hasLocalNonEmptyToken || gateway.has_token)`.
  """
  @spec gateway_can_verify?(t()) :: boolean()
  def gateway_can_verify?(%__MODULE__{gateway_verify_status: :verifying}), do: false

  def gateway_can_verify?(%__MODULE__{} = state) do
    name = String.trim(state.gateway_name)
    base_url = String.trim(state.gateway_base_url)

    name != "" and
      Regex.match?(~r/^[a-z][a-z0-9_-]*$/, name) and
      not MapSet.member?(state.gateway_existing_names, name) and
      base_url != "" and
      String.starts_with?(base_url, "https://") and
      state.gateway_validation_error == ""
  end

  @doc "Returns a `%ModelGateway{}` when the draft is verified and valid, else `nil`."
  @spec verified_gateway_struct(t()) :: ModelGateway.t() | nil
  def verified_gateway_struct(%__MODULE__{gateway_verify_status: :verified} = state) do
    draft = %{
      name: state.gateway_name,
      base_url: state.gateway_base_url,
      manual_models: state.gateway_manual_models
    }

    case OnboardingWriter.build_gateway_with_existing_names(draft, state.gateway_existing_names) do
      {:ok, gw} -> gw
      {:error, _reason} -> nil
    end
  end

  def verified_gateway_struct(%__MODULE__{}), do: nil

  @doc "Returns a validation error message when a gateway draft cannot be saved during Finish, or `nil` if Finish may proceed."
  @spec gateway_finish_error(t()) :: String.t() | nil
  def gateway_finish_error(%__MODULE__{} = state) do
    cond do
      not gateway_has_draft?(state) ->
        nil

      state.gateway_validation_error != "" ->
        state.gateway_validation_error

      state.gateway_verify_status == :verifying ->
        "Wait for gateway verification to finish, or discard the gateway draft before finishing."

      state.gateway_verify_status != :verified ->
        "Verify the gateway draft against /models, or discard the gateway draft before finishing."

      true ->
        verified_gateway_finish_error(state)
    end
  end

  @spec verified_gateway_finish_error(t()) :: String.t() | nil
  defp verified_gateway_finish_error(%__MODULE__{} = state) do
    draft = %{
      name: state.gateway_name,
      base_url: state.gateway_base_url,
      manual_models: state.gateway_manual_models
    }

    case OnboardingWriter.build_gateway_with_existing_names(draft, state.gateway_existing_names) do
      {:ok, _gw} ->
        if Secret.non_empty?(state.gateway_token),
          do: nil,
          else: "Enter a bearer token for the verified gateway before finishing."

      {:error, reason} ->
        reason
    end
  end

  @doc "Returns the verified gateway commit payload for `FinishRunner`, or `nil` if no new gateway is ready to save."
  @spec gateway_commit(t()) ::
          %{gateway: ModelGateway.t(), token: Secret.t(), discovered_ids: [String.t()]} | nil
  def gateway_commit(%__MODULE__{gateway_verify_status: :verified, gateway_token: token} = state) do
    if Secret.non_empty?(token) do
      build_gateway_commit(state, token)
    else
      nil
    end
  end

  def gateway_commit(%__MODULE__{}), do: nil

  @spec build_gateway_commit(t(), Secret.t()) ::
          %{gateway: ModelGateway.t(), token: Secret.t(), discovered_ids: [String.t()]} | nil
  defp build_gateway_commit(state, token) do
    case verified_gateway_struct(state) do
      %ModelGateway{} = gw ->
        selected_ids =
          state.gateway_discovered_models
          |> Enum.filter(& &1.selected?)
          |> Enum.map(& &1.id)

        %{gateway: gw, token: token, discovered_ids: selected_ids}

      nil ->
        nil
    end
  end

  # ── Shared Finish state ────────────────────────────────────────────────────

  @doc "Marks Finish as running with a correlation reference and optional worker monitor reference."
  @spec set_finish_running(t(), reference(), reference() | nil) :: t()
  def set_finish_running(%__MODULE__{} = state, ref, monitor_ref \\ nil)
      when is_reference(ref) do
    %{
      state
      | finish_ref: ref,
        finish_monitor_ref: monitor_ref,
        save_error: "",
        custom_font_focused?: false,
        ai_input_focused?: false,
        integrations: Integrations.set_remote_focus(state.integrations, false),
        finish: %FinishResult{
          phase: :running,
          apply_outcome: :pending,
          status_text: "Saving setup…",
          recovery_text: "",
          restart_summary: "",
          can_retry?: false,
          can_open_home?: false,
          can_continue_to_home?: false
        }
    }
  end

  @doc "Stores the completed or failed `FinishResult`."
  @spec set_finish_result(t(), FinishResult.t()) :: t()
  def set_finish_result(%__MODULE__{} = state, %FinishResult{} = result) do
    saved? =
      result.apply_outcome in [:applied, :rejected, :partially_applied, :saved_for_next_launch]

    save_error =
      if result.phase == :failed and result.apply_outcome == :pending,
        do: result.recovery_text,
        else: ""

    %{
      state
      | finish: result,
        finish_ref: nil,
        finish_monitor_ref: nil,
        config_saved?: state.config_saved? or saved?,
        save_error: save_error
    }
  end

  @doc "Transitions a crashed Finish worker back to `:failed`, releasing the running lock."
  @spec set_finish_down(t()) :: t()
  def set_finish_down(%__MODULE__{config_saved?: saved?} = state) do
    {outcome, status, recovery} =
      if saved? do
        {:rejected, "Setup saved; apply worker crashed",
         "Your config.exs changes were saved, but reloading stopped unexpectedly. Retry failed or continue to Home."}
      else
        {:pending, "Save failed unexpectedly",
         "Saving stopped unexpectedly before completion. Retry or cancel."}
      end

    result = %FinishResult{
      phase: :failed,
      apply_outcome: outcome,
      status_text: status,
      recovery_text: recovery,
      restart_summary: "",
      can_retry?: true,
      can_open_home?: false,
      can_continue_to_home?: saved?
    }

    %{state | extras: Extras.mark_tasks_after_crash(state.extras, saved?)}
    |> set_finish_result(result)
  end

  @doc "Splits a newline-delimited UTF-8 font list, trims whitespace, and removes empty entries."
  @spec normalize_fonts(String.t() | [String.t()]) :: [String.t()]
  def normalize_fonts(raw) when is_binary(raw) do
    raw
    |> String.split("\n")
    |> normalize_fonts()
  end

  def normalize_fonts(families) when is_list(families) do
    families
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
    |> Enum.uniq_by(&String.downcase/1)
  end

  @doc "Sets the inline save error message shown in the wizard header."
  @spec set_save_error(t(), String.t()) :: t()
  def set_save_error(%__MODULE__{} = state, message) when is_binary(message) do
    %{state | save_error: message}
  end

  @doc "Clears any inline save error message."
  @spec clear_save_error(t()) :: t()
  def clear_save_error(%__MODULE__{} = state) do
    %{state | saving?: false, save_request_id: nil, save_error: ""}
  end

  @doc "Returns the display status text for `custom_font_status`."
  @spec custom_font_status_text(custom_font_status()) :: String.t()
  def custom_font_status_text(:empty), do: ""
  def custom_font_status_text(:found), do: "Found on this machine"

  def custom_font_status_text(:not_found),
    do: "Font not found on this machine; previewing fallback"

  @doc "Returns semantic `FontOption` entries combining bundled and frontend-reported monospace families."
  @spec font_options(t()) :: [FontOption.t()]
  def font_options(%__MODULE__{} = state) do
    bundled = bundled_fonts()
    available_lower = MapSet.new(state.available_fonts, &String.downcase/1)
    bundled_lower = MapSet.new(bundled, &String.downcase/1)
    base_names = bundled ++ state.available_fonts

    all_names =
      if fallback_option_needed?(state) do
        base_names
        |> Enum.concat([@fallback_font])
        |> Enum.uniq_by(&String.downcase/1)
      else
        Enum.uniq_by(base_names, &String.downcase/1)
      end

    selected_lower = String.downcase(String.trim(state.font_family))

    Enum.map(all_names, fn name ->
      lower = String.downcase(name)

      %FontOption{
        name: name,
        bundled?: MapSet.member?(bundled_lower, lower),
        installed?: MapSet.member?(available_lower, lower),
        selected?: not state.custom_font_selected? and lower == selected_lower
      }
    end)
  end

  @doc "Returns the semantic Step 2 code sample preview lines."
  @spec sample_lines() :: [ConfigPreviewLine.t()]
  def sample_lines do
    [
      %ConfigPreviewLine{
        line_number: 41,
        is_active_step?: true,
        twist_kind: :none,
        tokens: [
          %Token{text: "def ", tone: :syntax_keyword},
          %Token{text: "classify", tone: :syntax_function},
          %Token{text: "(status, headers) ", tone: :syntax_variable},
          %Token{text: "when ", tone: :syntax_keyword},
          %Token{text: "status ", tone: :syntax_variable},
          %Token{text: ">= ", tone: :syntax_operator},
          %Token{text: "429 ", tone: :syntax_number},
          %Token{text: "do", tone: :syntax_keyword}
        ]
      },
      %ConfigPreviewLine{
        line_number: 42,
        is_active_step?: true,
        twist_kind: :head,
        tokens: [
          %Token{text: "  headers ", tone: :syntax_variable},
          %Token{text: "|> ", tone: :syntax_operator},
          %Token{text: "retry_after_ms()", tone: :syntax_function},
          %Token{text: " |> ", tone: :syntax_operator},
          %Token{text: "case ", tone: :syntax_keyword},
          %Token{text: "do", tone: :syntax_keyword}
        ]
      },
      %ConfigPreviewLine{
        line_number: 43,
        is_active_step?: true,
        twist_kind: :body,
        tokens: [
          %Token{text: "    {:ok, ms} ", tone: :syntax_variable},
          %Token{text: "when ", tone: :syntax_keyword},
          %Token{text: "ms ", tone: :syntax_variable},
          %Token{text: "!= ", tone: :syntax_operator},
          %Token{text: "0 ", tone: :syntax_number},
          %Token{text: "-> ", tone: :syntax_operator},
          %Token{text: "{:retry_in, ms}", tone: :syntax_string}
        ]
      },
      %ConfigPreviewLine{
        line_number: 44,
        is_active_step?: true,
        twist_kind: :last,
        tokens: [
          %Token{text: "    :none ", tone: :syntax_constant},
          %Token{text: "-> ", tone: :syntax_operator},
          %Token{text: "{:backoff, jitter()}", tone: :syntax_string}
        ]
      },
      %ConfigPreviewLine{
        line_number: 45,
        is_active_step?: true,
        twist_kind: :none,
        tokens: [
          %Token{text: "  end", tone: :syntax_keyword}
        ]
      },
      %ConfigPreviewLine{
        line_number: 46,
        is_active_step?: true,
        twist_kind: :none,
        tokens: [
          %Token{text: "end", tone: :syntax_keyword}
        ]
      }
    ]
  end

  # ── Private helpers ────────────────────────────────────────────────────────

  @spec initial_apple_state(
          String.t() | nil,
          {:ok, String.t() | nil | :dynamic, String.t()} | :none,
          String.t() | nil
        ) :: {boolean(), String.t()}
  defp initial_apple_state(_saved, {:ok, @apple_model_id, label}, _effective),
    do: {true, "Set in #{label}"}

  defp initial_apple_state(_saved, {:ok, :dynamic, "config.exs"}, @apple_model_id),
    do: {true, "Set in config.exs"}

  defp initial_apple_state(_saved, {:ok, :dynamic, "config.exs"}, _effective),
    do: {false, ""}

  defp initial_apple_state(_saved, {:ok, :dynamic, label}, @apple_model_id),
    do: {true, "Set in #{label}"}

  defp initial_apple_state(_saved, {:ok, :dynamic, label}, _effective),
    do: {false, "Set in #{label}"}

  defp initial_apple_state(_saved, {:ok, _other_model, label}, _effective),
    do: {false, "Set in #{label}"}

  defp initial_apple_state(@apple_model_id, :none, _effective),
    do: {true, ""}

  defp initial_apple_state(_saved, _external, _effective),
    do: {false, ""}

  @spec normalize_gateway_url(String.t()) :: String.t()
  defp normalize_gateway_url(raw) when is_binary(raw) do
    trimmed = String.trim(raw)

    case URI.new(trimmed) do
      {:ok, %URI{scheme: scheme, host: host} = uri} when is_binary(scheme) and is_binary(host) ->
        path = if uri.path, do: String.trim_trailing(uri.path, "/"), else: nil

        %{uri | scheme: String.downcase(scheme), host: String.downcase(host), path: path}
        |> URI.to_string()

      _other ->
        trimmed
    end
  end

  @spec invalidate_gateway_verification(t()) :: t()
  defp invalidate_gateway_verification(%__MODULE__{} = state) do
    %{
      state
      | gateway_verify_status: :idle,
        gateway_verify_error: "",
        gateway_discovered_models: [],
        gateway_verify_ref: nil
    }
  end

  @spec refresh_gateway_validation(t()) :: t()
  defp refresh_gateway_validation(%__MODULE__{} = state) do
    error =
      cond do
        not gateway_has_draft?(state) ->
          ""

        String.trim(state.gateway_name) != "" and
            not Regex.match?(~r/^[a-z][a-z0-9_-]*$/, String.trim(state.gateway_name)) ->
          "Use lowercase letters, numbers, dashes, or underscores (starting with a letter)."

        MapSet.member?(state.gateway_existing_names, String.trim(state.gateway_name)) ->
          "Gateway \"#{String.trim(state.gateway_name)}\" is already configured. Choose an unused name."

        String.trim(state.gateway_base_url) != "" and
            not String.starts_with?(String.trim(state.gateway_base_url), "https://") ->
          "Gateway URL must use https://"

        manual_error = validate_manual_models(state.gateway_manual_models) ->
          manual_error

        true ->
          ""
      end

    %{state | gateway_validation_error: error}
  end

  @spec validate_manual_models([GatewayModel.t()]) :: String.t() | nil
  defp validate_manual_models(models) do
    Enum.find_value(models, fn %GatewayModel{
                                 id: id,
                                 context_window: ctx,
                                 max_output: max_out
                               } ->
      cond do
        String.trim(id) == "" ->
          "Manual gateway model ID cannot be empty."

        ctx <= 0 or max_out <= 0 ->
          "Model \"#{id}\" needs positive context_window and max_output values."

        max_out >= ctx ->
          "Model \"#{id}\" requires max_output (#{max_out}) to be smaller than context_window (#{ctx})."

        true ->
          nil
      end
    end)
  end

  @spec apple_unavailable_reason(atom()) :: String.t()
  defp apple_unavailable_reason(:unsupported), do: "Unavailable on this Mac"
  defp apple_unavailable_reason(:helper_missing), do: "Apple Intelligence helper not installed"
  defp apple_unavailable_reason(:disabled), do: "Turn on Apple Intelligence in System Settings"

  defp apple_unavailable_reason(:model_not_ready),
    do: "Apple Intelligence model is still downloading"

  defp apple_unavailable_reason(:unsupported_locale),
    do: "Current system language is not supported"

  defp apple_unavailable_reason(_other), do: "Could not check Apple Intelligence availability"

  @spec oauth_error_text(term()) :: String.t()
  defp oauth_error_text(:browser_launch_failed), do: "Could not open browser for sign-in."
  defp oauth_error_text(:timeout), do: "ChatGPT sign-in timed out. Please try again."
  defp oauth_error_text(:access_denied), do: "ChatGPT sign-in was denied. Please try again."
  defp oauth_error_text(:invalid_grant), do: "ChatGPT sign-in expired. Please try again."
  defp oauth_error_text(:cancelled), do: "ChatGPT sign-in was cancelled."
  defp oauth_error_text(_other), do: "ChatGPT sign-in failed. Please try again."

  @spec gateway_verify_error_text(term()) :: String.t()
  defp gateway_verify_error_text(:unauthorized), do: "Unauthorized (401)"
  defp gateway_verify_error_text(:invalid_catalog), do: "Invalid /models response"
  defp gateway_verify_error_text(:unavailable), do: "Could not reach gateway /models"
  defp gateway_verify_error_text(reason) when is_binary(reason), do: reason
  defp gateway_verify_error_text(_other), do: "Gateway verification failed"

  @spec provider_label(String.t()) :: String.t()
  defp provider_label(id) do
    case Enum.find(@api_key_providers, &(&1.id == id)) do
      %ApiKeyProvider{label: label} ->
        label

      nil ->
        case Credentials.env_var_for(id) do
          nil -> id
          _var -> String.capitalize(id)
        end
    end
  end

  @spec gui_launch?(first_run_facts()) :: boolean()
  defp gui_launch?(facts) do
    facts.gui? and
      facts.backend != :headless and
      facts.backend != :tui and
      not Map.get(facts, :storyboard?, false) and
      not Map.get(facts, :driver?, false)
  end

  @spec no_cli_targets?(first_run_facts()) :: boolean()
  defp no_cli_targets?(facts) do
    is_nil(facts.startup_file) and is_nil(facts.startup_directory)
  end

  @spec no_existing_config?(first_run_facts()) :: boolean()
  defp no_existing_config?(facts) do
    not File.exists?(facts.config_path) and not File.exists?(facts.gui_settings_path)
  end

  @spec no_prior_usage?(first_run_facts()) :: boolean()
  defp no_prior_usage?(facts) do
    facts.known_projects == [] and not saved_sessions_exist?(facts.session_dir)
  end

  @spec saved_sessions_exist?(String.t()) :: boolean()
  defp saved_sessions_exist?(session_dir) when is_binary(session_dir) do
    global_session = Path.join(session_dir, "session.json")
    projects_dir = Path.join(session_dir, "projects")

    File.exists?(global_session) or
      case File.ls(projects_dir) do
        {:ok, [_ | _]} -> true
        _empty_or_missing -> false
      end
  end

  @spec parse_step_id([step_id()], String.t()) :: {:ok, step_id()} | :error
  defp parse_step_id(steps, raw) do
    case Enum.find(steps, &(Atom.to_string(&1) == raw)) do
      nil -> :error
      step -> {:ok, step}
    end
  end

  @spec reconcile_font_choice(
          origin(),
          String.t(),
          String.t(),
          boolean(),
          [String.t()],
          boolean()
        ) :: {String.t(), boolean(), String.t()}
  defp reconcile_font_choice(
         _origin,
         font_family,
         custom_text,
         true,
         _available_fonts,
         _reported?
       ),
       do: {font_family, true, custom_text}

  defp reconcile_font_choice(_origin, font_family, custom_text, false, _available_fonts, false),
    do: {font_family, false, custom_text}

  defp reconcile_font_choice(origin, font_family, custom_text, false, available_fonts, true) do
    if font_listed?(font_family, available_fonts) do
      {font_family, false, custom_text}
    else
      reconcile_missing_font(origin, font_family, available_fonts)
    end
  end

  @spec reconcile_missing_font(origin(), String.t(), [String.t()]) ::
          {String.t(), boolean(), String.t()}
  defp reconcile_missing_font(:first_run, _font_family, [first_available | _rest]),
    do: {first_available, false, ""}

  defp reconcile_missing_font(:first_run, _font_family, []),
    do: {@fallback_font, false, ""}

  defp reconcile_missing_font(:setup, font_family, _available_fonts),
    do: {font_family, true, font_family}

  @spec fallback_option_needed?(t()) :: boolean()
  defp fallback_option_needed?(%__MODULE__{fonts_reported?: true, available_fonts: []}),
    do: true

  defp fallback_option_needed?(%__MODULE__{font_family: font_family}) do
    String.downcase(String.trim(font_family)) == String.downcase(@fallback_font)
  end

  @spec font_listed?(String.t(), [String.t()]) :: boolean()
  defp font_listed?(font_family, available_fonts) do
    target = String.downcase(String.trim(font_family))
    known = bundled_fonts() ++ available_fonts

    target == String.downcase(@fallback_font) or
      Enum.any?(known, &(String.downcase(String.trim(&1)) == target))
  end

  @spec compute_font_status(String.t(), [String.t()]) :: custom_font_status()
  defp compute_font_status(text, available_fonts) do
    trimmed = String.trim(text)

    cond do
      trimmed == "" ->
        :empty

      Enum.any?(available_fonts, &(String.downcase(&1) == String.downcase(trimmed))) ->
        :found

      true ->
        :not_found
    end
  end
end
