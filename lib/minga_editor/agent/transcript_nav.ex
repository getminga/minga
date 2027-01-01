defmodule MingaEditor.Agent.TranscriptNav do
  @moduledoc """
  Derives the ordered keyboard-navigable item index for the conversation transcript.

  Matches the visual segmentation used by the native frontends (`AgentChatView.swift` and `rust/minga-gtk/src/surface/agent/transcript.rs`):

  - `{:usage, _}` entries flush any open activity rail and are skipped, matching macOS `AgentChatView.swift` and GTK `rust/minga-gtk/src/surface/agent/transcript.rs`.
  - Consecutive `{:thinking, ...}` and `{:tool_call, _}` (or `{:styled_tool_call, _, _}`) entries collapse into a single `:rail` item anchored at the first entry's stable id.
  - `{:user, ...}` entries become standalone `:user` items.
  - `{:assistant, text}` entries become a `:reply` item followed by one `:code_block` item per code block returned by `MingaAgent.Markdown.parse_blocks/1` (0-based `block_index`, counting both indented and fenced blocks).
  - Synthetic `{:system, _, _}` notices/dividers and any other non-navigable entries flush any open rail and are skipped.
  """

  alias MingaAgent.Markdown
  alias MingaAgent.Tool.Output
  alias MingaAgent.Tool.Output.Reference
  alias MingaAgent.ToolCall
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

  @doc """
  Steps focus to the next or previous `:code_block` item in `items`, wrapping cleanly at the ends.

  Returns `{target, wrapped?}` where `target` is nil if the transcript has no fenced code blocks.
  """
  @spec step_code_block([item()], target() | nil, :next | :prev) :: {target() | nil, boolean()}
  def step_code_block(items, current, direction) when direction in [:next, :prev] do
    blocks =
      items
      |> Enum.with_index()
      |> Enum.filter(fn {{_id, _blk, kind}, _idx} -> kind == :code_block end)

    case blocks do
      [] ->
        {nil, false}

      [{{first_id, first_blk, :code_block}, _} | _] ->
        first_target = {first_id, first_blk}
        last_target = last_code_block(blocks)
        current_pos = find_item_position(items, current)

        pick_code_block(blocks, current_pos, direction, first_target, last_target)
    end
  end

  @spec last_code_block([{item(), non_neg_integer()}]) :: target()
  defp last_code_block([{{id, blk, :code_block}, _}]), do: {id, blk}
  defp last_code_block([_ | rest]), do: last_code_block(rest)

  @spec find_item_position([item()], target() | nil) :: non_neg_integer() | nil
  defp find_item_position(_items, nil), do: nil

  defp find_item_position(items, {target_id, target_block}) do
    Enum.find_index(items, fn {id, block, _kind} ->
      id == target_id and block == target_block
    end)
  end

  @spec pick_code_block(
          [{item(), non_neg_integer()}],
          non_neg_integer() | nil,
          :next | :prev,
          target(),
          target()
        ) :: {target(), boolean()}
  defp pick_code_block(_blocks, nil, :next, first_target, _last_target), do: {first_target, false}
  defp pick_code_block(_blocks, nil, :prev, _first_target, last_target), do: {last_target, false}

  defp pick_code_block(blocks, current_pos, :next, first_target, _last_target) do
    case Enum.find(blocks, fn {_item, idx} -> idx > current_pos end) do
      {{id, blk, :code_block}, _idx} -> {{id, blk}, false}
      nil -> {first_target, true}
    end
  end

  defp pick_code_block(blocks, current_pos, :prev, _first_target, last_target) do
    case blocks |> Enum.reverse() |> Enum.find(fn {_item, idx} -> idx < current_pos end) do
      {{id, blk, :code_block}, _idx} -> {{id, blk}, false}
      nil -> {last_target, true}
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

  @doc "Resolves the navigable item visible at `scroll`, falling back to `last(items)` when pinned or when line offsets are unavailable."
  @spec item_at_scroll(TranscriptProjection.t(), [item()], Minga.Editing.Scroll.t()) ::
          target() | nil
  def item_at_scroll(_projection, [], _scroll), do: nil
  def item_at_scroll(_projection, items, %{pinned: true}), do: last(items)

  def item_at_scroll(%TranscriptProjection{} = projection, items, scroll) do
    case TranscriptProjection.line_count(projection) do
      0 ->
        last(items)

      total ->
        target_line = Minga.Editing.resolve_scroll(scroll, total, 1)

        exact_item_at_line(projection, items, target_line) ||
          enclosing_item_at_line(projection, items, target_line) ||
          last(items)
    end
  end

  @spec exact_item_at_line(TranscriptProjection.t(), [item()], non_neg_integer()) ::
          target() | nil
  defp exact_item_at_line(projection, items, target_line) do
    case TranscriptProjection.line_at(projection, target_line) do
      {id, {:assistant, text}, local_offset, :code} when is_binary(text) ->
        block_idx = code_block_index_at_offset(text, local_offset)
        find_target(items, id, block_idx)

      {id, _msg, _offset, _type} ->
        find_target(items, id, -1)

      nil ->
        nil
    end
  end

  @spec find_target([item()], pos_integer(), integer()) :: target() | nil
  defp find_target(items, entry_id, block_idx) do
    if Enum.any?(items, fn {id, blk, _kind} -> id == entry_id and blk == block_idx end),
      do: {entry_id, block_idx}
  end

  @spec enclosing_item_at_line(TranscriptProjection.t(), [item()], non_neg_integer()) ::
          target() | nil
  defp enclosing_item_at_line(projection, items, target_line) do
    projection
    |> locate_items(items)
    |> pick_enclosing_item(target_line)
  end

  @spec locate_items(TranscriptProjection.t(), [item()]) ::
          [{non_neg_integer(), pos_integer(), integer()}]
  defp locate_items(projection, items) do
    Enum.flat_map(items, fn {id, block, _kind} ->
      case TranscriptProjection.start_line(projection, id) do
        line when is_integer(line) -> [{line, id, block}]
        nil -> []
      end
    end)
  end

  @spec pick_enclosing_item([{non_neg_integer(), pos_integer(), integer()}], non_neg_integer()) ::
          target() | nil
  defp pick_enclosing_item([], _target_line), do: nil

  defp pick_enclosing_item([{_first_line, first_id, first_block} | _rest] = located, target_line) do
    case Enum.filter(located, fn {line, _id, _blk} -> line <= target_line end) do
      [] ->
        {first_id, first_block}

      matches ->
        {max_line, _id, _blk} = Enum.max_by(matches, &elem(&1, 0))
        {_line, id, blk} = Enum.find(matches, fn {line, _id, _blk} -> line == max_line end)
        {id, blk}
    end
  end

  @spec code_block_index_at_offset(String.t(), non_neg_integer()) :: non_neg_integer()
  defp code_block_index_at_offset(text, offset) do
    case Markdown.code_block_index_at_line(text, offset) do
      idx when idx >= 0 ->
        idx

      -1 ->
        text
        |> Markdown.code_block_line_ranges()
        |> Enum.count(fn {_start_line, end_line, _idx} -> end_line < offset end)
    end
  end

  @doc "Resolves a reported `{entry_id, block_index}` viewport anchor against `items` and `entries`: prefers exact match, maps activity-rail member entries to `{rail_anchor_id, -1}`, then falls back to whole entry `{entry_id, -1}`, else nil."
  @spec resolve_anchor([item()], TranscriptProjection.t() | [raw_entry()], target() | nil) ::
          target() | nil
  def resolve_anchor(_items, _entries, nil), do: nil
  def resolve_anchor([], _entries, _anchor), do: nil

  def resolve_anchor(items, %TranscriptProjection{} = projection, anchor) do
    resolve_anchor(items, TranscriptProjection.presentation(projection), anchor)
  end

  def resolve_anchor(items, entries, {entry_id, block_index})
      when is_list(items) and is_list(entries) and is_integer(entry_id) and
             is_integer(block_index) do
    find_target(items, entry_id, block_index) ||
      find_rail_anchor(items, entries, entry_id) ||
      find_target(items, entry_id, -1)
  end

  @spec find_rail_anchor([item()], [raw_entry()], pos_integer()) :: target() | nil
  defp find_rail_anchor(items, entries, target_entry_id) do
    entries
    |> find_rail_anchor_id(target_entry_id, nil)
    |> case do
      nil -> nil
      anchor_id -> find_target(items, anchor_id, -1)
    end
  end

  @spec find_rail_anchor_id([raw_entry()], pos_integer(), pos_integer() | nil) ::
          pos_integer() | nil
  defp find_rail_anchor_id([], _target_entry_id, _rail_id), do: nil

  defp find_rail_anchor_id([entry | rest], target_entry_id, rail_id) do
    {id, msg} = unwrap_entry(entry)

    if rail_activity?(msg) do
      anchor_id = rail_id || id

      if id == target_entry_id,
        do: anchor_id,
        else: find_rail_anchor_id(rest, target_entry_id, anchor_id)
    else
      find_rail_anchor_id(rest, target_entry_id, nil)
    end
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

  @doc "Returns the ordered entry ids belonging to the activity rail containing `entry_id`, or `[]` when `entry_id` is not in a rail."
  @spec rail_entry_ids(TranscriptProjection.t() | [raw_entry()], pos_integer()) :: [pos_integer()]
  def rail_entry_ids(%TranscriptProjection{} = projection, entry_id)
      when is_integer(entry_id) and entry_id > 0 do
    projection |> TranscriptProjection.presentation() |> rail_entry_ids(entry_id)
  end

  def rail_entry_ids(entries, entry_id)
      when is_list(entries) and is_integer(entry_id) and entry_id > 0 do
    entries
    |> collect_rail_groups([], [])
    |> Enum.find([], &(entry_id in &1))
  end

  @doc "Collects completed tool calls with retained output for the focused rail, or across the transcript when not focused on a rail."
  @spec retained_outputs(TranscriptProjection.t() | [raw_entry()], target() | nil) ::
          {:rail | :transcript, [{pos_integer(), ToolCall.t()}]}
  def retained_outputs(%TranscriptProjection{} = projection, target) do
    projection |> TranscriptProjection.presentation() |> retained_outputs(target)
  end

  def retained_outputs(entries, {entry_id, _block_index})
      when is_list(entries) and is_integer(entry_id) and entry_id > 0 do
    case rail_entry_ids(entries, entry_id) do
      [] -> {:transcript, collect_retained_outputs(entries, nil)}
      rail_ids -> {:rail, collect_retained_outputs(entries, MapSet.new(rail_ids))}
    end
  end

  def retained_outputs(entries, _target) when is_list(entries) do
    {:transcript, collect_retained_outputs(entries, nil)}
  end

  @spec collect_rail_groups([raw_entry()], [pos_integer()], [[pos_integer()]]) :: [
          [pos_integer()]
        ]
  defp collect_rail_groups([], current, groups) do
    groups = if current == [], do: groups, else: [Enum.reverse(current) | groups]
    Enum.reverse(groups)
  end

  defp collect_rail_groups([entry | rest], current, groups) do
    {id, msg} = unwrap_entry(entry)

    if rail_activity?(msg) do
      collect_rail_groups(rest, [id | current], groups)
    else
      groups = if current == [], do: groups, else: [Enum.reverse(current) | groups]
      collect_rail_groups(rest, [], groups)
    end
  end

  @spec collect_retained_outputs([raw_entry()], MapSet.t(pos_integer()) | nil) ::
          [{pos_integer(), ToolCall.t()}]
  defp collect_retained_outputs(entries, allowed_ids) do
    Enum.flat_map(entries, fn entry ->
      {id, msg} = unwrap_entry(entry)
      maybe_retained_tool_pair(id, msg, allowed_ids)
    end)
  end

  @spec maybe_retained_tool_pair(pos_integer(), term(), MapSet.t(pos_integer()) | nil) ::
          [{pos_integer(), ToolCall.t()}]
  defp maybe_retained_tool_pair(id, msg, nil), do: retained_tool_pair(id, msg)

  defp maybe_retained_tool_pair(id, msg, allowed_ids) do
    if MapSet.member?(allowed_ids, id), do: retained_tool_pair(id, msg), else: []
  end

  @spec retained_tool_pair(pos_integer(), term()) :: [{pos_integer(), ToolCall.t()}]
  defp retained_tool_pair(
         id,
         {:tool_call, %ToolCall{status: status, output: %Output{reference: %Reference{}}} = tool}
       )
       when status != :running,
       do: [{id, tool}]

  defp retained_tool_pair(
         id,
         {:styled_tool_call,
          %ToolCall{status: status, output: %Output{reference: %Reference{}}} = tool, _lines}
       )
       when status != :running,
       do: [{id, tool}]

  defp retained_tool_pair(_id, _msg), do: []

  @spec unwrap_entry(raw_entry()) :: {pos_integer(), term()}
  defp unwrap_entry({id, msg, _style}), do: {id, msg}
  defp unwrap_entry({id, msg}), do: {id, msg}

  @spec accumulate(pos_integer(), term(), [item()], pos_integer() | nil) ::
          {[item()], pos_integer() | nil}
  defp accumulate(_id, {:usage, _usage}, acc, rail_id), do: {flush_rail(acc, rail_id), nil}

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
    |> Markdown.parse_blocks()
    |> Enum.filter(&match?(%{kind: :code_block}, &1))
    |> Enum.with_index(fn _block, idx -> {entry_id, idx, :code_block} end)
  end
end
