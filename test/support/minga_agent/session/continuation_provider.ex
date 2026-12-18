defmodule Minga.Test.SessionContinuationProvider do
  @moduledoc false

  @behaviour MingaAgent.Provider
  use GenServer

  alias Minga.Test.Call
  alias MingaAgent.Event
  alias MingaAgent.Session.Outcome
  alias MingaAgent.Session.Request
  alias Minga.Test.ProviderRequest

  @impl MingaAgent.Provider
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  @impl MingaAgent.Provider
  @spec send_prompt(GenServer.server(), Request.t()) :: :ok
  def send_prompt(pid, %Request{} = request), do: Call.call(pid, {:send_prompt, request})

  # The summary is `opts[:summary]` (default "test summary"), `{:error, reason}`, or `:hold`; each summary
  # request is reported to the test as `{:summary_request, messages}`.
  @impl MingaAgent.Provider
  @spec compaction_summarizer(GenServer.server()) ::
          {:ok, MingaAgent.Compaction.summarize_fn()}
  def compaction_summarizer(pid), do: Call.call(pid, :compaction_summarizer)

  # `opts[:server_compaction]` is `{:ok, message}` or `{:error, reason}`; without it the route has no
  # server compaction. Each request is reported as `{:server_compaction_request, messages}`.
  @impl MingaAgent.Provider
  @spec server_compactor(GenServer.server()) :: {:ok, function()} | {:error, :unsupported}
  def server_compactor(pid), do: Call.call(pid, :server_compactor)

  @impl MingaAgent.Provider
  @spec continue(GenServer.server(), Request.t()) :: :ok
  def continue(pid, %Request{} = request), do: Call.call(pid, {:send_prompt, request})

  @impl MingaAgent.Provider
  @spec abort(GenServer.server(), String.t()) :: :ok
  def abort(pid, _request_id), do: Call.call(pid, :abort)

  @impl MingaAgent.Provider
  @spec new_session(GenServer.server()) :: :ok
  def new_session(pid), do: Call.call(pid, :new_session)

  @impl MingaAgent.Provider
  @spec get_state(GenServer.server()) :: {:ok, map()}
  def get_state(pid), do: Call.call(pid, :get_state)

  @impl MingaAgent.Provider
  @spec set_model(GenServer.server(), String.t()) :: :ok | {:error, term()}
  def set_model(pid, model), do: Call.call(pid, {:set_model, model})

  @spec complete(GenServer.server(), Request.t(), [ReqLLM.Message.t()]) :: :ok
  def complete(pid, %Request{} = request, messages) when is_list(messages) do
    Call.call(pid, {:complete, request, messages})
  end

  @impl GenServer
  def init(opts) do
    {:ok,
     %{
       subscriber: Keyword.fetch!(opts, :subscriber),
       test_pid: Keyword.fetch!(opts, :test_pid),
       requests: %{},
       prompt_history: [],
       set_model_calls: [],
       model_result: Keyword.get(opts, :model_result, :ok),
       model_results: Keyword.get(opts, :model_results, []),
       set_model_gate: Keyword.get(opts, :set_model_gate),
       new_session_result: Keyword.get(opts, :new_session_result, :ok),
       summary: Keyword.get(opts, :summary, "test summary"),
       server_compaction: Keyword.get(opts, :server_compaction),
       # Scripted replies to successive prompts; once exhausted, every prompt is accepted.
       send_results: Keyword.get(opts, :send_results, []),
       system_prompt: Keyword.get(opts, :system_prompt),
       notify_new_session?: Keyword.get(opts, :notify_new_session?, false)
     }}
  end

  @impl GenServer
  def handle_call(:get_state, _from, state) do
    {:reply,
     {:ok,
      %{
        model: %{id: "continuation-test"},
        is_streaming: false,
        system_prompt: state.system_prompt
      }}, state}
  end

  def handle_call(:prompt_history, _from, state) do
    {:reply, Enum.reverse(state.prompt_history), state}
  end

  def handle_call(:set_model_calls, _from, state) do
    {:reply, Enum.reverse(state.set_model_calls), state}
  end

  @impl GenServer
  def handle_call({:set_model, model}, _from, %{set_model_gate: gate_pid} = state)
      when is_pid(gate_pid) do
    send(gate_pid, {:provider_set_model_paused, self(), model})

    result =
      receive do
        {:release_set_model, override} -> override
      end

    {:reply, result,
     %{state | set_model_gate: nil, set_model_calls: [model | state.set_model_calls]}}
  end

  def handle_call({:set_model, model}, _from, state) do
    {result, next_state} = next_model_result(state)
    {:reply, result, %{next_state | set_model_calls: [model | next_state.set_model_calls]}}
  end

  def handle_call({:set_model_result, result}, _from, state),
    do: {:reply, :ok, %{state | model_result: result, model_results: []}}

  def handle_call({:set_model_gate, gate_pid}, _from, state),
    do: {:reply, :ok, %{state | set_model_gate: gate_pid}}

  def handle_call({:set_new_session_result, result}, _from, state),
    do: {:reply, :ok, %{state | new_session_result: result}}

  def handle_call(:server_compactor, _from, %{server_compaction: nil} = state),
    do: {:reply, {:error, :unsupported}, state}

  def handle_call(:server_compactor, _from, state) do
    test_pid = state.test_pid
    result = state.server_compaction

    compact = fn messages ->
      send(test_pid, {:server_compaction_request, messages})

      case result do
        {:ok, message} -> {:ok, message, 25, %{"input_tokens" => 40}}
        {:error, _reason} = error -> error
      end
    end

    {:reply, {:ok, compact}, state}
  end

  def handle_call(:compaction_summarizer, _from, state) do
    test_pid = state.test_pid
    summary = state.summary

    summarize = fn messages, _opts ->
      send(test_pid, {:summary_request, messages})

      case summary do
        {:error, _reason} = error ->
          error

        # The test releases a held summary with `{:release_summary, text}`.
        :hold ->
          send(test_pid, {:summary_held, self()})

          receive do
            {:release_summary, text} -> {:ok, text, %{}}
          end

        text when is_binary(text) ->
          {:ok, text, %{"input_tokens" => 10, "output_tokens" => 5}}
      end
    end

    {:reply, {:ok, summarize}, state}
  end

  def handle_call(
        {:send_prompt, %Request{}},
        _from,
        %{send_results: [{:error, _} = error | rest]} = state
      ),
      do: {:reply, error, %{state | send_results: rest}}

  def handle_call({:send_prompt, %Request{} = request}, _from, state) do
    send(state.test_pid, {:continuation_request, request})

    {:reply, :ok,
     %{
       state
       | requests: Map.put(state.requests, request.request_id, request),
         prompt_history: [request | state.prompt_history],
         send_results: Enum.drop(state.send_results, 1)
     }}
  end

  def handle_call({:complete, %Request{} = request, messages}, _from, state) do
    case Map.pop(state.requests, request.request_id) do
      {%Request{} = ^request, requests} ->
        ProviderRequest.emit(state.subscriber, request, %Event.AgentStart{})
        ProviderRequest.emit(state.subscriber, request, %Event.TextDelta{delta: "visible answer"})

        ProviderRequest.emit(state.subscriber, request, %Event.ThinkingDelta{
          delta: "display-only"
        })

        ProviderRequest.emit(
          state.subscriber,
          request,
          %Event.ToolStart{
            tool_call_id: "display-tool-call",
            name: "read_file",
            args: %{"path" => "example.txt"}
          }
        )

        ProviderRequest.emit(
          state.subscriber,
          request,
          %Event.ToolEnd{
            tool_call_id: "display-tool-call",
            name: "read_file",
            outcome: :complete,
            result: "visible tool result",
            is_error: false
          }
        )

        ProviderRequest.emit(
          state.subscriber,
          request,
          %Event.AgentEnd{outcome: Outcome.new(request, messages)}
        )

        {:reply, :ok, %{state | requests: requests}}

      {_other, _requests} ->
        {:reply, {:error, :stale_request}, state}
    end
  end

  def handle_call(:abort, _from, state), do: {:reply, :ok, %{state | requests: %{}}}

  def handle_call(:new_session, _from, state) do
    if state.notify_new_session?, do: send(state.test_pid, :provider_new_session_called)

    case state.new_session_result do
      :ok ->
        {:reply, :ok, %{state | requests: %{}, prompt_history: []}}

      {:error, _reason} = error ->
        {:reply, error, state}
    end
  end

  defp next_model_result(%{model_results: [result | rest]} = state),
    do: {result, %{state | model_results: rest}}

  defp next_model_result(state), do: {state.model_result, state}
end
