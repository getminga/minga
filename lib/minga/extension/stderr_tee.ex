defmodule Minga.Extension.StderrTee do
  @moduledoc """
  Copies everything written to `:standard_error` into a capture device while a function runs, and still delivers it to the original device.

  An in-VM `Mix.install/2` reports its failures on `:standard_error`: `Mix.shell().error/1`, Hex dependency conflicts and compiler diagnostics all go there. An install that keeps only its group leader's output would lose the actual error. Replacing the device outright would also swallow the startup compile records that `Minga.Telemetry.StartupProgress` writes there for the macOS app, so the tee forwards every request to the original device and copies only output into the capture.

  The registration is the VM-wide `:standard_error` name, so the tee is installed only for the duration of the function and the original registration comes back on every path. If the calling process dies without running its `after` clause, the tee notices through a monitor and restores the original registration itself.
  """

  @stop_timeout_ms 5_000

  @doc """
  Runs `fun` with `:standard_error` output also copied into `capture`, then restores the original device.

  Runs `fun` unchanged when no `:standard_error` is registered. Exceptions, exits and throws from `fun` propagate after the restore. Callers in different processes run one at a time, because two overlapping tees would each save the other as the original and could leave the VM with no `:standard_error`.
  """
  @spec run(pid(), (-> result)) :: result when result: var
  def run(capture, fun) when is_pid(capture) and is_function(fun, 0) do
    :global.trans({__MODULE__, self()}, fn -> run_unshared(capture, fun) end, [node()], :infinity)
  end

  @spec run_unshared(pid(), (-> result)) :: result when result: var
  defp run_unshared(capture, fun) do
    case Process.whereis(:standard_error) do
      nil -> fun.()
      original -> run_teed(original, capture, fun)
    end
  end

  @spec run_teed(pid(), pid(), (-> result)) :: result when result: var
  defp run_teed(original, capture, fun) do
    owner = self()
    tee = spawn(fn -> init(owner, original, capture) end)
    install(original, tee)

    try do
      fun.()
    after
      restore(tee, original)
      stop(tee)
    end
  end

  @spec install(pid(), pid()) :: true
  defp install(original, tee) do
    if Process.whereis(:standard_error) == original, do: Process.unregister(:standard_error)
    Process.register(tee, :standard_error)
  end

  # Only undo our own registration: something else that took the name meanwhile keeps it.
  @spec restore(pid(), pid()) :: :ok
  defp restore(tee, original) do
    if Process.whereis(:standard_error) == tee do
      Process.unregister(:standard_error)
      if Process.alive?(original), do: Process.register(original, :standard_error)
    end

    :ok
  end

  @spec stop(pid()) :: :ok
  defp stop(tee) do
    ref = Process.monitor(tee)
    send(tee, :stop)

    receive do
      {:DOWN, ^ref, :process, ^tee, _reason} -> :ok
    after
      @stop_timeout_ms ->
        Process.exit(tee, :kill)
        Process.demonitor(ref, [:flush])
        :ok
    end
  end

  @spec init(pid(), pid(), pid()) :: :ok
  defp init(owner, original, capture) do
    owner_ref = Process.monitor(owner)
    loop(owner_ref, original, capture)
  end

  @spec loop(reference(), pid(), pid()) :: :ok
  defp loop(owner_ref, original, capture) do
    receive do
      {:io_request, from, reply_as, request} ->
        copy(capture, request)
        send(from, {:io_reply, reply_as, :io.request(original, request)})
        loop(owner_ref, original, capture)

      :stop ->
        :ok

      {:DOWN, ^owner_ref, :process, _owner, _reason} ->
        restore(self(), original)
    end
  end

  @spec copy(pid(), term()) :: :ok
  defp copy(capture, {:requests, requests}), do: Enum.each(requests, &copy(capture, &1))

  defp copy(capture, request) when is_tuple(request) and elem(request, 0) == :put_chars do
    _reply = :io.request(capture, request)
    :ok
  end

  defp copy(_capture, _request), do: :ok
end
