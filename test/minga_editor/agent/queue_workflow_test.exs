defmodule MingaEditor.Agent.QueueWorkflowTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias MingaAgent.Session.{ConnectionSnapshot, ConnectionTarget, QueuedInputSummary}
  alias MingaEditor.Agent.{DraftSave, QueueSurface, QueueWorkflow, UIState}
  alias MingaEditor.Effect.{Outcome, Policy, Request}
  alias MingaEditor.Session.State, as: Workspace
  alias MingaEditor.State
  alias MingaEditor.State.{Conversation, Conversations}

  test "auto-closes focused queue back to composer when last pending item leaves and no removals await undo" do
    session = self()
    id = "conv-auto-close"
    origin = {id, session, id}

    surface =
      %QueueSurface{}
      |> QueueSurface.bind(origin)
      |> QueueSurface.refresh(origin, %{pending: [row(1)], removed: []})
      |> QueueSurface.open(:composer)

    state = editor_state(id, session, surface)
    outcome = read_outcome(origin, %{pending: [], removed: []})

    {next, _outcome} = QueueWorkflow.apply(state, outcome)

    refute QueueSurface.focused?(next.workspace.agent_ui.queue)
    refute QueueSurface.visible?(next.workspace.agent_ui.queue)
    assert next.workspace.agent_ui.panel.input_focused
  end

  test "keeps focused queue open when last pending item leaves with removed items awaiting undo" do
    session = self()
    id = "conv-keep-undo"
    origin = {id, session, id}

    surface =
      %QueueSurface{}
      |> QueueSurface.bind(origin)
      |> QueueSurface.refresh(origin, %{pending: [row(1)], removed: []})
      |> QueueSurface.open(:composer)

    state = editor_state(id, session, surface)
    outcome = read_outcome(origin, %{pending: [], removed: [row(1)]})

    {next, _outcome} = QueueWorkflow.apply(state, outcome)

    assert QueueSurface.focused?(next.workspace.agent_ui.queue)
    assert QueueSurface.visible?(next.workspace.agent_ui.queue)
    refute next.workspace.agent_ui.panel.input_focused
  end

  test "keeps focused queue open when explicitly opened while already empty" do
    session = self()
    id = "conv-open-empty"
    origin = {id, session, id}

    surface =
      %QueueSurface{}
      |> QueueSurface.bind(origin)
      |> QueueSurface.open(:composer)

    state = editor_state(id, session, surface)
    outcome = read_outcome(origin, %{pending: [], removed: []})

    {next, _outcome} = QueueWorkflow.apply(state, outcome)

    assert QueueSurface.focused?(next.workspace.agent_ui.queue)
    assert QueueSurface.visible?(next.workspace.agent_ui.queue)
  end

  test "queue_send_now via s, click, and send_first_now dispatches for both follow-up and steering rows" do
    id = "conv-send-now"

    for kind <- [:follow_up, :steering] do
      session = self()
      origin = {id, session, id}
      target = QueueSurface.control_origin(origin)
      sup = start_supervised!(Task.Supervisor, id: {:task_sup, kind})

      scheduler =
        start_supervised!({MingaEditor.EffectScheduler, [task_supervisor: sup]},
          id: {:sched, kind}
        )

      :ok = MingaEditor.EffectScheduler.attach(scheduler, self())

      item = %{row(1) | kind: kind}

      surface =
        %QueueSurface{}
        |> QueueSurface.bind(origin)
        |> QueueSurface.refresh(origin, %{pending: [item], removed: []})
        |> QueueSurface.open(:composer)

      state = %{editor_state(id, session, surface) | effect_scheduler: scheduler}

      # 1. Keybinding `s` (:queue_send_now)
      after_key = QueueWorkflow.key(state, :queue_send_now)
      assert {:ok, _} = assert_scheduled_send_now(after_key, scheduler, {1, 1}, kind)

      # 2. Row click (:send_now)
      after_click = QueueWorkflow.click(state, target, :send_now, {1, 1}, nil)
      assert {:ok, _} = assert_scheduled_send_now(after_click, scheduler, {1, 1}, kind)

      # 3. Second Enter on empty composer (send_first_now)
      assert {:ok, after_enter} = QueueWorkflow.send_first_now(state)
      assert {:ok, _} = assert_scheduled_send_now(after_enter, scheduler, {1, 1}, kind)
    end
  end

  test "completed send_queued_input_now publishes interrupt-and-send notice" do
    session = self()
    id = "conv-notice"
    origin = {id, session, id}

    surface =
      %QueueSurface{}
      |> QueueSurface.bind(origin)
      |> QueueSurface.refresh(origin, %{pending: [row(1)], removed: []})
      |> QueueSurface.open(:composer)

    state = editor_state(id, session, surface)

    effect = %QueueWorkflow{
      origin: origin,
      authority: :local,
      operation: {:send_queued_input_now, {1, 1}}
    }

    request = Request.new(effect, {:queue_change, origin}, Policy.fifo(0))
    outcome = Outcome.completed(request, :placed)

    {next, _outcome} = QueueWorkflow.apply(state, outcome)

    assert next.shell_runtime.state.notice.message ==
             "Stopped the current turn and sent the queued message."
  end

  test "completed send_queued_input_now while idle publishes non-interrupt notice" do
    session = self()
    id = "conv-idle-notice"
    origin = {id, session, id}

    surface =
      %QueueSurface{}
      |> QueueSurface.bind(origin)
      |> QueueSurface.refresh(origin, %{pending: [row(1)], removed: []})
      |> QueueSurface.open(:composer)

    state = editor_state(id, session, surface)

    effect = %QueueWorkflow{
      origin: origin,
      authority: :local,
      operation: {:send_queued_input_now, {1, 1}},
      interrupt?: false
    }

    request = Request.new(effect, {:queue_change, origin}, Policy.fifo(0))
    outcome = Outcome.completed(request, :placed)

    {next, _outcome} = QueueWorkflow.apply(state, outcome)

    assert next.shell_runtime.state.notice.message == "Sent the queued message."
  end

  test "Send Now presents an unconfirmed dispatch without telling the user to retry" do
    session = self()
    id = "conv-unconfirmed-send"
    origin = {id, session, id}

    surface =
      %QueueSurface{}
      |> QueueSurface.bind(origin)
      |> QueueSurface.refresh(origin, %{pending: [row(1)], removed: []})
      |> QueueSurface.open(:composer)

    state = editor_state(id, session, surface)

    effect = %QueueWorkflow{
      origin: origin,
      authority: :local,
      operation: {:send_queued_input_now, {1, 1}}
    }

    request = Request.new(effect, {:queue_change, origin}, Policy.fifo(0))

    {next, _outcome} =
      QueueWorkflow.apply(state, Outcome.failed(request, :provider_dispatch_unconfirmed))

    assert next.shell_runtime.state.notice.message ==
             "Could not confirm delivery. The message stays in chat and won't be resent automatically."
  end

  test "stale pencil click reports that the message already left the queue in both collapsed and expanded states" do
    session = self()
    id = "conv-stale-edit"
    origin = {id, session, id}
    target = QueueSurface.control_origin(origin)

    collapsed =
      %QueueSurface{}
      |> QueueSurface.bind(origin)
      |> QueueSurface.refresh(origin, %{pending: [row(1)], removed: []})

    expanded = QueueSurface.open(collapsed, :composer)

    for surface <- [collapsed, expanded] do
      state = editor_state(id, session, surface)
      next = QueueWorkflow.click(state, target, :edit, {99, 1}, nil)
      assert next.shell_runtime.state.notice.message == "That message already left the queue."
    end
  end

  defp assert_scheduled_send_now(_state, scheduler, identity, kind) do
    assert_receive {:"$gen_call", from, {:send_queued_input_now, _record, ^identity}}
    GenServer.reply(from, :ok)
    assert_receive {:effect_lifecycle, %Outcome{value: :running}}
    assert_receive {:effect_result, ^scheduler, %Outcome{value: {:completed, :placed}} = outcome}
    :ok = MingaEditor.EffectScheduler.finalize(scheduler, outcome)
    {:ok, kind}
  end

  defp editor_state(id, session, surface) do
    connection = %ConnectionSnapshot{
      target: ConnectionTarget.new(session, id, nil, make_ref()),
      credential_readiness: :configured,
      model_selection: nil,
      provider_phase: :running,
      operation: :idle,
      problem: nil,
      persistent_drafts?: true
    }

    buffer = start_supervised!({Buffer, content: ""}, id: {:draft, id, make_ref()})
    marker = Buffer.inspection_marker(buffer)
    save = DraftSave.loading({session, id}, buffer, make_ref(), marker)
    save = DraftSave.loaded(save, 0, marker, nil)

    ui =
      UIState.new()
      |> UIState.transition_chat({:conversation, session})
      |> UIState.project_connection(connection)
      |> UIState.attach_prompt_buffer(buffer)
      |> UIState.project_draft_save(save)
      |> UIState.install_queue(surface)
      |> UIState.set_input_focused(false)

    state = %State{
      workspace: %Workspace{agent_ui: ui},
      frontend: %State.Frontend{rendering: :disabled},
      last_conversation: id
    }

    Conversations.open(state, Conversation.new(id, ui) |> Conversation.attach(session))
  end

  defp read_outcome(origin, contents) do
    effect = %QueueWorkflow{origin: origin, authority: :local, operation: :read_queue_contents}
    request = Request.new(effect, {:queue_read, origin}, Policy.latest_wins())
    Outcome.completed(request, contents)
  end

  defp row(id) do
    %QueuedInputSummary{
      identity: {id, 1},
      kind: :follow_up,
      preview: "queued #{id}",
      attachment_count: 0
    }
  end
end
