defmodule MingaEditor.Commands.ProjectTest do
  @moduledoc "Tests project commands that coordinate the global project service and editor state."

  # Project commands intentionally mutate the application-wide Project service.
  use ExUnit.Case, async: false

  alias Minga.Project
  alias Minga.Project.Root
  alias Minga.Project.SlowFileFind
  alias Minga.Test.Call
  alias Minga.Test.PickerProjectFixture
  alias Minga.Test.TempDir
  alias MingaEditor.Commands.FileTree, as: FileTreeCommands
  alias MingaEditor.Commands.Project, as: ProjectCommands
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.FileTree, as: FileTreeState
  alias MingaEditor.State.Windows
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.DirectorySource
  alias MingaEditor.UI.Picker.FileSource
  alias MingaEditor.UI.Picker.FilesystemContext
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.ProjectSource

  @moduletag :tmp_dir

  setup tags do
    unless tags[:private_project] do
      Project.close()
      _ = Call.state(Project)

      on_exit(fn ->
        Project.close()
        _ = Call.state(Project)
      end)
    end

    :ok
  end

  @tag :private_project
  test "switch project activates one workspace lifecycle end to end" do
    root = TempDir.create!()
    file = Path.join(root, "inside.txt")
    File.write!(file, "content")
    {:ok, canonical_root} = Root.canonical_path(root)
    %{project_server: project, events_registry: events} = fixture = PickerProjectFixture.start()
    state = PickerProjectFixture.attach(TestHelpers.base_state(content: "buffer"), fixture)

    state = ProjectSource.on_select(%Item{id: root, label: Path.basename(root)}, state)

    assert Project.root(project) == canonical_root
    assert %Root{kind: :directory, path: ^canonical_root} = Project.workspace_root(project)
    assert state.workspace.file_tree.project_root == canonical_root
    assert canonical_root in Project.known_projects(project)
    assert %{activation_id: activation, rebuilding?: true} = Project.snapshot(project)

    %{rebuild_pid: worker} = Call.state(project)
    :ok = SlowFileFind.complete(worker, {:ok, ["inside.txt"]})

    assert_receive {:minga_event, :project_rebuilt,
                    %Minga.Events.ProjectRebuiltEvent{root: ^canonical_root}}

    assert %{activation_id: ^activation, rebuilding?: false} = Project.snapshot(project)

    refute_received {:minga_event, :project_rebuilt,
                     %Minga.Events.ProjectRebuiltEvent{root: ^canonical_root}}

    Minga.Events.broadcast(
      :buffer_opened,
      %Minga.Events.BufferEvent{buffer: self(), path: file},
      events
    )

    assert Project.recent_files(project) == ["inside.txt"]
    assert Project.frecency_scores(project)["inside.txt"] > 0
  end

  test "closing a project clears the service and file tree root", %{tmp_dir: tmp_dir} do
    root = Path.join(tmp_dir, "workspace")
    File.mkdir_p!(root)
    Project.switch(root)
    _ = Call.state(Project)

    state =
      TestHelpers.base_state(content: "buffer")
      |> set_file_tree_root(root)

    state = ProjectCommands.execute(state, :project_close)
    _ = Call.state(Project)

    assert Project.root() == nil
    assert Project.workspace_root() == nil
    assert state.workspace.file_tree.project_root == nil
  end

  test "project_find_file falls back to DirectorySource when no conversation root or project is active" do
    Project.close()
    _ = Call.state(Project)

    state =
      TestHelpers.base_state(content: "buffer")
      |> ProjectCommands.execute(:project_find_file)

    {:picker, %{picker_ui: picker}} = state.shell_runtime.state.modal
    assert picker.source == MingaEditor.UI.Picker.DirectorySource
  end

  test "project_find_file uses FileSource inside an active project", %{tmp_dir: tmp_dir} do
    root = Path.join(tmp_dir, "active-project")
    File.mkdir_p!(root)
    File.write!(Path.join(root, "alpha.txt"), "hello")
    Project.switch(root)
    _ = Call.state(Project)

    state =
      TestHelpers.base_state(content: "buffer")
      |> ProjectCommands.execute(:project_find_file)

    {:picker, %{picker_ui: picker}} = state.shell_runtime.state.modal
    assert picker.source == MingaEditor.UI.Picker.FileSource
    assert picker.context == nil
  end

  test "project_find_file keeps focused conversation root precedence over active project", %{
    tmp_dir: tmp_dir
  } do
    project_root = Path.join(tmp_dir, "active-project")
    File.mkdir_p!(project_root)
    {:ok, canonical_root} = Root.canonical_path(project_root)
    Project.switch(project_root)
    _ = Call.state(Project)

    window = MingaEditor.Window.new_agent_chat(1, "conv-1", MingaEditor.Viewport.new(24, 80), nil)

    state =
      TestHelpers.base_state(content: "buffer")
      |> set_file_tree_root(project_root)

    windows = MingaEditor.State.Windows.set_map(state.workspace.windows, %{1 => window})
    state = %{state | workspace: SessionState.set_windows(state.workspace, windows)}
    state = ProjectCommands.execute(state, :project_find_file)

    {:picker, %{picker_ui: picker}} = state.shell_runtime.state.modal
    assert picker.source == MingaEditor.UI.Picker.FileSource

    assert %{
             conversation_origin: "conv-1",
             directory_activation: {%Root{path: ^canonical_root}, _activation_id}
           } = picker.context
  end

  test "project_find_file opens DirectorySource from a focused conversation without an active directory",
       %{tmp_dir: tmp_dir} do
    previous_cwd = File.cwd!()
    Project.close()
    _ = Call.state(Project)
    File.write!(Path.join(tmp_dir, "loose.txt"), "hello")
    File.cd!(tmp_dir)
    {:ok, canonical_cwd} = Root.canonical_path(tmp_dir)

    on_exit(fn -> File.cd!(previous_cwd) end)

    state =
      TestHelpers.base_state(content: "buffer")
      |> focus_conversation("conv-no-project")
      |> ProjectCommands.execute(:project_find_file)

    {:picker, %{picker_ui: picker}} = state.shell_runtime.state.modal
    assert picker.source == DirectorySource
    assert %FilesystemContext{query: query} = picker.context
    assert {:browse, ^canonical_cwd, ""} = query.resolution

    assert {:ok, items, %{}} = DirectorySource.async_fetch(Context.from_editor_state(state))
    assert Enum.any?(items, &(&1.search_text == "loose.txt"))
  end

  test "project_find_file opens DirectorySource from an unrooted conversation even when Project has another active workspace",
       %{tmp_dir: tmp_dir} do
    previous_cwd = File.cwd!()
    project_root = Path.join(tmp_dir, "other-project")
    browse_dir = Path.join(tmp_dir, "browse")
    File.mkdir_p!(project_root)
    File.mkdir_p!(browse_dir)
    File.write!(Path.join(browse_dir, "notes.md"), "notes")
    Project.switch(project_root)
    _ = Call.state(Project)
    File.cd!(browse_dir)
    {:ok, canonical_browse} = Root.canonical_path(browse_dir)

    on_exit(fn ->
      File.cd!(previous_cwd)
      Project.close()
      _ = Call.state(Project)
    end)

    state =
      TestHelpers.base_state(content: "buffer")
      |> focus_conversation("conv-unrooted")
      |> ProjectCommands.execute(:project_find_file)

    {:picker, %{picker_ui: picker}} = state.shell_runtime.state.modal
    assert picker.source == DirectorySource
    assert %FilesystemContext{query: query} = picker.context
    assert {:browse, ^canonical_browse, ""} = query.resolution
  end

  test "project_find_file rejects stale activation when a rooted conversation loses its active project",
       %{tmp_dir: tmp_dir} do
    project_root = Path.join(tmp_dir, "rooted-project")
    other_root = Path.join(tmp_dir, "other-project")
    File.mkdir_p!(project_root)
    File.mkdir_p!(other_root)

    Project.switch(project_root)
    _ = Call.state(Project)

    rooted_state =
      TestHelpers.base_state(content: "buffer")
      |> set_file_tree_root(project_root)
      |> focus_conversation("conv-rooted")

    Project.close()
    _ = Call.state(Project)

    closed_picker_state = ProjectCommands.execute(rooted_state, :project_find_file)
    {:picker, %{picker_ui: closed_picker}} = closed_picker_state.shell_runtime.state.modal
    assert closed_picker.source == FileSource

    assert %{
             conversation_origin: "conv-rooted",
             project_error: "Directory workspace is no longer active"
           } = closed_picker.context

    assert {:error, "Directory workspace is no longer active"} =
             FileSource.async_fetch(Context.from_editor_state(closed_picker_state))

    Project.switch(other_root)
    _ = Call.state(Project)

    on_exit(fn ->
      Project.close()
      _ = Call.state(Project)
    end)

    switched_picker_state = ProjectCommands.execute(rooted_state, :project_find_file)
    {:picker, %{picker_ui: switched_picker}} = switched_picker_state.shell_runtime.state.modal
    assert switched_picker.source == FileSource

    assert %{
             conversation_origin: "conv-rooted",
             project_error: "Directory workspace is no longer active"
           } = switched_picker.context

    assert {:error, "Directory workspace is no longer active"} =
             FileSource.async_fetch(Context.from_editor_state(switched_picker_state))
  end

  test "project_find_file opens DirectorySource in a projectless chat when Project is unavailable and reports service error in a rooted chat",
       %{tmp_dir: tmp_dir} do
    previous_cwd = File.cwd!()
    File.write!(Path.join(tmp_dir, "independent.txt"), "hello")
    File.cd!(tmp_dir)
    {:ok, canonical_cwd} = Root.canonical_path(tmp_dir)
    on_exit(fn -> File.cd!(previous_cwd) end)

    dead_project = spawn(fn -> :ok end)
    ref = Process.monitor(dead_project)
    assert_receive {:DOWN, ^ref, :process, ^dead_project, _reason}

    projectless =
      TestHelpers.base_state(content: "buffer")
      |> focus_conversation("conv-projectless")

    projectless = %{
      projectless
      | interaction: %{projectless.interaction | project_server: dead_project}
    }

    opened_projectless = ProjectCommands.execute(projectless, :project_find_file)
    {:picker, %{picker_ui: dir_picker}} = opened_projectless.shell_runtime.state.modal
    assert dir_picker.source == DirectorySource

    assert %FilesystemContext{
             query: %{
               resolution: {:browse, ^canonical_cwd, ""},
               session: %{conversation_origin: "conv-projectless"}
             }
           } = dir_picker.context

    assert {:ok, items, %{}} =
             DirectorySource.async_fetch(Context.from_editor_state(opened_projectless))

    assert Enum.any?(items, &(&1.search_text == "independent.txt"))

    rooted =
      TestHelpers.base_state(content: "buffer")
      |> set_file_tree_root(tmp_dir)
      |> focus_conversation("conv-dead-project")

    rooted = %{rooted | interaction: %{rooted.interaction | project_server: dead_project}}
    opened_rooted = ProjectCommands.execute(rooted, :project_find_file)
    {:picker, %{picker_ui: file_picker}} = opened_rooted.shell_runtime.state.modal
    assert file_picker.source == FileSource

    assert %{
             conversation_origin: "conv-dead-project",
             project_error: "Project service is unavailable"
           } = file_picker.context
  end

  test "project_find_file opens DirectorySource in a projectless chat after opening and refocusing past the Files sidebar",
       %{tmp_dir: tmp_dir} do
    previous_cwd = File.cwd!()
    Project.close()
    _ = Call.state(Project)
    browse_dir = Path.join(tmp_dir, "sidebar-browse")
    File.mkdir_p!(browse_dir)
    File.write!(Path.join(browse_dir, "sidebar_entry.txt"), "hello")
    File.cd!(browse_dir)
    {:ok, canonical_cwd} = Root.canonical_path(browse_dir)
    on_exit(fn -> File.cd!(previous_cwd) end)

    state =
      TestHelpers.base_state(content: "buffer")
      |> focus_conversation("conv-sidebar-unrooted")
      |> FileTreeCommands.toggle()

    assert state.workspace.file_tree.project_root == Path.expand(browse_dir)
    assert state.workspace.file_tree.browsing_only? == true
    assert SessionState.project_root(state.workspace) == nil

    refocused = FileTreeCommands.leave_focus(state)
    opened = ProjectCommands.execute(refocused, :project_find_file)

    {:picker, %{picker_ui: picker}} = opened.shell_runtime.state.modal
    assert picker.source == DirectorySource

    assert %FilesystemContext{
             query: %{
               resolution: {:browse, ^canonical_cwd, ""},
               session: %{conversation_origin: "conv-sidebar-unrooted"}
             }
           } = picker.context

    assert {:ok, items, %{}} = DirectorySource.async_fetch(Context.from_editor_state(opened))
    assert Enum.any?(items, &(&1.search_text == "sidebar_entry.txt"))

    closed_sidebar = FileTreeCommands.toggle(refocused)
    assert SessionState.project_root(closed_sidebar.workspace) == nil
    reopened = ProjectCommands.execute(closed_sidebar, :project_find_file)
    {:picker, %{picker_ui: reopened_picker}} = reopened.shell_runtime.state.modal
    assert reopened_picker.source == DirectorySource
  end

  test "project_find_file keeps stale-activation rejection when a rooted chat opens the Files sidebar and loses its project",
       %{tmp_dir: tmp_dir} do
    project_root = Path.join(tmp_dir, "rooted-with-sidebar")
    File.mkdir_p!(project_root)
    Project.switch(project_root)
    _ = Call.state(Project)

    on_exit(fn ->
      Project.close()
      _ = Call.state(Project)
    end)

    rooted_with_sidebar =
      TestHelpers.base_state(content: "buffer")
      |> set_file_tree_root(project_root)
      |> focus_conversation("conv-sidebar-rooted")
      |> FileTreeCommands.toggle()
      |> FileTreeCommands.leave_focus()

    assert rooted_with_sidebar.workspace.file_tree.browsing_only? == false
    assert SessionState.project_root(rooted_with_sidebar.workspace) == Path.expand(project_root)

    Project.close()
    _ = Call.state(Project)

    opened = ProjectCommands.execute(rooted_with_sidebar, :project_find_file)
    {:picker, %{picker_ui: picker}} = opened.shell_runtime.state.modal
    assert picker.source == FileSource

    assert %{
             conversation_origin: "conv-sidebar-rooted",
             project_error: "Directory workspace is no longer active"
           } = picker.context
  end

  test "project_find_file opens DirectorySource from a single-file launch inside a repo while retaining inferred root",
       %{tmp_dir: tmp_dir} do
    previous_cwd = File.cwd!()
    repo_root = Path.join(tmp_dir, "repo")
    lib_dir = Path.join(repo_root, "lib")
    file_path = Path.join(lib_dir, "app.ex")
    File.mkdir_p!(lib_dir)
    File.write!(Path.join(repo_root, "mix.exs"), "defmodule Repo.MixProject do\nend\n")
    File.write!(file_path, "defmodule Repo.App do\nend\n")
    File.cd!(lib_dir)
    {:ok, canonical_cwd} = Root.canonical_path(lib_dir)

    on_exit(fn ->
      File.cd!(previous_cwd)
      Project.close()
      _ = Call.state(Project)
    end)

    Project.close()
    _ = Call.state(Project)

    single_file_state =
      startup_state(tmp_dir,
        project_root: repo_root,
        startup_file: file_path,
        session_dir: Path.join(tmp_dir, "sessions-single-file")
      )
      |> MingaEditor.Startup.open_startup_file(startup_file: file_path)

    # Non-picker file-context consumers keep the inferred root, while workspace_root stays nil.
    assert single_file_state.workspace.file_tree.project_root == repo_root
    assert single_file_state.workspace.file_tree.workspace_activated? == false
    assert FileTreeState.workspace_root(single_file_state.workspace.file_tree) == nil
    assert SessionState.project_root(single_file_state.workspace) == repo_root

    # Opening the Files sidebar from a single-file launch also preserves the inferred root
    # for file-context consumers without activating a directory workspace.
    with_sidebar =
      single_file_state
      |> FileTreeCommands.toggle()
      |> FileTreeCommands.leave_focus()

    assert with_sidebar.workspace.file_tree.browsing_only? == false
    assert with_sidebar.workspace.file_tree.workspace_activated? == false
    assert FileTreeState.workspace_root(with_sidebar.workspace.file_tree) == nil
    assert SessionState.project_root(with_sidebar.workspace) == repo_root

    opened =
      single_file_state
      |> focus_conversation("conv-single-file")
      |> ProjectCommands.execute(:project_find_file)

    {:picker, %{picker_ui: picker}} = opened.shell_runtime.state.modal
    assert picker.source == DirectorySource

    assert %FilesystemContext{
             query: %{
               resolution: {:browse, ^canonical_cwd, ""},
               session: %{conversation_origin: "conv-single-file"}
             }
           } = picker.context

    assert {:ok, items, %{}} = DirectorySource.async_fetch(Context.from_editor_state(opened))
    assert Enum.any?(items, &(&1.search_text == "app.ex"))

    # A genuinely rooted startup (Project active before Startup.build_initial_state/1) still
    # rejects stale activation after Project.close().
    Project.switch(repo_root)
    _ = Call.state(Project)

    rooted_startup_state =
      startup_state(tmp_dir,
        project_root: repo_root,
        startup_file: nil,
        session_dir: Path.join(tmp_dir, "sessions-rooted")
      )

    assert rooted_startup_state.workspace.file_tree.workspace_activated? == true
    assert FileTreeState.workspace_root(rooted_startup_state.workspace.file_tree) == repo_root
    assert SessionState.project_root(rooted_startup_state.workspace) == repo_root

    Project.close()
    _ = Call.state(Project)

    stale_opened =
      rooted_startup_state
      |> focus_conversation("conv-rooted-startup")
      |> ProjectCommands.execute(:project_find_file)

    {:picker, %{picker_ui: stale_picker}} = stale_opened.shell_runtime.state.modal
    assert stale_picker.source == FileSource

    assert %{
             conversation_origin: "conv-rooted-startup",
             project_error: "Directory workspace is no longer active"
           } = stale_picker.context
  end

  test "project_find_file opens DirectorySource after a refused broad-root startup", %{
    tmp_dir: tmp_dir
  } do
    previous_cwd = File.cwd!()
    browse_dir = Path.join(tmp_dir, "broad-browse")
    File.mkdir_p!(browse_dir)
    File.write!(Path.join(browse_dir, "note.txt"), "hi")
    File.cd!(browse_dir)
    {:ok, canonical_cwd} = Root.canonical_path(browse_dir)
    home = System.user_home!()

    on_exit(fn ->
      File.cd!(previous_cwd)
      Project.close()
      _ = Call.state(Project)
    end)

    # Broad roots ($HOME or /) are refused by Root.directory/1, leaving Project.snapshot/1 nil.
    Project.close()
    _ = Call.state(Project)
    Project.switch(home)
    _ = Call.state(Project)
    assert Project.snapshot() == nil

    broad_state =
      startup_state(tmp_dir,
        project_root: home,
        startup_file: nil,
        session_dir: Path.join(tmp_dir, "sessions-broad")
      )

    assert broad_state.workspace.file_tree.workspace_activated? == false
    assert FileTreeState.workspace_root(broad_state.workspace.file_tree) == nil

    opened =
      broad_state
      |> focus_conversation("conv-broad-root")
      |> ProjectCommands.execute(:project_find_file)

    {:picker, %{picker_ui: picker}} = opened.shell_runtime.state.modal
    assert picker.source == DirectorySource

    assert %FilesystemContext{
             query: %{
               resolution: {:browse, ^canonical_cwd, ""},
               session: %{conversation_origin: "conv-broad-root"}
             }
           } = picker.context
  end

  test "editor restart after activating another project on a single-file launch uses the active workspace",
       %{tmp_dir: tmp_dir} do
    repo_root = Path.join(tmp_dir, "initial-repo")
    other_root = Path.join(tmp_dir, "activated-repo")
    lib_dir = Path.join(repo_root, "lib")
    file_path = Path.join(lib_dir, "main.ex")
    File.mkdir_p!(lib_dir)
    File.mkdir_p!(other_root)
    File.write!(Path.join(repo_root, "mix.exs"), "defmodule Initial.MixProject do\nend\n")
    File.write!(Path.join(other_root, "mix.exs"), "defmodule Activated.MixProject do\nend\n")
    File.write!(file_path, "defmodule Initial.Main do\nend\n")
    File.write!(Path.join(other_root, "target.ex"), "defmodule Activated.Target do\nend\n")
    {:ok, canonical_repo} = Root.canonical_path(repo_root)
    {:ok, canonical_other} = Root.canonical_path(other_root)

    on_exit(fn ->
      Minga.CLI.prepare_startup([], :app)
      Project.close()
      _ = Call.state(Project)
    end)

    :ok = Minga.CLI.prepare_startup([file_path], {:terminal, repo_root})
    Project.close()
    _ = Call.state(Project)

    initial_state =
      startup_state(tmp_dir,
        infer_project_root: true,
        session_dir: Path.join(tmp_dir, "sessions-restart-initial")
      )

    assert initial_state.workspace.file_tree.project_root == canonical_repo
    assert initial_state.workspace.file_tree.workspace_activated? == false
    assert FileTreeState.workspace_root(initial_state.workspace.file_tree) == nil
    assert SessionState.project_root(initial_state.workspace) == canonical_repo

    # Simulate switching to another project while :cli_startup_file remains set, then restarting Editor.
    Project.switch(other_root)
    _ = Call.state(Project)

    restarted_state =
      startup_state(tmp_dir,
        infer_project_root: true,
        session_dir: Path.join(tmp_dir, "sessions-restart-restarted")
      )

    assert restarted_state.workspace.file_tree.project_root == canonical_other
    assert restarted_state.workspace.file_tree.workspace_activated? == true
    assert FileTreeState.workspace_root(restarted_state.workspace.file_tree) == canonical_other
    assert SessionState.project_root(restarted_state.workspace) == canonical_other

    opened =
      restarted_state
      |> focus_conversation("conv-restarted")
      |> ProjectCommands.execute(:project_find_file)

    {:picker, %{picker_ui: picker}} = opened.shell_runtime.state.modal
    assert picker.source == FileSource

    assert %{
             conversation_origin: "conv-restarted",
             directory_activation: {%Root{path: ^canonical_other}, _activation_id}
           } = picker.context
  end

  @spec startup_state(String.t(), keyword()) :: EditorState.t()
  defp startup_state(tmp_dir, opts) do
    id = System.unique_integer([:positive])
    options = start_supervised!({Minga.Config.Options, name: nil}, id: {:options, id})
    sidebar = :"project_test_sidebar_#{id}"

    start_supervised!({MingaEditor.Extension.Sidebar, name: sidebar, notify: false},
      id: {:sb, id}
    )

    events = :"project_test_events_#{id}"
    start_supervised!(Minga.Events.child_spec(name: events), id: {:events, id})

    defaults = [
      backend: :headless,
      rendering: :disabled,
      port_manager: nil,
      parser_manager: nil,
      options_server: options,
      sidebar_registry: sidebar,
      events_registry: events,
      session_dir: Path.join(tmp_dir, "sessions-#{id}")
    ]

    MingaEditor.Startup.build_initial_state(Keyword.merge(defaults, opts))
  end

  @spec focus_conversation(EditorState.t(), String.t()) :: EditorState.t()
  defp focus_conversation(state, id) do
    window = MingaEditor.Window.new_agent_chat(1, id, MingaEditor.Viewport.new(24, 80), nil)
    windows = Windows.set_map(state.workspace.windows, %{1 => window})
    %{state | workspace: SessionState.set_windows(state.workspace, windows)}
  end

  @spec set_file_tree_root(EditorState.t(), String.t()) :: EditorState.t()
  defp set_file_tree_root(state, root) do
    file_tree = FileTreeState.set_project_root(state.workspace.file_tree, root)
    %{state | workspace: SessionState.set_file_tree(state.workspace, file_tree)}
  end
end
