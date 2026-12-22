defmodule MingaAgent.Tool.FileDiff do
  @moduledoc "Exact line counts for file receipts small enough to compare on the outcome path."

  alias Minga.Buffer.FileMutation.Receipt
  alias Minga.Core.Diff

  @type counts :: {added :: non_neg_integer(), removed :: non_neg_integer()}

  @max_bytes 65_536
  @max_edits 256

  @doc "Returns exact counts, or nil when the receipt exceeds the comparison budget."
  @spec counts(Receipt.content(), Receipt.content()) :: counts() | nil
  def counts(same, same), do: {0, 0}
  def counts(:absent, after_text), do: counts("", after_text)
  def counts(before, :absent), do: counts(before, "")

  def counts(before, after_text) when byte_size(before) + byte_size(after_text) <= @max_bytes do
    case {lines(before), lines(after_text)} do
      {[], added} -> {length(added), 0}
      {removed, []} -> {0, length(removed)}
      {before_lines, after_lines} -> compare(before_lines, after_lines)
    end
  end

  def counts(_before, _after_text), do: nil

  @doc "Splits file text into lines: a final newline terminates a line but does not add one."
  @spec lines(binary()) :: [binary()]
  def lines(""), do: []

  def lines(text) when is_binary(text) do
    body = if :binary.last(text) == ?\n, do: binary_part(text, 0, byte_size(text) - 1), else: text
    :binary.split(body, "\n", [:global])
  end

  @spec compare([binary()], [binary()]) :: counts() | nil
  defp compare(before_lines, after_lines) do
    case Diff.edit_counts_within(before_lines, after_lines, @max_edits) do
      :over_budget -> nil
      counts -> counts
    end
  end
end
