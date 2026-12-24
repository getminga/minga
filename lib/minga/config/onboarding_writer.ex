defmodule Minga.Config.OnboardingWriter do
  @moduledoc """
  Pure generator and atomic writer for the `Servus.` onboarding config block in `config.exs` (#6085).

  Resolves the default target path through `Minga.Config.Loader` (honoring `$XDG_CONFIG_HOME`, never hardcoding `~/.config`). When updating an existing `config.exs`, replaces only the lines between the `# BEGIN minga onboarding` and `# END minga onboarding` markers; if those markers are absent, appends the managed block cleanly so hand-written bindings, hooks, and expressions are left untouched. Never writes secrets into `config.exs`.
  """

  alias Minga.Config.Loader
  alias Minga.Config.Options
  alias Minga.Config.Writer
  alias Minga.RenderModel.UI.Onboarding.ConfigPreviewLine
  alias Minga.RenderModel.UI.Onboarding.Token

  @managed_keys [:editing_model, :theme, :font_family, :font_size, :font_ligatures]
  @begin_marker "# BEGIN minga onboarding (managed by :setup)"
  @end_marker "# END minga onboarding"

  @type managed_key :: :editing_model | :theme | :font_family | :font_size | :font_ligatures
  @type options_map :: %{optional(managed_key()) => term()}
  @type snapshot_entry :: %{
          target_path: String.t(),
          symlink?: boolean(),
          bytes: binary(),
          stat: File.Stat.t()
        }
  @type snapshot ::
          {:existing, snapshot_entry()}
          | {:existing, binary()}
          | {:missing_target, String.t()}
          | :missing

  @doc "Returns the option keys managed by the onboarding wizard."
  @spec managed_keys() :: [managed_key()]
  def managed_keys, do: @managed_keys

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
  Merges wizard-managed directives into an existing `config.exs` without disturbing hand-written code.

  If the existing content already contains both `# BEGIN minga onboarding` and `# END minga onboarding` markers, only the bounded section between them is replaced. Otherwise, the managed block is appended after the existing content.
  """
  @spec merge_existing(String.t(), options_map()) :: String.t()
  def merge_existing(existing, options) when is_binary(existing) and is_map(options) do
    block = managed_block(options)

    case replace_bounded_block(existing, block) do
      {:ok, updated} -> updated
      :not_found -> append_block(existing, block)
    end
  end

  @doc "Captures `path` target identity, permissions, and exact bytes so a failed follow-up write can roll back."
  @spec snapshot(String.t()) :: {:ok, snapshot()} | {:error, term()}
  def snapshot(path) when is_binary(path) do
    with {:ok, target_info} <- Writer.inspect_target(path) do
      read_snapshot(target_info)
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
    case File.read(target_path) do
      {:ok, bytes} ->
        {:ok,
         {:existing,
          %{
            target_path: target_path,
            symlink?: symlink?,
            bytes: bytes,
            stat: stat
          }}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Restores `path` to a previously captured snapshot (rewriting prior bytes and permissions or deleting a newly created file)."
  @spec restore(String.t(), snapshot()) :: :ok | {:error, term()}
  def restore(path, :missing) when is_binary(path) do
    remove_created(path)
  end

  def restore(_path, {:missing_target, target_path}) when is_binary(target_path) do
    remove_created(target_path)
  end

  def restore(
        _path,
        {:existing, %{target_path: target_path, bytes: bytes, stat: stat}}
      )
      when is_binary(target_path) and is_binary(bytes) do
    Writer.write_target_preserving(
      %{
        requested_path: target_path,
        target_path: target_path,
        symlink?: false,
        exists?: true,
        stat: stat
      },
      bytes
    )
  end

  def restore(path, {:existing, bytes}) when is_binary(path) and is_binary(bytes) do
    atomic_write(path, bytes)
  end

  @spec remove_created(String.t()) :: :ok | {:error, term()}
  defp remove_created(path) do
    case File.rm(path) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  Writes onboarding configuration atomically to `config.exs`.

  Options:
  - `:path` — explicit target path (defaults to `config_path/0`, honoring `$XDG_CONFIG_HOME`)
  - `:mode` — `:managed` (default) writes/merges managed `set` directives; `:minimal` writes a clean minimal default `use Minga.Config` only when creating a new file
  """
  @spec write(options_map(), keyword()) :: :ok | {:error, term()}
  def write(options \\ %{}, opts \\ []) when is_map(options) and is_list(opts) do
    path = Keyword.get_lazy(opts, :path, &config_path/0)
    mode = Keyword.get(opts, :mode, :managed)

    with {:ok, target_info} <- Writer.inspect_target(path) do
      write_to_target(target_info, mode, options)
    end
  end

  @spec write_to_target(Writer.target_info(), :managed | :minimal, options_map()) ::
          :ok | {:error, term()}
  defp write_to_target(%{exists?: true}, :minimal, _options), do: :ok

  defp write_to_target(%{exists?: false} = target_info, :minimal, _options) do
    Writer.write_target_preserving(target_info, generate_minimal_default())
  end

  defp write_to_target(%{exists?: false} = target_info, :managed, options) do
    Writer.write_target_preserving(target_info, generate_fresh(options))
  end

  defp write_to_target(
         %{exists?: true, target_path: target_path} = target_info,
         :managed,
         options
       ) do
    case File.read(target_path) do
      {:ok, existing} ->
        Writer.write_target_preserving(target_info, merge_existing(existing, options))

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Builds semantic `ConfigPreviewLine` entries reflecting the active wizard step and draft options."
  @spec preview_lines(options_map(), :keys | :appearance) :: [ConfigPreviewLine.t()]
  def preview_lines(options, active_step) when is_map(options) do
    entries = preview_entries(options, active_step)
    total = length(entries)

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
        |> Enum.with_index(2)
        |> Enum.map(fn {{step, tokens}, line_number} ->
          %ConfigPreviewLine{
            line_number: line_number,
            is_active_step?: step == active_step,
            twist_kind: preview_twist_kind(line_number - 1, total),
            tokens: tokens
          }
        end)
    ]
  end

  @doc "Formats preview lines into plain Elixir source text for clipboard copy."
  @spec preview_text(options_map()) :: String.t()
  def preview_text(options) when is_map(options) do
    generate_fresh(options)
  end

  @doc "Returns a short human-readable message for a config write failure."
  @spec format_error(String.t(), term()) :: String.t()
  def format_error(path, reason) when is_binary(path) do
    "Could not write #{display_path(path)}: #{error_detail(reason)}"
  end

  @doc "Returns an actionable message with recovery steps when clearing GUI settings fails and config rollback also fails."
  @spec format_rollback_error(String.t(), snapshot(), term(), String.t(), term()) :: String.t()
  def format_rollback_error(
        config_path,
        snapshot,
        rollback_reason,
        gui_settings_path,
        clear_reason
      )
      when is_binary(config_path) and is_binary(gui_settings_path) do
    gui_display = display_path(gui_settings_path)
    config_display = display_path(config_path)
    clear_msg = error_detail(clear_reason)
    rollback_msg = error_detail(rollback_reason)

    recovery =
      case snapshot do
        :missing ->
          "Recovery: remove #{config_display} or edit it manually; #{gui_display} was not updated."

        {:missing_target, target_path} ->
          "Recovery: remove #{display_path(target_path)} (linked from #{config_display}) or edit it manually; #{gui_display} was not updated."

        {:existing, %{symlink?: true, target_path: target_path}} ->
          "Recovery: review or revert the # BEGIN minga onboarding block in #{display_path(target_path)} (linked from #{config_display}); #{gui_display} still holds your previous settings."

        {:existing, _info} ->
          "Recovery: review or revert the # BEGIN minga onboarding block in #{config_display}; #{gui_display} still holds your previous settings."
      end

    "Could not write #{gui_display}: #{clear_msg}, and rollback of #{config_display} failed (#{rollback_msg}). #{recovery}"
  end

  @spec error_detail(term()) :: String.t()
  defp error_detail(:eacces), do: "permission denied"
  defp error_detail(:eperm), do: "operation not permitted"
  defp error_detail(:enospc), do: "no space left on device"
  defp error_detail(:erofs), do: "read-only filesystem"
  defp error_detail(:eisdir), do: "path is a directory"
  defp error_detail(:enotdir), do: "parent path is not a directory"
  defp error_detail(:eloop), do: "too many levels of symbolic links"
  defp error_detail(:not_regular_file), do: "target is not a regular file"
  defp error_detail(:hard_link_unsupported), do: "target has multiple hard links"
  defp error_detail(:noproc), do: "settings writer process is not running"

  defp error_detail(reason) when is_atom(reason),
    do: reason |> :file.format_error() |> List.to_string()

  defp error_detail(reason), do: inspect(reason)

  @spec managed_block(options_map()) :: String.t()
  defp managed_block(options) do
    lines =
      @managed_keys
      |> Enum.filter(&Map.has_key?(options, &1))
      |> Enum.map(fn key ->
        "set :#{key}, #{Writer.format_value(Map.fetch!(options, key))}"
      end)

    Enum.join([@begin_marker | lines] ++ [@end_marker], "\n")
  end

  @spec replace_bounded_block(String.t(), String.t()) :: {:ok, String.t()} | :not_found
  defp replace_bounded_block(existing, block) do
    regex = ~r/^# BEGIN minga onboarding(?: \([^\n]*\))?\r?\n.*?^# END minga onboarding/ms

    if Regex.match?(regex, existing) do
      {:ok, Regex.replace(regex, existing, fn _ -> block end, global: false)}
    else
      :not_found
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

  @spec preview_entries(options_map(), :keys | :appearance) :: [
          {:keys | :appearance, [Token.t()]}
        ]
  defp preview_entries(options, active_step) do
    @managed_keys
    |> Enum.filter(&Map.has_key?(options, &1))
    |> Enum.map(fn key ->
      step = if key == :editing_model, do: :keys, else: :appearance
      {step, directive_tokens(key, Map.fetch!(options, key), step == active_step)}
    end)
  end

  @spec directive_tokens(managed_key(), term(), boolean()) :: [Token.t()]
  defp directive_tokens(key, value, _active?) do
    [
      %Token{text: "set", tone: :syntax_keyword},
      %Token{text: " :#{key}", tone: :syntax_constant},
      %Token{text: ", ", tone: :syntax_punctuation},
      %Token{text: format_value_str(value), tone: value_tone(value)}
    ]
  end

  @spec value_tone(term()) :: Token.tone()
  defp value_tone(value) when is_binary(value), do: :syntax_string
  defp value_tone(value) when is_integer(value) or is_float(value), do: :syntax_number
  defp value_tone(_value), do: :syntax_constant

  @spec preview_twist_kind(pos_integer(), pos_integer()) :: ConfigPreviewLine.twist_kind()
  defp preview_twist_kind(_idx, 1), do: :single
  defp preview_twist_kind(1, _total), do: :head
  defp preview_twist_kind(idx, total) when idx == total, do: :last
  defp preview_twist_kind(_idx, _total), do: :body

  @spec format_value_str(term()) :: String.t()
  defp format_value_str(value), do: Writer.format_value(value)

  @doc "Validates a managed option value using `Minga.Config.Options.validate_option/2`."
  @spec valid_option?(managed_key(), term()) :: boolean()
  def valid_option?(key, value) when key in @managed_keys do
    Options.validate_option(key, value) == :ok
  end
end
