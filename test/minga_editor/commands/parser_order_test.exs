defmodule MingaEditor.Commands.ParserOrderTest do
  use Minga.Test.EditorCase, async: true

  alias Minga.Buffer
  alias Minga.Language.Symbol
  alias Minga.LSP.Client.Metadata
  alias Minga.LSP.SyncServer
  alias Minga.Parser.StructuralNavResult
  alias Minga.Test.Call
  alias Minga.Test.HeadlessPort
  alias Minga.Test.ParserQueryFixture
  alias MingaEditor.Editing
  alias MingaEditor.LspActions
  alias MingaEditor.MacroRecorder
  alias MingaEditor.State.Registers
  alias MingaEditor.Input.Ordered
  alias MingaEditor.Quickfix
  alias MingaEditor.Shell.Runtime
  alias MingaEditor.Shell.Traditional.ActMenu
  alias MingaEditor.Shell.Traditional.ActMenuWorkflow
  alias MingaEditor.Shell.Traditional.State, as: ShellState
  alias MingaEditor.State
  alias MingaEditor.State.Tab.Context, as: TabContext
  alias MingaEditor.State.TabBar

  @misindented "header\n  one\n two\ntail\n"

  test "a semantic native structural motion applies before a queued physical edit" do
    ctx = with_parser("old\nnext")
    buffer = ctx.buffer
    send_gui_action_sync(ctx, {:execute_command, "nav_parent"})
    assert_receive {:parser_query, reply, ^buffer, _, {:structural_nav, {0, 0}, 0}, _}

    send_keys_sync(ctx, "x")
    assert buffer_content(ctx) == "old\nnext"
    GenServer.reply(reply, {:ok, node({1, 0}, {1, 4})})
    await_input(ctx)

    assert buffer_content(ctx) == "old\next"
  end

  test "the API's parsed Ex route orders a structural command ahead of physical input" do
    ctx = with_parser("old\nnext")
    buffer = ctx.buffer
    :ok = Minga.API.execute({:execute_ex_command, {:nav_parent, []}}, ctx.editor)
    assert_receive {:parser_query, reply, ^buffer, _, {:structural_nav, {0, 0}, 0}, _}

    send_keys_sync(ctx, "x")
    assert buffer_content(ctx) == "old\nnext"
    GenServer.reply(reply, {:ok, node({1, 0}, {1, 4})})
    await_input(ctx)

    assert buffer_content(ctx) == "old\next"
  end

  test "Ex normal runs the key after a match on the resolved row" do
    ctx = with_parser("[\n  :a\n]\n")
    buffer = ctx.buffer
    send_keys_sync(ctx, ":normal %x<CR>")
    assert_receive {:parser_query, reply, ^buffer, _, {:match_item, {0, 0}}, _}
    assert buffer_content(ctx) == "[\n  :a\n]\n"

    GenServer.reply(reply, {:ok, {2, 0}})
    await_input(ctx)
    assert buffer_content(ctx) == "[\n  :a\n\n"
  end

  test "API Ex normal waits between ranged rows before later physical input" do
    ctx = with_parser("(a)\n(b)\n")
    buffer = ctx.buffer

    :ok =
      Minga.API.execute(
        {:execute_ex_command, Minga.Command.Parser.parse("1,2normal %x")},
        ctx.editor
      )

    assert_receive {:parser_query, first, ^buffer, before_edit, {:match_item, {0, 0}}, _}
    send_keys_sync(ctx, "0x")
    assert buffer_content(ctx) == "(a)\n(b)\n"

    GenServer.reply(first, {:ok, {0, 2}})
    assert_receive {:parser_query, second, ^buffer, after_edit, {:match_item, {1, 0}}, _}
    assert after_edit > before_edit
    assert buffer_content(ctx) == "(a\n(b)\n"

    GenServer.reply(second, {:ok, {1, 2}})
    await_input(ctx)
    assert buffer_content(ctx) == "(a\nb\n"
  end

  test "global normal does not visit the next original matching row before the current one commits" do
    ctx = with_parser("(a)\nother\n(b)\n")
    buffer = ctx.buffer
    command = Minga.Command.Parser.parse("g/^[(]/.normal %x")
    :ok = Minga.API.execute({:execute_ex_command, command}, ctx.editor)
    assert_receive {:parser_query, first, ^buffer, _, {:match_item, {0, 0}}, _}
    assert buffer_cursor(ctx) == {0, 0}
    GenServer.reply(first, {:ok, {0, 2}})

    assert_receive {:parser_query, second, ^buffer, _, {:match_item, {2, 0}}, _}
    assert buffer_content(ctx) == "(a\nother\n(b)\n"
    GenServer.reply(second, {:ok, {2, 2}})
    await_input(ctx)

    assert buffer_content(ctx) == "(a\nother\n(b\n"
  end

  test "Ex normal waits for the macro's motion after a suspended match" do
    ctx = with_parser("(a)xyz")
    buffer = ctx.buffer

    send_keys_sync(ctx, "qa%lq")
    assert_receive {:parser_query, recording, ^buffer, _, {:match_item, {0, 0}}, _}
    GenServer.reply(recording, {:ok, {0, 2}})
    await_input(ctx)

    send_keys_sync(ctx, "0:normal @ax<CR>")
    assert_receive {:parser_query, playback, ^buffer, _, {:match_item, {0, 0}}, _}
    assert buffer_content(ctx) == "(a)xyz"
    GenServer.reply(playback, {:ok, {0, 2}})
    await_input(ctx)

    assert buffer_content(ctx) == "(a)yz"
  end

  @tag :tmp_dir
  test "Ex normal continues in the buffer reached by its resumed macro", %{tmp_dir: dir} do
    parser = start_supervised!({ParserQueryFixture, self()})
    source = Path.join(dir, "source.txt")
    destination = Path.join(dir, "destination.txt")
    File.write!(source, "(a)source")
    File.write!(destination, "destination")

    ctx =
      start_editor("(a)source",
        file_path: source,
        parser_manager: parser,
        parser_query_timeout: deadline()
      )

    source_buffer = ctx.buffer
    :ok = Minga.API.open(destination, ctx.editor)
    destination_buffer = active_buffer(ctx)
    assert Buffer.file_path(destination_buffer) == destination
    release_opened_buffer_on_exit(destination_buffer)
    :ok = Minga.API.open(source, ctx.editor)
    steps = Enum.map(~c"%:bnext\r", &{&1, 0})

    :sys.replace_state(ctx.editor, fn state ->
      recorder = MacroRecorder.put_macro(Editing.macro_recorder(state), "a", steps)
      Editing.set_macro_recorder(state, recorder)
    end)

    send_keys_sync(ctx, ":normal @ax<CR>")
    assert_receive {:parser_query, reply, ^source_buffer, _, {:match_item, {0, 0}}, _}
    assert active_buffer(ctx) == source_buffer
    assert Buffer.content(source_buffer) == "(a)source"
    assert Buffer.content(destination_buffer) == "destination"

    GenServer.reply(reply, {:ok, {0, 2}})
    await_input(ctx)

    assert active_buffer(ctx) == destination_buffer
    assert Buffer.content(source_buffer) == "(a)source"
    assert Buffer.content(destination_buffer) == "estination"
  end

  for {scope, command} <- [{:global, "g/^[(]/.normal @ax"}, {:range, "1,2normal @ax"}] do
    test "#{scope} normal finishes successor queries inside a replay before visiting another row" do
      ctx = with_parser("(a)(b)xyz\n(a)(b)xyz\n")
      buffer = ctx.buffer

      send_keys_sync(ctx, "qa%l%lq")
      assert_receive {:parser_query, recording, ^buffer, _, {:match_item, {0, 0}}, _}
      GenServer.reply(recording, {:ok, {0, 2}})
      assert_receive {:parser_query, recording, ^buffer, _, {:match_item, {0, 3}}, _}
      GenServer.reply(recording, {:ok, {0, 5}})
      await_input(ctx)

      send_keys_sync(ctx, ":#{unquote(command)}<CR>")

      for row <- [0, 1] do
        assert_receive {:parser_query, first, ^buffer, seq, {:match_item, {^row, 0}}, _}
        GenServer.reply(first, {:ok, {row, 2}})
        assert_receive {:parser_query, second, ^buffer, ^seq, {:match_item, {^row, 3}}, _}
        assert List.first(Buffer.lines(buffer, row, 1)) == "(a)(b)xyz"
        GenServer.reply(second, {:ok, {row, 5}})
      end

      await_input(ctx)
      assert buffer_content(ctx) == "(a)(b)yz\n(a)(b)yz\n"
    end
  end

  @tag :tmp_dir
  test "quickfix normal finishes replay before moving to the next file", %{tmp_dir: dir} do
    parser = start_supervised!({ParserQueryFixture, self()})
    first = Path.join(dir, "first.txt")
    second = Path.join(dir, "second.txt")
    content = "(a)xyz"
    File.write!(first, content)
    File.write!(second, content)

    ctx =
      start_editor(content,
        file_path: first,
        parser_manager: parser,
        parser_query_timeout: deadline()
      )

    first_buffer = ctx.buffer

    send_keys_sync(ctx, "qa%lq")
    assert_receive {:parser_query, recording, ^first_buffer, _, {:match_item, {0, 0}}, _}
    GenServer.reply(recording, {:ok, {0, 2}})
    await_input(ctx)

    rows = for path <- [first, second], do: {{path, {0, 0}, :file}, content}
    list = Quickfix.replace(:search, "Search project", rows, dir)
    :sys.replace_state(ctx.editor, &State.put_quickfix(&1, list))

    :ok = Minga.API.execute({:execute_ex_command, {:quickfix_do, "normal @ax"}}, ctx.editor)
    assert_receive {:parser_query, first_reply, ^first_buffer, _, {:match_item, {0, 0}}, _}
    assert active_buffer(ctx) == first_buffer
    assert Buffer.content(first_buffer) == content
    GenServer.reply(first_reply, {:ok, {0, 2}})

    assert_receive {:parser_query, second_reply, second_buffer, _, {:match_item, {0, 0}}, _}
    assert Buffer.file_path(second_buffer) == second
    release_opened_buffer_on_exit(second_buffer)
    assert Buffer.content(first_buffer) == "(a)yz"
    assert Buffer.content(second_buffer) == content
    GenServer.reply(second_reply, {:ok, {0, 2}})
    await_input(ctx)

    assert Buffer.content(second_buffer) == "(a)yz"
  end

  test "a resolved cross-line match records a jump and a later miss does not" do
    ctx = with_parser("[\n  :a\n]\ntail\n")
    buffer = ctx.buffer
    send_keys_sync(ctx, "%")
    assert_receive {:parser_query, match_reply, ^buffer, _, {:match_item, {0, 0}}, _}
    GenServer.reply(match_reply, {:ok, {2, 0}})
    await_input(ctx)

    send_keys_sync(ctx, "j0%<C-o>A!<Esc>")
    assert_receive {:parser_query, miss_reply, ^buffer, _, {:match_item, {3, 0}}, _}
    GenServer.reply(miss_reply, {:ok, nil})
    await_input(ctx)
    assert buffer_content(ctx) == "[!\n  :a\n]\ntail\n"
  end

  test "the full counted match operator commits one edit and one register" do
    ctx = with_parser("(a)(b) tail")
    buffer = ctx.buffer
    send_keys_sync(ctx, "2d%")
    assert_receive {:parser_query, first, ^buffer, sequence, {:match_item, {0, 0}}, _}
    GenServer.reply(first, {:ok, {0, 2}})
    assert_receive {:parser_query, second, ^buffer, ^sequence, {:match_item, {0, 3}}, _}
    assert buffer_content(ctx) == "(a)(b) tail"
    assert editor_mode(ctx) == :operator_pending

    GenServer.reply(second, {:ok, {0, 5}})
    await_input(ctx)
    assert buffer_content(ctx) == " tail"
    assert unnamed_register(ctx) == {"(a)(b)", :charwise}

    send_keys_sync(ctx, "u")
    assert buffer_content(ctx) == "(a)(b) tail"
  end

  for failure <- [:cancel, :stale, :timeout] do
    test "#{failure} during the second counted match cannot publish the first edit or register" do
      ctx = with_parser("(a)(b) tail")
      buffer = ctx.buffer
      send_keys_sync(ctx, "yy2d%")
      assert_receive {:parser_query, first, ^buffer, sequence, {:match_item, {0, 0}}, _}
      GenServer.reply(first, {:ok, {0, 2}})
      assert_receive {:parser_query, second, ^buffer, ^sequence, {:match_item, {0, 3}}, _}
      assert buffer_content(ctx) == "(a)(b) tail"
      assert unnamed_register(ctx) == {"(a)(b) tail\n", :linewise}

      expected =
        case unquote(failure) do
          :cancel ->
            send_keys_sync(ctx, "x<C-g>")
            "(a)(b) tail"

          :stale ->
            :ok = Buffer.insert_text(buffer, "X")
            "X(a)(b) tail"

          :timeout ->
            send(ctx.editor, {:ordered_input_timeout, Ordered.waiting_for(editor_state(ctx))})
            await_input(ctx)
            "(a)(b) tail"
        end

      GenServer.reply(second, {:ok, {0, 5}})
      await_input(ctx)
      assert buffer_content(ctx) == expected
      assert unnamed_register(ctx) == {"(a)(b) tail\n", :linewise}
      assert editor_mode(ctx) == :normal
    end
  end

  test "a structural change preserves operator mode until commit and dot repeats at the new target" do
    ctx = with_parser("one two")
    buffer = ctx.buffer
    send_keys_sync(ctx, "cif")
    assert_receive {:parser_query, first, ^buffer, _, {:textobject, {0, 0}, "function.inside"}, _}
    send_keys_sync(ctx, "X<Esc>w")
    assert editor_mode(ctx) == :operator_pending
    assert buffer_content(ctx) == "one two"

    GenServer.reply(first, {:ok, {0, 0, 0, 3}})
    await_input(ctx)
    assert buffer_content(ctx) == "X two"
    assert buffer_cursor(ctx) == {0, 2}

    send_keys_sync(ctx, ".")

    assert_receive {:parser_query, second, ^buffer, _, {:textobject, {0, 2}, "function.inside"},
                    _}

    GenServer.reply(second, {:ok, {0, 2, 0, 5}})
    await_input(ctx)
    assert buffer_content(ctx) == "X X"
    assert editor_mode(ctx) == :normal
  end

  for {route, action} <- [key: "Act menu key", pointer: "Act menu pointer", equals: "Visual ="] do
    test "#{action} applies parser indentation to the selection and finishes in Normal" do
      ctx = with_parser(@misindented)

      reply = hold_last_indent(ctx, unquote(route))

      assert buffer_content(ctx) == @misindented

      GenServer.reply(reply, {:ok, 2})
      await_input(ctx)

      assert buffer_content(ctx) == "header\none\n    two\ntail\n"
      assert editor_mode(ctx) == :normal
    end
  end

  test "Format selection keeps a later buffer edit and discards the whole indentation plan" do
    ctx = with_parser(@misindented)
    buffer = ctx.buffer
    reply = hold_last_indent(ctx, :key)

    cursor = buffer_cursor(ctx)
    :ok = Buffer.move_to(buffer, {0, 0})
    :ok = Buffer.insert_text(buffer, "edited ")
    :ok = Buffer.move_to(buffer, cursor)

    GenServer.reply(reply, {:ok, 2})
    await_input(ctx)

    assert buffer_content(ctx) == "edited " <> @misindented
    assert editor_mode(ctx) == :normal
  end

  @tag :tmp_dir
  test "switching buffers during Format selection draws Normal and drops the reply", %{
    tmp_dir: dir
  } do
    ctx = with_parser(@misindented)
    original = ctx.buffer
    other = Path.join(dir, "other.txt")
    File.write!(other, "elsewhere\n")
    reply = hold_last_indent(ctx, :pointer)

    # Finish handling the previous parser round before capturing the switch frame.
    assert editor_mode(ctx) == :visual
    frame = HeadlessPort.prepare_await(ctx.port)
    :ok = Minga.API.open(other, ctx.editor)
    destination = active_buffer(ctx)
    release_opened_buffer_on_exit(destination)

    assert_normal_frame(frame, "other.txt")

    GenServer.reply(reply, {:ok, 2})
    await_input(ctx)

    assert Buffer.file_path(destination) == other
    assert active_buffer(ctx) == destination
    assert Buffer.content(destination) == "elsewhere\n"
    assert Buffer.content(original) == @misindented
    assert editor_mode(ctx) == :normal
  end

  @tag :tmp_dir
  test "leaving and returning to the source tab cannot revive its pending Format selection", %{
    tmp_dir: dir
  } do
    source = Path.join(dir, "source.txt")
    other = Path.join(dir, "other.txt")
    File.write!(source, @misindented)
    File.write!(other, @misindented)
    ctx = with_parser(@misindented, file_path: source)
    original = ctx.buffer

    :ok = Minga.API.open(other, ctx.editor)
    destination = active_buffer(ctx)
    release_opened_buffer_on_exit(destination)
    %{workspace: workspace} = send_keys_sync(ctx, "jVj")
    context = TabContext.snapshot(workspace)
    send_keys_sync(ctx, "<Esc>")
    :ok = Minga.API.execute(:buffer_prev, ctx.editor)
    assert active_buffer(ctx) == original
    {source_tab, other_tab} = insert_background_tab(ctx, "other.txt", context)

    reply = hold_last_indent(ctx, :key)

    :ok = Minga.API.execute(:buffer_next, ctx.editor)
    assert active_tab_id(ctx) == other_tab
    assert active_buffer(ctx) == destination
    assert editor_mode(ctx) == :visual

    :ok = Minga.API.execute(:buffer_prev, ctx.editor)
    assert active_tab_id(ctx) == source_tab

    assert active_buffer(ctx) == original
    assert editor_mode(ctx) == :normal

    GenServer.reply(reply, {:ok, 2})
    await_input(ctx)
    assert Buffer.content(original) == @misindented
    assert Buffer.content(destination) == @misindented
  end

  @tag :tmp_dir
  test "losing the source buffer during Format selection draws Normal on the replacement frame",
       %{
         tmp_dir: dir
       } do
    ctx = with_parser(@misindented)
    original = ctx.buffer
    path = Path.join(dir, "survivor.txt")
    File.write!(path, "survivor\n")
    :ok = Minga.API.open(path, ctx.editor)
    survivor = active_buffer(ctx)
    release_opened_buffer_on_exit(survivor)
    :ok = Minga.API.execute(:buffer_prev, ctx.editor)
    assert active_buffer(ctx) == original
    reply = hold_last_indent(ctx, :key)

    assert editor_mode(ctx) == :visual
    frame = HeadlessPort.prepare_await(ctx.port)
    :ok = GenServer.stop(original)
    assert_normal_frame(frame, "survivor.txt")

    GenServer.reply(reply, {:ok, 2})
    await_input(ctx)
    assert active_buffer(ctx) == survivor
    assert Buffer.content(survivor) == "survivor\n"
  end

  test "Ctrl-G in either reindent operator phase discards edits and dependent input" do
    for phase <- [:object, :indent] do
      ctx = with_parser("  original\nchild")
      buffer = ctx.buffer
      send_keys_sync(ctx, "=if")

      assert_receive {:parser_query, object, ^buffer, seq,
                      {:textobject, {0, 0}, "function.inside"}, _}

      late =
        case phase do
          :object ->
            object

          :indent ->
            GenServer.reply(object, {:ok, {0, 0, 1, 5}})
            assert_receive {:parser_query, first, ^buffer, ^seq, {:indent, 0}, _}
            GenServer.reply(first, {:ok, 0})
            assert_receive {:parser_query, second, ^buffer, ^seq, {:indent, 1}, _}
            second
        end

      send_keys_sync(ctx, "x")
      assert editor_mode(ctx) == :operator_pending
      assert buffer_content(ctx) == "  original\nchild"
      send_key_sync(ctx, ?g, 0x02)
      GenServer.reply(late, {:ok, 3})
      await_input(ctx)

      assert editor_mode(ctx) == :normal
      assert buffer_content(ctx) == "  original\nchild"
      send_keys_sync(ctx, "j0x")
      assert buffer_content(ctx) == "  original\nhild"
    end
  end

  test "recording a cancelled operator does not leave a dangling operator in its macro" do
    ctx = with_parser("one two three")
    buffer = ctx.buffer
    send_keys_sync(ctx, "qacif")
    assert_receive {:parser_query, late, ^buffer, _, {:textobject, {0, 0}, "function.inside"}, _}

    send_keys_sync(ctx, "<C-g>wxq0@a")
    GenServer.reply(late, {:ok, {0, 0, 0, 3}})
    await_input(ctx)

    assert buffer_content(ctx) == "one o three"
    assert editor_mode(ctx) == :normal
  end

  test "a late reply cannot overtake the matching reply of the next bracket motion" do
    ctx = with_parser("(a) (b)")
    buffer = ctx.buffer
    send_keys_sync(ctx, "%")
    assert_receive {:parser_query, first, ^buffer, _, {:match_item, {0, 0}}, _}
    send_key_sync(ctx, ?g, 0x02)

    send_keys_sync(ctx, "4l%x")
    assert_receive {:parser_query, second, ^buffer, _, {:match_item, {0, 4}}, _}
    GenServer.reply(first, {:ok, {0, 2}})
    assert buffer_content(ctx) == "(a) (b)"
    GenServer.reply(second, {:ok, {0, 6}})
    await_input(ctx)
    assert buffer_content(ctx) == "(a) (b"
  end

  test "one ancestor reply drives cached expansion and shrink around the whole selection" do
    ctx = with_parser("prefix\nf(a, b)\ntrail e\u0301\noutside")
    buffer = ctx.buffer
    Buffer.move_to(buffer, {1, 2})
    send_keys_sync(ctx, "vl")

    :ok = Minga.API.execute(:selection_expand, ctx.editor)
    assert_receive {:parser_query, reply, ^buffer, _, {:ancestor_chain, {1, 2}}, _}
    assert buffer_cursor(ctx) == {1, 3}

    # More than 64 raw ranges precede the first step that strictly encloses the selection.
    inner = List.duplicate({1, 2, 1, 3}, 65)
    enclosing = [{1, 2, 1, 4}, {1, 1, 1, 7}, {1, 1, 1, 7}, {0, 0, 3, 0}]
    GenServer.reply(reply, {:ok, inner ++ enclosing})
    await_input(ctx)

    assert smart_selection(ctx) == {{1, 1}, {1, 6}}

    send_gui_action_sync(ctx, {:execute_command, "selection_expand"})
    await_input(ctx)
    assert smart_selection(ctx) == {{0, 0}, {2, 6}}

    send_gui_action_sync(ctx, {:execute_command, "selection_shrink"})
    await_input(ctx)
    assert smart_selection(ctx) == {{1, 1}, {1, 6}}
    refute_received {:parser_query, _, ^buffer, _, _, _}
  end

  test "undo restoring the content version cannot let a stale ancestor expand a visual selection" do
    ctx = with_parser("f(a, b)")
    buffer = ctx.buffer
    Buffer.move_to(buffer, {0, 2})
    send_keys_sync(ctx, "vl")
    before = Buffer.content_with_version(buffer)
    assert smart_selection(ctx) == {{0, 2}, {0, 3}}

    :ok = Minga.API.execute(:selection_expand, ctx.editor)
    assert_receive {:parser_query, reply, ^buffer, _, {:ancestor_chain, {0, 2}}, _}
    :ok = Buffer.insert_text(buffer, "x")
    :ok = Buffer.undo(buffer)
    Buffer.move_to(buffer, {0, 3})
    assert Buffer.content_with_version(buffer) == before

    GenServer.reply(reply, {:ok, [{0, 1, 0, 7}]})
    await_input(ctx)
    assert editor_mode(ctx) == :visual
    assert smart_selection(ctx) == {{0, 2}, {0, 3}}
  end

  test "an edit and undo while the ancestor reply is held cannot publish it" do
    ctx = with_parser("f(a, b)")
    buffer = ctx.buffer
    Buffer.move_to(buffer, {0, 2})
    :ok = Minga.API.execute(:selection_expand, ctx.editor)
    assert_receive {:parser_query, reply, ^buffer, _, {:ancestor_chain, {0, 2}}, _}

    :ok = Buffer.insert_text(buffer, "x")
    Buffer.undo(buffer)
    Buffer.move_to(buffer, {0, 2})
    send_keys_sync(ctx, "x")
    GenServer.reply(reply, {:ok, [{0, 1, 0, 7}, {0, 0, 0, 7}]})
    await_input(ctx)

    assert editor_mode(ctx) == :normal
    assert buffer_content(ctx) == "f(, b)"
    refute_received {:parser_query, _, ^buffer, _, _, _}
  end

  @tag :tmp_dir
  test "a held ancestor reply is retired by a rename at the same sequence", %{
    tmp_dir: dir
  } do
    parser = start_supervised!({ParserQueryFixture, self()})
    original = Path.join(dir, "original.txt")
    renamed = Path.join(dir, "renamed.txt")
    File.write!(original, "f(a, b)")

    ctx =
      start_editor("f(a, b)",
        file_path: original,
        parser_manager: parser,
        parser_query_timeout: deadline()
      )

    buffer = ctx.buffer
    :ok = Buffer.move_to(buffer, {0, 2})

    :ok = Minga.API.execute(:selection_expand, ctx.editor)
    assert_receive {:parser_query, reply, ^buffer, _, {:ancestor_chain, {0, 2}}, _}

    :ok = Buffer.retarget_path(buffer, renamed)
    send_keys_sync(ctx, "x")
    GenServer.reply(reply, {:ok, [{0, 1, 0, 7}, {0, 0, 0, 7}]})
    await_input(ctx)

    assert editor_mode(ctx) == :normal
    assert buffer_content(ctx) == "f(, b)"
    refute_received {:parser_query, _, ^buffer, _, _, _}
  end

  @tag :tmp_dir
  test "a busy client without selection ranges does not hold up syntax selection", %{tmp_dir: dir} do
    {ctx, client} = syntax_selection_with_client(dir, %{"hoverProvider" => true})
    buffer = ctx.buffer

    :ok = Minga.API.execute(:selection_expand, ctx.editor)
    assert_receive {:parser_query, reply, ^buffer, _, {:ancestor_chain, {0, 0}}, _}
    GenServer.reply(reply, {:ok, [{0, 0, 0, 4}]})
    await_input(ctx)

    assert smart_selection(ctx) == {{0, 0}, {0, 3}}
    refute_received {:selection_admission, ^client, _}
  end

  @tag :tmp_dir
  test "a capable client that dies and is removed from SyncServer falls back at the original position",
       %{tmp_dir: dir} do
    {ctx, client} = syntax_selection_with_client(dir, %{"selectionRangeProvider" => true})
    buffer = ctx.buffer

    send(ctx.editor, {:minga_input, {:gui_action, {:execute_command, "selection_expand"}}})
    assert_receive {:selection_admission, ^client, worker}
    trigger_selection_client_loss(buffer, client, worker, :client_exited)

    assert_receive {:parser_query, reply, ^buffer, _, {:ancestor_chain, {0, 0}}, _}
    GenServer.reply(reply, {:ok, [{0, 0, 0, 4}]})
    await_input(ctx)
    assert smart_selection(ctx) == {{0, 0}, {0, 3}}
  end

  @tag :tmp_dir
  test "a replaced client that emits :client_replaced falls back to syntax selection for smart selection_expand",
       %{tmp_dir: dir} do
    {ctx, client} = syntax_selection_with_client(dir, %{"selectionRangeProvider" => true})
    buffer = ctx.buffer

    send(ctx.editor, {:minga_input, {:gui_action, {:execute_command, "selection_expand"}}})
    assert_receive {:selection_admission, ^client, worker}
    trigger_selection_client_loss(buffer, client, worker, :client_replaced)

    assert_receive {:parser_query, reply, ^buffer, _, {:ancestor_chain, {0, 0}}, _}
    GenServer.reply(reply, {:ok, [{0, 0, 0, 4}]})
    await_input(ctx)
    assert smart_selection(ctx) == {{0, 0}, {0, 3}}
  end

  for loss <- [:client_replaced, :client_unavailable, :client_exited] do
    @tag :tmp_dir
    test "lsp-only selection_range publishes an unavailability error on #{loss} when detached",
         %{tmp_dir: dir} do
      {ctx, client} = syntax_selection_with_client(dir, %{"selectionRangeProvider" => true})
      buffer = ctx.buffer

      Call.replace_state(ctx.editor, &LspActions.selection_range/1)
      assert_receive {:selection_admission, ^client, worker}
      trigger_selection_client_loss(buffer, client, worker, unquote(loss))
      await_input(ctx)

      assert editor_mode(ctx) == :normal
      assert buffer_cursor(ctx) == {0, 0}
      refute_received {:parser_query, _, ^buffer, _, _, _}

      assert [%{title: "Language server is unavailable", level: :error}] =
               editor_state(ctx).feedback.notifications.items
    end
  end

  for loss <- [:client_exited, :client_replaced] do
    @tag :tmp_dir
    test "#{loss} after SyncServer removal cannot restart selection on a changed revision",
         %{tmp_dir: dir} do
      {ctx, client} = syntax_selection_with_client(dir, %{"selectionRangeProvider" => true})
      buffer = ctx.buffer

      send(ctx.editor, {:minga_input, {:gui_action, {:execute_command, "selection_expand"}}})
      assert_receive {:selection_admission, ^client, worker}
      :ok = Buffer.insert_text(buffer, "changed ")
      trigger_selection_client_loss(buffer, client, worker, unquote(loss))
      await_input(ctx)

      assert editor_mode(ctx) == :normal
      assert buffer_content(ctx) == "changed f(a, b)"
      refute_received {:parser_query, _, ^buffer, _, _, _}
    end
  end

  for rejection <- [:stale_document, :unsupported], attachment <- [:attached, :detached] do
    @tag :tmp_dir
    test "#{rejection} during LSP selection admission does not fall back (#{attachment})", %{
      tmp_dir: dir
    } do
      {ctx, client} = syntax_selection_with_client(dir, %{"selectionRangeProvider" => true})
      buffer = ctx.buffer

      send(ctx.editor, {:minga_input, {:gui_action, {:execute_command, "selection_expand"}}})
      assert_receive {:selection_admission, ^client, worker}
      worker_ref = Process.monitor(worker)
      if unquote(attachment) == :detached, do: detach_with_replacement(buffer, client)
      send(client, {:reject, unquote(rejection)})
      assert_receive {:DOWN, ^worker_ref, :process, ^worker, _}
      await_input(ctx)

      assert editor_mode(ctx) == :normal
      assert buffer_cursor(ctx) == {0, 0}
      refute_received {:parser_query, _, ^buffer, _, _, _}
    end
  end

  test "a dropped symbol reply retires picker dependents; a successful reply feeds the picker" do
    ctx = with_parser("one\nsecond")
    buffer = ctx.buffer
    send_keys_sync(ctx, "<SPC>si")
    assert_receive {:parser_query, dropped, ^buffer, _, :document_symbols, _}
    send_keys_sync(ctx, "x")
    key = Ordered.waiting_for(editor_state(ctx))
    send(ctx.editor, {:ordered_input_timeout, key})
    await_input(ctx)
    refute picker_open?(ctx)
    assert buffer_content(ctx) == "one\nsecond"

    :ok = Minga.API.execute(:document_symbols, ctx.editor)
    assert_receive {:parser_query, reply, ^buffer, _, :document_symbols, _}
    send_keys_sync(ctx, "second<CR>")
    GenServer.reply(dropped, {:ok, [symbol("second", 0)]})
    GenServer.reply(reply, {:ok, [symbol("first", 0), symbol("second", 1)]})
    await_input(ctx)
    refute picker_open?(ctx)
    assert buffer_cursor(ctx) == {1, 0}
    assert buffer_content(ctx) == "one\nsecond"
  end

  test "a nested macro continues inside playback before physical keys behind its parser motion" do
    ctx = with_parser("abc def ghi")
    buffer = ctx.buffer
    send_keys_sync(ctx, "qa%l")
    assert_receive {:parser_query, record, ^buffer, _, {:match_item, {0, 0}}, _}
    GenServer.reply(record, {:ok, {0, 4}})
    await_input(ctx)
    send_keys_sync(ctx, "q0qb@a")
    assert_receive {:parser_query, nested_record, ^buffer, _, {:match_item, {0, 0}}, _}
    GenServer.reply(nested_record, {:ok, {0, 4}})
    await_input(ctx)
    send_keys_sync(ctx, "lq0@bx")
    assert_receive {:parser_query, playback, ^buffer, _, {:match_item, {0, 0}}, _}
    GenServer.reply(playback, {:ok, {0, 4}})
    await_input(ctx)
    assert buffer_content(ctx) == "abc de ghi"
  end

  test "a dead parser releases the wait and does not turn a pending change into Insert" do
    parser = start_supervised!({ParserQueryFixture, self()})
    ctx = start_editor("(a) tail", parser_manager: parser, parser_query_timeout: deadline())
    buffer = ctx.buffer
    send_keys_sync(ctx, "c%x")
    assert_receive {:parser_query, _dropped, ^buffer, _, {:match_item, {0, 0}}, _}
    stop_supervised!(ParserQueryFixture)
    await_input(ctx)
    assert editor_mode(ctx) == :normal
    assert buffer_content(ctx) == "a) tail"
  end

  @tag :tmp_dir
  test "a switch away and back retires a wait and its dependents, even at the same source revision",
       %{tmp_dir: dir} do
    parser = start_supervised!({ParserQueryFixture, self()})
    original = Path.join(dir, "one.txt")
    other = Path.join(dir, "two.txt")
    File.write!(original, "(a)")
    File.write!(other, "other")

    ctx =
      start_editor("(a)",
        file_path: original,
        parser_manager: parser,
        parser_query_timeout: deadline()
      )

    buffer = ctx.buffer

    send_keys_sync(ctx, "%x")
    assert_receive {:parser_query, late, ^buffer, _, {:match_item, {0, 0}}, _}
    assert :ok = Minga.API.open(other, ctx.editor)
    assert :ok = Minga.API.open(original, ctx.editor)

    GenServer.reply(late, {:ok, {0, 2}})
    await_input(ctx)
    assert buffer_cursor(ctx) == {0, 0}
    assert buffer_content(ctx) == "(a)"
  end

  @tag :tmp_dir
  test "closing a waiting buffer never sends its queued key to the surviving buffer", %{
    tmp_dir: dir
  } do
    ctx = with_parser("(a)")
    original = ctx.buffer
    path = Path.join(dir, "survivor.txt")
    File.write!(path, "survivor")
    assert :ok = Minga.API.open(path, ctx.editor)
    survivor = active_buffer(ctx)
    assert :ok = Minga.API.execute(:buffer_prev, ctx.editor)
    assert active_buffer(ctx) == original

    send_keys_sync(ctx, "%x")
    assert_receive {:parser_query, late, ^original, _, {:match_item, {0, 0}}, _}

    :ok = GenServer.stop(original)
    GenServer.reply(late, {:ok, {0, 2}})
    await_input(ctx)

    assert active_buffer(ctx) == survivor
    assert Buffer.content(survivor) == "survivor"
  end

  defp with_parser(text, opts \\ []) do
    parser =
      start_supervised!(Supervisor.child_spec({ParserQueryFixture, self()}, id: make_ref()))

    start_editor(text, [parser_manager: parser, parser_query_timeout: deadline()] ++ opts)
  end

  defp insert_background_tab(ctx, label, context) do
    %{shell_runtime: runtime} = editor_state(ctx)

    {tab_bar, tab} =
      runtime |> Runtime.state() |> ShellState.tab_bar() |> TabBar.insert(:file, label)

    tab_bar = TabBar.update_context(tab_bar, tab.id, context)

    Call.replace_state(ctx.editor, fn state ->
      runtime = state.shell_runtime
      shell = runtime |> Runtime.state() |> ShellState.install_tab_bar(tab_bar)
      %{state | shell_runtime: Runtime.install_traditional_state(runtime, shell)}
    end)

    {tab_bar.active_id, tab.id}
  end

  defp active_tab_id(ctx) do
    %{shell_runtime: runtime} = editor_state(ctx)
    Runtime.active_tab(runtime).id
  end

  defp assert_normal_frame(frame, filename) do
    assert {:ok, %{grid: grid, height: height}} = HeadlessPort.collect_frame(frame)
    modeline = grid |> Enum.at(height - 2) |> Enum.map_join(& &1.char)
    assert modeline =~ filename
    assert modeline =~ "NORMAL"
  end

  defp hold_last_indent(ctx, route) do
    buffer = ctx.buffer
    {:ok, :spaces} = Buffer.set_option(buffer, :indent_with, :spaces)
    {:ok, 2} = Buffer.set_option(buffer, :tab_width, 2)
    send_keys_sync(ctx, "jVj")
    reindent_selection(ctx, route)

    assert_receive {:parser_query, first, ^buffer, sequence, {:indent, 1}, _}

    if route != :equals do
      assert editor_mode(ctx) == :visual
    end

    GenServer.reply(first, {:ok, 0})
    assert_receive {:parser_query, last, ^buffer, ^sequence, {:indent, 2}, _}
    last
  end

  defp reindent_selection(ctx, :equals), do: send_keys_sync(ctx, "=")
  defp reindent_selection(ctx, :key), do: send_keys_sync(ctx, "g.f")

  defp reindent_selection(ctx, :pointer) do
    state = send_keys_sync(ctx, "g.")
    model = state |> ActMenuWorkflow.current() |> ActMenu.model()
    assert %{id: action} = Enum.find(model.rows, &(&1.label == "Format selection"))
    send_gui_action_sync(ctx, {:act_menu_action, model.id, action})
  end

  defp smart_selection(ctx),
    do: {ctx |> editor_state() |> Editing.visual_anchor(), buffer_cursor(ctx)}

  defp syntax_selection_with_client(dir, capabilities) do
    path = Path.join(dir, "selection.txt")
    text = "f(a, b)"
    File.write!(path, text)
    ctx = with_parser(text, file_path: path)
    owner = self()

    client =
      start_supervised!(
        Supervisor.child_spec(
          {Task,
           fn ->
             Metadata.publish(capabilities, :utf16)
             send(owner, {:selection_client_ready, self()})

             receive do
               {:"$gen_cast",
                {:request_document_async, _, _, _, "textDocument/selectionRange", _, caller, ref}} ->
                 send(owner, {:selection_admission, self(), caller})

                 receive do
                   {:reject, reason} -> send(caller, {:lsp_response, ref, {:error, reason}})
                   :finish -> :ok
                 end

               {:"$gen_call", from,
                {:request_document, _, _, _, "textDocument/selectionRange", _, _, _}} ->
                 send(owner, {:selection_admission, self(), elem(from, 0)})

                 receive do
                   {:reject, reason} -> GenServer.reply(from, {:error, reason})
                   :finish -> :ok
                 end

               :finish ->
                 :ok
             end
           end},
          id: make_ref()
        )
      )

    assert_receive {:selection_client_ready, ^client}
    SyncServer.put_clients(ctx.buffer, [client])
    on_exit(fn -> SyncServer.remove_buffer(ctx.buffer) end)
    {ctx, client}
  end

  defp detach_with_replacement(buffer, client) do
    replacement = start_supervised!(Supervisor.child_spec({Agent, fn -> :ok end}, id: make_ref()))
    SyncServer.put_clients(buffer, [replacement])
    refute client in SyncServer.clients_for_buffer(buffer)
    replacement
  end

  defp trigger_selection_client_loss(buffer, client, worker, loss) do
    worker_ref = Process.monitor(worker)

    case loss do
      :client_replaced ->
        detach_with_replacement(buffer, client)
        send(client, {:reject, :client_replaced})

      :client_unavailable ->
        SyncServer.put_clients(buffer, [])
        refute client in SyncServer.clients_for_buffer(buffer)
        send(client, {:reject, :client_unavailable})

      :client_exited ->
        SyncServer.put_clients(buffer, [])
        refute client in SyncServer.clients_for_buffer(buffer)
        client_ref = Process.monitor(client)
        send(client, :finish)
        assert_receive {:DOWN, ^client_ref, :process, ^client, :normal}
    end

    assert_receive {:DOWN, ^worker_ref, :process, ^worker, _}
  end

  defp unnamed_register(ctx),
    do: ctx |> editor_state() |> Editing.registers() |> Registers.get("")

  defp deadline, do: Application.fetch_env!(:ex_unit, :assert_receive_timeout)

  defp release_opened_buffer_on_exit(buffer) do
    # The application supervises opened files, and ExUnit reuses :tmp_dir on repeat.
    on_exit(fn -> DynamicSupervisor.terminate_child(Minga.Buffer.Supervisor, buffer) end)
  end

  defp node({row, col}, {last, end_col}),
    do: %StructuralNavResult{
      start_row: row,
      start_col: col,
      end_row: last,
      end_col: end_col,
      type_name: "node"
    }

  defp symbol(name, row), do: %Symbol{kind: :function, name: name, range: {row, 0, row, 3}}
end
