defmodule MingaAgent.TurnUsage do
  @moduledoc """
  Token usage data for a single agent turn.

  Tracks input/output token counts, cache statistics, and estimated cost.
  Constructed by the provider after each turn completes, then accumulated
  into the session's total via `add/2`.
  """

  @typedoc "Provenance of token counts or cost values."
  @type provenance :: :reported | :estimated | :unknown

  @typedoc "Per-turn token usage."
  @type t :: %__MODULE__{
          input: non_neg_integer(),
          output: non_neg_integer(),
          cache_read: non_neg_integer(),
          cache_write: non_neg_integer(),
          cost: float(),
          tokens_provenance: provenance() | nil,
          cost_provenance: provenance() | nil,
          cache_read_reported?: boolean() | nil,
          cache_write_reported?: boolean() | nil,
          missing_usage?: boolean()
        }

  defstruct input: 0,
            output: 0,
            cache_read: 0,
            cache_write: 0,
            cost: 0.0,
            tokens_provenance: nil,
            cost_provenance: nil,
            cache_read_reported?: nil,
            cache_write_reported?: nil,
            missing_usage?: false

  @doc "Creates a new empty usage record with `:unknown` provenance."
  @spec new() :: t()
  def new do
    %__MODULE__{
      tokens_provenance: :unknown,
      cost_provenance: :unknown,
      cache_read_reported?: false,
      cache_write_reported?: false,
      missing_usage?: false
    }
  end

  @doc "Creates a usage record representing a completed round whose provider omitted usage."
  @spec unknown_round() :: t()
  def unknown_round do
    %__MODULE__{
      tokens_provenance: :unknown,
      cost_provenance: :unknown,
      cache_read_reported?: false,
      cache_write_reported?: false,
      missing_usage?: true
    }
  end

  @doc "Creates a usage record from the given values."
  @spec new(
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          float(),
          keyword()
        ) :: t()
  def new(input, output, cache_read, cache_write, cost, opts \\ [])
      when is_integer(input) and is_integer(output) and is_list(opts) do
    tokens_provenance = Keyword.get(opts, :tokens_provenance, :reported)

    default_cost_provenance = if cost != 0.0, do: :reported, else: :unknown
    cost_provenance = Keyword.get(opts, :cost_provenance, default_cost_provenance)
    cache_default = tokens_provenance != :unknown
    cache_read_reported? = Keyword.get(opts, :cache_read_reported?, cache_default)
    cache_write_reported? = Keyword.get(opts, :cache_write_reported?, cache_default)

    %__MODULE__{
      input: input,
      output: output,
      cache_read: cache_read,
      cache_write: cache_write,
      cost: cost,
      tokens_provenance: tokens_provenance,
      cost_provenance: cost_provenance,
      cache_read_reported?: cache_read_reported?,
      cache_write_reported?: cache_write_reported?
    }
  end

  @typep usage_input :: t() | %{required(:__struct__) => __MODULE__, optional(atom()) => term()}

  @doc "Normalizes a usage struct (including legacy 5-field SDK structs) to the current host shape."
  @spec normalize(usage_input()) :: t()
  def normalize(
        %__MODULE__{
          tokens_provenance: tokens_prov,
          cost_provenance: cost_prov,
          cache_read_reported?: cache_read_reported?,
          cache_write_reported?: cache_write_reported?,
          missing_usage?: missing_usage?
        } = usage
      )
      when tokens_prov in [:reported, :estimated, :unknown] and
             cost_prov in [:reported, :estimated, :unknown] and
             is_boolean(cache_read_reported?) and is_boolean(cache_write_reported?) and
             is_boolean(missing_usage?),
      do: usage

  def normalize(%{__struct__: __MODULE__} = legacy) do
    input = Map.get(legacy, :input, 0)
    output = Map.get(legacy, :output, 0)
    cache_read = Map.get(legacy, :cache_read, 0)
    cache_write = Map.get(legacy, :cache_write, 0)
    cost = Map.get(legacy, :cost, 0.0)

    default_tokens_prov =
      if input > 0 or output > 0 or cache_read > 0 or cache_write > 0,
        do: :reported,
        else: :unknown

    default_cost_prov = if cost != 0.0, do: :reported, else: :unknown

    %__MODULE__{
      input: input,
      output: output,
      cache_read: cache_read,
      cache_write: cache_write,
      cost: cost,
      tokens_provenance:
        normalize_provenance(Map.get(legacy, :tokens_provenance), default_tokens_prov),
      cost_provenance: normalize_provenance(Map.get(legacy, :cost_provenance), default_cost_prov),
      cache_read_reported?:
        normalize_reported_flag(Map.get(legacy, :cache_read_reported?), cache_read > 0),
      cache_write_reported?:
        normalize_reported_flag(Map.get(legacy, :cache_write_reported?), cache_write > 0),
      missing_usage?: normalize_reported_flag(Map.get(legacy, :missing_usage?), false)
    }
  end

  @doc "Returns true when no usage or provenance has been recorded."
  @spec empty?(usage_input()) :: boolean()
  def empty?(%{__struct__: __MODULE__} = usage) do
    case normalize(usage) do
      %__MODULE__{
        input: 0,
        output: 0,
        cache_read: 0,
        cache_write: 0,
        cost: cost,
        tokens_provenance: :unknown,
        cost_provenance: :unknown,
        missing_usage?: false
      }
      when cost == 0.0 ->
        true

      %__MODULE__{} ->
        false
    end
  end

  @doc """
  Adds two usage records together, combining all counters and provenance.

  Used to accumulate per-turn usage into a session total.
  """
  @spec add(usage_input(), usage_input()) :: t()
  def add(%{__struct__: __MODULE__} = total, %{__struct__: __MODULE__} = turn) do
    total = normalize(total)
    turn = normalize(turn)

    cond do
      empty?(total) ->
        turn

      empty?(turn) ->
        total

      true ->
        %__MODULE__{
          input: total.input + turn.input,
          output: total.output + turn.output,
          cache_read: total.cache_read + turn.cache_read,
          cache_write: total.cache_write + turn.cache_write,
          cost: total.cost + turn.cost,
          tokens_provenance: combine_provenance(total.tokens_provenance, turn.tokens_provenance),
          cost_provenance: combine_provenance(total.cost_provenance, turn.cost_provenance),
          cache_read_reported?: total.cache_read_reported? and turn.cache_read_reported?,
          cache_write_reported?: total.cache_write_reported? and turn.cache_write_reported?,
          missing_usage?: total.missing_usage? or turn.missing_usage?
        }
    end
  end

  @doc "Formats a token count respecting its provenance."
  @spec format_tokens(non_neg_integer(), provenance()) :: String.t()
  def format_tokens(_count, :unknown), do: "Unavailable"
  def format_tokens(count, :estimated), do: "~" <> delimit(count)
  def format_tokens(count, :reported), do: delimit(count)

  @doc "Formats a cost value respecting its provenance so unknown prices never collapse to `$0.00`."
  @spec format_cost(usage_input()) :: String.t()
  def format_cost(%{__struct__: __MODULE__} = usage) do
    case normalize(usage) do
      %__MODULE__{cost_provenance: :unknown, cost: cost} when cost != 0.0 ->
        "Unknown (partial: #{format_usd(cost)})"

      %__MODULE__{cost_provenance: :unknown} ->
        "Unknown"

      %__MODULE__{cost_provenance: :estimated, cost: cost} ->
        "~" <> format_usd(cost)

      %__MODULE__{cost_provenance: :reported, cost: cost} ->
        format_usd(cost)
    end
  end

  @doc "Formats the usage as a short summary string for display."
  @spec format_short(usage_input()) :: String.t()
  def format_short(%{__struct__: __MODULE__} = usage) do
    u = normalize(usage)

    tokens =
      if u.tokens_provenance == :unknown and u.input == 0 and u.output == 0 do
        "tokens unavailable"
      else
        "↑#{u.input} ↓#{u.output}"
      end

    cost =
      case u.cost_provenance do
        :unknown -> "cost unknown"
        :estimated -> "~$#{u.cost}"
        :reported -> "$#{u.cost}"
      end

    "#{tokens} #{cost}"
  end

  @doc "Returns the share of input tokens served from prompt cache."
  @spec cache_hit_rate(t()) :: float()
  def cache_hit_rate(%__MODULE__{input: 0}), do: 0.0

  def cache_hit_rate(%__MODULE__{} = u) do
    u.cache_read / u.input
  end

  @doc "Formats a stable one-line report for token spend comparisons."
  @spec format_cost_report(t()) :: String.t()
  def format_cost_report(%__MODULE__{} = u) do
    rate = Float.round(cache_hit_rate(u) * 100, 1)

    "input=#{u.input} output=#{u.output} cache_read=#{u.cache_read} " <>
      "cache_write=#{u.cache_write} cache_hit_rate=#{rate}% cost=$#{u.cost}"
  end

  @spec combine_provenance(provenance(), provenance()) :: provenance()
  defp combine_provenance(:reported, :reported), do: :reported
  defp combine_provenance(:unknown, _other), do: :unknown
  defp combine_provenance(_other, :unknown), do: :unknown
  defp combine_provenance(_left, _right), do: :estimated

  @spec normalize_provenance(term(), provenance()) :: provenance()
  defp normalize_provenance(value, _default) when value in [:reported, :estimated, :unknown],
    do: value

  defp normalize_provenance(_other, default), do: default

  @spec normalize_reported_flag(term(), boolean()) :: boolean()
  defp normalize_reported_flag(flag, _default) when is_boolean(flag), do: flag
  defp normalize_reported_flag(_other, default), do: default

  @spec format_usd(float()) :: String.t()
  defp format_usd(cost) when is_number(cost) do
    abs_cost = abs(cost)

    cond do
      abs_cost == 0.0 ->
        "$0.00"

      cost > 0.0 and cost < 0.000001 ->
        "<$0.000001"

      true ->
        sign = if cost < 0, do: "-", else: ""

        formatted =
          cond do
            abs_cost < 0.0001 -> :erlang.float_to_binary(abs_cost * 1.0, decimals: 6)
            abs_cost < 0.01 -> :erlang.float_to_binary(abs_cost * 1.0, decimals: 4)
            true -> :erlang.float_to_binary(abs_cost * 1.0, decimals: 2)
          end

        "#{sign}$#{formatted}"
    end
  end

  @spec delimit(non_neg_integer()) :: String.t()
  defp delimit(n) do
    n
    |> Integer.to_string()
    |> String.reverse()
    |> String.replace(~r/(\d{3})(?=\d)/, "\\1,")
    |> String.reverse()
  end
end
