defmodule MingaAgent.CostCalculatorTest do
  use ExUnit.Case, async: true

  alias MingaAgent.CostCalculator
  alias MingaAgent.TurnUsage

  @catalog %{
    models_by_key: %{
      {:anthropic, "shared-model"} => %{
        cost: %{input: 3, output: 15, cache_read: 0.3, cache_write: 3.75}
      },
      {:openai, "shared-model"} => %{cost: %{input: 1, output: 2}},
      {:anthropic, "unpriced"} => %{cost: nil},
      {:anthropic, "partial"} => %{cost: %{input: 2, output: nil, cache_read: "unknown"}},
      {:anthropic, "vendor/model:version@date"} => %{cost: %{input: 7}}
    },
    aliases_by_key: %{{:anthropic, "alias"} => "shared-model"}
  }

  test "nil snapshot returns zero without requiring a loaded catalog" do
    usage = %TurnUsage{input: 1_000_000, output: 500_000}
    assert CostCalculator.calculate_cost(usage, "shared-model", "anthropic", nil) == 0.0
    assert CostCalculator.ensure_cost(usage, "shared-model", "anthropic", nil).cost == 0.0
  end

  test "preserves supplied nonzero cost even with a nil snapshot" do
    for cost <- [0.05, -0.05] do
      usage = %TurnUsage{input: 1000, output: 500, cost: cost}
      assert CostCalculator.ensure_cost(usage, "shared-model", "anthropic", nil) == usage
    end
  end

  test "calculates all four rates and fills zero supplied cost" do
    usage = %TurnUsage{
      input: 1_000_000,
      output: 500_000,
      cache_read: 1_000_000,
      cache_write: 1_000_000
    }

    assert CostCalculator.calculate_cost(usage, "shared-model", "anthropic", @catalog) == 14.55
    assert CostCalculator.ensure_cost(usage, "shared-model", "anthropic", @catalog).cost == 14.55
  end

  test "same bare ID uses only the exact provider's rates" do
    usage = %TurnUsage{input: 1_000_000, output: 500_000}

    assert CostCalculator.calculate_cost(usage, "shared-model", "anthropic", @catalog) == 10.5
    assert CostCalculator.calculate_cost(usage, "shared-model", "openai", @catalog) == 2.0
    assert CostCalculator.calculate_cost(usage, "shared-model", "Anthropic", @catalog) == 0.0
  end

  test "unknown models, providers, aliases and unavailable prices return zero" do
    usage = %TurnUsage{input: 1_000_000, output: 500_000}

    for {provider, id} <- [
          {"anthropic", "unknown"},
          {"unknown-pricing-provider-4235", "shared-model"},
          {"anthropic", "unpriced"},
          {"anthropic", "alias"},
          {"anthropic", "anthropic:shared-model"}
        ] do
      assert CostCalculator.calculate_cost(usage, id, provider, @catalog) == 0.0
    end
  end

  test "bare IDs are not parsed or normalized" do
    usage = %TurnUsage{input: 1_000_000}

    assert CostCalculator.calculate_cost(
             usage,
             "vendor/model:version@date",
             "anthropic",
             @catalog
           ) ==
             7.0
  end

  test "missing and nonnumeric rates contribute zero" do
    usage = %TurnUsage{
      input: 1_000_000,
      output: 1_000_000,
      cache_read: 1_000_000,
      cache_write: 1_000_000
    }

    assert CostCalculator.calculate_cost(usage, "partial", "anthropic", @catalog) == 2.0
  end

  test "rounds the combined cost to six decimal places" do
    usage = %TurnUsage{input: 1, output: 1, cache_read: 1, cache_write: 1}
    assert CostCalculator.calculate_cost(usage, "shared-model", "anthropic", @catalog) == 0.000022
  end

  test "ensure_cost/4 preserves reported zero cost and tags estimated vs unknown provenance" do
    reported_zero =
      TurnUsage.new(1_000, 500, 0, 0, 0.0,
        tokens_provenance: :reported,
        cost_provenance: :reported
      )

    assert CostCalculator.ensure_cost(reported_zero, "shared-model", "anthropic", @catalog) ==
             reported_zero

    unknown_tokens =
      TurnUsage.new(0, 0, 0, 0, 0.0,
        tokens_provenance: :unknown,
        cost_provenance: :unknown
      )

    assert CostCalculator.ensure_cost(unknown_tokens, "shared-model", "anthropic", @catalog).cost_provenance ==
             :unknown

    priced =
      TurnUsage.new(1_000_000, 500_000, 1_000_000, 1_000_000, 0.0,
        tokens_provenance: :reported,
        cost_provenance: :unknown
      )

    ensured = CostCalculator.ensure_cost(priced, "shared-model", "anthropic", @catalog)
    assert ensured.cost == 14.55
    assert ensured.cost_provenance == :estimated

    missing = CostCalculator.ensure_cost(priced, "unpriced", "anthropic", @catalog)
    assert missing.cost == 0.0
    assert missing.cost_provenance == :unknown

    partial = CostCalculator.ensure_cost(priced, "partial", "anthropic", @catalog)
    assert partial.cost == 0.0
    assert partial.cost_provenance == :unknown
  end
end
