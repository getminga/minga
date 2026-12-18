defmodule Minga.Extension.InstallOutputLines do
  @moduledoc """
  Turns an extension installer's raw output into the lines the Show output drawer sends, and holds the one retention rule every keeper of that output follows (`docs/GUI_PROTOCOL.md`, 0xBA, "The lines" and "Limits").

  A line is the text before `\\n`, without a `\\r` that ends it. Cleaning makes it safe to draw as given: a tab becomes spaces up to the next multiple of 8 columns, ANSI escape sequences are removed, every other C0 control character, a stray `\\r` and DEL are removed, and a line longer than #{4096} bytes is cut at a character boundary. Bytes that are not valid UTF-8 are kept; each counts as one column.

  Retention keeps the newest lines and drops the oldest ones first: at most #{10_000} lines, and at most a byte budget (by default #{64 * 1024} bytes), so the output kept for an install, and a drawer keyframe that carries it, stays small whether or not anyone is looking.
  """

  @max_line_bytes 4096
  @max_lines 10_000
  @max_bytes 64 * 1024
  @tab_width 8

  @doc "The most lines kept for one run."
  @spec max_lines() :: pos_integer()
  def max_lines, do: @max_lines

  @doc "The default byte budget for one run's kept output."
  @spec max_bytes() :: pos_integer()
  def max_bytes, do: @max_bytes

  @doc """
  Splits `text` into its finished lines and the unfinished rest, which has no line end yet. The lines are not cleaned.
  """
  @spec split(binary()) :: {[binary()], binary()}
  def split(text) when is_binary(text) do
    parts = :binary.split(text, "\n", [:global])
    {lines, [rest]} = Enum.split(parts, -1)
    {Enum.map(lines, &strip_cr/1), rest}
  end

  @doc "Cleans one line, which carries no line end, as the protocol requires."
  @spec clean(binary()) :: binary()
  def clean(line) when is_binary(line) do
    line
    |> strip_escapes([])
    |> expand(0, [])
    |> cut(@max_line_bytes)
  end

  @spec strip_cr(binary()) :: binary()
  defp strip_cr(line) do
    size = byte_size(line)
    if size > 0 and :binary.last(line) == ?\r, do: binary_part(line, 0, size - 1), else: line
  end

  # ANSI: CSI (ESC [ params final), OSC (ESC ] ... BEL or ESC \), and any other two-byte ESC sequence.
  @spec strip_escapes(binary(), iodata()) :: binary()
  defp strip_escapes(<<>>, acc), do: IO.iodata_to_binary(acc)
  defp strip_escapes(<<27, ?[, rest::binary>>, acc), do: strip_escapes(skip_csi(rest), acc)
  defp strip_escapes(<<27, ?], rest::binary>>, acc), do: strip_escapes(skip_osc(rest), acc)
  defp strip_escapes(<<27, _byte, rest::binary>>, acc), do: strip_escapes(rest, acc)
  defp strip_escapes(<<27>>, acc), do: IO.iodata_to_binary(acc)
  defp strip_escapes(<<byte, rest::binary>>, acc), do: strip_escapes(rest, [acc, byte])

  # A CSI sequence ends at its final byte, 0x40 to 0x7E.
  @spec skip_csi(binary()) :: binary()
  defp skip_csi(<<final, rest::binary>>) when final in 0x40..0x7E, do: rest
  defp skip_csi(<<_byte, rest::binary>>), do: skip_csi(rest)
  defp skip_csi(<<>>), do: <<>>

  @spec skip_osc(binary()) :: binary()
  defp skip_osc(<<7, rest::binary>>), do: rest
  defp skip_osc(<<27, ?\\, rest::binary>>), do: rest
  defp skip_osc(<<_byte, rest::binary>>), do: skip_osc(rest)
  defp skip_osc(<<>>), do: <<>>

  # Expands tabs by column and drops the remaining control characters; a character, or a byte that is not valid UTF-8,
  # is one column.
  @spec expand(binary(), non_neg_integer(), iodata()) :: binary()
  defp expand(<<>>, _column, acc), do: IO.iodata_to_binary(acc)

  defp expand(<<?\t, rest::binary>>, column, acc) do
    spaces = @tab_width - rem(column, @tab_width)
    expand(rest, column + spaces, [acc, :binary.copy(" ", spaces)])
  end

  defp expand(<<byte, rest::binary>>, column, acc) when byte < 0x20 or byte == 0x7F,
    do: expand(rest, column, acc)

  defp expand(<<char::utf8, rest::binary>>, column, acc),
    do: expand(rest, column + 1, [acc, <<char::utf8>>])

  defp expand(<<byte, rest::binary>>, column, acc), do: expand(rest, column + 1, [acc, byte])

  # Cuts at a character boundary: a valid character is never split, and an invalid byte is a character of its own.
  @spec cut(binary(), pos_integer()) :: binary()
  defp cut(line, max) when byte_size(line) <= max, do: line
  defp cut(line, max), do: take(line, max, [])

  @spec take(binary(), non_neg_integer(), iodata()) :: binary()
  defp take(<<char::utf8, rest::binary>>, budget, acc) do
    size = byte_size(<<char::utf8>>)

    if size <= budget,
      do: take(rest, budget - size, [acc, <<char::utf8>>]),
      else: IO.iodata_to_binary(acc)
  end

  defp take(<<byte, rest::binary>>, budget, acc) when budget > 0,
    do: take(rest, budget - 1, [acc, byte])

  defp take(_rest, _budget, acc), do: IO.iodata_to_binary(acc)
end
