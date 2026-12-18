defmodule MingaAgent.Tools.ChildAgentsRoutingTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Tool.Context
  alias MingaAgent.Tool.Invocation
  alias MingaAgent.Tools.ChildAgents

  test "task tool schema and argument parsing validate host, platform, and worktree" do
    specs = ChildAgents.specs()
    task_spec = Enum.find(specs, &(&1.name == "task"))
    props = task_spec.parameter_schema["properties"]["tasks"]["items"]["properties"]

    assert Map.has_key?(props, "host")
    assert Map.has_key?(props, "platform")
    assert Map.has_key?(props, "worktree")
    assert props["platform"]["enum"] == ["any", "linux", "macos"]

    test_pid = self()

    invocation = %Invocation{
      request_id: "request",
      checkpoint_id: "checkpoint",
      call_id: "call",
      name: "task",
      arguments: %{}
    }

    parent =
      spawn_link(fn ->
        receive do
          {:"$gen_call", from, {:child_tool, ^invocation, {:spawn, _ctx, tasks}}} ->
            send(test_pid, {:captured_tasks, tasks})
            GenServer.reply(from, {:ok, []})
        end
      end)

    ctx =
      Context.new(project_root: "/tmp", metadata: %{session_jobs?: true, parent_session: parent})
      |> Context.bind_session_invocation(parent, invocation, "parent-task")

    run_task = task_spec.build.(ctx)

    assert {:ok, _} =
             run_task.(%{
               "context" => "ctx",
               "tasks" => [
                 %{
                   "task" => "Run Linux checks",
                   "host" => "basement",
                   "platform" => "linux",
                   "worktree" => true
                 },
                 %{
                   "task" => "Run local macOS edit",
                   "host" => "local",
                   "platform" => "macos",
                   "worktree" => false
                 }
               ]
             })

    assert_receive {:captured_tasks, [first, second]}
    assert first.host == {:remote, "basement"}
    assert first.platform == :linux
    assert first.worktree == true
    assert second.host == :local
    assert second.platform == :macos
    assert second.worktree == false

    assert {:error, "Task 1: platform must be \"any\", \"linux\", or \"macos\"; got \"solaris\"."} =
             run_task.(%{
               "context" => "ctx",
               "tasks" => [%{"task" => "bad", "platform" => "solaris"}]
             })

    assert {:error, "Task 1: worktree must be a boolean; got \"yes\"."} =
             run_task.(%{
               "context" => "ctx",
               "tasks" => [%{"task" => "bad", "worktree" => "yes"}]
             })
  end
end
