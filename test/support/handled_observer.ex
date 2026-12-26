defmodule Minga.Test.HandledObserver do
  @moduledoc """
  Reports each message a GenServer finishes handling, through an OTP `:sys` debug hook.

  The hook runs inside the server right after its callback returns, so every effect of that callback has already happened when the test hears about it. A test waits on these reports instead of polling the server.
  """

  import ExUnit.Assertions

  # Extension suites load this file on its own through `editor_case.ex`, so it sets its own call timeout instead of
  # reading the suite's through `Minga.Test.Call`; a short one fails a correct test on a busy machine.
  @call_timeout 30_000

  @typedoc "Identifies one installed hook, for `unobserve/2`."
  @opaque hook :: {module(), reference()}

  @doc """
  Installs a hook on `server` that sends `{:handled, pid, message, state}` to the calling process after each handled message. For a call or cast, `message` is the request without its `GenServer` envelope.
  """
  @spec observe(GenServer.server()) :: hook()
  def observe(server) do
    install(server, {:handled, GenServer.whereis(server)})
  end

  @doc "Removes a hook installed by `observe/1` and discards the reports the test has not read."
  @spec unobserve(GenServer.server(), hook()) :: :ok
  def unobserve(server, hook) do
    pid = GenServer.whereis(server)
    remove(server, hook)
    flush(:handled, pid)
  end

  @doc """
  Kills a supervised `child` and returns once its supervisor has handled the exit, so any restart has already happened.
  """
  @spec kill_and_await_restart(pid()) :: :ok
  def kill_and_await_restart(child) when is_pid(child) do
    await_restart(child, fn -> Process.exit(child, :kill) end)
  end

  @doc """
  Runs `stop`, which must end the supervised `child`, and returns once the child's supervisor has handled its exit, so any restart has already happened.
  """
  @spec await_restart(pid(), (-> term())) :: :ok
  def await_restart(child, stop) when is_pid(child) and is_function(stop, 0) do
    {:dictionary, dictionary} = Process.info(child, :dictionary)
    [parent | _ancestors] = Keyword.fetch!(dictionary, :"$ancestors")
    supervisor = GenServer.whereis(parent)
    hook = observe(supervisor)
    monitor = Process.monitor(child)
    stop.()
    assert_receive {:DOWN, ^monitor, :process, ^child, reason}
    assert_receive {:handled, ^supervisor, {:EXIT, ^child, ^reason}, _state}
    unobserve(supervisor, hook)
  end

  @doc """
  Returns the first truthy result of `fun` applied to the server's state, waiting on handled messages until one leaves a matching state.

  The hook is installed before the current state is read, so a change that lands between the two is still seen. The read sends a marker from inside the server: reports that arrive before it describe states the read already covers and are discarded, and reports after it are kept, so a message handled just after the read still wakes the wait. `fun` returns `nil` or `false` for a state that does not match yet, and must not depend on anything but the state.

  `opts` takes `:timeout` in milliseconds (defaulting to ExUnit's `:assert_receive_timeout`) and `:message`, the failure message if the deadline expires before `fun` matches.

  Requests the calling process makes itself are not reported, so `fun` may call the server without waking the wait.
  """
  @spec await(GenServer.server(), (term() -> result), keyword()) :: result when result: term()
  def await(server, fun, opts \\ []) when is_function(fun, 1) do
    ref = make_ref()
    id = install(server, {__MODULE__, ref})
    deadline = deadline(opts)
    message = Keyword.get(opts, :message, "no handled message satisfied the condition")

    try do
      state = read_state(server, ref)

      case fun.(state) do
        empty when empty in [nil, false] -> await_handled(ref, fun, deadline, message)
        result -> result
      end
    after
      remove(server, id)
      flush(__MODULE__, ref)
    end
  end

  @doc """
  Returns the first truthy result of `check`, running it again each time one of `servers` finishes handling a message.

  Use it when the condition reads more than one process: list every process whose handled messages can change the answer. The hooks are installed before the first check, so a change that lands during the check runs it again. `opts` takes `:timeout` in milliseconds (defaulting to ExUnit's `:assert_receive_timeout`) and `:message`, the failure message if no change ever satisfies `check`: a string, or a zero-arity function called only on failure so it can describe the state the wait gave up on.

  Requests the calling process makes itself are not reported, so `check` may call the servers without waking the wait.
  """
  @spec await_any([GenServer.server()], (-> result), keyword()) :: result when result: term()
  def await_any(servers, check, opts \\ []) when is_list(servers) and is_function(check, 0) do
    ref = make_ref()
    hooks = Enum.map(Enum.uniq(servers), &{&1, install(&1, {:changed, ref})})
    message = Keyword.get(opts, :message, "no handled message satisfied the condition")
    deadline = deadline(opts)

    try do
      flush(__MODULE__, ref)
      await_check(ref, check, message, deadline)
    after
      Enum.each(hooks, fn {server, id} -> remove(server, id) end)
      flush(__MODULE__, ref)
    end
  end

  # Reads the state inside the server, which also sends a marker from there. A server's messages arrive in the order
  # it sent them, so reports before the marker describe states this read already covers and are discarded, while
  # reports after it, of messages handled once the read returned, are kept for the wait.
  @spec read_state(GenServer.server(), reference()) :: term()
  defp read_state(server, ref) do
    test = self()

    state =
      :sys.replace_state(
        server,
        fn state ->
          send(test, {__MODULE__, ref, :read})
          state
        end,
        @call_timeout
      )

    discard_until_read(ref)
    state
  end

  @spec discard_until_read(reference()) :: :ok
  defp discard_until_read(ref) do
    receive do
      {__MODULE__, ^ref, :read} -> :ok
      {__MODULE__, ^ref, _message, _state} -> discard_until_read(ref)
    end
  end

  @spec install(GenServer.server(), {term(), term()}) :: hook()
  defp install(server, {tag, key}) do
    test = self()

    # Calls and casts arrive wrapped; the report carries the request itself. A `handle_continue/2`
    # that follows a callback is reported again, with `:continue` as its message. A waiting test's own
    # calls are skipped, so a check that calls the server does not wake its own wait.
    own = if tag != :handled, do: test

    hook = fn
      _acc, {:in, {:"$gen_call", {^own, _tag}, _message}}, _name -> :own
      _acc, {:in, {:"$gen_call", _from, message}}, _name -> {:in, message}
      _acc, {:in, {:"$gen_cast", message}}, _name -> {:in, message}
      _acc, {:in, message}, _name -> {:in, message}
      :own, {:noreply, _state}, _name -> :reported
      :own, {:out, _reply, _to, _state}, _name -> :reported
      acc, {:noreply, state}, _name -> report(test, {tag, key}, acc, state)
      acc, {:out, _reply, _to, state}, _name -> report(test, {tag, key}, acc, state)
      acc, _event, _name -> acc
    end

    # The id form keeps `:sys` from mistaking a two-element hook state for an id-tagged hook.
    id = {__MODULE__, make_ref()}
    :ok = :sys.install(server, {id, hook, nil})
    id
  end

  @spec report(pid(), {term(), term()}, term(), term()) :: :reported
  defp report(test, {:changed, ref}, _acc, _state) do
    # await_any checks the current states itself. A snapshot here only copies state into another process.
    send(test, {__MODULE__, ref, :changed, nil})
    :reported
  end

  defp report(test, {tag, key}, acc, state) do
    message =
      case acc do
        {:in, message} -> message
        _continued -> :continue
      end

    send(test, {tag, key, message, state})
    :reported
  end

  @spec await_handled(
          reference(),
          (term() -> result),
          integer(),
          String.t() | (-> String.t())
        ) :: result
        when result: term()
  defp await_handled(ref, fun, deadline, message) do
    remaining = remaining_timeout(deadline)

    if remaining == 0 do
      flunk(failure_message(message))
    else
      receive do
        {__MODULE__, ^ref, _message, state} ->
          case fun.(state) do
            empty when empty in [nil, false] -> await_handled(ref, fun, deadline, message)
            result -> result
          end
      after
        remaining -> flunk(failure_message(message))
      end
    end
  end

  @spec await_check(reference(), (-> result), String.t() | (-> String.t()), integer()) :: result
        when result: term()
  defp await_check(ref, check, message, deadline) do
    case check.() do
      empty when empty in [nil, false] ->
        remaining = remaining_timeout(deadline)

        if remaining == 0 do
          flunk(failure_message(message))
        else
          receive do
            {__MODULE__, ^ref, :changed, nil} -> :ok
          after
            remaining -> flunk(failure_message(message))
          end

          flush(__MODULE__, ref)
          await_check(ref, check, message, deadline)
        end

      result ->
        result
    end
  end

  @spec deadline(keyword()) :: integer()
  defp deadline(opts),
    do:
      System.monotonic_time(:millisecond) + Keyword.get(opts, :timeout, assert_receive_timeout())

  @spec remaining_timeout(integer()) :: non_neg_integer()
  defp remaining_timeout(deadline),
    do: max(deadline - System.monotonic_time(:millisecond), 0)

  @spec failure_message(String.t() | (-> String.t())) :: String.t()
  defp failure_message(message) when is_function(message, 0), do: message.()
  defp failure_message(message) when is_binary(message), do: message

  defp assert_receive_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)

  @spec remove(GenServer.server(), hook()) :: :ok
  defp remove(server, id) do
    :sys.remove(server, id)
    :ok
  catch
    :exit, _reason -> :ok
  end

  # The hook is removed by a call to the server, so every report it sent is already queued.
  @spec flush(term(), term()) :: :ok
  defp flush(tag, key) do
    receive do
      {^tag, ^key, _message, _state} -> flush(tag, key)
    after
      0 -> :ok
    end
  end
end
