defmodule Mix.Tasks.Compile.MingaRustMcp do
  @moduledoc """
  Custom Mix compiler that builds the lightweight Rust MCP stdio bridge (`minga-mcp`).

  The binary is built from `rust/minga-mcp` with `cargo build --locked --release -p minga-mcp`
  and installed to `priv/minga-mcp` for source launches and release packaging.
  """

  use Mix.Task.Compiler

  @rust_dir "rust"
  @source_dir "rust/minga-mcp"
  @priv_dir "priv"
  @binary_name "minga-mcp"
  @source_extensions ~w(.rs .toml)
  @build_env Mix.env()

  @impl true
  @spec run(keyword()) :: {:ok, []} | {:error, []}
  def run(_opts) do
    cond do
      not File.dir?(@source_dir) ->
        {:ok, []}

      cargo_executable() == nil ->
        maybe_skip_missing_cargo()

      true ->
        output = Path.join(@priv_dir, @binary_name)

        if @build_env == :prod or needs_rebuild?(output) do
          compile()
        else
          {:ok, []}
        end
    end
  end

  @spec maybe_skip_missing_cargo() :: {:ok, []} | {:error, []}
  defp maybe_skip_missing_cargo do
    if cargo_required?() do
      Mix.shell().error(
        "Rust MCP bridge requested, but the `cargo` executable was not found in PATH"
      )

      {:error, []}
    else
      Mix.shell().info("Skipping Rust MCP bridge: `cargo` executable not found")
      {:ok, []}
    end
  end

  @spec cargo_required?() :: boolean()
  defp cargo_required? do
    System.get_env("MINGA_RUST_MCP_REQUIRED") == "1" or not skip_default_mcp_build?()
  end

  @spec skip_default_mcp_build?() :: boolean()
  defp skip_default_mcp_build? do
    System.get_env("MINGA_SKIP_RUST_MCP_BUILD") == "1" or
      System.get_env("MINGA_SKIP_MCP_BUILD") == "1"
  end

  @spec cargo_executable() :: String.t() | nil
  defp cargo_executable, do: System.find_executable("cargo")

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
    ~w(rust/Cargo.toml rust/Cargo.lock rust/rust-toolchain.toml lib/mcp/version lib/minga_editor/mcp/bridge.json) ++
      for path <- Path.wildcard(Path.join(@source_dir, "**/*")),
          Path.extname(path) in @source_extensions,
          do: path
  end

  @spec compile() :: {:ok, []} | {:error, []}
  defp compile do
    Mix.shell().info("Compiling Rust MCP bridge...")

    case System.cmd(
           "cargo",
           ["build", "--locked", "--release", "-p", @binary_name],
           cd: @rust_dir,
           stderr_to_stdout: true
         ) do
      {_output, 0} ->
        copy_to_priv()
        {:ok, []}

      {output, _code} ->
        Mix.shell().error("Rust MCP bridge compilation failed:\n#{output}")
        {:error, []}
    end
  end

  @spec target_dir() :: String.t()
  defp target_dir do
    case System.get_env("CARGO_TARGET_DIR") do
      dir when is_binary(dir) and dir != "" -> Path.expand(dir)
      _ -> Path.join(@rust_dir, "target")
    end
  end

  @spec copy_to_priv() :: :ok
  defp copy_to_priv do
    src = Path.join([target_dir(), "release", @binary_name])
    dest = Path.join(@priv_dir, @binary_name)
    File.mkdir_p!(@priv_dir)

    temporary = "#{dest}.#{System.pid()}-#{System.unique_integer([:positive])}.tmp"

    try do
      File.cp!(src, temporary)
      File.chmod!(temporary, 0o755)
      File.rename!(temporary, dest)
      Mix.shell().info("Copied #{@binary_name} to #{dest}")
    after
      File.rm(temporary)
    end

    :ok
  end

  @impl true
  @spec manifests() :: [String.t()]
  def manifests, do: []

  @impl true
  @spec clean() :: :ok
  def clean do
    File.rm(Path.join(@priv_dir, @binary_name))
    :ok
  end
end
