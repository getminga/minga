defmodule MingaEditor.Journeys.QueueDuringDraftSaveTest do
  @moduledoc """
  Queueing right after typing is never refused because the composer's own autosave is still answering (#4260): the queue waits for the save and then runs.

  The test holds the Editor while the autosave timer and the queue key arrive, so the key always lands while the save is in flight, the way a fast typist's does.
  """

  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Buffer
  alias Minga.Config.Options
  alias Minga.Test.Call
  alias Minga.Test.HandledObserver
  alias MingaAgent.Session
  alias MingaEditor.Agent.DraftSave
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.Shell.Traditional.Workflow
  alias MingaEditor.State.Conversations

  @moduletag :tmp_dir
  @capabilities %Capabilities{frontend_type: :native_gui, semantic_ui: true}
  @ctrl 0x02
  @cmd 0x08

  setup %{tmp_dir: dir} do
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
        agent_provider_module: Minga.Test.SessionSlowMockProvider,
        agent_arrival_budget_ms: 4_000
      )

    send_keys_sync(ctx, "<SPC>av")
    session = await_session(ctx)
    Minga.Test.AgentWorkflowDriver.focus_prompt(ctx)
    configure_model(ctx)
    %{editor_ctx: ctx, session: session}
  end

  # {what the key does, the key, the queue the text lands in}
  for {kind, mods, expected} <- [
        {"a steer (⌃↩)", @ctrl, {["later"], []}},
        {"a follow-up (↩)", 0, {[], ["later"]}}
      ] do
    @mods mods
    @expected expected

    test "#{kind} pressed while the draft's autosave is in flight is queued, not refused", %{
      editor_ctx: ctx,
      session: session
    } do
      press_during_autosave(ctx, session, @mods)
      assert Session.get_queued_messages(session) == @expected
      refute minibuffer(ctx) =~ "Wait for the saved composer"
    end
  end

  test "the queued item keeps the text from the press, and the composer keeps what was typed after it",
       %{
         editor_ctx: ctx,
         session: session
       } do
    press_during_autosave(ctx, session, 0, " still")

    assert Session.get_queued_messages(session) == {[], ["later"]}
    {_session, record} = draft_save(ctx).target
    assert {:ok, [%{preview: "later"}]} = Session.queued_input_summaries(session, record)
    # The pressed text leaves the composer; what was typed after the press stays.
    assert prompt(ctx) == " still"
  end

  describe "a press made while the saved draft is still loading" do
    test "a send waits for the load and sends the text from the press", %{
      editor_ctx: ctx,
      session: session
    } do
      load = begin_load(ctx)
      send_keys_sync(ctx, "hello")
      send_key_sync(ctx, 13, @cmd)

      assert [{:send, _kind, "hello", {"hello", "hello", _marker}}] = draft_save(ctx).held_presses
      refute minibuffer(ctx) =~ "Wait for the saved composer"

      answer_load(ctx, load, :ok)

      wait_until(ctx, fn _state -> prompt(ctx) == "" end,
        message: "expected the held send to be delivered once the draft loaded"
      )

      assert {:user, "hello"} in Session.messages(session)
    end

    test "a queue pressed during a turn waits for the load and queues the text from the press", %{
      editor_ctx: ctx,
      session: session
    } do
      :ok = Session.send_prompt(session, "start")
      await_working(ctx)
      load = begin_load(ctx)
      send_keys_sync(ctx, "later")
      send_key_sync(ctx, 13, 0)

      assert [{:queue, _target, :follow_up, "later", {"later", "later", _marker}}] =
               draft_save(ctx).held_presses

      answer_load(ctx, load, :ok)

      wait_until(ctx, fn _state -> Session.get_queued_messages(session) == {[], ["later"]} end,
        observe: [session],
        message: "expected the held follow-up to be queued once the draft loaded"
      )

      refute minibuffer(ctx) =~ "Wait for the saved composer"
    end

    test "a held send takes only the text it pressed; text typed after the press stays", %{
      editor_ctx: ctx,
      session: session
    } do
      load = begin_load(ctx)
      send_keys_sync(ctx, "hello")
      send_key_sync(ctx, 13, @cmd)
      send_keys_sync(ctx, " more")
      answer_load(ctx, load, :ok)

      wait_until(ctx, fn _state -> {:user, "hello"} in Session.messages(session) end,
        observe: [session],
        message: "expected the held send to go with the text it pressed"
      )

      assert prompt(ctx) == " more"
      refute {:user, "hello more"} in Session.messages(session)
    end

    test "a held send whose pressed text was edited is not sent, and nothing is lost", %{
      editor_ctx: ctx,
      session: session
    } do
      load = begin_load(ctx)
      send_keys_sync(ctx, "hello")
      send_key_sync(ctx, 13, @cmd)
      send_keys_sync(ctx, "<BS>p")
      answer_load(ctx, load, :ok)

      assert prompt(ctx) == "hellp"

      assert minibuffer(ctx) ==
               "Not sent: the message changed after you pressed send. Press send again."

      refute {:user, "hello"} in Session.messages(session)
    end

    test "a held send still goes when only the cursor moved after the press", %{
      editor_ctx: ctx,
      session: session
    } do
      load = begin_load(ctx)
      send_keys_sync(ctx, "hello")
      send_key_sync(ctx, 13, @cmd)
      send_keys_sync(ctx, "<Esc>0")
      answer_load(ctx, load, :ok)

      wait_until(ctx, fn _state -> {:user, "hello"} in Session.messages(session) end,
        observe: [session],
        message: "expected the held send to go after a cursor move"
      )
    end

    test "a held send already sent by a second press is not sent again", %{
      editor_ctx: ctx,
      session: session
    } do
      load = begin_load(ctx)
      send_keys_sync(ctx, "hello")
      send_key_sync(ctx, 13, @cmd)

      # The load answers and a second press lands before the held send is delivered.
      :ok = :sys.suspend(ctx.editor)
      %{owner: owner, ref: ref, revision: revision, target: {session_pid, id}} = load

      send(
        ctx.editor,
        {:composer_draft_result, session_pid, id, {owner, ref}, {:ok, revision, nil}}
      )

      send(ctx.editor, {:minga_input, {:key_press, 13, @cmd}})
      :ok = :sys.resume(ctx.editor)
      Call.state(ctx.editor)
      Call.state(ctx.editor)

      # The send is answered in the Editor's mailbox; reading the Session first lets its answer land.
      assert Enum.count(Session.messages(session), &(&1 == {:user, "hello"})) == 1
      assert prompt(ctx) == ""
    end

    test "if the load fails, the typed text stays and one line says why", %{editor_ctx: ctx} do
      load = begin_load(ctx)
      send_keys_sync(ctx, "hello")
      send_key_sync(ctx, 13, @cmd)
      answer_load(ctx, load, {:error, :stale_target})

      assert draft_save(ctx).held_presses == []
      assert prompt(ctx) == "hello"

      assert minibuffer(ctx) ==
               "Draft not saved or restored, so the message was not sent. It is still in the composer."
    end
  end

  # Re-issues the saved draft's read the way opening a conversation does, so the
  # test decides when it answers. The Session's draft is unchanged, so the answer
  # repeats the revision it already holds.
  describe "clicking the queued-message pencil while a draft write is in flight" do
    test "clicking while a draft autosave is in flight holds and then recalls the message",
         %{editor_ctx: ctx, session: session} do
      :ok = Session.send_prompt(session, "start")
      await_working(ctx)
      {_session, record} = draft_save(ctx).target

      # Queue a first message and confirm it is displayed in the queue surface.
      send_keys_sync(ctx, "queued one")
      send_key_sync(ctx, 13, 0)

      wait_until(
        ctx,
        fn state ->
          match?(
            %{contents: %{pending: [_ | _]}},
            state.workspace.agent_ui.queue
          )
        end,
        observe: [session],
        message: "expected the queued message to appear in the queue surface"
      )

      [%{identity: identity}] = elem(Session.queued_input_summaries(session, record), 1)

      # Type unrelated draft text, start an autosave, and click the pencil while it is in flight.
      send_keys_sync(ctx, "unrelated draft")
      start_autosave_while_held(ctx, owner(ctx))

      target = MingaEditor.Agent.QueueSurface.control_origin({owner(ctx), session, record})

      send(
        ctx.editor,
        {:minga_input, {:gui_action, {:agent_queue_action, target, :edit, identity, nil}}}
      )

      :ok = :sys.resume(ctx.editor)

      wait_until(
        ctx,
        fn _state ->
          Session.get_queued_messages(session) == {[], []} and
            prompt(ctx) =~ "queued one" and
            prompt(ctx) =~ "unrelated draft"
        end,
        observe: [session],
        message:
          "expected the held pencil recall to restore the queued message alongside the draft"
      )

      refute minibuffer(ctx) =~ "Wait for the composer draft"
    end

    test "clicking immediately while a second queue write is in flight holds and then recalls the message",
         %{editor_ctx: ctx, session: session} do
      :ok = Session.send_prompt(session, "start")
      await_working(ctx)
      {_session, record} = draft_save(ctx).target

      send_keys_sync(ctx, "queued one")
      send_key_sync(ctx, 13, 0)

      wait_until(
        ctx,
        fn state ->
          match?(%{contents: %{pending: [_ | _]}}, state.workspace.agent_ui.queue)
        end,
        observe: [session],
        message: "expected the first queued message to appear in the queue surface"
      )

      [%{identity: identity}] = elem(Session.queued_input_summaries(session, record), 1)

      send_keys_sync(ctx, "queued two")
      target = MingaEditor.Agent.QueueSurface.control_origin({owner(ctx), session, record})

      # Hold the Editor so queueing the second message and clicking the first message's pencil
      # both arrive before the Session answers the queue request.
      :ok = :sys.suspend(ctx.editor)
      send(ctx.editor, {:minga_input, {:key_press, 13, 0}})

      send(
        ctx.editor,
        {:minga_input, {:gui_action, {:agent_queue_action, target, :edit, identity, nil}}}
      )

      :ok = :sys.resume(ctx.editor)

      wait_until(
        ctx,
        fn _state ->
          Session.get_queued_messages(session) == {[], ["queued two"]} and
            prompt(ctx) =~ "queued one"
        end,
        observe: [session],
        message:
          "expected the pencil click behind a queue write to recall only the selected message"
      )

      refute minibuffer(ctx) =~ "Wait for the composer draft"
    end

    test "clicking the pencil on a collapsed queue reports when the message already left the queue",
         %{editor_ctx: ctx, session: session} do
      :ok = Session.send_prompt(session, "start")
      await_working(ctx)
      {_session, record} = draft_save(ctx).target

      send_keys_sync(ctx, "queued one")
      send_key_sync(ctx, 13, 0)

      wait_until(
        ctx,
        fn state ->
          match?(%{contents: %{pending: [_ | _]}}, state.workspace.agent_ui.queue)
        end,
        observe: [session],
        message: "expected the queued message to appear in the queue surface"
      )

      [%{identity: identity}] = elem(Session.queued_input_summaries(session, record), 1)

      # Remove the message from the Session behind the UI's back so the collapsed pencil click races it.
      {:ok, _} = Session.change_queued_input(session, record, identity, :remove)

      target = MingaEditor.Agent.QueueSurface.control_origin({owner(ctx), session, record})

      Call.replace_state(ctx.editor, fn state ->
        MingaEditor.Agent.QueueWorkflow.click(state, target, :edit, identity, nil)
      end)

      wait_until(
        ctx,
        fn _state -> minibuffer(ctx) == "That message already left the queue." end,
        observe: [session],
        message: "expected a collapsed pencil click on a gone message to say it already left"
      )
    end
  end

  defp begin_load(ctx) do
    owner = owner(ctx)
    ref = make_ref()
    %{target: target, buffer: buffer, request: {:ready, revision, _}} = draft_save(ctx)

    Call.replace_state(ctx.editor, fn state ->
      ui = state.workspace.agent_ui
      loading = DraftSave.loading(target, buffer, ref, Buffer.inspection_marker(buffer))
      Workflow.install_agent_ui(state, UIState.project_draft_save(ui, loading))
    end)

    %{owner: owner, ref: ref, revision: revision, target: target}
  end

  defp answer_load(
         ctx,
         %{owner: owner, ref: ref, revision: revision, target: {session, id}},
         :ok
       ),
       do:
         send_result(
           ctx,
           {:composer_draft_result, session, id, {owner, ref}, {:ok, revision, nil}}
         )

  defp answer_load(ctx, %{owner: owner, ref: ref, target: {session, id}}, error),
    do: send_result(ctx, {:composer_draft_result, session, id, {owner, ref}, error})

  defp send_result(ctx, message) do
    send(ctx.editor, message)
    Call.state(ctx.editor)
    :ok
  end

  defp press_during_autosave(ctx, session, mods, typed_after \\ "") do
    :ok = Session.send_prompt(session, "start")
    await_working(ctx)

    owner = owner(ctx)
    send_keys_sync(ctx, "later")

    # Hold the Editor, start its autosave, and press the key behind it: the key is
    # handled after the save is sent and before the Session's answer can arrive.
    start_autosave_while_held(ctx, owner)
    send(ctx.editor, {:minga_input, {:key_press, 13, mods}})

    for <<char::utf8 <- typed_after>>,
      do: send(ctx.editor, {:minga_input, {:key_press, char, 0}})

    :ok = :sys.resume(ctx.editor)

    wait_until(ctx, fn _state -> Session.get_queued_messages(session) != {[], []} end,
      observe: [session],
      message: "expected the held input to be queued once the save answered"
    )
  end

  # Holds the Editor with its composer draft ready and newer than its saved marker, and queues the save's due message
  # behind anything already in its mailbox. While the Editor is suspended its state cannot change, so the check and the
  # arming below see one state. A known timer token takes the empty timer slot; if typing already armed a real timer,
  # its token is used instead, and whichever due message comes first starts the save while the other is stale. A save
  # still in flight is waited out on the Editor's handled messages, and once it answers no edit is left to arm another.
  defp start_autosave_while_held(ctx, owner) do
    :ok = :sys.suspend(ctx.editor)
    %{workspace: %{agent_ui: %{draft_save: save}}} = Call.state(ctx.editor)

    case save do
      %{request: {:ready, _, saved}, buffer: buffer} when is_pid(buffer) ->
        # A net-unchanged edit, made on the composer's buffer directly, leaves it newer than the saved marker.
        if Buffer.inspection_marker(buffer) == saved do
          :ok = Buffer.insert_text(buffer, "x")
          :ok = Buffer.delete_before(buffer)
        end

        send(ctx.editor, {:composer_draft_due, owner, arm_known_timer(ctx.editor)})

      _settling ->
        :ok = :sys.resume(ctx.editor)

        HandledObserver.await(
          ctx.editor,
          &match?({:ready, _, _}, &1.workspace.agent_ui.draft_save.request)
        )

        start_autosave_while_held(ctx, owner)
    end
  end

  defp arm_known_timer(editor) do
    token = make_ref()

    %{workspace: %{agent_ui: %{draft_save: %{timer: timer}}}} =
      Call.replace_state(editor, fn state ->
        ui = state.workspace.agent_ui

        case DraftSave.schedule(ui.draft_save, token) do
          {:ok, armed} -> Workflow.install_agent_ui(state, UIState.project_draft_save(ui, armed))
          :pending -> state
        end
      end)

    timer
  end

  defp await_session(ctx) do
    state =
      wait_until(
        ctx,
        fn state ->
          session = MingaEditor.State.Conversations.session(state)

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

    MingaEditor.State.Conversations.session(state)
  end

  defp await_working(ctx) do
    wait_until(
      ctx,
      fn state ->
        agent = TraditionalState.agent(state.shell_runtime.state)

        agent.runtime.status in [:thinking, :tool_executing] and agent.queue_target != nil and
          match?(%{request: {:ready, _, _}}, state.workspace.agent_ui.draft_save)
      end,
      message: "expected Minga to be working with a saved composer"
    )
  end

  defp configure_model(%{editor: editor}) do
    Call.replace_state(editor, fn state ->
      ui = UIState.set_model_name(state.workspace.agent_ui, "openai:test-model")
      Workflow.install_agent_ui(state, ui)
    end)

    :ok
  end

  defp draft_save(ctx), do: editor_state(ctx).workspace.agent_ui.draft_save

  defp owner(ctx), do: ctx |> editor_state() |> Conversations.focused_id()

  defp prompt(ctx),
    do: MingaEditor.Agent.PromptBuffer.input_text(editor_state(ctx).workspace.agent_ui)
end
