defmodule Minga.Extension.StderrTee do
  @moduledoc """
  Copies everything written to `:standard_error` into a capture device while a function runs, and still delivers it to the original device.

  An in-VM `Mix.install/2` reports its failures on `:standard_error`: `Mix.shell().error/1`, Hex dependency conflicts and compiler diagnostics all go there. An install that keeps only its group leader's output would lose the actual error. Replacing the device outright would also swallow the startup compile records that `Minga.Telemetry.StartupProgress` writes there for the macOS app, so the tee forwards every request to the original device and copies only output into the capture.

  ## One owner for the registration

  The `:standard_error` name is VM-wide, so this process is the only one that takes it over and gives it back. For each session it starts a linked tee process, registers it as `:standard_error`, and afterwards registers the original device again and retires the tee. Sessions are admitted one at a time: a caller that asks while another session is active waits in a queue, and this process admits it only after it has put the original device back. Because the same process restores and admits, the next session never sees a half-restored registration, whether the previous caller returned, raised, or was killed untrappably (every caller is monitored, and its `:DOWN` ends the session like a finish).

  While a session is active the original device is also recorded in `:persistent_term`, so a restarted owner registers it again if this process was killed mid-session.
  """

  use GenServer

  @typep waiter :: {GenServer.from(), reference(), pid()}
  @typep session :: %{
           caller: pid(),
           monitor: reference(),
           tee: pid() | nil,
           original: pid() | nil
         }
  @typep state :: %{active: session() | nil, waiting: :queue.queue(waiter())}

  @original_key {__MODULE__, :original}

  @doc "Starts the owner, registered under this module's name."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(_opts \\ []), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc """
  Runs `fun` with `:standard_error` output also copied into `capture`, then restores the original device.

  Waits while another process's session is active. Runs `fun` without a new tee when the owner is not running (before the application has started) or when the caller already has a session, whose tee keeps copying into the outer capture. Exceptions, exits and throws from `fun` propagate after the session ends.
  """
  @spec run(pid(), (-> result)) :: result when result: var
  def run(capture, fun) when is_pid(capture) and is_function(fun, 0) do
    case GenServer.whereis(__MODULE__) do
      nil ->
        fun.()

      owner ->
        case GenServer.call(owner, {:begin, capture}, :infinity) do
          :ok -> run_session(owner, fun)
          :nested -> fun.()
        end
    end
  end

  @spec run_session(pid(), (-> result)) :: result when result: var
  defp run_session(owner, fun) do
    fun.()
  after
    finish(owner)
  end

  # The owner also ends the session when the caller dies, so a finish that cannot reach it has nothing left to undo.
  @spec finish(pid()) :: :ok
  defp finish(owner) do
    GenServer.call(owner, :finish, :infinity)
  catch
    :exit, _reason -> :ok
  end

  # ── Server ──────────────────────────────────────────────────────────────────

  @impl true
  @spec init(:ok) :: {:ok, state()}
  def init(:ok) do
    Process.flag(:trap_exit, true)
    recover_original()
    {:ok, %{active: nil, waiting: :queue.new()}}
  end

  @impl true
  def handle_call({:begin, _capture}, {caller, _tag}, %{active: %{caller: caller}} = state) do
    {:reply, :nested, state}
  end

  def handle_call({:begin, capture}, {caller, _tag}, %{active: nil} = state) do
    {:reply, :ok, %{state | active: activate(caller, Process.monitor(caller), capture)}}
  end

  def handle_call({:begin, capture}, {caller, _tag} = from, state) do
    waiter = {from, Process.monitor(caller), capture}
    {:noreply, %{state | waiting: :queue.in(waiter, state.waiting)}}
  end

  def handle_call(:finish, {caller, _tag}, %{active: %{caller: caller}} = state) do
    {:reply, :ok, end_session(state)}
  end

  def handle_call(:finish, _from, state), do: {:reply, :ok, state}

  @impl true
  def handle_info(
        {:DOWN, monitor, :process, _pid, _reason},
        %{active: %{monitor: monitor}} = state
      ) do
    {:noreply, end_session(state)}
  end

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    waiting =
      :queue.filter(
        fn {_from, waiting_monitor, _capture} -> waiting_monitor != monitor end,
        state.waiting
      )

    {:noreply, %{state | waiting: waiting}}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl true
  def terminate(_reason, %{active: %{} = session}), do: restore(session)
  def terminate(_reason, _state), do: :ok

  # ── Sessions ────────────────────────────────────────────────────────────────

  @spec activate(pid(), reference(), pid()) :: session()
  defp activate(caller, monitor, capture) do
    {tee, original} = take_over(capture)
    %{caller: caller, monitor: monitor, tee: tee, original: original}
  end

  # Restores the original device before admitting the next waiter, so every session starts from the original.
  @spec end_session(state()) :: state()
  defp end_session(%{active: session} = state) do
    Process.demonitor(session.monitor, [:flush])
    restore(session)
    admit_next(%{state | active: nil})
  end

  @spec admit_next(state()) :: state()
  defp admit_next(state) do
    case :queue.out(state.waiting) do
      {:empty, _queue} ->
        state

      {{:value, {{caller, _tag} = from, monitor, capture}}, waiting} ->
        # Install the tee before releasing the caller, so its function never runs untapped.
        active = activate(caller, monitor, capture)
        GenServer.reply(from, :ok)
        %{state | active: active, waiting: waiting}
    end
  end

  # Registers a new tee as `:standard_error`; returns it and the device it replaced.
  # Both are nil when no device was registered.
  @spec take_over(pid()) :: {pid() | nil, pid() | nil}
  defp take_over(capture) do
    case Process.whereis(:standard_error) do
      nil ->
        {nil, nil}

      original ->
        :persistent_term.put(@original_key, original)
        tee = spawn_link(fn -> tee_loop(original, capture) end)
        Process.unregister(:standard_error)
        Process.register(tee, :standard_error)
        {tee, original}
    end
  end

  # Only undo our own registration: something else that took the name meanwhile keeps it.
  @spec restore(session()) :: :ok
  defp restore(%{tee: nil}), do: :ok

  defp restore(%{tee: tee, original: original}) do
    if Process.whereis(:standard_error) == tee do
      Process.unregister(:standard_error)
      if Process.alive?(original), do: Process.register(original, :standard_error)
    end

    _erased = :persistent_term.erase(@original_key)
    send(tee, :stop)
    :ok
  end

  # A previous owner killed mid-session took the name with it; put its original device back.
  @spec recover_original() :: :ok
  defp recover_original do
    original = :persistent_term.get(@original_key, nil)

    if is_pid(original) and Process.whereis(:standard_error) == nil and Process.alive?(original) do
      Process.register(original, :standard_error)
    end

    _erased = :persistent_term.erase(@original_key)
    :ok
  end

  # ── Tee ─────────────────────────────────────────────────────────────────────

  @spec tee_loop(pid(), pid()) :: :ok
  defp tee_loop(original, capture) do
    receive do
      {:io_request, _from, _reply_as, _request} = message ->
        answer(message, original, capture)
        tee_loop(original, capture)

      :stop ->
        drain(original, capture)
    end
  end

  # A writer that looked the name up just before the restore still gets its reply.
  @spec drain(pid(), pid()) :: :ok
  defp drain(original, capture) do
    receive do
      {:io_request, _from, _reply_as, _request} = message ->
        answer(message, original, capture)
        drain(original, capture)
    after
      0 -> :ok
    end
  end

  @spec answer({:io_request, pid(), term(), term()}, pid(), pid()) :: :ok
  defp answer({:io_request, from, reply_as, request}, original, capture) do
    copy(capture, request)
    send(from, {:io_reply, reply_as, :io.request(original, request)})
    :ok
  end

  @spec copy(pid(), term()) :: :ok
  defp copy(capture, {:requests, requests}), do: Enum.each(requests, &copy(capture, &1))

  defp copy(capture, request) when is_tuple(request) and elem(request, 0) == :put_chars do
    _reply = :io.request(capture, request)
    :ok
  end

  defp copy(_capture, _request), do: :ok
end
