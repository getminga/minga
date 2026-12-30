defmodule Minga.SupervisedRecoveryTest do
  # The real LSP guard and MCP stdio transport spawn OS processes.
  use Minga.Test.SessionCase, async: false
  use ExUnitProperties

  alias Minga.Buffer
  alias Minga.Buffer.CancellationGate
  alias Minga.Buffer.EditSource
  alias Minga.Buffer.FileMutation
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Config.Options
  alias Minga.Diagnostics
  alias Minga.Events
  alias Minga.Extension.CodeLease
  alias Minga.Extensions.MCP.Supervisor, as: MCPSupervisor
  alias Minga.LSP.Client, as: LSPClient
  alias Minga.LSP.Client.Metadata
  alias Minga.LSP.Supervisor, as: LSPSupervisor
  alias Minga.LSP.SyncServer
  alias Minga.Session.Swap
  alias Minga.Test.MockLSPServer
  alias Minga.Test.ProcessTreeSignal
  alias Minga.Test.TempDir
  alias MingaAgent.Credentials.Snapshot
  alias MingaAgent.InferenceRouteRegistry
  alias MingaAgent.MCP.Client, as: MCPClient
  alias MingaAgent.SessionManager
  alias MingaAgent.SessionManager.SessionRestartedEvent
  alias MingaAgent.Test.FixtureInferenceRoute

  @moduletag timeout: 90_000
  @moduletag share_session_artifacts: true

  @events __MODULE__.Events
  @buffers __MODULE__.Buffers
  @agents __MODULE__.Agents
  @disk "saved line\n"

  property "in-flight work does not survive its killed owner and each service can work again",
           fixtures do
    Events.subscribe(:agent_session_restarted)

    check all(
            schedule <- fault_schedule(),
            edit <- string(:alphanumeric, min_length: 1, max_length: 12),
            max_runs: 8,
            max_shrinking_steps: 12
          ) do
      ctx = start_services(fixtures, edit)

      recovered =
        try do
          actors = %{
            buffer: open_buffer(ctx),
            lsp: start_lsp(ctx),
            mcp: acquire_mcp(ctx, MingaAgent.MCP.Registry.new()),
            agent: acquire_session(ctx)
          }

          recovered =
            Enum.reduce(schedule, actors, fn {actor, action}, actors ->
              Map.update!(actors, actor, &step(actor, action, &1, ctx))
            end)

          assert {:ok, recovered.buffer} == Buffer.registered_file_buffer(ctx.path)

          assert {:ok, recovered.lsp} ==
                   LSPSupervisor.find_client(ctx.lsp, {ctx.lsp_config.name, ctx.root})

          {mcp, _, _} = recovered.mcp
          assert {:ok, [%{name: "echo"}]} = MCPClient.list_tools(mcp)
          assert :idle = Session.status(recovered.agent)
          stop_lsp_normally(recovered.lsp, ctx.lsp)
          recovered
        after
          Events.unsubscribe(:lsp_status_changed, @events)
          stop_supervised!(:services)
        end

      {_, _, mcp_signal} = recovered.mcp
      assert "" = ProcessTreeSignal.await_closed(mcp_signal)
      assert :ets.info(ctx.idle_journal) == :undefined
      await_cleanup(fn -> Registry.lookup(Metadata, {:idle_stops, ctx.lsp}) end)
      await_cleanup(fn -> Registry.lookup(Minga.Buffer.SwapRegistry, recovered.buffer) end)
      await_cleanup(fn -> CancellationGate.task_sessions(ctx.session_id) end)
    end
  end

  test "a stopped turn fences late writes until restart or a fresh turn", fixtures do
    Events.subscribe(:agent_session_restarted)

    for transition <- [:restart, :fresh_turn] do
      ctx = start_services(fixtures, "saved")
      id = ctx.session_id

      try do
        pid = acquire_session(ctx)
        assert :ok = Session.send_prompt(pid, "stop this turn", wait_timeout())
        assert_receive {:fixture_route_blocked, _}
        assert %{stop_target: {^id, _} = target} = Session.editor_snapshot(pid)

        assert [{{:turn, ^target}, gate}] =
                 :ets.lookup(:minga_cancellation_turns, {:turn, target})

        assert :ok = Session.stop_turn(pid, target)
        assert CancellationGate.cancelled_ref?(gate)
        assert [{_, {^target, ^gate}}] = :ets.lookup(:minga_cancellation_turns, {:task_turn, id})

        case transition do
          :restart ->
            kill(pid)

            assert_receive {:minga_event, :agent_session_restarted,
                            %{session_id: ^id, old_pid: ^pid}}

          :fresh_turn ->
            assert :ok = Session.send_prompt(pid, "start again", wait_timeout())
            assert_receive {:agent_event, ^pid, {:text_delta, "replacement reply"}}
            assert_receive {:agent_event, ^pid, {:status_changed, :idle}}
        end

        assert_retired(pid, target)
        assert CancellationGate.cancelled_ref?(gate)
      after
        Events.unsubscribe(:lsp_status_changed, @events)
        stop_supervised!(:services)
      end
    end
  end

  # Each actor must begin, be killed, and recover, in that order. Each pick is
  # among the actors with work left, so shrinking cannot remove a fault or create
  # an impossible step; other actors can keep work in flight across that fault.
  defp fault_schedule do
    actors = for kind <- [:buffer, :lsp, :mcp, :agent], do: {kind, [:begin, :kill, :recover]}

    map(list_of(integer(0..255), length: 12), fn picks ->
      {steps, []} = Enum.map_reduce(picks, actors, &pick_step/2)
      steps
    end)
  end

  defp pick_step(pick, remaining) do
    index = rem(pick, length(remaining))
    {{kind, [action | rest]}, remaining} = List.pop_at(remaining, index)
    remaining = if rest == [], do: remaining, else: List.insert_at(remaining, index, {kind, rest})
    {{kind, action}, remaining}
  end

  defp start_services(fixtures, edit) do
    root = TempDir.create!()
    path = Path.join(root, "document.txt")
    swap_dir = Path.join(root, "swap")
    File.write!(path, @disk)

    suffix = Integer.to_string(System.unique_integer([:positive]))
    route = "recovery-route-#{suffix}"
    model = "recovery-model-#{suffix}"

    replies = [
      {:block_after, [{:text, "partial response"}]},
      {:events, [{:text, "replacement reply"}, {:finish, :stop}]}
    ]

    children = [
      %{id: :route_script, start: {FixtureInferenceRoute, :script, [model, replies, self()]}},
      Events.child_spec(name: @events),
      {Options, name: __MODULE__.Options, events_registry: @events},
      {Diagnostics, name: __MODULE__.Diagnostics},
      {LSPSupervisor, name: __MODULE__.LSP},
      {MCPSupervisor, name: __MODULE__.MCP},
      {InferenceRouteRegistry, name: __MODULE__.Routes, events: @events},
      Supervisor.child_spec({DynamicSupervisor, name: @buffers, strategy: :one_for_one},
        id: :buffers
      ),
      Supervisor.child_spec({DynamicSupervisor, name: @agents, strategy: :one_for_one},
        id: :agents
      ),
      {SessionManager,
       name: __MODULE__.Sessions,
       session_supervisor: @agents,
       artifact_runtime: fixtures.shared_session_artifacts},
      {Task.Supervisor, name: __MODULE__.Calls}
    ]

    start_supervised!(%{
      id: :services,
      start: {Supervisor, :start_link, [children, [strategy: :one_for_one]]},
      type: :supervisor
    })

    Events.subscribe(:lsp_status_changed, @events)
    lsp = Process.whereis(__MODULE__.LSP)

    {:ok, _reporter} =
      InferenceRouteRegistry.register(
        __MODULE__.Routes,
        [
          source: {:extension, __MODULE__},
          id: route,
          module: FixtureInferenceRoute,
          display_name: "Offline recovery"
        ],
        config: [models: [FixtureInferenceRoute.model(id: model)]]
      )

    %{
      root: root,
      path: path,
      swap_dir: swap_dir,
      dirty_text: "#{edit}\n" <> @disk,
      uri: SyncServer.path_to_uri(path),
      root_uri: SyncServer.path_to_uri(root),
      lsp: lsp,
      lsp_config: MockLSPServer.server_config(),
      idle_journal: Metadata.idle_journal(lsp),
      model: model,
      session_id: "recovery-#{suffix}",
      session_opts: [
        provider: Native,
        workdir: root,
        persist?: false,
        recover_interrupted_work?: false,
        restart_backoff_base_ms: 1,
        event_log_server: fixtures.session_case_journal,
        options_server: __MODULE__.Options,
        credentials_snapshot_fn: fn -> Snapshot.new(%{}, nil) end,
        provider_opts: [
          model: "#{route}:#{model}",
          project_root: root,
          tools: [],
          mcp_enabled?: false,
          model_resolver_opts: [inference_routes: __MODULE__.Routes, models: [], providers: []],
          credential_opts: [credentials_reader: fn _path -> {:ok, %{}} end, env: %{}]
        ]
      ]
    }
  end

  defp open_buffer(ctx) do
    assert {:ok, pid} =
             DynamicSupervisor.start_child(
               @buffers,
               {BufferProcess,
                file_path: ctx.path,
                filetype: :text,
                open_policy: :backing_file,
                events_registry: @events,
                options_server: __MODULE__.Options,
                swap_dir: ctx.swap_dir}
             )

    assert {:ok, 0} = Buffer.set_option(pid, :auto_save_delay_ms, 0)
    assert {:ok, ^pid} = Buffer.registered_file_buffer(ctx.path)
    assert [^pid] = Buffer.local_file_pids(Buffer.file_identity(ctx.path))
    assert [{^pid, {dir, path}}] = Registry.lookup(Minga.Buffer.SwapRegistry, pid)
    assert {dir, path} == {ctx.swap_dir, ctx.path}
    pid
  end

  defp start_lsp(ctx) do
    assert {:ok, client} =
             LSPSupervisor.ensure_client(ctx.lsp, ctx.lsp_config, ctx.root,
               diagnostics: __MODULE__.Diagnostics,
               events_registry: @events
             )

    assert ^client = await_lsp(ctx)
    client
  end

  defp await_lsp(ctx) do
    uri = ctx.root_uri
    name = ctx.lsp_config.name

    assert_receive {:minga_event, :lsp_status_changed,
                    %Events.LspStatusEvent{name: ^name, uri: ^uri, status: :ready}}

    assert {:ok, pid} = LSPSupervisor.find_client(ctx.lsp, {name, ctx.root})
    pid
  end

  defp acquire_mcp(ctx, registry) do
    signal = ProcessTreeSignal.open!(ctx.root)

    # The subprocess answers discovery, listing, and one tool request. For "hold" it
    # reports admission on the FIFO, then keeps reading until stdin is closed.
    script =
      ProcessTreeSignal.shell_open(signal) <>
        "\n" <>
        """
        IFS= read -r discover || exit 1
        printf '%s\\n' '{"jsonrpc":"2.0","id":1,"result":{"resultType":"complete","supportedVersions":["2026-07-28"],"capabilities":{"tools":{}},"ttlMs":0,"cacheScope":"public"}}'
        IFS= read -r tools || exit 1
        printf '%s\\n' '{"jsonrpc":"2.0","id":2,"result":{"resultType":"complete","tools":[{"name":"echo","inputSchema":{"type":"object"}}],"ttlMs":9007199254740991,"cacheScope":"public"}}'
        IFS= read -r tool || exit 0
        case "$tool" in
          *'"name":"hold"'*) printf 'held\\n' >&9 ;;
          *'"name":"echo"'*) printf '%s\\n' '{"jsonrpc":"2.0","id":3,"result":{"resultType":"complete","content":[{"type":"text","text":"fresh response"}]}}' ;;
          *) exit 1 ;;
        esac
        while IFS= read -r line; do :; done
        """

    config = %ServerConfig{name: "offline", command: "/bin/sh", args: ["-c", script]}

    assert {:ok, registry, pid} =
             MingaAgent.MCP.Registry.ensure_server(registry, config, self(),
               supervisor: __MODULE__.MCP,
               request_timeout: wait_timeout()
             )

    assert {:ok, [%{name: "echo"}]} = MCPClient.list_tools(pid)
    {pid, registry, signal}
  end

  defp acquire_session(ctx) do
    id = ctx.session_id

    assert {:ok, ^id, pid} =
             SessionManager.start_or_get_session(__MODULE__.Sessions, id, ctx.session_opts)

    assert :ok = Session.subscribe(pid)
    assert :idle = Session.status(pid)
    await_value(fn -> CancellationGate.task_sessions(id) end, [pid])
    pid
  end

  defp step(:buffer, :begin, pid, ctx) do
    assert :ok = Buffer.replace_content(pid, ctx.dirty_text)
    send(pid, :write_swap)
    path = ctx.path
    swap = Swap.swap_path(path, swap_dir: ctx.swap_dir)
    text = ctx.dirty_text
    await_value(fn -> match?({:ok, %{path: ^path}, ^text}, Swap.read(swap)) end, true)

    {content, version} = Buffer.content_with_version(pid)
    identity = {:buffer, ctx.path}
    expected = FileMutation.revision(content, version, identity)
    caller = self()

    task =
      Task.Supervisor.async_nolink(__MODULE__.Calls, fn ->
        BufferProcess.conditional_mutate(
          pid,
          expected,
          {:edit, [{@disk, "unexpected edit\n"}]},
          identity,
          EditSource.minga(ctx.session_id <> "-buffer-edit", "parked"),
          on_wait: fn buffer -> send(caller, {:parked, buffer}) end
        )
      end)

    assert_receive {:parked, ^pid}
    {pid, task}
  end

  defp step(:buffer, :kill, {pid, task}, ctx) do
    kill(pid)
    assert {:error, :buffer_stopped} = Task.await(task, wait_timeout())
    await_cleanup(fn -> DynamicSupervisor.which_children(@buffers) end)
    await_cleanup(fn -> Registry.lookup(Minga.Buffer.Registry, ctx.path) end)

    await_cleanup(fn ->
      Registry.lookup(Minga.Buffer.FileRegistry, Buffer.file_identity(ctx.path))
    end)

    await_cleanup(fn -> Registry.lookup(Minga.Buffer.SwapRegistry, pid) end)
    assert File.read!(ctx.path) == @disk
    pid
  end

  defp step(:buffer, :recover, retired, ctx) do
    pid = open_buffer(ctx)
    refute pid == retired
    assert Buffer.content(pid) == ctx.dirty_text
    assert Buffer.dirty?(pid)
    assert :ok = Buffer.save(pid)
    refute Buffer.dirty?(pid)
    assert File.read!(ctx.path) == ctx.dirty_text
    pid
  end

  defp step(:lsp, :begin, pid, ctx) do
    uri = ctx.uri
    assert :ok = LSPClient.did_open(pid, uri, "plaintext", @disk)

    task =
      Task.Supervisor.async_nolink(__MODULE__.Calls, fn ->
        LSPClient.request_sync(pid, "mock/stall", %{}, wait_timeout())
      end)

    await_value(
      fn ->
        assert {:ok, %{"documents" => %{^uri => %{"text" => @disk}}, "events" => events}} =
                 LSPClient.request_sync(pid, "mock/transcript", %{}, wait_timeout())

        Enum.any?(events, &match?(%{"method" => "mock/stall"}, &1))
      end,
      true
    )

    {pid, task}
  end

  defp step(:lsp, :kill, {pid, task}, _ctx) do
    kill_port_owner(pid)
    assert {:error, :client_exited} = Task.await(task, wait_timeout())
    await_value(fn -> Metadata.lifecycle(pid) end, nil)
    pid
  end

  defp step(:lsp, :recover, retired, ctx) do
    pid = await_lsp(ctx)
    refute pid == retired
    assert [^pid] = LSPSupervisor.all_clients(ctx.lsp)
    assert {:ok, ^pid} = LSPSupervisor.ensure_client(ctx.lsp, ctx.lsp_config, ctx.root)

    assert {:ok, %{"documents" => documents}} =
             LSPClient.request_sync(pid, "mock/transcript", %{}, wait_timeout())

    assert documents == %{}
    pid
  end

  defp step(:mcp, :begin, {pid, registry, signal}, _ctx) do
    task =
      Task.Supervisor.async_nolink(__MODULE__.Calls, fn ->
        MCPClient.call_tool(pid, "hold", %{})
      end)

    signal = ProcessTreeSignal.await_line(signal, "held")
    {pid, registry, signal, task}
  end

  defp step(:mcp, :kill, {pid, registry, signal, task}, _ctx) do
    kill_port_owner(pid)

    assert {:error, {:mcp_client_unavailable, {:killed, _call}}} =
             Task.await(task, wait_timeout())

    assert "" = ProcessTreeSignal.await_closed(signal)
    await_cleanup(fn -> DynamicSupervisor.which_children(__MODULE__.MCP) end)
    assert {:error, {:mcp_client_unavailable, _}} = MCPClient.list_tools(pid)
    {registry, [_removed_tool]} = MingaAgent.MCP.Registry.remove_server(registry, "offline")
    assert :error = MingaAgent.MCP.Registry.client_for_server(registry, "offline")
    {pid, registry}
  end

  defp step(:mcp, :recover, {retired, registry}, ctx) do
    {pid, _, _} = actor = acquire_mcp(ctx, registry)
    refute pid == retired

    assert {:ok, %{"content" => [%{"text" => "fresh response"}]}} =
             MCPClient.call_tool(pid, "echo", %{})

    actor
  end

  defp step(:agent, :begin, pid, ctx) do
    assert :ok = Session.send_prompt(pid, "interrupted turn", wait_timeout())
    model = ctx.model
    assert_receive {:fixture_route_request, ^model, %{conversation: %{owner: ^pid}}}
    assert_receive {:fixture_route_blocked, ^model}
    assert_receive {:agent_event, ^pid, {:text_delta, "partial response"}}
    assert {:queued, :follow_up} = Session.queue_follow_up(pid, "discard this queue")
    id = ctx.session_id
    assert %{stop_target: {^id, _} = target} = Session.editor_snapshot(pid)
    # Leave no test-owned gate entries in the shared table if this trace fails.
    on_exit(fn -> CancellationGate.retire_session(pid) end)
    assert [%{owner: worker}] = CodeLease.active_leases(source: {:extension, __MODULE__})
    assert [{{:turn, ^target}, gate}] = :ets.lookup(:minga_cancellation_turns, {:turn, target})
    refute CancellationGate.cancelled_ref?(gate)
    {pid, Session.get_provider(pid), worker, target, gate}
  end

  defp step(:agent, :kill, {pid, provider, worker, target, gate}, ctx) do
    provider_monitor = Process.monitor(provider)
    worker_monitor = Process.monitor(worker)
    kill(pid)
    assert_receive {:DOWN, ^provider_monitor, :process, ^provider, _}
    assert_receive {:DOWN, ^worker_monitor, :process, ^worker, _}
    model = ctx.model
    assert_receive {:fixture_route_cancelled, ^model}
    await_cleanup(fn -> CodeLease.active_leases(source: {:extension, __MODULE__}) end)
    {pid, target, gate}
  end

  defp step(:agent, :recover, {retired, target, gate}, ctx) do
    id = ctx.session_id

    assert_receive {:minga_event, :agent_session_restarted,
                    %SessionRestartedEvent{
                      session_id: ^id,
                      old_pid: ^retired,
                      new_pid: pid,
                      reason: :killed
                    }}

    # A write can hold the gate even after ETS has forgotten the old turn.
    assert CancellationGate.cancelled_ref?(gate)
    assert ^pid = acquire_session(ctx)
    assert [{:undefined, ^pid, :worker, [Session]}] = DynamicSupervisor.which_children(@agents)
    assert [{:system, _, :info}] = Session.messages(pid)
    assert {[], []} = Session.get_queued_messages(pid)

    # The next turn can overwrite the task ID index. Check the retirement
    # boundary before that happens, not just after a healthy replacement turn.
    assert_retired(retired, target)

    assert :ok = Session.send_prompt(pid, "new turn", wait_timeout())
    model = ctx.model
    assert_receive {:fixture_route_request, ^model, %{conversation: %{owner: ^pid}}}
    assert_receive {:agent_event, ^pid, {:stop_target_changed, {^id, _} = next_target}}
    assert_receive {:agent_event, ^pid, {:text_delta, "replacement reply"}}
    assert_receive {:agent_event, ^pid, {:status_changed, :idle}}
    assert_retired(pid, next_target)
    pid
  end

  defp assert_retired(pid, {id, _} = target) do
    for key <- [{:session_pid, pid}, {:turn, target}, {:task_turn, id}] do
      assert [] = :ets.lookup(:minga_cancellation_turns, key)
    end
  end

  defp kill(pid) do
    monitor = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :killed}
  end

  defp kill_port_owner(pid) do
    {port, monitor} = monitor_owned_port(pid)
    kill(pid)
    assert_receive {:DOWN, ^monitor, :port, ^port, _}
  end

  defp stop_lsp_normally(pid, supervisor) do
    {port, port_monitor} = monitor_owned_port(pid)
    monitor = Process.monitor(pid)
    assert :ok = LSPClient.shutdown(pid)
    assert_receive {:DOWN, ^monitor, :process, ^pid, :normal}
    assert_receive {:DOWN, ^port_monitor, :port, ^port, _}
    await_cleanup(fn -> DynamicSupervisor.which_children(supervisor) end)
    await_value(fn -> Metadata.lifecycle(pid) end, nil)
  end

  defp monitor_owned_port(pid) do
    assert {:links, links} = Process.info(pid, :links)
    assert [port] = Enum.filter(links, &is_port/1)
    assert Port.info(port, :connected) == {:connected, pid}
    {port, :erlang.monitor(:port, port)}
  end

  defp await_cleanup(query), do: await_value(query, [])

  # A DOWN to the test and the Registry partition's exit signal are independent.
  # Check only our key, without assuming the partition handled its signal first.
  defp await_value(query, expected),
    do: await_value(query, expected, System.monotonic_time(:millisecond) + wait_timeout())

  defp await_value(query, expected, deadline) do
    case query.() do
      ^expected ->
        :ok

      other ->
        assert System.monotonic_time(:millisecond) < deadline,
               "expected #{inspect(expected)}, last observed #{inspect(other)}"

        :erlang.yield()
        await_value(query, expected, deadline)
    end
  end

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
