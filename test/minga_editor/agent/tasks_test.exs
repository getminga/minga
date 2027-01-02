defmodule MingaEditor.Agent.TasksTest do
  use ExUnit.Case, async: true

  alias MingaAgent.Event.ToolEnd
  alias MingaAgent.Event.ToolStart
  alias MingaAgent.ToolApproval.Preview
  alias MingaAgent.ToolApproval.Public
  alias MingaAgent.ToolApproval.Target
  alias MingaAgent.TodoItem
  alias MingaEditor.Agent.Tasks
  alias MingaEditor.Agent.Tasks.Entry
  alias MingaEditor.Agent.Tasks.Subagent

  defp session, do: spawn(fn -> :ok end)

  defp approval(id, creates_file? \\ true) do
    Public.new(
      Target.new("session-#{id}", "request-#{id}", "call-#{id}"),
      "write_file",
      %{"path" => "test/usage_limit_test.exs"},
      Preview.new(:diff, "Create test/usage_limit_test.exs +86", ["+ defmodule"],
        creates_file?: creates_file?
      )
    )
  end

  defp entry(tasks, pid) do
    {:ok, entry} = Tasks.fetch(tasks, pid)
    entry
  end

  defp state(tasks, pid), do: tasks |> entry(pid) |> Entry.state()

  describe "a task's state" do
    setup do
      pid = session()
      {:ok, pid: pid, tasks: Tasks.follow(Tasks.new(), pid, 0, title: "Add tests")}
    end

    test "every state a task shows comes from its session's events", %{pid: pid, tasks: tasks} do
      cases = [
        {[], nil},
        {[{:status_changed, :thinking}], :working},
        {[{:status_changed, :thinking}, {:status_changed, :idle}], :done},
        {[{:status_changed, :thinking}, {:approval_pending, approval(1)}], :needs_you},
        {[{:status_changed, :thinking}, {:retry_scheduled, 40_000, "HTTP 429"}], :waiting},
        {[{:status_changed, :thinking}, {:model_limit_reached, "Pro limit reached"}], :waiting},
        {[{:status_changed, :thinking}, {:error, "test run crashed"}], :failed},
        {[{:question_requested, :q1, "Which file?"}], :needs_you},
        {[{:question_requested, :q1, "Which file?"}, {:question_answered, :q1}], nil},
        {[{:status_changed, :thinking}, {:status_changed, :stopped}], :stopped},
        {[{:continue_target_changed, {"record", "stopped-turn"}}, {:status_changed, :stopped}],
         :stopped},
        # A restored conversation that never ran a turn is at rest, not stopped.
        {[{:status_changed, :stopped}], nil},
        {[{:status_changed, :idle}, {:status_changed, :stopped}], nil}
      ]

      for {events, expected} <- cases do
        observed = Enum.reduce(events, tasks, &Tasks.observe(&2, pid, &1, 10))

        assert state(observed, pid) == expected,
               "#{inspect(events)} should be #{inspect(expected)}"
      end
    end

    test "a stopped session snapshot restores the exact Continue action without a live status event",
         %{pid: pid} do
      target = {"record", "stopped-turn"}
      entry = %{Entry.new(pid, 0, 0) | task_id: "record"}

      snapshot = %{
        status: :stopped,
        continue_target: target,
        checklist: MingaAgent.Checklist.new(),
        pending_approval: nil,
        pending_question: nil
      }

      restored = Entry.observe(entry, {:editor_snapshot, "record", snapshot}, 1)
      assert Entry.retry_action(restored, MapSet.new()) == {:continue, target}
    end

    test "a session's turn can be stopped while it reports one, without counting as progress", %{
      pid: pid,
      tasks: tasks
    } do
      assert Tasks.stoppable(tasks) == []
      {:ok, before} = Tasks.fetch(tasks, pid)

      working = Tasks.observe(tasks, pid, {:stop_target_changed, {"record", "turn-1"}}, 9_999)
      assert Tasks.stoppable(working) == [{pid, {"record", "turn-1"}}]

      {:ok, entry} = Tasks.fetch(working, pid)
      assert entry.changed_at == before.changed_at

      ended = Tasks.observe(working, pid, {:stop_target_changed, nil}, 9_999)
      assert Tasks.stoppable(ended) == []
    end

    test "a restarted session has no turn to stop until it reports one", %{pid: pid, tasks: tasks} do
      working = Tasks.observe(tasks, pid, {:stop_target_changed, {"record", "turn-1"}}, 1)
      replacement = session()

      assert working |> Tasks.replace(pid, replacement, 2) |> Tasks.stoppable() == []
    end

    test "reload and replacement retire a previous turn's Continue action", %{
      pid: pid,
      tasks: tasks
    } do
      target = {"record", "old-turn"}

      stopped =
        tasks
        |> Tasks.observe(pid, {:status_changed, :thinking}, 1)
        |> Tasks.observe(pid, {:status_changed, :stopped}, 2)
        |> Tasks.observe(pid, {:continue_target_changed, target}, 2)

      assert Entry.retry_action(entry(stopped, pid), MapSet.new()) == {:continue, target}
      replacement = session()

      for {current, owner} <- [
            {Tasks.observe(stopped, pid, {:status_changed, :idle}, 3), pid},
            {Tasks.replace(stopped, pid, replacement, 3), replacement}
          ] do
        cancelled_admission = Tasks.observe(current, owner, {:status_changed, :stopped}, 4)

        assert Entry.retry_action(entry(cancelled_admission, owner), MapSet.new()) == nil
      end
    end

    test "an open approval needs you before any other state", %{pid: pid, tasks: tasks} do
      tasks =
        tasks
        |> Tasks.observe(pid, {:error, "boom"}, 1)
        |> Tasks.observe(pid, {:approval_pending, approval(1)}, 2)

      assert state(tasks, pid) == :needs_you
    end

    test "the session resolving the approval clears it, and only the request it names", %{
      pid: pid,
      tasks: tasks
    } do
      pending = Tasks.observe(tasks, pid, {:approval_pending, approval(1)}, 1)

      assert pending
             |> Tasks.observe(pid, {:approval_resolved, approval(2).target, :approve}, 2)
             |> state(pid) ==
               :needs_you

      resolved =
        Tasks.observe(pending, pid, {:approval_resolved, approval(1).target, :approve}, 2)

      assert Tasks.approval(resolved, pid) == nil
    end

    test "a retried request that streams output is working again", %{pid: pid, tasks: tasks} do
      retrying =
        tasks
        |> Tasks.observe(pid, {:status_changed, :thinking}, 1)
        |> Tasks.observe(pid, {:retry_scheduled, 2_000, "HTTP 429"}, 2)
        |> Tasks.observe(pid, {:status_changed, :thinking}, 3)

      assert state(retrying, pid) == :waiting
      assert retrying |> Tasks.observe(pid, :output_streamed, 4) |> state(pid) == :working
    end

    test "a usage limit waits until the next turn starts", %{pid: pid, tasks: tasks} do
      limited =
        tasks
        |> Tasks.observe(pid, {:status_changed, :error}, 1)
        |> Tasks.observe(pid, {:model_limit_reached, "Pro limit reached"}, 1)

      assert limited |> Tasks.observe(pid, :output_streamed, 2) |> state(pid) == :waiting

      assert limited |> Tasks.observe(pid, {:status_changed, :thinking}, 3) |> state(pid) ==
               :working
    end

    test "working again clears a failure; a finished turn clears waiting", %{
      pid: pid,
      tasks: tasks
    } do
      failed = Tasks.observe(tasks, pid, {:error, "boom"}, 1)

      assert failed |> Tasks.observe(pid, {:status_changed, :thinking}, 2) |> state(pid) ==
               :working

      waiting =
        tasks
        |> Tasks.observe(pid, {:status_changed, :thinking}, 1)
        |> Tasks.observe(pid, {:retry_scheduled, 1_000, "HTTP 429"}, 2)

      assert waiting |> Tasks.observe(pid, {:status_changed, :idle}, 3) |> state(pid) == :done
    end
  end

  describe "a task that waits for you to save a file" do
    setup do
      pid = session()

      tasks =
        Tasks.new()
        |> Tasks.follow(pid, 0, title: "Record refunds")
        |> Tasks.observe(pid, {:status_changed, :tool_executing}, 1)
        |> Tasks.observe(
          pid,
          {:tool_started, %ToolStart{tool_call_id: "e1", name: "edit_file"}},
          1
        )
        |> Tasks.observe(pid, {:tool_waiting_for_save, "e1", "lib/ledger.ex"}, 2)

      {:ok, pid: pid, tasks: tasks}
    end

    test "needs you, and says which file to save", %{pid: pid, tasks: tasks} do
      assert state(tasks, pid) == :needs_you
      assert Tasks.needs_you_count(tasks) == 1

      assert Entry.words(entry(tasks, pid), 2) ==
               "Needs you · Waiting for you to save lib/ledger.ex"

      assert Entry.request(entry(tasks, pid)) == nil
    end

    test "works again once the edit is made or refused", %{pid: pid, tasks: tasks} do
      ended = %ToolEnd{tool_call_id: "e1", name: "edit_file", outcome: :complete}
      assert tasks |> Tasks.observe(pid, {:tool_ended, ended}, 3) |> state(pid) == :working
      assert tasks |> Tasks.observe(pid, {:tool_interrupted, "e1"}, 3) |> state(pid) == :working
    end

    test "a stop or a finished turn ends the wait", %{pid: pid, tasks: tasks} do
      assert tasks |> Tasks.observe(pid, {:status_changed, :stopped}, 3) |> state(pid) == :stopped
      assert tasks |> Tasks.observe(pid, {:status_changed, :idle}, 3) |> state(pid) == :done
    end

    test "an approval is asked before the wait is shown", %{pid: pid, tasks: tasks} do
      asking = Tasks.observe(tasks, pid, {:approval_pending, approval(1)}, 3)
      assert Entry.words(entry(asking, pid), 3) == "Needs you · wants to create a file"
    end
  end

  describe "a task's words" do
    setup do
      pid = session()
      {:ok, pid: pid, tasks: Tasks.follow(Tasks.new(), pid, 0)}
    end

    test "name what the task is doing in the state's own word", %{pid: pid, tasks: tasks} do
      todos = [
        %TodoItem{id: "1", description: "Read", status: :done},
        %TodoItem{id: "2", description: "Edit", status: :in_progress},
        %TodoItem{id: "3", description: "Test", status: :pending}
      ]

      working =
        tasks
        |> Tasks.observe(pid, {:status_changed, :tool_executing}, 1)
        |> Tasks.observe(
          pid,
          {:tool_started, %ToolStart{tool_call_id: "t1", name: "edit_file"}},
          1
        )
        |> Tasks.observe(pid, {:todo_plan_updated, todos}, 1)

      assert Entry.words(entry(working, pid), 1) == "Editing · step 2 of 3"

      needs_you = Tasks.observe(tasks, pid, {:approval_pending, approval(1)}, 1)

      assert Entry.words(entry(needs_you, pid), 1) ==
               "Needs you · wants to create a file"

      replacing = Tasks.observe(tasks, pid, {:approval_pending, approval(1, false)}, 1)

      assert Entry.words(entry(replacing, pid), 1) ==
               "Needs you · wants to write a file"

      waiting = Tasks.observe(tasks, pid, {:retry_scheduled, 40_000, "HTTP 429"}, 0)
      assert Entry.words(entry(waiting, pid), 0) == "Waiting · rate limited, retry in 40 s"
      assert Entry.words(entry(waiting, pid), 39_500) == "Waiting · rate limited, retry in 1 s"

      failed = Tasks.observe(tasks, pid, {:error, "test run crashed"}, 1)
      assert Entry.words(entry(failed, pid), 1) == "Failed · test run crashed"

      goal_only = Tasks.observe(tasks, pid, {:title_changed, "Add tests"}, 1)
      assert Entry.words(entry(goal_only, pid), 1) == "Starting"
    end

    test "an agent is titled by its first goal and keeps it", %{pid: pid, tasks: tasks} do
      assert Entry.title(entry(tasks, pid)) == "New agent"

      named =
        tasks
        |> Tasks.name(pid, "Add tests for the classifier\nwith a table")
        |> Tasks.name(pid, "Something later")

      assert Entry.title(entry(named, pid)) == "Add tests for the classifier"

      renamed = Tasks.observe(named, pid, {:title_changed, "Usage-limit tests"}, 1)
      assert Entry.title(entry(renamed, pid)) == "Usage-limit tests"
    end
  end

  describe "following sessions" do
    test "a session is followed from its subscription, and a late event cannot bring a stopped one back" do
      pid = session()

      assert Tasks.new() |> Tasks.observe(pid, {:status_changed, :thinking}, 1) |> Tasks.empty?()

      followed = Tasks.observe(Tasks.new(), pid, {:credentials_status, true}, 1)
      assert {:ok, _entry} = Tasks.fetch(followed, pid)

      forgotten = Tasks.forget(followed, pid)
      assert forgotten |> Tasks.observe(pid, {:status_changed, :idle}, 2) |> Tasks.empty?()
    end

    test "a session becomes a task row only once it has a goal" do
      cases = [
        {"an opened, never prompted conversation", [], false},
        {"a connection that comes and goes",
         [{:credentials_status, true}, {:connection_changed, :ready}], false},
        {"a provider failure before any prompt", [{:error, "provider exited"}], false},
        {"its first prompt names it", [{:title_changed, "Add tests"}], true},
        {"a prompt starts work", [{:status_changed, :thinking}], true},
        {"a finished turn", [{:status_changed, :thinking}, {:status_changed, :idle}], true},
        {"an untitled turn that fails", [{:status_changed, :thinking}, {:error, "HTTP 500"}],
         true},
        {"an untitled turn that is stopped",
         [{:status_changed, :thinking}, {:status_changed, :stopped}], true},
        {"an approval asks for you", [{:approval_pending, approval(1)}], true}
      ]

      for {label, events, shown?} <- cases do
        pid = session()

        tasks =
          Enum.reduce(events, Tasks.new() |> Tasks.follow(pid, 0), fn event, acc ->
            Tasks.observe(acc, pid, event, 1)
          end)

        assert Entry.goal?(entry(tasks, pid)) == shown?, label

        assert Enum.any?(Tasks.tree(tasks), &match?(%{item: %Entry{pid: ^pid}}, &1)) == shown?,
               label

        assert Tasks.empty?(tasks) == not shown?, label
      end
    end

    test "a task started from the drawer has its goal from the start" do
      pid = session()
      id = make_ref()
      {tasks, _seq} = Tasks.start(Tasks.new(), id, "Add tests", 0)
      tasks = Tasks.bind(tasks, id, pid, 1)

      assert [%{item: %Entry{pid: ^pid, title: "Add tests"}}] = Tasks.tree(tasks)
    end

    test "a disconnected node's tasks are forgotten" do
      pid = session()
      tasks = Tasks.follow(Tasks.new(), pid, 0)

      assert tasks |> Tasks.forget_node(:other@host) |> Tasks.fetch(pid) ==
               Tasks.fetch(tasks, pid)

      assert tasks |> Tasks.forget_node(node()) |> Tasks.empty?()
    end

    test "Entry.disconnect_remote marks a remote child failed with host attribution" do
      entry =
        1
        |> then(&Entry.new(session(), &1, 0))
        |> Entry.put_host("basement")
        |> Entry.observe({:status_changed, :thinking}, 1)

      disconnected = Entry.disconnect_remote(entry)
      assert Entry.state(disconnected) == :failed
      assert Entry.words(disconnected, 2) == "Failed · Disconnected from basement"
    end
  end

  describe "the task tree" do
    test "orders top-level tasks needs-you first, then working, waiting, stopped, failed and done" do
      seeds = [
        done: [{:status_changed, :thinking}, {:status_changed, :idle}],
        failed: [{:error, "crashed"}],
        stopped: [{:status_changed, :thinking}, {:status_changed, :stopped}],
        waiting: [{:retry_scheduled, 40_000, "HTTP 429"}],
        working: [{:status_changed, :thinking}],
        needs_you: [{:approval_pending, approval(1)}]
      ]

      tasks =
        Enum.reduce(seeds, Tasks.new(), fn {name, events}, acc ->
          pid = session()
          acc = Tasks.follow(acc, pid, 0, title: Atom.to_string(name))
          Enum.reduce(events, acc, &Tasks.observe(&2, pid, &1, 1))
        end)

      assert Enum.map(Tasks.tree(tasks), &{title(&1.item), Tasks.Entry.state(&1.item)}) == [
               {"needs_you", :needs_you},
               {"working", :working},
               {"waiting", :waiting},
               {"stopped", :stopped},
               {"failed", :failed},
               {"done", :done}
             ]
    end

    test "lists needs-you first, then by state, with subagents beneath their task" do
      [done, working, asks, child] = for _ <- 1..4, do: session()

      tasks =
        Tasks.new()
        |> Tasks.follow(done, 0, title: "Docs")
        |> Tasks.observe(done, {:status_changed, :thinking}, 1)
        |> Tasks.observe(done, {:status_changed, :idle}, 2)
        |> Tasks.follow(working, 0, title: "Plan limit")
        |> Tasks.observe(working, {:status_changed, :thinking}, 3)
        |> Tasks.follow(asks, 0, title: "Tests")
        |> Tasks.observe(asks, {:approval_pending, approval(1)}, 1)
        |> Tasks.follow(child, 5, title: "Background audit", parent: working)

      assert Enum.map(Tasks.tree(tasks), fn %{item: item, depth: depth} ->
               {title(item), depth}
             end) == [
               {"Tests", 0},
               {"Plan limit", 0},
               {"Background audit", 1},
               {"Docs", 0}
             ]

      assert Tasks.counts(tasks) == %{needs_you: 1, working: 1, done: 1}
      assert Tasks.needs_you_count(tasks) == 1
    end

    test "task children group by the call that started them and keep their final answers" do
      parent = session()
      [old, left, right] = for _ <- 1..3, do: session()
      earlier = {"request", "checkpoint", "earlier"}
      current = {"request", "checkpoint", "current"}

      spawn = fn child_id, call ->
        [
          parent: parent,
          title: child_id,
          spawn: %{
            child_id: child_id,
            call: call,
            session_id: "session-" <> child_id,
            brief: "brief " <> child_id
          }
        ]
      end

      started = fn call, entry_id ->
        {:tool_started,
         %ToolStart{
           tool_call_id: elem(call, 2),
           name: "task",
           invocation_key: call,
           entry_id: entry_id
         }}
      end

      tasks =
        Tasks.new()
        |> Tasks.follow(parent, 0, title: "Review", session_id: "parent-record")
        |> Tasks.observe(parent, started.(earlier, 3), 1)
        |> Tasks.follow(old, 1, spawn.("child-1", earlier))
        |> Tasks.observe(parent, started.(current, 7), 2)
        |> Tasks.follow(left, 2, spawn.("child-2", current))
        |> Tasks.follow(right, 2, spawn.("child-3", current))
        |> Tasks.observe(left, {:status_changed, :thinking}, 3)
        |> Tasks.observe(left, {:status_changed, :idle}, 4)
        |> Tasks.observe(
          parent,
          {:child_activity, "parent-record",
           %{
             "child-2" => %{
               call: current,
               task: "left task",
               status: {:ended, :completed},
               result: "left answer"
             }
           }},
          4
        )

      subagents = Tasks.subagents(tasks, entry(tasks, parent))

      assert Enum.map(subagents, &{&1.id, &1.entry_id, &1.result}) == [
               {"child-1", 3, nil},
               {"child-2", 7, "left answer"},
               {"child-3", 7, nil}
             ]

      assert [[%{id: "child-1"}], [%{id: "child-2"}, %{id: "child-3"}]] =
               Subagent.calls(subagents)

      assert Enum.map(Subagent.siblings(subagents, "child-3"), & &1.id) == ["child-2", "child-3"]

      task = entry(tasks, parent).task_id
      assert %Subagent{pid: ^right} = Tasks.subagent(tasks, {task, "child-3"})
      assert Tasks.parent_session(tasks, {task, "child-3"}) == parent
      assert Tasks.parent_session(tasks, {task, "child-9"}) == nil
    end

    test "a restarted session keeps its task; a stopped one is forgotten" do
      [old, new, child] = for _ <- 1..3, do: session()

      tasks =
        Tasks.new()
        |> Tasks.follow(old, 0, title: "Tests")
        |> Tasks.observe(old, {:approval_pending, approval(1)}, 1)
        |> Tasks.follow(child, 1, title: "Child", parent: old)
        |> Tasks.observe(old, {:status_changed, :thinking}, 1)
        |> Tasks.observe(old, {:retry_scheduled, 1_000, "HTTP 429"}, 1)
        |> Tasks.replace(old, new, 2)

      assert Entry.title(entry(tasks, new)) == "Tests"
      assert Tasks.approval(tasks, new) == nil
      assert entry(tasks, new) |> Entry.state() == :stopped
      assert entry(tasks, new) |> Entry.outcome() == :interrupted
      assert entry(tasks, child).parent == new
      assert Tasks.fetch(Tasks.forget(tasks, new), new) == :error
    end
  end

  describe "the needs-you alert" do
    setup do
      pid = session()
      {:ok, pid: pid, tasks: Tasks.follow(Tasks.new(), pid, 0, title: "Add tests")}
    end

    test "attention names the moment a task starts or stops needing you", %{pid: pid, tasks: idle} do
      asking = Tasks.observe(idle, pid, {:approval_pending, approval(1)}, 1)
      also_asking = Tasks.observe(asking, pid, {:question_requested, :q1, "Which file?"}, 2)
      answered = Tasks.observe(asking, pid, {:approval_resolved, approval(1).target, :approve}, 3)
      stranger = session()

      cases = [
        {idle, asking, :started},
        {Tasks.new(), asking, :started},
        {asking, also_asking, :unchanged},
        {asking, asking, :unchanged},
        {asking, answered, :ended},
        {asking, Tasks.forget(asking, pid), :ended},
        {idle, answered, :unchanged}
      ]

      for {before, now, expected} <- cases do
        assert Tasks.attention(before, now, pid) == expected
      end

      assert Tasks.attention(asking, asking, stranger) == :unchanged
    end

    test "an alert is posted, then withdrawn, and its task is still found by it", %{
      pid: pid,
      tasks: tasks
    } do
      id = <<1::128>>
      assert Tasks.posted_alert(tasks, pid) == nil
      assert Tasks.alerted_session(tasks, id) == :error

      posted = Tasks.post_alert(tasks, pid, id)
      assert Tasks.posted_alert(posted, pid) == id
      assert Tasks.alerted_session(posted, id) == {:ok, pid}

      withdrawn = Tasks.withdraw_alert(posted, pid)
      assert Tasks.posted_alert(withdrawn, pid) == nil
      assert Tasks.alerted_session(withdrawn, id) == {:ok, pid}
      assert Tasks.withdraw_alert(withdrawn, pid) == withdrawn

      assert Tasks.alerted_session(Tasks.forget(posted, pid), id) == :error
    end

    test "a restarted task keeps its alert's identity, withdrawn with the crashed session", %{
      pid: pid,
      tasks: tasks
    } do
      id = <<2::128>>
      new = session()
      restarted = tasks |> Tasks.post_alert(pid, id) |> Tasks.replace(pid, new, 5)

      assert Tasks.posted_alert(restarted, new) == nil
      assert Tasks.alerted_session(restarted, id) == {:ok, new}
    end
  end

  describe "truthful verification, checklist, and interrupted outcomes" do
    setup do
      pid = session()
      tasks = Tasks.follow(Tasks.new(), pid, 0, title: "Ship fix")
      {:ok, pid: pid, tasks: tasks}
    end

    test "failed shell verification never collapses a finished turn to :done", %{
      pid: pid,
      tasks: tasks
    } do
      for {outcome, code} <- [{:failed, 1}, {:timeout, nil}, {:crashed, 2}] do
        {:ok, range} = MingaAgent.Tool.Output.Range.new(:full, :bytes, 0, 4, 4)
        {:ok, output} = MingaAgent.Tool.Output.new("boom", :complete, range)

        ended = %ToolEnd{
          tool_call_id: "sh-1",
          name: "shell",
          outcome: :complete,
          result: "boom",
          output: MingaAgent.Tool.Output.with_job_verdict(output, {outcome, code})
        }

        settled =
          tasks
          |> Tasks.observe(pid, {:status_changed, :tool_executing}, 1)
          |> Tasks.observe(pid, {:tool_ended, ended}, 2)
          |> Tasks.observe(pid, {:status_changed, :idle}, 3)

        assert state(settled, pid) == :failed
        assert Entry.outcome(entry(settled, pid)) == :verification_failed
        assert Entry.words(entry(settled, pid), 3) == "Failed · verification failed"

        # Starting a fresh turn clears the previous turn's verification failure.
        retried =
          settled
          |> Tasks.observe(pid, {:status_changed, :thinking}, 4)
          |> Tasks.observe(pid, {:status_changed, :idle}, 5)

        assert state(retried, pid) == :done
        assert Entry.outcome(entry(retried, pid)) == :done
      end
    end

    test "a blocked checklist item never collapses a finished turn to :done", %{
      pid: pid,
      tasks: tasks
    } do
      todo = %MingaAgent.TodoItem{
        id: "t-1",
        description: "Wait for API key",
        status: :blocked,
        note: "missing env var"
      }

      settled =
        tasks
        |> Tasks.observe(pid, {:status_changed, :thinking}, 1)
        |> Tasks.observe(pid, {:todo_plan_updated, [todo]}, 2)
        |> Tasks.observe(pid, {:status_changed, :idle}, 3)

      assert state(settled, pid) == :waiting
      assert Entry.outcome(entry(settled, pid)) == :blocked
      assert Entry.words(entry(settled, pid), 3) == "Waiting · checklist item blocked"
    end

    test "an interrupted job prevents an idle session from reporting :done", %{
      pid: pid,
      tasks: tasks
    } do
      now = DateTime.from_unix!(1_700_000_000)

      job =
        MingaAgent.Session.JobLedger.Record.admit(
          "job-1",
          1,
          %{command: "mix test", cwd: "/tmp", background?: true, timeout_secs: 60},
          now
        )
        |> MingaAgent.Session.JobLedger.Record.interrupt(:restart, now)

      settled =
        tasks
        |> Tasks.observe(pid, {:status_changed, :thinking}, 1)
        |> Tasks.observe(pid, {:jobs_changed, [job]}, 2)
        |> Tasks.observe(pid, {:status_changed, :idle}, 3)

      assert state(settled, pid) == :stopped
      assert Entry.outcome(entry(settled, pid)) == :interrupted
      assert Entry.words(entry(settled, pid), 3) == "Interrupted"
    end

    test "restarting during a later turn reports interrupted instead of done until a fresh turn runs",
         %{pid: pid, tasks: tasks} do
      new_pid = session()

      mid_turn =
        tasks
        |> Tasks.observe(pid, {:status_changed, :thinking}, 1)
        |> Tasks.observe(pid, {:status_changed, :idle}, 2)
        |> Tasks.observe(pid, {:status_changed, :thinking}, 3)

      restarted = Entry.restart(entry(mid_turn, pid), new_pid, 4)
      assert restarted.turns == 1
      assert restarted.interrupted?
      assert Entry.state(restarted) == :stopped
      assert Entry.outcome(restarted) == :interrupted
      assert Entry.words(restarted, 4) == "Interrupted"

      resumed =
        restarted
        |> Entry.observe({:status_changed, :thinking}, 5)
        |> Entry.observe({:status_changed, :idle}, 6)

      refute resumed.interrupted?
      assert Entry.state(resumed) == :done
      assert Entry.outcome(resumed) == :done
    end

    test "editor_snapshot installs Session-authoritative completed_turns and keeps unknown totals unknown",
         %{pid: pid} do
      resumed =
        %{Entry.new(pid, 0, 0) | task_id: "saved-1"}
        |> Entry.observe(
          {:editor_snapshot, "saved-1",
           %{
             status: :idle,
             checklist: MingaAgent.Checklist.new(),
             pending_approval: nil,
             pending_question: nil,
             completed_turns: 3
           }},
          1
        )

      assert resumed.turns == 3
      refute resumed.completed_turns_unknown?
      assert Entry.state(resumed) == :done
      assert Entry.outcome(resumed) == :done

      legacy =
        %{Entry.new(pid, 0, 0) | task_id: "legacy-1"}
        |> Entry.observe(
          {:editor_snapshot, "legacy-1",
           %{
             status: :idle,
             checklist: MingaAgent.Checklist.new(),
             pending_approval: nil,
             pending_question: nil,
             completed_turns: nil
           }},
          2
        )

      assert legacy.turns == 0
      assert legacy.completed_turns_unknown?
      assert Entry.state(legacy) == nil
      assert Entry.outcome(legacy) == :unknown

      # Stopping/aborting an admitted turn that emits :idle must NOT mark a legacy unknown entry :done.
      after_stop_idle =
        legacy
        |> Entry.observe({:status_changed, :thinking}, 3)
        |> Entry.observe({:status_changed, :idle}, 4)

      assert after_stop_idle.turns == 0
      assert after_stop_idle.completed_turns_unknown?
      refute after_stop_idle.observed_turn_done?
      assert Entry.state(after_stop_idle) == nil
      assert Entry.outcome(after_stop_idle) == :unknown

      # A real :turn_completed event records completion even without an :idle transition
      # (for example when a queued follow-up immediately starts next) while keeping turns unknown.
      # While still running, state remains :working; once :idle arrives, it transitions to :done.
      after_turn =
        legacy
        |> Entry.observe({:status_changed, :thinking}, 5)
        |> Entry.observe(:turn_completed, 6)

      assert after_turn.turns == 0
      assert after_turn.completed_turns_unknown?
      assert after_turn.observed_turn_done?
      assert Entry.state(after_turn) == :working

      settled_after_turn = Entry.observe(after_turn, {:status_changed, :idle}, 7)
      assert settled_after_turn.turns == 0
      assert settled_after_turn.completed_turns_unknown?
      assert Entry.state(settled_after_turn) == :done
      assert Entry.outcome(settled_after_turn) == :done
    end

    test "editor_snapshot preserves interrupted? even when completed_turns > 0 until a new turn starts",
         %{pid: pid} do
      restored =
        %{Entry.new(pid, 0, 0) | task_id: "interrupted-conv"}
        |> Entry.observe(
          {:editor_snapshot, "interrupted-conv",
           %{
             status: :idle,
             checklist: MingaAgent.Checklist.new(),
             pending_approval: nil,
             pending_question: nil,
             completed_turns: 2,
             interrupted?: true
           }},
          1
        )

      assert restored.turns == 2
      assert restored.interrupted?
      assert Entry.state(restored) == :stopped
      assert Entry.outcome(restored) == :interrupted

      # Starting a fresh turn clears the restored interruption flag.
      resumed =
        restored
        |> Entry.observe({:status_changed, :thinking}, 2)
        |> Entry.observe({:status_changed, :idle}, 3)

      refute resumed.interrupted?
      assert Entry.state(resumed) == :done
      assert Entry.outcome(resumed) == :done
    end

    test "known restored completed_turns tracks consecutive :turn_completed events without double-counting :idle",
         %{pid: pid} do
      hydrated =
        %{Entry.new(pid, 0, 0) | task_id: "known-follow-up"}
        |> Entry.observe(
          {:editor_snapshot, "known-follow-up",
           %{
             status: :idle,
             checklist: MingaAgent.Checklist.new(),
             pending_approval: nil,
             pending_question: nil,
             completed_turns: 2
           }},
          1
        )

      assert hydrated.turns == 2
      assert hydrated.turns_from_session?

      # Two consecutive completions (e.g. turn 3 immediately followed by auto-sent follow-up turn 4)
      # with a single final :idle transition must yield exactly 4 turns.
      after_both =
        hydrated
        |> Entry.observe({:status_changed, :thinking}, 2)
        |> Entry.observe(:turn_completed, 3)
        |> Entry.observe(:turn_completed, 4)
        |> Entry.observe({:status_changed, :idle}, 5)

      assert after_both.turns == 4
      assert Entry.state(after_both) == :done
      assert Entry.outcome(after_both) == :done

      # A stopped turn that emits :idle without :turn_completed must NOT increment known turns.
      after_stop =
        after_both
        |> Entry.observe({:status_changed, :thinking}, 6)
        |> Entry.observe({:status_changed, :idle}, 7)

      assert after_stop.turns == 4
    end

    test "check_failed? persists across Entry.restart/3 and clears on conversation switch or new turn",
         %{
           pid: pid,
           tasks: tasks
         } do
      {:ok, range} = MingaAgent.Tool.Output.Range.new(:full, :bytes, 0, 4, 4)
      {:ok, output} = MingaAgent.Tool.Output.new("boom", :complete, range)

      failed_end = %ToolEnd{
        tool_call_id: "sh-2",
        name: "shell",
        outcome: :complete,
        result: "boom",
        output: MingaAgent.Tool.Output.with_job_verdict(output, {:failed, 1})
      }

      failed =
        tasks
        |> Tasks.observe(pid, {:status_changed, :tool_executing}, 1)
        |> Tasks.observe(pid, {:tool_ended, failed_end}, 2)
        |> Tasks.observe(pid, {:status_changed, :idle}, 3)

      assert entry(failed, pid).check_failed?

      restarted = Entry.restart(entry(failed, pid), session(), 4)
      assert restarted.check_failed?
      assert Entry.state(restarted) == :failed
      assert Entry.outcome(restarted) == :verification_failed

      # A failed background verification job also prevents :done and survives restart.
      now = DateTime.from_unix!(1_700_000_000)

      failed_job =
        MingaAgent.Session.JobLedger.Record.admit(
          "job-1",
          1,
          %{command: "mix test", cwd: ".", background?: true, timeout_secs: 60},
          now
        )
        |> MingaAgent.Session.JobLedger.Record.settle(
          :failed,
          1,
          %{reference: nil, preview: "1 failure"},
          now
        )

      passed_other =
        MingaAgent.Session.JobLedger.Record.admit(
          "job-2",
          1,
          %{
            command: "mix format --check-formatted",
            cwd: ".",
            background?: true,
            timeout_secs: 60
          },
          now
        )
        |> MingaAgent.Session.JobLedger.Record.settle(
          :completed,
          0,
          %{reference: nil, preview: "ok"},
          now
        )

      with_failed_job =
        tasks
        |> Tasks.observe(pid, {:status_changed, :thinking}, 1)
        |> Tasks.observe(pid, {:status_changed, :idle}, 2)
        |> Tasks.observe(pid, {:jobs_changed, [failed_job, passed_other]}, 3)

      assert state(with_failed_job, pid) == :failed
      assert Entry.outcome(entry(with_failed_job, pid)) == :verification_failed
      assert Entry.words(entry(with_failed_job, pid), 3) == "Failed · verification failed"

      restarted_from_job = Entry.restart(entry(with_failed_job, pid), session(), 4)
      assert restarted_from_job.check_failed?
      assert Entry.state(restarted_from_job) == :failed
      assert Entry.outcome(restarted_from_job) == :verification_failed

      # A running or cancelled rerun of the same command must not clear the prior failure.
      running_rerun =
        MingaAgent.Session.JobLedger.Record.admit(
          "job-3",
          1,
          %{command: "mix test", cwd: ".", background?: true, timeout_secs: 60},
          now
        )

      cancelled_rerun =
        MingaAgent.Session.JobLedger.Record.settle(
          running_rerun,
          :cancelled,
          nil,
          %{reference: nil, preview: "stopped"},
          now
        )

      while_running =
        Tasks.observe(
          with_failed_job,
          pid,
          {:jobs_changed, [failed_job, passed_other, running_rerun]},
          5
        )

      assert state(while_running, pid) == :failed
      assert Entry.outcome(entry(while_running, pid)) == :verification_failed

      after_cancel =
        Tasks.observe(
          with_failed_job,
          pid,
          {:jobs_changed, [failed_job, passed_other, cancelled_rerun]},
          5
        )

      assert state(after_cancel, pid) == :failed
      assert Entry.outcome(entry(after_cancel, pid)) == :verification_failed

      # Re-running the same command and passing with exit 0 clears the failed verification job verdict.
      passed_same =
        MingaAgent.Session.JobLedger.Record.admit(
          "job-4",
          1,
          %{command: "mix test", cwd: ".", background?: true, timeout_secs: 60},
          now
        )
        |> MingaAgent.Session.JobLedger.Record.settle(
          :completed,
          0,
          %{reference: nil, preview: "0 failures"},
          now
        )

      rerun_passed =
        Tasks.observe(
          with_failed_job,
          pid,
          {:jobs_changed, [failed_job, passed_other, cancelled_rerun, passed_same]},
          6
        )

      assert state(rerun_passed, pid) == :done
      assert Entry.outcome(entry(rerun_passed, pid)) == :done

      new_target = %MingaAgent.Session.ConnectionTarget{
        session: pid,
        session_id: "new-task-id",
        epoch: make_ref()
      }

      new_snapshot = %MingaAgent.Session.ConnectionSnapshot{
        target: new_target,
        credential_readiness: :ready,
        model_selection: nil,
        provider_phase: :ready,
        operation: :idle,
        problem: nil
      }

      switched = Entry.observe(entry(failed, pid), {:connection_changed, new_snapshot}, 5)
      refute switched.check_failed?
    end

    test "switching conversations resets turns and completed_turns_unknown? in both directions",
         %{pid: pid} do
      known =
        %{Entry.new(pid, 0, 0) | task_id: "known-conv"}
        |> Entry.observe(
          {:editor_snapshot, "known-conv",
           %{
             status: :idle,
             checklist: MingaAgent.Checklist.new(),
             pending_approval: nil,
             pending_question: nil,
             completed_turns: 3
           }},
          1
        )

      assert known.turns == 3
      assert Entry.outcome(known) == :done

      # Switching to a new conversation resets turns and unknown flag cleanly.
      legacy_snapshot = %MingaAgent.Session.ConnectionSnapshot{
        target: %MingaAgent.Session.ConnectionTarget{
          session: pid,
          session_id: "legacy-conv",
          epoch: make_ref()
        },
        credential_readiness: :ready,
        model_selection: nil,
        provider_phase: :ready,
        operation: :idle,
        problem: nil
      }

      switched_to_legacy = Entry.observe(known, {:connection_changed, legacy_snapshot}, 2)
      assert switched_to_legacy.turns == 0
      refute switched_to_legacy.completed_turns_unknown?

      legacy =
        Entry.observe(
          switched_to_legacy,
          {:editor_snapshot, "legacy-conv",
           %{
             status: :idle,
             checklist: MingaAgent.Checklist.new(),
             pending_approval: nil,
             pending_question: nil,
             completed_turns: nil
           }},
          3
        )

      assert legacy.turns == 0
      assert legacy.completed_turns_unknown?
      assert Entry.state(legacy) == nil
      assert Entry.outcome(legacy) == :unknown

      # Even without an intervening connection_changed, a nil snapshot clears prior turns.
      forced_unknown =
        Entry.observe(
          known,
          {:editor_snapshot, "known-conv",
           %{
             status: :idle,
             checklist: MingaAgent.Checklist.new(),
             pending_approval: nil,
             pending_question: nil,
             completed_turns: nil
           }},
          4
        )

      assert forced_unknown.turns == 0
      assert forced_unknown.completed_turns_unknown?
      assert Entry.state(forced_unknown) == nil
      assert Entry.outcome(forced_unknown) == :unknown

      # Reverse switch from unknown legacy conversation to a known 2-turn conversation.
      known_snapshot = %MingaAgent.Session.ConnectionSnapshot{
        target: %MingaAgent.Session.ConnectionTarget{
          session: pid,
          session_id: "known-conv-2",
          epoch: make_ref()
        },
        credential_readiness: :ready,
        model_selection: nil,
        provider_phase: :ready,
        operation: :idle,
        problem: nil
      }

      switched_to_known = Entry.observe(legacy, {:connection_changed, known_snapshot}, 5)
      assert switched_to_known.turns == 0
      refute switched_to_known.completed_turns_unknown?

      restored_known =
        Entry.observe(
          switched_to_known,
          {:editor_snapshot, "known-conv-2",
           %{
             status: :idle,
             checklist: MingaAgent.Checklist.new(),
             pending_approval: nil,
             pending_question: nil,
             completed_turns: 2
           }},
          6
        )

      assert restored_known.turns == 2
      refute restored_known.completed_turns_unknown?
      assert Entry.state(restored_known) == :done
      assert Entry.outcome(restored_known) == :done
    end
  end

  defp title(%Entry{} = entry), do: Entry.title(entry)
end
