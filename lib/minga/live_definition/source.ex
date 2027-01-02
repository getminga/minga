defmodule Minga.LiveDefinition.Source do
  @moduledoc "Reads an inert declaration and captures the exact files eligible for a review trial."

  alias Minga.Extension.SourceSnapshot
  alias Minga.LiveDefinition.Syntax
  alias Minga.Project.Root
  alias Minga.SecureFile

  @max_source_bytes 64 * 1024
  @max_manifest_bytes 8 * 1024
  @max_files 16
  @keys ~w(command description entry files kind modules)
  @enforce_keys [:path, :root, :command, :description, :files, :modules, :entry, :digest]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          path: String.t(),
          root: String.t(),
          command: String.t(),
          description: String.t(),
          files: [String.t()],
          modules: [String.t()],
          entry: Syntax.entry(),
          digest: binary()
        }
  @type receipt :: %{String.t() => binary()}
  @type frozen :: %{
          declaration: t(),
          bytes: [Syntax.source()],
          receipts: receipt(),
          revision: binary()
        }

  @doc "Reads a small JSON manifest and validates its paths without executing source."
  @spec read(String.t()) :: {:ok, t()} | {:error, term()}
  def read(path) do
    with {:ok, ^path} <- Root.canonical_path(path),
         {:ok, bytes} <- SecureFile.read_exact_path(path, @max_manifest_bytes),
         {:ok, data} <- JSON.decode(bytes) do
      decode(path, bytes, data)
    else
      {:ok, _canonical} -> {:error, :noncanonical_source_path}
      {:error, _reason} = error -> error
    end
  end

  @doc "Freezes every declared file, then verifies it against the current path and any save receipts."
  @spec freeze(t(), receipt() | :inspection) :: {:ok, frozen()} | {:error, term()}
  def freeze(%__MODULE__{} = declaration, expected \\ :inspection) do
    with {:ok, ^declaration} <- read(declaration.path),
         {:ok, snapshot} <- snapshot(declaration) do
      try do
        frozen(declaration, snapshot, expected)
      after
        SourceSnapshot.cleanup(snapshot)
      end
    else
      {:ok, %__MODULE__{}} -> {:error, :declaration_changed}
      {:error, _reason} = error -> error
    end
  end

  @doc "Checks the frozen source against the restricted syntax and its fixed entry and inventory."
  @spec eligible(frozen()) :: :ok | {:error, String.t()}
  def eligible(%{declaration: declaration, bytes: bytes}) do
    Syntax.validate(bytes, declaration.modules, declaration.entry)
  end

  @spec decode(String.t(), binary(), term()) :: {:ok, t()} | {:error, term()}
  defp decode(
         path,
         bytes,
         %{
           "kind" => "buffer_check",
           "command" => command,
           "description" => description,
           "files" => files,
           "modules" => modules,
           "entry" => [module, function, 1]
         } = manifest
       )
       when is_binary(command) and is_binary(description) and is_list(files) and is_list(modules) and
              is_binary(module) and is_binary(function) do
    root = Path.dirname(path)

    with :ok <- validate_manifest(manifest, files, modules, module),
         {:ok, files} <- exact_paths(files, root) do
      {:ok,
       %__MODULE__{
         path: path,
         root: root,
         command: command,
         description: description,
         files: Enum.sort(files),
         modules: Enum.sort(modules),
         entry: {module, function, 1},
         digest: digest(bytes)
       }}
    end
  end

  defp decode(_path, _bytes, _data), do: {:error, :invalid_declaration}

  defp validate_manifest(manifest, files, modules, entry_module) do
    cond do
      Enum.sort(Map.keys(manifest)) != @keys ->
        {:error, :invalid_declaration}

      not valid_labels?(manifest) ->
        {:error, :invalid_command_label}

      not valid_inventory?(modules, entry_module) ->
        {:error, :invalid_module_inventory}

      length(files) not in 1..@max_files or Enum.uniq(files) != files ->
        {:error, :invalid_source_inventory}

      true ->
        :ok
    end
  end

  defp valid_labels?(%{"command" => name, "description" => description}) do
    Regex.match?(~r/\A[a-z][a-z0-9_]{0,47}\z/, name) and
      byte_size(description) in 1..200 and
      not Regex.match?(~r/[\p{Cc}\p{Zl}\p{Zp}]/u, description)
  end

  defp valid_inventory?(modules, entry_module) do
    length(modules) in 1..@max_files and Enum.uniq(modules) == modules and entry_module in modules and
      Enum.all?(modules, &(is_binary(&1) and Syntax.reserved?(&1)))
  end

  defp exact_paths(files, root) do
    Enum.reduce_while(files, {:ok, []}, fn relative, {:ok, paths} ->
      case exact_path(relative, root) do
        {:ok, path} -> {:cont, {:ok, [path | paths]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp exact_path(relative, root) when is_binary(relative) do
    joined = Path.expand(relative, root)

    if Path.extname(relative) == ".ex" and Path.relative_to(joined, root) == relative and
         String.starts_with?(joined, root <> "/") and Root.canonical_path(joined) == {:ok, joined} do
      {:ok, joined}
    else
      {:error, {:invalid_source_path, relative}}
    end
  end

  defp exact_path(_relative, _root), do: {:error, :invalid_source_path}

  defp snapshot(declaration) do
    SourceSnapshot.create(declaration.root, declaration.files,
      max_source_files: @max_files,
      max_source_file_bytes: @max_source_bytes,
      max_source_total_bytes: @max_source_bytes,
      exact_paths: true
    )
  end

  defp frozen(declaration, snapshot, expected) do
    with {:ok, bytes} <- read_copies(declaration, snapshot),
         receipts = Map.new(bytes, fn {path, bytes} -> {path, digest(bytes)} end),
         :ok <- match_receipts(receipts, expected),
         :ok <- verify_originals(receipts),
         {:ok, ^declaration} <- read(declaration.path) do
      {:ok,
       %{
         declaration: declaration,
         bytes: bytes,
         receipts: receipts,
         revision: snapshot.fingerprint
       }}
    else
      {:ok, %__MODULE__{}} -> {:error, :declaration_changed}
      {:error, _reason} = error -> error
    end
  end

  defp read_copies(declaration, snapshot) do
    declaration.files
    |> Enum.zip(snapshot.files)
    |> Enum.reduce_while({:ok, []}, fn {path, private}, {:ok, sources} ->
      case SecureFile.read(private, @max_source_bytes) do
        {:ok, bytes} -> {:cont, {:ok, [{path, bytes} | sources]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp match_receipts(_frozen, :inspection), do: :ok
  defp match_receipts(frozen, frozen), do: :ok
  defp match_receipts(_frozen, _expected), do: {:error, :incomplete_or_changed_save}

  defp verify_originals(receipts) do
    Enum.reduce_while(receipts, :ok, fn {path, expected}, :ok ->
      case verify_original(path, expected) do
        :ok -> {:cont, :ok}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  defp verify_original(path, expected) do
    with {:ok, bytes} <- SecureFile.read_exact_path(path, @max_source_bytes) do
      if digest(bytes) == expected, do: :ok, else: {:error, {:source_changed, path}}
    end
  end

  @doc "Returns the identity recorded for the exact bytes of a completed write."
  @spec digest(binary()) :: binary()
  def digest(bytes), do: :crypto.hash(:sha256, bytes)
end
