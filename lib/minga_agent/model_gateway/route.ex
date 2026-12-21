defmodule MingaAgent.ModelGateway.Route do
  @moduledoc "A gateway's contributed inference route. The native agent still owns execution and approvals."

  @behaviour MingaAgent.InferenceRoute

  alias MingaAgent.Credentials
  alias MingaAgent.Event.Error
  alias MingaAgent.InferenceRoute
  alias MingaAgent.InferenceRoute.{Model, Request, Response}
  alias MingaAgent.ModelGateway
  alias MingaAgent.ModelGateway.ChatCompletions

  # A just-verified credential does not need another GET before users can pick its models.
  @fresh_seconds 30

  @impl true
  @spec models(keyword()) :: [Model.t()]
  def models(config) do
    gateway = Keyword.fetch!(config, :model_gateway)
    opts = Keyword.fetch!(config, :credential_opts)

    case Credentials.route_credential(ModelGateway.route_id(gateway), opts) do
      {:ok, credential} ->
        {models, _status} = saved_catalog(gateway, credential, opts)
        models

      {:error, _reason} ->
        []
    end
  end

  @doc "Builds the model rows from the catalog verified for the exact credential."
  @spec saved_catalog(ModelGateway.t(), InferenceRoute.route_credential(), keyword()) ::
          {[Model.t()], InferenceRoute.availability()}
  def saved_catalog(gateway, credential, opts) do
    case ModelGateway.bound_token(gateway, credential) do
      {:ok, token} ->
        {ids, _checked_at} = Credentials.gateway_catalog(gateway, credential, opts)
        {catalog(gateway, ids, token), {:ready, gateway.base_url}}

      {:error, :not_connected} ->
        {[], unavailable(gateway, :not_connected)}
    end
  end

  @doc "Describes the saved binding without making a request or exposing the token."
  @spec binding_status(ModelGateway.t(), InferenceRoute.route_credential()) ::
          InferenceRoute.availability()
  def binding_status(gateway, credential) do
    case ModelGateway.bound_token(gateway, credential) do
      {:ok, _token} -> {:ready, gateway.base_url}
      {:error, :not_connected} -> unavailable(gateway, :not_connected)
    end
  end

  @impl true
  @spec discover(keyword(), InferenceRoute.route_credential()) ::
          {InferenceRoute.availability(), [Model.t()] | :keep_models}
  def discover(config, credential) do
    gateway = Keyword.fetch!(config, :model_gateway)

    with {:ok, token} <- ModelGateway.bound_token(gateway, credential),
         {:ok, ids} <-
           discover_catalog(gateway, credential, token, Keyword.fetch!(config, :credential_opts)) do
      {{:ready, gateway.base_url}, catalog(gateway, ids, token)}
    else
      {:error, :not_connected} -> {unavailable(gateway, :not_connected), []}
      {:error, reason} -> {unavailable(gateway, reason), :keep_models}
    end
  end

  @spec discover_catalog(ModelGateway.t(), InferenceRoute.Credential.t(), String.t(), keyword()) ::
          {:ok, [String.t()]} | {:error, ModelGateway.catalog_error()}
  defp discover_catalog(gateway, credential, token, opts) do
    {ids, checked_at} = Credentials.gateway_catalog(gateway, credential, opts)
    age = System.system_time(:second) - checked_at

    if age in 0..@fresh_seconds do
      {:ok, ids}
    else
      with {:ok, ids} <- ModelGateway.fetch_catalog(gateway, token) do
        Credentials.remember_gateway_catalog(gateway, credential, ids, opts)
        {:ok, ids}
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
    Enum.reduce_while(models, {:ok, %{}}, fn entry, {:ok, acc} ->
      case manual_model(entry, acc) do
        {:ok, model} -> {:cont, {:ok, Map.put(acc, model.id, model)}}
        {:error, _reason} = error -> {:halt, error}
      end
    end)
  end

  def manual_models(_models),
    do: {:error, ":models must be a list of {model_id, options} entries"}

  @spec manual_model(term(), map()) :: {:ok, Model.t()} | {:error, String.t()}
  defp manual_model({id, opts}, models) when is_binary(id) and is_list(opts) do
    cond do
      not ModelGateway.valid_model_id?(id) or not Keyword.keyword?(opts) ->
        {:error, "each gateway model needs a non-empty model ID and a keyword list of options"}

      Map.has_key?(models, id) ->
        {:error, "each gateway model ID can be configured only once"}

      true ->
        case model(id, opts[:context_window], opts[:max_output], Keyword.get(opts, :tools, false)) do
          {:ok, model} ->
            {:ok, model}

          {:error, _reason} ->
            {:error,
             "gateway models need :context_window and :max_output (positive integers, with :max_output smaller than :context_window) and can set :tools to true or false"}
        end
    end
  end

  defp manual_model(_entry, _models),
    do: {:error, "each gateway model must be a {model_id, options} entry"}

  @spec catalog(ModelGateway.t(), [String.t()], String.t()) :: [Model.t()]
  defp catalog(gateway, ids, token) do
    ids
    |> Enum.reduce(gateway.models, fn id, models ->
      Map.put_new_lazy(models, id, fn -> discovered_model(id) end)
    end)
    |> Map.values()
    |> Enum.reject(&String.contains?(&1.id, token))
    |> Enum.sort_by(& &1.id)
  end

  @spec discovered_model(String.t()) :: Model.t()
  defp discovered_model(id) do
    # /models advertises only an ID. An exact OpenAI ID can use the bundled catalog's policy;
    # an alias or unknown ID stays text-only, with a local budget rather than a claimed limit.
    case LLMDB.model(:openai, id) do
      {:ok, %LLMDB.Model{id: ^id, limits: %{context: context, output: output}} = entry}
      when is_integer(context) and is_integer(output) and output > 0 and context > output ->
        {:ok, model} = model(id, context, output, entry.capabilities[:tools][:enabled] == true)
        model

      _unknown ->
        {:ok, model} = model(id, 32_768, 4_096, false)
        model
    end
  end

  @spec model(String.t(), term(), term(), term()) :: {:ok, Model.t()} | {:error, Model.error()}
  defp model(id, context, output, tools)
       when is_integer(context) and is_integer(output) and output < context do
    Model.new(
      id: id,
      display_name: id,
      context_window: context,
      max_output: output,
      reasoning_levels: ["off"],
      tools?: tools,
      images_in?: false,
      tool_result_images?: false,
      compaction: :native,
      usage: :tokens,
      cost: :metered
    )
  end

  defp model(_id, _context, _output, _tools), do: {:error, {:invalid_model_field, :max_output}}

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
