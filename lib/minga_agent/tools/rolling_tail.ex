defmodule MingaAgent.Tools.RollingTail do
  @moduledoc """
  The most recent bytes of a stream, within a byte limit.

  Chunks go in at the back; when the held bytes pass the limit, bytes come off the front and are counted as dropped. It is a plain two-list queue rather than `:queue`, so structs that hold it keep a transparent type.
  """

  @enforce_keys [:limit]
  defstruct [:limit, front: [], back: [], size: 0, dropped: 0]

  @type t :: %__MODULE__{
          limit: non_neg_integer(),
          front: [binary()],
          back: [binary()],
          size: non_neg_integer(),
          dropped: non_neg_integer()
        }

  @doc "An empty tail that holds at most `limit` bytes."
  @spec new(non_neg_integer()) :: t()
  def new(limit) when is_integer(limit) and limit >= 0, do: %__MODULE__{limit: limit}

  @doc "Adds `data` at the back, dropping the oldest bytes past the limit."
  @spec push(t(), binary()) :: t()
  def push(%__MODULE__{} = tail, <<>>), do: tail

  def push(%__MODULE__{} = tail, data) when is_binary(data),
    do: trim(%{tail | back: [data | tail.back], size: tail.size + byte_size(data)})

  @doc "The held bytes, oldest first."
  @spec to_binary(t()) :: binary()
  def to_binary(%__MODULE__{front: front, back: back}),
    do: IO.iodata_to_binary([front | Enum.reverse(back)])

  @spec trim(t()) :: t()
  defp trim(%__MODULE__{size: size, limit: limit} = tail) when size <= limit, do: tail

  defp trim(%__MODULE__{front: [], back: back} = tail),
    do: trim(%{tail | front: Enum.reverse(back), back: []})

  defp trim(%__MODULE__{front: [chunk | rest]} = tail) do
    over = tail.size - tail.limit

    if byte_size(chunk) <= over do
      trim(%{
        tail
        | front: rest,
          size: tail.size - byte_size(chunk),
          dropped: tail.dropped + byte_size(chunk)
      })
    else
      kept = binary_part(chunk, over, byte_size(chunk) - over)
      %{tail | front: [kept | rest], size: tail.size - over, dropped: tail.dropped + over}
    end
  end
end
