defmodule MingaAgent.Tools.SandboxBackend.SandboxExec do
  @moduledoc """
  macOS sandbox backend using `sandbox-exec` with a Seatbelt (SBPL) profile passed inline with `-p`.

  It enforces the same `SandboxPolicy` as the Linux backend, so `SandboxPolicy.scope/1` states what the profile grants. Like Claude Code (https://code.claude.com/docs/en/sandboxing), the whole machine is readable and almost nothing is writable. The profile starts from `(deny default)`, so the command and every descendant can do only what it lists:

    1. run programs, fork, signal processes in the same sandbox, and read system information and the notification shared memory,
    2. look up a short list of system services (user and group lookups, notifications, logging) plus the policy's `allow_mach_lookup` names (Claude Code's `allowMachLookup`). Every other service is refused, which keeps a command from asking LaunchServices, Apple Events, launchd or the keychain to act for it outside the sandbox,
    3. read every file and directory, then refuse the policy's `deny_read` paths and re-allow its `allow_read` paths (in SBPL the last matching rule wins),
    4. write the workspace when the policy allows, the per-user temporary directory (which the command sees as `TMPDIR`), the writable devices, and `allow_write` and explicit bind paths,
    5. the policy's protected and `deny_write` paths made unwritable over the top, whether or not they exist yet.

  Unlike Bubblewrap, `sandbox-exec` cannot replace a denied path with an empty one, so a denied read fails with "Operation not permitted" rather than "No such file or directory". Network access, including DNS through `mDNSResponder`, is refused unless the policy allows it.

  The environment is cleared with `env -i` and rebuilt from `SandboxPolicy.child_env/1`. Paths in the profile are canonical (symlinks resolved), because the kernel checks the resolved path.
  """

  @behaviour MingaAgent.Tools.SandboxBackend

  alias MingaAgent.Tools.SandboxPolicy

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

  # The per-user temporary directory persists between commands, and the system's periodic cleanup of temporary files removes it once it is unused.
  @spec ensure_scratch(SandboxPolicy.t()) :: :ok | {:error, term()}
  defp ensure_scratch(%SandboxPolicy{scratch_paths: paths}) do
    Enum.reduce_while(paths, :ok, fn path, :ok ->
      with :ok <- File.mkdir_p(path), :ok <- File.chmod(path, 0o700) do
        {:cont, :ok}
      else
        {:error, reason} -> {:halt, {:error, {:scratch_dir, path, reason}}}
      end
    end)
  end

  # `env -i` drops every inherited variable, then the policy's environment is set, so excluded credentials never reach the command.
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
      network_clause(policy.allow_network),
      unix_socket_clause(policy.allow_unix_sockets)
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

  @spec services_clause([String.t()]) :: String.t()
  defp services_clause(names) do
    "(allow mach-lookup" <> Enum.map_join(names, "", &" (global-name #{sbpl_quote(&1)})") <> ")"
  end

  @spec network_clause(boolean()) :: String.t()
  defp network_clause(false), do: ""

  defp network_clause(true) do
    "(allow network* system-socket)\n" <> services_clause(@network_services)
  end

  # A command may connect to the Unix sockets the policy names (Claude Code's `allowUnixSockets`) and nothing else.
  @spec unix_socket_clause([String.t()]) :: String.t()
  defp unix_socket_clause([]), do: ""

  defp unix_socket_clause(paths) do
    "(allow network-outbound" <>
      Enum.map_join(
        paths,
        "",
        &" (remote unix-socket (path-literal #{sbpl_quote(SandboxPolicy.canonical_path(&1))}))"
      ) <>
      ")"
  end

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
