defmodule Minga.Parser.ParseSyncTest do
  # Opens a real cat Port; keep it serialized with other OS-process tests.
  use ExUnit.Case, async: false

  @moduletag timeout: 60_000

  alias Minga.Buffer.EditDelta
  alias Minga.Buffer.RenderRevision
  alias Minga.Buffer.SyncSnapshot
  alias Minga.Language.Highlight.InjectionRange
  alias Minga.Parser.Budgets
  alias Minga.Parser.BufferConfig
  alias Minga.Parser.BufferRegistration
  alias Minga.Parser.BufferRegistry
  alias Minga.Parser.EventRouter
  alias Minga.Parser.InFlight
  alias Minga.Parser.ParseScheduler
  alias Minga.Parser.PortLifecycle
  alias Minga.Parser.ParseSync
  alias Minga.Parser.Protocol
  alias Minga.Parser.RequestHandler
  alias Minga.Parser.RequestState
  alias Minga.Parser.SnippetState
  alias Minga.Protocol.Opcodes

  test "a completion flushes fenced requests before repumping a dirty registration" do
    port = open_port()
    buffer = self()
    {id, work} = register_buffer(buffer)

    work = ParseSync.pump(work, port, buffer)
    assert_receive {:request_sync_snapshot, :full, ^buffer, token}

    work = ParseSync.handle_snapshot(work, port, full_snapshot(buffer, token))
    work = ParseSync.mark_dirty(work, port, buffer, 2)
    refute_received {:request_sync_snapshot, _, ^buffer, _}

    from = {buffer, make_ref()}
    builder = &Protocol.encode_request_indent(&1, &2, 0)

    assert {:noreply, requests} =
             RequestHandler.enqueue(
               port,
               work.buffers,
               work.requests,
               buffer,
               from,
               10_000,
               builder
             )

    assert_receive {:request_sync_snapshot, 0, ^buffer, request_token}

    work =
      work
      |> ParseSync.put_requests(requests)
      |> ParseSync.handle_snapshot(port, full_snapshot(buffer, request_token))

    # The written parse is watched by the stall timer of its unit, not by an admission timeout.
    assert work.scheduler.timeout_token == nil
    assert {_barrier, {:parse, ^buffer, _generation, 1, 1}} = InFlight.head(work.in_flight)
    assert ParseSync.handle_timeout(work, buffer, {:snapshot, token}) == :ok
    assert ParseSync.complete_parse(work, port, buffer, 2) == :stale
    refute_received {:request_sync_snapshot, _, ^buffer, _}

    assert {:ok, work, %BufferRegistration{id: ^id, phase: :idle, last_completed_version: 1}} =
             ParseSync.complete_parse(work, port, buffer, 1)

    assert {%{from: ^from, token: ^request_token}, _requests} =
             RequestState.pop_in_flight(work.requests, 1)

    assert_receive {:request_sync_snapshot, 1, ^buffer, next_token}

    assert {:ok, %BufferRegistration{phase: {:awaiting_snapshot, ^next_token}}} =
             BufferRegistry.fetch(work.buffers, buffer)

    assert ParseSync.complete_parse(work, port, buffer, 1) == :stale
    ParseSync.port_lost(work)
    Port.close(port)
  end

  test "a tree that skips a waiting request's sequence never receives that request" do
    port = open_port()
    buffer = self()
    {_id, work} = register_buffer(buffer)
    tag = make_ref()
    requests = fenced_request(work.requests, buffer, make_ref(), tag, 1)

    work = work |> ParseSync.put_requests(requests) |> ParseSync.pump(port, buffer)
    assert_receive {:request_sync_snapshot, :full, ^buffer, token}

    work = ParseSync.handle_snapshot(work, port, %{full_snapshot(buffer, token) | sequence: 2})
    {:ok, work, _completed} = ParseSync.complete_parse(work, port, buffer, 1)

    assert_received {^tag, nil}
    assert {:ok, work} = ParseSync.complete_unit(work, port, 1)
    refute InFlight.busy?(work.in_flight)
    Port.close(port)
  end

  test "a same-version restore rejects the old reply and uses a new parse attempt" do
    port = open_port()
    buffer = self()
    {id, work} = register_buffer(buffer)
    old_tag = make_ref()
    handle = RenderRevision.new()
    :ok = RenderRevision.publish(handle, 1)
    requests = fenced_request(work.requests, buffer, make_ref(), old_tag, 1, handle)

    work = work |> ParseSync.put_requests(requests) |> ParseSync.pump(port, buffer)
    assert_receive {:request_sync_snapshot, :full, ^buffer, token}

    work = ParseSync.handle_snapshot(work, port, full_snapshot(buffer, token))
    {:ok, work, _completed} = ParseSync.complete_parse(work, port, buffer, 1)
    {:ok, work} = ParseSync.complete_unit(work, port, 1)

    :ok = RenderRevision.publish(handle, 2)
    work = ParseSync.mark_dirty(work, port, buffer, 2)
    assert_receive {:request_sync_snapshot, 1, ^buffer, restore_token}

    restored = %{
      full_snapshot(buffer, restore_token)
      | sequence: 2,
        changes: {:full, "restored text"}
    }

    new_tag = make_ref()
    requests = fenced_request(work.requests, buffer, make_ref(), new_tag, 2, handle)
    work = work |> ParseSync.put_requests(requests) |> ParseSync.handle_snapshot(port, restored)

    snippets = SnippetState.new()

    {work, ^snippets} =
      EventRouter.route({:ok, {:indent_result, 1, 0, 4}}, port, work, snippets, %{})

    assert_received {^old_tag, nil}

    {:ok, work} = ParseSync.complete_unit(work, port, 2)

    assert ParseSync.complete_parse(work, port, buffer, 1) == :stale
    assert {:ok, work, _completed} = ParseSync.complete_parse(work, port, buffer, 2)
    {:ok, work} = ParseSync.complete_unit(work, port, 3)

    new_request =
      Protocol.encode_set_budget(work.budgets.request_ms) <>
        Protocol.encode_request_indent(id, 2, 0)

    assert_receive {^port, {:data, ^new_request}}

    {work, ^snippets} =
      EventRouter.route({:ok, {:indent_result, 2, 0, -1}}, port, work, snippets, %{})

    assert_received {^new_tag, -1}
    ParseSync.port_lost(work)
    Port.close(port)
  end

  test "a retired buffer revision cannot confirm an otherwise exact result" do
    port = open_port()
    buffer = self()
    {_id, work} = register_parsed_buffer(buffer)
    handle = RenderRevision.new()
    tag = make_ref()
    requests = fenced_request(work.requests, buffer, make_ref(), tag, 0, handle)

    {requests, in_flight} =
      RequestHandler.flush_buffer(port, requests, work.in_flight, work.buffers, buffer, 0)

    work = work |> ParseSync.put_requests(requests) |> ParseSync.put_in_flight(in_flight)
    true = :ets.delete(handle)

    {work, _snippets} =
      EventRouter.route({:ok, {:indent_result, 1, 0, 4}}, port, work, SnippetState.new(), %{})

    assert_received {^tag, nil}
    ParseSync.port_lost(work)
    Port.close(port)
  end

  test "a failed write returns the updated registration and admission for restart" do
    port = open_port()
    buffer = self()
    {id, work} = register_buffer(buffer)
    work = ParseSync.pump(work, port, buffer)
    assert_receive {:request_sync_snapshot, :full, ^buffer, token}
    timer = ParseScheduler.timeout_ref(work.scheduler)
    Port.close(port)

    assert ParseSync.handle_snapshot(work, port, full_snapshot(buffer, make_ref())) == work

    assert {:port_write_failed, work} =
             ParseSync.handle_snapshot(work, port, full_snapshot(buffer, token))

    assert {:ok, %BufferRegistration{id: ^id, phase: :idle, force_full?: true}} =
             BufferRegistry.fetch(work.buffers, buffer)

    assert {2, _buffers} = BufferRegistry.next_parse_version(work.buffers)
    assert ParseScheduler.activate_next(work.scheduler) == :empty
    assert Process.read_timer(timer) == false
    assert ParseSync.handle_timeout(work, buffer, {:snapshot, token}) == :ok

    port = open_port()
    work = ParseSync.restart_pumps(work, port)
    assert_receive {:request_sync_snapshot, :full, ^buffer, retry_token}
    refute retry_token == token
    assert BufferRegistry.buffer_id(work.buffers, buffer) == id
    ParseSync.reset_admission(work)
    Port.close(port)
  end

  test "a restarted parser admits a shown buffer before buffers no window shows" do
    port = open_port()
    hidden = Enum.map(1..3, fn _ -> start_forwarder() end)
    # The newest pid sorts last among the registrations, so it is not admitted first by accident.
    shown = start_forwarder()

    work =
      Enum.reduce([shown | hidden], %ParseSync{}, fn buffer, work ->
        work |> register_buffer(buffer) |> elem(1)
      end)

    work = work |> ParseSync.set_visible([shown]) |> ParseSync.restart_pumps(port)

    # Only the admitted buffer is asked for its text.
    assert ParseScheduler.active?(work.scheduler, shown)
    assert_receive {:forwarded, {:request_sync_snapshot, :full, _reply_to, _token}}
    refute_receive {:forwarded, {:request_sync_snapshot, _, _, _}}, 50
    ParseSync.reset_admission(work)
    Port.close(port)
  end

  test "a request on an unedited buffer waits for its first parse while another buffer holds admission" do
    port = open_port()
    first = self()
    second = start_forwarder()
    {_first_id, work} = register_buffer(first)
    {second_id, work} = register_buffer(work, second)

    work = ParseSync.pump(work, port, first)
    assert_receive {:request_sync_snapshot, :full, ^first, first_token}
    work = ParseSync.pump(work, port, second)
    refute_received {:forwarded, {:request_sync_snapshot, _, _, _}}

    from = {first, make_ref()}

    assert {:noreply, requests} =
             RequestHandler.enqueue(
               port,
               work.buffers,
               work.requests,
               second,
               from,
               10_000,
               &Protocol.encode_request_indent(&1, &2, 0)
             )

    assert_receive {:forwarded, {:request_sync_snapshot, 0, ^first, request_token}}

    unedited = %SyncSnapshot{
      buffer: second,
      token: request_token,
      version: 1,
      sequence: 0,
      changes: :unchanged,
      revision_handle: RenderRevision.new()
    }

    work =
      work
      |> ParseSync.put_requests(requests)
      |> ParseSync.handle_snapshot(port, unedited)

    # The parser has no tree for the second buffer yet, so the request is not written.
    assert {nil, _requests} = RequestState.pop_in_flight(work.requests, 1)

    work = ParseSync.handle_snapshot(work, port, full_snapshot(first, first_token))
    {:ok, work, _completed} = ParseSync.complete_parse(work, port, first, 1)
    assert {nil, _requests} = RequestState.pop_in_flight(work.requests, 1)

    assert_receive {:forwarded, {:request_sync_snapshot, :full, ^first, second_token}}
    second_full = %{full_snapshot(second, second_token) | sequence: 0}
    work = ParseSync.handle_snapshot(work, port, second_full)
    assert {nil, _requests} = RequestState.pop_in_flight(work.requests, 1)

    {:ok, work, _completed} = ParseSync.complete_parse(work, port, second, 2)

    assert {%{from: ^from, token: ^request_token}, _requests} =
             RequestState.pop_in_flight(work.requests, 1)

    request_frame =
      Protocol.encode_set_budget(work.budgets.request_ms) <>
        Protocol.encode_request_indent(second_id, 1, 0)

    assert_receive {^port, {:data, ^request_frame}}

    ParseSync.port_lost(work)
    Port.close(port)
  end

  test "a failed request write replies once and leaves its wire ID available" do
    buffer = self()
    {id, work} = register_parsed_buffer(buffer)
    failed_token = make_ref()
    failed_tag = make_ref()
    requests = fenced_request(work.requests, buffer, failed_token, failed_tag)

    closed_port = open_port()
    Port.close(closed_port)

    {requests, in_flight} =
      RequestHandler.flush_buffer(closed_port, requests, work.in_flight, work.buffers, buffer, 0)

    assert_receive {^failed_tag, nil}
    refute InFlight.busy?(in_flight)
    requests = RequestHandler.timeout(requests, failed_token)
    refute_received {^failed_tag, _}

    port = open_port()
    tag = make_ref()
    requests = fenced_request(requests, buffer, make_ref(), tag)

    {_requests, in_flight} =
      RequestHandler.flush_buffer(port, requests, in_flight, work.buffers, buffer, 0)

    expected = Protocol.encode_request_indent(id, 1, 0)
    assert_receive {^port, {:data, ^expected}}
    assert {_barrier, {:request, 1, {^buffer, ^id}, 0, _tree}} = InFlight.head(in_flight)
    PortLifecycle.reset_units(in_flight)

    Port.close(port)
  end

  test "a parse, an edit and a request are each written with the set_budget right before the command it covers" do
    port = open_port()
    buffer = self()
    {id, work} = register_buffer(buffer)
    budgets = Budgets.new([], [])

    work = ParseSync.pump(work, port, buffer)
    assert_receive {:request_sync_snapshot, :full, ^buffer, token}
    work = ParseSync.handle_snapshot(work, port, full_snapshot(buffer, token))

    # The language setup comes first, outside the budget.
    budgeted_parse =
      Protocol.encode_set_budget(budgets.parse_ms) <>
        Protocol.encode_parse_buffer(id, 1, "content")

    assert_receive {^port, {:data, parse_frame}}
    assert String.ends_with?(parse_frame, budgeted_parse)
    refute parse_frame == budgeted_parse
    assert_receive {^port, {:data, _barrier}}
    {:ok, work, _completed} = ParseSync.complete_parse(work, port, buffer, 1)

    work = ParseSync.mark_dirty(work, port, buffer, 2)
    assert_receive {:request_sync_snapshot, 1, ^buffer, token}
    delta = EditDelta.insertion(0, {0, 0}, "x", {0, 1})

    snapshot = %{
      full_snapshot(buffer, token)
      | version: 2,
        sequence: 2,
        changes: {:edits, [delta]}
    }

    work = ParseSync.handle_snapshot(work, port, snapshot)

    edit = Protocol.encode_edit_buffer(id, 2, [Map.from_struct(delta)])
    assert_receive {^port, {:data, edit_frame}}
    assert edit_frame == Protocol.encode_set_budget(budgets.parse_ms) <> edit
    assert_receive {^port, {:data, _barrier}}
    {:ok, work, _completed} = ParseSync.complete_parse(work, port, buffer, 2)

    requests = fenced_request(work.requests, buffer, make_ref(), make_ref(), 2)

    {_requests, in_flight} =
      RequestHandler.flush_buffer(port, requests, work.in_flight, work.buffers, buffer, 750)

    request_frame = Protocol.encode_set_budget(750) <> Protocol.encode_request_indent(id, 1, 0)
    assert_receive {^port, {:data, ^request_frame}}
    PortLifecycle.reset_units(in_flight)
    Port.close(port)
  end

  test "a deferred exact request is rejected as stale instead of running against a newer revision" do
    port = open_port()
    buffer = self()
    {_id, work} = register_parsed_buffer(buffer)
    {:ok, registration} = BufferRegistry.fetch(work.buffers, buffer)

    {:ok, newer} =
      registration
      |> BufferRegistration.await_snapshot(make_ref())
      |> BufferRegistration.begin_parse(2, 2, false)
      |> BufferRegistration.complete_parse(2)

    work = ParseSync.put_buffers(work, BufferRegistry.put(work.buffers, buffer, newer))
    response = make_ref()
    token = make_ref()
    requests = defer_exact(work.requests, token, response, 1, &ancestor_command/2)

    {requests, in_flight} =
      RequestHandler.flush_buffer(port, requests, work.in_flight, work.buffers, buffer, 0)

    assert_received {^response, {:error, :stale}}
    refute_received {^port, {:data, _}}
    refute InFlight.busy?(in_flight)
    assert RequestState.take_buffer(requests, buffer) == {[], requests}
    Port.close(port)
  end

  test "a malformed chain reply can only settle the matching ancestor request at the FIFO head" do
    port = open_port()
    {id, work} = register_parsed_buffer(self())
    indent = make_ref()
    chain = make_ref()

    work = write_exact(work, port, indent, &Protocol.encode_request_indent(&1, &2, 0))
    work = write_exact(work, port, chain, &ancestor_command/2)
    assert_receive {^port, {:data, <<0x47, ^id::32, 2::32, 0::32, 1::32>>}}

    # Neither the unrelated head's ID nor an ancestor request behind it can settle.
    work = route_payload(work, port, <<0x48, 1::32, 0>>)
    work = route_payload(work, port, <<0x48, 2::32, 0>>)
    refute_received {^indent, _}
    refute_received {^chain, _}

    work = route_payload(work, port, <<0x37, 1::32, 0::32, 4::signed-32>>)
    assert_received {^indent, {:ok, 4}}
    {:ok, work} = ParseSync.complete_unit(work, port, 1)

    work = route_payload(work, port, <<0x48, 0::24>>)
    refute_received {^chain, _}
    work = route_payload(work, port, <<0x48, 2::32, 0>>)
    assert_received {^chain, {:error, :unavailable}}

    work = route_payload(work, port, <<0x48, 2::32, 0::32>>)
    refute_received {^chain, _}
    ParseSync.port_lost(work)
    Port.close(port)
  end

  test "an exact empty ancestor chain is a success, unlike the short reply" do
    port = open_port()
    {_id, work} = register_parsed_buffer(self())
    empty = make_ref()
    unavailable = make_ref()

    work = write_exact(work, port, empty, &ancestor_command/2)
    work = route_payload(work, port, <<0x3D, 1::32, 0>>)
    work = route_payload(work, port, <<0x37, 1::32>>)
    refute_received {^empty, _}

    work = route_payload(work, port, <<0x48, 1::32, 0::32>>)
    assert_received {^empty, {:ok, []}}
    {:ok, work} = ParseSync.complete_unit(work, port, 1)

    work = write_exact(work, port, unavailable, &ancestor_command/2)
    work = route_payload(work, port, <<0x48, 2::32>>)
    assert_received {^unavailable, {:error, :unavailable}}
    ParseSync.port_lost(work)
    Port.close(port)
  end

  test "ParseSync.hold only turns syntax off when the unit matches the active :parsing phase and version" do
    buffer = self()
    {_id, work} = register_parsed_buffer(buffer)
    {:ok, idle} = BufferRegistry.fetch(work.buffers, buffer)

    assert ParseSync.hold(work, {:parse, buffer, idle.generation, 1, 0}) == :not_registered

    parsing =
      idle
      |> BufferRegistration.await_snapshot(make_ref())
      |> BufferRegistration.begin_parse(2, 1, false)

    work = ParseSync.put_buffers(work, BufferRegistry.put(work.buffers, buffer, parsing))
    assert ParseSync.hold(work, {:parse, buffer, parsing.generation, 1, 0}) == :not_registered

    assert {:held, ^buffer, held, _work} =
             ParseSync.hold(work, {:parse, buffer, parsing.generation, 2, 1})

    assert held.phase == :syntax_off
  end

  test "force_parse drops superseded parse unversioned metadata until the new parse reaches the FIFO head" do
    port = open_port()
    buffer = self()
    {id, work} = register_buffer(buffer)
    {:ok, %{generation: generation}} = BufferRegistry.fetch(work.buffers, buffer)

    work = ParseSync.pump(work, port, buffer)
    assert_receive {:request_sync_snapshot, :full, ^buffer, token1}
    work = ParseSync.handle_snapshot(work, port, %{full_snapshot(buffer, token1) | sequence: 1})
    assert {1, {:parse, ^buffer, ^generation, 1, 1}} = InFlight.head(work.in_flight)

    work = ParseSync.force_parse(work, port, buffer)
    assert_receive {:request_sync_snapshot, :full, ^buffer, token2}
    work = ParseSync.handle_snapshot(work, port, %{full_snapshot(buffer, token2) | sequence: 2})

    # Parse 2 owns the registration, while parse 1 still sits at the head of the Port FIFO.
    assert {:ok, %BufferRegistration{phase: {:parsing, 2, 2}}} =
             BufferRegistry.fetch(work.buffers, buffer)

    assert {1, {:parse, ^buffer, ^generation, 1, 1}} = InFlight.head(work.in_flight)

    work =
      work
      |> route_payload(port, highlight_names_frame(id, ["old1"]))
      |> route_payload(port, injection_ranges_frame(id, 0, 3, "sql"))

    refute_received {:deliver_syntax, _}

    work =
      work
      |> route_payload(port, <<Opcodes.parse_complete(), id::32, 1::32>>)
      |> route_payload(port, <<Opcodes.language_at_response(), 1::32, 0::16>>)

    refute_received {:deliver_syntax, _}
    assert {2, {:parse, ^buffer, ^generation, 2, 2}} = InFlight.head(work.in_flight)

    work =
      work
      |> route_payload(port, highlight_names_frame(id, ["new2"]))
      |> route_payload(port, injection_ranges_frame(id, 0, 4, "heex"))
      |> route_payload(port, <<Opcodes.parse_complete(), id::32, 2::32>>)

    expected_parse = {generation, 2, 2}

    assert_receive {:deliver_syntax, {:result, ^expected_parse, {:names, ["new2"]}}}

    assert_receive {:deliver_syntax,
                    {:result, ^expected_parse,
                     {:injections,
                      [%InjectionRange{start_byte: 0, end_byte: 4, language: "heex"}]}}}

    assert_receive {:deliver_syntax, {:result, ^expected_parse, :parse_complete}}

    assert {:ok, work} = ParseSync.complete_unit(work, port, 2)
    refute InFlight.busy?(work.in_flight)
    Port.close(port)
  end

  # A parse the parser stops in its fold query has already sent its names and injection ranges, before
  # `budget_exceeded`, while that parse is still the FIFO head, so they are delivered as that parse's.
  test "a parse stopped in its fold query delivers the metadata it sent before budget_exceeded" do
    port = open_port()
    buffer = self()
    {id, work} = register_buffer(buffer)
    {:ok, %{generation: generation}} = BufferRegistry.fetch(work.buffers, buffer)

    work = ParseSync.pump(work, port, buffer)
    assert_receive {:request_sync_snapshot, :full, ^buffer, token}
    # Version 1 and sequence 5 differ, so a delivery stamped with the wrong one of them fails.
    work = ParseSync.handle_snapshot(work, port, %{full_snapshot(buffer, token) | sequence: 5})
    assert {1, {:parse, ^buffer, ^generation, 1, 5}} = InFlight.head(work.in_flight)

    # The parser's order: names, line spans, injection ranges, then the fold query's budget stop.
    work =
      work
      |> route_payload(port, highlight_names_frame(id, ["keyword"]))
      |> route_payload(port, <<Opcodes.highlight_line_spans(), id::32, 1::32, 0::32>>)
      |> route_payload(port, injection_ranges_frame(id, 0, 3, "sql"))

    expected_parse = {generation, 1, 5}
    assert_receive {:deliver_syntax, {:result, ^expected_parse, {:names, ["keyword"]}}}
    assert_receive {:deliver_syntax, {:result, ^expected_parse, {:line_spans, _lines}}}

    assert_receive {:deliver_syntax,
                    {:result, ^expected_parse,
                     {:injections, [%InjectionRange{start_byte: 0, end_byte: 3, language: "sql"}]}}}

    stop = <<Opcodes.budget_exceeded(), 0, id::32, 1::32>>

    assert {:held, _contained, _work, _snippets} =
             EventRouter.route(Protocol.decode_event(stop), port, work, SnippetState.new(), %{})

    Port.close(port)
  end

  test "unversioned metadata is dropped when the FIFO head belongs to a different unit or is idle" do
    port = open_port()
    first = start_forwarder()
    second = self()
    {first_id, work} = register_buffer(first)
    {second_id, work} = register_buffer(work, second)
    {:ok, %{generation: second_gen}} = BufferRegistry.fetch(work.buffers, second)

    work = ParseSync.pump(work, port, first)
    assert_receive {:forwarded, {:request_sync_snapshot, :full, ^second, token1}}

    work = ParseSync.handle_snapshot(work, port, %{full_snapshot(first, token1) | sequence: 1})
    assert {1, {:parse, ^first, _, 1, 1}} = InFlight.head(work.in_flight)

    # Second is marked :parsing manually (no matching FIFO head yet), so unversioned frames for it drop.
    {:ok, second_reg} = BufferRegistry.fetch(work.buffers, second)

    second_parsing =
      second_reg
      |> BufferRegistration.await_snapshot(make_ref())
      |> BufferRegistration.begin_parse(2, 5, true)

    work = ParseSync.put_buffers(work, BufferRegistry.put(work.buffers, second, second_parsing))

    work =
      work
      |> route_payload(port, highlight_names_frame(second_id, ["stray"]))
      |> route_payload(port, injection_ranges_frame(second_id, 0, 2, "json"))

    refute_received {:deliver_syntax, _}

    # First's matching FIFO head delivers cleanly; once idle, second's unversioned events still drop.
    work =
      work
      |> route_payload(port, highlight_names_frame(first_id, ["first"]))
      |> route_payload(port, <<Opcodes.language_at_response(), 1::32, 0::16>>)

    assert_receive {:forwarded, {:deliver_syntax, {:result, {_, 1, 1}, {:names, ["first"]}}}}
    assert InFlight.head(work.in_flight) == :idle

    work = route_payload(work, port, highlight_names_frame(second_id, ["idle_stray"]))
    refute_received {:deliver_syntax, _}

    assert {:ok, %BufferRegistration{generation: ^second_gen}} =
             BufferRegistry.fetch(work.buffers, second)

    ParseSync.port_lost(work)
    Port.close(port)
  end

  defp ancestor_command(id, request_id),
    do: Protocol.encode_request_ancestor_chain(id, request_id, 0, 1)

  defp defer_exact(requests, token, tag, sequence, builder) do
    buffer = self()
    handle = RenderRevision.new()
    :ok = RenderRevision.publish(handle, sequence)

    requests =
      RequestState.defer(requests, token, %{
        from: {:exact, {buffer, tag}, sequence},
        buffer: buffer,
        command_builder: builder,
        fence: nil
      })

    {:ok, requests} = RequestState.satisfy_fence(requests, token, buffer, {sequence, handle})
    requests
  end

  defp write_exact(work, port, tag, builder) do
    buffer = self()
    requests = defer_exact(work.requests, make_ref(), tag, 0, builder)

    {requests, in_flight} =
      RequestHandler.flush_buffer(port, requests, work.in_flight, work.buffers, buffer, 0)

    work |> ParseSync.put_requests(requests) |> ParseSync.put_in_flight(in_flight)
  end

  defp route_payload(work, port, payload) do
    case EventRouter.route(Protocol.decode_event(payload), port, work, SnippetState.new(), %{}) do
      {:parsed, work, _snippets} -> work
      {work, _snippets} -> work
    end
  end

  defp highlight_names_frame(buffer_id, names) do
    encoded =
      for name <- names, into: <<>> do
        <<byte_size(name)::16, name::binary>>
      end

    <<Opcodes.highlight_names(), buffer_id::32, length(names)::16, encoded::binary>>
  end

  defp injection_ranges_frame(buffer_id, start_byte, end_byte, language) do
    <<Opcodes.injection_ranges(), buffer_id::32, 1::32, start_byte::32, end_byte::32,
      byte_size(language)::16, language::binary>>
  end

  defp fenced_request(requests, buffer, token, tag, sequence \\ 0, handle \\ RenderRevision.new()) do
    requests =
      RequestState.defer(requests, token, %{
        from: {buffer, tag},
        buffer: buffer,
        command_builder: &Protocol.encode_request_indent(&1, &2, 0),
        fence: nil
      })

    {:ok, requests} = RequestState.satisfy_fence(requests, token, buffer, {sequence, handle})
    requests
  end

  defp register_buffer(work \\ %ParseSync{}, buffer) do
    config = %BufferConfig{language: "elixir"}
    {id, :new, buffers} = BufferRegistry.register(work.buffers, buffer, config, 0)
    {id, ParseSync.put_buffers(work, buffers)}
  end

  # A registration whose first full parse has completed, so the parser has its tree and its requests can be written.
  defp register_parsed_buffer(buffer) do
    {id, work} = register_buffer(buffer)
    {:ok, registration} = BufferRegistry.fetch(work.buffers, buffer)

    {:ok, parsed} =
      registration
      |> BufferRegistration.await_snapshot(make_ref())
      |> BufferRegistration.begin_parse(1, 0, true)
      |> BufferRegistration.complete_parse(1)

    {id, ParseSync.put_buffers(work, BufferRegistry.put(work.buffers, buffer, parsed))}
  end

  # Stands in for a second buffer process. It forwards what the parser sync sends it to the test, which replies.
  defp start_forwarder do
    test = self()
    spawn_link(fn -> forward(test) end)
  end

  defp forward(test) do
    receive do
      message ->
        send(test, {:forwarded, message})
        forward(test)
    end
  end

  defp full_snapshot(buffer, token) do
    %SyncSnapshot{
      buffer: buffer,
      token: token,
      version: 1,
      sequence: 1,
      changes: {:full, "content"},
      revision_handle: RenderRevision.new()
    }
  end

  defp open_port do
    # The state transitions only need a writable Port; highlighting is tested against the Rust parser binary.
    Port.open({:spawn_executable, System.find_executable("cat")}, [:binary, {:packet, 4}])
  end
end
