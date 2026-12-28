defmodule MingaAgent.SessionStoreImageAttachmentsTest do
  use ExUnit.Case, async: true

  import MingaAgent.ArtifactRuntimeCase, only: [start_artifact_runtime: 1]

  alias MingaAgent.ArtifactStore
  alias MingaAgent.ArtifactStores
  alias MingaAgent.DraftAttachment
  alias MingaAgent.Session.Continuation
  alias MingaAgent.Session.ContinuationCodec
  alias MingaAgent.SessionStore
  alias MingaAgent.Tool.Output.Reference
  alias MingaAgent.TurnUsage
  alias ReqLLM.Message.ContentPart

  setup_all do
    %{artifact_runtime: start_artifact_runtime(Minga.Test.TempDir.create!())}
  end

  setup do: %{tmp_dir: Minga.Test.TempDir.create!()}

  defp store_image(runtime, session_id, bytes, _key) do
    {:ok, store} = ArtifactStores.ensure_record(session_id, runtime)
    {:ok, reference, _pin} = DraftAttachment.capture_bytes(store, bytes, "image/png")
    {store, reference}
  end

  defp base_session(id, messages, message_ids) do
    %{
      id: id,
      timestamp: DateTime.to_iso8601(DateTime.utc_now()),
      last_message_at: DateTime.to_iso8601(DateTime.utc_now()),
      title: "Images",
      model_name: "claude-sonnet-4",
      provider_name: "native",
      messages: messages,
      message_ids: message_ids,
      pinned_ids: MapSet.new(),
      usage: %TurnUsage{},
      continuation: Continuation.new(),
      branches: []
    }
  end

  test "round-trips user message image attachments and pins them across cleanup", %{
    artifact_runtime: runtime,
    tmp_dir: tmp_dir
  } do
    id = "img-roundtrip-#{System.unique_integer([:positive])}"
    {store, ref} = store_image(runtime, id, "png-bytes-1", "img1")

    att = %{
      filename: "before.png",
      size_kb: 1,
      label: "[Image 1]",
      sha256: ref.sha256,
      media_type: "image/png",
      byte_size: ref.bytes,
      reference: ref,
      start_byte: 4,
      end_byte: 13,
      available?: true
    }

    data = base_session(id, [{:user, "see [Image 1]", [att]}], [1])
    assert :ok = SessionStore.save(data, tmp_dir, artifact_runtime: runtime)
    assert {:ok, 0} = ArtifactStore.cleanup_unreferenced(store)

    assert {:ok, loaded} = SessionStore.load(id, tmp_dir, artifact_runtime: runtime)
    assert [{:user, "see [Image 1]", [loaded_att]}] = loaded.messages
    assert loaded_att.label == "[Image 1]"
    assert loaded_att.filename == "before.png"
    assert loaded_att.sha256 == ref.sha256
    assert loaded_att.media_type == "image/png"
    assert loaded_att.byte_size == ref.bytes
    assert loaded_att.start_byte == 4
    assert loaded_att.end_byte == 13
    assert loaded_att.reference == ref
    assert loaded_att.available? == true
  end

  test "restores cleanly when a stored image copy is gone and marks it unavailable", %{
    artifact_runtime: runtime,
    tmp_dir: tmp_dir
  } do
    id = "img-missing-#{System.unique_integer([:positive])}"
    {store, ref_kept} = store_image(runtime, id, "kept-image-bytes", "kept")
    {_store, ref_gone} = store_image(runtime, id, "gone-image-bytes", "gone")

    att_kept = %{
      filename: "kept.png",
      size_kb: 1,
      label: "[Image 1]",
      sha256: ref_kept.sha256,
      media_type: "image/png",
      byte_size: ref_kept.bytes,
      reference: ref_kept,
      start_byte: 0,
      end_byte: 9,
      available?: true
    }

    att_gone = %{
      filename: "gone.png",
      size_kb: 1,
      label: "[Image 2]",
      sha256: ref_gone.sha256,
      media_type: "image/png",
      byte_size: ref_gone.bytes,
      reference: ref_gone,
      start_byte: 10,
      end_byte: 19,
      available?: true
    }

    data = base_session(id, [{:user, "[Image 1] [Image 2]", [att_kept, att_gone]}], [1])
    assert :ok = SessionStore.save(data, tmp_dir, artifact_runtime: runtime)

    # Delete the blob file on disk for `ref_gone` without touching the JSON snapshot.
    namespace = Reference.namespace(id)
    [_, _, _, artifact_id] = String.split(ref_gone.token, ":")
    ns_dir = Path.join([runtime.root, "namespaces", namespace])

    blob_files =
      Path.wildcard(Path.join([ns_dir, "**", "*#{artifact_id}*"]))
      |> Enum.filter(&File.regular?/1)

    assert blob_files != []
    Enum.each(blob_files, &File.rm!/1)

    assert {:ok, loaded} = SessionStore.load(id, tmp_dir, artifact_runtime: runtime)
    assert [{:user, "[Image 1] [Image 2]", [loaded_kept, loaded_gone]}] = loaded.messages
    assert loaded_kept.available? == true
    assert loaded_kept.reference == ref_kept
    assert loaded_gone.available? == false
    assert loaded_gone.reference == nil
    assert loaded_gone.label == "[Image 2]"
    assert loaded_gone.filename == "gone.png"

    # Re-saving the restored session succeeds without failing on the missing copy.
    assert :ok = SessionStore.save(loaded, tmp_dir, artifact_runtime: runtime)
    assert {:ok, reloaded} = SessionStore.load(id, tmp_dir, artifact_runtime: runtime)
    assert [{:user, "[Image 1] [Image 2]", [reloaded_kept, reloaded_gone]}] = reloaded.messages
    assert reloaded_kept.available? == true
    assert reloaded_gone.available? == false

    # The orphaned metadata row for `ref_gone` is now unpinned and cleaned up; `ref_kept` stays pinned.
    assert {:ok, 1} = ArtifactStore.cleanup_unreferenced(store)
    assert MingaAgent.DraftAttachment.available?(store, ref_kept)
  end

  test "legacy user attachment JSON without new fields still loads", %{
    artifact_runtime: runtime,
    tmp_dir: tmp_dir
  } do
    id = "img-legacy-#{System.unique_integer([:positive])}"

    data =
      base_session(id, [{:user, "old [Image 1]", [%{filename: "old.png", size_kb: 42}]}], [1])

    assert :ok = SessionStore.save(data, tmp_dir, artifact_runtime: runtime)

    assert {:ok, loaded} = SessionStore.load(id, tmp_dir, artifact_runtime: runtime)
    assert [{:user, "old [Image 1]", [att]}] = loaded.messages
    assert att == %{filename: "old.png", size_kb: 42}
  end

  test "continuation codec extracts queued image references without decoding image bytes" do
    sha = String.duplicate("d", 64)

    ref = %Reference{
      token: "artifact:1:#{String.duplicate("a", 64)}:#{String.duplicate("b", 32)}",
      media_type: "image/png",
      bytes: 12,
      sha256: sha
    }

    content = [
      ContentPart.text("look [Image 1]"),
      ContentPart.image(<<1, 2, 3>>, "image/png", %{
        label: "[Image 1]",
        filename: "shot.png",
        media_type: "image/png",
        byte_size: 12,
        sha256: sha,
        reference: ref
      })
    ]

    encoded =
      ContinuationCodec.encode_pending_inputs(
        {2, [{1, 1, content, [], "look [Image 1]"}], [], []}
      )

    assert [^ref] = ContinuationCodec.pending_input_references(encoded)

    assert {:ok, {2, [{1, 1, decoded_parts, [], "look [Image 1]"}], [], []}} =
             ContinuationCodec.decode_pending_inputs(encoded)

    assert [_, %ContentPart{metadata: %{reference: ^ref}}] = decoded_parts
  end

  test "restores missing image without KeyError when persisted attachment omits available", %{
    artifact_runtime: runtime,
    tmp_dir: tmp_dir
  } do
    id = "img-omit-avail-#{System.unique_integer([:positive])}"
    {_store, ref_gone} = store_image(runtime, id, "omit-avail-bytes", "gone")

    att = %{
      filename: "gone.png",
      size_kb: 1,
      label: "[Image 1]",
      sha256: ref_gone.sha256,
      media_type: "image/png",
      byte_size: ref_gone.bytes,
      reference: ref_gone,
      start_byte: 0,
      end_byte: 9
    }

    data = base_session(id, [{:user, "[Image 1]", [att]}], [1])
    assert :ok = SessionStore.save(data, tmp_dir, artifact_runtime: runtime)

    # Remove blob file so restore marks the attachment missing even though "available" was omitted.
    namespace = Reference.namespace(id)
    [_, _, _, artifact_id] = String.split(ref_gone.token, ":")
    ns_dir = Path.join([runtime.root, "namespaces", namespace])

    ns_dir
    |> Path.join("**/*#{artifact_id}*")
    |> Path.wildcard()
    |> Enum.filter(&File.regular?/1)
    |> Enum.each(&File.rm!/1)

    assert {:ok, loaded} = SessionStore.load(id, tmp_dir, artifact_runtime: runtime)
    assert [{:user, "[Image 1]", [loaded_att]}] = loaded.messages
    assert loaded_att.available? == false
    assert loaded_att.reference == nil
  end

  defmodule TimeoutStore do
    use GenServer

    @spec start_link(term()) :: GenServer.on_start()
    def start_link(reply), do: GenServer.start_link(__MODULE__, reply)

    @impl true
    def init(reply), do: {:ok, reply}

    @impl true
    def handle_call(_msg, _from, reply), do: {:reply, reply, reply}
  end

  test "DraftAttachment.availability preserves transient store errors instead of returning :missing" do
    ref = %Reference{
      token: "artifact:1:#{String.duplicate("a", 64)}:#{String.duplicate("b", 32)}",
      media_type: "image/png",
      bytes: 12,
      sha256: String.duplicate("c", 64)
    }

    {:ok, timeout_store} = TimeoutStore.start_link({:error, :storage_timeout})
    assert {:error, :storage_timeout} = DraftAttachment.availability(timeout_store, ref)
    GenServer.stop(timeout_store)
    assert {:error, _reason} = DraftAttachment.availability(timeout_store, ref)
  end

  test "empty artifact store does not block first composer read or queued image restore", %{
    artifact_runtime: runtime,
    tmp_dir: tmp_dir
  } do
    id = "img-empty-store-#{System.unique_integer([:positive])}"
    {_store, sent_ref} = store_image(runtime, id, "sent-backup-bytes", "sent")
    {_store, queued_ref} = store_image(runtime, id, "queued-backup-bytes", "queued")

    sent_att = %{
      filename: "sent.png",
      size_kb: 1,
      label: "[Image 1]",
      sha256: sent_ref.sha256,
      media_type: "image/png",
      byte_size: sent_ref.bytes,
      reference: sent_ref,
      start_byte: 0,
      end_byte: 9,
      available?: true
    }

    queued_parts = [
      ContentPart.text("queued [Image 1]"),
      ContentPart.image("queued-inline-bytes", "image/png", %{
        label: "[Image 1]",
        filename: "queued.png",
        media_type: "image/png",
        byte_size: queued_ref.bytes,
        sha256: queued_ref.sha256,
        reference: queued_ref
      })
    ]

    data =
      base_session(id, [{:user, "[Image 1]", [sent_att]}], [1])
      |> Map.put(:pending_inputs, {2, [], [{1, 1, queued_parts, [], "queued [Image 1]"}], []})

    assert :ok = SessionStore.save(data, tmp_dir, artifact_runtime: runtime)

    draft = %MingaAgent.DraftSnapshot{
      text: "unsent draft",
      cursor: {0, 12},
      paste_blocks: [],
      attachments: []
    }

    assert {:ok, 1} =
             SessionStore.save_presentation(id, 0, draft, tmp_dir, artifact_runtime: runtime)

    # Restore against a brand-new empty artifact store (simulating backup without image blobs).
    empty_runtime = start_artifact_runtime(Minga.Test.TempDir.create!())

    assert {:ok, 1, ^draft} =
             SessionStore.read_presentation(id, tmp_dir, artifact_runtime: empty_runtime)

    assert {:ok, loaded} = SessionStore.load(id, tmp_dir, artifact_runtime: empty_runtime)
    assert [{:user, "[Image 1]", [loaded_sent]}] = loaded.messages
    assert loaded_sent.available? == false
    assert loaded_sent.reference == nil

    assert {2, [], [{1, 1, [text_part, image_part], [], "queued [Image 1]"} = queued_entry], []} =
             loaded.pending_inputs

    assert text_part.text == "queued [Image 1]"
    assert image_part.data == "queued-inline-bytes"
    assert image_part.metadata.label == "[Image 1]"
    assert image_part.metadata.available? == false
    assert image_part.metadata.reference == nil

    summary = MingaAgent.Session.QueuedInputSummary.new(queued_entry, :follow_up)
    assert [queued_img] = summary.images
    assert queued_img.available? == false
    assert queued_img.label == "[Image 1]"

    # Editing and saving the draft at the returned revision succeeds and reopens cleanly.
    edited = %{draft | text: "edited draft", cursor: {0, 12}}

    assert {:ok, 2} =
             SessionStore.save_presentation(id, 1, edited, tmp_dir,
               artifact_runtime: empty_runtime
             )

    assert {:ok, 2, ^edited} =
             SessionStore.read_presentation(id, tmp_dir, artifact_runtime: empty_runtime)

    assert {:ok, reloaded} = SessionStore.load(id, tmp_dir, artifact_runtime: empty_runtime)
    assert [{:user, "[Image 1]", [reloaded_sent]}] = reloaded.messages
    assert reloaded_sent.available? == false
    assert reloaded_sent[:reference] == nil

    assert {2, [], [{1, 1, [_t, reloaded_img], [], "queued [Image 1]"}], []} =
             reloaded.pending_inputs

    assert reloaded_img.data == "queued-inline-bytes"
    assert reloaded_img.metadata.available? == false
    assert reloaded_img.metadata.reference == nil
  end
end
