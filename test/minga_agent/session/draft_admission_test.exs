defmodule MingaAgent.Session.DraftAdmissionTest do
  use MingaAgent.Test.PrefixSessionCase, async: true

  alias Minga.Test.Call
  alias MingaAgent.DraftAttachment
  alias MingaAgent.DraftImages
  alias MingaAgent.DraftSnapshot
  alias MingaAgent.Session
  alias MingaAgent.Session.TurnExecution
  alias MingaAgent.SessionStore
  alias ReqLLM.Message.ContentPart

  test "recalled sends use only recalled input and preserve the entire saved draft", context do
    session = start_session(context, tool_call?: false)
    id = Session.session_id(session)
    {revision, draft, opts} = save_unrelated_draft(context, id)
    authority = remote_authority(session)

    assert {:reply, {:error, :stale_target}} =
             session
             |> Session.request_composer_send({:recalled, "another record"}, "Previous prompt")
             |> :gen_server.wait_response(wait_timeout())

    assert {:error, :not_driver} =
             Session.remote_composer(
               session,
               id,
               {self(), "stale receipt"},
               {:send_recalled, "Previous prompt", "Previous prompt"}
             )

    assert {:error, :invalid_recalled_input} =
             Session.remote_composer(
               session,
               id,
               authority,
               {:send_recalled, "Borrow " <> DraftImages.marker(1), nil}
             )

    retained = ContentPart.image("fixture", "image/png", %{reference: :retained_fixture})

    assert {:reply, {:error, :invalid_recalled_input}} =
             session
             |> Session.request_composer_send({:recalled, id}, [retained])
             |> :gen_server.wait_response(wait_timeout())

    assert {:error, :invalid_recalled_input} =
             Session.remote_composer(
               session,
               id,
               authority,
               {:send_recalled, [ContentPart.text("Remote recall is text")], nil}
             )

    refute_received {:transport_request, _, _, _}
    assert {:ok, ^revision, ^draft} = SessionStore.read_presentation(id, context.store_dir, opts)

    content = [ContentPart.text("Earlier resolved prompt")]

    assert {:reply, {:sent, {^id, _request, 1}}} =
             session
             |> Session.request_composer_send({:recalled, id}, content, "Earlier authored prompt")
             |> :gen_server.wait_response(wait_timeout())

    assert_receive {:transport_request, 1, messages, _}
    assert Enum.any?(messages, &match?(%{role: :user, content: ^content}, &1))
    await_idle(session)
    assert {:ok, ^revision, ^draft} = SessionStore.read_presentation(id, context.store_dir, opts)

    assert {:sent, {^id, _request, 1}} =
             Session.remote_composer(
               session,
               id,
               authority,
               {:send_recalled, "Earlier remote prompt", "Earlier remote prompt"}
             )

    assert_receive {:transport_request, 2, messages, _}
    content = [ContentPart.text("Earlier remote prompt")]
    assert Enum.any?(messages, &match?(%{role: :user, content: ^content}, &1))
    await_idle(session)
    assert {:ok, ^revision, ^draft} = SessionStore.read_presentation(id, context.store_dir, opts)
  end

  test "recalled inputs queue only against the current fence and leave the entire saved draft intact",
       context do
    session = start_session(context, tool_call?: false, hold_transport: 1)
    id = Session.session_id(session)
    {revision, draft, opts} = save_unrelated_draft(context, id)
    authority = remote_authority(session)

    assert :ok = Session.send_prompt(session, "Active turn")
    assert_receive {:transport_held, 1, _transport}
    assert {:ok, {^id, request_id, 1} = target} = Session.queue_target(session, id)

    assert {:reply, {:error, :queue_target_unavailable}} =
             session
             |> Session.request_composer_send({:recalled, id}, "Must not queue")
             |> :gen_server.wait_response(wait_timeout())

    assert {:error, :invalid_recalled_input} =
             Session.remote_composer(
               session,
               id,
               authority,
               {:queue_recalled, target, :follow_up, [ContentPart.text("Remote recall is text")],
                nil}
             )

    assert {:reply, {:queued, :follow_up}} =
             session
             |> Session.request_queued_recall(target, :follow_up, "Local payload", "Local source")
             |> :gen_server.wait_response(wait_timeout())

    assert {:error, :queue_submission_stale} =
             Session.remote_composer(
               session,
               id,
               authority,
               {:queue_recalled, target, :follow_up, "Duplicate", "Duplicate"}
             )

    assert {:ok, {^id, ^request_id, 2} = next} = Session.queue_target(session, id)

    assert {:reply, {:error, :queue_submission_stale}} =
             session
             |> Session.request_queued_recall(
               {id, "past turn", 2},
               :steering,
               "Wrong turn",
               "Wrong turn"
             )
             |> :gen_server.wait_response(wait_timeout())

    assert {:queued, :steering} =
             Session.remote_composer(
               session,
               id,
               authority,
               {:queue_recalled, next, :steering, "Remote payload", "Remote source"}
             )

    assert_receive {:agent_event, ^session, {:prompt_queued, "Local source", :follow_up}}
    assert_receive {:agent_event, ^session, {:prompt_queued, "Remote source", :steering}}
    assert {:ok, %{pending_inputs: pending}} = SessionStore.load(id, context.store_dir, opts)
    restored = TurnExecution.restore_pending_inputs(pending)
    assert TurnExecution.queues(restored) == {["Remote payload"], ["Local payload"]}
    assert {:ok, "Local source"} = TurnExecution.queued_editable_text(restored, 1, 1)
    assert {:ok, "Remote source"} = TurnExecution.queued_editable_text(restored, 2, 1)
    assert {:ok, ^revision, ^draft} = SessionStore.read_presentation(id, context.store_dir, opts)

    assert %{stop_target: stop_target} = Session.editor_snapshot(session)
    assert :ok = Session.stop_turn(session, stop_target)

    assert {:reply, {:error, :turn_not_active}} =
             session
             |> Session.request_queued_recall(next, :steering, "Too late", "Too late")
             |> :gen_server.wait_response(wait_timeout())

    assert Session.get_queued_messages(session) == {["Remote payload"], ["Local payload"]}
    refute_received {:transport_request, 2, _, _}
    assert {:ok, ^revision, ^draft} = SessionStore.read_presentation(id, context.store_dir, opts)
  end

  defp save_unrelated_draft(context, id) do
    opts = [artifact_runtime: context.runtime]

    draft = %DraftSnapshot{
      text: "Keep this draft " <> DraftImages.marker(1),
      cursor: {0, 4},
      paste_blocks: [{"Keep this paste block", false}],
      attachments: []
    }

    selection = {:selection, "example.ex", "example.ex", "Only the saved draft can attach this."}

    assert {:ok, 1, attachment} =
             SessionStore.attach_text(id, 0, draft, selection, context.store_dir, opts)

    image = %{
      object_id: 1,
      number: 1,
      name: "saved.png",
      media_type: "image/png",
      bytes: <<137, 80, 78, 71>>
    }

    draft = %{draft | attachments: [attachment]}

    assert {:ok, 2, {:images, [{1, saved_image}]}} =
             SessionStore.attach_images(id, 1, draft, [image], context.store_dir, opts)

    {2, %{draft | images: DraftImages.put(draft.images, 1, saved_image)}, opts}
  end

  defp remote_authority(session) do
    assert {:ok, _attachment} = Session.broker_attach(session, self(), :driver, true)
    assert_receive {:agent_question_attachment, ^session, receipt}
    {self(), receipt}
  end

  test "attached send rejects stale revisions and preserves each distinct snapshot kind",
       context do
    session = start_session(context, tool_call?: false)
    id = Session.session_id(session)
    opts = [artifact_runtime: context.runtime]

    draft = %DraftSnapshot{
      text: "Explain this",
      cursor: {0, 12},
      paste_blocks: [],
      attachments: []
    }

    text = "αβ\ntrailing spaces  \n"
    selection = {:selection, "example.ex", "example.ex", text}

    assert {:ok, 1, attachment} =
             SessionStore.attach_text(id, 0, draft, selection, context.store_dir, opts)

    {token, _digest} = identity = DraftAttachment.identity(attachment)
    unsaved_text = "Unsaved edit\n" <> text
    buffer = {:buffer, "example.ex", "example.ex", unsaved_text}

    assert {:ok, 2, whole_buffer} =
             SessionStore.attach_text(
               id,
               1,
               %{draft | attachments: [attachment]},
               buffer,
               context.store_dir,
               opts
             )

    buffer_identity = DraftAttachment.identity(whole_buffer)
    saved_text = "Saved on disk\n" <> text
    file = {:file, "/project/example.ex", "example.ex", saved_text}

    assert {:ok, 3, saved_file} =
             SessionStore.attach_text(
               id,
               2,
               %{draft | attachments: [whole_buffer, attachment]},
               file,
               context.store_dir,
               opts
             )

    file_identity = DraftAttachment.identity(saved_file)
    diagnostic_text = "warning line 2, column 1 (utf8) [fixture linter]: Check this expression\n"
    diagnostics = {:diagnostics, "/project/example.ex", "example.ex", diagnostic_text}

    assert {:ok, 4, retained_diagnostics} =
             SessionStore.attach_text(
               id,
               3,
               %{draft | attachments: [saved_file, whole_buffer, attachment]},
               diagnostics,
               context.store_dir,
               opts
             )

    diagnostic_identity = DraftAttachment.identity(retained_diagnostics)
    messages_before = Session.messages(session)

    assert {:error, :draft_attachments_changed} =
             Session.send_attached_prompt(
               session,
               id,
               [diagnostic_identity, file_identity, buffer_identity, {token, "wrong revision"}],
               draft.text
             )

    refute_received {:transport_request, _, _, _}
    assert Session.messages(session) == messages_before

    assert {:ok, 5} =
             Session.send_attached_prompt(
               session,
               id,
               [diagnostic_identity, file_identity, buffer_identity, identity],
               draft.text
             )

    assert_receive {:transport_request, 1, messages, _options}

    assert [
             %{type: :text, text: "Explain this"},
             %{type: :text, text: diagnostic_snapshot},
             %{type: :text, text: file_snapshot},
             %{type: :text, text: buffer_snapshot},
             %{type: :text, text: selection_snapshot}
           ] =
             List.last(messages).content

    assert diagnostic_snapshot == "\n\nDiagnostics snapshot: example.ex\n" <> diagnostic_text
    assert file_snapshot == "\n\nFile snapshot: example.ex\n" <> saved_text
    assert buffer_snapshot == "\n\nBuffer snapshot: example.ex\n" <> unsaved_text
    assert selection_snapshot == "\n\nSelection snapshot: example.ex\n" <> text
    await_idle(session)
    assert {:ok, _conversation} = SessionStore.load(id, context.store_dir, opts)
    assert {:ok, 5, nil} = SessionStore.read_presentation(id, context.store_dir, opts)
  end

  test "new task adopts ordered context once before the real request encoder", context do
    session = start_session(context, tool_call?: false, wire?: true)
    id = Session.session_id(session)
    opts = [artifact_runtime: context.runtime]
    goal = "Explain this"

    snapshots = [
      {:selection, "/project/a.ex", "a.ex", "unsaved α\n"},
      {:file, "/project/b.ex", "b.ex", "captured second\n"}
    ]

    request = Session.request_start_attached_task(session, id, goal, snapshots)
    assert {:reply, {:ok, 1, shown}} = :gen_server.wait_response(request, wait_timeout())
    refute_received {:transport_request, _, _, _}
    request = Session.request_admit_attached_task(session, id, 1, shown)
    assert {:reply, {:ok, 2}} = :gen_server.wait_response(request, wait_timeout())
    assert_receive {:transport_request, 1, messages, _}

    expected = [
      goal,
      "\n\nSelection snapshot: a.ex\nunsaved α\n",
      "\n\nFile snapshot: b.ex\ncaptured second\n"
    ]

    assert Enum.map(List.last(messages).content, & &1.text) == expected
    assert_receive {:wire_request, 1, wire}
    user = Enum.find(wire["input"], &(&1["role"] == "user"))
    assert Enum.map(user["content"], & &1["text"]) == expected
    await_idle(session)
    assert {:ok, 2, nil} = SessionStore.read_presentation(id, context.store_dir, opts)
    retry = Session.request_start_attached_task(session, id, goal, snapshots)

    assert {:reply, {:error, {:stale_draft_revision, 2}}} =
             :gen_server.wait_response(retry, wait_timeout())

    replay = Session.request_admit_attached_task(session, id, 1, shown)

    assert {:reply, {:error, :draft_attachments_changed}} =
             :gen_server.wait_response(replay, wait_timeout())

    refute_received {:transport_request, _, _, _}
  end

  test "a nonpersistent session refuses New Task context without a goal-only request", context do
    session = start_session(context, tool_call?: false, session_opts: [persist?: false])
    id = Session.session_id(session)

    request =
      Session.request_start_attached_task(session, id, "goal", [{:selection, "a", "a", "unsaved"}])

    assert {:reply, {:error, :not_persistent}} =
             :gen_server.wait_response(request, wait_timeout())

    refute_received {:transport_request, _, _, _}

    assert {:ok, 0, nil} =
             SessionStore.read_presentation(id, context.store_dir,
               artifact_runtime: context.runtime
             )
  end

  test "failed New Task adoption does not send a partial request", context do
    session = start_session(context, tool_call?: false)
    id = Session.session_id(session)

    request =
      Session.request_start_attached_task(session, id, "goal", [
        {:selection, "a", "a", "unsaved"},
        {:file, "b", "b", ""}
      ])

    assert {:reply, {:error, :invalid_attachment_text}} =
             :gen_server.wait_response(request, wait_timeout())

    refute_received {:transport_request, _, _, _}

    assert {:ok, 0, nil} =
             SessionStore.read_presentation(id, context.store_dir,
               artifact_runtime: context.runtime
             )
  end

  test "an unresolved model refuses attached New Task and retains the adopted draft", context do
    session =
      start_session(context, model: "openai:missing-model", provider?: false, tool_call?: false)

    id = Session.session_id(session)
    opts = [artifact_runtime: context.runtime]

    request =
      Session.request_start_attached_task(session, id, "goal", [{:selection, "a", "a", "unsaved"}])

    assert {:reply, {:ok, 1, shown}} = :gen_server.wait_response(request, wait_timeout())
    request = Session.request_admit_attached_task(session, id, 1, shown)

    assert {:reply, {:error, :attachment_route_unsupported}} =
             :gen_server.wait_response(request, wait_timeout())

    refute_received {:transport_request, _, _, _}

    assert {:ok, 1, %DraftSnapshot{text: "goal", attachments: [attachment]}} =
             SessionStore.read_presentation(id, context.store_dir, opts)

    assert {:ok, ^attachment, "unsaved"} =
             SessionStore.read_draft_attachment(
               id,
               DraftAttachment.identity(attachment),
               context.store_dir,
               opts
             )
  end

  test "drawer retry preserves frozen input until adoption, then admits the exact saved first draft once",
       context do
    alias Minga.RenderModel.UI.TasksDrawer
    alias MingaEditor.Agent.{SessionFollowUp, TaskWorkflow}
    alias MingaEditor.RenderModel.UI.TasksDrawerBuilder
    alias MingaEditor.RenderPipeline.TestHelpers
    alias MingaEditor.Shell.Traditional.TasksDrawerWorkflow, as: Drawer

    session =
      start_session(context,
        model: "openai:missing-model",
        provider?: false,
        tool_call?: false,
        wire?: true
      )

    id = Session.session_id(session)
    opts = [artifact_runtime: context.runtime]
    goal = "Explain captured context"
    snapshots = [{:selection, "a", "a", "unsaved α"}, {:buffer, "b", "b", "second snapshot"}]
    record = Path.join(SessionStore.sessions_dir(context.store_dir), "#{id}.json")
    File.mkdir_p!(Path.dirname(record))
    # An unavailable record refuses adoption before any transport admission.
    moved = if File.exists?(record), do: File.rename!(record, record <> ".held")
    File.mkdir!(record)

    state = TestHelpers.base_state(rendering: :disabled)
    state = TaskWorkflow.follow(state, session, session_id: id, title: goal)
    state = SessionFollowUp.run(state, id, session, {:attached_task, goal, make_ref(), snapshots})
    failed = first_task_reply(state)

    assert [%{phase: :refused, work: {:attached_task, ^goal, _, ^snapshots}}] =
             Map.values(failed.agent_connection.session_follow_ups)

    assert SessionFollowUp.attached_task_pending?(failed, id)
    refute inspect(failed.agent_connection.session_follow_ups) =~ "unsaved α"
    refute_received {:transport_request, _, _, _}

    File.rmdir!(record)
    if moved == :ok, do: File.rename!(record <> ".held", record)
    assert {:ok, 0, nil} = SessionStore.read_presentation(id, context.store_dir, opts)

    failed = Drawer.open(failed)
    row = failed |> TasksDrawerBuilder.build_for_editor(true) |> TasksDrawer.selected()
    assert {"r", "Retry"} in row.actions
    retrying = Drawer.run(failed, :tasks_retry)

    assert [pending = %{phase: {:awaiting, _}}] =
             Map.values(retrying.agent_connection.session_follow_ups)

    overdue = SessionFollowUp.timeout(retrying, pending.token)
    not_resent = Drawer.run(overdue, :tasks_retry)

    assert not_resent.agent_connection.session_follow_ups ==
             overdue.agent_connection.session_follow_ups

    adopted = first_task_reply(not_resent)
    refused = first_task_reply(adopted)

    assert [%{phase: :refused, work: :first_task}] =
             Map.values(refused.agent_connection.session_follow_ups)

    assert {:ok, 1, %DraftSnapshot{text: ^goal} = saved} =
             SessionStore.read_presentation(id, context.store_dir, opts)

    shown = Enum.map(saved.attachments, &DraftAttachment.identity/1)

    assert {:ok, 1, retained} =
             SessionStore.resolve_draft_attachments(id, shown, context.store_dir, opts)

    assert Enum.map(retained, &elem(&1, 1)) == ["unsaved α", "second snapshot"]
    refute_received {:transport_request, _, _, _}

    # Opening the refused task restores the canonical saved composer. Drawer Retry must
    # also retire that presentation once the exact revision is admitted.
    alias MingaEditor.Agent.{DraftSave, PromptBuffer, UIState}
    alias MingaEditor.State.{Conversation, Conversations}

    assert {:ok, ui} = PromptBuffer.restore_draft(UIState.new(), saved)
    buffer = ui.panel.prompt_buffer
    marker = Minga.Buffer.inspection_marker(buffer)
    draft_save = DraftSave.loading({session, id}, buffer, make_ref(), marker)
    ui = UIState.project_draft_save(ui, DraftSave.loaded(draft_save, 1, marker, saved))
    refused = Conversations.open(refused, Conversation.attach(Conversation.new(id, ui), session))

    assert :ok = Session.set_model(session, "openai:gpt-6.1-sol", Call.timeout())
    output = Drawer.run(refused, :tasks_output)
    model = TasksDrawerBuilder.build_for_editor(output, true)
    assert {"r", "Retry"} in model.hints
    final = output |> Drawer.click("", "r", {model.key_offer, false}) |> first_task_reply()
    assert final.agent_connection.session_follow_ups == %{}
    assert {:ok, %{ui: settled}} = Conversations.fetch(final, id)
    assert PromptBuffer.input_empty?(settled)
    assert settled.draft_save.attachments == []
    assert_receive {:transport_request, 1, messages, _}

    expected = [
      goal,
      "\n\nSelection snapshot: a\nunsaved α",
      "\n\nBuffer snapshot: b\nsecond snapshot"
    ]

    assert Enum.map(List.last(messages).content, & &1.text) == expected
    assert_receive {:wire_request, 1, wire}
    user = Enum.find(wire["input"], &(&1["role"] == "user"))
    assert Enum.map(user["content"], & &1["text"]) == expected
    await_idle(session)
    assert {:ok, 2, nil} = SessionStore.read_presentation(id, context.store_dir, opts)
    refute_received {:transport_request, _, _, _}
  end

  test "a successful composer admission retires the refused first draft before drawer Retry continues the same task",
       context do
    alias MingaEditor.Agent.{
      DraftSave,
      DraftWorkflow,
      PromptBuffer,
      SessionFollowUp,
      TaskWorkflow,
      TurnRequest,
      UIState
    }

    alias MingaEditor.Commands.Agent
    alias MingaEditor.RenderPipeline.TestHelpers
    alias MingaEditor.Shell.Traditional.{TasksDrawerWorkflow, Workflow}
    alias MingaEditor.State.{Conversation, Conversations}

    session =
      start_session(context,
        model: "openai:missing-model",
        provider?: false,
        tool_call?: false,
        wire?: true,
        hold_transport: 1
      )

    id = Session.session_id(session)
    opts = [artifact_runtime: context.runtime]
    goal = "Explain the captured source"
    snapshots = [{:selection, "a", "a", "original unsaved"}, {:file, "b", "b", "original file"}]

    refused =
      TestHelpers.base_state(rendering: :disabled)
      |> TaskWorkflow.follow(session, session_id: id, title: goal)
      |> SessionFollowUp.run(id, session, {:attached_task, goal, make_ref(), snapshots})
      |> first_task_reply()
      |> first_task_reply()

    assert [%{phase: :refused, work: :first_task}] =
             Map.values(refused.agent_connection.session_follow_ups)

    assert {:ok, 1, saved} = SessionStore.read_presentation(id, context.store_dir, opts)
    refute_received {:transport_request, _, _, _}

    assert :ok = Session.set_model(session, "openai:gpt-6.1-sol", Call.timeout())
    assert {:ok, ui} = PromptBuffer.restore_draft(UIState.new(), saved)
    buffer = ui.panel.prompt_buffer
    marker = Minga.Buffer.inspection_marker(buffer)
    save = DraftSave.loading({session, id}, buffer, make_ref(), marker)

    ui =
      ui
      |> UIState.project_connection(Session.editor_snapshot(session).connection)
      |> UIState.project_draft_save(DraftSave.loaded(save, 1, marker, saved))

    opened =
      refused
      |> Conversations.open(Conversation.attach(Conversation.new(id, ui), session))
      |> Conversations.remember(id)
      |> Workflow.install_agent_ui(ui)

    revised_goal = "Explain the revised source"
    revised = PromptBuffer.set_prompt_text(opened.workspace.agent_ui, revised_goal)
    opened = Workflow.install_agent_ui(opened, revised)
    [removed | _] = saved.attachments

    opened =
      opened
      |> DraftWorkflow.remove_attachment(id, {session, id}, DraftAttachment.identity(removed))
      |> first_task_draft_reply(session, id)

    opened =
      opened
      |> DraftWorkflow.attach_text(
        id,
        {session, id},
        {:buffer, "c", "c", "replacement captured bytes"}
      )
      |> first_task_draft_reply(session, id)

    assert {:ok, revision, current} = SessionStore.read_presentation(id, context.store_dir, opts)
    assert revision > 1 and current.text == revised_goal
    shown = Enum.map(current.attachments, &DraftAttachment.identity/1)
    ui = opened.workspace.agent_ui

    opened = %{
      opened
      | frontend: MingaEditor.State.Frontend.composer_input(opened.frontend, ui.draft_save.offer)
    }

    assert {:attached, {^session, ^id}, ^shown} = DraftWorkflow.submission(opened)
    sending = Agent.submit_prompt(opened)

    assert [
             request = %{
               session: ^session,
               work: {:send, {:first_task, ^id, ^revision, ^shown}, _, ^revised_goal}
             }
           ] =
             Map.values(sending.agent_connection.turn_requests)

    assert [%{token: token, phase: {:awaiting, _}, work: :first_task}] =
             Map.values(sending.agent_connection.session_follow_ups)

    assert request.token == token

    for stale <- [
          %{request | token: make_ref()},
          %{request | conversation: "other"},
          %{request | session: self()},
          %{request | work: {:continue, {id, "other"}}},
          %{request | work: {:send, :follow_up, "queued", "queued"}}
        ] do
      assert {^sending, _} =
               SessionFollowUp.composer_answered(sending, stale, {:ok, revision + 1})
    end

    # Retry while the canonical send is in flight cannot arm another first-task request.
    sending = sending |> TasksDrawerWorkflow.open() |> TasksDrawerWorkflow.run(:tasks_retry)

    assert [%{token: ^token, work: :first_task}] =
             Map.values(sending.agent_connection.session_follow_ups)

    # The same claim stays fenced when overdue, lost, or bound to a replaced session.
    sending = SessionFollowUp.timeout(sending, token)
    overdue_retry = TasksDrawerWorkflow.run(sending, :tasks_retry)

    assert overdue_retry.agent_connection.session_follow_ups ==
             sending.agent_connection.session_follow_ups

    {lost, :session_down} = SessionFollowUp.composer_answered(sending, request, :session_down)

    assert [%{phase: :uncertain, work: :first_task}] =
             Map.values(lost.agent_connection.session_follow_ups)

    assert {:handled, blocked} = SessionFollowUp.retry_attached_task(lost, session, id)
    assert blocked.agent_connection.session_follow_ups == lost.agent_connection.session_follow_ups
    replaced = Conversations.update(sending, id, &Conversation.attach(&1, self()))

    {invalidated, :session_down} =
      SessionFollowUp.composer_answered(replaced, request, {:ok, revision + 1})

    assert [%{phase: :uncertain, work: :first_task}] =
             Map.values(invalidated.agent_connection.session_follow_ups)

    # Focus can move while the request is out. Its answer still settles the issuing composer.
    other_ui = UIState.new()

    sending =
      sending
      |> Conversations.open(Conversation.new("other", other_ui))
      |> Conversations.remember("other")
      |> Workflow.install_agent_ui(other_ui)

    settled =
      receive do
        {[:alias | _], _} = reply ->
          assert {:handled, next} = TurnRequest.response(sending, reply)
          next
      after
        wait_timeout() -> flunk("expected canonical composer admission")
      end

    assert settled.agent_connection.session_follow_ups == %{}
    assert {:ok, %{ui: admitted_ui}} = Conversations.fetch(settled, id)
    assert PromptBuffer.input_empty?(admitted_ui)
    assert settled.last_conversation == "other"
    assert {:ok, consumed, nil} = SessionStore.read_presentation(id, context.store_dir, opts)
    assert consumed == revision + 1
    assert_receive {:transport_request, 1, first_messages, _}
    assert_receive {:transport_held, 1, _transport}

    expected = [
      revised_goal,
      "\n\nBuffer snapshot: c\nreplacement captured bytes",
      "\n\nFile snapshot: b\noriginal file"
    ]

    assert Enum.map(List.last(first_messages).content, & &1.text) == expected
    refute_received {:transport_request, _, _, _}

    # Stopping the first actual transport leaves a resumable stopped turn. Retry must
    # continue that history, not adopt or submit the now-consumed saved draft as another user message.
    %{stop_target: {^id, _} = stop_target} = Session.editor_snapshot(session)
    assert :ok = Session.stop_turn(session, stop_target)
    assert_receive {:agent_event, ^session, {:status_changed, :stopped}}
    assert_receive {:agent_event, ^session, {:resumable_boundary, _}}
    assert_receive {:agent_event, ^session, {:continue_target_changed, ^stop_target}}

    stopped =
      settled
      |> TaskWorkflow.observe(session, {:status_changed, :thinking})
      |> TaskWorkflow.observe(session, {:status_changed, :stopped})
      |> TaskWorkflow.observe(session, {:continue_target_changed, stop_target})

    retried = TasksDrawerWorkflow.run(stopped, :tasks_retry)
    assert retried.agent_connection.session_follow_ups == %{}
    assert_receive {:transport_request, 2, _messages, _}
    assert_receive {:wire_request, 2, retry_wire}

    assert [user, %{"content" => [%{"text" => continuation}]}] =
             Enum.filter(retry_wire["input"], &(&1["role"] == "user"))

    assert Enum.map(user["content"], & &1["text"]) == expected
    assert continuation =~ "continue from where you left off"
    await_idle(session)
    admitted_text = Enum.join(expected)

    assert [{:user, ^admitted_text}] =
             Enum.filter(Session.messages(session), &match?({:user, _}, &1))

    assert {:ok, ^consumed, nil} = SessionStore.read_presentation(id, context.store_dir, opts)
    refute_received {:transport_request, _, _, _}
  end

  for send_path <- [:drawer, :composer] do
    @tag send_path: send_path
    test "the revised first turn with its last attachment removed consumes the exact saved revision (#{send_path})",
         %{send_path: send_path} = context do
      alias MingaEditor.Agent.{
        DraftSave,
        DraftWorkflow,
        PromptBuffer,
        SessionFollowUp,
        TaskWorkflow,
        TurnRequest,
        UIState
      }

      alias MingaEditor.Commands.Agent
      alias MingaEditor.RenderPipeline.TestHelpers
      alias MingaEditor.Shell.Traditional.{TasksDrawerWorkflow, Workflow}
      alias MingaEditor.State.{Conversation, Conversations}

      session =
        start_session(context,
          model: "openai:missing-model",
          provider?: false,
          tool_call?: false
        )

      id = Session.session_id(session)
      opts = [artifact_runtime: context.runtime]

      refused =
        TestHelpers.base_state(rendering: :disabled)
        |> TaskWorkflow.follow(session, session_id: id, title: "initial goal")
        |> SessionFollowUp.run(
          id,
          session,
          {:attached_task, "initial goal", make_ref(),
           [{:selection, "a", "a", "removed private bytes"}]}
        )
        |> first_task_reply()
        |> first_task_reply()

      assert {:ok, 1, %DraftSnapshot{attachments: [attachment]} = saved} =
               SessionStore.read_presentation(id, context.store_dir, opts)

      assert :ok = Session.set_model(session, "openai:gpt-6.1-sol", Call.timeout())
      assert {:ok, ui} = PromptBuffer.restore_draft(UIState.new(), saved)
      buffer = ui.panel.prompt_buffer
      marker = Minga.Buffer.inspection_marker(buffer)
      save = DraftSave.loading({session, id}, buffer, make_ref(), marker)

      ui =
        ui
        |> UIState.project_connection(Session.editor_snapshot(session).connection)
        |> UIState.project_draft_save(DraftSave.loaded(save, 1, marker, saved))

      opened =
        refused
        |> Conversations.open(Conversation.attach(Conversation.new(id, ui), session))
        |> Conversations.remember(id)
        |> Workflow.install_agent_ui(ui)

      opened =
        opened
        |> DraftWorkflow.remove_attachment(
          id,
          {session, id},
          DraftAttachment.identity(attachment)
        )
        |> first_task_draft_reply(session, id)

      goal = "Revised plain goal"

      opened =
        Workflow.install_agent_ui(
          opened,
          PromptBuffer.set_prompt_text(opened.workspace.agent_ui, goal)
        )

      blocked = opened |> TasksDrawerWorkflow.open() |> TasksDrawerWorkflow.run(:tasks_retry)

      assert [%{work: :first_task, phase: :refused}] =
               Map.values(blocked.agent_connection.session_follow_ups)

      assert blocked.shell_runtime.state.notice.message =~ "unsaved edits"
      refute_received {:transport_request, _, _, _}

      assert {:error, saving} = DraftWorkflow.before_close(blocked, id)
      ready = first_task_draft_reply(saving, session, id)

      assert {:ok, revision, %DraftSnapshot{text: ^goal, attachments: []}} =
               SessionStore.read_presentation(id, context.store_dir, opts)

      settled =
        case send_path do
          :drawer ->
            ready |> TasksDrawerWorkflow.run(:tasks_retry) |> first_task_reply()

          :composer ->
            ui = ready.workspace.agent_ui

            ready = %{
              ready
              | frontend:
                  MingaEditor.State.Frontend.composer_input(ready.frontend, ui.draft_save.offer)
            }

            sending = Agent.submit_prompt(ready)

            assert [%{work: {:send, {:first_task, ^id, ^revision, []}, _, ^goal}}] =
                     Map.values(sending.agent_connection.turn_requests)

            receive do
              {[:alias | _], _} = reply ->
                assert {:handled, next} = TurnRequest.response(sending, reply)
                next
            after
              wait_timeout() -> flunk("expected plain first task admission")
            end
        end

      assert settled.agent_connection.session_follow_ups == %{}
      assert PromptBuffer.input_empty?(settled.workspace.agent_ui)
      assert_receive {:transport_request, 1, sent, _opts}
      assert [%{content: [%{text: ^goal}]}] = Enum.filter(sent, &(&1.role == :user))
      await_idle(session)
      assert {:ok, consumed, nil} = SessionStore.read_presentation(id, context.store_dir, opts)
      assert consumed == revision + 1
      refute_received {:transport_request, _, _, _}
    end
  end

  defp first_task_draft_reply(state, session, id) do
    receive do
      {:composer_draft_result, ^session, ^id, {^id, ref}, result} ->
        MingaEditor.Agent.DraftWorkflow.handle_result(state, session, id, id, ref, result)
    after
      wait_timeout() -> flunk("expected saved composer revision")
    end
  end

  test "New Task crash status omits frozen source and goal", _context do
    message =
      {:start_attached_task, "record", "private goal",
       [{:selection, "file", "file", "private source"}]}

    status =
      Session.format_status(%{state: message, log: [message], message: message, reason: message})

    assert status == %{
             state: :redacted,
             log: :redacted,
             message: :start_attached_task,
             reason: :redacted
           }
  end

  test "remote volatile recall and ack crash status omit driver receipts", _context do
    receipt = "secret-driver-receipt-7744"
    conv = make_ref()
    recall_ref = make_ref()

    for op <- [:recall_volatile_as, :ack_volatile_recall_as],
        raw <- [
          {op, {self(), receipt}, conv, recall_ref},
          {:"$gen_call", {self(), make_ref()}, {op, {self(), receipt}, conv, recall_ref}}
        ] do
      status = Session.format_status(%{state: raw, log: [raw], message: raw, reason: raw})

      assert status == %{
               state: :redacted,
               log: :redacted,
               message: op,
               reason: :redacted
             }

      refute inspect(status) =~ receipt
    end
  end

  test "attach_images composer draft crash status redacts raw image bytes", _context do
    marker = "harmless-image-bytes-marker-9911"

    capture = %{
      object_id: 1,
      number: 1,
      name: "image.png",
      media_type: "image/png",
      bytes: marker
    }

    draft = %MingaAgent.DraftSnapshot{text: "", cursor: {0, 0}, paste_blocks: [], attachments: []}

    cast_msg =
      {:composer_draft, self(), "record", {"conv", make_ref()},
       {:attach_images, 1, draft, [capture]}}

    for raw <- [cast_msg, {:"$gen_cast", cast_msg}] do
      status =
        Session.format_status(%{
          state: raw,
          log: [raw],
          queue: [raw],
          message: raw,
          reason: {:failed, marker}
        })

      assert status == %{
               state: :redacted,
               log: :redacted,
               queue: :redacted,
               message: :attach_images,
               reason: :redacted
             }

      refute inspect(status) =~ marker
    end
  end

  defp first_task_reply(state) do
    receive do
      {[:alias | _], _} = reply ->
        assert {:handled, state} = MingaEditor.Agent.SessionFollowUp.response(state, reply)
        state
    after
      wait_timeout() -> flunk("expected first task reply")
    end
  end

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
