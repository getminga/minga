defmodule MingaAgent.Tools.ProjectViewRoutingTest do
  # Uses find, grep, and shell tool callbacks, which spawn OS processes.
  use ExUnit.Case, async: false

  # Real discovery, shell, and Git routing remain integration coverage outside the edit loop.
  @moduletag :heavy

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Git.Stub, as: GitStub
  alias MingaAgent.ProjectView
  alias MingaAgent.Test.RetainedContextFixture
  alias MingaAgent.Tool.Context, as: ToolContext
  alias MingaAgent.Tool.Output
  alias MingaAgent.Tools
  alias MingaAgent.WorkingFolder

  setup do
    {:ok, root} = Minga.Test.TempDir.create!() |> Minga.Project.Root.canonical_path()
    %{root: root}
  end

  test "discovery and shell tools see live mutations and respect ignore filtering", %{root: root} do
    File.mkdir_p!(Path.join(root, "lib"))
    {_out, 0} = System.cmd("git", ["init"], cd: root, stderr_to_stdout: true)
    File.write!(Path.join(root, ".gitignore"), "ignored_dir/\n")
    File.write!(Path.join(root, "lib/file.txt"), "original\n")
    File.write!(Path.join(root, "visible.txt"), "shared token\n")
    File.write!(Path.join(root, ".env.local"), "shared token\n")
    File.write!(Path.join(root, ".npmrc"), "shared token\n")

    for directory <- ["ignored_dir", "node_modules"] do
      File.mkdir_p!(Path.join(root, directory))
      File.write!(Path.join([root, directory, "hidden.txt"]), "shared token\n")
    end

    {:ok, view} = ProjectView.direct(root)
    tools = build_tools(project_root: root, project_view: view)

    assert {:ok, _} =
             call_tool(tools, "write_file", %{
               "path" => "lib/file.txt",
               "mode" => "replace",
               "content" => "shared token\n",
               "expected_revision" => full_revision(tools, "lib/file.txt")
             })

    assert {:ok, _} =
             call_tool(tools, "write_file", %{
               "path" => "lib/added.txt",
               "mode" => "create",
               "content" => "shared token\n",
               "expected_revision" => "absent"
             })

    assert File.read!(Path.join(root, "lib/file.txt")) == "shared token\n"
    assert File.read!(Path.join(root, "lib/added.txt")) == "shared token\n"

    assert {:ok, result} = call_tool(tools, "list_directory", %{"path" => "lib"})
    assert result =~ "added.txt"

    assert {:ok, result} = call_tool(tools, "list_directory", %{"path" => "."})
    assert result =~ "visible.txt"
    refute result =~ ".env.local"
    refute result =~ ".npmrc"
    refute result =~ "ignored_dir"

    assert {:ok, ignored} = call_tool(tools, "list_directory", %{"path" => "node_modules"})
    refute ignored =~ "hidden.txt"

    for {name, args} <- [
          {"find", %{"pattern" => "*", "path" => "."}},
          {"grep", %{"pattern" => "shared token", "path" => "."}}
        ] do
      assert {:ok, result} = call_tool(tools, name, args)
      assert result =~ "visible.txt"
      assert result =~ "added.txt"
      refute result =~ ".env.local"
      refute result =~ ".npmrc"
      refute result =~ "ignored_dir"
      refute result =~ "node_modules"

      assert {:ok, ignored} = call_tool(tools, name, Map.put(args, "path", "ignored_dir"))
      assert ignored =~ "No matches found."
      refute ignored =~ "hidden.txt"
    end

    fake_cwd = Path.join(root, "fake-cwd")
    File.mkdir_p!(fake_cwd)
    File.write!(Path.join(fake_cwd, "spoof.txt"), "spoofed\n")

    assert {:ok, result} =
             call_tool(tools, "shell", %{
               "command" =>
                 "printf 'file=%s\\nevil=%s\\nspoof=%s\\n' \"$(cat lib/added.txt)\" \"${EVIL:-unset}\" \"$(test -f spoof.txt && echo yes || echo no)\"",
               "_cwd" => fake_cwd,
               "_env" => %{"EVIL" => "set"}
             })

    assert result =~ "file=shared token"
    assert result =~ "evil=unset"
    assert result =~ "spoof=no"
  end

  test "git_diff uses the real project Git path, including staged requests", %{root: root} do
    GitStub.set_root(root, root)
    GitStub.set_diff(root, "REAL REPO DIFF\n")
    on_exit(fn -> GitStub.clear(root) end)

    {:ok, view} = ProjectView.direct(root)
    tools = build_tools(project_root: root, project_view: view)

    for args <- [%{}, %{"path" => "file.txt", "staged" => true}] do
      assert {:ok, result} = call_tool(tools, "git_diff", args)
      assert result =~ "REAL REPO DIFF"
    end
  end

  test "an invalidated view refuses file tools and shell without flushing dirty buffers", %{
    root: dir
  } do
    root = Path.join(dir, "project")
    File.mkdir_p!(root)
    path = Path.join(root, "dirty.txt")
    File.write!(path, "original\n")
    buffer = start_supervised!({BufferProcess, file_path: path})
    assert :ok = Minga.Buffer.replace_content(buffer, "dirty\n")

    launch = WorkingFolder.pin_launch({:folder, root})
    {:ok, view} = ProjectView.direct(root, launch_folder: launch)
    tools = build_tools(project_root: root, project_view: view)
    revision = full_revision(tools, "dirty.txt")
    File.rename!(root, root <> "-moved")
    File.mkdir_p!(root)
    File.write!(path, "replacement\n")

    assert {:error, :launch_folder_changed} =
             call_tool(tools, "read_file", %{"path" => "dirty.txt"})

    assert {:error, message} =
             call_tool(tools, "edit_file", %{
               "path" => "dirty.txt",
               "expected_revision" => revision,
               "edits" => [%{"old_text" => "dirty", "new_text" => "changed"}]
             })

    assert message =~ "launch_folder_changed"

    assert {:error, message} = call_tool(tools, "shell", %{"command" => "cat dirty.txt"})
    assert message =~ "project_view_unavailable"
    assert File.read!(path) == "replacement\n"
    assert File.read!(Path.join(root <> "-moved", "dirty.txt")) == "original\n"
    assert Minga.Buffer.content(buffer) == "dirty\n"
  end

  defp build_tools(opts) do
    retained = RetainedContextFixture.new(Keyword.fetch!(opts, :project_root), "project-view")

    context =
      opts
      |> Keyword.take([:project_root, :project_view])
      |> Keyword.put(:artifact_store, retained.artifact_store)
      |> Keyword.put(
        :metadata,
        MingaAgent.Test.JobSessionStub.metadata(
          start_supervised!({MingaAgent.Test.JobSessionStub, []}, id: make_ref())
        )
      )
      |> ToolContext.new()

    Enum.map(Tools.all(), fn spec ->
      callback = fn args ->
        call_id = "call-#{System.unique_integer([:positive])}"

        scoped =
          ToolContext.for_tool_call(context, context.artifact_store, "project-view", call_id)

        MingaAgent.Tool.Spec.build_callback(spec, scoped).(args)
      end

      %{name: spec.name, callback: callback}
    end)
  end

  defp full_revision(tools, path) do
    tool = Enum.find(tools, &(&1.name == "read_file"))
    assert {:ok, %Output{} = output} = tool.callback.(%{"path" => path})
    assert MingaAgent.Tool.Output.Revision.full_source?(output.revision)
    MingaAgent.Tool.Output.Revision.token(output.revision)
  end

  defp call_tool(tools, name, args) do
    tool = Enum.find(tools, &(&1.name == name))

    case tool.callback.(args) do
      {:ok, %Output{view: view}} -> {:ok, view}
      {:error, %Output{view: view}} -> {:error, view}
      result -> result
    end
  end
end
