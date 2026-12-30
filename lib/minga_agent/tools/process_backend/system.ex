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
  alias MingaAgent.Tools.SandboxPolicy.Access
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
  # The access the command asked for (`:sandbox_access`), which the Session had approved before the call ran,
  # widens that policy for this one command.
  # A caller that already holds a policy passes it as `:sandbox`; there is no option that skips confinement.
  @spec confine(String.t(), keyword()) :: {:ok, keyword()} | {:error, String.t()}
  defp confine(cwd, opts) do
    {access, opts} = Keyword.pop(opts, :sandbox_access, Access.default())
    resolver_opts = SandboxResolver.command_options(opts)

    case {Keyword.fetch(opts, :sandbox), SandboxResolver.enabled?(resolver_opts)} do
      {_policy, false} ->
        {:ok, opts}

      {{:ok, policy}, true} ->
        widened(policy, access, opts, resolver_opts)

      {:error, true} ->
        case SandboxPolicy.for_workspace(cwd, Keyword.take(resolver_opts, [:options_server])) do
          {:ok, policy} ->
            widened(policy, access, opts, resolver_opts)

          {:error, {:invalid_workspace, path}} ->
            {:error, "Command not run: #{path} is not a directory"}
        end
    end
  end

  # `:agent_allow_unsandboxed_commands` off (Claude Code's `allowUnsandboxedCommands: false`) means no command runs
  # unconfined on request. The Session refuses such a call before asking; this refuses it again at the spawn.
  @spec widened(SandboxPolicy.t(), Access.t(), keyword(), [SandboxResolver.option()]) ::
          {:ok, keyword()} | {:error, String.t()}
  defp widened(policy, %Access{unconfined: true} = access, opts, resolver_opts) do
    if unsandboxed_allowed?(resolver_opts),
      do: {:ok, Keyword.put(opts, :sandbox, SandboxPolicy.widen(policy, access))},
      else: {:error, SandboxPolicy.unsandboxed_refusal()}
  end

  defp widened(policy, access, opts, _resolver_opts),
    do: {:ok, Keyword.put(opts, :sandbox, SandboxPolicy.widen(policy, access))}

  @spec unsandboxed_allowed?([SandboxResolver.option()]) :: boolean()
  defp unsandboxed_allowed?(resolver_opts) do
    if Keyword.has_key?(resolver_opts, :options_server),
      do: SandboxResolver.setting(resolver_opts, :agent_allow_unsandboxed_commands) == true,
      else: default_unsandboxed_allowed?()
  end

  @spec default_unsandboxed_allowed?() :: boolean()
  defp default_unsandboxed_allowed? do
    Minga.Config.get(:agent_allow_unsandboxed_commands) != false
  rescue
    _error -> true
  catch
    :exit, _reason -> true
  end
end
