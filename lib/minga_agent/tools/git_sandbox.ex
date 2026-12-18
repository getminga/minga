defmodule MingaAgent.Tools.GitSandbox do
  @moduledoc """
  Confines the Git commands the agent's Git tools run.

  The sandbox lets a command read the whole machine, so Git sees the user's own configuration (`~/.gitconfig`, the XDG Git directory and whatever they include) and identity, signing and other settings apply as they do in a terminal. Observing commands (`status`, `diff`, `log`) mount the repository read-only; `stage` and `commit` mount it read-write. See `MingaAgent.Tools.SandboxPolicy` for the rules, including the write-protected `.git/hooks` and `.git/config`.

  Signing uses the user's own configuration and key directly, as in a terminal, because credential files are readable by default (as in Claude Code and Codex). Nothing here rewrites `gpg.program`, `gpg.ssh.program` or `gpg.x509.program`. If the user puts the key's directory under `:agent_sandbox_deny_read`, signing fails inside the sandbox, as it does in Claude Code.
  """

  alias MingaAgent.Subagent.OSWriter
  alias MingaAgent.Tools.SandboxBackend.Resolver, as: SandboxResolver
  alias MingaAgent.Tools.SandboxDenial
  alias MingaAgent.Tools.SandboxPolicy
  alias MingaAgent.Tools.Shell.Operation

  @type option ::
          {:sandbox_backend, module()}
          | {:home, String.t()}
          | {:xdg_config_home, String.t() | nil}
          | {:register_group, Operation.register_group()}

  @doc "Runs `fun` with every Git command it starts confined, or returns the refusal."
  @spec run(String.t(), SandboxPolicy.workspace_access(), [option()], (-> result)) ::
          result | {:error, String.t()}
        when result: var
  def run(git_root, access, opts, fun) when is_function(fun, 0) do
    if SandboxResolver.enabled?(),
      do: run_confined(git_root, access, opts, fun),
      else: run_unconfined(Keyword.get(opts, :register_group), fun)
  end

  @spec run_confined(String.t(), SandboxPolicy.workspace_access(), [option()], (-> result)) ::
          result | {:error, String.t()}
        when result: var
  defp run_confined(git_root, access, opts, fun) do
    home = opts |> Keyword.get_lazy(:home, &System.user_home!/0) |> SandboxPolicy.canonical_path()
    xdg = Keyword.get_lazy(opts, :xdg_config_home, fn -> System.get_env("XDG_CONFIG_HOME") end)

    with {:ok, policy} <- build_policy(git_root, access, home, xdg) do
      policy_opts = resolver_opts(opts)

      case run_released(policy, policy_opts, Keyword.get(opts, :register_group), fun) do
        {:error, message} when is_binary(message) ->
          {:error, SandboxDenial.annotate(policy, 1, message, policy_opts)}

        result ->
          result
      end
    end
  end

  @spec run_released(SandboxPolicy.t(), keyword(), Operation.register_group() | nil, (-> result)) ::
          result
        when result: var
  defp run_released(policy, opts, nil, fun) do
    Minga.Git.confined(confinement(policy, opts), fun)
  after
    SandboxResolver.release()
  end

  defp run_released(policy, opts, register, fun) do
    run_tracked(register, &SandboxResolver.wrap_tracked_argv(policy, &1, opts), fun)
  after
    SandboxResolver.release()
  end

  @spec run_unconfined(Operation.register_group() | nil, (-> result)) :: result when result: var
  defp run_unconfined(nil, fun), do: fun.()
  defp run_unconfined(register, fun), do: run_tracked(register, &{:ok, {&1, :group}}, fun)

  @spec run_tracked(
          Operation.register_group(),
          ([String.t(), ...] ->
             {:ok, {[String.t(), ...], Operation.transport()}} | {:error, term()}),
          (-> result)
        ) :: result
        when result: var
  defp run_tracked(register, confine, fun) do
    Minga.Git.System.with_command_runner(
      fn executable, args, opts, timeout ->
        deadline = System.monotonic_time(:millisecond) + timeout

        case confine.([executable | args]) do
          {:ok, {argv, transport}} -> OSWriter.git(argv, opts, deadline, register, transport)
          {:error, refusal} -> {SandboxResolver.refusal_message(refusal), 126}
        end
      end,
      fun
    )
  end

  @spec build_policy(String.t(), SandboxPolicy.workspace_access(), String.t(), String.t() | nil) ::
          {:ok, SandboxPolicy.t()} | {:error, String.t()}
  defp build_policy(git_root, access, home, xdg) do
    case SandboxPolicy.for_workspace(git_root, workspace_access: access, home: home) do
      {:ok, policy} ->
        env = [{"HOME", home} | if(xdg, do: [{"XDG_CONFIG_HOME", xdg}], else: [])]
        {:ok, %{policy | env: policy.env ++ env}}

      {:error, {:invalid_workspace, path}} ->
        {:error, "Command not run: #{path} is not a directory"}
    end
  end

  @spec resolver_opts([option()]) :: keyword()
  defp resolver_opts(opts) do
    case opts[:sandbox_backend] do
      nil -> []
      backend -> [backend: backend]
    end
  end

  @spec confinement(SandboxPolicy.t(), keyword()) :: Minga.Git.confinement()
  defp confinement(policy, resolver_opts) do
    fn argv ->
      case SandboxResolver.wrap_argv(policy, argv, resolver_opts) do
        {:ok, wrapped} -> {:ok, wrapped}
        {:error, refusal} -> {:error, SandboxResolver.refusal_message(refusal)}
      end
    end
  end
end
