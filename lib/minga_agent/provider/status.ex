defmodule MingaAgent.Provider.Status do
  @moduledoc """
  Last known readiness of one registered agent provider.

  A provider starts as `:unknown` until the owning extension reports its availability. `{:ready, label}` marks it selectable in `/model` with an optional secret-free status label; `{:unavailable, reason, remedy}` keeps it visible in `/model` and shows `remedy` when selected.
  """

  @enforce_keys [:availability]
  defstruct availability: :unknown

  @typedoc "Provider-reported readiness."
  @type availability ::
          :unknown
          | {:ready, label :: String.t()}
          | {:unavailable, reason :: atom(), remedy :: String.t()}

  @type t :: %__MODULE__{availability: availability()}

  @doc "Returns the status of a provider whose availability has not been reported yet."
  @spec unknown() :: t()
  def unknown, do: %__MODULE__{availability: :unknown}

  @doc "Builds a validated provider status from a provider-reported availability."
  @spec new(term()) :: {:ok, t()} | {:error, :invalid_status}
  def new(input) do
    case input do
      %__MODULE__{availability: availability} ->
        new(availability)

      :unknown ->
        {:ok, unknown()}

      {:ready, label} when is_binary(label) and label != "" ->
        {:ok, %__MODULE__{availability: {:ready, label}}}

      {:unavailable, reason, remedy}
      when is_atom(reason) and is_binary(remedy) and remedy != "" ->
        {:ok, %__MODULE__{availability: {:unavailable, reason, remedy}}}

      _other ->
        {:error, :invalid_status}
    end
  end

  @doc "Returns true when the provider has reported it is ready to serve sessions."
  @spec ready?(t()) :: boolean()
  def ready?(%__MODULE__{availability: {:ready, _label}}), do: true
  def ready?(%__MODULE__{}), do: false

  @doc "Returns the ready label, or nil when the provider is not ready."
  @spec label(t()) :: String.t() | nil
  def label(%__MODULE__{availability: {:ready, label}}), do: label
  def label(%__MODULE__{}), do: nil

  @doc "Returns the remedy sentence when unavailable, or nil otherwise."
  @spec remedy(t()) :: String.t() | nil
  def remedy(%__MODULE__{availability: {:unavailable, _reason, remedy}}), do: remedy
  def remedy(%__MODULE__{}), do: nil
end
