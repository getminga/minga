defmodule Minga.Core.WidthOracle.ProportionalTest do
  use ExUnit.Case, async: true

  alias Minga.Core.WidthOracle
  alias Minga.Core.WidthOracle.Proportional
  alias Minga.Core.WrapMap

  defp sample_oracle(opts \\ []) do
    width = Keyword.get(opts, :width, 400)
    narrow = Keyword.get(opts, :fallback_narrow, 85)
    wide = Keyword.get(opts, :fallback_wide, 135)

    advances =
      for code <- 0x20..0x7E do
        cond do
          code in [?i, ?l, ?I, ?., ?!, ?|] -> 35
          code in [?W, ?M] -> 125
          code == ?\s -> 36
          code in ?A..?Z -> 90
          true -> 70
        end
      end

    ascii_bin = for a <- advances, into: <<>>, do: <<a::big-unsigned-16>>
    {:ok, oracle} = Proportional.from_wire(width, narrow, wide, ascii_bin)
    oracle
  end

  test "from_wire validates widths, length, and nonzero advances" do
    valid = for _ <- 0..94, into: <<>>, do: <<70::big-unsigned-16>>

    assert {:ok, %Proportional{width: 500, fallback_narrow: 80, fallback_wide: 140}} =
             Proportional.from_wire(500, 80, 140, valid)

    assert :error = Proportional.from_wire(0, 80, 140, valid)
    assert :error = Proportional.from_wire(500, 0, 140, valid)
    assert :error = Proportional.from_wire(500, 80, 0, valid)
    assert :error = Proportional.from_wire(500, 80, 140, binary_part(valid, 0, 188))

    zeroed = <<0::big-unsigned-16, binary_part(valid, 2, 188)::binary>>
    assert :error = Proportional.from_wire(500, 80, 140, zeroed)
  end

  test "measures ASCII fast path and narrow, wide, and zero-width non-ASCII graphemes" do
    oracle = sample_oracle()

    assert WidthOracle.grapheme_width(oracle, "W") == 125
    assert WidthOracle.grapheme_width(oracle, "i") == 35
    assert WidthOracle.grapheme_width(oracle, "é") == 85
    assert WidthOracle.grapheme_width(oracle, "漢") == 135
    assert WidthOracle.grapheme_width(oracle, "😀") == 135
    assert WidthOracle.grapheme_width(oracle, "\u200B") == 0

    assert WidthOracle.display_width(oracle, "Wi") == 160
    assert WidthOracle.display_width(oracle, "Wié漢") == 125 + 35 + 85 + 135
    assert WidthOracle.fingerprint(oracle) != WidthOracle.fingerprint(sample_oracle(width: 401))
  end

  test "WrapMap wraps wide W runs much sooner than narrow i runs and respects unbreakable ranges" do
    oracle = sample_oracle(width: 500)

    [wide_rows] = WrapMap.compute(["WWWWWW"], 500, breakindent: false, oracle: oracle)
    assert Enum.map(wide_rows, & &1.source_text) == ["WWWW", "WW"]

    [narrow_rows] =
      WrapMap.compute([String.duplicate("i", 14)], 500, breakindent: false, oracle: oracle)

    assert [_] = narrow_rows

    # Unbreakable range keeps a token together on the next line.
    text = "aaa BBBB"

    [broken_rows] =
      WrapMap.compute([text], 500, breakindent: false, oracle: oracle, unbreakable: [{4, 8}])

    assert Enum.map(broken_rows, & &1.source_text) == ["aaa ", "BBBB"]
  end
end
