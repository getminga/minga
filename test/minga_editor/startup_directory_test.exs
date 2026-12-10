defmodule MingaEditor.StartupDirectoryTest do
  @moduledoc """
  `minga <dir>` at a subdirectory of a project opens the project (its root is the nearest marker above) with the file finder already narrowed to that subdirectory (#4057, #4056 AC3). Retired startup choices are named in `*Messages*`.
  """

  # The legacy-path regression gives startup a private XDG data directory.
  use Minga.Test.EditorCase, async: false

  alias MingaEditor.Startup

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    root = Path.join(dir, "project")
    File.mkdir_p!(Path.join(root, "lib/agent"))
    File.write!(Path.join(root, "mix.exs"), "defmodule P.MixProject do\nend\n")
    File.write!(Path.join(root, "lib/agent/session.ex"), "session\n")
    %{root: root}
  end

  test "a subdirectory start opens the file finder narrowed to that subdirectory", ctx do
    editor =
      start_editor("",
        empty: true,
        project_root: ctx.root,
        startup_directory: Path.join(ctx.root, "lib/agent"),
        rendering: :disabled
      )

    assert picker_state(editor).query == "lib/agent/"
  end

  test "the project root itself opens no finder", ctx do
    editor =
      start_editor("",
        empty: true,
        project_root: ctx.root,
        startup_directory: ctx.root,
        rendering: :disabled
      )

    assert picker_state(editor) == nil
  end

  test "each ignored startup flag gets one line in *Messages*" do
    assert [editor_note, context_note] =
             Startup.retired_startup_notes(["--editor", "--no-context"])

    assert editor_note =~ "--editor is no longer needed"
    assert context_note =~ "--no-context is no longer needed"
    assert Startup.retired_startup_notes([]) == []
  end

  test "startup names legacy staged work once without applying or deleting it", %{
    tmp_dir: dir,
    root: root
  } do
    previous_data_home = System.get_env("XDG_DATA_HOME")

    on_exit(fn ->
      if previous_data_home,
        # The editor reads XDG_DATA_HOME at startup with no injected path; the test sets it and restores it on exit.
        # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
        do: System.put_env("XDG_DATA_HOME", previous_data_home),
        # The editor reads XDG_DATA_HOME at startup with no injected path; the test sets it and restores it on exit.
        # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
        else: System.delete_env("XDG_DATA_HOME")
    end)

    # The editor reads XDG_DATA_HOME at startup with no injected path; the test sets it and restores it on exit.
    # credo:disable-for-next-line Minga.Credo.NoGlobalStateInTestCheck
    System.put_env("XDG_DATA_HOME", dir)
    store = Path.join(dir, "minga/staged_drafts")
    relative = "review.txt"
    file = Path.join(root, relative)
    File.write!(file, "original\n")

    draft = Path.join(store, "project/view/path.json")
    File.mkdir_p!(Path.dirname(draft))

    saved_bytes =
      JSON.encode!(%{
        "format" => "minga-staged-draft",
        "version" => 1,
        "project_root" => Base.encode64(root),
        "view_id" => Base.encode64("old-view"),
        "workspace_id" => 1,
        "path" => Base.encode64(relative),
        "base" => Base.encode64("original\n"),
        "base_sha256" => :crypto.hash(:sha256, "original\n") |> Base.encode16(case: :lower),
        "deleted" => false,
        "content" => Base.encode64("staged\n")
      })

    File.write!(draft, saved_bytes)

    ctx = start_editor("original\n", file_path: file, project_root: root, rendering: :disabled)
    send(ctx.editor, {:minga_input, {:ready, ctx.width, ctx.height}})

    messages = editor_state(ctx).render.message_store.rows |> :gb_trees.values()

    assert [%{text: text}] =
             Enum.filter(
               messages,
               &String.starts_with?(&1.text, "Staged edits from an older Minga")
             )

    assert text =~ store
    assert buffer_content(ctx) == "original\n"
    assert File.read!(file) == "original\n"
    assert File.read!(draft) == saved_bytes
  end
end
