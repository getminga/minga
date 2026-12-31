defmodule MingaAgent.Providers.NativeEffectDeadlineTest do
  use MingaAgent.Test.PrefixSessionCase, async: true

  import ExUnit.CaptureLog

  alias Minga.Buffer
  alias Minga.Buffer.FileMutation
  alias MingaAgent.ArtifactStore.CaptureSpec
  alias MingaAgent.ArtifactStore.PinKey
  alias MingaAgent.Config
  alias MingaAgent.Event
  alias MingaAgent.ProjectView
  alias MingaAgent.Session
  alias MingaAgent.SessionStore
  alias MingaAgent.Tool.Context
  alias MingaAgent.Tool.FileMutationResult
  alias MingaAgent.Tool.Registry, as: ToolRegistry
  alias MingaAgent.Tool.Spec
  alias ReqLLM.StreamChunk

  @moduletag :heavy
  @moduletag :share_null_journal
  @moduletag :share_artifact_runtime

  test "an expired effect reconciles completed, indeterminate, and unstarted calls without replay",
       context do
    owner = self()
    clock = :atomics.new(1, [])
    effect_file = Path.join(context.project, "effect.txt")

    for {name, callback} <- [
          {"completed_write", fn _ -> {:ok, "First write completed."} end},
          {"uncertain_write",
           fn _ ->
             File.write!(effect_file, "changed once\n", [:append])
             send(owner, {:effect_ran, self()})
             receive do: (:finish_effect -> {:ok, "Second write completed."})
           end},
          {"unstarted_write",
           fn _ ->
             send(owner, :late_effect_ran)
             {:ok, "Third write completed."}
           end}
        ] do
      assert :ok =
               ToolRegistry.register(
                 context.registry,
                 Spec.new!(
                   source: :config,
                   name: name,
                   description: name,
                   effect: :mutating,
                   parameter_schema: %{},
                   callback: callback
                 )
               )
    end

    calls = :atomics.new(1, [])

    client = fn model, messages, opts ->
      with :ok <- Minga.Test.SessionCase.admit_mock_request!(messages, opts) do
        round = :atomics.add_get(calls, 1, 1)
        send(owner, {:transport_round, round, messages})

        chunks =
          if round == 1 do
            [
              StreamChunk.tool_call("completed_write", %{}, %{id: "completed", index: 0}),
              StreamChunk.tool_call("uncertain_write", %{}, %{id: "uncertain", index: 1}),
              StreamChunk.tool_call("unstarted_write", %{}, %{id: "unstarted", index: 2}),
              StreamChunk.meta(%{finish_reason: :tool_use})
            ]
          else
            [StreamChunk.text("No further edits."), StreamChunk.meta(%{finish_reason: :stop})]
          end

        stream_response(model, chunks)
      end
    end

    session =
      start_session(context,
        provider_opts: [
          llm_client: client,
          tool_deadline_clock: {owner, clock},
          config: %Config{tool_approval: :none, tool_call_timeout_ms: 50}
        ],
        session_opts: [start_job_owner?: false]
      )

    save_gate = make_ref()
    wait_ms = Application.fetch_env!(:ex_unit, :assert_receive_timeout)

    park_save = fn
      gate, {:in, {:"$gen_call", _, {:complete_tool_effect, _, _, "completed", _, _, _}}}, _ ->
        send(owner, {gate, :saving})

        receive do
          {^gate, :release} -> gate
        after
          wait_ms -> exit(:tool_save_not_released)
        end

      gate, _event, _server ->
        gate
    end

    :ok = :sys.install(session, {park_save, save_gate})

    with_log(fn ->
      assert :ok = Session.send_prompt(session, "Run three writes")
      assert_receive {:transport_round, 1, _messages}
      assert_receive {^save_gate, :saving}
      assert_receive {^clock, :tool_deadline, turn, _completed_worker, 50}

      try do
        # A callback that has returned is not cut off while its known result is being saved.
        assert advance_tool_clock(turn, clock, 50) == :infinity
      after
        send(session, {save_gate, :release})
      end

      assert_receive {:agent_event, ^session,
                      {:tool_ended, %Event.ToolEnd{tool_call_id: "completed", outcome: :complete}}}

      assert_receive {:effect_ran, worker}
      worker_ref = Process.monitor(worker)
      assert_receive {^clock, :tool_deadline, ^turn, ^worker, 100}
      assert advance_tool_clock(turn, clock, 100) == :infinity
      assert_receive {:DOWN, ^worker_ref, :process, ^worker, :killed}

      # The Error event announces the error; AgentEnd then settles and saves the interrupted group.
      assert_receive {:agent_event, ^session, {:status_changed, :error}}
      assert_receive {:agent_event, ^session, {:status_changed, :error}}
    end)

    assert {:ok, saved} =
             SessionStore.load(Session.session_id(session), context.store_dir,
               artifact_runtime: context.runtime
             )

    assert saved.continuation.tool_checkpoint == nil
    assert saved.continuation.active_request == nil

    assert [completed, uncertain, unstarted] = tool_results(saved.continuation.messages)
    assert completed.tool_call_id == "completed"
    assert completed.metadata.tool_outcome == :complete
    assert uncertain.tool_call_id == "uncertain"
    assert uncertain.metadata.minga_effect_status == :indeterminate
    assert unstarted.tool_call_id == "unstarted"
    assert unstarted.metadata.minga_effect_status == :not_executed

    refute_received {:transport_round, 2, _messages}

    refute_received {:agent_event, ^session,
                     {:tool_ended, %Event.ToolEnd{tool_call_id: "uncertain", is_error: false}}}

    assert :ok = Session.send_prompt(session, "Explain without more edits")
    assert_receive {:transport_round, 2, messages}

    assert Enum.map(tool_results(messages), & &1.tool_call_id) == [
             "completed",
             "uncertain",
             "unstarted"
           ]

    await_idle(session)

    assert File.read!(effect_file) == "changed once\n"
    refute_received :late_effect_ran
  end

  test "a live edit waits for a save without using or replenishing its remaining budget",
       context do
    owner = self()
    clock = :atomics.new(1, [])
    path = Path.join(context.project, "example.txt")
    File.write!(path, "before\n")
    buffer = start_supervised!({Buffer.Process, file_path: path})
    assert {:ok, 0} = Buffer.set_option(buffer, :auto_save_delay_ms, 0)
    :ok = Buffer.replace_content(buffer, "before\nunsaved\n", :user)
    {:ok, view} = ProjectView.direct(context.project)
    {:ok, source} = ProjectView.resolve_source(view, "example.txt")

    revision = FileMutation.revision("before\nunsaved\n", nil, {:project_view, source.source_id})

    edit =
      Spec.new!(
        source: :config,
        name: "parked_edit",
        description: "Edit a buffer with unsaved content",
        effect: :mutating,
        parameter_schema: %{},
        context_requirements: [:tool_context],
        build: fn tool_context ->
          fn _args ->
            send(owner, {:before_edit, self()})

            receive do
              :edit ->
                {:ok, receipt} =
                  Context.conditional_mutate(
                    tool_context,
                    "example.txt",
                    revision,
                    {:edit, [{"before", "after"}]}
                  )

                send(owner, {:after_edit, receipt})
                receive do: (:continue -> {:ok, "edited"})
            end
          end
        end
      )

    session =
      start_live_session(context,
        tool_calls: [{"parked_edit", %{}, "edit"}],
        provider_opts: [
          project_view: view,
          tools: [edit],
          tool_deadline_clock: {owner, clock},
          config: %Config{tool_approval: :none, tool_call_timeout_ms: 50}
        ]
      )

    assert :ok = Session.send_prompt(session, "Edit the first line")
    assert_receive {:before_edit, worker}
    worker_ref = Process.monitor(worker)
    assert_receive {^clock, :tool_deadline, turn, ^worker, 50}
    assert advance_tool_clock(turn, clock, 30) == 20
    send(worker, :edit)

    assert_receive {:agent_event, ^session, {:tool_waiting_for_save, "edit", "example.txt"}}
    assert_receive {^clock, :tool_deadline, ^turn, ^worker, nil}
    assert advance_tool_clock(turn, clock, 200) == :infinity
    assert File.read!(path) == "before\n"

    assert :ok = Buffer.save(buffer)
    assert_receive {:after_edit, %FileMutation.Receipt{waited?: true}}
    assert_receive {^clock, :tool_deadline, ^turn, ^worker, 220}
    assert advance_tool_clock(turn, clock, 219) == 1

    with_log(fn ->
      assert advance_tool_clock(turn, clock, 220) == :infinity
      assert_receive {:DOWN, ^worker_ref, :process, ^worker, :killed}
      assert_receive {:agent_event, ^session, {:status_changed, :error}}
      assert_receive {:agent_event, ^session, {:status_changed, :error}}
    end)

    assert File.read!(path) == "after\nunsaved\n"
    refute_received {:transport_request, 2, _, _}
  end

  test "an authorized clarification outlasts the execution deadline and resumes on answer",
       context do
    owner = self()
    clock = :atomics.new(1, [])

    session =
      start_live_session(context,
        questions?: true,
        tool_calls: [{"ask_user", %{"prompt" => "Which output?"}, "question"}],
        provider_opts: [
          tool_deadline_clock: {owner, clock},
          config: %Config{tool_approval: :none, tool_call_timeout_ms: 50}
        ]
      )

    gate = make_ref()
    wait_ms = Application.fetch_env!(:ex_unit, :assert_receive_timeout)

    park_admission = fn
      gate, {:in, {:"$gen_call", _, {:question_invocation, _, token}}}, _
      when is_reference(token) ->
        send(owner, {gate, :admitting})

        receive do
          {^gate, :release} -> gate
        after
          wait_ms -> exit(:question_admission_not_released)
        end

      gate, _event, _server ->
        gate
    end

    :ok = :sys.install(session, {park_admission, gate})
    assert :ok = Session.send_prompt(session, "Ask for clarification")
    assert_receive {^gate, :admitting}

    {turn, worker} =
      try do
        assert_receive {^clock, :tool_deadline, turn, worker, 50}
        assert advance_tool_clock(turn, clock, 20) == 30
        {turn, worker}
      after
        send(session, {gate, :release})
      end

    assert_receive {:agent_event, ^session, {:question_requested, target, _question}}
    assert_receive {^clock, :tool_deadline, ^turn, ^worker, nil}
    assert advance_tool_clock(turn, clock, 200) == :infinity

    assert :ok =
             Session.respond_to_question_as(session, owner, target, {:text, "Preserve output"})

    assert_receive {^clock, :tool_deadline, ^turn, ^worker, 230}
    assert_receive {:transport_request, 2, messages, _}
    assert [%{tool_call_id: "question", content: [%{text: answer}]}] = tool_results(messages)
    assert JSON.decode!(answer) == %{"status" => "answered", "answer" => "Preserve output"}
    await_live_turn(session)
  end

  test "an on-time edit keeps its receipt and continues when the collector is delayed", context do
    assert_retained_write(context, :on_time)
  end

  test "a late edit keeps its receipt but stops the turn when the collector is delayed",
       context do
    assert_retained_write(context, :late)
  end

  defp assert_retained_write(context, expected_timing) do
    owner = self()
    gate = make_ref()
    clock = :atomics.new(1, [])
    wait_ms = Application.fetch_env!(:ex_unit, :assert_receive_timeout)
    path = Path.join(context.project, "retained.txt")
    before = "old content\nuser content\n"
    after_edit = "new content\nuser content\n"
    File.write!(path, "old content\n")
    {:ok, path} = Minga.Project.Root.canonical_path(path)
    buffer = start_supervised!({Buffer.Process, file_path: path})
    assert {:ok, 0} = Buffer.set_option(buffer, :auto_save_delay_ms, 0)
    :ok = Buffer.replace_content(buffer, before, :user)
    {:ok, view} = ProjectView.direct(context.project)
    {:ok, source} = ProjectView.resolve_source(view, "retained.txt")
    expected = FileMutation.revision(before, nil, {:project_view, source.source_id})

    tool =
      Spec.new!(
        source: :config,
        name: "retained_write",
        description: "Commit a write before returning its receipt",
        effect: :mutating,
        parameter_schema: %{},
        context_requirements: [:tool_context],
        build: fn tool_context ->
          fn _args ->
            send(owner, {gate, :before_write, self()})
            receive do: ({^gate, :write} -> :ok)

            {:ok, receipt} =
              Context.conditional_mutate(
                tool_context,
                "retained.txt",
                expected,
                {:edit, [{"old content", "new content"}]}
              )

            send(owner, {gate, :committed, self()})

            receive do
              {^gate, :return_receipt} ->
                {:ok, FileMutationResult.new(path, receipt, "Committed the retained write.")}
            end
          end
        end
      )

    later_tool =
      Spec.new!(
        source: :config,
        name: "later_tool",
        description: "Follow the write",
        effect: :mutating,
        parameter_schema: %{},
        callback: fn _args ->
          send(owner, {gate, :later_tool_ran})
          {:ok, "Ran later work."}
        end
      )

    session =
      start_session(context,
        tool_calls: [{"retained_write", %{}, "retained"}, {"later_tool", %{}, "later"}],
        provider_opts: [
          project_view: view,
          tools: [tool, later_tool],
          tool_deadline_clock: {owner, clock},
          config: %Config{tool_approval: :none, tool_call_timeout_ms: 50}
        ],
        session_opts: [start_job_owner?: false]
      )

    {:ok, store} = Session.artifact_store(session)

    park_retention = fn
      gate,
      {:in,
       {:"$gen_call", _,
        {:begin,
         %CaptureSpec{
           delivery_key: %PinKey{kind: :delivery, generation: "retained"},
           owner_pid: worker
         }}}},
      _ ->
        send(owner, {gate, :retaining, worker})

        receive do
          {^gate, :release_store} -> gate
        after
          wait_ms -> exit(:output_retention_not_released)
        end

      gate, _event, _server ->
        gate
    end

    :ok = :sys.install(store, {park_retention, gate})
    assert :ok = Session.send_prompt(session, "Write once, then run the later tool")
    assert_receive {^gate, :before_write, worker}
    assert_receive {^clock, :tool_deadline, turn, ^worker, 50}
    assert advance_tool_clock(turn, clock, 25) == 25
    ack = make_ref()

    try do
      assert :erlang.suspend_process(turn)

      try do
        # Pause, resume, and return all happen while the turn collector is suspended.
        send(worker, {gate, :write})

        assert_receive {:agent_event, ^session,
                        {:tool_waiting_for_save, "retained", "retained.txt"}}

        :atomics.put(clock, 1, 100)
        assert :ok = Buffer.save(buffer)
        assert_receive {^gate, :committed, ^worker}
        assert File.read!(path) == after_edit

        case expected_timing do
          :on_time ->
            :atomics.put(clock, 1, 124)
            send(worker, {gate, :return_receipt})
            assert_receive {^gate, :retaining, ^worker}
            :atomics.put(clock, 1, 126)
            send(turn, {:advance_tool_clock, owner, 126, ack})

          :late ->
            # The true deadline after restoring 25 ms of budget at time 100 is 125.
            # Expiry is queued before settlement, but the known receipt must survive.
            :atomics.put(clock, 1, 126)
            send(turn, {:advance_tool_clock, owner, 126, ack})
            send(worker, {gate, :return_receipt})
            assert_receive {^gate, :retaining, ^worker}
        end
      after
        :erlang.resume_process(turn)
      end

      assert_receive {^clock, :tool_deadline, ^turn, ^worker, 125}
      assert_receive {^ack, :tool_clock_advanced, :infinity}
    after
      send(store, {gate, :release_store})
    end

    assert_receive {:agent_event, ^session,
                    {:tool_ended, %Event.ToolEnd{tool_call_id: "retained", outcome: :complete}}}

    case expected_timing do
      :on_time ->
        assert_receive {^gate, :later_tool_ran}
        assert_receive {:transport_request, 2, messages, _options}

        assert [
                 %{tool_call_id: "retained", content: [%{text: "Committed the retained write."}]},
                 %{tool_call_id: "later"}
               ] = tool_results(messages)

        await_idle(session)

      :late ->
        assert_receive {:agent_event, ^session,
                        {:error, "A tool finished after its deadline." <> _}}

        assert_receive {:agent_event, ^session, {:status_changed, :error}}
        assert_receive {:agent_event, ^session, {:status_changed, :error}}

        assert %{status: :error} = Session.editor_snapshot(session)
        assert saved_tool_result(context, session, "retained").metadata.tool_outcome == :complete

        assert saved_tool_result(context, session, "later").metadata.minga_effect_status ==
                 :not_executed

        refute_received {^gate, :later_tool_ran}
        refute_received {:transport_request, 2, _, _}
    end

    %{connection: %{target: target}} = Session.editor_snapshot(session)
    assert {:ok, %{^path => 1}} = Session.changed_file_counts(target)
    assert {:ok, {^before, ^after_edit}} = Session.read_cumulative_file_change(target, path)
    refute_received {^gate, :committed, _worker}
  end

  defp advance_tool_clock(turn, clock, now) do
    :atomics.put(clock, 1, now)
    ack = make_ref()
    send(turn, {:advance_tool_clock, self(), now, ack})
    assert_receive {^ack, :tool_clock_advanced, remaining}
    remaining
  end

  defp tool_results(messages), do: Enum.filter(messages, &(&1.role == :tool))
end
