defmodule Minga.Extension.HexIsolatedInstall do
  @moduledoc """
  Installs Hex extensions in a disposable, Mix-project-free BEAM OS process.

  `Mix.install/2` changes the whole VM while it runs (the working directory, the Mix project stack, the applications it starts and stops), and it refuses to run inside a Mix project, which is how the development launcher (`bin/minga`) runs Minga. So Minga never runs it in its own VM: this module runs it in a standalone OS process with a dedicated install directory, and then appends the resulting dependency `ebin` directories to the host code path. `Minga.Extension.Instance.Source` then starts the declared application and adopts its modules through `Minga.Extension.ArtifactAdmission`.

  The child process boots with the host code path, so `use Minga.Extension` expands against the real host modules, and `minga_sdk` compiles no stub modules (its `mix.exs` detects the host). Protocol consolidation is disabled in the child because consolidated protocols would replace host modules.

  ## The admitted-build cache

  A build counts as installed once the per-dependency selector names a completed generation. The generation's `.minga-admitted.json` records its concrete `ebin` paths and resolved SDK requirements. `installed?/3` checks that selection, and `admit_cached/3` applies the same code-path admission checks as a fresh build before loading it without running Mix.

  The host never lets an installed dependency shadow a host module:

    * A dependency application the host already provides is skipped; the host copy wins. A declared extension application that the host already provides is an error.
    * Any other dependency `ebin` that contains a module the host can already load is an error, and no path is added.
    * Accepted paths are appended, not prepended, so host code always wins code-path lookup.
    * An accepted `ebin` must be a real directory under the install directory, with no symbolic link anywhere on its path.

  The install directory must be private to the current user. The child process does not inherit Minga's provider secrets (`MingaAgent.Credentials` key variables, `MINGA_GATEWAY_TOKEN`, the distribution cookie variables, and `ANTHROPIC_*`), and URL credentials are redacted from the installer output Minga reports.

  Each install builds in a new private generation. Its admission record is kept beside the concrete build, and a per-dependency selector switches to that generation only after a successful build. A failed build or selector write leaves the prior selection intact. A refused cache admission does not remove the shared selector, since another VM may have replaced it in the meantime.

  Code and dependency paths admitted into this VM stay on their original generation until the OS process exits. When a later install in the same VM resolves an application to a different version, the install fails and asks for a restart instead of loading a second copy. Old generations cannot be pruned while another VM may still load from them.
  """

  import Bitwise

  alias Minga.Extension.{DisposableBeam, Sdk}
  alias Minga.SecureFile

  @default_timeout 600_000
  @admitted_file ".minga-admitted.json"
  @max_report_bytes 256 * 1024
  @max_app_file_bytes 1024 * 1024
  @max_message_chars 8_000
  @max_symlink_depth 40
  @output_tail_lines 30
  @outside_install_dir "isolated Hex installer reported a path outside its install directory"

  @typep build :: %{ebins: [String.t()], sdk_requirements: map()}

  # Secrets Minga reads (MingaAgent.Credentials @env_vars and the Gateway token). Package
  # compile-time code runs in the child, so it must not see them.
  @secret_vars ~w(OPENAI_API_KEY GOOGLE_API_KEY OPENROUTER_API_KEY GROQ_API_KEY MISTRAL_API_KEY DEEPSEEK_API_KEY MINGA_GATEWAY_TOKEN MINGA_COOKIE RELEASE_COOKIE MINGA_LAUNCH_NONCE)
  @secret_prefixes ["ANTHROPIC_"]

  @typedoc "A Mix dependency tuple whose source is `hex:` or `path:`."
  @type dep :: {atom(), String.t(), [{:hex | :path, String.t()}]}

  @typedoc "Install options."
  @type option ::
          {:install_dir, String.t()}
          | {:force, boolean()}
          | {:stage_only, boolean()}
          | {:executable, String.t()}
          | {:timeout, pos_integer()}
          | {:owner_uid, non_neg_integer()}
          | {:on_output, (String.t() -> term())}

  @doc """
  Installs `deps` in a disposable OS process and appends their `ebin` directories to the host code path.

  `extension_apps` names the declared extension applications. Returns the appended `ebin` directories.

  The build counts as installed (`installed?/3`) only after it completed and, for an install, was admitted. A staged build (`:stage_only`) is recorded as soon as it completed without touching this VM, so the next start loads it before the first frame through `admit_cached/3`, which admits it then.

  Options: `:install_dir` (default `default_install_dir/0`), `:force`, `:stage_only` (build without touching the host code path), `:timeout`, `:owner_uid`, `:on_output` (called with each line the installer prints, credentials redacted) and `:executable` (the `erl` to start, for tests).
  """
  @spec install([dep()], [atom()], [option()]) :: {:ok, [String.t()]} | {:error, String.t()}
  def install(deps, extension_apps, opts \\ []) when is_list(deps) and is_list(extension_apps) do
    timeout = Keyword.get(opts, :timeout, @default_timeout)

    with {:ok, install_dir} <-
           make_install_dir(Keyword.get(opts, :install_dir, default_install_dir()), opts),
         {:ok, encoded_deps} <- encode_deps(deps),
         {:ok, generation} <- create_generation(install_dir) do
      result =
        with {:ok, build} <- run_child(encoded_deps, generation, opts, timeout),
             :ok <- generation_paths(build.ebins, project_dir(generation, deps)),
             {:ok, append} <- prepare_admission(build, install_dir, extension_apps, opts),
             :ok <- record_admitted(admitted_file(generation, deps), build),
             :ok <- select_generation(admitted_file(install_dir, deps), generation) do
          :ok = Code.append_paths(append, cache: false)
          {:ok, if(Keyword.get(opts, :stage_only, false), do: build.ebins, else: append)}
        end

      case result do
        {:ok, _} = admitted ->
          admitted

        {:error, _} = error ->
          _ = File.rm_rf(generation)
          error
      end
    end
  end

  @spec prepare_admission(build(), String.t(), [atom()], [option()]) ::
          {:ok, [String.t()]} | {:error, String.t()}
  defp prepare_admission(%{ebins: ebins}, install_dir, extension_apps, opts) do
    if Keyword.get(opts, :stage_only, false) do
      # A stage belongs to the next process, which has not loaded the current generation.
      {:ok, []}
    else
      admit_ebins(ebins, install_dir, extension_apps)
    end
  end

  @doc """
  Checks the resolved SDK dependency recorded for the currently selected isolated build.

  A successful `nil` means the selected package has no SDK constraint. Missing or mismatched
  build metadata and explicit invalid or incompatible constraints are errors.
  """
  @spec installed_sdk_requirement(atom()) :: {:ok, String.t() | nil} | {:error, String.t()}
  def installed_sdk_requirement(app) when is_atom(app) do
    name = Atom.to_string(app)

    with app_dir when is_list(app_dir) <- :code.lib_dir(app),
         dir = List.to_string(app_dir),
         [^name, "lib", _env, "_build" | project] <- dir |> Path.split() |> Enum.reverse(),
         ebin = Path.join(dir, "ebin"),
         record = Path.join(Enum.reverse([@admitted_file | project])),
         {:ok, %{ebins: ebins, sdk_requirements: requirements}} <- read_admitted(record),
         %{"ebin" => ^ebin, "version" => version, "requirement" => requirement} <-
           Map.get(requirements, name),
         ^version when is_binary(version) <- recorded_app_version(ebins, ebin, name) do
      check_installed_requirement(app, requirement)
    else
      _missing_or_mismatched ->
        {:error,
         "Hex extension :#{name} has no SDK metadata for the selected build; reinstall it and restart Minga"}
    end
  end

  @spec recorded_app_version([String.t()], String.t(), String.t()) :: String.t() | nil
  defp recorded_app_version(ebins, ebin, name) do
    if ebin in ebins, do: app_version(ebin, name)
  end

  @spec check_installed_requirement(atom(), term()) ::
          {:ok, String.t() | nil} | {:error, String.t()}
  defp check_installed_requirement(_app, nil), do: {:ok, nil}

  defp check_installed_requirement(app, requirement) when is_binary(requirement) do
    with :ok <- Sdk.check_requirement(app, requirement), do: {:ok, requirement}
  end

  defp check_installed_requirement(app, _invalid),
    do: {:error, "Hex extension :#{app} has invalid resolved minga_sdk metadata"}

  @doc """
  Whether the build of `deps` completed (and, for an install, was admitted), so the next start can load it without an install.

  It only reads files: the build's record must exist and name an `ebin` directory, still on disk, for every application in `apps`.
  """
  @spec installed?([dep()], [atom()], [option()]) :: boolean()
  def installed?(deps, apps, opts \\ []) do
    with {:ok, install_dir} <- existing_install_dir(opts),
         {:ok, %{ebins: ebins}, _generation} <- read_selection(install_dir, deps) do
      covers?(ebins, apps)
    else
      _other -> false
    end
  end

  @doc "Reads verified application versions from the completed generation selected for these deps without loading any code."
  @spec cached_versions([dep()], [atom()], [option()]) :: %{optional(atom()) => String.t()}
  def cached_versions(deps, apps, opts) do
    with {:ok, install_dir} <- existing_install_dir(opts),
         {:ok, %{ebins: ebins, sdk_requirements: requirements}, generation} <-
           read_selected_build(install_dir, deps) do
      project = project_dir(generation, deps)
      ebins = MapSet.new(ebins)

      for app <- apps,
          name = Atom.to_string(app),
          %{"ebin" => ebin, "version" => version} when is_binary(ebin) and is_binary(version) <-
            [Map.get(requirements, name)],
          MapSet.member?(ebins, ebin),
          generation_path?(ebin, project),
          version == cached_app_version(ebin, name),
          into: %{},
          do: {app, version}
    else
      _missing -> %{}
    end
  end

  @spec cached_app_version(String.t(), String.t()) :: String.t() | nil
  defp cached_app_version(ebin, name) do
    with {:ok, contents} <- SecureFile.read(Path.join(ebin, name <> ".app"), @max_app_file_bytes),
         chars when is_list(chars) <-
           :unicode.characters_to_list(contents, app_encoding(contents)),
         {:ok, tokens, _end_location} <- :erl_scan.string(chars),
         {:ok, term} <- :erl_parse.parse_term(tokens) do
      application_version(term, name)
    else
      _unreadable -> nil
    end
  end

  @spec app_encoding(binary()) :: :latin1 | :utf8
  defp app_encoding(contents) do
    case :epp.read_encoding_from_binary(contents) do
      :none -> :epp.default_encoding()
      encoding -> encoding
    end
  end

  @doc """
  Loads a cached build of `deps` without running Mix: the `ebin` directories its admitted-build record names go through `admit_ebins/3` again and are appended to the code path.

  Returns `:miss` when there is no usable selected build. A refusal is remembered only in this VM for the exact generation, so a retry can build again without deleting a concurrent install's selection.
  """
  @spec admit_cached([dep()], [atom()], [option()]) ::
          {:ok, [String.t()]} | :miss | {:error, String.t()}
  def admit_cached(deps, extension_apps, opts \\ []) do
    with {:ok, install_dir} <- existing_install_dir(opts),
         {:ok, %{ebins: ebins}, generation} <- read_selection(install_dir, deps),
         {:ok, ebins} <- covering(ebins, extension_apps) do
      case admit_ebins(ebins, install_dir, extension_apps) do
        {:ok, accepted} ->
          :ok = Code.append_paths(accepted, cache: false)
          {:ok, accepted}

        {:error, _reason} = refused ->
          :persistent_term.put(refused_key(admitted_file(install_dir, deps)), generation)
          refused
      end
    else
      _miss -> :miss
    end
  end

  @doc """
  The directory `Mix.install/2` builds `deps` in under `install_dir`: the MD5 of `{deps, config, system_env, consolidate_protocols}` under a folder for this Elixir and ERTS version, as Mix names it, with the options the child uses.
  """
  @spec project_dir(String.t(), [dep()]) :: String.t()
  def project_dir(install_dir, deps) do
    id =
      {deps, [], [], false}
      |> :erlang.term_to_binary()
      |> :erlang.md5()
      |> Base.url_encode64(padding: false)

    Path.join([install_dir, "ex-#{System.version()}-erl-#{:erlang.system_info(:version)}", id])
  end

  @spec admitted_file(String.t(), [dep()]) :: String.t()
  defp admitted_file(install_dir, deps),
    do: Path.join(project_dir(install_dir, deps), @admitted_file)

  @spec create_generation(String.t()) :: {:ok, String.t()} | {:error, String.t()}
  defp create_generation(install_dir) do
    root = Path.join(install_dir, "generations")
    generation = Path.join(root, unique_suffix())

    with :ok <- create_dir(root),
         {:ok, ^root} <- resolve_real_path(root, @max_symlink_depth),
         :ok <- File.mkdir(generation) do
      {:ok, generation}
    else
      {:ok, _different_root} ->
        {:error, "isolated Hex generations directory is a symbolic link"}

      {:error, reason} when is_atom(reason) ->
        {:error, "cannot create isolated Hex generation: #{:file.format_error(reason)}"}

      {:error, _message} = error ->
        error
    end
  end

  @spec generation_paths([String.t()], String.t()) :: :ok | {:error, String.t()}
  defp generation_paths(ebins, project) do
    if Enum.all?(ebins, &generation_path?(&1, project)),
      do: :ok,
      else: {:error, @outside_install_dir}
  end

  @spec generation_path?(String.t(), String.t()) :: boolean()
  defp generation_path?(ebin, project) do
    match?(["_build", _, "lib", _, "ebin"], ebin |> Path.relative_to(project) |> Path.split()) and
      real_directory(ebin) == :ok
  end

  @spec select_generation(String.t(), String.t()) :: :ok | {:error, String.t()}
  defp select_generation(selector, generation) do
    with :ok <- write_admission_record(selector, %{"generation" => Path.basename(generation)}) do
      _ = :persistent_term.erase(refused_key(selector))
      :ok
    end
  end

  @spec refused_key(String.t()) :: {module(), :refused_generation, String.t()}
  defp refused_key(selector), do: {__MODULE__, :refused_generation, selector}

  @spec read_selection(String.t(), [dep()]) :: {:ok, build(), String.t()} | :error
  defp read_selection(install_dir, deps) do
    with {:ok, %{ebins: ebins} = build, generation} <- read_selected_build(install_dir, deps),
         :ok <- generation_paths(ebins, project_dir(generation, deps)) do
      {:ok, build, generation}
    else
      _unusable -> :error
    end
  end

  @spec read_selected_build(String.t(), [dep()]) :: {:ok, build(), String.t()} | :error
  defp read_selected_build(install_dir, deps) do
    selector = admitted_file(install_dir, deps)

    with {:ok, binary} <- SecureFile.read(selector, @max_report_bytes),
         {:ok, %{"generation" => id}} when is_binary(id) <- JSON.decode(binary),
         {:ok, generation} <- selection_path(id, install_dir, selector),
         {:ok, ^generation} <- resolve_real_path(generation, @max_symlink_depth),
         {:ok, build} <- read_admitted(admitted_file(generation, deps)) do
      {:ok, build, generation}
    else
      _missing_or_retired -> :error
    end
  end

  @spec selection_path(String.t(), String.t(), String.t()) :: {:ok, String.t()} | :error
  defp selection_path(id, install_dir, selector) do
    if Regex.match?(~r/\A[A-Za-z0-9_-]{16}\z/, id) do
      generation = Path.join([install_dir, "generations", id])

      case :persistent_term.get(refused_key(selector), nil) do
        ^generation -> :error
        _unrefused -> {:ok, generation}
      end
    else
      :error
    end
  end

  @spec record_admitted(String.t(), build()) :: :ok | {:error, String.t()}
  defp record_admitted(admitted_file, %{ebins: ebins, sdk_requirements: requirements}) do
    write_admission_record(admitted_file, %{"ebins" => ebins, "sdk_requirements" => requirements})
  end

  # A reader sees a whole build record or selector, never a partially written one.
  @spec write_admission_record(String.t(), map()) :: :ok | {:error, String.t()}
  defp write_admission_record(path, payload) do
    temporary = path <> ".tmp-" <> unique_suffix()

    with :ok <- File.mkdir_p(Path.dirname(path)),
         :ok <- File.write(temporary, JSON.encode!(payload), [:binary, :exclusive]),
         :ok <- File.rename(temporary, path) do
      :ok
    else
      {:error, reason} ->
        _ = File.rm(temporary)
        {:error, "cannot save isolated Hex admission metadata: #{:file.format_error(reason)}"}
    end
  end

  @spec read_admitted(String.t()) :: {:ok, build()} | :error
  defp read_admitted(path) do
    with {:ok, binary} <- SecureFile.read(path, @max_report_bytes),
         {:ok, %{"ebins" => ebins, "sdk_requirements" => requirements}}
         when is_list(ebins) and is_map(requirements) <- JSON.decode(binary) do
      if Enum.all?(ebins, &is_binary/1),
        do: {:ok, %{ebins: ebins, sdk_requirements: requirements}},
        else: :error
    else
      _other -> :error
    end
  end

  @spec covering([String.t()], [atom()]) :: {:ok, [String.t()]} | :error
  defp covering(ebins, apps), do: if(covers?(ebins, apps), do: {:ok, ebins}, else: :error)

  @spec covers?([String.t()], [atom()]) :: boolean()
  defp covers?(ebins, apps) do
    Enum.all?(apps, fn app ->
      Enum.any?(
        ebins,
        &(Path.basename(Path.dirname(&1)) == Atom.to_string(app) and File.dir?(&1))
      )
    end)
  end

  # The install directory as the installer saw it (symbolic links resolved), without creating it.
  @spec existing_install_dir([option()]) :: {:ok, String.t()} | :error
  defp existing_install_dir(opts) do
    expanded = opts |> Keyword.get(:install_dir, default_install_dir()) |> Path.expand()

    if File.dir?(expanded), do: resolved(expanded), else: :error
  end

  @spec resolved(String.t()) :: {:ok, String.t()} | :error
  defp resolved(path) do
    case resolve_real_path(path, @max_symlink_depth) do
      {:ok, real} -> {:ok, real}
      {:error, _reason} -> :error
    end
  end

  @doc """
  Returns the `Port.open/2` `:env` entries that remove Minga's provider secrets from the installer process.

  The installer runs package compile-time code, so it must not inherit `MingaAgent.Credentials` key variables, `ANTHROPIC_*`, or `MINGA_GATEWAY_TOKEN`. Everything else, including `HEX_*`, `MIX_HOME`, `HOME`, `PATH`, and proxy variables, is inherited.
  """
  @spec child_env() :: [{charlist(), false}]
  def child_env do
    for {name, _value} <- System.get_env(),
        name in @secret_vars or String.starts_with?(name, @secret_prefixes),
        do: {String.to_charlist(name), false}
  end

  @doc "Returns the default install directory used for isolated Hex installs."
  @spec default_install_dir() :: String.t()
  def default_install_dir, do: Path.join(Minga.UserPaths.data_dir(), "hex_extension_installs")

  # ── Host side ───────────────────────────────────────────────────────────────

  # Mix builds under the working directory it changes into, and the OS reports that directory
  # with symlinks resolved (for example `/var` -> `/private/var` on macOS). Resolve the install
  # directory up front so the child's paths and the host's containment checks agree.
  @spec make_install_dir(String.t(), [option()]) :: {:ok, String.t()} | {:error, String.t()}
  defp make_install_dir(install_dir, opts) do
    expanded = Path.expand(install_dir)

    with :ok <- create_dir(expanded),
         {:ok, real} <- resolve_real_path(expanded, @max_symlink_depth),
         {:ok, uid} <- owner_uid(opts),
         :ok <- ensure_private_dir(real, uid) do
      {:ok, real}
    end
  end

  @spec create_dir(String.t()) :: :ok | {:error, String.t()}
  defp create_dir(path) do
    case File.mkdir_p(path) do
      :ok -> :ok
      {:error, reason} -> {:error, "cannot create #{path}: #{:file.format_error(reason)}"}
    end
  end

  @spec owner_uid([option()]) :: {:ok, non_neg_integer()} | {:error, String.t()}
  defp owner_uid(opts) do
    case Keyword.fetch(opts, :owner_uid) do
      {:ok, uid} -> {:ok, uid}
      :error -> current_uid()
    end
  end

  @spec current_uid() :: {:ok, non_neg_integer()} | {:error, String.t()}
  defp current_uid do
    case System.cmd("id", ["-u"], stderr_to_stdout: true) do
      {uid, 0} -> {:ok, uid |> String.trim() |> String.to_integer()}
      _other -> {:error, "cannot determine the current user for the Hex install directory"}
    end
  rescue
    _error -> {:error, "cannot determine the current user for the Hex install directory"}
  end

  # Other users must not be able to plant code the host will load.
  @spec ensure_private_dir(String.t(), non_neg_integer()) :: :ok | {:error, String.t()}
  defp ensure_private_dir(dir, uid) do
    _ = File.chmod(dir, 0o700)

    case File.lstat(dir) do
      {:ok, %File.Stat{type: :directory, uid: ^uid, mode: mode}} when (mode &&& 0o022) == 0 ->
        :ok

      {:ok, %File.Stat{type: :directory, uid: ^uid}} ->
        {:error, "Hex install directory #{dir} is group- or world-writable"}

      {:ok, %File.Stat{type: :directory}} ->
        {:error, "Hex install directory #{dir} is not owned by the current user"}

      _other ->
        {:error, "Hex install directory #{dir} is not a directory"}
    end
  end

  @spec resolve_real_path(String.t(), non_neg_integer()) ::
          {:ok, String.t()} | {:error, String.t()}
  defp resolve_real_path(path, 0), do: {:error, "too many symbolic links in #{path}"}

  defp resolve_real_path(path, depth) do
    path
    |> Path.split()
    |> Enum.reduce_while({:ok, "/"}, fn component, {:ok, resolved} ->
      resolve_component(resolved, component, depth)
    end)
  end

  @spec resolve_component(String.t(), String.t(), pos_integer()) ::
          {:cont, {:ok, String.t()}} | {:halt, {:error, String.t()}}
  defp resolve_component(resolved, component, depth) do
    candidate = Path.join(resolved, component)

    with {:ok, target} <- File.read_link(candidate),
         {:ok, real} <- resolve_real_path(Path.expand(target, resolved), depth - 1) do
      {:cont, {:ok, real}}
    else
      {:error, message} when is_binary(message) -> {:halt, {:error, message}}
      {:error, _not_a_link} -> {:cont, {:ok, candidate}}
    end
  end

  @spec encode_deps([dep()]) :: {:ok, [map()]} | {:error, String.t()}
  defp encode_deps(deps) do
    Enum.reduce_while(deps, {:ok, []}, fn dep, {:ok, acc} ->
      case encode_dep(dep) do
        {:ok, encoded} -> {:cont, {:ok, [encoded | acc]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, encoded} -> {:ok, Enum.reverse(encoded)}
      error -> error
    end
  end

  @spec encode_dep(term()) :: {:ok, map()} | {:error, String.t()}
  defp encode_dep({app, requirement, [{source, value}]})
       when is_atom(app) and is_binary(requirement) and source in [:hex, :path] and
              is_binary(value) do
    {:ok,
     %{
       "app" => Atom.to_string(app),
       "requirement" => requirement,
       "source" => Atom.to_string(source),
       "value" => value
     }}
  end

  defp encode_dep(dep), do: {:error, "unsupported Hex extension dependency: #{inspect(dep)}"}

  @spec run_child([map()], String.t(), [option()], pos_integer()) ::
          {:ok, build()} | {:error, String.t()}
  defp run_child(encoded_deps, install_dir, opts, timeout) do
    report_path = Path.join(install_dir, ".hex-install-report-#{unique_suffix()}.json")

    request = %{
      "deps" => encoded_deps,
      "install_dir" => install_dir,
      "force" => Keyword.get(opts, :force, false),
      "report_path" => report_path,
      "stream" => Keyword.has_key?(opts, :on_output)
    }

    # DisposableBeam hands over whole lines, so a credential is never split across two pieces that are redacted apart.
    run_opts =
      Keyword.take(opts, [:executable]) ++
        case Keyword.fetch(opts, :on_output) do
          {:ok, on_output} -> [on_line: &on_output.(redact_url_credentials(&1))]
          :error -> []
        end

    result =
      case DisposableBeam.run(:hex_installer, request, install_dir, timeout, run_opts) do
        :ok -> read_report(report_path)
        {:error, reason} -> {:error, run_error(reason)}
      end

    File.rm(report_path)
    result
  end

  # The reasons the installer can fail to run, in words that never carry a term from the port or the OS process: a
  # launch error can quote the command line, and nothing from it may reach the log, a card or *Messages*.
  @spec run_error(DisposableBeam.run_error()) :: String.t()
  defp run_error(:timeout), do: "isolated Hex installer timed out"
  defp run_error(:output_limit_exceeded), do: "isolated Hex installer output exceeded limit"
  defp run_error(:executable_unavailable), do: "isolated Hex installer could not find erl"
  defp run_error({:port_failed, _reason}), do: "isolated Hex installer could not start"
  defp run_error(:request_too_large), do: "isolated Hex installer request was too large"

  defp run_error({:exit_status, status}) when is_integer(status),
    do: "isolated Hex installer exited with status #{status}"

  defp run_error({:request_write_failed, reason}) when is_atom(reason),
    do: "isolated Hex installer could not write its request: #{:file.format_error(reason)}"

  @spec read_report(String.t()) :: {:ok, build()} | {:error, String.t()}
  defp read_report(path) do
    with {:ok, binary} <- SecureFile.read(path, @max_report_bytes),
         {:ok, report} <- JSON.decode(binary) do
      decode_report(report)
    else
      _other -> {:error, "isolated Hex installer returned no readable report"}
    end
  end

  @spec decode_report(term()) :: {:ok, build()} | {:error, String.t()}
  defp decode_report(%{"status" => "ok", "ebin_paths" => paths} = report) when is_list(paths) do
    requirements = Map.get(report, "sdk_requirements", %{})

    if Enum.all?(paths, &is_binary/1) and is_map(requirements),
      do: {:ok, %{ebins: paths, sdk_requirements: requirements}},
      else: {:error, "isolated Hex installer returned an invalid report"}
  end

  defp decode_report(%{"status" => "error", "message" => message}) when is_binary(message),
    do: {:error, redact_url_credentials(message)}

  defp decode_report(_report), do: {:error, "isolated Hex installer returned an invalid report"}

  @doc false
  @spec admit_ebins([String.t()], String.t(), [atom()]) ::
          {:ok, [String.t()]} | {:error, String.t()}
  def admit_ebins(ebins, install_dir, extension_apps) do
    declared = MapSet.new(extension_apps, &Atom.to_string/1)
    resident = MapSet.new(:code.get_path(), &List.to_string/1)

    ebins
    |> Enum.reduce_while({:ok, []}, fn ebin, {:ok, acc} ->
      case admit_ebin(ebin, install_dir, declared) do
        {:ok, :accept} -> {:cont, {:ok, [ebin | acc]}}
        {:ok, skipped} when skipped in [:host_provided, :already_resident] -> {:cont, {:ok, acc}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, accepted} ->
        {:ok,
         accepted |> Enum.reverse() |> Enum.uniq() |> Enum.reject(&MapSet.member?(resident, &1))}

      error ->
        error
    end
  end

  @spec admit_ebin(String.t(), String.t(), MapSet.t(String.t())) ::
          {:ok, :accept | :host_provided | :already_resident} | {:error, String.t()}
  defp admit_ebin(ebin, install_dir, declared) do
    with {:ok, app} <- ebin_application(ebin, install_dir),
         :ok <- real_directory(ebin) do
      admit_real_ebin(ebin, app, install_dir, declared)
    end
  end

  @spec admit_real_ebin(String.t(), String.t(), String.t(), MapSet.t(String.t())) ::
          {:ok, :accept | :host_provided | :already_resident} | {:error, String.t()}
  defp admit_real_ebin(ebin, app, install_dir, declared) do
    case previous_install(app, ebin, install_dir) do
      nil -> classify_ebin(ebin, app, install_dir, MapSet.member?(declared, app))
      previous -> compare_resident_version(app, previous, ebin)
    end
  end

  # An earlier isolated install in this VM already appended this application. Its modules may
  # be loaded and admitted, and admitted code stays resident, so removing the old path would
  # leave a mix of versions. The same version is already resident; another version needs a
  # fresh Minga process.
  @spec previous_install(String.t(), String.t(), String.t()) :: String.t() | nil
  defp previous_install(app, ebin, install_dir) do
    Enum.find_value(:code.get_path(), fn path ->
      path = List.to_string(path)

      if path != ebin and ebin_application(path, install_dir) == {:ok, app},
        do: path,
        else: nil
    end)
  end

  @spec compare_resident_version(String.t(), String.t(), String.t()) ::
          {:ok, :already_resident} | {:error, String.t()}
  defp compare_resident_version(app, previous, ebin) do
    case {app_version(previous, app), app_version(ebin, app)} do
      {same, same} when is_binary(same) ->
        {:ok, :already_resident}

      {old, new} ->
        {:error,
         "restart Minga to switch :#{app} from #{old || "an unknown version"} " <>
           "to #{new || "an unknown version"}"}
    end
  end

  @spec app_version(String.t(), String.t()) :: String.t() | nil
  defp app_version(ebin, app) do
    case :file.consult(String.to_charlist(Path.join(ebin, app <> ".app"))) do
      {:ok, [term]} ->
        application_version(term, app)

      _other ->
        nil
    end
  end

  @spec application_version(term(), String.t()) :: String.t() | nil
  defp application_version({:application, app, properties}, name)
       when is_atom(app) and is_list(properties) do
    if Atom.to_string(app) == name and Keyword.keyword?(properties) do
      properties |> Keyword.get(:vsn) |> version_string()
    end
  end

  defp application_version(_term, _name), do: nil

  @spec version_string(term()) :: String.t() | nil
  defp version_string(vsn) when is_list(vsn) do
    List.to_string(vsn)
  rescue
    ArgumentError -> nil
    UnicodeConversionError -> nil
  end

  defp version_string(_vsn), do: nil

  # The host copy of a shared dependency wins. A declared extension must come from the install.
  @spec classify_ebin(String.t(), String.t(), String.t(), boolean()) ::
          {:ok, :accept | :host_provided} | {:error, String.t()}
  defp classify_ebin(ebin, app, install_dir, declared?) do
    cond do
      not host_application?(app, install_dir) ->
        accept_without_host_modules(ebin, app, install_dir)

      declared? ->
        {:error, "Hex extension application :#{app} conflicts with a host application"}

      true ->
        {:ok, :host_provided}
    end
  end

  @spec accept_without_host_modules(String.t(), String.t(), String.t()) ::
          {:ok, :accept} | {:error, String.t()}
  defp accept_without_host_modules(ebin, app, install_dir) do
    with :ok <- no_host_modules(ebin, app, install_dir), do: {:ok, :accept}
  end

  @spec ebin_application(String.t(), String.t()) :: {:ok, String.t()} | {:error, String.t()}
  defp ebin_application(ebin, install_dir) do
    if Path.expand(ebin) == ebin and within?(ebin, install_dir) do
      ebin |> Path.relative_to(install_dir) |> Path.split() |> installed_application()
    else
      {:error, @outside_install_dir}
    end
  end

  @spec installed_application([String.t()]) :: {:ok, String.t()} | {:error, String.t()}
  defp installed_application(["generations", _generation | build]),
    do: installed_application(build)

  defp installed_application([_version, _hash, "_build", _env, "lib", app, "ebin"]),
    do: {:ok, app}

  defp installed_application(_segments), do: {:error, @outside_install_dir}

  # A planted symbolic link at any level (`_build`, `lib`, `lib/<app>`, `ebin`) could point
  # outside the install directory, so the resolved path must equal the reported one.
  @spec real_directory(String.t()) :: :ok | {:error, String.t()}
  defp real_directory(ebin) do
    with {:ok, ^ebin} <- resolve_real_path(ebin, @max_symlink_depth),
         {:ok, %File.Stat{type: :directory}} <- File.lstat(ebin) do
      :ok
    else
      _other ->
        {:error,
         "isolated Hex installer reported an ebin path that is not a real directory: #{ebin}"}
    end
  end

  # An application or module counts as host-provided when it resolves outside the isolated
  # install directory. Code appended by an earlier isolated install in this VM is not host code.
  @spec host_application?(String.t(), String.t()) :: boolean()
  defp host_application?(app, install_dir) do
    case existing_atom(app) do
      nil -> false
      atom -> host_lib_dir?(atom, :code.lib_dir(atom), install_dir)
    end
  end

  @spec host_lib_dir?(atom(), charlist() | {:error, term()}, String.t()) :: boolean()
  defp host_lib_dir?(_app, path, install_dir) when is_list(path),
    do: not within?(path, install_dir)

  defp host_lib_dir?(app, _not_found, _install_dir),
    do: List.keymember?(Application.loaded_applications(), app, 0)

  @spec no_host_modules(String.t(), String.t(), String.t()) :: :ok | {:error, String.t()}
  defp no_host_modules(ebin, app, install_dir) do
    conflict =
      ebin
      |> Path.join("*.beam")
      |> Path.wildcard()
      |> Enum.map(&Path.basename(&1, ".beam"))
      |> Enum.find(&host_module?(&1, install_dir))

    case conflict do
      nil -> :ok
      module -> {:error, "Hex dependency :#{app} would shadow host module #{module}"}
    end
  end

  @spec host_module?(String.t(), String.t()) :: boolean()
  defp host_module?(name, install_dir) do
    if Minga.LiveDefinition.Syntax.reserved?(name) do
      true
    else
      case :code.where_is_file(String.to_charlist(name <> ".beam")) do
        :non_existing -> loaded_host_module?(existing_atom(name), install_dir)
        path -> not within?(path, install_dir)
      end
    end
  end

  @spec loaded_host_module?(atom() | nil, String.t()) :: boolean()
  defp loaded_host_module?(nil, _install_dir), do: false

  defp loaded_host_module?(module, install_dir) do
    case :code.is_loaded(module) do
      false -> false
      {:file, path} when is_list(path) -> not within?(path, install_dir)
      {:file, _in_memory} -> true
    end
  end

  @spec within?(charlist() | String.t(), String.t()) :: boolean()
  defp within?(path, install_dir),
    do: String.starts_with?(Path.expand(to_string(path)), install_dir <> "/")

  @doc "Redacts userinfo credentials from URLs in installer output."
  @spec redact_url_credentials(String.t()) :: String.t()
  def redact_url_credentials(text) when is_binary(text),
    do: Regex.replace(~r{([A-Za-z][A-Za-z0-9+.\-]*://)[^\s/]*@}, text, "\\1[REDACTED]@")

  @spec existing_atom(String.t()) :: atom() | nil
  defp existing_atom(name) do
    String.to_existing_atom(name)
  rescue
    ArgumentError -> nil
  end

  @spec unique_suffix() :: String.t()
  defp unique_suffix do
    12
    |> :crypto.strong_rand_bytes()
    |> Base.url_encode64(padding: false)
  end

  # ── Child side ──────────────────────────────────────────────────────────────

  # Variables that would point the child's Mix at the developer's project or build.
  @project_env ~w(MIX_ENV MIX_TARGET MIX_EXS MIX_BUILD_PATH MIX_BUILD_ROOT MIX_DEPS_PATH MIX_LOCKFILE MIX_INSTALL_FORCE MIX_INSTALL_RESTORE_PROJECT_DIR)

  @doc """
  Runs one install request inside the disposable installer process and writes its JSON report.

  `Minga.Extension.DisposableBeam` calls this in the child; the host never calls it.
  """
  @spec run_disposable(map()) :: :ok
  def run_disposable(
        %{
          "deps" => deps,
          "install_dir" => install_dir,
          "force" => force,
          "report_path" => report_path
        } = request
      )
      when is_list(deps) and is_binary(install_dir) and is_boolean(force) and
             is_binary(report_path) do
    {:ok, capture} = open_child_capture(Map.get(request, "stream", false))
    capture_output(capture)

    report =
      try do
        install_in_child(deps, install_dir, force)
      rescue
        error -> {:error, Exception.message(error)}
      catch
        # Mix exits with {:shutdown, 1} after printing a dependency compile error.
        :exit, {:shutdown, _status} -> {:error, "Mix.install failed"}
        kind, reason -> {:error, Exception.format_banner(kind, reason)}
      end

    write_report(report_path, with_output_tail(report, capture))
  end

  def run_disposable(_request), do: :ok

  @spec install_in_child([map()], String.t(), boolean()) ::
          {:ok, build()} | {:error, String.t()}
  defp install_in_child(deps, install_dir, force) do
    Enum.each(@project_env, &System.delete_env/1)
    System.put_env("MIX_INSTALL_DIR", install_dir)
    {:ok, _applications} = Application.ensure_all_started(:elixir)

    before = MapSet.new(:code.get_path(), &List.to_string/1)

    deps = Enum.map(deps, &decode_dep/1)

    Mix.install(deps,
      force: force,
      consolidate_protocols: false,
      start_applications: false
    )

    project_dir = Mix.install_project_dir()

    ebins =
      for path <- :code.get_path(),
          path = List.to_string(path),
          not MapSet.member?(before, path),
          String.starts_with?(path, project_dir <> "/"),
          Path.basename(Path.dirname(path)) != "mix_install",
          do: path

    requirements = Mix.in_install_project(fn -> resolved_requirements(deps, ebins) end)
    {:ok, %{ebins: ebins, sdk_requirements: requirements}}
  end

  @spec resolved_requirements([dep()], [String.t()]) :: map()
  defp resolved_requirements(deps, ebins) do
    graph = Mix.Dep.cached()
    lock = Mix.Dep.Lock.read()

    Map.new(deps, fn {app, _constraint, [{source, package}]} ->
      name = Atom.to_string(app)
      dep = Enum.find(graph, &(&1.app == app))
      entry = resolved_package(dep, Map.get(lock, app), source, package, name, ebins)
      {name, entry}
    end)
  end

  @spec resolved_package(Mix.Dep.t() | nil, term(), :hex | :path, String.t(), String.t(), [
          String.t()
        ]) ::
          map() | nil
  defp resolved_package(%Mix.Dep{opts: opts} = dep, lock, source, package, name, ebins) do
    ebin = Path.join(Keyword.fetch!(opts, :build), "ebin")
    version = if ebin in ebins, do: app_version(ebin, name)

    if is_binary(version) and selected_source?(lock, source, package, version) do
      %{"ebin" => ebin, "version" => version, "requirement" => sdk_requirement(dep)}
    end
  end

  defp resolved_package(nil, _lock, _source, _package, _name, _ebins), do: nil

  @spec selected_source?(term(), :hex | :path, String.t(), String.t()) :: boolean()
  defp selected_source?(lock, :hex, package, version)
       when is_tuple(lock) and tuple_size(lock) >= 3 and elem(lock, 0) == :hex and
              elem(lock, 2) == version and is_atom(elem(lock, 1)),
       do: Atom.to_string(elem(lock, 1)) == package

  defp selected_source?(nil, :path, _path, _version), do: true
  defp selected_source?(_lock, _source, _package, _version), do: false

  @spec sdk_requirement(Mix.Dep.t()) :: String.t() | nil | false
  defp sdk_requirement(%Mix.Dep{deps: children} = dep) do
    case Enum.find(children, &(&1.app == :minga_sdk)) do
      %{requirement: value} when is_binary(value) -> value
      %{requirement: nil} -> nil
      %{} -> false
      nil -> declared_sdk_requirement(dep)
    end
  end

  # Authoring SDK dependencies are commonly limited to dev/test, so Mix prunes
  # them from the installed dependency graph. Read the selected project's
  # evaluated declarations inside the same disposable installer, not in the host.
  @spec declared_sdk_requirement(Mix.Dep.t()) :: String.t() | nil | false
  defp declared_sdk_requirement(%Mix.Dep{manager: :mix} = dep) do
    Mix.Dep.in_dependency(dep, fn _project ->
      sdk_requirement_from_declarations(Mix.Project.config()[:deps] || [])
    end)
  end

  defp declared_sdk_requirement(_dep), do: nil

  @spec sdk_requirement_from_declarations([term()]) :: String.t() | nil | false
  defp sdk_requirement_from_declarations(deps) do
    requirements =
      for entry <- deps,
          is_tuple(entry) and tuple_size(entry) >= 2 and elem(entry, 0) == :minga_sdk,
          uniq: true do
        case elem(entry, 1) do
          requirement when is_binary(requirement) -> requirement
          opts when is_list(opts) and tuple_size(entry) == 2 -> nil
          _invalid -> false
        end
      end

    case requirements do
      [] -> nil
      [requirement] -> requirement
      _ambiguous -> false
    end
  end

  # A streamed install also copies every write to the child's own stdout, which the host reads line by line.
  # `InstallOutput` answers `StringIO.contents/1` the same way, so the failure tail reads either device.
  @spec open_child_capture(boolean()) :: {:ok, pid()}
  defp open_child_capture(true) do
    stdout = Process.group_leader()
    Minga.Extension.InstallOutput.start_link(&IO.binwrite(stdout, &1))
  end

  defp open_child_capture(_buffered), do: StringIO.open("")

  # Mix and the compiler print errors to the group leader and to `:standard_error`. The child is
  # disposable, so it redirects both into a buffer and returns the tail with a failure.
  @spec capture_output(pid()) :: :ok
  defp capture_output(capture) do
    Process.group_leader(self(), capture)

    if Process.whereis(:standard_error) do
      Process.unregister(:standard_error)
    end

    Process.register(capture, :standard_error)
    :ok
  end

  @spec with_output_tail({:ok, build()} | {:error, String.t()}, pid()) ::
          {:ok, build()} | {:error, String.t()}
  defp with_output_tail({:ok, _build} = report, _capture), do: report

  defp with_output_tail({:error, message}, capture) do
    {_input, output} = StringIO.contents(capture)

    case output |> String.split("\n", trim: true) |> Enum.take(-@output_tail_lines) do
      [] -> {:error, message}
      tail -> {:error, Enum.join([message, "Installer output:" | tail], "\n")}
    end
  end

  @spec decode_dep(map()) :: dep()
  defp decode_dep(%{
         "app" => app,
         "requirement" => requirement,
         "source" => source,
         "value" => value
       })
       when source in ["hex", "path"] do
    # The child is disposable, so creating atoms for dependency names is safe here.
    {String.to_atom(app), requirement, [{String.to_atom(source), value}]}
  end

  @spec write_report(String.t(), {:ok, build()} | {:error, String.t()}) :: :ok
  defp write_report(path, {:ok, %{ebins: ebins, sdk_requirements: requirements}}),
    do:
      write_payload(path, %{
        "status" => "ok",
        "ebin_paths" => ebins,
        "sdk_requirements" => requirements
      })

  defp write_report(path, {:error, message}) do
    bounded =
      message
      |> String.replace_invalid()
      |> redact_url_credentials()
      |> String.trim()
      |> String.slice(0, @max_message_chars)

    write_payload(path, %{"status" => "error", "message" => bounded})
  end

  @spec write_payload(String.t(), map()) :: :ok
  defp write_payload(path, payload) do
    temporary = path <> ".worker-tmp"

    with :ok <- File.write(temporary, JSON.encode!(payload), [:binary, :exclusive]),
         :ok <- File.rename(temporary, path) do
      :ok
    else
      {:error, _reason} ->
        File.rm(temporary)
        :ok
    end
  end
end
