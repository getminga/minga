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

  @tag :tmp_dir
  test "autosave writes a dirty underlying draft while the composer shows recalled text", %{
    tmp_dir: dir
  } do
    {id, state} = start_draft_conversation(dir, "history-autosave", "still typing", :ready_dirty)
    {:ok, %{session: session, ui: ui}} = Conversations.fetch(state, id)

    state =
      state
      |> Conversations.remember(id)
      |> MingaEditor.Shell.Traditional.Workflow.install_agent_ui(
        ui
        |> UIState.remember_prompt("sent earlier")
        |> PromptBuffer.history_prev()
      )
      |> DraftWorkflow.edited(ui.panel.prompt_buffer)

    browsing = state.workspace.agent_ui
    assert PromptBuffer.input_text(browsing) == "sent earlier"
    timer = browsing.draft_save.timer
    assert is_reference(timer)
    assert {:noreply, saving} = MingaEditor.handle_info({:composer_draft_due, id, timer}, state)
    assert_receive {:composer_draft_result, ^session, ^id, {^id, _}, {:ok, 1}} = ack
    assert {:noreply, confirmed} = MingaEditor.handle_info(ack, saving)
    assert DraftWorkflow.unconfirmed_owners(confirmed, :all) == []

    assert PromptBuffer.input_text(confirmed.workspace.agent_ui) == "sent earlier"

    restored =
      MingaEditor.Shell.Traditional.Workflow.install_agent_ui(
        confirmed,
        PromptBuffer.history_next(confirmed.workspace.agent_ui)
      )

    assert PromptBuffer.input_text(restored.workspace.agent_ui) == "still typing"
    assert DraftWorkflow.unconfirmed_owners(restored, :all) == []

    ref = make_ref()
    assert :ok = Session.request_composer_draft(session, id, ref, :read)

    assert_receive {:composer_draft_result, ^session, ^id, ^ref,
                    {:ok, 1, %{text: "still typing"}}}
  end

  @tag :tmp_dir
  test "an image drop still lands at its draft position after history recall", %{tmp_dir: dir} do
    alias MingaAgent.DraftImages
    alias MingaEditor.Agent.ImageAttach
    alias MingaEditor.Commands.Agent
    alias MingaEditor.Shell.Traditional.Workflow

    {id, state} = start_draft_conversation(dir, "history-image-drop", "ab cd", :ready_dirty)
    assert {:ok, %{session: session, ui: ui}} = Conversations.fetch(state, id)

    state =
      state
      |> Conversations.remember(id)
      |> Workflow.install_agent_ui(UIState.remember_prompt(ui, "Earlier prompt"))

    image = Path.join(dir, "pending.png")
    File.write!(image, <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, "pending image">>)
    state = ImageAttach.drop(state, 77, [image], {0, 2})
    assert_receive {:composer_images_read, attempt, image_results}

    browsing = Agent.scope_input_up(state)
    assert PromptBuffer.input_text(browsing.workspace.agent_ui) == "Earlier prompt"
    attaching = ImageAttach.read(browsing, attempt, image_results)

    assert_receive {:composer_draft_result, ^session, ^id, {^id, _},
                    {:ok, 1, {:images, [{object_id, _}]}}} = ack

    assert {:noreply, attached} = MingaEditor.handle_info(ack, attaching)
    restored = Agent.scope_input_down(attached)

    assert PromptBuffer.input_text(restored.workspace.agent_ui) ==
             "ab" <> DraftImages.marker(object_id) <> " cd"
  end

  @tag :tmp_dir
  test "a text fallback from a paste in history is discarded after the selection changes",
       %{tmp_dir: dir} do
    alias MingaEditor.Agent.ImageAttach
    alias MingaEditor.Commands.Agent
    alias MingaEditor.Shell.Traditional.Workflow

    {id, state} =
      start_draft_conversation(dir, "history-image-paste", "Unsent draft", :ready_dirty)

    assert {:ok, %{ui: ui}} = Conversations.fetch(state, id)

    ui =
      ui |> UIState.remember_prompt("Older prompt") |> UIState.remember_prompt("Earlier prompt")

    state = state |> Conversations.remember(id) |> Workflow.install_agent_ui(ui)
    browsing = Agent.scope_input_up(state)

    assert {:ok, pasting} = ImageAttach.paste(browsing, Path.join(dir, "missing.png"))
    assert_receive {:composer_images_read, attempt, results}

    returned = pasting |> Agent.scope_input_up() |> Agent.scope_input_down()
    assert PromptBuffer.input_text(returned.workspace.agent_ui) == "Earlier prompt"
    settled = ImageAttach.read(returned, attempt, results)

    assert PromptBuffer.input_text(settled.workspace.agent_ui) == "Earlier prompt"
    restored = Agent.scope_input_down(settled)
    assert PromptBuffer.input_text(restored.workspace.agent_ui) == "Unsent draft"
  end

  @tag :tmp_dir
  test "a remote submission acknowledged during preview cannot resurrect the submitted draft", %{
    tmp_dir: dir
  } do
    alias MingaEditor.Commands.Agent
    alias MingaEditor.Shell.Traditional.Workflow

    {id, state} =
      start_draft_conversation(dir, "history-submit", "Submit this draft", :ready_dirty)

    assert {:ok, %{session: session, ui: ui}} = Conversations.fetch(state, id)

    buffer = ui.panel.prompt_buffer
    ref = make_ref()

    assert {:ok, pending} =
             DraftSave.begin_submission(
               ui.draft_save,
               ref,
               Buffer.inspection_marker(buffer),
               "fixture-submission",
               Buffer.sync_revision(buffer)
             )

    browsing =
      state
      |> Conversations.remember(id)
      |> Workflow.install_agent_ui(
        ui
        |> UIState.project_draft_save(pending)
        |> UIState.remember_prompt("Earlier prompt")
      )
      |> Agent.scope_input_up()

    assert PromptBuffer.input_text(browsing.workspace.agent_ui) == "Earlier prompt"

    submitted = DraftWorkflow.handle_result(browsing, session, id, id, ref, {:ok, 1})
    refute Buffer.content(buffer) == "Submit this draft"
    assert PromptBuffer.input_text(Agent.scope_input_down(submitted).workspace.agent_ui) == ""
  end

  test "history browsing keeps credential drafts out of active and retained editor diagnostics" do
    callback = "fixture-private-oauth-callback"
    credential = "/login --complete fixture-ref " <> callback

    for input <- [credential, credential <> "\none\ntwo"] do
      ui =
        UIState.new()
        |> PromptBuffer.ensure()
        |> PromptBuffer.insert_paste(input)
        |> UIState.remember_prompt("Earlier ordinary prompt")

      original = Buffer.content_and_cursor(ui.panel.prompt_buffer)
      browsing = PromptBuffer.history_prev(ui)

      assert PromptBuffer.input_text(browsing) == "Earlier ordinary prompt"
      preview = browsing.panel.history_preview

      assert %{prompt_buffer: ^preview, history_preview: nil, pasted_blocks: []} =
               UIState.render_snapshot(browsing).panel

      refute inspect(browsing.panel, limit: :infinity, printable_limit: :infinity) =~ callback

      active = %State{workspace: %Workspace{agent_ui: browsing}}

      retained =
        %State{workspace: %Workspace{}}
        |> Conversations.open(Conversation.new("retained-history", browsing))

      for state <- [active, retained] do
        status = MingaEditor.format_status(%{state: state, message: :tick, reason: :boom})
        assert status.state == :redacted
        refute inspect(status, limit: :infinity, printable_limit: :infinity) =~ callback
      end

      assert {:error, :private_input} = PromptBuffer.draft_snapshot(browsing, [])
      restored = PromptBuffer.history_next(browsing)
      assert Buffer.content_and_cursor(restored.panel.prompt_buffer) == original
      assert PromptBuffer.prompt_text(restored) == input
      assert UIState.render_snapshot(restored).panel.pasted_blocks == ui.panel.pasted_blocks
    end
  end

  test "a recalled file read remains private in editor diagnostics after leaving the preview" do
    text = "fixture-private-recalled-file-contents"
    selection = make_ref()

    pending = %MingaEditor.Agent.TurnRequest{
      token: make_ref(),
      transport: :unsent,
      conversation: "fixture",
      session: self(),
      work: {:recall, {:send, "fixture"}, text, "Earlier prompt", selection}
    }

    idle = %State{workspace: %Workspace{}}
    active = State.track_agent_turn_request(idle, pending)
    message = {:composer_mentions_read, %{selection: selection}, {:ok, text}}

    assert %{state: :redacted} = MingaEditor.format_status(%{state: active, reason: :boom})
    assert %{state: :redacted} = MingaEditor.format_status(%{state: idle, message: message})
    assert %{queue: [:redacted]} = MingaEditor.format_status(%{state: idle, queue: [message]})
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

  describe "quit draft helpers" do
    @tag :tmp_dir
    test "unconfirmed_owners orders by opened_order, supports {:except, id}, and skips confirmed drafts",
         %{tmp_dir: dir} do
      {id_a, state_a} = start_draft_conversation(dir, "a", "alpha draft", :ready_dirty)
      id_b = "b"
      id_c = "c"

      state =
        state_a
        |> merge_conversation_from(dir, id_b, "", :ready_clean)
        |> merge_conversation_from(dir, id_c, "gamma draft", :blocked)

      assert DraftWorkflow.unconfirmed_owners(state, :all) == [id_a, id_c]
      assert DraftWorkflow.unconfirmed_owners(state, {:except, id_a}) == [id_c]
      assert DraftWorkflow.unconfirmed_owners(state, :active) == []

      active_state =
        state
        |> Conversations.remember(id_c)
        |> MingaEditor.Shell.Traditional.Workflow.install_agent_ui(
          elem(Conversations.fetch(state, id_c), 1).ui
        )

      assert DraftWorkflow.unconfirmed_owners(active_state, :active) == [id_c]
    end

    @tag :tmp_dir
    test "flush_background starts saves without returning an error or close-cancelled notice", %{
      tmp_dir: dir
    } do
      {id, state} = start_draft_conversation(dir, "bg", "background draft", :ready_dirty)
      {:ok, %{session: session}} = Conversations.fetch(state, id)

      flushed = DraftWorkflow.flush_background(state, :all)
      assert flushed.shell_runtime.state.notice.message == nil
      assert_receive {:composer_draft_result, ^session, ^id, {^id, _}, {:ok, 1}} = ack
      assert {:noreply, confirmed} = MingaEditor.handle_info(ack, flushed)
      assert DraftWorkflow.unconfirmed_owners(confirmed, :all) == []
    end

    @tag :tmp_dir
    test "flush_for_quit handles ready save, in-flight save, dead session, blocked, load_failed, and private input",
         %{tmp_dir: dir} do
      # Ready dirty -> pending -> saved after reply
      {id, state} = start_draft_conversation(dir, "ready-quit", "save me", :ready_dirty)
      {:ok, %{session: session}} = Conversations.fetch(state, id)
      assert {:pending, pending_state, [^id]} = DraftWorkflow.flush_for_quit(state, :all)
      assert_receive {:composer_draft_result, ^session, ^id, {^id, _}, {:ok, 1}} = ack
      assert {:noreply, confirmed} = MingaEditor.handle_info(ack, pending_state)
      assert {:saved, ^confirmed} = DraftWorkflow.flush_for_quit(confirmed, :all)

      # Already in-flight save on live session -> pending
      {inflight_id, inflight_state} =
        start_draft_conversation(dir, "inflight-quit", "saving", :saving_live)

      assert {:pending, ^inflight_state, [^inflight_id]} =
               DraftWorkflow.flush_for_quit(inflight_state, :all)

      # In-flight save on dead local session -> failed
      {dead_id, dead_state} =
        start_draft_conversation(dir, "dead-quit", "stuck", :saving_dead)

      assert {:failed, ^dead_state, ^dead_id, "agent session is unavailable"} =
               DraftWorkflow.flush_for_quit(dead_state, :all)

      # Ready dirty draft on dead local session -> failed
      {ready_dead_id, ready_dead_state} =
        start_draft_conversation(dir, "ready-dead-quit", "stuck ready", :ready_dead)

      assert {:failed, ^ready_dead_state, ^ready_dead_id, "agent session is unavailable"} =
               DraftWorkflow.flush_for_quit(ready_dead_state, :all)

      # Blocked -> failed
      {blocked_id, blocked_state} =
        start_draft_conversation(dir, "blocked-quit", "conflicted", :blocked)

      assert {:failed, ^blocked_state, ^blocked_id, "draft conflicts with a newer saved revision"} =
               DraftWorkflow.flush_for_quit(blocked_state, :all)

      # Load failed -> failed
      {load_id, load_state} =
        start_draft_conversation(dir, "load-failed-quit", "typed before load", :load_failed)

      assert {:failed, ^load_state, ^load_id, "saved draft could not be loaded"} =
               DraftWorkflow.flush_for_quit(load_state, :all)

      # Private input -> failed
      {priv_id, priv_state} =
        start_draft_conversation(dir, "priv-quit", "/login sk-secret", :ready_dirty)

      assert {:failed, ^priv_state, ^priv_id, "credential input is not saved to disk"} =
               DraftWorkflow.flush_for_quit(priv_state, :all)
    end
  end

  defp start_draft_conversation(dir, id, text, mode) do
    base = %State{workspace: %Workspace{}, frontend: %State.Frontend{rendering: :disabled}}
    {id, merge_conversation_from(base, dir, id, text, mode)}
  end

  defp merge_conversation_from(state, dir, id, text, mode) do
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

    save =
      case mode do
        :ready_dirty ->
          DraftSave.loading({session, id}, buffer, make_ref(), marker)
          |> DraftSave.loaded(0, marker, nil)

        :ready_clean ->
          DraftSave.loading({session, id}, buffer, make_ref(), marker)
          |> DraftSave.loaded(0, marker, nil)

        :blocked ->
          ref = make_ref()

          DraftSave.loading({session, id}, buffer, ref, marker)
          |> DraftSave.failed(ref, :blocked)
          |> elem(1)

        :load_failed ->
          %DraftSave{target: {session, id}, buffer: buffer, request: {:load_failed, marker}}

        :saving_live ->
          {:ok, 0, saving} =
            DraftSave.loading({session, id}, buffer, make_ref(), marker)
            |> DraftSave.loaded(0, nil, nil)
            |> DraftSave.begin_save(make_ref(), marker)

          saving

        :saving_dead ->
          dead = spawn(fn -> :ok end)
          ref = Process.monitor(dead)
          assert_receive {:DOWN, ^ref, :process, ^dead, _}

          {:ok, 0, saving} =
            DraftSave.loading({dead, id}, buffer, make_ref(), marker)
            |> DraftSave.loaded(0, nil, nil)
            |> DraftSave.begin_save(make_ref(), marker)

          saving

        :ready_dead ->
          dead = spawn(fn -> :ok end)
          ref = Process.monitor(dead)
          assert_receive {:DOWN, ^ref, :process, ^dead, _}

          DraftSave.loading({dead, id}, buffer, make_ref(), marker)
          |> DraftSave.loaded(0, marker, nil)
      end

    ui =
      UIState.new()
      |> UIState.attach_prompt_buffer(buffer)
      |> UIState.project_draft_save(save)

    ui = if text == "", do: ui, else: PromptBuffer.set_prompt_text(ui, text)
    Conversations.open(state, Conversation.new(id, ui) |> Conversation.attach(session))
  end

  test "remote submit and queue report specific image-unsupported refusal while keeping the draft" do
    id = "remote-images-unsupported"
    session = self()
    buffer = start_supervised!({Buffer, content: "check image"}, id: {:draft, id})
    marker = Buffer.inspection_marker(buffer)
    submit_ref = make_ref()

    submitting = %DraftSave{
      target: {session, id},
      buffer: buffer,
      request: {:submitting, submit_ref, 1, marker, marker, String.duplicate("s", 24)}
    }

    ui =
      UIState.new()
      |> UIState.attach_prompt_buffer(buffer)
      |> UIState.project_draft_save(submitting)

    state =
      %State{workspace: %Workspace{agent_ui: ui}, frontend: %State.Frontend{rendering: :disabled}}
      |> Conversations.open(Conversation.new(id, ui) |> Conversation.attach(session))
      |> Conversations.remember(id)

    after_submit =
      DraftWorkflow.handle_result(
        state,
        session,
        id,
        id,
        submit_ref,
        {:error, {:images_unsupported, 2}}
      )

    assert after_submit.shell_runtime.state.notice.message ==
             "Not sent: this model doesn't accept images (2 attached) · SPC a m to change model"

    assert %DraftSave{request: {:ready, 1, ^marker}} = after_submit.workspace.agent_ui.draft_save
    assert Buffer.content(buffer) == "check image"

    queue_ref = make_ref()

    queueing = %DraftSave{
      target: {session, id},
      buffer: buffer,
      request:
        {:queueing, queue_ref, 1, marker, marker,
         {1, String.duplicate("q", 24), :follow_up, "req-1"}},
      queued_raw: "check image"
    }

    ui_queue = UIState.project_draft_save(after_submit.workspace.agent_ui, queueing)

    state_queue =
      after_submit
      |> MingaEditor.Shell.Traditional.Workflow.install_agent_ui(ui_queue)

    after_queue =
      DraftWorkflow.handle_result(
        state_queue,
        session,
        id,
        id,
        queue_ref,
        {:error, {:images_unsupported, 1}}
      )

    assert after_queue.shell_runtime.state.notice.message ==
             "Not sent: this model doesn't accept images (1 attached) · SPC a m to change model"

    assert %DraftSave{request: {:ready, 1, ^marker}} = after_queue.workspace.agent_ui.draft_save
    assert Buffer.content(buffer) == "check image"
  end

  test "disconnected remote conversation refuses drops with disconnected notice and flushes held attaches once" do
    alias Minga.Protocol.Opcodes
    alias MingaEditor.Agent.ImageAttach
    alias MingaEditor.Frontend.Capabilities
    alias MingaEditor.State.Conversation.RemoteSession

    id = "remote-disconnected-drop"
    buffer = start_supervised!({Buffer, content: ""}, id: {:draft, id})
    :ok = Buffer.set_local_mark_at(buffer, "drop-1", {0, 0})
    :ok = Buffer.set_local_mark_at(buffer, "drop-2", {0, 0})

    frontend_port =
      start_supervised!(
        {Minga.Test.RecordingFrontend, owner: self()},
        id: {:recording_frontend, id}
      )

    png = <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, "bytes">>

    image = %{
      path: "/local/shot.png",
      bytes: png,
      media_type: "image/png",
      byte_size: byte_size(png),
      sha256: :crypto.hash(:sha256, png) |> Base.encode16(case: :lower)
    }

    disconnected_attempt = %{
      owner: id,
      buffer: buffer,
      mark: "drop-1",
      text: "",
      paths: [image.path],
      mode: :insert,
      drop: %{id: 77, skipped: [], source: :files}
    }

    ui = UIState.new() |> UIState.attach_prompt_buffer(buffer)
    disconnected_remote = RemoteSession.new("devbox", id, :disconnected, 0)

    state =
      %State{
        workspace: %Workspace{agent_ui: ui},
        frontend: %State.Frontend{
          port_manager: frontend_port,
          capabilities: %Capabilities{frontend_type: :native_gui, semantic_ui: true},
          rendering: :disabled
        }
      }
      |> Conversations.open(
        Conversation.new(id, ui)
        |> Conversation.set_remote_session(disconnected_remote)
      )
      |> Conversations.remember(id)

    refused = DraftWorkflow.attach_images(state, id, [image], disconnected_attempt)

    expected_notice =
      "Not attached: shot.png, because the remote conversation is disconnected. Reconnect and try again"

    assert refused.shell_runtime.state.notice.message == expected_notice
    assert Buffer.local_mark(buffer, "drop-1") == :unset

    op_drop_result = Opcodes.gui_drop_result()
    assert_receive {:frontend_commands, ^frontend_port, [<<^op_drop_result, _::binary>> = cmd]}
    assert cmd =~ expected_notice

    # Flushing a held image attach on disconnect clears held_image_attaches and answers its drop once.
    held_attempt = %{
      disconnected_attempt
      | mark: "drop-2",
        drop: %{id: 88, skipped: [], source: :files}
    }

    ui_with_held = UIState.hold_image_attach(ui, ImageAttach.held(held_attempt, [image]))

    held_state =
      refused
      |> MingaEditor.Shell.Traditional.Workflow.install_agent_ui(ui_with_held)

    # Confirm Editor crash status redaction strips raw image bytes held on remote conversations.
    redacted_status =
      MingaEditor.format_status(%{state: held_state, message: :tick, reason: :boom})

    assert redacted_status.state == :redacted
    refute inspect(redacted_status) =~ "bytes"

    flushed = DraftWorkflow.flush_held_image_attaches(held_state, id, :disconnected)
    assert flushed.workspace.agent_ui.panel.held_image_attaches == []
    assert {:ok, conv} = Conversations.fetch(flushed, id)
    assert conv.ui.panel.held_image_attaches == []
    assert Buffer.local_mark(buffer, "drop-2") == :unset
    assert flushed.shell_runtime.state.notice.message == expected_notice

    assert_receive {:frontend_commands, ^frontend_port, [<<^op_drop_result, _::binary>> = cmd2]}
    assert cmd2 =~ expected_notice

    # Flushing a second time is a no-op so no drop is ever answered twice.
    _again = DraftWorkflow.flush_held_image_attaches(flushed, id, :disconnected)
    refute_receive {:frontend_commands, ^frontend_port, _}, 50
  end

  test "manual remote detach, sidebar delete, and control close flush held drops and clear buffer marks" do
    alias Minga.Protocol.Opcodes
    alias MingaEditor.Agent.ImageAttach
    alias MingaEditor.Agent.MCPSessions
    alias MingaEditor.Commands.AgentSession
    alias MingaEditor.Control.Sessions, as: ControlSessions
    alias MingaEditor.Frontend.Capabilities
    alias MingaEditor.Remote.SessionClient.Attachment
    alias MingaEditor.Shell.Traditional.SessionsSidebarWorkflow
    alias MingaEditor.State.Conversation.RemoteSession

    op_drop_result = Opcodes.gui_drop_result()
    png = <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, "teardown-held-bytes">>

    image = %{
      path: "/local/held.png",
      bytes: png,
      media_type: "image/png",
      byte_size: byte_size(png),
      sha256: :crypto.hash(:sha256, png) |> Base.encode16(case: :lower)
    }

    build_held_state = fn id, mark_name, drop_id ->
      buffer = start_supervised!({Buffer, content: ""}, id: {:held_buf, id})
      :ok = Buffer.set_local_mark_at(buffer, mark_name, {0, 0})

      frontend_port =
        start_supervised!(
          {Minga.Test.RecordingFrontend, owner: self()},
          id: {:held_frontend, id}
        )

      attempt = %{
        owner: id,
        buffer: buffer,
        mark: mark_name,
        text: "",
        paths: [image.path],
        mode: :insert,
        drop: %{id: drop_id, skipped: [], source: :files}
      }

      ui =
        UIState.new()
        |> UIState.attach_prompt_buffer(buffer)
        |> UIState.hold_image_attach(ImageAttach.held(attempt, [image]))

      state = %State{
        workspace: %Workspace{agent_ui: ui},
        frontend: %State.Frontend{
          port_manager: frontend_port,
          capabilities: %Capabilities{frontend_type: :native_gui, semantic_ui: true},
          rendering: :disabled
        }
      }

      {state, ui, buffer, frontend_port}
    end

    # 1. Manual remote detach flushes held attaches with :disconnected and clears the prompt mark.
    detach_id = "manual-detach-held"

    {detach_base, detach_ui, detach_buf, detach_port} =
      build_held_state.(detach_id, "m-detach", 91)

    fake_session =
      spawn(fn ->
        receive do
          _ -> :ok
        end
      end)

    driver = %Attachment{
      pid: self(),
      id: detach_id,
      session: fake_session,
      capability: make_ref()
    }

    remote = RemoteSession.new("devbox", detach_id, :connected, 0)

    detach_state =
      detach_base
      |> Conversations.open(
        Conversation.new(detach_id, detach_ui)
        |> Conversation.attach(fake_session)
        |> Conversation.set_remote_session(remote)
        |> Conversation.set_remote_driver(driver)
      )
      |> Conversations.remember(detach_id)

    after_detach = AgentSession.remote_result(detach_state, {:detach, driver, nil}, :ok)
    assert after_detach.workspace.agent_ui.panel.held_image_attaches == []
    assert {:ok, detached_conv} = Conversations.fetch(after_detach, detach_id)
    assert detached_conv.ui.panel.held_image_attaches == []
    assert Buffer.local_mark(detach_buf, "m-detach") == :unset

    assert_receive {:frontend_commands, ^detach_port,
                    [<<^op_drop_result, _::binary>> = detach_cmd]}

    assert detach_cmd =~ "the remote conversation is disconnected. Reconnect and try again"
    refute_receive {:frontend_commands, ^detach_port, [<<^op_drop_result, _::binary>>]}, 50

    # 2. Sidebar conversation delete flushes held attaches with :not_ready before closing the conversation.
    delete_id = "sidebar-delete-held"

    {delete_base, delete_ui, delete_buf, delete_port} =
      build_held_state.(delete_id, "m-delete", 92)

    tmp_store =
      Path.join(System.tmp_dir!(), "minga-delete-held-#{System.unique_integer([:positive])}")

    File.mkdir_p!(tmp_store)
    on_exit(fn -> File.rm_rf(tmp_store) end)

    delete_state =
      delete_base
      |> Conversations.open(Conversation.new(delete_id, delete_ui))
      |> Conversations.remember(delete_id)

    after_delete =
      SessionsSidebarWorkflow.delete_session(delete_state, %{
        session_id: delete_id,
        title: "Held",
        pid: nil,
        config_dir: tmp_store
      })

    assert Conversations.fetch(after_delete, delete_id) == :error
    assert Buffer.local_mark(delete_buf, "m-delete") == :unset

    assert_receive {:frontend_commands, ^delete_port,
                    [<<^op_drop_result, _::binary>> = delete_cmd]}

    assert delete_cmd =~ "the composer is not ready to save attachments. Try again in a moment"
    refute_receive {:frontend_commands, ^delete_port, [<<^op_drop_result, _::binary>>]}, 50

    # 3. Control.Sessions.close_session on a hidden conversation flushes held attaches before closing.
    close_id = "control-close-held"
    {close_base, close_ui, close_buf, close_port} = build_held_state.(close_id, "m-close", 93)
    waiter_mon = Process.monitor(fake_session)

    mcp =
      MCPSessions.register_starting(
        close_base.agent_connection.mcp_sessions,
        close_id,
        [now_ms: 0],
        %{ref: make_ref(), pid: self(), monitor: waiter_mon, session_id: close_id}
      )

    {mcp, _waiter, _entry} =
      MCPSessions.bind_session(
        mcp,
        close_id,
        fake_session,
        Process.monitor(fake_session),
        nil,
        nil
      )

    close_state =
      close_base
      |> State.put_mcp_sessions(mcp)
      |> Conversations.open(Conversation.new(close_id, close_ui))

    assert {{:ok, ^fake_session, _mgr}, after_close} =
             ControlSessions.close_session(close_state, close_id)

    assert Conversations.fetch(after_close, close_id) == :error
    assert Buffer.local_mark(close_buf, "m-close") == :unset
    assert_receive {:frontend_commands, ^close_port, [<<^op_drop_result, _::binary>> = close_cmd]}
    assert close_cmd =~ "the composer is not ready to save attachments. Try again in a moment"
    refute_receive {:frontend_commands, ^close_port, [<<^op_drop_result, _::binary>>]}, 50
  end

  test "awaiting_authority draft state blocks submission and reports quit detail cleanly" do
    buffer = start_supervised!({Buffer, content: "typed while awaiting"}, id: :awaiting_auth_buf)
    marker = Buffer.inspection_marker(buffer)

    save = %DraftSave{
      target: {self(), "awaiting-1"},
      buffer: buffer,
      request: {:awaiting_authority, marker}
    }

    assert {:error, "Wait for the saved composer draft to load."} = DraftSave.submission(save)

    ui =
      UIState.new()
      |> UIState.attach_prompt_buffer(buffer)
      |> UIState.project_draft_save(save)

    state =
      %State{workspace: %Workspace{agent_ui: ui}}
      |> Conversations.open(Conversation.new("awaiting-1", ui))
      |> Conversations.remember("awaiting-1")

    assert {:failed, _next, "awaiting-1", "saved draft is waiting for remote authority"} =
             DraftWorkflow.flush_for_quit(state, :all)
  end

  @tag :tmp_dir
  test "restoring a nonempty saved draft rebinds held drops and in-flight reads to the restored prompt buffer",
       %{tmp_dir: dir} do
    alias MingaAgent.DraftImages
    alias MingaAgent.DraftSnapshot
    alias MingaAgent.Session
    alias MingaEditor.Agent.ImageAttach
    alias MingaEditor.Frontend.Capabilities

    store_dir = Path.join(dir, "sessions")
    File.mkdir_p!(store_dir)
    id = "restore-nonempty-held-drop"

    session =
      start_supervised!(
        {Session,
         session_id: id,
         provider: Minga.Test.StubProvider,
         persist?: true,
         session_store_dir: store_dir,
         hooks_enabled?: false,
         start_job_owner?: false},
        id: {:session, id}
      )

    saved_snapshot = %DraftSnapshot{
      text: "Unsent draft text ",
      cursor: {0, 18},
      paste_blocks: [],
      attachments: [],
      images: DraftImages.new()
    }

    seed_ref = make_ref()
    :ok = Session.request_composer_draft(session, id, seed_ref, {:save, 0, saved_snapshot})
    assert_receive {:composer_draft_result, ^session, ^id, ^seed_ref, {:ok, 1}}

    old_buffer = start_supervised!({Buffer, content: ""}, id: {:old_buf, id})
    initial_marker = Buffer.inspection_marker(old_buffer)
    load_ref = make_ref()

    frontend_port =
      start_supervised!(
        {Minga.Test.RecordingFrontend, owner: self()},
        id: {:restore_frontend, id}
      )

    png = <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, "restore-held-png">>
    file1 = Path.join(dir, "held_during_restore.png")
    file2 = Path.join(dir, "in_flight_during_restore.png")
    File.write!(file1, png)
    File.write!(file2, png)

    save = DraftSave.loading({session, id}, old_buffer, load_ref, initial_marker)

    ui =
      UIState.new()
      |> UIState.attach_prompt_buffer(old_buffer)
      |> UIState.project_draft_save(save)

    state =
      %State{
        workspace: %Workspace{agent_ui: ui},
        frontend: %State.Frontend{
          port_manager: frontend_port,
          capabilities: %Capabilities{frontend_type: :native_gui, semantic_ui: true},
          rendering: :disabled
        }
      }
      |> Conversations.open(Conversation.new(id, ui) |> Conversation.attach(session))
      |> Conversations.remember(id)

    # Drop 1 finishes reading while draft is still loading and gets held on old_buffer.
    state = ImageAttach.drop(state, 501, [file1], :cursor)
    assert_receive {:composer_images_read, attempt1, results1}
    state = ImageAttach.read(state, attempt1, results1)
    assert [_] = state.workspace.agent_ui.panel.held_image_attaches

    # Drop 2 starts reading on old_buffer, but its read message arrives AFTER restore replaces old_buffer.
    state = ImageAttach.drop(state, 502, [file2], :cursor)
    assert_receive {:composer_images_read, in_flight_attempt2, in_flight_results2}
    assert in_flight_attempt2.buffer == old_buffer

    # Now the nonempty saved draft finishes loading, replacing old_buffer with a new restored_buffer.
    state =
      DraftWorkflow.handle_result(state, session, id, id, load_ref, {:ok, 1, saved_snapshot})

    restored_buffer = state.workspace.agent_ui.panel.prompt_buffer
    assert is_pid(restored_buffer) and restored_buffer != old_buffer
    refute Process.alive?(old_buffer)
    assert Buffer.content(restored_buffer) == "Unsent draft text "

    # Held drop 1 replays cleanly onto restored_buffer and attaches instead of refusing as not ready.
    assert_receive {:composer_images_read, replayed_attempt1, replayed_results1}
    assert replayed_attempt1.buffer == restored_buffer
    state = ImageAttach.read(state, replayed_attempt1, replayed_results1)

    assert_receive {:composer_draft_result, ^session, ^id, {^id, attach1_ref},
                    {:ok, 2, {:images, [{oid1, _img1}]}} = attach1_reply}

    state = DraftWorkflow.handle_result(state, session, id, id, attach1_ref, attach1_reply)
    assert Buffer.content(restored_buffer) =~ "Unsent draft text "
    assert Buffer.content(restored_buffer) =~ DraftImages.marker(oid1)

    # In-flight drop 2 (whose attempt still pointed to old_buffer) also rebinds onto restored_buffer.
    state = ImageAttach.read(state, in_flight_attempt2, in_flight_results2)

    assert_receive {:composer_draft_result, ^session, ^id, {^id, attach2_ref},
                    {:ok, 3, {:images, [{oid2, _img2}]}} = attach2_reply}

    _state = DraftWorkflow.handle_result(state, session, id, id, attach2_ref, attach2_reply)
    assert Buffer.content(restored_buffer) =~ DraftImages.marker(oid2)
  end

  test "mentions_resolved error publishes both a notice and a *Messages* warning" do
    Minga.Events.subscribe(:log_message)
    on_exit(fn -> Minga.Events.unsubscribe(:log_message) end)

    id = "conv-mention-fail"
    buffer = start_supervised!({Buffer, content: "see @huge.png"}, id: {:draft, id})
    ref = make_ref()

    resolving =
      {:send, :steering, {:resolving, ref}, {"see @huge.png", "see @huge.png", {0, {0, 13}}}}

    save =
      %DraftSave{target: {self(), id}, buffer: buffer, request: {:ready, 1, ""}}
      |> DraftSave.hold_resolving(resolving)

    ui =
      UIState.new()
      |> UIState.attach_prompt_buffer(buffer)
      |> UIState.project_draft_save(save)

    state =
      %State{workspace: %Workspace{agent_ui: ui}}
      |> Conversations.open(Conversation.new(id, ui))
      |> Conversations.remember(id)

    updated =
      DraftWorkflow.mentions_resolved(
        state,
        id,
        ref,
        {:error, "huge.png is 26 MB, the limit is 25 MB"}
      )

    expected =
      "huge.png is 26 MB, the limit is 25 MB. The message was not sent; it is still in the composer."

    assert updated.shell_runtime.state.notice.message == expected

    assert_receive {:minga_event, :log_message,
                    %Minga.Events.LogMessageEvent{
                      level: :warning,
                      text: "[agent/warning] " <> ^expected
                    }}
  end
end
