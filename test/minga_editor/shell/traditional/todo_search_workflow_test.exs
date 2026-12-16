defmodule MingaEditor.Shell.Traditional.TodoSearchWorkflowTest do
  # The workflow reads and mutates the process-global Project workspace.
  use ExUnit.Case, async: false

  alias Minga.Project
  alias Minga.Project.Root
  alias Minga.Test.Call
  alias MingaEditor.Effect.Outcome
  alias MingaEditor.Effect.Request
  alias MingaEditor.EffectScheduler
  alias MingaEditor.Effects.TodoSearch
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.Shell.Traditional.TodoSearchWorkflow
  alias MingaEditor.State.FileTree
  alias MingaEditor.State.ModalOverlay.Conflict

  setup do
    original_workspace = Project.snapshot()

    on_exit(fn ->
      restore_project(original_workspace)
    end)

    :ok
  end

  test "schedules only the active typed Root and ignores the file-tree path" do
    active_path = temporary_root("active")
    stale_file_tree_path = temporary_root("stale-file-tree")
    {:ok, active_root} = Root.directory(active_path)
    active_snapshot = activate_project!(active_root)
    scheduler = start_scheduler()

    state =
      TestHelpers.base_state(effect_scheduler: scheduler)
      |> put_file_tree_root(stale_file_tree_path)
      |> TodoSearchWorkflow.open()

    assert {:picker, %{picker_ui: %{load_status: :loading}}} =
             Runtime.state(state.shell_runtime).modal

    assert_receive {:effect_lifecycle,
                    %Outcome{
                      value: :running,
                      request: %Request{
                        resource: {:todo_search, ^active_root},
                        effect: %TodoSearch{
                          root: ^active_root,
                          activation_id: activation_id
                        }
                      }
                    }}

    assert activation_id == active_snapshot.activation_id
  end

  test "a duplicate open leaves the original scan live and its result fills the picker" do
    path = temporary_root("duplicate")
    File.write!(Path.join(path, "source.ex"), "# TODO keep the first scan\n")
    {:ok, root} = Root.directory(path)
    activate_project!(root)
    scheduler = start_scheduler()

    opened = TodoSearchWorkflow.open(TestHelpers.base_state(effect_scheduler: scheduler))

    assert_receive {:effect_lifecycle,
                    %Outcome{value: :running, request: %Request{handler: TodoSearch} = request}}

    repeated = TodoSearchWorkflow.open(opened)

    refute_received {:effect_lifecycle,
                     %Outcome{value: :running, request: %Request{handler: TodoSearch}}}

    assert_receive {:effect_result, ^scheduler,
                    %Outcome{value: {:completed, _result}, request: ^request} = outcome}

    assert :ok = EffectScheduler.claim(scheduler, outcome)
    assert {ready, ^outcome} = TodoSearch.apply(repeated, outcome)
    :ok = EffectScheduler.finalize(scheduler, outcome)

    assert {:picker, %{picker_ui: %{load_status: :ready, picker: picker}}} =
             Runtime.state(ready.shell_runtime).modal

    assert Enum.any?(picker.items, &(&1.description == "# TODO keep the first scan"))
  end

  test "preemption and cancel stop the active TODO search scan resource" do
    for cancel_fn <- [
          &ModalWorkflow.open(&1, {:conflict, Conflict.new(self(), "conflict.ex")}),
          &MingaEditor.PickerUI.cancel/1
        ] do
      path = temporary_root("cancel-#{System.unique_integer([:positive])}")
      File.write!(Path.join(path, "source.ex"), "# TODO cancelable\n")
      {:ok, root} = Root.directory(path)
      activate_project!(root)
      scheduler = start_scheduler()

      opened = TodoSearchWorkflow.open(TestHelpers.base_state(effect_scheduler: scheduler))

      assert_receive {:effect_lifecycle,
                      %Outcome{
                        value: :running,
                        request: %Request{handler: TodoSearch, resource: {:todo_search, ^root}}
                      }}

      assert EffectScheduler.active?(scheduler, TodoSearch)

      _canceled = cancel_fn.(opened)

      assert_receive {:effect_lifecycle,
                      %Outcome{
                        value: {:canceled, :resource_canceled},
                        request: %Request{handler: TodoSearch, resource: {:todo_search, ^root}}
                      }}

      refute EffectScheduler.active?(scheduler, TodoSearch)
    end
  end

  test "does not reconstruct a Root from the file-tree path when no workspace is active" do
    Project.close()
    _ = Call.state(Project)
    file_tree_path = temporary_root("file-tree-only")
    scheduler = start_scheduler()

    state =
      TestHelpers.base_state(effect_scheduler: scheduler)
      |> put_file_tree_root(file_tree_path)
      |> TodoSearchWorkflow.open()

    assert {:picker, %{picker_ui: %{load_status: {:error, "No directory workspace active"}}}} =
             Runtime.state(state.shell_runtime).modal

    refute_received {:effect_lifecycle, %Outcome{request: %Request{handler: TodoSearch}}}
  end

  @spec activate_project!(Root.t()) :: Minga.Project.WorkspaceSnapshot.t()
  defp activate_project!(%Root{path: path} = root) do
    Minga.Events.subscribe(:project_rebuilt)
    assert {:ok, snapshot} = Project.activate(root)

    if snapshot.rebuilding? do
      assert_receive {:minga_event, :project_rebuilt,
                      %Minga.Events.ProjectRebuiltEvent{root: ^path}}
    end

    snapshot
  end

  @spec start_scheduler() :: pid()
  defp start_scheduler do
    task_supervisor =
      start_supervised!(Supervisor.child_spec({Task.Supervisor, []}, id: make_ref()))

    scheduler =
      start_supervised!(
        Supervisor.child_spec(
          {EffectScheduler, task_supervisor: task_supervisor, observer: self()},
          id: make_ref()
        )
      )

    :ok = EffectScheduler.attach(scheduler, self())
    scheduler
  end

  @spec put_file_tree_root(MingaEditor.State.t(), String.t()) :: MingaEditor.State.t()
  defp put_file_tree_root(state, root_path) do
    file_tree = FileTree.set_project_root(state.workspace.file_tree, root_path)
    %{state | workspace: SessionState.set_file_tree(state.workspace, file_tree)}
  end

  @spec temporary_root(String.t()) :: String.t()
  defp temporary_root(label) do
    path =
      Path.join(
        System.tmp_dir!(),
        "minga-todo-workflow-#{label}-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(path)

    on_exit(fn ->
      Project.remove(path)
      _ = Call.state(Project)
      File.rm_rf(path)
    end)

    path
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
end
