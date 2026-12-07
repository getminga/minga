defmodule MingaAgent.Tools.SandboxBackend.SandboxExec do
  @moduledoc """
  macOS sandbox backend using `sandbox-exec` with a Seatbelt (SBPL) profile passed inline with `-p`.

  Every path in the profile comes from the `SandboxPolicy`: the platform read roots, the hidden paths, the scratch directory and the writable devices are the policy's, so `SandboxPolicy.scope/1` states what the profile grants.

  The profile starts from `(deny default)`, so the command and every descendant can do only what it lists:

    1. run programs, fork, signal processes in the same sandbox, and read system information and the notification shared memory,
    2. look up a short list of system services (user and group lookups, notifications, logging). Every other service is refused, which keeps a command from asking LaunchServices, Apple Events or the keychain to act for it outside the sandbox,
    3. read what the macOS loader and common toolchains need (`/System`, `/usr`, the selected developer tools, the Homebrew and MacPorts prefixes without their `var` data) plus the policy's toolchain paths,
    4. read the workspace, and write it when the policy allows,
    5. write the policy's scratch directory (one per workspace), which the command sees as `TMPDIR`, `XDG_CONFIG_HOME` and `XDG_CACHE_HOME`,
    6. explicit extra paths, then the policy's protected paths made unwritable over the top (in SBPL the last matching rule wins).

  File metadata (`stat`) is readable everywhere, because path resolution and `getcwd` need it; file contents and directory listings outside the list are not. Unlike Bubblewrap, `sandbox-exec` cannot swap the home directory for an empty one, so a withheld home file fails with "Operation not permitted" rather than "No such file or directory". `SandboxPolicy.child_env/1` sets `GIT_CONFIG_GLOBAL=/dev/null` for an `:isolated` policy as the stand-in for the empty home, because Git treats an unreadable `~/.gitconfig` as fatal. A `:host` policy omits it and binds the user's Git configuration files read-only instead.

  Network access, including DNS through `mDNSResponder`, is refused unless the policy allows it.

  The environment is cleared with `env -i` and rebuilt from the policy allowlist and explicit `env`. Paths in the profile are canonical (symlinks resolved), because the kernel checks the resolved path.
  """

  @behaviour MingaAgent.Tools.SandboxBackend

  alias MingaAgent.Tools.SandboxBackend
  alias MingaAgent.Tools.SandboxPolicy

  @sandbox_exec_path "/usr/bin/sandbox-exec"

  @services ~w(
    com.apple.system.opendirectoryd.libinfo
    com.apple.system.notification_center
    com.apple.system.logger
    com.apple.logd
  )

  @network_services ~w(com.apple.dnssd.service com.apple.trustd com.apple.trustd.agent)

  @read_ops "file-read-data file-read-xattr"

  @impl true
  @spec available?() :: boolean()
  def available? do
    File.exists?(@sandbox_exec_path)
  end

  @impl true
  @spec wrap_argv(SandboxPolicy.t(), [String.t(), ...]) ::
          {:ok, [String.t(), ...]} | {:error, term()}
  def wrap_argv(%SandboxPolicy{} = policy, [_ | _] = argv) do
    with {:ok, scratch} <- ensure_scratch(policy) do
      {:ok,
       [@sandbox_exec_path, "-p", build_profile(policy), "/usr/bin/env", "-i"] ++
         env_assignments(policy, scratch) ++ argv}
    end
  end

  @impl true
  @spec wrap_command(SandboxPolicy.t(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def wrap_command(%SandboxPolicy{} = policy, command) when is_binary(command) do
    with {:ok, argv} <- wrap_argv(policy, ["/bin/sh", "-c", command]) do
      {:ok, SandboxBackend.shell_join(argv)}
    end
  end

  # The scratch directory persists between commands in the same workspace, as the workspace itself does, and the system's periodic cleanup of temporary files removes it once it is unused.
  @spec ensure_scratch(SandboxPolicy.t()) :: {:ok, String.t() | nil} | {:error, term()}
  defp ensure_scratch(%SandboxPolicy{scratch_paths: []}), do: {:ok, nil}

  defp ensure_scratch(%SandboxPolicy{scratch_paths: [scratch | _rest]}) do
    with :ok <- File.mkdir_p(Path.join(scratch, "tmp")),
         :ok <- File.mkdir_p(Path.join(scratch, "config")),
         :ok <- File.mkdir_p(Path.join(scratch, "cache")),
         :ok <- File.chmod(scratch, 0o700) do
      {:ok, scratch}
    else
      {:error, reason} -> {:error, {:scratch_dir, scratch, reason}}
    end
  end

  # `env -i` drops every inherited variable, so credentials in the host environment never reach the command.
  # The scratch variables come first so the allowlist and explicit `env` can override them.
  @spec env_assignments(SandboxPolicy.t(), String.t() | nil) :: [String.t()]
  defp env_assignments(%SandboxPolicy{} = policy, scratch) do
    Enum.map(scratch_env(scratch) ++ SandboxPolicy.child_env(policy), fn {name, value} ->
      name <> "=" <> value
    end)
  end

  @spec scratch_env(String.t() | nil) :: [{String.t(), String.t()}]
  defp scratch_env(nil), do: []

  defp scratch_env(scratch) do
    [
      {"TMPDIR", Path.join(scratch, "tmp") <> "/"},
      {"XDG_CONFIG_HOME", Path.join(scratch, "config")},
      {"XDG_CACHE_HOME", Path.join(scratch, "cache")}
    ]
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
      "(allow file-read-metadata)",
      "(allow file-ioctl)",
      services_clause(@services),
      root_read_clause(),
      read_clause(policy.platform_read_roots),
      hide_clause(policy.hidden_paths),
      read_clause(policy.toolchain_paths),
      workspace_clause(policy.workspace, policy.workspace_access),
      device_write_clause(policy.device_paths),
      read_write_clause(policy.scratch_paths),
      read_clause(Enum.map(policy.extra_ro_binds, fn {source, _dest} -> source end)),
      read_write_clause(Enum.map(policy.extra_rw_binds, fn {source, _dest} -> source end)),
      protect_clause(policy.protected_paths),
      network_clause(policy.allow_network)
    ]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n")
  end

  # The loader lists `/` itself, so the root directory is readable as a single entry, not as a subtree.
  @spec root_read_clause() :: String.t()
  defp root_read_clause, do: "(allow #{@read_ops} (literal \"/\"))"

  @spec read_clause([String.t()]) :: String.t()
  defp read_clause([]), do: ""
  defp read_clause(paths), do: "(allow #{@read_ops}#{filters(paths)})"

  @spec hide_clause([String.t()]) :: String.t()
  defp hide_clause([]), do: ""
  defp hide_clause(paths), do: "(deny #{@read_ops}#{filters(paths)})"

  @spec read_write_clause([String.t()]) :: String.t()
  defp read_write_clause([]), do: ""
  defp read_write_clause(paths), do: "(allow #{@read_ops} file-write*#{filters(paths)})"

  @spec workspace_clause(String.t(), SandboxPolicy.workspace_access()) :: String.t()
  defp workspace_clause(workspace, :read_write), do: read_write_clause([workspace])
  defp workspace_clause(workspace, :read_only), do: read_clause([workspace])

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
