defmodule MingaEditor.Input.OrderedParserTest do
  @moduledoc """
  Regression tests for the ParserKeyOrder TLA+ properties across `Input.Ordered`,
  `Input.ParserQuery`, all non-blocking parser query paths, nested macro/dot
  replay, `Ctrl-G` wait cancellation, target fencing, multi-round sequence
  pinning, timeout fallback, and architectural non-blocking guardrails.
  """

  use Minga.Test.EditorCase, async: true, rendering: :disabled

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Language.Symbol
  alias Minga.Parser.EventCorrelation
  alias Minga.Parser.StructuralNavResult
  alias MingaEditor.Input.Ordered
  alias MingaEditor.MacroRecorder

  @moduletag :tmp_dir
  @ctrl_g {?g, 0x02}

  defmodule FakeParser do
    @moduledoc false

    @spec start_link(pid()) :: {:ok, pid()}
    def start_link(test_pid) do
      {:ok, spawn_link(fn -> loop(test_pid) end)}
    end

    defp loop(test_pid) do
      receive do
        {:"$gen_call", from, {:subscribe, _pid}} ->
          GenServer.reply(from, :ok)
          loop(test_pid)

        {:"$gen_call", from, {:register_buffer_correlated, _buf, _cfg, _label}} ->
          GenServer.reply(from, EventCorrelation.new(make_ref(), 0))
          loop(test_pid)

        {:"$gen_call", from, {:unregister_buffer, _buf}} ->
          GenServer.reply(from, :ok)
          loop(test_pid)

        {:"$gen_call", from, {:set_visible, _buffers}} ->
          GenServer.reply(from, :ok)
          loop(test_pid)

        {:"$gen_call", from, {:evict_inactive, _protected, _ttl, _opts}} ->
          GenServer.reply(from, [])
          loop(test_pid)

        {:"$gen_call", from, {:buffer_id, _buf}} ->
          GenServer.reply(from, 1)
          loop(test_pid)

        {:"$gen_call", from, :available?} ->
          GenServer.reply(from, true)
          loop(test_pid)

        {:"$gen_call", from, {:query, buffer, sequence, query, _timeout}} ->
          send(test_pid, {:parser_query, buffer, sequence, query, from})
          loop(test_pid)

        {:"$gen_cast", _msg} ->
          loop(test_pid)

        :stop ->
          :ok
      end
    end
  end

  defp start_mocked_editor(content, opts \\ []) do
    test_pid = self()
    {:ok, parser} = FakeParser.start_link(test_pid)
    on_exit(fn -> send(parser, :stop) end)

    opts =
      Keyword.merge(
        [
          filetype: :elixir,
          parser_manager: parser,
          parser_query_timeout: Application.fetch_env!(:ex_unit, :assert_receive_timeout)
        ],
        opts
      )

    ctx = start_editor(content, opts)
    Map.put(ctx, :fake_parser, parser)
  end

  defp enqueue_raw_keys(ctx, sequence) do
    Enum.each(decode_keys(sequence), fn {cp, mods} ->
      send(ctx.editor, {:minga_input, {:key_press, cp, mods}})
    end)

    # Barrier without awaiting parser waits: proves Editor remains non-blocking.
    assert is_atom(GenServer.call(ctx.editor, :api_mode))
    :ok
  end

  defp decode_keys(""), do: []
  defp decode_keys("<SPC>" <> rest), do: [{?\s, 0} | decode_keys(rest)]
  defp decode_keys("<Esc>" <> rest), do: [{27, 0} | decode_keys(rest)]
  defp decode_keys("<CR>" <> rest), do: [{13, 0} | decode_keys(rest)]
  defp decode_keys("<M-j>" <> rest), do: [{?j, 0x04} | decode_keys(rest)]

  defp decode_keys(<<cp::utf8, rest::binary>>) do
    [{cp, 0} | decode_keys(rest)]
  end

  defp send_raw_key(ctx, cp, mods) do
    send(ctx.editor, {:minga_input, {:key_press, cp, mods}})
    GenServer.call(ctx.editor, :api_mode)
  end

  defp await_idle(ctx) do
    # `:api_mode` drains all earlier Editor mailbox messages (replies, timeouts, casts).
    _ = GenServer.call(ctx.editor, :api_mode)
    state = editor_state(ctx)
    refute Ordered.waiting?(state)
    assert state.interaction.parser_query == nil
    state
  end

  defp assert_non_blocking_responsive(ctx) do
    mode = GenServer.call(ctx.editor, :api_mode)
    assert is_atom(mode)
    state = editor_state(ctx)
    assert state.interaction.parser_query != nil
    assert Ordered.waiting?(state)
  end

  describe "NonBlockingInput + QueueBehindWait + KeyOrder across all 7 parser paths" do
    test "request_textobject_target (]f) does not block editor and runs queued keys after landing" do
      ctx = start_mocked_editor("alpha\n  def bar do\n  c\n  d\n  e\n")
      buf = ctx.buffer

      enqueue_raw_keys(ctx, "]fjj")

      assert_receive {:parser_query, ^buf, seq, {:textobject_target, {0, 0}, :function, :next, 1},
                      from}

      assert_non_blocking_responsive(ctx)
      assert buffer_cursor(ctx) == {0, 0}

      GenServer.reply(from, {:ok, {1, 2}})
      assert seq == 0
      await_idle(ctx)

      assert buffer_cursor(ctx) == {3, 2}
    end

    test "request_textobject (cif) queues insert keys behind wait and inserts cleanly in insert mode" do
      ctx = start_mocked_editor("def foo, do: :ok\n")
      buf = ctx.buffer
      BufferProcess.move_to(buf, {0, 4})

      enqueue_raw_keys(ctx, "cifXYZ<Esc>l")

      assert_receive {:parser_query, ^buf, _seq, {:textobject, {0, 4}, "function.inside"}, from}

      assert_non_blocking_responsive(ctx)
      assert buffer_content(ctx) == "def foo, do: :ok\n"

      GenServer.reply(from, {:ok, {0, 4, 0, 7}})
      await_idle(ctx)

      assert editor_mode(ctx) == :normal
      assert buffer_content(ctx) == "def XYZ, do: :ok\n"
      assert buffer_cursor(ctx) == {0, 7}
    end

    test "request_match_item (d%) deletes range before executing queued trailing keys" do
      ctx = start_mocked_editor("(abc) tail\n")
      buf = ctx.buffer

      enqueue_raw_keys(ctx, "d%A!")
      assert_receive {:parser_query, ^buf, _seq, {:match_item, {0, 0}}, from}
      assert_non_blocking_responsive(ctx)
      assert buffer_content(ctx) == "(abc) tail\n"

      GenServer.reply(from, {:ok, {0, 4}})
      await_idle(ctx)

      assert buffer_content(ctx) == " tail!\n"
    end

    test "request_structural_nav (:nav_parent) moves cursor before running queued edit keys" do
      ctx = start_mocked_editor("def foo, do: :ok\n")
      buf = ctx.buffer
      BufferProcess.move_to(buf, {0, 8})

      send(ctx.editor, {:minga_input, {:gui_action, {:execute_command, "nav_parent"}}})
      enqueue_raw_keys(ctx, "x")

      assert_receive {:parser_query, ^buf, _seq, {:structural_nav, {0, 8}, 0}, from}
      assert_non_blocking_responsive(ctx)
      assert buffer_content(ctx) == "def foo, do: :ok\n"

      GenServer.reply(
        from,
        {:ok,
         %StructuralNavResult{
           start_row: 0,
           start_col: 4,
           end_row: 0,
           end_col: 7,
           type_name: "id"
         }}
      )

      await_idle(ctx)
      assert buffer_content(ctx) == "def oo, do: :ok\n"
      assert buffer_cursor(ctx) == {0, 4}
    end

    test "request_syntax_ancestor (<SPC>cv) pins multi-round chain to origin_seq and aborts on stale round 2" do
      ctx = start_mocked_editor("def foo, do: :ok\n")
      buf = ctx.buffer
      BufferProcess.move_to(buf, {0, 4})

      enqueue_raw_keys(ctx, "<SPC>cv")

      assert_receive {:parser_query, ^buf, seq, {:structural_nav, {0, 4}, 16}, r1_from}

      assert_non_blocking_responsive(ctx)

      GenServer.reply(
        r1_from,
        {:ok,
         %StructuralNavResult{
           start_row: 0,
           start_col: 4,
           end_row: 0,
           end_col: 7,
           type_name: "id"
         }}
      )

      # Round 2 must query with the exact same origin sequence (MultiQueryConsistentSnapshot).
      assert_receive {:parser_query, ^buf, ^seq, {:structural_nav, {0, 4}, 17}, r2_from}

      # If parser rejects round 2 as stale, abort cleanly without entering Visual.
      GenServer.reply(r2_from, {:error, :stale})
      state = await_idle(ctx)

      assert Minga.Editing.mode(state) == :normal
      assert buffer_cursor(ctx) == {0, 4}

      # Round 2 `{:error, :unavailable}` must NOT apply partial round-1 range either.
      BufferProcess.replace_content(buf, "def foo, do: :ok\n")
      BufferProcess.move_to(buf, {0, 4})
      enqueue_raw_keys(ctx, "<SPC>cv")
      assert_receive {:parser_query, ^buf, _s, {:structural_nav, {0, 4}, 16}, u1}

      GenServer.reply(
        u1,
        {:ok,
         %StructuralNavResult{
           start_row: 0,
           start_col: 4,
           end_row: 0,
           end_col: 7,
           type_name: "id"
         }}
      )

      assert_receive {:parser_query, ^buf, _s2, {:structural_nav, {0, 4}, 17}, u2}
      GenServer.reply(u2, {:error, :unavailable})
      state_unavail = await_idle(ctx)

      assert Minga.Editing.mode(state_unavail) == :normal
      assert buffer_cursor(ctx) == {0, 4}

      # `<SPC>cV` (`first_child`) non-`:stale` error must abort macro replay cleanly.
      BufferProcess.replace_content(buf, "def foo, do: :ok\n")
      BufferProcess.move_to(buf, {0, 4})
      enqueue_raw_keys(ctx, "qa<SPC>cV")
      assert_receive {:parser_query, ^buf, _s3, {:structural_nav, {0, 4}, 1}, fc1}

      GenServer.reply(
        fc1,
        {:ok,
         %StructuralNavResult{
           start_row: 0,
           start_col: 4,
           end_row: 0,
           end_col: 7,
           type_name: "id"
         }}
      )

      await_idle(ctx)
      enqueue_raw_keys(ctx, "<Esc>ddq")
      await_idle(ctx)

      BufferProcess.replace_content(buf, "def foo, do: :ok\nkeep\n")
      BufferProcess.move_to(buf, {0, 4})
      enqueue_raw_keys(ctx, "@a")
      assert_receive {:parser_query, ^buf, _s4, {:structural_nav, {0, 4}, 1}, fc2}
      GenServer.reply(fc2, {:error, :unavailable})
      state_fc = await_idle(ctx)

      refute MacroRecorder.replaying?(state_fc.workspace.editing.macro_recorder)
      assert buffer_content(ctx) == "def foo, do: :ok\nkeep\n"

      # Now run a consistent multi-round chain where all rounds evaluate at the same origin seq.
      enqueue_raw_keys(ctx, "<SPC>cv")
      assert_receive {:parser_query, ^buf, seq2, {:structural_nav, {0, 4}, 16}, f1}

      GenServer.reply(
        f1,
        {:ok,
         %StructuralNavResult{
           start_row: 0,
           start_col: 4,
           end_row: 0,
           end_col: 7,
           type_name: "id"
         }}
      )

      assert_receive {:parser_query, ^buf, ^seq2, {:structural_nav, {0, 4}, 17}, f2}

      GenServer.reply(
        f2,
        {:ok,
         %StructuralNavResult{
           start_row: 0,
           start_col: 0,
           end_row: 0,
           end_col: 15,
           type_name: "call"
         }}
      )

      assert_receive {:parser_query, ^buf, ^seq2, {:structural_nav, {0, 4}, 18}, f3}
      GenServer.reply(f3, {:ok, nil})

      state2 = await_idle(ctx)
      assert Minga.Editing.mode(state2) == :visual
    end

    test "request_indent (<CR>) indents before queued typed characters and reindent_range collects plan at one sequence" do
      ctx = start_mocked_editor("def foo do\nbar\nbaz\n")
      buf = ctx.buffer
      BufferProcess.move_to(buf, {0, 10})

      enqueue_raw_keys(ctx, "i<CR>body<Esc>")
      assert_receive {:parser_query, ^buf, _seq, {:indent, 1}, from}
      assert_non_blocking_responsive(ctx)
      assert buffer_content(ctx) == "def foo do\n\nbar\nbaz\n"

      GenServer.reply(from, {:ok, 1})
      await_idle(ctx)
      assert buffer_content(ctx) == "def foo do\n  body\nbar\nbaz\n"

      # Multi-line reindent (2==) pins all line queries to one sequence before atomic commit.
      BufferProcess.move_to(buf, {2, 0})
      enqueue_raw_keys(ctx, "2==A!<Esc>")
      assert_receive {:parser_query, ^buf, seq_l2, {:indent, 2}, f_l2}
      GenServer.reply(f_l2, {:ok, 2})

      assert_receive {:parser_query, ^buf, ^seq_l2, {:indent, 3}, f_l3}
      GenServer.reply(f_l3, {:ok, 1})

      await_idle(ctx)
      assert buffer_content(ctx) == "def foo do\n  body\n    bar!\n  baz\n"

      # Mid-range mutation during `2==` aborts atomically without committing round-1 indent.
      BufferProcess.move_to(buf, {2, 0})
      enqueue_raw_keys(ctx, "2==")
      assert_receive {:parser_query, ^buf, seq_mid, {:indent, 2}, m_l2}
      GenServer.reply(m_l2, {:ok, 0})
      assert_receive {:parser_query, ^buf, ^seq_mid, {:indent, 3}, m_l3}
      BufferProcess.insert_text(buf, "#")
      GenServer.reply(m_l3, {:ok, 0})
      await_idle(ctx)
      assert buffer_content(ctx) == "def foo do\n  body\n#    bar!\n  baz\n"
    end

    test "request_document_symbols (<SPC>si) applies queued picker query on success and retires stale on empty" do
      ctx = start_mocked_editor("def alpha, do: 1\ndef beta, do: 2\n")
      buf = ctx.buffer

      enqueue_raw_keys(ctx, "<SPC>sibeta<CR>")
      assert_receive {:parser_query, ^buf, _seq, :document_symbols, from}
      assert_non_blocking_responsive(ctx)

      symbols = [
        %Symbol{kind: :function, name: "alpha", range: {0, 0, 0, 16}},
        %Symbol{kind: :function, name: "beta", range: {1, 0, 1, 15}}
      ]

      GenServer.reply(from, {:ok, symbols})
      await_idle(ctx)

      assert buffer_cursor(ctx) == {1, 0}
      assert buffer_content(ctx) == "def alpha, do: 1\ndef beta, do: 2\n"

      # Failed / empty symbols: queued picker keys ("dd") must retire stale, never delete a line!
      enqueue_raw_keys(ctx, "<SPC>sidd")
      assert_receive {:parser_query, ^buf, _seq2, :document_symbols, from2}
      GenServer.reply(from2, {:ok, []})
      await_idle(ctx)

      refute picker_open?(ctx)
      assert buffer_content(ctx) == "def alpha, do: 1\ndef beta, do: 2\n"
    end
  end

  describe "Macro, nested-macro, and dot-repeat causal ordering and abort" do
    test "nested macro with async wait preserves causal order before physical keys, and aborts on wait failure without losing physical keys" do
      ctx = start_mocked_editor("(ab) cd\n(ef) gh\n")
      buf = ctx.buffer

      # Record @b: d% then "x" (wait in @b, followed by @b's tail).
      enqueue_raw_keys(ctx, "qbd%x")
      assert_receive {:parser_query, ^buf, _seq1, {:match_item, {0, 0}}, from1}
      GenServer.reply(from1, {:ok, {0, 3}})
      await_idle(ctx)
      enqueue_raw_keys(ctx, "q")
      await_idle(ctx)
      assert buffer_content(ctx) == "cd\n(ef) gh\n"

      # Reset buffer and cursor, record @a calling @b then "A!".
      BufferProcess.replace_content(buf, "(ab) cd\n(ef) gh\n")
      BufferProcess.move_to(buf, {0, 0})
      enqueue_raw_keys(ctx, "qa@b")
      assert_receive {:parser_query, ^buf, _seq2, {:match_item, {0, 0}}, from2}
      GenServer.reply(from2, {:ok, {0, 3}})
      await_idle(ctx)
      enqueue_raw_keys(ctx, "A!<Esc>q")
      await_idle(ctx)
      assert buffer_content(ctx) == "cd!\n(ef) gh\n"

      # Now test causal ordering: run @a on line 1 while typing physical "oZ<Esc>" immediately after.
      BufferProcess.replace_content(buf, "(ab) cd\n(ef) gh\n")
      BufferProcess.move_to(buf, {0, 0})
      enqueue_raw_keys(ctx, "@aoZ<Esc>")

      assert_receive {:parser_query, ^buf, _seq3, {:match_item, {0, 0}}, from3}
      assert_non_blocking_responsive(ctx)
      # Neither @b's tail ("x"), @a's tail ("A!"), nor physical "oZ<Esc>" has run yet.
      assert buffer_content(ctx) == "(ab) cd\n(ef) gh\n"

      GenServer.reply(from3, {:ok, {0, 3}})
      assert_receive {:parser_query, ^buf, _indent_seq, {:indent, 1}, indent_from}
      GenServer.reply(indent_from, {:ok, 0})
      await_idle(ctx)
      # Exact causal order: d% -> x -> A! -> oZ<Esc>
      assert buffer_content(ctx) == "cd!\nZ\n(ef) gh\n"

      # Now test nested macro abort on stale/error: @b fails -> @b and @a tail ("A!") abort,
      # macro recorder is restored clean, and physical "jA?" STILL runs (NoLostKeys).
      BufferProcess.replace_content(buf, "(ab) cd\n(ef) gh\n")
      BufferProcess.move_to(buf, {0, 0})
      enqueue_raw_keys(ctx, "@ajA?<Esc>")

      assert_receive {:parser_query, ^buf, _seq4, {:match_item, {0, 0}}, from4}
      GenServer.reply(from4, {:error, :stale})
      state = await_idle(ctx)

      refute MacroRecorder.recording?(state.workspace.editing.macro_recorder)
      refute MacroRecorder.replaying?(state.workspace.editing.macro_recorder)
      assert buffer_content(ctx) == "(ab) cd\n(ef) gh?\n"
    end

    test "dot repeat (.) replays a wait-producing change and orders follow-up keys after it" do
      ctx = start_mocked_editor("(aa) (bb)\n")
      buf = ctx.buffer

      enqueue_raw_keys(ctx, "c%X<Esc>")
      assert_receive {:parser_query, ^buf, _seq1, {:match_item, {0, 0}}, from1}
      GenServer.reply(from1, {:ok, {0, 3}})
      await_idle(ctx)
      assert buffer_content(ctx) == "X (bb)\n"

      BufferProcess.move_to(buf, {0, 2})
      enqueue_raw_keys(ctx, ".A!")
      assert_receive {:parser_query, ^buf, _seq2, {:match_item, {0, 2}}, from2}
      assert_non_blocking_responsive(ctx)
      GenServer.reply(from2, {:ok, {0, 5}})
      await_idle(ctx)

      assert buffer_content(ctx) == "X X!\n"
    end

    for reason <- [:stale, :timeout, :unavailable] do
      test "dot repeat (.) aborts change tail on {:error, #{inspect(reason)}} without dropping physical keys" do
        ctx = start_mocked_editor("(aa) (bb)\n")
        buf = ctx.buffer

        enqueue_raw_keys(ctx, "c%X<Esc>")
        assert_receive {:parser_query, ^buf, _seq1, {:match_item, {0, 0}}, from1}
        GenServer.reply(from1, {:ok, {0, 3}})
        await_idle(ctx)
        assert buffer_content(ctx) == "X (bb)\n"

        BufferProcess.move_to(buf, {0, 2})
        enqueue_raw_keys(ctx, ".A!<Esc>")
        assert_receive {:parser_query, ^buf, _seq2, {:match_item, {0, 2}}, from2}
        assert_non_blocking_responsive(ctx)

        if unquote(reason) == :timeout do
          wait_key = Ordered.waiting_for(editor_state(ctx))
          send(ctx.editor, {:ordered_input_timeout, wait_key})
        else
          GenServer.reply(from2, {:error, unquote(reason)})
        end

        state = await_idle(ctx)
        refute MacroRecorder.replaying?(state.workspace.editing.macro_recorder)
        assert buffer_content(ctx) == "X (bb)!\n"
      end
    end

    for {label, keys, expected_query, success_reply} <- [
          {
            "]f (goto_textobject)",
            "]f",
            {:textobject_target, {0, 0}, :function, :next, 1},
            {:ok, {1, 0}}
          },
          {
            "% (match_bracket)",
            "%",
            {:match_item, {0, 0}},
            {:ok, {0, 3}}
          },
          {
            "<M-j> (structural_nav)",
            "<M-j>",
            {:structural_nav, {0, 0}, 2},
            {:ok,
             %StructuralNavResult{
               start_row: 0,
               start_col: 4,
               end_row: 0,
               end_col: 7,
               type_name: "id"
             }}
          }
        ] do
      for reason <- [:stale, :timeout, :unavailable] do
        test "parser_motion #{label} aborts macro tail on {:error, #{inspect(reason)}} while {:ok, nil} resumes" do
          initial = "(ab) cd\nkeep me\n"
          ctx = start_mocked_editor(initial)
          buf = ctx.buffer
          expected_query = unquote(Macro.escape(expected_query))
          success_reply = unquote(Macro.escape(success_reply))
          keys = unquote(keys)

          # Non-error miss `{:ok, nil}` preserves normal-mode resume for queued physical keys.
          enqueue_raw_keys(ctx, keys <> "A!<Esc>")
          assert_receive {:parser_query, ^buf, _seq_nil, ^expected_query, nil_from}
          GenServer.reply(nil_from, {:ok, nil})
          await_idle(ctx)
          assert buffer_cursor(ctx) == {0, 7}
          assert buffer_content(ctx) == "(ab) cd!\nkeep me\n"

          # Record macro @a = <motion>dd.
          BufferProcess.replace_content(buf, initial)
          BufferProcess.move_to(buf, {0, 0})
          enqueue_raw_keys(ctx, "qa" <> keys)
          assert_receive {:parser_query, ^buf, _seq_rec, ^expected_query, rec_from}
          GenServer.reply(rec_from, success_reply)
          await_idle(ctx)
          enqueue_raw_keys(ctx, "ddq")
          await_idle(ctx)

          # Replay @a with trailing physical "jA?<Esc>"; failure must abort `dd` and run `jA?`.
          BufferProcess.replace_content(buf, initial)
          BufferProcess.move_to(buf, {0, 0})
          enqueue_raw_keys(ctx, "@ajA?<Esc>")
          assert_receive {:parser_query, ^buf, _seq_play, ^expected_query, play_from}
          assert_non_blocking_responsive(ctx)

          if unquote(reason) == :timeout do
            wait_key = Ordered.waiting_for(editor_state(ctx))
            send(ctx.editor, {:ordered_input_timeout, wait_key})
          else
            GenServer.reply(play_from, {:error, unquote(reason)})
          end

          state = await_idle(ctx)
          refute MacroRecorder.replaying?(state.workspace.editing.macro_recorder)
          assert buffer_content(ctx) == "(ab) cd\nkeep me?\n"
        end
      end
    end
  end

  describe "Ctrl-G wait cancellation and timeout recovery" do
    test "Ctrl-G cancels an in-flight parser wait and drains queued keys immediately" do
      ctx = start_mocked_editor("def foo, do: :ok\n")
      buf = ctx.buffer
      BufferProcess.move_to(buf, {0, 4})

      enqueue_raw_keys(ctx, "cifNEW<Esc>dd")

      assert_receive {:parser_query, ^buf, _seq, {:textobject, {0, 4}, "function.inside"}, from}

      assert_non_blocking_responsive(ctx)

      {cp, mods} = @ctrl_g
      send_raw_key(ctx, cp, mods)
      state = await_idle(ctx)

      assert state.interaction.parser_query == nil
      refute Ordered.waiting?(state)
      assert editor_mode(ctx) == :normal
      assert buffer_content(ctx) == "def foo, do: :ok\n"

      # Late reply after Ctrl-G must be dropped safely as stale.
      GenServer.reply(from, {:ok, {0, 4, 0, 7}})
      GenServer.call(ctx.editor, :api_mode)
      assert buffer_content(ctx) == "def foo, do: :ok\n"

      # Fresh edits continue working normally.
      send_keys_sync(ctx, "0x")
      assert buffer_content(ctx) == "ef foo, do: :ok\n"
    end

    test "timeout message recovers :indent with copy-indent fallback and unblocks queued keys" do
      ctx = start_mocked_editor("  parent\n")
      buf = ctx.buffer
      BufferProcess.move_to(buf, {0, 8})

      enqueue_raw_keys(ctx, "achild<Esc>")
      await_idle(ctx)
      BufferProcess.move_to(buf, {0, 13})

      enqueue_raw_keys(ctx, "i<CR>kid<Esc>")
      assert_receive {:parser_query, ^buf, _seq, {:indent, 1}, _from}
      wait_key = Ordered.waiting_for(editor_state(ctx))
      send(ctx.editor, {:ordered_input_timeout, wait_key})
      await_idle(ctx)

      assert buffer_content(ctx) == "  parentchild\n  kid\n"
    end

    test "timeout on :indent resumes suspended macro and dot-repeat tails with copy-indent fallback" do
      # Macro (@a) containing :indent (`o`) + tail (`kid<Esc>`), followed by physical `A!`
      ctx = start_mocked_editor("  parent\n")
      buf = ctx.buffer
      enqueue_raw_keys(ctx, "qao")
      assert_receive {:parser_query, ^buf, _seq1, {:indent, 1}, rec_from}
      GenServer.reply(rec_from, {:ok, 1})
      await_idle(ctx)
      enqueue_raw_keys(ctx, "kid<Esc>q")
      await_idle(ctx)

      BufferProcess.replace_content(buf, "  parent\n")
      BufferProcess.move_to(buf, {0, 0})
      enqueue_raw_keys(ctx, "@aA!")
      assert_receive {:parser_query, ^buf, _seq2, {:indent, 1}, _macro_from}
      macro_wait_key = Ordered.waiting_for(editor_state(ctx))
      assert macro_wait_key != nil
      send(ctx.editor, {:ordered_input_timeout, macro_wait_key})
      await_idle(ctx)
      assert buffer_content(ctx) == "  parent\n  kid!\n"

      # Dot-repeat (.) containing :indent (`o`) + tail (`kid<Esc>`), followed by physical `A!`
      ctx2 = start_mocked_editor("  parent\n")
      buf2 = ctx2.buffer
      enqueue_raw_keys(ctx2, "okid<Esc>")
      assert_receive {:parser_query, ^buf2, _seq3, {:indent, 1}, dot_setup_from}
      GenServer.reply(dot_setup_from, {:ok, 1})
      await_idle(ctx2)
      assert buffer_content(ctx2) == "  parent\n  kid\n"

      enqueue_raw_keys(ctx2, ".A!")
      assert_receive {:parser_query, ^buf2, _seq4, {:indent, 2}, _dot_from}
      dot_wait_key = Ordered.waiting_for(editor_state(ctx2))
      assert dot_wait_key != nil
      send(ctx2.editor, {:ordered_input_timeout, dot_wait_key})
      await_idle(ctx2)
      assert buffer_content(ctx2) == "  parent\n  kid\n  kid!\n"
    end

    test "stale {:ok, 0} reply on :insert_newline and :insert_line aborts macro instead of resuming" do
      # :insert_newline (`a<CR>`) returning stale {:ok, 0} after an external buffer edit
      ctx = start_mocked_editor("alpha\n")
      buf = ctx.buffer
      BufferProcess.move_to(buf, {0, 4})
      enqueue_raw_keys(ctx, "qaa<CR>")
      assert_receive {:parser_query, ^buf, _seq1, {:indent, 1}, rec1}
      GenServer.reply(rec1, {:ok, 0})
      await_idle(ctx)
      enqueue_raw_keys(ctx, "TAIL<Esc>q")
      await_idle(ctx)

      BufferProcess.replace_content(buf, "alpha\n")
      BufferProcess.move_to(buf, {0, 4})
      enqueue_raw_keys(ctx, "@a<Esc>A!<Esc>")
      assert_receive {:parser_query, ^buf, _seq2, {:indent, 1}, nl_from}

      BufferProcess.replace_content(buf, "CHANGED\n")
      GenServer.reply(nl_from, {:ok, 0})
      state_nl = await_idle(ctx)

      refute MacroRecorder.replaying?(state_nl.workspace.editing.macro_recorder)
      assert buffer_content(ctx) == "CHANGED!\n"

      # :insert_line (`o`) returning stale {:ok, 0} after an external buffer edit
      ctx2 = start_mocked_editor("beta\n")
      buf2 = ctx2.buffer
      enqueue_raw_keys(ctx2, "qao")
      assert_receive {:parser_query, ^buf2, _seq3, {:indent, 1}, rec2}
      GenServer.reply(rec2, {:ok, 0})
      await_idle(ctx2)
      enqueue_raw_keys(ctx2, "TAIL<Esc>q")
      await_idle(ctx2)

      BufferProcess.replace_content(buf2, "beta\n")
      BufferProcess.move_to(buf2, {0, 0})
      enqueue_raw_keys(ctx2, "@a<Esc>A!<Esc>")
      assert_receive {:parser_query, ^buf2, _seq4, {:indent, 1}, line_from}

      BufferProcess.replace_content(buf2, "REPLACED\n")
      GenServer.reply(line_from, {:ok, 0})
      state_line = await_idle(ctx2)

      refute MacroRecorder.replaying?(state_line.workspace.editing.macro_recorder)
      assert buffer_content(ctx2) == "REPLACED!\n"
    end

    test "timeout on <SPC>si (SymbolSource) retires epoch and aborts macro even when dispatching? is false" do
      ctx = start_mocked_editor("def alpha, do: 1\nkeep me\n")
      buf = ctx.buffer

      # Interactive timeout: queued `"dd"` must not leak into `:editor` scope.
      enqueue_raw_keys(ctx, "<SPC>sidd")
      assert_receive {:parser_query, ^buf, _seq1, :document_symbols, _from1}
      wait_key1 = Ordered.waiting_for(editor_state(ctx))
      refute Ordered.dispatching?(editor_state(ctx))
      send(ctx.editor, {:ordered_input_timeout, wait_key1})
      state1 = await_idle(ctx)
      refute Ordered.waiting?(state1)
      refute picker_open?(ctx)
      assert buffer_content(ctx) == "def alpha, do: 1\nkeep me\n"

      # Inside macro `@a`: `<SPC>si<Esc>dd` timing out must abort macro tail `"dd"`.
      enqueue_raw_keys(ctx, "qa<SPC>si")
      assert_receive {:parser_query, ^buf, _seq2, :document_symbols, rec_from}

      GenServer.reply(
        rec_from,
        {:ok, [%Symbol{kind: :function, name: "alpha", range: {0, 0, 0, 16}}]}
      )

      await_idle(ctx)
      enqueue_raw_keys(ctx, "<Esc>ddq")
      await_idle(ctx)

      BufferProcess.replace_content(buf, "def alpha, do: 1\nkeep me\n")
      BufferProcess.move_to(buf, {0, 0})
      enqueue_raw_keys(ctx, "@a")
      assert_receive {:parser_query, ^buf, _seq3, :document_symbols, _macro_from}
      wait_key2 = Ordered.waiting_for(editor_state(ctx))
      send(ctx.editor, {:ordered_input_timeout, wait_key2})
      state2 = await_idle(ctx)
      refute MacroRecorder.replaying?(state2.workspace.editing.macro_recorder)
      assert buffer_content(ctx) == "def alpha, do: 1\nkeep me\n"

      # Direct `Ordered.picker_failed/1` when `dispatching? == false` also retires queued items and aborts replay.
      paused = %{
        state2
        | workspace: %{
            state2.workspace
            | editing: %{
                state2.workspace.editing
                | macro_recorder: %MacroRecorder{
                    state2.workspace.editing.macro_recorder
                    | phase: {:replaying, 1, :idle}
                  }
              }
          }
      }

      paused =
        Ordered.admit(paused, {:key_press, ?a, 0}, fn _, s ->
          Ordered.await(s, {:parser, make_ref()}, 1_000, fn s, _ -> s end)
        end)

      paused = Ordered.admit(paused, {:key_press, ?x, 0}, fn _, s -> s end)
      %{interaction: %{ordered_input: %{epoch: pre_epoch}}} = paused
      retired = Ordered.picker_failed(paused)
      assert retired.interaction.ordered_input.epoch > pre_epoch
      assert retired.workspace.editing.macro_recorder.replay_aborted
    end
  end

  describe "Target fencing across SwitchBuffer and CloseBuffer" do
    test "SwitchBuffer retires queued Buffer A items and CloseBuffer cancels active Buffer A wait while unrelated CloseBuffer preserves it",
         %{
           tmp_dir: dir
         } do
      path_a = Path.join(dir, "a.ex")
      path_b = Path.join(dir, "b.ex")
      File.write!(path_a, "(aa) stay\n")
      File.write!(path_b, "(bb) untouched\n")

      ctx = start_mocked_editor("(aa) stay\n", file_path: path_a)
      buf_a = ctx.buffer
      send_keys_sync(ctx, ":e #{path_b}<CR>")
      buf_b = active_buffer(ctx)
      assert buf_b != buf_a

      # Switch back to A, start a wait with queued "dd", then switch to B before wait completes.
      :ok = Minga.API.execute(:buffer_prev, ctx.editor)
      assert active_buffer(ctx) == buf_a
      enqueue_raw_keys(ctx, "d%dd")
      assert_receive {:parser_query, ^buf_a, _seq1, {:match_item, {0, 0}}, from1}

      :ok = Minga.API.execute(:buffer_next, ctx.editor)
      assert active_buffer(ctx) == buf_b

      # Even if old reply arrives, Buffer A's stale wait and queued "dd" are retired; Buffer B is untouched.
      GenServer.reply(from1, {:ok, {0, 3}})
      await_idle(ctx)
      assert BufferProcess.content(buf_a) == "(aa) stay\n"
      assert BufferProcess.content(buf_b) == "(bb) untouched\n"

      # Closing active wait buffer cancels its wait + queued edits cleanly.
      :ok = Minga.API.execute(:buffer_prev, ctx.editor)
      assert active_buffer(ctx) == buf_a
      enqueue_raw_keys(ctx, "d%dd")
      assert_receive {:parser_query, ^buf_a, _seq2, {:match_item, {0, 0}}, _from2}
      :ok = Minga.API.execute(:kill_buffer, ctx.editor)
      state = await_idle(ctx)
      assert state.interaction.parser_query == nil
      refute Ordered.waiting?(state)
      assert active_buffer(ctx) == buf_b
      assert BufferProcess.content(buf_b) == "(bb) untouched\n"
    end

    test "closing a background buffer does not disturb an active wait on another buffer", %{
      tmp_dir: dir
    } do
      path_a = Path.join(dir, "keep.ex")
      path_b = Path.join(dir, "drop.ex")
      File.write!(path_a, "(keep) ok\n")
      File.write!(path_b, "drop\n")

      ctx = start_mocked_editor("(keep) ok\n", file_path: path_a)
      buf_a = ctx.buffer
      send_keys_sync(ctx, ":e #{path_b}<CR>")
      buf_b = active_buffer(ctx)
      :ok = Minga.API.execute(:buffer_prev, ctx.editor)
      assert active_buffer(ctx) == buf_a

      enqueue_raw_keys(ctx, "d%A!")
      assert_receive {:parser_query, ^buf_a, _seq, {:match_item, {0, 0}}, from}

      # Simulate unrelated background buffer close event.
      send(
        ctx.editor,
        {:minga_event, :buffer_closed,
         %Minga.Events.BufferClosedEvent{buffer: buf_b, path: path_b}}
      )

      GenServer.call(ctx.editor, :api_mode)
      state = editor_state(ctx)
      assert state.interaction.parser_query != nil
      assert Ordered.waiting?(state)

      GenServer.reply(from, {:ok, {0, 5}})
      await_idle(ctx)
      assert BufferProcess.content(buf_a) == " ok!\n"
    end
  end

  describe "Architecture guardrail" do
    test "no synchronous ParserManager.request_* query calls remain in lib/minga_editor" do
      editor_files = Path.wildcard("lib/minga_editor/**/*.ex")
      assert editor_files != []

      blocking_pattern =
        ~r/ParserManager\.request_(indent|textobject|textobject_target|match_item|structural_nav|syntax_ancestor|document_symbols)\b/

      offenders =
        for path <- editor_files,
            content = File.read!(path),
            Regex.match?(blocking_pattern, content),
            do: path

      assert offenders == []
    end

    test "no unfenced Client.request(..., \"textDocument/...\") calls remain in lib/minga_editor" do
      editor_files = Path.wildcard("lib/minga_editor/**/*.ex")
      assert editor_files != []

      unfenced_lsp_pattern = ~r/Client\.request\([^)]*"textDocument\//

      offenders =
        for path <- editor_files,
            content = File.read!(path),
            Regex.match?(unfenced_lsp_pattern, content),
            do: path

      assert offenders == []
    end

    test "no synchronous SyncServer.request_document or Client capability/encoding calls remain in lib/minga_editor" do
      editor_files = Path.wildcard("lib/minga_editor/**/*.ex")
      assert editor_files != []

      blocking_lsp_pattern =
        ~r/(?:SyncServer\.request_document\(|Client\.(?:capabilities|encoding|ready_encoding|server_key|server_name|status|root_path|started_at|sync_kind|semantic_token_legend|server_config)\()/

      offenders =
        for path <- editor_files,
            content = File.read!(path),
            Regex.match?(blocking_lsp_pattern, content),
            do: path

      assert offenders == []
    end

    test "no Buffer.*_if_version calls remain in lib/minga_editor" do
      editor_files = Path.wildcard("lib/minga_editor/**/*.ex")
      assert editor_files != []

      version_pattern =
        ~r/\b(?:Buffer|BufferProcess)\.(?:[a-z0-9_]+_if_version|apply_text_object_at_version|snapshot_with_version)\b/

      matches =
        for path <- editor_files,
            content = File.read!(path),
            Regex.match?(version_pattern, content),
            do: path

      assert matches == []
    end

    test "all lib/minga_editor modules and renderer/buffer observation matchers have no raw version-only correlations" do
      raw_version_pattern = ~r/\b(?:Buffer|BufferProcess)\.version\b/
      expected_version_pattern = ~r/\b(?:Window|RenderWindow)\.expected_buffer_version\b/

      all_editor_files = Path.wildcard("lib/minga_editor/**/*.ex")

      offenders =
        for path <- all_editor_files,
            code = strip_docs_and_comments(File.read!(path)),
            Regex.match?(raw_version_pattern, code) or
              Regex.match?(expected_version_pattern, code),
            do: path

      assert offenders == []

      buffer_process_src = File.read!("lib/minga/buffer/process.ex")

      refute Regex.match?(
               ~r/defp content_matches_observation\?\([^)]*,\s*version\)/,
               buffer_process_src
             )

      refute Regex.match?(
               ~r/def render_lines\([^,]+,\s*expected_version\s*,/,
               buffer_process_src
             )

      index_src = File.read!("lib/minga_editor/renderer/text_interaction_index.ex")
      reader_src = File.read!("lib/minga_editor/renderer/text_interaction_index/reader.ex")

      refute String.contains?(index_src, ":lease_sequence")

      for reader_fn <- ~w(windowed_wrap_counts scroll_anchor seek_scroll_anchor seek_scroll_rank) do
        assert Regex.match?(
                 ~r/\n  def #{reader_fn}\((?:(?!\n  def ).)*?when is_integer\(sequence\) do(?:(?!\n  def ).)*?\^sequence/s,
                 reader_src
               ),
               "expected TextInteractionIndex.Reader.#{reader_fn}/n to guard with `when is_integer(sequence)` and correlate on `^sequence`"
      end

      refute Enum.any?(all_editor_files, fn path ->
               code = strip_docs_and_comments(File.read!(path))

               String.contains?(code, "fetch_at_version") or
                 Regex.match?(~r/Buffer\.render_lines\([^,]+,\s*source\.version\s*,/, code) or
                 Regex.match?(
                   ~r/Reader\.windowed_wrap_counts\([^)]*snapshot\.version,\s*basis\)/,
                   code
                 ) or
                 Regex.match?(
                   ~r/Reader\.seek_scroll_anchor\(\s*[^,]+,\s*[^,]+,\s*\{[^,]+,\s*[^,]+,\s*basis\}/,
                   code
                 )
             end)
    end
  end

  defp strip_docs_and_comments(source) do
    source
    |> String.replace(~r/@(?:moduledoc|doc|typedoc)\s+"""[\s\S]*?"""/u, "")
    |> String.split("\n")
    |> Enum.reject(&match?("#" <> _, String.trim_leading(&1)))
    |> Enum.join("\n")
  end
end
