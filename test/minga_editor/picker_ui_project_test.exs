defmodule MingaEditor.PickerUIProjectTest do
  @moduledoc "PickerUI tests that activate and close the global Minga.Project singleton."

  # Activates and closes the global Minga.Project singleton.
  use ExUnit.Case, async: false

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Project
  alias Minga.Project.Root
  alias Minga.Test.Call
  alias MingaEditor.Handlers.GuiActionHandler
  alias MingaEditor.Input.ActMenu, as: ActMenuInput
  alias MingaEditor.Input.Picker, as: PickerInput
  alias MingaEditor.PickerUI
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.ActMenu
  alias MingaEditor.Shell.Traditional.ActMenuWorkflow
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.FileTree
  alias MingaEditor.State.ModalOverlay.Picker, as: PickerPayload
  alias MingaEditor.State.Picker, as: PickerState
  alias MingaEditor.State.Tab
  alias MingaEditor.State.TabBar
  alias MingaEditor.UI.Picker
  alias MingaEditor.UI.Picker.FileSource
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.ProjectFileCandidate
  alias MingaEditor.UI.Picker.Source
  alias MingaEditor.Window

  @spec file_picker_state(String.t()) :: {EditorState.t(), String.t(), binary()}
  defp file_picker_state(tmp_dir) do
    original_workspace = Project.snapshot()
    on_exit(fn -> restore_project(original_workspace) end)
    project = Path.join(tmp_dir, "find-file-project")
    path = Path.join(project, "kept.bin")
    bytes = <<0, 1, 2, "keep me">>
    File.mkdir_p!(project)
    File.write!(path, bytes)
    {:ok, root} = Minga.Project.Root.directory(project)
    snapshot = activate_project!(root)
    {:ok, candidate} = ProjectFileCandidate.new(root, "kept.bin", snapshot.activation_id)

    state = TestHelpers.base_state(content: "initial")

    picker_state =
      %PickerState{
        picker: Picker.new([%Item{id: candidate, label: "kept.bin"}], title: "Find file"),
        source: FileSource,
        restore: Source.capture_origin(state)
      }
      |> PickerState.begin_query_session()

    opened = ModalWorkflow.open(state, {:picker, PickerPayload.new(picker_state)})
    {opened, path, bytes}
  end

  @spec file_confirmation_state(String.t(), :file | :directory, boolean()) :: map()
  defp file_confirmation_state(tmp_dir, target_kind \\ :file, existing_target? \\ false) do
    project = Path.join(tmp_dir, "confirmation-project")
    origin_path = Path.join(project, "origin.txt")
    preview_path = Path.join(project, "preview-a.txt")
    target_path = Path.join(project, "target-b.txt")
    File.mkdir_p!(project)
    File.write!(origin_path, "origin")
    File.write!(preview_path, "preview A")
    write_confirmation_target!(target_path, target_kind)
    {:ok, root} = Root.directory(project)
    snapshot = activate_project!(root)

    {:ok, preview_candidate} =
      ProjectFileCandidate.new(root, "preview-a.txt", snapshot.activation_id)

    {:ok, target_candidate} =
      ProjectFileCandidate.new(root, "target-b.txt", snapshot.activation_id)

    {state, origin_buffer} = state_with_origin_file(origin_path, project)

    {state, target_buffer} =
      if existing_target? do
        add_existing_target_buffer(state, target_path)
      else
        {state, nil}
      end

    picker =
      Picker.new(
        [
          %Item{id: target_candidate, label: "target-b.txt"},
          %Item{id: preview_candidate, label: "preview-a.txt"}
        ],
        title: "Find file"
      )

    picker_state = %PickerState{
      picker: picker,
      source: FileSource,
      restore: Source.capture_origin(state)
    }

    %{
      state: ModalWorkflow.open(state, {:picker, PickerPayload.new(picker_state)}),
      origin_buffer: origin_buffer,
      origin_path: origin_path,
      preview_path: preview_path,
      target_buffer: target_buffer,
      target_path: target_path
    }
  end

  @spec write_confirmation_target!(String.t(), :file | :directory) :: :ok
  defp write_confirmation_target!(path, :file), do: File.write!(path, "target B")
  defp write_confirmation_target!(path, :directory), do: File.mkdir!(path)

  @spec state_with_origin_file(String.t(), String.t()) :: {EditorState.t(), pid()}
  defp state_with_origin_file(origin_path, project) do
    state = TestHelpers.base_state(content: "discarded scratch")
    scratch_buffer = state.workspace.buffers.active
    {:ok, origin_buffer} = BufferProcess.start_link(file_path: origin_path)
    active_window = Map.fetch!(state.workspace.windows.map, state.workspace.windows.active)

    windows = %{
      state.workspace.windows
      | map: %{
          state.workspace.windows.active => Window.show_buffer(active_window, origin_buffer)
        }
    }

    workspace =
      state.workspace
      |> SessionState.set_buffers(%Buffers{
        active: origin_buffer,
        list: [origin_buffer],
        active_index: 0
      })
      |> SessionState.set_windows(windows)
      |> SessionState.set_file_tree(%FileTree{project_root: project})

    tab_bar =
      Tab.new_file(1, "origin.txt")
      |> TabBar.new()
      |> TabBar.update_context(1, SessionState.to_tab_context(workspace))

    shell_state = ShellState.install_tab_bar(state.shell_runtime.state, tab_bar)
    stop_pid(scratch_buffer)

    {%{
       state
       | workspace: workspace,
         shell_runtime: Runtime.install_traditional_state(state.shell_runtime, shell_state)
     }, origin_buffer}
  end

  @spec add_existing_target_buffer(EditorState.t(), String.t()) :: {EditorState.t(), pid()}
  defp add_existing_target_buffer(state, target_path) do
    {:ok, target_buffer} = BufferProcess.start_link(file_path: target_path)
    buffers = Buffers.add_background(state.workspace.buffers, target_buffer)
    state = %{state | workspace: SessionState.set_buffers(state.workspace, buffers)}

    {state, target_buffer}
  end

  @spec preview_a(EditorState.t()) :: EditorState.t()
  defp preview_a(state), do: PickerUI.handle_key(state, ?j, MingaEditor.Input.mod_ctrl())

  @spec select_target(EditorState.t()) :: EditorState.t()
  defp select_target(state), do: PickerUI.handle_key(state, ?k, MingaEditor.Input.mod_ctrl())

  @spec choose_open_action(EditorState.t()) :: EditorState.t()
  defp choose_open_action(state) do
    state
    |> PickerUI.handle_key(?., MingaEditor.Input.mod_ctrl())
    |> PickerUI.handle_key(13, 0)
  end

  @spec tab_buffer_paths(EditorState.t()) :: [String.t() | nil]
  defp shown_buffer(state) do
    {:ok, %{content: {:buffer, buffer}}} =
      MingaEditor.State.Windows.fetch(state.workspace.windows, state.workspace.windows.active)

    buffer
  end

  defp tab_buffer_paths(state) do
    state.shell_runtime.state.tab_bar.tabs
    |> Enum.map(fn tab -> Minga.Buffer.file_path(tab.context.buffers.active) end)
  end

  @spec flush_file_visits() :: [String.t()]
  defp flush_file_visits do
    _ = Call.state(Project)
    Project.recent_files()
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

  @spec stop_added_buffers(EditorState.t(), EditorState.t()) :: :ok
  defp stop_added_buffers(result_state, initial_state) do
    initial_buffers = MapSet.new(initial_state.workspace.buffers.list)

    result_state.workspace.buffers.list
    |> Enum.reject(&MapSet.member?(initial_buffers, &1))
    |> Enum.each(&stop_pid/1)
  end

  @spec stop_pid(pid()) :: :ok
  defp stop_pid(pid) do
    GenServer.stop(pid)
  catch
    :exit, _ -> :ok
  end

  describe "Find file actions" do
    @tag :tmp_dir
    test "the retired ⌃D chord is a no-op that keeps the picker open and preserves disk bytes", %{
      tmp_dir: tmp_dir
    } do
      {state, path, bytes} = file_picker_state(tmp_dir)

      assert {:handled, result} =
               PickerInput.handle_key(state, ?d, MingaEditor.Input.mod_ctrl())

      assert result == state
      assert ActMenuWorkflow.current(result) == nil
      assert File.read!(path) == bytes
    end

    @tag :tmp_dir
    test "Actions offers the exact current file and the full match set without changing disk bytes",
         %{
           tmp_dir: tmp_dir
         } do
      {state, path, bytes} = file_picker_state(tmp_dir)

      assert {:handled, menu_state} =
               PickerInput.handle_key(state, ?., MingaEditor.Input.mod_ctrl())

      model = menu_state |> ActMenuWorkflow.current() |> ActMenu.model()
      assert [%{label: "Open"}] = model.lead

      assert Enum.map(model.rows, & &1.label) == [
               "Open in split",
               "Pin",
               "Copy path",
               "Copy relative path",
               "Open all 1 matches",
               "Export 1 to a buffer",
               "Send matches to Quickfix"
             ]

      assert File.read!(path) == bytes

      assert {:handled, opened_state} = ActMenuInput.handle_key(menu_state, 13, 0)
      on_exit(fn -> stop_added_buffers(opened_state, state) end)

      assert opened_state.shell_runtime.state.modal == :none
      assert Minga.Buffer.file_path(opened_state.workspace.buffers.active) == path
      assert File.read!(path) == bytes
    end
  end

  describe "semantic picker activation" do
    @tag :tmp_dir
    test "file finder dispatch opens the exact nonselected file", %{tmp_dir: tmp_dir} do
      original_workspace = Project.snapshot()
      on_exit(fn -> restore_project(original_workspace) end)
      first_path = Path.join(tmp_dir, "first.txt")
      second_path = Path.join(tmp_dir, "second.txt")
      File.write!(first_path, "first")
      File.write!(second_path, "second")
      {:ok, root} = Root.directory(tmp_dir)
      snapshot = activate_project!(root)
      {:ok, first} = ProjectFileCandidate.new(root, "first.txt", snapshot.activation_id)
      {:ok, second} = ProjectFileCandidate.new(root, "second.txt", snapshot.activation_id)

      picker =
        Picker.new(
          [
            %Item{id: first, label: "first.txt"},
            %Item{id: second, label: "second.txt"}
          ],
          title: "Find file"
        )

      picker_state =
        %PickerState{picker: picker, source: FileSource}
        |> PickerState.begin_query_session()

      state =
        TestHelpers.base_state(content: "initial")
        |> ModalWorkflow.open({:picker, PickerPayload.new(picker_state)})

      generation = picker_state.activation_offer.generation
      result = GuiActionHandler.dispatch(state, {:picker_item_activate, generation, 2})
      on_exit(fn -> stop_added_buffers(result, state) end)

      assert result.shell_runtime.state.modal == :none
      assert Minga.Buffer.file_path(result.workspace.buffers.active) == second_path
    end
  end

  describe "file confirmation after preview" do
    @describetag :tmp_dir

    setup do
      original_workspace = Project.snapshot()
      on_exit(fn -> restore_project(original_workspace) end)
      :ok
    end

    test "Open restores the origin before confirming valid B", %{tmp_dir: tmp_dir} do
      fixture = file_confirmation_state(tmp_dir)
      previewed = preview_a(fixture.state)
      assert Minga.Buffer.file_path(previewed.workspace.buffers.active) == fixture.preview_path

      selected = select_target(previewed)
      assert Minga.Buffer.file_path(selected.workspace.buffers.active) == fixture.target_path
      result = choose_open_action(selected)
      on_exit(fn -> stop_added_buffers(result, fixture.state) end)

      assert result.shell_runtime.state.modal == :none
      assert Minga.Buffer.file_path(result.workspace.buffers.active) == fixture.target_path
      # The file opens in the editor's focused window; the origin stays open behind it.
      assert TabBar.count(result.shell_runtime.state.tab_bar) == 1
      assert fixture.origin_buffer in result.workspace.buffers.list
      assert shown_buffer(result) == result.workspace.buffers.active

      assert result.shell_runtime.state.notice.message == nil
      assert flush_file_visits() == ["target-b.txt"]
    end

    test "Enter restores the origin and reports missing B without promoting A", %{
      tmp_dir: tmp_dir
    } do
      fixture = file_confirmation_state(tmp_dir)
      previewed = preview_a(fixture.state)
      File.rm!(fixture.target_path)
      selected = select_target(previewed)
      assert Minga.Buffer.file_path(selected.workspace.buffers.active) == fixture.preview_path

      result = PickerUI.handle_key(selected, 13, 0)
      on_exit(fn -> stop_added_buffers(result, fixture.state) end)

      assert result.shell_runtime.state.modal == :none
      assert result.workspace.buffers.active == fixture.origin_buffer
      assert tab_buffer_paths(result) == [fixture.origin_path]
      assert result.shell_runtime.state.tab_bar.active_id == 1
      assert result.shell_runtime.state.notice.message == "Could not open target-b.txt"
      assert flush_file_visits() == []
    end

    test "Enter reports an opening failure independently from candidate resolution", %{
      tmp_dir: tmp_dir
    } do
      fixture = file_confirmation_state(tmp_dir, :directory)
      previewed = preview_a(fixture.state)
      selected = select_target(previewed)
      assert Minga.Buffer.file_path(selected.workspace.buffers.active) == fixture.preview_path

      result = PickerUI.handle_key(selected, 13, 0)
      on_exit(fn -> stop_added_buffers(result, fixture.state) end)

      assert result.shell_runtime.state.modal == :none
      assert result.workspace.buffers.active == fixture.origin_buffer
      assert tab_buffer_paths(result) == [fixture.origin_path]
      assert result.shell_runtime.state.tab_bar.active_id == 1
      assert result.shell_runtime.state.notice.message == "Could not open target-b.txt"
      assert flush_file_visits() == []
    end

    test "confirming previewed A opens it in the focused window and keeps the origin open", %{
      tmp_dir: tmp_dir
    } do
      fixture = file_confirmation_state(tmp_dir)
      previewed = preview_a(fixture.state)
      preview_buffer = previewed.workspace.buffers.active
      result = PickerUI.handle_key(previewed, 13, 0)
      on_exit(fn -> stop_added_buffers(result, fixture.state) end)

      assert result.shell_runtime.state.modal == :none
      assert result.workspace.buffers.active == preview_buffer
      # The file opens in the editor's focused window; the origin stays open behind it.
      assert TabBar.count(result.shell_runtime.state.tab_bar) == 1
      assert fixture.origin_buffer in result.workspace.buffers.list
      assert shown_buffer(result) == result.workspace.buffers.active

      assert result.shell_runtime.state.notice.message == nil
      assert flush_file_visits() == ["preview-a.txt"]
    end

    test "confirming an already open target shows it without buffer duplication",
         %{
           tmp_dir: tmp_dir
         } do
      fixture = file_confirmation_state(tmp_dir, :file, true)
      previewed = preview_a(fixture.state)
      selected = select_target(previewed)
      assert selected.workspace.buffers.active == fixture.target_buffer

      result = PickerUI.handle_key(selected, 13, 0)
      on_exit(fn -> stop_added_buffers(result, fixture.state) end)

      assert result.shell_runtime.state.modal == :none
      assert result.workspace.buffers.active == fixture.target_buffer
      # The file opens in the editor's focused window; the origin stays open behind it.
      assert TabBar.count(result.shell_runtime.state.tab_bar) == 1
      assert fixture.origin_buffer in result.workspace.buffers.list
      assert shown_buffer(result) == result.workspace.buffers.active
      assert Enum.count(result.workspace.buffers.list, &(&1 == fixture.target_buffer)) == 1

      assert result.shell_runtime.state.notice.message == nil
      assert flush_file_visits() == ["target-b.txt"]
    end

    test "Enter on a query that matches nothing creates and opens the typed file", %{
      tmp_dir: tmp_dir
    } do
      fixture = file_confirmation_state(tmp_dir)

      no_result =
        fixture.state
        |> preview_a()
        |> PickerUI.handle_key(?z, 0)

      {:picker, %{picker_ui: %{picker: offered}}} = no_result.shell_runtime.state.modal
      assert %{label: "Create z", annotation: "new file"} = Picker.selected_item(offered)

      result = PickerUI.handle_key(no_result, 13, 0)
      on_exit(fn -> stop_added_buffers(result, fixture.state) end)

      created = Path.join(Path.dirname(fixture.origin_path), "z")
      assert result.shell_runtime.state.modal == :none
      assert File.regular?(created)
      assert Minga.Buffer.file_path(result.workspace.buffers.active) == created
      assert flush_file_visits() == ["z"]
    end

    test "Create on a file that already exists opens it without touching it", %{tmp_dir: tmp_dir} do
      fixture = file_confirmation_state(tmp_dir)
      existing = fixture.origin_path
      File.touch!(existing, {{2001, 1, 1}, {0, 0, 0}})
      {:ok, before} = File.stat(existing)

      result =
        "origin.txt"
        |> String.to_charlist()
        |> Enum.reduce(fixture.state, &PickerUI.handle_key(&2, &1, 0))
        |> PickerUI.handle_key(13, 0)

      on_exit(fn -> stop_added_buffers(result, fixture.state) end)

      assert {:ok, %File.Stat{mtime: mtime}} = File.stat(existing)
      assert mtime == before.mtime
      assert Minga.Buffer.file_path(result.workspace.buffers.active) == existing
    end

    test "Create refuses to write beyond the directory workspace", %{tmp_dir: tmp_dir} do
      fixture = file_confirmation_state(tmp_dir)
      workspace = Path.dirname(fixture.origin_path)
      outside = Path.join(tmp_dir, "outside")
      File.mkdir!(outside)
      File.ln_s!(outside, Path.join(workspace, "link"))
      File.ln_s!(Path.join(outside, "dangling-target"), Path.join(workspace, "dangling"))

      for {query, outside_path} <- [
            {"../escaped/file", Path.join(tmp_dir, "escaped")},
            {Path.join(outside, "absolute/file"), Path.join(outside, "absolute")},
            {"link/escaped/file", Path.join(outside, "escaped")},
            {"dangling", Path.join(outside, "dangling-target")}
          ] do
        result =
          query
          |> String.to_charlist()
          |> Enum.reduce(fixture.state, &PickerUI.handle_key(&2, &1, 0))
          |> PickerUI.handle_key(13, 0)

        assert result.shell_runtime.state.notice.message == "Could not create #{query}"
        assert Minga.Buffer.file_path(result.workspace.buffers.active) == fixture.origin_path
        refute File.exists?(outside_path)
      end
    end

    test "cancellation restores the origin without opening or recording", %{tmp_dir: tmp_dir} do
      fixture = file_confirmation_state(tmp_dir)
      previewed = preview_a(fixture.state)
      result = PickerUI.handle_key(previewed, 27, 0)
      on_exit(fn -> stop_added_buffers(result, fixture.state) end)

      assert result.shell_runtime.state.modal == :none
      assert result.workspace.buffers.active == fixture.origin_buffer
      assert tab_buffer_paths(result) == [fixture.origin_path]
      assert result.shell_runtime.state.tab_bar.active_id == 1
      assert result.shell_runtime.state.notice.message == nil
      assert flush_file_visits() == []
    end

    test "preempting a live-preview picker with a conflict restores origin and resets preview lifecycle",
         %{tmp_dir: tmp_dir} do
      alias MingaEditor.State.ModalOverlay.Conflict, as: ConflictPayload

      fixture = file_confirmation_state(tmp_dir)
      previewed = preview_a(fixture.state)
      refute previewed.workspace.buffers.active == fixture.origin_buffer

      preempted =
        ModalWorkflow.open(
          previewed,
          {:conflict, ConflictPayload.new(fixture.origin_buffer, fixture.origin_path)}
        )

      on_exit(fn -> stop_added_buffers(preempted, fixture.state) end)

      assert {:conflict, %{buffer: origin}} = preempted.shell_runtime.state.modal
      assert origin == fixture.origin_buffer
      assert preempted.workspace.buffers.active == fixture.origin_buffer
      assert preempted.buffer_lifecycle.buffer_add_context == :open
      assert tab_buffer_paths(preempted) == [fixture.origin_path]
    end
  end
end
