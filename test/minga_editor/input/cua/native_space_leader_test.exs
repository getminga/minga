defmodule MingaEditor.Input.CUA.NativeSpaceLeaderTest do
  use Minga.Test.EditorCase, async: true

  alias Minga.Buffer
  alias Minga.Config.Options
  alias Minga.Protocol.Opcodes
  alias Minga.Test.Call
  alias MingaEditor.Agent.PromptBuffer
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Commands
  alias MingaEditor.Extension.Sidebar
  alias MingaEditor.FocusOwner
  alias MingaEditor.Frontend.Protocol
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Extension.Sidebar.View
  alias MingaEditor.Shell.Traditional.OutputDrawerWorkflow
  alias MingaEditor.Shell.Traditional.SessionsSidebarWorkflow
  alias MingaEditor.Shell.Traditional.SidebarWorkflow
  alias MingaEditor.Shell.Traditional.Workflow

  @moduletag :tmp_dir

  test "a selected file survives a physical SPC f f without text edits or undo entries", %{
    tmp_dir: dir
  } do
    ctx = cua_gui_editor(dir)
    send_key_sync(ctx, ?a, 2)
    assert editor_mode(ctx) == :visual
    begin_space(ctx)
    assert buffer_content(ctx) == "focus"
    assert editor_mode(ctx) == :visual
    chord(ctx, ?f)
    assert leader_prefix_open?(ctx)
    send_keys_sync(ctx, "f")

    assert picker_open?(ctx)
    assert buffer_content(ctx) == "focus"
    assert Buffer.Process.last_undo_source(ctx.buffer) == nil
  end

  test "a selected file's Space tap is one undoable replacement", %{tmp_dir: dir} do
    ctx = cua_gui_editor(dir)
    send_key_sync(ctx, ?a, 2)
    begin_space(ctx)
    assert buffer_content(ctx) == "focus"
    gesture(ctx, <<1>>)

    assert buffer_content(ctx) == " "
    refute editor_mode(ctx) == :visual
    assert :ok = Buffer.undo(ctx.buffer)
    assert buffer_content(ctx) == "focus"
    assert Buffer.Process.last_undo_source(ctx.buffer) == nil
  end

  test "distinct physical presses type two spaces; repeat types the held press and each repeat",
       %{tmp_dir: dir} do
    ctx = cua_gui_editor(dir)

    for _ <- 1..2 do
      begin_space(ctx)
      gesture(ctx, <<1>>)
    end

    assert buffer_content(ctx) == "focus  "

    begin_space(ctx)
    gesture(ctx, <<2>>)
    gesture(ctx, <<3>>)
    gesture(ctx, <<5>>)
    assert buffer_content(ctx) == "focus     "
    send_keys_sync(ctx, "f")
    assert buffer_content(ctx) == "focus     f"
    refute leader_prefix_open?(ctx)
  end

  test "a key outside the open leader group closes it and reaches the file", %{tmp_dir: dir} do
    ctx = cua_gui_editor(dir)
    held_space_then(ctx, ?f)
    send_keys_sync(ctx, "z")

    refute leader_prefix_open?(ctx)
    refute picker_open?(ctx)
    assert buffer_content(ctx) == "focusz"
  end

  for surface <- [:agent_chat, :output_drawer] do
    test "on a focused #{surface}, SPC held into f f opens find-file and leaves the hidden file unchanged",
         %{tmp_dir: dir} do
      ctx = cua_gui_editor(dir)
      Call.replace_state(ctx.editor, &focus_surface(&1, unquote(surface)))

      held_space_then(ctx, ?f)
      send_keys_sync(ctx, "f")

      assert picker_open?(ctx)
      assert buffer_content(ctx) == "focus"
    end
  end

  test "a focused composer chord opens find-file without inserting space in the draft", %{
    tmp_dir: dir
  } do
    ctx = cua_gui_editor(dir)
    Call.replace_state(ctx.editor, &focus_composer/1)

    held_space_then(ctx, ?f)
    send_keys_sync(ctx, "f")

    assert picker_open?(ctx)
    assert buffer_content(ctx) == "focus"
    assert PromptBuffer.prompt_text(editor_state(ctx).workspace.agent_ui) == ""
  end

  for {name, resolution} <- [{"tap", <<1>>}, {"chord", <<4, ?f::32, 0>>}, {"repeat", <<2>>}] do
    test "a focus change invalidates the original physical #{name}", %{tmp_dir: dir} do
      ctx = cua_gui_editor(dir)
      send_key_sync(ctx, ?a, 2)
      begin_space(ctx)
      Call.replace_state(ctx.editor, &focus_composer/1)
      gesture(ctx, unquote(resolution))
      assert buffer_content(ctx) == "focus"
      assert PromptBuffer.prompt_text(editor_state(ctx).workspace.agent_ui) == ""
      refute leader_prefix_open?(ctx)
      refute picker_open?(ctx)
    end
  end

  test "on a focused BEAM Observatory sidebar, SPC held into f leaves the file unchanged", %{
    tmp_dir: dir
  } do
    ctx = cua_gui_editor(dir)
    Call.replace_state(ctx.editor, &SidebarWorkflow.open_observatory(&1, nil))
    assert %{id: "observatory", focused?: true} = Sidebar.active_left(editor_state(ctx))

    held_space_then(ctx, ?f)

    assert buffer_content(ctx) == "focus"
  end

  test "holding Space then f f opens Find File from a focused generic extension sidebar", %{
    tmp_dir: dir
  } do
    ctx = cua_gui_editor(dir)
    host = Sidebar.table_for(editor_state(ctx))

    assert :ok =
             Sidebar.register(host, :config, %{
               id: "review_outline",
               display_name: "Review outline",
               visible?: true,
               focused?: true
             })

    Call.replace_state(ctx.editor, &View.capture/1)
    assert %{id: "review_outline", focused?: true} = Sidebar.active_left(editor_state(ctx))
    assert %{surface: :sessions_sidebar} = FocusOwner.derive(editor_state(ctx))

    held_space_then(ctx, ?f)
    send_keys_sync(ctx, "f")

    assert picker_open?(ctx)
    assert buffer_content(ctx) == "focus"
  end

  test "holding Space then f edits the stock Sessions filter instead of opening a leader chord",
       %{tmp_dir: dir} do
    ctx = cua_gui_editor(dir)

    Call.replace_state(ctx.editor, fn state ->
      state
      |> SessionsSidebarWorkflow.open(config_dir: dir)
      |> SessionsSidebarWorkflow.append_filter_char("", config_dir: dir)
    end)

    held_space_then(ctx, ?f)

    assert SessionsSidebarWorkflow.state(editor_state(ctx)).query == " f"
    refute leader_prefix_open?(ctx)
    refute picker_open?(ctx)
    assert buffer_content(ctx) == "focus"
  end

  test "mouse input cancels a deferred press, even if the release is delivered", %{tmp_dir: dir} do
    ctx = cua_gui_editor(dir)
    begin_space(ctx)
    send_mouse(ctx, 0, 2, :left)
    chord(ctx, ?f)
    gesture(ctx, <<1>>)
    assert buffer_content(ctx) == "focus"
    refute leader_prefix_open?(ctx)
  end

  test "a moved selection end invalidates the delayed tap", %{tmp_dir: dir} do
    ctx = cua_gui_editor(dir)
    send_key_sync(ctx, ?a, 2)
    begin_space(ctx)
    Buffer.move_to(ctx.buffer, {0, 3})
    gesture(ctx, <<1>>)
    assert buffer_content(ctx) == "focus"
    assert Buffer.Process.last_undo_source(ctx.buffer) == nil
  end

  test "a changed buffer revision invalidates a delayed chord", %{tmp_dir: dir} do
    ctx = cua_gui_editor(dir)
    send_key_sync(ctx, ?a, 2)
    begin_space(ctx)
    caret = Buffer.cursor(ctx.buffer)
    Buffer.insert_text(ctx.buffer, "!")
    Buffer.move_to(ctx.buffer, caret)
    chord(ctx, ?f)
    refute leader_prefix_open?(ctx)
    refute picker_open?(ctx)
    assert buffer_content(ctx) == "focu!s"
  end

  test "on a focused file tree, SPC held into f leaves the file unchanged", %{tmp_dir: dir} do
    ctx = cua_gui_editor(dir)
    Call.replace_state(ctx.editor, &Commands.execute(&1, :toggle_file_tree))
    assert %{surface: :file_tree} = FocusOwner.derive(editor_state(ctx))

    held_space_then(ctx, ?f)

    assert buffer_content(ctx) == "focus"
  end

  test "with a picker open, SPC held into f types both keys into the query", %{tmp_dir: dir} do
    ctx = cua_gui_editor(dir)
    Call.replace_state(ctx.editor, &Commands.execute(&1, :find_file))
    query = picker_state(ctx).query

    held_space_then(ctx, ?f)

    assert picker_state(ctx).query == query <> " f"
    assert buffer_content(ctx) == "focus"
  end

  test "retired speculative Space actions and malformed phases are rejected" do
    for payload <- [
          <<0x22, ?f::32, 0>>,
          <<0x23, ?f::32, 0>>,
          <<0x82, 4>>,
          <<0x82, 0, 0>>,
          <<0x82, 6>>
        ] do
      assert {:error, _reason} = Protocol.decode_event(<<Opcodes.gui_action(), payload::binary>>)
    end
  end

  defp held_space_then(ctx, codepoint) do
    begin_space(ctx)
    chord(ctx, codepoint)
  end

  defp begin_space(ctx), do: gesture(ctx, <<0>>)
  defp chord(ctx, codepoint), do: gesture(ctx, <<4, codepoint::32, 0>>)

  defp gesture(ctx, phase) do
    assert {:ok, {:gui_action, action}} =
             Protocol.decode_event(
               <<Opcodes.gui_action(), Opcodes.gui_action_space_leader_gesture(), phase::binary>>
             )

    send_gui_action(ctx, action)
  end

  defp leader_prefix_open?(ctx),
    do: Runtime.state(editor_state(ctx).shell_runtime).whichkey.node != nil

  defp focus_surface(state, :agent_chat) do
    refute state.workspace.agent_ui.panel.input_focused
    %{state | workspace: SessionState.set_keymap_scope(state.workspace, :agent)}
  end

  defp focus_surface(state, :output_drawer), do: OutputDrawerWorkflow.open(state, :messages)

  defp focus_composer(state) do
    agent_ui =
      state.workspace.agent_ui
      |> UIState.toggle()
      |> PromptBuffer.set_input_focused(true)

    state
    |> focus_surface(:agent_chat)
    |> Workflow.install_agent_ui(agent_ui)
  end

  defp cua_gui_editor(dir) do
    path = Path.join(dir, "focus.txt")
    File.write!(path, "focus")
    options = start_supervised!(Supervisor.child_spec({Options, name: nil}, id: make_ref()))

    ctx =
      start_editor("focus",
        file_path: path,
        project_root: dir,
        editing_model: :cua,
        options_server: options
      )

    Buffer.move_to(ctx.buffer, {0, 5})
    ctx
  end
end
