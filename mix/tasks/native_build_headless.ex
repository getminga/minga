defmodule Mix.Tasks.Native.Build.Headless do
  @moduledoc """
  Builds native binaries required by the standalone headless release.

  The packaged headless release ships:

    - the Rust MCP stdio bridge (`minga-mcp`);
    - the Rust POSIX helpers (`minga-hook-runner`, `minga-shell-output-reader`,
      `minga-lsp-guard`, `minga-run`, `minga-atomic-save`, `minga-read-file`, and `minga-prepare-image`);
    - the Rust tree-sitter parser (`minga-parser`);
    - the macOS Apple inference helper (`minga-apple-inference`, on macOS).
  """

  use Mix.Task

  alias Mix.Tasks.Native.Build.Result

  @shortdoc "Builds native binaries for the standalone headless release"

  @impl Mix.Task
  @spec run([String.t()]) :: :ok
  def run(_args) do
    Result.raise_on_error(
      Mix.Tasks.Compile.MingaRustParser.run([]),
      "native headless build failed"
    )

    Result.raise_on_error(
      Mix.Tasks.Compile.MingaRustHelpers.run([]),
      "Rust POSIX helpers build failed"
    )

    Result.raise_on_error(
      Mix.Tasks.Compile.MingaRustMcp.run([]),
      "Rust MCP bridge build failed"
    )

    Mix.Task.run("native.build.apple")
  end
end
