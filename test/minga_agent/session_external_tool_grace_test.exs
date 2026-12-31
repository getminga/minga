defmodule MingaAgent.SessionExternalToolGraceTest do
  use Minga.Test.SessionCase, async: true

  alias MingaAgent.Event
  alias MingaAgent.Session
  alias MingaAgent.Session.Outcome
  alias MingaAgent.TurnUsage
  alias Minga.Test.ProviderRequest

  defmodule ExternalGraceProvider do
    @behaviour MingaAgent.Provider

    use GenServer

    @impl MingaAgent.Provider
    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl MingaAgent.Provider
    def send_prompt(pid, request), do: GenServer.call(pid, {:send_prompt, request})

    @impl MingaAgent.Provider
    def abort(pid, request_id), do: GenServer.call(pid, {:abort, request_id})

    @impl MingaAgent.Provider
    def new_session(_pid), do: :ok

    @impl MingaAgent.Provider
    def get_state(_pid), do: {:ok, %{model: nil, is_streaming: false, token_usage: nil}}

    @impl GenServer
    def init(opts) do
      {:ok,
       %{
         subscriber: Keyword.fetch!(opts, :subscriber),
         test_pid: Keyword.fetch!(opts, :test_pid)
       }}
    end

    @impl GenServer
    def handle_call({:send_prompt, request}, _from, state) do
      send(state.test_pid, {:provider_started, self(), request})
      ProviderRequest.emit(state.subscriber, request, %Event.AgentStart{})
      {:reply, :ok, state}
    end

    def handle_call({:abort, request_id}, _from, state) do
      send(state.test_pid, {:provider_aborted, request_id})
      {:reply, :ok, state}
    end

    @impl GenServer
    def handle_info({:emit_event, request_id, event}, state) do
      send(state.subscriber, {:agent_provider_event, request_id, event})
      {:noreply, state}
    end
  end

  defp start_grace_session(session_opts) do
    session =
      start_test_session(
        Keyword.merge(
          [
            provider: ExternalGraceProvider,
            provider_opts: [test_pid: self()],
            persist?: false
          ],
          session_opts
        )
      )

    :ok = Session.subscribe(session, self())
    assert :ok = Session.send_prompt(session, "Run checks")
    assert_receive {:provider_started, provider, request}
    assert_receive {:agent_event, ^session, {:status_changed, :thinking}}
    {session, provider, request}
  end

  test "missing external tool outcomes fail the turn without releasing the queued prompt" do
    {session, provider, request} = start_grace_session(external_tool_grace_ms: 0)

    send(
      provider,
      {:emit_event, request.request_id,
       %Event.ToolStart{tool_call_id: "t-drop-1", name: "read_file", args: %{"path" => "a.ex"}}}
    )

    assert_receive {:agent_event, ^session, {:status_changed, :tool_executing}}

    send(
      provider,
      {:emit_event, request.request_id,
       %Event.ToolUpdate{
         tool_call_id: "t-drop-1",
         name: "read_file",
         partial_result: "partial lines"
       }}
    )

    send(
      provider,
      {:emit_event, request.request_id,
       %Event.ToolStart{tool_call_id: "t-drop-2", name: "run_command", args: %{}}}
    )

    assert_receive {:agent_event, ^session,
                    {:tool_started, %Event.ToolStart{tool_call_id: "t-drop-2"}}}

    assert {:queued, :follow_up} = Session.queue_follow_up(session, "Next step")
    usage = %TurnUsage{input: 100, output: 25}

    outcome =
      Outcome.new(
        request,
        Enum.concat(request.messages, [ReqLLM.Context.assistant("Finished reply")])
      )

    send(
      provider,
      {:emit_event, request.request_id, %Event.AgentEnd{usage: usage, outcome: outcome}}
    )

    assert_receive {:agent_event, ^session,
                    {:tool_ended,
                     %Event.ToolEnd{
                       tool_call_id: "t-drop-1",
                       name: "read_file",
                       outcome: :error,
                       is_error: true,
                       result:
                         "partial lines\n\nTool outcome is unknown. Turn ended before the provider reported this tool's completion."
                     }}}

    assert_receive {:agent_event, ^session,
                    {:tool_ended,
                     %Event.ToolEnd{
                       tool_call_id: "t-drop-2",
                       name: "run_command",
                       outcome: :error,
                       is_error: true,
                       result:
                         "Tool outcome is unknown. Turn ended before the provider reported this tool's completion."
                     }}}

    assert_receive {:agent_event, ^session, {:status_changed, :error}}
    assert Session.status(session) == :error
    assert %{input: 100, output: 25} = Session.usage(session)
    refute_received {:provider_started, ^provider, _next_request}
  end

  test "cancels grace timer when late ToolEnd arrives within the grace window" do
    {session, provider, request} = start_grace_session(external_tool_grace_ms: 5_000)

    send(
      provider,
      {:emit_event, request.request_id,
       %Event.ToolStart{tool_call_id: "t-late", name: "read_file", args: %{}}}
    )

    assert_receive {:agent_event, ^session, {:status_changed, :tool_executing}}

    outcome =
      Outcome.new(
        request,
        Enum.concat(request.messages, [ReqLLM.Context.assistant("All good")])
      )

    send(provider, {:emit_event, request.request_id, %Event.AgentEnd{outcome: outcome}})

    # Stale grace timeouts for other tokens or requests are ignored.
    send(session, {:external_tool_grace_timeout, make_ref(), request.request_id})
    assert Session.status(session) == :tool_executing

    send(
      provider,
      {:emit_event, request.request_id,
       %Event.ToolEnd{
         tool_call_id: "t-late",
         name: "read_file",
         outcome: :complete,
         result: "file body"
       }}
    )

    assert_receive {:agent_event, ^session,
                    {:tool_ended,
                     %Event.ToolEnd{
                       tool_call_id: "t-late",
                       outcome: :complete,
                       result: "file body"
                     }}}

    assert_receive {:agent_event, ^session, {:status_changed, :idle}}
    assert Session.status(session) == :idle
    assert :sys.get_state(session).external_tool_grace_timer == nil
  end

  test "settles already-denied external tool on grace timeout without deadlocking" do
    {session, provider, request} = start_grace_session(external_tool_grace_ms: 0)

    send(
      provider,
      {:emit_event, request.request_id,
       %Event.ToolStart{tool_call_id: "t-denied", name: "shell", args: %{"command" => "ls"}}}
    )

    assert_receive {:agent_event, ^session, {:status_changed, :tool_executing}}

    send(
      provider,
      {:emit_event, request.request_id,
       %Event.ToolApproval{
         tool_call_id: "t-denied",
         name: "shell",
         args: %{"command" => "ls"},
         reply_to: self()
       }}
    )

    assert_receive {:agent_event, ^session, {:approval_pending, approval}}
    assert :ok = Session.respond_to_approval(session, approval.target, :reject)
    assert_receive {:tool_approval_response, "t-denied", :reject}

    outcome =
      Outcome.new(
        request,
        Enum.concat(request.messages, [ReqLLM.Context.assistant("Tool was denied")])
      )

    # Provider finishes the turn without sending a ToolEnd for the rejected tool.
    send(provider, {:emit_event, request.request_id, %Event.AgentEnd{outcome: outcome}})

    assert_receive {:agent_event, ^session,
                    {:tool_ended,
                     %Event.ToolEnd{
                       tool_call_id: "t-denied",
                       name: "shell",
                       outcome: :denied,
                       result: "Tool rejected by user",
                       is_error: true
                     }}}

    assert_receive {:agent_event, ^session, {:status_changed, :idle}}
    assert Session.status(session) == :idle
  end
end
