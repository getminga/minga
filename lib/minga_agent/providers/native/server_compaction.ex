defmodule MingaAgent.Providers.Native.ServerCompaction do
  @moduledoc """
  Server-side compaction on OpenAI and Codex Responses routes, in omp's default form (can1357/oh-my-pi `packages/agent/src/compaction/compaction-v2-streaming.ts`, which mirrors Codex's `compact_remote_v2.rs`).

  The request is an ordinary streamed Responses turn over the conversation the model reads, with one `compaction_trigger` input item appended. The provider answers with exactly one opaque `compaction` output item. The replacement history is Codex's: the user's own messages, newest first within 64,000 tokens, followed by that item. It is returned as one assistant message whose `responses_replay` metadata ReqLLM's Responses encoder replays verbatim, so later requests on the same provider continue from it.

  Any other route, and any failure here, falls back to the portable summary (`MingaAgent.Compaction`); Session owns that choice.
  """

  alias MingaAgent.Compaction
  alias MingaAgent.Compaction.BranchSummary
  alias MingaAgent.ModelSelection
  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Response

  @trigger_item %{"type" => "compaction_trigger"}
  @retained_budget 64_000
  @routes [
    {:openai, "openai_responses"},
    {:openai_codex, "openai_codex_responses"},
    {:azure, "openai_responses"}
  ]

  @doc "Whether the route compacts on the server: OpenAI, Azure OpenAI and Codex Responses routes."
  @spec supported?(ModelSelection.t()) :: boolean()
  def supported?(%ModelSelection{route: %{request_provider: provider, execution: execution}}),
    do: {provider, Map.get(execution, :wire_protocol)} in @routes

  def supported?(%ModelSelection{}), do: false

  @doc "Appends the `compaction_trigger` input item to the conversation the model reads."
  @spec request_messages([Message.t()], atom()) :: [Message.t()]
  def request_messages(messages, provider) when is_list(messages) and is_atom(provider) do
    trigger = %Message{
      role: :user,
      content: [],
      metadata: %{responses_replay: %{provider: provider, items: [@trigger_item]}}
    }

    List.insert_at(messages, -1, trigger)
  end

  @doc """
  Builds the replacement history from the provider's response.

  `messages` are the ones the request sent, before the trigger. The response must carry exactly one `compaction` item. Returns the replacement message and the estimated tokens of the visible history it replays.
  """
  @spec replacement(Response.t(), [Message.t()], atom()) ::
          {:ok, Message.t(), non_neg_integer()} | {:error, term()}
  def replacement(%Response{message: %Message{content: content}}, messages, provider)
      when is_list(content) do
    case Enum.filter(content, &compaction_part?/1) do
      [%ContentPart{data: item} = part] ->
        {retained, tokens} =
          messages
          |> retained_user_items()
          |> Enum.reverse()
          |> within_budget(@retained_budget, [], 0)

        message = %Message{
          role: :assistant,
          content: [part],
          metadata: %{
            responses_replay: %{provider: provider, items: List.insert_at(retained, -1, item)}
          }
        }

        {:ok, message, tokens}

      parts ->
        {:error, {:server_compaction, {:compaction_items, length(parts)}}}
    end
  end

  def replacement(%Response{}, _messages, _provider),
    do: {:error, {:server_compaction, {:compaction_items, 0}}}

  @spec compaction_part?(ContentPart.t()) :: boolean()
  defp compaction_part?(%ContentPart{type: :provider_block, data: %{"type" => "compaction"}}),
    do: true

  defp compaction_part?(_part), do: false

  # Codex keeps the user's own messages: a previous compaction's retained ones and every user
  # message since, but not Minga's summary messages, which the compaction already covers.
  @spec retained_user_items([Message.t()]) :: [map()]
  defp retained_user_items(messages) do
    Enum.flat_map(messages, fn
      %Message{role: :assistant, metadata: %{responses_replay: %{items: items}}} = message ->
        if ReqLLM.Compaction.compaction_message?(message),
          do: Enum.filter(items, &user_item?/1),
          else: []

      %Message{role: :user} = message ->
        user_item(message)

      _other ->
        []
    end)
  end

  @spec user_item(Message.t()) :: [map()]
  defp user_item(message) do
    texts =
      for %ContentPart{type: :text, text: text} <- List.wrap(message.content),
          is_binary(text) and text != "",
          do: %{"type" => "input_text", "text" => text}

    summary? = Compaction.entry(message) != nil or BranchSummary.entry(message) != nil

    if texts == [] or summary?,
      do: [],
      else: [%{"type" => "message", "role" => "user", "content" => texts}]
  end

  @spec user_item?(term()) :: boolean()
  defp user_item?(%{"role" => "user"} = item), do: Map.get(item, "type", "message") == "message"
  defp user_item?(_item), do: false

  # Newest first; the message at the budget's edge keeps its start and end around a marker.
  @spec within_budget([map()], non_neg_integer(), [map()], non_neg_integer()) ::
          {[map()], non_neg_integer()}
  defp within_budget([], _remaining, kept, total), do: {kept, total}
  defp within_budget(_items, 0, kept, total), do: {kept, total}

  defp within_budget([item | older], remaining, kept, total) do
    tokens = max(item_tokens(item), 1)

    if tokens <= remaining do
      within_budget(older, remaining - tokens, [item | kept], total + tokens)
    else
      case truncate_item(item, remaining) do
        nil -> {kept, total}
        truncated -> {[truncated | kept], total + remaining}
      end
    end
  end

  @spec item_tokens(map()) :: non_neg_integer()
  defp item_tokens(item) do
    item
    |> Map.get("content", [])
    |> Enum.reduce(0, fn
      %{"text" => text}, acc when is_binary(text) -> acc + text_tokens(text)
      _part, acc -> acc
    end)
  end

  @spec text_tokens(String.t()) :: non_neg_integer()
  defp text_tokens(text), do: div(String.length(text) + 3, 4)

  @spec truncate_item(map(), pos_integer()) :: map() | nil
  defp truncate_item(item, remaining) do
    {content, _left} =
      item
      |> Map.get("content", [])
      |> Enum.flat_map_reduce(remaining, fn
        %{"text" => text} = part, left when is_binary(text) and left > 0 ->
          tokens = text_tokens(text)

          if tokens <= left,
            do: {[part], left - tokens},
            else: {[%{part | "text" => truncate_text(text, left)}], 0}

        _part, left ->
          {[], left}
      end)

    if content == [], do: nil, else: Map.put(item, "content", content)
  end

  @spec truncate_text(String.t(), pos_integer()) :: String.t()
  defp truncate_text(text, max_tokens) do
    max_chars = max_tokens * 4
    marker = "…#{max(text_tokens(text) - max_tokens, 1)} tokens truncated…"

    if max_chars <= String.length(marker) + 2 do
      String.slice(text, 0, max_chars)
    else
      side = max(div(max_chars - String.length(marker), 2), 1)
      String.slice(text, 0, side) <> marker <> String.slice(text, -side, side)
    end
  end
end
