defmodule Minga.Parser.BufferLifecycleTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer.SyncSnapshot
  alias Minga.Parser.BufferConfig
  alias Minga.Parser.BufferLifecycle
  alias Minga.Parser.BufferRegistry
  alias Minga.Parser.ParseSync
  alias Minga.Parser.Protocol
  alias Minga.Parser.RequestHandler
  alias Minga.Parser.RequestState

  test "eviction fails deferred and in-flight requests and ignores late results" do
    buffer = start_supervised!({Minga.Buffer, content: "value", filetype: :elixir})
    config = %BufferConfig{language: "elixir"}
    stale_at = System.monotonic_time(:millisecond) - 1_000
    {id, :new, buffers} = BufferRegistry.register(BufferRegistry.new(), buffer, config, stale_at)

    deferred_token = make_ref()
    deferred_tag = make_ref()

    deferred = %{
      from: {self(), deferred_tag},
      buffer: buffer,
      command_builder: fn _buffer_id, _request_id -> <<>> end,
      fence: nil
    }

    requests = RequestState.defer(RequestState.new(), deferred_token, deferred)
    in_flight_tag = make_ref()

    handle = Minga.Buffer.RenderRevision.new()

    {_request_id, _command, requests} =
      RequestState.emit(
        requests,
        %{
          from: {self(), in_flight_tag},
          buffer: buffer,
          command_builder: &Protocol.encode_request_indent(&1, &2, 0),
          fence: {0, handle}
        },
        make_ref(),
        id
      )

    work = %ParseSync{} |> ParseSync.put_buffers(buffers) |> ParseSync.put_requests(requests)
    {[^buffer], work} = BufferLifecycle.evict_inactive(work, nil, [], 0)

    assert_receive {^deferred_tag, nil}
    assert_receive {^in_flight_tag, nil}
    assert BufferRegistry.fetch(work.buffers, buffer) == :error

    late_snapshot = %SyncSnapshot{
      buffer: buffer,
      token: deferred_token,
      version: 1,
      sequence: 1,
      changes: :unchanged,
      revision_handle: handle
    }

    assert ParseSync.handle_snapshot(work, nil, late_snapshot) == work
    assert RequestHandler.fail_request(work.requests, 1) == work.requests
    refute_receive {^deferred_tag, _reply}
    refute_receive {^in_flight_tag, _reply}
  end

  test "same-config re-registration allocates a fresh identity, closes old slot, and fails pending requests" do
    buffer = start_supervised!({Minga.Buffer, content: "value", filetype: :elixir})
    config = %BufferConfig{language: "elixir"}
    {first_id, work} = BufferLifecycle.register(%ParseSync{}, nil, buffer, config, "lib/a.ex")
    {:ok, first_reg} = BufferRegistry.fetch(work.buffers, buffer)

    deferred_tag = make_ref()

    requests =
      RequestState.defer(work.requests, make_ref(), %{
        from: {self(), deferred_tag},
        buffer: buffer,
        command_builder: fn _buffer_id, _request_id -> <<>> end,
        fence: nil
      })

    port = Port.open({:spawn_executable, System.find_executable("cat")}, [:binary, {:packet, 4}])
    work = ParseSync.put_requests(work, requests)

    {second_id, work} = BufferLifecycle.register(work, port, buffer, config, "lib/a.ex")
    {:ok, second_reg} = BufferRegistry.fetch(work.buffers, buffer)

    assert second_id != first_id
    assert second_reg.generation != first_reg.generation
    assert BufferRegistry.resolve(work.buffers, first_id) == nil
    assert BufferRegistry.resolve(work.buffers, second_id) == buffer
    assert_receive {^deferred_tag, nil}

    close_frame = Minga.Parser.Protocol.encode_close_buffer(first_id)
    assert_receive {^port, {:data, ^close_frame}}
    assert_receive {^port, {:data, _barrier}}

    Port.close(port)
  end
end
