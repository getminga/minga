defmodule MingaEditor.Agent.BackgroundRestoreTest do
  @moduledoc """
  Verifies that restoring a saved session whose reply arrives while its workspace is in the background updates that workspace's conversation, composer, prompt history, DraftSave target, and edit timeline without touching the active front workspace, while keeping any pre-restore draft recoverable from the old record (#4195).
  """

  use Minga.Test.SessionCase, async: true

  alias Minga.Buffer
  alias Minga.Test.ScopedInputHelpers
  alias MingaAgent.DraftImages
  alias MingaAgent.DraftSnapshot
  alias MingaAgent.Session
  alias MingaAgent.Session.Continuation
  alias MingaAgent.SessionManager
  alias MingaAgent.SessionStore
  alias MingaAgent.TurnUsage
  alias MingaEditor.Agent.Arrival
  alias MingaEditor.Agent.ConversationRestore
  alias MingaEditor.Agent.ConversationWorkflow
  alias MingaEditor.Agent.DraftSave
  alias MingaEditor.Agent.DraftWorkflow
  alias MingaEditor.Agent.EditTimeline
  alias MingaEditor.Agent.FileChange
  alias MingaEditor.Agent.PromptBuffer
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Session.State, as: Workspace
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State.AgentConnection
  alias MingaEditor.State.Conversation
  alias MingaEditor.State.Conversations
  alias MingaEditor.State.Tab.Context, as: TabContext
  alias MingaEditor.State.TabBar
  alias MingaEditor.State.Windows
  alias MingaEditor.TabWorkflow
  alias MingaEditor.{Window, WindowTree}

  @tag :tmp_dir
  test "restore, switch to another workspace, receive reply in background, then return shows restored conversation with matching composer, DraftSave, prompt history, and reset edit timeline while old draft stays recoverable",
       %{tmp_dir: dir} do
    store_dir = Path.join(dir, "sessions")
    File.mkdir_p!(store_dir)

    id_a = "bg-restore-old-#{System.unique_integer([:positive])}"
    id_b = "bg-restore-target-#{System.unique_integer([:positive])}"
    id_c = "bg-restore-front-#{System.unique_integer([:positive])}"

    save_session_record(
      store_dir,
      id_b,
      [
        {:user, "restored first prompt"},
        {:assistant, "restored reply"}
      ],
      "saved draft on B",
      {0, 5}
    )

    {base_state, manager, scheduler} = setup_editor_env(dir, store_dir, "tab1")

    {:ok, ^id_a, session_a} =
      SessionManager.start_session(manager,
        session_id: id_a,
        provider: Minga.Test.SessionMockProvider,
        persist?: true,
        session_store_dir: store_dir,
        hooks_enabled?: false,
        start_job_owner?: false
      )

    {:ok, ^id_c, session_c} =
      SessionManager.start_session(manager,
        session_id: id_c,
        provider: Minga.Test.SessionMockProvider,
        persist?: true,
        session_store_dir: store_dir,
        hooks_enabled?: false,
        start_job_owner?: false
      )

    :ok = Session.subscribe(session_a, self(), questions?: true)
    :ok = Session.subscribe(session_c, self(), questions?: true)

    {ui_a, draft_buf_a} =
      build_bound_ui(
        session_a,
        id_a,
        "unsent draft on old record A",
        ["old prompt on A"],
        "/tmp/old_a_file.ex"
      )

    {ui_c, draft_buf_c} =
      build_bound_ui(
        session_c,
        id_c,
        "active front workspace C draft",
        ["prompt on C"],
        "/tmp/c_file.ex"
      )

    # Tab 2 starts as a file tab with its own conversation C open beside its file.
    {:ok, tab2_buf} = Minga.Buffer.Process.start_link(content: "tab 2 file")
    tab2_win1 = Window.new(10, tab2_buf, 24, 80, {0, 0})
    tab2_win2 = Window.new_agent_chat(11, id_c, base_state.frontend.terminal_viewport, 10)
    {:ok, tab2_tree} = WindowTree.split(WindowTree.new(10), 10, :vertical, 11)
    tab2_windows = Windows.new(tab2_tree, 11, 12, %{10 => tab2_win1, 11 => tab2_win2})

    tab2_context =
      TabContext.from_workspace(%{
        base_state.workspace
        | buffers: %MingaEditor.State.Buffers{active: tab2_buf, list: [tab2_buf]},
          windows: tab2_windows,
          keymap_scope: :agent
      })

    tab_bar = Runtime.traditional_tab_bar(base_state.shell_runtime)
    {tab_bar, tab2} = TabBar.insert(tab_bar, :file, "Tab 2")
    tab_bar = TabBar.update_context(tab_bar, tab2.id, tab2_context)
    tab1_id = tab_bar.active_id

    shell = TraditionalState.install_tab_bar(Runtime.state(base_state.shell_runtime), tab_bar)

    state =
      %{
        base_state
        | shell_runtime: Runtime.install_traditional_state(base_state.shell_runtime, shell)
      }
      |> Conversations.open(Conversation.new(id_a, ui_a) |> Conversation.attach(session_a))
      |> Conversations.open(Conversation.new(id_c, ui_c) |> Conversation.attach(session_c))
      |> ConversationWorkflow.open(id_a)
      |> settle_arrival(session_a)

    assert Conversations.focused_id(state) == id_a
    assert PromptBuffer.input_text(state.workspace.agent_ui) == "unsent draft on old record A"

    # 1. Start async restore of saved session B while Tab 1 (with A) is in front.
    restoring =
      ConversationRestore.schedule_reload(state, id_b, session_store_dir: store_dir)

    # 2. Switch away to Tab 2 BEFORE the load reply arrives.
    on_tab2 =
      restoring
      |> TabWorkflow.switch(tab2.id)
      |> settle_arrival(session_c)

    assert Conversations.focused_id(on_tab2) == id_c
    assert on_tab2.last_conversation == id_c
    assert PromptBuffer.input_text(on_tab2.workspace.agent_ui) == "active front workspace C draft"

    # 3. Restore reply arrives while Tab 1 is in the background.
    assert_receive {:effect_result, ^scheduler,
                    %Outcome{request: %{effect: %ConversationRestore{key: {^id_b, nil}}}}} =
                     restore_msg

    {:noreply, after_bg_reply} = MingaEditor.handle_info(restore_msg, on_tab2)
    after_bg_reply = await_draft_result(after_bg_reply, session_a, id_a)
    after_bg_reply = await_connection_and_draft(after_bg_reply, id_b)

    # Front workspace (Tab 2 / Conversation C) must remain completely untouched.
    assert Conversations.focused_id(after_bg_reply) == id_c
    assert after_bg_reply.last_conversation == id_c

    assert PromptBuffer.input_text(after_bg_reply.workspace.agent_ui) ==
             "active front workspace C draft"

    assert after_bg_reply.workspace.agent_ui.panel.prompt_buffer == draft_buf_c
    assert after_bg_reply.workspace.agent_ui.draft_save.target == {session_c, id_c}

    assert EditTimeline.has_entries?(
             after_bg_reply.workspace.agent_ui.edit_timeline,
             "/tmp/c_file.ex"
           )

    # 4. Return to Tab 1.
    {:ok, %{session: session_b}} = Conversations.fetch(after_bg_reply, id_b)

    returned =
      after_bg_reply
      |> TabWorkflow.switch(tab1_id)
      |> settle_arrival(session_b)
      |> settle_pending_draft(id_b)

    # Restored conversation B is focused with its own composer, DraftSave, prompt history, and reset edit timeline.
    assert Conversations.focused_id(returned) == id_b
    assert returned.last_conversation == id_b

    b_ui = returned.workspace.agent_ui
    assert TraditionalState.agent(returned.shell_runtime.state).session == session_b
    assert b_ui.chat_lifecycle == {:conversation, session_b}
    assert b_ui.panel.transcript.index != nil
    assert is_pid(b_ui.panel.prompt_buffer)
    assert b_ui.panel.prompt_buffer != draft_buf_a
    assert b_ui.panel.prompt_buffer != draft_buf_c
    assert PromptBuffer.input_text(b_ui) == "saved draft on B"
    assert PromptBuffer.input_cursor(b_ui) == {0, 5}
    assert %DraftSave{target: {^session_b, ^id_b}, buffer: b_buf} = b_ui.draft_save
    assert b_buf == b_ui.panel.prompt_buffer
    assert b_ui.panel.prompt_history == ["restored first prompt"]
    refute EditTimeline.has_entries?(b_ui.edit_timeline, "/tmp/old_a_file.ex")
    assert b_ui.edit_timeline.entries == %{}

    # Pre-restore draft on A is still recoverable from A's durable record.
    read_a_ref = make_ref()
    :ok = Session.request_composer_draft(session_a, id_a, read_a_ref, :read)

    assert_receive {:composer_draft_result, ^session_a, ^id_a, ^read_a_ref,
                    {:ok, _rev_a, %DraftSnapshot{text: "unsent draft on old record A"}}}

    assert {:ok, %Conversation{ui: %{panel: %{prompt_buffer: ^draft_buf_a}}}} =
             Conversations.fetch(returned, id_a)

    assert Buffer.content(draft_buf_a) == "unsent draft on old record A"
  end

  @tag :tmp_dir
  test "background restore with connection_changed delivered before the effect result binds composer and draft on return",
       %{tmp_dir: dir} do
    store_dir = Path.join(dir, "sessions")
    File.mkdir_p!(store_dir)

    id_b = "bg-early-conn-b-#{System.unique_integer([:positive])}"

    save_session_record(
      store_dir,
      id_b,
      [
        {:user, "early connection prompt"},
        {:assistant, "early connection reply"}
      ],
      "early conn draft on B",
      {0, 6}
    )

    {base_state, manager, scheduler} = setup_editor_env(dir, store_dir, "early-conn")

    id_a = "early-conn-a-#{System.unique_integer([:positive])}"

    {:ok, ^id_a, session_a} =
      SessionManager.start_session(manager,
        session_id: id_a,
        provider: Minga.Test.SessionMockProvider,
        persist?: true,
        session_store_dir: store_dir,
        hooks_enabled?: false,
        start_job_owner?: false
      )

    {ui_a, draft_buf_a} =
      build_bound_ui(session_a, id_a, "unsent on A", ["prompt a"], "/tmp/early_a.ex")

    state =
      base_state
      |> Conversations.open(Conversation.new(id_a, ui_a) |> Conversation.attach(session_a))
      |> ConversationWorkflow.open(id_a)
      |> MingaEditor.Shell.Traditional.Workflow.project_agent_ui(ui_a)

    {tab_bar, tab2} =
      TabBar.insert(Runtime.traditional_tab_bar(state.shell_runtime), :file, "File")

    tab1_id = tab_bar.active_id
    shell = TraditionalState.install_tab_bar(Runtime.state(state.shell_runtime), tab_bar)

    state = %{
      state
      | shell_runtime: Runtime.install_traditional_state(state.shell_runtime, shell)
    }

    restoring = ConversationRestore.schedule_reload(state, id_b, session_store_dir: store_dir)
    on_tab2 = TabWorkflow.switch(restoring, tab2.id)

    # Session emits connection_changed while still unregistered, before EffectScheduler delivers restore_msg.
    assert_receive {:agent_event, early_session_b, {:connection_changed, _}} = early_conn
    {:noreply, after_early_conn} = MingaEditor.handle_info(early_conn, on_tab2)

    assert_receive {:effect_result, ^scheduler,
                    %Outcome{request: %{effect: %ConversationRestore{key: {^id_b, nil}}}}} =
                     restore_msg

    {:noreply, after_bg_reply} = MingaEditor.handle_info(restore_msg, after_early_conn)

    assert {:ok, %Conversation{session: ^early_session_b, ui: bg_ui, arrival_pending?: true}} =
             Conversations.fetch(after_bg_reply, id_b)

    assert bg_ui.draft_save == nil

    returned =
      after_bg_reply
      |> TabWorkflow.switch(tab1_id)
      |> settle_arrival(early_session_b)
      |> settle_pending_draft(id_b)

    assert Conversations.focused_id(returned) == id_b
    assert TraditionalState.agent(returned.shell_runtime.state).session == early_session_b
    b_ui = returned.workspace.agent_ui
    assert b_ui.chat_lifecycle == {:conversation, early_session_b}
    assert b_ui.panel.transcript.index != nil
    assert is_pid(b_ui.panel.prompt_buffer) and b_ui.panel.prompt_buffer != draft_buf_a
    assert PromptBuffer.input_text(b_ui) == "early conn draft on B"
    assert PromptBuffer.input_cursor(b_ui) == {0, 6}
    assert %DraftSave{target: {^early_session_b, ^id_b}, buffer: b_buf} = b_ui.draft_save
    assert b_buf == b_ui.panel.prompt_buffer
    assert b_ui.panel.prompt_history == ["early connection prompt"]
    refute EditTimeline.has_entries?(b_ui.edit_timeline, "/tmp/early_a.ex")
    assert b_ui.edit_timeline.entries == %{}
  end

  @tag :tmp_dir
  test "reloading an existing conversation ID while switched to a file-only tab replaces its stale prompt buffer, DraftSave, and edit timeline cleanly on return",
       %{tmp_dir: dir} do
    store_dir = Path.join(dir, "sessions")
    File.mkdir_p!(store_dir)

    id = "bg-reload-same-#{System.unique_integer([:positive])}"

    save_session_record(
      store_dir,
      id,
      [
        {:user, "new session prompt"},
        {:assistant, "new session reply"}
      ],
      "reloaded draft text",
      {0, 8}
    )

    {base_state, manager, scheduler} = setup_editor_env(dir, store_dir, "reload-tab1")

    # Simulate an unavailable conversation still holding an old prompt buffer, old DraftSave, and old EditTimeline.
    {:ok, "stale-dead-rec", stale_session} =
      SessionManager.start_session(manager,
        session_id: "stale-dead-rec",
        provider: Minga.Test.SessionMockProvider,
        persist?: false,
        hooks_enabled?: false,
        start_job_owner?: false
      )

    {stale_ui, stale_buf} =
      build_bound_ui(
        stale_session,
        "stale-dead-rec",
        "stale text from old record",
        ["stale history"],
        "/tmp/stale_edit.ex"
      )

    :ok = SessionManager.stop_session(manager, "stale-dead-rec")
    SessionManager.await_stopped(manager, "stale-dead-rec")

    {:ok, file_tab_buf} = Minga.Buffer.Process.start_link(content: "ordinary file tab")
    file_tab_win = Window.new(20, file_tab_buf, 24, 80, {0, 0})

    file_tab_context =
      TabContext.from_workspace(%{
        base_state.workspace
        | buffers: %MingaEditor.State.Buffers{active: file_tab_buf, list: [file_tab_buf]},
          windows: Windows.new(WindowTree.new(20), 20, 21, %{20 => file_tab_win}),
          keymap_scope: :editor
      })

    tab_bar = Runtime.traditional_tab_bar(base_state.shell_runtime)
    {tab_bar, file_tab} = TabBar.insert(tab_bar, :file, "File Tab")
    tab_bar = TabBar.update_context(tab_bar, file_tab.id, file_tab_context)
    tab1_id = tab_bar.active_id

    shell = TraditionalState.install_tab_bar(Runtime.state(base_state.shell_runtime), tab_bar)

    stale_conv =
      id
      |> Conversation.new(UIState.transition_chat(stale_ui, :unavailable))

    state =
      %{
        base_state
        | shell_runtime: Runtime.install_traditional_state(base_state.shell_runtime, shell)
      }
      |> Conversations.open(stale_conv)
      |> ConversationWorkflow.open(id)

    assert state.last_conversation == id

    # 1. Start reload of `id` while Tab 1 is in front.
    reloading = ConversationRestore.schedule_reload(state, id, session_store_dir: store_dir)

    # 2. Switch to the file-only Tab 2 before the reply arrives (last_conversation stays `id`).
    on_file_tab = TabWorkflow.switch(reloading, file_tab.id)
    assert on_file_tab.last_conversation == id
    assert on_file_tab.workspace.buffers.active == file_tab_buf

    # 3. Restore reply arrives while Tab 1 is in the background.
    assert_receive {:effect_result, ^scheduler,
                    %Outcome{request: %{effect: %ConversationRestore{key: {^id, nil}}}}} =
                     restore_msg

    {:noreply, after_bg_reply} = MingaEditor.handle_info(restore_msg, on_file_tab)
    after_bg_reply = await_connection_and_draft(after_bg_reply, id)

    # Stale prompt buffer was stopped (no leaked process) and Tab 2 remains untouched.
    refute Process.alive?(stale_buf)
    assert after_bg_reply.workspace.buffers.active == file_tab_buf

    assert {:ok, %Conversation{session: new_session, ui: bg_ui}} =
             Conversations.fetch(after_bg_reply, id)

    assert is_pid(new_session) and new_session != stale_session
    assert bg_ui.edit_timeline.entries == %{}

    # 4. Return to Tab 1 and settle arrival + draft read.
    returned =
      after_bg_reply
      |> TabWorkflow.switch(tab1_id)
      |> settle_arrival(new_session)
      |> settle_pending_draft(id)

    assert Conversations.focused_id(returned) == id
    assert TraditionalState.agent(returned.shell_runtime.state).session == new_session
    ui = returned.workspace.agent_ui
    assert ui.chat_lifecycle == {:conversation, new_session}
    assert ui.panel.transcript.index != nil
    assert is_pid(ui.panel.prompt_buffer) and ui.panel.prompt_buffer != stale_buf
    assert PromptBuffer.input_text(ui) == "reloaded draft text"
    assert PromptBuffer.input_cursor(ui) == {0, 8}
    assert %DraftSave{target: {^new_session, ^id}, buffer: buf} = ui.draft_save
    assert buf == ui.panel.prompt_buffer
    assert ui.panel.prompt_history == ["new session prompt"]
    refute EditTimeline.has_entries?(ui.edit_timeline, "/tmp/stale_edit.ex")
    assert ui.edit_timeline.entries == %{}
  end

  @tag :tmp_dir
  test "reloading an existing conversation ID while switched away preserves newer unsaved composer text on the same saved record without overwriting a newer durable revision",
       %{tmp_dir: dir} do
    store_dir = Path.join(dir, "sessions")
    File.mkdir_p!(store_dir)

    id = "bg-reload-unsaved-same-#{System.unique_integer([:positive])}"

    save_session_record(
      store_dir,
      id,
      [
        {:user, "stored prompt"},
        {:assistant, "stored reply"}
      ],
      "older stored draft",
      {0, 5}
    )

    {base_state, manager, scheduler} = setup_editor_env(dir, store_dir, "same-record-unsaved")

    {:ok, ^id, stale_session} =
      SessionManager.start_session(manager,
        session_id: id,
        provider: Minga.Test.SessionMockProvider,
        persist?: false,
        hooks_enabled?: false,
        start_job_owner?: false
      )

    {stale_ui, unsaved_buf} =
      build_bound_ui(
        stale_session,
        id,
        "newer unsaved composer text",
        ["old prompt"],
        "/tmp/same_record_stale_edit.ex"
      )

    :ok = SessionManager.stop_session(manager, id)
    SessionManager.await_stopped(manager, id)

    {:ok, file_tab_buf} = Minga.Buffer.Process.start_link(content: "ordinary file tab")
    file_tab_win = Window.new(20, file_tab_buf, 24, 80, {0, 0})

    file_tab_context =
      TabContext.from_workspace(%{
        base_state.workspace
        | buffers: %MingaEditor.State.Buffers{active: file_tab_buf, list: [file_tab_buf]},
          windows: Windows.new(WindowTree.new(20), 20, 21, %{20 => file_tab_win}),
          keymap_scope: :editor
      })

    tab_bar = Runtime.traditional_tab_bar(base_state.shell_runtime)
    {tab_bar, file_tab} = TabBar.insert(tab_bar, :file, "File Tab")
    tab_bar = TabBar.update_context(tab_bar, file_tab.id, file_tab_context)
    tab1_id = tab_bar.active_id

    shell = TraditionalState.install_tab_bar(Runtime.state(base_state.shell_runtime), tab_bar)

    stale_conv =
      id
      |> Conversation.new(UIState.transition_chat(stale_ui, :unavailable))

    state =
      %{
        base_state
        | shell_runtime: Runtime.install_traditional_state(base_state.shell_runtime, shell)
      }
      |> Conversations.open(stale_conv)
      |> ConversationWorkflow.open(id)

    reloading = ConversationRestore.schedule_reload(state, id, session_store_dir: store_dir)
    on_file_tab = TabWorkflow.switch(reloading, file_tab.id)
    assert on_file_tab.last_conversation == id
    assert on_file_tab.workspace.buffers.active == file_tab_buf

    assert_receive {:effect_result, ^scheduler,
                    %Outcome{request: %{effect: %ConversationRestore{key: {^id, nil}}}}} =
                     restore_msg

    {:noreply, after_bg_reply} = MingaEditor.handle_info(restore_msg, on_file_tab)
    after_bg_reply = await_connection_and_draft(after_bg_reply, id)

    assert Process.alive?(unsaved_buf)
    assert after_bg_reply.workspace.buffers.active == file_tab_buf

    assert {:ok, %Conversation{session: new_session}} =
             Conversations.fetch(after_bg_reply, id)

    returned =
      after_bg_reply
      |> TabWorkflow.switch(tab1_id)
      |> settle_arrival(new_session)
      |> settle_pending_draft(id)

    assert Conversations.focused_id(returned) == id
    assert TraditionalState.agent(returned.shell_runtime.state).session == new_session
    ui = returned.workspace.agent_ui
    assert ui.chat_lifecycle == {:conversation, new_session}
    assert ui.panel.transcript.index != nil
    assert ui.panel.prompt_buffer == unsaved_buf
    assert PromptBuffer.input_text(ui) == "newer unsaved composer text"
    assert %DraftSave{target: {^new_session, ^id}, buffer: ^unsaved_buf} = ui.draft_save
    assert ui.panel.prompt_history == ["stored prompt"]
    refute EditTimeline.has_entries?(ui.edit_timeline, "/tmp/same_record_stale_edit.ex")
    assert ui.edit_timeline.entries == %{}

    # Autosave against a higher durable revision marks DraftSave :blocked and keeps live text and disk rev 1.
    %DraftSave{timer: due_token} = ui.draft_save
    assert is_reference(due_token)
    {:noreply, saving} = MingaEditor.handle_info({:composer_draft_due, id, due_token}, returned)

    assert_receive {:composer_draft_result, ^new_session, ^id, _ref,
                    {:error, {:stale_draft_revision, 1}}} = stale_reply

    {:noreply, blocked} = MingaEditor.handle_info(stale_reply, saving)

    assert %DraftSave{target: {^new_session, ^id}, request: :blocked} =
             blocked.workspace.agent_ui.draft_save

    assert PromptBuffer.input_text(blocked.workspace.agent_ui) == "newer unsaved composer text"

    read_ref = make_ref()
    :ok = Session.request_composer_draft(new_session, id, read_ref, :read)

    assert_receive {:composer_draft_result, ^new_session, ^id, ^read_ref,
                    {:ok, 1, %DraftSnapshot{text: "older stored draft"}}}
  end

  @tag :tmp_dir
  test "DraftWorkflow.after_reopen updates a background conversation without touching the front workspace, stops its old buffer, resets its edit timeline, and flushes the old draft",
       %{tmp_dir: dir} do
    store_dir = Path.join(dir, "sessions")
    File.mkdir_p!(store_dir)

    {base_state, manager, _scheduler} = setup_editor_env(dir, store_dir, "after-reopen")

    bg_owner = "bg-conv-#{System.unique_integer([:positive])}"
    old_record = "old-record-#{System.unique_integer([:positive])}"
    new_record = "new-record-#{System.unique_integer([:positive])}"
    front_id = "front-conv-#{System.unique_integer([:positive])}"

    {:ok, ^old_record, old_session} =
      SessionManager.start_session(manager,
        session_id: old_record,
        provider: Minga.Test.SessionMockProvider,
        persist?: true,
        session_store_dir: store_dir,
        hooks_enabled?: false,
        start_job_owner?: false
      )

    {:ok, ^new_record, new_session} =
      SessionManager.start_session(manager,
        session_id: new_record,
        provider: Minga.Test.SessionMockProvider,
        persist?: true,
        session_store_dir: store_dir,
        hooks_enabled?: false,
        start_job_owner?: false
      )

    {:ok, ^front_id, front_session} =
      SessionManager.start_session(manager,
        session_id: front_id,
        provider: Minga.Test.SessionMockProvider,
        persist?: true,
        session_store_dir: store_dir,
        hooks_enabled?: false,
        start_job_owner?: false
      )

    {bg_ui, old_bg_buf} =
      build_bound_ui(
        old_session,
        old_record,
        "unsaved background draft",
        ["old bg history"],
        "/tmp/bg_old_file.ex"
      )

    {front_ui, front_buf} =
      build_bound_ui(
        front_session,
        front_id,
        "front composer text",
        ["front history"],
        "/tmp/front_file.ex"
      )

    state =
      base_state
      |> Conversations.open(Conversation.new(bg_owner, bg_ui) |> Conversation.attach(old_session))
      |> Conversations.open(
        Conversation.new(front_id, front_ui)
        |> Conversation.attach(front_session)
      )
      |> Conversations.remember(front_id)
      |> MingaEditor.Shell.Traditional.Workflow.project_agent_ui(front_ui)
      |> Conversations.update(bg_owner, &Conversation.attach(&1, new_session))

    updated =
      state
      |> DraftWorkflow.after_reopen(bg_owner, new_session, new_record)
      |> await_draft_result(old_session, old_record)
      |> await_draft_result(new_session, new_record)

    # Front workspace must be completely unchanged.
    assert updated.last_conversation == front_id
    assert updated.workspace.agent_ui.panel.prompt_buffer == front_buf
    assert PromptBuffer.input_text(updated.workspace.agent_ui) == "front composer text"
    assert updated.workspace.agent_ui.draft_save.target == {front_session, front_id}

    assert EditTimeline.has_entries?(
             updated.workspace.agent_ui.edit_timeline,
             "/tmp/front_file.ex"
           )

    # Background conversation has a fresh buffer, reset edit timeline, clean DraftSave, and old buffer stopped.
    refute Process.alive?(old_bg_buf)
    assert {:ok, %Conversation{ui: next_bg_ui}} = Conversations.fetch(updated, bg_owner)
    assert is_pid(next_bg_ui.panel.prompt_buffer) and next_bg_ui.panel.prompt_buffer != old_bg_buf
    assert PromptBuffer.input_text(next_bg_ui) == ""
    assert next_bg_ui.edit_timeline.entries == %{}
    refute EditTimeline.has_entries?(next_bg_ui.edit_timeline, "/tmp/bg_old_file.ex")
    assert %DraftSave{target: {^new_session, ^new_record}} = next_bg_ui.draft_save

    # Pre-restore draft was flushed to the old record and remains recoverable.
    read_old_ref = make_ref()
    :ok = Session.request_composer_draft(old_session, old_record, read_old_ref, :read)

    assert_receive {:composer_draft_result, ^old_session, ^old_record, ^read_old_ref,
                    {:ok, _rev, %DraftSnapshot{text: "unsaved background draft"}}}
  end

  @tag :tmp_dir
  test "ordinary transcript :reset refresh on the same session and record preserves EditTimeline entries while session replacement clears them",
       %{tmp_dir: dir} do
    store_dir = Path.join(dir, "sessions")
    File.mkdir_p!(store_dir)
    {base_state, manager, _scheduler} = setup_editor_env(dir, store_dir, "reset-timeline")

    id = "same-session-#{System.unique_integer([:positive])}"
    replacement_id = "replacement-session-#{System.unique_integer([:positive])}"

    {:ok, ^id, session} =
      SessionManager.start_session(manager,
        session_id: id,
        provider: Minga.Test.SessionMockProvider,
        persist?: true,
        session_store_dir: store_dir,
        hooks_enabled?: false,
        start_job_owner?: false
      )

    {:ok, ^replacement_id, replacement_session} =
      SessionManager.start_session(manager,
        session_id: replacement_id,
        provider: Minga.Test.SessionMockProvider,
        persist?: true,
        session_store_dir: store_dir,
        hooks_enabled?: false,
        start_job_owner?: false
      )

    {ui, _buf} =
      build_bound_ui(session, id, "", [], "/tmp/same_session_edit.ex")

    state =
      base_state
      |> Conversations.open(Conversation.new(id, ui) |> Conversation.attach(session))
      |> Conversations.remember(id)
      |> MingaEditor.Shell.Traditional.Workflow.project_agent_ui(ui)

    assert EditTimeline.has_entries?(
             state.workspace.agent_ui.edit_timeline,
             "/tmp/same_session_edit.ex"
           )

    {_live_from, {:replace, _outcome, transcript_snapshot, _files}} =
      Session.editor_transcript(session, :snapshot)

    refreshed =
      MingaEditor.AgentLifecycle.install_transcript_reply(
        state,
        {nil, {:replace, :reset, transcript_snapshot, %{"/tmp/same_session_edit.ex" => 1}}}
      )

    assert EditTimeline.has_entries?(
             refreshed.workspace.agent_ui.edit_timeline,
             "/tmp/same_session_edit.ex"
           )

    assert map_size(refreshed.workspace.agent_ui.edit_timeline.entries) == 1

    replacement_snapshot = Session.editor_snapshot(replacement_session)

    replaced =
      MingaEditor.AgentLifecycle.apply_session_snapshot(
        refreshed,
        replacement_session,
        replacement_snapshot
      )

    timeline = replaced.workspace.agent_ui.edit_timeline
    refute EditTimeline.has_entries?(timeline, "/tmp/same_session_edit.ex")
    assert timeline.entries == %{}
  end

  defp setup_editor_env(dir, store_dir, tag) do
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
        id: {:bg_restore_mgr, tag}
      )

    tasks = start_supervised!(Task.Supervisor, id: {:bg_restore_tasks, tag})
    scheduler = start_supervised!({EffectScheduler, task_supervisor: tasks}, id: {:sched, tag})
    :ok = EffectScheduler.attach(scheduler, self())

    base_state = ScopedInputHelpers.base_state(keymap_scope: :editor)
    source_buf = base_state.workspace.buffers.active
    source_window = Window.new(1, source_buf, 24, 80, {0, 0})
    windows = Windows.new(WindowTree.new(1), 1, 2, %{1 => source_window})

    state = %{
      base_state
      | frontend: %{base_state.frontend | rendering: :disabled},
        workspace: %{
          Workspace.set_windows(base_state.workspace, windows)
          | file_tree: %{base_state.workspace.file_tree | project_root: dir}
        },
        agent_connection: %AgentConnection{
          session_manager: manager,
          agent_ingest: self(),
          agent_provider_module: Minga.Test.SessionMockProvider,
          arrival_budget_ms: 4_000
        },
        effect_scheduler: scheduler
    }

    {state, manager, scheduler}
  end

  defp build_bound_ui(session, record_id, draft_text, history, edited_path) do
    {:ok, buf} = Minga.Buffer.Process.start_link(content: "")
    clean_marker = Buffer.inspection_marker(buf)
    :ok = Buffer.insert_text(buf, draft_text)

    save =
      DraftSave.loading({session, record_id}, buf, make_ref(), clean_marker)
      |> DraftSave.loaded(0, clean_marker, nil)

    timeline =
      EditTimeline.new()
      |> EditTimeline.record_edit(%FileChange{
        path: edited_path,
        before_content: "before",
        after_content: "after",
        tool_call_id: "tc-#{record_id}",
        tool_name: "write_file"
      })

    snapshot = Session.editor_snapshot(session)

    ui =
      UIState.new()
      |> UIState.project_connection(snapshot.connection)
      |> UIState.attach_prompt_buffer(buf)
      |> UIState.project_draft_save(save)
      |> UIState.replace_prompt_history(history)
      |> UIState.replace_edit_timeline(timeline)

    {ui, buf}
  end

  defp save_session_record(store_dir, id, messages, draft_text, cursor) do
    saved_draft = %DraftSnapshot{
      text: draft_text,
      cursor: cursor,
      paste_blocks: [],
      attachments: [],
      images: DraftImages.new()
    }

    assert :ok =
             SessionStore.save(
               %{
                 id: id,
                 timestamp: DateTime.to_iso8601(DateTime.utc_now()),
                 model_name: "Test model",
                 provider_name: "native",
                 custom_title: "Saved #{id}",
                 messages: messages,
                 continuation: Continuation.new(),
                 usage: TurnUsage.new()
               },
               store_dir
             )

    assert {:ok, 1} = SessionStore.save_presentation(id, 0, saved_draft, store_dir)
  end

  defp settle_arrival(state, session) do
    case state.agent_connection.arrival do
      %{session: ^session, token: token} ->
        assert_receive {:agent_event, ^session, {:editor_arrival_ready, ^token, capture}}
        Arrival.ready(state, session, token, capture)

      _none ->
        state
    end
  end

  defp await_connection_and_draft(state, id) do
    case Conversations.fetch(state, id) do
      {:ok,
       %Conversation{
         session: session,
         ui: %{connection: %{}, draft_save: %DraftSave{request: {:ready, _, _}}}
       }}
      when is_pid(session) ->
        state

      {:ok,
       %Conversation{
         session: session,
         ui: %{connection: %{}, draft_save: %DraftSave{request: {:loading, _, _}}}
       }}
      when is_pid(session) ->
        await_draft_result(state, session, id)

      {:ok, %Conversation{session: session}} when is_pid(session) ->
        assert_receive {:agent_event, ^session, {:connection_changed, _snapshot}} = event
        {:noreply, connected} = MingaEditor.handle_info(event, state)
        await_connection_and_draft(connected, id)

      _other ->
        state
    end
  end

  defp settle_pending_draft(state, id) do
    case Conversations.fetch(state, id) do
      {:ok,
       %Conversation{session: session, ui: %{draft_save: %DraftSave{request: {:loading, _, _}}}}}
      when is_pid(session) ->
        await_draft_result(state, session, id)

      _ready ->
        state
    end
  end

  defp await_draft_result(state, session, record_id) do
    assert_receive {:composer_draft_result, ^session, ^record_id, _corr, _result} = msg
    {:noreply, next} = MingaEditor.handle_info(msg, state)
    next
  end
end
