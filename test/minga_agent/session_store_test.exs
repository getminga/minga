defmodule MingaAgent.SessionStoreTest do
  use ExUnit.Case, async: true

  import MingaAgent.ArtifactRuntimeCase, only: [start_artifact_runtime: 1]

  alias MingaAgent.ArtifactQuota
  alias MingaAgent.ArtifactStore
  alias MingaAgent.ArtifactStore.CaptureSpec
  alias MingaAgent.ArtifactStores
  alias MingaAgent.Branch
  alias MingaAgent.DraftAttachment
  alias MingaAgent.DraftImages
  alias MingaAgent.DraftSnapshot
  alias MingaAgent.ModelSelection
  alias MingaAgent.Session.Continuation
  alias MingaAgent.Session.ContinuationCodec
  alias MingaAgent.Session.FileChange
  alias MingaAgent.Session.JobLedger
  alias MingaAgent.Tool.Output
  alias MingaAgent.Tool.Output.Attachment
  alias MingaAgent.Tool.Output.Range
  alias MingaAgent.Tool.Output.Reference
  alias MingaAgent.SessionStore
  alias MingaAgent.TranscriptEntry
  alias MingaAgent.ToolCall
  alias MingaAgent.TurnUsage
  alias ReqLLM.Context

  setup_all do
    # Record-local tests share the real root ledger, not their record IDs or JSON directories.
    %{artifact_runtime: start_artifact_runtime(Minga.Test.TempDir.create!())}
  end

  setup do: %{tmp_dir: Minga.Test.TempDir.create!()}

  # A session that started and was never prompted: its transcript holds only the start notice.
  defp never_prompted(id) do
    %{
      sample_data(id)
      | messages: [{:system, "Session started", :info}],
        message_ids: [10],
        pinned_ids: MapSet.new(),
        branches: []
    }
  end

  defp sample_data(id \\ "test-session-1") do
    %{
      id: id,
      timestamp: DateTime.to_iso8601(DateTime.utc_now()),
      last_message_at: DateTime.to_iso8601(DateTime.utc_now()),
      title: "Hello, how are you?",
      model_name: "claude-sonnet-4",
      provider_name: "native",
      messages: [
        {:system, "Session started", :info},
        {:user, "Hello, how are you?"},
        {:assistant, "I'm doing great!"},
        {:tool_call,
         %ToolCall{
           id: "tc1",
           name: "read_file",
           args: %{"path" => "lib/foo.ex"},
           status: :complete,
           result: "defmodule Foo do\nend",
           is_error: false,
           collapsed: true,
           auto_approved_scope: :session,
           started_at: nil,
           duration_ms: 42
         }},
        {:thinking, "Let me think about this...", true, 4_200},
        {:usage, TurnUsage.new(100, 50, 200, 0, 0.003, cache_write_reported?: false)}
      ],
      message_ids: [10, 20, 30, 40, 50, 60],
      pinned_ids: MapSet.new([20, 50]),
      usage: TurnUsage.new(100, 50, 200, 0, 0.003, cache_write_reported?: false),
      continuation: Continuation.new(),
      branches: [
        Branch.new(
          "branch-1",
          [TranscriptEntry.new(8, {:user, "branch prompt"})],
          ~U[2026-01-01 00:00:00Z]
        )
      ],
      memory: "- [2026-01-01 00:00 UTC] Use concise answers\n"
    }
  end

  # Reader fixtures express the record schema directly, without publishing a
  # current-format snapshot through the durable writer first.
  defp version_two_record(id) do
    %{
      "version" => 2,
      "id" => id,
      "timestamp" => "2026-01-01T00:00:00Z",
      "last_message_at" => "2026-01-01T00:00:00Z",
      "title" => "Fixture conversation",
      "model_name" => "claude-sonnet-4",
      "provider_name" => "native",
      "messages" => [%{"type" => "user", "text" => "question"}],
      "message_ids" => [1],
      "pinned_ids" => [],
      "branches" => [],
      "usage" => %{
        "input" => 0,
        "output" => 0,
        "cache_read" => 0,
        "cache_write" => 0,
        "cost" => 0
      },
      "continuation" => Map.put(ContinuationCodec.encode(Continuation.new()), "version", 2),
      "memory" => "Fixture memory"
    }
  end

  defp version_six_record(id) do
    version_two_record(id)
    |> Map.merge(%{
      "version" => 6,
      "artifact_generation" => Reference.digest(""),
      "continuation" => ContinuationCodec.encode(Continuation.new()),
      "selection_intent" => %{"model" => "claude-sonnet-4", "provider" => "native"}
    })
  end

  defp version_seven_record(id, draft) do
    {:ok, encoded} = DraftSnapshot.encode(draft)

    %{
      "version" => 7,
      "id" => id,
      "conversation" => version_six_record(id),
      "presentation" => %{"revision" => 1, "draft" => encoded},
      "artifact_generation" => Reference.digest("")
    }
  end

  defp legacy_tool_message(id, status, result) do
    %{
      "type" => "tool_call",
      "id" => id,
      "name" => "shell",
      "args" => %{},
      "status" => status,
      "result" => result,
      "is_error" => status == "error",
      "collapsed" => true
    }
  end

  defp fixture_path(dir, id) do
    sessions_dir = SessionStore.sessions_dir(dir)
    File.mkdir_p!(sessions_dir)
    Path.join(sessions_dir, "#{id}.json")
  end

  test "legacy outcomes do not reconstruct missing counts or summaries from display text",
       %{tmp_dir: dir} do
    id = "legacy-outcomes"

    edit =
      legacy_tool_message("edit", "complete", "Edited file")
      |> Map.put("name", "edit_file")
      |> Map.put("preview", %{
        "kind" => "diff",
        "summary" => "file.txt",
        "lines" => ["file: file.txt", "-previous", "+next"]
      })

    shell = legacy_tool_message("shell", "error", "10 tests, 1 failure\n[exit code: 2]")

    record =
      id
      |> version_two_record()
      |> Map.put("messages", [edit, shell])
      |> Map.put("message_ids", [1, 2])

    File.write!(fixture_path(dir, id), JSON.encode!(record))

    assert {:ok,
            %{
              messages: [
                {:tool_call, %ToolCall{diff_counts: nil, preview: %{kind: :diff}}},
                {:tool_call, %ToolCall{failure_summary: nil, status: :error}}
              ]
            }} = SessionStore.load(id, dir)
  end

  describe "persisted tool sources" do
    test "restores each reused call ID from its own committed receipt", %{tmp_dir: dir} do
      first = %FileChange{
        identity: {"request-one", "checkpoint-one", "call"},
        path: Path.join(dir, "one/review.txt"),
        source_verified?: true,
        before: :absent,
        after: :unavailable
      }

      second = %FileChange{
        first
        | identity: {"request-two", "checkpoint-two", "call"},
          path: Path.join(dir, "two/review.txt")
      }

      first_source = %{identity: first.identity, path: first.path}
      second_source = %{identity: second.identity, path: second.path}
      first_tool = completed_source_tool(first_source, "first edit")
      second_tool = completed_source_tool(second_source, "second edit")

      unlinked = %FileChange{first | identity: {"request-three", "checkpoint-three", "call"}}

      unlinked_tool =
        ToolCall.new("call", "write_file", %{"path" => "review.txt"}, unlinked.identity)
        |> ToolCall.complete("old unlinked edit")

      branch =
        Branch.new(
          "earlier",
          [TranscriptEntry.new(10, {:tool_call, first_tool})],
          ~U[2026-01-01 00:00:00Z]
        )

      data =
        sample_data("source-reuse")
        |> Map.merge(%{
          messages: [
            {:tool_call, first_tool},
            {:tool_call, second_tool},
            {:tool_call, unlinked_tool}
          ],
          message_ids: [10, 20, 30],
          pinned_ids: MapSet.new([10]),
          branches: [branch],
          file_changes: [unlinked, second, first]
        })

      assert :ok = SessionStore.save(data, dir)
      assert {:ok, restored} = SessionStore.load(data.id, dir)

      assert [
               {:tool_call, %ToolCall{source: ^first_source, result: "first edit"}},
               {:tool_call, %ToolCall{source: ^second_source, result: "second edit"}},
               {:tool_call, %ToolCall{source: nil, result: "old unlinked edit"}}
             ] = restored.messages

      assert [restored_branch] = restored.branches
      assert [{:tool_call, %ToolCall{source: ^first_source}}] = Branch.messages(restored_branch)
      assert restored.message_ids == [10, 20, 30]
      assert restored.file_changes == [unlinked, second, first]
    end

    test "unverified sources stay unlinked without dropping committed changes", %{tmp_dir: dir} do
      wrong_path = Path.join(dir, "other/review.txt")
      labels = ~w(missing unverified wrong-identity wrong-path duplicate ambiguous deleted)

      cases =
        for label <- labels do
          key = {"request-" <> label, "checkpoint", "call"}

          receipt = %FileChange{
            identity: key,
            path: Path.join(dir, "#{label}/review.txt"),
            source_verified?: true,
            before: :absent,
            after: :unavailable
          }

          changes =
            case label do
              "missing" ->
                []

              "unverified" ->
                [%FileChange{receipt | source_verified?: false}]

              "wrong-identity" ->
                [%FileChange{receipt | identity: {"unrelated", "checkpoint", "call"}}]

              "wrong-path" ->
                [%FileChange{receipt | path: wrong_path}]

              "duplicate" ->
                [receipt, receipt]

              "ambiguous" ->
                [receipt, %FileChange{receipt | path: wrong_path}]

              "deleted" ->
                [%FileChange{receipt | before: :unavailable, after: :absent}]
            end

          tool = completed_source_tool(%{identity: key, path: receipt.path}, label)
          {{:tool_call, tool}, changes}
        end

      messages = Enum.map(cases, &elem(&1, 0))
      changes = Enum.flat_map(cases, &elem(&1, 1))

      entries =
        Enum.with_index(messages, 1) |> Enum.map(fn {msg, id} -> TranscriptEntry.new(id, msg) end)

      branch = Branch.new("earlier", entries, ~U[2026-01-01 00:00:00Z])

      data =
        Map.merge(sample_data("unverified-sources"), %{
          messages: messages,
          message_ids: Enum.map(entries, & &1.id),
          pinned_ids: MapSet.new(),
          branches: [branch],
          file_changes: changes
        })

      assert :ok = SessionStore.save(data, dir)
      assert {:ok, restored} = SessionStore.load(data.id, dir)

      expected = for {:tool_call, tool} <- messages, do: {tool.invocation_key, tool.result}
      assert [restored_branch] = restored.branches

      for messages <- [restored.messages, Branch.messages(restored_branch)] do
        assert Enum.map(messages, fn {:tool_call, %ToolCall{source: nil} = tool} ->
                 {tool.invocation_key, tool.result}
               end) == expected
      end

      assert restored.file_changes == changes
    end

    test "old versioned records preserve file changes without trusting source metadata", %{
      tmp_dir: dir
    } do
      receipt = %FileChange{
        identity: {"request", "checkpoint", "call"},
        path: Path.join(dir, "review.txt"),
        source_verified?: true,
        before: :absent,
        after: :unavailable
      }

      id = "legacy-source"
      key = Tuple.to_list(receipt.identity)

      tool =
        legacy_tool_message("call", "complete", "completed edit")
        |> Map.merge(%{
          "name" => "write_file",
          "output" => nil,
          "invocation_key" => key,
          "source" => %{"identity" => key, "path" => receipt.path}
        })

      legacy =
        Map.merge(version_six_record(id), %{
          "version" => 5,
          "messages" => [tool],
          "file_changes" => [FileChange.encode(receipt)]
        })

      File.write!(fixture_path(dir, id), JSON.encode!(legacy))

      assert {:ok, restored} = SessionStore.load(id, dir)

      assert [{:tool_call, %ToolCall{source: nil, invocation_key: nil, result: "completed edit"}}] =
               restored.messages

      assert restored.file_changes == [receipt]
      assert :ok = SessionStore.save(restored, dir)

      assert {:ok, %{messages: [{:tool_call, %ToolCall{source: nil}}]}} =
               SessionStore.load(id, dir)
    end

    test "legacy import strips source metadata from active and frozen history", %{tmp_dir: dir} do
      receipt = %FileChange{
        identity: {"request", "checkpoint", "call"},
        path: Path.join(dir, "review.txt"),
        source_verified?: true,
        before: :absent,
        after: :unavailable
      }

      tool = %{
        "type" => "tool_call",
        "id" => "call",
        "name" => "write_file",
        "status" => "complete",
        "result" => "completed edit",
        "invocation_key" => Tuple.to_list(receipt.identity),
        "source" => %{"identity" => Tuple.to_list(receipt.identity), "path" => receipt.path}
      }

      legacy = %{
        "version" => 1,
        "id" => "legacy-import-source",
        "timestamp" => "2026-01-01T00:00:00Z",
        "model_name" => "test-model",
        "messages" => [tool],
        "branches" => [
          %{
            "name" => "earlier",
            "messages" => [Map.put(tool, "invocation_key", "unknown-format")],
            "created_at" => "2026-01-01T00:00:00Z"
          }
        ],
        "file_changes" => [FileChange.encode(receipt)],
        "usage" => %{}
      }

      sessions_dir = SessionStore.sessions_dir(dir)
      File.mkdir_p!(sessions_dir)
      path = Path.join(sessions_dir, "legacy-import-source.json")
      original = JSON.encode!(legacy)
      File.write!(path, original)

      assert {:ok, imported} = SessionStore.load_legacy("legacy-import-source", dir)

      assert [{:tool_call, %ToolCall{source: nil, invocation_key: nil, result: "completed edit"}}] =
               imported.messages

      assert [branch] = imported.branches
      assert [{:tool_call, %ToolCall{source: nil, invocation_key: nil}}] = Branch.messages(branch)

      assert :ok = SessionStore.save(%{imported | id: "imported-source"}, dir)

      assert {:ok, %{messages: [{:tool_call, %ToolCall{source: nil}}]}} =
               SessionStore.load("imported-source", dir)

      assert File.read!(path) == original
    end
  end

  defp completed_source_tool(source, result) do
    ToolCall.new("call", "write_file", %{"path" => "review.txt"}, source.identity)
    |> ToolCall.complete(result)
    |> ToolCall.bind_source(source)
  end

  test "saving a checklist preserves the conversation, job ledger, and draft", %{tmp_dir: dir} do
    ledger = settled_ledger(nil)
    data = Map.put(sample_data("checklist-with-draft"), :job_ledger, ledger)
    draft = draft_snapshot("Unsent alongside the checklist")

    tasks = [
      %{
        "id" => "review",
        "description" => "Review",
        "status" => "blocked",
        "note" => "Waiting for a decision"
      }
    ]

    assert {:ok, checklist} = MingaAgent.Checklist.replace(MingaAgent.Checklist.new(), 0, tasks)

    assert :ok = SessionStore.save(data, dir)
    assert {:ok, previous} = SessionStore.load(data.id, dir)
    refute Map.has_key?(previous, :checklist)
    assert {:ok, 1} = SessionStore.save_presentation(data.id, 0, draft, dir)
    assert :ok = SessionStore.save(Map.put(data, :checklist, checklist), dir)
    assert {:ok, restored} = SessionStore.load(data.id, dir)
    assert Map.delete(restored, :checklist) == previous
    assert restored.job_ledger == ledger
    assert %{"conversation" => %{"jobs" => %{"next_seq" => 2}}} = read_saved_record(dir, data.id)

    assert MingaAgent.Checklist.snapshot(restored.checklist) ==
             MingaAgent.Checklist.snapshot(checklist)

    assert {:ok, 1, ^draft} = SessionStore.read_presentation(data.id, dir)
  end

  test "rename and archive commit only their own fields and leave the draft intact", %{
    tmp_dir: dir
  } do
    data = sample_data()
    draft = draft_snapshot("Keep this draft")
    assert :ok = SessionStore.save(data, dir)
    assert {:ok, 1} = SessionStore.save_presentation(data.id, 0, draft, dir)
    path = Path.join(SessionStore.sessions_dir(dir), "#{data.id}.json")
    before = File.read!(path)
    refused = [fault_injector: %{before_session_snapshot_rename: {:error, :disk_full}}]

    assert {:error, :disk_full} =
             SessionStore.rename_conversation(data.id, "Rejected", dir, refused)

    assert File.read!(path) == before

    interrupted = [fault_injector: %{after_session_snapshot_rename: {:error, :interrupted}}]

    assert {:ok, "Review"} =
             SessionStore.rename_conversation(data.id, "Review", dir, interrupted)

    assert {:ok, %{title: "Review"}} = SessionStore.load(data.id, dir)
    assert {:ok, 1, ^draft} = SessionStore.read_presentation(data.id, dir)
    renamed = File.read!(path)
    decoded_renamed = JSON.decode!(renamed)

    assert pop_in(decoded_renamed, ["conversation", "custom_title"]) ==
             {"Review", JSON.decode!(before)}

    assert {:error, :disk_full} = SessionStore.set_archived(data.id, true, dir, refused)
    assert File.read!(path) == renamed
    assert :ok = SessionStore.set_archived(data.id, true, dir, interrupted)

    assert {true, ^decoded_renamed} =
             path |> File.read!() |> JSON.decode!() |> pop_in(["conversation", "archived"])

    assert [%{archived?: true}] = SessionStore.list(dir)
    assert {:ok, 1, ^draft} = SessionStore.read_presentation(data.id, dir)

    assert :ok = SessionStore.set_archived(data.id, false, dir, [])
    assert [%{archived?: false}] = SessionStore.list(dir)
    assert JSON.decode!(File.read!(path)) == decoded_renamed
  end

  test "rename rejects malformed, unknown, and duplicate artifact options after ID and title validation",
       %{tmp_dir: dir} do
    duplicates = [fault_injector: nil, fault_injector: nil]

    for opts <- [[:not_a_keyword], [unknown: nil], duplicates] do
      assert {:error, :invalid_artifact_options} =
               SessionStore.rename_conversation("valid-id", "Review", dir, opts)
    end

    assert {:error, :invalid_session_id} =
             SessionStore.rename_conversation("..", "", dir, duplicates)

    assert {:error, :invalid_session_title} =
             SessionStore.rename_conversation("valid-id", "", dir, duplicates)
  end

  test "queue save refuses before rename and confirms the exact queue after rename", %{
    tmp_dir: dir
  } do
    data = sample_data()
    draft = draft_snapshot("Unsubmitted input")
    assert :ok = SessionStore.save(data, dir)
    assert {:ok, 1} = SessionStore.save_presentation(data.id, 0, draft, dir)

    inputs =
      {3, [{1, 1, "Steer", [], nil}], [{2, 1, "Queue next", [], nil}],
       [{2, "queue-submission-token01", :follow_up, 2}]}

    candidate = Map.put(data, :pending_inputs, inputs)

    refused = [
      confirm_queue_commit: true,
      fault_injector: %{before_session_snapshot_rename: {:error, :disk_full}}
    ]

    assert {:error, :disk_full} = SessionStore.save(candidate, dir, refused)
    assert {:ok, previous} = SessionStore.load(data.id, dir)
    refute Map.get(previous, :pending_inputs)

    interrupted = [
      confirm_queue_commit: true,
      fault_injector: %{after_session_snapshot_rename: {:error, :interrupted}}
    ]

    assert :ok = SessionStore.save(candidate, dir, interrupted)
    assert {:ok, %{pending_inputs: ^inputs}} = SessionStore.load(data.id, dir)
    assert {:ok, 1, ^draft} = SessionStore.read_presentation(data.id, dir)
  end

  describe "draft snapshots" do
    test "new task adopts all context once or leaves the first draft empty", %{
      tmp_dir: dir,
      artifact_runtime: runtime
    } do
      id = "new-task-draft"
      opts = [artifact_runtime: runtime]
      {:ok, store} = ArtifactStores.ensure_record(id, runtime)
      selection = {:selection, "note.ex", "note.ex", "unsaved text"}
      file = {:file, "other.ex", "other.ex", "second snapshot"}

      assert {:error, :invalid_attachment_text} =
               SessionStore.adopt_task_draft(
                 id,
                 "goal",
                 [selection, {:file, "bad", "bad", ""}],
                 dir,
                 opts
               )

      assert {:ok, 0, nil} = SessionStore.read_presentation(id, dir, opts)
      assert {:ok, 0} = ArtifactStore.cleanup_unreferenced(store)

      refused = [fault_injector: %{before_session_snapshot_rename: {:error, :refused}}] ++ opts

      assert {:error, :refused} =
               SessionStore.adopt_task_draft(id, "goal", [selection, file], dir, refused)

      assert {:ok, 0, nil} = SessionStore.read_presentation(id, dir, opts)
      assert {:ok, 2} = ArtifactStore.cleanup_unreferenced(store)

      assert {:ok, 1, shown} =
               SessionStore.adopt_task_draft(id, "goal", [selection, file], dir, opts)

      assert {:error, {:stale_draft_revision, 1}} =
               SessionStore.adopt_task_draft(id, "other goal", [file], dir, opts)

      assert {:ok, 1, %DraftSnapshot{text: "goal", attachments: [first, second]}} =
               SessionStore.read_presentation(id, dir, opts)

      assert {:ok, 1, [{^first, "unsaved text"}, {^second, "second snapshot"}]} =
               SessionStore.resolve_draft_attachments(id, shown, dir, opts)
    end

    test "selection capture rejects stale writes and keeps exact bytes after interrupted publication",
         %{tmp_dir: dir, artifact_runtime: runtime} do
      id = "selection-draft"
      opts = [artifact_runtime: runtime]
      {:ok, store} = ArtifactStores.ensure_record(id, runtime)
      draft = draft_snapshot("Already typed")
      text = "selected 日本語\n"
      selection = {:selection, "note.ex", "note.ex selection", text}

      assert {:ok, 1} = SessionStore.save_presentation(id, 0, draft, dir, opts)

      assert {:error, {:stale_draft_revision, 1}} =
               SessionStore.attach_text(id, 0, draft, selection, dir, opts)

      refused = [fault_injector: %{before_session_snapshot_rename: {:error, :refused}}] ++ opts

      assert {:error, :refused} =
               SessionStore.attach_text(id, 1, draft, selection, dir, refused)

      assert {:ok, 1, ^draft} = SessionStore.read_presentation(id, dir, opts)
      assert {:ok, 1} = ArtifactStore.cleanup_unreferenced(store)

      uncertain = [fault_injector: %{after_session_snapshot_rename: {:error, :uncertain}}] ++ opts

      assert {:ok, 2, attachment} =
               SessionStore.attach_text(id, 1, draft, selection, dir, uncertain)

      assert {:ok, 0} = ArtifactStore.cleanup_unreferenced(store)

      assert {:ok, 2, %DraftSnapshot{text: "Already typed", attachments: [^attachment]}} =
               SessionStore.read_presentation(id, dir, opts)

      identity = DraftAttachment.identity(attachment)

      assert {:ok, ^attachment, ^text} =
               SessionStore.read_draft_attachment(id, identity, dir, opts)

      assert {:error, :attachment_not_in_draft} =
               SessionStore.read_draft_attachment("other-record", identity, dir, opts)

      assert {:ok, 3} = SessionStore.save_attachment_removal(id, 2, draft, dir, uncertain)
      assert {:ok, 3, ^draft} = SessionStore.read_presentation(id, dir, opts)

      assert {:error, {:stale_draft_revision, 3}} =
               SessionStore.attach_text(id, 2, draft, selection, dir, opts)

      assert {:error, :attachment_not_in_draft} =
               SessionStore.read_draft_attachment(id, identity, dir, opts)

      assert {:ok, 1} = ArtifactStore.cleanup_unreferenced(store)
      assert {:error, :enoent} = SessionStore.load(id, dir, opts)
    end

    test "attach_texts commits multiple text snapshots atomically and rolls back on refused write or invalid entry",
         %{tmp_dir: dir} do
      runtime = start_artifact_runtime(dir)
      id = "batch-text-snapshots"
      opts = [artifact_runtime: runtime]
      {:ok, store} = ArtifactStores.ensure_record(id, runtime)
      draft = draft_snapshot("Draft text")
      first = {:file, Path.join(dir, "a.md"), "a.md", "alpha\n"}
      second = {:file, Path.join(dir, "b.md"), "b.md", "beta\n"}

      assert {:ok, 1} = SessionStore.save_presentation(id, 0, draft, dir, opts)

      # Invalid entry rejects the entire batch before storing any artifact.
      invalid = {:file, Path.join(dir, "empty.md"), "empty.md", ""}

      assert {:error, :invalid_attachment_text} =
               SessionStore.attach_texts(id, 1, draft, [first, invalid], dir, opts)

      assert {:ok, 1, ^draft} = SessionStore.read_presentation(id, dir, opts)

      # Refused rename releases all staged delivery pins.
      refused = [fault_injector: %{before_session_snapshot_rename: {:error, :refused}}] ++ opts

      assert {:error, :refused} =
               SessionStore.attach_texts(id, 1, draft, [first, second], dir, refused)

      assert {:ok, 1, ^draft} = SessionStore.read_presentation(id, dir, opts)
      assert {:ok, 2} = ArtifactStore.cleanup_unreferenced(store)

      # Valid batch commits atomically in one draft revision.
      assert {:ok, 2, {:texts, [att1, att2]}} =
               SessionStore.attach_texts(id, 1, draft, [first, second], dir, opts)

      assert {:ok, 0} = ArtifactStore.cleanup_unreferenced(store)

      assert {:ok, 2, %DraftSnapshot{text: "Draft text", attachments: [^att2, ^att1]}} =
               SessionStore.read_presentation(id, dir, opts)
    end

    test "image capture rolls back as a batch and resolves only marked images, including large captures",
         %{tmp_dir: dir, artifact_runtime: runtime} do
      id = "image-draft"
      opts = [artifact_runtime: runtime]
      {:ok, store} = ArtifactStores.ensure_record(id, runtime)
      draft = draft_snapshot("Here is the bug ")
      png = <<0x89, "PNG", 0x0D, 0x0A, 0x1A, 0x0A, "one">>
      jpeg = <<0xFF, 0xD8, 0xFF, "two">>

      first_image = %{
        object_id: 1,
        number: 1,
        name: "/Users/me/a.png",
        media_type: "image/png",
        bytes: png
      }

      second_image = %{
        object_id: 2,
        number: 2,
        name: "/Users/me/b.jpg",
        media_type: "image/jpeg",
        bytes: jpeg
      }

      refused = [fault_injector: %{before_session_snapshot_rename: {:error, :refused}}] ++ opts

      assert {:error, :refused} =
               SessionStore.attach_images(id, 0, draft, [first_image, second_image], dir, refused)

      assert {:ok, 0, nil} = SessionStore.read_presentation(id, dir, opts)
      assert {:ok, 2} = ArtifactStore.cleanup_unreferenced(store)

      large_png = png <> :binary.copy("a", 150_000)
      images = [%{first_image | bytes: large_png}, second_image]

      assert {:ok, 1, {:images, [{1, first}, {2, second}]}} =
               SessionStore.attach_images(id, 0, draft, images, dir, opts)

      assert %DraftImages.Image{number: 1, name: "/Users/me/a.png", media_type: "image/png"} =
               first

      assert first.byte_size == byte_size(large_png)
      assert {:ok, 0} = ArtifactStore.cleanup_unreferenced(store)

      assert {:ok, 1, %DraftSnapshot{images: table}} =
               SessionStore.read_presentation(id, dir, opts)

      assert DraftImages.fetch(table, 2) == {:ok, second}

      for {number, image, payload} <- [{1, first, large_png}, {2, second, jpeg}] do
        text = "see " <> DraftImages.marker(number) <> " and " <> DraftImages.marker(9)
        assert {:ok, live, bytes} = SessionStore.resolve_draft_images(id, text, dir, opts)
        assert live.images == %{number => image}
        assert bytes == %{number => payload}
      end
    end

    test "attached admission consumes the draft only once when directory sync is interrupted", %{
      tmp_dir: dir,
      artifact_runtime: runtime
    } do
      id = "selection-admission"
      opts = [artifact_runtime: runtime]
      draft = draft_snapshot("Explain this")
      selection = {:selection, "note.ex", "note.ex", "selected text"}

      assert {:ok, 1, attachment} =
               SessionStore.attach_text(id, 0, draft, selection, dir, opts)

      admission = sample_data(id)
      refused = [fault_injector: %{before_session_snapshot_rename: {:error, :disk_full}}] ++ opts
      assert {:error, :disk_full} = SessionStore.save_submitted_draft(admission, 1, dir, refused)

      assert {:ok, 1, %DraftSnapshot{attachments: [^attachment]}} =
               SessionStore.read_presentation(id, dir, opts)

      assert {:error, :enoent} = SessionStore.load(id, dir, opts)

      interrupted =
        [fault_injector: %{after_session_snapshot_rename: {:error, :interrupted}}] ++ opts

      assert :ok = SessionStore.save_submitted_draft(admission, 1, dir, interrupted)
      assert {:ok, 2, nil} = SessionStore.read_presentation(id, dir, opts)

      assert {:ok, %{messages: [_, {:user, "Hello, how are you?"} | _]}} =
               SessionStore.load(id, dir, opts)

      assert {:error, {:stale_draft_revision, 2}} =
               SessionStore.save_submitted_draft(admission, 1, dir, opts)
    end

    test "a plain first-task admission consumes only an existing exact saved revision", %{
      tmp_dir: dir
    } do
      id = "plain-first-task-admission"
      draft = draft_snapshot("Revised plain goal")
      data = sample_data(id)
      assert {:ok, 1} = SessionStore.save_presentation(id, 0, draft, dir)
      assert {:error, :draft_unavailable} = SessionStore.save_submitted_draft(data, 1, dir, [])

      assert {:error, {:stale_draft_revision, 1}} =
               SessionStore.save_submitted_draft(data, {:first_task, 0}, dir, [])

      refused = [fault_injector: %{before_session_snapshot_rename: {:error, :disk_full}}]

      assert {:error, :disk_full} =
               SessionStore.save_submitted_draft(data, {:first_task, 1}, dir, refused)

      assert {:ok, 1, ^draft} = SessionStore.read_presentation(id, dir)
      assert :ok = SessionStore.save_submitted_draft(data, {:first_task, 1}, dir, [])
      assert {:ok, 2, nil} = SessionStore.read_presentation(id, dir)

      assert {:error, {:stale_draft_revision, 2}} =
               SessionStore.save_submitted_draft(data, {:first_task, 1}, dir, [])

      assert {:error, :draft_unavailable} =
               SessionStore.save_submitted_draft(data, {:first_task, 2}, dir, [])
    end

    test "queue admission transfers the captured artifact from the exact consumed draft", %{
      tmp_dir: dir,
      artifact_runtime: runtime
    } do
      id = "queue-attachment-admission"
      opts = [artifact_runtime: runtime]
      prior = draft_snapshot("Explain this")
      selected_text = "original captured text"

      assert {:ok, 1, {:selection, _, _, _, {:snapshot, _ref}} = attachment} =
               SessionStore.attach_text(
                 id,
                 0,
                 prior,
                 {:selection, "note.ex", "note.ex", selected_text},
                 dir,
                 opts
               )

      content = [ReqLLM.Message.ContentPart.text(selected_text)]

      inputs =
        {2, [{1, 1, content, [attachment], prior.text}], [],
         [{1, "queue-submission-token01", :steering, 2}]}

      candidate = Map.put(sample_data(id), :pending_inputs, inputs)

      refused = [
        {:fault_injector, %{before_session_snapshot_rename: {:error, :disk_full}}} | opts
      ]

      assert {:error, :disk_full} = SessionStore.save_queued_draft(candidate, 1, dir, refused)

      assert {:ok, 1, %DraftSnapshot{attachments: [^attachment]}} =
               SessionStore.read_presentation(id, dir, opts)

      assert :ok = SessionStore.save_queued_draft(candidate, 1, dir, opts)
      assert {:ok, 2, nil} = SessionStore.read_presentation(id, dir, opts)
      assert {:ok, %{pending_inputs: ^inputs}} = SessionStore.load(id, dir, opts)
      assert {:ok, store} = ArtifactStores.ensure_record(id, runtime)
      assert {:ok, ^selected_text} = DraftAttachment.read_text(store, attachment)
    end

    test "draft-only records do not impersonate a conversation and survive its first save", %{
      tmp_dir: dir
    } do
      data = sample_data("draft-before-first-turn")
      draft = draft_snapshot("Unsent")

      assert {:ok, 0, nil} = SessionStore.read_presentation(data.id, dir)
      assert {:ok, 1} = SessionStore.save_presentation(data.id, 0, draft, dir)
      assert {:error, :enoent} = SessionStore.load(data.id, dir)
      assert SessionStore.list(dir) == []
      assert {:ok, :draft_only} = SessionStore.load_recoverable(data.id, dir)
      record_id = data.id
      assert [{:draft_only, ^record_id, timestamp}] = SessionStore.list_recoverable(dir)
      assert {:ok, _time, 0} = DateTime.from_iso8601(timestamp)

      assert :ok = SessionStore.save(data, dir)
      assert {:ok, 1, ^draft} = SessionStore.read_presentation(data.id, dir)
      assert {:ok, saved} = SessionStore.load(data.id, dir)
      assert saved.messages == data.messages
      assert saved.message_ids == data.message_ids
      assert saved.provider_id == nil
      assert %{"version" => 7, "conversation" => conversation} = read_saved_record(dir, record_id)
      refute Map.has_key?(conversation, "jobs")
      assert [{:conversation, %{id: ^record_id}}] = SessionStore.list_recoverable(dir)
    end

    test "a conversation never prompted is not listed unless it holds a draft, and stays on disk",
         %{
           tmp_dir: dir
         } do
      prompted = sample_data("prompted")
      empty = never_prompted("never-prompted")
      drafted = never_prompted("never-prompted-draft")

      for data <- [prompted, empty, drafted], do: assert(:ok = SessionStore.save(data, dir))

      assert {:ok, 1} =
               SessionStore.save_presentation(drafted.id, 0, draft_snapshot("Unsent"), dir)

      listed = for {:conversation, %{id: id}} <- SessionStore.list_recoverable(dir), do: id
      assert Enum.sort(listed) == ["never-prompted-draft", "prompted"]

      # Left out of the list, never deleted.
      assert {:ok, _record} = SessionStore.load("never-prompted", dir)
    end

    test "conversation and draft writes preserve each other and reject conflicting retries", %{
      tmp_dir: dir
    } do
      data = sample_data("conversation-first")
      draft = draft_snapshot("Recovered\n界")
      replacement = draft_snapshot("Do not overwrite")

      assert :ok = SessionStore.save(data, dir)
      assert {:ok, 1} = SessionStore.save_presentation(data.id, 0, draft, dir)
      assert {:ok, 1} = SessionStore.save_presentation(data.id, 0, draft, dir)

      assert {:error, {:stale_draft_revision, 1}} =
               SessionStore.save_presentation(data.id, 0, replacement, dir)

      assert {:ok, saved} = SessionStore.load(data.id, dir)
      assert saved.messages == data.messages
      assert saved.pinned_ids == data.pinned_ids

      assert {:ok, 2} = SessionStore.save_presentation(data.id, 1, nil, dir)
      assert {:ok, 2, nil} = SessionStore.read_presentation(data.id, dir)
      assert {:ok, ^saved} = SessionStore.load(data.id, dir)
    end

    test "adding a draft to an older conversation preserves its on-disk payload", %{tmp_dir: dir} do
      id = "existing-version-five"
      path = fixture_path(dir, id)

      legacy =
        Map.merge(version_six_record(id), %{"version" => 5, "remote_token" => "existing-token"})

      File.write!(path, JSON.encode!(legacy))

      assert {:ok, loaded} = SessionStore.load(id, dir)
      assert {:ok, 0, nil} = SessionStore.read_presentation(id, dir)

      draft = %DraftSnapshot{
        text: "Draft\n界",
        cursor: {1, 3},
        paste_blocks: [{"First\nSecond", true}],
        attachments: [{:file, "src/a.ex", "A", "observed-revision", :live}]
      }

      assert {:ok, 1} = SessionStore.save_presentation(id, 0, draft, dir)
      assert {:ok, ^loaded} = SessionStore.load(id, dir)
      assert {:ok, 1, ^draft} = SessionStore.read_presentation(id, dir)
      assert %{"conversation" => ^legacy} = path |> File.read!() |> JSON.decode!()

      assert {:ok, "existing-token"} = SessionStore.establish_remote_token(id, "candidate", dir)
    end

    test "automatic pruning keeps old records with drafts until the draft is cleared", %{
      tmp_dir: dir
    } do
      data = %{sample_data("old-unsent") | timestamp: "2025-01-01T00:00:00Z"}
      draft = draft_snapshot("Keep this unsent draft")
      assert :ok = SessionStore.save(data, dir)
      assert {:ok, 1} = SessionStore.save_presentation(data.id, 0, draft, dir)
      assert SessionStore.prune(30, dir) == 0
      assert {:ok, 1, ^draft} = SessionStore.read_presentation(data.id, dir)
      assert {:ok, 2} = SessionStore.save_presentation(data.id, 1, nil, dir)
      assert SessionStore.prune(30, dir) == 1
      assert {:error, :enoent} = SessionStore.load(data.id, dir)
    end

    test "an unsupported draft version cannot be silently discarded by either writer", %{
      tmp_dir: dir
    } do
      data = sample_data("future-draft")
      path = fixture_path(dir, data.id)
      draft = draft_snapshot("First")
      valid = version_seven_record(data.id, draft)
      File.write!(path, JSON.encode!(valid))
      assert {:ok, 1, ^draft} = SessionStore.read_presentation(data.id, dir)

      future = valid |> put_in(["presentation", "draft", "version"], 999) |> JSON.encode!()
      File.write!(path, future)

      assert {:error, {:unknown_draft_version, 999}} =
               SessionStore.read_presentation(data.id, dir)

      assert {:error, {:unknown_draft_version, 999}} = SessionStore.save(data, dir)

      assert {:error, {:unknown_draft_version, 999}} =
               SessionStore.save_presentation(data.id, 1, draft_snapshot("Replacement"), dir)

      assert File.read!(path) == future
    end

    test "a draft outside the envelope cannot become a read or pin authority", %{
      tmp_dir: dir,
      artifact_runtime: runtime
    } do
      id = "misplaced-draft"
      opts = [artifact_runtime: runtime]
      {:ok, store} = ArtifactStores.ensure_record(id, runtime)
      {sent, sent_delivery} = store_output(store, "sent", "committed", "text/plain")
      {unsent, unsent_delivery} = store_output(store, "unsent", "not committed", "text/plain")
      data = data_with_output(id, sent, Continuation.new())
      assert :ok = SessionStore.save(data, dir, opts)
      assert :ok = ArtifactStore.release(store, sent_delivery)

      draft = captured_draft(unsent.reference)
      {:ok, draft_payload} = DraftSnapshot.encode(draft)
      path = Path.join(SessionStore.sessions_dir(dir), "#{id}.json")
      %{"version" => 6} = conversation = path |> File.read!() |> JSON.decode!()

      corrupt =
        JSON.encode!(
          Map.put(conversation, "presentation", %{"revision" => 1, "draft" => draft_payload})
        )

      File.write!(path, corrupt)

      assert {:error, :invalid_draft_snapshot} = SessionStore.read_presentation(id, dir, opts)
      assert {:error, :invalid_draft_snapshot} = SessionStore.save(data, dir, opts)

      assert {:error, :invalid_draft_snapshot} =
               SessionStore.save_presentation(id, 0, draft, dir, opts)

      assert File.read!(path) == corrupt

      assert :ok = ArtifactStore.release(store, unsent_delivery)
      assert {:ok, 1} = ArtifactStore.cleanup_unreferenced(store)

      assert {:ok, %{bytes: "committed"}} =
               ArtifactStore.fetch(store, sent.reference, sent.selection)

      assert {:error, :expired} = ArtifactStore.fetch(store, unsent.reference, unsent.selection)
    end

    test "an envelope cannot hide invalid nested conversation authority", %{tmp_dir: dir} do
      data = sample_data("nested-conversation-authority")
      draft = draft_snapshot("Keep this draft")
      path = fixture_path(dir, data.id)
      valid = version_seven_record(data.id, draft)
      File.write!(path, JSON.encode!(valid))
      assert {:ok, %{id: id}} = SessionStore.load_recoverable(data.id, dir)
      assert id == data.id
      assert {:ok, 1, ^draft} = SessionStore.read_presentation(data.id, dir)

      bad_generation =
        put_in(valid, ["conversation", "artifact_generation"], String.duplicate("0", 64))

      misplaced_draft = put_in(valid, ["conversation", "presentation"], valid["presentation"])

      for {record, reason} <- [
            {bad_generation, :invalid_session_record},
            {misplaced_draft, :invalid_draft_snapshot}
          ] do
        corrupt = JSON.encode!(record)
        File.write!(path, corrupt)

        assert {:error, ^reason} = SessionStore.load_recoverable(data.id, dir)
        assert {:error, ^reason} = SessionStore.read_presentation(data.id, dir)
        assert {:error, ^reason} = SessionStore.save_presentation(data.id, 1, draft, dir)
        assert {:error, ^reason} = SessionStore.save_submitted_draft(data, 1, dir, [])
        assert File.read!(path) == corrupt
      end
    end

    test "invalid UTF-8 coordinates and oversized pasted drafts cannot replace durable text", %{
      tmp_dir: dir
    } do
      id = "draft-boundaries"
      original = draft_snapshot("Unsent")
      assert {:ok, 1} = SessionStore.save_presentation(id, 0, original, dir)

      bad_cursor = %DraftSnapshot{draft_snapshot("界") | cursor: {0, 1}}

      assert {:error, :invalid_draft_snapshot} =
               SessionStore.save_presentation(id, 1, bad_cursor, dir)

      too_large = %DraftSnapshot{
        original
        | paste_blocks: [{String.duplicate("x", 1_048_576), false}]
      }

      assert {:error, :draft_too_large} = SessionStore.save_presentation(id, 1, too_large, dir)
      assert {:ok, 1, ^original} = SessionStore.read_presentation(id, dir)
    end

    test "a draft edit preserves distinct artifacts owned only by the checklist or job ledger",
         %{tmp_dir: dir, artifact_runtime: runtime} do
      id = "checklist-and-ledger-evidence"
      opts = [artifact_runtime: runtime]
      {:ok, store} = ArtifactStores.ensure_record(id, runtime)

      {evidence, evidence_delivery} =
        store_output(store, "check-result", "verified evidence", "text/plain")

      {job_output, job_delivery} = store_output(store, "job-output", "PASS\n", "text/plain")
      ledger = settled_ledger(job_output.reference)
      refute evidence.reference == job_output.reference

      tasks = [
        %{
          "id" => "check",
          "description" => "Record verified evidence",
          "status" => "done",
          "result_ref" => evidence.reference
        }
      ]

      assert {:ok, checklist} = MingaAgent.Checklist.replace(MingaAgent.Checklist.new(), 0, tasks)
      data = Map.merge(sample_data(id), %{checklist: checklist, job_ledger: ledger})

      assert :ok = SessionStore.save(data, dir, opts)
      assert :ok = ArtifactStore.release(store, evidence_delivery)
      assert :ok = ArtifactStore.release(store, job_delivery)
      assert {:ok, 0} = ArtifactStore.cleanup_unreferenced(store)

      assert {:ok, 1} =
               SessionStore.save_presentation(id, 0, draft_snapshot("Keep editing"), dir, opts)

      assert {:ok, 0} = ArtifactStore.cleanup_unreferenced(store)

      assert {:ok, %{bytes: "verified evidence"}} =
               ArtifactStore.fetch(store, evidence.reference, evidence.selection)

      assert {:ok, %{bytes: "PASS\n"}} =
               ArtifactStore.fetch(store, job_output.reference, job_output.selection)

      assert {:ok, %{checklist: restored, job_ledger: ^ledger}} = SessionStore.load(id, dir, opts)
      assert MingaAgent.Checklist.references(restored) == [evidence.reference]
    end

    test "draft and conversation pins reconcile together after uncertain draft rename", %{
      tmp_dir: dir,
      artifact_runtime: runtime
    } do
      id = "draft-pin-renamed"
      opts = [artifact_runtime: runtime]
      {:ok, store} = ArtifactStores.ensure_record(id, runtime)

      {conversation, conversation_delivery} =
        store_output(store, "conversation", "sent", "text/plain")

      {original, original_delivery} = store_output(store, "original", "unsent A", "text/plain")
      {candidate, candidate_delivery} = store_output(store, "candidate", "unsent B", "text/plain")
      data = data_with_output(id, conversation, Continuation.new())

      assert :ok = SessionStore.save(data, dir, opts)

      assert {:ok, 1} =
               SessionStore.save_presentation(
                 id,
                 0,
                 captured_draft(original.reference),
                 dir,
                 opts
               )

      assert :ok = ArtifactStore.release(store, conversation_delivery)
      assert :ok = ArtifactStore.release(store, original_delivery)

      draft = captured_draft(candidate.reference)

      post_rename =
        [fault_injector: %{after_session_snapshot_rename: {:error, :after_rename}}] ++ opts

      assert {:error, {:snapshot_commit_uncertain, :after_rename}} =
               SessionStore.save_presentation(id, 1, draft, dir, post_rename)

      assert :ok = ArtifactStore.release(store, candidate_delivery)
      assert {:ok, 0} = ArtifactStore.cleanup_unreferenced(store)
      assert {:ok, 2} = SessionStore.save_presentation(id, 1, draft, dir, opts)
      assert {:ok, 2, ^draft} = SessionStore.read_presentation(id, dir, opts)
      assert {:ok, 1} = ArtifactStore.cleanup_unreferenced(store)

      assert {:ok, %{bytes: "sent"}} =
               ArtifactStore.fetch(store, conversation.reference, conversation.selection)

      assert {:ok, %{bytes: "unsent B"}} =
               ArtifactStore.fetch(store, candidate.reference, candidate.selection)

      assert {:error, :expired} =
               ArtifactStore.fetch(store, original.reference, original.selection)
    end
  end

  defp draft_snapshot(text) do
    %DraftSnapshot{text: text, cursor: {0, 0}, paste_blocks: [], attachments: []}
  end

  defp captured_draft(reference) do
    %DraftSnapshot{
      text: "Retain selected text",
      cursor: {0, 0},
      paste_blocks: [],
      attachments: [
        {:selection, "src/demo.ex", "Current selection", reference.sha256, {:snapshot, reference}}
      ]
    }
  end

  # ── Save/Load round-trip ───────────────────────────────────────────────────

  test "v6 preserves terminal statuses, reasons, retained output, and message identity",
       %{tmp_dir: dir} do
    {:ok, range} = Range.new(:full, :bytes, 0, 5, 5)
    {:ok, output} = Output.new("bytes", :complete, range)
    {:ok, prefix} = Range.new(:captured_prefix, :bytes, 0, 7, :unknown)
    {:ok, incomplete} = Output.new("partial", {:incomplete, :interrupted}, prefix)

    operations = [
      &ToolCall.complete(&1, "bytes", output),
      &ToolCall.error(&1, "bytes", output),
      &ToolCall.error(&1, "partial [truncated]", incomplete),
      &ToolCall.deny(&1, "bytes", output),
      &ToolCall.cancel(&1, "bytes", output),
      &ToolCall.expire_approval(&1, "bytes", output),
      &ToolCall.refuse_without_folder(&1, "No working folder", nil, "inspect")
    ]

    calls =
      operations
      |> Enum.with_index(1)
      |> Enum.map(fn {operation, index} ->
        ToolCall.new("call-#{index}", "shell")
        |> operation.()
        |> ToolCall.set_collapsed(false)
      end)

    messages = Enum.map(calls, &{:tool_call, &1})

    data = %{
      sample_data("outcomes-v6")
      | messages: messages,
        message_ids: [1, 2, 3, 4, 5, 6, 7],
        pinned_ids: MapSet.new([3])
    }

    assert :ok = SessionStore.save(data, dir)
    assert {:ok, loaded} = SessionStore.load(data.id, dir)
    assert loaded.message_ids == data.message_ids
    assert loaded.pinned_ids == data.pinned_ids

    assert loaded.messages ==
             Enum.map(calls, &{:tool_call, %{&1 | started_at: nil, started_at_unix_ms: nil}})

    digest = Reference.digest("")
    assert %{"version" => 6, "artifact_generation" => ^digest} = read_saved_record(dir, data.id)
  end

  test "v5 keeps legacy error truth and retained-output and generation validation",
       %{tmp_dir: dir} do
    id = "legacy-v5"
    path = fixture_path(dir, id)

    messages =
      [
        legacy_tool_message("complete", "complete", "Tool rejected by user"),
        legacy_tool_message("error", "error", "Tool approval timed out"),
        legacy_tool_message("running", "running", "")
      ]
      |> Enum.map(&Map.put(&1, "output", nil))

    record =
      version_six_record(id)
      |> Map.merge(%{
        "version" => 5,
        "messages" => messages,
        "message_ids" => [1, 2, 3],
        "pinned_ids" => [2]
      })

    File.write!(path, JSON.encode!(record))
    assert {:ok, loaded} = SessionStore.load(id, dir)

    assert Enum.map(loaded.messages, fn {:tool_call, tool} ->
             {tool.status, tool.terminal_reason}
           end) ==
             [{:complete, nil}, {:error, nil}, {:running, nil}]

    assert loaded.message_ids == [1, 2, 3]
    assert loaded.pinned_ids == MapSet.new([2])

    for invalid <- [
          Map.delete(record, "artifact_generation"),
          Map.put(record, "artifact_generation", "not-a-digest"),
          Map.update!(record, "messages", fn [first | rest] ->
            [Map.delete(first, "output") | rest]
          end),
          Map.update!(record, "messages", fn [first | rest] ->
            [Map.put(first, "output", %{"broken" => true}) | rest]
          end)
        ] do
      File.write!(path, JSON.encode!(invalid))
      assert {:error, :invalid_session_record} = SessionStore.load(id, dir)
    end
  end

  test "v6 refuses missing outcomes and invalid reason combinations", %{tmp_dir: dir} do
    id = "invalid-outcomes-v6"
    path = fixture_path(dir, id)

    tool =
      legacy_tool_message("call", "complete", "ok")
      |> Map.merge(%{"output" => nil, "terminal_reason" => nil})

    record = Map.put(version_six_record(id), "messages", [tool])
    File.write!(path, JSON.encode!(record))
    assert {:ok, _} = SessionStore.load(id, dir)

    for update <- [
          &Map.delete(&1, "terminal_reason"),
          &Map.put(&1, "status", "unknown"),
          &Map.put(&1, "terminal_reason", "approval_timeout")
        ] do
      invalid =
        Map.update!(record, "messages", fn messages ->
          Enum.map(messages, fn
            %{"type" => "tool_call"} = tool -> update.(tool)
            other -> other
          end)
        end)

      File.write!(path, JSON.encode!(invalid))
      assert {:error, :invalid_session_record} = SessionStore.load(id, dir)
    end
  end

  test "saving v6 rejects a result without a canonical outcome", %{tmp_dir: dir} do
    result = Context.tool_result_message("shell", "call", "opaque legacy-looking text", %{})

    assert {:ok, continuation} = Continuation.seed_messages(Continuation.new(), [result], 1)
    data = %{sample_data("invalid-result") | continuation: continuation}
    assert {:error, :invalid_tool_outcome} = SessionStore.save(data, dir)
  end

  test "loads a v5 checkpoint using terminal display truth and persists the upgrade to v6",
       %{tmp_dir: dir} do
    {:ok, request, continuation} =
      Continuation.begin_request(Continuation.new(), "legacy-result-request", 1, "inspect")

    assistant =
      Context.assistant("", tool_calls: [ReqLLM.ToolCall.new("legacy-call", "shell", "{}")])

    {:ok, checkpoint_id, pending} =
      Continuation.checkpoint_tool_group(
        Minga.Test.SessionCase.admit_continuation_dispatch(continuation, request.request_id),
        request.request_id,
        request.messages ++ [assistant],
        [%{tool_call_id: "legacy-call", name: "shell", arguments: %{}}]
      )

    {:ok, admitted} =
      Continuation.admit_tool_effect(
        pending,
        request.request_id,
        checkpoint_id,
        "legacy-call",
        "shell",
        %{}
      )

    opaque = %{"provider-owned" => %{"blocks" => [1, "kept"]}}
    result = Context.tool_result_message("shell", "legacy-call", "Tool rejected by user", opaque)

    assert {:ok, legacy_continuation} =
             Continuation.complete_tool_effect(
               admitted,
               request.request_id,
               checkpoint_id,
               "legacy-call",
               result
             )

    id = "legacy-result-default"
    path = fixture_path(dir, id)

    tool =
      legacy_tool_message("legacy-call", "error", "preserved display text")
      |> Map.put("output", nil)

    record =
      version_six_record(id)
      |> Map.merge(%{
        "version" => 5,
        "messages" => [tool],
        "pinned_ids" => [1],
        "continuation" => ContinuationCodec.encode(legacy_continuation)
      })

    File.write!(path, JSON.encode!(record))
    assert {:ok, loaded} = SessionStore.load(id, dir)
    assert [%{status: {:completed, restored_result}}] = loaded.continuation.tool_checkpoint.calls
    assert restored_result.metadata.tool_outcome == :error
    assert restored_result.metadata.is_error
    assert restored_result.metadata["provider-owned"] == opaque["provider-owned"]
    assert Enum.map_join(restored_result.content, "", & &1.text) == "Tool rejected by user"

    assert [{:tool_call, %{status: :error, result: "preserved display text"}}] = loaded.messages
    assert loaded.message_ids == [1]
    assert loaded.pinned_ids == MapSet.new([1])

    assert :ok = SessionStore.save(loaded, dir)
    assert JSON.decode!(File.read!(path))["version"] == 6
    assert {:ok, upgraded} = SessionStore.load(id, dir)
    assert upgraded.continuation.tool_checkpoint == loaded.continuation.tool_checkpoint
    assert upgraded.messages == loaded.messages
    assert upgraded.message_ids == loaded.message_ids
    assert upgraded.pinned_ids == loaded.pinned_ids
  end

  describe "save and load round-trip" do
    test "round-trips a mixed transcript, its active request, and executable selection", %{
      tmp_dir: dir
    } do
      sample = sample_data()
      selection = model_selection()
      attachments = [%{filename: "chart.png", size_kb: 42}]

      assert {:ok, request, continuation} =
               Continuation.begin_request(sample.continuation, "request-in-flight", 20, [
                 ReqLLM.Context.user("Hello, how are you?")
               ])

      data =
        sample
        |> Map.merge(%{
          continuation: continuation,
          model_selection: selection,
          provider_id: "agy_acp",
          messages:
            sample.messages ++
              [
                {:user, "see image", attachments},
                {:user, "use :rand", attachments, :sent_now},
                {:thinking, "Untimed thought", true, nil},
                {:thinking, "Longest thought", true, 4_294_967_295}
              ],
          message_ids: [10, 20, 30, 40, 50, 60, 70, 80, 90, 100]
        })

      assert :ok = SessionStore.save(data, dir)
      assert {:ok, loaded} = SessionStore.load(data.id, dir)
      assert loaded.id == data.id
      assert loaded.model_name == "claude-sonnet-4"
      assert loaded.messages == data.messages
      assert loaded.usage == data.usage
      assert loaded.title == "Hello, how are you?"
      assert loaded.provider_name == "native"
      assert loaded.provider_id == "agy_acp"
      assert [%Branch{name: "branch-1"} = branch] = loaded.branches
      assert Branch.messages(branch) == [{:user, "branch prompt"}]
      assert Branch.entry_ids(branch) == [8]
      assert loaded.message_ids == data.message_ids
      assert loaded.pinned_ids == MapSet.new([20, 50])
      assert loaded.memory =~ "Use concise answers"
      assert loaded.stored_working_folder == nil
      assert loaded.continuation.active_request == request
      assert %ModelSelection.Stored{} = loaded.model_selection
      assert ModelSelection.id(loaded.model_selection) == ModelSelection.id(selection)

      record = read_saved_record(dir, data.id)
      refute Map.has_key?(record, "working_folder")
      assert record["version"] == 6

      assert record["model_selection"]["credential"] == %{
               "kind" => "api_key",
               "provider" => "test",
               "source" => "env"
             }

      refute Map.has_key?(record["model_selection"], "api_key")
      refute Map.has_key?(record["model_selection"], "access_token")

      [untimed, longest] = Enum.take(record["messages"], -2)
      refute Map.has_key?(untimed, "duration_ms")
      assert longest["duration_ms"] == 4_294_967_295

      path = Path.join(SessionStore.sessions_dir(dir), "#{data.id}.json")

      for invalid_ms <- [-5, 4_294_967_296] do
        invalid = put_in(record, ["messages", Access.at(-1), "duration_ms"], invalid_ms)
        File.write!(path, JSON.encode!(invalid))
        assert {:error, :invalid_session_record} = SessionStore.load(data.id, dir)
      end
    end

    test "a save keeps the sessions folder private, even after something opened it up",
         %{tmp_dir: dir} do
      data = sample_data("private-folder")
      sessions = SessionStore.sessions_dir(dir)

      assert :ok = SessionStore.save(data, dir)
      assert Bitwise.band(File.stat!(sessions).mode, 0o7777) == 0o700

      File.chmod!(sessions, 0o755)
      assert :ok = SessionStore.save(data, dir)
      assert Bitwise.band(File.stat!(sessions).mode, 0o7777) == 0o700
    end

    test "a conversation's exact working folder is written to its record and survives a resave",
         %{tmp_dir: dir} do
      data = Map.put(sample_data("loaded-then-saved"), :working_folder, {:folder, "/work/notes"})
      assert :ok = SessionStore.save(data, dir)

      stored = %{"kind" => "folder", "root" => "/work/notes"}
      path = Path.join(SessionStore.sessions_dir(dir), "#{data.id}.json")
      assert JSON.decode!(File.read!(path))["working_folder"] == stored
      assert {:ok, %{stored_working_folder: ^stored} = loaded} = SessionStore.load(data.id, dir)

      assert :ok = SessionStore.save(loaded, dir)
      assert {:ok, %{stored_working_folder: ^stored}} = SessionStore.load(data.id, dir)
    end

    test "restoring a real scratch record inside scratch_base_dir stays writable", %{tmp_dir: dir} do
      session_id = "session-store-scratch-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = MingaAgent.WorkingFolder.scratch(session_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      data = Map.put(sample_data(session_id), :working_folder, scratch)
      assert :ok = SessionStore.save(data, dir)
      assert {:ok, %{stored_working_folder: stored}} = SessionStore.load(session_id, dir)
      assert MingaAgent.WorkingFolder.restored(stored) == scratch
      refute MingaAgent.WorkingFolder.read_only?(MingaAgent.WorkingFolder.restored(stored))
    end

    test "missing or unreadable folder metadata does not prevent loading", %{tmp_dir: dir} do
      id = "saved-before-folders"
      path = fixture_path(dir, id)
      record = version_two_record(id)
      File.write!(path, JSON.encode!(record))
      assert {:ok, %{id: ^id, stored_working_folder: nil}} = SessionStore.load(id, dir)

      stored = ["not", "a", "folder"]
      current = Map.put(version_six_record(id), "working_folder", stored)
      File.write!(path, JSON.encode!(current))
      assert {:ok, %{id: ^id, stored_working_folder: ^stored}} = SessionStore.load(id, dir)
    end

    test "loads version two model strings as deterministic correction intent", %{tmp_dir: dir} do
      id = "version-two-selection"
      path = fixture_path(dir, id)
      record = version_two_record(id)
      File.write!(path, JSON.encode!(record))

      assert {:ok, loaded} = SessionStore.load(id, dir)
      assert loaded.provider_id == nil
      assert loaded.model_selection == nil

      assert loaded.selection_intent == %{
               "model" => record["model_name"],
               "provider" => record["provider_name"]
             }

      assert {:ok, "Older conversation"} =
               SessionStore.rename_conversation(id, "Older conversation", dir, [])

      renamed = path |> File.read!() |> JSON.decode!()
      assert Map.pop(renamed, "custom_title") == {"Older conversation", record}
      assert {:ok, %{title: "Older conversation"}} = SessionStore.load(id, dir)

      legacy = record |> Map.put("version", 1) |> JSON.encode!()
      File.write!(path, legacy)

      assert {:error, :no_saved_conversation} =
               SessionStore.rename_conversation(id, "New", dir, [])

      assert File.read!(path) == legacy
    end

    test "reads both older selection layouts and preserves selection when saving the current format",
         %{tmp_dir: dir} do
      resolve_opts = MingaAgent.Test.ModelSelectionFixture.resolver_opts()

      {:ok, selection} =
        MingaAgent.ModelResolver.resolve(
          MingaAgent.Test.ModelSelectionFixture.model_intent(),
          resolve_opts
        )

      encoded = ModelSelection.encode(selection)

      [_version_three, version_four] =
        for version <- [3, 4] do
          id = "model-version-#{version}"

          fixture =
            version_two_record(id)
            |> Map.put("version", version)
            |> Map.put("model_selection", encoded)

          File.write!(fixture_path(dir, id), JSON.encode!(fixture))

          assert {:ok, loaded} = SessionStore.load(id, dir)
          assert ModelSelection.encode(loaded.model_selection) == encoded
          loaded
        end

      assert {:ok, executable} =
               MingaAgent.ModelResolver.restore(version_four.model_selection, resolve_opts)

      assert :ok = SessionStore.save(%{version_four | model_selection: executable}, dir)
      assert %{"version" => 6} = read_saved_record(dir, version_four.id)
      assert {:ok, upgraded} = SessionStore.load(version_four.id, dir)
      assert ModelSelection.encode(upgraded.model_selection) == encoded
    end

    test "v2 retains readable notebook history and rejects unknown message types or statuses", %{
      tmp_dir: dir
    } do
      id = "old-notebook"
      path = fixture_path(dir, id)

      tool =
        legacy_tool_message(id, "complete", "Historical notes")
        |> Map.put("name", "notebook_read")

      record = %{version_two_record(id) | "messages" => [tool], "message_ids" => [41]}
      File.write!(path, JSON.encode!(record))

      assert {:ok,
              %{
                messages: [{:tool_call, %{name: "notebook_read", result: "Historical notes"}}],
                message_ids: [41]
              }} = SessionStore.load(id, dir)

      for {key, value} <- [{"type", "other"}, {"status", "other"}] do
        invalid = put_in(record, ["messages", Access.at(0), key], value)
        File.write!(path, JSON.encode!(invalid))

        assert SessionStore.load(id, dir) == {:error, :invalid_session_record},
               "accepted a notebook row with #{key} set to #{value}"
      end
    end

    test "rejects unknown legacy tool status instead of inventing a completion", %{tmp_dir: dir} do
      sessions_dir = SessionStore.sessions_dir(dir)
      File.mkdir_p!(sessions_dir)

      File.write!(
        Path.join(sessions_dir, "bad-atoms.json"),
        JSON.encode!(%{
          "id" => "bad-atoms",
          "timestamp" => "2026-01-01T00:00:00Z",
          "model_name" => "test-model",
          "messages" => [
            %{"type" => "system", "text" => "bad level", "level" => "surprise"},
            %{"type" => "tool_call", "id" => "tc", "name" => "read_file", "status" => "surprise"}
          ],
          "usage" => %{}
        })
      )

      assert {:error, :legacy_import_required} = SessionStore.load("bad-atoms", dir)
      assert {:error, :invalid_session_record} = SessionStore.load_legacy("bad-atoms", dir)
    end

    test "rejects malformed preview payloads defensively", %{tmp_dir: dir} do
      sessions_dir = SessionStore.sessions_dir(dir)
      File.mkdir_p!(sessions_dir)

      base_payload = %{
        "id" => "bad-preview",
        "timestamp" => "2026-01-01T00:00:00Z",
        "model_name" => "test-model",
        "messages" => [
          %{
            "type" => "tool_call",
            "id" => "tc",
            "name" => "shell",
            "args" => %{"command" => "mix test"},
            "status" => "complete",
            "result" => "ok",
            "is_error" => false,
            "collapsed" => true,
            "auto_approved_scope" => "session",
            "duration_ms" => 10,
            "preview" => %{"kind" => "shell", "summary" => "mix test", "lines" => ["$ mix test"]}
          }
        ],
        "usage" => %{}
      }

      File.write!(Path.join(sessions_dir, "bad-preview-kind.json"), JSON.encode!(base_payload))

      {:ok, loaded_kind} = SessionStore.load_legacy("bad-preview-kind", dir)

      [{:tool_call, tool_call_kind}] = loaded_kind.messages
      assert tool_call_kind.preview == nil

      bad_lines_payload =
        put_in(base_payload, ["messages", Access.at(0), "preview"], %{
          "kind" => "diff",
          "summary" => "lib/foo.ex",
          "lines" => ["-old", 123]
        })

      File.write!(
        Path.join(sessions_dir, "bad-preview-lines.json"),
        JSON.encode!(bad_lines_payload)
      )

      {:ok, loaded_lines} = SessionStore.load_legacy("bad-preview-lines", dir)

      [{:tool_call, tool_call_lines}] = loaded_lines.messages
      assert tool_call_lines.preview == nil
    end

    test "loads legacy branch snapshots that predate structural message IDs", %{tmp_dir: dir} do
      sessions_dir = SessionStore.sessions_dir(dir)
      File.mkdir_p!(sessions_dir)

      File.write!(
        Path.join(sessions_dir, "legacy-branch.json"),
        JSON.encode!(%{
          "id" => "legacy-branch",
          "timestamp" => "2026-01-01T00:00:00Z",
          "model_name" => "test-model",
          "messages" => [
            %{"type" => "user", "text" => "question"},
            %{"type" => "assistant", "text" => "answer"}
          ],
          "message_ids" => [1, 2],
          "pinned_ids" => [2],
          "branches" => [
            %{
              "name" => "old-shape",
              "messages" => [
                %{"type" => "user", "text" => "question"},
                %{"type" => "assistant", "text" => "answer"}
              ],
              "created_at" => "2026-01-01T00:00:00Z"
            }
          ],
          "usage" => %{}
        })
      )

      source = File.read!(Path.join(sessions_dir, "legacy-branch.json"))
      assert {:error, :legacy_import_required} = SessionStore.load("legacy-branch", dir)

      assert {:ok,
              %{branches: [branch], message_ids: [prompt_id, reply_id], pinned_ids: pinned_ids}} =
               SessionStore.load_legacy("legacy-branch", dir)

      assert File.read!(Path.join(sessions_dir, "legacy-branch.json")) == source

      assert Branch.messages(branch) == [{:user, "question"}, {:assistant, "answer"}]
      assert Branch.entry_ids(branch) == [prompt_id, reply_id]
      assert pinned_ids == MapSet.new([reply_id])
    end

    test "version-one records require explicit legacy import", %{tmp_dir: dir} do
      sessions_dir = SessionStore.sessions_dir(dir)
      File.mkdir_p!(sessions_dir)
      path = Path.join(sessions_dir, "version-one.json")

      File.write!(
        path,
        JSON.encode!(%{
          "id" => "version-one",
          "version" => 1,
          "timestamp" => "2026-01-01T00:00:00Z",
          "model_name" => "test-model",
          "messages" => [%{"type" => "user", "text" => "question"}],
          "usage" => %{}
        })
      )

      assert {:error, :legacy_import_required} = SessionStore.load("version-one", dir)
      assert {:ok, 0, nil} = SessionStore.read_presentation("version-one", dir)

      assert {:error, :legacy_import_required} =
               SessionStore.save_presentation("version-one", 0, draft_snapshot("Unsent"), dir)

      assert {:ok, imported} = SessionStore.load_legacy("version-one", dir)
      assert imported.continuation.provenance == :legacy_reconstructed
      assert {:ok, original} = JSON.decode(File.read!(path))
      assert original["version"] == 1

      assert [%{id: "version-one", continuation_kind: :legacy_import_required}] =
               SessionStore.list(dir)
    end

    test "legacy imports retain reconstructed provenance after being saved as version two", %{
      tmp_dir: dir
    } do
      sessions_dir = SessionStore.sessions_dir(dir)
      File.mkdir_p!(sessions_dir)

      File.write!(
        Path.join(sessions_dir, "legacy-provenance.json"),
        JSON.encode!(%{
          "id" => "legacy-provenance",
          "timestamp" => "2026-01-01T00:00:00Z",
          "model_name" => "test-model",
          "messages" => [%{"type" => "user", "text" => "question"}],
          "usage" => %{}
        })
      )

      assert {:ok, imported} = SessionStore.load_legacy("legacy-provenance", dir)
      assert imported.continuation.provenance == :legacy_reconstructed
      assert :ok = SessionStore.save(imported, dir)

      assert [%{id: "legacy-provenance", continuation_kind: :legacy_reconstructed}] =
               SessionStore.list(dir)
    end

    test "derives saved_outcome for interrupted jobs, blocked checklists, and historical turns",
         %{
           tmp_dir: dir
         } do
      sessions_dir = SessionStore.sessions_dir(dir)
      File.mkdir_p!(sessions_dir)
      now = DateTime.from_unix!(1_700_000_000)

      write_meta = fn id, extra ->
        base = %{
          "version" => 1,
          "id" => id,
          "timestamp" => "2026-01-01T00:00:00Z",
          "model_name" => "test-model",
          "messages" => [%{"type" => "user", "text" => "prompt"}],
          "usage" => %{}
        }

        File.write!(Path.join(sessions_dir, "#{id}.json"), JSON.encode!(Map.merge(base, extra)))
      end

      {:ok, running_job, running_ledger} =
        MingaAgent.Session.JobLedger.admit(
          MingaAgent.Session.JobLedger.new(),
          %{command: "mix test", cwd: ".", background?: true, timeout_secs: 60},
          1,
          now
        )

      assert running_job.status == :running

      write_meta.("hist-empty", %{"messages" => []})

      write_meta.("hist-unknown", %{})

      write_meta.("hist-blocked", %{
        "checklist" => %{
          "version" => 1,
          "revision" => 1,
          "items" => [
            %{
              "id" => "b1",
              "description" => "Fix blocker",
              "status" => "blocked",
              "note" => "env"
            }
          ]
        }
      })

      {:ok, blocked_checklist} =
        MingaAgent.Checklist.replace(MingaAgent.Checklist.new(), 0, [
          %{
            "id" => "b2",
            "description" => "Also blocked",
            "status" => "blocked",
            "note" => "env"
          }
        ])

      assert :ok =
               SessionStore.save(
                 %{
                   id: "hist-interrupted",
                   timestamp: "2026-01-01T00:00:00Z",
                   model_name: "test-model",
                   messages: [{:user, "prompt"}],
                   usage: MingaAgent.TurnUsage.new(),
                   continuation: MingaAgent.Session.Continuation.new(),
                   checklist: blocked_checklist,
                   job_ledger: running_ledger
                 },
                 dir
               )

      by_id = Map.new(SessionStore.list(dir), &{&1.id, &1})
      assert by_id["hist-empty"].saved_outcome == nil
      assert by_id["hist-unknown"].saved_outcome == :unknown
      assert by_id["hist-blocked"].saved_outcome == :blocked
      assert by_id["hist-interrupted"].saved_outcome == :interrupted
    end

    test "repairs invalid branch ID candidates without losing pins to known messages", %{
      tmp_dir: dir
    } do
      sessions_dir = SessionStore.sessions_dir(dir)
      File.mkdir_p!(sessions_dir)

      File.write!(
        Path.join(sessions_dir, "invalid-branch-ids.json"),
        JSON.encode!(%{
          "id" => "invalid-branch-ids",
          "timestamp" => "2026-01-01T00:00:00Z",
          "model_name" => "test-model",
          "messages" => [%{"type" => "user", "text" => "active"}],
          "message_ids" => [10],
          "pinned_ids" => [2, 10],
          "branches" => [
            %{
              "name" => "invalid-identities",
              "messages" => [
                %{"type" => "user", "text" => "one"},
                %{"type" => "assistant", "text" => "two"},
                %{"type" => "user", "text" => "three"}
              ],
              "message_ids" => [0, "bad", 2],
              "created_at" => "2026-01-01T00:00:00Z"
            }
          ],
          "usage" => %{}
        })
      )

      assert {:ok, %{branches: [branch], message_ids: [active_id], pinned_ids: pins}} =
               SessionStore.load_legacy("invalid-branch-ids", dir)

      assert [first, second, pinned_id] = Branch.entry_ids(branch)
      assert MapSet.size(MapSet.new([active_id, first, second, pinned_id])) == 4
      assert pins == MapSet.new([active_id, pinned_id])
      assert Branch.messages(branch) == [{:user, "one"}, {:assistant, "two"}, {:user, "three"}]
    end

    test "rejects unknown session and continuation versions", %{tmp_dir: dir} do
      id = "future-version"
      path = fixture_path(dir, id)
      record = version_six_record(id)

      File.write!(path, JSON.encode!(Map.put(record, "version", 99)))
      assert {:error, {:unknown_session_version, 99}} = SessionStore.load(id, dir)

      continuation = Map.put(record["continuation"], "version", 99)
      File.write!(path, JSON.encode!(%{record | "continuation" => continuation}))
      assert {:error, {:unknown_continuation_version, 99}} = SessionStore.load(id, dir)
    end

    test "requires the saved record envelope but preserves absent and null memory", %{
      tmp_dir: dir
    } do
      id = "record-envelope"
      path = fixture_path(dir, id)
      record = version_six_record(id)

      required = ~w(
        id timestamp last_message_at title model_name provider_name
        messages message_ids branches pinned_ids usage continuation
      )

      for key <- required do
        File.write!(path, JSON.encode!(Map.delete(record, key)))

        assert SessionStore.load(id, dir) == {:error, :invalid_session_record},
               "accepted a record without #{key}"
      end

      File.write!(path, JSON.encode!(%{record | "id" => "other-session"}))
      assert {:error, :invalid_session_record} = SessionStore.load(id, dir)

      File.write!(path, JSON.encode!(Map.delete(record, "memory")))
      assert {:ok, without_memory} = SessionStore.load(id, dir)
      assert Map.fetch(without_memory, :memory) == :error

      File.write!(path, JSON.encode!(Map.put(record, "memory", nil)))
      assert {:ok, with_null_memory} = SessionStore.load(id, dir)
      assert Map.fetch(with_null_memory, :memory) == {:ok, nil}
    end

    test "malformed transcript projections return errors from both load paths", %{tmp_dir: dir} do
      id = "malformed-record"
      path = fixture_path(dir, id)
      record = Map.put(version_six_record(id), "messages", [nil])

      File.write!(path, JSON.encode!(record))
      assert {:error, :invalid_session_record} = SessionStore.load(id, dir)

      File.write!(path, JSON.encode!(Map.put(record, "version", 1)))
      assert {:error, :invalid_session_record} = SessionStore.load_legacy(id, dir)
    end

    test "returns error for nonexistent session", %{tmp_dir: dir} do
      assert {:error, _} = SessionStore.load("nonexistent-id", dir)
    end

    test "returns error when the sessions directory cannot be created", %{tmp_dir: dir} do
      blocked_base = Path.join(dir, "not-a-directory")
      File.write!(blocked_base, "file blocks mkdir")

      assert {:error, _reason} = SessionStore.save(sample_data("blocked"), blocked_base)
    end
  end

  describe "remote token identity" do
    test "the first identity stays private and outside the transcript across saves", %{
      tmp_dir: dir
    } do
      data = sample_data("separate-identity")

      assert {:ok, "stable-token"} =
               SessionStore.establish_remote_token(data.id, "stable-token", dir)

      assert :ok = SessionStore.save(data, dir)

      assert {:ok, "stable-token"} =
               SessionStore.establish_remote_token(data.id, "replacement-token", dir)

      assert {:ok, transcript} = SessionStore.load(data.id, dir)
      refute Map.has_key?(transcript, :remote_token)

      sessions_dir = SessionStore.sessions_dir(dir)
      session_path = Path.join(sessions_dir, "#{data.id}.json")
      token_dir = Path.join(sessions_dir, ".remote_tokens")
      token_path = Path.join(token_dir, "#{data.id}.json")

      refute File.read!(session_path) =~ "remote_token"

      for path <- [sessions_dir, session_path, token_dir, token_path] do
        assert private_mode?(File.stat!(path).mode, 0o077)
      end
    end

    test "migrates identity from a legacy transcript", %{tmp_dir: dir} do
      data = sample_data("legacy-identity")
      path = fixture_path(dir, data.id)
      payload = data.id |> version_six_record() |> Map.put("remote_token", "legacy-token")
      File.write!(path, JSON.encode!(payload))

      assert {:ok, "legacy-token"} =
               SessionStore.establish_remote_token(data.id, "candidate-token", dir)

      assert :ok = SessionStore.save(data, dir)
      refute File.read!(path) =~ "remote_token"

      assert {:ok, "legacy-token"} =
               SessionStore.establish_remote_token(data.id, "replacement-token", dir)
    end

    test "concurrent transcript and identity writes preserve both owners", %{tmp_dir: dir} do
      data = sample_data("concurrent-identity")
      parent = self()

      transcript_task =
        Task.async(fn ->
          send(parent, {:writer_ready, self()})
          receive do: (:write -> SessionStore.save(data, dir))
        end)

      token_task =
        Task.async(fn ->
          send(parent, {:writer_ready, self()})

          receive do
            :write ->
              SessionStore.establish_remote_token(data.id, "concurrent-token", dir)
          end
        end)

      writer_pids =
        for _ <- 1..2 do
          assert_receive {:writer_ready, pid}
          pid
        end

      Enum.each(writer_pids, &send(&1, :write))
      assert :ok = Task.await(transcript_task, wait_timeout())
      assert {:ok, "concurrent-token"} = Task.await(token_task, wait_timeout())

      assert {:ok, transcript} = SessionStore.load(data.id, dir)
      assert transcript.messages == data.messages
      refute Map.has_key?(transcript, :remote_token)

      assert {:ok, "concurrent-token"} =
               SessionStore.establish_remote_token(data.id, "replacement-token", dir)
    end

    test "failed transcript writes leave durable identity unchanged", %{tmp_dir: dir} do
      data = sample_data("failed-transcript")

      assert {:ok, "surviving-token"} =
               SessionStore.establish_remote_token(data.id, "surviving-token", dir)

      transcript_path = Path.join(SessionStore.sessions_dir(dir), "#{data.id}.json")
      File.mkdir_p!(transcript_path)

      assert {:error, _reason} = SessionStore.save(data, dir)

      assert {:ok, "surviving-token"} =
               SessionStore.establish_remote_token(data.id, "replacement-token", dir)
    end
  end

  # ── List ────────────────────────────────────────────────────────────────────

  describe "list/1" do
    test "returns empty list when no sessions exist", %{tmp_dir: dir} do
      # Sessions dir may not exist yet
      sessions = SessionStore.list(dir)
      # Should not crash, returns a list
      assert is_list(sessions)
    end

    test "lists saved conversations newest first with the metadata shown in the picker", %{
      tmp_dir: dir
    } do
      newest_activity = "2026-01-03T00:00:00Z"

      for {id, activity} <- [
            {"old", "2026-01-01T00:00:00Z"},
            {"new", newest_activity},
            {"middle", "2026-01-02T00:00:00Z"}
          ] do
        record =
          Map.merge(version_six_record(id), %{
            "last_message_at" => activity,
            "title" => "Hello, how are you?",
            "model_name" => "claude-sonnet-4",
            "messages" => [
              %{"type" => "system", "text" => "Session started", "level" => "info"},
              %{"type" => "user", "text" => "Hello, how are you?"},
              %{"type" => "assistant", "text" => "I'm doing great!"}
            ],
            "message_ids" => [10, 20, 30]
          })

        File.write!(fixture_path(dir, id), JSON.encode!(record))
      end

      assert [%{id: "new"} = newest, %{id: "middle"}, %{id: "old"}] = SessionStore.list(dir)
      assert newest.preview =~ "Hello"
      assert newest.model_name == "claude-sonnet-4"
      assert newest.title == "Hello, how are you?"
      assert newest.last_message_at == newest_activity
      assert newest.turn_count == 1
      assert newest.recent_messages =~ "doing great"
    end
  end

  describe "retained snapshot durability" do
    test "checkpoint argument captures remain pinned after delivery ends and the store restarts",
         %{tmp_dir: dir, artifact_runtime: runtime} do
      id = "nested-checkpoint-output"
      {:ok, store} = ArtifactStores.ensure_record(id, runtime)

      {output, delivery} =
        store_output(store, "nested", "checkpoint argument bytes", "text/plain")

      {:ok, request, continuation} =
        Continuation.begin_request(Continuation.new(), "nested-request", 1, "inspect")

      assistant = %ReqLLM.Message{
        role: :assistant,
        content: [],
        metadata: %{},
        tool_calls: [ReqLLM.ToolCall.new("nested-call", "inspect", "{}")]
      }

      {:ok, _checkpoint, continuation} =
        Continuation.checkpoint_tool_group(
          Minga.Test.SessionCase.admit_continuation_dispatch(continuation, request.request_id),
          request.request_id,
          request.messages ++ [assistant],
          [%{tool_call_id: "nested-call", name: "inspect", arguments: %{"captures" => [output]}}]
        )

      data = %{
        sample_data(id)
        | continuation: continuation,
          messages: [{:user, "inspect"}],
          message_ids: [1],
          pinned_ids: MapSet.new()
      }

      config_dir = Path.join(dir, "config")
      assert :ok = SessionStore.save(data, config_dir, artifact_runtime: runtime)
      assert :ok = ArtifactStore.release(store, delivery)
      assert {:ok, 0} = ArtifactStore.cleanup_unreferenced(store)
      assert :ok = DynamicSupervisor.terminate_child(runtime.store_supervisor, store)
      assert {:ok, loaded} = SessionStore.load(id, config_dir, artifact_runtime: runtime)
      assert loaded.continuation == continuation
      {:ok, reopened} = ArtifactStores.ensure_record(id, runtime)

      assert {:ok, %{bytes: "checkpoint argument bytes"}} =
               ArtifactStore.fetch(reopened, output.reference, output.selection)

      path = Path.join(SessionStore.sessions_dir(config_dir), "#{id}.json")
      current = path |> File.read!() |> JSON.decode!()
      legacy = current |> Map.put("version", 3) |> Map.delete("artifact_generation")
      File.write!(path, JSON.encode!(legacy))

      assert {:error, :invalid_session_record} =
               SessionStore.load(id, config_dir, artifact_runtime: runtime)
    end

    test "version three rejects hybrid model and retained schemas without replacing durable authority",
         %{tmp_dir: dir, artifact_runtime: runtime} do
      id = "hybrid-version-three"
      config_dir = Path.join(dir, "config")

      data = %{
        sample_data(id)
        | messages: [{:user, "hello"}],
          message_ids: [1],
          pinned_ids: MapSet.new()
      }

      path = fixture_path(config_dir, id)
      malformed = id |> version_six_record() |> Map.put("version", 3) |> JSON.encode!()
      File.write!(path, malformed)

      assert {:error, :invalid_session_record} =
               SessionStore.load(id, config_dir, artifact_runtime: runtime)

      assert {:error, _reason} = SessionStore.save(data, config_dir, artifact_runtime: runtime)
      assert File.read!(path) == malformed
    end

    test "generationless model snapshots reject output keys in transcripts and branches", %{
      tmp_dir: dir,
      artifact_runtime: runtime
    } do
      id = "model-output-key"
      config_dir = Path.join(dir, "config")
      {:ok, range} = Range.new(:full, :bytes, 0, 6, 6)
      {:ok, inline} = Output.new("inline", :complete, range)
      data = data_with_output(id, inline, Continuation.new())
      path = fixture_path(config_dir, id)
      call = legacy_tool_message("test-call", "complete", "inline")
      encoded_output = MingaAgent.Tool.Output.Codec.encode(inline)

      base =
        id
        |> version_six_record()
        |> Map.delete("artifact_generation")
        |> Map.put("messages", [call])

      for version <- [3, 4] do
        File.write!(path, base |> Map.put("version", version) |> JSON.encode!())
        assert {:ok, _loaded} = SessionStore.load(id, config_dir, artifact_runtime: runtime)
      end

      for version <- [3, 4],
          output <- [nil, encoded_output],
          location <- [:transcript, :branch] do
        message = Map.put(call, "output", output)

        invalid =
          case location do
            :transcript ->
              Map.put(base, "messages", [message])

            :branch ->
              Map.put(base, "branches", [
                %{"name" => "saved", "created_at" => data.timestamp, "messages" => [message]}
              ])
          end

        malformed = invalid |> Map.put("version", version) |> JSON.encode!()
        File.write!(path, malformed)

        assert {:error, :invalid_session_record} =
                 SessionStore.load(id, config_dir, artifact_runtime: runtime)

        assert {:error, _reason} = SessionStore.save(data, config_dir, artifact_runtime: runtime)
        assert File.read!(path) == malformed
      end
    end

    test "version three retained output preserves original bytes when upgraded to the combined format",
         %{tmp_dir: dir, artifact_runtime: runtime} do
      id = "retained-version-three"
      {:ok, store} = ArtifactStores.ensure_record(id, runtime)

      {output, delivery} =
        store_output(store, "legacy-retained", "original version-three bytes", "text/plain")

      data = data_with_output(id, output, Continuation.new())
      config_dir = Path.join(dir, "config")
      assert :ok = SessionStore.save(data, config_dir, artifact_runtime: runtime)
      assert :ok = ArtifactStore.release(store, delivery)
      path = Path.join(SessionStore.sessions_dir(config_dir), "#{id}.json")

      legacy =
        path
        |> File.read!()
        |> JSON.decode!()
        |> Map.put("version", 3)
        |> Map.delete("model_selection")
        |> Map.delete("selection_intent")

      File.write!(path, JSON.encode!(legacy))
      assert :ok = DynamicSupervisor.terminate_child(runtime.store_supervisor, store)

      assert {:ok, loaded} = SessionStore.load(id, config_dir, artifact_runtime: runtime)
      assert loaded.model_selection == nil

      assert loaded.selection_intent == %{
               "model" => data.model_name,
               "provider" => data.provider_name
             }

      assert :ok = SessionStore.save(loaded, config_dir, artifact_runtime: runtime)
      {:ok, reopened} = ArtifactStores.ensure_record(id, runtime)
      [{:tool_call, call}] = loaded.messages

      assert {:ok, %{bytes: "original version-three bytes"}} =
               ArtifactStore.fetch(reopened, call.output.reference, call.output.selection)
    end

    test "pins transcript, inactive branch, and checkpoint refs across store restart", %{
      tmp_dir: dir,
      artifact_runtime: runtime
    } do
      session_id = "retained-restart"
      {:ok, store} = ArtifactStores.ensure_record(session_id, runtime)

      {transcript_output, transcript_delivery} =
        store_output(store, "transcript", "transcript exact bytes", "text/plain")

      {branch_output, branch_delivery} =
        store_output(store, "branch", "image exact bytes", "image/png")

      {checkpoint_output, checkpoint_delivery} =
        store_output(store, "checkpoint", "checkpoint exact bytes", "text/plain")

      continuation = continuation_with_outputs(branch_output, checkpoint_output)
      data = data_with_output(session_id, transcript_output, continuation)
      config_dir = Path.join(dir, "config")

      assert :ok = SessionStore.save(data, config_dir, artifact_runtime: runtime)

      for delivery <- [transcript_delivery, branch_delivery, checkpoint_delivery] do
        assert :ok = ArtifactStore.release(store, delivery)
      end

      assert {:ok, 0} = ArtifactStore.cleanup_unreferenced(store)

      path = Path.join(SessionStore.sessions_dir(config_dir), "#{session_id}.json")
      snapshot = File.read!(path)
      refute snapshot =~ "transcript exact bytes"
      refute snapshot =~ "image exact bytes"
      refute snapshot =~ "checkpoint exact bytes"

      assert :ok = DynamicSupervisor.terminate_child(runtime.store_supervisor, store)
      assert {:ok, reopened} = ArtifactStores.ensure_record(session_id, runtime)

      assert {:ok, loaded} =
               SessionStore.load(session_id, config_dir, artifact_runtime: runtime)

      [{:tool_call, transcript_call}] = loaded.messages
      assert transcript_call.output == transcript_output
      assert loaded.continuation == continuation

      for {output, bytes} <- [
            {transcript_output, "transcript exact bytes"},
            {branch_output, "image exact bytes"},
            {checkpoint_output, "checkpoint exact bytes"}
          ] do
        assert {:ok, %{bytes: ^bytes}} =
                 ArtifactStore.fetch(reopened, output.reference, output.selection)
      end
    end

    test "definite publication failure releases its pin, but uncertain publication retains both until recovery",
         %{tmp_dir: dir, artifact_runtime: runtime} do
      id = "publication-recovery"
      opts = [artifact_runtime: runtime]
      config_dir = Path.join(dir, "config")
      {:ok, store} = ArtifactStores.ensure_record(id, runtime)
      {old, _delivery} = store_output(store, "old", "old bytes", "text/plain")

      assert :ok =
               SessionStore.save(data_with_output(id, old, Continuation.new()), config_dir, opts)

      path = Path.join(SessionStore.sessions_dir(config_dir), "#{id}.json")
      old_json = File.read!(path)
      {refused, refused_delivery} = store_output(store, "refused", "refused bytes", "text/plain")

      before_rename_failure = %{
        before_session_snapshot_rename: {:error, :injected_pre_rename_failure}
      }

      assert {:error, :injected_pre_rename_failure} =
               SessionStore.save(
                 data_with_output(id, refused, Continuation.new()),
                 config_dir,
                 Keyword.put(opts, :fault_injector, before_rename_failure)
               )

      assert File.read!(path) == old_json
      assert :ok = ArtifactStore.release(store, refused_delivery)
      assert {:ok, 1} = ArtifactStore.cleanup_unreferenced(store)
      assert {:error, :expired} = ArtifactStore.fetch(store, refused.reference, refused.selection)

      assert {:ok, %{bytes: "old bytes"}} =
               ArtifactStore.fetch(store, old.reference, old.selection)

      assert {:ok, %{messages: [{:tool_call, %ToolCall{output: ^old}}]}} =
               SessionStore.load(id, config_dir, opts)

      {committed, _delivery} = store_output(store, "committed", "committed bytes", "text/plain")

      assert :ok =
               SessionStore.save(
                 data_with_output(id, committed, Continuation.new()),
                 config_dir,
                 opts
               )

      assert {:ok, 1} = ArtifactStore.cleanup_unreferenced(store)
      assert {:error, :expired} = ArtifactStore.fetch(store, old.reference, old.selection)

      assert {:ok, %{messages: [{:tool_call, %ToolCall{output: ^committed}}]}} =
               SessionStore.load(id, config_dir, opts)

      {uncertain, uncertain_delivery} =
        store_output(store, "uncertain", "uncertain bytes", "text/plain")

      candidate = data_with_output(id, uncertain, Continuation.new())

      after_rename_failure = %{
        after_session_snapshot_rename: {:error, :injected_post_rename_failure}
      }

      assert {:error, {:snapshot_commit_uncertain, :injected_post_rename_failure}} =
               SessionStore.save(
                 candidate,
                 config_dir,
                 Keyword.put(opts, :fault_injector, after_rename_failure)
               )

      assert :ok = ArtifactStore.release(store, uncertain_delivery)
      assert {:ok, 0} = ArtifactStore.cleanup_unreferenced(store)

      recovery_failure = %{before_session_snapshot_recovery_sync: {:error, :recovery_sync_failed}}
      failing = Keyword.put(opts, :fault_injector, recovery_failure)
      assert {:error, :recovery_sync_failed} = SessionStore.load(id, config_dir, failing)
      assert {:error, :recovery_sync_failed} = SessionStore.save(candidate, config_dir, failing)
      assert {:ok, 0} = ArtifactStore.cleanup_unreferenced(store)

      assert {:ok, %{bytes: "committed bytes"}} =
               ArtifactStore.fetch(store, committed.reference, committed.selection)

      assert {:ok, %{bytes: "uncertain bytes"}} =
               ArtifactStore.fetch(store, uncertain.reference, uncertain.selection)

      assert {:ok, %{messages: [{:tool_call, %ToolCall{output: ^uncertain}}]}} =
               SessionStore.load(id, config_dir, opts)

      assert {:ok, 1} = ArtifactStore.cleanup_unreferenced(store)

      assert {:error, :expired} =
               ArtifactStore.fetch(store, committed.reference, committed.selection)

      assert {:ok, %{bytes: "uncertain bytes"}} =
               ArtifactStore.fetch(store, uncertain.reference, uncertain.selection)
    end

    test "serializable invalid candidates cannot replace a resumable snapshot or release its output",
         %{tmp_dir: dir, artifact_runtime: runtime} do
      id = "candidate-schema"
      {:ok, store} = ArtifactStores.ensure_record(id, runtime)
      {output, delivery} = store_output(store, "protected", "resumable bytes", "text/plain")
      config_dir = Path.join(dir, "config")

      assert :ok =
               SessionStore.save(data_with_output(id, output, Continuation.new()), config_dir,
                 artifact_runtime: runtime
               )

      assert :ok = ArtifactStore.release(store, delivery)
      path = Path.join(SessionStore.sessions_dir(config_dir), "#{id}.json")
      original = File.read!(path)
      base = sample_data(id)

      candidates = [
        %{base | title: ""},
        %{base | timestamp: "invalid-time"},
        %{base | message_ids: [10, 10, 30, 40, 50, 60]}
      ]

      for candidate <- candidates do
        assert {:error, :invalid_session_record} =
                 SessionStore.save(candidate, config_dir, artifact_runtime: runtime)

        assert File.read!(path) == original
        assert {:ok, 0} = ArtifactStore.cleanup_unreferenced(store)

        assert {:ok, %{bytes: "resumable bytes"}} =
                 ArtifactStore.fetch(store, output.reference, output.selection)
      end
    end

    test "malformed legacy message content is not authoritative absence", %{
      tmp_dir: dir,
      artifact_runtime: runtime
    } do
      id = "legacy-schema"
      {:ok, store} = ArtifactStores.ensure_record(id, runtime)

      {output, delivery} =
        store_output(store, "protected", "legacy ambiguity bytes", "text/plain")

      config_dir = Path.join(dir, "config")

      assert :ok =
               SessionStore.save(data_with_output(id, output, Continuation.new()), config_dir,
                 artifact_runtime: runtime
               )

      assert :ok = ArtifactStore.release(store, delivery)
      path = Path.join(SessionStore.sessions_dir(config_dir), "#{id}.json")

      legacy = %{
        "version" => 1,
        "id" => id,
        "timestamp" => "2026-01-01T00:00:00Z",
        "model_name" => "test-model",
        "messages" => [%{"type" => "user", "text" => "valid prompt"}]
      }

      invalid = [
        Map.put(legacy, "messages", [%{"type" => "user", "text" => 42}]),
        Map.put(legacy, "branches", [
          %{
            "name" => "branch",
            "created_at" => "2026-01-01T00:00:00Z",
            "messages" => [%{"type" => "assistant", "text" => 42}]
          }
        ])
      ]

      for record <- invalid do
        json = JSON.encode!(record)
        File.write!(path, json)

        assert {:error, :invalid_session_record} =
                 SessionStore.save(sample_data(id), config_dir, artifact_runtime: runtime)

        assert File.read!(path) == json
        assert {:ok, 0} = ArtifactStore.cleanup_unreferenced(store)

        assert {:ok, %{bytes: "legacy ambiguity bytes"}} =
                 ArtifactStore.fetch(store, output.reference, output.selection)
      end
    end

    test "artifact actor exit after candidate pinning does not report a durable commit as failure",
         %{tmp_dir: dir, artifact_runtime: runtime} do
      id = "actor-exit-after-pin"
      {:ok, store} = ArtifactStores.ensure_record(id, runtime)

      {output, _delivery} =
        store_output(store, "candidate", "committed despite actor exit", "text/plain")

      config_dir = Path.join(dir, "config")
      witness = make_ref()

      fault = fn
        :before_session_snapshot_rename ->
          assert :ok = DynamicSupervisor.terminate_child(runtime.store_supervisor, store)
          send(self(), {witness, :actor_stopped})
          :ok

        _point ->
          :ok
      end

      assert :ok =
               SessionStore.save(data_with_output(id, output, Continuation.new()), config_dir,
                 artifact_runtime: runtime,
                 fault_injector: fault
               )

      assert_received {^witness, :actor_stopped}
      assert {:ok, loaded} = SessionStore.load(id, config_dir, artifact_runtime: runtime)
      assert [{:tool_call, %ToolCall{output: ^output}}] = loaded.messages
      {:ok, reopened} = ArtifactStores.ensure_record(id, runtime)

      assert {:ok, %{bytes: "committed despite actor exit"}} =
               ArtifactStore.fetch(reopened, output.reference, output.selection)
    end

    test "zero-reference records report configured runtime failures without replacing JSON", %{
      tmp_dir: dir,
      artifact_runtime: runtime
    } do
      config_dir = Path.join(dir, "config")
      id = "empty-output-authority"
      data = sample_data(id)
      path = fixture_path(config_dir, id)
      original = JSON.encode!(version_six_record(id))
      File.write!(path, original)

      options = [
        root: runtime.root,
        quota: runtime.quota,
        registry: runtime.registry,
        store_supervisor: runtime.store_supervisor,
        limits: runtime.limits
      ]

      missing = Module.concat(__MODULE__, "MissingRuntime#{System.unique_integer([:positive])}")

      for key <- [:quota, :registry] do
        {:ok, unavailable} =
          MingaAgent.ArtifactStores.Runtime.new(Keyword.put(options, key, missing))

        assert {:error, _reason} =
                 SessionStore.load(id, config_dir, artifact_runtime: unavailable)

        assert {:error, _reason} =
                 SessionStore.save(data, config_dir, artifact_runtime: unavailable)

        assert File.read!(path) == original
      end

      generationless =
        original
        |> JSON.decode!()
        |> Map.put("version", 2)
        |> Map.delete("model_selection")
        |> Map.delete("selection_intent")
        |> Map.delete("artifact_generation")
        |> Map.update!("messages", &Enum.map(&1, fn message -> Map.delete(message, "output") end))

      File.write!(path, JSON.encode!(generationless))

      {:ok, unavailable} =
        MingaAgent.ArtifactStores.Runtime.new(Keyword.put(options, :registry, missing))

      assert {:ok, 0, nil} =
               SessionStore.read_presentation(id, config_dir, artifact_runtime: unavailable)

      assert {:error, :artifact_runtime_unavailable} =
               SessionStore.load_recoverable(id, config_dir, artifact_runtime: unavailable)
    end

    test "invalid JSON authority never reconciles snapshot pins", %{
      tmp_dir: dir,
      artifact_runtime: runtime
    } do
      id = "invalid-authority"
      {:ok, store} = ArtifactStores.ensure_record(id, runtime)
      {output, delivery} = store_output(store, "authority", "protected authority", "text/plain")

      {orphan, orphan_delivery} =
        store_output(store, "ambiguous", "protected candidate", "text/plain")

      config_dir = Path.join(dir, "config")

      assert :ok =
               SessionStore.save(data_with_output(id, output, Continuation.new()), config_dir,
                 artifact_runtime: runtime
               )

      assert :ok = ArtifactStore.release(store, delivery)
      foreign = String.duplicate("0", 64)
      assert :ok = ArtifactStore.pin(store, {:snapshot, foreign}, Output.references(orphan))
      assert :ok = ArtifactStore.release(store, orphan_delivery)
      path = Path.join(SessionStore.sessions_dir(config_dir), "#{id}.json")
      valid = path |> File.read!() |> JSON.decode!()

      for invalid <- [Map.put(valid, "artifact_generation", foreign), Map.put(valid, "title", 42)] do
        File.write!(path, JSON.encode!(invalid))

        assert {:error, :invalid_session_record} =
                 SessionStore.load(id, config_dir, artifact_runtime: runtime)

        assert {:ok, 0} = ArtifactStore.cleanup_unreferenced(store)

        assert {:ok, %{bytes: "protected authority"}} =
                 ArtifactStore.fetch(store, output.reference, output.selection)

        assert {:ok, %{bytes: "protected candidate"}} =
                 ArtifactStore.fetch(store, orphan.reference, orphan.selection)
      end
    end

    test "corrupt and unreadable prior records stop save before pin mutation", %{
      tmp_dir: dir,
      artifact_runtime: runtime
    } do
      config_dir = Path.join(dir, "config")
      id = "invalid-prior"
      opts = [artifact_runtime: runtime]
      {:ok, store} = ArtifactStores.ensure_record(id, runtime)
      {old, old_delivery} = store_output(store, "old", "prior bytes", "text/plain")

      assert :ok =
               SessionStore.save(data_with_output(id, old, Continuation.new()), config_dir, opts)

      assert :ok = ArtifactStore.release(store, old_delivery)

      path = Path.join(SessionStore.sessions_dir(config_dir), "#{id}.json")
      test = self()

      fault_injector = fn
        :before_session_snapshot_rename ->
          send(test, :unexpected_publication)
          :ok

        _point ->
          :ok
      end

      attempt_opts = Keyword.put(opts, :fault_injector, fault_injector)

      for {kind, replace} <- [
            {"corrupt", fn -> File.write!(path, "{not JSON") end},
            {"unreadable",
             fn ->
               File.rm!(path)
               File.mkdir!(path)
             end}
          ] do
        {new, new_delivery} = store_output(store, kind, "retry bytes", "text/plain")
        candidate = data_with_output(id, new, Continuation.new())
        replace.()

        case kind do
          "corrupt" ->
            assert {:error, %JSON.DecodeError{}} =
                     SessionStore.save(candidate, config_dir, attempt_opts)

          "unreadable" ->
            assert {:error, :eisdir} = SessionStore.save(candidate, config_dir, attempt_opts)
        end

        refute_received :unexpected_publication
        assert :ok = ArtifactStore.release(store, new_delivery)
        assert {:ok, 1} = ArtifactStore.cleanup_unreferenced(store)
        assert {:error, :expired} = ArtifactStore.fetch(store, new.reference, new.selection)

        assert {:ok, %{bytes: "prior bytes"}} =
                 ArtifactStore.fetch(store, old.reference, old.selection)
      end
    end

    test "a load waits for the same JSON authority while another root remains independent", %{
      tmp_dir: dir,
      artifact_runtime: runtime
    } do
      independent_runtime = start_artifact_runtime(Path.join(dir, "independent-artifacts"))
      id = "serialized-authority"
      {:ok, store} = ArtifactStores.ensure_record(id, runtime)
      {old, _old_delivery} = store_output(store, "old", "old authority", "text/plain")
      {new, _delivery} = store_output(store, "new", "new authority", "text/plain")
      config_dir = Path.join(dir, "config")

      assert :ok =
               SessionStore.save(data_with_output(id, old, Continuation.new()), config_dir,
                 artifact_runtime: runtime
               )

      owner = self()

      fault = fn
        :before_session_snapshot_rename ->
          send(owner, {:candidate_pinned, self()})

          receive do
            :resume_snapshot -> :ok
          end

        _point ->
          :ok
      end

      writer =
        Task.async(fn ->
          SessionStore.save(data_with_output(id, new, Continuation.new()), config_dir,
            artifact_runtime: runtime,
            fault_injector: fault
          )
        end)

      # The test deadline bounds readiness; durable pinning has no one-second latency contract.
      writer_pid =
        receive do
          {:candidate_pinned, writer_pid} ->
            writer_pid

          {ref, result} when ref == writer.ref ->
            flunk("snapshot writer returned before candidate pinning: #{inspect(result)}")
        end

      assert :ok =
               SessionStore.save(sample_data(id), Path.join(dir, "independent-config"),
                 artifact_runtime: independent_runtime
               )

      assert {:ok, 0} = ArtifactStore.cleanup_unreferenced(store)

      reader =
        Task.async(fn ->
          receive do
            :read -> SessionStore.load(id, Path.join(config_dir, "."), artifact_runtime: runtime)
          end
        end)

      assert_record_lock_denied(
        reader,
        Path.join(SessionStore.sessions_dir(config_dir), "#{id}.json")
      )

      send(writer_pid, :resume_snapshot)

      # Both tasks finish with durable disk work.
      # Awaiting monitors them, so their exit or the test deadline ends the wait.
      assert :ok = Task.await(writer, :infinity)
      assert {:ok, loaded} = Task.await(reader, :infinity)
      assert [{:tool_call, %ToolCall{output: ^new}}] = loaded.messages
      assert {:ok, 1} = ArtifactStore.cleanup_unreferenced(store)

      assert {:ok, %{bytes: "new authority"}} =
               ArtifactStore.fetch(store, new.reference, new.selection)
    end

    test "a failed old-pin release after commit does not turn a durable save into failure", %{
      tmp_dir: dir,
      artifact_runtime: runtime
    } do
      faults = :atomics.new(2, signed: false)
      session_id = "release-leak"
      store = start_faulted_store(runtime, session_id, release_fault(faults))
      {old_output, old_delivery} = store_output(store, "old", "old pinned", "text/plain")
      config_dir = Path.join(dir, "config")

      assert :ok =
               SessionStore.save(
                 data_with_output(session_id, old_output, Continuation.new()),
                 config_dir,
                 artifact_runtime: runtime
               )

      assert :ok = ArtifactStore.release(store, old_delivery)
      {new_output, _new_delivery} = store_output(store, "new", "new pinned", "text/plain")
      :atomics.put(faults, 1, 1)
      :atomics.put(faults, 2, 0)

      assert :ok =
               SessionStore.save(
                 data_with_output(session_id, new_output, Continuation.new()),
                 config_dir,
                 artifact_runtime: runtime
               )

      assert :ok = DynamicSupervisor.terminate_child(runtime.store_supervisor, store)
      assert {:ok, reopened} = ArtifactStores.ensure_record(session_id, runtime)

      assert {:ok, loaded} =
               SessionStore.load(session_id, config_dir, artifact_runtime: runtime)

      assert [{:tool_call, %ToolCall{output: ^new_output}}] = loaded.messages

      assert {:ok, %{bytes: "new pinned"}} =
               ArtifactStore.fetch(reopened, new_output.reference, new_output.selection)
    end

    test "deletes JSON durably before artifact drop and leaves failed drops charged", %{
      tmp_dir: dir
    } do
      runtime = start_artifact_runtime(Path.join(dir, "artifacts"))
      session_id = "ordered-delete"
      {:ok, store} = ArtifactStores.ensure_record(session_id, runtime)
      {output, delivery} = store_output(store, "retained", "retained bytes", "text/plain")
      config_dir = Path.join(dir, "config")

      assert :ok =
               SessionStore.save(
                 data_with_output(session_id, output, Continuation.new()),
                 config_dir,
                 artifact_runtime: runtime
               )

      assert :ok = ArtifactStore.release(store, delivery)
      active = begin_output_capture(store, "still-active", "text/plain")

      assert {:error, :record_in_use} =
               SessionStore.delete(session_id, config_dir, artifact_runtime: runtime)

      path = Path.join(SessionStore.sessions_dir(config_dir), "#{session_id}.json")
      refute File.exists?(path)
      assert %{namespaces: 1, artifacts: 2} = ArtifactQuota.usage(runtime.quota)

      assert {:ok, %{bytes: "retained bytes"}} =
               ArtifactStore.fetch(store, output.reference, output.selection)

      assert {:ok, _stored} = ArtifactStore.finish(store, active, :complete)
      assert :ok = SessionStore.delete(session_id, config_dir, artifact_runtime: runtime)

      assert {:error, :enoent} =
               SessionStore.load(session_id, config_dir, artifact_runtime: runtime)

      assert %{namespaces: 0, artifacts: 0} = ArtifactQuota.usage(runtime.quota)
    end
  end

  defp assert_record_lock_denied(%Task{pid: pid, ref: ref}, path) do
    trace = :trace.session_create(__MODULE__, self(), [])
    mfa = {:global, :set_lock_on_nodes, 2}
    lock_args = [{{SessionStore, path}, pid}, [node()]]

    try do
      # A started task may not have reached the lock yet. Observe its exact failed acquisition instead.
      1 = :trace.function(trace, mfa, [{lock_args, [], [{:return_trace}]}], [:local])
      1 = :trace.process(trace, pid, true, [:call])
      send(pid, :read)

      receive do
        {:trace, ^pid, :return_from, ^mfa, false} ->
          :ok

        {^ref, result} ->
          flunk(
            "snapshot reader finished before the writer released its lock: #{inspect(result)}"
          )
      after
        wait_timeout() -> flunk("snapshot reader never contended for #{path}")
      end
    after
      :trace.session_destroy(trace)
    end
  end

  describe "job ledger" do
    test "a record without a jobs section loads an empty ledger, bare or enveloped", %{
      tmp_dir: dir
    } do
      bare_id = "bare-without-jobs"
      File.write!(fixture_path(dir, bare_id), JSON.encode!(version_six_record(bare_id)))
      assert {:ok, %{job_ledger: bare}} = SessionStore.load(bare_id, dir)
      assert bare == JobLedger.new()

      id = "enveloped-without-jobs"
      record = version_seven_record(id, draft_snapshot("draft"))
      File.write!(fixture_path(dir, id), JSON.encode!(record))
      assert {:ok, %{job_ledger: enveloped}} = SessionStore.load(id, dir)
      assert enveloped == JobLedger.new()
    end

    test "an invalid jobs section rejects the record instead of dropping history", %{
      tmp_dir: dir
    } do
      id = "invalid-jobs"

      jobs = settled_ledger(nil) |> JobLedger.encode() |> Map.put("version", 99)
      record = Map.put(version_six_record(id), "jobs", jobs)
      File.write!(fixture_path(dir, id), JSON.encode!(record))

      assert {:error, :invalid_job_ledger} = SessionStore.load(id, dir)
    end
  end

  defp settled_ledger(reference) do
    now = ~U[2026-11-24 10:00:00Z]
    spec = %{command: "make test", cwd: "/project", background?: true, timeout_secs: 30}
    {:ok, record, ledger} = JobLedger.admit(JobLedger.new(), spec, 1, now)
    output = %{reference: reference, preview: "PASS"}
    JobLedger.settle(ledger, record.id, 1, :failed, 42, output, now)
  end

  defp read_saved_record(dir, id) do
    dir
    |> SessionStore.sessions_dir()
    |> Path.join("#{id}.json")
    |> File.read!()
    |> JSON.decode!()
  end

  describe "scratch_cleanup_status/2" do
    test "distinguishes resumable, unused, and inconclusive stores", %{tmp_dir: dir} do
      scratch_id = "store-resumable-#{System.unique_integer([:positive])}"
      {:scratch, scratch_dir} = scratch = MingaAgent.WorkingFolder.scratch(scratch_id)
      on_exit(fn -> File.rm_rf(scratch_dir) end)

      # Missing sessions directory is confirmed unused.
      assert {:ok, :unused} = SessionStore.scratch_cleanup_status(scratch_dir, dir)

      # Zero-turn conversation with empty continuation and no draft (notice-only) is unused.
      notice_only =
        sample_data(scratch_id)
        |> Map.merge(%{
          messages: [{:system, "Minga is working in a scratch folder.", :info}],
          message_ids: [1],
          pinned_ids: MapSet.new(),
          working_folder: scratch
        })

      assert :ok = SessionStore.save(notice_only, dir)
      assert {:ok, :unused} = SessionStore.scratch_cleanup_status(scratch_dir, dir)

      # Adding a saved draft makes the conversation recoverable and claims the scratch dir.
      draft = %DraftSnapshot{
        text: "unsent follow-up",
        cursor: {0, 16},
        paste_blocks: [],
        attachments: []
      }

      assert {:ok, 1} = SessionStore.save_presentation(scratch_id, 0, draft, dir)
      assert {:ok, :resumable} = SessionStore.scratch_cleanup_status(scratch_dir, dir)

      # A conversation with at least one user turn claims the scratch dir even without a draft.
      assert {:ok, 2} = SessionStore.save_presentation(scratch_id, 1, nil, dir)

      with_turn = %{
        notice_only
        | messages: [{:user, "Brainstorm"}, {:assistant, "Ideas"}],
          message_ids: [1, 2]
      }

      assert :ok = SessionStore.save(with_turn, dir)
      assert {:ok, :resumable} = SessionStore.scratch_cleanup_status(scratch_dir, dir)

      # An unrelated record with a different ID can still claim the same scratch directory.
      intermediate_id = "store-intermediate-#{System.unique_integer([:positive])}"
      assert :ok = SessionStore.delete(scratch_id, dir)
      assert :ok = SessionStore.save(%{with_turn | id: intermediate_id}, dir)
      assert {:ok, :resumable} = SessionStore.scratch_cleanup_status(scratch_dir, dir)

      # A different scratch directory or a project folder does not match.
      other_id = "store-other-#{System.unique_integer([:positive])}"
      {:scratch, other_dir} = MingaAgent.WorkingFolder.scratch(other_id)
      on_exit(fn -> File.rm_rf(other_dir) end)
      assert {:ok, :unused} = SessionStore.scratch_cleanup_status(other_dir, dir)

      project_dir = Path.join(dir, "proj")
      File.mkdir_p!(Path.join(project_dir, ".git"))

      assert :ok =
               SessionStore.save(
                 %{with_turn | id: intermediate_id, working_folder: {:project, project_dir}},
                 dir
               )

      assert {:ok, :unused} = SessionStore.scratch_cleanup_status(scratch_dir, dir)

      # Draft-only records (conversation: nil) do not claim a scratch directory.
      draft_only_id = "store-draft-only-#{System.unique_integer([:positive])}"
      {:scratch, draft_only_dir} = MingaAgent.WorkingFolder.scratch(draft_only_id)
      on_exit(fn -> File.rm_rf(draft_only_dir) end)
      assert {:ok, 1} = SessionStore.save_presentation(draft_only_id, 0, draft, dir)
      assert {:ok, :unused} = SessionStore.scratch_cleanup_status(draft_only_dir, dir)

      # A corrupt or unreadable record makes the lookup inconclusive instead of returning :unused.
      corrupt_path = Path.join(SessionStore.sessions_dir(dir), "corrupt-record.json")
      File.write!(corrupt_path, "{corrupt json")
      assert {:error, _reason} = SessionStore.scratch_cleanup_status(scratch_dir, dir)
      File.rm!(corrupt_path)

      # A valid JSON record with an invalid shape returns an error instead of raising.
      for bad_record <- [
            %{"id" => "bad-messages", "version" => 6, "messages" => 123},
            %{"id" => "bad-msg-entry", "version" => 6, "messages" => [123]},
            %{"id" => "bad-cont", "version" => 6, "continuation" => %{"messages" => 123}},
            %{
              "id" => "bad-folder",
              "version" => 6,
              "working_folder" => %{"kind" => "scratch", "root" => 123}
            },
            %{
              "id" => "bad-folder-missing-root",
              "version" => 6,
              "working_folder" => %{"kind" => "scratch"}
            },
            %{
              "id" => "bad-folder-empty-root",
              "version" => 6,
              "working_folder" => %{"kind" => "scratch", "root" => ""}
            }
          ] do
        bad_path = Path.join(SessionStore.sessions_dir(dir), "invalid-shape.json")
        File.write!(bad_path, JSON.encode!(bad_record))

        assert {:error, :invalid_session_record} =
                 SessionStore.scratch_cleanup_status(scratch_dir, dir)

        File.rm!(bad_path)
      end

      # An unreadable sessions directory is also inconclusive.
      blocked_dir = Path.join(dir, "blocked-config")
      File.write!(blocked_dir, "not a directory")
      assert {:error, _reason} = SessionStore.scratch_cleanup_status(scratch_dir, blocked_dir)
    end
  end

  # ── Clear all ───────────────────────────────────────────────────────────────

  describe "clear_all/1" do
    test "history clearing keeps a draft-only record and explicit delete removes its namespace",
         %{tmp_dir: dir} do
      id = "unsent-only"
      runtime = start_artifact_runtime(Path.join(dir, "artifacts"))
      opts = [artifact_runtime: runtime]
      {:ok, store} = ArtifactStores.ensure_record(id, runtime)
      {output, delivery} = store_output(store, "attachment", "unsent", "text/plain")
      draft = captured_draft(output.reference)

      assert {:ok, 1} = SessionStore.save_presentation(id, 0, draft, dir, opts)
      assert :ok = ArtifactStore.release(store, delivery)

      for saved_id <- ["saved-history", "another-history"] do
        assert :ok = SessionStore.save(sample_data(saved_id), dir, opts)
      end

      assert :ok = SessionStore.clear_all(dir, opts)

      assert {:error, :enoent} = SessionStore.load("saved-history", dir)
      assert {:error, :enoent} = SessionStore.load("another-history", dir)
      assert {:ok, 1, ^draft} = SessionStore.read_presentation(id, dir, opts)

      assert {:ok, %{bytes: "unsent"}} =
               ArtifactStore.fetch(store, output.reference, output.selection)

      assert %{namespaces: 1, artifacts: 1} = ArtifactQuota.usage(runtime.quota)

      assert :ok = SessionStore.delete(id, dir, opts)
      assert {:ok, 0, nil} = SessionStore.read_presentation(id, dir, opts)
      assert %{namespaces: 0, artifacts: 0} = ArtifactQuota.usage(runtime.quota)
    end
  end

  # ── Atomic writes ──────────────────────────────────────────────────────────

  describe "atomic writes" do
    test "a non-serializable pid leaves the prior durable snapshot unchanged", %{tmp_dir: dir} do
      data = %{
        sample_data("pid-rejected")
        | messages: [{:user, "durable"}],
          message_ids: [1],
          pinned_ids: MapSet.new()
      }

      assert :ok = SessionStore.save(data, dir)
      path = Path.join(SessionStore.sessions_dir(dir), "#{data.id}.json")
      durable_json = File.read!(path)

      invalid_call = ToolCall.new("pid-call", "test", %{"owner" => self()})

      invalid = %{
        data
        | messages: [{:tool_call, invalid_call}],
          message_ids: [2]
      }

      assert {:error, {:snapshot_encode_failed, _reason}} = SessionStore.save(invalid, dir)
      assert File.read!(path) == durable_json
      refute durable_json =~ "#PID"
      assert {:ok, %{messages: [{:user, "durable"}]}} = SessionStore.load(data.id, dir)
    end

    test "imports version two text without inventing complete output facts", %{tmp_dir: dir} do
      id = "version-two-output"
      path = fixture_path(dir, id)

      tool = %{
        legacy_tool_message("legacy-truncated", "complete", "prefix [truncated]")
        | "name" => "read_file"
      }

      record = Map.put(version_two_record(id), "messages", [tool])
      File.write!(path, JSON.encode!(record))

      assert {:ok, %{messages: [{:tool_call, loaded}]}} = SessionStore.load(id, dir)

      assert loaded.result == "prefix [truncated]"
      assert loaded.output == nil
    end
  end

  # ── Prune ───────────────────────────────────────────────────────────────────

  describe "prune/2" do
    test "prunes exactly the expired records and leaves recent ones untouched on retry", %{
      tmp_dir: dir
    } do
      now = DateTime.utc_now()
      old_ts = now |> DateTime.add(-60, :day) |> DateTime.to_iso8601()
      new_ts = DateTime.to_iso8601(now)

      for {id, timestamp} <- [{"old-session", old_ts}, {"new-session", new_ts}] do
        record = version_six_record(id) |> Map.put("timestamp", timestamp)
        File.write!(fixture_path(dir, id), JSON.encode!(record))
      end

      assert SessionStore.prune(30, dir) == 1
      assert {:error, :enoent} = SessionStore.load("old-session", dir)
      assert {:ok, %{id: "new-session"}} = SessionStore.load("new-session", dir)
      assert SessionStore.prune(30, dir) == 0
      assert {:ok, %{id: "new-session"}} = SessionStore.load("new-session", dir)
    end

    test "pruning a transcript does not revoke its durable identity", %{tmp_dir: dir} do
      session_id = "old-transcript-stable-token"
      old_timestamp = DateTime.to_iso8601(DateTime.add(DateTime.utc_now(), -40, :day))
      data = %{sample_data(session_id) | timestamp: old_timestamp}

      assert :ok = SessionStore.save(data, dir)

      assert {:ok, "stable-token"} =
               SessionStore.establish_remote_token(session_id, "stable-token", dir)

      assert SessionStore.prune(30, dir) == 1
      assert {:error, _reason} = SessionStore.load(session_id, dir)

      assert {:ok, "stable-token"} =
               SessionStore.establish_remote_token(session_id, "replacement-token", dir)
    end
  end

  @spec start_faulted_store(
          MingaAgent.ArtifactStores.Runtime.t(),
          String.t(),
          MingaAgent.ArtifactStorage.FaultInjector.t()
        ) :: GenServer.server()
  defp start_faulted_store(runtime, session_id, fault_injector) do
    name = {:via, Registry, {runtime.registry, session_id}}

    child =
      Supervisor.child_spec(
        {ArtifactStore,
         root: runtime.root,
         quota: runtime.quota,
         session_id: session_id,
         limits: runtime.limits,
         name: name,
         fault_injector: fault_injector},
        restart: :transient
      )

    {:ok, store} = DynamicSupervisor.start_child(runtime.store_supervisor, child)
    store
  end

  @spec release_fault(:atomics.atomics_ref()) :: MingaAgent.ArtifactStorage.FaultInjector.t()
  defp release_fault(faults) do
    fn
      :before_metadata_checkpoint ->
        release_fault_checkpoint(faults, :atomics.get(faults, 1))

      _point ->
        :ok
    end
  end

  @spec release_fault_checkpoint(:atomics.atomics_ref(), 0 | 1) ::
          :ok | {:error, :injected_old_pin_release_failure}
  defp release_fault_checkpoint(_faults, 0), do: :ok

  defp release_fault_checkpoint(faults, 1) do
    case :atomics.add_get(faults, 2, 1) do
      3 -> {:error, :injected_old_pin_release_failure}
      _other -> :ok
    end
  end

  @spec data_with_output(String.t(), Output.t(), Continuation.t()) ::
          SessionStore.session_data()
  defp data_with_output(session_id, output, continuation) do
    tool_call =
      ToolCall.new("display-call", "read_file") |> ToolCall.complete(output.view, output)

    %{
      sample_data(session_id)
      | messages: [{:tool_call, tool_call}],
        message_ids: [1],
        pinned_ids: MapSet.new(),
        continuation: continuation
    }
  end

  @spec store_output(GenServer.server(), String.t(), binary(), String.t()) ::
          {Output.t(), tuple()}
  defp store_output(store, call_id, payload, media_type) do
    capture = begin_output_capture(store, call_id, media_type)
    assert {:ok, _progress} = ArtifactStore.append(store, capture, payload)
    assert {:ok, stored} = ArtifactStore.finish(store, capture, :complete)
    {:ok, range} = Range.new(:full, :bytes, 0, byte_size(payload), byte_size(payload))

    attachments =
      case media_type do
        "image/png" ->
          {:ok, attachment} = Attachment.image(stored.reference, "#{call_id}.png")
          [attachment]

        _text ->
          []
      end

    {:ok, output} =
      Output.new("#{call_id} output", stored.capture, range,
        reference: stored.reference,
        attachments: attachments
      )

    {output, {:delivery, "snapshot-test", call_id}}
  end

  @spec begin_output_capture(GenServer.server(), String.t(), String.t()) :: term()
  defp begin_output_capture(store, call_id, media_type) do
    {:ok, spec} =
      CaptureSpec.new(
        media_type: media_type,
        mode: :bytes,
        owner_pid: self(),
        delivery_key: {:delivery, "snapshot-test", call_id}
      )

    {:ok, capture} = ArtifactStore.begin(store, spec)
    capture
  end

  @spec continuation_with_outputs(Output.t(), Output.t()) :: Continuation.t()
  defp continuation_with_outputs(branch_output, checkpoint_output) do
    frozen_result =
      Context.tool_result_message("read_file", "frozen-call", branch_output.view, %{
        tool_outcome: :complete,
        is_error: false,
        output: branch_output
      })

    {:ok, frozen} = Continuation.seed_messages(Continuation.new(), [frozen_result], 1)
    {:ok, frozen} = Continuation.branch_at(frozen, "inactive", 1)

    {:ok, continuation} =
      Continuation.restore(
        [],
        frozen.revision,
        frozen.revision,
        [],
        frozen.branch_messages,
        :lossless
      )

    {:ok, request, continuation} =
      Continuation.begin_request(continuation, "snapshot-request", 1, "inspect")

    assistant = %ReqLLM.Message{
      role: :assistant,
      content: [],
      metadata: %{},
      tool_calls: [ReqLLM.ToolCall.new("current-call", "read_file", ~s({"path":"a"}))]
    }

    {:ok, checkpoint_id, continuation} =
      Continuation.checkpoint_tool_group(
        Minga.Test.SessionCase.admit_continuation_dispatch(continuation, request.request_id),
        request.request_id,
        request.messages ++ [assistant],
        [
          %{
            tool_call_id: "current-call",
            name: "read_file",
            arguments: %{"path" => "a"}
          }
        ]
      )

    {:ok, continuation} =
      Continuation.admit_tool_effect(
        continuation,
        request.request_id,
        checkpoint_id,
        "current-call",
        "read_file",
        %{"path" => "a"}
      )

    result =
      Context.tool_result_message("read_file", "current-call", checkpoint_output.view, %{
        tool_outcome: :complete,
        is_error: false,
        output: checkpoint_output
      })

    {:ok, continuation} =
      Continuation.complete_tool_effect(
        continuation,
        request.request_id,
        checkpoint_id,
        "current-call",
        result
      )

    continuation
  end

  test "completed_turns round-trips on save/load and stays nil when absent on legacy records", %{
    tmp_dir: dir
  } do
    id = "completed-turns-roundtrip"

    assert :ok =
             SessionStore.save(
               %{
                 id: id,
                 timestamp: "2026-01-01T00:00:00Z",
                 model_name: "test-model",
                 messages: [{:user, "hello"}, {:assistant, "hi"}],
                 usage: TurnUsage.new(),
                 continuation: Continuation.new(),
                 completed_turns: 4
               },
               dir
             )

    assert {:ok, %{completed_turns: 4}} = SessionStore.load(id, dir)

    legacy_id = "completed-turns-legacy"

    assert :ok =
             SessionStore.save(
               %{
                 id: legacy_id,
                 timestamp: "2026-01-01T00:00:00Z",
                 model_name: "test-model",
                 messages: [{:user, "hello"}, {:assistant, "hi"}],
                 usage: TurnUsage.new(),
                 continuation: Continuation.new()
               },
               dir
             )

    assert {:ok, %{completed_turns: nil}} = SessionStore.load(legacy_id, dir)
  end

  test "saved_outcome reports :interrupted when a non-checkpointed tool call was saved as running",
       %{tmp_dir: dir} do
    id = "running-tool-saved-outcome"
    tc = MingaAgent.ToolCall.new("tc-running-1", "shell", %{"command" => "sleep 10"})

    assert :ok =
             SessionStore.save(
               %{
                 id: id,
                 timestamp: "2026-01-01T00:00:00Z",
                 model_name: "test-model",
                 messages: [{:user, "Run command"}, {:tool_call, tc}],
                 usage: TurnUsage.new(),
                 continuation: Continuation.new()
               },
               dir
             )

    assert [%{id: ^id, saved_outcome: :interrupted}] =
             SessionStore.list(dir)
             |> Enum.filter(&(&1.id == id))
  end

  test "SessionMetadata.default_title skips greetings and strips boilerplate without hiding real topics" do
    assert MingaAgent.SessionMetadata.default_title("hey") == nil
    assert MingaAgent.SessionMetadata.default_title("Hi there!") == nil

    assert MingaAgent.SessionMetadata.default_title_from_prompts([
             "hey",
             "Check the logs. I still cannot attach screenshots."
           ]) == "I still cannot attach screenshots"

    short =
      MingaAgent.SessionMetadata.default_title(
        "Fix retry backoff in the session manager and add regression tests for restart"
      )

    assert is_binary(short)
    assert String.length(short) <= 48
    refute String.ends_with?(short, "and")
  end

  @spec private_mode?(non_neg_integer(), non_neg_integer()) :: boolean()
  defp private_mode?(mode, mask) do
    Bitwise.band(mode, mask) == 0
  end

  describe "usage provenance persistence" do
    @tag :tmp_dir
    test "round-trips explicit tokens_provenance and cost_provenance and defaults legacy records",
         %{tmp_dir: dir} do
      usage =
        TurnUsage.new(120, 40, 20, 0, 0.0,
          tokens_provenance: :estimated,
          cost_provenance: :unknown
        )

      data = %{sample_data("prov-roundtrip") | usage: usage}
      assert :ok = SessionStore.save(data, dir)
      assert {:ok, loaded} = SessionStore.load("prov-roundtrip", dir)
      assert loaded.usage.tokens_provenance == :estimated
      assert loaded.usage.cost_provenance == :unknown
      assert loaded.usage.missing_usage? == false

      record = read_saved_record(dir, "prov-roundtrip")
      assert record["usage"]["tokens_provenance"] == "estimated"
      assert record["usage"]["cost_provenance"] == "unknown"
      assert record["usage"]["missing_usage"] == false

      omitted_data = %{sample_data("prov-omitted") | usage: TurnUsage.unknown_round()}
      assert :ok = SessionStore.save(omitted_data, dir)
      assert {:ok, loaded_omitted} = SessionStore.load("prov-omitted", dir)
      assert loaded_omitted.usage.missing_usage? == true
      refute TurnUsage.empty?(loaded_omitted.usage)

      # Legacy record without provenance keys defaults nonzero tokens to :reported and zero cost to :unknown
      legacy_reported =
        record
        |> Map.put("id", "prov-legacy-tokens")
        |> Map.put("usage", %{
          "input" => 10,
          "output" => 5,
          "cache_read" => 0,
          "cache_write" => 0,
          "cost" => 0.0
        })

      sessions_dir = SessionStore.sessions_dir(dir)

      File.write!(
        Path.join(sessions_dir, "prov-legacy-tokens.json"),
        JSON.encode!(legacy_reported)
      )

      assert {:ok, loaded_legacy} = SessionStore.load("prov-legacy-tokens", dir)
      assert loaded_legacy.usage.tokens_provenance == :reported
      assert loaded_legacy.usage.cost_provenance == :unknown

      legacy_empty =
        record
        |> Map.put("id", "prov-legacy-empty")
        |> Map.put("usage", %{
          "input" => 0,
          "output" => 0,
          "cache_read" => 0,
          "cache_write" => 0,
          "cost" => 0.0
        })

      File.write!(Path.join(sessions_dir, "prov-legacy-empty.json"), JSON.encode!(legacy_empty))
      assert {:ok, loaded_empty} = SessionStore.load("prov-legacy-empty", dir)
      assert loaded_empty.usage.tokens_provenance == :unknown
      assert loaded_empty.usage.cost_provenance == :unknown
    end
  end

  defp model_selection,
    do: MingaAgent.Test.ModelSelectionFixture.selection(model_provider: "test")

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
