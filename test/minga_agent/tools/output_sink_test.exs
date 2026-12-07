defmodule MingaAgent.Tools.OutputSinkTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias MingaAgent.Tools.OutputSink

  test "output within the budget is shown whole" do
    sink = OutputSink.new() |> OutputSink.write("one\n") |> OutputSink.write("two\n")

    assert OutputSink.view(sink) == "one\ntwo\n"
    refute OutputSink.truncated?(sink)
  end

  test "keeps the first 20 KiB and a rolling 30 KiB tail, with a marker where the middle was cut" do
    line = String.duplicate("a", 99) <> "\n"
    bytes = String.duplicate(line, 2_000)

    sink =
      bytes
      |> chunk(4_096)
      |> Enum.reduce(OutputSink.new(), &OutputSink.write(&2, &1))

    omitted = byte_size(bytes) - 51_200

    assert OutputSink.view(sink) ==
             binary_part(bytes, 0, 20_480) <>
               "\n\n[... #{omitted} bytes of output omitted ...]\n\n" <>
               binary_part(bytes, byte_size(bytes) - 30_720, 30_720)

    assert %{total_bytes: 200_000, shown_bytes: 51_200, elided_bytes: ^omitted} =
             OutputSink.summary(sink)
  end

  test "cuts a line over 768 bytes with an ellipsis and drops the rest of that line, across writes" do
    sink =
      OutputSink.new()
      |> OutputSink.write(String.duplicate("x", 500))
      |> OutputSink.write(String.duplicate("x", 500) <> "\nnext")

    assert OutputSink.view(sink) == String.duplicate("x", 768) <> "…\nnext"
    assert %{column_truncated_lines: 1, column_dropped_bytes: 232} = OutputSink.summary(sink)
    assert OutputSink.truncated?(sink)
  end

  test "a cut never splits a UTF-8 character" do
    sink = OutputSink.write(OutputSink.new(), String.duplicate("€", 400))
    view = OutputSink.view(sink)

    assert String.valid?(view)
    assert view == String.duplicate("€", 256) <> "…"
  end

  property "the view is valid UTF-8 and bounded however the output arrives" do
    check all(
            chunks <- list_of(binary(max_length: 9_000), max_length: 40),
            max_runs: 50
          ) do
      sink = Enum.reduce(chunks, OutputSink.new(), &OutputSink.write(&2, &1))
      view = OutputSink.view(sink)

      assert String.valid?(view)
      assert OutputSink.summary(sink).shown_bytes <= 51_200

      assert OutputSink.summary(sink).total_bytes ==
               chunks |> Enum.map(&byte_size/1) |> Enum.sum()
    end
  end

  defp chunk(bytes, size) do
    for offset <- 0..(byte_size(bytes) - 1)//size,
        do: binary_part(bytes, offset, min(size, byte_size(bytes) - offset))
  end
end
