defmodule MingaAgent.InferenceRoute.Usage do
  @moduledoc """
  Token usage a route reports for one request.

  The counts follow Anthropic's split of the prompt, so the three input counts never overlap:

    * `input_tokens` - prompt tokens read without the prompt cache. It excludes `cache_read_tokens` and `cache_write_tokens`.
    * `cache_read_tokens` - prompt tokens read from the prompt cache.
    * `cache_write_tokens` - prompt tokens this request wrote to the prompt cache.
    * `output_tokens` - tokens the model generated.

  Minga measures how full the context is as the sum of all four, the same total it computes for a built-in provider, so automatic compaction triggers at the same point. A route whose upstream counts cached tokens inside its input (as OpenAI's does) subtracts them from `input_tokens` before reporting. Minga reads the counts as the request's final prompt, so a route that makes several model calls for one request should not sum their prompts.
  """

  defstruct input_tokens: 0, output_tokens: 0, cache_read_tokens: 0, cache_write_tokens: 0

  @type t :: %__MODULE__{
          input_tokens: non_neg_integer(),
          output_tokens: non_neg_integer(),
          cache_read_tokens: non_neg_integer(),
          cache_write_tokens: non_neg_integer()
        }

  @fields [:input_tokens, :output_tokens, :cache_read_tokens, :cache_write_tokens]

  @doc "Builds usage; missing counts are 0 and negative or non-integer counts are rejected."
  @spec new(map() | keyword()) :: {:ok, t()} | {:error, {:invalid_usage, atom()}}
  def new(attrs) when is_list(attrs), do: attrs |> Map.new() |> new()

  def new(attrs) when is_map(attrs) do
    Enum.reduce_while(@fields, {:ok, %__MODULE__{}}, fn field, {:ok, usage} ->
      case Map.get(attrs, field, 0) do
        count when is_integer(count) and count >= 0 ->
          {:cont, {:ok, Map.put(usage, field, count)}}

        _invalid ->
          {:halt, {:error, {:invalid_usage, field}}}
      end
    end)
  end

  @doc "Revalidates a usage struct returned by a route."
  @spec validate(term()) :: {:ok, t()} | {:error, {:invalid_usage, atom()}}
  def validate(%__MODULE__{} = usage), do: usage |> Map.from_struct() |> new()
  def validate(_usage), do: {:error, {:invalid_usage, :struct}}
end
