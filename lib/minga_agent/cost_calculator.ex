defmodule MingaAgent.CostCalculator do
  @moduledoc """
  Calculates per-turn cost from token counts and LLMDB pricing data.

  When the API response includes a cost value (e.g., Anthropic), that
  value is used directly. When the API does not report cost, this module
  looks up the model's per-token rates from LLMDB and computes the cost
  from input/output/cache token counts.

  All costs are in USD. Rates in LLMDB are per million tokens.
  """

  @typedoc "Deprecated: use `MingaAgent.TurnUsage.t()` directly."
  @type usage_with_cost :: MingaAgent.TurnUsage.t()

  @doc """
  Ensures the usage struct has an accurate cost value and explicit provenance.

  If the existing cost is non-zero or already `:reported`, it is returned as-is
  (the API's value is authoritative). Otherwise, the cost is calculated from
  LLMDB pricing for the given model and tagged `:estimated`, or `:unknown` if
  pricing is unavailable.
  """
  @spec ensure_cost(MingaAgent.TurnUsage.t(), String.t(), String.t()) ::
          MingaAgent.TurnUsage.t()
  def ensure_cost(%MingaAgent.TurnUsage{} = usage, model_id, provider)
      when is_binary(provider) do
    ensure_cost(usage, model_id, provider, LLMDB.snapshot())
  end

  @doc """
  Ensures the usage struct has an accurate cost value and explicit provenance
  using the provided catalog snapshot.
  """
  @spec ensure_cost(MingaAgent.TurnUsage.t(), String.t(), String.t(), map() | nil) ::
          MingaAgent.TurnUsage.t()
  def ensure_cost(%MingaAgent.TurnUsage{} = usage, model_id, provider, snapshot)
      when is_binary(provider) do
    cond do
      usage.cost != 0.0 ->
        usage

      usage.cost_provenance == :reported ->
        usage

      true ->
        case calculate_cost_with_provenance(usage, model_id, provider, snapshot) do
          {:estimated, calculated} ->
            %{usage | cost: calculated, cost_provenance: :estimated}

          {:unknown, _partial} ->
            %{usage | cost: 0.0, cost_provenance: :unknown}
        end
    end
  end

  @doc """
  Calculates cost from token counts and LLMDB pricing.

  Returns 0.0 if the model or pricing is unavailable in the loaded catalog.
  Never loads the catalog.
  """
  @spec calculate_cost(MingaAgent.TurnUsage.t(), String.t(), String.t()) :: float()
  def calculate_cost(%MingaAgent.TurnUsage{} = usage, model_id, provider)
      when is_binary(provider) do
    calculate_cost(usage, model_id, provider, LLMDB.snapshot())
  end

  @doc """
  Calculates cost from token counts using the provided catalog snapshot.
  """
  @spec calculate_cost(MingaAgent.TurnUsage.t(), String.t(), String.t(), map() | nil) :: float()
  def calculate_cost(%MingaAgent.TurnUsage{} = usage, model_id, provider, snapshot)
      when is_binary(provider) do
    {_provenance, total} =
      calculate_cost_with_provenance(usage, model_id, provider, snapshot)

    total
  end

  @doc """
  Calculates cost along with `:estimated` or `:unknown` provenance.

  Returns `{:unknown, 0.0}` when model pricing is unavailable or tokens are
  unknown, and `{:unknown, partial}` when any non-zero token bucket lacks a
  numeric rate in the catalog entry.
  """
  @spec calculate_cost_with_provenance(
          MingaAgent.TurnUsage.t(),
          String.t(),
          String.t(),
          map() | nil
        ) :: {:estimated | :unknown, float()}
  def calculate_cost_with_provenance(
        %MingaAgent.TurnUsage{} = usage,
        model_id,
        provider,
        snapshot \\ LLMDB.snapshot()
      )
      when is_binary(provider) do
    if tokens_unavailable?(usage) do
      {:unknown, 0.0}
    else
      estimate_with_pricing(usage, find_model_pricing(model_id, provider, snapshot))
    end
  end

  @spec estimate_with_pricing(MingaAgent.TurnUsage.t(), map() | nil) ::
          {:estimated | :unknown, float()}
  defp estimate_with_pricing(_usage, nil), do: {:unknown, 0.0}

  defp estimate_with_pricing(usage, rates) when is_map(rates) do
    input = usage.input * rate(rates, :input)
    output = usage.output * rate(rates, :output)
    cache_read = usage.cache_read * rate(rates, :cache_read)
    cache_write = usage.cache_write * rate(rates, :cache_write)
    total = Float.round(input + output + cache_read + cache_write, 6)

    if complete_rates?(usage, rates) do
      {:estimated, total}
    else
      {:unknown, total}
    end
  end

  @spec tokens_unavailable?(MingaAgent.TurnUsage.t()) :: boolean()
  defp tokens_unavailable?(%MingaAgent.TurnUsage{
         tokens_provenance: :unknown,
         input: 0,
         output: 0,
         cache_read: 0,
         cache_write: 0
       }),
       do: true

  defp tokens_unavailable?(%MingaAgent.TurnUsage{}), do: false

  @spec complete_rates?(MingaAgent.TurnUsage.t(), map()) :: boolean()
  defp complete_rates?(usage, rates) do
    buckets = [
      {usage.input, :input},
      {usage.output, :output},
      {usage.cache_read, :cache_read},
      {usage.cache_write, :cache_write}
    ]

    non_zero = Enum.filter(buckets, fn {count, _key} -> count > 0 end)

    case non_zero do
      [] -> Enum.any?([:input, :output], &is_number(Map.get(rates, &1)))
      active -> Enum.all?(active, fn {_count, key} -> is_number(Map.get(rates, key)) end)
    end
  end

  # ── Private ─────────────────────────────────────────────────────────────────

  @spec find_model_pricing(String.t(), String.t(), map() | nil) :: map() | nil
  defp find_model_pricing(model_id, provider, snapshot) do
    case snapshot do
      %{models_by_key: models} ->
        case Map.get(models, {String.to_existing_atom(provider), model_id}) do
          %{cost: cost} when is_map(cost) -> cost
          _ -> nil
        end

      _ ->
        nil
    end
  rescue
    ArgumentError -> nil
  end

  # Returns the per-token rate (LLMDB stores per-million-token rates).
  @spec rate(map(), atom()) :: float()
  defp rate(rates, key) do
    case Map.get(rates, key) do
      nil -> 0.0
      r when is_number(r) -> r / 1_000_000
      _ -> 0.0
    end
  end
end
