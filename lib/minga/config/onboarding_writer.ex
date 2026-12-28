defmodule Minga.Config.OnboardingWriter do
  @moduledoc """
  Pure generator and atomic writer for the `Servus.` onboarding config block in `config.exs` (#6085).

  Resolves the default target path through `Minga.Config.Loader` (honoring `$XDG_CONFIG_HOME`, never hardcoding `~/.config`). When updating an existing `config.exs`, replaces only the lines between the `# BEGIN minga onboarding` and `# END minga onboarding` markers; if those markers are absent, appends the managed block cleanly so hand-written bindings, hooks, and expressions are left untouched. Never writes secrets into `config.exs`.
  """

  import Bitwise, only: [band: 2]

  alias Minga.Config.Loader
  alias Minga.Config.Options
  alias Minga.Config.Writer
  alias Minga.Core.FileIdentity
  alias Minga.Frontend.Protocol.Encoding
  alias Minga.Project.WriteTarget
  alias Minga.RenderModel.UI.Onboarding.ConfigPreviewLine
  alias Minga.Config.OnboardingExtensions
  alias Minga.RenderModel.UI.Onboarding.Token
  alias MingaAgent.Credentials
  alias MingaAgent.InferenceRouteRegistry
  alias MingaAgent.ModelGateway

  @managed_keys [:editing_model, :theme, :font_family, :font_size, :font_ligatures]
  @all_managed_option_keys [
    :agent_sandbox_enabled,
    :agent_tool_approval,
    :mcp_server,
    :agent_model | @managed_keys
  ]
  @ordered_managed_option_keys [
    :editing_model,
    :theme,
    :font_family,
    :font_size,
    :font_ligatures,
    :agent_model,
    :mcp_server,
    :agent_tool_approval,
    :agent_sandbox_enabled
  ]
  @begin_marker "# BEGIN minga onboarding (managed by :setup)"
  @begin_marker_regex ~r/^# BEGIN minga onboarding(?: \([^\n]*\))?$/
  @end_marker "# END minga onboarding"
  @end_marker_regex ~r/^# END minga onboarding(?:(?![A-Za-z0-9_]).*)?$/
  @max_save_error_bytes 4096
  @max_detail_bytes 512
  @max_display_path_bytes 240

  @type managed_key :: :editing_model | :theme | :font_family | :font_size | :font_ligatures
  @type managed_option_key ::
          managed_key()
          | :agent_model
          | :mcp_server
          | :agent_tool_approval
          | :agent_sandbox_enabled
  @type options_map :: %{optional(managed_option_key()) => term()}
  @type step_id :: :keys | :appearance | :ai | :integrations | :extras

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
          optional(:switch_extensions) => [OnboardingExtensions.extension_id()],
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
  @type snapshot_entry :: %{
          required(:target_path) => String.t(),
          required(:symlink?) => boolean(),
          required(:bytes) => binary(),
          required(:stat) => File.Stat.t(),
          required(:identity) => FileIdentity.t(),
          optional(:stamp) => WriteTarget.stamp(),
          optional(:content_hash) => binary()
        }
  @type snapshot ::
          {:existing, snapshot_entry()}
          | {:existing, binary()}
          | {:missing_target, String.t()}
          | :missing
  @type write_receipt :: %{
          requested_path: String.t(),
          target_path: String.t(),
          symlink?: boolean(),
          mode: non_neg_integer(),
          stamp: WriteTarget.stamp(),
          content_hash: binary(),
          staged_identity: FileIdentity.t() | nil
        }
  @type intended_revision :: %{
          requested_path: String.t(),
          target_path: String.t(),
          symlink?: boolean(),
          bytes: binary(),
          content_hash: binary(),
          staged_identity: FileIdentity.t() | nil
        }
  @type pair_config_comp ::
          :not_written
          | {:restored, String.t()}
          | {:not_restored, String.t(), snapshot(), term()}
          | {:ambiguous, String.t(), snapshot(), term()}
  @type pair_gui_comp ::
          :not_written
          | :unconfirmed_commit
          | {:committed_unverified, String.t()}
          | {:restored, String.t()}
          | {:restored_edits_lost, String.t(), term(), [Writer.option_name()]}
          | {:not_restored, String.t(), term()}
          | {:ambiguous, String.t(), term()}

  @doc "Returns the option keys managed by the onboarding wizard."
  @spec managed_keys() :: [managed_key()]
  def managed_keys, do: @managed_keys

  @doc "Returns the overlay keys that this onboarding attempt explicitly writes or clears in managed config."
  @spec overlay_keys_to_clear(options_map(), [managed_option_key()]) :: [managed_option_key()]
  def overlay_keys_to_clear(options, explicitly_managed \\ []) do
    from_options = options |> Map.keys() |> Enum.filter(&(&1 in @all_managed_option_keys))
    extra = Enum.filter(explicitly_managed, &(&1 in @all_managed_option_keys))
    Enum.uniq(from_options ++ extra)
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
    case Keyword.fetch(opts, :existing_names) do
      {:ok, names} ->
        build_gateway_with_existing_names(draft, names)

      :error ->
        name = draft |> Map.get(:name, "") |> String.trim()
        do_build_gateway(draft, name, validate_new_gateway_name(name, opts))
    end
  end

  @doc """
  Builds a `%ModelGateway{}` from a draft validated against pre-captured occupied gateway names.

  Performs no filesystem I/O.
  """
  @spec build_gateway_with_existing_names(gateway_draft(), MapSet.t(String.t())) ::
          {:ok, ModelGateway.t()} | {:error, String.t()}
  def build_gateway_with_existing_names(draft, %MapSet{} = existing_names)
      when is_map(draft) do
    name = draft |> Map.get(:name, "") |> String.trim()
    do_build_gateway(draft, name, validate_gateway_name_against(name, existing_names))
  end

  @spec do_build_gateway(gateway_draft(), String.t(), :ok | {:error, String.t()}) ::
          {:ok, ModelGateway.t()} | {:error, String.t()}
  defp do_build_gateway(draft, name, name_check) do
    base_url = draft |> Map.get(:base_url, "") |> String.trim()
    manual_models = Map.get(draft, :manual_models, [])

    with :ok <- name_check,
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
    Minga.UserPaths.collapse_home(path)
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
  Merges wizard-managed directives into an existing `config.exs` without disturbing hand-written code.

  If the existing content already contains both `# BEGIN minga onboarding` and `# END minga onboarding` markers, only the bounded section between them is replaced. Otherwise, the managed block is appended after the existing content.
  """
  @spec merge_existing(String.t(), options_map()) :: String.t()
  def merge_existing(existing, options) when is_binary(existing) and is_map(options) do
    case merge_existing_source(existing, %{options: options}) do
      {:ok, updated} -> updated
      {:error, _reason} -> append_block(existing, managed_block(options))
    end
  end

  @doc "Captures `path` target identity, permissions, and exact bytes so a failed follow-up write can roll back."
  @spec snapshot(String.t()) :: {:ok, snapshot()} | {:error, term()}
  def snapshot(path) when is_binary(path) do
    with {:ok, _target_info, snap} <- snapshot_with_target(path) do
      {:ok, snap}
    end
  end

  @doc "Captures both the inspected target metadata and the rollback snapshot for `path`."
  @spec snapshot_with_target(String.t()) ::
          {:ok, Writer.target_info(), snapshot()} | {:error, term()}
  def snapshot_with_target(path) when is_binary(path) do
    with {:ok, target_info} <- Writer.inspect_target(path),
         :ok <- Writer.ensure_writable_parent(target_info),
         {:ok, snap} <- read_snapshot(target_info) do
      {:ok, target_info, snap}
    end
  end

  @spec read_snapshot(Writer.target_info()) :: {:ok, snapshot()} | {:error, term()}
  defp read_snapshot(%{exists?: false, symlink?: false}), do: {:ok, :missing}

  defp read_snapshot(%{exists?: false, symlink?: true, target_path: target_path}),
    do: {:ok, {:missing_target, target_path}}

  defp read_snapshot(%{
         exists?: true,
         target_path: target_path,
         symlink?: symlink?,
         stat: stat
       }) do
    stamp = WriteTarget.regular_stamp(stat)

    with {:ok, bytes} <- File.read(target_path),
         {:ok, ^stamp} <- WriteTarget.file_stamp(target_path) do
      {:ok,
       {:existing,
        %{
          target_path: target_path,
          symlink?: symlink?,
          bytes: bytes,
          stat: stat,
          identity: FileIdentity.from_stat(stat),
          stamp: stamp,
          content_hash: :crypto.hash(:sha256, bytes)
        }}}
    else
      {:ok, _changed_stamp} -> {:error, :write_target_changed}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Restores `path` to a previously captured snapshot after re-verifying target identity, revision, and permissions."
  @spec restore(String.t(), snapshot(), keyword()) :: :ok | {:error, term()}
  def restore(path, snapshot, opts \\ [])

  def restore(path, :missing, opts) when is_binary(path) and is_list(opts) do
    receipt = Keyword.get(opts, :expected_receipt)

    # shortcut: pure Elixir cannot unlink by inode/fd, upgrade if minga-atomic-save grows conditional remove
    with {:ok, target_info} <- Writer.inspect_target(path),
         :ok <- verify_restore_missing(target_info, receipt) do
      handle_created_config_rollback(target_info)
    end
  end

  def restore(path, {:missing_target, expected_target_path}, opts)
      when is_binary(path) and is_binary(expected_target_path) and is_list(opts) do
    receipt = Keyword.get(opts, :expected_receipt)

    # shortcut: pure Elixir cannot unlink by inode/fd, upgrade if minga-atomic-save grows conditional remove
    with {:ok, target_info} <- Writer.inspect_target(path),
         :ok <- verify_restore_missing_target(target_info, expected_target_path, receipt) do
      handle_created_config_rollback(target_info)
    end
  end

  def restore(
        path,
        {:existing,
         %{
           target_path: expected_target_path,
           symlink?: expected_symlink?,
           bytes: bytes,
           stat: original_stat
         }},
        opts
      )
      when is_binary(path) and is_binary(expected_target_path) and is_binary(bytes) and
             is_list(opts) do
    receipt = Keyword.get(opts, :expected_receipt)
    restore_opts = Keyword.take(opts, [:commit_observer, :before_commit, :restore_fn])

    with {:ok, current} <- Writer.inspect_target(path),
         :ok <-
           verify_restore_existing(
             current,
             expected_target_path,
             expected_symlink?,
             receipt
           ) do
      restore_preserving_with_receipt(current, bytes, original_stat, receipt, restore_opts)
    end
  end

  def restore(path, {:existing, bytes}, _opts) when is_binary(path) and is_binary(bytes) do
    atomic_write(path, bytes)
  end

  @doc "Derives the direct-target `{target_path, target_snapshot, target_receipt}` tuple for rolling back the original target even if the requested symlink was retargeted."
  @spec original_target_rollback_spec(snapshot(), write_receipt() | nil) ::
          {String.t(), snapshot(), write_receipt() | nil}
  def original_target_rollback_spec(
        {:existing, %{target_path: target_path} = entry},
        %{target_path: target_path} = receipt
      ) do
    {target_path, {:existing, %{entry | symlink?: false}},
     %{receipt | requested_path: target_path, symlink?: false}}
  end

  def original_target_rollback_spec(
        {:missing_target, target_path},
        %{target_path: target_path} = receipt
      ) do
    {target_path, :missing, %{receipt | requested_path: target_path, symlink?: false}}
  end

  def original_target_rollback_spec(snapshot, %{target_path: target_path} = receipt) do
    {target_path, snapshot, %{receipt | requested_path: target_path, symlink?: false}}
  end

  @doc "Verifies whether `config_path` matches the original `snapshot` (including target, symlink, bytes, and mode) after an unconfirmed rollback."
  @spec verify_restored_config(
          String.t(),
          snapshot(),
          write_receipt() | nil,
          :committed | Writer.unconfirmed_outcome()
        ) :: :restored | :not_restored | :ambiguous
  def verify_restored_config(
        config_path,
        {:existing,
         %{
           target_path: expected_target,
           symlink?: expected_symlink?,
           bytes: original_bytes,
           stat: %File.Stat{mode: original_mode}
         }},
        receipt,
        outcome_kind
      )
      when is_binary(config_path) and is_binary(original_bytes) and
             outcome_kind in [:committed, :noproc, :helper_terminated, :worker_lost] do
    case Writer.inspect_target(config_path) do
      {:ok,
       %{
         exists?: true,
         target_path: ^expected_target,
         symlink?: ^expected_symlink?,
         stat: %File.Stat{mode: current_mode} = stat
       }} ->
        if band(current_mode, 0o7777) == band(original_mode, 0o7777) do
          classify_restored_file(expected_target, stat, original_bytes, receipt, outcome_kind)
        else
          :ambiguous
        end

      _mismatch_or_error ->
        :ambiguous
    end
  end

  def verify_restored_config(
        config_path,
        :missing,
        receipt,
        outcome_kind
      )
      when is_binary(config_path) and
             outcome_kind in [:committed, :noproc, :helper_terminated, :worker_lost] do
    case Writer.inspect_target(config_path) do
      {:ok, %{exists?: false, symlink?: false}} ->
        :restored

      {:ok, %{exists?: true, symlink?: false} = current} ->
        classify_present_when_expected_missing(current, receipt, outcome_kind)

      _mismatch_or_error ->
        :ambiguous
    end
  end

  def verify_restored_config(
        config_path,
        {:missing_target, expected_target},
        receipt,
        outcome_kind
      )
      when is_binary(config_path) and is_binary(expected_target) and
             outcome_kind in [:committed, :noproc, :helper_terminated, :worker_lost] do
    case Writer.inspect_target(config_path) do
      {:ok, %{exists?: false, symlink?: true, target_path: ^expected_target}} ->
        :restored

      {:ok, %{exists?: true, symlink?: true, target_path: ^expected_target} = current} ->
        classify_present_when_expected_missing(current, receipt, outcome_kind)

      _mismatch_or_error ->
        :ambiguous
    end
  end

  def verify_restored_config(_config_path, _snapshot, _receipt, _outcome_kind), do: :ambiguous

  @spec classify_present_when_expected_missing(
          Writer.target_info(),
          write_receipt() | nil,
          :committed | Writer.unconfirmed_outcome()
        ) :: :not_restored | :ambiguous
  defp classify_present_when_expected_missing(
         %{stat: %File.Stat{mode: current_mode} = stat} = current,
         receipt,
         outcome_kind
       )
       when outcome_kind in [:noproc, :helper_terminated] and band(current_mode, 0o7777) == 0o600 do
    expected_target = current.target_path
    expected_symlink? = current.symlink?

    with %{target_path: ^expected_target, symlink?: ^expected_symlink?} <- receipt,
         current_stamp = WriteTarget.regular_stamp(stat),
         {:ok, current_bytes} <- File.read(expected_target),
         {:ok, ^current_stamp} <- WriteTarget.file_stamp(expected_target) do
      if matches_receipt_revision?(current_stamp, current_bytes, 0o600, receipt),
        do: :not_restored,
        else: :ambiguous
    else
      _changed_or_error -> :ambiguous
    end
  end

  defp classify_present_when_expected_missing(_current, _receipt, _outcome_kind), do: :ambiguous

  @spec classify_restored_file(
          String.t(),
          File.Stat.t(),
          binary(),
          write_receipt() | nil,
          :committed | Writer.unconfirmed_outcome()
        ) :: :restored | :not_restored | :ambiguous
  defp classify_restored_file(target_path, stat, original_bytes, receipt, outcome_kind) do
    current_stamp = WriteTarget.regular_stamp(stat)
    current_mode = band(stat.mode, 0o7777)

    with {:ok, current_bytes} <- File.read(target_path),
         {:ok, ^current_stamp} <- WriteTarget.file_stamp(target_path) do
      decide_restored_file(
        current_stamp,
        current_bytes,
        current_mode,
        original_bytes,
        receipt,
        outcome_kind
      )
    else
      _changed_or_error -> :ambiguous
    end
  end

  @spec decide_restored_file(
          WriteTarget.stamp(),
          binary(),
          non_neg_integer(),
          binary(),
          write_receipt() | nil,
          :committed | Writer.unconfirmed_outcome()
        ) :: :restored | :not_restored | :ambiguous
  defp decide_restored_file(
         current_stamp,
         current_bytes,
         current_mode,
         original_bytes,
         receipt,
         outcome_kind
       ) do
    stamp_advanced? =
      case receipt do
        %{stamp: receipt_stamp} when is_tuple(receipt_stamp) -> current_stamp != receipt_stamp
        _other -> true
      end

    cond do
      current_bytes == original_bytes and
          (stamp_advanced? or outcome_kind in [:committed, :noproc, :helper_terminated]) ->
        :restored

      matches_receipt_revision?(current_stamp, current_bytes, current_mode, receipt) and
          outcome_kind in [:noproc, :helper_terminated] ->
        :not_restored

      true ->
        :ambiguous
    end
  end

  @spec matches_receipt_revision?(
          WriteTarget.stamp(),
          binary(),
          non_neg_integer(),
          write_receipt() | nil
        ) ::
          boolean()
  defp matches_receipt_revision?(
         current_stamp,
         current_bytes,
         current_mode,
         %{mode: receipt_mode, stamp: receipt_stamp, content_hash: receipt_hash}
       )
       when is_integer(receipt_mode) and is_tuple(receipt_stamp) and is_binary(receipt_hash) do
    current_mode == receipt_mode and
      current_stamp == receipt_stamp and
      :crypto.hash(:sha256, current_bytes) == receipt_hash
  end

  defp matches_receipt_revision?(_current_stamp, _current_bytes, _current_mode, _receipt),
    do: false

  @spec restore_preserving_with_receipt(
          Writer.target_info(),
          binary(),
          File.Stat.t(),
          write_receipt() | nil,
          keyword()
        ) :: :ok | {:error, term()}
  defp restore_preserving_with_receipt(current, bytes, original_stat, nil, restore_opts) do
    {restore_fn, write_opts} = pop_restore_fn(restore_opts)
    restore_fn.(current, bytes, original_stat, write_opts)
  end

  defp restore_preserving_with_receipt(
         current,
         bytes,
         original_stat,
         %{mode: mode, stamp: stamp, content_hash: content_hash},
         restore_opts
       ) do
    {restore_fn, passthrough_opts} = pop_restore_fn(restore_opts)

    write_opts =
      Keyword.merge(passthrough_opts,
        expected_mode: mode,
        expected_stamp: stamp,
        expected_content_hash: content_hash
      )

    case restore_fn.(current, bytes, original_stat, write_opts) do
      {:error, :write_target_changed} -> {:error, :rollback_conflict}
      other -> other
    end
  end

  @spec pop_restore_fn(keyword()) ::
          {(Writer.target_info(), binary(), File.Stat.t() | nil, keyword() ->
              :ok | {:error, term()}), keyword()}
  defp pop_restore_fn(opts) do
    {restore_fn, write_opts} = Keyword.pop(opts, :restore_fn, &Writer.write_target_preserving/4)
    {restore_fn, Keyword.take(write_opts, [:commit_observer, :before_commit])}
  end

  @spec verify_restore_missing(Writer.target_info(), write_receipt() | nil) ::
          :ok | {:error, term()}
  defp verify_restore_missing(%{symlink?: false, exists?: false}, nil), do: :ok

  defp verify_restore_missing(%{symlink?: false, exists?: true}, nil), do: :ok

  defp verify_restore_missing(%{symlink?: false, exists?: true} = current, receipt) do
    if current.target_path == receipt.target_path and not receipt.symlink? do
      verify_receipt_revision(current.target_path, receipt)
    else
      {:error, :rollback_conflict}
    end
  end

  defp verify_restore_missing(_current, %{}), do: {:error, :rollback_conflict}
  defp verify_restore_missing(_current, nil), do: {:error, :write_target_changed}

  @spec verify_restore_missing_target(Writer.target_info(), String.t(), write_receipt() | nil) ::
          :ok | {:error, term()}
  defp verify_restore_missing_target(
         %{symlink?: true, target_path: target_path, exists?: false},
         target_path,
         nil
       ),
       do: :ok

  defp verify_restore_missing_target(
         %{symlink?: true, target_path: target_path, exists?: true},
         target_path,
         nil
       ),
       do: :ok

  defp verify_restore_missing_target(
         %{symlink?: true, target_path: target_path, exists?: true},
         target_path,
         %{target_path: target_path, symlink?: true} = receipt
       ) do
    verify_receipt_revision(target_path, receipt)
  end

  defp verify_restore_missing_target(_current, _target_path, %{}),
    do: {:error, :rollback_conflict}

  defp verify_restore_missing_target(_current, _target_path, nil),
    do: {:error, :write_target_changed}

  @spec verify_restore_existing(
          Writer.target_info(),
          String.t(),
          boolean(),
          write_receipt() | nil
        ) ::
          :ok | {:error, term()}
  defp verify_restore_existing(
         %{exists?: true, target_path: target_path, symlink?: symlink?},
         target_path,
         symlink?,
         nil
       ),
       do: :ok

  defp verify_restore_existing(
         %{exists?: true, target_path: target_path, symlink?: symlink?},
         target_path,
         symlink?,
         %{target_path: target_path, symlink?: symlink?} = receipt
       ) do
    verify_receipt_revision(target_path, receipt)
  end

  defp verify_restore_existing(_current, _target_path, _symlink?, %{}),
    do: {:error, :rollback_conflict}

  defp verify_restore_existing(_current, _target_path, _symlink?, nil),
    do: {:error, :write_target_changed}

  @doc "Verifies that `config_path` still matches a previously committed `write_receipt`."
  @spec verify_written_receipt(String.t(), write_receipt() | nil) ::
          :ok | {:error, term()}
  def verify_written_receipt(_config_path, nil), do: :ok

  def verify_written_receipt(
        config_path,
        %{
          target_path: expected_target,
          symlink?: expected_symlink?,
          mode: expected_mode,
          stamp: expected_stamp,
          content_hash: expected_hash
        } = receipt
      )
      when is_binary(config_path) do
    expected_identity = Map.get(receipt, :staged_identity)

    with {:ok,
          %{
            exists?: true,
            target_path: ^expected_target,
            symlink?: ^expected_symlink?,
            stat: %File.Stat{mode: current_mode} = stat
          }} <- Writer.inspect_target(config_path),
         {:ok, ^expected_stamp} <- WriteTarget.file_stamp(expected_target),
         {:ok, bytes} <- File.read(expected_target) do
      identity_ok? =
        is_nil(expected_identity) or FileIdentity.from_stat(stat) == expected_identity

      if identity_ok? and
           band(current_mode, 0o7777) == expected_mode and
           :crypto.hash(:sha256, bytes) == expected_hash do
        :ok
      else
        {:error, :write_target_changed}
      end
    else
      {:ok, _mismatched} -> {:error, :write_target_changed}
      {:error, reason} -> {:error, reason}
    end
  end

  @spec verify_receipt_revision(String.t(), write_receipt()) ::
          :ok | {:error, :rollback_conflict}
  defp verify_receipt_revision(
         target_path,
         %{mode: expected_mode, stamp: expected_stamp, content_hash: expected_hash} = receipt
       ) do
    expected_identity = Map.get(receipt, :staged_identity)

    with {:ok, %File.Stat{type: :regular, mode: current_mode} = stat} <-
           File.lstat(target_path, time: :posix),
         {:ok, ^expected_stamp} <- WriteTarget.file_stamp(target_path),
         {:ok, bytes} <- File.read(target_path) do
      identity_ok? =
        is_nil(expected_identity) or FileIdentity.from_stat(stat) == expected_identity

      if identity_ok? and
           band(current_mode, 0o7777) == expected_mode and
           :crypto.hash(:sha256, bytes) == expected_hash do
        :ok
      else
        {:error, :rollback_conflict}
      end
    else
      _changed -> {:error, :rollback_conflict}
    end
  end

  @spec handle_created_config_rollback(Writer.target_info()) ::
          :ok | {:error, {:incomplete_rollback, String.t()}}
  defp handle_created_config_rollback(%{exists?: false}), do: :ok

  defp handle_created_config_rollback(%{exists?: true, target_path: target_path}) do
    {:error, {:incomplete_rollback, target_path}}
  end

  @doc """
  Writes onboarding configuration atomically to `config.exs`.

  Options:
  - `:path` — explicit target path (defaults to `config_path/0`, honoring `$XDG_CONFIG_HOME`)
  - `:mode` — `:managed` (default) writes/merges managed `set` directives; `:minimal` writes a clean minimal default `use Minga.Config` only when creating a new file
  - `:expected_snapshot` — optional snapshot from `snapshot/1` to verify the resolved target and identity did not change before writing
  """
  @spec write(options_map(), keyword()) :: :ok | {:error, term()}
  def write(options \\ %{}, opts \\ []) when is_map(options) and is_list(opts) do
    with {:ok, _receipt} <- write_with_receipt(options, opts) do
      :ok
    end
  end

  @doc "Writes onboarding configuration and returns a revision receipt for rollback verification."
  @spec write_with_receipt(options_map(), keyword()) ::
          {:ok, write_receipt() | nil} | {:error, term()}
  def write_with_receipt(options \\ %{}, opts \\ []) when is_map(options) and is_list(opts) do
    case write_with_outcome(options, opts) do
      {:ok, receipt} -> {:ok, receipt}
      {:error, {:post_commit_stamp_error, reason, _intended}} -> {:error, reason}
      {:error, {:write_outcome_unconfirmed, _intended}} -> {:error, :write_outcome_unconfirmed}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc "Writes onboarding configuration while retaining the intended revision when confirmation or post-write stamp fails."
  @spec write_with_outcome(options_map(), keyword()) ::
          {:ok, write_receipt() | nil}
          | {:error, {:post_commit_stamp_error, term(), intended_revision()}}
          | {:error, {:write_outcome_unconfirmed, intended_revision()}}
          | {:error, term()}
  def write_with_outcome(options \\ %{}, opts \\ []) when is_map(options) and is_list(opts) do
    path = Keyword.get_lazy(opts, :path, &config_path/0)
    mode = Keyword.get(opts, :mode, :managed)
    expected_snapshot = Keyword.get(opts, :expected_snapshot)

    with {:ok, target_info} <- Writer.inspect_target(path),
         :ok <- verify_expected_snapshot(target_info, expected_snapshot) do
      write_to_target(target_info, mode, options, expected_snapshot, opts)
    end
  end

  @doc "Reconciles `config_path` on disk against `snapshot` and `intended` after an unconfirmed or stampless config commit."
  @spec verify_written_config(
          String.t(),
          snapshot(),
          intended_revision(),
          :committed | Writer.unconfirmed_outcome()
        ) :: {:committed, write_receipt()} | :not_committed | :ambiguous
  def verify_written_config(
        config_path,
        snapshot,
        %{target_path: expected_target, symlink?: expected_symlink?, bytes: intended_bytes} =
          intended,
        outcome_kind
      )
      when is_binary(config_path) and is_binary(intended_bytes) and
             outcome_kind in [:committed, :noproc, :helper_terminated, :worker_lost] do
    case Writer.inspect_target(config_path) do
      {:ok, %{target_path: ^expected_target, symlink?: ^expected_symlink?} = current} ->
        classify_config_target(current, snapshot, intended, intended_bytes, outcome_kind)

      {:ok, _mismatched_target} ->
        :ambiguous

      {:error, _reason} ->
        :ambiguous
    end
  end

  @doc "Reconciles `intended.target_path` directly against `snapshot` using `intended.staged_identity` when the active link moved."
  @spec verify_committed_config_target(snapshot(), intended_revision()) ::
          {:ok, write_receipt()} | :error
  def verify_committed_config_target(
        snapshot,
        %{target_path: target_path, staged_identity: {_, _, _, _}} = intended
      )
      when is_binary(target_path) do
    direct_snapshot = original_target_snapshot(snapshot, target_path)
    direct_intended = %{intended | requested_path: target_path, symlink?: false}

    case verify_written_config(target_path, direct_snapshot, direct_intended, :committed) do
      {:committed, receipt} -> {:ok, receipt}
      _other -> :error
    end
  end

  def verify_committed_config_target(_snapshot, _intended), do: :error

  @spec original_target_snapshot(snapshot(), String.t()) :: snapshot()
  defp original_target_snapshot({:existing, %{target_path: target_path} = entry}, target_path) do
    {:existing, %{entry | symlink?: false}}
  end

  defp original_target_snapshot({:missing_target, target_path}, target_path), do: :missing
  defp original_target_snapshot(snapshot, _target_path), do: snapshot

  @spec classify_config_target(
          Writer.target_info(),
          snapshot(),
          intended_revision(),
          binary(),
          :committed | Writer.unconfirmed_outcome()
        ) :: {:committed, write_receipt()} | :not_committed | :ambiguous
  defp classify_config_target(
         %{exists?: false} = current,
         snapshot,
         _intended,
         _intended_bytes,
         outcome_kind
       )
       when outcome_kind in [:noproc, :helper_terminated] do
    if missing_snapshot_matches?(current, snapshot), do: :not_committed, else: :ambiguous
  end

  defp classify_config_target(
         %{exists?: false},
         _snapshot,
         _intended,
         _intended_bytes,
         _outcome_kind
       ),
       do: :ambiguous

  defp classify_config_target(
         %{exists?: true, target_path: target_path, stat: %File.Stat{mode: current_mode} = stat} =
           current,
         snapshot,
         intended,
         intended_bytes,
         outcome_kind
       ) do
    if config_mode_matches?(current_mode, snapshot) do
      current_stamp = WriteTarget.regular_stamp(stat)

      with {:ok, current_bytes} <- File.read(target_path),
           {:ok, ^current_stamp} <- WriteTarget.file_stamp(target_path) do
        decide_existing_config_target(
          current,
          current_stamp,
          current_bytes,
          snapshot,
          intended,
          intended_bytes,
          outcome_kind
        )
      else
        _changed_or_error -> :ambiguous
      end
    else
      :ambiguous
    end
  end

  @spec config_mode_matches?(non_neg_integer(), snapshot()) :: boolean()
  defp config_mode_matches?(current_mode, snapshot) do
    case expected_config_mode(snapshot) do
      nil -> true
      expected_mode -> band(current_mode, 0o7777) == expected_mode
    end
  end

  @spec expected_config_mode(snapshot()) :: non_neg_integer() | nil
  defp expected_config_mode({:existing, %{stat: %File.Stat{mode: mode}}}),
    do: band(mode, 0o7777)

  defp expected_config_mode(:missing), do: 0o600
  defp expected_config_mode({:missing_target, _target_path}), do: 0o600
  defp expected_config_mode(_legacy), do: nil

  @spec missing_snapshot_matches?(Writer.target_info(), snapshot()) :: boolean()
  defp missing_snapshot_matches?(%{symlink?: false}, :missing), do: true

  defp missing_snapshot_matches?(
         %{symlink?: true, target_path: target_path},
         {:missing_target, target_path}
       ),
       do: true

  defp missing_snapshot_matches?(_current, _snapshot), do: false

  @spec decide_existing_config_target(
          Writer.target_info(),
          WriteTarget.stamp(),
          binary(),
          snapshot(),
          intended_revision(),
          binary(),
          :committed | Writer.unconfirmed_outcome()
        ) :: {:committed, write_receipt()} | :not_committed | :ambiguous
  defp decide_existing_config_target(
         current,
         current_stamp,
         current_bytes,
         snapshot,
         intended,
         intended_bytes,
         outcome_kind
       ) do
    {staged_ok?, receipt_identity} =
      config_staged_identity_matches?(
        current.stat,
        Map.get(intended, :staged_identity),
        outcome_kind
      )

    cond do
      staged_ok? and
          committed_intended_config?(current_stamp, current_bytes, snapshot, intended_bytes) ->
        {:committed,
         %{
           requested_path: intended.requested_path,
           target_path: current.target_path,
           symlink?: current.symlink?,
           mode: band(current.stat.mode, 0o7777),
           stamp: current_stamp,
           content_hash: intended.content_hash,
           staged_identity: receipt_identity
         }}

      snapshot_unchanged?(current_stamp, current_bytes, snapshot) and
          outcome_kind in [:noproc, :helper_terminated] ->
        :not_committed

      true ->
        :ambiguous
    end
  end

  @spec config_staged_identity_matches?(
          File.Stat.t(),
          FileIdentity.t() | nil,
          :committed | Writer.unconfirmed_outcome()
        ) :: {boolean(), FileIdentity.t() | nil}
  defp config_staged_identity_matches?(stat, {_, _, _, _} = expected_identity, _outcome_kind) do
    {FileIdentity.from_stat(stat) == expected_identity, expected_identity}
  end

  defp config_staged_identity_matches?(_stat, nil, :committed), do: {true, nil}
  defp config_staged_identity_matches?(_stat, nil, _outcome_kind), do: {false, nil}

  @spec committed_intended_config?(WriteTarget.stamp(), binary(), snapshot(), binary()) ::
          boolean()
  defp committed_intended_config?(current_stamp, current_bytes, snapshot, intended_bytes) do
    stamp_advanced? =
      case snapshot do
        {:existing, %{stamp: pre_stamp}} -> current_stamp != pre_stamp
        _missing -> true
      end

    stamp_advanced? and current_bytes == intended_bytes
  end

  @spec snapshot_unchanged?(WriteTarget.stamp(), binary(), snapshot()) :: boolean()
  defp snapshot_unchanged?(
         current_stamp,
         current_bytes,
         {:existing, %{stamp: pre_stamp, content_hash: pre_hash}}
       ) do
    current_stamp == pre_stamp and :crypto.hash(:sha256, current_bytes) == pre_hash
  end

  defp snapshot_unchanged?(_current_stamp, _current_bytes, _snapshot), do: false

  @spec verify_expected_snapshot(Writer.target_info(), snapshot() | nil) ::
          :ok | {:error, :write_target_changed}
  defp verify_expected_snapshot(_target_info, nil), do: :ok

  defp verify_expected_snapshot(%{exists?: false, symlink?: false}, :missing), do: :ok

  defp verify_expected_snapshot(
         %{exists?: false, symlink?: true, target_path: target_path},
         {:missing_target, target_path}
       ),
       do: :ok

  defp verify_expected_snapshot(
         %{
           exists?: true,
           target_path: target_path,
           symlink?: symlink?,
           stat: %File.Stat{} = stat
         },
         {:existing, %{target_path: target_path, symlink?: symlink?, identity: identity} = entry}
       ) do
    if FileIdentity.from_stat(stat) == identity and
         snapshot_revision_matches?(target_path, stat, entry),
       do: :ok,
       else: {:error, :write_target_changed}
  end

  defp verify_expected_snapshot(_target_info, _expected_snapshot),
    do: {:error, :write_target_changed}

  @spec snapshot_revision_matches?(String.t(), File.Stat.t(), snapshot_entry()) :: boolean()
  defp snapshot_revision_matches?(
         target_path,
         stat,
         %{stat: %File.Stat{mode: expected_mode}, stamp: stamp, content_hash: hash}
       ) do
    band(stat.mode, 0o7777) == band(expected_mode, 0o7777) and
      WriteTarget.regular_stamp(stat) == stamp and
      case File.read(target_path) do
        {:ok, bytes} -> :crypto.hash(:sha256, bytes) == hash
        {:error, _reason} -> false
      end
  end

  defp snapshot_revision_matches?(_target_path, stat, %{stat: %File.Stat{mode: expected_mode}}) do
    band(stat.mode, 0o7777) == band(expected_mode, 0o7777)
  end

  defp snapshot_revision_matches?(_target_path, _stat, _entry), do: true

  @spec write_to_target(
          Writer.target_info(),
          :managed | :minimal,
          options_map(),
          snapshot() | nil,
          keyword()
        ) ::
          {:ok, write_receipt() | nil} | {:error, term()}
  defp write_to_target(%{exists?: true}, :minimal, _options, _expected_snapshot, _opts),
    do: {:ok, nil}

  defp write_to_target(
         %{exists?: false} = target_info,
         :minimal,
         _options,
         _expected_snapshot,
         opts
       ) do
    commit_and_build_receipt(
      target_info,
      generate_minimal_default(),
      Keyword.take(opts, [:before_commit, :commit_observer]),
      Keyword.take(opts, [:write_fn, :stamp_fn])
    )
  end

  defp write_to_target(
         %{exists?: false} = target_info,
         :managed,
         options,
         _expected_snapshot,
         opts
       ) do
    body =
      case Keyword.get(opts, :changes) do
        nil -> {:ok, generate_fresh(options)}
        changes -> plan_source(:missing, changes)
      end

    with {:ok, content} <- body do
      commit_and_build_receipt(
        target_info,
        content,
        Keyword.take(opts, [:before_commit, :commit_observer]),
        Keyword.take(opts, [:write_fn, :stamp_fn])
      )
    end
  end

  defp write_to_target(
         %{exists?: true} = target_info,
         :managed,
         options,
         {:existing,
          %{bytes: existing, stat: %File.Stat{mode: mode}, stamp: stamp, content_hash: hash}},
         opts
       ) do
    write_opts =
      Keyword.merge(
        Keyword.take(opts, [:before_commit, :commit_observer]),
        expected_mode: band(mode, 0o7777),
        expected_stamp: stamp,
        expected_content_hash: hash
      )

    with {:ok, merged} <- plan_existing_write(existing, options, opts) do
      commit_and_build_receipt(
        target_info,
        merged,
        write_opts,
        Keyword.take(opts, [:write_fn, :stamp_fn])
      )
    end
  end

  defp write_to_target(
         %{exists?: true, target_path: target_path, stat: %File.Stat{mode: mode} = stat} =
           target_info,
         :managed,
         options,
         _expected_snapshot,
         opts
       ) do
    stamp = WriteTarget.regular_stamp(stat)

    with {:ok, existing} <- File.read(target_path),
         {:ok, merged} <- plan_existing_write(existing, options, opts) do
      write_opts =
        Keyword.merge(
          Keyword.take(opts, [:before_commit, :commit_observer]),
          expected_mode: band(mode, 0o7777),
          expected_stamp: stamp,
          expected_content_hash: :crypto.hash(:sha256, existing)
        )

      commit_and_build_receipt(
        target_info,
        merged,
        write_opts,
        Keyword.take(opts, [:write_fn, :stamp_fn])
      )
    end
  end

  @spec commit_and_build_receipt(Writer.target_info(), binary(), keyword(), keyword()) ::
          {:ok, write_receipt()}
          | {:error, {:post_commit_stamp_error, term(), intended_revision()}}
          | {:error, {:write_outcome_unconfirmed, intended_revision()}}
          | {:error, term()}
  defp commit_and_build_receipt(
         %{requested_path: requested_path, target_path: target_path, symlink?: symlink?} =
           target_info,
         bytes,
         write_opts,
         hooks
       ) do
    staged_ref = make_ref()
    intended_hash = :crypto.hash(:sha256, bytes)

    intended = %{
      requested_path: requested_path,
      target_path: target_path,
      symlink?: symlink?,
      bytes: bytes,
      content_hash: intended_hash,
      staged_identity: nil
    }

    write_fn = Keyword.get(hooks, :write_fn, &Writer.write_target_preserving/4)
    stamp_fn = Keyword.get(hooks, :stamp_fn, &WriteTarget.file_stamp/1)

    receipt_mode =
      case target_info do
        %{exists?: true, stat: %File.Stat{mode: mode}} -> band(mode, 0o7777)
        %{exists?: false} -> 0o600
      end

    result =
      write_fn.(
        target_info,
        bytes,
        nil,
        Keyword.put(write_opts, :staged_identity_ref, staged_ref)
      )

    staged_identity = take_writer_staged_identity(staged_ref)
    intended = %{intended | staged_identity: staged_identity}

    case result do
      :ok ->
        build_committed_config_receipt(
          target_path,
          stamp_fn,
          receipt_mode,
          intended
        )

      {:error, :write_outcome_unconfirmed} ->
        {:error, {:write_outcome_unconfirmed, intended}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @spec build_committed_config_receipt(
          String.t(),
          (String.t() -> {:ok, WriteTarget.stamp()} | {:error, term()}),
          non_neg_integer(),
          intended_revision()
        ) ::
          {:ok, write_receipt()}
          | {:error, {:post_commit_stamp_error, term(), intended_revision()}}
  defp build_committed_config_receipt(target_path, stamp_fn, receipt_mode, intended) do
    case stamp_fn.(target_path) do
      {:ok, stamp} ->
        verify_post_commit_config_target(target_path, stamp, receipt_mode, intended)

      {:error, reason} ->
        {:error, {:post_commit_stamp_error, reason, intended}}
    end
  end

  @spec verify_post_commit_config_target(
          String.t(),
          WriteTarget.stamp(),
          non_neg_integer(),
          intended_revision()
        ) ::
          {:ok, write_receipt()}
          | {:error, {:post_commit_stamp_error, term(), intended_revision()}}
  defp verify_post_commit_config_target(
         target_path,
         stamp,
         receipt_mode,
         %{staged_identity: {_, _, _, _} = staged_identity, content_hash: expected_hash} =
           intended
       ) do
    with {:ok, %File.Stat{type: :regular, mode: mode} = stat} <-
           File.lstat(target_path, time: :posix),
         {:ok, bytes} <- File.read(target_path) do
      if FileIdentity.from_stat(stat) == staged_identity and
           band(mode, 0o7777) == receipt_mode and
           WriteTarget.regular_stamp(stat) == stamp and
           :crypto.hash(:sha256, bytes) == expected_hash do
        {:ok,
         %{
           requested_path: intended.requested_path,
           target_path: target_path,
           symlink?: intended.symlink?,
           mode: receipt_mode,
           stamp: stamp,
           content_hash: expected_hash,
           staged_identity: staged_identity
         }}
      else
        {:error, {:post_commit_stamp_error, :write_target_changed, intended}}
      end
    else
      _mismatch ->
        {:error, {:post_commit_stamp_error, :write_target_changed, intended}}
    end
  end

  defp verify_post_commit_config_target(target_path, stamp, receipt_mode, intended) do
    {:ok,
     %{
       requested_path: intended.requested_path,
       target_path: target_path,
       symlink?: intended.symlink?,
       mode: receipt_mode,
       stamp: stamp,
       content_hash: intended.content_hash,
       staged_identity: nil
     }}
  end

  @spec take_writer_staged_identity(reference()) :: FileIdentity.t() | nil
  defp take_writer_staged_identity(staged_ref) do
    receive do
      {:writer_staged_identity, ^staged_ref, {_, _, _, _} = identity} -> identity
    after
      0 -> nil
    end
  end

  @spec preview_lines(options_map(), step_id(), keyword()) :: [ConfigPreviewLine.t()]
  def preview_lines(options, active_step, opts \\ []) when is_map(options) do
    changes = Keyword.get(opts, :changes)
    twist? = Keyword.get(opts, :twist?, active_step in [:ai, :integrations, :extras])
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

  @doc "Validates a managed option value using `Minga.Config.Options.validate_option/2`."
  @spec valid_option?(managed_option_key(), term()) :: boolean()
  def valid_option?(key, value) when key in @all_managed_option_keys do
    Options.validate_option(key, value) == :ok
  end

  @doc "Returns an actionable message when a GUI clear is proven not committed and the original config was restored."
  @spec format_clear_not_committed_error(String.t(), String.t(), String.t(), boolean()) ::
          String.t()
  def format_clear_not_committed_error(
        config_path,
        original_config_target,
        gui_settings_path,
        config_retargeted?
      )
      when is_binary(config_path) and is_binary(original_config_target) and
             is_binary(gui_settings_path) do
    gui_display = bounded_display_path(gui_settings_path)

    config_note =
      if config_retargeted? do
        "original target #{bounded_display_path(original_config_target)} while keeping #{bounded_display_path(config_path)} and #{gui_display} untouched"
      else
        "#{bounded_display_path(original_config_target)} while keeping #{gui_display} untouched"
      end

    cap_wire_error("#{gui_display} clear did not commit; restored #{config_note}.")
  end

  @doc "Returns an actionable message when a retargeted GUI clear is proven not committed and the original config was restored."
  @spec format_retargeted_clear_not_committed_error(
          String.t(),
          String.t(),
          String.t(),
          String.t(),
          boolean()
        ) :: String.t()
  def format_retargeted_clear_not_committed_error(
        config_path,
        original_config_target,
        gui_settings_path,
        original_gui_target,
        config_retargeted?
      )
      when is_binary(config_path) and is_binary(original_config_target) and
             is_binary(gui_settings_path) and is_binary(original_gui_target) do
    gui_display = bounded_display_path(gui_settings_path)
    gui_target_display = bounded_display_path(original_gui_target)

    config_note =
      if config_retargeted? do
        "original target #{bounded_display_path(original_config_target)} while keeping #{bounded_display_path(config_path)} and #{gui_display} untouched"
      else
        "#{bounded_display_path(original_config_target)} while keeping #{gui_display} untouched"
      end

    cap_wire_error(
      "#{gui_display} clear did not commit to #{gui_target_display} (target link changed); restored #{config_note}."
    )
  end

  @doc "Returns a short human-readable message for a config write failure, bounded for the wire protocol."
  @spec format_error(String.t(), term()) :: String.t()
  def format_error(path, reason) when is_binary(path) do
    cap_wire_error("Could not write #{bounded_display_path(path)}: #{error_detail(reason)}")
  end

  @doc "Returns an actionable message with recovery steps when clearing GUI settings fails and config rollback also fails, bounded for the wire protocol."
  @spec format_rollback_error(String.t(), snapshot(), term(), String.t(), term()) :: String.t()
  def format_rollback_error(
        config_path,
        snapshot,
        rollback_reason,
        gui_settings_path,
        clear_reason
      )
      when is_binary(config_path) and is_binary(gui_settings_path) do
    gui_display = bounded_display_path(gui_settings_path)
    config_display = bounded_display_path(config_path)
    clear_msg = error_detail(clear_reason)
    rollback_msg = error_detail(rollback_reason)

    recovery =
      rollback_recovery_message(snapshot, rollback_reason, config_display, gui_display)

    cap_wire_error(
      "Could not write #{gui_display}: #{clear_msg}, and rollback of #{config_display} failed (#{rollback_msg}). #{recovery}"
    )
  end

  @spec rollback_recovery_message(snapshot(), term(), String.t(), String.t()) :: String.t()
  defp rollback_recovery_message(snapshot, rollback_reason, config_display, gui_display)
       when rollback_reason in [:rollback_conflict, :write_target_changed] do
    case snapshot do
      :missing ->
        "Recovery: #{config_display} contains newer changes that were preserved; review and keep or merge those changes manually. #{gui_display} was not updated."

      {:missing_target, target_path} ->
        "Recovery: #{bounded_display_path(target_path)} (linked from #{config_display}) contains newer changes that were preserved; review and keep or merge those changes manually. #{gui_display} was not updated."

      {:existing, %{symlink?: true, target_path: target_path}} ->
        "Recovery: #{bounded_display_path(target_path)} (linked from #{config_display}) contains newer changes that were preserved; review and keep those changes (only adjust the # BEGIN minga onboarding block if needed). #{gui_display} still holds your previous settings."

      {:existing, _info} ->
        "Recovery: #{config_display} contains newer changes that were preserved; review and keep those changes (only adjust the # BEGIN minga onboarding block if needed). #{gui_display} still holds your previous settings."
    end
  end

  defp rollback_recovery_message(
         snapshot,
         {:incomplete_rollback, target_path},
         config_display,
         gui_display
       ) do
    case snapshot do
      {:missing_target, _target} ->
        "Recovery: inspect #{bounded_display_path(target_path)} (linked from #{config_display}, left in place) and remove or revert it manually; #{gui_display} was not updated."

      _missing ->
        "Recovery: inspect #{bounded_display_path(target_path)} (left in place) and remove or revert it manually; #{gui_display} was not updated."
    end
  end

  defp rollback_recovery_message(snapshot, _rollback_reason, config_display, gui_display) do
    case snapshot do
      :missing ->
        "Recovery: remove #{config_display} or edit it manually; #{gui_display} was not updated."

      {:missing_target, target_path} ->
        "Recovery: remove #{bounded_display_path(target_path)} (linked from #{config_display}) or edit it manually; #{gui_display} was not updated."

      {:existing, %{symlink?: true, target_path: target_path}} ->
        "Recovery: review or revert the # BEGIN minga onboarding block in #{bounded_display_path(target_path)} (linked from #{config_display}); #{gui_display} still holds your previous settings."

      {:existing, _info} ->
        "Recovery: review or revert the # BEGIN minga onboarding block in #{config_display}; #{gui_display} still holds your previous settings."
    end
  end

  @doc "Returns an actionable message when rollback stopped without confirming the file contents, preserving newer files."
  @spec format_ambiguous_rollback_error(String.t(), snapshot(), term(), String.t(), term()) ::
          String.t()
  def format_ambiguous_rollback_error(
        config_path,
        snapshot,
        rollback_reason,
        gui_settings_path,
        clear_reason
      )
      when is_binary(config_path) and is_binary(gui_settings_path) do
    gui_display = bounded_display_path(gui_settings_path)
    config_display = bounded_display_path(config_path)
    clear_msg = error_detail(clear_reason)
    rollback_msg = error_detail(rollback_reason)

    target_note =
      case snapshot do
        {:existing, %{symlink?: true, target_path: target_path}} ->
          "#{bounded_display_path(target_path)} (linked from #{config_display})"

        {:missing_target, target_path} ->
          "#{bounded_display_path(target_path)} (linked from #{config_display})"

        _other ->
          config_display
      end

    gui_note =
      case snapshot do
        :missing -> "#{gui_display} was not updated."
        {:missing_target, _target_path} -> "#{gui_display} was not updated."
        _existing -> "#{gui_display} still holds your previous settings."
      end

    cap_wire_error(
      "Could not write #{gui_display}: #{clear_msg}, and rollback of #{config_display} stopped (#{rollback_msg}) without verifying its contents. Recovery: inspect #{target_note} and preserve any newer contents manually; #{gui_note}"
    )
  end

  @doc "Returns an actionable message when config.exs changed before GUI clear and the original config target was cleanly reverted."
  @spec format_retargeted_config_restored_error(String.t(), String.t(), String.t(), term()) ::
          String.t()
  def format_retargeted_config_restored_error(
        config_path,
        original_target_path,
        gui_settings_path,
        reason
      )
      when is_binary(config_path) and is_binary(original_target_path) and
             is_binary(gui_settings_path) do
    config_display = bounded_display_path(config_path)
    target_display = bounded_display_path(original_target_path)
    gui_display = bounded_display_path(gui_settings_path)
    detail = error_detail(reason)

    cap_wire_error(
      "#{config_display} changed before setup finished (#{detail}); restored original target #{target_display} while keeping #{config_display} and #{gui_display} untouched. Recovery: review #{config_display} before re-running :setup."
    )
  end

  @doc "Returns an actionable message when clearing GUI settings failed and an owned config target was reverted after its symlink changed."
  @spec format_retargeted_config_restored_after_clear_error(
          String.t(),
          String.t(),
          String.t(),
          term()
        ) :: String.t()
  def format_retargeted_config_restored_after_clear_error(
        config_path,
        original_target_path,
        gui_settings_path,
        clear_reason
      )
      when is_binary(config_path) and is_binary(original_target_path) and
             is_binary(gui_settings_path) do
    config_display = bounded_display_path(config_path)
    target_display = bounded_display_path(original_target_path)
    gui_display = bounded_display_path(gui_settings_path)
    clear_msg = error_detail(clear_reason)

    cap_wire_error(
      "Could not write #{gui_display}: #{clear_msg}; restored original target #{target_display} while keeping #{config_display} untouched. Recovery: review #{config_display} before re-running :setup."
    )
  end

  @doc "Returns an actionable message when config.exs changed before GUI clear and reverting the original target failed or could not be confirmed."
  @spec format_retargeted_config_unrestored_error(
          String.t(),
          String.t(),
          snapshot(),
          term(),
          String.t(),
          term(),
          :not_restored | :ambiguous
        ) :: String.t()
  def format_retargeted_config_unrestored_error(
        config_path,
        original_target_path,
        target_snapshot,
        rollback_reason,
        gui_settings_path,
        pair_reason,
        status_kind
      )
      when is_binary(config_path) and is_binary(original_target_path) and
             is_binary(gui_settings_path) do
    config_display = bounded_display_path(config_path)
    target_display = bounded_display_path(original_target_path)
    gui_display = bounded_display_path(gui_settings_path)
    pair_detail = error_detail(pair_reason)
    rollback_detail = error_detail(rollback_reason)

    recovery =
      retargeted_recovery_message(
        target_display,
        target_snapshot,
        rollback_reason,
        gui_display,
        status_kind
      )

    cap_wire_error(
      "#{config_display} changed before setup finished (#{pair_detail}), and reverting original target #{target_display} failed (#{rollback_detail}); #{gui_display} was not updated. #{recovery}"
    )
  end

  @spec retargeted_recovery_message(
          String.t(),
          snapshot(),
          term(),
          String.t(),
          :not_restored | :ambiguous
        ) :: String.t()
  defp retargeted_recovery_message(
         target_display,
         _target_snapshot,
         rollback_reason,
         gui_display,
         _status_kind
       )
       when rollback_reason in [:rollback_conflict, :write_target_changed] do
    "Recovery: original target #{target_display} contains newer changes that were preserved; review and keep or merge those changes manually. #{gui_display} still holds your previous settings."
  end

  defp retargeted_recovery_message(
         target_display,
         :missing,
         {:incomplete_rollback, _path},
         gui_display,
         :not_restored
       ) do
    "Recovery: inspect original target #{target_display} (left in place) and remove or revert it manually; #{gui_display} still holds your previous settings."
  end

  defp retargeted_recovery_message(
         target_display,
         :missing,
         _rollback_reason,
         gui_display,
         :not_restored
       ) do
    "Recovery: remove original target #{target_display} or edit it manually; #{gui_display} still holds your previous settings."
  end

  defp retargeted_recovery_message(
         target_display,
         _target_snapshot,
         _rollback_reason,
         gui_display,
         :not_restored
       ) do
    "Recovery: review or revert the # BEGIN minga onboarding block in original target #{target_display}; #{gui_display} still holds your previous settings."
  end

  defp retargeted_recovery_message(
         target_display,
         _target_snapshot,
         _rollback_reason,
         gui_display,
         :ambiguous
       ) do
    "Recovery: inspect original target #{target_display} and preserve any newer contents manually; #{gui_display} still holds your previous settings."
  end

  @doc "Returns an actionable message describing how a diverged config/settings pair was compensated."
  @spec format_pair_compensation_error(
          String.t(),
          String.t(),
          {:ok | {:error, term()}, :ok | {:error, term()}},
          pair_config_comp(),
          pair_gui_comp()
        ) :: String.t()
  def format_pair_compensation_error(
        config_path,
        gui_settings_path,
        statuses,
        config_comp,
        gui_comp
      )
      when is_binary(config_path) and is_binary(gui_settings_path) do
    config_display = bounded_display_path(config_path)
    gui_display = bounded_display_path(gui_settings_path)

    header = pair_divergence_header(config_display, gui_display, statuses)
    actions = pair_compensation_actions(gui_display, config_comp, gui_comp)

    recovery =
      pair_compensation_recovery(config_display, gui_display, statuses, config_comp, gui_comp)

    [header, actions, recovery]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join(" ")
    |> cap_wire_error()
  end

  @spec pair_divergence_header(
          String.t(),
          String.t(),
          {:ok | {:error, term()}, :ok | {:error, term()}}
        ) :: String.t()
  defp pair_divergence_header(config_display, _gui_display, {{:error, reason}, :ok}) do
    "#{config_display} changed before setup finished (#{error_detail(reason)})."
  end

  defp pair_divergence_header(_config_display, gui_display, {:ok, {:error, reason}}) do
    "#{gui_display} changed before setup finished (#{error_detail(reason)})."
  end

  defp pair_divergence_header(config_display, gui_display, {{:error, reason}, {:error, reason}}) do
    "#{config_display} and #{gui_display} changed before setup finished (#{error_detail(reason)})."
  end

  defp pair_divergence_header(
         config_display,
         gui_display,
         {{:error, config_reason}, {:error, gui_reason}}
       ) do
    "#{config_display} (#{error_detail(config_reason)}) and #{gui_display} (#{error_detail(gui_reason)}) changed before setup finished."
  end

  @spec pair_compensation_actions(String.t(), pair_config_comp(), pair_gui_comp()) :: String.t()
  defp pair_compensation_actions(gui_display, config_comp, gui_comp) do
    restored =
      [comp_restored_path(config_comp), comp_restored_path(gui_comp)]
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&bounded_display_path/1)

    restored_sentence =
      case restored do
        [] -> nil
        paths -> "Setup restored #{Enum.join(paths, " and ")}."
      end

    failures =
      [
        describe_unrestored_comp(config_comp, gui_display),
        describe_unrestored_comp(gui_comp, gui_display)
      ]
      |> Enum.reject(&is_nil/1)

    [restored_sentence | failures]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(" ")
  end

  @spec comp_restored_path(pair_config_comp() | pair_gui_comp()) :: String.t() | nil
  defp comp_restored_path({:restored, target_path}), do: target_path
  defp comp_restored_path({:restored_edits_lost, target_path, _reason, _keys}), do: target_path
  defp comp_restored_path(_other), do: nil

  @spec describe_unrestored_comp(pair_config_comp() | pair_gui_comp(), String.t()) ::
          String.t() | nil
  defp describe_unrestored_comp({:not_restored, target, _snap, reason}, gui_display) do
    describe_unrestored_comp({:not_restored, target, reason}, gui_display)
  end

  defp describe_unrestored_comp({:ambiguous, target, _snap, reason}, gui_display) do
    describe_unrestored_comp({:ambiguous, target, reason}, gui_display)
  end

  defp describe_unrestored_comp({:not_restored, target, reason}, _gui_display)
       when reason in [:rollback_conflict, :write_target_changed] do
    "#{bounded_display_path(target)} kept newer changes."
  end

  defp describe_unrestored_comp({:ambiguous, target, reason}, _gui_display)
       when reason in [:rollback_conflict, :write_target_changed] do
    "#{bounded_display_path(target)} kept newer changes."
  end

  defp describe_unrestored_comp({:not_restored, target, reason}, _gui_display) do
    "Reverting #{bounded_display_path(target)} failed (#{error_detail(reason)})."
  end

  defp describe_unrestored_comp({:ambiguous, target, reason}, _gui_display) do
    "#{bounded_display_path(target)} could not be confirmed (#{error_detail(reason)})."
  end

  defp describe_unrestored_comp({:committed_unverified, target}, _gui_display) do
    "#{bounded_display_path(target)} clear committed before verification failed."
  end

  defp describe_unrestored_comp(
         {:restored_edits_lost, _target, reason, keys},
         gui_display
       ) do
    keys_text = keys |> Enum.sort() |> Enum.map_join(", ", &":#{&1}")

    "Pending changes to #{keys_text} in #{gui_display} could not be re-queued (#{error_detail(reason)})."
  end

  defp describe_unrestored_comp(:unconfirmed_commit, gui_display) do
    "#{gui_display} clear could not be confirmed."
  end

  defp describe_unrestored_comp(_other, _gui_display), do: nil

  @spec pair_compensation_recovery(
          String.t(),
          String.t(),
          {:ok | {:error, term()}, :ok | {:error, term()}},
          pair_config_comp(),
          pair_gui_comp()
        ) :: String.t()
  defp pair_compensation_recovery(
         _config_display,
         _gui_display,
         _statuses,
         {:not_restored, target, :missing, reason},
         gui_comp
       )
       when reason not in [:rollback_conflict, :write_target_changed] and
              not (is_tuple(reason) and elem(reason, 0) == :incomplete_rollback) and
              (gui_comp == :not_written or
                 (is_tuple(gui_comp) and tuple_size(gui_comp) == 2 and
                    elem(gui_comp, 0) == :restored)) do
    "Recovery: remove #{bounded_display_path(target)} or revert it manually before re-running :setup."
  end

  defp pair_compensation_recovery(
         config_display,
         gui_display,
         {config_status, gui_status},
         config_comp,
         gui_comp
       ) do
    active_paths =
      [
        if(config_status != :ok, do: config_display),
        if(gui_status != :ok, do: gui_display)
      ]
      |> Enum.reject(&is_nil/1)

    target_paths =
      [comp_unrestored_target(config_comp), comp_unrestored_target(gui_comp)]
      |> Enum.reject(&is_nil/1)
      |> Enum.map(&bounded_display_path/1)

    inspect_paths =
      (target_paths ++ active_paths)
      |> Enum.uniq()
      |> case do
        [] -> [config_display, gui_display]
        paths -> paths
      end

    "Recovery: inspect #{Enum.join(inspect_paths, " and ")} and preserve any newer changes before re-running :setup."
  end

  @spec comp_unrestored_target(pair_config_comp() | pair_gui_comp()) :: String.t() | nil
  defp comp_unrestored_target({:not_restored, target, _snap, _reason}), do: target
  defp comp_unrestored_target({:ambiguous, target, _snap, _reason}), do: target
  defp comp_unrestored_target({:committed_unverified, target}), do: target
  defp comp_unrestored_target({:restored_edits_lost, target, _reason, _keys}), do: target
  defp comp_unrestored_target({:not_restored, target, _reason}), do: target
  defp comp_unrestored_target({:ambiguous, target, _reason}), do: target
  defp comp_unrestored_target(_other), do: nil

  @doc "Returns an actionable message when config.exs changed after GUI clear authorization and gui_settings.exs was conditionally restored."
  @spec format_pair_restored_error(String.t(), String.t(), term()) :: String.t()
  def format_pair_restored_error(config_path, gui_settings_path, reason)
      when is_binary(config_path) and is_binary(gui_settings_path) do
    config_display = bounded_display_path(config_path)
    gui_display = bounded_display_path(gui_settings_path)
    detail = error_detail(reason)

    cap_wire_error(
      "#{config_display} changed before setup finished (#{detail}); restored #{gui_display}. Recovery: review #{config_display} and preserve any newer changes before re-running :setup."
    )
  end

  @doc "Returns an actionable message when gui_settings.exs was cleared but config.exs changed before setup finished."
  @spec format_pair_mismatch_error(String.t(), String.t(), term()) :: String.t()
  def format_pair_mismatch_error(config_path, gui_settings_path, reason)
      when is_binary(config_path) and is_binary(gui_settings_path) do
    config_display = bounded_display_path(config_path)
    gui_display = bounded_display_path(gui_settings_path)
    detail = error_detail(reason)

    cap_wire_error(
      "Cleared #{gui_display}, but #{config_display} changed before setup finished (#{detail}). Recovery: inspect #{config_display} and #{gui_display} to restore or re-apply your settings before running :setup again."
    )
  end

  @doc "Returns an actionable message when clearing GUI settings fails and config rollback status could not be confirmed, bounded for the wire protocol."
  @spec format_unconfirmed_rollback_error(String.t(), snapshot(), String.t(), term()) ::
          String.t()
  def format_unconfirmed_rollback_error(
        config_path,
        snapshot,
        gui_settings_path,
        clear_reason
      )
      when is_binary(config_path) and is_binary(gui_settings_path) do
    gui_display = bounded_display_path(gui_settings_path)
    config_display = bounded_display_path(config_path)
    clear_msg = error_detail(clear_reason)

    target_note =
      case snapshot do
        {:existing, %{symlink?: true, target_path: target_path}} ->
          "#{bounded_display_path(target_path)} (linked from #{config_display})"

        {:missing_target, target_path} ->
          "#{bounded_display_path(target_path)} (linked from #{config_display})"

        _other ->
          config_display
      end

    cap_wire_error(
      "Could not write #{gui_display}: #{clear_msg}, and rollback status of #{config_display} could not be confirmed. Recovery: verify #{target_note} before restarting; #{gui_display} still holds your previous settings."
    )
  end

  @doc "Returns an actionable message when config.exs outcome is unconfirmed or a concurrent edit collided during the config write."
  @spec format_ambiguous_config_error(String.t(), String.t(), term(), String.t() | nil) ::
          String.t()
  def format_ambiguous_config_error(
        config_path,
        gui_settings_path,
        reason,
        original_target_path \\ nil
      )
      when is_binary(config_path) and is_binary(gui_settings_path) do
    config_display = bounded_display_path(config_path)
    gui_display = bounded_display_path(gui_settings_path)
    detail = error_detail(reason)

    if is_binary(original_target_path) and original_target_path != config_path do
      target_display = bounded_display_path(original_target_path)

      cap_wire_error(
        "Could not confirm #{config_display} (#{detail}); #{gui_display} was not updated. Recovery: inspect original target #{target_display} and #{config_display} and preserve any newer changes before re-running :setup."
      )
    else
      cap_wire_error(
        "Could not confirm #{config_display} (#{detail}); #{gui_display} was not updated. Recovery: review #{config_display} and preserve any newer changes before re-running :setup."
      )
    end
  end

  @doc "Returns an actionable message when the GUI settings writer exited with an unverified overlay state after writing config."
  @spec format_ambiguous_settings_error(
          String.t(),
          String.t(),
          term(),
          String.t() | nil,
          {:ok | {:error, term()}, write_receipt() | nil} | nil
        ) :: String.t()
  def format_ambiguous_settings_error(
        config_path,
        gui_settings_path,
        reason,
        original_gui_target \\ nil,
        config_info \\ nil
      )
      when is_binary(config_path) and is_binary(gui_settings_path) do
    gui_display = bounded_display_path(gui_settings_path)
    config_display = bounded_display_path(config_path)
    detail = error_detail(reason)
    config_clause = ambiguous_settings_config_clause(config_path, config_display, config_info)

    if is_binary(original_gui_target) and original_gui_target != gui_settings_path do
      gui_target_display = bounded_display_path(original_gui_target)

      cap_wire_error(
        "#{config_clause}, but could not confirm whether #{gui_target_display} or #{gui_display} was cleared (#{detail}). Recovery: inspect both #{gui_target_display} and #{gui_display} (plus #{config_display}), preserve any newer edits, and remove duplicate onboarding keys before re-running :setup."
      )
    else
      cap_wire_error(
        "#{config_clause}, but could not confirm #{gui_display} (#{detail}). Recovery: inspect #{gui_display} (plus #{config_display}), preserve any newer edits, and remove duplicate onboarding keys before re-running :setup."
      )
    end
  end

  @spec ambiguous_settings_config_clause(
          String.t(),
          String.t(),
          {:ok | {:error, term()}, write_receipt() | nil} | nil
        ) :: String.t()
  defp ambiguous_settings_config_clause(_config_path, config_display, {:ok, nil}) do
    "Left #{config_display} unchanged"
  end

  defp ambiguous_settings_config_clause(
         config_path,
         config_display,
         {:ok, %{target_path: target_path}}
       )
       when is_binary(target_path) and target_path != config_path do
    "Confirmed write to #{bounded_display_path(target_path)} (via #{config_display})"
  end

  defp ambiguous_settings_config_clause(
         config_path,
         config_display,
         {{:error, cfg_reason}, %{target_path: target_path}}
       )
       when is_binary(target_path) do
    target_note =
      if target_path != config_path,
        do: "#{bounded_display_path(target_path)} (via #{config_display})",
        else: config_display

    "Wrote #{target_note}, though #{config_display} later changed (#{error_detail(cfg_reason)})"
  end

  defp ambiguous_settings_config_clause(_config_path, config_display, _config_info) do
    "Confirmed write to #{config_display}"
  end

  @spec bounded_display_path(String.t(), pos_integer()) :: String.t()
  defp bounded_display_path(path, max_bytes \\ @max_display_path_bytes) do
    display = path |> display_path() |> sanitize_utf8()

    if byte_size(display) <= max_bytes do
      display
    else
      limit = max(max_bytes - 3, 1)
      window_bytes = min(byte_size(display), limit + 4)
      start = byte_size(display) - window_bytes
      tail_slice = binary_part(display, start, window_bytes) |> drop_utf8_continuation_bytes()
      "..." <> drop_leading_graphemes_to_fit(tail_slice, limit)
    end
  end

  @spec drop_utf8_continuation_bytes(binary()) :: String.t()
  defp drop_utf8_continuation_bytes(<<0b10::2, _::6, rest::binary>>),
    do: drop_utf8_continuation_bytes(rest)

  defp drop_utf8_continuation_bytes(text), do: text

  @spec drop_leading_graphemes_to_fit(String.t(), pos_integer()) :: String.t()
  defp drop_leading_graphemes_to_fit(text, max_bytes) do
    if byte_size(text) <= max_bytes do
      text
    else
      case String.next_grapheme(text) do
        {_grapheme, rest} -> drop_leading_graphemes_to_fit(rest, max_bytes)
        nil -> ""
      end
    end
  end

  @spec sanitize_utf8(binary()) :: String.t()
  defp sanitize_utf8(text) when is_binary(text) do
    if String.valid?(text), do: text, else: ascii_fallback(text)
  end

  @spec ascii_fallback(binary()) :: String.t()
  defp ascii_fallback(text) do
    text
    |> String.chunk(:valid)
    |> Enum.map_join("", fn chunk -> if String.valid?(chunk), do: chunk, else: "?" end)
  end

  @doc "Appends a note listing uncommitted pre-clear settings that could not be replayed after rollback."
  @spec append_lost_pending_edits_note(
          String.t(),
          String.t(),
          term(),
          [Writer.option_name()]
        ) :: String.t()
  def append_lost_pending_edits_note(message, gui_settings_path, :history_unavailable, [])
      when is_binary(message) and is_binary(gui_settings_path) do
    gui_display = bounded_display_path(gui_settings_path)

    note =
      " Could not verify whether pending Settings changes in #{gui_display} were lost during writer restart (#{error_detail(:history_unavailable)}); inspect #{gui_display} and re-apply any recent Settings changes."

    available = max(@max_save_error_bytes - byte_size(note), 128)
    bounded_base = Encoding.utf8_prefix_bytes(message, available)
    cap_wire_error(bounded_base <> note)
  end

  def append_lost_pending_edits_note(message, gui_settings_path, reason, lost_keys)
      when is_binary(message) and is_binary(gui_settings_path) and is_list(lost_keys) do
    if lost_keys == [] do
      message
    else
      gui_display = bounded_display_path(gui_settings_path)
      keys_text = lost_keys |> Enum.sort() |> Enum.map_join(", ", &":#{&1}")

      note =
        " Pending changes to #{keys_text} in #{gui_display} could not be preserved (#{error_detail(reason)}); re-apply them manually."

      available = max(@max_save_error_bytes - byte_size(note), 128)
      bounded_base = Encoding.utf8_prefix_bytes(message, available)
      cap_wire_error(bounded_base <> note)
    end
  end

  @spec cap_wire_error(String.t()) :: String.t()
  defp cap_wire_error(message) do
    Encoding.utf8_prefix_bytes(message, @max_save_error_bytes)
  end

  @spec error_detail(term()) :: String.t()
  defp error_detail(:eacces), do: "permission denied"
  defp error_detail(:eperm), do: "operation not permitted"
  defp error_detail(:enospc), do: "no space left on device"
  defp error_detail(:erofs), do: "read-only filesystem"
  defp error_detail(:eisdir), do: "path is a directory"
  defp error_detail(:enotdir), do: "parent path is not a directory"
  defp error_detail(:invalid_utf8), do: "file is not valid UTF-8"
  defp error_detail(:invalid_syntax), do: "existing file has a syntax error"
  defp error_detail(:eloop), do: "too many levels of symbolic links"
  defp error_detail(:not_regular_file), do: "target is not a regular file"
  defp error_detail(:hard_link_unsupported), do: "target has multiple hard links"
  defp error_detail(:write_target_changed), do: "target changed during write"

  defp error_detail(:unsupported_overlay),
    do: "settings overlay contains hand-written or unsupported directives"

  defp error_detail(:rollback_conflict),
    do: "config file was modified externally while saving; newer changes were preserved"

  defp error_detail({:incomplete_rollback, path}) when is_binary(path) do
    "incomplete rollback: could not safely remove newly created #{bounded_display_path(path)}; file left in place"
  end

  defp error_detail(:incomplete_rollback) do
    "incomplete rollback: newly created file left in place"
  end

  defp error_detail(:shared_config_target),
    do: "config.exs and gui_settings.exs resolve to the same target file"

  defp error_detail(:unsupported_acl), do: "target has unsupported access control lists"

  defp error_detail(:unsafe_staging),
    do: "target directory permissions do not allow safe atomic staging"

  defp error_detail(:write_outcome_unconfirmed), do: "write outcome could not be confirmed"
  defp error_detail(:history_unavailable), do: "edit history across writer restart is unavailable"
  defp error_detail(:unverified_restore), do: "restored settings file could not be verified"
  defp error_detail({:sync_failed, reason, _keys}), do: error_detail(reason)
  defp error_detail(:clear_not_committed), do: "clear did not commit"

  defp error_detail({:retargeted_not_committed, original_gui_target})
       when is_binary(original_gui_target) do
    "active link changed while clear did not commit to #{bounded_display_path(original_gui_target)}"
  end

  defp error_detail({:atomic_save_unavailable, _reason}), do: "atomic save helper is unavailable"
  defp error_detail(:noproc), do: "settings writer process is not running"

  defp error_detail(:writer_restarted),
    do: "settings writer restarted before clearing gui_settings.exs"

  defp error_detail({:writer_exited, :noproc}), do: "settings writer process is not running"

  defp error_detail({:writer_exited, reason}) do
    "settings writer exited (#{error_detail(reason)})"
  end

  defp error_detail({:path_mismatch, actual_path}) when is_binary(actual_path) do
    Encoding.utf8_prefix_bytes(
      "settings writer path (#{display_path(actual_path)}) does not match wizard settings path",
      @max_detail_bytes
    )
  end

  defp error_detail(:unresolvable_gateway_names),
    do: "existing config declares a dynamic model_gateway name that Setup cannot verify"

  defp error_detail({:duplicate_gateway, name}),
    do: "gateway \"#{name}\" is already declared in config.exs"

  defp error_detail(reason) when is_atom(reason),
    do: reason |> :file.format_error() |> List.to_string()

  defp error_detail(reason) do
    reason
    |> inspect(limit: 20, printable_limit: 256)
    |> Encoding.utf8_prefix_bytes(@max_detail_bytes)
  end

  @spec plan_existing_write(binary(), options_map(), keyword()) ::
          {:ok, String.t()} | {:error, term()}
  defp plan_existing_write(existing, options, opts) do
    case Keyword.get(opts, :changes) do
      nil -> merge_existing_source(existing, %{options: options})
      changes -> plan_source(existing, changes)
    end
  end

  defp managed_block(options), do: build_managed_block([], %{options: options})

  @spec build_managed_block([String.t()], managed_changes()) :: String.t()
  defp build_managed_block(existing_lines, changes) do
    options = Map.get(changes, :options, %{})
    clear_options = MapSet.new(Map.get(changes, :clear_options, []))
    add_extensions = Map.get(changes, :add_extensions, [])
    remove_extensions = MapSet.new(Map.get(changes, :remove_extensions, []))
    switch_extensions = MapSet.new(Map.get(changes, :switch_extensions, []))
    ext_source = Map.get(changes, :extension_source, :hex)
    new_gateway = Map.get(changes, :new_gateway)

    {kept_lines, seen_options, seen_extensions} =
      preserve_managed_lines(
        existing_lines,
        options,
        clear_options,
        remove_extensions,
        switch_extensions,
        ext_source
      )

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
          MapSet.t(OnboardingExtensions.extension_id()),
          MapSet.t(OnboardingExtensions.extension_id()),
          OnboardingExtensions.source_kind()
        ) ::
          {[String.t()], MapSet.t(managed_option_key()),
           MapSet.t(OnboardingExtensions.extension_id())}
  defp preserve_managed_lines(
         existing_lines,
         options,
         clear_options,
         remove_extensions,
         switch_extensions,
         ext_source
       ) do
    existing_lines
    |> split_managed_declarations()
    |> Enum.reduce({[], MapSet.new(), MapSet.new()}, fn chunk, acc ->
      preserve_one_managed_line(
        chunk,
        options,
        clear_options,
        remove_extensions,
        switch_extensions,
        ext_source,
        acc
      )
    end)
  end

  @spec preserve_one_managed_line(
          String.t(),
          options_map(),
          MapSet.t(managed_option_key()),
          MapSet.t(OnboardingExtensions.extension_id()),
          MapSet.t(OnboardingExtensions.extension_id()),
          OnboardingExtensions.source_kind(),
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
         switch_extensions,
         ext_source,
         {acc, opts, exts}
       ) do
    case classify_managed_line(line) do
      {:option, key} ->
        preserve_option_line(line, key, options, clear_options, {acc, opts, exts})

      {:extension, ext_id} ->
        preserve_extension_line(
          line,
          ext_id,
          remove_extensions,
          switch_extensions,
          ext_source,
          {acc, opts, exts}
        )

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
          MapSet.t(OnboardingExtensions.extension_id()),
          OnboardingExtensions.source_kind(),
          {[String.t()], MapSet.t(managed_option_key()),
           MapSet.t(OnboardingExtensions.extension_id())}
        ) ::
          {[String.t()], MapSet.t(managed_option_key()),
           MapSet.t(OnboardingExtensions.extension_id())}
  defp preserve_extension_line(
         line,
         ext_id,
         remove_extensions,
         switch_extensions,
         ext_source,
         {acc, opts, exts}
       ) do
    cond do
      MapSet.member?(remove_extensions, ext_id) ->
        {acc, opts, exts}

      MapSet.member?(switch_extensions, ext_id) ->
        case format_new_extension(ext_id, ext_source) do
          [replacement] -> {[replacement | acc], opts, MapSet.put(exts, ext_id)}
          [] -> {[line | acc], opts, MapSet.put(exts, ext_id)}
        end

      true ->
        {[line | acc], opts, MapSet.put(exts, ext_id)}
    end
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
    with {:ok, target_info} <- Writer.inspect_target(path) do
      Writer.write_target_preserving(target_info, bytes)
    end
  end

  @spec preview_entries(options_map(), managed_changes() | nil) :: [{step_id(), [Token.t()]}]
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
  defp extension_preview_entries(changes) when is_map(changes) do
    source_kind = Map.get(changes, :extension_source, :hex)
    added = Map.get(changes, :add_extensions, [])
    switched = Map.get(changes, :switch_extensions, [])

    (added ++ switched)
    |> Enum.uniq()
    |> Enum.flat_map(&extension_preview_entry(&1, source_kind))
  end

  defp extension_preview_entries(_changes), do: []

  @spec extension_preview_entry(
          OnboardingExtensions.extension_id(),
          OnboardingExtensions.source_kind()
        ) :: [{step_id(), [Token.t()]}]
  defp extension_preview_entry(ext_id, source_kind) do
    with {:ok, entry} <- OnboardingExtensions.fetch(ext_id),
         {:ok, opts} <- OnboardingExtensions.default_opts(ext_id, source_kind) do
      [{entry.group, extension_tokens(ext_id, opts)}]
    else
      :error -> []
    end
  end

  @spec option_step(managed_option_key()) :: step_id()
  defp option_step(:editing_model), do: :keys
  defp option_step(:agent_model), do: :ai
  defp option_step(:mcp_server), do: :integrations
  defp option_step(:agent_tool_approval), do: :extras
  defp option_step(:agent_sandbox_enabled), do: :extras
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
