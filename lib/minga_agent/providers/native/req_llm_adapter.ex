defmodule MingaAgent.Providers.Native.ReqLLMAdapter do
  @moduledoc """
  ReqLLM-specific adapter helpers for the native provider.

  `MingaAgent.Providers.Native` owns orchestration policy: turn flow, retry, cost, compaction, approvals, tool coordination, context updates, and event normalization. This module owns the ReqLLM-shaped details needed to make one provider request and decode one provider response.
  """

  alias MingaAgent.Config, as: AgentConfig
  alias MingaAgent.InferenceRouteRegistry
  alias MingaAgent.Providers.Apple
  alias MingaAgent.Providers.Native.HostedAdmission
  alias MingaAgent.Providers.Native.InferenceRouteStream
  alias MingaAgent.Providers.Native.ServerCompaction
  alias MingaAgent.Providers.Native.ReqLLMAdapter.ToolCall
  alias MingaAgent.ModelSelection
  alias MingaAgent.ModelSelection.Credential.OAuth
  alias MingaAgent.Providers.Native.ReqLLMAdapter.TurnResult
  alias MingaAgent.Session.PortableHistory
  alias MingaAgent.Tool.Spec, as: ToolSpec
  alias MingaAgent.Tool.Output
  alias ReqLLM.Message
  alias ReqLLM.Response
  alias ReqLLM.StreamResponse
  alias ReqLLM.Tool
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.ToolCall, as: ReqLLMToolCall

  @typedoc "Streaming LLM client compatible with ReqLLM.stream_text/3."
  @type llm_client :: (LLMDB.Model.t(), [ReqLLM.Message.t()], keyword() ->
                         {:ok, StreamResponse.t()} | {:error, term()})

  @typedoc "Neutralized tool-call payload emitted by ReqLLM streaming."
  @type tool_call :: ToolCall.t()

  @typedoc "Raw ReqLLM usage payload before Native normalizes it into TurnUsage."
  @type raw_usage :: %{
          optional(:input_tokens) => non_neg_integer(),
          optional(:output_tokens) => non_neg_integer(),
          optional(:input) => non_neg_integer(),
          optional(:output) => non_neg_integer(),
          optional(:cache_read_input_tokens) => non_neg_integer(),
          optional(:cache_creation_input_tokens) => non_neg_integer(),
          optional(:cached_input) => non_neg_integer(),
          optional(:cached_tokens) => non_neg_integer(),
          optional(:cache_creation) => non_neg_integer(),
          optional(:cache_creation_tokens) => non_neg_integer(),
          optional(:cache_read) => non_neg_integer(),
          optional(:cache_write) => non_neg_integer(),
          optional(:input_includes_cached) => boolean(),
          optional(:total_cost) => number(),
          optional(:cost) => number()
        }

  @default_stream_idle_timeout_ms 300_000
  @idle_receive_grace_ms 5_000
  @watchdog_open 0
  @watchdog_finished 1
  @watchdog_timed_out 2

  @typedoc "Idle stream timeout in milliseconds, or `:infinity` to disable."
  @type stream_idle_timeout :: pos_integer() | :infinity

  @typedoc "Deterministic clock handle `{owner_pid, atomics_ref}` used in tests."
  @type stream_idle_clock :: {pid(), :atomics.atomics_ref()} | nil

  @typedoc "Callbacks and stream timeout options used while streaming a provider response."
  @type stream_callbacks :: [
          on_chunk: (ReqLLM.StreamChunk.t() -> term()),
          on_text: (String.t() -> term()),
          on_thinking: (String.t() -> term()),
          on_tool_call: (tool_call() -> term()),
          idle_timeout_ms: stream_idle_timeout(),
          idle_clock: stream_idle_clock()
        ]

  @typep idle_watchdog :: %{
           pid: pid(),
           monitor: reference(),
           tag: reference(),
           state_cell: :atomics.atomics_ref(),
           clock: stream_idle_clock()
         }

  @typep content_event ::
           {:text | :thinking, [String.t()], map()} | {:content_part, ContentPart.t()}
  @typep stream_accumulator :: [content_event()]

  @typedoc "Decoded result from one provider response."
  @type turn_result :: TurnResult.t()

  @thinking_efforts %{
    "none" => :none,
    "minimal" => :minimal,
    "low" => :low,
    "medium" => :medium,
    "high" => :high,
    "xhigh" => :xhigh,
    "max" => :max
  }

  @doc """
  Returns the default streaming client: the on-device helper for Apple's system model, ReqLLM for every other model.

  A provider started with its own client asks that client for every model, Apple's included, so a test never reaches the host's Apple Intelligence.
  """
  @spec default_client() :: llm_client()
  def default_client, do: &__MODULE__.default_stream/3

  @doc "Streams one request from the model's own transport. See `default_client/0`."
  @spec default_stream(LLMDB.Model.t(), [ReqLLM.Message.t()], keyword()) ::
          {:ok, StreamResponse.t()} | {:error, term()}
  def default_stream(%LLMDB.Model{provider: :apple, id: "system"} = model, messages, opts) do
    case Apple.availability() do
      {:ok, _context} -> Apple.stream_text(model, messages, opts)
      {:error, reason} -> {:error, {:apple_unavailable, reason}}
    end
  end

  def default_stream(%LLMDB.Model{} = model, messages, opts),
    do: ReqLLM.stream_text(model, messages, opts)

  @doc "Validates an already-resolved model selection before ReqLLM sees it."
  @spec validate_selection(ModelSelection.t()) ::
          :ok | {:error, String.t(), :invalid_selection}
  def validate_selection(%ModelSelection{
        request_model: %LLMDB.Model{},
        route: %{execution: %{supported: true}}
      }),
      do: :ok

  def validate_selection(%ModelSelection{}) do
    {:error, "The selected model route is incomplete. Open /model and choose the route again.",
     :invalid_selection}
  end

  @doc "Builds a callback-free provider tool from a spec and its declaration origin."
  @spec tool(ToolSpec.t(), :local | :registry) :: Tool.t()
  def tool(%ToolSpec{} = spec, origin) do
    options = %{
      minga_registry_tool: true,
      minga_tool_spec: spec,
      source: inspect(spec.source)
    }

    options =
      case origin do
        :local -> Map.put(options, :minga_local_tool, true)
        :registry -> options
      end

    {strict, provider_options} = spec_wire_options(spec, options)

    %Tool{
      name: spec.name,
      description: spec.description,
      parameter_schema: spec.parameter_schema,
      provider_options: provider_options,
      callback: nil,
      compiled: nil,
      strict: strict
    }
  end

  @spec spec_wire_options(ToolSpec.t(), map()) :: {boolean(), map()}
  defp spec_wire_options(%ToolSpec{metadata: %{sdk_input: tool}}, options),
    do: {tool.strict, Map.put(options, :minga_schema_options, tool.provider_options)}

  defp spec_wire_options(%ToolSpec{}, options), do: {false, options}

  @doc "Projects canonical and legitimate local tools to callback-free advertised declarations."
  @spec declarations([Tool.t()]) :: [map()]
  def declarations(tools) do
    tools |> Enum.map(&declaration/1) |> Enum.sort_by(& &1.name)
  end

  @doc "Projects a single declaration, retaining all adapter-visible options."
  @spec declaration(Tool.t()) :: map()
  def declaration(%Tool{} = tool) do
    schema = Tool.to_json_schema(tool)
    {source, options} = declaration_source(tool)

    %{
      name: tool.name,
      description: tool.description,
      parameter_schema: get_in(schema, ["function", "parameters"]),
      strict: tool.strict,
      provider_options: options,
      source: source
    }
  end

  @doc "Builds SDK advertisement values without executable callbacks or captured validators."
  @spec advertised_tools(MingaAgent.Session.Prefix.t() | [map()]) :: [Tool.t()]
  def advertised_tools(%MingaAgent.Session.Prefix{schemas: schemas}),
    do: advertised_tools(schemas)

  def advertised_tools(schemas) when is_list(schemas) do
    Enum.map(schemas, fn schema ->
      %Tool{
        name: schema.name,
        description: schema.description,
        parameter_schema: schema.parameter_schema,
        strict: schema.strict,
        provider_options: schema.provider_options,
        callback: nil,
        compiled: nil
      }
    end)
  end

  @spec declaration_source(Tool.t()) :: {term(), map() | keyword()}
  defp declaration_source(%Tool{
         name: name,
         provider_options: %{minga_local_tool: true} = options
       }),
       do: {{:local, name}, schema_options(options)}

  defp declaration_source(%Tool{
         provider_options: %{minga_tool_spec: %ToolSpec{} = spec} = options
       }),
       do: {durable_source(spec.source), schema_options(options)}

  defp declaration_source(%Tool{} = tool), do: {{:local, tool.name}, tool.provider_options}

  @spec durable_source(ToolSpec.source()) :: atom() | {atom(), String.t()}
  defp durable_source({tag, owner}) when is_atom(owner), do: {tag, Atom.to_string(owner)}
  defp durable_source(source), do: source

  @spec schema_options(map()) :: map() | keyword()
  defp schema_options(%{minga_schema_options: options}), do: options

  defp schema_options(options),
    do:
      Map.drop(
        options,
        [:minga_local_tool, :minga_registry_tool, :minga_tool_spec, :source]
      )

  @doc "Builds request-local options from one immutable resolved selection."
  @spec stream_opts(ModelSelection.t(), [Tool.t()], AgentConfig.t(), keyword()) ::
          {:ok, keyword()}
  def stream_opts(
        %ModelSelection{} = selection,
        tools,
        %AgentConfig{} = config,
        auth_opts
      ) do
    opts = [
      tools: tools,
      max_tokens: selection.policy.limits.request_output,
      max_retries: 0
    ]

    opts =
      opts
      |> Keyword.merge(auth_opts)
      |> maybe_add_prompt_cache(selection.route.request_provider, config)
      |> maybe_add_codex_originator(selection)
      |> maybe_add_reasoning_effort(selection.policy.reasoning.effort)

    {:ok, opts}
  end

  @doc "Applies stream idle and socket receive timeout budgets to hosted ReqLLM options."
  @spec put_idle_budget(keyword(), stream_idle_timeout()) :: keyword()
  def put_idle_budget(opts, :infinity) do
    opts
    |> Keyword.put(:stream_idle_timeout, :infinity)
    |> Keyword.put(:receive_timeout, :infinity)
  end

  def put_idle_budget(opts, timeout_ms) when is_integer(timeout_ms) and timeout_ms > 0 do
    opts
    |> Keyword.put(:stream_idle_timeout, :infinity)
    |> Keyword.put(:receive_timeout, timeout_ms + @idle_receive_grace_ms)
  end

  @doc "Runs one ReqLLM streaming request attempt. Retry ownership stays in Native."
  @spec stream(llm_client(), LLMDB.Model.t(), [ReqLLM.Message.t()], keyword()) ::
          {:ok, StreamResponse.t()} | {:error, term()}
  def stream(_llm_client, %LLMDB.Model{provider: :apple, id: id}, _messages, _opts)
      when id != "system",
      do: {:error, :invalid_apple_route}

  # Contributed routes run through their registered module and receive only Minga-owned values.
  def stream(
        _llm_client,
        %LLMDB.Model{
          provider: :contributed,
          extra: %{inference_route: %{route_id: route_id, model_id: model_id}}
        } = model,
        messages,
        opts
      ) do
    {registry, opts} = Keyword.pop(opts, :inference_routes, InferenceRouteRegistry)
    InferenceRouteStream.start(registry, route_id, model_id, model, messages, opts)
  end

  def stream(llm_client, %LLMDB.Model{} = model, messages, opts)
      when is_function(llm_client, 3) do
    llm_client.(model, messages, opts)
  end

  @doc "Projects host-private metadata out of one transient SDK message."
  @spec request_message(Message.t()) :: Message.t()
  def request_message(%Message{role: :tool, metadata: metadata} = message) do
    private_keys =
      case metadata do
        %{output: output} when is_struct(output, Output) or is_nil(output) ->
          [
            :output,
            :minga_effect_status,
            :image_tool_result_delivery,
            :tool_outcome,
            :tool_outcome_reason
          ]

        _provider_output ->
          [:minga_effect_status, :image_tool_result_delivery, :tool_outcome, :tool_outcome_reason]
      end

    projected = Map.drop(metadata, private_keys)

    if projected === metadata do
      message
    else
      %{message | metadata: projected}
    end
  end

  def request_message(%Message{} = message),
    do: PortableHistory.without_gateway_provenance(message)

  @doc "Processes a ReqLLM stream response into a neutral turn result."
  @spec process_stream(StreamResponse.t(), stream_callbacks()) ::
          {:ok, turn_result()} | {:error, term(), String.t()}
  def process_stream(%StreamResponse{} = stream_response, callbacks \\ []) do
    idle_timeout_ms = Keyword.get(callbacks, :idle_timeout_ms, @default_stream_idle_timeout_ms)
    idle_clock = Keyword.get(callbacks, :idle_clock)
    watchdog = start_idle_watchdog(stream_response.cancel, idle_timeout_ms, idle_clock)
    {:ok, accumulator} = Agent.start_link(fn -> [] end)

    try do
      result =
        StreamResponse.process_stream(stream_response,
          on_chunk: fn chunk ->
            if semantic_progress_chunk?(chunk), do: notify_watchdog_progress(watchdog)
            run_callback(callbacks, :on_chunk, chunk)
            record_content_chunk(accumulator, chunk)
          end,
          on_result: fn text ->
            run_callback(callbacks, :on_text, text)
          end,
          on_thinking: fn text ->
            run_callback(callbacks, :on_thinking, text)
          end,
          on_tool_call: fn chunk ->
            run_callback(callbacks, :on_tool_call, tool_call_chunk_to_map(chunk))
          end
        )

      content_events = Agent.get(accumulator, & &1)
      finalize_stream_result(result, content_events, watchdog, idle_timeout_ms)
    after
      stop_idle_watchdog(watchdog)

      if Process.alive?(accumulator) do
        Agent.stop(accumulator)
      end
    end
  end

  @doc "Returns true when a ReqLLM stream chunk represents semantic model progress."
  @spec semantic_progress_chunk?(term()) :: boolean()
  def semantic_progress_chunk?(%ReqLLM.StreamChunk{type: type})
      when type in [:content, :content_part, :thinking, :tool_call],
      do: true

  def semantic_progress_chunk?(%ReqLLM.StreamChunk{type: :meta, metadata: metadata})
      when is_map(metadata) do
    map_size(metadata) > 0 and
      Map.get(metadata, :keepalive?) != true and Map.get(metadata, "keepalive?") != true
  end

  def semantic_progress_chunk?(_chunk), do: false

  @spec record_content_chunk(pid(), ReqLLM.StreamChunk.t()) :: :ok
  defp record_content_chunk(_accumulator, %ReqLLM.StreamChunk{metadata: %{stream_only?: true}}),
    do: :ok

  defp record_content_chunk(accumulator, %ReqLLM.StreamChunk{type: type} = chunk)
       when type in [:content, :thinking, :content_part] do
    Agent.update(accumulator, &accumulate_content_chunk(&1, chunk))
  end

  defp record_content_chunk(_accumulator, _chunk), do: :ok

  @spec finalize_stream_result(
          {:ok, Response.t()} | {:error, term()},
          [content_event()],
          idle_watchdog() | nil,
          stream_idle_timeout()
        ) :: {:ok, turn_result()} | {:error, term(), String.t()}
  defp finalize_stream_result(result, content_events, watchdog, idle_timeout_ms) do
    if watchdog_timed_out?(watchdog),
      do: {:error, {:stream_idle_timeout, idle_timeout_ms}, partial_text(content_events)},
      else: finalize_completed_stream(result, content_events)
  end

  @spec finalize_completed_stream(
          {:ok, Response.t()} | {:error, term()},
          [content_event()]
        ) :: {:ok, turn_result()} | {:error, term(), String.t()}
  defp finalize_completed_stream({:ok, response}, content_events) do
    case response_to_turn_result(response, content_events) do
      {:ok, turn_result} -> {:ok, turn_result}
      {:error, reason} -> {:error, reason, partial_text(content_events)}
    end
  end

  defp finalize_completed_stream({:error, reason}, content_events),
    do: {:error, reason, partial_text(content_events)}

  @spec start_idle_watchdog((-> term()), stream_idle_timeout(), stream_idle_clock()) ::
          idle_watchdog() | nil
  defp start_idle_watchdog(_cancel, :infinity, nil), do: nil

  defp start_idle_watchdog(cancel, timeout_ms, clock) when is_function(cancel, 0) do
    consumer = self()
    tag = make_ref()
    state_cell = :atomics.new(1, [])

    pid =
      spawn(fn ->
        consumer_ref = Process.monitor(consumer)
        deadline = stream_deadline(timeout_ms, clock)

        if is_tuple(clock) do
          {owner, clock_ref} = clock
          send(owner, {clock_ref, :stream_clock_ready, self()})
        end

        watchdog_loop(
          consumer_ref,
          consumer,
          tag,
          cancel,
          state_cell,
          timeout_ms,
          clock,
          deadline
        )
      end)

    %{pid: pid, monitor: Process.monitor(pid), tag: tag, state_cell: state_cell, clock: clock}
  end

  @spec notify_watchdog_progress(idle_watchdog() | nil) :: :ok
  defp notify_watchdog_progress(nil), do: :ok

  defp notify_watchdog_progress(%{pid: pid, tag: tag, clock: nil}) do
    send(pid, {tag, :progress, stream_clock_now(nil)})
    :ok
  end

  defp notify_watchdog_progress(%{pid: pid, monitor: monitor, tag: tag, clock: clock}) do
    ack = make_ref()
    send(pid, {tag, :progress, stream_clock_now(clock), self(), ack})

    receive do
      {^ack, :progress_recorded} -> :ok
      {:DOWN, ^monitor, :process, ^pid, _reason} -> :ok
    end
  end

  @spec watchdog_timed_out?(idle_watchdog() | nil) :: boolean()
  defp watchdog_timed_out?(nil), do: false

  defp watchdog_timed_out?(%{state_cell: cell}),
    do: :atomics.get(cell, 1) == @watchdog_timed_out

  @spec stop_idle_watchdog(idle_watchdog() | nil) :: :ok
  defp stop_idle_watchdog(nil), do: :ok

  defp stop_idle_watchdog(%{pid: pid, monitor: monitor, tag: tag, state_cell: cell}) do
    _won? = :atomics.compare_exchange(cell, 1, @watchdog_open, @watchdog_finished)
    send(pid, {tag, :done})

    receive do
      {:DOWN, ^monitor, :process, ^pid, _reason} -> :ok
    end
  end

  @spec watchdog_loop(
          reference(),
          pid(),
          reference(),
          (-> term()),
          :atomics.atomics_ref(),
          stream_idle_timeout(),
          stream_idle_clock(),
          integer() | :infinity
        ) :: :ok
  defp watchdog_loop(
         consumer_ref,
         consumer,
         tag,
         cancel,
         state_cell,
         timeout_ms,
         clock,
         deadline
       ) do
    timeout = stream_receive_timeout(deadline, clock)

    receive do
      {^tag, :progress, progress_at} ->
        next_deadline = stream_deadline_at(timeout_ms, progress_at)

        watchdog_loop(
          consumer_ref,
          consumer,
          tag,
          cancel,
          state_cell,
          timeout_ms,
          clock,
          next_deadline
        )

      {^tag, :progress, progress_at, caller, ack} ->
        next_deadline = stream_deadline_at(timeout_ms, progress_at)
        send(caller, {ack, :progress_recorded})

        watchdog_loop(
          consumer_ref,
          consumer,
          tag,
          cancel,
          state_cell,
          timeout_ms,
          clock,
          next_deadline
        )

      {^tag, :done} ->
        :ok

      {:DOWN, ^consumer_ref, :process, ^consumer, _reason} ->
        :ok

      {:advance_stream_clock, owner, now, ack}
      when is_tuple(clock) and owner == elem(clock, 0) ->
        if deadline != :infinity and now >= deadline do
          send(owner, {ack, :stream_clock_advanced, :expired})
          expire_idle_watchdog(state_cell, cancel)
        else
          remaining = if deadline == :infinity, do: :infinity, else: deadline - now
          send(owner, {ack, :stream_clock_advanced, remaining})

          watchdog_loop(
            consumer_ref,
            consumer,
            tag,
            cancel,
            state_cell,
            timeout_ms,
            clock,
            deadline
          )
        end
    after
      timeout ->
        expire_idle_watchdog(state_cell, cancel)
    end
  end

  @spec expire_idle_watchdog(:atomics.atomics_ref(), (-> term())) :: :ok
  defp expire_idle_watchdog(state_cell, cancel) do
    if :atomics.compare_exchange(state_cell, 1, @watchdog_open, @watchdog_timed_out) == :ok do
      safe_cancel(cancel)
    end

    :ok
  end

  @spec safe_cancel((-> term())) :: :ok
  defp safe_cancel(cancel) do
    cancel.()
    :ok
  rescue
    _exception -> :ok
  catch
    _kind, _reason -> :ok
  end

  @spec stream_deadline(stream_idle_timeout(), stream_idle_clock()) :: integer() | :infinity
  defp stream_deadline(:infinity, _clock), do: :infinity

  defp stream_deadline(timeout_ms, clock) when is_integer(timeout_ms),
    do: stream_clock_now(clock) + timeout_ms

  @spec stream_deadline_at(stream_idle_timeout(), integer()) :: integer() | :infinity
  defp stream_deadline_at(:infinity, _now), do: :infinity
  defp stream_deadline_at(timeout_ms, now) when is_integer(timeout_ms), do: now + timeout_ms

  @spec stream_clock_now(stream_idle_clock()) :: integer()
  defp stream_clock_now(nil), do: System.monotonic_time(:millisecond)
  defp stream_clock_now({_owner, clock}), do: :atomics.get(clock, 1)

  @spec stream_receive_timeout(integer() | :infinity, stream_idle_clock()) :: timeout()
  defp stream_receive_timeout(:infinity, _clock), do: :infinity
  defp stream_receive_timeout(_deadline, {_owner, _clock}), do: :infinity

  defp stream_receive_timeout(deadline, nil),
    do: max(deadline - System.monotonic_time(:millisecond), 0)

  @spec accumulate_content_chunk(stream_accumulator(), ReqLLM.StreamChunk.t()) ::
          stream_accumulator()
  defp accumulate_content_chunk(
         content_events,
         %ReqLLM.StreamChunk{type: :content, text: text, metadata: metadata}
       )
       when is_binary(text) do
    append_ordered_content(content_events, {:text, text, metadata})
  end

  defp accumulate_content_chunk(
         accumulator,
         %ReqLLM.StreamChunk{type: :thinking, text: text, metadata: metadata}
       )
       when is_binary(text) do
    append_ordered_content(accumulator, {:thinking, text, metadata})
  end

  defp accumulate_content_chunk(
         content_events,
         %ReqLLM.StreamChunk{type: :content_part, content_part: %ContentPart{} = part}
       ) do
    [{:content_part, part} | content_events]
  end

  defp accumulate_content_chunk(accumulator, _chunk), do: accumulator

  @spec append_ordered_content(
          stream_accumulator(),
          {:text | :thinking, String.t(), map()}
        ) :: stream_accumulator()
  defp append_ordered_content(events, {type, text, metadata}) do
    case events do
      [{event_type, texts, event_metadata} | rest]
      when event_type == type and event_metadata == metadata ->
        [{type, [text | texts], metadata} | rest]

      _other ->
        [{type, [text], metadata} | events]
    end
  end

  @spec ordered_content([content_event()], [term()]) :: [term()]
  defp ordered_content([], fallback), do: fallback

  defp ordered_content(content_events, fallback) do
    events = Enum.reverse(content_events)
    event_types = Enum.map(events, &content_event_type/1)
    fallback_types = Enum.map(fallback, &content_part_type/1)

    if event_types == fallback_types do
      if text_metadata_missing?(events, fallback) do
        Enum.map(events, &content_event_to_part/1)
      else
        fallback
      end
    else
      reorder_content_if_safe(events, fallback, event_types, fallback_types)
    end
  end

  @spec text_metadata_missing?([content_event()], [term()]) :: boolean()
  defp text_metadata_missing?(events, fallback) do
    Enum.zip(events, fallback)
    |> Enum.any?(fn
      {{:text, _chunks, metadata}, %ContentPart{type: :text, metadata: stored}} ->
        metadata != stored

      {{:thinking, _chunks, metadata}, %ContentPart{type: :thinking, metadata: stored}} ->
        metadata != stored

      _other ->
        false
    end)
  end

  @spec reorder_content_if_safe([content_event()], [term()], [atom()], [atom()]) :: [term()]
  defp reorder_content_if_safe(events, fallback, event_types, fallback_types) do
    case {text_thinking_types?(event_types), text_thinking_types?(fallback_types)} do
      {true, true} ->
        Enum.map(events, &content_event_to_part/1)

      {false, false} ->
        reorder_matching_content(events, fallback, event_types, fallback_types)

      _different_content ->
        fallback
    end
  end

  @spec reorder_matching_content([content_event()], [term()], [atom()], [atom()]) :: [term()]
  defp reorder_matching_content(events, fallback, event_types, fallback_types) do
    if Enum.frequencies(event_types) == Enum.frequencies(fallback_types) do
      ordered = Enum.map(events, &content_event_to_part/1)
      if Enum.frequencies(ordered) == Enum.frequencies(fallback), do: ordered, else: fallback
    else
      fallback
    end
  end

  @spec content_event_type(content_event()) :: atom()
  defp content_event_type({:text, _chunks, _metadata}), do: :text
  defp content_event_type({:thinking, _chunks, _metadata}), do: :thinking
  defp content_event_type({:content_part, part}), do: part.type

  @spec content_part_type(term()) :: atom()
  defp content_part_type(%{type: type}) when is_atom(type), do: type
  defp content_part_type(_part), do: :unknown

  @spec text_thinking_types?([atom()]) :: boolean()
  defp text_thinking_types?(types), do: Enum.all?(types, &(&1 in [:text, :thinking]))

  @spec content_event_to_part(content_event()) :: ContentPart.t()
  defp content_event_to_part({:text, chunks, metadata}) do
    ContentPart.text(chunks |> Enum.reverse() |> IO.iodata_to_binary(), metadata)
  end

  defp content_event_to_part({:thinking, chunks, metadata}) do
    ContentPart.thinking(chunks |> Enum.reverse() |> IO.iodata_to_binary(), metadata)
  end

  defp content_event_to_part({:content_part, part}), do: part

  @doc """
  Builds the summary callback expected by the compaction subsystem.

  `summary_opts` runs once per summary request and its options are added to that request; contributed routes receive their registry and a fresh `:summary` conversation identity this way, and other routes receive their request admission. A hosted request that carries the `on_finch_request` admission hook is refused before dispatch when its transport would skip the hook, and a refusal comes back as `{:request_admission_refused, reason}`.
  """
  @spec summary_client(
          llm_client(),
          ModelSelection.t(),
          AgentConfig.t(),
          (-> {:ok, keyword()} | {:error, term()}),
          (-> keyword())
        ) :: MingaAgent.Compaction.summarize_fn()
  def summary_client(
        llm_client,
        %ModelSelection{} = selection,
        %AgentConfig{} = config,
        authentication,
        summary_opts \\ fn -> [] end
      ) do
    fn messages, opts ->
      with {:ok, auth_opts} <- authentication.(),
           request_opts =
             opts
             |> Keyword.take([:max_tokens])
             |> limit_summary_tokens(selection.policy.limits.request_output)
             |> Keyword.merge(auth_opts)
             |> Keyword.put(:max_retries, 0)
             |> maybe_add_prompt_cache(selection.route.request_provider, config)
             |> maybe_add_codex_originator(selection)
             |> Keyword.merge(summary_opts.()),
           :ok <- summary_transport(selection.request_model, request_opts),
           {:ok, stream_response} <-
             stream(llm_client, selection.request_model, messages, request_opts),
           {:ok, response} <- StreamResponse.process_stream(stream_response),
           :ok <- complete_summary(response) do
        {:ok, Response.text(response) || "", summary_usage(response)}
      else
        {:error, reason} -> {:error, HostedAdmission.normalize_error(reason)}
      end
    end
  end

  @typedoc "Runs one server-side compaction over the messages the model reads (see `server_compaction_client/6`)."
  @type server_compact_fn :: ([Message.t()] ->
                                {:ok, Message.t(), non_neg_integer(), map()} | {:error, term()})

  @doc """
  Builds the server-side compaction callback for an OpenAI or Codex Responses route (`MingaAgent.Providers.Native.ServerCompaction`).

  The request is an ordinary turn request on the route, with the route's tools, reasoning and credentials, plus the `compaction_trigger` item; it goes through the same `summary_opts` admission as a summary request. The callback returns the replacement message, the estimated tokens of the history it replays, and the request's usage.
  """
  @spec server_compaction_client(
          llm_client(),
          ModelSelection.t(),
          AgentConfig.t(),
          (-> {:ok, keyword()} | {:error, term()}),
          [Tool.t()],
          (-> keyword())
        ) :: server_compact_fn()
  def server_compaction_client(
        llm_client,
        %ModelSelection{} = selection,
        %AgentConfig{} = config,
        authentication,
        tools,
        summary_opts
      ) do
    provider = selection.route.request_provider

    fn messages ->
      with {:ok, auth_opts} <- authentication.(),
           {:ok, opts} <- stream_opts(selection, tools, config, auth_opts),
           request_opts = Keyword.merge(opts, summary_opts.()),
           :ok <- summary_transport(selection.request_model, request_opts),
           request = ServerCompaction.request_messages(messages, provider),
           {:ok, stream_response} <-
             stream(llm_client, selection.request_model, request, request_opts),
           {:ok, response} <- StreamResponse.process_stream(stream_response),
           {:ok, message, tokens} <- ServerCompaction.replacement(response, messages, provider) do
        {:ok, message, tokens, summary_usage(response)}
      else
        {:error, reason} -> {:error, HostedAdmission.normalize_error(reason)}
      end
    end
  end

  # A summary cut off by its token cap is incomplete and must not become the conversation's checkpoint.
  @spec complete_summary(Response.t()) :: :ok | {:error, :summary_truncated}
  defp complete_summary(%Response{finish_reason: :length}), do: {:error, :summary_truncated}
  defp complete_summary(%Response{}), do: :ok

  @spec summary_usage(Response.t()) :: %{String.t() => non_neg_integer()}
  defp summary_usage(%Response{usage: usage}) when is_map(usage) do
    for {key, value} <- usage,
        key in [:input_tokens, :output_tokens, :cached_tokens, :reasoning_tokens],
        is_integer(value),
        into: %{},
        do: {Atom.to_string(key), value}
  end

  defp summary_usage(%Response{}), do: %{}

  # A summary request admitted by the HTTP hook must use a transport that runs it.
  @spec summary_transport(LLMDB.Model.t(), keyword()) :: :ok | {:error, term()}
  defp summary_transport(model, opts) do
    if Keyword.has_key?(opts, :on_finch_request),
      do: HostedAdmission.check_transport(model, opts),
      else: :ok
  end

  @spec limit_summary_tokens(keyword(), pos_integer()) :: keyword()
  defp limit_summary_tokens(opts, limit),
    do: Keyword.update(opts, :max_tokens, limit, &min(&1, limit))

  @doc "Creates a ReqLLM tool-call value for assistant messages."
  @spec assistant_tool_call(String.t(), String.t(), map()) :: ReqLLMToolCall.t()
  def assistant_tool_call(id, name, arguments) do
    ReqLLMToolCall.new(id, name, JSON.encode!(arguments))
  end

  @doc "Returns true when the exact route's source model provider is Anthropic."
  @spec anthropic_model?(ModelSelection.t()) :: boolean()
  def anthropic_model?(%ModelSelection{route: %{model_provider: "anthropic"}}), do: true
  def anthropic_model?(%ModelSelection{}), do: false

  @spec response_to_turn_result(Response.t(), [content_event()]) ::
          {:ok, turn_result()} | {:error, term()}
  defp response_to_turn_result(
         %Response{
           message: %Message{role: :assistant} = message,
           finish_reason: finish_reason
         } = response,
         content_events
       )
       when finish_reason in [:stop, :tool_calls] do
    case extract_tool_calls(response) do
      {:ok, tool_calls} ->
        message = %{message | content: ordered_content(content_events, message.content)}

        {:ok, TurnResult.new(message, tool_calls, extract_usage(response))}

      {:error, reason} ->
        {:error, {:incomplete_response, reason}}
    end
  end

  defp response_to_turn_result(
         %Response{message: %Message{role: :assistant}, finish_reason: finish_reason},
         _content_events
       ) do
    {:error, {:incomplete_response, finish_reason}}
  end

  defp response_to_turn_result(%Response{message: message}, _content_events) do
    {:error, {:invalid_assistant_response, message}}
  end

  @spec extract_tool_calls(Response.t()) :: {:ok, [tool_call()]} | {:error, term()}
  defp extract_tool_calls(%{message: %{tool_calls: nil}}), do: {:ok, []}

  defp extract_tool_calls(%{message: %{tool_calls: tool_calls}}) when is_list(tool_calls) do
    tool_calls
    |> Enum.reduce_while({:ok, []}, fn tool_call, {:ok, acc} ->
      case req_llm_tool_call_to_adapter_tool_call(tool_call) do
        {:ok, adapter_call} -> {:cont, {:ok, [adapter_call | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, tool_calls} -> {:ok, Enum.reverse(tool_calls)}
      {:error, _reason} = error -> error
    end
  end

  defp extract_tool_calls(_response), do: {:error, :invalid_tool_call_list}

  @spec partial_text([content_event()]) :: String.t()
  defp partial_text(events) do
    events
    |> Enum.reduce([], fn
      {:text, reversed_chunks, _metadata}, acc -> Enum.reverse(reversed_chunks, acc)
      _event, acc -> acc
    end)
    |> IO.iodata_to_binary()
  end

  @spec extract_usage(Response.t()) :: raw_usage() | nil
  defp extract_usage(%{usage: usage}) when is_map(usage), do: usage
  defp extract_usage(_response), do: nil

  @spec req_llm_tool_call_to_adapter_tool_call(ReqLLMToolCall.t()) ::
          {:ok, tool_call()} | {:error, term()}
  defp req_llm_tool_call_to_adapter_tool_call(
         %ReqLLMToolCall{id: id, function: %{name: name}} = tool_call
       ) do
    case tool_call_error(ReqLLMToolCall.metadata(tool_call)) do
      nil ->
        case ReqLLMToolCall.args_map(tool_call) do
          arguments when is_map(arguments) -> {:ok, ToolCall.new(id, name, arguments)}
          _invalid_arguments -> {:error, {:invalid_tool_call_arguments, id}}
        end

      reason ->
        {:error, {:tool_call_arguments_lost, id, reason}}
    end
  end

  defp req_llm_tool_call_to_adapter_tool_call(_tool_call), do: {:error, :invalid_tool_call_shape}

  @spec tool_call_error(map()) :: term() | nil
  defp tool_call_error(%{error: reason}), do: reason
  defp tool_call_error(_metadata), do: nil

  @spec tool_call_chunk_to_map(term()) :: tool_call()
  defp tool_call_chunk_to_map(chunk) do
    ToolCall.new(
      Map.get(chunk.metadata, :id, "tool_#{:erlang.unique_integer([:positive])}"),
      chunk.name || "unknown",
      chunk.arguments || %{}
    )
  end

  @spec run_callback(stream_callbacks(), atom(), term()) :: :ok
  defp run_callback(callbacks, key, value) do
    case Keyword.get(callbacks, key) do
      fun when is_function(fun, 1) -> fun.(value)
      _missing -> :ok
    end

    :ok
  end

  @spec maybe_add_reasoning_effort(keyword(), String.t()) :: keyword()
  defp maybe_add_reasoning_effort(opts, thinking_level) do
    case Map.get(@thinking_efforts, thinking_level) do
      effort when is_atom(effort) and not is_nil(effort) ->
        Keyword.put(opts, :reasoning_effort, effort)

      nil ->
        opts
    end
  end

  @spec maybe_add_prompt_cache(keyword(), atom(), AgentConfig.t()) :: keyword()
  defp maybe_add_prompt_cache(opts, :anthropic, config) do
    if config.prompt_cache do
      Keyword.update(
        opts,
        :provider_options,
        [anthropic_prompt_cache: true, anthropic_cache_messages: true],
        &Keyword.merge(&1,
          anthropic_prompt_cache: true,
          anthropic_cache_messages: true
        )
      )
    else
      opts
    end
  end

  defp maybe_add_prompt_cache(opts, _provider, _config), do: opts

  @spec maybe_add_codex_originator(keyword(), ModelSelection.t()) :: keyword()
  defp maybe_add_codex_originator(
         opts,
         %ModelSelection{credential: %OAuth{provider: :openai_codex}}
       ) do
    Keyword.update(opts, :provider_options, [codex_originator: "minga"], fn provider_options ->
      Keyword.put(provider_options, :codex_originator, "minga")
    end)
  end

  defp maybe_add_codex_originator(opts, %ModelSelection{}), do: opts
end
