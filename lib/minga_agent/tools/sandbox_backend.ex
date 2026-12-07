defmodule MingaAgent.Tools.SandboxBackend do
  @moduledoc """
  Behaviour for OS-specific sandbox backends.

  A backend translates a `SandboxPolicy` into a command prefix that confines the launched process and every descendant. `available?/0` checks whether the required binary exists. `wrap_argv/2` is the primary operation: it returns the full argument vector, executable first, so no caller has to re-quote anything. `wrap_command/2` is the same confinement rendered as one string for `/bin/sh -c`, with every argument shell-escaped.
  """

  alias MingaAgent.Tools.SandboxPolicy

  @doc "Returns true when the sandbox binary is present."
  @callback available?() :: boolean()

  @doc "Returns the argument vector that runs `argv` under confinement, executable first."
  @callback wrap_argv(SandboxPolicy.t(), [String.t(), ...]) ::
              {:ok, [String.t(), ...]} | {:error, term()}

  @doc "Wraps a shell command string, returning a string suitable for `/bin/sh -c`."
  @callback wrap_command(SandboxPolicy.t(), String.t()) :: {:ok, String.t()} | {:error, term()}

  @doc "Joins an argument vector into one `/bin/sh -c` string, single-quoting every argument."
  @spec shell_join([String.t()]) :: String.t()
  def shell_join(argv), do: Enum.map_join(argv, " ", &shell_escape/1)

  @doc "Single-quotes one argument for a POSIX shell."
  @spec shell_escape(String.t()) :: String.t()
  def shell_escape(value), do: "'" <> String.replace(value, "'", "'\\''") <> "'"
end
