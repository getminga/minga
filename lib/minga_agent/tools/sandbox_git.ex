defmodule MingaAgent.Tools.SandboxGit do
  @moduledoc """
  Works out which parts of a workspace's Git data a sandboxed command may change, and which it must never change.

  Git runs code from a repository: hooks, and settings in `config` such as `core.fsmonitor` or `core.sshCommand`. A command that could rewrite them would be planting something the user's own, unconfined Git runs later. So `.git/hooks` and `.git/config` stay read-only, and so do `commondir`, `gitdir` and `config.worktree` (Git follows `commondir` to find config and hooks in any Git directory), in the repository itself, its linked worktrees' directories, every submodule and every nested repository inside the workspace, whether or not they exist. `.git` itself is pinned (a mount point, so it cannot be renamed or replaced), because `mv .git .git.old && mkdir -p .git/hooks` would otherwise walk around the protection.

  The layout comes from `git rev-parse`, run by Minga outside the sandbox, and not from reading `.git` in the workspace, which a confined command can rewrite. A `.git` file saying `gitdir: /` must never turn into write access to `/`. The answer is cached per workspace until `.git` changes, and rejected when it names `/`, the home directory or any ancestor of the workspace as the common directory, or when a linked worktree's directory does not point back at this workspace. A rejected or missing answer only ever removes access: the protected paths are still derived from what is on disk, because protecting too much is safe.

  For a linked worktree the objects and refs live in the main repository, so committing needs write access there. Only what Git writes is granted: `objects`, `refs`, `logs`, `packed-refs` and this worktree's own `worktrees/<name>` directory.

  Everything here reads the filesystem and runs `git`; it never starts a confined process.
  """

  alias MingaAgent.Tools.SandboxPolicy

  @type layout :: %{
          pinned: [String.t()],
          protected: [String.t()],
          rw_binds: [{String.t(), String.t()}]
        }

  @typep repository :: %{git_dir: String.t(), common_dir: String.t()}

  # What `git commit` writes in a repository it does not live in. `hooks` and `config` stay read-only.
  @common_writable ~w(objects refs logs packed-refs)

  # What Git reads from any Git directory to decide where its configuration comes from.
  @redirects ~w(commondir gitdir config.worktree)

  # Like Claude Code's runtime, the nested scan skips only `node_modules`, is limited in depth rather than in entries,
  # so a command cannot fill the tree to push a repository out of it, and is given ten seconds.
  @skipped_dirs ~w(node_modules)
  @scan_depth 3
  @scan_timeout_ms 10_000
  @cache :minga_sandbox_git_layouts
  @modules_depth 4

  @doc """
  Returns the pinned paths, the paths to keep read-only, and the extra writable binds for `workspace`.

  `home` (canonical, or `nil`) is refused as a common directory. `names` are the file and directory names that are write-protected wherever they appear in the nested scan.
  """
  @spec layout(String.t(), String.t() | nil, [String.t()], keyword()) :: layout()
  def layout(workspace, home, names, opts \\ []) when is_binary(workspace) do
    own = own_layout(workspace, repository(workspace, home))
    nested = scan(workspace, names, Keyword.get(opts, :scan_timeout_ms, @scan_timeout_ms))

    %{
      pinned: Enum.uniq(own.pinned ++ nested.pinned),
      protected: Enum.uniq(own.protected ++ nested.protected),
      rw_binds: own.rw_binds
    }
  end

  @doc "The layout of a workspace nobody can write: nothing to pin, protect or grant, because every path in it is already read-only."
  @spec empty() :: layout()
  def empty, do: %{pinned: [], protected: [], rw_binds: []}

  @doc "Forgets the cached answer for `workspace`. For tests."
  @spec forget(String.t()) :: :ok
  def forget(workspace) do
    if cache?(), do: :ets.delete(@cache, workspace)
    :ok
  end

  @doc "Creates the table that holds discovered layouts, owned by the calling process. Without it every call asks Git again."
  @spec create_cache() :: :ok
  def create_cache do
    unless cache?(), do: :ets.new(@cache, [:named_table, :public, :set])
    :ok
  end

  @spec cache?() :: boolean()
  defp cache?, do: :ets.whereis(@cache) != :undefined

  # ── The workspace's own repository ───────────────────────────────────────

  @spec own_layout(String.t(), {:ok, repository()} | :none) :: layout()
  defp own_layout(workspace, repository) do
    dot_git = Path.join(workspace, ".git")

    case {repository, git_entry(dot_git)} do
      {{:ok, %{common_dir: common, git_dir: git_dir}}, _entry} ->
        if inside?(common, workspace),
          do: in_workspace_layout(dot_git, common, git_dir),
          else: linked_layout(dot_git, common, git_dir)

      {:none, :dir} ->
        in_workspace_layout(dot_git, dot_git, dot_git)

      {:none, :file} ->
        %{pinned: [], protected: [dot_git], rw_binds: []}

      {:none, :none} ->
        %{pinned: [], protected: [], rw_binds: []}
    end
  end

  @spec in_workspace_layout(String.t(), String.t(), String.t()) :: layout()
  defp in_workspace_layout(dot_git, common, _git_dir) do
    modules = modules(common)

    %{
      pinned: [dot_git | modules.pinned],
      protected: git_dir_protected(common) ++ modules.protected,
      rw_binds: []
    }
  end

  @spec linked_layout(String.t(), String.t(), String.t()) :: layout()
  defp linked_layout(dot_git, common, git_dir) do
    modules = modules(git_dir)

    writable =
      for name <- @common_writable,
          path = Path.join(common, name),
          File.exists?(path),
          do: {path, path}

    %{
      pinned: modules.pinned,
      protected:
        [dot_git, Path.join(common, "hooks"), Path.join(common, "config")] ++
          redirects(git_dir) ++ modules.protected,
      rw_binds: Enum.concat(writable, [{git_dir, git_dir}])
    }
  end

  # Hooks, config and the redirect files of a Git directory and of the linked worktrees registered in it.
  @spec git_dir_protected(String.t()) :: [String.t()]
  defp git_dir_protected(git_dir) do
    worktrees = Path.join(git_dir, "worktrees")

    registered =
      case File.ls(worktrees) do
        {:ok, names} -> Enum.map(names, &Path.join(worktrees, &1))
        {:error, _reason} -> []
      end

    [Path.join(git_dir, "hooks"), Path.join(git_dir, "config")] ++
      Enum.flat_map([git_dir | Enum.filter(registered, &File.dir?/1)], &redirects/1)
  end

  @spec redirects(String.t()) :: [String.t()]
  defp redirects(git_dir), do: Enum.map(@redirects, &Path.join(git_dir, &1))

  @spec git_entry(String.t()) :: :dir | :file | :none
  defp git_entry(dot_git) do
    case File.lstat(dot_git) do
      {:ok, %File.Stat{type: :directory}} -> :dir
      {:ok, %File.Stat{type: :regular}} -> :file
      {:ok, %File.Stat{type: :symlink}} -> if File.dir?(dot_git), do: :dir, else: :file
      _missing -> :none
    end
  end

  # ── Trusted discovery ─────────────────────────────────────────────────────

  @spec repository(String.t(), String.t() | nil) :: {:ok, repository()} | :none
  defp repository(workspace, home) do
    # Without a `.git` entry here there is no repository of its own to ask about, so Git is not started.
    case File.lstat(Path.join(workspace, ".git"), time: :posix) do
      {:ok, %File.Stat{inode: inode, mtime: mtime}} -> cached(workspace, home, {inode, mtime})
      {:error, _reason} -> :none
    end
  end

  # A refusal is not cached: it is asked again until Git gives an answer that passes.
  @spec cached(String.t(), String.t() | nil, {non_neg_integer(), integer()}) ::
          {:ok, repository()} | :none
  defp cached(workspace, home, stamp) do
    case lookup(workspace) do
      [{^workspace, ^stamp, repository}] -> {:ok, repository}
      _stale -> remember(workspace, stamp, discover(workspace, home))
    end
  end

  @spec lookup(String.t()) :: [tuple()]
  defp lookup(workspace), do: if(cache?(), do: :ets.lookup(@cache, workspace), else: [])

  @spec remember(String.t(), term(), {:ok, repository()} | :none) :: {:ok, repository()} | :none
  defp remember(workspace, stamp, {:ok, repository} = found) do
    if cache?(), do: :ets.insert(@cache, {workspace, stamp, repository})
    found
  end

  defp remember(_workspace, _stamp, :none), do: :none

  @spec discover(String.t(), String.t() | nil) :: {:ok, repository()} | :none
  defp discover(workspace, home) do
    with exe when is_binary(exe) <- System.find_executable("git"),
         {output, 0} <- rev_parse(exe, workspace),
         [git_dir, common_dir, toplevel] <-
           output |> String.split("\n", trim: true) |> Enum.take(-3) do
      validate(
        workspace,
        home,
        canonical(git_dir, workspace),
        canonical(common_dir, workspace),
        canonical(toplevel, workspace)
      )
    else
      _unavailable -> :none
    end
  end

  # This runs outside the sandbox on a repository a command may have changed.
  # It must only ever be a command that runs no hooks and no `core.fsmonitor` program: `rev-parse` does neither.
  # Never add `status`, `diff` or anything else that reads the index or the work tree.
  @spec rev_parse(String.t(), String.t()) :: {String.t(), non_neg_integer()}
  defp rev_parse(exe, workspace) do
    System.cmd(
      exe,
      ["rev-parse", "--path-format=absolute", "--git-dir", "--git-common-dir", "--show-toplevel"],
      cd: workspace,
      env: [
        {"GIT_DIR", nil},
        {"GIT_WORK_TREE", nil},
        {"GIT_COMMON_DIR", nil},
        {"GIT_OPTIONAL_LOCKS", "0"}
      ],
      stderr_to_stdout: true
    )
  end

  @spec validate(String.t(), String.t() | nil, String.t(), String.t(), String.t()) ::
          {:ok, repository()} | :none
  defp validate(workspace, home, git_dir, common_dir, toplevel) do
    cond do
      toplevel != workspace ->
        :none

      common_dir in ["/", home] ->
        :none

      inside?(workspace, common_dir) ->
        :none

      inside?(common_dir, workspace) and git_dir == common_dir ->
        {:ok, %{git_dir: git_dir, common_dir: common_dir}}

      inside?(common_dir, workspace) ->
        :none

      linked_back?(workspace, git_dir, common_dir) ->
        {:ok, %{git_dir: git_dir, common_dir: common_dir}}

      true ->
        :none
    end
  end

  # A linked worktree's directory is `<common>/worktrees/<name>`
  # and holds a `gitdir` file naming this workspace's `.git` file.
  # A forged `.git` file cannot satisfy both without write access to the main repository.
  @spec linked_back?(String.t(), String.t(), String.t()) :: boolean()
  defp linked_back?(workspace, git_dir, common_dir) do
    expected = Path.join([common_dir, "worktrees", Path.basename(git_dir)])

    case File.read(Path.join(git_dir, "gitdir")) do
      {:ok, contents} when git_dir == expected ->
        canonical(String.trim(contents), workspace) == Path.join(workspace, ".git")

      _mismatch ->
        false
    end
  end

  @spec canonical(String.t(), String.t()) :: String.t()
  defp canonical(path, base), do: path |> Path.expand(base) |> SandboxPolicy.canonical_path()

  @spec inside?(String.t(), String.t()) :: boolean()
  defp inside?(path, root), do: path == root or String.starts_with?(path, root <> "/")

  # ── Submodules ────────────────────────────────────────────────────────────

  @spec modules(String.t()) :: %{pinned: [String.t()], protected: [String.t()]}
  defp modules(git_dir) do
    gitdirs = module_dirs(Path.join(git_dir, "modules"), @modules_depth)

    %{
      pinned: gitdirs,
      protected: Enum.flat_map(gitdirs, &git_dir_protected/1)
    }
  end

  # A submodule's Git directory holds `HEAD` and `objects`.
  # A name containing a slash is stored in nested directories,
  # so a directory without them is searched one level further.
  @spec module_dirs(String.t(), non_neg_integer()) :: [String.t()]
  defp module_dirs(_dir, 0), do: []

  defp module_dirs(dir, depth) do
    case File.ls(dir) do
      {:ok, names} ->
        for name <- names,
            path = Path.join(dir, name),
            File.dir?(path),
            found <- module_dir(path, depth) do
          found
        end

      {:error, _reason} ->
        []
    end
  end

  @spec module_dir(String.t(), non_neg_integer()) :: [String.t()]
  defp module_dir(path, depth) do
    if File.regular?(Path.join(path, "HEAD")) and File.dir?(Path.join(path, "objects")),
      do: [path | module_dirs(Path.join(path, "modules"), depth - 1)],
      else: module_dirs(path, depth - 1)
  end

  # ── Nested repositories and protected names ───────────────────────────────

  @spec scan(String.t(), [String.t()], non_neg_integer()) :: %{
          pinned: [String.t()],
          protected: [String.t()]
        }
  defp scan(workspace, names, timeout_ms) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    found = scan_dir(workspace, 0, names, deadline, %{pinned: [], protected: [], late?: false})

    if found.late? do
      Minga.Log.warning(
        :agent,
        "The sandbox stopped looking for repositories in #{workspace} after #{timeout_ms} ms. " <>
          "Git hooks and settings in directories it did not reach are not write-protected."
      )
    end

    Map.delete(found, :late?)
  end

  @spec scan_dir(String.t(), non_neg_integer(), [String.t()], integer(), map()) :: map()
  defp scan_dir(dir, depth, names, deadline, acc) do
    if System.monotonic_time(:millisecond) >= deadline,
      do: %{acc | late?: true},
      else: list_dir(File.ls(dir), dir, depth, names, deadline, acc)
  end

  # What is in a directory that cannot be listed is not known, so one the command could make readable again is
  # protected whole, as Claude Code's runtime does.
  @spec list_dir(
          {:ok, [String.t()]} | {:error, File.posix()},
          String.t(),
          non_neg_integer(),
          [String.t()],
          integer(),
          map()
        ) :: map()
  defp list_dir({:ok, entries}, dir, depth, names, deadline, acc) do
    Enum.reduce(entries, acc, fn entry, acc ->
      visit(Path.join(dir, entry), entry, depth, names, deadline, acc)
    end)
  end

  defp list_dir({:error, :eacces}, dir, depth, _names, _deadline, acc) when depth > 0,
    do: %{acc | protected: [dir | acc.protected]}

  defp list_dir({:error, _reason}, _dir, _depth, _names, _deadline, acc), do: acc

  @spec visit(String.t(), String.t(), non_neg_integer(), [String.t()], integer(), map()) :: map()
  defp visit(path, ".git", depth, _names, _deadline, acc) do
    # The workspace's own `.git` is handled by `own_layout/2`; only nested ones are found here.
    if depth == 0, do: acc, else: nested_git(path, acc)
  end

  defp visit(path, entry, depth, names, deadline, acc) do
    acc =
      if entry in names and depth > 0, do: %{acc | protected: [path | acc.protected]}, else: acc

    if depth < @scan_depth and entry not in @skipped_dirs and real_dir?(path),
      do: scan_dir(path, depth + 1, names, deadline, acc),
      else: acc
  end

  @spec nested_git(String.t(), map()) :: map()
  defp nested_git(path, acc) do
    case git_entry(path) do
      :dir ->
        modules = modules(path)

        %{
          acc
          | pinned: [path | modules.pinned] ++ acc.pinned,
            protected: git_dir_protected(path) ++ modules.protected ++ acc.protected
        }

      :file ->
        %{acc | protected: [path | acc.protected]}

      :none ->
        acc
    end
  end

  @spec real_dir?(String.t()) :: boolean()
  defp real_dir?(path), do: match?({:ok, %File.Stat{type: :directory}}, File.lstat(path))
end
