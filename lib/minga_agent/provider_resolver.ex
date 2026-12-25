defmodule MingaAgent.ProviderResolver do
  @moduledoc """
  Resolves which agent provider module to use based on configuration.

  Provider declarations live in `MingaAgent.ProviderRegistry`. The resolver preserves the existing `:auto` and `:native` behavior while also accepting registered string provider ids for future provider packs.
  """

  alias Minga.Config
  alias MingaAgent.ProviderRegistry

  defmodule Resolved do
    @moduledoc false
    @enforce_keys [:id, :source, :module, :name, :display_name]
    defstruct [:id, :source, :module, :name, :display_name, :spec]

    @type t :: %__MODULE__{
            id: String.t(),
            source: Minga.Extension.ContributionCleanup.contribution_source(),
            module: module(),
            name: String.t(),
            display_name: String.t(),
            spec: MingaAgent.Provider.Spec.t() | nil
          }
  end

  @typedoc "Resolved provider information."
  @type resolved :: Resolved.t()

  @typedoc "Provider preference accepted by config and callers."
  @type preference :: :auto | :native | String.t()

  @typedoc "Structured resolution failure when a configured or requested provider is unavailable."
  @type fetch_error ::
          {:provider_unavailable, String.t(),
           :disabled | :not_found | {:registry_unavailable, term()}}

  @doc """
  Resolves the provider module based on the current config, returning a typed error instead of raising when the provider is missing or disabled.
  """
  @spec fetch() :: {:ok, resolved()} | {:error, fetch_error()}
  def fetch do
    case Application.get_env(:minga, :test_provider_module) do
      nil -> fetch(read_config_provider())
      module when is_atom(module) -> {:ok, test_resolution(module)}
    end
  end

  @doc "Resolves a specific provider preference without raising on missing or disabled registry entries."
  @spec fetch(preference()) :: {:ok, resolved()} | {:error, fetch_error()}
  @spec fetch(preference(), keyword()) :: {:ok, resolved()} | {:error, fetch_error()}
  def fetch(preference, opts \\ [])

  def fetch(:auto, opts) do
    registry = Keyword.get(opts, :registry, ProviderRegistry)
    registry_fetch(registry, "native", "native (auto)")
  end

  def fetch(:native, opts) do
    registry = Keyword.get(opts, :registry, ProviderRegistry)
    registry_fetch(registry, "native", "native")
  end

  def fetch(provider_id, opts) when is_binary(provider_id) do
    registry = Keyword.get(opts, :registry, ProviderRegistry)
    registry_fetch(registry, provider_id, provider_id)
  end

  @doc """
  Resolves the provider module based on the current config.

  The application `:test_provider_module` override keeps top precedence so tests can avoid mutating the daemon provider registry.
  """
  @spec resolve() :: resolved()
  def resolve do
    unwrap_fetch!(fetch())
  end

  @doc "Resolves a specific provider preference."
  @spec resolve(preference()) :: resolved()
  @spec resolve(preference(), keyword()) :: resolved()
  def resolve(preference, opts \\ []) do
    preference |> fetch(opts) |> unwrap_fetch!()
  end

  @doc "Returns the configured model string, or nil to use the provider's default."
  @spec configured_model() :: String.t() | nil
  def configured_model do
    read_config_model()
  end

  @spec registry_fetch(GenServer.server(), String.t(), String.t()) ::
          {:ok, resolved()} | {:error, fetch_error()}
  defp registry_fetch(registry, id, name) do
    case ProviderRegistry.lookup(registry, id) do
      {:ok, %{spec: spec}} ->
        {:ok,
         %Resolved{
           id: spec.id,
           source: spec.source,
           module: spec.module,
           name: name,
           display_name: spec.display_name,
           spec: spec
         }}

      {:error, reason} ->
        {:error, {:provider_unavailable, id, reason}}
    end
  catch
    :exit, reason ->
      {:error, {:provider_unavailable, id, {:registry_unavailable, reason}}}
  end

  @spec unwrap_fetch!({:ok, resolved()} | {:error, fetch_error()}) :: resolved()
  defp unwrap_fetch!({:ok, resolved}), do: resolved

  defp unwrap_fetch!({:error, {:provider_unavailable, id, {:registry_unavailable, reason}}}) do
    raise ArgumentError,
          "agent provider registry unavailable: #{inspect(reason)} (#{inspect(id)})"
  end

  defp unwrap_fetch!({:error, {:provider_unavailable, id, reason}}) do
    raise ArgumentError, "agent provider #{inspect(id)} is not available: #{inspect(reason)}"
  end

  @spec test_resolution(module()) :: resolved()
  defp test_resolution(module) do
    %Resolved{
      id: "test",
      source: :config,
      module: module,
      name: "test",
      display_name: "test",
      spec: nil
    }
  end

  @spec read_config_provider() :: preference()
  defp read_config_provider do
    Config.get(:agent_provider)
  end

  @spec read_config_model() :: String.t() | nil
  defp read_config_model do
    Config.get(:agent_model)
  end
end
