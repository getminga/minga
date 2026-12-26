defmodule MingaEditor.UI.Picker.FileSourceAsyncTest do
  @moduledoc "Tests FileSource behavior that does not mutate the global project singleton."

  use ExUnit.Case, async: false

  alias Minga.Git.Repo, as: GitRepo
  alias Minga.Git.StatusEntry
  alias Minga.Git.Stub, as: GitStub
  alias Minga.Project
  alias Minga.Project.Root
  alias Minga.Project.SlowFileFind
  alias Minga.Test.Call
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.State.FileTree
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.FileSource
  alias MingaEditor.UI.Picker.FindFileSession
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.ProjectFileCandidate
  alias MingaEditor.UI.Picker.ProjectFileSignals

  @moduletag :tmp_dir

  setup do
    original_workspace = Project.snapshot()
    on_exit(fn -> restore_project(original_workspace) end)
    :ok
  end

  test "no-workspace picker returns no candidates without a cwd fallback" do
    context =
      TestHelpers.base_state(content: "loose file")
      |> Context.from_editor_state(%{project_root: nil})

    assert FileSource.candidates(context) == []
  end

  test "inactive picker roots do not start direct inventory", %{tmp_dir: tmp_dir} do
    project = Path.join(tmp_dir, "inactive-project")
    File.mkdir_p!(project)
    File.write!(Path.join(project, "would-have-been-scanned.txt"), "content")
    {:ok, root} = Root.directory(project)

    context =
      TestHelpers.base_state(content: "loose file")
      |> Context.from_editor_state(%{project_root: root})

    assert FileSource.candidates(context) == []
  end

  test "async fetch preserves an explicit project service failure" do
    context =
      TestHelpers.base_state(content: "loose file")
      |> Context.from_editor_state(%{project_error: "Project service is unavailable"})

    assert FileSource.async_fetch(context) == {:error, "Project service is unavailable"}
  end

  test "inventory errors take precedence over a replaced activation of the same root",
       %{tmp_dir: project} do
    events = :"picker_events_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: events})
    Minga.Events.subscribe(:project_rebuild_failed, events)
    Minga.Events.subscribe(:project_rebuilt, events)

    server =
      start_supervised!(
        {Project,
         name: nil,
         subscribe: false,
         command_frecency: %{},
         file_find_module: SlowFileFind,
         events_registry: events}
      )

    {:ok, root} = Root.directory(project)
    {:ok, first} = Project.activate(server, root)
    session = FindFileSession.new(project, project, first)
    state = TestHelpers.base_state(content: "initial")
    context = Context.from_editor_state(state, FindFileSession.project_context(session))
    pinned = %{context | project_server: server}

    {:ok, current} = Project.activate(server, root)
    assert FileSource.async_fetch(pinned) == {:error, "Project file inventory is loading"}

    %{rebuild_pid: worker} = Call.state(server)
    :ok = SlowFileFind.complete(worker, {:error, "permission denied"})

    assert_receive {:minga_event, :project_rebuild_failed, %{root: ^project}}

    assert FileSource.async_fetch(pinned) ==
             {:error, "Project file inventory failed: permission denied"}

    :ok = Project.invalidate(server)
    %{rebuild_pid: worker} = Call.state(server)
    :ok = SlowFileFind.complete(worker, {:ok, ["current.txt"]})

    assert_receive {:minga_event, :project_rebuilt, %{root: ^project}}
    assert FileSource.async_fetch(pinned) == {:error, "Directory workspace is no longer active"}

    live = Context.with_picker_context(pinned, nil)
    activation_id = current.activation_id

    assert {:ok, [%Item{id: %ProjectFileCandidate{path: "current.txt"}} = item],
            %{project_activation_id: ^activation_id}} = FileSource.async_fetch(live)

    assert [^item] = FileSource.candidates(live)
  end

  test "frecency and Git scores stack once per path and keep the last Git status",
       %{tmp_dir: project} do
    files = ~w(z-git.ex plain.ex z-visited.ex b-git.ex a-visited.ex)
    Enum.each(["off-list.ex" | files], &File.write!(Path.join(project, &1), "text"))

    events = :"picker_events_#{System.unique_integer([:positive])}"
    start_supervised!({Registry, keys: :duplicate, name: events})
    Minga.Events.subscribe(:project_rebuilt, events)

    server =
      start_supervised!(
        {Project,
         name: nil,
         subscribe: false,
         command_frecency: %{},
         file_find_module: SlowFileFind,
         events_registry: events}
      )

    {:ok, root} = Root.directory(project)
    {:ok, _snapshot} = Project.activate(server, root)
    %{rebuild_pid: worker} = Call.state(server)
    :ok = SlowFileFind.complete(worker, {:ok, files})
    assert_receive {:minga_event, :project_rebuilt, %{root: ^project}}

    context = TestHelpers.base_state(content: "initial") |> Context.from_editor_state()
    context = %{context | project_server: server}
    assert Enum.map(FileSource.candidates(context), & &1.id.path) == files

    :ok = Project.record_file_for_root(server, root, "off-list.ex")
    assert Enum.map(FileSource.candidates(context), & &1.id.path) == Enum.sort(files)

    :ok = Project.record_file_for_root(server, root, "a-visited.ex")
    :ok = Project.record_file_for_root(server, root, "z-visited.ex")
    :ok = GitStub.set_root(project, project)

    :ok =
      GitStub.set_status(project, [
        %StatusEntry{path: "off-list-git.ex", status: :deleted, staged: false},
        %StatusEntry{path: "z-git.ex", status: :added, staged: true},
        %StatusEntry{path: "b-git.ex", status: :modified, staged: false},
        %StatusEntry{path: "z-git.ex", status: :unknown, staged: false},
        %StatusEntry{path: "z-visited.ex", status: :modified, staged: false}
      ])

    on_exit(fn -> GitStub.clear(project) end)
    repo = start_supervised!({GitRepo, git_root: project, events_registry: events})
    :ok = GitRepo.await_refresh(repo)

    assert Enum.map(FileSource.candidates(context), &{&1.id.path, &1.meta.git}) == [
             {"z-visited.ex", :modified},
             {"a-visited.ex", nil},
             {"b-git.ex", :modified},
             {"z-git.ex", :unknown},
             {"plain.ex", nil}
           ]
  end

  test "candidates preserve git badges and ranking before and after monorepo Git.Repo widens", %{
    tmp_dir: tmp_dir
  } do
    mono = Path.join(tmp_dir, "mono-picker")
    app_a = Path.join(mono, "apps/a")
    app_b = Path.join(mono, "apps/b")
    app_a_extra = Path.join(mono, "apps/a_extra")

    for dir <- [app_a, app_b, app_a_extra] do
      File.mkdir_p!(Path.join(dir, "lib"))
    end

    files = ["lib/plain.ex", "lib/target.ex"]

    for f <- files do
      File.write!(Path.join(app_a, f), "")
    end

    File.write!(Path.join(app_b, "lib/sibling.ex"), "")
    File.write!(Path.join(app_a_extra, "lib/adjacent.ex"), "")

    events = :"picker_widen_events_#{System.unique_integer([:positive])}"
    start_supervised!({Minga.Events, name: events})
    Minga.Events.subscribe(:project_rebuilt, events)

    server =
      start_supervised!(
        {Project,
         name: nil,
         subscribe: false,
         command_frecency: %{},
         file_find_module: SlowFileFind,
         events_registry: events}
      )

    {:ok, root} = Root.directory(app_a)
    {:ok, _snapshot} = Project.activate(server, root)
    %{rebuild_pid: worker} = Call.state(server)
    :ok = SlowFileFind.complete(worker, {:ok, files})
    assert_receive {:minga_event, :project_rebuilt, %{root: ^app_a}}

    GitStub.set_root(mono, mono)
    GitStub.set_root(app_a, mono)
    GitStub.set_root(app_b, mono)
    GitStub.set_branch(mono, "main")

    GitStub.set_status(mono, [
      %StatusEntry{path: "apps/a/lib/target.ex", status: :modified, staged: false},
      %StatusEntry{path: "apps/b/lib/sibling.ex", status: :modified, staged: false},
      %StatusEntry{path: "apps/a_extra/lib/adjacent.ex", status: :added, staged: true}
    ])

    {:ok, repo_pid} = GitRepo.ensure_started(mono, app_a, events)
    :ok = GitRepo.await_refresh(repo_pid)

    on_exit(fn ->
      if pid = GitRepo.lookup(mono) do
        DynamicSupervisor.terminate_child(Minga.Git.Repo.Supervisor, pid)
      end

      for p <- [app_b, app_a, mono], do: GitStub.clear(p)
    end)

    context = TestHelpers.base_state(content: "initial") |> Context.from_editor_state()
    context = %{context | project_server: server}

    assert ProjectFileSignals.git_status(app_a) == %{"lib/target.ex" => :modified}

    assert Enum.map(FileSource.candidates(context), &{&1.id.path, &1.meta.git}) == [
             {"lib/target.ex", :modified},
             {"lib/plain.ex", nil}
           ]

    {:ok, ^repo_pid} = GitRepo.ensure_started(mono, app_b, events)
    :ok = GitRepo.await_refresh(repo_pid)

    assert ProjectFileSignals.git_status(app_a) == %{"lib/target.ex" => :modified}

    assert Enum.map(FileSource.candidates(context), &{&1.id.path, &1.meta.git}) == [
             {"lib/target.ex", :modified},
             {"lib/plain.ex", nil}
           ]
  end

  test "selection uses the candidate root after the file tree changes", %{tmp_dir: tmp_dir} do
    original_root = Path.join(tmp_dir, "original")
    current_tree_root = Path.join(tmp_dir, "current")
    File.mkdir_p!(original_root)
    File.mkdir_p!(current_tree_root)
    File.write!(Path.join(original_root, "same.txt"), "original")
    File.write!(Path.join(current_tree_root, "same.txt"), "current")
    {:ok, root} = Root.directory(original_root)
    activation_id = activate_project!(root).activation_id

    state =
      TestHelpers.base_state(content: "initial")
      |> set_file_tree(%FileTree{project_root: current_tree_root})

    initial_pids = state.workspace.buffers.list
    item = %Item{id: candidate!(root, "same.txt", activation_id), label: "same.txt"}
    state = FileSource.on_select(item, state)
    new_pids = Enum.reject(state.workspace.buffers.list, &Enum.member?(initial_pids, &1))
    on_exit(fn -> Enum.each(new_pids, &stop_pid/1) end)

    assert Minga.Buffer.file_path(state.workspace.buffers.active) ==
             Path.join(original_root, "same.txt")
  end

  test "offered actions omit Delete and stale delete delivery preserves disk bytes", %{
    tmp_dir: tmp_dir
  } do
    project = Path.join(tmp_dir, "stale-delete")
    path = Path.join(project, "kept.txt")
    bytes = <<0, 1, 2, "keep me">>
    File.mkdir_p!(project)
    File.write!(path, bytes)
    {:ok, root} = Root.directory(project)

    state = TestHelpers.base_state(content: "initial")
    item = %Item{id: candidate!(root, "kept.txt"), label: "kept.txt"}

    assert FileSource.actions(item) == [
             {"Open", :open},
             {"Open in split", :open_split},
             {"Pin", :toggle_pin},
             {"Copy path", :copy_path},
             {"Copy relative path", :copy_relative}
           ]

    assert FileSource.on_action(:delete, item, state) == state
    assert File.read!(path) == bytes
  end

  describe "enrich/1" do
    test "builds icon, color, two-line description, and git annotation for winners", %{
      tmp_dir: tmp_dir
    } do
      {:ok, root} = Root.directory(tmp_dir)
      candidate = candidate!(root, "lib/foo/bar.ex")

      lean = %Item{
        id: candidate,
        label: "bar.ex",
        search_text: "lib/foo/bar.ex",
        meta: %{git: :modified}
      }

      [enriched] = FileSource.enrich([lean])

      assert enriched.id == candidate
      assert String.ends_with?(enriched.label, " bar.ex")
      assert String.first(enriched.label) != "b"
      assert enriched.description == "lib/foo"
      assert enriched.annotation == "M"
      assert enriched.status == nil
      assert is_integer(enriched.icon_color)
    end

    test "uses an empty description for root-level files and no git annotation", %{
      tmp_dir: tmp_dir
    } do
      {:ok, root} = Root.directory(tmp_dir)

      lean = %Item{
        id: candidate!(root, "mix.exs"),
        label: "mix.exs",
        search_text: "mix.exs",
        meta: %{git: nil}
      }

      [enriched] = FileSource.enrich([lean])
      assert enriched.description == ""
      assert enriched.annotation == nil
    end
  end

  describe "conversation_context/2" do
    test "distinguishes absent workspace from stale activations and rooted matches", %{
      tmp_dir: tmp_dir
    } do
      dir_a = Path.join(tmp_dir, "dir_a")
      dir_b = Path.join(tmp_dir, "dir_b")
      File.mkdir_p!(dir_a)
      File.mkdir_p!(dir_b)
      {:ok, root_a} = Root.directory(dir_a)
      {:ok, root_b} = Root.directory(dir_b)

      server =
        start_supervised!(
          {Project,
           name: nil, subscribe: false, command_frecency: %{}, file_find_module: SlowFileFind}
        )

      base = TestHelpers.base_state(content: "chat")
      base = %{base | interaction: %{base.interaction | project_server: server}}

      assert FileSource.conversation_context(base, "conv-1") == :no_workspace

      rooted = set_file_tree(base, %FileTree{project_root: dir_a})

      assert FileSource.conversation_context(rooted, "conv-1") == %{
               conversation_origin: "conv-1",
               project_error: "Directory workspace is no longer active"
             }

      {:ok, %{activation_id: id_a}} = Project.activate(server, root_a)

      assert FileSource.conversation_context(rooted, "conv-1") == %{
               conversation_origin: "conv-1",
               directory_activation: {root_a, id_a}
             }

      assert FileSource.conversation_context(base, "conv-1") == :no_workspace

      {:ok, %{activation_id: id_b}} = Project.activate(server, root_b)

      assert FileSource.conversation_context(rooted, "conv-1") == %{
               conversation_origin: "conv-1",
               project_error: "Directory workspace is no longer active"
             }

      dead = spawn(fn -> :ok end)
      ref = Process.monitor(dead)
      assert_receive {:DOWN, ^ref, :process, ^dead, _reason}

      unrooted_unavailable = %{base | interaction: %{base.interaction | project_server: dead}}
      assert FileSource.conversation_context(unrooted_unavailable, "conv-1") == :no_workspace

      unavailable = %{rooted | interaction: %{rooted.interaction | project_server: dead}}

      assert FileSource.conversation_context(unavailable, "conv-1") == %{
               conversation_origin: "conv-1",
               project_error: "Project service is unavailable"
             }

      browsing_tree =
        FileTree.open(
          %FileTree{},
          Minga.Project.FileTree.new(dir_a),
          nil,
          browsing_only?: true
        )

      browsing_state = set_file_tree(base, browsing_tree)
      assert FileSource.conversation_context(browsing_state, "conv-1") == :no_workspace

      rerooted_browsing =
        FileTree.begin_root_scan(browsing_tree, Minga.Project.FileTree.new(dir_b), :reroot)

      assert FileSource.conversation_context(set_file_tree(base, rerooted_browsing), "conv-1") ==
               :no_workspace

      activated_from_browsing = FileTree.set_project_root(rerooted_browsing, dir_b)

      assert FileSource.conversation_context(
               set_file_tree(base, activated_from_browsing),
               "conv-1"
             ) == %{
               conversation_origin: "conv-1",
               directory_activation: {root_b, id_b}
             }
    end
  end

  @spec candidate!(Root.t(), String.t(), Minga.Project.WorkspaceSnapshot.activation_id() | nil) ::
          ProjectFileCandidate.t()
  defp candidate!(root, path, activation_id \\ nil) do
    {:ok, candidate} = ProjectFileCandidate.new(root, path, activation_id)
    candidate
  end

  @spec activate_project!(Root.t()) :: Minga.Project.WorkspaceSnapshot.t()
  defp activate_project!(%Root{path: path} = root) do
    Minga.Events.subscribe(:project_rebuilt)
    assert {:ok, snapshot} = Project.activate(root)

    if snapshot.rebuilding? do
      assert_receive {:minga_event, :project_rebuilt,
                      %Minga.Events.ProjectRebuiltEvent{root: ^path}}
    end

    _ = Call.state(Project)
    Project.snapshot()
  end

  @spec restore_project(Minga.Project.WorkspaceSnapshot.t() | nil) :: :ok
  defp restore_project(nil) do
    Project.close()
    _ = Call.state(Project)
    :ok
  end

  defp restore_project(%Minga.Project.WorkspaceSnapshot{root: root}) do
    Project.close()
    _ = Call.state(Project)
    _ = Project.activate(root)
    :ok
  end

  @spec set_file_tree(MingaEditor.State.t(), FileTree.t()) :: MingaEditor.State.t()
  defp set_file_tree(state, file_tree) do
    %{state | workspace: SessionState.set_file_tree(state.workspace, file_tree)}
  end

  defp stop_pid(pid) do
    GenServer.stop(pid)
  catch
    :exit, _ -> :ok
  end
end
