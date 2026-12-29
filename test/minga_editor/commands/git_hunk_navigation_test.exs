defmodule MingaEditor.Commands.GitHunkNavigationTest do
  # Registers buffer-to-Git.Buffer mappings in the global Git.Tracker table.
  use Minga.Test.EditorCase, async: false, rendering: :disabled

  alias Minga.Buffer
  alias Minga.Command.Registry
  alias Minga.Git.Buffer, as: GitBuffer
  alias Minga.Git.Stub
  alias Minga.Git.Tracker

  @moduletag :tmp_dir

  test "bracket keys move between modified Git hunks and reset the cursor column", %{
    tmp_dir: root
  } do
    relative = "sample.txt"
    base = "line 0\nline 1\nline 2\nline 3\nline 4\nline 5\nline 6\nline 7"
    current = "line 0\nchanged 1\nline 2\nline 3\nline 4\nline 5\nchanged 6\nline 7"
    ctx = start_tracked_editor(root, relative, base, current)

    :ok = Buffer.move_to(ctx.buffer, {0, 4})

    send_keys_sync(ctx, "]d")
    assert buffer_cursor(ctx) == {1, 0}
    send_keys_sync(ctx, "]c")
    assert buffer_cursor(ctx) == {6, 0}
    send_keys_sync(ctx, "]d")
    assert buffer_cursor(ctx) == {6, 0}

    send_keys_sync(ctx, "[c")
    assert buffer_cursor(ctx) == {1, 0}
    send_keys_sync(ctx, "[d")
    assert buffer_cursor(ctx) == {1, 0}
    send_keys_sync(ctx, "]c")
    assert buffer_cursor(ctx) == {6, 0}
    send_keys_sync(ctx, "[d")
    assert buffer_cursor(ctx) == {1, 0}
  end

  test "deleted hunks anchor on the line above the deletion", %{tmp_dir: root} do
    relative = "deleted.txt"
    base = "first\nbefore\ndeleted\nkeep\nold"
    current = "first\nbefore\nkeep\nnew"
    ctx = start_tracked_editor(root, relative, base, current)

    send_keys_sync(ctx, "]d")
    assert buffer_cursor(ctx) == {1, 0}
    send_keys_sync(ctx, "]d")
    assert buffer_cursor(ctx) == {3, 0}
    send_keys_sync(ctx, "[d")
    assert buffer_cursor(ctx) == {1, 0}
  end

  test "clean and untracked buffers leave the cursor in place", %{tmp_dir: root} do
    relative = "clean.txt"
    content = "first\nsecond"
    ctx = start_editor(content, file_path: Path.join(root, relative))

    send_keys_sync(ctx, "]d")
    assert buffer_cursor(ctx) == {0, 0}

    Stub.set_head(root, relative, content)
    Stub.set_branch(root, "main")
    git = start_git_buffer(root, relative, content)
    Tracker.put_mapping(ctx.buffer, git)
    on_exit(fn -> cleanup_tracking(ctx.buffer, root) end)

    send_keys_sync(ctx, "]c")
    assert buffer_cursor(ctx) == {0, 0}
  end

  test "a registered extension command keeps precedence over the core fallback", %{tmp_dir: root} do
    relative = "extension.txt"
    base = "line 0\nline 1\nline 2"
    current = "line 0\nchanged 1\nline 2"
    ctx = start_tracked_editor(root, relative, base, current)
    registry = editor_state(ctx).interaction.command_registry

    :ok =
      Registry.register(
        registry,
        {:extension, :git_hunk_test},
        :next_git_hunk,
        "Extension next hunk",
        fn state ->
          :ok = Buffer.move_to(ctx.buffer, {2, 0})
          state
        end
      )

    on_exit(fn -> Registry.unregister_source(registry, {:extension, :git_hunk_test}) end)

    send_keys_sync(ctx, "]d")
    assert buffer_cursor(ctx) == {2, 0}
  end

  defp start_tracked_editor(root, relative, base, current) do
    path = Path.join(root, relative)
    File.write!(path, current)
    Stub.set_head(root, relative, base)
    Stub.set_branch(root, "main")

    ctx = start_editor(current, file_path: path)
    git = start_git_buffer(root, relative, current)
    Tracker.put_mapping(ctx.buffer, git)
    on_exit(fn -> cleanup_tracking(ctx.buffer, root) end)
    ctx
  end

  defp start_git_buffer(root, relative, content) do
    start_supervised!(
      {GitBuffer,
       git_root: root,
       file_path: Path.join(root, relative),
       initial_content: content,
       backend: Stub}
    )
  end

  defp cleanup_tracking(buffer, root) do
    Tracker.remove_mapping(buffer)
    Stub.clear(root)
  end
end
