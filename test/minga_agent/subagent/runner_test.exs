defmodule MingaAgent.Subagent.RunnerTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Subagent.{Handle, Launch, Runner}

  # A stand-in child session: it admits every prompt as a new turn and has no messages.
  defp fake_child do
    spawn_link(fn -> answer_calls() end)
  end

  defp answer_calls do
    receive do
      {:"$gen_call", from, {:send_prompt, _prompt}} ->
        GenServer.reply(from, :ok)

      {:"$gen_call", from, {:subscribe, _pid, _opts}} ->
        GenServer.reply(from, :ok)

      {:"$gen_call", from, :subagent_context} ->
        GenServer.reply(from, MingaAgent.SubagentContext.default())

      {:"$gen_call", from, _request} ->
        GenServer.reply(from, [])
    end

    answer_calls()
  end

  defp awaiting(child) do
    %{
      parent: fake_parent(self()),
      parent_ref: make_ref(),
      owner_key: make_ref(),
      run_key: make_ref(),
      child_ref: make_ref(),
      id: "agent-1",
      agent: :task,
      task: "work",
      first_prompt: "work",
      manager: :no_session_manager,
      child: child,
      session_id: "session-1",
      phase: {:awaiting, 0, true},
      run_seq: 1,
      stop_target: nil,
      last_error: nil
    }
  end

  test "a message that reaches a child just gone idle becomes the request, and only its turn settles it" do
    child = fake_child()

    state = awaiting(child)
    {:noreply, state} = Runner.handle_cast({state.run_key, {:steer, "also check x"}}, state)
    # The idle event of the turn that ended before the message arrived.
    {:noreply, state} = Runner.handle_info({:agent_event, child, {:status_changed, :idle}}, state)
    marker = make_ref()
    send(state.parent, {:parent_barrier, marker})
    assert_receive {:parent_barrier, ^marker}

    refute_received {:child_agent_event, "agent-1", _runner, _run_key,
                     {:settled, _outcome, _text, _seq}}

    {:noreply, state} =
      Runner.handle_info({:agent_event, child, {:status_changed, :thinking}}, state)

    {:noreply, _state} =
      Runner.handle_info({:agent_event, child, {:status_changed, :idle}}, state)

    assert_receive {:child_agent_event, "agent-1", _runner, _run_key,
                    {:settled, :completed, _text, 1}}
  end

  test "follow_up updates run_seq and tags the subsequent settled event with the new sequence" do
    child = fake_child()
    idle = %{awaiting(child) | phase: :idle, run_seq: 1}

    run_key = make_ref()

    {:noreply, running} =
      Runner.handle_cast({:follow_up, idle.owner_key, run_key, "second pass", 4}, idle)

    {:noreply, running} =
      Runner.handle_info({:agent_event, child, {:status_changed, :thinking}}, running)

    {:noreply, settled} =
      Runner.handle_info({:agent_event, child, {:status_changed, :idle}}, running)

    assert settled.phase == :idle

    assert_receive {:child_agent_event, "agent-1", _runner, ^run_key,
                    {:settled, :completed, _text, 4}}
  end

  test "a message for a child that went idle and whose runner has settled goes back to the parent" do
    state = %{awaiting(fake_child()) | phase: :idle}
    {:noreply, _state} = Runner.handle_cast({state.run_key, {:steer, "also check x"}}, state)

    assert_receive {:child_agent_event, "agent-1", _runner, _run_key,
                    {:steer_missed, "also check x"}}
  end

  test "runner lifecycle controls require the current capability or exact monitor" do
    state = awaiting(fake_child())

    assert {:noreply, ^state} = Runner.handle_cast(:shut_down, state)
    assert {:noreply, ^state} = Runner.handle_cast({:shut_down, make_ref()}, state)
    assert {:noreply, ^state} = Runner.handle_cast({make_ref(), :stop}, state)

    assert {:noreply, ^state} =
             Runner.handle_info({:DOWN, make_ref(), :process, state.child, :normal}, state)

    assert {:noreply, ^state} =
             Runner.handle_info({:DOWN, make_ref(), :process, state.parent, :normal}, state)

    assert {:stop, :normal, ^state} = Runner.handle_cast({:shut_down, state.owner_key}, state)
  end

  describe "remote subagent lifecycle" do
    test "starts a remote worktree session, sends prompts via RemoteAPI, and settles with answer" do
      test_pid = self()
      parent = fake_parent(test_pid)
      child = fake_remote_child()
      remote_node = :worker@basement

      remote_worker = %{
        server_name: "basement",
        node: remote_node,
        capabilities: %{os: :linux, draining?: false},
        matched_repo_path: "/srv/minga"
      }

      remote_call_fun = fn
        ^remote_node, MingaAgent.RemoteAPI, :prepare_remote_subagent, [launch, opts], _timeout ->
          send(test_pid, {:remote_start_opts, opts})

          prepared_remote(launch, test_pid, child,
            session_id: "remote-sess-1",
            token: "tok-123",
            model: "claude-sonnet-4-6",
            worktree_path: "/srv/worktrees/agent-1",
            branch: "minga/subagent/agent-1"
          )

        ^remote_node,
        MingaAgent.RemoteAPI,
        :attach,
        ["remote-sess-1", "tok-123", runner_pid, [role: :driver]],
        _ ->
          send(test_pid, {:attached_driver, runner_pid})
          {:ok, %{role: :driver}}

        ^remote_node,
        MingaAgent.RemoteAPI,
        :send_prompt,
        ["remote-sess-1", "tok-123", runner_pid, "run tests"],
        _ ->
          send(test_pid, {:remote_prompt, runner_pid, "run tests"})
          :ok

        ^remote_node,
        MingaAgent.RemoteAPI,
        :session_messages,
        ["remote-sess-1", "tok-123", ^child],
        _ ->
          {:ok, [{:user, "run tests"}, {:assistant, "All 42 Linux tests passed."}]}
      end

      runner =
        start_supervised!(
          {Runner,
           parent: parent,
           owner_key: make_ref(),
           run_key: make_ref(),
           id: "agent-1",
           agent: :task,
           task: "Run Linux suite",
           prompt: "run tests",
           host: :auto,
           platform: :linux,
           router_opts: [
             repo_info_fun: fn _ ->
               %{path: "/local/minga", basename: "minga", remote_url: nil}
             end,
             dirty_files_fun: fn _ -> [] end,
             workers_fun: fn _ -> [remote_worker] end
           ],
           remote_call_fun: remote_call_fun}
        )

      assert_receive {:remote_start_opts, remote_opts}
      assert remote_opts[:worktree?] == true
      assert remote_opts[:repo_root] == "/srv/minga"

      assert_receive {:attached_driver, ^runner}

      assert_receive {:proposed_child_start, ^runner,
                      %MingaAgent.Subagent.Handle{
                        session_id: "remote-sess-1",
                        model: "claude-sonnet-4-6",
                        host: "basement",
                        node: ^remote_node,
                        branch: "minga/subagent/agent-1",
                        worktree_path: "/srv/worktrees/agent-1"
                      }}

      assert_receive {:remote_prompt, ^runner, "run tests"}

      send(runner, {:agent_event, child, {:status_changed, :thinking}})
      send(runner, {:agent_event, child, {:status_changed, :idle}})

      assert_receive {:child_agent_event, "agent-1", ^runner, _run_key,
                      {:settled, :completed, "All 42 Linux tests passed.", 1}}
    end

    test "a rejected provisional remote child is retired by its broker without attaching a driver" do
      test_pid = self()
      parent = fake_parent(test_pid, stub_subagent_context(), {:error, :retired_child})
      child = fake_remote_child()
      remote_node = :worker@basement

      remote_worker = %{
        server_name: "basement",
        node: remote_node,
        capabilities: %{os: :linux, draining?: false},
        matched_repo_path: "/srv/minga"
      }

      remote_call_fun = fn ^remote_node, MingaAgent.RemoteAPI, name, args, _ ->
        send(test_pid, {:remote_call, name, args})

        case name do
          :prepare_remote_subagent ->
            [launch, _opts] = args

            prepared_remote(launch, test_pid, child,
              session_id: "retired-remote",
              token: "retired-token",
              worktree_path: "/srv/worktrees/retired",
              branch: "minga/subagent/retired"
            )

          :attach ->
            {:ok, %{role: :driver}}

          _operation ->
            :ok
        end
      end

      runner =
        start_supervised!(
          {Runner,
           parent: parent,
           owner_key: make_ref(),
           run_key: make_ref(),
           id: "agent-1",
           agent: :task,
           task: "do not run",
           prompt: "do not run",
           host: {:remote, "basement"},
           router_opts: [
             repo_info_fun: fn _ ->
               %{path: "/local/minga", basename: "minga", remote_url: nil}
             end,
             workers_fun: fn _ -> [remote_worker] end
           ],
           remote_call_fun: remote_call_fun}
        )

      ref = Process.monitor(runner)

      assert_receive {:proposed_child_start, ^runner, %MingaAgent.Subagent.Handle{pid: ^child}}
      assert_receive {:DOWN, ^ref, :process, ^runner, _reason}
      refute_received {:remote_call, :attach, _args}
      refute_received {:remote_call, :send_prompt, _args}
    end

    test "explicit remote target refuses draining without falling back locally" do
      parent = fake_parent(self())

      remote_worker = %{
        server_name: "basement",
        node: :worker@basement,
        capabilities: %{os: :linux, draining?: false},
        matched_repo_path: "/srv/minga"
      }

      runner =
        start_supervised!(
          {Runner,
           parent: parent,
           owner_key: make_ref(),
           run_key: make_ref(),
           id: "agent-2",
           agent: :task,
           task: "Build Linux target",
           prompt: "build",
           host: {:remote, "basement"},
           router_opts: [
             repo_info_fun: fn _ ->
               %{path: "/local/minga", basename: "minga", remote_url: nil}
             end,
             workers_fun: fn _ -> [remote_worker] end
           ],
           remote_call_fun: fn _node, MingaAgent.RemoteAPI, :prepare_remote_subagent, _args, _t ->
             {:error, :draining}
           end}
        )

      assert_receive {:child_agent_event, "agent-2", ^runner, _run_key,
                      {:settled, :failed, msg, 1}}

      assert msg =~ "draining"
    end

    test "mid-task :noconnection settles cleanly with host, branch, and worktree context" do
      child = fake_child()

      state =
        Map.put(awaiting(child), :route, %{
          server_name: "basement",
          node: :worker@basement,
          token: "tok-1",
          worktree_path: "/srv/worktrees/agent-1",
          branch: "minga/subagent/agent-1",
          repo_root: "/srv/minga"
        })

      {:stop, :normal, updated} =
        Runner.handle_info({:DOWN, state.child_ref, :process, child, :noconnection}, state)

      assert updated.child == nil

      assert_receive {:child_agent_event, "agent-1", _runner, _run_key,
                      {:settled, :failed, message, 1}}

      assert message =~ "Lost connection to remote host basement"
      assert message =~ "minga/subagent/agent-1"
      assert message =~ "/srv/worktrees/agent-1"
      assert message =~ "session-1"
    end

    test "falls back to local execution when remote preparation exits under :auto" do
      test_pid = self()
      parent = fake_parent(test_pid, stub_subagent_context())
      local_child = fake_child()
      local_manager = fake_local_manager(test_pid, local_child)

      remote_worker = %{
        server_name: "basement",
        node: :worker@basement,
        capabilities: %{os: :linux, draining?: false},
        matched_repo_path: "/srv/minga"
      }

      runner =
        start_supervised!(
          {Runner,
           parent: parent,
           owner_key: make_ref(),
           run_key: make_ref(),
           id: "agent-3",
           agent: :task,
           task: "Fallback on start exit",
           prompt: "run fallback",
           host: :auto,
           session_manager: local_manager,
           router_opts: [
             repo_info_fun: fn _ ->
               %{path: "/local/minga", basename: "minga", remote_url: nil}
             end,
             dirty_files_fun: fn _ -> [] end,
             workers_fun: fn _ -> [remote_worker] end
           ],
           remote_call_fun: fn _node, MingaAgent.RemoteAPI, :prepare_remote_subagent, _args, _t ->
             exit(:noproc)
           end}
        )

      assert_receive {:local_fallback_started, "Fallback on start exit"}

      assert_receive {:proposed_child_start, ^runner,
                      %MingaAgent.Subagent.Handle{session_id: "local-fallback-1"}}
    end

    for host <- [:auto, {:remote, "basement"}] do
      @tag host: host
      test "an older broker never receives an eager launch for #{inspect(host)}", %{host: host} do
        test_pid = self()
        parent = fake_parent(test_pid, stub_subagent_context())
        local_manager = fake_local_manager(test_pid, fake_child())
        remote_node = :worker@basement

        remote_worker = %{
          server_name: "basement",
          node: remote_node,
          capabilities: %{os: :linux, draining?: false},
          matched_repo_path: "/srv/minga"
        }

        remote_call_fun = fn ^remote_node, MingaAgent.RemoteAPI = mod, name, args, _ ->
          send(test_pid, {:old_broker_rpc, name})

          case name do
            :prepare_remote_subagent ->
              :erlang.error({:exception, :undef, [{mod, name, args, []}]})

            :start_remote_subagent ->
              flunk("the legacy RPC would publish before Session accepts the child")
          end
        end

        runner =
          start_supervised!(
            {Runner,
             parent: parent,
             owner_key: make_ref(),
             run_key: make_ref(),
             id: "agent-1",
             agent: :task,
             task: "check older broker",
             prompt: "run on a compatible host",
             host: host,
             session_manager: local_manager,
             router_opts: [
               repo_info_fun: fn _ ->
                 %{path: "/local/minga", basename: "minga", remote_url: nil}
               end,
               dirty_files_fun: fn _ -> [] end,
               workers_fun: fn _ -> [remote_worker] end
             ],
             remote_call_fun: remote_call_fun}
          )

        assert_receive {:old_broker_rpc, :prepare_remote_subagent}
        assert_old_broker_outcome(host, runner)
        refute_received {:old_broker_rpc, :start_remote_subagent}
      end
    end

    test "failure to attach an already accepted remote child retires it instead of launching a second child" do
      test_pid = self()
      parent = fake_parent(test_pid, stub_subagent_context())
      local_manager = fake_local_manager(test_pid, fake_child())
      remote_child = fake_remote_child()
      remote_node = :worker@basement

      remote_worker = %{
        server_name: "basement",
        node: remote_node,
        capabilities: %{os: :linux, draining?: false},
        matched_repo_path: "/srv/minga"
      }

      remote_call_fun = fn
        ^remote_node, MingaAgent.RemoteAPI, :prepare_remote_subagent, [launch, _opts], _t ->
          prepared_remote(launch, test_pid, remote_child,
            session_id: "remote-sess-abort",
            token: "tok-abort"
          )

        ^remote_node, MingaAgent.RemoteAPI, :attach, _, _ ->
          exit(:shutdown)
      end

      runner =
        start_supervised!(
          {Runner,
           parent: parent,
           owner_key: make_ref(),
           run_key: make_ref(),
           id: "agent-4",
           agent: :task,
           task: "Failed attach",
           prompt: "do not retry elsewhere",
           host: :auto,
           session_manager: local_manager,
           router_opts: [
             repo_info_fun: fn _ ->
               %{path: "/local/minga", basename: "minga", remote_url: nil}
             end,
             dirty_files_fun: fn _ -> [] end,
             workers_fun: fn _ -> [remote_worker] end
           ],
           remote_call_fun: remote_call_fun}
        )

      assert_receive {:proposed_child_start, ^runner, %{pid: ^remote_child}}

      assert_receive {:child_agent_event, "agent-4", ^runner, _run_key,
                      {:settled, :failed, message, 1}}

      assert message =~ "Could not attach"
      refute_received {:local_fallback_started, _}
    end
  end

  defp assert_old_broker_outcome(:auto, runner) do
    assert_receive {:local_fallback_started, "check older broker"}
    assert_receive {:proposed_child_start, ^runner, %{session_id: "local-fallback-1"}}
  end

  defp assert_old_broker_outcome({:remote, "basement"}, runner) do
    assert_receive {:child_agent_event, "agent-1", ^runner, _run_key,
                    {:settled, :failed, message, 1}}

    assert message =~ ~s(Remote host "basement" needs a Minga update)
    refute_received {:local_fallback_started, _task}
  end

  defp stub_subagent_context do
    MingaAgent.SubagentContext.new(
      provider_module: Minga.Test.StubProvider,
      provider_name: "stub",
      provider_id: "stub",
      provider_source: {:test, :stub},
      project_root: "/local/minga"
    )
  end

  defp fake_local_manager(test_pid, child_pid) do
    spawn_link(fn -> fake_local_manager_loop(test_pid, child_pid) end)
  end

  defp fake_local_manager_loop(test_pid, child_pid) do
    receive do
      {:"$gen_call", from,
       {:prepare_runner_child, %Launch{} = launch, task, _call, _prepare, _discard}} ->
        send(test_pid, {:local_fallback_started, task})

        handle =
          Handle.new(
            session_id: "local-fallback-1",
            pid: child_pid,
            parent_pid: launch.parent,
            task: task,
            child_id: launch.child_id
          )

        GenServer.reply(from, {:ok, Launch.prepared(launch, self(), child_pid), handle, "token"})
        fake_local_manager_loop(test_pid, child_pid)

      {:"$gen_call", from, _other} ->
        GenServer.reply(from, :ok)
        fake_local_manager_loop(test_pid, child_pid)
    end
  end

  defp fake_parent(
         test_pid,
         ctx \\ %{MingaAgent.SubagentContext.default() | project_root: "/local/minga"},
         start_result \\ :ok
       ) do
    spawn_link(fn -> fake_parent_loop(test_pid, ctx, start_result) end)
  end

  defp fake_parent_loop(test_pid, ctx, start_result) do
    receive do
      {:"$gen_call", from, {:child_start_context, _id, _seq, _key}} ->
        GenServer.reply(from, {:ok, ctx, %{}})
        fake_parent_loop(test_pid, ctx, start_result)

      {:"$gen_call", {runner, _} = from, {:accept_child_start, _receipt, handle, _key}} ->
        send(test_pid, {:proposed_child_start, runner, handle})
        GenServer.reply(from, start_result)
        fake_parent_loop(test_pid, ctx, start_result)

      {:"$gen_call", from, {:authorize_child_prompt, _id, _seq, _key}} ->
        GenServer.reply(from, :ok)
        fake_parent_loop(test_pid, ctx, start_result)

      other ->
        send(test_pid, other)
        fake_parent_loop(test_pid, ctx, start_result)
    end
  end

  defp prepared_remote(launch, manager, child, metadata) do
    info =
      Map.merge(
        %{pid: child, model: nil, worktree_path: nil, repo_root: "/srv/minga", branch: nil},
        Map.new(metadata)
      )

    {:ok, Launch.prepared(launch, manager, child), info}
  end

  defp fake_remote_child do
    spawn_link(fn ->
      receive do
        :stop -> :ok
      end
    end)
  end
end
