defmodule Minga.Distribution.WorkTest do
  @moduledoc "Exercises the actual admission boundary, independent of network timing."
  use Minga.Test.EditorCase, async: true

  alias Minga.Buffer
  alias Minga.Distribution.{ConnectionManager, Work}
  alias Minga.Test.Call
  alias MingaEditor.Effect.{Outcome, Policy, Request}
  alias MingaEditor.Effects.{RemoteCredentialTransfer, RemoteStatusCheck, RemoteUpgrade}
  alias MingaEditor.Remote.Operation
  alias MingaEditor.State.Feedback

  @primary %{name: "studio", node: :studio@work_test, cookie: :abcdefghijklmnopqrstuvwxyz123456}
  @other %{name: "other", node: :other@work_test, cookie: :abcdefghijklmnopqrstuvwxyz123456}

  setup do
    ctx = start_editor("local")
    source = start_supervised!({Agent, fn -> [@primary, @other] end})

    manager =
      start_supervised!(
        {ConnectionManager,
         name: nil,
         events_registry: ctx.events_registry,
         load_fun: fn -> {:ok, Agent.get(source, & &1)} end,
         connect_fun: fn _ -> true end,
         set_cookie_fun: fn _, _ -> true end,
         disconnect_fun: fn _ -> true end}
      )

    ConnectionManager.lookup(:list, manager)
    assert_receive {:remote_hosts, :list, {:ok, rows}}
    row = dial(manager, Enum.find(rows, &(&1.name == "studio")))
    state = Call.state(ctx.editor)

    %{
      ctx: ctx,
      state: %{state | remote: %{state.remote | manager: manager}},
      manager: manager,
      row: row,
      source: source
    }
  end

  defp dial(manager, row) do
    ConnectionManager.connect(row, :dial, manager)
    assert_receive {:remote_hosts, :dial, {:connected, current}}
    current
  end

  defp hold(row) do
    test = self()

    assert {:ok, ref} =
             Work.start(row, :held, fn ->
               send(test, {:entered, self()})

               receive do
                 :release -> :finished
               end
             end)

    assert_receive {:entered, pid}
    {ref, pid}
  end

  test "all slots held at one host still admit another connection and its first operation", %{
    row: row,
    manager: manager
  } do
    running = for _ <- 1..Work.capacity(), do: hold(row)
    assert {:error, :remote_busy} = Work.start(row, :excess, &self/0)
    assert {:error, :disconnected} = ConnectionManager.resolve("other", manager)
    offer = Enum.find(ConnectionManager.destinations(manager), &(&1.name == "other"))
    other = dial(manager, offer)
    assert :independent == Work.run(other, fn -> :independent end)

    for {ref, pid} <- running do
      send(pid, :release)
      assert_receive {:remote_result, ^ref, :held, reply}
      assert :finished == Work.accept(ref, reply)
    end
  end

  test "timeout, owner loss and manager shutdown retire the held worker and release its admission",
       %{row: row, manager: manager} do
    {ref, worker} = hold(row)
    send(Work, {:timeout, worker})
    assert_receive {{:remote_failed, :held}, ^ref, :process, ^worker, :killed}
    test = self()

    owner =
      spawn(fn ->
        send(test, {:owned, hold(row)})

        receive do
          :done -> :ok
        end
      end)

    assert_receive {:owned, {_, owned}}
    monitor = Process.monitor(owned)
    send(owner, :done)
    assert_receive {:DOWN, ^monitor, :process, ^owned, _}
    {ref, worker} = hold(row)
    GenServer.stop(manager)
    assert_receive {{:remote_failed, :held}, ^ref, :process, ^worker, _}
    assert {:error, :disconnected} = Work.start(row, :stale, &self/0)
  end

  test "loss of a grant owner retires the endpoint and leaves cached files visible but unavailable",
       %{
         row: row,
         ctx: ctx,
         manager: manager
       } do
    alias MingaEditor.Remote.SessionClient.Attachment
    {:ok, endpoint} = Attachment.start(self(), "saved", self())
    endpoint = %{endpoint | destination: row}
    assert :ok = Attachment.bind(endpoint, self(), nil)
    Attachment.commit(endpoint)
    ref = Process.monitor(endpoint.pid)
    files = MingaEditor.UI.Picker.RemoteFileSource.items(row, "/project", ["README"])
    listing = %{id: make_ref(), row: row, phase: :ready, items: files}

    Call.replace_state(ctx.editor, fn state ->
      remote =
        MingaEditor.State.Remote.put_file_listing(%{state.remote | manager: manager}, listing)

      Operation.watch_manager(%{state | remote: remote}, manager)
    end)

    send(ctx.editor, {:remote_manager_down, make_ref(), :process, manager, :killed})
    assert Call.state(ctx.editor).remote.file_listing.phase == :ready
    GenServer.stop(manager)
    pid = endpoint.pid
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}

    state =
      wait_until(ctx, &is_nil(&1.remote.manager_monitor), message: "expected manager retirement")

    assert %{phase: :stale, items: ^files} = state.remote.file_listing
    assert {:error, :disconnected} = Work.start(row, :stale, &self/0)
  end

  test "private credential rotation with unchanged name and peer denies both dispatch and a late success",
       %{row: row, source: source} do
    {ref, first} = hold(row)

    Agent.update(source, fn _ ->
      [%{@primary | cookie: :abcdefghijklmnopqrstuvwxyz654321}, @other]
    end)

    send(first, :release)
    assert_receive {{:remote_failed, :held}, ^ref, :process, ^first, :disconnected}
    test = self()
    assert {:error, :disconnected} = Work.run(row, fn -> send(test, :mutated) end)
    refute_received :mutated
  end

  test "an expired subscribe cannot leave a server relay alive behind the open Messages buffer",
       %{ctx: ctx, row: row} do
    test = self()
    buffer = Minga.Test.EditorCase.active_buffer(ctx)

    {:ok, tailer} =
      MingaEditor.Remote.MessagesTailer.start(
        buffer: buffer,
        server_name: row.name,
        remote_node: row.node,
        destination: row,
        events_registry: ctx.events_registry,
        subscribe_fun: fn _, recipient, _ ->
          send(test, {:subscribing, recipient, self()})

          receive do
            :return -> flunk("expired operation should never return")
          end
        end,
        snapshot_fun: fn _ -> flunk("subscription worker expired") end
      )

    assert_receive {:subscribing, recipient, worker}
    monitor = Process.monitor(recipient)
    send(Work, {:timeout, worker})
    assert_receive {:DOWN, ^monitor, :process, ^recipient, _}

    assert {:ok, %{pid: relay}} =
             MingaAgent.RemoteAPI.subscribe_messages(recipient,
               events_registry: ctx.events_registry
             )

    monitor = Process.monitor(relay)
    assert_receive {:DOWN, ^monitor, :process, ^relay, _}
    assert Call.state(tailer).subscription == nil
    assert Buffer.content(buffer) =~ "unavailable"
  end

  @tag :tmp_dir
  test "a live Messages stream drops a retired endpoint without a manager lookup",
       %{ctx: ctx, manager: manager, row: row, tmp_dir: dir} do
    registry = Path.join(dir, "servers.exs")
    :ok = Minga.Distribution.Config.upsert(registry, @primary)

    Call.replace_state(manager, fn state ->
      put_in(%{state | source: registry}.ops.load, fn ->
        Minga.Distribution.Config.load(registry)
      end)
    end)

    test = self()
    buffer = Minga.Test.EditorCase.active_buffer(ctx)

    {:ok, tailer} =
      MingaEditor.Remote.MessagesTailer.start(
        buffer: buffer,
        server_name: row.name,
        remote_node: row.node,
        destination: row,
        events_registry: ctx.events_registry,
        subscribe_fun: fn _, recipient, opts ->
          {:ok, sub} =
            MingaAgent.RemoteAPI.subscribe_messages(
              recipient,
              Keyword.put(opts, :events_registry, ctx.events_registry)
            )

          send(test, {:subscription, recipient, sub})
          {:ok, sub}
        end,
        snapshot_fun: fn _ -> {:ok, %{content: "Original
"}} end
      )

    assert_receive {:subscription, recipient, %{ref: ref, pid: relay}}
    monitor = Process.monitor(relay)
    Minga.Test.HandledObserver.await(tailer, & &1.loaded?)

    send(
      recipient,
      {:remote_log_message, ref, %Minga.Events.LogMessageEvent{text: "live line", level: :info}}
    )

    Minga.Test.HandledObserver.await(buffer, fn _ ->
      String.contains?(Buffer.content(buffer), "live line")
    end)

    :ok =
      Minga.Distribution.Config.upsert(registry, %{
        @primary
        | cookie: :abcdefghijklmnopqrstuvwxyz654321
      })

    send(
      recipient,
      {:remote_log_message, ref,
       %Minga.Events.LogMessageEvent{text: "retired line", level: :info}}
    )

    assert_receive {:DOWN, ^monitor, :process, ^relay, _}
    assert ConnectionManager.current?(row)
    assert Call.state(tailer).subscription == nil
    content = Buffer.content(buffer)
    assert content =~ "Original"
    assert content =~ "live line"
    refute content =~ "retired line"
  end

  test "an upgrade keeps only its original consent through its own restart", %{
    manager: manager,
    row: row,
    state: state
  } do
    key = {:remote_upgrade, row.name}
    scheduler = own_scheduler()

    request =
      Minga.Test.EffectProbe.request(self(), :restart, key, Policy.fifo(0))
      |> Request.for_host(row, :upgrade)

    state = %{
      state
      | effect_scheduler: scheduler,
        feedback: Feedback.mark_remote_upgrade_in_flight(state.feedback, row.name)
    }

    pending = Operation.track_effect(state, request, row)
    assert {:ok, _, :running} = MingaEditor.EffectScheduler.schedule(scheduler, request)
    assert_receive {:effect_started, :restart, worker, _}
    send(manager, {:peer_result, row.name, row.attempt, :nodedown})
    assert ConnectionManager.connected(row.name, manager) == nil
    assert Operation.reconcile(pending).remote.effects[key] == {request.id, row}
    send(worker, {:release_effect, :restart})

    assert_receive {:effect_result, ^scheduler,
                    %Outcome{value: {:completed, [:restart]}} = outcome}

    {installed, ^outcome} =
      Operation.finish_effect(
        pending,
        outcome,
        &MingaEditor.Remote.HostDrift.apply_upgrade_result(
          &1,
          row.name,
          false,
          {:completed, %{version: "2.0.1"}}
        )
      )

    assert installed.feedback.remote_versions[row.name]
    refute Feedback.remote_upgrade_in_flight?(installed.feedback, row.name)
    assert {:ok, grant} = ConnectionManager.reserve_result(row, self(), request.id, :upgrade)
    ConnectionManager.disconnect(row, manager)
    denied = %{outcome | grant: grant}

    assert {_, %{value: {:stale, :disconnected}}} =
             Operation.finish_effect(pending, denied, fn _ ->
               flunk("explicit disconnect revoked upgrade consent")
             end)
  end

  for reason <- [:disconnect, :manager_exit] do
    test "#{reason} retires a held effect's slot even before a worker returns", %{
      manager: manager,
      row: row,
      state: state
    } do
      key = {:remote_upgrade, row.name}
      scheduler = own_scheduler()

      request =
        Minga.Test.EffectProbe.request(self(), :held, key, Policy.fifo(0))
        |> Request.for_host(row, :upgrade)

      state = %{
        state
        | effect_scheduler: scheduler,
          feedback: Feedback.mark_remote_upgrade_in_flight(state.feedback, row.name)
      }

      pending = Operation.track_effect(state, request, row)
      assert {:ok, _, :running} = MingaEditor.EffectScheduler.schedule(scheduler, request)
      assert_receive {:effect_started, :held, worker, _}
      monitor = Process.monitor(worker)

      retired =
        case unquote(reason) do
          :disconnect ->
            ConnectionManager.disconnect(row, manager)

            MingaEditor.Commands.RemoteHosts.receive_result(
              pending,
              :changed,
              {:ok, ConnectionManager.destinations(manager)}
            )

          :manager_exit ->
            GenServer.stop(manager)
            assert_receive {:remote_manager_down, ref, :process, ^manager, _}
            MingaEditor.Commands.RemoteHosts.owner_down(pending, manager, ref)
        end

      assert_receive {:DOWN, ^monitor, :process, ^worker, _}
      refute MingaEditor.EffectScheduler.admitted?(scheduler, request.id)
      refute Feedback.remote_upgrade_in_flight?(retired.feedback, row.name)

      next =
        Minga.Test.EffectProbe.request(self(), :next, key, Policy.fifo(0))
        |> Request.remote(row.node)

      assert {:ok, _, :running} = MingaEditor.EffectScheduler.schedule(scheduler, next)
      assert_receive {:effect_started, :next, _, _}
    end
  end

  @tag :tmp_dir
  test "a queued credential result cannot install after another writer replaces the private entry",
       %{manager: manager, row: row, state: state, tmp_dir: dir} do
    path = Path.join(dir, "servers.exs")
    :ok = Minga.Distribution.Config.upsert(path, @primary)

    Call.replace_state(manager, fn current ->
      put_in(%{current | source: path}.ops.load, fn -> Minga.Distribution.Config.load(path) end)
    end)

    scheduler = own_scheduler()

    request =
      Minga.Test.EffectProbe.request(
        self(),
        :prepared,
        :remote_credential_prepare,
        Policy.fifo(0),
        {:return, :plan}
      )
      |> Request.for_host(row, :attempt)

    pending = Operation.track_effect(%{state | effect_scheduler: scheduler}, request, row)
    assert {:ok, _, :running} = MingaEditor.EffectScheduler.schedule(scheduler, request)
    assert_receive {:effect_result, ^scheduler, %Outcome{value: {:completed, :plan}} = outcome}

    assert :ok =
             Minga.Distribution.Config.upsert(path, %{
               @primary
               | cookie: :zyxwvutsrqponmlkjihgfedcba654321
             })

    assert ConnectionManager.current?(row)

    assert {settled, %{value: {:stale, :disconnected}}} =
             Operation.finish_effect(pending, outcome, fn _ ->
               flunk("retired preflight opened confirmation")
             end)

    assert settled.shell_runtime.state.modal == :none
  end

  test "a scheduler timeout settles the exact upgrade and informs its owner", %{
    state: state,
    row: row,
    manager: manager
  } do
    test = self()

    Call.replace_state(manager, fn current ->
      put_in(current.ops.load, fn ->
        send(test, :checking_upgrade)

        receive do
          :unexpected -> flunk("timed out verification must stop")
        end
      end)
    end)

    scheduler = own_scheduler()

    pending =
      RemoteUpgrade.schedule(%{state | effect_scheduler: scheduler}, row.name, destination: row)

    key = {:remote_upgrade, row.name}
    {ref, ^row} = pending.remote.effects[key]
    assert_receive :checking_upgrade
    send(scheduler, {:effect_timeout, ref})

    assert_receive {:effect_result, ^scheduler,
                    %Outcome{request: %{id: ^ref}, value: {:failed, :timeout}} = expired}

    assert :ok = MingaEditor.EffectScheduler.claim(scheduler, expired)
    {settled, ^expired} = RemoteUpgrade.apply(pending, expired)
    assert settled.shell_runtime.state.notice.message =~ "Upgrade of studio timed out"
    refute Feedback.remote_upgrade_in_flight?(settled.feedback, row.name)
    refute Map.has_key?(settled.remote.effects, key)
    assert settled.feedback.remote_versions == pending.feedback.remote_versions
  end

  defmodule HeldHost do
    @moduledoc false
    @spec prepare(String.t(), String.t(), keyword()) :: no_return()
    def prepare(_, _, opts), do: wait(opts[:caller])

    defp wait(caller) do
      send(caller, {:holding_transfer, self()})

      receive do
        :unexpected -> raise "deadline should terminate worker"
      end
    end
  end

  test "only the scheduler deadline can report an ungranted timeout for an exact credential request",
       %{state: state, row: row} do
    scheduler = own_scheduler()

    pending =
      RemoteCredentialTransfer.prepare(
        %{state | effect_scheduler: scheduler},
        :send,
        row.name,
        "openai",
        destination: row,
        transfer_module: HeldHost,
        caller: self()
      )

    {ref, ^row} = pending.remote.effects[:remote_credential_prepare]
    assert_receive {:holding_transfer, _}
    send(scheduler, {:effect_timeout, ref})

    assert_receive {:effect_result, ^scheduler,
                    %Outcome{request: %{id: ^ref}, value: {:failed, :timeout}} = expired}

    assert :ok = MingaEditor.EffectScheduler.claim(scheduler, expired)
    {settled, ^expired} = RemoteCredentialTransfer.apply(pending, expired)
    assert settled.shell_runtime.state.notice.message =~ "Credential operation timed out"
    assert settled.shell_runtime.state.modal == :none
    refute Map.has_key?(settled.remote.effects, :remote_credential_prepare)

    {refused, %{value: {:stale, :disconnected}}} =
      RemoteCredentialTransfer.apply(pending, Outcome.failed(expired.request, :timeout))

    assert refused.shell_runtime.state.notice == pending.shell_runtime.state.notice
  end

  defp own_scheduler do
    tasks = start_supervised!(Task.Supervisor)
    scheduler = start_supervised!({MingaEditor.EffectScheduler, task_supervisor: tasks})
    :ok = MingaEditor.EffectScheduler.attach(scheduler, self())
    scheduler
  end

  test "a lookup from a dead manager or from before a local modal cannot take focus", %{
    state: state,
    manager: manager
  } do
    alias MingaEditor.Commands.{RemoteCredentials, RemoteHosts}
    pending = RemoteCredentials.open_remove(state)
    assert_receive {:remote_hosts, {:credentials, ^manager, _} = old, inventory}

    closed =
      pending
      |> MingaEditor.PickerUI.open(MingaEditor.UI.Picker.BufferSource)
      |> MingaEditor.Shell.Traditional.ModalWorkflow.dismiss()

    assert RemoteHosts.receive_result(closed, old, inventory).shell_runtime.state.modal == :none
    pending = RemoteCredentials.open_send(state)
    assert_receive {:remote_hosts, {:credentials, ^manager, _} = fresh, inventory}
    GenServer.stop(manager)

    assert RemoteHosts.receive_result(pending, fresh, inventory).shell_runtime.state.modal ==
             :none
  end

  test "a connected inventory arriving after probe admission retains the pending state", %{
    state: state,
    row: row
  } do
    alias MingaEditor.Shell.Traditional.HostsDrawerWorkflow
    opened = HostsDrawerWorkflow.open(state)
    lookup = HostsDrawerWorkflow.shown(opened).lookup

    connecting =
      MingaEditor.Commands.RemoteHosts.receive_result(
        opened,
        {:drawer, lookup},
        {:ok, [%{row | status: :connecting}]}
      )

    request =
      Minga.Test.EffectProbe.request(
        self(),
        :status,
        {:remote_status_check, row.name},
        Policy.fifo(0)
      )

    pending = Operation.track_effect(connecting, request, row)
    arrived = MingaEditor.Commands.RemoteHosts.receive_result(pending, :changed, {:ok, [row]})
    assert HostsDrawerWorkflow.shown(arrived).probes[row] == :pending
  end

  test "an expired status, upgrade or credential offer cannot change a replacement row, even on failure",
       %{state: state, manager: manager, row: row, source: source} do
    requests =
      [
        {%RemoteStatusCheck{server_name: row.name, remote_node: row.node, destination: row},
         {:remote_status_check, row.name}},
        {%RemoteUpgrade{server_name: row.name, destination: row}, {:remote_upgrade, row.name}},
        {%RemoteCredentialTransfer{
           operation: {:prepare, :send, row.name, "openai"},
           opts: [destination: row]
         }, :remote_credential_prepare}
      ]
      |> Enum.map(fn {effect, key} ->
        Request.new(effect, key, Policy.fifo(0)) |> Request.remote(row)
      end)

    Agent.update(source, fn _ -> [%{@primary | node: :replacement@work_test}, @other] end)
    ConnectionManager.lookup(:again, manager)
    assert_receive {:remote_hosts, :again, {:ok, offers}}
    replacement = dial(manager, Enum.find(offers, &(&1.name == row.name)))

    for previous <- requests do
      assert {:error, :destination_changed} = Request.run(previous)

      fresh =
        Request.new(previous.effect, previous.resource, Policy.fifo(0))
        |> Request.remote(replacement)

      next =
        state
        |> Operation.track_effect(previous, row)
        |> Operation.track_effect(fresh, replacement)

      for outcome <- [
            Outcome.completed(previous, %{active_tasks: 0, version: "0.0.1"}),
            Outcome.failed(previous, :failed)
          ] do
        assert {^next, %Outcome{value: {:stale, :superseded}}} =
                 previous.handler.apply(next, outcome)
      end
    end

    upgrade = Enum.at(requests, 1)
    {:ok, feedback} = Feedback.begin_remote_upgrade(state.feedback, row.name)
    pending = Operation.track_effect(%{state | feedback: feedback}, upgrade, row)

    assert {settled, %Outcome{value: {:stale, :disconnected}}} =
             RemoteUpgrade.apply(pending, Outcome.completed(upgrade, %{version: "1.0.0"}))

    refute Feedback.remote_upgrade_in_flight?(settled.feedback, row.name)
    assert settled.feedback.remote_versions == state.feedback.remote_versions
    assert settled.remote.effects == %{}
  end
end
