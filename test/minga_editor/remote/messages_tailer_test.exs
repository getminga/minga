defmodule MingaEditor.Remote.MessagesTailerTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Buffer
  alias Minga.Distribution.Events.{NodeConnectedEvent, NodeDisconnectedEvent}
  alias Minga.Events
  alias Minga.Events.LogMessageEvent
  alias Minga.Test.Call
  alias Minga.Test.HandledObserver
  alias MingaAgent.RemoteAPI
  alias MingaEditor.Commands.RemoteMessages
  alias MingaEditor.State.Remote

  defp start_remote_registry do
    name = :"remote_tailer_reg_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: name})
    name
  end

  test "opens read-only [host] *Messages* populated from snapshot, tails live events, and unsubscribes on close" do
    ctx = start_editor("local")
    state = Call.state(ctx.editor)
    remote_registry = start_remote_registry()
    test_pid = self()

    snapshot_fun = fn :dev@lan ->
      {:ok, %{content: "[10:00:00] Remote boot\n", total_lines: 1, truncated?: false, version: 1}}
    end

    subscribe_fun = fn remote_node, subscriber_pid, opts ->
      send(test_pid, {:subscribed, remote_node, opts[:filter], subscriber_pid})

      RemoteAPI.subscribe_messages(subscriber_pid,
        filter: opts[:filter],
        events_registry: remote_registry
      )
    end

    unsubscribe_fun = fn remote_node, sub ->
      send(test_pid, {:unsubscribed, remote_node, sub.ref})
      RemoteAPI.unsubscribe_messages(sub)
    end

    updated =
      RemoteMessages.open_on_node(state, "dev-gpu", :dev@lan,
        events_registry: ctx.events_registry,
        snapshot_fun: snapshot_fun,
        subscribe_fun: subscribe_fun,
        unsubscribe_fun: unsubscribe_fun
      )

    assert_receive {:subscribed, :dev@lan, :all, tailer}

    buf_pid = Remote.messages_buffer(updated.remote, "dev-gpu")
    assert is_pid(buf_pid)
    assert updated.workspace.buffers.active == buf_pid
    assert Buffer.read_only?(buf_pid)
    assert Buffer.buffer_name(buf_pid) == "[dev-gpu] *Messages*"

    await_loaded(tailer)
    assert Buffer.content(buf_pid) =~ "[10:00:00] Remote boot"

    # Tail live remote logs of all levels.
    hook = HandledObserver.observe(tailer)

    Events.broadcast(
      :log_message,
      %LogMessageEvent{text: "[debug] live trace line", level: :debug, subsystem: :lsp},
      remote_registry
    )

    assert_receive {:handled, ^tailer, {:remote_log_message, _ref, %LogMessageEvent{}}, _state}
    HandledObserver.unobserve(tailer, hook)
    assert Buffer.content(buf_pid) =~ "[debug] live trace line"

    # Re-opening reuses the same buffer without creating a second subscription.
    refocused =
      RemoteMessages.open_on_node(updated, "dev-gpu", :dev@lan,
        events_registry: ctx.events_registry,
        snapshot_fun: snapshot_fun,
        subscribe_fun: subscribe_fun,
        unsubscribe_fun: unsubscribe_fun
      )

    assert refocused.workspace.buffers.active == buf_pid
    refute_receive {:subscribed, :dev@lan, :all, _tailer}

    # Closing the buffer retires the remote mapping and cleans up the remote subscription.
    retired = %{refocused | remote: Remote.retire_buffer(refocused.remote, buf_pid)}
    assert Remote.messages_buffer(retired.remote, "dev-gpu") == nil

    monitor = Process.monitor(buf_pid)
    GenServer.stop(buf_pid, :normal)
    assert_receive {:DOWN, ^monitor, :process, ^buf_pid, :normal}
    assert_receive {:unsubscribed, :dev@lan, _ref}
  end

  test "pauses tail on disconnect and resumes with a new subscription on reconnect" do
    ctx = start_editor("local")
    state = Call.state(ctx.editor)
    remote_registry = start_remote_registry()
    test_pid = self()

    snapshot_fun = fn :dev@lan ->
      {:ok, %{content: "[10:00:00] Ready\n", total_lines: 1, truncated?: false, version: 1}}
    end

    subscribe_fun = fn remote_node, subscriber_pid, opts ->
      send(test_pid, {:subscribed, remote_node, subscriber_pid})

      RemoteAPI.subscribe_messages(subscriber_pid,
        filter: opts[:filter],
        events_registry: remote_registry
      )
    end

    unsubscribe_fun = fn remote_node, sub ->
      send(test_pid, {:unsubscribed, remote_node})
      RemoteAPI.unsubscribe_messages(sub)
    end

    updated =
      RemoteMessages.open_on_node(state, "dev-gpu", :dev@lan,
        events_registry: ctx.events_registry,
        snapshot_fun: snapshot_fun,
        subscribe_fun: subscribe_fun,
        unsubscribe_fun: unsubscribe_fun
      )

    assert_receive {:subscribed, :dev@lan, tailer}
    buf_pid = Remote.messages_buffer(updated.remote, "dev-gpu")
    await_loaded(tailer)
    assert Buffer.content(buf_pid) =~ "[10:00:00] Ready"
    HandledObserver.observe(tailer)

    Events.broadcast(
      :node_disconnected,
      %NodeDisconnectedEvent{
        server_name: "dev-gpu",
        node: :dev@lan,
        reason: :noconnection,
        disconnected_at: DateTime.utc_now()
      },
      ctx.events_registry
    )

    assert_receive {:handled, ^tailer, {:minga_event, :node_disconnected, _event}, _state}
    assert Buffer.content(buf_pid) =~ "[dev-gpu] Disconnected; live tail paused."

    Events.broadcast(
      :node_connected,
      %NodeConnectedEvent{
        server_name: "dev-gpu",
        node: :dev2@lan,
        connected_at: DateTime.utc_now()
      },
      ctx.events_registry
    )

    assert_receive {:subscribed, :dev2@lan, ^tailer}
    HandledObserver.await(tailer, fn state -> not is_nil(state.subscription) end)
    assert Buffer.content(buf_pid) =~ "[dev-gpu] Reconnected; resuming live tail."
  end

  test "disconnect during initial load cannot replay an old snapshot or log over a newer subscription" do
    ctx = start_editor("local")
    test = self()
    registry = start_remote_registry()

    updated =
      RemoteMessages.open_on_node(Call.state(ctx.editor), "studio", :dev@lan,
        events_registry: ctx.events_registry,
        subscribe_fun: fn peer, tailer, _ ->
          {:ok, sub} =
            RemoteAPI.subscribe_messages(tailer, filter: :all, events_registry: registry)

          send(test, {:sub, peer, tailer, sub.ref})
          {:ok, sub}
        end,
        snapshot_fun: fn peer ->
          send(test, {:snapshot, peer, self()})

          receive do
            :go ->
              {:ok,
               %{
                 content: "snapshot from #{peer}\n",
                 total_lines: 1,
                 truncated?: false,
                 version: 1
               }}
          end
        end,
        unsubscribe_fun: fn _, sub ->
          send(test, {:retired, sub.ref})
          RemoteAPI.unsubscribe_messages(sub)
        end
      )

    assert_receive {:sub, :dev@lan, tailer, obsolete}
    assert_receive {:snapshot, :dev@lan, first}
    buffer = Remote.messages_buffer(updated.remote, "studio")

    send(
      tailer,
      {:minga_event, :node_disconnected,
       %NodeDisconnectedEvent{
         server_name: "studio",
         node: :dev@lan,
         reason: :noconnection,
         disconnected_at: DateTime.utc_now()
       }}
    )

    send(
      tailer,
      {:minga_event, :node_connected,
       %NodeConnectedEvent{
         server_name: "studio",
         node: :dev2@lan,
         connected_at: DateTime.utc_now()
       }}
    )

    assert_receive {:sub, :dev2@lan, ^tailer, live}
    assert_receive {:snapshot, :dev2@lan, second}
    send(second, :go)
    await_loaded(tailer)
    send(first, :go)
    assert_receive {:retired, ^obsolete}
    event = %LogMessageEvent{text: "newest log", level: :info, subsystem: :editor}
    send(tailer, {:remote_log_message, obsolete, %{event | text: "obsolete log"}})
    send(tailer, {:remote_log_message, live, event})
    assert Call.state(tailer).subscription.ref == live
    content = Buffer.content(buffer)
    assert content =~ "snapshot from dev2@lan"
    assert content =~ "newest log"
    refute content =~ "obsolete"
    refute content =~ "snapshot from dev@lan"
  end

  # The tailer writes the snapshot into the buffer before it marks itself loaded.
  defp await_loaded(tailer), do: HandledObserver.await(tailer, & &1.loaded?)
end
