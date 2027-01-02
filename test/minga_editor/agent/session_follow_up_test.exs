defmodule MingaEditor.Agent.SessionFollowUpTest do
  @moduledoc """
  Work that needs a newly started Agent session never makes the Editor wait for it (#3934 AC 2).

  The test process plays the Editor: it holds the state and feeds the session start's attach event, the manager's reply and the follow-up's reply through `MingaEditor.handle_info/2`. The session's provider start is held, so any call from the Editor to the session would wait behind it.
  """

  use ExUnit.Case, async: true

  alias Minga.Test.AgentSessionStart
  alias Minga.Test.HeldStartProvider
  alias MingaAgent.Session
  alias MingaAgent.SessionStore
  alias MingaEditor.Commands.Agent, as: AgentCommands
  alias MingaEditor.Agent.{ConversationRestore, PromptBuffer, UIState}
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.EffectScheduler
  alias MingaEditor.State.AgentConnection
  alias MingaEditor.State.{Conversation, Conversations}
  alias MingaEditor.State.Windows
  alias MingaEditor.Commands.AgentSession
  alias MingaEditor.Shell.Traditional.SessionsSidebarWorkflow
  alias MingaEditor.RenderModel.UI.SessionsSidebarBuilder
  alias MingaEditor.Shell.Traditional.TasksDrawerWorkflow

  # The Editor's reply handling for a held session must finish well inside a
  # GenServer call timeout; a blocking call would take the full 5 s.
  @editor_budget_us 1_000_000

  defmodule HoldingTurnProvider do
    @behaviour MingaAgent.Provider
    use GenServer

    @impl MingaAgent.Provider
    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl MingaAgent.Provider
    def send_prompt(_pid, _request), do: :ok

    @impl MingaAgent.Provider
    def abort(_pid, _request_id), do: :ok

    @impl MingaAgent.Provider
    def new_session(_pid), do: :ok

    @impl MingaAgent.Provider
    def get_state(_pid), do: {:ok, %{model: nil, is_streaming: false, token_usage: nil}}

    @impl GenServer
    def init(opts), do: {:ok, opts}
  end

  setup do
    dir = Minga.Test.TempDir.create!()
    _catalog = LLMDB.providers()
    %{state: state(dir), dir: dir}
  end

  test "a saved Sessions choice opens beside source and never replaces another record" do
    state = persisted_state()
    source = state.workspace.windows.active
    first = save_record(nil, "first conversation")
    second = save_record(nil, "second conversation")
    opened = state |> TasksDrawerWorkflow.open() |> pick_saved(first) |> await_restore()

    assert Conversations.focused_id(opened) == first

    assert {_, %{launched_from: ^source}} =
             Windows.find_conversation(opened.workspace.windows, first)

    refute TasksDrawerWorkflow.focused?(opened)
    assert {:ok, %{session: first_session}} = Conversations.fetch(opened, first)
    assert {:user, "first conversation"} in Session.messages(first_session)

    second_open =
      opened |> AgentCommands.return_to_editor() |> pick_saved(second) |> await_restore()

    assert Conversations.focused_id(second_open) == second
    assert {:ok, %{session: second_session}} = Conversations.fetch(second_open, second)
    refute first_session == second_session
    assert Session.session_id(first_session) == first
    assert {:user, "second conversation"} in Session.messages(second_session)

    assert [_, _] =
             MingaAgent.SessionManager.list_sessions(second_open.agent_connection.session_manager)
  end

  test "a draft-only choice opens that record without submitting it" do
    state = persisted_state()
    id = unique_id("saved-draft")
    on_exit(fn -> SessionStore.delete(id) end)

    draft = %MingaAgent.DraftSnapshot{
      text: "unsubmitted draft",
      cursor: {0, 0},
      paste_blocks: [],
      attachments: []
    }

    assert {:ok, 1} = SessionStore.save_presentation(id, 0, draft)

    restored = state |> pick_saved(id) |> await_restore()
    assert Conversations.focused_id(restored) == id
    assert {:ok, %{session: session}} = Conversations.fetch(restored, id)
    refute Enum.any?(Session.messages(session), &match?({:user, _}, &1))
    assert {:ok, 1, ^draft} = SessionStore.read_presentation(id)
  end

  test "a missing saved conversation leaves source focused and creates no empty Session" do
    state = persisted_state()
    source = state.workspace.windows.active
    id = unique_id("missing-saved")
    rejected = state |> AgentCommands.open_session(id) |> await_restore()

    assert rejected.workspace.windows.active == source
    assert rejected.shell_runtime.state.notice.message =~ "unavailable"

    assert {:error, :not_found} =
             MingaAgent.SessionManager.get_session(rejected.agent_connection.session_manager, id)
  end

  for completion <- [:at_origin, :after_close] do
    @tag import_completion: completion
    test "legacy history is copied without replacing the original conversation (#{completion})",
         %{import_completion: completion} do
      state = persisted_state()
      source = state.workspace.windows.active
      manager = state.agent_connection.session_manager
      id = unique_id("import-origin")

      assert {:ok, ^id, session} =
               MingaAgent.SessionManager.start_session(manager,
                 session_id: id,
                 provider: Minga.Test.SessionMockProvider
               )

      ui = PromptBuffer.ensure(UIState.new())
      Minga.Buffer.replace_content(ui.panel.prompt_buffer, "original live draft")

      state =
        state
        |> Conversations.open(Conversation.attach(Conversation.new(id, ui), session))
        |> Conversations.remember(id)
        |> MingaEditor.Shell.Traditional.Workflow.install_agent_ui(ui)
        |> Conversations.open_in_split(id)

      {legacy, path, bytes, prompt} = legacy_record()
      choice = saved_choice(state, legacy)
      assert %{session_id: ^legacy, legacy_import?: true} = choice
      pending = SessionsSidebarWorkflow.commit_entry(state, choice)

      waiting =
        if completion == :after_close, do: AgentCommands.return_to_editor(pending), else: pending

      settled = settle_through_editor(waiting)

      imported =
        case completion do
          :at_origin ->
            await_restore(settled)

          :after_close ->
            assert settled.workspace.windows.active == source

            assert settled.shell_runtime.state.notice.message ==
                     "Imported conversation saved in Sessions."

            settled
        end

      assert File.read!(path) == bytes
      assert Session.session_id(session) == id
      assert {:ok, %{session: ^session, ui: original_ui}} = Conversations.fetch(imported, id)
      assert PromptBuffer.input_text(original_ui) == "original live draft"

      expected_title = MingaAgent.SessionMetadata.default_title(prompt)

      copy_id =
        SessionStore.list_recoverable()
        |> Enum.find_value(fn
          {:conversation, %{id: copy, title: ^expected_title}} when copy != legacy -> copy
          _unrelated -> nil
        end)

      assert is_binary(copy_id)
      on_exit(fn -> SessionStore.delete(copy_id) end)
      assert {:ok, %{messages: messages}} = SessionStore.load(copy_id)
      assert {:user, prompt} in messages

      if completion == :at_origin, do: assert(Conversations.focused_id(imported) == copy_id)
    end
  end

  describe "a follow-up that does not succeed" do
    test "a late Inline Ask seed is kept after the deadline was reported", %{state: state} do
      pending =
        AgentSession.start_conversation(state,
          session_start_hook_enabled?: false,
          follow_up: {:seed, [{:user, "answered late"}]}
        )

      provider = assert_provider_held()
      bound = AgentSessionStart.settle(pending)
      session = Conversations.session(bound)
      [token] = Map.keys(bound.agent_connection.session_follow_ups)

      {:noreply, overdue} =
        MingaEditor.handle_info({:agent_session_follow_up_timeout, token}, bound)

      assert overdue.shell_runtime.state.notice.message =~ "history has not been added"
      HeldStartProvider.release(provider)
      restored = settle_through_editor(overdue)
      assert {:user, "answered late"} in Session.messages(session)
      assert restored.agent_connection.session_follow_ups == %{}
    end

    test "a session that exits before answering is reported", %{state: state} do
      opened =
        AgentSession.start_conversation(state,
          session_start_hook_enabled?: false,
          follow_up: {:seed, [{:user, "lost"}]}
        )

      _provider = assert_provider_held()
      bound = AgentSessionStart.settle(opened)
      session = MingaEditor.State.Conversations.session(bound)

      Process.exit(session, :kill)
      assert_receive {:DOWN, _ref, :process, ^session, :killed} = down
      {:noreply, reported} = MingaEditor.handle_info(down, bound)

      assert reported.shell_runtime.state.notice.message =~ "stopped before Inline Ask history"
      assert reported.agent_connection.session_follow_ups == %{}
    end

    test "an unconfirmed New Task retains its frozen input but Retry cannot resend it", %{
      state: state
    } do
      alias MingaEditor.Agent.SessionFollowUp
      goal = "Explain exact context"
      snapshots = [{:selection, "a", "a", "unsaved text"}]

      opened =
        AgentSession.start_conversation(state,
          session_start_hook_enabled?: false,
          follow_up: {:attached_task, goal, make_ref(), snapshots}
        )

      _provider = assert_provider_held()
      bound = AgentSessionStart.settle(opened)
      session = Conversations.session(bound)
      id = Conversations.focused_id(bound)
      Process.exit(session, :kill)
      assert_receive {:DOWN, _, :process, ^session, :killed} = down
      assert {:handled, uncertain} = SessionFollowUp.response(bound, down)

      assert [%{phase: :uncertain, work: {:attached_task, ^goal, _, ^snapshots}}] =
               Map.values(uncertain.agent_connection.session_follow_ups)

      assert {:handled, blocked} = SessionFollowUp.retry_attached_task(uncertain, session, id)

      assert blocked.agent_connection.session_follow_ups ==
               uncertain.agent_connection.session_follow_ups

      assert blocked.shell_runtime.state.notice.message =~ "Do not send again"
    end

    test "a home prompt does not block the Editor, submits once when ready, and retains the draft on exit",
         %{state: state} do
      opened =
        AgentSession.start_conversation(state,
          session_start_hook_enabled?: false,
          follow_up: {:home_prompt, "Explain home prompt"}
        )

      provider = assert_provider_held()
      {elapsed, bound} = :timer.tc(fn -> AgentSessionStart.settle(opened) end)
      assert elapsed < @editor_budget_us
      session = Conversations.session(bound)
      assert is_pid(session)
      assert PromptBuffer.prompt_text(bound.workspace.agent_ui) == ""

      HeldStartProvider.release(provider)
      settled = settle_through_editor(bound)
      assert {:user, "Explain home prompt"} in Session.messages(session)
      assert PromptBuffer.prompt_text(settled.workspace.agent_ui) == ""

      # A session that exits before answering restores the draft and reports the failure.
      failed_open =
        AgentSession.start_conversation(state,
          session_start_hook_enabled?: false,
          follow_up: {:home_prompt, "Keep exited draft"}
        )

      _provider2 = assert_provider_held()
      failed_bound = AgentSessionStart.settle(failed_open)
      failed_session = Conversations.session(failed_bound)

      Process.exit(failed_session, :kill)
      assert_receive {:DOWN, _ref, :process, ^failed_session, :killed} = down
      {:noreply, reported} = MingaEditor.handle_info(down, failed_bound)

      assert reported.shell_runtime.state.notice.message =~
               "stopped before the prompt was sent"

      assert PromptBuffer.prompt_text(reported.workspace.agent_ui) == "Keep exited draft"
    end

    test "a remote session {:home_prompt, draft} restores the draft and reports why", %{
      state: state
    } do
      remote_node = "remote@127.0.0.1"

      remote_pid =
        :erlang.binary_to_term(
          <<131, 88, 119, byte_size(remote_node), remote_node::binary, 1::32, 0::32, 1::32>>
        )

      id = unique_id("remote-home")
      entry = Conversation.new(id, UIState.new())

      state =
        state
        |> Conversations.open(entry)
        |> Conversations.open_in_split(id)

      updated =
        MingaEditor.Agent.SessionFollowUp.run(
          state,
          id,
          remote_pid,
          {:home_prompt, "Remote draft"}
        )

      assert PromptBuffer.prompt_text(updated.workspace.agent_ui) == "Remote draft"

      assert updated.shell_runtime.state.notice.message ==
               "A prompt can be sent only in a local Agent session."
    end

    test "an error reply to {:home_prompt, draft} restores the draft once and does not duplicate transcript error messages",
         %{state: state} do
      test_pid = self()

      opened =
        AgentSession.start_conversation(state,
          session_start_hook_enabled?: false,
          follow_up: {:home_prompt, "Draft once"}
        )

      _provider = assert_provider_held()
      bound = AgentSessionStart.settle(opened)
      id = Conversations.focused_id(bound)

      # Replace the session follow-up target with a stand-in that replies {:error, :provider_not_ready}
      # without emitting a duplicate add_system_message call.
      stand_in =
        start_supervised!(
          {Task,
           fn ->
             receive do
               {:"$gen_call", from, {:composer_send, :prompt, "Draft once", _authored}} ->
                 GenServer.reply(from, {:error, :provider_not_ready})

                 receive do
                   msg -> send(test_pid, {:unexpected_session_msg, msg})
                 after
                   50 -> :ok
                 end
             end
           end},
          id: :home_prompt_error_stand_in
        )

      [token] = Map.keys(bound.agent_connection.session_follow_ups)
      follow_up = Map.fetch!(bound.agent_connection.session_follow_ups, token)
      request = Session.request_composer_send(stand_in, :prompt, "Draft once", "Draft once")

      cleaned =
        bound
        |> Conversations.update(
          id,
          &Conversation.set_pending_home_draft(&1, "Draft once", stand_in)
        )
        |> MingaEditor.State.track_agent_session_follow_up(%{
          follow_up
          | session: stand_in,
            request: request
        })

      settled = settle_through_editor(cleaned)

      assert {:ok, conv} = Conversations.fetch(settled, id)
      assert PromptBuffer.prompt_text(conv.ui) == "Draft once"
      assert settled.shell_runtime.state.notice.message =~ "Could not send prompt"
      refute_receive {:unexpected_session_msg, {:add_system_message, _, _}}
    end

    test "session events arriving before send_request :ok reply settle or restore without a late :ok overwrite",
         %{state: state} do
      test_pid = self()

      for scenario <- [:completed_before_ok, :idle_before_error, :error_before_ok] do
        id = unique_id("race-#{scenario}")

        stand_in =
          start_supervised!(
            {Task,
             fn ->
               receive do
                 {:"$gen_call", from, {:composer_send, :prompt, _text, _authored}} ->
                   send(test_pid, {:called, scenario, from})

                   receive do
                     :stop -> :ok
                   end
               end
             end},
            id: :"race_stand_in_#{scenario}_#{System.unique_integer([:positive])}"
          )

        conv = Conversation.attach(Conversation.new(id, UIState.new()), stand_in)

        armed =
          state
          |> Conversations.open(conv)
          |> Conversations.open_in_split(id)
          |> MingaEditor.Agent.SessionFollowUp.run(id, stand_in, {:home_prompt, "Home race"})

        assert {:ok, %{pending_home_draft: "Home race"}} = Conversations.fetch(armed, id)
        assert_receive {:called, ^scenario, call_from}

        # Deliver the session event through MingaEditor before the :ok reply arrives.
        event =
          case scenario do
            :completed_before_ok -> :turn_completed
            :idle_before_error -> {:status_changed, :idle}
            :error_before_ok -> {:error, "Service refused early"}
          end

        {:noreply, after_event} =
          MingaEditor.handle_info({:agent_event, stand_in, event}, armed)

        case scenario do
          :completed_before_ok ->
            assert {:ok, %{pending_home_draft: nil}} = Conversations.fetch(after_event, id)
            assert PromptBuffer.prompt_text(after_event.workspace.agent_ui) == ""

          :idle_before_error ->
            assert {:ok, %{pending_home_draft: "Home race"}} =
                     Conversations.fetch(after_event, id)

            assert PromptBuffer.prompt_text(after_event.workspace.agent_ui) == ""

          :error_before_ok ->
            assert {:ok, %{pending_home_draft: nil}} = Conversations.fetch(after_event, id)
            assert PromptBuffer.prompt_text(after_event.workspace.agent_ui) == "Home race"
        end

        GenServer.reply(call_from, :ok)
        settled = settle_through_editor(after_event)

        case scenario do
          :error_before_ok ->
            assert {:ok, %{pending_home_draft: nil}} = Conversations.fetch(settled, id)
            assert PromptBuffer.prompt_text(settled.workspace.agent_ui) == "Home race"

          :idle_before_error ->
            # An :idle status before completion keeps the draft armed so a later refusal restores it.
            assert {:ok, %{pending_home_draft: "Home race"}} = Conversations.fetch(settled, id)

            {:noreply, later} =
              MingaEditor.handle_info(
                {:agent_event, stand_in, {:error, "Service refused after idle"}},
                settled
              )

            assert {:ok, %{pending_home_draft: nil}} = Conversations.fetch(later, id)
            assert PromptBuffer.prompt_text(later.workspace.agent_ui) == "Home race"

          :completed_before_ok ->
            # Late :ok never re-arms pending_home_draft, so a later error does not restore the draft.
            assert {:ok, %{pending_home_draft: nil}} = Conversations.fetch(settled, id)

            {:noreply, later} =
              MingaEditor.handle_info(
                {:agent_event, stand_in, {:error, "Later turn error"}},
                settled
              )

            assert PromptBuffer.prompt_text(later.workspace.agent_ui) == ""
        end

        send(stand_in, :stop)
      end
    end

    test "a queued {:home_prompt, draft} clears pending_home_draft so error restores the draft once" do
      state = persisted_state()
      manager = state.agent_connection.session_manager
      id = unique_id("queued-home")

      {:ok, ^id, session} =
        MingaAgent.SessionManager.start_session(manager,
          session_id: id,
          provider: HoldingTurnProvider,
          persist?: false
        )

      :ok = Session.send_prompt(session, "First turn")

      snapshot = Session.editor_snapshot(session)
      conv = Conversation.attach(Conversation.new(id, UIState.new()), session)

      queued_state =
        state
        |> Conversations.open(conv)
        |> Conversations.open_in_split(id)
        |> MingaEditor.Agent.SessionEventWorkflow.connection_changed(session, snapshot.connection)
        |> MingaEditor.Agent.SessionFollowUp.run(id, session, {:home_prompt, "Queued draft"})
        |> settle_through_editor()

      assert {:ok, %{pending_home_draft: nil}} = Conversations.fetch(queued_state, id)

      {:noreply, errored} =
        MingaEditor.handle_info({:agent_event, session, {:error, "Turn 1 failed"}}, queued_state)

      assert_receive {:volatile_queue_recalled, ^session, _conversation, _owner, ["Queued draft"]} =
                       recall

      {:noreply, errored} = MingaEditor.handle_info(recall, errored)

      assert PromptBuffer.prompt_text(errored.workspace.agent_ui) == "Queued draft"
    end

    test "a late {:error, reason} reply or exit after a session error event does not prepend the old draft onto edited composer text",
         %{state: state} do
      test_pid = self()

      for settlement <- [:error_reply, :exit_down] do
        id = unique_id("single-settle-#{settlement}")

        stand_in =
          start_supervised!(
            {Task,
             fn ->
               receive do
                 {:"$gen_call", from, {:composer_send, :prompt, _text, _authored}} ->
                   send(test_pid, {:called_single_settle, settlement, from})

                   receive do
                     :stop -> :ok
                   end
               end
             end},
            id: :"single_settle_#{settlement}_#{System.unique_integer([:positive])}"
          )

        conv = Conversation.attach(Conversation.new(id, UIState.new()), stand_in)

        armed =
          state
          |> Conversations.open(conv)
          |> Conversations.open_in_split(id)
          |> MingaEditor.Agent.SessionFollowUp.run(
            id,
            stand_in,
            {:home_prompt, "Initial Home draft"}
          )

        assert_receive {:called_single_settle, ^settlement, call_from}

        {:noreply, after_error_event} =
          MingaEditor.handle_info(
            {:agent_event, stand_in, {:error, "Provider failed early"}},
            armed
          )

        assert {:ok, %{pending_home_draft: nil}} = Conversations.fetch(after_error_event, id)

        assert PromptBuffer.prompt_text(after_error_event.workspace.agent_ui) ==
                 "Initial Home draft"

        buf = after_error_event.workspace.agent_ui.panel.prompt_buffer
        :ok = Minga.Buffer.replace_content(buf, "User edited replacement")

        final =
          case settlement do
            :error_reply ->
              GenServer.reply(call_from, {:error, :provider_not_ready})
              settle_through_editor(after_error_event)

            :exit_down ->
              Process.exit(stand_in, :kill)
              assert_receive {:DOWN, _req_ref, :process, ^stand_in, :killed} = down
              {:noreply, reported} = MingaEditor.handle_info(down, after_error_event)
              reported
          end

        assert {:ok, %{pending_home_draft: nil}} = Conversations.fetch(final, id)
        assert PromptBuffer.prompt_text(final.workspace.agent_ui) == "User edited replacement"
      end
    end

    test "a normal Session stop delivered before the follow-up :DOWN restores pending_home_draft once without duplicating user edits",
         %{state: state} do
      test_pid = self()
      id = unique_id("normal-stop-home")

      stand_in =
        start_supervised!(
          {Task,
           fn ->
             receive do
               {:"$gen_call", _from, {:composer_send, :prompt, _text, _authored}} ->
                 send(test_pid, {:called_normal_stop, self()})

                 receive do
                   :stop -> :ok
                 end
             end
           end},
          id: :"normal_stop_stand_in_#{System.unique_integer([:positive])}"
        )

      conv = Conversation.attach(Conversation.new(id, UIState.new()), stand_in)

      armed =
        state
        |> Conversations.open(conv)
        |> Conversations.open_in_split(id)
        |> MingaEditor.Agent.SessionFollowUp.run(
          id,
          stand_in,
          {:home_prompt, "Normal stop draft"}
        )

      assert_receive {:called_normal_stop, ^stand_in}

      assert {:ok,
              %{pending_home_draft: "Normal stop draft", pending_home_draft_session: ^stand_in}} =
               Conversations.fetch(armed, id)

      stopped_event = %MingaAgent.SessionManager.SessionStoppedEvent{
        session_id: id,
        pid: stand_in,
        reason: :normal
      }

      after_stop =
        MingaEditor.Handlers.EventDispatcher.dispatch(
          armed,
          :agent_session_stopped,
          stopped_event,
          {:minga_event, :agent_session_stopped, stopped_event}
        )

      assert {:ok, %{pending_home_draft: nil, pending_home_draft_session: nil}} =
               Conversations.fetch(after_stop, id)

      assert PromptBuffer.prompt_text(after_stop.workspace.agent_ui) == "Normal stop draft"

      buf = after_stop.workspace.agent_ui.panel.prompt_buffer
      :ok = Minga.Buffer.replace_content(buf, "Edited after normal stop")

      send(stand_in, :stop)
      assert_receive {:DOWN, _req_ref, :process, ^stand_in, :normal} = down
      {:noreply, after_down} = MingaEditor.handle_info(down, after_stop)

      assert {:ok, %{pending_home_draft: nil, pending_home_draft_session: nil}} =
               Conversations.fetch(after_down, id)

      assert PromptBuffer.prompt_text(after_down.workspace.agent_ui) ==
               "Edited after normal stop"
    end

    @tag :tmp_dir
    test "a Session restart after :sent preserves pending_home_draft across the replacement Session's initial :idle arrival",
         %{tmp_dir: dir} do
      {:ok, ingest} = start_supervised({MingaEditor.Agent.Ingest, editor: self()})
      events = Minga.Events.default_registry()

      supervisor =
        start_supervised!({DynamicSupervisor, strategy: :one_for_one}, id: :restart_sup)

      manager_name = :"restart_manager_#{System.unique_integer([:positive])}"

      manager =
        start_supervised!(
          {MingaAgent.SessionManager,
           name: manager_name, session_supervisor: supervisor, events: events},
          id: :restart_mgr
        )

      base = persisted_state()

      state = %{
        base
        | agent_connection: %{
            base.agent_connection
            | session_manager: manager,
              agent_ingest: ingest
          }
      }

      id = unique_id("restart-after-sent")
      Minga.Events.subscribe(:agent_session_restarted, events)

      {:ok, ^id, session} =
        MingaAgent.SessionManager.start_session(manager,
          session_id: id,
          provider: HoldingTurnProvider,
          persist?: true,
          session_store_dir: dir,
          restart_backoff_base_ms: 10
        )

      conv = Conversation.attach(Conversation.new(id, UIState.new()), session)

      sent_state =
        state
        |> Conversations.open(conv)
        |> Conversations.open_in_split(id)
        |> MingaEditor.Agent.SessionFollowUp.run(
          id,
          session,
          {:home_prompt, "Sent before restart"}
        )
        |> settle_through_editor()

      assert sent_state.agent_connection.session_follow_ups == %{}

      assert {:ok,
              %{pending_home_draft: "Sent before restart", pending_home_draft_session: ^session}} =
               Conversations.fetch(sent_state, id)

      # Even if a replacement session delivers its initial :idle arrival while still armed
      # under the originating session, it must not clear the originating session's draft.
      foreign_session =
        start_supervised!(
          {Task,
           fn ->
             receive do
               :stop -> :ok
             end
           end},
          id: :foreign_arrival_session
        )

      rebound_only =
        Conversations.update(
          sent_state,
          id,
          &Conversation.refresh_session_pid(&1, session, foreign_session)
        )

      foreign_snapshot = MingaAgent.Session.editor_snapshot(session)
      foreign_transcript = MingaAgent.Session.editor_transcript(session, :snapshot)
      foreign_token = make_ref()

      rebound_with_arrival =
        MingaEditor.State.install_agent_arrival(rebound_only, %MingaEditor.Agent.Arrival{
          token: foreign_token,
          conversation: id,
          session: foreign_session,
          phase: :forwarded
        })

      after_foreign_arrival =
        MingaEditor.Agent.Arrival.ready(
          rebound_with_arrival,
          foreign_session,
          foreign_token,
          {foreign_snapshot, foreign_transcript}
        )

      assert {:ok,
              %{pending_home_draft: "Sent before restart", pending_home_draft_session: ^session}} =
               Conversations.fetch(after_foreign_arrival, id)

      provider_pid = MingaAgent.Session.get_provider(session)
      Process.exit(session, :kill)
      if is_pid(provider_pid), do: Process.exit(provider_pid, :kill)

      assert_receive {:minga_event, :agent_session_restarted,
                      %MingaAgent.SessionManager.SessionRestartedEvent{
                        session_id: ^id,
                        old_pid: ^session,
                        new_pid: replacement
                      } = event} = msg

      restarted =
        MingaEditor.Handlers.EventDispatcher.dispatch(
          sent_state,
          :agent_session_restarted,
          event,
          msg
        )

      assert {:ok,
              %{
                session: ^replacement,
                pending_home_draft: nil,
                pending_home_draft_session: nil
              }} = Conversations.fetch(restarted, id)

      assert PromptBuffer.prompt_text(restarted.workspace.agent_ui) == "Sent before restart"

      # Simulate the replacement Session's initial :idle arrival in Arrival.ready/4.
      snapshot = MingaAgent.Session.editor_snapshot(replacement)
      transcript = MingaAgent.Session.editor_transcript(replacement, :snapshot)
      arrival = restarted.agent_connection.arrival
      assert arrival.session == replacement

      after_arrival =
        MingaEditor.Agent.Arrival.ready(
          restarted,
          replacement,
          arrival.token,
          {snapshot, transcript}
        )

      assert {:ok, %{pending_home_draft: nil, pending_home_draft_session: nil}} =
               Conversations.fetch(after_arrival, id)

      assert PromptBuffer.prompt_text(after_arrival.workspace.agent_ui) == "Sent before restart"
    end

    test "same-Session Arrival.ready while TurnExecution is :starting keeps pending_home_draft armed across a subsequent provider error" do
      {:ok, ingest} = start_supervised({MingaEditor.Agent.Ingest, editor: self()})
      base = persisted_state()

      state = %{
        base
        | agent_connection: %{base.agent_connection | agent_ingest: ingest}
      }

      manager = state.agent_connection.session_manager
      id = unique_id("starting-arrival-home")

      {:ok, ^id, session} =
        MingaAgent.SessionManager.start_session(manager,
          session_id: id,
          provider: HoldingTurnProvider,
          persist?: false
        )

      conv = Conversation.attach(Conversation.new(id, UIState.new()), session)

      sent_state =
        state
        |> Conversations.open(conv)
        |> Conversations.open_in_split(id)
        |> MingaEditor.Agent.SessionFollowUp.run(id, session, {:home_prompt, "Starting draft"})
        |> settle_through_editor()

      assert {:ok, %{pending_home_draft: "Starting draft", pending_home_draft_session: ^session}} =
               Conversations.fetch(sent_state, id)

      snapshot = MingaAgent.Session.editor_snapshot(session)
      transcript = MingaAgent.Session.editor_transcript(session, :snapshot)
      assert snapshot.display_status == :thinking

      token = make_ref()

      arriving =
        MingaEditor.State.install_agent_arrival(sent_state, %MingaEditor.Agent.Arrival{
          token: token,
          conversation: id,
          session: session,
          phase: :forwarded
        })

      after_arrival =
        MingaEditor.Agent.Arrival.ready(arriving, session, token, {snapshot, transcript})

      assert {:ok, %{pending_home_draft: "Starting draft", pending_home_draft_session: ^session}} =
               Conversations.fetch(after_arrival, id)

      {:noreply, after_error} =
        MingaEditor.handle_info(
          {:agent_event, session, {:error, "Provider refused while starting"}},
          after_arrival
        )

      assert {:ok, %{pending_home_draft: nil, pending_home_draft_session: nil}} =
               Conversations.fetch(after_error, id)

      assert PromptBuffer.prompt_text(after_error.workspace.agent_ui) == "Starting draft"
    end

    test "question or approval during ordered arrival settles pending_home_draft so a later error leaves the composer empty",
         %{state: base} do
      alias MingaAgent.Question
      alias MingaAgent.Question.Target, as: QuestionTarget
      alias MingaAgent.ToolApproval.{Preview, Public, Target}

      {:ok, ingest} = start_supervised({MingaEditor.Agent.Ingest, editor: self()})

      state = %{
        base
        | agent_connection: %{base.agent_connection | agent_ingest: ingest}
      }

      manager = state.agent_connection.session_manager

      question_target = %QuestionTarget{
        session_id: "arrival-q",
        request_id: "req1",
        checkpoint_id: "cp1",
        tool_call_id: "tc1"
      }

      question_payload = %Question{prompt: "Continue?", choices: ["Yes", "No"]}

      approval_payload =
        Public.new(
          %Target{session_id: "arrival-a", request_id: "req1", tool_call_id: "tc1"},
          "shell",
          %{},
          %Preview{kind: :command, summary: "ls", lines: []}
        )

      for {label, control_event, snapshot_patch} <- [
            {"question", {:question_requested, question_target, question_payload},
             %{pending_question: {question_target, question_payload}}},
            {"approval", {:approval_pending, approval_payload},
             %{pending_approval: approval_payload}}
          ] do
        id = unique_id("arrival-control-#{label}")

        {:ok, ^id, session} =
          MingaAgent.SessionManager.start_session(manager,
            session_id: id,
            provider: HoldingTurnProvider,
            persist?: false
          )

        conv = Conversation.attach(Conversation.new(id, UIState.new()), session)

        sent_state =
          state
          |> Conversations.open(conv)
          |> Conversations.open_in_split(id)
          |> MingaEditor.Agent.SessionFollowUp.run(
            id,
            session,
            {:home_prompt, "Prompt #{label}"}
          )
          |> settle_through_editor()

        token = make_ref()

        arriving =
          MingaEditor.State.install_agent_arrival(sent_state, %MingaEditor.Agent.Arrival{
            token: token,
            conversation: id,
            session: session,
            phase: :forwarded
          })

        assert MingaEditor.Agent.Arrival.pending?(arriving, session)

        # Deliver the control event while Arrival.pending?/2 holds live UI controls.
        {:noreply, after_control} =
          MingaEditor.handle_info({:agent_event, session, control_event}, arriving)

        assert {:ok, %{pending_home_draft: nil, pending_home_draft_session: nil}} =
                 Conversations.fetch(after_control, id)

        snapshot = Map.merge(MingaAgent.Session.editor_snapshot(session), snapshot_patch)
        transcript = MingaAgent.Session.editor_transcript(session, :snapshot)

        after_arrival =
          MingaEditor.Agent.Arrival.ready(
            after_control,
            session,
            token,
            {snapshot, transcript}
          )

        assert {:ok, %{pending_home_draft: nil}} = Conversations.fetch(after_arrival, id)

        {:noreply, after_error} =
          MingaEditor.handle_info(
            {:agent_event, session, {:error, "Later provider error"}},
            after_arrival
          )

        assert PromptBuffer.prompt_text(after_error.workspace.agent_ui) == ""
      end
    end

    test "Arrival.ready with a snapshot carrying an active approval or question settles pending_home_draft and clears stale restored error notice",
         %{state: base} do
      alias MingaAgent.ToolApproval.{Preview, Public, Target}

      {:ok, ingest} = start_supervised({MingaEditor.Agent.Ingest, editor: self()})

      state = %{
        base
        | agent_connection: %{base.agent_connection | agent_ingest: ingest}
      }

      manager = state.agent_connection.session_manager
      id = unique_id("arrival-snapshot-approval")

      {:ok, ^id, session} =
        MingaAgent.SessionManager.start_session(manager,
          session_id: id,
          provider: HoldingTurnProvider,
          persist?: false
        )

      approval =
        Public.new(
          %Target{session_id: id, request_id: "req1", tool_call_id: "tc1"},
          "shell",
          %{},
          %Preview{kind: :command, summary: "ls", lines: []}
        )

      conv =
        Conversation.new(id, UIState.new())
        |> Conversation.attach(session)
        |> Conversation.set_pending_home_draft("Snapshot settled draft", session)
        |> Conversation.set_restored_home_draft_error("Stale earlier error")

      token = make_ref()

      arriving =
        state
        |> Conversations.open(conv)
        |> Conversations.open_in_split(id)
        |> MingaEditor.State.install_agent_arrival(%MingaEditor.Agent.Arrival{
          token: token,
          conversation: id,
          session: session,
          phase: :forwarded
        })

      snapshot =
        session
        |> MingaAgent.Session.editor_snapshot()
        |> Map.put(:pending_approval, approval)

      transcript = MingaAgent.Session.editor_transcript(session, :snapshot)

      after_arrival =
        MingaEditor.Agent.Arrival.ready(arriving, session, token, {snapshot, transcript})

      assert {:ok,
              %{
                pending_home_draft: nil,
                pending_home_draft_session: nil,
                restored_home_draft_error: nil
              }} = Conversations.fetch(after_arrival, id)

      assert after_arrival.shell_runtime.state.notice.message == nil

      {:noreply, after_error} =
        MingaEditor.handle_info({:agent_event, session, {:error, "Later error"}}, after_arrival)

      assert PromptBuffer.prompt_text(after_error.workspace.agent_ui) == ""
    end

    test "early :idle events keep pending_home_draft armed while :turn_completed settles it so normal stop does not resurrect an answered prompt" do
      state = persisted_state()
      manager = state.agent_connection.session_manager
      id = unique_id("turn-completed-home")

      {:ok, ^id, session} =
        MingaAgent.SessionManager.start_session(manager,
          session_id: id,
          provider: HoldingTurnProvider,
          persist?: false
        )

      Session.subscribe(session)
      conv = Conversation.attach(Conversation.new(id, UIState.new()), session)

      sent_state =
        state
        |> Conversations.open(conv)
        |> Conversations.open_in_split(id)
        |> MingaEditor.Agent.SessionFollowUp.run(id, session, {:home_prompt, "Answered prompt"})
        |> settle_through_editor()

      {:noreply, after_display_idle} =
        MingaEditor.handle_info(
          {:agent_event, session, {:display_status_changed, :idle}},
          sent_state
        )

      {:noreply, after_status_idle} =
        MingaEditor.handle_info(
          {:agent_event, session, {:status_changed, :idle}},
          after_display_idle
        )

      assert {:ok, %{pending_home_draft: "Answered prompt", pending_home_draft_session: ^session}} =
               Conversations.fetch(after_status_idle, id)

      request = Minga.Test.Call.state(session).continuation.active_request

      outcome =
        MingaAgent.Session.Outcome.new(
          request,
          Enum.concat(request.messages, [ReqLLM.Context.assistant("Answer")])
        )

      Minga.Test.SessionCase.send_provider_event(session, %MingaAgent.Event.AgentStart{})

      Minga.Test.SessionCase.send_provider_event(session, %MingaAgent.Event.TextDelta{
        delta: "Answer"
      })

      Minga.Test.SessionCase.send_provider_event(session, %MingaAgent.Event.AgentEnd{
        usage: nil,
        outcome: outcome
      })

      assert_receive {:agent_event, ^session, :turn_completed} = completed_msg

      {:noreply, after_completed} = MingaEditor.handle_info(completed_msg, after_status_idle)

      assert {:ok, %{pending_home_draft: nil, pending_home_draft_session: nil}} =
               Conversations.fetch(after_completed, id)

      stopped_event = %MingaAgent.SessionManager.SessionStoppedEvent{
        session_id: id,
        pid: session,
        reason: :normal
      }

      after_stop =
        MingaEditor.Handlers.EventDispatcher.dispatch(
          after_completed,
          :agent_session_stopped,
          stopped_event,
          {:minga_event, :agent_session_stopped, stopped_event}
        )

      assert PromptBuffer.prompt_text(after_stop.workspace.agent_ui) == ""
    end

    test "aborting an already-admitted Home turn emits :turn_aborted and retires pending_home_draft without resurrecting it on normal stop" do
      state = persisted_state()
      manager = state.agent_connection.session_manager
      id = unique_id("aborted-home")

      {:ok, ^id, session} =
        MingaAgent.SessionManager.start_session(manager,
          session_id: id,
          provider: HoldingTurnProvider,
          persist?: false
        )

      Session.subscribe(session)
      conv = Conversation.attach(Conversation.new(id, UIState.new()), session)

      sent_state =
        state
        |> Conversations.open(conv)
        |> Conversations.open_in_split(id)
        |> MingaEditor.Agent.SessionFollowUp.run(id, session, {:home_prompt, "Aborted prompt"})
        |> settle_through_editor()

      Minga.Test.SessionCase.send_provider_event(session, %MingaAgent.Event.AgentStart{})

      Minga.Test.SessionCase.send_provider_event(session, %MingaAgent.Event.TextDelta{
        delta: "Partial answer"
      })

      assert :ok = Session.abort(session)

      assert_receive {:agent_event, ^session, :turn_aborted} = aborted_msg
      assert_receive {:agent_event, ^session, {:status_changed, :idle}}

      {:noreply, after_aborted} = MingaEditor.handle_info(aborted_msg, sent_state)

      assert {:ok, %{pending_home_draft: nil, pending_home_draft_session: nil}} =
               Conversations.fetch(after_aborted, id)

      stopped_event = %MingaAgent.SessionManager.SessionStoppedEvent{
        session_id: id,
        pid: session,
        reason: :normal
      }

      after_stop =
        MingaEditor.Handlers.EventDispatcher.dispatch(
          after_aborted,
          :agent_session_stopped,
          stopped_event,
          {:minga_event, :agent_session_stopped, stopped_event}
        )

      assert PromptBuffer.prompt_text(after_stop.workspace.agent_ui) == ""
    end

    test "background_conversation_event clears pending_home_draft on completion, abort, tool_executing, approval_pending, and question_requested",
         %{state: state} do
      alias MingaAgent.Question
      alias MingaAgent.Question.Target, as: QuestionTarget
      alias MingaAgent.ToolApproval.{Preview, Public, Target}

      events = [
        :turn_completed,
        :turn_aborted,
        {:tool_executing, "tc1", "shell", %{}},
        {:approval_pending,
         Public.new(
           %Target{session_id: "bg", request_id: "req1", tool_call_id: "tc1"},
           "shell",
           %{},
           %Preview{kind: :command, summary: "ls", lines: []}
         )},
        {:question_requested,
         %QuestionTarget{
           session_id: "bg",
           request_id: "req1",
           checkpoint_id: "cp1",
           tool_call_id: "tc1"
         }, %Question{prompt: "Continue?", choices: ["Yes", "No"]}}
      ]

      for event <- events do
        id = unique_id("bg-work")
        bg_session = spawn(fn -> receive do: (:stop -> :ok) end)

        conv =
          Conversation.new(id, UIState.new())
          |> Conversation.attach(bg_session)
          |> Conversation.set_pending_home_draft("Bg draft")

        with_bg = Conversations.open(state, conv)

        updated =
          MingaEditor.Handlers.EventDispatcher.background_conversation_event(
            with_bg,
            id,
            bg_session,
            event
          )

        assert {:ok, %{pending_home_draft: nil}} = Conversations.fetch(updated, id)

        after_error =
          MingaEditor.Handlers.EventDispatcher.background_conversation_event(
            updated,
            id,
            bg_session,
            {:error, "Later error"}
          )

        assert {:ok, %{ui: bg_ui}} = Conversations.fetch(after_error, id)
        assert PromptBuffer.prompt_text(bg_ui) == ""
        send(bg_session, :stop)
      end
    end

    test "background provider crash and recovery while another chat is open preserves restored Home draft error until the next turn",
         %{state: base} do
      {:ok, ingest} = start_supervised({MingaEditor.Agent.Ingest, editor: self()})

      supervisor =
        start_supervised!({DynamicSupervisor, strategy: :one_for_one}, id: :bg_crash_sup)

      manager =
        start_supervised!(
          {MingaAgent.SessionManager,
           name: :"bg_crash_mgr_#{System.unique_integer([:positive])}",
           session_supervisor: supervisor,
           events: Minga.Events.default_registry()},
          id: :bg_crash_mgr
        )

      state = %{
        base
        | agent_connection: %{
            base.agent_connection
            | session_manager: manager,
              agent_ingest: ingest
          }
      }

      id_a = unique_id("home-bg-crash-a")
      id_b = unique_id("home-bg-crash-b")

      {:ok, ^id_a, session_a} =
        MingaAgent.SessionManager.start_session(manager,
          session_id: id_a,
          provider: HoldingTurnProvider,
          provider_opts: [model: "mock-model"],
          persist?: false,
          provider_restart_backoff_base_ms: 10
        )

      {:ok, ^id_b, session_b} =
        MingaAgent.SessionManager.start_session(manager,
          session_id: id_b,
          provider: HoldingTurnProvider,
          provider_opts: [model: "mock-model"],
          persist?: false
        )

      :ok = Session.subscribe(session_a, ingest)
      :ok = Session.subscribe(session_b, ingest)

      assert_receive {:agent_event, ^session_a,
                      {:connection_changed, %{provider_phase: :running}}}

      provider_a = Session.get_provider(session_a)
      assert is_pid(provider_a)

      conv_a =
        Conversation.attach(
          Conversation.new(id_a, UIState.set_model_name(UIState.new(), "mock-model")),
          session_a
        )

      conv_b =
        Conversation.attach(
          Conversation.new(id_b, UIState.set_model_name(UIState.new(), "mock-model")),
          session_b
        )

      # Arm and send the first Home draft in chat A.
      sent_a =
        state
        |> Conversations.open(conv_a)
        |> Conversations.open(conv_b)
        |> Conversations.open_in_split(id_a)
        |> MingaEditor.Agent.SessionFollowUp.run(
          id_a,
          session_a,
          {:home_prompt, "Home draft before crash"}
        )
        |> settle_through_editor()

      # Switch away to chat B before chat A's provider crashes.
      on_b = MingaEditor.Agent.ConversationWorkflow.open(sent_a, id_b)
      assert Conversations.focused_id(on_b) == id_b
      assert on_b.last_conversation == id_b

      # A background error on a conversation without pending_home_draft does not retain a draft error.
      unrelated_error =
        MingaEditor.Handlers.EventDispatcher.background_conversation_event(
          on_b,
          id_b,
          session_b,
          {:error, "Unrelated error"}
        )

      assert {:ok, %{restored_home_draft_error: nil}} = Conversations.fetch(unrelated_error, id_b)

      Process.exit(provider_a, :kill)

      assert_receive {:agent_event, ^session_a, {:error, crash_message}} = crash_event
      assert crash_message =~ "Agent provider crashed"

      {:noreply, after_bg_crash} = MingaEditor.handle_info(crash_event, on_b)

      assert {:ok,
              %{
                pending_home_draft: nil,
                pending_home_draft_session: nil,
                restored_home_draft_error: ^crash_message,
                ui: crashed_ui_a
              }} = Conversations.fetch(after_bg_crash, id_a)

      assert PromptBuffer.prompt_text(crashed_ui_a) == "Home draft before crash"

      # Use the replacement connection, not a :running event left from initial startup.
      assert_receive {:agent_event, ^session_a,
                      {:connection_changed, %{provider_phase: :running}}} =
                       recovered_conn

      recovered_provider = Session.get_provider(session_a)
      assert is_pid(recovered_provider) and recovered_provider != provider_a
      assert %{error: nil, display_status: :idle} = Session.editor_snapshot(session_a)

      {:noreply, after_bg_recovery} = MingaEditor.handle_info(recovered_conn, after_bg_crash)

      # Switch back to chat A and complete its arrival.
      returning = MingaEditor.Agent.ConversationWorkflow.open(after_bg_recovery, id_a)
      assert Conversations.focused_id(returning) == id_a

      returned =
        case returning.agent_connection.arrival do
          nil ->
            returning

          %{session: ^session_a, token: token} ->
            assert_receive {:agent_event, ^session_a, {:editor_arrival_ready, ^token, _capture}} =
                             arrival_msg

            {:noreply, arrived} = MingaEditor.handle_info(arrival_msg, returning)
            arrived
        end

      assert PromptBuffer.prompt_text(returned.workspace.agent_ui) == "Home draft before crash"

      assert MingaEditor.Shell.Traditional.State.agent(returned.shell_runtime.state).error ==
               crash_message

      assert returned.shell_runtime.state.notice.message == crash_message

      # Submitting the restored draft once the provider is healthy clears the retained error.
      resubmitted =
        returned
        |> AgentCommands.submit_prompt()
        |> settle_through_editor()

      assert resubmitted.agent_connection.turn_requests == %{}
      assert {:ok, %{restored_home_draft_error: nil}} = Conversations.fetch(resubmitted, id_a)

      assert MingaEditor.Shell.Traditional.State.agent(resubmitted.shell_runtime.state).error ==
               nil
    end

    test "settling or working events with restored_home_draft_error: nil preserve an unrelated agent.error",
         %{state: base} do
      session =
        start_supervised!(
          {Task, fn -> receive do: (:stop -> :ok) end},
          id: :preserve_agent_error_session
        )

      id = unique_id("preserve-error")
      conv = Conversation.attach(Conversation.new(id, UIState.new()), session)

      state =
        base
        |> Conversations.open(conv)
        |> Conversations.open_in_split(id)
        |> MingaEditor.Shell.Traditional.Workflow.install_agent_error("Existing agent error")

      assert {:ok, %{restored_home_draft_error: nil}} = Conversations.fetch(state, id)

      for event <- [
            :turn_aborted,
            :turn_completed,
            {:status_changed, :thinking},
            {:tool_executing, "tc1", "shell", %{}}
          ] do
        {:noreply, next} = MingaEditor.handle_info({:agent_event, session, event}, state)

        assert MingaEditor.Shell.Traditional.State.agent(next.shell_runtime.state).error ==
                 "Existing agent error"
      end

      send(session, :stop)
    end
  end

  describe "an Inline Ask seed into a started session" do
    test "does not wait for provider start and seeds once the session answers", %{state: state} do
      messages = [{:user, "What is this?"}, {:assistant, "It authenticates users."}]

      opened =
        AgentSession.start_conversation(state,
          session_start_hook_enabled?: false,
          follow_up: {:seed, messages}
        )

      provider = assert_provider_held()

      {elapsed, bound} = :timer.tc(fn -> AgentSessionStart.settle(opened) end)
      assert elapsed < @editor_budget_us
      session = MingaEditor.State.Conversations.session(bound)
      assert is_pid(session)

      HeldStartProvider.release(provider)
      _seeded = settle_through_editor(bound)

      assert inspect(Session.messages(session)) =~ "It authenticates users."
    end
  end

  @tag :tmp_dir
  test "Home send defers a held Native prefix count and completes once the count finishes", %{
    state: state,
    tmp_dir: dir
  } do
    owner = self()
    root = Path.join(dir, "project")
    store = Path.join(dir, "trusted-projects.json")
    File.mkdir_p!(Path.join(root, ".git"))
    uncounted_rule = "Slow rule for Home prefix count"
    File.write!(Path.join(root, "AGENTS.md"), "Initial rule.\n")

    {:ok, _canon, _digest} =
      Minga.Project.Consent.trust!(root, store_path: store, broadcast?: false)

    counter = fn texts, candidates, _tools, _reserve ->
      held? = Enum.any?(texts, &(&1 =~ uncounted_rule))
      if held?, do: send(owner, {:home_prefix_counting, self()})

      counts =
        for candidate <- candidates do
          candidate |> Enum.map_join("\n\n", &Enum.at(texts, &1)) |> byte_size() |> div(4)
        end

      receive do
        :count -> {:ok, %{counts: counts, context: 4_096}}
      after
        if(held?, do: :infinity, else: 0) -> {:ok, %{counts: counts, context: 4_096}}
      end
    end

    llm_client = fn model, messages, _opts ->
      send(owner, {:home_deferred_llm_request, model.id, messages})

      {:ok, metadata_handle} =
        ReqLLM.StreamResponse.MetadataHandle.start_link(fn ->
          %{usage: %{input_tokens: 1, output_tokens: 1}, finish_reason: :stop}
        end)

      {:ok,
       %ReqLLM.StreamResponse{
         stream: [
           ReqLLM.StreamChunk.text("Deferred reply"),
           ReqLLM.StreamChunk.meta(%{finish_reason: :stop, terminal?: true})
         ],
         metadata_handle: metadata_handle,
         cancel: fn -> :ok end,
         model: model,
         context: ReqLLM.Context.new(messages)
       }}
    end

    credential_opts = [
      config_dir: dir,
      oauth_path: Path.join(dir, "oauth.json"),
      env: %{}
    ]

    session =
      start_supervised!(
        {Session,
         provider: MingaAgent.Providers.Native,
         consent_store: store,
         provider_opts: [
           credential_opts: credential_opts,
           project_root: root,
           consent_store: store,
           apple_counter: counter,
           llm_client: llm_client,
           model_resolver_opts:
             MingaAgent.Test.ModelSelectionFixture.resolver_opts()
             |> Keyword.delete(:credential_snapshot)
             |> Keyword.put(:apple_availability_fn, fn -> {:ok, 4_096} end)
         ],
         persist?: false,
         hooks_enabled?: false,
         session_start_hook_enabled?: false,
         recover_interrupted_work?: false},
        id: :home_held_prefix_session
      )

    assert :ok = Session.set_model(session, "apple:system", Minga.Test.Call.timeout())
    Minga.Test.Call.replace_state(session, &%{&1 | prefix_count_wait: 10})
    File.write!(Path.join(root, "AGENTS.md"), "#{uncounted_rule} #{System.unique_integer()}.\n")

    {:ok, _canon, _digest} =
      Minga.Project.Consent.trust!(root, store_path: store, broadcast?: false)

    id = unique_id("home-held-prefix")
    conv = Conversation.attach(Conversation.new(id, UIState.new()), session)
    Session.subscribe(session)

    armed =
      state
      |> Conversations.open(conv)
      |> Conversations.open_in_split(id)
      |> MingaEditor.Agent.SessionFollowUp.run(id, session, {:home_prompt, "Deferred Home draft"})

    assert_receive {:home_prefix_counting, counter_pid}
    assert {:ok, %{pending_home_draft: "Deferred Home draft"}} = Conversations.fetch(armed, id)
    refute_receive {[:alias | _ref], _reply}, 50

    send(counter_pid, :count)
    settled = settle_through_editor(armed)

    assert settled.shell_runtime.state.notice.message == nil
    assert_receive {:home_deferred_llm_request, "system", messages}
    assert Enum.any?(messages, &(&1.role == :user))

    assert_receive {:agent_event, ^session, :turn_completed}
    assert_receive {:agent_event, ^session, {:status_changed, :idle}}

    {:noreply, after_idle} =
      MingaEditor.handle_info({:agent_event, session, {:status_changed, :idle}}, settled)

    assert {:ok, %{pending_home_draft: "Deferred Home draft"}} =
             Conversations.fetch(after_idle, id)

    {:noreply, final_state} =
      MingaEditor.handle_info({:agent_event, session, :turn_completed}, after_idle)

    assert {:ok, %{pending_home_draft: nil}} = Conversations.fetch(final_state, id)
  end

  @tag :tmp_dir
  test "provider crash during held Native prefix count while another chat is open preserves failure reason across provider recovery",
       %{state: base, tmp_dir: dir} do
    owner = self()
    root = Path.join(dir, "project")
    store = Path.join(dir, "trusted-projects.json")
    File.mkdir_p!(Path.join(root, ".git"))
    uncounted_rule = "Slow rule for admission crash"
    File.write!(Path.join(root, "AGENTS.md"), "Initial rule.\n")

    {:ok, _canon, _digest} =
      Minga.Project.Consent.trust!(root, store_path: store, broadcast?: false)

    counter = fn texts, candidates, _tools, _reserve ->
      held? = Enum.any?(texts, &(&1 =~ uncounted_rule))
      if held?, do: send(owner, {:admission_crash_prefix_counting, self()})

      counts =
        for candidate <- candidates do
          candidate |> Enum.map_join("\n\n", &Enum.at(texts, &1)) |> byte_size() |> div(4)
        end

      receive do
        :count -> {:ok, %{counts: counts, context: 4_096}}
      after
        if(held?, do: :infinity, else: 0) -> {:ok, %{counts: counts, context: 4_096}}
      end
    end

    credential_opts = [
      config_dir: dir,
      oauth_path: Path.join(dir, "oauth.json"),
      env: %{}
    ]

    {:ok, ingest} = start_supervised({MingaEditor.Agent.Ingest, editor: self()})

    state = %{
      base
      | agent_connection: %{base.agent_connection | agent_ingest: ingest}
    }

    session_a =
      start_supervised!(
        {Session,
         provider: MingaAgent.Providers.Native,
         consent_store: store,
         provider_opts: [
           credential_opts: credential_opts,
           project_root: root,
           consent_store: store,
           apple_counter: counter,
           model_resolver_opts:
             MingaAgent.Test.ModelSelectionFixture.resolver_opts()
             |> Keyword.delete(:credential_snapshot)
             |> Keyword.put(:apple_availability_fn, fn -> {:ok, 4_096} end)
         ],
         persist?: false,
         hooks_enabled?: false,
         session_start_hook_enabled?: false,
         recover_interrupted_work?: false,
         provider_restart_backoff_base_ms: 10},
        id: :home_held_prefix_crash_session_a
      )

    session_b =
      start_supervised!(
        {Session,
         provider: HoldingTurnProvider,
         provider_opts: [model: "mock-model"],
         persist?: false,
         hooks_enabled?: false,
         session_start_hook_enabled?: false,
         recover_interrupted_work?: false},
        id: :home_held_prefix_crash_session_b
      )

    assert :ok = Session.set_model(session_a, "apple:system", Minga.Test.Call.timeout())
    Minga.Test.Call.replace_state(session_a, &%{&1 | prefix_count_wait: 10})
    File.write!(Path.join(root, "AGENTS.md"), "#{uncounted_rule} #{System.unique_integer()}.\n")

    {:ok, _canon, _digest} =
      Minga.Project.Consent.trust!(root, store_path: store, broadcast?: false)

    id_a = unique_id("home-held-crash-a")
    id_b = unique_id("home-held-crash-b")
    conv_a = Conversation.attach(Conversation.new(id_a, UIState.new()), session_a)

    conv_b =
      Conversation.attach(
        Conversation.new(id_b, UIState.set_model_name(UIState.new(), "mock-model")),
        session_b
      )

    :ok = Session.subscribe(session_a, ingest)
    :ok = Session.subscribe(session_b, ingest)

    # Start the first Home send while prefix counting is held, then switch away to chat B.
    armed =
      state
      |> Conversations.open(conv_a)
      |> Conversations.open(conv_b)
      |> Conversations.open_in_split(id_a)
      |> MingaEditor.Agent.SessionFollowUp.run(
        id_a,
        session_a,
        {:home_prompt, "Held prefix draft"}
      )

    assert_receive {:admission_crash_prefix_counting, counter_pid}
    on_b = MingaEditor.Agent.ConversationWorkflow.open(armed, id_b)
    assert Conversations.focused_id(on_b) == id_b
    assert on_b.last_conversation == id_b

    # Kill session A's Native provider while admission is pending and chat B is open.
    provider_a = Session.get_provider(session_a)
    assert is_pid(provider_a)
    Process.exit(provider_a, :kill)

    # The pending follow-up reply arrives first, restoring the draft and clearing pending_home_draft.
    settled_reply = settle_through_editor(on_b)

    expected_reason = "Could not send prompt: the model was still starting"
    assert settled_reply.shell_runtime.state.notice.message == expected_reason

    # Chat B's active agent.error must stay untouched while chat A retains its restored draft error.
    assert MingaEditor.Shell.Traditional.State.agent(settled_reply.shell_runtime.state).error ==
             nil

    assert {:ok,
            %{
              pending_home_draft: nil,
              pending_home_draft_session: nil,
              restored_home_draft_error: ^expected_reason,
              ui: crashed_ui_a
            }} = Conversations.fetch(settled_reply, id_a)

    assert PromptBuffer.prompt_text(crashed_ui_a) == "Held prefix draft"

    crash_event = await_provider_crash(session_a)
    {:noreply, after_crash_event} = MingaEditor.handle_info(crash_event, settled_reply)

    assert_receive {:agent_event, ^session_a, {:display_status_changed, :idle}} = recovered_idle
    {:noreply, after_idle} = MingaEditor.handle_info(recovered_idle, after_crash_event)

    assert_receive {:agent_event, ^session_a, {:connection_changed, %{provider_phase: :running}}} =
                     recovered_conn

    recovered_provider = Session.get_provider(session_a)
    assert is_pid(recovered_provider) and recovered_provider != provider_a
    {:noreply, after_recovery} = MingaEditor.handle_info(recovered_conn, after_idle)

    # Dismiss the temporary notice while still on chat B (simulating notice timeout expiry).
    expired_on_b = MingaEditor.Shell.Traditional.NoticeWorkflow.dismiss(after_recovery)
    assert expired_on_b.shell_runtime.state.notice.message == nil
    assert %{error: nil, display_status: :idle} = Session.editor_snapshot(session_a)

    # Return to chat A after recovery: restored prompt, agent.error, and notice all show the reason.
    returning = MingaEditor.Agent.ConversationWorkflow.open(expired_on_b, id_a)
    assert Conversations.focused_id(returning) == id_a

    returned =
      case returning.agent_connection.arrival do
        nil ->
          returning

        %{session: ^session_a, token: token} ->
          assert_receive {:agent_event, ^session_a, {:editor_arrival_ready, ^token, _capture}} =
                           arrival_msg

          {:noreply, arrived} = MingaEditor.handle_info(arrival_msg, returning)
          arrived
      end

    assert PromptBuffer.prompt_text(returned.workspace.agent_ui) == "Held prefix draft"

    assert MingaEditor.Shell.Traditional.State.agent(returned.shell_runtime.state).error ==
             expected_reason

    assert returned.shell_runtime.state.notice.message == expected_reason

    # Clean up the parked counter task if still waiting.
    send(counter_pid, :count)
  end

  @tag :tmp_dir
  test "returning to chat while Native prefix count is held keeps pending_home_draft armed across :thinking arrival so provider refusal restores the prompt",
       %{state: base, tmp_dir: dir} do
    owner = self()
    root = Path.join(dir, "project")
    store = Path.join(dir, "trusted-projects.json")
    File.mkdir_p!(Path.join(root, ".git"))
    uncounted_rule = "Slow rule for return during admission"
    File.write!(Path.join(root, "AGENTS.md"), "Initial rule.\n")

    {:ok, _canon, _digest} =
      Minga.Project.Consent.trust!(root, store_path: store, broadcast?: false)

    counter = fn texts, candidates, _tools, _reserve ->
      held? = Enum.any?(texts, &(&1 =~ uncounted_rule))
      if held?, do: send(owner, {:admission_return_prefix_counting, self()})

      counts =
        for candidate <- candidates do
          candidate |> Enum.map_join("\n\n", &Enum.at(texts, &1)) |> byte_size() |> div(4)
        end

      receive do
        :count -> {:ok, %{counts: counts, context: 4_096}}
      after
        if(held?, do: :infinity, else: 0) -> {:ok, %{counts: counts, context: 4_096}}
      end
    end

    credential_opts = [
      config_dir: dir,
      oauth_path: Path.join(dir, "oauth.json"),
      env: %{}
    ]

    {:ok, ingest} = start_supervised({MingaEditor.Agent.Ingest, editor: self()})

    state = %{
      base
      | agent_connection: %{base.agent_connection | agent_ingest: ingest}
    }

    session_a =
      start_supervised!(
        {Session,
         provider: MingaAgent.Providers.Native,
         consent_store: store,
         provider_opts: [
           credential_opts: credential_opts,
           project_root: root,
           consent_store: store,
           apple_counter: counter,
           model_resolver_opts:
             MingaAgent.Test.ModelSelectionFixture.resolver_opts()
             |> Keyword.delete(:credential_snapshot)
             |> Keyword.put(:apple_availability_fn, fn -> {:ok, 4_096} end)
         ],
         persist?: false,
         hooks_enabled?: false,
         session_start_hook_enabled?: false,
         recover_interrupted_work?: false,
         provider_restart_backoff_base_ms: 5_000},
        id: :home_held_prefix_return_session_a
      )

    session_b =
      start_supervised!(
        {Session,
         provider: HoldingTurnProvider,
         provider_opts: [model: "mock-model"],
         persist?: false,
         hooks_enabled?: false,
         session_start_hook_enabled?: false,
         recover_interrupted_work?: false},
        id: :home_held_prefix_return_session_b
      )

    assert :ok = Session.set_model(session_a, "apple:system", Minga.Test.Call.timeout())
    Minga.Test.Call.replace_state(session_a, &%{&1 | prefix_count_wait: 10})
    File.write!(Path.join(root, "AGENTS.md"), "#{uncounted_rule} #{System.unique_integer()}.\n")

    {:ok, _canon, _digest} =
      Minga.Project.Consent.trust!(root, store_path: store, broadcast?: false)

    id_a = unique_id("home-return-admission-a")
    id_b = unique_id("home-return-admission-b")
    conv_a = Conversation.attach(Conversation.new(id_a, UIState.new()), session_a)

    conv_b =
      Conversation.attach(
        Conversation.new(id_b, UIState.set_model_name(UIState.new(), "mock-model")),
        session_b
      )

    :ok = Session.subscribe(session_a, ingest)
    :ok = Session.subscribe(session_b, ingest)

    armed =
      state
      |> Conversations.open(conv_a)
      |> Conversations.open(conv_b)
      |> Conversations.open_in_split(id_a)
      |> MingaEditor.Agent.SessionFollowUp.run(
        id_a,
        session_a,
        {:home_prompt, "Returned during admission draft"}
      )

    assert_receive {:admission_return_prefix_counting, counter_pid}

    # Switch to chat B, then return to chat A while prefix counting is still held (:thinking).
    on_b = MingaEditor.Agent.ConversationWorkflow.open(armed, id_b)
    drain_agent_events(session_a)

    assert %{status: :thinking, active_tools: []} = Session.editor_snapshot(session_a)

    returning = MingaEditor.Agent.ConversationWorkflow.open(on_b, id_a)

    returned =
      case returning.agent_connection.arrival do
        nil ->
          returning

        %{session: ^session_a, token: token} ->
          assert_receive {:agent_event, ^session_a, {:editor_arrival_ready, ^token, _capture}} =
                           arrival_msg

          {:noreply, arrived} = MingaEditor.handle_info(arrival_msg, returning)
          arrived
      end

    # Returning during admission must keep pending_home_draft armed.
    assert {:ok,
            %{
              pending_home_draft: "Returned during admission draft",
              pending_home_draft_session: ^session_a
            }} = Conversations.fetch(returned, id_a)

    # Now kill the provider before it ever receives the prompt.
    provider_a = Session.get_provider(session_a)
    assert is_pid(provider_a)
    Process.exit(provider_a, :kill)

    settled = settle_through_editor(returned)

    expected_reason = "Could not send prompt: the model was still starting"

    assert PromptBuffer.prompt_text(settled.workspace.agent_ui) ==
             "Returned during admission draft"

    assert settled.shell_runtime.state.notice.message == expected_reason

    assert {:ok,
            %{
              pending_home_draft: nil,
              restored_home_draft_error: ^expected_reason
            }} = Conversations.fetch(settled, id_a)

    send(counter_pid, :count)
  end

  test "accepted-send crash in the open chat publishes the failure notice alongside agent.error and restored draft, and arrival while recovering still publishes the notice",
       %{state: base} do
    {:ok, ingest} = start_supervised({MingaEditor.Agent.Ingest, editor: self()})
    supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one}, id: :fg_crash_sup)

    manager =
      start_supervised!(
        {MingaAgent.SessionManager,
         name: :"fg_crash_mgr_#{System.unique_integer([:positive])}",
         session_supervisor: supervisor,
         events: Minga.Events.default_registry()},
        id: :fg_crash_mgr
      )

    state = %{
      base
      | agent_connection: %{
          base.agent_connection
          | session_manager: manager,
            agent_ingest: ingest
        }
    }

    id_a = unique_id("home-fg-crash-a")
    id_b = unique_id("home-fg-crash-b")

    {:ok, ^id_a, session_a} =
      MingaAgent.SessionManager.start_session(manager,
        session_id: id_a,
        provider: HoldingTurnProvider,
        provider_opts: [model: "mock-model"],
        persist?: false,
        restart_backoff_base_ms: 5_000
      )

    {:ok, ^id_b, session_b} =
      MingaAgent.SessionManager.start_session(manager,
        session_id: id_b,
        provider: HoldingTurnProvider,
        provider_opts: [model: "mock-model"],
        persist?: false
      )

    :ok = Session.subscribe(session_a, ingest)
    :ok = Session.subscribe(session_b, ingest)

    conv_a =
      Conversation.attach(
        Conversation.new(id_a, UIState.set_model_name(UIState.new(), "mock-model")),
        session_a
      )

    conv_b =
      Conversation.attach(
        Conversation.new(id_b, UIState.set_model_name(UIState.new(), "mock-model")),
        session_b
      )

    sent_a =
      state
      |> Conversations.open(conv_a)
      |> Conversations.open(conv_b)
      |> Conversations.open_in_split(id_a)
      |> MingaEditor.Agent.SessionFollowUp.run(
        id_a,
        session_a,
        {:home_prompt, "Open chat draft"}
      )
      |> settle_through_editor()

    provider_a =
      Enum.reduce_while(1..20, nil, fn _attempt, _acc ->
        case Session.get_provider(session_a) do
          pid when is_pid(pid) ->
            {:halt, pid}

          nil ->
            Process.sleep(5)
            {:cont, nil}
        end
      end)

    assert is_pid(provider_a)
    Process.exit(provider_a, :kill)

    assert_receive {:agent_event, ^session_a, {:error, crash_message}} = crash_event
    assert crash_message =~ "Agent provider crashed"

    {:noreply, after_fg_crash} = MingaEditor.handle_info(crash_event, sent_a)

    assert PromptBuffer.prompt_text(after_fg_crash.workspace.agent_ui) == "Open chat draft"

    assert MingaEditor.Shell.Traditional.State.agent(after_fg_crash.shell_runtime.state).error ==
             crash_message

    assert after_fg_crash.shell_runtime.state.notice.message == crash_message

    # An unrelated SessionEventWorkflow.error when pending_home_draft is nil does not publish a notice.
    dismissed_b =
      after_fg_crash
      |> MingaEditor.Agent.ConversationWorkflow.open(id_b)
      |> MingaEditor.Shell.Traditional.NoticeWorkflow.dismiss()

    {:noreply, after_unrelated} =
      MingaEditor.handle_info({:agent_event, session_b, {:error, "Turn error on B"}}, dismissed_b)

    assert after_unrelated.shell_runtime.state.notice.message == nil

    # Returning to chat A while snapshot.error is still non-nil (provider recovering) still publishes the notice.
    assert %{error: recovering_error} = Session.editor_snapshot(session_a)
    assert is_binary(recovering_error)

    returning = MingaEditor.Agent.ConversationWorkflow.open(after_unrelated, id_a)

    returned =
      case returning.agent_connection.arrival do
        nil ->
          returning

        %{session: ^session_a, token: token} ->
          assert_receive {:agent_event, ^session_a, {:editor_arrival_ready, ^token, _capture}} =
                           arrival_msg

          {:noreply, arrived} = MingaEditor.handle_info(arrival_msg, returning)
          arrived
      end

    assert PromptBuffer.prompt_text(returned.workspace.agent_ui) == "Open chat draft"

    assert MingaEditor.Shell.Traditional.State.agent(returned.shell_runtime.state).error ==
             recovering_error

    assert returned.shell_runtime.state.notice.message == recovering_error
  end

  @tag :tmp_dir
  test "aborting a pre-send admission before it settles does not emit :turn_aborted and preserves draft recovery",
       %{state: state, tmp_dir: dir} do
    owner = self()
    root = Path.join(dir, "project")
    store = Path.join(dir, "trusted-projects.json")
    File.mkdir_p!(Path.join(root, ".git"))
    uncounted_rule = "Slow rule for cancelled admission"
    File.write!(Path.join(root, "AGENTS.md"), "Initial rule.\n")

    {:ok, _canon, _digest} =
      Minga.Project.Consent.trust!(root, store_path: store, broadcast?: false)

    counter = fn texts, candidates, _tools, _reserve ->
      held? = Enum.any?(texts, &(&1 =~ uncounted_rule))
      if held?, do: send(owner, {:admission_prefix_counting, self()})

      counts =
        for candidate <- candidates do
          candidate |> Enum.map_join("\n\n", &Enum.at(texts, &1)) |> byte_size() |> div(4)
        end

      receive do
        :count -> {:ok, %{counts: counts, context: 4_096}}
      after
        if(held?, do: :infinity, else: 0) -> {:ok, %{counts: counts, context: 4_096}}
      end
    end

    credential_opts = [
      config_dir: dir,
      oauth_path: Path.join(dir, "oauth.json"),
      env: %{}
    ]

    session =
      start_supervised!(
        {Session,
         provider: MingaAgent.Providers.Native,
         consent_store: store,
         provider_opts: [
           credential_opts: credential_opts,
           project_root: root,
           consent_store: store,
           apple_counter: counter,
           model_resolver_opts:
             MingaAgent.Test.ModelSelectionFixture.resolver_opts()
             |> Keyword.delete(:credential_snapshot)
             |> Keyword.put(:apple_availability_fn, fn -> {:ok, 4_096} end)
         ],
         persist?: false,
         hooks_enabled?: false,
         session_start_hook_enabled?: false,
         recover_interrupted_work?: false},
        id: :home_cancelled_admission_session
      )

    assert :ok = Session.set_model(session, "apple:system", Minga.Test.Call.timeout())
    Minga.Test.Call.replace_state(session, &%{&1 | prefix_count_wait: 10})
    File.write!(Path.join(root, "AGENTS.md"), "#{uncounted_rule} #{System.unique_integer()}.\n")

    {:ok, _canon, _digest} =
      Minga.Project.Consent.trust!(root, store_path: store, broadcast?: false)

    id = unique_id("home-cancelled-admission")
    conv = Conversation.attach(Conversation.new(id, UIState.new()), session)
    Session.subscribe(session)

    armed =
      state
      |> Conversations.open(conv)
      |> Conversations.open_in_split(id)
      |> MingaEditor.Agent.SessionFollowUp.run(
        id,
        session,
        {:home_prompt, "Cancelled admission draft"}
      )

    assert_receive {:admission_prefix_counting, _counter_pid}
    assert :ok = Session.abort(session)
    refute_receive {:agent_event, ^session, :turn_aborted}, 50

    settled = settle_through_editor(armed)
    assert {:ok, %{pending_home_draft: nil}} = Conversations.fetch(settled, id)

    assert PromptBuffer.prompt_text(settled.workspace.agent_ui) ==
             "Cancelled admission draft"
  end

  # The held provider must not block startup follow-up dispatch from source.
  @spec state(String.t()) :: MingaEditor.State.t()
  defp state(dir) do
    state = TestHelpers.base_state(rendering: :disabled)

    connection = AgentConnection.new(HeldStartProvider, test_pid: self())
    %{state | agent_connection: %{connection | session_manager: held_manager(dir)}}
  end

  defp pick_saved(state, saved) do
    choice = saved_choice(state, saved)
    assert is_map(choice)
    SessionsSidebarWorkflow.commit_entry(state, choice)
  end

  defp persisted_state do
    supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
    name = :"sessions_picker_#{System.unique_integer([:positive])}"

    manager =
      start_supervised!({MingaAgent.SessionManager, name: name, session_supervisor: supervisor})

    tasks = start_supervised!(Task.Supervisor)
    scheduler = start_supervised!({EffectScheduler, task_supervisor: tasks})
    :ok = EffectScheduler.attach(scheduler, self())
    state = TestHelpers.base_state(rendering: :disabled)
    connection = AgentConnection.new(Minga.Test.SessionMockProvider, [])

    %{
      state
      | agent_connection: %{connection | session_manager: manager},
        effect_scheduler: scheduler
    }
  end

  defp saved_choice(state, id) do
    saved = SessionsSidebarWorkflow.reconcile_saved_sessions()
    now = MingaEditor.Agent.TaskWorkflow.task_time(state)

    state
    |> SessionsSidebarBuilder.index(SessionsSidebarWorkflow.state(state), now, saved)
    |> Map.fetch!(:entries)
    |> Enum.find(&(&1.session_id == id))
  end

  defp await_restore(%{effect_scheduler: scheduler} = state) do
    assert_receive {:effect_result, ^scheduler,
                    %Outcome{request: %{handler: ConversationRestore}}} =
                     message

    {:noreply, restored} = MingaEditor.handle_info(message, state)
    restored
  end

  # The manager outlives a session the test kills and stops its sessions when the test ends.
  @spec held_manager(String.t()) :: pid()
  defp held_manager(dir) do
    test = self()

    spawn_link(fn ->
      Process.flag(:trap_exit, true)
      serve_starts(test, dir)
    end)
  end

  @spec serve_starts(pid(), String.t()) :: no_return()
  defp serve_starts(test, dir) do
    receive do
      {:"$gen_call", from, {:start_session, opts}} ->
        opts = Keyword.merge(opts, session_store_dir: dir, hooks_enabled?: false)
        {:ok, session} = Session.start_link(opts)
        GenServer.reply(from, {:ok, opts[:session_id], session})
        serve_starts(test, dir)

      {:EXIT, ^test, reason} ->
        exit(reason)

      {:EXIT, _session, _reason} ->
        serve_starts(test, dir)
    end
  end

  @spec assert_provider_held() :: pid()
  defp assert_provider_held do
    assert_receive {:provider_start_held, provider}
    provider
  end

  # Delivers the session's replies through the Editor's message handling until no follow-up is outstanding.
  @spec settle_through_editor(MingaEditor.State.t()) :: MingaEditor.State.t()
  defp settle_through_editor(
         %{
           agent_connection: %{session_follow_ups: follow_ups, turn_requests: turn_requests}
         } = state
       )
       when map_size(follow_ups) == 0 and map_size(turn_requests) == 0,
       do: state

  defp settle_through_editor(state) do
    receive do
      {[:alias | _ref], _reply} = reply ->
        {:noreply, state} = MingaEditor.handle_info(reply, state)
        settle_through_editor(state)
    after
      wait_timeout() -> flunk("expected the session's follow-up reply")
    end
  end

  defp save_record(dir, question) do
    id = unique_id("saved")
    on_exit(fn -> SessionStore.delete(id, dir) end)

    :ok =
      SessionStore.save(
        %{
          id: id,
          timestamp: DateTime.to_iso8601(DateTime.utc_now()),
          model_name: "test-model",
          messages: [{:user, question}, {:assistant, "reply"}],
          continuation: MingaAgent.Session.Continuation.new(),
          usage: %MingaAgent.TurnUsage{
            input: 1,
            output: 1,
            cache_read: 0,
            cache_write: 0,
            cost: 0.0
          }
        },
        dir
      )

    id
  end

  defp unique_id(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"

  defp legacy_record do
    id = unique_id("legacy")
    prompt = "legacy prompt #{id}"
    dir = SessionStore.sessions_dir()
    File.mkdir_p!(dir)
    path = Path.join(dir, id <> ".json")
    on_exit(fn -> File.rm(path) end)

    bytes =
      JSON.encode!(%{
        "id" => id,
        "timestamp" => "2026-01-01T00:00:00Z",
        "last_message_at" => "2026-01-01T00:00:00Z",
        "title" => id,
        "model_name" => "test-model",
        "provider_name" => "native",
        "messages" => [%{"type" => "user", "text" => prompt}],
        "usage" => %{}
      })

    File.write!(path, bytes)
    {id, path, bytes, prompt}
  end

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)

  # Consume earlier startup events in order so they cannot satisfy the later recovery assertions.
  defp await_provider_crash(session) do
    assert_receive {:agent_event, ^session, event} = message

    case event do
      {:error, "Agent provider crashed" <> _} -> message
      _ -> await_provider_crash(session)
    end
  end

  defp drain_agent_events(session) do
    receive do
      {:agent_event, ^session, _event} -> drain_agent_events(session)
    after
      0 -> :ok
    end
  end
end
