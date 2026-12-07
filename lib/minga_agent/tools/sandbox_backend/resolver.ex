defmodule MingaAgent.Tools.SandboxBackend.Resolver do
  @moduledoc """
  Selects the sandbox backend for the current OS and wraps commands in it.

  This is the only place that decides how a model-directed command is confined. A backend counts as available only when `Availability` has run a real confined command under it, so a binary that exists but cannot start a sandbox is unavailable.

  Two outcomes are possible when no backend is available (an OS without one, or a backend that cannot confine):

    * By default the command is wrapped for **unconfined** execution: the same cleared, rebuilt environment, no sandbox. Callers do not choose this; it is visible to the user through the Session's once-per-session warning, and the Session's approval step has already asked for the command (see `unavailable_reason/1`).
    * With `:agent_sandbox_fail_if_unavailable` set, `wrap/3` and `wrap_argv/3` return the refusal `"Command not run: ..."`.

  A backend that is available never falls back. If it fails to build a sandbox for one command, that command is refused with `:backend_unavailable`, which is an error for that command and not the "unsupported or unavailable" case.

  There is no other configuration switch for confinement. The one test-only exception is compile-time: when `config :minga, sandbox_test_backend: Module` is set while compiling (only `config/test.exs` does), `select/1` returns that module so suites that exercise unrelated behavior can run without a working Bubblewrap. It is read with `Application.compile_env/3`, so a production release cannot change it at runtime, and the module lives under `test/support`.
  """

  alias MingaAgent.Tools.SandboxBackend
  alias MingaAgent.Tools.SandboxBackend.Availability
  alias MingaAgent.Tools.SandboxBackend.Bubblewrap
  alias MingaAgent.Tools.SandboxBackend.SandboxExec
  alias MingaAgent.Tools.SandboxPolicy

  @test_backend Application.compile_env(:minga, :sandbox_test_backend, nil)

  @type refusal :: :unsupported_platform | :backend_unavailable | :not_a_backend
  @type select_result :: {:ok, module()} | {:error, refusal(), String.t()}
  @type wrap_result :: {:ok, String.t()} | {:error, {refusal(), String.t()}}
  @type argv_result :: {:ok, [String.t(), ...]} | {:error, {refusal(), String.t()}}
  @type option :: {:backend, module()} | {:fail_if_unavailable, boolean()}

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

  @doc "Selects the OS backend and wraps a shell command string in one step."
  @spec wrap(SandboxPolicy.t(), String.t(), [option()]) :: wrap_result()
  def wrap(%SandboxPolicy{} = policy, command, opts \\ []) when is_binary(command) do
    with {:ok, argv} <- wrap_argv(policy, ["/bin/sh", "-c", command], opts) do
      {:ok, SandboxBackend.shell_join(argv)}
    end
  end

  @doc """
  Selects the OS backend and wraps an argument vector in one step.

  When the backend is unsupported or unavailable and the user has not asked for refusal, the result is the unconfined argv (`env -i` with the policy's environment, then `argv`).
  """
  @spec wrap_argv(SandboxPolicy.t(), [String.t(), ...], [option()]) :: argv_result()
  def wrap_argv(%SandboxPolicy{} = policy, [_ | _] = argv, opts \\ []) do
    case select(opts) do
      {:ok, backend} ->
        backend_result(backend.wrap_argv(policy, argv), backend)

      {:error, reason, message} when reason in [:unsupported_platform, :backend_unavailable] ->
        if fail_if_unavailable?(opts),
          do:
            {:error,
             {reason,
              message <> " Commands are refused because agent_sandbox_fail_if_unavailable is set."}},
          else: {:ok, unconfined_argv(policy, argv)}

      {:error, reason, message} ->
        {:error, {reason, message}}
    end
  end

  @doc """
  Why commands cannot be confined right now, or `nil` when a backend is available.

  The Session asks this before it authorizes a command-backed tool, so a fallback never starts without the user's approval, and uses the message in its once-per-session warning. It does not look at `:agent_sandbox_fail_if_unavailable`: with that option set the command is refused instead, and the caller decides what that means for approval.
  """
  @spec unavailable_reason([option()]) :: String.t() | nil
  def unavailable_reason(opts \\ []) do
    case select(opts) do
      {:ok, _backend} -> nil
      {:error, _reason, message} -> message
    end
  end

  @doc "True when the user asked for refusal over the unconfined fallback."
  @spec fail_if_unavailable?([option()]) :: boolean()
  def fail_if_unavailable?(opts \\ []) do
    case Keyword.fetch(opts, :fail_if_unavailable) do
      {:ok, value} -> value
      :error -> configured_fail_if_unavailable?()
    end
  end

  @spec configured_fail_if_unavailable?() :: boolean()
  defp configured_fail_if_unavailable? do
    Minga.Config.get(:agent_sandbox_fail_if_unavailable) == true
  rescue
    # The Options agent is not started (a bare unit test). Refusal is opt-in.
    _error -> false
  catch
    :exit, _reason -> false
  end

  @spec unconfined_argv(SandboxPolicy.t(), [String.t(), ...]) :: [String.t(), ...]
  defp unconfined_argv(%SandboxPolicy{} = policy, argv) do
    assignments =
      Enum.map(SandboxPolicy.child_env(policy), fn {name, value} -> name <> "=" <> value end)

    ["/usr/bin/env", "-i" | assignments] ++ argv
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

  defp select_named(backend)
       when backend == @test_backend and is_atom(backend) and backend != nil,
       do: check_test_backend(backend)

  defp select_named(backend),
    do: {:error, :not_a_backend, "#{inspect(backend)} is not a sandbox backend"}

  @spec backend_result({:ok, term()} | {:error, term()}, module()) ::
          {:ok, term()} | {:error, {refusal(), String.t()}}
  defp backend_result({:ok, _wrapped} = ok, _backend), do: ok

  defp backend_result({:error, reason}, backend) do
    {:error,
     {:backend_unavailable, "#{inspect(backend)} could not build a sandbox: #{inspect(reason)}"}}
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
