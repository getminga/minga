defmodule MingaEditor.Agent.TranscriptNav do
  @moduledoc """
  Derives the ordered keyboard-navigable item index for the conversation transcript.

  Matches the visual segmentation used by the native frontends (`AgentChatView.swift` and `rust/minga-gtk/src/surface/agent/transcript.rs`):

  - `{:usage, _}` entries are skipped without breaking an activity rail (they fold onto the closing reply).
  - Consecutive `{:thinking, ...}` and `{:tool_call, _}` (or `{:styled_tool_call, _, _}`) entries collapse into a single `:rail` item anchored at the first entry's stable id.
  - `{:user, ...}` entries become standalone `:user` items.
  - `{:assistant, text}` entries become a `:reply` item followed by one `:code_block` item per fenced code block returned by `MingaAgent.Markdown.extract_code_blocks/1` (0-based `block_index`).
  - Synthetic `{:system, _, _}` notices/dividers and any other non-navigable entries flush any open rail and are skipped.
  """

  alias MingaAgent.Markdown
  alias MingaEditor.Agent.UIState.TranscriptProjection

  @typedoc "Navigable transcript item kind."
  @type kind :: :user | :rail | :reply | :code_block

  @typedoc "A navigable transcript item: stable entry id, block index (-1 for whole entry or rail, >= 0 for a code block), and kind."
  @type item :: {entry_id :: pos_integer(), block_index :: integer(), kind()}

  @typedoc "A stored focus target matching `Panel.focused_transcript_item`."
  @type target :: {entry_id :: pos_integer(), block_index :: integer()}

  @typedoc "An entry pair `{id, msg}` or triple `{id, msg, rendered_style}`."
  @type raw_entry :: {pos_integer(), term()} | {pos_integer(), term(), term()}

  @doc "Derives the ordered list of navigable items from a transcript projection or list of entry tuples."
  @spec items(TranscriptProjection.t() | [raw_entry()]) :: [item()]
  def items(%TranscriptProjection{} = projection) do
    projection |> TranscriptProjection.presentation() |> items()
  end

  def items(entries) when is_list(entries) do
    {acc, rail_id} =
      Enum.reduce(entries, {[], nil}, fn entry, {acc, rail_id} ->
        {id, msg} = unwrap_entry(entry)
        accumulate(id, msg, acc, rail_id)
      end)

    acc
    |> flush_rail(rail_id)
    |> Enum.reverse()
  end

  @doc "Returns the first navigable item target, or nil if the transcript has none."
  @spec first([item()]) :: target() | nil
  def first([]), do: nil
  def first([{id, block_index, _kind} | _rest]), do: {id, block_index}

  @doc "Returns the last navigable item target, or nil if the transcript has none."
  @spec last([item()]) :: target() | nil
  def last([]), do: nil
  def last([{id, block_index, _kind}]), do: {id, block_index}
  def last([_item | rest]), do: last(rest)

  @doc "Steps focus forward (`:next`) or backward (`:prev`), clamping at the ends."
  @spec step([item()], target() | nil, :next | :prev) :: target() | nil
  def step([], _current, _direction), do: nil

  def step(items, nil, :next), do: first(items)
  def step(items, nil, :prev), do: last(items)

  def step(items, {target_id, target_block}, direction) do
    case Enum.find_index(items, fn {id, block, _kind} ->
           id == target_id and block == target_block
         end) do
      nil ->
        if direction == :next, do: first(items), else: last(items)

      idx ->
        next_idx =
          case direction do
            :next -> min(idx + 1, length(items) - 1)
            :prev -> max(idx - 1, 0)
          end

        {id, block, _kind} = Enum.at(items, next_idx)
        {id, block}
    end
  end

  @doc "Returns the kind of `target` within `items`, or nil if absent."
  @spec kind_for([item()], target() | nil) :: kind() | nil
  def kind_for(_items, nil), do: nil

  def kind_for(items, {target_id, target_block}) when is_list(items) do
    Enum.find_value(items, fn
      {^target_id, ^target_block, kind} -> kind
      _other -> nil
    end)
  end

  @doc "Resolves a visible transcript entry by stable id."
  @spec resolve_entry(TranscriptProjection.t() | [raw_entry()], pos_integer()) ::
          {pos_integer(), term()} | nil
  def resolve_entry(%TranscriptProjection{} = projection, entry_id) do
    TranscriptProjection.visible_pair(projection, entry_id)
  end

  def resolve_entry(entries, entry_id) when is_list(entries) do
    Enum.find_value(entries, fn entry ->
      case unwrap_entry(entry) do
        {^entry_id, msg} -> {entry_id, msg}
        _other -> nil
      end
    end)
  end

  @spec unwrap_entry(raw_entry()) :: {pos_integer(), term()}
  defp unwrap_entry({id, msg, _style}), do: {id, msg}
  defp unwrap_entry({id, msg}), do: {id, msg}

  @spec accumulate(pos_integer(), term(), [item()], pos_integer() | nil) ::
          {[item()], pos_integer() | nil}
  defp accumulate(_id, {:usage, _usage}, acc, rail_id), do: {acc, rail_id}

  defp accumulate(id, msg, acc, rail_id) when is_integer(id) and id > 0 do
    cond do
      rail_activity?(msg) ->
        {acc, rail_id || id}

      user_message?(msg) ->
        {[{id, -1, :user} | flush_rail(acc, rail_id)], nil}

      assistant_message?(msg) ->
        {:assistant, text} = msg
        flushed = flush_rail(acc, rail_id)
        block_items = code_block_items(id, text)
        {Enum.reverse(block_items, [{id, -1, :reply} | flushed]), nil}

      true ->
        {flush_rail(acc, rail_id), nil}
    end
  end

  defp accumulate(_id, _msg, acc, rail_id), do: {flush_rail(acc, rail_id), nil}

  @spec flush_rail([item()], pos_integer() | nil) :: [item()]
  defp flush_rail(acc, nil), do: acc
  defp flush_rail(acc, rail_id), do: [{rail_id, -1, :rail} | acc]

  @spec rail_activity?(term()) :: boolean()
  defp rail_activity?({:thinking, _text, _collapsed, _duration_ms}), do: true
  defp rail_activity?({:thinking, _text}), do: true
  defp rail_activity?({:tool_call, _tc}), do: true
  defp rail_activity?({:styled_tool_call, _tc, _lines}), do: true
  defp rail_activity?(_msg), do: false

  @spec user_message?(term()) :: boolean()
  defp user_message?({:user, _text}), do: true
  defp user_message?({:user, _text, _attachments}), do: true
  defp user_message?({:user, _text, _attachments, :sent_now}), do: true
  defp user_message?(_msg), do: false

  @spec assistant_message?(term()) :: boolean()
  defp assistant_message?({:assistant, text}) when is_binary(text), do: true
  defp assistant_message?(_msg), do: false

  @spec code_block_items(pos_integer(), String.t()) :: [item()]
  defp code_block_items(entry_id, text) do
    text
    |> Markdown.extract_code_blocks()
    |> Enum.with_index(fn _block, idx -> {entry_id, idx, :code_block} end)
  end
end
