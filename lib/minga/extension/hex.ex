defmodule Minga.Extension.Hex do
  @moduledoc """
  Resolves hex-sourced extensions via Mix.install/2.

  All hex extensions are installed in a single `Mix.install/2` call at
  startup, pinned against the running Minga's `minga_sdk` version so Hex
  selects the newest release compatible with this editor. Results are cached
  by Mix (keyed on the dep list hash, including the `minga_sdk` pin), so
  subsequent boots with the same extensions skip all network and compilation
  work, and a Minga upgrade that bumps `minga_sdk` triggers a fresh resolve.

  ## Where the install runs

  `Mix.install/2` changes the whole VM while it runs: it changes the working directory, pushes a Mix project and stops the applications it started, and it refuses to run inside a Mix project, which is how `bin/minga` runs Minga. So it never runs in Minga's VM. Every install runs in a disposable OS process through `Minga.Extension.HexIsolatedInstall`, which appends the resulting `ebin` directories to the code path without letting them shadow host modules.

  A build counts as installed only after it completed and was admitted (`HexIsolatedInstall.installed?/3`). A start that finds one loads it without Mix, through the same admission checks (`HexIsolatedInstall.admit_cached/3`), before the first frame.
  """

  alias Minga.Extension.Entry
  alias Minga.Extension.HexIsolatedInstall
  alias Minga.Extension.Registry, as: ExtRegistry
  alias Minga.Extension.Sdk
  alias Minga.Log
  alias Minga.Telemetry.StartupProgress

  @typedoc "A Mix dep tuple ready for Mix.install/2."
  @type mix_dep :: {atom(), String.t()} | {atom(), String.t(), keyword()}

  @typedoc "Per-extension install failure."
  @type install_failure :: %{extension: atom(), reason: String.t()}

  @typedoc "Result of installing all hex extensions."
  @type install_result :: :ok | {:partial, [install_failure()]} | {:error, [install_failure()]}

  @typedoc "Installer callback for dependency resolution."
  @type installer :: ([mix_dep()], keyword() -> :ok | {:error, String.t()})

  # ── Public API ──────────────────────────────────────────────────────────────

  @doc """
  Installs all hex-sourced extensions from the registry via Mix.install/2.

  Pins `minga_sdk` to the version the running Minga implements. If the bulk
  install fails with multiple extensions, each extension is checked
  individually so incompatible extensions are dropped and reported by name
  while compatible extensions still install and start.

  Options: `:installer` replaces the install function (tests), `:only` limits the install to the named extensions, `:install_dir` and `:executable` replace the install directory and the `erl` the installer runs (tests), and `:on_output` is called with each chunk of installer output while it runs (a background install shows it live).
  """
  @spec install_all() :: install_result()
  @spec install_all(GenServer.server()) :: install_result()
  @spec install_all(GenServer.server(), keyword()) :: install_result()
  def install_all, do: install_all(ExtRegistry, [])
  def install_all(registry), do: install_all(registry, [])

  def install_all(registry, opts) when is_list(opts) do
    entries =
      case Keyword.fetch(opts, :only) do
        {:ok, names} -> registry |> collect_hex_entries() |> Enum.filter(&(elem(&1, 0) in names))
        :error -> collect_hex_entries(registry)
      end

    case entries do
      [] -> :ok
      _ -> install_with_isolation(entries, opts)
    end
  end

  @doc """
  Reinstalls all hex extensions with `force: true`.

  Used during config reload when the hex dep list has changed. Forces
  Mix.install/2 to re-resolve, re-download, and re-compile everything.
  """
  @spec reinstall_all() :: :ok | {:error, String.t()}
  @spec reinstall_all(GenServer.server()) :: :ok | {:error, String.t()}
  @spec reinstall_all(GenServer.server(), keyword()) :: :ok | {:error, String.t()}
  def reinstall_all, do: reinstall_all(ExtRegistry, [])
  def reinstall_all(registry), do: reinstall_all(registry, [])

  def reinstall_all(registry, opts) when is_list(opts) do
    do_reinstall(registry, Keyword.put(opts, :stage_only, false))
  end

  @doc """
  Stages Hex extension updates with `force: true` and `stage_only: true` for the next Minga start.

  Downloads and compiles updates into the build of the same dependency list `install_all/2` asks for, without modifying the running VM's code path. A completed build is recorded, so the next start finds it installed (`installed?/2`) and loads it before the first frame. A failed stage leaves no build recorded, and the next start installs the list in the background.
  """
  @spec stage_updates(GenServer.server(), keyword()) :: :ok | {:error, String.t()}
  def stage_updates(registry \\ ExtRegistry, opts \\ []) when is_list(opts) do
    do_reinstall(registry, Keyword.put(opts, :stage_only, true))
  end

  @spec do_reinstall(GenServer.server(), keyword()) :: :ok | {:error, String.t()}
  defp do_reinstall(registry, opts) do
    installer = Keyword.get(opts, :installer, &do_install/2)

    case collect_hex_deps(registry) do
      [] ->
        :ok

      deps ->
        install_opts = Keyword.put(opts, :force, true)
        installer.([sdk_dep() | deps], install_opts)
    end
  end

  @doc """
  Collects hex deps from the registry as Mix.install-compatible tuples.

  Returns a list like `[{:minga_snippets, "~> 0.3", hex: "minga_snippets"}, {:other_ext, ">= 0.0.0", hex: "other_ext"}]`.
  Extensions without a version constraint default to `">= 0.0.0"` (latest).
  """
  @spec collect_hex_deps(GenServer.server()) :: [mix_dep()]
  def collect_hex_deps(registry) do
    registry
    |> collect_hex_entries()
    |> Enum.map(fn {_name, dep} -> dep end)
  end

  @doc "Returns the `minga_sdk` pin tuple passed to `Mix.install/2`."
  @spec sdk_dep() :: mix_dep()
  def sdk_dep do
    {:minga_sdk, "== #{Sdk.version()}", hex: "minga_sdk"}
  end

  @doc """
  Whether every Hex extension in the registry is already built and admitted, so starting them needs no download or compile.

  The build of the dependency list `install_all/2` would install must have completed and, unless it was staged by `stage_updates/2`, passed admission (`Minga.Extension.HexIsolatedInstall.installed?/3`). A partial or refused build answers `false`, which costs a background install; it never starts an extension that is not built. A registry with no Hex extensions is installed.
  """
  @spec installed?(GenServer.server(), keyword()) :: boolean()
  def installed?(registry \\ ExtRegistry, opts \\ []) do
    case collect_hex_deps(registry) do
      [] -> true
      deps -> HexIsolatedInstall.installed?([sdk_dep() | deps], applications(deps), opts)
    end
  end

  @doc "Reads selected cached versions for `apps` using the full set of install declarations."
  @spec cached_versions([{atom(), Entry.t()}], [atom()], keyword()) ::
          %{optional(atom()) => String.t()}
  def cached_versions(_entries, [], _opts), do: %{}

  def cached_versions(entries, apps, opts) do
    deps = Enum.map(hex_entries(entries), &elem(&1, 1))
    HexIsolatedInstall.cached_versions([sdk_dep() | deps], apps, opts)
  end

  # ── Private ─────────────────────────────────────────────────────────────────

  # Sorted by app name, because the dependency list is the build's cache key.
  # The registry's map order follows atom creation order, which can differ between launches.
  @spec collect_hex_entries(GenServer.server()) :: [{atom(), mix_dep()}]
  defp collect_hex_entries(registry), do: registry |> ExtRegistry.all() |> hex_entries()

  @spec hex_entries([{atom(), Entry.t()}]) :: [{atom(), mix_dep()}]
  defp hex_entries(entries) do
    entries
    |> Enum.filter(fn {_name, entry} -> match?(%Entry{source: {:hex, _}}, entry) end)
    |> Enum.map(fn {name, entry} -> {name, to_mix_dep(name, Entry.hex_opts(entry))} end)
    |> Enum.sort_by(fn {_name, dep} -> elem(dep, 0) end)
  end

  @spec install_with_isolation([{atom(), mix_dep()}], keyword()) :: install_result()
  defp install_with_isolation(entries, opts) do
    installer = Keyword.get(opts, :installer, &do_install/2)
    sdk = sdk_dep()
    all_deps = [sdk | Enum.map(entries, &elem(&1, 1))]

    case installer.(all_deps, opts) do
      :ok ->
        :ok

      {:error, reason} ->
        isolate_failed_entries(entries, reason, sdk, installer, opts)
    end
  end

  @spec isolate_failed_entries(
          [{atom(), mix_dep()}],
          String.t(),
          mix_dep(),
          installer(),
          keyword()
        ) :: install_result()
  defp isolate_failed_entries([{name, _dep}], reason, _sdk, _installer, _opts) do
    {:error, [%{extension: name, reason: reason}]}
  end

  defp isolate_failed_entries(entries, _bulk_reason, sdk, installer, opts) do
    {compatible, failures} =
      Enum.reduce(entries, {[], []}, fn {name, dep}, {compat, fails} ->
        # A probe only asks whether the extension builds; only the build of the list it joins is loaded.
        case installer.([dep, sdk], Keyword.put(opts, :stage_only, true)) do
          :ok -> {[{name, dep} | compat], fails}
          {:error, reason} -> {compat, [%{extension: name, reason: reason} | fails]}
        end
      end)

    compatible = Enum.reverse(compatible)
    failures = Enum.reverse(failures)

    install_compatible_subset(compatible, failures, sdk, installer, opts)
  end

  @spec install_compatible_subset(
          [{atom(), mix_dep()}],
          [install_failure()],
          mix_dep(),
          installer(),
          keyword()
        ) :: install_result()
  defp install_compatible_subset([], failures, _sdk, _installer, _opts),
    do: {:error, failures}

  defp install_compatible_subset(compatible, failures, sdk, installer, opts) do
    case installer.([sdk | Enum.map(compatible, &elem(&1, 1))], opts) do
      :ok ->
        if failures == [], do: :ok, else: {:partial, failures}

      {:error, reason} ->
        extra = Enum.map(compatible, fn {name, _dep} -> %{extension: name, reason: reason} end)
        {:error, failures ++ extra}
    end
  end

  # A cached, admitted build loads without Mix. Anything else, and every forced or staged install, runs the installer.
  @spec do_install([mix_dep()], keyword()) :: :ok | {:error, String.t()}
  defp do_install(deps, opts) do
    applications = applications(deps)

    StartupProgress.during_hex_install(applications, fn ->
      case cached(deps, applications, opts) do
        :ok ->
          :ok

        :miss ->
          Log.info(:config, "Installing #{Enum.count(deps)} hex extension(s)...")
          install_isolated(deps, applications, opts)

        {:error, reason} ->
          failure(reason, opts)
      end
    end)
  end

  @spec cached([mix_dep()], [atom()], keyword()) :: :ok | :miss | {:error, String.t()}
  defp cached(deps, applications, opts) do
    if Keyword.get(opts, :force, false) or Keyword.get(opts, :stage_only, false) do
      :miss
    else
      case HexIsolatedInstall.admit_cached(deps, applications, Keyword.take(opts, [:install_dir])) do
        {:ok, _ebins} -> :ok
        other -> other
      end
    end
  end

  @spec applications([mix_dep()]) :: [atom()]
  defp applications(deps), do: deps |> Enum.map(&elem(&1, 0)) |> Enum.reject(&(&1 == :minga_sdk))

  @spec install_isolated([mix_dep()], [atom()], keyword()) :: :ok | {:error, String.t()}
  defp install_isolated(deps, applications, opts) do
    install_opts =
      [
        force: Keyword.get(opts, :force, false),
        stage_only: Keyword.get(opts, :stage_only, false)
      ] ++ Keyword.take(opts, [:on_output, :install_dir, :executable])

    case HexIsolatedInstall.install(deps, applications, install_opts) do
      {:ok, _ebins} -> :ok
      {:error, reason} -> failure(reason, opts)
    end
  end

  @spec failure(String.t(), keyword()) :: {:error, String.t()}
  defp failure(reason, opts) do
    msg =
      "Hex extension install failed. Load the extension from a local checkout with " <>
        "`path:` to skip Hex.\n#{reason}"

    log_failure(failure_level(opts), msg)
    {:error, msg}
  end

  # A background install (one that streams its output) hands its failure to the editor, which shows it on a card and
  # records it in *Messages*; the full output stays in the log at debug level.
  @spec failure_level(keyword()) :: :warning | :debug
  defp failure_level(opts), do: if(Keyword.has_key?(opts, :on_output), do: :debug, else: :warning)

  @spec log_failure(:warning | :debug, String.t()) :: :ok
  defp log_failure(:warning, msg), do: Log.warning(:config, msg)
  defp log_failure(:debug, msg), do: Log.debug(:config, msg)

  @spec to_mix_dep(atom(), %{package: String.t(), version: String.t() | nil, app: atom()}) ::
          mix_dep()
  defp to_mix_dep(_name, %{app: app, package: package, version: nil}) do
    {app, ">= 0.0.0", hex: package}
  end

  defp to_mix_dep(_name, %{app: app, package: package, version: version}) do
    {app, version, hex: package}
  end
end
