defmodule MingaEditor.Renderer.RejectionState do
  @moduledoc "Terminal frontend failure and one-shot adapted-retry evidence."

  alias MingaEditor.Frontend.ResourcePolicy
  alias MingaEditor.RenderPipeline.Intent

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

  defstruct terminal: nil, adaptation: nil

  @type t :: %__MODULE__{
          terminal: terminal() | nil,
          adaptation: adaptation() | nil
        }

  @doc "Returns empty rejection state."
  @spec new() :: t()
  def new, do: %__MODULE__{}

  @doc "Records a terminal failure while retaining the rejected semantic intent."
  @spec terminal(
          t(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          atom(),
          Intent.t(),
          Intent.t() | nil
        ) :: t()
  def terminal(
        %__MODULE__{} = state,
        generation,
        frame_seq,
        last_good,
        reason,
        intent,
        origin_intent \\ nil
      ) do
    %{
      state
      | terminal: %{
          generation: generation,
          frame_seq: frame_seq,
          last_good_frame_seq: last_good,
          reason: reason,
          intent: Intent.semantic_identity(intent),
          origin_intent: origin_intent && Intent.semantic_identity(origin_intent)
        },
        adaptation: nil
    }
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

  @doc "Clears any pending adaptation when a newer intent supersedes the in-flight frame."
  @spec clear_adaptation(t()) :: t()
  def clear_adaptation(%__MODULE__{} = state), do: %{state | adaptation: nil}

  @doc "Clears terminal visibility and adaptation evidence after a material state change."
  @spec clear(t()) :: t()
  def clear(%__MODULE__{}), do: new()

  @doc "Returns whether an intent matches the semantic intent or origin intent that failed terminally."
  @spec blocks?(t(), Intent.t()) :: boolean()
  def blocks?(%__MODULE__{terminal: nil}, %Intent{}), do: false

  def blocks?(%__MODULE__{terminal: terminal}, %Intent{} = intent),
    do: matches_terminal?(terminal, Intent.semantic_identity(intent))

  @spec matches_terminal?(terminal(), Intent.t()) :: boolean()
  defp matches_terminal?(%{intent: intent}, intent), do: true
  defp matches_terminal?(%{origin_intent: %Intent{} = intent}, intent), do: true
  defp matches_terminal?(_terminal, _intent), do: false
end
