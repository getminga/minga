defmodule Mix.Tasks.Compile.MingaRustParser do
  @moduledoc """
  Custom Mix compiler that builds the native tree-sitter parser binary (`minga-parser`) from Rust.

  Builds `minga-parser` from `rust/minga-parser` with `cargo build --locked --release -p minga-parser`, copies it atomically into `priv/minga-parser`, sets executable permissions, and ad-hoc signs it on macOS.
  """

  use Mix.Task.Compiler

  @rust_dir "rust"
  @source_dirs ~w(rust/minga-parser rust/minga-parser-core rust/minga-treesitter-sys)
  @priv_dir "priv"
  @package_name "minga-parser"
  @binary_name "minga-parser"
  @source_extensions ~w(.rs .toml .c .h)
  @build_env Mix.env()

  @impl true
  @spec run(keyword()) :: {:ok, []} | {:error, []}
  def run(_opts) do
    cond do
      not File.dir?("rust/minga-parser") ->
        {:ok, []}

      cargo_executable() == nil ->
        Mix.shell().error(
          "Rust parser requested, but the `cargo` executable was not found in PATH"
        )

        {:error, []}

      true ->
        if @build_env == :prod or needs_rebuild?() do
          compile()
        else
          {:ok, []}
        end
    end
  end

  @spec cargo_executable() :: String.t() | nil
  defp cargo_executable, do: System.find_executable("cargo")

  @spec needs_rebuild?() :: boolean()
  defp needs_rebuild? do
    output = Path.join(@priv_dir, @binary_name)

    case File.stat(output, time: :posix) do
      {:ok, %{mtime: output_mtime}} -> any_source_newer?(output_mtime, source_files())
      {:error, _reason} -> true
    end
  end

  @spec any_source_newer?(integer(), [String.t()]) :: boolean()
  defp any_source_newer?(output_mtime, sources) do
    Enum.any?(sources, fn source ->
      case File.stat(source, time: :posix) do
        {:ok, %{mtime: source_mtime}} -> source_mtime > output_mtime
        {:error, _reason} -> true
      end
    end)
  end

  @spec source_files() :: [String.t()]
  defp source_files do
    rust_sources =
      for dir <- @source_dirs,
          path <- Path.wildcard(Path.join(dir, "**/*")),
          Path.extname(path) in @source_extensions,
          do: path

    query_sources = Path.wildcard("priv/queries/**/*.scm")

    [
      "rust/Cargo.toml",
      "rust/Cargo.lock",
      "rust/rust-toolchain.toml",
      "config/language_aliases.json",
      "mix/compilers/minga_rust_parser.ex"
    ] ++ rust_sources ++ query_sources
  end

  @spec compile() :: {:ok, []} | {:error, []}
  defp compile do
    Mix.shell().info("Compiling Rust tree-sitter parser...")

    case System.cmd(
           "cargo",
           ["build", "--locked", "--release", "-p", @package_name],
           cd: @rust_dir,
           stderr_to_stdout: true
         ) do
      {_output, 0} ->
        copy_to_priv()
        {:ok, []}

      {output, _code} ->
        Mix.shell().error("Rust parser compilation failed:\n#{output}")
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
      codesign_if_macos(temporary, @binary_name)
      File.rename!(temporary, dest)
      Mix.shell().info("Copied #{@binary_name} to #{dest}")
    after
      File.rm(temporary)
    end

    :ok
  end

  @spec codesign_if_macos(String.t(), String.t()) :: :ok
  defp codesign_if_macos(path, identifier) do
    case :os.type() do
      {:unix, :darwin} ->
        case System.cmd("codesign", ["--force", "--sign", "-", "--identifier", identifier, path],
               stderr_to_stdout: true
             ) do
          {_output, 0} -> :ok
          {output, _code} -> Mix.raise("codesign failed for #{path}:\n#{output}")
        end

      _ ->
        :ok
    end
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
