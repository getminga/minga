defmodule MingaAgent.Config do
  @moduledoc """
  Single source of truth for all agent tunables.

  Reads user-facing settings from `Minga.Config.Options` and defines
  sensible defaults for internal tunables. No other agent module should
  define `@default_*` constants or call `Config.get(:agent_*)` directly.

  Call `resolve/0` once at session or provider init, then thread the
  resulting `%Config{}` through state and function arguments.

  ## Adding a new setting

  1. Add the field to the struct and `@type t`
  2. Add the default value in `defstruct`
  3. If user-configurable, register it in `Minga.Config.Options` and
     read it in `resolve/0`
  4. If internal-only, the struct default is sufficient
  """

  alias MingaAgent.Hooks.Hook
  alias MingaAgent.Hooks.Registry, as: HookRegistry

  @unconfigured_model "unknown"
  @default_destructive_tools ~w(write_file edit_file delete_file shell git_stage git_commit rename set_worktree move_to_project)

  @artifact_limit_defaults %{
    root_bytes: 1024 * 1024 * 1024,
    session_bytes: 128 * 1024 * 1024,
    capture_bytes: 16 * 1024 * 1024,
    append_bytes: 64 * 1024,
    image_bytes: 5 * 1024 * 1024,
    root_namespaces: 123,
    root_artifacts: 4096,
    session_artifacts: 512,
    root_open_captures: 32,
    session_open_captures: 8,
    session_pin_sets: 128,
    session_pin_refs: 4096,
    root_items: 4_194_304,
    session_items: 524_288,
    capture_items: 65_536
  }

  defstruct [
    # Provider & model
    provider: :auto,
    model: @unconfigured_model,
    selection_intent: nil,
    model_favorites: [],
    models: [],

    # Generation
    max_tokens: 16_384,
    prompt_cache: true,

    # Safety
    max_turns: 100,
    max_retries: 3,
    max_cost: nil,

    # Tool approval and hooks
    tool_approval: :none,
    destructive_tools: @default_destructive_tools,
    tool_permissions: nil,
    agent_hooks: [],

    # System prompt
    system_prompt: "",
    append_system_prompt: "",

    # MCP
    mcp_servers: [],

    # Compaction

    # Timeouts
    approval_timeout_ms: 300_000,
    tool_call_timeout_ms: 300_000,
    subagent_timeout_ms: 300_000,
    shell_debounce_ms: 200,

    # File mentions
    max_file_size: 256 * 1024,
    max_image_size: 5 * 1024 * 1024,
    max_mention_candidates: 10,

    # Memory
    memory_max_tokens: 4_000,

    # Notifications
    notifications: true,
    notify_terminal: :off,

    # UI
    panel_split: 65,
    diff_size_threshold: 1_048_576,

    # Session
    session_retention_days: 30,
    save_debounce_ms: 500,
    auto_context: true
  ]

  @type t :: %__MODULE__{
          provider: :auto | :native | String.t(),
          model: String.t(),
          selection_intent: map() | nil,
          model_favorites: [String.t()],
          models: [String.t()],
          max_tokens: pos_integer(),
          prompt_cache: boolean(),
          max_turns: pos_integer(),
          max_retries: non_neg_integer(),
          max_cost: float() | nil,
          tool_approval: :destructive | :all | :none,
          destructive_tools: [String.t()],
          tool_permissions: map() | nil,
          agent_hooks: [Hook.t()],
          system_prompt: String.t(),
          append_system_prompt: String.t(),
          mcp_servers: [MingaAgent.MCP.ServerConfig.t() | map()],
          approval_timeout_ms: pos_integer(),
          tool_call_timeout_ms: pos_integer(),
          subagent_timeout_ms: pos_integer(),
          shell_debounce_ms: pos_integer(),
          max_file_size: pos_integer(),
          max_image_size: pos_integer(),
          max_mention_candidates: pos_integer(),
          memory_max_tokens: pos_integer(),
          notifications: boolean(),
          notify_terminal: :off | :bell | :desktop | :bell_and_desktop,
          panel_split: pos_integer(),
          diff_size_threshold: pos_integer(),
          session_retention_days: pos_integer(),
          save_debounce_ms: pos_integer(),
          auto_context: boolean()
        }

  @doc """
  Builds a `%Config{}` from `Options` with struct defaults as fallbacks.

  A caller with its own runtime can supply `:read_option`, `:find_default_model`, and `:read_extension_hooks` instead of reading the running application's options, model catalog, and hook registry.
  """
  @spec resolve(keyword()) :: t()
  def resolve(opts \\ []) do
    read = Keyword.get(opts, :read_option, &get/2)
    find_default = Keyword.get(opts, :find_default_model, &first_available_model/0)
    read_hooks = Keyword.get(opts, :read_extension_hooks, &HookRegistry.all/0)
    configured = configured_model_value(read.(:agent_model, nil))

    %__MODULE__{
      provider: read.(:agent_provider, :auto),
      model: configured || find_default.() || @unconfigured_model,
      selection_intent: if(configured, do: %{"model" => configured}),
      model_favorites: read.(:agent_model_favorites, []),
      models: read.(:agent_models, []),
      max_tokens: read.(:agent_max_tokens, 16_384),
      prompt_cache: read.(:agent_prompt_cache, true),
      max_turns: read.(:agent_max_turns, 100),
      max_retries: read.(:agent_max_retries, 3),
      max_cost: read.(:agent_max_cost, nil),
      tool_approval: read.(:agent_tool_approval, :none),
      destructive_tools: read.(:agent_destructive_tools, @default_destructive_tools),
      tool_permissions: read.(:agent_tool_permissions, nil),
      agent_hooks: merged_agent_hooks(read.(:agent_hooks, []), read_hooks),
      system_prompt: read.(:agent_system_prompt, ""),
      append_system_prompt: read.(:agent_append_system_prompt, ""),
      mcp_servers: read.(:agent_mcp_servers, []),
      approval_timeout_ms: read.(:agent_approval_timeout, 300_000),
      subagent_timeout_ms: read.(:agent_subagent_timeout, 300_000),
      max_file_size: read.(:agent_mention_max_file_size, 256 * 1024),
      notifications: read.(:agent_notifications, true),
      notify_terminal: read.(:agent_notify_terminal, :off),
      panel_split: read.(:agent_panel_split, 65),
      diff_size_threshold: read.(:agent_diff_size_threshold, 1_048_576),
      session_retention_days: read.(:agent_session_retention_days, 30),
      auto_context: read.(:agent_auto_context, true)
    }
  end

  @doc "Returns the private production root for retained agent output."
  @spec artifact_root() :: String.t()
  def artifact_root do
    config_home = System.get_env("XDG_CONFIG_HOME") || Path.expand("~/.config")
    Path.join([config_home, "minga", "agent", "artifacts"])
  end

  @doc "Returns the complete production retained-output limit policy."
  @spec artifact_limits() :: %{required(atom()) => pos_integer()}
  def artifact_limits do
    %{
      @artifact_limit_defaults
      | root_bytes: get(:agent_artifact_root_bytes, @artifact_limit_defaults.root_bytes),
        session_bytes: get(:agent_artifact_session_bytes, @artifact_limit_defaults.session_bytes),
        capture_bytes: get(:agent_artifact_capture_bytes, @artifact_limit_defaults.capture_bytes),
        image_bytes: get(:agent_artifact_image_bytes, @artifact_limit_defaults.image_bytes)
    }
  end

  @doc "Returns the model used for new sessions when the user has not explicitly configured one."
  @spec default_model() :: String.t()
  def default_model, do: resolve_model()

  @doc "Returns the model used for new sessions from a specific options server."
  @spec default_model(Minga.Config.Options.server()) :: String.t()
  def default_model(options_server), do: resolve_model(options_server)

  @doc "Returns the internal sentinel used when no configured provider has an available model."
  @spec unconfigured_model() :: String.t()
  def unconfigured_model, do: @unconfigured_model

  @doc "Returns the raw, unresolved model-selection intent stored in user config."
  @spec configured_selection_intent() :: map() | nil
  def configured_selection_intent do
    case configured_model() do
      nil -> nil
      model -> %{"model" => model}
    end
  end

  @doc "Returns raw model-selection intent from a specific options server."
  @spec configured_selection_intent(Minga.Config.Options.server()) :: map() | nil
  def configured_selection_intent(options_server) do
    case configured_model(options_server) do
      nil -> nil
      model -> %{"model" => model}
    end
  end

  @doc """
  Returns the merged lifecycle hook list without resolving the rest of the config.

  Hook dispatch runs on every lifecycle event, so it must not pay for model resolution, which walks the model catalog.
  """
  @spec agent_hooks() :: [Hook.t()]
  def agent_hooks, do: merged_agent_hooks(get(:agent_hooks, []))

  @doc "Returns the merged lifecycle hooks for a Session's configured options server."
  @spec agent_hooks(Minga.Config.Options.server()) :: [Hook.t()]
  def agent_hooks(options_server), do: merged_agent_hooks(get(options_server, :agent_hooks, []))

  @doc "Returns a config with agent hooks disabled."
  @spec without_hooks(t()) :: t()
  def without_hooks(%__MODULE__{} = config), do: %{config | agent_hooks: []}

  @spec merged_agent_hooks(term(), (-> [Hook.t()])) :: [Hook.t()]
  defp merged_agent_hooks(raw_hooks, read_extension_hooks \\ &HookRegistry.all/0) do
    raw_hooks
    |> normalize_hooks()
    |> Kernel.++(read_extension_hooks.())
    |> Enum.uniq_by(&hook_key/1)
  end

  @spec hook_key(Hook.t()) :: term()
  defp hook_key(hook) do
    {hook.event, hook.type, hook.tool_pattern, hook.command, hook.module, hook.function,
     hook.extension_source, hook.extension_module}
  end

  @doc "Normalizes raw `:agent_hooks` config declarations into hook structs."
  @spec normalize_hooks(term()) :: [Hook.t()]
  def normalize_hooks(nil), do: []

  def normalize_hooks(raw_hooks) when is_list(raw_hooks) do
    raw_hooks
    |> Enum.map(&Hook.normalize/1)
    |> Enum.flat_map(fn
      {:ok, hook} -> [hook]
      {:error, message} -> raise ArgumentError, message
    end)
  end

  def normalize_hooks(_raw_hooks), do: raise(ArgumentError, ":agent_hooks must be a list")

  @doc """
  Returns the configured model, then the first available credential-backed model.

  Safe to call before Config is running (catches exits). If no provider has credentials, returns the internal `"unknown"` sentinel rather than pretending a specific vendor model is ready.
  """
  @spec resolve_model() :: String.t()
  def resolve_model do
    configured_model() || first_available_model() || @unconfigured_model
  end

  @doc """
  Returns the configured model from a specific options server, then the first available credential-backed model.

  This keeps per-editor tests and embedded editors from depending on the global options server.
  """
  @spec resolve_model(Minga.Config.Options.server()) :: String.t()
  def resolve_model(options_server) do
    configured_model(options_server) || first_available_model() || @unconfigured_model
  end

  @doc "Returns the explicitly configured model, or nil when the user has not chosen one."
  @spec configured_model() :: String.t() | nil
  def configured_model, do: configured_model_value(get(:agent_model, nil))

  @doc "Returns the explicitly configured model from a specific options server, or nil when unset."
  @spec configured_model(Minga.Config.Options.server()) :: String.t() | nil
  def configured_model(options_server),
    do: configured_model_value(get(options_server, :agent_model, nil))

  @spec configured_model_value(term()) :: String.t() | nil
  defp configured_model_value(nil), do: nil
  defp configured_model_value(model) when is_binary(model), do: model
  defp configured_model_value(model), do: to_string(model)

  @doc "Returns the remembered thinking level from a specific options server."
  @spec configured_thinking_level(Minga.Config.Options.server()) :: String.t() | nil
  def configured_thinking_level(options_server) do
    get(options_server, :agent_thinking_level, nil)
  end

  @doc """
  Returns the thinking level configured for one model, keyed by `"provider/model"` in `:agent_thinking_level_model_overrides`, or nil when it has none.

  A switch to that model starts at this level, as pi's per-model thinking setting does.
  """
  @spec model_thinking_level(Minga.Config.Options.server(), String.t()) :: String.t() | nil
  def model_thinking_level(options_server, model_key) when is_binary(model_key) do
    case get(options_server, :agent_thinking_level_model_overrides, nil) do
      %{} = overrides -> thinking_level_value(Map.get(overrides, model_key))
      _unset -> nil
    end
  end

  @doc """
  Returns every per-model thinking level in `:agent_thinking_level_model_overrides`, keyed by `"provider/model"`.

  A level you pick for a model is remembered here, so the next switch to that model starts at it.
  """
  @spec thinking_level_overrides(Minga.Config.Options.server()) :: %{String.t() => String.t()}
  def thinking_level_overrides(options_server),
    do: options_server |> get(:agent_thinking_level_model_overrides, nil) |> level_overrides()

  @doc "The per-model thinking levels and the default level of the running editor's config, for the model list."
  @spec remembered_thinking_levels() :: {%{String.t() => String.t()}, String.t() | nil}
  def remembered_thinking_levels do
    overrides = :agent_thinking_level_model_overrides |> get(nil) |> level_overrides()
    {overrides, :agent_thinking_level |> get(nil) |> thinking_level_value()}
  end

  @doc "The per-model thinking levels and the default level of a specific options server, for the model list."
  @spec remembered_thinking_levels(Minga.Config.Options.server()) ::
          {%{String.t() => String.t()}, String.t() | nil}
  def remembered_thinking_levels(Minga.Config.Options), do: remembered_thinking_levels()

  def remembered_thinking_levels(options_server) do
    overrides =
      options_server |> get(:agent_thinking_level_model_overrides, nil) |> level_overrides()

    {overrides, options_server |> get(:agent_thinking_level, nil) |> thinking_level_value()}
  end

  @spec level_overrides(term()) :: %{String.t() => String.t()}
  defp level_overrides(%{} = overrides) do
    for {key, level} <- overrides,
        is_binary(key),
        value = thinking_level_value(level),
        value != nil,
        into: %{},
        do: {key, value}
  end

  defp level_overrides(_unset), do: %{}

  @spec thinking_level_value(term()) :: String.t() | nil
  defp thinking_level_value(level) when is_binary(level) and level != "", do: level

  defp thinking_level_value(level) when is_atom(level) and not is_nil(level),
    do: Atom.to_string(level)

  defp thinking_level_value(_unset), do: nil

  @doc """
  Returns the configured provider, falling back to `:auto`.

  Safe to call before Config is running (catches exits).
  """
  @spec resolve_provider() :: :auto | :native | String.t()
  def resolve_provider do
    get(:agent_provider, :auto)
  end

  @doc """
  Splits a model spec into `{model, provider}` regardless of whether the user wrote `provider:model` or `model@provider`.

  Returns `{bare_model, nil}` when no provider is encoded in the string.

  ## Examples

      iex> MingaAgent.Config.split_model_spec("anthropic:claude-sonnet-4")
      {"claude-sonnet-4", "anthropic"}

      iex> MingaAgent.Config.split_model_spec("claude-sonnet-4@anthropic")
      {"claude-sonnet-4", "anthropic"}

      iex> MingaAgent.Config.split_model_spec("claude-sonnet-4")
      {"claude-sonnet-4", nil}
  """
  @spec split_model_spec(String.t()) :: {String.t(), String.t() | nil}
  def split_model_spec(model) when is_binary(model) do
    case String.split(model, "@", parts: 2) do
      [name, provider] when name != "" and provider != "" ->
        {name, String.downcase(provider)}

      _ ->
        case String.split(model, ":", parts: 2) do
          [provider, name] when provider != "" and name != "" -> {name, String.downcase(provider)}
          [name] -> {name, nil}
          _ -> {model, nil}
        end
    end
  end

  @doc """
  Strips the provider encoding from a model spec string.

  Returns the bare model name. If there's no provider encoding, returns the string unchanged.
  """
  @spec strip_provider_prefix(String.t()) :: String.t()
  def strip_provider_prefix(model) when is_binary(model) do
    {name, _provider} = split_model_spec(model)
    name
  end

  @doc """
  Extracts the provider prefix from a model spec string.

  Returns the provider name, or `""` if no prefix is present.
  """
  @spec extract_provider_prefix(String.t()) :: String.t()
  def extract_provider_prefix(model) when is_binary(model) do
    case split_model_spec(model) do
      {_name, provider} when is_binary(provider) -> provider
      _ -> ""
    end
  end

  @spec first_available_model() :: String.t() | nil
  defp first_available_model do
    config = %__MODULE__{
      model: @unconfigured_model,
      selection_intent: nil,
      model_favorites: get(:agent_model_favorites, []),
      max_tokens: get(:agent_max_tokens, 16_384)
    }

    case MingaAgent.ModelResolver.candidates(config: config, codex_models: {:error, :not_loaded}) do
      [%MingaAgent.ModelCandidate{selection: selection} | _rest] ->
        MingaAgent.ModelSelection.id(selection)

      _other ->
        nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  # Reads a single option from the Options ETS table, falling back to the
  # given default when the table doesn't exist yet (tests, standalone).
  @spec get(atom(), term()) :: term()
  defp get(key, default) do
    Minga.Config.get(key)
  rescue
    ArgumentError -> default
  catch
    :exit, _ -> default
  end

  @spec get(Minga.Config.Options.server(), atom(), term()) :: term()
  defp get(options_server, key, default) do
    Minga.Config.Options.get(options_server, key)
  rescue
    ArgumentError -> default
  catch
    :exit, _ -> default
  end
end
