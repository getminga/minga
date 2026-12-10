defmodule Mix.Tasks.Swift.Build do
  @moduledoc """
  Builds the development macOS Swift frontend with `xcodebuild` (Debug by default).

  ## Usage

      mix swift.build

  Additional arguments are passed directly to `xcodebuild`, so use `mix swift.build -- -project macos/Minga.xcodeproj -scheme Minga -configuration Release build` when you need a custom build.
  Run `scripts/test_macos_unit` for native tests through the dedicated `MingaUnitTests` scheme and AppKit host.

  Local builds outside CI enable Xcode's content-addressed compilation cache at `${XDG_CACHE_HOME:-$HOME/.cache}/minga/xcode-cas` (override or disable with `MINGA_XCODE_CAS_DIR`, cap size with `MINGA_XCODE_CAS_LIMIT`), disable the compiler index store, and cap `-jobs` to the Mac's performance core count (`MINGA_XCODEBUILD_JOBS` overrides or disables the cap).
  """

  use Mix.Task

  @shortdoc "Build the macOS Swift frontend"

  @default_cas_limit "4G"
  @falsy_values MapSet.new(["", "0", "false", "no", "off"])
  @unlimited_job_values MapSet.new(["", "0", "auto", "unlimited", "off"])
  @query_flags MapSet.new([
                 "-version",
                 "-showBuildSettings",
                 "-list",
                 "-showsdks",
                 "-showdestinations"
               ])

  @impl Mix.Task
  @spec run([String.t()]) :: :ok
  def run(args) do
    Mix.Task.run("protocol.gen", [])

    System.find_executable("xcodebuild")
    |> run_with_xcodebuild(args)
  end

  @doc false
  @spec build_xcodebuild_args([String.t()], map(), keyword()) :: [String.t()]
  def build_xcodebuild_args(args, env \\ System.get_env(), opts \\ []) do
    base = base_xcodebuild_args(args)

    if query_invocation?(base) do
      base
    else
      extra =
        index_setting(base) ++
          job_limit_args(base, env, opts) ++
          cas_settings(base, env, opts)

      base ++ extra
    end
  end

  @spec run_with_xcodebuild(nil | String.t(), [String.t()]) :: :ok
  defp run_with_xcodebuild(nil, _args) do
    Mix.shell().info("xcodebuild not found; skipping Swift build")
    :ok
  end

  defp run_with_xcodebuild(xcodebuild, args) do
    xcodebuild
    |> System.cmd(build_xcodebuild_args(args), stderr_to_stdout: true)
    |> handle_xcodebuild_result()
  end

  @spec base_xcodebuild_args([String.t()]) :: [String.t()]
  defp base_xcodebuild_args([]),
    do: [
      "-project",
      "macos/Minga.xcodeproj",
      "-scheme",
      "Minga",
      "-configuration",
      "Debug",
      "-derivedDataPath",
      "macos/DerivedData",
      "build"
    ]

  defp base_xcodebuild_args(["--" | args]), do: args
  defp base_xcodebuild_args(args), do: args

  @spec query_invocation?([String.t()]) :: boolean()
  defp query_invocation?(args) do
    Enum.any?(args, &MapSet.member?(@query_flags, &1))
  end

  @spec index_setting([String.t()]) :: [String.t()]
  defp index_setting(args) do
    if Enum.any?(args, &String.starts_with?(&1, "COMPILER_INDEX_STORE_ENABLE=")) do
      []
    else
      ["COMPILER_INDEX_STORE_ENABLE=NO"]
    end
  end

  @spec job_limit_args([String.t()], map(), keyword()) :: [String.t()]
  defp job_limit_args(args, env, opts) do
    if "-jobs" in args do
      []
    else
      resolve_job_limit(env, opts)
    end
  end

  @spec resolve_job_limit(map(), keyword()) :: [String.t()]
  defp resolve_job_limit(env, opts) do
    case Map.fetch(env, "MINGA_XCODEBUILD_JOBS") do
      {:ok, raw} -> parse_explicit_jobs(String.trim(raw))
      :error -> default_job_limit(env, opts)
    end
  end

  @spec parse_explicit_jobs(String.t()) :: [String.t()]
  defp parse_explicit_jobs(raw) do
    if MapSet.member?(@unlimited_job_values, String.downcase(raw)) do
      []
    else
      case Integer.parse(raw) do
        {jobs, ""} when jobs > 0 ->
          ["-jobs", Integer.to_string(jobs)]

        _ ->
          Mix.raise(
            "MINGA_XCODEBUILD_JOBS must be a positive integer or 'auto', got #{inspect(raw)}"
          )
      end
    end
  end

  @spec default_job_limit(map(), keyword()) :: [String.t()]
  defp default_job_limit(env, opts) do
    if ci_env?(env) or not darwin?(opts) do
      []
    else
      perf_cores =
        Keyword.get_lazy(opts, :perf_cores, fn -> sysctl_int("hw.perflevel0.physicalcpu") end)

      total_cores = Keyword.get_lazy(opts, :total_cores, fn -> sysctl_int("hw.ncpu") end)

      if is_integer(perf_cores) and is_integer(total_cores) and perf_cores > 0 and
           perf_cores < total_cores do
        ["-jobs", Integer.to_string(perf_cores)]
      else
        []
      end
    end
  end

  @spec cas_settings([String.t()], map(), keyword()) :: [String.t()]
  defp cas_settings(args, env, opts) do
    already_set =
      Enum.any?(args, fn arg ->
        String.starts_with?(arg, "COMPILATION_CACHE_ENABLE_CACHING=") or
          String.starts_with?(arg, "COMPILATION_CACHE_CAS_PATH=")
      end)

    if already_set do
      []
    else
      resolve_cas_settings(env, opts)
    end
  end

  @spec resolve_cas_settings(map(), keyword()) :: [String.t()]
  defp resolve_cas_settings(env, opts) do
    case resolve_cas_dir(env) do
      nil ->
        []

      cas_dir ->
        if Keyword.get(opts, :create_dir, true) do
          File.mkdir_p!(cas_dir)
        end

        limit =
          case env |> Map.get("MINGA_XCODE_CAS_LIMIT", "") |> String.trim() do
            "" -> @default_cas_limit
            value -> value
          end

        [
          "COMPILATION_CACHE_ENABLE_CACHING=YES",
          "COMPILATION_CACHE_CAS_PATH=#{cas_dir}",
          "COMPILATION_CACHE_KEEP_CAS_DIRECTORY=YES",
          "COMPILATION_CACHE_LIMIT_SIZE=#{limit}"
        ]
    end
  end

  @spec resolve_cas_dir(map()) :: String.t() | nil
  defp resolve_cas_dir(env) do
    case Map.fetch(env, "MINGA_XCODE_CAS_DIR") do
      {:ok, raw} ->
        trimmed = String.trim(raw)

        if MapSet.member?(@falsy_values, String.downcase(trimmed)),
          do: nil,
          else: Path.expand(trimmed)

      :error ->
        xcconfig = env |> Map.get("XCODE_XCCONFIG_FILE", "") |> String.trim()

        if xcconfig != "" or ci_env?(env) do
          nil
        else
          default_cas_dir(env)
        end
    end
  end

  @spec default_cas_dir(map()) :: String.t()
  defp default_cas_dir(env) do
    cache_root =
      case env |> Map.get("XDG_CACHE_HOME", "") |> String.trim() do
        "" -> Path.expand("~/.cache")
        dir -> Path.expand(dir)
      end

    Path.join([cache_root, "minga", "xcode-cas"])
  end

  @spec ci_env?(map()) :: boolean()
  defp ci_env?(env) do
    case Map.fetch(env, "CI") do
      {:ok, value} ->
        not MapSet.member?(@falsy_values, value |> String.trim() |> String.downcase())

      :error ->
        false
    end
  end

  @spec darwin?(keyword()) :: boolean()
  defp darwin?(opts) do
    case Keyword.fetch(opts, :os_type) do
      {:ok, {:unix, :darwin}} -> true
      {:ok, _} -> false
      :error -> :os.type() == {:unix, :darwin}
    end
  end

  @spec sysctl_int(String.t()) :: pos_integer() | nil
  defp sysctl_int(name) do
    with sysctl when is_binary(sysctl) <- System.find_executable("sysctl"),
         {output, 0} <- System.cmd(sysctl, ["-n", name], stderr_to_stdout: true),
         {value, ""} when value > 0 <- Integer.parse(String.trim(output)) do
      value
    else
      _ -> nil
    end
  end

  @spec handle_xcodebuild_result({String.t(), non_neg_integer()}) :: :ok
  defp handle_xcodebuild_result({_output, 0}) do
    Mix.shell().info("Swift frontend built successfully")
    :ok
  end

  defp handle_xcodebuild_result({output, code}) do
    Mix.raise("xcodebuild failed (exit #{code}):\n#{output}")
  end
end
