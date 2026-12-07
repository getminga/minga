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
  def git_status(root) do
    with {:ok, git_root} <- Git.root_for(root),
         repo_pid when is_pid(repo_pid) <- Git.lookup_repo(git_root) do
      Git.Repo.status(repo_pid)
      |> Enum.into(%{}, fn entry -> {entry.path, entry.status} end)
    else
      _ -> %{}
    end
  catch
    :exit, _ -> %{}
  end
end
