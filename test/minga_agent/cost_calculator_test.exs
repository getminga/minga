defmodule MingaAgent.CostCalculatorTest do
  # Peer nodes spawn real OS processes; keep them out of the async test queue.
  use Minga.Test.DistributedCase, async: false

  alias MingaAgent.CostCalculator
  alias MingaAgent.TurnUsage

  @moduletag timeout: 60_000

  setup context do
    name = :"minga_cost_#{System.unique_integer([:positive])}@127.0.0.1"
    {:ok, peer} = start_peer_node(name)
    on_exit(fn -> stop_peer_node(peer) end)

    # Enable lazy loading in the child so cold tests catch accidental loading APIs.
    :ok = :erpc.call(peer.node, Application, :put_env, [:llm_db, :skip_packaged_load, false])
    assert :erpc.call(peer.node, LLMDB, :snapshot, []) == nil
    assert :erpc.call(peer.node, LLMDB, :epoch, []) == 0

    unless context[:cold] do
      # Only the exact index is available: pricing must not enumerate providers/models.
      catalog = %{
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

      :ok = :erpc.call(peer.node, LLMDB.Catalog, :put!, [catalog, []])
    end

    {:ok, node: peer.node}
  end

  @tag :cold
  test "cold pricing returns zero without loading the catalog", %{node: node} do
    usage = %TurnUsage{input: 1_000_000, output: 500_000}
    assert calculate_cost(node, usage, "shared-model", "anthropic") == 0.0
    assert ensure_cost(node, usage, "shared-model", "anthropic").cost == 0.0
    assert :erpc.call(node, LLMDB, :epoch, []) == 0
    assert :erpc.call(node, LLMDB, :snapshot, []) == nil
  end

  @tag :cold
  test "preserves supplied nonzero cost even with a cold catalog", %{node: node} do
    for cost <- [0.05, -0.05] do
      usage = %TurnUsage{input: 1000, output: 500, cost: cost}
      assert ensure_cost(node, usage, "shared-model", "anthropic") == usage
    end

    assert :erpc.call(node, LLMDB, :epoch, []) == 0
    assert :erpc.call(node, LLMDB, :snapshot, []) == nil
  end

  test "calculates all four rates and fills zero supplied cost", %{node: node} do
    usage = %TurnUsage{
      input: 1_000_000,
      output: 500_000,
      cache_read: 1_000_000,
      cache_write: 1_000_000
    }

    assert calculate_cost(node, usage, "shared-model", "anthropic") == 14.55
    assert ensure_cost(node, usage, "shared-model", "anthropic").cost == 14.55
  end

  test "same bare ID uses only the exact provider's rates", %{node: node} do
    usage = %TurnUsage{input: 1_000_000, output: 500_000}

    assert calculate_cost(node, usage, "shared-model", "anthropic") == 10.5
    assert calculate_cost(node, usage, "shared-model", "openai") == 2.0
    assert calculate_cost(node, usage, "shared-model", "Anthropic") == 0.0
  end

  test "unknown models, providers, aliases and unavailable prices return zero", %{node: node} do
    usage = %TurnUsage{input: 1_000_000, output: 500_000}

    for {provider, id} <- [
          {"anthropic", "unknown"},
          {"unknown-pricing-provider-4235", "shared-model"},
          {"anthropic", "unpriced"},
          {"anthropic", "alias"},
          {"anthropic", "anthropic:shared-model"}
        ] do
      assert calculate_cost(node, usage, id, provider) == 0.0
    end
  end

  test "bare IDs are not parsed or normalized", %{node: node} do
    usage = %TurnUsage{input: 1_000_000}
    assert calculate_cost(node, usage, "vendor/model:version@date", "anthropic") == 7.0
  end

  test "missing and nonnumeric rates contribute zero", %{node: node} do
    usage = %TurnUsage{
      input: 1_000_000,
      output: 1_000_000,
      cache_read: 1_000_000,
      cache_write: 1_000_000
    }

    assert calculate_cost(node, usage, "partial", "anthropic") == 2.0
  end

  test "rounds the combined cost to six decimal places", %{node: node} do
    usage = %TurnUsage{input: 1, output: 1, cache_read: 1, cache_write: 1}
    assert calculate_cost(node, usage, "shared-model", "anthropic") == 0.000022
  end

  @spec calculate_cost(node(), TurnUsage.t(), String.t(), String.t()) :: float()
  defp calculate_cost(node, usage, model_id, provider) do
    :erpc.call(node, CostCalculator, :calculate_cost, [usage, model_id, provider])
  end

  @spec ensure_cost(node(), TurnUsage.t(), String.t(), String.t()) :: TurnUsage.t()
  defp ensure_cost(node, usage, model_id, provider) do
    :erpc.call(node, CostCalculator, :ensure_cost, [usage, model_id, provider])
  end
end
