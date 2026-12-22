defmodule MingaAgent.ModelGateway.ChatCompletionEvents do
  @moduledoc false

  alias MingaAgent.InferenceRoute.{Event, ToolCall, Usage}
  alias ReqLLM.Streaming.SSE

  @typep call_fragments :: %{String.t() => [String.t()]}
  @typep calls :: %{non_neg_integer() => call_fragments()}
  @typep fallback :: %{pos_integer() => pos_integer()}
  @typep matcher :: %{token: String.t(), first: binary(), fallback: fallback()}
  @opaque state :: %{
            parser: SSE.parser_state(),
            calls: calls(),
            finish: Event.finish_reason() | nil,
            refused?: boolean(),
            matcher: matcher(),
            pending: non_neg_integer()
          }

  @spec new(String.t()) :: state()
  def new(<<first::binary-size(1), _rest::binary>> = token) do
    matcher = %{token: token, first: first, fallback: token_fallbacks(token, 1, 0, %{})}
    %{parser: nil, calls: %{}, finish: nil, refused?: false, matcher: matcher, pending: 0}
  end

  @spec consume(binary(), state()) :: {[Event.t()], state() | :done}
  def consume(chunk, state) do
    {frames, parser} = SSE.accumulate_and_parse(chunk, state.parser)
    consume_frames(frames, %{state | parser: parser}, [])
  end

  @spec eof(state()) :: {[Event.t()], :done}
  def eof(state) do
    {frames, _parser} = SSE.flush(state.parser)

    case consume_frames(frames, state, []) do
      {events, :done} -> {events, :done}
      {events, state} -> {events ++ finish(state), :done}
    end
  end

  @spec consume_frames([map()], state(), [Event.t()]) :: {[Event.t()], state() | :done}
  defp consume_frames([], state, acc), do: {Enum.reverse(acc), state}

  defp consume_frames([frame | rest], state, acc) do
    case frame |> SSE.process_sse_event() |> consume_frame(state) do
      {events, :done} -> {Enum.reverse(acc, events), :done}
      {events, state} -> consume_frames(rest, state, Enum.reverse(events, acc))
    end
  end

  @spec consume_frame(map(), state()) :: {[Event.t()], state() | :done}
  defp consume_frame(%{data: "[DONE]"}, state), do: {finish(state), :done}

  defp consume_frame(%{data: %{"error" => error}}, state) when error != nil,
    do: {flush_pending(state, [{:finish, {:error, :unavailable}}]), :done}

  defp consume_frame(%{data: %{"choices" => []} = data}, state),
    do: {usage(data), state}

  defp consume_frame(%{data: %{"choices" => [choice]} = data}, %{finish: nil} = state)
       when is_map(choice) do
    delta = Map.get(choice, "delta") || %{}

    with {:ok, reason} <- finish_reason(Map.get(choice, "finish_reason")),
         {:ok, events, state} <- delta_events(delta, state) do
      {events ++ usage(data), %{state | finish: reason}}
    else
      {:error, :secret_echo} -> {[{:finish, {:error, :secret_echo}}], :done}
      :error -> invalid_stream(state)
    end
  end

  defp consume_frame(_frame, state), do: invalid_stream(state)

  @spec delta_events(term(), state()) ::
          {:ok, [Event.t()], state()} | :error | {:error, :secret_echo}
  defp delta_events(delta, state) when is_map(delta) do
    refusal = Map.get(delta, "refusal")
    matcher = state.matcher

    with {:ok, calls} <- collect_calls(Map.get(delta, "tool_calls") || [], state.calls),
         {:ok, pending, events} <-
           scan_delta(Map.get(delta, "content"), matcher, state.pending, []),
         {:ok, pending, events} <- scan_delta(refusal, matcher, pending, events) do
      refused? = state.refused? or (is_binary(refusal) and refusal != "")
      {:ok, Enum.reverse(events), %{state | calls: calls, refused?: refused?, pending: pending}}
    end
  end

  defp delta_events(_delta, _state), do: :error

  @spec scan_delta(term(), matcher(), non_neg_integer(), [Event.t()]) ::
          {:ok, non_neg_integer(), [Event.t()]} | {:error, :secret_echo}
  defp scan_delta(value, matcher, pending, acc) when is_binary(value) and value != "" do
    case scan_text(value, matcher, pending) do
      {:ok, next_pending} ->
        ready = pending + byte_size(value) - next_pending
        {:ok, next_pending, emit_text(value, ready, matcher.token, pending, acc)}

      {:error, :secret_echo} = error ->
        error
    end
  end

  defp scan_delta(_value, _matcher, pending, acc), do: {:ok, pending, acc}

  @spec emit_text(binary(), non_neg_integer(), binary(), non_neg_integer(), [Event.t()]) ::
          [Event.t()]
  defp emit_text(_value, 0, _token, _pending, acc), do: acc

  defp emit_text(value, ready, _token, 0, acc),
    do: [{:text, binary_part(value, 0, ready)} | acc]

  defp emit_text(_value, ready, token, pending, acc) when ready <= pending,
    do: [{:text, copy_prefix(token, ready)} | acc]

  defp emit_text(value, ready, token, pending, acc) do
    text = binary_part(token, 0, pending) <> binary_part(value, 0, ready - pending)
    [{:text, text} | acc]
  end

  # The KMP match length is also the size of the withheld suffix. A mismatch
  # releases everything except the longest suffix that can still start a match.
  @spec scan_text(binary(), matcher(), non_neg_integer()) ::
          {:ok, non_neg_integer()} | {:error, :secret_echo}
  defp scan_text(_value, %{token: token}, matched) when matched == byte_size(token),
    do: {:error, :secret_echo}

  defp scan_text("", _matcher, matched), do: {:ok, matched}

  defp scan_text(value, %{first: first} = matcher, 0) do
    case :binary.match(value, first) do
      {index, 1} ->
        offset = index + 1
        scan_text(binary_part(value, offset, byte_size(value) - offset), matcher, 1)

      :nomatch ->
        {:ok, 0}
    end
  end

  defp scan_text(<<byte, rest::binary>>, %{token: token, fallback: fallback} = matcher, matched) do
    scan_text(rest, matcher, advance_match(byte, token, fallback, matched))
  end

  @spec token_fallbacks(binary(), pos_integer(), non_neg_integer(), fallback()) :: fallback()
  defp token_fallbacks(token, size, matched, fallback) when size + 1 < byte_size(token) do
    matched = advance_match(:binary.at(token, size), token, fallback, matched)
    fallback = if matched == 0, do: fallback, else: Map.put(fallback, size + 1, matched)
    token_fallbacks(token, size + 1, matched, fallback)
  end

  defp token_fallbacks(_token, _size, _matched, fallback), do: fallback

  @spec advance_match(byte(), binary(), fallback(), non_neg_integer()) :: non_neg_integer()
  defp advance_match(byte, token, fallback, matched) do
    cond do
      :binary.at(token, matched) == byte -> matched + 1
      matched == 0 -> 0
      true -> advance_match(byte, token, fallback, Map.get(fallback, matched, 0))
    end
  end

  @spec collect_calls(term(), calls()) :: {:ok, calls()} | :error
  defp collect_calls([], calls), do: {:ok, calls}

  defp collect_calls([%{"index" => index} = chunk | rest], calls)
       when is_integer(index) and index >= 0 do
    function = Map.get(chunk, "function") || %{}

    if is_map(function) and Map.get(chunk, "type") in [nil, "function"] do
      fragments = Map.get(calls, index, %{})

      fragments =
        fragments
        |> append_fragment("id", Map.get(chunk, "id"))
        |> append_fragment("name", Map.get(function, "name"))
        |> append_fragment("arguments", Map.get(function, "arguments"))

      collect_calls(rest, Map.put(calls, index, fragments))
    else
      :error
    end
  end

  defp collect_calls(_chunks, _calls), do: :error

  @spec append_fragment(call_fragments(), String.t(), term()) :: call_fragments()
  defp append_fragment(fragments, field, fragment) when is_binary(fragment) and fragment != "",
    do: Map.update(fragments, field, [fragment], &[fragment | &1])

  defp append_fragment(fragments, _field, _fragment), do: fragments

  @spec collect_field(call_fragments(), String.t()) :: String.t()
  defp collect_field(fragments, field) do
    fragments
    |> Map.get(field, [])
    |> Enum.reverse()
    |> IO.iodata_to_binary()
  end

  @spec finish_reason(term()) :: {:ok, Event.finish_reason() | nil} | :error
  defp finish_reason(nil), do: {:ok, nil}
  defp finish_reason("stop"), do: {:ok, :stop}
  defp finish_reason("tool_calls"), do: {:ok, :tool_calls}
  defp finish_reason("length"), do: {:ok, :length}
  defp finish_reason("content_filter"), do: {:ok, :refusal}
  defp finish_reason(_reason), do: :error

  @spec finish(state()) :: [Event.t()]
  defp finish(state), do: flush_pending(state, finish_events(state))

  @spec finish_events(state()) :: [Event.t()]
  defp finish_events(%{finish: :tool_calls, calls: calls, matcher: %{token: token}})
       when map_size(calls) > 0 do
    calls
    |> Enum.sort_by(fn {index, _fragments} -> index end)
    |> finish_calls(token, [])
  end

  defp finish_events(%{finish: :stop, refused?: true}), do: [{:finish, :refusal}]

  defp finish_events(%{finish: reason}) when reason in [:stop, :length, :refusal],
    do: [{:finish, reason}]

  defp finish_events(_state), do: [{:finish, {:error, :invalid_stream}}]

  @spec flush_pending(state(), [Event.t()]) :: [Event.t()]
  defp flush_pending(%{pending: 0}, events), do: events

  defp flush_pending(%{matcher: %{token: token}, pending: pending}, events),
    do: [{:text, copy_prefix(token, pending)} | events]

  @spec copy_prefix(binary(), pos_integer()) :: binary()
  defp copy_prefix(token, size), do: :binary.copy(binary_part(token, 0, size))

  @spec finish_calls([{non_neg_integer(), call_fragments()}], binary(), [Event.t()]) ::
          [Event.t()]
  defp finish_calls([], _token, acc), do: Enum.reverse(acc, [{:finish, :tool_calls}])

  defp finish_calls([{_index, fragments} | rest], token, acc) do
    id = collect_field(fragments, "id")
    name = collect_field(fragments, "name")

    with {:ok, arguments} <- JSON.decode(collect_field(fragments, "arguments")),
         :ok <- reject_secret(id, name, arguments, token),
         {:ok, call} <- ToolCall.new(%{id: id, name: name, arguments: arguments}) do
      finish_calls(rest, token, [{:tool_call, call} | acc])
    else
      {:error, :secret_echo} -> [{:finish, {:error, :secret_echo}}]
      {:error, _reason} -> [{:finish, {:error, :invalid_stream}}]
    end
  end

  @spec reject_secret(binary(), binary(), term(), binary()) :: :ok | {:error, :secret_echo}
  defp reject_secret(id, name, arguments, token) do
    if echoes_token?(id, token) or echoes_token?(name, token) or echoes_token?(arguments, token),
      do: {:error, :secret_echo},
      else: :ok
  end

  @spec echoes_token?(term(), binary()) :: boolean()
  defp echoes_token?(value, token) when is_binary(value),
    do: :binary.match(value, token) != :nomatch

  defp echoes_token?(value, token) when is_map(value) do
    Enum.any?(value, fn {key, item} -> echoes_token?(key, token) or echoes_token?(item, token) end)
  end

  defp echoes_token?(value, token) when is_list(value),
    do: Enum.any?(value, &echoes_token?(&1, token))

  defp echoes_token?(value, token), do: echoes_token?(JSON.encode!(value), token)

  @spec usage(map()) :: [Event.t()]
  defp usage(%{"usage" => %{"prompt_tokens" => prompt, "completion_tokens" => output} = counts})
       when is_integer(prompt) and prompt >= 0 and is_integer(output) and output >= 0 do
    cached =
      case Map.get(counts, "prompt_tokens_details") do
        %{"cached_tokens" => cached}
        when is_integer(cached) and cached >= 0 and cached <= prompt ->
          cached

        _missing ->
          0
      end

    [
      {:usage,
       %Usage{input_tokens: prompt - cached, output_tokens: output, cache_read_tokens: cached}}
    ]
  end

  defp usage(_data), do: []

  @spec invalid_stream(state()) :: {[Event.t()], :done}
  defp invalid_stream(state),
    do: {flush_pending(state, [{:finish, {:error, :invalid_stream}}]), :done}
end
