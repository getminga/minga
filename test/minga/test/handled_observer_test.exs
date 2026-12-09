defmodule Minga.Test.HandledObserverTest do
  use ExUnit.Case, async: true

  alias Minga.Test.HandledObserver

  describe "await/2" do
    # The server answers the read and then handles one more message before the waiter runs again, so the report
    # of that message is already queued when the waiter looks at its mailbox. The waiter is suspended for the
    # whole interleaving, which makes it the same on every run.
    test "a message handled right after the state read still wakes the wait" do
      server = start_server(:before, :after)

      assert :after = HandledObserver.await(server, &(&1 == :after and &1))
    end

    test "a report of a message handled before the state read is not taken as news" do
      # Between the hook's install and the read, the server passes through a matching state and leaves it.
      server = start_server(:other, :other, [:stale, :other])
      parent = self()

      waiter =
        spawn_link(fn ->
          send(parent, {:result, HandledObserver.await(server, &(&1 in [:stale, :fresh] and &1))})
        end)

      assert_receive {:read_answered, ^waiter}
      send(server, {:handle, :fresh})
      assert_receive {:result, :fresh}
    end
  end

  # A process that speaks the `:sys` protocol a GenServer does. After it answers a state read it handles one
  # message, leaving `next` as its state, and reports it through the installed hooks before the reader resumes.
  # `on_install` lists states the server passes through, handling one message for each, right after a hook is
  # installed and before the read.
  @spec start_server(term(), term(), [term()]) :: pid()
  defp start_server(state, next, on_install \\ []) do
    parent = self()

    spawn_link(fn ->
      loop(%{state: state, next: next, hooks: [], parent: parent, on_install: on_install})
    end)
  end

  defp loop(server) do
    receive do
      {:system, from, {:debug, {:install, {id, fun, acc}}}} ->
        :gen.reply(from, :ok)
        server = %{server | hooks: [{id, fun, acc} | server.hooks]}
        loop(Enum.reduce(server.on_install, server, &handle(&2, {:handle, &1}, &1)))

      {:system, from, {:debug, {:remove, id}}} ->
        :gen.reply(from, :ok)
        loop(%{server | hooks: List.keydelete(server.hooks, id, 0)})

      {:system, {reader, _tag} = from, request} ->
        true = :erlang.suspend_process(reader)
        :gen.reply(from, {:ok, read(server.state, request)})
        server = handle(server, :go, server.next)
        send(server.parent, {:read_answered, reader})
        true = :erlang.resume_process(reader)
        loop(server)

      {:handle, state} ->
        loop(handle(server, {:handle, state}, state))
    end
  end

  defp read(state, :get_state), do: state
  defp read(state, {:replace_state, fun}), do: fun.(state)

  defp handle(server, message, state) do
    hooks =
      Enum.map(server.hooks, fn {id, fun, acc} ->
        acc = fun.(acc, {:in, message}, self())
        {id, fun, fun.(acc, {:noreply, state}, self())}
      end)

    %{server | state: state, hooks: hooks}
  end
end
