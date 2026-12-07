defmodule MingaAgent.Tools.SandboxBackend.Availability do
  @moduledoc """
  Decides whether a sandbox backend can actually confine a command, by running one.

  Finding the executable is not enough. A container or hardened host can disable unprivileged user namespaces, and a build running under App Sandbox has `sandbox-exec` on disk but cannot use it. So the check starts a real confined command and requires its output.

  The result is cached for the life of the VM, because the answer does not change while Minga runs and a probe spawns a process. Minga must restart to notice an installed or repaired backend. The cache lives in `:persistent_term`, so reading it costs nothing on the command path.

  A probe can take up to five seconds when a backend hangs, so a process that must not block (the Session) reads `cached/1` and never calls `status/1`. `Resolver.warm/0` fills the cache from a task when Minga starts.
  """

  alias MingaAgent.Tools.SandboxPolicy

  @probe_timeout_ms 5_000
  @expected "probe-ok\n"

  @type status :: :ready | {:unavailable, String.t()}

  @doc "Returns the cached status for `backend` without probing: `:unknown` until `status/1` or a warm-up has run."
  @spec cached(module()) :: :unknown | status()
  def cached(backend) when is_atom(backend),
    do: :persistent_term.get({__MODULE__, backend}, :unknown)

  @doc "Returns the cached status for `backend`, probing it on first use. Blocks for the probe, so not for a GenServer callback."
  @spec status(module()) :: status()
  def status(backend) when is_atom(backend) do
    key = {__MODULE__, backend}

    case :persistent_term.get(key, :unknown) do
      :unknown ->
        result = probe(backend)
        :persistent_term.put(key, result)
        result

      cached ->
        cached
    end
  end

  @doc "Forgets the cached status, so the next `status/1` probes again. For tests."
  @spec reset(module()) :: :ok
  def reset(backend) when is_atom(backend) do
    :persistent_term.erase({__MODULE__, backend})
    :ok
  end

  @doc """
  Runs one confined command under `backend` and reports whether it worked. Not cached.

  The probe runs in a throwaway workspace with the default policy, the same way a real command does, and is bounded by a timeout so a hung backend cannot hold up the caller.
  """
  @spec probe(module()) :: status()
  def probe(backend) when is_atom(backend) do
    if backend.available?() do
      run_probe(backend)
    else
      {:unavailable, "#{inspect(backend)} was not found on this machine"}
    end
  end

  @spec run_probe(module()) :: status()
  defp run_probe(backend) do
    dir =
      Path.join(System.tmp_dir!(), "minga-sandbox-probe-#{System.unique_integer([:positive])}")

    File.mkdir_p!(dir)

    try do
      with {:ok, policy} <- SandboxPolicy.for_workspace(dir),
           {:ok, [exe | args]} <- backend.wrap_argv(policy, ["/bin/sh", "-c", "echo probe-ok"]) do
        run(exe, args, dir)
      else
        {:error, reason} -> {:unavailable, "could not build a sandbox: #{inspect(reason)}"}
      end
    rescue
      error -> {:unavailable, Exception.message(error)}
    after
      MingaAgent.Tools.SandboxPlaceholders.release()
      File.rm_rf(dir)
    end
  end

  @spec run(String.t(), [String.t()], String.t()) :: status()
  defp run(exe, args, dir) do
    task = Task.async(fn -> System.cmd(exe, args, stderr_to_stdout: true, cd: dir) end)

    case Task.yield(task, @probe_timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, {@expected, 0}} ->
        :ready

      {:ok, {output, status}} ->
        {:unavailable, "a test command exited #{status}: #{String.trim(output)}"}

      {:exit, reason} ->
        {:unavailable, "the test command crashed: #{inspect(reason)}"}

      nil ->
        {:unavailable, "a test command did not finish within #{@probe_timeout_ms} ms"}
    end
  end
end
