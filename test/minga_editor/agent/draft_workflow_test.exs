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
  test "reconcile_restarted_queue reconciles an uncommitted saving draft and releases held presses",
       %{tmp_dir: dir} do
    id = "restart-saving-uncommitted"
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

    reconciling = DraftWorkflow.reconcile_restarted_queue(state, id, dead, replacement)

    assert %DraftSave{
             target: {^replacement, ^id},
             request: {:reconciling_save, ref, 0, nil, ^marker},
             held_presses: [_]
           } = reconciling.workspace.agent_ui.draft_save

    assert_receive {:composer_draft_result, ^replacement, ^id, {^id, ^ref}, {:ok, 0, nil}} = reply
    assert {:noreply, released} = MingaEditor.handle_info(reply, reconciling)

    assert %DraftSave{
             target: {^replacement, ^id},
             request: {:queueing, _queue_ref, 0, _, _, _},
             held_presses: []
           } = released.workspace.agent_ui.draft_save
  end

  @tag :tmp_dir
  test "reconcile_restarted_queue reconciles a committed saving draft with newer live text without blocking",
       %{tmp_dir: dir} do
    id = "restart-saving-committed"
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

    # Simulate the old session having written revision 1 to disk before crashing unacknowledged.
    seed_ref = make_ref()

    seed_snapshot = %MingaAgent.DraftSnapshot{
      text: "earlier draft",
      cursor: {0, 13},
      paste_blocks: [],
      attachments: []
    }

    :ok = Session.request_composer_draft(replacement, id, seed_ref, {:save, 0, seed_snapshot})
    assert_receive {:composer_draft_result, ^replacement, ^id, ^seed_ref, {:ok, 1}}

    buffer = start_supervised!({Buffer, content: "earlier draft"}, id: {:draft, id})
    saving_marker = Buffer.inspection_marker(buffer)

    {:ok, 0, saving} =
      DraftSave.loading({dead, id}, buffer, make_ref(), saving_marker)
      |> DraftSave.loaded(0, nil, nil)
      |> DraftSave.begin_save(make_ref(), saving_marker)

    # User kept typing newer text in the live composer before the restart finished.
    ui =
      UIState.new()
      |> UIState.attach_prompt_buffer(buffer)
      |> UIState.project_draft_save(saving)
      |> PromptBuffer.set_prompt_text("newer unsaved text")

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
        {id, "req-3", 1}
      )

    reconciling = DraftWorkflow.reconcile_restarted_queue(state, id, dead, replacement)

    assert %DraftSave{
             target: {^replacement, ^id},
             request: {:reconciling_save, ref, 0, nil, ^saving_marker}
           } = reconciling.workspace.agent_ui.draft_save

    assert_receive {:composer_draft_result, ^replacement, ^id, {^id, ^ref},
                    {:ok, 1, %MingaAgent.DraftSnapshot{text: "earlier draft"}}} = reply

    assert {:noreply, reconciled} = MingaEditor.handle_info(reply, reconciling)

    # Live edit buffer is preserved and draft_save adopts revision 1 with an armed autosave timer.
    assert PromptBuffer.input_text(reconciled.workspace.agent_ui) == "newer unsaved text"

    assert %DraftSave{
             target: {^replacement, ^id},
             request: {:ready, 1, ^saving_marker},
             timer: token
           } = reconciled.workspace.agent_ui.draft_save

    assert is_reference(token)

    # Firing the armed autosave saves the newer live text cleanly at revision 1 -> 2.
    saved_state = DraftWorkflow.due(reconciled, id, token)
    assert_receive {:composer_draft_result, ^replacement, ^id, {^id, _}, {:ok, 2}} = save_ack
    assert {:noreply, confirmed} = MingaEditor.handle_info(save_ack, saved_state)
    assert %DraftSave{request: {:ready, 2, _}} = confirmed.workspace.agent_ui.draft_save

    # Queueing immediately after reconciliation also succeeds against the live revision.
    assert {:saved, queued} = DraftWorkflow.queue(confirmed, :follow_up, "newer unsaved text")

    assert %DraftSave{request: {:queueing, _qref, 2, _, _, _}} =
             queued.workspace.agent_ui.draft_save

    # A diverged revision (> revision + 1) blocks instead of overwriting, while keeping live text.
    div_ref = make_ref()

    {:ok, 0, div_saving} =
      DraftSave.loading({dead, id}, buffer, make_ref(), saving_marker)
      |> DraftSave.loaded(0, nil, nil)
      |> DraftSave.begin_save(make_ref(), saving_marker)

    reconciling_div = DraftSave.reconcile_save(div_saving, replacement, div_ref)
    assert :conflict == DraftSave.save_reconciled(reconciling_div, div_ref, 2, nil)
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
  test "reconcile_restarted_queue reconciles uncommitted and committed recalls and rebinds resting states",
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
      |> MingaEditor.Agent.StatusEventWorkflow.queue_target_changed(
        replacement,
        {id, "req-recall", 1}
      )

    # 1. Uncommitted recall (disk still at rev 0) resumes cleanly at rev 0.
    reconciling = DraftWorkflow.reconcile_restarted_queue(state, id, dead, replacement)

    assert %DraftSave{
             target: {^replacement, ^id},
             request: {:reconciling_recall, ref, 0, ^marker, ^marker}
           } = reconciling.workspace.agent_ui.draft_save

    assert_receive {:composer_draft_result, ^replacement, ^id, {^id, ^ref}, {:ok, 0, nil}} = reply
    assert {:noreply, resumed} = MingaEditor.handle_info(reply, reconciling)

    assert %DraftSave{target: {^replacement, ^id}, request: {:ready, 0, ^marker}} =
             resumed.workspace.agent_ui.draft_save

    # 2. Committed recall (disk at rev 1) restores the recalled draft and allows queueing at rev 1.
    seed_ref = make_ref()

    recalled_snapshot = %MingaAgent.DraftSnapshot{
      text: "recalled queued text",
      cursor: {0, 20},
      paste_blocks: [],
      attachments: []
    }

    :ok = Session.request_composer_draft(replacement, id, seed_ref, {:save, 0, recalled_snapshot})
    assert_receive {:composer_draft_result, ^replacement, ^id, ^seed_ref, {:ok, 1}}

    reconciling_committed = DraftWorkflow.reconcile_restarted_queue(state, id, dead, replacement)

    assert %DraftSave{
             target: {^replacement, ^id},
             request: {:reconciling_recall, committed_ref, 0, ^marker, ^marker}
           } = reconciling_committed.workspace.agent_ui.draft_save

    assert_receive {:composer_draft_result, ^replacement, ^id, {^id, ^committed_ref},
                    {:ok, 1, %MingaAgent.DraftSnapshot{text: "recalled queued text"}}} =
                     committed_reply

    assert {:noreply, restored} = MingaEditor.handle_info(committed_reply, reconciling_committed)
    assert PromptBuffer.input_text(restored.workspace.agent_ui) == "recalled queued text"

    assert %DraftSave{target: {^replacement, ^id}, request: {:ready, 1, _}} =
             restored.workspace.agent_ui.draft_save

    assert {:saved, queued} = DraftWorkflow.queue(restored, :follow_up, "recalled queued text")
    assert %DraftSave{request: {:queueing, _, 1, _, _, _}} = queued.workspace.agent_ui.draft_save

    # 3. Committed recall with newer live edits preserves live edits and marks :recall_conflicted on replacement.
    edited_buffer = start_supervised!({Buffer, content: "original"}, id: {:draft, :edited})
    initial_marker = Buffer.inspection_marker(edited_buffer)

    {:ok, 0, edited_recalling} =
      DraftSave.loading({dead, id}, edited_buffer, make_ref(), initial_marker)
      |> DraftSave.loaded(0, initial_marker, nil)
      |> DraftSave.begin_recall(make_ref(), initial_marker)

    edited_ui =
      UIState.new()
      |> UIState.attach_prompt_buffer(edited_buffer)
      |> UIState.project_draft_save(edited_recalling)
      |> PromptBuffer.set_prompt_text("live user typing")

    edited_state =
      %State{
        workspace: %Workspace{},
        frontend: %State.Frontend{rendering: :disabled},
        last_conversation: id
      }
      |> Conversations.open(Conversation.new(id, edited_ui) |> Conversation.attach(replacement))
      |> MingaEditor.Shell.Traditional.Workflow.install_agent_ui(edited_ui)

    reconciling_edited =
      DraftWorkflow.reconcile_restarted_queue(edited_state, id, dead, replacement)

    assert %DraftSave{request: {:reconciling_recall, edited_ref, 0, _, ^initial_marker}} =
             reconciling_edited.workspace.agent_ui.draft_save

    assert_receive {:composer_draft_result, ^replacement, ^id, {^id, ^edited_ref},
                    {:ok, 1, %MingaAgent.DraftSnapshot{text: "recalled queued text"}}} =
                     edited_reply

    assert {:noreply, conflicted} = MingaEditor.handle_info(edited_reply, reconciling_edited)
    assert PromptBuffer.input_text(conflicted.workspace.agent_ui) == "live user typing"

    assert %DraftSave{target: {^replacement, ^id}, request: :recall_conflicted} =
             conflicted.workspace.agent_ui.draft_save

    # 4. Resting blocked state also rebinds target onto the replacement session.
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
