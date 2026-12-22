defmodule MingaEditor.Commands.StructuralNavigationTest do
  # Starts the real parser Port under its global production name, so these tests must not run concurrently.
  use Minga.Test.EditorCase, async: false

  @moduletag :heavy

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Parser.Manager, as: ParserManager
  alias MingaEditor

  @moduletag timeout: 60_000
  @alt 0x04

  setup do
    start_supervised!({Minga.Parser.Pool, name: ParserManager, parser_path: parser_path()})
    :ok
  end

  # In Normal mode ⌥h and ⌥l alias SPC c v / SPC c V (docs/design/keys.md); parent and child stay commands.
  test "nav_parent moves to parent AST node and reports the node type" do
    %{buffer: buffer} = ctx = open_js("function add(a, b) {\n  return a + b;\n}\n")
    BufferProcess.move_to(buffer, {0, 20})

    state = run_command(ctx, "nav_parent")

    assert BufferProcess.cursor(buffer) == {0, 0}
    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(state) == "→ function_declaration"
  end

  test "nav_first_child moves to the first child AST node" do
    %{buffer: buffer} = ctx = open_js("function add(a, b) { return a + b; }\n")
    BufferProcess.move_to(buffer, {0, 0})

    state = run_command(ctx, "nav_first_child")

    assert BufferProcess.cursor(buffer) == {0, 9}
    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(state) == "→ identifier"
  end

  test "Alt+j and Alt+k move between sibling AST nodes" do
    %{buffer: buffer} = ctx = open_js("f(a, b, c);")
    BufferProcess.move_to(buffer, {0, 2})

    state = key(ctx, ?j, @alt)
    assert BufferProcess.cursor(buffer) == {0, 5}
    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(state) == "→ identifier"

    BufferProcess.move_to(buffer, {0, 8})
    state = key(ctx, ?k, @alt)
    assert BufferProcess.cursor(buffer) == {0, 5}
    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(state) == "→ identifier"
  end

  test "structural movement keeps visual selection active" do
    %{buffer: buffer} = ctx = open_js("function add(a, b) { return a + b; }\n")
    BufferProcess.move_to(buffer, {0, 0})

    key(ctx, ?v)
    state = key(ctx, ?l, @alt)

    assert BufferProcess.cursor(buffer) == {0, 9}
    assert Minga.Editing.mode(state) == :visual
    assert MingaEditor.Editing.visual_anchor(state) == {0, 0}
    assert MingaEditor.Shell.Traditional.NoticeWorkflow.message(state) == "→ identifier"
  end

  test "structural navigation resets sticky desired_col after jumping to a node" do
    %{buffer: buffer} =
      ctx = open_js("function add(a, b) {\n  const x = a + b;\n  return alpha + beta;\n}\n")

    BufferProcess.move_to(buffer, {0, 14})

    # Moving vertically sets sticky desired_col to column 14.
    state = key(ctx, ?j)
    assert BufferProcess.cursor(buffer) == {1, 14}
    assert state.workspace.editing.desired_col == 14

    # nav_parent climbs to variable_declarator at column 8 and clears desired_col.
    _state = run_command(ctx, "nav_parent")
    _state = run_command(ctx, "nav_parent")
    state = run_command(ctx, "nav_parent")
    assert BufferProcess.cursor(buffer) == {1, 8}
    assert state.workspace.editing.desired_col == nil

    # Subsequent vertical motion follows the new column 8 instead of sticky column 14.
    key(ctx, ?j)
    assert BufferProcess.cursor(buffer) == {2, 8}
  end

  describe "smart selection without a language server" do
    # No LSP client serves these buffers, so SPC c v / SPC c V (and ⌥h / ⌥l) fall back to the syntax tree.
    test "expand selects the next larger syntax node each time and shrink steps back" do
      %{buffer: buffer} = ctx = open_js("f(a, b, c);")
      BufferProcess.move_to(buffer, {0, 2})

      state = run_command(ctx, "selection_expand")
      assert Minga.Editing.mode(state) == :visual
      assert selection(state, buffer) == {{0, 1}, {0, 9}}

      state = run_command(ctx, "selection_expand")
      assert selection(state, buffer) == {{0, 0}, {0, 9}}

      state = run_command(ctx, "selection_shrink")
      assert selection(state, buffer) == {{0, 1}, {0, 9}}
    end

    test "⌥h expands like SPC c v, starting from the node under the cursor" do
      %{buffer: buffer} = ctx = open_js("function add(a, b) { return a + b; }\n")
      BufferProcess.move_to(buffer, {0, 9})

      state = key(ctx, ?h, @alt)
      assert selection(state, buffer) == {{0, 9}, {0, 11}}
    end

    test "after the selection grows by hand, expand never drops what is selected" do
      %{buffer: buffer} = ctx = open_js("f(a, b, c);")
      BufferProcess.move_to(buffer, {0, 2})

      state = run_command(ctx, "selection_expand")
      assert selection(state, buffer) == {{0, 1}, {0, 9}}

      key(ctx, ?$)
      state = run_command(ctx, "selection_expand")
      assert selection(state, buffer) == {{0, 0}, {0, 10}}
    end

    test "a multibyte last character ends the selection on that character" do
      %{buffer: buffer} = ctx = open_js("const π = 1;\n")
      BufferProcess.move_to(buffer, {0, 6})

      state = run_command(ctx, "selection_expand")
      assert selection(state, buffer) == {{0, 6}, {0, 11}}
    end

    test "shrink with nothing to step back to selects the first child of the node at the cursor" do
      %{buffer: buffer} = ctx = open_js("function add(a, b) { return a + b; }\n")
      BufferProcess.move_to(buffer, {0, 0})

      state = key(ctx, ?l, @alt)
      assert Minga.Editing.mode(state) == :visual
      assert selection(state, buffer) == {{0, 9}, {0, 11}}
    end
  end

  defp selection(state, buffer),
    do: {MingaEditor.Editing.visual_anchor(state), BufferProcess.cursor(buffer)}

  defp open_js(content) do
    path = Path.join(Minga.Test.TempDir.create!(), "sample.js")
    File.write!(path, content)
    ctx = start_editor(content, file_path: path, parser_manager: ParserManager)
    assert is_integer(ParserManager.buffer_id(ctx.buffer))
    ctx
  end

  defp key(ctx, codepoint, mods \\ 0) do
    send_key_sync(ctx, codepoint, mods)
    await_input(ctx)
    editor_state(ctx)
  end

  defp run_command(ctx, name) do
    send_gui_action_sync(ctx, {:execute_command, name})
    await_input(ctx)
    editor_state(ctx)
  end

  defp parser_path do
    Application.app_dir(:minga, "priv/minga-parser")
  end
end
