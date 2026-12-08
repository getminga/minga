defmodule Minga.RenderModel.Window.Gutter.Authorship do
  @moduledoc "Compact authored regions for one gutter, qualified by the observed buffer revision."

  alias Minga.Buffer.EditDelta
  alias Minga.Buffer.RendererConsume
  alias Minga.Buffer.ReviewDamage
  alias Minga.RenderModel.Window.Gutter.AuthorshipIndex

  @enforce_keys [:revision, :lease, :ranges, :coverage, :index]
  defstruct @enforce_keys ++ [change: nil, unit_labels: %{}]

  @type unit_labels :: %{pos_integer() => String.t()}
  @type labels_update :: :retain | {:replace, unit_labels()}

  @type t :: %__MODULE__{
          revision: pos_integer(),
          lease: RendererConsume.review_lease(),
          ranges: [RendererConsume.line_range()],
          coverage: :resident | :windowed,
          index: AuthorshipIndex.t(),
          change: {pos_integer(), [region()], [region()]} | nil,
          unit_labels: unit_labels()
        }

  @type region :: RendererConsume.review_region()
  @type update ::
          :absent
          | {:snapshot, pos_integer(), [region()], unit_labels()}
          | {:retain, pos_integer()}
          | {:patch, pos_integer(), pos_integer(), [region()], [region()], labels_update()}

  @doc "Seeds a gutter projection from one exact buffer observation."
  @spec new(
          pos_integer(),
          RendererConsume.review_lease(),
          [RendererConsume.line_range()],
          [region()],
          :resident | :windowed
        ) :: t()
  def new(revision, lease, ranges, regions, coverage) do
    from_index(revision, lease, ranges, AuthorshipIndex.new(regions), coverage)
  end

  @doc "Shares the renderer's immutable source root for a resident projection."
  @spec from_index(
          pos_integer(),
          RendererConsume.review_lease(),
          [RendererConsume.line_range()],
          AuthorshipIndex.t(),
          :resident | :windowed
        ) :: t()
  def from_index(revision, lease, ranges, index, coverage) do
    %__MODULE__{
      revision: revision,
      lease: lease,
      ranges: ranges,
      coverage: coverage,
      index: index
    }
  end

  @doc "Compares a repaired resident root with the last accepted window credit."
  @spec patch(
          t(),
          {pos_integer(), RendererConsume.review_lease(), [RendererConsume.line_range()]},
          [RendererConsume.line_range()],
          AuthorshipIndex.t(),
          [EditDelta.t()]
        ) :: t()
  def patch(%__MODULE__{} = previous, {revision, lease, ranges}, damage, index, deltas) do
    first_shift =
      Enum.reduce(deltas, nil, fn
        %EditDelta{
          start_position: {start, _},
          old_end_position: {old, _},
          new_end_position: {new, _}
        },
        first
        when old != new ->
          affected = max(0, start - 1)
          if first, do: min(first, affected), else: affected

        _delta, first ->
          first
      end)

    wire_ranges = wire_damage(damage, first_shift, previous.ranges, ranges)
    old = AuthorshipIndex.overlapping(previous.index, wire_ranges)
    new = AuthorshipIndex.overlapping(index, wire_ranges)

    removed = old |> MapSet.difference(new) |> Enum.sort()
    added = new |> MapSet.difference(old) |> Enum.sort()

    if removed == [] and added == [] and lease == previous.lease do
      %{previous | ranges: ranges, index: index}
    else
      %{
        previous
        | revision: revision,
          lease: lease,
          ranges: ranges,
          index: index,
          change: {previous.revision, added, removed}
      }
    end
  end

  @spec wire_damage(
          [RendererConsume.line_range()],
          non_neg_integer() | nil,
          [RendererConsume.line_range()],
          [RendererConsume.line_range()]
        ) :: [RendererConsume.line_range()]
  defp wire_damage(damage, nil, _old, _new), do: damage

  defp wire_damage(damage, first, [{0, old_last}], [{0, new_last}]),
    do: ReviewDamage.merge_ranges(damage, [{first, max(old_last, new_last)}])

  @doc "Reads cached regions touching the requested source lines without walking the whole index."
  @spec overlapping(t(), [RendererConsume.line_range()]) :: [region()]
  def overlapping(%__MODULE__{index: index}, ranges),
    do: index |> AuthorshipIndex.overlapping(ranges) |> MapSet.to_list()

  @doc "Returns the current projected regions in source order for a snapshot."
  @spec regions(t()) :: [region()]
  def regions(%__MODULE__{index: index}), do: AuthorshipIndex.all(index)

  @doc "Attaches BEAM-computed per-unit twist goal labels, bumping the revision when labels change without a region diff."
  @spec with_unit_labels(t(), unit_labels(), pos_integer()) :: t()
  def with_unit_labels(%__MODULE__{unit_labels: labels} = authorship, labels, _revision),
    do: authorship

  def with_unit_labels(%__MODULE__{revision: revision} = authorship, unit_labels, revision),
    do: %{authorship | unit_labels: unit_labels}

  def with_unit_labels(%__MODULE__{revision: prev_revision} = authorship, unit_labels, revision) do
    %{
      authorship
      | revision: revision,
        change: {prev_revision, [], []},
        unit_labels: unit_labels
    }
  end

  @doc "Builds the exact change to apply against the previous committed authored gutter."
  @spec update(t() | nil, t() | nil) :: update()
  def update(_previous, nil), do: :absent

  def update(nil, %__MODULE__{revision: revision, unit_labels: unit_labels} = current),
    do: {:snapshot, revision, regions(current), unit_labels}

  def update(
        %__MODULE__{revision: revision, unit_labels: unit_labels},
        %__MODULE__{revision: revision, unit_labels: unit_labels}
      ),
      do: {:retain, revision}

  def update(
        %__MODULE__{revision: base, lease: {buffer, _, _}, unit_labels: prev_labels},
        %__MODULE__{
          revision: revision,
          lease: {buffer, _, _},
          change: {base, added, removed},
          unit_labels: curr_labels
        }
      ) do
    labels_update = if prev_labels == curr_labels, do: :retain, else: {:replace, curr_labels}
    {:patch, base, revision, added, removed, labels_update}
  end

  def update(%__MODULE__{}, %__MODULE__{} = current), do: update(nil, current)
end
