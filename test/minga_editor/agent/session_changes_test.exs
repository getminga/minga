defmodule MingaEditor.Agent.SessionChangesTest do
  use ExUnit.Case, async: true

  alias MingaEditor.Agent.{EditTimeline, FileChange, SessionChanges}
  alias MingaEditor.UI.Picker.{AgentChangesSource, Context}
  alias MingaEditor.RenderPipeline.TestHelpers

  describe "build/2" do
    test "reports 0, 1, 4, and 24 changed files with honest button labels and pending-first ordering" do
      assert %{entries: [], total_count: 0, pending_file_count: 0, button_label: "0 files"} =
               SessionChanges.build(EditTimeline.new(), nil)

      one = record_files(EditTimeline.new(), ["lib/one.ex"])
      one_summary = SessionChanges.build(one, nil)
      assert one_summary.button_label == "1 file · 1 pending"
      assert one_summary.compact_label == "1 file"

      assert [%{display_path: "lib/one.ex", status: :pending, status_label: "1 pending"}] =
               one_summary.entries

      four = record_files(EditTimeline.new(), ["lib/a.ex", "lib/b.ex", "lib/c.ex", "lib/d.ex"])

      review_state = %{
        project_root: nil,
        pending_counts: %{
          Path.expand("lib/b.ex") => 2,
          Path.expand("lib/d.ex") => 1
        },
        decision_counts: %{
          Path.expand("lib/a.ex") => {1, 0},
          Path.expand("lib/c.ex") => {0, 1}
        },
        index_pending_paths: nil,
        mounted_for_task?: true
      }

      four_summary = SessionChanges.build(four, review_state)
      assert four_summary.button_label == "4 files · 2 pending"
      assert four_summary.compact_label == "4 files"

      assert Enum.map(
               four_summary.entries,
               &{&1.path, &1.timeline_index, &1.status, &1.status_label, &1.tone, &1.reviewable?,
                &1.group}
             ) == [
               {"lib/b.ex", 2, :pending, "2 pending", :accent, true, "Pending"},
               {"lib/d.ex", 4, :pending, "1 pending", :accent, true, "Pending"},
               {"lib/a.ex", 1, :kept, "reviewed", :success, false, "Reviewed"},
               {"lib/c.ex", 3, :rejected, "rejected", :error, false, "Reviewed"}
             ]

      settled_state = %{
        review_state
        | pending_counts: %{},
          decision_counts: %{
            Path.expand("lib/a.ex") => {1, 0},
            Path.expand("lib/b.ex") => {1, 0},
            Path.expand("lib/c.ex") => {1, 0},
            Path.expand("lib/d.ex") => {1, 0}
          }
      }

      settled = SessionChanges.build(four, settled_state)
      assert settled.button_label == "4 files"
      assert settled.pending_file_count == 0
      assert Enum.all?(settled.entries, &(not &1.reviewable?))

      twenty_four = record_files(EditTimeline.new(), Enum.map(1..24, &"lib/mod_#{&1}.ex"))
      many_summary = SessionChanges.build(twenty_four, nil)
      assert many_summary.total_count == 24
      assert many_summary.button_label == "24 files · 24 pending"
      assert many_summary.compact_label == "24 files"
    end

    test "distinguishes duplicate basenames and marks recovered non-pending files as history" do
      root = "/workspace/project"

      timeline =
        EditTimeline.new()
        |> EditTimeline.record_edit(change("#{root}/lib/auth/session.ex", "t1", "a\n", "a\nb\n"))
        |> EditTimeline.record_edit(change("#{root}/lib/chat/session.ex", "t2", "x\n", "x\ny\n"))
        |> EditTimeline.recover_files(%{"#{root}/lib/old/legacy.ex" => 3})

      review_state = %{
        project_root: root,
        pending_counts: %{"#{root}/lib/auth/session.ex" => 1},
        decision_counts: %{},
        index_pending_paths: MapSet.new(["#{root}/lib/auth/session.ex"]),
        mounted_for_task?: false
      }

      summary = SessionChanges.build(timeline, review_state)
      assert summary.button_label == "3 files · 1 pending"

      assert [
               %{
                 display_path: "lib/auth/session.ex",
                 status: :pending,
                 status_label: "1 pending",
                 meta: "+1 −0"
               },
               %{
                 display_path: "lib/chat/session.ex",
                 status: :settled,
                 status_label: "reviewed",
                 reviewable?: false
               },
               %{
                 display_path: "lib/old/legacy.ex",
                 status: :history,
                 status_label: "history",
                 meta: "3 edits",
                 reviewable?: false
               }
             ] = summary.entries
    end
  end

  describe "AgentChangesSource honest picker projection" do
    test "omits Review action for settled rows while preserving path-then-file labels and status chips" do
      root = "/workspace/project"
      timeline = record_files(EditTimeline.new(), ["#{root}/lib/a.ex", "#{root}/lib/b.ex"])

      review_state = %{
        project_root: root,
        pending_counts: %{"#{root}/lib/b.ex" => 2},
        decision_counts: %{"#{root}/lib/a.ex" => {1, 0}},
        index_pending_paths: nil,
        mounted_for_task?: true
      }

      %{entries: entries} = SessionChanges.build(timeline, review_state)

      items =
        TestHelpers.base_state()
        |> Context.from_editor_state(%{files: entries, origin: :fixture})
        |> AgentChangesSource.candidates()

      assert [pending_item, reviewed_item] = items
      assert pending_item.label == "lib/b.ex"
      assert pending_item.group == "Pending"
      assert pending_item.status.text == "2 pending"
      assert {"Review changes", :review} in AgentChangesSource.actions(pending_item)

      assert reviewed_item.label == "lib/a.ex"
      assert reviewed_item.group == "Reviewed"
      assert reviewed_item.status.text == "reviewed"
      refute {"Review changes", :review} in AgentChangesSource.actions(reviewed_item)
      assert [{"Open file", :open} | _] = AgentChangesSource.actions(reviewed_item)
    end
  end

  describe "render_review_state/2" do
    @tag :tmp_dir
    test "reads live timeline entries across primary and sibling worktree ReviewIndex ETS tables",
         %{tmp_dir: dir} do
      id = System.unique_integer([:positive])
      registry = :"session_changes_index_reg_#{id}"
      supervisor = :"session_changes_index_sup_#{id}"
      events = :"session_changes_index_events_#{id}"

      start_supervised!({Registry, keys: :unique, name: registry})
      start_supervised!({DynamicSupervisor, name: supervisor, strategy: :one_for_one})
      start_supervised!({Minga.Events, name: events}, id: {:events, id})

      primary = Path.join(dir, "main")
      sibling = Path.join(dir, "wt-feature")
      swap_dir = Path.join(dir, "swap")
      File.mkdir_p!(Path.join(primary, "lib"))
      File.mkdir_p!(Path.join(sibling, "lib"))

      primary_file = Path.join(primary, "lib/settled.ex")
      sibling_file = Path.join(sibling, "lib/pending.ex")

      record_swap(swap_dir, primary_file, false)
      record_swap(swap_dir, sibling_file, true)

      opts = [
        registry: registry,
        supervisor: supervisor,
        events_registry: events,
        swap_opts: [swap_dir: swap_dir, pid_alive?: fn _pid -> false end]
      ]

      {:ok, p_pid} = Minga.Session.ReviewIndex.ensure_started(primary, opts)
      {:ok, s_pid} = Minga.Session.ReviewIndex.ensure_started(sibling, opts)
      _ = Minga.Test.Call.state(p_pid)
      _ = Minga.Test.Call.state(s_pid)

      timeline = record_files(EditTimeline.new(), [primary_file, sibling_file])
      state = TestHelpers.base_state()
      workspace = put_in(state.workspace.agent_ui.edit_timeline, timeline).workspace
      workspace = %{workspace | file_tree: %{workspace.file_tree | project_root: primary}}

      review_state = SessionChanges.render_review_state(workspace, opts)
      assert MapSet.member?(review_state.index_pending_paths, sibling_file)
      refute MapSet.member?(review_state.index_pending_paths, primary_file)

      summary = SessionChanges.build(timeline, review_state)

      assert [
               %{expanded_path: ^sibling_file, status: :pending, reviewable?: true},
               %{expanded_path: ^primary_file, status: :settled, reviewable?: false}
             ] = summary.entries
    end
  end

  defp record_files(timeline, paths) do
    paths
    |> Enum.with_index(1)
    |> Enum.reduce(timeline, fn {path, idx}, acc ->
      EditTimeline.record_edit(acc, change(path, "tc-#{idx}", "old\n", "new\n"))
    end)
  end

  defp change(path, id, before_content, after_content) do
    %FileChange{
      path: path,
      tool_call_id: id,
      tool_name: "edit_file",
      before_content: before_content,
      after_content: after_content
    }
  end

  defp record_swap(swap_dir, file, unreviewed?) do
    review = %{
      kind: :clean,
      dirty: nil,
      saved: {:crypto.hash(:sha256, "bytes"), "committed review"},
      text: nil,
      unreviewed: unreviewed?,
      pending: nil
    }

    opts = [swap_dir: swap_dir, os_pid: 99_999, incarnation: 1, generation: 1, review: review]
    :ok = Minga.Session.Swap.write(file, "", opts)
  end
end
