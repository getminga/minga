defmodule MingaAgent.Tools.SandboxBackend.Resolver do
  @moduledoc """
  Selects the sandbox backend for the current OS and wraps commands in it.

  This is the only place that decides how a model-directed command is confined, and it fails closed: on an operating system without a backend, or when the backend binary is missing, `select/0` returns an error and the caller must refuse to run the command. There is no configuration switch that turns confinement off.

  The one exception is compile-time and test-only. When `config :minga, sandbox_test_backend: Module` is set while compiling (only `config/test.exs` does), `select/0` returns that module so suites that exercise unrelated behavior can run without a working Bubblewrap. The setting is read with `Application.compile_env/3`, so a production release cannot change it at runtime, and the module lives under `test/support`, so it is not part of a release.
  """

  alias MingaAgent.Tools.SandboxBackend.Bubblewrap
  alias MingaAgent.Tools.SandboxBackend.SandboxExec
  alias MingaAgent.Tools.SandboxPolicy

  @test_backend Application.compile_env(:minga, :sandbox_test_backend, nil)

  @type refusal :: :unsupported_platform | :backend_unavailable
  @type select_result :: {:ok, module()} | {:error, refusal(), String.t()}
  @type wrap_result :: {:ok, String.t()} | {:error, {refusal(), String.t()}}
  @type argv_result :: {:ok, [String.t(), ...]} | {:error, {refusal(), String.t()}}
  @type option :: {:backend, module()}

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
    with {:ok, backend} <- select_or_refuse(opts) do
      backend_result(backend.wrap_command(policy, command), backend)
    end
  end

  @doc "Selects the OS backend and wraps an argument vector in one step."
  @spec wrap_argv(SandboxPolicy.t(), [String.t(), ...], [option()]) :: argv_result()
  def wrap_argv(%SandboxPolicy{} = policy, [_ | _] = argv, opts \\ []) do
    with {:ok, backend} <- select_or_refuse(opts) do
      backend_result(backend.wrap_argv(policy, argv), backend)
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
      {:ok, @test_backend}
    else
      select_platform()
    end
  end

  @spec select_platform() :: select_result()
  defp select_platform do
    case :os.type() do
      {:unix, :darwin} -> check_available(SandboxExec, "sandbox-exec")
      {:unix, :linux} -> check_available(Bubblewrap, "bwrap (Bubblewrap)")
      {_family, os} -> {:error, :unsupported_platform, "No sandbox backend for #{os}"}
    end
  end

  @spec select_named(module()) :: select_result()
  defp select_named(Bubblewrap), do: check_available(Bubblewrap, "bwrap (Bubblewrap)")
  defp select_named(SandboxExec), do: check_available(SandboxExec, "sandbox-exec")

  defp select_named(backend)
       when backend == @test_backend and is_atom(backend) and backend != nil,
       do: {:ok, backend}

  defp select_named(backend),
    do: {:error, :unsupported_platform, "#{inspect(backend)} is not a sandbox backend"}

  @spec select_or_refuse([option()]) :: {:ok, module()} | {:error, {refusal(), String.t()}}
  defp select_or_refuse(opts) do
    case select(opts) do
      {:ok, backend} -> {:ok, backend}
      {:error, reason, message} -> {:error, {reason, message}}
    end
  end

  @spec backend_result({:ok, term()} | {:error, term()}, module()) ::
          {:ok, term()} | {:error, {refusal(), String.t()}}
  defp backend_result({:ok, _wrapped} = ok, _backend), do: ok

  defp backend_result({:error, reason}, backend) do
    {:error,
     {:backend_unavailable, "#{inspect(backend)} could not build a sandbox: #{inspect(reason)}"}}
  end

  @spec check_available(module(), String.t()) :: select_result()
  defp check_available(backend, name) do
    if backend.available?() do
      {:ok, backend}
    else
      {:error, :backend_unavailable,
       "Sandboxed execution needs #{name}, which is not installed or not on PATH. Install it to let the agent run commands. Minga does not run agent commands without a sandbox."}
    end
  end
end
