defmodule MingaAgent.RemoteAPI.CatalogSubscriberTest do
  use ExUnit.Case, async: true

  alias Minga.Events
  alias Minga.Test.Call
  alias Minga.Test.HandledObserver
  alias MingaAgent.RemoteAPI
  alias MingaAgent.SessionCatalog
  alias MingaAgent.SessionCatalog.ChangedEvent
  alias MingaAgent.SessionStore

  setup do
    dir = Minga.Test.TempDir.create!()
    sessions_dir = SessionStore.sessions_dir(dir)
    File.mkdir_p!(sessions_dir)
    %{dir: dir, sessions_dir: sessions_dir}
  end

  defp start_isolated_catalog(opts \\ []) do
    id = System.unique_integer([:positive])
    name = :"catalog_sub_test_#{id}"
    events = :"catalog_sub_events_#{id}"
    start_supervised!({Events, name: events}, id: {:events, id})

    catalog_opts =
      opts
      |> Keyword.put_new(:name, name)
      |> Keyword.put_new(:events_registry, events)
      |> Keyword.put_new(:default_dirs, [])

    pid = start_supervised!({SessionCatalog, catalog_opts}, id: {:catalog, id})
    %{pid: pid, name: name, events: events, opts: [server: name, table: name]}
  end

  defp subscribe(dir, cat, extra_opts \\ []) do
    opts =
      [
        config_dir: dir,
        events_registry: cat.events,
        catalog_opts: cat.opts
      ]
      |> Keyword.merge(extra_opts)

    RemoteAPI.subscribe_catalog(self(), opts)
  end

  defp touch_file(sessions_dir, id) do
    path = Path.join(sessions_dir, "#{id}.json")
    File.write!(path, "{}")
    path
  end

  defp meta(id, opts \\ []) do
    ts = Keyword.get(opts, :last_message_at, "2026-12-27T12:00:00Z")

    %{
      id: id,
      timestamp: ts,
      last_message_at: ts,
      title: Keyword.get(opts, :title, "Session #{id}"),
      custom_title: Keyword.get(opts, :custom_title),
      model_name: "claude-sonnet-4",
      provider_name: "native",
      preview: Keyword.get(opts, :preview, "hello"),
      recent_messages: "",
      message_count: Keyword.get(opts, :message_count, 2),
      turn_count: Keyword.get(opts, :turn_count, 1),
      cost: 0.0,
      archived?: Keyword.get(opts, :archived?, false),
      project_path: nil,
      continuation_kind: :lossless
    }
  end

  defp notify_upsert(sessions_dir, cat, entry_meta) do
    path = touch_file(sessions_dir, entry_meta.id)

    :ok =
      SessionCatalog.notify_file_changed(
        path,
        {entry_meta, {:conversation, entry_meta}},
        cat.opts
      )

    path
  end

  defp notify_delete(path, cat) do
    File.rm(path)
    :ok = SessionCatalog.notify_file_deleted(path, cat.opts)
  end

  defp await_catalog_event(%{pid: pid}, config_dir, epoch, revision) do
    dir = SessionCatalog.normalize_dir(config_dir)

    assert_receive {:handled, ^pid,
                    {:minga_event, :session_catalog_changed,
                     %ChangedEvent{dir: ^dir, epoch: ^epoch, revision: ^revision}}, _state}
  end

  defp unsubscribe_and_wait(%{pid: pid} = subscription) do
    monitor = Process.monitor(pid)
    :ok = RemoteAPI.unsubscribe_catalog(subscription)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}
  end

  describe "initial snapshot and validation" do
    test "returns the initial {epoch, rev, entries} snapshot on subscribe", %{
      dir: dir,
      sessions_dir: sessions_dir
    } do
      cat = start_isolated_catalog()
      s1 = meta("s1", last_message_at: "2026-12-27T12:00:00Z")
      s2 = meta("s2", last_message_at: "2026-12-27T12:05:00Z")
      notify_upsert(sessions_dir, cat, s1)
      notify_upsert(sessions_dir, cat, s2)

      assert {:ok, sub, {epoch, rev, entries}} = subscribe(dir, cat)
      on_exit(fn -> RemoteAPI.unsubscribe_catalog(sub) end)

      assert {^epoch, ^rev} = SessionCatalog.version(dir, cat.opts)
      assert entries == [s2, s1]
      refute_received {:remote_catalog_snapshot, _, _}
      refute_received {:remote_catalog_delta, _, _}
    end

    test "returns nil while catalog is unavailable and pushes snapshot once catalog publishes", %{
      dir: dir,
      sessions_dir: sessions_dir
    } do
      id = System.unique_integer([:positive])
      name = :"catalog_delayed_#{id}"
      events = :"catalog_delayed_events_#{id}"
      start_supervised!({Events, name: events}, id: {:delayed_events, id})
      cat = %{name: name, events: events, opts: [server: name, table: name]}

      assert {:ok, %{ref: ref} = sub, nil} = subscribe(dir, cat)
      on_exit(fn -> RemoteAPI.unsubscribe_catalog(sub) end)

      start_supervised!(
        {SessionCatalog, [name: name, events_registry: events, default_dirs: []]},
        id: {:delayed_catalog, id}
      )

      s1 = meta("s1")
      notify_upsert(sessions_dir, cat, s1)

      assert_receive {:remote_catalog_snapshot, ^ref, {epoch, 1, [^s1]}}
      assert is_integer(epoch) and epoch > 0
      assert :ok = RemoteAPI.ack_catalog(sub, epoch, 1)
    end

    test "reconciles an unpublished empty directory to {epoch, 0, []} and streams the first save",
         %{dir: dir, sessions_dir: sessions_dir} do
      cat = start_isolated_catalog()

      assert {:ok, %{ref: ref} = sub, {epoch, 0, []}} = subscribe(dir, cat)
      on_exit(fn -> RemoteAPI.unsubscribe_catalog(sub) end)

      s1 = meta("s1")
      notify_upsert(sessions_dir, cat, s1)

      assert_receive {:remote_catalog_delta, ^ref, {^epoch, 1, [^s1], []}}
      assert :ok = RemoteAPI.ack_catalog(sub, epoch, 1)
    end

    test "rejects invalid max_dirty_ids, cursor, and ack arguments", %{dir: dir} do
      cat = start_isolated_catalog()

      assert {:error, :invalid_max_dirty_ids} = subscribe(dir, cat, max_dirty_ids: 0)
      assert {:error, :invalid_max_dirty_ids} = subscribe(dir, cat, max_dirty_ids: -5)
      assert {:error, :invalid_cursor} = subscribe(dir, cat, last_epoch: 123, last_rev: nil)
      assert {:error, :invalid_cursor} = subscribe(dir, cat, last_epoch: 0, last_rev: 0)
      assert {:error, :invalid_cursor} = subscribe(dir, cat, last_epoch: 1, last_rev: -1)
      assert {:error, :invalid_ack} = RemoteAPI.ack_catalog(:bad, 1, 0)
      assert {:error, :invalid_ack} = RemoteAPI.ack_catalog(self(), 0, 0)
    end

    test "rejects ack and resync calls with a mismatched subscription ref", %{dir: dir} do
      cat = start_isolated_catalog()
      assert {:ok, sub, {_epoch, 0, []}} = subscribe(dir, cat)
      on_exit(fn -> RemoteAPI.unsubscribe_catalog(sub) end)

      wrong = %{pid: sub.pid, ref: make_ref()}
      assert {:error, :invalid_subscription} = RemoteAPI.ack_catalog(wrong, 1, 1)
      assert {:error, :invalid_subscription} = RemoteAPI.resync_catalog(wrong)
    end
  end

  describe "save, rename, archive, and delete deltas" do
    test "delivers compact upserts and deleted_ids deltas for each lifecycle mutation", %{
      dir: dir,
      sessions_dir: sessions_dir
    } do
      cat = start_isolated_catalog()
      s1 = meta("s1", title: "Original", archived?: false)
      path1 = notify_upsert(sessions_dir, cat, s1)

      assert {:ok, %{ref: ref} = sub, {epoch, 1, [^s1]}} = subscribe(dir, cat)
      on_exit(fn -> RemoteAPI.unsubscribe_catalog(sub) end)

      s2 = meta("s2", title: "Second", last_message_at: "2026-12-27T12:01:00Z")
      path2 = notify_upsert(sessions_dir, cat, s2)
      assert_receive {:remote_catalog_delta, ^ref, {^epoch, 2, [^s2], []}}
      assert :ok = RemoteAPI.ack_catalog(sub, epoch, 2)

      s1_renamed = %{s1 | custom_title: "Renamed"}
      notify_upsert(sessions_dir, cat, s1_renamed)
      assert_receive {:remote_catalog_delta, ^ref, {^epoch, 3, [^s1_renamed], []}}
      assert :ok = RemoteAPI.ack_catalog(sub, epoch, 3)

      s1_archived = %{s1_renamed | archived?: true}
      notify_upsert(sessions_dir, cat, s1_archived)
      assert_receive {:remote_catalog_delta, ^ref, {^epoch, 4, [^s1_archived], []}}
      assert :ok = RemoteAPI.ack_catalog(sub, epoch, 4)

      notify_delete(path2, cat)
      assert_receive {:remote_catalog_delta, ^ref, {^epoch, 5, [], ["s2"]}}
      assert :ok = RemoteAPI.ack_catalog(sub, epoch, 5)

      notify_delete(path1, cat)
      assert_receive {:remote_catalog_delta, ^ref, {^epoch, 6, [], ["s1"]}}
      assert :ok = RemoteAPI.ack_catalog(sub, epoch, 6)
    end
  end

  describe "credit gating and coalescing" do
    test "keeps at most one delta in flight and coalesces 20 rapid mutations into one post-ack delta",
         %{dir: dir, sessions_dir: sessions_dir} do
      cat = start_isolated_catalog()
      s1 = meta("s1", title: "v0")
      s2 = meta("s2", title: "keep-me")
      notify_upsert(sessions_dir, cat, s1)
      path2 = notify_upsert(sessions_dir, cat, s2)

      assert {:ok, %{ref: ref} = sub, {epoch, 2, _entries}} = subscribe(dir, cat)
      on_exit(fn -> RemoteAPI.unsubscribe_catalog(sub) end)

      # First mutation uses the single credit slot.
      s1_v1 = %{s1 | title: "v1"}
      notify_upsert(sessions_dir, cat, s1_v1)
      assert_receive {:remote_catalog_delta, ^ref, {^epoch, 3, [^s1_v1], []}}

      # Perform 20 rapid mutations across s1, s3, and s2 while rev 3 is still unacked.
      hook = HandledObserver.observe(sub.pid)

      for i <- 2..19 do
        notify_upsert(sessions_dir, cat, %{s1 | title: "v#{i}"})
      end

      s3 = meta("s3", title: "created-in-flight", last_message_at: "2026-12-27T12:10:00Z")
      notify_upsert(sessions_dir, cat, s3)
      notify_delete(path2, cat)

      await_catalog_event(sub, dir, epoch, 23)
      HandledObserver.unobserve(sub.pid, hook)

      # Strictly at most one delta in flight: nothing else has arrived before ack.
      refute_received {:remote_catalog_delta, _, _}
      refute_received {:remote_catalog_snapshot, _, _}

      assert :ok = RemoteAPI.ack_catalog(sub, epoch, 3)

      s1_final = %{s1 | title: "v19"}
      assert_receive {:remote_catalog_delta, ^ref, {^epoch, 23, upserts, ["s2"]}}
      assert upserts == [s3, s1_final]

      refute_received {:remote_catalog_delta, _, _}
      refute_received {:remote_catalog_snapshot, _, _}
    end

    test "sends no follow-up delta when in-flight mutations cancel back to baseline", %{
      dir: dir,
      sessions_dir: sessions_dir
    } do
      cat = start_isolated_catalog()
      s1 = meta("s1", title: "original")
      notify_upsert(sessions_dir, cat, s1)

      assert {:ok, %{ref: ref} = sub, {epoch, 1, [^s1]}} = subscribe(dir, cat)
      on_exit(fn -> RemoteAPI.unsubscribe_catalog(sub) end)

      s1_v1 = %{s1 | title: "v1"}
      notify_upsert(sessions_dir, cat, s1_v1)
      assert_receive {:remote_catalog_delta, ^ref, {^epoch, 2, [^s1_v1], []}}

      # Let the relay observe v2 before reverting to v1 while rev 2 is in flight.
      hook = HandledObserver.observe(sub.pid)
      notify_upsert(sessions_dir, cat, %{s1 | title: "v2"})
      await_catalog_event(sub, dir, epoch, 3)
      notify_upsert(sessions_dir, cat, s1_v1)
      await_catalog_event(sub, dir, epoch, 4)
      HandledObserver.unobserve(sub.pid, hook)

      assert :ok = RemoteAPI.ack_catalog(sub, epoch, 2)
      refute_received {:remote_catalog_delta, _, _}
      refute_received {:remote_catalog_snapshot, _, _}
    end
  end

  describe "automatic snapshot resync" do
    test "resyncs with a full snapshot when SessionCatalog restarts with a fresh epoch while idle",
         %{dir: dir, sessions_dir: sessions_dir} do
      cat_name = :"catalog_restart_idle_#{System.unique_integer([:positive])}"
      events = :"catalog_restart_idle_events_#{System.unique_integer([:positive])}"
      start_supervised!({Events, name: events}, id: :restart_idle_events)

      s1 = meta("s1")
      s2 = meta("s2")

      read_entry = fn path, _mtime ->
        case Path.basename(path) do
          "s1.json" -> {s1, {:conversation, s1}}
          "s2.json" -> {s2, {:conversation, s2}}
          _other -> {nil, nil}
        end
      end

      child_spec =
        {SessionCatalog,
         [name: cat_name, events_registry: events, default_dirs: [], read_entry: read_entry]}

      sup =
        start_supervised!(%{
          id: :restart_idle_sup,
          start: {Supervisor, :start_link, [[child_spec], [strategy: :one_for_one]]}
        })

      cat = %{name: cat_name, events: events, opts: [server: cat_name, table: cat_name]}

      notify_upsert(sessions_dir, cat, s1)

      assert {:ok, %{ref: ref} = sub, {epoch1, 1, [^s1]}} = subscribe(dir, cat)
      on_exit(fn -> RemoteAPI.unsubscribe_catalog(sub) end)

      assert :ok = Supervisor.terminate_child(sup, SessionCatalog)
      assert {:ok, _pid} = Supervisor.restart_child(sup, SessionCatalog)

      notify_upsert(sessions_dir, cat, s2)

      assert_receive {:remote_catalog_snapshot, ^ref, {epoch2, _rev, entries}}
      assert epoch2 != epoch1
      assert Enum.map(entries, & &1.id) |> Enum.sort() == ["s1", "s2"]
    end

    test "defers fresh-epoch snapshot resync until the in-flight delta is acked", %{
      dir: dir,
      sessions_dir: sessions_dir
    } do
      cat_name = :"catalog_restart_busy_#{System.unique_integer([:positive])}"
      events = :"catalog_restart_busy_events_#{System.unique_integer([:positive])}"
      start_supervised!({Events, name: events}, id: :restart_busy_events)

      s1 = meta("s1", title: "v0")
      s1_v1 = %{s1 | title: "v1"}
      s2 = meta("s2")

      read_entry = fn path, _mtime ->
        case Path.basename(path) do
          "s1.json" -> {s1_v1, {:conversation, s1_v1}}
          "s2.json" -> {s2, {:conversation, s2}}
          _other -> {nil, nil}
        end
      end

      child_spec =
        {SessionCatalog,
         [name: cat_name, events_registry: events, default_dirs: [], read_entry: read_entry]}

      sup =
        start_supervised!(%{
          id: :restart_busy_sup,
          start: {Supervisor, :start_link, [[child_spec], [strategy: :one_for_one]]}
        })

      cat = %{name: cat_name, events: events, opts: [server: cat_name, table: cat_name]}

      notify_upsert(sessions_dir, cat, s1)

      assert {:ok, %{ref: ref} = sub, {epoch1, 1, [^s1]}} = subscribe(dir, cat)
      on_exit(fn -> RemoteAPI.unsubscribe_catalog(sub) end)

      notify_upsert(sessions_dir, cat, s1_v1)
      assert_receive {:remote_catalog_delta, ^ref, {^epoch1, 2, [^s1_v1], []}}

      hook = HandledObserver.observe(sub.pid)
      assert :ok = Supervisor.terminate_child(sup, SessionCatalog)
      assert {:ok, _pid} = Supervisor.restart_child(sup, SessionCatalog)
      notify_upsert(sessions_dir, cat, s2)
      {epoch2, 1} = SessionCatalog.version(dir, cat.opts)
      await_catalog_event(sub, dir, epoch2, 1)
      HandledObserver.unobserve(sub.pid, hook)

      refute_received {:remote_catalog_snapshot, _, _}

      assert :ok = RemoteAPI.ack_catalog(sub, epoch1, 2)
      assert_receive {:remote_catalog_snapshot, ^ref, {^epoch2, _rev, entries}}
      assert epoch2 != epoch1
      assert Enum.map(entries, & &1.id) |> Enum.sort() == ["s1", "s2"]
    end

    test "resyncs with a full snapshot on revision gap", %{dir: dir, sessions_dir: sessions_dir} do
      cat = start_isolated_catalog()
      s1 = meta("s1")
      notify_upsert(sessions_dir, cat, s1)

      assert {:ok, %{ref: ref} = sub, {epoch, 1, [^s1]}} = subscribe(dir, cat)
      on_exit(fn -> RemoteAPI.unsubscribe_catalog(sub) end)

      normalized = SessionCatalog.normalize_dir(dir)

      Events.broadcast(
        :session_catalog_changed,
        %ChangedEvent{dir: normalized, epoch: epoch, revision: 5},
        cat.events
      )

      assert_receive {:remote_catalog_snapshot, ^ref, {^epoch, 1, [^s1]}}
    end

    test "resyncs with a full snapshot when coalesced dirty IDs exceed max_dirty_ids", %{
      dir: dir,
      sessions_dir: sessions_dir
    } do
      cat = start_isolated_catalog()
      s0 = meta("s0", title: "initial")
      notify_upsert(sessions_dir, cat, s0)

      assert {:ok, %{ref: ref} = sub, {epoch, 1, [^s0]}} = subscribe(dir, cat, max_dirty_ids: 3)
      on_exit(fn -> RemoteAPI.unsubscribe_catalog(sub) end)

      s0_v1 = %{s0 | title: "v1"}
      notify_upsert(sessions_dir, cat, s0_v1)
      assert_receive {:remote_catalog_delta, ^ref, {^epoch, 2, [^s0_v1], []}}

      hook = HandledObserver.observe(sub.pid)

      for i <- 1..4 do
        notify_upsert(sessions_dir, cat, meta("overflow-#{i}"))
      end

      await_catalog_event(sub, dir, epoch, 6)
      HandledObserver.unobserve(sub.pid, hook)
      refute_received {:remote_catalog_delta, _, _}
      refute_received {:remote_catalog_snapshot, _, _}

      assert :ok = RemoteAPI.ack_catalog(sub, epoch, 2)
      assert_receive {:remote_catalog_snapshot, ^ref, {^epoch, 6, entries}}

      assert Enum.map(entries, & &1.id) |> Enum.sort() == [
               "overflow-1",
               "overflow-2",
               "overflow-3",
               "overflow-4",
               "s0"
             ]

      refute_received {:remote_catalog_delta, _, _}
    end

    test "reconnect with stale cursor returns a fresh snapshot and resync_catalog clears stalled gate",
         %{dir: dir, sessions_dir: sessions_dir} do
      cat = start_isolated_catalog()
      s1 = meta("s1", title: "v1")
      notify_upsert(sessions_dir, cat, s1)

      assert {:ok, sub1, {epoch, 1, [^s1]}} = subscribe(dir, cat)
      unsubscribe_and_wait(sub1)

      s1_v2 = %{s1 | title: "v2"}
      notify_upsert(sessions_dir, cat, s1_v2)

      # Reconnect presenting stale {epoch - 1, 0} and stale {epoch, 1}.
      assert {:ok, sub2, {^epoch, 2, [^s1_v2]}} =
               subscribe(dir, cat, last_epoch: max(1, epoch - 1), last_rev: 0)

      unsubscribe_and_wait(sub2)

      assert {:ok, %{ref: ref} = sub3, {^epoch, 2, [^s1_v2]}} =
               subscribe(dir, cat, last_epoch: epoch, last_rev: 1)

      on_exit(fn -> RemoteAPI.unsubscribe_catalog(sub3) end)

      # Stall credit gate with an unacked delta, then recover via resync_catalog/1.
      s1_v3 = %{s1 | title: "v3"}
      notify_upsert(sessions_dir, cat, s1_v3)
      assert_receive {:remote_catalog_delta, ^ref, {^epoch, 3, [^s1_v3], []}}

      hook = HandledObserver.observe(sub3.pid)
      s1_v4 = %{s1 | title: "v4"}
      notify_upsert(sessions_dir, cat, s1_v4)
      await_catalog_event(sub3, dir, epoch, 4)
      HandledObserver.unobserve(sub3.pid, hook)
      refute_received {:remote_catalog_delta, _, _}

      assert {:ok, {^epoch, 4, [^s1_v4]}} = RemoteAPI.resync_catalog(sub3)

      # After resync_catalog/1 resets the gate, the next mutation flows immediately.
      s1_v5 = %{s1 | title: "v5"}
      notify_upsert(sessions_dir, cat, s1_v5)
      assert_receive {:remote_catalog_delta, ^ref, {^epoch, 5, [^s1_v5], []}}
    end

    test "stale ack while idle triggers a snapshot resync while matching ack is a no-op", %{
      dir: dir,
      sessions_dir: sessions_dir
    } do
      cat = start_isolated_catalog()
      s1 = meta("s1")
      notify_upsert(sessions_dir, cat, s1)

      assert {:ok, %{ref: ref} = sub, {epoch, 1, [^s1]}} = subscribe(dir, cat)
      on_exit(fn -> RemoteAPI.unsubscribe_catalog(sub) end)

      assert :ok = RemoteAPI.ack_catalog(sub, epoch, 1)
      refute_received {:remote_catalog_snapshot, _, _}

      assert :ok = RemoteAPI.ack_catalog(sub, epoch, 0)
      assert_receive {:remote_catalog_snapshot, ^ref, {^epoch, 1, [^s1]}}
    end
  end

  describe "isolation and silence invariants" do
    test "draft-only recovery updates and other directories send zero catalog messages", %{
      dir: dir,
      sessions_dir: sessions_dir
    } do
      cat = start_isolated_catalog()
      other_dir = Minga.Test.TempDir.create!()
      other_sessions_dir = SessionStore.sessions_dir(other_dir)
      File.mkdir_p!(other_sessions_dir)

      s1 = meta("s1")
      notify_upsert(sessions_dir, cat, s1)

      assert {:ok, sub, {epoch, 1, [^s1]}} = subscribe(dir, cat)
      on_exit(fn -> RemoteAPI.unsubscribe_catalog(sub) end)

      # A draft-only file whose recovery entry changes leaves sessions untouched.
      hook = HandledObserver.observe(sub.pid)
      draft_path = touch_file(sessions_dir, "draft-only")

      :ok =
        SessionCatalog.notify_file_changed(
          draft_path,
          {nil, {:draft_only, "draft-only", "2026-12-27T12:00:00Z"}},
          cat.opts
        )

      :ok =
        SessionCatalog.notify_file_changed(
          draft_path,
          {nil, {:draft_only, "draft-only", "2026-12-27T12:01:00Z"}},
          cat.opts
        )

      # The event for the other directory follows both draft events from the same catalog.
      notify_upsert(other_sessions_dir, cat, meta("other"))

      await_catalog_event(sub, other_dir, epoch, 1)
      HandledObserver.unobserve(sub.pid, hook)
      refute_received {:remote_catalog_delta, _, _}
      refute_received {:remote_catalog_snapshot, _, _}

      # A subsequent real session change in the watched dir flows without a false revision gap.
      s1_renamed = %{s1 | custom_title: "Renamed after draft"}
      notify_upsert(sessions_dir, cat, s1_renamed)
      ref = sub.ref
      assert_receive {:remote_catalog_delta, ^ref, {^epoch, 4, [^s1_renamed], []}}
    end

    test "subscriber crash and unsubscribe stop the relay and drop its event subscription", %{
      dir: dir
    } do
      cat = start_isolated_catalog()

      {client_pid, client_ref} =
        spawn_monitor(fn ->
          receive do
            :stop -> :ok
          end
        end)

      assert {:ok, sub, {_epoch, 0, []}} =
               RemoteAPI.subscribe_catalog(client_pid,
                 config_dir: dir,
                 events_registry: cat.events,
                 catalog_opts: cat.opts
               )

      relay_mon = Process.monitor(sub.pid)

      send(client_pid, :stop)
      assert_receive {:DOWN, ^client_ref, :process, ^client_pid, :normal}
      assert_receive {:DOWN, ^relay_mon, :process, _pid, :normal}
      assert Registry.lookup(cat.events, :session_catalog_changed) == []
      assert {:error, :not_found} = RemoteAPI.ack_catalog(sub, 1, 0)

      assert {:ok, sub2, {_epoch2, 0, []}} = subscribe(dir, cat)
      relay_mon2 = Process.monitor(sub2.pid)
      assert :ok = RemoteAPI.unsubscribe_catalog(sub2)
      assert_receive {:DOWN, ^relay_mon2, :process, _pid, :normal}
      assert Registry.lookup(cat.events, :session_catalog_changed) == []
    end

    test "reconciles a persisted cold config_dir on reconnect and resync without a subsequent mutation",
         %{dir: dir, sessions_dir: sessions_dir} do
      s1 = meta("s1", title: "Persisted")
      touch_file(sessions_dir, "s1")

      read_entry = fn path, _mtime ->
        if Path.basename(path) == "s1.json", do: {s1, {:conversation, s1}}, else: {nil, nil}
      end

      cat = start_isolated_catalog(read_entry: read_entry)

      assert {:ok, sub, {epoch, 1, [^s1]}} =
               subscribe(dir, cat, last_epoch: 123, last_rev: 9)

      on_exit(fn -> RemoteAPI.unsubscribe_catalog(sub) end)
      assert is_integer(epoch) and epoch > 0

      # The cold reconciliation publication was queued on the relay before its subscribe reply.
      Call.state(sub.pid)
      refute_received {:remote_catalog_snapshot, _, _}
      refute_received {:remote_catalog_delta, _, _}

      cat_name = :"catalog_resync_cold_#{System.unique_integer([:positive])}"
      events = :"catalog_resync_cold_events_#{System.unique_integer([:positive])}"
      start_supervised!({Events, name: events}, id: :resync_cold_events)

      child_spec =
        {SessionCatalog,
         [name: cat_name, events_registry: events, default_dirs: [], read_entry: read_entry]}

      sup =
        start_supervised!(%{
          id: :resync_cold_sup,
          start: {Supervisor, :start_link, [[child_spec], [strategy: :one_for_one]]}
        })

      cold_cat = %{name: cat_name, events: events, opts: [server: cat_name, table: cat_name]}
      assert {:ok, sub2, {epoch1, 1, [^s1]}} = subscribe(dir, cold_cat)
      on_exit(fn -> RemoteAPI.unsubscribe_catalog(sub2) end)

      assert :ok = Supervisor.terminate_child(sup, SessionCatalog)
      assert {:ok, _pid} = Supervisor.restart_child(sup, SessionCatalog)

      assert {:ok, {epoch2, 1, [^s1]}} = RemoteAPI.resync_catalog(sub2)
      assert epoch2 != epoch1
    end
  end
end
