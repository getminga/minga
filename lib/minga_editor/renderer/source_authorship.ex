defmodule MingaEditor.Renderer.SourceAuthorship do
  @moduledoc "The renderer's current sparse authorship observation of one monitored buffer."

  alias Minga.Buffer.RendererConsume
  alias Minga.RenderModel.Window.Gutter.AuthorshipIndex

  @enforce_keys [:lease, :sequence, :index]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          lease: RendererConsume.review_lease(),
          sequence: Minga.Buffer.ChangeLog.sequence(),
          index: AuthorshipIndex.t()
        }

  @spec base(t() | nil) :: RendererConsume.review_base()
  def base(nil), do: :none
  def base(%__MODULE__{lease: lease, sequence: sequence}), do: {lease, sequence}

  @spec install(t() | nil, RendererConsume.t()) :: t() | nil
  def install(_previous, %RendererConsume{review_observation: :unavailable}), do: nil

  def install(previous, %RendererConsume{review_observation: :retain}), do: previous

  def install(_previous, %RendererConsume{review_observation: {:snapshot, regions}} = source) do
    %__MODULE__{
      lease: source.review_lease,
      sequence: source.change_sequence,
      index: AuthorshipIndex.new(regions)
    }
  end

  def install(
        %__MODULE__{lease: lease, sequence: sequence, index: index},
        %RendererConsume{
          review_observation: {:repair, {lease, sequence}, ranges, regions},
          changes: {:ok, deltas}
        } = source
      ) do
    {moved, _shift} = AuthorshipIndex.apply_deltas(index, deltas)
    touched = AuthorshipIndex.overlapping(moved, ranges)
    replacements = MapSet.new(regions)

    index =
      AuthorshipIndex.replace(
        moved,
        touched |> MapSet.difference(replacements) |> MapSet.to_list(),
        replacements |> MapSet.difference(touched) |> MapSet.to_list()
      )

    %__MODULE__{lease: source.review_lease, sequence: source.change_sequence, index: index}
  end

  @spec overlapping(t(), [RendererConsume.line_range()]) :: [RendererConsume.review_region()]
  def overlapping(%__MODULE__{index: index}, ranges),
    do: index |> AuthorshipIndex.overlapping(ranges) |> MapSet.to_list()
end
