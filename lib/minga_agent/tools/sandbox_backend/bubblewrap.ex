defmodule MingaAgent.Tools.SandboxBackend.Bubblewrap do
  @moduledoc """
  Linux sandbox backend using Bubblewrap (`bwrap`).

  The command runs in fresh mount, PID, IPC and (unless the policy allows network) network namespaces, in its own session and its own user namespace, which it cannot nest (`--disable-userns` when this `bwrap` supports it). Like Claude Code (https://code.claude.com/docs/en/sandboxing), the whole machine is readable and almost nothing is writable. The mount list, in order (later mounts win):

    1. the entire filesystem read-only (`--ro-bind / /`), with `/proc` and the policy's device nodes on top,
    2. beneath step 3, every directory between a writable directory and a protected, `deny_write`, pinned or `deny_read` path bound onto itself. The next steps cover these mounts, so they change nothing a command can read or write, but the kernel still refuses to rename or remove a directory that is a mount point, so none of them can be moved aside to move the path with it,
    3. every writable directory from the policy (the workspace when read-write, the per-user temporary directory, `allow_write` and the Git directories a linked worktree needs),
    4. each `deny_read` path hidden (a directory is replaced by an empty in-memory one, a file by `/dev/null`), then each `allow_read` path bound back read-only,
    5. every writable directory that lies inside a region step 4 touched, bound again, with the hides and re-allows that belong inside it, so reading rules never take writability away (Claude Code's own example, `deny_read ["~/"]` with `allow_read ["."]`, keeps the project writable),
    6. each pinned path (a repository's `.git`) bound onto itself, which makes it a mount point that cannot be renamed or replaced,
    7. each protected and `deny_write` path read-only over the top, so a writable directory cannot be used to change them. A path that does not exist yet gets a placeholder on the host at its first missing component, mounted read-only, so it cannot be created either. `SandboxPlaceholders` creates and removes these: `wrap_argv/2` claims them for the calling process, which releases them when the command has ended.

  Unless the network or all Unix sockets are allowed, a seccomp filter (see `Seccomp`) also refuses `socket(AF_UNIX, ...)`, so a command cannot reach D-Bus, Docker or X11 through a socket file. `allow_unix_sockets` names paths, which seccomp cannot see, so it is ignored here, as in Claude Code's runtime. `bwrap` takes the filter on a file descriptor, which only a shell can open for it: a short script writes the filter to a private temporary file, opens it as descriptor 3, deletes it and becomes `bwrap`, so nothing a sandboxed command can write is ever read as the filter.

  Every option goes to `bwrap` in a file (`--args`, NUL-separated), which the same script opens as descriptor 4 and deletes. Only the command stays on the command line, so a project with many repositories cannot push it past the kernel's limit for one argument. Claude Code's runtime does this when the line would not fit. `bwrap` still accepts at most 9000 arguments, file included (about 3000 mounts), so a policy past that is refused with the reason and nothing runs.

  The environment is cleared and rebuilt from `SandboxPolicy.child_env/1`. Every argument is passed as its own argv element, so paths and values containing spaces or quotes cannot change the command. `allow_mach_lookup` is a macOS setting and is ignored here.
  """

  @behaviour MingaAgent.Tools.SandboxBackend

  alias MingaAgent.Tools.SandboxBackend.Seccomp
  alias MingaAgent.Tools.SandboxPlaceholders
  alias MingaAgent.Tools.SandboxPolicy
  alias MingaAgent.Tools.SandboxTemp

  # bwrap's cap on parsed arguments, the command line and the `--args` file together.
  @max_bwrap_args 9000

  @impl true
  @spec available?() :: boolean()
  def available?, do: System.find_executable("bwrap") != nil

  @impl true
  @spec wrap_argv(SandboxPolicy.t(), [String.t(), ...]) ::
          {:ok, [String.t(), ...]} | {:error, term()}
  def wrap_argv(%SandboxPolicy{} = policy, [_ | _] = argv), do: wrap(policy, argv, [])

  @doc "Wraps a custody-tracked command, retaining stdin for its namespace admission gate."
  @spec wrap_tracked_argv(SandboxPolicy.t(), [String.t(), ...], boolean()) ::
          {:ok, [String.t(), ...]} | {:error, term()}
  def wrap_tracked_argv(%SandboxPolicy{} = policy, argv, input?) do
    gate = ~S(IFS= read -r minga_release && [ "$minga_release" = minga-release ] || exit 125)
    stdin = if input?, do: "", else: "exec </dev/null\n"
    script = gate <> "\n" <> stdin <> ~S(exec "$@")
    wrap(policy, ["/bin/sh", "-c", script, "minga-sandbox-admission" | argv], ["--info-fd", "5"])
  end

  @spec wrap(SandboxPolicy.t(), [String.t(), ...], [String.t()]) ::
          {:ok, [String.t(), ...]} | {:error, term()}
  defp wrap(policy, argv, control) do
    case System.find_executable("bwrap") do
      nil ->
        {:error, :backend_unavailable}

      bwrap ->
        with :ok <- SandboxTemp.ensure_all(policy.scratch_paths, policy.home),
             {:ok, filter} <- filter(policy) do
          placeholders = SandboxPlaceholders.claim(protected(policy), destinations(policy))
          wrap_planned(policy, bwrap, plan(policy, bwrap, placeholders) ++ control, filter, argv)
        end
    end
  end

  @spec wrap_planned(SandboxPolicy.t(), String.t(), [String.t()], binary() | nil, [String.t()]) ::
          {:ok, [String.t(), ...]} | {:error, term()}
  defp wrap_planned(policy, bwrap, options, filter, argv) do
    # `bwrap --args 4 -- argv...` are the words that stay on the command line.
    count = length(options) + length(argv) + 4

    if count > @max_bwrap_args do
      {:error,
       "this project needs #{count} bwrap arguments and bwrap accepts at most #{@max_bwrap_args}. " <>
         "Each repository inside the project adds its hooks and settings to protect; run from a directory " <>
         "with fewer repositories in it."}
    else
      with {:ok, file} <- write_args(policy, options) do
        {:ok, launch([bwrap, "--args", "4", "--" | argv], file, filter)}
      end
    end
  end

  # Beside the temporary directory, never inside it: no sandboxed command may write what `bwrap` is told to do.
  @spec write_args(SandboxPolicy.t(), [String.t()]) :: {:ok, String.t()} | {:error, term()}
  defp write_args(%SandboxPolicy{scratch_paths: scratch_paths, home: home}, options) do
    dir = (List.first(scratch_paths) || SandboxTemp.path(home)) <> "-args"
    file = Path.join(dir, "#{System.pid()}-#{System.unique_integer([:positive])}")

    with :ok <- SandboxTemp.ensure(dir, home),
         :ok <- SandboxPlaceholders.discard_on_release(file),
         :ok <- File.write(file, Enum.map(options, &[&1, 0]), [:exclusive]) do
      {:ok, file}
    end
  end

  @doc """
  Builds the `bwrap` arguments for a policy, without the command.

  Exposed for testing. It reads the filesystem to decide which paths exist, creates nothing, and includes `--seccomp 3` when `wrap_argv/2` loads a filter.
  """
  @spec build_args(SandboxPolicy.t()) :: [String.t()]
  def build_args(%SandboxPolicy{} = policy) do
    plan(policy, System.find_executable("bwrap"), placeholders(policy))
  end

  @doc "The placeholders a command under this policy needs for protected paths that do not exist yet."
  @spec placeholders(SandboxPolicy.t()) :: [String.t()]
  def placeholders(%SandboxPolicy{} = policy) do
    policy
    |> protected()
    |> SandboxPlaceholders.wanted(destinations(policy))
    |> Enum.map(fn {path, _kind} -> path end)
  end

  @spec protected(SandboxPolicy.t()) :: [String.t()]
  defp protected(policy), do: Enum.uniq(policy.protected_paths ++ policy.deny_write)

  @spec destinations(SandboxPolicy.t()) :: [String.t()]
  defp destinations(policy),
    do: policy |> existing_write_binds() |> Enum.map(fn {_source, destination} -> destination end)

  # ── Plan ──────────────────────────────────────────────────────────────────

  @spec plan(SandboxPolicy.t(), String.t() | nil, [String.t()]) :: [String.t()]
  defp plan(policy, bwrap, placeholders) do
    writes = existing_write_binds(policy)
    destinations = Enum.map(writes, fn {_source, destination} -> destination end)

    ["--ro-bind", "/", "/"] ++
      Enum.flat_map(policy.device_paths, &["--dev", &1]) ++
      ["--proc", "/proc"] ++
      ancestor_pins(policy, destinations) ++
      bind_args(writes) ++
      read_mounts(policy, writes) ++
      pin_mounts(policy.pinned_paths, destinations) ++
      protect_mounts(protected(policy), placeholders, destinations) ++
      network_flags(policy.allow_network) ++
      userns_flags(bwrap) ++
      if(unix_filter?(policy), do: ["--seccomp", "3"], else: []) ++
      ~w(--unshare-pid --unshare-ipc --new-session --die-with-parent) ++
      env_flags(policy)
  end

  @spec existing_write_binds(SandboxPolicy.t()) :: [{String.t(), String.t()}]
  defp existing_write_binds(policy) do
    policy
    |> SandboxPolicy.write_binds()
    |> Enum.map(fn {source, destination} ->
      {SandboxPolicy.canonical_path(source), destination}
    end)
    |> Enum.filter(fn {source, _destination} -> File.exists?(source) end)
  end

  @spec bind_args([{String.t(), String.t()}]) :: [String.t()]
  defp bind_args(binds) do
    Enum.flat_map(binds, fn {source, destination} -> ["--bind", source, destination] end)
  end

  # ── Reading rules ─────────────────────────────────────────────────────────

  # A directory becomes an empty in-memory one and a file becomes `/dev/null`,
  # so the path still exists and fails quietly.
  # A path that does not exist has nothing to hide.
  # Shallow paths go first, so a nested rule lands on top of its parent's.
  # A writable directory inside a region a rule changed is bound again afterwards, with the rules that sit inside it.
  @spec read_mounts(SandboxPolicy.t(), [{String.t(), String.t()}]) :: [String.t()]
  defp read_mounts(policy, writes) do
    rules = read_rules(policy)
    regions = for {kind, path} <- rules, kind in [:hide_dir, :allow], File.dir?(path), do: path

    reapplied =
      Enum.filter(writes, fn {_source, destination} ->
        Enum.any?(regions, &inside?(destination, &1))
      end)

    # The rules that sit strictly inside a rebound directory go back on top of it.
    # A rule on the directory itself does not: the rebind is the point.
    inside_reapplied =
      Enum.filter(rules, fn {_kind, path} ->
        Enum.any?(reapplied, fn {_source, destination} ->
          path != destination and inside?(path, destination)
        end)
      end)

    rule_args(rules) ++ bind_args(reapplied) ++ rule_args(inside_reapplied)
  end

  @spec read_rules(SandboxPolicy.t()) :: [{:hide_dir | :hide_file | :allow, String.t()}]
  defp read_rules(policy) do
    hides =
      for path <- by_depth(policy.deny_read), File.exists?(path) do
        if File.dir?(path), do: {:hide_dir, path}, else: {:hide_file, path}
      end

    # An allow only means something inside a hidden directory;
    # elsewhere it would just make a writable directory read-only.
    hidden_dirs = for {:hide_dir, path} <- hides, do: path

    allows =
      for path <- by_depth(policy.allow_read),
          File.exists?(path),
          Enum.any?(hidden_dirs, &inside?(path, &1)),
          do: {:allow, path}

    hides ++ allows
  end

  @spec rule_args([{atom(), String.t()}]) :: [String.t()]
  defp rule_args(rules) do
    Enum.flat_map(rules, fn
      {:hide_dir, path} -> ["--tmpfs", path]
      {:hide_file, path} -> ["--ro-bind", "/dev/null", path]
      {:allow, path} -> ["--ro-bind", path, path]
    end)
  end

  # ── Pinned and protected paths ────────────────────────────────────────────

  # A directory holding a bind mount can still be renamed, taking the mount with it,
  # so each one below a writable directory has to be a mount point itself.
  # These go before the writable binds, which cover them:
  # there is no mount boundary for a command to run into, yet the kernel's rename and rmdir checks still see the mount.
  # Claude Code's sandbox runtime pins ancestors the same way.
  @spec ancestor_pins(SandboxPolicy.t(), [String.t()]) :: [String.t()]
  defp ancestor_pins(policy, destinations) do
    seeds =
      Enum.concat([
        policy.protected_paths,
        policy.deny_write,
        policy.pinned_paths,
        policy.deny_read
      ])

    seeds
    |> Enum.flat_map(&ancestors/1)
    |> by_depth()
    |> Enum.filter(&(strictly_inside_any?(&1, destinations) and File.dir?(&1)))
    |> Enum.flat_map(&["--ro-bind", &1, &1])
  end

  @spec ancestors(String.t()) :: [String.t()]
  defp ancestors(path) do
    case Path.dirname(path) do
      ^path -> []
      parent -> [parent | ancestors(parent)]
    end
  end

  @spec strictly_inside_any?(String.t(), [String.t()]) :: boolean()
  defp strictly_inside_any?(path, roots),
    do: Enum.any?(roots, &(path != &1 and inside?(path, &1)))

  # Binding a directory onto itself makes it a mount point, and a mount point cannot be renamed or removed,
  # so `.git` cannot be moved aside and replaced.
  # Its contents stay as writable as they were.
  @spec pin_mounts([String.t()], [String.t()]) :: [String.t()]
  defp pin_mounts(paths, destinations) do
    for path <- by_depth(paths),
        File.dir?(path),
        Enum.any?(destinations, &inside?(path, &1)),
        arg <- ["--bind", path, path],
        do: arg
  end

  # Every protected path is bound without `-try`. One that vanishes before `bwrap` mounts it (a placeholder another
  # Minga removed, say) must stop the command from starting rather than leave it unprotected.
  # The same holds for one that
  # vanished before it was looked at here: it is missing, creatable and not held, so it is still bound.
  # Only a symlink that leads nowhere is tried, because nothing can be mounted on it.
  # These mounts go last so nothing above can undo them.
  @spec protect_mounts([String.t()], [String.t()], [String.t()]) :: [String.t()]
  defp protect_mounts(protected, placeholders, destinations) do
    placeheld = MapSet.new(placeholders)

    unheld =
      Enum.reject(protected, fn path ->
        Enum.any?([path | ancestors(path)], &MapSet.member?(placeheld, &1))
      end)

    present = Enum.filter(unheld, &present?/1)

    vanished =
      (unheld -- present)
      |> SandboxPlaceholders.wanted(destinations)
      |> Enum.map(fn {path, _kind} -> path end)

    (present ++ vanished ++ placeholders)
    |> by_depth()
    |> Enum.flat_map(&[bind_flag(&1), &1, &1])
  end

  @spec bind_flag(String.t()) :: String.t()
  defp bind_flag(path) do
    case File.lstat(path) do
      {:ok, %File.Stat{type: :symlink}} ->
        if File.exists?(path), do: "--ro-bind", else: "--ro-bind-try"

      _present_or_vanished ->
        "--ro-bind"
    end
  end

  @spec present?(String.t()) :: boolean()
  defp present?(path), do: match?({:ok, _stat}, File.lstat(path))

  # ── Namespaces, network, environment ──────────────────────────────────────

  @spec network_flags(boolean()) :: [String.t()]
  defp network_flags(true), do: []
  defp network_flags(false), do: ["--unshare-net"]

  # A command that can make its own user namespace can rearrange its mounts.
  # `--disable-userns` (Bubblewrap 0.8.0 and later, not in the setuid build) forbids it;
  # where it is missing the namespace is still unprivileged, so this is best effort.
  @spec userns_flags(String.t() | nil) :: [String.t()]
  defp userns_flags(nil), do: []

  defp userns_flags(bwrap) do
    if disable_userns?(bwrap), do: ["--unshare-user", "--disable-userns"], else: []
  end

  @spec disable_userns?(String.t()) :: boolean()
  defp disable_userns?(bwrap) do
    key = {__MODULE__, :disable_userns, bwrap}

    case :persistent_term.get(key, :unknown) do
      :unknown ->
        supported = not setuid?(bwrap) and help_mentions?(bwrap, "--disable-userns")
        :persistent_term.put(key, supported)
        supported

      cached ->
        cached
    end
  end

  @spec setuid?(String.t()) :: boolean()
  defp setuid?(path) do
    case File.stat(path) do
      {:ok, %File.Stat{mode: mode}} -> Bitwise.band(mode, 0o4000) != 0
      {:error, _reason} -> false
    end
  end

  @spec help_mentions?(String.t(), String.t()) :: boolean()
  defp help_mentions?(bwrap, flag) do
    {output, _status} = System.cmd(bwrap, ["--help"], stderr_to_stdout: true)
    String.contains?(output, flag)
  rescue
    _error -> false
  end

  @spec env_flags(SandboxPolicy.t()) :: [String.t()]
  defp env_flags(%SandboxPolicy{} = policy) do
    [
      "--clearenv"
      | Enum.flat_map(SandboxPolicy.child_env(policy), fn {name, value} ->
          ["--setenv", name, value]
        end)
    ]
  end

  # ── Seccomp and the launcher script ───────────────────────────────────────

  @spec unix_filter?(SandboxPolicy.t()) :: boolean()
  defp unix_filter?(%SandboxPolicy{allow_network: false, allow_all_unix_sockets: false}), do: true
  defp unix_filter?(%SandboxPolicy{}), do: false

  @spec filter(SandboxPolicy.t()) :: {:ok, binary() | nil} | {:error, term()}
  defp filter(policy) do
    if unix_filter?(policy), do: Seccomp.unix_socket_filter(), else: {:ok, nil}
  end

  # `sh -c SCRIPT minga-sandbox ARGSFILE bwrap --args 4 -- argv...` opens the files and then becomes `bwrap`.
  @spec launch([String.t(), ...], String.t(), binary() | nil) :: [String.t(), ...]
  defp launch(bwrap_argv, file, filter),
    do: ["/bin/sh", "-c", script(filter), "minga-sandbox", file | bwrap_argv]

  @spec script(binary() | nil) :: String.t()
  defp script(filter) do
    filter_part(filter) <>
      """
      exec 4< "$1" || exit 126
      rm -f "$1"
      shift
      exec "$@"
      """
  end

  @spec filter_part(binary() | nil) :: String.t()
  defp filter_part(nil), do: ""

  defp filter_part(filter) do
    """
    d=$(mktemp -d) || exit 126
    printf '#{Seccomp.printf_format(filter)}' > "$d/filter" || exit 126
    exec 3< "$d/filter" || exit 126
    rm -f "$d/filter"
    rmdir "$d"
    """
  end

  # ── Helpers ───────────────────────────────────────────────────────────────

  @spec by_depth([String.t()]) :: [String.t()]
  defp by_depth(paths), do: paths |> Enum.uniq() |> Enum.sort_by(&{length(Path.split(&1)), &1})

  @spec inside?(String.t(), String.t()) :: boolean()
  defp inside?(path, root), do: path == root or String.starts_with?(path, root <> "/")
end
