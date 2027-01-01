defmodule MingaAgent.SessionManagerTest do
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Minga.Test.Call
  alias Minga.Test.HandledObserver
  alias MingaAgent.EventLog
  alias MingaAgent.Providers.RecordingProvider
  alias MingaAgent.Session
  alias MingaAgent.Session.SubscriberLifecycle
  alias MingaAgent.SessionListing
  alias MingaAgent.SessionManager
  alias MingaAgent.SessionManager.SessionRestartedEvent
  alias MingaAgent.SessionManager.SessionStoppedEvent
  alias MingaAgent.SessionStore
  alias MingaAgent.Subagent.Handle

  setup context do
    session_supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one})

    # Start an isolated SessionManager and session supervisor per test.
    name = :"session_manager_#{System.unique_integer([:positive])}"

    events_registry =
      if context[:isolated_lifecycle_events] do
        registry = :"#{name}_events"
        start_supervised!({Minga.Events, name: registry})
        registry
      else
        Minga.Events.default_registry()
      end

    {:ok, manager} =
      SessionManager.start_link(
        name: name,
        session_supervisor: session_supervisor,
        events_registry: events_registry
      )

    Process.unlink(manager)

    on_exit(fn ->
      if Process.alive?(manager) do
        for %SessionListing{id: session_id} <- SessionManager.list_sessions(manager) do
          SessionManager.stop_session(manager, session_id)
        end

        GenServer.stop(manager)
      end
    end)

    %{manager: manager, session_supervisor: session_supervisor, events_registry: events_registry}
  end

  describe "start_session/2" do
    test "starts and stops sessions under the configured supervisor", %{
      manager: manager,
      session_supervisor: session_supervisor
    } do
      assert {:ok, session_id, pid} = SessionManager.start_session(manager, [])

      assert [{:undefined, ^pid, :worker, [Session]}] =
               DynamicSupervisor.which_children(session_supervisor)

      assert :ok = SessionManager.stop_session(manager, session_id)
      refute Process.alive?(pid)
      assert {:error, :not_found} = SessionManager.get_session(manager, session_id)
      assert [] = DynamicSupervisor.which_children(session_supervisor)
    end

    test "starts a session and returns a human-readable unique ID", %{manager: manager} do
      assert {:ok, session_id, pid} = SessionManager.start_session(manager, [])
      assert String.match?(session_id, ~r/^session-1-[0-9a-f]{8}$/)
      assert is_pid(pid)
      assert Process.alive?(pid)
    end

    test "increments the human-readable session ID prefix while keeping IDs unique", %{
      manager: manager
    } do
      {:ok, session_id1, _pid1} = SessionManager.start_session(manager, [])
      {:ok, session_id2, _pid2} = SessionManager.start_session(manager, [])
      {:ok, session_id3, _pid3} = SessionManager.start_session(manager, [])

      assert String.match?(session_id1, ~r/^session-1-[0-9a-f]{8}$/)
      assert String.match?(session_id2, ~r/^session-2-[0-9a-f]{8}$/)
      assert String.match?(session_id3, ~r/^session-3-[0-9a-f]{8}$/)

      assert Enum.uniq([session_id1, session_id2, session_id3]) == [
               session_id1,
               session_id2,
               session_id3
             ]
    end

    test "honors a supplied stable session id", %{manager: manager} do
      assert {:ok, "workdir-stable", pid} =
               SessionManager.start_session(manager, session_id: "workdir-stable")

      assert {:ok, ^pid} = SessionManager.get_session(manager, "workdir-stable")
    end

    test "start_or_get_session reuses an existing stable session", %{manager: manager} do
      assert {:ok, "workdir-stable", pid} =
               SessionManager.start_or_get_session(manager, "workdir-stable", [])

      assert {:ok, "workdir-stable", ^pid} =
               SessionManager.start_or_get_session(manager, "workdir-stable", [])
    end

    test "stable_session_id_for_workdir is deterministic" do
      id = SessionManager.stable_session_id_for_workdir("/tmp/my-project")
      assert id == SessionManager.stable_session_id_for_workdir("/tmp/my-project")
      assert String.starts_with?(id, "workdir-")
    end

    @tag :tmp_dir
    test "mints and persists a token before returning the session", %{
      manager: manager,
      tmp_dir: dir
    } do
      {:ok, session_id, pid} =
        SessionManager.start_session(manager, session_store_dir: dir)

      assert {:ok, token} = SessionManager.session_token(manager, session_id)
      assert is_binary(token)
      assert byte_size(token) > 20

      assert {:ok, ^token} =
               SessionStore.establish_remote_token(session_id, "replacement-token", dir)

      refute Map.has_key?(Call.state(pid), :remote_token)
    end

    @tag :tmp_dir
    test "keeps the existing remote_token option at the manager boundary", %{
      manager: manager,
      tmp_dir: dir
    } do
      session_id = "supplied-token"

      assert {:ok, ^session_id, pid} =
               SessionManager.start_session(manager,
                 session_id: session_id,
                 remote_token: "caller-token",
                 session_store_dir: dir
               )

      assert {:ok, "caller-token"} = SessionManager.session_token(manager, session_id)

      assert {:ok, "caller-token"} =
               SessionStore.establish_remote_token(session_id, "replacement-token", dir)

      refute Map.has_key?(Call.state(pid), :remote_token)
    end

    @tag :tmp_dir
    test "does not publish a token when durable identity cannot be established", %{
      manager: manager,
      tmp_dir: dir
    } do
      session_id = "blocked-token-store"
      sessions_dir = SessionStore.sessions_dir(dir)
      File.mkdir_p!(sessions_dir)
      File.write!(Path.join(sessions_dir, ".remote_tokens"), "blocks token directory")

      assert {:error, {:remote_token_persistence_failed, _reason}} =
               SessionManager.start_session(manager,
                 session_id: session_id,
                 session_store_dir: dir
               )

      assert {:error, :not_found} = SessionManager.get_session(manager, session_id)
    end

    @tag :tmp_dir
    test "migrates a legacy token and preserves it across transcript saves and manager recovery",
         %{
           manager: manager,
           session_supervisor: session_supervisor,
           tmp_dir: dir
         } do
      session_id = "workdir-stable"
      write_legacy_session(session_id, "persisted-token", dir)

      {:ok, ^session_id, pid} =
        SessionManager.start_or_get_session(manager, session_id,
          session_store_dir: dir,
          hooks_enabled?: false
        )

      assert {:ok, "persisted-token"} = SessionManager.session_token(manager, session_id)

      assert {:ok, "persisted-token"} =
               SessionStore.establish_remote_token(session_id, "replacement-token", dir)

      :ok = Session.add_system_message(pid, "persist transcript without broker identity", :info)
      send(pid, :save_session)

      assert {:system, "persist transcript without broker identity", :info} in Session.messages(
               pid
             )

      assert {:ok, transcript} = SessionStore.load(session_id, dir)
      refute Map.has_key?(transcript, :remote_token)

      assert {:system, "persist transcript without broker identity", :info} in transcript.messages
      refute File.read!(session_path(session_id, dir)) =~ "remote_token"

      :ok = SessionManager.stop_session(manager, session_id)
      GenServer.stop(manager)

      replacement_name = :"replacement_manager_#{System.unique_integer([:positive])}"

      {:ok, replacement_manager} =
        SessionManager.start_link(
          name: replacement_name,
          session_supervisor: session_supervisor
        )

      Process.unlink(replacement_manager)

      on_exit(fn ->
        if Process.alive?(replacement_manager) do
          SessionManager.stop_session(replacement_manager, session_id)
          GenServer.stop(replacement_manager)
        end
      end)

      assert {:ok, ^session_id, replacement_pid} =
               SessionManager.start_or_get_session(replacement_manager, session_id,
                 session_store_dir: dir,
                 hooks_enabled?: false
               )

      assert replacement_pid != pid

      assert {:ok, "persisted-token"} =
               SessionManager.session_token(replacement_manager, session_id)
    end

    @tag :tmp_dir
    test "fails closed when canonical remote identity is corrupt", %{
      manager: manager,
      tmp_dir: dir
    } do
      session_id = "token-corrupt-#{System.unique_integer([:positive])}"
      token_path = remote_token_path(session_id, dir)
      File.mkdir_p!(Path.dirname(token_path))
      File.write!(token_path, "42")

      assert {:error, {:remote_token_persistence_failed, _reason}} =
               SessionManager.start_session(manager,
                 session_id: session_id,
                 session_store_dir: dir
               )

      assert {:error, :not_found} = SessionManager.get_session(manager, session_id)
      assert File.read!(token_path) == "42"
    end
  end

  test "drain refuses new sessions and prompts while letting an active turn settle before stopping",
       %{manager: manager} do
    assert {:ok, busy_id, busy_pid} =
             SessionManager.start_session(manager,
               provider: Minga.Test.SessionSlowMockProvider,
               persist?: false
             )

    assert {:ok, idle_id, idle_pid} =
             SessionManager.start_session(manager,
               provider: Minga.Test.StubProvider,
               persist?: false
             )

    assert :ok = Session.send_prompt(busy_pid, "In-flight prompt")
    owner = self()
    :erlang.trace(manager, true, [:receive])

    try do
      assert {:ok, %{draining?: true, mode: :settle}} =
               SessionManager.drain(manager,
                 now?: false,
                 stop_fun: fn -> send(owner, :drain_stopped) end
               )

      assert_receive {:trace, ^manager, :receive, {:session_drain_state, ^busy_id, true}}
      assert_receive {:trace, ^manager, :receive, {:session_drain_state, ^idle_id, false}}

      assert %{drain: %{pending: pending, stopped?: false}} = Call.state(manager)
      assert pending == MapSet.new([busy_id])
      assert %{draining?: true, active_tasks: 1} = SessionManager.status(manager)
      assert {:error, :draining} = SessionManager.start_session(manager, [])
      assert {:error, :draining} = SessionManager.start_or_get_session(manager, "new", [])
      assert {:error, :draining} = Session.send_prompt(idle_pid, "Should be rejected")

      assert :ok = Minga.Test.SessionSlowMockProvider.proceed(Session.get_provider(busy_pid))
      assert_receive :drain_stopped
    after
      :erlang.trace(manager, false, [:receive])
    end
  end

  describe "stop_session/2" do
    test "stops an existing session", %{manager: manager} do
      {:ok, session_id, pid} = SessionManager.start_session(manager, [])
      assert Process.alive?(pid)

      assert :ok = SessionManager.stop_session(manager, session_id)
      refute Process.alive?(pid)
    end

    test "returns error for unknown session ID", %{manager: manager} do
      assert {:error, :not_found} = SessionManager.stop_session(manager, "nonexistent")
    end
  end

  describe "get_session/2" do
    test "returns pid for known session", %{manager: manager} do
      {:ok, session_id, pid} = SessionManager.start_session(manager, [])
      assert {:ok, ^pid} = SessionManager.get_session(manager, session_id)
    end

    test "returns error for unknown session", %{manager: manager} do
      assert {:error, :not_found} = SessionManager.get_session(manager, "nope")
    end
  end

  describe "session_id_for_pid/2" do
    test "returns session ID for known pid", %{manager: manager} do
      {:ok, session_id, pid} = SessionManager.start_session(manager, [])
      assert {:ok, ^session_id} = SessionManager.session_id_for_pid(manager, pid)
    end

    test "returns error for unknown pid", %{manager: manager} do
      assert {:error, :not_found} = SessionManager.session_id_for_pid(manager, self())
    end
  end

  describe "list_sessions/1" do
    test "returns empty list when no sessions", %{manager: manager} do
      assert [] = SessionManager.list_sessions(manager)
    end

    test "returns all active sessions", %{manager: manager} do
      {:ok, id1, pid1} = SessionManager.start_session(manager, [])
      {:ok, id2, pid2} = SessionManager.start_session(manager, [])

      sessions = SessionManager.list_sessions(manager)
      assert Enum.count(sessions) == 2

      ids = Enum.map(sessions, & &1.id)
      pids = Enum.map(sessions, & &1.pid)

      assert id1 in ids
      assert id2 in ids
      assert pid1 in pids
      assert pid2 in pids
    end

    test "keeps a timed-out registration and restores its metadata on a later query", %{
      manager: manager
    } do
      Minga.Events.subscribe(:agent_session_restarted)
      {:ok, slow_id, slow_pid} = SessionManager.start_session(manager, [])
      {:ok, healthy_id, healthy_pid} = SessionManager.start_session(manager, [])
      :ok = :sys.suspend(slow_pid)

      on_exit(fn ->
        if Process.info(slow_pid, :status) == {:status, :suspended}, do: :sys.resume(slow_pid)
      end)

      Call.replace_state(manager, &%{&1 | metadata_listing_timeout: 500})
      listings = SessionManager.list_sessions(manager)

      assert %SessionListing{
               id: ^slow_id,
               pid: ^slow_pid,
               details: {:unavailable, :timeout}
             } = Enum.find(listings, &(&1.id == slow_id))

      assert %SessionListing{
               id: ^healthy_id,
               pid: ^healthy_pid,
               details: {:available, healthy_metadata}
             } = Enum.find(listings, &(&1.id == healthy_id))

      assert healthy_metadata.id == healthy_id
      assert {:ok, ^slow_pid} = SessionManager.get_session(manager, slow_id)

      refute_received {:minga_event, :agent_session_restarted,
                       %SessionRestartedEvent{session_id: ^slow_id}}

      :ok = :sys.resume(slow_pid)

      assert %SessionListing{
               id: ^slow_id,
               pid: ^slow_pid,
               details: {:available, restored_metadata}
             } =
               manager
               |> SessionManager.list_sessions()
               |> Enum.find(&(&1.id == slow_id))

      assert restored_metadata.id == slow_id
    end

    test "marks conflicting session-owned metadata as invalid without changing registration", %{
      manager: manager
    } do
      {:ok, session_id, pid} = SessionManager.start_session(manager, [])
      metadata = Session.metadata(pid)

      listing = SessionListing.available(session_id, pid, %{metadata | id: "different-id"})

      assert %SessionListing{
               id: ^session_id,
               pid: ^pid,
               details: {:unavailable, :invalid_details}
             } = listing

      assert %SessionListing{details: {:unavailable, :invalid_details}} =
               SessionListing.available(session_id, pid, %{id: session_id})

      assert {:ok, ^pid} = SessionManager.get_session(manager, session_id)
    end
  end

  describe "abort/2" do
    test "returns error for unknown session", %{manager: manager} do
      assert {:error, :not_found} = SessionManager.abort(manager, "unknown")
    end
  end

  describe "abort/3" do
    test "an abort naming a finished turn cannot stop the turn that replaced it", %{
      manager: manager
    } do
      {:ok, session_id, _pid} =
        SessionManager.start_session(manager,
          provider: Minga.Test.SessionSlowMockProvider,
          provider_opts: [],
          persist?: false
        )

      assert :ok = SessionManager.send_prompt(manager, session_id, "first turn")
      first = active_request_id(manager, session_id)
      assert is_binary(first)
      assert :ok = SessionManager.abort(manager, session_id, first)
      assert active_request_id(manager, session_id) == nil

      assert :ok = SessionManager.send_prompt(manager, session_id, "replacement turn")
      replacement = active_request_id(manager, session_id)
      refute replacement in [nil, first]

      # The Stop meant for the first turn arrives late and must leave the replacement running.
      assert {:error, :stale_turn} = SessionManager.abort(manager, session_id, first)
      # The listing reports a request only while its turn is running.
      assert active_request_id(manager, session_id) == replacement

      # Without a request id, the abort stops whatever is running.
      assert :ok = SessionManager.abort(manager, session_id, nil)
      assert active_request_id(manager, session_id) == nil
      assert {:error, :not_found} = SessionManager.abort(manager, "unknown", replacement)
    end

    test "session descriptions never report idle while active_request_id is set before AgentStart",
         %{manager: manager} do
      {:ok, session_id, pid} =
        SessionManager.start_session(manager,
          provider: Minga.Test.SessionDeferredMockProvider,
          provider_opts: [test_pid: self()],
          persist?: false
        )

      assert [%{session_id: ^session_id, status: :idle, active_request_id: nil}] =
               MingaAgent.Introspection.describe_sessions(manager)

      assert :ok = SessionManager.send_prompt(manager, session_id, "held before AgentStart")
      provider = Session.get_provider(pid)
      assert_receive {:deferred_provider_prompt_received, ^provider, "held before AgentStart"}

      assert [%{session_id: ^session_id, status: :thinking, active_request_id: request_id}] =
               MingaAgent.Introspection.describe_sessions(manager)

      assert is_binary(request_id)

      assert :ok = Minga.Test.SessionDeferredMockProvider.release_start(provider)

      assert [%{session_id: ^session_id, status: :thinking, active_request_id: ^request_id}] =
               MingaAgent.Introspection.describe_sessions(manager)

      assert :ok = Minga.Test.SessionDeferredMockProvider.release_end(provider)

      assert [%{session_id: ^session_id, status: :idle, active_request_id: nil}] =
               MingaAgent.Introspection.describe_sessions(manager)
    end
  end

  describe "stop_session_by_pid/2" do
    test "stops a session by its PID", %{manager: manager} do
      {:ok, session_id, pid} = SessionManager.start_session(manager, [])
      assert Process.alive?(pid)

      assert :ok = SessionManager.stop_session_by_pid(manager, pid)
      refute Process.alive?(pid)

      assert {:error, :not_found} = SessionManager.get_session(manager, session_id)
    end

    test "announces the explicit stop so pid holders can drop the dead session", %{
      manager: manager
    } do
      Minga.Events.subscribe(:agent_session_stopped)
      {:ok, session_id, pid} = SessionManager.start_session(manager, persist?: false)

      assert :ok = SessionManager.stop_session_by_pid(manager, pid)

      assert_receive {:minga_event, :agent_session_stopped,
                      %SessionStoppedEvent{session_id: ^session_id, pid: ^pid, reason: :shutdown}}
    end

    test "stopping a live session reserves its ID until registered effects exit", %{
      manager: manager
    } do
      {:ok, session_id, session_pid} =
        SessionManager.start_session(manager,
          provider: Minga.Test.SessionMockProvider,
          provider_opts: [],
          persist?: false
        )

      provider_pid = Session.get_provider(session_pid)
      assert is_pid(provider_pid)

      worker_pid =
        spawn(fn ->
          receive do
            :stop -> :ok
          end
        end)

      assert :ok =
               SessionManager.register_effect_workers(
                 manager,
                 session_pid,
                 provider_pid,
                 [worker_pid]
               )

      provider_ref = Process.monitor(provider_pid)
      worker_ref = Process.monitor(worker_pid)

      assert :ok = SessionManager.stop_session_by_pid(manager, session_pid)
      assert_receive {:DOWN, ^provider_ref, :process, ^provider_pid, _reason}

      assert {:error, :restart_pending} =
               SessionManager.start_session(manager, session_id: session_id)

      send(worker_pid, :stop)
      assert_receive {:DOWN, ^worker_ref, :process, ^worker_pid, :normal}
      Call.state(manager)

      assert {:error, :not_found} = SessionManager.get_session(manager, session_id)
    end

    test "returns error for unknown pid", %{manager: manager} do
      assert {:error, :not_found} = SessionManager.stop_session_by_pid(manager, self())
    end
  end

  describe "session DOWN monitoring" do
    @tag :isolated_lifecycle_events
    @tag :tmp_dir
    test "stopping a crashed session during restart backoff announces an explicit stop", %{
      manager: manager,
      events_registry: events,
      tmp_dir: dir
    } do
      Minga.Events.subscribe(:agent_session_stopped, registry: events)
      Minga.Events.subscribe(:agent_session_restarted, registry: events)

      session_opts =
        [restart_backoff_base_ms: 120_000, restart_backoff_max_ms: 120_000] ++
          isolated_session_opts(events, dir)

      assert {:ok, session_id, session_pid} =
               SessionManager.start_session(manager, session_opts)

      assert :ok = observe_restart_timer(manager, session_id, self())
      crash_session(manager, session_pid)
      assert_receive {:restart_timer, ^session_id, token}

      refute_received {:minga_event, :agent_session_stopped,
                       %SessionStoppedEvent{session_id: ^session_id}}

      assert :ok = SessionManager.stop_session(manager, session_id)

      assert_received {:minga_event, :agent_session_stopped,
                       %SessionStoppedEvent{
                         session_id: ^session_id,
                         pid: ^session_pid,
                         reason: :shutdown
                       }}

      # Simulate the timer firing just before it was canceled.
      send(manager, {:restart_session, session_id, token})
      assert {:error, :not_found} = SessionManager.stop_session(manager, session_id)

      refute_received {:minga_event, :agent_session_stopped,
                       %SessionStoppedEvent{session_id: ^session_id}}

      refute_received {:minga_event, :agent_session_restarted,
                       %SessionRestartedEvent{session_id: ^session_id}}
    end

    test "does not restart a crashed session until its provider and effect workers exit", %{
      manager: manager
    } do
      Minga.Events.subscribe(:agent_session_restarted)
      session_id = "provider-drain-#{System.unique_integer([:positive])}"

      assert {:ok, ^session_id, session_pid} =
               SessionManager.start_session(manager,
                 session_id: session_id,
                 restart_backoff_base_ms: 1,
                 restart_backoff_max_ms: 1
               )

      MingaAgent.Session.get_provider(session_pid)
      Call.state(manager)

      provider_pid =
        spawn(fn ->
          receive do
            :stop -> :ok
          end
        end)

      worker_pid =
        spawn(fn ->
          receive do
            :stop -> :ok
          end
        end)

      Call.replace_state(manager, fn state ->
        Map.update!(state, :sessions, fn sessions ->
          Map.update!(sessions, session_id, fn entry ->
            %{
              entry
              | provider_pid: provider_pid,
                provider_monitor_ref: Process.monitor(provider_pid)
            }
          end)
        end)
      end)

      assert :ok =
               SessionManager.register_effect_workers(
                 manager,
                 session_pid,
                 provider_pid,
                 [worker_pid]
               )

      crash_session(manager, session_pid)

      Call.state(manager)

      assert {:error, :restart_pending} =
               SessionManager.start_session(manager, session_id: session_id)

      send(provider_pid, :stop)
      Call.state(manager)

      assert {:error, :restart_pending} =
               SessionManager.start_session(manager, session_id: session_id)

      refute_receive {:minga_event, :agent_session_restarted,
                      %SessionRestartedEvent{session_id: ^session_id}},
                     20

      send(worker_pid, :stop)

      assert_receive {
        :minga_event,
        :agent_session_restarted,
        %SessionRestartedEvent{
          session_id: ^session_id,
          old_pid: ^session_pid,
          new_pid: new_pid,
          reason: :killed
        }
      }

      assert {:ok, ^new_pid} = SessionManager.get_session(manager, session_id)
    end

    test "a late worker registration cancels a queued restart until the generation drains", %{
      manager: manager
    } do
      Minga.Events.subscribe(:agent_session_restarted)
      session_id = "late-worker-#{System.unique_integer([:positive])}"

      assert {:ok, ^session_id, session_pid} =
               SessionManager.start_session(manager,
                 session_id: session_id,
                 provider: RecordingProvider,
                 provider_opts: [],
                 persist?: false,
                 restart_backoff_base_ms: 120_000,
                 restart_backoff_max_ms: 120_000
               )

      provider_pid = Session.get_provider(session_pid)
      assert is_pid(provider_pid)

      Call.replace_state(manager, fn state ->
        Map.update!(state, :sessions, fn sessions ->
          Map.update!(sessions, session_id, fn entry ->
            if is_reference(entry.provider_monitor_ref) do
              Process.demonitor(entry.provider_monitor_ref, [:flush])
            end

            %{entry | provider_pid: nil, provider_monitor_ref: nil}
          end)
        end)
      end)

      worker_pid =
        spawn(fn ->
          receive do
            :stop -> :ok
          end
        end)

      worker_ref = Process.monitor(worker_pid)
      assert :ok = observe_restart_timer(manager, session_id, self())
      crash_session(manager, session_pid)
      assert_receive {:restart_timer, ^session_id, original_token}

      assert :ok =
               SessionManager.register_effect_workers(
                 manager,
                 session_pid,
                 provider_pid,
                 [worker_pid]
               )

      assert is_nil(Call.state(manager).sessions[session_id].restart_state.timer_token)

      # A timeout already enqueued before cancellation must not start a replacement.
      send(manager, {:restart_session, session_id, original_token})

      assert {:error, :restart_pending} =
               SessionManager.start_session(manager, session_id: session_id)

      refute_received {:minga_event, :agent_session_restarted,
                       %SessionRestartedEvent{session_id: ^session_id}}

      assert :ok = observe_restart_timer(manager, session_id, self())
      send(worker_pid, :stop)
      assert_receive {:DOWN, ^worker_ref, :process, ^worker_pid, :normal}
      assert_receive {:restart_timer, ^session_id, next_token}
      refute next_token == original_token
      send(manager, {:restart_session, session_id, next_token})

      assert_receive {
        :minga_event,
        :agent_session_restarted,
        %SessionRestartedEvent{session_id: ^session_id, new_pid: new_pid}
      }

      assert {:ok, ^new_pid} = SessionManager.get_session(manager, session_id)
    end

    @tag :isolated_lifecycle_events
    @tag :tmp_dir
    test "stopping a restart-pending session keeps its ID reserved until the provider exits", %{
      manager: manager,
      events_registry: events,
      tmp_dir: dir
    } do
      Minga.Events.subscribe(:agent_session_stopped, registry: events)
      Minga.Events.subscribe(:agent_session_restarted, registry: events)
      session_id = "stopped-provider-drain-#{System.unique_integer([:positive])}"
      session_opts = [session_id: session_id] ++ isolated_session_opts(events, dir)

      assert {:ok, ^session_id, session_pid} =
               SessionManager.start_session(manager, session_opts)

      # Finish initial provider attachment before installing the controlled draining provider.
      Session.get_provider(session_pid)
      Call.state(manager)

      provider_pid =
        spawn(fn ->
          receive do
            :stop -> :ok
          end
        end)

      on_exit(fn -> send(provider_pid, :stop) end)

      Call.replace_state(manager, fn state ->
        Map.update!(state, :sessions, fn sessions ->
          Map.update!(sessions, session_id, fn entry ->
            %{
              entry
              | provider_pid: provider_pid,
                provider_monitor_ref: Process.monitor(provider_pid)
            }
          end)
        end)
      end)

      crash_session(manager, session_pid)

      HandledObserver.await(manager, fn state ->
        match?(%{restart_state: %{old_pid: ^session_pid}}, state.sessions[session_id])
      end)

      assert :ok = SessionManager.stop_session(manager, session_id)

      assert_received {:minga_event, :agent_session_stopped,
                       %SessionStoppedEvent{
                         session_id: ^session_id,
                         pid: ^session_pid,
                         reason: :shutdown
                       }}

      assert :ok = SessionManager.stop_session(manager, session_id)

      assert {:error, :restart_pending} =
               SessionManager.start_session(manager, session_opts)

      provider_ref = Process.monitor(provider_pid)
      send(provider_pid, :stop)
      assert_receive {:DOWN, ^provider_ref, :process, ^provider_pid, :normal}
      assert :ok = SessionManager.await_stopped(manager, session_id)

      refute_received {:minga_event, :agent_session_stopped,
                       %SessionStoppedEvent{session_id: ^session_id}}

      refute_received {:minga_event, :agent_session_restarted,
                       %SessionRestartedEvent{session_id: ^session_id}}

      assert {:error, :not_found} = SessionManager.get_session(manager, session_id)

      assert {:ok, ^session_id, _new_pid} =
               SessionManager.start_session(manager, session_opts)
    end

    test "a session that dies during metadata lookup is listed under its old registration and restarted only by its matching monitor",
         %{manager: manager} do
      Minga.Events.subscribe(:agent_session_restarted)
      session_id = "metadata-death-#{System.unique_integer([:positive])}"

      assert {:ok, ^session_id, old_pid} =
               SessionManager.start_session(manager,
                 session_id: session_id,
                 provider: Minga.Test.StubProvider,
                 persist?: false,
                 restart_backoff_base_ms: 120_000,
                 restart_backoff_max_ms: 120_000
               )

      owner = self()
      :ok = observe_restart_timer(manager, session_id, owner)

      # Install the crash trigger from the manager so its monitor precedes the metadata call.
      Call.replace_state(manager, fn state ->
        :ok = :sys.install(old_pid, {&crash_on_metadata/3, nil})
        state
      end)

      assert %SessionListing{
               id: ^session_id,
               pid: ^old_pid,
               details: {:unavailable, :unreachable}
             } =
               manager
               |> SessionManager.list_sessions()
               |> Enum.find(&(&1.id == session_id))

      token =
        receive do
          {:restart_timer, ^session_id, token} -> token
        end

      send(manager, {:restart_session, session_id, token})

      assert {:ok, new_pid} = SessionManager.get_session(manager, session_id)
      refute new_pid == old_pid

      assert_received {:minga_event, :agent_session_restarted,
                       %SessionRestartedEvent{
                         session_id: ^session_id,
                         old_pid: ^old_pid,
                         new_pid: ^new_pid,
                         reason: :killed
                       }}

      send(manager, {:DOWN, make_ref(), :process, new_pid, :killed})
      Call.state(manager)
      assert {:ok, ^new_pid} = SessionManager.get_session(manager, session_id)
    end

    @tag :tmp_dir
    test "a crashed task's cursor retires before the same session id restarts", %{
      manager: manager,
      tmp_dir: dir
    } do
      session_id = "restart-cursor-#{System.unique_integer([:positive])}"

      assert {:ok, ^session_id, pid} =
               SessionManager.start_session(manager, session_id: session_id)

      path = Path.join(dir, "cursor.txt")
      File.write!(path, "before")

      buffer =
        start_supervised!({Minga.Buffer.Process, file_path: path, swap_dir: dir}, id: make_ref())

      assert {:ok, _} =
               Minga.Buffer.Process.replace_content_if_version(
                 buffer,
                 Minga.Buffer.version(buffer),
                 "after",
                 Minga.Buffer.EditSource.minga(session_id, "step")
               )

      assert Minga.Buffer.render_snapshot(buffer, 0, 0).minga_cursor == {session_id, {0, 5}}

      restart = crash_and_wait_for_restart(manager, session_id, pid)
      assert restart != pid
      refute Minga.Buffer.render_snapshot(buffer, 0, 0).minga_cursor
    end

    test "restarts a crashed session, refreshes child handles, and keeps the registry consistent",
         %{manager: manager, session_supervisor: session_supervisor} do
      Minga.Events.subscribe(:agent_session_restarted)
      Minga.Events.subscribe(:agent_session_stopped)

      session_id = "restart-#{System.unique_integer([:positive])}"

      assert {:ok, ^session_id, pid} =
               SessionManager.start_session(manager, session_id: session_id)

      assert {:ok, token} = SessionManager.session_token(manager, session_id)

      assert {:ok, %Handle{} = child_handle} =
               SessionManager.start_background_subagent(manager, pid, "child work",
                 session_opts: []
               )

      assert child_handle.parent_pid == pid
      assert [^child_handle] = SessionManager.list_background_subagents(manager, pid)

      Call.state(manager)
      assert MingaAgent.Session.status(child_handle.pid) in [:idle, :thinking]

      new_pid = crash_and_wait_for_restart(manager, session_id, pid)

      assert_receive {
        :minga_event,
        :agent_session_restarted,
        %SessionRestartedEvent{
          session_id: ^session_id,
          old_pid: ^pid,
          new_pid: ^new_pid,
          reason: :killed
        }
      }

      assert {:ok, ^new_pid} = SessionManager.get_session(manager, session_id)
      assert {:ok, ^session_id} = SessionManager.session_id_for_pid(manager, new_pid)
      assert {:ok, ^token} = SessionManager.session_token(manager, session_id)

      assert Enum.any?(DynamicSupervisor.which_children(session_supervisor), fn
               {:undefined, ^new_pid, :worker, [Session]} -> true
               _ -> false
             end)

      sessions = SessionManager.list_sessions(manager)

      assert Enum.any?(sessions, fn %SessionListing{id: listed_id, pid: listed_pid} ->
               listed_id == session_id and listed_pid == new_pid
             end)

      refute Enum.any?(sessions, fn %SessionListing{id: listed_id, pid: listed_pid} ->
               listed_id == session_id and listed_pid == pid
             end)

      assert [updated_child_handle] = SessionManager.list_background_subagents(manager, new_pid)
      assert updated_child_handle.session_id == child_handle.session_id
      assert updated_child_handle.pid == child_handle.pid
      assert updated_child_handle.parent_pid == new_pid
      assert [] = SessionManager.list_background_subagents(manager, pid)

      refute_received {:minga_event, :agent_session_stopped,
                       %SessionStoppedEvent{session_id: ^session_id, pid: ^pid}}
    end

    test "delivers the startup prompt and refreshes the background subagent pid on restart",
         %{manager: manager} do
      Minga.Events.subscribe(:agent_session_restarted)
      Minga.Events.subscribe(:agent_session_stopped)

      assert {:ok, %Handle{} = handle} =
               SessionManager.start_background_subagent(manager, nil, "child work",
                 session_opts: [
                   provider: Minga.Test.StubProvider,
                   provider_opts: [],
                   persist?: false
                 ]
               )

      assert :ok = Session.subscribe(handle.pid)

      prompt_recorded? = fn ->
        Enum.any?(Session.messages(handle.pid), &match?({:user, "child work"}, &1))
      end

      unless prompt_recorded?.() do
        assert_receive {:agent_event, session_pid, :messages_changed}
        assert session_pid == handle.pid
      end

      assert prompt_recorded?.()

      old_pid = handle.pid
      session_id = handle.session_id
      new_pid = crash_and_wait_for_restart(manager, session_id, old_pid)

      assert_receive {
        :minga_event,
        :agent_session_restarted,
        %SessionRestartedEvent{
          session_id: ^session_id,
          old_pid: ^old_pid,
          new_pid: ^new_pid,
          reason: :killed
        }
      }

      [updated_handle] = SessionManager.list_background_subagents(manager, nil)
      assert updated_handle.session_id == handle.session_id
      assert updated_handle.pid == new_pid
      assert updated_handle.parent_pid == nil

      refute_received {:minga_event, :agent_session_stopped,
                       %SessionStoppedEvent{session_id: ^session_id, pid: ^old_pid}}
    end
  end

  test "idle GC shutdown stops a managed session without restart", %{manager: manager} do
    Minga.Events.subscribe(:agent_session_stopped)
    Minga.Events.subscribe(:agent_session_restarted)

    {:ok, session_id, pid} =
      SessionManager.start_session(manager,
        persist?: false,
        idle_gc_timeout_ms: 60_000
      )

    assert :ok = MingaAgent.Session.subscribe(pid)
    assert :ok = MingaAgent.Session.unsubscribe(pid)
    timer_ref = Call.state(pid).subscriber_lifecycle |> SubscriberLifecycle.reclaim_timer()
    send(pid, {:timeout, timer_ref, :idle_gc})

    assert_receive {
      :minga_event,
      :agent_session_stopped,
      %SessionStoppedEvent{session_id: ^session_id, pid: ^pid, reason: :normal}
    }

    assert {:error, :not_found} = SessionManager.get_session(manager, session_id)
    assert :ok = SessionManager.await_stopped(manager, session_id, Call.timeout())

    refute_received {:minga_event, :agent_session_restarted,
                     %SessionRestartedEvent{session_id: ^session_id}}
  end

  test "repeated crash restarts eventually exhaust and stop terminally", %{manager: manager} do
    Minga.Events.subscribe(:agent_session_restarted)
    Minga.Events.subscribe(:agent_session_stopped)

    {:ok, session_id, pid} =
      SessionManager.start_session(manager,
        provider: RecordingProvider,
        provider_opts: [],
        persist?: false,
        restart_max_attempts: 2,
        restart_backoff_base_ms: 1,
        restart_backoff_max_ms: 1,
        restart_window_ms: 60_000
      )

    first_restart = crash_and_wait_for_restart(manager, session_id, pid)

    assert_receive {
      :minga_event,
      :agent_session_restarted,
      %SessionRestartedEvent{
        session_id: ^session_id,
        old_pid: ^pid,
        new_pid: ^first_restart,
        reason: :killed
      }
    }

    second_restart = crash_and_wait_for_restart(manager, session_id, first_restart)

    assert_receive {
      :minga_event,
      :agent_session_restarted,
      %SessionRestartedEvent{
        session_id: ^session_id,
        old_pid: ^first_restart,
        new_pid: ^second_restart,
        reason: :killed
      }
    }

    provider_pid = Session.get_provider(second_restart)
    provider_ref = Process.monitor(provider_pid)

    worker_pid =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    worker_ref = Process.monitor(worker_pid)

    assert :ok =
             SessionManager.register_effect_workers(
               manager,
               second_restart,
               provider_pid,
               [worker_pid]
             )

    crash_session(manager, second_restart)

    assert_receive {
      :minga_event,
      :agent_session_stopped,
      %SessionStoppedEvent{
        session_id: ^session_id,
        pid: ^second_restart,
        reason: {:restart_exhausted, :killed}
      }
    }

    refute_receive {:minga_event, :agent_session_restarted,
                    %SessionRestartedEvent{session_id: ^session_id}},
                   50

    assert {:error, :restart_pending} =
             SessionManager.start_session(manager, session_id: session_id)

    send(worker_pid, :stop)
    assert_receive {:DOWN, ^worker_ref, :process, ^worker_pid, :normal}
    assert_receive {:DOWN, ^provider_ref, :process, ^provider_pid, _reason}
    Call.state(manager)

    assert {:error, :not_found} = SessionManager.get_session(manager, session_id)
  end

  test "restart attempt counters reset after the window expires", %{manager: manager} do
    Minga.Events.subscribe(:agent_session_restarted)
    clock = :atomics.new(1, signed: true)

    {:ok, session_id, pid} =
      SessionManager.start_session(manager,
        restart_max_attempts: 1,
        restart_backoff_base_ms: 1,
        restart_backoff_max_ms: 1,
        restart_window_ms: 1,
        restart_clock: fn -> :atomics.get(clock, 1) end
      )

    first_restart = crash_and_wait_for_restart(manager, session_id, pid)

    assert_receive {
      :minga_event,
      :agent_session_restarted,
      %SessionRestartedEvent{
        session_id: ^session_id,
        old_pid: ^pid,
        new_pid: ^first_restart,
        reason: :killed
      }
    }

    # Move the restart clock past the one-millisecond window.
    :atomics.add(clock, 1, 2)

    second_restart = crash_and_wait_for_restart(manager, session_id, first_restart)

    assert_receive {
      :minga_event,
      :agent_session_restarted,
      %SessionRestartedEvent{
        session_id: ^session_id,
        old_pid: ^first_restart,
        new_pid: ^second_restart,
        reason: :killed
      }
    }
  end

  test "managed restarts restore persisted state before broadcasting", %{manager: manager} do
    Minga.Events.subscribe(:agent_session_restarted)

    dir =
      Path.join(
        System.tmp_dir!(),
        "session-manager-restore-#{System.unique_integer([:positive])}"
      )

    session_id = "restore-#{System.unique_integer([:positive])}"

    on_exit(fn -> File.rm_rf(dir) end)

    continuation_messages = [
      ReqLLM.Context.user("restored"),
      ReqLLM.Context.assistant("reply")
    ]

    {:ok, continuation} =
      MingaAgent.Session.Continuation.restore(
        continuation_messages,
        1,
        1,
        [],
        %{},
        :lossless
      )

    :ok =
      SessionStore.save(
        %{
          id: session_id,
          timestamp: DateTime.to_iso8601(DateTime.utc_now()),
          model_name: "test-model",
          messages: [{:user, "restored"}, {:assistant, "reply"}],
          continuation: continuation,
          usage: MingaAgent.TurnUsage.new()
        },
        dir
      )

    {:ok, ^session_id, pid} =
      SessionManager.start_session(manager,
        session_id: session_id,
        provider: RecordingProvider,
        provider_opts: [],
        session_store_dir: dir
      )

    new_pid = crash_and_wait_for_restart(manager, session_id, pid)

    assert_receive {
      :minga_event,
      :agent_session_restarted,
      %SessionRestartedEvent{
        session_id: ^session_id,
        old_pid: ^pid,
        new_pid: ^new_pid
      }
    }

    assert Enum.any?(MingaAgent.Session.messages(new_pid), fn
             {:user, "restored"} -> true
             _ -> false
           end)

    assert Call.state(new_pid).continuation.messages == continuation_messages
  end

  test "managed restart follows the durable ID loaded into its Session", %{manager: manager} do
    Minga.Events.subscribe(:agent_session_restarted)

    dir =
      Path.join(
        System.tmp_dir!(),
        "session-manager-identity-#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> File.rm_rf(dir) end)
    loaded_id = "loaded-identity-#{System.unique_integer([:positive])}"
    messages = [ReqLLM.Context.user("loaded prompt"), ReqLLM.Context.assistant("loaded reply")]

    {:ok, continuation} =
      MingaAgent.Session.Continuation.restore(messages, 1, 1, [], %{}, :lossless)

    assert :ok =
             SessionStore.save(
               %{
                 id: loaded_id,
                 timestamp: DateTime.to_iso8601(DateTime.utc_now()),
                 model_name: "test-model",
                 messages: [{:user, "loaded prompt"}, {:assistant, "loaded reply"}],
                 continuation: continuation,
                 usage: MingaAgent.TurnUsage.new()
               },
               dir
             )

    assert {:ok, "canonical-target-token"} =
             SessionStore.establish_remote_token(loaded_id, "canonical-target-token", dir)

    scratch_id = "scratch-identity-#{System.unique_integer([:positive])}"

    assert {:ok, ^scratch_id, old_pid} =
             SessionManager.start_session(manager,
               session_id: scratch_id,
               provider: RecordingProvider,
               provider_opts: [],
               persist?: true,
               session_store_dir: dir
             )

    assert :ok = Session.load_session(old_pid, loaded_id)
    assert {:ok, "canonical-target-token"} = SessionManager.session_token(manager, loaded_id)
    assert {:error, :not_found} = SessionManager.session_token(manager, scratch_id)
    Call.state(manager)
    assert {:ok, ^old_pid} = SessionManager.get_session(manager, loaded_id)
    assert {:error, :not_found} = SessionManager.get_session(manager, scratch_id)

    new_pid = crash_and_wait_for_restart(manager, loaded_id, old_pid)

    assert_receive {
      :minga_event,
      :agent_session_restarted,
      %SessionRestartedEvent{
        session_id: ^loaded_id,
        old_pid: ^old_pid,
        new_pid: ^new_pid
      }
    }

    assert Call.state(new_pid).continuation.messages == messages
  end

  test "starting a new session commits the manager identity and canonical token", %{
    manager: manager
  } do
    dir =
      Path.join(
        System.tmp_dir!(),
        "session-manager-new-identity-#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> File.rm_rf(dir) end)
    old_id = "old-identity-#{System.unique_integer([:positive])}"

    assert {:ok, ^old_id, pid} =
             SessionManager.start_session(manager,
               session_id: old_id,
               provider: RecordingProvider,
               provider_opts: [],
               persist?: true,
               session_store_dir: dir
             )

    assert {:ok, old_token} = SessionManager.session_token(manager, old_id)
    assert :ok = Session.new_session(pid)
    new_id = Session.session_id(pid)

    assert new_id != old_id
    assert {:error, :session_id_changed} = Session.send_prompt_for_id(pid, old_id, "stale prompt")
    assert :ok = Session.add_system_message_for_id(pid, old_id, "stale failure", :error)
    Call.state(pid)
    refute Enum.any?(Session.messages(pid), &match?({:system, "stale failure", :error}, &1))
    assert {:ok, ^pid} = SessionManager.get_session(manager, new_id)
    assert {:error, :not_found} = SessionManager.get_session(manager, old_id)
    assert {:error, :not_found} = SessionManager.session_token(manager, old_id)
    assert {:ok, new_token} = SessionManager.session_token(manager, new_id)
    refute new_token == old_token

    assert {:ok, ^new_token} =
             SessionStore.establish_remote_token(new_id, "replacement-token", dir)
  end

  test "retryable startup prompt refusal retries without a failure message", %{manager: manager} do
    session_id = "startup-retry-#{System.unique_integer([:positive])}"

    assert {:ok, ^session_id, pid} =
             SessionManager.start_session(manager,
               session_id: session_id,
               provider: Minga.Test.StubProvider,
               provider_opts: [],
               persist?: false
             )

    assert :ok = Session.subscribe(pid)
    entry = Call.state(manager).sessions[session_id]
    task_ref = make_ref()
    delivery_ref = make_ref()

    Call.replace_state(manager, fn state ->
      Map.update!(state, :sessions, fn sessions ->
        Map.update!(sessions, session_id, fn entry ->
          delivery = %{
            reference: delivery_ref,
            prompt: "retry this startup prompt",
            attempt: 0,
            phase: {:in_flight, session_id, entry.monitor_ref, task_ref, self()}
          }

          %{entry | startup_delivery: delivery}
        end)
      end)
    end)

    send(
      manager,
      {task_ref,
       {:startup_prompt_result, delivery_ref, session_id, entry.monitor_ref,
        {:error, :provider_not_ready}}}
    )

    assert_receive {:agent_event, ^pid, :messages_changed}
    assert Enum.any?(Session.messages(pid), &match?({:user, "retry this startup prompt"}, &1))

    refute Enum.any?(Session.messages(pid), fn
             {:system, text, :error} -> text =~ "Background sub-agent failed to start"
             _ -> false
           end)
  end

  test "terminal startup failure cannot write into a session after it changes identity", %{
    manager: manager
  } do
    old_id = "startup-failure-#{System.unique_integer([:positive])}"

    assert {:ok, ^old_id, pid} =
             SessionManager.start_session(manager,
               session_id: old_id,
               provider: RecordingProvider,
               provider_opts: [],
               persist?: false
             )

    manager_state = Call.state(manager)
    entry = manager_state.sessions[old_id]
    task_ref = make_ref()
    delivery_ref = make_ref()

    Call.replace_state(manager, fn state ->
      Map.update!(state, :sessions, fn sessions ->
        Map.update!(sessions, old_id, fn entry ->
          delivery = %{
            reference: delivery_ref,
            prompt: "startup prompt",
            attempt: 0,
            phase: {:in_flight, old_id, entry.monitor_ref, task_ref, self()}
          }

          %{entry | startup_delivery: delivery}
        end)
      end)
    end)

    assert :ok = Session.new_session(pid)
    new_id = Session.session_id(pid)
    assert new_id != old_id
    assert {:ok, ^pid} = SessionManager.get_session(manager, new_id)

    send(
      manager,
      {task_ref,
       {:startup_prompt_result, delivery_ref, old_id, entry.monitor_ref,
        {:error, :provider_failed}}}
    )

    Call.state(manager)
    Call.state(pid)

    refute Enum.any?(Session.messages(pid), fn
             {:system, text, :error} -> text =~ "Background sub-agent failed to start"
             _ -> false
           end)
  end

  test "loading a session rejects an ID already owned by another live session", %{
    manager: manager
  } do
    dir =
      Path.join(
        System.tmp_dir!(),
        "session-manager-identity-collision-#{System.unique_integer([:positive])}"
      )

    on_exit(fn -> File.rm_rf(dir) end)
    target_id = "identity-target-#{System.unique_integer([:positive])}"
    source_id = "identity-source-#{System.unique_integer([:positive])}"

    {:ok, continuation} =
      MingaAgent.Session.Continuation.restore(
        [ReqLLM.Context.user("target transcript")],
        1,
        1,
        [],
        %{},
        :lossless
      )

    assert :ok =
             SessionStore.save(
               %{
                 id: target_id,
                 timestamp: DateTime.to_iso8601(DateTime.utc_now()),
                 model_name: "test-model",
                 messages: [{:user, "target transcript"}],
                 continuation: continuation,
                 usage: MingaAgent.TurnUsage.new()
               },
               dir
             )

    assert {:ok, ^target_id, target_pid} =
             SessionManager.start_session(manager,
               session_id: target_id,
               provider: RecordingProvider,
               provider_opts: [],
               persist?: true,
               session_store_dir: dir
             )

    assert {:ok, source_id, source_pid} =
             SessionManager.start_session(manager,
               session_id: source_id,
               provider: RecordingProvider,
               provider_opts: [],
               persist?: true,
               session_store_dir: dir
             )

    assert {:error, :session_id_in_use} = Session.load_session(source_pid, target_id)
    assert {:ok, ^source_pid} = SessionManager.get_session(manager, source_id)
    assert {:ok, ^target_pid} = SessionManager.get_session(manager, target_id)
    assert Call.state(source_pid).session_id == source_id
    assert Call.state(target_pid).session_id == target_id
  end

  test "managed restarts surface degraded restore when prior context is missing", %{
    manager: manager
  } do
    Minga.Events.subscribe(:agent_session_restarted)

    dir =
      Path.join(
        System.tmp_dir!(),
        "session-manager-restore-missing-#{System.unique_integer([:positive])}"
      )

    session_id = "restore-missing-#{System.unique_integer([:positive])}"

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    log =
      capture_log(fn ->
        {:ok, ^session_id, pid} =
          SessionManager.start_session(manager,
            session_id: session_id,
            session_store_dir: dir
          )

        new_pid = crash_and_wait_for_restart(manager, session_id, pid)

        assert_receive {
          :minga_event,
          :agent_session_restarted,
          %SessionRestartedEvent{
            session_id: ^session_id,
            old_pid: ^pid,
            new_pid: ^new_pid
          }
        }

        Call.state(new_pid)

        assert Enum.any?(MingaAgent.Session.messages(new_pid), fn
                 {:system, text, level} ->
                   level == :error and text =~ "prior context could not be restored"

                 _ ->
                   false
               end)
      end)

    assert log =~ session_id
    assert log =~ dir
    assert log =~ "could not restore prior context"
  end

  test "managed restarts distinguish checkpoint reconciliation uncertainty from failed restore",
       %{manager: manager} do
    Minga.Events.subscribe(:agent_session_restarted)

    dir =
      Path.join(
        System.tmp_dir!(),
        "session-manager-restore-uncertain-#{System.unique_integer([:positive])}"
      )

    session_id = "restore-uncertain-#{System.unique_integer([:positive])}"
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    {:ok, req, cont} =
      MingaAgent.Session.Continuation.begin_request(
        MingaAgent.Session.Continuation.new(),
        "req-uncertain-restart",
        1,
        [ReqLLM.Context.user("survived crash")]
      )

    args = %{"path" => "crash.txt"}

    assistant =
      ReqLLM.Context.assistant("",
        tool_calls: [ReqLLM.ToolCall.new("crash-call-1", "write_file", JSON.encode!(args))]
      )

    {:ok, _cp_id, checkpointed} =
      MingaAgent.Session.Continuation.checkpoint_tool_group(
        Minga.Test.SessionCase.admit_continuation_dispatch(cont, req.request_id),
        req.request_id,
        Enum.concat(req.messages, [assistant]),
        [%{tool_call_id: "crash-call-1", name: "write_file", arguments: args}]
      )

    assert :ok =
             SessionStore.save(
               %{
                 id: session_id,
                 timestamp: DateTime.to_iso8601(DateTime.utc_now()),
                 model_name: "test-model",
                 provider_name: "stub",
                 messages: [{:user, "survived crash"}],
                 continuation: checkpointed,
                 usage: MingaAgent.TurnUsage.new()
               },
               dir
             )

    fault_calls = :atomics.new(1, [])

    injector = fn
      :after_session_snapshot_rename ->
        if :atomics.add_get(fault_calls, 1, 1) == 1 do
          {:error, :post_rename_sync_failed}
        else
          :ok
        end

      _other ->
        :ok
    end

    log =
      capture_log(fn ->
        {:ok, ^session_id, pid} =
          SessionManager.start_session(manager,
            session_id: session_id,
            provider: RecordingProvider,
            provider_opts: [],
            session_store_dir: dir,
            session_store_fault_injector: injector
          )

        new_pid = crash_and_wait_for_restart(manager, session_id, pid)

        assert_receive {
          :minga_event,
          :agent_session_restarted,
          %SessionRestartedEvent{
            session_id: ^session_id,
            old_pid: ^pid,
            new_pid: ^new_pid
          }
        }

        Call.state(new_pid)
        messages = Session.messages(new_pid)
        assert {:user, "survived crash"} in messages

        assert Enum.any?(messages, fn
                 {:system, text, :error} ->
                   text =~ "restored prior context, but disk durability"

                 _other ->
                   false
               end)

        refute Enum.any?(messages, fn
                 {:system, text, :error} ->
                   text =~ "could not restore prior context"

                 _other ->
                   false
               end)
      end)

    assert log =~ "disk durability after checkpoint reconciliation is uncertain"
    refute log =~ "could not restore prior context"
  end

  @spec isolated_session_opts(Minga.Events.registry(), String.t()) :: keyword()
  defp isolated_session_opts(events, dir) do
    journal = start_supervised!({EventLog, name: nil, db_dir: dir})

    [
      provider: Minga.Test.StubProvider,
      persist?: false,
      recover_interrupted_work?: false,
      session_store_dir: dir,
      events_registry: events,
      event_log_server: journal
    ]
  end

  @spec write_legacy_session(String.t(), String.t(), String.t()) :: :ok
  defp write_legacy_session(session_id, token, dir) do
    data = %{
      id: session_id,
      timestamp: DateTime.to_iso8601(DateTime.utc_now()),
      model_name: "test",
      messages: [],
      usage: MingaAgent.TurnUsage.new(),
      continuation: MingaAgent.Session.Continuation.new()
    }

    :ok = SessionStore.save(data, dir)
    path = session_path(session_id, dir)
    payload = path |> File.read!() |> JSON.decode!() |> Map.put("remote_token", token)
    File.write!(path, JSON.encode!(payload))
  end

  @spec session_path(String.t(), String.t()) :: String.t()
  defp session_path(session_id, dir) do
    Path.join(SessionStore.sessions_dir(dir), "#{session_id}.json")
  end

  @spec remote_token_path(String.t(), String.t()) :: String.t()
  defp remote_token_path(session_id, dir) do
    Path.join([SessionStore.sessions_dir(dir), ".remote_tokens", "#{session_id}.json"])
  end

  @spec crash_and_wait_for_restart(GenServer.server(), String.t(), pid()) :: pid()
  defp crash_and_wait_for_restart(manager, session_id, pid) do
    crash_session(manager, pid)
    wait_until_restarted_session(manager, session_id, pid)
  end

  @spec crash_session(GenServer.server(), pid()) :: :ok
  defp crash_session(manager, pid) do
    # Read from the manager so the session handles its monitor signal before the query.
    Call.replace_state(manager, fn state ->
      assert {:monitored_by, monitors} = Process.info(pid, :monitored_by)
      assert self() in monitors
      state
    end)

    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}
    :ok
  end

  @spec crash_on_metadata(nil, term(), term()) :: nil
  defp crash_on_metadata(state, {:in, {:"$gen_call", _from, :metadata}}, _name) do
    Process.exit(self(), :kill)
    state
  end

  defp crash_on_metadata(state, _event, _name), do: state

  @spec observe_restart_timer(pid(), String.t(), pid()) :: :ok
  defp observe_restart_timer(manager, session_id, owner) do
    hook = fn
      acc, {:noreply, %{sessions: sessions}}, _name ->
        case Map.fetch(sessions, session_id) do
          {:ok, %{provider_monitor_ref: nil, restart_state: %{timer_token: token}}}
          when is_reference(token) ->
            send(owner, {:restart_timer, session_id, token})
            :done

          _ ->
            acc
        end

      acc, _event, _name ->
        acc
    end

    :sys.install(manager, {hook, nil})
  end

  # Waits on the manager's handled messages until it holds a live, monitored replacement.
  @spec wait_until_restarted_session(GenServer.server(), String.t(), pid()) :: pid()
  defp wait_until_restarted_session(manager, session_id, old_pid) do
    HandledObserver.await(manager, fn state ->
      case Map.fetch(state.sessions, session_id) do
        {:ok, %{monitor_ref: ref, pid: pid, stop_pending?: false}}
        when is_reference(ref) and pid != old_pid ->
          pid

        _other ->
          nil
      end
    end)
  end

  defp active_request_id(manager, session_id) do
    listing = Enum.find(SessionManager.list_sessions(manager), &(&1.id == session_id))
    {:available, metadata} = listing.details
    metadata.active_request_id
  end

  test "stop_session_by_pid and process death serialize with staged identity commits", %{
    manager: manager
  } do
    Minga.Events.subscribe(:agent_session_restarted)
    Minga.Events.subscribe(:agent_session_stopped)

    assert {:error, :stale_identity_reservation} =
             SessionManager.finish_session_identity_commit(manager, {:staged, make_ref()})

    dir =
      Path.join(
        System.tmp_dir!(),
        "session-manager-staged-stop-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)

    commit_target_id = "staged-stop-by-pid-#{System.unique_integer([:positive])}"
    crash_target_id = "staged-stop-crash-#{System.unique_integer([:positive])}"

    for record_id <- [commit_target_id, crash_target_id] do
      {:ok, req, cont} =
        MingaAgent.Session.Continuation.begin_request(
          MingaAgent.Session.Continuation.new(),
          "req-#{record_id}",
          1,
          [ReqLLM.Context.user("saved message #{record_id}")]
        )

      args = %{"path" => "#{record_id}.txt"}

      assistant =
        ReqLLM.Context.assistant("",
          tool_calls: [ReqLLM.ToolCall.new("call-#{record_id}", "write_file", JSON.encode!(args))]
        )

      {:ok, _cp_id, checkpointed} =
        MingaAgent.Session.Continuation.checkpoint_tool_group(
          Minga.Test.SessionCase.admit_continuation_dispatch(cont, req.request_id),
          req.request_id,
          Enum.concat(req.messages, [assistant]),
          [%{tool_call_id: "call-#{record_id}", name: "write_file", arguments: args}]
        )

      assert :ok =
               SessionStore.save(
                 %{
                   id: record_id,
                   timestamp: DateTime.to_iso8601(DateTime.utc_now()),
                   model_name: "test-model",
                   provider_name: "stub",
                   messages: [{:user, "saved message #{record_id}"}],
                   continuation: checkpointed,
                   usage: MingaAgent.TurnUsage.new()
                 },
                 dir
               )
    end

    test_pid = self()
    commit_calls = :atomics.new(1, [])

    commit_injector = fn
      :before_session_snapshot_rename ->
        if :atomics.add_get(commit_calls, 1, 1) == 2 do
          send(test_pid, {:staged_write_paused, self()})

          receive do
            {:release_staged_write, result} -> result
          end
        else
          :ok
        end

      _other ->
        :ok
    end

    {:ok, source_id, pid} =
      SessionManager.start_session(manager,
        provider: RecordingProvider,
        provider_opts: [],
        session_store_dir: dir,
        session_store_fault_injector: commit_injector
      )

    load_task = Task.async(fn -> Session.load_session(pid, commit_target_id) end)
    assert_receive {:staged_write_paused, writer_pid}

    stop_task = Task.async(fn -> SessionManager.stop_session_by_pid(manager, pid) end)

    assert await_pending_stop(manager, pid, stop_task.pid)
    refute_received {:minga_event, :agent_session_stopped, %SessionStoppedEvent{pid: ^pid}}
    assert Process.alive?(pid)

    send(writer_pid, {:release_staged_write, :ok})
    assert :ok = Task.await(load_task, 5_000)
    assert :ok = Task.await(stop_task, 5_000)

    assert_receive {:minga_event, :agent_session_stopped,
                    %SessionStoppedEvent{
                      session_id: ^commit_target_id,
                      pid: ^pid,
                      reason: :shutdown
                    }}

    assert {:error, :not_found} = SessionManager.get_session(manager, source_id)
    assert {:error, :not_found} = SessionManager.get_session(manager, commit_target_id)

    # If the reloading session crashes while stop_session is waiting on the staged write,
    # the manager stops waiting cleanly without restarting the session and frees the target reservation.
    crash_calls = :atomics.new(1, [])

    crash_injector = fn
      :before_session_snapshot_rename ->
        if :atomics.add_get(crash_calls, 1, 1) == 2 do
          send(test_pid, {:crash_write_paused, self()})

          receive do
            {:release_crash_write, result} -> result
          end
        else
          :ok
        end

      _other ->
        :ok
    end

    {:ok, crash_source_id, crash_pid} =
      SessionManager.start_session(manager,
        provider: RecordingProvider,
        provider_opts: [],
        session_store_dir: dir,
        session_store_fault_injector: crash_injector
      )

    crash_load_task =
      Task.async(fn ->
        try do
          Session.load_session(crash_pid, crash_target_id)
        catch
          :exit, reason -> {:exit, reason}
        end
      end)

    assert_receive {:crash_write_paused, _crash_writer_pid}
    crash_stop_task = Task.async(fn -> SessionManager.stop_session(manager, crash_source_id) end)

    assert await_pending_stop(manager, crash_pid, crash_stop_task.pid)
    refute_received {:minga_event, :agent_session_stopped, %SessionStoppedEvent{pid: ^crash_pid}}

    Process.exit(crash_pid, :kill)

    assert :ok = Task.await(crash_stop_task, 5_000)
    assert {:exit, _reason} = Task.await(crash_load_task, 5_000)

    assert_receive {:minga_event, :agent_session_stopped,
                    %SessionStoppedEvent{
                      session_id: ^crash_source_id,
                      pid: ^crash_pid,
                      reason: :killed
                    }}

    assert HandledObserver.await(manager, &(not Map.has_key?(&1.sessions, crash_source_id)))

    refute_received {:minga_event, :agent_session_restarted,
                     %SessionRestartedEvent{session_id: ^crash_source_id}}

    assert {:ok, ^crash_target_id, claimed_pid} =
             SessionManager.start_session(manager, session_id: crash_target_id, persist?: false)

    assert is_pid(claimed_pid)
  end

  defp await_pending_stop(manager, session, caller) do
    HandledObserver.await(manager, fn state ->
      state.pending_stops
      |> Map.get(session, [])
      |> Enum.any?(&(&1.caller_pid == caller))
    end)
  end
end
