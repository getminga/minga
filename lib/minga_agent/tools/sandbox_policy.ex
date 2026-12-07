defmodule MingaAgent.Tools.SandboxPolicy do
  @moduledoc """
  Declarative sandbox policy for one model-directed command. It follows the documented behaviour of Claude Code (https://code.claude.com/docs/en/sandboxing) and Codex (https://developers.openai.com/codex/concepts/sandboxing); where a default comes from one of them, the comment says which.

  What the launched process (and every descendant) may do:

    * **Read** most of the machine, credential files included (Claude Code: "read access to the entire computer, except certain denied directories. This default still allows reading credential files"). `deny_read` withholds paths and `allow_read` re-allows a path inside a denied region.
    * **Write** only the `workspace` (when `workspace_access` is `:read_write`), the per-user temporary directory (`scratch_paths`, which `TMPDIR` points at), the devices in `device_paths`, and paths added with `allow_write` or an explicit `extra_rw_binds` entry.
    * **Never write** `protected_paths` (Git hooks and config, shell startup files, `.minga.exs`, `.minga/`) or `deny_write` paths, even inside a writable directory.
    * **Network** is off unless `allow_network` is true.
    * **Environment** is the host environment minus names that look like credentials (Codex's `shell_environment_policy` default excludes names containing KEY, SECRET or TOKEN) and minus `env_deny`, then `env`.
    * **`allow_mach_lookup`** names extra macOS services a command may look up (Claude Code's `allowMachLookup`); Linux ignores it.
    * **`excluded_commands`** are command patterns that run outside the sandbox, through the normal approval flow (Claude Code's `excludedCommands`).

  Build the default policy with `for_workspace/2`, which also reads the `:agent_sandbox_*` options. Backend modules translate the struct into OS-specific confinement; this module owns no process state and spawns nothing.

  `scope/1` returns the access the policy actually grants as plain data, so a denial report or an approval card shows what is enforced. A test per backend compares it with the backend's real mount list or profile. The one thing it does not list is macOS file metadata (`stat`), which the Seatbelt profile allows everywhere because path resolution needs it.

  Path settings accept `/absolute`, `~/home-relative` and `./workspace-relative` forms (Claude Code's prefixes; a bare relative path means the workspace). A trailing `/**` means the directory. Other wildcards are not supported and the entry is ignored.
  """

  @type workspace_access :: :read_write | :read_only
  @type bind :: {source :: String.t(), destination :: String.t()}
  @type platform :: :linux | :macos | :other

  @type t :: %__MODULE__{
          workspace: String.t(),
          workspace_access: workspace_access(),
          allow_network: boolean(),
          env: [{String.t(), String.t()}],
          env_deny: [String.t()],
          env_exclude_patterns: [String.t()],
          deny_read: [String.t()],
          allow_read: [String.t()],
          allow_write: [String.t()],
          deny_write: [String.t()],
          extra_rw_binds: [bind()],
          protected_paths: [String.t()],
          scratch_paths: [String.t()],
          device_paths: [String.t()],
          allow_mach_lookup: [String.t()],
          excluded_commands: [String.t()],
          home: String.t() | nil
        }

  @type scope :: %{
          workspace: String.t(),
          workspace_access: workspace_access(),
          read_paths: [String.t()],
          hidden_paths: [String.t()],
          reallowed_paths: [String.t()],
          write_paths: [String.t()],
          read_only_paths: [String.t()],
          scratch_paths: [String.t()],
          network: boolean(),
          env_names: [String.t()]
        }

  @type settings :: %{
          deny_read: [String.t()],
          allow_read: [String.t()],
          allow_write: [String.t()],
          deny_write: [String.t()],
          allow_mach_lookup: [String.t()],
          excluded_commands: [String.t()],
          credential_env_vars: [String.t()]
        }

  # Codex's default `shell_environment_policy` excludes variables whose names contain these words, case-insensitively. `GIT_CONFIG_KEY_n` is Git's own configuration channel, not a credential, and dropping one half of a `GIT_CONFIG_COUNT` group makes Git fail, so those names are never matched by pattern.
  @default_env_excludes ~w(KEY SECRET TOKEN)

  # Claude Code keeps these write-protected inside a writable working directory: shell startup files, `.gitconfig`, and `hooks` and `config` inside `.git`. Minga adds its own configuration, which is code that runs with the user's access.
  @protected_workspace_files ~w(
    .bashrc .bash_profile .bash_login .bash_logout .profile
    .zshrc .zshenv .zprofile .zlogin .zlogout
    .gitconfig .minga.exs .minga
  )

  @macos_device_paths ~w(/dev/null /dev/zero /dev/tty /dev/dtracehelper /dev/fd)

  @settings_keys %{
    deny_read: :agent_sandbox_deny_read,
    allow_read: :agent_sandbox_allow_read,
    allow_write: :agent_sandbox_allow_write,
    deny_write: :agent_sandbox_deny_write,
    allow_mach_lookup: :agent_sandbox_allow_mach_lookup,
    excluded_commands: :agent_sandbox_excluded_commands,
    credential_env_vars: :agent_sandbox_credential_env_vars
  }

  @enforce_keys [:workspace]
  defstruct [
    :workspace,
    :home,
    workspace_access: :read_write,
    allow_network: false,
    env: [],
    env_deny: [],
    env_exclude_patterns: @default_env_excludes,
    deny_read: [],
    allow_read: [],
    allow_write: [],
    deny_write: [],
    extra_rw_binds: [],
    protected_paths: [],
    scratch_paths: [],
    device_paths: [],
    allow_mach_lookup: [],
    excluded_commands: []
  ]

  @doc """
  Builds the policy for a command rooted at `workspace`, from the `:agent_sandbox_*` options.

  The workspace is resolved through symlinks, so the policy names the directory the OS will actually enforce. Returns `{:error, {:invalid_workspace, path}}` when it is not an existing directory, which the caller must treat as a refusal.

  Options:

    * `:workspace_access` is `:read_write` (default) or `:read_only`.
    * `:env` is extra child environment variables, applied last.
    * `:home` overrides the host `HOME` (for tests).
    * `:platform` is `:linux`, `:macos` or `:other`, and defaults to the running OS. It selects the temporary directory and device nodes; tests use it to build the policy of the other OS.
    * `:settings` replaces the configured settings with a map of the keys in `t:settings/0` (for tests).
  """
  @spec for_workspace(String.t(), keyword()) ::
          {:ok, t()} | {:error, {:invalid_workspace, String.t()}}
  def for_workspace(workspace, opts \\ []) when is_binary(workspace) and is_list(opts) do
    canonical = canonical_path(workspace)

    if File.dir?(canonical) do
      home = opts |> Keyword.get_lazy(:home, &host_home/0) |> canonical_or_nil()
      platform = Keyword.get_lazy(opts, :platform, &current_platform/0)
      settings = Keyword.get_lazy(opts, :settings, &configured_settings/0)
      resolve = &resolve_paths(&1, home, canonical)

      {:ok,
       %__MODULE__{
         workspace: canonical,
         home: home,
         workspace_access: Keyword.get(opts, :workspace_access, :read_write),
         env: Keyword.get(opts, :env, []),
         env_deny: settings.credential_env_vars,
         deny_read: resolve.(settings.deny_read),
         allow_read: resolve.(settings.allow_read),
         allow_write: resolve.(settings.allow_write),
         deny_write: resolve.(settings.deny_write),
         allow_mach_lookup: settings.allow_mach_lookup,
         excluded_commands: settings.excluded_commands,
         protected_paths: protected_paths(canonical),
         scratch_paths: [temp_dir(home)],
         device_paths: device_paths(platform)
       }
       |> put_git_common_dir()}
    else
      {:error, {:invalid_workspace, workspace}}
    end
  end

  @doc "Every directory the policy lets a command write: the workspace when writable, explicit binds, `allow_write` paths and the per-user temporary directory, as `{source, destination}` pairs."
  @spec write_binds(t()) :: [bind()]
  def write_binds(%__MODULE__{} = policy) do
    workspace = if policy.workspace_access == :read_write, do: [policy.workspace], else: []

    (Enum.map(workspace ++ policy.allow_write ++ policy.scratch_paths, &{&1, &1}) ++
       policy.extra_rw_binds)
    |> Enum.uniq()
  end

  @doc "Returns the access this policy grants, as plain data."
  @spec scope(t()) :: scope()
  def scope(%__MODULE__{} = policy) do
    write_paths =
      Enum.map(write_binds(policy), fn {_source, destination} -> destination end) ++
        policy.device_paths

    %{
      workspace: policy.workspace,
      workspace_access: policy.workspace_access,
      read_paths: ["/"],
      hidden_paths: policy.deny_read,
      reallowed_paths: policy.allow_read,
      write_paths: Enum.uniq(write_paths),
      read_only_paths: Enum.uniq(policy.protected_paths ++ policy.deny_write),
      scratch_paths: policy.scratch_paths,
      network: policy.allow_network,
      env_names: policy |> child_env() |> Enum.map(fn {name, _value} -> name end) |> Enum.uniq()
    }
  end

  @doc """
  The environment a command starts with, as `{name, value}` pairs in the order they apply (later wins).

  It is the host environment minus the names the policy excludes (names containing KEY, SECRET or TOKEN, and `env_deny`), then the policy's `env`, then `TMPDIR` pointing at the per-user temporary directory. Both backends and the unconfined fallback build the child environment from this one function.
  """
  @spec child_env(t()) :: [{String.t(), String.t()}]
  def child_env(%__MODULE__{} = policy) do
    inherited =
      System.get_env()
      |> Enum.reject(fn {name, _value} -> excluded_env?(policy, name) end)
      |> Enum.sort()

    tmpdir =
      case policy.scratch_paths do
        [temp | _rest] -> [{"TMPDIR", temp}]
        [] -> []
      end

    inherited ++ tmpdir ++ policy.env
  end

  @spec excluded_env?(t(), String.t()) :: boolean()
  defp excluded_env?(policy, name) do
    upper = String.upcase(name)

    name in policy.env_deny or
      (not String.starts_with?(name, "GIT_CONFIG_") and
         Enum.any?(policy.env_exclude_patterns, &String.contains?(upper, String.upcase(&1))))
  end

  @doc """
  True when `command` is covered by an `excluded_commands` entry and so runs outside the sandbox (still through approval).

  Matching follows Claude Code's documented rules. An entry without a wildcard matches the exact command. `docker *` matches `docker` with or without arguments. A compound command is excluded only when every part is covered. A call stays sandboxed when it uses `sudo`, `eval` or `xargs`, `cd`, `pushd` or `popd`, a command substitution, a subshell or block, a redirection (other than `2>&1`), or a command name from a variable.
  """
  @spec excluded_command?(t(), String.t()) :: boolean()
  def excluded_command?(%__MODULE__{excluded_commands: []}, _command), do: false

  def excluded_command?(%__MODULE__{excluded_commands: entries}, command)
      when is_binary(command) do
    normalized = String.replace(command, "2>&1", "")

    if opaque_shell?(normalized) do
      false
    else
      parts = normalized |> String.split(~r/&&|\|\||;|\||&|\n/) |> Enum.map(&String.trim/1)
      parts != [] and Enum.all?(parts, &(&1 != "" and part_excluded?(&1, entries)))
    end
  end

  @spec opaque_shell?(String.t()) :: boolean()
  defp opaque_shell?(command), do: Regex.match?(~r/\$\(|`|[(){}<>]|\$[A-Za-z_{]/, command)

  @spec part_excluded?(String.t(), [String.t()]) :: boolean()
  defp part_excluded?(part, entries) do
    first = part |> String.split(~r/\s+/, parts: 2) |> hd()

    first not in ~w(sudo eval xargs cd pushd popd) and
      Enum.any?(entries, &entry_matches?(&1, part))
  end

  @spec entry_matches?(String.t(), String.t()) :: boolean()
  defp entry_matches?(entry, part) do
    entry = String.trim(entry)

    cond do
      String.ends_with?(entry, ":*") -> prefix_match?(String.trim_trailing(entry, ":*"), part)
      String.ends_with?(entry, " *") -> prefix_match?(String.trim_trailing(entry, " *"), part)
      true -> entry == part
    end
  end

  @spec prefix_match?(String.t(), String.t()) :: boolean()
  defp prefix_match?(prefix, part), do: part == prefix or String.starts_with?(part, prefix <> " ")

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

  # ── Settings ──────────────────────────────────────────────────────────────

  @spec configured_settings() :: settings()
  defp configured_settings do
    Map.new(@settings_keys, fn {key, option} -> {key, configured_list(option)} end)
  end

  @spec configured_list(atom()) :: [String.t()]
  defp configured_list(option) do
    case Minga.Config.get(option) do
      list when is_list(list) -> Enum.filter(list, &is_binary/1)
      _other -> []
    end
  rescue
    # The Options agent is not started (a bare unit test): the default is empty.
    _error -> []
  catch
    :exit, _reason -> []
  end

  # Claude Code's prefixes: `/` absolute, `~/` the home directory, `./` or none the workspace. A trailing `/**` names the directory. Other wildcards cannot be enforced as written, so the entry is dropped rather than half-applied.
  @spec resolve_paths([String.t()], String.t() | nil, String.t()) :: [String.t()]
  defp resolve_paths(entries, home, workspace) do
    entries
    |> Enum.map(&String.trim_trailing(String.trim(&1), "/**"))
    |> Enum.reject(&(&1 == "" or String.contains?(&1, ["*", "?", "[", "{"])))
    |> Enum.flat_map(&resolve_path(&1, home, workspace))
    |> Enum.map(&canonical_path/1)
    |> Enum.uniq()
  end

  @spec resolve_path(String.t(), String.t() | nil, String.t()) :: [String.t()]
  defp resolve_path("//" <> rest, _home, _workspace), do: ["/" <> rest]
  defp resolve_path("/" <> _rest = absolute, _home, _workspace), do: [absolute]

  defp resolve_path("~/" <> rest, home, _workspace) when is_binary(home),
    do: [Path.join(home, rest)]

  defp resolve_path("~/" <> _rest, nil, _workspace), do: []
  defp resolve_path("./" <> rest, _home, workspace), do: [Path.join(workspace, rest)]
  defp resolve_path(relative, _home, workspace), do: [Path.join(workspace, relative)]

  # ── Platform ──────────────────────────────────────────────────────────────

  @spec current_platform() :: platform()
  defp current_platform do
    case :os.type() do
      {:unix, :darwin} -> :macos
      {:unix, :linux} -> :linux
      _other -> :other
    end
  end

  # Claude Code: writes go to "the per-user temp directory that `$TMPDIR` points to", not the whole of `/tmp`. Minga uses one directory per user under the system temporary directory and points `TMPDIR` at it.
  @spec temp_dir(String.t() | nil) :: String.t()
  defp temp_dir(home) do
    uid =
      with home when is_binary(home) <- home,
           {:ok, %File.Stat{uid: uid}} <- File.stat(home) do
        uid
      else
        _other -> 0
      end

    Path.join(canonical_path(System.tmp_dir!()), "minga-agent-#{uid}")
  end

  @spec device_paths(platform()) :: [String.t()]
  defp device_paths(:linux), do: ["/dev"]
  defp device_paths(:macos), do: @macos_device_paths
  defp device_paths(:other), do: []

  @spec host_home() :: String.t() | nil
  defp host_home, do: System.get_env("HOME")

  @spec canonical_or_nil(String.t() | nil) :: String.t() | nil
  defp canonical_or_nil(nil), do: nil
  defp canonical_or_nil(path), do: canonical_path(path)

  @spec covered?(String.t(), [String.t()]) :: boolean()
  defp covered?(path, roots) do
    Enum.any?(roots, fn root -> path == root or String.starts_with?(path, root <> "/") end)
  end

  # ── Protected paths ───────────────────────────────────────────────────────

  # Git hooks and config, the shell startup files, and Minga's own configuration run code or change settings the next time the user's own (unconfined) tools touch the workspace, so a confined command may read them but never change them.
  @spec protected_paths(String.t()) :: [String.t()]
  defp protected_paths(workspace) do
    git_protected_paths(workspace) ++
      Enum.map(@protected_workspace_files, &Path.join(workspace, &1))
  end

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
