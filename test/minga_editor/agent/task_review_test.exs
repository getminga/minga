defmodule MingaEditor.Agent.TaskReviewTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias Minga.Buffer.EditSource
  alias Minga.Core.Color
  alias Minga.Core.Decorations
  alias MingaEditor.Agent.TaskReview
  alias MingaEditor.Agent.TaskReview.Presentation
  alias MingaEditor.UI.Theme

  test "the tree and locations list agree across files and confirmed decisions" do
    first = changed_buffer("first")
    last = changed_buffer("last")
    files = fn -> [offer(last, "z.ex"), offer(first, "a.ex")] end

    review =
      TaskReview.new("task", "Fix retries")
      |> TaskReview.describe("Fix retries", nil, {:done, 0})
      |> TaskReview.refresh(files.(), [])

    assert [
             {"a.ex", {0, 0}, {:review_unit, ^first, _, _}},
             {"z.ex", {0, 0}, {:review_unit, ^last, _, _}}
           ] =
             TaskReview.locations(review)

    review = TaskReview.navigate(review, :previous)
    assert {{^last, _}, "z.ex", _, target, _} = TaskReview.selected(review)
    assert {:ok, [_]} = Buffer.decide_review(last, target, :reject)

    review = TaskReview.refresh(review, files.(), [])
    assert [{"a.ex", {0, 0}, {:review_unit, ^first, _, _}}] = TaskReview.locations(review)
    assert {{^first, _}, "a.ex", _, target, _} = TaskReview.selected(review)
    refute Presentation.build(review).text =~ "Passt."
    assert :ok = Buffer.decide_review(first, target, :keep)

    review = TaskReview.refresh(review, files.(), [])
    assert [] = TaskReview.locations(review)
    %{text: text, cursor_row: row} = completed = Presentation.build(review)
    assert text =~ "Kept 1 · Rejected 1"
    assert text =~ "✓ a.ex  kept"
    assert text =~ "– z.ex  rejected"
    assert text =~ "2 files · +2 −2"
    assert Enum.at(String.split(text, "\n"), row) == "  Passt."
    assert [_] = :binary.matches(text, "Passt.")
    refute text =~ "Unreviewed"
    reply = Presentation.node_at(completed, 0xFFFFFFF1)

    assert [%{requires_current?: false}, %{requires_current?: false}] =
             Enum.filter(reply.fields, &(&1.action == {:command, :task_review_jump}))

    reopened =
      TaskReview.new("task", "Fix retries")
      |> TaskReview.describe("Fix retries", nil, {:done, 0})
      |> TaskReview.refresh(files.(), [])

    assert Presentation.build(reopened).text =~ "Nothing left to decide."
    refute Presentation.build(reopened).text =~ "Passt."

    unknown = TaskReview.refresh(TaskReview.new("task", "Fix retries"), files.(), [])
    assert Presentation.build(unknown).text =~ "Changes reviewed. Task outcome unknown."
    refute Presentation.build(unknown).text =~ "Passt."
    assert Buffer.content(first) == "first"
    assert Buffer.content(last) == "original"
  end

  test "an unavailable history never reads as finished or empty" do
    review = TaskReview.refresh(TaskReview.new("task", "Fix retries"), [], ["closed.ex"])
    %{text: text, cursor_row: row, nodes: nodes} = Presentation.build(review)
    assert text =~ "History unavailable · 1 file"
    assert text =~ "closed.ex"
    assert Enum.at(String.split(text, "\n"), row) =~ "Review incomplete"

    refute Enum.any?(nodes, fn node ->
             Enum.any?(node.fields, &(&1.action == {:command, :task_review_keep_all}))
           end)

    refute text =~ "Passt."
    refute text =~ "Nothing to review."
  end

  test "roomy review text preserves distinct file paths with the same basename" do
    api = changed_buffer("api")
    web = changed_buffer("web")

    review =
      TaskReview.new("task", "Fix settings")
      |> TaskReview.describe("Fix settings", "/project", nil)
      |> TaskReview.refresh(
        [
          offer(api, "/project/apps/api/settings/config.ex"),
          offer(web, "/project/apps/web/settings/config.ex")
        ],
        []
      )

    text = Presentation.build(review).text
    assert text =~ "apps/api/settings/config.ex"
    assert text =~ "apps/web/settings/config.ex"
  end

  @tag :tmp_dir
  test "review labels use each worktree root without conflating identical relative files", %{
    tmp_dir: dir
  } do
    main = Path.join(dir, "main")
    sibling = Path.join(dir, "feature")
    File.mkdir_p!(main)
    File.mkdir_p!(sibling)
    events = :"review_worktree_#{System.unique_integer([:positive])}"
    start_supervised!({Minga.Events, name: events})
    {:ok, index} = Minga.Session.ReviewIndex.ensure_started(sibling, events_registry: events)

    on_exit(fn ->
      DynamicSupervisor.terminate_child(Minga.Session.ReviewIndex.Supervisor, index)
    end)

    review =
      TaskReview.new("task", "Fix both files")
      |> TaskReview.describe("Fix both files", main, nil)
      |> TaskReview.refresh(
        [
          offer(changed_buffer("main"), Path.join(main, "lib/code.ex")),
          offer(changed_buffer("feature"), Path.join(sibling, "lib/code.ex"))
        ],
        []
      )

    text = Presentation.build(review).text
    assert text =~ "lib/code.ex"
    assert text =~ "feature:lib/code.ex"
    refute text =~ sibling
  end

  test "mixed review shows full paths, kept counts and the selected change" do
    kept = changed_buffer("fixed")
    assert {[{_, target, _, _}], _, _} = Buffer.task_review_entries(kept, "task")
    assert :ok = Buffer.decide_review(kept, target, :keep)
    pending = changed_buffer("one\ntwo\nthree")

    review =
      TaskReview.new("task", "Fix retries")
      |> TaskReview.describe("Fix retries", "/project", {:done, 180_000})
      |> TaskReview.refresh(
        [
          offer(kept, "/project/lib/deeply/nested/retry.ex"),
          offer(pending, "/project/lib/deeply/nested/search_source.ex")
        ],
        []
      )

    %{text: text, cursor_row: cursor_row} = Presentation.build(review)
    lines = String.split(text, "\n")
    assert text =~ "Done 3 min ago · 2 files · +4 −2"
    assert text =~ "Unreviewed · 1 change / 1 file"
    assert Enum.at(lines, cursor_row) =~ "L1:2 replaced 1 line with 3"
    assert text =~ "lib/deeply/nested/search_source.ex  1"
    assert text =~ "Kept · 1 change"

    assert text =~ "lib/deeply/nested/retry.ex  1 · +1 −1"
  end

  test "stationary action fields carry the same semantic command for key and label" do
    review =
      TaskReview.new("task", "Fix retries")
      |> TaskReview.refresh(
        [
          offer(changed_buffer("fixed"), "project_search.ex"),
          offer(changed_buffer("more"), "retry.ex")
        ],
        []
      )

    {key, _, _, _, _} = TaskReview.selected(review)
    view = Presentation.build(TaskReview.show_diff(review, key, [{:added, "fixed"}]))
    refute view.text =~ "Keep all"

    primary = Presentation.node_at(view, 0xFFFFFFF1)
    secondary = Presentation.node_at(view, 0xFFFFFFF2)

    assert for(
             field <- primary.fields,
             field.role in [:key, :keep_key, :reject_key],
             do: field.text
           ) ==
             ["y", "n", "=", "Y", "]h", "↩", "q"]

    assert for(field <- secondary.fields, field.role == :key, do: field.text) ==
             ["[h", "Tab", ":Minga review"]

    required =
      for %{requires_current?: true, action: {:command, command}} <- primary.fields, do: command

    assert Enum.frequencies(required) == %{
             task_review_keep: 2,
             task_review_reject: 2,
             task_review_diff: 2,
             task_review_jump: 2
           }

    refute Enum.any?(secondary.fields, & &1.requires_current?)

    for {label, command} <- [
          {"Keep all", :task_review_keep_all},
          {"Hide diff", :task_review_diff},
          {"Next", :task_review_next},
          {"Prev", :task_review_previous},
          {"Go to", :task_review_jump},
          {"Close", :task_review_close},
          {"Talk", :task_review_conversation},
          {"Quickfix", :task_review_quickfix}
        ] do
      {node, index} =
        Enum.find_value(view.nodes, fn
          %{kind: :actions, fields: fields} = node ->
            case Enum.find_index(fields, &(String.trim(&1.text) == label)) do
              nil -> nil
              index -> {node, index}
            end

          _ ->
            nil
        end)

      assert node.line >= 0xFFFFFFF0
      assert Presentation.field_action(view, node.line, index) == {:command, command}
      assert Presentation.field_action(view, node.line, index - 1) == {:command, command}
    end
  end

  test "rows keep Unicode text, styled diff signs, and exact change identity together" do
    buffer = changed_buffer("änderung")

    review =
      TaskReview.refresh(TaskReview.new("task", "New task"), [offer(buffer, "café.ex")], [])

    assert {key, _, _, _, _} = TaskReview.selected(review)
    review = TaskReview.show_diff(review, key, [{:removed, "original"}, {:added, "änderung"}])
    projection = Presentation.build(review)
    lines = String.split(projection.text, "\n")

    refute projection.text =~ "y Keep"
    assert Enum.at(lines, projection.cursor_row) =~ "└─ L1:1 replaced 1 line with 1"
    assert Presentation.action_at(projection.targets, projection.cursor_row, 14) == {:select, key}
    assert Presentation.action_at(projection.targets, projection.cursor_row + 1, 7) == nil
    assert Enum.at(lines, projection.cursor_row + 1) == "   - original"
    assert Enum.at(lines, projection.cursor_row + 2) == "   + änderung"

    for name <- [:astrodark, :catppuccin_frappe, :catppuccin_latte] do
      theme = Theme.get!(name)
      decorations = Presentation.decorate(Decorations.new(), projection, theme)

      assert Decorations.generated_row_background(decorations, projection.cursor_row) ==
               Theme.role_color(theme, :minga_shade)

      for {offset, fg} <- [{1, theme.git.deleted_fg}, {2, theme.git.added_fg}] do
        line = projection.cursor_row + offset

        assert Decorations.generated_row_background(decorations, line) ==
                 Color.interpolate(theme.editor.bg, fg, 0.15)

        assert [sign, code] =
                 Enum.sort_by(Decorations.highlights_for_line(decorations, line), & &1.start)

        assert sign.style.bold == true and code.style.bold != true
        assert sign.style.fg == fg
        assert code.style.fg == theme.editor.fg
      end
    end

    assert TaskReview.select(review, key) == review
  end

  test "semantic fields map back to exact logical byte ranges and selection does not rebuild text" do
    first = changed_buffer("α")
    second = changed_buffer("β\nγ")

    review =
      TaskReview.refresh(
        TaskReview.new("task", "Réparer"),
        [offer(first, "/a/café.ex"), offer(second, "/b/café.ex")],
        []
      )

    assert {first_key, _, _, _, _} = TaskReview.selected(review)
    {second_key, _, _, _, _} = Enum.at(review.pending, 1)
    view = Presentation.build(review)
    lines = String.split(view.text, "\n")

    assert %{data: %{new_file: false, count: 1}, kind: :file} =
             Enum.find(view.nodes, &(&1.id == {:file, :unreviewed, "/a/café.ex"}))

    for node <- view.nodes, {field, index} <- Enum.with_index(node.fields) do
      text =
        if node.line >= 0xFFFFFFF0,
          do: Enum.map_join(node.fields, & &1.text),
          else: Enum.at(lines, node.line)

      {first_byte, last_byte} = field.range

      assert binary_part(text, first_byte, last_byte - first_byte) == field.text

      assert Presentation.field_action(view, node.line, index) == field.action
    end

    assert group = view.groups[{:file, :unreviewed, "/b/café.ex"}]
    assert group.end_line == view.changes[second_key]
    assert group.start_line < group.end_line
    updated = Presentation.select(view, second_key)
    assert updated.text == view.text
    assert updated.nodes == view.nodes
    assert updated.groups == view.groups
    assert updated.cursor_row == view.changes[second_key]
    assert updated.bands[view.changes[first_key]] == nil
    assert updated.bands[view.changes[second_key]] == :selected
  end

  test "UTF-8 chrome key fields retain byte ranges and exact actions" do
    buffer = changed_buffer("änderung")
    review = TaskReview.refresh(TaskReview.new("task", "Unicode"), [offer(buffer, "café.ex")], [])
    projection = Presentation.build(review)

    node =
      Enum.find(projection.nodes, fn node ->
        Enum.any?(node.fields, &(&1.text == "↩"))
      end)

    assert node.line >= 0xFFFFFFF0
    assert %{kind: :actions} = Presentation.node_at(projection, node.line)

    {jump, jump_index} =
      Enum.find(Enum.with_index(node.fields), fn {field, _} -> field.text == "↩" end)

    assert jump.role == :key
    assert {first, last} = jump.range
    assert last - first == byte_size("↩")

    assert Presentation.field_action(projection, node.line, jump_index) ==
             {:command, :task_review_jump}

    assert Presentation.field_action(projection, node.line, jump_index + 1) ==
             {:command, :task_review_jump}

    refute projection.text =~ "↩"
  end

  test "an empty review highlights Show agents and offers New background agent instead of decisions" do
    projection = Presentation.build(TaskReview.new("draft-abcdef", "Minga task"))
    %{text: text, cursor_row: row} = projection

    assert text =~ "Nothing to review."
    assert Enum.at(String.split(text, "\n"), row) =~ "SPC a l Show agents"
    assert Presentation.action_at(projection.targets, row, 2) == {:command, :agent_tasks}
    assert Presentation.action_at(projection.targets, row + 1, 2) == {:command, :agent_new_task}
    refute text =~ "Unreviewed"
    refute text =~ "Kept"
    refute text =~ "Rejected"
  end

  test "review header stays quiet for one agent and names the goal when multiple agents have reviewable changes" do
    buffer = changed_buffer("updated")
    files = [offer(buffer, "a.ex")]

    quiet = TaskReview.new("task", "Fix auth lookup") |> TaskReview.refresh(files, [])
    quiet_header = Presentation.node_at(Presentation.build(quiet), 0xFFFFFFF0)
    assert Enum.map(quiet_header.fields, & &1.text) == ["*minga-review*", " · SPC a r"]

    parallel =
      quiet
      |> TaskReview.with_multiple_agents(true)

    parallel_header = Presentation.node_at(Presentation.build(parallel), 0xFFFFFFF0)

    assert Enum.map(parallel_header.fields, & &1.text) == [
             "*minga-review*",
             " · Fix auth lookup",
             " · SPC a r"
           ]
  end

  test "pin_summary renders Guided Review Tour stops in chrome + body and indexes settled section folds" do
    first = changed_buffer("first")
    last = changed_buffer("last")
    files = fn -> [offer(last, "z.ex"), offer(first, "a.ex")] end

    review =
      TaskReview.new("task", "Fix retries")
      |> TaskReview.describe("Fix retries", nil, {:done, 5_000})
      |> TaskReview.refresh(files.(), [])

    assert {1, 2, "a.ex", [_]} = TaskReview.active_stop(review)

    skipped = TaskReview.skip_file(review)
    assert {2, 2, "z.ex", [_]} = TaskReview.active_stop(skipped)
    assert {1, 2, "a.ex", [_]} = TaskReview.active_stop(TaskReview.skip_file(skipped))

    assert {{^first, _}, "a.ex", _, target, _} = TaskReview.selected(review)
    assert :ok = Buffer.decide_review(first, target, :keep)
    review = TaskReview.refresh(review, files.(), [])

    {z_key, "z.ex", _, z_target, _} = TaskReview.selected(review)

    stale_rejected =
      TaskReview.put_file_diffs(review, %{
        z_key => {:stale_target, [{:removed, "stale"}, {:added, "bad"}]},
        {self(), 999} => {nil, [{:removed, "unknown"}, {:added, "nil"}]}
      })

    assert stale_rejected.file_diffs == %{}

    review_with_diff =
      TaskReview.put_file_diffs(review, %{
        z_key => {z_target, [{:hunk, "-1,1 +1,1 @@"}, {:removed, "original"}, {:added, "last"}]}
      })

    pinned = Presentation.build(review_with_diff, pin_summary?: true)
    refute pinned.text =~ "In a file:"
    refute pinned.text =~ "Fix retries"
    assert String.starts_with?(pinned.text, "z.ex  1 hunk")
    assert pinned.text =~ "@@ -1,1 +1,1 @@"
    assert pinned.text =~ "- original"
    assert pinned.text =~ "+ last"
    assert %{kind: :task, line: task_line} = Enum.find(pinned.nodes, &(&1.kind == :task))
    assert %{kind: :summary, line: summary_line} = Enum.find(pinned.nodes, &(&1.kind == :summary))
    assert task_line >= 0xFFFFFFF0
    assert summary_line == task_line + 1

    assert Enum.any?(
             Enum.find(pinned.nodes, &(&1.kind == :summary)).fields,
             &(&1.text == "Stop 1 of 1")
           )

    assert {:ok, [_]} = Buffer.decide_review(last, elem(TaskReview.selected(review), 3), :reject)
    settled = TaskReview.refresh(review, files.(), [])
    settled_pinned = Presentation.build(settled, pin_summary?: true)
    refute settled_pinned.text =~ "Nothing left to decide."
    refute settled_pinned.text =~ "Passt."
    assert settled_pinned.text =~ "Kept · 1 change"
    assert settled_pinned.text =~ "Rejected · 1 change"
    assert settled_pinned.text =~ "Kept lines stay marked until your next commit."
    assert Map.has_key?(settled_pinned.groups, {:section, :kept})
    task_node = Enum.find(settled_pinned.nodes, &(&1.kind == :task))
    assert Enum.any?(task_node.fields, &(&1.role == :done and &1.text =~ "Passt."))
  end

  test "verification verdict renders in a pinned summary node and gates completion truth" do
    buffer = changed_buffer("updated")
    review = TaskReview.new("task", "Verify tests")
    base = TaskReview.refresh(review, [offer(buffer, "/repo/a.ex")], [])
    assert :ok = Buffer.decide_review(buffer, elem(TaskReview.selected(base), 3), :keep)

    failed = %{
      status: :failed,
      label: "Verification failed · exit 1",
      summary: "mix test",
      job_id: "job-1",
      job_epoch: 2,
      output_ref: nil,
      preview: "1 failure",
      exit_code: 1
    }

    failed_review =
      base
      |> TaskReview.with_verification(failed)
      |> TaskReview.refresh([offer(buffer, "/repo/a.ex")], [])

    refute failed_review.celebrate?
    failed_pinned = Presentation.build(failed_review, pin_summary?: true)

    verification_nodes =
      Enum.filter(failed_pinned.nodes, &(&1.kind == :summary and &1.id == {:verification}))

    assert [%{line: vline, fields: vfields}] = verification_nodes
    assert vline >= 0xFFFFFFF0
    assert Enum.any?(vfields, &(&1.role == {:state, :failed}))
    assert Enum.any?(vfields, &(&1.text == "Verification failed · exit 1"))
    assert Enum.any?(vfields, &(&1.text =~ "mix test"))

    assert Enum.any?(
             vfields,
             &(&1.role == :key and &1.text == "v" and
                 &1.action == {:command, :task_review_verification})
           )

    assert Enum.any?(
             vfields,
             &(&1.role == :action and &1.action == {:command, :task_review_verification})
           )

    failed_terminal = Presentation.build(failed_review, pin_summary?: false)
    assert failed_terminal.text =~ "Verification failed."
    refute failed_terminal.text =~ "All changes reviewed."
    refute failed_terminal.text =~ "Passt."

    unknown_review =
      base
      |> TaskReview.describe("Verify tests", "/repo", nil)
      |> TaskReview.with_verification(%{
        failed
        | status: :unknown,
          label: "Verification interrupted",
          exit_code: nil
      })
      |> TaskReview.refresh([offer(buffer, "/repo/a.ex")], [])

    unknown_terminal = Presentation.build(unknown_review, pin_summary?: false)
    assert unknown_terminal.text =~ "Changes reviewed. Task outcome unknown."
    refute unknown_terminal.text =~ "All changes reviewed."
    refute unknown_terminal.text =~ "Passt."

    [unknown_vnode] = Enum.filter(unknown_terminal.nodes, &(&1.id == {:verification}))
    refute Enum.any?(unknown_vnode.fields, &match?({:state, _}, &1.role))
  end

  defp changed_buffer(text) do
    buffer = start_supervised!({Buffer, content: "original"}, id: make_ref())
    assert :ok = Buffer.apply_edit(buffer, 0, 0, 0, 7, text, EditSource.minga("task", text))
    buffer
  end

  defp offer(buffer, path), do: {buffer, path, Buffer.task_review_entries(buffer, "task")}
end
