defmodule MingaEditor.Commands.OperatorWordCountTest do
  use Minga.Test.EditorCase, async: true, input_only: true

  alias Minga.Buffer
  alias MingaEditor.Input.Router
  alias MingaEditor.RenderPipeline.TestHelpers
  alias MingaEditor.State.Registers

  test "counted d/e and 2de preserve the full word range in the register" do
    for keys <- ["d2e", "2de"] do
      ctx = start_editor("one two three")
      send_keys_sync(ctx, keys)

      assert buffer_content(ctx) == " three"
      assert unnamed_register(ctx) == {"one two", :charwise}
    end
  end

  test "counted yank word-end progresses once before paste" do
    state = run_keys("one two three", ~c"y2ep")

    assert content(state) == "oone twone two three"
    assert unnamed_register(state) == {"one two", :charwise}
  end

  test "counted change word-end inserts after the complete range" do
    state = run_keys("one two three", ~c"c2eX\e")

    assert content(state) == "X three"
    assert unnamed_register(state) == {"one two", :charwise}
  end

  test "counted forward word operators exclude the next word start" do
    state = run_keys("one two.three   final", ~c"d2w")

    assert content(state) == ".three   final"
    assert unnamed_register(state) == {"one two", :charwise}
  end

  test "counted backward word operators exclude the starting cursor character" do
    for {keys, content, register} <- [
          {~c"3wd2b", "one three   final", "two."},
          {~c"3wd2B", "three   final", "one two."}
        ] do
      state = run_keys("one two.three   final", keys)

      assert content(state) == content
      assert unnamed_register(state) == {register, :charwise}
    end
  end

  test "counted forward operators handle the final one-character word" do
    deleted = run_keys("a b c", ~c"d2w")

    assert content(deleted) == "c"
    assert unnamed_register(deleted) == {"a b ", :charwise}

    changed = run_keys("a b c", ~c"c2wX\e")

    assert content(changed) == "X c"
    assert unnamed_register(changed) == {"a b", :charwise}
  end

  test "counted changes handle whitespace and one-character words" do
    for {keys, content, register} <- [
          {~c"c2wX\e", "X c", "a b"},
          {~c"lc2wX\e", "aXc", " b "},
          {~c"cwX\e", "X b c", "a"}
        ] do
      state = run_keys("a b c", keys)

      assert content(state) == content
      assert unnamed_register(state) == {register, :charwise}
    end
  end

  test "large counted word motions stop at a saturated document boundary" do
    for keys <- [~c"100dw", ~c"100dW", ~c"100de", ~c"100dE"] do
      state = run_keys("one two.three   final", keys)

      assert content(state) == ""
      assert unnamed_register(state) == {"one two.three   final", :charwise}
    end
  end

  test "change-word counts use Vim end semantics for w, W, and E" do
    for {keys, expected_content, expected_register} <- [
          {~c"c2wX\e", "X.three   final", "one two"},
          {~c"c2WX\e", "X   final", "one two.three"},
          {~c"c2EX\e", "X   final", "one two.three"}
        ] do
      state = run_keys("one two.three   final", keys)

      assert content(state) == expected_content
      assert unnamed_register(state) == {expected_register, :charwise}
    end
  end

  test "backward counted operators at line start are no-ops" do
    for keys <- [~c"0d2b", ~c"0d2B", ~c"0y2b"] do
      state = run_keys("one two.three   final", keys)

      assert content(state) == "one two.three   final"
      assert unnamed_register(state) == nil
    end
  end

  test "counted word-end crosses lines and handles multibyte words" do
    multiline = run_keys("one\ntwo three", ~c"d2e")

    assert content(multiline) == " three"
    assert unnamed_register(multiline) == {"one\ntwo", :charwise}

    unicode = run_keys("αβ γδ εζ", ~c"d2e")

    assert content(unicode) == " εζ"
    assert unnamed_register(unicode) == {"αβ γδ", :charwise}
  end

  test "counted word operators preserve multiline ranges and linewise boundaries" do
    deleted = run_keys("one two\nthree four", ~c"d2w")

    assert content(deleted) == "\nthree four"
    assert unnamed_register(deleted) == {"one two", :charwise}

    yanked = run_keys("one\ntwo three", ~c"y2w")

    assert content(yanked) == "one\ntwo three"
    assert unnamed_register(yanked) == {"one\ntwo ", :charwise}

    backward = run_keys("one two\nthree", ~c"j0d2b")

    assert content(backward) == "three"
    assert unnamed_register(backward) == {"one two\n", :linewise}
  end

  test "deleting or changing an empty final line does not overwrite the previous delete" do
    state = run_keys("kept\nx", ~c"Gxd2wc2wZ\e")
    assert content(state) == "kept\nZ"
    assert unnamed_register(state) == {"x", :charwise}
  end

  test "a change that cannot move leaves Normal, the register, and the previous dot operation intact" do
    state = run_keys("abc", ~c"xc2b")
    assert state.workspace.editing.mode == :normal
    assert content(state) == "bc"
    assert unnamed_register(state) == {"a", :charwise}
    assert state |> Router.route_key(?., 0) |> content() == "c"
  end

  test "a counted change records one undo and repeats against the next words" do
    ctx = start_editor("one two three four five")
    send_keys_sync(ctx, "c2wX<Esc>w.")
    assert buffer_content(ctx) == "X X five"
    send_keys_sync(ctx, "u")
    assert buffer_content(ctx) == "X three four five"
  end

  test "EOF fallback and long changes from whitespace keep the Neovim range" do
    for {original, keys, result, register} <- [
          {"one two", ~c"d2w", "", "one two"},
          {"one two three four", ~c"c3wX\e", "X four", "one two three"},
          {" one two three", ~c"c3wX\e", "Xthree", " one two "}
        ] do
      state = run_keys(original, keys)

      assert content(state) == result
      assert unnamed_register(state) == {register, :charwise}
    end
  end

  defp run_keys(content, keys) do
    state =
      TestHelpers.base_state(
        content: content,
        filetype: :text,
        rendering: :disabled,
        parser_manager: nil,
        port_manager: nil
      )

    Enum.reduce(keys, state, &Router.route_key(&2, &1, 0))
  end

  defp content(state), do: Buffer.content(state.workspace.buffers.active)

  defp unnamed_register(%MingaEditor.State{} = state),
    do: state |> MingaEditor.Editing.registers() |> Registers.get("")

  defp unnamed_register(ctx), do: ctx |> editor_state() |> unnamed_register()
end
