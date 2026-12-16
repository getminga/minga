defmodule MingaEditor.Renderer.EditHistory do
  @moduledoc """
  The recent edits of one buffer, by change sequence, as the renderer consumed them from the buffer's change log.

  A frame can be built from text the buffer reached at sequence `to` while the buffer's highlight has only followed the edits up to `from`. `between/3` returns exactly the edits in `(from, to]`, so the frame can paint from the highlight projected through them (`MingaEditor.UI.Highlight.following/3`). The history knows every edit after its `from` and up to its `to`; an older or newer range is unavailable.

  Each consumed observation carries the buffer's change sequence after its deltas, and the change log numbers its deltas one after another, so the deltas of one observation end at that sequence. A `:reset_required` observation, or one that does not continue the last, starts the history again.
  """

  alias Minga.Buffer.ChangeLog
  alias Minga.Buffer.EditDelta
  alias Minga.Buffer.RendererConsume

  # Enough for any delay between a frame and the buffer events the highlight follows, without holding a long
  # session's edits.
  @max_edits 256

  @enforce_keys [:from, :to, :edits]
  defstruct @enforce_keys

  @typedoc "Every edit in `(from, to]`, newest first, each with its sequence."
  @type entry :: {ChangeLog.sequence(), ChangeLog.bounded_delta()}

  @type t :: %__MODULE__{
          from: ChangeLog.sequence(),
          to: ChangeLog.sequence(),
          edits: [entry()]
        }

  @doc "Returns a history that knows the edits after `sequence`, none yet."
  @spec new(ChangeLog.sequence()) :: t()
  def new(sequence) when is_integer(sequence) and sequence >= 0,
    do: %__MODULE__{from: sequence, to: sequence, edits: []}

  @doc "Records one renderer observation of the buffer. With no history yet, starts one."
  @spec record(t() | nil, RendererConsume.t()) :: t()
  def record(history, %RendererConsume{changes: {:ok, _}, bounded_deltas: deltas} = consumed) do
    first = consumed.change_sequence - length(deltas)

    case history do
      %__MODULE__{to: ^first} -> append(history, first, deltas)
      _ -> append(new(first), first, deltas)
    end
  end

  def record(_history, %RendererConsume{} = consumed), do: new(consumed.change_sequence)

  @doc "Returns the edits after sequence `from` up to and including `to`, in edit order, or `:unavailable`."
  @spec between(t() | nil, ChangeLog.sequence(), ChangeLog.sequence()) ::
          {:ok, [EditDelta.t()]} | :unavailable
  def between(%__MODULE__{} = history, from, to)
      when from >= history.from and to <= history.to and from <= to do
    edits =
      Enum.reduce(history.edits, [], fn {sequence, {delta, _, _, _}}, acc ->
        if sequence > from and sequence <= to, do: [delta | acc], else: acc
      end)

    {:ok, edits}
  end

  def between(_history, _from, _to), do: :unavailable

  @doc "Returns edits with bounds and sources after `from` up to `to`, in edit order, or `:unavailable`."
  @spec bounded_between(t() | nil, ChangeLog.sequence(), ChangeLog.sequence()) ::
          {:ok, [ChangeLog.bounded_delta()]} | :unavailable
  def bounded_between(%__MODULE__{} = history, from, to)
      when from >= history.from and to <= history.to and from <= to do
    edits =
      Enum.reduce(history.edits, [], fn {sequence, edit}, acc ->
        if sequence > from and sequence <= to, do: [edit | acc], else: acc
      end)

    {:ok, edits}
  end

  def bounded_between(_history, _from, _to), do: :unavailable

  @spec append(t(), ChangeLog.sequence(), [ChangeLog.bounded_delta()]) :: t()
  defp append(%__MODULE__{} = history, first, bounded_deltas) do
    {edits, to} =
      Enum.reduce(bounded_deltas, {history.edits, first}, fn edit, {edits, sequence} ->
        {[{sequence + 1, edit} | edits], sequence + 1}
      end)

    case Enum.split(edits, @max_edits) do
      {kept, []} -> %{history | edits: kept, to: to}
      {kept, _dropped} -> %{history | edits: kept, to: to, from: to - @max_edits}
    end
  end
end
