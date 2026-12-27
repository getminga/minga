defmodule MingaAgent.SessionQuestionRequestTest do
  use Minga.Test.SessionCase, async: true

  alias MingaAgent.Event
  alias MingaAgent.Question
  alias MingaAgent.Session
  alias Minga.Test.ProviderRequest

  @moduletag :share_session_artifacts

  defmodule QuestionRequestProvider do
    @behaviour MingaAgent.Provider

    use GenServer

    @impl MingaAgent.Provider
    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl MingaAgent.Provider
    def send_prompt(pid, request) do
      GenServer.call(pid, {:send_prompt, request})
    end

    @impl MingaAgent.Provider
    def abort(pid, request_id), do: GenServer.call(pid, {:abort, request_id})

    @impl MingaAgent.Provider
    def new_session(_pid), do: :ok

    @impl MingaAgent.Provider
    def get_state(_pid), do: {:ok, %{model: nil, is_streaming: false, token_usage: nil}}

    @impl GenServer
    def init(opts) do
      Process.flag(:trap_exit, true)

      {:ok,
       %{
         subscriber: Keyword.fetch!(opts, :subscriber),
         test_pid: Keyword.fetch!(opts, :test_pid),
         emit_agent_start?: Keyword.get(opts, :emit_agent_start?, true),
         last_request: nil
       }}
    end

    @impl GenServer
    def handle_call({:send_prompt, request}, _from, state) do
      send(state.test_pid, {:provider_started, self(), request})

      if state.emit_agent_start?,
        do: ProviderRequest.emit(state.subscriber, request, %Event.AgentStart{})

      {:reply, :ok, %{state | last_request: request}}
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

    @impl GenServer
    def terminate(reason, state) do
      send(state.test_pid, {:provider_terminated, reason})
      :ok
    end
  end

  @structured_args %{
    "questions" => [
      %{
        "header" => "Mode",
        "prompt" => "Which mode should we use?",
        "options" => [
          %{"label" => "Fast", "recommended" => true},
          %{"label" => "Thorough"}
        ]
      },
      %{
        "header" => "Extras",
        "prompt" => "Include extras?",
        "multi_select" => true,
        "options" => [
          %{"label" => "Docs"},
          %{"label" => "Tests"}
        ]
      }
    ]
  }

  @legacy_args %{
    "prompt" => "What should we name it?",
    "choices" => ["Alpha", "Beta"]
  }

  defp start_provider_session(subscribe_opts \\ [questions?: true], provider_opts \\ []) do
    session =
      start_test_session(
        provider: QuestionRequestProvider,
        provider_opts: Keyword.merge([test_pid: self()], provider_opts),
        persist?: false,
        start_job_owner?: false
      )

    :ok = Session.subscribe(session, self(), subscribe_opts)
    assert :ok = Session.send_prompt(session, "Need clarification")
    assert_receive {:provider_started, provider, request}

    if Keyword.get(provider_opts, :emit_agent_start?, true),
      do: assert_receive({:agent_event, ^session, {:status_changed, _status}})

    {session, provider, request}
  end

  defp emit_question(provider, request_id, tool_call_id, question, reply_to \\ nil) do
    event = %Event.QuestionRequest{
      tool_call_id: tool_call_id,
      question: question,
      reply_to: reply_to || self()
    }

    send(provider, {:emit_event, request_id, event})
  end

  test "structured multi-step question emits card, answers provider, and clears pending question" do
    {session, provider, request} = start_provider_session()
    emit_question(provider, request.request_id, "q-struct", @structured_args)

    assert_receive {:agent_event, ^session, {:question_requested, target, %Question{} = q}}
    assert target.tool_call_id == "q-struct"
    assert target.request_id == request.request_id
    assert {^target, ^q} = Session.pending_question(session)

    response = {:answers, [%{choices: [0], text: ""}, %{choices: [0, 1], text: "Bench"}]}
    assert :ok = Session.respond_to_question_as(session, self(), target, response)

    assert_receive {:question_response, "q-struct",
                    {:answered,
                     [
                       %{header: "Mode", status: :answered, choices: ["Fast"], text: ""},
                       %{
                         header: "Extras",
                         status: :answered,
                         choices: ["Docs", "Tests"],
                         text: "Bench"
                       }
                     ]}}

    assert Session.pending_question(session) == nil
  end

  test "legacy prompt and free-text answer return scalar text" do
    {session, provider, request} = start_provider_session()
    emit_question(provider, request.request_id, "q-legacy", @legacy_args)

    assert_receive {:agent_event, ^session, {:question_requested, target, %Question{}}}
    assert :ok = Session.respond_to_question_as(session, self(), target, {:text, "Gamma"})
    assert_receive {:question_response, "q-legacy", {:answered, "Gamma"}}
    assert Session.pending_question(session) == nil
  end

  test "cancelling delivers :declined for structured questions and :cancelled for legacy" do
    {session, provider, request} = start_provider_session()

    emit_question(provider, request.request_id, "q-decl", @structured_args)
    assert_receive {:agent_event, ^session, {:question_requested, target1, _q}}
    assert :ok = Session.respond_to_question_as(session, self(), target1, :cancel)
    assert_receive {:question_response, "q-decl", :declined}

    emit_question(provider, request.request_id, "q-canc", @legacy_args)
    assert_receive {:agent_event, ^session, {:question_requested, target2, _q}}
    assert :ok = Session.respond_to_question_as(session, self(), target2, :cancel)
    assert_receive {:question_response, "q-canc", :cancelled}
  end

  test "aborting the active turn clears the pending question and notifies the provider" do
    {session, provider, request} = start_provider_session()
    emit_question(provider, request.request_id, "q-abort", @structured_args)

    assert_receive {:agent_event, ^session, {:question_requested, target, _q}}
    assert :ok = Session.abort(session)

    assert_receive {:question_error, "q-abort", :question_interrupted}
    assert_receive {:agent_event, ^session, {:question_interrupted, ^target}}
    assert Session.pending_question(session) == nil
  end

  test "killing the reply_to process clears the pending question" do
    {session, provider, request} = start_provider_session()

    waiter =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    emit_question(provider, request.request_id, "q-down", @structured_args, waiter)
    assert_receive {:agent_event, ^session, {:question_requested, target, _q}}

    Process.exit(waiter, :kill)
    assert_receive {:agent_event, ^session, {:question_interrupted, ^target}}
    assert Session.pending_question(session) == nil
  end

  test "missing question driver immediately returns :no_question_driver" do
    {session, provider, request} = start_provider_session(questions?: false)
    emit_question(provider, request.request_id, "q-nodriver", @structured_args)

    assert_receive {:question_error, "q-nodriver", :no_question_driver}
    assert Session.pending_question(session) == nil
  end

  test "invalid question map immediately returns {:invalid_question, reason}" do
    {session, provider, request} = start_provider_session()
    emit_question(provider, request.request_id, "q-bad", %{"bogus" => true})

    assert_receive {:question_error, "q-bad", {:invalid_question, reason}}
    assert is_binary(reason)
    assert Session.pending_question(session) == nil
  end

  test "stale request_id immediately returns :stale_request" do
    {session, provider, _request} = start_provider_session()
    emit_question(provider, "stale-request-id", "q-stale", @structured_args)

    assert_receive {:question_error, "q-stale", :stale_request}
    assert Session.pending_question(session) == nil
  end

  test "question emitted before AgentStart is rejected without wedging the turn" do
    {session, provider, request} =
      start_provider_session([questions?: true], emit_agent_start?: false)

    emit_question(provider, request.request_id, "q-early", @structured_args)

    assert_receive {:question_error, "q-early", :turn_not_active}
    assert Session.pending_question(session) == nil

    send(provider, {:emit_event, request.request_id, %Event.AgentStart{}})
    emit_question(provider, request.request_id, "q-after", @structured_args)
    assert_receive {:agent_event, ^session, {:question_requested, target, _q}}
    assert target.tool_call_id == "q-after"
  end

  test "concurrent question request returns :interaction_pending and invalid tool_call_id is rejected" do
    {session, provider, request} = start_provider_session()
    emit_question(provider, request.request_id, "", @structured_args)
    assert_receive {:question_error, "", {:invalid_question, _}}

    emit_question(provider, request.request_id, "q-first", @structured_args)
    assert_receive {:agent_event, ^session, {:question_requested, _target, _q}}

    emit_question(provider, request.request_id, "q-second", @structured_args)
    assert_receive {:question_error, "q-second", :interaction_pending}
    assert {_target, _q} = Session.pending_question(session)
  end

  test "sequential questions reusing tool_call_id get distinct question_id values and reject stale answers" do
    {session, provider, request} = start_provider_session()

    emit_question(provider, request.request_id, "q-reuse", @legacy_args)
    assert_receive {:agent_event, ^session, {:question_requested, target1, _q1}}
    assert is_integer(target1.question_id)
    assert :ok = Session.respond_to_question_as(session, self(), target1, {:text, "First"})
    assert_receive {:question_response, "q-reuse", {:answered, "First"}}

    emit_question(provider, request.request_id, "q-reuse", @legacy_args)
    assert_receive {:agent_event, ^session, {:question_requested, target2, _q2}}
    assert is_integer(target2.question_id)
    assert target2.question_id > target1.question_id
    assert target2 != target1

    assert {:error, :question_not_found} =
             Session.respond_to_question_as(session, self(), target1, {:text, "Stale"})

    assert {^target2, _} = Session.pending_question(session)
    assert :ok = Session.respond_to_question_as(session, self(), target2, {:text, "Second"})
    assert_receive {:question_response, "q-reuse", {:answered, "Second"}}
    assert Session.pending_question(session) == nil
  end

  test "valid Question struct is accepted and invalid Question struct is rejected" do
    {session, provider, request} = start_provider_session()

    invalid_struct = %Question{prompt: "Bad choices", choices: ["Dup", "Dup"]}
    emit_question(provider, request.request_id, "q-bad-struct", invalid_struct)
    assert_receive {:question_error, "q-bad-struct", {:invalid_question, reason}}
    assert reason =~ "duplicate labels"
    assert Session.pending_question(session) == nil

    {:ok, valid_struct} = Question.new("Good?", ["Yes", "No"])
    emit_question(provider, request.request_id, "q-good-struct", valid_struct)
    assert_receive {:agent_event, ^session, {:question_requested, target, ^valid_struct}}
    assert :ok = Session.respond_to_question_as(session, self(), target, {:choice, 0})
    assert_receive {:question_response, "q-good-struct", {:answered, "Yes"}}
  end

  test "provider ToolStart and ToolEnd continue independently while a provider question is pending" do
    {session, provider, request} = start_provider_session()
    emit_question(provider, request.request_id, "q-with-tool", @structured_args)
    assert_receive {:agent_event, ^session, {:question_requested, target, _q}}

    send(
      provider,
      {:emit_event, request.request_id,
       %Event.ToolStart{tool_call_id: "t-1", name: "read_file", args: %{}}}
    )

    assert_receive {:agent_event, ^session, {:status_changed, :tool_executing}}
    assert Session.editor_snapshot(session).active_tool_name == "read_file"
    assert {^target, _q} = Session.pending_question(session)

    send(
      provider,
      {:emit_event, request.request_id,
       %Event.ToolEnd{
         tool_call_id: "t-1",
         name: "read_file",
         outcome: :complete,
         result: "contents"
       }}
    )

    assert_receive {:agent_event, ^session, {:tool_ended, %Event.ToolEnd{tool_call_id: "t-1"}}}
    assert Session.editor_snapshot(session).active_tool_name == nil
    assert {^target, _q} = Session.pending_question(session)
    assert :ok = Session.respond_to_question_as(session, self(), target, :cancel)
    assert_receive {:question_response, "q-with-tool", :declined}
  end

  test "AgentEnd retires a pending provider question even when an active tool has not settled" do
    {session, provider, request} = start_provider_session()
    emit_question(provider, request.request_id, "q-end-tool", @structured_args)
    assert_receive {:agent_event, ^session, {:question_requested, target, _q}}

    send(
      provider,
      {:emit_event, request.request_id,
       %Event.ToolStart{tool_call_id: "t-stuck", name: "shell", args: %{}}}
    )

    assert_receive {:agent_event, ^session, {:status_changed, :tool_executing}}
    assert Session.editor_snapshot(session).active_tool_name == "shell"

    send(provider, {:emit_event, request.request_id, %Event.AgentEnd{}})

    assert_receive {:question_error, "q-end-tool", :question_interrupted}
    assert_receive {:agent_event, ^session, {:question_interrupted, ^target}}
    assert Session.pending_question(session) == nil

    assert {:error, :question_not_found} =
             Session.respond_to_question_as(session, self(), target, :cancel)
  end

  test "orderly Session shutdown notifies live reply_to before stopping the provider" do
    {session, provider, request} = start_provider_session()
    emit_question(provider, request.request_id, "q-shutdown", @structured_args)
    assert_receive {:agent_event, ^session, {:question_requested, target, _q}}

    assert :ok = GenServer.stop(session, :normal)

    events = collect_shutdown_events(target, [])

    assert events == [
             {:question_error, "q-shutdown", :question_interrupted},
             {:question_interrupted, target},
             :provider_terminated
           ]
  end

  test "late QuestionRequest after AgentEnd with unsettled tools is rejected before and after ToolEnd" do
    {session, provider, request} = start_provider_session()
    emit_question(provider, request.request_id, "q-before-end", @structured_args)
    assert_receive {:agent_event, ^session, {:question_requested, target, _q}}

    send(
      provider,
      {:emit_event, request.request_id,
       %Event.ToolStart{tool_call_id: "t-unsettled-1", name: "shell", args: %{}}}
    )

    assert_receive {:agent_event, ^session, {:status_changed, :tool_executing}}

    send(
      provider,
      {:emit_event, request.request_id,
       %Event.ToolStart{tool_call_id: "t-unsettled-2", name: "read_file", args: %{}}}
    )

    assert_receive {:agent_event, ^session,
                    {:tool_started,
                     %Event.ToolStart{tool_call_id: "t-unsettled-2", name: "read_file"}}}

    usage = %MingaAgent.TurnUsage{input: 120, output: 45}

    outcome =
      MingaAgent.Session.Outcome.new(
        request,
        Enum.concat(request.messages, [ReqLLM.Context.assistant("Preserved reply")])
      )

    duplicate_outcome =
      MingaAgent.Session.Outcome.new(
        request,
        Enum.concat(request.messages, [ReqLLM.Context.assistant("Duplicate reply")])
      )

    send(
      provider,
      {:emit_event, request.request_id, %Event.AgentEnd{usage: usage, outcome: outcome}}
    )

    assert_receive {:question_error, "q-before-end", :question_interrupted}
    assert_receive {:agent_event, ^session, {:question_interrupted, ^target}}

    emit_question(provider, request.request_id, "q-late-1", @structured_args)
    assert_receive {:question_error, "q-late-1", :turn_not_active}
    assert Session.pending_question(session) == nil

    send(
      provider,
      {:emit_event, request.request_id,
       %Event.AgentEnd{
         usage: %MingaAgent.TurnUsage{input: 999, output: 999},
         outcome: duplicate_outcome
       }}
    )

    send(
      provider,
      {:emit_event, request.request_id,
       %Event.ToolEnd{
         tool_call_id: "t-unsettled-1",
         name: "shell",
         outcome: :complete,
         result: "done-1"
       }}
    )

    assert_receive {:agent_event, ^session,
                    {:tool_ended, %Event.ToolEnd{tool_call_id: "t-unsettled-1"}}}

    assert Session.status(session) == :tool_executing

    emit_question(provider, request.request_id, "q-late-mid", @structured_args)
    assert_receive {:question_error, "q-late-mid", :turn_not_active}

    send(
      provider,
      {:emit_event, request.request_id,
       %Event.ToolEnd{
         tool_call_id: "t-unsettled-2",
         name: "read_file",
         outcome: :complete,
         result: "done-2"
       }}
    )

    assert_receive {:agent_event, ^session,
                    {:tool_ended, %Event.ToolEnd{tool_call_id: "t-unsettled-2"}}}

    assert_receive {:agent_event, ^session, {:status_changed, :idle}}
    assert Session.status(session) == :idle
    assert %{input: 120, output: 45} = Session.usage(session)

    emit_question(provider, request.request_id, "q-late-2", @structured_args)
    assert_receive {:question_error, "q-late-2", :stale_request}
    assert Session.pending_question(session) == nil

    assert :ok = Session.send_prompt(session, "Follow up")
    assert_receive {:provider_started, ^provider, next_request}

    assert Enum.any?(next_request.messages, fn
             %ReqLLM.Message{role: :assistant, content: parts} ->
               Enum.any?(parts, &match?(%{text: "Preserved reply"}, &1))

             _other ->
               false
           end)
  end

  test "AgentEnd with unsettled tool and no prior card fences late QuestionRequest" do
    {session, provider, request} = start_provider_session()

    send(
      provider,
      {:emit_event, request.request_id,
       %Event.ToolStart{tool_call_id: "t-only", name: "shell", args: %{}}}
    )

    assert_receive {:agent_event, ^session, {:status_changed, :tool_executing}}

    outcome =
      MingaAgent.Session.Outcome.new(
        request,
        Enum.concat(request.messages, [ReqLLM.Context.assistant("Tool-only reply")])
      )

    send(provider, {:emit_event, request.request_id, %Event.AgentEnd{outcome: outcome}})

    emit_question(provider, request.request_id, "q-after-end", @structured_args)
    assert_receive {:question_error, "q-after-end", :turn_not_active}
    assert Session.pending_question(session) == nil

    send(
      provider,
      {:emit_event, request.request_id,
       %Event.ToolEnd{
         tool_call_id: "t-only",
         name: "shell",
         outcome: :complete,
         result: "done"
       }}
    )

    assert_receive {:agent_event, ^session, {:tool_ended, %Event.ToolEnd{tool_call_id: "t-only"}}}
    assert_receive {:agent_event, ^session, {:status_changed, :idle}}
    assert Session.status(session) == :idle

    emit_question(provider, request.request_id, "q-after-idle", @structured_args)
    assert_receive {:question_error, "q-after-idle", :stale_request}
    assert Session.pending_question(session) == nil
  end

  test "tool-first external flow supports QuestionRequest, answer, ToolEnd, and AgentEnd" do
    {session, provider, request} = start_provider_session()

    send(
      provider,
      {:emit_event, request.request_id,
       %Event.ToolStart{tool_call_id: "t-first", name: "read_file", args: %{}}}
    )

    assert_receive {:agent_event, ^session, {:status_changed, :tool_executing}}

    emit_question(provider, request.request_id, "q-after-tool", @legacy_args)
    assert_receive {:agent_event, ^session, {:question_requested, target, _q}}
    assert :ok = Session.respond_to_question_as(session, self(), target, {:choice, 1})
    assert_receive {:question_response, "q-after-tool", {:answered, "Beta"}}

    send(
      provider,
      {:emit_event, request.request_id,
       %Event.ToolEnd{
         tool_call_id: "t-first",
         name: "read_file",
         outcome: :complete,
         result: "ok"
       }}
    )

    assert_receive {:agent_event, ^session,
                    {:tool_ended, %Event.ToolEnd{tool_call_id: "t-first"}}}

    outcome =
      MingaAgent.Session.Outcome.new(
        request,
        Enum.concat(request.messages, [ReqLLM.Context.assistant("Done")])
      )

    send(provider, {:emit_event, request.request_id, %Event.AgentEnd{outcome: outcome}})
    assert_receive {:agent_event, ^session, {:status_changed, :idle}}
  end

  test "improper lists in QuestionRequest or answer choices are rejected without crashing Session" do
    {session, provider, request} = start_provider_session()
    emit_question(provider, request.request_id, "q-active", @structured_args)
    assert_receive {:agent_event, ^session, {:question_requested, target, _q}}

    emit_question(provider, request.request_id, "q-imp-map", %{
      "prompt" => "Bad",
      "choices" => ["A" | :bad]
    })

    assert_receive {:question_error, "q-imp-map", {:invalid_question, _}}

    emit_question(provider, request.request_id, "q-imp-struct", %Question{
      prompt: "Bad",
      choices: ["A" | :bad]
    })

    assert_receive {:question_error, "q-imp-struct", {:invalid_question, _}}

    assert {:error, :invalid_answer} =
             Session.respond_to_question_as(
               session,
               self(),
               target,
               {:answers, [%{choices: [0 | :bad], text: ""}, nil]}
             )

    assert Process.alive?(session)
    assert {^target, _q} = Session.pending_question(session)
    assert :ok = Session.respond_to_question_as(session, self(), target, :cancel)
    assert_receive {:question_response, "q-active", :declined}
  end

  test "stale DOWN from an earlier reply_to does not clear a replacement card" do
    {session, provider, request} = start_provider_session()

    waiter1 =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    waiter2 =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    on_exit(fn -> Process.exit(waiter2, :kill) end)

    emit_question(provider, request.request_id, "q-w1", @legacy_args, waiter1)
    assert_receive {:agent_event, ^session, {:question_requested, target1, _q}}
    assert :ok = Session.respond_to_question_as(session, self(), target1, {:text, "One"})

    emit_question(provider, request.request_id, "q-w2", @legacy_args, waiter2)
    assert_receive {:agent_event, ^session, {:question_requested, target2, _q}}

    ref = Process.monitor(waiter1)
    Process.exit(waiter1, :kill)
    assert_receive {:DOWN, ^ref, :process, ^waiter1, :killed}

    assert {^target2, _q} = Session.pending_question(session)
    assert :ok = Session.respond_to_question_as(session, self(), target2, {:text, "Two"})
    assert Session.pending_question(session) == nil
  end

  defp collect_shutdown_events(_target, [_, _, _] = acc), do: Enum.reverse(acc)

  defp collect_shutdown_events(target, acc) do
    receive do
      {:question_error, "q-shutdown", :question_interrupted} = msg ->
        collect_shutdown_events(target, [msg | acc])

      {:agent_event, _session, {:question_interrupted, ^target}} ->
        collect_shutdown_events(target, [{:question_interrupted, target} | acc])

      {:provider_terminated, _reason} ->
        collect_shutdown_events(target, [:provider_terminated | acc])
    after
      1_000 ->
        Enum.reverse(acc)
    end
  end
end
