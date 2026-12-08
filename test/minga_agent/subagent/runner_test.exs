defmodule MingaAgent.Subagent.RunnerTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Subagent.Runner

  # A stand-in child session: it admits every prompt as a new turn and has no messages.
  defp fake_child do
    spawn_link(fn -> answer_calls() end)
  end

  defp answer_calls do
    receive do
      {:"$gen_call", from, {:send_prompt, _prompt}} -> GenServer.reply(from, :ok)
      {:"$gen_call", from, _request} -> GenServer.reply(from, [])
    end

    answer_calls()
  end

  defp awaiting(child) do
    %{
      parent: self(),
      id: "agent-1",
      agent: :task,
      task: "work",
      first_prompt: "work",
      manager: :no_session_manager,
      child: child,
      session_id: "session-1",
      phase: {:awaiting, 0, true},
      stop_target: nil,
      last_error: nil
    }
  end

  test "a message that reaches a child just gone idle becomes the request, and only its turn settles it" do
    child = fake_child()

    {:noreply, state} = Runner.handle_cast({:steer, "also check x"}, awaiting(child))
    # The idle event of the turn that ended before the message arrived.
    {:noreply, state} = Runner.handle_info({:agent_event, child, {:status_changed, :idle}}, state)
    refute_received {:child_agent_event, "agent-1", _runner, {:settled, _outcome, _text}}

    {:noreply, state} =
      Runner.handle_info({:agent_event, child, {:status_changed, :thinking}}, state)

    {:noreply, _state} =
      Runner.handle_info({:agent_event, child, {:status_changed, :idle}}, state)

    assert_received {:child_agent_event, "agent-1", _runner, {:settled, :completed, _text}}
  end

  test "a message for a child that went idle and whose runner has settled goes back to the parent" do
    state = %{awaiting(fake_child()) | phase: :idle}
    {:noreply, _state} = Runner.handle_cast({:steer, "also check x"}, state)
    assert_received {:child_agent_event, "agent-1", _runner, {:steer_missed, "also check x"}}
  end

  describe "remote subagent lifecycle" do
    test "starts a remote worktree session, sends prompts via RemoteAPI, and settles with answer" do
      test_pid = self()
      parent = fake_parent(test_pid)
      child = fake_remote_child()
      remote_node = :worker@basement

      Minga.Events.subscribe(:background_subagent_started)

      on_exit(fn -> Minga.Events.unsubscribe(:background_subagent_started) end)

      remote_worker = %{
        server_name: "basement",
        node: remote_node,
        capabilities: %{os: :linux, draining?: false},
        matched_repo_path: "/srv/minga"
      }

      remote_call_fun = fn
        ^remote_node, MingaAgent.RemoteAPI, :start_remote_subagent, [opts], _timeout ->
          send(test_pid, {:remote_start_opts, opts})

          {:ok,
           %{
             session_id: "remote-sess-1",
             pid: child,
             token: "tok-123",
             model: "claude-sonnet-4-6",
             worktree_path: "/srv/worktrees/agent-1",
             branch: "minga/subagent/agent-1",
             repo_root: "/srv/minga"
           }}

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

        ^remote_node, MingaAgent.RemoteAPI, :stop_session, ["remote-sess-1", "tok-123"], _ ->
          :ok
      end

      runner =
        start_supervised!(
          {Runner,
           parent: parent,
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

      assert_receive {:remote_start_opts, remote_opts}, 1_000
      assert remote_opts[:worktree?] == true
      assert remote_opts[:repo_root] == "/srv/minga"

      assert_receive {:attached_driver, ^runner}, 1_000

      assert_receive {:minga_event, :background_subagent_started,
                      %MingaAgent.Subagent.Handle{
                        session_id: "remote-sess-1",
                        host: "basement",
                        node: ^remote_node,
                        branch: "minga/subagent/agent-1",
                        worktree_path: "/srv/worktrees/agent-1"
                      }},
                     1_000

      assert_receive {:child_agent_event, "agent-1", ^runner,
                      {:started, "remote-sess-1", "claude-sonnet-4-6",
                       %{
                         remote_host: "basement",
                         branch: "minga/subagent/agent-1",
                         worktree_path: "/srv/worktrees/agent-1"
                       }}},
                     1_000

      assert_receive {:remote_prompt, ^runner, "run tests"}, 1_000

      send(runner, {:agent_event, child, {:status_changed, :thinking}})
      send(runner, {:agent_event, child, {:status_changed, :idle}})

      assert_receive {:child_agent_event, "agent-1", ^runner,
                      {:settled, :completed, "All 42 Linux tests passed."}},
                     1_000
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
           remote_call_fun: fn _node, MingaAgent.RemoteAPI, :start_remote_subagent, _args, _t ->
             {:error, :draining}
           end}
        )

      assert_receive {:child_agent_event, "agent-2", ^runner, {:settled, :failed, msg}}, 1_000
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
        Runner.handle_info({:DOWN, make_ref(), :process, child, :noconnection}, state)

      assert updated.child == nil

      assert_received {:child_agent_event, "agent-1", _runner, {:settled, :failed, message}}
      assert message =~ "Lost connection to remote host basement"
      assert message =~ "minga/subagent/agent-1"
      assert message =~ "/srv/worktrees/agent-1"
      assert message =~ "session-1"
    end
  end

  defp fake_parent(test_pid) do
    spawn_link(fn -> fake_parent_loop(test_pid) end)
  end

  defp fake_parent_loop(test_pid) do
    receive do
      {:"$gen_call", from, :subagent_context} ->
        ctx = %{MingaAgent.SubagentContext.default() | project_root: "/local/minga"}
        GenServer.reply(from, ctx)
        fake_parent_loop(test_pid)

      {:"$gen_call", from, :session_id} ->
        GenServer.reply(from, "parent-session-1")
        fake_parent_loop(test_pid)

      {:"$gen_call", from, :list_tool_trust} ->
        GenServer.reply(from, %{})
        fake_parent_loop(test_pid)

      other ->
        send(test_pid, other)
        fake_parent_loop(test_pid)
    end
  end

  defp fake_remote_child do
    spawn_link(fn ->
      receive do
        :stop -> :ok
      end
    end)
  end
end
