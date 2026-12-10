defmodule Minga.Extension.Providers do
  @moduledoc """
  Extension API for contributing external agent providers to Minga.

  Call `register/2` from your extension's `init/1`. The owning extension comes from the invocation context Minga installs around `init/1` and other extension callbacks, never from the arguments, so one extension cannot register a provider for another. When the extension stops, its providers are removed from `/model` and any running provider processes owned by that extension are terminated.

  Registration returns a `MingaAgent.Provider.Reporter`. Keep it in your extension's state and pass it to `report_status/3` from any process as the provider's readiness changes.

      def init(_config) do
        {:ok, reporter} =
          Minga.Extension.Providers.register(
            id: "antigravity",
            module: MingaAntigravity.Provider,
            display_name: "Antigravity"
          )

        {:ok, %{reporter: reporter}}
      end

  `module` implements `MingaAgent.Provider`.
  """

  alias Minga.Extension.InvocationContext
  alias MingaAgent.Provider.Reporter
  alias MingaAgent.ProviderRegistry

  @typedoc "Registration failure reason."
  @type register_error :: :no_extension_context | ProviderRegistry.register_error()

  @doc """
  Registers an agent provider owned by the calling extension.

  Accepts `:id`, `:module`, and `:display_name`, plus optional `:model_prefixes`, `:capabilities`, and `:credential_requirements`. Options may include `:registry` to target a private registry.
  """
  @spec register(map() | keyword(), keyword()) ::
          {:ok, Reporter.t()} | {:error, register_error()}
  def register(attrs, opts \\ []) when is_map(attrs) or is_list(attrs) do
    attrs = Map.new(attrs)

    with {:ok, source} <- extension_source() do
      spec_attrs =
        attrs
        |> Map.take([
          :id,
          :module,
          :display_name,
          :model_prefixes,
          :capabilities,
          :credential_requirements
        ])
        |> Map.put(:source, source)

      ProviderRegistry.register_with_reporter(registry(opts), spec_attrs)
    end
  end

  @doc """
  Reports availability through a reporter returned by `register/2`. Works from any process.

  `availability` is `{:ready, label}` or `{:unavailable, reason, remedy}`. A reporter from an earlier registration, or for a removed provider, is rejected. Becoming unavailable, or changing to a different `reason`, writes a warning with the display name and `remedy` to `*Messages*`; repeating the same reason does not.
  """
  @spec report_status(Reporter.t(), term(), keyword()) ::
          :ok | {:error, ProviderRegistry.report_error()}
  def report_status(%Reporter{} = reporter, availability, opts \\ []) do
    ProviderRegistry.report_status(registry(opts), reporter, availability)
  end

  @doc """
  Reports available models through a reporter returned by `register/2`. Works from any process.

  Each model entry is a map with required `:id` and `:name` strings, an optional `:description` string, and optional `:thinking_levels` (the levels the model offers) and `:default_thinking_level`. A model with levels is listed once, and Minga shows its level in the thinking control and sends the chosen level to the provider's `set_thinking_level/2`; see `MingaAgent.ProviderRegistry.report_models/3` and `docs/EXTENSION_API.md`. Reporting `[]` clears the dynamic model list and reverts to a single provider entry in `/model`.
  """
  @spec report_models(Reporter.t(), [ProviderRegistry.model_entry()], keyword()) ::
          :ok | {:error, ProviderRegistry.report_error()}
  def report_models(%Reporter{} = reporter, models, opts \\ []) do
    ProviderRegistry.report_models(registry(opts), reporter, models)
  end

  @spec extension_source() :: {:ok, {:extension, atom()}} | {:error, :no_extension_context}
  defp extension_source do
    case InvocationContext.current_source() do
      {:ok, {:extension, name} = source} when is_atom(name) -> {:ok, source}
      _other -> {:error, :no_extension_context}
    end
  end

  @spec registry(keyword()) :: GenServer.server()
  defp registry(opts), do: Keyword.get(opts, :registry, ProviderRegistry)
end
