Code.require_file("../../bench/latency_comparison.exs", __DIR__)

defmodule Minga.Bench.LatencyComparisonTest do
  use ExUnit.Case, async: true

  alias Minga.Bench.LatencyComparison

  test "qualification rejects a scenario missing on both builds or incomplete in a single round" do
    limits = budgets(absolute_p50: 1_000, absolute_p99: 1_000)
    missing = %{"measured_keys" => 120, "scenarios" => %{}}

    assert_raise ArgumentError, ~r/small_frame.*base round 1/, fn ->
      LatencyComparison.validate_pairs!([missing], [missing], limits)
    end

    stats = %{"samples" => 120, "correlated" => 120, "p50_us" => 100, "p99_us" => 200}
    good = put_in(missing, ["scenarios", "small_frame"], stats)
    assert :ok = LatencyComparison.validate_pairs!([good], [good], limits)

    for change <- [%{"correlated" => 92}, %{"samples" => 119}, %{"p99_us" => nil}] do
      bad = put_in(good, ["scenarios", "small_frame"], Map.merge(stats, change))

      assert_raise ArgumentError, ~r/small_frame.*head round 2/, fn ->
        LatencyComparison.validate_pairs!([good, good], [good, bad], limits)
      end
    end
  end

  test "a diagnostic without a measured base cannot qualify" do
    assert_raise ArgumentError, ~r/equal number/, fn ->
      LatencyComparison.validate_pairs!([], [run(100, 200)], %{})
    end
  end

  test "aggregates every round-level scenario metric by median" do
    aggregate =
      LatencyComparison.aggregate_runs([
        run(100, 300),
        run(1_000, 3_000),
        run(110, 310),
        run(120, 320),
        run(130, 330)
      ])

    assert aggregate["run_count"] == 5
    assert aggregate["scenarios"]["small_frame"]["p50_us"] == 120
    assert aggregate["scenarios"]["small_frame"]["p99_us"] == 320
  end

  test "does not aggregate a metric when a round omitted it" do
    incomplete = put_in(run(100, 300), ["scenarios", "small_frame", "p99_us"], nil)

    aggregate = LatencyComparison.aggregate_runs([run(110, 310), incomplete])

    assert aggregate["scenarios"]["small_frame"]["p50_us"] == 105.0
    assert aggregate["scenarios"]["small_frame"]["p99_us"] == nil
  end

  test "makes relative p50 blocking and relative p99 advisory" do
    result =
      LatencyComparison.compare(
        aggregate(111, 130),
        aggregate(100, 100),
        budgets(absolute_p50: 1_000, absolute_p99: 1_000)
      )

    assert [%{kind: :relative, field: "p50", scenario: "small_frame"}] = result.blocking
    assert [%{kind: :relative, field: "p99", scenario: "small_frame"}] = result.advisory
  end

  test "blocks when HEAD omits a scenario measured by base" do
    base =
      aggregate(100, 100)
      |> put_in(["scenarios", "missing_frame"], %{"p50_us" => 90, "p99_us" => 180})

    result =
      LatencyComparison.compare(
        aggregate(100, 100),
        base,
        budgets(absolute_p50: 1_000, absolute_p99: 1_000)
      )

    assert Enum.any?(result.blocking, fn breach ->
             breach.scenario == "missing_frame" and breach.field == "p50" and
               breach.error == "no head measurement found"
           end)
  end

  test "keeps absolute p99 sanity breaches blocking" do
    result =
      LatencyComparison.compare(
        aggregate(100, 500),
        aggregate(100, 100),
        budgets(absolute_p50: 1_000, absolute_p99: 400)
      )

    assert [%{kind: :sanity, field: "p99", scenario: "small_frame"}] = result.blocking
    assert [%{kind: :relative, field: "p99", scenario: "small_frame"}] = result.advisory
  end

  test "only a measured slow reference allows a higher tail, still subject to a hard ceiling" do
    limits =
      budgets(absolute_p50: 4_000, absolute_p99: 6_500)
      |> put_in(["absolute_sanity", "scenarios", "small_frame", "paired_p99_cap_us"], 10_000)

    for {base, head, expected} <- [
          {nil, 6_501, :block},
          {3_000, 6_500, :pass},
          {3_000, 6_501, :block},
          {8_315, 8_150, :pass},
          {7_000, 8_400, :pass},
          {7_000, 8_401, :block},
          {9_000, 10_000, :pass},
          {9_000, 10_001, :block}
        ] do
      reference = if base, do: aggregate(100, base)
      result = LatencyComparison.compare(aggregate(100, head), reference, limits)

      case expected do
        :pass -> assert result.blocking == []
        :block -> assert [%{kind: :sanity, field: "p99"}] = result.blocking
      end
    end
  end

  defp run(p50, p99) do
    %{"scenarios" => %{"small_frame" => %{"p50_us" => p50, "p99_us" => p99}}}
  end

  defp aggregate(p50, p99) do
    %{"scenarios" => %{"small_frame" => %{"p50_us" => p50, "p99_us" => p99}}}
  end

  defp budgets(opts) do
    %{
      "relative" => %{
        "p50_pct" => 10,
        "p99_pct" => 20,
        "gated_metrics" => ["p50"],
        "advisory_metrics" => ["p99"]
      },
      "absolute_sanity" => %{
        "scenarios" => %{
          "small_frame" => %{
            "p50_us" => Keyword.fetch!(opts, :absolute_p50),
            "p99_us" => Keyword.fetch!(opts, :absolute_p99)
          }
        }
      }
    }
  end
end
