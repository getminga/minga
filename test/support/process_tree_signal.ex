defmodule Minga.Test.ProcessTreeSignal do
  @moduledoc """
  Tells a real-process test when a process tree is ready and when every process in it has died, without polling.

  `open!/1` makes a FIFO and starts `cat` reading it through a Port. The command under test opens the FIFO for writing
  on a spare descriptor (`exec 9>"$fifo"`, see `shell_open/1`), so every descendant it starts inherits the write end.
  A line a process writes there (`echo ready >&9`) arrives as `await_line/3`. When the last process holding the write
  end exits, the FIFO reaches end-of-file and `cat` exits, which `await_closed/2` receives: that is the signal that the
  whole tree is gone, zombies included, because the kernel closes a process's descriptors when it dies.

  The blocking open happens inside `cat`, never in the BEAM. If the command never opens the FIFO, `cat` stays blocked
  in its own process and the test fails its assertion instead of hanging the VM; on exit the FIFO is opened for reading
  and writing at once, which never blocks, so `cat` sees end-of-file and exits whether or not anything else opened it.

  Only for tests that prove the OS obeys (a process group really dies). They spawn real processes, so they are not async.
  """

  import ExUnit.Assertions

  @enforce_keys [:path, :port]
  defstruct [:path, :port, buffer: ""]

  @type t :: %__MODULE__{path: String.t(), port: port(), buffer: binary()}

  @doc "Makes a FIFO in `dir` and starts its reader. Call `close/1` (or let `on_exit` do it) when done."
  @spec open!(String.t()) :: t()
  def open!(dir),
    do: open_at!(Path.join(dir, "tree-signal-#{System.unique_integer([:positive])}"))

  @doc "Like `open!/1`, at a path chosen in advance, for a process built to open that exact path."
  @spec open_at!(String.t()) :: t()
  def open_at!(path) do
    {_output, 0} = System.cmd("mkfifo", [path])

    port =
      Port.open({:spawn_executable, System.find_executable("cat")}, [
        :binary,
        :exit_status,
        args: [path]
      ])

    signal = %__MODULE__{path: path, port: port}
    ExUnit.Callbacks.on_exit(fn -> release(path) end)
    signal
  end

  @doc "Shell text that opens the signal's write end on descriptor 9 for this shell and everything it starts."
  @spec shell_open(t()) :: String.t()
  def shell_open(%__MODULE__{path: path}), do: "exec 9>" <> shell_quote(path)

  @doc "Waits for a process in the tree to write `line`, and returns the signal with the lines after it."
  @spec await_line(t(), String.t(), timeout()) :: t()
  def await_line(%__MODULE__{} = signal, line, guard_ms \\ wait_timeout()) do
    case String.split(signal.buffer, "\n", parts: 2) do
      [^line, rest] ->
        %{signal | buffer: rest}

      [other, rest] ->
        flunk(
          "expected #{inspect(line)} from the process tree, got #{inspect(other)} (then #{inspect(rest)})"
        )

      [_partial] ->
        port = signal.port

        receive do
          {^port, {:data, data}} ->
            await_line(%{signal | buffer: signal.buffer <> data}, line, guard_ms)

          {^port, {:exit_status, _status}} ->
            flunk("the process tree died before writing #{inspect(line)}")
        after
          guard_ms -> flunk("the process tree never wrote #{inspect(line)}")
        end
    end
  end

  @doc "Asserts every process holding the write end has died. Returns any lines they wrote that were not awaited."
  @spec await_closed(t(), timeout()) :: String.t()
  def await_closed(%__MODULE__{port: port} = signal, guard_ms \\ wait_timeout()) do
    receive do
      {^port, {:data, data}} -> await_closed(%{signal | buffer: signal.buffer <> data}, guard_ms)
      {^port, {:exit_status, 0}} -> signal.buffer
      {^port, {:exit_status, status}} -> flunk("the signal reader failed with status #{status}")
    after
      guard_ms -> flunk("a process in the tree still holds the signal open")
    end
  end

  # Opening a FIFO for reading and writing never blocks, so this unblocks a reader still waiting for a writer and
  # does nothing to one that already exited. Its descriptor closes with the shell, which ends the reader.
  @spec release(String.t()) :: :ok
  defp release(path) do
    System.cmd("/bin/sh", ["-c", ~S(exec 9<>"$1"), "release", path], stderr_to_stdout: true)
    :ok
  end

  @spec shell_quote(String.t()) :: String.t()
  defp shell_quote(value), do: "'" <> String.replace(value, "'", "'\\''") <> "'"

  # Bounds a wait only so a broken test fails instead of hanging; no assertion depends on how long anything took.
  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
