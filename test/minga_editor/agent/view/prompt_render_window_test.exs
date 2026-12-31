defmodule MingaEditor.Agent.View.PromptRenderWindowTest do
  use ExUnit.Case, async: true

  alias MingaEditor.Agent.View.PromptRenderWindow
  alias MingaEditor.Agent.ViewContext
  alias MingaEditor.Agent.UIState
  alias Minga.Buffer
  alias Minga.Mode.VisualState
  alias Minga.RenderModel.Window.Row
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.Renderer.TextPresentation
  alias MingaEditor.UI.Theme
  alias MingaEditor.UI.Theme.Builder
  alias MingaEditor.VimState

  @moduletag :tmp_dir

  describe "prompt_window_id/0" do
    test "returns reserved window ID 65534" do
      assert PromptRenderWindow.prompt_window_id() == 65_534
    end
  end

  describe "visible_rows/2" do
    test "returns 1 for empty prompt" do
      {:ok, buf} = Buffer.start_link(content: "")
      panel = %UIState.Panel{prompt_buffer: buf}
      assert PromptRenderWindow.visible_rows(panel, 40) == 1
    end

    test "returns line count for multi-line prompt" do
      {:ok, buf} = Buffer.start_link(content: "line 1\nline 2\nline 3")
      panel = %UIState.Panel{prompt_buffer: buf}
      assert PromptRenderWindow.visible_rows(panel, 40) == 3
    end

    test "clamps to max 10 visible rows" do
      lines = Enum.map_join(1..20, "\n", fn i -> "line #{i}" end)
      {:ok, buf} = Buffer.start_link(content: lines)
      panel = %UIState.Panel{prompt_buffer: buf}
      assert PromptRenderWindow.visible_rows(panel, 40) == 10
    end

    test "accounts for word wrap at narrow widths" do
      {:ok, buf} = Buffer.start_link(content: "a very long line that should wrap at 10 chars")
      panel = %UIState.Panel{prompt_buffer: buf}
      # Line is ~45 chars, inner width 10 -> ~5 visual lines
      rows = PromptRenderWindow.visible_rows(panel, 10)
      assert rows > 1
    end
  end

  describe "build/3" do
    test "returns nil for zero inner_width" do
      # Can't build without any test state, but we can verify the guard
      assert PromptRenderWindow.build(%{}, 0) == nil
    end

    test "builds an agent prompt render window with cursor state" do
      ctx = prompt_ctx("hello", input_focused: true, cursor: {0, 5}, mode: :insert)
      model = PromptRenderWindow.build(ctx, 40, {10, 2, 40, 3})

      assert model.window_id == 65_534
      assert model.content_kind == :agent_prompt
      assert model.rect == {10, 2, 40, 3}
      assert model.cursor_visible == true
      assert model.cursor_shape == :beam
      assert model.cursor_row == 0
      assert model.cursor_col == 5
      assert Enum.map(model.rows, & &1.text) == ["hello"]
    end

    test "uses row hashes and stable row IDs for prompt edits without forcing full refresh" do
      ctx = prompt_ctx("hello", input_focused: true, cursor: {0, 5}, mode: :insert)
      model = PromptRenderWindow.build(ctx, 40, {10, 2, 40, 3})
      [row] = model.rows
      old_hash = row.content_hash
      old_row_id = row.row_id

      assert model.full_refresh == false
      assert old_row_id == Row.stable_id(:normal, 0, 0)

      Buffer.insert_text(ctx.ui_state.panel.prompt_buffer, "!")
      updated = PromptRenderWindow.build(ctx, 40, {10, 2, 40, 3})

      assert updated.content_epoch == model.content_epoch
      assert updated.full_refresh == false
      assert hd(updated.rows).row_id == old_row_id
      assert hd(updated.rows).content_hash != old_hash
    end

    test "bumps prompt content epoch when geometry reset fingerprint changes" do
      ctx = prompt_ctx("hello", input_focused: true, cursor: {0, 5}, mode: :insert)
      model = PromptRenderWindow.build(ctx, 40, {10, 2, 40, 3})
      resized = PromptRenderWindow.build(ctx, 32, {10, 2, 32, 3})

      assert resized.content_epoch != model.content_epoch
      assert resized.full_refresh == false
    end

    test "honors retained reset epoch and full-refresh from the parent agent window" do
      ctx = prompt_ctx("hello", input_focused: true, cursor: {0, 5}, mode: :insert)

      model =
        PromptRenderWindow.build(ctx, 40, {10, 2, 40, 3}, content_epoch: 1, full_refresh: true)

      reset =
        PromptRenderWindow.build(ctx, 40, {10, 2, 40, 3}, content_epoch: 2, full_refresh: true)

      assert model.full_refresh == true
      assert reset.full_refresh == true
      assert reset.content_epoch != model.content_epoch
    end

    test "maps visual selection into prompt display coordinates" do
      ctx =
        prompt_ctx("abcdef",
          input_focused: true,
          cursor: {0, 4},
          mode: :visual,
          mode_state: %VisualState{visual_type: :char, visual_anchor: {0, 1}}
        )

      model = PromptRenderWindow.build(ctx, 40, {0, 0, 40, 1})

      assert model.selection.type == :char
      assert model.selection.start_row == 0
      assert model.selection.start_col == 1
      assert model.selection.end_row == 0
      assert model.selection.end_col == 5
    end

    test "normalizes inclusive source endpoints before Unicode and wrap projection" do
      cases = [
        {"abc", {0, 1}, {0, 1}, 40, {0, 1}, {0, 2}},
        {"a界b", {0, 1}, {0, 1}, 40, {0, 1}, {0, 3}},
        {"aéb", {0, 1}, {0, 1}, 40, {0, 1}, {0, 2}},
        {"a👩‍💻b", {0, 1}, {0, 1}, 40, {0, 1}, {0, 3}},
        {"abcdef", {0, 4}, {0, 1}, 40, {0, 1}, {0, 5}},
        {"ab\n界éx", {1, 3}, {0, 1}, 40, {0, 1}, {1, 3}},
        {"abcdefgh", {0, 1}, {0, 3}, 4, {0, 1}, {1, 0}},
        {"a界bcdef", {0, 1}, {0, 1}, 3, {0, 1}, {1, 0}}
      ]

      for {text, anchor, cursor, columns, from, to} <- cases do
        ctx =
          prompt_ctx(text,
            cursor: cursor,
            mode: :visual,
            mode_state: %VisualState{visual_type: :char, visual_anchor: anchor}
          )

        model = PromptRenderWindow.build(ctx, columns)
        assert model.selection.type == :char
        assert {model.selection.start_row, model.selection.start_col} == from
        assert {model.selection.end_row, model.selection.end_col} == to
      end
    end

    test "clips normalized selections to the physical prompt viewport" do
      for {anchor, cursor, from, to} <- [
            {{0, 1}, {0, 13}, {0, 0}, {1, 2}},
            {{0, 18}, {0, 5}, {1, 1}, {1, 4}}
          ] do
        ctx =
          prompt_ctx("abcdefghijklmnopqrst",
            cursor: cursor,
            mode: :visual,
            mode_state: %VisualState{visual_type: :char, visual_anchor: anchor}
          )

        panel = UIState.Panel.fit_prompt(ctx.ui_state.panel, 4, 2)
        ctx = %{ctx | ui_state: UIState.replace_panel(ctx.ui_state, panel)}
        model = PromptRenderWindow.build(ctx, 4)

        assert [_, _] = model.rows
        assert {model.selection.start_row, model.selection.start_col} == from
        assert {model.selection.end_row, model.selection.end_col} == to
      end
    end

    test "keeps linewise selection inclusive across wrapped logical lines in either direction" do
      for {anchor, cursor} <- [{{0, 1}, {1, 3}}, {{1, 3}, {0, 1}}] do
        ctx =
          prompt_ctx("abcdef\n界éx",
            cursor: cursor,
            mode: :visual,
            mode_state: %VisualState{visual_type: :line, visual_anchor: anchor}
          )

        model = PromptRenderWindow.build(ctx, 4)
        assert Enum.map(model.rows, & &1.text) == ["abcd", "ef", "界éx", ""]
        assert model.selection.type == :line
        assert {model.selection.start_row, model.selection.start_col} == {0, 0}
        assert {model.selection.end_row, model.selection.end_col} == {3, 0}
      end
    end

    test "renders collapsed paste placeholders as :paste inline object rows with fold-summary colors" do
      ctx =
        prompt_ctx("before\n\0PASTE:0\nafter",
          pasted_blocks: [%{text: "one\ntwo\nthree", expanded: false}]
        )

      model = PromptRenderWindow.build(ctx, 40, {0, 0, 40, 3})
      colors = Theme.fold_summary_colors(ctx.theme)

      assert Enum.map(model.rows, & &1.text) == ["before", "󰆏 [pasted 3 lines]", "after"]
      paste_row = Enum.at(model.rows, 1)

      assert [%{kind: :paste, start_col: 0, end_col: 18, label: "󰆏 [pasted 3 lines]"}] =
               paste_row.inline_objects

      assert [%{bg: bg, fg: fg}] = paste_row.spans
      assert bg == colors.capsule_bg
      assert fg == colors.capsule_fg
      assert bg != hd(hd(model.rows).spans).bg
    end

    test "typed text sits on the editor background even when the theme's agent input colour differs" do
      # The loader's documented override changes only editor.bg, so agent.input_bg keeps catppuccin_frappe's colour.
      theme = Builder.apply_overrides(Theme.get!(:catppuccin_frappe), %{editor: %{bg: 0x282A36}})
      assert theme.agent.input_bg != theme.editor.bg

      ctx =
        prompt_ctx("hello\n\0PASTE:0\n/help",
          theme: theme,
          input_focused: true,
          pasted_blocks: [%{text: "one\ntwo", expanded: false}]
        )

      model = PromptRenderWindow.build(ctx, 40, {0, 0, 40, 3})
      [text_row, pill_row, command_row] = model.rows
      colors = Theme.fold_summary_colors(theme)

      for row <- [text_row, command_row], span <- row.spans do
        assert span.bg == theme.editor.bg
      end

      # The paste capsule uses the fold-summary tint derived from the editor background.
      [pill_span | _] = pill_row.spans
      assert pill_span.bg == colors.capsule_bg
      assert pill_span.fg == colors.capsule_fg
      assert pill_span.bg != theme.editor.bg
      assert pill_span.bg != theme.agent.input_bg
    end

    test "tints valid slash commands and file mentions" do
      ctx = prompt_ctx("/help @lib/minga.ex", input_focused: true)
      model = PromptRenderWindow.build(ctx, 40, {0, 0, 40, 1}, project_files: ["lib/minga.ex"])

      [row] = model.rows
      accent = Theme.agent_theme(ctx.theme).input_border

      assert row.text == "/help @lib/minga.ex"
      assert model.diagnostic_ranges == []
      assert Enum.any?(row.spans, &match?(%{start_col: 0, end_col: 5, fg: ^accent}, &1))

      assert Enum.any?(
               row.spans,
               &match?(%{start_col: 6, end_col: 19, fg: ^accent, attrs: 5, font_weight: 5}, &1)
             )

      assert model.accessibility_label == "Agent prompt, @lib/minga.ex will attach"
    end

    test "ignores mentions inside backticks and fenced code while styling a mention after a closed span" do
      text =
        "see `foo @lib/minga/author.ex bar` and `@missing.ex` and `ok` @lib/minga/buffer/author.ex\n```\n@lib/minga/author.ex\n```"

      ctx = prompt_ctx(text, input_focused: true)

      model =
        PromptRenderWindow.build(ctx, 120, {0, 0, 120, 4},
          project_files: ["lib/minga/buffer/author.ex"]
        )

      assert model.diagnostic_ranges == []
      assert model.accessibility_label == "Agent prompt, @lib/minga/buffer/author.ex will attach"
    end

    test "distinguishes resolved, unresolved, and partial author mentions without relying on hue alone" do
      files = ["lib/minga/buffer/author.ex"]

      resolved =
        PromptRenderWindow.build(
          prompt_ctx("@lib/minga/buffer/author.ex", input_focused: true),
          60,
          {0, 0, 60, 1},
          project_files: files
        )

      assert resolved.diagnostic_ranges == []
      assert Enum.any?(hd(resolved.rows).spans, &match?(%{attrs: 5, font_weight: 5}, &1))

      assert resolved.accessibility_label ==
               "Agent prompt, @lib/minga/buffer/author.ex will attach"

      unresolved =
        PromptRenderWindow.build(
          prompt_ctx("@lib/minga/author.ex", input_focused: true),
          60,
          {0, 0, 60, 1},
          project_files: files
        )

      assert [%{severity: :error, start_col: 0, end_col: 20}] = unresolved.diagnostic_ranges

      assert unresolved.accessibility_label ==
               "Agent prompt, @lib/minga/author.ex not in catalog, checked on send"

      partial_ctx = prompt_ctx("@lib/minga/buffer/auth", input_focused: true)

      comp =
        MingaEditor.Agent.MentionCompletion.new(
          files,
          %MingaEditor.Agent.MentionRanking.Signals{},
          0,
          0
        )

      partial_ctx = %{
        partial_ctx
        | ui_state:
            UIState.replace_panel(partial_ctx.ui_state, %{
              partial_ctx.ui_state.panel
              | mention_completion:
                  MingaEditor.Agent.MentionCompletion.update_prefix(comp, "lib/minga/buffer/auth")
            })
      }

      partial =
        PromptRenderWindow.build(partial_ctx, 60, {0, 0, 60, 1}, project_files: files)

      assert [%{severity: :info, start_col: 0, end_col: 22}] = partial.diagnostic_ranges
      refute Enum.any?(hd(partial.rows).spans, &match?(%{attrs: 5}, &1))
      assert partial.accessibility_label == "Agent prompt, @lib/minga/buffer/auth choosing file"
    end

    test "does not perform synchronous disk checks for paths missing from project_files", %{
      tmp_dir: dir
    } do
      on_disk = Path.join(dir, "secret.ex")
      File.write!(on_disk, "defmodule Secret, do: nil")

      model =
        PromptRenderWindow.build(prompt_ctx("@secret.ex", input_focused: true), 40, {0, 0, 40, 1},
          project_files: [],
          project_root: dir
        )

      assert [%{severity: :error, start_col: 0, end_col: 10}] = model.diagnostic_ranges
    end

    test "uses precomputed mention_statuses without rebuilding the project catalog" do
      statuses = %{"lib/minga/buffer/author.ex" => :valid, "lib/minga/author.ex" => :invalid}

      model =
        PromptRenderWindow.build(
          prompt_ctx("@lib/minga/buffer/author.ex @lib/minga/author.ex", input_focused: true),
          80,
          {0, 0, 80, 1},
          mention_statuses: statuses
        )

      assert [%{severity: :error, start_col: 28, end_col: 48}] = model.diagnostic_ranges

      assert Enum.any?(
               hd(model.rows).spans,
               &match?(%{start_col: 0, end_col: 27, attrs: 5, font_weight: 5}, &1)
             )
    end

    test "treats mentions absent from mention_statuses as unchecked rather than not found" do
      model =
        PromptRenderWindow.build(
          prompt_ctx("Look at @lib/first.ex", input_focused: true),
          60,
          {0, 0, 60, 1},
          mention_statuses: %{}
        )

      assert model.diagnostic_ranges == []
      assert model.accessibility_label == "Agent prompt"
    end

    test "renders locked file mentions as :file inline objects with capsule colors" do
      {:ok, id, mentions} =
        MingaAgent.DraftFileMentions.add(
          MingaAgent.DraftFileMentions.new(),
          "lib/minga/buffer/author.ex"
        )

      marker = MingaAgent.DraftFileMentions.marker(id)
      ctx = prompt_ctx("check #{marker} please", input_focused: true)
      panel = %{ctx.ui_state.panel | draft_file_mentions: mentions}
      ctx = %{ctx | ui_state: UIState.replace_panel(ctx.ui_state, panel)}

      model = PromptRenderWindow.build(ctx, 80, {0, 0, 80, 1}, project_files: [])
      [row] = model.rows
      colors = Theme.fold_summary_colors(ctx.theme)

      assert model.diagnostic_ranges == []

      assert [
               %{
                 kind: :file,
                 object_id: ^id,
                 label: "󰈔  lib/minga/buffer/author.ex",
                 accessibility_label: "File mention: lib/minga/buffer/author.ex"
               }
             ] = row.inline_objects

      assert Enum.any?(
               row.spans,
               &match?(
                 %{bg: bg, fg: fg} when bg == colors.capsule_bg and fg == colors.capsule_fg,
                 &1
               )
             )
    end

    test "aligns mention styling after a zwj emoji grapheme" do
      ctx = prompt_ctx("👩‍💻 @lib/minga.ex", input_focused: true)
      model = PromptRenderWindow.build(ctx, 40, {0, 0, 40, 1}, project_files: ["lib/minga.ex"])

      [row] = model.rows
      accent = Theme.agent_theme(ctx.theme).input_border

      assert Enum.any?(row.spans, &match?(%{start_col: 3, end_col: 16, fg: ^accent}, &1))
    end

    test "marks unknown slash commands and unresolved mentions with diagnostic ranges" do
      ctx = prompt_ctx("/helpx @missing.ex", input_focused: true)

      model =
        PromptRenderWindow.build(ctx, 40, {0, 0, 40, 1},
          project_files: ["lib/minga.ex"],
          project_root: System.tmp_dir!()
        )

      assert Enum.map(model.diagnostic_ranges, fn range ->
               {range.start_row, range.start_col, range.end_row, range.end_col, range.severity}
             end) == [
               {0, 0, 0, 6, :error},
               {0, 7, 0, 18, :error}
             ]
    end

    test "keeps cursor and selection coordinates with multi-span rows" do
      ctx =
        prompt_ctx("ask @lib/minga.ex now",
          input_focused: true,
          cursor: {0, 17},
          mode: :visual,
          mode_state: %VisualState{visual_type: :char, visual_anchor: {0, 4}}
        )

      model = PromptRenderWindow.build(ctx, 40, {0, 0, 40, 1}, project_files: ["lib/minga.ex"])
      [row] = model.rows

      assert Enum.count(row.spans) > 1
      assert model.cursor_row == 0
      assert model.cursor_col == 17
      assert model.selection.start_row == 0
      assert model.selection.start_col == 4
      assert model.selection.end_row == 0
      assert model.selection.end_col == 18
    end
  end

  describe "build_presented/4" do
    test "styles a scrolled mention continuation and leases each visible row in display order" do
      ctx = prompt_ctx("hey\n@lib/minga.ex ok\n@bad.ex", cursor: {2, 6})
      panel = UIState.Panel.fit_prompt(ctx.ui_state.panel, 4, 5)
      ctx = %{ctx | ui_state: UIState.replace_panel(ctx.ui_state, panel)}
      opts = [project_files: ["lib/minga.ex"], project_root: nil, presentation_id: 101]

      {model, lease} = PromptRenderWindow.build_presented(ctx, 4, nil, opts)

      assert Enum.map(model.rows, & &1.text) == ["/min", "ga.e", "x ok", "@bad", ".ex"]
      assert %{top: 1, visual_row_offset: 1, rows: 5} = model.geometry.viewport

      accent = Theme.agent_theme(ctx.theme).input_border

      for {row, end_col} <- Enum.zip(Enum.take(model.rows, 3), [4, 4, 1]) do
        assert [%{start_col: 0, end_col: ^end_col, fg: ^accent} | _] = row.spans
      end

      assert Enum.map(model.diagnostic_ranges, fn range ->
               {range.start_row, range.start_col, range.end_row, range.end_col, range.severity}
             end) == [
               {3, 0, 3, 4, :error},
               {4, 0, 4, 3, :error}
             ]

      positions = Enum.zip(model.rows, [{1, 4}, {1, 8}, {1, 12}, {2, 0}, {2, 4}])

      for {{row, position}, display_row} <- Enum.with_index(positions) do
        assert {:ok, target} = TextPresentation.resolve(lease, display_row, row.row_id, 0)
        assert {target.line, target.byte} == position
      end

      {next_model, retained} =
        PromptRenderWindow.build_presented(
          ctx,
          4,
          nil,
          Keyword.merge(opts, previous_presentation: lease, presentation_id: 102)
        )

      assert retained == lease
      assert next_model.text_presentation_id == lease.presentation_id
    end
  end

  defp prompt_ctx(text, opts) do
    {:ok, buf} = Buffer.start_link(content: text)
    Buffer.move_to(buf, Keyword.get(opts, :cursor, {0, 0}))

    panel = %UIState.Panel{
      prompt_buffer: buf,
      input_focused: Keyword.get(opts, :input_focused, false),
      pasted_blocks: Keyword.get(opts, :pasted_blocks, [])
    }

    editing =
      VimState.transition(
        VimState.new(),
        Keyword.get(opts, :mode, :normal),
        Keyword.get(opts, :mode_state, nil)
      )

    %ViewContext{
      ui_state: %UIState{panel: panel},
      capabilities: Capabilities.default(),
      theme: Keyword.get_lazy(opts, :theme, fn -> Theme.get!(:catppuccin_frappe) end),
      editing: editing,
      buffers: nil,
      agent_status: :idle,
      pending_approval: nil
    }
  end

  describe "visible_rows/2 with paste placeholders" do
    test "paste placeholder counts as one visual row" do
      {:ok, buf} = Buffer.start_link(content: "before\n\0PASTE:0\nafter")

      panel = %UIState.Panel{
        prompt_buffer: buf,
        pasted_blocks: [%{text: "line1\nline2\nline3\nline4\nline5", expanded: false}]
      }

      # 3 logical lines (before, placeholder, after) -> 3 visible rows
      assert PromptRenderWindow.visible_rows(panel, 40) == 3
    end
  end
end
