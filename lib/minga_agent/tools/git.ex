defmodule MingaAgent.Tools.Git do
  @moduledoc """
  Structured git tools for the agent.

  Wraps `Minga.Git` functions to provide clean, parseable output instead of
  raw CLI text. Each function returns a formatted string suitable for tool
  results that the model can reason about easily.
  """

  alias Minga.Git
  alias MingaAgent.Tools.SandboxBackend.Resolver, as: SandboxResolver
  alias MingaAgent.Tools.SandboxPolicy

  @type diff_opts :: keyword()
  @type result :: {:ok, String.t()} | {:error, String.t()}

  @doc """
  Returns a structured list of changed files with their status.
  """
  @spec status(String.t(), keyword()) :: result()
  def status(project_root, opts \\ []) do
    confined(project_root, :read_only, opts, fn git_root -> status_in(git_root) end)
  end

  @spec status_in(String.t()) :: result()
  defp status_in(git_root) do
    case Git.status(git_root) do
      {:ok, []} ->
        {:ok, "Working tree clean. No changes."}

      {:ok, entries} ->
        staged = Enum.filter(entries, & &1.staged)
        unstaged = Enum.reject(entries, & &1.staged)

        parts =
          [
            if(staged != [],
              do: "Staged changes:\n" <> Enum.map_join(staged, "\n", &format_status_entry/1)
            ),
            if(unstaged != [],
              do: "Unstaged changes:\n" <> Enum.map_join(unstaged, "\n", &format_status_entry/1)
            )
          ]
          |> Enum.reject(&is_nil/1)

        {:ok, Enum.join(parts, "\n\n")}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Returns the diff for a specific file or all changes.
  """
  @spec diff(String.t(), diff_opts()) :: result()
  def diff(project_root, opts \\ []) do
    {sandbox_opts, diff_opts} = Keyword.split(opts, [:sandbox_backend])

    confined(project_root, :read_only, sandbox_opts, fn git_root ->
      case Git.diff(git_root, diff_opts) do
        {:ok, ""} -> {:ok, "No differences."}
        {:ok, output} -> {:ok, output}
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  @doc """
  Returns recent commits as formatted entries.
  """
  @spec log(String.t(), keyword()) :: result()
  def log(project_root, opts \\ []) do
    {sandbox_opts, log_opts} = Keyword.split(opts, [:sandbox_backend])

    confined(project_root, :read_only, sandbox_opts, fn git_root -> log_in(git_root, log_opts) end)
  end

  @spec log_in(String.t(), keyword()) :: result()
  defp log_in(git_root, opts) do
    case Git.log(git_root, opts) do
      {:ok, []} ->
        {:ok, "No commits found."}

      {:ok, entries} ->
        formatted =
          Enum.map_join(entries, "\n", fn e ->
            "#{e.short_hash} #{e.date} #{e.author}: #{e.message}"
          end)

        {:ok, formatted}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Stages specific files.
  """
  @spec stage(String.t(), [String.t()], keyword()) :: result()
  def stage(project_root, paths, opts \\ []) when is_list(paths) do
    confined(project_root, :read_write, opts, fn git_root ->
      case Git.stage(git_root, paths) do
        :ok -> {:ok, "Staged #{Enum.count(paths)} file(s): #{Enum.join(paths, ", ")}"}
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  @doc """
  Creates a commit with the given message.

  NOTE: This does not verify git identity. When the agent commits code, it
  uses whatever git identity is currently configured. The git-identity skill
  is a human workflow tool and cannot be automated here.
  """
  @spec commit(String.t(), String.t(), keyword()) :: result()
  def commit(project_root, message, opts \\ []) do
    confined(project_root, :read_write, opts, fn git_root ->
      case Git.commit(git_root, message) do
        {:ok, short_hash} -> {:ok, "Committed #{short_hash}: #{message}"}
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  # Every Git command an agent tool starts runs under the sandbox, including the repository hooks a commit runs. The policy is the repository root: read-only for observing commands, read-write when the command changes the index or history. The user's global Git configuration is not visible inside the sandbox, so a commit receives the identity Git would have used as environment variables, resolved here by Minga and not by the confined process.
  @spec confined(String.t(), SandboxPolicy.workspace_access(), keyword(), (String.t() -> result())) ::
          result()
  defp confined(project_root, access, opts, fun) do
    git_root = resolve_git_root(project_root)

    case SandboxPolicy.for_workspace(git_root, workspace_access: access) do
      {:ok, policy} ->
        backend_opts = Keyword.take(opts, [:sandbox_backend])

        Git.confined(confinement(policy, git_root, access, backend_opts), fn -> fun.(git_root) end)

      {:error, {:invalid_workspace, path}} ->
        {:error, "Command not run: #{path} is not a directory"}
    end
  end

  @spec confinement(SandboxPolicy.t(), String.t(), SandboxPolicy.workspace_access(), keyword()) ::
          Git.confinement()
  defp confinement(policy, git_root, access, backend_opts) do
    resolver_opts =
      case backend_opts[:sandbox_backend] do
        nil -> []
        backend -> [backend: backend]
      end

    fn [git | _args] = argv ->
      policy = %{policy | env: policy.env ++ identity_env(git, git_root, access)}

      case SandboxResolver.wrap_argv(policy, argv, resolver_opts) do
        {:ok, wrapped} -> {:ok, wrapped}
        {:error, refusal} -> {:error, SandboxResolver.refusal_message(refusal)}
      end
    end
  end

  @spec identity_env(String.t(), String.t(), SandboxPolicy.workspace_access()) :: [
          {String.t(), String.t()}
        ]
  defp identity_env(_git, _git_root, :read_only), do: []

  defp identity_env(git, git_root, :read_write) do
    for {key, config} <- [name: "user.name", email: "user.email"],
        {value, 0} <- [
          System.cmd(git, ["config", "--get", config], cd: git_root, stderr_to_stdout: true)
        ],
        value = String.trim(value),
        value != "",
        var <- [
          "GIT_AUTHOR_" <> String.upcase(to_string(key)),
          "GIT_COMMITTER_" <> String.upcase(to_string(key))
        ] do
      {var, value}
    end
  end

  @spec format_status_entry(Git.status_entry()) :: String.t()
  defp format_status_entry(%{path: path, status: status}) do
    label =
      case status do
        :added -> "A"
        :modified -> "M"
        :deleted -> "D"
        :renamed -> "R"
        :copied -> "C"
        :untracked -> "?"
        :unknown -> "!"
      end

    "  #{label} #{path}"
  end

  @spec resolve_git_root(String.t()) :: String.t()
  defp resolve_git_root(project_root) do
    case Git.root_for(project_root) do
      {:ok, root} -> root
      :not_git -> project_root
    end
  end
end
