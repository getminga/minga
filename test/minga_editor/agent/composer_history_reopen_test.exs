defmodule MingaEditor.Agent.ComposerHistoryReopenTest do
  @moduledoc """
  Verifies composer prompt history hydration and draft preservation across reopening a saved conversation after a simulated restart.
  """

  use Minga.Test.SessionCase, async: true

  alias Minga.Buffer
  alias Minga.Test.ScopedInputHelpers
  alias MingaAgent.DraftImages
  alias MingaAgent.DraftSnapshot
  alias MingaAgent.Session.Continuation
  alias MingaAgent.Session
  alias MingaAgent.SessionManager
  alias MingaAgent.SessionStore
  alias MingaAgent.TurnUsage
  alias MingaEditor.Agent.Arrival
  alias MingaEditor.Agent.ConversationRestore
  alias MingaEditor.Agent.ConversationWorkflow
  alias MingaEditor.Agent.DraftWorkflow
  alias MingaEditor.Agent.PromptBuffer
  alias MingaEditor.Agent.UIState.Panel
  alias MingaEditor.Commands.Agent, as: AgentCommands
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Session.State, as: Workspace
  alias MingaEditor.Shell.Traditional.Workflow
  alias MingaEditor.State.AgentConnection
  alias MingaEditor.State.Windows
  alias MingaEditor.{Window, WindowTree}

  @tag :tmp_dir
  test "reopening a saved session seeds user prompts, excludes sensitive commands, preserves restored draft, and avoids overwriting persisted draft during history navigation",
       %{tmp_dir: dir} do
    store_dir = Path.join(dir, "sessions")
    File.mkdir_p!(store_dir)
    session_id = "reopen-history-#{System.unique_integer([:positive])}"
    now = DateTime.utc_now()

    saved_draft = %DraftSnapshot{
      text: "unsent draft surviving restart",
      cursor: {0, 9},
      paste_blocks: [],
      attachments: [],
      images: DraftImages.new()
    }

    assert :ok =
             SessionStore.save(
               %{
                 id: session_id,
                 timestamp: DateTime.to_iso8601(now),
                 model_name: "Test model",
                 provider_name: "native",
                 custom_title: "Saved session",
                 messages: [
                   {:user, "first prompt"},
                   {:assistant, "first reply"},
                   {:user, "/auth openai synthetic-key"},
                   {:user, "/login --complete synthetic-ref synthetic-code"},
                   {:user, "second prompt", [], :sent_now},
                   {:user, "third prompt"},
                   {:assistant, "second reply"}
                 ],
                 continuation: Continuation.new(),
                 usage: TurnUsage.new()
               },
               store_dir
             )

    assert {:ok, 1} = SessionStore.save_presentation(session_id, 0, saved_draft, store_dir)

    manager =
      start_supervised!(
        {SessionManager,
         name: nil,
         session_opts: [
           provider: Minga.Test.SessionMockProvider,
           persist?: true,
           session_store_dir: store_dir,
           hooks_enabled?: false,
           start_job_owner?: false
         ]},
        id: {:session_manager, session_id}
      )

    tasks = start_supervised!(Task.Supervisor, id: {:tasks, session_id})
    scheduler = start_supervised!({EffectScheduler, task_supervisor: tasks})
    :ok = EffectScheduler.attach(scheduler, self())

    base_state = ScopedInputHelpers.base_state(keymap_scope: :editor)
    source_buf = base_state.workspace.buffers.active
    source_window = Window.new(1, source_buf, 24, 80, {0, 0})
    windows = Windows.new(WindowTree.new(1), 1, 2, %{1 => source_window})

    base_state =
      %{
        base_state
        | frontend: %{base_state.frontend | rendering: :disabled},
          workspace: Workspace.set_windows(base_state.workspace, windows),
          agent_connection: %AgentConnection{
            session_manager: manager,
            agent_ingest: self(),
            agent_provider_module: Minga.Test.SessionMockProvider,
            arrival_budget_ms: 4_000
          },
          effect_scheduler: scheduler
      }

    context = %{
      ConversationRestore.context(base_state)
      | opts: [
          provider: Minga.Test.SessionMockProvider,
          persist?: true,
          session_store_dir: store_dir,
          hooks_enabled?: false,
          start_job_owner?: false,
          model_defaults: MingaEditor.Agent.SessionStart.model_defaults(base_state)
        ]
    }

    assert {:ok, attachment} = ConversationRestore.acquire(context, {session_id, nil}, 0, true)
    {conversation, _receipt} = attachment
    session = conversation.session

    state =
      base_state
      |> ConversationRestore.register(attachment)
      |> ConversationWorkflow.open(session_id)

    assert_receive {:agent_event, ^session, {:editor_arrival_ready, arrival_token, capture}}
    state = Arrival.ready(state, session, arrival_token, capture)

    # Arrival hydrated prompt_history in newest-first order with sensitive commands excluded.
    assert state.workspace.agent_ui.panel.prompt_history == [
             "third prompt",
             "second prompt",
             "first prompt"
           ]

    # Hold the initial read reply until the user has selected a history entry.
    previewing = AgentCommands.scope_input_up(state)
    assert PromptBuffer.input_text(previewing.workspace.agent_ui) == "third prompt"
    assert PromptBuffer.draft_empty?(previewing.workspace.agent_ui)

    assert_receive {:composer_draft_result, ^session, ^session_id, {^session_id, _ref},
                    {:ok, 1,
                     %DraftSnapshot{text: "unsent draft surviving restart", cursor: {0, 9}}}} =
                     draft_load_reply

    assert {:noreply, state} = MingaEditor.handle_info(draft_load_reply, previewing)

    assert PromptBuffer.input_text(state.workspace.agent_ui) == "unsent draft surviving restart"
    assert PromptBuffer.input_cursor(state.workspace.agent_ui) == {0, 9}

    assert state.workspace.agent_ui.panel.prompt_history == [
             "third prompt",
             "second prompt",
             "first prompt"
           ]

    assert state.workspace.agent_ui.panel.history_index == -1
    assert state.workspace.agent_ui.panel.history_preview == nil

    draft_buffer = state.workspace.agent_ui.panel.prompt_buffer
    :ok = Buffer.move_to(draft_buffer, {0, 12})
    state = DraftWorkflow.edited(state, draft_buffer)

    # The preview leaves the restored draft buffer and its caret in place.
    browsing = AgentCommands.scope_input_up(state)
    assert PromptBuffer.input_text(browsing.workspace.agent_ui) == "third prompt"
    assert browsing.workspace.agent_ui.panel.history_index == 0

    assert browsing.workspace.agent_ui.panel.prompt_buffer ==
             state.workspace.agent_ui.panel.prompt_buffer

    assert PromptBuffer.draft_input_text(browsing.workspace.agent_ui) ==
             "unsent draft surviving restart"

    # The preview buffer change must not arm an autosave of the real draft.
    initial_timer = state.workspace.agent_ui.draft_save.timer
    buffer = Panel.input_buffer(browsing.workspace.agent_ui.panel)
    after_event = DraftWorkflow.edited(browsing, buffer)
    assert after_event.workspace.agent_ui.draft_save.timer == initial_timer

    # An already-armed autosave saves the underlying draft and its real caret.
    assert is_reference(initial_timer)
    due_state = DraftWorkflow.due(after_event, session_id, initial_timer)

    assert_receive {:composer_draft_result, ^session, ^session_id, {^session_id, _ref}, {:ok, 2}} =
                     save_ack

    assert {:noreply, after_due} = MingaEditor.handle_info(save_ack, due_state)

    assert {:ok, %DraftSnapshot{text: "unsent draft surviving restart", cursor: {0, 12}}} =
             PromptBuffer.draft_snapshot(after_due.workspace.agent_ui, [])

    # Verify disk still holds the untouched saved draft.
    read_ref = make_ref()
    :ok = Session.request_composer_draft(session, session_id, read_ref, :read)

    assert_receive {:composer_draft_result, ^session, ^session_id, ^read_ref,
                    {:ok, _rev,
                     %DraftSnapshot{text: "unsent draft surviving restart", cursor: {0, 12}}}}

    # Navigating backward again and then forward past 0 restores the original unsent draft.
    older = AgentCommands.scope_input_up(after_due)
    assert PromptBuffer.input_text(older.workspace.agent_ui) == "second prompt"
    assert older.workspace.agent_ui.panel.history_index == 1

    assert PromptBuffer.draft_input_text(older.workspace.agent_ui) ==
             "unsent draft surviving restart"

    back_to_newest = AgentCommands.scope_input_down(older)
    assert PromptBuffer.input_text(back_to_newest.workspace.agent_ui) == "third prompt"
    assert back_to_newest.workspace.agent_ui.panel.history_index == 0

    restored = AgentCommands.scope_input_down(back_to_newest)

    assert PromptBuffer.input_text(restored.workspace.agent_ui) ==
             "unsent draft surviving restart"

    assert restored.workspace.agent_ui.panel.history_index == -1
    assert restored.workspace.agent_ui.panel.history_preview == nil
    assert PromptBuffer.input_cursor(restored.workspace.agent_ui) == {0, 12}

    # Editing a recalled entry makes it the new draft and arms persistence for that edit.
    recalled = AgentCommands.scope_input_up(restored) |> AgentCommands.scope_input_up()
    assert PromptBuffer.input_text(recalled.workspace.agent_ui) == "second prompt"

    edited =
      Workflow.install_agent_ui(
        recalled,
        (fn ui ->
           Buffer.move_to(Panel.input_buffer(ui.panel), {0, byte_size("second prompt")})
           PromptBuffer.insert_char(ui, " edited")
         end).(recalled.workspace.agent_ui)
      )

    assert PromptBuffer.input_text(edited.workspace.agent_ui) == "second prompt edited"
    assert edited.workspace.agent_ui.panel.history_index == -1
    assert edited.workspace.agent_ui.panel.history_preview == nil

    armed = DraftWorkflow.edited(edited, edited.workspace.agent_ui.panel.prompt_buffer)
    assert is_reference(armed.workspace.agent_ui.draft_save.timer)
  end
end
