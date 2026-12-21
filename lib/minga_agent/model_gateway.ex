defmodule MingaAgent.ModelGateway do
  @moduledoc "A user-configured HTTPS model gateway, independent of the built-in request providers."

  alias MingaAgent.Credentials
  alias MingaAgent.InferenceRoute.Credential
  alias MingaAgent.InferenceRouteRegistry
  alias MingaAgent.ModelGateway.{ChatCompletions, Route}

  @enforce_keys [:name, :base_url, :models]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          name: String.t(),
          base_url: String.t(),
          models: %{String.t() => MingaAgent.InferenceRoute.Model.t()}
        }
  @type catalog_error :: :unauthorized | :unavailable | :invalid_catalog

  @doc "Validates a gateway declaration and any explicit model entries."
  @spec new(atom() | String.t(), keyword()) :: {:ok, t()} | {:error, String.t()}
  def new(name, opts) when (is_atom(name) or is_binary(name)) and is_list(opts) do
    name = to_string(name)

    with :ok <- validate_name(name),
         {:ok, url} <- validate_url(Keyword.get(opts, :base_url)),
         {:ok, models} <- Route.manual_models(Keyword.get(opts, :models, [])) do
      {:ok, %__MODULE__{name: name, base_url: url, models: models}}
    end
  end

  @doc "An internal route ID, reserved so an extension cannot inherit this gateway's credential."
  @spec route_id(t()) :: String.t()
  def route_id(%__MODULE__{name: name}), do: "gateway-" <> name

  @doc "Checks that a picker action still names the registered declaration."
  @spec current?(t(), GenServer.server()) :: boolean()
  def current?(%__MODULE__{} = gateway, registry),
    do: match?({:ok, _entry}, registered(gateway, registry))

  @spec registered(t(), GenServer.server()) ::
          {:ok, InferenceRouteRegistry.Entry.t()} | {:error, :stale_gateway}
  defp registered(gateway, registry) do
    with {:ok, entry} <- InferenceRouteRegistry.lookup(registry, route_id(gateway)),
         {:ok, ^gateway} <- Keyword.fetch(entry.config, :model_gateway) do
      {:ok, entry}
    else
      _changed -> {:error, :stale_gateway}
    end
  catch
    :exit, _reason -> {:error, :stale_gateway}
  end

  @doc "Installs the configured gateways with their last authenticated catalog, without network I/O."
  @spec install(GenServer.server(), [t()], keyword()) :: :ok
  def install(registry, gateways, credential_opts) do
    :ok = InferenceRouteRegistry.unregister_source(registry, {:bundle, :model_gateways})

    Enum.each(gateways, fn gateway ->
      config = [model_gateway: gateway, credential_opts: credential_opts]

      credential =
        case Credentials.route_credential(route_id(gateway), credential_opts) do
          {:ok, credential} -> credential
          {:error, _reason} -> nil
        end

      {:ok, _reporter} =
        InferenceRouteRegistry.register(
          registry,
          [
            source: {:bundle, :model_gateways},
            id: route_id(gateway),
            module: Route,
            display_name: gateway.name,
            setup_action: %{
              label: "Connect #{gateway.name}",
              description: "Paste the token into masked input."
            }
          ],
          config: config,
          initial_availability: Route.binding_status(gateway, credential)
        )
    end)
  end

  @doc "Publishes the catalog already verified by the masked connection flow, without a second GET."
  @spec publish_connected(t(), GenServer.server(), keyword()) :: :ok | {:error, :stale_gateway}
  def publish_connected(%__MODULE__{} = gateway, registry, credential_opts) do
    with {:ok, entry} <- registered(gateway, registry),
         {:ok, credential} <- Credentials.route_credential(route_id(gateway), credential_opts),
         {models, {:ready, _} = status} <-
           Route.saved_catalog(gateway, credential, credential_opts),
         :ok <- InferenceRouteRegistry.publish_catalog(registry, entry, models, status) do
      :ok
    else
      _changed -> {:error, :stale_gateway}
    end
  catch
    :exit, _reason -> {:error, :stale_gateway}
  end

  @doc "Rejects a gateway credential that does not belong to the selected endpoint."
  @spec pin_credential(String.t(), String.t() | nil, Credential.t()) ::
          :ok | {:error, {:route_unavailable, String.t()}}
  def pin_credential("gateway-" <> _name, endpoint, %Credential{} = credential) do
    case token_at_endpoint(endpoint, credential) do
      {:ok, _token} -> :ok
      {:error, :not_connected} -> unbound_credential()
    end
  end

  def pin_credential(_route_id, _endpoint, %Credential{}), do: :ok

  @doc "Returns the opaque revision of an installed gateway credential, never a token."
  @spec connection_revision(String.t(), Credential.t()) :: String.t() | nil
  def connection_revision("gateway-" <> _name, %Credential{env: env}),
    do: Map.get(env, "MINGA_GATEWAY_CONNECTION")

  def connection_revision(_route_id, %Credential{}), do: nil

  @spec unbound_credential() :: {:error, {:route_unavailable, String.t()}}
  defp unbound_credential,
    do:
      {:error,
       {:route_unavailable,
        "This gateway connection changed. Reopen /model and choose the exact gateway again."}}

  @doc "Makes a catalog request to the exact configured URL and discards secret-bearing entries."
  @spec fetch_catalog(t(), String.t()) :: {:ok, [String.t()]} | {:error, catalog_error()}
  def fetch_catalog(%__MODULE__{base_url: url}, token) do
    case ChatCompletions.list_models(url, token) do
      {:ok, ids} ->
        ids = for id <- ids, valid_model_id?(id), not String.contains?(id, token), do: id
        {:ok, Enum.sort(ids)}

      {:error, reason} when reason in [:unauthorized, :invalid_catalog] ->
        {:error, reason}

      {:error, _reason} ->
        {:error, :unavailable}
    end
  end

  @doc "Returns the credential only if it was saved for this exact endpoint."
  @spec bound_token(t(), Credential.t() | nil) :: {:ok, String.t()} | {:error, :not_connected}
  def bound_token(%__MODULE__{base_url: url}, credential), do: token_at_endpoint(url, credential)

  @spec token_at_endpoint(String.t() | nil, Credential.t() | nil) ::
          {:ok, String.t()} | {:error, :not_connected}
  defp token_at_endpoint(url, %Credential{
         env: %{
           "MINGA_GATEWAY_URL" => url,
           "MINGA_GATEWAY_TOKEN" => token,
           "MINGA_GATEWAY_CONNECTION" => id
         }
       })
       when is_binary(id) and byte_size(id) == 22 do
    if valid_token?(token), do: {:ok, token}, else: {:error, :not_connected}
  end

  defp token_at_endpoint(_url, _credential), do: {:error, :not_connected}

  @doc "Validates the wire format of a gateway's bearer token."
  @spec valid_token?(term()) :: boolean()
  def valid_token?(token) when is_binary(token) and byte_size(token) <= 16_384,
    do: Regex.match?(~r/\A[A-Za-z0-9._~+\/-]+=*\z/, token)

  def valid_token?(_token), do: false

  @doc "Checks that a gateway model ID can be shown and sent unchanged."
  @spec valid_model_id?(term()) :: boolean()
  def valid_model_id?(id) when is_binary(id),
    do: String.valid?(id) and String.trim(id) != "" and not Regex.match?(~r/[[:cntrl:]]/u, id)

  def valid_model_id?(_id), do: false

  @spec validate_name(String.t()) :: :ok | {:error, String.t()}
  defp validate_name(name) do
    if Regex.match?(~r/\A[a-z][a-z0-9_-]{0,55}\z/, name),
      do: :ok,
      else:
        {:error,
         "gateway names must start with a lowercase letter and use at most 56 lowercase letters, digits, underscores, or hyphens"}
  end

  @spec validate_url(term()) :: {:ok, String.t()} | {:error, String.t()}
  defp validate_url(url) when is_binary(url) do
    case URI.new(url) do
      {:ok,
       %URI{scheme: "https", host: host, port: port, userinfo: nil, query: nil, fragment: nil} =
           uri}
      when is_binary(host) and host != "" and port in 1..65_535 ->
        path = if uri.path, do: String.trim_trailing(uri.path, "/"), else: nil
        {:ok, URI.to_string(%{uri | host: String.downcase(host), path: path})}

      _invalid ->
        validate_url(nil)
    end
  end

  defp validate_url(_url),
    do: {:error, ":base_url must be an HTTPS URL without user info, a query, or a fragment"}
end
