defmodule MingaAgent.CostCalculatorTest do
  # Replaces the dependency's global persistent_term catalog to exercise cold and indexed reads.
  use ExUnit.Case, async: false

  alias MingaAgent.CostCalculator
  alias MingaAgent.TurnUsage

  setup do
    saved = LLMDB.Catalog.get()

    on_exit(fn ->
      if saved, do: :persistent_term.put(:llm_db_store, saved), else: LLMDB.Catalog.clear!()
    end)

    # Only the exact index is available: pricing must not enumerate providers/models.
    LLMDB.Catalog.put!(
      %{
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
      },
      []
    )

    :ok
  end

  test "cold pricing returns zero without loading the catalog" do
    LLMDB.Catalog.clear!()
    skip_load = Application.fetch_env(:llm_db, :skip_packaged_load)
    Application.put_env(:llm_db, :skip_packaged_load, false)

    on_exit(fn ->
      case skip_load do
        {:ok, value} -> Application.put_env(:llm_db, :skip_packaged_load, value)
        :error -> Application.delete_env(:llm_db, :skip_packaged_load)
      end
    end)

    usage = %TurnUsage{input: 1_000_000, output: 500_000}
    assert CostCalculator.calculate_cost(usage, "shared-model", "anthropic") == 0.0
    assert CostCalculator.ensure_cost(usage, "shared-model", "anthropic").cost == 0.0
    assert LLMDB.epoch() == 0
    assert LLMDB.snapshot() == nil
  end

  test "preserves supplied nonzero cost even with a cold catalog" do
    LLMDB.Catalog.clear!()

    for cost <- [0.05, -0.05] do
      usage = %TurnUsage{input: 1000, output: 500, cost: cost}
      assert CostCalculator.ensure_cost(usage, "shared-model", "anthropic") == usage
    end

    assert LLMDB.epoch() == 0
  end

  test "calculates all four rates and fills zero supplied cost" do
    usage = %TurnUsage{
      input: 1_000_000,
      output: 500_000,
      cache_read: 1_000_000,
      cache_write: 1_000_000
    }

    assert CostCalculator.calculate_cost(usage, "shared-model", "anthropic") == 14.55
    assert CostCalculator.ensure_cost(usage, "shared-model", "anthropic").cost == 14.55
  end

  test "same bare ID uses only the exact provider's rates" do
    usage = %TurnUsage{input: 1_000_000, output: 500_000}

    assert CostCalculator.calculate_cost(usage, "shared-model", "anthropic") == 10.5
    assert CostCalculator.calculate_cost(usage, "shared-model", "openai") == 2.0
    assert CostCalculator.calculate_cost(usage, "shared-model", "Anthropic") == 0.0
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
      assert CostCalculator.calculate_cost(usage, id, provider) == 0.0
    end
  end

  test "bare IDs are not parsed or normalized" do
    usage = %TurnUsage{input: 1_000_000}
    assert CostCalculator.calculate_cost(usage, "vendor/model:version@date", "anthropic") == 7.0
  end

  test "missing and nonnumeric rates contribute zero" do
    usage = %TurnUsage{
      input: 1_000_000,
      output: 1_000_000,
      cache_read: 1_000_000,
      cache_write: 1_000_000
    }

    assert CostCalculator.calculate_cost(usage, "partial", "anthropic") == 2.0
  end

  test "rounds the combined cost to six decimal places" do
    usage = %TurnUsage{input: 1, output: 1, cache_read: 1, cache_write: 1}
    assert CostCalculator.calculate_cost(usage, "shared-model", "anthropic") == 0.000022
  end
end
