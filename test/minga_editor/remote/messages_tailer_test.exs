defmodule MingaEditor.Remote.MessagesTailerTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Buffer
  alias Minga.Distribution.Events.{NodeConnectedEvent, NodeDisconnectedEvent}
  alias Minga.Events
  alias Minga.Events.LogMessageEvent
  alias MingaAgent.RemoteAPI
  alias MingaEditor.Commands.RemoteMessages
  alias MingaEditor.State.Remote

  defp start_remote_registry do
    name = :"remote_tailer_reg_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: name})
    name
  end

  defp wait_for_content_match(buffer_pid, expected, attempts \\ 40)
  defp wait_for_content_match(_buffer_pid, _expected, 0), do: :timeout

  defp wait_for_content_match(buffer_pid, expected, attempts) do
    content = Buffer.content(buffer_pid)

    if String.contains?(content, expected) do
      {:ok, content}
    else
      :ok = :sys.get_state(buffer_pid) |> then(fn _ -> :ok end)

      receive do
      after
        5 -> wait_for_content_match(buffer_pid, expected, attempts - 1)
      end
    end
  end

  test "opens read-only [host] *Messages* populated from snapshot, tails live events, and unsubscribes on close" do
    ctx = start_editor("local")
    state = :sys.get_state(ctx.editor)
    remote_registry = start_remote_registry()
    test_pid = self()

    snapshot_fun = fn :dev@lan ->
      {:ok, %{content: "[10:00:00] Remote boot\n", total_lines: 1, truncated?: false, version: 1}}
    end

    subscribe_fun = fn remote_node, subscriber_pid, opts ->
      send(test_pid, {:subscribed, remote_node, opts[:filter]})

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

    assert_receive {:subscribed, :dev@lan, :all}

    buf_pid = Remote.messages_buffer(updated.remote, "dev-gpu")
    assert is_pid(buf_pid)
    assert updated.workspace.buffers.active == buf_pid
    assert Buffer.read_only?(buf_pid)
    assert Buffer.buffer_name(buf_pid) == "[dev-gpu] *Messages*"

    assert {:ok, initial_content} = wait_for_content_match(buf_pid, "[10:00:00] Remote boot")
    assert initial_content =~ "[10:00:00] Remote boot"

    # Tail live remote logs of all levels.
    Events.broadcast(
      :log_message,
      %LogMessageEvent{text: "[debug] live trace line", level: :debug, subsystem: :lsp},
      remote_registry
    )

    assert {:ok, tailed_content} = wait_for_content_match(buf_pid, "[debug] live trace line")
    assert tailed_content =~ "[debug] live trace line"

    # Re-opening reuses the same buffer without creating a second subscription.
    refocused =
      RemoteMessages.open_on_node(updated, "dev-gpu", :dev@lan,
        events_registry: ctx.events_registry,
        snapshot_fun: snapshot_fun,
        subscribe_fun: subscribe_fun,
        unsubscribe_fun: unsubscribe_fun
      )

    assert refocused.workspace.buffers.active == buf_pid
    refute_receive {:subscribed, :dev@lan, :all}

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
    state = :sys.get_state(ctx.editor)
    remote_registry = start_remote_registry()
    test_pid = self()

    snapshot_fun = fn :dev@lan ->
      {:ok, %{content: "[10:00:00] Ready\n", total_lines: 1, truncated?: false, version: 1}}
    end

    subscribe_fun = fn remote_node, subscriber_pid, opts ->
      send(test_pid, {:subscribed, remote_node})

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

    assert_receive {:subscribed, :dev@lan}
    buf_pid = Remote.messages_buffer(updated.remote, "dev-gpu")
    assert {:ok, _} = wait_for_content_match(buf_pid, "[10:00:00] Ready")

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

    assert {:ok, paused_content} =
             wait_for_content_match(buf_pid, "[dev-gpu] Disconnected; live tail paused.")

    assert paused_content =~ "Disconnected"

    Events.broadcast(
      :node_connected,
      %NodeConnectedEvent{
        server_name: "dev-gpu",
        node: :dev2@lan,
        connected_at: DateTime.utc_now()
      },
      ctx.events_registry
    )

    assert_receive {:subscribed, :dev2@lan}

    assert {:ok, resumed_content} =
             wait_for_content_match(buf_pid, "[dev-gpu] Reconnected; resuming live tail.")

    assert resumed_content =~ "Reconnected"
  end
end
