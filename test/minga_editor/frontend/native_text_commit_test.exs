defmodule MingaEditor.Frontend.NativeTextCommitTest do
  use Minga.Test.EditorCase, async: true

  alias Minga.Buffer
  alias Minga.Protocol.Opcodes
  alias Minga.Test.Call
  alias Minga.Test.HeadlessPort
  alias MingaEditor.Agent.{PromptBuffer, UIState}
  alias MingaEditor.Commands
  alias MingaEditor.Frontend.Protocol
  alias MingaEditor.Renderer.TextPresentations
  alias MingaEditor.Session.State, as: SessionState
  alias MingaEditor.Shell.Traditional.Workflow

  @moduletag :tmp_dir

  test "Select All and one multi-scalar commit replace the document as one undo step", %{
    tmp_dir: dir
  } do
    ctx = selected_file(dir)
    commit(ctx, :ordered, "日本")
    assert buffer_content(ctx) == "日本"
    assert editor_mode(ctx) == :normal
    send_key_sync(ctx, ?z, 2)
    assert buffer_content(ctx) == "original"
    assert Buffer.Process.last_undo_source(ctx.buffer) == nil
  end

  test "a marked commit to the exact displayed selected document is one undoable edit", %{
    tmp_dir: dir
  } do
    ctx = selected_file(dir)
    origin = displayed_document(ctx)
    commit(ctx, origin, "日本")
    assert buffer_content(ctx) == "日本"
    assert :ok = Buffer.undo(ctx.buffer)
    assert buffer_content(ctx) == "original"
    assert Buffer.Process.last_undo_source(ctx.buffer) == nil
  end

  test "an :unowned-witnessed marked commit retains the exact displayed presentation check", %{
    tmp_dir: dir
  } do
    ctx = selected_file(dir)
    {:document, window_id, presentation_id} = displayed_document(ctx)
    send_gui_action(ctx, {:text_commit, {:document, window_id, presentation_id, :unowned}, "日本"})
    assert buffer_content(ctx) == "日本"
  end

  test "a marked commit inserts an entire string at an unselected CUA caret", %{tmp_dir: dir} do
    ctx = selected_file(dir)
    send_key_sync(ctx, 27)
    Buffer.move_to(ctx.buffer, {0, 0})
    origin = displayed_document(ctx)
    commit(ctx, origin, "日本")
    assert buffer_content(ctx) == "日本original"
    assert Buffer.cursor(ctx.buffer) == {0, 6}
    assert :ok = Buffer.undo(ctx.buffer)
    assert buffer_content(ctx) == "original"
  end

  test "a marked commit cannot edit a different owner after focus changes", %{tmp_dir: dir} do
    ctx = selected_file(dir)
    origin = displayed_document(ctx)
    Call.replace_state(ctx.editor, &focus_composer/1)
    commit(ctx, origin, "日本")
    assert buffer_content(ctx) == "original"
    assert PromptBuffer.prompt_text(editor_state(ctx).workspace.agent_ui) == ""
    assert Buffer.Process.last_undo_source(ctx.buffer) == nil
  end

  test "a marked commit cannot replace a selection after the displayed revision changes", %{
    tmp_dir: dir
  } do
    ctx = selected_file(dir)
    origin = displayed_document(ctx)
    Buffer.move_to(ctx.buffer, {0, 0})
    Buffer.insert_text(ctx.buffer, "!")
    commit(ctx, origin, "日本")
    assert buffer_content(ctx) == "!original"
    assert editor_mode(ctx) == :visual
  end

  test "ordered committed text retains Vim Normal key semantics", %{tmp_dir: dir} do
    path = Path.join(dir, "file.txt")
    File.write!(path, "alpha beta")
    ctx = start_editor("alpha beta", file_path: path, project_root: dir)
    commit(ctx, :ordered, "dw")
    assert buffer_content(ctx) == "beta"
    assert editor_mode(ctx) == :normal
  end

  test "ordered committed text follows an open picker rather than replacing a hidden selection",
       %{tmp_dir: dir} do
    ctx = selected_file(dir)
    Call.replace_state(ctx.editor, &Commands.execute(&1, :find_file))
    query = picker_state(ctx).query
    commit(ctx, :ordered, "日本")
    assert picker_state(ctx).query == query <> "日本"
    assert buffer_content(ctx) == "original"
  end

  test "an open CUA leader sequence receives ordered committed text as keys", %{tmp_dir: dir} do
    ctx = selected_file(dir)
    send_gui_action(ctx, {:space_leader_gesture, :begin})
    send_gui_action(ctx, {:space_leader_gesture, {:chord, ?f, 0}})
    commit(ctx, :ordered, "fz")
    assert picker_open?(ctx)
    assert String.ends_with?(picker_state(ctx).query, "/z")
    assert buffer_content(ctx) == "original"
  end

  test "ordered committed text follows the focused composer rather than the file", %{tmp_dir: dir} do
    ctx = selected_file(dir)
    Call.replace_state(ctx.editor, &focus_composer/1)
    commit(ctx, :ordered, "日本")
    assert PromptBuffer.prompt_text(editor_state(ctx).workspace.agent_ui) == "日本"
    assert buffer_content(ctx) == "original"
  end

  test "malformed or unbound marked commit payloads are rejected" do
    for payload <- [
          <<0, 1::16, 255>>,
          <<1, 0::16, 1::64, 1::16, ?x>>,
          <<1, 1::16, 0::64, 1::16, ?x>>,
          <<1>>,
          <<2, 0::16>>
        ] do
      assert {:error, _reason} =
               Protocol.decode_event(
                 <<Opcodes.gui_action(), Opcodes.gui_action_text_commit(), payload::binary>>
               )
    end
  end

  defp selected_file(dir) do
    path = Path.join(dir, "file.txt")
    File.write!(path, "original")
    ctx = start_editor("original", file_path: path, project_root: dir, editing_model: :cua)
    send_key_sync(ctx, ?a, 2)
    assert editor_mode(ctx) == :visual
    ctx
  end

  defp commit(ctx, origin, text) do
    prefix =
      case origin do
        :ordered -> <<0>>
        {:document, window_id, presentation_id} -> <<1, window_id::16, presentation_id::64>>
      end

    payload =
      <<Opcodes.gui_action(), Opcodes.gui_action_text_commit(), prefix::binary,
        byte_size(text)::16, text::binary>>

    assert {:ok, {:gui_action, action}} = Protocol.decode_event(payload)
    send_gui_action(ctx, action)
  end

  defp displayed_document(ctx) do
    window_id = active_window_id(ctx)
    %{text_presentation_id: presentation_id} = HeadlessPort.window(ctx.port, window_id)
    renderer = editor_state(ctx).render.renderer

    # Headless frontend does not acknowledge native text presentations. Admit
    # the actual rendered source lease before driving the marked text action.
    Call.replace_state(renderer, fn state ->
      rendered = state.resident_windows[window_id].render_cache.text_presentation
      assert rendered.presentation_id == presentation_id
      leases = TextPresentations.acknowledge(state.text_presentations, [rendered])
      %{state | text_presentations: leases}
    end)

    send(
      ctx.editor,
      {:minga_input, {:text_presentation_state, window_id, presentation_id, :active}}
    )

    editor_state(ctx)
    {:document, window_id, presentation_id}
  end

  defp focus_composer(state) do
    agent_ui =
      state.workspace.agent_ui
      |> UIState.toggle()
      |> PromptBuffer.set_input_focused(true)

    workspace =
      state.workspace
      |> SessionState.transition_mode(:normal)
      |> SessionState.set_keymap_scope(:agent)

    Workflow.install_agent_ui(%{state | workspace: workspace}, agent_ui)
  end
end
