defmodule Drive.TargetDiscovery.Proxy do
  @moduledoc false
  use GenServer

  alias Drive.TargetDiscovery.{Client, Evaluator}
  alias Minga.MCP.Protocol

  @max_queued_replies 16
  @max_queued_bytes 4 * 1024 * 1024

  @type summary :: %{
          calls: non_neg_integer(),
          failed: non_neg_integer(),
          bytes: non_neg_integer(),
          named_input: boolean()
        }

  @spec with_relay(Path.t(), pid(), map(), map(), String.t(), String.t(), Path.t(), (-> result)) ::
          {result, summary()}
        when result: var
  def with_relay(path, client, discovery, tool_list, instance, trial_case, log, fun) do
    {:ok, proxy} =
      GenServer.start_link(
        __MODULE__,
        {path, client, discovery, tool_list, instance, trial_case, log}
      )

    try do
      result = fun.()
      {result, GenServer.call(proxy, :finish, :infinity)}
    after
      GenServer.stop(proxy)
    end
  end

  @spec bridge(Path.t()) :: :ok
  def bridge(path) do
    :ok = :io.setopts(:standard_io, [:binary, encoding: :latin1])
    {:ok, socket} = :gen_tcp.connect({:local, path}, 0, [:binary, active: false])
    reader = spawn_link(fn -> forward_stdin(socket) end)

    try do
      forward_stdout(socket)
    after
      Process.unlink(reader)
      Process.exit(reader, :shutdown)
      :gen_tcp.close(socket)
    end
  end

  defp forward_stdin(socket) do
    case IO.binread(:stdio, :line) do
      line when is_binary(line) ->
        case :gen_tcp.send(socket, line) do
          :ok -> forward_stdin(socket)
          {:error, _closed} -> :ok
        end

      :eof ->
        :gen_tcp.shutdown(socket, :write)
        :ok

      {:error, reason} ->
        :gen_tcp.close(socket)
        raise RuntimeError, "Could not read benchmark relay stdin: #{inspect(reason)}"
    end
  end

  defp forward_stdout(socket) do
    case :gen_tcp.recv(socket, 0) do
      {:ok, chunk} ->
        :ok = IO.binwrite(:stdio, chunk)
        forward_stdout(socket)

      {:error, :closed} ->
        :ok

      {:error, reason} ->
        raise RuntimeError, "Could not read benchmark relay socket: #{inspect(reason)}"
    end
  end

  @impl GenServer
  def init({path, client, discovery, tool_list, instance, trial_case, log_path}) do
    log = File.open!(log_path, [:write, :binary, :raw])

    {:ok, listener} =
      :gen_tcp.listen(0, [
        :binary,
        ifaddr: {:local, path},
        active: false,
        packet: :line,
        packet_size: 1_048_576
      ])

    accept(listener)

    tools = Enum.filter(tool_list["tools"], &(&1["name"] in Evaluator.tools()))

    {:ok,
     %{
       listener: listener,
       connection: nil,
       client: client,
       discovery: discovery,
       tool_list: %{tool_list | "tools" => tools},
       server_info: Protocol.server_info(discovery),
       instance: instance,
       case: trial_case,
       log: log,
       returned: %{},
       pending: %{},
       summary: %{calls: 0, failed: 0, bytes: 0, named_input: false}
     }}
  end

  @impl GenServer
  def handle_call(:finish, _from, state) do
    state = disconnect(state)
    {:reply, state.summary, state}
  end

  @impl GenServer
  def handle_info({:accepted, socket}, state) do
    proxy = self()
    writer = spawn_link(fn -> write_replies(proxy, socket) end)

    connection = %{
      socket: socket,
      writer: writer,
      writing?: false,
      queue: :queue.new(),
      queued_bytes: 0
    }

    :inet.setopts(socket, active: :once)
    {:noreply, %{state | connection: connection}}
  end

  def handle_info({:tcp, socket, line}, %{connection: %{socket: socket}} = state) do
    state =
      case JSON.decode(line) do
        {:ok, message} -> dispatch(message, state)
        {:error, _reason} -> emit(state, Protocol.error(nil, -32_700, "Invalid JSON"))
      end

    # Dispatch may have closed the connection if its reply would overflow the queue.
    if match?(%{socket: ^socket}, state.connection), do: :inet.setopts(socket, active: :once)
    {:noreply, state}
  end

  def handle_info({:tcp_closed, socket}, %{connection: %{socket: socket}} = state),
    do: {:noreply, reconnect(state)}

  def handle_info({:tcp_error, socket, _reason}, %{connection: %{socket: socket}} = state),
    do: {:noreply, reconnect(state)}

  def handle_info({:tcp_closed, _socket}, state), do: {:noreply, state}
  def handle_info({:tcp_error, _socket, _reason}, state), do: {:noreply, state}
  def handle_info({:tcp, _socket, _line}, state), do: {:noreply, state}

  def handle_info(
        {:reply_written, writer, :ok},
        %{connection: %{writer: writer} = connection} = state
      ) do
    connection =
      case :queue.out(connection.queue) do
        {{:value, {wire, bytes}}, queue} ->
          send(writer, {:reply, wire})
          %{connection | queue: queue, queued_bytes: connection.queued_bytes - bytes}

        {:empty, _queue} ->
          %{connection | writing?: false}
      end

    {:noreply, %{state | connection: connection}}
  end

  def handle_info(
        {:reply_written, writer, {:error, _reason}},
        %{connection: %{writer: writer}} = state
      ),
      do: {:noreply, reconnect(state)}

  def handle_info({:reply_written, _writer, _result}, state), do: {:noreply, state}

  def handle_info({:target_discovery_mcp, client, upstream_id, reply}, %{client: client} = state) do
    # The client can reuse a cancelled ID even if the old upstream result is in our mailbox.
    case Enum.find(state.pending, fn {_id, {upstream, _record}} -> upstream == upstream_id end) do
      {id, {_upstream, record}} ->
        result =
          case reply do
            {:ok, response} -> Evaluator.agent_result(record["tool"], response, state.case)
            {:error, _reason} -> connection_error()
          end

        state = %{state | pending: Map.delete(state.pending, id)}
        {:noreply, finish_tool(state, id, record, result, false)}

      nil ->
        {:noreply, state}
    end
  end

  @impl GenServer
  def terminate(_reason, state) do
    :gen_tcp.close(state.listener)
    disconnect(state)
    :file.close(state.log)
    :ok
  end

  defp accept(listener) do
    proxy = self()

    spawn_link(fn ->
      case :gen_tcp.accept(listener) do
        {:ok, socket} ->
          case :gen_tcp.controlling_process(socket, proxy) do
            :ok -> send(proxy, {:accepted, socket})
            {:error, _stopped} -> :gen_tcp.close(socket)
          end

        {:error, :closed} ->
          :ok

        {:error, reason} ->
          raise RuntimeError, "Benchmark relay could not accept a connection: #{inspect(reason)}"
      end
    end)
  end

  defp reconnect(state) do
    state = disconnect(state)
    accept(state.listener)
    state
  end

  defp disconnect(%{connection: nil} = state), do: state

  defp disconnect(%{connection: connection} = state) do
    # Closing the socket wakes a blocked send. The stop message also retires an idle writer.
    :gen_tcp.close(connection.socket)
    send(connection.writer, :stop)
    Enum.reduce(Map.keys(state.pending), %{state | connection: nil}, &cancel(&2, &1))
  end

  defp write_replies(proxy, socket) do
    receive do
      {:reply, wire} ->
        result = :gen_tcp.send(socket, wire)
        send(proxy, {:reply_written, self(), result})
        if result == :ok, do: write_replies(proxy, socket)

      :stop ->
        :ok
    end
  end

  defp dispatch(message, state) do
    case Protocol.validate_request(message) do
      {:cancel, id} -> cancel(state, id)
      {:request, id, method, params} -> dispatch_request(state, id, method, params)
      {:error, envelope} -> emit(state, envelope)
      :ignore -> state
    end
  end

  defp dispatch_request(state, id, method, params) do
    if Map.has_key?(state.pending, id) do
      emit(state, Protocol.error(id, -32_600, "Request ID already in use"))
    else
      dispatch_method(state, id, method, params)
    end
  end

  defp dispatch_method(state, id, "server/discover", _params),
    do: emit_result(state, id, state.discovery)

  defp dispatch_method(state, id, "tools/list", %{"cursor" => _cursor}),
    do: emit(state, Protocol.error(id, -32_602, "Invalid tools/list cursor"))

  defp dispatch_method(state, id, "tools/list", _params),
    do: emit_result(state, id, state.tool_list)

  defp dispatch_method(state, id, "tools/call", params), do: call_tool(state, id, params)

  defp dispatch_method(state, id, _method, _params),
    do:
      emit(state, Protocol.error(id, -32_601, "Method not found; use MCP #{Protocol.version()}"))

  defp call_tool(state, id, params) do
    calls = state.summary.calls + 1
    state = put_in(state.summary.calls, calls)
    name = params["name"]
    args = Map.get(params, "arguments", %{})
    record = %{"call" => calls, "tool" => name, "arguments" => args}

    rejection =
      if calls > Evaluator.budget(),
        do: "The eight-call budget has been exhausted.",
        else: Evaluator.rejection(name, args, state.instance, state.returned)

    if rejection do
      finish_tool(state, id, record, Evaluator.text_result(rejection), true)
    else
      forward_tool(state, id, record, name, args)
    end
  end

  defp forward_tool(state, id, record, name, args) do
    named_input =
      state.summary.named_input or Evaluator.named_input?(state.case, name, args, state.returned)

    state = put_in(state.summary.named_input, named_input)

    case Client.request(state.client, "tools/call", %{"name" => name, "arguments" => args}) do
      {:ok, upstream} -> %{state | pending: Map.put(state.pending, id, {upstream, record})}
      {:error, _reason} -> finish_tool(state, id, record, connection_error(), false)
    end
  end

  defp connection_error, do: Evaluator.text_result("The editor MCP connection failed.")

  defp cancel(state, id) do
    case Map.pop(state.pending, id) do
      {{upstream, record}, pending} ->
        state = record_call(%{state | pending: pending}, record, 0, "Cancelled", false)
        :ok = Client.cancel(state.client, upstream)
        state

      {nil, _pending} ->
        state
    end
  end

  defp finish_tool(state, id, record, result, rejected) do
    returned =
      case result do
        %{"isError" => false, "structuredContent" => %{"targets" => targets}} ->
          Enum.reduce(targets, state.returned, &Map.put(&2, &1["name"], &1))

        _ ->
          state.returned
      end

    response = Protocol.result(id, result, state.server_info)
    wire = [JSON.encode_to_iodata!(response), ?\n]
    bytes = IO.iodata_length(wire)
    state = record_call(state, record, bytes, Evaluator.error_text(response), rejected)
    enqueue_reply(%{state | returned: returned}, wire, bytes)
  end

  defp record_call(state, record, bytes, error, rejected) do
    record =
      Map.merge(record, %{
        "response_bytes" => bytes,
        "error" => error,
        "rejected_by_evaluator" => rejected
      })

    :ok = :file.write(state.log, [JSON.encode_to_iodata!(record), ?\n])

    summary = %{
      state.summary
      | failed: state.summary.failed + if(error, do: 1, else: 0),
        bytes: state.summary.bytes + bytes
    }

    %{state | summary: summary}
  end

  defp emit_result(state, id, result),
    do: emit(state, Protocol.result(id, result, state.server_info))

  defp emit(state, response) do
    wire = [JSON.encode_to_iodata!(response), ?\n]
    enqueue_reply(state, wire, IO.iodata_length(wire))
  end

  defp enqueue_reply(%{connection: %{writing?: false} = connection} = state, wire, _bytes) do
    send(connection.writer, {:reply, wire})
    %{state | connection: %{connection | writing?: true}}
  end

  defp enqueue_reply(%{connection: connection} = state, wire, bytes) do
    queued_bytes = connection.queued_bytes + bytes

    # Disconnect a slow peer rather than dropping a frame or blocking cancellation.
    if queued_bytes > @max_queued_bytes or :queue.len(connection.queue) >= @max_queued_replies do
      reconnect(state)
    else
      connection = %{
        connection
        | queue: :queue.in({wire, bytes}, connection.queue),
          queued_bytes: queued_bytes
      }

      %{state | connection: connection}
    end
  end
end
