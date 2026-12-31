defmodule Minga.Help.Reference.Guide do
  @moduledoc false

  @max_bytes 8 * 1024 * 1024
  @max_encoded_bytes 2 * @max_bytes

  @doc "Encodes one guide without exceeding the installed reader's byte limit."
  @spec encode!(String.t()) :: String.t()
  def encode!(markdown) when byte_size(markdown) <= @max_bytes,
    do: markdown |> :zlib.gzip() |> Base.encode64()

  def encode!(_markdown), do: raise(ArgumentError, "a Help guide exceeds #{@max_bytes} bytes")

  @doc "Reads one bounded, UTF-8 guide without inflating the rest of the corpus."
  @spec decode(String.t()) :: {:ok, String.t()} | :error
  def decode(body) when byte_size(body) <= @max_encoded_bytes do
    with {:ok, bytes} <- Base.decode64(body), do: inflate(bytes)
  end

  def decode(_body), do: :error

  @spec inflate(binary()) :: {:ok, String.t()} | :error
  defp inflate(bytes) do
    zlib = :zlib.open()

    try do
      :ok = :zlib.inflateInit(zlib, 31, :error)

      with {:ok, text} <- inflate_chunks(zlib, bytes, [], 0),
           :ok <- :zlib.inflateEnd(zlib) do
        if String.valid?(text), do: {:ok, text}, else: :error
      end
    rescue
      _invalid in ErlangError -> :error
    after
      :zlib.close(zlib)
    end
  end

  @spec inflate_chunks(term(), binary(), [iodata()], non_neg_integer()) ::
          {:ok, binary()} | :error
  defp inflate_chunks(zlib, input, chunks, bytes) do
    {status, chunk} = :zlib.safeInflate(zlib, input)
    added = IO.iodata_length(chunk)
    total = bytes + added

    cond do
      total > @max_bytes -> :error
      status == :finished -> {:ok, IO.iodata_to_binary(Enum.reverse(chunks, chunk))}
      input == <<>> and added == 0 -> :error
      true -> inflate_chunks(zlib, <<>>, [chunk | chunks], total)
    end
  end
end
