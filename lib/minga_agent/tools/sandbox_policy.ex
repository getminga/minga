defmodule MingaAgent.Tools.SandboxPolicy do
  @moduledoc """
  Declarative sandbox policy for one model-directed command.

  A policy says exactly what the launched process (and every descendant) may touch:

    * `workspace` is the one directory tree the command may read, and write when `workspace_access` is `:read_write`.
    * `toolchain_paths` are read-only runtime locations the command needs to run (system directories plus the version-manager roots on `PATH`). Nothing else in the user's home directory is visible.
    * `extra_rw_binds` and `extra_ro_binds` are explicit widenings beyond the default scope.
    * `protected_paths` are read-only even when they sit inside a writable bind. They keep a confined command from planting code (Git hooks, Git config) that later runs unconfined.
    * `platform_read_roots` are the read-only locations the operating system itself needs to start a program (the macOS loader and developer tools, Linux `/proc`). `hidden_paths` are withheld even where a read root would cover them.
    * `scratch_paths` are private writable locations: an empty in-memory `/tmp` and home on Linux, one per-workspace directory on macOS. `device_paths` are the device nodes a command may write.
    * `allow_network` is `false` unless a widening turns it on.
    * `git_config` is `:isolated` (the host's global Git configuration is not read) or `:host` (the caller bound the user's Git configuration files read-only and wants them used).
    * `env` and `env_allowlist` define the entire child environment. Host variables outside the allowlist, including credentials, are not inherited.

  Build the default policy with `for_workspace/2`. Backend modules translate the struct into OS-specific confinement; this module owns no process state and spawns nothing.

  The platform fields belong to the policy, not to a backend, so Linux and macOS enforce the same declared scope and `scope/1` can report all of it. A test per backend compares `scope/1` with what the backend builds.

  `scope/1` returns the access the policy actually grants as plain data, so a denial report or an approval card can show the real scope rather than a description of what was requested. The one thing it does not list is macOS file metadata (`stat`), which the Seatbelt profile allows everywhere because path resolution needs it.
  """

  @type workspace_access :: :read_write | :read_only
  @type bind :: {source :: String.t(), destination :: String.t()}
  @type git_config :: :isolated | :host
  @type platform :: :linux | :macos | :other

  @type t :: %__MODULE__{
          workspace: String.t(),
          workspace_access: workspace_access(),
          toolchain_paths: [String.t()],
          allow_network: boolean(),
          env_allowlist: [String.t()],
          env: [{String.t(), String.t()}],
          extra_ro_binds: [bind()],
          extra_rw_binds: [bind()],
          protected_paths: [String.t()],
          platform_read_roots: [String.t()],
          hidden_paths: [String.t()],
          scratch_paths: [String.t()],
          device_paths: [String.t()],
          git_config: git_config(),
          home: String.t() | nil
        }

  @type scope :: %{
          workspace: String.t(),
          workspace_access: workspace_access(),
          read_paths: [String.t()],
          write_paths: [String.t()],
          read_only_paths: [String.t()],
          hidden_paths: [String.t()],
          scratch_paths: [String.t()],
          network: boolean(),
          env_names: [String.t()]
        }

  @default_env_allowlist ~w(PATH HOME USER LANG LC_ALL TERM SHELL)

  @system_roots ~w(/usr /lib /lib64 /bin /sbin /etc)

  # Version managers keep runtimes under a root in the home directory. Binding the whole root is what lets their shims resolve, but only the listed subpaths are ever bound, because some roots also hold credentials (for example `~/.cargo/credentials.toml`).
  @manager_roots [
    {".asdf", :all},
    {".local/share/mise", :all},
    {".mise", :all},
    {".rustup", :all},
    {".cargo", ["bin"]},
    {".volta", :all},
    {".nvm", :all},
    {".pyenv", :all},
    {".rbenv", :all},
    {".local/share/pnpm", :all},
    {".bun", ["bin"]},
    {".mix", :all}
  ]

  @enforce_keys [:workspace]
  defstruct [
    :workspace,
    :home,
    workspace_access: :read_write,
    toolchain_paths: [],
    allow_network: false,
    env_allowlist: @default_env_allowlist,
    env: [],
    extra_ro_binds: [],
    extra_rw_binds: [],
    protected_paths: [],
    platform_read_roots: [],
    hidden_paths: [],
    scratch_paths: [],
    device_paths: [],
    git_config: :isolated
  ]

  # What the macOS loader and common toolchains read beyond the toolchain paths. `/private/var/select` holds the `/bin/sh` and developer-directory selections, and `/private/var/db/dyld` the shared library cache.
  @macos_read_roots ~w(
    /System /usr /bin /sbin /private/etc /dev
    /private/var/select /private/var/db/timezone /private/var/db/dyld
    /Library/Developer /Library/Preferences /Library/Frameworks /Library/Java /Library/Apple
    /opt/homebrew /opt/local
  )

  # Package-manager prefixes keep service data (databases, logs) under `var`; that is user data, not toolchain.
  @macos_hidden_paths ~w(/opt/homebrew/var /opt/local/var)

  @macos_device_paths ~w(/dev/null /dev/zero /dev/tty /dev/dtracehelper /dev/fd)

  # The developer directory `xcode-select` chose, which `/usr/bin/git` and the other shims run from.
  @developer_dir_link "/private/var/select/developer_dir"

  @doc "Returns the default environment variable allowlist."
  @spec default_env_allowlist() :: [String.t()]
  def default_env_allowlist, do: @default_env_allowlist

  @doc "Returns the system directories every command may read."
  @spec system_roots() :: [String.t()]
  def system_roots, do: @system_roots

  @doc """
  Builds the default least-privilege policy for a command rooted at `workspace`.

  The workspace is resolved through symlinks, so the policy names the directory the OS will actually enforce. Returns `{:error, {:invalid_workspace, path}}` when it is not an existing directory, which the caller must treat as a refusal.

  Options:

    * `:workspace_access` is `:read_write` (default) or `:read_only`.
    * `:env` is extra child environment variables, applied after the allowlist.
    * `:path` and `:home` override the host `PATH` and `HOME` used to find the toolchain (for tests).
    * `:platform` is `:linux`, `:macos` or `:other`, and defaults to the running OS. It selects the platform read roots and scratch locations; tests use it to build the policy of the other OS.
    * `:git_config` is `:isolated` (default) or `:host`.
  """
  @spec for_workspace(String.t(), keyword()) ::
          {:ok, t()} | {:error, {:invalid_workspace, String.t()}}
  def for_workspace(workspace, opts \\ []) when is_binary(workspace) and is_list(opts) do
    canonical = canonical_path(workspace)

    if File.dir?(canonical) do
      home = opts |> Keyword.get_lazy(:home, &host_home/0) |> canonical_or_nil()
      path = Keyword.get_lazy(opts, :path, fn -> System.get_env("PATH") || "" end)
      platform = Keyword.get_lazy(opts, :platform, &current_platform/0)

      {:ok,
       %__MODULE__{
         workspace: canonical,
         home: home,
         git_config: Keyword.get(opts, :git_config, :isolated),
         platform_read_roots: platform_read_roots(platform),
         hidden_paths: platform_hidden_paths(platform),
         scratch_paths: scratch_paths(platform, canonical, home),
         device_paths: device_paths(platform),
         workspace_access: Keyword.get(opts, :workspace_access, :read_write),
         toolchain_paths: @system_roots ++ toolchain_roots(path, home, canonical),
         env: Keyword.get(opts, :env, []),
         protected_paths: git_protected_paths(canonical)
       }
       |> put_git_common_dir()}
    else
      {:error, {:invalid_workspace, workspace}}
    end
  end

  @doc "Returns the access this policy grants, as plain data."
  @spec scope(t()) :: scope()
  def scope(%__MODULE__{} = policy) do
    writable =
      if policy.workspace_access == :read_write, do: [policy.workspace], else: []

    %{
      workspace: policy.workspace,
      workspace_access: policy.workspace_access,
      read_paths:
        Enum.uniq(
          [policy.workspace | policy.toolchain_paths] ++
            policy.platform_read_roots ++
            policy.device_paths ++ binds(policy.extra_ro_binds) ++ binds(policy.extra_rw_binds)
        ),
      write_paths: Enum.uniq(writable ++ binds(policy.extra_rw_binds) ++ policy.device_paths),
      read_only_paths: policy.protected_paths,
      hidden_paths: policy.hidden_paths,
      scratch_paths: policy.scratch_paths,
      network: policy.allow_network,
      env_names: env_names(policy)
    }
  end

  @doc """
  The environment a command starts with, as `{name, value}` pairs in the order they apply (later wins).

  It is the host variables named in `env_allowlist`, then the policy's `env`, then `GIT_CONFIG_GLOBAL=/dev/null` for an `:isolated` policy. Both backends and the unconfined fallback build the child environment from this one function, so a command sees the same variables whichever way it runs. A `:host` policy gets no `GIT_CONFIG_GLOBAL`, so Git reads the user configuration the caller bound.
  """
  @spec child_env(t()) :: [{String.t(), String.t()}]
  def child_env(%__MODULE__{} = policy) do
    inherited =
      Enum.flat_map(policy.env_allowlist, fn name ->
        case System.get_env(name) do
          nil -> []
          value -> [{name, value}]
        end
      end)

    inherited ++ policy.env ++ git_env(policy.git_config)
  end

  @spec git_env(git_config()) :: [{String.t(), String.t()}]
  defp git_env(:isolated), do: [{"GIT_CONFIG_GLOBAL", "/dev/null"}]
  defp git_env(:host), do: []

  @doc """
  Resolves every symlink in `path`, including intermediate components, and returns an absolute path.

  A component that does not exist is kept as written, so the result is still usable for paths that are about to be created. Symlink loops stop after a fixed number of hops and return the path unresolved.
  """
  @spec canonical_path(String.t()) :: String.t()
  def canonical_path(path) when is_binary(path) do
    path |> Path.expand() |> Path.split() |> resolve_components("/", 0)
  end

  @spec resolve_components([String.t()], String.t(), non_neg_integer()) :: String.t()
  defp resolve_components(_parts, acc, hops) when hops > 40, do: acc
  defp resolve_components([], acc, _hops), do: acc
  defp resolve_components(["/" | rest], _acc, hops), do: resolve_components(rest, "/", hops)

  defp resolve_components([part | rest], acc, hops) do
    candidate = Path.join(acc, part)

    case :file.read_link_all(String.to_charlist(candidate)) do
      {:ok, target} ->
        target = List.to_string(target)
        resolved = Path.expand(target, acc)
        resolve_components(Path.split(resolved) ++ rest, "/", hops + 1)

      {:error, _reason} ->
        resolve_components(rest, candidate, hops)
    end
  end

  @spec current_platform() :: platform()
  defp current_platform do
    case :os.type() do
      {:unix, :darwin} -> :macos
      {:unix, :linux} -> :linux
      _other -> :other
    end
  end

  @spec platform_read_roots(platform()) :: [String.t()]
  defp platform_read_roots(:linux), do: ["/proc"]
  defp platform_read_roots(:macos), do: @macos_read_roots ++ developer_dir()
  defp platform_read_roots(:other), do: []

  @spec platform_hidden_paths(platform()) :: [String.t()]
  defp platform_hidden_paths(:macos), do: @macos_hidden_paths
  defp platform_hidden_paths(_platform), do: []

  @spec device_paths(platform()) :: [String.t()]
  defp device_paths(:linux), do: ["/dev"]
  defp device_paths(:macos), do: @macos_device_paths
  defp device_paths(:other), do: []

  # Linux gives the command a private in-memory `/tmp` and home, so tools have somewhere writable for caches while nothing of the host's home is visible. macOS cannot swap the home directory, so one private directory per workspace stands in, and the backend points the command's temporary, config and cache locations at it.
  @spec scratch_paths(platform(), String.t(), String.t() | nil) :: [String.t()]
  defp scratch_paths(:linux, _workspace, home) do
    if is_binary(home) and home not in ["/", "/tmp"] and File.dir?(home),
      do: ["/tmp", home],
      else: ["/tmp"]
  end

  defp scratch_paths(:macos, workspace, _home) do
    digest = :crypto.hash(:sha256, workspace) |> Base.encode16(case: :lower) |> binary_part(0, 16)
    [Path.join([canonical_path(System.tmp_dir!()), "minga-agent-sandbox", digest])]
  end

  defp scratch_paths(:other, _workspace, _home), do: []

  # The selected developer directory is usually inside Xcode.app, whose frameworks its tools also load, so the whole bundle is readable.
  @spec developer_dir() :: [String.t()]
  defp developer_dir do
    case File.read_link(@developer_dir_link) do
      {:ok, target} ->
        path = canonical_path(target)

        case String.split(path, ".app/", parts: 2) do
          [bundle, _rest] -> [bundle <> ".app"]
          [_path] -> [path]
        end

      {:error, _reason} ->
        []
    end
  end

  @spec host_home() :: String.t() | nil
  defp host_home, do: System.get_env("HOME")

  @spec canonical_or_nil(String.t() | nil) :: String.t() | nil
  defp canonical_or_nil(nil), do: nil
  defp canonical_or_nil(path), do: canonical_path(path)

  @spec binds([bind()]) :: [String.t()]
  defp binds(binds), do: Enum.map(binds, fn {_source, destination} -> destination end)

  @spec env_names(t()) :: [String.t()]
  defp env_names(policy) do
    explicit = Enum.map(policy.env, fn {name, _value} -> name end)
    Enum.uniq(Enum.filter(policy.env_allowlist, &System.get_env/1) ++ explicit)
  end

  # PATH directories outside the system roots need to be readable for the command to find its tools. A PATH entry inside the home directory is bound only when it sits under a known version-manager root or is one of the conventional user bin directories; binding any other home subtree on the strength of PATH alone would let a hostile PATH widen the sandbox. A directory under a manager root is covered by binding the root itself, because shims resolve into it.
  @spec toolchain_roots(String.t(), String.t() | nil, String.t()) :: [String.t()]
  defp toolchain_roots(path, home, workspace) do
    managers = manager_roots(home)

    path_dirs =
      path
      |> String.split(":", trim: true)
      |> Enum.map(&canonical_path/1)
      |> Enum.filter(&File.dir?/1)
      |> Enum.reject(&covered?(&1, @system_roots))
      |> Enum.reject(&covered?(&1, [workspace]))
      |> Enum.filter(&allowed_path_dir?(&1, home, managers))

    (path_dirs ++ managers)
    |> Enum.uniq()
    |> drop_nested()
  end

  @spec manager_roots(String.t() | nil) :: [String.t()]
  defp manager_roots(nil), do: []

  defp manager_roots(home) do
    @manager_roots
    |> Enum.map(fn {relative, subpaths} -> {Path.join(home, relative), subpaths} end)
    |> Enum.filter(fn {root, _subpaths} -> File.dir?(root) end)
    |> Enum.flat_map(fn {root, subpaths} -> manager_paths(root, subpaths) end)
  end

  @spec manager_paths(String.t(), :all | [String.t()]) :: [String.t()]
  defp manager_paths(root, :all), do: [canonical_path(root)]
  defp manager_paths(root, subpaths), do: Enum.map(subpaths, &canonical_path(Path.join(root, &1)))

  @spec allowed_path_dir?(String.t(), String.t() | nil, [String.t()]) :: boolean()
  defp allowed_path_dir?(_dir, nil, _managers), do: true

  defp allowed_path_dir?(dir, home, managers) do
    not covered?(dir, [home]) or covered?(dir, managers) or
      dir in [Path.join(home, ".local/bin"), Path.join(home, "bin")]
  end

  @spec covered?(String.t(), [String.t()]) :: boolean()
  defp covered?(path, roots) do
    Enum.any?(roots, fn root -> path == root or String.starts_with?(path, root <> "/") end)
  end

  @spec drop_nested([String.t()]) :: [String.t()]
  defp drop_nested(paths) do
    Enum.reject(paths, fn path ->
      Enum.any?(paths -- [path], &(&1 != path and covered?(path, [&1])))
    end)
  end

  # `.git/hooks` and `.git/config` run code the next time the user's own (unconfined) Git commands touch the repository, so a confined command may read them but never change them.
  @spec git_protected_paths(String.t()) :: [String.t()]
  defp git_protected_paths(workspace) do
    case git_dir(workspace) do
      {:ok, git_dir, common_dir} ->
        Enum.uniq([
          Path.join(common_dir, "hooks"),
          Path.join(common_dir, "config"),
          Path.join(git_dir, "config.worktree")
        ])

      :none ->
        []
    end
  end

  # A linked Git worktree keeps objects and refs in the main repository. Committing from it needs that directory to be writable, which is a real widening, so it is added explicitly and shows up in `scope/1`.
  @spec put_git_common_dir(t()) :: t()
  defp put_git_common_dir(%__MODULE__{workspace_access: :read_only} = policy), do: policy

  defp put_git_common_dir(%__MODULE__{} = policy) do
    case git_dir(policy.workspace) do
      {:ok, _git_dir, common_dir} when common_dir != "" ->
        if covered?(common_dir, [policy.workspace]) do
          policy
        else
          %{policy | extra_rw_binds: policy.extra_rw_binds ++ [{common_dir, common_dir}]}
        end

      _other ->
        policy
    end
  end

  @spec git_dir(String.t()) :: {:ok, String.t(), String.t()} | :none
  defp git_dir(workspace) do
    dot_git = Path.join(workspace, ".git")

    cond do
      File.dir?(dot_git) ->
        {:ok, canonical_path(dot_git), canonical_path(dot_git)}

      File.regular?(dot_git) ->
        linked_git_dir(workspace, dot_git)

      true ->
        :none
    end
  end

  @spec linked_git_dir(String.t(), String.t()) :: {:ok, String.t(), String.t()} | :none
  defp linked_git_dir(workspace, dot_git) do
    with {:ok, contents} <- File.read(dot_git),
         "gitdir: " <> target <- String.trim(contents) do
      git_dir = target |> String.trim() |> Path.expand(workspace) |> canonical_path()

      common_dir =
        case File.read(Path.join(git_dir, "commondir")) do
          {:ok, relative} -> relative |> String.trim() |> Path.expand(git_dir) |> canonical_path()
          {:error, _reason} -> git_dir
        end

      {:ok, git_dir, common_dir}
    else
      _other -> :none
    end
  end
end
