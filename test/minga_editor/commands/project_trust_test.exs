defmodule MingaEditor.Commands.ProjectTrustTest do
  use Minga.Test.EditorCase, async: true

  alias Minga.Command.Parser
  alias Minga.Config.Loader
  alias Minga.Project.Consent
  alias MingaEditor.Commands
  alias MingaEditor.Commands.Project, as: ProjectCommands
  alias MingaEditor.Shell.Traditional.ProjectTrustDrawer
  alias MingaEditor.Shell.Traditional.ProjectTrustDrawerWorkflow
  alias MingaEditor.State.FileTree, as: FileTreeState

  @moduletag :tmp_dir

  defp attach_project(state, root) do
    file_tree = FileTreeState.set_project_root(state.workspace.file_tree, root)
    %{state | workspace: MingaEditor.Session.State.set_file_tree(state.workspace, file_tree)}
  end

  defp store_opts(dir) do
    [store_path: Path.join(dir, "trusted-projects.json"), broadcast?: false, reload?: false]
  end

  test "Ex parser parses :trust, :trust!, and :untrust" do
    assert {:project_trust, []} = Parser.parse("trust")
    assert {:project_trust_force, []} = Parser.parse("trust!")
    assert {:project_untrust, []} = Parser.parse("untrust")
  end

  test "SPC p t and :trust open the Project Trust drawer for the active project", %{
    tmp_dir: dir
  } do
    %{editor: editor} = ctx = start_editor("")
    root = Path.join(dir, "proj")
    File.mkdir_p!(root)
    File.write!(Path.join(root, ".minga.exs"), "use Minga.Config\nset :tab_width, 8\n")

    Minga.Test.Call.replace_state(editor, &attach_project(&1, root))
    state = editor_state(ctx)

    after_cmd = Commands.execute(state, {:execute_ex_command, {:project_trust, []}})

    assert %ProjectTrustDrawer{status: :never_trusted} =
             ProjectTrustDrawerWorkflow.shown(after_cmd)
  end

  test ":trust! and :untrust persist and revoke consent via an isolated Consent store", %{
    tmp_dir: dir
  } do
    %{editor: editor} = ctx = start_editor("")
    root = Path.join(dir, "proj_force")
    opts = store_opts(dir)
    File.mkdir_p!(root)
    File.write!(Path.join(root, "AGENTS.md"), "Project instructions\n")

    refute Consent.trusted?(root, opts)

    Minga.Test.Call.replace_state(editor, &attach_project(&1, root))
    state = editor_state(ctx)

    trusted_state = ProjectCommands.trust_project(state, opts)
    assert Consent.trusted?(root, opts)
    assert trusted_state.shell_runtime.state.notice.message =~ "Trusted project"

    revoked_state = ProjectCommands.untrust_project(trusted_state, opts)
    refute Consent.trusted?(root, opts)
    assert revoked_state.shell_runtime.state.notice.message =~ "Revoked trust for"
  end

  test ":untrust reports a failure without claiming revocation when the store is unwritable", %{
    tmp_dir: dir
  } do
    %{editor: editor} = ctx = start_editor("")
    root = Path.join(dir, "proj_ro")
    store_dir = Path.join(dir, "store_ro")
    File.mkdir_p!(store_dir)
    store = Path.join(store_dir, "trusted-projects.json")
    opts = [store_path: store, broadcast?: false, reload?: false]
    File.mkdir_p!(root)
    File.write!(Path.join(root, "AGENTS.md"), "Project instructions\n")

    assert {:ok, _canon, _digest} = Consent.trust!(root, opts)
    assert Consent.trusted?(root, opts)

    File.chmod!(store_dir, 0o500)
    on_exit(fn -> File.chmod(store_dir, 0o700) end)

    Minga.Test.Call.replace_state(editor, &attach_project(&1, root))
    state = editor_state(ctx)

    failed_state = ProjectCommands.untrust_project(state, opts)
    assert Consent.trusted?(root, opts)

    assert Enum.any?(
             failed_state.feedback.notifications.items,
             &(&1.level == :error and &1.message =~ "Cannot revoke trust" and
                 &1.message =~ "Project is still trusted")
           )
  end

  test ":project_trust commands handle missing active project calmly", _ctx do
    state = editor_state(start_editor(""))
    state = attach_project(state, nil)

    # Only verify command safety when no file_tree project_root is set and no Loader project exists.
    if Loader.project_directory() == nil do
      for cmd <- [
            :project_trust,
            {:execute_ex_command, {:project_trust_force, []}},
            {:execute_ex_command, {:project_untrust, []}}
          ] do
        result = Commands.execute(state, cmd)
        assert result.shell_runtime.state.notice.message =~ "No active project"
      end
    end
  end
end
