defmodule MingaAgent.TurnUsage do
  @moduledoc """
  Token usage data for a single agent turn.

  This is a compile-time stub.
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
  def new, do: raise("minga_sdk is compile-time only")

  @doc "Creates a usage record representing a completed round whose provider omitted usage."
  @spec unknown_round() :: t()
  def unknown_round, do: raise("minga_sdk is compile-time only")

  @doc "Creates a usage record from the given values."
  @spec new(
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          non_neg_integer(),
          float(),
          keyword()
        ) :: t()
  def new(_input, _output, _cache_read, _cache_write, _cost, _opts \\ []),
    do: raise("minga_sdk is compile-time only")

  @doc "Normalizes a usage struct (including legacy 5-field SDK structs) to the current host shape."
  @spec normalize(t() | %{required(:__struct__) => __MODULE__, optional(atom()) => term()}) :: t()
  def normalize(_usage), do: raise("minga_sdk is compile-time only")

  @doc "Returns true when no usage or provenance has been recorded."
  @spec empty?(t() | %{required(:__struct__) => __MODULE__, optional(atom()) => term()}) ::
          boolean()
  def empty?(_usage), do: raise("minga_sdk is compile-time only")

  @doc "Adds two usage records together, combining all counters and provenance."
  @spec add(t(), t()) :: t()
  def add(_total, _turn), do: raise("minga_sdk is compile-time only")

  @doc "Formats a token count respecting its provenance."
  @spec format_tokens(non_neg_integer(), provenance()) :: String.t()
  def format_tokens(_count, _provenance), do: raise("minga_sdk is compile-time only")

  @doc "Formats a cost value respecting its provenance."
  @spec format_cost(t() | %{required(:__struct__) => __MODULE__, optional(atom()) => term()}) ::
          String.t()
  def format_cost(_usage), do: raise("minga_sdk is compile-time only")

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
