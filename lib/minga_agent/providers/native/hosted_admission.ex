defmodule MingaAgent.Providers.Native.HostedAdmission do
  @moduledoc """
  Admission gate for hosted-route requests (OpenAI, Anthropic, Codex and other catalog providers via ReqLLM).

  The gate runs inside ReqLLM's per-request `on_finch_request` hook, which receives the `Finch.Request` after the provider has encoded the body and bound authentication, and before anything is sent. So the bytes it measures and digests are the bytes that go out: instructions, tool schemas, options, messages, tool calls and results, attachments and replay content, in the route's own wire format. A refused request raises `MingaAgent.Providers.Native.HostedAdmission.RefusedError`; ReqLLM turns that into a build failure without opening a connection, and `normalize_error/1` turns it back into `{:request_admission_refused, reason}`.

  The measurement carries two figures. The whole body is bounded at 2 bytes per token and kept as evidence. The admission decision uses the smallest request compaction could leave: everything outside the conversation (instructions, tool schemas, options and system messages) plus the single largest conversation item, estimated at pi's 4 characters per token. So a request is refused before it is sent only when one item cannot fit even after compaction. A conversation that has simply grown too long is compacted by Session before the request, and an overflow the estimate misses comes back from the provider as an error that Session recovers with one compaction and one retry.

  The output cap is read from the same body. A route whose transport deliberately strips the cap (Codex) is assessed as `:unenforced`, so the evidence never claims the policy reserve is enforced.

  Images are not measured by their encoded bytes on routes whose provider documents a per-image maximum: each image counts that maximum instead. Other providers keep the byte measure.
  """

  alias MingaAgent.ModelSelection.Policy.Limits
  alias MingaAgent.ModelSelection.Policy.RequestCapacity
  alias MingaAgent.ModelSelection.Route
  alias MingaAgent.Providers.Native.HostedAdmission.RefusedError

  # Documented per-image maxima after the provider's own resizing.
  # Anthropic: 4,784 visual tokens on the high-resolution tier (1,568 standard),
  #   https://platform.claude.com/docs/en/build-with-claude/vision
  # OpenAI: the largest documented family maximum, gpt-4o-mini's 2,833 + 5,667 x 8 tiles,
  #   https://developers.openai.com/api/docs/guides/images-vision
  @image_token_bounds %{anthropic: 4_784, openai: 48_169}

  # Routes whose pinned ReqLLM encoder removes the output cap from the body on purpose.
  @uncapped_routes [:openai_codex]

  # Wire shapes of an image content part: Anthropic, OpenAI Chat Completions, OpenAI Responses.
  @image_part_types ["image", "image_url", "input_image"]

  # Where each wire format keeps its conversation: Anthropic and OpenAI Chat Completions
  # (`messages`), OpenAI Responses (`input`) and Gemini (`contents`).
  @conversation_keys ["messages", "input", "contents"]

  # Roles whose items are instructions, not history that compaction can summarize.
  @fixed_roles ["system", "developer"]

  # pi's estimate: 4 characters per token, and an image at 4,800 characters when the provider
  # documents no per-image maximum.
  @estimate_bytes_per_token 4
  @estimated_image_tokens 1_200

  # Finch defines no `t/0`, and it is not in the PLT, so the hook's types stay local.
  @typedoc "The prepared request ReqLLM hands the `on_finch_request` hook."
  @type finch_request :: %Finch.Request{}

  @typedoc "A prepared request body, as `Finch.Request` carries it."
  @type body :: iodata() | {:stream, term()} | nil

  @typedoc "An authorize callback that receives the body digest and capacity evidence."
  @type authorize_fn :: (digest :: binary(), RequestCapacity.t() -> :ok | {:error, term()})

  @doc """
  Returns the `on_finch_request` hook that assesses the exact outbound request.

  The hook returns the request unchanged when `authorize` admits it, and raises `RefusedError` otherwise, so a refused request is never sent.
  """
  @spec finch_hook(Limits.t(), Route.request_provider(), authorize_fn()) ::
          (finch_request() -> finch_request())
  def finch_hook(%Limits{} = limits, provider, authorize) when is_function(authorize, 2) do
    fn %Finch.Request{body: body} = request ->
      case assess(limits, body, provider, authorize) do
        :ok -> request
        {:error, {:request_admission_refused, reason}} -> raise RefusedError, reason: reason
      end
    end
  end

  @doc """
  Assesses one encoded request body and delegates the admit/refuse decision.

  Measures an upper-bound token count from the body, reads the output cap the body carries, and calls `authorize` with the SHA-256 digest of the body and the capacity evidence. Returns `:ok` on admission or `{:error, {:request_admission_refused, reason}}` on refusal.
  """
  @spec assess(Limits.t(), body(), Route.request_provider(), authorize_fn()) ::
          :ok | {:error, {:request_admission_refused, term()}}
  def assess(%Limits{} = limits, body, provider, authorize) when is_function(authorize, 2) do
    {digest, measurement, cap} = measure(body, provider)

    case authorize.(digest, RequestCapacity.assess(limits, measurement, cap)) do
      :ok -> :ok
      {:error, reason} -> {:error, {:request_admission_refused, reason}}
    end
  end

  @doc """
  Refuses a hosted request whose selected stream transport would not run the `on_finch_request` hook.

  Only ReqLLM's Finch (SSE) transport calls the hook. A WebSocket or in-process transport would send the request without admission, so it is refused before dispatch rather than sent unchecked.
  """
  @spec check_transport(LLMDB.Model.t(), keyword()) ::
          :ok | {:error, {:request_admission_refused, term()}}
  def check_transport(%LLMDB.Model{} = model, opts) when is_list(opts) do
    case selected_transport(model, opts) do
      :http ->
        :ok

      _skips_hook ->
        {:error, {:request_admission_refused, {:unknown_input_size, :transport_skips_admission}}}
    end
  end

  # An explicit internal transport wins; otherwise the provider chooses, as ReqLLM's request plan does.
  @spec selected_transport(LLMDB.Model.t(), keyword()) :: atom() | {:error, term()}
  defp selected_transport(model, opts) do
    case Keyword.get(opts, :stream_transport, :http) do
      :http ->
        with {:ok, provider} <- ReqLLM.ProviderDispatch.get(model, :chat, stream: true),
             do: ReqLLM.Provider.Adapter.stream_transport(provider, model, opts)

      requested ->
        requested
    end
  end

  @doc "Turns ReqLLM's report of a refused build back into Minga's refusal; other errors pass through."
  @spec normalize_error(term()) :: term()
  def normalize_error(
        {:http_streaming_failed, {:build_request_failed, %RefusedError{reason: reason}}}
      ),
      do: {:request_admission_refused, reason}

  def normalize_error(reason), do: reason

  @doc """
  Returns an upper-bound token count derived from an encoded body.

  Every token in a JSON-encoded request body is assumed to occupy at least 2 bytes, because nearly every token is surrounded by JSON structural bytes (quotes, brackets, commas, colons). A tokenizer can still emit a single-byte token, for example one digit inside a long number, so this is a conservative bound in practice rather than a proven one.
  """
  @spec upper_bound_tokens(binary()) :: non_neg_integer()
  def upper_bound_tokens(body) when is_binary(body) do
    ceil(byte_size(body) / 2)
  end

  @spec measure(body(), Route.request_provider()) ::
          {binary(), RequestCapacity.input_measurement(), RequestCapacity.output_cap()}
  # A streamed body cannot be read without consuming it, so it is refused as unknown; the digest of
  # no bytes keeps the evidence well-formed so Session records the real reason.
  defp measure({:stream, _stream}, _provider),
    do: {:crypto.hash(:sha256, <<>>), {:unavailable, :streamed_body}, :omitted}

  defp measure(body, provider) do
    binary = IO.iodata_to_binary(body || "")
    digest = :crypto.hash(:sha256, binary)

    case JSON.decode(binary) do
      {:ok, %{} = decoded} ->
        measurement =
          {:upper_bound, tokens(binary, decoded, provider), smallest_request(decoded, provider)}

        {digest, measurement, output_cap(decoded, provider)}

      _invalid ->
        {digest, {:failed, :invalid_request_body}, :omitted}
    end
  end

  # With a documented per-image bound, images are measured as that bound instead of their bytes.
  @spec tokens(binary(), map(), Route.request_provider()) :: non_neg_integer()
  defp tokens(binary, decoded, provider) do
    case Map.fetch(@image_token_bounds, provider) do
      {:ok, bound} ->
        case strip_images(decoded, 0) do
          {_unchanged, 0} -> upper_bound_tokens(binary)
          {stripped, images} -> upper_bound_tokens(JSON.encode!(stripped)) + images * bound
        end

      :error ->
        upper_bound_tokens(binary)
    end
  end

  @doc """
  Estimates the smallest request compaction could leave from a decoded body: everything outside the conversation, plus the largest single conversation item.

  Instructions (`system` and `developer` items) stay with the fixed part, since compaction never removes them. Text is estimated at #{@estimate_bytes_per_token} bytes of JSON per token, and each image counts its provider's documented maximum or #{@estimated_image_tokens} tokens.
  """
  @spec smallest_request(map(), Route.request_provider()) :: non_neg_integer()
  def smallest_request(decoded, provider) when is_map(decoded) do
    {fixed, items} = split_conversation(decoded)
    largest = items |> Enum.map(&estimate_tokens(&1, provider)) |> Enum.max(fn -> 0 end)
    estimate_tokens(fixed, provider) + largest
  end

  @spec split_conversation(map()) :: {term(), [term()]}
  defp split_conversation(decoded) do
    case Enum.find(@conversation_keys, &is_list(Map.get(decoded, &1))) do
      nil ->
        {decoded, []}

      key ->
        {instructions, items} = Enum.split_with(Map.fetch!(decoded, key), &fixed_item?/1)
        {Map.put(decoded, key, instructions), items}
    end
  end

  @spec fixed_item?(term()) :: boolean()
  defp fixed_item?(%{"role" => role}) when role in @fixed_roles, do: true
  defp fixed_item?(_item), do: false

  @spec estimate_tokens(term(), Route.request_provider()) :: non_neg_integer()
  defp estimate_tokens(term, provider) do
    {stripped, images} = strip_images(term, 0)
    bytes = byte_size(JSON.encode!(stripped))

    div(bytes + @estimate_bytes_per_token - 1, @estimate_bytes_per_token) +
      images * image_tokens(provider)
  end

  @spec image_tokens(Route.request_provider()) :: pos_integer()
  defp image_tokens(provider), do: Map.get(@image_token_bounds, provider, @estimated_image_tokens)

  @spec strip_images(term(), non_neg_integer()) :: {term(), non_neg_integer()}
  defp strip_images(%{"type" => type}, count) when type in @image_part_types,
    do: {%{"type" => type}, count + 1}

  defp strip_images(%{} = map, count) do
    Enum.reduce(map, {%{}, count}, fn {key, value}, {acc, n} ->
      {value, n} = strip_images(value, n)
      {Map.put(acc, key, value), n}
    end)
  end

  defp strip_images(list, count) when is_list(list),
    do: Enum.map_reduce(list, count, &strip_images/2)

  defp strip_images(other, count), do: {other, count}

  @spec output_cap(map(), Route.request_provider()) :: RequestCapacity.output_cap()
  defp output_cap(decoded, provider) do
    case encoded_cap(decoded) do
      cap when is_integer(cap) and cap > 0 -> {:encoded, cap}
      _absent when provider in @uncapped_routes -> :unenforced
      _absent -> :omitted
    end
  end

  @spec encoded_cap(map()) :: term()
  defp encoded_cap(%{"max_tokens" => cap}), do: cap
  defp encoded_cap(%{"max_output_tokens" => cap}), do: cap
  defp encoded_cap(%{"max_completion_tokens" => cap}), do: cap
  defp encoded_cap(%{"generationConfig" => %{"maxOutputTokens" => cap}}), do: cap
  defp encoded_cap(_decoded), do: nil
end
