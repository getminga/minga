defmodule Minga.Config.OnboardingWriter do
  @moduledoc """
  Pure generator, managed-block hydrator, and atomic writer for the `Servus.` onboarding config block in `config.exs` (#6085, #6172).

  Resolves the default target path through `Minga.Config.Loader` (honoring `$XDG_CONFIG_HOME`, never hardcoding `~/.config`). When updating an existing `config.exs`, hydrates declarations inside the `# BEGIN minga onboarding` / `# END minga onboarding` markers and preserves untouched declarations verbatim (including declarations for steps the frontend does not show, existing extensions with their exact sources, and existing `model_gateway` declarations). Never writes secrets into `config.exs`.
  """

  alias Minga.Config.Loader
  alias Minga.Config.OnboardingExtensions
  alias Minga.Config.Options
  alias Minga.Config.Writer
  alias Minga.RenderModel.UI.Onboarding.ConfigPreviewLine
  alias Minga.RenderModel.UI.Onboarding.Token
  alias MingaAgent.Credentials
  alias MingaAgent.InferenceRouteRegistry
  alias MingaAgent.ModelGateway

  @managed_keys [:editing_model, :theme, :font_family, :font_size, :font_ligatures]
  @all_managed_option_keys [:agent_model | @managed_keys]
  @ordered_managed_option_keys [
    :editing_model,
    :theme,
    :font_family,
    :font_size,
    :font_ligatures,
    :agent_model
  ]
  @begin_marker "# BEGIN minga onboarding (managed by :setup)"
  @begin_marker_regex ~r/^# BEGIN minga onboarding(?: \([^\n]*\))?$/
  @end_marker "# END minga onboarding"
  @end_marker_regex ~r/^# END minga onboarding(?:(?![A-Za-z0-9_]).*)?$/

  @type managed_key :: :editing_model | :theme | :font_family | :font_size | :font_ligatures
  @type managed_option_key :: managed_key() | :agent_model
  @type options_map :: %{optional(managed_option_key()) => term()}
  @type snapshot :: {:existing, binary()} | :missing
  @type step_id :: :keys | :appearance | :ai

  @type gateway_model_entry :: %{
          required(:id) => String.t(),
          optional(:tools?) => boolean(),
          optional(:context_window) => non_neg_integer(),
          optional(:max_output) => non_neg_integer()
        }

  @type gateway_draft :: %{
          required(:name) => String.t(),
          required(:base_url) => String.t(),
          optional(:manual_models) => [gateway_model_entry()]
        }

  @type managed_changes :: %{
          optional(:options) => options_map(),
          optional(:clear_options) => [managed_option_key()],
          optional(:add_extensions) => [OnboardingExtensions.extension_id()],
          optional(:remove_extensions) => [OnboardingExtensions.extension_id()],
          optional(:extension_source) => OnboardingExtensions.source_kind(),
          optional(:new_gateway) => ModelGateway.t() | nil
        }

  @type hydrated_block :: %{
          options: options_map(),
          extensions: %{optional(OnboardingExtensions.extension_id()) => String.t()},
          gateways: [String.t()],
          has_block?: boolean(),
          begin_line: pos_integer() | nil,
          end_line: pos_integer() | nil,
          end_text: String.t() | nil,
          raw_lines: [String.t()]
        }

  @doc "Returns the Step 1/2 option keys managed by the onboarding wizard."
  @spec managed_keys() :: [managed_key()]
  def managed_keys, do: @managed_keys

  @doc "Returns the overlay keys that this onboarding attempt explicitly writes or clears in managed config."
  @spec overlay_keys_to_clear(options_map(), [managed_option_key()]) :: [managed_option_key()]
  def overlay_keys_to_clear(options, explicitly_managed \\ []) do
    from_options = options |> Map.keys() |> Enum.filter(&(&1 in @all_managed_option_keys))
    extra = Enum.filter(explicitly_managed, &(&1 in @all_managed_option_keys))
    Enum.uniq(from_options ++ extra)
  end

  @doc "Returns the resolved `config.exs` path from `Minga.Config.Loader` (honoring `$XDG_CONFIG_HOME`)."
  @spec config_path() :: String.t()
  def config_path do
    case Process.whereis(Loader) do
      nil -> Path.join(Minga.UserPaths.config_dir!(), "config.exs")
      _pid -> Loader.config_path()
    end
  end

  @doc "Formats a path for display by collapsing the user's home directory to `~`."
  @spec display_path(String.t()) :: String.t()
  def display_path(path) when is_binary(path) do
    Minga.Project.collapse_home(path)
  end

  @doc "Generates a fresh formatted `config.exs` containing `use Minga.Config` and the bounded managed block."
  @spec generate_fresh(options_map()) :: String.t()
  def generate_fresh(options) when is_map(options) do
    "use Minga.Config\n\n" <> managed_block(options) <> "\n"
  end

  @doc "Generates the minimal default `config.exs` written on first-run skip so subsequent launches never loop back into onboarding."
  @spec generate_minimal_default() :: String.t()
  def generate_minimal_default do
    "use Minga.Config\n"
  end

  @doc """
  Hydrates existing wizard-managed declarations from `config.exs` source bytes.

  Recognizes managed `set` options, curated `extension` declarations (keeping their exact line verbatim), and `model_gateway` declarations inside the bounded onboarding block.
  """
  @spec hydrate_source(binary()) :: hydrated_block()
  def hydrate_source(source) when is_binary(source) do
    empty = %{
      options: %{},
      extensions: %{},
      gateways: [],
      has_block?: false,
      begin_line: nil,
      end_line: nil,
      end_text: nil,
      raw_lines: []
    }

    with :ok <- check_utf8(source),
         {:ok, top_comments} <- parse_top_comments(source),
         {:ok, begin_line, end_line, end_text} <- find_comment_block(top_comments) do
      raw_lines = extract_block_lines(source, begin_line, end_line)
      parsed = parse_block_declarations(raw_lines)

      %{
        options: parsed.options,
        extensions: parsed.extensions,
        gateways: parsed.gateways,
        has_block?: true,
        begin_line: begin_line,
        end_line: end_line,
        end_text: end_text,
        raw_lines: raw_lines
      }
    else
      _missing_or_invalid -> empty
    end
  end

  @doc "Hydrates existing wizard-managed declarations from `path`, returning an empty structure if missing or unreadable."
  @spec hydrate_file(String.t()) :: hydrated_block()
  def hydrate_file(path) when is_binary(path) do
    case File.read(path) do
      {:ok, bytes} -> hydrate_source(bytes)
      {:error, _reason} -> hydrate_source("")
    end
  end

  @doc """
  Returns all `model_gateway` names declared anywhere in `source` (inside or outside the managed block).
  """
  @spec declared_gateway_names_in_source(binary()) :: MapSet.t(String.t())
  def declared_gateway_names_in_source(source) when is_binary(source) do
    with :ok <- check_utf8(source),
         {:ok, ast} <- Code.string_to_quoted(source) do
      ast
      |> Macro.prewalker()
      |> Enum.reduce(MapSet.new(), &collect_gateway_name/2)
    else
      _invalid -> MapSet.new()
    end
  end

  @spec check_utf8(binary()) :: :ok | {:error, :invalid_utf8}
  defp check_utf8(bytes) do
    if String.valid?(bytes), do: :ok, else: {:error, :invalid_utf8}
  end

  @spec collect_gateway_name(Macro.t(), MapSet.t(String.t())) :: MapSet.t(String.t())
  defp collect_gateway_name({:model_gateway, _meta, [name, _opts]}, acc),
    do: put_gateway_name(acc, name)

  defp collect_gateway_name(
         {{:., _dot_meta, [_receiver, :model_gateway]}, _meta, [name, _opts]},
         acc
       ),
       do: put_gateway_name(acc, name)

  defp collect_gateway_name(_node, acc), do: acc

  @doc """
  Returns true if `source` contains any `model_gateway(name, opts)` call whose `name` is not a literal atom or binary.
  """
  @spec unresolvable_gateway_names_in_source?(binary()) :: boolean()
  def unresolvable_gateway_names_in_source?(source) when is_binary(source) do
    with :ok <- check_utf8(source),
         {:ok, ast} <- Code.string_to_quoted(source) do
      ast
      |> Macro.prewalker()
      |> Enum.any?(&dynamic_gateway_call?/1)
    else
      _invalid -> false
    end
  end

  @spec dynamic_gateway_call?(Macro.t()) :: boolean()
  defp dynamic_gateway_call?({:model_gateway, _meta, args}) when is_list(args) do
    case args do
      [name, _opts] -> not (is_atom(name) or is_binary(name))
      _other_arity -> true
    end
  end

  defp dynamic_gateway_call?({{:., _dot_meta, [_receiver, :model_gateway]}, _meta, args})
       when is_list(args) do
    case args do
      [name, _opts] -> not (is_atom(name) or is_binary(name))
      _other_arity -> true
    end
  end

  defp dynamic_gateway_call?({:&, _meta, [{:/, _slash, [{:model_gateway, _, _}, _arity]}]}),
    do: true

  defp dynamic_gateway_call?(
         {:&, _meta, [{:/, _slash, [{{:., _, [_, :model_gateway]}, _, _}, _arity]}]}
       ),
       do: true

  defp dynamic_gateway_call?({:apply, _meta, [_mod, :model_gateway, _args]}), do: true

  defp dynamic_gateway_call?({{:., _, [_recv, :apply]}, _meta, [_mod, :model_gateway, _args]}),
    do: true

  defp dynamic_gateway_call?({:apply, _meta, [fun_expr, _args]}) when not is_atom(fun_expr),
    do: false

  defp dynamic_gateway_call?(_node), do: false

  @doc """
  Returns true if `config.exs`, `gui_settings.exs`, or `after.exs` contains a non-literal `model_gateway` name.
  """
  @spec unresolvable_gateway_names_on_disk?(String.t(), String.t()) :: boolean()
  def unresolvable_gateway_names_on_disk?(config_path, gui_settings_path)
      when is_binary(config_path) and is_binary(gui_settings_path) do
    after_path = Path.join(Path.dirname(config_path), "after.exs")

    [config_path, gui_settings_path, after_path]
    |> Enum.uniq()
    |> Enum.any?(fn path ->
      case File.read(path) do
        {:ok, bytes} -> unresolvable_gateway_names_in_source?(bytes)
        {:error, _reason} -> false
      end
    end)
  end

  @doc """
  Returns true when `config.exs` contains a managed block AND any `set(:agent_model, ...)` call after `# END minga onboarding`.
  """
  @spec post_block_agent_model?(String.t()) :: boolean()
  def post_block_agent_model?(config_path) when is_binary(config_path) do
    with {:ok, bytes} <- File.read(config_path),
         :ok <- check_utf8(bytes),
         {:ok, top_comments} <- parse_top_comments(bytes),
         {:ok, _begin_line, end_line, _end_text} <- find_comment_block(top_comments),
         {:ok, ast} <- Code.string_to_quoted(bytes, columns: true) do
      ast
      |> Macro.prewalker()
      |> Enum.any?(fn
        {:set, meta, [:agent_model, _val]} ->
          Keyword.get(meta, :line, 0) > end_line

        {{:., _dot, [_recv, :set]}, meta, [:agent_model, _val]} ->
          Keyword.get(meta, :line, 0) > end_line

        _other ->
          false
      end)
    else
      _no_block_or_unreadable -> false
    end
  end

  @doc "Returns true when the hydrated managed block contains a `set(:agent_model, ...)` directive."
  @spec managed_block_agent_model?(hydrated_block()) :: boolean()
  def managed_block_agent_model?(%{options: options, raw_lines: raw_lines}) do
    Map.has_key?(options, :agent_model) or
      raw_lines
      |> split_managed_declarations()
      |> Enum.any?(&(classify_managed_line(&1) == {:option, :agent_model}))
  end

  @doc """
  Returns all `model_gateway` names declared in `config.exs`, `gui_settings.exs`, and `after.exs`.
  """
  @spec declared_gateway_names_on_disk(String.t(), String.t()) :: MapSet.t(String.t())
  def declared_gateway_names_on_disk(config_path, gui_settings_path)
      when is_binary(config_path) and is_binary(gui_settings_path) do
    after_path = Path.join(Path.dirname(config_path), "after.exs")

    [config_path, gui_settings_path, after_path]
    |> Enum.uniq()
    |> Enum.reduce(MapSet.new(), fn path, acc ->
      case File.read(path) do
        {:ok, bytes} -> MapSet.union(acc, declared_gateway_names_in_source(bytes))
        {:error, _reason} -> acc
      end
    end)
  end

  @doc """
  Returns all gateway names currently occupied in the running route registry, on-disk config files, or the gateway credential store.
  """
  @spec occupied_gateway_names(keyword()) :: MapSet.t(String.t())
  def occupied_gateway_names(opts \\ []) do
    config_path = Keyword.get_lazy(opts, :config_path, &config_path/0)
    gui_settings_path = Keyword.get_lazy(opts, :gui_settings_path, &Loader.gui_settings_path/0)
    registry = Keyword.get(opts, :route_registry, InferenceRouteRegistry)
    cred_opts = Keyword.get(opts, :credential_opts, [])

    disk_names = declared_gateway_names_on_disk(config_path, gui_settings_path)
    registry_names = running_gateway_names(registry)
    cred_names = Credentials.gateway_credential_names(cred_opts)

    disk_names
    |> MapSet.union(registry_names)
    |> MapSet.union(cred_names)
  end

  @doc """
  Returns `:ok` if `name` is valid and unused across running routes, disk declarations, and `credentials.json`.
  """
  @spec validate_new_gateway_name(String.t(), keyword()) :: :ok | {:error, String.t()}
  def validate_new_gateway_name(name, opts \\ []) when is_binary(name) do
    trimmed = String.trim(name)
    config_path = Keyword.get_lazy(opts, :config_path, &config_path/0)
    gui_settings_path = Keyword.get_lazy(opts, :gui_settings_path, &Loader.gui_settings_path/0)

    cond do
      trimmed == "" ->
        {:error, "Enter a gateway name."}

      not Regex.match?(~r/^[a-z][a-z0-9_-]*$/, trimmed) ->
        {:error,
         "Use lowercase letters, numbers, dashes, or underscores (starting with a letter)."}

      unresolvable_gateway_names_on_disk?(config_path, gui_settings_path) ->
        {:error,
         "Existing config declares a dynamic model_gateway name that Setup cannot verify. Add or edit gateways directly in config.exs."}

      MapSet.member?(occupied_gateway_names(opts), trimmed) ->
        {:error,
         "Gateway \"#{trimmed}\" is already configured. Choose an unused name, edit config.exs to change endpoints, or use /model to rotate tokens."}

      true ->
        :ok
    end
  end

  @doc """
  Returns the config source that effectively sets `:agent_model` outside the managed block (if any), honoring load and source order including explicit `nil`.

  Load order is `config.exs` -> trusted `.minga.exs` -> `gui_settings.exs` -> `after.exs`. An assignment in `config.exs` before the managed block does not shadow a `:agent_model` directive written inside the managed block, so returning `:none` lets the user clear the wizard-owned choice.
  """
  @spec external_agent_model_source(String.t(), String.t(), String.t() | nil) ::
          {:ok, String.t() | nil | :dynamic, String.t()} | :none
  def external_agent_model_source(config_path, gui_settings_path, project_config_path \\ nil)
      when is_binary(config_path) and is_binary(gui_settings_path) do
    after_path = Path.join(Path.dirname(config_path), "after.exs")

    project_candidates =
      if is_binary(project_config_path) and project_config_path != "",
        do: [{project_config_path, ".minga.exs", :whole_file}],
        else: []

    candidates =
      Enum.concat([
        [
          {after_path, "after.exs", :whole_file},
          {gui_settings_path, "gui_settings.exs", :whole_file}
        ],
        project_candidates,
        [{config_path, display_path(config_path), :respect_managed_block}]
      ])

    Enum.find_value(candidates, :none, fn {path, label, mode} ->
      case external_agent_model_in_file(path, mode) do
        {:ok, value} -> {:ok, value, label}
        :none -> nil
      end
    end)
  end

  @doc """
  Validates a new company gateway draft via `MingaAgent.ModelGateway.new/2`.

  Manual entries must include `context_window` and `max_output` with `max_output < context_window`.
  """
  @spec build_gateway(gateway_draft(), keyword()) ::
          {:ok, ModelGateway.t()} | {:error, String.t()}
  def build_gateway(draft, opts \\ []) when is_map(draft) do
    name = draft |> Map.get(:name, "") |> String.trim()
    base_url = draft |> Map.get(:base_url, "") |> String.trim()
    manual_models = Map.get(draft, :manual_models, [])

    with :ok <- check_gateway_name(name, opts),
         {:ok, model_specs} <- build_manual_model_specs(manual_models) do
      gateway_opts =
        if model_specs == [] do
          [base_url: base_url]
        else
          [base_url: base_url, models: model_specs]
        end

      ModelGateway.new(name, gateway_opts)
    end
  end

  @spec check_gateway_name(String.t(), keyword()) :: :ok | {:error, String.t()}
  defp check_gateway_name(name, opts) do
    case Keyword.fetch(opts, :existing_names) do
      {:ok, names} -> validate_gateway_name_against(name, names)
      :error -> validate_new_gateway_name(name, opts)
    end
  end

  @spec validate_gateway_name_against(String.t(), MapSet.t(String.t())) ::
          :ok | {:error, String.t()}
  defp validate_gateway_name_against(trimmed, existing_names) do
    cond do
      trimmed == "" ->
        {:error, "Enter a gateway name."}

      not Regex.match?(~r/^[a-z][a-z0-9_-]*$/, trimmed) ->
        {:error,
         "Use lowercase letters, numbers, dashes, or underscores (starting with a letter)."}

      MapSet.member?(existing_names, trimmed) ->
        {:error,
         "Gateway \"#{trimmed}\" is already configured. Choose an unused name, edit config.exs to change endpoints, or use /model to rotate tokens."}

      true ->
        :ok
    end
  end

  @doc """
  Merges wizard-managed directives into an existing `config.exs` without disturbing hand-written code.

  Preserves untouched declarations inside the existing managed block verbatim (including declarations for gated-off steps, existing extensions, and existing `model_gateway` declarations).
  """
  @spec merge_existing(String.t(), options_map()) :: String.t()
  def merge_existing(existing, options) when is_binary(existing) and is_map(options) do
    case merge_existing_source(existing, %{options: options}) do
      {:ok, updated} -> updated
      {:error, _reason} -> append_block(existing, managed_block(options))
    end
  end

  @doc """
  Builds the proposed updated `config.exs` source applying `changes` while preserving untouched declarations inside the managed block verbatim.
  """
  @spec plan_source(binary() | :missing, managed_changes()) ::
          {:ok, String.t()}
          | {:error,
             :invalid_utf8
             | :invalid_syntax
             | :unresolvable_gateway_names
             | {:duplicate_gateway, String.t()}}
  def plan_source(:missing, changes) when is_map(changes) do
    {:ok, "use Minga.Config\n\n" <> build_managed_block([], changes) <> "\n"}
  end

  def plan_source(existing, changes) when is_binary(existing) and is_map(changes) do
    with :ok <- check_gateway_absent_in_source(existing, Map.get(changes, :new_gateway)) do
      merge_existing_source(existing, changes)
    end
  end

  @spec check_gateway_absent_in_source(binary(), ModelGateway.t() | nil) ::
          :ok | {:error, :unresolvable_gateway_names | {:duplicate_gateway, String.t()}}
  defp check_gateway_absent_in_source(_existing, nil), do: :ok

  defp check_gateway_absent_in_source(existing, %ModelGateway{name: name}) do
    cond do
      unresolvable_gateway_names_in_source?(existing) ->
        {:error, :unresolvable_gateway_names}

      MapSet.member?(declared_gateway_names_in_source(existing), name) ->
        {:error, {:duplicate_gateway, name}}

      true ->
        :ok
    end
  end

  @doc "Captures whether `path` currently exists and its exact bytes so a failed follow-up write can roll back."
  @spec snapshot(String.t()) :: {:ok, snapshot()} | {:error, term()}
  def snapshot(path) when is_binary(path) do
    case File.read(path) do
      {:ok, bytes} -> {:ok, {:existing, bytes}}
      {:error, :enoent} -> {:ok, :missing}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Restores `path` to a previously captured snapshot (rewriting prior bytes or deleting a newly created file)."
  @spec restore(String.t(), snapshot()) :: :ok | {:error, term()}
  def restore(path, :missing) when is_binary(path) do
    if not File.exists?(path) and not File.dir?(Path.dirname(path)) do
      :ok
    else
      with_config_lock(path, fn -> restore_unlocked(path, :missing) end)
    end
  end

  def restore(path, {:existing, bytes}) when is_binary(path) and is_binary(bytes) do
    with_config_lock(path, fn -> atomic_write(path, bytes) end)
  end

  @doc """
  Writes `source` atomically to `path` under the file lock only if the current file still matches `expected_snapshot`.

  Returns `{:error, :concurrent_modification}` when another writer modified `path` since the snapshot was taken.
  """
  @spec write_if_unchanged(String.t(), snapshot(), String.t()) ::
          :ok | {:error, :concurrent_modification | term()}
  def write_if_unchanged(path, expected_snapshot, source)
      when is_binary(path) and is_binary(source) do
    with_config_lock(path, fn ->
      with :ok <- verify_expected_snapshot(path, expected_snapshot) do
        atomic_write(path, source)
      end
    end)
  end

  @doc """
  Verifies `path` still holds `expected_bytes` and restores `prior_snapshot` under a single lock hold.

  Returns `{:error, :concurrent_modification}` without modifying the file if `path` changed concurrently.
  """
  @spec restore_if_matches(String.t(), String.t(), snapshot()) ::
          :ok | {:error, :concurrent_modification | term()}
  def restore_if_matches(path, expected_bytes, prior_snapshot)
      when is_binary(path) and is_binary(expected_bytes) do
    with_config_lock(path, fn ->
      case File.read(path) do
        {:ok, ^expected_bytes} -> restore_unlocked(path, prior_snapshot)
        {:ok, _other} -> {:error, :concurrent_modification}
        {:error, :enoent} when prior_snapshot == :missing -> :ok
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  @spec restore_unlocked(String.t(), snapshot()) :: :ok | {:error, term()}
  defp restore_unlocked(path, :missing) do
    case File.rm(path) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp restore_unlocked(path, {:existing, bytes}), do: atomic_write(path, bytes)

  @doc """
  Writes onboarding configuration atomically to `config.exs`.

  Options:
  - `:path` — explicit target path (defaults to `config_path/0`, honoring `$XDG_CONFIG_HOME`)
  - `:mode` — `:managed` (default) writes/merges managed directives; `:minimal` writes a clean minimal default `use Minga.Config` only when creating a new file
  - `:changes` — full `managed_changes()` map (overrides `options` when provided)
  - `:expected_snapshot` — when provided, refuses to overwrite `path` if disk content changed since the snapshot (`{:error, :concurrent_modification}`)
  """
  @spec write(options_map(), keyword()) :: :ok | {:error, term()}
  def write(options \\ %{}, opts \\ []) when is_map(options) and is_list(opts) do
    path = Keyword.get_lazy(opts, :path, &config_path/0)
    mode = Keyword.get(opts, :mode, :managed)
    changes = Keyword.get(opts, :changes, %{options: options})
    expected_snapshot = Keyword.get(opts, :expected_snapshot, :any)

    with_config_lock(path, fn ->
      with :ok <- verify_expected_snapshot(path, expected_snapshot),
           {:ok, body} <- plan_write_body(path, mode, changes) do
        atomic_write(path, body)
      end
    end)
  end

  @spec with_config_lock(String.t(), (-> result)) :: result | {:error, term()}
        when result: term()
  defp with_config_lock(path, fun) do
    with :ok <- File.mkdir_p(Path.dirname(path)) do
      Minga.FileLock.with_lock(path, fun)
    end
  end

  @spec verify_expected_snapshot(String.t(), snapshot() | :any) ::
          :ok | {:error, :concurrent_modification | term()}
  defp verify_expected_snapshot(_path, :any), do: :ok

  defp verify_expected_snapshot(path, expected) do
    case snapshot(path) do
      {:ok, ^expected} -> :ok
      {:ok, _other} -> {:error, :concurrent_modification}
      {:error, _reason} = error -> error
    end
  end

  @spec plan_write_body(String.t(), :managed | :minimal, managed_changes()) ::
          {:ok, String.t()} | {:error, term()}
  defp plan_write_body(path, mode, changes) do
    case {mode, File.read(path)} do
      {:minimal, {:error, :enoent}} -> {:ok, generate_minimal_default()}
      {:minimal, {:ok, existing}} -> {:ok, existing}
      {:managed, {:error, :enoent}} -> plan_source(:missing, changes)
      {:managed, {:ok, existing}} -> plan_source(existing, changes)
      {_mode, {:error, reason}} -> {:error, reason}
    end
  end

  @doc "Builds semantic `ConfigPreviewLine` entries reflecting the active wizard step and draft options/changes."
  @spec preview_lines(options_map(), step_id(), keyword()) :: [ConfigPreviewLine.t()]
  def preview_lines(options, active_step, opts \\ []) when is_map(options) do
    changes = Keyword.get(opts, :changes)
    twist? = Keyword.get(opts, :twist?, active_step == :ai)
    entries = preview_entries(options, changes)
    active_flags = Enum.map(entries, fn {step, _tokens} -> step == active_step end)

    twist_kinds =
      if twist? do
        compute_twist_kinds(active_flags)
      else
        List.duplicate(:none, length(entries))
      end

    [
      %ConfigPreviewLine{
        line_number: 1,
        is_active_step?: false,
        twist_kind: :none,
        tokens: [
          %Token{text: "use", tone: :syntax_keyword},
          %Token{text: " Minga.Config", tone: :syntax_module}
        ]
      }
      | entries
        |> Enum.zip(twist_kinds)
        |> Enum.with_index(2)
        |> Enum.map(fn {{{step, tokens}, twist}, line_number} ->
          %ConfigPreviewLine{
            line_number: line_number,
            is_active_step?: step == active_step,
            twist_kind: twist,
            tokens: tokens
          }
        end)
    ]
  end

  @doc "Formats preview lines into plain Elixir source text for clipboard copy."
  @spec preview_text(options_map(), keyword()) :: String.t()
  def preview_text(options, opts \\ []) when is_map(options) do
    case Keyword.get(opts, :changes) do
      nil ->
        generate_fresh(options)

      changes ->
        "use Minga.Config\n\n" <> build_managed_block([], changes) <> "\n"
    end
  end

  @doc "Formats a validated `ModelGateway` declaration line."
  @spec format_gateway_declaration(ModelGateway.t(), keyword()) :: String.t()
  def format_gateway_declaration(%ModelGateway{} = gateway, opts \\ []) do
    qualified? = Keyword.get(opts, :qualified?, true)
    prefix = if qualified?, do: "Elixir.Minga.Config.model_gateway", else: "model_gateway"
    name_atom = String.to_atom(gateway.name)
    base_url_str = Writer.format_value(gateway.base_url)

    if map_size(gateway.models) == 0 do
      "#{prefix}(:#{name_atom}, base_url: #{base_url_str})"
    else
      models_str =
        gateway.models
        |> Enum.sort_by(fn {id, _model} -> id end)
        |> Enum.map_join(", ", fn {id, model} ->
          "{#{inspect(id)}, [context_window: #{model.context_window}, max_output: #{model.max_output}, tools: #{model.tools?}]}"
        end)

      "#{prefix}(:#{name_atom}, base_url: #{base_url_str}, models: [#{models_str}])"
    end
  end

  @doc "Returns a short human-readable message for a config write failure."
  @spec format_error(String.t(), term()) :: String.t()
  def format_error(path, reason) when is_binary(path) do
    "Could not write #{display_path(path)}: #{error_detail(reason)}"
  end

  @doc "Validates a managed option value using `Minga.Config.Options.validate_option/2`."
  @spec valid_option?(managed_option_key(), term()) :: boolean()
  def valid_option?(key, value) when key in @all_managed_option_keys do
    Options.validate_option(key, value) == :ok
  end

  # ── Private helpers ────────────────────────────────────────────────────────

  @spec error_detail(term()) :: String.t()
  defp error_detail(:unresolvable_gateway_names),
    do: "existing config declares a dynamic model_gateway name that Setup cannot verify"

  defp error_detail({:duplicate_gateway, name}),
    do: "gateway \"#{name}\" is already declared in config.exs"

  defp error_detail(:eacces), do: "permission denied"
  defp error_detail(:enospc), do: "no space left on device"
  defp error_detail(:erofs), do: "read-only filesystem"
  defp error_detail(:eisdir), do: "path is a directory"
  defp error_detail(:enotdir), do: "parent path is not a directory"
  defp error_detail(:invalid_utf8), do: "file is not valid UTF-8"
  defp error_detail(:invalid_syntax), do: "existing file has a syntax error"

  defp error_detail(reason) when is_atom(reason),
    do: reason |> :file.format_error() |> List.to_string()

  defp error_detail(reason), do: inspect(reason)

  @spec managed_block(options_map()) :: String.t()
  defp managed_block(options), do: build_managed_block([], %{options: options})

  @spec build_managed_block([String.t()], managed_changes()) :: String.t()
  defp build_managed_block(existing_lines, changes) do
    options = Map.get(changes, :options, %{})
    clear_options = MapSet.new(Map.get(changes, :clear_options, []))
    add_extensions = Map.get(changes, :add_extensions, [])
    remove_extensions = MapSet.new(Map.get(changes, :remove_extensions, []))
    ext_source = Map.get(changes, :extension_source, :hex)
    new_gateway = Map.get(changes, :new_gateway)

    {kept_lines, seen_options, seen_extensions} =
      preserve_managed_lines(existing_lines, options, clear_options, remove_extensions)

    new_option_lines =
      @ordered_managed_option_keys
      |> Enum.filter(&(Map.has_key?(options, &1) and not MapSet.member?(seen_options, &1)))
      |> Enum.map(&format_option_line(&1, Map.fetch!(options, &1)))

    new_extension_lines =
      add_extensions
      |> Enum.uniq()
      |> Enum.reject(&MapSet.member?(seen_extensions, &1))
      |> Enum.flat_map(&format_new_extension(&1, ext_source))

    new_gateway_lines =
      case new_gateway do
        %ModelGateway{} = gw -> [format_gateway_declaration(gw)]
        nil -> []
      end

    body_lines =
      Enum.reverse(kept_lines) ++ new_option_lines ++ new_extension_lines ++ new_gateway_lines

    Enum.join([@begin_marker | body_lines] ++ [@end_marker], "\n")
  end

  @spec preserve_managed_lines(
          [String.t()],
          options_map(),
          MapSet.t(managed_option_key()),
          MapSet.t(OnboardingExtensions.extension_id())
        ) ::
          {[String.t()], MapSet.t(managed_option_key()),
           MapSet.t(OnboardingExtensions.extension_id())}
  defp preserve_managed_lines(existing_lines, options, clear_options, remove_extensions) do
    existing_lines
    |> split_managed_declarations()
    |> Enum.reduce({[], MapSet.new(), MapSet.new()}, fn chunk, acc ->
      preserve_one_managed_line(chunk, options, clear_options, remove_extensions, acc)
    end)
  end

  @spec preserve_one_managed_line(
          String.t(),
          options_map(),
          MapSet.t(managed_option_key()),
          MapSet.t(OnboardingExtensions.extension_id()),
          {[String.t()], MapSet.t(managed_option_key()),
           MapSet.t(OnboardingExtensions.extension_id())}
        ) ::
          {[String.t()], MapSet.t(managed_option_key()),
           MapSet.t(OnboardingExtensions.extension_id())}
  defp preserve_one_managed_line(
         line,
         options,
         clear_options,
         remove_extensions,
         {acc, opts, exts}
       ) do
    case classify_managed_line(line) do
      {:option, key} ->
        preserve_option_line(line, key, options, clear_options, {acc, opts, exts})

      {:extension, ext_id} ->
        preserve_extension_line(line, ext_id, remove_extensions, {acc, opts, exts})

      :other ->
        {[line | acc], opts, exts}
    end
  end

  @spec preserve_option_line(
          String.t(),
          managed_option_key(),
          options_map(),
          MapSet.t(managed_option_key()),
          {[String.t()], MapSet.t(managed_option_key()),
           MapSet.t(OnboardingExtensions.extension_id())}
        ) ::
          {[String.t()], MapSet.t(managed_option_key()),
           MapSet.t(OnboardingExtensions.extension_id())}
  defp preserve_option_line(line, key, options, clear_options, {acc, opts, exts}) do
    cond do
      MapSet.member?(clear_options, key) ->
        {acc, opts, exts}

      Map.has_key?(options, key) ->
        {[format_option_line(key, Map.fetch!(options, key)) | acc], MapSet.put(opts, key), exts}

      true ->
        {[line | acc], MapSet.put(opts, key), exts}
    end
  end

  @spec preserve_extension_line(
          String.t(),
          OnboardingExtensions.extension_id(),
          MapSet.t(OnboardingExtensions.extension_id()),
          {[String.t()], MapSet.t(managed_option_key()),
           MapSet.t(OnboardingExtensions.extension_id())}
        ) ::
          {[String.t()], MapSet.t(managed_option_key()),
           MapSet.t(OnboardingExtensions.extension_id())}
  defp preserve_extension_line(line, ext_id, remove_extensions, {acc, opts, exts}) do
    if MapSet.member?(remove_extensions, ext_id),
      do: {acc, opts, exts},
      else: {[line | acc], opts, MapSet.put(exts, ext_id)}
  end

  @spec format_new_extension(
          OnboardingExtensions.extension_id(),
          OnboardingExtensions.source_kind()
        ) ::
          [String.t()]
  defp format_new_extension(ext_id, ext_source) do
    case OnboardingExtensions.default_opts(ext_id, ext_source) do
      {:ok, opts} -> [OnboardingExtensions.format_declaration(ext_id, opts)]
      :error -> []
    end
  end

  @spec format_option_line(managed_option_key(), term()) :: String.t()
  defp format_option_line(key, value) do
    "Elixir.Minga.Config.set(:#{key}, #{Writer.format_value(value)})"
  end

  @spec classify_managed_line(String.t()) ::
          {:option, managed_option_key()}
          | {:extension, OnboardingExtensions.extension_id()}
          | :other
  defp classify_managed_line(line) do
    trimmed = String.trim(line)

    if trimmed == "" or String.starts_with?(trimmed, "#") do
      :other
    else
      case Code.string_to_quoted(trimmed) do
        {:ok, {:set, _meta, [key, _val]}} when key in @all_managed_option_keys ->
          {:option, key}

        {:ok, {{:., _dot, [_recv, :set]}, _meta, [key, _val]}}
        when key in @all_managed_option_keys ->
          {:option, key}

        {:ok, {:extension, _meta, [ext_id, _opts]}} when is_atom(ext_id) ->
          classify_extension_id(ext_id)

        {:ok, {{:., _dot, [_recv, :extension]}, _meta, [ext_id, _opts]}} when is_atom(ext_id) ->
          classify_extension_id(ext_id)

        _other ->
          :other
      end
    end
  end

  @spec classify_extension_id(atom()) ::
          {:extension, OnboardingExtensions.extension_id()} | :other
  defp classify_extension_id(ext_id) do
    case OnboardingExtensions.fetch(ext_id) do
      {:ok, %{id: id}} -> {:extension, id}
      :error -> :other
    end
  end

  @spec split_managed_declarations([String.t()]) :: [String.t()]
  defp split_managed_declarations([]), do: []

  defp split_managed_declarations(lines) do
    block_source = Enum.join(lines, "\n")

    if String.trim(block_source) == "" do
      lines
    else
      case parse_declaration_spans(block_source) do
        {:ok, spans} -> slice_lines_by_spans(lines, spans)
        :error -> lines
      end
    end
  end

  @spec parse_declaration_spans(String.t()) :: {:ok, [{pos_integer(), pos_integer()}]} | :error
  defp parse_declaration_spans(source) do
    parser_opts = [
      columns: true,
      token_metadata: true,
      literal_encoder: fn _literal, meta -> {:ok, {:__literal__, meta, []}} end
    ]

    with {:ok, ast, _comments} <- Code.string_to_quoted_with_comments(source, parser_opts),
         {:ok, token_spans} <- paired_token_spans(source) do
      ast_spans =
        ast
        |> top_level_expressions()
        |> Enum.map(&expression_line_span/1)
        |> Enum.reject(&is_nil/1)

      {:ok, merge_line_spans(ast_spans ++ token_spans)}
    else
      _error -> :error
    end
  end

  @spec merge_line_spans([{pos_integer(), pos_integer()}]) :: [{pos_integer(), pos_integer()}]
  defp merge_line_spans(spans) do
    spans
    |> Enum.sort()
    |> Enum.reduce([], fn
      {min_l, max_l}, [{prev_min, prev_max} | rest] when min_l <= prev_max ->
        [{prev_min, max(prev_max, max_l)} | rest]

      span, acc ->
        [span | acc]
    end)
    |> Enum.reverse()
  end

  @spec slice_lines_by_spans([String.t()], [{pos_integer(), pos_integer()}]) :: [String.t()]
  defp slice_lines_by_spans(lines, spans) do
    total = length(lines)
    indexed = Enum.with_index(lines, 1)

    {chunks, next_line} =
      Enum.reduce(spans, {[], 1}, fn {min_l, max_l}, {acc, cursor} ->
        leading =
          indexed
          |> Enum.filter(fn {_line, idx} -> idx >= cursor and idx < min_l end)
          |> Enum.map(fn {line, _idx} -> line end)

        chunk_text =
          indexed
          |> Enum.filter(fn {_line, idx} -> idx >= min_l and idx <= max_l end)
          |> Enum.map_join("\n", fn {line, _idx} -> line end)

        acc_with_leading = Enum.reduce(leading, acc, fn l, a -> [l | a] end)

        next_acc =
          if chunk_text == "", do: acc_with_leading, else: [chunk_text | acc_with_leading]

        {next_acc, max(cursor, max_l + 1)}
      end)

    trailing =
      if next_line <= total do
        indexed
        |> Enum.filter(fn {_line, idx} -> idx >= next_line end)
        |> Enum.map(fn {line, _idx} -> line end)
      else
        []
      end

    Enum.reverse(chunks) ++ trailing
  end

  @spec parse_block_declarations([String.t()]) :: %{
          options: options_map(),
          extensions: %{optional(OnboardingExtensions.extension_id()) => String.t()},
          gateways: [String.t()]
        }
  defp parse_block_declarations(lines) do
    lines
    |> split_managed_declarations()
    |> Enum.reduce(%{options: %{}, extensions: %{}, gateways: []}, fn chunk, acc ->
      trimmed = String.trim(chunk)

      if trimmed == "" or String.starts_with?(trimmed, "#") do
        acc
      else
        record_block_ast(trimmed, chunk, acc)
      end
    end)
    |> Map.update!(:gateways, &Enum.reverse/1)
  end

  @spec record_block_ast(String.t(), String.t(), map()) :: map()
  defp record_block_ast(trimmed, original_line, acc) do
    case Code.string_to_quoted(trimmed) do
      {:ok, {:set, _meta, [key, val]}} when key in @all_managed_option_keys ->
        put_hydrated_option(acc, key, val)

      {:ok, {{:., _dot, [_recv, :set]}, _meta, [key, val]}}
      when key in @all_managed_option_keys ->
        put_hydrated_option(acc, key, val)

      {:ok, {:extension, _meta, [ext_id, _opts]}} when is_atom(ext_id) ->
        put_hydrated_extension(acc, ext_id, original_line)

      {:ok, {{:., _dot, [_recv, :extension]}, _meta, [ext_id, _opts]}} when is_atom(ext_id) ->
        put_hydrated_extension(acc, ext_id, original_line)

      {:ok, {:model_gateway, _meta, [name, _opts]}} ->
        put_hydrated_gateway(acc, name)

      {:ok, {{:., _dot, [_recv, :model_gateway]}, _meta, [name, _opts]}} ->
        put_hydrated_gateway(acc, name)

      _other ->
        acc
    end
  end

  @spec put_hydrated_option(map(), managed_option_key(), Macro.t()) :: map()
  defp put_hydrated_option(acc, key, val)
       when is_atom(val) or is_binary(val) or is_integer(val) or is_boolean(val) or is_nil(val) do
    put_in(acc.options[key], val)
  end

  defp put_hydrated_option(acc, _key, _non_literal), do: acc

  @spec put_hydrated_extension(map(), atom(), String.t()) :: map()
  defp put_hydrated_extension(acc, ext_id, line) do
    case OnboardingExtensions.fetch(ext_id) do
      {:ok, %{id: id}} -> put_in(acc.extensions[id], line)
      :error -> acc
    end
  end

  @spec put_hydrated_gateway(map(), Macro.t()) :: map()
  defp put_hydrated_gateway(acc, name) when is_atom(name) do
    %{acc | gateways: [Atom.to_string(name) | acc.gateways]}
  end

  defp put_hydrated_gateway(acc, name) when is_binary(name) do
    %{acc | gateways: [name | acc.gateways]}
  end

  defp put_hydrated_gateway(acc, _other), do: acc

  @spec put_gateway_name(MapSet.t(String.t()), Macro.t()) :: MapSet.t(String.t())
  defp put_gateway_name(acc, name) when is_atom(name), do: MapSet.put(acc, Atom.to_string(name))
  defp put_gateway_name(acc, name) when is_binary(name), do: MapSet.put(acc, name)
  defp put_gateway_name(acc, _other), do: acc

  @spec running_gateway_names(GenServer.server() | nil) :: MapSet.t(String.t())
  defp running_gateway_names(nil), do: MapSet.new()

  defp running_gateway_names(registry) do
    registry
    |> InferenceRouteRegistry.list()
    |> Enum.flat_map(fn entry ->
      case ModelGateway.name_from_route_id(entry.spec.id) do
        {:ok, name} -> [name]
        :error -> []
      end
    end)
    |> MapSet.new()
  catch
    :exit, _reason -> MapSet.new()
  end

  @spec external_agent_model_in_file(String.t(), :whole_file | :respect_managed_block) ::
          {:ok, String.t() | nil | :dynamic} | :none
  defp external_agent_model_in_file(path, :whole_file) do
    with {:ok, bytes} <- File.read(path),
         :ok <- check_utf8(bytes) do
      find_agent_model_in_source(bytes)
    else
      _missing_or_invalid -> :none
    end
  end

  defp external_agent_model_in_file(path, :respect_managed_block) do
    with {:ok, bytes} <- File.read(path),
         :ok <- check_utf8(bytes) do
      find_external_agent_model_in_config(bytes)
    else
      _missing_or_invalid -> :none
    end
  end

  @spec find_external_agent_model_in_config(String.t()) ::
          {:ok, String.t() | nil | :dynamic} | :none
  defp find_external_agent_model_in_config(source) do
    with {:ok, top_comments} <- parse_top_comments(source),
         {:ok, begin_line, end_line, _end_text} <- find_comment_block(top_comments) do
      assignments = agent_model_assignments(source)
      after_block = Enum.filter(assignments, fn {line, _val} -> line > end_line end)
      before_block = Enum.filter(assignments, fn {line, _val} -> line < begin_line end)

      cond do
        after_block != [] ->
          last_assignment(after_block)

        match?({:ok, "apple:system"}, last_assignment(before_block)) ->
          {:ok, "apple:system"}

        match?({:ok, :dynamic}, last_assignment(before_block)) ->
          {:ok, :dynamic}

        true ->
          :none
      end
    else
      _no_block ->
        # Without a managed block, the wizard appends after config.exs, so only an existing
        # apple:system assignment (or a dynamic expression resolving to it) locks the toggle.
        case find_agent_model_in_source(source) do
          {:ok, "apple:system"} -> {:ok, "apple:system"}
          {:ok, :dynamic} -> {:ok, :dynamic}
          _other -> :none
        end
    end
  end

  @spec find_agent_model_in_source(String.t()) :: {:ok, String.t() | nil | :dynamic} | :none
  defp find_agent_model_in_source(source) do
    source |> agent_model_assignments() |> last_assignment()
  end

  @spec last_assignment([{pos_integer(), String.t() | nil | :dynamic}]) ::
          {:ok, String.t() | nil | :dynamic} | :none
  defp last_assignment([]), do: :none

  defp last_assignment(list) do
    {_line, val} = Enum.reduce(list, nil, fn entry, _acc -> entry end)
    {:ok, val}
  end

  @spec agent_model_assignments(String.t()) :: [{pos_integer(), String.t() | nil | :dynamic}]
  defp agent_model_assignments(source) do
    case Code.string_to_quoted(source, columns: true) do
      {:ok, ast} ->
        ast
        |> top_level_expressions()
        |> Enum.flat_map(&extract_agent_model_expr/1)

      {:error, _reason} ->
        []
    end
  end

  @spec extract_agent_model_expr(Macro.t()) :: [{pos_integer(), String.t() | nil | :dynamic}]
  defp extract_agent_model_expr({:set, meta, [:agent_model, value]})
       when is_binary(value) or is_nil(value) do
    [{Keyword.get(meta, :line, 1), value}]
  end

  defp extract_agent_model_expr({:set, meta, [:agent_model, _dynamic]}) do
    [{Keyword.get(meta, :line, 1), :dynamic}]
  end

  defp extract_agent_model_expr({{:., _dot, [_recv, :set]}, meta, [:agent_model, value]})
       when is_binary(value) or is_nil(value) do
    [{Keyword.get(meta, :line, 1), value}]
  end

  defp extract_agent_model_expr({{:., _dot, [_recv, :set]}, meta, [:agent_model, _dynamic]}) do
    [{Keyword.get(meta, :line, 1), :dynamic}]
  end

  defp extract_agent_model_expr(_expr), do: []

  @spec build_manual_model_specs([gateway_model_entry()]) ::
          {:ok, [{String.t(), keyword()}]} | {:error, String.t()}
  defp build_manual_model_specs(entries) when is_list(entries) do
    Enum.reduce_while(entries, {:ok, []}, fn entry, {:ok, acc} ->
      id = entry |> Map.get(:id, "") |> String.trim()
      ctx = Map.get(entry, :context_window, 0)
      max_out = Map.get(entry, :max_output, 0)
      tools? = Map.get(entry, :tools?, false)

      cond do
        id == "" ->
          {:halt, {:error, "Manual gateway model ID cannot be empty."}}

        not is_integer(ctx) or ctx <= 0 or not is_integer(max_out) or max_out <= 0 ->
          {:halt,
           {:error, "Model \"#{id}\" needs positive context_window and max_output values."}}

        max_out >= ctx ->
          {:halt,
           {:error,
            "Model \"#{id}\" requires max_output (#{max_out}) to be smaller than context_window (#{ctx})."}}

        true ->
          {:cont, {:ok, [{id, [context_window: ctx, max_output: max_out, tools: tools?]} | acc]}}
      end
    end)
    |> case do
      {:ok, specs} -> {:ok, Enum.reverse(specs)}
      {:error, _reason} = error -> error
    end
  end

  @spec merge_existing_source(binary(), managed_changes()) ::
          {:ok, String.t()} | {:error, :invalid_utf8 | :invalid_syntax}
  defp merge_existing_source(existing, changes) do
    if String.valid?(existing) do
      with {:ok, top_comments} <- parse_top_comments(existing) do
        {:ok, merge_parsed_existing(existing, top_comments, changes)}
      end
    else
      {:error, :invalid_utf8}
    end
  end

  @spec parse_top_comments(String.t()) :: {:ok, [map()]} | {:error, :invalid_syntax}
  defp parse_top_comments(existing) do
    parser_opts = [
      columns: true,
      token_metadata: true,
      literal_encoder: fn _literal, meta -> {:ok, {:__literal__, meta, []}} end
    ]

    with {:ok, ast, comments} <- Code.string_to_quoted_with_comments(existing, parser_opts),
         {:ok, token_spans} <- paired_token_spans(existing) do
      {:ok, top_level_comments(comments, ast, token_spans)}
    else
      {:error, _reason} -> {:error, :invalid_syntax}
    end
  end

  @spec extract_block_lines(String.t(), pos_integer(), pos_integer()) :: [String.t()]
  defp extract_block_lines(source, begin_line, end_line) do
    if end_line <= begin_line + 1 do
      []
    else
      source
      |> String.split(~r/\r?\n/)
      |> Enum.slice(begin_line..(end_line - 2))
    end
  end

  @spec top_level_comments([map()], Macro.t(), [{pos_integer(), pos_integer()}]) :: [map()]
  defp top_level_comments(comments, ast, token_spans) do
    ast_spans =
      ast
      |> top_level_expressions()
      |> Enum.map(&expression_line_span/1)
      |> Enum.reject(&is_nil/1)

    spans = ast_spans ++ token_spans

    Enum.reject(comments, fn %{line: line} ->
      Enum.any?(spans, fn {min_line, max_line} -> line >= min_line and line <= max_line end)
    end)
  end

  @spec paired_token_spans(String.t()) ::
          {:ok, [{pos_integer(), pos_integer()}]} | {:error, :unbalanced_tokens}
  defp paired_token_spans(existing) do
    case :elixir_tokenizer.tokenize(String.to_charlist(existing), 1, 1,
           existing_atoms_only: false
         ) do
      {:ok, _line, _col, _warnings, rev_tokens, _terminators} ->
        collect_paired_token_spans(Enum.reverse(rev_tokens))

      {:error, _reason, _line, _col, _tokens} ->
        {:error, :unbalanced_tokens}
    end
  end

  @spec collect_paired_token_spans([tuple()]) ::
          {:ok, [{pos_integer(), pos_integer()}]} | {:error, :unbalanced_tokens}
  defp collect_paired_token_spans(tokens) do
    tokens
    |> Enum.reduce_while({[], []}, fn
      {opener, {line, _col, _}}, {spans, stack}
      when opener in [:"(", :"[", :"{", :"<<", :do, :fn] ->
        {:cont, {spans, [line | stack]}}

      {closer, {line, _col, _}}, {spans, [open_line | rest]}
      when closer in [:")", :"]", :"}", :">>", :end] ->
        next_spans = if rest == [], do: [{open_line, line} | spans], else: spans
        {:cont, {next_spans, rest}}

      {closer, _meta}, _acc when closer in [:")", :"]", :"}", :">>", :end] ->
        {:halt, :error}

      _other, acc ->
        {:cont, acc}
    end)
    |> case do
      {spans, []} -> {:ok, spans}
      _unbalanced -> {:error, :unbalanced_tokens}
    end
  end

  @spec top_level_expressions(Macro.t()) :: [Macro.t()]
  defp top_level_expressions({:__block__, _meta, []}), do: []
  defp top_level_expressions({:__block__, [], [_, _ | _] = exprs}), do: exprs
  defp top_level_expressions(expr), do: [expr]

  @spec expression_line_span(Macro.t()) :: {pos_integer(), pos_integer()} | nil
  defp expression_line_span(expr) do
    case collect_ast_lines(expr, []) do
      [] -> nil
      lines -> {Enum.min(lines), Enum.max(lines)}
    end
  end

  @spec collect_ast_lines(term(), [pos_integer()]) :: [pos_integer()]
  defp collect_ast_lines({form, meta, args}, acc) when is_list(meta) do
    acc = collect_meta_lines(meta, acc)
    acc = collect_ast_lines(form, acc)
    collect_ast_lines(args, acc)
  end

  defp collect_ast_lines({left, right}, acc) do
    acc = collect_ast_lines(left, acc)
    collect_ast_lines(right, acc)
  end

  defp collect_ast_lines(list, acc) when is_list(list) do
    Enum.reduce(list, acc, &collect_ast_lines/2)
  end

  defp collect_ast_lines(_other, acc), do: acc

  @spec collect_meta_lines(list(), [pos_integer()]) :: [pos_integer()]
  defp collect_meta_lines(meta, acc) do
    Enum.reduce(meta, acc, fn
      {:end_of_expression, _val}, lines -> lines
      {:line, line}, lines when is_integer(line) and line > 0 -> [line | lines]
      {_key, nested}, lines when is_list(nested) -> collect_meta_lines(nested, lines)
      _other, lines -> lines
    end)
  end

  @spec merge_parsed_existing(String.t(), [map()], managed_changes()) :: String.t()
  defp merge_parsed_existing(existing, comments, changes) do
    case find_comment_block(comments) do
      {:ok, begin_line, end_line, end_text} ->
        existing_lines = extract_block_lines(existing, begin_line, end_line)
        block = build_managed_block(existing_lines, changes)
        annotation = String.replace_prefix(end_text, @end_marker, "")
        newlines = :binary.matches(existing, "\n")
        start_offset = line_start_offset(newlines, begin_line)
        end_offset = line_end_offset(existing, newlines, end_line)
        prefix = binary_part(existing, 0, start_offset)
        suffix = binary_part(existing, end_offset, byte_size(existing) - end_offset)
        prefix <> block <> annotation <> suffix

      :not_found ->
        append_block(existing, build_managed_block([], changes))
    end
  end

  @spec find_comment_block([map()]) ::
          {:ok, pos_integer(), pos_integer(), String.t()} | :not_found
  defp find_comment_block(comments) do
    comments
    |> Enum.flat_map(&classify_delimiter_comment/1)
    |> Enum.reduce_while(nil, fn
      {:begin, line}, _current_begin ->
        {:cont, line}

      {:end, _end_line, _end_text}, nil ->
        {:cont, nil}

      {:end, end_line, end_text}, begin_line ->
        {:halt, {:ok, begin_line, end_line, end_text}}
    end)
    |> case do
      {:ok, _begin_line, _end_line, _end_text} = found -> found
      _unclosed -> :not_found
    end
  end

  @spec classify_delimiter_comment(map()) ::
          [{:begin, pos_integer()} | {:end, pos_integer(), String.t()}]
  defp classify_delimiter_comment(%{line: line, column: 1, text: text}) do
    trimmed = trim_trailing_horizontal(text)

    cond do
      Regex.match?(@begin_marker_regex, trimmed) -> [{:begin, line}]
      Regex.match?(@end_marker_regex, trimmed) -> [{:end, line, trimmed}]
      true -> []
    end
  end

  defp classify_delimiter_comment(_comment), do: []

  @spec trim_trailing_horizontal(String.t()) :: String.t()
  defp trim_trailing_horizontal(text), do: String.replace(text, ~r/[ \t]+$/, "")

  @spec line_start_offset([{non_neg_integer(), pos_integer()}], pos_integer()) ::
          non_neg_integer()
  defp line_start_offset(_newlines, 1), do: 0

  defp line_start_offset(newlines, line) do
    {pos, 1} = Enum.at(newlines, line - 2)
    pos + 1
  end

  @spec line_end_offset(String.t(), [{non_neg_integer(), pos_integer()}], pos_integer()) ::
          non_neg_integer()
  defp line_end_offset(existing, newlines, line) do
    case Enum.at(newlines, line - 1) do
      {pos, 1} when pos > 0 ->
        if :binary.at(existing, pos - 1) == ?\r, do: pos - 1, else: pos

      {pos, 1} ->
        pos

      nil ->
        byte_size(existing)
    end
  end

  @spec append_block(String.t(), String.t()) :: String.t()
  defp append_block("", block), do: block <> "\n"

  defp append_block(existing, block) do
    trimmed = String.trim_trailing(existing, "\n")
    trimmed <> "\n\n" <> block <> "\n"
  end

  @spec atomic_write(String.t(), binary()) :: :ok | {:error, term()}
  defp atomic_write(path, bytes) do
    dir = Path.dirname(path)
    tmp_path = "#{path}.#{System.unique_integer([:positive])}.tmp"

    with :ok <- File.mkdir_p(dir),
         :ok <- File.write(tmp_path, bytes),
         :ok <- File.rename(tmp_path, path) do
      :ok
    else
      {:error, reason} ->
        _ = File.rm(tmp_path)
        {:error, reason}
    end
  end

  @spec preview_entries(options_map(), managed_changes() | nil) :: [
          {step_id(), [Token.t()]}
        ]
  defp preview_entries(options, changes) do
    base_options =
      if changes, do: Map.get(changes, :options, options), else: options

    opt_entries =
      @ordered_managed_option_keys
      |> Enum.filter(&Map.has_key?(base_options, &1))
      |> Enum.map(fn key ->
        {option_step(key), directive_tokens(key, Map.fetch!(base_options, key))}
      end)

    ext_entries = extension_preview_entries(changes)

    gw_entries =
      case changes do
        %{new_gateway: %ModelGateway{} = gw} ->
          [{:ai, gateway_tokens(gw)}]

        _none ->
          []
      end

    opt_entries ++ ext_entries ++ gw_entries
  end

  @spec extension_preview_entries(managed_changes() | nil) :: [{step_id(), [Token.t()]}]
  defp extension_preview_entries(%{add_extensions: ext_ids} = changes) when is_list(ext_ids) do
    source_kind = Map.get(changes, :extension_source, :hex)
    Enum.flat_map(ext_ids, &extension_preview_entry(&1, source_kind))
  end

  defp extension_preview_entries(_changes), do: []

  @spec extension_preview_entry(
          OnboardingExtensions.extension_id(),
          OnboardingExtensions.source_kind()
        ) :: [{step_id(), [Token.t()]}]
  defp extension_preview_entry(ext_id, source_kind) do
    case OnboardingExtensions.default_opts(ext_id, source_kind) do
      {:ok, opts} -> [{:ai, extension_tokens(ext_id, opts)}]
      :error -> []
    end
  end

  @spec option_step(managed_option_key()) :: step_id()
  defp option_step(:editing_model), do: :keys
  defp option_step(:agent_model), do: :ai
  defp option_step(_appearance), do: :appearance

  @spec compute_twist_kinds([boolean()]) :: [ConfigPreviewLine.twist_kind()]
  defp compute_twist_kinds(flags) do
    count = length(flags)

    flags
    |> Enum.with_index()
    |> Enum.map(fn {active?, idx} ->
      if active?, do: active_twist_kind(flags, idx, count), else: :none
    end)
  end

  @spec active_twist_kind([boolean()], non_neg_integer(), non_neg_integer()) ::
          ConfigPreviewLine.twist_kind()
  defp active_twist_kind(flags, idx, count) do
    prev_active? = idx > 0 and Enum.at(flags, idx - 1)
    next_active? = idx + 1 < count and Enum.at(flags, idx + 1)

    cond do
      not prev_active? and not next_active? -> :single
      not prev_active? and next_active? -> :head
      prev_active? and next_active? -> :body
      true -> :last
    end
  end

  @spec directive_tokens(managed_option_key(), term()) :: [Token.t()]
  defp directive_tokens(key, value) do
    [
      %Token{text: "set", tone: :syntax_keyword},
      %Token{text: " :#{key}", tone: :syntax_constant},
      %Token{text: ", ", tone: :syntax_punctuation},
      %Token{text: format_value_str(value), tone: value_tone(value)}
    ]
  end

  @spec extension_tokens(OnboardingExtensions.extension_id(), keyword()) :: [Token.t()]
  defp extension_tokens(ext_id, opts) do
    opts_text = Enum.map_join(opts, ", ", fn {k, v} -> "#{k}: #{inspect(v)}" end)

    [
      %Token{text: "extension", tone: :syntax_keyword},
      %Token{text: " :#{ext_id}", tone: :syntax_constant},
      %Token{text: ", ", tone: :syntax_punctuation},
      %Token{text: opts_text, tone: :syntax_string}
    ]
  end

  @spec gateway_tokens(ModelGateway.t()) :: [Token.t()]
  defp gateway_tokens(%ModelGateway{} = gw) do
    [
      %Token{text: "model_gateway", tone: :syntax_keyword},
      %Token{text: " :#{gw.name}", tone: :syntax_constant},
      %Token{text: ", ", tone: :syntax_punctuation},
      %Token{text: "base_url: #{inspect(gw.base_url)}", tone: :syntax_string}
    ]
  end

  @spec value_tone(term()) :: Token.tone()
  defp value_tone(value) when is_binary(value), do: :syntax_string
  defp value_tone(value) when is_integer(value) or is_float(value), do: :syntax_number
  defp value_tone(_value), do: :syntax_constant

  @spec format_value_str(term()) :: String.t()
  defp format_value_str(value), do: Writer.format_value(value)
end
