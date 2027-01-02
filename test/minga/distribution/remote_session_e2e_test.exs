defmodule Minga.Distribution.RemoteSessionE2ETest do
  @moduledoc """
  End-to-end verification of detachable agent sessions over Erlang distribution
  (proposal #955, Phase 1). Boots a headless runtime on a real peer node (the
  "server"), then drives the full GUI-side flow from the local node:

    * start a session on the server via cross-node call
    * subscribe to the remote session pid and receive agent events across nodes
    * read full history across nodes
    * detach (subscriber dies) and confirm the session survives on the server
    * reattach and confirm state was preserved

  This proves the distribution transport already delivers Phase 1 without any
  custom TCP protocol or remote-session-proxy.

  Tagged `:distributed` and excluded by default (it boots a real peer node and
  needs Erlang distribution / epmd). Run it explicitly:

      mix test --include distributed test/minga/distribution/remote_session_e2e_test.exs
  """
  # Boots real peer nodes and uses epmd, both global OS/distribution resources.
  use Minga.Test.DistributedCase, async: false

  import Minga.Test.EditorCase,
    only: [start_editor: 2, wait_until: 3, send_keys_sync: 2, active_buffer: 1, screen_text: 1]

  alias MingaEditor.Commands.{AgentSession, RemoteFiles}
  alias MingaEditor.Shell.Traditional.SessionsSidebarWorkflow

  alias Exqlite.Sqlite3
  alias Minga.Buffer
  alias Minga.Distribution.Config
  alias Minga.Distribution.ConnectionManager
  alias Minga.Distribution.Events.{NodeConnectedEvent, NodeDisconnectedEvent}
  alias Minga.Distribution.Work
  alias Minga.Session.{BufferEntry, Pane, Snapshot}
  alias Minga.Test.Call
  alias Minga.Test.ReceiveTrace
  alias Minga.Test.RemoteCallBarrier
  alias MingaEditor.Agent.ConversationRestore
  alias MingaEditor.Effect.{Outcome, Policy, Request}
  alias MingaAgent.DraftSnapshot
  alias MingaAgent.EventLog
  alias MingaAgent.RemoteAPI
  alias MingaAgent.Session
  alias MingaAgent.SessionListing
  alias MingaAgent.SessionManager
  alias MingaAgent.SessionMetadata
  alias MingaEditor.Agent.DraftSave
  alias MingaEditor.Agent.DraftWorkflow
  alias MingaEditor.Agent.PromptBuffer
  alias MingaEditor.Agent.QueuedInputEdit
  alias MingaEditor.Agent.SessionEventWorkflow
  alias MingaEditor.Agent.SlashCommand
  alias MingaEditor.Agent.UIState
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Handlers.EventDispatcher
  alias MingaEditor.Remote.SessionClient
  alias MingaEditor.Session.Capture
  alias MingaEditor.Remote.SessionClient.Attachment
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Agent, as: AgentState
  alias MingaEditor.State.{Conversation, Conversations}
  alias MingaEditor.State.Conversation.RemoteSession
  alias MingaEditor.State.Windows
  alias MingaEditor.State.Remote
  alias MingaEditor.{Window, WindowTree}

  @moduletag :distributed

  @stub Minga.Test.StubProvider

  # Real two-node tests need epmd. Ensure it is up before any node starts, so
  # the suite is self-sufficient regardless of how the VM was launched.
  setup_all do
    System.cmd("epmd", ["-daemon"])
    :ok
  end

  setup context do
    start_server(context)
  end

  defp start_server(context) do
    name = :"minga_server_e2e_#{System.unique_integer([:positive])}@127.0.0.1"
    {:ok, peer} = start_peer_node(name)
    on_exit(fn -> stop_peer_node(peer) end)

    # Make the peer a headless Minga "server": load app + config, point its
    # config dir at a temp location, then boot the headless supervision tree.
    config_home = Path.join(System.tmp_dir!(), "minga-e2e-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(config_home, "minga"))
    on_exit(fn -> File.rm_rf(config_home) end)

    # Load the app, copy this VM's :minga config onto the peer, and point its
    # config dir at a temp location, all before starting the application.
    case context[:help_build] do
      nil ->
        :ok = :erpc.call(peer.node, Application, :load, [:minga])

      build ->
        {:ok, spec} = :application.get_all_key(:minga)
        spec = Keyword.put(spec, :vsn, String.to_charlist(build))
        :ok = :erpc.call(peer.node, :application, :load, [{:application, :minga, spec}])
    end

    env = Application.get_all_env(:minga)
    env = if context[:help_build], do: Keyword.put(env, :git_module, Minga.Git.System), else: env
    :ok = :erpc.call(peer.node, Application, :put_all_env, [[minga: env]])

    :erpc.call(peer.node, System, :put_env, [
      [{"XDG_CONFIG_HOME", config_home}, {"XDG_DATA_HOME", Path.join(config_home, "data")}]
    ])

    # The peer never ran test_helper.exs, so initialize the Git stub its boot path uses.
    :erpc.call(peer.node, Minga.Git.Stub, :ensure_table, [])

    # Boot the full app under the application master (durable, unlike a
    # Supervisor.start_link owned by the ephemeral erpc caller). In the test
    # config start_editor? is false, so this is a headless server: Foundation +
    # Services + Agent, no Port/renderer.
    {:ok, _started} = :erpc.call(peer.node, Application, :ensure_all_started, [:minga])

    %{server: peer.node}
  end

  @tag help_build: "0.1.0-worker-fixture"
  test "a remote reviewer gets the executing worker's installed Help on its first request", %{
    server: server,
    help_build: build
  } do
    root = Minga.Test.TempDir.create!()
    opts = MingaAgent.Test.HelpTransportFixture.session_options(self(), root)
    tool_allowlist = MingaAgent.Subagent.AgentType.tool_allowlist(:reviewer)

    opts =
      Keyword.update!(opts, :provider_opts, &Keyword.put(&1, :tool_allowlist, tool_allowlist))

    assert {:ok, info} =
             :erpc.call(server, RemoteAPI, :start_remote_subagent, [
               [
                 repo_root: root,
                 worktree?: false,
                 child_id: "remote-help",
                 task: "Learn a supported command",
                 session_opts: opts
               ]
             ])

    assert {:ok, _attachment} =
             :erpc.call(server, RemoteAPI, :attach, [
               info.session_id,
               info.token,
               self(),
               [role: :driver]
             ])

    assert :ok =
             :erpc.call(server, RemoteAPI, :send_prompt, [
               info.session_id,
               info.token,
               self(),
               "Learn a supported command"
             ])

    assert_receive {:child_help_schema, ^server, names}
    assert Enum.count(names, &(&1 == "minga_help")) == 1
    refute "write_file" in names
    assert_receive {:child_help_answer, ^server, text}
    assert text =~ "Remote worker, build #{build}. Current availability is unverified."
    assert text =~ "```elixir\nuse Minga.Config"
    refute text =~ Atom.to_string(server)
    refute text =~ root
  end

  @tag help_build: "0.1.0-worker-fixture"
  test "a regular remote conversation identifies the worker before and after reattaching", %{
    server: server,
    help_build: build
  } do
    root = Minga.Test.TempDir.create!()
    opts = MingaAgent.Test.HelpTransportFixture.session_options(self(), root)

    assert {:ok, %{session_id: id, token: token, pid: remote_session}} =
             :erpc.call(server, RemoteAPI, :start_session, [opts])

    for prompt <- ["Learn a supported command", "Look up the command again"] do
      assert {:ok, %{role: :driver}} =
               :erpc.call(server, RemoteAPI, :attach, [id, token, self(), [role: :driver]])

      assert :ok = :erpc.call(server, RemoteAPI, :send_prompt, [id, token, self(), prompt])
      assert_receive {:child_help_schema, ^server, names}
      assert Enum.count(names, &(&1 == "minga_help")) == 1
      assert_receive {:child_help_answer, ^server, text}
      assert text =~ "Remote worker, build #{build}. Current availability is unverified."
      refute text =~ Atom.to_string(server)
      refute text =~ root
      assert_receive {:agent_event, ^remote_session, :turn_completed}
      assert :ok = :erpc.call(server, RemoteAPI, :detach, [id, token, self()])
    end
  end

  test "headless server runs an agent session with no GUI attached (AC1)", %{server: server} do
    {:ok, session_id, remote_pid} =
      :erpc.call(server, SessionManager, :start_session, [[provider: @stub]])

    assert is_binary(session_id)
    assert node(remote_pid) == server, "session must live on the server node, not the client"

    # No local subscriber exists. The session is fully functional anyway.
    assert :erpc.call(server, Process, :alive?, [remote_pid])
  end

  test "client subscribes across nodes and receives agent events live (AC3)", %{server: server} do
    {:ok, _id, remote_pid} =
      :erpc.call(server, SessionManager, :start_session, [[provider: @stub]])

    # The local (client) process subscribes to the remote session pid directly.
    :ok = Session.subscribe(remote_pid, self())

    # Drive an event on the server. broadcast/2 is a plain send/2 to subscriber
    # pids, which is network-transparent: the event crosses the node boundary.
    Session.add_system_message(remote_pid, "hello from the server")

    assert_receive {:agent_event, ^remote_pid, :messages_changed}

    # Full history is readable across nodes (GenServer.call to a remote pid).
    messages = Session.messages(remote_pid)
    assert Enum.any?(messages, &match?({:system, "hello from the server", _}, &1))
  end

  test "session survives client disconnect and is still listed (AC2 + AC4)", %{server: server} do
    {:ok, session_id, remote_pid} =
      :erpc.call(server, SessionManager, :start_session, [[provider: @stub]])

    Session.add_system_message(remote_pid, "work done while you were away")

    # Simulate a GUI that subscribes, then dies (laptop closed / wifi lost).
    subscriber = spawn(fn -> receive do: (:stop -> :ok) end)
    ref = Process.monitor(subscriber)

    assert :ok = Session.subscribe(remote_pid, subscriber)
    Process.exit(subscriber, :kill)
    assert_receive {:DOWN, ^ref, :process, ^subscriber, _}

    # The session keeps running on the server with zero subscribers...
    assert :erpc.call(server, Process, :alive?, [remote_pid])

    # ...and is still enumerable for a reconnecting GUI to find.
    sessions = :erpc.call(server, SessionManager, :list_sessions, [])

    assert Enum.any?(sessions, fn
             %SessionListing{
               id: ^session_id,
               pid: ^remote_pid,
               details: {:available, %SessionMetadata{id: ^session_id}}
             } ->
               true

             _listing ->
               false
           end)
  end

  test "brokered attach enforces one driver while viewers still receive events", %{server: server} do
    {:ok,
     %{
       session_id: session_id,
       pid: remote_pid,
       token: token,
       metadata: %SessionMetadata{id: session_id} = metadata,
       details: {:available, metadata}
     }} =
      :erpc.call(server, RemoteAPI, :start_session, [[provider: @stub]])

    assert {:ok, %{role: :driver}} =
             :erpc.call(server, RemoteAPI, :attach, [session_id, token, self(), [role: :driver]])

    assert {:error, :not_driver} =
             SessionClient.attach_editor(self(), session_id, remote_pid, token, 0)

    test_pid = self()

    viewer =
      spawn(fn ->
        attach_result =
          :erpc.call(server, RemoteAPI, :attach, [
            session_id,
            token,
            self(),
            [role: :driver]
          ])

        receive do
          {:agent_event, ^remote_pid, {:credentials_status, _configured?}} ->
            send(test_pid, {:viewer_attached, attach_result})
        end

        receive do
          {:agent_event, ^remote_pid, :messages_changed} ->
            send(test_pid, {:viewer_event, :messages_changed})
        end
      end)

    assert_receive {:viewer_attached, {:ok, %{role: :viewer}}}

    assert {:error, :not_driver} =
             :erpc.call(server, RemoteAPI, :send_prompt, [
               session_id,
               token,
               viewer,
               "viewer prompt"
             ])

    Session.add_system_message(remote_pid, "event visible to all clients")
    assert_receive {:agent_event, ^remote_pid, :messages_changed}
    assert_receive {:viewer_event, :messages_changed}

    Process.exit(viewer, :kill)
  end

  test "reattach after disconnect sees preserved state (AC4)", %{server: server} do
    {:ok, _id, remote_pid} =
      :erpc.call(server, SessionManager, :start_session, [[provider: @stub]])

    Session.add_system_message(remote_pid, "message before disconnect")

    # First client attaches and detaches.
    {:ok, agent} = Agent.start_link(fn -> :ok end)
    :ok = Session.subscribe(remote_pid, agent)
    :ok = Agent.stop(agent)

    # Reconnecting client re-subscribes and snapshots history. The message
    # produced before the disconnect is still there: state lived on the server.
    :ok = Session.subscribe(remote_pid, self())
    messages = Session.messages(remote_pid)
    assert Enum.any?(messages, &match?({:system, "message before disconnect", _}, &1))

    # And the reattached client receives new live events across the node boundary.
    Session.add_system_message(remote_pid, "message after reconnect")
    assert_receive {:agent_event, ^remote_pid, :messages_changed}

    assert Enum.any?(
             Session.messages(remote_pid),
             &match?({:system, "message after reconnect", _}, &1)
           )
  end

  for restart? <- [false, true], delivery <- [:receipt_first, :result_first] do
    @tag restart_session: restart?
    @tag reconnect_delivery: delivery
    test "inactive queue recovery after reconnect, restart=#{restart?}, delivery=#{delivery}", %{
      server: server,
      restart_session: restart?,
      reconnect_delivery: delivery
    } do
      register_connected_peer("fixture", server)

      assert {:ok, %{session_id: record, pid: session, token: token}} =
               SessionClient.start_session(server, provider: Minga.Test.SessionSlowMockProvider)

      first = attach_editor(record, session, token)
      assert :ok = SessionClient.drive(first, {:prompt, "Hold the active turn"})

      assert {:ok, {^record, request_id, sequence} = target} =
               :erpc.call(server, Session, :queue_target, [session, record])

      text = "Retain one queued instruction"
      submission = String.duplicate("q", 24)
      draft = %DraftSnapshot{text: text, cursor: {0, 0}, attachments: [], paste_blocks: []}
      assert {:ok, 1} = SessionClient.drive(first, {:composer, {:save, 0, draft}})

      assert {:ok, receipt} =
               SessionClient.drive(
                 first,
                 {:composer, {:queue, target, :follow_up, {1, submission, [], text}, text}}
               )

      %{connection: connection} = Session.editor_snapshot(session)
      assert {:ok, ui} = PromptBuffer.restore_draft(%UIState{}, draft)
      buffer = ui.panel.prompt_buffer
      marker = Buffer.inspection_marker(buffer)
      original = make_ref()

      save =
        DraftSave.loaded(
          DraftSave.loading({session, record}, buffer, make_ref(), marker),
          1,
          marker,
          draft
        )

      assert {:ok, 1, pending} =
               DraftSave.begin_queue(
                 save,
                 original,
                 marker,
                 {sequence, submission, :follow_up, request_id},
                 text
               )

      ui = ui |> UIState.project_connection(connection) |> UIState.project_draft_save(pending)

      owner = record
      tasks = start_supervised!(Task.Supervisor)
      scheduler = start_supervised!({EffectScheduler, task_supervisor: tasks})

      state =
        record
        |> state_with_remote(session, ui, first)
        |> Map.put(:effect_scheduler, scheduler)

      assert Conversations.focused_id(state) == nil

      state =
        DraftWorkflow.handle_result(
          state,
          session,
          record,
          owner,
          original,
          {:error, {:remote_unavailable, :queue_receipt_unconfirmed}}
        )

      assert :ok = SessionClient.drive(first, :detach)

      {state, session, token, second} =
        reconnect_draft_owner(state, server, record, session, token, restart?, delivery)

      {lookup, {:ok, ^receipt}} = receive_draft(session, record, owner)

      assert lookup != original
      assert :ok = SessionClient.drive(second, :detach)
      state = DraftWorkflow.handle_result(state, session, record, owner, lookup, {:ok, receipt})

      {lost, {:error, :not_driver}} = receive_draft(session, record, owner)

      state =
        DraftWorkflow.handle_result(state, session, record, owner, lost, {:error, :not_driver})

      {state, session, token, third} =
        reconnect_draft_owner(state, server, record, session, token, restart?, delivery)

      {retired, :ok} = receive_draft(session, record, owner)
      assert retired != lost
      state = DraftWorkflow.handle_result(state, session, record, owner, retired, :ok)
      assert {:ok, _state} = DraftWorkflow.before_close(state, owner)
      assert {[], [^text]} = Session.get_queued_messages(session)

      assert {:error, :queue_receipt_unconfirmed} =
               SessionClient.drive(
                 third,
                 {:composer, {:reconcile_queue, sequence, submission, 1}}
               )

      # Renew the driver before the in-flight autosave's failure reaches the Editor.
      assert :ok = SessionClient.drive(third, :detach)
      newer = "Keep new inactive draft text"
      Buffer.insert_text(buffer, newer)
      state = DraftWorkflow.edited(state, buffer)
      assert_receive {:composer_draft_due, ^owner, timer}
      state = DraftWorkflow.due(state, owner, timer)

      {write, {:error, :not_driver}} = receive_draft(session, record, owner)

      {state, ^session, ^token, fourth} =
        reconnect_draft_owner(state, server, record, session, token, false, delivery)

      state =
        DraftWorkflow.handle_result(state, session, record, owner, write, {:error, :not_driver})

      assert_receive {:composer_draft_due, ^owner, retry}
      state = DraftWorkflow.due(state, owner, retry)
      {saved, {:ok, 3}} = receive_draft(session, record, owner)
      _state = DraftWorkflow.handle_result(state, session, record, owner, saved, {:ok, 3})

      assert {:ok, 3, %DraftSnapshot{text: ^newer}} =
               SessionClient.drive(fourth, {:composer, :read})

      assert {[], [^text]} = Session.get_queued_messages(session)
    end
  end

  defp reconnect_draft_owner(state, server, record, previous, token, restart?, delivery) do
    {session, token} =
      if restart? do
        assert :ok = :erpc.call(server, SessionManager, :stop_session, [record])

        assert {:ok, %{session_id: ^record, token: token, pid: replacement}} =
                 SessionClient.start_session(server,
                   session_id: record,
                   provider: Minga.Test.SessionSlowMockProvider
                 )

        refute replacement == previous
        assert :ok = :erpc.call(server, Session, :load_session, [replacement, record])
        {replacement, token}
      else
        {previous, token}
      end

    disconnected = %NodeDisconnectedEvent{
      server_name: "fixture",
      node: server,
      reason: :test_detach,
      disconnected_at: DateTime.utc_now()
    }

    state = EventDispatcher.dispatch(state, :node_disconnected, disconnected, nil)

    assert {:ok, %{remote_session: %{connection_status: :disconnected}}} =
             Conversations.fetch(state, record)

    connected = %NodeConnectedEvent{
      server_name: "fixture",
      node: server,
      destination: ConnectionManager.connected("fixture"),
      connected_at: DateTime.utc_now()
    }

    state = EventDispatcher.dispatch(state, :node_connected, connected, nil)
    assert {:ok, %{remote_session: remote}} = Conversations.fetch(state, record)

    {driver, attached} =
      case delivery do
        :receipt_first ->
          assert {:ok, driver, attached} =
                   SessionClient.attach_editor(
                     self(),
                     record,
                     session,
                     token,
                     remote.last_seen_event_id
                   )

          {driver, attached}

        :result_first ->
          assert {:ok, %Attachment{pid: endpoint} = driver} =
                   Attachment.start(self(), record, session)

          assert {:ok, %{role: :driver, pid: ^session} = attached} =
                   :erpc.call(server, RemoteAPI, :attach, [
                     record,
                     token,
                     endpoint,
                     [role: :driver]
                   ])

          assert :ok = Attachment.bind(driver, session, nil)
          {driver, attached}
      end

    cursor = if delivery == :receipt_first, do: remote.last_seen_event_id, else: 0

    {entry, result} =
      ConversationRestore.remote_attachment(record, "fixture", session, cursor, attached)

    attachment = {Conversation.set_remote_driver(entry, driver), result}

    effect = %ConversationRestore{
      context: %{},
      key: {record, "fixture"},
      origin: nil,
      destination: server
    }

    request = Request.new(effect, :reconnect_fixture, Policy.latest_wins())
    state = stage_attachment(state, request, driver)
    {state, _outcome} = ConversationRestore.apply(state, Outcome.completed(request, attachment))
    assert %{pid: endpoint} = driver

    if delivery == :result_first do
      assert {:error, :not_driver} = SessionClient.drive(driver, {:composer, :read})

      assert {:ok, %{role: :driver}} =
               SessionClient.attach_driver(
                 server,
                 record,
                 token,
                 remote.last_seen_event_id,
                 endpoint
               )
    end

    assert_receive {:remote_agent_authority_ready, ^endpoint, ^session} = ready
    {:noreply, state} = MingaEditor.handle_info(ready, state)
    assert SessionClient.driver(state, session) == driver
    if restart?, do: assert(SessionClient.driver(state, previous) == nil)
    assert Conversations.focused_id(state) == nil
    {state, session, token, driver}
  end

  test "a peer without saved-composer support still accepts active-turn Send", %{server: server} do
    assert {:ok, %{session_id: record, pid: session, token: token}} =
             SessionClient.start_session(server, provider: Minga.Test.SessionSlowMockProvider)

    driver = attach_editor(record, session, token)
    assert :ok = SessionClient.drive(driver, {:prompt, "Hold the active turn"})
    assert {:ok, target} = :erpc.call(server, Session, :queue_target, [session, record])
    %{connection: connection} = Session.editor_snapshot(session)
    text = "Send through the compatible broker path"
    draft = %DraftSnapshot{text: text, cursor: {0, 0}, attachments: [], paste_blocks: []}
    assert {:ok, ui} = PromptBuffer.restore_draft(%UIState{}, draft)
    ui = UIState.project_connection(ui, %{connection | remote_composer_drafts?: false})

    state = record |> state_with_remote(session, ui, driver) |> Conversations.remember(record)
    state = Conversations.open_in_split(state, record)

    state =
      MingaEditor.Shell.Traditional.Workflow.install_agent_state(
        state,
        AgentState.project_queue_target(%AgentState{}, session, target)
      )

    assert :ordinary = DraftWorkflow.queue(state, :steering, text)
    assert {:queued, :steering} = SessionClient.drive(driver, {:prompt, text})
    assert {[^text], []} = Session.get_queued_messages(session)
  end

  defp receive_draft(session, id, owner) do
    assert_receive {:remote_result, ref, {:draft, ^session, ^id, {^owner, attempt}, _failure},
                    result}

    {attempt, Minga.Distribution.Work.accept(ref, result)}
  end

  defp attach_editor(id, session, token) do
    assert {:ok, driver, _result} = SessionClient.attach_editor(self(), id, session, token, 0)
    Attachment.commit(driver)
    endpoint = driver.pid
    assert_receive {:remote_agent_authority_ready, ^endpoint, ^session}
    driver
  end

  test "remote OAuth callback failure does not expose the pasted description", %{server: server} do
    {:ok, %{session_id: id, token: token, pid: session}} =
      SessionClient.start_session(server, provider: @stub)

    driver = attach_editor(id, session, token)
    {:ok, _url, ref} = SessionClient.drive(driver, :begin_oauth)

    state = id |> state_with_remote(session, UIState.new(), driver) |> Conversations.remember(id)
    state = Conversations.open_in_split(state, id)

    callback =
      "http://localhost:1455/auth/callback?error=access_denied&error_description=callback-sentinel"

    assert {:ok, _state} = SlashCommand.execute(state, "/login --complete #{ref} #{callback}")
    assert_receive {:remote_agent_event, _, ^session, :messages_changed}

    failures = for {:system, text, :error} <- Session.messages(session), do: text

    assert "Login failed. Start a new login and paste the callback URL from that attempt." in failures

    refute Enum.any?(failures, &String.contains?(&1, "callback-sentinel"))
  end

  test "host-level and session-level remote OAuth verbs validate ports and owner pid", %{
    server: server
  } do
    # 1. Host-level begin_host_oauth accepts registered ports (1455 and 1457) and rejects others.
    assert {:error, :invalid_oauth_port} =
             SessionClient.begin_host_oauth(server, self(), port: 9999)

    assert {:ok, url_1457, ref_1457} =
             SessionClient.begin_host_oauth(server, self(), port: 1457)

    params = url_1457 |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
    assert params["redirect_uri"] == "http://localhost:1457/auth/callback"
    assert is_binary(params["state"]) and params["state"] != ""

    # A different client PID cannot consume this host-level flow.
    other_pid =
      spawn(fn ->
        receive do
          _ -> :ok
        end
      end)

    try do
      assert {:error, :wrong_owner} =
               SessionClient.complete_host_oauth(
                 server,
                 ref_1457,
                 "http://localhost:1457/auth/callback?code=c&state=#{params["state"]}",
                 other_pid
               )
    after
      Process.exit(other_pid, :kill)
    end

    # 2. Session-level {:begin_oauth, 1457} routes the requested port through Attachment -> RemoteAPI,
    # and {:complete_oauth, ...} returns typed atom errors over the daemon RPC (no raw provider text).
    {:ok, %{session_id: id, token: token, pid: session}} =
      SessionClient.start_session(server, provider: @stub)

    driver = attach_editor(id, session, token)
    assert {:ok, session_url, session_ref} = SessionClient.drive(driver, {:begin_oauth, 1457})
    session_params = session_url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
    assert session_params["redirect_uri"] == "http://localhost:1457/auth/callback"

    denied_callback =
      "http://localhost:1457/auth/callback?error=access_denied&error_description=rpc-secret-sentinel&state=#{session_params["state"]}"

    assert {:error, :authorization_denied} =
             SessionClient.drive(driver, {:complete_oauth, session_ref, denied_callback})

    assert {:error, :unknown_flow} =
             SessionClient.drive(driver, {:complete_oauth, session_ref, "code#state"})
  end

  test "remote /login browser helper delivers success, verifies typed completion replies, and falls back to manual instructions when ports are busy",
       %{server: server} do
    {:ok, %{session_id: id, token: token, pid: session}} =
      SessionClient.start_session(server, provider: @stub)

    driver = attach_editor(id, session, token)

    # 1. Attached-session completion reply over the real daemon RPC returns typed atom errors.
    assert :ok =
             SlashCommand.run_remote_browser_oauth(driver,
               flow_fun: fn begin_fun, complete_fun, _opts ->
                 assert {:ok, url, ref} = begin_fun.(1455)
                 assert url =~ "https://auth.openai.com/oauth/authorize?"
                 assert {:error, :state_mismatch} = complete_fun.(ref, "code#wrong-state")
                 {:error, {:complete_failed, :state_mismatch}}
               end
             )

    assert_receive {:remote_agent_event, _, ^session, :messages_changed}

    assert Enum.any?(Session.messages(session), fn
             {:system, text, :error} ->
               String.contains?(text, "Could not complete remote ChatGPT sign-in")

             _other ->
               false
           end)

    # 2. Success path reports connected without printing manual paste instructions.
    assert :ok =
             SlashCommand.run_remote_browser_oauth(driver,
               flow_fun: fn begin_fun, _complete_fun, _opts ->
                 assert {:ok, url, _ref} = begin_fun.(1455)
                 assert url =~ "https://auth.openai.com/oauth/authorize?"
                 {:ok, :openai}
               end
             )

    assert_receive {:remote_agent_event, _, ^session, :messages_changed}

    assert Enum.any?(Session.messages(session), fn
             {:system, "ChatGPT subscription connected.", :info} -> true
             _other -> false
           end)

    # 3. Busy ports fall back cleanly to manual URL + /login --complete instructions.
    assert :ok =
             SlashCommand.run_remote_browser_oauth(driver,
               flow_fun: fn _begin_fun, _complete_fun, _opts -> {:error, :ports_unavailable} end
             )

    assert_receive {:remote_agent_event, _, ^session, :messages_changed}

    assert Enum.any?(Session.messages(session), fn
             {:system, text, :info} ->
               String.contains?(text, "falling back to manual sign-in") and
                 String.contains?(text, "https://auth.openai.com/oauth/authorize?") and
                 String.contains?(text, "/login --complete")

             _other ->
               false
           end)
  end

  test "remote /login command guards missing driver and admits Work.child with an OAuth-sized timeout",
       %{server: server} do
    {:ok, %{session_id: id, token: token, pid: session}} =
      SessionClient.start_session(server, provider: @stub)

    # 1. Remote session without an active driver publishes an error notice rather than "Opening browser...".
    unattached =
      id
      |> state_with_remote(session, UIState.new(), nil)
      |> Conversations.remember(id)
      |> Conversations.open_in_split(id)

    assert {:ok, after_no_driver} = SlashCommand.execute(unattached, "/login")
    assert after_no_driver.shell_runtime.state.notice.message =~ "not attached as a driver"

    # 2. Live driver admitted through Work.child gets an OAuth-sized timeout (> 120s, not the 17s default).
    driver = attach_editor(id, session, token)

    attached =
      id
      |> state_with_remote(session, UIState.new(), driver)
      |> Conversations.remember(id)
      |> Conversations.open_in_split(id)

    parent = self()

    after_start =
      SlashCommand.execute_remote_browser_login(attached,
        flow_fun: fn begin_fun, _complete_fun, _opts ->
          assert {:ok, _url, _ref} = begin_fun.(1455)
          send(parent, {:work_started, self()})

          receive do
            :finish -> {:ok, :openai}
          end
        end
      )

    assert after_start.shell_runtime.state.notice.message =~ "Opening browser"
    assert_receive {:work_started, worker_pid}

    %{^worker_pid => %{timer: timer}} = Call.state(Minga.Distribution.Work)
    remaining = Process.read_timer(timer)
    assert is_integer(remaining) and remaining > 120_000

    send(worker_pid, :finish)
    assert_receive {:remote_agent_event, _, ^session, :messages_changed}

    assert Enum.any?(Session.messages(session), fn
             {:system, "ChatGPT subscription connected.", :info} -> true
             _other -> false
           end)
  end

  test "remote parent session delivers /context and /compact error events through the attachment driver",
       %{server: server} do
    {:ok, %{session_id: id, token: token, pid: session}} =
      SessionClient.start_session(server, provider: @stub)

    driver = attach_editor(id, session, token)
    endpoint = driver.pid

    state =
      id
      |> state_with_remote(session, UIState.new(), driver)
      |> Conversations.remember(id)
      |> Conversations.open_in_split(id)
      |> Map.put(:last_conversation, id)

    assert {:ok, ^state} = SlashCommand.execute(state, "/context")

    assert_receive {:remote_agent_event, ^endpoint, ^session,
                    {:context_usage_report, usage} = report_payload}

    {:noreply, after_context} =
      MingaEditor.handle_info({:remote_agent_event, endpoint, session, report_payload}, state)

    assert after_context.shell_runtime.state.notice.message =~ "Context:"
    assert_receive {:remote_agent_event, ^endpoint, ^session, :messages_changed}

    assert Enum.any?(Session.messages(session), fn
             {:system, text, :info} -> String.contains?(text, "Context: #{usage.tokens}")
             _other -> false
           end)

    assert {:ok, ^after_context} = SlashCommand.execute(after_context, "/compact")

    assert_receive {:remote_agent_event, ^endpoint, ^session,
                    {:compact_error, reason} = compact_payload}

    {:noreply, after_compact} =
      MingaEditor.handle_info(
        {:remote_agent_event, endpoint, session, compact_payload},
        after_context
      )

    assert after_compact.shell_runtime.state.notice.message == reason
  end

  test "a viewer cannot use an endpoint PID in place of editor-local authority", %{server: server} do
    assert {:ok, %{session_id: id, pid: session, token: token}} =
             SessionClient.start_session(server, provider: @stub)

    driver = attach_editor(id, session, token)

    assert {:ok, %{role: :viewer}} =
             :erpc.call(server, RemoteAPI, :attach, [id, token, self(), [role: :viewer]])

    disclosed = %Attachment{pid: driver.pid, id: id, session: session, capability: make_ref()}

    draft = %DraftSnapshot{
      text: "unauthorized sentinel",
      cursor: {0, 0},
      attachments: [],
      paste_blocks: []
    }

    assert {:error, :not_driver} = SessionClient.drive(disclosed, {:composer, :read})
    assert {:error, :not_driver} = SessionClient.drive(disclosed, {:composer, {:save, 0, draft}})
    assert {:error, :not_driver} = SessionClient.drive(disclosed, :detach)
    assert {:error, :not_driver} = Attachment.bind(disclosed, session, token)
    assert {:error, :not_driver} = Attachment.catch_up(disclosed, token, 0)
    assert :ok = Attachment.commit(disclosed)
    assert :ok = Attachment.release(disclosed, "fixture", make_ref())
    assert :ok = Attachment.retire(disclosed)

    assert {:ok, 0, nil} =
             Task.async(fn -> SessionClient.drive(driver, {:composer, :read}) end)
             |> Task.await(wait_timeout())

    assert :driver == Session.subscriber_role(session, driver.pid)
  end

  test "disconnect before staging allows a fresh exact attach to the same Session", %{
    server: server
  } do
    assert {:ok, %{session_id: id, pid: session, token: token}} =
             SessionClient.start_session(server, provider: @stub)

    register_connected_peer("fixture", server)
    editor = start_editor("ordinary source\n", rendering: :disabled)
    key = {id, "fixture"}
    lane = {:open_remote_conversation, key}
    request = {lane, make_ref()}
    assert {:ok, driver} = Attachment.start(editor.editor, id, session)

    state =
      Call.replace_state(editor.editor, fn state ->
        window = Windows.active_struct(state.workspace.windows)
        {remote, []} = Remote.begin_attach(state.remote, request)

        intent = %{
          key: key,
          expected_session: session,
          origin: {window.id, window.content},
          tool_call: nil,
          source: nil
        }

        %{state | remote: Remote.put_open(remote, request, intent)}
      end)

    assert Remote.pending_request(state.remote, lane) == request

    event = %NodeDisconnectedEvent{
      server_name: "fixture",
      node: server,
      reason: :test_detach,
      disconnected_at: DateTime.utc_now()
    }

    state =
      Call.replace_state(
        editor.editor,
        &EventDispatcher.dispatch(&1, :node_disconnected, event, nil)
      )

    assert Remote.pending_request(state.remote, lane) == nil
    refute Remote.blocked?(state.remote, key, session)

    event = %NodeConnectedEvent{
      server_name: "fixture",
      node: server,
      destination: ConnectionManager.connected("fixture"),
      connected_at: DateTime.utc_now()
    }

    Call.replace_state(editor.editor, &EventDispatcher.dispatch(&1, :node_connected, event, nil))

    assert {:error, :stale_attachment} =
             Call.call(
               editor.editor,
               {:stage_remote_attachment, request, {"fixture", id, session, driver}, nil}
             )

    # A prepare that arrives after withdrawal must not grant the driver role.
    assert {:ok, _reservation} =
             :erpc.call(server, RemoteAPI, :prepare_editor_attachment, [
               {id, session},
               token,
               driver.pid
             ])

    assert Session.subscriber_role(session, driver.pid) == nil

    assert :ok = Attachment.retire(driver)

    Call.replace_state(
      editor.editor,
      &ConversationRestore.schedule_remote(&1, key, session, token, 0)
    )

    current =
      wait_until(editor, &(Conversations.focused_id(&1) == id),
        message: "expected reattach after unstaged disconnect"
      )

    assert %Attachment{session: ^session, pid: endpoint} = SessionClient.driver(current, session)
    refute endpoint == driver.pid
  end

  test "staged disconnect fences the exact endpoint before the same Session reopens", %{
    server: server
  } do
    assert {:ok, %{session_id: id, pid: session, token: token}} =
             SessionClient.start_session(server, provider: @stub)

    register_connected_peer("fixture", server)
    editor = start_editor("ordinary source\n", rendering: :disabled)
    key = {id, "fixture"}
    open = &ConversationRestore.schedule_remote(&1, key, session, token, 0)
    Call.replace_state(editor.editor, &pause_at_stage(&1, open, session))
    driver = pending_driver(Call.state(editor.editor), id)
    await_broker_request(editor, session, driver.pid)
    %{pid: retired} = driver
    monitor = Process.monitor(retired)

    disconnect = %NodeDisconnectedEvent{
      server_name: "fixture",
      node: server,
      reason: :test_detach,
      disconnected_at: DateTime.utc_now()
    }

    try do
      Call.replace_state(
        editor.editor,
        &EventDispatcher.dispatch(&1, :node_disconnected, disconnect, nil)
      )

      assert Node.disconnect(server)
      assert_receive {:DOWN, ^monitor, :process, ^retired, _reason}

      wait_until(
        editor,
        &(Remote.recovery_fence(&1.remote.withdrawing, key, session) == driver),
        message: "expected the failed attach to retain its exact retired endpoint"
      )
    after
      assert Node.connect(server)
      :ok = :sys.resume(session)
    end

    connect = %NodeConnectedEvent{
      server_name: "fixture",
      node: server,
      destination: ConnectionManager.connected("fixture"),
      connected_at: DateTime.utc_now()
    }

    Call.replace_state(
      editor.editor,
      &EventDispatcher.dispatch(&1, :node_connected, connect, nil)
    )

    wait_until(editor, fn _state -> Session.subscriber_role(session, retired) == nil end,
      observe: [session],
      message: "expected the Session to consume the retired endpoint's monitor"
    )

    Call.replace_state(editor.editor, open)

    current =
      wait_until(editor, &(Conversations.focused_id(&1) == id),
        message: "expected the surviving Session to reopen after its exact endpoint fence"
      )

    assert %Attachment{session: ^session, pid: endpoint} =
             fresh = SessionClient.driver(current, session)

    refute endpoint == driver.pid
    assert Session.subscriber_role(session, driver.pid) == nil
    assert {:error, :stale_attachment} = commit_reservation(server, id, session, token, driver)
    assert {:ok, _revision, _draft} = SessionClient.drive(fresh, {:composer, :read})
  end

  test "retiring one reservation cannot promote it later or release another driver", %{
    server: server
  } do
    assert {:ok, %{session_id: id, pid: session, token: token}} =
             SessionClient.start_session(server, provider: @stub)

    assert {:ok, %{pid: other_session}} =
             SessionClient.start_session(server, provider: @stub)

    old = prepare_reservation(server, id, session, token)
    fresh = prepare_reservation(server, id, session, token)

    retire = fn target, endpoint, ref ->
      :erpc.call(server, RemoteAPI, :detach, [target, token, {:editor_reservation, endpoint, ref}])
    end

    assert {:error, :stale_attachment} = commit_reservation(server, id, other_session, token, old)
    assert {:error, :stale_attachment} = retire.({id, other_session}, old.pid, old.reservation)
    assert {:error, :stale_attachment} = retire.({id, session}, fresh.pid, old.reservation)
    assert :ok = retire.({id, session}, old.pid, old.reservation)
    assert {:error, :stale_attachment} = commit_reservation(server, id, session, token, old)
    assert {:ok, %{role: :driver}} = commit_reservation(server, id, session, token, fresh)
    assert {:error, :stale_attachment} = commit_reservation(server, id, session, token, fresh)
    assert {:error, :not_driver} = retire.({id, session}, fresh.pid, fresh.reservation)
    assert :ok = retire.({id, session}, old.pid, old.reservation)
    late = prepare_reservation(server, id, session, token)
    assert {:ok, %{role: :viewer}} = commit_reservation(server, id, session, token, late)
    assert Session.subscriber_role(session, late.pid) == :viewer
    assert Session.subscriber_role(session, fresh.pid) == :driver
  end

  test "a broker catch-up failure retires its endpoint before the same Session can reattach",
       %{server: server} do
    assert {:ok, %{session_id: id, pid: session, token: token}} =
             SessionClient.start_session(server, provider: @stub)

    assert {:ok, %Attachment{pid: endpoint} = staged} = Attachment.start(self(), id, session)
    monitor = Process.monitor(endpoint)
    state = state_with_remote(id, session, UIState.new(), nil)

    effect = %ConversationRestore{
      context: %{},
      key: {id, "fixture"},
      origin: nil,
      destination: server
    }

    request = Request.new(effect, :failed_reconnect, Policy.latest_wins())
    state = stage_attachment(state, request, staged)

    failed =
      :erpc.call(server, RemoteAPI, :attach, [
        id,
        token,
        endpoint,
        [role: :driver, questions?: true, last_seen_event_id: -1]
      ])

    assert failed == {:error, :invalid_event_cursor}

    {state, _result} =
      ConversationRestore.apply(state, Outcome.failed(request, :invalid_event_cursor))

    assert_receive {:DOWN, ^monitor, :process, ^endpoint, _reason}
    assert SessionClient.driver(state, session) == nil

    fresh = attach_editor(id, session, token)
    refute fresh.pid == endpoint
    assert {:error, :not_driver} = SessionClient.drive(staged, {:composer, :read})
    assert {:ok, _revision, _draft} = SessionClient.drive(fresh, {:composer, :read})
  end

  for operation <- [
        :connected,
        :sidebar,
        :transcript,
        :start,
        :attach,
        :stop,
        :detach,
        :listing,
        :open,
        :save,
        :path,
        :approval_task,
        :approval_card,
        :viewer,
        :ingest
      ] do
    @tag :tmp_dir
    @tag held_peer: operation
    test "local render, edit, save and quit before #{operation} gets a peer response", %{
      server: server,
      tmp_dir: root,
      held_peer: action
    } do
      register_connected_peer("fixture", server)
      row = ConnectionManager.connected("fixture")
      assert %{node: ^server} = row
      test = self()
      original = Application.fetch_env(:minga, :shutdown_fn)
      # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
      Application.put_env(:minga, :shutdown_fn, fn status -> send(test, {:shutdown, status}) end)

      on_exit(fn ->
        case original do
          # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
          {:ok, fun} -> Application.put_env(:minga, :shutdown_fn, fun)
          # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
          :error -> Application.delete_env(:minga, :shutdown_fn)
        end
      end)

      ctx = start_editor("source", rendering: :enabled, project_root: root)
      # A repeated ExUnit run reuses tmp_dir, but this must be a newly opened
      # file, not a buffer retained under the previous editor's file identity.
      path = Path.join(root, "local-#{System.unique_integer([:positive])}.txt")
      File.write!(path, "local\n")
      remote = Path.join(root, "remote.txt")
      File.write!(remote, "remote\n")

      session =
        if action in [
             :attach,
             :stop,
             :detach,
             :approval_task,
             :approval_card,
             :viewer,
             :ingest,
             :transcript
           ] do
          {:ok, record} = SessionClient.start_session(server, provider: @stub)

          if action in [:stop, :detach, :approval_task, :approval_card, :transcript] do
            assert :ok =
                     Call.call(
                       ctx.editor,
                       {:terminal_attach, {record.session_id, "fixture"}, record.pid,
                        record.token}
                     )
          end

          record
        end

      if action in [:viewer, :ingest] do
        ingest =
          if action == :ingest, do: start_supervised!({MingaEditor.Agent.Ingest, editor: self()})

        Call.replace_state(ctx.editor, fn state ->
          %{state | agent_connection: %{state.agent_connection | agent_ingest: ingest}}
        end)
      end

      if action in [:save, :path] do
        launch_held(:open, ctx, row, nil, remote)

        wait_until(ctx, &(MingaEditor.State.Remote.buffer(&1.remote, row.name, remote) != nil),
          message: "expected the peer file before suspending its owner"
        )
      end

      session = if action == :path, do: file_driver(ctx, row), else: session

      gate = RemoteCallBarrier.arm(server, action, session, remote)

      try do
        launch_held(action, ctx, row, session, remote)
        {caller, request} = RemoteCallBarrier.await(gate)
        identity = {action, row, session && session.pid, remote, request}
        ref = operation_ref(Call.state(ctx.editor).remote, identity)

        still_held = fn ->
          assert operation_ref(Call.state(ctx.editor).remote, identity) == ref
          RemoteCallBarrier.check(gate, caller)
        end

        if action == :ingest do
          ingest = Call.state(ctx.editor).agent_connection.agent_ingest
          send(ingest, {:agent_event, test, {:text_delta, "local token"}})
          assert_receive {:agent_stream_batch, ^test, [{:text_delta, "local token"}]}
        end

        if action in [:sidebar, :listing], do: send_keys_sync(ctx, "<Esc>")

        held =
          if action == :connected do
            pending = Call.state(ctx.editor).remote.session_lists["fixture"]
            assert pending.phase == :pending
            Call.replace_state(ctx.editor, &MingaEditor.Remote.Discovery.refresh/1)
            assert Call.state(ctx.editor).remote.session_lists["fixture"].id == pending.id
            saturate(row)
          else
            []
          end

        assert :ok = MingaEditor.open_file(ctx.editor, path)
        assert Buffer.file_path(active_buffer(ctx)) == path
        assert Buffer.content(active_buffer(ctx)) == "local\n"
        still_held.()
        send_keys_sync(ctx, "iSaved <Esc>")
        :ok = Minga.Test.EditorCase.await_input(ctx)
        assert Buffer.content(active_buffer(ctx)) == "Saved local\n"
        assert Enum.any?(screen_text(ctx), &String.contains?(&1, "Saved local"))
        still_held.()
        send_keys_sync(ctx, ":w<CR>")
        assert File.read!(path) == "Saved local\n"
        still_held.()
        send_keys_sync(ctx, "<Space>qq")

        if action == :save do
          assert %{unsaved: 1} = Call.state(ctx.editor).session.pending_quit
          send_keys_sync(ctx, "<Esc>")
          still_held.()
          send_keys_sync(ctx, "<Space>qqd")
        end

        assert_receive {:shutdown, 0}
        still_held.()
        if held != [], do: assert({:error, :remote_busy} = Work.start(row, :excess, &self/0))
      after
        RemoteCallBarrier.release(gate)
      end
    end
  end

  @tag :tmp_dir
  test "a late file read does not take focus back after editing the same local buffer", %{
    server: server,
    tmp_dir: root
  } do
    register_connected_peer("fixture", server)
    ctx = start_editor("local", rendering: :enabled, project_root: root)
    local = active_buffer(ctx)
    path = Path.join(root, "remote.txt")
    File.write!(path, "remote")
    gate = RemoteCallBarrier.arm(server, :open, nil, path)

    try do
      Call.replace_state(ctx.editor, &RemoteFiles.open_remote_file(&1, "fixture", path))
      {caller, _} = RemoteCallBarrier.await(gate)
      send_keys_sync(ctx, "iEdited <Esc>")
      assert Buffer.content(local) == "Edited local"
      RemoteCallBarrier.check(gate, caller)
    after
      RemoteCallBarrier.release(gate)
    end

    settled =
      wait_until(ctx, &(Remote.buffer(&1.remote, "fixture", path) != nil),
        message: "expected completed background read"
      )

    assert Buffer.content(Remote.buffer(settled.remote, "fixture", path)) == "remote"
    assert active_buffer(ctx) == local
    assert Buffer.content(local) == "Edited local"
  end

  @tag :tmp_dir
  @tag :post_image_redial
  test "agent edits reach an open buffer after automatic retry, never from an old attempt or new consent",
       %{server: server, tmp_dir: root} do
    {manager, row} = dial_managed_peer(server)
    ctx = start_editor("", rendering: :disabled, project_root: root, connection_manager: manager)
    path = Path.join(root, "agent.txt")
    File.write!(path, "original")
    Call.replace_state(ctx.editor, &RemoteFiles.open_remote_file(&1, row.name, path))

    opened =
      wait_until(ctx, &(Remote.buffer(&1.remote, row.name, path) != nil),
        message: "expected the managed file"
      )

    buffer = Remote.buffer(opened.remote, row.name, path)
    event = {:file_changed, path, "original", "retired", "edit-1", "edit_file"}

    # Neither a local edit nor an event queued before the Editor hears about
    # disconnection can use the manager's newly connected row.
    local = self()
    Call.replace_state(ctx.editor, &MingaEditor.Agent.Events.dispatch(&1, local, event))
    assert Buffer.content(buffer) == "original"
    driver = file_driver(ctx, row)
    :ok = :sys.suspend(ctx.editor, Call.timeout())

    fresh =
      try do
        message = {:remote_agent_event, driver.pid, driver.session, event}
        send(ctx.editor, message)
        ReceiveTrace.await_queued(ctx.editor, &(&1 == message))
        true = Node.disconnect(server)
        retry_managed_peer(manager, row)
      after
        :sys.resume(ctx.editor, Call.timeout())
      end

    Call.state(ctx.editor)
    assert Buffer.content(buffer) == "original"
    refute Buffer.dirty?(buffer)

    current = file_driver(ctx, fresh)
    File.write!(path, "agent edit")

    send(
      ctx.editor,
      {:remote_agent_event, current.pid, current.session,
       {:file_changed, path, "original", "agent edit", "edit-2", "edit_file"}}
    )

    Call.state(ctx.editor)
    assert Buffer.content(buffer) == "agent edit"
    refute Buffer.dirty?(buffer)
    ConnectionManager.disconnect(fresh, manager)
    assert_receive :closed
    [offer] = ConnectionManager.destinations(manager)
    ConnectionManager.connect(offer, :replacement, manager)
    assert_receive {:remote_hosts, :replacement, {:connected, replacement}}
    refute ConnectionManager.same_consent?(replacement, fresh)
    snapshot = Buffer.file_sync_revision(buffer)

    assert :stale =
             Minga.Buffer.Process.accept_remote_content(
               buffer,
               snapshot,
               replacement,
               "unrelated"
             )

    assert Buffer.content(buffer) == "agent edit"
  end

  defp file_driver(ctx, row) do
    {:ok, record} = SessionClient.start_session(row.node, provider: @stub)

    assert :ok =
             Call.call(
               ctx.editor,
               {:terminal_attach, {record.session_id, row.name}, record.pid, record.token}
             )

    driver = SessionClient.driver(Call.state(ctx.editor), record.pid)
    assert driver.destination == row
    driver
  end

  @tag :tmp_dir
  @tag :autosave_redial
  test "only a confirmed manual save moves subsequent autosaves to the resumed dial", %{
    server: server,
    tmp_dir: root
  } do
    alias Minga.Buffer.Process, as: BufferProcess
    {manager, row} = dial_managed_peer(server)
    path = Path.join(root, "autosave.txt")
    File.write!(path, "original")

    buffer =
      start_supervised!(
        {BufferProcess,
         content: "original",
         file_path: path,
         storage: {:remote, server, path},
         remote_destination: row}
      )

    assert {:ok, 60_000} = BufferProcess.set_option(buffer, :auto_save_delay_ms, 60_000)
    auto_save_on_peer(buffer, path, "before disconnect")
    Buffer.replace_content(buffer, "manual write")
    true = Node.disconnect(server)
    retry_managed_peer(manager, row)
    token = Call.state(buffer).auto_save_token
    assert is_reference(token)
    send(buffer, {:auto_save, token})
    assert Buffer.dirty?(buffer)
    assert File.read!(path) == "before disconnect"
    assert :ok = Buffer.save(buffer)
    assert File.read!(path) == "manual write"
    auto_save_on_peer(buffer, path, "after reconnect")
  end

  defp auto_save_on_peer(buffer, path, content) do
    Buffer.replace_content(buffer, content)
    token = Call.state(buffer).auto_save_token
    assert is_reference(token)
    send(buffer, {:auto_save, token})
    Minga.Test.HandledObserver.await(buffer, &(not Minga.Buffer.State.dirty?(&1)))
    assert File.read!(path) == content
  end

  @tag :tmp_dir
  @tag :uncertain_redial
  test "a lost acknowledgement permits review after redial, but Reload cannot follow the next dial",
       %{server: server, tmp_dir: root} do
    {manager, row} = dial_managed_peer(server)
    ctx = start_editor("", rendering: :disabled, project_root: root, connection_manager: manager)
    path = Path.join(root, "review.txt")
    File.write!(path, "original\n")
    Call.replace_state(ctx.editor, &RemoteFiles.open_remote_file(&1, row.name, path))

    opened =
      wait_until(
        ctx,
        fn state ->
          Remote.buffer(state.remote, row.name, path) == state.workspace.buffers.active
        end,
        message: "expected the managed remote file"
      )

    buffer = opened.workspace.buffers.active
    assert Buffer.content(buffer) == "original\n"
    Buffer.replace_content(buffer, "sent\n")

    ref = make_ref()

    :ok =
      :telemetry.attach(
        ref,
        [:minga, :remote, :file, :stop],
        &__MODULE__.hold_ack/4,
        {self(), buffer, ref}
      )

    on_exit(fn -> :telemetry.detach(ref) end)
    send_keys_sync(ctx, ":w<CR>")
    assert_receive {^ref, worker}
    monitor = Process.monitor(worker)
    assert File.read!(path) == "sent\n"
    File.touch!(path, 946_684_800)
    assert_not_replayed(path)
    Buffer.replace_content(buffer, "keep my draft\n")
    true = Node.disconnect(server)
    assert_receive {:DOWN, ^monitor, :process, ^worker, _}

    wait_until(
      ctx,
      &(&1.remote.requests == %{} and Minga.Buffer.Process.save_conflict_blocked?(buffer)),
      message: "the uncertain write must settle blocked"
    )

    fresh = retry_managed_peer(manager, row)
    assert {:error, :file_changed} = Buffer.save(buffer)
    review_uncertain_save(ctx, buffer, fresh, path)

    true = Node.disconnect(server)
    current = retry_managed_peer(manager, fresh)
    send_keys_sync(ctx, "<CR>")

    wait_until(
      ctx,
      fn state ->
        state.remote.requests == %{} and
          match?(
            %{title: "Remote reload failed", body: ":disconnected"},
            MingaEditor.UI.NotificationCenter.newest_error(state.feedback.notifications)
          )
      end,
      message: "the retired review must fail even with identical bytes"
    )

    review_uncertain_save(ctx, buffer, current, path)
    send_keys_sync(ctx, "<CR>")

    wait_until(ctx, &(&1.remote.requests == %{} and Buffer.content(buffer) == "sent\n"),
      message: "the new review must permit reload"
    )

    refute Buffer.dirty?(buffer)
    refute Minga.Buffer.Process.save_conflict_blocked?(buffer)
    assert_not_replayed(path)
  end

  @spec hold_ack([atom()], map(), map(), {pid(), pid(), reference()}) :: :ok
  def hold_ack(_, _, %{buffer: buffer, write?: true}, {test, buffer, ref}) do
    :ok = :telemetry.detach(ref)
    owner = Process.monitor(test)
    send(test, {ref, self()})

    receive do
      {:DOWN, ^owner, :process, ^test, _} -> :ok
    end
  end

  def hold_ack(_, _, _, _), do: :ok

  defp review_uncertain_save(ctx, buffer, row, path) do
    assert_not_replayed(path)
    assert Buffer.dirty?(buffer)
    assert Minga.Buffer.Process.save_conflict_blocked?(buffer)
    assert Buffer.content(buffer) == "keep my draft\n"
    send_keys_sync(ctx, ":w<CR>")

    offered =
      wait_until(ctx, &match?({:picker, _}, &1.shell_runtime.state.modal),
        message: "expected the current same-consent review"
      )

    assert {:picker, %{picker_ui: %{context: %{destination: ^row, content: "sent\n"}}}} =
             offered.shell_runtime.state.modal

    assert Buffer.content(buffer) == "keep my draft\n"
    assert Buffer.dirty?(buffer)
    assert Minga.Buffer.Process.save_conflict_blocked?(buffer)
    assert_not_replayed(path)
  end

  defp assert_not_replayed(path) do
    assert File.read!(path) == "sent\n"
    assert File.stat!(path, time: :posix).mtime == 946_684_800
  end

  # Consume the manager's changes in order. A status refresh may publish
  # the previous connected row again before the reconnecting notification.
  defp await_managed_status(manager, status) do
    assert_receive {:remote_hosts, :changed, {:ok, [%{owner: ^manager} = row]}}
    if row.status == status, do: row, else: await_managed_status(manager, status)
  end

  defp retry_managed_peer(manager, row) do
    assert_receive :closed
    retry = await_managed_status(manager, :reconnecting)
    send(manager, {:retry, retry.name, retry.attempt})
    fresh = await_managed_status(manager, :connected)
    assert fresh.attempt != row.attempt
    assert ConnectionManager.same_consent?(row, fresh)
    refute ConnectionManager.offered?(row)
    fresh
  end

  defp dial_managed_peer(server) do
    parent = self()
    # The test peer uses a separate stdio control channel. Yield its setup
    # connection so the real manager owns every dial in this test.
    true = Node.disconnect(server)
    entry = %{name: "redial", node: server, cookie: :abcdefghijklmnopqrstuvwxyz123456}

    manager =
      start_supervised!(
        {ConnectionManager,
         name: nil,
         servers: [entry],
         set_cookie_fun: fn _, _ -> true end,
         connect_fun: &Node.connect/1,
         disconnect_fun: fn peer ->
           Node.disconnect(peer)
           send(parent, :closed)
         end}
      )

    ConnectionManager.lookup(:redial, manager)
    assert_receive {:remote_hosts, :redial, {:ok, [offer]}}
    ConnectionManager.connect(offer, :dial, manager)
    assert_receive {:remote_hosts, :dial, {:connected, row}}
    {manager, row}
  end

  for reload <- [:current, :redial_again] do
    @tag :tmp_dir
    @tag conflict_redial: reload
    test "automatic redial never replays dirty bytes and explicit save reviews the exact attempt: #{reload}",
         %{server: server, tmp_dir: root, conflict_redial: reload} do
      {manager, row} = dial_managed_peer(server)
      path = Path.join(root, "dirty.txt")
      File.write!(path, "original")

      buffer =
        start_supervised!(
          {Minga.Buffer.Process,
           content: "original",
           file_path: path,
           storage: {:remote, server, path},
           remote_destination: row}
        )

      Buffer.replace_content(buffer, "edited")
      true = Node.disconnect(server)
      assert_receive :closed
      assert_receive {:remote_hosts, :changed, {:ok, [%{status: :reconnecting} = retry]}}
      assert {:error, _} = Buffer.save(buffer)
      send(manager, {:retry, retry.name, retry.attempt})

      assert_receive {:remote_hosts, :changed, {:ok, [%{status: :connected} = fresh]}}
                     when fresh.attempt != row.attempt

      assert Buffer.dirty?(buffer)
      assert File.read!(path) == "original"
      assert :ok = Buffer.save(buffer)
      assert File.read!(path) == "edited"
      refute Buffer.dirty?(buffer)

      ctx =
        Minga.Test.EditorCase.start_editor_with_buffer(buffer,
          rendering: :disabled,
          connection_manager: manager
        )

      Buffer.replace_content(buffer, "keep my draft")
      true = Node.disconnect(server)
      assert_receive :closed
      assert_receive {:remote_hosts, :changed, {:ok, [%{status: :reconnecting} = retry]}}
      File.write!(path, "changed on the server")
      send(manager, {:retry, retry.name, retry.attempt})

      assert_receive {:remote_hosts, :changed, {:ok, [%{status: :connected} = resumed]}}
                     when resumed.attempt != row.attempt and resumed.attempt != fresh.attempt

      send_keys_sync(ctx, ":w<CR>")

      offered =
        wait_until(ctx, &match?({:picker, _}, &1.shell_runtime.state.modal),
          message: "the conflict must be reviewed on the new attempt"
        )

      assert {:picker,
              %{picker_ui: %{context: %{destination: ^resumed, content: "changed on the server"}}}} =
               offered.shell_runtime.state.modal

      current =
        if reload == :redial_again do
          true = Node.disconnect(server)
          retry_managed_peer(manager, resumed)
        else
          resumed
        end

      send_keys_sync(ctx, "<CR>")

      wait_until(ctx, &(&1.remote.requests == %{}),
        message: "expected an offered reload settlement"
      )

      if reload == :current do
        assert Buffer.content(buffer) == "changed on the server"
        refute Buffer.dirty?(buffer)
      else
        assert Buffer.content(buffer) == "keep my draft"
        assert Buffer.dirty?(buffer)
      end

      ConnectionManager.disconnect(current, manager)
      assert_receive :closed
      [offer] = ConnectionManager.destinations(manager)
      ConnectionManager.connect(offer, :redial, manager)
      assert_receive {:remote_hosts, :redial, {:connected, replacement}}
      refute ConnectionManager.same_consent?(replacement, row)
      Buffer.replace_content(buffer, "new edits")
      assert {:error, _} = Buffer.force_save(buffer)
      assert Buffer.dirty?(buffer)
      assert File.read!(path) == "changed on the server"
    end
  end

  for first <- [:earlier, :latest] do
    @tag first_start: first
    test "only the last admitted Start takes the foreground when #{first} finishes first", %{
      server: a,
      first_start: first
    } do
      %{server: b} = start_server(%{})
      register_connected_peer("earlier", a)
      register_connected_peer("latest", b)
      ctx = start_editor("source", rendering: :disabled)
      local = active_buffer(ctx)

      gates = %{
        earlier: RemoteCallBarrier.arm(a, :start, nil, nil),
        latest: RemoteCallBarrier.arm(b, :start, nil, nil)
      }

      try do
        for choice <- [:earlier, :latest] do
          Call.replace_state(
            ctx.editor,
            &AgentSession.start_remote_session(&1, Atom.to_string(choice))
          )

          RemoteCallBarrier.await(gates[choice])
        end

        RemoteCallBarrier.release(gates[first])

        if first == :earlier do
          wait_until(
            ctx,
            &match?(%{phase: :ready, entries: [_ | _]}, &1.remote.session_lists["earlier"]),
            message: "expected the older result in discovery only"
          )

          assert active_buffer(ctx) == local
          assert Conversations.session(Call.state(ctx.editor)) == nil
          assert Call.state(ctx.editor).remote.pending_open == nil
          RemoteCallBarrier.release(gates.latest)
        end

        attached =
          wait_until(
            ctx,
            fn state ->
              session = Conversations.session(state)
              is_pid(session) and node(session) == b
            end,
            message: "the latest foreground start owns attachment"
          )

        selected = Conversations.session(attached)

        if first == :latest do
          RemoteCallBarrier.release(gates.earlier)

          settled =
            wait_until(
              ctx,
              &match?(%{phase: :ready, entries: [_ | _]}, &1.remote.session_lists["earlier"]),
              message: "expected the older result in discovery only"
            )

          assert Conversations.session(settled) == selected
          assert settled.remote.pending_open == nil
        end
      after
        for {_, gate} <- gates, do: RemoteCallBarrier.release(gate)
      end
    end
  end

  @tag :tmp_dir
  @tag :queued_revocation
  test "a cross-VM credential rotation wins over a queued save success without a driver change",
       %{server: server, tmp_dir: root} do
    {row, path, replacement} = registry_endpoint(server, root)
    ctx = start_editor("source", rendering: :disabled, project_root: root)

    {:ok, %{session_id: id, pid: session, token: token} = record} =
      SessionClient.start_session(server, provider: Minga.Test.SessionSlowMockProvider)

    :ok = Call.call(ctx.editor, {:terminal_attach, {id, "fixture"}, session, token})
    driver = SessionClient.driver(Call.state(ctx.editor), session)
    assert driver.destination == row
    identity = queue_input(driver, session, id)
    origin = {id, session, id}
    Call.replace_state(ctx.editor, &QueuedInputEdit.open(&1, origin, identity, driver))

    opened =
      wait_until(ctx, &match?({:open, _, _, _, _}, &1.interaction.queued_input_edit),
        message: "expected remote queue read"
      )

    buffer = opened.workspace.buffers.active
    Buffer.replace_content(buffer, "edited text")
    gate = RemoteCallBarrier.arm(server, :queue_save, record, identity)

    try do
      Call.replace_state(ctx.editor, fn state ->
        {:handled, next} = QueuedInputEdit.save_if_active(state)
        next
      end)

      {_, {:remote_composer, ^id, _, {:edit_queued_input, ^identity, "edited text"}}} =
        RemoteCallBarrier.await(gate)

      scheduler = GenServer.whereis(opened.effect_scheduler)
      %{running: %{id: request}} = Call.state(scheduler).lanes[{:queued_input_edit, origin}]
      :ok = :sys.suspend(ctx.editor, Call.timeout())
      RemoteCallBarrier.release(gate)

      ReceiveTrace.await_queued(ctx.editor, fn
        {:effect_result, ^scheduler,
         %Outcome{request: %{id: ^request}, value: {:completed, :saved}}} ->
          true

        _ ->
          false
      end)

      assert :ok = :erpc.call(server, Config, :upsert, [path, replacement])
      assert ConnectionManager.current?(row)
    after
      :sys.resume(ctx.editor, Call.timeout())
      RemoteCallBarrier.release(gate)
    end

    settled =
      wait_until(ctx, &match?({:open, _, _, _, _}, &1.interaction.queued_input_edit),
        message: "expected queued save settlement"
      )

    assert SessionClient.driver(settled, session) == driver
    assert {:open, ^buffer, ^origin, ^identity, ^driver} = settled.interaction.queued_input_edit
    assert Buffer.dirty?(buffer)
    assert Buffer.content(buffer) == "edited text"
    assert settled.shell_runtime.state.notice.message =~ "not confirmed"
    Attachment.retire(driver)
  end

  @tag :status_expiry
  test "the exact scheduler deadline ends Checking while RemoteAPI.status is held", %{
    server: server
  } do
    alias MingaEditor.Shell.Traditional.HostsDrawerWorkflow
    # Startup can schedule the first probe; arm before the peer is visible.
    gate = RemoteCallBarrier.arm(server, :status, nil, nil)

    try do
      ctx = start_editor("local", rendering: :disabled)
      register_connected_peer("fixture", server)
      row = ConnectionManager.connected("fixture")

      opened =
        Call.replace_state(ctx.editor, fn state ->
          state
          |> HostsDrawerWorkflow.open(nodes: [row])
          |> MingaEditor.Effects.RemoteStatusCheck.schedule_destination(row)
        end)

      key = {:remote_status_check, row.name}
      assert {ref, ^row} = opened.remote.effects[key]
      assert HostsDrawerWorkflow.shown(opened).probes[row] == :pending
      {caller, :drain_status} = RemoteCallBarrier.await(gate)

      {:current_stacktrace, frames} =
        :erpc.call(server, Process, :info, [caller, :current_stacktrace])

      assert Enum.any?(frames, &match?({MingaAgent.RemoteAPI, :status, _, _}, &1))

      assert %{running: %{id: ^ref, destination: ^row}} =
               Call.state(opened.effect_scheduler).lanes[key]

      send(GenServer.whereis(opened.effect_scheduler), {:effect_timeout, ref})

      settled =
        wait_until(ctx, &(!Map.has_key?(&1.remote.effects, key)),
          message: "expected deadline to retire the probe"
        )

      assert HostsDrawerWorkflow.shown(settled).probes[row] == :unavailable
      assert settled.feedback.remote_versions == opened.feedback.remote_versions
      RemoteCallBarrier.check(gate, caller)
    after
      RemoteCallBarrier.release(gate)
    end
  end

  for action <- [:queue_read, :queue_save] do
    @tag :tmp_dir
    @tag queue_action: action
    test "a held #{action} uses the peer allowance and never marks a retired editor's text saved",
         %{server: server, tmp_dir: root, queue_action: action} do
      register_connected_peer("fixture", server)
      ctx = start_editor("source", rendering: :enabled, project_root: root)
      path = Path.join(root, "source.txt")
      File.write!(path, "local")

      {:ok, %{session_id: id, pid: session, token: token} = record} =
        SessionClient.start_session(server, provider: Minga.Test.SessionSlowMockProvider)

      :ok = Call.call(ctx.editor, {:terminal_attach, {id, "fixture"}, session, token})
      state = Call.state(ctx.editor)
      driver = SessionClient.driver(state, session)
      identity = queue_input(driver, session, id)
      origin = {id, session, id}

      open = fn ->
        Call.replace_state(ctx.editor, &QueuedInputEdit.open(&1, origin, identity, driver))
      end

      scratch =
        if action == :queue_save do
          open.()

          opened =
            wait_until(ctx, &match?({:open, _, _, _, _}, &1.interaction.queued_input_edit),
              message: "expected the real remote queued text"
            )

          buffer = opened.workspace.buffers.active
          assert Buffer.content(buffer) == "queued text"
          Buffer.replace_content(buffer, "edited text")
          buffer
        end

      gate = RemoteCallBarrier.arm(server, action, record, identity)

      try do
        if scratch do
          Call.replace_state(ctx.editor, fn current ->
            {:handled, saving} = QueuedInputEdit.save_if_active(current)
            saving
          end)
        else
          open.()
        end

        {caller, {:remote_composer, ^id, {endpoint, _}, _}} = RemoteCallBarrier.await(gate)
        assert driver.pid == endpoint
        scheduler = Call.state(ctx.editor).effect_scheduler

        %{running: %{peer: ^server, session_origin: {^session, ^endpoint}, id: ref}} =
          Call.state(scheduler).lanes[{:queued_input_edit, origin}]

        :ok = MingaEditor.open_file(ctx.editor, path)
        send_keys_sync(ctx, "iSaved <Esc>:w<CR>")
        assert File.read!(path) == "Saved local"
        assert EffectScheduler.admitted?(scheduler, ref)
        RemoteCallBarrier.check(gate, caller)

        Call.replace_state(
          ctx.editor,
          &Conversations.update(&1, id, fn conversation ->
            Conversation.set_remote_driver(conversation, nil)
          end)
        )
      after
        RemoteCallBarrier.release(gate)
      end

      settled =
        wait_until(
          ctx,
          fn current ->
            case current.interaction.queued_input_edit do
              nil -> true
              {:open, _, _, _, _} -> true
              _ -> false
            end
          end,
          message: "the old driver cannot own a late result"
        )

      if scratch do
        assert Buffer.dirty?(scratch)
        assert Buffer.content(scratch) == "edited text"
      else
        refute settled.interaction.queued_input_edit
      end

      assert Buffer.file_path(active_buffer(ctx)) == path
      Attachment.retire(driver)
    end
  end

  defp queue_input(driver, session, id) do
    text = "queued text"
    :ok = SessionClient.drive(driver, {:prompt, "Keep this turn open"})
    {:ok, target} = :erpc.call(node(session), Session, :queue_target, [session, id])
    draft = %DraftSnapshot{text: text, cursor: {0, 0}, attachments: [], paste_blocks: []}
    {:ok, 1} = SessionClient.drive(driver, {:composer, {:save, 0, draft}})
    submission = String.duplicate("q", 24)

    {:ok, _receipt} =
      SessionClient.drive(
        driver,
        {:composer, {:queue, target, :follow_up, {1, submission, [], text}, text}}
      )

    {:ok, %{pending: [%{identity: identity}]}} =
      SessionClient.drive(driver, {:composer, :read_queue_contents})

    identity
  end

  for ingest? <- [false, true] do
    @tag viewer_ingest: ingest?
    test "a live control event during viewer attach survives installation, ingest=#{ingest?}", %{
      server: server,
      viewer_ingest: ingest?
    } do
      register_connected_peer("fixture", server)
      ctx = start_editor("source", rendering: :disabled)

      {:ok, %{session_id: id, pid: session, token: token} = record} =
        SessionClient.start_session(server, provider: @stub)

      ingest = if ingest?, do: start_supervised!({MingaEditor.Agent.Ingest, editor: ctx.editor})

      Call.replace_state(ctx.editor, fn state ->
        %{state | agent_connection: %{state.agent_connection | agent_ingest: ingest}}
      end)

      handle =
        MingaAgent.Subagent.Handle.new(
          session_id: id,
          pid: session,
          task: "Review",
          token: token,
          host: "fixture",
          node: server,
          parent_pid: self()
        )

      gate = RemoteCallBarrier.arm(server, :transcript, record, nil)
      target = MingaAgent.ToolApproval.Target.new(id, "request", "call")

      try do
        send(ctx.editor, {:minga_event, :background_subagent_started, handle})
        {caller, _} = RemoteCallBarrier.await(gate)

        [viewer] =
          for {_, {EventDispatcher, {^handle, _, viewer}, _}} <-
                Call.state(ctx.editor).remote.requests,
              do: viewer

        preview = MingaAgent.ToolApproval.Preview.new(:diff, "Edit source", [])
        approval = MingaAgent.ToolApproval.Public.new(target, "edit", %{}, preview)
        send(viewer, {:agent_event, session, {:approval_pending, approval}})

        assert :error =
                 MingaEditor.Agent.Tasks.fetch(
                   Call.state(ctx.editor).agent_connection.tasks,
                   session
                 )

        RemoteCallBarrier.check(gate, caller)
      after
        RemoteCallBarrier.release(gate)
      end

      wait_until(
        ctx,
        fn state ->
          match?(
            {:ok, %{approval: %{approval: %{target: ^target}}}},
            MingaEditor.Agent.Tasks.fetch(state.agent_connection.tasks, session)
          )
        end,
        message: "expected the approval emitted before the broker reply"
      )
    end
  end

  defp saturate(row) do
    parent = self()

    jobs =
      for _ <- 1..(Work.capacity() - 1)//1 do
        assert {:ok, _} =
                 Work.start(row, :load, fn ->
                   send(parent, {:admitted, self()})
                   SessionClient.list_sessions(row.node)
                 end)

        assert_receive {:admitted, worker}
        worker
      end

    assert {:error, :remote_busy} = Work.start(row, :excess, &self/0)
    jobs
  end

  defp launch_held(:transcript, ctx, _, record, _) do
    driver = SessionClient.driver(Call.state(ctx.editor), record.pid)
    send(ctx.editor, {:remote_agent_event, driver.pid, record.pid, :messages_changed})
  end

  defp launch_held(:save, ctx, _, _, _) do
    send_keys_sync(ctx, "iSending <Esc>:w<CR>")
  end

  defp launch_held(:path, ctx, _, driver, _) do
    event = {:file_changed, "remote.txt", "remote\n", "new\n", "write", "edit"}
    send(ctx.editor, {:remote_agent_event, driver.pid, driver.session, event})
  end

  defp launch_held(action, ctx, _, record, _) when action in [:approval_card, :approval_task] do
    target = MingaAgent.ToolApproval.Target.new(record.session_id, "request-1", "call-1")
    preview = MingaAgent.ToolApproval.Preview.new(:diff, "Edit lib/a.ex +2", [])
    approval = MingaAgent.ToolApproval.Public.new(target, "edit", %{}, preview)
    driver = SessionClient.driver(Call.state(ctx.editor), record.pid)
    send(ctx.editor, {:remote_agent_event, driver.pid, record.pid, {:approval_pending, approval}})

    Call.replace_state(ctx.editor, fn state ->
      case action do
        :approval_task ->
          MingaEditor.Agent.TaskWorkflow.answer_presented(state, record.pid, target, :approve)

        :approval_card ->
          MingaEditor.Commands.AgentSubStates.respond_to_tool_approval(state, target, :approve)
      end
    end)
  end

  defp launch_held(:connected, ctx, row, _, _) do
    event = %NodeConnectedEvent{
      server_name: row.name,
      node: row.node,
      connected_at: DateTime.utc_now(),
      destination: row
    }

    send(ctx.editor, {:minga_event, :node_connected, event})
  end

  defp launch_held(:sidebar, ctx, _, _, _),
    do: Call.replace_state(ctx.editor, &SessionsSidebarWorkflow.open/1)

  defp launch_held(:start, ctx, row, _, _),
    do: Call.replace_state(ctx.editor, &AgentSession.start_remote_session(&1, row.name))

  defp launch_held(:attach, ctx, row, record, _) do
    Call.replace_state(
      ctx.editor,
      &AgentSession.connect_remote_session(
        &1,
        row.name,
        record.session_id,
        record.pid,
        record.token
      )
    )
  end

  defp launch_held(:stop, ctx, _, _, _),
    do: Call.replace_state(ctx.editor, &AgentSession.stop_current_session/1)

  defp launch_held(:detach, ctx, _, _, _),
    do: Call.replace_state(ctx.editor, &AgentSession.detach_current_remote_session/1)

  defp launch_held(:listing, ctx, _, _, _),
    do: Call.replace_state(ctx.editor, &RemoteFiles.find_remote_file/1)

  defp launch_held(:open, ctx, row, _, path),
    do: Call.replace_state(ctx.editor, &RemoteFiles.open_remote_file(&1, row.name, path))

  defp launch_held(action, ctx, row, record, _) when action in [:viewer, :ingest] do
    handle =
      MingaAgent.Subagent.Handle.new(
        session_id: record.session_id,
        pid: record.pid,
        task: "Review",
        token: record.token,
        host: row.name,
        node: row.node
      )

    send(ctx.editor, {:minga_event, :background_subagent_started, handle})
  end

  defp operation_ref(remote, {:attach, _, session, _, {:broker_commit_editor, endpoint, _}}) do
    [ref] =
      for {_, {id, entries}} <- remote.pending_attachments,
          {"fixture", _, ^session, %{pid: ^endpoint}} <- entries,
          do: id

    ref
  end

  defp operation_ref(remote, {:save, row, _, path, _}) do
    buffer = Remote.buffer(remote, row.name, path)

    assert %{ref: ref, target: ^row, path: ^path, action: :save, content: "Sending remote\n"} =
             Call.state(buffer).remote_io

    ref
  end

  defp operation_ref(remote, {action, row, session, path, request}) do
    [ref] =
      for {ref, {handler, context, ^row}} <- remote.requests,
          matches_operation?(action, request, {handler, context}, session, path),
          do: ref

    ref
  end

  defp matches_operation?(action, _, {MingaEditor.Remote.Discovery, {"fixture", _}}, _, _)
       when action in [:connected, :sidebar], do: true

  defp matches_operation?(:listing, _, {RemoteFiles, {:listing, _}}, _, _), do: true
  defp matches_operation?(:open, _, {RemoteFiles, {:open, _, _, _, path}}, _, path), do: true

  defp matches_operation?(
         :path,
         _,
         {MingaEditor.Agent.FileEventWorkflow, {{_, "remote.txt"}, _, _}},
         _,
         _
       ),
       do: true

  defp matches_operation?(:start, _, {AgentSession, {:start, _, _}}, _, _), do: true

  defp matches_operation?(
         :transcript,
         {:editor_transcript, :snapshot},
         {MingaEditor.Agent.TranscriptSync, {:remote, _, endpoint}},
         _,
         _
       )
       when is_pid(endpoint), do: true

  defp matches_operation?(
         :stop,
         _,
         {MingaEditor.Remote.Operation, {session, _, AgentSession, {:stop, session}}},
         session,
         _
       ),
       do: true

  defp matches_operation?(
         :detach,
         {:broker_detach, grant},
         {AgentSession, {:detach, %{session: session, pid: endpoint}, _}},
         session,
         _
       ),
       do: grant == endpoint or match?({^endpoint, _}, grant)

  defp matches_operation?(
         action,
         {:respond_to_approval_as, endpoint, target, :approve},
         {MingaEditor.Remote.Operation, {session, %{pid: endpoint}, _, {_, target}}},
         session,
         _
       )
       when action in [:approval_card, :approval_task], do: true

  defp matches_operation?(
         action,
         {:broker_attach, endpoint, :viewer, false},
         {EventDispatcher, {%{pid: session}, _, endpoint}},
         session,
         _
       )
       when action in [:ingest, :viewer], do: true

  defp matches_operation?(_, _, _, _, _), do: false

  test "terminal readiness requires an installed driver and detach releases it exactly once", %{
    server: server
  } do
    assert {:ok, %{session_id: id, pid: session, token: token}} =
             SessionClient.start_session(server, provider: @stub)

    register_connected_peer("fixture", server)
    editor = start_editor("ordinary source", rendering: :disabled)
    :ok = :sys.suspend({SessionManager, server}, Call.timeout())

    launch =
      Task.async(fn ->
        GenServer.call(
          editor.editor,
          {:terminal_attach, {id, "fixture"}, session, token},
          Call.timeout()
        )
      end)

    try do
      held =
        wait_until(editor, &(&1.remote.terminal_wait != nil),
          message: "expected the editor to await the broker"
        )

      refute SessionClient.driver(held, session)

      assert {:error, :not_attached} =
               GenServer.call(editor.editor, :terminal_detach, Call.timeout())

      assert Task.yield(launch, 0) == nil
    after
      :ok = :sys.resume({SessionManager, server}, Call.timeout())
    end

    assert :ok = Task.await(launch, Call.timeout())
    assert %Attachment{} = driver = SessionClient.driver(Call.state(editor.editor), session)
    assert {:ok, _, _} = SessionClient.drive(driver, {:composer, :read})
    assert :ok = GenServer.call(editor.editor, :terminal_detach, Call.timeout())
    assert {:error, :not_driver} = SessionClient.drive(driver, {:composer, :read})
    assert SessionClient.driver(Call.state(editor.editor), session) == nil

    assert {:error, :not_attached} =
             GenServer.call(editor.editor, :terminal_detach, Call.timeout())

    assert {:ok, ^session} = SessionClient.session_pid(server, id)
  end

  test "equivalent remote selections share one pending driver and the latest source jump",
       %{server: server} do
    assert {:ok, %{session_id: id, pid: session}} =
             SessionClient.start_session(server, provider: @stub)

    register_connected_peer("fixture", server)
    editor = start_editor("ordinary source\nsecond line\n", rendering: :disabled)
    send_keys_sync(editor, "j")
    key = {id, "fixture"}

    open = &ConversationRestore.schedule(&1, key, "old-call", nil)

    endpoint =
      try do
        Call.replace_state(editor.editor, &pause_at_stage(&1, open, session))
        first = pending_editor_endpoint(editor, id, nil)
        await_broker_request(editor, session, first)

        Call.replace_state(editor.editor, &ConversationRestore.schedule(&1, key, "new-call", nil))
        assert [^first] = broker_requests(session)
        first
      after
        :ok = :sys.resume(session)
      end

    state =
      wait_until(
        editor,
        fn state ->
          Conversations.focused_id(state) == id and
            match?(%DraftSave{request: {:ready, _, _}}, state.workspace.agent_ui.draft_save)
        end,
        message: "expected the latest selection to open the shared remote driver"
      )

    assert %Attachment{pid: ^endpoint} = first = SessionClient.driver(state, session)

    assert state.workspace.agent_ui.panel.transcript.provenance_jump.target ==
             {:tool_call_id, "new-call"}

    state = send_keys_sync(editor, "q")
    assert Buffer.cursor(state.workspace.buffers.active) == {1, 0}

    Call.replace_state(
      editor.editor,
      &MingaEditor.Commands.AgentSession.detach_current_remote_session/1
    )

    wait_until(
      editor,
      fn state ->
        is_nil(SessionClient.driver(state, session)) and
          is_nil(Session.subscriber_role(session, endpoint))
      end,
      observe: [session],
      message: "expected detach to retire the exact installed endpoint"
    )

    Call.replace_state(editor.editor, &ConversationRestore.schedule(&1, key, nil, nil))

    state =
      wait_until(
        editor,
        fn state ->
          Conversations.focused_id(state) == id and
            match?(%DraftSave{request: {:ready, _, _}}, state.workspace.agent_ui.draft_save)
        end,
        message: "expected the detached Session to reattach through a fresh driver"
      )

    assert %Attachment{pid: fresh} = driver = SessionClient.driver(state, session)
    refute fresh == endpoint
    assert {:error, :not_driver} = SessionClient.drive(first, {:composer, :read})
    assert {:ok, 0, nil} = SessionClient.drive(driver, {:composer, :read})
  end

  for via <- [:detach, :different_source] do
    @tag cancel_via: via
    @tag :tmp_dir
    test "pending remote cancellation through #{via} frees the seat only after broker cleanup",
         %{server: server, cancel_via: via, tmp_dir: dir} do
      assert {:ok, %{session_id: id, pid: session, token: token}} =
               SessionClient.start_session(server, provider: @stub)

      assert {:ok, %{session_id: other, pid: other_session, token: other_token}} =
               SessionClient.start_session(server, provider: @stub)

      editor = start_editor("ordinary source\nsecond line\n", rendering: :disabled)
      key = {id, "fixture"}
      open = &ConversationRestore.schedule_remote(&1, key, session, token, 0)
      Call.replace_state(editor.editor, &pause_at_stage(&1, open, session))

      {endpoint, withdrawn} =
        try do
          endpoint = pending_editor_endpoint(editor, id, nil)
          await_broker_request(editor, session, endpoint)

          if via == :detach do
            Call.replace_state(
              editor.editor,
              &MingaEditor.Commands.AgentSession.detach_current_remote_session/1
            )
          else
            source = Path.join(dir, "different.txt")
            File.write!(source, "under the same pane ID\n")
            assert :ok = MingaEditor.open_file(editor.editor, source)
          end

          blocked = Call.replace_state(editor.editor, open)

          assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(blocked) ==
                   "That conversation is unavailable"

          assert Conversations.focused_id(blocked) == nil
          assert [^endpoint] = broker_requests(session)

          Call.replace_state(editor.editor, fn state ->
            ConversationRestore.schedule_remote(
              state,
              {other, "fixture"},
              other_session,
              other_token,
              0
            )
          end)

          wait_until(editor, &(Conversations.focused_id(&1) == other),
            message: "expected the unrelated peer conversation to remain available"
          )

          {endpoint, pending_driver(Call.state(editor.editor), id)}
        after
          :ok = :sys.resume(session)
        end

      monitor = Process.monitor(endpoint)
      assert_receive {:DOWN, ^monitor, :process, ^endpoint, _reason}

      state =
        wait_until(editor, &(not Remote.blocked?(&1.remote, key, session)),
          message: "expected the exact broker detach confirmation to clear the gate"
        )

      assert nil == Session.subscriber_role(session, endpoint)
      assert Conversations.focused_id(state) == other
      assert :error = Conversations.fetch(state, id)

      assert {:error, :not_driver} = SessionClient.drive(withdrawn, {:composer, :read})

      Call.replace_state(editor.editor, open)

      current =
        wait_until(editor, &(Conversations.focused_id(&1) == id),
          message: "expected an explicit open to acquire a fresh driver after cleanup"
        )

      assert %Attachment{pid: replacement} = SessionClient.driver(current, session)
      refute replacement == endpoint
    end
  end

  test "a withdrawn legacy endpoint with no receipt cannot authorize cleanup or poison a replacement Session",
       %{server: server} do
    assert {:ok, %{session_id: id, pid: session, token: token}} =
             SessionClient.start_session(server, provider: @stub)

    editor = start_editor("ordinary source\n", rendering: :disabled)

    {%Attachment{pid: endpoint, capability: capability} = driver, deadline} =
      start_attachment_with_deadline(editor.editor, id, session)

    assert {:ok, %{role: :driver} = attached} =
             :erpc.call(server, RemoteAPI, :attach, [id, token, endpoint, [role: :driver]])

    assert :ok = Attachment.bind(driver, session, token)
    monitor = Process.monitor(endpoint)
    key = {id, "fixture"}

    effect = %ConversationRestore{
      context: %{},
      key: key,
      origin: {1, {:empty, :semantic}},
      destination: server
    }

    request = Request.new(effect, {:open_remote_conversation, key}, Policy.latest_wins())
    {entry, replay} = ConversationRestore.remote_attachment(id, "fixture", session, 0, attached)
    result = Outcome.completed(request, {Conversation.set_remote_driver(entry, driver), replay})

    trace = ReceiveTrace.start(endpoint)

    try do
      Call.replace_state(editor.editor, fn state ->
        state = stage_attachment(state, request, driver)
        attachment_ref = {request.resource, request.id}

        intent = %{
          key: key,
          expected_session: session,
          origin: effect.origin,
          tool_call: nil,
          source: nil
        }

        remote = state.remote |> Remote.put_open(attachment_ref, intent) |> Remote.withdraw_open()
        {updated, _outcome} = ConversationRestore.apply(%{state | remote: remote}, result)
        updated
      end)

      ReceiveTrace.await(
        trace,
        &match?({:attachment_cast, ^capability, {:release, _, _}}, &1)
      )

      # The endpoint has no receipt for this release. Deliver its real deadline instead of waiting 15 seconds.
      Process.cancel_timer(deadline)
      send(endpoint, {:timeout, deadline, :unclaimed})
      assert_receive {:DOWN, ^monitor, :process, ^endpoint, :normal}
    after
      ReceiveTrace.stop(trace)
    end

    Call.replace_state(
      editor.editor,
      &ConversationRestore.schedule_remote(&1, key, session, token, 0)
    )

    failed =
      wait_until(
        editor,
        fn state ->
          MingaEditor.Shell.Traditional.NoticeWorkflow.message(state) ==
            "Reopen the editor to reconnect this conversation"
        end,
        message: "expected the older-peer recovery notice"
      )

    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(failed) ==
             "Reopen the editor to reconnect this conversation"

    assert :error = Conversations.fetch(failed, id)

    assert :ok = :erpc.call(server, SessionManager, :stop_session, [id])

    assert {:ok, %{session_id: ^id, pid: replacement, token: fresh_token}} =
             SessionClient.start_session(server, session_id: id, provider: @stub)

    refute replacement == session

    Call.replace_state(editor.editor, fn state ->
      ConversationRestore.schedule_remote(state, key, replacement, fresh_token, 0)
    end)

    current =
      wait_until(editor, &(Conversations.focused_id(&1) == id),
        message: "expected independently proven replacement Session to remain available"
      )

    assert %Attachment{session: ^replacement} = SessionClient.driver(current, replacement)
    assert nil == SessionClient.driver(current, session)
  end

  defp start_attachment_with_deadline(editor, id, session) do
    starter =
      Task.async(fn ->
        assert_receive :start_attachment
        Attachment.start(editor, id, session)
      end)

    trace = :trace.session_create(__MODULE__, self(), [])

    try do
      match = [{[:_, :_, :unclaimed], [], [{:return_trace}]}]
      assert 1 = :trace.function(trace, {:erlang, :start_timer, 3}, match, [:global])
      assert 1 = :trace.process(trace, starter.pid, true, [:call, :set_on_spawn])
      send(starter.pid, :start_attachment)
      assert {:ok, %Attachment{pid: endpoint} = driver} = Task.await(starter, Call.timeout())
      assert_receive {:trace, ^endpoint, :return_from, {:erlang, :start_timer, 3}, deadline}
      {driver, deadline}
    after
      :trace.session_destroy(trace)
    end
  end

  defp prepare_reservation(server, id, session, token) do
    assert {:ok, driver} = Attachment.start(self(), id, session)

    assert {:ok, ref} =
             :erpc.call(server, RemoteAPI, :prepare_editor_attachment, [
               {id, session},
               token,
               driver.pid
             ])

    Attachment.prepared(driver, ref)
  end

  defp commit_reservation(server, id, session, token, driver) do
    opts = [role: :driver, questions?: true, editor_reservation: {session, driver.reservation}]
    :erpc.call(server, RemoteAPI, :attach, [id, token, driver.pid, opts])
  end

  defp pause_at_stage(state, open, session) do
    state = open.(state)

    receive do
      {:"$gen_call", from, {:stage_remote_attachment, _request, _endpoint, _fenced} = call} ->
        :ok = :sys.suspend(session)
        {:reply, :ok, state} = MingaEditor.handle_call(call, from, state)
        GenServer.reply(from, :ok)
        state
    after
      wait_timeout() -> flunk("worker did not stage the reserved endpoint")
    end
  end

  defp pending_editor_endpoint(editor, id, previous) do
    state =
      wait_until(editor, fn state -> pending_driver(state, id, previous) != nil end,
        message: "expected a fresh pending endpoint"
      )

    pending_driver(state, id, previous).pid
  end

  defp pending_driver(state, id, previous \\ nil) do
    Enum.find_value(state.remote.pending_attachments, fn {_lane, {_request, endpoints}} ->
      Enum.find_value(endpoints, fn
        {"fixture", ^id, _session, %Attachment{pid: endpoint} = driver}
        when endpoint != previous ->
          driver

        _other ->
          nil
      end)
    end)
  end

  # The Session is suspended, so the only fact to wait on is the broker's request reaching its mailbox.
  defp await_broker_request(_editor, session, endpoint) do
    trace = ReceiveTrace.start(session)

    unless endpoint in broker_requests(session) do
      ReceiveTrace.await(
        trace,
        &match?({:"$gen_call", _from, {:broker_commit_editor, ^endpoint, _}}, &1)
      )
    end

    ReceiveTrace.stop(trace)
  end

  defp broker_requests(session) do
    {:messages, messages} = :erpc.call(node(session), Process, :info, [session, :messages])

    for {:"$gen_call", _reply, {:broker_commit_editor, endpoint, _reservation}} <- messages,
        do: endpoint
  end

  @tag :tmp_dir
  test "project recovery reopens the exact remote conversation and its saved draft beside source",
       %{server: server, tmp_dir: dir} do
    assert {:ok, %{session_id: id, pid: session, token: token}} =
             SessionClient.start_session(server, provider: @stub)

    assert {:ok, %{session_id: other, pid: other_session}} =
             SessionClient.start_session(server, provider: @stub)

    driver = attach_editor(id, session, token)
    text = "unsent draft on the saved peer"
    draft = %DraftSnapshot{text: text, cursor: {0, 4}, attachments: [], paste_blocks: []}
    assert {:ok, 1} = SessionClient.drive(driver, {:composer, {:save, 0, draft}})
    assert :ok = SessionClient.drive(driver, :detach)

    server_name = "recovery-#{System.unique_integer([:positive])}"
    register_connected_peer(server_name, server)
    source = Path.join(dir, "source.txt")
    File.write!(source, "a source line\nsecond line here\n")
    session_dir = Path.join(dir, "project-sessions")
    source_pane = %Pane{file: source, cursor_line: 1, cursor_col: 2}

    remote_pane = %Pane{
      session_id: id,
      server_name: server_name,
      endpoint: Atom.to_string(server)
    }

    assert :ok =
             Minga.Session.save(
               %Snapshot{
                 version: 2,
                 project_root: dir,
                 buffers: [%BufferEntry{file: source, cursor_line: 1, cursor_col: 2}],
                 active_file: source,
                 active_pane: 1,
                 layout: {:split, :vertical, {:pane, source_pane}, {:pane, remote_pane}, 0}
               },
               session_dir: session_dir,
               project_root: dir
             )

    editor =
      start_editor("",
        empty: true,
        project_root: dir,
        session_dir: session_dir,
        rendering: :disabled
      )

    saved =
      wait_until(editor, &(Conversations.focused_id(&1) == id),
        message: "expected an inert saved pane"
      )

    assert {:ok, %{session: nil, remote_session: %{connection_status: :disconnected}}} =
             Conversations.fetch(saved, id)

    cancel_during_pane_handoff(editor, server, id)
    replace_during_pane_handoff(editor, server, id, session, dir, :broker_wait)
    replace_during_pane_handoff(editor, server, id, session, dir, :queued_result)
    replace_during_pane_handoff(editor, server, id, session, dir, :queued_confirmation)
    lose_staged_driver(editor, server, id, session, dir, :before_acceptance)
    lose_staged_driver(editor, server, id, session, dir, :before_commit)
    replace_during_pane_handoff(editor, server, id, session, dir, :accept_first)

    # Acceptance won the registry lock, but the following write invalidated its
    # permission to read a draft. Reconnect under the restored grant before loading.
    resume_after_network_loss(editor, id, session, server_name, :renew)

    restored =
      wait_until(
        editor,
        fn state ->
          Conversations.focused_id(state) == id and
            PromptBuffer.input_text(state.workspace.agent_ui) == text
        end,
        message: "expected the saved peer's exact remote draft to return"
      )

    assert {:ok, %{session: ^session}} = Conversations.fetch(restored, id)
    assert :error = Conversations.fetch(restored, other)
    refute {:user, text} in Session.messages(session)
    refute {:user, text} in Session.messages(other_session)

    resume_after_network_loss(editor, id, session, server_name, :background)
    resume_after_network_loss(editor, id, session, server_name, :active)
    closed = send_keys_sync(editor, "q")
    source_buffer = closed.workspace.buffers.active
    assert Buffer.file_path(source_buffer) == source
    assert Buffer.cursor(source_buffer) == {1, 2}
  end

  @tag :tmp_dir
  test "inactive refresh preserves the saved applied cursor until the exact pane consumes replay",
       %{server: server, tmp_dir: dir} do
    assert {:ok, %{session_id: id, pid: session, token: token}} =
             SessionClient.start_session(server, provider: @stub)

    assert {:queued, _receipt} =
             :erpc.call(server, EventLog, :record, [id, :waiting_for_input, %{}])

    assert :ok = :erpc.call(server, EventLog, :await_idle, [])

    assert {:ok, driver, %{latest_event_id: baseline}} =
             SessionClient.attach_editor(self(), id, session, token, 0)

    Attachment.commit(driver)
    endpoint = driver.pid
    assert_receive {:remote_agent_authority_ready, ^endpoint, ^session}
    assert baseline > 0

    assert :ok = SessionClient.drive(driver, :detach)

    assert {:queued, _receipt} =
             :erpc.call(server, EventLog, :record, [id, :message_changed, %{}])

    assert :ok = :erpc.call(server, EventLog, :await_idle, [])

    server_name = "cursor-recovery-#{System.unique_integer([:positive])}"
    register_connected_peer(server_name, server)
    source = Path.join(dir, "source.txt")
    File.write!(source, "still in source\n")
    session_dir = Path.join(dir, "project-sessions")
    opts = [session_dir: session_dir, project_root: dir]

    remote_pane = %Pane{
      session_id: id,
      server_name: server_name,
      endpoint: Atom.to_string(server),
      last_seen_event_id: baseline
    }

    assert :ok =
             Minga.Session.save(
               %Snapshot{
                 version: 2,
                 project_root: dir,
                 buffers: [%BufferEntry{file: source}],
                 active_file: source,
                 active_pane: 0,
                 layout:
                   {:split, :vertical, {:pane, %Pane{file: source}}, {:pane, remote_pane}, 0}
               },
               opts
             )

    start = fn ->
      start_editor("",
        empty: true,
        project_root: dir,
        session_dir: session_dir,
        rendering: :disabled
      )
    end

    editor = start.()
    connect_saved(editor, id)

    inactive =
      wait_until(
        editor,
        fn state ->
          case Conversations.fetch(state, id) do
            {:ok, %{pending_catchup_events: events}} ->
              Enum.any?(events, &(&1.event_type == :message_changed))

            :error ->
              false
          end
        end,
        message: "expected the exact peer's pending replay"
      )

    assert Conversations.focused_id(inactive) == nil
    assert Buffer.file_path(inactive.workspace.buffers.active) == source

    assert {:ok,
            %{remote_session: %{last_seen_event_id: ^baseline}, pending_catchup_events: events}} =
             Conversations.fetch(inactive, id)

    assert [marker] = Enum.filter(events, &(&1.event_type == :message_changed))
    assert marker.id > baseline
    assert remote_pane in Minga.Session.Layout.panes(Capture.snapshot(inactive).layout)

    Call.replace_state(editor.editor, fn state ->
      state = %{state | remote: Remote.put_server_status(state.remote, server_name, :connected)}
      {:ok, entry} = Conversations.fetch(state, id)
      ConversationRestore.refresh(state, entry.remote_session)
    end)

    refreshed =
      wait_until(editor, &(&1.remote.pending_attachments == %{}),
        message: "expected the inactive refresh to settle"
      )

    assert {:ok,
            %{remote_session: %{last_seen_event_id: ^baseline}, pending_catchup_events: events}} =
             Conversations.fetch(refreshed, id)

    assert [^marker] = Enum.filter(events, &(&1.event_type == :message_changed))

    send_keys_sync(editor, " av")

    applied =
      wait_until(
        editor,
        fn state ->
          match?(
            {:ok, %{pending_catchup_events: [], remote_session: %{last_seen_event_id: n}}}
            when n >= marker.id,
            Conversations.fetch(state, id)
          )
        end,
        message: "expected the focused conversation to apply its replay"
      )

    assert Conversations.focused_id(applied) == id
    {:ok, %{remote_session: remote, remote_driver: driver}} = Conversations.fetch(applied, id)
    saved = Capture.snapshot(applied)
    assert :ok = Minga.Session.save(%{saved | active_pane: 0}, opts)
    assert {:ok, %{layout: saved_layout}} = Minga.Session.load(opts)

    assert %Pane{
             session_id: id,
             server_name: server_name,
             endpoint: Atom.to_string(server),
             last_seen_event_id: remote.last_seen_event_id
           } in Minga.Session.Layout.panes(saved_layout)

    assert :ok = SessionClient.drive(driver, :detach)

    restarted = start.()
    connect_saved(restarted, id)

    restored =
      wait_until(restarted, &match?({:ok, %{session: ^session}}, Conversations.fetch(&1, id)),
        message: "expected the same Session to restore from the applied cursor"
      )

    refute Conversations.focused_id(restored)

    assert {:ok,
            %{remote_session: %{last_seen_event_id: cursor}, pending_catchup_events: pending}} =
             Conversations.fetch(restored, id)

    assert cursor >= remote.last_seen_event_id
    refute Enum.any?(pending, &(&1.id == marker.id))
    assert SessionClient.driver(restored, session) != driver
  end

  test "recalls volatile queued prompts on a remote peer for both agent_dequeue and provider errors",
       %{server: server} do
    assert {:ok, %{session_id: id, pid: session}} =
             SessionClient.start_session(server,
               provider: Minga.Test.SessionSlowMockProvider,
               persist?: false
             )

    refute Session.persist?(session)
    register_connected_peer("fixture", server)
    editor = start_editor("ordinary source\nsecond line\n", rendering: :disabled)

    # Start tracing editor before attaching so we know when the remote question receipt is live.
    :erlang.trace(editor.editor, true, [:receive])

    {state, driver} =
      try do
        Call.replace_state(
          editor.editor,
          &ConversationRestore.schedule(&1, {id, "fixture"}, nil, nil)
        )

        state =
          wait_until(
            editor,
            fn editor_state ->
              Conversations.focused_id(editor_state) == id and
                match?(
                  %Attachment{session: ^session},
                  SessionClient.driver(editor_state, session)
                ) and
                match?(
                  %{target: %{session: ^session}},
                  editor_state.workspace.agent_ui.connection
                )
            end,
            message: "expected the remote volatile Session to attach"
          )

        driver = SessionClient.driver(state, session)
        endpoint = driver.pid

        assert_receive {:trace, _, :receive, {:remote_agent_authority_ready, ^endpoint, ^session}}
        {state, driver}
      after
        :erlang.trace(editor.editor, false, [:receive])
      end

    assert state.workspace.agent_ui.connection.persistent_drafts? == false

    assert :ok = SessionClient.drive(driver, {:prompt, "Hold the active turn"})

    assert {:queued, :follow_up} =
             SessionClient.drive(driver, {:volatile_follow_up, "remote queued step"})

    assert {[], ["remote queued step"]} = Session.get_queued_messages(session)

    Call.replace_state(editor.editor, &MingaEditor.Commands.Agent.dequeue_to_editor/1)

    dequeued =
      wait_until(
        editor,
        fn editor_state ->
          PromptBuffer.prompt_text(editor_state.workspace.agent_ui) == "remote queued step"
        end,
        message: "expected agent_dequeue to recall remote volatile queued input"
      )

    assert {[], []} = Session.get_queued_messages(session)

    assert dequeued.shell_runtime.state.notice.message ==
             "Restored 1 queued message to editor"

    assert {:queued, :follow_up} =
             SessionClient.drive(driver, {:volatile_follow_up, "queued before error"})

    assert {[], ["queued before error"]} = Session.get_queued_messages(session)

    send(editor.editor, {:remote_agent_event, driver.pid, session, {:error, "remote failure"}})

    errored =
      wait_until(
        editor,
        fn editor_state ->
          PromptBuffer.prompt_text(editor_state.workspace.agent_ui) ==
            "queued before error\n\nremote queued step"
        end,
        message: "expected provider error recall to prepend remote volatile queued input"
      )

    assert {[], []} = Session.get_queued_messages(session)

    assert AgentState.status(
             MingaEditor.Shell.Traditional.State.agent(errored.shell_runtime.state)
           ) == :error

    # When the remote driver is missing, neither path raises FunctionClauseError and the queue stays intact.
    assert {:queued, :follow_up} =
             SessionClient.drive(driver, {:volatile_follow_up, "keep when unavailable"})

    disconnected =
      Call.replace_state(editor.editor, fn editor_state ->
        editor_state
        |> Conversations.update(id, fn conv -> %{conv | remote_driver: nil} end)
        |> MingaEditor.Commands.Agent.dequeue_to_editor()
      end)

    assert disconnected.shell_runtime.state.notice.message ==
             "Queued input could not be recalled. The queue and current draft were kept."

    errored_without_driver =
      Call.replace_state(editor.editor, fn editor_state ->
        SessionEventWorkflow.error(editor_state, "remote failure without driver")
      end)

    assert MingaEditor.Shell.Traditional.State.agent(errored_without_driver.shell_runtime.state).error ==
             "remote failure without driver"

    assert {[], ["keep when unavailable"]} = Session.get_queued_messages(session)
  end

  test "recovers remote volatile queued prompts after timeout and after disconnect-reattach before ack",
       %{server: server} do
    assert {:ok, %{session_id: id, pid: session}} =
             SessionClient.start_session(server,
               provider: Minga.Test.SessionSlowMockProvider,
               persist?: false
             )

    register_connected_peer("fixture", server)
    editor = start_editor("ordinary source\nsecond line\n", rendering: :disabled)

    :erlang.trace(editor.editor, true, [:receive])

    driver =
      try do
        Call.replace_state(
          editor.editor,
          &ConversationRestore.schedule(&1, {id, "fixture"}, nil, nil)
        )

        state =
          wait_until(
            editor,
            fn editor_state ->
              Conversations.focused_id(editor_state) == id and
                match?(
                  %Attachment{session: ^session},
                  SessionClient.driver(editor_state, session)
                )
            end,
            message: "expected the remote volatile Session to attach"
          )

        driver = SessionClient.driver(state, session)
        endpoint = driver.pid
        assert_receive {:trace, _, :receive, {:remote_agent_authority_ready, ^endpoint, ^session}}
        driver
      after
        :erlang.trace(editor.editor, false, [:receive])
      end

    assert :ok = SessionClient.drive(driver, {:prompt, "Hold the active turn"})

    assert {:queued, :follow_up} =
             SessionClient.drive(driver, {:volatile_follow_up, "recover after timeout"})

    # This case needs the real RPC timeout: the editor must retain the request it issued while Session was suspended.
    :ok = :sys.suspend(session, Call.timeout())

    {conv, recall_ref} =
      try do
        dequeuing =
          Call.replace_state(editor.editor, &MingaEditor.Commands.Agent.dequeue_to_editor/1)

        assert {^session, conv, recall_ref} = dequeuing.workspace.agent_ui.pending_volatile_recall
        assert is_reference(recall_ref)

        notice =
          "Could not confirm queue recall. Retry dequeue to recover any pending queued input."

        timed_out =
          wait_until(
            editor,
            fn state -> match?(%{message: ^notice}, state.shell_runtime.state.notice) end,
            timeout: Call.timeout(),
            message: "expected remote dequeue timeout notice"
          )

        assert timed_out.workspace.agent_ui.pending_volatile_recall == {session, conv, recall_ref}
        assert PromptBuffer.prompt_text(timed_out.workspace.agent_ui) == ""
        {conv, recall_ref}
      after
        :ok = :sys.resume(session, Call.timeout())
      end

    wait_until(
      editor,
      fn _state ->
        Session.get_queued_messages(session) == {[], []} and
          Map.has_key?(Call.state(session).pending_volatile_recalls, recall_ref)
      end,
      observe: [session],
      message: "expected resumed Session to retain recoverable copy under recall_ref"
    )

    # Retrying dequeue reuses the same recall_ref, installs the prompt, and acks Session.
    Call.replace_state(editor.editor, &MingaEditor.Commands.Agent.dequeue_to_editor/1)

    recovered =
      wait_until(
        editor,
        fn editor_state ->
          PromptBuffer.prompt_text(editor_state.workspace.agent_ui) == "recover after timeout" and
            editor_state.workspace.agent_ui.pending_volatile_recall == nil
        end,
        message: "expected retry dequeue to recover timed-out volatile prompt"
      )

    assert recovered.shell_runtime.state.notice.message ==
             "Restored 1 queued message to editor"

    wait_until(
      editor,
      fn _editor_state -> Call.state(session).pending_volatile_recalls == %{} end,
      observe: [session],
      message: "expected ack to clear pending_volatile_recalls after installation"
    )

    # 2. Disconnect before the editor installs or acks the recall receipt, then reattach.
    assert {:queued, :follow_up} =
             SessionClient.drive(driver, {:volatile_follow_up, "recover after disconnect"})

    disconnect_ref = stage_volatile_recall(editor.editor, session, conv)

    # Reach Session with disconnect_ref without installing or acking on the editor.
    assert {:ok, ^disconnect_ref, ["recover after disconnect"]} =
             SessionClient.drive(driver, {:recall_volatile, conv, disconnect_ref})

    assert {[], []} = Session.get_queued_messages(session)
    assert Map.has_key?(Call.state(session).pending_volatile_recalls, disconnect_ref)

    # Detach the old driver before any ack, then reattach with a fresh driver.
    Call.replace_state(
      editor.editor,
      &MingaEditor.Commands.AgentSession.detach_current_remote_session/1
    )

    wait_until(
      editor,
      fn editor_state ->
        SessionClient.driver(editor_state, session) == nil and
          Session.subscriber_role(session, driver.pid) == nil
      end,
      observe: [session],
      message: "expected old driver retirement before reattach"
    )

    Call.replace_state(
      editor.editor,
      &ConversationRestore.schedule(&1, {id, "fixture"}, nil, nil)
    )

    reattached =
      wait_until(
        editor,
        fn editor_state ->
          PromptBuffer.prompt_text(editor_state.workspace.agent_ui) ==
            "recover after disconnect\n\nrecover after timeout" and
            editor_state.workspace.agent_ui.pending_volatile_recall == nil
        end,
        message: "expected reattached driver to recover unacked volatile recall"
      )

    fresh_driver = SessionClient.driver(reattached, session)
    assert %Attachment{session: ^session} = fresh_driver
    refute fresh_driver == driver

    wait_until(
      editor,
      fn _editor_state -> Call.state(session).pending_volatile_recalls == %{} end,
      observe: [session],
      message: "expected reattached editor to ack and clear pending_volatile_recalls"
    )
  end

  defp stage_volatile_recall(editor, session, conversation) do
    staged =
      Call.replace_state(editor, fn state ->
        {_ref, ui} =
          UIState.begin_volatile_recall(state.workspace.agent_ui, session, conversation)

        MingaEditor.Shell.Traditional.Workflow.install_agent_ui(state, ui)
      end)

    assert {^session, ^conversation, ref} = staged.workspace.agent_ui.pending_volatile_recall
    ref
  end

  test "duplicate recall_ref leaves newer queued prompts untouched across pending, empty, and acknowledged states",
       %{server: server} do
    assert {:ok, %{session_id: id, pid: session, token: token}} =
             SessionClient.start_session(server,
               provider: Minga.Test.SessionSlowMockProvider,
               persist?: false
             )

    driver = attach_editor(id, session, token)
    %{connection: %{conversation: conv}} = Session.editor_snapshot(session)
    assert :ok = SessionClient.drive(driver, {:prompt, "Hold the active turn"})

    # 1. Empty receipt: duplicate recall_ref must not steal a prompt queued afterward.
    empty_ref = make_ref()

    assert {:ok, ^empty_ref, []} =
             SessionClient.drive(driver, {:recall_volatile, conv, empty_ref})

    assert {:queued, :follow_up} =
             SessionClient.drive(driver, {:volatile_follow_up, "queued after empty"})

    assert {:ok, ^empty_ref, []} =
             SessionClient.drive(driver, {:recall_volatile, conv, empty_ref})

    assert {[], ["queued after empty"]} = Session.get_queued_messages(session)

    # 2. Pending receipt: duplicate recall_ref returns the exact initial receipt without draining newer prompts.
    pending_ref = make_ref()

    assert {:ok, ^pending_ref, ["queued after empty"]} =
             SessionClient.drive(driver, {:recall_volatile, conv, pending_ref})

    assert {:queued, :follow_up} =
             SessionClient.drive(driver, {:volatile_follow_up, "queued while pending"})

    assert {:ok, ^pending_ref, ["queued after empty"]} =
             SessionClient.drive(driver, {:recall_volatile, conv, pending_ref})

    assert {[], ["queued while pending"]} = Session.get_queued_messages(session)

    # 3. Acknowledged receipt: duplicate recall_ref returns [] and keeps newer prompts in TurnExecution.
    assert :ok = SessionClient.drive(driver, {:ack_volatile_recall, conv, pending_ref})

    assert {:ok, ^pending_ref, []} =
             SessionClient.drive(driver, {:recall_volatile, conv, pending_ref})

    assert {[], ["queued while pending"]} = Session.get_queued_messages(session)

    fresh_ref = make_ref()

    assert {:ok, ^fresh_ref, ["queued while pending"]} =
             SessionClient.drive(driver, {:recall_volatile, conv, fresh_ref})

    assert :ok = SessionClient.drive(driver, {:ack_volatile_recall, conv, fresh_ref})
    assert {[], []} = Session.get_queued_messages(session)
  end

  test "mixed-version v2 peer without recall RPCs keeps conversation live and SessionClient redacts exit secrets",
       %{server: server} do
    assert {:ok, %{session_id: id, pid: session, token: token}} =
             SessionClient.start_session(server,
               provider: Minga.Test.SessionSlowMockProvider,
               persist?: false
             )

    # Strip prepare_editor_attachment/3, recall_volatile/6, and ack_volatile_recall/6 from
    # RemoteAPI on the peer while keeping API v2.
    {MingaAgent.RemoteAPI, beam_binary, _beam_path} =
      :erpc.call(server, :code, :get_object_code, [MingaAgent.RemoteAPI])

    {:ok, {MingaAgent.RemoteAPI, [{:abstract_code, {:raw_abstract_v1, forms}}]}} =
      :beam_lib.chunks(beam_binary, [:abstract_code])

    legacy_forms =
      forms
      |> Enum.reject(fn
        {:function, _, :prepare_editor_attachment, 3, _} ->
          true

        {:attribute, _, :spec, {{:prepare_editor_attachment, 3}, _}} ->
          true

        {:function, _, name, 6, _} when name in [:recall_volatile, :ack_volatile_recall] ->
          true

        {:attribute, _, :spec, {{name, 6}, _}}
        when name in [:recall_volatile, :ack_volatile_recall] ->
          true

        _other ->
          false
      end)
      |> Enum.map(fn
        {:attribute, line, :export, exports} ->
          {:attribute, line, :export,
           Enum.reject(exports, fn
             {:prepare_editor_attachment, 3} -> true
             {name, 6} when name in [:recall_volatile, :ack_volatile_recall] -> true
             _other -> false
           end)}

        other ->
          other
      end)

    {:ok, MingaAgent.RemoteAPI, legacy_binary} =
      :compile.forms(legacy_forms, [:nowarn_unused_vars])

    assert {:module, MingaAgent.RemoteAPI} =
             :erpc.call(server, :code, :load_binary, [
               MingaAgent.RemoteAPI,
               ~c"legacy_remote_api.ex",
               legacy_binary
             ])

    assert :ok = ConnectionManager.check_remote_api_version(server)

    assert false ==
             :erpc.call(server, Kernel, :function_exported?, [
               MingaAgent.RemoteAPI,
               :prepare_editor_attachment,
               3
             ])

    assert false ==
             :erpc.call(server, Kernel, :function_exported?, [
               MingaAgent.RemoteAPI,
               :recall_volatile,
               6
             ])

    register_connected_peer("fixture", server)
    editor = start_editor("ordinary source\nsecond line\n", rendering: :disabled)

    :erlang.trace(editor.editor, true, [:receive])

    driver =
      try do
        Call.replace_state(
          editor.editor,
          &ConversationRestore.schedule(&1, {id, "fixture"}, nil, nil)
        )

        state =
          wait_until(
            editor,
            fn editor_state ->
              Conversations.focused_id(editor_state) == id and
                match?(
                  %Attachment{session: ^session},
                  SessionClient.driver(editor_state, session)
                )
            end,
            message: "expected mixed-version v2 peer to attach"
          )

        driver = SessionClient.driver(state, session)
        endpoint = driver.pid
        assert_receive {:trace, _, :receive, {:remote_agent_authority_ready, ^endpoint, ^session}}
        driver
      after
        :erlang.trace(editor.editor, false, [:receive])
      end

    assert :ok = SessionClient.drive(driver, {:prompt, "Hold the active turn"})

    assert {:queued, :follow_up} =
             SessionClient.drive(driver, {:volatile_follow_up, "keep on v2 peer"})

    Call.replace_state(editor.editor, &MingaEditor.Commands.Agent.dequeue_to_editor/1)

    after_dequeue =
      wait_until(
        editor,
        fn editor_state ->
          editor_state.shell_runtime.state.notice != nil and
            editor_state.shell_runtime.state.notice.message ==
              "Remote peer does not support queue recall."
        end,
        message: "expected unsupported recall notice on older v2 peer"
      )

    # Conversation remains live and attached, and the queue stays intact.
    assert SessionClient.driver(after_dequeue, session) == driver
    assert after_dequeue.workspace.agent_ui.pending_volatile_recall == nil
    assert {[], ["keep on v2 peer"]} = Session.get_queued_messages(session)

    assert {:error, :unsupported} =
             SessionClient.drive(driver, {:ack_volatile_recall, make_ref(), make_ref()})

    assert :driver = :erpc.call(server, Session, :subscriber_role, [session, driver.pid])

    # Restore full RemoteAPI on peer and verify SessionClient strips receipts/tokens on exit errors.
    assert {:module, MingaAgent.RemoteAPI} =
             :erpc.call(server, :code, :load_binary, [
               MingaAgent.RemoteAPI,
               ~c"restored_remote_api.ex",
               beam_binary
             ])

    secret_receipt = "secret-receipt-sentinel-8811"
    %{connection: %{conversation: conv}} = Session.editor_snapshot(session)
    monitor = Process.monitor(session)
    assert :ok = :erpc.call(server, MingaAgent.SessionManager, :stop_session, [id])
    assert_receive {:DOWN, ^monitor, :process, ^session, _}

    # Calling recall_volatile/ack_volatile_recall against a stopped session must redact receipt and token.
    result_without_session =
      SessionClient.recall_volatile({session, id}, {self(), secret_receipt}, conv, make_ref())

    assert {:error, _reason} = result_without_session
    refute inspect(result_without_session) =~ secret_receipt
    refute inspect(result_without_session) =~ token

    # Even if a session exits mid-call with a driver receipt in GenServer.call args, erpc strips it.
    {:ok, %{session_id: id2, pid: session2, token: token2}} =
      SessionClient.start_session(server, provider: @stub, persist?: false)

    :ok = :sys.suspend(session2)
    trace = ReceiveTrace.start(session2)

    task =
      Task.async(fn ->
        SessionClient.recall_volatile(
          {session2, id2},
          {self(), secret_receipt},
          make_ref(),
          make_ref()
        )
      end)

    # Wait until GenServer.call enters session2's mailbox, then kill session2.
    {:messages, initial_msgs} = :erpc.call(server, Process, :info, [session2, :messages])

    unless Enum.any?(initial_msgs, &match?({:"$gen_call", _, {:recall_volatile_as, _, _, _}}, &1)) do
      ReceiveTrace.await(trace, &match?({:"$gen_call", _, {:recall_volatile_as, _, _, _}}, &1))
    end

    ReceiveTrace.stop(trace)

    :erpc.call(server, Process, :exit, [session2, :kill])
    killed_result = Task.await(task, 5_000)

    assert {:error, {:remote_unavailable, reason}} = killed_result
    assert is_atom(reason)
    refute inspect(killed_result) =~ secret_receipt
    refute inspect(killed_result) =~ token2
  end

  test "a brand-new editor recovers unacked volatile recalls from an earlier retired driver", %{
    server: server
  } do
    assert {:ok, %{session_id: id, pid: session, token: token}} =
             SessionClient.start_session(server,
               provider: Minga.Test.SessionSlowMockProvider,
               persist?: false
             )

    old_driver = attach_editor(id, session, token)
    %{connection: %{conversation: conv}} = Session.editor_snapshot(session)
    assert :ok = SessionClient.drive(old_driver, {:prompt, "Hold the active turn"})

    assert {:queued, :follow_up} =
             SessionClient.drive(old_driver, {:volatile_follow_up, "stranded prompt"})

    old_ref = make_ref()

    assert {:ok, ^old_ref, ["stranded prompt"]} =
             SessionClient.drive(old_driver, {:recall_volatile, conv, old_ref})

    # Retire the old driver without sending ack_volatile_recall.
    assert :ok = SessionClient.drive(old_driver, :detach)
    assert nil == Session.subscriber_role(session, old_driver.pid)
    assert Map.has_key?(Call.state(session).pending_volatile_recalls, old_ref)

    # Queue an extra prompt before a brand-new editor attaches with zero old UIState.
    assert {:queued, :follow_up} = Session.queue_follow_up(session, "newer queued prompt")

    register_connected_peer("fixture", server)
    fresh_editor = start_editor("ordinary source\nsecond line\n", rendering: :disabled)

    :erlang.trace(fresh_editor.editor, true, [:receive])

    fresh_driver =
      try do
        Call.replace_state(
          fresh_editor.editor,
          &ConversationRestore.schedule(&1, {id, "fixture"}, nil, nil)
        )

        state =
          wait_until(
            fresh_editor,
            fn editor_state ->
              Conversations.focused_id(editor_state) == id and
                match?(
                  %Attachment{session: ^session},
                  SessionClient.driver(editor_state, session)
                )
            end,
            message: "expected fresh editor to attach to existing volatile session"
          )

        fresh_driver = SessionClient.driver(state, session)
        endpoint = fresh_driver.pid
        assert_receive {:trace, _, :receive, {:remote_agent_authority_ready, ^endpoint, ^session}}
        fresh_driver
      after
        :erlang.trace(fresh_editor.editor, false, [:receive])
      end

    assert fresh_driver.pid != old_driver.pid
    assert Call.state(fresh_editor.editor).workspace.agent_ui.pending_volatile_recall == nil

    # Fresh editor issues dequeue with a brand-new recall_ref and recovers both prompts.
    Call.replace_state(fresh_editor.editor, &MingaEditor.Commands.Agent.dequeue_to_editor/1)

    recovered =
      wait_until(
        fresh_editor,
        fn editor_state ->
          PromptBuffer.prompt_text(editor_state.workspace.agent_ui) ==
            "stranded prompt\n\nnewer queued prompt" and
            editor_state.workspace.agent_ui.pending_volatile_recall == nil
        end,
        message: "expected fresh editor dequeue to recover unacked and newly queued prompts"
      )

    assert recovered.shell_runtime.state.notice.message == "Restored 2 queued messages to editor"

    wait_until(
      fresh_editor,
      fn _editor_state -> Call.state(session).pending_volatile_recalls == %{} end,
      observe: [session],
      message: "expected fresh editor ack to clear all pending_volatile_recalls"
    )

    # An old stray retry using old_ref now returns [] cleanly.
    assert {:ok, ^old_ref, []} =
             SessionClient.drive(fresh_driver, {:recall_volatile, conv, old_ref})
  end

  test "second recall on the same live driver before first ack does not duplicate prompts", %{
    server: server
  } do
    assert {:ok, %{session_id: id, pid: session, token: token}} =
             SessionClient.start_session(server,
               provider: Minga.Test.SessionSlowMockProvider,
               persist?: false
             )

    driver = attach_editor(id, session, token)
    %{connection: %{conversation: conv}} = Session.editor_snapshot(session)
    assert :ok = SessionClient.drive(driver, {:prompt, "Hold the active turn"})

    assert {:queued, :follow_up} = SessionClient.drive(driver, {:volatile_follow_up, "prompt A"})

    first_ref = make_ref()

    assert {:ok, ^first_ref, ["prompt A"]} =
             SessionClient.drive(driver, {:recall_volatile, conv, first_ref})

    # Hold back ack for first_ref, queue prompt B, and issue a second recall with a fresh ref on the same driver.
    assert {:queued, :follow_up} = SessionClient.drive(driver, {:volatile_follow_up, "prompt B"})

    second_ref = make_ref()

    assert {:ok, ^second_ref, ["prompt B"]} =
             SessionClient.drive(driver, {:recall_volatile, conv, second_ref})

    # Acking first_ref clears only first_ref and leaves second_ref recoverable until acked.
    assert :ok = SessionClient.drive(driver, {:ack_volatile_recall, conv, first_ref})

    assert {:ok, ^first_ref, []} =
             SessionClient.drive(driver, {:recall_volatile, conv, first_ref})

    assert {:ok, ^second_ref, ["prompt B"]} =
             SessionClient.drive(driver, {:recall_volatile, conv, second_ref})

    assert :ok = SessionClient.drive(driver, {:ack_volatile_recall, conv, second_ref})
    assert Call.state(session).pending_volatile_recalls == %{}
  end

  test "same editor retains installed unacked recall across detach-reattach and settles it before fresh dequeue",
       %{server: server} do
    assert {:ok, %{session_id: id, pid: session}} =
             SessionClient.start_session(server,
               provider: Minga.Test.SessionSlowMockProvider,
               persist?: false
             )

    register_connected_peer("fixture", server)
    editor = start_editor("ordinary source\nsecond line\n", rendering: :disabled)

    :erlang.trace(editor.editor, true, [:receive])

    first_driver =
      try do
        Call.replace_state(
          editor.editor,
          &ConversationRestore.schedule(&1, {id, "fixture"}, nil, nil)
        )

        state =
          wait_until(
            editor,
            fn editor_state ->
              Conversations.focused_id(editor_state) == id and
                match?(
                  %Attachment{session: ^session},
                  SessionClient.driver(editor_state, session)
                )
            end,
            message: "expected editor to attach to volatile session"
          )

        driver = SessionClient.driver(state, session)
        endpoint = driver.pid
        assert_receive {:trace, _, :receive, {:remote_agent_authority_ready, ^endpoint, ^session}}
        driver
      after
        :erlang.trace(editor.editor, false, [:receive])
      end

    %{connection: %{conversation: conv}} = Session.editor_snapshot(session)
    assert :ok = SessionClient.drive(first_driver, {:prompt, "Hold the active turn"})

    assert {:queued, :follow_up} =
             SessionClient.drive(first_driver, {:volatile_follow_up, "prompt A"})

    # Recall prompt A at the Session, then detach before installing so the ack is withheld.
    ref_1 = make_ref()

    assert {:ok, ^ref_1, ["prompt A"]} =
             SessionClient.drive(first_driver, {:recall_volatile, conv, ref_1})

    Call.replace_state(
      editor.editor,
      &MingaEditor.Commands.AgentSession.detach_current_remote_session/1
    )

    wait_until(
      editor,
      fn editor_state ->
        SessionClient.driver(editor_state, session) == nil and
          Session.subscriber_role(session, first_driver.pid) == nil
      end,
      observe: [session],
      message: "expected first driver to detach before install"
    )

    installed_without_ack =
      Call.replace_state(editor.editor, fn editor_state ->
        ui = %{editor_state.workspace.agent_ui | pending_volatile_recall: {session, conv, ref_1}}

        editor_state
        |> MingaEditor.Shell.Traditional.Workflow.install_agent_ui(ui)
        |> DraftWorkflow.apply_volatile_recall(session, conv, id, ["prompt A"],
          announce?: true,
          recall_ref: ref_1
        )
      end)

    assert PromptBuffer.prompt_text(installed_without_ack.workspace.agent_ui) == "prompt A"
    assert installed_without_ack.workspace.agent_ui.pending_volatile_recall == nil

    assert installed_without_ack.workspace.agent_ui.unacked_volatile_recalls ==
             {session, conv, [ref_1]}

    assert Map.has_key?(Call.state(session).pending_volatile_recalls, ref_1)

    # Queue prompt B, attach a fresh driver to the same editor without firing driver_reattached first,
    # and verify dequeue settles ref_1 before issuing ref_2 so prompt A is never duplicated.
    assert {:queued, :follow_up} = Session.queue_follow_up(session, "prompt B")
    assert {:ok, token} = SessionClient.session_token(server, id)

    :erlang.trace(editor.editor, true, [:receive])

    second_driver =
      try do
        assert {:ok, second_driver, _result} =
                 SessionClient.attach_editor(editor.editor, id, session, token, 0)

        Attachment.commit(second_driver)
        second_endpoint = second_driver.pid

        assert_receive {:trace, _, :receive,
                        {:remote_agent_authority_ready, ^second_endpoint, ^session}}

        second_driver
      after
        :erlang.trace(editor.editor, false, [:receive])
      end

    Call.replace_state(editor.editor, fn editor_state ->
      editor_state
      |> Conversations.update(id, fn conv_entry ->
        conv_entry
        |> Conversation.attach(session)
        |> Conversation.set_remote_driver(second_driver)
        |> Conversation.set_remote_session(
          RemoteSession.set_connection_status(conv_entry.remote_session, :connected)
        )
      end)
      |> MingaEditor.Commands.Agent.dequeue_to_editor()
    end)

    recovered =
      wait_until(
        editor,
        fn editor_state ->
          PromptBuffer.prompt_text(editor_state.workspace.agent_ui) == "prompt B\n\nprompt A" and
            editor_state.workspace.agent_ui.pending_volatile_recall == nil and
            editor_state.workspace.agent_ui.unacked_volatile_recalls == nil
        end,
        message: "expected dequeue after reattach to settle ref_1 and restore only prompt B"
      )

    assert recovered.shell_runtime.state.notice.message == "Restored 1 queued message to editor"

    wait_until(
      editor,
      fn _editor_state -> Call.state(session).pending_volatile_recalls == %{} end,
      observe: [session],
      message: "expected both ref_1 and ref_2 to settle in Session"
    )

    # Also verify driver_reattached settles an installed unacked recall automatically on reconnect.
    assert {:queued, :follow_up} = Session.queue_follow_up(session, "prompt C")
    ref_3 = make_ref()

    assert {:ok, ^ref_3, ["prompt C"]} =
             SessionClient.drive(second_driver, {:recall_volatile, conv, ref_3})

    Call.replace_state(
      editor.editor,
      &MingaEditor.Commands.AgentSession.detach_current_remote_session/1
    )

    wait_until(
      editor,
      fn editor_state ->
        SessionClient.driver(editor_state, session) == nil and
          Session.subscriber_role(session, second_driver.pid) == nil
      end,
      observe: [session],
      message: "expected second driver to detach"
    )

    Call.replace_state(editor.editor, fn editor_state ->
      ui = %{editor_state.workspace.agent_ui | pending_volatile_recall: {session, conv, ref_3}}

      editor_state
      |> MingaEditor.Shell.Traditional.Workflow.install_agent_ui(ui)
      |> DraftWorkflow.apply_volatile_recall(session, conv, id, ["prompt C"],
        announce?: true,
        recall_ref: ref_3
      )
    end)

    assert Map.has_key?(Call.state(session).pending_volatile_recalls, ref_3)

    Call.replace_state(
      editor.editor,
      &ConversationRestore.schedule(&1, {id, "fixture"}, nil, nil)
    )

    wait_until(
      editor,
      fn editor_state ->
        editor_state.workspace.agent_ui.unacked_volatile_recalls == nil and
          Call.state(session).pending_volatile_recalls == %{} and
          PromptBuffer.prompt_text(editor_state.workspace.agent_ui) ==
            "prompt C\n\nprompt B\n\nprompt A"
      end,
      observe: [session],
      message: "expected driver_reattached to settle installed ref_3 automatically"
    )
  end

  defp connect_saved(editor, id) do
    state =
      wait_until(editor, &Map.has_key?(&1.conversations, id),
        message: "expected saved remote reference"
      )

    assert {:ok, %{session: nil, remote_session: %{connection_status: :disconnected} = remote}} =
             Conversations.fetch(state, id)

    Call.replace_state(editor.editor, &MingaEditor.Commands.RemoteHosts.activate(&1, remote))
  end

  defp resume_after_network_loss(editor, id, session, name, tab) do
    {:ok, [entry]} = Call.state(ConnectionManager).ops.load.()
    assert {:ok, row} = ConnectionManager.grant(entry)
    state = Call.state(editor.editor)
    {:ok, %{remote_session: remote, remote_driver: old}} = Conversations.fetch(state, id)
    cursor = remote.last_seen_event_id
    original = MingaEditor.Shell.Runtime.traditional_tab_bar(state.shell_runtime).active_id
    if tab == :background, do: switch_to_source_tab(editor, id)

    loss = %NodeDisconnectedEvent{
      server_name: name,
      node: node(session),
      reason: :nodedown,
      disconnected_at: DateTime.utc_now(),
      retry_revision: row.revision
    }

    resume = %NodeConnectedEvent{
      server_name: name,
      node: node(session),
      connected_at: DateTime.utc_now(),
      resumed: row
    }

    send(editor.editor, {:minga_event, :node_disconnected, loss})

    wait_until(
      editor,
      fn state ->
        is_nil(SessionClient.driver(state, session)) and
          is_nil(Session.subscriber_role(session, old.pid))
      end,
      observe: [session],
      message: "expected the lost driver's retirement"
    )

    assert {:queued, _} =
             :erpc.call(node(session), EventLog, :record, [id, :message_changed, %{}])

    assert :ok = :erpc.call(node(session), EventLog, :await_idle, [])

    # A different lease for the same host does not inherit a retry.
    wrong = %{resume | resumed: %{row | revision: make_ref()}}
    send(editor.editor, {:minga_event, :node_connected, wrong})

    assert {:ok,
            %{
              remote_driver: nil,
              remote_session: %{last_seen_event_id: ^cursor, activation: :idle}
            }} =
             Conversations.fetch(Call.state(editor.editor), id)

    send(editor.editor, {:minga_event, :node_connected, resume})

    if tab == :background do
      hidden =
        wait_until(editor, &match?(%Attachment{}, SessionClient.driver(&1, session)),
          message: "a mounted background pane should reacquire its exact driver"
        )

      assert Conversations.focused_id(hidden) == nil

      assert {:ok,
              %{remote_session: %{last_seen_event_id: ^cursor}, pending_catchup_events: [_ | _]}} =
               Conversations.fetch(hidden, id)

      Call.replace_state(editor.editor, &MingaEditor.TabWorkflow.switch(&1, original))
    end

    resumed =
      wait_until(
        editor,
        fn state ->
          match?(
            {:ok,
             %{
               session: ^session,
               remote_driver: %Attachment{},
               remote_session: %{last_seen_event_id: next}
             }}
            when next > cursor,
            Conversations.fetch(state, id)
          )
        end,
        message: "the authorized session should replay the missed event without a new Connect"
      )

    assert %Attachment{pid: fresh} = SessionClient.driver(resumed, session)
    refute fresh == old.pid

    if tab == :active do
      send(
        editor.editor,
        {:minga_event, :node_disconnected, %{loss | reason: :disconnected, retry_revision: nil}}
      )

      send(editor.editor, {:minga_event, :node_connected, resume})

      assert {:ok,
              %{remote_driver: nil, remote_session: %{activation: :idle, retry_revision: nil}}} =
               Conversations.fetch(Call.state(editor.editor), id)
    end
  end

  defp switch_to_source_tab(editor, id) do
    alias MingaEditor.Shell.Runtime
    alias MingaEditor.Shell.Traditional
    alias MingaEditor.State.TabBar

    switched =
      Call.replace_state(editor.editor, fn state ->
        runtime = state.shell_runtime
        {bar, tab} = TabBar.insert(Runtime.traditional_tab_bar(runtime), :file, "Source")
        shell = Traditional.State.install_tab_bar(Runtime.state(runtime), bar)
        state = %{state | shell_runtime: Runtime.install_traditional_state(runtime, shell)}
        MingaEditor.TabWorkflow.switch(state, tab.id)
      end)

    assert Windows.find_conversation(switched.workspace.windows, id) == nil
    assert Conversations.mounted?(switched, id)
  end

  defp hold_queued_result(editor, server, id, session) do
    state =
      Call.replace_state(editor.editor, fn state ->
        pause_at_stage(
          state,
          fn state ->
            :ok = :sys.resume({SessionManager, server}, Call.timeout())
            state
          end,
          session
        )
      end)

    assert {:ok, %{remote_session: %{server_name: name}}} = Conversations.fetch(state, id)
    key = {id, name}
    request = Remote.pending_request(state.remote, {:refresh_conversation, key})
    assert %Attachment{pid: endpoint} = Remote.staged_driver(state.remote, request, key)
    await_broker_request(editor, session, endpoint)
    :ok = :sys.suspend(editor.editor, Call.timeout())
    :ok = :sys.resume(session, Call.timeout())

    ReceiveTrace.await_queued(editor.editor, fn
      {:effect_result, _, %Outcome{value: {:completed, {%Conversation{id: ^id}, _}}}} -> true
      _ -> false
    end)

    endpoint
  end

  defp hold_confirmation(editor, path) do
    caller = self()

    hold = fn ->
      send(caller, {:verifying, self()})

      receive do
        :verify -> Config.load(path)
      end
    end

    Call.replace_state(ConnectionManager, &put_in(&1.ops.load, hold))
    :ok = :sys.resume(editor.editor, Call.timeout())
    assert_receive {:verifying, worker}
    :ok = :sys.suspend(editor.editor, Call.timeout())
    send(worker, :verify)

    ReceiveTrace.await_queued(editor.editor, fn
      {:effect_result, _,
       %Outcome{
         request: %{handler: MingaEditor.Effects.RemoteAttachmentCheck},
         value: {:completed, {holder, _}}
       }} ->
        send(caller, {:holder, holder})
        true

      _ ->
        false
    end)

    Call.replace_state(ConnectionManager, &put_in(&1.ops.load, fn -> Config.load(path) end))
    {:ok, db} = Sqlite3.open(path <> ".lock")

    try do
      :ok = Sqlite3.set_busy_timeout(db, 0)
      assert {:error, "database is locked"} = Sqlite3.execute(db, "BEGIN EXCLUSIVE")
    after
      Sqlite3.close(db)
    end

    assert_receive {:holder, holder}
    holder
  end

  defp lose_staged_driver(editor, server, id, session, dir, phase) do
    path = Path.join(dir, "servers.exs")
    %{source: source, ops: %{load: load}} = Call.state(ConnectionManager)
    {:ok, [entry]} = load.()
    assert :ok = Config.upsert(path, entry)

    Call.replace_state(ConnectionManager, fn state ->
      put_in(%{state | source: path}.ops.load, fn -> Config.load(path) end)
    end)

    :ok = :sys.suspend({SessionManager, server}, Call.timeout())

    try do
      send_keys_sync(editor, "c")

      wait_until(
        editor,
        &match?(
          {:ok, %{remote_session: %{activation: {:attaching, _}}}},
          Conversations.fetch(&1, id)
        ),
        message: "expected an outstanding attachment"
      )

      endpoint = hold_queued_result(editor, server, id, session)
      holder = hold_confirmation(editor, path)
      interrupt_handoff(editor, session, id, holder, endpoint, phase)
      assert {:ok, _} = ConnectionManager.grant(entry)
    after
      :ok = :sys.resume(editor.editor, Call.timeout())
      :ok = :sys.resume(session, Call.timeout())
      :ok = :sys.resume({SessionManager, server}, Call.timeout())

      Call.replace_state(ConnectionManager, fn state ->
        put_in(%{state | source: source}.ops.load, load)
      end)
    end
  end

  defp interrupt_handoff(editor, session, id, holder, endpoint, :before_acceptance) do
    # Hold DOWN at the grant holder. A consumed grant must check the exact
    # endpoint itself even while the healthy host can serve another session.
    true = :erlang.suspend_process(holder)

    try do
      ref = Process.monitor(endpoint)
      Process.exit(endpoint, :kill)
      assert_receive {:DOWN, ^ref, :process, ^endpoint, :killed}
      :ok = :sys.resume(editor.editor, Call.timeout())
      assert_handoff_rejected(editor, id, session, endpoint)
    after
      :erlang.resume_process(holder)
    end
  end

  defp interrupt_handoff(editor, session, id, _holder, endpoint, :before_commit) do
    true = :erlang.suspend_process(endpoint)
    :ok = :sys.resume(editor.editor, Call.timeout())

    wait_until(editor, &match?(%Attachment{pid: ^endpoint}, SessionClient.driver(&1, session)),
      message: "the pending endpoint should be installed before it handles commit"
    )

    Process.exit(endpoint, :kill)

    wait_until(
      editor,
      fn state ->
        match?(
          {:ok, %{remote_driver: nil, remote_session: %{connection_status: :disconnected}}},
          Conversations.fetch(state, id)
        ) and
          is_nil(Session.subscriber_role(session, endpoint))
      end,
      observe: [session],
      message: "death between acceptance and commit must retire the exact driver"
    )
  end

  defp replace_during_pane_handoff(editor, server, id, session, dir, phase) do
    path = Path.join(dir, "servers.exs")
    %{source: source, ops: %{load: load}} = Call.state(ConnectionManager)
    {:ok, [entry]} = load.()
    assert :ok = Config.upsert(path, entry)

    Call.replace_state(
      ConnectionManager,
      fn state -> put_in(%{state | source: path}.ops.load, fn -> Config.load(path) end) end
    )

    :ok = :sys.suspend({SessionManager, server}, Call.timeout())

    try do
      send_keys_sync(editor, "c")

      wait_until(
        editor,
        &match?(
          {:ok, %{remote_session: %{activation: {:attaching, _}}}},
          Conversations.fetch(&1, id)
        ),
        message: "expected an outstanding broker lookup"
      )

      endpoint = if phase != :broker_wait, do: hold_queued_result(editor, server, id, session)
      if phase in [:queued_confirmation, :accept_first], do: hold_confirmation(editor, path)

      replacement =
        if phase == :broker_wait,
          do: %{entry | node: :"replacement@127.0.0.1"},
          else: %{entry | cookie: :zyxwvutsrqponmlkjihgfedcba654321}

      # A separate VM uses the CLI's production upsert, without a Hosts refresh.
      write = :erpc.send_request(server, Config, :upsert, [path, replacement])

      if phase == :accept_first do
        :ok = :sys.resume(editor.editor, Call.timeout())
        assert :ok = :erpc.receive_response(write, Call.timeout())

        accepted =
          wait_until(
            editor,
            &match?(%Attachment{pid: ^endpoint}, SessionClient.driver(&1, session)),
            message: "acceptance under the lock must precede the writer"
          )

        assert {:error, :not_driver} =
                 SessionClient.drive(SessionClient.driver(accepted, session), {:composer, :read})
      else
        assert :ok = :erpc.receive_response(write, Call.timeout())
        assert {:error, :not_authorized} = ConnectionManager.grant(entry)
        target = if phase == :broker_wait, do: {SessionManager, server}, else: editor.editor
        :ok = :sys.resume(target, Call.timeout())
        assert_handoff_rejected(editor, id, session, endpoint)
      end
    after
      :ok = :sys.resume(editor.editor, Call.timeout())
      :ok = :sys.resume(session, Call.timeout())
      :ok = :sys.resume({SessionManager, server}, Call.timeout())

      Call.replace_state(ConnectionManager, fn state ->
        put_in(%{state | source: source}.ops.load, load)
      end)
    end
  end

  defp assert_handoff_rejected(editor, id, session, endpoint) do
    failed =
      wait_until(
        editor,
        &match?(
          {:ok, %{remote_session: %{activation: {:failed, _}}}},
          Conversations.fetch(&1, id)
        ),
        message: "a replaced endpoint must not acquire the saved pane without refreshing Hosts"
      )

    assert {:ok,
            %{
              remote_driver: nil,
              session: nil,
              remote_session: %{connection_status: :disconnected}
            }} =
             Conversations.fetch(failed, id)

    assert SessionClient.driver(failed, session) == nil

    if endpoint do
      wait_until(editor, fn _ -> is_nil(Session.subscriber_role(session, endpoint)) end,
        observe: [session],
        message: "a queued broker result with stale credentials must release the driver"
      )
    end
  end

  defp cancel_during_pane_handoff(editor, server, id) do
    # Hold the registry and the real remote broker on either side of the
    # handshake. The visible Cancel can arrive from the first pending frame.
    caller = self()
    load = Call.state(ConnectionManager).ops.load

    hold = fn ->
      send(caller, {:lookup, self()})

      receive do
        :resume -> load.()
      end
    end

    Call.replace_state(ConnectionManager, &put_in(&1.ops.load, hold))
    :ok = :sys.suspend({SessionManager, server}, Call.timeout())

    try do
      checking = send_keys_sync(editor, "c")
      assert_receive {:lookup, worker}

      assert {:ok, %{remote_session: %{activation: :checking, offer: cancel}}} =
               Conversations.fetch(checking, id)

      Call.replace_state(ConnectionManager, &put_in(&1.ops.load, load))
      send(worker, :resume)

      wait_until(
        editor,
        &match?(
          {:ok, %{remote_session: %{activation: {:attaching, _}}}},
          Conversations.fetch(&1, id)
        ),
        message: "expected the exact saved session to be attaching"
      )

      action = {:surface_action, 196, cancel, "activate_remote", 0}
      canceled = Minga.Test.EditorCase.send_gui_action_sync(editor, action)

      assert {:ok, %{remote_session: %{activation: :idle, offer: after_cancel}}} =
               Conversations.fetch(canceled, id)

      assert after_cancel != cancel
      stale = Minga.Test.EditorCase.send_gui_action_sync(editor, action)

      assert {:ok, %{remote_session: %{activation: :idle, offer: ^after_cancel}}} =
               Conversations.fetch(stale, id)
    after
      Call.replace_state(ConnectionManager, &put_in(&1.ops.load, load))
      :ok = :sys.resume({SessionManager, server}, Call.timeout())
    end
  end

  @tag :branch_pane
  test "a delayed remote switch offers a summary only in the pane that requested it", %{
    server: server
  } do
    register_connected_peer("fixture", server)
    row = ConnectionManager.connected("fixture")

    {:ok, %{pid: session, session_id: id, token: token}} =
      SessionClient.start_session(server, provider: @stub)

    {:ok, driver, _} = SessionClient.attach_editor(self(), id, session, token, 0, nil, nil, row)
    :ok = Attachment.commit(driver)
    assert_receive {:remote_agent_authority_ready, _, ^session}
    branch_turn(driver, "first")
    branch_turn(driver, "second")
    first = Enum.find_index(Session.messages(session), &match?({:user, "first"}, &1))
    assert {:ok, _} = Session.branch_at(session, first)
    branch_turn(driver, "another way")
    assert {:ok, leaving} = Session.branch_leaving(session, {:branch, 1})
    assert leaving > 0

    state =
      id
      |> state_with_remote(session, UIState.new(), driver)
      |> Conversations.remember(id)
      |> Conversations.open_in_split(id)

    assert Conversations.focused_id(state) == id

    for focus <- [:source, :quit, :original] do
      trace = ReceiveTrace.start(session)
      :ok = :sys.suspend(session, Call.timeout())

      {current, ref} =
        try do
          {:ok, pending} = SlashCommand.execute(state, "/switch 1")
          [ref] = Map.keys(pending.remote.requests)

          ReceiveTrace.await(
            trace,
            &match?({:"$gen_call", _, {:branch_leaving, {:branch, 1}}}, &1)
          )

          current =
            case focus do
              :source ->
                MingaEditor.Agent.ConversationWorkflow.focus_source(pending)

              :quit ->
                %{
                  pending
                  | session:
                      MingaEditor.State.Session.request_quit(
                        pending.session,
                        MingaEditor.State.QuitPrompt.saving(:editor, make_ref())
                      )
                }

              :original ->
                pending
            end

          assert Conversations.session(current) == session
          {current, ref}
        after
          :ok = :sys.resume(session, Call.timeout())
          ReceiveTrace.stop(trace)
        end

      assert_receive {:remote_result, ^ref, :editor, result}
      resolved = MingaEditor.Remote.Operation.complete(current, ref, result)

      if focus == :original do
        assert {:picker, %{picker_ui: %{source: MingaEditor.UI.Picker.BranchSummarySource}}} =
                 resolved.shell_runtime.state.modal
      else
        assert resolved.shell_runtime.state.modal == :none
        assert resolved.workspace.windows.active == current.workspace.windows.active
        assert resolved.session.pending_quit == current.session.pending_quit
        if focus == :source, do: refute(Conversations.focused_id(resolved))
      end
    end
  end

  defp branch_turn(driver, prompt) do
    assert :ok = SessionClient.drive(driver, {:prompt, prompt})
    session = driver.session
    request = Call.state(session).continuation.active_request
    :ok = Minga.Test.SessionCase.send_provider_event(session, %MingaAgent.Event.AgentStart{})

    outcome =
      MingaAgent.Session.Outcome.new(
        request,
        List.insert_at(request.messages, -1, ReqLLM.Context.assistant("done"))
      )

    :ok =
      Minga.Test.SessionCase.send_provider_event(session, %MingaAgent.Event.AgentEnd{
        outcome: outcome
      })

    assert Session.status(session) == :idle
  end

  for {command, target} <- [
        {"/branch 3 the parser work", {:turn, 3}},
        {"/switch 2 the parser work", {:branch, 2}}
      ] do
    @tag :tmp_dir
    test "#{command} cannot dispatch a branch mutation after a delayed lookup loses its endpoint",
         %{
           server: server,
           tmp_dir: root
         } do
      {row, path, replacement} = registry_endpoint(server, root)

      {:ok, %{pid: session, session_id: id, token: token}} =
        SessionClient.start_session(server, provider: @stub)

      {:ok, driver, _} = SessionClient.attach_editor(self(), id, session, token, 0, nil, nil, row)
      :ok = Attachment.commit(driver)
      assert_receive {:remote_agent_authority_ready, _, ^session}

      state =
        id
        |> state_with_remote(session, UIState.new(), driver)
        |> Conversations.remember(id)
        |> Conversations.open_in_split(id)

      trace = ReceiveTrace.start(session)
      :ok = :sys.suspend(session, Call.timeout())

      try do
        {:ok, next} = SlashCommand.execute(state, unquote(command))
        [ref] = Map.keys(next.remote.requests)

        ReceiveTrace.await(
          trace,
          &match?({:"$gen_call", _, {:branch_leaving, unquote(Macro.escape(target))}}, &1)
        )

        assert :ok = :erpc.call(server, Config, :upsert, [path, replacement])
        assert ConnectionManager.current?(row)
        :ok = :sys.resume(session, Call.timeout())
        assert_receive {{:remote_failed, :editor}, ^ref, :process, _, :disconnected}

        # Read through an ordered marker after the worker is gone. Rejecting
        # its final reply alone would still leave a mutation in this trace.
        assert is_pid(Session.get_provider(session))

        ReceiveTrace.await(trace, fn
          {:"$gen_call", _, {move, _, _}} when move in [:branch_at, :switch_branch] ->
            flunk("dispatched #{move} to the retired session")

          {:"$gen_call", _, :get_provider} ->
            true

          _ ->
            false
        end)
      after
        :sys.resume(session, Call.timeout())
        ReceiveTrace.stop(trace)
      end
    end
  end

  for operation <- [:budget, :prompt, :draft] do
    @tag :tmp_dir
    @tag grant_operation: operation
    test "a retired endpoint cannot apply a delayed #{operation} reply with its old socket live",
         %{
           server: server,
           tmp_dir: root,
           grant_operation: operation
         } do
      {row, path, replacement} = registry_endpoint(server, root)

      {:ok, %{pid: session, session_id: id, token: token}} =
        SessionClient.start_session(server, provider: @stub)

      {:ok, driver, _} = SessionClient.attach_editor(self(), id, session, token, 0, nil, nil, row)
      :ok = Attachment.commit(driver)
      assert_receive {:remote_agent_authority_ready, _, ^session}
      provider = Session.get_provider(session)
      text = "Please keep this prompt"
      draft = %DraftSnapshot{text: text, cursor: {0, 0}, attachments: [], paste_blocks: []}
      {:ok, ui} = PromptBuffer.restore_draft(%UIState{}, draft)
      buffer = ui.panel.prompt_buffer
      marker = Buffer.inspection_marker(buffer)

      save =
        DraftSave.loaded(
          DraftSave.loading({session, id}, buffer, make_ref(), marker),
          0,
          marker,
          draft
        )

      ui =
        ui
        |> UIState.project_connection(Session.editor_snapshot(session).connection)
        |> UIState.project_draft_save(save)

      scheduler =
        start_supervised!({EffectScheduler, task_supervisor: start_supervised!(Task.Supervisor)})

      state =
        id
        |> state_with_remote(session, ui, driver)
        |> Map.put(:effect_scheduler, scheduler)
        |> Conversations.remember(id)
        |> Conversations.open_in_split(id)

      assert SessionClient.driver(state, session) == driver
      trace = ReceiveTrace.start(session)
      :ok = :sys.suspend(session, Call.timeout())
      if operation == :budget, do: :ok = :sys.suspend(provider, Call.timeout())

      try do
        state = request_from_composer(state, operation, id, session, buffer, text)

        ReceiveTrace.await(trace, fn
          {:"$gen_call", _, :get_provider} ->
            operation == :budget

          {:"$gen_call", _, {:send_prompt_as, _, ^text}} ->
            operation == :prompt

          {:"$gen_call", _, {:remote_composer, ^id, _, {:save, 0, %DraftSnapshot{}}}} ->
            operation == :draft

          _ ->
            false
        end)

        ReceiveTrace.stop(trace)
        assert :ok = :erpc.call(server, Config, :upsert, [path, replacement])
        assert ConnectionManager.current?(row)
        :ok = :sys.resume(session, Call.timeout())
        verify_retired_reply(operation, state, session, provider, id, buffer, text)
      after
        :sys.resume(session, Call.timeout())
        if operation == :budget, do: :sys.resume(provider, Call.timeout())
      end
    end
  end

  defp request_from_composer(state, :budget, _, _, _, _) do
    {:ok, state} = SlashCommand.execute(state, "/budget 5")
    state
  end

  defp request_from_composer(state, :prompt, _, session, _, text) do
    MingaEditor.Agent.TurnRequest.deliver(state, session, :prompt, text, text)
  end

  defp request_from_composer(state, :draft, id, _, buffer, _) do
    :ok = Buffer.insert_text(buffer, "new ")
    state = DraftWorkflow.edited(state, buffer)
    assert_receive {:composer_draft_due, ^id, timer}
    DraftWorkflow.due(state, id, timer)
  end

  defp verify_retired_reply(:budget, state, _, provider, _, _, _) do
    [ref] = Map.keys(state.remote.requests)
    assert_receive {{:remote_failed, :editor}, ^ref, :process, _, :disconnected}
    {:messages, queued} = :erpc.call(node(provider), Process, :info, [provider, :messages])
    refute Enum.any?(queued, &match?({:"$gen_call", _, {:set_max_cost, _}}, &1))
  end

  defp verify_retired_reply(:prompt, state, _, _, _, buffer, text) do
    [token] = Map.keys(state.agent_connection.turn_requests)
    assert_receive {{:remote_failed, {:turn, ^token}}, _, :process, _, :disconnected} = message
    assert {:handled, next} = MingaEditor.Agent.TurnRequest.response(state, message)
    assert next.agent_connection.turn_requests == %{}
    assert Buffer.content(buffer) == text
  end

  defp verify_retired_reply(:draft, state, session, _, id, buffer, text) do
    assert_receive {{:remote_failed, {:draft, ^session, ^id, {^id, _}, _}}, _, :process, _,
                    :disconnected} = message

    assert {:noreply, next} = MingaEditor.handle_info(message, state)
    assert id in DraftWorkflow.unconfirmed_owners(next, :all)
    assert Buffer.content(buffer) == "new " <> text
  end

  defp registry_endpoint(server, root) do
    register_connected_peer("fixture", server)
    row = ConnectionManager.connected("fixture")
    {:ok, [entry]} = Call.state(ConnectionManager).ops.load.()
    path = Path.join(root, "servers.exs")
    :ok = Config.upsert(path, entry)

    Call.replace_state(ConnectionManager, fn state ->
      put_in(%{state | source: path}.ops.load, fn -> Config.load(path) end)
    end)

    {row, path, %{entry | cookie: :zyxwvutsrqponmlkjihgfedcba654321}}
  end

  @tag :tmp_dir
  test "a cross-VM writer wins over a queued reload without manager reconciliation", %{
    server: server,
    tmp_dir: root
  } do
    {row, path, replacement} = registry_endpoint(server, root)
    file = Path.join(root, "remote.txt")
    File.write!(file, "baseline")

    buffer =
      start_supervised!(
        {Minga.Buffer.Process,
         content: "baseline",
         file_path: file,
         storage: {:remote, server, file},
         remote_destination: row}
      )

    File.write!(file, "retired bytes")
    gate = RemoteCallBarrier.arm(server, :open, nil, file)

    try do
      task = Task.async(fn -> Buffer.reload(buffer) end)
      RemoteCallBarrier.await(gate)
      :ok = :sys.suspend(buffer, Call.timeout())
      RemoteCallBarrier.release(gate)

      ReceiveTrace.await_queued(buffer, fn
        {:remote_result, _, :buffer_io, {:reserved, ^row, _, {:read, "retired bytes", _}}} -> true
        _ -> false
      end)

      assert :ok = :erpc.call(server, Config, :upsert, [path, replacement])
      assert ConnectionManager.current?(row)
      :ok = :sys.resume(buffer, Call.timeout())
      assert {:error, :disconnected} = Task.await(task, Call.timeout())
      assert Buffer.content(buffer) == "baseline"
      refute Buffer.dirty?(buffer)
    after
      :sys.resume(buffer, Call.timeout())
    end
  end

  for phase <- [:download, :drain, :restart, :configured_address] do
    @tag :tmp_dir
    @tag upgrade_phase: phase
    test "GUI bootstrap preserves its configured address and rejects registry replacement: #{phase}",
         %{
           server: server,
           tmp_dir: root,
           upgrade_phase: phase
         } do
      {row, path, replacement} = registry_endpoint(server, root)
      test = self()
      archive = "release bytes"
      digest = :crypto.hash(:sha256, archive) |> Base.encode16(case: :lower)

      release =
        JSON.encode!([
          %{
            tag_name: "v0.1.0-dev.3450",
            draft: false,
            assets: [
              %{
                name: "minga_0.1.0-dev.3450_linux_x86_64.tar.gz",
                browser_download_url: "https://example.com/minga.tar.gz",
                digest: "sha256:#{digest}"
              }
            ]
          }
        ])

      hold = fn step ->
        send(test, {:upgrade_step, step})

        if step == phase do
          receive do
            :release -> :ok
          end
        end
      end

      ssh = fn _, script, stdin ->
        cond do
          script =~ "os_raw=$(uname -s)" ->
            {"""
             os=linux
             arch=x86_64
             libc=glibc
             private_ip=100.64.0.42
             home=/home/alice
             data_dir=/home/alice/.local/share/minga
             config_dir=/home/alice/.config/minga
             state_dir=/home/alice/.local/state/minga
             service_exec=/home/alice/.local/share/minga/server/current/launchers/minga
             service_target=tarball
             """, 0}

          script =~ "systemctl --user start minga-headless.service" ->
            hold.(:restart)
            {"", 0}

          phase == :download and stdin == nil ->
            {"", Minga.Remote.Script.download_failed_exit_code()}

          true ->
            assert script =~ "private_ip='127.0.0.1'"
            refute script =~ "100.64.0.42"
            hold.(:stage)

            {JSON.encode!(%{
               node: Atom.to_string(server),
               cookie: "abcdefghijklmnopqrstuvwxyz123456",
               version: "0.1.0-dev.3450",
               remote_api_version: 1
             }), 0}
        end
      end

      job =
        Task.async(fn ->
          Minga.Remote.Bootstrap.upgrade(row.name,
            config_path: path,
            destination: row,
            ssh_fun: ssh,
            http_get: fn _ -> {:ok, release} end,
            download_fun: fn _, dest ->
              hold.(:download)
              File.write(dest, archive)
            end,
            tmp_dir: root,
            monitor_fun: fn ^server, _ -> true end,
            drain_fun: fn ^server, _ ->
              hold.(:drain)
              {:ok, :draining}
            end,
            skip_nodedown_wait: true
          )
        end)

      if phase == :configured_address do
        assert {:ok, %{node: ^server, drained?: true}} = Task.await(job, Call.timeout())
        assert_received {:upgrade_step, :restart}
        assert {:ok, [%{node: ^server}]} = Config.load(path)
        assert ConnectionManager.revalidate(row)
      else
        assert_receive {:upgrade_step, ^phase}
        assert :ok = :erpc.call(server, Config, :upsert, [path, replacement])
        send(job.pid, :release)
        assert {:error, :not_authorized} = Task.await(job, Call.timeout())
        assert Config.load(path) == {:ok, [replacement]}
        if phase == :download, do: refute_received({:upgrade_step, :stage})
        refute_received {:upgrade_step, :restart}
      end
    end
  end

  defp register_connected_peer(name, node) do
    assert node in Node.list()
    original = Call.replace_state(ConnectionManager, & &1)
    lease_owner = self()
    cookie = :abcdefghijklmnopqrstuvwxyz123456

    Call.replace_state(ConnectionManager, fn state ->
      server = %{
        attempt: make_ref(),
        revision: make_ref(),
        previous_attempt: nil,
        waiting: [],
        pending: MapSet.new(),
        confirmed?: true,
        error: nil,
        lease: lease_owner,
        timer: nil,
        capabilities: nil,
        node: node,
        status: :connected,
        cookie: cookie,
        connected_at: DateTime.utc_now(),
        monitored?: false,
        retry_count: 0,
        retry_timer: nil
      }

      %{
        state
        | source: :memory,
          ops: %{
            state.ops
            | load: fn ->
                entries =
                  for {alias_name, entry} <- state.servers,
                      alias_name != name,
                      do: %{name: alias_name, node: entry.node, cookie: entry.cookie}

                {:ok, [%{name: name, node: node, cookie: cookie} | entries]}
              end
          },
          servers: Map.put(state.servers, name, server),
          node_to_server: Map.put(state.node_to_server, node, name)
      }
    end)

    on_exit(fn ->
      Call.replace_state(ConnectionManager, fn state ->
        %{
          state
          | ops: original.ops,
            source: original.source,
            servers: Map.delete(state.servers, name),
            node_to_server: Map.delete(state.node_to_server, node)
        }
      end)
    end)
  end

  defp stage_attachment(state, request, %Attachment{id: id, session: session} = driver) do
    key = {request.resource, request.id}
    {remote, []} = Remote.begin_attach(state.remote, key)
    staged = %{state | remote: remote}
    caller = {self(), make_ref()}

    {:reply, :ok, staged} =
      MingaEditor.handle_call(
        {:stage_remote_attachment, key, {"fixture", id, session, driver}, nil},
        caller,
        staged
      )

    staged
  end

  defp state_with_remote(id, session, ui, driver) do
    source = Window.new_empty_state(1, 24, 80)
    windows = Windows.new(WindowTree.new(1), 1, 2, %{1 => source})

    state = %EditorState{
      frontend: %MingaEditor.State.Frontend{rendering: :disabled},
      workspace: %MingaEditor.Session.State{windows: windows, agent_ui: ui}
    }

    entry =
      id
      |> Conversation.new(ui)
      |> Conversation.attach(session)
      |> Conversation.set_remote_session(RemoteSession.new("fixture", id))
      |> Conversation.set_remote_driver(driver)

    Conversations.open(state, entry)
  end

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)

  describe "remote server composer images (#6508)" do
    @png_bytes <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, "remote-e2e-png-payload">>
    @jpeg_bytes <<0xFF, 0xD8, 0xFF, 0xE0, "remote-e2e-jpeg-payload">>
    @webp_bytes <<"RIFF", 0, 0, 0, 0, "WEBP", "remote-e2e-webp-payload">>

    @tag :tmp_dir
    test "file drop, raw image drop, path paste, 4.5 MB upload, pre-bind holding, and disconnect flush",
         %{server: server, tmp_dir: dir} do
      alias Minga.Protocol.Opcodes
      alias MingaAgent.DraftImages
      alias MingaEditor.Agent.ImageAttach
      alias MingaEditor.Frontend.Capabilities

      register_connected_peer("fixture", server)
      row = ConnectionManager.connected("fixture")
      assert is_map(row)

      assert {:ok, %{session_id: record, pid: session, token: token}} =
               SessionClient.start_session(server, provider: @stub)

      # Seed a nonempty saved draft on the remote session so initial draft restoration
      # replaces the initial empty prompt buffer while pre-bind drops are held.
      seeded_draft = %DraftSnapshot{
        text: "Unsent remote draft ",
        cursor: {0, 20},
        paste_blocks: [],
        attachments: [],
        images: DraftImages.new()
      }

      assert {:ok, seed_driver, _seed_attached} =
               SessionClient.attach_editor(self(), record, session, token, 0, nil, nil, row)

      Attachment.commit(seed_driver)
      seed_endpoint = seed_driver.pid
      assert_receive {:remote_agent_authority_ready, ^seed_endpoint, ^session}
      assert {:ok, 1} = SessionClient.drive(seed_driver, {:composer, {:save, 0, seeded_draft}})
      assert :ok = SessionClient.drive(seed_driver, :detach)

      assert {:ok, driver, _attached} =
               SessionClient.attach_editor(self(), record, session, token, 0, nil, nil, row)

      endpoint = driver.pid

      %{connection: connection} = Session.editor_snapshot(session)
      buffer = start_supervised!({Buffer, content: ""}, id: {:remote_img_buf, record})

      frontend_port =
        start_supervised!(
          {Minga.Test.RecordingFrontend, owner: self()},
          id: {:remote_img_frontend, record}
        )

      tasks = start_supervised!(Task.Supervisor, id: {:remote_img_tasks, record})

      scheduler =
        start_supervised!(
          {EffectScheduler, task_supervisor: tasks},
          id: {:remote_img_sched, record}
        )

      ui =
        UIState.new()
        |> UIState.attach_prompt_buffer(buffer)
        |> UIState.project_connection(connection)

      # Open with the uncommitted driver installed: draft_save starts nil; dropping image 1 holds it
      # and Workflow.install_agent_ui triggers DraftWorkflow.bind/1 BEFORE :remote_agent_authority_ready
      # arrives, so the initial :read answers {:error, :not_driver}.
      state =
        record
        |> state_with_remote(session, ui, driver)
        |> Map.put(:effect_scheduler, scheduler)
        |> Map.put(:frontend, %MingaEditor.State.Frontend{
          port_manager: frontend_port,
          capabilities: %Capabilities{frontend_type: :native_gui, semantic_ui: true},
          rendering: :disabled
        })
        |> Conversations.remember(record)
        |> Conversations.open_in_split(record)

      assert state.workspace.agent_ui.draft_save == nil

      # 1a. Drop a local file while draft_save is nil; bind/1 fires pre-authority :read and gets {:error, :not_driver}.
      local_png = Path.join(dir, "local_only_shot.png")
      File.write!(local_png, @png_bytes)

      state = ImageAttach.drop(state, 101, [local_png], :cursor)
      assert_receive {:composer_images_read, attempt1, results1}

      # Delete the local file before upload so the remote node cannot possibly read it from disk.
      File.rm!(local_png)
      refute :erpc.call(server, File, :exists?, [local_png])

      state = ImageAttach.read(state, attempt1, results1)

      assert %DraftSave{request: {:loading, pre_auth_ref, _}} =
               state.workspace.agent_ui.draft_save

      assert [_] = state.workspace.agent_ui.panel.held_image_attaches
      op_drop_result = Opcodes.gui_drop_result()
      refute_receive {:frontend_commands, ^frontend_port, [<<^op_drop_result, _::binary>>]}, 50

      {^pre_auth_ref, {:error, :not_driver}} = receive_draft(session, record, record)

      state =
        DraftWorkflow.handle_result(
          state,
          session,
          record,
          record,
          pre_auth_ref,
          {:error, :not_driver}
        )

      # Pre-authority :not_driver transitions to {:awaiting_authority, _} and keeps holding the drop.
      assert %DraftSave{request: {:awaiting_authority, _}} = state.workspace.agent_ui.draft_save
      assert [_] = state.workspace.agent_ui.panel.held_image_attaches
      refute_receive {:frontend_commands, ^frontend_port, [<<^op_drop_result, _::binary>>]}, 50

      # 1b. Dropping another image while in {:awaiting_authority, _} also holds without spinning :read.
      raw_payload = %{
        media_type: "image/jpeg",
        suggested_name: "browser_clip.jpg",
        source_label: "Safari",
        data: @jpeg_bytes
      }

      state = ImageAttach.drop_data(state, 102, raw_payload, :cursor)
      assert_receive {:composer_images_read, attempt2, results2}
      state = ImageAttach.read(state, attempt2, results2)
      assert [_, _] = state.workspace.agent_ui.panel.held_image_attaches
      assert %DraftSave{request: {:awaiting_authority, _}} = state.workspace.agent_ui.draft_save
      refute_receive {:remote_result, _, {:draft, ^session, ^record, _, _}, _}, 50
      refute_receive {:frontend_commands, ^frontend_port, [<<^op_drop_result, _::binary>>]}, 50

      # 1c. Now commit the driver so :remote_agent_authority_ready arrives and driver_reattached binds.
      Attachment.commit(driver)
      assert_receive {:remote_agent_authority_ready, ^endpoint, ^session}

      state = DraftWorkflow.driver_reattached(state, session)

      {read_ref, {:ok, 1, %DraftSnapshot{text: "Unsent remote draft "} = loaded_draft}} =
        receive_draft(session, record, record)

      state =
        DraftWorkflow.handle_result(
          state,
          session,
          record,
          record,
          read_ref,
          {:ok, 1, loaded_draft}
        )

      # Restoring the nonempty draft replaces the initial empty buffer and rebinds held drops.
      restored_buffer = state.workspace.agent_ui.panel.prompt_buffer
      assert is_pid(restored_buffer)
      refute restored_buffer == buffer
      refute Process.alive?(buffer)
      assert state.workspace.agent_ui.draft_save.replaced_buffer == buffer
      assert Buffer.content(restored_buffer) == "Unsent remote draft "

      # Both held drops drain in order on the restored buffer and upload to the remote store.
      assert_receive {:composer_images_read, held_attempt1, held_results1}
      assert_receive {:composer_images_read, held_attempt2, held_results2}
      assert held_attempt1.buffer == restored_buffer
      assert held_attempt2.buffer == restored_buffer
      state = ImageAttach.read(state, held_attempt1, held_results1)
      assert state.workspace.agent_ui.panel.held_image_attaches == []

      {attach1_ref, {:ok, 2, {:images, [{oid1, img1}]}} = attach1_reply} =
        receive_draft(session, record, record)

      # Second held drop arrives while first attach is in flight and re-holds until attach1 settles.
      state = ImageAttach.read(state, held_attempt2, held_results2)
      assert [_] = state.workspace.agent_ui.panel.held_image_attaches

      state =
        DraftWorkflow.handle_result(state, session, record, record, attach1_ref, attach1_reply)

      assert {:ok, ^img1} = DraftImages.fetch(state.workspace.agent_ui.panel.draft_images, oid1)
      assert Buffer.content(restored_buffer) =~ "Unsent remote draft "
      assert Buffer.content(restored_buffer) =~ DraftImages.marker(oid1)
      assert_receive {:frontend_commands, ^frontend_port, [<<^op_drop_result, _::binary>> = res1]}
      assert res1 =~ "Attached local_only_shot.png as Image 1"
      assert {:ok, @png_bytes} = SessionClient.read_image_bytes(session, img1.reference, driver)

      assert_receive {:composer_images_read, held_attempt2_retry, held_results2_retry}
      state = ImageAttach.read(state, held_attempt2_retry, held_results2_retry)
      assert state.workspace.agent_ui.panel.held_image_attaches == []

      {attach2_ref, {:ok, 3, {:images, [{oid2, img2}]}} = attach2_reply} =
        receive_draft(session, record, record)

      state =
        DraftWorkflow.handle_result(state, session, record, record, attach2_ref, attach2_reply)

      assert {:ok, ^img2} = DraftImages.fetch(state.workspace.agent_ui.panel.draft_images, oid2)
      assert img2.number == 2
      assert Buffer.content(restored_buffer) =~ DraftImages.marker(oid2)
      assert {:ok, @jpeg_bytes} = SessionClient.read_image_bytes(session, img2.reference, driver)
      assert_receive {:frontend_commands, ^frontend_port, [<<^op_drop_result, _::binary>> = res2]}
      assert res2 =~ "Attached browser_clip.jpg as Image 2"

      # 1d. A genuine post-authority load failure transitions to :load_failed and refuses held drops once.
      fail_ref = make_ref()
      fail_marker = Buffer.inspection_marker(restored_buffer)

      fail_save =
        DraftSave.loading({session, record}, restored_buffer, fail_ref, fail_marker)

      fail_ui =
        state.workspace.agent_ui
        |> UIState.project_draft_save(fail_save)

      fail_state = MingaEditor.Shell.Traditional.Workflow.project_agent_ui(state, fail_ui)
      fail_state = ImageAttach.drop_data(fail_state, 199, raw_payload, :cursor)
      assert_receive {:composer_images_read, fail_attempt, fail_results}
      fail_state = ImageAttach.read(fail_state, fail_attempt, fail_results)
      assert [_] = fail_state.workspace.agent_ui.panel.held_image_attaches

      fail_state =
        DraftWorkflow.handle_result(
          fail_state,
          session,
          record,
          record,
          fail_ref,
          {:error, {:remote_unavailable, :timeout}}
        )

      assert %DraftSave{request: {:load_failed, _}} = fail_state.workspace.agent_ui.draft_save
      assert_receive {:composer_images_read, refused_attempt, refused_results}
      fail_state = ImageAttach.read(fail_state, refused_attempt, refused_results)
      assert fail_state.workspace.agent_ui.panel.held_image_attaches == []
      assert Buffer.local_mark(restored_buffer, refused_attempt.mark) == :unset

      assert_receive {:frontend_commands, ^frontend_port,
                      [<<^op_drop_result, _::binary>> = fail_res]}

      assert fail_res =~ "the composer is not ready to save attachments. Try again in a moment"
      refute_receive {:frontend_commands, ^frontend_port, [<<^op_drop_result, _::binary>>]}, 50

      # 1e. If driver_reattached cannot start a load while {:awaiting_authority, _}, held drops flush immediately.
      await_save = %DraftSave{
        target: {session, record},
        buffer: restored_buffer,
        request: {:awaiting_authority, fail_marker}
      }

      await_ui = UIState.project_draft_save(state.workspace.agent_ui, await_save)
      await_state = MingaEditor.Shell.Traditional.Workflow.project_agent_ui(state, await_ui)
      await_state = ImageAttach.drop_data(await_state, 200, raw_payload, :cursor)
      assert_receive {:composer_images_read, await_attempt, await_results}
      await_state = ImageAttach.read(await_state, await_attempt, await_results)
      assert [_] = await_state.workspace.agent_ui.panel.held_image_attaches

      flushed_await =
        await_state
        |> Map.put(:effect_scheduler, nil)
        |> DraftWorkflow.driver_reattached(session)

      assert flushed_await.workspace.agent_ui.panel.held_image_attaches == []
      assert Buffer.local_mark(restored_buffer, await_attempt.mark) == :unset

      assert_receive {:frontend_commands, ^frontend_port,
                      [<<^op_drop_result, _::binary>> = await_res]}

      assert await_res =~ "the composer is not ready to save attachments. Try again in a moment"
      refute_receive {:frontend_commands, ^frontend_port, [<<^op_drop_result, _::binary>>]}, 50

      # 3. Paste a local image path onto the connected remote composer.
      local_webp = Path.join(dir, "pasted_diagram.webp")
      File.write!(local_webp, @webp_bytes)

      assert {:ok, state} = ImageAttach.paste(state, local_webp)
      assert_receive {:composer_images_read, attempt3, results3}
      File.rm!(local_webp)
      state = ImageAttach.read(state, attempt3, results3)

      {attach3_ref, {:ok, 4, {:images, [{oid3, img3}]}} = attach3_reply} =
        receive_draft(session, record, record)

      state =
        DraftWorkflow.handle_result(state, session, record, record, attach3_ref, attach3_reply)

      assert {:ok, ^img3} = DraftImages.fetch(state.workspace.agent_ui.panel.draft_images, oid3)
      assert img3.number == 3
      assert Buffer.content(restored_buffer) =~ DraftImages.marker(oid3)
      assert {:ok, @webp_bytes} = SessionClient.read_image_bytes(session, img3.reference, driver)

      # 4. >5 MB Retina PNG enters via drop_image_data wire frame, shrinks to <= 3.5 MB, and uploads remotely.
      retina_png = retina_noisy_png(1600, 1200)
      assert byte_size(retina_png) > 5 * 1024 * 1024

      wire_frame =
        <<Minga.Protocol.Opcodes.gui_action(),
          Minga.Protocol.Opcodes.gui_action_drop_image_data(), 103::32, 1, 9::16, "image/png",
          16::16, "large_retina.png", 7::16, "Preview", byte_size(retina_png)::32,
          retina_png::binary>>

      assert {:ok, {:gui_action, {:drop_image_data, 103, :transcript, _} = gui_action}} =
               MingaEditor.Frontend.Protocol.decode_event(wire_frame)

      state = MingaEditor.Handlers.GuiActionHandler.dispatch(state, gui_action)
      assert_receive {:composer_images_read, attempt4, results4}
      assert [{_, {:ok, prepared4}}] = results4
      assert prepared4.resized?
      assert prepared4.byte_size <= MingaAgent.ImageInput.max_bytes()
      assert prepared4.byte_size < byte_size(retina_png)
      assert prepared4.original_byte_size == byte_size(retina_png)
      assert prepared4.original_dimensions == {1600, 1200}
      assert prepared4.prepared_dimensions == {1568, 1176}
      state = ImageAttach.read(state, attempt4, results4)

      {attach4_ref, {:ok, 5, {:images, [{_oid4, img4}]}} = attach4_reply} =
        receive_draft(session, record, record)

      state =
        DraftWorkflow.handle_result(state, session, record, record, attach4_ref, attach4_reply)

      assert img4.byte_size == prepared4.byte_size
      expected_bytes = prepared4.bytes

      assert {:ok, ^expected_bytes} =
               SessionClient.read_image_bytes(session, img4.reference, driver)

      assert_receive {:frontend_commands, ^frontend_port, [<<^op_drop_result, _::binary>> = res4]}
      assert res4 =~ "Attached large_retina.png as Image 4"

      # 5. Disconnecting while a drop is held flushes and answers it once, and later drops refuse immediately.
      pre_bind_ui = UIState.project_draft_save(state.workspace.agent_ui, nil)
      state = MingaEditor.Shell.Traditional.Workflow.install_agent_ui(state, pre_bind_ui)

      held_payload = %{
        media_type: "image/png",
        suggested_name: "held_before_drop.png",
        source_label: "Browser",
        data: @png_bytes
      }

      state = ImageAttach.drop_data(state, 104, held_payload, :cursor)
      assert_receive {:composer_images_read, attempt5, results5}
      state = ImageAttach.read(state, attempt5, results5)
      assert [_] = state.workspace.agent_ui.panel.held_image_attaches

      disconnect_event = %NodeDisconnectedEvent{
        server_name: "fixture",
        node: server,
        destination: row,
        reason: :test_disconnect,
        disconnected_at: DateTime.utc_now()
      }

      state = EventDispatcher.dispatch(state, :node_disconnected, disconnect_event, nil)
      assert state.workspace.agent_ui.panel.held_image_attaches == []

      assert_receive {:frontend_commands, ^frontend_port, [<<^op_drop_result, _::binary>> = res5]}
      assert res5 =~ "the remote conversation is disconnected. Reconnect and try again"
      refute_receive {:frontend_commands, ^frontend_port, [<<^op_drop_result, _::binary>>]}, 50

      # A fresh drop onto the disconnected remote conversation refuses immediately and answers once.
      state = ImageAttach.drop_data(state, 105, held_payload, :cursor)
      assert_receive {:composer_images_read, attempt6, results6}
      state = ImageAttach.read(state, attempt6, results6)

      assert_receive {:frontend_commands, ^frontend_port, [<<^op_drop_result, _::binary>> = res6]}
      assert res6 =~ "the remote conversation is disconnected. Reconnect and try again"
      assert state.workspace.agent_ui.panel.held_image_attaches == []
    end

    test "sending a remote draft with images delivers interleaved ContentParts, preserves authored text, persists EventLog cleanly, and projects transcript spans",
         %{server: server} do
      alias MingaAgent.DraftAttachment
      alias MingaAgent.DraftImages
      alias MingaAgent.ProviderRegistry
      alias MingaAgent.Test.ModelSelectionFixture
      alias ReqLLM.Message.ContentPart

      register_connected_peer("fixture", server)
      row = ConnectionManager.connected("fixture")

      :ok =
        :erpc.call(server, Application, :put_env, [
          :ex_unit,
          :assert_receive_timeout,
          Call.timeout()
        ])

      provider_id = "remote_vision_#{System.unique_integer([:positive])}"

      {:ok, reporter} =
        :erpc.call(server, ProviderRegistry, :register_with_reporter, [
          ProviderRegistry,
          [
            id: provider_id,
            source: :config,
            module: Minga.Test.ScriptedProvider,
            display_name: "Remote Vision",
            capabilities: [:streaming, :images]
          ]
        ])

      :ok =
        :erpc.call(server, ProviderRegistry, :report_status, [
          ProviderRegistry,
          reporter,
          {:ready, "ok"}
        ])

      assert {:ok, %{session_id: record, pid: session, token: token}} =
               SessionClient.start_session(server,
                 provider_id: provider_id,
                 provider_opts: [
                   owner: self(),
                   observe_requests?: true,
                   scripts: [
                     [
                       {:event, %MingaAgent.Event.AgentStart{}},
                       {:event, %MingaAgent.Event.TextDelta{delta: "Standalone OK"}},
                       {:event, %MingaAgent.Event.AgentEnd{}}
                     ],
                     [
                       {:event, %MingaAgent.Event.AgentStart{}},
                       {:event, %MingaAgent.Event.TextDelta{delta: "Combined OK"}},
                       {:event, %MingaAgent.Event.AgentEnd{}}
                     ]
                   ]
                 ]
               )

      assert {:ok, driver, _attached} =
               SessionClient.attach_editor(self(), record, session, token, 0, nil, nil, row)

      Attachment.commit(driver)
      endpoint = driver.pid
      assert_receive {:remote_agent_authority_ready, ^endpoint, ^session}

      # 1. Standalone image draft submit.
      marker1 = DraftImages.marker(1)
      text1 = "Look at " <> marker1 <> " closely"
      draft1 = %DraftSnapshot{text: text1, cursor: {0, 0}, paste_blocks: [], attachments: []}

      assert {:ok, 1, {:images, [{1, img1}]}} =
               SessionClient.drive(
                 driver,
                 {:composer,
                  {:attach_images, 0, draft1,
                   [
                     %{
                       object_id: 1,
                       number: 1,
                       name: "standalone.png",
                       media_type: "image/png",
                       bytes: @png_bytes
                     }
                   ]}}
               )

      sub1 = String.duplicate("a", 24)

      assert {:ok, 2} =
               SessionClient.drive(driver, {:composer, {:submit, 1, sub1, [], text1}})

      assert_receive {:scripted_provider_request, req1}

      assert [
               %{
                 content: [
                   %ContentPart{type: :text, text: "Look at [Image 1]"},
                   %ContentPart{type: :image, data: @png_bytes, media_type: "image/png"},
                   %ContentPart{type: :text, text: " closely"}
                 ]
               }
             ] = req1.messages

      assert_receive {:remote_agent_event, ^endpoint, ^session, :turn_completed}

      # Verify authored text was preserved on the remote Session and EventLog recorded cleanly.
      remote_state1 = :erpc.call(server, Call, :state, [session])
      assert remote_state1.event_log_failure == nil
      assert :ok = :erpc.call(server, EventLog, :await_idle, [])

      remote_db_path = :erpc.call(server, EventLog, :db_path, [])
      {:ok, db} = EventLog.open_read_connection(db_dir: Path.dirname(remote_db_path))

      events1 =
        try do
          {:ok, records} = EventLog.events_after(db, record, 0, 50)
          records
        after
          :ok = EventLog.Store.close(db)
        end

      user_event1 =
        Enum.find(events1, fn ev ->
          ev.event_type == :user_message and ev.payload["text"] == "Look at [Image 1] closely"
        end)

      assert user_event1 != nil
      assert [att_json] = user_event1.payload["attachments"]
      assert att_json["sha256"] == img1.sha256
      assert att_json["reference"]["media_type"] == "image/png"

      # Verify editor_transcript carries the sent image attachment with exact byte spans.
      assert {:ok, {_, {:replace, :changed, snapshot1, _}}} =
               :erpc.call(server, RemoteAPI, :editor_transcript, [
                 record,
                 token,
                 session,
                 :snapshot
               ])

      assert Enum.any?(snapshot1.entries, fn
               %{message: {:user, "Look at [Image 1] closely", [att]}} ->
                 att.sha256 == img1.sha256 and att.start_byte == 8 and att.end_byte == 17 and
                   binary_part(
                     "Look at [Image 1] closely",
                     att.start_byte,
                     att.end_byte - att.start_byte
                   ) ==
                     "[Image 1]"

               _other ->
                 false
             end)

      # 2. Combined image + text snapshot submit (needs a vision ModelSelection for append_to_prompt).
      vision_selection =
        ModelSelectionFixture.selection(
          model_id: "vision-remote-e2e",
          capabilities: %{tools: true, images: true, streaming: true}
        )

      :erpc.call(server, Call, :put_state, [session, :model_selection, vision_selection])

      marker2 = DraftImages.marker(2)
      text2 = "Compare " <> marker2
      draft2 = %DraftSnapshot{text: text2, cursor: {0, 0}, paste_blocks: [], attachments: []}

      assert {:ok, 3, text_att} =
               SessionClient.drive(
                 driver,
                 {:composer,
                  {:attach_text, 2, draft2,
                   {:selection, "lib/foo.ex", "lib/foo.ex:1-2", "def foo, do: :ok"}}}
               )

      snap_identity = DraftAttachment.identity(text_att)
      draft2_with_att = %{draft2 | attachments: [text_att]}

      assert {:ok, 4, {:images, [{2, img2}]}} =
               SessionClient.drive(
                 driver,
                 {:composer,
                  {:attach_images, 3, draft2_with_att,
                   [
                     %{
                       object_id: 2,
                       number: 1,
                       name: "combined.png",
                       media_type: "image/png",
                       bytes: @png_bytes
                     }
                   ]}}
               )

      sub2 = String.duplicate("b", 24)

      assert {:ok, 5} =
               SessionClient.drive(
                 driver,
                 {:composer, {:submit, 4, sub2, [snap_identity], text2}}
               )

      assert_receive {:scripted_provider_request, req2}

      assert [
               _,
               _,
               %{
                 content: [
                   %ContentPart{type: :text, text: "Compare [Image 1]"},
                   %ContentPart{type: :image, data: @png_bytes, media_type: "image/png"},
                   %ContentPart{
                     type: :text,
                     text: "\n\nSelection snapshot: lib/foo.ex:1-2\ndef foo, do: :ok"
                   }
                 ]
               }
             ] = req2.messages

      assert_receive {:remote_agent_event, ^endpoint, ^session, :turn_completed}

      remote_state2 = :erpc.call(server, Call, :state, [session])
      assert remote_state2.event_log_failure == nil
      assert {_req_id, "Compare [Image 1]"} = remote_state2.request_authored_text
      assert :ok = :erpc.call(server, EventLog, :await_idle, [])

      assert {:ok, {_, {:replace, :changed, snapshot2, _}}} =
               :erpc.call(server, RemoteAPI, :editor_transcript, [
                 record,
                 token,
                 session,
                 :snapshot
               ])

      assert Enum.any?(snapshot2.entries, fn
               %{message: {:user, msg_text, [att]}} ->
                 String.starts_with?(msg_text, "Compare [Image 1]") and
                   att.sha256 == img2.sha256 and att.start_byte == 8 and att.end_byte == 17 and
                   binary_part(msg_text, att.start_byte, att.end_byte - att.start_byte) ==
                     "[Image 1]"

               _other ->
                 false
             end)
    end

    test "queueing remote images preserves queue summary and drains to model, while text-only models refuse submit and queue with specific notice",
         %{server: server} do
      alias MingaAgent.DraftImages
      alias MingaAgent.ProviderRegistry
      alias MingaAgent.Session.QueuedInputSummary
      alias ReqLLM.Message.ContentPart

      register_connected_peer("fixture", server)
      row = ConnectionManager.connected("fixture")

      :ok =
        :erpc.call(server, Application, :put_env, [
          :ex_unit,
          :assert_receive_timeout,
          Call.timeout()
        ])

      vision_provider = "remote_queue_vision_#{System.unique_integer([:positive])}"
      text_provider = "remote_queue_text_#{System.unique_integer([:positive])}"

      {:ok, r1} =
        :erpc.call(server, ProviderRegistry, :register_with_reporter, [
          ProviderRegistry,
          [
            id: vision_provider,
            source: :config,
            module: Minga.Test.ScriptedProvider,
            display_name: "Remote Queue Vision",
            capabilities: [:streaming, :images]
          ]
        ])

      :ok =
        :erpc.call(server, ProviderRegistry, :report_status, [
          ProviderRegistry,
          r1,
          {:ready, "ok"}
        ])

      {:ok, r2} =
        :erpc.call(server, ProviderRegistry, :register_with_reporter, [
          ProviderRegistry,
          [
            id: text_provider,
            source: :config,
            module: Minga.Test.ScriptedProvider,
            display_name: "Remote Text Only",
            capabilities: [:streaming]
          ]
        ])

      :ok =
        :erpc.call(server, ProviderRegistry, :report_status, [
          ProviderRegistry,
          r2,
          {:ready, "ok"}
        ])

      # 1. Queueing images mid-turn on a vision-capable remote server.
      assert {:ok, %{session_id: record, pid: session, token: token}} =
               SessionClient.start_session(server,
                 provider_id: vision_provider,
                 provider_opts: [
                   owner: self(),
                   observe_requests?: true,
                   scripts: [
                     [
                       {:event, %MingaAgent.Event.AgentStart{}},
                       :wait_for_continue,
                       {:event, %MingaAgent.Event.TextDelta{delta: "Turn 1 done"}},
                       {:event, %MingaAgent.Event.AgentEnd{}}
                     ],
                     [
                       {:event, %MingaAgent.Event.AgentStart{}},
                       {:event, %MingaAgent.Event.TextDelta{delta: "Turn 2 done"}},
                       {:event, %MingaAgent.Event.AgentEnd{}}
                     ]
                   ]
                 ]
               )

      assert {:ok, driver, _attached} =
               SessionClient.attach_editor(self(), record, session, token, 0, nil, nil, row)

      Attachment.commit(driver)
      endpoint = driver.pid
      assert_receive {:remote_agent_authority_ready, ^endpoint, ^session}

      assert :ok = SessionClient.drive(driver, {:prompt, "Hold turn 1"})
      assert_receive {:scripted_provider_prompt, provider_pid, "Hold turn 1"}
      assert_receive {:scripted_provider_request, _first_req}

      assert {:ok, {^record, _req_id, _seq} = queue_target} =
               :erpc.call(server, Session, :queue_target, [session, record])

      marker = DraftImages.marker(1)
      queued_text = "Next inspect " <> marker
      draft = %DraftSnapshot{text: queued_text, cursor: {0, 0}, paste_blocks: [], attachments: []}

      assert {:ok, 1, {:images, [{1, img}]}} =
               SessionClient.drive(
                 driver,
                 {:composer,
                  {:attach_images, 0, draft,
                   [
                     %{
                       object_id: 1,
                       number: 1,
                       name: "queued.png",
                       media_type: "image/png",
                       bytes: @png_bytes
                     }
                   ]}}
               )

      q_token = String.duplicate("q", 24)

      assert {:ok, _receipt} =
               SessionClient.drive(
                 driver,
                 {:composer,
                  {:queue, queue_target, :follow_up, {1, q_token, [], queued_text}, queued_text}}
               )

      assert {:ok, %{pending: [%QueuedInputSummary{images: [q_img]}]}} =
               SessionClient.drive(driver, {:composer, :read_queue_contents})

      assert q_img.sha256 == img.sha256
      assert q_img.media_type == "image/png"
      assert q_img.reference == img.reference
      assert q_img.available? == true

      # Drain turn 1 and confirm the queued message delivers the image ContentPart to the model.
      :ok = Minga.Test.ScriptedProvider.continue(provider_pid)
      assert_receive {:scripted_provider_request, queued_req}

      assert [
               _,
               _,
               %{
                 content: [
                   %ContentPart{type: :text, text: "Next inspect [Image 1]"},
                   %ContentPart{type: :image, data: @png_bytes, media_type: "image/png"}
                 ]
               }
             ] = queued_req.messages

      assert_receive {:remote_agent_event, ^endpoint, ^session, :turn_completed}
      assert :erpc.call(server, Call, :state, [session]).event_log_failure == nil

      # 2. Text-only remote model refuses both submit and queue with {:images_unsupported, 1}.
      assert {:ok, %{session_id: text_rec, pid: text_session, token: text_token}} =
               SessionClient.start_session(server,
                 provider_id: text_provider,
                 provider_opts: [
                   owner: self(),
                   observe_requests?: true,
                   scripts: [
                     [
                       {:event, %MingaAgent.Event.AgentStart{}},
                       :wait_for_continue,
                       {:event, %MingaAgent.Event.TextDelta{delta: "Done"}},
                       {:event, %MingaAgent.Event.AgentEnd{}}
                     ]
                   ]
                 ]
               )

      assert {:ok, text_driver, _attached} =
               SessionClient.attach_editor(
                 self(),
                 text_rec,
                 text_session,
                 text_token,
                 0,
                 nil,
                 nil,
                 row
               )

      Attachment.commit(text_driver)
      text_endpoint = text_driver.pid
      assert_receive {:remote_agent_authority_ready, ^text_endpoint, ^text_session}

      text_draft = %DraftSnapshot{
        text: queued_text,
        cursor: {0, 0},
        paste_blocks: [],
        attachments: []
      }

      assert {:ok, 1, {:images, [{1, _text_img}]}} =
               SessionClient.drive(
                 text_driver,
                 {:composer,
                  {:attach_images, 0, text_draft,
                   [
                     %{
                       object_id: 1,
                       number: 1,
                       name: "refused.png",
                       media_type: "image/png",
                       bytes: @png_bytes
                     }
                   ]}}
               )

      %{connection: text_conn} = Session.editor_snapshot(text_session)
      text_buf = start_supervised!({Buffer, content: queued_text}, id: {:text_only_buf, text_rec})
      text_marker = Buffer.inspection_marker(text_buf)
      tasks = start_supervised!(Task.Supervisor, id: {:text_only_tasks, text_rec})

      scheduler =
        start_supervised!(
          {EffectScheduler, task_supervisor: tasks},
          id: {:text_only_sched, text_rec}
        )

      text_save =
        DraftSave.loading({text_session, text_rec}, text_buf, make_ref(), text_marker)
        |> DraftSave.loaded(1, text_marker, text_draft)

      text_ui =
        UIState.new()
        |> UIState.attach_prompt_buffer(text_buf)
        |> UIState.project_connection(text_conn)
        |> UIState.project_draft_save(text_save)

      text_state =
        text_rec
        |> state_with_remote(text_session, text_ui, text_driver)
        |> Map.put(:effect_scheduler, scheduler)
        |> Conversations.remember(text_rec)
        |> Conversations.open_in_split(text_rec)

      # Remote submit refusal:
      submitting_state =
        DraftWorkflow.submit_remote(text_state, {text_session, text_rec}, [], queued_text)

      {sub_ref, {:error, {:images_unsupported, 1}} = sub_err} =
        receive_draft(text_session, text_rec, text_rec)

      refused_submit =
        DraftWorkflow.handle_result(
          submitting_state,
          text_session,
          text_rec,
          text_rec,
          sub_ref,
          sub_err
        )

      expected_refusal =
        "Not sent: this model doesn't accept images (1 attached) · SPC a m to change model"

      assert refused_submit.shell_runtime.state.notice.message == expected_refusal
      assert Buffer.content(text_buf) == queued_text

      # Start an active turn on the text-only remote session, then try queueing the image draft.
      assert :ok = SessionClient.drive(text_driver, {:prompt, "Hold text turn"})
      assert_receive {:scripted_provider_prompt, _text_prov_pid, "Hold text turn"}

      assert {:ok, text_queue_target} =
               :erpc.call(server, Session, :queue_target, [text_session, text_rec])

      queue_state =
        MingaEditor.Shell.Traditional.Workflow.install_agent_state(
          refused_submit,
          AgentState.project_queue_target(%AgentState{}, text_session, text_queue_target)
        )

      assert {:saved, queueing_state} =
               DraftWorkflow.queue(queue_state, :follow_up, queued_text, text_queue_target)

      {q_ref, {:error, {:images_unsupported, 1}} = q_err} =
        receive_draft(text_session, text_rec, text_rec)

      refused_queue =
        DraftWorkflow.handle_result(
          queueing_state,
          text_session,
          text_rec,
          text_rec,
          q_ref,
          q_err
        )

      assert refused_queue.shell_runtime.state.notice.message == expected_refusal
      assert Buffer.content(text_buf) == queued_text
    end

    test "brokered image reads power thumbnails and Open image, never dial disconnected hosts, and retry thumbnails after reattach with restored draft images",
         %{server: server} do
      alias Minga.Protocol.Opcodes
      alias Minga.RenderModel.Window, as: RenderWindow
      alias Minga.RenderModel.Window.InlineObject
      alias Minga.RenderModel.Window.Row, as: RenderRow
      alias Minga.RenderModel.Window.Span, as: RenderSpan
      alias MingaAgent.DraftAttachment
      alias MingaAgent.DraftImages
      alias MingaAgent.ImageInput
      alias MingaAgent.Tool.Output.Reference
      alias MingaEditor.Agent.ImageOpen
      alias MingaEditor.Agent.InlineObjects
      alias MingaEditor.Agent.View.PromptRenderWindow
      alias MingaEditor.Frontend.Capabilities
      alias MingaEditor.Frontend.Emit
      alias MingaEditor.Frontend.Emit.Context
      alias MingaEditor.Frontend.Manager
      alias MingaEditor.Renderer.Caches

      register_connected_peer("fixture", server)
      row = ConnectionManager.connected("fixture")

      assert {:ok, %{session_id: record, pid: session, token: token}} =
               SessionClient.start_session(server, provider: @stub)

      assert {:ok, driver1, _attached} =
               SessionClient.attach_editor(self(), record, session, token, 0, nil, nil, row)

      Attachment.commit(driver1)
      endpoint1 = driver1.pid
      assert_receive {:remote_agent_authority_ready, ^endpoint1, ^session}

      marker = DraftImages.marker(1)
      draft_text = "Reattach keeps " <> marker
      draft = %DraftSnapshot{text: draft_text, cursor: {0, 0}, paste_blocks: [], attachments: []}

      assert {:ok, 1, {:images, [{1, image}]}} =
               SessionClient.drive(
                 driver1,
                 {:composer,
                  {:attach_images, 0, draft,
                   [
                     %{
                       object_id: 1,
                       number: 1,
                       name: "reattach.png",
                       media_type: "image/png",
                       bytes: @png_bytes
                     }
                   ]}}
               )

      # Verify RemoteAPI.read_image_bytes/4 auth, non-image, and 5 MB cap enforcement across nodes.
      assert {:ok, @png_bytes} =
               :erpc.call(server, RemoteAPI, :read_image_bytes, [
                 record,
                 token,
                 session,
                 image.reference
               ])

      assert {:error, :unauthorized} =
               :erpc.call(server, RemoteAPI, :read_image_bytes, [
                 record,
                 "bad-token",
                 session,
                 image.reference
               ])

      assert {:error, :stale_target} =
               :erpc.call(server, RemoteAPI, :read_image_bytes, [
                 record,
                 token,
                 self(),
                 image.reference
               ])

      {:ok, remote_store} = :erpc.call(server, Session, :artifact_store, [session])

      {:ok, text_ref, _key} =
        :erpc.call(server, DraftAttachment, :capture_bytes, [
          remote_store,
          "not an image",
          "text/plain"
        ])

      assert {:error, :invalid_image_reference} =
               :erpc.call(server, RemoteAPI, :read_image_bytes, [record, token, session, text_ref])

      %Reference{} = image_ref = image.reference

      legacy_png =
        <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, :binary.copy(<<0x42>>, 4_457_523 - 8)::binary>>

      {:ok, legacy_stored, _key} =
        :erpc.call(server, DraftAttachment, :capture_bytes, [
          remote_store,
          legacy_png,
          "image/png"
        ])

      assert {:ok, ^legacy_png} =
               :erpc.call(server, RemoteAPI, :read_image_bytes, [
                 record,
                 token,
                 session,
                 legacy_stored
               ])

      oversized = %Reference{image_ref | bytes: ImageInput.max_stored_bytes() + 1}

      assert {:error, :image_too_large} =
               :erpc.call(server, RemoteAPI, :read_image_bytes, [
                 record,
                 token,
                 session,
                 oversized
               ])

      # Verify brokered ImageOpen.open writes a read-only local cache copy and opens it locally.
      expected_path = ImageOpen.path(image)
      _ = File.rm(expected_path)
      on_exit(fn -> File.rm(expected_path) end)

      Minga.Platform.Stub.notify_open_file(self())
      assert :ok = ImageOpen.open(session, image, driver1)
      assert_receive {:platform_open_file, ^expected_path}
      assert File.read!(expected_path) == @png_bytes
      assert {:ok, %{access: :read}} = File.stat(expected_path)

      # Detach driver1, disconnect the node, and prove zero implicit dialing on reads and Emit skips doomed fetches.
      assert :ok = SessionClient.drive(driver1, :detach)
      assert true == Node.disconnect(server)
      refute server in Node.list(:connected)

      assert {:error, :destination_changed} =
               SessionClient.read_image_bytes(session, image.reference, nil)

      assert {:error, "the remote conversation is disconnected"} =
               ImageOpen.open(session, image, nil)

      refute server in Node.list(:connected)

      # InlineObjects refuses opening on a disconnected remote conversation without dialing.
      local_buf = start_supervised!({Buffer, content: marker}, id: {:open_disc_buf, record})
      Buffer.move_to(local_buf, {0, 0})
      disc_images = DraftImages.new() |> DraftImages.put(1, image)

      disc_ui =
        UIState.new()
        |> UIState.attach_prompt_buffer(local_buf)
        |> UIState.restore_draft_images(disc_images)

      disc_ui =
        UIState.project_draft_save(disc_ui, %DraftSave{
          target: {session, record},
          buffer: local_buf,
          request: {:ready, 1, nil}
        })

      disc_state =
        %EditorState{
          frontend: %MingaEditor.State.Frontend{
            port_manager: self(),
            capabilities: %Capabilities{frontend_type: :native_gui, semantic_ui: true},
            rendering: :disabled
          },
          workspace: %MingaEditor.Session.State{agent_ui: disc_ui}
        }
        |> Conversations.open(
          Conversation.new(record, disc_ui)
          |> Conversation.attach(session)
          |> Conversation.set_remote_session(
            RemoteSession.new("fixture", record, :disconnected, 0)
          )
        )
        |> Conversations.remember(record)

      refused_open = InlineObjects.run(disc_state, 1, :open)

      assert refused_open.shell_runtime.state.notice.message ==
               "Can't open Image 1: the remote conversation is disconnected"

      refute server in Node.list(:connected)

      # Start a real Frontend.Manager and emit while disconnected: Emit skips doomed remote fetches.
      {manager, fake_port} = start_test_frontend_manager()
      composer_win_id = PromptRenderWindow.prompt_window_id()

      inline_obj = %InlineObject{
        start_col: 0,
        end_col: 10,
        kind: :image,
        object_id: 1,
        label: "[Image 1]",
        accessibility_label: "Image 1, reattach.png"
      }

      frame =
        MingaEditor.RenderPipeline.TestHelpers.build_frame_with_window(
          MingaEditor.RenderPipeline.TestHelpers.base_state(port_manager: manager),
          viewport_top: 0
        )

      frame = %{
        frame
        | windows: [
            %RenderWindow{
              window_id: 1,
              content_kind: :buffer,
              rect: {0, 0, 80, 20},
              rows: [
                %RenderRow{
                  row_id: RenderRow.stable_id(:normal, 0),
                  row_type: :normal,
                  buf_line: 0,
                  text: "buffer",
                  spans: [
                    %RenderSpan{start_col: 0, end_col: 6, fg: 0xBBC2CF, bg: 0x282C34, attrs: 0}
                  ]
                }
              ],
              cursor_row: 0,
              cursor_col: 0,
              cursor_shape: :block
            },
            %RenderWindow{
              window_id: composer_win_id,
              content_kind: :buffer,
              rect: {0, 20, 80, 4},
              rows: [],
              cursor_row: 0,
              cursor_col: 0,
              cursor_shape: :beam
            }
          ]
      }

      emit_ctx = fn active_driver, images_table, seq ->
        base = MingaEditor.RenderPipeline.TestHelpers.base_state(port_manager: manager)
        %MingaEditor.State.Frontend{} = base_frontend = base.frontend

        base = %{
          base
          | frontend: %MingaEditor.State.Frontend{
              base_frontend
              | capabilities: %Capabilities{frontend_type: :native_gui, semantic_ui: true}
            }
        }

        ctx = Context.from_editor_state(base)

        frame_intent = %{
          ctx.intent.frame
          | port_manager: manager,
            active_remote_driver: active_driver
        }

        agent_ui = %{
          panel: %{draft_images: images_table},
          draft_save: %DraftSave{
            target: {session, record},
            buffer: self(),
            request: {:ready, 1, nil}
          }
        }

        %{
          ctx
          | intent: %{ctx.intent | frame: frame_intent},
            workspace: %{ctx.workspace | agent_ui: agent_ui},
            prompt: %{window: %{rows: [%{inline_objects: [inline_obj]}]}},
            frame_seq: seq,
            gui?: true,
            acknowledgement_required?: false
        }
      end

      op_asset_put = Opcodes.asset_put()

      {caches_disconnected, _font, _admission} =
        Emit.emit(frame, emit_ctx.(nil, disc_images, 1), nil, %Caches{})

      assert caches_disconnected.last_synced_assets == {[image.sha256], session, nil}
      send(manager, {fake_port, {:data, <<0x0A, 0::32, 1::32>>}})
      refute_receive {:port_written, <<^op_asset_put, _::binary>>}, 100
      refute server in Node.list(:connected)

      # Reconnect and reattach to the SAME surviving remote session pid with a fresh driver.
      assert true == Node.connect(server)
      register_connected_peer("fixture", server)
      row2 = ConnectionManager.connected("fixture")

      assert {:ok, driver2, _attached} =
               SessionClient.attach_editor(self(), record, session, token, 0, nil, nil, row2)

      Attachment.commit(driver2)
      endpoint2 = driver2.pid
      assert_receive {:remote_agent_authority_ready, ^endpoint2, ^session}
      refute driver2.pid == driver1.pid

      # Restoring the saved draft from the surviving remote session restores draft images.
      assert {:ok, 1, %DraftSnapshot{text: ^draft_text, images: restored_images} = saved_draft} =
               SessionClient.drive(driver2, {:composer, :read})

      assert {:ok, restored_img} = DraftImages.fetch(restored_images, 1)
      assert restored_img.sha256 == image.sha256
      assert {:ok, restored_ui} = PromptBuffer.restore_draft(UIState.new(), saved_draft)
      assert {:ok, ^restored_img} = DraftImages.fetch(restored_ui.panel.draft_images, 1)

      # Emit with the new driver retries the thumbnail fetch automatically and delivers asset_put!
      {caches_reconnected, _font, _admission} =
        Emit.emit(
          frame,
          emit_ctx.(driver2, restored_ui.panel.draft_images, 2),
          nil,
          caches_disconnected
        )

      assert caches_reconnected.last_synced_assets == {[image.sha256], session, driver2.pid}
      assert_receive {:port_written, <<^op_asset_put, _::binary>> = put_cmd}
      assert put_cmd =~ image.sha256
      assert put_cmd =~ @png_bytes

      # Reattaching while an older driver's thumbnail read is still pending supersedes it immediately
      # and ignores any late failure from the superseded read.
      {supersede_mgr, supersede_port} = start_test_frontend_manager()
      sha = image.sha256

      supersede_ctx = fn active_driver, seq ->
        base_ctx = emit_ctx.(active_driver, restored_ui.panel.draft_images, seq)

        %{
          base_ctx
          | intent: %{
              base_ctx.intent
              | frame: %{base_ctx.intent.frame | port_manager: supersede_mgr}
            }
        }
      end

      assert :ok = :erpc.call(server, :sys, :suspend, [remote_store])

      driver3 =
        try do
          {caches_stalled, _font, _admission} =
            Emit.emit(frame, supersede_ctx.(driver2, 1), nil, %Caches{})

          send(supersede_mgr, {supersede_port, {:data, <<0x0A, 0::32, 1::32>>}})

          assert %{^sha => {old_load_ref, {^session, ^endpoint2}}} =
                   Call.state(supersede_mgr).asset_channel.in_flight

          refute_receive {:port_written, <<^op_asset_put, _::binary>>}, 50

          # Detach driver2 and reattach driver3 while driver2's thumbnail read is still pending.
          assert :ok = SessionClient.drive(driver2, :detach)

          assert %{^sha => {^old_load_ref, {^session, ^endpoint2}}} =
                   Call.state(supersede_mgr).asset_channel.in_flight

          assert {:ok, driver3, _attached} =
                   SessionClient.attach_editor(self(), record, session, token, 0, nil, nil, row2)

          Attachment.commit(driver3)
          endpoint3 = driver3.pid
          assert_receive {:remote_agent_authority_ready, ^endpoint3, ^session}
          refute endpoint3 == endpoint2

          {caches_superseded, _font, _admission} =
            Emit.emit(frame, supersede_ctx.(driver3, 2), nil, caches_stalled)

          assert caches_superseded.last_synced_assets == {[sha], session, endpoint3}

          assert %{^sha => {new_load_ref, {^session, ^endpoint3}}} =
                   Call.state(supersede_mgr).asset_channel.in_flight

          refute new_load_ref == old_load_ref

          # A stale failure from driver2's superseded load must not clear driver3's active load.
          send(supersede_mgr, {:asset_bytes_failed, old_load_ref, sha})

          assert %{^sha => {^new_load_ref, {^session, ^endpoint3}}} =
                   Call.state(supersede_mgr).asset_channel.in_flight

          # Resuming the ArtifactStore lets driver3's superseded load deliver asset_put directly.
          assert :ok = :erpc.call(server, :sys, :resume, [remote_store])

          assert_receive {:port_written, <<^op_asset_put, _::binary>> = recovered_put}
          assert recovered_put =~ sha
          assert recovered_put =~ @png_bytes

          # When the remote ArtifactStore stalls past its call timeout, brokered reads and Open image report timeout.
          assert :ok = :erpc.call(server, :sys, :suspend, [remote_store])

          read_task =
            Task.async(fn ->
              SessionClient.read_image_bytes(session, image.reference, driver3)
            end)

          open_task =
            Task.async(fn -> ImageOpen.open(session, image, driver3) end)

          assert {:error, :timeout} = Task.await(read_task, 15_000)

          assert {:error, "reading the image from the remote server timed out"} =
                   Task.await(open_task, 15_000)

          driver3
        after
          :erpc.call(server, :sys, :resume, [remote_store])
        end

      # Mixed-version v2 peer without read_image_bytes/4 returns :unsupported and a clear open error.
      strip_remote_api_function(server, :read_image_bytes, 4)

      assert {:error, :unsupported} =
               SessionClient.read_image_bytes(session, image.reference, driver3)

      assert {:error, "the remote server needs an upgrade to open images"} =
               ImageOpen.open(session, image, driver3)
    end

    defp strip_remote_api_function(server, fun_name, arity) do
      {MingaAgent.RemoteAPI, beam_binary, _beam_path} =
        :erpc.call(server, :code, :get_object_code, [MingaAgent.RemoteAPI])

      {:ok, {MingaAgent.RemoteAPI, [{:abstract_code, {:raw_abstract_v1, forms}}]}} =
        :beam_lib.chunks(beam_binary, [:abstract_code])

      legacy_forms =
        forms
        |> Enum.reject(fn
          {:function, _, ^fun_name, ^arity, _} -> true
          {:attribute, _, :spec, {{^fun_name, ^arity}, _}} -> true
          _other -> false
        end)
        |> Enum.map(fn
          {:attribute, line, :export, exports} ->
            {:attribute, line, :export, Enum.reject(exports, &(&1 == {fun_name, arity}))}

          other ->
            other
        end)

      {:ok, MingaAgent.RemoteAPI, legacy_binary} =
        :compile.forms(legacy_forms, [:nowarn_unused_vars])

      assert {:module, MingaAgent.RemoteAPI} =
               :erpc.call(server, :code, :load_binary, [
                 MingaAgent.RemoteAPI,
                 ~c"legacy_remote_api_no_images.ex",
                 legacy_binary
               ])

      assert :ok = ConnectionManager.check_remote_api_version(server)
    end

    defp start_test_frontend_manager do
      alias Minga.Protocol.Opcodes
      alias MingaEditor.Frontend.Manager

      test_pid = self()

      opener = fn _spec, _opts ->
        endpoint = make_ref()
        send(test_pid, {:fake_port, endpoint})
        endpoint
      end

      commander = fn
        _port, <<0x63, _epoch::32>>, [:nosuspend] ->
          true

        _port, batch, [:nosuspend] ->
          send(test_pid, {:port_written, batch})
          true
      end

      name = :"remote_img_mgr_#{System.unique_integer([:positive])}"

      pid =
        start_supervised!(
          {Manager,
           name: name,
           renderer_path: "/nonexistent",
           port_mode: :connected,
           conn_epoch: 1,
           port_opener: opener,
           port_commander: commander,
           output_retry_ms: 5},
          id: name
        )

      assert_receive {:fake_port, port}
      capabilities = <<0, 2, 1, 0, 0, 0, 1, 1, 64 * 1024 * 1024::32, 0::32, 0::32>>
      version = Opcodes.protocol_version()
      ready = <<0x03, 80::16, 24::16, 2, 20, capabilities::binary, version::16, 0::8, 1::32>>
      send(pid, {port, {:data, ready}})
      assert Manager.ready?(pid)
      assert Call.state(pid).ready
      {pid, port}
    end
  end

  defp retina_noisy_png(width, height) do
    row_bytes = width * 3

    scanlines =
      for _y <- 0..(height - 1), into: <<>> do
        <<0, :crypto.strong_rand_bytes(row_bytes)::binary>>
      end

    ihdr = <<width::32, height::32, 8, 2, 0, 0, 0>>
    idat = :zlib.compress(scanlines)

    <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A>> <>
      png_chunk("IHDR", ihdr) <>
      png_chunk("IDAT", idat) <>
      png_chunk("IEND", <<>>)
  end

  defp png_chunk(type, data) do
    crc = :erlang.crc32([type, data])
    <<byte_size(data)::32, type::binary-size(4), data::binary, crc::32>>
  end
end
