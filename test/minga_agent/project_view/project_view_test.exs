defmodule MingaAgent.ProjectViewTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer.FileMutation
  alias MingaAgent.ProjectView

  @moduletag :tmp_dir

  describe "reads through symlinks" do
    setup %{tmp_dir: dir} do
      project = Path.join(dir, "project")
      outside = Path.join(dir, "outside")
      seed_project(project)
      File.mkdir_p!(outside)
      File.write!(Path.join(outside, "secret.txt"), "outside\n")
      {:ok, view} = ProjectView.direct(project)
      %{project: project, outside: outside, view: view}
    end

    test "refuses to read a file through a symlink that leaves the project", %{
      project: project,
      outside: outside,
      view: view
    } do
      File.ln_s!(outside, Path.join(project, "vendor"))
      File.ln_s!(Path.join(outside, "secret.txt"), Path.join(project, "secret.txt"))

      assert ProjectView.read_file(view, "vendor/secret.txt") ==
               {:error, :outside_project_root}

      assert ProjectView.read_file(view, "secret.txt") ==
               {:error, :outside_project_root}
    end

    test "reads a file through a symlink that stays inside the project", %{
      project: project,
      view: view
    } do
      File.ln_s!(Path.join(project, "lib"), Path.join(project, "alias"))

      assert ProjectView.read_file(view, "alias/a.txt") ==
               ProjectView.read_file(view, "lib/a.txt")

      assert {:ok, _content} = ProjectView.read_file(view, "alias/a.txt")
    end
  end

  describe "writes through symlinks" do
    setup %{tmp_dir: dir} do
      project = Path.join(dir, "project")
      outside = Path.join(dir, "outside")
      seed_project(project)
      File.mkdir_p!(outside)
      File.write!(Path.join(outside, "secret.txt"), "outside\n")
      {:ok, view} = ProjectView.direct(project)
      %{project: project, outside: outside, view: view}
    end

    test "refuses to write or delete through a directory symlink that leaves the project", %{
      project: project,
      outside: outside,
      view: view
    } do
      File.ln_s!(outside, Path.join(project, "vendor"))

      assert {:error, :outside_project_root} =
               mutate(view, "vendor/secret.txt", "outside\n", {:replace, "agent\n"})

      assert {:error, :outside_project_root} =
               ProjectView.conditional_mutate(
                 view,
                 "vendor/new.txt",
                 :absent,
                 {:create, "agent\n"}
               )

      assert {:error, :outside_project_root} =
               mutate(view, "vendor/secret.txt", "outside\n", :delete)

      assert File.read!(Path.join(outside, "secret.txt")) == "outside\n"
      refute File.exists?(Path.join(outside, "new.txt"))
    end

    test "refuses to write or delete through a final symlink that leaves the project", %{
      project: project,
      outside: outside,
      view: view
    } do
      link = Path.join(project, "secret.txt")
      File.ln_s!(Path.join(outside, "secret.txt"), link)

      assert {:error, :outside_project_root} =
               mutate(view, "secret.txt", "outside\n", {:replace, "agent\n"})

      assert {:error, :outside_project_root} = mutate(view, "secret.txt", "outside\n", :delete)

      assert File.read!(Path.join(outside, "secret.txt")) == "outside\n"
      assert {:ok, %File.Stat{type: :symlink}} = File.lstat(link)
    end

    test "replaces a hard-linked file instead of writing through to the outside file", %{
      project: project,
      outside: outside,
      view: view
    } do
      linked = Path.join(project, "linked.txt")
      File.ln!(Path.join(outside, "secret.txt"), linked)

      assert {:ok, _receipt} = mutate(view, "linked.txt", "outside\n", {:replace, "agent\n"})

      assert File.read!(linked) == "agent\n"
      assert File.read!(Path.join(outside, "secret.txt")) == "outside\n"
    end

    test "writes and deletes through symlinks that stay inside the project", %{
      project: project,
      view: view
    } do
      File.ln_s!(Path.join(project, "lib"), Path.join(project, "alias"))
      File.ln_s!("lib/a.txt", Path.join(project, "a_link.txt"))

      assert {:ok, _receipt} =
               ProjectView.conditional_mutate(
                 view,
                 "alias/new.txt",
                 :absent,
                 {:create, "aliased\n"}
               )

      assert {:ok, _receipt} = mutate(view, "a_link.txt", "one\n", {:replace, "linked\n"})
      assert File.read!(Path.join(project, "lib/new.txt")) == "aliased\n"
      assert File.read!(Path.join(project, "lib/a.txt")) == "linked\n"

      assert {:ok, _receipt} = mutate(view, "a_link.txt", "linked\n", :delete)
      assert {:error, :enoent} = File.lstat(Path.join(project, "a_link.txt"))
      assert File.read!(Path.join(project, "lib/a.txt")) == "linked\n"
    end
  end

  describe "active?/1" do
    test "reports a removed project root inactive without recreating it", %{tmp_dir: dir} do
      project = Path.join(dir, "project")
      seed_project(project)
      {:ok, view} = ProjectView.direct(project)
      assert ProjectView.active?(view)

      File.rm_rf!(project)

      refute ProjectView.active?(view)
      assert {:error, :launch_folder_changed} = ProjectView.prepare_working_dir(view)

      assert {:error, :launch_folder_changed} =
               ProjectView.conditional_mutate(view, "file.txt", :absent, {:create, "new"})

      refute File.exists?(project)
    end
  end

  describe "live file access" do
    test "reads and lists the project using logical relative paths", %{tmp_dir: dir} do
      seed_project(dir)
      {:ok, view} = ProjectView.direct(dir)

      assert view.project_root == Path.expand(dir)
      assert ProjectView.working_dir(view) == Path.expand(dir)
      assert ProjectView.command_env(view) == []

      assert {:ok, "one\n"} = ProjectView.read_file(view, "lib/a.txt")
      assert {:ok, entries} = ProjectView.list_directory(view, "lib")
      assert %{name: "a.txt", type: :file} in entries
    end
  end

  test "conditional edits reject stale revisions and do not commit partially successful edits", %{
    tmp_dir: dir
  } do
    seed_project(dir)
    {:ok, view} = ProjectView.direct(dir)
    path = Path.join(dir, "lib/a.txt")

    assert {:error, :stale_revision} =
             mutate(view, "lib/a.txt", "stale\n", {:replace, "lost"})

    assert {:error, {:edit_failed, 2, :not_found}} =
             mutate(view, "lib/a.txt", "one\n", {:edit, [{"one", "ONE"}, {"missing", "bad"}]})

    assert File.read!(path) == "one\n"
    assert {:ok, "one\n"} = ProjectView.read_file(view, "lib/a.txt")
  end

  test "a live replacement preserves executable permissions", %{tmp_dir: dir} do
    path = Path.join(dir, "script.sh")
    File.write!(path, "#!/bin/sh\n")
    File.chmod!(path, 0o755)
    mode = File.stat!(path).mode
    {:ok, view} = ProjectView.direct(dir)

    assert {:ok, _receipt} =
             mutate(view, "script.sh", "#!/bin/sh\n", {:replace, "#!/bin/sh\nexit 0\n"})

    assert File.read!(path) == "#!/bin/sh\nexit 0\n"
    assert File.stat!(path).mode == mode
  end

  describe "path validation" do
    test "rejects absolute paths and traversal", %{tmp_dir: dir} do
      seed_project(dir)
      {:ok, view} = ProjectView.direct(dir)

      assert {:error, :path_traversal} = ProjectView.read_file(view, "/etc/passwd")
      assert {:error, :path_traversal} = ProjectView.read_file(view, "../outside")
      assert {:error, :invalid_path} = ProjectView.read_file(view, "")
      assert {:ok, _entries} = ProjectView.list_directory(view, ".")
    end

    test "former tombstone suffix is an ordinary filename", %{tmp_dir: dir} do
      seed_project(dir)
      {:ok, view} = ProjectView.direct(dir)
      path = "ghost.__changeset_deleted__"

      assert {:ok, _receipt} =
               ProjectView.conditional_mutate(view, path, :absent, {:create, "ordinary"})

      assert {:ok, "ordinary"} = ProjectView.read_file(view, path)
      assert {:ok, _receipt} = mutate(view, path, "ordinary", :delete)
      refute File.exists?(Path.join(dir, path))
    end
  end

  defp mutate(view, path, before, operation) do
    revision =
      FileMutation.revision(before, nil, {:project_view, Path.join(view.project_root, path)})

    ProjectView.conditional_mutate(view, path, revision, operation)
  end

  defp seed_project(dir) do
    File.mkdir_p!(Path.join(dir, "lib"))
    File.write!(Path.join(dir, "lib/a.txt"), "one\n")
    File.write!(Path.join(dir, "README.md"), "readme\n")
  end
end
