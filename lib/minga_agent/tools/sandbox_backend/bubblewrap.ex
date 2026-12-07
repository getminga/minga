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
    7. each protected and `deny_write` path read-only over the top, so a writable directory cannot be used to change them. A path that does not exist yet gets an empty read-only directory mounted at its first missing component, so it cannot be created either. Bubblewrap leaves an empty directory behind in the workspace to mount on; the launcher script removes it when the last command in that workspace ends. It is a directory and not a `/dev/null` file because Git skips empty directories, while `git add -A` refuses a device file.

  With the network off and no allowed Unix socket, a seccomp filter (see `Seccomp`) also refuses `socket(AF_UNIX, ...)`, so a command cannot reach D-Bus, Docker or X11 through a socket file. The launcher script writes the filter to a private temporary file, hands it to `bwrap` as file descriptor 3 and deletes it, so nothing a sandboxed command can write is ever read as the filter.

  The environment is cleared and rebuilt from `SandboxPolicy.child_env/1`. Every argument is passed as its own argv element, so paths and values containing spaces or quotes cannot change the command. `allow_mach_lookup` is a macOS setting and is ignored here.
  """

  @behaviour MingaAgent.Tools.SandboxBackend

  alias MingaAgent.Tools.SandboxBackend
  alias MingaAgent.Tools.SandboxBackend.Seccomp
  alias MingaAgent.Tools.SandboxPolicy
  alias MingaAgent.Tools.SandboxTemp

  @typep plan :: %{args: [String.t()], placeholders: [String.t()]}

  @impl true
  @spec available?() :: boolean()
  def available?, do: System.find_executable("bwrap") != nil

  @impl true
  @spec wrap_argv(SandboxPolicy.t(), [String.t(), ...]) ::
          {:ok, [String.t(), ...]} | {:error, term()}
  def wrap_argv(%SandboxPolicy{} = policy, [_ | _] = argv) do
    case System.find_executable("bwrap") do
      nil ->
        {:error, :backend_unavailable}

      bwrap ->
        with :ok <- SandboxTemp.ensure_all(policy.scratch_paths, policy.home),
             {:ok, filter} <- filter(policy) do
          plan = plan(policy, bwrap)
          bwrap_argv = [bwrap | plan.args] ++ ["--" | argv]
          {:ok, launch(bwrap_argv, filter, plan.placeholders, policy)}
        end
    end
  end

  @doc """
  Builds the `bwrap` arguments for a policy, without the command.

  Exposed for testing. It reads the filesystem to decide which paths exist, and includes `--seccomp 3` when `wrap_argv/2` loads a filter; only the launcher script provides that descriptor.
  """
  @spec build_args(SandboxPolicy.t()) :: [String.t()]
  def build_args(%SandboxPolicy{} = policy) do
    policy |> plan(System.find_executable("bwrap")) |> Map.fetch!(:args)
  end

  @doc "The empty directories `bwrap` creates in the workspace for protected paths that do not exist yet, which the launcher removes afterwards."
  @spec placeholders(SandboxPolicy.t()) :: [String.t()]
  def placeholders(%SandboxPolicy{} = policy) do
    policy |> plan(nil) |> Map.fetch!(:placeholders)
  end

  # ── Plan ──────────────────────────────────────────────────────────────────

  @spec plan(SandboxPolicy.t(), String.t() | nil) :: plan()
  defp plan(policy, bwrap) do
    writes = existing_write_binds(policy)
    destinations = Enum.map(writes, fn {_source, destination} -> destination end)
    {protect_args, placeholders} = protect_mounts(policy, destinations)

    args =
      ["--ro-bind", "/", "/"] ++
        Enum.flat_map(policy.device_paths, &["--dev", &1]) ++
        ["--proc", "/proc"] ++
        ancestor_pins(policy, destinations) ++
        bind_args(writes) ++
        read_mounts(policy, writes) ++
        pin_mounts(policy.pinned_paths, destinations) ++
        protect_args ++
        network_flags(policy.allow_network) ++
        userns_flags(bwrap) ++
        if(unix_filter?(policy), do: ["--seccomp", "3"], else: []) ++
        ~w(--unshare-pid --unshare-ipc --new-session --die-with-parent) ++
        env_flags(policy)

    %{args: args, placeholders: placeholders}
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

  # An existing path is bound read-only over itself.
  # A missing one gets an empty read-only directory at its first missing component,
  # but only where the command could otherwise create it: in an existing directory that is writable.
  # These mounts go last so nothing above can undo them.
  @spec protect_mounts(SandboxPolicy.t(), [String.t()]) :: {[String.t()], [String.t()]}
  defp protect_mounts(policy, destinations) do
    {present, missing} =
      (policy.protected_paths ++ policy.deny_write)
      |> Enum.uniq()
      |> Enum.split_with(&present?/1)

    placeholders =
      missing
      |> Enum.map(&first_missing/1)
      |> Enum.filter(&creatable?(&1, destinations))
      |> by_depth()

    args =
      (present ++ placeholders)
      |> by_depth()
      |> Enum.flat_map(&protect_args(&1, &1 in placeholders))

    {args, placeholders}
  end

  @spec protect_args(String.t(), boolean()) :: [String.t()]
  defp protect_args(path, true), do: ["--tmpfs", path, "--remount-ro", path]
  defp protect_args(path, false), do: ["--ro-bind-try", path, path]

  @spec present?(String.t()) :: boolean()
  defp present?(path), do: match?({:ok, _stat}, File.lstat(path))

  @spec first_missing(String.t()) :: String.t()
  defp first_missing(path) do
    parent = Path.dirname(path)
    if parent == path or present?(parent), do: path, else: first_missing(parent)
  end

  @spec creatable?(String.t(), [String.t()]) :: boolean()
  defp creatable?(path, destinations) do
    parent = Path.dirname(path)
    File.dir?(parent) and Enum.any?(destinations, &inside?(parent, &1))
  end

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
  defp unix_filter?(%SandboxPolicy{allow_network: false, allow_unix_sockets: []}), do: true
  defp unix_filter?(%SandboxPolicy{}), do: false

  @spec filter(SandboxPolicy.t()) :: {:ok, binary() | nil} | {:error, term()}
  defp filter(policy) do
    if unix_filter?(policy), do: Seccomp.unix_socket_filter(), else: {:ok, nil}
  end

  # The launcher is `sh -c SCRIPT minga-sandbox bwrap ARGS...`.
  # It writes the filter to a private temporary file, opens it as descriptor 3 and deletes the file, and,
  # when empty placeholder directories may be left behind,
  # removes them once the last launcher for the workspace is done.
  # With neither job `bwrap` is started directly.
  @spec launch([String.t(), ...], binary() | nil, [String.t()], SandboxPolicy.t()) ::
          [String.t(), ...]
  defp launch(bwrap_argv, nil, [], _policy), do: bwrap_argv

  defp launch(bwrap_argv, filter, placeholders, policy) do
    ["/bin/sh", "-c", script(filter, placeholders, policy), "minga-sandbox" | bwrap_argv]
  end

  @spec script(binary() | nil, [String.t()], SandboxPolicy.t()) :: String.t()
  defp script(filter, placeholders, policy) do
    filter_part(filter) <> run_part(placeholders, policy)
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

  @spec run_part([String.t()], SandboxPolicy.t()) :: String.t()
  defp run_part([], _policy), do: "exec \"$@\"\n"

  defp run_part(placeholders, policy) do
    lock = SandboxBackend.shell_escape(lock_dir(policy))
    paths = Enum.map_join(placeholders, " ", &SandboxBackend.shell_escape/1)

    """
    lock=#{lock}
    mkdir -p -m 700 "$lock" 2>/dev/null
    : > "$lock/$$"
    cleanup() {
      rm -f "$lock/$$"
      for f in "$lock"/*; do
        [ -e "$f" ] || continue
        kill -0 "${f##*/}" 2>/dev/null || rm -f "$f"
      done
      if [ -z "$(ls -A "$lock" 2>/dev/null)" ]; then
        for p in #{paths}; do rmdir "$p" 2>/dev/null; done
        rmdir "$lock" 2>/dev/null
      fi
    }
    trap cleanup EXIT
    trap 'exit 143' HUP INT TERM
    "$@"
    status=$?
    exit "$status"
    """
  end

  # One lock directory per workspace, beside the temporary directory and outside everything a command can write.
  # Each running launcher leaves a file named for its pid; the placeholders go when none is left alive.
  @spec lock_dir(SandboxPolicy.t()) :: String.t()
  defp lock_dir(%SandboxPolicy{scratch_paths: [scratch | _rest], workspace: workspace}) do
    key =
      :sha256
      |> :crypto.hash(workspace)
      |> Base.url_encode64(padding: false)
      |> binary_part(0, 16)

    Path.join(scratch <> "-locks", key)
  end

  # ── Helpers ───────────────────────────────────────────────────────────────

  @spec by_depth([String.t()]) :: [String.t()]
  defp by_depth(paths), do: paths |> Enum.uniq() |> Enum.sort_by(&{length(Path.split(&1)), &1})

  @spec inside?(String.t(), String.t()) :: boolean()
  defp inside?(path, root), do: path == root or String.starts_with?(path, root <> "/")
end
