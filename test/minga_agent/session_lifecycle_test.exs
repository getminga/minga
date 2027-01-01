defmodule MingaAgent.SessionLifecycleTest do
  use Minga.Test.SessionCase, async: true

  alias Minga.Test.Call
  alias Minga.Test.HandledObserver
  alias Minga.Test.SessionDeferredMockProvider
  alias MingaAgent.Session.SubscriberLifecycle

  @moduletag share_session_artifacts: true

  @tag :tmp_dir
  test "a finished or stopped turn retires its live file cursor", %{tmp_dir: dir} do
    for outcome <- [:finish, :stop] do
      session = start_slow_turn()
      task = Session.session_id(session)
      path = Path.join(dir, "#{outcome}.txt")
      File.write!(path, "before")

      buffer =
        start_supervised!({Minga.Buffer.Process, file_path: path, swap_dir: dir}, id: make_ref())

      assert {:ok, _version} =
               Minga.Buffer.Process.replace_content_if_version(
                 buffer,
                 Minga.Buffer.version(buffer),
                 "after",
                 Minga.Buffer.EditSource.minga(task, "step")
               )

      assert Minga.Buffer.render_snapshot(buffer, 0, 0).minga_cursor == {task, {0, 5}}

      case outcome do
        :finish ->
          finish_slow_turn(session)

        :stop ->
          %{stop_target: target} = Session.editor_snapshot(session)
          assert :ok = Session.stop_turn(session, target)
      end

      refute Minga.Buffer.render_snapshot(buffer, 0, 0).minga_cursor
    end
  end

  describe "initial state" do
    test "starts idle with a system message and zero usage" do
      session = start_subscribed_session()
      assert Session.status(session) == :idle
      assert [{:system, text, :info}] = Session.messages(session)
      # The start time is a local clock time; tests pin the local zone to UTC.
      assert text =~ ~r/\ASession started · \d\d:\d\d:\d\d\z/

      usage = Session.usage(session)
      assert usage.input == 0
      assert usage.output == 0
      assert usage.cost == 0.0
    end

    test "stale provider starts cannot reactivate an idle session" do
      session = start_subscribed_session(Minga.Test.SessionContinuationProvider, test_pid: self())

      send_provider_event(session, %Event.AgentStart{})
      assert Session.status(session) == :idle
      assert {:error, :turn_not_stopped} = Session.continue(session)

      assert :ok = Session.send_prompt(session, "start turn")
      send_provider_event(session, %Event.AgentStart{})
      assert Session.status(session) == :thinking
    end

    test "failed continuation restores the prior terminal state and continue requires stopped" do
      session = start_test_session(provider: Minga.Test.StubProvider, provider_opts: [])

      send_provider_event(session, %Event.Error{message: "failed turn"})
      assert Session.status(session) == :error
      assert {:error, :turn_not_stopped} = Session.continue(session)
      assert Session.status(session) == :error

      assert :ok = Session.send_prompt(session, "stopped prompt")
      target = Session.editor_snapshot(session).stop_target
      assert :ok = Session.stop_turn(session, target)
      assert Session.status(session) == :stopped

      assert {:error, "Provider does not support continue"} = Session.continue(session)
      assert Session.status(session) == :stopped
    end

    test "failed prompt submission replaces the old error with the current refusal" do
      session =
        start_test_session(
          provider: Minga.Test.StubProvider,
          provider_opts: [send_prompt_result: {:error, :prompt_failed}]
        )

      send_provider_event(session, %Event.Error{message: "failed turn"})
      assert Session.editor_snapshot(session).error == "failed turn"

      assert {:error, :prompt_failed} = Session.send_prompt(session, "retry")
      assert Session.editor_snapshot(session).error =~ "prompt_failed"
      assert Session.status(session) == :error
    end
  end

  describe "remote attachment roles" do
    test "first subscriber is driver and later subscribers are viewers" do
      session = start_subscribed_session()
      viewer = idle_process()
      on_exit(fn -> Process.exit(viewer, :kill) end)

      assert Session.subscriber_role(session, self()) == :driver
      assert :ok = Session.subscribe(session, viewer)
      assert Session.subscriber_role(session, viewer) == :viewer
    end

    test "viewer cannot send prompts while driver can" do
      session = start_subscribed_session()
      viewer = idle_process()
      on_exit(fn -> Process.exit(viewer, :kill) end)

      assert :ok = Session.subscribe(session, viewer, role: :viewer)
      assert {:error, :not_driver} = Session.send_prompt_as(session, viewer, "nope")
    end

    test "driver role is vacated when the driver process dies" do
      session = start_test_session(provider: Minga.Test.SessionMockProvider, provider_opts: [])
      driver = idle_process()
      viewer = idle_process()

      on_exit(fn ->
        Process.exit(driver, :kill)
        Process.exit(viewer, :kill)
      end)

      assert :ok = Session.subscribe(session, driver, role: :driver)
      assert :ok = Session.subscribe(session, viewer, role: :viewer)

      Process.exit(driver, :kill)
      await_detached(session, driver)
      assert Session.subscriber_role(session, driver) == nil

      assert :ok = Session.claim_driver(session, viewer)
      assert Session.subscriber_role(session, viewer) == :driver
    end

    test "a driver attaching to a viewer-only session broadcasts the role change" do
      session = start_test_session(provider: Minga.Test.SessionMockProvider, provider_opts: [])
      old_driver = idle_process()
      new_driver = idle_process()

      on_exit(fn -> Process.exit(new_driver, :kill) end)

      assert :ok = Session.subscribe(session, old_driver, role: :driver)
      assert :ok = Session.subscribe(session, self(), role: :viewer)

      Process.exit(old_driver, :kill)
      await_detached(session, old_driver)

      assert :ok = Session.subscribe(session, new_driver, role: :driver)
      assert_receive {:agent_event, ^session, {:driver_changed, ^new_driver}}
      assert Session.subscriber_role(session, new_driver) == :driver
    end
  end

  describe "detached session lifecycle" do
    test "supervised sessions defer crash recovery to SessionManager" do
      spec = Session.child_spec(provider: Minga.Test.SessionMockProvider, provider_opts: [])

      assert spec.restart == :temporary
    end

    test "idle detached sessions are reclaimed after the configured timeout" do
      session =
        start_test_session(
          provider: Minga.Test.SessionMockProvider,
          provider_opts: [],
          idle_gc_timeout_ms: 60_000
        )

      client = idle_process()

      on_exit(fn -> Process.exit(client, :kill) end)

      assert :ok = Session.subscribe(session, client)

      ref = Process.monitor(session)
      assert :ok = Session.unsubscribe(session, client)
      timer_ref = reclaim_timer(session)
      send(session, {:timeout, timer_ref, :idle_gc})
      assert_receive {:DOWN, ^ref, :process, ^session, :normal}
    end

    @tag :tmp_dir
    test "idle detached sessions with persist?: false exit normally without writing", %{
      tmp_dir: dir
    } do
      bad_store_dir = Path.join(dir, "blocked-store")
      File.write!(bad_store_dir, "not a directory")

      session =
        start_test_session(
          provider: Minga.Test.SessionMockProvider,
          provider_opts: [],
          persist?: false,
          session_store_dir: bad_store_dir,
          idle_gc_timeout_ms: 60_000
        )

      client = idle_process()

      on_exit(fn -> Process.exit(client, :kill) end)

      assert :ok = Session.subscribe(session, client)

      ref = Process.monitor(session)
      assert :ok = Session.unsubscribe(session, client)
      timer_ref = reclaim_timer(session)
      send(session, {:timeout, timer_ref, :idle_gc})
      assert_receive {:DOWN, ^ref, :process, ^session, :normal}
      assert File.read!(bad_store_dir) == "not a directory"
    end

    @tag :tmp_dir
    test "sending a prompt while the idle timer is pending keeps the session alive", %{
      tmp_dir: dir
    } do
      session_store_dir = Path.join(dir, "idle-race")

      session =
        start_test_session(
          provider: SessionDeferredMockProvider,
          provider_opts: [test_pid: self()],
          session_store_dir: session_store_dir,
          idle_gc_timeout_ms: 60_000
        )

      client = idle_process()

      on_exit(fn -> Process.exit(client, :kill) end)

      assert :ok = Session.subscribe(session, client)
      assert :ok = Session.unsubscribe(session, client)
      timer_ref = reclaim_timer(session)
      ref = Process.monitor(session)

      assert :ok = Session.send_prompt(session, "keep working")
      provider = Session.get_provider(session)

      assert_receive {:deferred_provider_prompt_received, ^provider, "keep working"}

      send(session, {:timeout, timer_ref, :idle_gc})
      assert Session.status(session) == :thinking
      refute_received {:DOWN, ^ref, :process, ^session, :normal}

      assert :ok = SessionDeferredMockProvider.release_start(provider)
      assert Session.status(session) == :thinking

      assert :ok = SessionDeferredMockProvider.release_end(provider)
      assert Session.status(session) == :idle
      refute_received {:DOWN, ^ref, :process, ^session, :normal}
    end

    test "active plan-mode turns reschedule idle GC after finishing" do
      session =
        start_test_session(
          provider: Minga.Test.StubProvider,
          provider_opts: [],
          persist?: false,
          idle_gc_timeout_ms: 60_000
        )

      initial_timer = reclaim_timer(session)

      ref = Process.monitor(session)

      assert :ok = Session.enter_plan(session)
      assert :ok = Session.send_prompt(session, "start plan turn")
      send_provider_event(session, %Event.AgentStart{})

      send(session, {:timeout, initial_timer, :idle_gc})
      assert Session.status(session) == :plan
      refute_received {:DOWN, ^ref, :process, ^session, :normal}

      send_provider_event(session, %Event.AgentEnd{usage: nil})

      assert Session.status(session) == :plan
      finished_timer = reclaim_timer(session)
      send(session, {:timeout, finished_timer, :idle_gc})
      assert_receive {:DOWN, ^ref, :process, ^session, :normal}
    end

    test "active detached sessions are not reclaimed" do
      session =
        start_test_session(
          provider: Minga.Test.SessionSlowMockProvider,
          provider_opts: [],
          idle_gc_timeout_ms: 60_000
        )

      stale_timer = reclaim_timer(session)

      assert :ok = Session.subscribe(session)
      assert :ok = Session.send_prompt(session, "keep working")
      assert_receive {:agent_event, _, {:status_changed, :thinking}}
      assert :ok = Session.unsubscribe(session)

      send(session, {:timeout, stale_timer, :idle_gc})
      assert Session.status(session) == :thinking
    end

    test "active plan-mode turns are not reclaimed" do
      session =
        start_test_session(
          provider: Minga.Test.StubProvider,
          provider_opts: [],
          idle_gc_timeout_ms: 60_000
        )

      stale_timer = reclaim_timer(session)

      assert :ok = Session.enter_plan(session)
      assert :ok = Session.send_prompt(session, "start plan turn")
      send_provider_event(session, %Event.AgentStart{})
      Call.state(session)

      assert reclaim_timer(session) == nil
      ref = Process.monitor(session)

      send(session, {:timeout, stale_timer, :idle_gc})
      assert Session.status(session) == :plan
      refute_received {:DOWN, ^ref, :process, ^session, :normal}
    end

    test "stale idle GC messages are ignored after a client reconnects" do
      session =
        start_test_session(
          provider: Minga.Test.SessionMockProvider,
          provider_opts: [],
          idle_gc_timeout_ms: 60_000
        )

      assert :ok = Session.subscribe(session)
      assert :ok = Session.unsubscribe(session)
      stale_timer = reclaim_timer(session)
      assert :ok = Session.subscribe(session)

      send(session, {:timeout, stale_timer, :idle_gc})
      assert Session.status(session) == :idle
    end

    @tag :tmp_dir
    test "save_session failures are logged and retried with backoff", %{tmp_dir: dir} do
      bad_store_dir = Path.join(dir, "blocked-store")
      File.write!(bad_store_dir, "not a directory")

      session =
        start_test_session(
          provider: Minga.Test.SessionMockProvider,
          provider_opts: [],
          persist?: true,
          session_store_dir: bad_store_dir,
          idle_gc_timeout_ms: 60_000
        )

      ref = Process.monitor(session)

      send(session, :save_session)
      state = Call.state(session)

      assert state.persistence.timer != nil
      assert state.persistence.retry_count == 1
      refute_received {:DOWN, ^ref, :process, ^session, _}
    end

    @tag :tmp_dir
    test "idle detached sessions stay alive when persistence fails", %{tmp_dir: dir} do
      bad_store_dir = Path.join(dir, "blocked-store")
      File.write!(bad_store_dir, "not a directory")

      session =
        start_test_session(
          provider: Minga.Test.SessionMockProvider,
          provider_opts: [],
          persist?: true,
          session_store_dir: bad_store_dir,
          idle_gc_timeout_ms: 60_000
        )

      timer_ref = reclaim_timer(session)
      ref = Process.monitor(session)

      send(session, {:timeout, timer_ref, :idle_gc})
      assert is_reference(reclaim_timer(session))
      assert Session.status(session) == :idle
      assert is_pid(Session.get_provider(session))
      refute_received {:DOWN, ^ref, :process, ^session, _}
    end
  end

  describe "plan mode" do
    test "enter_plan sets status, broadcasts, and writes a system message" do
      session = start_subscribed_session()
      assert :ok = Session.enter_plan(session)
      assert Session.status(session) == :plan
      assert_receive {:agent_event, _, {:status_changed, :plan}}

      assert Enum.any?(Session.messages(session), fn
               {:system, text, :info} -> text =~ "Plan mode" and text =~ "/exec"
               _ -> false
             end)
    end

    test "enter_exec leaves plan mode and writes a system message" do
      session = start_subscribed_session()
      assert :ok = Session.enter_plan(session)
      assert :ok = Session.enter_exec(session)
      assert Session.status(session) == :idle
      assert_receive {:agent_event, _, {:status_changed, :plan}}
      assert_receive {:agent_event, _, {:status_changed, :idle}}

      assert Enum.any?(Session.messages(session), fn
               {:system, text, :info} -> text =~ "Execution mode" and text =~ "/plan"
               _ -> false
             end)
    end

    test "provider write tool is refused through a real plan-mode session" do
      registry = :"plan_tool_provider_#{System.unique_integer([:positive])}"
      start_supervised!({MingaAgent.Tool.Registry, name: registry})

      session =
        start_test_session(
          provider: Minga.Test.SessionPlanToolProvider,
          provider_opts: [parent: self(), registry: registry]
        )

      Session.subscribe(session)
      assert :ok = Session.enter_plan(session)
      assert :ok = Session.send_prompt(session, "write a file")

      assert_receive {:provider_tool_result, {:error, {:plan_mode_refused, message}}}

      assert message =~ "Plan mode"
      assert message =~ "write_file"
      assert message =~ "/exec"
      refute_received {:write_callback_called, _args}

      assert Enum.any?(Session.messages(session), fn
               {:system, text, :info} -> text == message
               _ -> false
             end)
    end

    test "plan mode survives provider events and abort" do
      session = start_subscribed_session()
      assert :ok = Session.enter_plan(session)
      assert :ok = Session.send_prompt(session, "plan work")

      events = [
        %Event.AgentStart{},
        %Event.ToolStart{tool_call_id: "tc", name: "read_file"},
        %Event.Error{message: "something broke"}
      ]

      for event <- events do
        send_provider_event(session, event)
        assert Session.status(session) == :plan
      end

      assert :ok = Session.abort(session)
      assert Session.status(session) == :plan
    end

    test "AgentEnd preserves plan mode status" do
      session = start_subscribed_session(Minga.Test.SessionSlowMockProvider)

      assert :ok = Session.enter_plan(session)
      assert :ok = Session.send_prompt(session, "hello")
      Minga.Test.SessionSlowMockProvider.proceed(Session.get_provider(session))
      assert_receive {:agent_event, _, :messages_changed}
      assert Session.status(session) == :plan
    end

    test "enter_exec is a no-op when not in plan mode" do
      session = start_subscribed_session()
      msg_count_before = length(Session.messages(session))
      assert :ok = Session.enter_exec(session)
      assert Session.status(session) == :idle
      assert length(Session.messages(session)) == msg_count_before
    end
  end

  describe "inline read-only safety" do
    test "hooks can be disabled for non-persistent inline sessions" do
      session =
        start_supervised!(
          {Session,
           provider: Minga.Test.StubProvider,
           persist?: false,
           hooks_enabled?: false,
           provider_opts: [provider: :test, model: "test"]},
          id: {:inline_hooks_disabled, make_ref()}
        )

      refute Session.persist?(session)
      refute Session.hooks_enabled?(session)
    end
  end

  describe "send_prompt/2" do
    test "adds messages, broadcasts stream events, and records usage" do
      session = start_subscribed_session()
      :ok = Session.send_prompt(session, "Hello!")

      assert_receive {:agent_event, _, {:status_changed, :thinking}}
      assert_receive {:agent_event, _, {:text_delta, "Hello "}}
      assert_receive {:agent_event, _, {:text_delta, "world!"}}
      assert_receive {:agent_event, _, {:status_changed, :idle}}

      messages = Session.messages(session)
      assert {:system, _, :info} = Enum.at(messages, 0)
      assert {:user, "Hello!"} = Enum.at(messages, 1)
      assert {:assistant, "Hello world!"} = Enum.at(messages, 2)
      assert Enum.any?(messages, &match?({:usage, %{input: 100, output: 50, cost: 0.01}}, &1))

      usage = Session.usage(session)
      assert usage.input == 100
      assert usage.output == 50
      assert usage.cost == 0.01
    end
  end

  test "Stop keeps the displayed turn's queue, says stopped and cannot stop its replacement" do
    session = start_subscribed_session(Minga.Test.SessionSlowMockProvider)
    assert :ok = Session.send_prompt(session, "First turn")
    assert %{stop_target: {_, _} = first} = Session.editor_snapshot(session)
    assert {:queued, :follow_up} = Session.queue_follow_up(session, "First pending prompt")
    assert :ok = Session.stop_turn(session, first)
    assert %{stop_target: nil} = Session.editor_snapshot(session)
    assert Session.status(session) == :stopped
    assert_receive {:agent_event, _, {:status_changed, :stopped}}
    assert Session.get_queued_messages(session) == {[], ["First pending prompt"]}
    assert Enum.any?(Session.messages(session), &match?({:system, "Stopped", :info}, &1))

    assert :ok = Session.send_prompt(session, "Replacement turn")
    assert %{stop_target: {_, _} = replacement} = Session.editor_snapshot(session)
    refute replacement == first
    refute Session.status(session) == :stopped

    assert {:error, :stale_turn} = Session.stop_turn(session, first)
    assert %{stop_target: ^replacement} = Session.editor_snapshot(session)
    assert :ok = Session.stop_turn(session, replacement)
    assert {:error, :stale_turn} = Session.stop_turn(session, replacement)
  end

  describe "abort/1" do
    test "is a clean no-op when idle or stopped and preserves partial response when active" do
      idle_session = start_subscribed_session()
      :ok = Session.send_prompt(idle_session, "Test")
      await_turn_complete()
      before_idle = Session.messages(idle_session)
      assert :ok = Session.abort(idle_session)
      assert Session.messages(idle_session) == before_idle
      assert Session.status(idle_session) == :idle

      active_session = start_slow_turn("Test")
      target = Session.editor_snapshot(active_session).stop_target
      assert :ok = Session.stop_turn(active_session, target)
      assert Session.status(active_session) == :stopped
      before_stopped = Session.messages(active_session)
      assert :ok = Session.abort(active_session)
      assert Session.messages(active_session) == before_stopped
      assert Session.status(active_session) == :stopped

      abort_session = start_slow_turn("Active test")
      assert :ok = Session.abort(abort_session)

      messages = Session.messages(abort_session)
      assert Enum.any?(messages, &match?({:assistant, _}, &1))
      assert Enum.any?(messages, &match?({:system, "Aborted", :info}, &1))
      assert Session.status(abort_session) == :idle
    end

    test "marks running tool calls as aborted" do
      session = start_subscribed_session(Minga.Test.SessionContinuationProvider, test_pid: self())
      assert :ok = Session.send_prompt(session, "run bash")
      # Admit a turn before injecting its provider event.
      send_provider_event(session, %Event.AgentStart{})

      send_provider_event(
        session,
        %Event.ToolStart{tool_call_id: "tc1", name: "bash", args: %{}}
      )

      # Session.messages is a call, so it's processed after the send above
      _ = Session.messages(session)

      :ok = Session.abort(session)
      refute_received {:agent_event, ^session, {:approval_resolved, _target, _resolution}}

      send_provider_event(session, %Event.ToolStart{
        tool_call_id: "tc-stale",
        name: "bash",
        args: %{}
      })

      assert Session.status(session) == :idle

      messages = Session.messages(session)

      tool =
        Enum.find(messages, fn
          {:tool_call, _} -> true
          _ -> false
        end)

      assert {:tool_call, tc} = tool
      assert tc.id == "tc1"
      assert tc.status == :error
      assert tc.result == "aborted"
      assert tc.is_error
    end
  end

  describe "new_session/1" do
    test "clears messages, resets status, and resets usage" do
      session = start_subscribed_session()
      :ok = Session.send_prompt(session, "First")
      await_turn_complete()
      assert Enum.count(Session.messages(session)) > 1

      :ok = Session.new_session(session)

      assert [{:system, text, :info}] = Session.messages(session)
      assert String.starts_with?(text, "Session cleared")
      assert Session.status(session) == :idle

      usage = Session.usage(session)
      assert usage.input == 0
      assert usage.cost == 0.0
    end
  end

  describe "set_model/2" do
    test "rejects model switch for non-Native providers without corrupting state" do
      session = start_subscribed_session()
      :ok = Session.send_prompt(session, "Hello before model switch")
      await_turn_complete()

      messages_before = Session.messages(session)
      assert Enum.count(messages_before) >= 3

      assert {:error, message} = Session.set_model(session, "openai:gpt-4o", Call.timeout())
      assert message =~ "Native provider"

      messages_after = Session.messages(session)
      # Rejected switch must not alter conversation state
      assert messages_before == messages_after
    end
  end

  describe "subscribe/unsubscribe" do
    test "stops receiving events after unsubscribe" do
      session = start_subscribed_session(SessionDeferredMockProvider, test_pid: self())
      assert_receive {:agent_event, ^session, {:credentials_status, :configured}}
      assert_receive {:agent_event, ^session, {:connection_changed, _snapshot}}
      assert_receive {:agent_event, ^session, {:transcript_activity, _id, _last_message_at}}

      assert :ok = Session.unsubscribe(session)
      assert :ok = Session.send_prompt(session, "Test")
      provider = Session.get_provider(session)
      assert_receive {:deferred_provider_prompt_received, ^provider, "Test"}
      assert :ok = SessionDeferredMockProvider.release_start(provider)
      assert :ok = SessionDeferredMockProvider.release_end(provider)
      assert Session.status(session) == :idle

      refute_received {:agent_event, ^session, _}
    end

    test "a subscriber that arrives during a turn learns which turn it can stop" do
      session =
        start_test_session(provider: Minga.Test.SessionSlowMockProvider, provider_opts: [])

      :ok = Session.send_prompt(session, "Work on this")
      :ok = Session.subscribe(session, self())

      assert_receive {:agent_event, ^session, {:stop_target_changed, {_record, _turn} = target}}
      assert :ok = Session.stop_turn(session, target)
    end

    test "a subscriber that arrives during a turn learns what the turn is doing" do
      session =
        start_test_session(provider: Minga.Test.SessionSlowMockProvider, provider_opts: [])

      :ok = Session.send_prompt(session, "Work on this")

      # The turn leaves :idle immediately when send_prompt starts it, before AgentStart arrives.
      assert HandledObserver.await_any([session], fn -> Session.status(session) != :idle end,
               message: "the turn never left :idle"
             )

      :ok = Session.subscribe(session, self())

      # The session sends it while subscribing, so it is already here when subscribe returns.
      assert_received {:agent_event, ^session, {:status_changed, status}}
      assert status != :idle
    end

    test "a subscriber that arrives at an idle session is told of no turn to stop" do
      session = start_subscribed_session()
      assert Session.status(session) == :idle
      assert_receive {:agent_event, ^session, {:connection_changed, _snapshot}}
      refute_received {:agent_event, ^session, {:stop_target_changed, _target}}
      refute_received {:agent_event, ^session, {:status_changed, _status}}
    end

    test "between send_prompt and AgentStart the session never reports idle and late subscribers see a busy status" do
      session =
        start_test_session(
          provider: SessionDeferredMockProvider,
          provider_opts: [test_pid: self()],
          persist?: false
        )

      assert Session.status(session) == :idle
      assert %{status: :idle, active_request_id: nil} = Session.metadata(session)

      assert :ok = Session.send_prompt(session, "Wait for start")
      provider = Session.get_provider(session)
      assert_receive {:deferred_provider_prompt_received, ^provider, "Wait for start"}

      assert Session.status(session) == :thinking

      assert %{status: :thinking, active_request_id: request_id} = Session.metadata(session)
      assert is_binary(request_id)

      assert %{status: :thinking, display_status: :thinking, stop_target: {_, ^request_id}} =
               Session.editor_snapshot(session)

      assert :ok = Session.subscribe(session, self())
      assert_received {:agent_event, ^session, {:status_changed, :thinking}}

      assert :ok = SessionDeferredMockProvider.release_start(provider)
      assert Session.status(session) == :thinking
      assert %{status: :thinking, active_request_id: ^request_id} = Session.metadata(session)

      assert :ok = SessionDeferredMockProvider.release_end(provider)
      assert Session.status(session) == :idle
      assert %{status: :idle, active_request_id: nil} = Session.metadata(session)
    end
  end

  describe "editor_snapshot/1" do
    test "includes active tool name while a tool is running" do
      session = start_subscribed_session(Minga.Test.SessionContinuationProvider, test_pid: self())
      assert :ok = Session.send_prompt(session, "read file")
      send_provider_event(session, %Event.AgentStart{})

      send_provider_event(
        session,
        %Event.ToolStart{tool_call_id: "tc1", name: "read_file", args: %{}}
      )

      snapshot = Session.editor_snapshot(session)

      assert snapshot.status == :tool_executing
      assert snapshot.active_tool_name == "read_file"

      send_provider_event(
        session,
        %Event.ToolEnd{
          tool_call_id: "tc1",
          name: "read_file",
          outcome: :complete,
          result: "contents"
        }
      )

      snapshot = Session.editor_snapshot(session)

      assert snapshot.active_tool_name == nil
    end

    test "keeps the next tool name active until every tool ends" do
      session = start_subscribed_session(Minga.Test.SessionContinuationProvider, test_pid: self())
      assert :ok = Session.send_prompt(session, "run tools")
      send_provider_event(session, %Event.AgentStart{})

      send_provider_event(
        session,
        %Event.ToolStart{tool_call_id: "tc1", name: "read_file", args: %{}}
      )

      send_provider_event(
        session,
        %Event.ToolStart{tool_call_id: "tc2", name: "shell", args: %{}}
      )

      snapshot = Session.editor_snapshot(session)
      assert snapshot.active_tool_name == "shell"

      send_provider_event(
        session,
        %Event.ToolEnd{
          tool_call_id: "tc1",
          name: "read_file",
          outcome: :complete,
          result: "contents"
        }
      )

      snapshot = Session.editor_snapshot(session)
      assert snapshot.active_tool_name == "shell"

      send_provider_event(
        session,
        %Event.ToolEnd{tool_call_id: "tc2", name: "shell", outcome: :complete, result: "output"}
      )

      snapshot = Session.editor_snapshot(session)
      assert snapshot.active_tool_name == nil
    end
  end

  describe "metadata/1" do
    test "returns idle session metadata before any user prompt" do
      session = start_subscribed_session()
      meta = Session.metadata(session)

      assert is_binary(meta.id)
      assert %DateTime{} = meta.created_at
      assert meta.message_count >= 1
      assert meta.cost == 0.0
      assert meta.status == :idle
      assert meta.first_prompt == nil
    end

    test "first_prompt returns first user message text" do
      session = start_subscribed_session()
      Session.send_prompt(session, "Hello there")
      assert_receive {:agent_event, _, :messages_changed}

      assert Session.metadata(session).first_prompt == "Hello there"
    end
  end

  # ── Queue API ──────────────────────────────────────────────────────────────
  defp reclaim_timer(session) do
    session
    |> Call.state()
    |> Map.fetch!(:subscriber_lifecycle)
    |> SubscriberLifecycle.reclaim_timer()
  end

  # The Session detaches a subscriber when it handles the runtime's DOWN, which no call can order
  # behind, so wait on the Session's handled messages instead.
  defp await_detached(session, subscriber) do
    HandledObserver.await(session, fn state ->
      SubscriberLifecycle.role(state.subscriber_lifecycle, subscriber) == nil
    end)
  end
end
