defmodule MingaAgent.Tools.SandboxBackend.SandboxExec do
  @moduledoc """
  macOS sandbox backend using `sandbox-exec` with a Seatbelt (SBPL) profile passed inline with `-p`.

  It enforces the same `SandboxPolicy` as the Linux backend, so `SandboxPolicy.scope/1` states what the profile grants. Like Claude Code (https://code.claude.com/docs/en/sandboxing), the whole machine is readable and almost nothing is writable. The profile starts from `(deny default)`, so the command and every descendant can do only what it lists:

    1. run programs, fork, signal processes in the same sandbox, and read system information and the notification shared memory,
    2. look up a short list of system services (user and group lookups, notifications, logging) plus the policy's `allow_mach_lookup` names (Claude Code's `allowMachLookup`). Every other service is refused, which keeps a command from asking LaunchServices, Apple Events, launchd or the keychain to act for it outside the sandbox,
    3. read every file and directory, then refuse the policy's `deny_read` paths and re-allow its `allow_read` paths (in SBPL the last matching rule wins),
    4. write the workspace when the policy allows, the per-user temporary directory (which the command sees as `TMPDIR`), the writable devices, and `allow_write` and explicit bind paths,
    5. the policy's protected and `deny_write` paths made unwritable over the top, whether or not they exist yet,
    6. the pinned paths (each repository's `.git`), every directory above a protected, `deny_write` or pinned path, and every read-denied path inside a writable directory kept in place: they cannot be renamed, deleted or replaced, because Seatbelt matches the path a file is reached by and a renamed parent would carry the file out from under its rule.

  Two things need no rule of their own, and the macOS tests check both. A hard link to a protected or read-denied file is refused, because `link` needs read and write access to its source. Pushing keystrokes into the terminal Minga was started from (`TIOCSTI`) is refused, because Seatbelt checks that `ioctl` as the `hid-control` operation, which `(deny default)` refuses; the profile repeats the deny last so no later rule can open it.

  Unlike Bubblewrap, `sandbox-exec` cannot replace a denied path with an empty one, so a denied read fails with "Operation not permitted" rather than "No such file or directory". Network access, including DNS through `mDNSResponder` and listening on localhost, is refused unless the policy allows it. `allow_local_binding` (Claude Code's `allowLocalBinding`) re-allows listening on localhost alone.

  The environment is cleared with `env -i` and rebuilt from `SandboxPolicy.child_env/1`. Paths in the profile are canonical (symlinks resolved), because the kernel checks the resolved path.
  """

  @behaviour MingaAgent.Tools.SandboxBackend

  alias MingaAgent.Tools.SandboxPolicy
  alias MingaAgent.Tools.SandboxTemp

  @sandbox_exec_path "/usr/bin/sandbox-exec"

  @services ~w(
    com.apple.system.opendirectoryd.libinfo
    com.apple.system.notification_center
    com.apple.system.logger
    com.apple.logd
  )

  @network_services ~w(com.apple.dnssd.service com.apple.trustd com.apple.trustd.agent)

  @impl true
  @spec available?() :: boolean()
  def available? do
    File.exists?(@sandbox_exec_path)
  end

  @impl true
  @spec wrap_argv(SandboxPolicy.t(), [String.t(), ...]) ::
          {:ok, [String.t(), ...]} | {:error, term()}
  def wrap_argv(%SandboxPolicy{} = policy, [_ | _] = argv) do
    with :ok <- ensure_scratch(policy) do
      {:ok,
       [@sandbox_exec_path, "-p", build_profile(policy), "/usr/bin/env", "-i"] ++
         env_assignments(policy) ++ argv}
    end
  end

  # The per-user temporary directory persists between commands, and the system's periodic cleanup of temporary files
  # removes it once it is unused. `SandboxTemp` refuses one that someone else created or replaced with a symlink.
  @spec ensure_scratch(SandboxPolicy.t()) :: :ok | {:error, term()}
  defp ensure_scratch(%SandboxPolicy{scratch_paths: paths, home: home}),
    do: SandboxTemp.ensure_all(paths, home)

  # `env -i` drops every inherited variable, then the policy's environment is set,
  # so excluded credentials never reach the command.
  @spec env_assignments(SandboxPolicy.t()) :: [String.t()]
  defp env_assignments(%SandboxPolicy{} = policy) do
    Enum.map(SandboxPolicy.child_env(policy), fn {name, value} -> name <> "=" <> value end)
  end

  @doc "Builds the SBPL profile for a policy. Pure; exposed for testing."
  @spec build_profile(SandboxPolicy.t()) :: String.t()
  def build_profile(%SandboxPolicy{} = policy) do
    [
      "(version 1)",
      "(deny default)",
      "(allow process-exec process-fork)",
      "(allow signal (target same-sandbox))",
      "(allow process-info* (target same-sandbox))",
      "(allow sysctl-read system-info)",
      "(allow ipc-posix-sem)",
      # Without the notification shared memory every `notify` check falls back to a service call.
      # Erlang then starts about 80 ms slower.
      ~s|(allow ipc-posix-shm-read-data (ipc-posix-name "apple.shm.notification_center"))|,
      # Reading is allowed everywhere by default, as in Claude Code and Codex; `deny_read` and `allow_read` follow.
      "(allow file-read*)",
      "(allow file-ioctl)",
      services_clause(@services ++ policy.allow_mach_lookup),
      deny_read_clause(policy.deny_read),
      allow_read_clause(policy.allow_read),
      write_clause(Enum.map(SandboxPolicy.write_binds(policy), fn {source, _dest} -> source end)),
      device_write_clause(policy.device_paths),
      protect_clause(Enum.uniq(policy.protected_paths ++ policy.deny_write)),
      nested_protect_clause(policy),
      network_clause(policy.allow_network),
      local_binding_clause(policy),
      unix_socket_clause(policy.allow_unix_sockets, policy.allow_all_unix_sockets),
      keep_in_place_clause(policy),
      keep_hidden_in_place_clause(policy),
      # Seatbelt checks `TIOCSTI` (typing into the terminal) as `hid-control`; `(deny default)` refuses it already.
      "(deny hid-control)"
    ]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n")
  end

  @spec deny_read_clause([String.t()]) :: String.t()
  defp deny_read_clause([]), do: ""
  defp deny_read_clause(paths), do: "(deny file-read*#{filters(paths)})"

  @spec allow_read_clause([String.t()]) :: String.t()
  defp allow_read_clause([]), do: ""
  defp allow_read_clause(paths), do: "(allow file-read*#{filters(paths)})"

  @spec write_clause([String.t()]) :: String.t()
  defp write_clause([]), do: ""
  defp write_clause(paths), do: "(allow file-write*#{filters(paths)})"

  # Devices are listed as paths. `/dev/fd` is a directory of descriptors, so it is matched as a prefix.
  @spec device_write_clause([String.t()]) :: String.t()
  defp device_write_clause([]), do: ""

  defp device_write_clause(paths) do
    {dirs, nodes} = Enum.split_with(paths, &(&1 == "/dev/fd"))
    literals = Enum.map_join(nodes, "", &" (literal #{sbpl_quote(&1)})")
    subpaths = Enum.map_join(dirs, "", &" (subpath #{sbpl_quote(&1)})")
    "(allow file-write-data#{literals}#{subpaths})"
  end

  # In SBPL the last matching rule wins, so this deny follows the workspace and extra allows.
  @spec protect_clause([String.t()]) :: String.t()
  defp protect_clause([]), do: ""
  defp protect_clause(paths), do: "(deny file-write*#{filters(paths)})"

  # The names Claude Code's runtime denies by pattern, anywhere below the working directory and whether or not they
  # exist, so a repository created by the same command cannot be given hooks or a config. The same goes for every
  # `.git` and submodule Git directory's `commondir`, `gitdir` and `config.worktree`, which point Git at another config.
  # A submodule's `refs` and `logs` are left out, so a branch named `config` or `hooks/x` still works there.
  @spec nested_protect_clause(SandboxPolicy.t()) :: String.t()
  defp nested_protect_clause(%SandboxPolicy{workspace_access: :read_only}), do: ""

  defp nested_protect_clause(%SandboxPolicy{workspace: workspace}) do
    root = "^" <> escape_regex(SandboxPolicy.canonical_path(workspace)) <> "/(.*/)?"
    names = Enum.map_join(SandboxPolicy.protected_names(), "|", &escape_regex/1)
    git_files = "(config|config\\.worktree|commondir|gitdir|hooks(/.*)?)$"

    "(deny file-write*" <>
      sbpl_regex(root <> "(#{names})(/.*)?$") <>
      sbpl_regex(root <> "\\.git/" <> git_files) <>
      " (require-all" <>
      sbpl_regex(root <> "\\.git/modules/.+/" <> git_files) <>
      " (require-not" <>
      sbpl_regex(root <> "\\.git/modules/.+/(refs|logs)/") <> ")))"
  end

  @spec sbpl_regex(String.t()) :: String.t()
  defp sbpl_regex(pattern), do: " (regex #\"#{pattern}\")"

  # A raw SBPL string cannot hold a quote, so one in a path matches any character.
  @spec escape_regex(String.t()) :: String.t()
  defp escape_regex(text) do
    ~r/[.^$*+?()\[\]{}|\\]/
    |> Regex.replace(text, "\\\\\\0")
    |> String.replace("\"", ".")
  end

  @spec services_clause([String.t()]) :: String.t()
  defp services_clause(names) do
    "(allow mach-lookup" <> Enum.map_join(names, "", &" (global-name #{sbpl_quote(&1)})") <> ")"
  end

  @spec network_clause(boolean()) :: String.t()
  defp network_clause(false), do: ""

  defp network_clause(true) do
    "(allow network* system-socket)\n" <> services_clause(@network_services)
  end

  # Claude Code's `allowLocalBinding`: with the network off, a command may listen on a localhost port, and nothing
  # else, so Mix's compile lock (Elixir 1.18+) and local test servers can start. Connecting stays refused, even to
  # the command's own listener, because Seatbelt cannot tell that apart from a service on the host's loopback.
  @spec local_binding_clause(SandboxPolicy.t()) :: String.t()
  defp local_binding_clause(%SandboxPolicy{allow_network: false, allow_local_binding: true}) do
    ~s|(allow network-bind (local ip "localhost:*"))\n| <>
      ~s|(allow network-inbound (local ip "localhost:*"))|
  end

  defp local_binding_clause(%SandboxPolicy{}), do: ""

  # A command may connect to or create the Unix sockets the policy names (Claude Code's `allowUnixSockets`), or all of
  # them (`allowAllUnixSockets`), and no others. A listed directory covers the sockets inside it.
  @spec unix_socket_clause([String.t()], boolean()) :: String.t()
  defp unix_socket_clause(_paths, true) do
    ~s|(allow system-socket (socket-domain AF_UNIX))\n| <>
      ~s|(allow network-bind (local unix-socket (path-regex #"^/")))\n| <>
      ~s|(allow network-outbound (remote unix-socket (path-regex #"^/")))|
  end

  defp unix_socket_clause([], false), do: ""

  defp unix_socket_clause(paths, false) do
    filters = Enum.map(paths, &"(subpath #{sbpl_quote(SandboxPolicy.canonical_path(&1))})")

    "(allow network-outbound" <>
      Enum.map_join(filters, "", &" (remote unix-socket #{&1})") <>
      ")\n(allow network-bind" <> Enum.map_join(filters, "", &" (local unix-socket #{&1})") <> ")"
  end

  # A rule matches the path a file is reached by, so `mv .git .git.bak` or renaming the directory that holds a protected
  # path would carry it out from under its rule. The pinned paths and every directory above a protected, `deny_write`
  # or pinned path cannot be renamed, deleted or created; `literal` names only the directory itself, so files beside it
  # can still be renamed and deleted. The protected paths themselves are already covered by their `file-write*` deny.
  # Claude Code's runtime does the same.
  @spec keep_in_place_clause(SandboxPolicy.t()) :: String.t()
  defp keep_in_place_clause(%SandboxPolicy{} = policy) do
    locked = canonical(policy.protected_paths ++ policy.deny_write ++ policy.pinned_paths)
    literals = Enum.uniq(canonical(policy.pinned_paths) ++ Enum.flat_map(locked, &ancestors/1))

    case literals do
      [] -> ""
      _ -> "(deny file-write-unlink file-write-create#{literal_filters(literals)})"
    end
  end

  # A read-denied path inside a writable directory could be renamed (`mv secrets s2 && cat s2/key`) and then read
  # under its new name, so neither it nor a directory above it can be renamed or deleted, except for any `allow_read`
  # or writable path inside it. Creating a missing parent stays allowed: a new file there is still read-denied.
  @spec keep_hidden_in_place_clause(SandboxPolicy.t()) :: String.t()
  defp keep_hidden_in_place_clause(%SandboxPolicy{} = policy) do
    roots = write_roots(policy)
    openings = canonical(policy.allow_read) ++ roots

    case hidden_in_write_roots(policy) do
      [] ->
        ""

      hidden ->
        parents = hidden |> Enum.flat_map(&ancestors/1) |> Enum.uniq()

        "(deny file-write-unlink" <>
          Enum.map_join(
            hidden,
            "",
            &hidden_filter(&1, Enum.filter(openings, fn o -> inside?(o, &1) end))
          ) <>
          literal_filters(parents) <> ")"
    end
  end

  @spec hidden_filter(String.t(), [String.t()]) :: String.t()
  defp hidden_filter(path, []), do: " (subpath #{sbpl_quote(path)})"

  defp hidden_filter(path, openings) do
    " (require-all (subpath #{sbpl_quote(path)})" <>
      Enum.map_join(openings, "", &" (require-not (subpath #{sbpl_quote(&1)}))") <> ")"
  end

  # Read-denied paths a command could otherwise rename: the ones at or below a writable directory.
  @spec hidden_in_write_roots(SandboxPolicy.t()) :: [String.t()]
  defp hidden_in_write_roots(%SandboxPolicy{} = policy) do
    roots = write_roots(policy)

    policy.deny_read
    |> canonical()
    |> Enum.filter(fn path -> Enum.any?(roots, &(path == &1 or inside?(path, &1))) end)
  end

  @spec write_roots(SandboxPolicy.t()) :: [String.t()]
  defp write_roots(policy) do
    policy
    |> SandboxPolicy.write_binds()
    |> Enum.map(fn {source, _dest} -> source end)
    |> canonical()
  end

  # Every directory above `path`, up to but not including `/`.
  @spec ancestors(String.t()) :: [String.t()]
  defp ancestors(path) do
    case Path.dirname(path) do
      "/" -> []
      parent -> [parent | ancestors(parent)]
    end
  end

  @spec inside?(String.t(), String.t()) :: boolean()
  defp inside?(path, root), do: String.starts_with?(path, root <> "/")

  @spec canonical([String.t()]) :: [String.t()]
  defp canonical(paths), do: paths |> Enum.map(&SandboxPolicy.canonical_path/1) |> Enum.uniq()

  @spec literal_filters([String.t()]) :: String.t()
  defp literal_filters(paths), do: Enum.map_join(paths, "", &" (literal #{sbpl_quote(&1)})")

  @spec filters([String.t()]) :: String.t()
  defp filters(paths) do
    paths
    |> Enum.map(&SandboxPolicy.canonical_path/1)
    |> Enum.uniq()
    |> Enum.map_join("", &" (subpath #{sbpl_quote(&1)})")
  end

  @spec sbpl_quote(String.t()) :: String.t()
  defp sbpl_quote(path) do
    escaped = path |> String.replace("\\", "\\\\") |> String.replace("\"", "\\\"")
    "\"#{escaped}\""
  end
end
