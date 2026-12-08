defmodule Minga.Test.HandledObserver do
  @moduledoc """
  Reports each message a GenServer finishes handling, through an OTP `:sys` debug hook.

  The hook runs inside the server right after its callback returns, so every effect of that callback has already happened when the test hears about it. A test waits on these reports instead of polling the server.
  """

  import ExUnit.Assertions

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
    {:dictionary, dictionary} = Process.info(child, :dictionary)
    [parent | _ancestors] = Keyword.fetch!(dictionary, :"$ancestors")
    supervisor = GenServer.whereis(parent)
    hook = observe(supervisor)
    monitor = Process.monitor(child)
    Process.exit(child, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^child, :killed}
    assert_receive {:handled, ^supervisor, {:EXIT, ^child, :killed}, _state}
    unobserve(supervisor, hook)
  end

  @doc """
  Returns the first truthy result of `fun` applied to the server's state, waiting on handled messages until one leaves a matching state.

  The hook is installed before the current state is read, so a change that lands between the two is still seen. `fun` returns `nil` or `false` for a state that does not match yet.
  """
  @spec await(GenServer.server(), (term() -> result)) :: result when result: term()
  def await(server, fun) when is_function(fun, 1) do
    ref = make_ref()
    id = install(server, {__MODULE__, ref})

    try do
      case fun.(:sys.get_state(server)) do
        empty when empty in [nil, false] -> await_handled(ref, fun)
        result -> result
      end
    after
      remove(server, id)
      flush(__MODULE__, ref)
    end
  end

  @spec install(GenServer.server(), {term(), term()}) :: hook()
  defp install(server, {tag, key}) do
    test = self()

    # Calls and casts arrive wrapped; the report carries the request itself. A `handle_continue/2`
    # that follows a callback is reported again, with `:continue` as its message.
    hook = fn
      _acc, {:in, {:"$gen_call", _from, message}}, _name -> {:in, message}
      _acc, {:in, {:"$gen_cast", message}}, _name -> {:in, message}
      _acc, {:in, message}, _name -> {:in, message}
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
  defp report(test, {tag, key}, acc, state) do
    message =
      case acc do
        {:in, message} -> message
        _continued -> :continue
      end

    send(test, {tag, key, message, state})
    :reported
  end

  @spec await_handled(reference(), (term() -> result)) :: result when result: term()
  defp await_handled(ref, fun) do
    assert_receive {__MODULE__, ^ref, _message, state}

    case fun.(state) do
      empty when empty in [nil, false] -> await_handled(ref, fun)
      result -> result
    end
  end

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
