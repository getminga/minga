defmodule Minga.Help.Reference.GuideTest do
  use ExUnit.Case, async: true

  alias Minga.Help.Reference.Guide

  test "reads every UTF-8 byte of a guide across inflate chunks" do
    page = String.duplicate("An example 🧪\n", 4_096)
    assert {:ok, ^page} = page |> Guide.encode!() |> Guide.decode()
  end

  test "does not return a partial page from damaged, oversize, or concatenated input" do
    intact = :zlib.gzip("# A guide\n")
    truncated = binary_part(intact, 0, byte_size(intact) - 4)
    over_limit = :binary.copy("x", 8 * 1024 * 1024 + 1)

    assert_raise ArgumentError, ~r/guide exceeds/, fn -> Guide.encode!(over_limit) end

    for archive <- [truncated, intact <> intact, :zlib.gzip(over_limit), :zlib.gzip(<<255>>)] do
      assert :error = archive |> Base.encode64() |> Guide.decode()
    end
  end
end
