defmodule MingaAgent.Tools.SandboxPolicy do
  @moduledoc """
  Declarative sandbox policy for one model-directed command. It follows the documented behaviour of Claude Code (https://code.claude.com/docs/en/sandboxing) and Codex (https://developers.openai.com/codex/concepts/sandboxing); where a default comes from one of them, the comment says which.

  What the launched process (and every descendant) may do:

    * **Read** most of the machine, credential files included (Claude Code: "read access to the entire computer, except certain denied directories. This default still allows reading credential files"). `deny_read` withholds paths and `allow_read` re-allows a path inside a denied region.
    * **Write** only the `workspace` (when `workspace_access` is `:read_write`), the per-user temporary directory (`scratch_paths`, which `TMPDIR` points at), the devices in `device_paths`, and paths added with `allow_write` or an explicit `extra_rw_binds` entry.
    * **Never write** `protected_paths` (Git hooks and config, including submodules and nested repositories, shell startup files, `.gitmodules`, `.vscode/`, `.idea/`, `.ripgreprc`, `.minga.exs`, `.minga/`) or `deny_write` paths, even inside a writable directory, and whether or not they exist yet. `pinned_paths` (each repository's `.git`) cannot be renamed or replaced, so a protected path cannot be walked around.
    * **Network** is off unless `allow_network` is true. With it off, a command also cannot connect to a Unix socket (a daemon such as D-Bus or Docker) unless the socket is in `allow_unix_sockets`.
    * **Environment** is the host environment minus names that look like credentials (Codex's `shell_environment_policy` default excludes names containing KEY, SECRET or TOKEN) and minus `env_deny`, then `env`.
    * **`allow_mach_lookup`** names extra macOS services a command may look up (Claude Code's `allowMachLookup`); Linux ignores it.
    * **`excluded_commands`** are command patterns that run outside the sandbox, through the normal approval flow (Claude Code's `excludedCommands`).
    * **`unconfined`** runs this one command outside the sandbox, after it asked for that and was approved (Claude Code's `dangerouslyDisableSandbox`). `widen/2` sets it, and the network and write paths a command asks for, from a `SandboxPolicy.Access`.

  Build the default policy with `for_workspace/2`, which also reads the `:agent_sandbox_*` options. Backend modules translate the struct into OS-specific confinement; this module owns no process state and spawns nothing.

  `scope/1` returns the access the policy actually grants as plain data, so a denial report or an approval card shows what is enforced. A test per backend compares it with the backend's real mount list or profile. The one thing it does not list is macOS file metadata (`stat`), which the Seatbelt profile allows everywhere because path resolution needs it.

  Path settings accept `/absolute`, `~/home-relative` and `./workspace-relative` forms (Claude Code's prefixes; a bare relative path means the workspace). A trailing `/**` means the directory. Other wildcards are not supported and the entry is ignored.
  """

  alias Minga.Project.ProtectedPaths
  alias MingaAgent.Tools.SandboxGit
  alias MingaAgent.Tools.SandboxPolicy.Access
  alias MingaAgent.Tools.SandboxTemp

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
          pinned_paths: [String.t()],
          allow_unix_sockets: [String.t()],
          allow_all_unix_sockets: boolean(),
          allow_local_binding: boolean(),
          platform: platform(),
          scratch_paths: [String.t()],
          device_paths: [String.t()],
          allow_mach_lookup: [String.t()],
          excluded_commands: [String.t()],
          unconfined: boolean(),
          home: String.t() | nil,
          host_env: %{String.t() => String.t()} | nil,
          protected_opts: [ProtectedPaths.option()],
          git_backend: module()
        }

  @type scope :: %{
          workspace: String.t(),
          workspace_access: workspace_access(),
          read_paths: [String.t()],
          hidden_paths: [String.t()],
          reallowed_paths: [String.t()],
          write_paths: [String.t()],
          read_only_paths: [String.t()],
          pinned_paths: [String.t()],
          scratch_paths: [String.t()],
          network: boolean(),
          local_binding: boolean(),
          unix_sockets: :blocked | :any | {:paths, [String.t()]},
          env_names: [String.t()]
        }

  @type settings :: %{
          deny_read: [String.t()],
          allow_read: [String.t()],
          allow_write: [String.t()],
          deny_write: [String.t()],
          allow_mach_lookup: [String.t()],
          allow_unix_sockets: [String.t()],
          allow_all_unix_sockets: boolean(),
          allow_local_binding: boolean(),
          excluded_commands: [String.t()],
          credential_env_vars: [String.t()]
        }

  # Codex's default `shell_environment_policy` excludes variables whose names contain these words, case-insensitively.
  # `GIT_CONFIG_COUNT`, `GIT_CONFIG_KEY_n` and `GIT_CONFIG_VALUE_n` are Git's own configuration channel,
  # not credentials, and dropping one half of a group makes Git fail,
  # so exactly those names are never matched by pattern.
  @default_env_excludes ~w(KEY SECRET TOKEN)
  @git_config_env ~r/\AGIT_CONFIG_(COUNT|KEY_[0-9]+|VALUE_[0-9]+)\z/

  # Names no pattern catches that still hand a command a way into something else.
  # `RELEASE_COOKIE` is the Erlang distribution cookie of a Minga release, which gives full control of the node.
  @default_env_deny ~w(RELEASE_COOKIE)

  # Claude Code keeps these shell, Git, and editor files write-protected inside a writable working directory.
  # Minga's own protected workspace paths come from `Minga.Project.ProtectedPaths`.
  @shell_and_editor_protected_files ~w(
    .gitconfig .gitmodules .bashrc .bash_profile .zshrc .zprofile .profile .ripgreprc
    .vscode .idea
  )

  @macos_device_paths ~w(/dev/null /dev/zero /dev/tty /dev/dtracehelper /dev/fd)

  @settings_keys %{
    deny_read: :agent_sandbox_deny_read,
    allow_read: :agent_sandbox_allow_read,
    allow_write: :agent_sandbox_allow_write,
    deny_write: :agent_sandbox_deny_write,
    allow_mach_lookup: :agent_sandbox_allow_mach_lookup,
    allow_unix_sockets: :agent_sandbox_allow_unix_sockets,
    excluded_commands: :agent_sandbox_excluded_commands,
    credential_env_vars: :agent_sandbox_credential_env_vars
  }

  # Every setting a command's confinement, or whether it may run unconfined, is derived from.
  @generation_options Enum.sort(
                        [
                          :agent_sandbox_enabled,
                          :agent_sandbox_fail_if_unavailable,
                          :agent_allow_unsandboxed_commands,
                          :agent_sandbox_allow_all_unix_sockets,
                          :agent_sandbox_allow_local_binding
                        ] ++ Map.values(@settings_keys)
                      )

  @typedoc "Names the sandbox settings a grant was made under. Two equal generations mean the same settings."
  @type generation :: binary()

  @enforce_keys [:workspace]
  defstruct [
    :workspace,
    :home,
    :host_env,
    workspace_access: :read_write,
    allow_network: false,
    env: [],
    env_deny: @default_env_deny,
    env_exclude_patterns: @default_env_excludes,
    deny_read: [],
    allow_read: [],
    allow_write: [],
    deny_write: [],
    extra_rw_binds: [],
    protected_paths: [],
    pinned_paths: [],
    allow_unix_sockets: [],
    allow_all_unix_sockets: false,
    allow_local_binding: false,
    platform: :linux,
    scratch_paths: [],
    device_paths: [],
    allow_mach_lookup: [],
    excluded_commands: [],
    unconfined: false,
    protected_opts: [],
    git_backend: Minga.Git.System
  ]

  @doc """
  Builds the policy for a command rooted at `workspace`, from the `:agent_sandbox_*` options.

  The workspace is resolved through symlinks, so the policy names the directory the OS will actually enforce. Returns `{:error, {:invalid_workspace, path}}` when it is not an existing directory, which the caller must treat as a refusal.

  Options:

    * `:workspace_access` is `:read_write` (default) or `:read_only`.
    * `:env` is extra child environment variables, applied last.
    * `:home` overrides the host `HOME` (for tests).
    * `:host_env` replaces the host environment that `child_env/1` filters, as a map (for tests).
    * `:platform` is `:linux`, `:macos` or `:other`, and defaults to the running OS. It selects the temporary directory and device nodes; tests use it to build the policy of the other OS.
    * `:options_server` selects the owner of the current sandbox settings when `:settings` is not supplied.
    * `:settings` replaces the configured settings with a map of the keys in `t:settings/0` (for tests).
  """
  @spec for_workspace(String.t(), keyword()) ::
          {:ok, t()} | {:error, {:invalid_workspace, String.t()}}
  def for_workspace(workspace, opts \\ []) when is_binary(workspace) and is_list(opts) do
    canonical = canonical_path(workspace)

    if File.dir?(canonical) do
      home = opts |> Keyword.get_lazy(:home, &host_home/0) |> canonical_or_nil()
      platform = Keyword.get_lazy(opts, :platform, &current_platform/0)
      settings = Keyword.get_lazy(opts, :settings, fn -> configured_settings(opts) end)
      resolve = &resolve_paths(&1, home, canonical)

      read_write? = Keyword.get(opts, :workspace_access, :read_write) == :read_write
      names = protected_names()

      git =
        if read_write?,
          do: SandboxGit.layout(canonical, home, names),
          else: SandboxGit.empty()

      protected_opts =
        Keyword.take(opts, [:loader, :config_home, :cli_startup_flags, :xdg_config_home, :home])

      git_backend = Keyword.get(opts, :git_backend, Minga.Git.System)
      allow_write = resolve.(settings.allow_write)
      git_rw_roots = Enum.map(git.rw_binds, fn {source, _dest} -> source end)
      writable_roots = if(read_write?, do: [canonical], else: []) ++ allow_write

      known_workspaces =
        Enum.uniq([canonical | registered_worktree_roots(canonical, git_backend)])

      protected =
        ProtectedPaths.protected_paths_in(
          writable_roots,
          [{:roots, known_workspaces}, {:platform, platform} | protected_opts]
        ) ++
          ProtectedPaths.user_config_paths_in(git_rw_roots, [
            {:platform, platform} | protected_opts
          ])

      extra_git = extra_workspace_git(allow_write, canonical, home, names)

      warn_ignored_sockets(platform, settings)

      {:ok,
       %__MODULE__{
         workspace: canonical,
         home: home,
         host_env: Keyword.get(opts, :host_env),
         platform: platform,
         workspace_access: Keyword.get(opts, :workspace_access, :read_write),
         env: Keyword.get(opts, :env, []),
         env_deny: @default_env_deny ++ settings.credential_env_vars,
         deny_read: resolve.(settings.deny_read),
         allow_read: resolve.(settings.allow_read),
         allow_write: allow_write,
         deny_write: resolve.(settings.deny_write),
         allow_mach_lookup: settings.allow_mach_lookup,
         allow_unix_sockets: resolve.(Map.get(settings, :allow_unix_sockets, [])),
         allow_all_unix_sockets: Map.get(settings, :allow_all_unix_sockets, false),
         allow_local_binding: Map.get(settings, :allow_local_binding, false),
         excluded_commands: settings.excluded_commands,
         protected_paths:
           Enum.uniq(
             root_protected(canonical, platform, read_write?) ++
               git.protected ++ extra_git.protected ++ protected
           ),
         pinned_paths: Enum.uniq(git.pinned ++ extra_git.pinned),
         extra_rw_binds: git.rw_binds,
         scratch_paths: [temp_dir(home)],
         device_paths: device_paths(platform),
         protected_opts: protected_opts,
         git_backend: git_backend
       }}
    else
      {:error, {:invalid_workspace, workspace}}
    end
  end

  @doc """
  Widens the policy for one command to the access it asked for and was granted.

  Network turns `allow_network` on, write paths join `allow_write` (they are normalized first, with the sandbox settings' prefixes), and unconfined makes the command run outside the sandbox. The defaults leave the policy unchanged. Protected paths and `deny_write` stay read-only whatever is asked, as in Claude Code, where `allowWrite` cannot reopen a denied path.
  """
  @spec widen(t(), Access.t()) :: t()
  def widen(%__MODULE__{} = policy, %Access{unconfined: true}), do: %{policy | unconfined: true}

  def widen(%__MODULE__{} = policy, %Access{} = access) do
    %Access{network: network, write_paths: paths} =
      normalize_access(access, policy.workspace, policy.home)

    known_workspaces =
      Enum.uniq([
        policy.workspace | registered_worktree_roots(policy.workspace, policy.git_backend)
      ])

    protected =
      ProtectedPaths.protected_paths_in(
        paths,
        [{:roots, known_workspaces}, {:platform, policy.platform} | policy.protected_opts]
      )

    extra_git = extra_workspace_git(paths, policy.workspace, policy.home, protected_names())

    %{
      policy
      | allow_network: policy.allow_network or network,
        allow_write: Enum.uniq(policy.allow_write ++ paths),
        protected_paths: Enum.uniq(policy.protected_paths ++ extra_git.protected ++ protected),
        pinned_paths: Enum.uniq(policy.pinned_paths ++ extra_git.pinned)
    }
  end

  @doc """
  The options a policy generation is computed from: `:agent_sandbox_enabled`, `:agent_sandbox_fail_if_unavailable`, `:agent_allow_unsandboxed_commands` and every other setting the sandbox is derived from.
  """
  @spec generation_options() :: [atom(), ...]
  def generation_options, do: @generation_options

  @doc """
  The policy generation for these option values (a map with the keys of `generation_options/0`; a missing key counts as unset).

  A shell trust grant records the generation it was made under, and any change to these settings gives a different generation, so the grant no longer applies and the next matching command asks again.
  """
  @spec generation(map()) :: generation()
  def generation(values) when is_map(values) do
    settings = Enum.map(@generation_options, &{&1, Map.get(values, &1)})
    :crypto.hash(:sha256, :erlang.term_to_binary(settings, [:deterministic]))
  end

  @doc """
  Resolves an access's `write_paths` against `workspace` and `home` the way the `:agent_sandbox_*` path settings are resolved (`resolve_setting_paths/3`), so a card, a rule and the policy all name the same paths.
  """
  @spec normalize_access(Access.t(), String.t(), String.t() | nil) :: Access.t()
  def normalize_access(%Access{} = access, workspace, home) when is_binary(workspace) do
    Access.with_resolved_paths(access, resolve_setting_paths(access.write_paths, home, workspace))
  end

  @doc """
  The refusal for a command that asked to run without the sandbox while `:agent_allow_unsandboxed_commands` is off (Claude Code's `allowUnsandboxedCommands: false`). It tells the model to work within the sandbox.
  """
  @spec unsandboxed_refusal() :: String.t()
  def unsandboxed_refusal do
    "Command not run: running commands without the sandbox is turned off (agent_allow_unsandboxed_commands is false). " <>
      "Work within the sandbox: ask for network: true or write_paths if the command needs them, or use Minga's file tools."
  end

  @doc "True when `command` runs outside the sandbox under this policy: it asked to run unconfined and was approved, or it matches `excluded_commands`."
  @spec runs_unconfined?(t(), String.t()) :: boolean()
  def runs_unconfined?(%__MODULE__{unconfined: true}, _command), do: true
  def runs_unconfined?(%__MODULE__{} = policy, command), do: excluded_command?(policy, command)

  @doc """
  Resolves path settings the way every `:agent_sandbox_*` path option is resolved: `/absolute`, `~/home`, `./workspace` or a bare workspace-relative path, a trailing `/**` for the directory, through symlinks. Entries with other wildcards are dropped.
  """
  @spec resolve_setting_paths([String.t()], String.t() | nil, String.t()) :: [String.t()]
  def resolve_setting_paths(entries, home, workspace)
      when is_list(entries) and is_binary(workspace),
      do: resolve_paths(entries, home, workspace)

  @doc "Every directory the policy lets a command write: the workspace when writable, explicit binds, `allow_write` paths and the per-user temporary directory, as `{source, destination}` pairs."
  @spec write_binds(t()) :: [bind()]
  def write_binds(%__MODULE__{} = policy) do
    workspace = if policy.workspace_access == :read_write, do: [policy.workspace], else: []

    (Enum.map(workspace ++ policy.allow_write ++ policy.scratch_paths, &{&1, &1}) ++
       policy.extra_rw_binds)
    |> Enum.uniq()
  end

  @doc "The file and directory names a command may never change, in the workspace or nested below it."
  @spec protected_names() :: [String.t()]
  def protected_names,
    do: @shell_and_editor_protected_files ++ ProtectedPaths.workspace_entry_names()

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
      reallowed_paths:
        Enum.filter(
          policy.allow_read,
          &Enum.any?(policy.deny_read, fn hidden -> within?(&1, hidden) end)
        ),
      write_paths: Enum.uniq(write_paths),
      read_only_paths: Enum.uniq(policy.protected_paths ++ policy.deny_write),
      pinned_paths: policy.pinned_paths,
      scratch_paths: policy.scratch_paths,
      network: policy.allow_network,
      local_binding: local_binding?(policy),
      unix_sockets: unix_sockets(policy),
      env_names: policy |> child_env() |> Enum.map(fn {name, _value} -> name end) |> Enum.uniq()
    }
  end

  @doc """
  True when a command may listen on a localhost port.

  Linux gives each command a private loopback, where listening always works and nothing on the host's loopback is reachable. macOS has no private loopback, so with the network off it refuses listening unless `allow_local_binding` (Claude Code's `allowLocalBinding`) is set.
  """
  @spec local_binding?(t()) :: boolean()
  def local_binding?(%__MODULE__{platform: :linux}), do: true
  def local_binding?(%__MODULE__{allow_network: true}), do: true
  def local_binding?(%__MODULE__{allow_local_binding: allowed}), do: allowed

  @doc """
  True when Minga, outside the sandbox, can connect to a port that `command` listens on.

  An excluded command runs unconfined, and with the network allowed the command shares the host's network. Otherwise Linux gives the command a private loopback Minga cannot reach, and macOS lets it listen only with `allow_local_binding`.
  """
  @spec host_reaches_listener?(t(), String.t()) :: boolean()
  def host_reaches_listener?(%__MODULE__{allow_network: true}, _command), do: true

  def host_reaches_listener?(%__MODULE__{} = policy, command) when is_binary(command) do
    excluded_command?(policy, command) or
      (policy.platform != :linux and policy.allow_local_binding)
  end

  # Linux refuses Unix sockets with a seccomp filter on `socket(AF_UNIX, ...)`, which cannot look at a path,
  # so there it is all of them or none. macOS names the paths.
  @spec unix_sockets(t()) :: :blocked | :any | {:paths, [String.t()]}
  defp unix_sockets(%__MODULE__{allow_network: true}), do: :any
  defp unix_sockets(%__MODULE__{allow_all_unix_sockets: true}), do: :any

  defp unix_sockets(%__MODULE__{platform: :macos, allow_unix_sockets: [_ | _] = paths}),
    do: {:paths, paths}

  defp unix_sockets(%__MODULE__{}), do: :blocked

  # Said once per VM: a policy is built for every command.
  @spec warn_ignored_sockets(platform(), map()) :: :ok
  defp warn_ignored_sockets(:linux, %{allow_unix_sockets: [_ | _]}) do
    key = {__MODULE__, :warned_unix_sockets}

    unless :persistent_term.get(key, false) do
      :persistent_term.put(key, true)

      Minga.Log.warning(
        :agent,
        "agent_sandbox_allow_unix_sockets is ignored on Linux, where sockets cannot be filtered by path. " <>
          "Set agent_sandbox_allow_all_unix_sockets to allow every Unix socket."
      )
    end

    :ok
  end

  defp warn_ignored_sockets(_platform, _settings), do: :ok

  @doc """
  The environment a command starts with, as `{name, value}` pairs in the order they apply (later wins).

  It is the host environment minus the names the policy excludes (names containing KEY, SECRET or TOKEN, and `env_deny`), then the policy's `env`, then `TMPDIR` pointing at the per-user temporary directory. Both backends and the unconfined fallback build the child environment from this one function.
  """
  @spec child_env(t()) :: [{String.t(), String.t()}]
  def child_env(%__MODULE__{} = policy) do
    inherited =
      (policy.host_env || System.get_env())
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
      (not Regex.match?(@git_config_env, name) and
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

  @spec within?(String.t(), String.t()) :: boolean()
  defp within?(path, root), do: path == root or String.starts_with?(path, root <> "/")

  # ── Settings ──────────────────────────────────────────────────────────────

  @spec configured_settings(keyword()) :: settings()
  defp configured_settings(opts) do
    get =
      case Keyword.fetch(opts, :options_server) do
        {:ok, server} -> &Minga.Config.Options.get(server, &1)
        :error -> &default_setting/1
      end

    @settings_keys
    |> Map.new(fn {key, option} -> {key, configured_list(get.(option))} end)
    |> Map.put(:allow_all_unix_sockets, get.(:agent_sandbox_allow_all_unix_sockets) == true)
    |> Map.put(:allow_local_binding, get.(:agent_sandbox_allow_local_binding) == true)
  end

  @spec default_setting(atom()) :: term()
  defp default_setting(option) do
    Minga.Config.get(option)
  rescue
    # A bare unit test may not start the application Options agent.
    _error -> nil
  catch
    :exit, _reason -> nil
  end

  @spec configured_list(term()) :: [String.t()]
  defp configured_list(list) when is_list(list), do: Enum.filter(list, &is_binary/1)
  defp configured_list(_other), do: []

  # Claude Code's prefixes: `/` absolute, `~/` the home directory, `./` or none the workspace.
  # A trailing `/**` names the directory.
  # Other wildcards cannot be enforced as written, so the entry is dropped rather than half-applied.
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

  # Claude Code: writes go to "the per-user temp directory that `$TMPDIR` points to", not the whole of `/tmp`. Minga uses one directory per user and points `TMPDIR` at it: under `$XDG_RUNTIME_DIR` when that is set (a directory only the user can enter), otherwise under the system temporary directory. `SandboxTemp.ensure/2` refuses a directory someone else could have planted.
  @spec temp_dir(String.t() | nil) :: String.t()
  defp temp_dir(home), do: SandboxTemp.path(home)

  @spec device_paths(platform()) :: [String.t()]
  defp device_paths(:linux), do: ["/dev"]
  defp device_paths(:macos), do: @macos_device_paths
  defp device_paths(:other), do: []

  @spec host_home() :: String.t() | nil
  defp host_home, do: System.get_env("HOME")

  @spec canonical_or_nil(String.t() | nil) :: String.t() | nil
  defp canonical_or_nil(nil), do: nil
  defp canonical_or_nil(path), do: canonical_path(path)

  # ── Protected paths ───────────────────────────────────────────────────────

  # Shell startup files, editor and tool settings,
  # and Minga's own configuration run code or change settings the next time the user's own (unconfined)
  # tools touch the workspace, so a confined command may read them but never change them,
  # even when they do not exist yet.
  # Git's hooks and config come from `SandboxGit`.
  @spec root_protected(String.t(), platform(), boolean()) :: [String.t()]
  defp root_protected(workspace, platform, read_write?) do
    shell_and_editor = Enum.map(@shell_and_editor_protected_files, &Path.join(workspace, &1))

    if read_write? do
      shell_and_editor
    else
      Enum.uniq(
        shell_and_editor ++
          ProtectedPaths.workspace_protected_paths(workspace, platform: platform)
      )
    end
  end

  @spec registered_worktree_roots(String.t(), module()) :: [String.t()]
  defp registered_worktree_roots(workspace, git_backend) do
    case Minga.Git.Metadata.registered_worktrees(workspace, git_backend) do
      {:ok, _common, paths} -> paths
      :error -> []
    end
  end

  @spec extra_workspace_git([String.t()], String.t(), String.t() | nil, [String.t()]) ::
          %{pinned: [String.t()], protected: [String.t()]}
  defp extra_workspace_git(paths, primary, home, names) do
    paths
    |> Enum.filter(&extra_git_workspace?(&1, primary))
    |> Enum.reduce(%{pinned: [], protected: []}, fn dir, acc ->
      layout = SandboxGit.layout(dir, home, names)

      %{
        pinned: acc.pinned ++ layout.pinned,
        protected: acc.protected ++ layout.protected
      }
    end)
  end

  @spec extra_git_workspace?(String.t(), String.t()) :: boolean()
  defp extra_git_workspace?(path, primary) do
    path != primary and File.dir?(path) and match?({:ok, _}, File.lstat(Path.join(path, ".git")))
  end
end
