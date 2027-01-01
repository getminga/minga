defmodule Mix.Tasks.Native.Build.Support do
  @moduledoc """
  Builds native support binaries required by BEAM tests and GUI packaging.

  This builds the Rust tree-sitter parser (`minga-parser`) and the Rust POSIX helpers (`minga-hook-runner`, `minga-shell-output-reader`, `minga-lsp-guard`, `minga-run`, `minga-atomic-save`, `minga-read-file`, and `minga-prepare-image`). It is the explicit replacement for the old implicit native build hidden inside `mix compile`.
  """

  use Mix.Task

  @shortdoc "Builds native parser and helper support binaries"

  @impl Mix.Task
  @spec run([String.t()]) :: :ok
  def run(_args) do
    Mix.Tasks.Native.Build.Result.raise_on_error(
      Mix.Tasks.Compile.MingaRustParser.run([]),
      "Rust parser build failed"
    )

    Mix.Tasks.Native.Build.Result.raise_on_error(
      Mix.Tasks.Compile.MingaRustHelpers.run([]),
      "Rust POSIX helpers build failed"
    )

    Mix.Task.run("native.build.apple")
  end
end
