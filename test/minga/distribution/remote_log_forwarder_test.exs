defmodule Minga.Distribution.RemoteLogForwarderTest do
  use ExUnit.Case, async: true

  alias Minga.Distribution.Events.{NodeConnectedEvent, NodeDisconnectedEvent}
  alias Minga.Distribution.RemoteLogForwarder
  alias Minga.Events
  alias Minga.Events.LogMessageEvent
  alias Minga.Test.Call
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
      %{forwarder: forwarder, remote_registry: remote_registry} = ctx = setup_forwarder()
      {task, relay, sub} = connect_and_hold_result(ctx, "dev-gpu", :dev_gpu@lan)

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

      # The forwarder has these but does not know the ref yet, so it must hold them, not drop them.
      flush_relay_and_forwarder(relay, forwarder)
      refute_received {:minga_event, :log_message, %LogMessageEvent{origin_node: :dev_gpu@lan}}

      release_result(task, forwarder)

      assert_received {:minga_event, :log_message,
                       %LogMessageEvent{
                         text: "[dev-gpu] [warning] GPU memory low",
                         level: :warning,
                         origin_node: :dev_gpu@lan
                       }}

      assert_received {:minga_event, :log_message,
                       %LogMessageEvent{
                         text: "[dev-gpu] Build finished",
                         level: :info,
                         lifecycle?: true,
                         origin_node: :dev_gpu@lan
                       }}

      refute_received {:minga_event, :log_message,
                       %LogMessageEvent{text: "[dev-gpu] [info] ignored local chatter"}}

      Events.broadcast(
        :log_message,
        %LogMessageEvent{text: "[error] after confirm", level: :error, subsystem: :agent},
        remote_registry
      )

      flush_relay_and_forwarder(relay, forwarder)

      assert_received {:minga_event, :log_message,
                       %LogMessageEvent{text: "[dev-gpu] [error] after confirm"}}

      Events.broadcast(
        :node_disconnected,
        %NodeDisconnectedEvent{
          server_name: "dev-gpu",
          node: :dev_gpu@lan,
          reason: :noconnection,
          disconnected_at: DateTime.utc_now()
        },
        ctx.local_registry
      )

      # The forwarder drops the ref in the handler that starts the unsubscribe Task, so it is already gone.
      assert_receive {:unsubscribed, :dev_gpu@lan, %{ref: ref}}
      assert ref == sub.ref

      Events.broadcast(
        :log_message,
        %LogMessageEvent{text: "[error] after disconnect", level: :error, subsystem: :agent},
        remote_registry
      )

      flush_relay_and_forwarder(relay, forwarder)

      refute_received {:minga_event, :log_message,
                       %LogMessageEvent{text: "[dev-gpu] [error] after disconnect"}}
    end

    test "discards held events when the subscription fails after its relay started" do
      %{forwarder: forwarder, remote_registry: remote_registry} = ctx = setup_forwarder()

      {task, relay, _sub} = connect_and_hold_result(ctx, "dev-gpu", :dev_gpu@lan)

      Events.broadcast(
        :log_message,
        %LogMessageEvent{text: "[warning] before failure", level: :warning, subsystem: :agent},
        remote_registry
      )

      flush_relay_and_forwarder(relay, forwarder)
      release_result(task, forwarder, {:error, :timeout})

      Events.broadcast(
        :log_message,
        %LogMessageEvent{text: "[warning] after failure", level: :warning, subsystem: :agent},
        remote_registry
      )

      flush_relay_and_forwarder(relay, forwarder)
      refute_received {:minga_event, :log_message, %LogMessageEvent{origin_node: :dev_gpu@lan}}
    end

    for abandoned_result <- [{:error, :noconnection}, :subscription] do
      test "a late #{inspect(abandoned_result)} from an abandoned attempt leaves the current attempt subscribed" do
        %{forwarder: forwarder, remote_registry: remote_registry} = ctx = setup_forwarder()
        {old_task, old_relay, old_sub} = connect_and_hold_result(ctx, "dev-gpu", :dev_gpu@lan)

        Events.broadcast(
          :node_disconnected,
          %NodeDisconnectedEvent{
            server_name: "dev-gpu",
            node: :dev_gpu@lan,
            reason: :noconnection,
            disconnected_at: DateTime.utc_now()
          },
          ctx.local_registry
        )

        {new_task, new_relay, _new_sub} = connect_and_hold_result(ctx, "dev-gpu", :dev_gpu@lan)

        # Both relays are live on the same remote registry, so each forwards a copy under its own ref.
        Events.broadcast(
          :log_message,
          %LogMessageEvent{text: "[warning] early", level: :warning, subsystem: :agent},
          remote_registry
        )

        flush_relay_and_forwarder([old_relay, new_relay], forwarder)
        release_result(old_task, forwarder, unquote(Macro.escape(abandoned_result)))

        if unquote(abandoned_result) == :subscription do
          old_ref = old_sub.ref
          assert_receive {:unsubscribed, :dev_gpu@lan, %{ref: ^old_ref}}
        end

        release_result(new_task, forwarder)
        assert forwarded_texts() == ["[dev-gpu] [warning] early"]

        Events.broadcast(
          :log_message,
          %LogMessageEvent{text: "[warning] live", level: :warning, subsystem: :agent},
          remote_registry
        )

        flush_relay_and_forwarder([old_relay, new_relay], forwarder)
        assert forwarded_texts() == ["[dev-gpu] [warning] live"]
      end
    end

    test "holds at most 1,000 early events and replays them in order" do
      %{forwarder: forwarder, remote_registry: remote_registry} = ctx = setup_forwarder()
      {task, relay, _sub} = connect_and_hold_result(ctx, "dev-gpu", :dev_gpu@lan)

      for i <- 1..1_005 do
        Events.broadcast(
          :log_message,
          %LogMessageEvent{text: "[warning] #{i}", level: :warning, subsystem: :agent},
          remote_registry
        )
      end

      flush_relay_and_forwarder(relay, forwarder)
      release_result(task, forwarder)

      assert forwarded_texts() == Enum.map(1..1_000, &"[dev-gpu] [warning] #{&1}")
    end

    test "ignores node_connected for the local node to prevent self-subscription loops" do
      local_registry = start_events_registry()
      test_pid = self()

      start_supervised!(
        {RemoteLogForwarder,
         name: nil,
         events_registry: local_registry,
         sync_on_init: false,
         connected_nodes_fun: fn -> [] end,
         subscribe_remote_fun: fn remote_node, _pid, _opts ->
           send(test_pid, {:subscribe_called, remote_node})
           {:error, :unavailable}
         end}
      )

      Events.broadcast(
        :node_connected,
        %NodeConnectedEvent{server_name: "self", node: node(), connected_at: DateTime.utc_now()},
        local_registry
      )

      # Positive control: a later remote node proves the forwarder handled both events and subscribes to others.
      Events.broadcast(
        :node_connected,
        %NodeConnectedEvent{
          server_name: "other",
          node: :other@host,
          connected_at: DateTime.utc_now()
        },
        local_registry
      )

      assert_receive {:subscribe_called, :other@host}
      refute_receive {:subscribe_called, _}
    end
  end

  # Broadcasts are plain sends, so once the relay and then the forwarder drain, forwarded events are in our mailbox.
  # The subscribe fake starts a real relay, then waits for the test to release a result (see release_result/3).
  # The unsubscribe fake leaves the relay running, so a refute after disconnect proves the forwarder stopped forwarding.
  defp setup_forwarder do
    local_registry = start_events_registry()
    remote_registry = start_events_registry()
    test_pid = self()

    Events.subscribe(:log_message, local_registry)

    subscribe_fun = fn remote_node, forwarder_pid, sub_opts ->
      {:ok, sub} =
        RemoteAPI.subscribe_messages(forwarder_pid,
          filter: sub_opts[:filter],
          events_registry: remote_registry
        )

      send(test_pid, {:subscribed, remote_node, sub_opts[:filter], self(), sub})

      receive do
        {:release, :subscription} -> {:ok, sub}
        {:release, result} -> result
      end
    end

    unsubscribe_fun = fn remote_node, sub ->
      send(test_pid, {:unsubscribed, remote_node, sub})
      :ok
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

    %{forwarder: forwarder, local_registry: local_registry, remote_registry: remote_registry}
  end

  # Returns once the remote relay is live, with the forwarder's subscribe Task still holding its result.
  defp connect_and_hold_result(ctx, server_name, remote_node) do
    Events.broadcast(
      :node_connected,
      %NodeConnectedEvent{
        server_name: server_name,
        node: remote_node,
        connected_at: DateTime.utc_now()
      },
      ctx.local_registry
    )

    assert_receive {:subscribed, ^remote_node, :high_signal, task, %{pid: relay} = sub}
    on_exit(fn -> RemoteAPI.unsubscribe_messages(sub) end)
    {task, relay, sub}
  end

  # The Task sends {:subscribe_result, ...} before it exits, so after :DOWN the forwarder's barrier covers the result.
  defp release_result(task, forwarder, result \\ :subscription) do
    monitor = Process.monitor(task)
    send(task, {:release, result})
    assert_receive {:DOWN, ^monitor, :process, ^task, _reason}
    _ = Call.state(forwarder)
    :ok
  end

  defp forwarded_texts(acc \\ []) do
    receive do
      {:minga_event, :log_message, %LogMessageEvent{origin_node: node, text: text}}
      when node != nil ->
        forwarded_texts([text | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp flush_relay_and_forwarder(relays, forwarder) do
    relays |> List.wrap() |> Enum.each(&Call.state/1)
    _ = Call.state(forwarder)
    :ok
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
