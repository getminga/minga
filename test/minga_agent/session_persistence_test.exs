defmodule MingaAgent.SessionPersistenceTest do
  use Minga.Test.SessionCase, async: true
  alias Minga.Frontend.Adapter.GUI.AgentTranscriptEncoder
  alias Minga.Frontend.Adapter.GUI.AgentTranscriptSentState
  alias Minga.Test.Call
  alias Minga.Test.HandledObserver
  alias MingaAgent.ArtifactStore
  alias MingaAgent.ArtifactStore.CaptureSpec
  alias MingaAgent.ArtifactStores
  alias MingaAgent.Branch
  alias MingaAgent.Checklist
  alias MingaAgent.DraftSnapshot
  alias MingaAgent.EventLog
  alias MingaAgent.Memory
  alias MingaAgent.Providers.Native.ExecutionState
  alias MingaAgent.Session.Continuation
  alias MingaAgent.Session.Persistence
  alias MingaAgent.Session.FileChange
  alias MingaAgent.Session.JobLedger.Record, as: JobRecord
  alias MingaAgent.SessionManager
  alias MingaAgent.SessionManager.SessionStoppedEvent
  alias MingaAgent.Session.Outcome
  alias MingaAgent.ToolCall
  alias MingaAgent.Tool.Output
  alias MingaAgent.Tool.Output.Range
  alias MingaAgent.ToolApproval.Public
  alias MingaAgent.ToolApproval.Target
  alias MingaAgent.Test.NullEventLogBackend
  alias MingaAgent.Tools.JobOwner
  alias MingaAgent.TranscriptEntry
  alias MingaEditor.Agent.UIState.TranscriptProjection.Index
  alias ReqLLM.Context

  defmodule ClearJobBackend do
    @moduledoc false
    @behaviour MingaAgent.Tools.ProcessBackend

    @impl true
    def find(_pattern, _path, _opts, _exec_opts), do: {:error, "unsupported"}

    @impl true
    def grep(_pattern, _path, _opts, _exec_opts), do: {:error, "unsupported"}

    @impl true
    def shell("block", _cwd, _timeout_secs, opts) do
      send(Keyword.fetch!(opts, :observer), {:clear_job_started, self()})

      receive do
        :release ->
          Keyword.fetch!(opts, :on_exit_status).(0)
          {:ok, "job finished"}
      end
    end
  end

  defmodule RefusingRekeyManager do
    @moduledoc false
    use GenServer

    @spec start_link(keyword()) :: GenServer.on_start()
    def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

    @impl true
    def init(opts) do
      {:ok,
       %{
         observer: Keyword.fetch!(opts, :observer),
         commit_reply: Keyword.get(opts, :commit_reply, {:error, :stale_identity_reservation})
       }}
    end

    @impl true
    def handle_call({:reserve_session_identity, target_id}, _from, state) do
      {:reply, {:ok, {target_id, make_ref()}}, state}
    end

    def handle_call({:begin_session_identity_commit, _reservation}, _from, state) do
      {:reply, {:ok, {:staged, make_ref()}}, state}
    end

    def handle_call({:finish_session_identity_commit, _staged}, _from, state) do
      {:reply, state.commit_reply, state}
    end

    def handle_call({:abort_session_identity, reservation}, _from, state) do
      send(state.observer, {:aborted_reservation, reservation})
      {:reply, :ok, state}
    end

    @impl true
    def handle_info(_msg, state), do: {:noreply, state}
  end

  @journal Module.concat(__MODULE__, "Journal")
  @moduletag :share_session_artifacts

  setup_all do
    start_supervised!(
      {EventLog,
       name: @journal,
       db_dir: Minga.Test.TempDir.create!(),
       retention_sweep?: false,
       health_check: :none,
       store_backend: NullEventLogBackend}
    )

    :ok
  end

  setup do: %{tmp_dir: Minga.Test.TempDir.create!()}

  defp start_persistence_session(opts) do
    start_test_session(Keyword.merge(persistence_session_defaults(), opts))
  end

  defp persistence_session_defaults do
    [event_log_server: @journal, recover_interrupted_work?: false]
  end

  defp pinned_rows(session) do
    {:snapshot, snapshot} = Session.transcript_since(session, :snapshot)

    snapshot.entries
    |> Index.new(snapshot.pinned_ids, snapshot.count)
    |> Index.presentation_entries()
    |> Enum.flat_map(fn
      {{0, _ordinal}, {id, message, _style}} when is_integer(id) -> [{id, message}]
      {{0, _ordinal}, {:annotated, {id, message, _style}, _details}} -> [{id, message}]
      _entry -> []
    end)
  end

  defp open_legacy_picker_copy(session, source_id) do
    origin_id = Session.session_id(session)
    request = Session.request_copy_legacy_session(session, source_id, origin_id)
    assert {:reply, {:ok, copied_id}} = :gen_server.wait_response(request, wait_timeout())
    assert :ok = Session.load_session(session, copied_id, origin_id)
  end

  defp wire_transcript_rows(session) do
    {<<1, 0, _epoch::32, 0, _count::32, entries::binary>>, _details, _sent} =
      AgentTranscriptEncoder.encode_payload(
        {0, Session.messages_with_ids(session), false},
        %AgentTranscriptSentState{}
      )

    for <<id::32, size::32, body::binary-size(size) <- entries>>, do: {id, body}
  end

  # The session answers a read or a save inside the cast, after its store work on disk.
  # A call queued behind the cast returns only once that answer is in this mailbox.
  # No wall-clock deadline is involved.
  defp request_draft(session, record_id, operation) do
    ref = make_ref()
    :ok = Session.request_composer_draft(session, record_id, ref, operation)
    :sys.get_state(session, :infinity)
    assert_received {:composer_draft_result, ^session, ^record_id, ^ref, result}
    result
  end

  defp start_artifact_runtime(dir) do
    suffix = System.unique_integer([:positive])

    opts = [
      name: nil,
      root: Path.join(dir, "private-artifacts"),
      quota: Module.concat(__MODULE__, "PrivateArtifactQuota#{suffix}"),
      registry: Module.concat(__MODULE__, "PrivateArtifactRegistry#{suffix}"),
      store_supervisor: Module.concat(__MODULE__, "PrivateArtifactStores#{suffix}")
    ]

    start_supervised!({MingaAgent.ArtifactSupervisor, opts})
    {:ok, runtime} = MingaAgent.ArtifactSupervisor.runtime(opts)
    runtime
  end

  defp write_legacy_session_fixture(dir) do
    sessions_dir = SessionStore.sessions_dir(dir)
    File.mkdir_p!(sessions_dir)
    path = Path.join(sessions_dir, "legacy-session.json")

    source =
      JSON.encode!(%{
        "id" => "legacy-session",
        "timestamp" => "2026-01-01T00:00:00Z",
        "last_message_at" => "2026-01-01T00:00:00Z",
        "title" => "Legacy",
        "model_name" => "test-model",
        "provider_name" => "native",
        "messages" => [
          %{
            "type" => "user",
            "text" => "legacy prompt",
            "timestamp" => "2026-01-01T00:05:00Z"
          },
          %{"type" => "assistant", "text" => "legacy reply"}
        ],
        "usage" => %{},
        "memory" => nil
      })

    File.write!(path, source)
    {path, source}
  end

  describe "session persistence" do
    test "a saved draft can reopen before it has a conversation", %{tmp_dir: dir} do
      session =
        start_persistence_session(
          provider: Minga.Test.SessionMockProvider,
          persist?: true,
          session_store_dir: dir
        )

      {:ok, checklist} =
        Checklist.replace(Checklist.new(), 0, [
          %{"id" => "prior-task", "description" => "Only in the original conversation"}
        ])

      assert :ok =
               SessionStore.save(
                 %{
                   id: "original-record",
                   timestamp: DateTime.utc_now() |> DateTime.to_iso8601(),
                   model_name: "test-model",
                   messages: [{:user, "Original task"}],
                   usage: MingaAgent.TurnUsage.new(),
                   continuation: Continuation.new(),
                   checklist: checklist
                 },
                 dir
               )

      assert :ok = Session.load_session(session, "original-record")
      assert Session.editor_snapshot(session).checklist == checklist

      record_id = "unsent-record"
      draft = %DraftSnapshot{text: "not sent", cursor: {0, 8}, paste_blocks: [], attachments: []}
      assert {:ok, 1} = SessionStore.save_presentation(record_id, 0, draft, dir)
      assert :ok = Session.load_session(session, record_id)
      assert Session.session_id(session) == record_id
      assert [] = Session.messages(session)
      assert Session.editor_snapshot(session).checklist == Checklist.new()
      assert {:ok, %{checklist: ^checklist}} = SessionStore.load("original-record", dir)
      assert {:ok, 1, ^draft} = request_draft(session, record_id, :read)
      assert {:error, :enoent} = SessionStore.load(record_id, dir)
    end

    test "name, archive status, and composer draft stay with their record across replacement and restart",
         %{
           tmp_dir: dir
         } do
      session =
        start_persistence_session(
          provider: Minga.Test.SessionMockProvider,
          persist?: true,
          session_store_dir: dir
        )

      prompt = "Original task: " <> String.duplicate("x", 81)

      messages = [
        {:assistant, "Hello. What would you like to work on?"},
        {:user, prompt, []},
        {:thinking, "Measured reasoning", true, 3_400},
        {:assistant, ""},
        {:assistant, " \nSecond line"},
        {:user, "Follow-up"},
        {:assistant, "Later reply"}
      ]

      ids = [5, 40, 63, 90, 20, 75, 100]

      original = %{
        id: "titled-record",
        timestamp: "2026-11-01T00:00:00Z",
        title: "Previous derived title",
        model_name: "test-model",
        messages: messages,
        message_ids: ids,
        usage: MingaAgent.TurnUsage.new(),
        continuation: Continuation.new()
      }

      assert :ok = SessionStore.save(original, dir)
      assert :ok = Session.load_session(session, original.id)

      draft = %DraftSnapshot{
        text: "still unsent",
        cursor: {0, 12},
        paste_blocks: [],
        attachments: []
      }

      assert {:ok, 0, nil} = request_draft(session, original.id, :read)
      assert {:ok, 1} = request_draft(session, original.id, {:save, 0, draft})

      assert %{title: "Original task", first_prompt: ^prompt, message_count: 7, turn_count: 2} =
               Session.metadata(session)

      assert {:thinking, "Measured reasoning", true, 3_400} in Session.messages(session)

      displayed = Session.editor_snapshot(session).connection.target
      assert {:ok, "Release review"} = Session.rename_conversation(displayed, " Release review ")

      assert {:error, :invalid_session_title} =
               Session.rename_conversation(displayed, "first\nsecond")

      assert :ok = Session.set_archived(displayed, true)

      assert %{title: "Release review", archived?: true, status: :idle} =
               Session.metadata(session)

      unnamed = %{
        original
        | id: "unnamed-record",
          messages: [{:user, "Other task"}],
          message_ids: [1]
      }

      assert :ok = SessionStore.save(unnamed, dir)
      assert :ok = Session.load_session(session, unnamed.id)
      assert {:error, :stale_target} = Session.rename_conversation(displayed, "Incorrect target")
      assert %{title: "Other task", archived?: false} = Session.metadata(session)

      assert {:ok, %{messages: ^messages, message_ids: ^ids}} =
               SessionStore.load(original.id, dir)

      path = Path.join(SessionStore.sessions_dir(dir), "#{original.id}.json")

      assert %{
               "conversation" => %{"title" => "Original task", "custom_title" => "Release review"}
             } =
               path |> File.read!() |> JSON.decode!()

      saved_messages = messages ++ [{:assistant, "Reply saved later"}]

      assert :ok =
               SessionStore.save(
                 %{original | messages: saved_messages, message_ids: ids ++ [110]},
                 dir
               )

      assert :ok = Session.load_session(session, original.id)
      assert %{title: "Release review", archived?: true} = Session.metadata(session)
      assert Session.messages(session) == saved_messages
      assert {:ok, 1, ^draft} = request_draft(session, original.id, :read)

      before_reset = Session.editor_snapshot(session).connection.target
      assert :ok = Session.new_session(session)
      current = Session.session_id(session)
      assert is_binary(current) and current != "" and current != original.id

      assert {:error, :stale_target} = request_draft(session, original.id, {:save, 1, nil})
      assert {:error, :stale_target} = request_draft(session, original.id, :read)
      assert {:error, :stale_target} = Session.set_archived(before_reset, false)
      assert {:error, :stale_session} = Session.load_session(session, original.id, original.id)

      {legacy_path, legacy_source} = write_legacy_session_fixture(dir)
      sessions_dir = SessionStore.sessions_dir(dir)
      record_paths = sessions_dir |> File.ls!() |> Enum.sort()

      assert {:error, :stale_session} =
               Session.import_legacy_session(session, "legacy-session", original.id)

      assert sessions_dir |> File.ls!() |> Enum.sort() == record_paths
      assert File.read!(legacy_path) == legacy_source

      assert Session.session_id(session) == current
      assert [{:system, _, :info}] = Session.messages(session)
      refute Session.metadata(session).archived?
      assert {:ok, 0, nil} = request_draft(session, current, :read)
      assert {:ok, 1, ^draft} = SessionStore.read_presentation(original.id, dir)

      assert :ok = Session.load_session(session, original.id)
      assert Session.metadata(session).archived?
      refute Session.editor_snapshot(session).connection.target == before_reset
      assert :ok = GenServer.stop(session)

      reopened =
        start_persistence_session(
          provider: Minga.Test.SessionMockProvider,
          persist?: true,
          session_store_dir: dir
        )

      assert :ok = Session.load_session(reopened, original.id)
      assert %{title: "Release review", archived?: true} = Session.metadata(reopened)
      assert Session.messages(reopened) == saved_messages
      assert {:ok, 1, ^draft} = request_draft(reopened, original.id, :read)

      assert :ok =
               Session.set_archived(Session.editor_snapshot(reopened).connection.target, false)

      refute Session.metadata(reopened).archived?
    end

    test "load_session restores the conversation without replacing profile memory", %{
      tmp_dir: dir
    } do
      :ok = Memory.append("Current preference", dir)
      current_memory = Memory.read(dir)

      session =
        start_persistence_session(
          provider: Minga.Test.SessionMockProvider,
          provider_opts: [],
          persist?: true,
          session_store_dir: dir
        )

      {:ok, continuation} =
        Continuation.restore(
          [
            ReqLLM.Context.system("Original system"),
            ReqLLM.Context.user("Restore me"),
            ReqLLM.Context.assistant("Restored reply")
          ],
          1,
          1,
          [%{transcript_id: 13, message_count: 3, revision: 1}],
          %{
            "branch-1" => %{
              messages: [
                ReqLLM.Context.system("Original system"),
                ReqLLM.Context.user("branched prompt"),
                ReqLLM.Context.assistant("branched reply")
              ],
              boundaries: [%{transcript_id: 12, message_count: 3, revision: 1}],
              revision: 1,
              epoch_id: :unknown
            }
          },
          :lossless
        )

      SessionStore.save(
        %{
          id: "resumable-session",
          timestamp: "2026-01-01T00:00:00Z",
          last_message_at: "2026-01-02T00:00:00Z",
          title: "Restore me",
          model_name: "anthropic:claude-sonnet-4",
          provider_name: "native",
          messages: [{:user, "Restore me"}, {:assistant, "Restored reply"}],
          message_ids: [7, 13],
          pinned_ids: MapSet.new([13]),
          continuation: continuation,
          usage: %MingaAgent.TurnUsage{
            input: 20,
            output: 10,
            cache_read: 0,
            cache_write: 0,
            cost: 0.02
          },
          branches: [
            Branch.new(
              "branch-1",
              [
                TranscriptEntry.new(1, {:user, "branched prompt"}),
                TranscriptEntry.new(2, {:assistant, "branched reply"})
              ],
              ~U[2026-01-01 00:00:00Z]
            )
          ],
          memory: "- [2026-01-01 00:00 UTC] Prefer direct answers\n"
        },
        dir
      )

      assert :ok = Session.load_session(session, "resumable-session")
      assert {:error, :enoent} = Session.load_session(session, "nonexistent")
      assert Session.session_id(session) == "resumable-session"
      assert Session.messages(session) == [{:user, "Restore me"}, {:assistant, "Restored reply"}]

      assert Session.messages_with_ids(session) == [
               {7, {:user, "Restore me"}},
               {13, {:assistant, "Restored reply"}}
             ]

      assert Session.pinned_ids(session) == MapSet.new([13])

      meta = Session.metadata(session)
      assert meta.model_name == "anthropic:claude-sonnet-4"
      assert meta.provider_name == "native"
      assert meta.turn_count == 1
      assert DateTime.to_iso8601(meta.last_message_at) == "2026-01-02T00:00:00Z"
      assert Memory.read(dir) == current_memory

      assert {:ok, branches} = Session.list_branches(session)
      assert branches =~ "branch-1"
      assert :ok = Session.switch_branch(session, 0)

      assert Session.messages(session) == [
               {:user, "branched prompt"},
               {:assistant, "branched reply"}
             ]

      assert {:ok, saved_branch} = SessionStore.load("resumable-session", dir)
      refute Map.has_key?(saved_branch, :memory)

      assert Enum.map(saved_branch.continuation.messages, & &1.role) == [
               :system,
               :user,
               :assistant
             ]

      assert saved_branch.pinned_ids == MapSet.new()

      assert :ok = Session.switch_branch(session, 1)

      assert Session.messages(session) == [
               {:user, "branched prompt"},
               {:assistant, "branched reply"}
             ]
    end

    test "provider model restore failure leaves the current session installed", %{tmp_dir: dir} do
      session =
        start_persistence_session(
          provider: Minga.Test.SessionContinuationProvider,
          provider_opts: [test_pid: self(), model_result: {:error, :model_rejected}],
          session_store_dir: dir
        )

      assert :ok = Session.subscribe(session)

      assert :ok =
               SessionStore.save(
                 %{
                   id: "model-restore-failure",
                   timestamp: DateTime.to_iso8601(DateTime.utc_now()),
                   model_name: "rejected-model",
                   messages: [{:user, "saved request"}],
                   usage: %MingaAgent.TurnUsage{
                     input: 0,
                     output: 0,
                     cache_read: 0,
                     cache_write: 0,
                     cost: 0.0
                   },
                   continuation: Continuation.new()
                 },
                 dir
               )

      assert :ok = Session.send_prompt(session, "keep this wait")
      assert_receive {:continuation_request, request}

      send_provider_event(session, %Event.ToolApproval{
        tool_call_id: "restore-wait",
        name: "shell",
        args: %{"command" => "pwd"},
        reply_to: self()
      })

      target = Target.new(Session.session_id(session), request.request_id, "restore-wait")

      assert_receive {:agent_event, ^session,
                      {:approval_pending, %Public{target: ^target} = public}}

      original_messages = Session.messages(session)
      original_session_id = Session.session_id(session)

      assert {:error, {:provider_model_restore_failed, :model_rejected}} =
               Session.load_session(session, "model-restore-failure")

      assert Session.session_id(session) == original_session_id
      assert Session.messages(session) == original_messages
      assert Session.editor_snapshot(session).pending_approval === public
      assert Session.editor_snapshot(session).display_status == :approval_waiting
      assert Session.list_tool_trust(session) == %{}
      refute_received {:tool_approval_response, "restore-wait", _decision}
      refute_received {:agent_event, ^session, {:approval_resolved, ^target, _resolution}}
      assert :ok = Session.respond_to_approval(session, target, :approve)
      assert_receive {:tool_approval_response, "restore-wait", :approve}

      assert_receive {:agent_event, ^session, {:approval_resolved, ^target, :approve}}

      assert Session.list_tool_trust(session) == %{}
    end

    test "missing or invalid creation time stays unknown after reopening and saving",
         %{tmp_dir: dir} do
      session =
        start_persistence_session(
          provider: Minga.Test.SessionMockProvider,
          persist?: true,
          session_store_dir: dir
        )

      prompt = {:user, "Earlier prompt"}
      follow_up = {:user, "Later prompt"}

      for {id, creation_field} <- [
            {"missing-creation", %{}},
            {"invalid-creation", %{"created_at" => "not a date"}}
          ] do
        assert :ok =
                 SessionStore.save(
                   %{
                     id: id,
                     timestamp: "2026-01-02T00:00:00Z",
                     last_message_at: "2026-01-03T00:00:00Z",
                     model_name: "test-model",
                     messages: [prompt],
                     usage: MingaAgent.TurnUsage.new(),
                     continuation: Continuation.new()
                   },
                   dir
                 )

        path = Path.join(SessionStore.sessions_dir(dir), "#{id}.json")
        record = path |> File.read!() |> JSON.decode!() |> Map.merge(creation_field)
        File.write!(path, JSON.encode!(record))

        assert :ok = Session.load_session(session, id)

        assert %{created_at: nil, connection: %{created_at: nil}} =
                 Session.editor_snapshot(session)

        assert :ok = Session.seed_messages(session, [follow_up])
        assert {:ok, %{created_at: nil, messages: saved_messages}} = SessionStore.load(id, dir)
        assert follow_up in saved_messages

        assert :ok = Session.new_session(session)
        assert :ok = Session.load_session(session, id)

        assert %{created_at: nil, connection: %{created_at: nil}} =
                 Session.editor_snapshot(session)
      end
    end

    test "explicit legacy import leaves existing memory and the source record unchanged",
         %{
           tmp_dir: dir
         } do
      session =
        start_persistence_session(
          provider: Minga.Test.SessionMockProvider,
          provider_opts: [],
          session_store_dir: dir
        )

      :ok = MingaAgent.Memory.append("keep this memory", dir)
      {path, source} = write_legacy_session_fixture(dir)
      assert {:error, :legacy_import_required} = Session.load_session(session, "legacy-session")

      origin = Session.session_id(session)

      request =
        Session.request_copy_legacy_session(session, "legacy-session", "other-conversation")

      assert {:reply, {:error, :stale_session}} =
               :gen_server.wait_response(request, wait_timeout())

      request = Session.request_copy_legacy_session(session, "legacy-session", origin)
      assert {:reply, {:ok, copied_id}} = :gen_server.wait_response(request, wait_timeout())
      assert copied_id not in [origin, "legacy-session"]
      assert {:ok, %{title: "Legacy"} = copied} = SessionStore.load(copied_id, dir)
      refute Map.has_key?(copied, :memory)
      assert Session.session_id(session) == origin
      assert File.read!(path) == source

      assert :ok = Session.import_legacy_session(session, "legacy-session")

      assert Enum.any?(Session.messages(session), fn
               {:system, message, :info} ->
                 String.contains?(message, "Imported legacy display history")

               _message ->
                 false
             end)

      assert Session.session_id(session) != "legacy-session"
      assert {:ok, imported} = SessionStore.load(Session.session_id(session), dir)
      refute Map.has_key?(imported, :memory)

      assert %{created_at: nil, connection: %{created_at: nil}} = Session.editor_snapshot(session)

      assert %{occurred_at: ~U[2026-01-01 00:05:00Z], reply_summary: nil} =
               transcript_entry(session, {:user, "legacy prompt"})

      assert %{occurred_at: nil, reply_summary: nil} =
               transcript_entry(session, {:assistant, "legacy reply"})

      assert Enum.any?(imported.messages, fn
               {:system, message, :info} ->
                 String.contains?(message, "Imported legacy display history")

               _message ->
                 false
             end)

      assert File.read!(path) == source
      assert MingaAgent.Memory.read(dir) =~ "keep this memory"
    end

    test "picker imports keep shared pins after collapse changes but not across divergent replies",
         %{tmp_dir: dir} do
      session =
        start_persistence_session(
          provider: Minga.Test.SessionMockProvider,
          session_store_dir: dir
        )

      time = "2026-01-01T00:00:00Z"

      reasoning = %{
        "type" => "thinking",
        "text" => "Consider both approaches",
        "collapsed" => false
      }

      tool = %{
        "type" => "tool_call",
        "id" => "legacy-tool",
        "name" => "read",
        "status" => "complete",
        "result" => "Context",
        "collapsed" => false
      }

      prompt = %{"type" => "user", "text" => "Start here"}
      answer = %{"type" => "assistant", "text" => "Shared reply"}
      shared = [prompt, reasoning, tool, answer]

      collapsed = [
        prompt,
        %{reasoning | "collapsed" => true},
        %{tool | "collapsed" => true},
        answer
      ]

      branches =
        Enum.map(["A", "B"], fn label ->
          snapshot = %{
            "name" => "branch-#{label}",
            "created_at" => time,
            "messages" =>
              collapsed ++
                [
                  %{"type" => "user", "text" => "Explore #{label}"},
                  %{"type" => "assistant", "text" => "Answer #{label}"}
                ]
          }

          if label == "A",
            do: Map.put(snapshot, "message_ids", [7, 8, 9, 10, 17, 18]),
            else: snapshot
        end)

      sessions_dir = SessionStore.sessions_dir(dir)
      File.mkdir_p!(sessions_dir)

      File.write!(
        Path.join(sessions_dir, "legacy-branches.json"),
        JSON.encode!(%{
          "id" => "legacy-branches",
          "timestamp" => time,
          "model_name" => "test-model",
          "messages" => shared,
          "message_ids" => [7, 8, 9, 10],
          "pinned_ids" => [10],
          "branches" => branches
        })
      )

      open_legacy_picker_copy(session, "legacy-branches")

      assert [
               _,
               {thinking_id, {:thinking, _, false, nil}},
               {tool_id, {:tool_call, %{collapsed: false}}},
               {shared_id, {:assistant, "Shared reply"}},
               {notice_id, {:system, "Imported legacy display history." <> _, :info}}
             ] = Session.messages_with_ids(session)

      shared_pin = {shared_id, {:assistant, "Shared reply"}}

      assert :ok = Session.toggle_pin(session, notice_id)

      assert [^shared_pin, {^notice_id, {:system, _, :info}}] = pinned_rows(session)

      assert :ok = Session.switch_branch(session, 1)
      assert pinned_rows(session) == [shared_pin]

      assert [
               _,
               {^thinking_id, {:thinking, _, true, nil}},
               {^tool_id, {:tool_call, %{collapsed: true}}},
               ^shared_pin,
               {prompt_a, {:user, "Explore A"}},
               {answer_a, {:assistant, "Answer A"}},
               _
             ] = Session.messages_with_ids(session)

      assert :ok = Session.toggle_pin(session, answer_a)

      assert pinned_rows(session) == [
               shared_pin,
               {answer_a, {:assistant, "Answer A"}}
             ]

      assert :ok = Session.switch_branch(session, 2)
      assert pinned_rows(session) == [shared_pin]

      assert [
               _,
               {^thinking_id, {:thinking, _, true, nil}},
               {^tool_id, {:tool_call, %{collapsed: true}}},
               ^shared_pin,
               {prompt_b, {:user, "Explore B"}},
               {answer_b, {:assistant, "Answer B"}},
               _
             ] = Session.messages_with_ids(session)

      assert prompt_a != prompt_b
      assert answer_a != answer_b
      assert notice_id > Enum.max([prompt_a, answer_a, prompt_b, answer_b])

      assert :ok = Session.toggle_pin(session, answer_b)
      assert :ok = Session.switch_branch(session, 1)

      assert pinned_rows(session) == [
               shared_pin,
               {answer_a, {:assistant, "Answer A"}}
             ]

      assert :ok = Session.add_system_message(session, "New after import")

      assert {new_id, {:system, "New after import", :info}} =
               List.last(Session.messages_with_ids(session))

      assert new_id > notice_id
    end

    test "a legacy archive at the wire ID limit leaves room for the import notice and appends",
         %{tmp_dir: dir} do
      session =
        start_persistence_session(
          provider: Minga.Test.SessionMockProvider,
          session_store_dir: dir
        )

      sessions_dir = SessionStore.sessions_dir(dir)
      File.mkdir_p!(sessions_dir)
      time = "2026-01-01T00:00:00Z"
      prompt = %{"type" => "user", "text" => "Shared prompt"}
      archived = %{"type" => "assistant", "text" => "Archived answer"}
      old_id = 4_294_967_295

      File.write!(
        Path.join(sessions_dir, "legacy-wire-limit.json"),
        JSON.encode!(%{
          "id" => "legacy-wire-limit",
          "timestamp" => time,
          "model_name" => "test-model",
          "messages" => [prompt],
          "message_ids" => [7],
          "pinned_ids" => [old_id],
          "branches" => [
            %{
              "name" => "archived",
              "created_at" => time,
              "messages" => [prompt, archived],
              "message_ids" => [7, old_id]
            }
          ]
        })
      )

      open_legacy_picker_copy(session, "legacy-wire-limit")

      assert [
               {prompt_id, <<0x01, _::32, "Shared prompt">>},
               {notice_id, <<0x05, 0, _::32, "Imported legacy display history.", _::binary>>}
             ] = wire_transcript_rows(session)

      assert pinned_rows(session) == []
      assert :ok = Session.switch_branch(session, 1)

      assert [
               {^prompt_id, _prompt_body},
               {archived_id, <<0x02, _::32, "Archived answer">>},
               _switch_notice
             ] = wire_transcript_rows(session)

      assert pinned_rows(session) == [{archived_id, {:assistant, "Archived answer"}}]
      assert archived_id < notice_id

      assert :ok = Session.add_system_message(session, "New after import")

      assert {appended_id, <<0x05, 0, _::32, "New after import">>} =
               List.last(wire_transcript_rows(session))

      assert appended_id > notice_id
    end

    test "load_session saves the current dirty session before replacement", %{tmp_dir: dir} do
      session =
        start_persistence_session(
          provider: Minga.Test.SessionMockProvider,
          provider_opts: [],
          persist?: true,
          session_store_dir: dir
        )

      current_id = Session.session_id(session)
      Session.add_system_message(session, "unsaved local note")
      assert {:system, "unsaved local note", :info} in Session.messages(session)

      SessionStore.save(
        %{
          id: "target-session",
          timestamp: "2026-01-01T00:00:00Z",
          last_message_at: "2026-01-01T00:00:00Z",
          title: "Target",
          model_name: "test-model",
          provider_name: "native",
          messages: [{:user, "target prompt"}],
          continuation: Continuation.new(),
          usage: %MingaAgent.TurnUsage{}
        },
        dir
      )

      assert :ok = Session.load_session(session, "target-session")
      assert {:ok, saved_current} = SessionStore.load(current_id, dir)
      assert {:system, "unsaved local note", :info} in saved_current.messages
      assert Session.session_id(session) == "target-session"
    end

    test "load_session aborts active provider work before installing restored state", %{
      tmp_dir: dir
    } do
      session =
        start_persistence_session(
          provider: Minga.Test.SessionSlowMockProvider,
          provider_opts: [test_pid: self()],
          session_store_dir: dir
        )

      assert :ok = Session.subscribe(session)

      restored_tool = MingaAgent.ToolCall.new("restored-tool", "shell", %{"command" => "pwd"})

      SessionStore.save(
        %{
          id: "target-session",
          timestamp: "2026-01-01T00:00:00Z",
          model_name: "test-model",
          provider_name: "test",
          messages: [{:user, "restored prompt"}, {:tool_call, restored_tool}],
          continuation: Continuation.new(),
          usage: %MingaAgent.TurnUsage{}
        },
        dir
      )

      assert :ok = Session.send_prompt(session, "still running")
      assert_receive {:agent_event, ^session, {:status_changed, :thinking}}

      assert :ok = Session.load_session(session, "target-session")
      assert_receive :provider_abort_called
      assert Session.session_id(session) == "target-session"
      assert Session.status(session) == :idle

      assert [
               {:user, "restored prompt"},
               {:tool_call,
                %{
                  status: :error,
                  is_error: true,
                  result: "Outcome indeterminate after interruption; the tool was not rerun."
                }}
             ] = Session.messages(session)
    end
  end

  test "checkpoint recovery failure leaves the current provider request untouched", %{
    tmp_dir: dir
  } do
    {:ok, target_request, target_continuation} =
      Continuation.begin_request(Continuation.new(), "target-interrupted-request", 1, [
        ReqLLM.Context.user("target prompt")
      ])

    assistant = %ReqLLM.Message{
      role: :assistant,
      tool_calls: [
        ReqLLM.ToolCall.new("target-call", "write_file", ~s({"path":"a","content":"b"}))
      ]
    }

    {:ok, checkpoint_id, target_continuation} =
      Continuation.checkpoint_tool_group(
        admit_continuation_dispatch(target_continuation, target_request.request_id),
        target_request.request_id,
        Enum.concat(target_request.messages, [assistant]),
        [
          %{
            tool_call_id: "target-call",
            name: "write_file",
            arguments: %{"path" => "a", "content" => "b"}
          }
        ]
      )

    {:ok, target_continuation} =
      Continuation.admit_tool_effect(
        target_continuation,
        target_request.request_id,
        checkpoint_id,
        "target-call",
        "write_file",
        %{"path" => "a", "content" => "b"}
      )

    SessionStore.save(
      %{
        id: "target-with-checkpoint",
        timestamp: "2026-01-01T00:00:00Z",
        title: "Interrupted target",
        model_name: "test-model",
        provider_name: "test",
        messages: [{:user, "target prompt"}],
        continuation: target_continuation,
        usage: %MingaAgent.TurnUsage{}
      },
      dir
    )

    session =
      start_persistence_session(
        provider: Minga.Test.SessionSlowMockProvider,
        provider_opts: [test_pid: self()],
        persist?: false,
        session_store_dir: dir
      )

    assert :ok = Session.subscribe(session)

    current_id = Session.session_id(session)
    assert :ok = Session.send_prompt(session, "keep active work")
    assert_receive {:agent_event, ^session, {:status_changed, :thinking}}
    request_id = Call.state(session).continuation.active_request.request_id

    assert {:error, {:checkpoint_reconciliation_failed, :session_persistence_disabled}} =
             Session.load_session(session, "target-with-checkpoint")

    state = Call.state(session)
    assert Session.session_id(session) == current_id
    assert state.continuation.active_request.request_id == request_id
    assert Session.status(session) == :thinking
  end

  test "delivery-in-progress recovery preserves the durable checkpoint and current session",
       %{tmp_dir: dir} do
    runtime = start_artifact_runtime(dir)
    record = "delivery-in-progress-checkpoint"
    call_id = "in-progress-call"
    arguments = %{"path" => "README.md"}

    {:ok, request, continuation} =
      Continuation.begin_request(Continuation.new(), "in-progress-request", 1, [
        ReqLLM.Context.user("inspect")
      ])

    assistant = %ReqLLM.Message{
      role: :assistant,
      tool_calls: [ReqLLM.ToolCall.new(call_id, "read_file", ~s({"path":"README.md"}))]
    }

    {:ok, checkpoint_id, checkpointed} =
      Continuation.checkpoint_tool_group(
        admit_continuation_dispatch(continuation, request.request_id),
        request.request_id,
        Enum.concat(request.messages, [assistant]),
        [%{tool_call_id: call_id, name: "read_file", arguments: arguments}]
      )

    {:ok, admitted} =
      Continuation.admit_tool_effect(
        checkpointed,
        request.request_id,
        checkpoint_id,
        call_id,
        "read_file",
        arguments
      )

    assert :ok =
             SessionStore.save(
               %{
                 id: record,
                 timestamp: "2026-01-01T00:00:00Z",
                 model_name: "test-model",
                 provider_name: "test",
                 messages: [{:user, "inspect"}],
                 continuation: admitted,
                 usage: %MingaAgent.TurnUsage{}
               },
               dir,
               artifact_runtime: runtime
             )

    {:ok, artifact_store} = ArtifactStores.ensure_record(record, runtime)

    {:ok, capture_spec} =
      CaptureSpec.new(
        media_type: "text/plain",
        mode: :bytes,
        owner_pid: self(),
        delivery_key: {:delivery, checkpoint_id, call_id}
      )

    assert {:ok, _capture} = ArtifactStore.begin(artifact_store, capture_spec)

    session =
      start_persistence_session(
        provider: Minga.Test.SessionMockProvider,
        provider_opts: [],
        session_store_dir: dir,
        persist?: true,
        artifact_runtime: runtime
      )

    current_id = Session.session_id(session)

    assert {:error, {:checkpoint_reconciliation_failed, :delivery_in_progress}} =
             Session.load_session(session, record)

    assert Session.session_id(session) == current_id
    assert {:ok, saved} = SessionStore.load(record, dir, artifact_runtime: runtime)
    assert saved.continuation.tool_checkpoint.checkpoint_id == checkpoint_id
    assert Enum.at(saved.continuation.tool_checkpoint.calls, 0).status == :admitted
  end

  test "a restarted Session rejects changed instructions without rewriting its saved continuation",
       %{tmp_dir: dir} do
    session =
      start_persistence_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self(), system_prompt: "saved skill prompt"],
        persist?: true,
        session_store_dir: dir
      )

    assert :ok = Session.subscribe(session)
    session_id = Session.session_id(session)
    assert :ok = Session.send_prompt(session, "first prompt")
    assert_receive {:continuation_request, first_request}

    assert Enum.any?(Session.messages_with_ids(session), fn
             {id, {:user, "first prompt"}} -> id == first_request.turn_id
             _other -> false
           end)

    assistant = %ReqLLM.Message{
      role: :assistant,
      content: [
        ReqLLM.Message.ContentPart.text("first answer"),
        ReqLLM.Message.ContentPart.provider_block(:anthropic, %{
          "type" => "server_tool_use",
          "signature" => <<1, 2, 255>>
        })
      ]
    }

    completed_messages = Enum.concat(first_request.messages, [assistant])
    outcome = MingaAgent.Session.Outcome.new(first_request, completed_messages)
    send_provider_event(session, %MingaAgent.Event.AgentStart{})
    send_provider_event(session, %MingaAgent.Event.AgentEnd{outcome: outcome})
    await_turn_complete()

    assert {:ok, saved} = SessionStore.load(session_id, dir)
    assert saved.continuation.messages == completed_messages
    GenServer.stop(session)

    restarted =
      start_persistence_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self(), system_prompt: "changed skill prompt"],
        persist?: true,
        session_store_dir: dir
      )

    assert :ok = Session.subscribe(restarted)
    assert :ok = Session.load_session(restarted, session_id)

    assert {:error, {:portable_context_transition_required, _}} =
             Session.send_prompt(restarted, "follow-up")

    refute {:user, "follow-up"} in Session.messages(restarted)
    assert_receive {:agent_event, ^restarted, {:error, message}}
    assert Session.editor_snapshot(restarted).error == message
    assert Session.status(restarted) == :error
    assert {:system, message, :error} in Session.messages(restarted)

    refute_receive {:continuation_request, _request}, 0
    assert {:ok, preserved} = SessionStore.load(session_id, dir)
    assert preserved.continuation == saved.continuation
    assert :ok = Session.new_session(restarted)
    refute Session.session_id(restarted) == session_id
    assert :ok = Session.send_prompt(restarted, "fresh prompt")
    assert_receive {:continuation_request, fresh_request}
    assert hd(fresh_request.messages) == ReqLLM.Context.system("changed skill prompt")
    assert :ok = Session.abort(restarted)
  end

  test "continue requires stopped status and includes the original prompt after a stopped turn" do
    session =
      start_persistence_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self()]
      )

    assert :ok = Session.subscribe(session)
    assert :ok = Session.send_prompt(session, "original task")
    assert_receive {:continuation_request, request}

    target = Session.editor_snapshot(session).stop_target
    assert :ok = Session.stop_turn(session, target)
    assert Session.status(session) == :stopped

    assert :ok = Session.continue(session)
    assert_receive {:continuation_request, resumed_request}
    assert hd(resumed_request.messages) == hd(request.messages)

    assert [continuation_prompt | _rest] = Enum.reverse(resumed_request.messages)

    assert Enum.any?(continuation_prompt.content, fn part ->
             String.contains?(part.text, "previous response was interrupted")
           end)

    outcome =
      MingaAgent.Session.Outcome.new(
        resumed_request,
        Enum.concat(resumed_request.messages, [ReqLLM.Context.assistant("continued answer")])
      )

    send_provider_event(session, %MingaAgent.Event.AgentStart{})
    send_provider_event(session, %MingaAgent.Event.AgentEnd{outcome: outcome})
    await_turn_complete()

    assert {:error, :turn_not_stopped} = Session.continue(session)

    assert :ok = Session.send_prompt(session, "incomplete turn")
    assert_receive {:continuation_request, _incomplete_request}
    send_provider_event(session, %MingaAgent.Event.AgentStart{})
    send_provider_event(session, %MingaAgent.Event.AgentEnd{})
    assert Session.status(session) == :error
    assert {:error, :turn_not_stopped} = Session.continue(session)
  end

  test "completed boundaries point to the assistant entry before usage" do
    session =
      start_persistence_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self()]
      )

    assert :ok = Session.subscribe(session)
    assert :ok = Session.send_prompt(session, "measure this turn")
    assert_receive {:continuation_request, request}

    outcome =
      MingaAgent.Session.Outcome.new(
        request,
        Enum.concat(request.messages, [ReqLLM.Context.assistant("measured answer")])
      )

    usage = %MingaAgent.TurnUsage{input: 3, output: 2, cache_read: 0, cache_write: 0, cost: 0.01}

    send_provider_event(session, %MingaAgent.Event.AgentStart{})
    send_provider_event(session, %MingaAgent.Event.TextDelta{delta: "measured answer"})

    send_provider_event(session, %MingaAgent.Event.AgentEnd{usage: usage, outcome: outcome})
    await_turn_complete()

    entries = Session.messages_with_ids(session)

    assistant_id =
      Enum.find_value(entries, fn
        {id, {:assistant, "measured answer"}} -> id
        _entry -> nil
      end)

    usage_id =
      Enum.find_value(entries, fn
        {id, {:usage, _usage}} -> id
        _entry -> nil
      end)

    boundary_id =
      Call.state(session).continuation.boundaries
      |> List.last()
      |> Map.fetch!(:transcript_id)

    assert boundary_id == assistant_id

    refute assistant_id == usage_id
  end

  test "a completed tool round without a display event still has a selectable durable boundary",
       %{tmp_dir: dir} do
    session =
      start_persistence_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self()],
        session_store_dir: dir,
        persist?: true
      )

    assert :ok = Session.subscribe(session)
    assert :ok = Session.send_prompt(session, "read before answering")
    assert_receive {:continuation_request, request}
    :ok = admit_stub_dispatch!(session, request.request_id)
    send_provider_event(session, %Event.AgentStart{})

    args = %{"path" => "example.txt"}
    calls = [%{tool_call_id: "silent", name: "read_file", arguments: args}]

    assistant =
      Context.assistant("",
        tool_calls: [ReqLLM.ToolCall.new("silent", "read_file", JSON.encode!(args))]
      )

    checkpoint_messages = request.messages ++ [assistant]

    assert {:ok, checkpoint_id} =
             Call.call(
               session,
               {:checkpoint_tool_group, request.request_id, checkpoint_messages, calls}
             )

    assert {:ok, _store} =
             Call.call(
               session,
               {:admit_tool_effect, request.request_id, checkpoint_id, "silent", "read_file",
                args}
             )

    result =
      Context.tool_result_message("read_file", "silent", "available", %{
        tool_outcome: :complete,
        is_error: false
      })

    assert :ok =
             Call.call(
               session,
               {:complete_tool_effect, request.request_id, checkpoint_id, "silent", result, nil,
                nil}
             )

    messages =
      checkpoint_messages ++ [result, Context.assistant("Answer retained by the provider.")]

    outcome = MingaAgent.Session.Outcome.new(request, messages)
    send_provider_event(session, %Event.AgentEnd{outcome: outcome})
    assert_receive {:agent_event, ^session, {:status_changed, :idle}}

    assert {:ok, saved} = SessionStore.load(Session.session_id(session), dir)
    assert saved.continuation.messages == messages
    assert [%{transcript_id: boundary_id}] = saved.continuation.boundaries
    index = Enum.find_index(Session.messages_with_ids(session), &(elem(&1, 0) == boundary_id))
    assert is_integer(index)
    assert Enum.at(saved.message_ids, index) == boundary_id
    assert {:ok, _notice} = Session.branch_at(session, index)
  end

  test "a late outcome from an aborted request cannot replace the next request" do
    session =
      start_persistence_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self()]
      )

    assert :ok = Session.send_prompt(session, "abort this request")
    assert_receive {:continuation_request, first_request}
    assert :ok = Session.abort(session)

    assert :ok = Session.send_prompt(session, "keep this newer request")
    assert_receive {:continuation_request, second_request}

    late_outcome =
      MingaAgent.Session.Outcome.new(
        first_request,
        Enum.concat(first_request.messages, [ReqLLM.Context.assistant("late answer")])
      )

    send(
      session,
      {:agent_provider_event, first_request.request_id,
       %MingaAgent.Event.AgentEnd{outcome: late_outcome}}
    )

    state = Call.state(session)
    assert state.continuation.active_request.request_id == second_request.request_id
    assert state.continuation.messages == first_request.messages

    outcome_messages =
      Enum.concat(second_request.messages, [ReqLLM.Context.assistant("current answer")])

    outcome = MingaAgent.Session.Outcome.new(second_request, outcome_messages)

    send(
      session,
      {:agent_provider_event, second_request.request_id, %MingaAgent.Event.AgentStart{}}
    )

    send(
      session,
      {:agent_provider_event, second_request.request_id,
       %MingaAgent.Event.AgentEnd{outcome: outcome}}
    )

    Call.state(session)

    assert Call.state(session).continuation.messages == outcome_messages
  end

  test "failed boundary write keeps the prior durable continuation resumable", %{tmp_dir: dir} do
    session =
      start_persistence_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self()],
        persist?: true,
        session_store_dir: dir
      )

    assert :ok = Session.subscribe(session)

    session_id = Session.session_id(session)
    assert :ok = Session.send_prompt(session, "first durable prompt")
    assert_receive {:continuation_request, first_request}

    first_messages =
      Enum.concat(first_request.messages, [ReqLLM.Context.assistant("durable answer")])

    first_outcome = MingaAgent.Session.Outcome.new(first_request, first_messages)

    send_provider_event(session, %MingaAgent.Event.AgentStart{})
    send_provider_event(session, %MingaAgent.Event.AgentEnd{outcome: first_outcome})
    await_turn_complete()

    assert {:ok, saved_before_failure} = SessionStore.load(session_id, dir)
    sessions_dir = SessionStore.sessions_dir(dir)
    blocked_path = sessions_dir <> ".blocked"
    assert :ok = File.rename(sessions_dir, blocked_path)
    assert :ok = File.write(sessions_dir, "blocked")

    try do
      assert {:error, {:conversation_persistence_failed, :enotdir}} =
               Session.send_prompt(session, "second prompt")

      # The continuation provider notifies us inside the synchronous send_prompt call.
      refute_received {:continuation_request, _request}

      assert Call.state(session).continuation.messages ==
               saved_before_failure.continuation.messages

      assert Enum.any?(Session.messages(session), fn
               {:system, message, :error} ->
                 message =~ "Conversation save failed" and
                   message =~ "previous durable boundary remains resumable"

               _message ->
                 false
             end)
    after
      assert :ok = File.rm(sessions_dir)
      assert :ok = File.rename(blocked_path, sessions_dir)
    end

    assert {:ok, saved_after_failure} = SessionStore.load(session_id, dir)

    assert saved_after_failure.continuation.messages ==
             saved_before_failure.continuation.messages
  end

  test "a completed turn still recovers when another submission is refused during its save retry",
       %{tmp_dir: dir} do
    session =
      start_persistence_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self()],
        persist?: true,
        session_store_dir: dir
      )

    assert :ok = Session.subscribe(session)
    session_id = Session.session_id(session)
    assert :ok = Session.send_prompt(session, "finish before the save retry")
    assert_receive {:continuation_request, request}

    sessions_dir = SessionStore.sessions_dir(dir)
    blocked_path = sessions_dir <> ".blocked"
    assert :ok = File.rename(sessions_dir, blocked_path)
    assert :ok = File.write(sessions_dir, "blocked")

    retry_token =
      try do
        outcome =
          MingaAgent.Session.Outcome.new(
            request,
            Enum.concat(request.messages, [ReqLLM.Context.assistant("completed but not saved")])
          )

        send_provider_event(session, %MingaAgent.Event.AgentStart{})
        send_provider_event(session, %MingaAgent.Event.AgentEnd{outcome: outcome})
        assert Session.status(session) == :error
        before_retry = Call.state(session).persistence
        durability_error = Session.editor_snapshot(session).error

        assert {:error, {:conversation_persistence_failed, _reason}} =
                 Session.send_prompt(session, "do not publish this rejected draft")

        after_retry = Call.state(session).persistence
        assert after_retry.retry_count == before_retry.retry_count + 1
        assert Session.editor_snapshot(session).error == durability_error
        refute {:user, "do not publish this rejected draft"} in Session.messages(session)
        {token, _timer_ref} = after_retry.timer
        token
      after
        assert :ok = File.rm(sessions_dir)
        assert :ok = File.rename(blocked_path, sessions_dir)
      end

    send(session, {:save_session, retry_token})
    assert Session.status(session) == :idle
    assert {:ok, saved} = SessionStore.load(session_id, dir)
    assert Continuation.durable?(saved.continuation)

    assert Enum.any?(saved.messages, fn
             {:system, message, :info} ->
               message == "The completed turn is now saved and resumable."

             _message ->
               false
           end)
  end

  test "provider dispatch rejection durably preserves the submitted prompt", %{tmp_dir: dir} do
    session =
      start_persistence_session(
        provider: Minga.Test.StubProvider,
        provider_opts: [send_prompt_result: {:error, :prompt_rejected}],
        persist?: true,
        session_store_dir: dir
      )

    session_id = Session.session_id(session)
    assert {:error, :prompt_rejected} = Session.send_prompt(session, "keep this prompt")
    assert {:ok, saved} = SessionStore.load(session_id, dir)
    assert saved.continuation.active_request == nil
    assert Continuation.durable?(saved.continuation)
    assert [last_message | _rest] = Enum.reverse(saved.continuation.messages)
    assert last_message == ReqLLM.Context.user("keep this prompt")
    assert Call.state(session).continuation == saved.continuation
  end

  test "branch changes do not invalidate an active provider request" do
    session =
      start_persistence_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self()]
      )

    assert :ok = Session.send_prompt(session, "keep this request")
    assert_receive {:continuation_request, request}

    assert {:error, :request_active} = Session.branch_at(session, 1)
    assert {:error, :request_active} = Session.switch_branch(session, 1)
    assert Call.state(session).continuation.active_request.request_id == request.request_id
  end

  test "Session.terminate cancels a pending persistence timer without dropping dirty state", %{
    tmp_dir: dir
  } do
    alias MingaAgent.Session.Persistence
    alias MingaAgent.Session.ProviderLifecycle
    alias MingaAgent.Session.SubscriberLifecycle

    session =
      start_persistence_session(
        provider: Minga.Test.StubProvider,
        provider_opts: [],
        persist?: true,
        session_store_dir: dir
      )

    assert :ok = Call.call(session, {:toggle_pin, 1})
    live_state = Call.state(session)
    assert {_live_token, live_timer_ref} = live_state.persistence.timer
    assert is_integer(Process.read_timer(live_timer_ref))
    assert :ok = GenServer.stop(session, :normal)
    assert Process.read_timer(live_timer_ref) == false

    # Install a real timer owned by this test process so Process.read_timer/1 proves Session.terminate/2 cancels it.
    token = make_ref()
    timer_ref = Process.send_after(self(), {:save_session, token}, 30_000)
    {dirty, _prev} = Persistence.changed(live_state.persistence)
    {:ok, scheduled} = Persistence.scheduled(dirty, token, timer_ref)
    assert is_integer(Process.read_timer(timer_ref))

    detached_provider =
      ProviderLifecycle.new(
        module: Minga.Test.StubProvider,
        id: "stub",
        source: :config,
        provider_opts: [],
        model_name: "stub",
        provider_name: "stub"
      )

    stopped_state = %{
      live_state
      | persistence: scheduled,
        provider: detached_provider,
        job_owner: nil,
        subscriber_lifecycle: SubscriberLifecycle.new()
    }

    assert :ok = Session.terminate(:normal, stopped_state)
    assert Process.read_timer(timer_ref) == false
    refute_received {:save_session, ^token}
  end

  test "a seeded finished tool call is the assistant's call and its paired result; a running one is refused" do
    session =
      start_persistence_session(
        provider: Minga.Test.SessionMockProvider,
        provider_opts: [],
        persist?: false
      )

    expired = %{
      MingaAgent.ToolCall.new("t2", "shell", %{"command" => "ls"})
      | status: :error,
        terminal_reason: :approval_timeout,
        result: "expired",
        is_error: true
    }

    calls = [
      {:tool_call,
       %{
         MingaAgent.ToolCall.new("t1", "read_file", %{"path" => "a.ex"})
         | status: :complete,
           result: "ok"
       }},
      {:tool_call, expired}
    ]

    assert :ok = Session.seed_messages(session, [{:user, "go"} | calls])
    assert Enum.take(Session.messages(session), -2) == calls

    model = Call.state(session).continuation.messages

    assert [
             %{role: :user},
             %{role: :assistant, tool_calls: [first]},
             %{role: :tool} = ok,
             %{role: :assistant, tool_calls: [second]},
             %{role: :tool} = failed
           ] =
             model

    assert {first.id, ok.tool_call_id, ok.metadata.tool_outcome} == {"t1", "t1", :complete}
    assert {second.id, failed.tool_call_id} == {"t2", "t2"}

    assert {failed.metadata.tool_outcome, failed.metadata.tool_outcome_reason} ==
             {:error, :approval_timeout}

    running = {:tool_call, MingaAgent.ToolCall.new("t3", "shell", %{"command" => "ls"})}

    assert {:error, {:unsupported_seed_message, ^running}} =
             Session.seed_messages(session, [running])
  end

  test "seeding preserves a supplied occurrence time without inventing one for untimed history",
       %{tmp_dir: dir} do
    session =
      start_persistence_session(
        provider: Minga.Test.SessionMockProvider,
        persist?: true,
        session_store_dir: dir
      )

    sent_at = ~U[2026-06-16 19:32:05Z]
    prompt = {:user, "imported prompt"}
    answer = {:assistant, "untimed imported reply"}

    assert :ok = Session.seed_messages(session, [{prompt, sent_at}, answer])
    assert %{occurred_at: ^sent_at} = transcript_entry(session, prompt)
    assert %{occurred_at: nil} = transcript_entry(session, answer)

    record_id = Session.session_id(session)
    assert :ok = Session.new_session(session)
    assert :ok = Session.load_session(session, record_id)
    assert %{occurred_at: ^sent_at, reply_summary: nil} = transcript_entry(session, prompt)
    assert %{occurred_at: nil, reply_summary: nil} = transcript_entry(session, answer)
  end

  test "branching an entry without a model boundary leaves the transcript unchanged" do
    session =
      start_persistence_session(
        provider: Minga.Test.SessionMockProvider,
        provider_opts: [],
        persist?: false
      )

    assert :ok = Session.seed_messages(session, [{:user, "one"}, {:assistant, "answer"}])
    original_messages = Session.messages_with_ids(session)

    assert {:error, :branch_not_resumable} = Session.branch_at(session, 0)
    assert Session.messages_with_ids(session) == original_messages
  end

  test "a rejected provider outcome preserves the interrupted request prompt" do
    session =
      start_persistence_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self()]
      )

    assert :ok = Session.send_prompt(session, "preserve the last boundary")
    assert_receive {:continuation_request, request}

    missing_attachment = %ReqLLM.Message{
      role: :assistant,
      content: [
        %ReqLLM.Message.ContentPart{
          type: :image,
          data: nil,
          media_type: "image/png"
        }
      ]
    }

    outcome =
      MingaAgent.Session.Outcome.new(
        request,
        Enum.concat(request.messages, [missing_attachment])
      )

    send_provider_event(session, %MingaAgent.Event.AgentStart{})
    send_provider_event(session, %MingaAgent.Event.AgentEnd{outcome: outcome})

    state = Call.state(session)
    assert Session.status(session) == :error
    assert state.continuation.active_request == nil
    assert state.continuation.messages == request.messages

    assert Enum.any?(Session.messages(session), fn
             {:system, message, :error} ->
               message =~ "Provider outcome was rejected" and
                 message =~ "last durable continuation was preserved"

             _message ->
               false
           end)
  end

  test "tool checkpoint reply is withheld when the Session snapshot cannot be persisted", %{
    tmp_dir: dir
  } do
    session =
      start_persistence_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self()],
        session_store_dir: dir,
        persist?: true
      )

    assert :ok = Session.send_prompt(session, "inspect")
    assert_receive {:continuation_request, request}
    :ok = admit_stub_dispatch!(session, request.request_id)

    sessions_dir = SessionStore.sessions_dir(dir)
    blocked_path = sessions_dir <> ".blocked"
    assert :ok = File.rename(sessions_dir, blocked_path)
    assert :ok = File.write(sessions_dir, "blocked")

    assistant = %ReqLLM.Message{
      role: :assistant,
      content: [ReqLLM.Message.ContentPart.text("working")],
      tool_calls: [ReqLLM.ToolCall.new("blocked-call", "read_file", ~s({"path":"README.md"}))]
    }

    try do
      assert {:error, {:tool_checkpoint_failed, _reason}} =
               Call.call(
                 session,
                 {:checkpoint_tool_group, request.request_id,
                  Enum.concat(request.messages, [assistant]),
                  [
                    %{
                      tool_call_id: "blocked-call",
                      name: "read_file",
                      arguments: %{"path" => "README.md"}
                    }
                  ]}
               )

      state = Call.state(session)
      assert state.continuation.tool_checkpoint == nil
    after
      assert :ok = File.rm(sessions_dir)
      assert :ok = File.rename(blocked_path, sessions_dir)
    end
  end

  test "saved expiry retires an actually admitted approval target once", %{tmp_dir: dir} do
    %{
      session: session,
      request: request,
      checkpoint_id: checkpoint_id,
      target: target,
      result: result,
      output: output,
      waiter: waiter,
      raw_status: raw_status
    } =
      start_live_expiry(dir)

    send(waiter.pid, :expire)
    assert :ok = Task.await(waiter, wait_timeout())

    assert_receive {:agent_event, ^session, {:approval_resolved, ^target, :approval_timeout}}

    assert_receive {:agent_event, ^session, {:display_status_changed, ^raw_status}}

    assert Session.editor_snapshot(session).pending_approval == nil
    assert Session.status(session) == raw_status
    assert Session.editor_snapshot(session).display_status == raw_status

    assert {:tool_call,
            %ToolCall{
              status: :error,
              terminal_reason: :approval_timeout,
              duration_ms: nil,
              output: ^output
            }} =
             Enum.find(Session.messages(session), &match?({:tool_call, _}, &1))

    assert {:ok, saved} = SessionStore.load(Session.session_id(session), dir)
    assert [%{status: {:completed, ^result}}] = saved.continuation.tool_checkpoint.calls

    assert :ok =
             Call.call(
               session,
               {:complete_tool_effect, request.request_id, checkpoint_id, "expiry-call", result,
                nil, nil}
             )

    send_provider_event(session, %Event.ToolEnd{
      tool_call_id: "expiry-call",
      name: "shell",
      outcome: :error,
      reason: :approval_timeout,
      result: "Tool approval timed out",
      output: output,
      is_error: true
    })

    assert_receive {:agent_event, ^session,
                    {:tool_ended,
                     %Event.ToolEnd{outcome: :error, reason: :approval_timeout, output: ^output}}}

    refute_received {:agent_event, ^session, {:approval_resolved, ^target, :approval_timeout}}
    refute_received {:agent_event, ^session, {:approval_resolved, ^target, :reject}}
    refute_received {:agent_event, ^session, {:display_status_changed, ^raw_status}}
    refute_received {:agent_event, ^session, {:display_status_changed, :approval_waiting}}

    assert {:error, :approval_not_found} =
             Session.respond_to_approval(session, target, :approve_session)

    assert Session.list_tool_trust(session) == %{}
  end

  test "failed expiry save retires the live target without publishing a durable outcome",
       %{tmp_dir: dir} do
    %{session: session, target: target, output: output, waiter: waiter, raw_status: raw_status} =
      start_live_expiry(dir)

    sessions_dir = SessionStore.sessions_dir(dir)
    backup = sessions_dir <> ".before-expiry"
    assert :ok = File.rename(sessions_dir, backup)
    assert :ok = File.write(sessions_dir, "unavailable snapshot directory")

    try do
      send(waiter.pid, :expire)

      assert {:error, {:tool_outcome_persistence_failed, _reason}} =
               Task.await(waiter, wait_timeout())

      assert_receive {:agent_event, ^session, {:approval_resolved, ^target, :approval_timeout}}

      assert_receive {:agent_event, ^session, {:display_status_changed, ^raw_status}}

      snapshot = Session.editor_snapshot(session)
      assert snapshot.pending_approval == nil
      assert snapshot.status == raw_status
      assert snapshot.display_status == raw_status

      assert {:error, :no_pending_approval} =
               Session.respond_to_approval(session, target, :approve_session)

      assert {:tool_call,
              %ToolCall{
                status: :error,
                terminal_reason: nil,
                duration_ms: nil,
                output: ^output,
                result: explanation
              }} =
               Enum.find(Session.messages(session), &match?({:tool_call, _}, &1))

      assert explanation =~ "result persistence is uncertain"
      assert explanation =~ "Tool approval timed out"
      refute_received {:agent_event, ^session, {:tool_ended, %Event.ToolEnd{}}}
      refute_received {:agent_event, ^session, {:approval_resolved, ^target, :reject}}
      refute_received {:agent_event, ^session, {:approval_resolved, ^target, :approval_timeout}}
      refute_received {:agent_event, ^session, {:display_status_changed, ^raw_status}}
      assert Session.list_tool_trust(session) == %{}
    after
      assert :ok = File.rm(sessions_dir)
      assert :ok = File.rename(backup, sessions_dir)
    end

    assert {:ok, saved} = SessionStore.load(Session.session_id(session), dir)
    assert [%{status: :pending}] = saved.continuation.tool_checkpoint.calls

    send_provider_event(session, %Event.Error{
      kind: :provider_error,
      message: "Tool outcome persistence failed"
    })

    assert Session.editor_snapshot(session).pending_approval == nil
    assert Session.editor_snapshot(session).display_status == :error
    assert_receive {:agent_event, ^session, {:display_status_changed, :error}}

    assert {:tool_call, %ToolCall{terminal_reason: nil, output: ^output}} =
             Enum.find(Session.messages(session), &match?({:tool_call, _}, &1))

    refute_received {:agent_event, ^session, {:tool_ended, %Event.ToolEnd{}}}
  end

  test "completed reply summaries follow distinct committed paths per turn and survive branch restore",
       %{tmp_dir: dir} do
    session =
      start_persistence_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self()],
        session_store_dir: dir,
        persist?: false
      )

    assert %{created_at: %DateTime{} = created_at, connection: %{created_at: created_at}} =
             Session.editor_snapshot(session)

    before_prompt = System.monotonic_time(:millisecond)
    prompt_text = "edit two files"
    answer_text = "first result"
    prompt = {:user, prompt_text}
    answer = {:assistant, answer_text}
    file_a = Path.join(dir, "a.txt")
    file_b = Path.join(dir, "b.txt")

    assert :ok = Session.send_prompt(session, prompt_text)
    after_prompt = System.monotonic_time(:millisecond)
    assert_receive {:continuation_request, first}
    :ok = admit_stub_dispatch!(session, first.request_id)
    send_provider_event(session, %Event.AgentStart{})
    send_provider_event(session, %Event.ThinkingDelta{delta: "plan"})

    thinking = transcript_entry(session, {:thinking, "plan", false, nil})
    assert %DateTime{} = thinking.occurred_at
    send_provider_event(session, %Event.ThinkingDelta{delta: " edits"})

    assert %{id: thinking_id, occurred_at: thinking_at} = thinking

    assert %{id: ^thinking_id, occurred_at: ^thinking_at} =
             transcript_entry(session, {:thinking, "plan edits", false, nil})

    {_checkpoint, messages} = commit_reply_files(session, first, [file_a, file_a, file_b])

    send_provider_event(session, %Event.ToolFileChanged{
      tool_call_id: first.request_id <> "-0",
      path: Path.join(dir, "preview-only.txt"),
      before_content: :absent,
      after_content: "not committed"
    })

    send_provider_event(session, %Event.TextDelta{delta: "first"})

    assert %{id: answer_id, occurred_at: answer_at} =
             transcript_entry(session, {:assistant, "first"})

    send_provider_event(session, %Event.TextDelta{delta: " result"})

    assert %{id: ^answer_id, occurred_at: ^answer_at, content_revision: answer_revision} =
             transcript_entry(session, answer)

    {:snapshot, %{cursor: cursor}} = Session.transcript_since(session, :snapshot)
    usage = %MingaAgent.TurnUsage{input: 3, output: 2, cache_read: 0, cache_write: 0, cost: 0.0}

    outcome = Outcome.new(first, messages ++ [Context.assistant(answer_text)])
    before_completion = System.monotonic_time(:millisecond)
    send_provider_event(session, %Event.AgentEnd{outcome: outcome, usage: usage})
    assert Session.status(session) == :idle

    assert {:changes, %{entries: changed}} = Session.transcript_since(session, cursor)

    assert %{
             id: ^answer_id,
             content_revision: ^answer_revision,
             occurred_at: ^answer_at,
             reply_summary: %{files_changed: 2, duration_ms: duration} = first_summary
           } = Enum.find(changed, &(&1.id == answer_id))

    assert duration >= before_completion - after_prompt
    assert duration <= System.monotonic_time(:millisecond) - before_prompt

    assert %{occurred_at: %DateTime{} = user_at, reply_summary: nil} =
             transcript_entry(session, prompt)

    second_text = "second result"
    second_answer = {:assistant, second_text}
    assert :ok = Session.send_prompt(session, "edit the first file again")
    assert_receive {:continuation_request, second}
    :ok = admit_stub_dispatch!(session, second.request_id)
    send_provider_event(session, %Event.AgentStart{})

    {_checkpoint, messages} = commit_reply_files(session, second, [file_a])
    send_provider_event(session, %Event.TextDelta{delta: second_text})

    notice = "A notice that is not a reply entry."
    send_provider_event(session, %Event.SystemMessage{message: notice})

    publish_live_baseline!(session)
    outcome = Outcome.new(second, messages ++ [Context.assistant(second_text)])
    send_provider_event(session, %Event.AgentEnd{outcome: outcome})
    assert Session.status(session) == :idle

    assert %{reply_summary: %{files_changed: 1} = second_summary, occurred_at: second_at} =
             transcript_entry(session, second_answer)

    assert %{reply_summary: nil} = transcript_entry(session, {:system, notice, :info})

    record_id = Session.session_id(session)
    assert {:ok, saved} = SessionStore.load(record_id, dir)
    assert %{^answer_id => %{reply_summary: ^first_summary}} = saved.entry_facts

    branch_index =
      Enum.find_index(Session.messages_with_ids(session), &(elem(&1, 0) == answer_id))

    assert {:ok, _notice} = Session.branch_at(session, branch_index)
    refute transcript_entry(session, second_answer)

    assert :ok = Session.new_session(session)
    assert :ok = Session.load_session(session, record_id)

    assert %{created_at: ^created_at, connection: %{created_at: ^created_at}} =
             Session.editor_snapshot(session)

    assert %{occurred_at: ^user_at} = transcript_entry(session, prompt)

    assert %{occurred_at: ^answer_at, reply_summary: ^first_summary} =
             transcript_entry(session, answer)

    assert :ok = Session.switch_branch(session, 1)

    assert %{occurred_at: ^second_at, reply_summary: ^second_summary} =
             transcript_entry(session, second_answer)
  end

  test "stopped and yielded editing replies do not persist completed footers", %{tmp_dir: dir} do
    for termination <- [:stop, :yield] do
      session =
        start_persistence_session(
          provider: Minga.Test.SessionContinuationProvider,
          provider_opts: [test_pid: self()],
          session_store_dir: dir,
          persist?: true
        )

      record_id = Session.session_id(session)
      assert :ok = Session.send_prompt(session, "edit a file and wait")
      assert_receive {:continuation_request, request}
      :ok = admit_stub_dispatch!(session, request.request_id)
      send_provider_event(session, %Event.AgentStart{})

      {checkpoint_id, messages} =
        commit_reply_files(session, request, [Path.join(dir, "one.txt")])

      {:snapshot, %{entries: entries}} = Session.transcript_since(session, :snapshot)

      [%{id: tool_id, occurred_at: %DateTime{}}] =
        Enum.filter(entries, &match?(%{message: {:tool_call, _}}, &1))

      case termination do
        :stop ->
          assert :ok = Session.stop_turn(session, Session.editor_snapshot(session).stop_target)
          assert Session.status(session) == :stopped

        :yield ->
          :ok = admit_stub_dispatch!(session, request.request_id, {:checkpoint, checkpoint_id})
          send(session, {:session_drain, :settle, self()})
          assert_receive {:session_drain_state, ^record_id, true}

          send_provider_event(session, %Event.AgentEnd{
            outcome: Outcome.yielded(request, messages)
          })

          assert Session.status(session) == :idle
      end

      assert {:ok,
              %{file_changes: [%FileChange{}], entry_facts: facts, completed_turns: completed}} =
               SessionStore.load(record_id, dir)

      assert completed == 0
      assert %{^tool_id => %{reply_summary: nil}} = facts
      assert Enum.all?(facts, fn {_id, fact} -> is_nil(fact.reply_summary) end)
    end
  end

  defp commit_reply_files(session, request, paths) do
    calls =
      Enum.with_index(paths, fn path, index ->
        %{
          tool_call_id: "#{request.request_id}-#{index}",
          name: "write_file",
          arguments: %{"path" => path}
        }
      end)

    assistant =
      Context.assistant("",
        tool_calls:
          Enum.map(calls, fn call ->
            ReqLLM.ToolCall.new(call.tool_call_id, call.name, JSON.encode!(call.arguments))
          end)
      )

    checkpoint_messages = request.messages ++ [assistant]

    assert {:ok, checkpoint_id} =
             Call.call(
               session,
               {:checkpoint_tool_group, request.request_id, checkpoint_messages, calls}
             )

    results =
      Enum.map(calls, fn %{tool_call_id: id, name: name, arguments: args} ->
        identity = {request.request_id, checkpoint_id, id}

        send_provider_event(session, %Event.ToolStart{
          tool_call_id: id,
          name: name,
          args: args,
          invocation_key: identity
        })

        assert {:ok, _store} =
                 Call.call(
                   session,
                   {:admit_tool_effect, request.request_id, checkpoint_id, id, name, args}
                 )

        result =
          Context.tool_result_message(name, id, "written", %{
            tool_outcome: :complete,
            is_error: false
          })

        change = %FileChange{
          identity: identity,
          path: args["path"],
          before: :absent,
          after: :unavailable
        }

        assert :ok =
                 Call.call(
                   session,
                   {:complete_tool_effect, request.request_id, checkpoint_id, id, result, change,
                    nil}
                 )

        send_provider_event(session, %Event.ToolEnd{
          tool_call_id: id,
          name: name,
          outcome: :complete,
          result: "written"
        })

        result
      end)

    {checkpoint_id, checkpoint_messages ++ results}
  end

  defp transcript_entry(session, message) do
    {:snapshot, snapshot} = Session.transcript_since(session, :snapshot)
    Enum.find(snapshot.entries, &(&1.message == message))
  end

  test "committed file sources revise only their own transcript row when a later turn reuses a call ID",
       %{tmp_dir: dir} do
    session =
      start_persistence_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self()],
        session_store_dir: dir,
        persist?: true,
        start_job_owner?: false
      )

    id = "reused"
    name = "write_file"
    large = Enum.map_join(1..258, &"new-#{&1}\n")

    receipts =
      for {file, contents, counts} <- [
            {"first.txt", large, nil},
            {"second.txt", "second\n", {1, 1}}
          ] do
        assert :ok = Session.send_prompt(session, "Edit #{file}")
        assert_receive {:continuation_request, request}
        :ok = admit_stub_dispatch!(session, request.request_id)
        send_provider_event(session, %Event.AgentStart{})

        path = Path.join(dir, file)
        args = %{"path" => file}
        calls = [%{tool_call_id: id, name: name, arguments: args}]

        assistant =
          Context.assistant("", tool_calls: [ReqLLM.ToolCall.new(id, name, JSON.encode!(args))])

        messages = request.messages ++ [assistant]

        assert {:ok, checkpoint} =
                 Call.call(session, {:checkpoint_tool_group, request.request_id, messages, calls})

        key = {request.request_id, checkpoint, id}

        send_provider_event(session, %Event.ToolStart{
          tool_call_id: id,
          name: name,
          args: args,
          invocation_key: key
        })

        assert {:ok, _store} =
                 Call.call(
                   session,
                   {:admit_tool_effect, request.request_id, checkpoint, id, name, args}
                 )

        assert {:snapshot, snapshot} = Session.transcript_since(session, :snapshot)

        assert %{
                 id: row,
                 content_revision: running,
                 message: {:tool_call, %{status: :running, source: nil}}
               } =
                 Enum.find(
                   snapshot.entries,
                   &match?(%{message: {:tool_call, %{invocation_key: ^key}}}, &1)
                 )

        text = "Wrote #{file}"

        result =
          Context.tool_result_message(name, id, text, %{tool_outcome: :complete, is_error: false})

        source = %{identity: key, path: path}

        change = %FileChange{
          identity: key,
          path: path,
          before: :unavailable,
          after: :unavailable,
          source_verified?: true
        }

        assert :ok =
                 Call.call(
                   session,
                   {:complete_tool_effect, request.request_id, checkpoint, id, result, change,
                    counts}
                 )

        send_provider_event(session, %Event.ToolFileChanged{
          tool_call_id: id,
          path: path,
          before_content: "original\n",
          after_content: contents
        })

        send_provider_event(session, %Event.ToolEnd{
          tool_call_id: id,
          name: name,
          result: text,
          outcome: :complete
        })

        assert {:changes, %{entries: revised}} =
                 Session.transcript_since(session, snapshot.cursor)

        assert [
                 %{
                   id: ^row,
                   content_revision: revision,
                   message:
                     {:tool_call,
                      %ToolCall{
                        invocation_key: ^key,
                        source: ^source,
                        status: :complete,
                        result: ^text,
                        diff_counts: ^counts,
                        preview: preview
                      }}
                 }
               ] = Enum.filter(revised, &match?(%{message: {:tool_call, _}}, &1))

        assert revision > running

        if is_nil(counts) do
          assert %{kind: :target, lines: lines} = preview
          assert "Change is too large to preview." in lines
        end

        outcome = Outcome.new(request, messages ++ [result, Context.assistant("Done.")])
        send_provider_event(session, %Event.AgentEnd{outcome: outcome})
        assert Session.status(session) == :idle

        {row, source, text, counts}
      end

    [{first, first_source, _, _}, {second, second_source, _, _}] = receipts
    refute first == second
    refute first_source.identity == second_source.identity

    assert {:ok, saved} = SessionStore.load(Session.session_id(session), dir)

    saved_receipts =
      for {row,
           {:tool_call,
            %ToolCall{
              id: ^id,
              status: :complete,
              source: source,
              result: text,
              diff_counts: counts
            }}} <-
            Enum.zip(saved.message_ids, saved.messages),
          do: {row, source, text, counts}

    assert saved_receipts == receipts

    assert MapSet.new(saved.file_changes, &{&1.identity, &1.path}) ==
             MapSet.new(receipts, fn {_, source, _, _} -> {source.identity, source.path} end)
  end

  test "only successful admitted and saved file mutations receive source references", %{
    tmp_dir: dir
  } do
    session =
      start_persistence_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self()],
        session_store_dir: dir,
        persist?: true
      )

    assert :ok = Session.send_prompt(session, "mutate files")
    assert_receive {:continuation_request, request}
    :ok = admit_stub_dispatch!(session, request.request_id)

    cases = [
      {"failed", :error, :admitted, :unavailable},
      {"denied", :denied, :pending, :unavailable},
      {"unadmitted", :complete, :pending, :unavailable},
      {"deleted", :complete, :admitted, :absent},
      {"no-op", :complete, :admitted, nil},
      {"unsaved", :complete, :admitted, :unavailable}
    ]

    args = %{"path" => "provider-argument.txt"}

    calls =
      for {id, _, _, _} <- cases, do: %{tool_call_id: id, name: "write_file", arguments: args}

    assistant =
      ReqLLM.Context.assistant("",
        tool_calls:
          Enum.map(calls, &ReqLLM.ToolCall.new(&1.tool_call_id, &1.name, JSON.encode!(args)))
      )

    assert {:ok, checkpoint_id} =
             Call.call(
               session,
               {:checkpoint_tool_group, request.request_id,
                Enum.concat(request.messages, [assistant]), calls}
             )

    send_provider_event(session, %Event.AgentStart{})

    for {id, outcome, admission, after_side} <- cases do
      identity = {request.request_id, checkpoint_id, id}
      path = Path.join(dir, id <> ".txt")

      send_provider_event(session, %Event.ToolStart{
        tool_call_id: id,
        name: "write_file",
        args: args,
        invocation_key: identity
      })

      if admission == :admitted do
        assert {:ok, _store} =
                 Call.call(
                   session,
                   {:admit_tool_effect, request.request_id, checkpoint_id, id, "write_file", args}
                 )
      end

      change =
        if after_side do
          %FileChange{
            identity: identity,
            path: path,
            before: if(after_side == :absent, do: :unavailable, else: :absent),
            after: after_side
          }
        end

      result =
        ReqLLM.Context.tool_result_message("write_file", id, "result #{id}", %{
          tool_outcome: outcome,
          is_error: outcome != :complete
        })

      completion =
        if admission == :pending and outcome == :denied do
          {:cancel_unadmitted_tool, request.request_id, checkpoint_id, id, result}
        else
          {:complete_tool_effect, request.request_id, checkpoint_id, id, result, change, nil}
        end

      cond do
        id == "unsaved" ->
          sessions_dir = SessionStore.sessions_dir(dir)
          backup = sessions_dir <> ".before-mutation"
          File.rename!(sessions_dir, backup)
          File.write!(sessions_dir, "snapshot directory unavailable")

          try do
            assert {:error, {:tool_outcome_persistence_failed, _reason}} =
                     Call.call(session, completion)
          after
            File.rm!(sessions_dir)
            File.rename!(backup, sessions_dir)
          end

        id == "unadmitted" ->
          assert {:error, {:tool_outcome_persistence_failed, :effect_not_admitted}} =
                   Call.call(session, completion)

        true ->
          assert :ok = Call.call(session, completion)
      end

      assert {:tool_call, %ToolCall{source: nil}} =
               Enum.find(Session.messages(session), &match?({:tool_call, %{id: ^id}}, &1))
    end

    assert {:ok, saved} = SessionStore.load(Session.session_id(session), dir)
    refute Enum.any?(saved.file_changes, &match?({_, _, "unsaved"}, &1.identity))

    assert Enum.all?(saved.messages, fn
             {:tool_call, %ToolCall{source: nil}} -> true
             {:tool_call, _} -> false
             _ -> true
           end)
  end

  test "restart installs each saved outcome before ToolEnd without reviving approvals",
       %{tmp_dir: dir} do
    {:ok, request, continuation} =
      Continuation.begin_request(
        Continuation.new(),
        "request-display-recovery",
        1,
        "write a file"
      )

    arguments = %{"path" => "a.txt", "content" => "saved"}
    encoded_arguments = JSON.encode!(arguments)

    cases = [
      {"complete", :complete, nil},
      {"denied", :denied, nil},
      {"cancelled", :cancelled, nil},
      {"error", :error, nil},
      {"approval-timeout", :error, :approval_timeout}
    ]

    calls =
      for {id, _, _} <- cases, do: %{tool_call_id: id, name: "write_file", arguments: arguments}

    assistant =
      ReqLLM.Context.assistant("",
        tool_calls:
          Enum.map(calls, &ReqLLM.ToolCall.new(&1.tool_call_id, &1.name, encoded_arguments))
      )

    assert {:ok, checkpoint_id, checkpoint} =
             Continuation.checkpoint_tool_group(
               admit_continuation_dispatch(continuation, request.request_id),
               request.request_id,
               Enum.concat(request.messages, [assistant]),
               calls
             )

    completed =
      Enum.reduce(cases, checkpoint, fn {id, outcome, reason}, candidate ->
        metadata = %{is_error: outcome != :complete, tool_outcome: outcome}
        metadata = if reason, do: Map.put(metadata, :tool_outcome_reason, reason), else: metadata
        result = ReqLLM.Context.tool_result_message("write_file", id, "saved #{id}", metadata)

        if outcome == :denied or reason == :approval_timeout do
          assert {:ok, updated} =
                   Continuation.cancel_unadmitted_tool(
                     candidate,
                     request.request_id,
                     checkpoint_id,
                     id,
                     result
                   )

          updated
        else
          assert {:ok, admitted} =
                   Continuation.admit_tool_effect(
                     candidate,
                     request.request_id,
                     checkpoint_id,
                     id,
                     "write_file",
                     arguments
                   )

          assert {:ok, updated} =
                   Continuation.complete_tool_effect(
                     admitted,
                     request.request_id,
                     checkpoint_id,
                     id,
                     result
                   )

          updated
        end
      end)

    record_id = "saved-before-display"

    historical_key = {"older-request", "older-checkpoint", "complete"}
    historical_source = %{identity: historical_key, path: Path.join(dir, "previous.txt")}

    historical_call =
      ToolCall.new("complete", "write_file", arguments, historical_key)
      |> ToolCall.complete("previous result")
      |> ToolCall.bind_source(historical_source)

    messages =
      for %{tool_call_id: id} <- calls,
          do: {:tool_call, ToolCall.new(id, "write_file", arguments)}

    messages = [{:tool_call, historical_call} | messages]

    file_changes = [
      %FileChange{
        identity: historical_key,
        path: historical_source.path,
        source_verified?: true,
        before: :absent,
        after: :unavailable
      },
      %FileChange{
        identity: {request.request_id, checkpoint_id, "complete"},
        path: Path.join(dir, "legacy.txt"),
        before: :absent,
        after: :unavailable
      }
    ]

    assert :ok =
             SessionStore.save(
               %{
                 id: record_id,
                 timestamp: "2026-01-01T00:00:00Z",
                 model_name: "test-model",
                 provider_name: "test",
                 messages: messages,
                 file_changes: file_changes,
                 continuation: completed,
                 usage: %MingaAgent.TurnUsage{}
               },
               dir
             )

    session =
      start_persistence_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self()],
        session_store_dir: dir,
        persist?: true
      )

    # The saved record has no delivered ToolEnd messages. Restoring it installs
    # the whole checkpoint's outcomes on their original calls.
    restore = :gen_server.send_request(session, {:load_session, record_id, nil})
    assert {:reply, :ok} = :gen_server.receive_response(restore, :infinity)

    restored = Map.new(for {:tool_call, call} <- Session.messages(session), do: {call.id, call})

    for {id, outcome, reason} <- cases do
      result = "saved #{id}"

      assert %ToolCall{status: ^outcome, terminal_reason: ^reason, result: ^result, source: nil} =
               restored[id]
    end

    assert [{:tool_call, %ToolCall{source: ^historical_source, result: "previous result"}} | _] =
             Session.messages(session)

    assert Session.editor_snapshot(session).pending_approval == nil
    assert Session.editor_snapshot(session).display_status == :idle
  end

  test "loading a retained tool result uses the session's configured artifact runtime after restart",
       %{tmp_dir: dir} do
    runtime = start_artifact_runtime(dir)
    record = "private-runtime-load"
    key = {:delivery, "private-runtime-checkpoint", "read"}
    {:ok, store} = ArtifactStores.ensure_record(record, runtime)
    {:ok, output} = MingaAgent.Tools.OutputCapture.bytes(store, key, "original retained text", [])
    tool_call = ToolCall.new("read", "read_file") |> ToolCall.complete(output.view, output)

    assert :ok =
             SessionStore.save(
               %{
                 id: record,
                 timestamp: "2026-01-01T00:00:00Z",
                 model_name: "test-model",
                 provider_name: "test",
                 messages: [{:tool_call, tool_call}],
                 continuation: Continuation.new(),
                 usage: %MingaAgent.TurnUsage{}
               },
               dir,
               artifact_runtime: runtime
             )

    assert :ok = ArtifactStore.release(store, key)
    assert :ok = DynamicSupervisor.terminate_child(runtime.store_supervisor, store)

    session =
      start_persistence_session(
        provider: Minga.Test.SessionMockProvider,
        provider_opts: [],
        session_store_dir: dir,
        artifact_runtime: runtime
      )

    assert :ok = Session.load_session(session, record)

    assert [{:tool_call, %ToolCall{status: :complete, output: restored}}] =
             Session.messages(session)

    {:ok, reopened} = ArtifactStores.ensure_record(record, runtime)

    assert {:ok, %{bytes: "original retained text"}} =
             ArtifactStore.fetch(reopened, restored.reference, restored.selection)
  end

  test "live Stop and provider death reconcile retained output without replacing a saved winner",
       %{tmp_dir: dir} do
    runtime = start_artifact_runtime(dir)

    # :stop is the old abort; :user_stop is Stop (⌘. or SPC a s), which ends the turn stopped.
    for interruption <- [:stop, :user_stop, :provider_death] do
      session =
        start_persistence_session(
          provider_restart_backoff_base_ms: 30_000,
          provider_restart_backoff_max_ms: 30_000,
          provider: Minga.Test.SessionContinuationProvider,
          provider_opts: [test_pid: self()],
          session_store_dir: dir,
          persist?: interruption == :user_stop,
          artifact_runtime: runtime
        )

      assert :ok = Session.subscribe(session)

      record_id = Session.session_id(session)
      assert :ok = Session.send_prompt(session, "inspect")
      assert_receive {:continuation_request, request}
      :ok = admit_stub_dispatch!(session, request.request_id)
      args = %{"command" => "pwd"}
      call_ids = ["retained-stop", "legacy-stop", "unadmitted-stop", "saved-stop"]
      calls = Enum.map(call_ids, &%{tool_call_id: &1, name: "shell", arguments: args})

      assistant =
        ReqLLM.Context.assistant("",
          tool_calls: Enum.map(call_ids, &ReqLLM.ToolCall.new(&1, "shell", JSON.encode!(args)))
        )

      assert {:ok, checkpoint_id} =
               Call.call(
                 session,
                 {:checkpoint_tool_group, request.request_id, request.messages ++ [assistant],
                  calls}
               )

      send_provider_event(session, %Event.AgentStart{})

      for id <- call_ids do
        send_provider_event(session, %Event.ToolStart{tool_call_id: id, name: "shell", args: args})
      end

      assert Session.status(session) == :tool_executing

      assert {:ok, store} =
               Call.call(
                 session,
                 {:admit_tool_effect, request.request_id, checkpoint_id, "retained-stop", "shell",
                  args}
               )

      for id <- ["legacy-stop", "saved-stop"] do
        assert {:ok, ^store} =
                 Call.call(
                   session,
                   {:admit_tool_effect, request.request_id, checkpoint_id, id, "shell", args}
                 )
      end

      {:ok, retained} =
        MingaAgent.Tools.OutputCapture.bytes(
          store,
          {:delivery, checkpoint_id, "retained-stop"},
          "exact pre-Stop bytes",
          []
        )

      {:ok, saved_output} =
        MingaAgent.Tools.OutputCapture.bytes(
          store,
          {:delivery, checkpoint_id, "saved-stop"},
          "exact saved result",
          []
        )

      send_provider_event(session, %Event.ToolUpdate{
        tool_call_id: "retained-stop",
        name: "shell",
        partial_result: "exact pre-Stop bytes"
      })

      send_provider_event(session, %Event.ToolUpdate{
        tool_call_id: "legacy-stop",
        name: "shell",
        partial_result: "legacy captured chunk\n"
      })

      saved_result =
        ReqLLM.Context.tool_result_message("shell", "saved-stop", saved_output.view, %{
          tool_outcome: :complete,
          is_error: false,
          output: saved_output
        })

      assert :ok =
               Call.call(
                 session,
                 {:complete_tool_effect, request.request_id, checkpoint_id, "saved-stop",
                  saved_result, nil, nil}
               )

      message_ids =
        Map.new(
          for {message_id, {:tool_call, call}} <- Session.messages_with_ids(session),
              do: {call.id, message_id}
        )

      assert :ok = Session.toggle_tool_collapse(session, message_ids["retained-stop"])
      assert :ok = Session.toggle_tool_collapse(session, message_ids["retained-stop"])
      assert :ok = Session.toggle_tool_collapse(session, message_ids["saved-stop"])

      if interruption == :provider_death do
        send_provider_event(session, %Event.ToolUpdate{
          tool_call_id: "unadmitted-stop",
          name: "shell",
          partial_result: "legacy pre-approval bytes"
        })
      end

      send_provider_event(session, %Event.ToolApproval{
        tool_call_id: "unadmitted-stop",
        name: "shell",
        args: args,
        reply_to: self()
      })

      target = Target.new(record_id, request.request_id, "unadmitted-stop")

      assert_receive {:agent_event, ^session, {:approval_pending, %Public{target: ^target}}}

      assert Session.editor_snapshot(session).display_status == :approval_waiting

      before_stop =
        Map.new(for {:tool_call, call} <- Session.messages(session), do: {call.id, call})

      refute before_stop["retained-stop"].collapsed
      refute before_stop["saved-stop"].collapsed
      assert before_stop["saved-stop"].status == :complete
      assert is_integer(before_stop["unadmitted-stop"].started_at)

      if interruption == :user_stop do
        send_provider_event(session, %Event.ThinkingDelta{delta: "thinking after tools"})
      else
        publish_live_baseline!(session)
      end

      expected_status =
        case interruption do
          :stop ->
            assert :ok = Session.abort(session)
            :idle

          :user_stop ->
            assert :ok = Session.stop_turn(session, {record_id, request.request_id})
            :stopped

          :provider_death ->
            Process.exit(Session.get_provider(session), :kill)
            assert_receive {:agent_event, ^session, {:status_changed, :error}}
            :error
        end

      assert Session.status(session) == expected_status
      assert_receive {:tool_approval_response, "unadmitted-stop", :reject}

      assert_receive {:agent_event, ^session, {:approval_resolved, ^target, :interrupted}}

      assert Session.editor_snapshot(session).pending_approval == nil
      stopped = Map.new(for {:tool_call, call} <- Session.messages(session), do: {call.id, call})
      assert {:ok, saved} = SessionStore.load(record_id, dir, artifact_runtime: runtime)
      assert saved.continuation.tool_checkpoint == nil

      if interruption == :user_stop do
        assert {:thinking, "thinking after tools", true, duration_ms} =
                 Enum.find(Session.messages(session), &match?({:thinking, _, _, _}, &1))

        assert is_integer(duration_ms) and duration_ms >= 1

        assert {:thinking, "thinking after tools", true, ^duration_ms} =
                 Enum.find(saved.messages, &match?({:thinking, _, _, _}, &1))
      end

      results =
        Map.new(
          for %ReqLLM.Message{role: :tool, tool_call_id: id} = message <-
                saved.continuation.messages,
              do: {id, message}
        )

      # A step the user stopped reads as stopped, not failed; the model is still told
      # its outcome is uncertain.
      step_status = if interruption == :user_stop, do: :cancelled, else: :error

      for id <- ["retained-stop", "legacy-stop"] do
        assert stopped[id].status == step_status
        assert stopped[id].terminal_reason == nil
        assert stopped[id].is_error
        refute stopped[id].collapsed
        assert results[id].metadata.tool_outcome == :error
        assert results[id].metadata.is_error
        assert results[id].metadata.minga_effect_status == :indeterminate
        assert Map.get(results[id].metadata, :tool_outcome_reason) == nil

        assert stopped[id].result =~
                 "Tool effect outcome is indeterminate after interruption. The call was not rerun."
      end

      assert stopped["retained-stop"].output.reference == retained.reference
      assert results["retained-stop"].metadata.output === stopped["retained-stop"].output

      assert results["retained-stop"].content ==
               [ReqLLM.Message.ContentPart.text(stopped["retained-stop"].result)]

      assert {:ok, %{bytes: "exact pre-Stop bytes"}} =
               ArtifactStore.fetch(
                 store,
                 retained.reference,
                 stopped["retained-stop"].output.selection
               )

      assert stopped["legacy-stop"].output == nil
      assert stopped["legacy-stop"].result =~ "legacy captured chunk\n"
      assert Map.get(results["legacy-stop"].metadata, :output) == nil
      expected_outcome = if interruption in [:stop, :user_stop], do: :cancelled, else: :error
      expected_reason = if expected_outcome == :cancelled, do: :before_execution
      assert stopped["unadmitted-stop"].status == expected_outcome
      assert stopped["unadmitted-stop"].duration_ms == nil
      assert stopped["unadmitted-stop"].terminal_reason == expected_reason
      assert stopped["unadmitted-stop"].collapsed == before_stop["unadmitted-stop"].collapsed
      assert results["unadmitted-stop"].metadata.tool_outcome == expected_outcome
      assert results["unadmitted-stop"].metadata.is_error
      assert results["unadmitted-stop"].metadata.minga_effect_status == :not_executed

      if interruption == :provider_death do
        assert stopped["unadmitted-stop"].result =~
                 "Tool call was not executed because interruption occurred before durable effect admission."

        assert stopped["unadmitted-stop"].result =~ "legacy pre-approval bytes"
      end

      reconciliation_notice? =
        Enum.any?(Session.messages(session), fn
          {:system, text, _level} -> text =~ "reconciled without replay"
          _message -> false
        end)

      assert reconciliation_notice? == (interruption != :user_stop)

      assert stopped["saved-stop"] === before_stop["saved-stop"]
      assert results["saved-stop"] === saved_result

      assert {:ok, %{bytes: "exact saved result"}} =
               ArtifactStore.fetch(store, saved_output.reference, saved_output.selection)

      assert :ok = Session.abort(session)

      assert Map.new(for {:tool_call, call} <- Session.messages(session), do: {call.id, call}) ===
               stopped
    end
  end

  test "restart reconciles admitted and pending calls without replay and preserves opaque provider content",
       %{tmp_dir: dir} do
    runtime = start_artifact_runtime(dir)
    record_id = "interrupted-checkpoint"

    {:ok, request, continuation} =
      Continuation.begin_request(Continuation.new(), "request-#{record_id}", 1, [
        ReqLLM.Message.ContentPart.text("inspect"),
        ReqLLM.Message.ContentPart.image(<<0, 255, 10>>, "image/png")
      ])

    assistant = %ReqLLM.Message{
      role: :assistant,
      content: [
        ReqLLM.Message.ContentPart.provider_block(:anthropic, %{
          "type" => "server_tool_use",
          "signature" => <<9, 0, 9>>
        })
      ],
      metadata: %{response_id: "response-interrupted", phase: :analysis},
      tool_calls: [
        ReqLLM.ToolCall.new(
          "call-interrupted",
          "write_file",
          ~s({"path":"a","content":"b","mode":"create"})
        ),
        ReqLLM.ToolCall.new(
          "call-pending",
          "write_file",
          ~s({"path":"a","content":"b","mode":"create"})
        )
      ],
      reasoning_details: [
        %ReqLLM.Message.ReasoningDetails{
          text: "opaque reasoning",
          signature: <<1, 2, 255>>,
          encrypted?: true,
          provider: :anthropic,
          format: "anthropic-v1",
          index: 0,
          provider_data: %{"redacted" => <<3, 0, 4>>}
        }
      ]
    }

    arguments = %{"path" => "a", "content" => "b", "mode" => "create"}

    {:ok, checkpoint_id, checkpointed} =
      Continuation.checkpoint_tool_group(
        admit_continuation_dispatch(continuation, request.request_id),
        request.request_id,
        Enum.concat(request.messages, [assistant]),
        [
          %{
            tool_call_id: "call-interrupted",
            name: "write_file",
            arguments: arguments
          },
          %{
            tool_call_id: "call-pending",
            name: "write_file",
            arguments: arguments
          }
        ]
      )

    {:ok, admitted} =
      Continuation.admit_tool_effect(
        checkpointed,
        request.request_id,
        checkpoint_id,
        "call-interrupted",
        "write_file",
        arguments
      )

    {:ok, artifact_store} = ArtifactStores.ensure_record(record_id, runtime)

    {:ok, capture_spec} =
      CaptureSpec.new(
        media_type: "text/plain",
        mode: :bytes,
        owner_pid: self(),
        delivery_key: {:delivery, checkpoint_id, "call-interrupted"}
      )

    {:ok, capture} = ArtifactStore.begin(artifact_store, capture_spec)

    assert {:ok, _progress} =
             ArtifactStore.append(artifact_store, capture, "exact pre-crash output")

    assert {:ok, retained} = ArtifactStore.finish(artifact_store, capture, :complete)

    assert :ok =
             SessionStore.save(
               %{
                 id: record_id,
                 timestamp: "2026-01-01T00:00:00Z",
                 model_name: "test-model",
                 provider_name: "test",
                 messages: [
                   {:user, "inspect"},
                   {:tool_call, ToolCall.new("call-interrupted", "write_file", arguments)},
                   {:tool_call, ToolCall.new("call-pending", "write_file", arguments)}
                 ],
                 continuation: admitted,
                 usage: %MingaAgent.TurnUsage{}
               },
               dir,
               artifact_runtime: runtime
             )

    session =
      start_persistence_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self()],
        session_store_dir: dir,
        persist?: true,
        artifact_runtime: runtime
      )

    assert :ok = Session.load_session(session, record_id)

    assert Enum.any?(Session.messages(session), fn
             {:system, message, :error} ->
               message =~ "explicit indeterminate result" and message =~ "without replaying"

             _message ->
               false
           end)

    assert {:ok, recovered} = SessionStore.load(record_id, dir, artifact_runtime: runtime)
    assert recovered.continuation.tool_checkpoint == nil
    assert Enum.at(recovered.continuation.messages, -3) === assistant

    assert [not_executed_result, indeterminate_result | _rest] =
             Enum.reverse(recovered.continuation.messages)

    assert indeterminate_result.metadata.minga_effect_status == :indeterminate
    assert indeterminate_result.metadata.output.reference == retained.reference
    assert indeterminate_result.metadata.tool_outcome == :error
    assert indeterminate_result.metadata.is_error
    assert not_executed_result.metadata.tool_outcome == :error
    assert not_executed_result.metadata.is_error
    assert not_executed_result.metadata.minga_effect_status == :not_executed
    assert Session.editor_snapshot(session).pending_approval == nil
    restored = Map.new(for {:tool_call, call} <- Session.messages(session), do: {call.id, call})
    assert restored["call-interrupted"].status == :error
    assert restored["call-interrupted"].terminal_reason == nil
    assert restored["call-interrupted"].output === indeterminate_result.metadata.output
    assert restored["call-pending"].status == :error
    assert restored["call-pending"].terminal_reason == nil

    assert not_executed_result.content ==
             [ReqLLM.Message.ContentPart.text(restored["call-pending"].result)]

    assert {:ok, %{bytes: "exact pre-crash output"}} =
             ArtifactStore.fetch(
               artifact_store,
               retained.reference,
               indeterminate_result.metadata.output.selection
             )

    recovery_boundary_id =
      Enum.find_value(Session.messages_with_ids(session), fn
        {id, {:tool_call, %ToolCall{id: "call-pending"}}} -> id
        _message -> nil
      end)

    assert {:ok, branch} =
             Continuation.branch_at(
               recovered.continuation,
               "recovered-effects",
               recovery_boundary_id
             )

    assert branch.messages == recovered.continuation.messages
    assert :ok = Session.send_prompt(session, "continue safely")
    assert_receive {:continuation_request, resumed_request}
    assert Enum.at(resumed_request.messages, -4) === assistant
    assert Enum.at(resumed_request.messages, -3).metadata.minga_effect_status == :indeterminate
    assert Enum.at(resumed_request.messages, -2).metadata.minga_effect_status == :not_executed
    assert [last_message | _rest] = Enum.reverse(resumed_request.messages)
    assert last_message == ReqLLM.Context.user("continue safely")
  end

  test "a restarted Session sends the exact durable provider continuation after display collapse",
       %{
         tmp_dir: dir
       } do
    session =
      start_persistence_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_capabilities: [:images],
        provider_opts: [test_pid: self()],
        session_store_dir: dir,
        persist?: true
      )

    session_id = Session.session_id(session)

    parts = [
      ReqLLM.Message.ContentPart.text("inspect this"),
      ReqLLM.Message.ContentPart.image(<<0, 255, 10>>, "image/png")
    ]

    assert :ok = Session.send_prompt(session, parts)
    assert_receive {:continuation_request, request}

    reasoning = %ReqLLM.Message.ReasoningDetails{
      text: "private provider reasoning",
      signature: <<0, 1, 255>>,
      encrypted?: true,
      provider: :anthropic,
      format: "anthropic-v1",
      index: 2,
      provider_data: %{"redacted_thinking" => <<3, 4, 5>>}
    }

    assistant_tool_message = %ReqLLM.Message{
      role: :assistant,
      content: [
        ReqLLM.Message.ContentPart.text("before"),
        ReqLLM.Message.ContentPart.provider_block(
          :anthropic,
          %{"type" => "server_tool_use", "signature" => <<9, 0, 9>>}
        ),
        ReqLLM.Message.ContentPart.text("after")
      ],
      metadata: %{response_id: "resp_resume", phase: :analysis, phase_items: ["item_1"]},
      tool_calls: [
        ReqLLM.ToolCall.new("call_resume", "read_file", ~s({"path":"README.md"}))
      ],
      reasoning_details: [reasoning]
    }

    messages =
      request.messages ++
        [
          assistant_tool_message,
          ReqLLM.Context.tool_result_message("read_file", "call_resume", "captured source", %{
            tool_outcome: :complete,
            is_error: false
          }),
          ReqLLM.Context.assistant("The attachment and source are readable.")
        ]

    assert :ok =
             Minga.Test.SessionContinuationProvider.complete(
               Session.get_provider(session),
               request,
               messages
             )

    Call.state(session)
    assert {:ok, saved} = SessionStore.load(session_id, dir)
    assert saved.continuation.messages == messages

    [{display_tool_id, {:tool_call, _tool_call}}] =
      Enum.filter(Session.messages_with_ids(session), fn {_id, message} ->
        match?({:tool_call, _}, message)
      end)

    assert :ok = Session.toggle_tool_collapse(session, display_tool_id)
    assert :ok = Session.toggle_all_tool_collapses(session)
    assert {:ok, collapsed_saved} = SessionStore.load(session_id, dir)
    assert collapsed_saved.continuation.messages == messages

    monitor_ref = Process.monitor(session)
    GenServer.stop(session, :normal)
    assert_receive {:DOWN, ^monitor_ref, :process, ^session, :normal}

    resumed =
      start_persistence_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self()],
        session_store_dir: dir,
        persist?: true
      )

    assert :ok = Session.load_session(resumed, session_id)
    assert :ok = Session.send_prompt(resumed, "Follow-up")
    assert_receive {:continuation_request, resumed_request}

    assert resumed_request.messages ==
             Enum.concat(messages, [ReqLLM.Context.user("Follow-up")])
  end

  test "archive and unarchive leave a live approval attached to the same tool call", %{
    tmp_dir: dir
  } do
    %{session: session, target: approval_target, waiter: waiter} = start_live_expiry(dir)

    %{
      connection: %{target: displayed},
      pending_approval: %Public{target: ^approval_target} = approval
    } =
      Session.editor_snapshot(session)

    for archived? <- [true, false] do
      assert :ok = Session.set_archived(displayed, archived?)
      assert Session.metadata(session).archived? == archived?

      assert %{pending_approval: ^approval, display_status: :approval_waiting} =
               Session.editor_snapshot(session)
    end

    send(waiter.pid, :expire)
    assert :ok = Task.await(waiter, wait_timeout())
  end

  test "Stop that cannot save reconciliation reports a failed task and waits for reload without retrying",
       %{tmp_dir: dir} do
    File.write!(Path.join(dir, "mix.exs"), "")
    {:ok, root} = Minga.Project.Root.canonical_path(dir)
    folder = MingaAgent.WorkingFolder.at(root)
    launch = MingaAgent.WorkingFolder.pin_launch(folder)
    {:ok, view} = MingaAgent.ProjectView.direct(root, launch_folder: launch)

    provider_opts =
      [project_view: view, project_root: root, working_folder: folder] ++
        Minga.Test.ScriptedProvider.script([:wait_for_abort])

    session =
      start_persistence_session(
        provider: Minga.Test.ScriptedProvider,
        provider_opts: provider_opts,
        session_store_dir: dir,
        persist?: true
      )

    session_id = Session.session_id(session)
    assert :ok = Session.subscribe(session)
    task = Session.request_task_prompt(session, "run effectful tool", "effect-task", launch)
    assert {:reply, :ok} = :gen_server.receive_response(task, wait_timeout())
    assert_receive {:task_turn_accepted, ^session, "effect-task", request_id}
    assert_receive {:scripted_provider_prompt, _provider, "run effectful tool"}
    assert %{request_id: ^request_id} = request = Call.state(session).continuation.active_request
    :ok = admit_stub_dispatch!(session, request.request_id)

    args = %{"path" => "effect.txt"}
    calls = [%{tool_call_id: "c1", name: "write_file", arguments: args}]

    assistant =
      ReqLLM.Context.assistant("",
        tool_calls: [ReqLLM.ToolCall.new("c1", "write_file", JSON.encode!(args))]
      )

    assert {:ok, checkpoint_id} =
             Call.call(
               session,
               {:checkpoint_tool_group, request.request_id,
                Enum.concat(request.messages, [assistant]), calls}
             )

    identity = {request.request_id, checkpoint_id, "c1"}

    send_provider_event(session, %Event.AgentStart{})

    send_provider_event(session, %Event.ToolStart{
      tool_call_id: "c1",
      name: "write_file",
      args: args,
      invocation_key: identity
    })

    assert {:ok, _store} =
             Call.call(
               session,
               {:admit_tool_effect, request.request_id, checkpoint_id, "c1", "write_file", args}
             )

    flush_pending_save(session)
    assert {:ok, durable_before_failure} = SessionStore.load(session_id, dir)
    refute is_nil(durable_before_failure.continuation.active_request)
    refute is_nil(durable_before_failure.continuation.tool_checkpoint)

    sessions_dir = SessionStore.sessions_dir(dir)
    backup = sessions_dir <> ".blocked"
    File.rename!(sessions_dir, backup)
    File.write!(sessions_dir, "blocked")

    with_save_trace(session, fn ->
      try do
        assert {:error, :effect_reconciliation_failed} =
                 Session.stop_turn(session, {session_id, request_id})

        assert_save_attempts(session, 1)
        assert Session.editor_snapshot(session).continue_target == nil

        assert_receive {:task_turn_completed, ^session, "effect-task", ^request_id,
                        {:failed, message, false}}

        assert message =~ "reload"
        assert Session.status(session) == :error
        refute {:system, "Stopped", :info} in Session.messages(session)
      after
        File.rm!(sessions_dir)
        File.rename!(backup, sessions_dir)
      end

      assert_persistence_frozen(session)
    end)

    blocked_state = Call.state(session)
    refute is_nil(blocked_state.continuation.active_request)
    refute is_nil(blocked_state.continuation.tool_checkpoint)

    assert {:ok, preserved_disk} = SessionStore.load(session_id, dir)

    assert preserved_disk.continuation.active_request ==
             durable_before_failure.continuation.active_request

    assert preserved_disk.continuation.tool_checkpoint ==
             durable_before_failure.continuation.tool_checkpoint

    assert {:error, :effect_reconciliation_required} = Session.send_prompt(session, "blocked")
    assert {:error, :effect_reconciliation_required} = Session.continue(session)
    assert {:error, :effect_reconciliation_required} = Session.branch_at(session, 1)
    assert {:error, :effect_reconciliation_required} = Session.switch_branch(session, 0)

    rev_before = blocked_state.continuation.revision
    msgs_before = Session.messages(session)
    assert :ok = Session.abort(session)
    assert :ok = Session.abort_for_id(session, session_id)
    assert Call.state(session).continuation.revision == rev_before
    assert Session.messages(session) == msgs_before

    assert :ok = Session.load_session(session, session_id)
    reconciled_state = Call.state(session)
    assert reconciled_state.continuation.active_request == nil
    assert reconciled_state.continuation.tool_checkpoint == nil
    assert [_] = reconciled_state.continuation.boundaries

    assert {:ok, reloaded_disk} = SessionStore.load(session_id, dir)
    assert reloaded_disk.continuation.active_request == nil
    assert reloaded_disk.continuation.tool_checkpoint == nil
  end

  test "Session allocates strictly monotone boundary IDs across branching, switching, continuing, stopping, and completion",
       %{tmp_dir: dir} do
    session =
      start_persistence_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self()],
        session_store_dir: dir,
        persist?: false
      )

    provider = Session.get_provider(session)
    assert :ok = Session.subscribe(session)

    turn_one_end = seed_two_completed_turns(session)

    assert {:ok, _notice} = Session.branch_at(session, turn_one_end)
    assert :ok = Session.switch_branch(session, 0)
    publish_live_baseline!(session)

    assert :ok = Session.send_prompt(session, "turn three")
    assert_receive {:continuation_request, req3}
    :ok = admit_stub_dispatch!(session, req3.request_id)

    args = %{"path" => "mono.txt"}
    calls = [%{tool_call_id: "m1", name: "write_file", arguments: args}]

    assistant =
      ReqLLM.Context.assistant("",
        tool_calls: [ReqLLM.ToolCall.new("m1", "write_file", JSON.encode!(args))]
      )

    assert {:ok, _cp_id} =
             Call.call(
               session,
               {:checkpoint_tool_group, req3.request_id, Enum.concat(req3.messages, [assistant]),
                calls}
             )

    %{stop_target: {_, _} = stop_target} = Session.editor_snapshot(session)
    assert :ok = Session.stop_turn(session, stop_target)
    assert_receive {:agent_event, ^session, {:status_changed, :stopped}}

    assert :ok = Session.continue(session)
    assert_receive {:continuation_request, req4}

    assert :ok =
             Minga.Test.SessionContinuationProvider.complete(
               provider,
               req4,
               Enum.concat(req4.messages, [ReqLLM.Context.assistant("answer continued")])
             )

    assert_receive {:agent_event, ^session, {:status_changed, :idle}}

    state = Call.state(session)
    boundary_ids = Enum.map(state.continuation.boundaries, & &1.transcript_id)
    assert [_, _, _, _ | _] = boundary_ids
    assert boundary_ids == Enum.sort(boundary_ids)
    assert boundary_ids == Enum.uniq(boundary_ids)
    assert Enum.max(boundary_ids) < state.continuation.next_boundary_id
    assert state.transcript.next_id >= state.continuation.next_boundary_id

    for branch <- Map.values(state.continuation.branch_messages) do
      assert branch.revision > 0 and branch.revision <= state.continuation.revision

      for boundary <- branch.boundaries do
        assert boundary.transcript_id < state.continuation.next_boundary_id
      end
    end

    assert {:ok, saved} = SessionStore.load(Session.session_id(session), dir)
    assert saved.continuation.next_boundary_id == state.continuation.next_boundary_id
  end

  test "Session.continue and Session.abort enforce AgentTurn preconditions across idle, failure, active, and blocked states" do
    session =
      start_persistence_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self()]
      )

    session_id = Session.session_id(session)
    assert :ok = Session.subscribe(session)

    # Idle session rejects continue and treats abort as a clean no-op.
    assert {:error, :turn_not_stopped} = Session.continue(session)
    idle_rev = Call.state(session).continuation.revision
    idle_msgs = Session.messages(session)
    assert :ok = Session.abort(session)
    assert :ok = Session.abort_for_id(session, session_id)
    assert Call.state(session).continuation.revision == idle_rev
    assert Session.messages(session) == idle_msgs

    # Failed state rejects continue and treats abort as a clean no-op.
    send_provider_event(session, %Event.Error{message: "provider down"})
    assert Session.status(session) == :error
    assert {:error, :turn_not_stopped} = Session.continue(session)
    err_rev = Call.state(session).continuation.revision
    err_msgs = Session.messages(session)
    assert :ok = Session.abort(session)
    assert :ok = Session.abort_for_id(session, session_id)
    assert Call.state(session).continuation.revision == err_rev
    assert Session.messages(session) == err_msgs

    # Active turn rejects continue with :turn_active.
    assert :ok = Session.send_prompt(session, "work")
    assert_receive {:continuation_request, _req}
    assert {:error, :request_active} = Session.continue(session)
    %{stop_target: {_, _} = stop_target} = Session.editor_snapshot(session)
    assert :ok = Session.stop_turn(session, stop_target)

    # Stopped state treats abort as a clean no-op.
    stopped_rev = Call.state(session).continuation.revision
    stopped_msgs = Session.messages(session)
    assert :ok = Session.abort(session)
    assert Call.state(session).continuation.revision == stopped_rev
    assert Session.messages(session) == stopped_msgs
  end

  defp start_live_expiry(dir) do
    session =
      start_persistence_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self()],
        session_store_dir: dir,
        persist?: false
      )

    assert :ok = Session.subscribe(session)
    assert :ok = Session.send_prompt(session, "inspect")
    assert_receive {:continuation_request, request}
    :ok = admit_stub_dispatch!(session, request.request_id)
    args = %{"command" => "pwd"}

    assistant =
      ReqLLM.Context.assistant("",
        tool_calls: [ReqLLM.ToolCall.new("expiry-call", "shell", JSON.encode!(args))]
      )

    assert {:ok, checkpoint_id} =
             Call.call(
               session,
               {:checkpoint_tool_group, request.request_id, request.messages ++ [assistant],
                [%{tool_call_id: "expiry-call", name: "shell", arguments: args}]}
             )

    send_provider_event(session, %Event.AgentStart{})

    send_provider_event(session, %Event.ToolStart{
      tool_call_id: "expiry-call",
      name: "shell",
      args: args
    })

    raw_status = Session.status(session)
    assert raw_status == :tool_executing

    assert_receive {:agent_event, ^session, {:display_status_changed, ^raw_status}}

    text = "Tool approval timed out"
    {:ok, selection} = Range.new(:full, :bytes, 0, byte_size(text), byte_size(text))
    {:ok, output} = Output.new(text, :complete, selection)

    result =
      ReqLLM.Context.tool_result_message("shell", "expiry-call", text, %{
        tool_outcome: :error,
        tool_outcome_reason: :approval_timeout,
        is_error: true,
        output: output
      })

    waiter =
      Task.async(fn ->
        receive do
          :expire ->
            Call.call(
              session,
              {:cancel_unadmitted_tool, request.request_id, checkpoint_id, "expiry-call", result}
            )
        end
      end)

    on_exit(fn -> Process.exit(waiter.pid, :kill) end)

    send_provider_event(session, %Event.ToolApproval{
      tool_call_id: "expiry-call",
      name: "shell",
      args: args,
      reply_to: waiter.pid
    })

    assert_receive {:agent_event, ^session,
                    {:approval_pending, %Public{target: target} = approval}}

    assert target == Target.new(Session.session_id(session), request.request_id, "expiry-call")
    assert Session.editor_snapshot(session).pending_approval == approval
    assert Session.editor_snapshot(session).display_status == :approval_waiting

    assert_receive {:agent_event, ^session, {:display_status_changed, :approval_waiting}}

    assert Process.alive?(waiter.pid)
    publish_live_baseline!(session)

    %{
      session: session,
      request: request,
      checkpoint_id: checkpoint_id,
      target: target,
      result: result,
      output: output,
      waiter: waiter,
      raw_status: raw_status
    }
  end

  test "Stop winning the race before ToolStart creates a strictly fresh boundary attached to a selectable transcript entry" do
    session =
      start_persistence_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self()]
      )

    assert :ok = Session.subscribe(session)

    turn_one_end = seed_two_completed_turns(session)

    assert {:ok, _branch_notice} = Session.branch_at(session, turn_one_end)

    pre_stop = Call.state(session).continuation
    prior_max_id = max_recorded_boundary_id(pre_stop)
    assert Enum.all?(pre_stop.boundaries, &(&1.transcript_id < prior_max_id))

    assert :ok = Session.send_prompt(session, "race stop")
    assert_receive {:continuation_request, req3}
    :ok = admit_stub_dispatch!(session, req3.request_id)

    args = %{"command" => "pwd"}

    calls = [
      %{tool_call_id: "race-1", name: "shell", arguments: args},
      %{tool_call_id: "race-2", name: "shell", arguments: args}
    ]

    assistant =
      ReqLLM.Context.assistant("",
        tool_calls:
          Enum.map(calls, &ReqLLM.ToolCall.new(&1.tool_call_id, "shell", JSON.encode!(args)))
      )

    assert {:ok, _cp_id} =
             Call.call(
               session,
               {:checkpoint_tool_group, req3.request_id, Enum.concat(req3.messages, [assistant]),
                calls}
             )

    %{stop_target: {_, _} = stop_target} = Session.editor_snapshot(session)
    assert :ok = Session.stop_turn(session, stop_target)
    assert_receive {:agent_event, ^session, {:status_changed, :stopped}}

    after_stop = Call.state(session)
    reconciled_boundary = List.last(after_stop.continuation.boundaries)
    assert reconciled_boundary.transcript_id > prior_max_id

    entries_with_ids = Session.messages_with_ids(session)

    reconciled_index =
      Enum.find_index(entries_with_ids, fn
        {_id, {:tool_call, %ToolCall{id: "race-2"}}} -> true
        _other -> false
      end)

    assert is_integer(reconciled_index)

    {selected_id, {:tool_call, %ToolCall{id: "race-2", status: :error}}} =
      Enum.at(entries_with_ids, reconciled_index)

    assert selected_id == reconciled_boundary.transcript_id
    assert {:ok, _msg} = Session.branch_at(session, reconciled_index)

    assert Enum.any?(
             Call.state(session).continuation.boundaries,
             &(&1.transcript_id == reconciled_boundary.transcript_id)
           )
  end

  test "early Stop with a reused tool ID preserves the earlier unkeyed transcript row" do
    session =
      start_persistence_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self()]
      )

    assert :ok = Session.subscribe(session)
    assert :ok = Session.send_prompt(session, "read the old file")
    assert_receive {:continuation_request, first}
    :ok = admit_stub_dispatch!(session, first.request_id)
    send_provider_event(session, %Event.AgentStart{})

    args = %{"path" => "example.txt"}

    send_provider_event(session, %Event.ToolStart{
      tool_call_id: "reused",
      name: "read_file",
      args: args
    })

    send_provider_event(session, %Event.ToolEnd{
      tool_call_id: "reused",
      name: "read_file",
      result: "Original contents",
      outcome: :complete
    })

    outcome =
      MingaAgent.Session.Outcome.new(first, first.messages ++ [Context.assistant("Read it.")])

    send_provider_event(session, %Event.AgentEnd{outcome: outcome})
    assert_receive {:agent_event, ^session, {:status_changed, :idle}}

    [{old_id, {:tool_call, %ToolCall{invocation_key: nil, result: "Original contents"} = old}}] =
      Enum.filter(Session.messages_with_ids(session), &match?({_, {:tool_call, _}}, &1))

    assert :ok = Session.send_prompt(session, "read it again")
    assert_receive {:continuation_request, second}
    :ok = admit_stub_dispatch!(session, second.request_id)

    calls = [%{tool_call_id: "reused", name: "read_file", arguments: args}]

    assistant =
      Context.assistant("",
        tool_calls: [ReqLLM.ToolCall.new("reused", "read_file", JSON.encode!(args))]
      )

    assert {:ok, checkpoint_id} =
             Call.call(
               session,
               {:checkpoint_tool_group, second.request_id, second.messages ++ [assistant], calls}
             )

    assert :ok = Session.stop_turn(session, Session.editor_snapshot(session).stop_target)
    identity = {second.request_id, checkpoint_id, "reused"}

    assert [
             {^old_id, {:tool_call, ^old}},
             {new_id, {:tool_call, %ToolCall{invocation_key: ^identity, status: :error}}}
           ] = Enum.filter(Session.messages_with_ids(session), &match?({_, {:tool_call, _}}, &1))

    index = Enum.find_index(Session.messages_with_ids(session), &(elem(&1, 0) == new_id))
    assert {:ok, _notice} = Session.branch_at(session, index)
  end

  test "Reload winning the race before ToolStart creates a strictly fresh boundary attached to a selectable transcript entry",
       %{tmp_dir: dir} do
    session =
      start_persistence_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self()],
        session_store_dir: dir,
        persist?: false
      )

    assert :ok = Session.subscribe(session)

    turn_one_end = seed_two_completed_turns(session)

    assert {:ok, _branch_notice} = Session.branch_at(session, turn_one_end)

    before_crash = Call.state(session).continuation
    prior_max_id = max_recorded_boundary_id(before_crash)
    assert Enum.all?(before_crash.boundaries, &(&1.transcript_id < prior_max_id))
    session_id = Session.session_id(session)

    assert :ok = Session.send_prompt(session, "race crash")
    assert_receive {:continuation_request, req3}
    :ok = admit_stub_dispatch!(session, req3.request_id)

    args = %{"command" => "ls"}
    calls = [%{tool_call_id: "reload-race", name: "shell", arguments: args}]

    assistant =
      ReqLLM.Context.assistant("",
        tool_calls: [ReqLLM.ToolCall.new("reload-race", "shell", JSON.encode!(args))]
      )

    assert {:ok, _cp_id} =
             Call.call(
               session,
               {:checkpoint_tool_group, req3.request_id, Enum.concat(req3.messages, [assistant]),
                calls}
             )

    publish_live_baseline!(session)

    reloaded =
      start_persistence_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self()],
        session_store_dir: dir,
        persist?: true
      )

    assert :ok = Session.load_session(reloaded, session_id)
    assert Session.status(reloaded) == :idle

    reconciled_state = Call.state(reloaded)
    assert reconciled_state.continuation.active_request == nil
    assert reconciled_state.continuation.tool_checkpoint == nil
    reconciled_boundary = List.last(reconciled_state.continuation.boundaries)
    assert reconciled_boundary.transcript_id > prior_max_id

    entries_with_ids = Session.messages_with_ids(reloaded)

    reconciled_index =
      Enum.find_index(entries_with_ids, fn
        {id, {:tool_call, %ToolCall{id: "reload-race"}}} ->
          id == reconciled_boundary.transcript_id

        _other ->
          false
      end)

    assert is_integer(reconciled_index)
    assert {:ok, _msg} = Session.branch_at(reloaded, reconciled_index)

    assert Enum.any?(
             Call.state(reloaded).continuation.boundaries,
             &(&1.transcript_id == reconciled_boundary.transcript_id)
           )
  end

  test "Reload reconciliation attaches its fresh boundary to the recovery notice when existing tool entries precede a saved branch",
       %{tmp_dir: dir} do
    seeded = seed_continuation_prefix(Continuation.new())
    {:ok, r1, c1} = Continuation.begin_request(seeded, "req-b1", 1, "turn 1")

    {:ok, done1} =
      Continuation.complete(
        c1,
        MingaAgent.Session.Outcome.new(r1, r1.messages ++ [Context.assistant("a1")]),
        2
      )

    {:ok, r2, c2} = Continuation.begin_request(done1, "req-b2", 3, "turn 2")

    {:ok, done2} =
      Continuation.complete(
        c2,
        MingaAgent.Session.Outcome.new(r2, r2.messages ++ [Context.assistant("a2")]),
        5
      )

    {:ok, branched} = Continuation.branch_at(done2, "branch-1", 2)
    {:ok, r3, c3} = Continuation.begin_request(branched, "req-b3", 6, "turn 3")

    args = %{"path" => "existing.txt"}
    calls = [%{tool_call_id: "existing-call", name: "read_file", arguments: args}]

    assistant =
      Context.assistant("",
        tool_calls: [ReqLLM.ToolCall.new("existing-call", "read_file", JSON.encode!(args))]
      )

    {:ok, checkpoint_id, checkpointed} =
      Continuation.checkpoint_tool_group(
        admit_continuation_dispatch(c3, r3.request_id),
        r3.request_id,
        r3.messages ++ [assistant],
        calls,
        min_tail_id: 7
      )

    invocation = {r3.request_id, checkpoint_id, "existing-call"}
    record_id = "existing-calls-before-branch-floor"

    assert :ok =
             SessionStore.save(
               %{
                 id: record_id,
                 timestamp: "2026-01-01T00:00:00Z",
                 model_name: "test-model",
                 provider_name: "test",
                 messages: [
                   {:user, "turn 1"},
                   {:tool_call, ToolCall.new("existing-call", "read_file", args, invocation)}
                 ],
                 continuation: checkpointed,
                 usage: %MingaAgent.TurnUsage{}
               },
               dir
             )

    reloaded =
      start_persistence_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self()],
        session_store_dir: dir,
        persist?: true
      )

    assert :ok = Session.load_session(reloaded, record_id)
    reconciled_boundary = List.last(Call.state(reloaded).continuation.boundaries)
    assert reconciled_boundary.transcript_id > 5

    entries_with_ids = Session.messages_with_ids(reloaded)

    notice_index =
      Enum.find_index(entries_with_ids, fn
        {id, {:system, msg, :info}} ->
          id == reconciled_boundary.transcript_id and
            String.contains?(msg, "Recovered an interrupted provider tool-call group")

        _other ->
          false
      end)

    assert is_integer(notice_index)
    assert {:ok, _msg} = Session.branch_at(reloaded, notice_index)

    assert Enum.any?(
             Call.state(reloaded).continuation.boundaries,
             &(&1.transcript_id == reconciled_boundary.transcript_id)
           )
  end

  test "a failed outcome save for the second tool group reconciles it without changing the completed first group",
       %{tmp_dir: dir} do
    {session2, req2, _cp1, s2_cp2, assistant2, args2} =
      start_session_with_second_tool_group(dir, "two groups fail")

    session2_id = Session.session_id(session2)

    send_provider_event(session2, %Event.ToolStart{
      tool_call_id: "g2-call",
      name: "write_file",
      args: args2,
      invocation_key: {req2.request_id, s2_cp2, "g2-call"}
    })

    assert {:ok, _store} =
             Call.call(
               session2,
               {:admit_tool_effect, req2.request_id, s2_cp2, "g2-call", "write_file", args2}
             )

    result2 =
      ReqLLM.Context.tool_result_message("write_file", "g2-call", "written", %{
        tool_outcome: :complete,
        is_error: false
      })

    publish_live_baseline!(session2)
    sessions_dir = SessionStore.sessions_dir(dir)
    backup = sessions_dir <> ".g2-blocked"
    File.rename!(sessions_dir, backup)
    File.write!(sessions_dir, "blocked")

    try do
      assert {:error, {:tool_outcome_persistence_failed, _reason}} =
               Call.call(
                 session2,
                 {:complete_tool_effect, req2.request_id, s2_cp2, "g2-call", result2, nil, nil}
               )

      assert Call.state(session2).continuation.tool_checkpoint.checkpoint_id == s2_cp2
    after
      File.rm!(sessions_dir)
      File.rename!(backup, sessions_dir)
    end

    reloaded2 =
      start_persistence_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self()],
        session_store_dir: dir,
        persist?: true
      )

    assert :ok = Session.load_session(reloaded2, session2_id)
    assert Session.status(reloaded2) == :idle
    assert Call.state(reloaded2).continuation.tool_checkpoint == nil

    assert [g2_reconciled, ^assistant2 | _rest] =
             Enum.reverse(Call.state(reloaded2).continuation.messages)

    assert g2_reconciled.metadata.minga_effect_status == :indeterminate

    assert_only_second_tool_group_failed(reloaded2)
  end

  test "provider error and end trace without Stop resets clean failures and preserves effect failures until reload",
       %{tmp_dir: dir} do
    # Trace 1: Effect persistence failure followed directly by Event.Error + Event.AgentEnd (ProviderAbort, no Stop).
    blocked_session =
      start_persistence_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self()],
        session_store_dir: dir,
        persist?: true
      )

    blocked_id = Session.session_id(blocked_session)
    assert :ok = Session.subscribe(blocked_session)
    assert :ok = Session.send_prompt(blocked_session, "provider abort effect fail")
    assert_receive {:continuation_request, req}
    :ok = admit_stub_dispatch!(blocked_session, req.request_id)

    args = %{"path" => "provider-abort.txt"}
    calls = [%{tool_call_id: "pa-1", name: "write_file", arguments: args}]

    assistant =
      ReqLLM.Context.assistant("",
        tool_calls: [ReqLLM.ToolCall.new("pa-1", "write_file", JSON.encode!(args))]
      )

    assert {:ok, cp_id} =
             Call.call(
               blocked_session,
               {:checkpoint_tool_group, req.request_id, Enum.concat(req.messages, [assistant]),
                calls}
             )

    send_provider_event(blocked_session, %Event.AgentStart{})

    send_provider_event(blocked_session, %Event.ToolStart{
      tool_call_id: "pa-1",
      name: "write_file",
      args: args,
      invocation_key: {req.request_id, cp_id, "pa-1"}
    })

    assert {:ok, _store} =
             Call.call(
               blocked_session,
               {:admit_tool_effect, req.request_id, cp_id, "pa-1", "write_file", args}
             )

    result =
      ReqLLM.Context.tool_result_message("write_file", "pa-1", "written", %{
        tool_outcome: :complete,
        is_error: false
      })

    flush_pending_save(blocked_session)

    with_save_trace(blocked_session, fn ->
      with_blocked_sessions_dir(dir, "pa-blocked", fn ->
        assert {:error, {:tool_outcome_persistence_failed, _reason}} =
                 Call.call(
                   blocked_session,
                   {:complete_tool_effect, req.request_id, cp_id, "pa-1", result, nil, nil}
                 )

        assert_save_attempts(blocked_session, 1)

        send_provider_event(blocked_session, %Event.Error{
          message: "Durable tool execution failed: persistence error"
        })

        send_provider_event(blocked_session, %Event.AgentEnd{usage: nil})
      end)

      assert_persistence_frozen(blocked_session)
    end)

    assert Session.status(blocked_session) == :error
    blocked_state = Call.state(blocked_session)
    refute is_nil(blocked_state.continuation.active_request)
    refute is_nil(blocked_state.continuation.tool_checkpoint)
    assert blocked_state.stopped_request_id == nil
    refute_received {:agent_event, ^blocked_session, {:error, "Conversation save failed:" <> _}}
    refute_received {:agent_event, ^blocked_session, {:resumable_boundary, _}}

    assert {:error, :effect_reconciliation_required} =
             Session.send_prompt(blocked_session, "still blocked")

    assert :ok = Session.load_session(blocked_session, blocked_id)
    assert Session.status(blocked_session) == :idle
    assert Call.state(blocked_session).continuation.active_request == nil
    assert Call.state(blocked_session).continuation.tool_checkpoint == nil
    refute_received {:continuation_request, _}
    assert :ok = Session.send_prompt(blocked_session, "after reload progress")
    assert_receive {:continuation_request, _recovered_req}
    GenServer.stop(blocked_session, :normal)

    # Trace 2: Normal provider Error + AgentEnd with an unfailed active checkpoint resets without Stop or reload.
    session =
      start_persistence_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self()],
        session_store_dir: dir,
        persist?: true
      )

    provider = Session.get_provider(session)
    assert :ok = Session.subscribe(session)
    assert :ok = Session.send_prompt(session, "stream failed mid tool group")
    assert_receive {:continuation_request, clean_req}
    :ok = admit_stub_dispatch!(session, clean_req.request_id)

    clean_calls = [%{tool_call_id: "pa-clean", name: "write_file", arguments: args}]

    clean_assistant =
      ReqLLM.Context.assistant("",
        tool_calls: [ReqLLM.ToolCall.new("pa-clean", "write_file", JSON.encode!(args))]
      )

    assert {:ok, clean_cp_id} =
             Call.call(
               session,
               {:checkpoint_tool_group, clean_req.request_id,
                Enum.concat(clean_req.messages, [clean_assistant]), clean_calls}
             )

    send_provider_event(session, %Event.AgentStart{})

    send_provider_event(session, %Event.ToolStart{
      tool_call_id: "pa-clean",
      name: "write_file",
      args: args,
      invocation_key: {clean_req.request_id, clean_cp_id, "pa-clean"}
    })

    flush_pending_save(session)

    with_save_trace(session, fn ->
      send(
        session,
        {:agent_provider_event, clean_req.request_id,
         %Event.Error{message: "upstream stream closed"}}
      )

      send(session, {:agent_provider_event, clean_req.request_id, %Event.AgentEnd{usage: nil}})
      flush_pending_save(session)
      assert_save_attempts(session, 2)
      assert %{persistence: %{timer: nil}} = Call.state(session)
    end)

    assert Session.status(session) == :error
    settled = Call.state(session)
    assert settled.continuation.active_request == nil
    assert settled.continuation.tool_checkpoint == nil
    assert settled.stopped_request_id == nil
    refute_received {:agent_event, ^session, {:error, "Conversation save failed:" <> _}}

    clean_calls_by_id =
      Map.new(for {:tool_call, call} <- Session.messages(session), do: {call.id, call})

    assert clean_calls_by_id["pa-clean"].status == :error
    assert clean_calls_by_id["pa-clean"].result =~ "not executed"
    refute clean_calls_by_id["pa-clean"].result =~ "Outcome indeterminate"

    assert :ok = Session.send_prompt(session, "retry after stream error")
    assert_receive {:continuation_request, retry_req}

    assert :ok =
             Minga.Test.SessionContinuationProvider.complete(
               provider,
               retry_req,
               Enum.concat(retry_req.messages, [ReqLLM.Context.assistant("recovered cleanly")])
             )

    assert_receive {:agent_event, ^session, {:status_changed, :idle}}
  end

  defp start_session_with_second_tool_group(dir, prompt) do
    session =
      start_persistence_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self()],
        session_store_dir: dir,
        persist?: false
      )

    assert :ok = Session.subscribe(session)
    {req, cp1_id, cp2_id, assistant2, args2} = advance_to_second_tool_group(session, prompt)
    {session, req, cp1_id, cp2_id, assistant2, args2}
  end

  test "branch_at, switch_branch, and compact clear stopped_request_id and disallow continuing stale history" do
    options = start_supervised!({Minga.Config.Options, name: nil})
    {:ok, 150} = Minga.Config.Options.set(options, :agent_compaction_keep_recent_tokens, 150)

    session =
      start_persistence_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self()],
        options_server: options
      )

    provider = Session.get_provider(session)
    session_id = Session.session_id(session)
    assert :ok = Session.subscribe(session)

    padding = String.duplicate("context ", 45)
    first_reply = {:assistant, "done 1 #{padding}"}

    # Seed each pair separately so each turn has its own selectable boundary.
    for n <- 1..3 do
      assert :ok =
               Session.seed_messages(session, [
                 {:user, "task #{n} #{padding}"},
                 {:assistant, "done #{n} #{padding}"}
               ])
    end

    turn_one_end = Enum.find_index(Session.messages(session), &(&1 == first_reply))

    # 1. branch_at while :stopped clears stopped_request_id and continue_target.
    assert :ok = Session.send_prompt(session, "will stop before branch")
    assert_receive {:continuation_request, stop_req1}
    %{stop_target: stop_target1} = Session.editor_snapshot(session)
    assert :ok = Session.stop_turn(session, stop_target1)
    assert_receive {:agent_event, ^session, {:status_changed, :stopped}}

    target1 = {session_id, stop_req1.request_id}
    assert Call.state(session).stopped_request_id == stop_req1.request_id
    assert Session.status(session) == :stopped
    assert Session.metadata(session).status == :stopped
    assert Session.editor_snapshot(session).display_status == :stopped
    assert Session.editor_snapshot(session).continue_target == target1

    assert {:ok, _notice} = Session.branch_at(session, turn_one_end)
    assert_receive {:agent_event, ^session, {:continue_target_changed, nil}}
    assert_receive {:agent_event, ^session, {:display_status_changed, :idle}}
    assert_receive {:agent_event, ^session, {:status_changed, :idle}}
    assert Call.state(session).stopped_request_id == nil
    assert Session.status(session) == :idle
    assert Session.metadata(session).status == :idle
    assert Session.editor_snapshot(session).status == :idle
    assert Session.editor_snapshot(session).display_status == :idle
    assert Session.editor_snapshot(session).continue_target == nil
    assert {:error, :turn_not_stopped} = Session.continue(session)
    assert {:error, :stale_turn} = Session.continue_stopped(session, target1)

    # 2. switch_branch while :stopped clears stopped_request_id and continue_target.
    assert :ok = Session.send_prompt(session, "will stop before switch")
    assert_receive {:continuation_request, stop_req2}
    %{stop_target: stop_target2} = Session.editor_snapshot(session)
    assert :ok = Session.stop_turn(session, stop_target2)
    assert_receive {:agent_event, ^session, {:status_changed, :stopped}}

    target2 = {session_id, stop_req2.request_id}
    assert Call.state(session).stopped_request_id == stop_req2.request_id
    assert Session.status(session) == :stopped
    assert Session.metadata(session).status == :stopped
    assert Session.editor_snapshot(session).display_status == :stopped
    assert Session.editor_snapshot(session).continue_target == target2

    assert :ok = Session.switch_branch(session, 0)
    assert_receive {:agent_event, ^session, {:continue_target_changed, nil}}
    assert_receive {:agent_event, ^session, {:display_status_changed, :idle}}
    assert_receive {:agent_event, ^session, {:status_changed, :idle}}
    assert Call.state(session).stopped_request_id == nil
    assert Session.status(session) == :idle
    assert Session.metadata(session).status == :idle
    assert Session.editor_snapshot(session).status == :idle
    assert Session.editor_snapshot(session).display_status == :idle
    assert Session.editor_snapshot(session).continue_target == nil
    assert {:error, :turn_not_stopped} = Session.continue(session)
    assert {:error, :stale_turn} = Session.continue_stopped(session, target2)

    # 3. compact while :stopped clears stopped_request_id and disallows stale continue.
    assert :ok = Session.send_prompt(session, "will stop before compact")
    assert_receive {:continuation_request, stop_req3}
    %{stop_target: stop_target3} = Session.editor_snapshot(session)
    assert :ok = Session.stop_turn(session, stop_target3)
    assert_receive {:agent_event, ^session, {:status_changed, :stopped}}

    target3 = {session_id, stop_req3.request_id}
    assert Call.state(session).stopped_request_id == stop_req3.request_id
    assert Session.status(session) == :stopped
    assert Session.metadata(session).status == :stopped
    assert Session.editor_snapshot(session).display_status == :stopped
    assert Session.editor_snapshot(session).continue_target == target3

    assert {:ok, "test summary"} = Session.compact(session)
    assert_receive {:agent_event, ^session, {:continue_target_changed, nil}}
    assert_receive {:agent_event, ^session, {:display_status_changed, :idle}}
    assert_receive {:agent_event, ^session, {:status_changed, :idle}}
    assert Call.state(session).stopped_request_id == nil
    assert Session.status(session) == :idle
    assert Session.metadata(session).status == :idle
    assert Session.editor_snapshot(session).status == :idle
    assert Session.editor_snapshot(session).display_status == :idle
    assert Session.editor_snapshot(session).continue_target == nil
    assert {:error, :turn_not_stopped} = Session.continue(session)
    assert {:error, :stale_turn} = Session.continue_stopped(session, target3)

    prior_max_id = max_recorded_boundary_id(Call.state(session).continuation)
    assert :ok = Session.send_prompt(session, "fresh after compact")
    assert_receive {:continuation_request, post_req}

    assert :ok =
             Minga.Test.SessionContinuationProvider.complete(
               provider,
               post_req,
               Enum.concat(post_req.messages, [Context.assistant("fresh reply")])
             )

    assert_receive {:agent_event, ^session, {:status_changed, :idle}}
    assert List.last(Call.state(session).continuation.boundaries).transcript_id > prior_max_id
  end

  describe "clearing a stopped turn" do
    test "/clear withdraws the Continue offer and the stopped status before announcing idle" do
      {session, target} = start_stopped_continuable_session()

      assert :ok = Session.new_session(session)

      events = events_until_status(session)
      assert_withdrawn_before_idle(events)

      assert Session.editor_snapshot(session).continue_target == nil
      assert {:error, :stale_turn} = Session.continue_stopped(session, target)
    end

    test "an MCP history clear withdraws the Continue offer and the stopped status before announcing idle" do
      {session, target} = start_stopped_continuable_session()
      session_id = Session.session_id(session)

      req_id = Session.request_clear_mcp_session(session, session_id)
      assert {:reply, :ok} = :gen_server.wait_response(req_id, wait_timeout())

      events = events_until_status(session)
      assert_withdrawn_before_idle(events)

      assert Session.editor_snapshot(session).continue_target == nil
      assert {:error, :stale_turn} = Session.continue_stopped(session, target)
    end
  end

  defp start_stopped_continuable_session do
    session =
      start_persistence_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self()]
      )

    assert :ok = Session.subscribe(session)
    assert :ok = Session.send_prompt(session, "will stop before clear")
    assert_receive {:continuation_request, req}
    %{stop_target: stop_target} = Session.editor_snapshot(session)
    assert :ok = Session.stop_turn(session, stop_target)
    target = {Session.session_id(session), req.request_id}
    assert_receive {:agent_event, ^session, {:continue_target_changed, ^target}}
    assert_receive {:agent_event, ^session, {:status_changed, :stopped}}
    flush_agent_events(session)
    {session, target}
  end

  defp flush_agent_events(session) do
    receive do
      {:agent_event, ^session, _event} -> flush_agent_events(session)
    after
      0 -> :ok
    end
  end

  # Collects this session's events in arrival order up to and including the next status change.
  defp events_until_status(session, acc \\ []) do
    receive do
      {:agent_event, ^session, {:status_changed, _status} = event} ->
        Enum.reverse([event | acc])

      {:agent_event, ^session, event} ->
        events_until_status(session, [event | acc])
    after
      wait_timeout() -> flunk("no status change arrived; saw #{inspect(Enum.reverse(acc))}")
    end
  end

  defp continue_target_event?(event), do: match?({:continue_target_changed, _target}, event)

  # One withdrawal, and it reaches subscribers before the idle display status and the status that ends `events`.
  defp assert_withdrawn_before_idle(events) do
    assert [{:continue_target_changed, nil}] = Enum.filter(events, &continue_target_event?/1)
    withdrawn = Enum.find_index(events, &(&1 == {:continue_target_changed, nil}))
    idle = Enum.find_index(events, &(&1 == {:display_status_changed, :idle}))
    assert is_integer(idle) and withdrawn < idle
  end

  test "Group-2 Stop and Reload before Group-2 ToolStart create boundaries strictly above active and archived branch boundaries with selectable rows",
       %{tmp_dir: dir} do
    runtime = start_artifact_runtime(dir)
    {session, prior_max, assistant2} = setup_archived_branch_at_group2(dir, runtime)
    reload_id = Session.session_id(session)
    record_path = Path.join(SessionStore.sessions_dir(dir), "#{reload_id}.json")
    assert checkpoint_exists_on_disk?(record_path)
    interrupted = File.read!(record_path)

    %{stop_target: {_, _} = stop_target} = Session.editor_snapshot(session)
    assert :ok = Session.stop_turn(session, stop_target)
    assert_receive {:agent_event, ^session, {:status_changed, :stopped}}

    stopped = Call.state(session)
    stop_boundary = List.last(stopped.continuation.boundaries)
    assert stop_boundary.transcript_id > prior_max
    assert stopped.continuation.tool_checkpoint == nil
    assert [last_res, ^assistant2 | _] = Enum.reverse(stopped.continuation.messages)
    assert last_res.metadata.minga_effect_status == :not_executed
    assert_only_second_tool_group_failed(session)

    stop_entries = Session.messages_with_ids(session)

    stop_g2_idx =
      Enum.find_index(stop_entries, fn
        {id, {:tool_call, %ToolCall{id: "g2-call"}}} -> id == stop_boundary.transcript_id
        _other -> false
      end)

    assert is_integer(stop_g2_idx)
    assert {:ok, _msg} = Session.branch_at(session, stop_g2_idx)

    # Reload the same committed checkpoint, not the later record written by Stop and branch_at.
    assert :ok = GenServer.stop(session, :normal)
    File.write!(record_path, interrupted)

    reloaded =
      start_persistence_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self()],
        session_store_dir: dir,
        artifact_runtime: runtime,
        persist?: true
      )

    assert :ok = Session.load_session(reloaded, reload_id)
    assert Session.status(reloaded) == :idle

    reloaded_state = Call.state(reloaded)
    reload_boundary = List.last(reloaded_state.continuation.boundaries)
    assert reload_boundary.transcript_id > prior_max
    assert reloaded_state.continuation.tool_checkpoint == nil
    assert [reload_res, ^assistant2 | _] = Enum.reverse(reloaded_state.continuation.messages)
    assert reload_res.metadata.minga_effect_status == :not_executed
    assert_only_second_tool_group_failed(reloaded)

    assert {:ok, recovered} = SessionStore.load(reload_id, dir, artifact_runtime: runtime)
    assert recovered.continuation.tool_checkpoint == nil

    assert List.last(recovered.continuation.boundaries).transcript_id ==
             reload_boundary.transcript_id

    reload_entries = Session.messages_with_ids(reloaded)

    reload_g2_idx =
      Enum.find_index(reload_entries, fn
        {id, {:tool_call, %ToolCall{id: "g2-call"}}} -> id == reload_boundary.transcript_id
        _other -> false
      end)

    assert is_integer(reload_g2_idx)
    assert {:ok, _msg} = Session.branch_at(reloaded, reload_g2_idx)
  end

  defp assert_only_second_tool_group_failed(session) do
    calls = Map.new(for {:tool_call, call} <- Session.messages(session), do: {call.id, call})
    assert %{status: :complete} = calls["g1-call"]
    assert %{status: :error} = calls["g2-call"]
  end

  defp setup_archived_branch_at_group2(dir, runtime) do
    session =
      start_persistence_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self()],
        session_store_dir: dir,
        artifact_runtime: runtime,
        persist?: false
      )

    assert :ok = Session.subscribe(session)
    turn_one_end = seed_two_completed_turns(session)
    assert {:ok, _notice} = Session.branch_at(session, turn_one_end)

    branched = Call.state(session).continuation
    prior_max_id = max_recorded_boundary_id(branched)
    assert Enum.all?(branched.boundaries, &(&1.transcript_id < prior_max_id))

    {_req, _cp1_id, _cp2_id, assistant2, _args2} =
      advance_to_second_tool_group(session, "g2 race")

    publish_live_baseline!(session)
    {session, prior_max_id, assistant2}
  end

  defp seed_two_completed_turns(session) do
    assert :ok = Session.seed_messages(session, [{:user, "turn one"}, {:assistant, "answer one"}])
    assert :ok = Session.seed_messages(session, [{:user, "turn two"}, {:assistant, "answer two"}])

    Enum.find_index(Session.messages(session), &(&1 == {:assistant, "answer one"}))
  end

  defp advance_to_second_tool_group(session, prompt) do
    {req, cp1_id, group2_messages, calls2, assistant2, args2} =
      complete_first_tool_group(session, prompt)

    assert {:ok, cp2_id} =
             Call.call(session, {:checkpoint_tool_group, req.request_id, group2_messages, calls2})

    assert cp2_id != cp1_id
    assert Call.state(session).continuation.tool_checkpoint.checkpoint_id == cp2_id
    {req, cp1_id, cp2_id, assistant2, args2}
  end

  defp complete_first_tool_group(session, prompt) do
    assert :ok = Session.send_prompt(session, prompt)
    assert_receive {:continuation_request, req}
    :ok = admit_stub_dispatch!(session, req.request_id)

    args1 = %{"path" => "one.txt"}
    calls1 = [%{tool_call_id: "g1-call", name: "read_file", arguments: args1}]

    assistant1 =
      Context.assistant("",
        tool_calls: [ReqLLM.ToolCall.new("g1-call", "read_file", JSON.encode!(args1))]
      )

    assert {:ok, cp1_id} =
             Call.call(
               session,
               {:checkpoint_tool_group, req.request_id, Enum.concat(req.messages, [assistant1]),
                calls1}
             )

    send_provider_event(session, %Event.AgentStart{})

    send_provider_event(session, %Event.ToolStart{
      tool_call_id: "g1-call",
      name: "read_file",
      args: args1,
      invocation_key: {req.request_id, cp1_id, "g1-call"}
    })

    assert {:ok, _store} =
             Call.call(
               session,
               {:admit_tool_effect, req.request_id, cp1_id, "g1-call", "read_file", args1}
             )

    result1 =
      Context.tool_result_message("read_file", "g1-call", "content one", %{
        tool_outcome: :complete,
        is_error: false
      })

    assert :ok =
             Call.call(
               session,
               {:complete_tool_effect, req.request_id, cp1_id, "g1-call", result1, nil, nil}
             )

    send_provider_event(session, %Event.ToolEnd{
      tool_call_id: "g1-call",
      name: "read_file",
      result: "content one",
      outcome: :complete
    })

    :ok = admit_stub_dispatch!(session, req.request_id, {:checkpoint, cp1_id})

    args2 = %{"path" => "two.txt"}
    calls2 = [%{tool_call_id: "g2-call", name: "write_file", arguments: args2}]

    assistant2 =
      Context.assistant("",
        tool_calls: [ReqLLM.ToolCall.new("g2-call", "write_file", JSON.encode!(args2))]
      )

    group2_messages = req.messages ++ [assistant1, result1, assistant2]
    {req, cp1_id, group2_messages, calls2, assistant2, args2}
  end

  test "FailStartToolGroup retains active request across ProviderAbort and Stop until reload recovers",
       %{tmp_dir: dir} do
    for interruption <- [:provider_abort, :stop_turn] do
      %{
        session: session,
        session_id: session_id,
        durable_before: durable_before,
        trigger_failure_fn: trigger_failure_fn
      } = prepare_fail_start_tool_group(dir)

      verify_blocked_persistence_recovery(
        session,
        session_id,
        dir,
        durable_before,
        nil,
        "fail-start-#{interruption}",
        trigger_failure_fn,
        interruption
      )

      GenServer.stop(session, :normal)
    end
  end

  test "FailStartToolGroup preserves active request and blocks model switches across provider death until reload",
       %{tmp_dir: dir} do
    %{
      session: session,
      session_id: session_id,
      durable_before: durable_before,
      trigger_failure_fn: trigger_failure_fn
    } =
      prepare_fail_start_tool_group(dir,
        provider_restart_backoff_base_ms: 30_000,
        provider_restart_backoff_max_ms: 30_000
      )

    dead_provider = Session.get_provider(session)
    assert is_pid(dead_provider)

    %{active_request: request_before, revision: rev_before} =
      Call.state(session).continuation

    record_path = Path.join(SessionStore.sessions_dir(dir), "#{session_id}.json")
    raw_before = File.read!(record_path)

    with_save_trace(session, fn ->
      with_blocked_sessions_dir(dir, "fail-start-provider-death", fn ->
        trigger_failure_fn.()
        assert_save_attempts(session, 1)

        Process.exit(dead_provider, :kill)
        assert_receive {:agent_event, ^session, {:error, "Agent provider crashed" <> _}}
      end)

      assert Call.state(session).continuation.active_request == request_before
      assert Call.state(session).continuation.revision == rev_before
      assert Session.status(session) == :error

      {_timer_ref, token} =
        MingaAgent.Session.ProviderLifecycle.retry_timer(Call.state(session).provider)

      send(session, {:start_provider, token})
      restarted_provider = Session.get_provider(session)
      assert is_pid(restarted_provider)
      assert restarted_provider != dead_provider
      assert Session.status(session) == :error

      assert {:error, :effect_reconciliation_required} =
               Session.set_model(session, "anthropic:claude-sonnet-4-20250514")

      assert {:error, :effect_reconciliation_required} = Session.set_provider(session, "native")

      assert_persistence_frozen(session)
    end)

    assert File.read!(record_path) == raw_before

    assert_blocked_until_reload(session, session_id, dir, durable_before, nil)
    GenServer.stop(session, :normal)
  end

  test "send_queued_input_now and checkpoint_tool_group return effect_reconciliation_required during FailStartToolGroup without promoting queued input",
       %{tmp_dir: dir} do
    %{
      session: session,
      session_id: session_id,
      req: req,
      durable_before: durable_before,
      assistant: assistant,
      calls: calls,
      trigger_failure_fn: trigger_failure_fn
    } = prepare_fail_start_tool_group(dir)

    assert {:queued, :steering} = Session.send_prompt(session, "queued steering")

    assert {:ok, %{pending: [%{identity: queued_id}]}} =
             Session.queue_contents(session, session_id)

    provider = Session.get_provider(session)
    prompts = Call.call(provider, :prompt_history)

    with_blocked_sessions_dir(dir, "fail-start-send-now", fn ->
      trigger_failure_fn.()
    end)

    assert {:error, :effect_reconciliation_required} =
             Session.send_queued_input_now(session, session_id, queued_id)

    assert {:error, :effect_reconciliation_required} =
             Call.call(
               session,
               {:checkpoint_tool_group, req.request_id, Enum.concat(req.messages, [assistant]),
                calls}
             )

    assert Call.call(provider, :prompt_history) == prompts
    assert Session.get_queued_messages(session) == {["queued steering"], []}

    assert_blocked_until_reload(session, session_id, dir, durable_before, nil)

    GenServer.stop(session, :normal)
  end

  test "FailNextToolGroup retains completed Group 1 checkpoint across ProviderAbort and Stop until reload recovers",
       %{tmp_dir: dir} do
    for interruption <- [:provider_abort, :stop_turn] do
      session =
        start_persistence_session(
          provider: Minga.Test.SessionContinuationProvider,
          provider_opts: [test_pid: self()],
          session_store_dir: dir,
          persist?: false
        )

      session_id = Session.session_id(session)
      assert :ok = Session.subscribe(session)

      {req, cp1_id, group2_messages, calls2, _assistant2, _args2} =
        complete_first_tool_group(session, "fail next group #{interruption}")

      publish_live_baseline!(session)
      {:ok, durable_before} = SessionStore.load(session_id, dir)
      assert durable_before.continuation.tool_checkpoint.checkpoint_id == cp1_id

      verify_blocked_persistence_recovery(
        session,
        session_id,
        dir,
        durable_before,
        durable_before.continuation.tool_checkpoint,
        "fail-next-#{interruption}",
        fn ->
          assert {:error, {:tool_checkpoint_failed, _reason}} =
                   Call.call(
                     session,
                     {:checkpoint_tool_group, req.request_id, group2_messages, calls2}
                   )
        end,
        interruption
      )

      GenServer.stop(session, :normal)
    end
  end

  test "first-call effect_admission_failed retains pending checkpoint across ProviderAbort until reload recovers",
       %{tmp_dir: dir} do
    session =
      start_persistence_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self()],
        session_store_dir: dir,
        persist?: false
      )

    session_id = Session.session_id(session)
    assert :ok = Session.subscribe(session)
    assert :ok = Session.send_prompt(session, "fail first admission")
    assert_receive {:continuation_request, req}
    :ok = admit_stub_dispatch!(session, req.request_id)

    args = %{"path" => "admit-fail.txt"}
    calls = [%{tool_call_id: "admit-fail-1", name: "write_file", arguments: args}]

    assistant =
      Context.assistant("",
        tool_calls: [ReqLLM.ToolCall.new("admit-fail-1", "write_file", JSON.encode!(args))]
      )

    assert {:ok, cp_id} =
             Call.call(
               session,
               {:checkpoint_tool_group, req.request_id, Enum.concat(req.messages, [assistant]),
                calls}
             )

    publish_live_baseline!(session)
    {:ok, durable_before} = SessionStore.load(session_id, dir)

    assert [%{tool_call_id: "admit-fail-1", status: :pending}] =
             durable_before.continuation.tool_checkpoint.calls

    verify_blocked_persistence_recovery(
      session,
      session_id,
      dir,
      durable_before,
      durable_before.continuation.tool_checkpoint,
      "fail-admit",
      fn ->
        assert {:error, {:effect_admission_failed, _reason}} =
                 Call.call(
                   session,
                   {:admit_tool_effect, req.request_id, cp_id, "admit-fail-1", "write_file", args}
                 )
      end,
      :provider_abort
    )

    GenServer.stop(session, :normal)
  end

  test "concurrent Native read-only tool starts close admission request-wide after a store fault",
       %{tmp_dir: dir} do
    options = start_supervised!({Minga.Config.Options, name: nil}, id: make_ref())
    assert {:ok, :none} = Minga.Config.Options.set(options, :agent_tool_approval, :none)
    executed = :atomics.new(1, [])
    injected = :atomics.new(1, [])
    calls_emitted = :atomics.new(1, [])
    session_id = "concurrent-admission-fault"
    path = Path.join(SessionStore.sessions_dir(dir), "#{session_id}.json")

    probe_a = build_probe_tool("probe_a", executed)
    probe_b = build_probe_tool("probe_b", executed)

    llm_client = fn _model, messages, opts ->
      :ok = admit_mock_request!(messages, opts)

      chunks =
        if :atomics.add_get(calls_emitted, 1, 1) == 1 do
          [
            ReqLLM.StreamChunk.tool_call("probe_a", %{}, %{id: "tc_probe_a", index: 0}),
            ReqLLM.StreamChunk.tool_call("probe_b", %{}, %{id: "tc_probe_b", index: 1}),
            ReqLLM.StreamChunk.meta(%{finish_reason: :tool_use})
          ]
        else
          [
            ReqLLM.StreamChunk.text("unexpected"),
            ReqLLM.StreamChunk.meta(%{finish_reason: :stop})
          ]
        end

      build_stream_response(chunks)
    end

    fault_injector = fn
      :before_session_snapshot_rename ->
        if :atomics.get(injected, 1) == 0 and checkpoint_exists_on_disk?(path) and
             :atomics.compare_exchange(injected, 1, 0, 1) == :ok do
          {:error, :injected_admission_store_fault}
        else
          :ok
        end

      _point ->
        :ok
    end

    session =
      start_persistence_session(
        provider: MingaAgent.Providers.Native,
        persist?: true,
        session_store_dir: dir,
        session_id: session_id,
        artifact_runtime: start_artifact_runtime(dir),
        options_server: options,
        session_store_fault_injector: fault_injector,
        provider_opts: [
          provider: "openai",
          model: MingaAgent.Test.ModelSelectionFixture.model_intent(),
          model_resolver_opts: MingaAgent.Test.ModelSelectionFixture.resolver_opts(),
          credential_opts: [env: %{"OPENAI_API_KEY" => "fixture-openai-key"}],
          tools: [probe_a, probe_b],
          tool_allowlist: :all,
          worktree_scope?: false,
          project_root: dir,
          config: %MingaAgent.Config{tool_approval: :none},
          llm_client: llm_client,
          max_retries: 0
        ]
      )

    provider = Session.get_provider(session)
    assert :ok = Session.subscribe(session)
    assert :ok = Session.send_prompt(session, "run both concurrent probes")
    assert_receive {:agent_event, ^session, {:status_changed, :error}}
    assert HandledObserver.await(provider, &(not ExecutionState.active?(&1.execution)))

    assert :atomics.get(calls_emitted, 1) == 1
    assert :atomics.get(injected, 1) == 1
    assert :atomics.get(executed, 1) == 0

    state = Call.state(session)
    assert state.tool_authority.persistence_failure != nil
    req_id = state.continuation.active_request.request_id
    cp_id = state.continuation.tool_checkpoint.checkpoint_id
    assert Enum.map(state.continuation.tool_checkpoint.calls, & &1.status) == [:pending, :pending]

    assert {:ok, durable} = SessionStore.load(session_id, dir)

    assert Enum.map(durable.continuation.tool_checkpoint.calls, & &1.status) == [
             :pending,
             :pending
           ]

    assert {:error, :effect_reconciliation_required} =
             Call.call(session, {:admit_tool_effect, req_id, cp_id, "tc_probe_a", "probe_a", %{}})

    assert Call.state(session).tool_authority.persistence_failure != nil

    assert :ok = Session.load_session(session, session_id)
    assert Session.status(session) == :idle
    assert Call.state(session).continuation.tool_checkpoint == nil

    reconciled_statuses =
      Call.state(session).continuation.messages
      |> Enum.filter(&(&1.role == :tool))
      |> Enum.map(& &1.metadata.minga_effect_status)

    assert reconciled_statuses == [:not_executed, :not_executed]
  end

  test "Stop revokes live write and delta authority while keeping durable reload identity", %{
    tmp_dir: dir
  } do
    session =
      start_persistence_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self()],
        session_store_dir: dir,
        artifact_runtime: start_artifact_runtime(dir),
        persist?: true
      )

    session_id = Session.session_id(session)
    assert :ok = Session.subscribe(session)
    assert :ok = Session.send_prompt(session, "revoke authority on stop")
    assert_receive {:continuation_request, req}
    :ok = admit_stub_dispatch!(session, req.request_id)

    args = %{"path" => "stop-auth.txt"}

    calls = [
      %{tool_call_id: "before-stop", name: "write_file", arguments: args},
      %{tool_call_id: "after-stop", name: "write_file", arguments: args},
      %{tool_call_id: "unadmitted-stop", name: "read_file", arguments: args}
    ]

    assistant =
      Context.assistant("",
        tool_calls: [
          ReqLLM.ToolCall.new("before-stop", "write_file", JSON.encode!(args)),
          ReqLLM.ToolCall.new("after-stop", "write_file", JSON.encode!(args)),
          ReqLLM.ToolCall.new("unadmitted-stop", "read_file", JSON.encode!(args))
        ]
      )

    assert {:ok, cp_id} =
             Call.call(
               session,
               {:checkpoint_tool_group, req.request_id, Enum.concat(req.messages, [assistant]),
                calls}
             )

    send_provider_event(session, %Event.AgentStart{})

    send_provider_event(session, %Event.ToolStart{
      tool_call_id: "before-stop",
      name: "write_file",
      args: args,
      invocation_key: {req.request_id, cp_id, "before-stop"}
    })

    assert {:ok, _store} =
             Call.call(
               session,
               {:admit_tool_effect, req.request_id, cp_id, "before-stop", "write_file", args}
             )

    result1 =
      Context.tool_result_message("write_file", "before-stop", "committed before stop", %{
        tool_outcome: :complete,
        is_error: false
      })

    with_blocked_sessions_dir(dir, "before-stop-fail", fn ->
      assert {:error, {:tool_outcome_persistence_failed, _reason}} =
               Call.call(
                 session,
                 {:complete_tool_effect, req.request_id, cp_id, "before-stop", result1, nil, nil}
               )
    end)

    assert :ok =
             Call.call(
               session,
               {:complete_tool_effect, req.request_id, cp_id, "before-stop", result1, nil, nil}
             )

    state_before_stop = Call.state(session)
    assert state_before_stop.live_request_id == req.request_id
    assert state_before_stop.tool_authority.invocations == %{}

    send_provider_event(session, %Event.ToolStart{
      tool_call_id: "after-stop",
      name: "write_file",
      args: args,
      invocation_key: {req.request_id, cp_id, "after-stop"}
    })

    assert {:ok, _store} =
             Call.call(
               session,
               {:admit_tool_effect, req.request_id, cp_id, "after-stop", "write_file", args}
             )

    result2 =
      Context.tool_result_message("write_file", "after-stop", "failed outcome", %{
        tool_outcome: :complete,
        is_error: false
      })

    with_blocked_sessions_dir(dir, "after-stop-fail", fn ->
      assert {:error, {:tool_outcome_persistence_failed, _reason}} =
               Call.call(
                 session,
                 {:complete_tool_effect, req.request_id, cp_id, "after-stop", result2, nil, nil}
               )
    end)

    %{stop_target: {_, _} = stop_target} = Session.editor_snapshot(session)
    assert {:error, :effect_reconciliation_failed} = Session.stop_turn(session, stop_target)
    assert Session.status(session) == :error

    stopped = Call.state(session)
    assert stopped.live_request_id == nil
    assert stopped.continuation.active_request.request_id == req.request_id
    assert map_size(stopped.tool_authority.invocations) == 1

    record_path = Path.join(SessionStore.sessions_dir(dir), "#{session_id}.json")
    raw_at_stop = File.read!(record_path)

    assert {:error, {:tool_outcome_persistence_failed, :effect_reconciliation_required}} =
             Call.call(
               session,
               {:complete_tool_effect, req.request_id, cp_id, "after-stop", result2, nil, nil}
             )

    cancelled =
      Context.tool_result_message("read_file", "unadmitted-stop", "cancelled late", %{
        tool_outcome: :cancelled,
        is_error: true
      })

    assert {:error, {:tool_outcome_persistence_failed, :effect_reconciliation_required}} =
             Call.call(
               session,
               {:cancel_unadmitted_tool, req.request_id, cp_id, "unadmitted-stop", cancelled}
             )

    send(session, {:agent_provider_event, req.request_id, %Event.TextDelta{delta: "late-delta"}})
    assert Call.state(session).live_request_id == nil
    refute_received {:agent_event, ^session, {:text_delta, "late-delta"}}
    assert File.read!(record_path) == raw_at_stop

    assert :ok = Session.load_session(session, session_id)
    assert Session.status(session) == :idle
    assert Call.state(session).continuation.tool_checkpoint == nil
  end

  test "composer, queue, thinking, MCP Clear, drain, and reclaim writes freeze under recovery required",
       %{tmp_dir: dir} do
    runtime = start_artifact_runtime(dir)

    assert_all_writes_frozen_under_recovery(dir, runtime)
    assert_idle_reclaim_frozen_under_recovery(dir, runtime)
  end

  test "MCP Clear preserves a healthy conversation when its write fails", %{tmp_dir: dir} do
    runtime = start_artifact_runtime(dir)

    session =
      start_persistence_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self(), notify_new_session?: true],
        session_store_dir: dir,
        artifact_runtime: runtime,
        persist?: true
      )

    session_id = Session.session_id(session)
    provider = Session.get_provider(session)
    assert :ok = Session.subscribe(session)
    assert :ok = Session.send_prompt(session, "keep-on-clear")
    assert_receive {:continuation_request, req}

    assert :ok =
             Minga.Test.SessionContinuationProvider.complete(
               provider,
               req,
               Enum.concat(req.messages, [Context.assistant("done")])
             )

    assert_receive {:agent_event, ^session, {:status_changed, :idle}}
    assert {:user, "keep-on-clear"} in Session.messages(session)

    record_path = Path.join(SessionStore.sessions_dir(dir), "#{session_id}.json")
    raw_before = File.read!(record_path)

    with_blocked_sessions_dir(dir, "mcp-clear-fail", fn ->
      req_id = Session.request_clear_mcp_session(session, session_id)

      assert {:reply, {:error, {:conversation_persistence_failed, _reason}}} =
               :gen_server.wait_response(req_id, wait_timeout())
    end)

    assert {:user, "keep-on-clear"} in Session.messages(session)
    assert File.read!(record_path) == raw_before
    first_req_id = req.request_id
    assert [%{request_id: ^first_req_id}] = Call.call(provider, :prompt_history)
    refute_received :provider_new_session_called

    assert :ok = Session.send_prompt(session, "follow up after failed clear")
    assert_receive {:continuation_request, follow_up_req}

    assert [
             %{content: [%{text: "keep-on-clear"}]},
             %{content: [%{text: "done"}]},
             %{content: [%{text: "follow up after failed clear"}]}
           ] = follow_up_req.messages

    assert [_first_req, _second_req] = Call.call(provider, :prompt_history)

    assert :ok =
             Minga.Test.SessionContinuationProvider.complete(
               provider,
               follow_up_req,
               Enum.concat(follow_up_req.messages, [Context.assistant("done-2")])
             )

    assert_receive {:agent_event, ^session, {:status_changed, :idle}}

    # If the provider refuses new_session/1 after disk commits Clear, Session recycles the provider cleanly.
    assert :ok = Call.call(provider, {:set_new_session_result, {:error, :provider_clear_busy}})
    req_id_recycle = Session.request_clear_mcp_session(session, session_id)
    assert {:reply, :ok} = :gen_server.wait_response(req_id_recycle, wait_timeout())

    recycled_provider = Session.get_provider(session)
    assert is_pid(recycled_provider) and recycled_provider != provider
    refute Process.alive?(provider)
    assert Call.call(recycled_provider, :prompt_history) == []

    assert :ok = Session.send_prompt(session, "after recycled clear")
    assert_receive {:continuation_request, recycled_req}
    assert [%{role: :user, content: [%{text: "after recycled clear"}]}] = recycled_req.messages

    # Native provider keeps its accumulated session_cost and conversation when pre-rename Clear fails.
    test_pid = self()
    native_turn = :atomics.new(1, [])

    native_client = fn _model, messages, opts ->
      :ok = admit_mock_request!(messages, opts)
      turn = :atomics.add_get(native_turn, 1, 1)
      send(test_pid, {:native_clear_request, turn, messages})

      build_stream_response(
        [
          ReqLLM.StreamChunk.text("native reply #{turn}"),
          ReqLLM.StreamChunk.meta(%{finish_reason: :stop})
        ],
        %{total_cost: 0.2}
      )
    end

    native_session =
      start_persistence_session(
        provider: MingaAgent.Providers.Native,
        persist?: true,
        session_store_dir: dir,
        artifact_runtime: runtime,
        provider_opts: [
          provider: "openai",
          model: MingaAgent.Test.ModelSelectionFixture.model_intent(),
          model_resolver_opts: MingaAgent.Test.ModelSelectionFixture.resolver_opts(),
          credential_opts: [env: %{"OPENAI_API_KEY" => "fixture-openai-key"}],
          tools: [],
          worktree_scope?: false,
          project_root: dir,
          config: %MingaAgent.Config{tool_approval: :none},
          llm_client: native_client,
          max_retries: 0,
          max_cost: 1.0
        ]
      )

    native_id = Session.session_id(native_session)
    assert :ok = Session.subscribe(native_session)
    assert :ok = Session.send_prompt(native_session, "native keep")
    assert_receive {:native_clear_request, 1, _messages}
    assert_receive {:agent_event, ^native_session, {:status_changed, :idle}}

    native_provider = Session.get_provider(native_session)
    assert_in_delta Call.state(native_provider).session_cost, 0.2, 0.0001

    with_blocked_sessions_dir(dir, "native-mcp-clear-fail", fn ->
      native_req_id = Session.request_clear_mcp_session(native_session, native_id)

      assert {:reply, {:error, {:conversation_persistence_failed, _reason}}} =
               :gen_server.wait_response(native_req_id, wait_timeout())
    end)

    assert_in_delta Call.state(native_provider).session_cost, 0.2, 0.0001
    assert :ok = Session.send_prompt(native_session, "native follow up")
    assert_receive {:native_clear_request, 2, turn2_messages}
    assert_receive {:agent_event, ^native_session, {:status_changed, :idle}}
    non_system = Enum.reject(turn2_messages, &(&1.role == :system))

    assert [
             %{content: [%{text: "native keep"}]},
             %{content: [%{text: "native reply 1"}]},
             %{content: [%{text: "native follow up"}]}
           ] = non_system

    assert_in_delta Call.state(native_provider).session_cost, 0.4, 0.0001

    # Post-rename Clear failure installs cleared state matching disk and resets the provider.
    {armed_clear, injector_clear} = armed_after_rename_fault()

    uncertain_session =
      start_persistence_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self(), notify_new_session?: true],
        session_store_dir: dir,
        artifact_runtime: runtime,
        session_store_fault_injector: injector_clear,
        persist?: true
      )

    uncertain_id = Session.session_id(uncertain_session)
    uncertain_provider = Session.get_provider(uncertain_session)
    assert :ok = Session.subscribe(uncertain_session)
    assert :ok = Session.send_prompt(uncertain_session, "drop on post-rename clear")
    assert_receive {:continuation_request, uncertain_req}

    assert :ok =
             Minga.Test.SessionContinuationProvider.complete(
               uncertain_provider,
               uncertain_req,
               Enum.concat(uncertain_req.messages, [Context.assistant("uncertain-done")])
             )

    assert_receive {:agent_event, ^uncertain_session, {:status_changed, :idle}}
    :atomics.put(armed_clear, 1, 1)

    uncertain_req_id = Session.request_clear_mcp_session(uncertain_session, uncertain_id)

    assert {:reply, {:error, {:conversation_persistence_uncertain, :injected_post_rename_fault}}} =
             :gen_server.wait_response(uncertain_req_id, wait_timeout())

    assert_receive :provider_new_session_called
    assert Call.call(uncertain_provider, :prompt_history) == []
    assert {:ok, disk_cleared} = SessionStore.load(uncertain_id, dir, artifact_runtime: runtime)
    assert disk_cleared.continuation.messages == []
    refute {:user, "drop on post-rename clear"} in Session.messages(uncertain_session)

    assert :ok = Session.send_prompt(uncertain_session, "after uncertain clear")
    assert_receive {:continuation_request, after_uncertain_req}

    assert [%{role: :user, content: [%{text: "after uncertain clear"}]}] =
             after_uncertain_req.messages
  end

  test "refused MCP Clear preserves active background jobs and pending save timers", %{
    tmp_dir: dir
  } do
    runtime = start_artifact_runtime(dir)

    session =
      start_persistence_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self(), notify_new_session?: true],
        session_store_dir: dir,
        artifact_runtime: runtime,
        persist?: true
      )

    session_id = Session.session_id(session)
    provider = Session.get_provider(session)
    assert :ok = Session.subscribe(session)
    assert :ok = Session.send_prompt(session, "keep job alive on clear refusal")
    assert_receive {:continuation_request, req}

    assert :ok =
             Minga.Test.SessionContinuationProvider.complete(
               provider,
               req,
               Enum.concat(req.messages, [Context.assistant("done")])
             )

    assert_receive {:agent_event, ^session, {:status_changed, :idle}}

    job_spec = %{command: "block", cwd: dir, background?: true, timeout_secs: 30}
    assert {:ok, record, owner} = Session.admit_job(session, job_spec)

    assert :ok =
             JobOwner.start_background(owner, record,
               process_backend: ClearJobBackend,
               observer: self(),
               capture_key: {:delivery, "clear-job", "call-1"}
             )

    assert_receive {:clear_job_started, job_task}
    owner_ref = Process.monitor(owner)
    job_task_ref = Process.monitor(job_task)

    token = make_ref()
    timer_ref = Process.send_after(session, {:save_session, token}, 60_000)

    # The assertion is about retaining this exact scheduled write, not beating the normal debounce.
    Call.replace_state(session, fn state ->
      {dirty, previous} = Persistence.changed(state.persistence)
      if previous, do: Process.cancel_timer(elem(previous, 1))
      {:ok, armed} = Persistence.scheduled(dirty, token, timer_ref)
      %{state | persistence: armed}
    end)

    with_blocked_sessions_dir(dir, "clear-job-refusal", fn ->
      req_id = Session.request_clear_mcp_session(session, session_id)

      assert {:reply, {:error, {:conversation_persistence_failed, _reason}}} =
               :gen_server.wait_response(req_id, wait_timeout())
    end)

    assert [%JobRecord{id: job_id, status: :running}] = Session.jobs(session)
    assert job_id == record.id
    assert {^token, ^timer_ref} = Call.state(session).persistence.timer
    assert is_integer(Process.read_timer(timer_ref))
    refute_received {:DOWN, ^owner_ref, :process, ^owner, _reason}
    refute_received {:DOWN, ^job_task_ref, :process, ^job_task, _reason}
    refute_received {:agent_event, ^session, {:jobs_changed, []}}

    # The surviving job still completes cleanly under the original JobOwner and wakes idle notice delivery.
    send(job_task, :release)
    assert_receive {:DOWN, ^job_task_ref, :process, ^job_task, :normal}

    assert_receive {:agent_event, ^session,
                    {:jobs_changed, [%JobRecord{id: ^job_id, status: {:terminal, :completed, 0}}]}}

    assert {:ok, %JobRecord{status: {:terminal, :completed, 0}}} = Session.job(session, job_id)
    assert_receive {:continuation_request, notice_req}

    assert :ok =
             Minga.Test.SessionContinuationProvider.complete(
               provider,
               notice_req,
               Enum.concat(notice_req.messages, [Context.assistant("noticed")])
             )

    assert_receive {:agent_event, ^session, {:status_changed, :idle}}

    # Once Clear commits, a live job is reaped and replaced as part of teardown.
    assert {:ok, second_record, second_owner} = Session.admit_job(session, job_spec)

    assert :ok =
             JobOwner.start_background(second_owner, second_record,
               process_backend: ClearJobBackend,
               observer: self(),
               capture_key: {:delivery, "clear-job", "call-2"}
             )

    assert_receive {:clear_job_started, second_task}
    second_owner_ref = Process.monitor(second_owner)
    second_task_ref = Process.monitor(second_task)

    req_id_ok = Session.request_clear_mcp_session(session, session_id)
    assert {:reply, :ok} = :gen_server.wait_response(req_id_ok, wait_timeout())

    assert_receive {:DOWN, ^second_owner_ref, :process, ^second_owner, _reason}
    assert_receive {:DOWN, ^second_task_ref, :process, ^second_task, _reason}
    assert_receive {:agent_event, ^session, {:jobs_changed, []}}
    assert Session.jobs(session) == []
  end

  test "staged reload recovery keeps durable record intact when provider restoration fails after preparation",
       %{tmp_dir: dir} do
    runtime = start_artifact_runtime(dir)

    {session_id, raw_before, record_path} =
      save_interrupted_target_record(dir, runtime, "staged-reload", "claude-sonnet-4-20250514")

    loader =
      start_persistence_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self(), model: "other-model-requiring-switch"],
        session_store_dir: dir,
        artifact_runtime: runtime,
        persist?: true
      )

    loader_provider = Session.get_provider(loader)

    assert :ok =
             Call.call(
               loader_provider,
               {:set_model_result, {:error, :injected_model_restore_fault}}
             )

    assert {:error, {:provider_model_restore_failed, :injected_model_restore_fault}} =
             Session.load_session(loader, session_id)

    assert File.read!(record_path) == raw_before

    assert :ok = Call.call(loader_provider, {:set_model_result, :ok})
    assert :ok = Session.load_session(loader, session_id)
    assert Session.status(loader) == :idle
    assert Call.state(loader).continuation.tool_checkpoint == nil

    assert {:ok, reloaded} = SessionStore.load(session_id, dir, artifact_runtime: runtime)
    assert reloaded.continuation.tool_checkpoint == nil

    assert [%{tool_call_id: "call-staged-reload"}] =
             Enum.filter(reloaded.continuation.messages, &(&1.role == :tool))
  end

  test "post-rename checkpoint reconciliation fault during Reload switches Session, provider, and identity to match disk",
       %{tmp_dir: dir} do
    runtime = start_artifact_runtime(dir)
    manager = start_test_session_manager()

    {target_id, raw_target, target_record_path} =
      save_interrupted_target_record(
        dir,
        runtime,
        "post-rename-reload",
        "claude-sonnet-4-20250514"
      )

    injector =
      nth_rename_fault_injector(:after_session_snapshot_rename, 2, :injected_post_rename_fault)

    {:ok, initial_id, loader} =
      start_managed_loader_session(
        manager,
        dir,
        runtime,
        [test_pid: self(), model: "loader-initial-model"],
        session_store_fault_injector: injector
      )

    assert {:error, {:checkpoint_reconciliation_uncertain, :injected_post_rename_fault}} =
             Session.load_session(loader, target_id)

    assert File.read!(target_record_path) != raw_target
    assert Session.session_id(loader) == target_id
    assert {:ok, ^loader} = MingaAgent.SessionManager.get_session(manager, target_id)
    assert {:error, :not_found} = MingaAgent.SessionManager.get_session(manager, initial_id)
    assert Session.status(loader) == :idle
    assert Call.state(loader).continuation.tool_checkpoint == nil
    assert Call.state(loader).provider.model_name == "claude-sonnet-4-20250514"

    assert {:ok, on_disk} = SessionStore.load(target_id, dir, artifact_runtime: runtime)
    assert on_disk.continuation.tool_checkpoint == nil
    assert Call.state(loader).continuation.messages == on_disk.continuation.messages

    assert :ok = Session.send_prompt(loader, "continue after uncertain reload")
    assert_receive {:continuation_request, req}
    assert Enum.any?(req.messages, &match?(%{role: :tool}, &1))
  end

  test "foreign managed record reload refuses stale reservation before clearing target checkpoint and rolls back provider model",
       %{tmp_dir: dir} do
    runtime = start_artifact_runtime(dir)
    manager = start_test_session_manager()

    {target_id, raw_target, target_record_path} =
      save_interrupted_target_record(dir, runtime, "stale-reservation-target", "target-model")

    {:ok, initial_id, loader} =
      start_managed_loader_session(manager, dir, runtime,
        test_pid: self(),
        model: "loader-initial-model",
        set_model_gate: self()
      )

    load_task = Task.async(fn -> Session.load_session(loader, target_id) end)
    assert_receive {:provider_set_model_paused, provider_pid, "target-model"}

    :sys.replace_state(manager, fn s ->
      %{s | identity_reservations: %{}, identity_reservations_by_owner: %{}}
    end)

    send(provider_pid, {:release_set_model, :ok})

    assert {:error, {:session_identity_commit_failed, :stale_identity_reservation}} =
             Task.await(load_task, wait_timeout())

    assert File.read!(target_record_path) == raw_target
    assert Session.session_id(loader) == initial_id
    assert {:ok, ^loader} = MingaAgent.SessionManager.get_session(manager, initial_id)
    assert {:error, :not_found} = MingaAgent.SessionManager.get_session(manager, target_id)
    assert Call.state(loader).provider.model_name == "loader-initial-model"
    assert ["target-model", "loader-initial-model"] = Call.call(provider_pid, :set_model_calls)

    assert {:ok, persisted_target} = SessionStore.load(target_id, dir, artifact_runtime: runtime)
    assert persisted_target.continuation.tool_checkpoint != nil
  end

  test "managed reload keeps source registered while writing and releases the target after refusal",
       %{tmp_dir: dir} do
    runtime = start_artifact_runtime(dir)
    manager = start_test_session_manager()

    {target_id, raw_target, target_record_path} =
      save_interrupted_target_record(dir, runtime, "held-write-target", "target-model")

    {paused_loader_injector, control} = held_reload_write_injector(self(), 2)

    {:ok, initial_id, loader} =
      start_managed_loader_session(
        manager,
        dir,
        runtime,
        [test_pid: self(), model: "loader-initial-model"],
        session_store_fault_injector: paused_loader_injector
      )

    {:ok, initial_token} = SessionManager.session_token(manager, initial_id)
    load_task = Task.async(fn -> Session.load_session(loader, target_id) end)
    assert_receive {:reload_write_paused, writer_pid}

    assert {:ok, ^loader} = SessionManager.get_session(manager, initial_id)
    assert {:error, :not_found} = SessionManager.get_session(manager, target_id)
    assert {:ok, ^initial_token} = SessionManager.session_token(manager, initial_id)
    assert {:error, :not_found} = SessionManager.session_token(manager, target_id)
    assert {:ok, ^initial_id} = SessionManager.session_id_for_pid(manager, loader)

    assert {:ok, ^initial_id, ^loader} =
             SessionManager.start_session(manager, session_id: initial_id)

    assert {:ok, ^initial_id, ^loader} =
             SessionManager.start_or_get_session(manager, initial_id, [])

    assert {:error, :session_id_in_use} =
             SessionManager.start_session(manager, session_id: target_id)

    assert {:error, :session_id_in_use} =
             SessionManager.start_or_get_session(manager, target_id, [])

    send(writer_pid, {:release_reload_write, {:error, :disk_full}})

    assert {:error, {:checkpoint_reconciliation_failed, :disk_full}} =
             Task.await(load_task, wait_timeout())

    assert File.read!(target_record_path) == raw_target
    assert Session.session_id(loader) == initial_id
    assert {:ok, ^loader} = SessionManager.get_session(manager, initial_id)
    assert {:ok, ^initial_token} = SessionManager.session_token(manager, initial_id)
    assert {:error, :not_found} = SessionManager.get_session(manager, target_id)
    assert Call.state(loader).provider.model_name == "loader-initial-model"

    # Retrying the same target proves the refusal released that reservation.
    :atomics.put(control, 1, 0)
    commit_task = Task.async(fn -> Session.load_session(loader, target_id) end)
    assert_receive {:reload_write_paused, commit_writer_pid}
    assert {:ok, ^loader} = SessionManager.get_session(manager, initial_id)
    assert {:error, :not_found} = SessionManager.get_session(manager, target_id)

    assert {:error, :session_id_in_use} =
             SessionManager.start_session(manager, session_id: target_id)

    send(commit_writer_pid, {:release_reload_write, :ok})
    assert :ok = Task.await(commit_task, wait_timeout())

    assert {:ok, ^loader} = SessionManager.get_session(manager, target_id)
    assert {:error, :not_found} = SessionManager.get_session(manager, initial_id)

    assert {:ok, %{continuation: %{tool_checkpoint: nil}}} =
             SessionStore.load(target_id, dir, artifact_runtime: runtime)

    assert {:ok, ^initial_id, replacement} =
             SessionManager.start_session(manager, session_id: initial_id, persist?: false)

    assert replacement != loader

    # A concurrent stop while a reload disk write is held waits until the staged commit settles
    # so teardown tracks the committed target ID on commit or the source ID on rollback.
    Minga.Events.subscribe(:agent_session_stopped)

    {stop_commit_injector, _stop_commit_calls} = held_reload_write_injector(self(), 2)

    {stop_commit_target_id, _raw_sc, _sc_path} =
      save_interrupted_target_record(dir, runtime, "stop-during-commit", "target-model")

    {:ok, stop_commit_initial_id, stop_commit_loader} =
      start_managed_loader_session(
        manager,
        dir,
        runtime,
        [test_pid: self(), model: "loader-initial-model"],
        session_store_fault_injector: stop_commit_injector
      )

    commit_stop_load =
      Task.async(fn -> Session.load_session(stop_commit_loader, stop_commit_target_id) end)

    assert_receive {:reload_write_paused, stop_commit_writer}

    commit_stop_task =
      Task.async(fn -> SessionManager.stop_session(manager, stop_commit_initial_id) end)

    assert_pending_stop(manager, stop_commit_loader, commit_stop_task.pid)

    refute_received {:minga_event, :agent_session_stopped,
                     %SessionStoppedEvent{pid: ^stop_commit_loader}}

    send(stop_commit_writer, {:release_reload_write, :ok})
    assert :ok = Task.await(commit_stop_load, wait_timeout())
    assert :ok = Task.await(commit_stop_task, wait_timeout())

    assert_receive {:minga_event, :agent_session_stopped,
                    %SessionStoppedEvent{
                      session_id: ^stop_commit_target_id,
                      pid: ^stop_commit_loader
                    }}

    assert {:error, :not_found} = SessionManager.get_session(manager, stop_commit_initial_id)
    assert {:error, :not_found} = SessionManager.get_session(manager, stop_commit_target_id)

    {stop_abort_injector, _stop_abort_calls} = held_reload_write_injector(self(), 2)

    {stop_abort_target_id, _raw_sa, _sa_path} =
      save_interrupted_target_record(dir, runtime, "stop-during-rollback", "target-model")

    {:ok, stop_abort_initial_id, stop_abort_loader} =
      start_managed_loader_session(
        manager,
        dir,
        runtime,
        [test_pid: self(), model: "loader-initial-model"],
        session_store_fault_injector: stop_abort_injector
      )

    abort_stop_load =
      Task.async(fn -> Session.load_session(stop_abort_loader, stop_abort_target_id) end)

    assert_receive {:reload_write_paused, stop_abort_writer}

    abort_stop_task =
      Task.async(fn -> SessionManager.stop_session(manager, stop_abort_initial_id) end)

    assert_pending_stop(manager, stop_abort_loader, abort_stop_task.pid)

    refute_received {:minga_event, :agent_session_stopped,
                     %SessionStoppedEvent{pid: ^stop_abort_loader}}

    send(stop_abort_writer, {:release_reload_write, {:error, :disk_full}})

    assert {:error, {:checkpoint_reconciliation_failed, :disk_full}} =
             Task.await(abort_stop_load, wait_timeout())

    assert :ok = Task.await(abort_stop_task, wait_timeout())

    assert_receive {:minga_event, :agent_session_stopped,
                    %SessionStoppedEvent{
                      session_id: ^stop_abort_initial_id,
                      pid: ^stop_abort_loader
                    }}

    assert {:error, :not_found} = SessionManager.get_session(manager, stop_abort_initial_id)
    assert {:error, :not_found} = SessionManager.get_session(manager, stop_abort_target_id)

    # If the manager refuses finish_session_identity_commit, Session never reports :ok or installs target state.
    refusing_manager = start_supervised!({RefusingRekeyManager, observer: self()})
    refused_rekey_id = "refused-rekey-initial-#{System.unique_integer([:positive])}"

    refused_rekey_session =
      start_supervised!(
        {MingaAgent.Session,
         session_id: refused_rekey_id,
         session_manager: refusing_manager,
         provider: Minga.Test.SessionContinuationProvider,
         provider_opts: [test_pid: self(), model: "loader-initial-model"],
         session_store_dir: dir,
         artifact_runtime: runtime,
         persist?: true}
      )

    assert {:error, {:session_identity_commit_failed, :stale_identity_reservation}} =
             Session.load_session(refused_rekey_session, stop_abort_target_id)

    assert_receive {:aborted_reservation, {^stop_abort_target_id, _ref}}
    assert Session.session_id(refused_rekey_session) == refused_rekey_id
    assert Call.state(refused_rekey_session).provider.model_name == "loader-initial-model"
  end

  test "a refused reload cannot clear profile memory or undo an append during the write", %{
    tmp_dir: dir
  } do
    runtime = start_artifact_runtime(dir)
    manager = start_test_session_manager()
    assert :ok = Memory.append("initial saved memory", dir)
    initial_memory = Memory.read(dir)

    {target_id, _raw_target, _target_path} =
      save_interrupted_target_record(dir, runtime, "reload-with-null-memory", "target-model",
        memory: nil
      )

    {held_injector, _calls} = held_reload_write_injector(self(), 2)

    {:ok, initial_id, loader} =
      start_managed_loader_session(
        manager,
        dir,
        runtime,
        [test_pid: self(), model: "loader-initial-model"],
        session_store_fault_injector: held_injector
      )

    load_task = Task.async(fn -> Session.load_session(loader, target_id) end)
    assert_receive {:reload_write_paused, writer_pid}

    assert Memory.read(dir) == initial_memory

    assert {:ok, "Saved to memory: concurrent append during reload"} =
             MingaAgent.Tools.MemoryWrite.execute("concurrent append during reload", dir)

    send(writer_pid, {:release_reload_write, {:error, :disk_full}})

    assert {:error, {:checkpoint_reconciliation_failed, :disk_full}} =
             Task.await(load_task, wait_timeout())

    memory = Memory.read(dir)
    assert String.starts_with?(memory, initial_memory)
    assert memory =~ "concurrent append during reload"
    assert Session.session_id(loader) == initial_id
  end

  test "reload provider rollback failure fences prompts until a new route or valid load recovers",
       %{tmp_dir: dir} do
    runtime = start_artifact_runtime(dir)
    manager = start_test_session_manager()

    {target_id, _raw_target, _target_path} =
      save_interrupted_target_record(dir, runtime, "provider-rollback-fail", "target-model")

    {clean_id, _raw_clean, _clean_path} =
      save_interrupted_target_record(dir, runtime, "provider-rollback-recover", "recovered-model")

    {:ok, initial_id, loader} =
      start_managed_loader_session(
        manager,
        dir,
        runtime,
        [
          test_pid: self(),
          model: "loader-initial-model",
          model_results: [:ok, {:error, :rollback_refused}]
        ],
        session_store_fault_injector:
          nth_rename_fault_injector(:before_session_snapshot_rename, 2, :disk_full)
      )

    provider_pid = Session.get_provider(loader)
    provider_ref = Process.monitor(provider_pid)

    assert {:error,
            {:restore_rollback_failed, {:checkpoint_reconciliation_failed, :disk_full},
             :rollback_refused}} = Session.load_session(loader, target_id)

    assert_receive {:DOWN, ^provider_ref, :process, ^provider_pid, _reason}
    refute Process.alive?(provider_pid)
    assert Session.get_provider(loader) == nil
    assert Session.session_id(loader) == initial_id

    assert {:error, {:provider_route_restore_failed, :rollback_refused}} =
             Session.send_prompt(loader, "must not run on wrong target model")

    assert {:error, {:provider_route_restore_failed, :rollback_refused}} =
             Session.continue(loader)

    GenServer.cast(loader, :refresh_credentials)
    Call.state(loader)
    assert Session.get_provider(loader) == nil

    # Loading a healthy record clears the fence and restores usable conversation state.
    assert :ok = Session.load_session(loader, clean_id)
    assert Session.session_id(loader) == clean_id
    assert is_pid(Session.get_provider(loader))

    assert :ok = Session.send_prompt(loader, "recovered after valid load")
    assert_receive {:continuation_request, recovered_req}
    assert Enum.any?(recovered_req.messages, &match?(%{role: :user}, &1))

    # Native provider whose model rollback fails stops its compromised process and recovers via /model.
    native_requests = :atomics.new(1, [])
    test_pid = self()

    native_client = fn _model, messages, opts ->
      :ok = admit_mock_request!(messages, opts)
      count = :atomics.add_get(native_requests, 1, 1)
      send(test_pid, {:native_rollback_request, count, messages})

      build_stream_response(
        [
          ReqLLM.StreamChunk.text("native ok #{count}"),
          ReqLLM.StreamChunk.meta(%{finish_reason: :stop})
        ],
        %{}
      )
    end

    native_target_id = "native-rollback-target"
    target_selection = MingaAgent.Test.ModelSelectionFixture.selection(model_id: "target-native")

    {:ok, _req, target_cp} =
      Continuation.begin_request(Continuation.new(), "req-native-t", 1, [
        Context.user("native target prompt")
      ])

    assert :ok =
             SessionStore.save(
               %{
                 id: native_target_id,
                 timestamp: "2026-01-01T00:00:00Z",
                 model_name: "openai:target-native",
                 provider_name: "openai",
                 model_selection: target_selection,
                 messages: [{:user, "native target prompt"}],
                 continuation: target_cp,
                 usage: %MingaAgent.TurnUsage{}
               },
               dir,
               artifact_runtime: runtime
             )

    target_resolver_opts =
      MingaAgent.Test.ModelSelectionFixture.resolver_opts(model_id: "target-native")

    initial_resolver_opts = MingaAgent.Test.ModelSelectionFixture.resolver_opts()

    combined_resolver_opts =
      Keyword.put(
        initial_resolver_opts,
        :models,
        Keyword.fetch!(initial_resolver_opts, :models) ++
          Keyword.fetch!(target_resolver_opts, :models)
      )

    native_calls = :atomics.new(1, [])
    native_holder = :ets.new(:native_rollback_holder, [:public, :set])
    on_exit(fn -> if :ets.info(native_holder) != :undefined, do: :ets.delete(native_holder) end)

    native_injector = fn
      :before_session_snapshot_rename ->
        if :atomics.add_get(native_calls, 1, 1) == 2 do
          [{:pid, pid}] = :ets.lookup(native_holder, :pid)
          ref = Process.monitor(pid)
          Process.exit(pid, :kill)

          receive do
            {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
          end

          {:error, :disk_full}
        else
          :ok
        end

      _other ->
        :ok
    end

    native_session =
      start_persistence_session(
        provider: MingaAgent.Providers.Native,
        persist?: true,
        session_store_dir: dir,
        artifact_runtime: runtime,
        session_store_fault_injector: native_injector,
        provider_opts: [
          provider: "openai",
          model: MingaAgent.Test.ModelSelectionFixture.model_intent(),
          model_resolver_opts: combined_resolver_opts,
          credential_opts: [env: %{"OPENAI_API_KEY" => "fixture-openai-key"}],
          tools: [],
          worktree_scope?: false,
          project_root: dir,
          config: %MingaAgent.Config{tool_approval: :none},
          llm_client: native_client,
          max_retries: 0
        ]
      )

    native_pid = Session.get_provider(native_session)
    :ets.insert(native_holder, {:pid, native_pid})

    assert {:error,
            {:restore_rollback_failed, {:checkpoint_reconciliation_failed, :disk_full},
             {:provider_unavailable, _reason}}} =
             Session.load_session(native_session, native_target_id)

    assert Session.get_provider(native_session) == nil

    assert {:error, {:provider_route_restore_failed, {:provider_unavailable, _reason}}} =
             Session.send_prompt(native_session, "fenced native prompt")

    assert :atomics.get(native_requests, 1) == 0

    # Picking a valid route with /model recovers the Native session cleanly.
    assert :ok =
             Session.set_model(
               native_session,
               MingaAgent.Test.ModelSelectionFixture.model_intent(),
               wait_timeout()
             )

    assert is_pid(Session.get_provider(native_session))
    assert :ok = Session.subscribe(native_session)
    assert :ok = Session.send_prompt(native_session, "recovered via set_model")
    assert_receive {:native_rollback_request, 1, _messages}
    assert_receive {:agent_event, ^native_session, {:status_changed, :idle}}
  end

  test "post-rename faults keep uncertain checkpoints and admissions aligned with disk until reload",
       %{tmp_dir: dir} do
    runtime = start_artifact_runtime(dir)
    # Part 1: Group 2 post-rename fault installs Group 2 matching disk and recovers on reload.
    {armed_group2, injector_group2} = armed_after_rename_fault()

    session_g2 =
      start_persistence_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self()],
        session_store_dir: dir,
        artifact_runtime: runtime,
        session_store_fault_injector: injector_group2,
        persist?: false
      )

    g2_id = Session.session_id(session_g2)

    {req_g2, _cp1_id, group2_messages, calls2, assistant2, _args2} =
      complete_first_tool_group(session_g2, "group2 uncertain")

    publish_live_baseline!(session_g2)
    :atomics.put(armed_group2, 1, 1)

    assert {:error, {:tool_checkpoint_uncertain, :injected_post_rename_fault}} =
             Call.call(
               session_g2,
               {:checkpoint_tool_group, req_g2.request_id, group2_messages, calls2}
             )

    live_g2 = Call.state(session_g2)
    assert [%{tool_call_id: "g2-call"}] = live_g2.continuation.tool_checkpoint.calls

    assert live_g2.tool_authority.persistence_failure ==
             {:tool_checkpoint_uncertain, :injected_post_rename_fault}

    assert {:ok, disk_g2} = SessionStore.load(g2_id, dir)
    assert [%{tool_call_id: "g2-call"}] = disk_g2.continuation.tool_checkpoint.calls

    assert :ok = Session.load_session(session_g2, g2_id)
    assert Session.status(session_g2) == :idle

    assert [reconciled_g2, ^assistant2 | _rest] =
             Enum.reverse(Call.state(session_g2).continuation.messages)

    assert reconciled_g2.metadata.minga_effect_status == :not_executed

    # Part 2: First effect admission post-rename fault locks execution, matches disk, and recovers as indeterminate.
    {armed_admit, injector_admit} = armed_after_rename_fault()

    session_admit =
      start_persistence_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self()],
        session_store_dir: dir,
        artifact_runtime: runtime,
        session_store_fault_injector: injector_admit,
        persist?: false
      )

    admit_id = Session.session_id(session_admit)
    assert :ok = Session.send_prompt(session_admit, "first admit uncertain")
    assert_receive {:continuation_request, req_admit}
    :ok = admit_stub_dispatch!(session_admit, req_admit.request_id)

    args = %{"path" => "admit-uncertain.txt"}
    calls = [%{tool_call_id: "admit-uncertain-1", name: "write_file", arguments: args}]

    assistant =
      Context.assistant("",
        tool_calls: [ReqLLM.ToolCall.new("admit-uncertain-1", "write_file", JSON.encode!(args))]
      )

    assert {:ok, cp_id} =
             Call.call(
               session_admit,
               {:checkpoint_tool_group, req_admit.request_id,
                Enum.concat(req_admit.messages, [assistant]), calls}
             )

    publish_live_baseline!(session_admit)
    :atomics.put(armed_admit, 1, 1)

    assert {:error, {:effect_admission_uncertain, :injected_post_rename_fault}} =
             Call.call(
               session_admit,
               {:admit_tool_effect, req_admit.request_id, cp_id, "admit-uncertain-1",
                "write_file", args}
             )

    live_admit = Call.state(session_admit)

    assert [%{tool_call_id: "admit-uncertain-1", status: :admitted}] =
             live_admit.continuation.tool_checkpoint.calls

    assert live_admit.tool_authority.persistence_failure ==
             {:effect_admission_uncertain, :injected_post_rename_fault}

    assert {:ok, disk_admit} = SessionStore.load(admit_id, dir)

    assert [%{tool_call_id: "admit-uncertain-1", status: :admitted}] =
             disk_admit.continuation.tool_checkpoint.calls

    assert {:error, :effect_reconciliation_required} =
             Call.call(
               session_admit,
               {:admit_tool_effect, req_admit.request_id, cp_id, "admit-uncertain-1",
                "write_file", args}
             )

    assert :ok = Session.load_session(session_admit, admit_id)
    assert Session.status(session_admit) == :idle

    assert [reconciled_admit, ^assistant | _rest] =
             Enum.reverse(Call.state(session_admit).continuation.messages)

    assert reconciled_admit.metadata.minga_effect_status == :indeterminate
  end

  defp verify_blocked_persistence_recovery(
         session,
         session_id,
         dir,
         durable_before,
         expected_checkpoint,
         dir_suffix,
         trigger_failure_fn,
         interruption
       ) do
    record_path = Path.join(SessionStore.sessions_dir(dir), "#{session_id}.json")
    raw_before = File.read!(record_path)

    with_save_trace(session, fn ->
      with_blocked_sessions_dir(dir, dir_suffix, fn ->
        trigger_failure_fn.()
        assert_save_attempts(session, 1)
        trigger_persistence_failure_interruption(session, interruption)
      end)

      assert_persistence_frozen(session)
      assert Session.status(session) == :error
    end)

    assert File.read!(record_path) == raw_before

    assert_blocked_until_reload(session, session_id, dir, durable_before, expected_checkpoint)
  end

  defp prepare_fail_start_tool_group(dir, session_opts \\ []) do
    session =
      start_persistence_session(
        Keyword.merge(
          [
            provider: Minga.Test.SessionContinuationProvider,
            provider_opts: [test_pid: self()],
            session_store_dir: dir,
            persist?: true
          ],
          session_opts
        )
      )

    session_id = Session.session_id(session)
    assert :ok = Session.subscribe(session)
    assert :ok = Session.send_prompt(session, "fail start group")
    assert_receive {:continuation_request, req}
    :ok = admit_stub_dispatch!(session, req.request_id)

    args = %{"path" => "start-fail.txt"}
    calls = [%{tool_call_id: "start-fail-1", name: "write_file", arguments: args}]

    assistant =
      Context.assistant("",
        tool_calls: [ReqLLM.ToolCall.new("start-fail-1", "write_file", JSON.encode!(args))]
      )

    {:ok, durable_before} = SessionStore.load(session_id, dir)
    assert durable_before.continuation.tool_checkpoint == nil
    refute is_nil(durable_before.continuation.active_request)

    trigger_failure_fn = fn ->
      assert {:error, {:tool_checkpoint_failed, _reason}} =
               Call.call(
                 session,
                 {:checkpoint_tool_group, req.request_id, Enum.concat(req.messages, [assistant]),
                  calls}
               )
    end

    %{
      session: session,
      session_id: session_id,
      req: req,
      durable_before: durable_before,
      assistant: assistant,
      calls: calls,
      trigger_failure_fn: trigger_failure_fn
    }
  end

  defp trigger_persistence_failure_interruption(session, :provider_abort) do
    send_provider_event(session, %Event.Error{message: "Persistence failure aborted turn."})
    send_provider_event(session, %Event.AgentEnd{usage: nil})
  end

  defp trigger_persistence_failure_interruption(session, :stop_turn) do
    %{stop_target: {_, _} = stop_target} = Session.editor_snapshot(session)
    assert {:error, :effect_reconciliation_failed} = Session.stop_turn(session, stop_target)
  end

  defp with_blocked_sessions_dir(dir, suffix, fun) do
    sessions_dir = SessionStore.sessions_dir(dir)
    backup = "#{sessions_dir}.#{suffix}"
    File.rename!(sessions_dir, backup)
    File.write!(sessions_dir, "blocked")

    try do
      fun.()
    after
      File.rm!(sessions_dir)
      File.rename!(backup, sessions_dir)
    end
  end

  defp assert_blocked_until_reload(session, session_id, dir, durable_before, expected_checkpoint) do
    refute_received {:agent_event, ^session, {:error, "Conversation save failed:" <> _}}
    refute_received {:agent_event, ^session, {:resumable_boundary, _}}
    refute {:system, "Stopped", :info} in Session.messages(session)

    blocked = Call.state(session)
    refute is_nil(blocked.continuation.active_request)
    assert blocked.continuation.tool_checkpoint == expected_checkpoint
    assert blocked.stopped_request_id == nil

    assert {:ok, preserved_disk} = SessionStore.load(session_id, dir)

    assert preserved_disk.continuation.active_request ==
             durable_before.continuation.active_request

    assert preserved_disk.continuation.tool_checkpoint == expected_checkpoint

    assert {:error, :effect_reconciliation_required} = Session.send_prompt(session, "blocked")
    assert {:error, :effect_reconciliation_required} = Session.continue(session)
    assert {:error, :effect_reconciliation_required} = Session.branch_at(session, 1)
    assert {:error, :effect_reconciliation_required} = Session.switch_branch(session, 0)

    assert {:error, :effect_reconciliation_required} =
             Session.set_model(session, "anthropic:claude-sonnet-4-20250514")

    assert {:error, :effect_reconciliation_required} = Session.set_provider(session, "native")
    assert {:error, _reason} = Session.compact(session)

    rev_before = blocked.continuation.revision
    assert :ok = Session.abort(session)
    assert :ok = Session.abort_for_id(session, session_id)
    assert Call.state(session).continuation.revision == rev_before

    assert :ok = Session.load_session(session, session_id)
    assert Session.status(session) == :idle
    assert Call.state(session).continuation.active_request == nil
    assert Call.state(session).continuation.tool_checkpoint == nil

    assert {:error, "Use /model to choose a native model."} =
             Session.set_provider(session, "native")

    assert {:error, "Model switching requires the Native provider."} =
             Session.set_model(session, "anthropic:claude-sonnet-4-20250514")

    assert :ok = Session.send_prompt(session, "resumed after reload")
    assert_receive {:continuation_request, _req}
  end

  defp publish_live_baseline!(session) do
    # Only fixture setup ran without persistence. Publish the real live checkpoint once before inducing the fault.
    Call.replace_state(session, fn state ->
      %{
        state
        | persistence: MingaAgent.Session.Persistence.new(true),
          continuation: Continuation.mark_durable(state.continuation)
      }
    end)

    with_save_trace(session, fn ->
      send(session, :save_session)
      assert %{persistence: %{dirty?: false, timer: nil}} = Call.state(session)
      assert_save_attempts(session, 1)
    end)
  end

  defp with_save_trace(session, fun) do
    trace = :trace.session_create(__MODULE__, self(), [])
    1 = :trace.function(trace, {SessionStore, :save, 3}, true, [:global])
    match = [{[session, {:save_session, :_}, :_], [], []}]
    1 = :trace.function(trace, {Process, :send_after, 3}, match, [:global])
    1 = :trace.process(trace, session, true, [:call])

    try do
      fun.()
    after
      :trace.session_destroy(trace)
    end
  end

  defp assert_persistence_frozen(session) do
    flush_pending_save(session)
    send(session, :save_session)
    assert %{persistence: %{timer: nil}} = Call.state(session)
    assert_save_attempts(session, 0)
    refute_received {:trace, ^session, :call, {Process, :send_after, _args}}
  end

  # Callers first fence the action through the Session, or wait for :DOWN. The trace messages have their own barrier.
  defp assert_save_attempts(session, count) do
    ref = :erlang.trace_delivered(session)
    assert_receive {:trace_delivered, ^session, ^ref}

    for _ <- 1..count//1 do
      assert_received {:trace, ^session, :call, {SessionStore, :save, _args}}
    end

    refute_received {:trace, ^session, :call, {SessionStore, :save, _args}}
  end

  defp flush_pending_save(session) do
    case Call.state(session).persistence.timer do
      {token, timer_ref} ->
        Process.cancel_timer(timer_ref)
        send(session, {:save_session, token})
        Call.state(session)

      nil ->
        :ok
    end
  end

  defp max_recorded_boundary_id(continuation) do
    active_max =
      continuation.boundaries
      |> Enum.map(& &1.transcript_id)
      |> Enum.max(fn -> 0 end)

    branch_max =
      continuation.branch_messages
      |> Map.values()
      |> Enum.flat_map(& &1.boundaries)
      |> Enum.map(& &1.transcript_id)
      |> Enum.max(fn -> 0 end)

    max(active_max, branch_max)
  end

  defp build_probe_tool(name, executed) do
    MingaAgent.Tool.Spec.new!(
      source: :config,
      name: name,
      description: "#{name} test probe",
      parameter_schema: %{},
      effect: :read_only,
      approval_level: :auto,
      callback: fn _args ->
        :atomics.add(executed, 1, 1)
        {:ok, "#{name} ok"}
      end
    )
  end

  defp checkpoint_exists_on_disk?(path) do
    with {:ok, body} <- File.read(path),
         {:ok, %{"continuation" => %{"tool_checkpoint" => checkpoint}}} <- JSON.decode(body) do
      is_map(checkpoint)
    else
      _invalid_or_missing -> false
    end
  end

  defp armed_after_rename_fault do
    armed = :atomics.new(1, [])

    injector = fn
      :after_session_snapshot_rename ->
        if :atomics.compare_exchange(armed, 1, 1, 0) == :ok do
          {:error, :injected_post_rename_fault}
        else
          :ok
        end

      _point ->
        :ok
    end

    {armed, injector}
  end

  defp setup_recovery_write_freeze_session(dir, runtime) do
    options = start_supervised!({Minga.Config.Options, name: nil}, id: make_ref())
    assert {:ok, "low"} = Minga.Config.Options.set(options, :agent_thinking_level, "low")

    writer =
      start_supervised!(
        {Minga.Config.Writer,
         name: nil, path: Path.join(dir, "gui_settings_existing_checkpoint.exs")},
        id: make_ref()
      )

    session =
      start_persistence_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self(), notify_new_session?: true],
        session_store_dir: dir,
        artifact_runtime: runtime,
        options_server: options,
        model_defaults: {options, writer},
        idle_gc_timeout_ms: 60_000,
        persist?: false
      )

    session_id = Session.session_id(session)
    assert {:ok, _attachment} = Session.broker_attach(session, self(), :driver, true)
    assert_receive {:agent_question_attachment, ^session, driver_receipt}
    authority = {self(), driver_receipt}

    trigger_failure_fn = trigger_mode_prep(session, :existing_checkpoint)

    draft = %DraftSnapshot{
      text: "saved draft",
      cursor: {0, 0},
      attachments: [],
      paste_blocks: []
    }

    assert {:queued, :follow_up} = Session.queue_follow_up(session, "queued-one")
    assert {:queued, :follow_up} = Session.queue_follow_up(session, "queued-two")
    publish_live_baseline!(session)
    assert {:ok, 1} = request_draft(session, session_id, {:save, 0, draft})
    assert {:ok, queue_target} = Session.queue_target(session, session_id)

    record_path = Path.join(SessionStore.sessions_dir(dir), "#{session_id}.json")
    raw_before = File.read!(record_path)
    with_blocked_sessions_dir(dir, "freeze-existing-checkpoint", trigger_failure_fn)

    %{
      session: session,
      session_id: session_id,
      authority: authority,
      draft: draft,
      queue_target: queue_target,
      options: options,
      record_path: record_path,
      raw_before: raw_before
    }
  end

  defp trigger_mode_prep(session, :zero_checkpoint) do
    assert :ok = Session.send_prompt(session, "freeze fail start")
    assert_receive {:continuation_request, req}
    :ok = admit_stub_dispatch!(session, req.request_id)
    args = %{"path" => "freeze-zero.txt"}
    calls = [%{tool_call_id: "freeze-z1", name: "write_file", arguments: args}]

    assistant =
      Context.assistant("",
        tool_calls: [ReqLLM.ToolCall.new("freeze-z1", "write_file", JSON.encode!(args))]
      )

    fn ->
      assert {:error, {:tool_checkpoint_failed, _reason}} =
               Call.call(
                 session,
                 {:checkpoint_tool_group, req.request_id, Enum.concat(req.messages, [assistant]),
                  calls}
               )
    end
  end

  defp trigger_mode_prep(session, :existing_checkpoint) do
    {req, _cp1_id, group2_messages, calls2, _assistant2, _args2} =
      complete_first_tool_group(session, "freeze fail next")

    fn ->
      assert {:error, {:tool_checkpoint_failed, _reason}} =
               Call.call(
                 session,
                 {:checkpoint_tool_group, req.request_id, group2_messages, calls2}
               )
    end
  end

  defp assert_all_writes_frozen_under_recovery(dir, runtime) do
    ctx = setup_recovery_write_freeze_session(dir, runtime)
    session = ctx.session
    session_id = ctx.session_id
    authority = ctx.authority
    draft = ctx.draft
    target = ctx.queue_target

    with_save_trace(session, fn ->
      assert_frozen_composer_and_queue_writes(session, session_id, authority, draft, target)

      assert {:error, :effect_reconciliation_required} =
               Session.set_thinking_level(session, "high")

      assert {:error, :effect_reconciliation_required} = Session.cycle_thinking_level(session)
      assert Minga.Config.Options.get(ctx.options, :agent_thinking_level) == "low"

      assert {:error, :effect_reconciliation_required} =
               Session.set_model(session, "anthropic:claude-sonnet-4-20250514")

      assert_mcp_clear_blocked_under_recovery(session, session_id)

      trigger_persistence_failure_interruption(session, :stop_turn)

      assert {:error, :effect_reconciliation_required} =
               request_draft(session, session_id, {:save, 1, %{draft | text: "after Stop"}})

      assert {:error, :effect_reconciliation_required} =
               Session.send_idle_composer(session, session_id, "blocked after Stop")

      assert Session.get_queued_messages(session) == {[], ["queued-one", "queued-two"]}
      assert {:ok, 1, ^draft} = request_draft(session, session_id, :read)

      # A clean Session would have nothing to flush even without the recovery guard.
      Call.replace_state(session, fn state ->
        {dirty, nil} = Persistence.changed(state.persistence)
        %{state | persistence: dirty}
      end)

      send(session, {:session_drain, :settle, self()})
      assert_receive {:session_drain_state, ^session_id, false}
      assert_persistence_frozen(session)
      assert File.read!(ctx.record_path) == ctx.raw_before
    end)

    GenServer.stop(session, :normal)
    assert File.read!(ctx.record_path) == ctx.raw_before
  end

  defp assert_frozen_composer_and_queue_writes(session, session_id, authority, draft, target) do
    updated = %{draft | text: "mutated"}
    token = String.duplicate("z", 24)

    assert {:error, :effect_reconciliation_required} =
             request_draft(session, session_id, {:save, 1, updated})

    assert {:error, :effect_reconciliation_required} =
             request_draft(session, session_id, {:remove_attachment, 1, updated})

    assert {:error, :effect_reconciliation_required} =
             request_draft(session, session_id, {:recall, 1, draft, :keep_running})

    assert {:error, :effect_reconciliation_required} =
             request_draft(session, session_id, {:recall_one, {1, 1}, 1, draft})

    assert {:error, :effect_reconciliation_required} =
             Session.submit_queued_draft(
               session,
               target,
               :follow_up,
               {1, token, [], "new"},
               "new"
             )

    assert {:error, :effect_reconciliation_required} =
             Session.send_idle_composer(session, session_id, "blocked idle direct")

    assert {:reply, {:error, :effect_reconciliation_required}} =
             :gen_server.wait_response(
               Session.request_composer_send(session, {:idle, session_id}, "blocked idle"),
               wait_timeout()
             )

    assert {:reply, {:error, :effect_reconciliation_required}} =
             :gen_server.wait_response(
               Session.request_composer_send(session, :prompt, "blocked prompt"),
               wait_timeout()
             )

    assert {:reply, {:error, :effect_reconciliation_required}} =
             :gen_server.wait_response(
               Session.request_start_attached_task(session, session_id, "blocked goal", [
                 %{path: "a.ex", label: "a", text: "hi"}
               ]),
               wait_timeout()
             )

    assert {:reply, {:error, :effect_reconciliation_required}} =
             :gen_server.wait_response(
               Session.request_admit_attached_task(session, session_id, 1, []),
               wait_timeout()
             )

    assert {:error, :effect_reconciliation_required} =
             Session.change_queued_input(session, session_id, {1, 1}, {:replace_text, "edited"})

    assert {:error, :effect_reconciliation_required} =
             Session.place_queued_input(session, session_id, {1, 1}, {:before, {2, 1}})

    assert {:error, :effect_reconciliation_required} =
             Session.remote_composer(
               session,
               session_id,
               authority,
               {:submit, 1, token, [], "blocked remote"}
             )

    assert {:error, :effect_reconciliation_required} =
             Session.remote_composer(
               session,
               session_id,
               authority,
               {:queue, target, :follow_up, {1, token, [], "q"}, "q"}
             )

    assert {:error, :effect_reconciliation_required} =
             Session.remote_composer(session, session_id, authority, {:save, 1, updated})

    assert Session.get_queued_messages(session) == {[], ["queued-one", "queued-two"]}
    assert {:ok, 1, ^draft} = request_draft(session, session_id, :read)
  end

  # With an empty queue and no checkpoint, only the recorded failure can prevent reclaim from saving.
  defp assert_idle_reclaim_frozen_under_recovery(dir, runtime) do
    session =
      start_persistence_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self()],
        session_store_dir: dir,
        artifact_runtime: runtime,
        idle_gc_timeout_ms: 60_000,
        persist?: false
      )

    session_id = Session.session_id(session)
    trigger_failure = trigger_mode_prep(session, :zero_checkpoint)
    publish_live_baseline!(session)
    record_path = Path.join(SessionStore.sessions_dir(dir), "#{session_id}.json")
    raw_before = File.read!(record_path)
    with_blocked_sessions_dir(dir, "idle-reclaim-zero-checkpoint", trigger_failure)

    assert :ok = Session.subscribe(session)
    trigger_persistence_failure_interruption(session, :stop_turn)

    with_save_trace(session, fn ->
      assert {:error, :effect_reconciliation_required} =
               Session.send_idle_composer(session, session_id, "blocked with no checkpoint")

      mon = Process.monitor(session)
      assert :ok = Session.unsubscribe(session, self())

      timer_ref =
        MingaAgent.Session.SubscriberLifecycle.reclaim_timer(
          Call.state(session).subscriber_lifecycle
        )

      assert is_reference(timer_ref)
      Process.cancel_timer(timer_ref)
      send(session, {:timeout, timer_ref, :idle_gc})
      assert_receive {:DOWN, ^mon, :process, ^session, :normal}
      assert_save_attempts(session, 0)
    end)

    assert File.read!(record_path) == raw_before
  end

  defp assert_mcp_clear_blocked_under_recovery(session, session_id) do
    req_id = Session.request_clear_mcp_session(session, session_id)

    assert {:reply, {:error, :effect_reconciliation_required}} =
             :gen_server.wait_response(req_id, wait_timeout())

    provider = Session.get_provider(session)
    [_ | _] = Call.call(provider, :prompt_history)
    refute_received :provider_new_session_called
  end

  defp assert_pending_stop(manager, owner, waiter) do
    assert HandledObserver.await(manager, fn state ->
             match?([%{caller_pid: ^waiter}], Map.get(state.pending_stops, owner))
           end)
  end

  defp start_test_session_manager do
    session_supervisor =
      start_supervised!({DynamicSupervisor, strategy: :one_for_one}, id: make_ref())

    {:ok, manager} = SessionManager.start_link(name: nil, session_supervisor: session_supervisor)
    Process.unlink(manager)
    on_exit(fn -> cleanup_test_session_manager(manager) end)
    manager
  end

  defp cleanup_test_session_manager(manager) do
    if Process.alive?(manager) do
      for %{id: id} <- SessionManager.list_sessions(manager) do
        SessionManager.stop_session(manager, id)
      end

      GenServer.stop(manager)
    end
  end

  defp save_interrupted_target_record(dir, runtime, record_id, model_name, extra \\ []) do
    {:ok, request, continuation} =
      Continuation.begin_request(Continuation.new(), "req-#{record_id}", 1, [
        Context.user("interrupted prompt #{record_id}")
      ])

    args = %{"path" => "#{record_id}.txt"}
    call_id = "call-#{record_id}"

    assistant =
      Context.assistant("",
        tool_calls: [ReqLLM.ToolCall.new(call_id, "write_file", JSON.encode!(args))]
      )

    {:ok, _cp_id, checkpointed} =
      Continuation.checkpoint_tool_group(
        admit_continuation_dispatch(continuation, request.request_id),
        request.request_id,
        Enum.concat(request.messages, [assistant]),
        [%{tool_call_id: call_id, name: "write_file", arguments: args}]
      )

    record =
      %{
        id: record_id,
        timestamp: "2026-01-01T00:00:00Z",
        model_name: model_name,
        provider_name: "stub",
        messages: [{:user, "interrupted prompt #{record_id}"}],
        continuation: checkpointed,
        usage: %MingaAgent.TurnUsage{}
      }
      |> Map.merge(Map.new(extra))

    assert :ok = SessionStore.save(record, dir, artifact_runtime: runtime)
    record_path = Path.join(SessionStore.sessions_dir(dir), "#{record_id}.json")
    {record_id, File.read!(record_path), record_path}
  end

  defp start_managed_loader_session(manager, dir, runtime, provider_opts, extra_opts \\ []) do
    opts =
      Keyword.merge(
        [
          provider: Minga.Test.SessionContinuationProvider,
          provider_opts: provider_opts,
          session_store_dir: dir,
          artifact_runtime: runtime,
          persist?: true
        ] ++ persistence_session_defaults(),
        extra_opts
      )

    MingaAgent.SessionManager.start_session(manager, opts)
  end

  defp held_reload_write_injector(test_pid, target_attempt) do
    calls = :atomics.new(1, [])

    injector = fn
      :before_session_snapshot_rename ->
        if :atomics.add_get(calls, 1, 1) == target_attempt do
          send(test_pid, {:reload_write_paused, self()})

          receive do
            {:release_reload_write, result} -> result
          end
        else
          :ok
        end

      _other ->
        :ok
    end

    {injector, calls}
  end

  defp nth_rename_fault_injector(hook, target_attempt, error_reason) do
    calls = :atomics.new(1, [])

    fn
      ^hook ->
        if :atomics.add_get(calls, 1, 1) == target_attempt do
          {:error, error_reason}
        else
          :ok
        end

      _point ->
        :ok
    end
  end

  test "loading a session reconciles non-checkpointed running tool calls and preserves completed_turns",
       %{tmp_dir: dir} do
    id = "reconcile-non-checkpointed-running"
    tc = MingaAgent.ToolCall.new("tc-stale-run", "shell", %{"command" => "mix test"})

    assert :ok =
             SessionStore.save(
               %{
                 id: id,
                 timestamp: "2026-01-01T00:00:00Z",
                 model_name: "test-model",
                 messages: [{:user, "Run checks"}, {:tool_call, tc}],
                 usage: MingaAgent.TurnUsage.new(),
                 continuation: Continuation.new(),
                 completed_turns: 2
               },
               dir
             )

    assert [%{id: ^id, saved_outcome: :interrupted}] =
             Enum.filter(SessionStore.list(dir), &(&1.id == id))

    session =
      start_persistence_session(
        provider: Minga.Test.SessionMockProvider,
        provider_opts: [],
        session_store_dir: dir,
        persist?: true
      )

    assert :ok = Session.load_session(session, id)

    assert [{:user, "Run checks"}, {:tool_call, reconciled}] = Session.messages(session)
    assert reconciled.status == :error
    assert reconciled.is_error == true
    assert reconciled.result =~ "Outcome indeterminate after interruption"

    assert %{completed_turns: 2, interrupted?: true} = Session.editor_snapshot(session)

    # Reopening keeps the interrupted saved outcome on disk and in SessionsSidebar listings.
    assert {:ok, reloaded} = SessionStore.load(id, dir)
    assert [{:user, "Run checks"}, {:tool_call, persisted}] = reloaded.messages
    assert persisted.status == :error
    assert reloaded.completed_turns == 2
    assert reloaded.interrupted? == true

    assert [%{id: ^id, saved_outcome: :interrupted}] =
             Enum.filter(SessionStore.list(dir), &(&1.id == id))
  end

  test "save_to_disk skips greeting user prompts so load, list, and metadata agree on the task title",
       %{tmp_dir: dir} do
    session =
      start_persistence_session(
        provider: Minga.Test.SessionMockProvider,
        provider_opts: [],
        session_store_dir: dir,
        persist?: true
      )

    id = Session.session_id(session)
    assert :ok = Session.send_prompt(session, "hey")
    :sys.get_state(session, :infinity)

    # Inject a greeting assistant message directly after "hey" followed by the real prompt
    # to prove save_to_disk skips the assistant greeting in favor of the next meaningful prompt.
    :sys.replace_state(session, fn state ->
      transcript =
        state.transcript
        |> MingaAgent.Session.Transcript.reset([
          {:user, "hey"},
          {:assistant, "Hello! How can I help today?"},
          {:user, "Fix retry backoff in session manager"}
        ])

      %{state | transcript: transcript}
    end)

    send(session, :save_session)
    :sys.get_state(session, :infinity)

    expected = "Fix retry backoff in session manager"
    assert Session.metadata(session).title == expected
    assert {:ok, %{title: ^expected}} = SessionStore.load(id, dir)
    assert [%{id: ^id, title: ^expected}] = Enum.filter(SessionStore.list(dir), &(&1.id == id))
  end

  test "greeting first prompt defers title_changed until the first meaningful prompt arrives",
       %{tmp_dir: dir} do
    session =
      start_persistence_session(
        provider: Minga.Test.SessionContinuationProvider,
        provider_opts: [test_pid: self()],
        session_store_dir: dir,
        persist?: true
      )

    assert :ok = Session.subscribe(session)
    assert :ok = Session.send_prompt(session, "hey")
    assert_receive {:continuation_request, first_req}
    refute_receive {:agent_event, ^session, {:title_changed, _title}}, 50

    outcome =
      MingaAgent.Session.Outcome.new(
        first_req,
        Enum.concat(first_req.messages, [ReqLLM.Context.assistant("Hi! How can I help?")])
      )

    send_provider_event(session, %Event.AgentStart{})
    send_provider_event(session, %Event.AgentEnd{outcome: outcome})
    await_turn_complete()

    assert :ok = Session.send_prompt(session, "Fix retry backoff in session manager")

    assert_receive {:agent_event, ^session,
                    {:title_changed, "Fix retry backoff in session manager"}}

    assert Session.metadata(session).title == "Fix retry backoff in session manager"
  end

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
