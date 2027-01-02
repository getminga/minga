defmodule MingaEditor.Agent.ChatSearch do
  @moduledoc """
  Search through agent chat messages.

  Finds matches across visible message types (user prompts, assistant replies,
  thinking blocks, tool summaries/output, and non-synthetic system notices) and
  returns match positions as `{message_id, col_start, col_end}` tuples in
  display order. Also resolves matches to `TranscriptNav.target/0` values so
  matches inside fenced code blocks or activity rails focus and scroll to the
  exact item.
  """

  alias MingaAgent.Markdown
  alias MingaAgent.Message
  alias MingaAgent.ToolCall
  alias MingaEditor.Agent.TranscriptNav
  alias MingaEditor.Agent.UIState.TranscriptProjection.Index
  alias MingaEditor.RenderModel.UI.AgentChatBuilder

  # Synthetic separator and empty-state IDs from TranscriptProjection / Index.
  @synthetic_ids [4_000_000_001, 4_000_000_002, 4_000_000_010]

  @typedoc "A search match: stable message ID, byte start, byte end."
  @type match :: {pos_integer(), non_neg_integer(), non_neg_integer()}

  @doc """
  Finds all occurrences of `query` in the given messages.

  Returns `{message_id, col_start, col_end}` tuples in display order,
  then by position within each message. The search is
  case-insensitive by default; append `\\C` to the query for case-sensitive.
  """
  @spec find_matches([Index.display_item() | TranscriptNav.raw_entry()], String.t()) :: [match()]
  def find_matches(_messages, ""), do: []

  def find_matches(messages, query) do
    {pattern, case_sensitive} = parse_query(query)

    if pattern == "" do
      []
    else
      search_pattern = normalize_case(pattern, case_sensitive)
      pattern_len = byte_size(search_pattern)

      Enum.flat_map(messages, &match_entry(&1, search_pattern, pattern_len, case_sensitive))
    end
  end

  @spec match_entry(
          Index.display_item() | TranscriptNav.raw_entry(),
          String.t(),
          pos_integer(),
          boolean()
        ) :: [match()]
  defp match_entry(entry, search_pattern, pattern_len, case_sensitive) do
    case unwrap_entry(entry) do
      {id, _msg} when id in @synthetic_ids ->
        []

      {_id, {:usage, _usage}} ->
        []

      {id, msg} ->
        search_text = msg |> searchable_text() |> normalize_case(case_sensitive)

        if search_text == "",
          do: [],
          else: find_all(search_text, search_pattern, pattern_len, id, 0, [])
    end
  end

  @doc """
  Resolves a search match `{entry_id, col_start, col_end}` into a `TranscriptNav.target()`
  `{target_entry_id, block_index}` against `entries` and `nav_items`.

  Matches inside a fenced code block of an assistant reply resolve to
  `{entry_id, block_index}`, matches inside an activity rail collapse to
  `{rail_anchor_id, -1}`, and standalone system notices fall back to `{entry_id, -1}`.
  """
  @spec resolve_target(
          [Index.display_item() | TranscriptNav.raw_entry()],
          [TranscriptNav.item()],
          match(),
          String.t()
        ) :: TranscriptNav.target() | nil
  def resolve_target(entries, nav_items, {entry_id, col_start, _col_end}, query \\ "")
      when is_list(entries) and is_list(nav_items) and is_integer(entry_id) and entry_id > 0 and
             is_binary(query) do
    {_pattern, case_sensitive?} = parse_query(query)

    case find_entry(entries, entry_id) do
      nil ->
        nil

      {:assistant, text} when is_binary(text) ->
        matched_text = normalize_case(text, case_sensitive?)
        line_idx = line_index_at_byte(matched_text, col_start)
        block_index = Markdown.code_block_index_at_line(text, line_idx)

        TranscriptNav.resolve_anchor(nav_items, entries, {entry_id, block_index}) ||
          {entry_id, -1}

      _other ->
        TranscriptNav.resolve_anchor(nav_items, entries, {entry_id, -1}) || {entry_id, -1}
    end
  end

  # ── Private ─────────────────────────────────────────────────────────────────

  @spec unwrap_entry(Index.display_item() | TranscriptNav.raw_entry()) ::
          {pos_integer(), term()}
  defp unwrap_entry({:annotated, item, _details}), do: unwrap_entry(item)
  defp unwrap_entry({id, msg, _style}), do: {id, msg}
  defp unwrap_entry({id, msg}), do: {id, msg}

  @spec find_entry([Index.display_item() | TranscriptNav.raw_entry()], pos_integer()) :: term()
  defp find_entry(entries, target_id) do
    Enum.find_value(entries, fn entry ->
      case unwrap_entry(entry) do
        {^target_id, msg} -> msg
        _other -> nil
      end
    end)
  end

  @spec searchable_text(term()) :: String.t()
  defp searchable_text({:tool_call, %ToolCall{} = tc}), do: tool_call_searchable_text(tc)

  defp searchable_text({:styled_tool_call, %ToolCall{} = tc, _lines}),
    do: tool_call_searchable_text(tc)

  defp searchable_text(msg), do: Message.text(msg)

  @spec tool_call_searchable_text(ToolCall.t()) :: String.t()
  defp tool_call_searchable_text(%ToolCall{} = tc) do
    {step, summary, result} = AgentChatBuilder.visible_tool_parts(tc)

    [step]
    |> prepend_distinct_summary(step, summary)
    |> prepend_non_empty(result)
    |> Enum.reverse()
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n")
  end

  @spec prepend_distinct_summary([String.t()], String.t(), String.t()) :: [String.t()]
  defp prepend_distinct_summary(parts, _step, ""), do: parts

  defp prepend_distinct_summary(parts, step, summary) do
    if String.contains?(step, summary), do: parts, else: [summary | parts]
  end

  @spec prepend_non_empty([String.t()], String.t()) :: [String.t()]
  defp prepend_non_empty(parts, ""), do: parts
  defp prepend_non_empty(parts, text), do: [text | parts]

  @spec line_index_at_byte(String.t(), non_neg_integer()) :: non_neg_integer()
  defp line_index_at_byte(_text, 0), do: 0

  defp line_index_at_byte(text, byte_pos) do
    limit = min(byte_pos, byte_size(text))
    prefix = binary_part(text, 0, limit)
    count_newlines(prefix, 0, byte_size(prefix), 0)
  end

  @spec count_newlines(String.t(), non_neg_integer(), non_neg_integer(), non_neg_integer()) ::
          non_neg_integer()
  defp count_newlines(_text, pos, size, count) when pos >= size, do: count

  defp count_newlines(text, pos, size, count) do
    case :binary.match(text, "\n", scope: {pos, size - pos}) do
      :nomatch -> count
      {idx, 1} -> count_newlines(text, idx + 1, size, count + 1)
    end
  end

  @spec parse_query(String.t()) :: {String.t(), boolean()}
  defp parse_query(query) do
    if String.ends_with?(query, "\\C") do
      {String.slice(query, 0..-3//1), true}
    else
      {query, false}
    end
  end

  @spec normalize_case(String.t(), boolean()) :: String.t()
  defp normalize_case(text, true), do: text
  defp normalize_case(text, false), do: String.downcase(text)

  @spec find_all(
          String.t(),
          String.t(),
          non_neg_integer(),
          pos_integer(),
          non_neg_integer(),
          [match()]
        ) :: [match()]
  defp find_all(text, pattern, pattern_len, id, offset, acc) do
    case :binary.match(text, pattern) do
      :nomatch ->
        Enum.reverse(acc)

      {pos, _len} ->
        abs_pos = offset + pos
        match = {id, abs_pos, abs_pos + pattern_len}
        rest = binary_part(text, pos + 1, byte_size(text) - pos - 1)
        find_all(rest, pattern, pattern_len, id, abs_pos + 1, [match | acc])
    end
  end
end
