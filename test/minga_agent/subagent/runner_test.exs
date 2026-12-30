defmodule MingaAgent.Subagent.RunnerTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Subagent.Runner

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

      {:"$gen_call", from, :local_child_context} ->
        GenServer.reply(from, {MingaAgent.SubagentContext.default(), []})

      {:"$gen_call", from, _request} ->
        GenServer.reply(from, [])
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
      run_seq: 1,
      stop_target: nil,
      last_error: nil
    }
  end

  test "a message that reaches a child just gone idle becomes the request, and only its turn settles it" do
    child = fake_child()

    {:noreply, state} = Runner.handle_cast({:steer, "also check x"}, awaiting(child))
    # The idle event of the turn that ended before the message arrived.
    {:noreply, state} = Runner.handle_info({:agent_event, child, {:status_changed, :idle}}, state)
    refute_received {:child_agent_event, "agent-1", _runner, {:settled, _outcome, _text, _seq}}

    {:noreply, state} =
      Runner.handle_info({:agent_event, child, {:status_changed, :thinking}}, state)

    {:noreply, _state} =
      Runner.handle_info({:agent_event, child, {:status_changed, :idle}}, state)

    assert_received {:child_agent_event, "agent-1", _runner, {:settled, :completed, _text, 1}}
  end

  test "follow_up updates run_seq and tags the subsequent settled event with the new sequence" do
    child = fake_child()
    idle = %{awaiting(child) | phase: :idle, run_seq: 1}

    {:noreply, running} = Runner.handle_cast({:follow_up, "second pass", 4}, idle)

    {:noreply, running} =
      Runner.handle_info({:agent_event, child, {:status_changed, :thinking}}, running)

    {:noreply, settled} =
      Runner.handle_info({:agent_event, child, {:status_changed, :idle}}, running)

    assert settled.phase == :idle

    assert_received {:child_agent_event, "agent-1", _runner, {:settled, :completed, _text, 4}}
  end

  test "a message for a child that went idle and whose runner has settled goes back to the parent" do
    state = %{awaiting(fake_child()) | phase: :idle}
    {:noreply, _state} = Runner.handle_cast({:steer, "also check x"}, state)
    assert_received {:child_agent_event, "agent-1", _runner, {:steer_missed, "also check x"}}
  end

  @tag :tmp_dir
  test "default local task, scout and reviewer pass installed Help to the first child request", %{
    tmp_dir: root
  } do
    owner = self()
    session_opts = MingaAgent.Test.HelpTransportFixture.session_options(owner, root)

    parent =
      fake_parent(owner, %{
        MingaAgent.SubagentContext.default()
        | project_root: root,
          model: MingaAgent.Test.ModelSelectionFixture.model_intent()
      })

    manager = spawn_link(fn -> help_child_manager(session_opts) end)
    local_node = node()

    for agent <- [:task, :scout, :reviewer] do
      runner =
        start_supervised!(
          {Runner,
           parent: parent,
           id: "help-#{agent}",
           agent: agent,
           task: "Learn a supported command",
           prompt: "Learn a supported command",
           host: :local,
           session_manager: manager},
          id: agent
        )

      assert_receive {:child_help_schema, ^local_node, names}
      assert Enum.count(names, &(&1 == "minga_help")) == 1
      assert "write_file" in names == (agent == :task)
      assert_receive {:child_help_answer, ^local_node, answer}
      assert answer =~ "Minga host, build "
      assert answer =~ "```elixir\nuse Minga.Config"
      assert_receive {:child_agent_event, _, ^runner, {:settled, _outcome, _answer, 1}}
      assert :ok = stop_supervised(agent)
    end
  end

  defp help_child_manager(fixture_opts) do
    receive do
      {:"$gen_call", from, {:start_background_subagent, parent, task, opts}} ->
        child_opts = Keyword.fetch!(opts, :session_opts)
        provider_opts = Keyword.merge(fixture_opts[:provider_opts], child_opts[:provider_opts])

        opts =
          child_opts |> Keyword.merge(fixture_opts) |> Keyword.put(:provider_opts, provider_opts)

        {:ok, child} = MingaAgent.Session.start_link(opts)

        handle =
          MingaAgent.Subagent.Handle.new(
            session_id: MingaAgent.Session.session_id(child),
            pid: child,
            parent_pid: parent,
            task: task
          )

        GenServer.reply(from, {:ok, handle})

      {:"$gen_call", from, _other} ->
        GenServer.reply(from, :ok)
    end

    help_child_manager(fixture_opts)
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

      assert_receive {:remote_start_opts, remote_opts}
      assert remote_opts[:worktree?] == true
      assert remote_opts[:repo_root] == "/srv/minga"

      assert_receive {:attached_driver, ^runner}

      assert_receive {:minga_event, :background_subagent_started,
                      %MingaAgent.Subagent.Handle{
                        session_id: "remote-sess-1",
                        host: "basement",
                        node: ^remote_node,
                        branch: "minga/subagent/agent-1",
                        worktree_path: "/srv/worktrees/agent-1"
                      }}

      assert_receive {:child_agent_event, "agent-1", ^runner,
                      {:started, "remote-sess-1", "claude-sonnet-4-6",
                       %{
                         remote_host: "basement",
                         branch: "minga/subagent/agent-1",
                         worktree_path: "/srv/worktrees/agent-1"
                       }}}

      assert_receive {:remote_prompt, ^runner, "run tests"}

      send(runner, {:agent_event, child, {:status_changed, :thinking}})
      send(runner, {:agent_event, child, {:status_changed, :idle}})

      assert_receive {:child_agent_event, "agent-1", ^runner,
                      {:settled, :completed, "All 42 Linux tests passed.", 1}}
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

      assert_receive {:child_agent_event, "agent-2", ^runner, {:settled, :failed, msg, 1}}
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

      assert_received {:child_agent_event, "agent-1", _runner, {:settled, :failed, message, 1}}
      assert message =~ "Lost connection to remote host basement"
      assert message =~ "minga/subagent/agent-1"
      assert message =~ "/srv/worktrees/agent-1"
      assert message =~ "session-1"
    end

    test "falls back to local execution when :start_remote_subagent returns {:exit, reason} under :auto" do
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
           remote_call_fun: fn _node, MingaAgent.RemoteAPI, :start_remote_subagent, _args, _t ->
             exit(:noproc)
           end}
        )

      assert_receive {:local_fallback_started, "Fallback on start exit"}

      assert_receive {:child_agent_event, "agent-3", ^runner, {:started, "local-fallback-1", nil}}
    end

    test "cleans up remote session and worktree and falls back locally when :attach returns {:exit, reason} under :auto" do
      test_pid = self()
      parent = fake_parent(test_pid, stub_subagent_context())
      local_child = fake_child()
      local_manager = fake_local_manager(test_pid, local_child)
      remote_child = fake_remote_child()
      remote_node = :worker@basement

      remote_worker = %{
        server_name: "basement",
        node: remote_node,
        capabilities: %{os: :linux, draining?: false},
        matched_repo_path: "/srv/minga"
      }

      remote_call_fun = fn
        ^remote_node, MingaAgent.RemoteAPI, :start_remote_subagent, _args, _t ->
          {:ok,
           %{
             session_id: "remote-sess-abort",
             pid: remote_child,
             token: "tok-abort",
             model: "claude-sonnet-4-6",
             worktree_path: "/srv/worktrees/agent-4",
             branch: "minga/subagent/agent-4",
             repo_root: "/srv/minga"
           }}

        ^remote_node,
        MingaAgent.RemoteAPI,
        :attach,
        ["remote-sess-abort", "tok-abort", _, _],
        _ ->
          exit(:shutdown)

        ^remote_node,
        MingaAgent.RemoteAPI,
        :stop_session,
        ["remote-sess-abort", "tok-abort"],
        _ ->
          send(test_pid, {:cleaned_remote_session, "remote-sess-abort"})
          :ok

        ^remote_node,
        MingaAgent.RemoteAPI,
        :remove_remote_worktree,
        ["/srv/minga", "/srv/worktrees/agent-4", [branch: "minga/subagent/agent-4"]],
        _ ->
          send(
            test_pid,
            {:cleaned_remote_worktree, "/srv/worktrees/agent-4", "minga/subagent/agent-4"}
          )

          :ok
      end

      runner =
        start_supervised!(
          {Runner,
           parent: parent,
           id: "agent-4",
           agent: :task,
           task: "Fallback on attach exit",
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
           remote_call_fun: remote_call_fun}
        )

      assert_receive {:cleaned_remote_session, "remote-sess-abort"}

      assert_receive {:cleaned_remote_worktree, "/srv/worktrees/agent-4",
                      "minga/subagent/agent-4"}

      assert_receive {:local_fallback_started, "Fallback on attach exit"}

      assert_receive {:child_agent_event, "agent-4", ^runner, {:started, "local-fallback-1", nil}}
    end

    test "explicit remote target settles failed without falling back when :attach returns {:exit, reason}" do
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
        ^remote_node, MingaAgent.RemoteAPI, :start_remote_subagent, _args, _t ->
          {:ok,
           %{
             session_id: "remote-sess-named",
             pid: remote_child,
             token: "tok-named",
             model: "claude-sonnet-4-6",
             worktree_path: "/srv/worktrees/agent-5",
             branch: "minga/subagent/agent-5",
             repo_root: "/srv/minga"
           }}

        ^remote_node, MingaAgent.RemoteAPI, :attach, _, _ ->
          exit(:noproc)

        ^remote_node,
        MingaAgent.RemoteAPI,
        :stop_session,
        ["remote-sess-named", "tok-named"],
        _ ->
          send(test_pid, {:cleaned_remote_session, "remote-sess-named"})
          :ok

        ^remote_node, MingaAgent.RemoteAPI, :remove_remote_worktree, _, _ ->
          send(test_pid, {:cleaned_remote_worktree, "/srv/worktrees/agent-5"})
          :ok
      end

      runner =
        start_supervised!(
          {Runner,
           parent: parent,
           id: "agent-5",
           agent: :task,
           task: "Named attach exit",
           prompt: "run named",
           host: {:remote, "basement"},
           session_manager: local_manager,
           router_opts: [
             repo_info_fun: fn _ ->
               %{path: "/local/minga", basename: "minga", remote_url: nil}
             end,
             workers_fun: fn _ -> [remote_worker] end
           ],
           remote_call_fun: remote_call_fun}
        )

      assert_receive {:cleaned_remote_session, "remote-sess-named"}
      assert_receive {:cleaned_remote_worktree, "/srv/worktrees/agent-5"}
      assert_receive {:child_agent_event, "agent-5", ^runner, {:settled, :failed, msg, 1}}
      assert msg =~ "Could not attach to remote child on basement"
      refute_receive {:local_fallback_started, _}, 50
    end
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
      {:"$gen_call", from, {:start_background_subagent, _parent_pid, task, opts}} ->
        send(test_pid, {:local_fallback_started, task})

        handle =
          MingaAgent.Subagent.Handle.new(
            session_id: "local-fallback-1",
            pid: child_pid,
            parent_pid: test_pid,
            task: task,
            child_id: Keyword.get(opts, :child_id)
          )

        GenServer.reply(from, {:ok, handle})
        fake_local_manager_loop(test_pid, child_pid)

      {:"$gen_call", from, _other} ->
        GenServer.reply(from, :ok)
        fake_local_manager_loop(test_pid, child_pid)
    end
  end

  defp fake_parent(
         test_pid,
         ctx \\ %{MingaAgent.SubagentContext.default() | project_root: "/local/minga"}
       ) do
    spawn_link(fn -> fake_parent_loop(test_pid, ctx) end)
  end

  defp fake_parent_loop(test_pid, ctx) do
    receive do
      {:"$gen_call", from, :subagent_context} ->
        GenServer.reply(from, ctx)
        fake_parent_loop(test_pid, ctx)

      {:"$gen_call", from, :local_child_context} ->
        GenServer.reply(from, {ctx, []})
        fake_parent_loop(test_pid, ctx)

      {:"$gen_call", from, :session_id} ->
        GenServer.reply(from, "parent-session-1")
        fake_parent_loop(test_pid, ctx)

      {:"$gen_call", from, :list_tool_trust} ->
        GenServer.reply(from, %{})
        fake_parent_loop(test_pid, ctx)

      other ->
        send(test_pid, other)
        fake_parent_loop(test_pid, ctx)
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
