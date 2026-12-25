defmodule MingaEditor.Shell.Traditional.SessionsSidebarTest do
  @moduledoc """
  Tests the left Sessions sidebar (`SPC a l`): `StructuredList` projection, offer-gated `surface_action` routing, approval expansion, cross-project read-only peeks, filtering, grouping, and neutral Act Menu.
  """

  use Minga.Test.EditorCase, async: true, rendering: :disabled

  import Bitwise, only: [band: 2]

  alias Minga.RenderModel.UI.StructuredList
  alias Minga.Test.Storyboard.Session, as: StoryboardSession
  alias MingaAgent.ToolApproval.{Offer, Preview, Public, Target}
  alias MingaEditor.Agent.Tasks.Entry
  alias MingaEditor.Extension.Sidebar
  alias MingaEditor.FocusOwner
  alias MingaEditor.RenderModel.UI.SessionsSidebarBuilder
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.SessionsSidebarWorkflow
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State.SessionsSidebar

  setup do
    ctx = start_editor("hello world")
    {:ok, editor: ctx.editor, port: ctx.port, ctx: ctx}
  end

  defp session(%{ctx: ctx}),
    do: %StoryboardSession{ctx: ctx, root: "", file: "", home_window: 0, child_id: make_ref()}

  defp sessions_model(ctx) do
    model = StoryboardSession.model(session(ctx))

    Enum.find(model.ui.structured_lists || [], fn list ->
      list.surface_id == :extension_sidebar and
        list.instance_id == SessionsSidebarBuilder.instance_id()
    end)
  end

  defp put_fake_entry(ctx, pid, %Entry{} = entry) do
    :sys.replace_state(ctx.editor, fn state ->
      entries = Map.put(state.agent_connection.tasks.entries, pid, entry)
      tasks = %{state.agent_connection.tasks | entries: entries}
      %{state | agent_connection: %{state.agent_connection | tasks: tasks}}
    end)
  end

  defp fake_approval(pid, command) do
    n = System.unique_integer([:positive])
    target = Target.new("session-#{n}", "tc-#{n}", "req-#{n}")
    preview = Preview.new(:command, command, [command])
    public = Public.new(target, "shell", %{"command" => command}, preview, %Offer{})
    MingaEditor.Agent.PendingApproval.new(pid, public)
  end

  test "SPC a l toggles and focuses the Sessions sidebar via BuiltinSurfaces", ctx do
    state0 = editor_state(ctx)
    table = Sidebar.table_for(state0)

    # Opening via SPC a l focuses the sidebar and claims keyboard ownership.
    _ = StoryboardSession.press(session(ctx), "SPC a l")
    state1 = editor_state(ctx)

    assert SessionsSidebarWorkflow.focused?(state1)
    assert FocusOwner.derive(state1).surface == :sessions_sidebar
    assert FocusOwner.buffer_edit_target(state1) == :none

    entry = Sidebar.get(table, "sessions")
    assert entry.semantic_kind == "structured_list"
    assert entry.preferred_width == 36
    assert entry.visible?
    assert entry.focused?

    list = sessions_model(ctx)
    assert list.surface_id == :extension_sidebar
    assert list.placement == :sidebar
    assert list.instance_id == StructuredList.extension_sidebar_instance_id("sessions")
    assert list.offer > 0
    assert list.subtitle == "· Sessions"

    # Pressing SPC a l again closes and releases focus.
    _ = StoryboardSession.press(session(ctx), "SPC a l")
    state2 = editor_state(ctx)
    refute SessionsSidebarWorkflow.focused?(state2)
    assert FocusOwner.derive(state2).surface != :sessions_sidebar
  end

  test "orders Needs you, Working, Failed above time buckets and expands only the selected Needs you row",
       ctx do
    now = System.os_time(:millisecond)
    p_needs = spawn(fn -> Process.sleep(:infinity) end)
    p_work = spawn(fn -> Process.sleep(:infinity) end)
    p_fail = spawn(fn -> Process.sleep(:infinity) end)
    p_done = spawn(fn -> Process.sleep(:infinity) end)

    on_exit(fn ->
      Enum.each([p_needs, p_work, p_fail, p_done], &Process.exit(&1, :kill))
    end)

    put_fake_entry(ctx, p_needs, %Entry{
      pid: p_needs,
      seq: 1,
      task_id: "t-needs",
      title: "Refactor picker query reconciliation",
      started_at: now - 5_000,
      changed_at: now - 1_000,
      status: :tool_executing,
      approval: fake_approval(p_needs, "mix test --only integration")
    })

    put_fake_entry(ctx, p_work, %Entry{
      pid: p_work,
      seq: 2,
      task_id: "t-work",
      title: "Audit Storyboard spacing",
      started_at: now - 60_000,
      changed_at: now - 30_000,
      status: :thinking
    })

    put_fake_entry(ctx, p_fail, %Entry{
      pid: p_fail,
      seq: 3,
      task_id: "t-fail",
      title: "Open remote staging GPU",
      started_at: now - 120_000,
      changed_at: now - 90_000,
      status: :error
    })

    put_fake_entry(ctx, p_done, %Entry{
      pid: p_done,
      seq: 4,
      task_id: "t-done",
      title: "Command-prefix parsing rules",
      started_at: now - 600_000,
      changed_at: now - 300_000,
      status: :idle,
      turns: 2
    })

    _ = StoryboardSession.press(session(ctx), "SPC a l")
    list = sessions_model(ctx)

    titles = Enum.map(list.rows, & &1.title)

    assert titles == [
             "Refactor picker query reconciliation",
             "Audit Storyboard spacing",
             "Open remote staging GPU",
             "Today",
             "Command-prefix parsing rules"
           ]

    [needs_row, work_row, fail_row, section_row, done_row] = list.rows
    assert needs_row.glyph == :waiting
    assert needs_row.tone == :warning
    assert band(needs_row.flags, StructuredList.row_tinted()) != 0
    assert band(needs_row.flags, StructuredList.row_edge_mark()) != 0
    assert needs_row.badge == "mix test --only integration"

    assert Enum.map(needs_row.actions, &{&1.label, &1.key, &1.tone}) == [
             {"Allow once", "y", :success},
             {"Diff", "=", :none},
             {"Deny", "n", :error}
           ]

    assert work_row.glyph == :working
    assert fail_row.glyph == :failed
    assert band(section_row.flags, StructuredList.row_section_header()) != 0
    assert done_row.glyph == :done

    # Moving down collapses the Needs you row back to a compact 2-line card.
    _ = StoryboardSession.press(session(ctx), "j")
    list2 = sessions_model(ctx)
    [collapsed_needs | _] = list2.rows
    assert collapsed_needs.badge == ""
    refute Enum.any?(collapsed_needs.actions, &(&1.kind == :row_action))
  end

  test "surface_action and surface_action_payload reject stale offers and filter/scope when current",
       ctx do
    _ = StoryboardSession.press(session(ctx), "SPC a l")
    list = sessions_model(ctx)
    assert list.offer > 0

    # Stale offer is ignored.
    send_gui_action_sync(ctx, {:surface_action, 7, list.offer + 99, "toggle_projects", 0})
    assert SessionsSidebarWorkflow.state(editor_state(ctx)).project_scope == :current

    # Matching offer toggles All projects.
    send_gui_action_sync(ctx, {:surface_action, 7, list.offer, "toggle_projects", 0})
    assert SessionsSidebarWorkflow.state(editor_state(ctx)).project_scope == :all

    # Live query update via surface_action_payload (0x8A).
    list2 = sessions_model(ctx)

    send_gui_action_sync(
      ctx,
      {:surface_action_payload, 7, list2.offer, "set_query", 0, 0, "picker"}
    )

    assert SessionsSidebarWorkflow.state(editor_state(ctx)).query == "picker"
  end

  test "F toggles All projects, cross-project peek stays read-only with banner, and g. opens neutral Act Menu",
       ctx do
    now = System.os_time(:millisecond)

    saved = [
      %{
        id: "dfiles-1",
        title: "Sync Antigravity skills",
        project_path: "/other/dfiles",
        archived?: false,
        model_name: "GPT-5.6",
        last_message_at: now - 120_000
      }
    ]

    state = editor_state(ctx)
    ft = %{state.workspace.file_tree | project_root: "/code/minga"}
    state = %{state | workspace: %{state.workspace | file_tree: ft}}
    state = SessionsSidebarWorkflow.open(state, now: now, saved_sessions: saved)

    state =
      SessionsSidebarWorkflow.run(state, :sessions_toggle_projects,
        now: now,
        saved_sessions: saved
      )

    list = SessionsSidebarBuilder.build_for_editor(state, true, now: now, saved_sessions: saved)
    assert list.title == "All projects"
    assert Enum.any?(list.rows, &(&1.title == "dfiles"))
    assert Enum.any?(list.rows, &(&1.title == "Sync Antigravity skills"))

    # Peeking a cross-project session keeps the active project untouched and emits the read-only banner.
    dfiles_row = Enum.find(list.rows, &(&1.title == "Sync Antigravity skills"))
    assert dfiles_row.icon == "lock"

    state =
      SessionsSidebarWorkflow.handle_surface_action(
        state,
        list.offer,
        "visit",
        dfiles_row.id,
        now: now,
        saved_sessions: saved
      )

    list2 = SessionsSidebarBuilder.build_for_editor(state, true, now: now, saved_sessions: saved)
    assert list2.banner.message == "Read-only peek · belongs to dfiles"
    assert list2.banner.action_id == "switch_project"
    assert list2.banner.action_label == "Switch to dfiles"

    # Act Menu uses :neutral role (no coloured outer left edge), single honest key, and Delete copy.
    state =
      SessionsSidebarWorkflow.open_act_menu(state, "session:dfiles-1",
        now: now,
        saved_sessions: saved
      )

    %TraditionalState{act_menu: menu} = Runtime.state(state.shell_runtime)
    assert menu.role == :neutral
    delete_entry = Enum.find(menu.rows, fn {row, _action} -> row.label == "Delete…" end)
    assert {delete_row, {:sessions_sidebar, :delete}} = delete_entry
    assert delete_row.key == "d"
    assert delete_row.detail == "Removes saved transcript"
  end

  test "pure SessionsSidebar state transitions cycle scopes and clear filters" do
    s = %SessionsSidebar{}
    assert s.scope == :all
    assert SessionsSidebar.cycle_scope(s, 1).scope == :active
    assert SessionsSidebar.cycle_scope(s, -1).scope == :archived

    assert s
           |> SessionsSidebar.set_query("abc")
           |> SessionsSidebar.clear_filter()
           |> Map.get(:query) == ""
  end
end
