defmodule MingaAgent.Tools.GitSandbox do
  @moduledoc """
  Confines the Git commands the agent's Git tools run, while keeping the user's Git configuration working.

  Git in a terminal reads `~/.gitconfig`, the XDG Git directory and whatever those files include (identity, `includeIf` work and personal splits, signing settings). The agent's Git commands see the same files, read-only, so identity and settings come from the user's own configuration. Only the files Git reports as read, plus `ignore`, `attributes` and the allowed-signers file, are bound: not the rest of `~/.config/git`, which may hold a credentials file, and nothing under `~/.ssh` or `~/.gnupg`.

  Signing is brokered, never exposed. When `commit.gpgsign` is on for a commit, `MingaAgent.Tools.SigningBroker` runs the user's real signing program outside the sandbox for exactly that call, so the private key and any forwarded `ssh-agent` socket stay out of reach of repository hooks.

  Observing commands (`status`, `diff`, `log`) mount the repository read-only; `stage` and `commit` mount it read-write. See `MingaAgent.Tools.SandboxPolicy` for the mounts.
  """

  alias MingaAgent.Tools.SandboxBackend.Resolver, as: SandboxResolver
  alias MingaAgent.Tools.SandboxPolicy
  alias MingaAgent.Tools.SigningBroker

  @type option ::
          {:sandbox_backend, module()}
          | {:home, String.t()}
          | {:xdg_config_home, String.t() | nil}

  @forbidden_dirs ~w(.ssh .gnupg .aws .kube .docker)

  @doc "Runs `fun` with every Git command it starts confined, or returns the refusal."
  @spec run(String.t(), SandboxPolicy.workspace_access(), [option()], (-> result)) ::
          result | {:error, String.t()}
        when result: var
  def run(git_root, access, opts, fun) when is_function(fun, 0) do
    home = opts |> Keyword.get_lazy(:home, &System.user_home!/0) |> SandboxPolicy.canonical_path()
    xdg = Keyword.get_lazy(opts, :xdg_config_home, fn -> System.get_env("XDG_CONFIG_HOME") end)
    host_env = [{"HOME", home}, {"XDG_CONFIG_HOME", xdg}]

    with {:ok, policy} <- build_policy(git_root, access, home, xdg),
         {:ok, broker} <- open_broker(access, git_root, home, host_env) do
      try do
        policy = with_git_config(policy, git_root, home, xdg, host_env) |> with_broker(broker)
        Minga.Git.confined(confinement(policy, opts), fun)
      after
        if broker, do: SigningBroker.close(broker)
      end
    end
  end

  @spec build_policy(String.t(), SandboxPolicy.workspace_access(), String.t(), String.t() | nil) ::
          {:ok, SandboxPolicy.t()} | {:error, String.t()}
  defp build_policy(git_root, access, home, xdg) do
    case SandboxPolicy.for_workspace(git_root,
           workspace_access: access,
           home: home,
           git_config: :host
         ) do
      {:ok, policy} ->
        # Git reads the user's files at these locations, so name them even when the user relies on the default; a backend must not substitute its own.
        env = [{"HOME", home}, {"XDG_CONFIG_HOME", xdg || Path.join(home, ".config")}]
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

  # ── Git configuration ────────────────────────────────────────────────────

  @spec with_git_config(SandboxPolicy.t(), String.t(), String.t(), String.t() | nil, keyword()) ::
          SandboxPolicy.t()
  defp with_git_config(policy, git_root, home, xdg, host_env) do
    binds = config_files(git_root, home, xdg, host_env)
    %{policy | extra_ro_binds: policy.extra_ro_binds ++ binds}
  end

  # Each file is bound at the path Git will look it up by, from its real location, because dotfile managers make `~/.gitconfig` a symlink into another directory.
  @spec config_files(String.t(), String.t(), String.t() | nil, keyword()) :: [
          SandboxPolicy.bind()
        ]
  defp config_files(git_root, home, xdg, host_env) do
    xdg_git = Path.join(xdg || Path.join(home, ".config"), "git")

    defaults =
      [Path.join(home, ".gitconfig")] ++
        Enum.map(~w(config ignore attributes), &Path.join(xdg_git, &1))

    (defaults ++ included_files(git_root, host_env) ++ allowed_signers(git_root, home, host_env))
    |> Enum.uniq()
    |> Enum.map(fn path -> {SandboxPolicy.canonical_path(path), Path.expand(path)} end)
    |> Enum.filter(fn {source, dest} ->
      File.regular?(source) and under?(dest, home) and not forbidden?(source, home) and
        not forbidden?(dest, home)
    end)
    |> Enum.map(fn {source, dest} -> {source, dest} end)
  end

  # Every file Git actually read for this repository, found by asking Git itself, so `include.path` and matching `includeIf` entries are followed exactly as a terminal would.
  @spec included_files(String.t(), keyword()) :: [String.t()]
  defp included_files(git_root, host_env) do
    case git(["config", "--list", "--show-origin", "--includes", "-z"], git_root, host_env) do
      {:ok, output} ->
        output
        |> String.split(<<0>>)
        |> Enum.flat_map(fn
          "file:" <> path -> [path |> String.split("\n") |> hd()]
          _other -> []
        end)
        |> Enum.reject(&String.starts_with?(&1, git_root <> "/"))

      :error ->
        []
    end
  end

  @spec allowed_signers(String.t(), String.t(), keyword()) :: [String.t()]
  defp allowed_signers(git_root, home, host_env) do
    case config_value("gpg.ssh.allowedSignersFile", git_root, host_env) do
      nil -> []
      path -> [expand(path, home)]
    end
  end

  @spec under?(String.t(), String.t()) :: boolean()
  defp under?(path, home), do: String.starts_with?(path, home <> "/")

  @spec forbidden?(String.t(), String.t()) :: boolean()
  defp forbidden?(path, home) do
    Enum.any?(@forbidden_dirs, fn dir ->
      String.starts_with?(path, Path.join(home, dir) <> "/")
    end)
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
        extra_rw_binds: policy.extra_rw_binds ++ additions.rw_binds,
        extra_ro_binds: policy.extra_ro_binds ++ additions.ro_binds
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

  @spec expand(String.t(), String.t()) :: String.t()
  defp expand("~/" <> rest, home), do: Path.join(home, rest)
  defp expand(path, _home), do: path
end
