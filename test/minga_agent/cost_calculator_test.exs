defmodule MingaAgent.CostCalculatorTest do
  # Peer VMs spawn real OS processes; keep them out of the async test queue.
  use ExUnit.Case, async: false

  alias MingaAgent.CostCalculator
  alias MingaAgent.TurnUsage

  @moduletag timeout: 60_000

  setup context do
    {:ok, peer, :nonode@nohost} = :peer.start(%{connection: :standard_io})
    on_exit(fn -> :peer.stop(peer) end)
    :ok = :peer.call(peer, :code, :add_paths, [:code.get_path()])

    # Enable lazy loading in the child so cold tests catch accidental loading APIs.
    :ok = :peer.call(peer, Application, :put_env, [:llm_db, :skip_packaged_load, false])
    assert :peer.call(peer, LLMDB, :snapshot, []) == nil
    assert :peer.call(peer, LLMDB, :epoch, []) == 0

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

      :ok = :peer.call(peer, LLMDB.Catalog, :put!, [catalog, []])
    end

    {:ok, peer: peer}
  end

  @tag :cold
  test "cold pricing returns zero without loading the catalog", %{peer: peer} do
    usage = %TurnUsage{input: 1_000_000, output: 500_000}
    assert calculate_cost(peer, usage, "shared-model", "anthropic") == 0.0
    assert ensure_cost(peer, usage, "shared-model", "anthropic").cost == 0.0
    assert :peer.call(peer, LLMDB, :epoch, []) == 0
    assert :peer.call(peer, LLMDB, :snapshot, []) == nil
  end

  @tag :cold
  test "preserves supplied nonzero cost even with a cold catalog", %{peer: peer} do
    for cost <- [0.05, -0.05] do
      usage = %TurnUsage{input: 1000, output: 500, cost: cost}
      assert ensure_cost(peer, usage, "shared-model", "anthropic") == usage
    end

    assert :peer.call(peer, LLMDB, :epoch, []) == 0
    assert :peer.call(peer, LLMDB, :snapshot, []) == nil
  end

  test "calculates all four rates and fills zero supplied cost", %{peer: peer} do
    usage = %TurnUsage{
      input: 1_000_000,
      output: 500_000,
      cache_read: 1_000_000,
      cache_write: 1_000_000
    }

    assert calculate_cost(peer, usage, "shared-model", "anthropic") == 14.55
    assert ensure_cost(peer, usage, "shared-model", "anthropic").cost == 14.55
  end

  test "same bare ID uses only the exact provider's rates", %{peer: peer} do
    usage = %TurnUsage{input: 1_000_000, output: 500_000}

    assert calculate_cost(peer, usage, "shared-model", "anthropic") == 10.5
    assert calculate_cost(peer, usage, "shared-model", "openai") == 2.0
    assert calculate_cost(peer, usage, "shared-model", "Anthropic") == 0.0
  end

  test "unknown models, providers, aliases and unavailable prices return zero", %{peer: peer} do
    usage = %TurnUsage{input: 1_000_000, output: 500_000}

    for {provider, id} <- [
          {"anthropic", "unknown"},
          {"unknown-pricing-provider-4235", "shared-model"},
          {"anthropic", "unpriced"},
          {"anthropic", "alias"},
          {"anthropic", "anthropic:shared-model"}
        ] do
      assert calculate_cost(peer, usage, id, provider) == 0.0
    end
  end

  test "bare IDs are not parsed or normalized", %{peer: peer} do
    usage = %TurnUsage{input: 1_000_000}
    assert calculate_cost(peer, usage, "vendor/model:version@date", "anthropic") == 7.0
  end

  test "missing and nonnumeric rates contribute zero", %{peer: peer} do
    usage = %TurnUsage{
      input: 1_000_000,
      output: 1_000_000,
      cache_read: 1_000_000,
      cache_write: 1_000_000
    }

    assert calculate_cost(peer, usage, "partial", "anthropic") == 2.0
  end

  test "rounds the combined cost to six decimal places", %{peer: peer} do
    usage = %TurnUsage{input: 1, output: 1, cache_read: 1, cache_write: 1}
    assert calculate_cost(peer, usage, "shared-model", "anthropic") == 0.000022
  end

  @spec calculate_cost(pid(), TurnUsage.t(), String.t(), String.t()) :: float()
  defp calculate_cost(peer, usage, model_id, provider) do
    :peer.call(peer, CostCalculator, :calculate_cost, [usage, model_id, provider])
  end

  @spec ensure_cost(pid(), TurnUsage.t(), String.t(), String.t()) :: TurnUsage.t()
  defp ensure_cost(peer, usage, model_id, provider) do
    :peer.call(peer, CostCalculator, :ensure_cost, [usage, model_id, provider])
  end
end
