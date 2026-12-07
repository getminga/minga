defmodule MingaAgent.WorktreeScope do
  @moduledoc """
  The registered worktrees visible to one project session. Each alternate view is pinned to its directory and Git metadata, so a removed checkout cannot be replaced by an unrelated folder at the same path.
  """

  alias MingaAgent.ProjectView
  alias Minga.Project.Root
  alias Minga.Git.Metadata

  @type t :: [ProjectView.t()]

  @doc "Discovers alternate views from Git, not from names supplied by the model."
  @spec discover(ProjectView.t() | nil, module()) :: t()
  def discover(view, backend \\ Minga.Git)
  def discover(nil, _backend), do: []

  def discover(%ProjectView{project_root: root} = view, backend) do
    with :ok <- if(ProjectView.active?(view), do: :ok, else: :error),
         {:ok, origin} <- Root.canonical_path(root),
         {:ok, common} <- Metadata.common_directory(origin),
         :ok <- if(Metadata.worktree_member?(origin, common), do: :ok, else: :error),
         paths <- backend.worktrees(root),
         :ok <- if(origin in paths, do: :ok, else: :error) do
      for path <- paths,
          path != origin,
          {:ok, ^path} <- [Root.canonical_path(path)],
          {:ok, sibling} <- [ProjectView.worktree(path, common)],
          do: sibling
    else
      _unavailable -> []
    end
  end

  @doc "Selects the most specific registered worktree containing an absolute path."
  @spec containing(t(), String.t()) :: ProjectView.t() | nil
  def containing(views, path) do
    Enum.reduce(views, nil, fn %{project_root: root} = view, best ->
      if inside?(path, root) and (is_nil(best) or byte_size(root) > byte_size(best.project_root)),
        do: view,
        else: best
    end)
  end

  @doc "Tests lexical containment before following any symlinks."
  @spec inside?(String.t(), String.t()) :: boolean()
  def inside?(_path, "/"), do: true
  def inside?(path, root), do: path == root or String.starts_with?(path, root <> "/")
end
