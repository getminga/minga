defmodule MingaAgent.ModelGateway.Route do
  @moduledoc "A gateway's contributed inference route. The native agent still owns execution and approvals."

  @behaviour MingaAgent.InferenceRoute

  alias MingaAgent.Credentials
  alias MingaAgent.Event.Error
  alias MingaAgent.InferenceRoute
  alias MingaAgent.InferenceRoute.{Model, Request, Response}
  alias MingaAgent.ModelGateway
  alias MingaAgent.ModelGateway.{Catalog, ChatCompletions}

  # A just-verified credential does not need another GET before users can pick its models.
  @fresh_seconds 30
  @default_reasoning_levels ["off"]

  @impl true
  @spec models(keyword()) :: [Model.t()]
  def models(config) do
    {_availability, models} = saved_catalog(config)
    models
  end

  @impl true
  @spec saved_catalog(keyword()) :: {InferenceRoute.availability(), [Model.t()]}
  def saved_catalog(config) do
    gateway = Keyword.fetch!(config, :model_gateway)
    opts = Keyword.fetch!(config, :credential_opts)

    with {:ok, credential} <- Credentials.route_credential(ModelGateway.route_id(gateway), opts),
         {:ok, token} <- ModelGateway.bound_token(gateway, credential) do
      {ids, _checked_at} = Credentials.gateway_catalog(gateway, credential, opts)
      {{:ready, gateway.base_url}, catalog_models(gateway, ids, token)}
    else
      {:error, :not_connected} ->
        {unavailable(gateway, :not_connected), []}

      {:error, {:route_unavailable, remedy}} ->
        {{:unavailable, :invalid_route_credential, remedy}, []}
    end
  end

  @impl true
  @spec discover(keyword(), InferenceRoute.route_credential()) ::
          {InferenceRoute.availability(), [Model.t()] | :keep_models}
  def discover(config, credential) do
    gateway = Keyword.fetch!(config, :model_gateway)

    case ModelGateway.bound_token(gateway, credential) do
      {:ok, token} ->
        opts = Keyword.fetch!(config, :credential_opts)
        {status, ids} = discover_catalog(gateway, credential, token, opts)
        {status, catalog_models(gateway, ids, token)}

      {:error, :not_connected} ->
        {unavailable(gateway, :not_connected), []}
    end
  end

  @spec discover_catalog(ModelGateway.t(), InferenceRoute.Credential.t(), String.t(), keyword()) ::
          {InferenceRoute.availability(), [String.t()]}
  defp discover_catalog(gateway, credential, token, opts) do
    {saved_ids, checked_at} = Credentials.gateway_catalog(gateway, credential, opts)
    age = System.system_time(:second) - checked_at
    ready = {:ready, gateway.base_url}

    if age in 0..@fresh_seconds do
      {ready, saved_ids}
    else
      case ModelGateway.fetch_catalog(gateway, token) do
        {:ok, ids} ->
          Credentials.remember_gateway_catalog(gateway, credential, ids, opts)
          {ready, ids}

        {:error, reason} ->
          {unavailable(gateway, reason), saved_ids}
      end
    end
  end

  @impl true
  @spec stream(Request.t()) :: {:ok, Response.t()} | {:error, term()}
  def stream(%Request{config: config, credential: credential} = request) do
    gateway = Keyword.fetch!(config, :model_gateway)

    with {:ok, token} <- ModelGateway.bound_token(gateway, credential),
         do: ChatCompletions.stream(gateway.base_url, token, request)
  end

  @impl true
  @spec classify_error(term()) :: {Error.kind(), String.t()}
  def classify_error(:not_connected),
    do: {:provider_error, "Open /model and connect this gateway before sending a prompt."}

  def classify_error(:unauthorized),
    do: {:provider_error, "The gateway rejected its token. Open /model and connect it again."}

  def classify_error(:invalid_stream),
    do: {:provider_error, "The gateway returned an invalid Chat Completions stream."}

  def classify_error(:timeout),
    do: {:timeout, "The model response timed out. Try again when you're ready."}

  def classify_error(:secret_echo),
    do:
      {:provider_error, "The gateway echoed its token in the reply. Minga stopped the response."}

  def classify_error(_reason),
    do:
      {:provider_error,
       "The gateway did not complete the request. Check the connection and retry."}

  @doc "Builds explicit per-model declarations for a gateway."
  @spec manual_models(term()) :: {:ok, %{String.t() => Model.t()}} | {:error, String.t()}
  def manual_models(models) when is_list(models) do
    limit = Catalog.max_ids()

    if Enum.count_until(models, limit + 1) > limit do
      {:error, ":models may contain at most #{limit} declarations per gateway"}
    else
      Enum.reduce_while(models, {:ok, %{}}, &add_manual_model/2)
    end
  end

  def manual_models(_models),
    do: {:error, ":models must be a list of {model_id, options} entries"}

  @spec add_manual_model(term(), {:ok, %{String.t() => Model.t()}}) ::
          {:cont, {:ok, %{String.t() => Model.t()}}} | {:halt, {:error, String.t()}}
  defp add_manual_model(entry, {:ok, acc}) do
    case manual_model(entry, acc) do
      {:ok, model} -> {:cont, {:ok, Map.put(acc, model.id, model)}}
      {:error, _reason} = error -> {:halt, error}
    end
  end

  @spec manual_model(term(), map()) :: {:ok, Model.t()} | {:error, String.t()}
  defp manual_model({id, opts}, models) when is_binary(id) and is_list(opts) do
    cond do
      not Catalog.valid_id?(id) or not Keyword.keyword?(opts) ->
        {:error,
         "each gateway model needs a nonblank model ID of at most #{Catalog.max_id_bytes()} UTF-8 bytes without control characters and a keyword list of options"}

      Map.has_key?(models, id) ->
        {:error, "each gateway model ID can be configured only once"}

      true ->
        case model(
               id,
               opts[:context_window],
               opts[:max_output],
               Keyword.get(opts, :tools, false),
               Keyword.get(opts, :reasoning_levels, @default_reasoning_levels)
             ) do
          {:ok, model} ->
            {:ok, model}

          {:error, _reason} ->
            {:error,
             "gateway models need :context_window and :max_output (positive integers, with :max_output smaller than :context_window), can set :tools to true or false, and can set :reasoning_levels to a nonempty list of thinking levels"}
        end
    end
  end

  defp manual_model(_entry, _models),
    do: {:error, "each gateway model must be a {model_id, options} entry"}

  @doc "Builds rows directly from the IDs verified for the exact connection."
  @spec verified_catalog(ModelGateway.t(), [String.t()], String.t()) :: [Model.t()]
  def verified_catalog(gateway, ids, token),
    do: catalog_models(gateway, Catalog.ids(ids, token), token)

  @spec catalog_models(ModelGateway.t(), [String.t()], String.t()) :: [Model.t()]
  defp catalog_models(gateway, ids, token) do
    manual = Map.reject(gateway.models, fn {id, _model} -> String.contains?(id, token) end)

    ids
    |> Enum.reduce(manual, fn id, models ->
      Map.put_new_lazy(models, id, fn -> discovered_model(id) end)
    end)
    |> Map.values()
    |> Enum.sort_by(& &1.id)
  end

  @spec discovered_model(String.t()) :: Model.t()
  defp discovered_model(id) do
    # /models supplies an ID, not evidence of tools or context limits.
    {:ok, model} = model(id, 32_768, 4_096, false, @default_reasoning_levels)
    model
  end

  @spec model(String.t(), term(), term(), term(), term()) ::
          {:ok, Model.t()} | {:error, Model.error()}
  defp model(id, context, output, tools, reasoning_levels)
       when is_integer(context) and is_integer(output) and output < context do
    Model.new(
      id: id,
      display_name: id,
      context_window: context,
      max_output: output,
      reasoning_levels: reasoning_levels,
      tools?: tools,
      images_in?: false,
      tool_result_images?: false,
      compaction: :native,
      usage: :tokens,
      cost: :metered
    )
  end

  defp model(_id, _context, _output, _tools, _reasoning_levels),
    do: {:error, {:invalid_model_field, :max_output}}

  @spec unavailable(ModelGateway.t(), ModelGateway.catalog_error() | :not_connected) ::
          InferenceRoute.availability()
  defp unavailable(gateway, :not_connected),
    do:
      {:unavailable, :not_connected, "Connect #{gateway.name} to #{gateway.base_url} in /model."}

  defp unavailable(gateway, :unauthorized),
    do:
      {:unavailable, :unauthorized,
       "#{gateway.name} rejected its token. Connect it again in /model."}

  defp unavailable(gateway, :invalid_catalog),
    do:
      {:unavailable, :invalid_catalog,
       "#{gateway.name} did not return a Chat Completions model list."}

  defp unavailable(gateway, :unavailable),
    do:
      {:unavailable, :unavailable,
       "Could not reach #{gateway.name}. Check the gateway and reopen /model."}
end
