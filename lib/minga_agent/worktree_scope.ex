defmodule MingaAgent.WorktreeScope do
  @moduledoc """
  The registered worktrees visible to one project session. Each alternate view is pinned to its directory and Git metadata, so a removed checkout cannot be replaced by an unrelated folder at the same path.
  """

  alias MingaAgent.ProjectView
  alias Minga.Git
  alias Minga.Git.Metadata
  alias Minga.Project.Root

  @type t :: [ProjectView.t()]

  @typedoc "A conversation's selected checkout, or a removed selection that requires the user to choose again."
  @type selection :: {:selected | :reset, String.t()} | nil

  @doc "Encodes the conversation's working-root selection."
  @spec stored(selection()) :: map() | nil
  def stored(nil), do: nil
  def stored({kind, path}), do: %{"state" => Atom.to_string(kind), "path" => path}

  @doc "Reads a saved selection; membership is checked by the provider before use."
  @spec restored(term()) :: selection()
  def restored(%{"state" => "selected", "path" => path}) when is_binary(path),
    do: {:selected, path}

  def restored(%{"state" => "reset", "path" => path}) when is_binary(path), do: {:reset, path}
  def restored(_), do: nil

  @doc "Discovers alternate views from Git, not from names supplied by the model."
  @spec discover(ProjectView.t() | nil, module()) :: t()
  def discover(view, backend \\ Git.configured_backend())
  def discover(nil, _backend), do: []

  def discover(%ProjectView{project_root: root} = view, backend) do
    with :ok <- if(ProjectView.active?(view), do: :ok, else: :error),
         {:ok, origin} <- Root.canonical_path(root),
         {:ok, common, paths} <- Metadata.registered_worktrees(root, backend) do
      for path <- paths,
          path != origin,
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
