defmodule Minga.Test.FifoGate do
  @moduledoc """
  Holds a real process at a point in its script until the test releases it, without either side polling.

  The process waits with `shell_wait/1`, which reads a FIFO until end-of-file. Opening a FIFO for reading blocks until a
  writer opens it, so the process stays there until `release/1` opens the FIFO for writing and closes it again. The
  writer runs in its own OS process through a Port, so the BEAM never blocks on the FIFO; `release/1` returns once the
  waiting process has been let through. On test exit any gate still closed is opened, so no process waits forever.

  Only for tests that drive real processes, which are not async.
  """

  @enforce_keys [:path]
  defstruct [:path]

  @type t :: %__MODULE__{path: String.t()}

  @doc "Makes a closed gate in `dir`."
  @spec open!(String.t()) :: t()
  def open!(dir) do
    path = Path.join(dir, "gate-#{System.unique_integer([:positive])}")
    {_output, 0} = System.cmd("mkfifo", [path])
    ExUnit.Callbacks.on_exit(fn -> force_open(path) end)
    %__MODULE__{path: path}
  end

  @doc "Shell text that waits at the gate until it is released."
  @spec shell_wait(t()) :: String.t()
  def shell_wait(%__MODULE__{path: path}), do: "cat " <> shell_quote(path) <> " >/dev/null"

  @doc "Lets the process waiting at the gate through, and returns once it has been."
  @spec release(t()) :: :ok
  def release(%__MODULE__{path: path}) do
    port =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :binary,
        :exit_status,
        args: ["-c", ~S(exec 9>"$1"), "release", path]
      ])

    receive do
      {^port, {:exit_status, 0}} -> :ok
    after
      wait_timeout() -> ExUnit.Assertions.flunk("nothing reached the gate at #{path}")
    end
  end

  # Opening a FIFO for reading and writing never blocks; closing it again ends any read still waiting.
  @spec force_open(String.t()) :: :ok
  defp force_open(path) do
    System.cmd("/bin/sh", ["-c", ~S(exec 9<>"$1"), "release", path], stderr_to_stdout: true)
    :ok
  end

  @spec shell_quote(String.t()) :: String.t()
  defp shell_quote(value), do: "'" <> String.replace(value, "'", "'\\''") <> "'"

  # Bounds a release only so a process that never reaches its gate fails the test instead of hanging it.
  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
