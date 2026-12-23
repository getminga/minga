defmodule MingaEditor.Agent.PromptViewport do
  @moduledoc "Physical prompt capacity and source-anchored reading position, scoped to one prompt owner."

  alias Minga.Core.WidthOracle
  alias Minga.Core.WidthOracle.Proportional

  @type position :: {logical_line :: non_neg_integer(), byte :: non_neg_integer()}
  @type anchor :: {logical_line :: non_neg_integer(), continuation :: non_neg_integer()}
  @type marker :: {source_version :: non_neg_integer(), position()}
  @type t :: %__MODULE__{
          fit: {pos_integer(), pos_integer()} | nil,
          wrap_metrics: Proportional.t() | nil,
          reading: {marker(), anchor()} | nil,
          sequence: non_neg_integer()
        }
  defstruct fit: nil, wrap_metrics: nil, reading: nil, sequence: 0

  @spec fit(t(), pos_integer(), pos_integer(), Proportional.t() | nil) :: t()
  def fit(%__MODULE__{} = viewport, columns, rows, wrap_metrics \\ nil)
      when columns > 0 and rows > 0,
      do: %{viewport | fit: {columns, min(rows, 8)}, wrap_metrics: wrap_metrics}

  @spec read_at(t(), marker(), anchor()) :: t()
  def read_at(%__MODULE__{} = viewport, marker, anchor),
    do: %{viewport | reading: {marker, anchor}, sequence: viewport.sequence + 1}

  @spec follow(t()) :: t()
  def follow(%__MODULE__{reading: nil} = viewport), do: viewport

  def follow(%__MODULE__{} = viewport),
    do: %{viewport | reading: nil, sequence: viewport.sequence + 1}

  @spec capacity(t(), pos_integer()) :: {pos_integer(), pos_integer()}
  def capacity(%__MODULE__{fit: nil}, columns), do: {columns, 10}
  def capacity(%__MODULE__{fit: fit}, _columns), do: fit

  @doc "Returns the wrap width and oracle used to break prompt lines."
  @spec wrap_budget(t(), pos_integer(), WidthOracle.t()) :: {pos_integer(), WidthOracle.t()}
  def wrap_budget(
        %__MODULE__{wrap_metrics: %Proportional{width: width} = oracle},
        _columns,
        _fallback
      ),
      do: {width, oracle}

  def wrap_budget(%__MODULE__{} = viewport, fallback_columns, fallback_oracle) do
    {columns, _capacity} = capacity(viewport, fallback_columns)
    {columns, fallback_oracle}
  end

  @spec reading_anchor(t(), marker()) :: anchor() | nil
  def reading_anchor(%__MODULE__{reading: {marker, anchor}}, marker), do: anchor
  def reading_anchor(%__MODULE__{}, _marker), do: nil
end
