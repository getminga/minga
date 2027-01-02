defmodule MingaEditor.RenderModel.UI.TasksDrawerBuilderTest do
  @moduledoc "Keeps task text within display and wire bounds without losing the truncation reason."

  use ExUnit.Case, async: true

  alias Minga.Frontend.Adapter.GUI.TasksDrawerEncoder
  alias MingaAgent.ShellRules.Rule
  alias MingaAgent.ToolApproval.Offer
  alias MingaAgent.ToolApproval
  alias MingaAgent.ToolApproval.Preview
  alias MingaAgent.ToolApproval.Public
  alias MingaAgent.ToolApproval.Target
  alias MingaAgent.Tools.SandboxPolicy.Access
  alias MingaEditor.Agent.Tasks
  alias MingaEditor.RenderModel.UI.TasksDrawerBuilder
  alias MingaEditor.Shell.Traditional.Drawers

  describe "fit/1" do
    test "keeps text a row can show and cuts longer text to the limit, ending in an ellipsis" do
      assert TasksDrawerBuilder.fit("Add tests") == "Add tests"

      cut = TasksDrawerBuilder.fit(String.duplicate("é", 1_000))
      assert String.length(cut) == 400
      assert String.ends_with?(cut, "…")
    end
  end

  describe "bound/1" do
    test "keeps a short view whole and ends a long one with how many lines are left" do
      assert TasksDrawerBuilder.bound(["a", "b"]) == ["a", "b"]
      assert TasksDrawerBuilder.bound([]) == []

      lines = for n <- 1..5_003, do: "+ line #{n}"
      bounded = TasksDrawerBuilder.bound(lines)
      assert Enum.at(bounded, 5_000) == "… 3 more lines, in the agent view"
      assert Enum.at(bounded, 5_001) == nil
    end

    test "cuts a line longer than a view line carries, ending in an ellipsis" do
      [line] = TasksDrawerBuilder.bound([String.duplicate("é", 40_000)])
      assert byte_size(line) <= 16_384 + 3
      assert String.valid?(line)
      assert String.ends_with?(line, "…")
    end
  end

  test "a request far larger than the wire carries still builds and encodes" do
    pid = spawn(fn -> :ok end)
    goal = String.duplicate("x", 70_000)
    lines = for n <- 1..70_000, do: "+ line #{n}"

    approval =
      Public.new(
        Target.new("session-1", "request-1", "call-1"),
        "write_file",
        %{"path" => "big.ex"},
        Preview.new(:diff, String.duplicate("big.ex ", 20_000), lines)
      )

    tasks =
      Tasks.new()
      |> Tasks.follow(pid, 0, title: goal)
      |> Tasks.observe(pid, {:approval_pending, approval}, 1)

    {drawers, _hidden} = Drawers.open(%Drawers{}, :tasks)
    [row_id] = TasksDrawerBuilder.row_ids(tasks)

    list = TasksDrawerBuilder.build(tasks, Drawers.select(drawers, row_id), 1, true, nil)

    assert [
             %{
               title: title,
               detail: ["Open the agent to inspect its request."],
               actions: [{"↩", "Open agent"}],
               approval_offer: 0
             }
           ] =
             list.rows

    assert String.length(title) == 400
    assert is_binary(TasksDrawerEncoder.encode_command(list))

    {:ok, entry} = Tasks.fetch(tasks, pid)
    lines = TasksDrawerBuilder.diff_lines(entry)
    assert Enum.at(lines, 5_000) =~ "more lines"
    assert Enum.at(lines, 5_001) == nil

    diff =
      TasksDrawerBuilder.build(
        tasks,
        Drawers.show(drawers, {:diff, row_id, list.key_offer}),
        1,
        true,
        nil
      )

    assert diff.view == :list
    assert diff.key_offer == 0
    assert is_binary(TasksDrawerEncoder.encode_command(diff))
  end

  test "a task's shell jobs show beneath it with their state and a stop control, and are not counted as tasks" do
    now = DateTime.utc_now()

    job =
      MingaAgent.Session.JobLedger.Record.admit(
        "job-2",
        1,
        %{command: "make build\nmake test", cwd: "/tmp", background?: true, timeout_secs: 30},
        now
      )

    service =
      MingaAgent.Session.JobLedger.Record.admit(
        "job-3",
        1,
        %{
          command: "mix phx.server",
          cwd: "/tmp",
          background?: false,
          timeout_secs: 30,
          name: "web",
          ready: %{pattern: "Running", port: nil}
        },
        now
      )
      |> MingaAgent.Session.JobLedger.Record.readiness(:ready)

    tasks =
      Tasks.new()
      |> Tasks.follow(self(), 0, title: "Build the API")
      |> Tasks.observe(self(), {:status_changed, :tool_executing}, 1)
      |> Tasks.observe(self(), {:jobs_changed, [job, service]}, 2)

    {drawers, _hidden} = Drawers.open(%Drawers{}, :tasks)

    model =
      TasksDrawerBuilder.build(tasks, drawers, DateTime.to_unix(now, :millisecond), true, nil)

    assert [
             %{title: "Build the API", depth: 0},
             %{
               id: job_row,
               title: "make build",
               depth: 1,
               words: "Job · job-2",
               actions: [{"x", "Stop"}]
             },
             %{title: "web", depth: 1, words: "Service · ready · job-3", actions: [{"x", "Stop"}]}
           ] = model.rows

    assert {pid, %{id: "job-2"}} = TasksDrawerBuilder.job_for(tasks, job_row)
    assert pid == self()
    assert TasksDrawerBuilder.job_for(tasks, "t1") == nil
    assert Tasks.counts(tasks) |> Map.values() |> Enum.sum() == 1
    assert is_binary(TasksDrawerEncoder.encode_command(model))
  end

  test "a pending clarification offers Answer rather than approval or save-wait actions" do
    {:ok, question} = MingaAgent.Question.new("Which language should I use?", ["Elixir", "Rust"])

    target = %MingaAgent.Question.Target{
      session_id: "session",
      request_id: "request",
      checkpoint_id: "checkpoint",
      tool_call_id: "call"
    }

    tasks =
      Tasks.new()
      |> Tasks.follow(self(), 0, title: "Build the API")
      |> Tasks.observe(self(), {:question_requested, target, question}, 1)

    {drawers, _hidden} = Drawers.open(%Drawers{}, :tasks)
    [row_id] = TasksDrawerBuilder.row_ids(tasks)
    list = TasksDrawerBuilder.build(tasks, Drawers.select(drawers, row_id), 1, true, nil)

    assert [
             %{
               state: :needs_you,
               actions: [{"↩", "Answer"}, {"x", "Stop"}],
               detail: ["Which language should I use?"],
               approval_offer: 0
             }
           ] = list.rows
  end

  test "a shell request shows what it needs and the card's own actions" do
    pid = spawn(fn -> :ok end)
    {drawers, _hidden} = Drawers.open(%Drawers{}, :tasks)

    offer =
      Offer.shell(
        access: %Access{network: true},
        reason: "read the PR",
        rules: {:ok, [Rule.new(["gh", "pr"], %Access{network: true})]},
        project_root: "/work/project"
      )

    approval =
      Public.new(
        Target.new("session-1", "request-1", "call-1"),
        "shell",
        %{"command" => "gh pr view 3"},
        Preview.new(:command, "Run `gh pr view 3`?", ["$ gh pr view 3"]),
        offer
      )

    tasks =
      Tasks.new()
      |> Tasks.follow(pid, 0, title: "Read the PR")
      |> Tasks.observe(pid, {:approval_pending, approval}, 1)

    [row] = TasksDrawerBuilder.row_ids(tasks)
    drawer = TasksDrawerBuilder.build(tasks, Drawers.select(drawers, row), 1, true, nil)

    assert [%{detail: [_request, "Network access", "Why: read the PR"], actions: actions}] =
             drawer.rows

    assert [
             {"y", "Allow once"},
             {"l", "Trust `gh pr` with network for this session"},
             {"a", "Always for this project"},
             {"n", "Deny"} | _request_actions
           ] = actions
  end

  test "list and Diff retain the distinguishing suffix of a long, representable approval" do
    pid = spawn(fn -> :ok end)
    prefix = String.duplicate("common/", 80)
    {drawers, _hidden} = Drawers.open(%Drawers{}, :tasks)

    for file <- ["api.txt", "web.txt"] do
      path = prefix <> file

      approval =
        Public.new(
          Target.new("session-1", file, "call-1"),
          "write_file",
          %{"path" => path},
          Preview.new(:diff, path, ["+hello"])
        )

      tasks =
        Tasks.new()
        |> Tasks.follow(pid, 0, title: "Edit file")
        |> Tasks.observe(pid, {:approval_pending, approval}, 1)

      [row] = TasksDrawerBuilder.row_ids(tasks)
      selected = Drawers.select(drawers, row)
      list = TasksDrawerBuilder.build(tasks, selected, 1, true, nil)
      assert [%{detail: [^path]}] = list.rows

      diff =
        TasksDrawerBuilder.build(
          tasks,
          Drawers.show(selected, {:diff, row, list.key_offer}),
          1,
          true,
          nil
        )

      assert diff.view_title =~ "wants to write " <> path <> "\n"
      assert diff.prompt == "Write #{path}?"

      assert diff.hints == [
               {"y", "once"},
               {"a", "always"},
               {"t", "this turn"},
               {"n", "deny"},
               {"]h", "next"},
               {"esc", "back"}
             ]
    end
  end

  test "a write too large to show whole keeps its own note of how many changed lines it leaves out" do
    pid = spawn(fn -> :ok end)
    {drawers, _hidden} = Drawers.open(%Drawers{}, :tasks)
    path = "big.txt"
    content = Enum.map_join(1..5_003, &"line #{&1}\n")

    approval =
      Public.new(
        Target.new("session-1", "big", "call-1"),
        "write_file",
        %{"path" => path, "content" => content},
        ToolApproval.build_write_preview(path, :absent, content)
      )

    tasks =
      Tasks.new()
      |> Tasks.follow(pid, 0, title: "Write a big file")
      |> Tasks.observe(pid, {:approval_pending, approval}, 1)

    [row] = TasksDrawerBuilder.row_ids(tasks)
    list = TasksDrawerBuilder.build(tasks, Drawers.select(drawers, row), 1, true, nil)

    diff =
      TasksDrawerBuilder.build(
        tasks,
        Drawers.show(Drawers.select(drawers, row), {:diff, row, list.key_offer}),
        1,
        true,
        nil
      )

    assert Enum.count(diff.view_lines) == 5_000

    assert Enum.take(diff.view_lines, -2) == [
             "+line 4999",
             "… 4 more changed lines are not shown"
           ]

    assert Enum.take(diff.view_numbers, -2) == [4_999, 0]
    assert diff.view_title =~ "wants to create big.txt +5003\nnew file · 5003 lines"
  end

  test "a task that waits for you to save a file needs you, says which file, and offers only Open and Stop" do
    pid = spawn(fn -> :ok end)

    tasks =
      Tasks.new()
      |> Tasks.follow(pid, 0, title: "Record refunds")
      |> Tasks.observe(pid, {:status_changed, :tool_executing}, 1)
      |> Tasks.observe(pid, {:tool_waiting_for_save, "e1", "lib/ledger.ex"}, 1)

    {drawers, _hidden} = Drawers.open(%Drawers{}, :tasks)
    [row_id] = TasksDrawerBuilder.row_ids(tasks)
    drawer = TasksDrawerBuilder.build(tasks, Drawers.select(drawers, row_id), 1, true, nil)

    assert [%{state: :needs_you, words: words, detail: [], actions: actions}] = drawer.rows
    assert words == "Needs you · Waiting for you to save lib/ledger.ex"
    assert actions == [{"↩", "Open agent"}, {"x", "Stop"}]
    assert [{:needs_you, 1}] = drawer.counts
    assert is_binary(TasksDrawerEncoder.encode_command(drawer))
  end

  test "a long provider retry explanation cannot displace the actual countdown or state counts" do
    waiting = self()
    stopped = spawn(fn -> :ok end)
    title = "Refactor the picker sources so every source owns its own fetch"

    tasks =
      Tasks.new()
      |> Tasks.follow(waiting, 0, title: title)
      |> Tasks.observe(waiting, {:status_changed, :thinking}, 1)
      |> Tasks.observe(waiting, {:stop_target_changed, {"record", "turn"}}, 1)
      |> Tasks.observe(
        waiting,
        {:retry_scheduled, 123_000, String.duplicate("provider overloaded ", 80)},
        1
      )
      |> Tasks.follow(stopped, 0, title: "Rename the queue buffer")
      |> Tasks.observe(stopped, {:status_changed, :thinking}, 1)
      |> Tasks.observe(stopped, {:status_changed, :stopped}, 2)

    {drawers, _hidden} = Drawers.open(%Drawers{}, :tasks)

    id =
      Enum.find(TasksDrawerBuilder.row_ids(tasks), fn id ->
        TasksDrawerBuilder.entry_for(tasks, id).pid == waiting
      end)

    drawer = TasksDrawerBuilder.build(tasks, Drawers.select(drawers, id), 2_001, true, nil)

    assert %{id: ^id, title: ^title, state: :waiting, words: words, actions: [{"r", "Retry now"}]} =
             Minga.RenderModel.UI.TasksDrawer.selected(drawer)

    assert words =~ "Waiting · retry in 121 s"
    assert Map.new(drawer.counts) == %{waiting: 1, stopped: 1}
  end

  test "a provider failure far larger than a view line still builds and encodes" do
    pid = spawn(fn -> :ok end)
    body = String.duplicate("<html>error page</html>", 10_000)

    tasks =
      Tasks.new()
      |> Tasks.follow(pid, 0, title: "Run the suite")
      |> Tasks.observe(pid, {:status_changed, :thinking}, 1)
      |> Tasks.observe(pid, {:error, body}, 2)

    {drawers, _hidden} = Drawers.open(%Drawers{}, :tasks)
    [row_id] = TasksDrawerBuilder.row_ids(tasks)

    output =
      TasksDrawerBuilder.build(tasks, Drawers.show(drawers, {:output, row_id}), 3, true, nil)

    assert Enum.all?(output.view_lines, &(byte_size(&1) <= 16_384 + 3))
    assert is_binary(TasksDrawerEncoder.encode_command(output))
  end

  test "a background child sits beneath its parent with its state, activity, model and age" do
    parent = spawn(fn -> :ok end)
    child = spawn(fn -> :ok end)

    tasks =
      Tasks.new()
      |> Tasks.follow(parent, 0, title: "Fan out")
      |> Tasks.follow(child, 0,
        title: "Scout the parser",
        parent: parent,
        model: "openai:gpt-6.1-sol"
      )
      |> Tasks.observe(child, {:status_changed, :thinking}, 1_000)

    {drawers, _hidden} = Drawers.open(%Drawers{}, :tasks)
    drawer = TasksDrawerBuilder.build(tasks, drawers, 61_000, true, nil)

    assert [%{depth: 0, title: "Fan out"}, %{depth: 1} = row] = drawer.rows
    assert %{title: "Scout the parser", state: :working, last?: true} = row
    assert row.words =~ "openai:gpt-6.1-sol"
    assert row.age != ""
    assert is_binary(TasksDrawerEncoder.encode_command(drawer))
  end

  test "retained results preserve long text across reading rows and report omitted output" do
    pid = self()
    long = String.duplicate("α  β ", 4000) <> "exact tail"
    tasks = Tasks.follow(Tasks.new(), pid, 0, title: "Run checks")

    tasks =
      Enum.reduce(0..5, tasks, fn index, acc ->
        result = if index == 5, do: long, else: "result #{index}"

        Tasks.observe(
          acc,
          pid,
          {:tool_ended,
           %MingaAgent.Event.ToolEnd{
             tool_call_id: Integer.to_string(index),
             name: "tool#{index}",
             outcome: :complete,
             result: result
           }},
          index
        )
      end)

    {:ok, entry} = Tasks.fetch(tasks, pid)
    assert entry.output_omitted?
    assert [_, _, _, _, {"tool5", retained}] = MingaEditor.Agent.Tasks.Entry.outputs(entry)
    lines = TasksDrawerBuilder.output_lines(entry)
    refute "result 0" in lines
    assert Enum.any?(lines, &String.contains?(&1, "omitted"))

    displayed =
      lines
      |> Enum.drop_while(&(&1 != "$ tool5"))
      |> tl()
      |> Enum.take_while(&(&1 != ""))
      |> Enum.join()

    assert displayed == retained
    assert String.ends_with?(displayed, "exact tail")
    assert MingaEditor.Agent.TaskOutput.text(entry) =~ retained
  end

  test "native output keeps logical lines and terminal output wraps at its reported width without splitting graphemes" do
    alias MingaEditor.Agent.TaskOutput
    alias MingaEditor.Agent.Tasks.Entry

    grapheme = "e\u0301"
    result = String.duplicate(grapheme, 81)
    entry = Entry.new(self(), 1, 0)
    entry = Entry.observe(entry, {:error, result}, 1)

    assert [{"Failure:", []}, {^result, []}] = TaskOutput.rows(entry)

    for width <- [76, 116] do
      [{"Failure:", []} | rows] = TaskOutput.rows(entry, nil, width)
      lines = Enum.map(rows, &elem(&1, 0))
      assert Enum.join(lines) == result
      assert Enum.all?(lines, &(String.length(&1) <= width))
      assert Enum.flat_map(lines, &String.graphemes/1) == String.graphemes(result)
    end
  end

  test "five newline-heavy retained results still encode with each final text intact" do
    pid = self()
    tasks = Tasks.follow(Tasks.new(), pid, 0, title: "Run checks")

    tasks =
      Enum.reduce(1..5, tasks, fn index, acc ->
        result = String.duplicate("\n", 16_000) <> "tail #{index}"

        Tasks.observe(
          acc,
          pid,
          {:tool_ended,
           %MingaAgent.Event.ToolEnd{
             tool_call_id: Integer.to_string(index),
             name: "shell",
             outcome: :complete,
             result: result
           }},
          index
        )
      end)

    {drawers, _hidden} = Drawers.open(%Drawers{}, :tasks)
    [row] = TasksDrawerBuilder.row_ids(tasks)
    output = TasksDrawerBuilder.build(tasks, Drawers.show(drawers, {:output, row}), 6, true, nil)
    for index <- 1..5, do: assert("tail #{index}" in output.view_lines)
    assert is_binary(TasksDrawerEncoder.encode_command(output))
  end

  test "remote host attribution matches Batch10 rules for remote tasks, mixed subagent trees, and local-only trees" do
    parent = spawn(fn -> :ok end)
    remote_child = spawn(fn -> :ok end)
    local_child = spawn(fn -> :ok end)
    standalone_remote = spawn(fn -> :ok end)
    standalone_local = spawn(fn -> :ok end)

    tasks =
      Tasks.new()
      |> Tasks.follow(parent, 0, title: "Refactor router", session_id: "parent-1")
      |> Tasks.observe(parent, {:status_changed, :thinking}, 1)
      |> Tasks.follow(remote_child, 2,
        parent: parent,
        session_id: "remote-1",
        title: "Run Linux tests",
        model: "claude-sonnet-4-6",
        host: "basement",
        spawn: %{
          child_id: "agent-1",
          call: {"r", "1", "t"},
          session_id: "remote-1",
          brief: "Run",
          result: nil
        }
      )
      |> Tasks.observe(remote_child, {:status_changed, :thinking}, 3)
      |> Tasks.follow(local_child, 4,
        parent: parent,
        session_id: "local-1",
        title: "Edit local config",
        model: "claude-sonnet-4-6",
        spawn: %{
          child_id: "agent-2",
          call: {"r", "1", "t"},
          session_id: "local-1",
          brief: "Edit",
          result: nil
        }
      )
      |> Tasks.observe(local_child, {:status_changed, :thinking}, 5)
      |> Tasks.follow(standalone_remote, 6,
        session_id: "remote-top",
        title: "Remote top task",
        host: "basement"
      )
      |> Tasks.observe(standalone_remote, {:status_changed, :thinking}, 7)
      |> Tasks.follow(standalone_local, 8,
        session_id: "local-top",
        title: "Local top task"
      )
      |> Tasks.observe(standalone_local, {:status_changed, :thinking}, 9)

    {drawers, _hidden} = Drawers.open(%Drawers{}, :tasks)
    model = TasksDrawerBuilder.build(tasks, drawers, 10, true, nil)

    by_title = Map.new(model.rows, &{&1.title, &1.words})

    # Local parent in a mixed tree stays free of host tag.
    refute String.contains?(by_title["Refactor router"], "local")
    refute String.contains?(by_title["Refactor router"], "basement")

    # Remote subagent appends "· basement"; local sibling in mixed tree appends "· local".
    assert String.ends_with?(by_title["Run Linux tests"], "claude-sonnet-4-6 · basement")
    assert String.ends_with?(by_title["Edit local config"], "claude-sonnet-4-6 · local")

    # Top-level remote task appends "· on basement"; local-only top task has zero host tag.
    assert String.ends_with?(by_title["Remote top task"], "on basement")
    refute String.contains?(by_title["Local top task"], "local")
    refute String.contains?(by_title["Local top task"], "on ")

    # Filtering by host name returns matching remote rows.
    filtered_drawers = Drawers.filter_tasks(drawers, "basement", nil)
    filtered = TasksDrawerBuilder.build(tasks, filtered_drawers, 10, true, nil)
    filtered_titles = Enum.map(filtered.rows, & &1.title)
    assert "Run Linux tests" in filtered_titles
    assert "Remote top task" in filtered_titles
  end

  test "move_to_project request shows canonical destination, creation status, and only Allow once and Deny" do
    pid = spawn(fn -> :ok end)
    {drawers, _hidden} = Drawers.open(%Drawers{}, :tasks)
    dest = "/Users/example/code/brand-new-app"

    approval =
      ToolApproval.new(
        tool_call_id: "move-call-1",
        name: "move_to_project",
        args: %{"path" => dest}
      )
      |> ToolApproval.public(Target.new("session-1", "request-1", "move-call-1"))

    tasks =
      Tasks.new()
      |> Tasks.follow(pid, 0, title: "Scaffold app")
      |> Tasks.observe(pid, {:approval_pending, approval}, 1)

    [row] = TasksDrawerBuilder.row_ids(tasks)
    selected = Drawers.select(drawers, row)
    drawer = TasksDrawerBuilder.build(tasks, selected, 1, true, nil)

    assert [
             %{
               words: words,
               detail: [
                 ^dest,
                 "Destination: " <> ^dest,
                 "Will create and initialize with git init"
               ],
               actions: [
                 {"y", "Allow once"},
                 {"n", "Deny"}
                 | _request_actions
               ]
             }
           ] = drawer.rows

    assert words =~ "create and move to a project"

    diff =
      TasksDrawerBuilder.build(
        tasks,
        Drawers.show(selected, {:diff, row, drawer.key_offer}),
        1,
        true,
        nil
      )

    assert diff.view_title =~ dest
    assert diff.view_title =~ "creates directory and initializes with git init"
    assert diff.prompt == "Create and git init #{dest}, then move chat?"

    assert diff.hints == [
             {"y", "once"},
             {"n", "deny"},
             {"]h", "next"},
             {"esc", "back"}
           ]
  end

  test "move_to_project existing directory named with creation phrases still reports as existing and refused reports as unavailable" do
    pid = spawn(fn -> :ok end)
    {drawers, _hidden} = Drawers.open(%Drawers{}, :tasks)
    root = Minga.Test.TempDir.create!()
    existing_tricky = Path.join(root, "will be created and Will create")
    File.mkdir_p!(existing_tricky)
    {:ok, canon_existing} = Minga.Project.Root.canonical_path(existing_tricky)

    existing_approval =
      ToolApproval.new(
        tool_call_id: "move-existing-tricky",
        name: "move_to_project",
        args: %{"path" => existing_tricky}
      )
      |> ToolApproval.public(Target.new("session-1", "request-1", "move-existing-tricky"))

    tasks_existing =
      Tasks.new()
      |> Tasks.follow(pid, 0, title: "Open existing tricky folder")
      |> Tasks.observe(pid, {:approval_pending, existing_approval}, 1)

    [existing_row] = TasksDrawerBuilder.row_ids(tasks_existing)
    selected_existing = Drawers.select(drawers, existing_row)
    drawer_existing = TasksDrawerBuilder.build(tasks_existing, selected_existing, 1, true, nil)

    assert [
             %{
               words: existing_words,
               detail: [
                 ^canon_existing,
                 "Destination: " <> ^canon_existing,
                 "Existing directory"
               ]
             }
           ] = drawer_existing.rows

    assert existing_words =~ "wants to move to a project"
    refute existing_words =~ "create and move"

    diff_existing =
      TasksDrawerBuilder.build(
        tasks_existing,
        Drawers.show(selected_existing, {:diff, existing_row, drawer_existing.key_offer}),
        1,
        true,
        nil
      )

    assert diff_existing.prompt == "Move chat to existing directory #{canon_existing}?"

    # Refused target carries :move_refused structured status rather than falling back to :move_existing.
    file_target = Path.join(root, "not-a-directory")
    File.write!(file_target, "plain file")

    refused_approval =
      ToolApproval.new(
        tool_call_id: "move-refused",
        name: "move_to_project",
        args: %{"path" => file_target}
      )
      |> ToolApproval.public(Target.new("session-1", "request-2", "move-refused"))

    tasks_refused =
      Tasks.new()
      |> Tasks.follow(pid, 0, title: "Refused target")
      |> Tasks.observe(pid, {:approval_pending, refused_approval}, 1)

    [refused_row] = TasksDrawerBuilder.row_ids(tasks_refused)
    selected_refused = Drawers.select(drawers, refused_row)
    drawer_refused = TasksDrawerBuilder.build(tasks_refused, selected_refused, 1, true, nil)

    assert [%{words: refused_words, detail: [^file_target, _, refused_detail]}] =
             drawer_refused.rows

    assert refused_words =~ "unavailable project"
    assert refused_detail =~ "Refused:"

    diff_refused =
      TasksDrawerBuilder.build(
        tasks_refused,
        Drawers.show(selected_refused, {:diff, refused_row, drawer_refused.key_offer}),
        1,
        true,
        nil
      )

    assert diff_refused.prompt == "Deny unavailable move to #{file_target}?"
  end

  @tag :tmp_dir
  test "TaskOutput.rows/3 performs zero disk I/O and surfaces pre-validated clickable file:line references",
       %{tmp_dir: tmp_dir} do
    alias MingaEditor.Agent.TaskOutput
    alias MingaEditor.Agent.Tasks.Entry
    alias MingaEditor.State.Conversation

    file = Path.join([tmp_dir, "lib", "sample.ex"])
    File.mkdir_p!(Path.dirname(file))
    File.write!(file, "defmodule Sample do\n  def boom, do: :error\nend\n")

    pid = self()
    task_id = "task-refs-1"
    failure = "Failure at lib/sample.ex:2"

    conversation =
      task_id
      |> Conversation.new(%MingaEditor.Agent.UIState{})
      |> Conversation.attach(pid)
      |> Map.put(:project_root, tmp_dir)

    tasks =
      Tasks.new()
      |> Tasks.follow(pid, 0, title: "Fix failure", session_id: task_id)
      |> Tasks.observe(pid, {:error, failure}, 1)

    {:ok, entry} = Tasks.fetch(tasks, pid)

    # Without pre-validation, rows/3 does not touch disk or resolve file:line.
    assert [{"Failure:", []}, {^failure, []}] = TaskOutput.rows(entry, conversation)

    # Explicit resolution outside render attaches validated references.
    resolved_entry = TaskOutput.resolve_entry(entry, conversation)
    assert resolved_entry.output_refs != nil

    assert [{"Failure:", []}, {^failure, [{"lib/sample.ex", ^file, 2, "  def boom, do: :error"}]}] =
             TaskOutput.rows(resolved_entry, conversation)

    tasks = Tasks.put_output_refs(tasks, pid, task_id, resolved_entry.output_refs)

    {drawers, _hidden} = Drawers.open(%Drawers{}, :tasks)
    [row_id] = TasksDrawerBuilder.row_ids(tasks)

    output =
      TasksDrawerBuilder.build(
        tasks,
        Drawers.show(drawers, {:output, row_id}),
        2,
        true,
        nil,
        conversations: %{task_id => conversation}
      )

    assert output.view_title =~ "Open lib/sample.ex:2"
    assert {"↩", "Open file:line"} in output.hints

    # New failure invalidates cached output_refs so stale locations cannot survive.
    updated_entry = Entry.observe(resolved_entry, {:error, "Other failure"}, 3)
    assert updated_entry.output_refs == nil

    assert [{"Failure:", []}, {"Other failure", []}] =
             TaskOutput.rows(updated_entry, conversation)
  end

  @tag :tmp_dir
  test "TasksDrawerWorkflow.apply_output_refs/4 rejects stale resolution keys", %{
    tmp_dir: tmp_dir
  } do
    alias MingaEditor.Agent.TaskOutput
    alias MingaEditor.Shell.Traditional.TasksDrawerWorkflow
    alias MingaEditor.State.Conversation

    file = Path.join(tmp_dir, "boom.ex")
    File.write!(file, "line1\nline2\n")

    pid = self()
    task_id = "task-stale-refs"

    conversation =
      task_id
      |> Conversation.new(%MingaEditor.Agent.UIState{})
      |> Conversation.attach(pid)
      |> Map.put(:project_root, tmp_dir)

    state =
      MingaEditor.RenderPipeline.TestHelpers.base_state()
      |> MingaEditor.State.follow_agent_task(pid, 0, title: "Check", session_id: task_id)
      |> MingaEditor.State.observe_agent_task_event(pid, {:error, "boom.ex:2"}, 1)
      |> then(fn st ->
        %{st | conversations: Map.put(st.conversations, task_id, conversation)}
      end)

    {:ok, old_entry} = Tasks.fetch(state.agent_connection.tasks, pid)
    stale_resolved = TaskOutput.resolve_refs(old_entry, conversation)

    changed_state =
      MingaEditor.State.observe_agent_task_event(state, pid, {:error, "new error"}, 2)

    assert TasksDrawerWorkflow.apply_output_refs(changed_state, pid, task_id, stale_resolved) ==
             changed_state

    {:ok, after_stale} = Tasks.fetch(changed_state.agent_connection.tasks, pid)
    assert after_stale.output_refs == nil
  end

  @tag :tmp_dir
  test "reopening a task output re-resolves edited source lines so file:line links stay usable",
       %{tmp_dir: tmp_dir} do
    alias MingaEditor.Agent.TaskOutput
    alias MingaEditor.Shell.Traditional.TasksDrawerWorkflow
    alias MingaEditor.State.Conversation

    file = Path.join(tmp_dir, "edited.ex")
    File.write!(file, "line1\noriginal line\nline3\n")

    pid_a =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    pid_b =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    on_exit(fn -> Enum.each([pid_a, pid_b], &send(&1, :stop)) end)

    conv_a =
      "task-a"
      |> Conversation.new(%MingaEditor.Agent.UIState{})
      |> Conversation.attach(pid_a)
      |> Map.put(:project_root, tmp_dir)

    conv_b =
      "task-b"
      |> Conversation.new(%MingaEditor.Agent.UIState{})
      |> Conversation.attach(pid_b)
      |> Map.put(:project_root, tmp_dir)

    state =
      MingaEditor.RenderPipeline.TestHelpers.base_state()
      |> MingaEditor.State.follow_agent_task(pid_a, 0, title: "Task A", session_id: "task-a")
      |> MingaEditor.State.observe_agent_task_event(pid_a, {:error, "edited.ex:2"}, 1)
      |> MingaEditor.State.follow_agent_task(pid_b, 2, title: "Task B", session_id: "task-b")
      |> MingaEditor.State.observe_agent_task_event(pid_b, {:error, "no links here"}, 3)
      |> then(fn st ->
        %{
          st
          | conversations: Map.merge(st.conversations, %{"task-a" => conv_a, "task-b" => conv_b})
        }
      end)

    row_ids = TasksDrawerBuilder.row_ids(state.agent_connection.tasks)

    row_a =
      Enum.find(
        row_ids,
        &(TasksDrawerBuilder.entry_for(state.agent_connection.tasks, &1).pid == pid_a)
      )

    row_b =
      Enum.find(
        row_ids,
        &(TasksDrawerBuilder.entry_for(state.agent_connection.tasks, &1).pid == pid_b)
      )

    # Open A -> edit file on disk -> back -> open B -> back -> reopen A.
    opened_a1 =
      state
      |> TasksDrawerWorkflow.open()
      |> TasksDrawerWorkflow.select(row_a)
      |> TasksDrawerWorkflow.run(:tasks_output)

    {:ok, entry_a1} = Tasks.fetch(opened_a1.agent_connection.tasks, pid_a)

    assert [{"Failure:", []}, {"edited.ex:2", [{"edited.ex", ^file, 2, "original line"}]}] =
             TaskOutput.rows(entry_a1, conv_a)

    File.write!(file, "line1\nupdated line\nline3\n")

    reopened_a =
      opened_a1
      |> TasksDrawerWorkflow.run(:tasks_back)
      |> TasksDrawerWorkflow.select(row_b)
      |> TasksDrawerWorkflow.run(:tasks_output)
      |> TasksDrawerWorkflow.run(:tasks_back)
      |> TasksDrawerWorkflow.select(row_a)
      |> TasksDrawerWorkflow.run(:tasks_output)

    {:ok, entry_a2} = Tasks.fetch(reopened_a.agent_connection.tasks, pid_a)

    assert [{"Failure:", []}, {"edited.ex:2", [{"edited.ex", ^file, 2, "updated line"}]}] =
             TaskOutput.rows(entry_a2, conv_a)

    assert TaskOutput.valid_location?(entry_a2, conv_a, {"edited.ex", file, 2, "updated line"})
  end

  test "formats terminal and interrupted jobs truthfully and omits Stop on non-running jobs" do
    now = DateTime.from_unix!(1_700_000_000)

    admit = fn id, opts ->
      MingaAgent.Session.JobLedger.Record.admit(
        id,
        1,
        Map.merge(
          %{command: "mix test", cwd: ".", background?: true, timeout_secs: 60},
          Map.new(opts)
        ),
        now
      )
    end

    running = admit.("job-1", [])

    ready =
      admit.("job-2", name: "web", ready: %{pattern: "up", port: nil})
      |> MingaAgent.Session.JobLedger.Record.readiness(:ready)

    timed_out_svc =
      admit.("job-3", name: "api", ready: %{pattern: "up", port: nil})
      |> MingaAgent.Session.JobLedger.Record.readiness(:timed_out)

    failed =
      admit.("job-4", []) |> MingaAgent.Session.JobLedger.Record.settle(:failed, 2, %{}, now)

    completed =
      admit.("job-5", []) |> MingaAgent.Session.JobLedger.Record.settle(:completed, 0, %{}, now)

    cancelled =
      admit.("job-6", []) |> MingaAgent.Session.JobLedger.Record.settle(:cancelled, nil, %{}, now)

    interrupted =
      admit.("job-7", []) |> MingaAgent.Session.JobLedger.Record.interrupt(:restart, now)

    assert TasksDrawerBuilder.job_words(running) == "Job · job-1"
    assert TasksDrawerBuilder.job_words(ready) == "Service · ready · job-2"
    assert TasksDrawerBuilder.job_words(timed_out_svc) == "Service · not ready · job-3"
    assert TasksDrawerBuilder.job_words(failed) == "Job · failed (exit 2) · job-4"
    assert TasksDrawerBuilder.job_words(completed) == "Job · completed (exit 0) · job-5"
    assert TasksDrawerBuilder.job_words(cancelled) == "Job · stopped · job-6"
    assert TasksDrawerBuilder.job_words(interrupted) == "Job · interrupted (restart) · job-7"

    tasks =
      Tasks.new()
      |> Tasks.follow(self(), 0, title: "Verify build")
      |> Tasks.observe(self(), {:status_changed, :idle}, 1)
      |> Tasks.observe(self(), {:jobs_changed, [running, failed, interrupted]}, 2)

    {drawers, _} = Drawers.open(%Drawers{}, :tasks)

    model =
      TasksDrawerBuilder.build(tasks, drawers, DateTime.to_unix(now, :millisecond), true, nil)

    assert [_parent, running_row, failed_row, interrupted_row] = model.rows
    assert running_row.actions == [{"x", "Stop"}]
    assert failed_row.actions == []
    assert failed_row.state == :failed
    assert interrupted_row.actions == []
    assert interrupted_row.state == :stopped
  end
end
