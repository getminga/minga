defmodule MingaAgent.SessionQueueTest do
  use Minga.Test.SessionCase, async: true

  alias MingaAgent.DraftSnapshot
  alias MingaAgent.Session.Continuation
  alias MingaAgent.Session.TurnExecution
  alias MingaAgent.SessionStore
  alias MingaAgent.TurnUsage
  alias Minga.Test.SessionSlowMockProvider
  alias ReqLLM.Message.ContentPart

  @moduletag share_session_artifacts: true

  setup do: %{tmp_dir: Minga.Test.TempDir.create!()}

  defmodule RejectingFollowUp do
    alias Minga.Test.ProviderRequest
    alias Minga.Test.SessionSlowMockProvider

    defdelegate start_link(opts), to: SessionSlowMockProvider
    defdelegate abort(pid, request_id), to: SessionSlowMockProvider
    defdelegate new_session(pid), to: SessionSlowMockProvider
    defdelegate get_state(pid), to: SessionSlowMockProvider
    defdelegate set_model(pid, model), to: SessionSlowMockProvider

    @spec send_prompt(pid(), MingaAgent.Session.Request.t()) ::
            :ok | {:error, :cost_limit_reached}
    def send_prompt(pid, request) do
      case ProviderRequest.text(request) do
        "second" -> {:error, :cost_limit_reached}
        _ -> SessionSlowMockProvider.send_prompt(pid, request)
      end
    end
  end

  defmodule RejectingContinueFollowUp do
    alias Minga.Test.ProviderRequest
    alias Minga.Test.SessionSlowMockProvider

    defdelegate start_link(opts), to: SessionSlowMockProvider
    defdelegate continue(pid, request), to: SessionSlowMockProvider
    defdelegate abort(pid, request_id), to: SessionSlowMockProvider
    defdelegate new_session(pid), to: SessionSlowMockProvider
    defdelegate get_state(pid), to: SessionSlowMockProvider
    defdelegate set_model(pid, model), to: SessionSlowMockProvider

    @spec send_prompt(pid(), MingaAgent.Session.Request.t()) ::
            :ok | {:error, :cost_limit_reached}
    def send_prompt(pid, request) do
      case ProviderRequest.text(request) do
        "second" -> {:error, :cost_limit_reached}
        _ -> SessionSlowMockProvider.send_prompt(pid, request)
      end
    end
  end

  describe "combine_queue_entries_to_text/1" do
    test "formats string and content-part queues" do
      text_parts = [
        %ReqLLM.Message.ContentPart{type: :text, text: "hello "},
        %ReqLLM.Message.ContentPart{type: :image, text: nil},
        %ReqLLM.Message.ContentPart{type: :text, text: "world"}
      ]

      cases = [
        {[], ""},
        {["hello"], "hello"},
        {["first", "second", "third"], "first\n\nsecond\n\nthird"},
        {[text_parts], "hello world"},
        {["string entry", [%ReqLLM.Message.ContentPart{type: :text, text: "part text"}]],
         "string entry\n\npart text"}
      ]

      for {entries, expected} <- cases do
        assert Session.combine_queue_entries_to_text(entries) == expected
      end
    end
  end

  describe "message queuing during streaming" do
    test "queues steering and follow-up messages during streaming and broadcasts each enqueue" do
      session = start_slow_turn()

      assert {:queued, :steering} = Session.send_prompt(session, "steer 1")
      assert_receive {:agent_event, _, {:prompt_queued, "steer 1", :steering}}

      assert {:queued, :steering} = Session.send_prompt(session, "steer 2")
      assert_receive {:agent_event, _, {:prompt_queued, "steer 2", :steering}}

      assert {:queued, :follow_up} = Session.queue_follow_up(session, "follow")
      assert_receive {:agent_event, _, {:prompt_queued, "follow", :follow_up}}

      assert Session.get_queued_messages(session) == {["steer 1", "steer 2"], ["follow"]}

      Session.clear_queues(session)
      finish_slow_turn(session)
    end

    test "recall, clear, and new_session empty queued messages" do
      recalled = start_slow_turn()
      Session.send_prompt(recalled, "steer")
      Session.queue_follow_up(recalled, "follow")
      assert Session.recall_queues(recalled) == {["steer"], ["follow"]}
      assert Session.get_queued_messages(recalled) == {[], []}
      finish_slow_turn(recalled)

      cleared = start_slow_turn()
      Session.send_prompt(cleared, "steer")
      Session.queue_follow_up(cleared, "follow")
      assert :ok = Session.clear_queues(cleared)
      assert Session.get_queued_messages(cleared) == {[], []}
      finish_slow_turn(cleared)

      reset = start_slow_turn()
      Session.send_prompt(reset, "steer")
      Session.queue_follow_up(reset, "follow")
      assert :ok = Session.new_session(reset)
      assert Session.get_queued_messages(reset) == {[], []}
    end

    test "queue_follow_up when idle sends immediately like send_prompt" do
      session = start_subscribed_session(Minga.Test.SessionSlowMockProvider)

      assert :ok = Session.queue_follow_up(session, "immediate follow-up")
      assert_receive {:agent_event, _, :messages_changed}
      assert_receive {:agent_event, _, {:status_changed, :thinking}}
      assert Enum.any?(Session.messages(session), &match?({:user, "immediate follow-up"}, &1))

      finish_slow_turn(session)
    end
  end

  describe "follow-up auto-send at AgentEnd" do
    test "a queued turn that cannot start reports an error" do
      session = start_test_session(provider: RejectingFollowUp)

      Session.subscribe(session)
      assert :ok = Session.send_prompt(session, "first")
      assert_receive {:agent_event, ^session, {:text_delta, "first"}}
      assert {:queued, :follow_up} = Session.queue_follow_up(session, "second")

      Minga.Test.SessionSlowMockProvider.proceed(Session.get_provider(session))
      assert_receive {:agent_event, ^session, {:error, message}}
      assert message =~ "Could not start the queued turn"
    end

    test "queued single-message follow-ups are auto-sent when the agent finishes" do
      cases = [
        {:follow_up, "now follow up",
         fn session, text -> Session.queue_follow_up(session, text) end},
        {:steering, "steering msg", fn session, text -> Session.send_prompt(session, text) end}
      ]

      for {kind, text, enqueue} <- cases do
        session = start_slow_turn()
        assert {:queued, ^kind} = enqueue.(session, text)
        refute_received {:agent_event, ^session, :queues_recalled}

        Minga.Test.SessionSlowMockProvider.proceed(Session.get_provider(session))
        assert_receive {:agent_event, _, {:status_changed, :thinking}}
        assert Enum.any?(Session.messages(session), &match?({:user, ^text}, &1))
        assert Session.get_queued_messages(session) == {[], []}

        # The queue left with the next turn: whoever shows the queue is told it changed.
        assert_receive {:agent_event, ^session, :queues_recalled}

        finish_slow_turn(session)
      end
    end

    test "no queued messages means normal idle transition" do
      session = start_slow_turn("simple")
      finish_slow_turn(session)
    end

    test "mixed steering and follow-up messages are combined at AgentEnd" do
      session = start_slow_turn()

      assert {:queued, :steering} = Session.send_prompt(session, "steer this")
      assert {:queued, :follow_up} = Session.queue_follow_up(session, "and follow up")

      Minga.Test.SessionSlowMockProvider.proceed(Session.get_provider(session))
      assert_receive {:agent_event, _, {:status_changed, :thinking}}
      assert Session.get_queued_messages(session) == {[], []}

      messages = Session.messages(session)

      assert Enum.any?(messages, fn
               {:user, text} ->
                 String.contains?(text, "steer this") and String.contains?(text, "and follow up")

               _ ->
                 false
             end)

      finish_slow_turn(session)
    end

    test "a killed persistent Session restores both acknowledged inputs without running either",
         %{tmp_dir: dir} do
      opts = [provider: SessionSlowMockProvider, persist?: true, session_store_dir: dir]
      session = start_test_session(opts)
      Session.subscribe(session)
      assert :ok = Session.send_prompt(session, "Active request")
      assert_receive {:agent_event, ^session, {:status_changed, :thinking}}

      assert {:queued, :steering} = Session.send_prompt(session, "Steer after the tool")
      assert {:queued, :follow_up} = Session.queue_follow_up(session, "Follow after the turn")
      id = Session.session_id(session)
      monitor = Process.monitor(session)
      Process.exit(session, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^session, :killed}

      recovered = start_test_session(opts)
      assert :ok = Session.load_session(recovered, id)

      assert Session.get_queued_messages(recovered) ==
               {["Steer after the tool"], ["Follow after the turn"]}

      refute Enum.any?(Session.messages(recovered), fn message ->
               message in [{:user, "Steer after the tool"}, {:user, "Follow after the turn"}]
             end)
    end

    test "retry after a Session crash returns the original saved queue receipt without touching the newer draft",
         %{tmp_dir: dir} do
      opts = [provider: SessionSlowMockProvider, persist?: true, session_store_dir: dir]
      session = start_test_session(opts)
      Session.subscribe(session)
      assert :ok = Session.send_prompt(session, "First request")
      assert_receive {:agent_event, ^session, {:status_changed, :thinking}}
      id = Session.session_id(session)

      assert {:ok, {^id, request_id, 1} = target} = Session.queue_target(session, id)
      assert_receive {:agent_event, ^session, {:queue_target_changed, ^target}}
      assert %{queue_target: ^target} = Session.editor_snapshot(session)

      original = %DraftSnapshot{
        text: "keep once",
        cursor: {0, 0},
        attachments: [],
        paste_blocks: []
      }

      assert {:ok, 1} = SessionStore.save_presentation(id, 0, original, dir)
      token = "same-text-submission-001"

      assert {:error, :stale_request} =
               Session.submit_queued_draft(
                 session,
                 {id, "stale-request", 1},
                 :steering,
                 {1, token, [], original.text},
                 original.text
               )

      assert {:ok, 1, ^original} = SessionStore.read_presentation(id, dir)

      assert {:ok, {1, ^token, :steering, 2} = receipt} =
               Session.submit_queued_draft(
                 session,
                 target,
                 :steering,
                 {1, token, [], original.text},
                 original.text
               )

      assert {:ok, 2, nil} = SessionStore.read_presentation(id, dir)
      assert {:ok, {^id, ^request_id, 2}} = Session.queue_target(session, id)

      assert_receive {:agent_event, ^session, {:queue_target_changed, {^id, ^request_id, 2}}}

      monitor = Process.monitor(session)
      Process.exit(session, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^session, :killed}

      recovered = start_test_session(opts)
      assert :ok = Session.load_session(recovered, id)
      assert {:error, :turn_not_active} = Session.queue_target(recovered, id)
      assert %{queue_target: nil} = Session.editor_snapshot(recovered)

      newer = %DraftSnapshot{
        text: "a newer draft",
        cursor: {0, 0},
        attachments: [],
        paste_blocks: []
      }

      assert {:ok, 3} = SessionStore.save_presentation(id, 2, newer, dir)

      confirmation = make_ref()

      assert :ok =
               Session.request_composer_draft(
                 recovered,
                 id,
                 confirmation,
                 {:reconcile_queue, 1, "other-queue-submission01", 1}
               )

      assert_receive {:composer_draft_result, ^recovered, ^id, ^confirmation,
                      {:error, :queue_receipt_unconfirmed}}

      assert {:ok, ^receipt} =
               Session.submit_queued_draft(
                 recovered,
                 target,
                 :steering,
                 {1, token, [], original.text},
                 original.text
               )

      assert {:ok, 3, ^newer} = SessionStore.read_presentation(id, dir)
      assert Session.get_queued_messages(recovered) == {["keep once"], []}
    end

    test "a new typed follow-up can queue before its first autosave", %{tmp_dir: dir} do
      opts = [provider: SessionSlowMockProvider, persist?: true, session_store_dir: dir]
      session = start_test_session(opts)
      Session.subscribe(session)
      assert :ok = Session.send_prompt(session, "Start")
      assert_receive {:agent_event, ^session, {:status_changed, :thinking}}
      id = Session.session_id(session)
      assert {:ok, 0, nil} = SessionStore.read_presentation(id, dir)

      assert {:error, :queue_target_unavailable} =
               Session.send_idle_composer(session, id, "Stale Send")

      assert Session.get_queued_messages(session) == {[], []}
      assert {:ok, target} = Session.queue_target(session, id)
      token = "same-text-submission-003"

      assert {:ok, {1, ^token, :follow_up, 1}} =
               Session.submit_queued_draft(
                 session,
                 target,
                 :follow_up,
                 {0, token, [], "Newly typed"},
                 "Newly typed"
               )

      assert {:ok, 1, nil} = SessionStore.read_presentation(id, dir)

      assert {:ok, %{pending_inputs: pending}} = SessionStore.load(id, dir)
      restored = TurnExecution.restore_pending_inputs(pending)
      assert TurnExecution.queues(restored) == {[], ["Newly typed"]}
      assert TurnExecution.queued_authored_text(restored, :next_turn) == "Newly typed"

      assert TurnExecution.queued_submission(restored, 1, token) ==
               {:queued, {1, token, :follow_up, 1}}
    end

    test "saved Stop keeps the queue and the current draft", %{tmp_dir: dir} do
      session =
        start_test_session(
          provider: SessionSlowMockProvider,
          persist?: true,
          session_store_dir: dir
        )

      assert :ok = Session.send_prompt(session, "Original")
      id = Session.session_id(session)
      assert {:queued, :follow_up} = Session.queue_follow_up(session, "Still queued")

      draft = %DraftSnapshot{
        text: "Keep draft",
        cursor: {0, 0},
        attachments: [],
        paste_blocks: []
      }

      assert {:ok, 1} = SessionStore.save_presentation(id, 0, draft, dir)
      assert %{stop_target: original} = Session.editor_snapshot(session)
      assert :ok = Session.stop_turn(session, original)

      assert %{stop_target: nil} = Session.editor_snapshot(session)
      assert Session.status(session) == :stopped
      assert Session.get_queued_messages(session) == {[], ["Still queued"]}
      assert {:ok, 1, ^draft} = SessionStore.read_presentation(id, dir)
    end

    test "a resolved image mention and an ordinary entry both recall after restart", %{
      tmp_dir: dir
    } do
      opts = [
        provider: SessionSlowMockProvider,
        provider_capabilities: [:images],
        persist?: true,
        session_store_dir: dir
      ]

      session = start_test_session(opts)
      assert :ok = Session.send_prompt(session, "Start")
      assert :ok = Session.subscribe(session)
      id = Session.session_id(session)
      assert {:ok, target} = Session.queue_target(session, id)
      source = "Inspect @diagram.png"

      content = [
        ContentPart.text("Inspect "),
        ContentPart.image_url("https://example.test/diagram.png")
      ]

      token = "image-mention-queue-0001"

      assert {:ok, {1, ^token, :follow_up, 1}} =
               Session.submit_queued_draft(
                 session,
                 target,
                 :follow_up,
                 {0, token, [], source},
                 content
               )

      assert {:queued, :follow_up} = Session.queue_follow_up(session, "Then check the title")

      assert_receive {:agent_event, ^session, {:prompt_queued, ^source, :follow_up}}

      monitor = Process.monitor(session)
      Process.exit(session, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^session, :killed}

      recovered = start_test_session(opts)
      assert :ok = Session.load_session(recovered, id)
      assert Session.get_queued_messages(recovered) == {[], [content, "Then check the title"]}

      ref = make_ref()
      :ok = Session.request_composer_draft(recovered, id, ref, {:recall, 1, nil, :keep_running})

      assert_receive {:composer_draft_result, ^recovered, ^id, ^ref, {:ok, 2, recalled}}

      assert recalled.text == "Inspect @diagram.png\n\nThen check the title"
      assert {:ok, 2, ^recalled} = SessionStore.read_presentation(id, dir)
      assert Session.get_queued_messages(recovered) == {[], []}
    end

    test "a reordered queue survives a killed Session in the order its user gave it", %{
      tmp_dir: dir
    } do
      opts = [provider: SessionSlowMockProvider, persist?: true, session_store_dir: dir]
      session = start_test_session(opts)
      Session.subscribe(session)
      assert :ok = Session.send_prompt(session, "Active request")
      assert_receive {:agent_event, ^session, {:status_changed, :thinking}}

      for text <- ["one", "two", "three"],
          do: assert({:queued, :follow_up} = Session.queue_follow_up(session, text))

      id = Session.session_id(session)

      assert {:error, :stale_target} =
               Session.place_queued_input(session, "wrong-record", {3, 1}, :end)

      assert {:error, :invalid_queue_edit} =
               Session.place_queued_input(session, id, {3, 1}, {:first, 1})

      assert :ok = Session.place_queued_input(session, id, {3, 1}, {:before, {1, 1}})
      assert_receive {:agent_event, ^session, :queues_recalled}
      assert Session.get_queued_messages(session) == {[], ["three", "one", "two"]}

      monitor = Process.monitor(session)
      Process.exit(session, :kill)
      assert_receive {:DOWN, ^monitor, :process, ^session, :killed}

      recovered = start_test_session(opts)
      assert :ok = Session.load_session(recovered, id)
      assert Session.get_queued_messages(recovered) == {[], ["three", "one", "two"]}

      assert {:ok, [%{identity: {3, 1}}, %{identity: {1, 1}}, %{identity: {2, 1}}]} =
               Session.queued_input_summaries(recovered, id)
    end

    test "a removed message is not sent when the turn ends, and goes back where it is placed", %{
      tmp_dir: dir,
      shared_session_artifacts: runtime
    } do
      {session, id} = restore_queue(dir, runtime, ["keep", "removed", "also keep"])

      Session.subscribe(session)
      assert :ok = Session.send_prompt(session, "First")
      assert_receive {:agent_event, ^session, {:text_delta, "First"}}
      assert {:ok, 0} = Session.change_queued_input(session, id, {2, 1}, :remove)
      assert Session.get_queued_messages(session) == {[], ["keep", "also keep"]}

      assert :ok = Session.place_queued_input(session, id, {2, 1}, {:before, {3, 1}})
      assert Session.get_queued_messages(session) == {[], ["keep", "removed", "also keep"]}

      assert {:error, :not_removed} =
               Session.place_queued_input(session, id, {2, 1}, {:removed, :end})

      assert Session.get_queued_messages(session) == {[], ["keep", "removed", "also keep"]}
      assert {:ok, 0} = Session.change_queued_input(session, id, {2, 2}, :remove)

      assert {:error, :stale_queue_revision} =
               Session.place_queued_input(session, id, {2, 1}, {:removed, :end})

      SessionSlowMockProvider.proceed(Session.get_provider(session))
      assert_receive {:agent_event, ^session, {:text_delta, "keep\n\nalso keep"}}

      assert {:ok, %{continuation: %{active_request: %{messages: admitted}}}} =
               SessionStore.load(id, dir, artifact_runtime: runtime)

      assert [%ReqLLM.Message{role: :user, content: [part]} | _] = Enum.reverse(admitted)
      assert part == ContentPart.text("keep\n\nalso keep")

      assert {:error, :anchor_gone} =
               Session.place_queued_input(session, id, {2, 2}, {:before, {3, 1}})

      assert :ok = Session.place_queued_input(session, id, {2, 2}, :end)
      assert Session.get_queued_messages(session) == {[], ["removed"]}
    end

    test "putting a message back in its empty queue requires the displayed cross-queue anchor", %{
      tmp_dir: dir
    } do
      session =
        start_test_session(
          provider: SessionSlowMockProvider,
          persist?: true,
          session_store_dir: dir
        )

      Session.subscribe(session)
      assert :ok = Session.send_prompt(session, "First")
      assert_receive {:agent_event, ^session, {:status_changed, :thinking}}
      assert {:queued, :steering} = Session.send_prompt(session, "steer here")
      assert {:queued, :follow_up} = Session.queue_follow_up(session, "put me back")
      record = Session.session_id(session)

      assert {:ok, %{pending: [%{identity: anchor, kind: :steering}, %{identity: source}]}} =
               Session.queue_contents(session, record)

      assert {:ok, 0} = Session.change_queued_input(session, record, source, :remove)
      placement = {:removed, {:empty_queue, anchor}}
      assert :ok = Session.place_queued_input(session, record, source, placement)
      assert Session.get_queued_messages(session) == {["steer here"], ["put me back"]}

      assert {:ok, %{pending: [_, %{identity: restored}]}} =
               Session.queue_contents(session, record)

      assert {:ok, 0} = Session.change_queued_input(session, record, restored, :remove)
      assert :ok = Session.change_queued_input(session, record, anchor, {:replace_text, "edited"})

      assert {:error, :stale_queue_revision} =
               Session.place_queued_input(session, record, restored, placement)

      assert {:ok, %{pending: [%{identity: new_anchor}]}} =
               Session.queue_contents(session, record)

      assert {:queued, :follow_up} = Session.queue_follow_up(session, "new arrival")
      placement = {:removed, {:empty_queue, new_anchor}}

      assert {:error, :destination_changed} =
               Session.place_queued_input(session, record, restored, placement)

      assert {:ok, 0} = Session.change_queued_input(session, record, new_anchor, :remove)

      assert {:error, :anchor_gone} =
               Session.place_queued_input(session, record, restored, placement)

      assert {:ok, %{removed: [_, %{identity: ^restored}]}} =
               Session.queue_contents(session, record)

      assert Session.get_queued_messages(session) == {[], ["new arrival"]}
    end

    test "one queued message moves into the composer draft and the others stay queued", %{
      tmp_dir: dir
    } do
      session =
        start_test_session(
          provider: SessionSlowMockProvider,
          persist?: true,
          session_store_dir: dir
        )

      Session.subscribe(session)
      assert :ok = Session.send_prompt(session, "First")
      assert_receive {:agent_event, ^session, {:status_changed, :thinking}}

      for text <- ["keep", "edit me", "also keep"],
          do: assert({:queued, :follow_up} = Session.queue_follow_up(session, text))

      id = Session.session_id(session)
      assert {:ok, 0, nil} = SessionStore.read_presentation(id, dir)

      stale = make_ref()
      :ok = Session.request_composer_draft(session, id, stale, {:recall_one, {2, 9}, 0, nil})

      assert_receive {:composer_draft_result, ^session, ^id, ^stale,
                      {:error, :stale_queue_revision}}

      ref = make_ref()
      :ok = Session.request_composer_draft(session, id, ref, {:recall_one, {2, 1}, 0, nil})

      assert_receive {:composer_draft_result, ^session, ^id, ^ref, {:ok, 1, recalled}}

      assert_receive {:agent_event, ^session, :queues_recalled}
      assert recalled.text == "edit me"
      assert {:ok, 1, ^recalled} = SessionStore.read_presentation(id, dir)
      assert Session.get_queued_messages(session) == {[], ["keep", "also keep"]}

      gone = make_ref()
      :ok = Session.request_composer_draft(session, id, gone, {:recall_one, {2, 1}, 1, recalled})

      assert_receive {:composer_draft_result, ^session, ^id, ^gone, {:error, :already_consumed}}

      # A recalled message is in the composer now: it is not among the removed ones.
      assert {:ok, %{pending: pending, removed: []}} = Session.queue_contents(session, id)
      assert Enum.map(pending, & &1.identity) == [{1, 1}, {3, 1}]
    end

    test "send now interrupts the active turn, removes the entry, preserves siblings, and dispatches immediately",
         %{
           tmp_dir: dir
         } do
      session =
        start_test_session(
          provider: SessionSlowMockProvider,
          provider_opts: [test_pid: self()],
          persist?: true,
          session_store_dir: dir
        )

      Session.subscribe(session)
      id = Session.session_id(session)
      assert {:error, :turn_not_active} = Session.send_queued_input_now(session, id, {1, 1})

      assert :ok = Session.send_prompt(session, "First")
      assert_receive {:agent_event, ^session, {:status_changed, :thinking}}
      assert_receive {:agent_event, ^session, {:text_delta, "First"}}

      assert {:queued, :steering} = Session.send_prompt(session, "steer-sibling")
      assert {:queued, :follow_up} = Session.queue_follow_up(session, "send-me")
      assert {:queued, :follow_up} = Session.queue_follow_up(session, "follow-sibling")

      # Stale target, unknown id, or stale revision refuses without interrupting the running turn.
      assert {:error, :stale_target} = Session.send_queued_input_now(session, "wrong", {2, 1})

      assert {:error, :queued_input_not_found} =
               Session.send_queued_input_now(session, id, {99, 1})

      assert :ok = Session.change_queued_input(session, id, {2, 1}, {:replace_text, "edited-now"})

      assert {:error, :stale_queue_revision} =
               Session.send_queued_input_now(session, id, {2, 1})

      refute_received :provider_abort_called

      # Sending the revised follow-up now aborts the active turn, keeps partial work + Stopped,
      # preserves remaining siblings in order, and immediately dispatches the popped entry.
      assert :ok = Session.send_queued_input_now(session, id, {2, 2})
      assert_receive :provider_abort_called
      assert_receive {:agent_event, ^session, :queues_recalled}
      assert_receive {:agent_event, ^session, {:status_changed, :thinking}}
      assert_receive {:agent_event, ^session, {:text_delta, "edited-now"}}

      assert Session.get_queued_messages(session) == {["steer-sibling"], ["follow-sibling"]}

      assert {:error, :already_consumed} =
               Session.send_queued_input_now(session, id, {2, 2})

      assert [
               {:system, _, :info},
               {:user, "First"},
               {:assistant, "First"},
               {:system, "Stopped", :info},
               {:user, "edited-now"},
               {:assistant, "edited-now"}
             ] = Session.messages(session)

      # Sending a steering entry now also interrupts the running turn and preserves follow-up siblings.
      assert :ok = Session.send_queued_input_now(session, id, {1, 1})
      assert_receive :provider_abort_called
      assert_receive {:agent_event, ^session, {:status_changed, :thinking}}
      assert_receive {:agent_event, ^session, {:text_delta, "steer-sibling"}}
      assert Session.get_queued_messages(session) == {[], ["follow-sibling"]}

      assert {:ok, saved} = SessionStore.load(id, dir)
      {_, saved_steering, saved_follow_up, _} = saved.pending_inputs
      assert saved_steering == []
      assert Enum.map(saved_follow_up, &elem(&1, 2)) == ["follow-sibling"]

      Session.clear_queues(session)
      SessionSlowMockProvider.proceed(Session.get_provider(session))
    end

    test "send now dispatches queued attachments and works identically on a registered external provider",
         %{tmp_dir: dir} do
      suffix = System.unique_integer([:positive])
      events = Module.concat(__MODULE__, "Events#{suffix}")
      registry = Module.concat(__MODULE__, "Registry#{suffix}")
      start_supervised!({Registry, name: events, keys: :duplicate})
      start_supervised!({MingaAgent.ProviderRegistry, name: registry, events: events})

      {:ok, reporter} =
        MingaAgent.ProviderRegistry.register_with_reporter(registry,
          id: "antigravity",
          source: :config,
          module: SessionSlowMockProvider,
          display_name: "Antigravity Test",
          capabilities: [:images]
        )

      :ok =
        MingaAgent.ProviderRegistry.report_status(
          registry,
          reporter,
          {:ready, "test@example.com"}
        )

      session =
        start_test_session(
          provider: SessionSlowMockProvider,
          provider_opts: [test_pid: self()],
          provider_id: "antigravity",
          provider_registry: registry,
          persist?: true,
          session_store_dir: dir
        )

      Session.subscribe(session)
      id = Session.session_id(session)
      assert :ok = Session.send_prompt(session, "External active")
      assert_receive {:agent_event, ^session, {:status_changed, :thinking}}
      assert_receive {:agent_event, ^session, {:text_delta, "External active"}}

      caption = ContentPart.text("Check this screenshot")
      image = ContentPart.image_url("https://example.test/antigravity.png")
      assert {:queued, :follow_up} = Session.queue_follow_up(session, [caption, image])
      assert {:queued, :follow_up} = Session.queue_follow_up(session, "After screenshot")

      assert :ok = Session.send_queued_input_now(session, id, {1, 1})
      assert_receive :provider_abort_called
      assert_receive {:agent_event, ^session, {:status_changed, :thinking}}

      assert Session.get_queued_messages(session) == {[], ["After screenshot"]}

      assert {:ok, %{continuation: %{active_request: %{messages: admitted}}}} =
               SessionStore.load(id, dir)

      assert [%{role: :user, content: [^caption, ^image]} | _] = Enum.reverse(admitted)

      assert [
               {:system, _, :info},
               {:user, "External active"},
               {:assistant, "External active"},
               {:system, "Stopped", :info},
               {:user, "Check this screenshot", [%{filename: "image"}]} | _rest
             ] = Session.messages(session)

      Session.clear_queues(session)
      SessionSlowMockProvider.proceed(Session.get_provider(session))
    end

    test "send now returns a dispatch failure, clears continue_target, and reports an error",
         %{tmp_dir: dir} do
      session =
        start_test_session(
          provider: RejectingContinueFollowUp,
          persist?: true,
          session_store_dir: dir
        )

      Session.subscribe(session)
      id = Session.session_id(session)
      assert :ok = Session.send_prompt(session, "first")
      assert_receive {:agent_event, ^session, {:status_changed, :thinking}}

      assert {:queued, :follow_up} = Session.queue_follow_up(session, "second")
      assert {:queued, :follow_up} = Session.queue_follow_up(session, "third")

      assert {:error, :cost_limit_reached} = Session.send_queued_input_now(session, id, {1, 1})

      assert_receive {:agent_event, ^session, {:continue_target_changed, {^id, _stopped_req}}}
      assert_receive {:agent_event, ^session, {:continue_target_changed, nil}}
      assert_receive {:agent_event, ^session, {:display_status_changed, :error}}
      assert_receive {:agent_event, ^session, {:status_changed, :error}}

      assert %{continue_target: nil, status: :error, display_status: :error} =
               Session.editor_snapshot(session)

      assert Session.get_queued_messages(session) == {[], ["third"]}
    end

    test "the queue's contents list what waits and what was removed, newest removal first", %{
      tmp_dir: dir
    } do
      session =
        start_test_session(
          provider: SessionSlowMockProvider,
          persist?: true,
          session_store_dir: dir
        )

      Session.subscribe(session)
      assert :ok = Session.send_prompt(session, "First")
      assert_receive {:agent_event, ^session, {:status_changed, :thinking}}

      for text <- ["one", "two", "three"],
          do: assert({:queued, :follow_up} = Session.queue_follow_up(session, text))

      id = Session.session_id(session)
      assert {:error, :stale_target} = Session.queue_contents(session, "wrong-record")
      assert {:ok, 0} = Session.change_queued_input(session, id, {1, 1}, :remove)
      assert {:ok, 0} = Session.change_queued_input(session, id, {3, 1}, :remove)

      assert {:ok, %{pending: [waiting], removed: [newest, oldest]}} =
               Session.queue_contents(session, id)

      assert {waiting.identity, waiting.preview} == {{2, 1}, "two"}
      assert {newest.identity, newest.preview, newest.kind} == {{3, 1}, "three", :follow_up}
      assert {oldest.identity, oldest.preview} == {{1, 1}, "one"}
    end

    test "removing a ninth input reports the permanently lost removal", %{
      tmp_dir: dir,
      shared_session_artifacts: runtime
    } do
      {session, id} = restore_queue(dir, runtime, Enum.map(1..9, &"Message #{&1}"))

      for index <- 1..9 do
        expired = if index == 9, do: 1, else: 0
        assert {:ok, ^expired} = Session.change_queued_input(session, id, {index, 1}, :remove)
      end

      assert {:ok, %{pending: [], removed: removed}} = Session.queue_contents(session, id)
      assert Enum.map(removed, & &1.identity) == Enum.map(9..2//-1, &{&1, 1})
      assert {:error, :already_consumed} = Session.place_queued_input(session, id, {1, 1}, :end)
    end

    test "a late queue removal cannot change the already admitted request or withdraw a later item",
         %{tmp_dir: dir} do
      session =
        start_test_session(
          provider: SessionSlowMockProvider,
          persist?: true,
          session_store_dir: dir
        )

      Session.subscribe(session)
      assert :ok = Session.send_prompt(session, "First")
      assert_receive {:agent_event, ^session, {:status_changed, :thinking}}
      id = Session.session_id(session)
      assert {:queued, :steering} = Session.send_prompt(session, "initial instruction")
      assert {:queued, :follow_up} = Session.queue_follow_up(session, "remove this")
      assert {:queued, :follow_up} = Session.queue_follow_up(session, "keep this order")

      assert {:ok,
              [
                %{identity: {1, 1}, kind: :steering, preview: "initial instruction"},
                %{identity: {2, 1}, kind: :follow_up, preview: "remove this"},
                %{identity: {3, 1}, kind: :follow_up, preview: "keep this order"}
              ]} = Session.queued_input_summaries(session, id)

      assert {:error, :stale_target} = Session.queued_input_summaries(session, "wrong-record")

      assert :ok = Session.change_queued_input(session, id, {1, 1}, {:replace_text, "revised"})

      assert {:error, :stale_queue_revision} =
               Session.change_queued_input(session, id, {1, 1}, :remove)

      assert {:ok, 0} = Session.change_queued_input(session, id, {2, 1}, :remove)

      assert {:ok, [%{identity: {1, 2}, preview: "revised"}, %{identity: {3, 1}}]} =
               Session.queued_input_summaries(session, id)

      SessionSlowMockProvider.proceed(Session.get_provider(session))
      assert_receive {:agent_event, ^session, {:status_changed, :thinking}}
      assert {:queued, :follow_up} = Session.queue_follow_up(session, "later")

      assert {:error, :already_consumed} =
               Session.change_queued_input(session, id, {1, 2}, :remove)

      assert {:ok, %{continuation: %{active_request: %{messages: admitted}}}} =
               SessionStore.load(id, dir)

      assert [%ReqLLM.Message{role: :user, content: [part]} | _] = Enum.reverse(admitted)
      assert part == ContentPart.text("revised\n\nkeep this order")
      assert Session.get_queued_messages(session) == {[], ["later"]}
    end

    test "queued follow-up retains the exact image in the admitted provider request", %{
      tmp_dir: dir
    } do
      session =
        start_test_session(
          provider: SessionSlowMockProvider,
          provider_capabilities: [:images],
          persist?: true,
          session_store_dir: dir
        )

      Session.subscribe(session)
      assert :ok = Session.send_prompt(session, "First")
      assert_receive {:agent_event, ^session, {:status_changed, :thinking}}

      caption = ContentPart.text("Use this image")
      image = ContentPart.image_url("https://example.test/fixture.png")
      assert {:queued, :steering} = Session.send_prompt(session, "Change direction")
      assert {:queued, :follow_up} = Session.queue_follow_up(session, [caption, image])

      SessionSlowMockProvider.proceed(Session.get_provider(session))
      assert_receive {:agent_event, ^session, {:status_changed, :thinking}}

      assert {:ok, %{continuation: %{active_request: %{messages: admitted}}}} =
               SessionStore.load(Session.session_id(session), dir)

      assert [%{role: :user, content: [prefix, separator, ^caption, ^image]} | _] =
               Enum.reverse(admitted)

      assert prefix == ContentPart.text("Change direction")
      assert separator == ContentPart.text("\n\n")
      finish_slow_turn(session)
    end

    test "queued image is not dispatched to a text-only provider via auto-send or send now, and remains recallable",
         %{tmp_dir: dir} do
      suffix = System.unique_integer([:positive])
      events = Module.concat(__MODULE__, "ImgQueueEvents#{suffix}")
      registry = Module.concat(__MODULE__, "ImgQueueRegistry#{suffix}")
      start_supervised!({Registry, name: events, keys: :duplicate})
      start_supervised!({MingaAgent.ProviderRegistry, name: registry, events: events})

      {:ok, img_reporter} =
        MingaAgent.ProviderRegistry.register_with_reporter(registry,
          id: "vision_ext",
          source: :config,
          module: SessionSlowMockProvider,
          display_name: "Vision Ext",
          capabilities: [:streaming, :images]
        )

      :ok = MingaAgent.ProviderRegistry.report_status(registry, img_reporter, {:ready, "ok"})

      {:ok, text_reporter} =
        MingaAgent.ProviderRegistry.register_with_reporter(registry,
          id: "text_ext",
          source: :config,
          module: SessionSlowMockProvider,
          display_name: "Text Ext",
          capabilities: [:streaming]
        )

      :ok = MingaAgent.ProviderRegistry.report_status(registry, text_reporter, {:ready, "ok"})

      session =
        start_test_session(
          provider: SessionSlowMockProvider,
          provider_id: "vision_ext",
          provider_registry: registry,
          events_registry: events,
          persist?: true,
          session_store_dir: dir
        )

      Session.subscribe(session)
      id = Session.session_id(session)
      assert :ok = Session.send_prompt(session, "Start on vision")
      assert_receive {:agent_event, ^session, {:status_changed, :thinking}}

      image_parts = [
        ContentPart.text("Check this screenshot"),
        ContentPart.image(<<137, 80, 78, 71>>, "image/png")
      ]

      assert {:queued, :follow_up} = Session.queue_follow_up(session, image_parts)

      # Stop keeps the queued image, then switch to the text-only provider.
      %{stop_target: stop_target} = Session.editor_snapshot(session)
      assert :ok = Session.stop_turn(session, stop_target)
      assert Session.get_queued_messages(session) == {[], [image_parts]}
      assert :ok = Session.set_provider(session, "text_ext")

      # Start a text turn on the text-only provider.
      assert :ok = Session.send_prompt(session, "Plain text turn")
      assert_receive {:agent_event, ^session, {:status_changed, :thinking}}

      # Send now refuses the queued image without aborting the turn or dropping the entry.
      assert {:error, {:images_unsupported, 1}} =
               Session.send_queued_input_now(session, id, {1, 1})

      assert Session.get_queued_messages(session) == {[], [image_parts]}

      # Finishing the text turn must not auto-send the queued image to the text-only provider.
      SessionSlowMockProvider.proceed(Session.get_provider(session))
      assert_receive {:agent_event, ^session, {:error, message}}
      assert message =~ "images_unsupported"
      assert Session.status(session) == :error

      # The entry stays in the queue, available to recall or remove.
      assert Session.get_queued_messages(session) == {[], [image_parts]}
    end

    test "sending a restored queued image preserves available?: false on the transcript attachment",
         %{tmp_dir: dir} do
      suffix = System.unique_integer([:positive])
      events = Module.concat(__MODULE__, "ImgAvailEvents#{suffix}")
      registry = Module.concat(__MODULE__, "ImgAvailRegistry#{suffix}")
      start_supervised!({Registry, name: events, keys: :duplicate})
      start_supervised!({MingaAgent.ProviderRegistry, name: registry, events: events})

      {:ok, img_reporter} =
        MingaAgent.ProviderRegistry.register_with_reporter(registry,
          id: "vision_ext",
          source: :config,
          module: SessionSlowMockProvider,
          display_name: "Vision Ext",
          capabilities: [:streaming, :images]
        )

      :ok = MingaAgent.ProviderRegistry.report_status(registry, img_reporter, {:ready, "ok"})

      session =
        start_test_session(
          provider: SessionSlowMockProvider,
          provider_id: "vision_ext",
          provider_registry: registry,
          events_registry: events,
          persist?: true,
          session_store_dir: dir
        )

      Session.subscribe(session)
      id = Session.session_id(session)
      assert :ok = Session.send_prompt(session, "Start on vision")
      assert_receive {:agent_event, ^session, {:status_changed, :thinking}}

      sha = String.duplicate("e", 64)

      image_parts = [
        ContentPart.text("Compare [Image 1]"),
        ContentPart.image(<<137, 80, 78, 71>>, "image/png", %{
          label: "[Image 1]",
          filename: "restored.png",
          media_type: "image/png",
          byte_size: 4,
          sha256: sha,
          reference: nil,
          available?: false
        })
      ]

      assert {:queued, :follow_up} = Session.queue_follow_up(session, image_parts)
      assert :ok = Session.send_queued_input_now(session, id, {1, 1})
      assert_receive {:agent_event, ^session, {:status_changed, :thinking}}

      user_msg =
        session
        |> Session.messages()
        |> Enum.find(fn
          {:user, "Compare [Image 1]", _atts, :sent_now} -> true
          {:user, "Compare [Image 1]", _atts} -> true
          _other -> false
        end)

      assert user_msg != nil
      atts = elem(user_msg, 2)
      assert [att] = atts
      assert att.label == "[Image 1]"
      assert att.filename == "restored.png"
      assert att.sha256 == sha
      assert att.reference == nil
      assert att.available? == false
    end

    test "recovered pending queued items stay idle on reopen and can be explicitly sent or discarded without reappearing",
         %{tmp_dir: dir, shared_session_artifacts: runtime} do
      {session, id} = restore_queue(dir, runtime, ["keep-one", "send-two", "discard-three"])
      Session.subscribe(session)

      assert Session.status(session) == :idle

      assert Session.get_queued_messages(session) ==
               {[], ["keep-one", "send-two", "discard-three"]}

      refute_receive {:agent_event, ^session, {:status_changed, :thinking}}, 50

      # Discard item 3 durably and verify a discarded entry cannot be sent.
      assert {:ok, 0} = Session.change_queued_input(session, id, {3, 1}, :remove)
      assert {:error, :already_consumed} = Session.send_queued_input_now(session, id, {3, 1})

      # Editing item 1 bumps its revision, so sending the old revision fails cleanly.
      assert :ok =
               Session.change_queued_input(session, id, {1, 1}, {:replace_text, "keep-edited"})

      assert {:error, :stale_queue_revision} = Session.send_queued_input_now(session, id, {1, 1})

      # Explicit send of item 2 from idle dispatches without aborting or appending Stopped.
      assert :ok = Session.send_queued_input_now(session, id, {2, 1})
      refute_received :provider_abort_called
      assert_receive {:agent_event, ^session, {:status_changed, :thinking}}
      assert_receive {:agent_event, ^session, {:text_delta, "send-two"}}

      # Stop the active turn cleanly so the remaining sibling stays queued across reopen.
      %{stop_target: stop_target} = Session.editor_snapshot(session)
      assert :ok = Session.stop_turn(session, stop_target)
      assert_receive {:agent_event, ^session, {:status_changed, :stopped}}

      # Only the single user message for send-two was dispatched (no bogus pre-send Stopped).
      assert [
               {:user, "send-two"},
               {:assistant, "send-two"},
               {:system, "Stopped", :info}
             ] = Session.messages(session)

      # Consumed and discarded items never reappear on a second reopen.
      reopened =
        start_test_session(
          provider: SessionSlowMockProvider,
          model_name: "test-model",
          persist?: true,
          session_store_dir: dir,
          artifact_runtime: runtime,
          start_job_owner?: false
        )

      assert :ok = Session.load_session(reopened, id)
      assert Session.get_queued_messages(reopened) == {[], ["keep-edited"]}
    end

    test "recovered queued image dispatches from idle on vision provider and refuses on text-only provider",
         %{tmp_dir: dir, shared_session_artifacts: runtime} do
      suffix = System.unique_integer([:positive])
      events = Module.concat(__MODULE__, "RecoveredImgEvents#{suffix}")
      registry = Module.concat(__MODULE__, "RecoveredImgRegistry#{suffix}")
      start_supervised!({Registry, name: events, keys: :duplicate})
      start_supervised!({MingaAgent.ProviderRegistry, name: registry, events: events})

      {:ok, img_reporter} =
        MingaAgent.ProviderRegistry.register_with_reporter(registry,
          id: "vision_ext",
          source: :config,
          module: SessionSlowMockProvider,
          display_name: "Vision Ext",
          capabilities: [:streaming, :images]
        )

      :ok = MingaAgent.ProviderRegistry.report_status(registry, img_reporter, {:ready, "ok"})

      {:ok, text_reporter} =
        MingaAgent.ProviderRegistry.register_with_reporter(registry,
          id: "text_ext",
          source: :config,
          module: SessionSlowMockProvider,
          display_name: "Text Ext",
          capabilities: [:streaming]
        )

      :ok = MingaAgent.ProviderRegistry.report_status(registry, text_reporter, {:ready, "ok"})

      image_parts = [
        ContentPart.text("Check recovered screenshot"),
        ContentPart.image(<<137, 80, 78, 71>>, "image/png")
      ]

      session =
        start_test_session(
          provider: SessionSlowMockProvider,
          provider_id: "text_ext",
          provider_registry: registry,
          events_registry: events,
          persist?: true,
          session_store_dir: dir,
          artifact_runtime: runtime,
          start_job_owner?: false
        )

      id = Session.session_id(session)
      {:ok, active} = TurnExecution.begin_turn(TurnExecution.new())
      {:queued, queued} = TurnExecution.admit_prompt(active, :follow_up, image_parts)

      assert :ok =
               SessionStore.save(
                 %{
                   id: id,
                   timestamp: "2026-01-01T00:00:00Z",
                   model_name: "test-model",
                   provider_id: "text_ext",
                   messages: [],
                   usage: TurnUsage.new(),
                   continuation: Continuation.new(),
                   pending_inputs: TurnExecution.pending_inputs(queued)
                 },
                 dir,
                 artifact_runtime: runtime
               )

      assert :ok = Session.load_session(session, id)
      Session.subscribe(session)

      # Text-only provider refuses the recovered image from idle without dropping it.
      assert {:error, {:images_unsupported, 1}} =
               Session.send_queued_input_now(session, id, {1, 1})

      assert Session.get_queued_messages(session) == {[], [image_parts]}

      # Switching to a vision-capable provider allows explicit idle dispatch with the image.
      assert :ok = Session.set_provider(session, "vision_ext")
      assert :ok = Session.send_queued_input_now(session, id, {1, 1})
      assert_receive {:agent_event, ^session, {:status_changed, :thinking}}
      assert_receive {:agent_event, ^session, {:text_delta, "Check recovered screenshot"}}
      assert Session.get_queued_messages(session) == {[], []}
      SessionSlowMockProvider.proceed(Session.get_provider(session))
    end

    test "idle recovered queue send refuses when checkpoint, persistence failure, or active request blocks dispatch",
         %{tmp_dir: dir, shared_session_artifacts: runtime} do
      {session, id} = restore_queue(dir, runtime, ["blocked-item"])

      # 1. tool_checkpoint != nil
      checkpoint = %{
        version: 1,
        checkpoint_id: "ckpt-1",
        request_id: "req-ckpt",
        messages: [],
        calls: [],
        epoch_id: :unknown,
        tail: 1
      }

      :sys.replace_state(session, fn state ->
        %{state | continuation: %{state.continuation | tool_checkpoint: checkpoint}}
      end)

      assert {:error, :effect_reconciliation_required} =
               Session.send_queued_input_now(session, id, {1, 1})

      assert Session.get_queued_messages(session) == {[], ["blocked-item"]}

      # 2. effect_persistence_failed?
      :sys.replace_state(session, fn state ->
        %{
          state
          | continuation: %{state.continuation | tool_checkpoint: nil},
            tool_authority: %{state.tool_authority | persistence_failure: :disk_full}
        }
      end)

      assert {:error, :effect_reconciliation_required} =
               Session.send_queued_input_now(session, id, {1, 1})

      assert Session.get_queued_messages(session) == {[], ["blocked-item"]}

      # 3. active_request != nil while TurnExecution is idle
      {:ok, req, cont_with_req} =
        Continuation.begin_request(Continuation.new(), "req-active", 1, [
          ReqLLM.Context.user("in-flight")
        ])

      assert req.request_id == "req-active"

      :sys.replace_state(session, fn state ->
        %{
          state
          | continuation: cont_with_req,
            tool_authority: %{state.tool_authority | persistence_failure: nil}
        }
      end)

      assert {:error, :request_active} = Session.send_queued_input_now(session, id, {1, 1})
      assert Session.get_queued_messages(session) == {[], ["blocked-item"]}
    end

    test "idle recovered queue send keeps queued item on disk if admission fails after a prefix save",
         %{tmp_dir: dir, shared_session_artifacts: runtime} do
      model = "test-model"
      rename_calls = :atomics.new(1, [])

      fault_injector = fn
        :before_session_snapshot_rename ->
          # Let the prefix refresh save succeed (call 1), then fail the request admission save (call 2).
          if :atomics.add_get(rename_calls, 1, 1) >= 2 do
            {:error, :disk_full}
          else
            :ok
          end

        _hook ->
          :ok
      end

      session =
        start_test_session(
          provider: Minga.Test.SessionContinuationProvider,
          provider_opts: [test_pid: self(), system_prompt: "prefix v1"],
          model_name: model,
          persist?: true,
          session_store_dir: dir,
          artifact_runtime: runtime,
          session_store_fault_injector: fault_injector,
          start_job_owner?: false
        )

      id = Session.session_id(session)
      {:ok, active} = TurnExecution.begin_turn(TurnExecution.new())
      {:queued, queued} = TurnExecution.admit_prompt(active, :follow_up, "preserve-me")

      assert :ok =
               SessionStore.save(
                 %{
                   id: id,
                   timestamp: "2026-01-01T00:00:00Z",
                   model_name: model,
                   messages: [],
                   usage: TurnUsage.new(),
                   continuation: Continuation.new(),
                   pending_inputs: TurnExecution.pending_inputs(queued)
                 },
                 dir,
                 artifact_runtime: runtime
               )

      assert :ok = Session.load_session(session, id)

      # Reset counter after setup so call 1 is the prefix refresh save during prepare_provider_request
      # and call 2 is the request admission save in admit_fresh_prompt.
      :atomics.put(rename_calls, 1, 0)

      assert {:error, {:conversation_persistence_failed, :disk_full}} =
               Session.send_queued_input_now(session, id, {1, 1})

      assert :atomics.get(rename_calls, 1) >= 2
      assert Session.get_queued_messages(session) == {[], ["preserve-me"]}

      # Reopening from disk still recovers the queued item intact.
      reopened =
        start_test_session(
          provider: SessionSlowMockProvider,
          model_name: model,
          persist?: true,
          session_store_dir: dir,
          artifact_runtime: runtime,
          start_job_owner?: false
        )

      assert :ok = Session.load_session(reopened, id)
      assert Session.get_queued_messages(reopened) == {[], ["preserve-me"]}
    end

    test "sending a recovered queued prompt after a greeting announces title_changed immediately",
         %{tmp_dir: dir, shared_session_artifacts: runtime} do
      model = "test-model"

      session =
        start_test_session(
          provider: SessionSlowMockProvider,
          model_name: model,
          persist?: true,
          session_store_dir: dir,
          artifact_runtime: runtime,
          start_job_owner?: false
        )

      id = Session.session_id(session)
      {:ok, active} = TurnExecution.begin_turn(TurnExecution.new())

      {:queued, queued} =
        TurnExecution.admit_prompt(active, :follow_up, "Fix retry backoff in session manager")

      assert :ok =
               SessionStore.save(
                 %{
                   id: id,
                   timestamp: "2026-01-01T00:00:00Z",
                   model_name: model,
                   messages: [{:user, "hey"}, {:assistant, "Hi! How can I help?"}],
                   usage: TurnUsage.new(),
                   continuation: Continuation.new(),
                   pending_inputs: TurnExecution.pending_inputs(queued)
                 },
                 dir,
                 artifact_runtime: runtime
               )

      assert :ok = Session.load_session(session, id)
      Session.subscribe(session)

      assert :ok = Session.send_queued_input_now(session, id, {1, 1})

      assert_receive {:agent_event, ^session,
                      {:title_changed, "Fix retry backoff in session manager"}}

      assert Session.metadata(session).title == "Fix retry backoff in session manager"
      SessionSlowMockProvider.proceed(Session.get_provider(session))
    end

    test "auto-sent queued follow-up after a greeting announces title_changed when admitted",
         %{tmp_dir: dir} do
      session =
        start_test_session(
          provider: SessionSlowMockProvider,
          persist?: true,
          session_store_dir: dir
        )

      Session.subscribe(session)
      assert :ok = Session.send_prompt(session, "hey")
      assert_receive {:agent_event, ^session, {:status_changed, :thinking}}
      refute_receive {:agent_event, ^session, {:title_changed, _title}}, 50

      assert {:queued, :follow_up} =
               Session.queue_follow_up(session, "Fix retry backoff in session manager")

      SessionSlowMockProvider.proceed(Session.get_provider(session))

      assert_receive {:agent_event, ^session,
                      {:title_changed, "Fix retry backoff in session manager"}}

      assert Session.metadata(session).title == "Fix retry backoff in session manager"
      SessionSlowMockProvider.proceed(Session.get_provider(session))
    end
  end

  @spec restore_queue(Path.t(), MingaAgent.ArtifactStores.Runtime.t(), [String.t()]) ::
          {pid(), String.t()}
  defp restore_queue(dir, runtime, messages) do
    model = "test-model"

    session =
      start_test_session(
        provider: SessionSlowMockProvider,
        model_name: model,
        persist?: true,
        session_store_dir: dir,
        artifact_runtime: runtime,
        start_job_owner?: false
      )

    id = Session.session_id(session)
    {:ok, active} = TurnExecution.begin_turn(TurnExecution.new())

    queued =
      Enum.reduce(messages, active, fn text, execution ->
        {:queued, next} = TurnExecution.admit_prompt(execution, :follow_up, text)
        next
      end)

    assert :ok =
             SessionStore.save(
               %{
                 id: id,
                 timestamp: "2026-01-01T00:00:00Z",
                 model_name: model,
                 messages: [],
                 usage: TurnUsage.new(),
                 continuation: Continuation.new(),
                 pending_inputs: TurnExecution.pending_inputs(queued)
               },
               dir,
               artifact_runtime: runtime
             )

    assert :ok = Session.load_session(session, id)
    {session, id}
  end
end
