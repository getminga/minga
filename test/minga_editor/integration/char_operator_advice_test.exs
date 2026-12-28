defmodule MingaEditor.Integration.CharOperatorAdviceTest do
  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Buffer
  alias Minga.Config.Advice
  alias Minga.Test.ParserQueryFixture
  alias MingaEditor.Editing
  alias MingaEditor.State.Registers

  test "a change whose target disappears in before advice does not enter insert or replace the register" do
    {ctx, advice} = start_advised_editor("a,b")
    send_keys_sync(ctx, "yy")
    :ok = Minga.Events.subscribe(:mode_changed, __MODULE__, ctx.events_registry)

    :ok =
      Advice.register(advice, :before, :change_motion, fn state ->
        :ok = Buffer.replace_content(ctx.buffer, "abc")
        :ok = Buffer.move_to(ctx.buffer, {0, 0})
        state
      end)

    send_keys_sync(ctx, "cf,")
    assert buffer_content(ctx) == "abc"
    assert editor_mode(ctx) == :normal
    assert unnamed_register(ctx) == {"a,b\n", :linewise}
    assert_receive {:minga_event, :mode_changed, %Minga.Events.ModeEvent{new: :operator_pending}}
    assert_receive {:minga_event, :mode_changed, %Minga.Events.ModeEvent{new: :normal}}
    refute_received {:minga_event, :mode_changed, %Minga.Events.ModeEvent{new: :insert}}
  end

  test "around advice can move the cursor and the committed range is the range that is registered" do
    {ctx, advice} = start_advised_editor("a,b,c")

    :ok =
      Advice.register(advice, :around, :delete_motion, fn execute, state ->
        :ok = Buffer.move_to(ctx.buffer, {0, 2})
        execute.(state)
      end)

    send_keys_sync(ctx, "df,")
    assert buffer_content(ctx) == "a,c"
    assert buffer_cursor(ctx) == {0, 2}
    assert unnamed_register(ctx) == {"b,", :charwise}
  end

  @tag :tmp_dir
  test "a change whose advised active buffer has no target never enters insert", %{tmp_dir: root} do
    original = Path.join(root, "original.txt")
    other = Path.join(root, "other.txt")
    File.write!(original, "a,b")
    File.write!(other, "abc")
    {ctx, advice} = start_advised_editor("a,b", file_path: original, project_root: root)
    send_keys_sync(ctx, ":e #{other}<CR>")
    other_buffer = active_buffer(ctx)
    send_keys_sync(ctx, ":e #{original}<CR>")
    original_buffer = active_buffer(ctx)
    send_keys_sync(ctx, "yy")

    :ok =
      Advice.register(advice, :before, :change_motion, fn state ->
        MingaEditor.Commands.execute(state, :buffer_next)
      end)

    send_keys_sync(ctx, "cf,")
    assert active_buffer(ctx) == other_buffer
    assert Buffer.content(other_buffer) == "abc"
    assert Buffer.content(original_buffer) == "a,b"
    assert editor_mode(ctx) == :normal
    assert unnamed_register(ctx) == {"a,b\n", :linewise}
  end

  for {command, keys} <- [{:delete_motion, "df,"}, {:change_motion, "cf,"}] do
    test "#{command} rejects a protected range without writing registers or entering insert" do
      {ctx, advice} = start_advised_editor("a,b")
      send_keys_sync(ctx, "yy")

      :ok =
        Advice.register(advice, :before, unquote(command), fn state ->
          :ok = Buffer.set_read_only(ctx.buffer, true)
          state
        end)

      send_keys_sync(ctx, unquote(keys))
      assert buffer_content(ctx) == "a,b"
      assert editor_mode(ctx) == :normal
      assert unnamed_register(ctx) == {"a,b\n", :linewise}
    end
  end

  for {command, keys, expected} <- [
        {:indent_motion, ">f,", "abc\n    c,d"},
        {:dedent_motion, "<f,", "abc\nc,d"},
        {:reindent_motion, "=f,", "abc\nc,d"},
        {:comment_motion, "gcf,", "abc\n  # c,d"}
      ] do
    test "#{command} resolves the retargeted line after around advice" do
      {ctx, advice} = start_advised_editor("abc\n  c,d")
      assert {:ok, 2} = Buffer.set_option(ctx.buffer, :tab_width, 2)
      assert {:ok, :spaces} = Buffer.set_option(ctx.buffer, :indent_with, :spaces)

      :ok =
        Advice.register(advice, :around, unquote(command), fn execute, state ->
          :ok = Buffer.move_to(ctx.buffer, {1, 2})
          execute.(state)
        end)

      send_keys_sync(ctx, unquote(keys))
      assert buffer_content(ctx) == unquote(expected)
      assert {1, _} = buffer_cursor(ctx)
      assert editor_mode(ctx) == :normal
    end

    test "#{command} does not edit a missing target after before advice" do
      {ctx, advice} = start_advised_editor("  a,b")

      :ok =
        Advice.register(advice, :before, unquote(command), fn state ->
          :ok = Buffer.replace_content(ctx.buffer, "  untouched")
          :ok = Buffer.move_to(ctx.buffer, {0, 0})
          state
        end)

      send_keys_sync(ctx, unquote(keys))
      assert buffer_content(ctx) == "  untouched"
      assert buffer_cursor(ctx) == {0, 0}
      assert editor_mode(ctx) == :normal
    end

    test "#{command} does not edit or move a protected target after advice" do
      {ctx, advice} = start_advised_editor("  a,b")

      :ok =
        Advice.register(advice, :before, unquote(command), fn state ->
          :ok = Buffer.set_read_only(ctx.buffer, true)
          state
        end)

      send_keys_sync(ctx, unquote(keys))
      assert buffer_content(ctx) == "  a,b"
      assert buffer_cursor(ctx) == {0, 0}
      assert editor_mode(ctx) == :normal
    end
  end

  @tag :tmp_dir
  test "a line operator resolves its search in the buffer selected by advice", %{tmp_dir: root} do
    original = Path.join(root, "source.txt")
    other = Path.join(root, "target.txt")
    File.write!(original, "unchanged")
    File.write!(other, "  c,d")
    {ctx, advice} = start_advised_editor("unchanged", file_path: original, project_root: root)
    send_keys_sync(ctx, ":e #{other}<CR>")
    other_buffer = active_buffer(ctx)
    assert {:ok, 2} = Buffer.set_option(other_buffer, :tab_width, 2)
    send_keys_sync(ctx, ":e #{original}<CR>")
    original_buffer = active_buffer(ctx)

    :ok =
      Advice.register(advice, :before, :dedent_motion, fn state ->
        MingaEditor.Commands.execute(state, :buffer_next)
      end)

    send_keys_sync(ctx, "<f,")
    assert active_buffer(ctx) == other_buffer
    assert Buffer.content(other_buffer) == "c,d"
    assert Buffer.content(original_buffer) == "unchanged"
    assert editor_mode(ctx) == :normal
  end

  test "counted and uncounted gcc retain comment-line advice and resolve the advised cursor" do
    {ctx, advice} = start_advised_editor("outside\none\ntwo")

    :ok =
      Advice.register(advice, :before, :comment_line, fn state ->
        :ok = Buffer.move_to(ctx.buffer, {1, 0})
        state
      end)

    send_keys_sync(ctx, "gcc")
    assert buffer_content(ctx) == "outside\n# one\ntwo"

    send_keys_sync(ctx, "gcc2gcc")
    assert buffer_content(ctx) == "outside\n# one\n# two"
  end

  test "character comment toggles the resolved line in one addition or removal" do
    ctx = start_editor("  a,b\nother")
    send_keys_sync(ctx, "gcf,")
    assert buffer_content(ctx) == "  # a,b\nother"
    send_keys_sync(ctx, "gcf,")
    assert buffer_content(ctx) == "  a,b\nother"
  end

  test "character reindent inserts the previous line's indentation at its resolved target" do
    ctx = start_editor("  abc\nc,d")
    send_keys_sync(ctx, "j=f,")
    assert buffer_content(ctx) == "  abc\n  c,d"
    assert buffer_cursor(ctx) == {1, 2}
  end

  test "overriding a structural change does not enter Insert or replace the last change" do
    parent = self()
    {ctx, advice} = start_advised_editor("abc def")
    send_keys_sync(ctx, "x")

    :ok =
      Advice.register(advice, :override, :change_text_object, fn state ->
        send(parent, :structural_change_overridden)
        state
      end)

    send_keys_sync(ctx, "cif")
    assert_receive :structural_change_overridden
    assert editor_mode(ctx) == :normal
    assert unnamed_register(ctx) == {"a", :charwise}

    send_keys_sync(ctx, ".")
    assert buffer_content(ctx) == "c def"
  end

  test "an unresolvable reindent motion does not replace the last change" do
    ctx = start_editor("abc def")
    send_keys_sync(ctx, "x=fz.")
    assert editor_mode(ctx) == :normal
    assert buffer_content(ctx) == "c def"
  end

  test "around completion and after advice see the committed parser edit before queued Insert input" do
    parent = self()
    parser = start_supervised!({ParserQueryFixture, self()})
    timeout = Application.fetch_env!(:ex_unit, :assert_receive_timeout)

    {ctx, advice} =
      start_advised_editor("one two", parser_manager: parser, parser_query_timeout: timeout)

    buffer = ctx.buffer

    report = fn state, phase ->
      send(parent, {:change_advice, phase, Buffer.content(buffer), Minga.Editing.mode(state)})
      state
    end

    :ok = Advice.register(advice, :before, :change_text_object, &report.(&1, :before))

    :ok =
      Advice.register(advice, :around, :change_text_object, fn execute, state, on_completion ->
        state = report.(state, :before_around)
        on_completion.(execute.(state), &report.(&1, :after_around))
      end)

    :ok = Advice.register(advice, :after, :change_text_object, &report.(&1, :after))

    send_keys_sync(ctx, "cif")
    assert_receive {:parser_query, reply, ^buffer, _, {:textobject, {0, 0}, "function.inside"}, _}
    send_keys_sync(ctx, "X<Esc>")
    assert_receive {:change_advice, first, "one two", :operator_pending}
    assert first == :before
    assert_receive {:change_advice, second, "one two", :operator_pending}
    assert second == :before_around
    refute_received {:change_advice, _, _, _}

    GenServer.reply(reply, {:ok, {0, 0, 0, 3}})
    assert_receive {:change_advice, third, " two", :insert}
    assert third == :after_around
    assert_receive {:change_advice, fourth, " two", :insert}
    assert fourth == :after
    assert editor_mode(ctx) == :normal
    assert buffer_content(ctx) == "X two"

    send_keys_sync(ctx, "cif<C-g>")

    assert_receive {:parser_query, canceled, ^buffer, _, {:textobject, {0, 0}, "function.inside"},
                    _}

    GenServer.reply(canceled, {:ok, {0, 0, 0, 1}})
    assert editor_mode(ctx) == :normal
    refute_received {:change_advice, :after_around, _, _}
    refute_received {:change_advice, :after, _, _}
    assert buffer_content(ctx) == "X two"
  end

  test "backend undo completes its advice immediately while a parser motion is held" do
    parent = self()
    parser = start_supervised!({ParserQueryFixture, self()})
    timeout = Application.fetch_env!(:ex_unit, :assert_receive_timeout)

    {ctx, advice} =
      start_advised_editor("(a)", parser_manager: parser, parser_query_timeout: timeout)

    buffer = ctx.buffer

    report = fn state, phase ->
      send(parent, {:undo_advice, phase, Buffer.content(buffer)})
      state
    end

    :ok =
      Advice.register(advice, :around, :undo, fn execute, state, on_completion ->
        on_completion.(execute.(state), &report.(&1, :around_completion))
      end)

    :ok = Advice.register(advice, :after, :undo, &report.(&1, :after))

    send_keys_sync(ctx, "A!<Esc>0%")
    assert_receive {:parser_query, reply, ^buffer, _, {:match_item, {0, 0}}, _}
    assert buffer_content(ctx) == "(a)!"

    :ok = Minga.API.execute(:undo, ctx.editor)
    assert_received {:undo_advice, :around_completion, "(a)"}
    assert_received {:undo_advice, :after, "(a)"}
    restored_cursor = buffer_cursor(ctx)

    GenServer.reply(reply, {:ok, {0, 2}})
    assert editor_mode(ctx) == :normal
    assert buffer_cursor(ctx) == restored_cursor
    refute_received {:undo_advice, _, _}
  end

  defp unnamed_register(ctx) do
    ctx |> editor_state() |> Editing.registers() |> Registers.get("")
  end
end
