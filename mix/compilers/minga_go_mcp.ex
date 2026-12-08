defmodule Mix.Tasks.Compile.MingaGoMcp do
  @moduledoc """
  Custom Mix compiler that builds the lightweight Go MCP stdio bridge (`minga-mcp`).

  The binary is built from `go/mcp/cmd/minga-mcp` and copied to `priv/minga-mcp`
  for source launches and release packaging.
  """

  use Mix.Task.Compiler

  @module_dir "go"
  @source_dir "go/mcp"
  @priv_dir "priv"
  @build_dir "mcp/bin"
  @binary_name "minga-mcp"
  @source_extensions ~w(.go .mod .sum)
  @build_env Mix.env()
  @build_flags if @build_env == :prod, do: ["-trimpath", "-ldflags=-s -w"], else: []

  @impl true
  @spec run(keyword()) :: {:ok, []} | {:error, []}
  def run(_opts) do
    cond do
      not File.dir?(@source_dir) ->
        {:ok, []}

      go_executable() == nil ->
        maybe_skip_missing_go()

      true ->
        output = Path.join(@priv_dir, @binary_name)

        if @build_env == :prod or needs_rebuild?(output) do
          compile()
        else
          {:ok, []}
        end
    end
  end

  @spec maybe_skip_missing_go() :: {:ok, []} | {:error, []}
  defp maybe_skip_missing_go do
    if go_required?() do
      Mix.shell().error("Go MCP bridge requested, but the `go` executable was not found in PATH")

      {:error, []}
    else
      Mix.shell().info("Skipping Go MCP bridge: `go` executable not found")
      {:ok, []}
    end
  end

  @spec go_required?() :: boolean()
  defp go_required? do
    System.get_env("MINGA_GO_MCP_REQUIRED") == "1" or not skip_default_go_build?()
  end

  @spec skip_default_go_build?() :: boolean()
  defp skip_default_go_build? do
    System.get_env("MINGA_SKIP_GO_MCP_BUILD") == "1" or
      System.get_env("MINGA_SKIP_GO_TUI_BUILD") == "1"
  end

  @spec go_executable() :: String.t() | nil
  defp go_executable, do: System.find_executable("go")

  @spec needs_rebuild?(String.t()) :: boolean()
  defp needs_rebuild?(output) do
    case File.stat(output, time: :posix) do
      {:ok, %{mtime: output_mtime}} -> any_source_newer?(output_mtime)
      {:error, _reason} -> true
    end
  end

  @spec any_source_newer?(integer()) :: boolean()
  defp any_source_newer?(output_mtime) do
    Enum.any?(source_files(), fn source ->
      case File.stat(source, time: :posix) do
        {:ok, %{mtime: source_mtime}} -> source_mtime > output_mtime
        {:error, _reason} -> true
      end
    end)
  end

  @spec source_files() :: [String.t()]
  defp source_files do
    ["go/go.mod", "go/go.sum"] ++
      for path <- Path.wildcard(Path.join(@source_dir, "**/*")),
          Path.extname(path) in @source_extensions,
          do: path
  end

  @spec compile() :: {:ok, []} | {:error, []}
  defp compile do
    Mix.shell().info("Compiling Go MCP bridge...")
    File.mkdir_p!(Path.join(@module_dir, @build_dir))

    case System.cmd(
           "go",
           ["build"] ++
             @build_flags ++
             ["-o", Path.join(@build_dir, @binary_name), "./mcp/cmd/minga-mcp"],
           cd: @module_dir,
           stderr_to_stdout: true
         ) do
      {_output, 0} ->
        copy_to_priv()
        {:ok, []}

      {output, _code} ->
        Mix.shell().error("Go MCP bridge compilation failed:\n#{output}")
        {:error, []}
    end
  end

  @spec copy_to_priv() :: :ok
  defp copy_to_priv do
    src = Path.join([@module_dir, @build_dir, @binary_name])
    dest = Path.join(@priv_dir, @binary_name)
    File.mkdir_p!(@priv_dir)
    File.cp!(src, dest)
    File.chmod!(dest, 0o755)
    Mix.shell().info("Copied #{@binary_name} to #{dest}")
    :ok
  end

  @impl true
  @spec manifests() :: [String.t()]
  def manifests, do: []

  @impl true
  @spec clean() :: :ok
  def clean do
    File.rm_rf!(Path.join(@module_dir, @build_dir))
    :ok
  end
end
