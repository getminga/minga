defmodule MingaAgent.Providers.Native.InferenceRouteStream do
  @moduledoc """
  Starts one model stream through a contributed inference route.

  The route is looked up in the registry at request time, so a route removed after selection fails the request instead of falling back to another model. The calling process holds a `Minga.Extension.CodeLease` lease on the route's module for the whole stream: the lease is released when the stream finishes, halts, raises, or is cancelled, and when the consuming process exits. An extension that stops during a stream therefore keeps its code loaded until the stream ends. `InferenceRouteCancel` runs the route's own cancel once when Minga abandons the stream or its consumer exits early.
  """

  alias Minga.Extension.CodeLease
  alias MingaAgent.InferenceRouteRegistry
  alias MingaAgent.InferenceRouteRegistry.Entry
  alias MingaAgent.InferenceRoute.{Model, Request, Response}
  alias MingaAgent.ModelResolver
  alias MingaAgent.ModelSelection
  alias MingaAgent.Providers.Native.{InferenceRouteCancel, InferenceRouteRequest}
  alias MingaAgent.Providers.Native.InferenceRouteResponse
  alias ReqLLM.StreamResponse

  @estimate_bytes_per_token 4

  @typedoc "Failure before any stream exists."
  @type start_error ::
          {:inference_route_unavailable, String.t()}
          | {:inference_route_selection_invalid, String.t(), String.t()}
          | {:inference_route_failed, String.t(), term()}
          | {:request_admission_refused, term()}
          | InferenceRouteRequest.error()

  @doc """
  Looks up the route, translates the request, leases the route's code, and starts its stream.

  `llm_model` is the materialized model the native loop holds; it describes the translated stream response.
  """
  @spec start(
          GenServer.server(),
          String.t(),
          String.t(),
          LLMDB.Model.t(),
          [ReqLLM.Message.t()],
          keyword()
        ) :: {:ok, StreamResponse.t()} | {:error, term()}
  def start(registry, route_id, model_id, llm_model, messages, opts) do
    with {:ok, entry} <- fetch_route(registry, route_id),
         :ok <- validate_selection(entry, opts),
         {:ok, model} <- route_model(entry, model_id),
         {:ok, request} <-
           InferenceRouteRequest.build(
             model,
             messages,
             Keyword.put(opts, :route_config, entry.config)
           ),
         :ok <- admit_contributed(request, model, opts),
         {:ok, lease} <- lease(entry) do
      entry
      |> call_route(request)
      |> watch_cancel(route_id)
      |> translate(llm_model, messages)
      |> hold_lease(lease, route_id)
    end
  end

  @spec validate_selection(Entry.t(), keyword()) :: :ok | {:error, start_error()}
  defp validate_selection(%Entry{spec: %{id: route_id}} = entry, opts) do
    case Keyword.get(opts, :minga_model_selection) do
      %ModelSelection{} = selection ->
        selection_to_validate = ModelResolver.bind_initial_contributed_account(selection, entry)

        case ModelResolver.validate_contributed_selection(selection_to_validate, entry) do
          :ok -> :ok
          {:error, message} -> {:error, {:inference_route_selection_invalid, route_id, message}}
        end

      nil ->
        :ok
    end
  end

  @spec admit_contributed(Request.t(), Model.t(), keyword()) :: :ok | {:error, start_error()}
  defp admit_contributed(request, model, opts) do
    case Keyword.get(opts, :contributed_admission) do
      admission when is_function(admission, 4) ->
        binary = :erlang.term_to_binary({request.system, request.messages, request.tools})
        digest = :crypto.hash(:sha256, binary)
        tokens = ceil(byte_size(binary) / 2)
        smallest = smallest_contributed_tokens(request)
        cap = contributed_cap(request)

        case admission.(digest, {:upper_bound, tokens, smallest}, cap, model.context_window) do
          :ok -> :ok
          {:error, reason} -> {:error, {:request_admission_refused, reason}}
        end

      _none ->
        :ok
    end
  end

  @spec smallest_contributed_tokens(Request.t()) :: non_neg_integer()
  defp smallest_contributed_tokens(request) do
    fixed_bytes =
      :erlang.term_to_binary({request.system, request.tools, request.options}) |> byte_size()

    largest_message =
      request.messages
      |> Enum.map(&(&1 |> :erlang.term_to_binary() |> byte_size()))
      |> Enum.max(fn -> 0 end)

    div(fixed_bytes + largest_message + @estimate_bytes_per_token - 1, @estimate_bytes_per_token)
  end

  @spec contributed_cap(Request.t()) :: {:encoded, pos_integer()} | :unenforced
  defp contributed_cap(%Request{options: %{max_output_tokens: cap}})
       when is_integer(cap) and cap > 0,
       do: {:encoded, cap}

  defp contributed_cap(_request), do: :unenforced

  @spec fetch_route(GenServer.server(), String.t()) ::
          {:ok, Entry.t()} | {:error, start_error()}
  defp fetch_route(registry, route_id) do
    case InferenceRouteRegistry.lookup(registry, route_id) do
      {:ok, entry} -> {:ok, entry}
      {:error, :not_found} -> {:error, {:inference_route_unavailable, route_id}}
    end
  catch
    :exit, _reason -> {:error, {:inference_route_unavailable, route_id}}
  end

  @spec route_model(Entry.t(), String.t()) ::
          {:ok, MingaAgent.InferenceRoute.Model.t()} | {:error, start_error()}
  defp route_model(entry, model_id) do
    case Entry.model(entry, model_id) do
      {:ok, model} -> {:ok, model}
      {:error, :model_not_found} -> {:error, {:inference_route_unavailable, entry.spec.id}}
    end
  end

  @spec lease(Entry.t()) :: {:ok, CodeLease.t()} | {:error, start_error()}
  defp lease(%Entry{spec: spec}) do
    case CodeLease.lease(spec.source, spec.module, :inference_route) do
      {:ok, lease} -> {:ok, lease}
      {:error, reason} -> {:error, {:inference_route_failed, spec.id, {:code_lease, reason}}}
    end
  end

  @spec call_route(Entry.t(), MingaAgent.InferenceRoute.Request.t()) :: term()
  defp call_route(%Entry{spec: spec}, request) do
    spec.module.stream(request)
  rescue
    exception -> {:error, {:raised, Exception.message(exception)}}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  # The calling process consumes the stream, so its exit before the stream finishes cancels the route.
  @spec watch_cancel(term(), String.t()) :: term()
  defp watch_cancel({:ok, %Response{cancel: cancel} = response}, route_id)
       when is_function(cancel, 0) do
    watcher = InferenceRouteCancel.start(self(), cancel, route_id)

    {:ok, %{response | cancel: fn -> InferenceRouteCancel.cancel(watcher) end},
     fn -> InferenceRouteCancel.disarm(watcher) end}
  end

  defp watch_cancel(other, _route_id), do: other

  @spec translate(term(), LLMDB.Model.t(), [ReqLLM.Message.t()]) :: term()
  defp translate({:ok, response, finished}, llm_model, messages),
    do: InferenceRouteResponse.to_stream_response(response, llm_model, messages, finished)

  defp translate({:ok, response}, llm_model, messages),
    do: InferenceRouteResponse.to_stream_response(response, llm_model, messages)

  defp translate(other, _llm_model, _messages), do: other

  @spec hold_lease(term(), CodeLease.t(), String.t()) ::
          {:ok, StreamResponse.t()} | {:error, term()}
  defp hold_lease({:ok, %StreamResponse{} = response}, lease, _route_id) do
    release = fn -> CodeLease.release(lease) end

    stream =
      Stream.transform(
        response.stream,
        fn -> :ok end,
        fn chunk, acc -> {[chunk], acc} end,
        fn _acc -> release.() end
      )

    cancel = fn ->
      try do
        response.cancel.()
      after
        release.()
      end
    end

    {:ok, %{response | stream: stream, cancel: cancel}}
  end

  defp hold_lease({:error, reason}, lease, _route_id) do
    CodeLease.release(lease)
    {:error, reason}
  end

  defp hold_lease(other, lease, route_id) do
    CodeLease.release(lease)
    {:error, {:inference_route_failed, route_id, {:invalid_stream_return, other}}}
  end
end
