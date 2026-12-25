defmodule MingaEditor.FileTree.Refresh do
  @moduledoc """
  Typed, bounded filesystem rescan for one file-tree root.

  The expanded root is the scheduler resource identity. One scan may run while
  at most one follow-up waits; newer bursts coalesce into that queued request.
  Execution, coalescing, and application remain owned by this domain effect.
  """

  @behaviour MingaEditor.Effect

  alias Minga.Git.Repo, as: GitRepo
  alias Minga.Git.Repo.StatusSnapshot
  alias Minga.Project.FileTree
  alias Minga.Project.FileTree.GitStatus
  alias Minga.Project.Root
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.Effect.Policy
  alias MingaEditor.Effect.Request
  alias MingaEditor.FileTree.Freshness
  alias MingaEditor.FileTree.Refresh.FilesystemScanner
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.FileTree.Refresh, as: RefreshState

  @enforce_keys [:root, :tree, :events_registry, :scanner, :scanner_context]
  defstruct [
    :root,
    :tree,
    :events_registry,
    :scanner,
    :scanner_context,
    :previous_root,
    :selection_path,
    :creation,
    :watcher_backend,
    :watcher_context,
    :watch_owner,
    :git_watch_ref,
    synchronize_watchers?: true
  ]

  @typedoc "Scanner module input kept as data in the scheduler request."
  @type scanner_context :: term()

  @typedoc "Watch owner and generation reference for file-tree git repo discovery."
  @type watch :: {pid(), reference()}

  @type t :: %__MODULE__{
          root: String.t(),
          tree: FileTree.t(),
          events_registry: Minga.Events.registry(),
          scanner: module(),
          scanner_context: scanner_context(),
          previous_root: String.t() | nil,
          selection_path: String.t() | nil,
          creation: MingaEditor.State.FileTree.Refresh.creation() | nil,
          watcher_backend: module() | nil,
          watcher_context: term(),
          watch_owner: pid() | nil,
          git_watch_ref: reference() | nil,
          synchronize_watchers?: boolean()
        }

  @doc """
  Builds a coalescing request keyed by the expanded file-tree root.

  `reload: :all` (the default) rereads every visible directory, as a watcher or
  manual refresh needs. `reload: :requested` reads only the listings the tree
  reports through `FileTree.load_requests/1`, as an expand or reveal needs.
  """
  @spec request(FileTree.t(), Minga.Events.registry(), keyword(), RefreshState.t()) :: Request.t()
  def request(
        %FileTree{root: root} = tree,
        events_registry,
        opts \\ [],
        %RefreshState{} = retained \\ %RefreshState{}
      )
      when is_binary(root) do
    expanded_root = Path.expand(root)
    scanner = Keyword.get(opts, :scanner, FilesystemScanner)
    previous_root = retained.previous_root || Keyword.get(opts, :previous_root)
    reload = Keyword.get(opts, :reload, :all)

    effect = %__MODULE__{
      root: expanded_root,
      tree: scan_tree(tree, scanner, reload),
      events_registry: events_registry,
      scanner: scanner,
      scanner_context: Keyword.get(opts, :scanner_context),
      previous_root: expanded_optional_root(previous_root),
      selection_path: retained.selection_path || Keyword.get(opts, :selection_path),
      creation: retained.creation || Keyword.get(opts, :creation),
      watcher_backend: Keyword.get(opts, :watcher_backend),
      watcher_context: Keyword.get(opts, :watcher_context),
      watch_owner: Keyword.get(opts, :watch_owner),
      git_watch_ref: Keyword.get(opts, :git_watch_ref),
      synchronize_watchers?: Keyword.get(opts, :synchronize_watchers?, true)
    }

    Request.new(effect, {:file_tree_root, expanded_root}, Policy.coalescing(1))
  end

  @impl true
  @spec run(t()) :: {:ok, FileTree.t()} | {:error, term()}
  def run(%__MODULE__{} = effect) do
    case effect.scanner.scan(effect.tree, effect.scanner_context) do
      %FileTree{} = refreshed_tree ->
        refreshed_tree =
          refreshed_tree
          |> FileTree.select_path_or_keep(effect.selection_path)
          |> with_cached_git_status(effect.events_registry, refresh_watch(effect))

        {:ok, refreshed_tree}

      {:error, reason} ->
        {:error, reason}

      other ->
        {:error, {:invalid_refresh_result, other}}
    end
  end

  @spec scan_tree(FileTree.t(), module(), :all | :requested) :: FileTree.t()
  defp scan_tree(tree, FilesystemScanner, :all),
    do: tree |> FileTree.mark_all_stale() |> FileTree.invalidate_entries()

  defp scan_tree(tree, FilesystemScanner, :requested), do: FileTree.invalidate_entries(tree)
  defp scan_tree(tree, _scanner, _reload), do: tree

  @impl true
  @spec coalesce(t(), t()) :: t()
  def coalesce(%__MODULE__{previous_root: previous_root} = older, %__MODULE__{} = newer) do
    # The newer request replaces the queued one, so it must also read what the
    # queued one would have read.
    %{
      newer
      | previous_root: newer.previous_root || previous_root,
        tree: carry_stale(newer.tree, older.tree)
    }
  end

  @spec carry_stale(FileTree.t(), FileTree.t()) :: FileTree.t()
  defp carry_stale(%FileTree{root: root} = newer, %FileTree{root: root} = older),
    do: FileTree.carry_stale(newer, older)

  defp carry_stale(newer, _older), do: newer

  @impl true
  @spec apply(EditorState.t(), Outcome.t()) :: {EditorState.t(), Outcome.t()}
  def apply(%EditorState{} = state, %Outcome{} = outcome) do
    Freshness.apply_refresh_outcome(state, outcome)
  end

  @impl true
  @spec render?(Outcome.t()) :: boolean()
  def render?(%Outcome{}), do: false

  @doc "Adds cached git badges without performing a synchronous git status query."
  @spec with_cached_git_status(FileTree.t(), Minga.Events.registry(), watch() | nil) ::
          FileTree.t()
  def with_cached_git_status(%FileTree{} = tree, events_registry, watch \\ nil) do
    case cached_status_for_tree(tree.root) do
      {:ok,
       %StatusSnapshot{git_root: git_root, entry_base_path: entry_base_path, entries: entries}} ->
        scope_root = entry_base_path || git_root

        if Freshness.tree_snapshot_in_scope?(tree.root, git_root, scope_root) do
          status = GitStatus.from_entries(entries, scope_root, tree.root)
          FileTree.replace_git_status(tree, status)
        else
          ensure_repo_started(tree.root, events_registry, watch)
          tree
        end

      :not_tracked ->
        ensure_repo_started(tree.root, events_registry, watch)
        tree
    end
  catch
    :exit, _reason -> tree
  end

  @spec cached_status_for_tree(String.t()) ::
          {:ok, Minga.Git.Repo.status_snapshot()} | :not_tracked
  defp cached_status_for_tree(root) do
    case GitRepo.cached_status_for_path(root) do
      {:ok, _snapshot} = ok ->
        ok

      :not_tracked ->
        case Root.canonical_path(root) do
          {:ok, canonical_root} when canonical_root != root ->
            GitRepo.cached_status_for_path(canonical_root)

          _other ->
            :not_tracked
        end
    end
  end

  @spec refresh_watch(t()) :: watch() | nil
  defp refresh_watch(%__MODULE__{watch_owner: owner, git_watch_ref: ref})
       when is_pid(owner) and is_reference(ref),
       do: {owner, ref}

  defp refresh_watch(%__MODULE__{}), do: nil

  @spec ensure_repo_started(String.t(), Minga.Events.registry(), watch() | nil) :: :ok
  defp ensure_repo_started(root, events_registry, watch) when is_binary(root) do
    case Minga.Git.root_for(root) do
      {:ok, git_root} -> start_repo(git_root, root, events_registry, watch)
      :not_git -> :ok
    end
  catch
    :exit, reason ->
      Minga.Log.warning(
        :editor,
        "File tree git repo lookup failed for #{root}: #{inspect(reason)}"
      )

      :ok
  end

  @spec expanded_optional_root(String.t() | nil) :: String.t() | nil
  defp expanded_optional_root(nil), do: nil
  defp expanded_optional_root(root) when is_binary(root), do: Path.expand(root)

  @spec start_repo(String.t(), String.t(), Minga.Events.registry(), watch() | nil) :: :ok
  defp start_repo(git_root, root, events_registry, watch) do
    case GitRepo.ensure_started(git_root, root, events_registry) do
      {:ok, _pid} ->
        broadcast_file_tree_watch(watch, git_root, root, events_registry)

      {:error, {:already_started, _pid}} ->
        broadcast_file_tree_watch(watch, git_root, root, events_registry)

      # Minimal mode runs without the git services, so there is nothing to start and nothing to report.
      {:error, :git_services_not_running} ->
        :ok

      {:error, reason} ->
        Minga.Log.warning(
          :editor,
          "File tree git repo start failed for #{root}: #{inspect(reason)}"
        )
    end
  end

  @spec broadcast_file_tree_watch(
          watch() | nil,
          String.t(),
          String.t(),
          Minga.Events.registry()
        ) :: :ok
  defp broadcast_file_tree_watch({owner, ref}, git_root, root, events_registry)
       when is_pid(owner) and is_reference(ref) do
    Minga.Events.broadcast(
      :home_git_watched,
      %Minga.Events.HomeGitWatchedEvent{
        owner: owner,
        source: :file_tree,
        ref: ref,
        mode: :add,
        repos: [{git_root, root}]
      },
      events_registry
    )
  end

  defp broadcast_file_tree_watch(nil, _git_root, _root, _events_registry), do: :ok
end
