defmodule MingaAgent.Tools.ProcessBackend.System do
  @moduledoc """
  Production process backend for agent discovery and shell tools.

  With the sandbox on (`:agent_sandbox_enabled`), every process it starts is confined by a `MingaAgent.Tools.SandboxPolicy`. Shell commands get a policy built here; `find` and `grep` build theirs in `Find`/`Grep` through `SearchRoot.sandbox_policy/2`. A backend that cannot confine refuses the command, or falls back to an approved unconfined run (see `SandboxBackend.Resolver`). With the sandbox off, commands run as they did before it existed.
  """

  @behaviour MingaAgent.Tools.ProcessBackend

  alias MingaAgent.Tools.Find
  alias MingaAgent.Tools.Grep
  alias MingaAgent.Tools.SandboxBackend.Resolver, as: SandboxResolver
  alias MingaAgent.Tools.SandboxPolicy
  alias MingaAgent.Tools.Shell

  @impl true
  @spec find(String.t(), String.t(), map(), keyword()) :: MingaAgent.Tools.ProcessBackend.result()
  def find(pattern, path, opts, exec_opts) do
    case Keyword.fetch(exec_opts, :artifact_store) do
      {:ok, _store} -> Find.capture(pattern, path, opts, exec_opts)
      :error -> Find.execute(pattern, path, opts, exec_opts)
    end
  end

  @impl true
  @spec grep(String.t(), String.t(), map(), keyword()) :: MingaAgent.Tools.ProcessBackend.result()
  def grep(pattern, path, opts, exec_opts) do
    case Keyword.fetch(exec_opts, :artifact_store) do
      {:ok, _store} -> Grep.capture(pattern, path, opts, exec_opts)
      :error -> Grep.execute(pattern, path, opts, exec_opts)
    end
  end

  @impl true
  @spec shell(String.t(), String.t(), pos_integer(), keyword()) ::
          MingaAgent.Tools.ProcessBackend.result()
  def shell(command, cwd, timeout_secs, opts) do
    with {:ok, opts} <- confine(cwd, opts) do
      case Keyword.fetch(opts, :artifact_store) do
        {:ok, _store} -> Shell.capture(command, cwd, timeout_secs, opts)
        :error -> Shell.execute(command, cwd, timeout_secs, opts)
      end
    end
  end

  # With the sandbox on (`:agent_sandbox_enabled`), every model-directed shell command runs under a sandbox policy;
  # with it off the command runs as it did before the sandbox existed.
  # The default policy is the working directory, read-write, with no network.
  # A caller that already holds a policy (a widened one) passes it as `:sandbox`;
  # there is no option that skips confinement.
  @spec confine(String.t(), keyword()) :: {:ok, keyword()} | {:error, String.t()}
  defp confine(cwd, opts) do
    case {Keyword.fetch(opts, :sandbox), SandboxResolver.enabled?()} do
      {_policy, false} ->
        {:ok, opts}

      {{:ok, _policy}, true} ->
        {:ok, opts}

      {:error, true} ->
        case SandboxPolicy.for_workspace(cwd) do
          {:ok, policy} ->
            {:ok, Keyword.put(opts, :sandbox, policy)}

          {:error, {:invalid_workspace, path}} ->
            {:error, "Command not run: #{path} is not a directory"}
        end
    end
  end
end
