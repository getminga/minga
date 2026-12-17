defmodule Minga.Extension.Hex do
  @moduledoc """
  Resolves hex-sourced extensions via Mix.install/2.

  All hex extensions are installed in a single `Mix.install/2` call at
  startup, pinned against the running Minga's `minga_sdk` version so Hex
  selects the newest release compatible with this editor. Results are cached
  by Mix (keyed on the dep list hash, including the `minga_sdk` pin), so
  subsequent boots with the same extensions skip all network and compilation
  work, and a Minga upgrade that bumps `minga_sdk` triggers a fresh resolve.

  ## Development launcher

  `Mix.install/2` cannot run inside a Mix project, and `bin/minga` runs Minga through
  `mix minga`. In that case the install runs in a disposable OS process through
  `Minga.Extension.HexIsolatedInstall`, which builds into Minga's data directory and appends
  the resulting `ebin` directories to the code path without letting them shadow host modules.
  Admission is the same in both cases.
  """

  alias Minga.Extension.Entry
  alias Minga.Extension.HexIsolatedInstall
  alias Minga.Extension.InstallOutput
  alias Minga.Extension.Registry, as: ExtRegistry
  alias Minga.Extension.Sdk
  alias Minga.Extension.StderrTee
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

  @output_tail_lines 30

  # ── Public API ──────────────────────────────────────────────────────────────

  @doc """
  Installs all hex-sourced extensions from the registry via Mix.install/2.

  Pins `minga_sdk` to the version the running Minga implements. If the bulk
  install fails with multiple extensions, each extension is checked
  individually so incompatible extensions are dropped and reported by name
  while compatible extensions still install and start.

  Options: `:installer` replaces the install function (tests), `:only` limits the install to the named extensions (a retry of one failed extension), and `:on_output` is called with each chunk of installer output while it runs (a background install shows it live).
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

  Downloads and compiles updates into the install cache using the same dependency list as
  `install_all/2` (so the next startup hits the updated Mix cache) without modifying the
  running VM's code path.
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
  Whether every Hex extension in the registry is already built, so starting them needs no download or compile.

  `Mix.install/2` caches one build per dependency list, in a directory named by a hash of the list and its options. This rebuilds that name the way Mix does for the call `install_all/2` would make (in this VM for a release, or in the isolated installer's directory under `bin/minga`) and checks that each application in the list has an `ebin` directory there. Any mismatch with Mix's own naming only ever answers `false`, which costs a background install that Mix answers from its cache; it never starts an extension that is not built. A registry with no Hex extensions is installed.
  """
  @spec installed?(GenServer.server()) :: boolean()
  def installed?(registry \\ ExtRegistry) do
    case collect_hex_deps(registry) do
      [] -> true
      deps -> built?([sdk_dep() | deps])
    end
  end

  @spec built?([mix_dep()]) :: boolean()
  defp built?(deps) do
    project_dir = install_project_dir(deps, inside_mix_project?())

    Enum.all?(deps, fn dep ->
      app = Atom.to_string(elem(dep, 0))
      [project_dir, "_build", "*", "lib", app, "ebin"] |> Path.join() |> Path.wildcard() != []
    end)
  end

  # Mirrors `Mix.install/2`: the directory is named by the MD5 of `{deps, config, system_env, consolidate_protocols}`
  # under a folder for this Elixir and ERTS version. The isolated installer turns protocol consolidation off.
  @spec install_project_dir([mix_dep()], boolean()) :: String.t()
  defp install_project_dir(deps, isolated?) do
    {root, consolidate?} =
      if isolated?,
        do: {HexIsolatedInstall.default_install_dir(), false},
        else: {in_vm_install_root(), true}

    id =
      {deps, [], [], consolidate?}
      |> :erlang.term_to_binary()
      |> :erlang.md5()
      |> Base.url_encode64(padding: false)

    version = "ex-#{System.version()}-erl-#{:erlang.system_info(:version)}"
    Path.join([root, version, id])
  end

  @spec in_vm_install_root() :: String.t()
  defp in_vm_install_root do
    System.get_env("MIX_INSTALL_DIR") || Path.join(mix_cache(), "installs")
  end

  @spec mix_cache() :: String.t()
  defp mix_cache do
    if Code.ensure_loaded?(Mix.Utils),
      do: Mix.Utils.mix_cache(),
      else: :filename.basedir(:user_cache, "mix") |> to_string()
  end

  @doc """
  Installs `deps` into this VM with `Mix.install/2`, the release path for Hex extensions.

  Mix and Hex print progress to the group leader and report errors, conflicts and compiler diagnostics on `:standard_error`. The install runs with its group leader pointed at a buffer and with `:standard_error` teed into the same buffer (`Minga.Extension.StderrTee`), so startup progress records still reach the macOS app. The output is logged at debug level, and a failure carries the last #{@output_tail_lines} lines of it. Both redirections are undone on every path; an exit or throw other than Mix's own compile-failure exit propagates after that.

  Options: `:force` reinstalls even when the Mix cache already has the dependencies, `:mix_install` replaces `Mix.install/2` (tests use it, since `Mix.install/2` refuses to run inside a Mix project), and `:on_output` is called with each chunk of output as Mix writes it.
  """
  @spec install_in_vm([mix_dep()], keyword()) :: :ok | {:error, String.t()}
  def install_in_vm(deps, opts) do
    mix_install = Keyword.get(opts, :mix_install, &Mix.install/2)
    {:ok, capture} = open_capture(Keyword.get(opts, :on_output))
    original_leader = Process.group_leader()

    try do
      Process.group_leader(self(), capture)
      result = StderrTee.run(capture, fn -> run_mix_install(mix_install, deps, opts) end)
      {_input, output} = capture_contents(capture, Keyword.get(opts, :on_output))
      report_install(result, output, failure_level(opts))
    after
      Process.group_leader(self(), original_leader)
      close_capture(capture, Keyword.get(opts, :on_output))
    end
  end

  @spec open_capture((String.t() -> term()) | nil) :: {:ok, pid()}
  defp open_capture(nil), do: StringIO.open("")
  defp open_capture(on_output), do: InstallOutput.start_link(on_output)

  @spec capture_contents(pid(), (String.t() -> term()) | nil) :: {String.t(), String.t()}
  defp capture_contents(capture, nil), do: StringIO.contents(capture)
  defp capture_contents(capture, _on_output), do: InstallOutput.contents(capture)

  @spec close_capture(pid(), (String.t() -> term()) | nil) :: :ok
  defp close_capture(capture, nil) do
    {:ok, _contents} = StringIO.close(capture)
    :ok
  end

  defp close_capture(capture, _on_output), do: InstallOutput.close(capture)

  # ── Private ─────────────────────────────────────────────────────────────────

  @spec collect_hex_entries(GenServer.server()) :: [{atom(), mix_dep()}]
  defp collect_hex_entries(registry) do
    registry
    |> ExtRegistry.all()
    |> Enum.filter(fn {_name, entry} -> match?(%Entry{source: {:hex, _}}, entry) end)
    |> Enum.map(fn {name, entry} -> {name, to_mix_dep(name, Entry.hex_opts(entry))} end)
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
        case installer.([dep, sdk], opts) do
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

  @spec do_install([mix_dep()], keyword()) :: :ok | {:error, String.t()}
  defp do_install(deps, opts) do
    Log.info(:config, "Installing #{Enum.count(deps)} hex extension(s)...")
    applications = deps |> Enum.map(&elem(&1, 0)) |> Enum.reject(&(&1 == :minga_sdk))

    StartupProgress.during_hex_install(applications, fn ->
      if inside_mix_project?(),
        do: install_isolated(deps, applications, opts),
        else: install_in_vm(deps, opts)
    end)
  end

  # `Mix.install/2` refuses to run inside a Mix project, which is how the development
  # launcher (`bin/minga` -> `mix minga`) runs Minga. Release builds have no Mix project.
  @spec inside_mix_project?() :: boolean()
  defp inside_mix_project? do
    Code.ensure_loaded?(Mix.ProjectStack) and is_pid(Process.whereis(Mix.ProjectStack)) and
      Mix.Project.get() != nil
  end

  @spec install_isolated([mix_dep()], [atom()], keyword()) :: :ok | {:error, String.t()}
  defp install_isolated(deps, applications, opts) do
    Log.info(
      :config,
      "Installing hex extensions in an isolated build (running inside a Mix project)"
    )

    install_opts =
      [
        force: Keyword.get(opts, :force, false),
        stage_only: Keyword.get(opts, :stage_only, false)
      ] ++ Keyword.take(opts, [:on_output])

    case HexIsolatedInstall.install(deps, applications, install_opts) do
      {:ok, _ebins} ->
        :ok

      {:error, reason} ->
        msg =
          "Hex extension install failed. Load the extension from a local checkout with " <>
            "`path:` to skip Hex.\n#{reason}"

        log_failure(failure_level(opts), msg)
        {:error, msg}
    end
  end

  @spec run_mix_install(([mix_dep()], keyword() -> term()), [mix_dep()], keyword()) ::
          :ok | {:error, String.t()}
  defp run_mix_install(mix_install, deps, opts) do
    # Source admission starts OTP applications after the compiler status has cleared.
    mix_install.(deps, force: Keyword.get(opts, :force, false), start_applications: false)
    :ok
  rescue
    e in [Mix.Error] -> {:error, "Mix.install failed: #{Exception.message(e)}"}
    e -> {:error, "Hex extension install error: #{Exception.message(e)}"}
  catch
    # Mix exits with {:shutdown, 1} after printing a dependency compile error.
    :exit, {:shutdown, _status} -> {:error, "Mix.install failed"}
  end

  # A background install (one that streams its output) hands its failure to the editor, which shows it on a card and
  # records it in *Messages*; the full output stays in the log at debug level.
  @spec failure_level(keyword()) :: :warning | :debug
  defp failure_level(opts), do: if(Keyword.has_key?(opts, :on_output), do: :debug, else: :warning)

  @spec report_install(:ok | {:error, String.t()}, String.t(), :warning | :debug) ::
          :ok | {:error, String.t()}
  defp report_install(:ok, output, _failure_level) do
    if String.trim(output) != "" do
      Log.debug(:config, fn -> "Mix.install output:\n" <> String.trim_trailing(output) end)
    end

    :ok
  end

  defp report_install({:error, message}, output, failure_level) do
    msg =
      case output
           |> String.split("\n", trim: true)
           |> Enum.reject(&StartupProgress.record?/1)
           |> Enum.take(-@output_tail_lines) do
        [] -> message
        tail -> Enum.join([message, "Installer output:" | tail], "\n")
      end

    log_failure(failure_level, msg)
    {:error, msg}
  end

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
