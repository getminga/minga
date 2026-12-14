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

    buffer = start_supervised!({Buffer, content: ""}, id: {:draft, id})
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
