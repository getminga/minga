defmodule MingaEditor.Agent.UIState.TranscriptProjection.Index do
  @moduledoc false

  alias MingaAgent.Session.Transcript.Changes
  alias MingaAgent.Session.Transcript.Entry
  alias MingaEditor.Agent.ToolGroup
  alias MingaEditor.Agent.Transcript
  alias MingaEditor.Agent.UIState.TranscriptProjection
  alias MingaEditor.Agent.UIState.TranscriptProjection.{Row, Tree}

  @pinned_id 4_000_000_001
  @hidden_id 4_000_000_002
  @separator_slots 2

  @type item :: {pos_integer(), term(), TranscriptProjection.rendered_message() | nil}
  @type annotations :: %{
          occurred_at: DateTime.t() | nil,
          reply_summary: %{files_changed: pos_integer(), duration_ms: non_neg_integer()} | nil,
          turn_number: pos_integer() | nil
        }
  @type display_item :: item() | {:annotated, item(), annotations()}
  @type position :: {pos_integer(), term(), non_neg_integer(), Transcript.line_type()}
  @type styler :: (term(), pos_integer(), map() -> TranscriptProjection.rendered_message() | nil)
  @type reading :: :follow | non_neg_integer()

  @typedoc """
  Stable position of one displayed item.

  Classes sort in display order: `0` pinned rows before the display cut, `1` the pinned separator, `2` the hidden-history separator, `3` rows at or after the cut. The second element is the source ordinal for rows and `0` for separators.
  """
  @type display_key :: {0 | 3, non_neg_integer()} | {1 | 2, 0}
  @type display_change :: {:put, display_key(), display_item()} | {:delete, display_key()}
  @typep update_context :: {t(), reading()}

  # Term order places :all after every ordinal, so it defines an unbounded grouping range.
  @typep group_before :: non_neg_integer() | :all
  @typep grouping :: {non_neg_integer(), group_before()}

  @enforce_keys [:tree, :ordinals, :cut, :cut_weights, :group_before]
  defstruct @enforce_keys

  @opaque t :: %__MODULE__{
            tree: Tree.t(),
            ordinals: %{optional(pos_integer()) => non_neg_integer()},
            cut: non_neg_integer(),
            cut_weights: {non_neg_integer(), non_neg_integer()},
            group_before: group_before()
          }

  @doc "Builds one generation from an ordered, atomic snapshot."
  @spec new([Entry.t()], MapSet.t(pos_integer()), non_neg_integer(), non_neg_integer() | nil) ::
          t()
  def new(entries, pinned, cut, live_from \\ nil) do
    {rows, ordinals} =
      Enum.map_reduce(entries, %{}, fn %Entry{id: id, ordinal: ordinal} = entry, ordinals ->
        {Row.new(entry, MapSet.member?(pinned, id)), Map.put(ordinals, id, ordinal)}
      end)

    cut = min(cut, length(rows))
    group_before = live_from || :all
    tree = rows |> group_rows({cut, group_before}) |> Tree.new()

    set_cut(
      %__MODULE__{
        tree: tree,
        ordinals: ordinals,
        cut: cut,
        cut_weights: {0, 0},
        group_before: group_before
      },
      cut,
      :weigh
    )
  end

  @spec count(t()) :: non_neg_integer()
  def count(%__MODULE__{tree: tree}), do: Tree.count(tree)

  @spec ordinal(t(), pos_integer()) :: non_neg_integer() | nil
  def ordinal(%__MODULE__{ordinals: ordinals}, id), do: Map.get(ordinals, id)

  @spec names_and_turns(t()) :: {String.t() | nil, String.t() | nil, non_neg_integer()}
  def names_and_turns(%__MODULE__{tree: tree}), do: Tree.names_and_turns(tree)

  @typedoc "A selectable active user prompt with its authoritative 1-based turn number and 0-based source entry index."
  @type user_turn :: %{
          turn_number: pos_integer(),
          entry_index: non_neg_integer(),
          entry_id: pos_integer(),
          text: String.t(),
          occurred_at: DateTime.t() | nil
        }

  @spec turn_count(t()) :: non_neg_integer()
  def turn_count(%__MODULE__{tree: tree}), do: Tree.turn_count(tree)

  @spec last_entry_id(t()) :: pos_integer() | nil
  def last_entry_id(%__MODULE__{tree: tree}) do
    case Tree.count(tree) do
      0 ->
        nil

      count ->
        case Tree.fetch(tree, count - 1) do
          %Row{entry: %Entry{id: id}} -> id
          nil -> nil
        end
    end
  end

  @spec user_turns(t()) :: [user_turn()]
  def user_turns(%__MODULE__{tree: tree}) do
    {_count, turns} =
      Tree.reduce_range(tree, 0, Tree.count(tree), :all, {0, []}, fn
        %Row{role: {:user, text}, entry: %Entry{id: id, ordinal: ordinal, occurred_at: at}},
        {turn, acc} ->
          next_turn = turn + 1

          {next_turn,
           [
             %{
               turn_number: next_turn,
               entry_index: ordinal,
               entry_id: id,
               text: text,
               occurred_at: at
             }
             | acc
           ]}

        _row, acc ->
          acc
      end)

    Enum.reverse(turns)
  end

  @spec first_run?(t()) :: boolean()
  def first_run?(%__MODULE__{tree: tree}), do: Tree.first_run?(tree)

  @doc "Changes the display window without changing retained source or cursor."
  @spec set_cut(t(), non_neg_integer()) :: t()
  def set_cut(%__MODULE__{cut: cut} = index, cut), do: index

  def set_cut(%__MODULE__{tree: tree, cut: old_cut} = index, cut) do
    cut = min(cut, Tree.count(tree))

    # A run of reads never crosses the cut, so the runs at the old and the new cut are grouped again. Their rows are
    # left unstyled; the projection restyles after a cut change.
    tree =
      [old_cut - 1, old_cut, cut - 1, cut]
      |> Enum.reduce(tree, &regroup_tree(&2, &1, {cut, index.group_before}))

    set_cut(%{index | tree: tree, cut: cut}, cut, :weigh)
  end

  defp set_cut(%__MODULE__{tree: tree} = index, cut, :weigh) do
    %{index | cut_weights: {Tree.prefix(tree, cut, :lines), Tree.prefix(tree, cut, :pin_lines)}}
  end

  @doc "Updates the source facts and moves an unpinned reading offset with its row."
  @spec apply_changes(t(), Changes.t(), reading(), map(), styler(), non_neg_integer() | nil) ::
          update_context()
  def apply_changes(
        %__MODULE__{} = index,
        %Changes{} = changes,
        reading,
        syntax,
        style,
        live_from \\ nil
      ) do
    group_before = live_from || :all

    # Keep the affected turn ungrouped until the reply's final source revisions are installed. A coalesced arrival can
    # both finish one turn and start the next.
    unchanged_groups = min(index.group_before, group_before)
    current = set_group_before({index, reading}, unchanged_groups, syntax, style)
    next = Enum.reduce(changes.entries, current, &revise_entry(&2, &1, syntax, style))
    next = Enum.reduce(changes.pin_changes, next, &update_pin(&2, &1, syntax, style))
    set_group_before(next, group_before, syntax, style)
  end

  @doc "Applies the live boundary even when the session sends no further transcript entries."
  @spec set_live_from(t(), reading(), non_neg_integer() | nil, map(), styler()) ::
          update_context()
  def set_live_from(%__MODULE__{} = index, reading, live_from, syntax, style),
    do: set_group_before({index, reading}, live_from || :all, syntax, style)

  defp set_group_before({%__MODULE__{group_before: before}, _reading} = context, before, _, _),
    do: context

  defp set_group_before({index, reading}, next, syntax, style) do
    count = Tree.count(index.tree)
    first = min(min(index.group_before, next), count)
    last = min(max(index.group_before, next), count)

    # A request can resume without a new prompt, so the first changed row may join or split a run to its left.
    first = if first < last, do: run_edge(index.tree, first, :all, -1), else: first

    rows =
      Tree.reduce_range(index.tree, first, last, :all, [], fn %Row{entry: entry} = row, acc ->
        [{entry.ordinal, row} | acc]
      end)

    rows
    |> Enum.reverse()
    |> runs({index.cut, next})
    |> Enum.flat_map(&place_run/1)
    |> apply_groups({%{index | group_before: next}, reading}, syntax, style)
  end

  @doc "Prepares the displayed rows after a theme or display cut change."
  @spec restyle(t(), map(), styler()) :: t()
  def restyle(%__MODULE__{tree: tree, cut: cut} = index, syntax, style) do
    prepare = &prepare_row(&1, cut, syntax, style)

    tree =
      tree
      |> Tree.map_range(0, cut, :pinned, prepare)
      |> Tree.map_range(cut, Tree.count(tree), :all, prepare)

    %{index | tree: tree}
  end

  @doc "Returns the visible message for an exact ID, not a hidden occurrence."
  @spec visible_pair(t(), pos_integer()) :: {pos_integer(), term()} | nil
  def visible_pair(%__MODULE__{tree: tree, cut: cut} = index, id) do
    with ordinal when is_integer(ordinal) <- ordinal(index, id),
         %Row{entry: %Entry{message: message}, pinned?: pinned?}
         when ordinal >= cut or pinned? <- Tree.fetch(tree, ordinal) do
      {id, message}
    else
      _hidden_or_missing -> nil
    end
  end

  @doc "Counts visible semantic lines, excluding the separator after the last item."
  @spec line_count(t()) :: non_neg_integer()
  def line_count(%__MODULE__{tree: tree, cut_weights: {hidden_slots, pin_slots}} = index) do
    source_slots = Tree.line_slots(tree)
    max(source_slots - hidden_slots + suffix_start(index, pin_slots) - 1, 0)
  end

  @doc "Finds an exact visible line and its owning row."
  @spec line_at(t(), non_neg_integer()) :: position() | nil
  def line_at(%__MODULE__{cut_weights: {hidden_slots, pin_slots}, tree: tree} = index, offset)
      when offset >= 0 do
    rows = line_count(index)
    pinned_end = pin_slots + separator_slots(pin_slots)
    suffix_start = suffix_start(index, pin_slots)

    case offset do
      line when line >= rows ->
        nil

      line when line < pin_slots ->
        position(Tree.line_at(tree, line, :pin_lines))

      line when line < pinned_end ->
        synthetic_position(pinned_separator(), line - pin_slots)

      line when line < suffix_start ->
        synthetic_position(hidden_separator(index.cut), line - pinned_end)

      line ->
        position(Tree.line_at(tree, hidden_slots + line - suffix_start, :lines))
    end
  end

  @doc "Returns one displayed row's first line by stable ID."
  @spec start_line(t(), pos_integer()) :: non_neg_integer() | nil
  def start_line(%__MODULE__{cut_weights: {_hidden, pin_slots}}, @pinned_id) when pin_slots > 0,
    do: pin_slots

  def start_line(%__MODULE__{cut: cut, cut_weights: {_hidden, pin_slots}}, @hidden_id)
      when cut > 0,
      do: pin_slots + separator_slots(pin_slots)

  def start_line(
        %__MODULE__{tree: tree, cut: cut, cut_weights: {hidden_slots, pin_slots}} = index,
        id
      ) do
    case ordinal(index, id) do
      ordinal when is_integer(ordinal) and ordinal >= cut ->
        suffix_start(index, pin_slots) + Tree.prefix(tree, ordinal, :lines) - hidden_slots

      ordinal when is_integer(ordinal) ->
        case Tree.fetch(tree, ordinal) do
          %Row{pinned?: true} -> Tree.prefix(tree, ordinal, :pin_lines)
          _invisible -> nil
        end

      nil ->
        nil
    end
  end

  @doc "Enumerates the existing renderer contract only at the presentation boundary."
  @spec presentation(t()) :: [item()]
  def presentation(%__MODULE__{tree: tree, cut: cut, cut_weights: {_hidden, pin_slots}}) do
    prefix = Tree.reduce_range(tree, 0, cut, :pinned, [], &prepend_item/2)
    prefix = if pin_slots > 0, do: [pinned_separator() | prefix], else: prefix
    prefix = if cut > 0, do: [hidden_separator(cut) | prefix], else: prefix

    tree
    |> Tree.reduce_range(cut, Tree.count(tree), :all, prefix, &prepend_item/2)
    |> Enum.reverse()
  end

  @doc "Enumerates every displayed item with its stable display key, in display order."
  @spec presentation_entries(t()) :: [{display_key(), display_item()}]
  def presentation_entries(%__MODULE__{tree: tree, cut: cut} = index) do
    prefix = Tree.reduce_range(tree, 0, cut, :pinned, [], &prepend_entry(&1, &2, 0, tree))

    prefix
    |> prepend_separators(index)
    |> then(
      &Tree.reduce_range(tree, cut, Tree.count(tree), :all, &1, fn row, acc ->
        prepend_entry(row, acc, 3, tree)
      end)
    )
    |> Enum.reverse()
  end

  @doc """
  Returns the ordered display changes between two indexes of one generation.

  Only changed leaves, rows crossing a moved display cut, and the two synthetic separators are inspected.
  """
  @spec presentation_changes(t(), t()) :: [display_change()]
  def presentation_changes(%__MODULE__{} = index, %__MODULE__{} = index), do: []

  def presentation_changes(%__MODULE__{} = old, %__MODULE__{} = new) do
    rows =
      old.tree
      |> Tree.changed_ordinals(new.tree)
      |> merge_ordinals(cut_range(old.cut, new.cut))
      |> Enum.flat_map(fn ordinal ->
        entry_changes(
          display_entry(Tree.fetch(old.tree, ordinal), old.cut, old.tree),
          display_entry(Tree.fetch(new.tree, ordinal), new.cut, new.tree)
        )
      end)

    separators =
      entry_changes(pinned_entry(old), pinned_entry(new)) ++
        entry_changes(hidden_entry(old), hidden_entry(new))

    Enum.sort_by(separators ++ rows, &change_key/1)
  end

  @spec display_entry(Row.t() | nil, non_neg_integer(), Tree.t()) ::
          {display_key(), display_item()} | nil
  defp display_entry(nil, _cut, _tree), do: nil
  defp display_entry(%Row{group: :member}, _cut, _tree), do: nil

  defp display_entry(%Row{entry: %Entry{ordinal: ordinal}} = row, cut, tree) when ordinal >= cut,
    do: {{3, ordinal}, display_item(row, tree)}

  defp display_entry(%Row{entry: %Entry{ordinal: ordinal}, pinned?: true} = row, _cut, tree),
    do: {{0, ordinal}, display_item(row, tree)}

  defp display_entry(%Row{}, _cut, _tree), do: nil

  defp pinned_entry(%__MODULE__{cut_weights: {_hidden, pin_slots}}) when pin_slots > 0,
    do: {{1, 0}, pinned_separator()}

  defp pinned_entry(%__MODULE__{}), do: nil

  defp hidden_entry(%__MODULE__{cut: 0}), do: nil
  defp hidden_entry(%__MODULE__{cut: cut}), do: {{2, 0}, hidden_separator(cut)}

  @spec entry_changes(
          {display_key(), display_item()} | nil,
          {display_key(), display_item()} | nil
        ) ::
          [display_change()]
  defp entry_changes(nil, nil), do: []
  defp entry_changes(same, same), do: []
  defp entry_changes({key, _old}, {key, item}), do: [{:put, key, item}]
  defp entry_changes({key, _old}, nil), do: [{:delete, key}]
  defp entry_changes(nil, {key, item}), do: [{:put, key, item}]
  defp entry_changes({old_key, _old}, {key, item}), do: [{:delete, old_key}, {:put, key, item}]

  defp change_key({:put, key, _item}), do: key
  defp change_key({:delete, key}), do: key

  defp cut_range(cut, cut), do: []
  defp cut_range(old, new), do: Enum.to_list(min(old, new)..(max(old, new) - 1)//1)

  defp merge_ordinals([], right), do: right
  defp merge_ordinals(left, []), do: left
  defp merge_ordinals([same | left], [same | right]), do: [same | merge_ordinals(left, right)]

  defp merge_ordinals([l | left], [r | _] = right) when l < r,
    do: [l | merge_ordinals(left, right)]

  defp merge_ordinals(left, [r | right]), do: [r | merge_ordinals(left, right)]

  defp prepend_separators(prefix, %__MODULE__{cut: cut} = index) do
    prefix = if entry = pinned_entry(index), do: [entry | prefix], else: prefix
    if cut > 0, do: [hidden_entry(index) | prefix], else: prefix
  end

  defp prepend_entry(%Row{group: :member}, acc, _class, _tree), do: acc

  defp prepend_entry(%Row{entry: %Entry{ordinal: ordinal}} = row, acc, class, tree),
    do: [{{class, ordinal}, display_item(row, tree)} | acc]

  @spec display_item(Row.t(), Tree.t()) :: display_item()
  defp display_item(%Row{entry: %Entry{occurred_at: at, reply_summary: summary}} = row, tree) do
    case {at, summary, turn_number(row, tree)} do
      {nil, nil, nil} ->
        row_item(row)

      {at, summary, turn} ->
        {:annotated, row_item(row), %{occurred_at: at, reply_summary: summary, turn_number: turn}}
    end
  end

  @spec turn_number(Row.t(), Tree.t()) :: pos_integer() | nil
  defp turn_number(%Row{role: {:user, _}, entry: %Entry{ordinal: ordinal}}, tree),
    do: Tree.prefix(tree, ordinal, :turns) + 1

  defp turn_number(%Row{}, _tree), do: nil

  defp row_item(%Row{entry: %Entry{id: id}} = row),
    do: {id, Row.displayed_message(row), Row.displayed_style(row)}

  @spec revise_entry(update_context(), Entry.t(), map(), styler()) :: update_context()
  defp revise_entry({index, reading}, %Entry{id: id, ordinal: ordinal} = entry, syntax, style) do
    {tree, before, after_row, lines, pin_lines} =
      Tree.update(index.tree, ordinal, fn
        nil -> prepare_row(Row.new(entry, false), index.cut, syntax, style)
        row -> prepare_row(Row.revise(row, entry), index.cut, syntax, style)
      end)

    ordinals = if before, do: index.ordinals, else: Map.put(index.ordinals, id, ordinal)

    {%{index | tree: tree, ordinals: ordinals}, reading}
    |> update_layout(before, after_row, lines, pin_lines)
    |> regroup(ordinal, syntax, style)
  end

  @spec update_pin(update_context(), Changes.pin_fact(), map(), styler()) :: update_context()
  defp update_pin({index, reading}, {id, pinned?}, syntax, style) do
    ordinal = Map.fetch!(index.ordinals, id)

    {tree, before, after_row, lines, pin_lines} =
      Tree.update(index.tree, ordinal, fn row ->
        row |> Row.pin(pinned?) |> prepare_row(index.cut, syntax, style)
      end)

    {%{index | tree: tree}, reading}
    |> update_layout(before, after_row, lines, pin_lines)
    |> regroup(ordinal, syntax, style)
  end

  # ── Runs of reads and searches (MingaEditor.Agent.ToolGroup) ──
  #
  # A changed row can join, split or end the run on either side of it, so the rows from the start of the run before it
  # to the end of the run after it are placed again. Only rows whose place changed are written, each through the same
  # layout update as any revised row, so the reader's position moves with them.

  @spec regroup(update_context(), non_neg_integer(), map(), styler()) :: update_context()
  defp regroup({index, reading}, ordinal, syntax, style) do
    index.tree
    |> placements(ordinal, {index.cut, index.group_before})
    |> apply_groups({index, reading}, syntax, style)
  end

  defp apply_groups(groups, context, syntax, style),
    do: Enum.reduce(groups, context, &apply_group(&1, &2, syntax, style))

  defp apply_group({at, group}, {index, reading} = context, syntax, style) do
    case Tree.fetch(index.tree, at) do
      %Row{group: ^group} ->
        context

      %Row{} ->
        {tree, before, after_row, lines, pin_lines} =
          Tree.update(index.tree, at, fn row ->
            row |> Row.set_group(group) |> prepare_row(index.cut, syntax, style)
          end)

        update_layout({%{index | tree: tree}, reading}, before, after_row, lines, pin_lines)
    end
  end

  @spec regroup_tree(Tree.t(), integer(), grouping()) :: Tree.t()
  defp regroup_tree(tree, ordinal, grouping) do
    tree
    |> placements(ordinal, grouping)
    |> Enum.reject(fn {at, group} -> Tree.fetch(tree, at).group == group end)
    |> Enum.reduce(tree, fn {at, group}, tree ->
      {tree, _before, _after, _lines, _pin_lines} =
        Tree.update(tree, at, &Row.set_group(&1, group))

      tree
    end)
  end

  # The rows around `ordinal` that could join or split a run. Live rows are always solo.
  @spec placements(Tree.t(), integer(), grouping()) :: [{non_neg_integer(), Row.group()}]
  defp placements(tree, ordinal, {_, before} = grouping) do
    if ordinal < 0 or ordinal >= before or ordinal >= Tree.count(tree) do
      []
    else
      first = run_edge(tree, ordinal, before, -1)
      last = run_edge(tree, ordinal, before, 1)

      first..last//1
      |> Enum.map(&{&1, Tree.fetch(tree, &1)})
      |> runs(grouping)
      |> Enum.flat_map(&place_run/1)
    end
  end

  # Include the changed row even if it no longer joins a group. The rows on either side may have been in its run.
  defp run_edge(tree, ordinal, before, step) do
    next = ordinal + step

    if next < before and groupable?(Tree.fetch(tree, next)),
      do: run_edge(tree, next, before, step),
      else: ordinal
  end

  @spec group_rows([Row.t()], grouping()) :: [Row.t()]
  defp group_rows(rows, grouping) do
    placed =
      rows
      |> Enum.with_index(fn row, ordinal -> {ordinal, row} end)
      |> runs(grouping)
      |> Enum.flat_map(&place_run/1)
      |> Map.new()

    rows
    |> Enum.with_index()
    |> Enum.map(fn {row, ordinal} -> Row.set_group(row, Map.fetch!(placed, ordinal)) end)
  end

  # Only adjacent groupable rows from finished turns on one side of the display cut can share a run.
  defp runs(rows, grouping) do
    Enum.chunk_while(rows, [], &extend_run(&1, &2, grouping), fn
      [] -> {:cont, []}
      acc -> {:cont, Enum.reverse(acc), []}
    end)
  end

  defp extend_run(item, [], _grouping), do: {:cont, [item]}

  defp extend_run({ordinal, row} = item, [{previous, last} | _] = acc, {cut, before}) do
    if ordinal < before and groupable?(row) and groupable?(last) and
         same_side?(previous, ordinal, cut),
       do: {:cont, [item | acc]},
       else: {:cont, Enum.reverse(acc), [item]}
  end

  defp place_run([{ordinal, _row}]), do: [{ordinal, :solo}]

  defp place_run([{head, _row} | members] = run) do
    message =
      run
      |> Enum.map(fn {_ordinal, %Row{entry: %Entry{message: {:tool_call, tc}}}} -> tc end)
      |> ToolGroup.message()

    [{head, {:head, message}} | Enum.map(members, fn {ordinal, _row} -> {ordinal, :member} end)]
  end

  # Folding this row into a previous tool would hide the completed reply's footer.
  defp groupable?(%Row{pinned?: false, entry: %Entry{message: message, reply_summary: nil}}),
    do: ToolGroup.groupable?(message)

  defp groupable?(_row), do: false

  defp same_side?(left, right, cut), do: left < cut == right < cut

  @spec prepare_row(Row.t(), non_neg_integer(), map(), styler()) :: Row.t()
  defp prepare_row(%Row{style: {syntax, _rendered}} = row, _cut, syntax, _style), do: row

  defp prepare_row(%Row{group: :member} = row, _cut, _syntax, _style), do: row

  defp prepare_row(
         %Row{entry: %Entry{id: id, ordinal: ordinal}, pinned?: pinned?} = row,
         cut,
         syntax,
         style
       )
       when ordinal >= cut or pinned?,
       do: Row.style(row, syntax, style.(Row.displayed_message(row), id, syntax))

  defp prepare_row(row, _cut, _syntax, _style), do: row

  defp update_layout(
         {%__MODULE__{cut_weights: {hidden, pinned}} = index, reading},
         before,
         %Row{entry: %Entry{ordinal: ordinal}} = next,
         _lines,
         pin_lines
       )
       when ordinal < index.cut do
    old_slots = pinned_slots(before)
    new_slots = pinned_slots(next)
    next_pinned = pinned + new_slots - old_slots
    old_span = old_slots + if(next_pinned == 0, do: separator_slots(pinned), else: 0)
    new_span = new_slots + if(pinned == 0, do: separator_slots(next_pinned), else: 0)

    {%{index | cut_weights: {hidden + slots(next) - slots(before), next_pinned}},
     shift_reading(reading, pin_lines, old_span, new_span)}
  end

  defp update_layout(
         {%__MODULE__{cut_weights: {hidden, pinned}} = index, reading},
         before,
         next,
         lines,
         _pin_lines
       ) do
    row_start = suffix_start(index, pinned) + lines - hidden
    {index, shift_reading(reading, row_start, slots(before), slots(next))}
  end

  defp shift_reading(:follow, _start, _old, _new), do: :follow
  defp shift_reading(reading, start, _old, _new) when reading < start, do: reading

  defp shift_reading(reading, start, old, new) when reading >= start + old,
    do: reading + new - old

  defp shift_reading(_reading, start, _old, 0), do: start

  defp shift_reading(reading, start, old, new) when reading == start + old - 1,
    do: start + new - 1

  defp shift_reading(reading, start, _old, new), do: min(reading, start + new - 2)

  defp slots(nil), do: 0
  defp slots(%Row{} = row), do: Row.slots(row)
  defp pinned_slots(%Row{pinned?: true} = row), do: slots(row)
  defp pinned_slots(_row), do: 0

  defp suffix_start(%__MODULE__{cut: cut}, pin_slots),
    do: pin_slots + separator_slots(pin_slots) + separator_slots(cut)

  defp separator_slots(0), do: 0
  defp separator_slots(_weight), do: @separator_slots

  defp position({%Row{entry: %Entry{id: id}, lines: lines} = row, offset}),
    do: {id, Row.displayed_message(row), offset, Transcript.line_type_at(lines, offset)}

  defp synthetic_position({id, message, nil}, offset),
    do: {id, message, offset, if(offset == 0, do: :system, else: :empty)}

  defp prepend_item(%Row{group: :member}, acc), do: acc
  defp prepend_item(%Row{} = row, acc), do: [row_item(row) | acc]

  defp pinned_separator, do: {@pinned_id, {:system, "── pinned ──", :info}, nil}

  defp hidden_separator(cut),
    do: {@hidden_id, {:system, "── #{cut} earlier messages hidden ──", :info}, nil}
end
