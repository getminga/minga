defmodule Mix.Tasks.Swift.Harness do
  @moduledoc """
  Builds the headless Swift test harness for GUI protocol integration testing.

  ## Usage

      mix swift.harness
      mix swift.harness --release

  Builds the `MingaProtocol` SwiftPM package and links `macos/TestHarness/main.swift`,
  `macos/Sources/Protocol/ProtocolEventHandoff.swift`, and `macos/Sources/MainRunLoopAction.swift`
  into `priv/minga-test-harness`. Required before running
  `test/minga_editor/integration/gui_protocol_test.exs`.
  """

  use Mix.Task

  @shortdoc "Build the Swift GUI protocol test harness"

  @package_dir "macos/Packages/MingaProtocol"

  @generated_protocol_sources [
    "macos/Packages/MingaProtocol/Sources/MingaProtocol/ProtocolOpcodes.generated.swift",
    "macos/Packages/MingaProtocol/Sources/MingaProtocol/ProtocolConsumers.generated.swift",
    "macos/Packages/MingaProtocol/Sources/MingaProtocol/ProtocolCommandSize.generated.swift",
    "macos/Packages/MingaProtocol/Sources/MingaProtocol/ProtocolSemanticDecode.generated.swift"
  ]

  @harness_app_sources [
    "macos/Sources/MainRunLoopAction.swift",
    "macos/Sources/Protocol/ProtocolEventHandoff.swift",
    "macos/TestHarness/main.swift"
  ]

  @type status :: :ready | :missing | :stale

  @doc "Every Swift source compiled into the harness binary."
  @spec sources() :: [Path.t()]
  def sources do
    package_sources =
      [Path.join(@package_dir, "Package.swift") | @generated_protocol_sources] ++
        Enum.sort(Path.wildcard(Path.join(@package_dir, "Sources/MingaProtocol/*.swift")))

    Enum.uniq(package_sources) ++ @harness_app_sources
  end

  @doc """
  Reports whether the harness binary at `path` can be trusted by the test suite.

  `:stale` means a Swift source is newer than the binary, so protocol round-trip tests would fail on decode drift rather than on real regressions.
  """
  @spec status(Path.t()) :: status()
  def status(path), do: status(File.exists?(path), path)

  defp status(false, _path), do: :missing
  defp status(true, path), do: freshness(Mix.Utils.stale?(sources(), [path]))

  defp freshness(true), do: :stale
  defp freshness(false), do: :ready

  @impl Mix.Task
  @spec run(list()) :: :ok
  def run(args) do
    Mix.Task.run("protocol.gen", [])

    priv_dir = Path.join(Mix.Project.app_path(), "priv")
    File.mkdir_p!(priv_dir)
    output = Path.join(priv_dir, "minga-test-harness")

    build_with_toolchains(
      System.find_executable("swift"),
      System.find_executable("swiftc"),
      args,
      output
    )
  end

  @spec build_with_toolchains(nil | String.t(), nil | String.t(), [String.t()], String.t()) ::
          :ok
  defp build_with_toolchains(nil, _swiftc, _args, _output) do
    Mix.shell().info("swift not found; skipping Swift test harness build")
    :ok
  end

  defp build_with_toolchains(_swift, nil, _args, _output) do
    Mix.shell().info("swiftc not found; skipping Swift test harness build")
    :ok
  end

  defp build_with_toolchains(swift, swiftc, args, output) do
    Mix.shell().info("Building Swift test harness...")

    config_args = swift_config_args(args)

    case System.cmd(
           swift,
           ["build", "--package-path", @package_dir, "--product", "MingaProtocol"] ++ config_args,
           stderr_to_stdout: true
         ) do
      {_build_output, 0} ->
        :ok

      {error_output, code} ->
        Mix.raise("swift build failed (exit #{code}):\n#{error_output}")
    end

    bin_path = show_bin_path!(swift, config_args)
    modules_candidate = Path.join(bin_path, "Modules")
    modules_dir = if File.dir?(modules_candidate), do: modules_candidate, else: bin_path

    compiler_args =
      [
        "-package-name",
        "Minga",
        "-I",
        modules_dir,
        "-L",
        bin_path,
        "-lMingaProtocol",
        "-Xlinker",
        "-rpath",
        "-Xlinker",
        bin_path
      ] ++ @harness_app_sources ++ optimization_args(args) ++ ["-o", output]

    swiftc
    |> System.cmd(compiler_args, stderr_to_stdout: true)
    |> handle_swiftc_result(output)
  end

  @spec show_bin_path!(String.t(), [String.t()]) :: String.t()
  defp show_bin_path!(swift, config_args) do
    case System.cmd(
           swift,
           ["build", "--package-path", @package_dir] ++ config_args ++ ["--show-bin-path"],
           stderr_to_stdout: true
         ) do
      {bin_output, 0} ->
        String.trim(bin_output)

      {error_output, code} ->
        Mix.raise("swift build --show-bin-path failed (exit #{code}):\n#{error_output}")
    end
  end

  @spec swift_config_args([String.t()]) :: [String.t()]
  defp swift_config_args(args) do
    if "--release" in args, do: ["-c", "release"], else: []
  end

  @spec optimization_args([String.t()]) :: [String.t()]
  defp optimization_args(args) do
    if "--release" in args, do: ["-O"], else: []
  end

  @spec handle_swiftc_result({String.t(), non_neg_integer()}, String.t()) :: :ok
  defp handle_swiftc_result({_output, 0}, output) do
    Mix.shell().info("Swift test harness built: #{output}")
    :ok
  end

  defp handle_swiftc_result({error_output, code}, _output) do
    Mix.raise("swiftc failed (exit #{code}):\n#{error_output}")
  end
end
