defmodule MingaEditor.Renderer.RejectionState do
  @moduledoc "Terminal frontend failure and one-shot adapted-retry evidence."

  alias Minga.Buffer
  alias Minga.Buffer.RenderRevision
  alias Minga.Buffer.RenderSnapshot
  alias MingaEditor.Frontend.ResourcePolicy
  alias MingaEditor.RenderModel.UI.FileTreeBuilder
  alias MingaEditor.RenderPipeline.Intent
  alias MingaEditor.Renderer.AckLease
  alias MingaEditor.Renderer.RenderWindow
  alias MingaEditor.Renderer.WindowObservation

  @type terminal :: %{
          required(:generation) => non_neg_integer(),
          required(:frame_seq) => non_neg_integer(),
          required(:last_good_frame_seq) => non_neg_integer(),
          required(:reason) => atom(),
          required(:intent) => Intent.t(),
          optional(:origin_intent) => Intent.t() | nil
        }

  @type adaptation :: %{
          required(:generation) => non_neg_integer(),
          required(:frame_seq) => non_neg_integer(),
          required(:dimension) => ResourcePolicy.dimension(),
          required(:rejected_value) => pos_integer(),
          required(:adapted_value) => pos_integer(),
          required(:intent) => Intent.t()
        }

  defstruct terminal: nil, adaptation: nil, display_sources: [], file_tree_diagnostic_badges: nil

  @type t :: %__MODULE__{
          terminal: terminal() | nil,
          adaptation: adaptation() | nil,
          display_sources: [WindowObservation.display_source()],
          file_tree_diagnostic_badges: FileTreeBuilder.diagnostic_badges()
        }

  @doc "Returns empty rejection state."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "Records the rejected semantic intent, optional origin intent, and the buffer revisions rendered."
  @spec terminal(t(), AckLease.t(), non_neg_integer(), atom()) :: t()
  def terminal(%__MODULE__{} = state, %AckLease{} = lease, last_good, reason) do
    %{
      state
      | terminal: %{
          generation: lease.generation,
          frame_seq: lease.attempt.seq,
          last_good_frame_seq: last_good,
          reason: reason,
          intent: Intent.semantic_identity(lease.attempt.intent),
          origin_intent:
            lease.attempt.origin_intent && Intent.semantic_identity(lease.attempt.origin_intent)
        },
        adaptation: nil,
        display_sources: display_sources(lease.output.windows.map),
        file_tree_diagnostic_badges: lease.output.caches.file_tree_diagnostic_badges
    }
  end

  @spec display_sources(%{optional(RenderWindow.id()) => RenderWindow.t()}) ::
          [WindowObservation.display_source()]
  defp display_sources(windows) do
    Enum.reduce(windows, [], fn {_id, window}, sources ->
      case WindowObservation.display_source(window) do
        nil -> sources
        source -> [source | sources]
      end
    end)
  end

  @doc "Records producer-local evidence bound to one rejected transaction and adapted intent."
  @spec adapt(
          t(),
          non_neg_integer(),
          non_neg_integer(),
          ResourcePolicy.adaptation_descriptor(),
          Intent.t()
        ) :: t()
  def adapt(
        %__MODULE__{} = state,
        generation,
        frame_seq,
        %{dimension: dimension, rejected_value: rejected_value, adapted_value: adapted_value} =
          descriptor,
        intent
      )
      when dimension in [:frame_bytes, :frame_commands, :window_rows] and
             is_integer(rejected_value) and is_integer(adapted_value) and
             rejected_value > 0 and adapted_value > 0 and rejected_value != adapted_value do
    evidence =
      descriptor
      |> Map.merge(%{generation: generation, frame_seq: frame_seq, intent: intent})

    %{state | adaptation: evidence}
  end

  @doc "Clears terminal visibility and adaptation evidence after publication or a new connection."
  @spec clear(t()) :: t()
  def clear(%__MODULE__{}), do: new()

  @doc "Retires one-shot adaptation evidence without reopening a terminal render."
  @spec clear_adaptation(t()) :: t()
  def clear_adaptation(%__MODULE__{} = state), do: %{state | adaptation: nil}

  @doc "Returns whether an intent would repeat the material render or origin intent that failed terminally."
  @spec blocks?(t(), Intent.t()) :: boolean()
  def blocks?(%__MODULE__{terminal: nil}, %Intent{}), do: false

  def blocks?(%__MODULE__{terminal: terminal} = state, %Intent{} = intent) do
    # Editor's version hints can predate an edit. Non-text buffer inputs can
    # change without advancing the text sequence at all.
    matches_terminal?(terminal, intent) and
      FileTreeBuilder.diagnostic_badges_unchanged?(state.file_tree_diagnostic_badges) and
      Enum.all?(state.display_sources, &unchanged_buffer?/1)
  end

  @spec matches_terminal?(terminal(), Intent.t()) :: boolean()
  defp matches_terminal?(%{intent: rejected, origin_intent: %Intent{} = origin}, intent),
    do: Intent.same_material?(rejected, intent) or Intent.same_material?(origin, intent)

  defp matches_terminal?(%{intent: rejected}, intent),
    do: Intent.same_material?(rejected, intent)

  @spec unchanged_buffer?(WindowObservation.display_source()) :: boolean()
  defp unchanged_buffer?({buffer, handle, sequence, inputs}) do
    case RenderRevision.read(handle, buffer) do
      {:ok, ^sequence} ->
        current = Buffer.render_snapshot(buffer, 0, 0)
        current.change_sequence == sequence and RenderSnapshot.same_display?(inputs, current)

      {:ok, _edited} ->
        false

      :unavailable ->
        true
    end
  catch
    # A buffer can close between the nonblocking sequence read and the metadata call.
    :exit, {_reason, {GenServer, :call, [^buffer, {:render_snapshot, 0, 0}, _timeout]}} -> true
  end
end
