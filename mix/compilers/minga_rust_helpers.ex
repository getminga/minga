defmodule Mix.Tasks.Compile.MingaRustHelpers do
  @moduledoc """
  Custom Mix compiler that builds the standalone Rust POSIX helper binaries (`minga-helpers`).

  Builds `minga-hook-runner`, `minga-run`, `minga-shell-output-reader`, `minga-lsp-guard`,
  `minga-atomic-save`, `minga-read-file`, and `minga-prepare-image` from `rust/minga-helpers` with `cargo build --locked --release -p minga-helpers`, copies them atomically into `priv/`, sets executable permissions, and ad-hoc signs them on macOS.
  """

  use Mix.Task.Compiler

  @rust_dir "rust"
  @source_dir "rust/minga-helpers"
  @priv_dir "priv"
  @package_name "minga-helpers"
  @binary_names ~w(minga-hook-runner minga-run minga-shell-output-reader minga-lsp-guard minga-atomic-save minga-read-file minga-prepare-image)
  @source_extensions ~w(.rs .toml)
  @build_env Mix.env()

  @impl true
  @spec run(keyword()) :: {:ok, []} | {:error, []}
  def run(_opts) do
    cond do
      not File.dir?(@source_dir) ->
        {:ok, []}

      cargo_executable() == nil ->
        Mix.shell().error(
          "Rust POSIX helpers requested, but the `cargo` executable was not found in PATH"
        )

        {:error, []}

      true ->
        if @build_env == :prod or any_needs_rebuild?() do
          compile()
        else
          {:ok, []}
        end
    end
  end

  @spec cargo_executable() :: String.t() | nil
  defp cargo_executable, do: System.find_executable("cargo")

  @spec any_needs_rebuild?() :: boolean()
  defp any_needs_rebuild? do
    sources = source_files()
    Enum.any?(@binary_names, &needs_rebuild?(Path.join(@priv_dir, &1), sources))
  end

  @spec needs_rebuild?(String.t(), [String.t()]) :: boolean()
  defp needs_rebuild?(output, sources) do
    case File.stat(output, time: :posix) do
      {:ok, %{mtime: output_mtime}} -> any_source_newer?(output_mtime, sources)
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
    ["rust/Cargo.toml", "rust/Cargo.lock", "rust/rust-toolchain.toml"] ++
      for path <- Path.wildcard(Path.join(@source_dir, "**/*")),
          Path.extname(path) in @source_extensions,
          do: path
  end

  @spec compile() :: {:ok, []} | {:error, []}
  defp compile do
    Mix.shell().info("Compiling Rust POSIX helpers...")

    case System.cmd(
           "cargo",
           ["build", "--locked", "--release", "-p", @package_name],
           cd: @rust_dir,
           stderr_to_stdout: true
         ) do
      {_output, 0} ->
        Enum.each(@binary_names, &copy_to_priv/1)
        {:ok, []}

      {output, _code} ->
        Mix.shell().error("Rust POSIX helpers compilation failed:\n#{output}")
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

  @spec copy_to_priv(String.t()) :: :ok
  defp copy_to_priv(binary_name) do
    src = Path.join([target_dir(), "release", binary_name])
    dest = Path.join(@priv_dir, binary_name)
    File.mkdir_p!(@priv_dir)

    temporary = "#{dest}.#{System.pid()}-#{System.unique_integer([:positive])}.tmp"

    try do
      File.cp!(src, temporary)
      File.chmod!(temporary, 0o755)
      codesign_if_macos(temporary, binary_name)
      File.rename!(temporary, dest)
      Mix.shell().info("Copied #{binary_name} to #{dest}")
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
    Enum.each(@binary_names, &File.rm(Path.join(@priv_dir, &1)))
    :ok
  end
end
