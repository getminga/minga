defmodule MingaEditor.UI.Picker.FileSourceProjectSwitchTest do
  @moduledoc "Tests delayed project-file choices against isolated active workspaces."

  use ExUnit.Case, async: true

  alias Minga.Project
  alias Minga.Project.Root
  alias Minga.RenderModel.UI.Picker, as: PickerModel
  alias Minga.Test.Call
  alias Minga.Test.PickerProjectFixture, as: Workspace
  alias MingaEditor.PickerUI
  alias MingaEditor.RenderModel.UI.PickerBuilder
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.State.FileTree
  alias MingaEditor.State.ModalOverlay.Picker, as: PickerPayload
  alias MingaEditor.State.Picker, as: PickerState
  alias MingaEditor.UI.Picker
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.FileSource
  alias MingaEditor.UI.Picker.ProjectFileCandidate

  @moduletag :tmp_dir

  setup do: %{project: Workspace.start()}

  test "delayed Project A actions are rejected after switching to B and stale delete is harmless",
       %{tmp_dir: tmp_dir, project: %{project_server: server} = workspace} do
    project_a = Path.join(tmp_dir, "project_a")
    project_b = Path.join(tmp_dir, "project_b")

    relative_paths = [
      "single.txt",
      "preview.txt",
      "stale-delete.txt",
      "marked/one.txt",
      "marked/two.txt",
      "bulk/one.txt",
      "bulk/two.txt"
    ]

    write_workspace(project_a, relative_paths, "A")
    write_workspace(project_b, relative_paths, "B")
    {:ok, root_a} = Root.directory(project_a)
    {:ok, root_b} = Root.directory(project_b)

    Workspace.activate!(workspace, root_a)

    Enum.each(1..2, fn _ ->
      Project.record_file_for_root(server, root_a, "marked/two.txt")
      _ = Call.state(server)
    end)

    production_state =
      TestHelpers.base_state(content: "initial")
      |> Workspace.attach(workspace)
      |> set_file_tree(%FileTree{project_root: project_a})

    items =
      production_state
      |> Context.from_editor_state()
      |> FileSource.candidates()

    items_by_path = Map.new(items, fn item -> {item.id.path, item} end)

    assert Enum.sort(Map.keys(items_by_path)) == Enum.sort(relative_paths)
    assert hd(items).id.path == "marked/two.txt"

    assert Enum.all?(items, fn item ->
             match?(%ProjectFileCandidate{root: ^root_a}, item.id) and
               item.meta == %{git: nil, pinned?: false}
           end)

    Workspace.activate!(workspace, root_b)

    rerooted_state =
      TestHelpers.base_state(content: "initial")
      |> Workspace.attach(workspace)
      |> set_file_tree(%FileTree{project_root: project_b})

    single_picker_state = open_single_picker(rerooted_state, items_by_path["single.txt"])
    single_state = PickerUI.handle_key(single_picker_state, 13, 0)

    assert {:picker, _payload} = single_state.shell_runtime.state.modal
    assert Minga.Buffer.file_path(single_state.workspace.buffers.active) == nil
    assert single_state.shell_runtime.state.notice.message =~ "Project changed"

    assert File.read!(Path.join(project_b, "single.txt")) == "B:single.txt"

    preview_item = items_by_path["preview.txt"]

    {:ok, {:file_preview, preview_lines}} =
      MingaEditor.UI.Picker.FetchEffect.run(%MingaEditor.UI.Picker.FetchEffect{
        source: FileSource,
        callback_source: nil,
        context: {:file_preview, preview_item.id, preview_item.id, nil},
        revision: make_ref(),
        fetch_identity: preview_item.id
      })

    {:picker, preview_payload} = picker_modal(preview_item)

    preview_ctx =
      {:picker,
       %{
         preview_payload
         | picker_ui:
             PickerState.put_file_preview(
               preview_payload.picker_ui,
               {:resolved, preview_item.id, preview_lines}
             )
       }}
      |> build_preview_context(rerooted_state)

    preview_model = PickerBuilder.build(preview_ctx)
    fg = preview_ctx.intent.frame.theme.editor.fg
    assert %PickerModel{preview_lines: [[{"A:preview.txt", ^fg, false}]]} = preview_model

    for legacy_id <- ["preview.txt", Path.join(project_b, "preview.txt")] do
      legacy_preview_model =
        %Picker.Item{id: legacy_id, label: "preview.txt"}
        |> picker_modal()
        |> build_preview_context(rerooted_state)
        |> PickerBuilder.build()

      assert legacy_preview_model.preview_lines == nil
    end

    assert FileSource.on_action(:delete, items_by_path["stale-delete.txt"], rerooted_state) ==
             rerooted_state

    assert File.read!(Path.join(project_a, "stale-delete.txt")) == "A:stale-delete.txt"
    assert File.read!(Path.join(project_b, "stale-delete.txt")) == "B:stale-delete.txt"

    matches = [items_by_path["bulk/one.txt"], items_by_path["bulk/two.txt"]]
    picker = open_match_picker(rerooted_state, matches)
    menu = PickerUI.handle_key(picker, ?., MingaEditor.Input.mod_ctrl())
    {:handled, attempted} = MingaEditor.Input.ActMenu.handle_key(menu, ?A, 0)

    assert opened_paths(attempted, rerooted_state) == []

    assert attempted.shell_runtime.state.notice.message ==
             "The target changed. Open the act menu again."

    assert Project.frecency_scores(server) == %{}

    assert %Minga.Project.WorkspaceSnapshot{
             root: ^root_b,
             files: project_b_files,
             rebuilding?: false
           } = Project.snapshot(server)

    assert Enum.sort(project_b_files) == Enum.sort(relative_paths)

    Workspace.activate!(workspace, root_a)
    assert Project.recent_files(server) == ["marked/two.txt"]
    refute Map.has_key?(Project.frecency_scores(server), "single.txt")
  end

  test "a stale nested-root candidate cannot open or attribute a buffer after activation changes",
       %{tmp_dir: tmp_dir, project: %{project_server: server} = workspace} do
    project_b = Path.join(tmp_dir, "live_project")

    project_a =
      Path.join(
        project_b,
        "stale_nested_project_#{System.unique_integer([:positive, :monotonic])}"
      )

    relative_path = "nested.txt"
    absolute_path = Path.join(project_a, relative_path)

    File.mkdir_p!(project_a)
    File.write!(absolute_path, "nested")
    {:ok, root_a} = Root.directory(project_a)
    {:ok, root_b} = Root.directory(project_b)

    snapshot_a = Workspace.activate!(workspace, root_a)

    {:ok, stale_candidate} =
      ProjectFileCandidate.new(root_a, relative_path, snapshot_a.activation_id)

    existing_score = Map.get(Project.frecency_scores(server), relative_path, 0)
    Workspace.activate!(workspace, root_b)

    initial_state =
      TestHelpers.base_state(content: "initial")
      |> Workspace.attach(workspace)
      |> set_file_tree(%FileTree{project_root: project_b})

    selected_state =
      FileSource.on_select(
        %Picker.Item{id: stale_candidate, label: relative_path},
        initial_state
      )

    _ = Call.state(server)

    assert Minga.Buffer.file_path(selected_state.workspace.buffers.active) == nil
    assert selected_state.shell_runtime.state.notice.message =~ "Project changed"
    assert Project.recent_files(server) == []
    assert Project.frecency_scores(server) == %{}

    Workspace.activate!(workspace, root_a)
    assert Project.recent_files(server) == []
    assert Map.get(Project.frecency_scores(server), relative_path, 0) == existing_score
  end

  test "rerooting one workspace does not invalidate or record another's same-named file",
       %{tmp_dir: tmp_dir, project: first} do
    second = Workspace.start()
    name = "same.txt"
    path_a = Path.join(tmp_dir, "first")
    path_b = Path.join(tmp_dir, "second")
    write_workspace(path_a, [name], "A")
    write_workspace(path_b, [name], "B")
    assert {:ok, root_a} = Root.directory(path_a)
    assert {:ok, root_b} = Root.directory(path_b)

    Workspace.activate!(first, root_a)
    Workspace.activate!(second, root_b)

    state_a = TestHelpers.base_state() |> Workspace.attach(first)
    state_b = TestHelpers.base_state() |> Workspace.attach(second)
    assert [choice_a] = state_a |> Context.from_editor_state() |> FileSource.candidates()
    assert [choice_b] = state_b |> Context.from_editor_state() |> FileSource.candidates()

    Workspace.activate!(first, root_b)
    refused = FileSource.on_select(choice_a, state_a)
    opened = FileSource.on_select(choice_b, state_b)
    buffer = opened.workspace.buffers.active
    on_exit(fn -> if Process.alive?(buffer), do: GenServer.stop(buffer) end)

    assert refused.workspace.buffers.active == state_a.workspace.buffers.active
    assert refused.shell_runtime.state.notice.message =~ "Project changed"
    assert Minga.Buffer.content(buffer) == "B:same.txt"
    assert Project.recent_files(first.project_server) == []
    assert Project.recent_files(second.project_server) == [name]
  end

  @spec write_workspace(String.t(), [String.t()], String.t()) :: :ok
  defp write_workspace(root, relative_paths, prefix) do
    Enum.each(relative_paths, fn relative_path ->
      absolute_path = Path.join(root, relative_path)
      File.mkdir_p!(Path.dirname(absolute_path))
      File.write!(absolute_path, "#{prefix}:#{relative_path}")
    end)
  end

  @spec set_file_tree(MingaEditor.State.t(), FileTree.t()) :: MingaEditor.State.t()
  defp set_file_tree(state, file_tree) do
    %{state | workspace: SessionState.set_file_tree(state.workspace, file_tree)}
  end

  @spec picker_modal(MingaEditor.UI.Picker.Item.t()) :: term()
  defp picker_modal(item) do
    picker = Picker.new([item], title: "Files")

    {:picker,
     %{
       picker_ui: %PickerState{
         picker: picker,
         source: FileSource
       }
     }}
  end

  @spec build_preview_context(term(), MingaEditor.State.t()) ::
          MingaEditor.Frontend.Emit.Context.t()
  defp build_preview_context(modal, state) do
    ctx = MingaEditor.Frontend.Emit.Context.from_editor_state(state)
    frame = %{ctx.intent.frame | shell_state: %{modal: modal}}
    %{ctx | intent: %{ctx.intent | frame: frame}}
  end

  @spec open_single_picker(MingaEditor.State.t(), MingaEditor.UI.Picker.Item.t()) ::
          MingaEditor.State.t()
  defp open_single_picker(state, item) do
    picker_state = %PickerState{
      picker: Picker.new([item], title: "Files"),
      source: FileSource,
      restore: MingaEditor.UI.Picker.Source.capture_origin(state)
    }

    ModalWorkflow.open(state, {:picker, PickerPayload.new(picker_state)})
  end

  @spec open_match_picker(MingaEditor.State.t(), [MingaEditor.UI.Picker.Item.t()]) ::
          MingaEditor.State.t()
  defp open_match_picker(state, items) do
    picker =
      items
      |> Picker.new(title: "Files")

    picker_state =
      %PickerState{
        picker: picker,
        source: FileSource,
        restore: MingaEditor.UI.Picker.Source.capture_origin(state)
      }
      |> PickerState.begin_query_session()

    ModalWorkflow.open(state, {:picker, PickerPayload.new(picker_state)})
  end

  @spec opened_paths(MingaEditor.State.t(), MingaEditor.State.t()) :: [String.t()]
  defp opened_paths(result_state, initial_state) do
    initial_buffers = MapSet.new(initial_state.workspace.buffers.list)

    result_state.workspace.buffers.list
    |> Enum.reject(&MapSet.member?(initial_buffers, &1))
    |> Enum.map(&Minga.Buffer.file_path/1)
  end
end
