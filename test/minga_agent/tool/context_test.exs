defmodule MingaAgent.Tool.ContextTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer.FileMutation
  alias MingaAgent.ProjectView
  alias MingaAgent.Tool.Context
  alias MingaAgent.Tool.Invocation

  @moduletag :tmp_dir

  test "extension-facing accessors preserve successful simple-value contracts", %{tmp_dir: root} do
    {:ok, view} = ProjectView.direct(root)

    context = Context.new(project_root: root, project_view: view)

    assert Context.working_dir(context) == root
    assert Context.command_env(context) == []
  end

  test "extension-facing accessors retain simple defaults when routing fails", %{tmp_dir: root} do
    launch = MingaAgent.WorkingFolder.pin_launch({:folder, root})
    {:ok, view} = ProjectView.direct(root, launch_folder: launch)
    File.rename!(root, root <> "-moved")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root <> "-moved") end)
    context = Context.new(project_root: root, project_view: view)

    assert Context.working_dir(context) == nil
    assert Context.command_env(context) == []
  end

  test "for_tool_call derives the stable delivery capture key" do
    context = Context.new(project_root: "/tmp/project")

    assert %Context{
             artifact_store: store,
             capture_key: {:delivery, "checkpoint-1", "tool-call-2"}
           } = Context.for_tool_call(context, self(), "checkpoint-1", "tool-call-2")

    assert store == self()
    assert context.capture_key == nil
  end

  describe "a bound session invocation attributes its edits to Minga's task and step" do
    test "a live edit of an open buffer is recorded under the author key", %{tmp_dir: root} do
      path = Path.join(root, "live.txt")
      File.write!(path, "one\ntwo\n")
      buffer = start_supervised!({Minga.Buffer.Process, file_path: path})
      {:ok, view} = ProjectView.direct(root)
      session = MingaAgent.Test.NativeProviderFixture.start_provider_subscriber(self(), nil, [])

      context =
        [project_root: root, project_view: view]
        |> Context.new()
        |> Context.bind_session_invocation(session, invocation("call-5"), "task-9")

      {:ok, source} = ProjectView.resolve_source(view, "live.txt")
      expected = FileMutation.revision("one\ntwo\n", nil, {:project_view, source.source_id})

      assert {:ok, _receipt} =
               Context.conditional_mutate(context, path, expected, {:replace, "1\ntwo\n"})

      assert File.read!(path) == "1\ntwo\n"
      assert Minga.Buffer.content(buffer) == "1\ntwo\n"

      assert [{{:minga, "task-9", "call-5"}, _regions}] =
               Minga.Buffer.Process.minga_changes(buffer, "task-9")
    end
  end

  defp invocation(call_id) do
    %Invocation{
      request_id: "request-1",
      checkpoint_id: "checkpoint-1",
      call_id: call_id,
      name: "edit_file",
      arguments: %{}
    }
  end
end
