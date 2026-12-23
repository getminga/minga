defmodule Minga.Core.WidthOracle.Proportional do
  @moduledoc """
  Width oracle backed by measured proportional font advances in decipoints (`0.1 pt`).

  Frontends that render proportional composer prose send a container width, narrow/wide non-ASCII fallback advances, and exact advances for printable ASCII (`0x20..0x7E`). Wrapping runs in integer decipoints through `Minga.Core.WrapMap` while display columns elsewhere in the projection remain Unicode columns.
  """

  alias Minga.Core.Unicode

  @ascii_count 95
  @ascii_byte_size @ascii_count * 2

  @enforce_keys [:width, :fallback_narrow, :fallback_wide, :ascii_advances]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          width: pos_integer(),
          fallback_narrow: pos_integer(),
          fallback_wide: pos_integer(),
          ascii_advances: tuple()
        }

  @doc "Decodes proportional width metrics from the wire payload."
  @spec from_wire(non_neg_integer(), non_neg_integer(), non_neg_integer(), binary()) ::
          {:ok, t()} | :error
  def from_wire(width, fallback_narrow, fallback_wide, ascii_bin)
      when is_integer(width) and width > 0 and
             is_integer(fallback_narrow) and fallback_narrow > 0 and
             is_integer(fallback_wide) and fallback_wide > 0 and
             is_binary(ascii_bin) and byte_size(ascii_bin) == @ascii_byte_size do
    case decode_advances(ascii_bin, []) do
      {:ok, advances} ->
        {:ok,
         %__MODULE__{
           width: width,
           fallback_narrow: fallback_narrow,
           fallback_wide: fallback_wide,
           ascii_advances: List.to_tuple(advances)
         }}

      :error ->
        :error
    end
  end

  def from_wire(_width, _fallback_narrow, _fallback_wide, _ascii_bin), do: :error

  @doc "Returns the measured decipoint width of a single grapheme."
  @spec measure_grapheme(t(), String.t()) :: non_neg_integer()
  def measure_grapheme(%__MODULE__{ascii_advances: advances}, <<byte>>)
      when byte >= 0x20 and byte <= 0x7E do
    elem(advances, byte - 0x20)
  end

  def measure_grapheme(%__MODULE__{} = oracle, grapheme) when is_binary(grapheme) do
    case Unicode.grapheme_width(grapheme) do
      0 ->
        0

      1 ->
        oracle.fallback_narrow

      width ->
        div(width, 2) * oracle.fallback_wide + rem(width, 2) * oracle.fallback_narrow
    end
  end

  @doc "Returns the measured decipoint width of a string."
  @spec measure_text(t(), String.t()) :: non_neg_integer()
  def measure_text(%__MODULE__{} = oracle, text) when is_binary(text) do
    measure_ascii_prefix(text, oracle, 0)
  end

  @spec decode_advances(binary(), [pos_integer()]) :: {:ok, [pos_integer()]} | :error
  defp decode_advances(<<>>, acc), do: {:ok, Enum.reverse(acc)}

  defp decode_advances(<<advance::big-unsigned-16, rest::binary>>, acc) when advance > 0,
    do: decode_advances(rest, [advance | acc])

  defp decode_advances(_invalid, _acc), do: :error

  @spec measure_ascii_prefix(binary(), t(), non_neg_integer()) :: non_neg_integer()
  defp measure_ascii_prefix(<<>>, _oracle, total), do: total

  defp measure_ascii_prefix(
         <<byte, rest::binary>>,
         %__MODULE__{ascii_advances: advances} = oracle,
         total
       )
       when byte >= 0x20 and byte <= 0x7E do
    measure_ascii_prefix(rest, oracle, total + elem(advances, byte - 0x20))
  end

  defp measure_ascii_prefix(rest, oracle, total) do
    case String.next_grapheme(rest) do
      nil ->
        total

      {grapheme, tail} ->
        measure_ascii_prefix(tail, oracle, total + measure_grapheme(oracle, grapheme))
    end
  end
end

defimpl Minga.Core.WidthOracle, for: Minga.Core.WidthOracle.Proportional do
  @moduledoc false

  alias Minga.Core.WidthOracle.Proportional

  @spec grapheme_width(Proportional.t(), String.t()) :: non_neg_integer()
  def grapheme_width(%Proportional{} = oracle, grapheme),
    do: Proportional.measure_grapheme(oracle, grapheme)

  @spec display_width(Proportional.t(), String.t()) :: non_neg_integer()
  def display_width(%Proportional{} = oracle, text),
    do: Proportional.measure_text(oracle, text)

  @spec fingerprint(Proportional.t()) :: term()
  def fingerprint(%Proportional{
        width: width,
        fallback_narrow: fallback_narrow,
        fallback_wide: fallback_wide,
        ascii_advances: advances
      }),
      do: {:proportional, width, fallback_narrow, fallback_wide, :erlang.phash2(advances)}
end
