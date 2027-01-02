defmodule MingaAgent.TurnUsageTest do
  use ExUnit.Case, async: true

  alias MingaAgent.TurnUsage

  describe "new/0" do
    test "creates a zero-value usage record" do
      u = TurnUsage.new()
      assert u.input == 0
      assert u.output == 0
      assert u.cache_read == 0
      assert u.cache_write == 0
      assert u.cost == 0.0
    end
  end

  describe "new/5" do
    test "creates a usage record with given values" do
      u = TurnUsage.new(100, 50, 200, 10, 0.05)
      assert u.input == 100
      assert u.output == 50
      assert u.cache_read == 200
      assert u.cache_write == 10
      assert u.cost == 0.05
    end
  end

  describe "add/2" do
    test "sums two usage records" do
      a = TurnUsage.new(100, 50, 10, 5, 0.01)
      b = TurnUsage.new(200, 100, 20, 10, 0.02)
      sum = TurnUsage.add(a, b)

      assert sum.input == 300
      assert sum.output == 150
      assert sum.cache_read == 30
      assert sum.cache_write == 15
      assert_in_delta sum.cost, 0.03, 0.0001
    end

    test "adding zero is identity" do
      a = TurnUsage.new(100, 50, 0, 0, 0.01)
      zero = TurnUsage.new()
      assert TurnUsage.add(a, zero) == a
    end
  end

  describe "format_short/1" do
    test "formats as short summary" do
      u = TurnUsage.new(100, 50, 0, 0, 0.01)
      assert TurnUsage.format_short(u) == "↑100 ↓50 $0.01"
    end
  end

  describe "cache_hit_rate/1" do
    test "reports the cached share of input tokens" do
      u = TurnUsage.new(1_000, 50, 750, 100, 0.01)
      assert TurnUsage.cache_hit_rate(u) == 0.75
    end

    test "returns zero when no input tokens were reported" do
      assert TurnUsage.cache_hit_rate(TurnUsage.new()) == 0.0
    end
  end

  describe "format_cost_report/1" do
    test "includes input output cache and cost fields for parity comparisons" do
      u = TurnUsage.new(1_000, 50, 750, 100, 0.01)

      assert TurnUsage.format_cost_report(u) ==
               "input=1000 output=50 cache_read=750 cache_write=100 cache_hit_rate=75.0% cost=$0.01"
    end
  end

  describe "provenance and formatting" do
    test "empty?/1 matches only zeroed unknown usage" do
      assert TurnUsage.empty?(TurnUsage.new())

      refute TurnUsage.empty?(
               TurnUsage.new(0, 0, 0, 0, 0.0,
                 tokens_provenance: :reported,
                 cost_provenance: :reported
               )
             )
    end

    test "add/2 combines provenance honestly across reported, estimated, and unknown" do
      reported =
        TurnUsage.new(100, 50, 0, 0, 0.02,
          tokens_provenance: :reported,
          cost_provenance: :reported
        )

      estimated =
        TurnUsage.new(200, 25, 0, 0, 0.01,
          tokens_provenance: :estimated,
          cost_provenance: :estimated
        )

      unknown =
        TurnUsage.new(10, 5, 0, 0, 0.0,
          tokens_provenance: :reported,
          cost_provenance: :unknown
        )

      rep_est = TurnUsage.add(reported, estimated)
      assert rep_est.tokens_provenance == :estimated
      assert rep_est.cost_provenance == :estimated

      rep_unk = TurnUsage.add(reported, unknown)
      assert rep_unk.tokens_provenance == :reported
      assert rep_unk.cost_provenance == :unknown

      assert TurnUsage.add(TurnUsage.new(), reported) == reported
      assert TurnUsage.add(reported, TurnUsage.new()) == reported
    end

    test "format_tokens/2 respects provenance" do
      assert TurnUsage.format_tokens(0, :unknown) == "Unavailable"
      assert TurnUsage.format_tokens(1_250, :estimated) == "~1,250"
      assert TurnUsage.format_tokens(1_250, :reported) == "1,250"
    end

    test "format_cost/1 preserves positive microdollar costs and never turns unknown into $0.00" do
      assert TurnUsage.format_cost(TurnUsage.new()) == "Unknown"

      assert TurnUsage.format_cost(TurnUsage.new(1, 1, 0, 0, 0.0, cost_provenance: :reported)) ==
               "$0.00"

      assert TurnUsage.format_cost(
               TurnUsage.new(1, 1, 0, 0, 0.000022, cost_provenance: :estimated)
             ) == "~$0.000022"

      assert TurnUsage.format_cost(
               TurnUsage.new(1, 1, 0, 0, 0.0000004, cost_provenance: :reported)
             ) == "<$0.000001"

      assert TurnUsage.format_cost(TurnUsage.new(1, 1, 0, 0, 0.0042, cost_provenance: :reported)) ==
               "$0.0042"

      assert TurnUsage.format_cost(TurnUsage.new(1, 1, 0, 0, 1.25, cost_provenance: :reported)) ==
               "$1.25"
    end
  end

  describe "normalize/1 for legacy SDK structs" do
    test "normalizes 5-field SDK TurnUsage structs without losing counts or cost" do
      legacy = %{
        __struct__: TurnUsage,
        input: 10,
        output: 5,
        cache_read: 2,
        cache_write: 0,
        cost: 0.01
      }

      normalized = TurnUsage.normalize(legacy)

      assert %TurnUsage{
               input: 10,
               output: 5,
               cache_read: 2,
               cache_write: 0,
               cost: 0.01,
               tokens_provenance: :reported,
               cost_provenance: :reported,
               cache_read_reported?: true,
               cache_write_reported?: false
             } = normalized

      assert TurnUsage.add(TurnUsage.new(), legacy) == normalized
      assert TurnUsage.format_short(legacy) == "↑10 ↓5 $0.01"
      assert TurnUsage.format_cost(legacy) == "$0.01"

      combined = TurnUsage.add(legacy, legacy)
      assert combined.input == 20
      assert combined.output == 10
      assert combined.cache_read == 4
      assert combined.cache_write == 0
      assert_in_delta combined.cost, 0.02, 0.0001
      assert combined.tokens_provenance == :reported
      assert combined.cost_provenance == :reported
    end

    test "empty legacy SDK struct defaults to unknown provenance" do
      legacy_zero = %{
        __struct__: TurnUsage,
        input: 0,
        output: 0,
        cache_read: 0,
        cache_write: 0,
        cost: 0.0
      }

      assert TurnUsage.empty?(legacy_zero)
      assert TurnUsage.format_short(legacy_zero) == "tokens unavailable cost unknown"
      assert TurnUsage.format_cost(legacy_zero) == "Unknown"

      assert %TurnUsage{
               tokens_provenance: :unknown,
               cost_provenance: :unknown,
               cache_read_reported?: false,
               cache_write_reported?: false
             } = TurnUsage.normalize(legacy_zero)
    end

    test "direct literal struct preserves reported inference while explicit unknown stays unknown" do
      literal = %TurnUsage{input: 10, output: 5, cache_read: 3, cost: 0.001}

      assert %TurnUsage{
               input: 10,
               output: 5,
               cache_read: 3,
               cache_write: 0,
               cost: 0.001,
               tokens_provenance: :reported,
               cost_provenance: :reported,
               cache_read_reported?: true,
               cache_write_reported?: false
             } = normalized = TurnUsage.normalize(literal)

      assert TurnUsage.format_cost(normalized) == "$0.0010"

      explicit_unknown = %TurnUsage{
        input: 10,
        output: 5,
        cache_read: 3,
        cost: 0.001,
        tokens_provenance: :unknown,
        cost_provenance: :unknown
      }

      assert %TurnUsage{
               input: 10,
               output: 5,
               cache_read: 3,
               cost: 0.001,
               tokens_provenance: :unknown,
               cost_provenance: :unknown,
               cache_read_reported?: true,
               cache_write_reported?: false
             } = TurnUsage.normalize(explicit_unknown)

      assert TurnUsage.format_cost(explicit_unknown) == "Unknown (partial: $0.0010)"
    end
  end

  describe "unknown_round/0" do
    test "distinguishes an omitted round from an empty accumulator and preserves reported totals" do
      reported =
        TurnUsage.new(150, 30, 0, 0, 0.02,
          tokens_provenance: :reported,
          cost_provenance: :reported
        )

      omitted = TurnUsage.unknown_round()
      refute TurnUsage.empty?(omitted)

      for total <- [TurnUsage.add(omitted, reported), TurnUsage.add(reported, omitted)] do
        assert total.input == 150
        assert total.output == 30
        assert_in_delta total.cost, 0.02, 0.0001
        assert total.tokens_provenance == :unknown
        assert total.cost_provenance == :unknown
        assert total.cache_read_reported? == false
        assert total.cache_write_reported? == false
        assert total.missing_usage? == true
        assert TurnUsage.format_cost(total) == "Unknown (partial: $0.02)"
      end
    end
  end
end
