defmodule Minga.CLI.Installer do
  @moduledoc """
  Detects existing `minga` CLI launchers on `PATH` and installs or replaces an installer-owned symlink (#6177).

  Recognizes Homebrew and distro package-managed launchers (for example `/usr/bin/minga -> ../lib/minga/launchers/minga`) as already installed and never overwrites them. Replaces only a symlink identified as installer-owned, returning actionable errors on conflicts or permission failures (`EACCES`). All filesystem and environment probes are injectable for unit testing.
  """

  import Bitwise, only: [band: 2]

  @type source :: :homebrew | :package_manager | :owned_symlink

  @type status ::
          {:already_installed, String.t(), source()}
          | {:owned_outdated, String.t(), String.t()}
          | {:not_installed, String.t()}
          | {:conflict, String.t(), String.t()}

  @type install_outcome ::
          {:already_installed, String.t(), source()}
          | {:installed, String.t(), String.t()}
          | {:replaced, String.t(), String.t()}

  @type error_reason ::
          {:conflict, String.t(), String.t()}
          | {:permission_denied, String.t(), File.posix()}
          | {:missing_target, String.t()}
          | {:not_executable, String.t()}
          | {:io_error, String.t(), File.posix()}

  @type opts :: [
          target_path: String.t() | nil,
          install_dir: String.t(),
          path_dirs: [String.t()],
          owned_targets: [String.t()],
          env_fun: (String.t() -> String.t() | nil),
          root_dir_fun: (-> String.t()),
          stat_fun: (String.t() -> {:ok, File.Stat.t()} | {:error, File.posix()}),
          lstat_fun: (String.t() -> {:ok, File.Stat.t()} | {:error, File.posix()}),
          read_link_fun: (String.t() -> {:ok, String.t()} | {:error, File.posix()}),
          mkdir_p_fun: (String.t() -> :ok | {:error, File.posix()}),
          ln_s_fun: (String.t(), String.t() -> :ok | {:error, File.posix()}),
          rm_fun: (String.t() -> :ok | {:error, File.posix()}),
          rename_fun: (String.t(), String.t() -> :ok | {:error, File.posix()}),
          expand_fun: (String.t() -> String.t())
        ]

  @launcher_name "minga"
  @package_prefixes ["/usr/bin", "/usr/lib", "/usr/share", "/nix/store", "/snap"]
  @homebrew_markers ["/Cellar/minga", "/opt/homebrew/", "/linuxbrew/", "/usr/local/Cellar/minga"]

  @doc "Inspects `PATH` and the target install directory without modifying disk."
  @spec inspect_cli(opts()) :: status()
  def inspect_cli(opts \\ []) when is_list(opts) do
    ctx = build_ctx(opts)
    candidates = candidate_paths(ctx)

    case find_first_existing(candidates, ctx) do
      nil ->
        {:not_installed, ctx.install_path}

      {path, stat} ->
        classify_existing(path, stat, ctx)
    end
  end

  @doc "Installs or replaces an installer-owned `minga` symlink, never overwriting Homebrew, package-managed, or unrelated launchers."
  @spec install(opts()) :: {:ok, install_outcome()} | {:error, error_reason()}
  def install(opts \\ []) when is_list(opts) do
    ctx = build_ctx(opts)

    case inspect_cli(opts) do
      {:already_installed, _path, _source} = already ->
        {:ok, already}

      {:conflict, path, detail} ->
        {:error, {:conflict, path, detail}}

      {:owned_outdated, path, _old_target} ->
        if same_path?(path, ctx.install_path, ctx) do
          replace_owned_symlink(ctx.install_path, ctx)
        else
          {:error,
           {:conflict, path, "Existing symlink is outside #{display_path(ctx.install_dir)}."}}
        end

      {:not_installed, path} ->
        create_symlink(path, ctx)
    end
  end

  @doc "Returns whether the default install directory is already present on `PATH`."
  @spec install_dir_on_path?(opts()) :: boolean()
  def install_dir_on_path?(opts \\ []) when is_list(opts) do
    ctx = build_ctx(opts)
    normalized_dir = normalize_path(ctx.install_dir, ctx)
    Enum.any?(ctx.path_dirs, &(normalize_path(&1, ctx) == normalized_dir))
  end

  @doc "Returns a user-facing status note for Step 5 (`Install minga CLI`)."
  @spec status_note(status(), opts()) :: String.t()
  def status_note({:already_installed, path, :homebrew}, _opts),
    do: "Already installed via Homebrew at #{path}."

  def status_note({:already_installed, path, :package_manager}, _opts),
    do: "Already installed by package manager at #{path}."

  def status_note({:already_installed, path, :owned_symlink}, _opts),
    do: "Already installed at #{path}."

  def status_note({:owned_outdated, path, _old_target}, _opts),
    do: "Updates existing minga symlink at #{path}."

  def status_note({:conflict, path, detail}, _opts),
    do: "Cannot overwrite #{path}: #{detail}"

  def status_note({:not_installed, path}, opts) do
    base = "Symlinks minga into #{display_path(path)}."

    if install_dir_on_path?(opts) do
      base
    else
      base <> " Add #{display_path(Path.dirname(path))} to PATH after setup."
    end
  end

  @doc "Formats an installer error reason into actionable guidance."
  @spec format_error(error_reason()) :: String.t()
  def format_error({:conflict, path, detail}) do
    "Cannot install minga CLI at #{path}: #{detail} Remove or rename it, or add the Minga launcher directly to PATH."
  end

  def format_error({:permission_denied, path, reason}) do
    "Permission denied (#{reason}) writing #{path}. Choose a writable bin directory on PATH or link the binary manually."
  end

  def format_error({:missing_target, ""}) do
    "Could not locate the minga launcher binary to symlink. Reinstall Minga or run it from your release directory."
  end

  def format_error({:missing_target, path}) do
    "Could not find the minga launcher binary at #{path}."
  end

  def format_error({:not_executable, path}) do
    "The minga launcher at #{path} is not executable. Reinstall Minga or run chmod +x #{path}."
  end

  def format_error({:io_error, path, reason}) do
    "Failed to update #{path} (#{reason}). Check directory permissions and try again."
  end

  @doc "Formats a successful install outcome for the `ON FINISH` task detail."
  @spec format_outcome(install_outcome()) :: String.t()
  def format_outcome({:already_installed, path, :homebrew}),
    do: "Already installed via Homebrew (#{display_path(path)})"

  def format_outcome({:already_installed, path, :package_manager}),
    do: "Already installed by package manager (#{display_path(path)})"

  def format_outcome({:already_installed, path, :owned_symlink}),
    do: "Already linked at #{display_path(path)}"

  def format_outcome({:installed, path, _target}),
    do: "Linked #{display_path(path)}"

  def format_outcome({:replaced, path, _target}),
    do: "Updated #{display_path(path)}"

  # ── Internal helpers ───────────────────────────────────────────────────────

  @spec build_ctx(opts()) :: map()
  defp build_ctx(opts) do
    env_fun = Keyword.get(opts, :env_fun, &System.get_env/1)
    expand_fun = Keyword.get(opts, :expand_fun, &Path.expand/1)
    root_dir_fun = Keyword.get(opts, :root_dir_fun, fn -> List.to_string(:code.root_dir()) end)
    stat_fun = Keyword.get(opts, :stat_fun, &File.stat/1)
    install_dir = Keyword.get_lazy(opts, :install_dir, fn -> default_install_dir(env_fun) end)
    path_dirs = Keyword.get_lazy(opts, :path_dirs, fn -> parse_path_dirs(env_fun) end)
    owned_targets = Keyword.get(opts, :owned_targets, [])

    base_ctx = %{
      install_dir: install_dir,
      install_path: Path.join(install_dir, @launcher_name),
      path_dirs: path_dirs,
      owned_targets: owned_targets,
      env_fun: env_fun,
      root_dir_fun: root_dir_fun,
      stat_fun: stat_fun,
      lstat_fun: Keyword.get(opts, :lstat_fun, &File.lstat/1),
      read_link_fun: Keyword.get(opts, :read_link_fun, &File.read_link/1),
      mkdir_p_fun: Keyword.get(opts, :mkdir_p_fun, &File.mkdir_p/1),
      ln_s_fun: Keyword.get(opts, :ln_s_fun, &File.ln_s/2),
      rm_fun: Keyword.get(opts, :rm_fun, &File.rm/1),
      rename_fun: Keyword.get(opts, :rename_fun, &File.rename/2),
      expand_fun: expand_fun
    }

    target_path =
      case Keyword.fetch(opts, :target_path) do
        {:ok, explicit} -> explicit
        :error -> discover_target_path(base_ctx)
      end

    Map.put(base_ctx, :target_path, target_path)
  end

  @spec default_install_dir((String.t() -> String.t() | nil)) :: String.t()
  defp default_install_dir(env_fun) do
    case env_fun.("XDG_BIN_HOME") do
      dir when is_binary(dir) and dir != "" ->
        dir

      _missing ->
        home = env_fun.("HOME") || System.user_home() || ""
        Path.join([home, ".local", "bin"])
    end
  end

  @spec parse_path_dirs((String.t() -> String.t() | nil)) :: [String.t()]
  defp parse_path_dirs(env_fun) do
    case env_fun.("PATH") do
      raw when is_binary(raw) and raw != "" ->
        raw |> String.split(":", trim: true) |> Enum.uniq()

      _empty ->
        []
    end
  end

  @spec discover_target_path(map()) :: String.t() | nil
  defp discover_target_path(ctx) do
    case ctx.env_fun.("MINGA_CLI_TARGET") do
      path when is_binary(path) and path != "" ->
        path

      _absent ->
        ctx
        |> shipped_launcher_candidates()
        |> Enum.find(&executable_target?(&1, ctx))
    end
  end

  @spec shipped_launcher_candidates(map()) :: [String.t()]
  defp shipped_launcher_candidates(ctx) do
    root_dir = ctx.root_dir_fun.()
    app_path = ctx.env_fun.("MINGA_APP_PATH")
    home = ctx.env_fun.("HOME")

    [
      if(is_binary(app_path) and app_path != "",
        do: Path.join([app_path, "Contents", "Resources", "bin", @launcher_name])
      ),
      if(is_binary(root_dir) and root_dir != "",
        do: Path.expand("../bin/#{@launcher_name}", root_dir)
      ),
      if(is_binary(root_dir) and root_dir != "",
        do: Path.join([root_dir, "launchers", @launcher_name])
      ),
      "/Applications/Minga.app/Contents/Resources/bin/#{@launcher_name}",
      if(is_binary(home) and home != "",
        do:
          Path.join([
            home,
            "Applications",
            "Minga.app",
            "Contents",
            "Resources",
            "bin",
            @launcher_name
          ])
      ),
      "/usr/lib/minga/launchers/#{@launcher_name}"
    ]
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
    |> Enum.uniq()
  end

  @spec executable_target?(String.t(), map()) :: boolean()
  defp executable_target?(path, ctx) do
    match?(
      {:ok, %File.Stat{type: :regular, mode: mode}} when band(mode, 0o111) != 0,
      ctx.stat_fun.(path)
    )
  end

  @spec candidate_paths(map()) :: [String.t()]
  defp candidate_paths(ctx) do
    from_path = Enum.map(ctx.path_dirs, &Path.join(&1, @launcher_name))
    Enum.uniq(Enum.reverse([ctx.install_path | Enum.reverse(from_path)]))
  end

  @spec find_first_existing([String.t()], map()) :: {String.t(), File.Stat.t()} | nil
  defp find_first_existing(candidates, ctx) do
    Enum.find_value(candidates, fn path ->
      case ctx.lstat_fun.(path) do
        {:ok, %File.Stat{} = stat} -> {path, stat}
        {:error, _reason} -> nil
      end
    end)
  end

  @spec classify_existing(String.t(), File.Stat.t(), map()) :: status()
  defp classify_existing(path, %File.Stat{type: :symlink}, ctx) do
    case ctx.read_link_fun.(path) do
      {:ok, raw_target} ->
        resolved = resolve_link_target(path, raw_target, ctx)
        classify_symlink(path, raw_target, resolved, ctx)

      {:error, reason} ->
        {:conflict, path, "Could not inspect symlink target (#{reason})."}
    end
  end

  defp classify_existing(path, %File.Stat{type: :regular}, _ctx) do
    cond do
      homebrew_path?(path) ->
        {:already_installed, path, :homebrew}

      package_managed_path?(path) ->
        {:already_installed, path, :package_manager}

      true ->
        {:conflict, path, "An unrelated file already exists at #{display_path(path)}."}
    end
  end

  defp classify_existing(path, %File.Stat{type: type}, _ctx) do
    {:conflict, path, "A #{type} already exists at #{display_path(path)}."}
  end

  @spec classify_symlink(String.t(), String.t(), String.t(), map()) :: status()
  defp classify_symlink(path, raw_target, resolved, ctx) do
    cond do
      homebrew_path?(path) or homebrew_path?(resolved) ->
        {:already_installed, path, :homebrew}

      distro_launcher_target?(raw_target, resolved) ->
        {:already_installed, path, :package_manager}

      owned_symlink?(resolved, ctx) ->
        classify_owned_symlink(path, resolved, ctx)

      package_managed_path?(path) ->
        {:already_installed, path, :package_manager}

      true ->
        {:conflict, path, "Existing symlink points to #{raw_target}."}
    end
  end

  @spec classify_owned_symlink(String.t(), String.t(), map()) :: status()
  defp classify_owned_symlink(path, resolved, ctx) do
    cond do
      not same_path?(path, ctx.install_path, ctx) ->
        if target_matches?(resolved, ctx) do
          {:already_installed, path, :owned_symlink}
        else
          {:conflict, path, "Existing symlink is outside #{display_path(ctx.install_dir)}."}
        end

      target_matches?(resolved, ctx) ->
        {:already_installed, path, :owned_symlink}

      true ->
        {:owned_outdated, path, resolved}
    end
  end

  @spec target_matches?(String.t(), map()) :: boolean()
  defp target_matches?(resolved, %{target_path: target} = ctx)
       when is_binary(target) and target != "" do
    normalize_path(resolved, ctx) == normalize_path(target, ctx)
  end

  defp target_matches?(_resolved, _ctx), do: true

  @spec same_path?(String.t(), String.t(), map()) :: boolean()
  defp same_path?(left, right, ctx), do: normalize_path(left, ctx) == normalize_path(right, ctx)

  @spec resolve_link_target(String.t(), String.t(), map()) :: String.t()
  defp resolve_link_target(link_path, raw_target, ctx) do
    if Path.type(raw_target) == :absolute do
      ctx.expand_fun.(raw_target)
    else
      Path.expand(raw_target, Path.dirname(link_path))
    end
  end

  @spec normalize_path(String.t(), map()) :: String.t()
  defp normalize_path(path, ctx), do: ctx.expand_fun.(path)

  @spec homebrew_path?(String.t()) :: boolean()
  defp homebrew_path?(path) do
    Enum.any?(@homebrew_markers, &String.contains?(path, &1))
  end

  @spec distro_launcher_target?(String.t(), String.t()) :: boolean()
  defp distro_launcher_target?(raw_target, resolved) do
    String.ends_with?(raw_target, "lib/minga/launchers/minga") or
      String.ends_with?(resolved, "/lib/minga/launchers/minga")
  end

  @spec package_managed_path?(String.t()) :: boolean()
  defp package_managed_path?(path) do
    Enum.any?(@package_prefixes, fn prefix ->
      path == prefix or String.starts_with?(path, prefix <> "/")
    end)
  end

  @spec owned_symlink?(String.t(), map()) :: boolean()
  defp owned_symlink?(resolved, ctx) do
    normalized_resolved = normalize_path(resolved, ctx)
    known = List.wrap(ctx.target_path) ++ ctx.owned_targets

    Enum.any?(known, fn
      candidate when is_binary(candidate) and candidate != "" ->
        normalize_path(candidate, ctx) == normalized_resolved

      _other ->
        false
    end) or
      String.contains?(resolved, "/Minga.app/Contents/") or
      String.contains?(resolved, "/.local/share/minga/")
  end

  @spec create_symlink(String.t(), map()) :: {:ok, install_outcome()} | {:error, error_reason()}
  defp create_symlink(path, ctx) do
    with {:ok, target} <- require_target(ctx),
         :ok <- ensure_install_dir(Path.dirname(path), ctx),
         :ok <- do_ln_s(target, path, ctx) do
      {:ok, {:installed, path, target}}
    end
  end

  @spec replace_owned_symlink(String.t(), map()) ::
          {:ok, install_outcome()} | {:error, error_reason()}
  defp replace_owned_symlink(path, ctx) do
    with {:ok, target} <- require_target(ctx),
         :ok <- ensure_install_dir(Path.dirname(path), ctx),
         :ok <- atomic_replace_symlink(target, path, ctx) do
      {:ok, {:replaced, path, target}}
    end
  end

  @spec require_target(map()) :: {:ok, String.t()} | {:error, error_reason()}
  defp require_target(%{target_path: target} = ctx) when is_binary(target) and target != "" do
    case ctx.stat_fun.(target) do
      {:ok, %File.Stat{type: :regular, mode: mode}} when band(mode, 0o111) != 0 ->
        {:ok, target}

      {:ok, %File.Stat{}} ->
        {:error, {:not_executable, target}}

      {:error, _reason} ->
        {:error, {:missing_target, target}}
    end
  end

  defp require_target(_ctx), do: {:error, {:missing_target, ""}}

  @spec ensure_install_dir(String.t(), map()) :: :ok | {:error, error_reason()}
  defp ensure_install_dir(dir, ctx) do
    case ctx.mkdir_p_fun.(dir) do
      :ok -> :ok
      {:error, reason} -> {:error, classify_posix_error(dir, reason)}
    end
  end

  @spec do_ln_s(String.t(), String.t(), map()) :: :ok | {:error, error_reason()}
  defp do_ln_s(target, path, ctx) do
    case ctx.ln_s_fun.(target, path) do
      :ok -> :ok
      {:error, reason} -> {:error, classify_posix_error(path, reason)}
    end
  end

  @spec atomic_replace_symlink(String.t(), String.t(), map()) :: :ok | {:error, error_reason()}
  defp atomic_replace_symlink(target, path, ctx) do
    suffix = Base.encode16(:crypto.strong_rand_bytes(6), case: :lower)
    tmp_path = Path.join(Path.dirname(path), ".#{@launcher_name}.#{suffix}.tmp")

    case ctx.ln_s_fun.(target, tmp_path) do
      :ok ->
        case ctx.rename_fun.(tmp_path, path) do
          :ok ->
            :ok

          {:error, reason} ->
            _ = ctx.rm_fun.(tmp_path)
            {:error, classify_posix_error(path, reason)}
        end

      {:error, reason} ->
        {:error, classify_posix_error(path, reason)}
    end
  end

  @spec classify_posix_error(String.t(), File.posix()) :: error_reason()
  defp classify_posix_error(path, reason) when reason in [:eacces, :eperm, :erofs],
    do: {:permission_denied, path, reason}

  defp classify_posix_error(path, reason), do: {:io_error, path, reason}

  @spec display_path(String.t()) :: String.t()
  defp display_path(path), do: Minga.UserPaths.collapse_home(path)
end
