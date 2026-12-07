defmodule MingaAgent.Tools.SandboxGit do
  @moduledoc """
  Works out which parts of a workspace's Git data a sandboxed command may change, and which it must never change.

  Git runs code from a repository: hooks, and settings in `config` such as `core.fsmonitor` or `core.sshCommand`. A command that could rewrite them would be planting something the user's own, unconfined Git runs later. So `.git/hooks` and `.git/config` stay read-only, and so do the same two paths of every submodule and every nested repository inside the workspace. `.git` itself is pinned (a mount point, so it cannot be renamed or replaced), because `mv .git .git.old && mkdir -p .git/hooks` would otherwise walk around the protection.

  The layout comes from `git rev-parse`, run by Minga outside the sandbox, and not from reading `.git` in the workspace, which a confined command can rewrite. A `.git` file saying `gitdir: /` must never turn into write access to `/`. The answer is cached per workspace for the life of the VM, and rejected when it names `/`, the home directory or any ancestor of the workspace as the common directory, or when a linked worktree's directory does not point back at this workspace. A rejected or missing answer only ever removes access: the protected paths are still derived from what is on disk, because protecting too much is safe.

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

  # Directories a nested scan does not enter: dependency trees can hold tens of thousands of entries
  # and are not where a person's own repositories live.
  @skipped_dirs ~w(node_modules _build deps target .elixir_ls .venv)
  @scan_depth 3
  @scan_entries 20_000
  @modules_depth 4

  @doc """
  Returns the pinned paths, the paths to keep read-only, and the extra writable binds for `workspace`.

  `home` (canonical, or `nil`) is refused as a common directory. `names` are the file and directory names that are write-protected wherever they appear in the nested scan.
  """
  @spec layout(String.t(), String.t() | nil, [String.t()]) :: layout()
  def layout(workspace, home, names) when is_binary(workspace) do
    own = own_layout(workspace, repository(workspace, home))
    nested = scan(workspace, names)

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
    :persistent_term.erase({__MODULE__, workspace})
    :ok
  end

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
  defp in_workspace_layout(dot_git, common, git_dir) do
    modules = modules(common)

    %{
      pinned: [dot_git | modules.pinned],
      protected:
        [
          Path.join(common, "hooks"),
          Path.join(common, "config"),
          Path.join(git_dir, "config.worktree")
        ] ++
          modules.protected,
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
        [
          dot_git,
          Path.join(common, "hooks"),
          Path.join(common, "config"),
          Path.join(git_dir, "config.worktree")
        ] ++
          modules.protected,
      rw_binds: Enum.concat(writable, [{git_dir, git_dir}])
    }
  end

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
    key = {__MODULE__, workspace}

    case :persistent_term.get(key, :unknown) do
      :unknown ->
        # Without a `.git` entry here there is no repository of its own to ask about, so Git is not started.
        if git_entry(Path.join(workspace, ".git")) == :none,
          do: :none,
          else: remember(key, discover(workspace, home))

      cached ->
        cached
    end
  end

  @spec remember(term(), {:ok, repository()} | :none) :: {:ok, repository()} | :none
  defp remember(key, {:ok, _repository} = found) do
    :persistent_term.put(key, found)
    found
  end

  defp remember(_key, :none), do: :none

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
      protected: Enum.flat_map(gitdirs, &[Path.join(&1, "hooks"), Path.join(&1, "config")])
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

  @spec scan(String.t(), [String.t()]) :: %{pinned: [String.t()], protected: [String.t()]}
  defp scan(workspace, names) do
    {found, _budget} = scan_dir(workspace, 0, names, @scan_entries, %{pinned: [], protected: []})
    found
  end

  @spec scan_dir(String.t(), non_neg_integer(), [String.t()], integer(), map()) ::
          {map(), integer()}
  defp scan_dir(dir, depth, names, budget, acc) do
    case File.ls(dir) do
      {:ok, entries} when budget > 0 ->
        Enum.reduce(entries, {acc, budget - length(entries)}, fn entry, {acc, budget} ->
          visit(Path.join(dir, entry), entry, depth, names, budget, acc)
        end)

      _unreadable_or_spent ->
        {acc, budget}
    end
  end

  @spec visit(String.t(), String.t(), non_neg_integer(), [String.t()], integer(), map()) ::
          {map(), integer()}
  defp visit(path, ".git", depth, _names, budget, acc) do
    # The workspace's own `.git` is handled by `own_layout/2`; only nested ones are found here.
    {if(depth == 0, do: acc, else: nested_git(path, acc)), budget}
  end

  defp visit(path, entry, depth, names, budget, acc) do
    acc =
      if entry in names and depth > 0, do: %{acc | protected: [path | acc.protected]}, else: acc

    if depth < @scan_depth and entry not in @skipped_dirs and real_dir?(path),
      do: scan_dir(path, depth + 1, names, budget, acc),
      else: {acc, budget}
  end

  @spec nested_git(String.t(), map()) :: map()
  defp nested_git(path, acc) do
    case git_entry(path) do
      :dir ->
        modules = modules(path)

        %{
          pinned: [path | modules.pinned] ++ acc.pinned,
          protected:
            [Path.join(path, "hooks"), Path.join(path, "config")] ++
              modules.protected ++ acc.protected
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
