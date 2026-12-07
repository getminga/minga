defmodule MingaAgent.Session.WorktreeScopeTest do
  # The live file mutations and session admission share the Buffer registry.
  use MingaAgent.Test.PrefixSessionCase, async: false

  alias Minga.Config.Options
  alias Minga.Git.Stub, as: GitStub
  alias MingaAgent.Session
  alias MingaAgent.ToolApproval.Public
  alias MingaAgent.ToolApproval.Target

  setup context do
    sibling = Path.join(context.dir, "feature")
    File.mkdir_p!(Path.join(sibling, ".git"))
    File.write!(Path.join(context.project, "source.txt"), "main")
    File.write!(Path.join(sibling, "source.txt"), "feature")
    GitStub.set_root(context.project, context.project)
    GitStub.set_root(sibling, sibling)
    GitStub.set_worktrees(context.project, [context.project, sibling])

    GitStub.set_status(context.project, [
      %Minga.Git.StatusEntry{path: "main-only.txt", status: :modified, staged: false}
    ])

    GitStub.set_status(sibling, [
      %Minga.Git.StatusEntry{path: "feature-only.txt", status: :modified, staged: false}
    ])

    on_exit(fn ->
      GitStub.clear(context.project)
      GitStub.clear(sibling)
    end)

    %{sibling: sibling}
  end

  for decision <- [:approve, :reject] do
    @decision decision
    test "#{decision} controls the working root for subsequent relative tools", context do
      assert {:ok, _} = Options.set(context.options_name, :agent_tool_approval, :destructive)

      session =
        start_session(context,
          tool_calls: [
            {"set_worktree", %{"path" => "../feature"}, "select"},
            {"read_file", %{"path" => "source.txt"}, "read"},
            {"git_status", %{}, "status"}
          ]
        )

      assert :ok = Session.send_prompt(session, "Read the source in the selected checkout")

      assert_receive {:agent_event, ^session,
                      {:approval_pending, %Public{target: %Target{} = target}}},
                     5_000

      assert :ok = Session.respond_to_approval(session, target, @decision)
      await_done(session, "read_file")
      result = saved_tool_result(context, session, "read")
      assert result.metadata.is_error == false
      text = Enum.map_join(result.content, "", & &1.text)
      status = saved_tool_result(context, session, "status")
      assert status.metadata.is_error == false
      status_text = Enum.map_join(status.content, "", & &1.text)

      if @decision == :approve do
        assert text =~ "feature"
        refute text =~ "main"
        assert status_text =~ "feature-only.txt"
        refute status_text =~ "main-only.txt"
      else
        assert text =~ "main"
        refute text =~ "feature"
        assert status_text =~ "main-only.txt"
        refute status_text =~ "feature-only.txt"
      end
    end
  end

  test "an approved shell run invalidates the session's worktree list", context do
    GitStub.set_worktrees(context.project, [context.project])
    assert {:ok, _} = Options.set(context.options_name, :agent_tool_approval, :destructive)

    session =
      start_session(context,
        tool_calls: [
          {"read_file", %{"path" => "source.txt"}, "initial"},
          {"shell", %{"command" => "printf refreshed"}, "shell"},
          {"read_file", %{"path" => "../feature/source.txt"}, "sibling"}
        ]
      )

    assert :ok = Session.send_prompt(session, "Refresh the worktree and read it")

    assert_receive {:agent_event, ^session,
                    {:approval_pending, %Public{target: %Target{} = target}}},
                   5_000

    GitStub.set_worktrees(context.project, [context.project, context.sibling])
    assert :ok = Session.respond_to_approval(session, target, :approve)
    await_done(session, "read_file")
    result = saved_tool_result(context, session, "sibling")
    assert result.metadata.is_error == false
    assert Enum.map_join(result.content, "", & &1.text) =~ "feature"
  end
end
