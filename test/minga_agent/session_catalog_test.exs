defmodule MingaAgent.SessionCatalogTest do
  use ExUnit.Case, async: true

  import MingaAgent.ArtifactRuntimeCase, only: [start_artifact_runtime: 1]

  alias Minga.Events
  alias MingaAgent.DraftSnapshot
  alias MingaAgent.Session.Continuation
  alias MingaAgent.SessionCatalog
  alias MingaAgent.SessionCatalog.ChangedEvent
  alias MingaAgent.SessionStore
  alias MingaAgent.TurnUsage
  alias MingaEditor.RenderModel.UI.SessionsSidebarBuilder

  setup do
    dir = Minga.Test.TempDir.create!()
    sessions_dir = SessionStore.sessions_dir(dir)
    File.mkdir_p!(sessions_dir)
    %{dir: dir, sessions_dir: sessions_dir}
  end

  defp start_isolated_catalog(opts \\ []) do
    id = System.unique_integer([:positive])
    name = :"session_catalog_test_#{id}"
    events = :"session_catalog_events_#{id}"
    start_supervised!({Events, name: events}, id: {:events, id})

    catalog_opts =
      opts
      |> Keyword.put_new(:name, name)
      |> Keyword.put_new(:events_registry, events)
      |> Keyword.put_new(:default_dirs, [])

    pid = start_supervised!({SessionCatalog, catalog_opts}, id: {:catalog, id})
    %{pid: pid, name: name, events: events, opts: [server: name, table: name]}
  end

  defp draft(text) do
    %DraftSnapshot{
      text: text,
      cursor: {0, String.length(text)},
      paste_blocks: [],
      attachments: []
    }
  end

  defp sample_data(id, opts) do
    ts = Keyword.get(opts, :timestamp, "2026-12-27T12:00:00Z")
    text = Keyword.get(opts, :text, "Hello from #{id}")
    messages = Keyword.get(opts, :messages, [{:user, text}, {:assistant, "Reply for #{id}"}])

    %{
      id: id,
      timestamp: ts,
      last_message_at: Keyword.get(opts, :last_message_at, ts),
      title: Keyword.get(opts, :title, text),
      model_name: Keyword.get(opts, :model_name, "claude-sonnet-4"),
      provider_name: Keyword.get(opts, :provider_name, "native"),
      messages: messages,
      usage: TurnUsage.new(),
      continuation: Continuation.new()
    }
  end

  defp write_raw_session(sessions_dir, id, text, opts \\ []) do
    ts = Keyword.get(opts, :last_message_at, "2026-12-27T12:00:00Z")

    record = %{
      "version" => 6,
      "id" => id,
      "timestamp" => ts,
      "last_message_at" => ts,
      "title" => text,
      "model_name" => Keyword.get(opts, :model_name, "claude-sonnet-4"),
      "provider_name" => Keyword.get(opts, :provider_name, "native"),
      "messages" => [
        %{"type" => "user", "text" => text},
        %{"type" => "assistant", "text" => "ok"}
      ],
      "message_ids" => [1, 2],
      "usage" => %{
        "input" => 0,
        "output" => 0,
        "cache_read" => 0,
        "cache_write" => 0,
        "cost" => 0.0
      },
      "continuation" => %{
        "version" => 1,
        "provider_messages" => [],
        "boundaries" => []
      }
    }

    path = Path.join(sessions_dir, "#{id}.json")
    tmp = path <> ".tmp"
    File.write!(tmp, JSON.encode!(record))
    File.rename!(tmp, path)
    path
  end

  defp tracking_reader(test_pid) do
    fn path, mtime ->
      send(test_pid, {:read_entry, Path.basename(path)})
      SessionStore.read_catalog_entry(path, mtime)
    end
  end

  describe "atomic ETS row and epoch contract" do
    test "stores one atomic row per directory and reads version via lookup_element", %{
      dir: dir,
      sessions_dir: sessions_dir
    } do
      cat = start_isolated_catalog()
      assert SessionCatalog.version(dir, cat.opts) == nil
      assert SessionCatalog.snapshot(dir, cat.opts) == {nil, []}
      assert SessionCatalog.recoverable_snapshot(dir, cat.opts) == {nil, []}

      write_raw_session(sessions_dir, "s1", "First")
      normalized = SessionCatalog.normalize_dir(dir)

      assert {{epoch, 1} = ver,
              %{sessions: [%{id: "s1"}], recoverable: [{:conversation, %{id: "s1"}}]}} =
               SessionCatalog.reconcile(dir, cat.opts)

      assert is_integer(epoch) and epoch > 0 and epoch <= 0xFFFFFFFFFFFFFFFF
      assert SessionCatalog.version(dir, cat.opts) == ver
      assert {^ver, [%{id: "s1"}]} = SessionCatalog.snapshot(dir, cat.opts)

      assert {^ver, [{:conversation, %{id: "s1"}}]} =
               SessionCatalog.recoverable_snapshot(dir, cat.opts)

      # Single ETS row only, no split {:version, dir} or {:entries, dir} keys.
      assert [
               {^normalized, ^ver,
                %{sessions: [%{id: "s1"}], recoverable: [{:conversation, %{id: "s1"}}]}}
             ] =
               :ets.tab2list(cat.name)
    end

    test "allocates a fresh non-zero 64-bit random epoch on restart", %{
      dir: dir,
      sessions_dir: sessions_dir
    } do
      id = System.unique_integer([:positive])
      name = :"session_catalog_restart_#{id}"
      events = :"session_catalog_restart_events_#{id}"
      start_supervised!({Events, name: events}, id: {:events, id})

      sup_id = :"session_catalog_sup_#{id}"
      child_spec = {SessionCatalog, [name: name, events_registry: events, default_dirs: []]}

      sup =
        start_supervised!(%{
          id: sup_id,
          start:
            {Supervisor, :start_link, [[child_spec], [strategy: :one_for_one, name: sup_id]]},
          type: :supervisor
        })

      write_raw_session(sessions_dir, "restart-1", "Before restart")
      opts = [server: name, table: name]

      assert {{epoch1, 1}, _} = SessionCatalog.reconcile(dir, opts)
      assert epoch1 > 0 and epoch1 <= 0xFFFFFFFFFFFFFFFF

      assert :ok = Supervisor.terminate_child(sup, SessionCatalog)
      assert {:ok, _new_pid} = Supervisor.restart_child(sup, SessionCatalog)

      assert {{epoch2, 1}, %{sessions: [%{id: "restart-1"}]}} =
               SessionCatalog.reconcile(dir, opts)

      assert epoch2 > 0 and epoch2 <= 0xFFFFFFFFFFFFFFFF
      assert epoch2 != epoch1
    end
  end

  describe "stat-based reconciliation" do
    test "does not re-read unchanged files and catches same-second identical-size atomic replace via inode",
         %{dir: dir, sessions_dir: sessions_dir} do
      cat = start_isolated_catalog(read_entry: tracking_reader(self()))
      Events.subscribe(:session_catalog_changed, cat.events)
      normalized = SessionCatalog.normalize_dir(dir)

      path_a = write_raw_session(sessions_dir, "a", "Title AAA")
      _path_b = write_raw_session(sessions_dir, "b", "Title BBB")

      assert {{epoch, 1}, %{sessions: sessions}} = SessionCatalog.reconcile(dir, cat.opts)
      assert Enum.map(sessions, & &1.id) |> Enum.sort() == ["a", "b"]
      assert_receive {:read_entry, "a.json"}
      assert_receive {:read_entry, "b.json"}

      assert_receive {:minga_event, :session_catalog_changed,
                      %ChangedEvent{dir: ^normalized, epoch: ^epoch, revision: 1}}

      # Reconciling again with no changes reads zero files and emits no event.
      assert {{^epoch, 1}, _} = SessionCatalog.reconcile(dir, cat.opts)
      refute_received {:read_entry, _}
      refute_received {:minga_event, :session_catalog_changed, _}

      # Same-second atomic replace with identical byte size changes inode.
      original_bytes = File.read!(path_a)
      replaced_bytes = String.replace(original_bytes, "Title AAA", "Title XXX")
      assert byte_size(original_bytes) == byte_size(replaced_bytes)

      tmp = path_a <> ".tmp"
      File.write!(tmp, replaced_bytes)
      File.rename!(tmp, path_a)

      assert {{^epoch, 2}, %{sessions: updated}} = SessionCatalog.reconcile(dir, cat.opts)
      assert_receive {:read_entry, "a.json"}
      refute_received {:read_entry, "b.json"}
      assert Enum.find(updated, &(&1.id == "a")).title == "Title XXX"

      assert_receive {:minga_event, :session_catalog_changed,
                      %ChangedEvent{dir: ^normalized, epoch: ^epoch, revision: 2}}
    end

    test "caches corrupt JSON file stamps so unchanged corrupt files are not re-read", %{
      dir: dir,
      sessions_dir: sessions_dir
    } do
      cat = start_isolated_catalog(read_entry: tracking_reader(self()))
      File.write!(Path.join(sessions_dir, "corrupt.json"), "{not json")

      assert {{epoch, 0}, %{sessions: [], recoverable: []}} =
               SessionCatalog.reconcile(dir, cat.opts)

      assert_receive {:read_entry, "corrupt.json"}
      refute_received {:minga_event, :session_catalog_changed, _}

      assert {{^epoch, 0}, %{sessions: [], recoverable: []}} =
               SessionCatalog.reconcile(dir, cat.opts)

      refute_received {:read_entry, _}
    end

    test "skips legacy JSON records with malformed metadata, retains healthy rows, and caches damaged stamps",
         %{dir: dir, sessions_dir: sessions_dir} do
      cat = start_isolated_catalog(read_entry: tracking_reader(self()))
      write_raw_session(sessions_dir, "healthy", "Healthy session")

      bad_messages_path = Path.join(sessions_dir, "bad-messages.json")

      File.write!(
        bad_messages_path,
        JSON.encode!(%{
          "version" => 2,
          "id" => "bad-messages",
          "timestamp" => "2026-12-27T12:00:00Z",
          "messages" => "not-a-list"
        })
      )

      bad_entry_path = Path.join(sessions_dir, "bad-entry.json")

      File.write!(
        bad_entry_path,
        JSON.encode!(%{
          "version" => 2,
          "id" => "bad-entry",
          "timestamp" => "2026-12-27T12:00:00Z",
          "messages" => [123, %{"type" => "user", "text" => 456, "data" => "not-a-map"}]
        })
      )

      assert {{epoch, 1}, %{sessions: [%{id: "healthy"}]}} =
               SessionCatalog.reconcile(dir, cat.opts)

      assert_receive {:read_entry, "healthy.json"}
      assert_receive {:read_entry, "bad-messages.json"}
      assert_receive {:read_entry, "bad-entry.json"}

      # Second reconcile does not re-read either damaged record.
      assert {{^epoch, 1}, %{sessions: [%{id: "healthy"}]}} =
               SessionCatalog.reconcile(dir, cat.opts)

      refute_received {:read_entry, _}
    end

    test "tolerates non-binary message text and malformed message data inside valid message lists",
         %{dir: dir, sessions_dir: sessions_dir} do
      cat = start_isolated_catalog()

      File.write!(
        Path.join(sessions_dir, "odd-fields.json"),
        JSON.encode!(%{
          "version" => 2,
          "id" => "odd-fields",
          "timestamp" => "2026-12-27T12:00:00Z",
          "messages" => [
            %{"type" => "user", "text" => 123, "data" => "oops"},
            %{"type" => "assistant", "text" => "still readable"}
          ]
        })
      )

      assert {{_epoch, 1}, %{sessions: [meta]}} = SessionCatalog.reconcile(dir, cat.opts)
      assert meta.id == "odd-fields"
      assert meta.recent_messages == "still readable"
      assert meta.cost == 0.0
    end

    test "removes externally deleted files without re-reading surviving files", %{
      dir: dir,
      sessions_dir: sessions_dir
    } do
      cat = start_isolated_catalog(read_entry: tracking_reader(self()))
      path_a = write_raw_session(sessions_dir, "a", "Keep me")
      path_b = write_raw_session(sessions_dir, "b", "Delete me")

      assert {{epoch, 1}, _} = SessionCatalog.reconcile(dir, cat.opts)
      assert_receive {:read_entry, "a.json"}
      assert_receive {:read_entry, "b.json"}

      File.rm!(path_b)
      assert File.exists?(path_a)

      assert {{^epoch, 2}, %{sessions: [%{id: "a"}]}} = SessionCatalog.reconcile(dir, cat.opts)
      refute_received {:read_entry, _}
    end

    test "notify_file_changed with unchanged visible metadata refreshes stamp without bumping revision",
         %{dir: dir, sessions_dir: sessions_dir} do
      cat = start_isolated_catalog(read_entry: tracking_reader(self()))
      Events.subscribe(:session_catalog_changed, cat.events)

      path = write_raw_session(sessions_dir, "same", "Same title")

      assert {{epoch, 1}, %{sessions: [meta], recoverable: [recovery]}} =
               SessionCatalog.reconcile(dir, cat.opts)

      assert_receive {:read_entry, "same.json"}

      assert_receive {:minga_event, :session_catalog_changed,
                      %ChangedEvent{epoch: ^epoch, revision: 1}}

      # Rewrite file with different inode/size (e.g. extra whitespace), notify same metadata.
      tmp = path <> ".tmp"
      File.write!(tmp, File.read!(path) <> "   ")
      File.rename!(tmp, path)

      assert :ok = SessionCatalog.notify_file_changed(path, {meta, recovery}, cat.opts)
      assert SessionCatalog.version(dir, cat.opts) == {epoch, 1}
      refute_received {:minga_event, :session_catalog_changed, _}
      refute_received {:read_entry, _}

      # Reconcile sees refreshed stamp and does not re-read.
      assert {{^epoch, 1}, _} = SessionCatalog.reconcile(dir, cat.opts)
      refute_received {:read_entry, _}
    end

    test "bounds oversized external metadata fields", %{dir: dir, sessions_dir: sessions_dir} do
      huge_title = String.duplicate("T", 1_000)
      huge_model = String.duplicate("M", 500)
      huge_provider = String.duplicate("P", 500)

      write_raw_session(sessions_dir, "huge", huge_title,
        model_name: huge_model,
        provider_name: huge_provider
      )

      assert [meta] = SessionStore.list(dir)
      assert String.length(meta.title) <= 256
      assert String.length(meta.preview) <= 80
      assert String.length(meta.recent_messages) <= 240
      assert String.length(meta.model_name) <= 128
      assert String.length(meta.provider_name) <= 128
    end
  end

  describe "SessionStore write-before-notify integration" do
    test "save, rename, archive, restore, and delete update the live catalog immediately", %{
      dir: dir
    } do
      normalized = SessionCatalog.normalize_dir(dir)
      Events.subscribe(:session_catalog_changed)

      on_exit(fn -> Events.unsubscribe(:session_catalog_changed) end)

      data = sample_data("flow-1", text: "Initial title")
      assert :ok = SessionStore.save(data, dir)

      assert_receive {:minga_event, :session_catalog_changed,
                      %ChangedEvent{dir: ^normalized, revision: rev1}}

      assert rev1 >= 1

      assert [%{id: "flow-1", title: "Initial title", archived?: false}] =
               SessionsSidebarBuilder.load_saved_sessions(config_dir: dir)

      assert {:ok, "Renamed"} = SessionStore.rename_conversation("flow-1", "Renamed", dir, [])

      assert_receive {:minga_event, :session_catalog_changed,
                      %ChangedEvent{dir: ^normalized, revision: rev2}}

      assert rev2 == rev1 + 1

      assert [%{id: "flow-1", title: "Renamed", custom_title: "Renamed"}] =
               SessionsSidebarBuilder.load_saved_sessions(config_dir: dir)

      assert :ok = SessionStore.set_archived("flow-1", true, dir, [])

      assert_receive {:minga_event, :session_catalog_changed,
                      %ChangedEvent{dir: ^normalized, revision: rev3}}

      assert rev3 == rev2 + 1

      assert [%{id: "flow-1", archived?: true}] =
               SessionsSidebarBuilder.load_saved_sessions(config_dir: dir)

      assert :ok = SessionStore.set_archived("flow-1", false, dir, [])

      assert_receive {:minga_event, :session_catalog_changed,
                      %ChangedEvent{dir: ^normalized, revision: rev4}}

      assert rev4 == rev3 + 1

      assert [%{id: "flow-1", archived?: false}] =
               SessionsSidebarBuilder.load_saved_sessions(config_dir: dir)

      assert :ok = SessionStore.delete("flow-1", dir)

      assert_receive {:minga_event, :session_catalog_changed,
                      %ChangedEvent{dir: ^normalized, revision: rev5}}

      assert rev5 == rev4 + 1
      assert [] = SessionsSidebarBuilder.load_saved_sessions(config_dir: dir)
    end

    test "does not notify catalog when rename fails before commit", %{dir: dir} do
      normalized = SessionCatalog.normalize_dir(dir)
      runtime = start_artifact_runtime(Minga.Test.TempDir.create!())
      data = sample_data("fail-1", text: "Original")
      assert :ok = SessionStore.save(data, dir, artifact_runtime: runtime)
      version_before = SessionCatalog.version(dir)

      Events.subscribe(:session_catalog_changed)
      on_exit(fn -> Events.unsubscribe(:session_catalog_changed) end)

      fault = %{before_session_snapshot_rename: {:error, :disk_full}}

      assert {:error, :disk_full} =
               SessionStore.save(%{data | title: "New"}, dir,
                 artifact_runtime: runtime,
                 fault_injector: fault
               )

      assert SessionCatalog.version(dir) == version_before
      refute_received {:minga_event, :session_catalog_changed, %ChangedEvent{dir: ^normalized}}
    end

    test "saving in an unreconciled directory preserves pre-existing sibling sessions", %{
      dir: dir,
      sessions_dir: sessions_dir
    } do
      write_raw_session(sessions_dir, "existing", "Pre-existing session")
      assert SessionCatalog.version(dir) == nil

      assert :ok = SessionStore.save(sample_data("new-one", text: "Newly saved"), dir)

      ids =
        SessionsSidebarBuilder.load_saved_sessions(config_dir: dir)
        |> Enum.map(& &1.id)
        |> Enum.sort()

      assert ids == ["existing", "new-one"]
    end

    test "draft-only presentation autosaves on active conversation skip catalog revisions", %{
      dir: dir
    } do
      normalized = SessionCatalog.normalize_dir(dir)
      data = sample_data("draft-conv", text: "Active chat")
      assert :ok = SessionStore.save(data, dir)
      version_after_save = SessionCatalog.version(dir)

      Events.subscribe(:session_catalog_changed)
      on_exit(fn -> Events.unsubscribe(:session_catalog_changed) end)

      draft1 = draft("Typing a draft...")
      draft2 = draft("Typing a longer draft message...")

      assert {:ok, 1} = SessionStore.save_presentation("draft-conv", 0, draft1, dir)
      assert {:ok, 2} = SessionStore.save_presentation("draft-conv", 1, draft2, dir)
      assert {:ok, 3} = SessionStore.save_presentation("draft-conv", 2, nil, dir)

      assert SessionCatalog.version(dir) == version_after_save
      refute_received {:minga_event, :session_catalog_changed, %ChangedEvent{dir: ^normalized}}

      # Reconciling afterwards still sees no revision bump because the stamp was refreshed.
      assert SessionStore.list(dir) |> Enum.map(& &1.id) == ["draft-conv"]
      assert SessionCatalog.version(dir) == version_after_save
    end

    test "draft-only records appear in list_recoverable only while holding a draft", %{dir: dir} do
      normalized = SessionCatalog.normalize_dir(dir)
      Events.subscribe(:session_catalog_changed)
      on_exit(fn -> Events.unsubscribe(:session_catalog_changed) end)

      assert {:ok, 1} =
               SessionStore.save_presentation("only-draft", 0, draft("Hello"), dir)

      assert [{:draft_only, "only-draft", _ts}] = SessionStore.list_recoverable(dir)
      assert [] = SessionStore.list(dir)

      assert_receive {:minga_event, :session_catalog_changed,
                      %ChangedEvent{dir: ^normalized, epoch: epoch, revision: rev1}}

      # Updating draft text keeps it listed; revision bumps only if POSIX mtime advanced.
      assert {:ok, 2} =
               SessionStore.save_presentation("only-draft", 1, draft("Hello world"), dir)

      assert [{:draft_only, "only-draft", _ts}] = SessionStore.list_recoverable(dir)
      {^epoch, rev_after_edit} = SessionCatalog.version(dir)

      if rev_after_edit != rev1 do
        assert rev_after_edit == rev1 + 1

        assert_receive {:minga_event, :session_catalog_changed,
                        %ChangedEvent{dir: ^normalized, epoch: ^epoch, revision: ^rev_after_edit}}
      else
        refute_received {:minga_event, :session_catalog_changed,
                         %ChangedEvent{dir: ^normalized, epoch: ^epoch}}
      end

      # Clearing draft removes the entry from list_recoverable.
      assert {:ok, 3} = SessionStore.save_presentation("only-draft", 2, nil, dir)

      assert_receive {:minga_event, :session_catalog_changed,
                      %ChangedEvent{dir: ^normalized, epoch: ^epoch, revision: rev2}}

      assert rev2 == rev_after_edit + 1
      assert [] = SessionStore.list_recoverable(dir)
    end

    test "editing an older draft-only record refreshes its recovery timestamp and reorders it first",
         %{dir: dir, sessions_dir: sessions_dir} do
      normalized = SessionCatalog.normalize_dir(dir)
      older_path = Path.join(sessions_dir, "draft-older.json")
      newer_path = Path.join(sessions_dir, "draft-newer.json")

      assert {:ok, 1} =
               SessionStore.save_presentation("draft-older", 0, draft("Older draft"), dir)

      assert {:ok, 1} =
               SessionStore.save_presentation("draft-newer", 0, draft("Newer draft"), dir)

      now_posix = System.os_time(:second)
      old_posix = now_posix - 120
      File.touch!(older_path, old_posix)
      File.touch!(newer_path, now_posix - 10)

      assert [{:draft_only, "draft-newer", newer_ts}, {:draft_only, "draft-older", older_ts}] =
               SessionStore.list_recoverable(dir)

      assert older_ts < newer_ts
      {_epoch, rev_before} = SessionCatalog.version(dir)

      Events.subscribe(:session_catalog_changed)
      on_exit(fn -> Events.unsubscribe(:session_catalog_changed) end)

      # Editing the older draft writes a current mtime and moves it above the newer draft.
      assert {:ok, 2} =
               SessionStore.save_presentation("draft-older", 1, draft("Older draft edited"), dir)

      assert_receive {:minga_event, :session_catalog_changed,
                      %ChangedEvent{dir: ^normalized, revision: rev_after}}

      assert rev_after == rev_before + 1

      assert [{:draft_only, "draft-older", updated_ts}, {:draft_only, "draft-newer", ^newer_ts}] =
               SessionStore.list_recoverable(dir)

      assert updated_ts > newer_ts
      assert updated_ts > older_ts
    end

    test "refresh_stamp on a draft-only record skips revision bumps when mtime is unchanged", %{
      dir: dir,
      sessions_dir: sessions_dir
    } do
      cat = start_isolated_catalog(read_entry: tracking_reader(self()))
      Events.subscribe(:session_catalog_changed, cat.events)

      path = Path.join(sessions_dir, "draft-same-sec.json")
      fixed_mtime = System.os_time(:second) - 30
      ts = fixed_mtime |> DateTime.from_unix!() |> DateTime.to_iso8601()

      File.write!(path, "{}")
      File.touch!(path, fixed_mtime)

      assert :ok =
               SessionCatalog.notify_file_changed(
                 path,
                 {nil, {:draft_only, "draft-same-sec", ts}},
                 cat.opts
               )

      assert_receive {:minga_event, :session_catalog_changed,
                      %ChangedEvent{epoch: epoch, revision: 1}}

      # Rewrite with a new inode at the exact same POSIX mtime; no revision bump or decode.
      tmp = path <> ".tmp"
      File.write!(tmp, "{ }")
      File.touch!(tmp, fixed_mtime)
      File.rename!(tmp, path)

      assert :ok = SessionCatalog.refresh_stamp(path, cat.opts)
      assert SessionCatalog.version(dir, cat.opts) == {epoch, 1}
      refute_received {:minga_event, :session_catalog_changed, _}
      refute_received {:read_entry, _}

      # Advancing mtime bumps revision and updates timestamp with zero decode.
      newer_mtime = fixed_mtime + 20
      expected_ts = newer_mtime |> DateTime.from_unix!() |> DateTime.to_iso8601()
      File.touch!(path, newer_mtime)

      assert :ok = SessionCatalog.refresh_stamp(path, cat.opts)

      assert_receive {:minga_event, :session_catalog_changed,
                      %ChangedEvent{epoch: ^epoch, revision: 2}}

      assert {{^epoch, 2}, [{:draft_only, "draft-same-sec", ^expected_ts}]} =
               SessionCatalog.recoverable_snapshot(dir, cat.opts)

      refute_received {:read_entry, _}
    end

    test "never-prompted conversation enters and leaves list_recoverable with its draft", %{
      dir: dir
    } do
      data = sample_data("empty-turns", messages: [{:system, "Session started", :info}])
      assert :ok = SessionStore.save(data, dir)
      assert [%{id: "empty-turns", turn_count: 0}] = SessionStore.list(dir)
      assert [] = SessionStore.list_recoverable(dir)

      assert {:ok, 1} =
               SessionStore.save_presentation("empty-turns", 0, draft("Unsent"), dir)

      assert [{:conversation, %{id: "empty-turns"}}] = SessionStore.list_recoverable(dir)

      assert {:ok, 2} = SessionStore.save_presentation("empty-turns", 1, nil, dir)
      assert [] = SessionStore.list_recoverable(dir)
    end

    test "SessionsSidebarBuilder.load_saved_sessions reads ETS snapshot with zero disk access", %{
      dir: dir,
      sessions_dir: sessions_dir
    } do
      assert :ok = SessionStore.save(sample_data("cached-1", text: "In ETS"), dir)
      # Remove the backing directory entirely to prove snapshot/1 performs zero disk I/O.
      File.rm_rf!(sessions_dir)

      assert [%{id: "cached-1", title: "In ETS"}] =
               SessionsSidebarBuilder.load_saved_sessions(config_dir: dir)
    end
  end
end
