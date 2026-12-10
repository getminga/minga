defmodule MingaEditor.Renderer.SourceAuthorship do
  @moduledoc "The renderer's current sparse authorship observation of one monitored buffer."

  alias Minga.Buffer.RendererConsume
  alias Minga.RenderModel.Window.Gutter.AuthorshipIndex

  @enforce_keys [:lease, :sequence, :index]
  defstruct List.insert_at(@enforce_keys, -1, {:unit_tasks, %{}})

  @type t :: %__MODULE__{
          lease: RendererConsume.review_lease(),
          sequence: Minga.Buffer.ChangeLog.sequence(),
          index: AuthorshipIndex.t(),
          unit_tasks: %{pos_integer() => String.t()}
        }

  @spec base(t() | nil) :: RendererConsume.review_base()
  def base(nil), do: :none
  def base(%__MODULE__{lease: lease, sequence: sequence}), do: {lease, sequence}

  @spec install(t() | nil, RendererConsume.t()) :: t() | nil
  def install(_previous, %RendererConsume{review_observation: :unavailable}), do: nil

  def install(previous, %RendererConsume{review_observation: :retain} = source) do
    case {previous, source.review_unit_tasks} do
      {nil, _} -> nil
      {%__MODULE__{}, :retain} -> previous
      {%__MODULE__{}, tasks} when is_map(tasks) -> %{previous | unit_tasks: tasks}
    end
  end

  def install(_previous, %RendererConsume{review_observation: {:snapshot, regions}} = source) do
    unit_tasks = if is_map(source.review_unit_tasks), do: source.review_unit_tasks, else: %{}

    %__MODULE__{
      lease: source.review_lease,
      sequence: source.change_sequence,
      index: AuthorshipIndex.new(regions),
      unit_tasks: unit_tasks
    }
  end

  def install(
        %__MODULE__{lease: lease, sequence: sequence, index: index, unit_tasks: prev_tasks},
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

    unit_tasks =
      case source.review_unit_tasks do
        :retain -> prev_tasks
        tasks when is_map(tasks) -> tasks
      end

    %__MODULE__{
      lease: source.review_lease,
      sequence: source.change_sequence,
      index: index,
      unit_tasks: unit_tasks
    }
  end

  @spec overlapping(t(), [RendererConsume.line_range()]) :: [RendererConsume.review_region()]
  def overlapping(%__MODULE__{index: index}, ranges),
    do: index |> AuthorshipIndex.overlapping(ranges) |> MapSet.to_list()
end
