defmodule MingaAgent.ProjectView.SymlinkBufferOwnerTest do
  @moduledoc false
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias Minga.Buffer.FileMutation
  alias MingaAgent.ProjectView
  alias MingaAgent.Test.RetainedContextFixture
  alias MingaAgent.Tool.Context
  alias MingaAgent.Tool.Output
  alias MingaAgent.Tool.Output.Revision
  alias MingaAgent.Tool.Spec
  alias MingaAgent.Tools

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} = tags do
    root = Path.join(dir, "project")
    File.mkdir_p!(Path.join(root, "lib"))
    real_path = Path.join(root, "lib/real.ex")
    File.write!(real_path, "saved\n")
    File.ln_s!("real.ex", Path.join(root, "lib/link.ex"))
    File.ln_s!("lib", Path.join(root, "linked"))

    view =
      unless tags[:without_project_view] do
        {:ok, direct} = ProjectView.direct(root)
        direct
      end

    artifact_store =
      if tags[:retained_revision] do
        RetainedContextFixture.new(root, "symlink-owner").artifact_store
      end

    owner = self()

    context =
      Context.new(
        project_root: root,
        project_view: view,
        artifact_store: artifact_store,
        metadata: %{
          save_wait_callback: fn path, buffer -> send(owner, {:waiting, path, buffer}) end
        }
      )

    %{root: root, real_path: real_path, context: context}
  end

  for {kind, opened} <- [final: "lib/link.ex", directory: "linked/real.ex"] do
    @opened opened

    @tag retained_revision: kind == :directory
    test "write_file through a #{kind} symlink waits for the open backing buffer to be saved",
         ctx do
      buffer = open_with_unsaved_edit(ctx.root, @opened)
      revision = full_revision(ctx.context, @opened)

      write =
        Task.async(fn ->
          call(ctx.context, "write_file", %{
            "path" => @opened,
            "mode" => "replace",
            "content" => "agent\n",
            "expected_revision" => revision
          })
        end)

      assert_receive {:waiting, @opened, ^buffer}
      assert Buffer.content(buffer) == "saved\nunsaved\n"
      assert File.read!(ctx.real_path) == "saved\n"

      assert :ok = Buffer.save(buffer)
      assert {:ok, _} = Task.await(write, wait_timeout())
      assert Buffer.content(buffer) == "agent\n"
      assert File.read!(ctx.real_path) == "agent\n"
    end

    test "edit_file preserves the unsaved bytes it read through a #{kind} symlink", ctx do
      buffer = open_with_unsaved_edit(ctx.root, @opened)
      edit = Task.async(fn -> edit_unsaved(ctx.context, "edited") end)

      assert_receive {:waiting, "lib/real.ex", ^buffer}
      assert File.read!(ctx.real_path) == "saved\n"

      assert :ok = Buffer.save(buffer)
      assert {:ok, _} = Task.await(edit, wait_timeout())
      assert Buffer.content(buffer) == "saved\nedited\n"
      assert File.read!(ctx.real_path) == "saved\nedited\n"
    end
  end

  test "competing real and alias buffers refuse a baseline until one owner remains", ctx do
    by_link = open_with_unsaved_edit(ctx.root, "lib/link.ex")
    path = "lib/real.ex"
    assert {:ok, "saved\nunsaved\n"} = Context.read_file(ctx.context, path)
    before_duplicate = full_revision(ctx.context, path)
    by_real = start_supervised!({Buffer.Process, file_path: ctx.real_path}, id: :competing_real)
    assert Buffer.content(by_real) == "saved\n"

    for spelling <- [path, "lib/link.ex", "linked/real.ex"] do
      assert {:error, message} = call(ctx.context, "read_file", %{"path" => spelling})
      assert message =~ spelling
      assert message =~ "Close the duplicate buffer and retry."
    end

    assert {:error, message} = edit_unsaved(ctx.context, "edited", before_duplicate)
    assert message =~ "Close the duplicate buffer and retry."
    refute_received {:waiting, _, _}
    assert Buffer.content(by_link) == "saved\nunsaved\n"
    assert File.read!(ctx.real_path) == "saved\n"

    :ok = stop_supervised(:competing_real)
    assert :ok = Buffer.replace_content(by_link, "saved\nunsaved\nextra user text\n", :user)
    assert {:error, message} = edit_unsaved(ctx.context, "edited", before_duplicate)
    assert message =~ "stale revision"
    refute_received {:waiting, _, _}
    assert {:ok, "saved\nunsaved\nextra user text\n"} = Context.read_file(ctx.context, path)

    task = Task.async(fn -> edit_unsaved(ctx.context, "edited") end)
    assert_receive {:waiting, ^path, ^by_link}
    assert File.read!(ctx.real_path) == "saved\n"
    assert :ok = Buffer.save(by_link)
    assert {:ok, _} = Task.await(task, wait_timeout())
    assert File.read!(ctx.real_path) == "saved\nedited\nextra user text\n"
    assert {:ok, "real.ex"} = File.read_link(Path.join(ctx.root, "lib/link.ex"))
  end

  test "opening a second owner during a save wait refuses the parked edit", ctx do
    by_link = open_with_unsaved_edit(ctx.root, "lib/link.ex")
    task = Task.async(fn -> edit_unsaved(ctx.context, "edited") end)
    assert_receive {:waiting, "lib/real.ex", ^by_link}

    start_supervised!({Buffer.Process, file_path: ctx.real_path}, id: :competing_real)
    assert :ok = Buffer.save(by_link)
    assert {:error, message} = Task.await(task, wait_timeout())
    assert message =~ "Close the duplicate buffer and retry."
    assert File.read!(ctx.real_path) == "saved\nunsaved\n"
    assert Buffer.content(by_link) == "saved\nunsaved\n"
  end

  @tag :without_project_view
  @tag :retained_revision
  test "without a project view, edit_file reaches a buffer opened through a symlink", ctx do
    buffer = open_with_unsaved_edit(ctx.root, "lib/link.ex")
    edit = Task.async(fn -> edit_unsaved(ctx.context, "via buffer") end)
    assert_receive {:waiting, "lib/real.ex", ^buffer}
    assert Buffer.content(buffer) == "saved\nunsaved\n"
    assert File.read!(ctx.real_path) == "saved\n"

    # Once saved, the edit goes through the buffer to the real file, and the link stays a link.
    assert :ok = Buffer.save(buffer)
    assert {:ok, _} = Task.await(edit, wait_timeout())
    assert Buffer.content(buffer) == "saved\nvia buffer\n"
    assert File.read!(ctx.real_path) == "saved\nvia buffer\n"
    assert {:ok, _target} = File.read_link(Path.join(ctx.root, "lib/link.ex"))
  end

  @spec edit_unsaved(Context.t(), String.t()) :: term()
  defp edit_unsaved(context, replacement),
    do: edit_unsaved(context, replacement, full_revision(context, "lib/real.ex"))

  @spec edit_unsaved(Context.t(), String.t(), String.t()) :: term()
  defp edit_unsaved(context, replacement, revision) do
    call(context, "edit_file", %{
      "path" => "lib/real.ex",
      "expected_revision" => revision,
      "edits" => [%{"old_text" => "unsaved", "new_text" => replacement}]
    })
  end

  @spec open_with_unsaved_edit(String.t(), String.t()) :: pid()
  defp open_with_unsaved_edit(root, opened) do
    buffer = start_supervised!({Buffer.Process, file_path: Path.join(root, opened)})
    assert {:ok, 0} = Buffer.set_option(buffer, :auto_save_delay_ms, 0)
    assert :ok = Buffer.replace_content(buffer, "saved\nunsaved\n", :user)
    buffer
  end

  @spec full_revision(Context.t(), String.t()) :: String.t()
  defp full_revision(%Context{artifact_store: nil, router_context: %{project_view: view}}, path) do
    assert {:ok, source} = ProjectView.resolve_source(view, path)
    assert {:ok, bytes} = ProjectView.read_file(view, path)
    FileMutation.revision(bytes, nil, {:project_view, source.source_id})
  end

  defp full_revision(context, path) do
    assert {:ok, %Output{} = output} = call(context, "read_file", %{"path" => path})
    assert Revision.full_source?(output.revision)
    Revision.token(output.revision)
  end

  @spec call(Context.t(), String.t(), map()) :: term()
  defp call(context, name, args) do
    spec = Enum.find(Tools.all(), &(&1.name == name))

    context =
      if context.artifact_store do
        call_id = "call-#{System.unique_integer([:positive])}"
        Context.for_tool_call(context, context.artifact_store, "symlink-owner", call_id)
      else
        context
      end

    Spec.build_callback(spec, context).(args)
  end

  defp wait_timeout, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
end
