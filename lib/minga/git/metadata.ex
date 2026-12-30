defmodule Minga.Git.Metadata do
  @moduledoc "Resolves the physical file and metadata paths used by Git."

  alias Minga.Git
  alias Minga.Project.Root

  @doc "Resolves a worktree's `.git` directory or its `gitdir` pointer file."
  @spec directory(String.t()) :: String.t()
  def directory(root) do
    dot_git = Path.join(root, ".git")

    with {:ok, %File.Stat{type: :regular, size: size}} when size <= 4_096 <- File.stat(dot_git),
         {:ok, "gitdir: " <> path} <- File.read(dot_git),
         relative when relative != "" <- String.trim(path) do
      Path.expand(relative, root)
    else
      _not_linked -> dot_git
    end
  end

  @doc "Resolves a checkout's existing common Git directory without running Git."
  @spec common_directory(String.t()) :: {:ok, String.t()} | {:error, term()}
  def common_directory(root) do
    with {:ok, directory} <- checkout_directory(root) do
      common_from(directory)
    end
  end

  @doc "Lists canonical registered checkouts whose metadata belongs to this repository."
  @spec registered_worktrees(String.t(), module()) :: {:ok, String.t(), [String.t()]} | :error
  def registered_worktrees(root, backend \\ Git.configured_backend()) do
    with {:ok, origin} <- Root.canonical_path(root),
         {:ok, common} <- common_directory(origin),
         :ok <- if(worktree_member?(origin, common), do: :ok, else: :error),
         paths <- Git.worktrees(root, backend),
         :ok <- if(origin in paths, do: :ok, else: :error) do
      verified =
        for path <- paths,
            {:ok, ^path} <- [Root.canonical_path(path)],
            worktree_member?(path, common),
            do: path

      {:ok, common, verified}
    else
      _unavailable -> :error
    end
  end

  @doc "Verifies that a checkout's metadata belongs to the specified common directory."
  @spec worktree_member?(String.t(), String.t()) :: boolean()
  def worktree_member?(root, common) do
    dot_git = Path.join(root, ".git")

    case File.lstat(dot_git) do
      {:ok, %File.Stat{type: :directory}} ->
        Root.canonical_path(dot_git) == {:ok, common}

      {:ok, %File.Stat{type: :regular}} ->
        linked_member?(root, dot_git, common)

      _ ->
        false
    end
  end

  @spec linked_member?(String.t(), String.t(), String.t()) :: boolean()
  defp linked_member?(root, dot_git, common) do
    with {:ok, directory} <- checkout_directory(root),
         {:ok, ^common} <- common_from(directory),
         {:ok, backlink} <- read_path_file(Path.join(directory, "gitdir"), directory),
         {:ok, canonical_backlink} <- Root.canonical_path(backlink) do
      Path.dirname(directory) == Path.join(common, "worktrees") and
        canonical_backlink == dot_git
    else
      _ -> false
    end
  end

  @spec checkout_directory(String.t()) :: {:ok, String.t()} | {:error, term()}
  defp checkout_directory(root) do
    dot_git = Path.join(root, ".git")

    case File.lstat(dot_git) do
      {:ok, %File.Stat{type: :directory}} ->
        canonical_directory(dot_git)

      {:ok, %File.Stat{type: :regular}} ->
        with {:ok, "gitdir: " <> pointer} <- read_small_file(dot_git),
             path when path != "" <- String.trim(pointer) do
          canonical_directory(Path.expand(path, root))
        else
          _ -> {:error, :invalid_git_metadata}
        end

      _ ->
        {:error, :invalid_git_metadata}
    end
  end

  @spec common_from(String.t()) :: {:ok, String.t()} | {:error, term()}
  defp common_from(directory) do
    case read_path_file(Path.join(directory, "commondir"), directory) do
      {:ok, path} -> canonical_directory(path)
      {:error, :enoent} -> {:ok, directory}
      {:error, _} = error -> error
    end
  end

  @spec read_path_file(String.t(), String.t()) :: {:ok, String.t()} | {:error, term()}
  defp read_path_file(file, base) do
    with {:ok, bytes} <- read_small_file(file) do
      case String.trim(bytes) do
        "" -> {:error, :invalid_git_metadata}
        path -> {:ok, Path.expand(path, base)}
      end
    end
  end

  @spec read_small_file(String.t()) :: {:ok, binary()} | {:error, term()}
  defp read_small_file(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :regular, size: size}} when size <= 4_096 -> File.read(path)
      {:error, _} = error -> error
      _ -> {:error, :invalid_git_metadata}
    end
  end

  @spec canonical_directory(String.t()) :: {:ok, String.t()} | {:error, term()}
  defp canonical_directory(path) do
    with {:ok, resolved} <- Root.canonical_path(path) do
      if File.dir?(resolved), do: {:ok, resolved}, else: {:error, :invalid_git_metadata}
    end
  end

  @doc "Checks requested and resolved mutation paths against the checkout's Git metadata."
  @spec protected_paths?(String.t(), [String.t()]) :: boolean()
  def protected_paths?(root, paths) do
    root =
      case Root.canonical_path(root) do
        {:ok, canonical} -> canonical
        {:error, _} -> Path.expand(root)
      end

    metadata =
      root
      |> containing_git_directory()
      |> metadata_paths()
      |> Enum.flat_map(fn path ->
        case Root.canonical_path(path, allow_missing: true) do
          {:ok, canonical} -> [String.downcase(path), String.downcase(canonical)]
          {:error, _} -> [String.downcase(path)]
        end
      end)

    Enum.any?(paths, fn path ->
      path = path |> Path.expand() |> String.downcase()
      ".git" in Path.split(path) or Enum.any?(metadata, &inside?(path, &1))
    end)
  end

  @spec containing_git_directory(String.t()) :: String.t() | nil
  defp containing_git_directory(root) do
    case File.lstat(Path.join(root, ".git")) do
      {:error, :enoent} when root == "/" -> nil
      {:error, :enoent} -> containing_git_directory(Path.dirname(root))
      _ -> directory(root)
    end
  end

  @spec metadata_paths(String.t() | nil) :: [String.t()]
  defp metadata_paths(nil), do: []
  defp metadata_paths(directory), do: [directory | common_paths(directory)]

  @spec common_paths(String.t()) :: [String.t()]
  defp common_paths(directory) do
    case read_path_file(Path.join(directory, "commondir"), directory) do
      {:ok, path} -> [path]
      _ -> []
    end
  end

  @spec inside?(String.t(), String.t()) :: boolean()
  defp inside?(_path, "/"), do: true
  defp inside?(path, root), do: path == root or String.starts_with?(path, root <> "/")

  @doc "Resolves a regular file or a missing file under a resolvable parent."
  @spec file_target(String.t()) :: String.t() | nil
  def file_target(path) do
    case Root.canonical_path(path) do
      {:ok, target} ->
        if File.regular?(target), do: target

      {:error, :enoent} ->
        # A dangling link is not a missing file at the same path.
        path = Path.expand(path)

        with {:error, :enoent} <- File.lstat(path),
             {:ok, parent} <- Root.canonical_path(Path.dirname(path)) do
          Path.join(parent, Path.basename(path))
        else
          _ -> nil
        end

      {:error, _reason} ->
        nil
    end
  end
end
