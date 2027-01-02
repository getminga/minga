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

  describe "accurate needs-you controls, sandbox details, and waiting countdowns (#6749)" do
    test "pending ask_user question never shows tool-approval buttons and offers Open session + Stop" do
      now = 1_700_000_000_000
      p_q = spawn_dummy_session()

      {:ok, question} =
        MingaAgent.Question.new("Which target file should hold the fixture?", [
          "Existing test",
          "New file"
        ])

      entries = %{
        p_q => %Entry{
          pid: p_q,
          seq: 1,
          task_id: "question-session",
          title: "Clarify retry fixture",
          started_at: now - 5_000,
          changed_at: now - 1_000,
          status: :thinking,
          question: {{"req-q1", "tc-q1"}, question},
          stop_target: {"rec-1", "req-q1"}
        }
      }

      state = editor_with_tasks(entries)
      list = SessionsSidebarBuilder.build_for_editor(state, true, now: now, saved_sessions: [])
      [row] = list.rows

      assert row.glyph == :waiting
      assert row.tone == :warning
      assert row.badge == "Waiting for your answer: Which target file should hold the fixture?"

      assert Enum.map(row.actions, &{&1.label, &1.key, &1.action_id}) == [
               {"Open session", "↩", "open_session"},
               {"Stop", "x", "stop_session"}
             ]

      refute Enum.any?(row.actions, &(&1.action_id in ["approve_once", "view_diff", "deny_once"]))
    end

    test "ADR-0012 save-wait row shows Waiting for you to save <file> and offers Open session + Stop" do
      now = 1_700_000_000_000
      p_save = spawn_dummy_session()

      entries = %{
        p_save => %Entry{
          pid: p_save,
          seq: 1,
          task_id: "save-wait-session",
          title: "Fix ledger invariant",
          started_at: now - 5_000,
          changed_at: now - 1_000,
          status: :tool_executing,
          save_waits: [{"tc-save", "lib/ledger.ex"}],
          stop_target: {"rec-2", "req-save"}
        }
      }

      state = editor_with_tasks(entries)
      list = SessionsSidebarBuilder.build_for_editor(state, true, now: now, saved_sessions: [])
      [row] = list.rows

      assert row.glyph == :waiting
      assert row.tone == :warning
      assert row.badge == "Waiting for you to save lib/ledger.ex"

      assert Enum.map(row.actions, &{&1.label, &1.key, &1.action_id}) == [
               {"Open session", "↩", "open_session"},
               {"Stop", "x", "stop_session"}
             ]

      refute Enum.any?(row.actions, &(&1.action_id in ["approve_once", "view_diff", "deny_once"]))
    end

    test "Offer.shell rule card includes Trust rule (l), Always (a), sandbox access lines, and Rule text" do
      now = 1_700_000_000_000
      p_rule = spawn_dummy_session()

      access = %MingaAgent.Tools.SandboxPolicy.Access{network: true}
      {:ok, rules} = MingaAgent.ShellRules.rules_for("gh pr view 6749", access)

      offer =
        Offer.shell(
          access: access,
          reason: "read the PR",
          rules: {:ok, rules},
          project_root: "repo"
        )

      target = Target.new("rule-session", "tc-1", "req-1")
      preview = Preview.new(:command, "gh pr view 6749", ["gh pr view 6749"])
      public = Public.new(target, "shell", %{"command" => "gh pr view 6749"}, preview, offer)
      approval = PendingApproval.new(p_rule, public)

      entries = %{
        p_rule => %Entry{
          pid: p_rule,
          seq: 1,
          task_id: "rule-session",
          title: "Inspect PR #6749",
          started_at: now - 5_000,
          changed_at: now - 1_000,
          status: :tool_executing,
          approval: approval
        }
      }

      state = editor_with_tasks(entries)
      list = SessionsSidebarBuilder.build_for_editor(state, true, now: now, saved_sessions: [])
      [row] = list.rows

      assert Enum.map(row.actions, &{&1.label, &1.key, &1.action_id, &1.tone}) == [
               {"Allow once", "y", "approve_once", :success},
               {"Trust rule", "l", "approve_rule", :none},
               {"Always", "a", "approve_session", :none},
               {"Diff", "=", "view_diff", :none},
               {"Deny", "n", "deny_once", :error}
             ]

      assert row.badge =~ "gh pr view 6749"
      assert row.badge =~ "Network access"
      assert row.badge =~ "Why: read the PR"
      assert row.badge =~ "Rule: #{offer.rule_text}"
    end

    test "protected-file approval keeps preview headline and access line once without duplicating lines" do
      now = 1_700_000_000_000
      p_prot = spawn_dummy_session()

      offer = Offer.single_request(["Protected file: .env"])
      target = Target.new("prot-session", "tc-1", "req-1")
      preview = Preview.new(:diff, ".env", ["PORT=4000"])
      public = Public.new(target, "edit_file", %{"path" => ".env"}, preview, offer)
      approval = PendingApproval.new(p_prot, public)

      entries = %{
        p_prot => %Entry{
          pid: p_prot,
          seq: 1,
          task_id: "prot-session",
          title: "Update local env",
          started_at: now - 5_000,
          changed_at: now - 1_000,
          status: :tool_executing,
          approval: approval
        }
      }

      state = editor_with_tasks(entries)
      list = SessionsSidebarBuilder.build_for_editor(state, true, now: now, saved_sessions: [])
      [row] = list.rows

      assert row.badge == "PORT=4000\nProtected file: .env"
    end

    test "Offer.single_request card offers only Allow once, Diff, and Deny" do
      now = 1_700_000_000_000
      p_single = spawn_dummy_session()

      offer = Offer.single_request()
      target = Target.new("single-session", "tc-1", "req-1")

      preview =
        Preview.new(:command, "git push --force-with-lease", ["git push --force-with-lease"])

      public =
        Public.new(target, "shell", %{"command" => "git push --force-with-lease"}, preview, offer)

      approval = PendingApproval.new(p_single, public)

      entries = %{
        p_single => %Entry{
          pid: p_single,
          seq: 1,
          task_id: "single-session",
          title: "Push branch",
          started_at: now - 5_000,
          changed_at: now - 1_000,
          status: :tool_executing,
          approval: approval
        }
      }

      state = editor_with_tasks(entries)
      list = SessionsSidebarBuilder.build_for_editor(state, true, now: now, saved_sessions: [])
      [row] = list.rows

      assert Enum.map(row.actions, &{&1.label, &1.key, &1.action_id}) == [
               {"Allow once", "y", "approve_once"},
               {"Diff", "=", "view_diff"},
               {"Deny", "n", "deny_once"}
             ]
    end

    test "waiting session with retry countdown sits in top attention bucket with Entry.reason subtitle" do
      now = 1_700_000_000_000
      p_wait = spawn_dummy_session()
      p_done = spawn_dummy_session()

      entries = %{
        p_wait => %Entry{
          pid: p_wait,
          seq: 1,
          task_id: "wait-session",
          title: "Retryable rate-limited turn",
          model: "claude-sonnet-4-6",
          started_at: now - 60_000,
          changed_at: now - 2_000,
          status: :thinking,
          waiting: {:retry, now + 40_000, "rate limited"}
        },
        p_done => %Entry{
          pid: p_done,
          seq: 2,
          task_id: "done-session",
          title: "Finished older turn",
          started_at: now - 120_000,
          changed_at: now - 30_000,
          last_message_at: now - 30_000,
          worked?: true,
          status: :idle
        }
      }

      state = editor_with_tasks(entries)
      list = SessionsSidebarBuilder.build_for_editor(state, true, now: now, saved_sessions: [])

      assert Enum.map(list.rows, & &1.title) == [
               "Retryable rate-limited turn",
               "Today",
               "Finished older turn"
             ]

      [wait_row | _] = list.rows
      assert wait_row.glyph == :waiting
      assert wait_row.tone == :muted
      assert wait_row.subtitle == "Waiting · retry in 40 s · rate limited"
    end

    test "projects background jobs and services beneath owning session with correlated Output and Stop controls" do
      now = 1_700_000_000_000
      dt = DateTime.from_unix!(div(now, 1_000))
      p_session = spawn_dummy_session()

      {:ok, token} =
        MingaAgent.Tool.Output.Reference.token("sess-jobs", String.duplicate("a", 32))

      {:ok, output_ref} =
        MingaAgent.Tool.Output.Reference.new(
          token: token,
          media_type: "text/plain",
          bytes: 12,
          sha256: MingaAgent.Tool.Output.Reference.digest("hello world\n")
        )

      admit = fn id, epoch, opts ->
        MingaAgent.Session.JobLedger.Record.admit(
          id,
          epoch,
          Map.merge(
            %{command: "mix test", cwd: ".", background?: true, timeout_secs: 60},
            Map.new(opts)
          ),
          dt
        )
      end

      running_job = admit.("job-1", 1, [])

      ready_service =
        admit.("job-2", 1, name: "web", ready: %{pattern: "ready", port: nil})
        |> MingaAgent.Session.JobLedger.Record.readiness(:ready)

      not_ready_service =
        admit.("job-3", 1, name: "api", ready: %{pattern: "ready", port: nil})
        |> MingaAgent.Session.JobLedger.Record.readiness(:timed_out)

      failed_job =
        admit.("job-4", 2, command: "mix dialyzer")
        |> MingaAgent.Session.JobLedger.Record.settle(
          :failed,
          2,
          %{reference: output_ref, preview: "failed output"},
          dt
        )

      interrupted_job =
        admit.("job-5", 2, command: "mix credo")
        |> MingaAgent.Session.JobLedger.Record.interrupt(:restart, dt)

      entries = %{
        p_session => %Entry{
          pid: p_session,
          seq: 1,
          task_id: "sess-jobs",
          title: "Run checks",
          started_at: now - 60_000,
          changed_at: now - 1_000,
          status: :thinking,
          jobs: [running_job, ready_service, not_ready_service, failed_job, interrupted_job]
        }
      }

      state = editor_with_tasks(entries)
      idx = SessionsSidebarBuilder.index(state, %SessionsSidebar{}, now, [], [])
      assert idx.working_count == 1
      assert idx.failed_count == 0

      list = SessionsSidebarBuilder.build_for_editor(state, true, now: now, saved_sessions: [])
      [parent, j1, j2, j3, j4, j5] = list.rows

      assert parent.title == "Run checks"
      assert Enum.map([j1, j2, j3, j4, j5], & &1.depth) == [1, 1, 1, 1, 1]
      assert Enum.all?([j1, j2, j3, j4, j5], &(&1.parent_id == parent.id))

      assert j1.subtitle == "Job · job-1"
      assert Enum.map(j1.actions, & &1.action_id) == ["stop_job"]

      assert j2.subtitle == "Service · ready · job-2"
      assert j2.glyph == :service
      assert j2.tone == :success
      assert Enum.map(j2.actions, & &1.action_id) == ["stop_job"]

      assert j3.subtitle == "Service · not ready · job-3"
      assert j3.glyph == :warning
      assert j3.tone == :warning
      assert Enum.map(j3.actions, & &1.action_id) == ["stop_job"]

      assert j4.subtitle == "Job · failed (exit 2) · job-4"
      assert j4.glyph == :failed
      assert j4.tone == :error
      assert Enum.map(j4.actions, & &1.action_id) == ["open_job_output"]

      assert j5.subtitle == "Job · interrupted (restart) · job-5"
      assert j5.glyph == :warning
      assert j5.tone == :warning
      assert j5.actions == []
    end

    test "surfaces Unknown, Blocked, and Interrupted outcomes for saved sessions instead of Saved" do
      now = 1_700_000_000_000
      ts = DateTime.to_iso8601(DateTime.from_unix!(div(now - 60_000, 1_000)))

      base = %{
        timestamp: ts,
        last_message_at: ts,
        custom_title: nil,
        model_name: "claude-sonnet-4-6",
        provider_name: "anthropic",
        preview: "Saved task",
        recent_messages: "",
        message_count: 2,
        turn_count: 1,
        cost: 0.0,
        archived?: false,
        project_path: nil,
        continuation_kind: :lossless
      }

      saved = [
        Map.merge(base, %{id: "s-unknown", title: "Historical turn", saved_outcome: :unknown}),
        Map.merge(base, %{id: "s-blocked", title: "Blocked task", saved_outcome: :blocked}),
        Map.merge(base, %{
          id: "s-interrupted",
          title: "Restarted task",
          saved_outcome: :interrupted
        })
      ]

      state = editor_with_tasks(%{})
      list = SessionsSidebarBuilder.build_for_editor(state, true, now: now, saved_sessions: saved)
      rows = Enum.reject(list.rows, &(&1.title == "Today"))
      by_title = Map.new(rows, &{&1.title, &1})

      assert by_title["Historical turn"].subtitle == "Unknown · Sonnet 4.6"
      assert by_title["Historical turn"].glyph == :waiting
      assert by_title["Historical turn"].tone == :muted

      assert by_title["Blocked task"].subtitle == "Blocked · Sonnet 4.6"
      assert by_title["Blocked task"].glyph == :waiting
      assert by_title["Blocked task"].tone == :warning

      assert by_title["Restarted task"].subtitle == "Interrupted · Sonnet 4.6"
      assert by_title["Restarted task"].glyph == :warning
      assert by_title["Restarted task"].tone == :warning
    end

    test "distinguishes verification_failed, blocked, and interrupted live sessions from done" do
      now = 1_700_000_000_000
      dt = DateTime.from_unix!(div(now, 1_000))
      p_vf = spawn_dummy_session()
      p_blocked = spawn_dummy_session()
      p_int = spawn_dummy_session()

      blocked_todo = %MingaAgent.TodoItem{
        id: "b1",
        description: "Wait for review",
        status: :blocked
      }

      interrupted_job =
        MingaAgent.Session.JobLedger.Record.admit(
          "job-1",
          1,
          %{command: "mix test", cwd: ".", background?: true, timeout_secs: 60},
          dt
        )
        |> MingaAgent.Session.JobLedger.Record.interrupt(:restart, dt)

      entries = %{
        p_vf => %Entry{
          pid: p_vf,
          seq: 1,
          task_id: "vf",
          title: "Verify failed",
          started_at: now - 10_000,
          changed_at: now - 1_000,
          status: :idle,
          turns: 1,
          check_failed?: true
        },
        p_blocked => %Entry{
          pid: p_blocked,
          seq: 2,
          task_id: "bl",
          title: "Blocked checklist",
          started_at: now - 10_000,
          changed_at: now - 2_000,
          status: :idle,
          turns: 1,
          activity: %MingaEditor.Agent.Activity{todos: [blocked_todo]}
        },
        p_int => %Entry{
          pid: p_int,
          seq: 3,
          task_id: "in",
          title: "Interrupted session",
          started_at: now - 10_000,
          changed_at: now - 3_000,
          status: :idle,
          turns: 1,
          jobs: [interrupted_job]
        }
      }

      state = editor_with_tasks(entries)
      list = SessionsSidebarBuilder.build_for_editor(state, true, now: now, saved_sessions: [])
      by_title = Map.new(list.rows, &{&1.title, &1})

      assert by_title["Verify failed"].glyph == :failed
      assert by_title["Verify failed"].subtitle == "Failed · verification failed"

      assert by_title["Blocked checklist"].glyph == :waiting
      assert by_title["Blocked checklist"].tone == :warning
      assert by_title["Blocked checklist"].subtitle == "Blocked · checklist item blocked"

      assert by_title["Interrupted session"].glyph == :warning
      assert by_title["Interrupted session"].tone == :warning
      assert by_title["Interrupted session"].subtitle == "Interrupted"
    end

    test "active scope and query filter preserve parent sessions for matching job rows and keep saved blocked rows consistent" do
      now = 1_700_000_000_000
      dt = DateTime.from_unix!(div(now, 1_000))
      ts = DateTime.to_iso8601(DateTime.from_unix!(div(now - 60_000, 1_000)))
      p_done = spawn_dummy_session()

      running_job =
        MingaAgent.Session.JobLedger.Record.admit(
          "job-9",
          1,
          %{command: "mix phoenix.server", cwd: ".", background?: true, timeout_secs: 60},
          dt
        )

      entries = %{
        p_done => %Entry{
          pid: p_done,
          seq: 1,
          task_id: "done-with-job",
          title: "Unrelated parent title",
          started_at: now - 60_000,
          changed_at: now - 1_000,
          status: :idle,
          turns: 1,
          jobs: [running_job]
        }
      }

      saved_blocked = [
        %{
          id: "saved-blocked",
          timestamp: ts,
          last_message_at: ts,
          title: "Saved blocked session",
          custom_title: nil,
          model_name: "claude-sonnet-4-6",
          provider_name: "anthropic",
          preview: "Saved blocked",
          recent_messages: "",
          message_count: 2,
          turn_count: 1,
          cost: 0.0,
          archived?: false,
          project_path: nil,
          continuation_kind: :lossless,
          saved_outcome: :blocked
        }
      ]

      state = editor_with_tasks(entries)

      active_idx =
        SessionsSidebarBuilder.index(
          state,
          %SessionsSidebar{visible?: true, scope: :active},
          now,
          saved_blocked,
          []
        )

      assert active_idx.active_count == 0

      assert Enum.map(active_idx.entries, & &1.title) == [
               "Today",
               "Unrelated parent title",
               "mix phoenix.server"
             ]

      query_idx =
        SessionsSidebarBuilder.index(
          state,
          %SessionsSidebar{
            visible?: true,
            query: "phoenix",
            collapsed_jobs: MapSet.new(["session:done-with-job"])
          },
          now,
          saved_blocked,
          []
        )

      assert Enum.map(query_idx.entries, & &1.title) == [
               "Today",
               "Unrelated parent title",
               "mix phoenix.server"
             ]

      all_idx =
        SessionsSidebarBuilder.index(
          state,
          %SessionsSidebar{visible?: true, scope: :all},
          now,
          saved_blocked,
          []
        )

      saved_row = Enum.find(all_idx.entries, &(&1.session_id == "saved-blocked"))
      assert saved_row.state == :blocked
      assert saved_row.bucket == :today
    end

    test "expanding a worker subagent projects its running jobs with owner-bound controls" do
      now = 1_700_000_000_000
      dt = DateTime.from_unix!(div(now, 1_000))
      p_parent = spawn_dummy_session()
      p_worker = spawn_dummy_session()

      worker_job =
        MingaAgent.Session.JobLedger.Record.admit(
          "job-w1",
          4,
          %{
            command: "mix test test/worker_test.exs",
            cwd: ".",
            background?: true,
            timeout_secs: 60
          },
          dt
        )

      entries = %{
        p_parent => %Entry{
          pid: p_parent,
          seq: 1,
          task_id: "parent-sess",
          title: "Coordinator",
          started_at: now - 60_000,
          changed_at: now - 1_000,
          status: :idle,
          turns: 1
        },
        p_worker => %Entry{
          pid: p_worker,
          parent: p_parent,
          seq: 2,
          task_id: "worker-sess",
          title: "Worker agent",
          started_at: now - 30_000,
          changed_at: now - 500,
          status: :thinking,
          jobs: [worker_job]
        }
      }

      sidebar = %SessionsSidebar{
        visible?: true,
        expanded_subagents: MapSet.new(["session:parent-sess"])
      }

      state = editor_with_tasks(entries, sidebar)
      list = SessionsSidebarBuilder.build_for_editor(state, true, now: now, saved_sessions: [])

      parent_row = Enum.find(list.rows, &(&1.title == "Coordinator"))
      worker_row = Enum.find(list.rows, &(&1.title == "Worker agent"))
      job_row = Enum.find(list.rows, &(&1.title == "mix test test/worker_test.exs"))

      assert worker_row.depth == 1
      assert worker_row.parent_id == parent_row.id
      assert job_row.depth == 2
      assert job_row.parent_id == worker_row.id
      assert job_row.subtitle == "Job · job-w1"
      assert Enum.map(job_row.actions, & &1.action_id) == ["stop_job"]

      idx = SessionsSidebarBuilder.index(state, sidebar, now, [], [])
      job_entry = Enum.find(idx.entries, &(&1.kind == :job))
      assert job_entry.pid == p_worker
      assert job_entry.session_id == "worker-sess"
      assert job_entry.job_epoch == 4

      query_idx =
        SessionsSidebarBuilder.index(
          state,
          %SessionsSidebar{visible?: true, query: "worker_test"},
          now,
          [],
          []
        )

      assert Enum.map(query_idx.entries, & &1.title) == [
               "Today",
               "Coordinator",
               "Worker agent",
               "mix test test/worker_test.exs"
             ]
    end

    test "reopening a saved Unknown session keeps its Unknown outcome until new work produces evidence" do
      now = 1_700_000_000_000
      ts = DateTime.to_iso8601(DateTime.from_unix!(div(now - 60_000, 1_000)))
      p_reopened = spawn_dummy_session()

      saved = [
        %{
          id: "reopened-unknown",
          timestamp: ts,
          last_message_at: ts,
          title: "Reopened historical session",
          custom_title: nil,
          model_name: "claude-sonnet-4-6",
          provider_name: "anthropic",
          preview: "old prompt",
          recent_messages: "",
          message_count: 2,
          turn_count: 1,
          cost: 0.0,
          archived?: false,
          project_path: nil,
          continuation_kind: :lossless,
          saved_outcome: :unknown
        }
      ]

      entries = %{
        p_reopened => %Entry{
          pid: p_reopened,
          seq: 1,
          task_id: "reopened-unknown",
          title: "Reopened historical session",
          started_at: now - 5_000,
          changed_at: now - 1_000,
          status: :idle,
          turns: 0
        }
      }

      state = editor_with_tasks(entries)
      idx = SessionsSidebarBuilder.index(state, %SessionsSidebar{visible?: true}, now, saved, [])
      row = Enum.find(idx.entries, &(&1.session_id == "reopened-unknown"))
      assert row.state == :unknown
      assert row.subtitle == "Unknown"

      list = SessionsSidebarBuilder.build_for_editor(state, true, now: now, saved_sessions: saved)
      wire_row = Enum.find(list.rows, &(&1.title == "Reopened historical session"))
      assert wire_row.glyph == :waiting
      assert wire_row.tone == :muted
      assert wire_row.subtitle == "Unknown"
    end
  end
end
