defmodule MingaAgent.Tools.SandboxBackend.Bubblewrap do
  @moduledoc """
  Linux sandbox backend using Bubblewrap (`bwrap`).

  The command runs in fresh mount, PID, IPC and (unless the policy allows network) network namespaces, in its own session. Like Claude Code (https://code.claude.com/docs/en/sandboxing), the whole machine is readable and almost nothing is writable. The mount list, in order (later mounts win):

    1. the entire filesystem read-only (`--ro-bind / /`), with `/proc` and the policy's device nodes on top,
    2. every writable directory from the policy (the workspace when read-write, the per-user temporary directory, `allow_write` and explicit binds),
    3. each `deny_read` path hidden (a directory is replaced by an empty in-memory one, a file by `/dev/null`), then each `allow_read` path bound back read-only,
    4. each protected and `deny_write` path read-only over the top, so a writable directory cannot be used to change them. A protected path that does not exist yet is not bound (`--ro-bind-try`), so a command can still create it.

  The environment is cleared and rebuilt from `SandboxPolicy.child_env/1`. Every argument is passed as its own argv element, so paths and values containing spaces or quotes cannot change the command. `allow_mach_lookup` is a macOS setting and is ignored here.
  """

  @behaviour MingaAgent.Tools.SandboxBackend

  alias MingaAgent.Tools.SandboxBackend
  alias MingaAgent.Tools.SandboxPolicy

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
        with :ok <- ensure_temp_dirs(policy) do
          {:ok, [bwrap | build_args(policy)] ++ ["--" | argv]}
        end
    end
  end

  # The per-user temporary directory is the one writable place outside the workspace, so it must exist before it can be mounted.
  @spec ensure_temp_dirs(SandboxPolicy.t()) :: :ok | {:error, term()}
  defp ensure_temp_dirs(%SandboxPolicy{scratch_paths: paths}) do
    Enum.reduce_while(paths, :ok, fn path, :ok ->
      with :ok <- File.mkdir_p(path), :ok <- File.chmod(path, 0o700) do
        {:cont, :ok}
      else
        {:error, reason} -> {:halt, {:error, {:temp_dir, path, reason}}}
      end
    end)
  end

  @impl true
  @spec wrap_command(SandboxPolicy.t(), String.t()) :: {:ok, String.t()} | {:error, term()}
  def wrap_command(%SandboxPolicy{} = policy, command) when is_binary(command) do
    with {:ok, argv} <- wrap_argv(policy, ["/bin/sh", "-c", command]) do
      {:ok, SandboxBackend.shell_join(argv)}
    end
  end

  @doc "Builds the `bwrap` arguments for a policy, without the command. Pure; exposed for testing."
  @spec build_args(SandboxPolicy.t()) :: [String.t()]
  def build_args(%SandboxPolicy{} = policy) do
    ["--ro-bind", "/", "/"] ++
      Enum.flat_map(policy.device_paths, &["--dev", &1]) ++
      ["--proc", "/proc"] ++
      write_binds(policy) ++
      read_denials(policy.deny_read) ++
      read_reallowances(policy.allow_read) ++
      read_only_overlays(policy.protected_paths ++ policy.deny_write) ++
      network_flags(policy.allow_network) ++
      ~w(--unshare-pid --unshare-ipc --new-session --die-with-parent) ++
      env_flags(policy)
  end

  @spec write_binds(SandboxPolicy.t()) :: [String.t()]
  defp write_binds(policy) do
    policy
    |> SandboxPolicy.write_binds()
    |> Enum.filter(fn {source, _destination} ->
      File.exists?(SandboxPolicy.canonical_path(source))
    end)
    |> Enum.flat_map(fn {source, destination} ->
      ["--bind", SandboxPolicy.canonical_path(source), destination]
    end)
  end

  # A directory becomes an empty in-memory one and a file becomes `/dev/null`, so the path still exists and fails quietly. A path that does not exist has nothing to hide.
  @spec read_denials([String.t()]) :: [String.t()]
  defp read_denials(paths) do
    Enum.flat_map(paths, fn path ->
      cond do
        File.dir?(path) -> ["--tmpfs", path]
        File.exists?(path) -> ["--ro-bind", "/dev/null", path]
        true -> []
      end
    end)
  end

  # Re-binding from the host after the denial puts the real content back, read-only.
  @spec read_reallowances([String.t()]) :: [String.t()]
  defp read_reallowances(paths) do
    Enum.flat_map(paths, fn path ->
      if File.exists?(path), do: ["--ro-bind", path, path], else: []
    end)
  end

  # `--ro-bind-try` skips a missing path, such as a repository without a `hooks` directory.
  @spec read_only_overlays([String.t()]) :: [String.t()]
  defp read_only_overlays(paths) do
    Enum.flat_map(Enum.uniq(paths), fn path -> ["--ro-bind-try", path, path] end)
  end

  @spec network_flags(boolean()) :: [String.t()]
  defp network_flags(true), do: []
  defp network_flags(false), do: ["--unshare-net"]

  @spec env_flags(SandboxPolicy.t()) :: [String.t()]
  defp env_flags(%SandboxPolicy{} = policy) do
    [
      "--clearenv"
      | Enum.flat_map(SandboxPolicy.child_env(policy), fn {name, value} ->
          ["--setenv", name, value]
        end)
    ]
  end
end
