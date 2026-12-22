defmodule MingaAgent.ModelGateway.Catalog do
  @moduledoc "Admission limits for gateway model IDs from configuration, disk, and discovery."

  @max_ids 512
  # The picker encodes at most 255 highlight positions per label. Limiting UTF-8
  # bytes also keeps every accepted ID intact in both the picker and requests.
  @max_id_bytes 255

  @spec max_ids() :: pos_integer()
  def max_ids, do: @max_ids

  @spec max_id_bytes() :: pos_integer()
  def max_id_bytes, do: @max_id_bytes

  @spec valid_id?(term()) :: boolean()
  def valid_id?(id) when is_binary(id) and byte_size(id) in 1..@max_id_bytes,
    do: String.valid?(id) and String.trim(id) != "" and not Regex.match?(~r/[[:cntrl:]]/u, id)

  def valid_id?(_id), do: false

  @doc "Keeps the first supported, unique IDs without collecting an unbounded intermediate list."
  @spec ids([term()], String.t(), (term() -> term())) :: [String.t()]
  def ids(entries, token, id_from_entry \\ &Function.identity/1) do
    {ids, _seen, _count} =
      Enum.reduce_while(entries, {[], MapSet.new(), 0}, fn entry, {ids, seen, count} = acc ->
        id = id_from_entry.(entry)

        cond do
          not valid_id?(id) or String.contains?(id, token) or MapSet.member?(seen, id) ->
            {:cont, acc}

          count + 1 == @max_ids ->
            {:halt, {[id | ids], seen, @max_ids}}

          true ->
            {:cont, {[id | ids], MapSet.put(seen, id), count + 1}}
        end
      end)

    Enum.reverse(ids)
  end
end
