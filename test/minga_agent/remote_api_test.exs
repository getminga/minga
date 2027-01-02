defmodule MingaAgent.RemoteAPITest do
  # RemoteAPI is fixed to the global SessionManager, so this test cannot isolate manager state.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Minga.Test.Call
  alias MingaAgent.DraftSnapshot
  alias MingaAgent.RemoteAPI
  alias MingaAgent.RemoteAPI.SessionInfo
  alias MingaAgent.Session
  alias MingaAgent.Session.Continuation
  alias MingaAgent.Session.Transcript.Entry
  alias MingaAgent.SessionListing
  alias MingaAgent.SessionManager
  alias MingaAgent.SessionMetadata
  alias MingaAgent.SessionStore
  alias MingaAgent.TurnUsage

  @moduletag :tmp_dir

  test "authorization accepts only the manager-owned session token", %{tmp_dir: dir} do
    session_id = "remote-api-auth-#{System.unique_integer([:positive])}"

    assert {:ok, ^session_id, _pid} =
             SessionManager.start_session(session_id: session_id, session_store_dir: dir)

    on_exit(fn -> SessionManager.stop_session(session_id) end)

    assert {:ok, token} = SessionManager.session_token(session_id)
    assert :ok = RemoteAPI.authorize(session_id, token)
    assert {:error, :unauthorized} = RemoteAPI.authorize(session_id, "invalid-token")
  end

  test "retained history requires the live session token and returns bounded original text", %{
    tmp_dir: dir
  } do
    assert {:ok, %SessionInfo{session_id: id, pid: pid, token: token}} =
             RemoteAPI.start_session(provider: Minga.Test.StubProvider, session_store_dir: dir)

    on_exit(fn -> SessionManager.stop_session(id) end)
    assert %{connection: %{target: target}} = Session.editor_snapshot(pid)
    :ok = Session.add_system_message(pid, "retained\noriginal 界")

    assert {:error, :unauthorized} =
             RemoteAPI.transcript_history_before(target, "invalid-token", target, :tail, 1)

    assert {:ok, _cursor,
            [%Entry{id: entry_id, message: {:system, "retained\noriginal 界", :info}}], true} =
             RemoteAPI.transcript_history_before(target, token, target, :tail, 1)

    assert {:ok, %{transcript: {nil, {:replace, :changed, snapshot, _counts}}}} =
             RemoteAPI.attach(id, token, self())

    assert Enum.any?(snapshot.entries, fn
             %Entry{id: ^entry_id, message: {:system, "retained\noriginal 界", :info}} -> true
             _other -> false
           end)
  end

  test "only the current driver of the original Session can restore or replace its draft", %{
    tmp_dir: dir
  } do
    assert {:ok, %SessionInfo{session_id: id, pid: session, token: token}} =
             RemoteAPI.start_session(provider: Minga.Test.StubProvider, session_store_dir: dir)

    on_exit(fn -> SessionManager.stop_session(id) end)

    assert {:ok, %{role: :driver}} =
             RemoteAPI.attach(id, token, self(), role: :driver, questions?: true)

    assert_receive {:agent_question_attachment, ^session, first_receipt}
    first = {self(), first_receipt}
    draft = %DraftSnapshot{text: "Unsent 行", cursor: {0, 7}, attachments: [], paste_blocks: []}

    assert {:error, :unauthorized} =
             RemoteAPI.composer(id, "invalid-token", session, first, :read)

    assert {:error, :stale_target} = RemoteAPI.composer(id, token, self(), first, :read)
    assert {:ok, 0, nil} = RemoteAPI.composer(id, token, session, first, :read)

    assert {:error, :invalid_draft_operation} =
             RemoteAPI.composer(id, token, session, first, {:save, -1, draft})

    assert {:ok, 1} = RemoteAPI.composer(id, token, session, first, {:save, 0, draft})
    refute Enum.any?(Session.messages(session), &match?({:user, _}, &1))

    assert :ok = RemoteAPI.detach(id, token, first)

    assert {:ok, %{role: :driver}} =
             RemoteAPI.attach(id, token, self(), role: :driver, questions?: true)

    assert_receive {:agent_question_attachment, ^session, second_receipt}
    second = {self(), second_receipt}
    assert {:error, :not_driver} = RemoteAPI.composer(id, token, session, first, :read)

    assert {:error, :not_driver} =
             RemoteAPI.composer(id, token, session, first, {:save, 1, nil})

    assert {:ok, 1, ^draft} = RemoteAPI.composer(id, token, session, second, :read)
  end

  test "a Continue queued by a detached driver cannot resume the stopped request", %{tmp_dir: dir} do
    assert {:ok, %SessionInfo{session_id: id, pid: session, token: token}} =
             RemoteAPI.start_session(
               provider: Minga.Test.SessionSlowMockProvider,
               session_store_dir: dir
             )

    on_exit(fn -> SessionManager.stop_session(id) end)

    assert {:ok, %{role: :driver}} =
             RemoteAPI.attach(id, token, self(), role: :driver, questions?: true)

    assert_receive {:agent_question_attachment, ^session, receipt}
    first = {self(), receipt}
    assert :ok = RemoteAPI.send_prompt(id, token, self(), "Start work")
    assert %{stop_target: {^id, _request} = target} = Session.editor_snapshot(session)
    assert :ok = Session.stop_turn(session, target)
    assert %{continue_target: ^target} = Session.editor_snapshot(session)

    assert {:error, :unauthorized} =
             RemoteAPI.continue_stopped(session, "invalid-token", first, target)

    assert {:error, :stale_turn} =
             RemoteAPI.continue_stopped(self(), token, first, target)

    assert :ok = RemoteAPI.detach(id, token, first)
    assert {:error, :not_driver} = RemoteAPI.continue_stopped(session, token, first, target)
    assert Session.status(session) == :stopped

    assert {:ok, %{role: :driver}} =
             RemoteAPI.attach(id, token, self(), role: :driver, questions?: true)

    assert_receive {:agent_question_attachment, ^session, new_receipt}
    second = {self(), new_receipt}
    assert {:error, :not_driver} = RemoteAPI.continue_stopped(session, token, first, target)

    assert {:error, :stale_turn} =
             RemoteAPI.continue_stopped(session, token, second, {id, "old request"})

    assert %{status: :stopped, continue_target: ^target} = Session.editor_snapshot(session)
    assert :ok = RemoteAPI.continue_stopped(session, token, second, target)

    assert %{stop_target: {^id, _request} = resumed, continue_target: nil} =
             Session.editor_snapshot(session)

    refute resumed == target
  end

  test "remote reattachment reconciles the exact durable queue receipt without resending", %{
    tmp_dir: dir
  } do
    assert {:ok, %SessionInfo{session_id: id, pid: session, token: token}} =
             RemoteAPI.start_session(
               provider: Minga.Test.SessionSlowMockProvider,
               session_store_dir: dir
             )

    on_exit(fn -> SessionManager.stop_session(id) end)

    assert {:ok, %{role: :driver}} =
             RemoteAPI.attach(id, token, self(), role: :driver, questions?: true)

    assert_receive {:agent_question_attachment, ^session, first_receipt}
    first = {self(), first_receipt}
    assert :ok = Session.send_prompt(session, "Hold the active turn")
    assert {:ok, {^id, request, sequence} = target} = Session.queue_target(session, id)

    text = "A queued follow-up"
    submission = String.duplicate("q", 24)
    draft = %DraftSnapshot{text: text, cursor: {0, 0}, attachments: [], paste_blocks: []}
    assert {:ok, 1} = RemoteAPI.composer(id, token, session, first, {:save, 0, draft})

    wrong =
      {:queue, {"other-record", request, sequence}, :follow_up, {1, submission, [], text}, text}

    assert {:error, :stale_target} = RemoteAPI.composer(id, token, session, first, wrong)
    assert {[], []} = Session.get_queued_messages(session)
    assert {:ok, 1, ^draft} = SessionStore.read_presentation(id, dir)

    op = {:queue, target, :follow_up, {1, submission, [], text}, text}

    assert {:ok, {^sequence, ^submission, :follow_up, 2} = receipt} =
             RemoteAPI.composer(id, token, session, first, op)

    assert :ok = RemoteAPI.detach(id, token, first)

    assert {:ok, %{role: :driver}} =
             RemoteAPI.attach(id, token, self(), role: :driver, questions?: true)

    assert_receive {:agent_question_attachment, ^session, renewed_receipt}
    renewed = {self(), renewed_receipt}
    reconcile = {:reconcile_queue, sequence, submission, 1}
    assert {:error, :not_driver} = RemoteAPI.composer(id, token, session, first, reconcile)
    assert {:ok, ^receipt} = RemoteAPI.composer(id, token, session, renewed, reconcile)

    confirm = {:confirm_queue_receipt, receipt}
    assert :ok = RemoteAPI.detach(id, token, renewed)
    assert {:error, :not_driver} = RemoteAPI.composer(id, token, session, renewed, confirm)
    assert {[], [^text]} = Session.get_queued_messages(session)

    assert {:ok, %{role: :driver}} =
             RemoteAPI.attach(id, token, self(), role: :driver, questions?: true)

    assert_receive {:agent_question_attachment, ^session, latest_receipt}
    latest = {self(), latest_receipt}
    assert {:ok, ^receipt} = RemoteAPI.composer(id, token, session, latest, reconcile)

    assert :ok = RemoteAPI.composer(id, token, session, latest, confirm)
    assert :ok = RemoteAPI.composer(id, token, session, latest, confirm)

    assert {:ok, 2, nil} = SessionStore.read_presentation(id, dir)
    assert {[], [^text]} = Session.get_queued_messages(session)

    assert {:error, :queue_receipt_unconfirmed} =
             RemoteAPI.composer(id, token, session, latest, reconcile)

    withdraw = {:withdraw_queued_input, {sequence, 1}}
    assert {:error, :not_driver} = RemoteAPI.composer(id, token, session, first, :read_queue)
    assert {:error, :not_driver} = RemoteAPI.composer(id, token, session, first, withdraw)

    assert {:error, :not_driver} =
             RemoteAPI.composer(id, token, session, first, :read_queue_contents)

    assert {:ok, %{pending: [%{identity: {^sequence, 1}, preview: ^text}], removed: []}} =
             RemoteAPI.composer(id, token, session, latest, :read_queue_contents)

    newer = %{draft | text: "Keep the new draft"}
    assert {:ok, 3} = RemoteAPI.composer(id, token, session, latest, {:save, 2, newer})
    read = {:read_queued_input_text, {sequence, 1}}
    replacement = "Corrected first line\nWith another line"
    edit = {:edit_queued_input, {sequence, 1}, replacement}
    assert {:error, :not_driver} = RemoteAPI.composer(id, token, session, first, edit)
    assert {:ok, ^text} = RemoteAPI.composer(id, token, session, latest, read)
    assert :ok = RemoteAPI.composer(id, token, session, latest, edit)
    assert {:error, :stale_queue_revision} = RemoteAPI.composer(id, token, session, latest, read)
    assert {[], [^replacement]} = Session.get_queued_messages(session)

    assert {:error, :stale_queue_revision} =
             RemoteAPI.composer(id, token, session, latest, withdraw)

    withdraw = {:withdraw_queued_input, {sequence, 2}}
    assert {:ok, 0} = RemoteAPI.composer(id, token, session, latest, withdraw)

    assert {:ok, %{pending: [], removed: [%{identity: {^sequence, 2}, preview: ^replacement}]}} =
             RemoteAPI.composer(id, token, session, latest, :read_queue_contents)

    assert {:error, :already_consumed} = RemoteAPI.composer(id, token, session, latest, withdraw)
    assert {:ok, 3, ^newer} = SessionStore.read_presentation(id, dir)
  end

  test "ordinary remote send clears its saved draft before acknowledging and can be reconciled after reattach",
       %{tmp_dir: dir} do
    assert {:ok, %SessionInfo{session_id: id, pid: session, token: token}} =
             RemoteAPI.start_session(provider: Minga.Test.StubProvider, session_store_dir: dir)

    on_exit(fn -> SessionManager.stop_session(id) end)

    assert {:ok, %{role: :driver}} =
             RemoteAPI.attach(id, token, self(), role: :driver, questions?: true)

    assert_receive {:agent_question_attachment, ^session, receipt}
    authority = {self(), receipt}
    text = "A persistent composer draft"
    draft = %DraftSnapshot{text: text, cursor: {0, 0}, attachments: [], paste_blocks: []}
    submission_id = String.duplicate("a", 24)
    assert {:ok, 1} = RemoteAPI.composer(id, token, session, authority, {:save, 0, draft})

    assert {:ok, 2} =
             RemoteAPI.composer(
               id,
               token,
               session,
               authority,
               {:submit, 1, submission_id, [], text}
             )

    assert :ok = RemoteAPI.detach(id, token, authority)

    assert {:ok, %{role: :driver}} =
             RemoteAPI.attach(id, token, self(), role: :driver, questions?: true)

    assert_receive {:agent_question_attachment, ^session, new_receipt}
    renewed = {self(), new_receipt}
    assert {:ok, 2, nil} = RemoteAPI.composer(id, token, session, renewed, :read)

    assert {:admitted, 2} =
             RemoteAPI.composer(
               id,
               token,
               session,
               renewed,
               {:reconcile_submission, 1, submission_id}
             )

    assert {:error, :admission_unconfirmed} =
             RemoteAPI.composer(
               id,
               token,
               session,
               renewed,
               {:reconcile_submission, 1, String.duplicate("b", 24)}
             )

    refuted_id = String.duplicate("c", 24)
    assert {:ok, 3} = RemoteAPI.composer(id, token, session, renewed, {:save, 2, draft})

    assert {:not_admitted, 4} =
             RemoteAPI.composer(
               id,
               token,
               session,
               renewed,
               {:reconcile_submission, 3, refuted_id}
             )

    assert {:error, {:stale_draft_revision, 4}} =
             RemoteAPI.composer(id, token, session, renewed, {:submit, 3, refuted_id, [], text})

    assert {:ok, 4, ^draft} = RemoteAPI.composer(id, token, session, renewed, :read)

    assert Enum.count(Session.messages(session), &match?({:user, ^text}, &1)) == 1
  end

  test "an admitted remote prompt survives provider dispatch crash without disclosing the call",
       %{tmp_dir: dir} do
    assert {:ok, %SessionInfo{session_id: id, pid: session, token: token}} =
             RemoteAPI.start_session(
               provider: Minga.Test.StubProvider,
               provider_opts: [send_prompt_result: :raise_on_send],
               session_store_dir: dir
             )

    on_exit(fn -> SessionManager.stop_session(id) end)
    text = "private remote composer sentinel 723535"
    draft = %DraftSnapshot{text: text, cursor: {0, 0}, attachments: [], paste_blocks: []}
    submission_id = String.duplicate("d", 24)

    assert {:ok, %{role: :driver}} =
             RemoteAPI.attach(id, token, self(), role: :driver, questions?: true)

    assert_receive {:agent_question_attachment, ^session, receipt}
    authority = {self(), receipt}
    assert {:ok, 1} = RemoteAPI.composer(id, token, session, authority, {:save, 0, draft})

    log =
      capture_log(fn ->
        monitor = Process.monitor(session)

        assert {:error, {:remote_unavailable, {:remote_composer_failed, :error}}} =
                 RemoteAPI.composer(
                   id,
                   token,
                   session,
                   authority,
                   {:submit, 1, submission_id, [], text}
                 )

        assert_receive {:DOWN, ^monitor, :process, ^session, {:remote_composer_failed, :error}}
      end)

    assert log =~ "remote_composer"
    refute log =~ text
    refute log =~ inspect(receipt)
    assert {:ok, 2, nil} = SessionStore.read_presentation(id, dir)
    assert {:admitted, 2} = SessionStore.composer_admission(id, 1, submission_id, dir, [])
  end

  test "start_session preserves the healthy metadata contract", %{tmp_dir: dir} do
    assert {:ok,
            %SessionInfo{
              session_id: session_id,
              pid: pid,
              token: token,
              metadata: %SessionMetadata{} = metadata,
              details: {:available, metadata}
            }} =
             RemoteAPI.start_session(
               provider: Minga.Test.StubProvider,
               session_store_dir: dir
             )

    on_exit(fn -> SessionManager.stop_session(session_id) end)

    assert metadata.id == session_id
    assert is_pid(pid)
    assert is_binary(token)
  end

  test "start_or_get_for_workdir preserves the healthy metadata contract", %{tmp_dir: dir} do
    workdir = Path.join(dir, "project")

    assert {:ok,
            %SessionInfo{
              session_id: session_id,
              metadata: %SessionMetadata{workdir: ^workdir} = metadata,
              details: {:available, metadata}
            }} =
             RemoteAPI.start_or_get_for_workdir(workdir,
               provider: Minga.Test.StubProvider,
               session_store_dir: dir
             )

    on_exit(fn -> SessionManager.stop_session(session_id) end)
    assert metadata.id == session_id
  end

  test "attach preserves complete metadata for a healthy session", %{tmp_dir: dir} do
    assert {:ok, %SessionInfo{session_id: session_id, token: token, metadata: metadata}} =
             RemoteAPI.start_session(
               provider: Minga.Test.StubProvider,
               session_store_dir: dir
             )

    on_exit(fn -> SessionManager.stop_session(session_id) end)

    assert {:ok, result} =
             RemoteAPI.attach(session_id, token, self(), role: :driver)

    assert result.session_id == session_id
    assert result.metadata == metadata
  end

  test "listing preserves an unavailable registration without a second metadata query" do
    assert {:ok, %SessionInfo{session_id: session_id, pid: pid, token: token}} =
             RemoteAPI.start_session(provider: Minga.Test.StubProvider, persist?: false)

    on_exit(fn -> SessionManager.stop_session(session_id) end)

    owner = self()
    probe = make_ref()

    hook = fn
      acc, {:in, {:"$gen_call", _from, :metadata}}, _name ->
        send(owner, {:metadata_read, probe})
        acc

      acc, _event, _name ->
        acc
    end

    :ok = :sys.install(pid, {probe, hook, nil}, Call.timeout())

    try do
      # The live Session's metadata conflicts with the Manager's registration.
      Call.replace_state(pid, &%{&1 | session_id: "different-id"})

      assert %SessionInfo{
               session_id: ^session_id,
               pid: ^pid,
               token: ^token,
               details: {:unavailable, :invalid_details},
               metadata: nil
             } = Enum.find(RemoteAPI.list_sessions(), &(&1.session_id == session_id))

      assert_receive {:metadata_read, ^probe}
      refute_received {:metadata_read, ^probe}
      assert {:ok, ^pid} = SessionManager.get_session(session_id)
    after
      Call.replace_state(pid, &%{&1 | session_id: session_id})
      :ok = :sys.remove(pid, probe, Call.timeout())
    end

    assert %SessionInfo{
             session_id: ^session_id,
             pid: ^pid,
             token: ^token,
             details: {:available, metadata}
           } = Enum.find(RemoteAPI.list_sessions(), &(&1.session_id == session_id))

    assert metadata.id == session_id
  end

  test "normalizes supported older records and rejects unsupported shapes" do
    now = DateTime.utc_now()

    metadata = %{
      id: "older",
      title: nil,
      model_name: "real-model",
      provider_name: "provider",
      created_at: now,
      last_message_at: now,
      message_count: 3,
      turn_count: 2,
      first_prompt: "prompt",
      cost: 0.1,
      status: :idle,
      workdir: "/tmp/project"
    }

    assert {:ok,
            %SessionInfo{
              session_id: "older",
              details: {:available, ^metadata}
            }} =
             SessionInfo.normalize(%{
               session_id: "older",
               pid: self(),
               token: "token",
               metadata: metadata
             })

    assert {:error, :unsupported_session_listing} =
             SessionInfo.normalize(%{session_id: "broken", pid: self(), token: "token"})

    assert {:ok, %SessionInfo{details: {:unavailable, :invalid_details}}} =
             SessionInfo.normalize(%{
               session_id: "registration",
               pid: self(),
               token: "token",
               metadata: struct!(MingaAgent.SessionMetadata, Map.put(metadata, :id, "other"))
             })

    assert {:ok, %SessionInfo{details: {:unavailable, :invalid_details}}} =
             SessionInfo.normalize(%{
               session_id: "registration",
               pid: self(),
               token: "token",
               metadata: Map.put(metadata, :id, "other")
             })
  end

  test "remote records keep unavailable registrations without reading their metadata" do
    for reason <- [:timeout, :unreachable] do
      pid = self()
      listing = SessionListing.unavailable("session", pid, reason)

      assert %SessionInfo{
               session_id: "session",
               pid: ^pid,
               token: "token",
               details: {:unavailable, ^reason},
               metadata: nil
             } = SessionInfo.from_listing(listing, "token")
    end

    assert {:error, :unsupported_session_listing} =
             SessionInfo.normalize(%{
               session_id: "session",
               pid: self(),
               token: "token",
               details: {:unavailable, {:noproc, {GenServer, :call, [self(), :metadata]}}}
             })
  end

  test "remote_api_version and status report daemon health and active task count", %{
    tmp_dir: dir
  } do
    assert is_integer(RemoteAPI.remote_api_version())
    assert RemoteAPI.remote_api_version() >= 1

    baseline = RemoteAPI.status()
    assert baseline.version == Minga.version()
    assert baseline.remote_api_version == RemoteAPI.remote_api_version()
    assert baseline.node == Node.self()
    assert baseline.draining? == false
    assert is_integer(baseline.active_tasks) and baseline.active_tasks >= 0
    assert is_integer(baseline.uptime_ms) and baseline.uptime_ms >= 0
    assert baseline.uptime_seconds >= 0

    assert {:ok, %SessionInfo{session_id: id, pid: pid}} =
             RemoteAPI.start_session(
               provider: Minga.Test.SessionSlowMockProvider,
               session_store_dir: dir
             )

    on_exit(fn -> SessionManager.stop_session(id) end)

    assert :ok = Session.send_prompt(pid, "Keep busy while status checks")
    during_turn = RemoteAPI.status()
    assert during_turn.active_tasks >= 1
    assert during_turn.session_count >= 1

    :ok = Minga.Test.SessionSlowMockProvider.proceed(Session.get_provider(pid))
  end

  test "subscribe_catalog streams real SessionStore mutations and stays silent during typing and draft autosaves",
       %{tmp_dir: dir} do
    session_id = "catalog-e2e-#{System.unique_integer([:positive])}"

    data = %{
      id: session_id,
      timestamp: "2026-12-27T12:00:00Z",
      last_message_at: "2026-12-27T12:00:00Z",
      title: "Initial title",
      model_name: "claude-sonnet-4",
      provider_name: "native",
      messages: [{:user, "Hello"}, {:assistant, "Hi"}],
      usage: TurnUsage.new(),
      continuation: Continuation.new()
    }

    on_exit(fn -> SessionStore.delete(session_id, dir) end)

    assert {:ok, %{ref: ref} = sub, {epoch, _initial_rev, []}} =
             RemoteAPI.subscribe_catalog(self(), config_dir: dir)

    on_exit(fn -> RemoteAPI.unsubscribe_catalog(sub) end)

    assert :ok = SessionStore.save(data, dir)
    assert_receive {:remote_catalog_delta, ^ref, {^epoch, rev1, [saved], []}}
    assert saved.id == session_id
    # Bare greeting prompts are skipped by default_title/1 so the saved title is preserved.
    assert saved.title == "Initial title"

    assert :ok = RemoteAPI.ack_catalog(sub, epoch, rev1)

    # Rename emits a compact upsert delta.
    assert {:ok, "Renamed title"} =
             SessionStore.rename_conversation(session_id, "Renamed title", dir, [])

    assert_receive {:remote_catalog_delta, ^ref, {^epoch, rev2, [renamed], []}}
    assert renamed.id == session_id
    assert renamed.custom_title == "Renamed title"
    assert :ok = RemoteAPI.ack_catalog(sub, epoch, rev2)

    # Archive emits a compact upsert delta.
    assert :ok = SessionStore.set_archived(session_id, true, dir, [])
    assert_receive {:remote_catalog_delta, ^ref, {^epoch, rev3, [archived], []}}
    assert archived.id == session_id
    assert archived.archived? == true
    assert :ok = RemoteAPI.ack_catalog(sub, epoch, rev3)

    # Typing / draft autosaves on an active conversation send zero catalog messages.
    draft1 = %DraftSnapshot{text: "h", cursor: {0, 1}, attachments: [], paste_blocks: []}
    draft2 = %DraftSnapshot{text: "he", cursor: {0, 2}, attachments: [], paste_blocks: []}
    assert {:ok, 1} = SessionStore.save_presentation(session_id, 0, draft1, dir)
    assert {:ok, 2} = SessionStore.save_presentation(session_id, 1, draft2, dir)
    Call.state(sub.pid)
    refute_receive {:remote_catalog_delta, _, _}, 50
    refute_receive {:remote_catalog_snapshot, _, _}, 50

    # Active session typing through RemoteAPI sends zero catalog messages.
    assert {:ok, %SessionInfo{session_id: live_id, pid: live_pid, token: token}} =
             RemoteAPI.start_session(provider: Minga.Test.StubProvider, session_store_dir: dir)

    on_exit(fn -> SessionManager.stop_session(live_id) end)

    assert {:ok, %{role: :driver}} =
             RemoteAPI.attach(live_id, token, self(), role: :driver, questions?: true)

    assert_receive {:agent_question_attachment, ^live_pid, receipt}
    authority = {self(), receipt}
    assert {:ok, 1} = RemoteAPI.composer(live_id, token, live_pid, authority, {:save, 0, draft1})
    assert {:ok, 2} = RemoteAPI.composer(live_id, token, live_pid, authority, {:save, 1, draft2})
    Call.state(sub.pid)
    refute_receive {:remote_catalog_delta, _, _}, 50
    refute_receive {:remote_catalog_snapshot, _, _}, 50

    # Delete emits a compact deleted_ids delta.
    assert :ok = SessionStore.delete(session_id, dir)
    assert_receive {:remote_catalog_delta, ^ref, {^epoch, _rev4, [], [^session_id]}}
  end

  test "subscribe_catalog and resync_catalog reconcile a persisted custom config_dir after catalog restart",
       %{tmp_dir: dir} do
    session_id = "catalog-reconnect-#{System.unique_integer([:positive])}"

    data = %{
      id: session_id,
      timestamp: "2026-12-27T12:00:00Z",
      last_message_at: "2026-12-27T12:00:00Z",
      title: "Persisted across restart",
      model_name: "claude-sonnet-4",
      provider_name: "native",
      messages: [{:user, "Persisted across restart"}, {:assistant, "Hi"}],
      usage: TurnUsage.new(),
      continuation: Continuation.new()
    }

    on_exit(fn -> SessionStore.delete(session_id, dir) end)
    assert :ok = SessionStore.save(data, dir)
    assert {old_epoch, old_rev} = MingaAgent.SessionCatalog.version(dir)

    assert :ok = Supervisor.terminate_child(Minga.Services.Independent, MingaAgent.SessionCatalog)

    assert {:ok, _pid} =
             Supervisor.restart_child(Minga.Services.Independent, MingaAgent.SessionCatalog)

    assert MingaAgent.SessionCatalog.version(dir) == nil

    assert {:ok, sub, {epoch1, 1, entries1}} =
             RemoteAPI.subscribe_catalog(self(),
               config_dir: dir,
               last_epoch: old_epoch,
               last_rev: old_rev
             )

    on_exit(fn -> RemoteAPI.unsubscribe_catalog(sub) end)
    assert epoch1 != old_epoch
    assert Enum.any?(entries1, &(&1.id == session_id and &1.title == "Persisted across restart"))

    assert :ok = Supervisor.terminate_child(Minga.Services.Independent, MingaAgent.SessionCatalog)

    assert {:ok, _pid} =
             Supervisor.restart_child(Minga.Services.Independent, MingaAgent.SessionCatalog)

    assert MingaAgent.SessionCatalog.version(dir) == nil
    assert {:ok, {epoch2, 1, entries2}} = RemoteAPI.resync_catalog(sub)
    assert epoch2 != epoch1
    assert Enum.any?(entries2, &(&1.id == session_id and &1.title == "Persisted across restart"))
  end

  test "detect_install_ownership/1 distinguishes tarball, headless package, and desktop package installs" do
    assert %{install_kind: :tarball, package_kind: nil, package_manager: nil} =
             RemoteAPI.detect_install_ownership(
               release_root: "/home/alice/.local/share/minga/server/0.5.0",
               os_type: {:unix, :linux}
             )

    assert %{
             install_kind: :package_manager,
             package_kind: :headless,
             package_manager: :dnf
           } =
             RemoteAPI.detect_install_ownership(
               release_root: "/usr/lib/minga",
               os_type: {:unix, :linux},
               gtk_present?: false,
               os_release: %{"id" => "fedora"}
             )

    assert %{
             install_kind: :package_manager,
             package_kind: :desktop,
             package_manager: :dnf
           } =
             RemoteAPI.detect_install_ownership(
               release_root: "/usr/lib/minga",
               os_type: {:unix, :linux},
               gtk_present?: true,
               os_release: %{"id" => "fedora"}
             )

    assert %{
             install_kind: :package_manager,
             package_kind: :headless,
             package_manager: :brew
           } =
             RemoteAPI.detect_install_ownership(
               release_root: "/opt/homebrew/Cellar/minga/0.5.0/libexec",
               os_type: {:unix, :darwin},
               gtk_present?: false
             )
  end

  test "read_image_bytes/4 enforces exact session authorization, image media type, and 5 MB cap",
       %{tmp_dir: dir} do
    alias MingaAgent.DraftAttachment
    alias MingaAgent.ImageInput
    alias MingaAgent.Tool.Output.Reference

    assert RemoteAPI.remote_api_version() == 2

    assert {:ok, %SessionInfo{session_id: id, pid: pid, token: token}} =
             RemoteAPI.start_session(provider: Minga.Test.StubProvider, session_store_dir: dir)

    on_exit(fn -> SessionManager.stop_session(id) end)

    png = <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, "brokered-image-bytes">>
    assert {:ok, store} = Session.artifact_store(pid)

    assert {:ok, %Reference{} = image_ref, _key} =
             DraftAttachment.capture_bytes(store, png, "image/png")

    assert {:ok, text_ref, _key} =
             DraftAttachment.capture_bytes(store, "plain text", "text/plain")

    assert {:ok, ^png} = RemoteAPI.read_image_bytes(id, token, pid, image_ref)
    assert {:error, :unauthorized} = RemoteAPI.read_image_bytes(id, "wrong-token", pid, image_ref)

    assert {:error, :not_found} =
             RemoteAPI.read_image_bytes("missing-session", token, pid, image_ref)

    assert {:error, :stale_target} = RemoteAPI.read_image_bytes(id, token, self(), image_ref)

    assert {:error, :invalid_image_reference} =
             RemoteAPI.read_image_bytes(id, token, pid, text_ref)

    assert {:error, :invalid_image_reference} =
             RemoteAPI.read_image_bytes(id, token, pid, :not_a_reference)

    zero_ref = %Reference{image_ref | bytes: 0}

    assert {:error, :invalid_image_reference} =
             RemoteAPI.read_image_bytes(id, token, pid, zero_ref)

    legacy_png =
      <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, :binary.copy(<<0x42>>, 4_457_523 - 8)::binary>>

    assert {:ok, legacy_stored_ref, _key} =
             DraftAttachment.capture_bytes(store, legacy_png, "image/png")

    assert {:ok, ^legacy_png} = RemoteAPI.read_image_bytes(id, token, pid, legacy_stored_ref)

    oversized_ref = %Reference{image_ref | bytes: ImageInput.max_stored_bytes() + 1}

    assert {:error, :image_too_large} =
             RemoteAPI.read_image_bytes(id, token, pid, oversized_ref)
  end
end
