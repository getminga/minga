defmodule MingaAgent.Session.PortableHistory do
  @moduledoc """
  Pure conversion of stored model history for the model that will receive it.

  `for_model/2` is the per-request conversion pi's `transformMessages` performs. The stored history is never rewritten: every request converts it for its own model. Each assistant response records the model that produced it (`stamp/2`), and a response from another model loses its thinking, signatures and provider-owned blocks, because those are valid only for the model that wrote them. Its tool call ids are normalized to the characters every provider accepts, with the matching results renamed. A tool call left without a result gets a synthetic error result, and a model without image input sees a placeholder instead of each image. pi does not tell the model that the model changed, so neither does this conversion.

  Errored and aborted responses never reach the stored history: Native appends an assistant message only for a completed response, so there is nothing of theirs to skip here.

  `convert/2` is the older whole-history conversion, still used for history whose prefix evidence predates replay identity.
  """

  alias MingaAgent.Compaction
  alias MingaAgent.ModelGateway
  alias MingaAgent.ModelSelection
  alias MingaAgent.Session.Prefix
  alias ReqLLM.Context
  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.ToolCall

  @origin_key "minga_origin"
  @gateway_connection_key "minga_gateway_connection"
  @compacted_gateway_origins_key "minga_compacted_gateway_origins"
  @missing_result "No result provided"
  @user_image_placeholder "(image omitted: model does not support images)"
  @tool_image_placeholder "(tool image omitted: model does not support images)"
  @max_tool_call_id 64

  @typedoc "The model that produced an assistant response: request provider, wire protocol and route."
  @type origin :: %{String.t() => String.t()}

  @typedoc "Host-only evidence of the gateway route and exact installation that made a summary."
  @type gateway_producer :: {route_id :: String.t(), connection_id :: String.t()}

  @typep gateway_connection :: String.t() | nil
  @typep gateway_origins :: %{String.t() => [gateway_connection()]}

  @doc "The origin recorded on responses from `selection`, compared by `for_model/2`."
  @spec origin(ModelSelection.t()) :: origin()
  def origin(%ModelSelection{route: route}) do
    %{
      "provider" => Atom.to_string(route.request_provider),
      "api" => route.execution.wire_protocol,
      "model" => route.id
    }
  end

  @doc "Records the producing model and, for a named gateway, its exact credential installation."
  @spec stamp(Message.t(), ModelSelection.t(), Prefix.t() | :unknown) :: Message.t()
  def stamp(message, selection, prefix \\ :unknown)

  def stamp(%Message{role: :assistant, metadata: metadata} = message, selection, prefix) do
    metadata = Map.put(metadata || %{}, @origin_key, origin(selection))

    metadata =
      case Prefix.gateway_connection_id(prefix) do
        nil -> Map.delete(metadata, @gateway_connection_key)
        id -> Map.put(metadata, @gateway_connection_key, id)
      end

    %{message | metadata: metadata}
  end

  def stamp(%Message{} = message, _selection, _prefix), do: message

  @doc "The origin recorded on an assistant response, or `nil` for one saved before responses were stamped."
  @spec origin_of(Message.t()) :: origin() | nil
  def origin_of(%Message{metadata: %{@origin_key => origin}}), do: origin
  def origin_of(%Message{}), do: nil

  @doc "Validates retained gateway provenance against the selected request prefix."
  @spec validate_gateway_replay([Message.t()], ModelSelection.t() | nil, Prefix.t() | :unknown) ::
          :ok | {:error, String.t()}
  def validate_gateway_replay(messages, selection, prefix),
    do: validate_gateway_replay(messages, selection, prefix, Prefix.gateway_connection_id(prefix))

  @doc "Validates gateway handoff using the source installation, if the active history proves it."
  @spec validate_gateway_replay(
          [Message.t()],
          ModelSelection.t() | nil,
          Prefix.t() | :unknown,
          gateway_connection()
        ) :: :ok | {:error, String.t()}
  def validate_gateway_replay(
        messages,
        %ModelSelection{route: %{origin: {:contributed, route_id, _model}}},
        prefix,
        captured_connection
      ) do
    case ModelGateway.name_from_route_id(route_id) do
      {:ok, name} ->
        connection_id = Prefix.gateway_connection_id(prefix)

        if is_nil(connection_id) or
             (captured_connection != nil and captured_connection != connection_id) or
             conflicting_gateway_origin?(messages, route_id, connection_id, captured_connection) do
          {:error,
           "The saved conversation cannot use this installation of gateway #{name}. Use /new to start a fresh conversation; the saved conversation is preserved."}
        else
          :ok
        end

      :error ->
        :ok
    end
  end

  def validate_gateway_replay(_messages, _selection, _prefix, _captured_connection), do: :ok

  @spec conflicting_gateway_origin?([Message.t()], String.t(), String.t(), gateway_connection()) ::
          boolean()
  defp conflicting_gateway_origin?(messages, route_id, connection_id, captured_connection) do
    Enum.any?(messages, fn
      %Message{role: :user, metadata: %{@compacted_gateway_origins_key => origins}} ->
        origins
        |> Map.get(route_id, [])
        |> Enum.any?(&(&1 != connection_id))

      # An unstamped response may still share the active captured epoch. A summary is
      # portable across epochs and branches, so unknown provenance on it cannot be inferred.
      message ->
        case gateway_response_origin(message) do
          {^route_id, recorded} -> (recorded || captured_connection) != connection_id
          _other -> false
        end
    end)
  end

  @doc "Carries gateway source and producer evidence forward when a portable summary replaces context."
  @spec retain_compacted_gateway_origins([Message.t()], [Message.t()], gateway_producer() | nil) ::
          [Message.t()]
  def retain_compacted_gateway_origins(previous, messages, producer \\ nil) do
    {system, rest} = Enum.split_while(messages, &(&1.role == :system))

    # A newly installed summary's suffix is exactly what this compaction kept. A provider
    # compaction appends to the existing history, including any earlier portable summary.
    with [%Message{role: :user} = summary | kept] <- rest,
         count = length(kept),
         %{"kept_messages" => ^count} <- Compaction.entry(summary) do
      summarized = previous |> view(nil) |> Enum.drop(-count)

      case stamp_summary_gateway_origins(summary, summarized, producer) do
        ^summary -> messages
        stamped -> Enum.concat(system, [stamped | kept])
      end
    else
      _unchanged -> messages
    end
  end

  @doc "Copies only the gateway facts of the messages represented by a portable summary."
  @spec stamp_summary_gateway_origins(Message.t(), [Message.t()]) :: Message.t()
  def stamp_summary_gateway_origins(%Message{role: :user} = summary, summarized),
    do: stamp_summary_gateway_origins(summary, summarized, nil)

  @doc "Records the gateway facts of the source messages and optional model producer."
  @spec stamp_summary_gateway_origins(Message.t(), [Message.t()], gateway_producer() | nil) ::
          Message.t()
  def stamp_summary_gateway_origins(%Message{role: :user} = summary, summarized, producer) do
    origins =
      case producer do
        {route_id, connection} -> %{route_id => [connection]}
        nil -> %{}
      end

    origins = Enum.reduce(summarized, origins, &collect_gateway_origins/2)

    if map_size(origins) == 0 do
      summary
    else
      %{summary | metadata: Map.put(summary.metadata, @compacted_gateway_origins_key, origins)}
    end
  end

  @doc "Records the original gateway on the input retained when a request is interrupted before a reply."
  @spec stamp_gateway_input(
          [Message.t()],
          ModelSelection.t() | ModelSelection.Stored.t() | nil,
          Prefix.t() | :unknown
        ) ::
          [Message.t()]
  def stamp_gateway_input(
        messages,
        %{route: %{origin: {:contributed, route_id, _model}}} = selection,
        %Prefix{identity: %{selection_id: selected}} = prefix
      ) do
    with {:ok, _name} <- ModelGateway.name_from_route_id(route_id),
         ^selected <- ModelSelection.id(selection),
         connection when is_binary(connection) <- Prefix.gateway_connection_id(prefix) do
      List.update_at(messages, -1, fn
        %Message{role: :user} = input -> stamp_gateway_origin(input, route_id, connection)
        message -> message
      end)
    else
      _other -> messages
    end
  end

  def stamp_gateway_input(messages, _selection, _prefix), do: messages

  @spec stamp_gateway_origin(Message.t(), String.t(), String.t()) :: Message.t()
  defp stamp_gateway_origin(%Message{metadata: metadata} = message, route_id, connection) do
    metadata = metadata || %{}
    origins = Map.get(metadata, @compacted_gateway_origins_key, %{})
    origins = remember_gateway_connection(origins, route_id, connection)
    %{message | metadata: Map.put(metadata, @compacted_gateway_origins_key, origins)}
  end

  @doc "Removes installation evidence from a transient provider request, not from stored history."
  @spec without_gateway_provenance(Message.t()) :: Message.t()
  def without_gateway_provenance(%Message{metadata: metadata} = message)
      when is_map_key(metadata, @gateway_connection_key) or
             is_map_key(metadata, @compacted_gateway_origins_key) do
    metadata = Map.drop(metadata, [@gateway_connection_key, @compacted_gateway_origins_key])
    %{message | metadata: metadata}
  end

  def without_gateway_provenance(%Message{} = message), do: message

  @spec collect_gateway_origins(Message.t(), gateway_origins()) :: gateway_origins()
  defp collect_gateway_origins(
         %Message{role: :user, metadata: %{@compacted_gateway_origins_key => origins}},
         accumulated
       ) do
    Enum.reduce(origins, accumulated, fn {route_id, connections}, accumulated ->
      Enum.reduce(connections, accumulated, &remember_gateway_connection(&2, route_id, &1))
    end)
  end

  defp collect_gateway_origins(message, accumulated) do
    case gateway_response_origin(message) do
      {route_id, connection} -> remember_gateway_connection(accumulated, route_id, connection)
      nil -> accumulated
    end
  end

  @spec remember_gateway_connection(gateway_origins(), String.t(), gateway_connection()) ::
          gateway_origins()
  defp remember_gateway_connection(origins, route_id, connection) do
    Map.update(origins, route_id, [connection], fn previous ->
      if connection in previous, do: previous, else: [connection | previous]
    end)
  end

  @spec gateway_response_origin(Message.t()) :: {String.t(), gateway_connection()} | nil
  defp gateway_response_origin(%Message{
         role: :assistant,
         metadata: %{@origin_key => %{"provider" => "contributed", "model" => model}} = metadata
       })
       when is_binary(model) do
    with [route_id, _model_id] <- :binary.split(model, "/"),
         {:ok, _name} <- ModelGateway.name_from_route_id(route_id) do
      {route_id, Map.get(metadata, @gateway_connection_key)}
    else
      _other -> nil
    end
  end

  defp gateway_response_origin(%Message{}), do: nil

  @doc """
  Converts stored history for one request to `target`, as pi's `transformMessages` does.

  The history is first cut to what `target` reads (`view/2`). A response stamped with `target`'s origin is sent as stored, and so is a provider compaction `target` can read. Any other response, including one saved before responses were stamped, is converted.
  """
  @spec for_model([Message.t()], ModelSelection.t()) :: [Message.t()]
  def for_model(messages, %ModelSelection{} = target) when is_list(messages) do
    origin = origin(target)
    images? = ModelSelection.images?(target)

    {converted, _renamed} =
      messages
      |> view(target)
      |> Enum.map_reduce(%{}, fn message, renamed ->
        convert_for(message, origin, images?, renamed)
      end)

    converted
    |> Enum.reject(&is_nil/1)
    |> close_tool_calls()
  end

  @doc """
  The stored history `reader` reads, following omp's native replay rule.

  A provider compaction (`native_compaction?/1`) is kept in the stored history after the raw messages it replaced, so a model that cannot read it still has them. The reader stands on the newest compaction it can read: a portable summary, which every model reads, or a provider compaction from the same provider and wire protocol. The leading system messages come first, then that compaction and everything after it, without any provider compaction the reader cannot read. With no readable compaction the reader gets the whole history without unreadable ones.

  `nil` reads no provider compaction: that is the portable history a local summary is built from.
  """
  @spec view([Message.t()], ModelSelection.t() | nil) :: [Message.t()]
  def view(messages, reader) when is_list(messages) do
    if Enum.any?(messages, &native_compaction?/1) do
      reader_origin = if reader, do: origin(reader)
      {system, rest} = Enum.split_while(messages, &(&1.role == :system))

      {head, tail} =
        case newest_readable(rest, reader_origin) do
          nil -> {[], rest}
          index -> rest |> Enum.drop(index) |> Enum.split(1)
        end

      system ++ head ++ Enum.reject(tail, &native_compaction?/1)
    else
      messages
    end
  end

  @spec newest_readable([Message.t()], origin() | nil) :: non_neg_integer() | nil
  defp newest_readable(messages, reader_origin) do
    messages
    |> Enum.with_index()
    |> Enum.reverse()
    |> Enum.find_value(fn {message, index} ->
      if readable_compaction?(message, reader_origin), do: index
    end)
  end

  @doc "Whether a message is a provider compaction: an assistant response that carries a provider `compaction` item."
  @spec native_compaction?(Message.t()) :: boolean()
  def native_compaction?(%Message{role: :assistant, content: content}) when is_list(content),
    do: Enum.any?(content, &compaction_part?/1)

  def native_compaction?(%Message{}), do: false

  # A portable summary is readable by every model; a provider compaction only by a model on the
  # same provider and wire protocol, since the encrypted item is replayed to that API alone.
  @spec readable_compaction?(Message.t(), origin() | nil) :: boolean()
  defp readable_compaction?(%Message{role: :user} = message, _origin),
    do: Compaction.entry(message) != nil

  defp readable_compaction?(%Message{} = message, %{} = reader) do
    native_compaction?(message) and
      Map.take(origin_of(message) || %{}, ["provider", "api"]) ==
        Map.take(reader, ["provider", "api"])
  end

  defp readable_compaction?(%Message{}, nil), do: false

  @doc """
  Whether a converted history can continue with thinking turned on.

  Anthropic requires the assistant message of an unfinished tool loop (one the request continues from its tool results) to start with its thinking block. `for_model/2` drops another model's thinking, so a task that switched models between tool rounds cannot meet that rule; its next request runs without thinking, as the API advises.
  """
  @spec thinking_continuable?([Message.t()]) :: boolean()
  def thinking_continuable?(messages) when is_list(messages) do
    case Enum.reverse(messages) do
      [%Message{role: :tool} | _] = reversed ->
        match?(
          [%Message{role: :assistant, content: [%ContentPart{type: :thinking} | _]} | _],
          Enum.drop_while(reversed, &match?(%Message{role: :tool}, &1))
        )

      _not_in_a_tool_loop ->
        true
    end
  end

  @doc "Whether history holds a provider-owned file reference without its bytes, readable only under the account that uploaded it."
  @spec provider_file_reference?([Message.t()]) :: boolean()
  def provider_file_reference?(messages) do
    Enum.any?(messages, fn
      %Message{content: content} when is_list(content) ->
        Enum.any?(
          content,
          &match?(%ContentPart{type: :file, data: data} when not is_binary(data), &1)
        )

      _message ->
        false
    end)
  end

  @spec compaction_part?(ContentPart.t()) :: boolean()
  defp compaction_part?(%ContentPart{type: :provider_block, data: %{"type" => "compaction"}}),
    do: true

  defp compaction_part?(%ContentPart{type: :provider_block, data: %{type: "compaction"}}),
    do: true

  defp compaction_part?(_part), do: false

  @typep renamed :: %{String.t() => String.t()}

  @spec convert_for(Message.t(), origin(), boolean(), renamed()) ::
          {Message.t() | nil, renamed()}
  defp convert_for(%Message{role: :user} = message, _origin, false, renamed),
    do: {replace_images(message, @user_image_placeholder), renamed}

  defp convert_for(%Message{role: :tool} = message, _origin, images?, renamed) do
    message =
      case Map.fetch(renamed, message.tool_call_id) do
        {:ok, id} -> %{message | tool_call_id: id}
        :error -> message
      end

    message = if images?, do: message, else: replace_images(message, @tool_image_placeholder)
    {message, renamed}
  end

  # `view/2` already removed every provider compaction this model cannot read.
  defp convert_for(%Message{role: :assistant} = message, origin, _images?, renamed) do
    if origin_of(message) == origin or native_compaction?(message),
      do: {message, renamed},
      else: foreign_response(message, renamed)
  end

  defp convert_for(message, _origin, _images?, renamed), do: {message, renamed}

  # Thinking, its signatures and provider-owned blocks are valid only for the model that wrote
  # them, and readable thinking sent as text would read as part of the visible reply.
  @spec foreign_response(Message.t(), renamed()) :: {Message.t() | nil, renamed()}
  defp foreign_response(%Message{} = message, renamed) do
    content =
      for %ContentPart{type: type} = part <- message.content,
          type not in [:thinking, :provider_block],
          do: %{part | metadata: %{}}

    {calls, renamed} = foreign_calls(message.tool_calls, renamed)

    converted = %{
      message
      | content: content,
        tool_calls: calls,
        reasoning_details: nil,
        metadata: %{}
    }

    {omit_empty_assistant(converted), renamed}
  end

  @spec server_side_call?(ToolCall.t()) :: boolean()
  defp server_side_call?(call), do: ToolCall.builtin?(call) or ToolCall.provider_native?(call)

  @spec foreign_calls([ToolCall.t()] | nil, renamed()) :: {[ToolCall.t()] | nil, renamed()}
  defp foreign_calls(nil, renamed), do: {nil, renamed}

  defp foreign_calls(calls, renamed) do
    calls
    |> Enum.reject(&server_side_call?/1)
    |> Enum.map_reduce(renamed, fn call, renamed ->
      id = normalize_tool_call_id(call.id)
      renamed = if id == call.id, do: renamed, else: Map.put(renamed, call.id, id)
      {ToolCall.new(id, ToolCall.name(call), ToolCall.args_json(call)), renamed}
    end)
  end

  # pi's Anthropic and Google rule, which the other wire protocols also accept.
  @spec normalize_tool_call_id(String.t()) :: String.t()
  defp normalize_tool_call_id(id) when is_binary(id) do
    id
    |> String.replace(~r/[^a-zA-Z0-9_-]/, "_")
    |> String.slice(0, @max_tool_call_id)
  end

  @spec replace_images(Message.t(), String.t()) :: Message.t()
  defp replace_images(%Message{content: content} = message, placeholder) when is_list(content) do
    if Enum.any?(content, &image_part?/1) do
      {parts, _previous_placeholder?} =
        Enum.flat_map_reduce(content, false, &replace_image(&1, &2, placeholder))

      %{message | content: parts}
    else
      message
    end
  end

  defp replace_images(message, _placeholder), do: message

  # Consecutive images collapse into one placeholder.
  @spec replace_image(ContentPart.t(), boolean(), String.t()) :: {[ContentPart.t()], boolean()}
  defp replace_image(part, previous_placeholder?, placeholder) do
    cond do
      not image_part?(part) -> {[part], false}
      previous_placeholder? -> {[], true}
      true -> {[ContentPart.text(placeholder)], true}
    end
  end

  @spec image_part?(ContentPart.t()) :: boolean()
  defp image_part?(%ContentPart{type: type}) when type in [:image, :image_url], do: true
  defp image_part?(_part), do: false

  # A tool call needs a result before the conversation goes on. pi answers a call left without
  # one with a synthetic error result, placed before the next user or assistant message; a
  # system message between a call and its results waits until the results are in.
  @typep open_call :: {String.t(), String.t()}

  @spec close_tool_calls([Message.t()]) :: [Message.t()]
  defp close_tool_calls(messages) do
    {reversed, pending, held} =
      Enum.reduce(messages, {[], [], []}, fn message, {acc, pending, held} ->
        case message do
          %Message{role: :tool, tool_call_id: id} ->
            {[message | acc], List.keydelete(pending, id, 0), held}

          %Message{role: :system} when pending != [] ->
            {acc, pending, [message | held]}

          %Message{role: role} when role in [:user, :assistant] ->
            {[message | close_pending(acc, pending, held)], open_calls(message), []}

          _other ->
            {[message | acc], pending, held}
        end
      end)

    reversed |> close_pending(pending, held) |> Enum.reverse()
  end

  # A server-side call is answered inside the response, so it never waits for a tool result.
  @spec open_calls(Message.t()) :: [open_call()]
  defp open_calls(%Message{role: :assistant, tool_calls: [_ | _] = calls}) do
    for call <- calls, not server_side_call?(call), do: {call.id, ToolCall.name(call)}
  end

  defp open_calls(_message), do: []

  # `acc` and `held` are newest first; the synthetic results go out before the held messages.
  @spec close_pending([Message.t()], [open_call()], [Message.t()]) :: [Message.t()]
  defp close_pending(acc, pending, held) do
    results =
      Enum.map(pending, fn {id, name} ->
        %{Context.tool_result(id, name, @missing_result) | metadata: %{is_error: true}}
      end)

    Enum.reverse(results ++ Enum.reverse(held), acc)
  end

  @type error ::
          :unportable_attachment
          | :unportable_compaction
          | :unportable_content
          | :incomplete_tool_exchange
  @type counts :: %{non_neg_integer() => non_neg_integer()}
  @type file_policy :: :retain | :reject

  @doc "Explains why completed history cannot move to another model."
  @spec message(error()) :: String.t()
  def message(:unportable_attachment),
    do:
      "This conversation contains a provider-owned file that the selected model cannot access. Keep the current model or start a new conversation."

  def message(:unportable_compaction),
    do:
      "This conversation contains provider-only compacted context. Keep the current model or start a new conversation."

  def message(:unportable_content),
    do:
      "This conversation contains content the selected model cannot represent. Keep the current model or start a new conversation."

  def message(:incomplete_tool_exchange),
    do:
      "This conversation has an incomplete tool exchange. Reconcile the outstanding tool results before changing models."

  @doc """
  Converts the history `reader` reads (`view/2`) for a route without an exact replay contract.

  A provider compaction `reader` can read is passed through as stored, with the items it replays; every other message is converted as `convert/2` converts it. A provider compaction `reader` cannot read is not in its view, so it never refuses the history: the reader gets the newest portable summary and the raw history after it instead.
  """
  @spec convert_for_reader([Message.t()], ModelSelection.t(), file_policy()) ::
          {:ok, [Message.t()]} | {:error, error()}
  def convert_for_reader(messages, %ModelSelection{} = reader, file_policy) do
    viewed = view(messages, reader)

    case Enum.split_while(viewed, &(not native_compaction?(&1))) do
      {portable, []} ->
        with {:ok, converted, _counts} <- convert(portable, file_policy), do: {:ok, converted}

      {before, [compaction | rest]} ->
        with {:ok, before, _counts} <- convert(before, file_policy),
             {:ok, rest, _counts} <- convert(rest, file_policy),
             do: {:ok, before ++ [compaction | rest]}
    end
  end

  @doc "Converts history and maps each old message boundary to its converted message count."
  @spec convert([Message.t()], file_policy()) ::
          {:ok, [Message.t()], counts()} | {:error, error()}
  def convert(messages, file_policy \\ :reject) do
    initial = {:ok, [], %{0 => 0}, 0, MapSet.new()}

    messages
    |> Enum.with_index(1)
    |> Enum.reduce_while(initial, fn {message, index}, {:ok, acc, counts, count, pending} ->
      with {:ok, converted} <- convert_message(message, file_policy),
           {:ok, pending} <- track_exchange(converted, pending) do
        {acc, count} = append_message(converted, acc, count)
        {:cont, {:ok, acc, Map.put(counts, index, count), count, pending}}
      else
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> finish()
  end

  @spec finish(term()) :: {:ok, [Message.t()], counts()} | {:error, error()}
  defp finish({:ok, messages, counts, _count, pending}) do
    if MapSet.size(pending) == 0,
      do: {:ok, Enum.reverse(messages), counts},
      else: {:error, :incomplete_tool_exchange}
  end

  defp finish({:error, _reason} = error), do: error

  @spec append_message(Message.t() | nil, [Message.t()], non_neg_integer()) ::
          {[Message.t()], non_neg_integer()}
  defp append_message(nil, acc, count), do: {acc, count}
  defp append_message(message, acc, count), do: {[message | acc], count + 1}

  @spec convert_message(Message.t(), file_policy()) ::
          {:ok, Message.t() | nil} | {:error, error()}
  defp convert_message(%Message{} = message, file_policy) do
    with {:ok, content} <- convert_content(message.content, file_policy),
         {:ok, calls} <- convert_calls(message.tool_calls) do
      metadata = portable_metadata(message)

      converted = %{
        message
        | content: content,
          tool_calls: calls,
          reasoning_details: nil,
          metadata: metadata
      }

      {:ok, omit_empty_assistant(converted)}
    end
  end

  @spec portable_metadata(Message.t()) :: map()
  defp portable_metadata(%Message{role: :tool, metadata: metadata}) do
    Map.take(metadata, [
      :is_error,
      :tool_outcome,
      :tool_outcome_reason,
      :output,
      :minga_effect_status,
      :image_tool_result_delivery,
      :tool_output,
      :req_llm_tool_result_content_source
    ])
  end

  defp portable_metadata(_message), do: %{}

  @spec omit_empty_assistant(Message.t()) :: Message.t() | nil
  defp omit_empty_assistant(%Message{role: :assistant, content: [], tool_calls: calls})
       when calls in [nil, []], do: nil

  defp omit_empty_assistant(message), do: message

  @spec convert_content([ContentPart.t()], file_policy()) ::
          {:ok, [ContentPart.t()]} | {:error, error()}
  defp convert_content(parts, file_policy) do
    Enum.reduce_while(parts, {:ok, []}, fn part, {:ok, acc} ->
      case convert_part(part, file_policy) do
        {:ok, nil} -> {:cont, {:ok, acc}}
        {:ok, part} -> {:cont, {:ok, [part | acc]}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
    |> case do
      {:ok, parts} -> {:ok, Enum.reverse(parts)}
      error -> error
    end
  end

  @spec convert_part(ContentPart.t(), file_policy()) ::
          {:ok, ContentPart.t() | nil} | {:error, error()}
  defp convert_part(%ContentPart{type: :thinking}, _file_policy), do: {:ok, nil}

  defp convert_part(
         %ContentPart{type: :provider_block, data: %{"type" => "compaction"}},
         _file_policy
       ),
       do: {:error, :unportable_compaction}

  defp convert_part(
         %ContentPart{type: :provider_block, data: %{type: "compaction"}},
         _file_policy
       ),
       do: {:error, :unportable_compaction}

  defp convert_part(%ContentPart{type: :provider_block}, _file_policy), do: {:ok, nil}

  defp convert_part(%ContentPart{type: :file, data: data} = part, _file_policy)
       when is_binary(data), do: {:ok, %{part | file_id: nil, metadata: %{}}}

  defp convert_part(%ContentPart{type: :file} = part, :retain),
    do: {:ok, %{part | metadata: Map.take(part.metadata, [:req_llm, "req_llm"])}}

  defp convert_part(%ContentPart{type: :file}, :reject), do: {:error, :unportable_attachment}

  defp convert_part(%ContentPart{type: type} = part, _file_policy)
       when type in [:text, :image, :image_url, :video_url], do: {:ok, %{part | metadata: %{}}}

  defp convert_part(_part, _file_policy), do: {:error, :unportable_content}

  @spec convert_calls([ToolCall.t()] | nil) :: {:ok, [ToolCall.t()] | nil} | {:error, error()}
  defp convert_calls(nil), do: {:ok, nil}

  defp convert_calls(calls) do
    Enum.reduce_while(calls, {:ok, []}, fn
      %ToolCall{id: id, function: %{name: name, arguments: arguments}} = call, {:ok, acc}
      when is_binary(id) and id != "" and is_binary(name) and is_binary(arguments) ->
        if ToolCall.builtin?(call) or ToolCall.provider_native?(call) do
          {:cont, {:ok, acc}}
        else
          clean = ToolCall.new(call.id, ToolCall.name(call), ToolCall.args_json(call))
          {:cont, {:ok, [clean | acc]}}
        end

      _call, _acc ->
        {:halt, {:error, :unportable_content}}
    end)
    |> case do
      {:ok, calls} -> {:ok, Enum.reverse(calls)}
      error -> error
    end
  end

  @spec track_exchange(Message.t() | nil, MapSet.t(String.t())) ::
          {:ok, MapSet.t(String.t())} | {:error, error()}
  defp track_exchange(nil, pending), do: {:ok, pending}

  defp track_exchange(%Message{role: :tool, tool_call_id: id}, pending) do
    if MapSet.member?(pending, id),
      do: {:ok, MapSet.delete(pending, id)},
      else: {:error, :incomplete_tool_exchange}
  end

  defp track_exchange(%Message{tool_calls: calls}, pending) do
    if MapSet.size(pending) == 0 do
      ids = Enum.map(calls || [], & &1.id)
      unique = MapSet.new(ids)

      if MapSet.size(unique) == length(ids),
        do: {:ok, unique},
        else: {:error, :incomplete_tool_exchange}
    else
      {:error, :incomplete_tool_exchange}
    end
  end
end
