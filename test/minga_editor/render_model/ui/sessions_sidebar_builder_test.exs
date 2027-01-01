defmodule MingaEditor.RenderModel.UI.SessionsSidebarBuilderTest do
  @moduledoc "Pure projection tests for `SessionsSidebarBuilder` attention counts and archived live session visibility."

  use ExUnit.Case, async: true

  alias MingaAgent.ToolApproval.{Offer, Preview, Public, Target}
  alias MingaEditor.Agent.PendingApproval
  alias MingaEditor.Agent.Tasks.Entry
  alias MingaEditor.Agent.WorkspaceStatus
  alias MingaEditor.RenderModel.UI.SessionsSidebarBuilder
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.SessionsSidebar

  defp spawn_dummy_session do
    pid = spawn(fn -> receive do: (:stop -> :ok) end)

    on_exit(fn ->
      send(pid, :stop)
    end)

    pid
  end

  defp fake_approval(pid, command) do
    n = System.unique_integer([:positive])
    target = Target.new("session-#{n}", "tc-#{n}", "req-#{n}")
    preview = Preview.new(:command, command, [command])
    public = Public.new(target, "shell", %{"command" => command}, preview, %Offer{})
    PendingApproval.new(pid, public)
  end

  defp editor_with_tasks(entries, sidebar \\ %SessionsSidebar{visible?: true, offer: 1}) do
    base = %EditorState{workspace: %MingaEditor.Session.State{}}
    shell = TraditionalState.put_sessions_sidebar(Runtime.state(base.shell_runtime), sidebar)

    %{
      base
      | agent_connection: %MingaEditor.State.AgentConnection{
          tasks: %MingaEditor.Agent.Tasks{entries: entries}
        },
        shell_runtime: Runtime.install_traditional_state(base.shell_runtime, shell)
    }
  end

  test "archived live session with an unresolved wait stays counted and visible in :all, :active, and :archived, matching WorkspaceStatus" do
    now = 1_700_000_000_000
    p_wait = spawn_dummy_session()
    p_idle = spawn_dummy_session()

    entries = %{
      p_wait => %Entry{
        pid: p_wait,
        seq: 1,
        task_id: "arch-wait",
        title: "Archived waiter",
        started_at: now - 5_000,
        changed_at: now - 1_000,
        status: :tool_executing,
        approval: fake_approval(p_wait, "mix test")
      },
      p_idle => %Entry{
        pid: p_idle,
        seq: 2,
        task_id: "arch-idle",
        title: "Archived idle",
        started_at: now - 10_000,
        changed_at: now - 8_000,
        status: :idle
      }
    }

    saved = [
      %{
        id: "arch-wait",
        title: "Archived waiter",
        archived?: true,
        last_message_at: now - 60_000
      },
      %{
        id: "arch-idle",
        title: "Archived idle",
        archived?: true,
        last_message_at: now - 120_000
      }
    ]

    state = editor_with_tasks(entries)
    assert WorkspaceStatus.needs_you_count(state) == 1
    assert SessionsSidebarBuilder.needs_you_count(state) == 1

    for scope <- [:all, :active, :archived] do
      sidebar = %SessionsSidebar{visible?: true, offer: 1, scope: scope}
      scoped_state = editor_with_tasks(entries, sidebar)
      idx = SessionsSidebarBuilder.index(scoped_state, sidebar, now, saved)

      assert idx.needs_you_count == 1
      assert idx.active_count == 1
      assert Enum.any?(idx.entries, &(&1.session_id == "arch-wait"))

      if scope == :archived do
        assert Enum.any?(idx.entries, &(&1.session_id == "arch-idle"))
      else
        refute Enum.any?(idx.entries, &(&1.session_id == "arch-idle"))
      end

      list =
        SessionsSidebarBuilder.build_for_editor(scoped_state, true,
          now: now,
          saved_sessions: saved
        )

      assert list.status == :waiting

      assert %{value: "1", tone: :warning} =
               Enum.find(list.controls, &(&1.action_id == "scope_active"))

      assert Enum.any?(list.rows, &(&1.title == "Archived waiter" and &1.glyph == :waiting))
    end
  end

  test "archived parent session remains visible in :all and :active when a child subagent needs attention" do
    now = 1_700_000_000_000
    p_parent = spawn_dummy_session()
    p_child = spawn_dummy_session()

    entries = %{
      p_parent => %Entry{
        pid: p_parent,
        seq: 1,
        task_id: "arch-parent",
        title: "Archived parent",
        started_at: now - 5_000,
        changed_at: now - 2_000,
        status: :thinking
      },
      p_child => %Entry{
        pid: p_child,
        parent: p_parent,
        seq: 2,
        task_id: "arch-child",
        title: "Waiting subagent",
        started_at: now - 4_000,
        changed_at: now - 1_000,
        status: :tool_executing,
        approval: fake_approval(p_child, "mix format")
      }
    }

    saved = [
      %{
        id: "arch-parent",
        title: "Archived parent",
        archived?: true,
        last_message_at: now - 60_000
      }
    ]

    for scope <- [:all, :active, :archived] do
      sidebar = %SessionsSidebar{
        visible?: true,
        offer: 1,
        scope: scope,
        expanded_subagents: MapSet.new(["session:arch-parent"])
      }

      state = editor_with_tasks(entries, sidebar)
      assert WorkspaceStatus.needs_you_count(state) == 1

      idx = SessionsSidebarBuilder.index(state, sidebar, now, saved)
      assert idx.needs_you_count == 1
      assert idx.active_count == 1
      assert Enum.any?(idx.entries, &(&1.session_id == "arch-parent"))

      assert Enum.any?(
               idx.entries,
               &(&1.session_id == "arch-child" and &1.archived? == false and
                   &1.parent_archived? == true and
                   SessionsSidebarBuilder.archived_visibility?(&1))
             )

      list =
        SessionsSidebarBuilder.build_for_editor(state, true, now: now, saved_sessions: saved)

      parent_row = Enum.find(list.rows, &(&1.title == "Archived parent"))
      child_row = Enum.find(list.rows, &(&1.title == "Waiting subagent"))

      assert Enum.any?(parent_row.actions, &(&1.action_id == "restore"))
      refute Enum.any?(child_row.actions, &(&1.action_id in ["restore", "archive"]))
    end
  end

  test "subagent row under an active parent keeps archive visibility false and omits archive hover controls" do
    now = 1_700_000_000_000
    p_parent = spawn_dummy_session()
    p_child = spawn_dummy_session()

    entries = %{
      p_parent => %Entry{
        pid: p_parent,
        seq: 1,
        task_id: "active-parent",
        title: "Active parent",
        started_at: now - 5_000,
        changed_at: now - 2_000,
        status: :thinking
      },
      p_child => %Entry{
        pid: p_child,
        parent: p_parent,
        seq: 2,
        task_id: "active-child",
        title: "Active subagent",
        started_at: now - 4_000,
        changed_at: now - 1_000,
        status: :idle
      }
    }

    sidebar = %SessionsSidebar{
      visible?: true,
      offer: 1,
      scope: :all,
      expanded_subagents: MapSet.new(["session:active-parent"])
    }

    state = editor_with_tasks(entries, sidebar)
    idx = SessionsSidebarBuilder.index(state, sidebar, now, [])
    child_entry = Enum.find(idx.entries, &(&1.session_id == "active-child"))
    assert child_entry.archived? == false
    assert child_entry.parent_archived? == false
    refute SessionsSidebarBuilder.archived_visibility?(child_entry)

    list = SessionsSidebarBuilder.build_for_editor(state, true, now: now, saved_sessions: [])
    parent_row = Enum.find(list.rows, &(&1.title == "Active parent"))
    child_row = Enum.find(list.rows, &(&1.title == "Active subagent"))

    assert Enum.any?(parent_row.actions, &(&1.action_id == "archive"))
    refute Enum.any?(child_row.actions, &(&1.action_id in ["restore", "archive"]))
  end
end
