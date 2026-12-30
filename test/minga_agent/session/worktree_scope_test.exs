defmodule MingaAgent.Session.WorktreeScopeTest do
  # The live file mutations and session admission share the Buffer registry.
  use MingaAgent.Test.PrefixSessionCase, async: false

  alias Minga.Buffer
  alias Minga.Config.Options
  alias Minga.Git.Stub, as: GitStub
  alias MingaAgent.ProjectView
  alias MingaAgent.Session
  alias MingaAgent.Test.RetainedContextFixture
  alias MingaAgent.Tool.Context
  alias MingaAgent.Tool.Output
  alias MingaAgent.Tool.Output.Revision
  alias MingaAgent.Tool.Spec
  alias MingaAgent.ToolApproval.Public
  alias MingaAgent.ToolApproval.Target
  alias MingaAgent.Tools
  alias MingaAgent.WorktreeScope

  setup context do
    sibling = Path.join(context.dir, "feature")
    git!(context.project, ["init"])
    hooks = Path.join(context.dir, "hooks")
    File.mkdir_p!(hooks)
    git!(context.project, ["config", "core.hooksPath", hooks])
    File.write!(Path.join(context.project, "source.txt"), "main")
    git!(context.project, ["add", "source.txt"])

    git!(context.project, [
      "-c",
      "user.name=Test",
      "-c",
      "user.email=test@example.org",
      "-c",
      "commit.gpgsign=false",
      "commit",
      "-m",
      "fixture"
    ])

    git!(context.project, ["worktree", "add", "--detach", sibling, "HEAD"])
    File.write!(Path.join(sibling, "source.txt"), "feature")
    %{sibling: sibling}
  end

  setup context do
    case context do
      %{git_backend: Minga.Git.System} -> :ok
      _ -> stub_worktrees(context)
    end
  end

  defp stub_worktrees(%{sibling: sibling} = context) do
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

    :ok
  end

  @tag git_backend: Minga.Git.System
  test "the selected Git backend discovers and uses a linked worktree", context do
    assert {:ok, _} = Options.set(context.options_name, :agent_tool_approval, :none)
    File.write!(Path.join(context.sibling, "linked-only.txt"), "new in the linked checkout")

    session =
      start_session(context,
        provider_opts: [git_backend: context.git_backend],
        tool_calls: [
          {"set_worktree", %{"path" => "../feature"}, "select"},
          {"git_status", %{}, "status"}
        ]
      )

    assert :ok = Session.send_prompt(session, "Show the status of the linked checkout")

    assert_receive {:agent_event, ^session,
                    {:approval_pending, %Public{name: "set_worktree", target: target}}}

    assert :ok = Session.respond_to_approval(session, target, :approve)
    await_done(session, "git_status")

    result = saved_tool_result(context, session, "status")
    refute result.metadata.is_error
    assert Enum.map_join(result.content, "", & &1.text) =~ "linked-only.txt"
  end

  for decision <- [:approve, :reject] do
    @decision decision
    test "#{decision} controls the working root for subsequent relative tools", context do
      assert {:ok, _} = Options.set(context.options_name, :agent_tool_approval, :destructive)
      assert {:ok, _} = Options.set(context.options_name, :agent_destructive_tools, ["shell"])

      session =
        start_session(context,
          tool_calls: [
            {"set_worktree", %{"path" => "../feature"}, "select"},
            {"read_file", %{"path" => "source.txt"}, "read"},
            {"git_status", %{}, "status"},
            {"shell", %{"command" => "pwd"}, "cwd"}
          ]
        )

      assert :ok = Session.send_prompt(session, "Read the source in the selected checkout")

      assert_receive {:agent_event, ^session,
                      {:approval_pending, %Public{target: %Target{} = target}}}

      assert :ok = Session.respond_to_approval(session, target, @decision)

      assert_receive {:agent_event, ^session,
                      {:approval_pending,
                       %Public{name: "shell", target: shell_target, preview: preview}}}

      expected_root = if @decision == :approve, do: context.sibling, else: context.project
      assert "cwd: #{expected_root}" in preview.lines
      assert :ok = Session.respond_to_approval(session, shell_target, :approve)
      await_done(session, "shell")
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
                    {:approval_pending, %Public{target: %Target{} = target}}}

    GitStub.set_worktrees(context.project, [context.project, context.sibling])
    assert :ok = Session.respond_to_approval(session, target, :approve)
    await_done(session, "read_file")
    result = saved_tool_result(context, session, "sibling")
    assert result.metadata.is_error == false
    assert Enum.map_join(result.content, "", & &1.text) =~ "feature"
  end

  test "root changes still wait for explicit approval when other tools are preapproved",
       context do
    assert {:ok, _} = Options.set(context.options_name, :agent_tool_approval, :none)

    assert {:ok, _} =
             Options.set(context.options_name, :agent_tool_permissions, %{
               "set_worktree" => "allow"
             })

    session =
      start_session(context,
        tool_calls: [
          {"set_worktree", %{"path" => "../feature"}, "select"},
          {"read_file", %{"path" => "source.txt"}, "read"}
        ]
      )

    assert :ok = Session.send_prompt(session, "Select the checkout")

    assert_receive {:agent_event, ^session,
                    {:approval_pending, %Public{name: "set_worktree", target: target}}}

    assert :ok = Session.respond_to_approval(session, target, :reject)
    await_done(session, "read_file")

    assert Enum.map_join(saved_tool_result(context, session, "read").content, "", & &1.text) =~
             "main"
  end

  test "approval shows and executes a relative edit in the selected checkout", ctx do
    assert {:ok, _} = Options.set(ctx.options_name, :agent_tool_approval, :destructive)

    assert {:ok, _} =
             Options.set(ctx.options_name, :agent_tool_permissions, %{"edit_file" => "ask"})

    path = "source.txt"

    args = %{
      "path" => path,
      "expected_revision" => read_revision(ctx.sibling, path),
      "edits" => [%{"old_text" => "feature", "new_text" => "updated"}]
    }

    cleanup_review_index(ctx.sibling)

    session =
      start_session(ctx,
        tool_calls: [
          {"set_worktree", %{"path" => "../feature"}, "select"},
          {"edit_file", args, "edit"}
        ]
      )

    assert :ok = Session.send_prompt(session, "Update the selected checkout's source")

    assert_receive {:agent_event, ^session,
                    {:approval_pending, %Public{name: "set_worktree", target: select}}}

    assert :ok = Session.respond_to_approval(session, select, :approve)

    assert_receive {:agent_event, ^session,
                    {:approval_pending,
                     %Public{name: "edit_file", target: edit, preview: preview}}}

    assert preview.lines == ["file: source.txt", "-feature", "+updated"]
    assert preview.numbers == [0, 1, 1]
    assert {preview.added, preview.removed} == {1, 1}

    assert :ok = Session.respond_to_approval(session, edit, :approve)
    await_done(session, "edit_file")

    assert File.read!(Path.join(ctx.sibling, path)) == "updated"
    assert File.read!(Path.join(ctx.project, path)) == "main"
  end

  test "an approved write cannot follow a retargeted symlink to a file with identical bytes",
       ctx do
    assert {:ok, _} =
             Options.set(ctx.options_name, :agent_tool_permissions, %{"write_file" => "ask"})

    first = Path.join(ctx.project, "source.txt")
    second = Path.join(ctx.project, "other.txt")
    link = Path.join(ctx.project, "alias.txt")
    File.write!(second, File.read!(first))
    File.ln_s!(first, link)

    args = %{
      "path" => "alias.txt",
      "mode" => "replace",
      "content" => "updated",
      "expected_revision" => read_revision(ctx.project, link)
    }

    session = start_session(ctx, tool_calls: [{"write_file", args, "write-alias"}])
    assert :ok = Session.send_prompt(session, "Update the file named by alias.txt")

    assert_receive {:agent_event, ^session,
                    {:approval_pending,
                     %Public{name: "write_file", target: target, preview: preview}}}

    assert preview.kind == :diff
    assert preview.lines == ["file: alias.txt", "-main", "+updated"]

    File.rm!(link)
    File.ln_s!(second, link)
    assert :ok = Session.respond_to_approval(session, target, :approve)
    await_done(session, "write_file")

    result = saved_tool_result(ctx, session, "write-alias")
    assert result.metadata.is_error
    assert Enum.map_join(result.content, "", & &1.text) =~ "write target"
    assert File.read!(first) == "main"
    assert File.read!(second) == "main"
  end

  test "a stale edit publishes only a target and reason and cannot execute on approval", ctx do
    assert {:ok, _} =
             Options.set(ctx.options_name, :agent_tool_permissions, %{"edit_file" => "ask"})

    path = "source.txt"
    absolute = Path.join(ctx.project, path)
    revision = read_revision(ctx.project, path)
    File.write!(absolute, "changed since the read")

    args = %{
      "path" => path,
      "expected_revision" => revision,
      "edits" => [%{"old_text" => "main", "new_text" => "updated"}]
    }

    session = start_session(ctx, tool_calls: [{"edit_file", args, "stale-edit"}])
    assert :ok = Session.send_prompt(session, "Update source.txt")

    assert_receive {:agent_event, ^session,
                    {:approval_pending,
                     %Public{
                       name: "edit_file",
                       target: target,
                       args: public_args,
                       preview: preview
                     }}}

    assert public_args == %{"path" => path}
    assert preview.kind == :target

    assert preview.lines == [
             "file: source.txt",
             "No diff is available: stale revision; read the file again"
           ]

    assert :ok = Session.respond_to_approval(session, target, :approve)
    await_done(session, "edit_file")

    result = saved_tool_result(ctx, session, "stale-edit")
    assert result.metadata.is_error
    assert Enum.map_join(result.content, "", & &1.text) =~ "stale revision"
    assert File.read!(absolute) == "changed since the read"
  end

  test "a sibling edit that waits for a save names the requested checkout path", ctx do
    path = Path.join(ctx.sibling, "source.txt")
    buffer = start_supervised!({Buffer.Process, file_path: path})
    cleanup_review_index(ctx.sibling)

    assert {:ok, _version} =
             Buffer.Process.replace_byte_range_if_version(
               buffer,
               Buffer.version(buffer),
               {0, 0},
               7,
               "changed",
               Buffer.EditSource.user()
             )

    {:ok, origin} = ProjectView.direct(ctx.project)
    retained = RetainedContextFixture.new(ctx.dir, "worktree-wait")
    owner = self()

    context =
      Context.new(
        project_root: ctx.project,
        project_view: origin,
        artifact_store: retained.artifact_store,
        metadata: %{
          worktree_views: [origin | WorktreeScope.discover(origin)],
          save_wait_callback: fn shown, waiting_on ->
            send(owner, {:waiting, shown, waiting_on})
          end
        }
      )

    read_context =
      Context.for_tool_call(context, retained.artifact_store, "worktree-wait", "read")

    read = Enum.find(Tools.all(), &(&1.name == "read_file"))
    assert {:ok, %Output{} = output} = Spec.build_callback(read, read_context).(%{"path" => path})

    edit_context =
      Context.for_tool_call(context, retained.artifact_store, "worktree-wait", "edit")

    edit = Enum.find(Tools.all(), &(&1.name == "edit_file"))

    args = %{
      "path" => path,
      "expected_revision" => Revision.token(output.revision),
      "edits" => [%{"old_text" => "changed", "new_text" => "updated"}]
    }

    call = Task.async(fn -> Spec.build_callback(edit, edit_context).(args) end)
    assert_receive {:waiting, ^path, ^buffer}
    assert :ok = Buffer.save(buffer)
    assert {:ok, text} = Task.await(call, :infinity)
    assert text =~ "Waited for the user to save #{path}, then made the edit."
    assert File.read!(path) == "updated"
    assert File.read!(Path.join(ctx.project, "source.txt")) == "main"
  end

  for restart <- [:provider, :session, :removed_worktree] do
    @restart restart
    test "the working root is restored after #{@restart}", context do
      calls = :atomics.new(1, [])

      client = fn model, messages, options ->
        with :ok <- Minga.Test.SessionCase.admit_mock_request!(messages, options) do
          chunks =
            case :atomics.add_get(calls, 1, 1) do
              1 ->
                response_chunks(true, 1,
                  tool_calls: [{"set_worktree", %{"path" => "../feature"}, "select"}]
                )

              3 ->
                response_chunks(true, 3,
                  tool_calls: [{"read_file", %{"path" => "source.txt"}, "restored-read"}]
                )

              5 ->
                response_chunks(true, 5,
                  tool_calls: [{"set_worktree", %{"path" => context.project}, "reselect"}]
                )

              6 ->
                response_chunks(true, 6,
                  tool_calls: [{"read_file", %{"path" => "source.txt"}, "reselected-read"}]
                )

              n ->
                response_chunks(false, n, [])
            end

          stream_response(model, chunks)
        end
      end

      opts = [
        provider_opts: [llm_client: client],
        session_opts: [
          provider_restart_backoff_base_ms: 30_000,
          provider_restart_backoff_max_ms: 30_000
        ]
      ]

      session = start_session(context, opts)
      assert :ok = Session.send_prompt(session, "Select the feature checkout")

      assert_receive {:agent_event, ^session,
                      {:approval_pending, %Public{name: "set_worktree", target: target}}}

      assert :ok = Session.respond_to_approval(session, target, :approve)
      await_done(session, "set_worktree")
      assert Session.editor_snapshot(session).working_folder == {:folder, context.sibling}

      session = restart_session(context, session, opts, @restart)

      assert :ok = Session.send_prompt(session, "Read source.txt")
      await_done(session, "read_file")
      result = saved_tool_result(context, session, "restored-read")
      text = Enum.map_join(result.content, "", & &1.text)

      if @restart == :removed_worktree do
        assert result.metadata.is_error
        assert text =~ "no longer registered"
        assert text =~ context.sibling
        assert text =~ "No tool ran"
        assert Session.editor_snapshot(session).working_folder == {:unavailable, :none}
        assert :ok = Session.send_prompt(session, "Return to the original project")

        assert_receive {:agent_event, ^session,
                        {:approval_pending, %Public{name: "set_worktree", target: target}}}

        assert :ok = Session.respond_to_approval(session, target, :approve)
        await_done(session, "read_file")
        assert Session.editor_snapshot(session).working_folder == {:project, context.project}
        reselected = saved_tool_result(context, session, "reselected-read")
        refute reselected.metadata.is_error
        assert Enum.map_join(reselected.content, "", & &1.text) =~ "main"
      else
        refute result.metadata.is_error
        assert text =~ "feature"
        refute text =~ "main"
      end
    end
  end

  defp restart_session(_context, session, _opts, :provider) do
    old_provider = Session.get_provider(session)
    Process.exit(old_provider, :kill)
    assert_receive {:agent_event, ^session, {:error, _message}}
    assert :ok = Session.restart_provider(session)
    assert Session.get_provider(session) != old_provider
    session
  end

  defp restart_session(context, session, opts, kind) do
    record = Session.session_id(session)
    assert :ok = stop_supervised!({:session, context.suffix})

    if kind == :removed_worktree,
      do: GitStub.set_worktrees(context.project, [context.project])

    restored = start_session(context, opts)
    assert :ok = Session.load_session(restored, record)
    restored
  end

  defp read_revision(root, path) do
    {:ok, view} = ProjectView.direct(root)
    retained = RetainedContextFixture.new(root, "preview-read")

    context =
      Context.new(
        project_root: root,
        project_view: view,
        artifact_store: retained.artifact_store,
        capture_key: retained.capture_key
      )

    assert {:ok, %Output{revision: revision}} = Context.capture_file(context, path)
    Revision.token(revision)
  end

  defp cleanup_review_index(root) do
    on_exit(fn ->
      case Registry.lookup(Minga.Session.ReviewIndex.Registry, root) do
        [{pid, _table}] ->
          DynamicSupervisor.terminate_child(Minga.Session.ReviewIndex.Supervisor, pid)

        [] ->
          :ok
      end
    end)
  end

  defp git!(root, args) do
    assert {_, 0} = System.cmd("git", args, cd: root, stderr_to_stdout: true)
    :ok
  end
end
