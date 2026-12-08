defmodule MingaAgent.ToolRouterTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias MingaAgent.ProjectView
  alias MingaAgent.ToolRouter
  alias MingaAgent.WorkingFolder

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    project = Path.join(dir, "project")
    launch_dir = Path.join(dir, "launch")
    File.mkdir_p!(Path.join(project, "lib"))
    File.mkdir_p!(launch_dir)
    path = Path.join(project, "lib/foo.ex")
    File.write!(path, "defmodule Foo do\n  def hello, do: :world\nend\n")
    File.write!(Path.join(launch_dir, "notes.md"), "launch notes\n")
    {:ok, view} = ProjectView.direct(project)
    %{ctx: ToolRouter.context(view), project: project, launch_dir: launch_dir, path: path}
  end

  test "reads the live buffer value rather than the on-disk bytes", %{ctx: ctx, path: path} do
    buffer = start_supervised!({Buffer.Process, file_path: path})
    assert :ok = Buffer.replace_content(buffer, "unsaved text")
    assert ToolRouter.read_file(ctx, path) == {:ok, "unsaved text"}
    assert ToolRouter.read_file(ToolRouter.context(), path) == {:ok, "unsaved text"}
    assert File.read!(path) =~ "defmodule Foo"
  end

  test "without a view, an unopened file is read from disk", %{path: path} do
    assert ToolRouter.read_file(ToolRouter.context(), path) == File.read(path)
  end

  test "relative and absolute paths resolve against the view root", %{ctx: ctx, path: path} do
    assert ToolRouter.read_file(ctx, "lib/foo.ex") == File.read(path)
    assert ToolRouter.read_file(ctx, path) == File.read(path)
  end

  test "absolute paths outside the project and relative escapes are rejected",
       %{ctx: ctx, launch_dir: launch_dir} do
    path = Path.join(launch_dir, "notes.md")
    assert ToolRouter.read_file(ctx, path) == {:error, :path_traversal}
    assert ToolRouter.list_directory(ctx, launch_dir) == {:error, :path_traversal}

    assert ToolRouter.conditional_mutate(ctx, path, :absent, {:create, "x"}) ==
             {:error, :path_traversal}

    assert ToolRouter.read_file(ctx, "../launch/notes.md") == {:error, :path_traversal}
    assert File.read!(path) == "launch notes\n"
  end

  test "no editable owner returns an error, not filesystem passthrough", %{path: path} do
    assert {:error, :editable_view_unavailable} =
             ToolRouter.conditional_mutate(ToolRouter.context(), path, :absent, {:create, "new"})

    assert File.read!(path) =~ "defmodule Foo"
  end

  test "Git metadata cannot be mutated through a live file owner", %{ctx: ctx, project: project} do
    File.mkdir_p!(Path.join(project, ".git"))
    path = Path.join(project, ".git/config")
    File.write!(path, "fixture\n")
    buffer = start_supervised!({Buffer.Process, file_path: path})
    expected = revision(ctx, path)

    for operation <- [{:replace, "new\n"}, {:edit, [{"fixture", "new"}]}, :delete] do
      assert {:error, :git_metadata} =
               ToolRouter.conditional_mutate(ctx, path, expected, operation)
    end

    assert {:error, :git_metadata} =
             ToolRouter.conditional_mutate(
               ctx,
               Path.join(project, ".git/new"),
               :absent,
               {:create, "new"}
             )

    assert Buffer.content(buffer) == "fixture\n"
    assert File.read!(path) == "fixture\n"
  end

  test "a live mutation is visible through directory listings and search paths", %{
    ctx: ctx,
    path: path,
    project: project
  } do
    target = Path.join(project, "lib/new.txt")
    assert {:ok, _} = ToolRouter.conditional_mutate(ctx, target, :absent, {:create, "new\n"})
    assert {:ok, _} = ToolRouter.conditional_mutate(ctx, path, revision(ctx, path), :delete)

    assert {:ok, entries} = ToolRouter.list_directory(ctx, Path.join(project, "lib"))
    assert %{name: "new.txt", type: :file} in entries
    refute Enum.any?(entries, &(&1.name == "foo.ex"))
    assert {:ok, ^target} = ToolRouter.filesystem_path_result(ctx, target)
    assert File.read!(target) == "new\n"
    refute File.exists?(path)
  end

  test "search execution and filtering refer to the real project", %{ctx: ctx, path: path} do
    for context <- [ctx, ToolRouter.context()] do
      assert {:ok, search} = ToolRouter.search_context(context, path)
      assert search.exec_path == path
      assert search.filter_root == path
    end
  end

  test "directory and environment accessors retain their simple and tagged contracts",
       %{ctx: ctx, project: project, path: path} do
    assert ToolRouter.filesystem_path(ctx, path) == path
    assert ToolRouter.filesystem_path_result(ctx, path) == {:ok, path}
    assert ToolRouter.working_dir(ctx) == project
    assert ToolRouter.working_dir_result(ctx) == {:ok, project}
    assert ToolRouter.command_env(ctx) == []
    assert ToolRouter.command_env_result(ctx) == {:ok, []}

    context = ToolRouter.context()
    assert ToolRouter.filesystem_path(context, path) == path
    assert ToolRouter.filesystem_path_result(context, path) == {:ok, path}
    assert ToolRouter.working_dir(context) == nil
    assert ToolRouter.working_dir_result(context) == {:ok, nil}
    assert ToolRouter.command_env(context) == []
    assert ToolRouter.command_env_result(context) == {:ok, []}
  end

  test "a replaced launch folder cannot be read, written, or used for execution", %{
    project: project,
    path: path
  } do
    launch = WorkingFolder.pin_launch({:folder, project})
    {:ok, view} = ProjectView.direct(project, launch_folder: launch)
    ctx = ToolRouter.context(view)
    expected = revision(ctx, path)
    File.rename!(project, project <> "-moved")
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, "replacement")

    assert {:error, :launch_folder_changed} = ToolRouter.read_file(ctx, path)
    assert {:error, :launch_folder_changed} = ToolRouter.list_directory(ctx, project)

    assert {:error, :launch_folder_changed} =
             ToolRouter.conditional_mutate(ctx, path, expected, {:replace, "new"})

    assert File.read!(path) == "replacement"

    assert ToolRouter.filesystem_path(ctx, path) == path
    assert ToolRouter.working_dir(ctx) == nil
    assert ToolRouter.command_env(ctx) == []
    assert {:error, {:project_view_unavailable, _}} = ToolRouter.filesystem_path_result(ctx, path)
    assert {:error, {:project_view_unavailable, _}} = ToolRouter.search_context(ctx, path)
    assert {:error, {:project_view_unavailable, _}} = ToolRouter.working_dir_result(ctx)
    assert {:error, {:project_view_unavailable, _}} = ToolRouter.command_env_result(ctx)
  end

  defp revision(context, path) do
    retained = MingaAgent.Test.RetainedContextFixture.new(Path.dirname(path), "router-revision")

    assert {:ok, output} =
             ToolRouter.capture_file(context, path, retained.artifact_store, retained.capture_key)

    assert MingaAgent.Tool.Output.Revision.full_source?(output.revision)
    MingaAgent.Tool.Output.Revision.token(output.revision)
  end
end
