defmodule MingaAgent.Providers.Native.InferenceRouteStreamTest do
  use ExUnit.Case, async: true

  alias Minga.Extension.CodeLease
  alias MingaAgent.InferenceRouteRegistry
  alias MingaAgent.Providers.Native.InferenceRouteStream
  alias MingaAgent.Providers.Native.ReqLLMAdapter
  alias MingaAgent.Test.FixtureInferenceRoute
  alias MingaAgent.InferenceRoute.ConversationRef
  alias ReqLLM.StreamChunk

  setup do
    suffix = System.unique_integer([:positive])
    registry = :"stream_inference_routes_#{suffix}"
    start_supervised!({InferenceRouteRegistry, name: registry})
    source = {:extension, :"stream_lease_#{suffix}"}
    model_id = "lease#{suffix}"

    {:ok, _reporter} =
      InferenceRouteRegistry.register(
        registry,
        [
          source: source,
          id: "lease#{suffix}",
          module: FixtureInferenceRoute,
          display_name: "Lease"
        ],
        config: [models: [FixtureInferenceRoute.model(id: model_id)]]
      )

    {:ok, conversation} =
      ConversationRef.new(
        session_id: nil,
        owner: self(),
        epoch_id: nil,
        conversation_revision: nil,
        request_id: make_ref(),
        purpose: :summary
      )

    {:ok, llm_model} = ReqLLM.model(%{provider: :contributed, id: model_id, model: model_id})

    %{
      registry: registry,
      source: source,
      route_id: "lease#{suffix}",
      model_id: model_id,
      llm_model: llm_model,
      opts: [minga_conversation: conversation, max_tokens: 100]
    }
  end

  defp start(ctx, route_id \\ nil),
    do:
      InferenceRouteStream.start(
        ctx.registry,
        route_id || ctx.route_id,
        ctx.model_id,
        ctx.llm_model,
        [],
        ctx.opts
      )

  defp leases(source), do: CodeLease.active_leases(source: source)

  test "the route's code stays leased until the stream is consumed", ctx do
    {:ok, _script} =
      FixtureInferenceRoute.script(ctx.model_id, [{:events, [{:text, "hi"}]}])

    assert {:ok, response} =
             start(ctx)

    assert [%{module: FixtureInferenceRoute, owner: owner}] = leases(ctx.source)
    assert owner == self()

    assert [%StreamChunk{text: "hi"}] = Enum.to_list(response.stream)
    assert leases(ctx.source) == []
  end

  test "explicit cancellation releases the lease", ctx do
    {:ok, _script} =
      FixtureInferenceRoute.script(ctx.model_id, [{:events, [{:text, "a"}]}])

    {:ok, response} = start(ctx)
    assert [_lease] = leases(ctx.source)
    response.cancel.()
    assert leases(ctx.source) == []
  end

  test "a consumer exiting before enumeration releases the lease", %{source: source} = ctx do
    {:ok, _script} =
      FixtureInferenceRoute.script(ctx.model_id, [{:events, [{:text, "a"}]}])

    parent = self()

    consume = fn ->
      {:ok, _response} = start(ctx)
      send(parent, :started)

      receive do
        :exit -> :ok
      end
    end

    consumer = start_supervised!({Task, consume})

    monitor = Process.monitor(consumer)

    assert_receive :started
    assert [%{owner: ^consumer}] = leases(source)
    drain_ref = make_ref()
    assert :ok = CodeLease.notify_when_drained(source, self(), drain_ref)

    send(consumer, :exit)
    assert_receive {:DOWN, ^monitor, :process, ^consumer, :normal}
    assert_receive {CodeLease, :drained, ^source, ^drain_ref}
    assert leases(source) == []
  end

  test "a failed start holds no lease and a missing route is unavailable", ctx do
    {:ok, _script} = FixtureInferenceRoute.script(ctx.model_id, [{:error, :rate_limited}])

    assert {:error, :rate_limited} =
             start(ctx)

    assert leases(ctx.source) == []

    assert {:error, {:inference_route_unavailable, "missing"}} =
             start(ctx, "missing")
  end

  test "the route is never cancelled after its stream finishes, even with an error finish",
       ctx do
    model_id = ctx.model_id

    {:ok, _script} =
      FixtureInferenceRoute.script(ctx.model_id, [
        {:events, [{:text, "done"}, {:finish, :stop}]},
        {:events, [{:text, "partial"}, {:finish, {:error, :boom}}]}
      ])

    {:ok, response} = start(ctx)
    assert {:ok, _result} = ReqLLMAdapter.process_stream(response)

    {:ok, failing} = start(ctx)
    assert {:error, :boom, "partial"} = ReqLLMAdapter.process_stream(failing)

    refute_receive {:fixture_route_cancelled, ^model_id}, 200
  end

  test "consumer death mid-stream cancels the route once and releases the lease",
       %{source: source} = ctx do
    model_id = ctx.model_id
    {:ok, _script} = FixtureInferenceRoute.script(ctx.model_id, [{:block_after, [{:text, "a"}]}])

    consume = fn ->
      {:ok, response} = start(ctx)
      Enum.each(response.stream, fn _chunk -> :ok end)
    end

    consumer = start_supervised!({Task, consume})

    assert_receive {:fixture_route_blocked, ^model_id}
    assert [%{owner: ^consumer}] = leases(source)
    drain_ref = make_ref()
    assert :ok = CodeLease.notify_when_drained(source, self(), drain_ref)

    Process.exit(consumer, :kill)

    assert_receive {:fixture_route_cancelled, ^model_id}
    assert_receive {CodeLease, :drained, ^source, ^drain_ref}
    assert leases(source) == []
    refute_receive {:fixture_route_cancelled, ^model_id}, 200
  end

  test "stopping early or cancelling cancels the route once", ctx do
    model_id = ctx.model_id

    {:ok, _script} =
      FixtureInferenceRoute.script(ctx.model_id, [{:events, [{:text, "a"}, {:text, "b"}]}])

    {:ok, response} = start(ctx)
    assert [%StreamChunk{text: "a"}] = Enum.take(response.stream, 1)
    response.cancel.()

    assert_receive {:fixture_route_cancelled, ^model_id}
    refute_receive {:fixture_route_cancelled, ^model_id}, 200
    assert leases(ctx.source) == []
  end

  test "raising route events end the stream as a route failure", ctx do
    model_id = ctx.model_id

    {:ok, _script} =
      FixtureInferenceRoute.script(ctx.model_id, [{:raise_after, [{:text, "partial"}]}])

    {:ok, response} = start(ctx)

    assert {:error, {:inference_route_failed, _route, {:raised, "fixture events failed"}},
            "partial"} =
             ReqLLMAdapter.process_stream(response)

    assert_receive {:fixture_route_cancelled, ^model_id}
    assert leases(ctx.source) == []
  end

  test "idle stream timeout cancels a stalled route once and releases its code lease",
       %{source: source} = ctx do
    model_id = ctx.model_id
    test_pid = self()
    clock = :atomics.new(1, [])

    {:ok, _script} =
      FixtureInferenceRoute.script(ctx.model_id, [{:mailbox, [{:text, "partial"}]}])

    drain_ref = make_ref()
    assert :ok = CodeLease.notify_when_drained(source, self(), drain_ref)
    assert_receive {CodeLease, :drained, ^source, ^drain_ref}

    consumer =
      Task.async(fn ->
        {:ok, response} = start(ctx)

        ReqLLMAdapter.process_stream(response,
          idle_timeout_ms: 1_000,
          idle_clock: {test_pid, clock}
        )
      end)

    consumer_pid = consumer.pid
    assert_receive {:fixture_mailbox_owner, ^model_id, ^consumer_pid}
    assert_receive {^clock, :stream_clock_ready, watchdog_pid}
    assert_receive {:fixture_mailbox_waiting, ^model_id, ^consumer_pid}
    assert [%{owner: ^consumer_pid}] = leases(source)

    drain_after = make_ref()
    assert :ok = CodeLease.notify_when_drained(source, self(), drain_after)

    :atomics.put(clock, 1, 1_000)
    ack = make_ref()
    send(watchdog_pid, {:advance_stream_clock, self(), 1_000, ack})
    assert_receive {^ack, :stream_clock_advanced, :expired}

    assert {:error, {:stream_idle_timeout, 1_000}, "partial"} = Task.await(consumer)
    assert_receive {:fixture_route_cancelled, ^model_id}
    assert_receive {CodeLease, :drained, ^source, ^drain_after}
    assert leases(source) == []
    refute_receive {:fixture_route_cancelled, ^model_id}, 200
  end

  test "slow-but-live contributed events including usage reset the stream idle window",
       %{source: source} = ctx do
    test_pid = self()
    clock = :atomics.new(1, [])

    gated_events =
      Stream.resource(
        fn -> 0 end,
        fn step ->
          send(test_pid, {:route_step_ready, step, self()})

          receive do
            {:emit_route_step, ^step, event} -> {[event], step + 1}
            {:finish_route_step, ^step} -> {:halt, :done}
          end
        end,
        fn _state -> :ok end
      )

    {:ok, _script} =
      FixtureInferenceRoute.script(ctx.model_id, [{:events, gated_events}])

    consumer =
      Task.async(fn ->
        {:ok, response} = start(ctx)

        ReqLLMAdapter.process_stream(response,
          idle_timeout_ms: 1_000,
          idle_clock: {test_pid, clock}
        )
      end)

    consumer_pid = consumer.pid
    assert_receive {^clock, :stream_clock_ready, watchdog_pid}

    assert_receive {:route_step_ready, 0, ^consumer_pid}
    assert advance_route_clock(watchdog_pid, clock, 800) == 200
    send(consumer_pid, {:emit_route_step, 0, {:thinking, "thinking"}})

    assert_receive {:route_step_ready, 1, ^consumer_pid}
    assert advance_route_clock(watchdog_pid, clock, 1_600) == 200

    send(
      consumer_pid,
      {:emit_route_step, 1,
       {:usage, %MingaAgent.InferenceRoute.Usage{input_tokens: 5, output_tokens: 2}}}
    )

    assert_receive {:route_step_ready, 2, ^consumer_pid}
    assert advance_route_clock(watchdog_pid, clock, 2_400) == 200
    send(consumer_pid, {:emit_route_step, 2, {:text, "live reply"}})

    assert_receive {:route_step_ready, 3, ^consumer_pid}
    send(consumer_pid, {:emit_route_step, 3, {:finish, :stop}})

    assert_receive {:route_step_ready, 4, ^consumer_pid}
    send(consumer_pid, {:finish_route_step, 4})

    assert {:ok, result} = Task.await(consumer)
    assert [%{text: "thinking"}, %{text: "live reply"}] = result.message.content
    assert leases(source) == []
  end

  test "a contributed route sending events to the PID captured at startup succeeds with idle timeout enabled",
       %{source: source} = ctx do
    model_id = ctx.model_id
    test_pid = self()
    clock = :atomics.new(1, [])

    {:ok, _script} = FixtureInferenceRoute.script(model_id, [{:mailbox, []}])

    consumer =
      Task.async(fn ->
        {:ok, response} = start(ctx)

        ReqLLMAdapter.process_stream(response,
          idle_timeout_ms: 1_000,
          idle_clock: {test_pid, clock}
        )
      end)

    consumer_pid = consumer.pid
    assert_receive {:fixture_mailbox_owner, ^model_id, ^consumer_pid}
    assert_receive {^clock, :stream_clock_ready, watchdog_pid}
    assert_receive {:fixture_mailbox_waiting, ^model_id, ^consumer_pid}

    assert advance_route_clock(watchdog_pid, clock, 700) == 300
    send(consumer_pid, {:fixture_mailbox_event, consumer_pid, {:text, "Caller mailbox reply"}})

    assert_receive {:fixture_mailbox_waiting, ^model_id, ^consumer_pid}
    send(consumer_pid, {:fixture_mailbox_event, consumer_pid, {:finish, :stop}})
    assert_receive {:fixture_mailbox_waiting, ^model_id, ^consumer_pid}
    send(consumer_pid, {:fixture_mailbox_done, consumer_pid})

    assert {:ok, result} = Task.await(consumer)
    assert [%{text: "Caller mailbox reply"}] = result.message.content
    assert leases(source) == []
  end

  defp advance_route_clock(watchdog, clock, now) do
    :atomics.put(clock, 1, now)
    ack = make_ref()
    send(watchdog, {:advance_stream_clock, self(), now, ack})
    assert_receive {^ack, :stream_clock_advanced, next}
    next
  end
end
