defmodule MingaAgent.Session.ContinuationTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Minga.Test.SessionCase
  alias MingaAgent.ModelSelection
  alias MingaAgent.Session.Continuation
  alias MingaAgent.Session.ContinuationCodec
  alias MingaAgent.Session.Dispatch
  alias MingaAgent.Session.Outcome
  alias MingaAgent.Session.PrefixStore
  alias MingaAgent.Session.Transcript
  alias MingaAgent.Test.ModelSelectionFixture
  alias MingaAgent.ToolCall, as: DisplayToolCall
  alias MingaAgent.TurnUsage
  alias MingaAgent.Tool.Output
  alias MingaAgent.Tool.Output.Attachment
  alias MingaAgent.Tool.Output.Range
  alias MingaAgent.Tool.Output.Reference
  alias MingaAgent.Tool.Output.Revision
  alias ReqLLM.Context
  alias ReqLLM.Message
  alias ReqLLM.Message.ContentPart
  alias ReqLLM.Message.ReasoningDetails
  alias ReqLLM.ToolCall

  test "Stop cancels only an exact pending call and never overwrites admission or saved truth" do
    {:ok, request, continuation} =
      Continuation.begin_request(Continuation.new(), "stop-request", 1, "inspect")

    assistant =
      Context.assistant("",
        tool_calls: [ToolCall.new("first", "shell", "{}"), ToolCall.new("call", "shell", "{}")]
      )

    {:ok, checkpoint_id, pending} =
      Continuation.checkpoint_tool_group(
        SessionCase.admit_continuation_dispatch(continuation, request.request_id),
        request.request_id,
        request.messages ++ [assistant],
        [
          %{tool_call_id: "first", name: "shell", arguments: %{}},
          %{tool_call_id: "call", name: "shell", arguments: %{}}
        ]
      )

    {:ok, admitted} =
      Continuation.admit_tool_effect(
        pending,
        request.request_id,
        checkpoint_id,
        "call",
        "shell",
        %{}
      )

    saved =
      Context.tool_result_message("shell", "call", "expired", %{
        tool_outcome: :error,
        tool_outcome_reason: :approval_timeout,
        is_error: true
      })

    assert {:error, :effect_not_admitted} =
             Continuation.complete_tool_effect(
               pending,
               request.request_id,
               checkpoint_id,
               "call",
               saved
             )

    {:ok, completed} =
      Continuation.complete_tool_effect(
        admitted,
        request.request_id,
        checkpoint_id,
        "call",
        saved
      )

    assert {:ok, cancelled} =
             Continuation.cancel_unadmitted_tool(
               pending,
               request.request_id,
               checkpoint_id,
               "call"
             )

    [%{tool_call_id: "first", status: :pending}, %{status: {:completed, cancellation}}] =
      cancelled.tool_checkpoint.calls

    assert cancellation.metadata.tool_outcome == :cancelled
    assert cancellation.metadata.is_error
    assert cancellation.metadata.minga_effect_status == :not_executed

    assert {:error, :effect_already_admitted} =
             Continuation.cancel_unadmitted_tool(
               admitted,
               request.request_id,
               checkpoint_id,
               "call"
             )

    assert {:already_completed, ^saved} =
             Continuation.cancel_unadmitted_tool(
               completed,
               request.request_id,
               checkpoint_id,
               "call"
             )

    assert {:error, :stale_checkpoint} =
             Continuation.cancel_unadmitted_tool(pending, "stale", checkpoint_id, "call")

    assert {:error, :unknown_tool_call} =
             Continuation.cancel_unadmitted_tool(
               pending,
               request.request_id,
               checkpoint_id,
               "unknown"
             )

    assert {:error, :stale_checkpoint} =
             Continuation.cancel_unadmitted_tool(
               Continuation.new(),
               request.request_id,
               checkpoint_id,
               "call"
             )

    assert {:error, :effect_reconciliation_required} = Continuation.cancel(pending)

    assert {:error, :stale_checkpoint} =
             Continuation.cancel_unadmitted_tool(
               Continuation.interrupt_request(pending),
               request.request_id,
               checkpoint_id,
               "call"
             )
  end

  test "a call stopped while it waited for the user's save ends not executed, and the model is told so" do
    {:ok, request, continuation} =
      Continuation.begin_request(Continuation.new(), "save-wait-request", 1, "edit")

    assistant = Context.assistant("", tool_calls: [ToolCall.new("edit", "edit_file", "{}")])

    {:ok, checkpoint_id, pending} =
      Continuation.checkpoint_tool_group(
        SessionCase.admit_continuation_dispatch(continuation, request.request_id),
        request.request_id,
        Enum.concat(request.messages, [assistant]),
        [%{tool_call_id: "edit", name: "edit_file", arguments: %{}}]
      )

    text = "Stopped while waiting for the user to save lib/a.ex; the edit was not made."

    assert {:error, :effect_not_admitted} =
             Continuation.stop_waiting_tool(
               pending,
               request.request_id,
               checkpoint_id,
               "edit",
               text
             )

    {:ok, admitted} =
      Continuation.admit_tool_effect(
        pending,
        request.request_id,
        checkpoint_id,
        "edit",
        "edit_file",
        %{}
      )

    assert {:error, :stale_checkpoint} =
             Continuation.stop_waiting_tool(
               admitted,
               "wrong-request",
               checkpoint_id,
               "edit",
               text
             )

    assert {:error, :stale_checkpoint} =
             Continuation.stop_waiting_tool(
               admitted,
               request.request_id,
               "wrong-checkpoint",
               "edit",
               text
             )

    assert {:ok, stopped} =
             Continuation.stop_waiting_tool(
               admitted,
               request.request_id,
               checkpoint_id,
               "edit",
               text
             )

    [%{status: {:completed, result}}] = stopped.tool_checkpoint.calls
    assert result.metadata.tool_outcome == :cancelled
    assert result.metadata.minga_effect_status == :not_executed

    {reconciled, [%{status: :completed}]} = Continuation.reconcile_interrupted(stopped, 1)
    assert Enum.any?(reconciled.messages, &(&1 == result))

    assert {:error, :unknown_tool_call} =
             Continuation.stop_waiting_tool(
               admitted,
               request.request_id,
               checkpoint_id,
               "other",
               text
             )

    assert {:error, :missing_tool_checkpoint} =
             Continuation.stop_waiting_tool(
               Continuation.new(),
               request.request_id,
               checkpoint_id,
               "edit",
               text
             )
  end

  test "effect transitions reject stale identities before considering terminal status" do
    request_id = "effect-request"

    {:ok, request, continuation} =
      Continuation.begin_request(Continuation.new(), request_id, 1, "inspect")

    assistant = Context.assistant("", tool_calls: [ToolCall.new("call", "shell", "{}")])

    {:ok, checkpoint_id, pending} =
      Continuation.checkpoint_tool_group(
        SessionCase.admit_continuation_dispatch(continuation, request_id),
        request_id,
        request.messages ++ [assistant],
        [%{tool_call_id: "call", name: "shell", arguments: %{}}]
      )

    metadata = %{tool_outcome: :complete, is_error: false}
    saved = Context.tool_result_message("shell", "call", "done", metadata)
    wrong_result = Context.tool_result_message("shell", "unrelated", "done", metadata)
    other_result = Context.tool_result_message("shell", "call", "different outcome", metadata)

    assert {:error, :effect_not_admitted} =
             Continuation.complete_tool_effect(pending, request_id, checkpoint_id, "call", saved)

    assert {:ok, admitted} =
             Continuation.admit_tool_effect(
               pending,
               request_id,
               checkpoint_id,
               "call",
               "shell",
               %{}
             )

    assert {:ok, completed} =
             Continuation.complete_tool_effect(admitted, request_id, checkpoint_id, "call", saved)

    for {state, request, checkpoint, call, rejection} <- [
          {continuation, "stale", "stale", "unknown", :missing_tool_checkpoint},
          {completed, "stale", "stale", "unknown", :stale_request},
          {completed, request_id, "stale", "unknown", :stale_checkpoint},
          {completed, request_id, checkpoint_id, "unknown", :unknown_tool_call}
        ] do
      assert {:error, ^rejection} =
               Continuation.admit_tool_effect(state, request, checkpoint, call, "wrong-name", %{})

      assert {:error, ^rejection} =
               Continuation.complete_tool_effect(state, request, checkpoint, call, wrong_result)
    end

    assert {:error, :tool_call_identity_mismatch} =
             Continuation.admit_tool_effect(
               completed,
               request_id,
               checkpoint_id,
               "call",
               "shell",
               %{
                 "different" => true
               }
             )

    assert {:error, :tool_result_identity_mismatch} =
             Continuation.complete_tool_effect(
               completed,
               request_id,
               checkpoint_id,
               "call",
               wrong_result
             )

    assert {:error, :conflicting_tool_outcome} =
             Continuation.complete_tool_effect(
               completed,
               request_id,
               checkpoint_id,
               "call",
               other_result
             )

    assert {:ok, ^completed} =
             Continuation.complete_tool_effect(
               completed,
               request_id,
               checkpoint_id,
               "call",
               saved
             )
  end

  test "a retried round and a restored checkpoint retain one exact frozen steering suffix" do
    {:ok, request, continuation} =
      Continuation.begin_request(Continuation.new(), "steered-request", 1, "inspect")

    assistant = Context.assistant("", tool_calls: [ToolCall.new("call", "shell", "{}")])
    source = request.messages ++ [assistant]
    steering = Context.user("Keep the existing output")
    later = Context.user("A later instruction")
    saved = Context.tool_result_message("shell", "call", "saved")

    assert {:ok, checkpoint_id, pending} =
             Continuation.checkpoint_tool_group(
               SessionCase.admit_continuation_dispatch(continuation, request.request_id),
               request.request_id,
               source,
               [%{tool_call_id: "call", name: "shell", arguments: %{}}]
             )

    assert {:error, :unresolved_tool_checkpoint} =
             Continuation.freeze_dispatch_source(pending, checkpoint_id, [steering])

    assert {:ok, admitted} =
             Continuation.admit_tool_effect(
               pending,
               request.request_id,
               checkpoint_id,
               "call",
               "shell",
               %{}
             )

    assert {:ok, completed} =
             Continuation.complete_tool_effect(
               admitted,
               request.request_id,
               checkpoint_id,
               "call",
               saved
             )

    exact = source ++ [saved, steering]

    assert {:ok, ^exact, frozen} =
             Continuation.freeze_dispatch_source(completed, checkpoint_id, [steering])

    assert {:error, :invalid_steering} =
             Continuation.freeze_dispatch_source(frozen, checkpoint_id, [later])

    assert {:ok, ^exact, _same_source} =
             Continuation.freeze_dispatch_source(frozen, checkpoint_id, [])

    assert {:ok, restored} = frozen |> ContinuationCodec.encode() |> ContinuationCodec.decode()
    assert {reconciled, _} = Continuation.reconcile_interrupted(restored, 2)
    assert reconciled.messages == exact
  end

  describe "job notices" do
    test "a notice freezes once between tool results and steering and survives restore" do
      {request, checkpoint_id, completed, source, saved} = completed_checkpoint()
      steering = Context.user("Keep the existing output")
      notice = job_notice(["job-1", "job-2"])

      exact = source ++ [saved, notice, steering]

      assert {:ok, ^exact, frozen} =
               Continuation.freeze_dispatch_source(completed, checkpoint_id, [steering], notice)

      # A retried dispatch reuses the frozen source and cannot fold a second notice.
      assert {:ok, ^exact, _same} =
               Continuation.freeze_dispatch_source(frozen, checkpoint_id, [], nil)

      assert {:error, :invalid_job_notice} =
               Continuation.freeze_dispatch_source(frozen, checkpoint_id, [], notice)

      # The next tool group and the final outcome must extend the frozen source, notice included.
      next_call = Context.assistant("", tool_calls: [ToolCall.new("next", "shell", "{}")])
      next_calls = [%{tool_call_id: "next", name: "shell", arguments: %{}}]

      next_frozen =
        SessionCase.admit_continuation_dispatch(
          frozen,
          request.request_id,
          {:checkpoint, checkpoint_id}
        )

      assert {:ok, _next_id, _next} =
               Continuation.checkpoint_tool_group(
                 next_frozen,
                 request.request_id,
                 Enum.concat(exact, [next_call]),
                 next_calls
               )

      assert {:error, _without_notice} =
               Continuation.checkpoint_tool_group(
                 next_frozen,
                 request.request_id,
                 source ++ [saved, steering, next_call],
                 next_calls
               )

      final = Enum.concat(exact, [Context.assistant("done")])
      assert {:ok, completed_turn} = Continuation.complete(frozen, Outcome.new(request, final), 2)
      assert completed_turn.messages == final

      assert {:ok, restored} = frozen |> ContinuationCodec.encode() |> ContinuationCodec.decode()
      assert restored.tool_checkpoint.notice == notice
      assert {reconciled, _} = Continuation.reconcile_interrupted(restored, 2)
      assert reconciled.messages == exact
    end

    test "a notice is refused at the initial source, as steering, and when malformed" do
      {_request, checkpoint_id, completed, _source, _saved} = completed_checkpoint()
      notice = job_notice(["job-1"])

      {:ok, initial_request, initial} =
        Continuation.begin_request(Continuation.new(), "r", 1, "x")

      assert {:error, :stale_dispatch} =
               Continuation.begin_dispatch(
                 initial,
                 initial_request.request_id,
                 :initial,
                 [],
                 notice,
                 self()
               )

      assert {:error, :invalid_steering} =
               Continuation.freeze_dispatch_source(completed, checkpoint_id, [notice], nil)

      for forged <- [
            Context.user("Background job job-1 finished"),
            %{notice | role: :assistant},
            %{notice | metadata: %{minga_origin: :job_notice, job_ids: []}},
            %{notice | metadata: %{minga_origin: :job_notice, job_ids: ["job-1", "job-1"]}}
          ] do
        assert {:error, :invalid_job_notice} =
                 Continuation.freeze_dispatch_source(completed, checkpoint_id, [], forged)

        assert {:error, :invalid_job_notice} =
                 Continuation.begin_host_request(Continuation.new(), "host", 1, forged)
      end
    end

    test "a host request appends only the notice and is refused while a request is active" do
      notice = job_notice(["job-3"])

      assert {:ok, request, active} =
               Continuation.begin_host_request(Continuation.new(), "host", 4, notice)

      assert request.messages == [notice]
      assert request.turn_id == 4

      assert {:error, :request_active} =
               Continuation.begin_host_request(active, "again", 5, notice)

      {_request, _id, with_checkpoint, _source, _saved} = completed_checkpoint()
      assert {:error, :effect_reconciliation_required} = Continuation.cancel(with_checkpoint)
      interrupted_checkpoint = Continuation.interrupt_request(with_checkpoint)
      assert interrupted_checkpoint.active_request != nil

      assert {:error, :effect_reconciliation_required} =
               Continuation.begin_host_request(
                 interrupted_checkpoint,
                 "host",
                 6,
                 notice
               )
    end
  end

  defp completed_checkpoint do
    {:ok, request, continuation} =
      Continuation.begin_request(
        SessionCase.seed_continuation_prefix(Continuation.new()),
        "notice-request",
        1,
        "inspect"
      )

    assistant = Context.assistant("", tool_calls: [ToolCall.new("call", "shell", "{}")])
    source = Enum.concat(request.messages, [assistant])
    saved = Context.tool_result_message("shell", "call", "saved")

    {:ok, checkpoint_id, pending} =
      Continuation.checkpoint_tool_group(
        SessionCase.admit_continuation_dispatch(continuation, request.request_id),
        request.request_id,
        source,
        [%{tool_call_id: "call", name: "shell", arguments: %{}}]
      )

    {:ok, admitted} =
      Continuation.admit_tool_effect(
        pending,
        request.request_id,
        checkpoint_id,
        "call",
        "shell",
        %{}
      )

    {:ok, completed} =
      Continuation.complete_tool_effect(
        admitted,
        request.request_id,
        checkpoint_id,
        "call",
        saved
      )

    {request, checkpoint_id, completed, source, saved}
  end

  defp job_notice(ids) do
    now = DateTime.utc_now()

    ids
    |> Enum.map(fn id ->
      spec = %{command: "make #{id}", cwd: "/tmp", background?: true, timeout_secs: 30}

      id
      |> MingaAgent.Session.JobLedger.Record.admit(1, spec, now)
      |> MingaAgent.Session.JobLedger.Record.settle(:completed, 0, %{}, now)
    end)
    |> MingaAgent.Session.JobNotice.message()
  end

  test "codec preserves attachments, provider-native blocks, tool groups, and reasoning signatures" do
    reasoning = %ReasoningDetails{
      text: "private reasoning",
      signature: <<0, 1, 255>>,
      encrypted?: true,
      provider: :anthropic,
      format: "anthropic-v1",
      index: 2,
      provider_data: %{"redacted_thinking" => <<3, 4, 5>>}
    }

    tool_call = ToolCall.new("call-1", "read_file", ~s({"path":"README.md"}))

    messages = [
      Context.system("system"),
      Context.user([
        ContentPart.text("inspect"),
        ContentPart.image(<<0, 255, 10>>, "image/png"),
        ContentPart.owned_file_id("file-1", :anthropic,
          media_type: "application/pdf",
          provider_metadata: %{"signature" => <<7, 8>>}
        )
      ]),
      %Message{
        role: :assistant,
        content: [
          ContentPart.text("working"),
          ContentPart.provider_block(
            :anthropic,
            %{"type" => "server_tool_use", "signature" => <<9, 0, 9>>}
          )
        ],
        tool_calls: [tool_call],
        reasoning_details: [reasoning]
      },
      Context.tool_result_message("read_file", "call-1", "contents", %{
        is_error: false,
        tool_outcome: :complete
      })
    ]

    branch = %{messages: messages, boundaries: [], revision: 4, epoch_id: :unknown}

    assert {:ok, continuation} =
             Continuation.restore(messages, 4, 4, [], %{"branch" => branch}, :lossless)

    assert {:ok, restored} =
             continuation |> ContinuationCodec.encode() |> ContinuationCodec.decode()

    assert restored.messages == messages
    assert restored.branch_messages["branch"].messages == branch.messages
    assert restored.branch_messages["branch"].boundaries == branch.boundaries
  end

  test "codec restores the exact active request after a process interruption" do
    assert {:ok, request, continuation} =
             Continuation.begin_request(Continuation.new(), "request-in-flight", 7, [
               ContentPart.text("continue this prompt"),
               ContentPart.image(<<0, 255>>, "image/png")
             ])

    assert {:ok, restored} =
             continuation |> ContinuationCodec.encode() |> ContinuationCodec.decode()

    assert restored.active_request == request
    assert restored.active_request.messages == request.messages
    assert Continuation.interrupt_request(restored).messages == request.messages
  end

  describe "a yielded outcome" do
    test "is accepted only as the exact frozen dispatch source, and records the completed tool results" do
      {request, checkpoint_id, completed, source, saved} = completed_checkpoint()
      steering = Context.user("Keep the existing output")

      assert {:ok, exact, frozen} =
               Continuation.freeze_dispatch_source(completed, checkpoint_id, [steering], nil)

      assert exact == source ++ [saved, steering]

      assert {:error, :invalid_checkpoint_progression} =
               Continuation.complete(frozen, Outcome.yielded(request, Enum.drop(exact, -1)), 2)

      assert {:error, :invalid_checkpoint_progression} =
               Continuation.complete(
                 frozen,
                 Outcome.yielded(request, exact ++ [Context.assistant("more")]),
                 2
               )

      assert {:ok, yielded} = Continuation.complete(frozen, Outcome.yielded(request, exact), 2)
      assert yielded.messages == exact
      assert yielded.active_request == nil
    end

    test "is refused before a tool round has been frozen" do
      {request, _checkpoint_id, completed, source, saved} = completed_checkpoint()

      assert {:error, :invalid_checkpoint_progression} =
               Continuation.complete(completed, Outcome.yielded(request, source ++ [saved]), 2)
    end

    test "is refused without any tool round" do
      {:ok, request, active} = Continuation.begin_request(Continuation.new(), "r", 1, "hello")

      assert {:error, :invalid_checkpoint_progression} =
               Continuation.complete(active, Outcome.yielded(request, request.messages), 2)
    end
  end

  test "stale and duplicate outcomes cannot replace a newer boundary" do
    continuation = Continuation.new()

    assert {:ok, request, continuation} =
             Continuation.begin_request(continuation, "request-1", 1, "hello")

    outcome =
      Outcome.new(request, Enum.concat(request.messages, [Context.assistant("answer")]))

    assert {:ok, completed} = Continuation.complete(continuation, outcome, 2)
    assert {:error, :duplicate_outcome} = Continuation.complete(completed, outcome, 2)

    assert {:ok, request2, active} =
             Continuation.begin_request(completed, "request-2", 3, "newer")

    assert {:error, :stale_outcome} = Continuation.complete(active, outcome, 4)

    outcome2 =
      Outcome.new(
        request2,
        Enum.concat(request2.messages, [Context.assistant("new answer")])
      )

    assert {:ok, newest} = Continuation.complete(active, outcome2, 4)
    assert newest.messages == outcome2.messages
  end

  test "outcomes cannot rewrite their immutable request prefix" do
    assert {:ok, request, continuation} =
             Continuation.begin_request(Continuation.new(), "request-prefix", 5, "original")

    outcome =
      Outcome.new(request, [
        Context.user("rewritten"),
        Context.assistant("answer")
      ])

    assert {:error, :invalid_checkpoint_progression} =
             Continuation.complete(continuation, outcome, 6)
  end

  test "interrupted requests remain in the next continuation request" do
    assert {:ok, request, continuation} =
             Continuation.begin_request(Continuation.new(), "request-interrupted", 7, "original")

    interrupted = Continuation.interrupt_request(continuation)
    assert interrupted.active_request == nil
    assert interrupted.messages == request.messages
    assert [%{transcript_id: 7}] = interrupted.boundaries

    assert {:ok, resumed, _continuation} =
             Continuation.begin_request(interrupted, "request-resumed", 8, "continue")

    assert resumed.messages == Enum.concat(request.messages, [Context.user("continue")])
  end

  test "interrupting a same-user continuation preserves the previous answer's exact branch" do
    {:ok, request, active} = Continuation.begin_request(Continuation.new(), "first", 1, "hello")
    outcome = Outcome.new(request, request.messages ++ [Context.assistant("answer")])
    {:ok, completed} = Continuation.complete(active, outcome, 2)
    {:ok, next, active} = Continuation.begin_request(completed, "continue", 1, "continue")

    interrupted = Continuation.interrupt_request(active)
    assert interrupted.messages == next.messages
    assert interrupted.boundaries == completed.boundaries

    assert {:ok, ^interrupted} =
             interrupted |> ContinuationCodec.encode() |> ContinuationCodec.decode()

    assert {:ok, branch} = Continuation.branch_at(interrupted, "before-stop", 2)
    assert branch.messages == completed.messages
    assert {:ok, restored} = Continuation.switch_branch(branch, "before-stop")
    assert restored.messages == next.messages
  end

  property "append, compaction, branch restore and interrupted requests retain valid boundaries" do
    operations =
      member_of([
        :append,
        :append_empty,
        :complete,
        :compact,
        :compact_empty,
        :branch,
        :restore,
        :abort,
        :abort_continue,
        :abort_checkpoint
      ])

    check all(steps <- list_of(operations, min_length: 1, max_length: 40)) do
      steps
      |> Enum.with_index(1)
      |> Enum.reduce(Continuation.new(), fn {operation, index}, continuation ->
        updated = boundary_operation(continuation, operation, index * 3)

        assert {:ok, restored} =
                 updated |> ContinuationCodec.encode() |> ContinuationCodec.decode()

        assert restored.messages == updated.messages
        assert restored.boundaries == updated.boundaries
        assert restored.branch_messages == updated.branch_messages
        restored
      end)
    end
  end

  defp boundary_operation(continuation, :append, id) do
    {:ok, updated} = Continuation.seed_messages(continuation, [Context.user("append")], id)
    updated
  end

  defp boundary_operation(continuation, :append_empty, id) do
    {:ok, updated} = Continuation.seed_messages(continuation, [], id)
    assert updated.messages == continuation.messages
    updated
  end

  defp boundary_operation(continuation, :complete, id) do
    {:ok, request, active} =
      Continuation.begin_request(continuation, "complete-#{id}", id, "prompt")

    outcome = Outcome.new(request, request.messages ++ [Context.assistant("answer")])
    {:ok, updated} = Continuation.complete(active, outcome, id + 1)
    updated
  end

  defp boundary_operation(continuation, :compact, _id) do
    messages = [Context.user("summary")]
    {:ok, updated} = Continuation.replace_messages(continuation, messages)
    assert updated.messages == messages
    updated
  end

  defp boundary_operation(continuation, :compact_empty, _id) do
    {:ok, updated} = Continuation.replace_messages(continuation, [])
    assert updated.messages == []
    assert updated.boundaries == []
    updated
  end

  defp boundary_operation(%{boundaries: [first | _]} = continuation, :branch, _id) do
    {:ok, updated} = Continuation.branch_at(continuation, "saved", first.transcript_id)
    assert updated.messages == Enum.take(continuation.messages, first.message_count)
    updated
  end

  defp boundary_operation(
         %{branch_messages: %{"saved" => snapshot}} = continuation,
         :restore,
         _id
       ) do
    {:ok, updated} = Continuation.switch_branch(continuation, "saved")
    assert updated.messages == snapshot.messages
    assert updated.boundaries == snapshot.boundaries
    updated
  end

  defp boundary_operation(continuation, operation, id)
       when operation in [:abort, :abort_continue, :abort_checkpoint] do
    turn_id = if operation == :abort, do: id, else: 1

    {:ok, request, active} =
      Continuation.begin_request(continuation, "abort-#{id}", turn_id, "stop")

    if operation == :abort_checkpoint do
      assistant = Context.assistant("", tool_calls: [ToolCall.new("question", "ask_user", "{}")])

      {:ok, _, checkpointed} =
        Continuation.checkpoint_tool_group(
          SessionCase.admit_continuation_dispatch(active, request.request_id),
          request.request_id,
          request.messages ++ [assistant],
          [
            %{tool_call_id: "question", name: "ask_user", arguments: %{}}
          ]
        )

      interrupted = Continuation.interrupt_request(checkpointed)
      {updated, [_]} = Continuation.reconcile_interrupted(interrupted, id + 1)
      assert Enum.take(updated.messages, length(request.messages)) == request.messages
      updated
    else
      updated = Continuation.interrupt_request(active)
      assert updated.messages == request.messages
      updated
    end
  end

  defp boundary_operation(continuation, operation, _id) when operation in [:branch, :restore],
    do: continuation

  test "structured provider content is preserved in a completed continuation" do
    continuation = Continuation.new()

    assert {:ok, request, active} =
             Continuation.begin_request(continuation, "request-structured", 1, "hello")

    structured = %{type: :object, object: %{"answer" => "ok"}}
    response = %Message{role: :assistant, content: [structured]}
    outcome = Outcome.new(request, Enum.concat(request.messages, [response]))

    assert {:ok, completed} = Continuation.complete(active, outcome, 2)
    assert completed.messages == outcome.messages
    assert {:ok, restored} = completed |> ContinuationCodec.encode() |> ContinuationCodec.decode()
    assert restored.messages == completed.messages
  end

  test "branch switching restores the saved model boundaries before a later branch" do
    messages = [
      Context.system("system"),
      Context.user("first"),
      Context.assistant("first answer"),
      Context.user("second"),
      Context.assistant("second answer")
    ]

    boundaries = [
      %{transcript_id: 3, message_count: 3, revision: 1},
      %{transcript_id: 5, message_count: 5, revision: 2}
    ]

    assert {:ok, continuation} =
             Continuation.restore(messages, 2, 2, boundaries, %{}, :lossless)

    assert {:error, :branch_not_resumable} =
             Continuation.branch_at(continuation, "between-boundaries", 4)

    assert {:ok, early_branch} = Continuation.branch_at(continuation, "early", 3)
    assert early_branch.messages == Enum.take(messages, 3)

    assert {:ok, restored_branch} = Continuation.switch_branch(early_branch, "early")
    assert restored_branch.messages == messages
    assert restored_branch.boundaries == boundaries

    assert {:ok, later_branch} = Continuation.branch_at(restored_branch, "later", 5)
    assert later_branch.messages == messages
  end

  test "branch_at and switch_branch enforce CanMaintain and clear stale dispatch when idle" do
    selection =
      ModelSelectionFixture.selection(request_provider: :openai_codex, model_id: "gpt-6.1-sol")

    identity =
      ModelSelection.replay_identity(
        selection,
        %{kind: :oauth, account_id: "fixture-account", source_id: String.duplicate("a", 64)}
      )

    {:ok, prefix} = PrefixStore.candidate("selected instructions", [], identity)
    {:ok, :applied, initial} = Continuation.change_prefix(Continuation.new(), prefix)
    {:ok, request1, active1} = Continuation.begin_request(initial, "request-1", 1, "first")

    outcome1 =
      Outcome.new(request1, Enum.concat(request1.messages, [Context.assistant("answer 1")]))

    {:ok, completed} = Continuation.complete(active1, outcome1, 2)

    {:ok, _request2, active2} = Continuation.begin_request(completed, "request-2", 3, "second")

    assert {:ok, _dispatch, _messages, assessing} =
             Continuation.begin_dispatch(active2, "request-2", :initial, [], nil, self())

    assert {owner, %Dispatch{}} = assessing.dispatch
    assert owner == self()
    assert {:error, :request_active} = Continuation.branch_at(assessing, "saved", 2)

    interrupted = Continuation.interrupt_request(assessing)
    assert interrupted.dispatch == nil

    assert {:error, :request_active} =
             Continuation.branch_at(%{interrupted | dispatch: assessing.dispatch}, "saved", 2)

    assert {:error, :request_active} = Continuation.branch_at(assessing, "saved", 2)
    assert {:error, :request_active} = Continuation.switch_branch(assessing, "saved")

    {:ok, idle2} = Continuation.cancel(assessing)
    assert {:ok, branched} = Continuation.branch_at(idle2, "saved", 2)
    assert branched.dispatch == nil
    assert branched.active_request == nil
    assert branched.tool_checkpoint == nil
    assert branched.branch_messages["saved"].revision == idle2.revision

    stale_dispatch_only = %{branched | dispatch: {self(), elem(assessing.dispatch, 1)}}
    assert {:error, :request_active} = Continuation.branch_at(stale_dispatch_only, "saved2", 2)
    assert {:error, :request_active} = Continuation.switch_branch(stale_dispatch_only, "saved")

    {:ok, request3, active3} = Continuation.begin_request(branched, "request-3", 4, "third")

    assert {:ok, _dispatch, _messages, assessing_branch} =
             Continuation.begin_dispatch(active3, "request-3", :initial, [], nil, self())

    assert {branch_owner, %Dispatch{}} = assessing_branch.dispatch
    assert branch_owner == self()
    assert {:error, :request_active} = Continuation.switch_branch(assessing_branch, "saved")

    {:ok, done3} =
      Continuation.complete(
        assessing_branch,
        Outcome.new(request3, Enum.concat(request3.messages, [Context.assistant("answer 3")])),
        5
      )

    assert {:error, :request_active} =
             Continuation.switch_branch(%{done3 | dispatch: assessing_branch.dispatch}, "saved")

    assert {:ok, switched} = Continuation.switch_branch(done3, "saved")

    assert switched.dispatch == nil
    assert switched.active_request == nil
    assert switched.tool_checkpoint == nil
    assert switched.next_boundary_id >= 6
  end

  test "compaction retains only the current resumable display boundary" do
    continuation = Continuation.new()

    {:ok, first_request, continuation} =
      Continuation.begin_request(continuation, "first", 1, "first prompt")

    first_outcome =
      MingaAgent.Session.Outcome.new(
        first_request,
        Enum.concat(first_request.messages, [ReqLLM.Context.assistant("first answer")])
      )

    {:ok, continuation} = Continuation.complete(continuation, first_outcome, 2)

    {:ok, second_request, continuation} =
      Continuation.begin_request(continuation, "second", 3, "second prompt")

    second_outcome =
      MingaAgent.Session.Outcome.new(
        second_request,
        Enum.concat(second_request.messages, [ReqLLM.Context.assistant("second answer")])
      )

    {:ok, continuation} = Continuation.complete(continuation, second_outcome, 4)

    compacted_messages = [
      ReqLLM.Context.system("summary"),
      ReqLLM.Context.user("second prompt"),
      ReqLLM.Context.assistant("second answer")
    ]

    assert {:ok, compacted} = Continuation.replace_messages(continuation, compacted_messages)
    assert {:error, :branch_not_resumable} = Continuation.branch_at(compacted, "old", 2)
    assert {:ok, current} = Continuation.branch_at(compacted, "current", 4)
    assert current.messages == compacted_messages
    assert compacted.dispatch == nil
  end

  test "replace_messages rejects unresolved checkpoints and active dispatches, while allowing quiescent empty windows" do
    {_request, _checkpoint_id, completed, _source, _saved} = completed_checkpoint()
    assert {:error, :effect_reconciliation_required} = Continuation.cancel(completed)
    interrupted = Continuation.interrupt_request(completed)

    assert {:error, :effect_reconciliation_required} =
             Continuation.replace_messages(interrupted, [Context.user("summary")])

    assert {:ok, emptied} = Continuation.replace_messages(Continuation.new(), [])
    assert emptied.messages == []
    assert emptied.boundaries == []

    {:ok, request, active} = Continuation.begin_request(Continuation.new(), "req", 1, "hi")

    assert {:error, :request_active} = Continuation.replace_messages(active, [])

    {:ok, outcome_done} =
      Continuation.complete(
        active,
        Outcome.new(request, request.messages ++ [Context.assistant("ok")]),
        2
      )

    stale_dispatch = %{
      outcome_done
      | dispatch:
          {self(),
           %Dispatch{
             id: make_ref(),
             request_id: "req",
             revision: 0,
             epoch_id: :unknown,
             selection_id: "sel",
             source: :initial,
             status: :assessing
           }}
    }

    assert {:error, :stale_dispatch} =
             Continuation.replace_messages(stale_dispatch, [Context.user("summary")])

    assert {:error, :stale_dispatch} = Continuation.replace_messages(stale_dispatch, [])

    assert {:ok, cleared} = Continuation.replace_messages(outcome_done, [])
    assert cleared.messages == []
    assert cleared.boundaries == []
  end

  test "complete rejects regressing boundary transcript_id and reconcile_interrupted keeps boundaries monotonic" do
    {:ok, req1, active1} = Continuation.begin_request(Continuation.new(), "req-1", 1, "one")

    {:ok, done1} =
      Continuation.complete(
        active1,
        Outcome.new(req1, req1.messages ++ [Context.assistant("a1")]),
        5
      )

    {:ok, req2, active2} = Continuation.begin_request(done1, "req-2", 6, "two")

    assert {:error, :invalid_continuation_boundaries} =
             Continuation.complete(
               active2,
               Outcome.new(req2, req2.messages ++ [Context.assistant("a2")]),
               4
             )

    assert {:error, :invalid_continuation_boundaries} =
             Continuation.complete(
               active2,
               Outcome.new(req2, req2.messages ++ [Context.assistant("a2")]),
               5
             )

    assistant = Context.assistant("", tool_calls: [ToolCall.new("call", "shell", "{}")])

    {:ok, _id, checkpointed} =
      Continuation.checkpoint_tool_group(
        SessionCase.admit_continuation_dispatch(active2, req2.request_id),
        req2.request_id,
        req2.messages ++ [assistant],
        [%{tool_call_id: "call", name: "shell", arguments: %{}}]
      )

    assert checkpointed.tool_checkpoint.tail == 7
    assert checkpointed.next_boundary_id == 8

    {reconciled, _statuses} = Continuation.reconcile_interrupted(checkpointed, 2)
    assert List.last(reconciled.boundaries).transcript_id == 7
    assert reconciled.next_boundary_id == 8

    # After branching back to 5, archived boundary 7 still prevents complete/external/seed from reusing 6 or 7.
    {:ok, branched} = Continuation.branch_at(reconciled, "archived", 5)

    assert {:error, :invalid_continuation_boundaries} =
             Continuation.seed_messages(branched, [Context.user("x")], 7)

    assert {:error, :invalid_continuation_boundaries} =
             Continuation.complete_external(branched, 7)

    {:ok, req3, active3} = Continuation.begin_request(branched, "req-3", 8, "three")

    assert {:error, :invalid_continuation_boundaries} =
             Continuation.complete(
               active3,
               Outcome.new(req3, req3.messages ++ [Context.assistant("a3")]),
               7
             )

    assert {:ok, ^reconciled} =
             reconciled |> ContinuationCodec.encode() |> ContinuationCodec.decode()
  end

  test "AgentTurn invariants reject duplicate boundaries, invalid branch revisions, bad tail/next_boundary_id, and CanMaintain violations" do
    {:ok, req1, active1} = Continuation.begin_request(Continuation.new(), "r1", 1, "first")

    {:ok, done1} =
      Continuation.complete(
        active1,
        Outcome.new(req1, req1.messages ++ [Context.assistant("a1")]),
        2
      )

    # Strict boundary transcript_id ordering across seed_messages, complete_external, and restore.
    assert {:error, :invalid_continuation_boundaries} =
             Continuation.seed_messages(done1, [Context.user("dup")], 2)

    {:ok, req2, active2} = Continuation.begin_request(done1, "r2", 3, "second")
    assert {:error, :request_active} = Continuation.complete_external(active2, 2)
    quiescent2 = Continuation.interrupt_request(active2)

    assert {:error, :invalid_continuation_boundaries} =
             Continuation.complete_external(quiescent2, 3)

    dup_boundaries = [
      %{transcript_id: 2, message_count: 2, revision: 1, epoch_id: :unknown},
      %{transcript_id: 2, message_count: 4, revision: 2, epoch_id: :unknown}
    ]

    assert {:error, :invalid_continuation_boundaries} =
             Continuation.restore(
               done1.messages ++ [Context.user("u"), Context.assistant("a")],
               2,
               2,
               dup_boundaries,
               %{},
               :lossless
             )

    # Branch snapshot revision validation and CanMaintain guards.
    assert {:error, :request_active} = Continuation.branch_at(active2, "b", 2)
    assert {:error, :request_active} = Continuation.switch_branch(active2, "b")

    assistant = Context.assistant("", tool_calls: [ToolCall.new("c1", "shell", "{}")])

    admitted2 = SessionCase.admit_continuation_dispatch(active2, req2.request_id)

    {:ok, _id, cp} =
      Continuation.checkpoint_tool_group(
        admitted2,
        req2.request_id,
        req2.messages ++ [assistant],
        [
          %{tool_call_id: "c1", name: "shell", arguments: %{}}
        ]
      )

    interrupted = Continuation.interrupt_request(cp)
    assert interrupted.active_request == admitted2.active_request
    assert interrupted.revision == admitted2.active_request.conversation_revision + 1
    assert Continuation.interrupted_checkpoint?(interrupted)
    assert Continuation.interrupt_request(interrupted) == interrupted

    assert {:ok, ^interrupted} =
             interrupted |> ContinuationCodec.encode() |> ContinuationCodec.decode()

    assert {:error, :effect_reconciliation_required} = Continuation.branch_at(interrupted, "b", 2)

    assert {:error, :effect_reconciliation_required} =
             Continuation.switch_branch(interrupted, "b")

    assert {:error, :effect_reconciliation_required} =
             Continuation.complete_external(interrupted, 5)

    # Branch revision bounds in restore/8 and ContinuationCodec.decode/1.
    {:ok, branched} =
      Continuation.complete(
        active2,
        Outcome.new(req2, req2.messages ++ [Context.assistant("a2")]),
        4
      )
      |> then(fn {:ok, d2} -> Continuation.branch_at(d2, "later", 2) end)

    bad_rev_branch = Map.put(branched.branch_messages["later"], :revision, 0)

    assert {:error, :invalid_continuation_branches} =
             Continuation.restore(
               branched.messages,
               branched.revision,
               branched.durable_revision,
               branched.boundaries,
               %{"later" => bad_rev_branch},
               :lossless
             )

    too_high_rev_branch =
      Map.put(branched.branch_messages["later"], :revision, branched.revision + 1)

    assert {:error, :invalid_continuation_branches} =
             Continuation.restore(
               branched.messages,
               branched.revision,
               branched.durable_revision,
               branched.boundaries,
               %{"later" => too_high_rev_branch},
               :lossless
             )

    encoded = ContinuationCodec.encode(branched)

    assert {:error, :invalid_next_boundary_id} =
             encoded |> Map.put("next_boundary_id", 4) |> ContinuationCodec.decode()

    assert {:error, :invalid_continuation_branches} =
             put_in(encoded, ["branches", "later", "revision"], 0)
             |> ContinuationCodec.decode()

    # Tool checkpoint length must strictly exceed continuation messages length (cpN > n).
    short_cp = %{cp.tool_checkpoint | messages: interrupted.messages}

    assert {:error, :invalid_tool_checkpoint} =
             Continuation.restore(
               interrupted.messages,
               interrupted.revision,
               interrupted.durable_revision,
               interrupted.boundaries,
               interrupted.branch_messages,
               :lossless,
               short_cp,
               active_request: interrupted.active_request,
               next_boundary_id: interrupted.next_boundary_id
             )
  end

  test "completion rejects a system message prepended before an existing request system prompt" do
    assert {:ok, continuation} =
             Continuation.restore(
               [ReqLLM.Context.system("durable system prompt")],
               0,
               0,
               [],
               %{},
               :lossless
             )

    {:ok, request, continuation} =
      Continuation.begin_request(continuation, "prefix-check", 1, "approved prompt")

    outcome =
      MingaAgent.Session.Outcome.new(
        request,
        Enum.concat(
          [ReqLLM.Context.system("unrequested system message") | request.messages],
          [ReqLLM.Context.assistant("response")]
        )
      )

    assert {:error, :invalid_checkpoint_progression} =
             Continuation.complete(continuation, outcome, 2)
  end

  test "distinguishes incomplete supported continuations from unknown versions" do
    encoded = ContinuationCodec.encode(Continuation.new())

    required_fields = [
      "provenance",
      "messages",
      "active_request",
      "tool_checkpoint",
      "boundaries",
      "branches",
      "revision",
      "durable_revision"
    ]

    for version <- [2, 3, 4], field <- required_fields do
      incomplete = Map.delete(%{encoded | "version" => version}, field)
      assert ContinuationCodec.decode(incomplete) == {:error, :invalid_continuation}
    end

    assert ContinuationCodec.decode(%{"version" => 99}) ==
             {:error, {:unknown_continuation_version, 99}}
  end

  test "rejects an out-of-range continuation history boundary" do
    encoded = ContinuationCodec.encode(Continuation.new())

    assert {:ok, history} =
             Continuation.seed_messages(Continuation.new(), [Context.user("fixture")], 1)

    [malformed_boundary] = ContinuationCodec.encode(history)["boundaries"]

    assert {:error, :invalid_continuation_boundaries} =
             encoded
             |> Map.put("boundaries", [malformed_boundary])
             |> ContinuationCodec.decode()
  end

  test "v6 rejects current tool results without a canonical matching outcome" do
    transcript = Transcript.new([], ~U[2026-01-01 00:00:00Z], make_ref())

    for metadata <- [
          %{},
          %{is_error: false},
          %{tool_outcome: :complete, is_error: true},
          %{tool_outcome: :denied, is_error: true, tool_outcome_reason: :approval_timeout}
        ] do
      result =
        Context.tool_result_message("shell", "call", "opaque legacy-looking text", metadata)

      assert {:ok, continuation} = Continuation.seed_messages(Continuation.new(), [result], 1)

      assert {:error, :invalid_tool_outcome} =
               Continuation.restore_tool_outcomes(continuation, 6, transcript)
    end
  end

  test "v5 result defaults are versioned and preserve terminal transcript truth and opaque metadata" do
    {:ok, request, continuation} =
      Continuation.begin_request(Continuation.new(), "legacy-result-request", 1, "inspect")

    assistant = Context.assistant("", tool_calls: [ToolCall.new("legacy-call", "shell", "{}")])

    {:ok, checkpoint_id, pending} =
      Continuation.checkpoint_tool_group(
        SessionCase.admit_continuation_dispatch(continuation, request.request_id),
        request.request_id,
        request.messages ++ [assistant],
        [%{tool_call_id: "legacy-call", name: "shell", arguments: %{}}]
      )

    {:ok, admitted} =
      Continuation.admit_tool_effect(
        pending,
        request.request_id,
        checkpoint_id,
        "legacy-call",
        "shell",
        %{}
      )

    timestamp = ~U[2026-01-01 00:00:00Z]
    base_transcript = Transcript.new([], timestamp, make_ref())
    opaque = %{"provider-owned" => %{"blocks" => [1, "kept"]}}

    for {legacy_metadata, transcript_status, expected} <- [
          {%{}, :running, :complete},
          {%{}, :complete, :complete},
          {%{}, :error, :error},
          {%{is_error: true}, :complete, :error},
          {%{is_error: false}, :error, :complete},
          {%{minga_effect_status: :indeterminate}, :running, :error},
          {%{minga_effect_status: :not_executed}, :running, :error}
        ] do
      legacy_result =
        Context.tool_result_message(
          "shell",
          "legacy-call",
          "Tool rejected by user",
          Map.merge(legacy_metadata, opaque)
        )

      {:ok, legacy_continuation} =
        Continuation.complete_tool_effect(
          admitted,
          request.request_id,
          checkpoint_id,
          "legacy-call",
          legacy_result
        )

      tool =
        DisplayToolCall.restore(
          id: "legacy-call",
          name: "shell",
          status: transcript_status,
          is_error: transcript_status == :error,
          result: "preserved display text"
        )

      messages = [{:tool_call, tool}]
      pins = MapSet.new([1])

      transcript =
        Transcript.restore(base_transcript, messages, [1], [], TurnUsage.new(), pins, timestamp)

      assert {:ok, restored} =
               Continuation.restore_tool_outcomes(legacy_continuation, 5, transcript)

      [%{status: {:completed, restored_result}}] = restored.tool_checkpoint.calls
      assert restored_result.metadata.tool_outcome == expected
      assert restored_result.metadata.is_error == (expected != :complete)
      assert restored_result.metadata["provider-owned"] == opaque["provider-owned"]
      assert Enum.map_join(restored_result.content, "", & &1.text) == "Tool rejected by user"
      assert Transcript.messages(transcript) == messages
      assert Transcript.pinned_ids(transcript) == pins
      assert {:ok, ^restored} = Continuation.restore_tool_outcomes(restored, 6, transcript)
    end
  end

  describe "retained output codec" do
    test "preserves output facts and finds refs in frozen branches and checkpoints" do
      text_output = retained_text_output("text-checkpoint", "full retained text")
      image_output = retained_image_output("image-branch", "never serialize these PNG bytes")

      frozen_result =
        Context.tool_result_message("read_file", "frozen-call", "image available", %{
          tool_outcome: :complete,
          is_error: false,
          output: image_output
        })

      assert {:ok, frozen} = Continuation.seed_messages(Continuation.new(), [frozen_result], 1)
      assert {:ok, frozen} = Continuation.branch_at(frozen, "inactive", 1)

      assert {:ok, continuation} =
               Continuation.restore(
                 [],
                 frozen.revision,
                 frozen.revision,
                 [],
                 frozen.branch_messages,
                 :lossless
               )

      assert {:ok, request, continuation} =
               Continuation.begin_request(continuation, "request-output", 1, "inspect")

      assistant = %Message{
        role: :assistant,
        content: [],
        metadata: %{},
        tool_calls: [ToolCall.new("current-call", "read_file", ~s({"path":"a"}))]
      }

      assert {:ok, checkpoint_id, continuation} =
               Continuation.checkpoint_tool_group(
                 SessionCase.admit_continuation_dispatch(continuation, request.request_id),
                 request.request_id,
                 request.messages ++ [assistant],
                 [%{tool_call_id: "current-call", name: "read_file", arguments: %{"path" => "a"}}]
               )

      assert {:ok, continuation} =
               Continuation.admit_tool_effect(
                 continuation,
                 request.request_id,
                 checkpoint_id,
                 "current-call",
                 "read_file",
                 %{"path" => "a"}
               )

      current_result =
        Context.tool_result_message("read_file", "current-call", text_output.view, %{
          tool_outcome: :complete,
          is_error: false,
          output: text_output
        })

      assert {:ok, continuation} =
               Continuation.complete_tool_effect(
                 continuation,
                 request.request_id,
                 checkpoint_id,
                 "current-call",
                 current_result
               )

      encoded = ContinuationCodec.encode(continuation)
      json = JSON.encode!(encoded)

      actual_tokens =
        encoded |> ContinuationCodec.references() |> Enum.map(& &1.token) |> Enum.sort()

      [image_attachment] = image_output.attachments
      expected_tokens = Enum.sort([image_attachment.reference.token, text_output.reference.token])
      assert actual_tokens == expected_tokens

      refute json =~ "never serialize these PNG bytes"
      refute json =~ "payload_bytes"
      refute json =~ "#PID"

      assert {:ok, decoded} = ContinuationCodec.decode(JSON.decode!(json))
      assert decoded == continuation
    end
  end

  test "v2 codec rejects malformed ReqLLM message fields" do
    malformed_messages = [
      %Message{role: :ok, content: []},
      %Message{role: :user, content: [], name: 7}
    ]

    Enum.each(malformed_messages, fn message ->
      continuation = %{Continuation.new() | messages: [message]}
      encoded = ContinuationCodec.encode(continuation)

      assert {:error, :invalid_message} = ContinuationCodec.decode(encoded)
    end)
  end

  test "v2 codec rejects a tool checkpoint without its active request" do
    checkpoint = %{
      version: 1,
      checkpoint_id: "checkpoint-orphan",
      request_id: "request-orphan",
      messages: [Context.user("prompt"), Context.assistant("tool call")],
      tail: 2,
      calls: [
        %{
          tool_call_id: "call-1",
          name: "read_file",
          arguments: %{},
          status: :pending
        }
      ]
    }

    continuation = %{Continuation.new() | tool_checkpoint: checkpoint}

    assert {:error, :invalid_active_request} =
             continuation
             |> ContinuationCodec.encode()
             |> ContinuationCodec.decode()
  end

  test "missing inline attachment data is rejected rather than invented" do
    missing = %Message{
      role: :user,
      content: [%ContentPart{type: :image, data: nil, media_type: "image/png"}]
    }

    assert {:error, :invalid_attachment} =
             Continuation.restore([missing], 1, 1, [], %{}, :lossless)
  end

  test "legacy import is visibly lossy and copies only portable text" do
    display = [
      {:user, "hello", [%{filename: "missing.png"}]},
      {:assistant, "answer"},
      {:thinking, "hidden", true, nil}
    ]

    continuation = Continuation.import_legacy(display)
    assert continuation.provenance == :legacy_reconstructed
    assert continuation.messages == [Context.user("hello"), Context.assistant("answer")]
  end

  test "a provider cannot add a system prefix after request admission" do
    {:ok, request, continuation} =
      Continuation.begin_request(Continuation.new(), "request-system-prefix", 3, [
        Context.user("inspect")
      ])

    assistant = %Message{
      role: :assistant,
      tool_calls: [ToolCall.new("call-system-prefix", "read_file", ~s({"path":"a"}))]
    }

    messages =
      Enum.concat([Context.system("native system prompt") | request.messages], [assistant])

    assert {:error, :invalid_checkpoint_progression} =
             Continuation.checkpoint_tool_group(
               SessionCase.admit_continuation_dispatch(continuation, request.request_id),
               request.request_id,
               messages,
               [
                 %{
                   tool_call_id: "call-system-prefix",
                   name: "read_file",
                   arguments: %{"path" => "a"}
                 }
               ]
             )
  end

  test "checkpoint recovery preserves the exact assistant group and never re-admits an ambiguous call" do
    {:ok, request, continuation} =
      Continuation.begin_request(Continuation.new(), "request-checkpoint", 7, [
        ContentPart.text("inspect"),
        ContentPart.image(<<0, 255, 10>>, "image/png")
      ])

    reasoning = %ReasoningDetails{
      text: "provider reasoning",
      signature: <<9, 0, 9>>,
      encrypted?: true,
      provider: :anthropic,
      format: "anthropic-v1",
      index: 1,
      provider_data: %{"opaque" => <<1, 2, 255>>}
    }

    assistant = %Message{
      role: :assistant,
      content: [
        ContentPart.provider_block(:anthropic, %{
          "type" => "server_tool_use",
          "signature" => <<4, 5, 0>>
        })
      ],
      metadata: %{response_id: "response-checkpoint", phase: :analysis},
      tool_calls: [
        ToolCall.new("call-1", "write_file", ~s({"path":"a","content":"b"})),
        ToolCall.new("call-2", "read_file", ~s({"path":"a"}))
      ],
      reasoning_details: [reasoning]
    }

    calls = [
      %{
        tool_call_id: "call-1",
        name: "write_file",
        arguments: %{"path" => "a", "content" => "b"}
      },
      %{tool_call_id: "call-2", name: "read_file", arguments: %{"path" => "a"}}
    ]

    assert {:ok, checkpoint_id, checkpointed} =
             Continuation.checkpoint_tool_group(
               SessionCase.admit_continuation_dispatch(continuation, request.request_id),
               request.request_id,
               Enum.concat(request.messages, [assistant]),
               calls
             )

    assert {:ok, admitted} =
             Continuation.admit_tool_effect(
               checkpointed,
               request.request_id,
               checkpoint_id,
               "call-1",
               "write_file",
               %{"path" => "a", "content" => "b"}
             )

    assert {:error, :duplicate_admission} =
             Continuation.admit_tool_effect(
               admitted,
               request.request_id,
               checkpoint_id,
               "call-1",
               "write_file",
               %{"path" => "a", "content" => "b"}
             )

    read_result =
      Context.tool_result_message("read_file", "call-2", "b", %{
        is_error: false,
        tool_outcome: :complete
      })

    wrong_result =
      Context.tool_result_message("write_file", "wrong-id", "b", %{
        is_error: false,
        tool_outcome: :complete
      })

    assert {:error, :tool_result_identity_mismatch} =
             Continuation.complete_tool_effect(
               admitted,
               request.request_id,
               checkpoint_id,
               "call-2",
               wrong_result
             )

    assert {:error, :effect_not_admitted} =
             Continuation.complete_tool_effect(
               admitted,
               request.request_id,
               checkpoint_id,
               "call-2",
               read_result
             )

    assert {:ok, both_admitted} =
             Continuation.admit_tool_effect(
               admitted,
               request.request_id,
               checkpoint_id,
               "call-2",
               "read_file",
               %{"path" => "a"}
             )

    assert {:ok, partially_completed} =
             Continuation.complete_tool_effect(
               both_admitted,
               request.request_id,
               checkpoint_id,
               "call-2",
               read_result
             )

    assert {:ok, restored} =
             partially_completed |> ContinuationCodec.encode() |> ContinuationCodec.decode()

    assert restored.tool_checkpoint.messages ==
             Enum.concat(request.messages, [assistant])

    {:ok, output_range} = Range.new(:full, :bytes, 0, 8, 8)
    {:ok, retained_output} = Output.new("captured", :complete, output_range)

    {reconciled, statuses} =
      Continuation.reconcile_interrupted(restored, 11, %{"call-1" => retained_output})

    indeterminate_result =
      Context.tool_result_message(
        "write_file",
        "call-1",
        "Tool effect outcome is indeterminate after interruption. The call was not rerun.",
        %{
          is_error: true,
          tool_outcome: :error,
          minga_effect_status: :indeterminate,
          output: retained_output
        }
      )

    assert statuses == [
             %{
               tool_call_id: "call-1",
               name: "write_file",
               status: :indeterminate,
               result_message: indeterminate_result,
               output: retained_output
             },
             %{
               tool_call_id: "call-2",
               name: "read_file",
               status: :completed,
               result_message: read_result
             }
           ]

    assert Enum.at(reconciled.messages, -3) === assistant

    assert reconciled.messages ==
             Enum.concat(restored.tool_checkpoint.messages, [indeterminate_result, read_result])

    assert reconciled.tool_checkpoint == nil

    assert {:ok, recovered_branch} =
             Continuation.branch_at(reconciled, "recovered", 11)

    assert recovered_branch.messages == reconciled.messages

    assert {:ok, next_request, _continuation} =
             Continuation.begin_request(reconciled, "request-next", 8, "continue safely")

    assert Enum.at(next_request.messages, -4) === assistant
    assert Enum.at(next_request.messages, -3).metadata.minga_effect_status == :indeterminate
  end

  test "tool ids cannot be reused across request groups, including after codec restore, but reset for a new request" do
    assert {:ok, request, active} =
             Continuation.begin_request(
               SessionCase.seed_continuation_prefix(Continuation.new()),
               "request-groups",
               7,
               "write files"
             )

    refute Continuation.tool_call_completed?(Continuation.new(), "call-a")

    calls = [
      %{
        tool_call_id: "call-a",
        name: "write_file",
        arguments: %{"path" => "a", "content" => "first"}
      },
      %{
        tool_call_id: "call-b",
        name: "write_file",
        arguments: %{"path" => "b", "content" => "second"}
      }
    ]

    {completed, messages} =
      Enum.reduce(calls, {active, request.messages}, fn call, {continuation, messages} ->
        assistant = %Message{
          role: :assistant,
          tool_calls: [ToolCall.new(call.tool_call_id, call.name, JSON.encode!(call.arguments))]
        }

        group_messages = Enum.concat(messages, [assistant])

        source =
          case continuation.tool_checkpoint do
            nil -> :initial
            %{checkpoint_id: id} -> {:checkpoint, id}
          end

        assert {:ok, checkpoint_id, checkpointed} =
                 Continuation.checkpoint_tool_group(
                   SessionCase.admit_continuation_dispatch(
                     continuation,
                     request.request_id,
                     source
                   ),
                   request.request_id,
                   group_messages,
                   [call]
                 )

        refute Continuation.tool_call_completed?(checkpointed, call.tool_call_id)

        if call.tool_call_id == "call-b" do
          assert Continuation.tool_call_completed?(checkpointed, "call-a")
        end

        assert {:ok, admitted} =
                 Continuation.admit_tool_effect(
                   checkpointed,
                   request.request_id,
                   checkpoint_id,
                   call.tool_call_id,
                   call.name,
                   call.arguments
                 )

        refute Continuation.tool_call_completed?(admitted, call.tool_call_id)

        result =
          Context.tool_result_message(call.name, call.tool_call_id, "written", %{
            is_error: false,
            tool_outcome: :complete
          })

        assert {:ok, completed} =
                 Continuation.complete_tool_effect(
                   admitted,
                   request.request_id,
                   checkpoint_id,
                   call.tool_call_id,
                   result
                 )

        assert completed.active_request == request
        assert Continuation.tool_call_completed?(completed, call.tool_call_id)
        {completed, Enum.concat(group_messages, [result])}
      end)

    assert {:ok, restored} = completed |> ContinuationCodec.encode() |> ContinuationCodec.decode()
    assert restored.active_request == request
    assert restored.tool_checkpoint == completed.tool_checkpoint

    reused_call = %{
      tool_call_id: "call-a",
      name: "write_file",
      arguments: %{"path" => "different", "content" => "not previously approved"}
    }

    reused_assistant = %Message{
      role: :assistant,
      tool_calls: [
        ToolCall.new(
          reused_call.tool_call_id,
          reused_call.name,
          JSON.encode!(reused_call.arguments)
        )
      ]
    }

    last_checkpoint_id = completed.tool_checkpoint.checkpoint_id

    for continuation <- [completed, restored] do
      assert Continuation.tool_call_completed?(continuation, "call-a")
      assert Continuation.tool_call_completed?(continuation, "call-b")

      assert {:error, :reused_tool_call_id} =
               Continuation.checkpoint_tool_group(
                 SessionCase.admit_continuation_dispatch(
                   continuation,
                   request.request_id,
                   {:checkpoint, last_checkpoint_id}
                 ),
                 request.request_id,
                 Enum.concat(messages, [reused_assistant]),
                 [reused_call]
               )
    end

    outcome = Outcome.new(request, Enum.concat(messages, [Context.assistant("done")]))
    assert {:ok, finished} = Continuation.complete(restored, outcome, 9)
    refute Continuation.tool_call_completed?(finished, "call-a")

    assert {:ok, next_request, next_active} =
             Continuation.begin_request(finished, "request-groups-next", 10, "write another file")

    refute next_request.request_id == request.request_id
    refute Continuation.tool_call_completed?(next_active, "call-a")

    assert {:ok, next_checkpoint_id, next_checkpointed} =
             Continuation.checkpoint_tool_group(
               SessionCase.admit_continuation_dispatch(next_active, next_request.request_id),
               next_request.request_id,
               Enum.concat(next_request.messages, [reused_assistant]),
               [reused_call]
             )

    refute Continuation.tool_call_completed?(next_checkpointed, "call-a")

    assert {:ok, next_admitted} =
             Continuation.admit_tool_effect(
               next_checkpointed,
               next_request.request_id,
               next_checkpoint_id,
               reused_call.tool_call_id,
               reused_call.name,
               reused_call.arguments
             )

    assert {:ok, next_completed} =
             Continuation.complete_tool_effect(
               next_admitted,
               next_request.request_id,
               next_checkpoint_id,
               reused_call.tool_call_id,
               Context.tool_result_message("write_file", "call-a", "written", %{
                 is_error: false,
                 tool_outcome: :complete
               })
             )

    assert next_completed.active_request == next_request
    assert Continuation.tool_call_completed?(next_completed, "call-a")
  end

  test "checkpoint_tool_group requires an admitted dispatch and complete_external requires quiescent state with monotonic transcript_id" do
    alias MingaAgent.Session.TurnExecution

    {:ok, request, active} =
      Continuation.begin_request(
        SessionCase.seed_continuation_prefix(Continuation.new()),
        "ext-1",
        1,
        "one"
      )

    assistant = Context.assistant("", tool_calls: [ToolCall.new("c1", "shell", "{}")])

    assert {:error, :dispatch_not_admitted} =
             Continuation.checkpoint_tool_group(
               active,
               request.request_id,
               request.messages ++ [assistant],
               [%{tool_call_id: "c1", name: "shell", arguments: %{}}]
             )

    assert {:error, :request_active} = Continuation.complete_external(active, 5)

    dispatched = SessionCase.admit_continuation_dispatch(active, request.request_id)

    assert {:ok, checkpoint_id, checkpointed} =
             Continuation.checkpoint_tool_group(
               dispatched,
               request.request_id,
               request.messages ++ [assistant],
               [%{tool_call_id: "c1", name: "shell", arguments: %{}}]
             )

    assert Continuation.tool_start_admitted?(checkpointed, %MingaAgent.Event.ToolStart{
             tool_call_id: "c1",
             name: "shell",
             invocation_key: {request.request_id, checkpoint_id, "c1"}
           })

    refute Continuation.tool_start_admitted?(active, %MingaAgent.Event.ToolStart{
             tool_call_id: "c1",
             name: "shell"
           })

    assert {:error, :effect_reconciliation_required} =
             Continuation.complete_external(checkpointed, 5)

    quiescent = Continuation.interrupt_request(active)
    {:ok, active_turn} = TurnExecution.new() |> TurnExecution.begin_turn()
    assert {:error, :turn_active} = Continuation.complete_external(quiescent, 5, active_turn)

    idle_turn = TurnExecution.new()
    assert {:ok, done} = Continuation.complete_external(quiescent, 5, idle_turn)
    assert done.active_request == nil
    assert Enum.map(done.boundaries, & &1.transcript_id) == [1, 5]

    assert {:error, :invalid_continuation_boundaries} =
             Continuation.complete_external(done, 5, idle_turn)

    assert {:error, :invalid_continuation_boundaries} =
             Continuation.complete_external(done, 4, idle_turn)

    stale_dispatch = %{done | dispatch: dispatched.dispatch}
    assert {:error, :dispatch_active} = Continuation.complete_external(stale_dispatch, 7)
  end

  test "two successive tool groups in one request cleanly replace an all-completed checkpoint and reconcile only the newer group" do
    {:ok, request, started} =
      Continuation.begin_request(Continuation.new(), "req-two-groups", 1, "inspect")

    args1 = %{"command" => "pwd"}
    calls1 = [%{tool_call_id: "g1", name: "shell", arguments: args1}]

    assistant1 =
      Context.assistant("",
        tool_calls: [ToolCall.new("g1", "shell", JSON.encode!(args1))]
      )

    {:ok, cp1_id, cp1} =
      Continuation.checkpoint_tool_group(
        SessionCase.admit_continuation_dispatch(started, request.request_id),
        request.request_id,
        request.messages ++ [assistant1],
        calls1,
        min_tail_id: 2
      )

    # An unresolved checkpoint cannot dispatch or be replaced by a second tool group yet.
    assert {:error, :unresolved_tool_checkpoint} =
             Continuation.begin_dispatch(
               cp1,
               request.request_id,
               {:checkpoint, cp1_id},
               [],
               nil,
               self()
             )

    {:ok, cp1} =
      Continuation.admit_tool_effect(cp1, request.request_id, cp1_id, "g1", "shell", args1)

    result1 =
      Context.tool_result_message("shell", "g1", "/tmp", %{
        tool_outcome: :complete,
        is_error: false
      })

    {:ok, cp1} =
      Continuation.complete_tool_effect(cp1, request.request_id, cp1_id, "g1", result1)

    steering = [Context.user("also check README")]

    {:ok, dispatch2, dispatched_messages, cp1_frozen} =
      Continuation.begin_dispatch(
        cp1,
        request.request_id,
        {:checkpoint, cp1_id},
        steering,
        nil,
        self()
      )

    assert dispatched_messages == request.messages ++ [assistant1, result1] ++ steering
    assert cp1_frozen.tool_checkpoint.version == 2

    selection = ModelSelectionFixture.selection(model_provider: "test")
    limits = selection.policy.limits

    evidence =
      MingaAgent.ModelSelection.Policy.RequestCapacity.assess(
        limits,
        {:provider_count, 1},
        {:encoded, 16},
        100_000
      )

    {:ok, cp1_admitted} =
      Continuation.assess_dispatch(
        cp1_frozen,
        dispatch2,
        :crypto.hash(:sha256, "group-2"),
        evidence
      )

    args2 = %{"path" => "README.md"}
    calls2 = [%{tool_call_id: "g2", name: "read_file", arguments: args2}]

    assistant2 =
      Context.assistant("",
        tool_calls: [ToolCall.new("g2", "read_file", JSON.encode!(args2))]
      )

    # Reusing group 1's tool_call_id in group 2 is rejected cleanly.
    assert {:error, :reused_tool_call_id} =
             Continuation.checkpoint_tool_group(
               cp1_admitted,
               request.request_id,
               dispatched_messages ++ [assistant2],
               [%{tool_call_id: "g1", name: "read_file", arguments: args2}],
               min_tail_id: 3
             )

    {:ok, cp2_id, cp2} =
      Continuation.checkpoint_tool_group(
        cp1_admitted,
        request.request_id,
        dispatched_messages ++ [assistant2],
        calls2,
        min_tail_id: 3
      )

    assert cp2_id != cp1_id
    assert cp2.tool_checkpoint.version == 1
    assert cp2.tool_checkpoint.tail > cp1.tool_checkpoint.tail
    assert cp2.next_boundary_id > cp2.tool_checkpoint.tail
    assert cp2.dispatch == nil
    refute Map.has_key?(cp2.tool_checkpoint, :steering)

    interrupted = Continuation.interrupt_request(cp2)

    {reconciled, [%{tool_call_id: "g2", status: :not_executed}]} =
      Continuation.reconcile_interrupted(interrupted, cp2.tool_checkpoint.tail)

    assert reconciled.active_request == nil
    assert reconciled.tool_checkpoint == nil
    assert length(reconciled.messages) == length(dispatched_messages) + 2

    encoded = ContinuationCodec.encode(reconciled)
    assert {:ok, ^reconciled} = ContinuationCodec.decode(encoded)
  end

  @spec retained_text_output(String.t(), binary()) :: Output.t()
  defp retained_text_output(id, payload) do
    reference = retained_reference(id, "text/plain", payload)
    {:ok, range} = Range.new(:full, :bytes, 0, byte_size(payload), byte_size(payload))

    {:ok, revision} =
      Revision.new(
        source_kind: :disk,
        source_id: "fixture.txt",
        scope: range,
        generation: 7,
        sha256: Reference.digest(payload)
      )

    {:ok, output} =
      Output.new("full retained", :complete, range,
        presentation: {:truncated, 5},
        reference: reference,
        revision: revision
      )

    output
  end

  @spec retained_image_output(String.t(), binary()) :: Output.t()
  defp retained_image_output(id, payload) do
    reference = retained_reference(id, "image/png", payload)
    {:ok, attachment} = Attachment.image(reference, "fixture.png")
    {:ok, range} = Range.new(:full, :bytes, 0, byte_size(payload), byte_size(payload))

    {:ok, output} =
      Output.new("[image: fixture.png]", :complete, range,
        reference: reference,
        attachments: [attachment]
      )

    output
  end

  @spec retained_reference(String.t(), String.t(), binary()) :: Reference.t()
  defp retained_reference(id, media_type, payload) do
    artifact_id = String.pad_trailing(id, 32, "x")
    {:ok, token} = Reference.token("codec-session", artifact_id)

    {:ok, reference} =
      Reference.new(
        token: token,
        media_type: media_type,
        bytes: byte_size(payload),
        sha256: Reference.digest(payload)
      )

    reference
  end
end
