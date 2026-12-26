defmodule MingaEditor.Agent.DraftWorkflowTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias MingaAgent.Session
  alias MingaEditor.Agent.{DraftSave, PromptBuffer}
  alias MingaEditor.Agent.DraftWorkflow
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Session.State, as: Workspace
  alias MingaEditor.EffectScheduler
  alias MingaEditor.State
  alias MingaEditor.State.Interaction
  alias MingaEditor.State.{Conversation, Conversations}

  @tag :tmp_dir
  test "quit flushes distinct unsent drafts from retained closed conversations", %{tmp_dir: dir} do
    entries =
      for {id, text} <- [{"a", "alpha draft"}, {"b", "beta draft"}] do
        session =
          start_supervised!(
            {Session,
             session_id: id,
             session_store_dir: dir,
             provider: Minga.Test.SessionMockProvider,
             hooks_enabled?: false},
            id: {:session, id}
          )

        buffer = start_supervised!({Buffer, content: ""}, id: {:draft, id})
        marker = Buffer.inspection_marker(buffer)
        save = DraftSave.loading({session, id}, buffer, make_ref(), marker)
        save = DraftSave.loaded(save, 0, marker, nil)

        ui =
          UIState.new()
          |> UIState.attach_prompt_buffer(buffer)
          |> UIState.project_draft_save(save)
          |> PromptBuffer.set_prompt_text(text)

        {id, text, session, Conversation.new(id, ui) |> Conversation.attach(session)}
      end

    state =
      Enum.reduce(
        entries,
        %State{workspace: %Workspace{}, frontend: %State.Frontend{rendering: :disabled}},
        fn
          {_, _, _, entry}, acc -> Conversations.open(acc, entry)
        end
      )

    assert {:error, with_pending_saves} = DraftWorkflow.before_close(state, :all)

    confirmed =
      Enum.reduce(entries, with_pending_saves, fn {id, _, session, _}, acc ->
        assert_receive {:composer_draft_result, ^session, ^id, {^id, _}, {:ok, 1}} = ack
        assert {:noreply, confirmed} = MingaEditor.handle_info(ack, acc)
        confirmed
      end)

    assert {:ok, _} = DraftWorkflow.before_close(confirmed, :all)

    for {id, text, session, _} <- entries do
      read = make_ref()
      :ok = Session.request_composer_draft(session, id, read, :read)
      assert_receive {:composer_draft_result, ^session, ^id, ^read, {:ok, 1, %{text: ^text}}}
      refute Enum.any?(Session.messages(session), &match?({:user, _}, &1))
    end
  end

  test "the mention worker replies with an error when its editor's project call exits" do
    project =
      start_supervised!(
        {Task,
         fn ->
           receive do
             {:"$gen_call", _from, :workspace_root} -> exit(:timeout)
           end
         end},
        restart: :temporary
      )

    tasks = start_supervised!(Task.Supervisor)
    scheduler = start_supervised!({EffectScheduler, task_supervisor: tasks})

    state = %State{
      workspace: %Workspace{},
      interaction: Interaction.new(project_server: project),
      effect_scheduler: scheduler
    }

    assert :ok =
             DraftWorkflow.read_mentions_off_editor(
               state,
               "see @lib/a.ex",
               UIState.new(),
               &{:read, &1}
             )

    assert_receive {:read, {:error, "Could not read the files the message names."}}
  end

  @tag :tmp_dir
  test "reconcile_restarted_queue rebinds a ready local draft so queueing works after restart", %{
    tmp_dir: dir
  } do
    id = "restart-ready"
    dead = spawn(fn -> :ok end)

    replacement =
      start_supervised!(
        {Session,
         session_id: id,
         session_store_dir: dir,
         provider: Minga.Test.SessionMockProvider,
         hooks_enabled?: false},
        id: {:session, id}
      )

    buffer = start_supervised!({Buffer, content: "follow up"}, id: {:draft, id})
    marker = Buffer.inspection_marker(buffer)

    save =
      DraftSave.loading({dead, id}, buffer, make_ref(), marker)
      |> DraftSave.loaded(0, marker, nil)

    ui =
      UIState.new()
      |> UIState.attach_prompt_buffer(buffer)
      |> UIState.project_draft_save(save)

    conversation = Conversation.new(id, ui) |> Conversation.attach(replacement)

    state =
      %State{
        workspace: %Workspace{},
        frontend: %State.Frontend{rendering: :disabled},
        last_conversation: id
      }
      |> Conversations.open(conversation)
      |> MingaEditor.Shell.Traditional.Workflow.install_agent_ui(ui)
      |> MingaEditor.Agent.StatusEventWorkflow.queue_target_changed(
        replacement,
        {id, "req-1", 1}
      )

    rebound = DraftWorkflow.reconcile_restarted_queue(state, id, dead, replacement)

    assert %DraftSave{target: {^replacement, ^id}, request: {:ready, 0, ^marker}} =
             rebound.workspace.agent_ui.draft_save

    assert {:saved, queued} = DraftWorkflow.queue(rebound, :follow_up, "follow up")

    assert %DraftSave{request: {:queueing, _ref, 0, _, _, _}} =
             queued.workspace.agent_ui.draft_save
  end

  @tag :tmp_dir
  test "reconcile_restarted_queue rebinds a saving local draft and releases held presses", %{
    tmp_dir: dir
  } do
    id = "restart-saving"
    dead = spawn(fn -> :ok end)

    replacement =
      start_supervised!(
        {Session,
         session_id: id,
         session_store_dir: dir,
         provider: Minga.Test.SessionMockProvider,
         hooks_enabled?: false},
        id: {:session, id}
      )

    buffer = start_supervised!({Buffer, content: "held follow up"}, id: {:draft, id})
    marker = Buffer.inspection_marker(buffer)

    {:ok, 0, saving} =
      DraftSave.loading({dead, id}, buffer, make_ref(), marker)
      |> DraftSave.loaded(0, nil, nil)
      |> DraftSave.begin_save(make_ref(), marker)

    {:ok, with_held} =
      DraftSave.hold_press(
        saving,
        {:queue, {id, "req-2", 1}, :follow_up, "held follow up",
         {"held follow up", "held follow up", marker}}
      )

    ui =
      UIState.new()
      |> UIState.attach_prompt_buffer(buffer)
      |> UIState.project_draft_save(with_held)

    conversation = Conversation.new(id, ui) |> Conversation.attach(replacement)

    state =
      %State{
        workspace: %Workspace{},
        frontend: %State.Frontend{rendering: :disabled},
        last_conversation: id
      }
      |> Conversations.open(conversation)
      |> MingaEditor.Shell.Traditional.Workflow.install_agent_ui(ui)
      |> MingaEditor.Agent.StatusEventWorkflow.queue_target_changed(
        replacement,
        {id, "req-2", 1}
      )

    rebound = DraftWorkflow.reconcile_restarted_queue(state, id, dead, replacement)

    assert %DraftSave{
             target: {^replacement, ^id},
             request: {:queueing, _ref, 0, _, _, _},
             held_presses: []
           } = rebound.workspace.agent_ui.draft_save
  end

  @tag :tmp_dir
  test "reconcile_restarted_queue reloads a loading local draft against the replacement session",
       %{tmp_dir: dir} do
    id = "restart-loading"
    dead = spawn(fn -> :ok end)

    replacement =
      start_supervised!(
        {Session,
         session_id: id,
         session_store_dir: dir,
         provider: Minga.Test.SessionMockProvider,
         hooks_enabled?: false},
        id: {:session, id}
      )

    buffer = start_supervised!({Buffer, content: ""}, id: {:draft, id})
    marker = Buffer.inspection_marker(buffer)
    loading = DraftSave.loading({dead, id}, buffer, make_ref(), marker)

    ui =
      UIState.new()
      |> UIState.attach_prompt_buffer(buffer)
      |> UIState.project_draft_save(loading)

    conversation = Conversation.new(id, ui) |> Conversation.attach(replacement)

    state =
      %State{
        workspace: %Workspace{},
        frontend: %State.Frontend{rendering: :disabled},
        last_conversation: id
      }
      |> Conversations.open(conversation)
      |> MingaEditor.Shell.Traditional.Workflow.install_agent_ui(ui)

    rebound = DraftWorkflow.reconcile_restarted_queue(state, id, dead, replacement)

    assert %DraftSave{target: {^replacement, ^id}, request: {:loading, ref, ^marker}} =
             rebound.workspace.agent_ui.draft_save

    assert_receive {:composer_draft_result, ^replacement, ^id, {^id, ^ref}, {:ok, 0, nil}}
  end

  @tag :tmp_dir
  test "reconcile_restarted_queue settles in-flight recall and rebinds resting states onto replacement",
       %{tmp_dir: dir} do
    id = "restart-in-flight"
    dead = spawn(fn -> :ok end)

    replacement =
      start_supervised!(
        {Session,
         session_id: id,
         session_store_dir: dir,
         provider: Minga.Test.SessionMockProvider,
         hooks_enabled?: false},
        id: {:session, id}
      )

    buffer = start_supervised!({Buffer, content: "draft"}, id: {:draft, id})
    marker = Buffer.inspection_marker(buffer)

    {:ok, 0, recalling} =
      DraftSave.loading({dead, id}, buffer, make_ref(), marker)
      |> DraftSave.loaded(0, marker, nil)
      |> DraftSave.begin_recall(make_ref(), marker)

    ui =
      UIState.new()
      |> UIState.attach_prompt_buffer(buffer)
      |> UIState.project_draft_save(recalling)

    conversation = Conversation.new(id, ui) |> Conversation.attach(replacement)

    state =
      %State{
        workspace: %Workspace{},
        frontend: %State.Frontend{rendering: :disabled},
        last_conversation: id
      }
      |> Conversations.open(conversation)
      |> MingaEditor.Shell.Traditional.Workflow.install_agent_ui(ui)

    rebound = DraftWorkflow.reconcile_restarted_queue(state, id, dead, replacement)

    assert %DraftSave{target: {^replacement, ^id}, request: {:ready, 0, ^marker}} =
             rebound.workspace.agent_ui.draft_save

    # Resting blocked state also rebinds target onto the replacement session.
    blocked_ref = make_ref()

    {:ok, blocked} =
      DraftSave.loading({dead, id}, buffer, blocked_ref, marker)
      |> DraftSave.failed(blocked_ref, :blocked)

    blocked_ui = UIState.project_draft_save(ui, blocked)
    blocked_conv = Conversation.new(id, blocked_ui) |> Conversation.attach(replacement)

    blocked_state =
      %State{
        workspace: %Workspace{},
        frontend: %State.Frontend{rendering: :disabled},
        last_conversation: id
      }
      |> Conversations.open(blocked_conv)
      |> MingaEditor.Shell.Traditional.Workflow.install_agent_ui(blocked_ui)

    rebound_blocked =
      DraftWorkflow.reconcile_restarted_queue(blocked_state, id, dead, replacement)

    assert %DraftSave{target: {^replacement, ^id}, request: :blocked} =
             rebound_blocked.workspace.agent_ui.draft_save
  end
end
