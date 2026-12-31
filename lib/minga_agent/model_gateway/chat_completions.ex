defmodule MingaAgent.ModelGateway.ChatCompletions do
  @moduledoc "HTTP transport for a configured gateway's models and Chat Completions endpoints."

  alias MingaAgent.InferenceRoute.{Event, Message, Request, Response, ToolCall, ToolDeclaration}
  alias MingaAgent.ModelGateway.{Catalog, ChatCompletionEvents}

  @catalog_timeout 4_000
  @catalog_limit 2 * 1024 * 1024
  @stream_timeout 60_000
  @stream_deadline 120_000
  @stream_connect_timeout 10_000
  @stream_limit 8 * 1024 * 1024

  # Build the request without Req's application-wide defaults: even a legacy
  # global :follow_redirects option would otherwise outrank :redirect.
  @http_request Req.Request.new() |> Req.Steps.attach()

  @typep wire_message :: map()
  @typep catalog_result :: {:ok, [String.t()]} | {:error, atom()}
  @typep http_acc :: {Req.Request.t(), Req.Response.t()}
  @typep reader_state :: {reference(), :open | :done}
  @typep deadline_timer :: (pid(), :request_deadline, integer() -> term())

  @doc "Fetches supported, unique model IDs under one overall request deadline."
  @spec list_models(String.t(), String.t()) :: catalog_result()
  @spec list_models(String.t(), String.t(), schedule_deadline: deadline_timer()) ::
          catalog_result()
  def list_models(base_url, token, opts \\ []) do
    timer = Keyword.get(opts, :schedule_deadline, &schedule_deadline/3)
    request = fn reply -> send(reply, {reply, request_catalog(base_url <> "/models", token)}) end

    {_worker, _reply, result} = start_request(@catalog_timeout, request, timer, nil)
    result
  end

  @spec request_catalog(String.t(), String.t()) :: catalog_result()
  defp request_catalog(url, token) do
    opts =
      http_options(token, [{"accept", "application/json"}], @catalog_timeout, @catalog_timeout)

    case Req.get(@http_request, [url: url, into: &catalog_chunk/2] ++ opts) do
      {:ok, %Req.Response{status: status}} when status not in 200..299 ->
        {:error, status_error(status)}

      {:ok, %Req.Response{body: {_, chunks}}} ->
        chunks |> Enum.reverse() |> IO.iodata_to_binary() |> catalog(token)

      {:ok, %Req.Response{}} ->
        {:error, :invalid_catalog}

      {:error, _exception} ->
        {:error, :unavailable}
    end
  end

  @spec catalog_chunk({:data, binary()}, http_acc()) :: {:cont | :halt, http_acc()}
  defp catalog_chunk(_chunk, {_request, %Req.Response{status: status}} = acc)
       when status not in 200..299,
       do: {:halt, acc}

  defp catalog_chunk({:data, data}, {request, response}) do
    {remaining, chunks} = if response.body == "", do: {@catalog_limit, []}, else: response.body

    if byte_size(data) > remaining do
      {:halt, {request, %{response | body: :oversized}}}
    else
      {:cont, {request, %{response | body: {remaining - byte_size(data), [data | chunks]}}}}
    end
  end

  @doc "Starts an SSE reply using the route's exact model ID, context, and output cap."
  @spec stream(String.t(), String.t(), Request.t()) :: {:ok, Response.t()} | {:error, atom()}
  @spec stream(String.t(), String.t(), Request.t(), keyword()) ::
          {:ok, Response.t()} | {:error, atom()}
  def stream(base_url, token, %Request{} = request, opts \\ []) do
    receive_timeout = Keyword.get(opts, :receive_timeout, @stream_timeout)
    connect_timeout = Keyword.get(opts, :connect_timeout, @stream_connect_timeout)
    deadline = Keyword.get(opts, :stream_deadline, @stream_deadline)
    timer = Keyword.get(opts, :schedule_deadline, &schedule_deadline/3)

    with {:ok, body} <- encode_request(request) do
      timed_out = :atomics.new(1, [])

      {worker, reply, result} =
        start_request(
          deadline,
          fn reply ->
            request_stream(
              base_url <> "/chat/completions",
              body,
              token,
              reply,
              receive_timeout,
              connect_timeout
            )
          end,
          timer,
          timed_out
        )

      case result do
        :ready ->
          {:ok, response(worker, reply, timed_out)}

        {:error, _reason} = error ->
          Process.exit(worker, :kill)
          error
      end
    end
  end

  @spec http_options(String.t(), [{String.t(), String.t()}], timeout(), timeout()) :: keyword()
  defp http_options(token, headers, receive_timeout, connect_timeout) do
    [
      auth: {:bearer, token},
      headers: headers,
      redirect: false,
      retry: false,
      http_errors: :return,
      decode_body: false,
      compressed: false,
      # Finch reads HTTP/1 sockets in the callback owner, unlike its push-based HTTP/2 pool.
      connect_options: [timeout: connect_timeout, protocols: [:http1]],
      receive_timeout: receive_timeout
    ]
  end

  @spec catalog(binary(), String.t()) :: catalog_result()
  defp catalog(body, token) do
    case JSON.decode(body) do
      {:ok, %{"data" => models}} when is_list(models) ->
        {:ok, Catalog.ids(models, token, &entry_id/1)}

      _invalid ->
        {:error, :invalid_catalog}
    end
  end

  @spec entry_id(term()) :: term()
  defp entry_id(%{"id" => id}), do: id
  defp entry_id(_entry), do: nil

  @spec status_error(non_neg_integer()) :: :unauthorized | :unavailable
  defp status_error(status) when status in [401, 403], do: :unauthorized
  defp status_error(_status), do: :unavailable

  @spec encode_request(Request.t()) :: {:ok, iodata()} | {:error, :invalid_request}
  defp encode_request(request) do
    with {:ok, messages} <- wire_messages(request.messages, []),
         do: {:ok, JSON.encode_to_iodata!(payload(request, messages))}
  rescue
    _exception in [ArgumentError, Protocol.UndefinedError] -> {:error, :invalid_request}
  end

  @spec payload(Request.t(), [wire_message()]) :: map()
  defp payload(request, messages) do
    messages =
      case request.system do
        nil -> messages
        system -> [%{role: "system", content: system} | messages]
      end

    body =
      %{
        model: request.model.id,
        messages: messages,
        max_completion_tokens: request.options.max_output_tokens,
        stream: true
      }
      |> put_reasoning_effort(request.options.reasoning)

    case request.tools do
      [] -> body
      tools -> Map.put(body, :tools, Enum.map(tools, &wire_tool/1))
    end
  end

  @spec put_reasoning_effort(map(), String.t() | nil) :: map()
  defp put_reasoning_effort(body, effort)
       when is_binary(effort) and effort not in ["", "off", "default"],
       do: Map.put(body, :reasoning_effort, effort)

  defp put_reasoning_effort(body, _effort), do: body

  @spec wire_tool(ToolDeclaration.t()) :: map()
  defp wire_tool(%ToolDeclaration{} = tool) do
    %{
      type: "function",
      function: %{name: tool.name, description: tool.description, parameters: tool.input_schema}
    }
  end

  @spec wire_messages([Message.t()], [wire_message()]) ::
          {:ok, [wire_message()]} | {:error, :invalid_request}
  defp wire_messages([], acc), do: {:ok, Enum.reverse(acc)}

  defp wire_messages([%Message{role: :tool, content: results} | rest], acc) do
    with {:ok, acc} <- wire_results(results, acc), do: wire_messages(rest, acc)
  end

  defp wire_messages([%Message{role: :assistant, content: parts} | rest], acc) do
    with {:ok, text, calls} <- assistant_parts(parts, [], []) do
      message = %{role: "assistant", content: text}
      message = if calls == [], do: message, else: Map.put(message, :tool_calls, calls)
      wire_messages(rest, [message | acc])
    end
  end

  defp wire_messages([%Message{role: :user, content: parts} | rest], acc) do
    with {:ok, text} <- wire_text(parts, []) do
      wire_messages(rest, [%{role: "user", content: text} | acc])
    end
  end

  @spec wire_text([Message.part()], [String.t()]) ::
          {:ok, String.t()} | {:error, :invalid_request}
  defp wire_text([], acc), do: {:ok, join_text(acc)}
  defp wire_text([{:text, text} | rest], acc), do: wire_text(rest, [text | acc])
  defp wire_text(_unsupported, _acc), do: {:error, :invalid_request}

  @spec join_text([String.t()]) :: String.t()
  defp join_text([text]), do: text
  defp join_text(parts), do: parts |> Enum.reverse() |> IO.iodata_to_binary()

  @spec wire_results([Message.part()], [wire_message()]) ::
          {:ok, [wire_message()]} | {:error, :invalid_request}
  defp wire_results([], acc), do: {:ok, acc}

  defp wire_results([{:tool_result, id, parts, _is_error} | rest], acc) do
    with {:ok, text} <- wire_text(parts, []) do
      wire_results(rest, [%{role: "tool", tool_call_id: id, content: text} | acc])
    end
  end

  defp wire_results(_unsupported, _acc), do: {:error, :invalid_request}

  @spec assistant_parts([Message.part()], [String.t()], [map()]) ::
          {:ok, String.t() | nil, [map()]} | {:error, :invalid_request}
  defp assistant_parts([], [], [_ | _] = calls), do: {:ok, nil, Enum.reverse(calls)}
  defp assistant_parts([], text, calls), do: {:ok, join_text(text), Enum.reverse(calls)}

  defp assistant_parts([{:text, ""} | rest], acc, calls), do: assistant_parts(rest, acc, calls)

  defp assistant_parts([{:text, text} | rest], acc, calls),
    do: assistant_parts(rest, [text | acc], calls)

  # Chat Completions has no portable assistant reasoning field for replay.
  defp assistant_parts([{:thinking, _text, _signature} | rest], acc, calls),
    do: assistant_parts(rest, acc, calls)

  defp assistant_parts([{:tool_call, %ToolCall{} = call} | rest], text, calls) do
    wire_call = %{
      id: call.id,
      type: "function",
      function: %{name: call.name, arguments: JSON.encode!(call.arguments)}
    }

    assistant_parts(rest, text, [wire_call | calls])
  end

  defp assistant_parts(_unsupported, _text, _calls), do: {:error, :invalid_request}

  # A wall-clock deadline covers connection setup, socket reads, and waits for
  # consumer demand. The watcher can stop the HTTP/1 checkout even during recv.
  @spec start_request(
          pos_integer(),
          (reference() -> term()),
          deadline_timer(),
          :atomics.atomics_ref() | nil
        ) ::
          {pid(), reference(), :ready | catalog_result()}
  defp start_request(timeout, run, timer, timed_out) do
    owner = self()
    deadline = System.monotonic_time(:millisecond) + timeout
    reply = Process.alias([:reply])
    {worker, monitor} = spawn_monitor(fn -> run.(reply) end)
    spawn(fn -> watch_request(owner, worker, deadline, timer, timed_out) end)

    result =
      receive do
        {^reply, result} ->
          Process.demonitor(monitor, [:flush])
          result

        {:DOWN, ^monitor, :process, ^worker, _reason} ->
          Process.unalias(reply)

          reason =
            if timed_out && :atomics.get(timed_out, 1) == 1, do: :timeout, else: :unavailable

          {:error, reason}
      end

    {worker, reply, result}
  end

  @spec watch_request(
          pid(),
          pid(),
          integer(),
          deadline_timer(),
          :atomics.atomics_ref() | nil
        ) :: :ok
  defp watch_request(owner, worker, deadline, timer, timed_out) do
    owner_ref = Process.monitor(owner)
    worker_ref = Process.monitor(worker)
    timer.(self(), :request_deadline, deadline)

    receive do
      {:DOWN, ^owner_ref, :process, ^owner, _reason} ->
        Process.exit(worker, :kill)

      {:DOWN, ^worker_ref, :process, ^worker, _reason} ->
        :ok

      :request_deadline ->
        if timed_out, do: :atomics.put(timed_out, 1, 1)
        Process.exit(worker, :kill)
    end

    :ok
  end

  @spec schedule_deadline(pid(), :request_deadline, integer()) :: reference()
  defp schedule_deadline(watcher, message, deadline) do
    Process.send_after(watcher, message, deadline, abs: true)
  end

  @spec request_stream(
          String.t(),
          iodata(),
          String.t(),
          reference(),
          timeout(),
          timeout()
        ) :: term()
  defp request_stream(url, body, token, reply, receive_timeout, connect_timeout) do
    headers = [{"accept", "text/event-stream"}, {"content-type", "application/json"}]
    opts = http_options(token, headers, receive_timeout, connect_timeout)
    into = fn chunk, acc -> stream_chunk(chunk, acc, reply, token) end

    case Req.post(@http_request, [url: url, body: body, into: into] ++ opts) do
      {:ok, %Req.Response{status: status}} when status not in 200..299 ->
        send(reply, {reply, {:error, status_error(status)}})

      {:ok, %Req.Response{body: {:finished, reader, events}}} ->
        send(reader, {reply, {:finished, events}})

      {:ok, %Req.Response{body: {_remaining, parser}}} ->
        finish_at_eof(reply, parser)

      {:ok, %Req.Response{body: ""}} ->
        send(reply, {reply, :ready})
        finish_at_eof(reply, ChatCompletionEvents.new(token))

      {:error, exception} ->
        reason = stream_transport_error(exception)
        # Before readiness this is a start error; after readiness the reply
        # alias is inactive and only the waiting stream consumer gets the error.
        send(reply, {reply, {:error, reason}})
        send(await_reader(reply), {reply, {:finished, [{:finish, {:error, reason}}]}})
    end
  end

  @spec stream_transport_error(term()) :: :timeout | :unavailable
  defp stream_transport_error(%Req.TransportError{reason: :timeout}), do: :timeout
  defp stream_transport_error(%{reason: :timeout}), do: :timeout
  defp stream_transport_error(_exception), do: :unavailable

  @spec stream_chunk({:data, binary()}, http_acc(), reference(), String.t()) ::
          {:cont | :halt, http_acc()}
  defp stream_chunk(_chunk, {_request, %Req.Response{status: status}} = acc, _reply, _token)
       when status not in 200..299,
       do: {:halt, acc}

  defp stream_chunk({:data, data}, {request, response}, reply, token) do
    {remaining, parser} =
      case response.body do
        "" ->
          # Req calls `into` on the first body chunk, not at the headers.
          send(reply, {reply, :ready})
          {@stream_limit, ChatCompletionEvents.new(token)}

        state ->
          state
      end

    # Keep the token and parser in this worker. A slow consumer holds at most
    # one socket read ahead of its demand; no process receives pushed HTTP data.
    reader = await_reader(reply)

    result =
      if byte_size(data) > remaining do
        {[{:finish, {:error, :invalid_stream}}], :done}
      else
        ChatCompletionEvents.consume(data, parser)
      end

    case result do
      {events, :done} ->
        {:halt, {request, %{response | body: {:finished, reader, events}}}}

      {events, parser} ->
        send(reader, {reply, {:events, events}})
        {:cont, {request, %{response | body: {remaining - byte_size(data), parser}}}}
    end
  end

  @spec await_reader(reference()) :: pid()
  defp await_reader(reply) do
    receive do
      {^reply, :next, reader} -> reader
    end
  end

  @spec finish_at_eof(reference(), ChatCompletionEvents.state()) :: term()
  defp finish_at_eof(reply, parser) do
    reader = await_reader(reply)
    {events, :done} = ChatCompletionEvents.eof(parser)
    send(reader, {reply, {:finished, events}})
  end

  @spec response(pid(), reference(), :atomics.atomics_ref()) :: Response.t()
  defp response(worker, reply, timed_out) do
    cancelled = :atomics.new(1, [])

    cancel = fn ->
      if :atomics.exchange(cancelled, 1, 1) == 0, do: Process.exit(worker, :kill)
      :ok
    end

    events =
      Stream.resource(
        fn -> {Process.monitor(worker), :open} end,
        &next_event(worker, reply, cancelled, timed_out, &1),
        fn {monitor, _state} ->
          cancel.()
          Process.demonitor(monitor, [:flush])
        end
      )

    %Response{events: events, cancel: cancel}
  end

  @spec next_event(
          pid(),
          reference(),
          :atomics.atomics_ref(),
          :atomics.atomics_ref(),
          reader_state()
        ) ::
          {[Event.t()], reader_state()} | {:halt, reader_state()}
  defp next_event(_worker, _reply, _cancelled, _timed_out, {_monitor, :done} = state),
    do: {:halt, state}

  defp next_event(worker, reply, cancelled, timed_out, {monitor, :open}) do
    send(worker, {reply, :next, self()})

    receive do
      {^reply, {:events, events}} ->
        {events, {monitor, :open}}

      {^reply, {:finished, events}} ->
        {events, {monitor, :done}}

      {:DOWN, ^monitor, :process, ^worker, _reason} ->
        reason =
          cond do
            :atomics.get(cancelled, 1) == 1 -> :cancelled
            :atomics.get(timed_out, 1) == 1 -> :timeout
            true -> :unavailable
          end

        {[{:finish, {:error, reason}}], {monitor, :done}}
    end
  end
end
