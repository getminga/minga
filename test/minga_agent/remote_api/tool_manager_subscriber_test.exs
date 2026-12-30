defmodule MingaAgent.RemoteAPI.ToolManagerSubscriberTest do
  use ExUnit.Case, async: false

  alias Minga.Events
  alias Minga.Events.ToolManagerChangedEvent
  alias Minga.Test.Call
  alias Minga.Test.HandledObserver
  alias Minga.Tool.Installation
  alias Minga.Tool.Installer.Stub
  alias Minga.Tool.Manager
  alias MingaAgent.RemoteAPI

  setup do
    id = System.unique_integer([:positive])
    events = :"tool_sub_events_#{id}"
    table = :"tool_sub_table_#{id}"
    name = :"tool_sub_manager_#{id}"
    tools_dir = Minga.Test.TempDir.create!()
    stub = Stub.new()

    start_supervised!({Events, name: events}, id: {:events, id})

    child_spec =
      {Manager,
       [
         name: name,
         table: table,
         tools_dir: tools_dir,
         events_registry: events,
         installer: {Stub, stub}
       ]}

    sup =
      start_supervised!(%{
        id: {:tool_sup, id},
        start: {Supervisor, :start_link, [[child_spec], [strategy: :one_for_one]]}
      })

    %{events: events, table: table, name: name, tools_dir: tools_dir, sup: sup, stub: stub}
  end

  defp write_receipt(tools_dir, tool_name, version) do
    dir = Path.join(tools_dir, Atom.to_string(tool_name))
    File.mkdir_p!(dir)

    inst = %Installation{
      name: tool_name,
      version: version,
      installed_at: DateTime.utc_now(),
      method: :npm,
      path: dir
    }

    File.write!(
      Path.join(dir, "receipt.json"),
      inst |> Installation.to_receipt() |> :json.format()
    )

    inst
  end

  defp subscribe(ctx, extra_opts \\ []) do
    opts =
      [table: ctx.table, events_registry: ctx.events]
      |> Keyword.merge(extra_opts)

    RemoteAPI.subscribe_tool_manager(self(), opts)
  end

  test "returns nil when unavailable and pushes snapshot once manager starts" do
    id = System.unique_integer([:positive])
    events = :"tool_delayed_events_#{id}"
    table = :"tool_delayed_table_#{id}"
    name = :"tool_delayed_mgr_#{id}"
    tools_dir = Minga.Test.TempDir.create!()
    stub = Stub.new()
    write_receipt(tools_dir, :pyright, "1.0.0")
    start_supervised!({Events, name: events}, id: {:delayed_events, id})

    assert {:ok, %{ref: ref} = sub, nil} =
             RemoteAPI.subscribe_tool_manager(self(), table: table, events_registry: events)

    on_exit(fn -> RemoteAPI.unsubscribe_tool_manager(sub) end)

    start_supervised!(
      {Manager,
       [
         name: name,
         table: table,
         tools_dir: tools_dir,
         events_registry: events,
         installer: {Stub, stub}
       ]},
      id: {:delayed_mgr, id}
    )

    assert_receive {:remote_tool_manager_snapshot, ^ref,
                    {epoch, 1,
                     [
                       %{
                         name: :pyright,
                         status: :installed,
                         installation: %{version: "1.0.0"}
                       }
                     ]}}

    assert epoch > 0
    assert :ok = RemoteAPI.ack_tool_manager(sub, epoch, 1)
  end

  test "handles initial snapshot, stale ack resync, idle restart fresh-epoch resync, and crash cleanup",
       ctx do
    write_receipt(ctx.tools_dir, :pyright, "1.0.0")
    assert :ok = Supervisor.terminate_child(ctx.sup, Manager)
    assert {:ok, _pid} = Supervisor.restart_child(ctx.sup, Manager)

    assert {:ok, %{ref: ref} = sub,
            {epoch1, 1,
             [%{name: :pyright, status: :installed, installation: %{version: "1.0.0"}}]}} =
             subscribe(ctx)

    on_exit(fn -> RemoteAPI.unsubscribe_tool_manager(sub) end)

    # Unrelated progress events without a :tool_manager_changed wakeup send zero deltas.
    Events.broadcast(
      :tool_install_progress,
      %{name: :pyright, stage: :downloading, message: "50%"},
      ctx.events
    )

    Call.state(sub.pid)
    refute_received {:remote_tool_manager_delta, _, _}
    refute_received {:remote_tool_manager_snapshot, _, _}

    # Stale ack while idle triggers snapshot resync.
    assert :ok = RemoteAPI.ack_tool_manager(sub, epoch1, 0)
    assert_receive {:remote_tool_manager_snapshot, ^ref, {^epoch1, 1, [%{name: :pyright}]}}
    assert :ok = RemoteAPI.ack_tool_manager(sub, epoch1, 1)

    # Restart with a new tool receipt pushes a fresh epoch immediately with no follow-up event.
    write_receipt(ctx.tools_dir, :gopls, "0.18.0")
    assert :ok = Supervisor.terminate_child(ctx.sup, Manager)
    assert {:ok, _pid} = Supervisor.restart_child(ctx.sup, Manager)

    assert_receive {:remote_tool_manager_snapshot, ^ref, {epoch2, 1, entries}}
    assert epoch2 != epoch1
    assert Enum.map(entries, & &1.name) == [:gopls, :pyright]

    # Subscriber crash cleans up the :tool_manager_changed subscription.
    mon1 = Process.monitor(sub.pid)
    RemoteAPI.unsubscribe_tool_manager(sub)
    assert_receive {:DOWN, ^mon1, :process, _, :normal}

    {client, client_ref} =
      spawn_monitor(fn ->
        receive do
          :stop -> :ok
        end
      end)

    assert {:ok, sub2, _snap} =
             RemoteAPI.subscribe_tool_manager(client,
               table: ctx.table,
               events_registry: ctx.events
             )

    mon2 = Process.monitor(sub2.pid)
    send(client, :stop)
    assert_receive {:DOWN, ^client_ref, :process, ^client, :normal}
    assert_receive {:DOWN, ^mon2, :process, _, :normal}
    assert Registry.lookup(ctx.events, :tool_manager_changed) == []
  end

  test "streams first install failure transitions (:installing then :failed with reason)", ctx do
    Stub.set_install_result(ctx.stub, {:error, "simulated failure"})
    gate_ref = Stub.block_next_install(ctx.stub)

    assert {:ok, %{ref: ref} = sub, {epoch, 1, []}} = subscribe(ctx)
    on_exit(fn -> RemoteAPI.unsubscribe_tool_manager(sub) end)

    assert :ok = Manager.install(:gopls, ctx.name)
    assert_receive {:install_blocked, ^gate_ref, installer_pid, :gopls}

    assert_receive {:remote_tool_manager_delta, ^ref,
                    {^epoch, rev_installing,
                     [
                       %{
                         name: :gopls,
                         status: :installing,
                         installation: nil,
                         error_reason: nil
                       }
                     ], []}}

    assert rev_installing > 1
    assert :ok = RemoteAPI.ack_tool_manager(sub, epoch, rev_installing)
    Stub.release_install(installer_pid, gate_ref)

    assert_receive {:remote_tool_manager_delta, ^ref,
                    {^epoch, rev_failed,
                     [
                       %{
                         name: :gopls,
                         status: :failed,
                         installation: nil,
                         error_reason: "simulated failure"
                       }
                     ], []}}

    assert rev_failed > rev_installing
    assert :ok = RemoteAPI.ack_tool_manager(sub, epoch, rev_failed)
  end

  test "returns error for invalid ack and mismatched subscription ref", ctx do
    assert {:ok, sub, {_epoch, 1, []}} = subscribe(ctx)
    on_exit(fn -> RemoteAPI.unsubscribe_tool_manager(sub) end)

    wrong = %{pid: sub.pid, ref: make_ref()}
    assert {:error, :invalid_subscription} = RemoteAPI.ack_tool_manager(wrong, 1, 1)
    assert {:error, :invalid_subscription} = RemoteAPI.resync_tool_manager(wrong)
    assert {:error, :invalid_ack} = RemoteAPI.ack_tool_manager(:bad, 1, 0)
  end

  test "enforces credit gating and coalesces updates across restart notifications", ctx do
    write_receipt(ctx.tools_dir, :pyright, "1.0.0")
    assert :ok = Supervisor.terminate_child(ctx.sup, Manager)
    assert {:ok, _pid} = Supervisor.restart_child(ctx.sup, Manager)

    assert {:ok, %{ref: ref} = sub, {epoch1, 1, [%{name: :pyright}]}} = subscribe(ctx)
    on_exit(fn -> RemoteAPI.unsubscribe_tool_manager(sub) end)

    # Restart to epoch2 and hold in-flight snapshot until acked.
    write_receipt(ctx.tools_dir, :gopls, "0.18.0")
    assert :ok = Supervisor.terminate_child(ctx.sup, Manager)
    assert {:ok, _pid} = Supervisor.restart_child(ctx.sup, Manager)

    assert_receive {:remote_tool_manager_snapshot, ^ref, {epoch2, 1, entries1}}
    assert epoch2 != epoch1
    assert Enum.map(entries1, & &1.name) == [:gopls, :pyright]

    # While snapshot is unacked, another restart queues a fresh resync without flooding.
    hook = HandledObserver.observe(sub.pid)
    write_receipt(ctx.tools_dir, :rust_analyzer, "2026.1.0")
    assert :ok = Supervisor.terminate_child(ctx.sup, Manager)
    assert {:ok, _pid} = Supervisor.restart_child(ctx.sup, Manager)
    {epoch3, 1} = Manager.version(ctx.table)

    assert_receive {:handled, _,
                    {:minga_event, :tool_manager_changed,
                     %ToolManagerChangedEvent{version: {^epoch3, 1}}}, _}

    HandledObserver.unobserve(sub.pid, hook)

    refute_received {:remote_tool_manager_snapshot, _, _}
    refute_received {:remote_tool_manager_delta, _, _}

    assert :ok = RemoteAPI.ack_tool_manager(sub, epoch2, 1)
    assert_receive {:remote_tool_manager_snapshot, ^ref, {^epoch3, 1, entries2}}
    assert epoch3 != epoch2
    assert Enum.map(entries2, & &1.name) == [:gopls, :pyright, :rust_analyzer]
  end

  test "streams same-epoch deltas, coalesces in-flight mutations, and falls back on dirty overflow" do
    id = System.unique_integer([:positive])
    events = :"tool_delta_events_#{id}"
    table = :"tool_delta_table_#{id}"
    start_supervised!({Events, name: events}, id: {:delta_events, id})

    :ets.new(table, [:named_table, :public, :set, read_concurrency: true])
    on_exit(fn -> if :ets.whereis(table) != :undefined, do: :ets.delete(table) end)

    inst = fn tool, ver ->
      %Installation{
        name: tool,
        version: ver,
        installed_at: ~U[2026-12-28 00:00:00Z],
        method: :npm,
        path: "/tools/#{tool}"
      }
    end

    epoch = 42
    t1 = inst.(:pyright, "1.0.0")

    entry = fn i ->
      %{
        name: i.name,
        status: :installed,
        installation: i,
        available_update: nil,
        error_reason: nil
      }
    end

    put_snapshot = fn rev, items ->
      sorted = Enum.sort_by(items, & &1.name)
      :ets.insert(table, {:snapshot, {epoch, rev}, sorted})
    end

    put_snapshot.(1, [entry.(t1)])

    assert {:ok, %{ref: ref} = sub, {^epoch, 1, [%{name: :pyright, installation: ^t1}]}} =
             RemoteAPI.subscribe_tool_manager(self(),
               table: table,
               events_registry: events,
               max_dirty_ids: 2
             )

    on_exit(fn -> RemoteAPI.unsubscribe_tool_manager(sub) end)

    # First mutation uses single credit slot.
    t2 = inst.(:gopls, "0.18.0")
    put_snapshot.(2, [entry.(t1), entry.(t2)])
    Events.broadcast(:tool_manager_changed, %ToolManagerChangedEvent{version: {epoch, 2}}, events)
    assert_receive {:remote_tool_manager_delta, ^ref, {^epoch, 2, [%{name: :gopls}], []}}

    # While rev 2 is unacked, add :ruff and remove :pyright; both coalesce into one delta.
    hook = HandledObserver.observe(sub.pid)
    t3 = inst.(:ruff, "0.9.0")
    put_snapshot.(3, [entry.(t2), entry.(t3)])
    Events.broadcast(:tool_manager_changed, %ToolManagerChangedEvent{version: {epoch, 3}}, events)

    assert_receive {:handled, _,
                    {:minga_event, :tool_manager_changed,
                     %ToolManagerChangedEvent{version: {^epoch, 3}}}, _}

    HandledObserver.unobserve(sub.pid, hook)

    refute_received {:remote_tool_manager_delta, _, _}

    assert :ok = RemoteAPI.ack_tool_manager(sub, epoch, 2)
    assert_receive {:remote_tool_manager_delta, ^ref, {^epoch, 3, [%{name: :ruff}], [:pyright]}}
    assert :ok = RemoteAPI.ack_tool_manager(sub, epoch, 3)

    # Dirty-threshold overflow (> 2) falls back to full snapshot.
    put_snapshot.(4, [
      entry.(t2),
      entry.(t3),
      entry.(inst.(:clangd, "19.0.0")),
      entry.(inst.(:rust_analyzer, "2026.1.0")),
      entry.(inst.(:elixir_ls, "0.24.0"))
    ])

    Events.broadcast(:tool_manager_changed, %ToolManagerChangedEvent{version: {epoch, 4}}, events)

    assert_receive {:remote_tool_manager_snapshot, ^ref, {^epoch, 4, entries}}
    assert Enum.map(entries, & &1.name) == [:clangd, :elixir_ls, :gopls, :ruff, :rust_analyzer]
  end

  test "reads atomic single-row snapshot matching version/1 on real Manager table", ctx do
    assert {{epoch, 1}, []} = Manager.snapshot(ctx.table)
    assert [{:snapshot, {^epoch, 1}, []}] = :ets.lookup(ctx.table, :snapshot)
    assert {^epoch, 1} = Manager.version(ctx.table)
  end
end
