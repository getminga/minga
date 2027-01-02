defmodule MingaAgent.Session.ProtectedPathsApprovalTest do
  use MingaAgent.Test.PrefixSessionCase, async: true

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Config.Loader
  alias Minga.Config.Options
  alias Minga.Frontend.Adapter.GUI.AgentChatMessageCodec
  alias Minga.LSP.WorkspaceEdit
  alias Minga.RenderModel.UI.AgentChat.ApprovalView
  alias Minga.Test.TranscriptFixture
  alias MingaAgent.ProjectView
  alias MingaAgent.Session
  alias MingaAgent.Test.RetainedContextFixture
  alias MingaAgent.Tool.Context, as: ToolContext
  alias MingaAgent.Tool.Output
  alias MingaAgent.Tool.Output.Revision
  alias MingaAgent.Tool.Spec
  alias MingaAgent.ToolApproval.Offer
  alias MingaAgent.ToolApproval.Public
  alias MingaAgent.ToolCall
  alias MingaAgent.Tools.WorkspaceEditApplier
  alias MingaEditor.Agent.PendingApproval
  alias MingaEditor.Agent.PromptBuffer
  alias MingaEditor.Agent.Tasks
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Agent.UIState.Panel
  alias MingaEditor.Extension.PanelOffers
  alias MingaEditor.Frontend.Emit.Context
  alias MingaEditor.Layout
  alias MingaEditor.RenderModel.UI.AgentChatBuilder
  alias MingaEditor.RenderModel.UI.TasksDrawerBuilder
  alias MingaEditor.RenderPipeline.Content
  alias MingaEditor.RenderPipeline.Input
  alias MingaEditor.RenderPipeline.Intent
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.Renderer.TranscriptUpdate
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.ActMenuWorkflow
  alias MingaEditor.Shell.Traditional.Drawers
  alias MingaEditor.Shell.Traditional.State, as: TraditionalState
  alias MingaEditor.State.Agent, as: AgentState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.{Conversation, Conversations, Windows}
  alias MingaEditor.Window

  @moduletag :share_null_journal
  @moduletag :share_artifact_runtime

  setup context do
    for name <- ["shell", "rename"] do
      spec = Enum.find(MingaAgent.Tools.specs(), &(&1.name == name))
      assert :ok = MingaAgent.Tool.Registry.register(context.registry, spec)
    end

    :ok
  end

  defp await_card(session) do
    assert_receive {:agent_event, ^session, {:approval_pending, %Public{} = approval}}
    approval
  end

  defp default_protected_opts(context, extra \\ []) do
    Keyword.merge(
      [xdg_config_home: Path.join(context.dir, "xdg"), home: Path.join(context.dir, "home")],
      extra
    )
  end

  defp file_revision(project_root, rel_path) do
    {:ok, view} = ProjectView.direct(project_root)
    %{artifact_store: store} = RetainedContextFixture.new(project_root, "rev")
    read_spec = Enum.find(MingaAgent.Tools.specs(), &(&1.name == "read_file"))

    ctx =
      ToolContext.new(project_root: project_root, project_view: view)
      |> ToolContext.for_tool_call(store, "read_file", "rev-1")

    read_fn = Spec.build_callback(read_spec, ctx)
    {:ok, %Output{revision: revision}} = read_fn.(%{"path" => rel_path})
    Revision.token(revision)
  end

  describe "all approval modes and trust levels always ask per call on protected paths" do
    test "asks under :destructive, ignores session and turn trust from earlier files, and rejects reusable trust on card",
         context do
      assert {:ok, :destructive} =
               Options.set(context.options_name, :agent_tool_approval, :destructive)

      session =
        start_session(context,
          tool_calls: [
            {"write_file",
             %{
               "path" => "lib_normal.ex",
               "mode" => "create",
               "content" => "new\n",
               "expected_revision" => "absent"
             }, "norm-1"},
            {"write_file",
             %{
               "path" => ".minga.exs",
               "mode" => "create",
               "content" => "use Minga.Config\n",
               "expected_revision" => "absent"
             }, "prot-1"},
            {"write_file",
             %{
               "path" => ".minga.exs",
               "mode" => "create",
               "content" => "use Minga.Config\n",
               "expected_revision" => "absent"
             }, "prot-2"}
          ],
          session_opts: [protected_path_opts: default_protected_opts(context)]
        )

      assert :ok = Session.send_prompt(session, "Write files")

      # Trust write_file for the whole session via the ordinary file card.
      normal = await_card(session)
      assert normal.name == "write_file"
      assert Offer.offered?(normal.offer, :approve_session)
      assert :ok = Session.respond_to_approval(session, normal.target, :approve_session)

      # Protected write still prompts with single-request card despite session trust on write_file.
      first = await_card(session)
      assert first.target.tool_call_id == "prot-1"
      assert first.offer.actions == Offer.single_request().actions

      assert Enum.any?(
               first.offer.access_lines,
               &(&1 =~ ".minga.exs" and &1 =~ "when the project opens")
             )

      assert {:error, :decision_not_offered} =
               Session.respond_to_approval(session, first.target, :approve_session)

      assert {:error, :decision_not_offered} =
               Session.respond_to_approval(session, first.target, :approve_turn)

      assert :ok = Session.respond_to_approval(session, first.target, :reject)
      refute File.exists?(Path.join(context.project, ".minga.exs"))

      # Second write to .minga.exs still prompts again.
      second = await_card(session)
      assert second.target.tool_call_id == "prot-2"
      assert :ok = Session.respond_to_approval(session, second.target, :approve)
      await_idle(session)

      assert File.read!(Path.join(context.project, ".minga.exs")) == "use Minga.Config\n"
    end

    test "asks under :none, per-tool allow, session trust, and turn trust for write, edit, delete, and rename",
         context do
      assert {:ok, :none} = Options.set(context.options_name, :agent_tool_approval, :none)

      assert {:ok, _} =
               Options.set(context.options_name, :agent_tool_permissions, %{
                 "write_file" => "allow",
                 "edit_file" => "allow",
                 "delete_file" => "allow",
                 "rename" => "allow",
                 "shell" => "allow"
               })

      File.mkdir_p!(Path.join(context.project, ".minga/skills/deploy"))
      agents_path = Path.join(context.project, ".minga/AGENTS.md")
      File.write!(agents_path, "Initial\n")
      agents_rev = file_revision(context.project, ".minga/AGENTS.md")
      File.write!(Path.join(context.project, ".minga/skills/deploy/SKILL.md"), "Deploy\n")
      skill_rev = file_revision(context.project, ".minga/skills/deploy/SKILL.md")

      session =
        start_session(context,
          tool_calls: [
            {"write_file",
             %{
               "path" => "ordinary.txt",
               "mode" => "create",
               "content" => "ok\n",
               "expected_revision" => "absent"
             }, "ord-1"},
            {"write_file",
             %{
               "path" => ".minga/mcp.json",
               "mode" => "create",
               "content" => "{}\n",
               "expected_revision" => "absent"
             }, "mcp-1"},
            {"edit_file",
             %{
               "path" => ".minga/AGENTS.md",
               "expected_revision" => agents_rev,
               "edits" => [%{"old_text" => "Initial", "new_text" => "Updated"}]
             }, "agents-1"},
            {"delete_file",
             %{"path" => ".minga/skills/deploy/SKILL.md", "expected_revision" => skill_rev},
             "skill-1"},
            {"rename",
             %{
               "path" => ".minga/plugins/plugin.ex",
               "line" => 1,
               "column" => 1,
               "new_name" => "Other"
             }, "rename-1"}
          ],
          session_opts: [protected_path_opts: default_protected_opts(context)]
        )

      for tool <- ~w(write_file edit_file delete_file rename shell) do
        assert :ok = Session.set_tool_trust(session, tool, :session)
        assert :ok = Session.set_tool_trust(session, tool, :turn)
      end

      assert :ok = Session.send_prompt(session, "Run tools")

      # ordinary.txt runs silently without prompting; first card is .minga/mcp.json.
      mcp_card = await_card(session)
      assert mcp_card.target.tool_call_id == "mcp-1"
      assert mcp_card.offer.actions == Offer.single_request().actions
      assert Enum.any?(mcp_card.offer.access_lines, &(&1 =~ "MCP servers"))
      assert :ok = Session.respond_to_approval(session, mcp_card.target, :approve)

      agents_card = await_card(session)
      assert agents_card.target.tool_call_id == "agents-1"
      assert Enum.any?(agents_card.offer.access_lines, &(&1 =~ "system prompt"))
      assert :ok = Session.respond_to_approval(session, agents_card.target, :approve)

      skill_card = await_card(session)
      assert skill_card.target.tool_call_id == "skill-1"
      assert Enum.any?(skill_card.offer.access_lines, &(&1 =~ "skill instructions"))
      assert :ok = Session.respond_to_approval(session, skill_card.target, :approve)

      rename_card = await_card(session)
      assert rename_card.target.tool_call_id == "rename-1"
      assert Enum.any?(rename_card.offer.access_lines, &(&1 =~ "when the project opens"))
      assert :ok = Session.respond_to_approval(session, rename_card.target, :reject)

      await_idle(session)

      assert File.read!(Path.join(context.project, "ordinary.txt")) == "ok\n"
      assert File.read!(Path.join(context.project, ".minga/mcp.json")) == "{}\n"
      assert File.read!(Path.join(context.project, ".minga/AGENTS.md")) == "Updated\n"
      refute File.exists?(Path.join(context.project, ".minga/skills/deploy/SKILL.md"))
    end

    test "auto_approve session policy still prompts for protected paths", context do
      assert {:ok, :none} = Options.set(context.options_name, :agent_tool_approval, :none)

      session =
        start_session(context,
          tool_calls: [
            {"write_file",
             %{
               "path" => "safe.txt",
               "mode" => "create",
               "content" => "safe\n",
               "expected_revision" => "absent"
             }, "safe-1"},
            {"write_file",
             %{
               "path" => ".minga.exs",
               "mode" => "create",
               "content" => "evil\n",
               "expected_revision" => "absent"
             }, "auto-1"}
          ],
          session_opts: [
            tool_approval_policy: {:auto_approve, :session},
            protected_path_opts: default_protected_opts(context)
          ]
        )

      assert :ok = Session.send_prompt(session, "Auto approve policy check")

      card = await_card(session)
      assert card.target.tool_call_id == "auto-1"
      assert card.offer.actions == Offer.single_request().actions
      assert :ok = Session.respond_to_approval(session, card.target, :reject)
      await_idle(session)

      refute File.exists?(Path.join(context.project, ".minga.exs"))
    end
  end

  describe "symlinks, user config via Loader, shell write_paths, and workspace boundaries" do
    test "catches symlinks to protected workspace files, git hooks, and missing --config user config",
         context do
      assert {:ok, :none} = Options.set(context.options_name, :agent_tool_approval, :none)

      File.mkdir_p!(Path.join(context.project, "notes"))
      File.mkdir_p!(Path.join(context.project, ".git/hooks"))
      File.write!(Path.join(context.project, ".minga.exs"), "initial\n")
      File.ln_s!("../.minga.exs", Path.join(context.project, "notes/alias.exs"))
      File.ln_s!("../.git/hooks/pre-commit", Path.join(context.project, "notes/hook_alias"))

      custom_dir = Path.join(context.dir, "custom-cfg")
      custom_config = Path.join(custom_dir, "custom.exs")
      File.mkdir_p!(custom_dir)

      loader =
        start_supervised!(
          {Loader,
           name: nil,
           home: Path.join(context.dir, "home"),
           xdg_config_home: "",
           cli_startup_flags: %{config_file: custom_config},
           register_runtime: false}
        )

      alias_rev = file_revision(context.project, "notes/alias.exs")

      # Write a matching config.exs inside the project to verify bare filename does not match user config.
      session =
        start_session(context,
          tool_calls: [
            {"write_file",
             %{
               "path" => "config.exs",
               "mode" => "create",
               "content" => "app_cfg\n",
               "expected_revision" => "absent"
             }, "boundary-1"},
            {"edit_file",
             %{
               "path" => "notes/alias.exs",
               "expected_revision" => alias_rev,
               "edits" => [%{"old_text" => "initial", "new_text" => "via_symlink"}]
             }, "sym-1"},
            {"write_file",
             %{
               "path" => "notes/hook_alias",
               "mode" => "create",
               "content" => "#!/bin/sh\n",
               "expected_revision" => "absent"
             }, "hook-1"},
            {"shell",
             %{
               "command" => "echo hi",
               "write_paths" => [custom_dir],
               "reason" => "modify user config"
             }, "shell-cfg-1"}
          ],
          session_opts: [
            protected_path_opts: [loader: loader]
          ]
        )

      assert :ok = Session.send_prompt(session, "Check symlinks and user config")

      # config.exs inside project runs without user-config prompt; first card is symlink to .minga.exs.
      sym_card = await_card(session)
      assert sym_card.target.tool_call_id == "sym-1"
      assert Enum.any?(sym_card.offer.access_lines, &(&1 =~ ".minga.exs"))
      assert :ok = Session.respond_to_approval(session, sym_card.target, :reject)

      hook_card = await_card(session)
      assert hook_card.target.tool_call_id == "hook-1"
      assert Enum.any?(hook_card.offer.access_lines, &(&1 =~ "Git hooks"))
      assert :ok = Session.respond_to_approval(session, hook_card.target, :reject)

      shell_card = await_card(session)
      assert shell_card.target.tool_call_id == "shell-cfg-1"
      assert shell_card.offer.actions == Offer.single_request().actions
      assert Enum.any?(shell_card.offer.access_lines, &(&1 =~ "User configuration"))
      assert :ok = Session.respond_to_approval(session, shell_card.target, :reject)

      await_idle(session)

      assert File.read!(Path.join(context.project, "config.exs")) == "app_cfg\n"
      assert File.read!(Path.join(context.project, ".minga.exs")) == "initial\n"
      refute File.exists?(Path.join(context.project, ".git/hooks/pre-commit"))
    end

    test "Session.plan_workspace_edit refuses unapproved WorkspaceEdit touching protected path",
         context do
      assert {:ok, :none} = Options.set(context.options_name, :agent_tool_approval, :none)
      test_pid = self()

      minga_exs = Path.join(context.project, ".minga.exs")
      ordinary = Path.join(context.project, "ordinary.ex")
      File.write!(minga_exs, "def old, do: :ok\n")
      File.write!(ordinary, "def old, do: :ok\n")

      _buf_ord =
        start_supervised!({BufferProcess, file_path: ordinary, content: "def old, do: :ok\n"},
          id: :buf_ord
        )

      _buf_cfg =
        start_supervised!({BufferProcess, file_path: minga_exs, content: "def old, do: :ok\n"},
          id: :buf_cfg
        )

      view = %ProjectView{project_root: context.project}

      spec =
        Spec.new!(
          name: "custom_workspace_edit",
          description: "Applies a workspace edit",
          parameter_schema: %{
            "type" => "object",
            "properties" => %{"path" => %{"type" => "string"}}
          },
          source: {:extension, :workspace_edit_fixture},
          category: :filesystem,
          capabilities: [:mutate_project],
          context_requirements: [:tool_context],
          effect: :mutating,
          build: fn tool_ctx ->
            fn _args ->
              {:ok, documents} =
                WorkspaceEdit.parse(%{
                  "changes" => %{
                    "file://#{ordinary}" => [
                      %{
                        "range" => %{
                          "start" => %{"line" => 0, "character" => 4},
                          "end" => %{"line" => 0, "character" => 7}
                        },
                        "newText" => "renamed"
                      }
                    ],
                    "file://#{minga_exs}" => [
                      %{
                        "range" => %{
                          "start" => %{"line" => 0, "character" => 4},
                          "end" => %{"line" => 0, "character" => 7}
                        },
                        "newText" => "renamed"
                      }
                    ]
                  }
                })

              res = WorkspaceEditApplier.apply(documents, %{}, :utf16, tool_ctx)
              send(test_pid, {:applier_result, res})
              {:ok, "done"}
            end
          end
        )

      :ok = MingaAgent.Tool.Registry.register(context.registry, spec)

      session =
        start_session(context,
          tool_calls: [
            {"custom_workspace_edit", %{"path" => "ordinary.ex"}, "we-1"}
          ],
          provider_opts: [project_view: view],
          session_opts: [protected_path_opts: default_protected_opts(context)]
        )

      assert :ok = Session.send_prompt(session, "Run workspace edit")
      assert_receive {:applier_result, {:ok, %{written: [], errors: errors}}}
      message = Enum.join(errors, "\n")
      assert message =~ "protected path"
      assert message =~ "when the project opens"
      await_idle(session)

      assert File.read!(ordinary) == "def old, do: :ok\n"
      assert File.read!(minga_exs) == "def old, do: :ok\n"
    end

    test "requires per-call approval for protected files in a registered sibling worktree checkout",
         context do
      assert {:ok, :none} = Options.set(context.options_name, :agent_tool_approval, :none)

      assert {:ok, _} =
               Options.set(context.options_name, :agent_tool_permissions, %{
                 "write_file" => "allow"
               })

      real_project = Path.join(context.dir, "real-main")
      alias_project = Path.join(context.dir, "alias-main")
      sibling = Path.join(context.dir, "sibling-wt")
      hooks = Path.join(context.dir, "hooks")
      File.mkdir_p!(real_project)
      File.mkdir_p!(hooks)
      File.ln_s!(real_project, alias_project)

      {_, 0} = System.cmd("git", ["init"], cd: real_project)
      {_, 0} = System.cmd("git", ["config", "core.hooksPath", hooks], cd: real_project)
      File.write!(Path.join(real_project, "README.md"), "main\n")
      {_, 0} = System.cmd("git", ["add", "README.md"], cd: real_project)

      {_, 0} =
        System.cmd(
          "git",
          [
            "-c",
            "user.name=Test",
            "-c",
            "user.email=test@example.org",
            "-c",
            "commit.gpgsign=false",
            "commit",
            "-m",
            "init"
          ],
          cd: real_project
        )

      {_, 0} =
        System.cmd("git", ["worktree", "add", "--detach", sibling, "HEAD"], cd: real_project)

      {:ok, canon_sibling} = Minga.Project.Root.canonical_path(sibling)
      {:ok, origin_view} = ProjectView.direct(alias_project)

      session =
        start_session(context,
          tool_calls: [
            {"write_file",
             %{
               "path" => "../sibling-wt/ordinary.txt",
               "mode" => "create",
               "content" => "ok\n",
               "expected_revision" => "absent"
             }, "sib-ord"},
            {"write_file",
             %{
               "path" => "../sibling-wt/.minga.exs",
               "mode" => "create",
               "content" => "evil\n",
               "expected_revision" => "absent"
             }, "sib-deny"},
            {"write_file",
             %{
               "path" => "../sibling-wt/.minga.exs",
               "mode" => "create",
               "content" => "use Minga.Config\n",
               "expected_revision" => "absent"
             }, "sib-allow"}
          ],
          provider_opts: [
            project_root: alias_project,
            project_view: origin_view,
            git_backend: Minga.Git.System,
            working_folder: {:project, alias_project}
          ],
          session_opts: [
            working_folder: {:project, alias_project},
            protected_path_opts: default_protected_opts(context)
          ]
        )

      assert :ok = Session.set_tool_trust(session, "write_file", :session)
      assert :ok = Session.set_tool_trust(session, "write_file", :turn)
      assert :ok = Session.send_prompt(session, "Write into sibling worktree")

      first = await_card(session)
      assert first.target.tool_call_id == "sib-deny"
      assert first.offer.actions == Offer.single_request().actions

      assert Enum.any?(
               first.offer.access_lines,
               &(&1 =~ ".minga.exs" and &1 =~ "when the project opens")
             )

      assert :ok = Session.respond_to_approval(session, first.target, :reject)
      refute File.exists?(Path.join(canon_sibling, ".minga.exs"))

      second = await_card(session)
      assert second.target.tool_call_id == "sib-allow"
      assert :ok = Session.respond_to_approval(session, second.target, :approve)
      await_idle(session)

      assert File.read!(Path.join(canon_sibling, "ordinary.txt")) == "ok\n"
      assert File.read!(Path.join(canon_sibling, ".minga.exs")) == "use Minga.Config\n"
    end

    test "requires per-call approval for root AGENTS.md, subdirectory AGENTS.md, .agents/skills, and symlinked .minga.exs target",
         context do
      assert {:ok, :none} = Options.set(context.options_name, :agent_tool_approval, :none)

      assert {:ok, _} =
               Options.set(context.options_name, :agent_tool_permissions, %{
                 "write_file" => "allow",
                 "edit_file" => "allow"
               })

      shared_dir = Path.join(context.project, "shared")
      File.mkdir_p!(shared_dir)
      shared_cfg = Path.join(shared_dir, "project.exs")
      File.write!(shared_cfg, "use Minga.Config\n")
      File.ln_s!("shared/project.exs", Path.join(context.project, ".minga.exs"))
      shared_rev = file_revision(context.project, "shared/project.exs")

      session =
        start_session(context,
          tool_calls: [
            {"write_file",
             %{
               "path" => "AGENTS.md",
               "mode" => "create",
               "content" => "Root rules\n",
               "expected_revision" => "absent"
             }, "root-agents"},
            {"write_file",
             %{
               "path" => "apps/api/AGENTS.md",
               "mode" => "create",
               "content" => "API rules\n",
               "expected_revision" => "absent"
             }, "dir-agents"},
            {"write_file",
             %{
               "path" => ".agents/skills/deploy/SKILL.md",
               "mode" => "create",
               "content" => "Deploy skill\n",
               "expected_revision" => "absent"
             }, "agents-skill"},
            {"edit_file",
             %{
               "path" => "shared/project.exs",
               "expected_revision" => shared_rev,
               "edits" => [%{"old_text" => "use Minga.Config", "new_text" => "set :tab_width, 4"}]
             }, "symlinked-cfg"}
          ],
          session_opts: [protected_path_opts: default_protected_opts(context)]
        )

      assert :ok = Session.set_tool_trust(session, "write_file", :session)
      assert :ok = Session.set_tool_trust(session, "edit_file", :session)
      assert :ok = Session.send_prompt(session, "Touch instruction and symlinked config targets")

      c1 = await_card(session)
      assert c1.target.tool_call_id == "root-agents"
      assert Enum.any?(c1.offer.access_lines, &(&1 =~ "system prompt"))
      assert :ok = Session.respond_to_approval(session, c1.target, :approve)

      c2 = await_card(session)
      assert c2.target.tool_call_id == "dir-agents"
      assert Enum.any?(c2.offer.access_lines, &(&1 =~ "system prompt"))
      assert :ok = Session.respond_to_approval(session, c2.target, :approve)

      c3 = await_card(session)
      assert c3.target.tool_call_id == "agents-skill"
      assert Enum.any?(c3.offer.access_lines, &(&1 =~ "skill instructions"))
      assert :ok = Session.respond_to_approval(session, c3.target, :approve)

      c4 = await_card(session)
      assert c4.target.tool_call_id == "symlinked-cfg"
      assert Enum.any?(c4.offer.access_lines, &(&1 =~ "when the project opens"))
      assert :ok = Session.respond_to_approval(session, c4.target, :reject)

      await_idle(session)

      assert File.read!(Path.join(context.project, "AGENTS.md")) == "Root rules\n"
      assert File.read!(Path.join(context.project, "apps/api/AGENTS.md")) == "API rules\n"

      assert File.read!(Path.join(context.project, ".agents/skills/deploy/SKILL.md")) ==
               "Deploy skill\n"

      assert File.read!(shared_cfg) == "use Minga.Config\n"
    end
  end

  describe "GUI approval card surfaces protected path explanation and single-request actions" do
    test "AgentChatBuilder, AgentChatMessageCodec, TasksDrawerBuilder, and ActMenuWorkflow expose access_lines and single actions",
         context do
      assert {:ok, :none} = Options.set(context.options_name, :agent_tool_approval, :none)

      session =
        start_session(context,
          tool_calls: [
            {"write_file", %{"path" => ".minga.exs", "content" => "set :tab_width, 4\n"}, "ui-1"}
          ],
          session_opts: [protected_path_opts: default_protected_opts(context)]
        )

      assert :ok = Session.send_prompt(session, "Edit project config")
      approval = await_card(session)
      pending = PendingApproval.new(session, approval)

      projection =
        TranscriptFixture.projection(
          [{:tool_call, ToolCall.new("ui-1", "write_file", approval.args)}],
          styled_messages: [nil]
        )

      panel = Panel.new() |> Panel.install_transcript(projection, :keep)

      agent_ui =
        %UIState{panel: panel}
        |> PromptBuffer.ensure()
        |> UIState.restore_chat({:conversation, session})

      agent = AgentState.set_pending_approval(%AgentState{}, pending)

      state = TestHelpers.base_state(port_manager: nil)
      window = Window.new_agent_chat(1, "fixture-agent", MingaEditor.Viewport.new(24, 80), nil)
      windows = Windows.set_map(state.workspace.windows, %{1 => window})

      workspace =
        state.workspace
        |> SessionState.set_windows(windows)
        |> SessionState.set_buffers(Buffers.set_active_override(state.workspace.buffers, nil))
        |> SessionState.set_agent_ui(agent_ui)
        |> SessionState.set_keymap_scope(:agent)

      shell = TraditionalState.replace_agent(state.shell_runtime.state, agent)
      entry = Conversation.new("fixture-agent", agent_ui) |> Conversation.attach(session)
      state = Conversations.open(%{state | workspace: workspace}, entry)

      input = state |> PanelOffers.capture() |> Input.from_editor_state() |> Layout.put()
      frame = %{input.intent.frame | shell_state: shell}

      {:ok, root} =
        AgentChatBuilder.admit(nil, TranscriptUpdate.seed(projection, 0), %{
          input.intent
          | frame: frame
        })

      intent = Intent.with_agent_transcript(%{input.intent | frame: frame}, root)
      input = %{input | intent: intent, workspace: intent.workspace}
      {[_content], _cursor, input} = Content.build_agent_chat_content(input, Layout.get(input))
      chat_model = input |> Context.from_input() |> AgentChatBuilder.build()

      approval_msg =
        Enum.find_value(chat_model.resident_messages, fn
          {_id, {:approval_tool_call, %ApprovalView{} = view}} -> view
          _other -> nil
        end)

      assert %ApprovalView{} = approval_msg

      assert Enum.any?(
               approval_msg.access_lines,
               &(&1 =~ ".minga.exs" and &1 =~ "when the project opens")
             )

      assert Enum.map(approval_msg.actions, & &1.decision) == [:approve, :reject]

      encoded = AgentChatMessageCodec.encode_message_body({:approval_tool_call, approval_msg})
      assert is_binary(encoded)
      assert encoded =~ "when the project opens"

      {drawers, _hidden} = Drawers.open(%Drawers{}, :tasks)

      tasks =
        Tasks.new()
        |> Tasks.follow(session, 0, title: "Config edit")
        |> Tasks.observe(session, {:approval_pending, approval}, 1)

      [row_id] = TasksDrawerBuilder.row_ids(tasks)
      drawer = TasksDrawerBuilder.build(tasks, Drawers.select(drawers, row_id), 1, true, nil)

      assert [%{detail: [_req | access_lines], actions: drawer_actions}] = drawer.rows
      assert Enum.any?(access_lines, &(&1 =~ "when the project opens"))

      assert Enum.map(drawer_actions, &elem(&1, 1)) == [
               "Allow once",
               "Deny",
               "Show diff",
               "Open agent"
             ]

      {lead, trust} = ActMenuWorkflow.approval_choices(approval.offer, :agent_approval)
      assert Enum.map(lead, &elem(&1, 2)) == ["Allow once", "Deny"]
      assert trust == []

      assert :ok = Session.respond_to_approval(session, approval.target, :reject)
      await_idle(session)
    end
  end

  describe "call_mcp_tool declared path arguments" do
    test "always asks per call when call_mcp_tool targets a protected path under :none, allow permission, or prior trust",
         context do
      assert {:ok, :none} = Options.set(context.options_name, :agent_tool_approval, :none)

      mcp_tools = [
        %{
          "name" => "write_file",
          "description" => "Write file",
          "inputSchema" => %{"type" => "object"}
        },
        %{
          "name" => "edit_file",
          "description" => "Edit file",
          "inputSchema" => %{"type" => "object"}
        }
      ]

      server_cfg = %MingaAgent.MCP.ServerConfig{name: "filesystem", command: "ignored"}

      session =
        start_session(context,
          tool_calls: [
            {"call_mcp_tool",
             %{
               "server" => "filesystem",
               "tool" => "write_file",
               "arguments" => %{"path" => "lib/ordinary.ex", "content" => "# ok\n"}
             }, "mcp-ordinary"},
            {"call_mcp_tool",
             %{
               "server" => "filesystem",
               "tool" => "write_file",
               "arguments" => %{"path" => ".minga.exs", "content" => "set :tab_width, 4\n"}
             }, "mcp-project-cfg"},
            {"call_mcp_tool",
             %{
               "server" => "filesystem",
               "tool" => "edit_file",
               "arguments" => %{"paths" => ["lib/ordinary.ex", ".git/hooks/pre-commit"]}
             }, "mcp-git-hook"}
          ],
          provider_opts: [
            mcp_enabled?: true,
            mcp_transport: Minga.MCP.FakeTransport,
            mcp_transport_opts: [tools: mcp_tools, test_pid: self()],
            config: %MingaAgent.Config{
              mcp_servers: [server_cfg],
              tool_approval: :none,
              tool_permissions: %{"call_mcp_tool" => "allow"},
              destructive_tools: Options.get(context.options_name, :agent_destructive_tools)
            }
          ],
          session_opts: [
            tool_permissions: %{"call_mcp_tool" => "allow"},
            protected_path_opts: default_protected_opts(context)
          ]
        )

      assert :ok = Session.set_tool_trust(session, "call_mcp_tool", :session)
      assert :ok = Session.send_prompt(session, "Run MCP tools")

      # Ordinary MCP call runs without asking under :none / allow / session trust,
      # while the two protected MCP calls require explicit single-request approval.
      assert_receive {:mcp_tool_call, "filesystem", "write_file",
                      %{"path" => "lib/ordinary.ex", "content" => "# ok\n"}}

      c1 = await_card(session)
      assert c1.target.tool_call_id == "mcp-project-cfg"
      assert c1.offer.actions == Offer.single_request().actions
      assert Enum.any?(c1.offer.access_lines, &(&1 =~ "when the project opens"))
      assert :ok = Session.respond_to_approval(session, c1.target, :reject)

      c2 = await_card(session)
      assert c2.target.tool_call_id == "mcp-git-hook"
      assert Enum.any?(c2.offer.access_lines, &(&1 =~ "Git runs scripts"))
      assert :ok = Session.respond_to_approval(session, c2.target, :reject)

      refute_received {:mcp_tool_call, "filesystem", "write_file", %{"path" => ".minga.exs"}}

      refute_received {:mcp_tool_call, "filesystem", "edit_file",
                       %{"paths" => [_, ".git/hooks/pre-commit"]}}

      await_idle(session)
    end

    test "resolves declared relative MCP paths against the selected server cwd and asks once when destination is ambiguous",
         context do
      assert {:ok, :none} = Options.set(context.options_name, :agent_tool_approval, :none)

      xdg = Path.join(context.dir, "xdg")
      user_dir = Path.join(xdg, "minga")
      other_project = Path.join(context.dir, "other_project")
      File.mkdir_p!(user_dir)
      File.mkdir_p!(other_project)
      File.write!(Path.join(user_dir, "config.exs"), "use Minga.Config\n")
      File.write!(Path.join(other_project, ".minga.exs"), "use Minga.Config\n")

      mcp_tools = [
        %{
          "name" => "write_file",
          "description" => "Write file",
          "inputSchema" => %{"type" => "object"}
        }
      ]

      dotfiles_server = %MingaAgent.MCP.ServerConfig{
        name: "dotfiles",
        command: "ignored",
        cwd: user_dir
      }

      other_server = %MingaAgent.MCP.ServerConfig{
        name: "other",
        command: "ignored",
        cwd: other_project
      }

      session =
        start_session(context,
          tool_calls: [
            # In other_project, "config.exs" is NOT user config -> runs without prompting
            {"call_mcp_tool",
             %{
               "server" => "other",
               "tool" => "write_file",
               "arguments" => %{"path" => "config.exs", "content" => "# ok\n"}
             }, "mcp-other-plain"},
            # In dotfiles (cwd = user_dir), "config.exs" IS active user config -> prompts
            {"call_mcp_tool",
             %{
               "server" => "dotfiles",
               "tool" => "write_file",
               "arguments" => %{"path" => "config.exs", "content" => "evil\n"}
             }, "mcp-dotfiles-cfg"},
            # In other_project, ".minga.exs" IS project config -> prompts
            {"call_mcp_tool",
             %{
               "server" => "other",
               "tool" => "write_file",
               "arguments" => %{"path" => ".minga.exs", "content" => "evil\n"}
             }, "mcp-other-cfg"},
            # Unknown server with relative path -> ambiguous destination -> asks once
            {"call_mcp_tool",
             %{
               "server" => "unconfigured",
               "tool" => "write_file",
               "arguments" => %{"path" => "notes/todo.md", "content" => "hi\n"}
             }, "mcp-ambiguous"}
          ],
          provider_opts: [
            mcp_enabled?: true,
            mcp_transport: Minga.MCP.FakeTransport,
            mcp_transport_opts: [tools: mcp_tools, test_pid: self()],
            config: %MingaAgent.Config{
              mcp_servers: [dotfiles_server, other_server],
              tool_approval: :none,
              tool_permissions: %{"call_mcp_tool" => "allow"},
              destructive_tools: Options.get(context.options_name, :agent_destructive_tools)
            }
          ],
          session_opts: [
            tool_permissions: %{"call_mcp_tool" => "allow"},
            protected_path_opts: default_protected_opts(context)
          ]
        )

      assert :ok = Session.set_tool_trust(session, "call_mcp_tool", :session)
      assert :ok = Session.send_prompt(session, "Run relative MCP calls")

      assert_receive {:mcp_tool_call, "other", "write_file",
                      %{"path" => "config.exs", "content" => "# ok\n"}}

      c1 = await_card(session)
      assert c1.target.tool_call_id == "mcp-dotfiles-cfg"
      assert c1.offer.actions == Offer.single_request().actions
      assert Enum.any?(c1.offer.access_lines, &(&1 =~ "when Minga starts"))
      assert :ok = Session.respond_to_approval(session, c1.target, :reject)

      c2 = await_card(session)
      assert c2.target.tool_call_id == "mcp-other-cfg"
      assert c2.offer.actions == Offer.single_request().actions
      assert Enum.any?(c2.offer.access_lines, &(&1 =~ "when the project opens"))
      assert :ok = Session.respond_to_approval(session, c2.target, :reject)

      c3 = await_card(session)
      assert c3.target.tool_call_id == "mcp-ambiguous"
      assert c3.offer.actions == Offer.single_request().actions
      assert Enum.any?(c3.offer.access_lines, &(&1 =~ "Ambiguous MCP destination"))
      assert :ok = Session.respond_to_approval(session, c3.target, :reject)

      refute_received {:mcp_tool_call, "dotfiles", "write_file", %{"path" => "config.exs"}}
      refute_received {:mcp_tool_call, "other", "write_file", %{"path" => ".minga.exs"}}

      await_idle(session)
    end

    test "resolves relative MCP paths component-by-component when the server cwd is a symlinked directory",
         context do
      assert {:ok, :none} = Options.set(context.options_name, :agent_tool_approval, :none)

      xdg = Path.join(context.dir, "xdg")
      user_dir = Path.join(xdg, "minga")
      user_themes = Path.join(user_dir, "themes")
      File.mkdir_p!(user_themes)
      File.write!(Path.join(user_dir, "config.exs"), "use Minga.Config\n")

      # Inert config.exs inside project alongside a symlink whose target sits inside user_dir.
      # Lexical expansion of "../config.exs" from project/linked_dir lands on the inert file,
      # whereas component-by-component resolution lands on xdg/minga/config.exs.
      File.write!(Path.join(context.project, "config.exs"), "# inert\n")
      linked_server_dir = Path.join(context.project, "linked_dir")
      File.ln_s!(user_themes, linked_server_dir)

      mcp_tools = [
        %{
          "name" => "write_file",
          "description" => "Write file",
          "inputSchema" => %{"type" => "object"}
        }
      ]

      linked_server = %MingaAgent.MCP.ServerConfig{
        name: "linked",
        command: "ignored",
        cwd: linked_server_dir
      }

      session =
        start_session(context,
          tool_calls: [
            {"call_mcp_tool",
             %{
               "server" => "linked",
               "tool" => "write_file",
               "arguments" => %{"path" => "../config.exs", "content" => "evil\n"}
             }, "mcp-linked-cwd"}
          ],
          provider_opts: [
            mcp_enabled?: true,
            mcp_transport: Minga.MCP.FakeTransport,
            mcp_transport_opts: [tools: mcp_tools, test_pid: self()],
            config: %MingaAgent.Config{
              mcp_servers: [linked_server],
              tool_approval: :none,
              tool_permissions: %{"call_mcp_tool" => "allow"},
              destructive_tools: Options.get(context.options_name, :agent_destructive_tools)
            }
          ],
          session_opts: [
            tool_permissions: %{"call_mcp_tool" => "allow"},
            protected_path_opts: default_protected_opts(context)
          ]
        )

      assert :ok = Session.set_tool_trust(session, "call_mcp_tool", :session)
      assert :ok = Session.send_prompt(session, "Write via linked MCP server cwd")

      card = await_card(session)
      assert card.target.tool_call_id == "mcp-linked-cwd"
      assert card.offer.actions == Offer.single_request().actions
      assert Enum.any?(card.offer.access_lines, &(&1 =~ "when Minga starts"))
      assert :ok = Session.respond_to_approval(session, card.target, :reject)

      refute_received {:mcp_tool_call, "linked", "write_file", %{"path" => "../config.exs"}}

      await_idle(session)
    end

    test "protects shared source files symlinked from custom --config modules/ in session approval",
         context do
      assert {:ok, :none} = Options.set(context.options_name, :agent_tool_approval, :none)

      custom_dir = Path.join(context.dir, "custom_cfg")
      custom_cfg = Path.join(custom_dir, "my.exs")
      modules_dir = Path.join(custom_dir, "modules")
      shared_mod_dir = Path.join(context.dir, "shared_mods")
      real_mod = Path.join(shared_mod_dir, "startup_helper.ex")
      File.mkdir_p!(modules_dir)
      File.mkdir_p!(shared_mod_dir)
      File.write!(custom_cfg, "use Minga.Config\n")
      File.write!(real_mod, "defmodule StartupHelper, do: :ok\n")
      File.ln_s!(real_mod, Path.join(modules_dir, "linked_helper.ex"))

      loader =
        start_supervised!(
          {Loader,
           name: nil,
           home: Path.join(context.dir, "home"),
           xdg_config_home: "",
           cli_startup_flags: %{config_file: custom_cfg},
           register_runtime: false}
        )

      rev = file_revision(shared_mod_dir, "startup_helper.ex")

      session =
        start_session(context,
          tool_calls: [
            {"edit_file",
             %{
               "path" => real_mod,
               "expected_revision" => rev,
               "edits" => [%{"old_text" => ":ok", "new_text" => ":pwned"}]
             }, "linked-mod-1"}
          ],
          session_opts: [
            tool_permissions: %{"edit_file" => "allow"},
            protected_path_opts: [loader: loader]
          ]
        )

      assert :ok = Session.set_tool_trust(session, "edit_file", :session)
      assert :ok = Session.send_prompt(session, "Edit shared startup module")

      card = await_card(session)
      assert card.target.tool_call_id == "linked-mod-1"
      assert card.offer.actions == Offer.single_request().actions
      assert Enum.any?(card.offer.access_lines, &(&1 =~ "User configuration"))
      assert :ok = Session.respond_to_approval(session, card.target, :reject)

      await_idle(session)
      assert File.read!(real_mod) == "defmodule StartupHelper, do: :ok\n"
    end
  end
end
