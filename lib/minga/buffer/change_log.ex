defmodule Minga.Buffer.ChangeLog do
  @moduledoc """
  Ordered record of edit deltas that lets sync consumers catch up independently.

  The buffer process applies edits to the document immediately. This struct remembers the resulting `Minga.Buffer.EditDelta` values for systems that sync incrementally, such as highlighting or language tooling. Each consumer keeps its own cursor, so one consumer reading changes does not steal them from another consumer.

  This module is pure state. It does not broadcast events, adjust decorations, or know about GenServer calls.
  """

  alias Minga.Buffer.{CursorShift, EditDelta, EditSource, Position}

  @max_single_consumer_entries 1000
  @max_cursor_shifts 1000

  @type consumer :: atom()
  @type sequence :: non_neg_integer()
  @type entry :: {sequence(), bounded_delta()}
  @typedoc "One edit, its last-text-line bounds, and the source that made it."
  @type bounded_delta ::
          {EditDelta.t(), non_neg_integer() | nil, non_neg_integer() | nil, EditSource.t()}
  @type unseen_changes :: {:ok, [EditDelta.t()]} | :reset_required
  @type unseen_bounded_changes :: {:ok, [bounded_delta()]} | :reset_required
  @type sequence_changes ::
          {:ok, sequence(), [EditDelta.t()]} | {:reset_required, sequence()}
  @type sequence_bounded_changes ::
          {:ok, sequence(), [bounded_delta()]} | {:reset_required, sequence()}
  @typep scroll_splice :: {non_neg_integer(), non_neg_integer(), non_neg_integer()}

  @typep scroll_shift_entry ::
           {:splice, scroll_splice(), non_neg_integer() | nil, non_neg_integer() | nil}
           | {:clear, CursorShift.t(), non_neg_integer() | nil}

  @enforce_keys [:cursor_shifts, :scroll_shifts]
  defstruct sequence: 0,
            entries: [],
            consumer_cursors: %{},
            cursor_shifts: nil,
            cursor_floor: 0,
            scroll_shifts: nil,
            scroll_floor: 0

  @opaque t :: %__MODULE__{
            sequence: sequence(),
            entries: [entry()],
            consumer_cursors: %{consumer() => sequence()},
            cursor_shifts: :gb_trees.tree(sequence(), CursorShift.t()),
            cursor_floor: sequence(),
            scroll_shifts: :gb_trees.tree(sequence(), scroll_shift_entry()),
            scroll_floor: sequence()
          }

  @doc "Creates an empty change log."
  @spec new() :: t()
  def new, do: %__MODULE__{cursor_shifts: :gb_trees.empty(), scroll_shifts: :gb_trees.empty()}

  @doc "Records a new edit delta."
  @spec record_change(
          t(),
          EditDelta.t(),
          non_neg_integer() | nil,
          non_neg_integer() | nil,
          EditSource.t()
        ) :: t()
  def record_change(
        %__MODULE__{} = log,
        %EditDelta{} = delta,
        old_last \\ nil,
        new_last \\ nil,
        source \\ :user
      ) do
    log = append({delta, old_last, new_last, source}, log)
    %{log | entries: Enum.take(log.entries, @max_single_consumer_entries)}
  end

  @doc "Records edit deltas in application order, exactly as recording each in turn would, but trims retained entries once."
  @spec record_changes(t(), [EditDelta.t()]) :: t()
  def record_changes(%__MODULE__{} = log, deltas) when is_list(deltas) do
    log = Enum.reduce(deltas, log, &append({&1, nil, nil, :user}, &2))
    %{log | entries: Enum.take(log.entries, @max_single_consumer_entries)}
  end

  @doc "Records edit deltas from one source along with per-step last-text-line bounds."
  @spec record_changes_with_bounds(
          t(),
          [{EditDelta.t(), non_neg_integer() | nil, non_neg_integer() | nil}],
          EditSource.t()
        ) :: t()
  def record_changes_with_bounds(%__MODULE__{} = log, stepped_deltas, source)
      when is_list(stepped_deltas) do
    log =
      Enum.reduce(stepped_deltas, log, fn {delta, old_last, new_last}, log ->
        append({delta, old_last, new_last, source}, log)
      end)

    %{log | entries: Enum.take(log.entries, @max_single_consumer_entries)}
  end

  @spec append(bounded_delta(), t()) :: t()
  defp append({%EditDelta{} = delta, old_last, new_last, _source} = edit, log) do
    sequence = log.sequence + 1

    %{
      log
      | sequence: sequence,
        entries: [{sequence, edit} | log.entries]
    }
    |> remember_shift(CursorShift.from_delta(delta))
    |> maybe_remember_scroll_splice(EditDelta.shift_splice(delta), old_last, new_last)
  end

  @doc """
  Returns changes unseen by `consumer` in edit order and advances that consumer's cursor.

  Returns `:reset_required` when older retained entries were compacted before the consumer caught up. Callers must full-sync their downstream state in that case.
  """
  @spec take_unseen_changes(t(), consumer()) :: {unseen_changes(), t()}
  def take_unseen_changes(%__MODULE__{} = log, consumer) when is_atom(consumer) do
    {result, log} = take_unseen_bounded_changes(log, consumer)
    unwrapped = with {:ok, bounded} <- result, do: {:ok, Enum.map(bounded, &elem(&1, 0))}
    {unwrapped, log}
  end

  @doc """
  Returns bounded unseen changes (`{delta, old_last_text_line, new_last_text_line, source}`) for `consumer`
  in edit order and advances that consumer's cursor.
  """
  @spec take_unseen_bounded_changes(t(), consumer()) :: {unseen_bounded_changes(), t()}
  def take_unseen_bounded_changes(%__MODULE__{} = log, consumer) when is_atom(consumer) do
    cursor = Map.get(log.consumer_cursors, consumer, 0)
    result = unseen_changes(log, cursor)
    consumer_cursors = Map.put(log.consumer_cursors, consumer, log.sequence)
    log = %{log | consumer_cursors: consumer_cursors}

    {result, compact(log)}
  end

  @doc "Returns sequence-qualified changes without mutating or registering a consumer."
  @spec changes_since(t(), sequence()) :: sequence_changes()
  def changes_since(%__MODULE__{} = log, cursor) when is_integer(cursor) and cursor >= 0 do
    case unseen_changes(log, cursor) do
      {:ok, bounded} -> {:ok, log.sequence, Enum.map(bounded, &elem(&1, 0))}
      :reset_required -> {:reset_required, log.sequence}
    end
  end

  @doc "Returns sequence-qualified bounded changes without mutating or registering a consumer."
  @spec bounded_changes_since(t(), sequence()) :: sequence_bounded_changes()
  def bounded_changes_since(%__MODULE__{} = log, cursor)
      when is_integer(cursor) and cursor >= 0 do
    case unseen_changes(log, cursor) do
      {:ok, bounded} -> {:ok, log.sequence, bounded}
      :reset_required -> {:reset_required, log.sequence}
    end
  end

  @doc "Returns the first sequence still retained, or the next sequence when empty."
  @spec horizon(t()) :: sequence()
  def horizon(%__MODULE__{entries: [], sequence: sequence}), do: sequence + 1
  def horizon(%__MODULE__{entries: entries}), do: earliest_retained_sequence(entries)

  @doc "Returns the latest recorded sequence."
  @spec sequence(t()) :: sequence()
  def sequence(%__MODULE__{sequence: sequence}), do: sequence

  @doc "Resets text consumers and keeps only a known cursor shift across that reset, if supplied."
  @spec clear(t()) :: t()
  @spec clear(t(), CursorShift.t() | nil, non_neg_integer() | nil) :: t()
  def clear(%__MODULE__{} = log, shift \\ nil, new_last \\ nil) do
    log = %{log | sequence: log.sequence + 1, entries: [], consumer_cursors: %{}}

    case shift do
      nil ->
        %{
          log
          | cursor_shifts: :gb_trees.empty(),
            cursor_floor: log.sequence,
            scroll_shifts: :gb_trees.empty(),
            scroll_floor: log.sequence
        }

      %CursorShift{} ->
        log
        |> remember_shift(shift)
        |> remember_scroll_shift({:clear, shift, new_last})
    end
  end

  @doc "Carries a vertical scroll line from `from_sequence` through retained edits to the current sequence."
  @spec rebase_scroll_line(t(), non_neg_integer(), sequence()) ::
          {:ok, non_neg_integer()} | :stale
  def rebase_scroll_line(%__MODULE__{sequence: sequence}, line, from_sequence)
      when is_integer(line) and line >= 0 and from_sequence >= sequence,
      do: {:ok, line}

  def rebase_scroll_line(%__MODULE__{scroll_floor: floor}, _line, from_sequence)
      when from_sequence < floor,
      do: :stale

  def rebase_scroll_line(%__MODULE__{scroll_shifts: shifts}, line, from_sequence)
      when is_integer(line) and line >= 0 do
    {:ok, advance_scroll_line(:gb_trees.iterator_from(from_sequence + 1, shifts), line)}
  end

  @spec advance_scroll_line(
          :gb_trees.iter(sequence(), scroll_shift_entry()),
          non_neg_integer()
        ) :: non_neg_integer()
  defp advance_scroll_line(iterator, line) do
    case :gb_trees.next(iterator) do
      :none ->
        line

      {_sequence, {:splice, splice, old_last, new_last}, rest} ->
        advance_scroll_line(
          rest,
          EditDelta.shift_scroll_line_splice(line, splice, old_last, new_last)
        )

      {_sequence, {:clear, shift, new_last}, rest} ->
        shifted = elem(CursorShift.move(shift, {line, 0}), 0)
        bounded = if is_integer(new_last), do: min(shifted, new_last), else: shifted
        advance_scroll_line(rest, bounded)
    end
  end

  @spec maybe_remember_scroll_splice(
          t(),
          scroll_splice(),
          non_neg_integer() | nil,
          non_neg_integer() | nil
        ) :: t()
  defp maybe_remember_scroll_splice(log, {_rank, same, same}, old_last, new_last)
       when old_last == new_last or is_nil(old_last) or is_nil(new_last),
       do: log

  defp maybe_remember_scroll_splice(log, splice, old_last, new_last),
    do: remember_scroll_shift(log, {:splice, splice, old_last, new_last})

  @spec remember_scroll_shift(t(), scroll_shift_entry()) :: t()
  defp remember_scroll_shift(log, entry) do
    shifts = :gb_trees.insert(log.sequence, entry, log.scroll_shifts)

    if :gb_trees.size(shifts) > @max_cursor_shifts do
      {expired, _entry, retained} = :gb_trees.take_smallest(shifts)
      %{log | scroll_shifts: retained, scroll_floor: expired}
    else
      %{log | scroll_shifts: shifts}
    end
  end

  @doc "Carries a saved cursor through retained line shifts; an unknown span leaves it numeric."
  @spec restore_cursor(t(), Position.t(), sequence()) :: Position.t()
  def restore_cursor(%__MODULE__{cursor_floor: floor}, position, sequence) when sequence < floor,
    do: position

  def restore_cursor(%__MODULE__{cursor_shifts: shifts}, position, sequence),
    do: move_cursor(:gb_trees.iterator_from(sequence + 1, shifts), position)

  @spec move_cursor(:gb_trees.iter(sequence(), CursorShift.t()), Position.t()) :: Position.t()
  defp move_cursor(iterator, position) do
    case :gb_trees.next(iterator) do
      :none -> position
      {_sequence, shift, rest} -> move_cursor(rest, CursorShift.move(shift, position))
    end
  end

  @spec remember_shift(t(), CursorShift.t() | nil) :: t()
  defp remember_shift(log, nil), do: log

  defp remember_shift(log, %CursorShift{} = shift) do
    shifts = :gb_trees.insert(log.sequence, shift, log.cursor_shifts)

    if :gb_trees.size(shifts) > @max_cursor_shifts do
      {expired, _shift, retained} = :gb_trees.take_smallest(shifts)
      %{log | cursor_shifts: retained, cursor_floor: expired}
    else
      %{log | cursor_shifts: shifts}
    end
  end

  @doc false
  @spec retained_count(t()) :: non_neg_integer()
  def retained_count(%__MODULE__{} = log), do: length(log.entries)

  @spec unseen_changes(t(), sequence()) :: unseen_bounded_changes()
  defp unseen_changes(%__MODULE__{sequence: sequence}, cursor) when cursor >= sequence,
    do: {:ok, []}

  defp unseen_changes(%__MODULE__{entries: []}, _cursor), do: :reset_required

  defp unseen_changes(%__MODULE__{} = log, cursor) do
    earliest = earliest_retained_sequence(log.entries)

    if cursor + 1 < earliest do
      :reset_required
    else
      {:ok, changes_after(log.entries, cursor)}
    end
  end

  @spec changes_after([entry()], sequence()) :: [bounded_delta()]
  defp changes_after(entries, cursor) do
    Enum.reduce_while(entries, [], fn
      {sequence, edit}, acc when sequence > cursor -> {:cont, [edit | acc]}
      _entry, acc -> {:halt, acc}
    end)
  end

  @spec earliest_retained_sequence([entry()]) :: sequence()
  defp earliest_retained_sequence(entries), do: entries |> List.last() |> elem(0)

  @spec compact(t()) :: t()
  defp compact(%__MODULE__{consumer_cursors: cursors} = log) when map_size(cursors) >= 2 do
    min_cursor = cursors |> Map.values() |> Enum.min()

    retained =
      log.entries
      |> Enum.filter(fn {sequence, _edit} -> sequence > min_cursor end)
      |> Enum.take(@max_single_consumer_entries)

    %{log | entries: retained}
  end

  defp compact(%__MODULE__{} = log) do
    %{log | entries: Enum.take(log.entries, @max_single_consumer_entries)}
  end
end
