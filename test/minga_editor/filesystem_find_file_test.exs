defmodule MingaEditor.FilesystemFindFileTest do
  use Minga.Test.SessionCase, async: true

  @moduletag :share_session_artifacts

  @moduletag :tmp_dir

  alias Minga.Buffer
  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Config.Options
  alias Minga.Events
  alias Minga.Project
  alias Minga.Project.Root
  alias Minga.Project.WorkspaceSnapshot
  alias Minga.Protocol.Opcodes
  alias Minga.Test.Call
  alias Minga.Test.PickerProjectFixture, as: ProjectFixture
  alias Minga.Test.ScopedInputHelpers
  alias Minga.Test.SessionCase
  alias Minga.Test.StubServer
  alias MingaAgent.DraftSnapshot
  alias MingaAgent.EventLog.EventRecord
  alias MingaAgent.ProjectView
  alias MingaAgent.Session
  alias MingaAgent.Session.{ConnectionSnapshot, ConnectionTarget, Continuation}
  alias MingaAgent.SessionManager
  alias MingaAgent.SessionStore
  alias MingaAgent.ToolCall
  alias MingaAgent.Tool.Output
  alias MingaAgent.Tool.Output.{Range, Reference}
  alias MingaEditor.Agent.ConversationRestore
  alias MingaEditor.Agent.TranscriptSourceTarget
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Agent.UIState.Panel
  alias MingaEditor.Agent.UIState.TranscriptProjection
  alias MingaEditor.Commands.Agent, as: AgentCommands
  alias MingaEditor.Commands.Project, as: ProjectCommands
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.Effect.Policy
  alias MingaEditor.Effect.Request
  alias MingaEditor.FindFileWorkflow
  alias MingaEditor.Frontend.Protocol
  alias MingaEditor.Handlers.BufferRegistry
  alias MingaEditor.Handlers.FileEventHandler
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.Handlers.SessionRestore
  alias MingaEditor.Input
  alias MingaEditor.Input.ActMenu, as: ActMenuInput
  alias MingaEditor.Input.Router
  alias MingaEditor.PickerUI
  alias MingaEditor.RenderModel.UI.{AgentChatBuilder, AgentChatResident}
  alias MingaEditor.RenderPipeline.Intent
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.Renderer.TranscriptUpdate
  alias MingaEditor.Remote.SessionClient.Attachment
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.Shell.Traditional.NoticeWorkflow
  alias MingaEditor.Shell.Traditional.Workflow, as: TraditionalWorkflow
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.{Conversation, Conversations}
  alias MingaEditor.State.Conversation.RemoteSession
  alias MingaEditor.State.FileTree, as: FileTreeState
  alias MingaEditor.State.ModalOverlay.Picker, as: PickerPayload
  alias MingaEditor.State.Interaction
  alias MingaEditor.State.Picker, as: PickerState
  alias MingaEditor.State.Remote
  alias MingaEditor.State.Windows
  alias MingaEditor.Target
  alias MingaEditor.UI.Picker
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.DirectorySource
  alias MingaEditor.UI.Picker.FetchEffect
  alias MingaEditor.UI.Picker.FileSource
  alias MingaEditor.UI.Picker.FilesystemCandidate
  alias MingaEditor.UI.Picker.FilesystemContext
  alias MingaEditor.UI.Picker.FilesystemQuery
  alias MingaEditor.UI.Picker.FindFileSession
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.MatchEffect
  alias MingaEditor.UI.Picker.ProjectFileCandidate
  alias MingaEditor.UI.Picker.Source
  alias MingaEditor.Window
  alias MingaEditor.WindowTree

  @op_gui_action Opcodes.gui_action()
  @gui_action_picker_query_changed Opcodes.gui_action_picker_query_changed()
  @gui_action_picker_item_activate Opcodes.gui_action_picker_item_activate()

  setup %{tmp_dir: root} do
    on_exit(fn -> terminate_tmp_dir_buffers(root) end)
    :ok
  end

  test "project finder switches to an absolute directory and restores the captured project source",
       %{
         tmp_dir: tmp_dir
       } do
    project = Path.join(tmp_dir, "project")
    outside = Path.join(tmp_dir, "outside")
    File.mkdir!(project)
    File.mkdir!(outside)
    {:ok, root} = Root.directory(project)
    session = FindFileSession.new(project, tmp_dir, WorkspaceSnapshot.activate(root))
    state = project_picker_state(session)

    switched =
      PickerUI.replace_query(state, picker_state(state).query_generation, 1, outside <> "/")

    {:picker, %{picker_ui: filesystem}} = switched.shell_runtime.state.modal

    assert filesystem.source == DirectorySource
    assert filesystem.picker.query == outside <> "/"
    assert filesystem.context.query.resolution == {:browse, outside, ""}
    assert filesystem.restore == picker_state(state).restore

    restored = PickerUI.replace_query(switched, filesystem.query_generation, 2, "readme")
    {:picker, %{picker_ui: project_picker}} = restored.shell_runtime.state.modal

    assert project_picker.source == FileSource
    assert project_picker.picker.query == "readme"
    assert project_picker.context.find_file_session == session
    assert project_picker.restore == picker_state(state).restore
  end

  test "filtering a loaded directory reuses its direct children and invalidates the old query", %{
    tmp_dir: tmp_dir
  } do
    alpha = Path.join(tmp_dir, "alpha.txt")
    File.write!(alpha, "alpha")
    File.write!(Path.join(tmp_dir, "beta.txt"), "beta")
    query = directory_query(tmp_dir)
    ready = ready_directory_state(query)
    {:picker, %{picker_ui: before}} = ready.shell_runtime.state.modal
    File.rm!(alpha)

    filtered =
      PickerUI.replace_query(
        ready,
        before.query_generation,
        1,
        Path.join(tmp_dir, "alp")
      )

    {:picker, %{picker_ui: after_edit}} = filtered.shell_runtime.state.modal

    assert after_edit.load_status == :ready
    assert after_edit.fetch_revision == nil
    refute after_edit.context.query.identity == query.identity
    assert [%Item{id: %FilesystemCandidate{path: path}}] = after_edit.picker.filtered
    assert path == alpha
    refute PickerState.current_fetch?(after_edit, before.fetch_revision, query.identity)
  end

  test "unknown file in a loaded directory offers to create it and opens the created buffer", %{
    tmp_dir: tmp_dir
  } do
    File.write!(Path.join(tmp_dir, "alpha.txt"), "alpha")
    query = directory_query(tmp_dir)
    ready = ready_directory_state(query)
    before = picker_state(ready)
    target = Path.join(tmp_dir, "new_file.txt")

    filtered =
      PickerUI.replace_query(ready, before.query_generation, 1, target)

    after_edit = picker_state(filtered)
    assert after_edit.load_status == :ready
    assert after_edit.fetch_revision == nil

    assert [%Item{id: {:next_step, {:create_file, ^target}}, label: label}] =
             after_edit.picker.filtered

    assert label == "Create ~/new_file.txt"
    assert after_edit.picker.empty.why == "No entry matches in ~."

    created = PickerUI.handle_key(filtered, 13, 0)
    on_exit(fn -> stop_added_buffers(created, ready) end)

    assert created.shell_runtime.state.modal == :none
    assert File.regular?(target)
    assert Minga.Buffer.file_path(created.workspace.buffers.active) == target
  end

  test "unknown path in a missing directory offers to create parent folders and the file", %{
    tmp_dir: tmp_dir
  } do
    target = Path.join([tmp_dir, "missing", "nested", "notes.md"])
    query = FilesystemQuery.parse(session(tmp_dir), target)
    ready = ready_directory_state(query)
    after_fetch = picker_state(ready)

    assert after_fetch.load_status == :ready

    assert [%Item{id: {:next_step, {:create_file, ^target}}, label: label}] =
             after_fetch.picker.filtered

    assert label == "Create ~/missing/nested/notes.md"
    assert after_fetch.picker.empty.why == "Folder ~/missing/nested does not exist yet."

    created = PickerUI.handle_key(ready, 13, 0)
    on_exit(fn -> stop_added_buffers(created, ready) end)

    assert created.shell_runtime.state.modal == :none
    assert File.regular?(target)
    assert Minga.Buffer.file_path(created.workspace.buffers.active) == target
  end

  test "missing directory ending with a slash offers to create the folder", %{
    tmp_dir: tmp_dir
  } do
    dir = Path.join([tmp_dir, "new_parent", "child"])
    query = FilesystemQuery.parse(session(tmp_dir), dir <> "/")
    ready = ready_directory_state(query)
    after_fetch = picker_state(ready)

    assert [%Item{id: {:next_step, {:create_dir, ^dir}}, label: label}] =
             after_fetch.picker.filtered

    assert label == "Create folder ~/new_parent/child/"

    created = PickerUI.handle_key(ready, 13, 0)
    assert created.shell_runtime.state.modal == :none
    assert File.dir?(dir)
    assert NoticeWorkflow.message(created) == "Created folder #{dir}"
  end

  test "typing an existing dotfile or hidden folder name refetches instead of offering Create",
       %{
         tmp_dir: tmp_dir
       } do
    hidden_file = Path.join(tmp_dir, ".hidden")
    hidden_dir = Path.join(tmp_dir, ".hiddendir")
    File.write!(hidden_file, "secret")
    File.mkdir!(hidden_dir)

    tasks = start_supervised!(Task.Supervisor)
    scheduler = start_supervised!({EffectScheduler, task_supervisor: tasks})
    :ok = EffectScheduler.attach(scheduler, self())
    base = TestHelpers.base_state(content: "initial", effect_scheduler: scheduler)
    {loading, request} = loading_directory_state(base, directory_query(tmp_dir))
    {:ok, result} = FetchEffect.run(request.effect)
    {ready, _outcome} = FetchEffect.apply(loading, Outcome.completed(request, result))
    before = picker_state(ready)

    file_loading = PickerUI.replace_query(ready, before.query_generation, 1, hidden_file)
    assert picker_state(file_loading).load_status == :loading
    file_ready = file_loading |> complete_directory_fetch(scheduler) |> picker_state()

    assert [%Item{id: %FilesystemCandidate{path: ^hidden_file, kind: :file}}] =
             file_ready.picker.filtered

    assert file_ready.picker.empty == nil

    dir_loading =
      PickerUI.replace_query(ready, before.query_generation, 2, hidden_dir)

    assert picker_state(dir_loading).load_status == :loading
    dir_ready = dir_loading |> complete_directory_fetch(scheduler) |> picker_state()

    assert [%Item{id: %FilesystemCandidate{path: ^hidden_dir, kind: :directory}}] =
             dir_ready.picker.filtered

    assert dir_ready.picker.empty == nil
  end

  test "folder confirmation stays in one picker and preserves its original restore point", %{
    tmp_dir: tmp_dir
  } do
    nested = Path.join(tmp_dir, "folder with space")
    File.mkdir!(nested)
    File.write!(Path.join(nested, "inside.txt"), "inside")
    ready = ready_directory_state(directory_query(tmp_dir))
    {:picker, %{picker_ui: picker_state}} = ready.shell_runtime.state.modal

    directory =
      Enum.find(picker_state.picker.filtered, &match?(%FilesystemCandidate{path: ^nested}, &1.id))

    selected = select_item(picker_state, directory)
    state = replace_picker_state(ready, selected)

    navigated = PickerUI.handle_key(state, 13, 0)
    assert {:picker, %{picker_ui: next}} = navigated.shell_runtime.state.modal
    assert next.source == DirectorySource
    assert next.restore == picker_state.restore

    assert next.picker.query ==
             FilesystemQuery.for_directory(picker_state.context.query.session, nested).text

    assert next.context.query.resolution == {:browse, nested, ""}

    typed = PickerUI.handle_key(navigated, ?i, 0)
    assert picker_state(typed).picker.query == next.picker.query <> "i"

    backed_up = PickerUI.handle_key(navigated, 127, 0)

    assert picker_state(backed_up).context.query.resolution ==
             {:browse, tmp_dir, "folder with space"}
  end

  test "Tab on a folder descends into it and lists its entries without opening anything", %{
    tmp_dir: tmp_dir
  } do
    nested = Path.join(tmp_dir, "nested")
    File.mkdir!(nested)
    inside = Path.join(nested, "inside.txt")
    File.write!(inside, "inside")
    ready = ready_directory_state(directory_query(tmp_dir))
    before = picker_state(ready)

    directory =
      Enum.find(before.picker.filtered, &match?(%FilesystemCandidate{path: ^nested}, &1.id))

    state = replace_picker_state(ready, select_item(before, directory))

    tabbed = PickerUI.handle_key(state, 9, 0)
    descended = picker_state(tabbed)

    assert descended.source == DirectorySource

    assert descended.picker.query ==
             FilesystemQuery.for_directory(before.context.query.session, nested).text

    assert descended.context.query.resolution == {:browse, nested, ""}
    assert descended.acknowledged_query_edit_seq == before.acknowledged_query_edit_seq

    listed = picker_state(complete_current_fetch(tabbed))
    assert contains_path?(listed.picker.filtered, inside)
    assert tabbed.workspace.buffers.list == ready.workspace.buffers.list
  end

  test "Tab on a file completes the query to its path and keeps the picker open", %{
    tmp_dir: tmp_dir
  } do
    alpha = Path.join(tmp_dir, "alpha.txt")
    File.write!(alpha, "alpha")
    File.write!(Path.join(tmp_dir, "beta.txt"), "beta")
    ready = ready_directory_state(directory_query(tmp_dir))
    before = picker_state(ready)
    file = Enum.find(before.picker.filtered, &match?(%FilesystemCandidate{path: ^alpha}, &1.id))
    state = replace_picker_state(ready, select_item(before, file))

    tabbed = PickerUI.handle_key(state, 9, 0)
    completed = picker_state(tabbed)
    expected_text = FilesystemQuery.display_path(before.context.query, alpha)

    assert completed.source == DirectorySource
    assert completed.picker.query == expected_text
    assert completed.context.query.text == expected_text
    assert completed.load_status == :ready
    assert completed.fetch_revision == nil
    assert completed.acknowledged_query_edit_seq == before.acknowledged_query_edit_seq
    assert %Item{id: %FilesystemCandidate{path: ^alpha}} = Picker.selected_item(completed.picker)
    assert tabbed.workspace.buffers.list == ready.workspace.buffers.list

    opened = PickerUI.handle_key(tabbed, 13, 0)
    on_exit(fn -> stop_added_buffers(opened, ready) end)
    assert opened.shell_runtime.state.modal == :none
    assert Minga.Buffer.file_path(opened.workspace.buffers.active) == alpha
  end

  test "native query and semantic activation open the exact Unicode file outside a different project",
       %{
         tmp_dir: tmp_dir
       } do
    project = Path.join(tmp_dir, "project")
    outside = Path.join(tmp_dir, "outside")
    File.mkdir!(project)
    File.mkdir!(outside)
    path = Path.join(outside, "résumé file.txt")
    File.write!(path, "opened through native actions")
    {:ok, root} = Root.directory(project)
    session = FindFileSession.new(project, tmp_dir, WorkspaceSnapshot.activate(root))
    state = project_picker_state(session)
    generation = picker_state(state).query_generation

    query_packet =
      <<@op_gui_action, @gui_action_picker_query_changed, generation::32, 1::32,
        byte_size(path)::16, path::binary>>

    assert {:ok, {:gui_action, query_action}} = Protocol.decode_event(query_packet)
    loading = GuiActionHandler.dispatch(state, query_action)
    ready = complete_current_fetch(loading)
    {:picker, %{picker_ui: picker_state}} = ready.shell_runtime.state.modal
    assert [%Item{id: %FilesystemCandidate{path: ^path}}] = picker_state.picker.filtered

    generation = picker_state.activation_offer.generation
    activation_id = picker_state.activation_offer.items |> hd() |> elem(0)

    activation_packet =
      <<@op_gui_action, @gui_action_picker_item_activate, generation::32, activation_id::32>>

    assert {:ok, {:gui_action, activation_action}} = Protocol.decode_event(activation_packet)
    opened = GuiActionHandler.dispatch(ready, activation_action)
    on_exit(fn -> stop_added_buffers(opened, state) end)

    assert opened.shell_runtime.state.modal == :none
    assert Minga.Buffer.file_path(opened.workspace.buffers.active) == path
  end

  test "a disappeared selected file keeps the query open and reports the exact failure", %{
    tmp_dir: tmp_dir
  } do
    path = Path.join(tmp_dir, "vanishes.txt")
    File.write!(path, "temporary")
    ready = ready_directory_state(FilesystemQuery.parse(session(tmp_dir), path))
    {:picker, %{picker_ui: picker_state}} = ready.shell_runtime.state.modal
    File.rm!(path)

    failed = PickerUI.handle_key(ready, 13, 0)

    assert {:picker, %{picker_ui: after_failure}} = failed.shell_runtime.state.modal
    assert after_failure.picker.query == path
    assert {:error, message} = after_failure.load_status
    assert message =~ "does not exist"
    assert failed.shell_runtime.state.notice.message == message
    assert picker_state.restore == after_failure.restore
  end

  test "a selected entry that changes into a directory is not opened as a file", %{
    tmp_dir: tmp_dir
  } do
    path = Path.join(tmp_dir, "changes-kind.txt")
    File.write!(path, "temporary")
    ready = ready_directory_state(FilesystemQuery.parse(session(tmp_dir), path))
    File.rm!(path)
    File.mkdir!(path)

    failed = PickerUI.handle_key(ready, 13, 0)

    assert {:picker, %{picker_ui: after_failure}} = failed.shell_runtime.state.modal
    assert after_failure.picker.query == path
    assert {:error, message} = after_failure.load_status
    assert message =~ "directory"
    assert failed.workspace.buffers.list == ready.workspace.buffers.list
  end

  test "an unreadable selected file keeps the picker and exact query", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "unreadable.txt")
    File.write!(path, "private")
    ready = ready_directory_state(FilesystemQuery.parse(session(tmp_dir), path))
    File.chmod!(path, 0o000)
    on_exit(fn -> File.chmod(path, 0o600) end)

    failed = PickerUI.handle_key(ready, 13, 0)

    assert {:picker, %{picker_ui: after_failure}} = failed.shell_runtime.state.modal
    assert after_failure.picker.query == path
    assert {:error, message} = after_failure.load_status
    assert message =~ "eacces" or message =~ "readable"
    assert failed.workspace.buffers.list == ready.workspace.buffers.list
  end

  test "a rejected binary file keeps the picker and does not register a buffer", %{
    tmp_dir: tmp_dir
  } do
    path = Path.join(tmp_dir, "binary.dat")
    File.write!(path, <<255, 254, 253>>)
    ready = ready_directory_state(FilesystemQuery.parse(session(tmp_dir), path))

    failed = PickerUI.handle_key(ready, 13, 0)

    assert {:picker, %{picker_ui: after_failure}} = failed.shell_runtime.state.modal
    assert after_failure.picker.query == path
    assert {:error, message} = after_failure.load_status
    assert message =~ "binary_file"
    assert Minga.Buffer.pid_for_path(path) == :not_found
  end

  test "target-first filesystem opens deduplicate a later symlink without project side effects",
       %{
         tmp_dir: tmp_dir
       } do
    assert_filesystem_symlink_dedup(tmp_dir, :target_first)
  end

  test "alias-first filesystem opens canonicalize before duplicate lookup without project side effects",
       %{
         tmp_dir: tmp_dir
       } do
    assert_filesystem_symlink_dedup(tmp_dir, :alias_first)
  end

  test "an oversized exact target uses the production refusal surface without opening file bytes",
       %{
         tmp_dir: tmp_dir
       } do
    options_server =
      start_supervised!(
        {Options, name: :"filesystem_find_opts_#{System.unique_integer([:positive])}"}
      )

    Options.set(options_server, :max_file_size, 8)
    path = Path.join(tmp_dir, "oversized.txt")
    File.write!(path, "these bytes must not enter a file buffer")

    initial = TestHelpers.base_state(content: "initial")
    state = %{initial | interaction: Interaction.new(options_server: options_server)}
    opened = state |> ready_for_file(path, tmp_dir) |> PickerUI.handle_key(13, 0)
    on_exit(fn -> stop_added_buffers(opened, initial) end)

    assert opened.shell_runtime.state.modal == :none
    assert Minga.Buffer.file_path(opened.workspace.buffers.active) == nil
    assert Minga.Buffer.content(opened.workspace.buffers.active) =~ "File too large for Minga V1"
    assert Minga.Buffer.pid_for_path(path) == :not_found
  end

  test "an older directory result cannot replace a newer query even when it completes last", %{
    tmp_dir: tmp_dir
  } do
    first_dir = Path.join(tmp_dir, "first")
    second_dir = Path.join(tmp_dir, "second")
    File.mkdir!(first_dir)
    File.mkdir!(second_dir)
    File.write!(Path.join(first_dir, "old.txt"), "old")
    File.write!(Path.join(second_dir, "new.txt"), "new")
    first_query = FilesystemQuery.for_directory(session(tmp_dir), first_dir)
    {first_loading, first_request} = loading_directory_state(first_query)
    {:ok, first_result} = FetchEffect.run(first_request.effect)

    second_loading =
      PickerUI.replace_query(
        first_loading,
        picker_state(first_loading).query_generation,
        1,
        second_dir <> "/"
      )

    second_ready = complete_current_fetch(second_loading)
    first_outcome = Outcome.completed(first_request, first_result)

    assert {^second_ready, %Outcome{value: {:stale, :picker_closed_or_replaced}}} =
             FetchEffect.apply(second_ready, first_outcome)

    {:picker, %{picker_ui: current}} = second_ready.shell_runtime.state.modal
    assert contains_path?(current.picker.items, Path.join(second_dir, "new.txt"))
    refute contains_path?(current.picker.items, Path.join(first_dir, "old.txt"))
  end

  test "a project result captured before another activation is rejected before publication", %{
    tmp_dir: tmp_dir
  } do
    project = ProjectFixture.start()
    project_a = Path.join(tmp_dir, "project-a")
    project_b = Path.join(tmp_dir, "project-b")
    File.mkdir!(project_a)
    File.mkdir!(project_b)
    File.write!(Path.join(project_a, "a.txt"), "A")
    File.write!(Path.join(project_b, "b.txt"), "B")
    {:ok, root_a} = Root.directory(project_a)
    {:ok, root_b} = Root.directory(project_b)
    snapshot_a = ProjectFixture.activate!(project, root_a)

    session = FindFileSession.new(project_a, tmp_dir, snapshot_a)
    {loading, request} = loading_project_state(session, project)
    {:ok, result} = FetchEffect.run(request.effect)
    snapshot_b = ProjectFixture.activate!(project, root_b)
    outcome = Outcome.completed(request, result)

    assert snapshot_b.activation_id != snapshot_a.activation_id

    assert {^loading, %Outcome{value: {:stale, :picker_closed_or_replaced}}} =
             FetchEffect.apply(loading, outcome)

    assert picker_state(loading).picker.items == []
  end

  test "an installed project candidate is rejected after another workspace activates", %{
    tmp_dir: tmp_dir
  } do
    project = ProjectFixture.start()
    project_a = Path.join(tmp_dir, "project-a")
    project_b = Path.join(tmp_dir, "project-b")
    File.mkdir!(project_a)
    File.mkdir!(project_b)
    path_a = Path.join(project_a, "a.txt")
    File.write!(path_a, "A")
    File.write!(Path.join(project_b, "b.txt"), "B")
    {:ok, root_a} = Root.directory(project_a)
    {:ok, root_b} = Root.directory(project_b)
    snapshot_a = ProjectFixture.activate!(project, root_a)

    session = FindFileSession.new(project_a, tmp_dir, snapshot_a)
    {loading, request} = loading_project_state(session, project)
    {:ok, result} = FetchEffect.run(request.effect)
    {ready, _outcome} = FetchEffect.apply(loading, Outcome.completed(request, result))

    assert [%Item{id: %MingaEditor.UI.Picker.ProjectFileCandidate{activation_id: activation_id}}] =
             picker_state(ready).picker.items

    assert activation_id == snapshot_a.activation_id
    _snapshot_b = ProjectFixture.activate!(project, root_b)
    rejected = PickerUI.handle_key(ready, 13, 0)

    assert {:picker, %{picker_ui: rejected_picker}} = rejected.shell_runtime.state.modal
    assert rejected_picker.picker.query == ""
    assert rejected.shell_runtime.state.notice.message =~ "Project changed"
    assert rejected.workspace.buffers.list == ready.workspace.buffers.list
    assert Minga.Buffer.pid_for_path(path_a) == :not_found
  end

  test "projectless workflow starts at captured cwd even when the file tree was never opened" do
    cwd = File.cwd!()

    initial =
      TestHelpers.base_state(content: "initial") |> ProjectFixture.attach(ProjectFixture.start())

    state = FindFileWorkflow.open(initial)
    assert {:picker, %{picker_ui: picker_state}} = state.shell_runtime.state.modal
    assert picker_state.source == DirectorySource
    assert picker_state.context.query.resolution == {:browse, cwd, ""}

    expected_session = FindFileSession.new(cwd, Path.expand("~"), nil)

    assert picker_state.picker.query == FilesystemQuery.for_directory(expected_session, cwd).text
  end

  test "general and project-specific finders keep distinct project source contexts", %{
    tmp_dir: tmp_dir
  } do
    fixture = ProjectFixture.start()
    project = Path.join(tmp_dir, "project")
    File.mkdir!(project)
    {:ok, root} = Root.directory(project)
    %WorkspaceSnapshot{activation_id: activation_id} = ProjectFixture.activate!(fixture, root)

    general =
      TestHelpers.base_state(content: "general")
      |> ProjectFixture.attach(fixture)
      |> FindFileWorkflow.open()

    assert picker_state(general).source == FileSource

    assert %FindFileSession{project_root: ^root, project_activation_id: ^activation_id} =
             picker_state(general).context.find_file_session

    project_only =
      TestHelpers.base_state(content: "project")
      |> ProjectFixture.attach(fixture)
      |> ProjectCommands.execute(:project_find_file)

    assert picker_state(project_only).source == FileSource
    assert picker_state(project_only).context == nil
  end

  describe "Find file in project from a conversation" do
    test "a semantic choice from a whole-window conversation opens the file beside it; SPC a v returns to B, not A",
         %{tmp_dir: dir} do
      api = project_file!(dir, "apps/api/config/settings.txt", "identical")
      web = project_file!(dir, "apps/web/config/settings.txt", "identical")
      home = project_home(dir)
      assert %Window{id: home_pane, content: {:empty, :semantic}} = active_window(home)

      {first, b, draft_b} = add_source_conversation(home, "Draft for B")
      {newest, a, draft_a} = add_source_conversation(first, "Draft for A", "source-a")
      second = AgentCommands.open_session(newest, b)
      assert {chat, _window} = Windows.find_conversation(second.workspace.windows, b)
      assert WindowTree.leaves(second.workspace.windows.tree) == [chat]
      :ok = Events.subscribe(:buffer_opened, second.extension_surfaces.events_registry)

      selected =
        second |> open_project_picker() |> click_project_file("apps/web/config/settings.txt")

      buffer = selected.workspace.buffers.active
      on_exit(fn -> stop_added_buffers(selected, home) end)

      # The file opens in the home's own window, which the conversation gave back on its left.
      assert %Window{id: ^home_pane, content: {:buffer, ^buffer}} = active_window(selected)
      source = home_pane
      assert WindowTree.leaves(selected.workspace.windows.tree) == [source, chat]
      assert Buffer.file_path(buffer) == web

      assert_received {:minga_event, :buffer_opened,
                       %Events.BufferEvent{buffer: ^buffer, path: ^web}}

      refute_received {:minga_event, :buffer_opened, %Events.BufferEvent{path: ^web}}

      assert :ok = Buffer.insert_text(buffer, "web ")
      assert :ok = Buffer.save(buffer)
      assert File.read!(api) == "identical"
      assert File.read!(web) == "web identical"

      returned = keys(selected, " av")
      assert Conversations.focused_id(returned) == b
      assert returned.workspace.agent_ui.panel.prompt_buffer == draft_b
      assert Buffer.content(draft_b) == "Draft for B"
      assert Buffer.content(draft_a) == "Draft for A"
      assert {:ok, %{ui: %{panel: %{prompt_buffer: ^draft_a}}}} = Conversations.fetch(returned, a)

      assert %Window{id: ^source, content: {:buffer, ^buffer}} =
               returned |> keys("\e\eq") |> active_window()
    end

    test "Enter focuses the existing dirty source pane without replacing its sibling",
         %{tmp_dir: dir} do
      web = project_file!(dir, "web/settings.txt", "web on disk")
      api = project_file!(dir, "api/settings.txt", "api on disk")
      dirty = start_supervised!({BufferProcess, file_path: web}, id: :web)
      sibling = start_supervised!({BufferProcess, file_path: api}, id: :api)
      assert :ok = Buffer.insert_text(dirty, "unsaved ")

      assert :ok = Buffer.move_to(dirty, {0, 2})
      manual = dir |> project_home() |> manual_split(sibling, dirty)
      {second, b, draft_b} = add_source_conversation(manual, "Keep the work")

      selected =
        second
        |> open_project_picker()
        |> select_project_file("web/settings.txt")
        |> keys("\r")

      assert %Window{id: 2, content: {:buffer, ^dirty}} = active_window(selected)
      assert Buffer.content(dirty) == "unsaved web on disk"
      assert Buffer.dirty?(dirty)
      assert File.read!(web) == "web on disk"
      assert Buffer.cursor(dirty) == {0, 2}
      assert %Window{content: {:buffer, ^sibling}} = selected.workspace.windows.map[1]
      assert Windows.find_conversation(selected.workspace.windows, b)
      assert Buffer.content(sibling) == "api on disk"

      returned = keys(selected, " av")
      assert Conversations.focused_id(returned) == b
      assert returned.workspace.agent_ui.panel.prompt_buffer == draft_b
      assert Buffer.content(draft_b) == "Keep the work"
    end

    test "an already-open file row cannot leave the conversation after becoming a directory",
         %{tmp_dir: dir} do
      path = project_file!(dir, "replace.txt", "kept in memory")
      buffer = start_supervised!({BufferProcess, file_path: path})
      assert :ok = Buffer.insert_text(buffer, "dirty ")
      state = dir |> project_home() |> BufferRegistry.retain_open_file(buffer)
      {conversation, b, draft} = add_source_conversation(state, "Hold this draft")
      ready = conversation |> open_project_picker() |> select_project_file("replace.txt")
      history = Project.recent_files(ready.interaction.project_server)
      File.rm!(path)
      File.mkdir!(path)

      refused = keys(ready, "\r")
      assert Conversations.focused_id(refused) == b
      assert refused.workspace.agent_ui.panel.prompt_buffer == draft
      assert NoticeWorkflow.message(refused) == "Could not open replace.txt"
      assert Buffer.content(buffer) == "dirty kept in memory"
      assert Project.recent_files(ready.interaction.project_server) == history
    end

    for change <- [:close, :retarget] do
      test "a #{change} between finding a pane and committing the focus keeps the conversation",
           %{tmp_dir: dir} do
        target_path = project_file!(dir, "target.txt", "target")
        sibling_path = project_file!(dir, "sibling.txt", "sibling")
        target = start_supervised!({BufferProcess, file_path: target_path}, id: :target)
        sibling = start_supervised!({BufferProcess, file_path: sibling_path}, id: :sibling)
        assert :ok = Buffer.insert_text(target, "dirty ")
        manual = dir |> project_home() |> manual_split(sibling, target)
        {conversation, b, draft} = add_source_conversation(manual, "Stay here")
        ready = conversation |> open_project_picker() |> select_project_file("target.txt")
        history = Project.recent_files(ready.interaction.project_server)

        refused =
          confirm_during_final_project_check(ready, target, target_path, fn ->
            change_target(unquote(change), target, dir)
          end)

        assert Conversations.focused_id(refused) == b
        assert refused.workspace.agent_ui.panel.prompt_buffer == draft
        assert NoticeWorkflow.message(refused) == "Could not open target.txt"
        assert Project.recent_files(ready.interaction.project_server) == history
      end
    end

    test "a project activation during exact validation cannot focus the pane or move its cursor",
         %{tmp_dir: dir} do
      path = project_file!(dir, "target.txt", "target")
      sibling_path = project_file!(dir, "sibling.txt", "sibling")
      other_dir = Path.join(dir, "other")
      File.mkdir!(other_dir)
      {:ok, other} = Root.directory(other_dir)
      target = start_supervised!({BufferProcess, file_path: path}, id: :target)
      sibling = start_supervised!({BufferProcess, file_path: sibling_path}, id: :sibling)
      assert :ok = Buffer.move_to(target, {0, 3})
      manual = dir |> project_home() |> manual_split(sibling, target)
      {conversation, b, draft} = add_source_conversation(manual, "Do not leave")
      ready = conversation |> open_project_picker() |> select_project_file("target.txt")
      history = Project.recent_files(ready.interaction.project_server)
      ref = pause_buffer_call(target, {:validate_local_file_navigation, path})

      task = Task.async(fn -> keys(ready, "\r") end)
      assert_receive {:before_focus_commit, ^ref}
      assert {:ok, _snapshot} = Project.activate(ready.interaction.project_server, other)
      send(target, {:resume_focus, ref})
      refused = Task.await(task, wait_timeout())

      assert Conversations.focused_id(refused) == b
      assert refused.workspace.agent_ui.panel.prompt_buffer == draft
      assert NoticeWorkflow.message(refused) =~ "Project changed"
      assert Buffer.cursor(target) == {0, 3}
      assert Project.recent_files(ready.interaction.project_server) == history
    end

    for change <- [:delete, :retarget_symlink, :retarget_buffer_and_symlink] do
      test "a #{change} while the final project snapshot waits refuses the exact file",
           %{tmp_dir: dir} do
        path = project_file!(dir, "target.txt", "target")
        sibling_path = project_file!(dir, "sibling.txt", "sibling")
        {backing_path, change_on_disk} = backing_path_fixture(unquote(change), dir, path)
        target = start_supervised!({BufferProcess, file_path: backing_path}, id: :target)
        sibling = start_supervised!({BufferProcess, file_path: sibling_path}, id: :sibling)
        assert :ok = Buffer.insert_text(target, "dirty ")
        assert :ok = Buffer.move_to(target, {0, 3})
        manual = dir |> project_home() |> manual_split(sibling, target)
        {conversation, b, draft} = add_source_conversation(manual, "Stay here")
        ready = conversation |> open_project_picker() |> select_project_file("target.txt")
        history = Project.recent_files(ready.interaction.project_server)
        events = ready.extension_surfaces.events_registry
        :ok = Events.subscribe(:buffer_opened, events)

        refused =
          confirm_during_final_project_check(ready, target, path, fn ->
            assert :ok = change_on_disk.(target)
          end)

        assert Conversations.focused_id(refused) == b
        assert refused.workspace.agent_ui.panel.prompt_buffer == draft
        assert Buffer.content(draft) == "Stay here"
        assert NoticeWorkflow.message(refused) == "Could not open target.txt"
        assert Buffer.cursor(target) == {0, 3}
        assert Buffer.content(target) == "dirty target"
        assert Project.recent_files(ready.interaction.project_server) == history
        refute_received {:minga_event, :buffer_opened, %Events.BufferEvent{path: ^path}}
      end
    end

    for disposition <- [:clean, :dirty] do
      test "a fresh #{disposition} buffer is not announced before the final project admission",
           %{tmp_dir: dir} do
        path = project_file!(dir, "target.txt", "target")
        other_dir = Path.join(dir, "other")
        File.mkdir!(other_dir)
        {:ok, other} = Root.directory(other_dir)

        {conversation, b, draft} =
          dir |> project_home() |> add_source_conversation("Do not leave")

        ready = open_project_picker(conversation)
        history = Project.recent_files(ready.interaction.project_server)
        events = ready.extension_surfaces.events_registry
        :ok = Events.subscribe(:buffer_opened, events)
        :ok = Events.subscribe(:buffer_closed, events)

        {proxy, ref} =
          proxy_project_snapshot(ready.interaction.project_server, fn ->
            Buffer.pid_for_path(path)
          end)

        state = %{ready | interaction: %{ready.interaction | project_server: proxy}}
        task = Task.async(fn -> keys(state, "\r") end)
        assert_receive {:staged_file, ^ref, buffer}
        monitor = Process.monitor(buffer)
        refute_received {:minga_event, :buffer_opened, %Events.BufferEvent{path: ^path}}

        prepare_rejected_file(unquote(disposition), buffer)
        assert {:ok, _snapshot} = Project.activate(ready.interaction.project_server, other)
        send(proxy, {:resume_focus, ref})
        refused = Task.await(task, wait_timeout())

        assert Conversations.focused_id(refused) == b
        assert refused.workspace.agent_ui.panel.prompt_buffer == draft
        assert NoticeWorkflow.message(refused) =~ "Project changed"
        assert Project.recent_files(ready.interaction.project_server) == history
        assert_rejected_file(unquote(disposition), refused, buffer, path, monitor)
        refute_received {:minga_event, :buffer_opened, %Events.BufferEvent{path: ^path}}
        refute_received {:minga_event, :buffer_closed, %Events.BufferClosedEvent{path: ^path}}
      end
    end

    test "preview, cancel, stale choice, missing file, and failed read keep the conversation and draft",
         %{tmp_dir: dir} do
      path = project_file!(dir, "will-vanish.txt", "temporary")
      _binary = project_file!(dir, "binary.dat", <<255, 254, 253>>)

      {conversation, b, draft} =
        dir |> project_home() |> add_source_conversation("Do not lose this")

      ready = open_project_picker(conversation)

      preview = Router.dispatch(ready, ?j, 2)
      assert picker_state(preview).picker.selected != picker_state(ready).picker.selected
      assert Conversations.focused_id(preview) == b
      assert preview.workspace.windows == conversation.workspace.windows
      assert preview.workspace.buffers == conversation.workspace.buffers
      canceled = keys(preview, "\e")
      assert canceled.shell_runtime.state.modal == :none
      assert Conversations.focused_id(canceled) == b

      binary = ready |> select_project_file("binary.dat") |> keys("\r")
      assert NoticeWorkflow.message(binary) == "Could not open binary.dat"
      assert Conversations.focused_id(binary) == b
      assert binary.workspace.buffers == conversation.workspace.buffers

      File.rm!(path)
      missing = ready |> select_project_file("will-vanish.txt") |> keys("\r")
      assert NoticeWorkflow.message(missing) == "Could not open will-vanish.txt"
      assert Conversations.focused_id(missing) == b
      assert missing.workspace.buffers == conversation.workspace.buffers

      other = Path.join(dir, "other-project")
      File.mkdir!(other)
      {:ok, other_root} = Root.directory(other)
      ProjectFixture.activate!(%{project_server: ready.interaction.project_server}, other_root)
      stale = ready |> select_project_file("will-vanish.txt") |> keys("\r")
      assert NoticeWorkflow.message(stale) =~ "Project changed"
      assert Conversations.focused_id(stale) == b
      assert stale.workspace.agent_ui.panel.prompt_buffer == draft
      assert Buffer.content(draft) == "Do not lose this"
    end

    test "project finder cannot refresh onto another project or create from a zero-result query",
         %{tmp_dir: dir} do
      old = Path.join(dir, "original")
      _path = project_file!(old, "old.txt", "old")
      new = Path.join(dir, "new")
      _path = project_file!(new, "new.txt", "new")
      {conversation, b, draft} = old |> project_home() |> add_retained_conversation("Keep this")
      ready = open_project_picker(conversation)
      generation = picker_state(ready).query_generation
      empty = PickerUI.replace_query(ready, generation, 1, "new-file.txt")
      assert picker_state(empty).picker.filtered == []
      canceled = keys(empty, "\r")
      assert Conversations.focused_id(canceled) == b
      refute File.exists?(Path.join(old, "new-file.txt"))

      {:ok, other_root} = Root.directory(new)
      ProjectFixture.activate!(%{project_server: ready.interaction.project_server}, other_root)
      refreshed = PickerUI.refresh_items(ready)
      {refused, _outcome} = apply_project_fetch(refreshed)

      assert {:error, "Directory workspace is no longer active"} =
               picker_state(refused).load_status

      refute Enum.any?(picker_state(refused).picker.filtered, fn item ->
               match?(%ProjectFileCandidate{path: "new.txt"}, item.id)
             end)

      {wrong_root, _outcome} = conversation |> keys(" pf") |> apply_project_fetch()

      assert {:error, "Directory workspace is no longer active"} =
               picker_state(wrong_root).load_status

      assert Conversations.focused_id(wrong_root) == b
      assert Buffer.content(draft) == "Keep this"
      refute File.exists?(Path.join(new, "new-file.txt"))
    end

    test "a local selection opens disk content despite a remote path collision",
         %{tmp_dir: dir} do
      path = project_file!(dir, "shared.txt", "local bytes")
      {state, b, _draft} = dir |> project_home() |> add_source_conversation("Keep my draft")

      remote =
        start_supervised!({BufferProcess, file_path: path, storage: {:remote, node(), path}})

      assert :ok = Buffer.insert_text(remote, "remote ")
      assert Buffer.pid_for_path(path) == :not_found
      assert Buffer.pid_for_file(path) == :not_found

      conversation = BufferRegistry.retain_open_file(state, remote)

      opened =
        conversation |> open_project_picker() |> select_project_file("shared.txt") |> keys("\r")

      local = opened.workspace.buffers.active
      on_exit(fn -> stop_added_buffers(opened, conversation) end)
      assert local != remote
      assert Buffer.storage(local) == :local
      assert Buffer.file_path(local) == path
      assert Buffer.content(local) == "local bytes"
      assert %Window{content: {:buffer, ^local}} = active_window(opened)
      assert Buffer.content(remote) == "remote local bytes"

      assert :ok = Buffer.insert_text(local, "dirty ")
      events = opened.extension_surfaces.events_registry
      assert {:ok, ^local, :existing} = Buffer.acquire_file(path, events, [])
      assert {:ok, ^local} = Buffer.pid_for_file(path)

      {:ok, fresh_view} = ProjectView.direct(Path.dirname(path))
      assert {:ok, "dirty local bytes"} = ProjectView.read_file(fresh_view, "shared.txt")

      assert :ok = GenServer.stop(remote)
      assert {:ok, ^local, :existing} = Buffer.acquire_file(path, events, [])
      assert Buffer.content(local) == "dirty local bytes"

      returned = keys(opened, " av")
      assert Conversations.focused_id(returned) == b
      reopened = returned |> keys("\e\e") |> open_project_picker() |> keys("\r")
      assert reopened.workspace.buffers.active == local
    end

    test "saving a remote namesake cannot make ordinary local open show the remote buffer", %{
      tmp_dir: dir
    } do
      path = project_file!(dir, "shared.txt", "local bytes")
      home = project_home(dir, effects?: false)
      events = home.extension_surfaces.events_registry
      :ok = Events.subscribe(:buffer_saved, events)

      remote =
        start_supervised!({
          BufferProcess,
          file_path: path, storage: {:remote, node(), path}, events_registry: events
        })

      state = BufferRegistry.add_buffer(home, remote)

      assert :ok = Buffer.insert_text(remote, "saved ")
      assert :ok = Buffer.save(remote)
      assert_receive {:minga_event, :buffer_saved, %Events.BufferEvent{buffer: ^remote}} = saved
      {state, _effects} = FileEventHandler.handle(state, saved)

      assert %Window{content: {:buffer, ^remote}} = active_window(state)

      assert :ok = Buffer.insert_text(remote, "unsaved ")
      assert {:ok, opened} = BufferRegistry.open_file_by_path_result(state, path)
      on_exit(fn -> stop_added_buffers(opened, state) end)
      local = opened.workspace.buffers.active
      assert local != remote

      assert %{content: {:buffer, ^local}} =
               opened.workspace.windows.map[opened.workspace.windows.active]

      assert Buffer.storage(local) == :local
      assert Buffer.content(local) == "saved local bytes"
      assert Buffer.dirty?(remote)
    end

    test "a removed named conversation is unavailable without opening A",
         %{tmp_dir: dir} do
      _path = project_file!(dir, "return.txt", "file content")
      home = project_home(dir)
      {first, a, draft_a} = add_source_conversation(home, "Leave A alone", "source-a")
      {second, b, _draft_b} = add_source_conversation(first, "This destination will change")
      opened = second |> open_project_picker() |> keys("\r")
      on_exit(fn -> stop_added_buffers(opened, home) end)
      %Window{id: source, content: {:buffer, buffer}} = active_window(opened)
      refused = opened |> Conversations.close(b) |> AgentCommands.open_session(b)
      refused = finish_conversation_restore(refused)

      assert %Window{id: ^source, content: {:buffer, ^buffer}} = active_window(refused)
      assert NoticeWorkflow.message(refused) == "That conversation is unavailable"
      refute Windows.find_conversation(refused.workspace.windows, a)
      assert Buffer.content(draft_a) == "Leave A alone"
    end

    test "a managed restart while source has focus retains the exact return and draft",
         %{tmp_dir: dir} do
      _path = project_file!(dir, "return.txt", "file content")
      home = project_home(dir)
      {first, a, draft_a} = add_source_conversation(home, "Draft for A", "source-a")
      store = Path.join(dir, "records")
      id = "restart-return"

      session =
        start_conversation_session(session_id: id, persist?: true, session_store_dir: store)

      {conversation, ^id, draft} = add_conversation(first, "Draft through restart", session)
      file = conversation |> open_project_picker() |> keys("\r")
      on_exit(fn -> stop_added_buffers(file, home) end)
      %Window{id: source, content: {:buffer, buffer}} = active_window(file)

      assert :ok =
               SessionStore.save(
                 %{
                   id: id,
                   timestamp: DateTime.to_iso8601(DateTime.utc_now()),
                   model_name: "test:loaded",
                   usage: Session.usage(session),
                   messages: [],
                   continuation: Continuation.new()
                 },
                 store
               )

      manager = start_conversation_manager()
      assert :ok = GenServer.stop(session)

      assert {:ok, ^id, restarted} =
               SessionManager.start_session(manager,
                 session_id: id,
                 provider: Minga.Test.SessionMockProvider,
                 persist?: true,
                 session_store_dir: store,
                 hooks_enabled?: false
               )

      assert :ok = Session.load_session(restarted, id)
      file = put_in(file.agent_connection.session_manager, manager)

      event = %SessionManager.SessionRestartedEvent{
        session_id: id,
        old_pid: session,
        new_pid: restarted,
        reason: :killed
      }

      assert {:noreply, replaced} =
               MingaEditor.handle_info({:minga_event, :agent_session_restarted, event}, file)

      assert %Window{id: ^source, content: {:buffer, ^buffer}} = active_window(replaced)
      returned = keys(replaced, " av")
      assert Conversations.focused_id(returned) == id
      assert Conversations.session(returned) == restarted
      assert returned.workspace.agent_ui.panel.prompt_buffer == draft
      assert Buffer.content(draft) == "Draft through restart"
      assert Session.messages(restarted) == []
      assert {:ok, %{ui: %{panel: %{prompt_buffer: ^draft_a}}}} = Conversations.fetch(returned, a)
      assert Buffer.content(draft_a) == "Draft for A"
    end

    test "a saved-draft hydration while the file is in front keeps the exact return",
         %{tmp_dir: dir} do
      _path = project_file!(dir, "return.txt", "file content")
      home = project_home(dir)
      store = Path.join(dir, "records")
      session = start_conversation_session(persist?: true, session_store_dir: store)
      id = Session.session_id(session)
      {conversation, ^id, empty_prompt} = add_conversation(home, "", session)
      messages = Session.messages(session)

      draft = %DraftSnapshot{
        text: "Hydrated draft",
        cursor: {0, 4},
        paste_blocks: [],
        attachments: []
      }

      assert {:ok, 1} = SessionStore.save_presentation(id, 0, draft, store)
      %{connection: connection} = Session.editor_snapshot(session)
      monitor = Process.monitor(empty_prompt)

      focused =
        TraditionalWorkflow.install_agent_ui(
          conversation,
          UIState.project_connection(conversation.workspace.agent_ui, connection)
        )

      file = focused |> open_project_picker() |> keys("\r")
      on_exit(fn -> stop_added_buffers(file, home) end)
      %Window{id: source, content: {:buffer, buffer}} = active_window(file)

      assert_receive {:composer_draft_result, ^session, ^id, {^id, _ref}, {:ok, 1, ^draft}} =
                       result

      assert {:noreply, hydrated} = MingaEditor.handle_info(result, file)
      assert_receive {:DOWN, ^monitor, :process, ^empty_prompt, :normal}
      assert %Window{id: ^source, content: {:buffer, ^buffer}} = active_window(hydrated)

      back = keys(hydrated, " av")
      assert Conversations.focused_id(back) == id
      assert Conversations.session(back) == session
      prompt = back.workspace.agent_ui.panel.prompt_buffer
      on_exit(fn -> if Process.alive?(prompt), do: GenServer.stop(prompt) end)
      assert Buffer.content(prompt) == "Hydrated draft"
      assert Buffer.cursor(prompt) == {0, 4}
      assert Session.messages(session) == messages
    end

    test "return reveals the same remote record after reconnect and drains its queued replay",
         %{tmp_dir: dir} do
      _path = project_file!(dir, "return.txt", "file content")
      home = project_home(dir)
      record = "remote-return"

      fixture = MingaAgent.Test.ModelSelectionFixture

      session =
        SessionCase.start_test_session(
          provider: MingaAgent.Providers.Native,
          session_id: record,
          hooks_enabled?: false,
          provider_opts: [
            model: fixture.model_intent(),
            model_resolver_opts: fixture.resolver_opts(),
            credential_opts: [env: %{"OPENAI_API_KEY" => "fixture-openai-key"}],
            project_root: dir,
            tools: [],
            mcp_enabled?: false
          ]
        )

      {conversation, ^record, draft} = add_conversation(home, "Remote draft", session)
      opened = conversation |> open_project_picker() |> keys("\r")
      on_exit(fn -> stop_added_buffers(opened, home) end)
      %Window{id: source, content: {:buffer, buffer}} = active_window(opened)

      remote = RemoteSession.new("home", record, :disconnected, 41)

      disconnected =
        Conversations.update(opened, record, &Conversation.set_remote_session(&1, remote))

      assert :ok = Session.add_system_message(session, "Remote work available after reconnect")
      event = %{EventRecord.new(record, :message_changed, %{}) | id: 42}

      receipt = %{
        transcript: Session.editor_transcript(session, :snapshot),
        snapshot: Session.editor_snapshot(session),
        events: [event],
        latest_event_id: 42
      }

      attached =
        record
        |> Conversation.new(UIState.new())
        |> Conversation.attach(session)
        |> Conversation.set_remote_session(RemoteSession.new("home", record, :connected, 41))

      attachment = {attached, receipt}
      registered = ConversationRestore.register(disconnected, attachment)
      assert %Window{id: ^source, content: {:buffer, ^buffer}} = active_window(registered)

      assert {:ok, %{pending_catchup_events: [^event], remote_session: %{last_seen_event_id: 41}}} =
               Conversations.fetch(registered, record)

      connected = %{
        registered
        | remote: Remote.put_server_status(registered.remote, "home", :connected)
      }

      back = keys(connected, " av")
      assert Conversations.focused_id(back) == record

      # Complete the actual refresh request at the transport boundary. The remote broker
      # is not part of this fixture; the attached Session provides the replay payload.
      key = {record, "home"}
      scheduler = back.effect_scheduler

      assert_receive {:effect_result, ^scheduler,
                      %Outcome{
                        request:
                          %{effect: %ConversationRestore{key: ^key, last_seen: 41}} = request
                      } = transport_result}

      assert {:ok, driver} = Attachment.start(self(), record, session)
      assert :ok = Attachment.bind(driver, session, nil)

      assert {:ok, remote} =
               Remote.stage_attach(
                 back.remote,
                 {request.resource, request.id},
                 {"home", record, session, driver}
               )

      result =
        Outcome.completed(request, {Conversation.set_remote_driver(attached, driver), receipt})

      assert :ok = EffectScheduler.claim(scheduler, transport_result)
      {back, _outcome} = ConversationRestore.apply(%{back | remote: remote}, result)
      assert :ok = EffectScheduler.finalize(scheduler, transport_result)
      back = Minga.Test.TranscriptSyncDriver.settle(back)

      assert Conversations.focused_id(back) == record
      assert Conversations.session(back) == session
      assert back.workspace.agent_ui.panel.prompt_buffer == draft
      assert Buffer.content(draft) == "Remote draft"

      assert {:ok, %{pending_catchup_events: [], remote_session: remote}} =
               Conversations.fetch(back, record)

      assert %RemoteSession{server_name: "home", session_id: ^record, last_seen_event_id: 42} =
               remote

      messages = Minga.Test.TranscriptFixture.messages(back.workspace.agent_ui.panel.transcript)
      assert {:system, "Remote work available after reconnect", :info} in messages
    end
  end

  describe "any file opened from a conversation" do
    test "absolute opens and picker confirmations reach the exact file; SPC a v returns to B",
         %{tmp_dir: dir} do
      api = project_file!(dir, "apps/api/config/settings.txt", "identical")
      web = project_file!(dir, "apps/web/config/settings.txt", "identical")
      home = project_home(dir, effects?: false)
      {first, a, draft_a} = add_source_conversation(home, "Draft for A", "source-a")
      {second, b, draft_b} = add_source_conversation(first, "Draft for B")

      assert {:ok, opened} = BufferRegistry.open_file_by_path_result(second, web)
      buffer = opened.workspace.buffers.active
      on_exit(fn -> stop_added_buffers(opened, home) end)

      assert Buffer.file_path(buffer) == web

      assert %Window{content: {:buffer, ^buffer}} =
               SessionState.active_window_struct(opened.workspace)

      assert :ok = Buffer.insert_text(buffer, "web ")
      assert :ok = Buffer.save(buffer)
      assert File.read!(api) == "identical"
      assert File.read!(web) == "web identical"

      returned = keys(opened, " av")
      assert Conversations.focused_id(returned) == b
      assert returned.workspace.agent_ui.panel.prompt_buffer == draft_b
      assert Buffer.content(draft_b) == "Draft for B"
      assert Buffer.content(draft_a) == "Draft for A"
      assert {:ok, %{ui: %{panel: %{prompt_buffer: ^draft_a}}}} = Conversations.fetch(returned, a)

      picked = returned |> keys("\e\e") |> ready_for_file(api, dir) |> keys("\r")
      assert %Window{content: {:buffer, other}} = active_window(picked)
      on_exit(fn -> stop_added_buffers(picked, opened) end)
      assert Buffer.file_path(other) == api
      assert Buffer.content(other) == "identical"
      assert picked |> keys(" av") |> Conversations.focused_id() == b
    end

    test "a path open focuses the dirty file's existing split and keeps its sibling",
         %{tmp_dir: dir} do
      web = project_file!(dir, "web/settings.txt", "web on disk")
      api = project_file!(dir, "api/settings.txt", "api on disk")
      dirty = start_supervised!({BufferProcess, file_path: web}, id: :web)
      sibling = start_supervised!({BufferProcess, file_path: api}, id: :api)
      assert :ok = Buffer.insert_text(dirty, "unsaved ")

      manual = dir |> project_home(effects?: false) |> manual_split(sibling, dirty)
      {second, b, draft_b} = add_retained_conversation(manual, "Keep the work")

      assert {:ok, opened, ^dirty, _status} = BufferRegistry.open_or_activate_path(second, web)

      assert %Window{id: 2, content: {:buffer, ^dirty}} = active_window(opened)
      assert %Window{content: {:buffer, ^sibling}} = opened.workspace.windows.map[1]
      assert Windows.find_conversation(opened.workspace.windows, b)
      assert Buffer.content(dirty) == "unsaved web on disk"
      assert Buffer.dirty?(dirty)
      assert File.read!(web) == "web on disk"

      returned = keys(opened, " av")
      assert Conversations.focused_id(returned) == b
      assert Buffer.content(draft_b) == "Keep the work"
    end

    test "a remote namesake held by the conversation is not reused for a local path open",
         %{tmp_dir: dir} do
      path = project_file!(dir, "shared.txt", "local bytes")

      {state, b, _draft} =
        dir |> project_home(effects?: false) |> add_retained_conversation("Keep my draft")

      remote =
        start_supervised!({BufferProcess, file_path: path, storage: {:remote, node(), path}})

      conversation = BufferRegistry.retain_open_file(state, remote)

      assert {:ok, opened, local, _status} =
               BufferRegistry.open_or_activate_path(conversation, path)

      on_exit(fn -> stop_added_buffers(opened, conversation) end)

      assert local != remote
      assert Buffer.storage(local) == :local
      assert Buffer.content(local) == "local bytes"
      assert %Window{content: {:buffer, ^local}} = active_window(opened)
      assert opened |> keys(" av") |> Conversations.focused_id() == b
    end

    test "confirming a file in the buffer picker from a conversation opens it in the ordinary editor",
         %{tmp_dir: dir} do
      path = project_file!(dir, "picked.txt", "picked")
      file = start_supervised!({BufferProcess, file_path: path}, id: :picked)

      {state, b, draft} =
        dir |> project_home(effects?: false) |> add_retained_conversation("Picker draft")

      conversation = BufferRegistry.retain_open_file(state, file)

      opened =
        MingaEditor.UI.Picker.BufferSource.on_select(
          %Item{id: {:buffer, file}, label: "picked.txt"},
          conversation
        )

      assert %Window{content: {:buffer, ^file}} = active_window(opened)

      returned = keys(opened, " av")
      assert Conversations.focused_id(returned) == b
      assert Buffer.content(draft) == "Picker draft"
    end

    test "Find a File from a conversation without an active directory browses the filesystem and opens beside it",
         %{tmp_dir: dir} do
      browse_dir = Path.join(dir, "browse")
      note_path = project_file!(browse_dir, "note.txt", "from filesystem")

      tasks = start_supervised!(Task.Supervisor)
      scheduler = start_supervised!({EffectScheduler, task_supervisor: tasks})
      :ok = EffectScheduler.attach(scheduler, self())

      empty =
        TestHelpers.gui_state(effect_scheduler: scheduler, port_manager: nil)
        |> ProjectFixture.attach(ProjectFixture.start())
        |> EditorState.enter_empty_state()

      {conversation, b, draft} = add_retained_conversation(empty, "Keep my chat draft")

      loading = open_directory_picker(conversation, browse_dir)
      assert picker_state(loading).source == DirectorySource

      ready = complete_directory_fetch(loading, scheduler)

      note_item =
        Enum.find(picker_state(ready).picker.filtered, &(&1.search_text == "note.txt"))

      assert note_item != nil

      selected =
        ready
        |> picker_state()
        |> select_item(note_item)
        |> then(&replace_picker_state(ready, &1))

      opened = keys(selected, "\r")
      on_exit(fn -> stop_added_buffers(opened, empty) end)

      buffer = opened.workspace.buffers.active
      assert Buffer.file_path(buffer) == note_path
      assert Buffer.content(buffer) == "from filesystem"
      assert %Window{content: {:buffer, ^buffer}} = active_window(opened)

      returned = keys(opened, " av")
      assert Conversations.focused_id(returned) == b
      assert returned.workspace.agent_ui.panel.prompt_buffer == draft
      assert Buffer.content(draft) == "Keep my chat draft"
    end

    test "closing or toggling away from the originating conversation while DirectorySource is open rejects file confirmation",
         %{tmp_dir: dir} do
      subdir = Path.join(dir, "nested")
      File.mkdir_p!(subdir)
      existing_path = project_file!(dir, "existing.txt", "keep existing pane")
      target_path = project_file!(subdir, "target.txt", "should not open")

      tasks = start_supervised!(Task.Supervisor)
      scheduler = start_supervised!({EffectScheduler, task_supervisor: tasks})
      :ok = EffectScheduler.attach(scheduler, self())

      base0 =
        TestHelpers.gui_state(effect_scheduler: scheduler, port_manager: nil)
        |> ProjectFixture.attach(ProjectFixture.start())

      assert {:ok, base, existing_buffer, _status} =
               BufferRegistry.open_or_activate_path(base0, existing_path)

      on_exit(fn -> stop_added_buffers(base, base0) end)

      {conversation, b, _draft} = add_retained_conversation(base, "Chat before toggle")

      loading = open_directory_at(conversation, dir)
      assert picker_state(loading).source == DirectorySource
      assert picker_state(loading).context.query.session.conversation_origin == b

      ready = complete_directory_fetch(loading, scheduler)

      # Navigate into the nested folder and confirm origin survives directory navigation.
      dir_item = Enum.find(picker_state(ready).picker.filtered, &(&1.search_text == "nested"))
      assert dir_item != nil

      navigating =
        ready
        |> picker_state()
        |> select_item(dir_item)
        |> then(&replace_picker_state(ready, &1))
        |> keys("\r")

      assert picker_state(navigating).source == DirectorySource
      assert picker_state(navigating).context.query.session.conversation_origin == b
      nested_ready = complete_directory_fetch(navigating, scheduler)

      # Toggle Agent dismisses the stale picker immediately and preserves the user's file pane.
      toggled = AgentCommands.toggle_agent_split(nested_ready)
      assert Conversations.focused_id(toggled) == nil
      assert %Window{content: {:buffer, ^existing_buffer}} = active_window(toggled)
      assert toggled.shell_runtime.state.modal == :none
      assert toggled.workspace.buffers.active == existing_buffer

      # Even if focus changes without WindowFocus (leaving the picker open), every confirmation,
      # split, match action, and query edit rejects/dismisses without opening target.txt or raising.
      target_item =
        Enum.find(
          picker_state(nested_ready).picker.filtered,
          &(&1.search_text == "target.txt")
        )

      assert target_item != nil

      selected_ready =
        nested_ready
        |> picker_state()
        |> select_item(target_item)
        |> then(&replace_picker_state(nested_ready, &1))

      {existing_win_id, _} =
        Windows.find_by_buffer(selected_ready.workspace.windows, existing_buffer)

      stale_open = %{
        selected_ready
        | workspace: SessionState.focus_window(selected_ready.workspace, existing_win_id, nil)
      }

      assert Conversations.focused_id(stale_open) == nil

      rejected = keys(stale_open, "\r")
      assert NoticeWorkflow.message(rejected) == "Conversation is no longer available"
      assert rejected.shell_runtime.state.modal == :none
      assert rejected.workspace.buffers.active == existing_buffer
      assert Buffer.file_path(rejected.workspace.buffers.active) == existing_path
      refute Enum.any?(rejected.workspace.buffers.list, &(Buffer.file_path(&1) == target_path))
      assert %Window{content: {:buffer, ^existing_buffer}} = active_window(rejected)

      # Ctrl+V (:picker_open_split) is unbound on DirectorySource by default and, even when
      # explicitly bound via user config, rejects stale origin and closes the picker without splitting.
      assert PickerUI.handle_key(stale_open, ?v, Input.mod_ctrl()) == stale_open

      keymap = start_supervised!({Minga.Keymap.Active, name: nil})

      assert :ok =
               Minga.Keymap.Active.bind(
                 keymap,
                 {:picker, :insert},
                 "C-v",
                 :picker_open_split,
                 "Open in a split"
               )

      with_split_binding = %{
        stale_open
        | interaction: %{stale_open.interaction | keymap_server: keymap}
      }

      split_rejected = PickerUI.handle_key(with_split_binding, ?v, Input.mod_ctrl())
      assert NoticeWorkflow.message(split_rejected) == "Conversation is no longer available"
      assert split_rejected.shell_runtime.state.modal == :none
      assert WindowTree.leaves(split_rejected.workspace.windows.tree) == [1, 2]

      refute Enum.any?(
               split_rejected.workspace.buffers.list,
               &(Buffer.file_path(&1) == target_path)
             )

      # Ctrl+Q (Quickfix) and Act Menu A ({:matches, :open}) are also rejected when stale.
      qf_rejected = PickerUI.handle_key(stale_open, ?q, Input.mod_ctrl())
      assert NoticeWorkflow.message(qf_rejected) == "Picker choice changed; select it again"
      assert qf_rejected.interaction.quickfix == stale_open.interaction.quickfix

      menu = PickerUI.handle_key(stale_open, ?., Input.mod_ctrl())
      {:handled, act_rejected} = ActMenuInput.handle_key(menu, ?A, 0)

      assert NoticeWorkflow.message(act_rejected) ==
               "The target changed. Open the act menu again."

      refute Enum.any?(
               act_rejected.workspace.buffers.list,
               &(Buffer.file_path(&1) == target_path)
             )

      # Typing a query or hitting an unschedulable fetch after stale focus dismisses without raising.
      typed_stale = PickerUI.handle_key(%{stale_open | effect_scheduler: nil}, ?/, 0)
      assert typed_stale.shell_runtime.state.modal == :none

      navigated_stale =
        PickerUI.replace_query(
          %{stale_open | effect_scheduler: nil},
          picker_state(stale_open).query_generation,
          picker_state(stale_open).acknowledged_query_edit_seq + 1,
          "/"
        )

      assert navigated_stale.shell_runtime.state.modal == :none

      refreshed_stale = PickerUI.refresh_items(%{stale_open | effect_scheduler: nil})
      assert refreshed_stale.shell_runtime.state.modal == :none
      assert refreshed_stale.workspace.buffers.active == existing_buffer
    end

    test "toggling away while a DirectorySource MatchEffect or FetchEffect is in flight rejects the result",
         %{tmp_dir: dir} do
      subdir = Path.join(dir, "nested")
      File.mkdir_p!(subdir)
      existing_path = project_file!(dir, "existing.txt", "keep existing pane")
      target_path = project_file!(subdir, "target.txt", "should not open")

      tasks = start_supervised!(Task.Supervisor)
      scheduler = start_supervised!({EffectScheduler, task_supervisor: tasks})
      :ok = EffectScheduler.attach(scheduler, self())

      base0 =
        TestHelpers.gui_state(effect_scheduler: scheduler, port_manager: nil)
        |> ProjectFixture.attach(ProjectFixture.start())

      assert {:ok, base, existing_buffer, _status} =
               BufferRegistry.open_or_activate_path(base0, existing_path)

      on_exit(fn -> stop_added_buffers(base, base0) end)

      {conversation, b, _draft} = add_retained_conversation(base, "Chat before async toggle")

      # Receive the fetch result without applying it so cancellation and stale claim rejection
      # are deterministic regardless of task scheduling.
      loading = open_directory_at(conversation, dir)
      revision = picker_state(loading).fetch_revision

      assert_receive {:effect_result, ^scheduler,
                      %Outcome{
                        request: %{
                          effect: %FetchEffect{source: DirectorySource, revision: ^revision}
                        }
                      } =
                        fetch_outcome}

      toggled_during_fetch = AgentCommands.toggle_agent_split(loading)
      assert Conversations.focused_id(toggled_during_fetch) == nil
      assert toggled_during_fetch.shell_runtime.state.modal == :none
      assert toggled_during_fetch.workspace.buffers.active == existing_buffer

      assert_receive {:effect_lifecycle,
                      %Outcome{
                        request: %{
                          effect: %FetchEffect{source: DirectorySource, revision: ^revision}
                        },
                        value: {:canceled, _reason}
                      }}

      # Closing the picker retired the request on the scheduler, so the captured result
      # cannot be claimed and FetchEffect.apply rejects it as stale.
      assert {:error, :not_pending} = EffectScheduler.claim(scheduler, fetch_outcome)
      {after_fetch, applied_fetch} = FetchEffect.apply(toggled_during_fetch, fetch_outcome)
      assert %Outcome{value: {:stale, :picker_closed_or_replaced}} = applied_fetch
      assert after_fetch.shell_runtime.state.modal == :none
      assert after_fetch.workspace.buffers.active == existing_buffer

      # Even if a DirectorySource fetch completes while still open on a stale focus,
      # FetchEffect.apply rejects it and dismisses the loading picker.
      loading_stale = open_directory_at(conversation, dir)
      stale_revision = picker_state(loading_stale).fetch_revision

      {existing_win_id, _} =
        Windows.find_by_buffer(loading_stale.workspace.windows, existing_buffer)

      stale_loading = %{
        loading_stale
        | workspace: SessionState.focus_window(loading_stale.workspace, existing_win_id, nil)
      }

      assert_receive {:effect_result, ^scheduler,
                      %Outcome{
                        request: %{
                          effect: %FetchEffect{source: DirectorySource, revision: ^stale_revision}
                        }
                      } =
                        stale_fetch_outcome}

      assert :ok = EffectScheduler.claim(scheduler, stale_fetch_outcome)

      {after_stale_fetch, applied_stale_fetch} =
        FetchEffect.apply(stale_loading, stale_fetch_outcome)

      assert :ok = EffectScheduler.finalize(scheduler, applied_stale_fetch)
      assert %Outcome{value: {:stale, :picker_closed_or_replaced}} = applied_stale_fetch
      assert after_stale_fetch.shell_runtime.state.modal == :none
      assert after_stale_fetch.workspace.buffers.active == existing_buffer

      # In-flight MatchEffect is rejected as stale if conversation closes before apply.
      ready = conversation |> open_directory_at(dir) |> complete_directory_fetch(scheduler)
      dir_item = Enum.find(picker_state(ready).picker.filtered, &(&1.search_text == "nested"))
      assert dir_item != nil

      nested_ready =
        ready
        |> picker_state()
        |> select_item(dir_item)
        |> then(&replace_picker_state(ready, &1))
        |> keys("\r")
        |> complete_directory_fetch(scheduler)

      assert picker_state(nested_ready).context.query.session.conversation_origin == b

      target_item =
        Enum.find(picker_state(nested_ready).picker.filtered, &(&1.search_text == "target.txt"))

      selected =
        nested_ready
        |> picker_state()
        |> select_item(target_item)
        |> then(&replace_picker_state(nested_ready, &1))

      menu = PickerUI.handle_key(selected, ?., Input.mod_ctrl())
      {:handled, pending} = ActMenuInput.handle_key(menu, ?A, 0)
      toggled_during_match = AgentCommands.toggle_agent_split(pending)
      assert Conversations.focused_id(toggled_during_match) == nil

      assert_receive {:effect_result, ^scheduler,
                      %Outcome{request: %{effect: %MatchEffect{}}} = match_outcome}

      assert :ok = EffectScheduler.claim(scheduler, match_outcome)
      {after_match, applied_match} = MatchEffect.apply(toggled_during_match, match_outcome)
      assert :ok = EffectScheduler.finalize(scheduler, applied_match)
      assert %Outcome{value: {:stale, _reason}} = applied_match
      assert after_match.workspace.buffers.active == existing_buffer
      refute Enum.any?(after_match.workspace.buffers.list, &(Buffer.file_path(&1) == target_path))
    end

    test "a conversation whose session stopped keeps its receipt and never returns to another one",
         %{tmp_dir: dir} do
      path = project_file!(dir, "stopped.txt", "stopped")
      home = project_home(dir)
      {first, a, draft_a} = add_source_conversation(home, "Draft for A", "source-a")
      session = start_conversation_session()
      {conversation, b, draft_b} = add_conversation(first, "Draft for B", session)

      assert {:ok, opened} = BufferRegistry.open_file_by_path_result(conversation, path)
      on_exit(fn -> stop_added_buffers(opened, home) end)
      %Window{id: source, content: {:buffer, buffer}} = active_window(opened)

      assert :ok = GenServer.stop(session)
      event = %SessionManager.SessionStoppedEvent{session_id: b, pid: session, reason: :normal}

      assert {:noreply, stopped} =
               MingaEditor.handle_info({:minga_event, :agent_session_stopped, event}, opened)

      refused = stopped |> keys(" av") |> finish_conversation_restore()
      assert %Window{id: ^source, content: {:buffer, ^buffer}} = active_window(refused)
      assert NoticeWorkflow.message(refused) == "That conversation is unavailable"
      refute Windows.find_conversation(refused.workspace.windows, a)
      assert Buffer.content(draft_b) == "Draft for B"
      assert Buffer.content(draft_a) == "Draft for A"
    end

    test "ConversationRestore and SessionRestore open installed conversations with durability warnings on post-rename uncertainty",
         %{tmp_dir: dir} do
      home = project_home(dir)
      manager = start_conversation_manager()
      store_dir = Path.join(dir, "uncertain-restore-store-#{System.unique_integer([:positive])}")
      on_exit(fn -> File.rm_rf(store_dir) end)
      uncertain_id = "uncertain-editor-restore"
      pre_rename_id = "pre-rename-editor-restore"

      for record_id <- [uncertain_id, pre_rename_id] do
        {:ok, req, cont} =
          Continuation.begin_request(Continuation.new(), "req-#{record_id}", 1, [
            ReqLLM.Context.user("saved message #{record_id}")
          ])

        args = %{"path" => "#{record_id}.txt"}

        assistant =
          ReqLLM.Context.assistant("",
            tool_calls: [
              ReqLLM.ToolCall.new("call-#{record_id}", "write_file", JSON.encode!(args))
            ]
          )

        {:ok, _cp_id, checkpointed} =
          Continuation.checkpoint_tool_group(
            SessionCase.admit_continuation_dispatch(cont, req.request_id),
            req.request_id,
            Enum.concat(req.messages, [assistant]),
            [%{tool_call_id: "call-#{record_id}", name: "write_file", arguments: args}]
          )

        assert :ok =
                 SessionStore.save(
                   %{
                     id: record_id,
                     timestamp: DateTime.to_iso8601(DateTime.utc_now()),
                     model_name: "test-model",
                     provider_name: "stub",
                     messages: [{:user, "saved message #{record_id}"}],
                     continuation: checkpointed,
                     usage: MingaAgent.TurnUsage.new()
                   },
                   store_dir
                 )
      end

      uncertain_calls = :atomics.new(1, [])

      uncertain_injector = fn
        :after_session_snapshot_rename ->
          if :atomics.add_get(uncertain_calls, 1, 1) == 1,
            do: {:error, :post_rename_sync_fault},
            else: :ok

        _other ->
          :ok
      end

      base_context = ConversationRestore.context(home)

      uncertain_context = %{
        base_context
        | manager: manager,
          opts: [
            provider: Minga.Test.SessionMockProvider,
            provider_opts: [],
            session_store_dir: store_dir,
            session_store_fault_injector: uncertain_injector,
            hooks_enabled?: false,
            persist?: true
          ]
      }

      assert {:ok,
              {%Conversation{id: ^uncertain_id, session: session}, {:local, _title, warning}} =
                attachment} =
               ConversationRestore.acquire(uncertain_context, {uncertain_id, nil})

      assert warning =~ "disk durability after checkpoint reconciliation could not be confirmed"
      assert {:ok, ^session} = SessionManager.get_session(manager, uncertain_id)
      assert Session.session_id(session) == uncertain_id

      active = active_window(home)
      origin = {active.id, active.content}

      effect = %ConversationRestore{
        context: uncertain_context,
        key: {uncertain_id, nil},
        origin: origin
      }

      request = Request.new(effect, :open_conversation, Policy.latest_wins())
      {opened, _outcome} = ConversationRestore.apply(home, Outcome.completed(request, attachment))

      assert Conversations.focused_id(opened) == uncertain_id
      assert Conversations.session(opened) == session
      assert NoticeWorkflow.message(opened) == warning

      Call.state(session)
      messages = Session.messages(session)
      assert {:user, "saved message #{uncertain_id}"} in messages

      assert {:system, ^warning, :error} =
               Enum.find(messages, &match?({:system, ^warning, :error}, &1))

      # Startup session recovery also opens the conversation and surfaces the durability warning.
      pane = %Minga.Session.Pane{
        session_id: uncertain_id,
        server_name: nil
      }

      snapshot = %Minga.Session.Snapshot{
        version: 1,
        buffers: [],
        layout: {:pane, pane},
        active_pane: 0
      }

      resumed =
        SessionRestore.resume(home, %{
          snapshot: snapshot,
          recovered: [],
          held_back: [],
          waiting_elsewhere: 0,
          waiting_projects: [],
          lost_review_marks: 0,
          conversations: %{{uncertain_id, nil} => attachment}
        })

      assert {:ok, %Conversation{session: ^session}} = Conversations.fetch(resumed, uncertain_id)
      assert NoticeWorkflow.message(resumed) == warning

      # Pre-rename refusals still fail acquire cleanly without opening the conversation.
      pre_context = %{
        base_context
        | manager: manager,
          opts: [
            provider: Minga.Test.SessionMockProvider,
            provider_opts: [],
            session_store_dir: store_dir,
            session_store_fault_injector: %{before_session_snapshot_rename: {:error, :disk_full}},
            hooks_enabled?: false,
            persist?: true
          ]
      }

      assert {:error, {:checkpoint_reconciliation_failed, :disk_full}} =
               ConversationRestore.acquire(pre_context, {pre_rename_id, nil})

      pre_effect = %ConversationRestore{
        context: pre_context,
        key: {pre_rename_id, nil},
        origin: origin
      }

      pre_request = Request.new(pre_effect, :open_conversation, Policy.latest_wins())

      {refused, _outcome} =
        ConversationRestore.apply(
          home,
          Outcome.failed(pre_request, {:checkpoint_reconciliation_failed, :disk_full})
        )

      assert NoticeWorkflow.message(refused) == "That conversation is unavailable"
      assert Conversations.focused_id(refused) == nil
    end

    test "a picker preview from a conversation stays in the conversation", %{tmp_dir: dir} do
      path = project_file!(dir, "preview.txt", "preview")

      {state, b, _draft} =
        dir |> project_home(effects?: false) |> add_retained_conversation("Still here")

      preview = %{
        state
        | buffer_lifecycle:
            MingaEditor.State.BufferLifecycle.expect_buffer(state.buffer_lifecycle, :preview)
      }

      assert {:ok, previewed, buffer, _status} =
               BufferRegistry.open_or_activate_path(preview, path)

      on_exit(fn -> if Process.alive?(buffer), do: GenServer.stop(buffer) end)
      assert Conversations.focused_id(previewed) == b
    end
  end

  describe "verified step sources" do
    test "plain and styled verified rows offer their exact occurrences alongside retained output",
         %{tmp_dir: dir} do
      api_path = project_file!(dir, "api/settings.txt", "API")
      web_path = project_file!(dir, "web/settings.txt", "WEB")
      api = start_supervised!({BufferProcess, file_path: api_path}, id: :api)
      web = start_supervised!({BufferProcess, file_path: web_path}, id: :web)
      assert :ok = Buffer.insert_text(api, "unsaved ")
      assert :ok = Buffer.insert_text(web, "changed ")
      assert :ok = Buffer.move_to(web, {0, 4})
      manual = dir |> project_home(effects?: false) |> manual_split(api, web)
      {first, a, draft_a} = add_source_conversation(manual, "Draft A", "source-a")
      {conversation, b, draft_b} = add_source_conversation(first, "Draft B")
      conversation = Conversations.open(conversation, source_conversation("newer", nil))

      {:ok, token} = Reference.token(b, String.duplicate("a", 32))

      {:ok, reference} =
        Reference.new(
          token: token,
          media_type: "text/plain",
          bytes: 3,
          sha256: Reference.digest("old")
        )

      {:ok, range} = Range.new(:full, :bytes, 0, 3, 3)
      {:ok, output} = Output.new("", :complete, range, reference: reference)

      old = source_call("request-a", api_path, output)
      latest = source_call("request-b", web_path, output)

      legacy =
        ToolCall.new("reused", "edit_file", %{"path" => api_path}) |> ToolCall.complete("Edited")

      messages = [
        {:tool_call, old},
        {:tool_call, latest},
        {:tool_call, legacy},
        {:assistant, "[settings](file:#{api_path})"}
      ]

      styles = [nil, {:styled_lines, [[{"cached output", 0xBBC2CF, 0, 0}]]}, nil, nil]
      state = install_source_projection(conversation, messages, styled_messages: styles)

      {root, projection} = admit_source_projection(state)

      assert {[
                {1,
                 {:tool_call,
                  %{
                    source_link: {old_offer, "settings.txt"},
                    retained_output_offer: old_output,
                    step: "Edited"
                  }}},
                {2,
                 {:styled_tool_call,
                  %{
                    source_link: {latest_offer, "settings.txt"},
                    step: "Edited",
                    retained_output_offer: latest_output
                  }, _}},
                {3, {:tool_call, %{source_link: nil}}},
                {4, {:assistant, _}}
                | _
              ], _} = AgentChatResident.resident_messages(root)

      assert byte_size(old_output) == 16
      assert byte_size(latest_output) == 16
      refute old_offer == latest_offer
      refute latest_offer == latest_output

      old_target = TranscriptSourceTarget.new(old_offer, 1)
      selected = TranscriptSourceTarget.new(latest_offer, 2)
      assert {:ok, ^api_path, _, ^b} = TranscriptSourceTarget.resolve(state, old_target)
      assert {:ok, ^web_path, _, ^b} = TranscriptSourceTarget.resolve(state, selected)

      assert {:error, :stale_source} =
               TranscriptSourceTarget.resolve(state, %{selected | offer: old_offer})

      hidden = TranscriptProjection.set_display_start(projection, 1)

      hidden_state =
        TraditionalWorkflow.install_agent_panel(
          state,
          Panel.install_transcript(state.workspace.agent_ui.panel, hidden, :keep)
        )

      assert {:error, :stale_source} = TranscriptSourceTarget.resolve(hidden_state, old_target)

      opened = TranscriptSourceTarget.open(state, selected)
      assert %Window{id: 2, content: {:buffer, ^web}} = active_window(opened)
      assert %Window{content: {:buffer, ^api}} = opened.workspace.windows.map[1]
      assert Buffer.cursor(web) == {0, 4}
      assert Buffer.content(api) == "unsaved API"
      assert Buffer.content(web) == "changed WEB"
      assert File.read!(api_path) == "API"
      assert File.read!(web_path) == "WEB"
      returned = keys(opened, " av")
      assert Conversations.focused_id(returned) == b
      assert returned.workspace.agent_ui.panel.prompt_buffer == draft_b
      assert {:ok, %{ui: %{panel: %{prompt_buffer: ^draft_a}}}} = Conversations.fetch(returned, a)
      assert Buffer.content(draft_b) == "Draft B"
    end

    test "gf offers resident occurrences, rejects an evicted choice and returns to B's draft",
         %{tmp_dir: dir} do
      %{options_server: options_server} = project = ProjectFixture.start()
      Process.put(:minga_config_options, options_server)
      api_path = project_file!(dir, "api/settings.txt", "API")
      web_path = project_file!(dir, "web/settings.txt", "WEB")
      web = start_supervised!({BufferProcess, file_path: web_path})
      assert :ok = Buffer.insert_text(web, "dirty ")
      assert :ok = Buffer.move_to(web, {0, 6})
      manual = dir |> project_home(project: project, effects?: false) |> manual_split(web, web)
      assert :ok = Buffer.move_to(web, {0, 2})
      manual = MingaEditor.WindowFocus.focus(manual, 2)
      {first, _a, _draft_a} = add_source_conversation(manual, "Draft A", "source-a")
      {conversation, b, draft_b} = add_source_conversation(first, "Draft B")
      conversation = Conversations.open(conversation, source_conversation("newer", nil))

      state =
        install_source_projection(
          conversation,
          [
            {:assistant, "[settings](file:#{web_path})"},
            {:tool_call, source_call("request-a", api_path)},
            {:tool_call, source_call("request-b", web_path)}
          ],
          styled_messages: [nil, nil, {:styled_lines, [[{"output", 0xBBC2CF, 0, 0}]]}]
        )

      {root, _projection} = admit_source_projection(state)
      {messages, false} = AgentChatResident.resident_messages(root)

      picked = keys(state, "gf")
      picker = picker_state(picked)

      assert [
               %Item{id: %TranscriptSourceTarget{message_id: 2} = old, label: "api/settings.txt"},
               %Item{
                 id: %TranscriptSourceTarget{message_id: 3} = latest,
                 label: "web/settings.txt",
                 description: "Edited · step 3"
               }
             ] = picker.picker.items

      assert {:ok, ^api_path, _, ^b} = TranscriptSourceTarget.resolve(state, old)
      assert {:ok, ^web_path, _, ^b} = TranscriptSourceTarget.resolve(state, latest)

      retained_bytes =
        messages
        |> Enum.drop_while(fn {id, _body} -> id != 3 end)
        |> Enum.reduce(0, fn msg, acc ->
          acc + Minga.Frontend.Adapter.GUI.AgentChatMessageCodec.resident_entry_size(msg)
        end)

      assert {:ok, ^retained_bytes} =
               Options.set(options_server, :agent_transcript_resident_max_bytes, retained_bytes)

      rejected = keys(picked, "\r")
      assert Conversations.focused_id(rejected) == b
      assert NoticeWorkflow.message(rejected) =~ "source step changed"
      assert :not_found = Buffer.pid_for_file(api_path)

      # Reopening now lists only the source whose inline link survived the resident cap.
      fresh = keys(rejected, "gf")
      assert [%Item{id: ^latest}] = picker_state(fresh).picker.items

      opened = keys(fresh, "\r")
      assert %Window{id: 2, content: {:buffer, ^web}} = active_window(opened)
      assert Buffer.cursor(web) == {0, 6}
      assert %Window{content: {:buffer, ^web}, cursor: {0, 2}} = opened.workspace.windows.map[1]
      assert Buffer.content(web) == "dirty WEB"
      assert File.read!(web_path) == "WEB"

      returned = keys(opened, " av")
      assert Conversations.focused_id(returned) == b
      assert returned.workspace.agent_ui.panel.prompt_buffer == draft_b
      assert Buffer.content(draft_b) == "Draft B"
    end

    test "gf cannot activate a captured choice after picker, transcript, connection or project replacement",
         %{tmp_dir: dir} do
      api_path = project_file!(dir, "api/settings.txt", "API")
      web_path = project_file!(dir, "web/settings.txt", "WEB")

      {conversation, b, draft} =
        dir |> project_home(effects?: false) |> add_source_conversation("Stay in B")

      state =
        install_source_projection(conversation, [{:tool_call, source_call("request-a", api_path)}])

      picked = keys(state, "gf")
      offer = picker_state(picked).activation_offer
      assert [{id, _, _}] = offer.items
      replacement = picked |> PickerUI.close() |> keys("gf")

      picked =
        GuiActionHandler.dispatch(replacement, %Target{
          surface: :picker,
          intent: :activate_item,
          generation: offer.generation,
          item_id: <<id::32>>
        })

      assert picker_state(picked).activation_offer.generation != offer.generation
      assert Conversations.focused_id(picked) == b
      assert :not_found = Buffer.pid_for_file(api_path)

      replaced =
        install_source_projection(picked, [{:tool_call, source_call("request-b", web_path)}])

      rejected = keys(replaced, "\r")
      assert Conversations.focused_id(rejected) == b
      assert :not_found = Buffer.pid_for_file(api_path)
      assert :not_found = Buffer.pid_for_file(web_path)

      picked = keys(rejected, "gf")
      connection = picked.workspace.agent_ui.connection
      changed = %{connection | target: %{connection.target | epoch: make_ref()}}

      epoch_state =
        TraditionalWorkflow.install_agent_ui(
          picked,
          UIState.project_connection(picked.workspace.agent_ui, changed)
        )

      epoch_rejected = keys(epoch_state, "\r")
      assert Conversations.focused_id(epoch_rejected) == b
      assert :not_found = Buffer.pid_for_file(web_path)

      picked = keys(rejected, "gf")
      {:ok, directory} = Root.directory(dir)
      assert {:ok, _} = Project.activate(picked.interaction.project_server, directory)
      rejected = keys(picked, "\r")
      assert Conversations.focused_id(rejected) == b
      assert Buffer.content(draft) == "Stay in B"
      assert :not_found = Buffer.pid_for_file(web_path)
    end

    test "source offers expire across receipt replacement, connection epoch, project activation and remote collision",
         %{tmp_dir: dir} do
      api_path = project_file!(dir, "api/settings.txt", "API")
      web_path = project_file!(dir, "web/settings.txt", "WEB")

      outside_path =
        project_file!(Path.dirname(dir), "#{Path.basename(dir)}-outside.txt", "outside")

      on_exit(fn -> File.rm(outside_path) end)

      {state, b, draft} =
        dir |> project_home(effects?: false) |> add_source_conversation("Stay in B")

      old = source_call("request-a", api_path)
      latest = source_call("request-b", web_path)
      outside = source_call("request-c", outside_path)
      state = install_source_projection(state, [{:tool_call, old}, {:tool_call, outside}])
      {root, projection} = admit_source_projection(state)

      assert {[
                {1, {:tool_call, %{source_link: {offer, "settings.txt"}}}},
                {2, {:tool_call, %{source_link: nil}}}
                | _
              ], _} = AgentChatResident.resident_messages(root)

      target = TranscriptSourceTarget.new(offer, 1)
      scope = TranscriptSourceTarget.scope(state)

      {reused_offer, "settings.txt"} =
        TranscriptSourceTarget.offer(scope, 1, source_call("request-new", api_path))

      refute reused_offer == offer

      assert {:error, :stale_source} =
               TranscriptSourceTarget.resolve(state, TranscriptSourceTarget.new(reused_offer, 1))

      refreshed = install_source_projection(state, [{:tool_call, latest}])
      assert {:error, :stale_source} = TranscriptSourceTarget.resolve(refreshed, target)
      rejected = TranscriptSourceTarget.open(refreshed, target)
      assert Conversations.focused_id(rejected) == b
      assert Buffer.content(draft) == "Stay in B"

      connection = state.workspace.agent_ui.connection
      changed = %{connection | target: %{connection.target | epoch: make_ref()}}

      epoch_state =
        TraditionalWorkflow.install_agent_ui(
          state,
          UIState.project_connection(state.workspace.agent_ui, changed)
        )

      assert {:error, :stale_source} = TranscriptSourceTarget.resolve(epoch_state, target)

      remote =
        Conversations.update(
          state,
          b,
          &Conversation.set_remote_session(&1, RemoteSession.new("remote", b))
        )

      assert TranscriptSourceTarget.scope(remote) == nil
      assert {:error, :stale_source} = TranscriptSourceTarget.resolve(remote, target)
      {remote_root, _} = admit_source_projection(remote)

      assert {[{1, {:tool_call, %{source_link: nil}}} | _], _} =
               AgentChatResident.resident_messages(remote_root)

      {:ok, directory} = Root.directory(dir)
      assert {:ok, _} = Project.activate(state.interaction.project_server, directory)
      assert {:error, :stale_source} = TranscriptSourceTarget.resolve(state, target)

      intent = Intent.from_editor_state(state)

      update =
        {:unchanged, projection.generation, 0,
         TranscriptProjection.presentation_epoch(projection)}

      assert {:ok, changed_root} = AgentChatBuilder.admit(root, update, intent)

      assert {[{1, {:tool_call, %{source_link: {fresh_offer, "settings.txt"}}}} | _], _} =
               AgentChatResident.resident_messages(changed_root)

      refute fresh_offer == offer
      fresh = TranscriptSourceTarget.new(fresh_offer, 1)
      assert {:ok, ^api_path, _, ^b} = TranscriptSourceTarget.resolve(state, fresh)

      File.rm!(api_path)
      missing = TranscriptSourceTarget.open(state, fresh)
      assert Conversations.focused_id(missing) == b
      assert NoticeWorkflow.message(missing) =~ "no longer available"
      File.ln_s!(web_path, api_path)
      rejected = TranscriptSourceTarget.open(state, fresh)
      assert Conversations.focused_id(rejected) == b
      assert Buffer.content(draft) == "Stay in B"
      assert :not_found = Buffer.pid_for_file(web_path)
      assert File.read!(web_path) == "WEB"
    end

    test "two panes of the same dirty local file retain their distinct cursors and return to B",
         %{tmp_dir: dir} do
      path = project_file!(dir, "shared.txt", "the disk text")
      file = start_supervised!({BufferProcess, file_path: path})
      assert :ok = Buffer.insert_text(file, "dirty ")
      assert :ok = Buffer.move_to(file, {0, 6})
      manual = dir |> project_home(effects?: false) |> manual_split(file, file)
      assert :ok = Buffer.move_to(file, {0, 2})
      manual = MingaEditor.WindowFocus.focus(manual, 2)
      {first, a, draft_a} = add_source_conversation(manual, "Draft A", "source-a")
      {conversation, b, draft_b} = add_source_conversation(first, "Draft B")

      assert {:ok, opened} =
               BufferRegistry.open_verified_source(
                 conversation,
                 path,
                 project_scope(conversation),
                 b
               )

      assert %Window{id: 2, content: {:buffer, ^file}} = active_window(opened)
      assert Buffer.cursor(file) == {0, 6}
      assert %Window{content: {:buffer, ^file}, cursor: {0, 2}} = opened.workspace.windows.map[1]
      assert Buffer.dirty?(file)
      assert Buffer.content(file) == "dirty the disk text"
      assert File.read!(path) == "the disk text"
      returned = keys(opened, " av")
      assert Conversations.focused_id(returned) == b
      assert returned.workspace.agent_ui.panel.prompt_buffer == draft_b
      assert {:ok, %{ui: %{panel: %{prompt_buffer: ^draft_a}}}} = Conversations.fetch(returned, a)
      assert Buffer.content(draft_a) == "Draft A"
      assert Buffer.content(draft_b) == "Draft B"
    end

    test "a painted B source link activates while an ordinary sibling owns the keyboard",
         %{tmp_dir: dir} do
      first_path = project_file!(dir, "first.txt", "first")
      source_path = project_file!(dir, "source.txt", "source")
      first = start_supervised!({BufferProcess, file_path: first_path}, id: :first)
      source = start_supervised!({BufferProcess, file_path: source_path}, id: :source)
      assert :ok = Buffer.insert_text(first, "unsaved ")
      assert :ok = Buffer.move_to(source, {0, 3})
      manual = dir |> project_home(effects?: false) |> manual_split(first, source)
      {conversation, b, draft} = add_source_conversation(manual, "Draft B")
      tool = source_call("request", source_path)
      offered = install_source_projection(conversation, [{:tool_call, tool}])
      editing = MingaEditor.WindowFocus.focus(offered, 1)
      assert is_nil(Conversations.focused_id(editing))

      {offer, "source.txt"} =
        TranscriptSourceTarget.offer(TranscriptSourceTarget.scope(editing), 1, tool)

      opened =
        GuiActionHandler.dispatch(
          editing,
          {:agent_open_transcript_source, TranscriptSourceTarget.new(offer, 1)}
        )

      assert %Window{id: 2, content: {:buffer, ^source}} = active_window(opened)
      assert Buffer.cursor(source) == {0, 3}
      assert %Window{content: {:buffer, ^first}} = opened.workspace.windows.map[1]
      assert Buffer.content(first) == "unsaved first"
      assert File.read!(first_path) == "first"

      # The editor owns the live cursor while this exact pane is focused; the
      # saved pane checkpoint still describes the previous focus transition.
      assert :ok = Buffer.move_to(source, {0, 5})
      assert opened.workspace.windows.map[2].cursor == {0, 3}

      opened =
        GuiActionHandler.dispatch(
          opened,
          {:agent_open_transcript_source, TranscriptSourceTarget.new(offer, 1)}
        )

      assert %Window{id: 2, content: {:buffer, ^source}} = active_window(opened)
      assert Buffer.cursor(source) == {0, 5}
      assert opened |> keys(" av") |> Conversations.focused_id() == b
      assert Buffer.content(draft) == "Draft B"
    end

    test "a visible source link replaces its already-focused clean launcher without displacing another pane",
         %{tmp_dir: dir} do
      launcher_path = project_file!(dir, "launcher.txt", "launcher")
      sibling_path = project_file!(dir, "sibling.txt", "sibling")
      target_path = project_file!(dir, "target.txt", "target")
      launcher = start_supervised!({BufferProcess, file_path: launcher_path}, id: :launcher)
      sibling = start_supervised!({BufferProcess, file_path: sibling_path}, id: :sibling)
      assert :ok = Buffer.insert_text(sibling, "dirty ")
      manual = dir |> project_home(effects?: false) |> manual_split(launcher, sibling)
      {conversation, b, draft} = add_source_conversation(manual, "Draft B")
      tool = source_call("request", target_path)
      offered = install_source_projection(conversation, [{:tool_call, tool}])
      editing = MingaEditor.WindowFocus.focus(offered, 1)
      assert %Window{id: 1, content: {:buffer, ^launcher}} = active_window(editing)
      assert :not_found = Buffer.pid_for_file(target_path)

      {offer, "target.txt"} =
        TranscriptSourceTarget.offer(TranscriptSourceTarget.scope(editing), 1, tool)

      opened =
        GuiActionHandler.dispatch(
          editing,
          {:agent_open_transcript_source, TranscriptSourceTarget.new(offer, 1)}
        )

      assert %Window{id: 1, content: {:buffer, target}} = active_window(opened)
      assert opened.workspace.buffers.active == target
      assert Buffer.file_path(target) == target_path
      assert %Window{content: {:buffer, ^sibling}} = opened.workspace.windows.map[2]
      assert Buffer.content(sibling) == "dirty sibling"
      assert File.read!(sibling_path) == "sibling"
      assert File.read!(launcher_path) == "launcher"
      assert opened |> keys(" av") |> Conversations.focused_id() == b
      assert Buffer.content(draft) == "Draft B"
    end

    test "a missing launcher cannot redirect an unmounted verified source into a clean sibling",
         %{tmp_dir: dir} do
      launcher_path = project_file!(dir, "launcher.txt", "launcher")
      sibling_path = project_file!(dir, "sibling.txt", "sibling")
      target_path = project_file!(dir, "target.txt", "target")
      launcher = start_supervised!({BufferProcess, file_path: launcher_path}, id: :launcher)
      sibling = start_supervised!({BufferProcess, file_path: sibling_path}, id: :sibling)
      manual = dir |> project_home(effects?: false) |> manual_split(launcher, sibling)
      {conversation, b, _draft} = add_source_conversation(manual, "Draft B")
      windows = conversation.workspace.windows
      {:ok, remaining} = Windows.remove_window(windows, 1)
      workspace = SessionState.set_windows(conversation.workspace, remaining)
      state = %{conversation | workspace: workspace}

      assert {:error, ^state, :source_pane_unavailable} =
               BufferRegistry.open_verified_source(state, target_path, project_scope(state), b)

      assert %Window{content: {:buffer, ^sibling}} = state.workspace.windows.map[2]

      assert {:ok, opened} =
               BufferRegistry.open_verified_source(state, sibling_path, project_scope(state), b)

      assert %Window{id: 2, content: {:buffer, ^sibling}} = active_window(opened)
    end

    test "registering restored local history preserves the session's source project, not this project",
         %{tmp_dir: dir} do
      path = project_file!(dir, "source.txt", "source")
      other = Path.join(dir, "other")
      File.mkdir_p!(other)
      File.write!(Path.join(other, "mix.exs"), "")
      link = Path.join(dir, "other-alias")
      File.ln_s!(other, link)
      {:ok, canonical_other} = Root.canonical_path(other)
      assert {:project, ^link} = working_folder = MingaAgent.WorkingFolder.at(link)
      manager = start_conversation_manager()
      fixture = MingaAgent.Test.ModelSelectionFixture

      assert {:ok, b, session} =
               SessionManager.start_session(manager,
                 provider: MingaAgent.Providers.Native,
                 credentials_snapshot_fn: fn ->
                   MingaAgent.Credentials.Snapshot.new(%{"openai" => :env}, nil)
                 end,
                 provider_opts: [
                   model: fixture.model_intent(),
                   model_resolver_opts: fixture.resolver_opts(),
                   credential_opts: [env: %{"OPENAI_API_KEY" => "fixture-openai-key"}],
                   working_folder: working_folder,
                   project_root: link,
                   tools: [],
                   mcp_enabled?: false
                 ],
                 persist?: false,
                 hooks_enabled?: false
               )

      assert Session.source_project_root(session) == link

      home = project_home(dir, effects?: false)
      {conversation, ^b, _draft} = add_conversation(home, "Draft B", session)
      context = %{ConversationRestore.context(conversation) | manager: manager}

      assert {:ok, {%Conversation{project_root: ^canonical_other}, {:local, _title}} = attachment} =
               ConversationRestore.acquire(context, {b, nil})

      state = ConversationRestore.register(conversation, attachment)
      state = install_source_projection(state, [{:tool_call, source_call("request", path)}])

      assert {:ok, %Conversation{project_root: ^canonical_other}} = Conversations.fetch(state, b)
      assert is_nil(TranscriptSourceTarget.scope(state))
    end

    test "a mounted exact path wins over the dirty launching pane with the same basename",
         %{tmp_dir: dir} do
      api_path = project_file!(dir, "api/settings.txt", "API")
      web_path = project_file!(dir, "web/settings.txt", "WEB")
      api = start_supervised!({BufferProcess, file_path: api_path}, id: :api)
      web = start_supervised!({BufferProcess, file_path: web_path}, id: :web)
      assert :ok = Buffer.insert_text(api, "unsaved ")
      assert :ok = Buffer.insert_text(web, "changed ")
      assert :ok = Buffer.move_to(web, {0, 4})
      manual = dir |> project_home(effects?: false) |> manual_split(api, web)
      {conversation, b, _draft} = add_source_conversation(manual, "Keep both")

      assert {:ok, opened} =
               BufferRegistry.open_verified_source(
                 conversation,
                 web_path,
                 project_scope(conversation),
                 b
               )

      assert %Window{id: 2, content: {:buffer, ^web}} = active_window(opened)
      assert %Window{content: {:buffer, ^api}} = opened.workspace.windows.map[1]
      assert Buffer.cursor(web) == {0, 4}
      assert Buffer.content(api) == "unsaved API"
      assert Buffer.content(web) == "changed WEB"
      assert File.read!(api_path) == "API"
      assert File.read!(web_path) == "WEB"
      assert opened |> keys(" av") |> Conversations.focused_id() == b
    end

    test "an unmounted file cannot displace a dirty launcher or use its sibling instead",
         %{tmp_dir: dir} do
      path = project_file!(dir, "new.txt", "source")
      launch_path = project_file!(dir, "launch.txt", "launch")
      sibling_path = project_file!(dir, "sibling.txt", "sibling")
      launcher = start_supervised!({BufferProcess, file_path: launch_path}, id: :launcher)
      sibling = start_supervised!({BufferProcess, file_path: sibling_path}, id: :sibling)
      assert :ok = Buffer.insert_text(launcher, "dirty ")
      manual = dir |> project_home(effects?: false) |> manual_split(launcher, sibling)
      {conversation, b, draft} = add_source_conversation(manual, "Stay here")
      cursor = Buffer.cursor(launcher)

      assert {:error, ^conversation, :source_pane_unavailable} =
               BufferRegistry.open_verified_source(
                 conversation,
                 path,
                 project_scope(conversation),
                 b
               )

      tool = source_call("request", path)
      offered = install_source_projection(conversation, [{:tool_call, tool}])

      {offer, "new.txt"} =
        TranscriptSourceTarget.offer(TranscriptSourceTarget.scope(offered), 1, tool)

      refused = TranscriptSourceTarget.open(offered, TranscriptSourceTarget.new(offer, 1))
      assert Conversations.focused_id(refused) == b
      assert NoticeWorkflow.message(refused) =~ "without replacing an unsaved"

      assert Buffer.cursor(launcher) == cursor
      assert Buffer.content(launcher) == "dirty launch"
      assert File.read!(launch_path) == "launch"
      assert Buffer.content(sibling) == "sibling"
      assert Buffer.content(draft) == "Stay here"
      assert :not_found = Buffer.pid_for_file(path)
    end

    test "an absent local file pane opens from disk, not a remote collision",
         %{tmp_dir: dir} do
      path = project_file!(dir, "source.txt", "local bytes")
      launch_path = project_file!(dir, "launch.txt", "launch")
      sibling_path = project_file!(dir, "sibling.txt", "sibling")
      launcher = start_supervised!({BufferProcess, file_path: launch_path}, id: :launcher)
      sibling = start_supervised!({BufferProcess, file_path: sibling_path}, id: :sibling)
      assert :ok = Buffer.move_to(launcher, {0, 3})
      assert :ok = Buffer.insert_text(sibling, "dirty ")
      manual = dir |> project_home(effects?: false) |> manual_split(launcher, sibling)
      {conversation, b, draft} = add_source_conversation(manual, "Return here")

      remote =
        start_supervised!({BufferProcess, file_path: path, storage: {:remote, node(), path}},
          id: :remote
        )

      assert :ok = Buffer.insert_text(remote, "remote ")
      conversation = BufferRegistry.retain_open_file(conversation, remote)

      assert {:ok, opened} =
               BufferRegistry.open_verified_source(
                 conversation,
                 path,
                 project_scope(conversation),
                 b
               )

      on_exit(fn -> stop_added_buffers(opened, conversation) end)
      assert %Window{id: 1, content: {:buffer, local}} = active_window(opened)
      assert local != remote
      assert Buffer.storage(local) == :local
      assert Buffer.file_path(local) == path
      assert Buffer.content(local) == "local bytes"
      assert Buffer.cursor(local) == {0, 0}
      assert %Window{content: {:buffer, ^sibling}} = opened.workspace.windows.map[2]
      assert Buffer.content(sibling) == "dirty sibling"
      assert Buffer.cursor(launcher) == {0, 3}
      assert Buffer.content(remote) == "remote local bytes"
      returned = keys(opened, " av")
      assert Conversations.focused_id(returned) == b
      assert Buffer.content(draft) == "Return here"
    end

    test "stale activation, replaced conversation, deleted and unavailable files cannot leave B",
         %{tmp_dir: dir} do
      path = project_file!(dir, "source.txt", "on disk")
      binary = project_file!(dir, "unavailable.dat", <<255, 254, 253>>)

      {first, a, _draft_a} =
        dir |> project_home(effects?: false) |> add_source_conversation("A", "source-a")

      {conversation, b, draft_b} = add_source_conversation(first, "B")
      scope = project_scope(conversation)

      assert {:error, ^conversation, :conversation_unavailable} =
               BufferRegistry.open_verified_source(conversation, path, scope, a)

      {:ok, root} = Root.directory(dir)
      {:ok, _snapshot} = Project.activate(conversation.interaction.project_server, root)

      assert {:error, ^conversation, :project_changed} =
               BufferRegistry.open_verified_source(conversation, path, scope, b)

      current_scope = project_scope(conversation)
      File.rm!(path)

      assert {:error, ^conversation, :enoent} =
               BufferRegistry.open_verified_source(conversation, path, current_scope, b)

      assert {:error, ^conversation, _reason} =
               BufferRegistry.open_verified_source(conversation, binary, current_scope, b)

      assert Buffer.content(draft_b) == "B"
    end

    test "rejected verified conversation open keeps Home git watch alive until accepted",
         %{tmp_dir: dir} do
      path = project_file!(dir, "source.txt", "on disk")
      {:ok, canonical_dir} = Root.canonical_path(dir)
      File.mkdir_p!(Path.join(canonical_dir, ".git"))

      %{events_registry: events_registry, project_server: server} =
        project = ProjectFixture.start()

      tracker_table = :"conv_watch_table_#{System.unique_integer([:positive])}"

      Minga.Git.Stub.set_root(canonical_dir, canonical_dir)
      Minga.Git.Stub.set_branch(canonical_dir, "main")

      {:ok, repo_pid} =
        Minga.Git.Repo.ensure_started(canonical_dir, canonical_dir, events_registry)

      :ok = Minga.Git.Repo.await_refresh(repo_pid)

      tracker =
        start_supervised!(
          {Minga.Git.Tracker,
           name: nil,
           events_registry: events_registry,
           registry_table: tracker_table,
           project_server: server}
        )

      on_exit(fn ->
        if pid = Minga.Git.Repo.lookup(canonical_dir) do
          DynamicSupervisor.terminate_child(Minga.Git.Repo.Supervisor, pid)
        end

        Minga.Git.Stub.clear(canonical_dir)
      end)

      home = project_home(dir, project: project, effects?: false)

      {conversation, b, _draft} = add_source_conversation(home, "Keep watch")
      assert %MingaEditor.State.Launchpad{} = conversation.workspace.launchpad

      assert %{repos: %{^canonical_dir => _}} =
               :sys.get_state(tracker).home_watches[{self(), :home}]

      assert is_pid(Minga.Git.Repo.lookup(canonical_dir))

      stale_scope = {"/other/project", project_scope(conversation) |> elem(1)}

      assert {:error, ^conversation, :project_changed} =
               BufferRegistry.open_verified_source(conversation, path, stale_scope, b)

      assert map_size(:sys.get_state(tracker).home_watches) == 1
      assert is_pid(Minga.Git.Repo.lookup(canonical_dir))

      assert {:ok, opened} =
               BufferRegistry.open_verified_source(
                 conversation,
                 path,
                 project_scope(conversation),
                 b
               )

      on_exit(fn -> stop_added_buffers(opened, conversation) end)
      assert :sys.get_state(tracker).home_watches == %{}
    end

    for change <- [:activation, :delete] do
      test "a #{change} during final admission cannot commit the prepared source focus",
           %{tmp_dir: dir} do
        path = project_file!(dir, "target.txt", "target")
        launch_path = project_file!(dir, "launcher.txt", "launcher")
        target = start_supervised!({BufferProcess, file_path: path}, id: :target)
        launcher = start_supervised!({BufferProcess, file_path: launch_path}, id: :launcher)
        assert :ok = Buffer.insert_text(target, "dirty ")
        assert :ok = Buffer.move_to(target, {0, 3})
        manual = dir |> project_home(effects?: false) |> manual_split(launcher, target)
        {conversation, b, _draft} = add_source_conversation(manual, "Stay here")
        assert :ok = Buffer.move_to(target, {0, 1})
        scope = project_scope(conversation)
        gate = :atomics.new(1, [])

        {proxy, snapshot_ref} =
          proxy_project_snapshot(conversation.interaction.project_server, fn ->
            if :atomics.get(gate, 1) == 1, do: {:ok, target}, else: :not_found
          end)

        buffer_ref = pause_buffer_call(target, {:validate_local_file_navigation, path})
        state = %{conversation | interaction: %{conversation.interaction | project_server: proxy}}
        task = Task.async(fn -> BufferRegistry.open_verified_source(state, path, scope, b) end)
        assert_receive {:before_focus_commit, ^buffer_ref}
        :atomics.put(gate, 1, 1)
        send(target, {:resume_focus, buffer_ref})
        assert_receive {:staged_file, ^snapshot_ref, ^target}

        reason =
          case unquote(change) do
            :activation ->
              {:ok, root} = Root.directory(dir)
              assert {:ok, _} = Project.activate(conversation.interaction.project_server, root)
              :project_changed

            :delete ->
              File.rm!(path)
              :file_changed
          end

        :atomics.put(gate, 1, 0)
        send(proxy, {:resume_focus, snapshot_ref})
        assert {:error, ^state, ^reason} = Task.await(task, wait_timeout())
        assert Buffer.cursor(target) == {0, 1}
        assert Buffer.content(target) == "dirty target"
      end
    end

    test "from a conversation that fills the window, an unmounted source opens in a new pane beside it",
         %{tmp_dir: dir} do
      path = project_file!(dir, "source.txt", "source")

      {only_chat, b, draft} =
        dir |> project_home(effects?: false) |> add_source_conversation("Keep this")

      assert {chat, _window} = Windows.find_conversation(only_chat.workspace.windows, b)
      assert WindowTree.leaves(only_chat.workspace.windows.tree) == [chat]
      assert is_nil(Windows.first_ordinary(only_chat.workspace.windows))

      assert {:ok, opened} =
               BufferRegistry.open_verified_source(only_chat, path, project_scope(only_chat), b)

      on_exit(fn -> stop_added_buffers(opened, only_chat) end)
      assert %Window{id: source, content: {:buffer, buffer}} = active_window(opened)
      assert Buffer.file_path(buffer) == path
      assert WindowTree.leaves(opened.workspace.windows.tree) == [source, chat]
      assert opened.workspace.windows.map[chat].launched_from == source
      assert opened |> keys(" av") |> Conversations.focused_id() == b
      assert Buffer.content(draft) == "Keep this"
    end
  end

  defp source_call(request, path, output \\ nil) do
    identity = {request, "checkpoint", "reused"}

    ToolCall.new("reused", "edit_file", %{"path" => "untrusted-name.txt"}, identity)
    |> ToolCall.complete("Edited", output)
    |> ToolCall.bind_source(%{identity: identity, path: path})
  end

  defp install_source_projection(state, messages, opts \\ []) do
    %{connection: connection} = Session.editor_snapshot(Conversations.session(state))
    projection = Minga.Test.TranscriptFixture.projection(messages, opts)
    ui = UIState.project_connection(state.workspace.agent_ui, connection)
    panel = Panel.install_transcript(ui.panel, projection, :keep)
    TraditionalWorkflow.install_agent_ui(state, UIState.replace_panel(ui, panel))
  end

  defp admit_source_projection(state) do
    projection = state.workspace.agent_ui.panel.transcript
    intent = Intent.from_editor_state(state)
    {:ok, root} = AgentChatBuilder.admit(nil, TranscriptUpdate.seed(projection, 0), intent)
    {root, projection}
  end

  defp project_scope(state) do
    %WorkspaceSnapshot{root: %{path: root}, activation_id: activation} =
      Project.snapshot(state.interaction.project_server)

    {root, activation}
  end

  defp project_home(dir, opts \\ []) do
    project = Keyword.get_lazy(opts, :project, &ProjectFixture.start/0)
    {:ok, root} = Root.directory(dir)
    ProjectFixture.activate!(project, root)

    scheduler =
      if Keyword.get(opts, :effects?, true) do
        tasks = start_supervised!(Task.Supervisor)
        scheduler = start_supervised!({EffectScheduler, task_supervisor: tasks})
        :ok = EffectScheduler.attach(scheduler, self())
        scheduler
      end

    initial =
      TestHelpers.gui_state(
        effect_scheduler: scheduler,
        port_manager: nil,
        buffer: nil,
        sidebar_registry: __MODULE__.EmptySidebar
      )
      |> ProjectFixture.attach(project)

    file_tree = FileTreeState.set_project_root(initial.workspace.file_tree, root.path)
    initial = %{initial | workspace: SessionState.set_file_tree(initial.workspace, file_tree)}

    EditorState.enter_empty_state(initial)
  end

  defp project_file!(dir, relative, contents) do
    path = Path.join(dir, relative)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, contents)
    Buffer.file_identity(path)
  end

  defp add_conversation(state, text, session) do
    entry =
      session
      |> Session.session_id()
      |> Conversation.new(UIState.new(), state.workspace.file_tree.project_root)
      |> Conversation.attach(session)

    mount_conversation(state, entry, text)
  end

  defp add_retained_conversation(state, text) do
    entry =
      Conversation.new("retained-chat", UIState.new(), state.workspace.file_tree.project_root)

    mount_conversation(state, entry, text)
  end

  defp add_source_conversation(state, text, id \\ "source-b") do
    entry = source_conversation(id, state.workspace.file_tree.project_root)
    mount_conversation(state, entry, text)
  end

  defp source_conversation(id, project_root) do
    session = start_supervised!({StubServer, []}, id: {:source_session, id})

    connection = %ConnectionSnapshot{
      target: ConnectionTarget.new(session, id, nil, make_ref()),
      credential_readiness: :configured,
      model_selection: nil,
      provider_phase: :running,
      operation: :idle,
      problem: nil
    }

    Call.replace_state(session, &Map.put(&1, :connection, connection))
    id |> Conversation.new(UIState.new(), project_root) |> Conversation.attach(session)
  end

  defp mount_conversation(state, %Conversation{id: id, ui: ui} = entry, text) do
    prompt = start_supervised!({BufferProcess, content: ""}, id: {:draft, id})
    entry = Conversation.set_ui(entry, UIState.attach_prompt_buffer(ui, prompt))

    active =
      state
      |> Conversations.open(entry)
      |> Conversations.open_in_split(id)
      |> ScopedInputHelpers.focus_prompt(text)
      |> AgentCommands.scope_unfocus_input()

    assert Conversations.focused_id(active) == id
    {active, id, prompt}
  end

  defp start_conversation_session(opts \\ []) do
    SessionCase.start_test_session(
      Keyword.merge([provider: Minga.Test.SessionMockProvider, hooks_enabled?: false], opts)
    )
  end

  defp start_conversation_manager do
    supervisor = start_supervised!({DynamicSupervisor, strategy: :one_for_one})
    name = :"find_file_session_manager_#{System.unique_integer([:positive])}"
    start_supervised!({SessionManager, name: name, session_supervisor: supervisor})
  end

  defp finish_conversation_restore(state) do
    scheduler = state.effect_scheduler

    assert_receive {:effect_result, ^scheduler,
                    %Outcome{request: %{effect: %ConversationRestore{}}}} = result

    assert {:noreply, restored} = MingaEditor.handle_info(result, state)
    restored
  end

  defp manual_split(state, sibling, dirty) do
    viewport = state.frontend.terminal_viewport
    {:ok, tree} = WindowTree.split(WindowTree.new(1), 1, :vertical, 2)

    windows =
      Windows.new(tree, 1, 3, %{
        1 => Window.new(1, sibling, viewport.rows, viewport.cols),
        2 => Window.new(2, dirty, viewport.rows, viewport.cols, Buffer.cursor(dirty))
      })

    workspace =
      state.workspace
      |> SessionState.set_windows(windows)
      |> SessionState.activate_buffer(%Buffers{active: sibling, list: [sibling, dirty]})

    %{state | workspace: workspace}
  end

  defp confirm_during_final_project_check(ready, target, path, change) do
    gate = :atomics.new(1, [])

    {proxy, snapshot_ref} =
      proxy_project_snapshot(ready.interaction.project_server, fn ->
        if :atomics.get(gate, 1) == 1, do: {:ok, target}, else: :not_found
      end)

    # Pass the earlier picker checks, then change the target while final admission waits.
    buffer_ref = pause_buffer_call(target, {:validate_local_file_navigation, path})
    state = %{ready | interaction: %{ready.interaction | project_server: proxy}}
    task = Task.async(fn -> keys(state, "\r") end)
    assert_receive {:before_focus_commit, ^buffer_ref}
    :atomics.put(gate, 1, 1)
    send(target, {:resume_focus, buffer_ref})
    assert_receive {:staged_file, ^snapshot_ref, ^target}

    change.()
    :atomics.put(gate, 1, 0)
    send(proxy, {:resume_focus, snapshot_ref})
    Task.await(task, wait_timeout())
  end

  defp open_project_picker(state), do: state |> keys(" pf") |> finish_project_fetch()

  defp finish_project_fetch(state) do
    {ready, _outcome} = apply_project_fetch(state)
    assert picker_state(ready).load_status == :ready
    ready
  end

  defp apply_project_fetch(state) do
    scheduler = state.effect_scheduler

    assert_receive {:effect_result, ^scheduler,
                    %Outcome{request: %{effect: %FetchEffect{source: FileSource}}} = outcome}

    assert :ok = EffectScheduler.claim(scheduler, outcome)
    {ready, applied} = FetchEffect.apply(state, outcome)
    assert :ok = EffectScheduler.finalize(scheduler, applied)
    {ready, applied}
  end

  defp open_directory_picker(state, directory) do
    opened = keys(state, " pf")
    picker = picker_state(opened)
    assert picker.source == DirectorySource
    PickerUI.replace_query(opened, picker.query_generation, 1, directory <> "/")
  end

  defp open_directory_at(state, directory) do
    session =
      FindFileSession.new(directory, Path.expand("~"), nil,
        conversation_origin: Conversations.focused_id(state)
      )

    context = FilesystemContext.new(FilesystemQuery.for_directory(session, directory))
    PickerUI.open(state, DirectorySource, context)
  end

  defp complete_directory_fetch(state, scheduler) do
    revision = picker_state(state).fetch_revision

    assert_receive {:effect_result, ^scheduler,
                    %Outcome{
                      request: %{
                        effect: %FetchEffect{source: DirectorySource, revision: ^revision}
                      }
                    } =
                      outcome}

    assert :ok = EffectScheduler.claim(scheduler, outcome)
    {ready, applied} = FetchEffect.apply(state, outcome)
    assert :ok = EffectScheduler.finalize(scheduler, applied)
    assert picker_state(ready).load_status == :ready
    ready
  end

  defp change_target(:close, target, _dir), do: assert(:ok = GenServer.stop(target))

  defp change_target(:retarget, target, dir) do
    assert :ok = Buffer.retarget_path(target, Path.join(dir, "retargeted.txt"))
    assert Buffer.content(target) == "dirty target"
  end

  defp backing_path_fixture(:delete, _dir, path), do: {path, fn _buffer -> File.rm!(path) end}

  defp backing_path_fixture(:retarget_symlink, dir, path) do
    replacement = project_file!(dir, "replacement.txt", "replacement")
    link = Path.join(Path.dirname(path), "local-link.txt")
    File.ln_s!(path, link)

    {link,
     fn _buffer ->
       File.rm!(link)
       File.ln_s!(replacement, link)
     end}
  end

  defp backing_path_fixture(:retarget_buffer_and_symlink, dir, path) do
    {link, repoint} = backing_path_fixture(:retarget_symlink, dir, path)

    {path,
     fn buffer ->
       assert :ok = Buffer.retarget_path(buffer, link)
       assert :ok = repoint.(buffer)
       assert Buffer.file_path(buffer) == link
       assert Buffer.file_identities(buffer) == [path]
       assert File.read!(path) == "target"
       :ok
     end}
  end

  defp pause_buffer_call(buffer, request) do
    owner = self()
    ref = make_ref()

    :ok =
      :sys.install(
        buffer,
        {fn
           state, {:in, {:"$gen_call", _from, ^request}}, _process ->
             send(owner, {:before_focus_commit, ref})

             receive do
               {:resume_focus, ^ref} -> :done
             after
               wait_timeout() -> state
             end

           state, _event, _process ->
             state
         end, nil}
      )

    ref
  end

  defp proxy_project_snapshot(server, lookup_buffer) do
    ref = make_ref()
    owner = self()

    pid =
      start_supervised!(
        {Task, fn -> project_snapshot_requests(owner, server, lookup_buffer, ref) end}
      )

    {pid, ref}
  end

  defp project_snapshot_requests(owner, server, lookup_buffer, ref) do
    receive do
      {:"$gen_call", caller, :snapshot} ->
        with {:ok, buffer} <- lookup_buffer.() do
          send(owner, {:staged_file, ref, buffer})

          receive do
            {:resume_focus, ^ref} -> :ok
          end
        end

        GenServer.reply(caller, Project.snapshot(server))
        project_snapshot_requests(owner, server, lookup_buffer, ref)
    end
  end

  defp prepare_rejected_file(:clean, _buffer), do: :ok

  defp prepare_rejected_file(:dirty, buffer),
    do: assert(:ok = Buffer.insert_text(buffer, "dirty "))

  defp assert_rejected_file(:clean, state, buffer, path, monitor) do
    assert_receive {:DOWN, ^monitor, :process, ^buffer, :normal}
    assert Buffer.pid_for_path(path) == :not_found
    refute BufferRegistry.buffer_tracked?(state, buffer)
  end

  defp assert_rejected_file(:dirty, state, buffer, path, monitor) do
    Process.demonitor(monitor, [:flush])
    on_exit(fn -> if Process.alive?(buffer), do: GenServer.stop(buffer) end)

    assert_received {:minga_event, :buffer_opened,
                     %Events.BufferEvent{
                       buffer: ^buffer,
                       path: ^path,
                       history_attribution: :caller_managed
                     }}

    assert BufferRegistry.buffer_tracked?(state, buffer)
    assert Buffer.content(buffer) == "dirty target"
  end

  defp select_project_file(state, path) do
    picker = picker_state(state)
    item = Enum.find(picker.picker.filtered, &match?(%ProjectFileCandidate{path: ^path}, &1.id))
    assert %Item{} = item
    replace_picker_state(state, select_item(picker, item))
  end

  defp click_project_file(state, path) do
    offer = picker_state(state).activation_offer

    assert {id, _index, _item} =
             Enum.find(offer.items, fn {_, _, item} ->
               match?(%ProjectFileCandidate{path: ^path}, item.id)
             end)

    GuiActionHandler.dispatch(state, %Target{
      surface: :picker,
      intent: :activate_item,
      generation: offer.generation,
      item_id: <<id::32>>
    })
  end

  defp keys(state, sequence),
    do: sequence |> String.to_charlist() |> Enum.reduce(state, &Router.dispatch(&2, &1, 0))

  defp active_window(state), do: Windows.active_struct(state.workspace.windows)

  @spec project_picker_state(FindFileSession.t()) :: MingaEditor.State.t()
  defp project_picker_state(session) do
    picker = Picker.new([%Item{id: :project, label: "README.md"}], title: "Find file")
    state = TestHelpers.base_state(content: "initial")

    picker_state =
      %PickerState{
        picker: picker,
        source: FileSource,
        restore: Source.capture_origin(state),
        context: FindFileSession.project_context(session)
      }
      |> PickerState.begin_query_session()

    state
    |> ModalWorkflow.open({:picker, PickerPayload.new(picker_state)})
  end

  @spec directory_query(String.t()) :: FilesystemQuery.t()
  defp directory_query(directory),
    do: FilesystemQuery.for_directory(session(directory), directory)

  @spec session(String.t()) :: FindFileSession.t()
  defp session(directory), do: FindFileSession.new(directory, directory, nil)

  @spec ready_directory_state(FilesystemQuery.t()) :: MingaEditor.State.t()
  defp ready_directory_state(query) do
    {loading, request} = loading_directory_state(query)
    {:ok, result} = FetchEffect.run(request.effect)
    {ready, _outcome} = FetchEffect.apply(loading, Outcome.completed(request, result))
    ready
  end

  @spec ready_for_file(MingaEditor.State.t(), String.t(), String.t()) :: MingaEditor.State.t()
  defp ready_for_file(state, path, launch_directory) do
    query = FilesystemQuery.parse(session(launch_directory), path)
    {loading, request} = loading_directory_state(state, query)
    {:ok, result} = FetchEffect.run(request.effect)
    {ready, _outcome} = FetchEffect.apply(loading, Outcome.completed(request, result))
    ready
  end

  @spec loading_directory_state(FilesystemQuery.t()) ::
          {MingaEditor.State.t(), MingaEditor.Effect.Request.t()}
  defp loading_directory_state(query) do
    loading_directory_state(TestHelpers.base_state(content: "initial"), query)
  end

  @spec loading_directory_state(MingaEditor.State.t(), FilesystemQuery.t()) ::
          {MingaEditor.State.t(), MingaEditor.Effect.Request.t()}
  defp loading_directory_state(state, query) do
    context = FilesystemContext.new(query)
    {:ok, loading, revision} = PickerUI.open_loading(state, DirectorySource, context)
    picker_state = picker_state(loading)

    request =
      FetchEffect.request(
        DirectorySource,
        picker_state.callback_source,
        Context.from_editor_state(loading),
        revision
      )

    {loading, request}
  end

  @spec loading_project_state(FindFileSession.t(), ProjectFixture.t()) ::
          {MingaEditor.State.t(), MingaEditor.Effect.Request.t()}
  defp loading_project_state(session, project) do
    context = FindFileSession.project_context(session)
    state = TestHelpers.base_state(content: "initial") |> ProjectFixture.attach(project)
    {:ok, loading, revision} = PickerUI.open_loading(state, FileSource, context)

    current = picker_state(loading)

    request =
      FetchEffect.request(
        FileSource,
        current.callback_source,
        Context.from_editor_state(loading),
        revision
      )

    {loading, request}
  end

  @spec complete_current_fetch(MingaEditor.State.t()) :: MingaEditor.State.t()
  defp complete_current_fetch(state) do
    current = picker_state(state)

    request =
      FetchEffect.request(
        current.source,
        current.callback_source,
        Context.from_editor_state(state),
        current.fetch_revision
      )

    {:ok, result} = FetchEffect.run(request.effect)
    {ready, _outcome} = FetchEffect.apply(state, Outcome.completed(request, result))
    ready
  end

  @spec picker_state(MingaEditor.State.t()) :: PickerState.t()
  defp picker_state(%{shell_runtime: %{state: %{modal: {:picker, payload}}}}),
    do: payload.picker_ui

  @spec select_item(PickerState.t(), Item.t()) :: PickerState.t()
  defp select_item(picker_state, item) do
    index = Enum.find_index(picker_state.picker.filtered, &(&1.id == item.id))
    picker = Picker.select_index(picker_state.picker, index)
    PickerState.update_picker(picker_state, picker)
  end

  @spec replace_picker_state(MingaEditor.State.t(), PickerState.t()) :: MingaEditor.State.t()
  defp replace_picker_state(state, picker_state) do
    PickerUI.update_picker(state, fn _current -> picker_state end)
  end

  @spec stop_added_buffers(MingaEditor.State.t(), MingaEditor.State.t()) :: :ok
  defp stop_added_buffers(after_state, before_state) do
    existing = MapSet.new(before_state.workspace.buffers.list)

    after_state.workspace.buffers.list
    |> Enum.reject(&MapSet.member?(existing, &1))
    |> Enum.each(&GenServer.stop/1)
  end

  @spec contains_path?([Item.t()], String.t()) :: boolean()
  defp contains_path?(items, expected_path) do
    Enum.any?(items, fn
      %Item{id: %FilesystemCandidate{path: path}} -> path == expected_path
      %Item{} -> false
    end)
  end

  @spec assert_filesystem_symlink_dedup(String.t(), :target_first | :alias_first) :: :ok
  defp assert_filesystem_symlink_dedup(tmp_dir, order) do
    project = ProjectFixture.start()
    server = project.project_server
    known_projects = Project.known_projects(server)

    target = Path.join(tmp_dir, "canonical.txt")
    alias_path = Path.join(tmp_dir, "canonical-link.txt")
    File.write!(target, "canonical")
    File.ln_s!(target, alias_path)
    initial = TestHelpers.base_state(content: "initial") |> ProjectFixture.attach(project)
    {first_path, second_path} = symlink_open_order(order, target, alias_path)

    first = initial |> ready_for_file(first_path, tmp_dir) |> PickerUI.handle_key(13, 0)
    first_pid = first.workspace.buffers.active
    first_count = length(first.workspace.buffers.list)
    second = first |> ready_for_file(second_path, tmp_dir) |> PickerUI.handle_key(13, 0)
    on_exit(fn -> stop_added_buffers(second, initial) end)

    assert second.workspace.buffers.active == first_pid
    assert length(second.workspace.buffers.list) == first_count
    assert Minga.Buffer.content(first_pid) == "canonical"
    assert Minga.Buffer.file_path(first_pid) == target
    assert Project.snapshot(server) == nil
    assert Project.known_projects(server) == known_projects
    assert second.workspace.file_tree == initial.workspace.file_tree
    :ok
  end

  @spec symlink_open_order(:target_first | :alias_first, String.t(), String.t()) ::
          {String.t(), String.t()}
  defp symlink_open_order(:target_first, target, alias_path), do: {target, alias_path}
  defp symlink_open_order(:alias_first, target, alias_path), do: {alias_path, target}

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)

  defp terminate_tmp_dir_buffers(root) do
    prefixes =
      [Path.expand(root), canonical_or_expanded(root)]
      |> Enum.uniq()
      |> Enum.map(&(&1 <> "/"))

    Minga.Buffer.Registry
    |> Registry.select([{{:"$1", :"$2", :_}, [], [{{:"$1", :"$2"}}]}])
    |> Enum.each(fn {path, pid} ->
      if Enum.any?(
           prefixes,
           &(path == String.trim_trailing(&1, "/") or String.starts_with?(path, &1))
         ) do
        _ = DynamicSupervisor.terminate_child(Minga.Buffer.Supervisor, pid)
      end
    end)
  end

  defp canonical_or_expanded(root) do
    case Minga.Project.Root.canonical_path(root) do
      {:ok, canonical} -> canonical
      {:error, _reason} -> Path.expand(root)
    end
  end
end
