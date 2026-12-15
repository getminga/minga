defmodule MingaEditor.Renderer.FrameAttempt do
  @moduledoc "Carries one renderer attempt identity across scheduling and recovery."
  alias MingaEditor.RenderPipeline.Intent

  @type variant :: :full | :adapted

  @enforce_keys [:intent, :seq, :pushed_at]
  defstruct [:intent, :seq, :pushed_at, variant: :full, origin_intent: nil]

  @type t :: %__MODULE__{
          intent: Intent.t(),
          seq: non_neg_integer(),
          pushed_at: integer(),
          variant: variant(),
          origin_intent: Intent.t() | nil
        }

  @spec new(Intent.t(), non_neg_integer(), integer()) :: t()
  def new(%Intent{} = intent, seq, pushed_at)
      when is_integer(seq) and seq >= 0 and is_integer(pushed_at) do
    %__MODULE__{
      intent: intent,
      seq: seq,
      pushed_at: pushed_at,
      variant: :full,
      origin_intent: nil
    }
  end

  @spec adapted(Intent.t(), non_neg_integer(), integer(), Intent.t()) :: t()
  def adapted(%Intent{} = intent, seq, pushed_at, %Intent{} = origin_intent)
      when is_integer(seq) and seq >= 0 and is_integer(pushed_at) do
    %__MODULE__{
      intent: intent,
      seq: seq,
      pushed_at: pushed_at,
      variant: :adapted,
      origin_intent: origin_intent
    }
  end

  @spec with_seq(t(), non_neg_integer()) :: t()
  def with_seq(%__MODULE__{} = attempt, seq) when is_integer(seq) and seq >= 0,
    do: %{attempt | seq: seq}

  @spec force_keyframe(t()) :: t()
  def force_keyframe(%__MODULE__{} = attempt),
    do: %{attempt | intent: Intent.force_keyframe(attempt.intent)}

  @spec latest(t() | nil, t()) :: t()
  def latest(%__MODULE__{seq: pending_seq} = pending, %__MODULE__{seq: fallback_seq})
      when pending_seq > fallback_seq,
      do: pending

  def latest(_pending, %__MODULE__{} = fallback), do: fallback
end
