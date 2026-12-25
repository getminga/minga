defmodule MingaEditor.UI.Picker.ProjectFileSignals do
  @moduledoc """
  The project-wide ranking signals Find file and `@` mention completion share: Find file's frecency scores and the Git status of each changed file.

  Both read the same owners, so a file ranks for the same reasons in both places.
  """

  alias Minga.Git

  @doc "Returns Find file's frecency score per project-relative path, read from the project that supplied the inventory."
  @spec frecency(GenServer.server()) :: %{String.t() => non_neg_integer()}
  def frecency(project) do
    Minga.Project.frecency_scores(project)
  catch
    :exit, _ -> %{}
  end

  @doc "Returns the Git status atom per project-relative path with uncommitted changes under `root`."
  @spec git_status(String.t()) :: %{String.t() => atom()}
  def git_status(root) when is_binary(root) do
    with {:ok, git_root} <- Git.root_for(root),
         repo_pid when is_pid(repo_pid) <- Git.lookup_repo(git_root) do
      snapshot = Git.Repo.status_snapshot(repo_pid)
      rebase_snapshot_entries(snapshot, root)
    else
      _ -> %{}
    end
  catch
    :exit, _ -> %{}
  end

  @spec rebase_snapshot_entries(Git.Repo.status_snapshot(), String.t()) :: %{String.t() => atom()}
  defp rebase_snapshot_entries(
         %{entries: entries, entry_base_path: base_path, git_root: git_root},
         root
       ) do
    base = Path.expand(base_path || git_root)
    canonical_base = canonical_path(base)
    expanded_root = Path.expand(root)
    canonical_root = canonical_path(expanded_root)

    Enum.reduce(entries, %{}, fn %{path: path, status: status}, acc ->
      case relative_to_project(path, base, canonical_base, expanded_root, canonical_root) do
        {:ok, rel_path} -> Map.put(acc, rel_path, status)
        :outside -> acc
      end
    end)
  end

  @spec relative_to_project(String.t(), String.t(), String.t(), String.t(), String.t()) ::
          {:ok, String.t()} | :outside
  defp relative_to_project(entry_path, base, canonical_base, expanded_root, canonical_root) do
    abs_entry = Path.expand(entry_path, base)
    canonical_entry = Path.expand(entry_path, canonical_base)

    cond do
      under_directory?(abs_entry, expanded_root) ->
        {:ok, Path.relative_to(abs_entry, expanded_root)}

      under_directory?(canonical_entry, canonical_root) ->
        {:ok, Path.relative_to(canonical_entry, canonical_root)}

      true ->
        :outside
    end
  end

  @spec under_directory?(String.t(), String.t()) :: boolean()
  defp under_directory?(path, dir) do
    prefix = if dir == "/", do: "/", else: dir <> "/"
    String.starts_with?(path, prefix)
  end

  @spec canonical_path(String.t()) :: String.t()
  defp canonical_path(path) do
    case Minga.Project.Root.canonical_path(path) do
      {:ok, canonical} -> canonical
      _error -> path
    end
  end
end
