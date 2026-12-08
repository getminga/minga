defmodule Minga.Distribution.RemoteLogForwarderTest do
  use ExUnit.Case, async: true

  alias Minga.Distribution.Events.{NodeConnectedEvent, NodeDisconnectedEvent}
  alias Minga.Distribution.RemoteLogForwarder
  alias Minga.Events
  alias Minga.Events.LogMessageEvent
  alias MingaAgent.RemoteAPI
  alias MingaAgent.RemoteAPI.LogSubscriber

  defp start_events_registry do
    name = :"events_reg_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: name})
    name
  end

  describe "LogSubscriber.forwardable?/2 and RemoteAPI.subscribe_messages/2" do
    test ":high_signal forwards lifecycle notices, warnings, and errors while dropping debug and info logs" do
      events_registry = start_events_registry()

      {:ok, sub} =
        RemoteAPI.subscribe_messages(self(),
          filter: :high_signal,
          events_registry: events_registry
        )

      on_exit(fn -> if is_pid(sub.pid), do: RemoteAPI.unsubscribe_messages(sub) end)

      Events.broadcast(
        :log_message,
        %LogMessageEvent{text: "[debug] verbose noise", level: :debug, subsystem: :lsp},
        events_registry
      )

      Events.broadcast(
        :log_message,
        %LogMessageEvent{text: "[info] normal chatter", level: :info, subsystem: :agent},
        events_registry
      )

      Events.broadcast(
        :log_message,
        %LogMessageEvent{text: "Session started", level: :info, subsystem: nil, lifecycle?: true},
        events_registry
      )

      Events.broadcast(
        :log_message,
        %LogMessageEvent{text: "[warning] disk nearly full", level: :warning, subsystem: :editor},
        events_registry
      )

      Events.broadcast(
        :log_message,
        %LogMessageEvent{text: "[error] worker crashed", level: :error, subsystem: :agent},
        events_registry
      )

      ref = sub.ref
      assert_receive {:remote_log_message, ^ref, %LogMessageEvent{text: "Session started"}}

      assert_receive {:remote_log_message, ^ref,
                      %LogMessageEvent{text: "[warning] disk nearly full"}}

      assert_receive {:remote_log_message, ^ref, %LogMessageEvent{text: "[error] worker crashed"}}

      refute_receive {:remote_log_message, ^ref, %LogMessageEvent{text: "[debug] verbose noise"}}
      refute_receive {:remote_log_message, ^ref, %LogMessageEvent{text: "[info] normal chatter"}}
    end

    test ":all forwards debug and info logs too, for on-demand [host] *Messages* tailing" do
      events_registry = start_events_registry()

      {:ok, sub} =
        RemoteAPI.subscribe_messages(self(), filter: :all, events_registry: events_registry)

      on_exit(fn -> RemoteAPI.unsubscribe_messages(sub) end)

      Events.broadcast(
        :log_message,
        %LogMessageEvent{text: "[debug] detailed trace", level: :debug, subsystem: :lsp},
        events_registry
      )

      Events.broadcast(
        :log_message,
        %LogMessageEvent{text: "[info] normal chatter", level: :info, subsystem: :agent},
        events_registry
      )

      ref = sub.ref
      assert_receive {:remote_log_message, ^ref, %LogMessageEvent{text: "[debug] detailed trace"}}
      assert_receive {:remote_log_message, ^ref, %LogMessageEvent{text: "[info] normal chatter"}}
    end

    test "loop guard rejects already-forwarded events with origin_node set" do
      forwarded = %LogMessageEvent{
        text: "[dev-gpu] [error] boom",
        level: :error,
        subsystem: :agent,
        origin_node: :dev@host
      }

      refute LogSubscriber.forwardable?(forwarded, :high_signal)
      refute LogSubscriber.forwardable?(forwarded, :all)
    end

    test "unsubscribe_messages stops the subscriber process" do
      events_registry = start_events_registry()

      {:ok, sub} =
        RemoteAPI.subscribe_messages(self(),
          filter: :high_signal,
          events_registry: events_registry
        )

      monitor = Process.monitor(sub.pid)

      assert :ok = RemoteAPI.unsubscribe_messages(sub)
      assert_receive {:DOWN, ^monitor, :process, _pid, :normal}
    end
  end

  describe "RemoteLogForwarder" do
    test "subscribes on node_connected, prefixes re-emitted high-signal messages, and unsubscribes on disconnect" do
      local_registry = start_events_registry()
      remote_registry = start_events_registry()
      test_pid = self()

      Events.subscribe(:log_message, local_registry)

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

      forwarder =
        start_supervised!(
          {RemoteLogForwarder,
           name: nil,
           events_registry: local_registry,
           sync_on_init: false,
           connected_nodes_fun: fn -> [] end,
           subscribe_remote_fun: subscribe_fun,
           unsubscribe_remote_fun: unsubscribe_fun}
        )

      Events.broadcast(
        :node_connected,
        %NodeConnectedEvent{
          server_name: "dev-gpu",
          node: :dev_gpu@lan,
          connected_at: DateTime.utc_now()
        },
        local_registry
      )

      assert_receive {:subscribed, :dev_gpu@lan, :high_signal}

      # Synchronize once forwarder installs the subscription by broadcasting a remote event after a barrier call.
      _ = :sys.get_state(forwarder)

      Events.broadcast(
        :log_message,
        %LogMessageEvent{text: "[warning] GPU memory low", level: :warning, subsystem: :agent},
        remote_registry
      )

      Events.broadcast(
        :log_message,
        %LogMessageEvent{text: "Build finished", level: :info, subsystem: nil, lifecycle?: true},
        remote_registry
      )

      Events.broadcast(
        :log_message,
        %LogMessageEvent{text: "[info] ignored local chatter", level: :info, subsystem: :lsp},
        remote_registry
      )

      assert_receive {:minga_event, :log_message,
                      %LogMessageEvent{
                        text: "[dev-gpu] [warning] GPU memory low",
                        level: :warning,
                        origin_node: :dev_gpu@lan
                      }}

      assert_receive {:minga_event, :log_message,
                      %LogMessageEvent{
                        text: "[dev-gpu] Build finished",
                        level: :info,
                        lifecycle?: true,
                        origin_node: :dev_gpu@lan
                      }}

      refute_receive {:minga_event, :log_message,
                      %LogMessageEvent{
                        origin_node: :dev_gpu@lan,
                        text: "[dev-gpu] [info] ignored local chatter"
                      }}

      Events.broadcast(
        :node_disconnected,
        %NodeDisconnectedEvent{
          server_name: "dev-gpu",
          node: :dev_gpu@lan,
          reason: :noconnection,
          disconnected_at: DateTime.utc_now()
        },
        local_registry
      )

      assert_receive {:unsubscribed, :dev_gpu@lan, _ref}

      _ = :sys.get_state(forwarder)

      Events.broadcast(
        :log_message,
        %LogMessageEvent{text: "[error] after disconnect", level: :error, subsystem: :agent},
        remote_registry
      )

      refute_receive {:minga_event, :log_message,
                      %LogMessageEvent{
                        origin_node: :dev_gpu@lan,
                        text: "[dev-gpu] [error] after disconnect"
                      }}
    end

    test "ignores node_connected for the local node to prevent self-subscription loops" do
      local_registry = start_events_registry()
      test_pid = self()

      forwarder =
        start_supervised!(
          {RemoteLogForwarder,
           name: nil,
           events_registry: local_registry,
           sync_on_init: false,
           connected_nodes_fun: fn -> [] end,
           subscribe_remote_fun: fn remote_node, _pid, _opts ->
             send(test_pid, {:unexpected_subscribe, remote_node})
             {:error, :unexpected}
           end}
        )

      Events.broadcast(
        :node_connected,
        %NodeConnectedEvent{server_name: "self", node: node(), connected_at: DateTime.utc_now()},
        local_registry
      )

      _ = :sys.get_state(forwarder)
      refute_receive {:unexpected_subscribe, _}
    end
  end

  describe "RemoteAPI.messages_snapshot/1" do
    test "returns :messages_unavailable when buffer_pid is nil" do
      assert {:error, :messages_unavailable} = RemoteAPI.messages_snapshot(buffer_pid: nil)
    end

    test "returns bounded snapshot from a running buffer" do
      buffer =
        start_supervised!(
          {Minga.Buffer, content: "line 1\nline 2\nline 3", buffer_name: "*Messages*"}
        )

      assert {:ok, %{content: content, total_lines: 3, truncated?: false, version: version}} =
               RemoteAPI.messages_snapshot(buffer_pid: buffer)

      assert content == "line 1\nline 2\nline 3"
      assert is_integer(version)
    end
  end
end
