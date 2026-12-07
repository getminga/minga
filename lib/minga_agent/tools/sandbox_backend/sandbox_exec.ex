defmodule MingaAgent.Tools.SandboxBackend.SandboxExec do
  @moduledoc """
  macOS sandbox backend using `sandbox-exec` with Seatbelt (SBPL) profiles.

  Generates an allow-default SBPL profile that denies access to private user
  paths and optionally denies all network access, then allows the workspace
  path for read-write. The profile is passed inline via `-p` to avoid
  temporary file management. Overhead is approximately 8ms per invocation.

  Paths in the SBPL profile are canonicalized (symlinks resolved) because
  `sandbox-exec` evaluates canonical paths, not symlink paths.
  """

  @behaviour MingaAgent.Tools.SandboxBackend

  alias MingaAgent.Tools.SandboxBackend
  alias MingaAgent.Tools.SandboxPolicy

  @sandbox_exec_path "/usr/bin/sandbox-exec"

  @impl true
  @spec available?() :: boolean()
  def available? do
    File.exists?(@sandbox_exec_path)
  end

  @impl true
  @spec wrap_argv(SandboxPolicy.t(), [String.t(), ...]) ::
          {:ok, [String.t(), ...]} | {:error, term()}
  def wrap_argv(%SandboxPolicy{} = policy, [_ | _] = argv) do
    {:ok,
     [@sandbox_exec_path, "-p", build_profile(policy), "/usr/bin/env", "-i"] ++
       env_assignments(policy) ++ argv}
  end

  @impl true
  @spec wrap_command(SandboxPolicy.t(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def wrap_command(%SandboxPolicy{} = policy, command) when is_binary(command) do
    with {:ok, argv} <- wrap_argv(policy, ["/bin/sh", "-c", command]) do
      {:ok, SandboxBackend.shell_join(argv)}
    end
  end

  # `env -i` drops every inherited variable, so credentials in the host environment never reach the command. Only the policy allowlist and explicit `env` are passed back in.
  @spec env_assignments(SandboxPolicy.t()) :: [String.t()]
  defp env_assignments(%SandboxPolicy{env_allowlist: allowlist, env: env}) do
    inherited =
      Enum.flat_map(allowlist, fn name ->
        case System.get_env(name) do
          nil -> []
          value -> [{name, value}]
        end
      end)

    Enum.map(inherited ++ env, fn {name, value} -> name <> "=" <> value end)
  end

  @doc "Builds the SBPL profile string from a sandbox policy. Exposed for testing."
  @spec build_profile(SandboxPolicy.t()) :: String.t()
  def build_profile(%SandboxPolicy{} = policy) do
    workspace = canonical_path(policy.workspace)

    clauses = [
      "(version 1)",
      "(allow default)",
      deny_private_paths(),
      allow_toolchain(policy.toolchain_paths),
      allow_workspace(workspace, policy.workspace_access),
      allow_extra_ro(policy.extra_ro_binds),
      allow_extra_rw(policy.extra_rw_binds),
      protect_paths(policy.protected_paths),
      network_clause(policy.allow_network)
    ]

    clauses |> List.flatten() |> Enum.reject(&(&1 == "")) |> Enum.join("\n")
  end

  @spec deny_private_paths() :: String.t()
  defp deny_private_paths do
    "(deny file-read* file-write* (subpath \"/Users\") (subpath \"/private/var\") (subpath \"/var\"))"
  end

  # Toolchain paths under `/Users` (version managers, Homebrew prefixes in a home directory) are denied by the private-path rule above, so they are allowed back read-only.
  @spec allow_toolchain([String.t()]) :: [String.t()]
  defp allow_toolchain(paths) do
    Enum.map(paths, fn path ->
      "(allow file-read* (subpath #{sbpl_quote(canonical_path(path))}))"
    end)
  end

  @spec allow_workspace(String.t(), SandboxPolicy.workspace_access()) :: [String.t()]
  defp allow_workspace(workspace, :read_write) do
    ["(allow file-read* file-write* (subpath #{sbpl_quote(workspace)}))"]
  end

  defp allow_workspace(workspace, :read_only) do
    ["(allow file-read* (subpath #{sbpl_quote(workspace)}))"]
  end

  # In SBPL the last matching rule wins, so this deny follows the workspace allow.
  @spec protect_paths([String.t()]) :: [String.t()]
  defp protect_paths(paths) do
    Enum.map(paths, fn path ->
      "(deny file-write* (subpath #{sbpl_quote(canonical_path(path))}))"
    end)
  end

  @spec allow_extra_ro([{String.t(), String.t()}]) :: [String.t()]
  defp allow_extra_ro(binds) do
    Enum.map(binds, fn {source, _dest} ->
      path = canonical_path(source)
      "(allow file-read* (subpath #{sbpl_quote(path)}))"
    end)
  end

  @spec allow_extra_rw([{String.t(), String.t()}]) :: [String.t()]
  defp allow_extra_rw(binds) do
    Enum.map(binds, fn {source, _dest} ->
      path = canonical_path(source)
      "(allow file-read* file-write* (subpath #{sbpl_quote(path)}))"
    end)
  end

  @spec network_clause(boolean()) :: String.t()
  defp network_clause(true), do: ""
  defp network_clause(false), do: "(deny network*)"

  @spec sbpl_quote(String.t()) :: String.t()
  defp sbpl_quote(path) do
    escaped = String.replace(path, "\"", "\\\"")
    "\"#{escaped}\""
  end

  @spec canonical_path(String.t()) :: String.t()
  defp canonical_path(path) do
    # Expand the path and resolve symlinks for sandbox-exec compatibility.
    # /var -> /private/var on macOS, /tmp -> /private/tmp, etc.
    expanded = Path.expand(path)

    case :file.read_link_all(String.to_charlist(expanded)) do
      {:ok, target} ->
        target_str = List.to_string(target)

        if Path.type(target_str) == :absolute do
          canonical_path(target_str)
        else
          expanded
          |> Path.dirname()
          |> Path.join(target_str)
          |> canonical_path()
        end

      {:error, _} ->
        # Not a symlink. Try resolving parent components for paths like
        # /var/folders/... where /var itself is a symlink.
        resolve_parent_symlinks(expanded)
    end
  end

  @spec resolve_parent_symlinks(String.t()) :: String.t()
  defp resolve_parent_symlinks(path) do
    parts = Path.split(path)
    resolve_parts(parts, "/")
  end

  @spec resolve_parts([String.t()], String.t()) :: String.t()
  defp resolve_parts([], acc), do: acc

  defp resolve_parts([part | rest], acc) do
    candidate = Path.join(acc, part)

    resolved =
      case :file.read_link_all(String.to_charlist(candidate)) do
        {:ok, target} ->
          target_str = List.to_string(target)

          if Path.type(target_str) == :absolute do
            target_str
          else
            Path.join(acc, target_str)
          end

        {:error, _} ->
          candidate
      end

    resolve_parts(rest, resolved)
  end
end
