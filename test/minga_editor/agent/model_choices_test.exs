defmodule MingaEditor.Agent.ModelChoicesTest do
  use ExUnit.Case, async: true

  alias MingaAgent.ModelCandidate
  alias MingaAgent.Test.ModelSelectionFixture
  alias MingaEditor.Agent.ModelChoices

  @none %{overrides: %{}, default: nil, in_use: nil}

  defp candidate(opts, current \\ false) do
    %ModelCandidate{
      selection: ModelSelectionFixture.selection(opts),
      favorite: false,
      current: current
    }
  end

  test "the pill reads the model's short name and the level it runs at" do
    assert ModelChoices.pill_label("Claude Sonnet 5", "low") == "Sonnet 5 · Low"
    assert ModelChoices.pill_label("GPT-5", "xhigh") == "GPT-5 · XHigh"
    assert ModelChoices.pill_label("Apple Foundation", nil) == "Apple Foundation"
    assert ModelChoices.short_name("Claude") == "Claude"
  end

  test "each model is grouped by provider and offers the levels it supports" do
    sonnet =
      candidate(
        model_provider: "anthropic",
        model_id: "sonnet",
        display_name: "Claude Sonnet 5",
        reasoning: %{effort: "medium", options: ["off", "low", "medium", "high"]}
      )

    codex = candidate(request_provider: :openai_codex, model_id: "gpt-5", display_name: "GPT-5")

    [sonnet_choice, codex_choice] = ModelChoices.choices([sonnet, codex], @none)

    assert sonnet_choice.provider == "openai API"
    assert codex_choice.provider == "ChatGPT"
    assert Enum.map(sonnet_choice.levels, & &1.label) == ["Off", "Low", "Medium", "High"]
    assert ModelChoices.choose_level?(sonnet_choice)
    assert ModelChoices.levels_title(sonnet_choice) == "Thinking · Claude Sonnet 5 on openai API"
  end

  test "a model would use its remembered level, then the default, then the level in use, within what it supports" do
    opts = [
      model_provider: "anthropic",
      model_id: "sonnet",
      display_name: "Claude Sonnet 5",
      reasoning: %{effort: "medium", options: ["low", "medium", "high"]}
    ]

    level = fn remembered -> ModelChoices.choice(candidate(opts), remembered).level end

    assert level.(%{@none | overrides: %{"anthropic/sonnet" => "high"}, default: "low"}) == "high"
    assert level.(%{@none | default: "low", in_use: "high"}) == "low"
    assert level.(%{@none | in_use: "high"}) == "high"
    # A level the model lacks moves to the nearest one it has, upward first.
    assert level.(%{@none | default: "off"}) == "low"

    chosen = ModelChoices.choice(candidate(opts), %{@none | default: "low"})
    assert [%{level: "low", chosen?: true}] = Enum.filter(chosen.levels, & &1.chosen?)
  end

  test "the model in use shows the level it runs at" do
    opts = [reasoning: %{effort: "medium", options: ["low", "medium", "high"]}]

    assert ModelChoices.choice(candidate(opts, true), %{@none | in_use: "high"}).level == "high"
    assert ModelChoices.choice(candidate(opts, true), @none).level == "medium"
  end

  test "a model with one level switches without asking" do
    fixed = ModelChoices.choice(candidate(reasoning: %{effort: "high", options: ["high"]}), @none)

    refute ModelChoices.choose_level?(fixed)
    assert fixed.level == "high"
  end
end
