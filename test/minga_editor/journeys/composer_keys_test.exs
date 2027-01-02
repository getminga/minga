defmodule MingaEditor.Journeys.ComposerKeysTest do
  @moduledoc """
  The composer behaves like a Vim buffer with Claude Code's send keys: it opens in Insert, `↩` (and `⌘↩`) sends from Insert and Normal and queues while Minga works, `⌃↩` sends now and steers a working turn, and `⌥↩` adds a newline while typing (#5242). With `:chat_enter_sends` off, `↩` in Insert adds a newline, `⌥↩` queues and Normal-mode `↩` or `⌘↩` sends and steers, as #4055 built it. `SPC a s` and `⌘.` stop and keep the queue, and `q` closes the split only outside the composer (docs/design/keys.md, Composer).

  The slow mock provider starts a turn and never finishes it, so a sent prompt leaves Minga working until it is stopped.
  """

  use Minga.Test.EditorCase, async: true

  alias Minga.Buffer
  alias Minga.Config.Options
  alias Minga.Test.{Call, ScopedInputHelpers, TurnRequestDriver}
  alias MingaAgent.Session
  alias MingaAgent.Session.{ConnectionSnapshot, ConnectionTarget, QueuedInputSummary}
  alias MingaAgent.Test.ModelSelectionFixture
  alias MingaAgent.ToolApproval.{Preview, Public, Target}

  alias MingaEditor.Agent.{DraftSave, PromptBuffer, QueueSurface, QueueWorkflow, Tasks, UIState}
  alias MingaEditor.Agent.ModelChoices

  alias MingaEditor.CommandStateHelpers
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.FocusOwner
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.Input.Router
  alias MingaEditor.State.{Conversations, Interaction, Windows}
  alias MingaEditor.WindowFocus
  alias MingaEditor.Shell.Traditional.{Modeline, Workflow}
  alias MingaEditor.StatusBar.Data, as: StatusBarData

  @capabilities %Capabilities{frontend_type: :native_gui, semantic_ui: true}
  @ctrl 0x02
  @alt 0x04
  @cmd 0x08

  setup tags do
    if tags[:input_boundary], do: :ok, else: start_journey(tags)
  end

  defp start_journey(tags) do
    dir = Minga.Test.TempDir.create!()
    path = Path.join(dir, "journey.txt")
    File.write!(path, "A file beside the conversation")
    options = start_supervised!(Supervisor.child_spec({Options, name: nil}, id: make_ref()))

    ctx =
      start_editor("A file beside the conversation",
        file_path: path,
        project_root: dir,
        shell: :traditional,
        capabilities: @capabilities,
        options_server: options,
        input_only: not Map.get(tags, :rendered, false),
        agent_provider_module: Minga.Test.SessionSlowMockProvider,
        agent_arrival_budget_ms: 4_000
      )

    send_keys_sync(ctx, "<SPC>av")

    session =
      if Map.get(tags, :draft_loaded, true) do
        session = await_session(ctx)
        configure_model(ctx)
        session
      end

    %{editor_ctx: ctx, session: session, options: options}
  end

  @tag draft_loaded: false
  test "Enter sends from the new Insert composer; Alt+Enter adds a newline while typing", %{
    editor_ctx: ctx
  } do
    state = editor_state(ctx)
    assert state.workspace.agent_ui.panel.input_focused
    assert editor_mode(ctx) == :insert
    assert state.workspace.keymap_scope == :agent

    session = await_session(ctx)
    configure_model(ctx)
    send_keys_async(ctx, "first")
    send_key_sync(ctx, 13, @alt)
    send_keys_sync(ctx, "second")
    assert prompt(ctx) == "first\nsecond"
    assert user_messages(session) == []

    send_keys_sync(ctx, "<CR>")

    # The send is answered in the Editor's mailbox, so the composer clears when the answer lands.
    assert user_messages(session) == ["first\nsecond"]
    await_prompt(ctx, "")
    assert editor_mode(ctx) == :insert
  end

  @tag :input_boundary
  test "with :chat_enter_sends off, Enter adds a newline in Insert and Normal-mode Enter sends" do
    state = input_composer(chat_enter_sends: false) |> press(["first", 13, "second"])
    assert composer_text(state) == "first\nsecond"
    assert_no_send(state)

    sent =
      state
      |> press([27, 13])
      |> acknowledge_send(:prompt, "first\nsecond", :ok)

    assert composer_text(sent) == ""
  end

  @tag :input_boundary
  test "with :chat_enter_sends off, Alt+Enter queues and Cmd+Enter steers one working turn" do
    working = input_composer(chat_enter_sends: false) |> start_working_composer()

    queued =
      working
      |> press(["later", {13, @alt}])
      |> acknowledge_queue(:follow_up, "later", 1, 0)

    assert composer_text(queued) == ""

    steered =
      queued
      |> press(["steer", {13, @cmd}])
      |> acknowledge_queue(:steering, "steer", 2, 1)

    assert composer_text(steered) == ""
    assert_no_send(steered)
  end

  @tag :input_boundary
  test "a send acknowledged during history browsing retires the sent draft" do
    state = input_composer() |> load_input_draft() |> seed_prompt_history("Earlier prompt")
    browsing = press(state, ["Send this draft", 13, 0xF700])
    assert composer_text(browsing) == "Earlier prompt"

    sent = acknowledge_send(browsing, :prompt, "Send this draft", :ok)
    assert sent |> press([0xF701]) |> composer_text() == ""
  end

  for saved? <- [true, false] do
    @tag :input_boundary
    test "a #{if saved?, do: "saved", else: "volatile"} send cannot consume the matching prefix of an edited recall" do
      state = input_composer()
      state = if unquote(saved?), do: load_input_draft(state), else: state
      state = seed_prompt_history(state, "Send this draft again")

      replaced = press(state, ["Send this draft", 13, 0xF700, {?e, @ctrl}, "!"])
      assert composer_text(replaced) == "Send this draft again!"

      sent = acknowledge_send(replaced, :prompt, "Send this draft", :ok)
      assert composer_text(sent) == "Send this draft again!"
    end
  end

  @tag :input_boundary
  test "an acknowledged queue entry does not return to the composer through history" do
    state = input_composer() |> start_working_composer() |> seed_prompt_history("Earlier prompt")
    browsing = press(state, ["Queue this draft", 13, 0xF700])
    assert composer_text(browsing) == "Earlier prompt"

    queued = acknowledge_queue(browsing, :follow_up, "Queue this draft", 1, 0)
    assert queued |> press([0xF701]) |> composer_text() == ""
  end

  @tag :input_boundary
  test "a stale displayed queue target leaves the recalled prompt and the unsent draft intact" do
    working =
      input_composer() |> start_working_composer() |> seed_prompt_history("Earlier prompt")

    browsing = press(working, ["Keep this draft", 0xF700])
    id = Conversations.focused_id(browsing)

    result =
      MingaEditor.Commands.Agent.queue_displayed_prompt(
        browsing,
        :follow_up,
        {id, "stale-turn", 1}
      )

    assert result.shell_runtime.state.notice.message =~ "turn is no longer active"
    assert composer_text(result) == "Earlier prompt"
    assert result |> press([0xF701]) |> composer_text() == "Keep this draft"
  end

  @tag :input_boundary
  test "a blocked Send leaves the recalled prompt and the unsent draft intact" do
    state = input_composer() |> seed_prompt_history("Earlier prompt")
    state = Workflow.install_agent_ui(state, UIState.set_model_name(state.workspace.agent_ui, ""))
    result = press(state, ["Keep this draft", 0xF700, 13])

    assert result.shell_runtime.state.notice.message =~ "No model configured"
    assert composer_text(result) == "Earlier prompt"
    assert result |> press([0xF701]) |> composer_text() == "Keep this draft"
  end

  @tag :input_boundary
  test "an unavailable Agent leaves the recalled prompt and the unsent draft intact" do
    state = input_composer() |> seed_prompt_history("Earlier prompt")
    session = Conversations.session(state)
    monitor = Process.monitor(session)
    send(session, :stop)
    assert_receive {:DOWN, ^monitor, :process, ^session, :normal}

    result = press(state, ["Keep this draft", 0xF700, 13])

    assert result.shell_runtime.state.notice.message =~ "session unavailable"
    assert composer_text(result) == "Earlier prompt"
    assert result |> press([0xF701]) |> composer_text() == "Keep this draft"
  end

  @tag :input_boundary
  test "submitting an unknown recalled slash command keeps the unsent draft" do
    state = input_composer() |> seed_prompt_history("/not-an-agent-command")
    result = press(state, ["Keep this draft", 0xF700, 13])

    assert result.shell_runtime.state.notice.message =~ "Unknown command"
    assert composer_text(result) == "/not-an-agent-command"
    assert result |> press([0xF701]) |> composer_text() == "Keep this draft"
  end

  @tag :input_boundary
  test "opening and running model completion from history preserves the draft and its caret" do
    state = input_composer() |> seed_prompt_history("/model")
    browsing = press(state, ["Keep this draft", 0xF702, 0xF700, 13])
    ui = browsing.workspace.agent_ui

    assert composer_text(browsing) == "/model "
    assert PromptBuffer.draft_input_text(ui) == "Keep this draft"

    selection = ModelSelectionFixture.selection()

    choice = %ModelChoices{
      id: "openai/test-model",
      selection: selection,
      name: "Test Model",
      provider: "OpenAI API",
      level: "low",
      levels: [
        %{level: "low", label: "Low", chosen?: true},
        %{level: "high", label: "High", chosen?: false}
      ],
      current?: true
    }

    completion = %{
      ui.panel.mention_completion
      | candidates: ["model openai:test-model"],
        model_choices: [choice],
        selected: 0
    }

    picker = Workflow.install_agent_panel(browsing, %{ui.panel | mention_completion: completion})
    levels = press(picker, [0xF703])
    assert levels.workspace.agent_ui.panel.mention_completion.model_level_choice == choice

    with_level = press(levels, [0xF701, 13])
    assert composer_text(with_level) == "Keep this draft"
    assert PromptBuffer.input_cursor(with_level.workspace.agent_ui) == {0, 14}

    # Each preview owns a live process, so reopen the history entry for the other picker action.
    browsing = press(with_level, [0xF700, 13])
    panel = browsing.workspace.agent_ui.panel
    picker = Workflow.install_agent_panel(browsing, %{panel | mention_completion: completion})
    with_model = press(picker, [13])
    assert composer_text(with_model) == "Keep this draft"
    assert PromptBuffer.input_cursor(with_model.workspace.agent_ui) == {0, 14}
  end

  @tag :input_boundary
  test "Enter on a recalled thinking choice preserves the draft and its caret" do
    state = input_composer() |> seed_prompt_history("/thinking low")
    recalled = press(state, ["Keep this draft", 0xF702, 0xF700])
    picker = press(recalled, [{?e, @ctrl}, 0xF702, 0xF702, 0xF702, "/"])

    assert "thinking low" in picker.workspace.agent_ui.panel.mention_completion.candidates
    assert composer_text(picker) == "/thinking low"
    assert PromptBuffer.draft_input_text(picker.workspace.agent_ui) == "Keep this draft"

    submitted = press(picker, [13])
    assert submitted.workspace.agent_ui.panel.mention_completion == nil
    assert composer_text(submitted) == "Keep this draft"
    assert PromptBuffer.input_cursor(submitted.workspace.agent_ui) == {0, 14}
  end

  @tag :input_boundary
  test "a late recalled Send refusal preserves the preview and original draft" do
    state = input_composer() |> load_input_draft() |> seed_prompt_history("Earlier prompt")
    pending = press(state, ["Keep this draft", 0xF700, 13])
    record = Conversations.focused_id(state)

    assert composer_text(pending) == "Earlier prompt"
    assert pending.workspace.agent_ui.draft_save.sending == nil

    refused =
      acknowledge_send(
        pending,
        {:recalled, record},
        "Earlier prompt",
        {:error, :provider_not_ready}
      )

    assert composer_text(refused) == "Earlier prompt"
    assert refused |> press([0xF701]) |> composer_text() == "Keep this draft"
  end

  @tag :input_boundary
  test "a confirmed recalled Send dismisses the selection and shows the original draft" do
    state = input_composer() |> load_input_draft() |> seed_prompt_history("Earlier prompt")
    pending = press(state, ["Keep this draft", 0xF700, 13])
    record = Conversations.focused_id(state)

    assert composer_text(pending) == "Earlier prompt"

    settled =
      acknowledge_send(
        pending,
        {:recalled, record},
        "Earlier prompt",
        {:sent, {record, "turn", 1}}
      )

    assert composer_text(settled) == "Keep this draft"
    assert settled.workspace.agent_ui.panel.history_preview == nil
  end

  @tag :input_boundary
  test "a confirmation leaves edits to a recalled prompt intact" do
    state = input_composer() |> load_input_draft() |> seed_prompt_history("Earlier prompt")
    pending = press(state, ["Keep this draft", 0xF700, 13, "More "])
    record = Conversations.focused_id(state)
    assert composer_text(pending) == "More Earlier prompt"

    settled =
      acknowledge_send(
        pending,
        {:recalled, record},
        "Earlier prompt",
        {:sent, {record, "turn", 1}}
      )

    assert composer_text(settled) == "More Earlier prompt"
  end

  @tag :input_boundary
  test "a delayed confirmation leaves a different selection with the same text open" do
    state =
      input_composer()
      |> seed_prompt_history("Repeated prompt")
      |> seed_prompt_history("Repeated prompt")

    pending = press(state, ["Keep this draft", 0xF700, 13])
    another = press(pending, [0xF700])
    record = Conversations.focused_id(state)

    settled =
      acknowledge_send(
        another,
        {:recalled, record},
        "Repeated prompt",
        {:sent, {record, "turn", 1}}
      )

    assert composer_text(settled) == "Repeated prompt"

    assert settled.workspace.agent_ui.panel.history_selection ==
             another.workspace.agent_ui.panel.history_selection

    assert PromptBuffer.draft_input_text(settled.workspace.agent_ui) == "Keep this draft"
  end

  @tag :input_boundary
  test "a recalled Queue refusal and confirmation both preserve the saved draft" do
    working =
      input_composer() |> start_working_composer() |> seed_prompt_history("Earlier prompt")

    browsing = press(working, ["Keep this draft", 0xF700])
    target = {Conversations.focused_id(browsing), "turn", 1}
    session = Conversations.session(browsing)
    pending = MingaEditor.Commands.Agent.queue_displayed_prompt(browsing, :follow_up, target)

    assert_receive {:recalled_queue, ^session, from, ^target, :follow_up, "Earlier prompt",
                    "Earlier prompt"}

    assert composer_text(pending) == "Earlier prompt"
    assert pending.workspace.agent_ui.draft_save == browsing.workspace.agent_ui.draft_save

    send(session, {:reply, from, {:error, :queue_submission_stale}})
    refused = TurnRequestDriver.settle(pending)
    assert composer_text(refused) == "Earlier prompt"

    pending = MingaEditor.Commands.Agent.queue_displayed_prompt(refused, :follow_up, target)

    assert_receive {:recalled_queue, ^session, retry, ^target, :follow_up, "Earlier prompt",
                    "Earlier prompt"}

    send(session, {:reply, retry, {:queued, :follow_up}})
    confirmed = TurnRequestDriver.settle(pending)

    assert composer_text(confirmed) == "Keep this draft"
    assert confirmed.workspace.agent_ui.draft_save == browsing.workspace.agent_ui.draft_save
  end

  @tag :input_boundary
  test "a recalled exact queue with file mentions never falls through to Send" do
    working =
      input_composer()
      |> start_working_composer()
      |> seed_prompt_history("Read @lib/example.ex")

    browsing = press(working, ["Keep this draft", 0xF700])
    record = Conversations.focused_id(browsing)

    stale =
      MingaEditor.Commands.Agent.queue_displayed_prompt(
        browsing,
        :follow_up,
        {record, "stale", 1}
      )

    assert stale.shell_runtime.state.notice.message =~ "turn is no longer active"
    refute_received {:composer_mentions_read, _, _}
    assert_no_send(stale)

    pending =
      MingaEditor.Commands.Agent.queue_displayed_prompt(stale, :follow_up, {record, "turn", 1})

    assert_receive {:composer_mentions_read, taken, _}
    assert composer_text(pending) == "Read @lib/example.ex"

    session = Conversations.session(pending)

    assert {:noreply, idle} =
             MingaEditor.handle_info(
               {:agent_event, session, {:queue_target_changed, nil}},
               pending
             )

    assert {:noreply, settled} =
             MingaEditor.handle_info({:composer_mentions_read, taken, {:ok, "resolved"}}, idle)

    assert settled.shell_runtime.state.notice.message =~ "turn is no longer active"
    assert_no_send(settled)
    assert settled |> press([0xF701]) |> composer_text() == "Keep this draft"
  end

  @tag :input_boundary
  test "reading files for a recalled Send cannot consume a later look at the same entry" do
    state = input_composer() |> load_input_draft() |> seed_prompt_history("Read @lib/example.ex")
    pending = press(state, ["Keep this draft", 0xF700, 13])
    assert_receive {:composer_mentions_read, taken, _}

    another_preview = press(pending, [0xF701, 0xF700])

    assert {:noreply, settled} =
             MingaEditor.handle_info(
               {:composer_mentions_read, taken, {:ok, "resolved"}},
               another_preview
             )

    assert_no_send(settled)
    assert settled |> press([0xF701]) |> composer_text() == "Keep this draft"
  end

  @tag :input_boundary
  test "a volatile file read that began before history browsing still sends the original text" do
    state = input_composer() |> seed_prompt_history("Earlier prompt")

    :ok =
      Buffer.replace_content(state.workspace.agent_ui.panel.prompt_buffer, "Read @lib/example.ex")

    pending = press(state, [13, 0xF700])
    assert_receive {:composer_mentions_read, taken, _}

    assert {:noreply, sending} =
             MingaEditor.handle_info(
               {:composer_mentions_read, taken, {:ok, "resolved"}},
               pending
             )

    assert composer_text(sending) == "Earlier prompt"
    assert PromptBuffer.draft_input_text(sending.workspace.agent_ui) == "Read @lib/example.ex"

    session = Conversations.session(sending)
    assert_receive {:composer_send, ^session, from, :prompt, "resolved", "Read @lib/example.ex"}
    send(session, {:reply, from, :ok})
    settled = TurnRequestDriver.settle(sending)

    assert settled |> press([0xF701]) |> composer_text() == ""
  end

  @tag :input_boundary
  test "a pending count or operator keeps Enter for Vim instead of sending" do
    counted =
      input_composer() |> press(["one", {13, @alt}, "two", {13, @alt}, "three", 27, "gg2", 13])

    assert composer_text(counted) == "one\ntwo\nthree"
    assert_no_send(counted)

    operated = press(counted, ["ggd", 13, 27])
    assert composer_text(operated) == "one\ntwo\nthree"
    assert_no_send(operated)
  end

  test "Cmd+Enter starts the turn; Ctrl+Enter and Ctrl+X Ctrl+S steer without swallowing unmatched keys",
       %{
         editor_ctx: ctx,
         session: session
       } do
    send_keys_async(ctx, "start")
    send_key_sync(ctx, 13, @cmd)
    assert user_messages(session) == ["start"]
    await_working(ctx)

    send_keys_async(ctx, "first steer")
    send_key_sync(ctx, 13, @ctrl)
    await_prompt(ctx, "")
    assert Session.get_queued_messages(session) == {["first steer"], []}

    send_keys_async(ctx, "ab")
    send_key_sync(ctx, ?x, @ctrl)
    send_keys_sync(ctx, "c")
    assert prompt(ctx) == "abc"
    assert user_messages(session) == ["start"]

    send_key_sync(ctx, ?x, @ctrl)
    send_key_sync(ctx, ?s, @ctrl)
    await_prompt(ctx, "")
    assert Session.get_queued_messages(session) == {["first steer", "abc"], []}
  end

  @tag :input_boundary
  test "Cmd+Enter and Enter add follow-ups rather than steer a working turn" do
    working = input_composer() |> start_working_composer()

    first =
      working
      |> press(["first", {13, @cmd}])
      |> acknowledge_queue(:follow_up, "first", 1, 0)

    assert composer_text(first) == ""

    second =
      first
      |> press(["second", 13])
      |> acknowledge_queue(:follow_up, "second", 2, 1)

    assert composer_text(second) == ""
    assert_no_send(second)
  end

  @tag :rendered
  test "a second Enter on the empty composer interrupts and sends the first queued message, and a row's send now does the same",
       %{editor_ctx: ctx, session: session} do
    send_keys_async(ctx, "start")
    send_key_sync(ctx, 13, @cmd)
    await_working(ctx)

    queue(ctx, "first")
    queue(ctx, "second")
    queue(ctx, "third")
    state = await_queue(ctx, ["first", "second", "third"], [])
    assert Session.get_queued_messages(session) == {[], ["first", "second", "third"]}

    # The composer is empty, so ↩ interrupts the current turn and sends the first queued message immediately.
    send_key_sync(ctx, 13, 0)

    wait_until(ctx, fn _state ->
      Session.get_queued_messages(session) == {[], ["second", "third"]} and
        user_messages(session) == ["start", "first"]
    end)

    await_working(ctx)

    # A row's send now icon names the row it was drawn for, without focusing the queue.
    %{origin: origin, contents: %{pending: pending}} = editor_state(ctx).workspace.agent_ui.queue
    %{identity: identity} = Enum.find(pending, &(&1.preview == "third"))
    {workspace, record} = QueueSurface.control_origin(origin)
    refute QueueSurface.focused?(state.workspace.agent_ui.queue)

    send_gui_action(ctx, {:agent_queue_action, {workspace, record}, :send_now, identity, nil})

    wait_until(ctx, fn state ->
      agent = MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state)

      Session.get_queued_messages(session) == {[], ["second"]} and
        user_messages(session) == ["start", "first", "third"] and
        agent.continue_target == nil and
        agent.runtime.status == :thinking
    end)

    assert %{continue_target: nil} = Session.editor_snapshot(session)
    assert Enum.count(Session.messages(session), &match?({:system, "Stopped", :info}, &1)) == 2

    # Finish the active turn cleanly, clearing the remaining sibling, then verify a normal submit works.
    Session.clear_queues(session)
    Minga.Test.SessionSlowMockProvider.proceed(Session.get_provider(session))

    wait_until(ctx, fn state ->
      agent = MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state)
      agent.runtime.status == :idle and agent.continue_target == nil
    end)

    send_keys_async(ctx, "after send now")
    send_key_sync(ctx, 13, 0)

    wait_until(ctx, fn _state ->
      user_messages(session) == ["start", "first", "third", "after send now"]
    end)
  end

  test "queue keys remove, place and recall one message without sending it", %{
    editor_ctx: ctx,
    session: session
  } do
    send_keys_async(ctx, "start")
    send_key_sync(ctx, 13, @cmd)
    await_working(ctx)

    queue(ctx, "first")
    queue(ctx, "second")
    send_keys_sync(ctx, "<Esc><Esc><SPC>mq")
    state = await_queue(ctx, ["first", "second"], [])
    assert FocusOwner.derive(state).surface == :queue
    assert StatusBarData.from_state(state).common.status.file.name == "*minga-queue*"

    send_keys_sync(ctx, "d<Esc>jdd")
    await_queue(ctx, ["first"], ["second"])
    assert Session.get_queued_messages(session) == {[], ["first"]}

    send_keys_sync(ctx, "p")
    await_queue(ctx, ["first", "second"], [])

    record = Session.session_id(session)
    target = Target.new(record, "admitted-tool-turn", "still-pending")
    approval = Public.new(target, "shell", %{}, Preview.new(:command, "Review", ["pwd"]))
    send(ctx.editor, {:agent_event, session, {:approval_pending, approval}})

    assert %{pending_approval: %{approval: ^approval}} =
             MingaEditor.Shell.Traditional.State.agent(editor_state(ctx).shell_runtime.state)

    send_keys_sync(ctx, "j<CR>")
    await_prompt(ctx, "second")
    state = await_queue(ctx, ["first"], [])

    assert FocusOwner.derive(state).surface == :agent
    assert state.workspace.agent_ui.panel.input_focused
    assert editor_mode(ctx) == :insert
    assert user_messages(session) == ["start"]

    assert %{pending_approval: %{approval: ^approval}} =
             MingaEditor.Shell.Traditional.State.agent(editor_state(ctx).shell_runtime.state)
  end

  @tag :input_boundary
  test "a pending dd never removes the next row if the first row leaves" do
    first = queue_row(1, :follow_up, "first")
    second = queue_row(2, :follow_up, "second")

    state =
      input_queue()
      |> open_input_queue([first, second])
      |> press(["d"])
      |> refresh_input_queue([second], [first])
      |> press(["d"])

    assert state.shell_runtime.state.notice.message ==
             "That queued message changed. Review it before trying again."

    assert QueueSurface.selected(state.workspace.agent_ui.queue) == second
    refute EffectScheduler.active?(state.effect_scheduler, QueueWorkflow)
  end

  @tag :input_boundary
  test "q returns from an empty queue to the transcript and Enter returns to the composer" do
    queue = input_queue() |> open_input_queue([])
    assert FocusOwner.derive(queue).surface == :queue

    transcript = press(queue, ["q"])
    assert FocusOwner.derive(transcript).surface == :agent
    refute transcript.workspace.agent_ui.panel.input_focused

    composer = transcript |> press([" mq"]) |> read_input_queue([], []) |> press([13])
    assert FocusOwner.derive(composer).surface == :agent
    assert composer.workspace.agent_ui.panel.input_focused
  end

  @tag :input_boundary
  test "clicking select on an unfocused queue focuses *minga-queue* and q returns to the composer" do
    first = queue_row(1, :follow_up, "first")
    second = queue_row(2, :follow_up, "second")
    state = input_queue() |> refresh_input_queue([first, second], [])
    refute QueueSurface.focused?(state.workspace.agent_ui.queue)

    focused = click_queue(state, :select, second.identity)
    assert FocusOwner.derive(focused).surface == :queue
    assert QueueSurface.selected(focused.workspace.agent_ui.queue) == second

    returned = press(focused, ["q"])
    assert FocusOwner.derive(returned).surface == :agent
    assert returned.workspace.agent_ui.panel.input_focused
  end

  @tag :input_boundary
  test "a queue click cannot remove a row with a stale conversation or revision" do
    first = queue_row(1, :follow_up, "first")
    second = queue_row(2, :follow_up, "second")
    third = queue_row(3, :follow_up, "third")
    state = input_queue() |> open_input_queue([first, second, third])
    assert QueueSurface.selected(state.workspace.agent_ui.queue) == first

    {workspace, record} = queue_control_origin(state)
    {id, revision} = second.identity

    assert GuiActionHandler.dispatch(
             state,
             {:agent_queue_action, {workspace, record <> "-stale"}, :remove, second.identity, nil}
           ) == state

    assert click_queue(state, :remove, {id, revision + 1}) == state
    refute EffectScheduler.active?(state.effect_scheduler, QueueWorkflow)

    state =
      state
      |> click_queue(:remove, second.identity)
      |> finish_queue_call({:change_queued_input, record, second.identity, :remove}, {:ok, 0})
      |> refresh_input_queue([first, third], [second])

    assert QueueSurface.selected(state.workspace.agent_ui.queue) == first

    assert state.workspace.agent_ui.queue.contents == %{
             pending: [first, third],
             removed: [second]
           }
  end

  @tag :input_boundary
  test "keyboard and pointer put a message back into its empty queue from the other queue" do
    anchor = queue_row(1, :steering, "steer")
    later = queue_row(2, :follow_up, "later")
    state = input_queue() |> open_input_queue([anchor, later])
    record = Conversations.focused_id(state)
    remove = {:change_queued_input, record, later.identity, :remove}

    place =
      {:place_queued_input, record, later.identity, {:removed, {:empty_queue, anchor.identity}}}

    state =
      state
      |> press(["jdd"])
      |> finish_queue_call(remove, {:ok, 0})
      |> refresh_input_queue([anchor], [later])
      |> press(["P"])
      |> finish_queue_call(place, :ok)
      |> refresh_input_queue([anchor, later], [])
      |> press(["jdd"])
      |> finish_queue_call(remove, {:ok, 0})
      |> refresh_input_queue([anchor], [later])

    restored =
      state
      |> click_queue(:paste_after, anchor.identity, later.identity)
      |> finish_queue_call(place, :ok)
      |> refresh_input_queue([anchor, later], [])

    assert restored.workspace.agent_ui.queue.contents == %{pending: [anchor, later], removed: []}
    refute_received {:"$gen_call", _, {:composer_send, _, _, _}}
  end

  @tag :input_boundary
  test "clicking put back with nothing waiting restores only the exact removed message" do
    only = queue_row(1, :follow_up, "only")
    state = input_queue() |> open_input_queue([only])
    {workspace, record} = queue_control_origin(state)

    state =
      state
      |> press(["dd"])
      |> finish_queue_call({:change_queued_input, record, only.identity, :remove}, {:ok, 0})
      |> refresh_input_queue([], [only])

    queue = state.workspace.agent_ui.queue
    assert QueueSurface.selected(queue) == nil
    assert QueueSurface.restorable(queue) == only

    {id, revision} = only.identity

    for stale <- [{id, revision + 1}, {id + 100, revision}] do
      assert click_queue(state, :paste_after, nil, stale) == state
    end

    assert GuiActionHandler.dispatch(
             state,
             {:agent_queue_action, {workspace, "other"}, :paste_after, nil, only.identity}
           ) == state

    refute EffectScheduler.active?(state.effect_scheduler, QueueWorkflow)

    restored =
      state
      |> click_queue(:paste_before, nil, only.identity)
      |> finish_queue_call(
        {:place_queued_input, record, only.identity, {:removed, {:empty_queue, nil}}},
        :ok
      )
      |> refresh_input_queue([only], [])

    assert restored.workspace.agent_ui.queue.contents == %{pending: [only], removed: []}
    assert FocusOwner.derive(restored).surface == :queue
    refute_received {:"$gen_call", _, {:composer_send, _, _, _}}
  end

  test "after a stop, put back before and after restore the exact message and q returns to the unchanged composer",
       %{editor_ctx: ctx, session: session} do
    send_keys_async(ctx, "go")
    send_key_sync(ctx, 13, @cmd)
    await_working(ctx)
    queue(ctx, "first")
    queue(ctx, "second")
    queue(ctx, "third")
    send_keys_async(ctx, "draft")
    send_key_sync(ctx, ?., @cmd)
    assert Session.status(session) == :stopped
    assert editor_state(ctx).workspace.agent_ui.panel.input_focused

    send_keys_sync(ctx, "<Esc><SPC>mq")
    state = await_queue(ctx, ["first", "second", "third"], [])
    assert FocusOwner.derive(state).surface == :queue
    assert QueueSurface.restorable(state.workspace.agent_ui.queue) == nil

    send_keys_sync(ctx, "jdd")

    %{contents: %{removed: [removed]}} =
      queue = await_queue(ctx, ["first", "third"], ["second"]).workspace.agent_ui.queue

    assert QueueSurface.restorable(queue) == removed
    assert %{preview: "third"} = QueueSurface.selected(queue)

    send_keys_sync(ctx, "P")
    state = await_queue(ctx, ["first", "second", "third"], [])
    assert %{preview: "third"} = QueueSurface.selected(state.workspace.agent_ui.queue)

    %{contents: %{pending: [_first, restored, _third]}} = state.workspace.agent_ui.queue
    {id, revision} = removed.identity
    assert restored.identity == {id, revision + 1}

    send_keys_sync(ctx, "kkdd")
    await_queue(ctx, ["second", "third"], ["first"])
    send_keys_sync(ctx, "jp")
    await_queue(ctx, ["second", "third", "first"], [])

    assert Session.get_queued_messages(session) == {[], ["second", "third", "first"]}
    assert Session.status(session) == :stopped
    assert user_messages(session) == ["go"]

    send_keys_sync(ctx, "q")
    state = editor_state(ctx)
    assert FocusOwner.derive(state).surface == :agent
    assert state.workspace.agent_ui.panel.input_focused
    assert prompt(ctx) == "draft"
    assert Session.status(session) == :stopped
  end

  for {label, stop} <- [{"SPC a s", "<Esc><Esc><SPC>as"}, {"Cmd+.", :cmd_period}] do
    @tag :rendered
    test "#{label} stops, keeps the queue and the draft, and the modeline says Minga stopped", %{
      editor_ctx: ctx,
      session: session
    } do
      send_keys_async(ctx, "go")
      send_key_sync(ctx, 13, @cmd)
      await_working(ctx)
      queue(ctx, "later")
      send_keys_async(ctx, "draft")

      case unquote(stop) do
        :cmd_period -> send_key_sync(ctx, ?., @cmd)
        keys -> send_keys_sync(ctx, keys)
      end

      assert Session.status(session) == :stopped
      assert Session.get_queued_messages(session) == {[], ["later"]}
      assert prompt(ctx) == "draft"

      wait_until(ctx, fn _state -> not (modeline(ctx) =~ "working") end,
        message: "expected the modeline to settle quietly once stopped"
      )
    end
  end

  for {input, draft} <- [{:keyboard, ""}, {:click, "not yet"}] do
    @tag rendered: input == :click
    test "Continue via #{input} resumes the interrupted response without sending the draft or queue",
         %{editor_ctx: ctx, session: session} do
      send_keys_async(ctx, "go")
      send_key_sync(ctx, 13, @cmd)
      await_working(ctx)
      queue(ctx, "later")

      assert %{workspace: %{agent_ui: %{queue: %{contents: %{pending: [queued]}}}}} =
               await_queue(ctx, ["later"], [])

      source_content = Minga.Buffer.content(ctx.buffer)
      source_cursor = Minga.Buffer.cursor(ctx.buffer)
      send_keys_async(ctx, unquote(draft))

      %{stop_target: interrupted} = Session.editor_snapshot(session)
      send_key_sync(ctx, ?., @cmd)

      wait_until(
        ctx,
        fn state ->
          agent = MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state)
          agent.continue_target == {session, interrupted}
        end,
        message: "expected the composer to offer Continue for the exact stopped turn"
      )

      assert %{continue_target: ^interrupted} = Session.editor_snapshot(session)
      {record, _request} = interrupted

      case unquote(input) do
        :keyboard ->
          send_keys_sync(ctx, "<Esc><CR>")

        :click ->
          wait_until(ctx, fn _state -> not (modeline(ctx) =~ "working") end,
            message: "expected the modeline to settle quietly before continuing"
          )

          send_gui_action(ctx, {:agent_continue_turn, {record, "another request"}})
          assert Session.status(session) == :stopped
          send_gui_action(ctx, {:agent_continue_turn, interrupted})
      end

      await_working(ctx)
      assert %{stop_target: resumed, continue_target: nil} = Session.editor_snapshot(session)
      assert {^record, _new_request} = resumed
      refute resumed == interrupted
      assert user_messages(session) == ["go"]
      assert Session.get_queued_messages(session) == {[], ["later"]}
      assert prompt(ctx) == unquote(draft)

      assert %{workspace: %{agent_ui: %{queue: %{contents: %{pending: [retained]}}}}} =
               await_queue(ctx, ["later"], [])

      assert retained.identity == queued.identity
      assert Minga.Buffer.content(ctx.buffer) == source_content
      assert Minga.Buffer.cursor(ctx.buffer) == source_cursor

      assert :ok = Session.stop_turn(session, resumed)
      assert {:error, :stale_turn} = Session.continue_stopped(session, interrupted)
      assert Session.status(session) == :stopped
    end
  end

  test "Enter after an MCP history clear sends the draft instead of continuing the cleared turn",
       %{
         editor_ctx: ctx,
         session: session
       } do
    send_keys_async(ctx, "go")
    send_key_sync(ctx, 13, @cmd)
    await_working(ctx)

    %{stop_target: interrupted} = Session.editor_snapshot(session)
    send_key_sync(ctx, ?., @cmd)

    wait_until(ctx, fn state ->
      MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state).continue_target ==
        {session, interrupted}
    end)

    req_id = Session.request_clear_mcp_session(session, Session.session_id(session))
    assert {:reply, :ok} = :gen_server.wait_response(req_id, 5_000)

    # The cleared turn is gone, so the composer must stop offering Continue for it.
    wait_until(
      ctx,
      fn state ->
        agent = MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state)
        agent.continue_target == nil and agent.runtime.status == :idle
      end,
      message: "expected the clear to withdraw the Continue offer"
    )

    assert {:ok, %{status: :idle}} =
             Conversations.fetch(editor_state(ctx), Conversations.focused_id(editor_state(ctx)))

    # The clear republishes the connection, and the mock provider names no model, so name one again.
    configure_model(ctx)
    send_keys_async(ctx, "fresh start")
    send_key_sync(ctx, 13, 0)

    wait_until(ctx, fn _state -> user_messages(session) == ["fresh start"] end,
      observe: [session],
      message: "expected Enter to send the draft as a new prompt"
    )
  end

  for {label, leave, surface} <- [
        {"the conversation's split is closed", "<Esc><Esc><SPC>av", :editor},
        {"SPC a l focused the sessions sidebar", "<Esc><Esc><SPC>al", :sessions_sidebar},
        {"the file's window has the focus", :focus_file, :editor}
      ] do
    test "SPC a s stops the working turn when #{label}", %{editor_ctx: ctx, session: session} do
      send_keys_async(ctx, "go")
      send_key_sync(ctx, 13, @cmd)
      await_working(ctx)

      front = leave_composer(ctx, unquote(leave))
      assert FocusOwner.derive(front).surface == unquote(surface)

      send_keys_async(ctx, "<SPC>as")

      wait_until(ctx, fn _state -> Session.status(session) == :stopped end,
        observe: [session],
        message: "expected SPC a s to stop the turn from a file buffer"
      )

      expected = %{modeline: nil, task: :stopped}

      wait_until(ctx, &(spoken_states(&1, session) == expected),
        message: "expected the file modeline and task row to settle after Stop"
      )

      refute modeline(ctx) =~ "working"
      refute minibuffer(ctx) =~ "no longer active"
    end
  end

  @tag :input_boundary
  test "q in the composer's Normal mode is Vim's; q in chat navigation closes the split" do
    state = input_composer() |> press([27, "qa"])
    assert state.workspace.agent_ui.panel.input_focused
    assert {true, "a"} = Minga.Editing.macro_recording_status(state)
    assert is_binary(Conversations.focused_id(state))

    closed = press(state, ["q", 27, "q"])
    refute closed.workspace.agent_ui.panel.input_focused
    refute Conversations.focused_id(closed)
  end

  defp input_composer(opts \\ []) do
    options = start_supervised!({Options, name: nil})

    for {name, value} <- opts do
      Options.set(options, name, value)
    end

    owner = self()
    session = spawn_link(fn -> composer_peer(owner) end)
    on_exit(fn -> send(session, :stop) end)
    input_composer_state(options, session)
  end

  defp input_composer_state(options, session) do
    selection = ModelSelectionFixture.selection()

    state =
      [keymap_scope: :agent, input_focused: true, panel_visible: true]
      |> ScopedInputHelpers.base_state()
      |> ScopedInputHelpers.mount_conversation(session)

    connection = %ConnectionSnapshot{
      target:
        ConnectionTarget.new(session, Conversations.focused_id(state), selection, make_ref()),
      credential_readiness: :configured,
      model_selection: selection,
      provider_phase: :running,
      operation: :idle,
      problem: nil
    }

    state = %{
      state
      | frontend: %{state.frontend | rendering: :disabled, capabilities: @capabilities},
        interaction: Interaction.new(options_server: options)
    }

    ui = UIState.project_connection(state.workspace.agent_ui, connection)
    Workflow.install_agent_ui(state, ui)
  end

  defp input_queue do
    tasks = start_supervised!(Task.Supervisor)
    scheduler = start_supervised!({EffectScheduler, task_supervisor: tasks})
    :ok = EffectScheduler.attach(scheduler, self())
    options = start_supervised!({Options, name: nil})
    state = input_composer_state(options, self())
    ui = state.workspace.agent_ui
    ui = UIState.project_connection(ui, %{ui.connection | persistent_drafts?: true})

    state
    |> Map.put(:effect_scheduler, scheduler)
    |> Workflow.install_agent_ui(ui)
    |> load_input_draft()
  end

  defp queue_row(id, kind, text) do
    %QueuedInputSummary{identity: {id, 1}, kind: kind, preview: text, attachment_count: 0}
  end

  defp open_input_queue(state, pending),
    do: state |> press([27, 27, " mq"]) |> read_input_queue(pending, [])

  defp refresh_input_queue(state, pending, removed),
    do: state |> QueueWorkflow.refresh(self()) |> read_input_queue(pending, removed)

  defp read_input_queue(state, pending, removed) do
    record = Conversations.focused_id(state)

    finish_queue_call(
      state,
      {:queue_contents, record},
      {:ok, %{pending: pending, removed: removed}}
    )
  end

  defp finish_queue_call(state, request, reply) do
    assert_receive {:"$gen_call", from, ^request}
    GenServer.reply(from, reply)
    CommandStateHelpers.settle_effects(state, QueueWorkflow)
  end

  defp queue_control_origin(state),
    do: QueueSurface.control_origin(state.workspace.agent_ui.queue.origin)

  defp click_queue(state, action, row, source \\ nil) do
    GuiActionHandler.dispatch(
      state,
      {:agent_queue_action, queue_control_origin(state), action, row, source}
    )
  end

  defp press(state, keys) do
    Enum.reduce(keys, state, fn
      {cp, mods}, acc ->
        Router.dispatch(acc, cp, mods)

      text, acc when is_binary(text) ->
        Enum.reduce(String.to_charlist(text), acc, &Router.dispatch(&2, &1, 0))

      cp, acc ->
        Router.dispatch(acc, cp, 0)
    end)
  end

  defp seed_prompt_history(state, text) do
    Workflow.install_agent_ui(state, UIState.remember_prompt(state.workspace.agent_ui, text))
  end

  defp composer_text(state), do: PromptBuffer.input_text(state.workspace.agent_ui)

  defp start_working_composer(state) do
    session = Conversations.session(state)
    record = Conversations.focused_id(state)

    started =
      state
      |> press(["start", {13, @cmd}])
      |> acknowledge_send(:prompt, "start", {:sent, {record, "turn", 1}})

    assert {:noreply, working} =
             MingaEditor.handle_info(
               {:agent_event, session, {:status_changed, :thinking}},
               load_input_draft(started)
             )

    working
  end

  defp load_input_draft(state) do
    ui = state.workspace.agent_ui
    buffer = ui.panel.prompt_buffer
    marker = Buffer.inspection_marker(buffer)

    save =
      {Conversations.session(state), Conversations.focused_id(state)}
      |> DraftSave.loading(buffer, make_ref(), marker)
      |> DraftSave.loaded(0, marker, nil)

    Workflow.install_agent_ui(state, UIState.project_draft_save(ui, save))
  end

  defp acknowledge_queue(state, kind, text, sequence, revision) do
    session = Conversations.session(state)
    record = Conversations.focused_id(state)

    assert_receive {:queue_requested, ^session, ^record, {^record, _ref} = correlation,
                    {:queue, {^record, "turn", ^sequence}, ^kind, {^revision, token, [], ^text},
                     ^text}}

    receipt = {sequence, token, kind, revision + 1}
    message = {:composer_draft_result, session, record, correlation, {:ok, receipt}}
    assert {:noreply, next} = MingaEditor.handle_info(message, state)
    assert_receive {:queue_confirmed, ^session, ^record, ^receipt}
    next
  end

  defp acknowledge_send(state, kind, text, answer) do
    session = Conversations.session(state)
    assert_receive {:composer_send, ^session, from, ^kind, ^text, ^text}
    send(session, {:reply, from, answer})
    TurnRequestDriver.settle(state)
  end

  defp assert_no_send(state) do
    session = Conversations.session(state)
    fence = make_ref()
    send(session, {:fence, fence})
    assert_receive {:fenced, ^fence}
    refute_received {:composer_send, ^session, _, _, _, _}
    refute_received {:queue_requested, ^session, _, _, _}
    refute_received {:recalled_queue, ^session, _, _, _, _, _}
  end

  defp composer_peer(owner) do
    receive do
      {:"$gen_call", from, {:composer_send, kind, content, authored}} ->
        send(owner, {:composer_send, self(), from, kind, content, authored})
        composer_peer(owner)

      {:"$gen_call", from, {:queue_recalled, target, kind, content, authored}} ->
        send(owner, {:recalled_queue, self(), from, target, kind, content, authored})
        composer_peer(owner)

      {:reply, from, answer} ->
        GenServer.reply(from, answer)
        composer_peer(owner)

      {:"$gen_cast", {:composer_draft, ^owner, record, correlation, {:queue, _, _, _, _} = op}} ->
        send(owner, {:queue_requested, self(), record, correlation, op})
        composer_peer(owner)

      {:"$gen_cast", {:confirm_queue_receipt, ^owner, record, receipt}} ->
        send(owner, {:queue_confirmed, self(), record, receipt})
        composer_peer(owner)

      {:fence, ref} ->
        send(owner, {:fenced, ref})
        composer_peer(owner)

      :stop ->
        :ok
    end
  end

  defp await_session(ctx) do
    state =
      wait_until(
        ctx,
        fn state ->
          session = Conversations.session(state)

          # The composer sends through its saved draft, so wait for that draft to load too.
          is_pid(session) and
            match?(
              %{
                connection: %{provider_phase: :running, target: %{session: ^session}},
                draft_save: %{target: {^session, _}, request: {:ready, _, _}}
              },
              state.workspace.agent_ui
            )
        end,
        message: "expected SPC a v to attach a running session with its draft loaded"
      )

    Conversations.session(state)
  end

  # A saved conversation queues through its durable draft, so the composer
  # clears once the Session confirms the queued input. The key is pressed right
  # after typing, as a fast typist does (#4260).
  defp queue(ctx, text) do
    send_keys_async(ctx, text)
    send_key_sync(ctx, 13, 0)
    await_prompt(ctx, "")
  end

  # A recalled or reloaded draft gets a new composer buffer, and the editor stops the old one after it installs the
  # new one. A poll that read the editor state just before that swap can find its buffer already stopped, so it
  # counts as not yet and the next poll reads the replacement.
  defp await_prompt(ctx, expected) do
    wait_until(ctx, fn state -> polled_prompt(state) == expected end,
      message: "expected the composer to read #{inspect(expected)}"
    )
  end

  defp await_queue(ctx, pending, removed) do
    scheduler = editor_state(ctx).effect_scheduler

    wait_until(
      ctx,
      fn state ->
        case state.workspace.agent_ui.queue do
          %QueueSurface{contents: %{pending: shown_pending, removed: shown_removed}} ->
            Enum.map(shown_pending, & &1.preview) == pending and
              Enum.map(shown_removed, & &1.preview) == removed and
              not EffectScheduler.active?(scheduler, QueueWorkflow)

          %QueueSurface{} ->
            false
        end
      end,
      observe: if(is_pid(scheduler), do: [scheduler], else: []),
      message: "expected the displayed queue and removed rows to match"
    )
  end

  defp await_working(ctx) do
    wait_until(
      ctx,
      fn state ->
        agent = MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state)

        # Queue and Stop act on the turn the composer shows, so wait for its targets too.
        agent.runtime.status in [:thinking, :tool_executing] and agent.queue_target != nil and
          agent.stop_target != nil
      end,
      message: fn -> not_working_report(ctx) end
    )
  end

  # What the editor and Session held when the wait gave up: which fact never arrived,
  # and whether the Session refused the request.
  defp not_working_report(ctx) do
    state = editor_state(ctx)
    agent = MingaEditor.Shell.Traditional.State.agent(state.shell_runtime.state)
    session = MingaEditor.State.Conversations.session(state)

    snapshot =
      case session do
        pid when is_pid(pid) ->
          session_snapshot(pid)

        nil ->
          nil
      end

    notices =
      ctx
      |> message_store_entries()
      |> Enum.take(-5)

    """
    expected Minga to be working
      status: #{inspect(agent.runtime.status)}
      queue_target: #{inspect(agent.queue_target)}
      stop_target: #{inspect(agent.stop_target)}
      continue_target: #{inspect(agent.continue_target)}
      pending turn requests: #{inspect(Map.values(state.agent_connection.turn_requests))}
      notice: #{inspect(notice_message(ctx))}
      latest messages: #{inspect(notices)}
      session snapshot: #{inspect(snapshot)}
    """
  end

  # The report must still print when the Session has already exited.
  defp session_snapshot(session) do
    session
    |> Session.editor_snapshot()
    |> Map.take([:status, :display_status, :error, :stop_target, :continue_target, :queue_target])
  catch
    :exit, reason -> {:session_exited, reason}
  end

  # The mock provider reports no model selection, so the panel would block sends as
  # "No model configured"; name a configured model the way a picked model does.
  defp configure_model(%{editor: editor}) do
    Call.replace_state(editor, fn state ->
      ui = MingaEditor.Agent.UIState.set_model_name(state.workspace.agent_ui, "openai:test-model")
      MingaEditor.Shell.Traditional.Workflow.install_agent_ui(state, ui)
    end)

    :ok
  end

  defp leave_composer(ctx, :focus_file) do
    Call.replace_state(ctx.editor, fn state ->
      assert {window, _} = Windows.find_by_buffer(state.workspace.windows, ctx.buffer)
      WindowFocus.focus(state, window)
    end)
  end

  defp leave_composer(ctx, keys), do: send_keys_sync(ctx, keys)

  # The state each surface speaks for `session`'s conversation, in the design tokens' words.
  defp spoken_states(state, session) do
    {:ok, task} = Tasks.fetch(state.agent_connection.tasks, session)
    data = state |> StatusBarData.from_state() |> StatusBarData.to_modeline_data()
    %{left: left, right: right} = Modeline.gui_segments(data, state.appearance.theme)
    minga = Enum.find(left ++ right, &(&1.id == :minga))

    %{
      modeline: minga && minga.state,
      task: Tasks.Entry.state(task)
    }
  end

  defp prompt(ctx),
    do: MingaEditor.Agent.PromptBuffer.input_text(editor_state(ctx).workspace.agent_ui)

  defp polled_prompt(state) do
    MingaEditor.Agent.PromptBuffer.input_text(state.workspace.agent_ui)
  catch
    :exit, {reason, {GenServer, :call, _}} when reason in [:noproc, :normal] -> :replaced
  end

  defp user_messages(session) do
    for {:user, text} <- Session.messages(session), do: text
  end
end
