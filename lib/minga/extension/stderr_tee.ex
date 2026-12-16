defmodule Minga.Extension.StderrTee do
  @moduledoc """
  Copies everything written to `:standard_error` into a capture device while a function runs, and still delivers it to the original device.

  An in-VM `Mix.install/2` reports its failures on `:standard_error`: `Mix.shell().error/1`, Hex dependency conflicts and compiler diagnostics all go there. An install that keeps only its group leader's output would lose the actual error. Replacing the device outright would also swallow the startup compile records that `Minga.Telemetry.StartupProgress` writes there for the macOS app, so the tee forwards every request to the original device and copies only output into the capture.

  ## One owner for the registration

  The `:standard_error` name is VM-wide, so this process is the only one that takes it over and gives it back. For each session it starts a linked tee process, registers it as `:standard_error`, and afterwards registers the original device again and retires the tee. Sessions are admitted one at a time: a caller that asks while another session is active waits in a queue.

  A session counts as over only once its tee has exited, because until then the tee can still hold the name. The owner therefore admits the next caller, and forgets the original device, only after the tee's exit signal arrives. The runtime drops a dead process's registered names before it signals its links and monitors, so at that point the name is either the original device again or free, and the owner registers the original if it is free. This covers a caller that returns, raises, or is killed untrappably (every caller is monitored, and its `:DOWN` ends the session like a finish), and a tee that dies on its own mid-session.

  While a tee is alive, it and the original device are also recorded in `:persistent_term`, so an owner restarted after being killed waits for the old tee to exit and then registers the original device again.
  """

  use GenServer

  @typep waiter :: {GenServer.from(), reference(), pid()}
  @typep session :: %{
           caller: pid(),
           monitor: reference(),
           tee: pid() | nil,
           original: pid() | nil
         }
  @typep retiring :: %{tee: pid(), original: pid()}
  @typep state :: %{
           active: session() | nil,
           retiring: retiring() | nil,
           waiting: :queue.queue(waiter())
         }

  @record_key {__MODULE__, :session}

  @doc "Starts the owner, registered under this module's name."
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(_opts \\ []), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc """
  Runs `fun` with `:standard_error` output also copied into `capture`, then restores the original device.

  Waits while another process's session is active or its tee has not exited yet. Runs `fun` without a new tee when the owner is not running (before the application has started) or when the caller already has a session, whose tee keeps copying into the outer capture. Exceptions, exits and throws from `fun` propagate after the session ends.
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
    {:ok, %{active: nil, retiring: recover(), waiting: :queue.new()}}
  end

  @impl true
  def handle_call({:begin, _capture}, {caller, _tag}, %{active: %{caller: caller}} = state) do
    {:reply, :nested, state}
  end

  def handle_call({:begin, capture}, {caller, _tag}, %{active: nil, retiring: nil} = state) do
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
  def handle_info({:EXIT, tee, _reason}, state), do: {:noreply, tee_exited(tee, state)}

  # A recovered tee from a previous owner is not linked to this one, so its exit arrives as a monitor.
  def handle_info({:DOWN, _monitor, :process, tee, _reason}, %{retiring: %{tee: tee}} = state) do
    {:noreply, tee_exited(tee, state)}
  end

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

  # The record stays, so the next owner waits for the tee to exit before it trusts the registration.
  @impl true
  def terminate(_reason, %{active: %{tee: tee, original: original}}) when is_pid(tee) do
    hand_back(tee, original)
  end

  def terminate(_reason, _state), do: :ok

  # ── Sessions ────────────────────────────────────────────────────────────────

  @spec activate(pid(), reference(), pid()) :: session()
  defp activate(caller, monitor, capture) do
    {tee, original} = take_over(capture)
    %{caller: caller, monitor: monitor, tee: tee, original: original}
  end

  # Gives the name back now and admits the next waiter once the tee has exited.
  @spec end_session(state()) :: state()
  defp end_session(%{active: session} = state) do
    Process.demonitor(session.monitor, [:flush])
    state = %{state | active: nil}

    case session do
      %{tee: nil} ->
        admit_next(state)

      %{tee: tee, original: original} ->
        hand_back(tee, original)
        send(tee, :stop)
        %{state | retiring: %{tee: tee, original: original}}
    end
  end

  # Once a tee has exited it holds no name, so the original device can be registered if the name is free.
  @spec tee_exited(pid(), state()) :: state()
  defp tee_exited(tee, %{retiring: %{tee: tee, original: original}} = state) do
    reinstate(original)
    forget()
    admit_next(%{state | retiring: nil})
  end

  # The tee died while its caller still runs: the caller goes on untapped with the original device back.
  defp tee_exited(tee, %{active: %{tee: tee, original: original} = session} = state) do
    reinstate(original)
    forget()
    %{state | active: %{session | tee: nil}}
  end

  defp tee_exited(_pid, state), do: state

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
        tee = spawn_link(fn -> tee_loop(original, capture) end)
        :persistent_term.put(@record_key, {tee, original})
        Process.unregister(:standard_error)
        Process.register(tee, :standard_error)
        {tee, original}
    end
  end

  # Only undo our own registration: something else that took the name meanwhile keeps it.
  @spec hand_back(pid(), pid()) :: :ok
  defp hand_back(tee, original) do
    if Process.whereis(:standard_error) == tee do
      unregister_name()
      reinstate(original)
    end

    :ok
  end

  @spec reinstate(pid()) :: :ok
  defp reinstate(original) do
    if Process.whereis(:standard_error) == nil and Process.alive?(original) do
      Process.register(original, :standard_error)
    end

    :ok
  rescue
    # Another process registered the name between the check and the register; it keeps it.
    ArgumentError -> :ok
  end

  # The tee can exit between the lookup and the unregister, which frees the name anyway.
  @spec unregister_name() :: :ok
  defp unregister_name do
    Process.unregister(:standard_error)
    :ok
  rescue
    ArgumentError -> :ok
  end

  @spec forget() :: :ok
  defp forget do
    _erased = :persistent_term.erase(@record_key)
    :ok
  end

  # A previous owner died with a tee alive. Its tee was linked to it and is exiting, so wait for that before restoring.
  @spec recover() :: retiring() | nil
  defp recover do
    case :persistent_term.get(@record_key, nil) do
      {tee, original} ->
        hand_back(tee, original)
        Process.monitor(tee)
        %{tee: tee, original: original}

      nil ->
        nil
    end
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
