defmodule MingaAgent.CostCalculatorColdTest do
  # Peer VM spawns a real OS process to verify cold-catalog behavior against an unloaded LLMDB.
  use ExUnit.Case, async: false

  alias MingaAgent.CostCalculator
  alias MingaAgent.TurnUsage

  @moduletag timeout: 60_000

  setup_all do
    {:ok, peer, :nonode@nohost} = :peer.start(%{connection: :standard_io})
    on_exit(fn -> :peer.stop(peer) end)
    :ok = :peer.call(peer, :code, :add_paths, [:code.get_path()])

    # Enable lazy loading in the child so cold tests catch accidental loading APIs.
    :ok = :peer.call(peer, Application, :put_env, [:llm_db, :skip_packaged_load, false])
    assert :peer.call(peer, LLMDB, :snapshot, []) == nil
    assert :peer.call(peer, LLMDB, :epoch, []) == 0

    {:ok, peer: peer}
  end

  @tag :cold
  test "cold pricing returns zero without loading the catalog", %{peer: peer} do
    usage = %TurnUsage{input: 1_000_000, output: 500_000}

    assert :peer.call(peer, CostCalculator, :calculate_cost, [usage, "shared-model", "anthropic"]) ==
             0.0

    assert :peer.call(peer, CostCalculator, :ensure_cost, [usage, "shared-model", "anthropic"]).cost ==
             0.0

    assert :peer.call(peer, LLMDB, :epoch, []) == 0
    assert :peer.call(peer, LLMDB, :snapshot, []) == nil
  end

  @tag :cold
  test "preserves supplied nonzero cost even with a cold catalog", %{peer: peer} do
    for cost <- [0.05, -0.05] do
      usage = %TurnUsage{input: 1000, output: 500, cost: cost}

      assert :peer.call(peer, CostCalculator, :ensure_cost, [usage, "shared-model", "anthropic"]) ==
               usage
    end

    assert :peer.call(peer, LLMDB, :epoch, []) == 0
    assert :peer.call(peer, LLMDB, :snapshot, []) == nil
  end
end
