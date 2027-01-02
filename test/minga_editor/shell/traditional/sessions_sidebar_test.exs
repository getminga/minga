defmodule MingaEditor.Shell.Traditional.SessionsSidebarTest do
  @moduledoc """
  Tests the left Sessions sidebar (`SPC a l`): `StructuredList` projection, offer-gated `surface_action` routing, approval expansion, cross-project read-only peeks, filtering, grouping, and neutral Act Menu.
  """

  # Runs serially because lifecycle-hook tests read the shared default SessionStore,
  # which concurrent async tests mutate during --repeat-until-failure runs.
  use Minga.Test.EditorCase, async: false, rendering: :disabled

  import Bitwise, only: [band: 2]

  alias Minga.RenderModel.UI.StructuredList
  alias Minga.Test.Storyboard.Session, as: StoryboardSession
  alias Minga.Test.StubServer
  alias MingaAgent.{Session, SessionManager, SessionStore}
  alias MingaAgent.ToolApproval.{Offer, Preview, Public, Target}
  alias MingaEditor.Agent.Tasks.Entry
  alias MingaEditor.Extension.{PanelOffers, Sidebar}
  alias MingaEditor.Extension.Sidebar.View
  alias MingaEditor.FocusOwner
  alias MingaEditor.RenderModel.UI.SessionsSidebarBuilder
  alias MingaEditor.RenderPipeline.FrameIntent
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.SessionsSidebarWorkflow
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State.{Conversations, SessionsSidebar}

  setup :start_sidebar_editor

  defp start_sidebar_editor(%{state_only: true}), do: :ok

  defp start_sidebar_editor(tags) do
    project_server =
      start_supervised!(
        {Minga.Project, name: nil, subscribe: false, file_find_module: Minga.Project.SlowFileFind}
      )

    ctx =
      start_editor("hello world",
        project_server: project_server,
        rendering: Map.get(tags, :rendering, :disabled),
        agent_provider_module: Map.get(tags, :agent_provider_module)
      )

    {:ok, editor: ctx.editor, port: ctx.port, ctx: ctx, project_server: project_server}
  end

  defp session(%{ctx: ctx}),
    do: %StoryboardSession{ctx: ctx, root: "", file: "", home_window: 0, child_id: make_ref()}

  defp start_sidebar_session do
    start_supervised!(StubServer, id: make_ref())
  end

  defp sessions_model(ctx) do
    model = StoryboardSession.model(session(ctx))

    Enum.find(model.ui.structured_lists || [], fn list ->
      list.surface_id == :extension_sidebar and
        list.instance_id == SessionsSidebarBuilder.instance_id()
    end)
  end

  defp await_sessions_ack(ctx) do
    wait_until(ctx, fn state ->
      case state.extension_surfaces.displayed_sidebar_offer do
        %{provider: :sessions, offer: offer} ->
          SessionsSidebarWorkflow.state(state).offer == offer

        _pending ->
          false
      end
    end)
  end

  defp acknowledge_sessions_projection(state, now) do
    model =
      state
      |> FrameIntent.from_editor_state(nil, now)
      |> Map.fetch!(:sessions_sidebar_slice)
      |> SessionsSidebarBuilder.build_from_slice(saved_sessions: [])

    binding = PanelOffers.with_sessions_binding(PanelOffers.frame_binding(state), [model])
    PanelOffers.frame_applied(state, binding)
  end

  defp sidebar_row(%StructuredList{rows: rows}, title) do
    Enum.reduce_while(rows, nil, fn row, section ->
      cond do
        band(row.flags, StructuredList.row_section_header()) != 0 -> {:cont, row.title}
        row.title == title -> {:halt, {section, row}}
        true -> {:cont, section}
      end
    end)
  end

  defp sidebar_state do
    table = __MODULE__.SidebarFixture
    owner = start_supervised!({Sidebar, name: table, notify: false})
    {:ok, host} = Minga.Extension.Publication.host(owner)

    %MingaEditor.State{
      workspace: %MingaEditor.Session.State{},
      extension_surfaces: MingaEditor.State.ExtensionSurfaces.new(panel_publication: host)
    }
  end

  defp display_extension_sidebar(state) do
    state = View.capture(state)
    {_entry, target} = View.frame(state)
    PanelOffers.frame_applied(state, PanelOffers.frame_binding(state, target))
  end

  defp put_fake_entry(%MingaEditor.State{} = state, pid, %Entry{} = entry) do
    entries = Map.put(state.agent_connection.tasks.entries, pid, entry)
    tasks = %{state.agent_connection.tasks | entries: entries}
    %{state | agent_connection: %{state.agent_connection | tasks: tasks}}
  end

  defp put_fake_entry(ctx, pid, %Entry{} = entry) do
    :sys.replace_state(ctx.editor, &put_fake_entry(&1, pid, entry))
  end

  defp fake_approval(pid, command) do
    n = System.unique_integer([:positive])
    target = Target.new("session-#{n}", "tc-#{n}", "req-#{n}")
    preview = Preview.new(:command, command, [command])
    public = Public.new(target, "shell", %{"command" => command}, preview, %Offer{})
    MingaEditor.Agent.PendingApproval.new(pid, public)
  end

  test "retained remote rows qualify their activity without moving local selection or changing order",
       ctx do
    now = 1_700_000_000_000
    saved = [%{id: "local", title: "Local work", last_message_at: now - 30_000, archived?: false}]
    opts = [saved_sessions: saved, now: now]

    failure = %{
      server_name: "other",
      session_id: "failed",
      pid: self(),
      token: "available",
      phase: :ready,
      details: {:available, %{title: "Failed task", status: :failed, last_message_at: now}}
    }

    rows = [
      %{
        server_name: "studio",
        session_id: "older",
        pid: self(),
        token: nil,
        details:
          {:available, %{title: "Older", status: :tool_executing, last_message_at: now - 60_000}}
      },
      %{
        server_name: "studio",
        session_id: "undated",
        pid: self(),
        token: nil,
        details: {:available, %{title: "Undated", status: :thinking}}
      }
    ]

    snapshot = fn phase ->
      studio = Enum.map(rows, &Map.put(&1, :phase, phase))
      Keyword.put(opts, :remote_sessions, [failure | studio])
    end

    ready = snapshot.(:ready)
    state = editor_state(ctx)
    all = SessionsSidebarWorkflow.open(state, [selected_key: "session:local"] ++ ready)

    active =
      state
      |> SessionsSidebarWorkflow.open([selected_key: "remote:studio:older"] ++ ready)
      |> SessionsSidebarWorkflow.run(:sessions_next_scope, ready)

    assert SessionsSidebarWorkflow.state(active).scope == :active

    for {opened, selected} <- [{all, "Local work"}, {active, "Older"}] do
      live = SessionsSidebarBuilder.build_for_editor(opened, true, ready)
      assert live.status == :working
      assert [%{glyph: :working}, %{glyph: :working}, %{glyph: :failed} | _] = live.rows
      assert %{value: "3"} = Enum.find(live.controls, &(&1.action_id == "scope_active"))

      for phase <- [:pending, :stale] do
        refreshed =
          SessionsSidebarWorkflow.refresh_after_conversation_change(opened, snapshot.(phase))

        list = SessionsSidebarBuilder.build_for_editor(refreshed, true, opts)
        assert is_nil(list.banner)
        assert list.status == :ready
        assert list.selected_id == live.selected_id
        assert %{title: ^selected} = Enum.find(list.rows, &(&1.id == list.selected_id))
        assert %{value: "3"} = Enum.find(list.controls, &(&1.action_id == "scope_active"))
        assert Enum.map(list.rows, &{&1.id, &1.title}) == Enum.map(live.rows, &{&1.id, &1.title})
        assert %{title: "Failed task", glyph: :failed} = Enum.at(list.rows, 2)

        for row <- Enum.take(list.rows, 2) do
          assert %{glyph: :agent_session, subtitle: "on studio", meta: "Last known"} = row
          assert band(row.flags, StructuredList.row_tinted()) == 0
          assert band(row.flags, StructuredList.row_edge_mark()) == 0
        end
      end
    end
  end

  test "SPC a l toggles and focuses the Sessions sidebar via BuiltinSurfaces", ctx do
    # Opening via SPC a l focuses the sidebar and claims keyboard ownership.
    _ = StoryboardSession.press(session(ctx), "SPC a l")
    state1 = editor_state(ctx)

    assert SessionsSidebarWorkflow.focused?(state1)
    assert FocusOwner.derive(state1).surface == :sessions_sidebar
    assert FocusOwner.buffer_edit_target(state1) == :none

    entry = Sidebar.get(state1, "sessions")
    assert entry.semantic_kind == "structured_list"
    assert entry.preferred_width == 36
    assert entry.visible?
    assert entry.focused?

    list = sessions_model(ctx)
    assert list.surface_id == :extension_sidebar
    assert list.placement == :sidebar
    assert list.instance_id == StructuredList.extension_sidebar_instance_id("sessions")
    assert list.offer > 0
    assert list.title == "Sessions"
    assert list.subtitle == ""

    # Pressing SPC a l again closes and releases focus.
    _ = StoryboardSession.press(session(ctx), "SPC a l")
    state2 = editor_state(ctx)
    refute SessionsSidebarWorkflow.focused?(state2)
    assert FocusOwner.derive(state2).surface != :sessions_sidebar
  end

  @tag :state_only
  test "orders Needs you, Working, Failed above time buckets and expands only the selected Needs you row" do
    now = DateTime.to_unix(~U[2026-08-12 12:00:00Z], :millisecond)
    p_needs = spawn(fn -> Process.sleep(:infinity) end)
    p_work = spawn(fn -> Process.sleep(:infinity) end)
    p_fail = spawn(fn -> Process.sleep(:infinity) end)
    p_done = spawn(fn -> Process.sleep(:infinity) end)

    on_exit(fn ->
      Enum.each([p_needs, p_work, p_fail, p_done], &Process.exit(&1, :kill))
    end)

    state =
      put_fake_entry(sidebar_state(), p_needs, %Entry{
        pid: p_needs,
        seq: 1,
        task_id: "t-needs",
        title: "Refactor picker query reconciliation",
        started_at: now - 5_000,
        changed_at: now - 1_000,
        last_message_at: now - 3 * 86_400_000,
        status: :tool_executing,
        approval: fake_approval(p_needs, "mix test --only integration")
      })

    state =
      put_fake_entry(state, p_work, %Entry{
        pid: p_work,
        seq: 2,
        task_id: "t-work",
        title: "Audit Storyboard spacing",
        started_at: now - 60_000,
        changed_at: now - 30_000,
        last_message_at: now - 3 * 86_400_000,
        status: :thinking
      })

    state =
      put_fake_entry(state, p_fail, %Entry{
        pid: p_fail,
        seq: 3,
        task_id: "t-fail",
        title: "Open remote staging GPU",
        started_at: now - 120_000,
        changed_at: now - 90_000,
        last_message_at: now - 3 * 86_400_000,
        status: :error
      })

    state =
      put_fake_entry(state, p_done, %Entry{
        pid: p_done,
        seq: 4,
        task_id: "t-done",
        title: "Command-prefix parsing rules",
        started_at: now - 600_000,
        changed_at: now - 300_000,
        status: :idle,
        turns: 2
      })

    state = SessionsSidebarWorkflow.open(state, now: now, saved_sessions: [])
    list = SessionsSidebarBuilder.build_for_editor(state, true, now: now, saved_sessions: [])
    [needs_row, work_row, fail_row | _] = list.rows

    assert [needs_row.title, work_row.title, fail_row.title] == [
             "Refactor picker query reconciliation",
             "Audit Storyboard spacing",
             "Open remote staging GPU"
           ]

    assert needs_row.glyph == :waiting
    assert needs_row.tone == :warning
    assert band(needs_row.flags, StructuredList.row_tinted()) != 0
    assert band(needs_row.flags, StructuredList.row_edge_mark()) != 0
    assert needs_row.badge == "mix test --only integration"

    assert Enum.map(needs_row.actions, &{&1.label, &1.key, &1.tone}) == [
             {"Allow once", "y", :success},
             {"Always", "a", :none},
             {"This turn", "t", :none},
             {"Diff", "=", :none},
             {"Deny", "n", :error}
           ]

    assert work_row.glyph == :working
    assert fail_row.glyph == :failed

    assert Enum.map(list.rows, & &1.title) == [
             "Refactor picker query reconciliation",
             "Audit Storyboard spacing",
             "Open remote staging GPU",
             "Today",
             "Command-prefix parsing rules"
           ]

    [_n, _w, _f, section_row, done_row] = list.rows
    assert band(section_row.flags, StructuredList.row_section_header()) != 0
    assert done_row.glyph == :done

    # Moving down collapses the Needs you row back to a compact 2-line card.
    next = SessionsSidebarWorkflow.run(state, :sessions_next, now: now, saved_sessions: [])
    list2 = SessionsSidebarBuilder.build_for_editor(next, true, now: now, saved_sessions: [])
    [collapsed_needs | _] = list2.rows
    assert collapsed_needs.badge == ""
    assert collapsed_needs.subtitle == "Needs you · mix test --only integration"
    refute Enum.any?(collapsed_needs.actions, &(&1.kind == :row_action))
  end

  test "collapsed Needs you parent with empty detail does not leak sentinel into subtitle", ctx do
    now = System.os_time(:millisecond)
    parent_pid = spawn(fn -> Process.sleep(:infinity) end)
    child_pid = spawn(fn -> Process.sleep(:infinity) end)

    on_exit(fn ->
      for pid <- [parent_pid, child_pid], Process.alive?(pid), do: Process.exit(pid, :kill)
    end)

    n = System.unique_integer([:positive])
    empty_target = Target.new("session-#{n}", "tc-#{n}", "req-#{n}")
    empty_preview = Preview.new(:command, "", [])
    empty_public = Public.new(empty_target, "", %{}, empty_preview, %Offer{})
    empty_approval = MingaEditor.Agent.PendingApproval.new(parent_pid, empty_public)

    put_fake_entry(ctx, parent_pid, %Entry{
      pid: parent_pid,
      seq: 1,
      task_id: "t-parent-needs",
      title: "Parent awaiting approval",
      started_at: now - 5_000,
      changed_at: now - 1_000,
      status: :tool_executing,
      approval: empty_approval
    })

    put_fake_entry(ctx, child_pid, %Entry{
      pid: child_pid,
      parent: parent_pid,
      seq: 2,
      task_id: "t-child-sub",
      title: "Child subagent",
      started_at: now - 4_000,
      changed_at: now - 500,
      status: :thinking
    })

    _ = StoryboardSession.press(session(ctx), "SPC a l")

    list =
      SessionsSidebarBuilder.build_for_editor(editor_state(ctx), false,
        now: now,
        saved_sessions: []
      )

    row = Enum.find(list.rows, &(&1.title == "Parent awaiting approval"))
    assert row.badge == ""
    assert row.subtitle == "Needs you"
    refute row.subtitle =~ "collapsed_children"
  end

  test "resting rows show rich metadata and Earlier auto-collapses past threshold with toggle",
       ctx do
    now = System.os_time(:millisecond)
    p_remote = spawn(fn -> Process.sleep(:infinity) end)
    p_turns = spawn(fn -> Process.sleep(:infinity) end)

    on_exit(fn ->
      for pid <- [p_remote, p_turns], Process.alive?(pid), do: Process.exit(pid, :kill)
    end)

    put_fake_entry(ctx, p_remote, %Entry{
      pid: p_remote,
      seq: 10,
      task_id: "t-remote",
      title: "Benchmark tree-sitter parse",
      host: "basement",
      model: "anthropic/claude-sonnet-4-6",
      started_at: now - 600_000,
      changed_at: now - 120_000,
      status: :idle,
      turns: 4
    })

    put_fake_entry(ctx, p_turns, %Entry{
      pid: p_turns,
      seq: 11,
      task_id: "t-turns",
      title: "Check grammar rules",
      started_at: now - 700_000,
      changed_at: now - 180_000,
      status: :idle,
      turns: 3
    })

    earlier_saved =
      for i <- 1..6 do
        %{
          id: "earlier-#{i}",
          title: "Older session #{i}",
          last_message_at: now - (200_000 + i * 1_000) * 1_000,
          model_name: "claude-opus-4-6",
          turn_count: i,
          archived?: false
        }
      end

    state =
      SessionsSidebarWorkflow.open(editor_state(ctx),
        now: now,
        saved_sessions: earlier_saved
      )

    list =
      SessionsSidebarBuilder.build_for_editor(state, true,
        now: now,
        saved_sessions: earlier_saved
      )

    remote_row = Enum.find(list.rows, &(&1.title == "Benchmark tree-sitter parse"))
    assert remote_row.icon == "server.rack"
    assert remote_row.subtitle == "on basement · Sonnet 4.6"

    turns_row = Enum.find(list.rows, &(&1.title == "Check grammar rules"))
    assert turns_row.subtitle == "3 turns"

    today_header = Enum.find(list.rows, &(&1.title == "Today"))
    assert today_header.meta == "2"

    earlier_header = Enum.find(list.rows, &(&1.title == "Earlier"))
    assert earlier_header.meta == "6"
    assert band(earlier_header.flags, StructuredList.row_expandable()) != 0
    assert band(earlier_header.flags, StructuredList.row_expanded()) == 0
    refute Enum.any?(list.rows, &String.starts_with?(&1.title, "Older session "))

    expanded_state =
      SessionsSidebarWorkflow.handle_surface_action(
        state,
        list.offer,
        "toggle",
        earlier_header.id,
        now: now,
        saved_sessions: earlier_saved
      )

    expanded_list =
      SessionsSidebarBuilder.build_for_editor(expanded_state, true,
        now: now,
        saved_sessions: earlier_saved
      )

    expanded_header = Enum.find(expanded_list.rows, &(&1.title == "Earlier"))
    assert band(expanded_header.flags, StructuredList.row_expanded()) != 0
    assert Enum.any?(expanded_list.rows, &(&1.title == "Older session 1"))

    # Shrinking Earlier from 6 to 5 items (crossing the auto-collapse threshold)
    # must preserve the user's explicit :expanded override instead of flipping it.
    five_earlier = Enum.take(earlier_saved, 5)

    shrunk_list =
      SessionsSidebarBuilder.build_for_editor(expanded_state, true,
        now: now,
        saved_sessions: five_earlier
      )

    shrunk_header = Enum.find(shrunk_list.rows, &(&1.title == "Earlier"))
    assert shrunk_header.meta == "5"
    assert band(shrunk_header.flags, StructuredList.row_expanded()) != 0
    assert Enum.any?(shrunk_list.rows, &(&1.title == "Older session 1"))
  end

  test "older-only project with auto-collapsed Earlier keeps disclosure header instead of empty state",
       ctx do
    now = System.os_time(:millisecond)

    earlier_saved =
      for i <- 1..6 do
        %{
          id: "only-earlier-#{i}",
          title: "Older session #{i}",
          last_message_at: now - (200_000 + i * 1_000) * 1_000,
          model_name: "claude-opus-4-6",
          turn_count: i,
          archived?: false
        }
      end

    state =
      SessionsSidebarWorkflow.open(editor_state(ctx),
        now: now,
        saved_sessions: earlier_saved
      )

    list =
      SessionsSidebarBuilder.build_for_editor(state, true,
        now: now,
        saved_sessions: earlier_saved
      )

    assert list.empty == nil
    earlier_header = Enum.find(list.rows, &(&1.title == "Earlier"))
    assert earlier_header != nil
    assert earlier_header.meta == "6"
    assert band(earlier_header.flags, StructuredList.row_expandable()) != 0
    assert band(earlier_header.flags, StructuredList.row_expanded()) == 0
    refute Enum.any?(list.rows, &String.starts_with?(&1.title, "Older session "))

    expanded_state =
      SessionsSidebarWorkflow.handle_surface_action(
        state,
        list.offer,
        "toggle",
        earlier_header.id,
        now: now,
        saved_sessions: earlier_saved
      )

    expanded_list =
      SessionsSidebarBuilder.build_for_editor(expanded_state, true,
        now: now,
        saved_sessions: earlier_saved
      )

    assert expanded_list.empty == nil
    expanded_header = Enum.find(expanded_list.rows, &(&1.title == "Earlier"))
    assert band(expanded_header.flags, StructuredList.row_expanded()) != 0
    assert Enum.any?(expanded_list.rows, &(&1.title == "Older session 1"))
  end

  @tag rendering: :enabled
  test "surface_action and surface_action_payload reject stale offers and filter/scope when current",
       ctx do
    _ = StoryboardSession.press(session(ctx), "SPC a l")
    await_sessions_ack(ctx)
    list = sessions_model(ctx)
    assert list.offer > 0

    # Stale offer is ignored.
    send_gui_action_sync(ctx, {:surface_action, 7, list.offer + 99, "toggle_projects", 0})
    assert SessionsSidebarWorkflow.state(editor_state(ctx)).project_scope == :current

    # Matching offer toggles All projects.
    send_gui_action_sync(ctx, {:surface_action, 7, list.offer, "toggle_projects", 0})
    assert SessionsSidebarWorkflow.state(editor_state(ctx)).project_scope == :all

    # Open the native query field before sending its text input.
    await_sessions_ack(ctx)
    list2 = sessions_model(ctx)
    send_gui_action_sync(ctx, {:surface_action, 7, list2.offer, "toggle_filter", 0})
    await_sessions_ack(ctx)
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

    # Act Menu uses :neutral role (no coloured outer left edge) and includes destructive Delete….
    state =
      SessionsSidebarWorkflow.open_act_menu(state, "session:dfiles-1",
        now: now,
        saved_sessions: saved
      )

    %TraditionalState{act_menu: menu} = Runtime.state(state.shell_runtime)
    assert menu.role == :neutral
    assert Enum.any?(menu.rows, fn {row, _action} -> row.label == "Rename" end)
    assert Enum.any?(menu.rows, fn {row, _action} -> row.label == "Archive" end)

    delete_row =
      Enum.find_value(menu.rows, fn {row, action} ->
        if row.label == "Delete…", do: {row, action}
      end)

    assert {row, {:sessions_sidebar, :delete}} = delete_row
    assert row.destructive? == true
    assert row.detail == "Removes saved transcript"
  end

  @tag :state_only
  test "approve_once and deny_once resolve shortcut keys through Offer.decision_for_key" do
    test_pid = self()
    now = System.os_time(:millisecond)

    start_stub = fn ->
      spawn_link(fn ->
        receive do
          {:"$gen_call", from, {:respond_to_approval, target, decision}} ->
            send(test_pid, {:approval_decision, target, decision})
            GenServer.reply(from, :ok)
        end
      end)
    end

    p_allow = start_stub.()
    p_deny = start_stub.()
    approval_allow = fake_approval(p_allow, "mix test --only allow")
    approval_deny = fake_approval(p_deny, "mix test --only deny")
    expected_allow = Offer.decision_for_key(approval_allow.approval.offer, "y")
    expected_deny = Offer.decision_for_key(approval_deny.approval.offer, "n")

    state =
      put_fake_entry(sidebar_state(), p_allow, %Entry{
        pid: p_allow,
        seq: 1,
        task_id: "t-allow",
        title: "Allow me",
        started_at: now - 2_000,
        changed_at: now - 1_000,
        status: :tool_executing,
        approval: approval_allow
      })

    state =
      put_fake_entry(state, p_deny, %Entry{
        pid: p_deny,
        seq: 2,
        task_id: "t-deny",
        title: "Deny me",
        started_at: now - 4_000,
        changed_at: now - 3_000,
        status: :tool_executing,
        approval: approval_deny
      })

    state = SessionsSidebarWorkflow.open(state, now: now, saved_sessions: [])
    list = SessionsSidebarBuilder.build_for_editor(state, true, now: now, saved_sessions: [])
    allow_row = Enum.find(list.rows, &(&1.title == "Allow me"))
    deny_row = Enum.find(list.rows, &(&1.title == "Deny me"))

    advice = __MODULE__.ApprovalKeyAdvice
    start_supervised!({Minga.Config.Advice, name: advice})
    state = %{state | interaction: %{state.interaction | advice_table: advice}}

    assert :ok =
             Minga.Config.Advice.register(
               advice,
               :before,
               {:sidebar, "sessions", "approve_once"},
               fn current ->
                 shell = Runtime.state(current.shell_runtime)

                 selected =
                   current
                   |> SessionsSidebarWorkflow.state()
                   |> SessionsSidebar.select("session:t-deny")

                 shell = TraditionalState.put_sessions_sidebar(shell, selected)

                 %{
                   current
                   | shell_runtime:
                       Runtime.install_traditional_state(current.shell_runtime, shell)
                 }
               end
             )

    changed = SessionsSidebarWorkflow.run(state, :sessions_approve, now: now, saved_sessions: [])
    assert SessionsSidebarWorkflow.state(changed).selected_key == "session:t-deny"
    refute_received {:approval_decision, _target, _decision}
    Minga.Config.Advice.reset(advice)

    _ =
      SessionsSidebarWorkflow.handle_surface_action(
        state,
        list.offer,
        "approve_once",
        allow_row.id,
        now: now,
        saved_sessions: []
      )

    allow_target = approval_allow.approval.target
    assert_receive {:approval_decision, ^allow_target, ^expected_allow}

    _ =
      SessionsSidebarWorkflow.handle_surface_action(
        state,
        list.offer,
        "deny_once",
        deny_row.id,
        now: now,
        saved_sessions: []
      )

    deny_target = approval_deny.approval.target
    assert_receive {:approval_decision, ^deny_target, ^expected_deny}
  end

  @tag :tmp_dir
  test "saved-only session loads and opens through handle_surface_action without saved_sessions opt",
       %{tmp_dir: dir} = ctx do
    now = System.os_time(:millisecond)

    assert :ok =
             MingaAgent.SessionStore.save(
               %{
                 id: "saved-click-1",
                 timestamp: "2026-11-01T12:00:00Z",
                 model_name: "test-model",
                 messages: [{:user, "Saved sidebar session"}],
                 usage: MingaAgent.TurnUsage.new(),
                 continuation: MingaAgent.Session.Continuation.new()
               },
               dir
             )

    state = SessionsSidebarWorkflow.open(editor_state(ctx), now: now, config_dir: dir)
    list = SessionsSidebarBuilder.build_for_editor(state, true, now: now, config_dir: dir)
    saved_row = Enum.find(list.rows, &(&1.title == "Saved sidebar session"))
    assert saved_row != nil

    next =
      SessionsSidebarWorkflow.handle_surface_action(
        state,
        list.offer,
        "visit",
        saved_row.id,
        now: now,
        config_dir: dir
      )

    assert SessionsSidebarWorkflow.state(next).selected_key == "session:saved-click-1"
    # Single-click visit previews without stealing sidebar focus.
    assert SessionsSidebarWorkflow.focused?(next)

    opened = SessionsSidebarWorkflow.run(next, :sessions_open, now: now, config_dir: dir)
    refute SessionsSidebarWorkflow.focused?(opened)
  end

  @tag rendering: :enabled
  @tag agent_provider_module: Minga.Test.SessionMockProvider
  test "visiting Yesterday and Earlier preserves age until their restored transcripts change",
       ctx do
    now = DateTime.utc_now()
    old = fn hours -> now |> DateTime.add(-hours, :hour) |> DateTime.to_iso8601() end

    fixtures = [
      {"Earlier", "3d", "Read the earlier transcript",
       %{timestamp: old.(168), last_message_at: old.(84)}},
      {"Yesterday", "1d", "Read yesterday's transcript", %{timestamp: old.(36)}}
    ]

    sessions =
      Enum.map(fixtures, fn {section, age, title, timestamps} ->
        id = "sidebar-recency-#{System.unique_integer([:positive])}"

        on_exit(fn ->
          _ = SessionManager.stop_session(SessionManager, id)
          SessionManager.await_stopped(SessionManager, id)
          _ = SessionStore.delete(id)
        end)

        assert :ok =
                 SessionStore.save(
                   Map.merge(timestamps, %{
                     id: id,
                     model_name: "test:test-model",
                     messages: [{:user, title}],
                     usage: MingaAgent.TurnUsage.new(),
                     continuation: MingaAgent.Session.Continuation.new()
                   })
                 )

        {id, section, age, title}
      end)

    StoryboardSession.press(session(ctx), "SPC a l")

    [{earlier, earlier_title}, {yesterday, yesterday_title}] =
      Enum.map(sessions, fn {id, section, age, title} ->
        await_sessions_ack(ctx)
        list = sessions_model(ctx)
        assert {^section, %{id: row_id, meta: ^age}} = sidebar_row(list, title)

        send_gui_action_sync(ctx, {:surface_action, 7, list.offer, "visit", row_id})

        restored =
          wait_until(ctx, fn state ->
            case Conversations.fetch(state, id) do
              {:ok, %{session: session}} when is_pid(session) ->
                not MingaEditor.Agent.Arrival.pending?(state, session)

              _unattached ->
                false
            end
          end)

        assert {:ok, %{session: session}} = Conversations.fetch(restored, id)
        assert Session.messages(session) == [{:user, title}]

        list = sessions_model(ctx)
        assert {^section, %{id: current_id, meta: ^age}} = sidebar_row(list, title)
        assert list.current_id == current_id

        {session, title}
      end)

    # A background transcript can change while the task remains idle. Its new
    # section changes the offered row IDs even though no attention state changed.
    prior_offer = sessions_model(ctx).offer
    :ok = Session.add_system_message(earlier, "New note in the earlier conversation")

    wait_until(ctx, fn state -> SessionsSidebarWorkflow.state(state).offer > prior_offer end)
    list = sessions_model(ctx)
    assert {"Today", %{meta: "now"}} = sidebar_row(list, earlier_title)
    assert {"Yesterday", %{meta: "1d"}} = sidebar_row(list, yesterday_title)

    prompt = "A new user message for yesterday's conversation"
    assert :ok = Session.send_prompt(yesterday, prompt)

    wait_until(ctx, fn state ->
      list = SessionsSidebarBuilder.build_for_editor(state, true)
      match?({"Today", %{meta: "now"}}, sidebar_row(list, yesterday_title))
    end)

    assert {:user, prompt} in Session.messages(yesterday)
  end

  @tag :tmp_dir
  test "cross-project peek keeps project root unchanged and banner switch_project activates the target project",
       %{tmp_dir: dir} = ctx do
    now = System.os_time(:millisecond)
    other_project = Path.join(dir, "dfiles")
    File.mkdir_p!(other_project)
    {:ok, canonical_other} = Minga.Project.Root.directory(other_project)

    saved = [
      %{
        id: "dfiles-switch-1",
        title: "Switch project session",
        project_path: canonical_other.path,
        archived?: false,
        model_name: "GPT-5.6",
        last_message_at: now - 120_000
      }
    ]

    state = editor_state(ctx)
    ft = %{state.workspace.file_tree | project_root: Path.join(dir, "minga")}
    File.mkdir_p!(ft.project_root)
    state = %{state | workspace: %{state.workspace | file_tree: ft}}
    original_root = state.workspace.file_tree.project_root

    state = SessionsSidebarWorkflow.open(state, now: now, saved_sessions: saved)

    state =
      SessionsSidebarWorkflow.run(state, :sessions_toggle_projects,
        now: now,
        saved_sessions: saved
      )

    list = SessionsSidebarBuilder.build_for_editor(state, true, now: now, saved_sessions: saved)
    target_row = Enum.find(list.rows, &(&1.title == "Switch project session"))

    peeked =
      SessionsSidebarWorkflow.handle_surface_action(
        state,
        list.offer,
        "visit",
        target_row.id,
        now: now,
        saved_sessions: saved
      )

    assert SessionsSidebarWorkflow.state(peeked).peeking_key == "session:dfiles-switch-1"
    assert peeked.workspace.file_tree.project_root == original_root

    # :sessions_peek keeps focus on the Sessions sidebar; :sessions_open releases focus to read-only Chat.
    peeked_via_key =
      SessionsSidebarWorkflow.run(state, :sessions_peek,
        now: now,
        saved_sessions: saved,
        now_ms: 10_000
      )

    if SessionsSidebarWorkflow.state(peeked_via_key).selected_key == "session:dfiles-switch-1" do
      assert SessionsSidebarWorkflow.focused?(peeked_via_key)
    end

    selected_cross =
      SessionsSidebarWorkflow.handle_surface_action(
        state,
        list.offer,
        "visit",
        target_row.id,
        now: now,
        saved_sessions: saved
      )

    assert SessionsSidebarWorkflow.focused?(selected_cross)

    opened_cross =
      SessionsSidebarWorkflow.run(selected_cross, :sessions_open,
        now: now,
        saved_sessions: saved,
        now_ms: 10_000
      )

    refute SessionsSidebarWorkflow.focused?(opened_cross)
    assert SessionsSidebarWorkflow.state(opened_cross).peeking_key == "session:dfiles-switch-1"

    # Banner click sends row_id: 0 with action_id: "switch_project".
    switched =
      SessionsSidebarWorkflow.handle_surface_action(
        peeked,
        list.offer,
        "switch_project",
        0,
        now: now,
        saved_sessions: saved
      )

    assert SessionsSidebarWorkflow.state(switched).peeking_key == nil
    assert switched.workspace.file_tree.project_root == canonical_other.path
    refute SessionsSidebarWorkflow.focused?(switched)
  end

  @tag :state_only
  test "building Sessions projects JobRecord children under a running task" do
    now = System.os_time(:millisecond)
    started_at = DateTime.from_unix!(now - 1_000, :millisecond)
    p_parent = spawn(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> Process.exit(p_parent, :kill) end)

    job = %MingaAgent.Session.JobLedger.Record{
      id: "job-1",
      epoch: 1,
      command: "mix test --watch",
      cwd: "/tmp",
      background?: true,
      timeout_secs: :infinity,
      started_at: started_at,
      status: :running
    }

    state =
      put_fake_entry(sidebar_state(), p_parent, %Entry{
        pid: p_parent,
        seq: 1,
        task_id: "t-with-job",
        title: "Task with shell job",
        started_at: now - 5_000,
        changed_at: now - 1_000,
        status: :thinking,
        jobs: [job]
      })

    state = SessionsSidebarWorkflow.open(state, now: now, saved_sessions: [])
    list = SessionsSidebarBuilder.build_for_editor(state, true, now: now, saved_sessions: [])
    assert [parent_row, job_row] = list.rows
    assert parent_row.title == "Task with shell job"
    assert job_row.title == "mix test --watch"
    assert job_row.parent_id == parent_row.id
    assert job_row.subtitle == "Job · job-1"
    assert Enum.map(job_row.actions, & &1.action_id) == ["stop_job"]
  end

  @tag :state_only
  test "notification and exact approval links reach the selected sidebar through action advice" do
    alias Minga.Config.Advice
    alias MingaEditor.Handlers.GuiActionHandler
    alias MingaEditor.Shell.Traditional.TasksDrawerWorkflow

    advice_table = __MODULE__.SidebarAdviceFixture
    start_supervised!({Advice, name: advice_table})

    state = sidebar_state()
    state = %{state | interaction: %{state.interaction | advice_table: advice_table}}
    table = Sidebar.table_for(state)
    parent = self()
    pid = spawn(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> Process.exit(pid, :kill) end)
    approval = fake_approval(pid, "mix test")
    alert = <<42::128>>
    now = System.os_time(:millisecond)

    task = %Entry{
      pid: pid,
      seq: 1,
      task_id: "needs-review",
      title: "Needs review",
      started_at: now,
      changed_at: now,
      status: :tool_executing,
      approval: approval,
      alert: {:posted, alert}
    }

    stock =
      state
      |> put_fake_entry(pid, task)
      |> SessionsSidebarWorkflow.open(now: now, saved_sessions: [])

    stock_list =
      SessionsSidebarBuilder.build_for_editor(stock, true, now: now, saved_sessions: [])

    stock_row = Enum.find(stock_list.rows, &(&1.title == task.title))

    for action <- ["reveal", "view_diff"] do
      assert :ok =
               Advice.register(advice_table, :around, {:sidebar, "sessions", action}, fn next,
                                                                                         editor,
                                                                                         context ->
                 send(parent, {:advised, action, context.item_id})
                 next.(editor)
               end)
    end

    publish = fn editor ->
      pending = MingaEditor.Agent.Tasks.approval(editor.agent_connection.tasks, pid)

      :ok =
        Sidebar.publish_snapshot(table, :config, "project_sessions", %{
          rows: [
            %{
              id: "session:needs-review",
              text: task.title,
              actions: [
                %{
                  label: "Review",
                  action_id: "view_diff",
                  value: Integer.to_string(pending.offer)
                }
              ]
            }
          ]
        })

      editor
    end

    assert :ok =
             Sidebar.register(table, :config, %{
               id: "project_sessions",
               display_name: "Project Sessions",
               action_handler: fn
                 editor, "reveal", %{item_id: "session:needs-review", origin: :notification} ->
                   :ok = Sidebar.focus(table, :config, "project_sessions")
                   publish.(editor)

                 editor, "refresh", _context ->
                   publish.(editor)

                 editor, "view_diff", %{item_id: "session:needs-review", control_value: value} ->
                   TasksDrawerWorkflow.open_approval_diff(editor, pid, String.to_integer(value))

                 _editor, _action, _context ->
                   :unhandled
               end
             })

    assert :ok = Sidebar.replace(table, "sessions", "project_sessions")

    replacement =
      stock
      |> GuiActionHandler.dispatch({:agent_notification_open, alert})
      |> display_extension_sidebar()

    assert_received {:advised, "reveal", "session:needs-review"}
    assert {%{id: "project_sessions", offer: offer}, _} = View.frame(replacement)
    refute SessionsSidebarWorkflow.state(replacement).visible?

    assert GuiActionHandler.dispatch(
             replacement,
             {:surface_action, 7, stock_list.offer, "view_diff", stock_row.id}
           ) ==
             replacement

    refute_received {:advised, "view_diff", _item}

    shown = GuiActionHandler.dispatch(replacement, {:surface_action, 7, offer, "view_diff", 1})
    assert_received {:advised, "view_diff", "session:needs-review"}
    assert {:diff, _row, exact_offer} = Runtime.state(shown.shell_runtime).drawers.view
    assert exact_offer == approval.offer

    changed =
      put_fake_entry(replacement, pid, %{task | approval: fake_approval(pid, "mix format")})

    assert GuiActionHandler.dispatch(changed, {:surface_action, 7, offer, "view_diff", 1}) ==
             changed

    assert_received {:advised, "view_diff", "session:needs-review"}

    refreshed =
      changed
      |> SessionsSidebarWorkflow.on_tasks_changed(replacement.agent_connection.tasks)
      |> display_extension_sidebar()

    assert {%{offer: refreshed_offer}, _} = View.frame(refreshed)
    assert refreshed_offer != offer

    assert GuiActionHandler.dispatch(refreshed, {:surface_action, 7, offer, "view_diff", 1}) ==
             refreshed

    refute_received {:advised, "view_diff", _item}

    current =
      GuiActionHandler.dispatch(refreshed, {:surface_action, 7, refreshed_offer, "view_diff", 1})

    assert {:diff, _row, new_offer} = Runtime.state(current.shell_runtime).drawers.view
    assert new_offer == changed.agent_connection.tasks.entries[pid].approval.offer

    assert :ok = Sidebar.unregister_source(table, :config)
    stock = GuiActionHandler.dispatch(replacement, {:agent_notification_open, alert})
    assert SessionsSidebarWorkflow.focused?(stock)
    assert SessionsSidebarWorkflow.state(stock).selected_key == "session:needs-review"
  end

  @tag :state_only
  test "stale approval row click after reorder is rejected and view_diff opens the exact approval diff preview" do
    test_pid = self()
    now = System.os_time(:millisecond)

    start_stub = fn ->
      spawn_link(fn ->
        receive do
          {:"$gen_call", from, {:respond_to_approval, target, decision}} ->
            send(test_pid, {:approval_decision, target, decision})
            GenServer.reply(from, :ok)
        end
      end)
    end

    p_first = start_stub.()
    p_second = start_stub.()
    approval_first = fake_approval(p_first, "mix test --only first")
    approval_second = fake_approval(p_second, "mix test --only second")

    state =
      put_fake_entry(sidebar_state(), p_first, %Entry{
        pid: p_first,
        seq: 1,
        task_id: "t-first",
        title: "First approval",
        started_at: now - 4_000,
        changed_at: now - 2_000,
        status: :tool_executing,
        approval: approval_first
      })

    state = SessionsSidebarWorkflow.open(state, now: now, saved_sessions: [])
    list = SessionsSidebarBuilder.build_for_editor(state, true, now: now, saved_sessions: [])
    first_row = Enum.find(list.rows, &(&1.title == "First approval"))

    # view_diff opens the Tasks drawer directly on {:diff, row, approval_offer} for that exact approval.
    diff_state =
      SessionsSidebarWorkflow.handle_surface_action(
        state,
        list.offer,
        "view_diff",
        first_row.id,
        now: now,
        saved_sessions: []
      )

    %TraditionalState{drawers: drawers} = Runtime.state(diff_state.shell_runtime)
    assert {:diff, _row, offer} = drawers.view
    assert offer == approval_first.offer

    # Production FrameIntent carries the visible approval diff preview slice for lazy Renderer projection.
    frame = MingaEditor.RenderPipeline.FrameIntent.from_editor_state(diff_state)

    drawer =
      MingaEditor.RenderModel.UI.TasksDrawerBuilder.build_from_slice(
        frame.tasks_drawer_slice,
        frame.second_bucket
      )

    assert drawer.visible?
    assert drawer.view == :diff
    assert drawer.key_offer == approval_first.offer

    # Reorder a newer Needs you row ahead of First approval without refreshing the offered snapshot.
    state =
      put_fake_entry(state, p_second, %Entry{
        pid: p_second,
        seq: 2,
        task_id: "t-second",
        title: "Second approval",
        started_at: now - 1_000,
        changed_at: now,
        status: :tool_executing,
        approval: approval_second
      })

    _ =
      SessionsSidebarWorkflow.handle_surface_action(
        state,
        list.offer,
        "approve_once",
        first_row.id,
        now: now,
        saved_sessions: []
      )

    refute_received {:approval_decision, _, _}
  end

  @tag :tmp_dir
  test "saved transcript with working_folder groups cross-project, peeks, switches writable, toggles, renames, and archives",
       %{tmp_dir: dir} = ctx do
    now = System.os_time(:millisecond)
    current_project = Path.join(dir, "minga")
    other_project = Path.join(dir, "dfiles")
    File.mkdir_p!(current_project)
    File.mkdir_p!(other_project)
    {:ok, canonical_other} = Minga.Project.Root.directory(other_project)

    assert :ok =
             MingaAgent.SessionStore.save(
               %{
                 id: "saved-other-proj",
                 timestamp: "2026-11-01T12:00:00Z",
                 model_name: "test-model",
                 working_folder: {:project, canonical_other.path},
                 messages: [{:user, "Cross-project saved prompt"}],
                 usage: MingaAgent.TurnUsage.new(),
                 continuation: MingaAgent.Session.Continuation.new()
               },
               dir
             )

    state = editor_state(ctx)
    ft = %{state.workspace.file_tree | project_root: current_project}
    state = %{state | workspace: %{state.workspace | file_tree: ft}}

    state = SessionsSidebarWorkflow.open(state, now: now, config_dir: dir)

    state =
      SessionsSidebarWorkflow.run(state, :sessions_toggle_projects,
        now: now,
        config_dir: dir
      )

    list = SessionsSidebarBuilder.build_for_editor(state, true, now: now, config_dir: dir)
    other_header = Enum.find(list.rows, &(&1.title == "dfiles"))
    assert other_header != nil

    # Shared "toggle" action collapses and expands the project group header.
    collapsed =
      SessionsSidebarWorkflow.handle_surface_action(
        state,
        list.offer,
        "toggle",
        other_header.id,
        now: now,
        config_dir: dir
      )

    assert MapSet.member?(
             SessionsSidebarWorkflow.state(collapsed).collapsed_projects,
             "project:dfiles"
           )

    expanded =
      SessionsSidebarWorkflow.handle_surface_action(
        collapsed,
        SessionsSidebarWorkflow.state(collapsed).offer,
        "toggle",
        other_header.id,
        now: now,
        config_dir: dir
      )

    refute MapSet.member?(
             SessionsSidebarWorkflow.state(expanded).collapsed_projects,
             "project:dfiles"
           )

    # Peek cross-project saved transcript, then switch to its project and ensure no stale peek remains.
    exp_list = SessionsSidebarBuilder.build_for_editor(expanded, true, now: now, config_dir: dir)
    saved_row = Enum.find(exp_list.rows, &(&1.title == "Cross-project saved prompt"))
    assert saved_row != nil
    assert saved_row.icon == "lock"

    peeked =
      SessionsSidebarWorkflow.handle_surface_action(
        expanded,
        exp_list.offer,
        "visit",
        saved_row.id,
        now: now,
        config_dir: dir
      )

    assert SessionsSidebarWorkflow.state(peeked).peeking_key == "session:saved-other-proj"
    assert peeked.workspace.file_tree.project_root == current_project

    stale_conv =
      MingaEditor.State.Conversation.new(
        "saved-other-proj",
        MingaEditor.Agent.UIState.new(),
        current_project
      )

    peeked_with_stale =
      %{
        peeked
        | conversations: Map.put(peeked.conversations, "saved-other-proj", stale_conv)
      }

    switched =
      SessionsSidebarWorkflow.handle_surface_action(
        peeked_with_stale,
        exp_list.offer,
        "switch_project",
        0,
        now: now,
        config_dir: dir
      )

    assert SessionsSidebarWorkflow.state(switched).peeking_key == nil
    assert switched.workspace.file_tree.project_root == canonical_other.path

    refute match?(
             %MingaEditor.State.Conversation{project_root: ^current_project},
             Map.get(switched.conversations, "saved-other-proj")
           )

    # Rename opens the shared AgentSessionRename prompt and persists the new name.
    renaming =
      SessionsSidebarWorkflow.run(peeked, :sessions_rename, now: now, config_dir: dir)

    %TraditionalState{
      modal:
        {:prompt,
         %{
           prompt_ui: %{
             handler: MingaEditor.UI.Prompt.AgentSessionRename,
             context: rename_ctx
           }
         }}
    } = Runtime.state(renaming.shell_runtime)

    assert {:saved, "saved-other-proj", ^dir} = rename_ctx

    renamed =
      MingaEditor.UI.Prompt.AgentSessionRename.on_submit(
        "Renamed cross-project",
        renaming,
        rename_ctx
      )

    assert MingaAgent.SessionStore.stored_title("saved-other-proj", dir) ==
             "Renamed cross-project"

    # Archive moves the row out of All into Archived.
    archived_state =
      SessionsSidebarWorkflow.handle_surface_action(
        renamed,
        SessionsSidebarWorkflow.state(renamed).offer,
        "archive",
        saved_row.id,
        now: now,
        config_dir: dir
      )

    archived_list =
      SessionsSidebarBuilder.build_for_editor(archived_state, true, now: now, config_dir: dir)

    refute Enum.any?(archived_list.rows, &(&1.title == "Renamed cross-project"))

    # A live attached entry matching an archived saved record reflects archived?: true.
    p_live = spawn(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> Process.exit(p_live, :kill) end)

    live_archived_state =
      %{
        archived_state
        | agent_connection: %{
            archived_state.agent_connection
            | tasks: %{
                archived_state.agent_connection.tasks
                | entries:
                    Map.put(archived_state.agent_connection.tasks.entries, p_live, %Entry{
                      pid: p_live,
                      seq: 9,
                      task_id: "saved-other-proj",
                      title: "Renamed cross-project",
                      started_at: now - 1_000,
                      changed_at: now - 500,
                      status: :idle
                    })
              }
          }
      }

    live_archived_list =
      SessionsSidebarBuilder.build_for_editor(live_archived_state, true,
        now: now,
        config_dir: dir
      )

    refute Enum.any?(live_archived_list.rows, &(&1.title == "Renamed cross-project"))
  end

  @tag :state_only
  test "Working -> Needs you via TaskWorkflow.observe bumps offer so new approve_once succeeds and stale offer fails" do
    test_pid = self()
    now = System.os_time(:millisecond)

    p_agent =
      spawn_link(fn ->
        receive do
          {:"$gen_call", from, {:respond_to_approval, target, decision}} ->
            send(test_pid, {:approval_decision, target, decision})
            GenServer.reply(from, :ok)
        end
      end)

    state =
      put_fake_entry(sidebar_state(), p_agent, %Entry{
        pid: p_agent,
        seq: 1,
        task_id: "t-transition",
        title: "Transitioning agent",
        started_at: now - 5_000,
        changed_at: now - 1_000,
        status: :thinking
      })

    state0 = SessionsSidebarWorkflow.open(state, now: now, saved_sessions: [])
    list0 = SessionsSidebarBuilder.build_for_editor(state0, true, now: now, saved_sessions: [])
    old_offer = list0.offer
    old_row = Enum.find(list0.rows, &(&1.title == "Transitioning agent"))
    assert old_row.glyph == :working
    refute Enum.any?(old_row.actions, &(&1.action_id == "approve_once"))

    # Transition the live task from Working to Needs you via TaskWorkflow.observe/3.
    n = System.unique_integer([:positive])
    target = Target.new("t-transition", "tc-#{n}", "req-#{n}")
    preview = Preview.new(:command, "mix test --only new", ["mix test --only new"])
    public = Public.new(target, "shell", %{"command" => "mix test --only new"}, preview, %Offer{})

    state1 =
      MingaEditor.Agent.TaskWorkflow.observe(state0, p_agent, {:approval_pending, public})

    list1 = SessionsSidebarBuilder.build_for_editor(state1, true, now: now, saved_sessions: [])
    new_offer = list1.offer
    assert new_offer > old_offer

    new_row = Enum.find(list1.rows, &(&1.title == "Transitioning agent"))
    assert new_row.glyph == :waiting
    assert Enum.any?(new_row.actions, &(&1.action_id == "approve_once"))

    # Clicking with the stale Working offer is rejected.
    _ =
      SessionsSidebarWorkflow.handle_surface_action(
        state1,
        old_offer,
        "approve_once",
        new_row.id,
        now: now,
        saved_sessions: []
      )

    refute_received {:approval_decision, _, _}

    # Clicking with the newly published offer answers the approval.
    _ =
      SessionsSidebarWorkflow.handle_surface_action(
        state1,
        new_offer,
        "approve_once",
        new_row.id,
        now: now,
        saved_sessions: []
      )

    expected_decision = Offer.decision_for_key(public.offer, "y")
    assert_receive {:approval_decision, ^target, ^expected_decision}
  end

  @tag :tmp_dir
  test "saved cross-project peek retains session key and banner after live attach, and reload replaces the stale session pid",
       %{tmp_dir: dir} = ctx do
    now = System.os_time(:millisecond)
    current_project = Path.join(dir, "minga")
    other_project = Path.join(dir, "dfiles")
    File.mkdir_p!(current_project)
    File.mkdir_p!(other_project)
    {:ok, canonical_other} = Minga.Project.Root.directory(other_project)
    id = "saved-live-cross-#{System.unique_integer([:positive])}"

    on_exit(fn ->
      _ = MingaAgent.SessionManager.stop_session(MingaAgent.SessionManager, id)
      MingaAgent.SessionManager.await_stopped(MingaAgent.SessionManager, id)
    end)

    assert :ok =
             MingaAgent.SessionStore.save(
               %{
                 id: id,
                 timestamp: "2026-11-01T12:00:00Z",
                 model_name: "test:test-model",
                 working_folder: {:project, canonical_other.path},
                 messages: [{:user, "Live cross-project peek"}],
                 usage: MingaAgent.TurnUsage.new(),
                 continuation: MingaAgent.Session.Continuation.new()
               },
               dir
             )

    # This test acquires sessions directly below, so its state must not also submit restores to the live editor.
    state = %{editor_state(ctx) | effect_scheduler: nil}
    ft = %{state.workspace.file_tree | project_root: current_project}
    state = %{state | workspace: %{state.workspace | file_tree: ft}}

    state = SessionsSidebarWorkflow.open(state, now: now, config_dir: dir)

    state =
      SessionsSidebarWorkflow.run(state, :sessions_toggle_projects, now: now, config_dir: dir)

    list = SessionsSidebarBuilder.build_for_editor(state, true, now: now, config_dir: dir)
    saved_row = Enum.find(list.rows, &(&1.title == "Live cross-project peek"))
    assert saved_row != nil

    peeked =
      SessionsSidebarWorkflow.handle_surface_action(
        state,
        list.offer,
        "visit",
        saved_row.id,
        now: now,
        config_dir: dir
      )

    assert SessionsSidebarWorkflow.state(peeked).peeking_key == "session:#{id}"

    # Simulate the read-only live session attaching for the same saved session ID.
    p_old = spawn(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> if Process.alive?(p_old), do: Process.exit(p_old, :kill) end)

    live_peeked = %{
      peeked
      | agent_connection: %{
          peeked.agent_connection
          | tasks: %{
              peeked.agent_connection.tasks
              | entries:
                  Map.put(peeked.agent_connection.tasks.entries, p_old, %Entry{
                    pid: p_old,
                    seq: 1,
                    task_id: id,
                    title: "Live cross-project peek",
                    started_at: now - 1_000,
                    changed_at: now - 500,
                    status: :idle
                  })
            }
        }
    }

    idx =
      SessionsSidebarBuilder.index(
        live_peeked,
        SessionsSidebarWorkflow.state(live_peeked),
        now,
        SessionsSidebarBuilder.load_saved_sessions(config_dir: dir)
      )

    assert Map.has_key?(idx.by_key, "session:#{id}")
    refute Map.has_key?(idx.by_key, "live:#{id}")

    live_list =
      SessionsSidebarBuilder.build_for_editor(live_peeked, true, now: now, config_dir: dir)

    assert live_list.banner != nil
    assert live_list.banner.message == "Read-only peek · belongs to dfiles"
    assert live_list.banner.action_id == "switch_project"

    # Verify ConversationRestore.acquire/4 attaches read-only under the old project and,
    # after switch_project, reload_local?: true stops the stale read-only session and
    # reattaches writable under the switched project root.
    build_restore_ctx = fn editor_state ->
      editor_state
      |> MingaEditor.Agent.ConversationRestore.context()
      |> Map.update!(:opts, fn opts ->
        opts
        |> Keyword.put(:session_store_dir, dir)
        |> Keyword.put(:provider, Minga.Test.SessionMockProvider)
      end)
    end

    peek_ctx = build_restore_ctx.(peeked)

    assert {:ok, {peek_conv, {:local, _title}}} =
             MingaEditor.Agent.ConversationRestore.acquire(peek_ctx, {id, nil}, 0, false)

    first_pid = peek_conv.session
    assert is_pid(first_pid)
    assert MingaAgent.WorkingFolder.read_only?(MingaAgent.Session.working_folder(first_pid))
    assert MingaAgent.Session.source_project_root(first_pid) == nil

    switched =
      SessionsSidebarWorkflow.handle_surface_action(
        live_peeked,
        live_list.offer,
        "switch_project",
        0,
        now: now,
        config_dir: dir
      )

    assert switched.workspace.file_tree.project_root == canonical_other.path
    assert SessionsSidebarWorkflow.state(switched).peeking_key == nil

    switched_ctx = build_restore_ctx.(switched)

    assert {:ok, {conv, {:local, _title}}} =
             MingaEditor.Agent.ConversationRestore.acquire(switched_ctx, {id, nil}, 0, true)

    assert is_pid(conv.session)
    assert conv.session != first_pid
    refute Process.alive?(first_pid)
    refute MingaAgent.WorkingFolder.read_only?(MingaAgent.Session.working_folder(conv.session))
    assert MingaAgent.Session.source_project_root(conv.session) == canonical_other.path

    # A second reload when the session is already writable in the target project reuses the live PID.
    writable_pid = conv.session

    assert {:ok, {reused_conv, {:local, _title}}} =
             MingaEditor.Agent.ConversationRestore.acquire(switched_ctx, {id, nil}, 0, true)

    assert reused_conv.session == writable_pid
    assert Process.alive?(writable_pid)
  end

  test "R and Act Menu review target the selected session instead of the currently connected Chat session",
       ctx do
    now = System.os_time(:millisecond)

    start_stub = fn ->
      spawn_link(fn -> Process.sleep(:infinity) end)
    end

    p_a = start_stub.()
    p_b = start_stub.()

    put_fake_entry(ctx, p_a, %Entry{
      pid: p_a,
      seq: 1,
      task_id: "sess-a",
      title: "Session A",
      started_at: now - 10_000,
      changed_at: now - 1_000,
      status: :thinking
    })

    put_fake_entry(ctx, p_b, %Entry{
      pid: p_b,
      seq: 2,
      task_id: "sess-b",
      title: "Session B",
      started_at: now - 20_000,
      changed_at: now - 5_000,
      status: :thinking
    })

    state = editor_state(ctx)
    # Connect Chat to Session A while selecting Session B in the sidebar.
    conv_a = MingaEditor.State.Conversation.new("sess-a", MingaEditor.Agent.UIState.new())
    conv_b = MingaEditor.State.Conversation.new("sess-b", MingaEditor.Agent.UIState.new())

    state =
      %{
        state
        | conversations: %{"sess-a" => conv_a, "sess-b" => conv_b},
          last_conversation: "sess-a"
      }
      |> MingaEditor.State.Conversations.open_in_split("sess-a")
      |> SessionsSidebarWorkflow.open(
        now: now,
        saved_sessions: [],
        selected_key: "session:sess-b"
      )

    # Pressing R switches to Session B (never Session A) and does not review Session A.
    reviewed_key =
      SessionsSidebarWorkflow.run(state, :sessions_review, now: now, saved_sessions: [])

    assert reviewed_key.last_conversation == "sess-b"
    refute SessionsSidebarWorkflow.focused?(reviewed_key)

    # Act Menu :review likewise switches to Session B instead of Session A.
    reviewed_menu =
      SessionsSidebarWorkflow.run_act_menu_action(
        state,
        "session:sess-b",
        %{},
        :review,
        now: now,
        saved_sessions: []
      )

    assert reviewed_menu.last_conversation == "sess-b"
    refute SessionsSidebarWorkflow.focused?(reviewed_menu)
  end

  @tag :state_only
  test "same-state task reorder refreshes the approval offer mapping" do
    test_pid = self()
    now = System.os_time(:millisecond)

    start_stub = fn ->
      spawn_link(fn ->
        receive do
          {:"$gen_call", from, {:respond_to_approval, target, decision}} ->
            send(test_pid, {:approval_decision, target, decision})
            GenServer.reply(from, :ok)
        end
      end)
    end

    p_first = start_stub.()
    p_second = start_stub.()
    approval_first = fake_approval(p_first, "mix test --only first")
    approval_second = fake_approval(p_second, "mix test --only second")

    state =
      put_fake_entry(sidebar_state(), p_first, %Entry{
        pid: p_first,
        seq: 1,
        task_id: "t-order-1",
        title: "Order first",
        started_at: now - 10_000,
        changed_at: now - 2_000,
        status: :tool_executing,
        approval: approval_first
      })

    state =
      put_fake_entry(state, p_second, %Entry{
        pid: p_second,
        seq: 2,
        task_id: "t-order-2",
        title: "Order second",
        started_at: now - 10_000,
        changed_at: now - 5_000,
        status: :tool_executing,
        approval: approval_second
      })

    state0 = SessionsSidebarWorkflow.open(state, now: now, saved_sessions: [])
    list0 = SessionsSidebarBuilder.build_for_editor(state0, true, now: now, saved_sessions: [])
    assert Enum.map(list0.rows, & &1.title) == ["Order first", "Order second"]
    old_offer = list0.offer

    # Update p_second with a newer changed_at (same :needs_you state & same approval offer)
    # so the two rows swap order.
    state1 =
      update_in(state0.agent_connection.tasks.entries[p_second], fn entry ->
        %{entry | changed_at: now}
      end)

    state1 =
      SessionsSidebarWorkflow.on_tasks_changed(state1, state0.agent_connection.tasks,
        now: now,
        saved_sessions: []
      )

    list1 = SessionsSidebarBuilder.build_for_editor(state1, true, now: now, saved_sessions: [])
    assert Enum.map(list1.rows, & &1.title) == ["Order second", "Order first"]
    assert list1.offer > old_offer

    # Stale offer click on row 1 is rejected.
    _ =
      SessionsSidebarWorkflow.handle_surface_action(
        state1,
        old_offer,
        "approve_once",
        1,
        now: now,
        saved_sessions: []
      )

    refute_received {:approval_decision, _, _}

    # New offer click on row 1 targets Order second (the newly first row).
    _ =
      SessionsSidebarWorkflow.handle_surface_action(
        state1,
        list1.offer,
        "approve_once",
        1,
        now: now,
        saved_sessions: []
      )

    expected_target = approval_second.approval.target
    expected_decision = Offer.decision_for_key(approval_second.approval.offer, "y")
    assert_receive {:approval_decision, ^expected_target, ^expected_decision}
  end

  @tag :state_only
  test "pressing / opens filter editing, disables row shortcuts during typing, commits on Enter, and clears on Esc" do
    test_pid = self()
    now = System.os_time(:millisecond)

    p_needs =
      spawn_link(fn ->
        receive do
          {:"$gen_call", from, {:respond_to_approval, target, decision}} ->
            send(test_pid, {:approval_decision, target, decision})
            GenServer.reply(from, :ok)
        end
      end)

    state =
      put_fake_entry(sidebar_state(), p_needs, %Entry{
        pid: p_needs,
        seq: 1,
        task_id: "t-filter-needs",
        title: "Picker filter target",
        started_at: now - 5_000,
        changed_at: now - 1_000,
        status: :tool_executing,
        approval: fake_approval(p_needs, "mix test --only filter")
      })

    state0 = SessionsSidebarWorkflow.open(state, now: now, saved_sessions: [])

    # Press `/` via Input.SessionsSidebar to open filter editing.
    {:handled, filtering} = MingaEditor.Input.SessionsSidebar.handle_key(state0, ?/, 0)
    assert SessionsSidebarWorkflow.filter_open?(filtering)

    filtering_list =
      SessionsSidebarBuilder.build_for_editor(filtering, true, now: now, saved_sessions: [])

    query_ctrl = Enum.find(filtering_list.controls, &(&1.action_id == "set_query"))
    assert band(query_ctrl.flags, StructuredList.control_active()) != 0

    # Typing characters that match row shortcuts (y, n, q) appends to the query instead of firing them.
    typed =
      "ynqpicker"
      |> String.to_charlist()
      |> Enum.reduce(filtering, fn cp, acc ->
        {:handled, next} = MingaEditor.Input.SessionsSidebar.handle_key(acc, cp, 0)
        next
      end)

    {:handled, backspaced} = MingaEditor.Input.SessionsSidebar.handle_key(typed, 127, 0)
    refute_received {:approval_decision, _, _}
    assert SessionsSidebarWorkflow.focused?(backspaced)
    assert SessionsSidebarWorkflow.filter_open?(backspaced)
    assert SessionsSidebarWorkflow.state(backspaced).query == "ynqpicke"

    # Pressing Enter exits filter editing while retaining the query and clearing set_query active flag.
    {:handled, committed} = MingaEditor.Input.SessionsSidebar.handle_key(backspaced, 13, 0)
    refute SessionsSidebarWorkflow.filter_open?(committed)
    assert SessionsSidebarWorkflow.state(committed).query == "ynqpicke"

    committed_list =
      SessionsSidebarBuilder.build_for_editor(committed, true, now: now, saved_sessions: [])

    committed_ctrl = Enum.find(committed_list.controls, &(&1.action_id == "set_query"))
    assert band(committed_ctrl.flags, StructuredList.control_active()) == 0
    assert committed_ctrl.value == "ynqpicke"

    # Pressing Esc clears the retained filter query without closing the sidebar.
    {:handled, cleared} = MingaEditor.Input.SessionsSidebar.handle_key(committed, 27, 0)
    assert SessionsSidebarWorkflow.state(cleared).query == ""
    assert SessionsSidebarWorkflow.focused?(cleared)
  end

  @tag :state_only
  test "finish_filter and clear_filter surface actions and release/1 exit text-entry mode so the next key routes normally" do
    test_pid = self()
    now = System.os_time(:millisecond)

    p_needs =
      spawn_link(fn ->
        receive do
          {:"$gen_call", from, {:respond_to_approval, target, decision}} ->
            send(test_pid, {:approval_decision, target, decision})
            GenServer.reply(from, :ok)
        end
      end)

    approval = fake_approval(p_needs, "mix test --only surface-exit")

    state =
      put_fake_entry(sidebar_state(), p_needs, %Entry{
        pid: p_needs,
        seq: 1,
        task_id: "t-filter-exit",
        title: "Filter exit target",
        started_at: now - 5_000,
        changed_at: now - 1_000,
        status: :tool_executing,
        approval: approval
      })

    state0 = SessionsSidebarWorkflow.open(state, now: now, saved_sessions: [])
    {:handled, filtering} = MingaEditor.Input.SessionsSidebar.handle_key(state0, ?/, 0)
    {:handled, typed} = MingaEditor.Input.SessionsSidebar.handle_key(filtering, ?f, 0)
    assert SessionsSidebarWorkflow.filter_open?(typed)
    assert SessionsSidebarWorkflow.state(typed).query == "f"

    list = SessionsSidebarBuilder.build_for_editor(typed, true, now: now, saved_sessions: [])

    # Native Enter / blur emits finish_filter: exits filter editing and keeps the query.
    finished =
      SessionsSidebarWorkflow.handle_surface_action(
        typed,
        list.offer,
        "finish_filter",
        0,
        now: now,
        saved_sessions: []
      )

    refute SessionsSidebarWorkflow.filter_open?(finished)
    assert SessionsSidebarWorkflow.state(finished).query == "f"
    assert SessionsSidebarWorkflow.focused?(finished)

    {:handled, _approved} = MingaEditor.Input.SessionsSidebar.handle_key(finished, ?y, 0)
    expected_target = approval.approval.target
    expected_decision = Offer.decision_for_key(approval.approval.offer, "y")
    assert_receive {:approval_decision, ^expected_target, ^expected_decision}

    # Native Escape emits clear_filter: exits filter editing and clears query.
    {:handled, filtering2} = MingaEditor.Input.SessionsSidebar.handle_key(finished, ?/, 0)

    list2 =
      SessionsSidebarBuilder.build_for_editor(filtering2, true, now: now, saved_sessions: [])

    cleared =
      SessionsSidebarWorkflow.handle_surface_action(
        filtering2,
        list2.offer,
        "clear_filter",
        0,
        now: now,
        saved_sessions: []
      )

    refute SessionsSidebarWorkflow.filter_open?(cleared)
    assert SessionsSidebarWorkflow.state(cleared).query == ""

    # release/1 also exits filter editing while retaining query.
    {:handled, filtering3} = MingaEditor.Input.SessionsSidebar.handle_key(cleared, ?/, 0)
    {:handled, typed3} = MingaEditor.Input.SessionsSidebar.handle_key(filtering3, ?z, 0)
    released = SessionsSidebarWorkflow.release(typed3)
    refute SessionsSidebarWorkflow.focused?(released)
    refute SessionsSidebarWorkflow.filter_open?(released)
    assert SessionsSidebarWorkflow.state(released).query == "z"
  end

  @tag :tmp_dir
  test "Review changes on a saved session waits for async attachment and opens Review on that session's edits",
       %{tmp_dir: dir} = ctx do
    now = System.os_time(:millisecond)
    id = "saved-review-async-1"
    project_root = Path.join(dir, "project")
    File.mkdir_p!(project_root)
    edited_path = Path.join(project_root, "review_target.ex")
    File.write!(edited_path, "before\n")

    events = :"sessions_sidebar_review_events_#{System.unique_integer([:positive])}"
    start_supervised!({Minga.Events, name: events})

    {:ok, buffer} =
      Minga.Buffer.Process.start_link(
        file_path: edited_path,
        project_root: project_root,
        events_registry: events
      )

    on_exit(fn -> if Process.alive?(buffer), do: Process.exit(buffer, :normal) end)

    assert {:ok, _} =
             Minga.Buffer.replace_content_if_version(
               buffer,
               Minga.Buffer.version(buffer),
               "after\n",
               {:minga, id, "step-1"}
             )

    tasks_sup = start_supervised!({Task.Supervisor, []})
    scheduler = start_supervised!({MingaEditor.EffectScheduler, task_supervisor: tasks_sup})
    assert :ok = MingaEditor.EffectScheduler.attach(scheduler, self())

    base = editor_state(ctx)
    ft = %{base.workspace.file_tree | project_root: project_root}

    buffers =
      MingaEditor.State.Buffers.add_background(
        %MingaEditor.State.Buffers{active: buffer, list: [buffer], active_index: 0},
        buffer
      )

    windows =
      MingaEditor.State.Windows.new(
        base.workspace.windows.tree,
        1,
        2,
        %{1 => MingaEditor.Window.new(1, buffer, 24, 80)}
      )

    saved_entry = %{
      id: id,
      title: "Saved review target",
      timestamp: "2026-11-01T12:00:00Z",
      model_name: "test:test-model",
      working_folder: {:project, project_root},
      project: Path.basename(project_root),
      project_path: project_root,
      archived?: false
    }

    state0 =
      %{
        base
        | effect_scheduler: scheduler,
          extension_surfaces:
            MingaEditor.State.ExtensionSurfaces.install_events_registry(
              base.extension_surfaces,
              events
            ),
          workspace:
            base.workspace
            |> MingaEditor.Session.State.set_buffers(buffers)
            |> MingaEditor.Session.State.set_windows(windows)
            |> Map.put(:file_tree, ft)
      }
      |> SessionsSidebarWorkflow.open(
        now: now,
        saved_sessions: [saved_entry],
        selected_key: "session:#{id}"
      )

    # Trigger :sessions_review before the saved session is attached.
    waiting =
      SessionsSidebarWorkflow.run(state0, :sessions_review,
        now: now,
        saved_sessions: [saved_entry]
      )

    assert SessionsSidebarWorkflow.state(waiting).pending_review_session_id == id
    refute SessionsSidebarWorkflow.focused?(waiting)

    # Now simulate the async ConversationRestore completion attaching a local conversation + snapshot.
    session_pid = spawn_link(fn -> Process.sleep(:infinity) end)
    token = make_ref()

    conv =
      id
      |> MingaEditor.State.Conversation.new(MingaEditor.Agent.UIState.new())
      |> MingaEditor.State.Conversation.attach(session_pid)
      |> MingaEditor.State.Conversation.in_project(project_root)

    waiting = %{
      waiting
      | conversations: Map.put(waiting.conversations, id, conv),
        last_conversation: id
    }

    waiting = MingaEditor.State.Conversations.open_in_split(waiting, id)

    pending_arrival = %MingaEditor.Agent.Arrival{
      token: token,
      conversation: id,
      session: session_pid,
      phase: :forwarded
    }

    waiting = MingaEditor.State.install_agent_arrival(waiting, pending_arrival)

    snapshot = %{
      messages: [],
      status: :idle,
      display_status: :idle,
      model_name: "test:test-model",
      error: nil,
      pending_approval: nil,
      pending_question: nil,
      active_tools: [],
      connection: %MingaAgent.Session.ConnectionSnapshot{
        target: MingaAgent.Session.ConnectionTarget.new(session_pid, id, nil, make_ref()),
        credential_readiness: :configured,
        model_selection: nil,
        provider_phase: :running,
        operation: :idle,
        problem: nil
      }
    }

    attached =
      MingaEditor.Agent.Arrival.ready(
        waiting,
        session_pid,
        token,
        {snapshot, {0, {:unchanged, waiting.workspace.agent_ui.panel.transcript.source_cursor}}}
      )

    assert SessionsSidebarWorkflow.state(attached).pending_review_session_id == nil

    # Drain the scheduled TaskReviewWorkflow :open effect and verify Review mounted on that session's edit.
    assert_receive {:effect_result, _worker,
                    %MingaEditor.Effect.Outcome{
                      request: %{
                        effect: %MingaEditor.Shell.Traditional.TaskReviewWorkflow{action: :open}
                      }
                    } = outcome}

    {reviewed, _} = MingaEditor.Shell.Traditional.TaskReviewWorkflow.apply(attached, outcome)
    assert {review_model, _} = MingaEditor.Shell.Traditional.TaskReviewWorkflow.focused(reviewed)
    assert review_model.task == id
    assert Enum.any?(review_model.pending, &match?({_, ^edited_path, _, _, _}, &1))

    # A failed restore clears pending_review_session_id and publishes the unavailable notice.
    waiting_fail =
      SessionsSidebarWorkflow.run(state0, :sessions_review,
        now: now,
        saved_sessions: [saved_entry]
      )

    assert SessionsSidebarWorkflow.state(waiting_fail).pending_review_session_id == id
    failed = SessionsSidebarWorkflow.fail_pending_review(waiting_fail, id)
    assert SessionsSidebarWorkflow.state(failed).pending_review_session_id == nil
  end

  @tag :state_only
  test "pure SessionsSidebar state transitions cycle scopes and clear filters" do
    s = %SessionsSidebar{}
    assert s.scope == :all
    assert SessionsSidebar.cycle_scope(s, 1).scope == :active
    assert SessionsSidebar.cycle_scope(s, -1).scope == :archived

    assert s
           |> SessionsSidebar.set_query("abc")
           |> SessionsSidebar.clear_filter()
           |> Map.get(:query) == ""

    assert SessionsSidebar.set_filter_open(s, false).offer == s.offer
  end

  @tag :tmp_dir
  test "live cross-project peek blocks prompt send, queue, and continue until switching projects",
       %{tmp_dir: dir} = ctx do
    now = System.os_time(:millisecond)
    current_project = Path.join(dir, "minga")
    other_project = Path.join(dir, "dfiles")
    File.mkdir_p!(current_project)
    File.mkdir_p!(other_project)
    {:ok, canonical_other} = Minga.Project.Root.directory(other_project)
    id = "live-cross-peek-#{System.unique_integer([:positive])}"

    assert :ok =
             MingaAgent.SessionStore.save(
               %{
                 id: id,
                 timestamp: "2026-11-01T12:00:00Z",
                 model_name: "test:test-model",
                 working_folder: {:project, canonical_other.path},
                 messages: [{:user, "Live writable cross-project"}],
                 usage: MingaAgent.TurnUsage.new(),
                 continuation: MingaAgent.Session.Continuation.new()
               },
               dir
             )

    # Start a real writable Session under project B (dfiles).
    {:ok, ^id, live_pid} =
      MingaAgent.SessionManager.start_or_get_session(
        editor_state(ctx).agent_connection.session_manager,
        id,
        provider: Minga.Test.SessionMockProvider,
        provider_opts: [
          working_folder: {:folder, canonical_other.path},
          project_root: canonical_other.path
        ]
      )

    on_exit(fn ->
      if Process.alive?(live_pid) do
        _ = MingaAgent.SessionManager.stop_session(MingaAgent.SessionManager, id)
        MingaAgent.SessionManager.await_stopped(MingaAgent.SessionManager, id)
      end
    end)

    refute MingaAgent.WorkingFolder.read_only?(MingaAgent.Session.working_folder(live_pid))
    base = editor_state(ctx)
    ft = %{base.workspace.file_tree | project_root: current_project}

    # Pre-attach the live writable conversation in state.conversations as well.
    conv =
      id
      |> MingaEditor.State.Conversation.new(MingaEditor.Agent.UIState.new())
      |> MingaEditor.State.Conversation.attach(live_pid)
      |> MingaEditor.State.Conversation.in_project(canonical_other.path)

    state0 =
      %{
        base
        | conversations: Map.put(base.conversations, id, conv),
          workspace: %{base.workspace | file_tree: ft}
      }
      |> put_in([Access.key!(:agent_connection), Access.key!(:tasks), Access.key!(:entries)], %{
        live_pid => %Entry{
          pid: live_pid,
          seq: 1,
          task_id: id,
          title: "Live writable cross-project",
          started_at: now - 1_000,
          changed_at: now - 500,
          status: :idle
        }
      })
      |> SessionsSidebarWorkflow.open(now: now, saved_sessions: [])
      |> SessionsSidebarWorkflow.run(:sessions_toggle_projects, now: now, saved_sessions: [])

    list = SessionsSidebarBuilder.build_for_editor(state0, true, now: now, saved_sessions: [])
    row = Enum.find(list.rows, &(&1.title == "Live writable cross-project"))
    assert row != nil

    peeked =
      SessionsSidebarWorkflow.handle_surface_action(
        state0,
        list.offer,
        "visit",
        row.id,
        now: now,
        saved_sessions: []
      )

    assert {:read_only, notice} = SessionsSidebarWorkflow.read_only_peek_notice(peeked)
    assert notice =~ "Read-only peek"

    # Populate composer text and attempt all prompt/queue/continue entry points.
    {:ok, prompt_buf} = Minga.Buffer.Process.start_link(content: "should not send")
    on_exit(fn -> if Process.alive?(prompt_buf), do: Process.exit(prompt_buf, :normal) end)

    panel = %{peeked.workspace.agent_ui.panel | prompt_buffer: prompt_buf}
    ui = %{peeked.workspace.agent_ui | panel: panel}
    peeked_with_draft = MingaEditor.Shell.Traditional.Workflow.install_agent_ui(peeked, ui)

    history_before = MingaAgent.Session.messages(live_pid)

    after_submit = MingaEditor.Commands.Agent.submit_prompt(peeked_with_draft)
    assert after_submit.shell_runtime.state.notice.message =~ "Read-only peek"
    after_send_or_queue = MingaEditor.Commands.Agent.scope_send_or_queue(peeked_with_draft)
    assert after_send_or_queue.shell_runtime.state.notice.message =~ "Read-only peek"
    after_queue = MingaEditor.Commands.Agent.scope_queue_follow_up(peeked_with_draft)
    assert after_queue.shell_runtime.state.notice.message =~ "Read-only peek"

    # Live session remained untouched and writable.
    assert Process.alive?(live_pid)
    refute MingaAgent.WorkingFolder.read_only?(MingaAgent.Session.working_folder(live_pid))
    assert MingaAgent.Session.messages(live_pid) == history_before

    # Switching project clears the read-only peek guard.
    switched =
      SessionsSidebarWorkflow.handle_surface_action(
        peeked,
        SessionsSidebarBuilder.build_for_editor(peeked, true, now: now, saved_sessions: []).offer,
        "switch_project",
        0,
        now: now,
        saved_sessions: []
      )

    assert SessionsSidebarWorkflow.read_only_peek_notice(switched) == :writable
  end

  @tag :state_only
  test "rapid set_query followed immediately by finish_filter or clear_filter on the same offer succeeds while stale row actions fail" do
    test_pid = self()
    now = System.os_time(:millisecond)

    p_needs =
      spawn_link(fn ->
        receive do
          {:"$gen_call", from, {:respond_to_approval, target, decision}} ->
            send(test_pid, {:approval_decision, target, decision})
            GenServer.reply(from, :ok)
        end
      end)

    state =
      put_fake_entry(sidebar_state(), p_needs, %Entry{
        pid: p_needs,
        seq: 1,
        task_id: "t-rapid-filter",
        title: "Rapid filter target",
        started_at: now - 5_000,
        changed_at: now - 1_000,
        status: :tool_executing,
        approval: fake_approval(p_needs, "mix test --only rapid")
      })

    state0 = SessionsSidebarWorkflow.open(state, now: now, saved_sessions: [])
    {:handled, filtering} = MingaEditor.Input.SessionsSidebar.handle_key(state0, ?/, 0)
    pre_edit_offer = SessionsSidebarWorkflow.state(filtering).offer

    # Client sends set_query and immediately finish_filter on the same offer without waiting for a new frame.
    after_query =
      SessionsSidebarWorkflow.handle_surface_action_payload(
        filtering,
        pre_edit_offer,
        "set_query",
        0,
        0,
        "rapid",
        now: now,
        saved_sessions: []
      )

    assert SessionsSidebarWorkflow.state(after_query).offer > pre_edit_offer

    # A stale approval click on pre_edit_offer is STILL rejected.
    row_id =
      SessionsSidebarBuilder.build_for_editor(after_query, true, now: now, saved_sessions: []).rows
      |> Enum.find(&(&1.title == "Rapid filter target"))
      |> Map.fetch!(:id)

    _ =
      SessionsSidebarWorkflow.handle_surface_action(
        after_query,
        pre_edit_offer,
        "approve_once",
        row_id,
        now: now,
        saved_sessions: []
      )

    refute_received {:approval_decision, _, _}

    # Immediate finish_filter on pre_edit_offer succeeds and retains the query.
    finished =
      SessionsSidebarWorkflow.handle_surface_action(
        after_query,
        pre_edit_offer,
        "finish_filter",
        0,
        now: now,
        saved_sessions: []
      )

    refute SessionsSidebarWorkflow.filter_open?(finished)
    assert SessionsSidebarWorkflow.state(finished).query == "rapid"

    # A stale finish_filter after the filter session closed is rejected.
    {:handled, refiltering} = MingaEditor.Input.SessionsSidebar.handle_key(finished, ?/, 0)

    still_open =
      SessionsSidebarWorkflow.handle_surface_action(
        refiltering,
        pre_edit_offer,
        "finish_filter",
        0,
        now: now,
        saved_sessions: []
      )

    assert SessionsSidebarWorkflow.filter_open?(still_open)

    # Rapid set_query + clear_filter on the same offer clears both filter_open? and query.
    offer2 = SessionsSidebarWorkflow.state(refiltering).offer

    after_query2 =
      SessionsSidebarWorkflow.handle_surface_action_payload(
        refiltering,
        offer2,
        "set_query",
        0,
        0,
        "drop",
        now: now,
        saved_sessions: []
      )

    cleared =
      SessionsSidebarWorkflow.handle_surface_action(
        after_query2,
        offer2,
        "clear_filter",
        0,
        now: now,
        saved_sessions: []
      )

    refute SessionsSidebarWorkflow.filter_open?(cleared)
    assert SessionsSidebarWorkflow.state(cleared).query == ""
  end

  test "switching from Sessions to File Tree releases Sessions focus so j/k route to File Tree",
       ctx do
    now = System.os_time(:millisecond)

    p_one = spawn_link(fn -> Process.sleep(:infinity) end)
    p_two = spawn_link(fn -> Process.sleep(:infinity) end)

    put_fake_entry(ctx, p_one, %Entry{
      pid: p_one,
      seq: 1,
      task_id: "t-switch-1",
      title: "First session",
      started_at: now - 5_000,
      changed_at: now - 1_000,
      status: :thinking
    })

    put_fake_entry(ctx, p_two, %Entry{
      pid: p_two,
      seq: 2,
      task_id: "t-switch-2",
      title: "Second session",
      started_at: now - 6_000,
      changed_at: now - 2_000,
      status: :thinking
    })

    state0 = SessionsSidebarWorkflow.open(editor_state(ctx), now: now, saved_sessions: [])
    assert SessionsSidebarWorkflow.focused?(state0)
    selected_before = SessionsSidebarWorkflow.state(state0).selected_key

    # Switch to File Tree through SidebarWorkflow.select/2 (the same call used by the File Tree selector).
    ft =
      %{state0.workspace.file_tree | visibility: :visible}
      |> MingaEditor.State.FileTree.focus()

    workspace =
      state0.workspace
      |> Map.put(:file_tree, ft)
      |> MingaEditor.Session.State.set_keymap_scope(:file_tree)

    switched =
      %{state0 | workspace: workspace}
      |> MingaEditor.Shell.Traditional.SidebarWorkflow.select("file_tree")

    refute SessionsSidebarWorkflow.focused?(switched)
    assert FocusOwner.derive(switched).surface == :file_tree
    assert Sidebar.get(switched, "sessions").focused? == false

    # Input.SessionsSidebar yields j/k when File Tree owns focus, so Sessions selection does not move.
    assert {:passthrough, _} = MingaEditor.Input.SessionsSidebar.handle_key(switched, ?j, 0)
    assert {:passthrough, _} = MingaEditor.Input.SessionsSidebar.handle_key(switched, ?k, 0)
    assert SessionsSidebarWorkflow.state(switched).selected_key == selected_before
  end

  test "GuiActionHandler routes rapid filter exits on both opening and refreshed offers while keeping row actions strict",
       ctx do
    test_pid = self()
    now = System.os_time(:millisecond)

    p_needs =
      spawn_link(fn ->
        receive do
          {:"$gen_call", from, {:respond_to_approval, target, decision}} ->
            send(test_pid, {:approval_decision, target, decision})
            GenServer.reply(from, :ok)
        end
      end)

    put_fake_entry(ctx, p_needs, %Entry{
      pid: p_needs,
      seq: 1,
      task_id: "t-gui-rapid-filter",
      title: "GUI rapid filter target",
      started_at: now - 5_000,
      changed_at: now - 1_000,
      status: :tool_executing,
      approval: fake_approval(p_needs, "mix test --only gui-rapid")
    })

    state0 = SessionsSidebarWorkflow.open(editor_state(ctx), now: now, saved_sessions: [])
    {:handled, filtering1} = MingaEditor.Input.SessionsSidebar.handle_key(state0, ?/, 0)
    offer1 = SessionsSidebarWorkflow.state(filtering1).offer

    # First edit + immediate finish_filter on the same offer through GuiActionHandler.dispatch/2.
    after_q1 =
      MingaEditor.Handlers.GuiActionHandler.dispatch(
        acknowledge_sessions_projection(filtering1, now),
        {:surface_action_payload, 7, offer1, "set_query", 0, 0, "first"}
      )

    finished1 =
      MingaEditor.Handlers.GuiActionHandler.dispatch(
        after_q1,
        {:surface_action, 7, offer1, "finish_filter", 0}
      )

    refute SessionsSidebarWorkflow.filter_open?(finished1)
    assert SessionsSidebarWorkflow.state(finished1).query == "first"

    # Re-open filter, edit on offer2, then receive refreshed offer3, edit again on offer3,
    # and immediately finish_filter on offer3 (not pinned to offer2).
    {:handled, filtering2} = MingaEditor.Input.SessionsSidebar.handle_key(finished1, ?/, 0)
    offer2 = SessionsSidebarWorkflow.state(filtering2).offer

    after_q2 =
      MingaEditor.Handlers.GuiActionHandler.dispatch(
        acknowledge_sessions_projection(filtering2, now),
        {:surface_action_payload, 7, offer2, "set_query", 0, 0, "gu"}
      )

    offer3 = SessionsSidebarWorkflow.state(after_q2).offer
    assert offer3 > offer2

    after_q3 =
      MingaEditor.Handlers.GuiActionHandler.dispatch(
        acknowledge_sessions_projection(after_q2, now),
        {:surface_action_payload, 7, offer3, "set_query", 0, 0, "gui"}
      )

    # Row action on stale offer3 after set_query bumped offer is rejected through GuiActionHandler.
    row_id =
      SessionsSidebarBuilder.build_for_editor(after_q3, true, now: now, saved_sessions: []).rows
      |> Enum.find(&(&1.title == "GUI rapid filter target"))
      |> Map.fetch!(:id)

    _ =
      MingaEditor.Handlers.GuiActionHandler.dispatch(
        after_q3,
        {:surface_action, 7, offer3, "approve_once", row_id}
      )

    refute_received {:approval_decision, _, _}

    finished3 =
      MingaEditor.Handlers.GuiActionHandler.dispatch(
        after_q3,
        {:surface_action, 7, offer3, "finish_filter", 0}
      )

    refute SessionsSidebarWorkflow.filter_open?(finished3)
    assert SessionsSidebarWorkflow.state(finished3).query == "gui"

    # Same refreshed-offer flow with immediate clear_filter clears query and closes editing.
    {:handled, filtering3} = MingaEditor.Input.SessionsSidebar.handle_key(finished3, ?/, 0)
    offer4 = SessionsSidebarWorkflow.state(filtering3).offer

    after_q4 =
      MingaEditor.Handlers.GuiActionHandler.dispatch(
        acknowledge_sessions_projection(filtering3, now),
        {:surface_action_payload, 7, offer4, "set_query", 0, 0, "x"}
      )

    offer5 = SessionsSidebarWorkflow.state(after_q4).offer

    after_q5 =
      MingaEditor.Handlers.GuiActionHandler.dispatch(
        acknowledge_sessions_projection(after_q4, now),
        {:surface_action_payload, 7, offer5, "set_query", 0, 0, "xy"}
      )

    cleared5 =
      MingaEditor.Handlers.GuiActionHandler.dispatch(
        after_q5,
        {:surface_action, 7, offer5, "clear_filter", 0}
      )

    refute SessionsSidebarWorkflow.filter_open?(cleared5)
    assert SessionsSidebarWorkflow.state(cleared5).query == ""
  end

  @tag :tmp_dir
  test "native Send (queue_displayed_prompt) and Stop (stop_displayed_turn) buttons are blocked during live cross-project peek",
       %{tmp_dir: dir} = ctx do
    now = System.os_time(:millisecond)
    current_project = Path.join(dir, "minga")
    other_project = Path.join(dir, "dfiles")
    File.mkdir_p!(current_project)
    File.mkdir_p!(other_project)
    {:ok, canonical_other} = Minga.Project.Root.directory(other_project)
    id = "live-cross-gui-btns-#{System.unique_integer([:positive])}"

    {:ok, ^id, live_pid} =
      MingaAgent.SessionManager.start_or_get_session(
        editor_state(ctx).agent_connection.session_manager,
        id,
        provider: Minga.Test.SessionMockProvider,
        provider_opts: [
          working_folder: {:folder, canonical_other.path},
          project_root: canonical_other.path
        ]
      )

    on_exit(fn ->
      if Process.alive?(live_pid) do
        _ = MingaAgent.SessionManager.stop_session(MingaAgent.SessionManager, id)
        MingaAgent.SessionManager.await_stopped(MingaAgent.SessionManager, id)
      end
    end)

    base = editor_state(ctx)
    ft = %{base.workspace.file_tree | project_root: current_project}

    conv =
      id
      |> MingaEditor.State.Conversation.new(MingaEditor.Agent.UIState.new())
      |> MingaEditor.State.Conversation.attach(live_pid)
      |> MingaEditor.State.Conversation.in_project(canonical_other.path)

    state0 =
      %{
        base
        | conversations: Map.put(base.conversations, id, conv),
          workspace: %{base.workspace | file_tree: ft}
      }
      |> put_in([Access.key!(:agent_connection), Access.key!(:tasks), Access.key!(:entries)], %{
        live_pid => %Entry{
          pid: live_pid,
          seq: 1,
          task_id: id,
          title: "Live writable GUI buttons",
          started_at: now - 1_000,
          changed_at: now - 500,
          status: :thinking
        }
      })
      |> SessionsSidebarWorkflow.open(now: now, saved_sessions: [])
      |> SessionsSidebarWorkflow.run(:sessions_toggle_projects, now: now, saved_sessions: [])

    list = SessionsSidebarBuilder.build_for_editor(state0, true, now: now, saved_sessions: [])
    row = Enum.find(list.rows, &(&1.title == "Live writable GUI buttons"))

    peeked =
      SessionsSidebarWorkflow.handle_surface_action(
        state0,
        list.offer,
        "visit",
        row.id,
        now: now,
        saved_sessions: []
      )

    {:ok, prompt_buf} = Minga.Buffer.Process.start_link(content: "blocked gui send")
    on_exit(fn -> if Process.alive?(prompt_buf), do: Process.exit(prompt_buf, :normal) end)

    stop_target = {id, "turn-1"}
    queue_target = {id, "turn-1"}

    agent_state =
      MingaEditor.Shell.Traditional.State.agent(peeked.shell_runtime.state)
      |> Map.put(:stop_target, {live_pid, stop_target})

    shell =
      MingaEditor.Shell.Traditional.State.replace_agent(peeked.shell_runtime.state, agent_state)

    panel = %{peeked.workspace.agent_ui.panel | prompt_buffer: prompt_buf}
    ui = %{peeked.workspace.agent_ui | panel: panel}

    peeked_wired =
      %{peeked | shell_runtime: Runtime.install_traditional_state(peeked.shell_runtime, shell)}
      |> MingaEditor.Shell.Traditional.Workflow.install_agent_ui(ui)

    # Direct button handlers are guarded.
    after_queue =
      MingaEditor.Commands.Agent.queue_displayed_prompt(peeked_wired, :steering, queue_target)

    assert after_queue.shell_runtime.state.notice.message =~ "Read-only peek"

    after_stop = MingaEditor.Commands.Agent.stop_displayed_turn(peeked_wired, stop_target)
    assert after_stop.shell_runtime.state.notice.message =~ "Read-only peek"

    # Keyboard abort_agent and Ctrl+C paths are guarded as well.
    after_abort = MingaEditor.Commands.Agent.abort_agent(peeked_wired)
    assert after_abort.shell_runtime.state.notice.message =~ "Read-only peek"

    after_ctrl_c = MingaEditor.Commands.Agent.scope_ctrl_c(peeked_wired)
    assert after_ctrl_c.shell_runtime.state.notice.message =~ "Read-only peek"

    # stop_current_session (SPC m x) and dequeue_to_editor are guarded as well.
    after_stop_session = MingaEditor.Commands.Agent.stop_current_session(peeked_wired)
    assert after_stop_session.shell_runtime.state.notice.message =~ "Read-only peek"

    after_stop_session_direct =
      MingaEditor.Commands.AgentSession.stop_current_session(peeked_wired)

    assert after_stop_session_direct.shell_runtime.state.notice.message =~ "Read-only peek"

    after_dequeue = MingaEditor.Commands.Agent.dequeue_to_editor(peeked_wired)
    assert after_dequeue.shell_runtime.state.notice.message =~ "Read-only peek"

    # Queue remains inspectable/navigable during peek while all mutating queue actions are blocked.
    q_id1 = {1, 1}
    q_id2 = {2, 1}

    q_origin = {id, live_pid, make_ref()}

    q_row1 = %MingaAgent.Session.QueuedInputSummary{
      identity: q_id1,
      kind: :steering,
      preview: "first queued",
      attachment_count: 0
    }

    q_row2 = %MingaAgent.Session.QueuedInputSummary{
      identity: q_id2,
      kind: :follow_up,
      preview: "second queued",
      attachment_count: 0
    }

    queue_surface = %MingaEditor.Agent.QueueSurface{
      origin: q_origin,
      contents: %{pending: [q_row1, q_row2], removed: []},
      selected_id: 1,
      focus: {:focused, :transcript}
    }

    peeked_queue_ui =
      MingaEditor.Agent.UIState.install_queue(peeked_wired.workspace.agent_ui, queue_surface)

    peeked_queue =
      MingaEditor.Shell.Traditional.Workflow.install_agent_ui(peeked_wired, peeked_queue_ui)

    moved_queue = MingaEditor.Agent.QueueWorkflow.key(peeked_queue, :queue_next)
    assert moved_queue.workspace.agent_ui.queue.selected_id == 2

    assert moved_queue.shell_runtime.state.notice.message ==
             peeked_queue.shell_runtime.state.notice.message

    after_q_send = MingaEditor.Agent.QueueWorkflow.key(peeked_queue, :queue_send_now)
    assert after_q_send.shell_runtime.state.notice.message =~ "Read-only peek"

    after_q_remove = MingaEditor.Agent.QueueWorkflow.key(peeked_queue, :queue_remove)
    assert after_q_remove.shell_runtime.state.notice.message =~ "Read-only peek"

    after_q_edit = MingaEditor.Agent.QueueWorkflow.key(peeked_queue, :queue_edit)
    assert after_q_edit.shell_runtime.state.notice.message =~ "Read-only peek"

    after_q_remove_disp = MingaEditor.Agent.QueueWorkflow.remove_displayed(peeked_queue, q_id1)
    assert after_q_remove_disp.shell_runtime.state.notice.message =~ "Read-only peek"

    closed_queue = MingaEditor.Agent.QueueWorkflow.key(peeked_queue, :queue_close)
    assert closed_queue.workspace.agent_ui.queue.focus == :unfocused

    # Full GUI dispatcher route for Stop button is guarded as well.
    after_gui_stop =
      MingaEditor.Handlers.GuiActionHandler.dispatch(
        peeked_wired,
        {:agent_stop_turn, stop_target}
      )

    assert after_gui_stop.shell_runtime.state.notice.message =~ "Read-only peek"

    # Full GUI dispatcher route for Send/Queue button never mutates or sends to the live session.
    after_gui_queue =
      MingaEditor.Handlers.GuiActionHandler.dispatch(
        peeked_wired,
        {:agent_composer_queue, 0, 0, :steering, queue_target}
      )

    assert after_gui_queue.shell_runtime.state.notice.message =~
             ~r/Read-only peek|The draft changed/

    # Thinking-level commands/picker and model/connection mutations are guarded during peek.
    target = MingaAgent.Session.ConnectionTarget.new(live_pid, id, nil, make_ref())

    snapshot = %MingaAgent.Session.ConnectionSnapshot{
      target: target,
      credential_readiness: :configured,
      model_selection: nil,
      provider_phase: :running,
      operation: :idle,
      problem: nil
    }

    conn_ui = %{peeked_wired.workspace.agent_ui | connection: snapshot}

    peeked_conn =
      peeked_wired
      |> MingaEditor.State.Conversations.put_ui(id, conn_ui)
      |> MingaEditor.Shell.Traditional.Workflow.install_agent_ui(conn_ui)

    model_selection_before = MingaAgent.Session.model_selection(live_pid)

    after_set_thinking = MingaEditor.Commands.Agent.set_thinking_level(peeked_conn, "high")
    assert after_set_thinking.shell_runtime.state.notice.message =~ "Read-only peek"

    after_cycle_thinking = MingaEditor.Commands.Agent.cycle_thinking_level(peeked_conn)
    assert after_cycle_thinking.shell_runtime.state.notice.message =~ "Read-only peek"

    after_picker_thinking =
      MingaEditor.UI.Picker.ThinkingLevelSource.on_select(
        %MingaEditor.UI.Picker.Item{id: "high", label: "High"},
        peeked_conn
      )

    assert after_picker_thinking.shell_runtime.state.notice.message =~ "Read-only peek"

    after_set_model = MingaEditor.Commands.Agent.set_model(peeked_conn, "other-model")
    assert after_set_model.shell_runtime.state.notice.message =~ "Read-only peek"

    after_conn_schedule =
      MingaEditor.Agent.ConnectionAction.schedule(peeked_conn, target, {:model, "other-model"})

    assert after_conn_schedule.shell_runtime.state.notice.message =~ "Read-only peek"

    assert MingaAgent.Session.model_selection(live_pid) == model_selection_before
    refute_receive {:agent_event, ^live_pid, {:thinking_level_result, _}}, 50

    # Direct Chat tool approval and question card submissions are guarded during peek.
    pending_approval = fake_approval(live_pid, "echo blocked")

    {:ok, question} =
      MingaAgent.Question.from_arguments(%{
        "questions" => [
          %{
            "header" => "Confirm",
            "prompt" => "Continue?",
            "options" => [%{"label" => "Yes"}, %{"label" => "No"}],
            "multi_select" => false
          }
        ]
      })

    q_target = %MingaAgent.Question.Target{
      session_id: id,
      request_id: "turn-q",
      checkpoint_id: "cp-q",
      tool_call_id: "tc-q"
    }

    pending_q = MingaEditor.Agent.PendingQuestion.new(live_pid, q_target, question, 0)

    cards_agent =
      MingaEditor.Shell.Traditional.State.agent(peeked_conn.shell_runtime.state)
      |> MingaEditor.State.Agent.set_pending_approval(pending_approval)
      |> Map.put(:pending_question, pending_q)

    peeked_cards =
      MingaEditor.Shell.Traditional.Workflow.install_agent_state(peeked_conn, cards_agent)

    after_approval =
      MingaEditor.Commands.AgentSubStates.respond_to_tool_approval(
        peeked_cards,
        pending_approval.approval.target,
        :approve
      )

    assert after_approval.shell_runtime.state.notice.message =~ "Read-only peek"

    assert MingaEditor.Shell.Traditional.State.agent(after_approval.shell_runtime.state).pending_approval ==
             pending_approval

    after_displayed_approval =
      MingaEditor.Commands.AgentSubStates.respond_to_displayed(peeked_cards, :approve)

    assert after_displayed_approval.shell_runtime.state.notice.message =~ "Read-only peek"

    assert MingaEditor.Shell.Traditional.State.agent(after_displayed_approval.shell_runtime.state).pending_approval ==
             pending_approval

    after_question_submit =
      MingaEditor.Agent.QuestionResponse.apply_transition(
        peeked_cards,
        {:submit, %{pending_q | submitting: true}, :cancel}
      )

    assert after_question_submit.shell_runtime.state.notice.message =~ "Read-only peek"

    assert MingaEditor.Shell.Traditional.State.agent(after_question_submit.shell_runtime.state).pending_question.submitting ==
             false

    assert Process.alive?(live_pid)
    refute MingaAgent.WorkingFolder.read_only?(MingaAgent.Session.working_folder(live_pid))
  end

  @tag :tmp_dir
  test "peeking a cross-project child subagent row keeps the peek read-only",
       %{tmp_dir: dir} = ctx do
    now = System.os_time(:millisecond)
    current_project = Path.join(dir, "minga")
    other_project = Path.join(dir, "dfiles")
    File.mkdir_p!(current_project)
    File.mkdir_p!(other_project)
    {:ok, canonical_other} = Minga.Project.Root.directory(other_project)

    parent_id = "cross-parent-session-1"
    child_id = "cross-child-subagent-1"
    parent_pid = start_sidebar_session()
    child_pid = start_sidebar_session()

    base = editor_state(ctx)
    ft = %{base.workspace.file_tree | project_root: current_project}

    parent_conv =
      parent_id
      |> MingaEditor.State.Conversation.new(MingaEditor.Agent.UIState.new())
      |> MingaEditor.State.Conversation.attach(parent_pid)
      |> MingaEditor.State.Conversation.in_project(canonical_other.path)

    child_conv =
      child_id
      |> MingaEditor.State.Conversation.new(MingaEditor.Agent.UIState.new())
      |> MingaEditor.State.Conversation.attach(child_pid)
      |> MingaEditor.State.Conversation.in_project(canonical_other.path)

    state0 =
      %{
        base
        | conversations:
            base.conversations
            |> Map.put(parent_id, parent_conv)
            |> Map.put(child_id, child_conv),
          workspace: %{base.workspace | file_tree: ft}
      }
      |> put_in([Access.key!(:agent_connection), Access.key!(:tasks), Access.key!(:entries)], %{
        parent_pid => %Entry{
          pid: parent_pid,
          seq: 1,
          task_id: parent_id,
          title: "Cross-project parent",
          started_at: now - 2_000,
          changed_at: now - 1_000,
          status: :thinking
        },
        child_pid => %Entry{
          pid: child_pid,
          parent: parent_pid,
          seq: 2,
          task_id: child_id,
          title: "Cross-project child",
          started_at: now - 1_500,
          changed_at: now - 500,
          status: :thinking
        }
      })
      |> SessionsSidebarWorkflow.open(now: now, saved_sessions: [])
      |> SessionsSidebarWorkflow.run(:sessions_toggle_projects, now: now, saved_sessions: [])

    list0 = SessionsSidebarBuilder.build_for_editor(state0, true, now: now, saved_sessions: [])
    parent_row = Enum.find(list0.rows, &(&1.title == "Cross-project parent"))

    expanded =
      SessionsSidebarWorkflow.handle_surface_action(
        state0,
        list0.offer,
        "toggle_expand",
        parent_row.id,
        now: now,
        saved_sessions: []
      )

    list1 = SessionsSidebarBuilder.build_for_editor(expanded, true, now: now, saved_sessions: [])
    child_row = Enum.find(list1.rows, &(&1.title == "Cross-project child"))
    refute is_nil(child_row)

    peeked =
      SessionsSidebarWorkflow.handle_surface_action(
        expanded,
        list1.offer,
        "visit",
        child_row.id,
        now: now,
        saved_sessions: []
      )

    sidebar_state = SessionsSidebarWorkflow.state(peeked)
    assert String.starts_with?(sidebar_state.peeking_key, "subagent:")
    assert sidebar_state.peeking_session_id == child_id
    assert {:read_only, notice} = SessionsSidebarWorkflow.read_only_peek_notice(peeked)
    assert notice =~ "Read-only peek"

    after_thinking = MingaEditor.Commands.Agent.set_thinking_level(peeked, "high")
    assert after_thinking.shell_runtime.state.notice.message =~ "Read-only peek"

    after_submit = MingaEditor.Commands.Agent.submit_prompt(peeked)
    assert after_submit.shell_runtime.state.notice.message =~ "Read-only peek"
  end

  test "clicking back into a source buffer releases Sessions focus so keys route to the editor",
       ctx do
    now = System.os_time(:millisecond)
    state0 = SessionsSidebarWorkflow.open(editor_state(ctx), now: now, saved_sessions: [])
    assert SessionsSidebarWorkflow.focused?(state0)
    assert FocusOwner.derive(state0).surface == :sessions_sidebar

    active_id = state0.workspace.windows.active
    active_win = Map.fetch!(state0.workspace.windows.map, active_id)
    gen = MingaEditor.Window.accessibility_generation(active_win)

    # Clicking back via {:focus_window, window_id, generation} releases Sessions focus.
    focused =
      MingaEditor.Handlers.GuiActionHandler.dispatch(state0, {:focus_window, active_id, gen})

    refute SessionsSidebarWorkflow.focused?(focused)
    assert FocusOwner.derive(focused).surface == :editor
    assert {:passthrough, _} = MingaEditor.Input.SessionsSidebar.handle_key(focused, ?j, 0)

    # Clicking directly on a buffer position via MingaEditor.Mouse moves the cursor and releases Sessions focus.
    buf = state0.workspace.buffers.active
    :ok = Minga.Buffer.replace_content(buf, "hello world\nsecond line\n")
    reopened = SessionsSidebarWorkflow.open(focused, now: now, saved_sessions: [])
    assert SessionsSidebarWorkflow.focused?(reopened)

    clicked = MingaEditor.Mouse.handle(reopened, 1, 3, :left, 0, :press, 1)
    refute SessionsSidebarWorkflow.focused?(clicked)
    assert FocusOwner.derive(clicked).surface == :editor
    assert {:passthrough, _} = MingaEditor.Input.SessionsSidebar.handle_key(clicked, ?j, 0)
  end

  @tag :tmp_dir
  test "renaming a filtered saved session advances offer so clicking the remaining row selects it",
       %{tmp_dir: dir} = ctx do
    now = System.os_time(:millisecond)
    project_root = Path.join(dir, "minga")
    File.mkdir_p!(project_root)
    {:ok, canonical_root} = Minga.Project.Root.directory(project_root)
    id1 = "saved-rename-1"
    id2 = "saved-rename-2"

    for {id, title, ts} <- [
          {id1, "Alpha first", "2026-11-02T12:00:00Z"},
          {id2, "Alpha second", "2026-11-01T12:00:00Z"}
        ] do
      assert :ok =
               MingaAgent.SessionStore.save(
                 %{
                   id: id,
                   timestamp: ts,
                   custom_title: title,
                   model_name: "test:test-model",
                   working_folder: {:project, canonical_root.path},
                   messages: [{:user, "body for #{id}"}],
                   usage: MingaAgent.TurnUsage.new(),
                   continuation: MingaAgent.Session.Continuation.new()
                 },
                 dir
               )
    end

    base = editor_state(ctx)
    ft = %{base.workspace.file_tree | project_root: canonical_root.path}

    state0 =
      %{base | workspace: %{base.workspace | file_tree: ft}}
      |> SessionsSidebarWorkflow.open(now: now, config_dir: dir)

    offer0 = SessionsSidebarWorkflow.state(state0).offer

    filtered =
      SessionsSidebarWorkflow.handle_surface_action_payload(
        state0,
        offer0,
        "set_query",
        0,
        0,
        "alpha",
        config_dir: dir
      )

    # Record offer snapshot against the real saved store so offered_rows matches both Alpha rows.
    filtered = SessionsSidebarWorkflow.refresh_after_session_change(filtered, config_dir: dir)

    list_before =
      SessionsSidebarBuilder.build_for_editor(filtered, true, now: now, config_dir: dir)

    old_offer = list_before.offer
    session_rows_before = Enum.reject(list_before.rows, &(&1.title == "Earlier"))
    assert Enum.map(session_rows_before, & &1.title) == ["Alpha first", "Alpha second"]

    # Rename the first session so it no longer matches "alpha".
    renamed =
      MingaEditor.UI.Prompt.AgentSessionRename.on_submit(
        "Beta moved",
        filtered,
        {:saved, id1, dir}
      )

    new_offer = SessionsSidebarWorkflow.state(renamed).offer
    assert new_offer > old_offer
    assert SessionsSidebarWorkflow.state(renamed).renaming_key == nil

    list_after = SessionsSidebarBuilder.build_for_editor(renamed, true, now: now, config_dir: dir)
    session_rows_after = Enum.reject(list_after.rows, &(&1.title == "Earlier"))
    assert Enum.map(session_rows_after, & &1.title) == ["Alpha second"]
    [remaining_row] = session_rows_after

    # Clicking with the stale pre-rename offer is rejected.
    stale_click =
      SessionsSidebarWorkflow.handle_surface_action(
        renamed,
        old_offer,
        "visit",
        remaining_row.id,
        now: now,
        config_dir: dir
      )

    assert SessionsSidebarWorkflow.state(stale_click).selected_key != "session:#{id2}"

    # Clicking the remaining row with the refreshed offer selects it.
    fresh_click =
      SessionsSidebarWorkflow.handle_surface_action(
        renamed,
        new_offer,
        "visit",
        remaining_row.id,
        now: now,
        config_dir: dir
      )

    assert SessionsSidebarWorkflow.state(fresh_click).selected_key == "session:#{id2}"
  end

  @tag :tmp_dir
  test "renaming a live background saved session updates its row title, filter match, and offer",
       %{tmp_dir: dir} = ctx do
    now = System.os_time(:millisecond)
    project_root = Path.join(dir, "minga")
    File.mkdir_p!(project_root)
    {:ok, canonical_root} = Minga.Project.Root.directory(project_root)
    id = "live-bg-rename-1"

    assert :ok =
             MingaAgent.SessionStore.save(
               %{
                 id: id,
                 timestamp: "2026-11-02T12:00:00Z",
                 model_name: "test:test-model",
                 working_folder: {:project, canonical_root.path},
                 messages: [{:user, "Old live title"}],
                 usage: MingaAgent.TurnUsage.new(),
                 continuation: MingaAgent.Session.Continuation.new()
               },
               dir
             )

    live_pid = spawn_link(fn -> Process.sleep(:infinity) end)
    base = editor_state(ctx)
    ft = %{base.workspace.file_tree | project_root: canonical_root.path}

    state0 =
      %{base | workspace: %{base.workspace | file_tree: ft}}
      |> put_in([Access.key!(:agent_connection), Access.key!(:tasks), Access.key!(:entries)], %{
        live_pid => %Entry{
          pid: live_pid,
          seq: 1,
          task_id: id,
          title: "Old live title",
          started_at: now - 5_000,
          changed_at: now - 1_000,
          status: :thinking
        }
      })
      |> SessionsSidebarWorkflow.open(now: now, config_dir: dir)

    offer0 = SessionsSidebarWorkflow.state(state0).offer

    filtered =
      SessionsSidebarWorkflow.handle_surface_action_payload(
        state0,
        offer0,
        "set_query",
        0,
        0,
        "old",
        config_dir: dir
      )
      |> SessionsSidebarWorkflow.refresh_after_session_change(config_dir: dir)

    list_before =
      SessionsSidebarBuilder.build_for_editor(filtered, true, now: now, config_dir: dir)

    old_offer = list_before.offer

    old_rows =
      Enum.reject(list_before.rows, &(&1.title == "Needs attention" or &1.title == "Open"))

    assert Enum.map(old_rows, & &1.title) == ["Old live title"]

    renamed =
      MingaEditor.UI.Prompt.AgentSessionRename.on_submit(
        "Renamed live background",
        filtered,
        {:saved, id, dir}
      )

    new_offer = SessionsSidebarWorkflow.state(renamed).offer
    assert new_offer > old_offer

    # Filtering by "old" no longer shows the renamed live row.
    list_old_query =
      SessionsSidebarBuilder.build_for_editor(renamed, true, now: now, config_dir: dir)

    refute Enum.any?(list_old_query.rows, &(&1.title == "Old live title"))

    # Filtering by "renamed" shows the live row under its new saved custom title.
    renamed_query =
      SessionsSidebarWorkflow.handle_surface_action_payload(
        renamed,
        new_offer,
        "set_query",
        0,
        0,
        "renamed",
        config_dir: dir
      )
      |> SessionsSidebarWorkflow.refresh_after_session_change(config_dir: dir)

    list_new_query =
      SessionsSidebarBuilder.build_for_editor(renamed_query, true, now: now, config_dir: dir)

    assert Enum.any?(list_new_query.rows, &(&1.title == "Renamed live background"))
    target_row = Enum.find(list_new_query.rows, &(&1.title == "Renamed live background"))

    # Clicking with the stale pre-rename offer is rejected.
    stale_click =
      SessionsSidebarWorkflow.handle_surface_action(
        renamed_query,
        old_offer,
        "visit",
        target_row.id,
        now: now,
        config_dir: dir
      )

    assert stale_click == renamed_query
  end

  @tag :tmp_dir
  test "returning to an earlier peek via previous_conversation preserves its read-only guard",
       %{tmp_dir: dir} = ctx do
    now = System.os_time(:millisecond)
    current_project = Path.join(dir, "minga")
    other_project = Path.join(dir, "dfiles")
    File.mkdir_p!(current_project)
    File.mkdir_p!(other_project)
    {:ok, canonical_current} = Minga.Project.Root.directory(current_project)
    {:ok, canonical_other} = Minga.Project.Root.directory(other_project)

    id_a = "peek-history-a"
    id_b = "peek-history-b"
    id_c = "same-project-c"
    pid_a = start_sidebar_session()
    pid_b = start_sidebar_session()
    pid_c = start_sidebar_session()

    base = editor_state(ctx)
    ft = %{base.workspace.file_tree | project_root: current_project}

    conv_a =
      id_a
      |> MingaEditor.State.Conversation.new(MingaEditor.Agent.UIState.new())
      |> MingaEditor.State.Conversation.attach(pid_a)
      |> MingaEditor.State.Conversation.in_project(canonical_other.path)
      |> MingaEditor.State.Conversation.set_opened_order(0)

    conv_b =
      id_b
      |> MingaEditor.State.Conversation.new(MingaEditor.Agent.UIState.new())
      |> MingaEditor.State.Conversation.attach(pid_b)
      |> MingaEditor.State.Conversation.in_project(canonical_other.path)
      |> MingaEditor.State.Conversation.set_opened_order(1)

    conv_c =
      id_c
      |> MingaEditor.State.Conversation.new(MingaEditor.Agent.UIState.new())
      |> MingaEditor.State.Conversation.attach(pid_c)
      |> MingaEditor.State.Conversation.in_project(canonical_current.path)
      |> MingaEditor.State.Conversation.set_opened_order(2)

    state0 =
      %{
        base
        | conversations: %{id_a => conv_a, id_b => conv_b, id_c => conv_c},
          workspace: %{base.workspace | file_tree: ft}
      }
      |> put_in([Access.key!(:agent_connection), Access.key!(:tasks), Access.key!(:entries)], %{
        pid_a => %Entry{
          pid: pid_a,
          seq: 1,
          task_id: id_a,
          title: "Peek A",
          started_at: now - 3_000,
          changed_at: now - 1_000,
          status: :thinking
        },
        pid_b => %Entry{
          pid: pid_b,
          seq: 2,
          task_id: id_b,
          title: "Peek B",
          started_at: now - 2_000,
          changed_at: now - 500,
          status: :thinking
        },
        pid_c => %Entry{
          pid: pid_c,
          seq: 3,
          task_id: id_c,
          title: "Local C",
          started_at: now - 1_000,
          changed_at: now - 200,
          status: :thinking
        }
      })
      |> SessionsSidebarWorkflow.open(now: now, saved_sessions: [])
      |> SessionsSidebarWorkflow.run(:sessions_toggle_projects, now: now, saved_sessions: [])

    list0 = SessionsSidebarBuilder.build_for_editor(state0, true, now: now, saved_sessions: [])
    row_a = Enum.find(list0.rows, &(&1.title == "Peek A"))

    after_a =
      SessionsSidebarWorkflow.handle_surface_action(
        state0,
        list0.offer,
        "visit",
        row_a.id,
        now: now,
        saved_sessions: []
      )

    assert {:read_only, _} = SessionsSidebarWorkflow.read_only_peek_notice(after_a)
    assert SessionsSidebarWorkflow.focused?(after_a)

    # Pressing Return (:sessions_open) on a live cross-project row releases sidebar focus
    # so the next key goes to the read-only Chat while keeping it read-only.
    opened_a =
      SessionsSidebarWorkflow.run(after_a, :sessions_open,
        now: now,
        saved_sessions: [],
        now_ms: 10_000
      )

    refute SessionsSidebarWorkflow.focused?(opened_a)
    assert FocusOwner.derive(opened_a).surface == :agent
    assert {:read_only, _} = SessionsSidebarWorkflow.read_only_peek_notice(opened_a)

    list1 = SessionsSidebarBuilder.build_for_editor(after_a, true, now: now, saved_sessions: [])
    row_b = Enum.find(list1.rows, &(&1.title == "Peek B"))

    after_b =
      SessionsSidebarWorkflow.handle_surface_action(
        after_a,
        list1.offer,
        "visit",
        row_b.id,
        now: now,
        saved_sessions: []
      )

    assert {:read_only, _} = SessionsSidebarWorkflow.read_only_peek_notice(after_b)

    # Returning from B to A via previous_conversation preserves A's read-only guard.
    back_to_a = MingaEditor.Commands.Agent.previous_conversation(after_b)

    assert (MingaEditor.State.Conversations.focused_id(back_to_a) ||
              back_to_a.last_conversation) == id_a

    assert {:read_only, _} = SessionsSidebarWorkflow.read_only_peek_notice(back_to_a)

    assert MingaEditor.Commands.Agent.submit_prompt(back_to_a).shell_runtime.state.notice.message =~
             "Read-only peek"

    assert MingaEditor.Commands.Agent.set_thinking_level(back_to_a, "high").shell_runtime.state.notice.message =~
             "Read-only peek"

    # Opening same-project C is writable, and cycling back to A stays read-only.
    list2 =
      SessionsSidebarBuilder.build_for_editor(back_to_a, true, now: now, saved_sessions: [])

    row_c = Enum.find(list2.rows, &(&1.title == "Local C"))

    after_c =
      SessionsSidebarWorkflow.handle_surface_action(
        back_to_a,
        list2.offer,
        "visit",
        row_c.id,
        now: now,
        saved_sessions: []
      )

    assert SessionsSidebarWorkflow.read_only_peek_notice(after_c) == :writable

    # From C (order 2), next_conversation wraps to A (order 0).
    wrapped_to_a = MingaEditor.Commands.Agent.next_conversation(after_c)

    assert (MingaEditor.State.Conversations.focused_id(wrapped_to_a) ||
              wrapped_to_a.last_conversation) == id_a

    assert {:read_only, _} = SessionsSidebarWorkflow.read_only_peek_notice(wrapped_to_a)
  end

  @tag :tmp_dir
  @tag :state_only
  test "open_on reveals and selects a hidden cross-project Needs you task while preserving the arming delay",
       %{tmp_dir: dir} do
    now = System.os_time(:millisecond)
    current_project = Path.join(dir, "minga")
    other_project = Path.join(dir, "dfiles")
    File.mkdir_p!(current_project)
    File.mkdir_p!(other_project)
    {:ok, canonical_other} = Minga.Project.Root.directory(other_project)

    parent_id = "alert-cross-parent"
    child_id = "alert-cross-child"
    parent_pid = spawn(fn -> Process.sleep(:infinity) end)
    child_pid = spawn(fn -> Process.sleep(:infinity) end)

    on_exit(fn ->
      for pid <- [parent_pid, child_pid], Process.alive?(pid), do: Process.exit(pid, :kill)
    end)

    base = sidebar_state()
    ft = %{base.workspace.file_tree | project_root: current_project}

    parent_conv =
      parent_id
      |> MingaEditor.State.Conversation.new(MingaEditor.Agent.UIState.new())
      |> MingaEditor.State.Conversation.attach(parent_pid)
      |> MingaEditor.State.Conversation.in_project(canonical_other.path)

    child_conv =
      child_id
      |> MingaEditor.State.Conversation.new(MingaEditor.Agent.UIState.new())
      |> MingaEditor.State.Conversation.attach(child_pid)
      |> MingaEditor.State.Conversation.in_project(canonical_other.path)

    approval = fake_approval(child_pid, "mix test")

    state0 =
      %{
        base
        | conversations: %{parent_id => parent_conv, child_id => child_conv},
          workspace: %{base.workspace | file_tree: ft}
      }
      |> put_in([Access.key!(:agent_connection), Access.key!(:tasks), Access.key!(:entries)], %{
        parent_pid => %Entry{
          pid: parent_pid,
          seq: 1,
          task_id: parent_id,
          title: "Cross parent",
          started_at: now - 3_000,
          changed_at: now - 2_000,
          status: :thinking
        },
        child_pid => %Entry{
          pid: child_pid,
          parent: parent_pid,
          seq: 2,
          task_id: child_id,
          title: "Alerted child",
          started_at: now - 1_000,
          changed_at: now - 500,
          status: :thinking,
          approval: approval
        }
      })

    # Start with a non-matching query, current-project scope, and collapsed project group.
    hidden_sidebar =
      SessionsSidebarWorkflow.state(state0)
      |> SessionsSidebar.set_project_scope(:current)
      |> SessionsSidebar.set_query("no-match")
      |> SessionsSidebar.toggle_project("project:dfiles")

    shell0 =
      TraditionalState.put_sessions_sidebar(state0.shell_runtime.state, hidden_sidebar)

    state1 = %{
      state0
      | shell_runtime: Runtime.install_traditional_state(state0.shell_runtime, shell0)
    }

    opened =
      SessionsSidebarWorkflow.open_on(state1, child_pid,
        now: now,
        saved_sessions: [],
        now_ms: 1_000
      )

    sidebar = SessionsSidebarWorkflow.state(opened)
    assert sidebar.query == ""
    assert sidebar.project_scope == :all
    assert sidebar.selected_key == "subagent:session:#{parent_id}:#{child_id}"
    assert SessionsSidebar.armed?(sidebar, 1_100)
    refute SessionsSidebar.armed?(sidebar, 1_400)

    list = SessionsSidebarBuilder.build_for_editor(opened, true, now: now, saved_sessions: [])
    alerted_row = Enum.find(list.rows, &(&1.title == "Alerted child"))
    refute is_nil(alerted_row)
    assert list.selected_id == alerted_row.id

    # Bare approve shortcut is ignored while the 300 ms arming delay is active.
    during_arm =
      SessionsSidebarWorkflow.run(opened, :sessions_approve,
        now: now,
        saved_sessions: [],
        now_ms: 1_100
      )

    assert during_arm == opened

    # Also verify a collapsed top-level cross-project task is revealed.
    collapsed_top_sidebar =
      SessionsSidebarWorkflow.state(state0)
      |> SessionsSidebar.set_project_scope(:current)
      |> SessionsSidebar.set_query("no-match")
      |> SessionsSidebar.toggle_project("project:dfiles")

    shell_top =
      TraditionalState.put_sessions_sidebar(state0.shell_runtime.state, collapsed_top_sidebar)

    state_top = %{
      state0
      | shell_runtime: Runtime.install_traditional_state(state0.shell_runtime, shell_top)
    }

    opened_top =
      SessionsSidebarWorkflow.open_on(state_top, parent_pid,
        now: now,
        saved_sessions: [],
        now_ms: 2_000
      )

    top_sidebar = SessionsSidebarWorkflow.state(opened_top)
    assert top_sidebar.query == ""
    assert top_sidebar.project_scope == :all
    assert top_sidebar.selected_key == "session:#{parent_id}"
    assert SessionsSidebar.armed?(top_sidebar, 2_100)
  end

  test "failed background launches (Tasks.Starting) appear in Sessions Failed group and advance offer",
       ctx do
    now = System.os_time(:millisecond)
    ref = make_ref()
    other_pid = spawn(fn -> Process.sleep(:infinity) end)
    on_exit(fn -> if Process.alive?(other_pid), do: Process.exit(other_pid, :kill) end)

    state0 =
      editor_state(ctx)
      |> put_in([Access.key!(:agent_connection), Access.key!(:tasks), Access.key!(:entries)], %{
        other_pid => %Entry{
          pid: other_pid,
          seq: 1,
          task_id: "older-working-task",
          title: "Older working task",
          started_at: now - 10_000,
          changed_at: now - 10_000,
          status: :thinking
        }
      })

    {started, _seq} =
      MingaEditor.State.start_agent_task(state0, ref, "Build release", now - 1_000)

    opened = SessionsSidebarWorkflow.open(started, now: now)
    old_offer = SessionsSidebarWorkflow.state(opened).offer

    failed =
      MingaEditor.Agent.TaskWorkflow.start_failed(
        opened,
        {:prompt, "Build release", ref},
        "Provider crashed on launch"
      )

    assert SessionsSidebarWorkflow.state(failed).offer > old_offer

    list = SessionsSidebarBuilder.build_for_editor(failed, true, now: now, saved_sessions: [])
    row = Enum.find(list.rows, &(&1.title == "Build release"))
    refute is_nil(row)
    assert row.glyph == :failed
    assert row.tone == :error
    assert row.subtitle =~ "Provider crashed on launch"
    assert row.actions == []
  end

  test "surviving row stays clickable after another live task stops via TaskWorkflow.stopped",
       ctx do
    now = System.os_time(:millisecond)
    id1 = "stopping-task-1"
    id2 = "surviving-task-2"
    pid1 = start_sidebar_session()
    pid2 = start_sidebar_session()

    base = editor_state(ctx)
    root = base.workspace.file_tree.project_root

    conv1 =
      id1
      |> MingaEditor.State.Conversation.new(MingaEditor.Agent.UIState.new())
      |> MingaEditor.State.Conversation.attach(pid1)
      |> MingaEditor.State.Conversation.in_project(root)

    conv2 =
      id2
      |> MingaEditor.State.Conversation.new(MingaEditor.Agent.UIState.new())
      |> MingaEditor.State.Conversation.attach(pid2)
      |> MingaEditor.State.Conversation.in_project(root)

    state0 =
      %{base | conversations: %{id1 => conv1, id2 => conv2}}
      |> put_in([Access.key!(:agent_connection), Access.key!(:tasks), Access.key!(:entries)], %{
        pid1 => %Entry{
          pid: pid1,
          seq: 1,
          task_id: id1,
          title: "First working task",
          started_at: now - 2_000,
          changed_at: now - 100,
          status: :thinking
        },
        pid2 => %Entry{
          pid: pid2,
          seq: 2,
          task_id: id2,
          title: "Surviving working task",
          started_at: now - 3_000,
          changed_at: now - 500,
          status: :thinking
        }
      })
      |> SessionsSidebarWorkflow.open(now: now)

    old_offer = SessionsSidebarWorkflow.state(state0).offer
    after_stop = MingaEditor.Agent.TaskWorkflow.stopped(state0, pid1)
    assert SessionsSidebarWorkflow.state(after_stop).offer > old_offer

    list2 = SessionsSidebarBuilder.build_for_editor(after_stop, true, now: now)
    surviving_row = Enum.find(list2.rows, &(&1.title == "Surviving working task"))
    refute is_nil(surviving_row)
    assert Enum.find(list2.rows, &(&1.title == "First working task")) == nil

    # Clicking with the stale pre-stop offer is ignored.
    stale_click =
      SessionsSidebarWorkflow.handle_surface_action(
        after_stop,
        old_offer,
        "visit",
        surviving_row.id,
        now: now
      )

    assert stale_click == after_stop

    # Clicking with the refreshed offer selects and opens the surviving session.
    clicked =
      SessionsSidebarWorkflow.handle_surface_action(
        after_stop,
        list2.offer,
        "visit",
        surviving_row.id,
        now: now
      )

    assert SessionsSidebarWorkflow.state(clicked).selected_key == "session:#{id2}"

    assert (MingaEditor.State.Conversations.focused_id(clicked) || clicked.last_conversation) ==
             id2
  end

  test "completed session stays clickable after a terminal crash adds a Failed row via EventDispatcher.dispatch",
       ctx do
    now = System.os_time(:millisecond)
    id1 = "crashing-task-1"
    id2 = "completed-task-2"
    pid1 = start_sidebar_session()
    pid2 = start_sidebar_session()

    base = editor_state(ctx)
    root = base.workspace.file_tree.project_root

    conv1 =
      id1
      |> MingaEditor.State.Conversation.new(MingaEditor.Agent.UIState.new())
      |> MingaEditor.State.Conversation.attach(pid1)
      |> MingaEditor.State.Conversation.in_project(root)

    conv2 =
      id2
      |> MingaEditor.State.Conversation.new(MingaEditor.Agent.UIState.new())
      |> MingaEditor.State.Conversation.attach(pid2)
      |> MingaEditor.State.Conversation.in_project(root)

    state0 =
      %{base | conversations: %{id1 => conv1, id2 => conv2}}
      |> put_in([Access.key!(:agent_connection), Access.key!(:tasks), Access.key!(:entries)], %{
        pid1 => %Entry{
          pid: pid1,
          seq: 1,
          task_id: id1,
          title: "Working before crash",
          started_at: now - 2_000,
          changed_at: now - 100,
          status: :thinking
        },
        pid2 => %Entry{
          pid: pid2,
          seq: 2,
          task_id: id2,
          title: "Completed below crash",
          started_at: now - 5_000,
          changed_at: now - 1_000,
          status: :idle,
          worked?: true
        }
      })
      |> SessionsSidebarWorkflow.open(now: now)

    old_offer = SessionsSidebarWorkflow.state(state0).offer

    event = %MingaAgent.SessionManager.SessionStoppedEvent{
      session_id: id1,
      pid: pid1,
      reason: :boom
    }

    after_crash =
      MingaEditor.Handlers.EventDispatcher.dispatch(state0, :agent_session_stopped, event, nil)

    assert SessionsSidebarWorkflow.state(after_crash).offer > old_offer

    list_after = SessionsSidebarBuilder.build_for_editor(after_crash, true, now: now)
    failed_idx = Enum.find_index(list_after.rows, &(&1.glyph == :failed))
    completed_idx = Enum.find_index(list_after.rows, &(&1.title == "Completed below crash"))
    refute is_nil(failed_idx)
    refute is_nil(completed_idx)
    assert failed_idx < completed_idx

    completed_row = Enum.at(list_after.rows, completed_idx)

    clicked =
      SessionsSidebarWorkflow.handle_surface_action(
        after_crash,
        list_after.offer,
        "visit",
        completed_row.id,
        now: now
      )

    assert SessionsSidebarWorkflow.state(clicked).selected_key == "session:#{id2}"

    assert (MingaEditor.State.Conversations.focused_id(clicked) || clicked.last_conversation) ==
             id2
  end

  test "completed session stays clickable after pressing c fails before attaching", ctx do
    now = System.os_time(:millisecond)
    id1 = "completed-before-rejected-new"
    pid1 = start_sidebar_session()

    rejecting_manager =
      spawn(fn ->
        receive do
          {:"$gen_call", from, _request} ->
            GenServer.reply(from, {:error, :provider_unavailable})
        end
      end)

    on_exit(fn -> Process.exit(rejecting_manager, :kill) end)

    base = editor_state(ctx)
    root = base.workspace.file_tree.project_root

    conv1 =
      id1
      |> MingaEditor.State.Conversation.new(MingaEditor.Agent.UIState.new())
      |> MingaEditor.State.Conversation.attach(pid1)
      |> MingaEditor.State.Conversation.in_project(root)

    state0 =
      %{base | conversations: %{id1 => conv1}}
      |> put_in(
        [Access.key!(:agent_connection), Access.key!(:session_manager)],
        rejecting_manager
      )
      |> put_in(
        [Access.key!(:agent_connection), Access.key!(:agent_provider_module)],
        Minga.Test.StubProvider
      )
      |> put_in([Access.key!(:agent_connection), Access.key!(:tasks), Access.key!(:entries)], %{
        pid1 => %Entry{
          pid: pid1,
          seq: 1,
          task_id: id1,
          title: "Completed before new",
          started_at: now - 5_000,
          changed_at: now - 1_000,
          status: :idle,
          worked?: true
        }
      })
      |> SessionsSidebarWorkflow.open(now: now)

    old_offer = SessionsSidebarWorkflow.state(state0).offer

    started =
      SessionsSidebarWorkflow.run(state0, :sessions_new, now: now, now_ms: 10_000)

    started =
      if SessionsSidebarWorkflow.focused?(started),
        do: started,
        else: SessionsSidebarWorkflow.open(started, now: now)

    assert map_size(started.agent_connection.session_starts) == 1
    after_fail = Minga.Test.AgentSessionStart.settle(started)
    assert SessionsSidebarWorkflow.state(after_fail).offer > old_offer

    list_after = SessionsSidebarBuilder.build_for_editor(after_fail, true, now: now)
    failed_idx = Enum.find_index(list_after.rows, &(&1.glyph == :failed))
    completed_idx = Enum.find_index(list_after.rows, &(&1.title == "Completed before new"))
    refute is_nil(failed_idx)
    refute is_nil(completed_idx)
    assert failed_idx < completed_idx

    completed_row = Enum.at(list_after.rows, completed_idx)

    clicked =
      SessionsSidebarWorkflow.handle_surface_action(
        after_fail,
        list_after.offer,
        "visit",
        completed_row.id,
        now: now
      )

    assert SessionsSidebarWorkflow.state(clicked).selected_key == "session:#{id1}"

    assert (MingaEditor.State.Conversations.focused_id(clicked) || clicked.last_conversation) ==
             id1
  end

  @tag :state_only
  test "Ctrl+. opens the Act Menu in Vim and CUA and row hover controls advertise ⌃." do
    now = System.os_time(:millisecond)

    for binding_state <- [:normal, :cua] do
      assert Minga.Keymap.Bindings.lookup(
               Minga.Keymap.Scope.SessionsSidebar.keymap(binding_state, []),
               {?., 0x02}
             ) == {:command, :sessions_act_menu}
    end

    saved = [
      %{
        id: "sess-ctrl-dot",
        title: "Hover action check",
        project_path: "/other/dfiles",
        archived?: false,
        model_name: "GPT-5.6",
        last_message_at: now - 1_000
      }
    ]

    base_state = sidebar_state()

    state =
      base_state
      |> SessionsSidebarWorkflow.open(now: now, saved_sessions: saved)
      |> SessionsSidebarWorkflow.run(:sessions_toggle_projects,
        now: now,
        saved_sessions: saved
      )

    list = SessionsSidebarBuilder.build_for_editor(state, true, now: now, saved_sessions: saved)
    row = Enum.find(list.rows, &(&1.title == "Hover action check"))
    refute is_nil(row)

    actions = Enum.find(row.actions, &(&1.action_id == "act_menu"))
    assert actions.kind == :toolbar
    assert actions.key == "⌃."

    archive = Enum.find(row.actions, &(&1.action_id == "archive"))
    assert archive.kind == :toolbar
    assert archive.key == "A"

    # Dispatch Ctrl+. in both :vim and :cua against a live row so the Act Menu opens.
    live_pid =
      spawn_link(fn ->
        receive do
          :stop -> :ok
        end
      end)

    live_state =
      base_state
      |> put_fake_entry(live_pid, %Entry{
        pid: live_pid,
        seq: 1,
        task_id: "sess-live-ctrl-dot",
        title: "Live Ctrl+. session",
        started_at: now - 10_000,
        changed_at: now - 1_000,
        status: :idle
      })
      |> SessionsSidebarWorkflow.open(now: now, saved_sessions: [])

    for editing_model <- [:vim, :cua] do
      mode_state = %{
        live_state
        | interaction: %{live_state.interaction | editing_model: editing_model}
      }

      assert {:handled, opened} =
               MingaEditor.Input.SessionsSidebar.handle_key(mode_state, ?., 0x02)

      %TraditionalState{act_menu: menu} = Runtime.state(opened.shell_runtime)
      refute is_nil(menu)
      assert menu.role == :neutral
    end

    send(live_pid, :stop)
  end

  @tag :tmp_dir
  test "deleting a saved session asks for confirmation, supports cancel, and removes transcript on yes",
       %{tmp_dir: dir} do
    alias MingaEditor.UI.Prompt.AgentSessionDeleteConfirm
    alias MingaAgent.SessionStore

    now = System.os_time(:millisecond)
    id = "saved-delete-1"

    assert :ok =
             SessionStore.save(
               %{
                 id: id,
                 timestamp: "2026-11-01T12:00:00Z",
                 model_name: "test-model",
                 messages: [{:user, "Delete me"}],
                 title: "Delete me",
                 usage: MingaAgent.TurnUsage.new(),
                 continuation: MingaAgent.Session.Continuation.new()
               },
               dir
             )

    assert SessionStore.list(dir) |> Enum.any?(&(&1.id == id))

    # Shared picker action entries keep Delete… scoped to the Sessions sidebar.
    refute {"Delete…", :delete} in SessionsSidebarWorkflow.session_action_entries(%{})

    state =
      sidebar_state()
      |> SessionsSidebarWorkflow.open(now: now, config_dir: dir)

    prompted =
      SessionsSidebarWorkflow.run_act_menu_action(
        state,
        "session:#{id}",
        %{session_id: id, title: "Delete me"},
        :delete,
        now: now,
        config_dir: dir
      )

    assert %TraditionalState{
             modal:
               {:prompt,
                %{
                  prompt_ui: %{
                    handler: AgentSessionDeleteConfirm,
                    label: label,
                    context: delete_ctx
                  }
                }}
           } = Runtime.state(prompted.shell_runtime)

    assert label =~ "Delete me"
    assert label =~ "cannot be undone"
    assert %{session_id: ^id, title: "Delete me", config_dir: ^dir} = delete_ctx

    # Answering "n" leaves the transcript and sidebar row intact.
    kept = AgentSessionDeleteConfirm.on_submit("n", prompted, delete_ctx)
    assert SessionStore.list(dir) |> Enum.any?(&(&1.id == id))
    list_after_n = SessionsSidebarBuilder.build_for_editor(kept, true, now: now, config_dir: dir)
    assert Enum.any?(list_after_n.rows, &(&1.title == "Delete me"))

    # Canceling leaves the transcript intact.
    _canceled = AgentSessionDeleteConfirm.on_cancel(prompted)
    assert SessionStore.list(dir) |> Enum.any?(&(&1.id == id))

    # Confirming "y" removes the transcript from disk and from the sidebar immediately.
    deleted = AgentSessionDeleteConfirm.on_submit("y", prompted, delete_ctx)
    refute SessionStore.list(dir) |> Enum.any?(&(&1.id == id))

    list_after_y =
      SessionsSidebarBuilder.build_for_editor(deleted, true, now: now, config_dir: dir)

    refute Enum.any?(list_after_y.rows, &(&1.title == "Delete me"))
    assert deleted.shell_runtime.state.notice.message == "Deleted conversation."
  end

  @tag :tmp_dir
  test "deleting an archived session works from the Archived scope", %{tmp_dir: dir} do
    alias MingaEditor.UI.Prompt.AgentSessionDeleteConfirm
    alias MingaAgent.SessionStore

    now = System.os_time(:millisecond)
    id = "saved-delete-archived-1"

    assert :ok =
             SessionStore.save(
               %{
                 id: id,
                 timestamp: "2026-11-01T12:00:00Z",
                 model_name: "test-model",
                 messages: [{:user, "Archived delete"}],
                 title: "Archived delete",
                 usage: MingaAgent.TurnUsage.new(),
                 continuation: MingaAgent.Session.Continuation.new()
               },
               dir
             )

    assert :ok = SessionStore.set_archived(id, true, dir, [])

    state =
      sidebar_state()
      |> SessionsSidebarWorkflow.open(now: now, config_dir: dir)

    archived_view =
      SessionsSidebarWorkflow.handle_surface_action(
        state,
        SessionsSidebarWorkflow.state(state).offer,
        "scope_archived",
        0,
        now: now,
        config_dir: dir
      )

    list_before =
      SessionsSidebarBuilder.build_for_editor(archived_view, true, now: now, config_dir: dir)

    assert Enum.any?(list_before.rows, &(&1.title == "Archived delete"))

    prompted =
      SessionsSidebarWorkflow.run_act_menu_action(
        archived_view,
        "session:#{id}",
        %{session_id: id, title: "Archived delete", archived?: true},
        :delete,
        now: now,
        config_dir: dir
      )

    %TraditionalState{modal: {:prompt, %{prompt_ui: %{context: delete_ctx}}}} =
      Runtime.state(prompted.shell_runtime)

    deleted = AgentSessionDeleteConfirm.on_submit("yes", prompted, delete_ctx)
    refute SessionStore.list(dir) |> Enum.any?(&(&1.id == id))

    list_after =
      SessionsSidebarBuilder.build_for_editor(deleted, true, now: now, config_dir: dir)

    refute Enum.any?(list_after.rows, &(&1.title == "Archived delete"))
  end

  @tag :tmp_dir
  test "deleting a live open conversation detaches it cleanly and forgets its task entry",
       %{tmp_dir: dir} do
    alias MingaEditor.UI.Prompt.AgentSessionDeleteConfirm
    alias MingaAgent.SessionStore
    alias MingaEditor.State.{Conversation, Conversations}

    now = System.os_time(:millisecond)
    id = "live-delete-1"

    assert :ok =
             SessionStore.save(
               %{
                 id: id,
                 timestamp: "2026-11-01T12:00:00Z",
                 model_name: "test-model",
                 messages: [{:user, "Live delete me"}],
                 title: "Live delete me",
                 usage: MingaAgent.TurnUsage.new(),
                 continuation: MingaAgent.Session.Continuation.new()
               },
               dir
             )

    live_pid =
      spawn_link(fn ->
        receive do
          :stop -> :ok
        end
      end)

    conv =
      id
      |> Conversation.new(MingaEditor.Agent.UIState.new())
      |> Conversation.attach(live_pid)

    base = sidebar_state()

    state =
      %{base | conversations: Map.put(base.conversations, id, conv)}
      |> put_fake_entry(live_pid, %Entry{
        pid: live_pid,
        seq: 1,
        task_id: id,
        title: "Live delete me",
        started_at: now - 10_000,
        changed_at: now - 1_000,
        status: :idle
      })
      |> SessionsSidebarWorkflow.open(now: now, config_dir: dir)

    prompted =
      SessionsSidebarWorkflow.run_act_menu_action(
        state,
        "session:#{id}",
        %{session_id: id, title: "Live delete me", pid: live_pid},
        :delete,
        now: now,
        config_dir: dir
      )

    %TraditionalState{modal: {:prompt, %{prompt_ui: %{context: delete_ctx}}}} =
      Runtime.state(prompted.shell_runtime)

    deleted = AgentSessionDeleteConfirm.on_submit("y", prompted, delete_ctx)

    refute SessionStore.list(dir) |> Enum.any?(&(&1.id == id))
    assert Conversations.fetch(deleted, id) == :error
    assert Map.get(deleted.agent_connection.tasks.entries, live_pid) == nil

    list_after =
      SessionsSidebarBuilder.build_for_editor(deleted, true, now: now, config_dir: dir)

    refute Enum.any?(list_after.rows, &(&1.title == "Live delete me"))

    send(live_pid, :stop)
  end

  @tag :tmp_dir
  test "when disk deletion fails, the row remains visible and an error notice is shown",
       %{tmp_dir: dir} do
    alias MingaEditor.UI.Prompt.AgentSessionDeleteConfirm
    alias MingaAgent.SessionStore

    now = System.os_time(:millisecond)
    id = "fail-delete-1"

    assert :ok =
             SessionStore.save(
               %{
                 id: id,
                 timestamp: "2026-11-01T12:00:00Z",
                 model_name: "test-model",
                 messages: [{:user, "Cannot delete"}],
                 title: "Cannot delete",
                 usage: MingaAgent.TurnUsage.new(),
                 continuation: MingaAgent.Session.Continuation.new()
               },
               dir
             )

    # Replace the transcript file with a non-empty directory so File.rm fails with :eisdir/:eperm.
    path = Path.join([dir, "sessions", "#{id}.bin"])

    if File.exists?(path) do
      File.rm!(path)
      File.mkdir_p!(Path.join(path, "child"))
    else
      # Fallback: find actual file created by SessionStore.save.
      [record_path] = Path.wildcard(Path.join([dir, "**", "*#{id}*"]))
      File.rm!(record_path)
      File.mkdir_p!(Path.join(record_path, "child"))
    end

    state =
      sidebar_state()
      |> SessionsSidebarWorkflow.open(now: now, config_dir: dir)

    deleted =
      AgentSessionDeleteConfirm.on_submit("y", state, %{
        session_id: id,
        title: "Cannot delete",
        pid: nil,
        config_dir: dir
      })

    assert deleted.shell_runtime.state.notice.message == "Could not delete conversation."
  end

  @tag :tmp_dir
  test "a live conversation with a persistent ConnectionTarget stays alive and visible when deletion fails",
       %{tmp_dir: dir} do
    alias MingaEditor.UI.Prompt.AgentSessionDeleteConfirm

    now = System.os_time(:millisecond)

    failing_pid =
      spawn_link(fn ->
        receive do
          {:"$gen_call", from, {:delete_conversation, _target}} ->
            GenServer.reply(from, {:error, :eacces})

            receive do
              :stop -> :ok
            end
        end
      end)

    failing_id = "live-fail-delete-1"
    target = MingaAgent.Session.ConnectionTarget.new(failing_pid, failing_id, nil, make_ref())

    conv =
      failing_id
      |> MingaEditor.State.Conversation.new(MingaEditor.Agent.UIState.new())
      |> MingaEditor.State.Conversation.attach(failing_pid)

    conv =
      put_in(conv.ui.connection, %{
        target: target,
        persistent_drafts?: true
      })

    base = sidebar_state()

    live_state =
      %{base | conversations: Map.put(base.conversations, failing_id, conv)}
      |> put_fake_entry(failing_pid, %Entry{
        pid: failing_pid,
        seq: 1,
        task_id: failing_id,
        title: "Live fail delete",
        started_at: now - 10_000,
        changed_at: now - 1_000,
        status: :idle
      })
      |> SessionsSidebarWorkflow.open(now: now, config_dir: dir)

    live_failed =
      AgentSessionDeleteConfirm.on_submit("y", live_state, %{
        session_id: failing_id,
        title: "Live fail delete",
        pid: failing_pid,
        config_dir: dir
      })

    assert live_failed.shell_runtime.state.notice.message == "Could not delete conversation."
    assert Process.alive?(failing_pid)
    assert {:ok, _} = MingaEditor.State.Conversations.fetch(live_failed, failing_id)
    assert Map.has_key?(live_failed.agent_connection.tasks.entries, failing_pid)

    send(failing_pid, :stop)
  end

  @tag :tmp_dir
  test "remote conversations omit Delete… and are rejected before local stop or delete",
       %{tmp_dir: dir} do
    alias MingaEditor.UI.Prompt.AgentSessionDeleteConfirm
    alias MingaEditor.State.{Conversation, Conversations}

    now = System.os_time(:millisecond)
    id = "remote-delete-1"

    remote_pid =
      spawn_link(fn ->
        receive do
          :stop -> :ok
        end
      end)

    conv =
      id
      |> Conversation.new(MingaEditor.Agent.UIState.new())
      |> Conversation.attach(remote_pid)
      |> Map.put(:remote_session, %{connection_status: :connected, host: "remote.example"})

    base = sidebar_state()

    state =
      %{base | conversations: Map.put(base.conversations, id, conv)}
      |> put_fake_entry(remote_pid, %Entry{
        pid: remote_pid,
        seq: 1,
        task_id: id,
        title: "Remote session",
        host: "remote.example",
        started_at: now - 10_000,
        changed_at: now - 1_000,
        status: :idle
      })
      |> SessionsSidebarWorkflow.open(now: now, config_dir: dir)

    # Act Menu omits Delete… for remote conversations.
    menu_state =
      SessionsSidebarWorkflow.open_act_menu(state, "session:#{id}",
        now: now,
        config_dir: dir
      )

    %TraditionalState{act_menu: menu} = Runtime.state(menu_state.shell_runtime)
    refute Enum.any?(menu.rows, fn {row, _action} -> row.label == "Delete…" end)

    # Shared session action entries omit Delete… when remote? is true.
    refute {"Delete…", :delete} in SessionsSidebarWorkflow.session_action_entries(%{
             remote?: true
           })

    # Invoking delete directly publishes a notice without opening the confirm prompt.
    attempted =
      SessionsSidebarWorkflow.run_act_menu_action(
        state,
        "session:#{id}",
        %{session_id: id, title: "Remote session", pid: remote_pid},
        :delete,
        now: now,
        config_dir: dir
      )

    assert Runtime.state(attempted.shell_runtime).modal == :none

    assert attempted.shell_runtime.state.notice.message ==
             "Remote conversations cannot be deleted from this editor."

    # Direct confirmation dispatch also rejects remote conversations before any stop or delete.
    rejected =
      AgentSessionDeleteConfirm.on_submit("y", state, %{
        session_id: id,
        title: "Remote session",
        pid: remote_pid,
        config_dir: dir
      })

    assert rejected.shell_runtime.state.notice.message ==
             "Remote conversations cannot be deleted from this editor."

    assert {:ok, _} = Conversations.fetch(rejected, id)
    assert Map.has_key?(rejected.agent_connection.tasks.entries, remote_pid)
    assert Process.alive?(remote_pid)

    send(remote_pid, :stop)
  end

  describe "always-on live preview and quick-switch" do
    @tag :tmp_dir
    test "moving with j/k previews saved sessions read-only without starting a Session process, and q restores the opening buffer",
         %{tmp_dir: dir} do
      MingaAgent.SessionStore.save(
        %{
          id: "saved-a",
          timestamp: "2026-12-27T10:00:00Z",
          last_message_at: "2026-12-27T10:00:00Z",
          title: "Saved session A",
          model_name: "claude-sonnet-4-6",
          provider_name: "native",
          messages: [{:user, "Fix parser edge case"}, {:assistant, "Looking into parser.ex."}],
          continuation: MingaAgent.Session.Continuation.new(),
          usage: MingaAgent.TurnUsage.new()
        },
        dir
      )

      MingaAgent.SessionStore.save(
        %{
          id: "saved-b",
          timestamp: "2026-12-27T09:00:00Z",
          last_message_at: "2026-12-27T09:00:00Z",
          title: "Saved session B",
          model_name: "claude-sonnet-4-6",
          provider_name: "native",
          messages: [{:user, "Check layout math"}, {:assistant, "Checking layout.ex."}],
          continuation: MingaAgent.Session.Continuation.new(),
          usage: MingaAgent.TurnUsage.new()
        },
        dir
      )

      now = DateTime.to_unix(~U[2026-12-27 12:00:00Z], :millisecond)

      state0 =
        MingaEditor.RenderPipeline.TestHelpers.base_state(content: "line 0\nline 1\nline 2\n")
        |> SessionsSidebarWorkflow.open(config_dir: dir, now: now)

      orig_win = state0.workspace.windows.active
      orig_buf = state0.workspace.buffers.active

      assert {:ok, :draft_only} != MingaAgent.SessionStore.load_preview("saved-a", dir)

      before_sessions =
        MingaAgent.SessionManager.list_sessions(state0.agent_connection.session_manager)

      # Opening SPC a l does not swap the main pane until the user moves.
      refute SessionsSidebarWorkflow.state(state0).previewed?
      assert {:buffer, ^orig_buf} = state0.workspace.windows.map[orig_win].content

      moved = SessionsSidebarWorkflow.run(state0, :sessions_next, config_dir: dir, now: now)
      sidebar = SessionsSidebarWorkflow.state(moved)
      assert sidebar.focused?
      assert sidebar.previewed?
      assert sidebar.selected_key == "session:saved-b"
      assert MapSet.member?(sidebar.ephemeral_peeks, "saved-b")

      assert {:ok, %MingaEditor.State.Conversation{session: nil}} =
               MingaEditor.State.Conversations.fetch(moved, "saved-b")

      # No Session process started during read-only preview.
      assert MingaAgent.SessionManager.list_sessions(state0.agent_connection.session_manager) ==
               before_sessions

      # Closing without committing restores the original buffer pane and drops ephemeral peeks.
      closed = SessionsSidebarWorkflow.close(moved)
      refute SessionsSidebarWorkflow.state(closed).visible?
      assert closed.workspace.windows.active == orig_win
      assert {:buffer, ^orig_buf} = closed.workspace.windows.map[orig_win].content
      assert :error = MingaEditor.State.Conversations.fetch(closed, "saved-b")
    end

    @tag :tmp_dir
    test "filtering caches saved sessions, auto-expands Earlier, supports multi-word fuzzy body search, Ctrl+W, Ctrl+., and never commits on blur",
         %{tmp_dir: dir} do
      for i <- 1..6 do
        MingaAgent.SessionStore.save(
          %{
            id: "old-#{i}",
            timestamp: "2026-12-01T10:0#{i}:00Z",
            last_message_at: "2026-12-01T10:0#{i}:00Z",
            title: "Older session #{i}",
            model_name: "claude-sonnet-4-6",
            provider_name: "native",
            messages: [
              {:user, "Check #{if i == 6, do: "oauth token refresh", else: "misc #{i}"}"}
            ],
            continuation: MingaAgent.Session.Continuation.new(),
            usage: MingaAgent.TurnUsage.new()
          },
          dir
        )
      end

      base = MingaEditor.RenderPipeline.TestHelpers.base_state(content: "def hello, do: :world\n")
      orig_win = base.workspace.windows.active
      orig_buf = base.workspace.buffers.active

      opened = SessionsSidebarWorkflow.open(base, config_dir: dir)
      s1 = SessionsSidebarWorkflow.state(opened)
      assert s1.visible?
      assert s1.focused?
      assert is_list(s1.saved_sessions_cache)
      assert [_, _, _, _, _, _] = s1.saved_sessions_cache

      # Collapsible Earlier header is keyboard-selectable when >5 items collapse it by default.
      idx_collapsed =
        SessionsSidebarBuilder.index(
          opened,
          s1,
          MingaEditor.Agent.TaskWorkflow.task_time(opened),
          s1.saved_sessions_cache
        )

      assert "section:earlier" in idx_collapsed.selectable_keys

      # Multi-word search matches message body (preview / recent_messages) and auto-expands Earlier.
      filtering =
        opened
        |> SessionsSidebarWorkflow.run(:sessions_filter)
        |> SessionsSidebarWorkflow.append_filter_char("oauth")
        |> SessionsSidebarWorkflow.append_filter_char(" ")
        |> SessionsSidebarWorkflow.append_filter_char("ref")

      sf = SessionsSidebarWorkflow.state(filtering)

      idx_filtered =
        SessionsSidebarBuilder.index(
          filtering,
          sf,
          MingaEditor.Agent.TaskWorkflow.task_time(filtering),
          sf.saved_sessions_cache
        )

      assert Enum.any?(idx_filtered.entries, &(&1.session_id == "old-6"))
      refute Enum.any?(idx_filtered.entries, &(&1.session_id == "old-1"))

      # Ctrl+W deletes trailing word while keeping filter open.
      {:handled, after_ctrl_w} =
        MingaEditor.Input.SessionsSidebar.handle_key(filtering, ?w, MingaEditor.Input.mod_ctrl())

      assert SessionsSidebarWorkflow.state(after_ctrl_w).query == "oauth "
      assert SessionsSidebarWorkflow.state(after_ctrl_w).filter_open?

      # finish_filter (e.g. focus blur or Enter in filter) exits filter editing without committing or closing.
      after_blur = SessionsSidebarWorkflow.finish_filter(after_ctrl_w)
      assert SessionsSidebarWorkflow.state(after_blur).visible?
      assert SessionsSidebarWorkflow.state(after_blur).focused?
      refute SessionsSidebarWorkflow.state(after_blur).filter_open?
      assert SessionsSidebarWorkflow.state(after_blur).query == "oauth "

      # Ctrl+. from filter opens Act Menu on the selected match without discarding query.
      {:handled, with_menu} =
        MingaEditor.Input.SessionsSidebar.handle_key(filtering, ?., MingaEditor.Input.mod_ctrl())

      assert MingaEditor.Shell.Traditional.ActMenuWorkflow.current(with_menu) != nil
      assert SessionsSidebarWorkflow.state(with_menu).query == "oauth ref"

      # Closing without committing restores the opening buffer and drops ephemeral peeks.
      closed = SessionsSidebarWorkflow.close(filtering)
      refute SessionsSidebarWorkflow.state(closed).visible?
      assert SessionsSidebarWorkflow.state(closed).saved_sessions_cache == nil
      assert closed.workspace.windows.active == orig_win
      assert {:buffer, ^orig_buf} = closed.workspace.windows.map[orig_win].content
      assert :error = MingaEditor.State.Conversations.fetch(closed, "old-6")
    end

    @tag :tmp_dir
    test "ephemeral saved-session preview emits calm :conversation lifecycle with preview pill in AgentChatBuilder",
         %{tmp_dir: dir} do
      MingaAgent.SessionStore.save(
        %{
          id: "calm-preview",
          timestamp: "2026-12-27T11:00:00Z",
          last_message_at: "2026-12-27T11:00:00Z",
          title: "Calm preview session",
          model_name: "claude-sonnet-4-6",
          provider_name: "native",
          messages: [{:user, "Hello"}, {:assistant, "World"}],
          continuation: MingaAgent.Session.Continuation.new(),
          usage: MingaAgent.TurnUsage.new()
        },
        dir
      )

      now = DateTime.to_unix(~U[2026-12-27 12:00:00Z], :millisecond)

      state =
        MingaEditor.RenderPipeline.TestHelpers.base_state(content: "code\n")
        |> SessionsSidebarWorkflow.open(config_dir: dir, now: now)
        |> SessionsSidebarWorkflow.run(:sessions_peek, config_dir: dir, now: now)

      assert {:ok,
              %MingaEditor.State.Conversation{session: nil, ui: %{chat_lifecycle: :unavailable}}} =
               MingaEditor.State.Conversations.fetch(state, "calm-preview")

      input =
        state
        |> MingaEditor.RenderPipeline.Input.from_editor_state()
        |> MingaEditor.Layout.put()

      {_contents, _cursor, input} =
        MingaEditor.RenderPipeline.Content.build_agent_chat_content(
          input,
          MingaEditor.Layout.get(input)
        )

      emit_ctx = MingaEditor.Frontend.Emit.Context.from_input(input)
      chat = MingaEditor.RenderModel.UI.AgentChatBuilder.build(emit_ctx)
      assert chat.visible?
      assert chat.lifecycle == :conversation
      assert chat.lifecycle_headline == ""
      assert chat.draft_note == ""
      assert chat.model_pill == "Preview · ↩ to open"
    end

    @tag :tmp_dir
    test "SessionStore.load_preview/2 reads a saved record without side effects", %{tmp_dir: dir} do
      MingaAgent.SessionStore.save(
        %{
          id: "preview-only",
          timestamp: "2026-12-27T11:00:00Z",
          last_message_at: "2026-12-27T11:00:00Z",
          title: "Preview only",
          model_name: "claude-sonnet-4-6",
          provider_name: "native",
          messages: [{:user, "Hello preview"}, {:assistant, "Hi there"}],
          continuation: MingaAgent.Session.Continuation.new(),
          usage: MingaAgent.TurnUsage.new()
        },
        dir
      )

      assert {:ok,
              %{
                id: "preview-only",
                messages: [{:user, "Hello preview"}, {:assistant, "Hi there"}]
              }} =
               MingaAgent.SessionStore.load_preview("preview-only", dir)

      assert {:error, :enoent} = MingaAgent.SessionStore.load_preview("does-not-exist", dir)
    end

    test "unattached remote sessions render inline with calm preview and attach-only actions" do
      remote_pid = spawn(fn -> Process.sleep(:infinity) end)
      on_exit(fn -> if Process.alive?(remote_pid), do: Process.exit(remote_pid, :kill) end)

      now_ms = 1_700_000_000_000

      remote_sessions = [
        %{
          server_name: "prod-box",
          session_id: "rem-1",
          pid: remote_pid,
          token: "tok-1",
          details:
            {:available,
             %{
               title: "Fix deploy pipeline\nextra line",
               model_name: "claude-sonnet-4-6",
               status: :working,
               last_message_at: now_ms - 60_000
             }}
        },
        %{
          server_name: "prod-box",
          session_id: "rem-unavail",
          pid: remote_pid,
          token: "tok-2",
          details: {:unavailable, :timeout}
        }
      ]

      task_supervisor = start_supervised!({Task.Supervisor, []})

      scheduler =
        start_supervised!(
          {MingaEditor.EffectScheduler, task_supervisor: task_supervisor, observer: self()}
        )

      :ok = MingaEditor.EffectScheduler.attach(scheduler, self())

      base =
        MingaEditor.RenderPipeline.TestHelpers.base_state(
          content: "code\n",
          effect_scheduler: scheduler
        )

      opened =
        SessionsSidebarWorkflow.open(base,
          saved_sessions: [],
          remote_sessions: remote_sessions,
          now: now_ms
        )

      list =
        SessionsSidebarBuilder.build_for_editor(opened, true, saved_sessions: [], now: now_ms)

      rem_row = Enum.find(list.rows, &(&1.title == "Fix deploy pipeline"))
      assert rem_row != nil
      assert rem_row.icon == "server.rack"
      assert rem_row.subtitle == "Sonnet 4.6 · on prod-box"
      assert Enum.map(rem_row.actions, & &1.action_id) == ["act_menu"]

      unavail_row = Enum.find(list.rows, &(&1.title == "rem-unavail"))
      assert unavail_row != nil
      assert unavail_row.icon == "server.rack"
      assert unavail_row.subtitle == "Metadata unavailable · on prod-box"

      # Deduplicated when a live local conversation already owns the same session_id.
      attached_conv =
        MingaEditor.State.Conversation.new("rem-1", MingaEditor.Agent.UIState.new(nil))
        |> MingaEditor.State.Conversation.attach(remote_pid)

      with_attached = MingaEditor.State.Conversations.open(base, attached_conv)

      dedup_idx =
        SessionsSidebarBuilder.index(
          with_attached,
          SessionsSidebarWorkflow.state(opened),
          now_ms,
          [],
          remote_sessions
        )

      assert Enum.count(dedup_idx.entries, &(&1.session_id == "rem-1")) == 1

      # Moving onto the unattached remote row shows a calm ephemeral preview without attaching.
      peeked =
        SessionsSidebarWorkflow.run(opened, :sessions_peek, saved_sessions: [], now: now_ms)

      peek_id = "remote-peek:prod-box:rem-1"

      assert {:ok,
              %MingaEditor.State.Conversation{session: nil, ui: %{chat_lifecycle: :unavailable}}} =
               MingaEditor.State.Conversations.fetch(peeked, peek_id)

      input =
        peeked
        |> MingaEditor.RenderPipeline.Input.from_editor_state()
        |> MingaEditor.Layout.put()

      {_contents, _cursor, input} =
        MingaEditor.RenderPipeline.Content.build_agent_chat_content(
          input,
          MingaEditor.Layout.get(input)
        )

      emit_ctx = MingaEditor.Frontend.Emit.Context.from_input(input)
      chat = MingaEditor.RenderModel.UI.AgentChatBuilder.build(emit_ctx)
      assert chat.visible?
      assert chat.lifecycle == :conversation
      assert chat.model_pill == "Remote · ↩ to attach"

      # Act menu exposes only "Attach remote session".
      with_menu =
        SessionsSidebarWorkflow.open_act_menu(peeked, "remote:prod-box:rem-1", saved_sessions: [])

      menu = MingaEditor.Shell.Traditional.ActMenuWorkflow.current(with_menu)
      assert menu != nil

      assert Enum.map(menu.lead, fn {row, _action} -> row.label end) == [
               "Attach remote session"
             ]

      assert menu.rows == []

      # Commit clears the ephemeral peek, releases sidebar focus, and schedules remote attachment.
      committed =
        SessionsSidebarWorkflow.run(peeked, :sessions_open, saved_sessions: [], now: now_ms)

      assert SessionsSidebarWorkflow.state(committed).visible?
      refute SessionsSidebarWorkflow.state(committed).focused?
      assert :error = MingaEditor.State.Conversations.fetch(committed, peek_id)
      assert match?({{_lane, _ref}, %{key: {"rem-1", "prod-box"}}}, committed.remote.pending_open)

      closed = SessionsSidebarWorkflow.close(committed)
      assert SessionsSidebarWorkflow.state(closed).remote_sessions_cache == nil
    end

    test "clicking an unattached remote row via visit schedules remote attach and clears ephemeral peeks" do
      remote_pid = spawn(fn -> Process.sleep(:infinity) end)
      on_exit(fn -> if Process.alive?(remote_pid), do: Process.exit(remote_pid, :kill) end)
      now_ms = 1_700_000_000_000

      remote_sessions = [
        %{
          server_name: "prod-box",
          session_id: "rem-click",
          pid: remote_pid,
          token: "tok-click",
          details:
            {:available,
             %{title: "Click attach target", model_name: "claude-sonnet-4-6", status: :idle}}
        }
      ]

      task_supervisor = start_supervised!({Task.Supervisor, []})

      scheduler =
        start_supervised!(
          {MingaEditor.EffectScheduler, task_supervisor: task_supervisor, observer: self()}
        )

      :ok = MingaEditor.EffectScheduler.attach(scheduler, self())

      base =
        MingaEditor.RenderPipeline.TestHelpers.base_state(
          content: "code\n",
          effect_scheduler: scheduler
        )

      opened =
        SessionsSidebarWorkflow.open(base,
          saved_sessions: [],
          remote_sessions: remote_sessions,
          now: now_ms
        )

      peeked =
        SessionsSidebarWorkflow.run(opened, :sessions_peek, saved_sessions: [], now: now_ms)

      assert MapSet.member?(
               SessionsSidebarWorkflow.state(peeked).ephemeral_peeks,
               "remote-peek:prod-box:rem-click"
             )

      list =
        SessionsSidebarBuilder.build_for_editor(peeked, true, saved_sessions: [], now: now_ms)

      row = Enum.find(list.rows, &(&1.title == "Click attach target"))

      clicked =
        SessionsSidebarWorkflow.handle_surface_action(
          peeked,
          list.offer,
          "visit",
          row.id,
          saved_sessions: [],
          now: now_ms
        )

      assert :error =
               MingaEditor.State.Conversations.fetch(clicked, "remote-peek:prod-box:rem-click")

      assert MapSet.size(SessionsSidebarWorkflow.state(clicked).ephemeral_peeks) == 0

      assert match?(
               {{_lane, _ref}, %{key: {"rem-click", "prod-box"}}},
               clicked.remote.pending_open
             )
    end

    test "committing a cross-project preview clears ephemeral_peeks and closes other peeks" do
      now_ms = 1_700_000_000_000

      saved = [
        %{
          id: "other-peek",
          timestamp: "2026-12-27T09:00:00Z",
          last_message_at: "2026-12-27T09:00:00Z",
          title: "Other peek",
          archived?: false,
          project_path: nil
        },
        %{
          id: "cross-commit",
          timestamp: "2026-12-27T10:00:00Z",
          last_message_at: "2026-12-27T10:00:00Z",
          title: "Cross project commit",
          archived?: false,
          project_path: "/other/project"
        }
      ]

      base = MingaEditor.RenderPipeline.TestHelpers.base_state(content: "code\n")

      opened =
        SessionsSidebarWorkflow.open(base,
          saved_sessions: saved,
          remote_sessions: [],
          now: now_ms
        )
        |> SessionsSidebarWorkflow.run(:sessions_toggle_projects,
          saved_sessions: saved,
          now: now_ms
        )

      idx =
        SessionsSidebarBuilder.index(
          opened,
          SessionsSidebarWorkflow.state(opened),
          now_ms,
          saved,
          []
        )

      other_entry = Map.fetch!(idx.by_key, "session:other-peek")
      cross_entry = Map.fetch!(idx.by_key, "session:cross-commit")

      with_peeks =
        opened
        |> then(fn s ->
          conv1 =
            MingaEditor.State.Conversation.new("other-peek", MingaEditor.Agent.UIState.new(nil))

          conv2 =
            MingaEditor.State.Conversation.new("cross-commit", MingaEditor.Agent.UIState.new(nil))

          s =
            s
            |> MingaEditor.State.Conversations.open(conv1)
            |> MingaEditor.State.Conversations.open(conv2)

          shell = s.shell_runtime.state

          next_sb =
            shell
            |> MingaEditor.Shell.Traditional.State.sessions_sidebar()
            |> SessionsSidebar.record_ephemeral_peek("other-peek")
            |> SessionsSidebar.record_ephemeral_peek("cross-commit")

          next_shell = MingaEditor.Shell.Traditional.State.put_sessions_sidebar(shell, next_sb)

          %{
            s
            | shell_runtime:
                MingaEditor.Shell.Runtime.install_traditional_state(s.shell_runtime, next_shell)
          }
        end)

      assert Map.has_key?(with_peeks.conversations, other_entry.session_id)

      committed =
        SessionsSidebarWorkflow.commit_entry(with_peeks, cross_entry,
          saved_sessions: saved,
          now: now_ms
        )

      refute Map.has_key?(committed.conversations, "other-peek")

      refute MapSet.member?(
               SessionsSidebarWorkflow.state(committed).ephemeral_peeks,
               "cross-commit"
             )

      refute MapSet.member?(
               SessionsSidebarWorkflow.state(committed).ephemeral_peeks,
               "other-peek"
             )
    end

    @tag :tmp_dir
    test "previewing a legacy saved session after opening from a live local session still resolves origin for import",
         %{tmp_dir: dir} do
      live_pid = spawn(fn -> Process.sleep(:infinity) end)
      on_exit(fn -> if Process.alive?(live_pid), do: Process.exit(live_pid, :kill) end)

      base = MingaEditor.RenderPipeline.TestHelpers.base_state(content: "code\n")
      live_ui = MingaEditor.Agent.UIState.new(nil)

      live_conv =
        MingaEditor.State.Conversation.new("live-origin", live_ui)
        |> MingaEditor.State.Conversation.attach(live_pid)

      with_live =
        base
        |> MingaEditor.State.Conversations.open(live_conv)
        |> MingaEditor.State.Conversations.remember("live-origin")
        |> MingaEditor.State.Conversations.open_in_split("live-origin")

      legacy_entry = %{
        key: "session:legacy-1",
        kind: :session,
        row_id: 1,
        title: "Legacy chat",
        project: "minga",
        project_path: nil,
        cross_project?: false,
        read_only?: false,
        archived?: false,
        legacy_import?: true,
        state: :idle,
        session_id: "legacy-1",
        pid: nil,
        approval: nil,
        approval_offer: 0,
        unreviewed?: false,
        child_count: 0,
        parent_key: nil,
        depth: 0,
        subtitle: "Legacy import",
        detail: "",
        meta: "1d",
        icon: "",
        bucket: :yesterday,
        sort_at: 0
      }

      opened =
        SessionsSidebarWorkflow.open(with_live,
          config_dir: dir,
          saved_sessions: [],
          remote_sessions: []
        )

      peeked = SessionsSidebarWorkflow.peek_entry(opened, legacy_entry, config_dir: dir)
      assert MingaEditor.State.Conversations.focused_id(peeked) == "legacy-1"

      # Commit closes the peek and its window, and restores the live origin.
      committed = SessionsSidebarWorkflow.commit_entry(peeked, legacy_entry, config_dir: dir)
      refute Map.has_key?(committed.conversations, "legacy-1")

      assert MingaEditor.State.Windows.find_conversation(committed.workspace.windows, "legacy-1") ==
               nil

      assert MingaEditor.State.Conversations.focused_id(committed) == "live-origin"

      refute (committed.shell_runtime.state.notice && committed.shell_runtime.state.notice.message) ==
               "Open a local session, then reopen Sessions."
    end

    @tag :tmp_dir
    test "filtering skips project headers and Escape on an empty filter does not preview", %{
      tmp_dir: dir
    } do
      now_ms = 1_700_000_000_000

      saved = [
        %{
          id: "proj-a-1",
          timestamp: "2026-12-27T10:00:00Z",
          last_message_at: "2026-12-27T10:00:00Z",
          title: "Alpha feature",
          archived?: false,
          project_path: "/alpha"
        }
      ]

      base = MingaEditor.RenderPipeline.TestHelpers.base_state(content: "code\n")
      orig_win = base.workspace.windows.active
      orig_buf = base.workspace.buffers.active

      opened =
        SessionsSidebarWorkflow.open(base,
          config_dir: dir,
          saved_sessions: saved,
          remote_sessions: [],
          now: now_ms
        )
        |> SessionsSidebarWorkflow.run(:sessions_toggle_projects,
          saved_sessions: saved,
          now: now_ms
        )
        |> SessionsSidebarWorkflow.append_filter_char("alpha",
          saved_sessions: saved,
          now: now_ms
        )

      idx =
        SessionsSidebarBuilder.index(
          opened,
          SessionsSidebarWorkflow.state(opened),
          now_ms,
          saved,
          []
        )

      refute Enum.any?(idx.selectable_keys, &String.starts_with?(&1, "project:"))
      assert "session:proj-a-1" in idx.selectable_keys

      # Open filter and press Escape while query is empty: should NOT preview or change main pane.
      clean_open =
        SessionsSidebarWorkflow.open(base,
          config_dir: dir,
          saved_sessions: saved,
          remote_sessions: [],
          now: now_ms
        )
        |> SessionsSidebarWorkflow.run(:sessions_filter, saved_sessions: saved, now: now_ms)

      after_esc =
        SessionsSidebarWorkflow.run(clean_open, :sessions_escape,
          saved_sessions: saved,
          now: now_ms
        )

      refute SessionsSidebarWorkflow.state(after_esc).filter_open?
      refute SessionsSidebarWorkflow.state(after_esc).previewed?
      assert after_esc.workspace.windows.active == orig_win
      assert {:buffer, ^orig_buf} = after_esc.workspace.windows.map[orig_win].content
    end

    @tag :tmp_dir
    test "committing a saved session opened with custom config_dir passes session_store_dir", %{
      tmp_dir: dir
    } do
      now_ms = 1_700_000_000_000

      MingaAgent.SessionStore.save(
        %{
          id: "custom-dir-save",
          timestamp: "2026-12-27T11:00:00Z",
          last_message_at: "2026-12-27T11:00:00Z",
          title: "Custom store session",
          model_name: "claude-sonnet-4-6",
          provider_name: "native",
          messages: [{:user, "hello"}],
          continuation: MingaAgent.Session.Continuation.new(),
          usage: MingaAgent.TurnUsage.new()
        },
        dir
      )

      task_supervisor = start_supervised!({Task.Supervisor, []})

      scheduler =
        start_supervised!(
          {MingaEditor.EffectScheduler, task_supervisor: task_supervisor, observer: self()}
        )

      :ok = MingaEditor.EffectScheduler.attach(scheduler, self())

      base =
        MingaEditor.RenderPipeline.TestHelpers.base_state(
          content: "code\n",
          effect_scheduler: scheduler
        )

      opened = SessionsSidebarWorkflow.open(base, config_dir: dir, now: now_ms)
      assert SessionsSidebarWorkflow.state(opened).config_dir == dir

      peeked = SessionsSidebarWorkflow.run(opened, :sessions_peek, now: now_ms)
      committed = SessionsSidebarWorkflow.run(peeked, :sessions_open, now: now_ms)
      refute SessionsSidebarWorkflow.state(committed).focused?
      assert {:ok, _} = MingaEditor.State.Conversations.fetch(committed, "custom-dir-save")
    end

    @tag :tmp_dir
    test "refocusing an already visible sidebar after commit captures a fresh origin so q restores the committed chat",
         %{tmp_dir: dir} do
      live_a = spawn(fn -> Process.sleep(:infinity) end)
      on_exit(fn -> if Process.alive?(live_a), do: Process.exit(live_a, :kill) end)

      MingaAgent.SessionStore.save(
        %{
          id: "chat-b",
          timestamp: "2026-12-27T11:00:00Z",
          last_message_at: "2026-12-27T11:00:00Z",
          title: "Chat B",
          model_name: "claude-sonnet-4-6",
          provider_name: "native",
          messages: [{:user, "hello B"}],
          continuation: MingaAgent.Session.Continuation.new(),
          usage: MingaAgent.TurnUsage.new()
        },
        dir
      )

      now_ms = 1_700_000_000_000

      conv_a =
        MingaEditor.State.Conversation.new("chat-a", MingaEditor.Agent.UIState.new(nil))
        |> MingaEditor.State.Conversation.attach(live_a)

      base =
        MingaEditor.RenderPipeline.TestHelpers.base_state(content: "code\n")
        |> MingaEditor.State.Conversations.open(conv_a)
        |> MingaEditor.State.Conversations.remember("chat-a")

      saved_b = [
        %{
          id: "chat-b",
          timestamp: "2026-12-27T11:00:00Z",
          last_message_at: "2026-12-27T11:00:00Z",
          title: "Chat B",
          archived?: false,
          project_path: nil
        }
      ]

      opened =
        SessionsSidebarWorkflow.open(base,
          config_dir: dir,
          saved_sessions: saved_b,
          remote_sessions: [],
          now: now_ms
        )

      idx =
        SessionsSidebarBuilder.index(
          opened,
          SessionsSidebarWorkflow.state(opened),
          now_ms,
          saved_b,
          []
        )

      entry_a = Map.fetch!(idx.by_key, "session:chat-a")
      entry_b = Map.fetch!(idx.by_key, "session:chat-b")

      committed_a =
        SessionsSidebarWorkflow.commit_entry(opened, entry_a,
          config_dir: dir,
          saved_sessions: saved_b,
          now: now_ms
        )

      assert SessionsSidebarWorkflow.state(committed_a).visible?
      refute SessionsSidebarWorkflow.state(committed_a).focused?
      assert SessionsSidebarWorkflow.state(committed_a).origin == nil
      assert MingaEditor.State.Conversations.focused_id(committed_a) == "chat-a"

      # Path 1: refocus via open/2 captures chat-a as the new origin.
      refocused =
        SessionsSidebarWorkflow.open(committed_a,
          config_dir: dir,
          saved_sessions: saved_b,
          remote_sessions: [],
          now: now_ms
        )

      assert SessionsSidebarWorkflow.state(refocused).origin.conversation_id == "chat-a"

      peeked_b =
        SessionsSidebarWorkflow.peek_entry(refocused, entry_b,
          config_dir: dir,
          saved_sessions: saved_b,
          now: now_ms
        )

      assert MingaEditor.State.Conversations.focused_id(peeked_b) == "chat-b"
      closed = SessionsSidebarWorkflow.close(peeked_b)
      assert MingaEditor.State.Conversations.focused_id(closed) == "chat-a"
      assert :error = MingaEditor.State.Conversations.fetch(closed, "chat-b")

      # Path 2: previewing directly while origin is nil also captures chat-a before switching.
      direct_peek_b =
        SessionsSidebarWorkflow.peek_entry(committed_a, entry_b,
          config_dir: dir,
          saved_sessions: saved_b,
          now: now_ms
        )

      assert SessionsSidebarWorkflow.state(direct_peek_b).origin.conversation_id == "chat-a"
      closed_direct = SessionsSidebarWorkflow.close(direct_peek_b)
      assert MingaEditor.State.Conversations.focused_id(closed_direct) == "chat-a"
      assert :error = MingaEditor.State.Conversations.fetch(closed_direct, "chat-b")
    end
  end

  describe "open in split (#6527)" do
    test "binds pane-local v and s, shows help, keeps o/RET, and leaves SPC w v / SPC w s unchanged" do
      for binding_state <- [:normal, :cua] do
        trie = Minga.Keymap.Scope.SessionsSidebar.keymap(binding_state, [])

        assert Minga.Keymap.Bindings.lookup(trie, {?v, 0}) ==
                 {:command, :sessions_open_split_vertical}

        assert Minga.Keymap.Bindings.lookup(trie, {?s, 0}) ==
                 {:command, :sessions_open_split_horizontal}

        assert Minga.Keymap.Bindings.lookup(trie, {?o, 0}) == {:command, :sessions_peek}
        assert Minga.Keymap.Bindings.lookup(trie, {13, 0}) == {:command, :sessions_open}
      end

      [{"Sessions", help_entries}] = Minga.Keymap.Scope.SessionsSidebar.help_groups(:normal)
      assert {"v", "Open selected session side by side"} in help_entries
      assert {"s", "Open selected session below"} in help_entries
      assert {"o", "Peek session in Chat"} in help_entries

      leader = Minga.Keymap.Defaults.leader_trie()

      assert Minga.Keymap.Bindings.lookup_sequence(leader, [{?w, 0}, {?v, 0}]) ==
               {:command, :split_vertical, "Vertical split"}

      assert Minga.Keymap.Bindings.lookup_sequence(leader, [{?w, 0}, {?s, 0}]) ==
               {:command, :split_horizontal, "Horizontal split"}
    end

    test "renders Open in split… footer control, compact single-Return Act Menu lead, and v/s actions",
         ctx do
      now = 1_700_000_000_000
      saved = [%{id: "split-1", title: "Split target", last_message_at: now, archived?: false}]
      opts = [saved_sessions: saved, remote_sessions: [], now: now]

      base = :sys.get_state(ctx.editor)

      empty_opened =
        SessionsSidebarWorkflow.open(base, saved_sessions: [], remote_sessions: [], now: now)

      empty_list =
        SessionsSidebarBuilder.build_for_editor(empty_opened, true,
          saved_sessions: [],
          remote_sessions: [],
          now: now
        )

      refute Enum.any?(empty_list.controls, &(&1.action_id == "open_split_menu"))

      opened = SessionsSidebarWorkflow.open(base, opts)
      list = SessionsSidebarBuilder.build_for_editor(opened, true, opts)
      split_btn = Enum.find(list.controls, &(&1.action_id == "open_split_menu"))
      assert split_btn != nil
      assert split_btn.kind == :footer
      assert split_btn.label == "Open in split…"
      assert band(split_btn.flags, StructuredList.control_disabled()) == 0

      # Row Act Menu has one Return hint on lead, v/s split rows, and descriptive Delete….
      menu_state = SessionsSidebarWorkflow.open_act_menu(opened, "session:split-1", opts)
      %TraditionalState{act_menu: menu} = Runtime.state(menu_state.shell_runtime)
      assert menu.role == :neutral
      assert [{lead_row, {:sessions_sidebar, :open}}] = menu.lead
      assert lead_row.label == "Open session"
      assert lead_row.key == "↩"
      assert lead_row.hint == ""

      row_map = Map.new(menu.rows, fn {row, action} -> {row.label, {row, action}} end)

      assert {%{key: "v", hint: ""}, {:sessions_sidebar, :open_split_vertical}} =
               row_map["Open side by side"]

      assert {%{key: "s", hint: ""}, {:sessions_sidebar, :open_split_horizontal}} =
               row_map["Open below"]

      assert {%{key: "D", detail: "Removes saved transcript", destructive?: true},
              {:sessions_sidebar, :delete}} = row_map["Delete…"]

      # Clicking Open in split… opens a neutral orientation menu for the selected row.
      split_menu_state =
        SessionsSidebarWorkflow.handle_surface_action(
          opened,
          SessionsSidebarWorkflow.state(opened).offer,
          "open_split_menu",
          list.selected_id,
          opts
        )

      %TraditionalState{act_menu: split_menu} = Runtime.state(split_menu_state.shell_runtime)
      assert split_menu.role == :neutral
      assert split_menu.lead == []

      assert Enum.map(split_menu.rows, fn {row, action} -> {row.key, row.label, action} end) == [
               {"v", "Open side by side", {:sessions_sidebar, :open_split_vertical}},
               {"s", "Open below", {:sessions_sidebar, :open_split_horizontal}}
             ]
    end

    test "opens vertical and horizontal splits without replacing the original pane, preserves cross-project read-only, and refuses a second chat pane",
         ctx do
      now = 1_700_000_000_000
      dir = Minga.Test.TempDir.create!()
      pid_a = start_sidebar_session()
      pid_b = start_sidebar_session()
      {:ok, project_root} = Minga.Project.Root.canonical_path(dir)
      other_root = Path.join(dir, "other")
      File.mkdir_p!(other_root)
      {:ok, other_canonical} = Minga.Project.Root.canonical_path(other_root)

      base =
        :sys.get_state(ctx.editor)
        |> put_in(
          [Access.key(:workspace), Access.key(:file_tree), Access.key(:project_root)],
          project_root
        )

      origin_win_id = base.workspace.windows.active
      origin_content = base.workspace.windows.map[origin_win_id].content

      conv_a =
        MingaEditor.State.Conversation.new("sess-a", MingaEditor.Agent.UIState.new())
        |> MingaEditor.State.Conversation.attach(pid_a)
        |> Map.put(:project_root, project_root)

      conv_b =
        MingaEditor.State.Conversation.new("sess-b", MingaEditor.Agent.UIState.new())
        |> MingaEditor.State.Conversation.attach(pid_b)
        |> Map.put(:project_root, other_canonical)

      base =
        base
        |> Conversations.open(conv_a)
        |> Conversations.open(conv_b)

      saved = [
        %{
          id: "sess-a",
          title: "Alpha",
          project_path: project_root,
          last_message_at: now,
          archived?: false
        },
        %{
          id: "sess-b",
          title: "Beta",
          project_path: other_root,
          last_message_at: now - 60_000,
          archived?: false
        }
      ]

      opts = [saved_sessions: saved, remote_sessions: [], now: now, config_dir: dir]
      opened = SessionsSidebarWorkflow.open(base, opts)

      # Vertical split from buffer pane keeps original pane on the left and focuses Alpha on the right.
      unarmed_ms = System.monotonic_time(:millisecond) + 1_000

      vert =
        SessionsSidebarWorkflow.run(
          opened,
          :sessions_open_split_vertical,
          Keyword.put(opts, :now_ms, unarmed_ms)
        )

      assert {:split, :vertical, {:leaf, ^origin_win_id}, {:leaf, chat_win_v}, _} =
               vert.workspace.windows.tree

      assert vert.workspace.windows.map[origin_win_id].content == origin_content
      assert vert.workspace.windows.map[chat_win_v].content == {:agent_chat, "sess-a"}
      assert vert.workspace.windows.active == chat_win_v
      assert Conversations.focused_id(vert) == "sess-a"
      refute SessionsSidebarWorkflow.focused?(vert)

      # Attempting to split Beta while Alpha chat pane is open refuses to replace Alpha and explains why.
      refused_base =
        vert
        |> SessionsSidebarWorkflow.open(opts)
        |> SessionsSidebarWorkflow.run(
          :sessions_toggle_projects,
          Keyword.put(opts, :now_ms, unarmed_ms)
        )
        |> SessionsSidebarWorkflow.open(Keyword.put(opts, :selected_key, "session:sess-b"))

      refused =
        SessionsSidebarWorkflow.run(
          refused_base,
          :sessions_open_split_horizontal,
          Keyword.put(opts, :now_ms, unarmed_ms)
        )

      assert {:split, :vertical, {:leaf, ^origin_win_id}, {:leaf, ^chat_win_v}, _} =
               refused.workspace.windows.tree

      assert refused.workspace.windows.map[chat_win_v].content == {:agent_chat, "sess-a"}
      assert Runtime.state(refused.shell_runtime).notice.message =~ "already open"

      # Horizontal split after live preview restores the buffer origin first and places Beta below, read-only.
      all_opened =
        SessionsSidebarWorkflow.run(
          opened,
          :sessions_toggle_projects,
          Keyword.put(opts, :now_ms, unarmed_ms)
        )

      idx =
        SessionsSidebarBuilder.index(
          all_opened,
          SessionsSidebarWorkflow.state(all_opened),
          now,
          saved,
          []
        )

      entry_b = Map.fetch!(idx.by_key, "session:sess-b")
      previewed_b = SessionsSidebarWorkflow.peek_entry(all_opened, entry_b, opts)
      assert SessionsSidebarWorkflow.state(previewed_b).previewed?

      horiz =
        SessionsSidebarWorkflow.run(
          previewed_b,
          :sessions_open_split_horizontal,
          Keyword.put(opts, :now_ms, unarmed_ms)
        )

      assert {:split, :horizontal, {:leaf, ^origin_win_id}, {:leaf, chat_win_h}, _} =
               horiz.workspace.windows.tree

      assert horiz.workspace.windows.map[origin_win_id].content == origin_content
      assert horiz.workspace.windows.map[chat_win_h].content == {:agent_chat, "sess-b"}
      assert horiz.workspace.windows.active == chat_win_h
      assert {:read_only, notice} = SessionsSidebarWorkflow.read_only_peek_notice(horiz)
      assert notice =~ "other"
      assert Runtime.state(horiz.shell_runtime).notice.message =~ "Read-only peek"

      # Remote unattached session explains why it cannot be split yet.
      remote_entry = %{
        key: "remote:box:r1",
        kind: :session,
        row_id: 1,
        title: "Remote",
        project: "box",
        project_path: nil,
        cross_project?: false,
        read_only?: false,
        archived?: false,
        remote_unattached?: true,
        state: :idle,
        session_id: "r1",
        pid: nil,
        approval: nil,
        approval_offer: 0,
        unreviewed?: false,
        child_count: 0,
        parent_key: nil,
        depth: 0,
        subtitle: "",
        detail: "",
        meta: "",
        icon: "",
        bucket: :today,
        sort_at: now
      }

      remote_refused =
        SessionsSidebarWorkflow.open_in_split(opened, remote_entry, :vertical, opts)

      assert Runtime.state(remote_refused.shell_runtime).notice.message =~
               "Attach this remote session"
    end

    test "stale live recall session refuses before mutating windows, peeks, or origin", ctx do
      now = 1_700_000_000_000
      dir = Minga.Test.TempDir.create!()
      {:ok, project_root} = Minga.Project.Root.canonical_path(dir)
      pid_live = start_sidebar_session()
      pid_stale = start_sidebar_session()

      base =
        :sys.get_state(ctx.editor)
        |> put_in(
          [Access.key(:workspace), Access.key(:file_tree), Access.key(:project_root)],
          project_root
        )

      origin_win_id = base.workspace.windows.active
      original_tree = base.workspace.windows.tree

      conv =
        MingaEditor.State.Conversation.new("sess-stale", MingaEditor.Agent.UIState.new())
        |> MingaEditor.State.Conversation.attach(pid_live)
        |> Map.put(:project_root, project_root)

      base = Conversations.open(base, conv)

      saved = [
        %{
          id: "sess-stale",
          title: "Stale target",
          project_path: project_root,
          last_message_at: now,
          archived?: false
        }
      ]

      opts = [saved_sessions: saved, remote_sessions: [], now: now, config_dir: dir]
      opened = SessionsSidebarWorkflow.open(base, opts)
      original_origin = SessionsSidebarWorkflow.state(opened).origin

      stale_entry = %{
        key: "session:sess-stale",
        kind: :session,
        row_id: 1,
        title: "Stale target",
        project: Path.basename(project_root),
        project_path: project_root,
        cross_project?: false,
        read_only?: false,
        archived?: false,
        state: :idle,
        session_id: "sess-stale",
        pid: pid_stale,
        approval: nil,
        approval_offer: 0,
        unreviewed?: false,
        child_count: 0,
        parent_key: nil,
        depth: 0,
        subtitle: "",
        detail: "",
        meta: "",
        icon: "",
        bucket: :today,
        sort_at: now
      }

      refused = SessionsSidebarWorkflow.open_in_split(opened, stale_entry, :vertical, opts)
      assert refused.workspace.windows.tree == original_tree
      assert refused.workspace.windows.active == origin_win_id
      assert SessionsSidebarWorkflow.state(refused).origin == original_origin

      assert Runtime.state(refused.shell_runtime).notice.message ==
               "Session changed. Reopen Sessions."
    end

    test "builder and workflow agree on first session fallback when selected_key is nil or stale over a header",
         ctx do
      now = 1_700_000_000_000
      dir = Minga.Test.TempDir.create!()
      {:ok, project_root} = Minga.Project.Root.canonical_path(dir)
      pid = start_sidebar_session()

      base =
        :sys.get_state(ctx.editor)
        |> put_in(
          [Access.key(:workspace), Access.key(:file_tree), Access.key(:project_root)],
          project_root
        )

      conv =
        MingaEditor.State.Conversation.new("sess-1", MingaEditor.Agent.UIState.new())
        |> MingaEditor.State.Conversation.attach(pid)
        |> Map.put(:project_root, project_root)

      base = Conversations.open(base, conv)

      saved = [
        %{
          id: "sess-1",
          title: "First session",
          project_path: project_root,
          last_message_at: now,
          archived?: false
        }
      ]

      opts = [saved_sessions: saved, remote_sessions: [], now: now, config_dir: dir]

      # All-projects view puts a selectable project header first before the first session row.
      opened =
        base
        |> SessionsSidebarWorkflow.open(Keyword.put(opts, :selected_key, nil))
        |> SessionsSidebarWorkflow.run(
          :sessions_toggle_projects,
          Keyword.put(opts, :now_ms, System.monotonic_time(:millisecond) + 1_000)
        )

      # Force stale selected_key so both builder and workflow exercise the fallback branch.
      stale_sidebar =
        opened
        |> SessionsSidebarWorkflow.state()
        |> SessionsSidebar.select("session:missing")

      stale_state = %{
        opened
        | shell_runtime:
            Runtime.install_traditional_state(
              opened.shell_runtime,
              TraditionalState.put_sessions_sidebar(
                Runtime.state(opened.shell_runtime),
                stale_sidebar
              )
            )
      }

      idx =
        SessionsSidebarBuilder.index(
          stale_state,
          SessionsSidebarWorkflow.state(stale_state),
          now,
          saved,
          []
        )

      assert hd(idx.entries).kind == :project_header
      list = SessionsSidebarBuilder.build_for_editor(stale_state, true, opts)
      selected_row = Enum.find(list.rows, &(&1.id == list.selected_id))
      assert selected_row.title == "First session"

      split_btn = Enum.find(list.controls, &(&1.action_id == "open_split_menu"))
      assert band(split_btn.flags, StructuredList.control_disabled()) == 0

      unarmed_ms = System.monotonic_time(:millisecond) + 1_000

      split_state =
        SessionsSidebarWorkflow.run(
          stale_state,
          :sessions_open_split_vertical,
          Keyword.put(opts, :now_ms, unarmed_ms)
        )

      assert Conversations.focused_id(split_state) == "sess-1"
    end

    test "reorients an already-open chat split and explains when it cannot reorient", ctx do
      now = 1_700_000_000_000
      dir = Minga.Test.TempDir.create!()
      {:ok, project_root} = Minga.Project.Root.canonical_path(dir)
      pid = start_sidebar_session()

      base =
        :sys.get_state(ctx.editor)
        |> put_in(
          [Access.key(:workspace), Access.key(:file_tree), Access.key(:project_root)],
          project_root
        )

      origin_win_id = base.workspace.windows.active
      origin_content = base.workspace.windows.map[origin_win_id].content

      conv =
        MingaEditor.State.Conversation.new("sess-a", MingaEditor.Agent.UIState.new())
        |> MingaEditor.State.Conversation.attach(pid)
        |> Map.put(:project_root, project_root)

      base = Conversations.open(base, conv)

      saved = [
        %{
          id: "sess-a",
          title: "Alpha",
          project_path: project_root,
          last_message_at: now,
          archived?: false
        }
      ]

      opts = [saved_sessions: saved, remote_sessions: [], now: now, config_dir: dir]
      unarmed_ms = System.monotonic_time(:millisecond) + 1_000

      vert =
        base
        |> SessionsSidebarWorkflow.open(opts)
        |> SessionsSidebarWorkflow.run(
          :sessions_open_split_vertical,
          Keyword.put(opts, :now_ms, unarmed_ms)
        )

      assert {:split, :vertical, {:leaf, ^origin_win_id}, {:leaf, chat_win}, _} =
               vert.workspace.windows.tree

      # Reopen Sessions with the chat already open side by side and ask for Open below.
      horiz =
        vert
        |> SessionsSidebarWorkflow.open(Keyword.put(opts, :selected_key, "session:sess-a"))
        |> SessionsSidebarWorkflow.run(
          :sessions_open_split_horizontal,
          Keyword.put(opts, :now_ms, unarmed_ms)
        )

      assert {:split, :horizontal, {:leaf, ^origin_win_id}, {:leaf, ^chat_win}, 0} =
               horiz.workspace.windows.tree

      assert horiz.workspace.windows.map[origin_win_id].content == origin_content
      assert horiz.workspace.windows.map[chat_win].content == {:agent_chat, "sess-a"}
      assert horiz.workspace.windows.active == chat_win
      assert Conversations.focused_id(horiz) == "sess-a"
      refute SessionsSidebarWorkflow.focused?(horiz)

      # Reverse: Open side by side flips back to vertical without replacing panes.
      back_vert =
        horiz
        |> SessionsSidebarWorkflow.open(Keyword.put(opts, :selected_key, "session:sess-a"))
        |> SessionsSidebarWorkflow.run(
          :sessions_open_split_vertical,
          Keyword.put(opts, :now_ms, unarmed_ms)
        )

      assert {:split, :vertical, {:leaf, ^origin_win_id}, {:leaf, ^chat_win}, 0} =
               back_vert.workspace.windows.tree

      assert back_vert.workspace.windows.map[origin_win_id].content == origin_content
      assert back_vert.workspace.windows.map[chat_win].content == {:agent_chat, "sess-a"}
      assert back_vert.workspace.windows.active == chat_win

      # Solo chat pane explains why it cannot be split instead of silently focusing.
      solo_windows =
        back_vert.workspace.windows
        |> MingaEditor.State.Windows.set_tree({:leaf, chat_win})
        |> Map.put(:map, %{chat_win => back_vert.workspace.windows.map[chat_win]})
        |> Map.put(:active, chat_win)

      solo_base =
        Map.update!(
          back_vert,
          :workspace,
          &MingaEditor.Session.State.set_windows(&1, solo_windows)
        )
        |> SessionsSidebarWorkflow.open(Keyword.put(opts, :selected_key, "session:sess-a"))

      solo_refused =
        SessionsSidebarWorkflow.run(
          solo_base,
          :sessions_open_split_horizontal,
          Keyword.put(opts, :now_ms, unarmed_ms)
        )

      assert solo_refused.workspace.windows.tree == {:leaf, chat_win}
      assert SessionsSidebarWorkflow.focused?(solo_refused)
      assert Runtime.state(solo_refused.shell_runtime).notice.message =~ "only open pane"
      assert Runtime.state(solo_refused.shell_runtime).notice.message =~ "below"
    end

    test "previewing Beta over Alpha and choosing Open below refuses and keeps Alpha after closing Sessions",
         ctx do
      now = 1_700_000_000_000
      dir = Minga.Test.TempDir.create!()
      {:ok, project_root} = Minga.Project.Root.canonical_path(dir)
      pid_a = start_sidebar_session()
      pid_b = start_sidebar_session()

      base =
        :sys.get_state(ctx.editor)
        |> put_in(
          [Access.key(:workspace), Access.key(:file_tree), Access.key(:project_root)],
          project_root
        )

      origin_win_id = base.workspace.windows.active
      origin_content = base.workspace.windows.map[origin_win_id].content

      conv_a =
        MingaEditor.State.Conversation.new("sess-a", MingaEditor.Agent.UIState.new())
        |> MingaEditor.State.Conversation.attach(pid_a)
        |> Map.put(:project_root, project_root)

      conv_b =
        MingaEditor.State.Conversation.new("sess-b", MingaEditor.Agent.UIState.new())
        |> MingaEditor.State.Conversation.attach(pid_b)
        |> Map.put(:project_root, project_root)

      base =
        base
        |> Conversations.open(conv_a)
        |> Conversations.open(conv_b)

      saved = [
        %{
          id: "sess-a",
          title: "Alpha",
          project_path: project_root,
          last_message_at: now,
          archived?: false
        },
        %{
          id: "sess-b",
          title: "Beta",
          project_path: project_root,
          last_message_at: now - 1_000,
          archived?: false
        }
      ]

      opts = [saved_sessions: saved, remote_sessions: [], now: now, config_dir: dir]
      unarmed_ms = System.monotonic_time(:millisecond) + 1_000

      # Case 1: Alpha open in a vertical split with a buffer, preview Beta over Alpha, choose Open below.
      split_alpha =
        base
        |> SessionsSidebarWorkflow.open(Keyword.put(opts, :selected_key, "session:sess-a"))
        |> SessionsSidebarWorkflow.run(
          :sessions_open_split_vertical,
          Keyword.put(opts, :now_ms, unarmed_ms)
        )

      assert {:split, :vertical, {:leaf, ^origin_win_id}, {:leaf, chat_win}, _} =
               split_alpha.workspace.windows.tree

      opened = SessionsSidebarWorkflow.open(split_alpha, opts)

      idx =
        SessionsSidebarBuilder.index(
          opened,
          SessionsSidebarWorkflow.state(opened),
          now,
          saved,
          []
        )

      entry_b = Map.fetch!(idx.by_key, "session:sess-b")
      previewed_b = SessionsSidebarWorkflow.peek_entry(opened, entry_b, opts)
      assert SessionsSidebarWorkflow.state(previewed_b).previewed?

      assert {_preview_win, _} =
               MingaEditor.State.Windows.find_conversation(
                 previewed_b.workspace.windows,
                 "sess-b"
               )

      refused =
        SessionsSidebarWorkflow.run(
          previewed_b,
          :sessions_open_split_horizontal,
          Keyword.put(opts, :now_ms, unarmed_ms)
        )

      assert {:split, :vertical, {:leaf, ^origin_win_id}, {:leaf, restored_chat_win}, _} =
               refused.workspace.windows.tree

      assert refused.workspace.windows.map[origin_win_id].content == origin_content
      assert refused.workspace.windows.map[restored_chat_win].content == {:agent_chat, "sess-a"}

      assert MingaEditor.State.Windows.find_conversation(refused.workspace.windows, "sess-b") ==
               nil

      assert Runtime.state(refused.shell_runtime).notice.message ==
               "Cannot open another chat in a split while a chat pane is already open."

      closed = SessionsSidebarWorkflow.close(refused)

      assert {:split, :vertical, {:leaf, ^origin_win_id}, {:leaf, ^restored_chat_win}, _} =
               closed.workspace.windows.tree

      assert closed.workspace.windows.map[restored_chat_win].content == {:agent_chat, "sess-a"}
      assert Conversations.focused_id(closed) == "sess-a"

      # Case 2: Alpha open as solo chat pane, preview Beta over Alpha, choose Open below.
      solo_windows =
        split_alpha.workspace.windows
        |> MingaEditor.State.Windows.set_tree({:leaf, chat_win})
        |> Map.put(:map, %{chat_win => split_alpha.workspace.windows.map[chat_win]})
        |> Map.put(:active, chat_win)

      solo_alpha =
        Map.update!(
          split_alpha,
          :workspace,
          &MingaEditor.Session.State.set_windows(&1, solo_windows)
        )

      solo_opened = SessionsSidebarWorkflow.open(solo_alpha, opts)
      solo_previewed_b = SessionsSidebarWorkflow.peek_entry(solo_opened, entry_b, opts)

      assert {_solo_preview_win, _} =
               MingaEditor.State.Windows.find_conversation(
                 solo_previewed_b.workspace.windows,
                 "sess-b"
               )

      solo_refused =
        SessionsSidebarWorkflow.run(
          solo_previewed_b,
          :sessions_open_split_horizontal,
          Keyword.put(opts, :now_ms, unarmed_ms)
        )

      assert {:leaf, solo_restored_win} = solo_refused.workspace.windows.tree

      assert solo_refused.workspace.windows.map[solo_restored_win].content ==
               {:agent_chat, "sess-a"}

      assert MingaEditor.State.Windows.find_conversation(solo_refused.workspace.windows, "sess-b") ==
               nil

      assert Runtime.state(solo_refused.shell_runtime).notice.message ==
               "Cannot open another chat in a split while a chat pane is already open."

      solo_closed = SessionsSidebarWorkflow.close(solo_refused)
      assert solo_closed.workspace.windows.tree == {:leaf, solo_restored_win}

      assert solo_closed.workspace.windows.map[solo_restored_win].content ==
               {:agent_chat, "sess-a"}

      assert Conversations.focused_id(solo_closed) == "sess-a"
    end

    test "Open below clears fills_editor on a full-editor chat so both panes are visible", ctx do
      now = 1_700_000_000_000
      dir = Minga.Test.TempDir.create!()
      {:ok, project_root} = Minga.Project.Root.canonical_path(dir)
      pid = start_sidebar_session()

      base =
        :sys.get_state(ctx.editor)
        |> put_in(
          [Access.key(:workspace), Access.key(:file_tree), Access.key(:project_root)],
          project_root
        )

      origin_win_id = base.workspace.windows.active
      origin_content = base.workspace.windows.map[origin_win_id].content

      conv =
        MingaEditor.State.Conversation.new("sess-a", MingaEditor.Agent.UIState.new())
        |> MingaEditor.State.Conversation.attach(pid)
        |> Map.put(:project_root, project_root)

      base = Conversations.open(base, conv)

      saved = [
        %{
          id: "sess-a",
          title: "Alpha",
          project_path: project_root,
          last_message_at: now,
          archived?: false
        }
      ]

      opts = [saved_sessions: saved, remote_sessions: [], now: now, config_dir: dir]
      unarmed_ms = System.monotonic_time(:millisecond) + 1_000

      # Open Alpha side by side with a file, then mark Alpha as filling the editor (like SPC a n).
      split_state =
        base
        |> SessionsSidebarWorkflow.open(opts)
        |> SessionsSidebarWorkflow.run(
          :sessions_open_split_vertical,
          Keyword.put(opts, :now_ms, unarmed_ms)
        )

      assert {:split, :vertical, {:leaf, ^origin_win_id}, {:leaf, chat_win}, _} =
               split_state.workspace.windows.tree

      filled_windows =
        MingaEditor.State.Windows.fill_editor(split_state.workspace.windows, chat_win)

      filled_state =
        Map.update!(
          split_state,
          :workspace,
          &MingaEditor.Session.State.set_windows(&1, filled_windows)
        )

      assert MingaEditor.State.Windows.visible_tree(filled_state.workspace.windows) ==
               {:leaf, chat_win}

      # Choosing Open below clears fills_editor and shows both panes stacked.
      horiz =
        filled_state
        |> SessionsSidebarWorkflow.open(Keyword.put(opts, :selected_key, "session:sess-a"))
        |> SessionsSidebarWorkflow.run(
          :sessions_open_split_horizontal,
          Keyword.put(opts, :now_ms, unarmed_ms)
        )

      assert {:split, :horizontal, {:leaf, ^origin_win_id}, {:leaf, ^chat_win}, 0} =
               horiz.workspace.windows.tree

      assert MingaEditor.State.Windows.visible_tree(horiz.workspace.windows) ==
               {:split, :horizontal, {:leaf, origin_win_id}, {:leaf, chat_win}, 0}

      refute horiz.workspace.windows.map[chat_win].fills_editor
      assert horiz.workspace.windows.map[origin_win_id].content == origin_content
      assert horiz.workspace.windows.map[chat_win].content == {:agent_chat, "sess-a"}
      assert horiz.workspace.windows.active == chat_win

      # Same when already horizontally oriented in the underlying tree while filling the editor.
      horiz_filled_windows =
        MingaEditor.State.Windows.fill_editor(horiz.workspace.windows, chat_win)

      horiz_filled =
        Map.update!(
          horiz,
          :workspace,
          &MingaEditor.Session.State.set_windows(&1, horiz_filled_windows)
        )

      assert MingaEditor.State.Windows.visible_tree(horiz_filled.workspace.windows) ==
               {:leaf, chat_win}

      tiled_again =
        horiz_filled
        |> SessionsSidebarWorkflow.open(Keyword.put(opts, :selected_key, "session:sess-a"))
        |> SessionsSidebarWorkflow.run(
          :sessions_open_split_horizontal,
          Keyword.put(opts, :now_ms, unarmed_ms)
        )

      assert MingaEditor.State.Windows.visible_tree(tiled_again.workspace.windows) ==
               {:split, :horizontal, {:leaf, origin_win_id}, {:leaf, chat_win}, 0}

      refute tiled_again.workspace.windows.map[chat_win].fills_editor
    end

    test "refusing a split after previewing Beta over a horizontal Alpha keeps Alpha below the file",
         ctx do
      now = 1_700_000_000_000
      dir = Minga.Test.TempDir.create!()
      {:ok, project_root} = Minga.Project.Root.canonical_path(dir)
      pid_a = start_sidebar_session()
      pid_b = start_sidebar_session()

      base =
        :sys.get_state(ctx.editor)
        |> put_in(
          [Access.key(:workspace), Access.key(:file_tree), Access.key(:project_root)],
          project_root
        )

      origin_win_id = base.workspace.windows.active
      origin_content = base.workspace.windows.map[origin_win_id].content

      conv_a =
        MingaEditor.State.Conversation.new("sess-a", MingaEditor.Agent.UIState.new())
        |> MingaEditor.State.Conversation.attach(pid_a)
        |> Map.put(:project_root, project_root)

      conv_b =
        MingaEditor.State.Conversation.new("sess-b", MingaEditor.Agent.UIState.new())
        |> MingaEditor.State.Conversation.attach(pid_b)
        |> Map.put(:project_root, project_root)

      base =
        base
        |> Conversations.open(conv_a)
        |> Conversations.open(conv_b)

      saved = [
        %{
          id: "sess-a",
          title: "Alpha",
          project_path: project_root,
          last_message_at: now,
          archived?: false
        },
        %{
          id: "sess-b",
          title: "Beta",
          project_path: project_root,
          last_message_at: now - 1_000,
          archived?: false
        }
      ]

      opts = [saved_sessions: saved, remote_sessions: [], now: now, config_dir: dir]
      unarmed_ms = System.monotonic_time(:millisecond) + 1_000

      # Open Alpha BELOW the file (horizontal split).
      horiz_alpha =
        base
        |> SessionsSidebarWorkflow.open(Keyword.put(opts, :selected_key, "session:sess-a"))
        |> SessionsSidebarWorkflow.run(
          :sessions_open_split_horizontal,
          Keyword.put(opts, :now_ms, unarmed_ms)
        )

      assert {:split, :horizontal, {:leaf, ^origin_win_id}, {:leaf, _chat_win}, 0} =
               horiz_alpha.workspace.windows.tree

      opened = SessionsSidebarWorkflow.open(horiz_alpha, opts)

      idx =
        SessionsSidebarBuilder.index(
          opened,
          SessionsSidebarWorkflow.state(opened),
          now,
          saved,
          []
        )

      entry_b = Map.fetch!(idx.by_key, "session:sess-b")
      previewed_b = SessionsSidebarWorkflow.peek_entry(opened, entry_b, opts)
      assert SessionsSidebarWorkflow.state(previewed_b).previewed?

      refused =
        SessionsSidebarWorkflow.run(
          previewed_b,
          :sessions_open_split_horizontal,
          Keyword.put(opts, :now_ms, unarmed_ms)
        )

      assert {:split, :horizontal, {:leaf, ^origin_win_id}, {:leaf, restored_chat_win}, 0} =
               refused.workspace.windows.tree

      assert refused.workspace.windows.map[origin_win_id].content == origin_content
      assert refused.workspace.windows.map[restored_chat_win].content == {:agent_chat, "sess-a"}

      assert Runtime.state(refused.shell_runtime).notice.message ==
               "Cannot open another chat in a split while a chat pane is already open."

      closed = SessionsSidebarWorkflow.close(refused)

      assert {:split, :horizontal, {:leaf, ^origin_win_id}, {:leaf, ^restored_chat_win}, 0} =
               closed.workspace.windows.tree

      assert closed.workspace.windows.map[restored_chat_win].content == {:agent_chat, "sess-a"}
      assert Conversations.focused_id(closed) == "sess-a"
    end

    test "refusing a split with two files keeps Alpha attached below the left file", ctx do
      now = 1_700_000_000_000
      dir = Minga.Test.TempDir.create!()
      {:ok, project_root} = Minga.Project.Root.canonical_path(dir)
      pid_a = start_sidebar_session()
      pid_b = start_sidebar_session()

      base =
        :sys.get_state(ctx.editor)
        |> put_in(
          [Access.key(:workspace), Access.key(:file_tree), Access.key(:project_root)],
          project_root
        )

      left_win_id = base.workspace.windows.active
      left_content = base.workspace.windows.map[left_win_id].content

      {right_win_id, windows_with_right} =
        MingaEditor.State.Windows.allocate_id(base.workspace.windows)

      right_win = MingaEditor.Window.new(right_win_id, elem(left_content, 1), 24, 80)

      {:ok, two_file_tree} =
        MingaEditor.WindowTree.split(
          windows_with_right.tree,
          left_win_id,
          :vertical,
          right_win_id,
          :after
        )

      windows_two_files =
        windows_with_right
        |> MingaEditor.State.Windows.set_tree(two_file_tree)
        |> MingaEditor.State.Windows.add_window(right_win)
        |> MingaEditor.State.Windows.set_active(left_win_id)

      conv_a =
        MingaEditor.State.Conversation.new("sess-a", MingaEditor.Agent.UIState.new())
        |> MingaEditor.State.Conversation.attach(pid_a)
        |> Map.put(:project_root, project_root)

      conv_b =
        MingaEditor.State.Conversation.new("sess-b", MingaEditor.Agent.UIState.new())
        |> MingaEditor.State.Conversation.attach(pid_b)
        |> Map.put(:project_root, project_root)

      base =
        base
        |> Map.update!(
          :workspace,
          &MingaEditor.Session.State.set_windows(&1, windows_two_files)
        )
        |> Conversations.open(conv_a)
        |> Conversations.open(conv_b)

      saved = [
        %{
          id: "sess-a",
          title: "Alpha",
          project_path: project_root,
          last_message_at: now,
          archived?: false
        },
        %{
          id: "sess-b",
          title: "Beta",
          project_path: project_root,
          last_message_at: now - 1_000,
          archived?: false
        }
      ]

      opts = [saved_sessions: saved, remote_sessions: [], now: now, config_dir: dir]
      unarmed_ms = System.monotonic_time(:millisecond) + 1_000

      # Open Alpha below the LEFT file.
      with_alpha =
        base
        |> SessionsSidebarWorkflow.open(Keyword.put(opts, :selected_key, "session:sess-a"))
        |> SessionsSidebarWorkflow.run(
          :sessions_open_split_horizontal,
          Keyword.put(opts, :now_ms, unarmed_ms)
        )

      assert {:split, :vertical,
              {:split, :horizontal, {:leaf, ^left_win_id}, {:leaf, _alpha_win}, 0},
              {:leaf, ^right_win_id}, 0} = with_alpha.workspace.windows.tree

      # Focus the RIGHT file, open Sessions, preview Beta, and choose Open below for Beta.
      {:ok, right_focused} = MingaEditor.WindowFocus.focus_result(with_alpha, right_win_id)
      opened = SessionsSidebarWorkflow.open(right_focused, opts)

      idx =
        SessionsSidebarBuilder.index(
          opened,
          SessionsSidebarWorkflow.state(opened),
          now,
          saved,
          []
        )

      entry_b = Map.fetch!(idx.by_key, "session:sess-b")
      previewed_b = SessionsSidebarWorkflow.peek_entry(opened, entry_b, opts)
      assert SessionsSidebarWorkflow.state(previewed_b).previewed?

      refused =
        SessionsSidebarWorkflow.run(
          previewed_b,
          :sessions_open_split_horizontal,
          Keyword.put(opts, :now_ms, unarmed_ms)
        )

      assert {:split, :vertical,
              {:split, :horizontal, {:leaf, ^left_win_id}, {:leaf, restored_alpha_win}, 0},
              {:leaf, ^right_win_id}, 0} = refused.workspace.windows.tree

      assert refused.workspace.windows.map[restored_alpha_win].content == {:agent_chat, "sess-a"}
      assert refused.workspace.windows.map[restored_alpha_win].launched_from == left_win_id
      assert refused.workspace.windows.active == right_win_id

      assert Runtime.state(refused.shell_runtime).notice.message ==
               "Cannot open another chat in a split while a chat pane is already open."

      closed = SessionsSidebarWorkflow.close(refused)

      assert {:split, :vertical,
              {:split, :horizontal, {:leaf, ^left_win_id}, {:leaf, ^restored_alpha_win}, 0},
              {:leaf, ^right_win_id}, 0} = closed.workspace.windows.tree

      assert closed.workspace.windows.map[restored_alpha_win].content == {:agent_chat, "sess-a"}
      assert closed.workspace.windows.active == right_win_id
    end
  end

  @tag :state_only
  test "header shows Sessions without a fake minga project name when no project is active" do
    now = System.os_time(:millisecond)

    no_project =
      MingaEditor.RenderPipeline.TestHelpers.base_state(rendering: :disabled)
      |> SessionsSidebarWorkflow.open(now: now, saved_sessions: [], remote_sessions: [])

    list = SessionsSidebarBuilder.build_for_editor(no_project, true, now: now)
    assert list.title == "Sessions"
    assert list.subtitle == ""

    browsing_only =
      no_project
      |> Map.update!(:workspace, fn ws ->
        MingaEditor.Session.State.set_file_tree(ws, %MingaEditor.State.FileTree{
          project_root: "/work/some-dir",
          browsing_only?: true
        })
      end)

    browsing_list = SessionsSidebarBuilder.build_for_editor(browsing_only, true, now: now)
    assert browsing_list.title == "Sessions"
    assert browsing_list.subtitle == ""

    with_project =
      no_project
      |> Map.update!(:workspace, fn ws ->
        MingaEditor.Session.State.set_file_tree(ws, %MingaEditor.State.FileTree{
          project_root: "/work/my-app"
        })
      end)

    project_list = SessionsSidebarBuilder.build_for_editor(with_project, true, now: now)
    assert project_list.title == "my-app"
    assert project_list.subtitle == "· Sessions"
  end

  @tag :state_only
  @tag :tmp_dir
  test "clicking new_session while peeking a scratch or other-project chat clears peek state and roots in active project",
       %{tmp_dir: tmp_dir} do
    now = System.os_time(:millisecond)
    active_project = Path.join(tmp_dir, "active-project")
    other_project = Path.join(tmp_dir, "other-project")
    File.mkdir_p!(Path.join(active_project, ".git"))
    File.mkdir_p!(Path.join(other_project, ".git"))
    {:ok, active_canonical} = Minga.Project.Root.canonical_path(active_project)
    {:ok, other_canonical} = Minga.Project.Root.canonical_path(other_project)

    test_pid = self()

    manager =
      spawn_link(fn ->
        receive do
          {:"$gen_call", _from, {:start_session, opts}} ->
            send(test_pid, {:start_requested, opts})
            receive(do: (:never -> :ok))
        end
      end)

    ephemeral_ui = MingaEditor.Agent.UIState.new()

    ephemeral_conv =
      MingaEditor.State.Conversation.new("peek-other", ephemeral_ui)
      |> MingaEditor.State.Conversation.pin_launch_folder(
        MingaAgent.WorkingFolder.pin_launch(MingaAgent.WorkingFolder.at(other_canonical))
      )

    base = MingaEditor.RenderPipeline.TestHelpers.base_state(rendering: :disabled)
    connection = MingaEditor.State.AgentConnection.new(Minga.Test.StubProvider)

    state0 =
      %{base | agent_connection: %{connection | session_manager: manager}}
      |> Map.update!(:workspace, fn ws ->
        MingaEditor.Session.State.set_file_tree(ws, %MingaEditor.State.FileTree{
          project_root: active_canonical,
          original_root: active_canonical,
          browsing_only?: false
        })
      end)
      |> MingaEditor.State.Conversations.open(ephemeral_conv)
      |> MingaEditor.State.Conversations.remember("peek-other")
      |> MingaEditor.State.Conversations.open_in_split("peek-other")
      |> SessionsSidebarWorkflow.open(now: now, saved_sessions: [], remote_sessions: [])

    state_peeking =
      update_in(state0.shell_runtime.state, fn shell ->
        sidebar =
          shell
          |> TraditionalState.sessions_sidebar()
          |> SessionsSidebar.record_ephemeral_peek("peek-other")
          |> SessionsSidebar.set_peeking(
            "session:peek-other",
            Path.basename(other_canonical),
            "peek-other"
          )

        TraditionalState.put_sessions_sidebar(shell, sidebar)
      end)

    list = SessionsSidebarBuilder.build_for_editor(state_peeking, true, now: now)

    started =
      SessionsSidebarWorkflow.handle_surface_action(
        state_peeking,
        list.offer,
        "new_session",
        0,
        now: now,
        saved_sessions: [],
        remote_sessions: []
      )

    assert_receive {:start_requested, opts}
    provider_opts = Keyword.fetch!(opts, :provider_opts)
    assert Keyword.fetch!(provider_opts, :working_folder) == {:project, active_canonical}
    assert Keyword.fetch!(provider_opts, :project_root) == active_canonical

    assert :error = MingaEditor.State.Conversations.fetch(started, "peek-other")
    sidebar_after = SessionsSidebarWorkflow.state(started)
    assert MapSet.size(sidebar_after.ephemeral_peeks) == 0
    assert sidebar_after.origin == nil
    assert sidebar_after.peeking_key == nil
  end

  @tag :state_only
  @tag :tmp_dir
  test "two-tab switch keeps Sessions sidebar header, Current scope, and + launch root aligned with project_server",
       %{tmp_dir: tmp_dir} do
    now = System.os_time(:millisecond)
    project = Path.join(tmp_dir, "tab-two-repo")
    other = Path.join(tmp_dir, "other-repo")
    File.mkdir_p!(Path.join(project, ".git"))
    File.mkdir_p!(Path.join(other, ".git"))
    {:ok, project_canonical} = Minga.Project.Root.canonical_path(project)
    {:ok, other_canonical} = Minga.Project.Root.canonical_path(other)

    events_name = :"tab_events_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: events_name})

    project_server =
      start_supervised!(
        {Minga.Project, name: nil, subscribe: false, events_registry: events_name}
      )

    test_pid = self()

    manager =
      spawn_link(fn ->
        receive do
          {:"$gen_call", _from, {:start_session, opts}} ->
            send(test_pid, {:start_requested, opts})
            receive(do: (:never -> :ok))
        end
      end)

    base = MingaEditor.RenderPipeline.TestHelpers.base_state(rendering: :disabled)
    connection = MingaEditor.State.AgentConnection.new(Minga.Test.StubProvider)

    tab1 = MingaEditor.State.Tab.new_file(1, "Tab 1")

    {tab_bar, tab2} =
      tab1 |> MingaEditor.State.TabBar.new() |> MingaEditor.State.TabBar.add(:file)

    tab1_state =
      %{
        base
        | agent_connection: %{connection | session_manager: manager},
          interaction: %{base.interaction | project_server: project_server},
          shell_runtime:
            MingaEditor.Shell.Runtime.new(
              base.shell_runtime.entry,
              TraditionalState.install_tab_bar(base.shell_runtime.state, tab_bar)
            )
      }

    # Switch to tab 1 first so its empty file_tree is snapshotted, then activate a Git project in tab 2.
    tab1_active = MingaEditor.TabWorkflow.switch(tab1_state, tab1.id)
    tab2_state = MingaEditor.TabWorkflow.switch(tab1_active, tab2.id)
    {:ok, root} = Minga.Project.Root.directory(project_canonical)
    {:ok, _snapshot} = Minga.Project.activate(project_server, root)

    tab2_with_project =
      Map.update!(tab2_state, :workspace, fn ws ->
        MingaEditor.Session.State.set_file_tree(ws, %MingaEditor.State.FileTree{
          project_root: project_canonical,
          original_root: project_canonical,
          browsing_only?: false
        })
      end)

    # Switch back to tab 1 (its saved file_tree has project_root: nil).
    other_saved = [
      %{
        id: "saved-other",
        title: "Other repo session",
        working_dir: other_canonical,
        project_path: other_canonical,
        updated_at: now
      },
      %{
        id: "saved-current",
        title: "Active repo session",
        working_dir: project_canonical,
        project_path: project_canonical,
        updated_at: now
      }
    ]

    back_on_tab1 =
      tab2_with_project
      |> MingaEditor.TabWorkflow.switch(tab1.id)
      |> SessionsSidebarWorkflow.open(now: now, saved_sessions: other_saved, remote_sessions: [])

    assert back_on_tab1.workspace.file_tree.project_root == nil

    # Both the direct builder and FrameIntent slice reflect project_server's active project.
    list =
      SessionsSidebarBuilder.build_for_editor(back_on_tab1, true,
        now: now,
        saved_sessions: other_saved,
        remote_sessions: []
      )

    assert list.title == Path.basename(project_canonical)
    assert list.subtitle == "· Sessions"
    row_titles = Enum.map(list.rows, & &1.title)
    assert "Active repo session" in row_titles
    refute "Other repo session" in row_titles

    slice =
      MingaEditor.RenderPipeline.FrameIntent.from_editor_state(back_on_tab1).sessions_sidebar_slice

    assert slice.project_root == project_canonical

    slice_list =
      SessionsSidebarBuilder.build_from_slice(slice,
        saved_sessions: other_saved,
        remote_sessions: []
      )

    assert slice_list.title == Path.basename(project_canonical)
    assert slice_list.subtitle == "· Sessions"

    # Clicking + roots the new chat in the same project the sidebar shows.
    _started =
      SessionsSidebarWorkflow.handle_surface_action(
        back_on_tab1,
        list.offer,
        "new_session",
        0,
        now: now,
        saved_sessions: other_saved,
        remote_sessions: []
      )

    assert_receive {:start_requested, opts}
    provider_opts = Keyword.fetch!(opts, :provider_opts)
    assert Keyword.fetch!(provider_opts, :working_folder) == {:project, project_canonical}
    assert Keyword.fetch!(provider_opts, :project_root) == project_canonical

    # build_from_slice strictly honors an explicit empty project_root instead of consulting global Minga.Project.
    empty_slice_list =
      SessionsSidebarBuilder.build_from_slice(%{slice | project_root: ""},
        saved_sessions: [],
        remote_sessions: []
      )

    assert empty_slice_list.title == "Sessions"
    assert empty_slice_list.subtitle == ""
  end

  @tag :state_only
  @tag :tmp_dir
  test "frame capture does not block on a busy project_server when tab has no file_tree project_root",
       %{tmp_dir: tmp_dir} do
    now = System.os_time(:millisecond)
    project = Path.join(tmp_dir, "cached-repo")
    File.mkdir_p!(Path.join(project, ".git"))
    {:ok, project_canonical} = Minga.Project.Root.canonical_path(project)

    events_name = :"blocked_events_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: events_name})

    project_server =
      start_supervised!(
        {Minga.Project, name: nil, subscribe: false, events_registry: events_name}
      )

    {:ok, root} = Minga.Project.Root.directory(project_canonical)
    {:ok, _snapshot} = Minga.Project.activate(project_server, root)

    base = MingaEditor.RenderPipeline.TestHelpers.base_state(rendering: :disabled)

    state =
      %{base | interaction: %{base.interaction | project_server: project_server}}
      |> SessionsSidebarWorkflow.open(now: now, saved_sessions: [], remote_sessions: [])

    assert state.workspace.file_tree.project_root == nil

    # Suspend project_server so any synchronous GenServer.call would hang or time out.
    :sys.suspend(project_server)
    on_exit(fn -> if Process.alive?(project_server), do: :sys.resume(project_server) end)

    slice =
      MingaEditor.RenderPipeline.FrameIntent.from_editor_state(state).sessions_sidebar_slice

    assert slice.project_root == project_canonical

    list =
      SessionsSidebarBuilder.build_for_editor(state, true,
        now: now,
        saved_sessions: [],
        remote_sessions: []
      )

    assert list.title == Path.basename(project_canonical)
    assert list.subtitle == "· Sessions"

    # Closing the project clears the cached root once the server resumes.
    :sys.resume(project_server)
    Minga.Project.close(project_server)
    assert Minga.Project.root(project_server) == nil
    assert Minga.Project.cached_root(project_server) == nil
  end

  @tag :state_only
  @tag :tmp_dir
  test "closing the project clears the cached root immediately even while project_server is busy",
       %{tmp_dir: tmp_dir} do
    now = System.os_time(:millisecond)
    project = Path.join(tmp_dir, "closing-repo")
    stale = Path.join(tmp_dir, "stale-switch-repo")
    File.mkdir_p!(Path.join(project, ".git"))
    File.mkdir_p!(Path.join(stale, ".git"))
    {:ok, project_canonical} = Minga.Project.Root.canonical_path(project)
    {:ok, stale_canonical} = Minga.Project.Root.canonical_path(stale)

    events_name = :"close_events_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: events_name})

    project_server =
      start_supervised!(
        {Minga.Project, name: nil, subscribe: false, events_registry: events_name}
      )

    test_pid = self()

    manager =
      spawn_link(fn ->
        receive do
          {:"$gen_call", _from, {:start_session, opts}} ->
            send(test_pid, {:start_requested, opts})
            receive(do: (:never -> :ok))
        end
      end)

    {:ok, root} = Minga.Project.Root.directory(project_canonical)
    {:ok, _snapshot} = Minga.Project.activate(project_server, root)

    base = MingaEditor.RenderPipeline.TestHelpers.base_state(rendering: :disabled)
    connection = MingaEditor.State.AgentConnection.new(Minga.Test.StubProvider)

    state =
      %{
        base
        | agent_connection: %{connection | session_manager: manager},
          interaction: %{base.interaction | project_server: project_server}
      }
      |> Map.update!(:workspace, fn ws ->
        MingaEditor.Session.State.set_file_tree(ws, %MingaEditor.State.FileTree{
          project_root: project_canonical,
          original_root: project_canonical,
          browsing_only?: false
        })
      end)
      |> SessionsSidebarWorkflow.open(now: now, saved_sessions: [], remote_sessions: [])

    # Suspend project_server, queue an earlier switch, and then close the project.
    :sys.suspend(project_server)
    on_exit(fn -> if Process.alive?(project_server), do: :sys.resume(project_server) end)

    Minga.Project.switch(project_server, stale_canonical)
    closed = MingaEditor.Commands.Project.execute(state, :project_close)

    # Immediately ineligible before project_server processes the queued messages.
    assert Minga.Project.cached_root(project_server) == nil

    slice =
      MingaEditor.RenderPipeline.FrameIntent.from_editor_state(closed).sessions_sidebar_slice

    assert slice.project_root == ""

    list =
      SessionsSidebarBuilder.build_for_editor(closed, true,
        now: now,
        saved_sessions: [],
        remote_sessions: []
      )

    assert list.title == "Sessions"
    assert list.subtitle == ""

    _started =
      SessionsSidebarWorkflow.handle_surface_action(
        closed,
        list.offer,
        "new_session",
        0,
        now: now,
        saved_sessions: [],
        remote_sessions: []
      )

    assert_receive {:start_requested, opts}
    provider_opts = Keyword.fetch!(opts, :provider_opts)
    assert {:scratch, scratch_dir} = Keyword.fetch!(provider_opts, :working_folder)
    assert String.starts_with?(scratch_dir, MingaAgent.WorkingFolder.scratch_base_dir() <> "/")
    on_exit(fn -> File.rm_rf(scratch_dir) end)

    # Resuming project_server processes the queued earlier switch and then :close; cached_root stays nil.
    :sys.resume(project_server)
    assert Minga.Project.root(project_server) == nil
    assert Minga.Project.cached_root(project_server) == nil
  end

  describe "open_alert/3" do
    @tag :state_only
    test "focuses the exact session for an active posted alert with the arming guard" do
      now = 1_700_000_000_000
      alert_id = <<101::128>>
      p_other = spawn(fn -> receive do: (:stop -> :ok) end)
      p_target = spawn(fn -> receive do: (:stop -> :ok) end)

      on_exit(fn ->
        send(p_other, :stop)
        send(p_target, :stop)
      end)

      state =
        sidebar_state()
        |> put_fake_entry(p_other, %Entry{
          pid: p_other,
          seq: 1,
          task_id: "t-other-posted",
          title: "First needs-you task",
          started_at: now - 5_000,
          changed_at: now - 500,
          status: :tool_executing,
          approval: fake_approval(p_other, "mix test")
        })
        |> put_fake_entry(p_target, %Entry{
          pid: p_target,
          seq: 2,
          task_id: "t-target-posted",
          title: "Alerted posted task",
          started_at: now - 10_000,
          changed_at: now - 2_000,
          status: :tool_executing,
          approval: fake_approval(p_target, "mix format"),
          alert: {:posted, alert_id}
        })

      opened =
        SessionsSidebarWorkflow.open_alert(state, alert_id,
          now: now,
          saved_sessions: [],
          now_ms: 1_000
        )

      sidebar = SessionsSidebarWorkflow.state(opened)
      assert SessionsSidebarWorkflow.focused?(opened)
      assert sidebar.selected_key == "session:t-target-posted"
      assert SessionsSidebar.armed?(sidebar, 1_100)
      refute SessionsSidebar.armed?(sidebar, 1_400)

      # Bare approve shortcut is ignored during the 300 ms arming window.
      assert SessionsSidebarWorkflow.run(opened, :sessions_approve,
               now: now,
               saved_sessions: [],
               now_ms: 1_100
             ) == opened
    end

    @tag :state_only
    test "still navigates to the exact originating session after its alert is withdrawn" do
      alias MingaEditor.Agent.Tasks

      now = 1_700_000_000_000
      alert_id = <<102::128>>
      test_pid = self()

      p_distractor =
        spawn_link(fn ->
          receive do
            {:"$gen_call", from, {:respond_to_approval, target, decision}} ->
              send(test_pid, {:unexpected_approval, target, decision})
              GenServer.reply(from, :ok)

            :stop ->
              :ok
          end
        end)

      p_target = spawn(fn -> receive do: (:stop -> :ok) end)

      on_exit(fn ->
        send(p_distractor, :stop)
        send(p_target, :stop)
      end)

      approval = fake_approval(p_target, "mix test")

      tasks =
        Tasks.new()
        |> Tasks.follow(p_distractor, now - 5_000,
          session_id: "t-distractor",
          title: "Unrelated waiting task"
        )
        |> Tasks.observe(
          p_distractor,
          {:approval_pending, fake_approval(p_distractor, "rm -rf").approval},
          now - 1_000
        )
        |> Tasks.follow(p_target, now - 10_000,
          session_id: "t-withdrawn",
          title: "Already resolved task"
        )
        |> Tasks.observe(p_target, {:approval_pending, approval.approval}, now - 4_000)
        |> Tasks.post_alert(p_target, alert_id)
        |> Tasks.resolve_approval(p_target, approval.approval.target)
        |> Tasks.withdraw_alert(p_target)
        |> Tasks.observe(p_target, {:status_changed, :idle}, now - 2_000)

      state = %{
        sidebar_state()
        | agent_connection: %MingaEditor.State.AgentConnection{tasks: tasks}
      }

      opened =
        SessionsSidebarWorkflow.open_alert(state, alert_id,
          now: now,
          saved_sessions: [],
          now_ms: 2_000
        )

      sidebar = SessionsSidebarWorkflow.state(opened)
      assert SessionsSidebarWorkflow.focused?(opened)
      assert sidebar.selected_key == "session:t-withdrawn"
      assert SessionsSidebar.armed?(sidebar, 2_100)
      refute_received {:unexpected_approval, _target, _decision}
    end

    @tag :state_only
    test "reveals an archived live session when its withdrawn alert is clicked late" do
      alias MingaEditor.Agent.Tasks

      now = 1_700_000_000_000
      alert_id = <<103::128>>
      p_other = spawn(fn -> receive do: (:stop -> :ok) end)
      p_archived = spawn(fn -> receive do: (:stop -> :ok) end)

      on_exit(fn ->
        send(p_other, :stop)
        send(p_archived, :stop)
      end)

      approval = fake_approval(p_archived, "mix test")

      tasks =
        Tasks.new()
        |> Tasks.follow(p_other, now - 5_000,
          session_id: "t-active-other",
          title: "Other active task"
        )
        |> Tasks.observe(
          p_other,
          {:approval_pending, fake_approval(p_other, "mix format").approval},
          now - 1_000
        )
        |> Tasks.follow(p_archived, now - 10_000,
          session_id: "t-archived-withdrawn",
          title: "Archived resolved task"
        )
        |> Tasks.observe(p_archived, {:approval_pending, approval.approval}, now - 4_000)
        |> Tasks.post_alert(p_archived, alert_id)
        |> Tasks.resolve_approval(p_archived, approval.approval.target)
        |> Tasks.withdraw_alert(p_archived)
        |> Tasks.observe(p_archived, {:status_changed, :idle}, now - 2_000)

      saved = [
        %{
          id: "t-archived-withdrawn",
          title: "Archived resolved task",
          archived?: true,
          last_message_at: now - 60_000
        }
      ]

      state = %{
        sidebar_state()
        | agent_connection: %MingaEditor.State.AgentConnection{tasks: tasks}
      }

      opened =
        SessionsSidebarWorkflow.open_alert(state, alert_id,
          now: now,
          saved_sessions: saved,
          now_ms: 3_000
        )

      sidebar = SessionsSidebarWorkflow.state(opened)
      assert SessionsSidebarWorkflow.focused?(opened)
      assert sidebar.scope == :archived
      assert sidebar.selected_key == "session:t-archived-withdrawn"

      list =
        SessionsSidebarBuilder.build_for_editor(opened, true, now: now, saved_sessions: saved)

      selected_row = Enum.find(list.rows, &(&1.id == list.selected_id))
      assert selected_row.title == "Archived resolved task"
    end

    @tag :state_only
    test "unknown or stale alert IDs open safely without acting on any other session" do
      now = 1_700_000_000_000
      test_pid = self()

      p_waiting =
        spawn_link(fn ->
          receive do
            {:"$gen_call", from, {:respond_to_approval, target, decision}} ->
              send(test_pid, {:unexpected_approval, target, decision})
              GenServer.reply(from, :ok)

            :stop ->
              :ok
          end
        end)

      on_exit(fn -> send(p_waiting, :stop) end)

      waiting_approval = fake_approval(p_waiting, "mix test")

      state =
        sidebar_state()
        |> put_fake_entry(p_waiting, %Entry{
          pid: p_waiting,
          seq: 1,
          task_id: "t-waiting",
          title: "Waiting task",
          started_at: now - 5_000,
          changed_at: now - 1_000,
          status: :tool_executing,
          approval: waiting_approval,
          alert: {:posted, <<200::128>>}
        })

      for stale_id <- [<<201::128>>, "stale-non-16-byte-id"] do
        opened =
          SessionsSidebarWorkflow.open_alert(state, stale_id,
            now: now,
            saved_sessions: [],
            now_ms: 5_000
          )

        sidebar = SessionsSidebarWorkflow.state(opened)
        assert SessionsSidebarWorkflow.focused?(opened)
        assert SessionsSidebar.armed?(sidebar, 5_100)
        refute SessionsSidebar.armed?(sidebar, 5_400)

        # Bare approve shortcut is suppressed during the 300 ms arming guard even if fallback selected p_waiting.
        assert SessionsSidebarWorkflow.run(opened, :sessions_approve,
                 now: now,
                 saved_sessions: [],
                 now_ms: 5_100
               ) == opened

        assert opened.agent_connection.tasks.entries[p_waiting].approval == waiting_approval
        refute_received {:unexpected_approval, _target, _decision}
      end
    end

    @tag :state_only
    test "reveals a subagent of an archived parent session when its withdrawn alert is clicked late" do
      alias MingaEditor.Agent.Tasks

      now = 1_700_000_000_000
      alert_id = <<105::128>>
      p_other = spawn(fn -> receive do: (:stop -> :ok) end)
      p_parent = spawn(fn -> receive do: (:stop -> :ok) end)
      p_child = spawn(fn -> receive do: (:stop -> :ok) end)

      on_exit(fn ->
        send(p_other, :stop)
        send(p_parent, :stop)
        send(p_child, :stop)
      end)

      approval = fake_approval(p_child, "mix test")

      tasks =
        Tasks.new()
        |> Tasks.follow(p_other, now - 5_000,
          session_id: "t-active-other-sub",
          title: "Other active task"
        )
        |> Tasks.observe(
          p_other,
          {:approval_pending, fake_approval(p_other, "mix format").approval},
          now - 1_000
        )
        |> Tasks.follow(p_parent, now - 10_000,
          session_id: "arch-parent-withdrawn",
          title: "Archived parent"
        )
        |> Tasks.follow(p_child, now - 8_000,
          session_id: "arch-child-withdrawn",
          title: "Archived child resolved",
          parent: p_parent
        )
        |> Tasks.observe(p_child, {:approval_pending, approval.approval}, now - 4_000)
        |> Tasks.post_alert(p_child, alert_id)
        |> Tasks.resolve_approval(p_child, approval.approval.target)
        |> Tasks.withdraw_alert(p_child)
        |> Tasks.observe(p_child, {:status_changed, :idle}, now - 2_000)

      saved = [
        %{
          id: "arch-parent-withdrawn",
          title: "Archived parent",
          archived?: true,
          last_message_at: now - 60_000
        }
      ]

      state = %{
        sidebar_state()
        | agent_connection: %MingaEditor.State.AgentConnection{tasks: tasks}
      }

      opened =
        SessionsSidebarWorkflow.open_alert(state, alert_id,
          now: now,
          saved_sessions: saved,
          now_ms: 6_000
        )

      sidebar = SessionsSidebarWorkflow.state(opened)
      assert SessionsSidebarWorkflow.focused?(opened)
      assert sidebar.scope == :archived
      assert sidebar.selected_key == "subagent:session:arch-parent-withdrawn:arch-child-withdrawn"

      list =
        SessionsSidebarBuilder.build_for_editor(opened, true, now: now, saved_sessions: saved)

      selected_row = Enum.find(list.rows, &(&1.id == list.selected_id))
      assert selected_row.title == "Archived child resolved"
    end

    @tag :tmp_dir
    @tag :state_only
    test "archived live session with an unresolved wait stays counted and is surfaced by open_alert/3",
         %{tmp_dir: dir} do
      alias MingaEditor.Agent.WorkspaceStatus

      now = 1_700_000_000_000
      alert_id = <<104::128>>
      current_project = Path.join(dir, "minga")
      other_project = Path.join(dir, "dfiles")
      File.mkdir_p!(current_project)
      File.mkdir_p!(other_project)
      {:ok, canonical_other} = Minga.Project.Root.directory(other_project)

      p_arch = spawn(fn -> receive do: (:stop -> :ok) end)
      on_exit(fn -> send(p_arch, :stop) end)

      arch_conv =
        "arch-live-wait"
        |> MingaEditor.State.Conversation.new(MingaEditor.Agent.UIState.new())
        |> MingaEditor.State.Conversation.attach(p_arch)
        |> MingaEditor.State.Conversation.in_project(canonical_other.path)

      saved = [
        %{
          id: "arch-live-wait",
          title: "Archived cross-project wait",
          project_path: canonical_other.path,
          archived?: true,
          last_message_at: now - 60_000
        }
      ]

      base = sidebar_state()
      ft = %{base.workspace.file_tree | project_root: current_project}

      hidden_sidebar =
        SessionsSidebarWorkflow.state(base)
        |> SessionsSidebar.set_project_scope(:current)
        |> SessionsSidebar.set_query("no-match")

      shell = TraditionalState.put_sessions_sidebar(base.shell_runtime.state, hidden_sidebar)

      state =
        %{
          base
          | conversations: %{"arch-live-wait" => arch_conv},
            workspace: %{base.workspace | file_tree: ft},
            shell_runtime: Runtime.install_traditional_state(base.shell_runtime, shell)
        }
        |> put_fake_entry(p_arch, %Entry{
          pid: p_arch,
          seq: 1,
          task_id: "arch-live-wait",
          title: "Archived cross-project wait",
          started_at: now - 5_000,
          changed_at: now - 1_000,
          status: :tool_executing,
          approval: fake_approval(p_arch, "mix test"),
          alert: {:posted, alert_id}
        })

      assert WorkspaceStatus.needs_you_count(state) == 1
      assert SessionsSidebarBuilder.needs_you_count(state) == 1

      opened =
        SessionsSidebarWorkflow.open_alert(state, alert_id,
          now: now,
          saved_sessions: saved,
          now_ms: 4_000
        )

      sidebar = SessionsSidebarWorkflow.state(opened)
      assert SessionsSidebarWorkflow.focused?(opened)
      assert sidebar.scope == :archived
      assert sidebar.query == ""
      assert sidebar.project_scope == :all
      assert sidebar.selected_key == "session:arch-live-wait"
      assert SessionsSidebar.armed?(sidebar, 4_100)
      refute SessionsSidebar.armed?(sidebar, 4_400)

      list =
        SessionsSidebarBuilder.build_for_editor(opened, true, now: now, saved_sessions: saved)

      assert list.status == :waiting

      assert %{value: "1", tone: :warning} =
               Enum.find(list.controls, &(&1.action_id == "scope_active"))

      selected_row = Enum.find(list.rows, &(&1.id == list.selected_id))
      assert selected_row.title == "Archived cross-project wait"
      assert selected_row.glyph == :waiting
      assert Enum.any?(selected_row.actions, &(&1.action_id == "approve_once"))
    end

    @tag :state_only
    test "archived waiting session notification opens in :archived and keeps the same row selected after resolution" do
      alias MingaEditor.Agent.Tasks

      now = 1_700_000_000_000
      alert_id = <<106::128>>
      p_other = spawn(fn -> receive do: (:stop -> :ok) end)
      p_archived = spawn(fn -> receive do: (:stop -> :ok) end)

      on_exit(fn ->
        send(p_other, :stop)
        send(p_archived, :stop)
      end)

      archived_approval = fake_approval(p_archived, "mix test")

      tasks =
        Tasks.new()
        |> Tasks.follow(p_other, now - 5_000,
          session_id: "t-other-waiting",
          title: "Other waiting session"
        )
        |> Tasks.observe(
          p_other,
          {:approval_pending, fake_approval(p_other, "mix format").approval},
          now - 500
        )
        |> Tasks.follow(p_archived, now - 10_000,
          session_id: "t-arch-waiting",
          title: "Archived waiting target"
        )
        |> Tasks.observe(p_archived, {:approval_pending, archived_approval.approval}, now - 1_000)
        |> Tasks.post_alert(p_archived, alert_id)

      saved =
        [
          %{
            id: "t-arch-waiting",
            title: "Archived waiting target",
            archived?: true,
            last_message_at: now - 300_000_000
          }
        ] ++
          for i <- 1..6 do
            %{
              id: "earlier-arch-#{i}",
              title: "Older archived #{i}",
              archived?: true,
              last_message_at: now - (350_000_000 + i * 1_000)
            }
          end

      base = sidebar_state()

      collapsed_sidebar =
        SessionsSidebarWorkflow.state(base)
        |> SessionsSidebar.toggle_section("section:earlier", false)

      shell = TraditionalState.put_sessions_sidebar(base.shell_runtime.state, collapsed_sidebar)

      state = %{
        base
        | agent_connection: %MingaEditor.State.AgentConnection{tasks: tasks},
          shell_runtime: Runtime.install_traditional_state(base.shell_runtime, shell)
      }

      opened =
        SessionsSidebarWorkflow.open_alert(state, alert_id,
          now: now,
          saved_sessions: saved,
          now_ms: 4_000
        )

      sidebar = SessionsSidebarWorkflow.state(opened)
      assert sidebar.scope == :archived
      assert sidebar.selected_key == "session:t-arch-waiting"

      # Attention item still appears in :all and :active when explicitly viewing those scopes.
      for attention_scope <- [:all, :active] do
        idx =
          SessionsSidebarBuilder.index(
            opened,
            %{sidebar | scope: attention_scope},
            now,
            saved
          )

        assert Enum.any?(idx.entries, &(&1.session_id == "t-arch-waiting"))
      end

      # Resolve the wait; the archived target remains selected in :archived instead of jumping to p_other.
      resolved_tasks =
        opened.agent_connection.tasks
        |> Tasks.resolve_approval(p_archived, archived_approval.approval.target)
        |> Tasks.withdraw_alert(p_archived)
        |> Tasks.observe(p_archived, {:status_changed, :idle}, now)

      resolved_state = %{
        opened
        | agent_connection: %MingaEditor.State.AgentConnection{tasks: resolved_tasks}
      }

      list =
        SessionsSidebarBuilder.build_for_editor(resolved_state, true,
          now: now,
          saved_sessions: saved
        )

      earlier_header = Enum.find(list.rows, &(&1.title == "Earlier"))
      refute is_nil(earlier_header)
      assert band(earlier_header.flags, StructuredList.row_expanded()) != 0

      selected_row = Enum.find(list.rows, &(&1.id == list.selected_id))
      assert selected_row.title == "Archived waiting target"
      refute Enum.any?(list.rows, &(&1.title == "Other waiting session"))
    end

    @tag :state_only
    test "waiting subagent of an archived parent opens in :archived and stays selected after resolution" do
      alias MingaEditor.Agent.Tasks

      now = 1_700_000_000_000
      alert_id = <<107::128>>
      p_other = spawn(fn -> receive do: (:stop -> :ok) end)
      p_parent = spawn(fn -> receive do: (:stop -> :ok) end)
      p_child = spawn(fn -> receive do: (:stop -> :ok) end)

      on_exit(fn ->
        send(p_other, :stop)
        send(p_parent, :stop)
        send(p_child, :stop)
      end)

      child_approval = fake_approval(p_child, "mix test")

      tasks =
        Tasks.new()
        |> Tasks.follow(p_other, now - 5_000,
          session_id: "t-other-wait-sub",
          title: "Other waiting session"
        )
        |> Tasks.observe(
          p_other,
          {:approval_pending, fake_approval(p_other, "mix format").approval},
          now - 500
        )
        |> Tasks.follow(p_parent, now - 10_000,
          session_id: "t-arch-parent-wait",
          title: "Archived parent"
        )
        |> Tasks.follow(p_child, now - 8_000,
          session_id: "t-arch-child-wait",
          title: "Archived child waiter",
          parent: p_parent
        )
        |> Tasks.observe(p_child, {:approval_pending, child_approval.approval}, now - 1_000)
        |> Tasks.post_alert(p_child, alert_id)

      saved = [
        %{
          id: "t-arch-parent-wait",
          title: "Archived parent",
          archived?: true,
          last_message_at: now - 300_000_000
        }
      ]

      base = sidebar_state()

      collapsed_sidebar =
        SessionsSidebarWorkflow.state(base)
        |> SessionsSidebar.toggle_section("section:earlier", false)

      shell = TraditionalState.put_sessions_sidebar(base.shell_runtime.state, collapsed_sidebar)

      state = %{
        base
        | agent_connection: %MingaEditor.State.AgentConnection{tasks: tasks},
          shell_runtime: Runtime.install_traditional_state(base.shell_runtime, shell)
      }

      opened =
        SessionsSidebarWorkflow.open_alert(state, alert_id,
          now: now,
          saved_sessions: saved,
          now_ms: 4_000
        )

      sidebar = SessionsSidebarWorkflow.state(opened)
      assert sidebar.scope == :archived
      assert sidebar.selected_key == "subagent:session:t-arch-parent-wait:t-arch-child-wait"

      resolved_tasks =
        opened.agent_connection.tasks
        |> Tasks.resolve_approval(p_child, child_approval.approval.target)
        |> Tasks.withdraw_alert(p_child)
        |> Tasks.observe(p_child, {:status_changed, :idle}, now)

      resolved_state = %{
        opened
        | agent_connection: %MingaEditor.State.AgentConnection{tasks: resolved_tasks}
      }

      list =
        SessionsSidebarBuilder.build_for_editor(resolved_state, true,
          now: now,
          saved_sessions: saved
        )

      selected_row = Enum.find(list.rows, &(&1.id == list.selected_id))
      assert selected_row.title == "Archived child waiter"
      refute Enum.any?(list.rows, &(&1.title == "Other waiting session"))
    end
  end

  @tag :tmp_dir
  test "subagent under an archived parent omits restore actions and never mutates the child record on archive/restore attempts",
       %{tmp_dir: dir} = ctx do
    alias MingaAgent.SessionStore
    alias MingaEditor.Agent.Tasks

    now = System.os_time(:millisecond)
    project_root = Path.join(dir, "minga")
    File.mkdir_p!(project_root)
    {:ok, canonical_root} = Minga.Project.Root.directory(project_root)

    parent_id = "arch-sub-parent-save"
    child_id = "arch-sub-child-save"

    assert :ok =
             SessionStore.save(
               %{
                 id: parent_id,
                 timestamp: "2026-11-01T12:00:00Z",
                 custom_title: "Archived parent",
                 model_name: "test:test-model",
                 working_folder: {:project, canonical_root.path},
                 messages: [{:user, "parent prompt"}],
                 usage: MingaAgent.TurnUsage.new(),
                 continuation: MingaAgent.Session.Continuation.new()
               },
               dir
             )

    assert :ok = SessionStore.set_archived(parent_id, true, dir, [])

    assert :ok =
             SessionStore.save(
               %{
                 id: child_id,
                 timestamp: "2026-11-01T12:01:00Z",
                 custom_title: "Child subagent",
                 model_name: "test:test-model",
                 working_folder: {:project, canonical_root.path},
                 messages: [{:user, "child prompt"}],
                 usage: MingaAgent.TurnUsage.new(),
                 continuation: MingaAgent.Session.Continuation.new()
               },
               dir
             )

    p_parent = spawn(fn -> receive do: (:stop -> :ok) end)
    p_child = spawn(fn -> receive do: (:stop -> :ok) end)

    on_exit(fn ->
      send(p_parent, :stop)
      send(p_child, :stop)
    end)

    tasks =
      Tasks.new()
      |> Tasks.follow(p_parent, now - 10_000, session_id: parent_id, title: "Archived parent")
      |> Tasks.follow(p_child, now - 5_000,
        session_id: child_id,
        title: "Child subagent",
        parent: p_parent
      )

    base = editor_state(ctx)
    ft = %{base.workspace.file_tree | project_root: canonical_root.path}

    state0 =
      %{
        base
        | agent_connection: %{base.agent_connection | tasks: tasks},
          workspace: %{base.workspace | file_tree: ft}
      }
      |> SessionsSidebarWorkflow.open(now: now, config_dir: dir)
      |> SessionsSidebarWorkflow.run(:sessions_prev_scope, now: now, config_dir: dir)

    assert SessionsSidebarWorkflow.state(state0).scope == :archived

    list0 = SessionsSidebarBuilder.build_for_editor(state0, true, now: now, config_dir: dir)
    parent_row = Enum.find(list0.rows, &(&1.title == "Archived parent"))
    assert Enum.any?(parent_row.actions, &(&1.action_id == "restore"))

    expanded =
      SessionsSidebarWorkflow.handle_surface_action(
        state0,
        list0.offer,
        "toggle_expand",
        parent_row.id,
        now: now,
        config_dir: dir
      )

    list1 = SessionsSidebarBuilder.build_for_editor(expanded, true, now: now, config_dir: dir)
    child_row = Enum.find(list1.rows, &(&1.title == "Child subagent"))
    refute is_nil(child_row)
    refute Enum.any?(child_row.actions, &(&1.action_id in ["restore", "archive"]))

    # Act Menu and shared session_action_entries omit Restore/Archive on the subagent row.
    child_key = "subagent:session:#{parent_id}:#{child_id}"

    idx1 =
      SessionsSidebarBuilder.index(
        expanded,
        SessionsSidebarWorkflow.state(expanded),
        now,
        SessionsSidebarWorkflow.reconcile_saved_sessions(config_dir: dir)
      )

    child_entry = Map.fetch!(idx1.by_key, child_key)

    refute Enum.any?(
             SessionsSidebarWorkflow.session_action_entries(child_entry),
             &(elem(&1, 1) in [:restore, :archive])
           )

    act_menu_editor =
      SessionsSidebarWorkflow.open_act_menu(expanded, child_key, now: now, config_dir: dir)

    %TraditionalState{act_menu: menu} = Runtime.state(act_menu_editor.shell_runtime)

    refute Enum.any?(menu.rows, fn {_row, action} ->
             action in [{:sessions_sidebar, :restore}, {:sessions_sidebar, :archive}]
           end)

    # Selecting the child and invoking restore (surface action or key A) does not touch child's saved record.
    selected_child =
      SessionsSidebarWorkflow.run(expanded, :sessions_next, now: now, config_dir: dir)

    assert SessionsSidebarWorkflow.state(selected_child).selected_key == child_key

    after_key_archive =
      SessionsSidebarWorkflow.run(selected_child, :sessions_toggle_archive,
        now: now,
        config_dir: dir
      )

    assert after_key_archive.shell_runtime.state.notice.message ==
             "Restore the parent session instead."

    after_surface_restore =
      SessionsSidebarWorkflow.handle_surface_action(
        selected_child,
        SessionsSidebarWorkflow.state(selected_child).offer,
        "restore",
        child_row.id,
        now: now,
        config_dir: dir
      )

    assert after_surface_restore.shell_runtime.state.notice.message ==
             "Restore the parent session instead."

    saved_after =
      Map.new(SessionStore.list_recoverable(dir), fn {:conversation, meta} -> {meta.id, meta} end)

    assert saved_after[parent_id].archived? == true
    assert saved_after[child_id].archived? == false

    # Restoring the parent row updates the parent's record and moves both out of :archived.
    restored_parent =
      SessionsSidebarWorkflow.handle_surface_action(
        expanded,
        list1.offer,
        "restore",
        parent_row.id,
        now: now,
        config_dir: dir
      )

    assert restored_parent.shell_runtime.state.notice.message == "Restored session."

    saved_restored =
      Map.new(SessionStore.list_recoverable(dir), fn {:conversation, meta} -> {meta.id, meta} end)

    assert saved_restored[parent_id].archived? == false
    assert saved_restored[child_id].archived? == false

    archived_after =
      SessionsSidebarBuilder.build_for_editor(restored_parent, true, now: now, config_dir: dir)

    refute Enum.any?(archived_after.rows, &(&1.title in ["Archived parent", "Child subagent"]))
  end

  describe "approval offers, non-approval actions, stop confirmation, and countdown ticks (#6749)" do
    test "keyboard a/t/l and surface actions approve_session/approve_turn/approve_rule honor the row offer",
         ctx do
      now = System.os_time(:millisecond)
      test_pid = self()

      start_stub = fn ->
        pid =
          spawn_link(fn ->
            loop = fn loop ->
              receive do
                {:"$gen_call", from, {:respond_to_approval, target, decision}} ->
                  send(test_pid, {:approval_decision, target, decision})
                  GenServer.reply(from, :ok)
                  loop.(loop)

                :stop ->
                  :ok
              end
            end

            loop.(loop)
          end)

        on_exit(fn -> send(pid, :stop) end)
        pid
      end

      pid_std = start_stub.()
      pid_rule = start_stub.()
      pid_single = start_stub.()

      access = %MingaAgent.Tools.SandboxPolicy.Access{network: true}
      {:ok, rules} = MingaAgent.ShellRules.rules_for("gh pr view 6749", access)

      rule_offer =
        Offer.shell(
          access: access,
          reason: "read the PR",
          rules: {:ok, rules},
          project_root: "repo"
        )

      mk_approval = fn pid, cmd, offer ->
        n = System.unique_integer([:positive])
        target = Target.new("s-#{n}", "tc-#{n}", "req-#{n}")
        preview = Preview.new(:command, cmd, [cmd])
        public = Public.new(target, "shell", %{"command" => cmd}, preview, offer)
        MingaEditor.Agent.PendingApproval.new(pid, public)
      end

      app_std = mk_approval.(pid_std, "mix test", %Offer{})
      app_rule = mk_approval.(pid_rule, "gh pr view 6749", rule_offer)
      app_single = mk_approval.(pid_single, "git push", Offer.single_request())

      base =
        editor_state(ctx)
        |> put_fake_entry(pid_std, %Entry{
          pid: pid_std,
          seq: 1,
          task_id: "t-std",
          title: "Standard card",
          started_at: now - 10_000,
          changed_at: now - 1_000,
          status: :tool_executing,
          approval: app_std
        })
        |> put_fake_entry(pid_rule, %Entry{
          pid: pid_rule,
          seq: 2,
          task_id: "t-rule",
          title: "Rule card",
          started_at: now - 10_000,
          changed_at: now - 2_000,
          status: :tool_executing,
          approval: app_rule
        })
        |> put_fake_entry(pid_single, %Entry{
          pid: pid_single,
          seq: 3,
          task_id: "t-single",
          title: "Single card",
          started_at: now - 10_000,
          changed_at: now - 3_000,
          status: :tool_executing,
          approval: app_single
        })
        |> SessionsSidebarWorkflow.open(now: now, saved_sessions: [])

      list = SessionsSidebarBuilder.build_for_editor(base, true, now: now, saved_sessions: [])
      std_row = Enum.find(list.rows, &(&1.title == "Standard card"))
      rule_row = Enum.find(list.rows, &(&1.title == "Rule card"))

      # Standard card is selected first: `t` approves turn, `a` approves session.
      _ = SessionsSidebarWorkflow.run(base, :sessions_approve_turn, now: now, saved_sessions: [])
      std_target = app_std.approval.target
      assert_receive {:approval_decision, ^std_target, :approve_turn}

      _ =
        SessionsSidebarWorkflow.handle_surface_action(
          base,
          list.offer,
          "approve_session",
          std_row.id,
          now: now,
          saved_sessions: []
        )

      assert_receive {:approval_decision, ^std_target, :approve_session}

      # Select rule card: `l` grants :approve_rule_session, surface approve_session grants :approve_rule_project.
      on_rule = SessionsSidebarWorkflow.run(base, :sessions_next, now: now, saved_sessions: [])
      assert SessionsSidebarWorkflow.state(on_rule).selected_key == "session:t-rule"

      _ =
        SessionsSidebarWorkflow.run(on_rule, :sessions_approve_rule, now: now, saved_sessions: [])

      rule_target = app_rule.approval.target
      assert_receive {:approval_decision, ^rule_target, :approve_rule_session}

      _ =
        SessionsSidebarWorkflow.handle_surface_action(
          on_rule,
          list.offer,
          "approve_session",
          rule_row.id,
          now: now,
          saved_sessions: []
        )

      assert_receive {:approval_decision, ^rule_target, :approve_rule_project}

      # Select single-request card: `a` and `l` are not offered, so they do not answer.
      on_single =
        SessionsSidebarWorkflow.run(on_rule, :sessions_next, now: now, saved_sessions: [])

      assert SessionsSidebarWorkflow.state(on_single).selected_key == "session:t-single"

      _ =
        SessionsSidebarWorkflow.run(on_single, :sessions_approve_session,
          now: now,
          saved_sessions: []
        )

      refute_received {:approval_decision, _, _}
    end

    @tag rendering: :enabled
    test "x stops a working session after confirmation, n cancels, and Act Menu includes Stop",
         ctx do
      fake =
        Minga.Test.FakeTaskSession.start(ctx.editor, "Refactor sidebar", :working,
          observer: self()
        )

      await_task_synced(ctx, fake)
      _ = StoryboardSession.press(session(ctx), "SPC a l")
      await_sessions_ack(ctx)

      state_open = editor_state(ctx)
      list = SessionsSidebarBuilder.build_for_editor(state_open, true)
      work_row = Enum.find(list.rows, &(&1.title == "Refactor sidebar"))
      assert work_row != nil

      # Act Menu exposes destructive Stop with key "x".
      menu_state =
        SessionsSidebarWorkflow.open_act_menu(state_open, live_row_key(state_open, fake))

      %TraditionalState{act_menu: menu} = Runtime.state(menu_state.shell_runtime)

      assert Enum.any?(menu.rows, fn {row, action} ->
               row.label == "Stop" and row.key == "x" and row.destructive? == true and
                 action == {:sessions_sidebar, :stop}
             end)

      # Press x -> confirmation prompt opens; n cancels without stopping.
      _ = StoryboardSession.press(session(ctx), "x")

      assert %{
               modal:
                 {:prompt,
                  %{
                    prompt_ui: %{
                      handler: MingaEditor.UI.Prompt.AgentSessionStopConfirm,
                      label: stop_label
                    }
                  }}
             } = Runtime.state(editor_state(ctx).shell_runtime)

      assert stop_label =~ "Stop"

      _ = StoryboardSession.press(session(ctx), "n")
      assert %{modal: :none} = Runtime.state(editor_state(ctx).shell_runtime)
      assert editor_state(ctx).shell_runtime.state.notice.message =~ "Kept"
      refute_received {:fake_task_stopped, ^fake, _}

      # Press x again -> y confirms and stops the exact target.
      _ = StoryboardSession.press(session(ctx), "x")
      _ = StoryboardSession.press(session(ctx), "y")
      assert_receive {:fake_task_stopped, ^fake, {"fake", "request-1"}}
    end

    @tag rendering: :enabled
    test "waiting_for_save row offers Open session and Stop (no approval buttons) and x stops it",
         ctx do
      fake =
        Minga.Test.FakeTaskSession.start(ctx.editor, "Save ledger edits", :waiting_for_save,
          observer: self()
        )

      await_task_synced(ctx, fake)

      :sys.replace_state(ctx.editor, fn st ->
        entry = Map.fetch!(st.agent_connection.tasks.entries, fake)
        put_fake_entry(st, fake, %{entry | task_id: "save-wait-1"})
      end)

      _ = StoryboardSession.press(session(ctx), "SPC a l")
      await_sessions_ack(ctx)

      list = sessions_model(ctx)
      row = Enum.find(list.rows, &(&1.title == "Save ledger edits"))
      assert row != nil
      assert row.id == list.selected_id
      assert row.badge == "Waiting for you to save lib/ledger.ex"

      assert Enum.map(row.actions, &{&1.label, &1.key, &1.action_id}) == [
               {"Open session", "↩", "open_session"},
               {"Stop", "x", "stop_session"}
             ]

      # Clicking Stop button triggers confirmation; y stops the waiting edit.
      send_gui_action_sync(ctx, {:surface_action, 7, list.offer, "stop_session", row.id})

      assert %{modal: {:prompt, %{prompt_ui: %{label: stop_label}}}} =
               Runtime.state(editor_state(ctx).shell_runtime)

      assert stop_label =~ "Stop"

      _ = StoryboardSession.press(session(ctx), "y")
      assert_receive {:fake_task_stopped, ^fake, {"fake", "request-1"}}
    end

    @tag rendering: :enabled
    test "confirm_stop refuses stale stop targets without calling Session.stop_turn", ctx do
      fake =
        Minga.Test.FakeTaskSession.start(ctx.editor, "Stale check", :working, observer: self())

      await_task_synced(ctx, fake)
      _ = StoryboardSession.press(session(ctx), "SPC a l")
      await_sessions_ack(ctx)

      # Open confirm prompt while target is {"fake", "request-1"}.
      _ = StoryboardSession.press(session(ctx), "x")
      assert %{modal: {:prompt, _}} = Runtime.state(editor_state(ctx).shell_runtime)

      # Mutate stop_target underneath before confirming.
      :sys.replace_state(ctx.editor, fn st ->
        entry = Map.fetch!(st.agent_connection.tasks.entries, fake)
        updated = %{entry | stop_target: {"fake", "request-2"}}
        put_fake_entry(st, fake, updated)
      end)

      _ = StoryboardSession.press(session(ctx), "y")
      refute_received {:fake_task_stopped, ^fake, _}

      assert editor_state(ctx).shell_runtime.state.notice.message ==
               "That agent is no longer running"
    end

    test "FrameIntent.sessions_sidebar_slice invalidates per second only when a retry countdown is active",
         ctx do
      now = 1_700_000_000_000
      pid = start_sidebar_session()

      idle_state =
        editor_state(ctx)
        |> put_fake_entry(pid, %Entry{
          pid: pid,
          seq: 1,
          task_id: "idle-1",
          title: "Idle session",
          started_at: now - 5_000,
          changed_at: now - 1_000,
          status: :idle,
          worked?: true
        })
        |> SessionsSidebarWorkflow.open(now: now, saved_sessions: [])

      idle_slice = FrameIntent.from_editor_state(idle_state, nil, now).sessions_sidebar_slice
      assert idle_slice.second_bucket == nil

      waiting_state =
        put_fake_entry(idle_state, pid, %Entry{
          pid: pid,
          seq: 1,
          task_id: "wait-1",
          title: "Rate limited",
          started_at: now - 5_000,
          changed_at: now - 1_000,
          status: :thinking,
          waiting: {:retry, now + 40_000, "rate limited"}
        })

      slice_t0 = FrameIntent.from_editor_state(waiting_state, nil, now).sessions_sidebar_slice

      slice_t1 =
        FrameIntent.from_editor_state(waiting_state, nil, now + 1_000).sessions_sidebar_slice

      assert is_integer(slice_t0.second_bucket)
      assert slice_t1.second_bucket == slice_t0.second_bucket + 1

      assert SessionsSidebarBuilder.slice_dep_key(slice_t0) !=
               SessionsSidebarBuilder.slice_dep_key(slice_t1)
    end

    test "subagent Stop sends Session.stop_child after confirmation", ctx do
      parent =
        Minga.Test.FakeTaskSession.start(
          ctx.editor,
          "Parent coordinator",
          {:working, subagents: ["Child researcher"]},
          observer: self()
        )

      wait_until(ctx, fn st ->
        Enum.any?(
          Map.values(st.agent_connection.tasks.entries),
          &(&1.title == "Child researcher")
        )
      end)

      state0 = editor_state(ctx)

      child_entry =
        state0.agent_connection.tasks.entries
        |> Map.values()
        |> Enum.find(&(&1.title == "Child researcher"))

      assert child_entry != nil

      opened = SessionsSidebarWorkflow.open(state0, saved_sessions: [])
      parent_key = live_row_key(opened, parent)
      child_key = "subagent:#{parent_key}:#{child_entry.task_id || inspect(child_entry.pid)}"

      sidebar =
        opened
        |> SessionsSidebarWorkflow.state()
        |> SessionsSidebar.toggle_subagents(parent_key)
        |> SessionsSidebar.select(child_key)

      shell = TraditionalState.put_sessions_sidebar(Runtime.state(opened.shell_runtime), sidebar)

      selected_child = %{
        opened
        | shell_runtime: Runtime.install_traditional_state(opened.shell_runtime, shell)
      }

      asked = SessionsSidebarWorkflow.run(selected_child, :sessions_stop)

      assert %{modal: {:prompt, %{prompt_ui: %{label: stop_label, context: stop_ctx}}}} =
               Runtime.state(asked.shell_runtime)

      assert stop_label =~ "Child researcher"

      # Local subagent with its own stop_target stops its running turn directly.
      stopped = MingaEditor.UI.Prompt.AgentSessionStopConfirm.on_submit("", asked, stop_ctx)
      child_pid = child_entry.pid
      assert_receive {:fake_task_stopped, ^child_pid, {"fake", "request-1"}}

      assert_receive msg
      assert {:handled, _settled} = MingaEditor.Agent.TurnRequest.response(stopped, msg)

      # A parent-managed child without a local stop_target stops via Session.stop_child on the parent.
      parent_managed =
        put_fake_entry(selected_child, child_pid, %{child_entry | stop_target: nil})

      asked_child = SessionsSidebarWorkflow.run(parent_managed, :sessions_stop)

      assert %{modal: {:prompt, %{prompt_ui: %{context: child_stop_ctx}}}} =
               Runtime.state(asked_child.shell_runtime)

      confirmed =
        MingaEditor.UI.Prompt.AgentSessionStopConfirm.on_submit("", asked_child, child_stop_ctx)

      child_id = child_entry.spawn.child_id
      assert_receive {:fake_child_stopped, ^parent, ^child_id}

      assert_receive reply_msg
      assert {:handled, settled} = MingaEditor.Agent.TurnRequest.response(confirmed, reply_msg)
      assert settled.shell_runtime.state.notice.message == "Stopping #{child_id}..."
    end

    @tag rendering: :enabled
    test "background retry countdown ticks once per second while foreground is idle with no input",
         ctx do
      fake =
        Minga.Test.FakeTaskSession.start(ctx.editor, "Background retry", :waiting,
          observer: self()
        )

      wait_until(ctx, fn st ->
        case Map.get(st.agent_connection.tasks.entries, fake) do
          %Entry{waiting: {:retry, _, _}} -> true
          _ -> false
        end
      end)

      _ = StoryboardSession.press(session(ctx), "SPC a l")
      await_sessions_ack(ctx)

      open_state = editor_state(ctx)
      assert SessionsSidebarWorkflow.state(open_state).retry_countdown_timer != nil

      initial_row = Enum.find(sessions_model(ctx).rows, &(&1.title == "Background retry"))
      assert initial_row != nil
      assert initial_row.subtitle =~ "Waiting · retry in "
      initial_subtitle = initial_row.subtitle

      # With zero user input and an idle foreground, the 1-second timer advances the committed frontend frame.
      wait_until(
        ctx,
        fn _st ->
          case Enum.find(sessions_model(ctx).rows, &(&1.title == "Background retry")) do
            %{subtitle: sub} ->
              sub =~ "Waiting · retry in " and sub != initial_subtitle

            _ ->
              false
          end
        end,
        timeout: 3_000
      )

      # Stopping the row cancels the retry timer and clears second_bucket even if Entry retains waiting metadata.
      :sys.replace_state(ctx.editor, fn st ->
        entry = Map.fetch!(st.agent_connection.tasks.entries, fake)
        assert match?({:retry, _, _}, entry.waiting)
        stopped_entry = %{entry | status: :stopped, stop_target: nil}

        st
        |> put_fake_entry(fake, stopped_entry)
        |> SessionsSidebarWorkflow.sync_retry_countdown()
      end)

      after_stop = editor_state(ctx)
      assert Entry.retrying?(Map.fetch!(after_stop.agent_connection.tasks.entries, fake)) == false
      assert SessionsSidebarWorkflow.state(after_stop).retry_countdown_timer == nil

      stopped_slice =
        FrameIntent.from_editor_state(after_stop, nil, System.os_time(:millisecond)).sessions_sidebar_slice

      assert stopped_slice.second_bucket == nil

      # Verify closing when no retry is active also leaves timer nil.
      _ = StoryboardSession.press(session(ctx), "q")
      assert SessionsSidebarWorkflow.state(editor_state(ctx)).retry_countdown_timer == nil
    end

    @tag rendering: :enabled
    test "x stops a previewed cross-project running local session in All projects without hitting Chat's read-only guard",
         ctx do
      fake =
        Minga.Test.FakeTaskSession.start(ctx.editor, "Cross-project live task", :working,
          observer: self()
        )

      await_task_synced(ctx, fake)

      id = "cross-live-#{System.unique_integer([:positive])}"

      :sys.replace_state(ctx.editor, fn st ->
        entry = Map.fetch!(st.agent_connection.tasks.entries, fake)

        conv =
          id
          |> MingaEditor.State.Conversation.new(
            MingaEditor.Agent.UIState.new(),
            "/other/project"
          )
          |> MingaEditor.State.Conversation.attach(fake)
          |> Map.put(:read_only_peek, "/other/project")

        st
        |> put_fake_entry(fake, %{entry | task_id: id})
        |> Conversations.open(conv)
        |> Conversations.remember(id)
        |> put_in(
          [Access.key!(:workspace), Access.key!(:file_tree), Access.key!(:project_root)],
          "/code/minga"
        )
      end)

      _ = StoryboardSession.press(session(ctx), "SPC a l")
      await_sessions_ack(ctx)
      _ = StoryboardSession.press(session(ctx), "F")

      wait_until(ctx, fn st ->
        SessionsSidebarWorkflow.state(st).project_scope == :all
      end)

      wait_until(ctx, fn _st ->
        case sessions_model(ctx) do
          %{rows: rows} -> Enum.any?(rows, &(&1.title == "Cross-project live task"))
          _ -> false
        end
      end)

      list = sessions_model(ctx)
      row = Enum.find(list.rows, &(&1.title == "Cross-project live task"))
      assert row != nil

      # Click/select the cross-project row explicitly so concurrent SessionStore entries never shift selection.
      send_gui_action_sync(ctx, {:surface_action, 7, list.offer, "visit", row.id})

      preview_state = editor_state(ctx)
      assert Conversations.session(preview_state) == fake
      assert Map.fetch!(preview_state.conversations, id).read_only_peek != nil
      assert SessionsSidebarWorkflow.state(preview_state).selected_key == "session:#{id}"

      # Confirm Stop from Sessions sidebar succeeds cleanly instead of hitting Chat's read-only guard.
      _ = StoryboardSession.press(session(ctx), "x")
      assert %{modal: {:prompt, _}} = Runtime.state(editor_state(ctx).shell_runtime)
      _ = StoryboardSession.press(session(ctx), "y")

      assert_receive {:fake_task_stopped, ^fake, {"fake", "request-1"}}

      assert_until_ready = fn ->
        wait_until(ctx, fn st -> st.agent_connection.turn_requests == %{} end)
      end

      assert_until_ready.()
    end

    @tag rendering: :enabled
    test "confirm_stop sends background turn and child stop requests asynchronously without blocking the Editor",
         ctx do
      test_pid = self()

      slow_turn_pid =
        spawn_link(fn ->
          receive do
            {:"$gen_call", from, {:stop_turn, target}} ->
              send(test_pid, {:stop_turn_held, self(), target})

              receive do
                :release_stop -> GenServer.reply(from, :ok)
              end
          end
        end)

      on_exit(fn -> if Process.alive?(slow_turn_pid), do: Process.exit(slow_turn_pid, :kill) end)

      :sys.replace_state(ctx.editor, fn st ->
        put_fake_entry(st, slow_turn_pid, %Entry{
          pid: slow_turn_pid,
          seq: 9,
          task_id: "slow-turn-task",
          title: "Slow background turn",
          started_at: System.os_time(:millisecond) - 2_000,
          changed_at: System.os_time(:millisecond) - 1_000,
          status: :thinking,
          stop_target: {"slow", "req-turn"}
        })
      end)

      _ = StoryboardSession.press(session(ctx), "SPC a l")
      await_sessions_ack(ctx)

      _ = StoryboardSession.press(session(ctx), "x")
      mid_state = send_key_sync(ctx, ?y)

      assert_receive {:stop_turn_held, ^slow_turn_pid, {"slow", "req-turn"}}

      # Editor responds immediately even though the background Session has not replied yet.
      assert %{modal: :none} = Runtime.state(mid_state.shell_runtime)
      assert map_size(mid_state.agent_connection.turn_requests) == 1

      send(slow_turn_pid, :release_stop)

      wait_until(ctx, fn st ->
        st.agent_connection.turn_requests == %{} and
          st.shell_runtime.state.notice.message == "Stopped: Slow background turn"
      end)

      # Now verify parent-managed child stop is likewise nonblocking.
      slow_parent =
        spawn_link(fn ->
          receive do
            {:"$gen_call", from, {:stop_child, child_id}} ->
              send(test_pid, {:stop_child_held, self(), child_id})

              receive do
                :release_child_stop -> GenServer.reply(from, :ok)
              end
          end
        end)

      child_pid = start_sidebar_session()
      on_exit(fn -> if Process.alive?(slow_parent), do: Process.exit(slow_parent, :kill) end)

      :sys.replace_state(ctx.editor, fn st ->
        st
        |> put_fake_entry(slow_parent, %Entry{
          pid: slow_parent,
          seq: 10,
          task_id: "slow-parent",
          title: "Slow parent",
          started_at: System.os_time(:millisecond) - 2_000,
          changed_at: System.os_time(:millisecond) - 1_000,
          status: :thinking
        })
        |> put_fake_entry(child_pid, %Entry{
          pid: child_pid,
          parent: slow_parent,
          spawn: %{child_id: "child-async-1", call: nil, session_id: "s-child", brief: "Sub"},
          seq: 11,
          task_id: "slow-child",
          title: "Slow child",
          started_at: System.os_time(:millisecond) - 1_500,
          changed_at: System.os_time(:millisecond) - 500,
          status: :thinking
        })
      end)

      opened = editor_state(ctx)

      asked_child =
        SessionsSidebarWorkflow.confirm_stop(opened, %{
          key: "subagent:session:slow-parent:slow-child",
          title: "Slow child",
          target: {:child, child_pid, slow_parent, "child-async-1"}
        })

      assert map_size(asked_child.agent_connection.turn_requests) == 1
      assert_receive {:stop_child_held, ^slow_parent, "child-async-1"}

      send(slow_parent, :release_child_stop)

      assert_receive child_reply_msg

      assert {:handled, settled_child} =
               MingaEditor.Agent.TurnRequest.response(asked_child, child_reply_msg)

      assert settled_child.agent_connection.turn_requests == %{}
      assert settled_child.shell_runtime.state.notice.message == "Stopping child-async-1..."
    end

    test "stops and opens retained output for job rows correlated to exact session, job, and epoch",
         ctx do
      now = System.os_time(:millisecond)
      dt = DateTime.from_unix!(div(now, 1_000))
      test_pid = self()

      fake_session =
        spawn(fn ->
          loop = fn self_fn ->
            receive do
              {:"$gen_call", from, {:cancel_job, session_id, job_id, epoch}} ->
                send(test_pid, {:cancel_job_called, session_id, job_id, epoch})
                GenServer.reply(from, :ok)
                self_fn.(self_fn)
            end
          end

          loop.(loop)
        end)

      on_exit(fn -> if Process.alive?(fake_session), do: Process.exit(fake_session, :kill) end)

      {:ok, token} = MingaAgent.Tool.Output.Reference.token("job-sess", String.duplicate("d", 32))

      {:ok, ref} =
        MingaAgent.Tool.Output.Reference.new(
          token: token,
          media_type: "text/plain",
          bytes: 8,
          sha256: MingaAgent.Tool.Output.Reference.digest("ok\nline\n")
        )

      running_job =
        MingaAgent.Session.JobLedger.Record.admit(
          "job-1",
          3,
          %{command: "mix test", cwd: ".", background?: true, timeout_secs: 60},
          dt
        )

      ended_job =
        MingaAgent.Session.JobLedger.Record.admit(
          "job-2",
          3,
          %{command: "mix dialyzer", cwd: ".", background?: true, timeout_secs: 60},
          dt
        )
        |> MingaAgent.Session.JobLedger.Record.settle(
          :failed,
          2,
          %{reference: ref, preview: "dialyzer failed"},
          dt
        )

      base_state = editor_state(ctx)

      entry = %Entry{
        pid: fake_session,
        seq: 1,
        task_id: "job-sess",
        title: "Job owner session",
        started_at: now - 10_000,
        changed_at: now - 1_000,
        status: :thinking,
        jobs: [running_job, ended_job]
      }

      tasks = %{
        base_state.agent_connection.tasks
        | entries: Map.put(base_state.agent_connection.tasks.entries, fake_session, entry)
      }

      state = %{
        base_state
        | agent_connection: %{base_state.agent_connection | tasks: tasks}
      }

      opened = SessionsSidebarWorkflow.open(state, now: now, saved_sessions: [])
      list = SessionsSidebarBuilder.build_for_editor(opened, true, now: now, saved_sessions: [])
      [_parent, j1, j2] = list.rows
      offer = SessionsSidebarWorkflow.state(opened).offer

      stopped =
        SessionsSidebarWorkflow.handle_surface_action(opened, offer, "stop_job", j1.id,
          now: now,
          saved_sessions: []
        )

      assert_receive {:cancel_job_called, "job-sess", "job-1", 3}
      assert stopped.shell_runtime.state.notice.message == "Stopped job-1"

      output_opened =
        SessionsSidebarWorkflow.handle_surface_action(opened, offer, "open_job_output", j2.id,
          now: now,
          saved_sessions: []
        )

      assert {:picker,
              %{
                picker_ui: %{
                  source: MingaEditor.UI.Picker.AgentRetainedOutputSource,
                  context: context
                }
              }} = output_opened.shell_runtime.state.modal

      assert context.origin == {:job, fake_session, "job-sess", "job-2", 3}
      assert context.reference == ref

      # TAB collapses and re-expands job rows under the session.
      collapsed =
        SessionsSidebarWorkflow.run(opened, :sessions_toggle_expand,
          now: now,
          saved_sessions: []
        )

      collapsed_list =
        SessionsSidebarBuilder.build_for_editor(collapsed, true, now: now, saved_sessions: [])

      assert Enum.map(collapsed_list.rows, & &1.title) == ["Job owner session"]

      reexpanded =
        SessionsSidebarWorkflow.run(collapsed, :sessions_toggle_expand,
          now: now,
          saved_sessions: []
        )

      reexpanded_list =
        SessionsSidebarBuilder.build_for_editor(reexpanded, true, now: now, saved_sessions: [])

      assert Enum.map(reexpanded_list.rows, & &1.title) == [
               "Job owner session",
               "mix test",
               "mix dialyzer"
             ]

      # Preview fallback reuses the existing *job-output:<id>* buffer without switching away from the conversation.
      preview_job =
        MingaAgent.Session.JobLedger.Record.admit(
          "job-preview",
          3,
          %{command: "echo hi", cwd: ".", background?: true, timeout_secs: 60},
          dt
        )
        |> MingaAgent.Session.JobLedger.Record.settle(
          :completed,
          0,
          %{reference: nil, preview: "hello preview"},
          dt
        )

      remote_node = ~c"other@example.invalid"
      remote_bin = List.to_string(remote_node)

      remote_pid =
        <<131, 88, 100, byte_size(remote_bin)::16, remote_bin::binary, 1::32, 0::32, 1::32>>
        |> :erlang.binary_to_term()

      remote_job =
        MingaAgent.Session.JobLedger.Record.admit(
          "job-remote",
          2,
          %{command: "sleep 60", cwd: ".", background?: true, timeout_secs: 60},
          dt
        )

      child_pid = spawn(fn -> Process.sleep(:infinity) end)
      on_exit(fn -> if Process.alive?(child_pid), do: Process.exit(child_pid, :kill) end)

      combo_tasks = %{
        state.agent_connection.tasks
        | entries:
            state.agent_connection.tasks.entries
            |> Map.put(fake_session, %{
              entry
              | jobs: [running_job, preview_job]
            })
            |> Map.put(child_pid, %Entry{
              pid: child_pid,
              parent: fake_session,
              seq: 2,
              task_id: "sub-combo",
              title: "Combo subagent",
              started_at: now - 5_000,
              changed_at: now - 1_000,
              status: :thinking
            })
            |> Map.put(remote_pid, %Entry{
              pid: remote_pid,
              seq: 3,
              task_id: "remote-sess",
              title: "Remote job owner",
              started_at: now - 5_000,
              changed_at: now - 1_000,
              status: :thinking,
              jobs: [remote_job]
            })
      }

      combo_state =
        %{state | agent_connection: %{state.agent_connection | tasks: combo_tasks}}
        |> SessionsSidebarWorkflow.open(now: now, saved_sessions: [])

      combo_list =
        SessionsSidebarBuilder.build_for_editor(combo_state, true, now: now, saved_sessions: [])

      preview_row = Enum.find(combo_list.rows, &(&1.subtitle =~ "job-preview"))
      remote_row = Enum.find(combo_list.rows, &(&1.subtitle =~ "job-remote"))
      combo_offer = SessionsSidebarWorkflow.state(combo_state).offer

      first_preview =
        SessionsSidebarWorkflow.handle_surface_action(
          combo_state,
          combo_offer,
          "open_job_output",
          preview_row.id,
          now: now,
          saved_sessions: []
        )

      second_preview =
        SessionsSidebarWorkflow.handle_surface_action(
          first_preview,
          combo_offer,
          "open_job_output",
          preview_row.id,
          now: now,
          saved_sessions: []
        )

      preview_buffers =
        Enum.filter(second_preview.workspace.buffers.list, fn buf ->
          Minga.Buffer.buffer_name(buf) == "*job-output:job-sess:job-preview:3*"
        end)

      assert length(preview_buffers) == 1

      assert second_preview.shell_runtime.state.notice.message ==
               "Showing preview for job-preview."

      # Preview-only jobs with the same job_id under different sessions use separate buffers.
      other_session = spawn(fn -> Process.sleep(:infinity) end)
      on_exit(fn -> if Process.alive?(other_session), do: Process.exit(other_session, :kill) end)

      other_preview_job =
        MingaAgent.Session.JobLedger.Record.admit(
          "job-preview",
          3,
          %{command: "echo other", cwd: ".", background?: true, timeout_secs: 60},
          dt
        )
        |> MingaAgent.Session.JobLedger.Record.settle(
          :completed,
          0,
          %{reference: nil, preview: "other session preview"},
          dt
        )

      two_session_tasks = %{
        second_preview.agent_connection.tasks
        | entries:
            Map.put(second_preview.agent_connection.tasks.entries, other_session, %Entry{
              pid: other_session,
              seq: 4,
              task_id: "other-job-sess",
              title: "Other job owner",
              started_at: now - 4_000,
              changed_at: now - 1_000,
              status: :idle,
              turns: 1,
              jobs: [other_preview_job]
            })
      }

      two_session_state =
        %{
          second_preview
          | agent_connection: %{second_preview.agent_connection | tasks: two_session_tasks}
        }
        |> SessionsSidebarWorkflow.open(now: now, saved_sessions: [])

      two_session_list =
        SessionsSidebarBuilder.build_for_editor(two_session_state, true,
          now: now,
          saved_sessions: []
        )

      other_preview_row =
        Enum.find(
          two_session_list.rows,
          &(&1.title == "echo other" and &1.subtitle =~ "job-preview")
        )

      two_session_offer = SessionsSidebarWorkflow.state(two_session_state).offer

      other_preview_opened =
        SessionsSidebarWorkflow.handle_surface_action(
          two_session_state,
          two_session_offer,
          "open_job_output",
          other_preview_row.id,
          now: now,
          saved_sessions: []
        )

      other_buf =
        Enum.find(other_preview_opened.workspace.buffers.list, fn buf ->
          Minga.Buffer.buffer_name(buf) == "*job-output:other-job-sess:job-preview:3*"
        end)

      assert is_pid(other_buf)
      assert Minga.Buffer.content(other_buf) == "other session preview"

      first_buf = hd(preview_buffers)
      assert Minga.Buffer.content(first_buf) == "hello preview"

      # Moving through job rows with j/k does not open the retained output picker modal.
      moved_to_job =
        SessionsSidebarWorkflow.run(opened, :sessions_next, now: now, saved_sessions: [])
        |> SessionsSidebarWorkflow.run(:sessions_next, now: now, saved_sessions: [])

      assert SessionsSidebarWorkflow.state(moved_to_job).selected_key ==
               "job:session:job-sess:job-2:3"

      refute match?(
               {:picker,
                %{picker_ui: %{source: MingaEditor.UI.Picker.AgentRetainedOutputSource}}},
               moved_to_job.shell_runtime.state.modal
             )

      # Explicit `o` (peek) still opens the retained output picker for the selected job row.
      explicit_opened =
        SessionsSidebarWorkflow.run(moved_to_job, :sessions_peek, now: now, saved_sessions: [])

      assert {:picker, %{picker_ui: %{source: MingaEditor.UI.Picker.AgentRetainedOutputSource}}} =
               explicit_opened.shell_runtime.state.modal

      remote_stopped =
        SessionsSidebarWorkflow.handle_surface_action(
          combo_state,
          combo_offer,
          "stop_job",
          remote_row.id,
          now: now,
          saved_sessions: []
        )

      assert remote_stopped.shell_runtime.state.notice.message ==
               "Stop a remote job from its own session."

      # TAB collapses both jobs and subagents together, then re-expands both together.
      combo_selected =
        SessionsSidebarWorkflow.open(
          %{state | agent_connection: %{state.agent_connection | tasks: combo_tasks}},
          selected_key: "session:job-sess",
          now: now,
          saved_sessions: []
        )

      combo_collapsed =
        SessionsSidebarWorkflow.run(combo_selected, :sessions_toggle_expand,
          now: now,
          saved_sessions: []
        )

      combo_collapsed_list =
        SessionsSidebarBuilder.build_for_editor(combo_collapsed, true,
          now: now,
          saved_sessions: []
        )

      refute Enum.any?(combo_collapsed_list.rows, &(&1.title in ["Combo subagent", "echo hi"]))

      combo_reexpanded =
        SessionsSidebarWorkflow.run(combo_collapsed, :sessions_toggle_expand,
          now: now,
          saved_sessions: []
        )

      combo_reexpanded_list =
        SessionsSidebarBuilder.build_for_editor(combo_reexpanded, true,
          now: now,
          saved_sessions: []
        )

      assert Enum.any?(combo_reexpanded_list.rows, &(&1.title == "Combo subagent"))
      assert Enum.any?(combo_reexpanded_list.rows, &(&1.title == "echo hi"))
    end
  end

  defp live_row_key(state, pid) do
    case Map.fetch!(state.agent_connection.tasks.entries, pid).task_id do
      id when is_binary(id) -> "session:#{id}"
      _ -> "live:#{inspect(pid)}"
    end
  end

  defp await_task_synced(ctx, pid) do
    wait_until(ctx, fn state ->
      case Map.get(state.agent_connection.tasks.entries, pid) do
        %Entry{stop_target: {_, _}} -> true
        _ -> false
      end
    end)
  end
end
