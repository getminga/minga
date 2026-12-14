defmodule Mix.Tasks.Native.Build.Headless do
  @moduledoc """
  Builds native binaries required by the standalone headless release.

  The packaged headless release ships:

    - the Rust MCP stdio bridge (`minga-mcp`);
    - the Zig parser (`minga-parser`), hook runner (`minga-hook-runner`),
      demand-driven shell output reader (`minga-shell-output-reader`),
      language server guard (`minga-lsp-guard`), and PTY run helper (`minga-run`);
    - the macOS Apple inference helper (`minga-apple-inference`, on macOS).
  """

  use Mix.Task

  alias Mix.Tasks.Native.Build.Result

  @shortdoc "Builds native binaries for the standalone headless release"

  @impl Mix.Task
  @spec run([String.t()]) :: :ok
  def run(_args) do
    Result.raise_on_error(
      Mix.Tasks.Compile.MingaZig.run([]),
      "native headless build failed"
    )

    Result.raise_on_error(
      Mix.Tasks.Compile.MingaRustMcp.run([]),
      "Rust MCP bridge build failed"
    )

    Mix.Task.run("native.build.apple")
  end
end
