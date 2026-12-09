defmodule MingaAgent.TurnUsage do
  @moduledoc """
  Token usage data for a single agent turn.

  This is a compile-time stub.
  """

  @typedoc "Per-turn token usage."
  @type t :: %__MODULE__{
          input: non_neg_integer(),
          output: non_neg_integer(),
          cache_read: non_neg_integer(),
          cache_write: non_neg_integer(),
          cost: float()
        }

  defstruct input: 0,
            output: 0,
            cache_read: 0,
            cache_write: 0,
            cost: 0.0

  @doc "Creates a new empty usage record."
  @spec new() :: t()
  def new, do: raise("minga_sdk is compile-time only")

  @doc "Creates a usage record from the given values."
  @spec new(non_neg_integer(), non_neg_integer(), non_neg_integer(), non_neg_integer(), float()) ::
          t()
  def new(_input, _output, _cache_read, _cache_write, _cost),
    do: raise("minga_sdk is compile-time only")

  @doc "Adds two usage records together, combining all counters."
  @spec add(t(), t()) :: t()
  def add(_total, _turn), do: raise("minga_sdk is compile-time only")

  @doc "Formats the usage as a short summary string for display."
  @spec format_short(t()) :: String.t()
  def format_short(_usage), do: raise("minga_sdk is compile-time only")

  @doc "Returns the share of input tokens served from prompt cache."
  @spec cache_hit_rate(t()) :: float()
  def cache_hit_rate(_usage), do: raise("minga_sdk is compile-time only")

  @doc "Formats a stable one-line report for token spend comparisons."
  @spec format_cost_report(t()) :: String.t()
  def format_cost_report(_usage), do: raise("minga_sdk is compile-time only")
end
