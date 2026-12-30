defmodule MingaAgent.Tools.GitSandbox do
  @moduledoc """
  Confines the Git commands the agent's Git tools run.

  The sandbox lets a command read the whole machine, so Git sees the user's own configuration (`~/.gitconfig`, the XDG Git directory and whatever they include) and identity, signing and other settings apply as they do in a terminal. Observing commands (`status`, `diff`, `log`) mount the repository read-only; `stage` and `commit` mount it read-write. See `MingaAgent.Tools.SandboxPolicy` for the rules, including the write-protected `.git/hooks` and `.git/config`.

  Signing uses the user's own configuration and key directly, as in a terminal, because credential files are readable by default (as in Claude Code and Codex). Nothing here rewrites `gpg.program`, `gpg.ssh.program` or `gpg.x509.program`. If the user puts the key's directory under `:agent_sandbox_deny_read`, signing fails inside the sandbox, as it does in Claude Code.
  """

  alias MingaAgent.Tools.SandboxBackend.Resolver, as: SandboxResolver
  alias MingaAgent.Tools.SandboxDenial
  alias MingaAgent.Tools.SandboxPolicy

  @type option ::
          {:sandbox_backend, module()}
          | {:sandbox_resolver_opts, [SandboxResolver.option()]}
          | {:home, String.t()}
          | {:xdg_config_home, String.t() | nil}

  @doc "Runs `fun` with every Git command it starts confined, or returns the refusal."
  @spec run(String.t(), SandboxPolicy.workspace_access(), [option()], (-> result)) ::
          result | {:error, String.t()}
        when result: var
  def run(git_root, access, opts, fun) when is_function(fun, 0) do
    resolver_opts = SandboxResolver.command_options(opts)

    if SandboxResolver.enabled?(resolver_opts),
      do: run_confined(git_root, access, opts, resolver_opts, fun),
      else: fun.()
  end

  @spec run_confined(
          String.t(),
          SandboxPolicy.workspace_access(),
          [option()],
          [SandboxResolver.option()],
          (-> result)
        ) :: result | {:error, String.t()}
        when result: var
  defp run_confined(git_root, access, opts, resolver_opts, fun) do
    home = opts |> Keyword.get_lazy(:home, &System.user_home!/0) |> SandboxPolicy.canonical_path()
    xdg = Keyword.get_lazy(opts, :xdg_config_home, fn -> System.get_env("XDG_CONFIG_HOME") end)

    policy_opts =
      [workspace_access: access, home: home] ++ Keyword.take(resolver_opts, [:options_server])

    with {:ok, policy} <- build_policy(git_root, policy_opts, home, xdg) do
      case run_released(confinement(policy, resolver_opts), fun) do
        {:error, message} when is_binary(message) ->
          {:error, SandboxDenial.annotate(policy, 1, message, resolver_opts)}

        result ->
          result
      end
    end
  end

  @spec run_released(Minga.Git.confinement(), (-> result)) :: result when result: var
  defp run_released(confinement, fun) do
    Minga.Git.confined(confinement, fun)
  after
    SandboxResolver.release()
  end

  @spec build_policy(String.t(), keyword(), String.t(), String.t() | nil) ::
          {:ok, SandboxPolicy.t()} | {:error, String.t()}
  defp build_policy(git_root, policy_opts, home, xdg) do
    case SandboxPolicy.for_workspace(git_root, policy_opts) do
      {:ok, policy} ->
        env = [{"HOME", home} | if(xdg, do: [{"XDG_CONFIG_HOME", xdg}], else: [])]
        {:ok, %{policy | env: policy.env ++ env}}

      {:error, {:invalid_workspace, path}} ->
        {:error, "Command not run: #{path} is not a directory"}
    end
  end

  @spec confinement(SandboxPolicy.t(), [SandboxResolver.option()]) :: Minga.Git.confinement()
  defp confinement(policy, resolver_opts) do
    fn argv ->
      case SandboxResolver.wrap_argv(policy, argv, resolver_opts) do
        {:ok, wrapped} -> {:ok, wrapped}
        {:error, refusal} -> {:error, SandboxResolver.refusal_message(refusal)}
      end
    end
  end
end
