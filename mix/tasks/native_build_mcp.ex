defmodule Mix.Tasks.Native.Build.Mcp do
  @moduledoc """
  Builds the Rust MCP stdio bridge (`minga-mcp`).
  """

  use Mix.Task

  @shortdoc "Builds the Rust MCP stdio bridge (minga-mcp)"

  @impl Mix.Task
  @spec run([String.t()]) :: :ok
  def run(_args) do
    Mix.Tasks.Native.Build.Result.raise_on_error(
      Mix.Tasks.Compile.MingaRustMcp.run([]),
      "Rust MCP bridge build failed"
    )
  end
end
