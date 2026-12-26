defmodule MingaEditor.Input.WhichKeyCUATest do
  @moduledoc """
  The CUA space leader names its own prefix, so which-key shows the group's sections and counts and Backspace goes back up, the same as in Vim.
  """

  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Config.Options
  alias MingaEditor.FocusOwner
  alias MingaEditor.RenderModel.UI.WhichKeyBuilder
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.State.WhichKey

  @moduletag :tmp_dir

  setup %{tmp_dir: dir} do
    path = Path.join(dir, "cua.txt")
    File.write!(path, "text")
    options = start_supervised!(Supervisor.child_spec({Options, name: nil}, id: make_ref()))

    ctx =
      start_editor("text",
        file_path: path,
        project_root: dir,
        editing_model: :cua,
        options_server: options
      )

    %{ctx: ctx, options: options}
  end

  test "a SPC a chord opens SPC › a Agent with its sections; Backspace goes up to SPC, then closes",
       %{ctx: ctx} do
    send_gui_action_sync(ctx, {:space_leader_gesture, :begin})
    send_gui_action_sync(ctx, {:space_leader_gesture, {:chord, ?a, 0}})

    whichkey = whichkey(ctx)
    assert whichkey.prefix_keys == ["SPC", "a"]
    assert whichkey.labels == ["Leader", "Agent"]

    model = WhichKeyBuilder.build(%{whichkey | show: true})
    assert model.path == "SPC a"

    assert model.entries |> Enum.map(& &1.section) |> Enum.dedup() ==
             ["Agents", "Agent", "Changes", "More"]

    send_keys_sync(ctx, "<BS>")
    assert whichkey(ctx).prefix_keys == ["SPC"]
    assert buffer_content(ctx) == "text"

    send_keys_sync(ctx, "<BS>")
    assert whichkey(ctx).node == nil
    assert buffer_content(ctx) == "text"
  end

  test "over a picker, a typed key and Backspace edit the query and close the picker's keys", %{
    ctx: ctx
  } do
    send_gui_action_sync(ctx, {:execute_command, "find_file"})
    assert picker_open?(ctx)

    send_gui_action_sync(ctx, {:execute_command, "which_key_open"})
    assert WhichKey.path(whichkey(ctx)) == "Picker"
    send_keys_sync(ctx, "x")
    assert whichkey(ctx).node == nil
    assert String.ends_with?(picker_state(ctx).query, "x")

    send_gui_action_sync(ctx, {:execute_command, "which_key_open"})
    send_keys_sync(ctx, "<BS>")
    assert whichkey(ctx).node == nil
    assert picker_open?(ctx)
    refute String.ends_with?(picker_state(ctx).query, "x")
  end

  test "over a picker, ↩ reaches the picker and opens the selection", %{ctx: ctx, tmp_dir: dir} do
    other_path = Path.join(dir, "other.txt")
    File.write!(other_path, "other")
    :ok = MingaEditor.open_file(ctx.editor, other_path)
    assert active_content(ctx) == "other"

    send_gui_action_sync(ctx, {:execute_command, "buffer_list"})
    await_picker_fetch(ctx)
    send_keys_sync(ctx, "cua.txt")
    send_gui_action_sync(ctx, {:execute_command, "which_key_open"})
    assert WhichKey.path(whichkey(ctx)) == "Picker"

    send_keys_sync(ctx, "<CR>")

    assert whichkey(ctx).node == nil
    refute picker_open?(ctx)
    assert active_content(ctx) == "text"
  end

  test "modeline Search in buffer owns keys and committed text until confirm or cancel", %{
    ctx: ctx,
    options: options
  } do
    {:ok, _} = Options.set(options, :space_leader, :off)
    for _ <- 1..3, do: send_key_sync(ctx, 57_351)
    assert buffer_cursor(ctx) == {0, 3}

    open_buffer_search(ctx)
    send_keys_sync(ctx, "te")
    assert minibuffer(ctx) == "/te"
    assert buffer_cursor(ctx) == {0, 0}

    send_gui_action_sync(ctx, {:text_commit, :ordered, "xz"})
    assert minibuffer(ctx) =~ "/texz"
    assert minibuffer(ctx) =~ "no matches in this buffer"
    assert buffer_content(ctx) == "text"
    send_keys_sync(ctx, "<CR>")

    assert editor_mode(ctx) == :normal
    assert notice_message(ctx) == "No matches for “texz” in this buffer"
    assert FocusOwner.document_keyboard?(editor_state(ctx))
    assert buffer_cursor(ctx) == {0, 3}
    assert buffer_content(ctx) == "text"

    # Click the notice's exact authored action, with no leader shortcut in this profile.
    assert [%{id: action, label: "search the project", key: ""}] =
             MingaEditor.StatusBar.Data.notice_actions(editor_state(ctx))

    send_gui_action_sync(ctx, {:execute_command, action})
    assert FocusOwner.derive(editor_state(ctx)).surface == :picker

    assert {:picker, %{picker_ui: %{picker: %{query: "texz"}}}} =
             editor_state(ctx).shell_runtime.state.modal

    send_keys_sync(ctx, "<Esc>")
    assert buffer_cursor(ctx) == {0, 3}
    assert buffer_content(ctx) == "text"

    open_buffer_search(ctx)
    send_gui_action_sync(ctx, {:text_commit, :ordered, "te"})
    assert buffer_cursor(ctx) == {0, 0}
    send_keys_sync(ctx, "<Esc>")
    assert editor_mode(ctx) == :normal
    assert FocusOwner.document_keyboard?(editor_state(ctx))
    assert buffer_cursor(ctx) == {0, 3}
    assert buffer_content(ctx) == "text"

    open_buffer_search(ctx)
    send_keys_sync(ctx, "te<CR>")
    assert editor_mode(ctx) == :normal
    assert buffer_cursor(ctx) == {0, 0}
    assert buffer_content(ctx) == "text"
    send_keys_sync(ctx, "/")
    send_gui_action_sync(ctx, {:text_commit, :ordered, "a"})
    assert buffer_content(ctx) == "/atext"
  end

  test "CUA interrupts restore a previewed search caret and Ctrl-C still copies source selection",
       %{ctx: ctx} do
    for _ <- 1..3, do: send_key_sync(ctx, 57_351)

    for key <- [?g, ?c] do
      open_buffer_search(ctx)
      send_keys_sync(ctx, "te")
      assert buffer_cursor(ctx) == {0, 0}
      send_key_sync(ctx, key, 2)

      assert editor_mode(ctx) == :normal
      assert FocusOwner.document_keyboard?(editor_state(ctx))
      assert buffer_cursor(ctx) == {0, 3}
      assert buffer_content(ctx) == "text"
    end

    send_key_sync(ctx, ?a, 2)
    send_key_sync(ctx, ?c, 2)
    assert editor_mode(ctx) == :visual

    assert MingaEditor.State.Registers.get(editor_state(ctx).workspace.editing.reg, "") ==
             {"text\n", :linewise}

    assert buffer_content(ctx) == "text"
  end

  for {finish, expected} <- [
        {"a", "new old\nnew new"},
        {"q", "new old\nold old"},
        {"<Esc>", "new old\nold old"}
      ] do
    test "Search and replace confirmation owns CUA answers through #{finish}", %{ctx: ctx} do
      source = "old old\nold old"
      assert :ok = Minga.Buffer.replace_content(ctx.buffer, source)
      open_search_command(ctx, ?r)
      assert editor_mode(ctx) == :command
      assert minibuffer(ctx) == ":%s/"
      send_keys_sync(ctx, "old/new/gc<CR>")

      assert editor_mode(ctx) == :substitute_confirm
      refute FocusOwner.document_keyboard?(editor_state(ctx))
      assert minibuffer(ctx) =~ "1 of 4"
      send_keys_sync(ctx, "x ")
      assert minibuffer(ctx) =~ "1 of 4"
      assert buffer_content(ctx) == source

      send_gui_action_sync(ctx, {:text_commit, :ordered, "y"})
      assert minibuffer(ctx) =~ "2 of 4"
      send_keys_sync(ctx, "n")
      assert minibuffer(ctx) =~ "3 of 4"
      assert buffer_content(ctx) == source

      send_keys_sync(ctx, unquote(finish))
      assert editor_mode(ctx) == :normal
      assert FocusOwner.document_keyboard?(editor_state(ctx))
      assert buffer_content(ctx) == unquote(expected)
    end
  end

  defp open_buffer_search(ctx) do
    open_search_command(ctx, ?s)
    state = editor_state(ctx)
    assert whichkey(ctx).node == nil
    assert editor_mode(ctx) == :search
    assert %{responder: :editor_view} = FocusOwner.derive(state)
    refute FocusOwner.document_keyboard?(state)
    assert minibuffer(ctx) == "/"
  end

  defp open_search_command(ctx, key) do
    send_gui_action_sync(ctx, {:execute_command, "which_key_open"})
    send_gui_action_sync(ctx, {:which_key_press, "SPC", ?s, 0})
    send_gui_action_sync(ctx, {:which_key_press, "SPC s", key, 0})
  end

  defp whichkey(ctx), do: Runtime.state(editor_state(ctx).shell_runtime).whichkey
end
