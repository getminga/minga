defmodule MingaAgent.Tools.GitSandbox do
  @moduledoc """
  Confines the Git commands the agent's Git tools run.

  The sandbox lets a command read the whole machine, so Git sees the user's own configuration (`~/.gitconfig`, the XDG Git directory and whatever they include) and identity, signing and other settings apply as they do in a terminal. Observing commands (`status`, `diff`, `log`) mount the repository read-only; `stage` and `commit` mount it read-write. See `MingaAgent.Tools.SandboxPolicy` for the rules, including the write-protected `.git/hooks` and `.git/config`.

  Signing goes through `MingaAgent.Tools.SigningBroker` when `commit.gpgsign` is on: the user's real signing program runs outside the sandbox for exactly that call. Credential files are readable by default, as in Claude Code and Codex, so this matters when the user has put the signing key under `:agent_sandbox_deny_read`; then the signature still works and a repository hook still cannot read the key.
  """

  alias MingaAgent.Tools.SandboxBackend.Resolver, as: SandboxResolver
  alias MingaAgent.Tools.SandboxPolicy
  alias MingaAgent.Tools.SigningBroker

  @type option ::
          {:sandbox_backend, module()}
          | {:home, String.t()}
          | {:xdg_config_home, String.t() | nil}

  @doc "Runs `fun` with every Git command it starts confined, or returns the refusal."
  @spec run(String.t(), SandboxPolicy.workspace_access(), [option()], (-> result)) ::
          result | {:error, String.t()}
        when result: var
  def run(git_root, access, opts, fun) when is_function(fun, 0) do
    if SandboxResolver.enabled?(), do: run_confined(git_root, access, opts, fun), else: fun.()
  end

  @spec run_confined(String.t(), SandboxPolicy.workspace_access(), [option()], (-> result)) ::
          result | {:error, String.t()}
        when result: var
  defp run_confined(git_root, access, opts, fun) do
    home = opts |> Keyword.get_lazy(:home, &System.user_home!/0) |> SandboxPolicy.canonical_path()
    xdg = Keyword.get_lazy(opts, :xdg_config_home, fn -> System.get_env("XDG_CONFIG_HOME") end)
    host_env = [{"HOME", home}, {"XDG_CONFIG_HOME", xdg}]

    with {:ok, policy} <- build_policy(git_root, access, home, xdg),
         {:ok, broker} <- open_broker(access, git_root, home, host_env) do
      try do
        policy = with_broker(policy, broker)
        Minga.Git.confined(confinement(policy, opts), fun)
      after
        if broker, do: SigningBroker.close(broker)
      end
    end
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

  @spec confinement(SandboxPolicy.t(), [option()]) :: Minga.Git.confinement()
  defp confinement(policy, opts) do
    resolver_opts =
      case opts[:sandbox_backend] do
        nil -> []
        backend -> [backend: backend]
      end

    fn argv ->
      case SandboxResolver.wrap_argv(policy, argv, resolver_opts) do
        {:ok, wrapped} -> {:ok, wrapped}
        {:error, refusal} -> {:error, SandboxResolver.refusal_message(refusal)}
      end
    end
  end

  # ── Signing ──────────────────────────────────────────────────────────────

  @spec open_broker(SandboxPolicy.workspace_access(), String.t(), String.t(), keyword()) ::
          {:ok, SigningBroker.t() | nil} | {:error, String.t()}
  defp open_broker(:read_only, _git_root, _home, _host_env), do: {:ok, nil}

  defp open_broker(:read_write, git_root, home, host_env) do
    if config_value("commit.gpgsign", git_root, host_env, ["--type=bool"]) == "true" do
      format = signing_format(config_value("gpg.format", git_root, host_env))

      expectation = %{
        format: format,
        signing_key: config_value("user.signingkey", git_root, host_env),
        program: global_program(format, git_root, host_env)
      }

      SigningBroker.open(
        expectation,
        home,
        Enum.reject(host_env, fn {_name, value} -> is_nil(value) end)
      )
    else
      {:ok, nil}
    end
  end

  @spec with_broker(SandboxPolicy.t(), SigningBroker.t() | nil) :: SandboxPolicy.t()
  defp with_broker(policy, nil), do: policy

  defp with_broker(policy, broker) do
    additions = SigningBroker.sandbox_additions(broker)

    %{
      policy
      | env: policy.env ++ additions.env,
        extra_rw_binds: policy.extra_rw_binds ++ additions.rw_binds
    }
  end

  @spec signing_format(String.t() | nil) :: SigningBroker.format()
  defp signing_format("ssh"), do: :ssh
  defp signing_format("x509"), do: :x509
  defp signing_format(_openpgp), do: :openpgp

  # The program Minga runs outside the sandbox comes from the user's global configuration only, so a repository cannot name a program for Minga to execute.
  @spec global_program(SigningBroker.format(), String.t(), keyword()) :: String.t()
  defp global_program(format, git_root, host_env) do
    {key, default} =
      case format do
        :ssh -> {"gpg.ssh.program", "ssh-keygen"}
        :x509 -> {"gpg.x509.program", "gpgsm"}
        :openpgp -> {"gpg.program", "gpg"}
      end

    config_value(key, git_root, host_env, ["--global"]) || default
  end

  @spec config_value(String.t(), String.t(), keyword(), [String.t()]) :: String.t() | nil
  defp config_value(key, git_root, host_env, extra \\ []) do
    case git(["config", "--includes"] ++ extra ++ ["--get", key], git_root, host_env) do
      {:ok, value} -> value |> String.trim() |> then(&if(&1 == "", do: nil, else: &1))
      :error -> nil
    end
  end

  @spec git([String.t()], String.t(), keyword()) :: {:ok, String.t()} | :error
  defp git(args, git_root, host_env) do
    with exe when is_binary(exe) <- System.find_executable("git"),
         {output, 0} <- System.cmd(exe, args, cd: git_root, env: host_env, stderr_to_stdout: true) do
      {:ok, output}
    else
      _failed -> :error
    end
  end
end
