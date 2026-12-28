defmodule MingaEditor.State.RenderCorrelationLaws do
  # Lynx invokes Lake in an external process to check each group of laws.
  use ExUnit.Case, async: false
  use Lynx.Case

  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.State.RenderCorrelation

  @moduletag timeout: 120_000

  laws "receipts and viewport observations require current render and document revisions" do
    law(
      intervening_intent_fences_receipt(),
      expects: receipt_classification() === {:stale, :superseded_intent},
      proof: ~LEAN"rfl"
    )

    law(
      ahead_of_intent_fences_receipt(),
      expects: ahead_of_intent_receipt_classification() === {:stale, :ahead_of_intent},
      proof: ~LEAN"rfl"
    )

    law(
      intervening_buffer_sequence_fences(),
      expects: SessionState.observation_sequence_classification(3, 2) === :stale,
      proof: ~LEAN"rfl"
    )

    law(
      observation_at_current_sequence_is_fresh(),
      expects: SessionState.observation_sequence_classification(3, 3) === :fresh,
      proof: ~LEAN"rfl"
    )

    law(
      observation_ahead_of_current_sequence_is_stale(),
      expects: SessionState.observation_sequence_classification(3, 4) === :stale,
      proof: ~LEAN"rfl"
    )
  end

  @spec receipt_classification() ::
          {:fresh, non_neg_integer()} | {:stale, RenderCorrelation.freshness_reason()}
  def receipt_classification do
    correlation = RenderCorrelation.new()
    {correlation, old_revision} = RenderCorrelation.submit(correlation)
    {correlation, _new_revision} = RenderCorrelation.submit(correlation)
    RenderCorrelation.classify_receipt(correlation, old_revision, 100)
  end

  @spec ahead_of_intent_receipt_classification() ::
          {:fresh, non_neg_integer()} | {:stale, RenderCorrelation.freshness_reason()}
  def ahead_of_intent_receipt_classification do
    correlation = RenderCorrelation.new()
    {correlation, revision} = RenderCorrelation.submit(correlation)
    RenderCorrelation.classify_receipt(correlation, revision + 1, 100)
  end
end
