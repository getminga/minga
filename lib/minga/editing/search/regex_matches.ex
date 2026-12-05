defmodule Minga.Editing.Search.RegexMatches do
  @moduledoc "Walks PCRE matches on the original line, reporting byte spans without splitting Unicode code points."

  @typep hit :: {non_neg_integer(), non_neg_integer()}
  @typep scanner :: {binary(), :re.mp(), boolean()}

  @doc "Finds the first complete match starting at or after a byte offset."
  @spec first(binary(), Regex.t(), non_neg_integer()) :: hit() | nil
  def first(line, regex, offset) do
    scan = scanner(line, regex)
    find(scan, boundary_at_or_after(scan, offset), true)
  end

  @doc "Folds overlapping matches, including a zero-width match at the end of a nonempty subject."
  @spec reduce_overlaps(binary(), Regex.t(), a, (non_neg_integer(), non_neg_integer(), a -> a)) ::
          a
        when a: var
  def reduce_overlaps("", _regex, acc, _fun), do: acc

  def reduce_overlaps(line, regex, acc, fun),
    do: overlaps(scanner(line, regex), 0, true, acc, fun)

  @doc "Finds the nonoverlapping spans a replacement can consume."
  @spec nonoverlapping(binary(), Regex.t()) :: [hit()]
  def nonoverlapping(line, regex) do
    # OTP's global walk is safe unless a pattern can explicitly consume an individual byte.
    if :unicode in Regex.opts(regex) and String.contains?(Regex.source(regex), "\\C") do
      line |> scanner(regex) |> collect(0, true, []) |> Enum.reverse()
    else
      for [hit] <- Regex.scan(regex, line, return: :index, capture: :first), do: hit
    end
  end

  @spec scanner(binary(), Regex.t()) :: scanner()
  defp scanner(line, regex) do
    pattern =
      case Regex.re_pattern(regex) do
        {:re_exported_pattern, _, _, _, _} = exported -> :re.import(exported)
        compiled -> compiled
      end

    {line, pattern, :unicode in Regex.opts(regex)}
  end

  @spec overlaps(scanner(), non_neg_integer(), boolean(), a, (non_neg_integer(),
                                                              non_neg_integer(),
                                                              a ->
                                                                a)) :: a
        when a: var
  defp overlaps(scan, offset, first?, acc, fun) do
    case find(scan, offset, first?) do
      nil ->
        acc

      {col, len} ->
        overlaps(scan, boundary_at_or_after(scan, col + 1), false, fun.(col, len, acc), fun)
    end
  end

  @spec collect(scanner(), non_neg_integer(), boolean(), [hit()]) :: [hit()]
  defp collect(scan, offset, first?, acc) do
    case find(scan, offset, first?) do
      nil ->
        acc

      {col, 0} = empty ->
        collect_after_empty(scan, col, [empty | acc])

      {col, len} = hit ->
        collect(scan, col + len, false, [hit | acc])
    end
  end

  @spec collect_after_empty(scanner(), non_neg_integer(), [hit()]) :: [hit()]
  defp collect_after_empty(scan, col, acc) do
    case run(scan, col, false, [:anchored, :notempty_atstart]) do
      {^col, len} = hit when len > 0 ->
        if complete?(scan, col, len),
          do: collect(scan, col + len, false, [hit | acc]),
          else: collect(scan, boundary_at_or_after(scan, col + 1), false, acc)

      _ ->
        collect(scan, boundary_at_or_after(scan, col + 1), false, acc)
    end
  end

  @spec find(scanner(), non_neg_integer(), boolean()) :: hit() | nil
  defp find({line, _, _}, offset, _first?) when offset > byte_size(line), do: nil

  defp find(scan, offset, first?) do
    case run(scan, offset, first?, []) do
      nil ->
        nil

      {col, len} = hit ->
        if complete?(scan, col, len),
          do: hit,
          else: find(scan, boundary_at_or_after(scan, col + 1), false)
    end
  end

  # This is the continuation primitive used by OTP 29's :re.run/3 global loop. The first call validates the subject; every subsequent call uses the same immutable binary and a checked code-point boundary. Calling Regex.run at each offset instead revalidates the remaining line for every overlapping hit.
  @spec run(scanner(), non_neg_integer(), boolean(), [atom()]) :: hit() | nil
  defp run({line, pattern, unicode?}, offset, first?, flags) do
    case :re.internal_run(
           line,
           pattern,
           [{:offset, offset}, {:capture, :first, :index}, :report_errors | flags],
           first? or not unicode?
         ) do
      {:match, [hit]} -> hit
      :nomatch -> nil
      {:error, reason} -> raise SystemLimitError, "regular expression exceeded #{inspect(reason)}"
    end
  end

  @spec complete?(scanner(), non_neg_integer(), non_neg_integer()) :: boolean()
  defp complete?({_line, _pattern, false}, _col, _len), do: true

  defp complete?({line, _pattern, true}, col, len),
    do: boundary?(line, col) and boundary?(line, col + len)

  @spec boundary_at_or_after(scanner(), non_neg_integer()) :: non_neg_integer()
  defp boundary_at_or_after({_line, _pattern, false}, col), do: col

  defp boundary_at_or_after({line, _, true} = scan, col),
    do: if(boundary?(line, col), do: col, else: boundary_at_or_after(scan, col + 1))

  @spec boundary?(binary(), non_neg_integer()) :: boolean()
  defp boundary?(line, col), do: col >= byte_size(line) or :binary.at(line, col) not in 0x80..0xBF
end
