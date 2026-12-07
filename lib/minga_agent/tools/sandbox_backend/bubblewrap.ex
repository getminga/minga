defmodule MingaAgent.Tools.SandboxBackend.Bubblewrap do
  @moduledoc """
  Linux sandbox backend using Bubblewrap (`bwrap`).

  The command runs in fresh mount, PID, IPC and (unless the policy allows network) network namespaces, in its own session. The filesystem the command sees is built from scratch, so anything not bound below does not exist for it:

    1. a private temporary `/tmp` and an empty in-memory home directory,
    2. the read-only toolchain paths from the policy (system directories and version-manager roots),
    3. the workspace, read-write or read-only per the policy,
    4. explicit extra binds, then the policy's protected paths read-only over the top.

  Mount order matters: later mounts win, so the temporary directories come first and the workspace may live under `/tmp` or the home directory. On systems where `/bin`, `/lib` and friends are symlinks into `/usr`, the symlinks are recreated instead of bound, because binding the link target would leave `/bin/sh` missing.

  The environment is cleared and rebuilt from the policy allowlist and explicit `env`. Every argument is passed as its own argv element, so paths and values containing spaces or quotes cannot change the command.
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
        {:ok, [bwrap | build_args(policy)] ++ ["--" | argv]}
    end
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
    scratch_mounts(policy) ++
      toolchain_binds(policy.toolchain_paths) ++
      workspace_bind(policy) ++
      extra_binds("--ro-bind", policy.extra_ro_binds) ++
      extra_binds("--bind", policy.extra_rw_binds) ++
      protected_binds(policy.protected_paths) ++
      ~w(--proc /proc --dev /dev) ++
      network_flags(policy.allow_network) ++
      ~w(--unshare-pid --unshare-ipc --new-session --die-with-parent) ++
      env_flags(policy)
  end

  # An in-memory home hides everything under it that the policy does not bind back, while giving tools somewhere writable for caches.
  @spec scratch_mounts(SandboxPolicy.t()) :: [String.t()]
  defp scratch_mounts(%SandboxPolicy{home: home}) do
    base = ["--tmpfs", "/tmp"]

    if is_binary(home) and home not in ["/", "/tmp"] and File.dir?(home) do
      base ++ ["--tmpfs", home]
    else
      base
    end
  end

  @spec toolchain_binds([String.t()]) :: [String.t()]
  defp toolchain_binds([]), do: toolchain_binds(SandboxPolicy.system_roots())

  defp toolchain_binds(paths) do
    Enum.flat_map(paths, fn path ->
      case File.read_link(path) do
        {:ok, target} -> ["--symlink", target, path]
        {:error, _reason} -> existing_bind("--ro-bind", path)
      end
    end)
  end

  @spec existing_bind(String.t(), String.t()) :: [String.t()]
  defp existing_bind(flag, path) do
    if File.exists?(path), do: [flag, path, path], else: []
  end

  @spec workspace_bind(SandboxPolicy.t()) :: [String.t()]
  defp workspace_bind(%SandboxPolicy{workspace: workspace, workspace_access: :read_write}),
    do: ["--bind", workspace, workspace]

  defp workspace_bind(%SandboxPolicy{workspace: workspace, workspace_access: :read_only}),
    do: ["--ro-bind", workspace, workspace]

  @spec extra_binds(String.t(), [SandboxPolicy.bind()]) :: [String.t()]
  defp extra_binds(flag, binds) do
    Enum.flat_map(binds, fn {source, destination} ->
      [flag, SandboxPolicy.canonical_path(source), destination]
    end)
  end

  # `--ro-bind-try` skips a missing path, such as a repository without a `hooks` directory.
  @spec protected_binds([String.t()]) :: [String.t()]
  defp protected_binds(paths) do
    Enum.flat_map(paths, fn path -> ["--ro-bind-try", path, path] end)
  end

  @spec network_flags(boolean()) :: [String.t()]
  defp network_flags(true), do: []
  defp network_flags(false), do: ["--unshare-net"]

  @spec env_flags(SandboxPolicy.t()) :: [String.t()]
  defp env_flags(%SandboxPolicy{env_allowlist: allowlist, env: env}) do
    inherited =
      Enum.flat_map(allowlist, fn name ->
        case System.get_env(name) do
          nil -> []
          value -> [{name, value}]
        end
      end)

    [
      "--clearenv"
      | Enum.flat_map(inherited ++ env, fn {name, value} -> ["--setenv", name, value] end)
    ]
  end
end
