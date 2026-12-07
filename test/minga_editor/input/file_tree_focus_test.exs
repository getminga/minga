defmodule MingaEditor.Input.FileTreeFocusTest do
  @moduledoc """
  Focusing the file tree from a focused Agent composer must leave the composer and Insert mode, whichever path focuses the tree (#3955).
  """

  use Minga.Test.EditorCase, async: true

  alias Minga.Config.Options
  alias MingaEditor.FocusOwner
  alias MingaEditor.Layout
  alias MingaEditor.State.Windows
  alias MingaEditor.State.FileTree, as: FileTreeState
  alias MingaEditor.Shell.Traditional.SidebarWorkflow

  @moduletag :tmp_dir

  # Open and reveal the tree directly from Insert, or walk left through
  # the source pane to a tree that is already visible.
  @entry_points [
    command_open: :unloaded,
    command_reveal: :hidden,
    window_left: :visible
  ]

  for {entry, tree} <- @entry_points do
    test "#{entry} focuses a Normal-mode tree that owns SPC f f instead of the draft", %{
      tmp_dir: dir
    } do
      ctx = open_editor(dir)
      composer_in_insert(ctx, unquote(tree))
      assert %{prompt: "unsent words"} = agent_chat(ctx)

      focus_tree(ctx, unquote(entry))

      assert editor_mode(ctx) == :normal
      assert %{surface: :file_tree} = FocusOwner.derive(editor_state(ctx))

      send_keys_sync(ctx, "<SPC>ff")

      assert picker_open?(ctx)
      assert %{input_focused?: false, prompt: "unsent words"} = agent_chat(ctx)
    end
  end

  test "clicking the composer after focusing the tree returns keys to the draft", %{
    tmp_dir: dir
  } do
    ctx = open_editor(dir)
    focus_tree(ctx, :command_open)

    click_prompt(ctx)
    send_keys_sync(ctx, "idraft")

    assert %{input_focused?: true, prompt: "draft"} = agent_chat(ctx)
    assert %{surface: :agent} = FocusOwner.derive(editor_state(ctx))
    assert %{visible?: true, focused?: false} = file_tree(ctx)
  end

  test "SPC w l returns from the tree to the chat, then SPC w h walks through source to the tree",
       %{tmp_dir: dir} do
    ctx = open_editor(dir)
    focus_tree(ctx, :command_open)
    wait_until_screen(ctx, fn -> match?(%{rows: [_ | _]}, file_tree(ctx)) end)
    assert %{focused?: true} = file_tree(ctx)

    send_keys_sync(ctx, "<SPC>wl")

    assert %{surface: :agent} = FocusOwner.derive(editor_state(ctx))
    assert %{input_focused?: true} = agent_chat(ctx)
    assert %{visible?: true, focused?: false} = file_tree(ctx)

    send_keys_sync(ctx, "<SPC>wh")

    assert %{surface: :editor} = FocusOwner.derive(editor_state(ctx))
    assert %{input_focused?: false} = agent_chat(ctx)

    send_keys_sync(ctx, "<SPC>wh")

    assert %{surface: :file_tree} = FocusOwner.derive(editor_state(ctx))
    assert %{input_focused?: false} = agent_chat(ctx)
    assert %{focused?: true} = file_tree(ctx)
  end

  for origin <- [:home, :source], close <- [:q, :escape, :pointer] do
    test "#{origin} returns to the same pane and selection after #{close} closes an empty tree",
         %{tmp_dir: dir} do
      ctx = start_origin(dir, unquote(origin))
      before = editor_state(ctx)
      owner = FocusOwner.derive(before)
      layout = Layout.get(before).editor_area
      cursor = if unquote(origin) == :source, do: buffer_cursor(ctx)

      open_empty(ctx, unquote(origin))
      send_keys_sync(ctx, "j")
      state = editor_state(ctx)
      tree = state.workspace.file_tree
      assert FileTreeState.empty_selected(tree) == 1
      generation = FileTreeState.presentation_generation(tree)

      case unquote(close) do
        :q -> send_keys_sync(ctx, "q")
        :escape -> send_keys_sync(ctx, "<Esc>")
        :pointer -> send_gui_action(ctx, {:execute_command, "tree_close:#{generation}"})
      end

      after_close = editor_state(ctx)
      assert FileTreeState.status(after_close.workspace.file_tree) == :hidden
      assert SidebarWorkflow.active_id(after_close) == nil
      assert FocusOwner.derive(after_close) == owner
      assert Layout.get(after_close).editor_area == layout
      assert after_close.workspace.windows.active == before.workspace.windows.active
      assert after_close.workspace.launchpad == before.workspace.launchpad
      if unquote(origin) == :source, do: assert(buffer_cursor(ctx) == cursor)

      send_gui_action(ctx, {:execute_command, "tree_close:#{generation}"})
      assert FileTreeState.status(editor_state(ctx).workspace.file_tree) == :hidden
      focus_tree(ctx, :command_open)
      reopened = editor_state(ctx).workspace.file_tree
      assert FileTreeState.status(reopened) == :empty
      assert FileTreeState.empty_selected(reopened) == 1
      assert FileTreeState.presentation_generation(reopened) == generation
    end
  end

  for creation <- [:file, :folder], gesture <- [:keyboard, :pointer] do
    test "Home's empty tree creates its first #{creation} by #{gesture}", %{tmp_dir: dir} do
      ctx = start_origin(dir, :home)
      open_empty(ctx, :home)
      tree = editor_state(ctx).workspace.file_tree
      generation = FileTreeState.presentation_generation(tree)
      action = if unquote(creation) == :file, do: "tree_new_file", else: "tree_new_folder"

      send_gui_action(ctx, {:execute_command, "tree_empty_action:#{generation + 1}:#{action}"})
      send_gui_action(ctx, {:execute_command, "tree_empty_action:#{generation}:unknown"})
      assert FileTreeState.editing(editor_state(ctx).workspace.file_tree) == nil

      case unquote(gesture) do
        :keyboard ->
          if unquote(creation) == :folder, do: send_keys_sync(ctx, "j")
          send_keys_sync(ctx, "<CR>")

        :pointer ->
          send_gui_action(ctx, {:execute_command, "tree_empty_action:#{generation}:#{action}"})
      end

      assert %{parent_path: ^dir} = FileTreeState.editing(editor_state(ctx).workspace.file_tree)
      send_keys_sync(ctx, "first<CR>")
      path = Path.join(dir, "first")

      if unquote(creation) == :file,
        do: assert(File.regular?(path)),
        else: assert(File.dir?(path))
    end
  end

  test "switching the leading sidebar preserves a populated tree and ignores its stale close", %{
    tmp_dir: dir
  } do
    ctx = start_origin(dir, :source)
    focus_tree(ctx, :command_open)
    wait_until(ctx, fn state -> FileTreeState.status(state.workspace.file_tree) == :ready end)
    state = send_keys_sync(ctx, "k")
    tree = state.workspace.file_tree
    selected = FileTreeState.resident_tree(tree).cursor
    generation = FileTreeState.presentation_generation(tree)

    source = {:extension, ctx.sidebar_registry}
    :ok = Minga.Extension.CodeLease.activate_source(source, [__MODULE__])

    on_exit(fn ->
      {:ok, token} = Minga.Extension.CodeLease.quiesce_source(source)
      Minga.Extension.CodeLease.complete_unload(token)
    end)

    :ok = MingaEditor.Extension.Sidebar.register_git_status(ctx.sidebar_registry, source)
    send_keys_sync(ctx, "<SPC>osGit Status<CR>")

    switched = editor_state(ctx)
    assert SidebarWorkflow.active_id(switched) == "git_status"
    assert FileTreeState.status(switched.workspace.file_tree) == :hidden
    panel = SidebarWorkflow.git_status_panel(switched)
    send_gui_action(ctx, {:execute_command, "tree_close:#{generation}"})
    assert SidebarWorkflow.git_status_panel(editor_state(ctx)) == panel
    assert SidebarWorkflow.active_id(editor_state(ctx)) == "git_status"

    focus_tree(ctx, :command_open)
    reopened = editor_state(ctx).workspace.file_tree
    assert FileTreeState.resident_tree(reopened).cursor == selected
    assert FileTreeState.presentation_generation(reopened) == generation
    send_gui_action(ctx, {:execute_command, "tree_close:#{generation + 1}"})
    assert SidebarWorkflow.active_id(editor_state(ctx)) == "file_tree"
    send_keys_sync(ctx, "q")
    assert %{surface: :editor} = FocusOwner.derive(editor_state(ctx))
  end

  defp start_origin(dir, :home),
    do: start_editor("", empty: true, project_root: dir, shell: :traditional)

  defp start_origin(dir, :source) do
    path = Path.join(dir, "source.txt")
    File.write!(path, "first line\nsecond line")
    File.mkdir!(Path.join(dir, "empty"))
    ctx = start_editor(File.read!(path), file_path: path, project_root: dir, shell: :traditional)
    send_keys_sync(ctx, "jw")
    ctx
  end

  defp open_empty(ctx, origin) do
    focus_tree(ctx, :command_open)

    wait_until(ctx, fn state ->
      FileTreeState.status(state.workspace.file_tree) in [:ready, :empty]
    end)

    if origin == :source, do: send_keys_sync(ctx, "k.")
    wait_until(ctx, fn state -> FileTreeState.status(state.workspace.file_tree) == :empty end)
    assert %{surface: :file_tree} = FocusOwner.derive(editor_state(ctx))
  end

  defp open_editor(dir) do
    path = Path.join(dir, "focus.txt")
    File.write!(path, "focus")
    options = start_supervised!(Supervisor.child_spec({Options, name: nil}, id: make_ref()))

    ctx =
      start_editor("focus",
        file_path: path,
        project_root: dir,
        shell: :traditional,
        options_server: options,
        agent_provider_module: Minga.Test.StubProvider
      )

    send_keys_sync(ctx, "<SPC>av")

    wait_until(ctx, fn state ->
      match?(%{request: {:ready, _, _}}, state.workspace.agent_ui.draft_save)
    end)

    ctx
  end

  defp composer_in_insert(ctx, :unloaded), do: enter_draft(ctx)

  defp composer_in_insert(ctx, :hidden) do
    send_gui_action(ctx, {:execute_command, "toggle_file_tree"})
    send_gui_action(ctx, {:execute_command, "toggle_file_tree"})
    click_prompt(ctx)
    enter_draft(ctx)
  end

  defp composer_in_insert(ctx, :visible) do
    send_gui_action(ctx, {:execute_command, "toggle_file_tree"})
    click_prompt(ctx)
    enter_draft(ctx)
  end

  defp enter_draft(ctx) do
    unless editor_mode(ctx) == :insert, do: send_keys_sync(ctx, "i")
    send_keys_sync(ctx, "unsent words")
    assert editor_mode(ctx) == :insert
    assert %{input_focused?: true} = agent_chat(ctx)
  end

  defp focus_tree(ctx, command) when command in [:command_open, :command_reveal],
    do: send_gui_action(ctx, {:execute_command, "toggle_file_tree"})

  defp focus_tree(ctx, :window_left) do
    send_gui_action(ctx, {:execute_command, "window_left"})
    assert %{surface: :editor} = FocusOwner.derive(editor_state(ctx))
    send_gui_action(ctx, {:execute_command, "window_left"})
  end

  # Clicks the last row of the Agent chat window, which is the composer.
  defp click_prompt(ctx) do
    state = editor_state(ctx)
    id = state.last_conversation
    {window_id, _window} = Windows.find_conversation(state.workspace.windows, id)
    %{total: {row, col, width, height}} = Map.fetch!(Layout.get(state).window_layouts, window_id)

    send_mouse(
      ctx,
      row + height - 1,
      col + div(width, 2),
      :left
    )
  end
end
