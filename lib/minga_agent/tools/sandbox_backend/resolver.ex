defmodule MingaAgent.Tools.SandboxBackend.Resolver do
  @moduledoc """
  Selects the sandbox backend for the current OS and wraps commands in it.

  This is the only place that decides how a model-directed command is confined, and it has four outcomes:

    * **Sandbox off** (`:agent_sandbox_enabled`, the default, like Claude Code's `sandbox.enabled`): nothing is wrapped. Commands run exactly as they did before the sandbox existed, with no warning.
    * **Confined**: the command runs under the backend. A backend counts as available only when `Availability` has run a real confined command under it, so a binary that exists but cannot start a sandbox is unavailable.
    * **Excluded**: a shell command that matches `:agent_sandbox_excluded_commands` runs outside the sandbox. The Session still asks for approval first.
    * **Unavailable** (an OS without a backend, or one that cannot confine): by default the command is wrapped for unconfined execution with the same environment filtering, and the Session warns once (see `unavailable_reason/1`) and has the command approved, unless the user has explicitly allowed that tool without asking (Claude Code behaves the same: an explicit `allow` rule skips the prompt, the fallback warning still shows). With `:agent_sandbox_fail_if_unavailable` set, `wrap/3` and `wrap_argv/3` return the refusal "Command not run: ...".

  In every outcome that sets `TMPDIR` (confined, excluded or fallback) the per-user temporary directory is created and checked first (`SandboxTemp`), so compilers and `mktemp` work and a directory someone else planted is refused.

  A backend that is available never falls back. If it fails to build a sandbox for one command, that command is refused with `:backend_unavailable`, which is an error for that command and not the "unsupported or unavailable" case.

  The one test-only exception is compile-time: when `config :minga, sandbox_test_backend: Module` is set while compiling (only `config/test.exs` does), `select/1` returns that module so suites that exercise unrelated behavior can run without a working Bubblewrap. It is read with `Application.compile_env/3`, so a production release cannot change it at runtime, and the module lives under `test/support`.
  """

  alias MingaAgent.Tools.SandboxBackend
  alias MingaAgent.Tools.SandboxBackend.Availability
  alias MingaAgent.Tools.SandboxBackend.Bubblewrap
  alias MingaAgent.Tools.SandboxBackend.SandboxExec
  alias MingaAgent.Tools.SandboxPlaceholders
  alias MingaAgent.Tools.SandboxPolicy
  alias MingaAgent.Tools.SandboxTemp

  @test_backend Application.compile_env(:minga, :sandbox_test_backend, nil)

  @type refusal ::
          :unsupported_platform | :backend_unavailable | :not_a_backend | :unsafe_temp_dir
  @type select_result :: {:ok, module()} | {:error, refusal(), String.t()}
  @type wrap_result :: {:ok, String.t()} | {:error, {refusal(), String.t()}}
  @type argv_result :: {:ok, [String.t(), ...]} | {:error, {refusal(), String.t()}}
  @type option :: {:backend, module()} | {:fail_if_unavailable, boolean()} | {:enabled, boolean()}
  @type shell_transport :: :group | :bubblewrap
  @typep shell_tracking :: :ordinary | {:tracked, boolean()}
  @typep launcher ::
           {:ok, {[String.t(), ...], shell_transport()}} | {:error, {refusal(), String.t()}}

  @doc """
  Returns the sandbox backend module for the current OS.

  Checks both platform support and binary availability. Pass `backend: module` to name one of the real backends explicitly (used by enforcement tests that must exercise the real mechanism).
  """
  @spec select([option()]) :: select_result()
  def select(opts \\ []) do
    case Keyword.fetch(opts, :backend) do
      {:ok, backend} -> select_named(backend)
      :error -> select_default()
    end
  end

  @doc """
  Wraps a shell command string in one step.

  A command matching the policy's `excluded_commands`, or one whose policy was widened to run unconfined after approval, is wrapped for unconfined execution.
  """
  @spec wrap(SandboxPolicy.t(), String.t(), [option()]) :: wrap_result()
  def wrap(%SandboxPolicy{} = policy, command, opts \\ []) when is_binary(command) do
    with {:ok, {script, _transport}} <- wrap_shell(policy, command, opts, :ordinary),
         do: {:ok, script}
  end

  @doc "Selects any additional lifetime admission needed by the actually chosen sandbox backend."
  @spec wrap_tracked_shell(SandboxPolicy.t(), String.t(), [option()], boolean()) ::
          {:ok, {String.t(), shell_transport()}} | {:error, {refusal(), String.t()}}
  def wrap_tracked_shell(%SandboxPolicy{} = policy, command, opts, input?),
    do: wrap_shell(policy, command, opts, {:tracked, input?})

  @spec wrap_shell(SandboxPolicy.t(), String.t(), [option()], shell_tracking()) ::
          {:ok, {String.t(), shell_transport()}} | {:error, {refusal(), String.t()}}
  defp wrap_shell(policy, command, opts, tracking) do
    if enabled?(opts) do
      argv = ["/bin/sh", "-c", command]

      launcher =
        if SandboxPolicy.runs_unconfined?(policy, command),
          do: unconfined_launcher(policy, argv),
          else: confine_argv(policy, argv, opts, tracking)

      with {:ok, {wrapped, transport}} <- launcher,
           do: {:ok, {SandboxBackend.shell_join(wrapped), transport}}
    else
      {:ok, {command, :group}}
    end
  end

  @doc """
  Selects the OS backend and wraps an argument vector in one step.

  When the backend is unsupported or unavailable and the user has not asked for refusal, the result is the unconfined argv (`env -i` with the policy's environment, then `argv`).
  """
  @spec wrap_argv(SandboxPolicy.t(), [String.t(), ...], [option()]) :: argv_result()
  def wrap_argv(%SandboxPolicy{} = policy, [_ | _] = argv, opts \\ []) do
    if enabled?(opts) do
      with {:ok, {wrapped, _transport}} <- confine_argv(policy, argv, opts, :ordinary),
           do: {:ok, wrapped}
    else
      {:ok, argv}
    end
  end

  @doc "Confines an argument vector for a custody-tracked command without opening user stdin."
  @spec wrap_tracked_argv(SandboxPolicy.t(), [String.t(), ...], [option()]) :: launcher()
  def wrap_tracked_argv(%SandboxPolicy{} = policy, [_ | _] = argv, opts) do
    if enabled?(opts),
      do: confine_argv(policy, argv, opts, {:tracked, false}),
      else: {:ok, {argv, :group}}
  end

  @spec confine_argv(SandboxPolicy.t(), [String.t(), ...], [option()], shell_tracking()) ::
          launcher()
  defp confine_argv(policy, argv, opts, tracking) do
    case select(opts) do
      {:ok, backend} ->
        with :ok <- ensure_temp(policy), do: backend_launcher(backend, policy, argv, tracking)

      {:error, reason, message} when reason in [:unsupported_platform, :backend_unavailable] ->
        if fail_if_unavailable?(opts),
          do: {:error, {reason, refused(message)}},
          else: unconfined_launcher(policy, argv)

      {:error, reason, message} ->
        {:error, {reason, message}}
    end
  end

  @spec backend_launcher(module(), SandboxPolicy.t(), [String.t(), ...], shell_tracking()) ::
          launcher()
  defp backend_launcher(Bubblewrap, policy, argv, {:tracked, input?}) do
    with {:ok, wrapped} <-
           backend_result(Bubblewrap.wrap_tracked_argv(policy, argv, input?), Bubblewrap),
         do: {:ok, {wrapped, :bubblewrap}}
  end

  defp backend_launcher(backend, policy, argv, _tracking) do
    with {:ok, wrapped} <- backend_result(backend.wrap_argv(policy, argv), backend),
         do: {:ok, {wrapped, :group}}
  end

  @spec unconfined_launcher(SandboxPolicy.t(), [String.t(), ...]) :: launcher()
  defp unconfined_launcher(policy, argv) do
    with {:ok, wrapped} <- unconfined_argv(policy, argv), do: {:ok, {wrapped, :group}}
  end

  @doc """
  The refusal `command` would get when it is spawned, so a caller can give it before asking the user to approve anything.

  `command` is the shell command, or `nil` for a tool that does not run one. Returns `nil` when the command would run: the sandbox is off or works, the user has not asked for refusal, or the command is excluded from the sandbox. This probes the backend, so a process that must not block never calls it.
  """
  @spec refusal_before_approval(String.t() | nil, [option()]) :: String.t() | nil
  def refusal_before_approval(command, opts \\ []) do
    if enabled?(opts) and fail_if_unavailable?(opts) and not excluded?(command),
      do: unavailable_refusal(select(opts))
  end

  @spec unavailable_refusal(select_result()) :: String.t() | nil
  defp unavailable_refusal({:error, reason, message})
       when reason in [:unsupported_platform, :backend_unavailable],
       do: refusal_message({reason, refused(message)})

  defp unavailable_refusal(_selection), do: nil

  @spec excluded?(String.t() | nil) :: boolean()
  defp excluded?(nil), do: false

  defp excluded?(command) do
    entries = Minga.Config.get(:agent_sandbox_excluded_commands) || []

    SandboxPolicy.excluded_command?(
      %SandboxPolicy{workspace: "/", excluded_commands: entries},
      command
    )
  end

  @spec refused(String.t()) :: String.t()
  defp refused(message),
    do: message <> " Commands are refused because agent_sandbox_fail_if_unavailable is set."

  @doc "Gives back what `wrap/3` or `wrap_argv/3` holds for the calling process. Call it once the command has ended."
  @spec release() :: :ok
  def release, do: SandboxPlaceholders.release()

  @doc """
  Why commands cannot be confined right now, or `nil` when a backend is available.

  The Session asks this before it authorizes a command-backed tool, so a fallback asks first unless the user has explicitly allowed the tool or set approval to `:none`, and uses the message in its once-per-session warning. It does not look at `:agent_sandbox_fail_if_unavailable`: with that option set the command is refused instead, and the caller decides what that means for approval.
  """
  @spec unavailable_reason([option()]) :: String.t() | nil
  def unavailable_reason(opts \\ []) do
    if enabled?(opts) do
      case select(opts) do
        {:error, _reason, message} -> message
        _available -> nil
      end
    end
  end

  @doc """
  Like `unavailable_reason/1`, but never probes, so a GenServer can call it. `{:ok, nil}` means a backend is available (or the sandbox is off), `{:ok, message}` that none can confine, and `:unknown` that the first probe has not finished (see `warm/0`).
  """
  @spec cached_unavailable_reason([option()]) :: {:ok, String.t() | nil} | :unknown
  def cached_unavailable_reason(opts \\ []) do
    if enabled?(opts), do: cached_selection(opts), else: {:ok, nil}
  end

  @spec cached_selection([option()]) :: {:ok, String.t() | nil} | :unknown
  defp cached_selection(opts) do
    case probed_backend(opts) do
      {:probed, backend, name} ->
        case Availability.cached(backend) do
          :unknown -> :unknown
          :ready -> {:ok, nil}
          {:unavailable, detail} -> {:ok, unavailable_message(name, detail)}
        end

      :not_probed ->
        case select(opts) do
          {:error, _reason, message} -> {:ok, message}
          {:ok, _backend} -> {:ok, nil}
        end
    end
  end

  @doc "Probes the platform's sandbox backend now, when the sandbox is on, so later callers find the answer cached. Blocks for the probe; run it from a task."
  @spec warm() :: :ok
  def warm do
    if enabled?() do
      case probed_backend([]) do
        {:probed, backend, _name} -> Availability.status(backend)
        :not_probed -> :ok
      end
    end

    :ok
  end

  # The real backend a probe decides about: the named one, or the platform's.
  # The test backend is trusted without a probe.
  @spec probed_backend([option()]) :: {:probed, module(), String.t()} | :not_probed
  defp probed_backend(opts) do
    case Keyword.fetch(opts, :backend) do
      {:ok, backend} -> named_probe(backend)
      :error -> if @test_backend, do: :not_probed, else: platform_probe()
    end
  end

  @spec named_probe(module()) :: {:probed, module(), String.t()} | :not_probed
  defp named_probe(Bubblewrap), do: {:probed, Bubblewrap, "bwrap (Bubblewrap)"}
  defp named_probe(SandboxExec), do: {:probed, SandboxExec, "sandbox-exec"}
  defp named_probe(_other), do: :not_probed

  @spec platform_probe() :: {:probed, module(), String.t()} | :not_probed
  defp platform_probe do
    case :os.type() do
      {:unix, :darwin} -> {:probed, SandboxExec, "sandbox-exec"}
      {:unix, :linux} -> {:probed, Bubblewrap, "bwrap (Bubblewrap)"}
      _other -> :not_probed
    end
  end

  @doc """
  True when `command` really runs under the sandbox: the sandbox is on, a backend is available and no exclusion covers the command.

  Denial notices are only truthful for a confined command.
  """
  @spec confined?(SandboxPolicy.t(), String.t(), [option()]) :: boolean()
  def confined?(%SandboxPolicy{} = policy, command, opts \\ []) do
    sandboxed?(opts) and not SandboxPolicy.runs_unconfined?(policy, command)
  end

  @doc "True when the sandbox is on and a backend is available, so a command that is not excluded really runs confined."
  @spec sandboxed?([option()]) :: boolean()
  def sandboxed?(opts \\ []), do: enabled?(opts) and unavailable_reason(opts) == nil

  @doc "True when the sandbox is switched on (`:agent_sandbox_enabled`). Off, no command is wrapped."
  @spec enabled?([option()]) :: boolean()
  def enabled?(opts \\ []) do
    case Keyword.fetch(opts, :enabled) do
      {:ok, value} -> value
      :error -> configured_flag(:agent_sandbox_enabled)
    end
  end

  @doc "True when the user asked for refusal over the unconfined fallback."
  @spec fail_if_unavailable?([option()]) :: boolean()
  def fail_if_unavailable?(opts \\ []) do
    case Keyword.fetch(opts, :fail_if_unavailable) do
      {:ok, value} -> value
      :error -> configured_flag(:agent_sandbox_fail_if_unavailable)
    end
  end

  @spec configured_flag(atom()) :: boolean()
  defp configured_flag(option) do
    Minga.Config.get(option) == true
  rescue
    # The Options agent is not started (a bare unit test). Both flags are opt-in.
    _error -> false
  catch
    :exit, _reason -> false
  end

  @spec unconfined_argv(SandboxPolicy.t(), [String.t(), ...]) :: argv_result()
  defp unconfined_argv(%SandboxPolicy{} = policy, argv) do
    with :ok <- ensure_temp(policy) do
      assignments =
        Enum.map(SandboxPolicy.child_env(policy), fn {name, value} -> name <> "=" <> value end)

      {:ok, ["/usr/bin/env", "-i" | assignments] ++ argv}
    end
  end

  # `TMPDIR` points at the per-user temporary directory whether or not a sandbox is around the command,
  # so it must exist and be ours.
  @spec ensure_temp(SandboxPolicy.t()) :: :ok | {:error, {refusal(), String.t()}}
  defp ensure_temp(%SandboxPolicy{scratch_paths: paths, home: home}) do
    case SandboxTemp.ensure_all(paths, home) do
      :ok ->
        :ok

      {:error, {:temp_dir, path, reason}} ->
        {:error,
         {:unsafe_temp_dir,
          "The temporary directory #{path} cannot be used (#{inspect(reason)}). Remove or fix it, then try again."}}
    end
  end

  @doc "Renders a refusal as the message shown to the user and the model. The command was not run."
  @spec refusal_message({refusal(), String.t()}) :: String.t()
  def refusal_message({_reason, message}) when is_binary(message) do
    "Command not run: #{message}"
  end

  @spec select_default() :: select_result()
  defp select_default do
    if @test_backend do
      check_test_backend(@test_backend)
    else
      select_platform()
    end
  end

  @spec select_platform() :: select_result()
  defp select_platform do
    case :os.type() do
      {:unix, :darwin} -> check_available(SandboxExec, "sandbox-exec")
      {:unix, :linux} -> check_available(Bubblewrap, "bwrap (Bubblewrap)")
      {_family, os} -> {:error, :unsupported_platform, "There is no sandbox backend for #{os}."}
    end
  end

  @spec select_named(module()) :: select_result()
  defp select_named(Bubblewrap), do: check_available(Bubblewrap, "bwrap (Bubblewrap)")
  defp select_named(SandboxExec), do: check_available(SandboxExec, "sandbox-exec")

  # Only a test build configures a test backend; defining this clause without one would be a guard that can never match.
  if @test_backend do
    defp select_named(@test_backend), do: check_test_backend(@test_backend)
  end

  defp select_named(backend),
    do: {:error, :not_a_backend, "#{inspect(backend)} is not a sandbox backend"}

  @spec backend_result({:ok, term()} | {:error, term()}, module()) ::
          {:ok, term()} | {:error, {refusal(), String.t()}}
  defp backend_result({:ok, _wrapped} = ok, _backend), do: ok

  defp backend_result({:error, reason}, backend) do
    detail = if is_binary(reason), do: reason, else: inspect(reason)
    {:error, {:backend_unavailable, "#{inspect(backend)} could not build a sandbox: #{detail}"}}
  end

  # The test backend is trusted without a probe. Its `available?/0` lets a suite simulate an unavailable sandbox.
  @spec check_test_backend(module()) :: select_result()
  defp check_test_backend(backend) do
    if backend.available?(),
      do: {:ok, backend},
      else:
        {:error, :backend_unavailable, unavailable_message(inspect(backend), "is not available")}
  end

  @spec check_available(module(), String.t()) :: select_result()
  defp check_available(backend, name) do
    case Availability.status(backend) do
      :ready ->
        {:ok, backend}

      {:unavailable, detail} ->
        {:error, :backend_unavailable, unavailable_message(name, detail)}
    end
  end

  @spec unavailable_message(String.t(), String.t()) :: String.t()
  defp unavailable_message(name, detail) do
    "The sandbox (#{name}) cannot confine commands here: #{detail}."
  end
end
