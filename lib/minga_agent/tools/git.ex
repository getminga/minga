defmodule MingaAgent.Tools.Git do
  @moduledoc """
  Structured git tools for the agent.

  Wraps `Minga.Git` functions to provide clean, parseable output instead of
  raw CLI text. Each function returns a formatted string suitable for tool
  results that the model can reason about easily.

  Trusted callers can pass `:git_backend` to select the implementation of
  `Minga.Git.Backend` for both repository lookup and execution.
  """

  alias Minga.Git
  alias MingaAgent.Tools.GitSandbox
  alias MingaAgent.Tools.SandboxPolicy

  @type diff_opts :: keyword()
  @type result :: {:ok, String.t()} | {:error, String.t()}

  @sandbox_opts [:sandbox_backend, :sandbox_resolver_opts, :home, :xdg_config_home]
  @runtime_opts [:git_backend | @sandbox_opts]

  @doc """
  Returns a structured list of changed files with their status.
  """
  @spec status(String.t(), keyword()) :: result()
  def status(project_root, opts \\ []) do
    confined(project_root, :read_only, opts, &status_in/2)
  end

  @spec status_in(String.t(), module()) :: result()
  defp status_in(git_root, backend) do
    case Git.status(git_root, [], backend) do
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
    diff_opts = Keyword.drop(opts, @runtime_opts)

    confined(project_root, :read_only, opts, fn git_root, backend ->
      case Git.diff(git_root, diff_opts, backend) do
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
    log_opts = Keyword.drop(opts, @runtime_opts)

    confined(project_root, :read_only, opts, fn git_root, backend ->
      log_in(git_root, log_opts, backend)
    end)
  end

  @spec log_in(String.t(), keyword(), module()) :: result()
  defp log_in(git_root, opts, backend) do
    case Git.log(git_root, opts, backend) do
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
    confined(project_root, :read_write, opts, fn git_root, backend ->
      case Git.stage(git_root, paths, backend) do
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
    confined(project_root, :read_write, opts, fn git_root, backend ->
      case Git.commit(git_root, message, [], backend) do
        {:ok, short_hash} -> {:ok, "Committed #{short_hash}: #{message}"}
        {:error, reason} -> {:error, reason}
      end
    end)
  end

  # Every Git command an agent tool starts runs under the sandbox, including the repository hooks a commit runs.
  # See `MingaAgent.Tools.GitSandbox` for the mounts, the Git configuration the commands can read.
  @spec confined(
          String.t(),
          SandboxPolicy.workspace_access(),
          keyword(),
          (String.t(), module() -> result())
        ) :: result()
  defp confined(project_root, access, opts, fun) do
    backend = Keyword.get_lazy(opts, :git_backend, &Git.configured_backend/0)
    git_root = resolve_git_root(project_root, backend)

    GitSandbox.run(git_root, access, Keyword.take(opts, @sandbox_opts), fn ->
      fun.(git_root, backend)
    end)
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

  @spec resolve_git_root(String.t(), module()) :: String.t()
  defp resolve_git_root(project_root, backend) do
    case Git.root_for(project_root, backend) do
      {:ok, root} -> root
      :not_git -> project_root
    end
  end
end
