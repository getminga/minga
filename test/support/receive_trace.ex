defmodule Minga.Test.ReceiveTrace do
  @moduledoc """
  Reports to the test each message a process receives, as soon as it is queued, even while the process is suspended or blocked.

  A trace must be delivered to a process on the traced process's node, so a relay on that node forwards it. Use it when the only fact to wait on is that a message reached a process, and nothing that process does afterwards can be observed.
  """

  import ExUnit.Assertions

  @typedoc "A running trace, for `await/2` and `stop/1`."
  @opaque t :: {pid(), pid(), reference()}

  @doc "Starts tracing the messages `pid` receives and returns once the trace is active."
  @spec start(pid()) :: t()
  def start(pid) when is_pid(pid) do
    ref = make_ref()
    relay = Node.spawn_link(node(pid), __MODULE__, :relay, [self(), pid, ref])
    assert_receive {^ref, :tracing}
    {relay, pid, ref}
  end

  @doc "Waits until the traced process receives a message for which `matches?` returns true."
  @spec await(t(), (term() -> boolean())) :: :ok
  def await({_relay, pid, ref} = trace, matches?) when is_function(matches?, 1) do
    assert_receive {^ref, ^pid, message}

    if matches?.(message), do: :ok, else: await(trace, matches?)
  end

  @doc """
  Returns once a message for which `matches?` returns true is in `pid`'s mailbox, for a process that is suspended or blocked and so cannot report it.

  The trace starts before the mailbox is read, so a message that arrives between the two is still seen.
  """
  @spec await_queued(pid(), (term() -> boolean())) :: :ok
  def await_queued(pid, matches?) when is_pid(pid) and is_function(matches?, 1) do
    trace = start(pid)
    {:messages, messages} = Process.info(pid, :messages)
    unless Enum.any?(messages, matches?), do: await(trace, matches?)
    stop(trace)
  end

  @doc "Ends the trace and discards the reports the test has not read."
  @spec stop(t()) :: :ok
  def stop({relay, pid, ref}) do
    Process.unlink(relay)
    monitor = Process.monitor(relay)
    send(relay, {ref, :stop})
    assert_receive {:DOWN, ^monitor, :process, ^relay, _reason}
    flush(ref, pid)
  end

  @doc false
  @spec relay(pid(), pid(), reference()) :: :ok
  def relay(test, pid, ref) do
    1 = :erlang.trace(pid, true, [:receive])
    send(test, {ref, :tracing})
    forward(test, pid, ref)
  end

  @spec forward(pid(), pid(), reference()) :: :ok
  defp forward(test, pid, ref) do
    receive do
      {:trace, ^pid, :receive, message} ->
        send(test, {ref, pid, message})
        forward(test, pid, ref)

      {^ref, :stop} ->
        :ok
    end
  end

  @spec flush(reference(), pid()) :: :ok
  defp flush(ref, pid) do
    receive do
      {^ref, ^pid, _message} -> flush(ref, pid)
    after
      0 -> :ok
    end
  end
end
