defmodule MingaEditor.Agent.View.PromptProjectionTest do
  use ExUnit.Case, async: true

  alias Minga.Buffer
  alias Minga.Core.Unicode
  alias Minga.Frontend.Adapter.GUI.WindowEncoder
  alias MingaEditor.Agent.PromptBuffer
  alias MingaEditor.Agent.UIState
  alias MingaEditor.Agent.UIState.Panel
  alias MingaEditor.Agent.View.PromptProjection
  alias MingaEditor.Agent.View.PromptRenderWindow
  alias MingaEditor.Agent.ViewContext
  alias MingaEditor.Frontend.Capabilities
  alias MingaEditor.RenderModel.Window.VisualRow
  alias MingaEditor.Renderer.TextPresentation
  alias MingaEditor.UI.Theme
  alias MingaEditor.VimState

  test "ordinary wrapping and long words preserve every source byte, including repeated whitespace" do
    for text <- ["one two three four", "abcdefghijklmnop", "ab   cd  ef", "a\n\nb\n"] do
      panel = panel(text)
      projection = PromptProjection.build(panel, 4)
      assert Enum.map_join(projection.rows, & &1.text) == String.replace(text, "\n", "")

      for {line, logical} <- Enum.with_index(String.split(text, "\n")) do
        rows = Enum.filter(projection.rows, &(&1.logical_line == logical))
        assert Enum.map_join(rows, & &1.text) == line
        assert Enum.map(rows, & &1.visual_index) == Enum.to_list(0..(length(rows) - 1))
      end
    end
  end

  test "Unicode byte positions, display cells and retained UTF-16 input have distinct mappings" do
    text = "é界é👩‍💻z"
    panel = panel(text)
    projection = PromptProjection.build(panel, 3)
    assert Enum.map(projection.rows, & &1.text) == ["é界", "é👩‍💻", "z"]
    assert PromptProjection.position(projection, {0, byte_size("é界")}) == {1, 0}
    assert PromptProjection.position(projection, {0, byte_size("é界é")}) == {1, 1}
    assert PromptProjection.position(projection, {0, byte_size(text)}) == {2, 1}

    {model, lease} =
      PromptRenderWindow.build_presented(context(panel), 3, nil,
        project_files: [],
        project_root: nil
      )

    assert model.row_store_mode == :windowed
    assert model.geometry.viewport.total_lines == 1
    assert model.geometry.viewport.total_visual_rows == 3
    row = Enum.at(model.rows, 1)

    for {utf16_offset, expected_byte} <- [{1, byte_size("é界")}, {2, byte_size("é界é")}] do
      assert {:ok, target} = TextPresentation.resolve(lease, 1, row.row_id, utf16_offset)
      assert target.buffer == panel.prompt_buffer
      assert target.byte == expected_byte
      assert target.line == 0
    end
  end

  test "a wrap inside an expanded tab keeps distinct source boundaries for each row" do
    projection = PromptProjection.build(panel("abcde\nab\tc"), 3)
    assert [_, _, first, continuation] = projection.rows
    assert first.text == "ab "
    assert continuation.text == " c"
    assert first.offset_map.source_end_byte == 3
    assert continuation.offset_map.source_start_byte == 2
    assert PromptProjection.position(projection, {1, 2}) == {2, 2}
    assert PromptProjection.position(projection, {1, 3}) == {3, 1}
  end

  test "explicit and trailing newlines retain empty source-backed rows" do
    panel = panel("a\n\n")
    Buffer.move_to(panel.prompt_buffer, {2, 0})
    projection = PromptProjection.build(panel, 8)

    assert Enum.map(projection.rows, &{&1.logical_line, &1.visual_index, &1.text}) == [
             {0, 0, "a"},
             {1, 0, ""},
             {2, 0, ""}
           ]

    assert projection.visible_rows == 3
    assert PromptProjection.position(projection, {2, 0}) == {2, 0}
  end

  test "an exact-width insertion caret has its own valid continuation row" do
    panel = panel("é界")
    Buffer.move_to(panel.prompt_buffer, {0, byte_size("é界")})

    {model, lease} =
      PromptRenderWindow.build_presented(context(panel), 3, nil,
        project_files: [],
        project_root: nil
      )

    assert Enum.map(model.rows, & &1.text) == ["é界", ""]
    assert {model.cursor_row, model.cursor_col} == {1, 0}
    assert model.cursor_visible
    [_, row] = model.rows
    assert {:ok, target} = TextPresentation.resolve(lease, 1, row.row_id, 0)
    assert target.byte == byte_size("é界")
  end

  test "cursor relocation preserves exact-width rows and a bottom-anchored pointer's word" do
    text = "keyboard commands multiline"
    panel = panel(text) |> Panel.fit_prompt(9, 8)
    Buffer.move_to(panel.prompt_buffer, {0, byte_size(text)})
    projection = PromptProjection.build(panel, 80)
    rect = {20 - projection.visible_rows, 3, projection.columns, projection.visible_rows}

    {model, lease} =
      PromptRenderWindow.build_presented(context(panel), 80, rect,
        projection: projection,
        presentation_id: 101,
        project_files: [],
        project_root: nil
      )

    assert Enum.map(model.rows, & &1.text) == ["keyboard ", "commands ", "multiline", ""]
    assert {model.cursor_row, model.cursor_col} == {3, 0}
    point_row = elem(model.rect, 0) + 2
    row = Enum.at(model.rows, 2)
    assert {:ok, target} = TextPresentation.resolve(lease, 2, row.row_id, 4)
    assert target.byte == byte_size("keyboard commands ") + 4

    for cursor <- [{0, target.byte}, {0, 0}, {0, byte_size(text)}] do
      Buffer.move_to(panel.prompt_buffer, cursor)
      next_projection = PromptProjection.build(panel, 80)
      assert next_projection.rows == projection.rows
      assert next_projection.visible_rows == 4
      assert next_projection.columns == 9

      rect =
        {20 - next_projection.visible_rows, 3, next_projection.columns,
         next_projection.visible_rows}

      {next, retained} =
        PromptRenderWindow.build_presented(context(panel), 80, rect,
          projection: next_projection,
          previous_presentation: lease,
          presentation_id: 102,
          project_files: [],
          project_root: nil
        )

      assert next.rect == model.rect
      assert next.geometry == model.geometry
      assert next.rows == model.rows
      assert retained.presentation_id == lease.presentation_id
      point_index = point_row - elem(next.rect, 0)
      pointed_row = Enum.at(next.rows, point_index)
      assert pointed_row.text == "multiline"

      assert {:ok, pointed} =
               TextPresentation.resolve(retained, point_index, pointed_row.row_id, 4)

      assert {pointed.line, pointed.byte} == {target.line, target.byte}
    end

    assert Buffer.content(panel.prompt_buffer) == text
  end

  test "only document EOF reserves a continuation; explicit newlines never gain inter-line blanks" do
    cases = [
      {"", 4, [{0, 0, ""}], {0, 0}, {0, 0}, {0, 0}, {0, 0}},
      {"abcd\nefgh", 4, [{0, 0, "abcd"}, {1, 0, "efgh"}, {1, 1, ""}], {0, 4}, {0, 4}, {1, 4},
       {2, 0}},
      {"abcd\nefgh\n", 4, [{0, 0, "abcd"}, {1, 0, "efgh"}, {2, 0, ""}], {1, 4}, {1, 4}, {2, 0},
       {2, 0}},
      {"abcd\n\n", 4, [{0, 0, "abcd"}, {1, 0, ""}, {2, 0, ""}], {0, 4}, {0, 4}, {2, 0}, {2, 0}},
      {"abcd\nx", 4, [{0, 0, "abcd"}, {1, 0, "x"}], {0, 4}, {0, 4}, {1, 1}, {1, 1}},
      {"é界\né界", 3, [{0, 0, "é界"}, {1, 0, "é界"}, {1, 1, ""}], {0, byte_size("é界")}, {0, 3},
       {1, byte_size("é界")}, {2, 0}},
      {"👩‍💻x\né界", 3, [{0, 0, "👩‍💻x"}, {1, 0, "é界"}, {1, 1, ""}], {0, byte_size("👩‍💻x")}, {0, 3},
       {1, byte_size("é界")}, {2, 0}}
    ]

    for {text, columns, expected, interior, interior_position, eof, eof_position} <- cases do
      panel = panel(text)
      initial = PromptProjection.build(panel, columns)

      assert Enum.map(initial.rows, &{&1.logical_line, &1.visual_index, &1.text}) == expected

      for cursor <- [{0, 0}, interior, eof] do
        Buffer.move_to(panel.prompt_buffer, cursor)
        projection = PromptProjection.build(panel, columns)
        assert projection.rows == initial.rows
        assert projection.visible_rows == length(expected)
        assert PromptProjection.position(projection, interior) == interior_position
        assert PromptProjection.position(projection, eof) == eof_position
      end
    end
  end

  test "stable EOF capacity obeys physical columns and the eight-row cap during cursor follow" do
    text = String.duplicate("x", 32)

    for capacity <- [2, 8] do
      panel = panel(text) |> Panel.fit_prompt(4, capacity)
      initial = PromptProjection.build(panel, 80)

      for cursor <- [{0, 0}, {0, byte_size(text)}, {0, 5}] do
        Buffer.move_to(panel.prompt_buffer, cursor)
        projection = PromptProjection.build(panel, 80)
        assert projection.rows == initial.rows
        assert projection.visible_rows == capacity
        assert projection.columns == 4
        assert PromptProjection.position(projection, {0, byte_size(text)}) == {8, 0}
      end
    end
  end

  test "a full-width collapsed pill retains its EOF row and replacement source map away from EOF" do
    ui = %UIState{} |> PromptBuffer.ensure() |> PromptBuffer.insert_paste("one\ntwo\nthree")
    text = "󰆏 [pasted 3 lines]"
    columns = Unicode.display_width(text)
    source_end = byte_size(PromptBuffer.input_text(ui))
    panel = Panel.fit_prompt(ui.panel, columns, 8)
    initial = PromptProjection.build(panel, 80)

    for byte <- [0, source_end] do
      Buffer.move_to(panel.prompt_buffer, {0, byte})
      projection = PromptProjection.build(panel, 80)
      assert projection.rows == initial.rows

      {model, lease} =
        PromptRenderWindow.build_presented(context(panel), 80, nil,
          projection: projection,
          project_files: [],
          project_root: nil
        )

      assert Enum.map(model.rows, & &1.text) == [text, ""]
      [_, row] = model.rows
      assert {:ok, target} = TextPresentation.resolve(lease, 1, row.row_id, 0)
      assert {target.line, target.byte} == {0, source_end}
    end
  end

  test "interior full-width EOL keeps a visible right-edge caret and its own source line" do
    panel = panel("é界\ntail")
    Buffer.move_to(panel.prompt_buffer, {0, byte_size("é界")})

    {model, lease} =
      PromptRenderWindow.build_presented(context(panel), 3, nil,
        project_files: [],
        project_root: nil
      )

    assert Enum.map(model.rows, & &1.text) == ["é界", "tai", "l"]
    assert {model.cursor_row, model.cursor_col} == {0, 3}
    assert model.cursor_col == model.geometry.viewport.cols
    assert model.cursor_visible
    assert model.accessibility_cursor == {0, 2}
    [first, following, _] = model.rows

    # Modal pointer hits select the final grapheme; the insertion caret retains the UTF-16 EOL boundary above.
    assert {:ok, target} = TextPresentation.resolve(lease, 0, first.row_id, 2)
    assert {target.line, target.byte} == {0, byte_size("é")}
    assert {:ok, next_line} = TextPresentation.resolve(lease, 1, following.row_id, 0)
    assert {next_line.line, next_line.byte} == {1, 0}
  end

  test "height grows from one through ten then honors narrower physical capacity" do
    for count <- 1..12 do
      panel = panel(Enum.map_join(1..count, "\n", fn _ -> "x" end))
      assert PromptProjection.build(panel, 40).visible_rows == min(count, 10)
      fitted = Panel.fit_prompt(panel, 2, 3)
      assert PromptProjection.build(fitted, 40).visible_rows == min(count, 3)
    end

    panel = panel(String.duplicate("x", 35)) |> Panel.fit_prompt(4, 2)
    Buffer.move_to(panel.prompt_buffer, {0, 35})
    projection = PromptProjection.build(panel, 80)
    assert projection.columns == 4
    assert projection.visible_rows == 2
    assert projection.scroll == 7

    {model, _lease} =
      PromptRenderWindow.build_presented(context(panel), 80, nil,
        project_files: [],
        project_root: nil
      )

    assert model.geometry.viewport.top == 0
    assert model.geometry.viewport.visual_row_offset == 7
    assert Enum.map(model.rows, & &1.visual_index) == [7, 8]
    assert {model.cursor_row, model.cursor_col} == {1, 3}
  end

  test "scroll reading leaves the cursor untouched and edits or reverse movement restore follow" do
    panel = panel(String.duplicate("x", 35)) |> Panel.fit_prompt(4, 2)
    Buffer.move_to(panel.prompt_buffer, {0, 35})
    projection = PromptProjection.build(panel, 80)
    marker = {projection.version, projection.cursor}
    reading = Panel.scroll_prompt(panel, marker, PromptProjection.anchor(projection, 0))
    assert PromptProjection.build(reading, 80).scroll == 0
    assert Buffer.cursor(panel.prompt_buffer) == {0, 35}

    {model, _} =
      PromptRenderWindow.build_presented(context(reading), 80, nil,
        project_files: [],
        project_root: nil
      )

    refute model.cursor_visible

    Buffer.move_to(panel.prompt_buffer, {0, 1})
    assert PromptProjection.build(reading, 80).scroll == 0
    Buffer.move_to(panel.prompt_buffer, {0, 35})
    Buffer.insert_text(panel.prompt_buffer, "!")
    assert PromptProjection.build(reading, 80).scroll > 0
    assert PromptProjection.build(reading, 80).columns == 4
  end

  test "rewrapping a reading viewport uses the last surviving continuation and clamps to the bottom" do
    panel = panel("a\nabcdefghijkl\nb\nc") |> Panel.fit_prompt(3, 2)
    projection = PromptProjection.build(panel, 80)
    anchor = PromptProjection.anchor(projection, 4)
    assert anchor == {1, 3}

    reading = Panel.scroll_prompt(panel, {projection.version, projection.cursor}, anchor)
    assert PromptProjection.build(reading, 80).scroll == 4

    widened = reading |> Panel.fit_prompt(6, 2) |> PromptProjection.build(80)
    assert widened.scroll == 2
    assert PromptProjection.anchor(widened, widened.scroll) == {1, 1}

    taller = reading |> Panel.fit_prompt(6, 4) |> PromptProjection.build(80)
    assert taller.scroll == 1
    assert PromptProjection.anchor(taller, taller.scroll) == {1, 0}
  end

  test "selections crossing a wrapped viewport clip to display rows and preserve Unicode byte anchors" do
    panel = panel("é界abcdeé界abcde") |> Panel.fit_prompt(4, 2)
    Buffer.move_to(panel.prompt_buffer, {0, byte_size("é界abcdeé界abcde")})

    editing =
      VimState.transition(VimState.new(), :visual, %Minga.Mode.VisualState{
        visual_type: :char,
        visual_anchor: {0, byte_size("é")}
      })

    ctx = %{context(panel) | editing: editing}

    {model, _} =
      PromptRenderWindow.build_presented(ctx, 80, nil, project_files: [], project_root: nil)

    assert model.selection.start_row == 0
    assert model.selection.start_col == 0
    assert model.selection.end_row < 2
    assert model.cursor_row < 2
    resized = Panel.fit_prompt(panel, 7, 3)

    {wider, _} =
      PromptRenderWindow.build_presented(%{ctx | ui_state: %UIState{panel: resized}}, 80, nil,
        project_files: [],
        project_root: nil
      )

    assert wider.geometry.viewport.cols == 7
    assert wider.selection != nil
    assert Buffer.content(panel.prompt_buffer) == "é界abcdeé界abcde"
  end

  test "paste capsules stay unbreakable with fold-summary styling, replacement source mapping, and Tab expansion" do
    ui = %UIState{} |> PromptBuffer.ensure() |> PromptBuffer.insert_paste("one\ntwo\nthree")
    panel = Panel.fit_prompt(ui.panel, 5, 8)

    {model, lease} =
      PromptRenderWindow.build_presented(context(panel), 80, nil,
        project_files: [],
        project_root: nil
      )

    assert Enum.all?(model.rows, &(not String.contains?(&1.text, "\0")))
    assert Enum.map(model.rows, & &1.text) == ["󰆏 [pasted 3 lines]", ""]
    [paste_row, _eof_row] = model.rows

    assert [
             %Minga.RenderModel.Window.InlineObject{
               kind: :paste,
               start_col: 0,
               end_col: 18,
               label: "󰆏 [pasted 3 lines]",
               accessibility_label: "Pasted 3 lines"
             }
           ] = paste_row.inline_objects

    {:windowed, rows} = lease.rows

    for entry <- Tuple.to_list(rows) do
      assert {:ok, {0, byte}} = VisualRow.source_position(entry, 1)
      assert byte in [0, byte_size(PromptBuffer.input_text(ui))]
    end

    expanded = PromptBuffer.toggle_paste_expand(ui)
    assert PromptBuffer.input_text(expanded) == "one\ntwo\nthree"
    assert PromptProjection.build(expanded.panel, 40).visible_rows == 3
  end

  test "collapsed paste insertion splits Unicode at the authoritative byte cursor" do
    ui = %UIState{} |> PromptBuffer.ensure() |> PromptBuffer.set_prompt_text("é界tail")
    Buffer.move_to(ui.panel.prompt_buffer, {0, byte_size("é界")})
    pasted = PromptBuffer.insert_paste(ui, "one\ntwo\nthree")
    assert PromptBuffer.input_lines(pasted) == ["é界", "\0PASTE:0", "tail"]
    assert PromptBuffer.prompt_text(pasted) == "é界\none\ntwo\nthree\ntail"
  end

  test "logical up and down cannot reactivate an old reading anchor after returning to the same cursor" do
    panel = panel("a\nb\nc") |> Panel.fit_prompt(4, 2)
    Buffer.move_to(panel.prompt_buffer, {2, 0})
    projection = PromptProjection.build(panel, 80)
    reading = Panel.scroll_prompt(panel, {projection.version, projection.cursor}, {0, 0})
    ui = %UIState{panel: reading}
    assert PromptProjection.build(reading, 80).scroll == 0
    assert %UIState{} = up = PromptBuffer.move_cursor_up(ui)
    assert up.panel.prompt_viewport.reading == nil
    assert %UIState{} = down = PromptBuffer.move_cursor_down(up)
    assert Buffer.cursor(panel.prompt_buffer) == {2, 0}
    assert down.panel.prompt_viewport.reading == nil
    assert down.panel.prompt_viewport.fit == {4, 2}
    assert PromptProjection.build(down.panel, 80).scroll == 1
  end

  describe "image markers" do
    setup do
      reference = %MingaAgent.Tool.Output.Reference{
        token: "artifact:1:#{String.duplicate("a", 64)}:#{String.duplicate("b", 32)}",
        media_type: "image/png",
        bytes: 10,
        sha256: String.duplicate("c", 64)
      }

      images =
        MingaAgent.DraftImages.new()
        |> MingaAgent.DraftImages.put(1, MingaAgent.DraftImages.Image.new(1, reference, "/a.png"))
        |> MingaAgent.DraftImages.put(2, MingaAgent.DraftImages.Image.new(2, reference, "/b.png"))

      %{
        images: images,
        one: MingaAgent.DraftImages.marker(1),
        two: MingaAgent.DraftImages.marker(2)
      }
    end

    test "a marker draws as its label and the cursor lands on either edge of it", %{
      images: images,
      one: one
    } do
      text = "see " <> one <> " ok"
      panel = %{panel(text) | draft_images: images}
      projection = PromptProjection.build(panel, 40)

      assert [%{text: "see 󰋩 [Image 1] ok", objects: [object]}] = projection.rows
      assert %{start_col: 4, end_col: 15, object_id: 1} = object
      assert PromptProjection.position(projection, {0, byte_size("see ")}) == {0, 4}
      assert PromptProjection.position(projection, {0, byte_size("see " <> one)}) == {0, 15}
    end

    test "a marker label never wraps across two rows", %{images: images, one: one, two: two} do
      text = "ab " <> one <> " cd " <> two

      for width <- 12..20 do
        panel = %{panel(text) | draft_images: images}
        rows = PromptProjection.build(panel, width).rows

        for label <- ["󰋩 [Image 1]", "󰋩 [Image 2]"] do
          assert Enum.any?(rows, &String.contains?(&1.text, label)),
                 "width #{width}: #{inspect(Enum.map(rows, & &1.text))}"
        end
      end
    end

    test "an unknown marker draws as a replacement character, untinted", %{images: images} do
      panel = %{panel("x" <> MingaAgent.DraftImages.marker(40)) | draft_images: images}
      assert [%{text: "x\u{FFFD}", objects: []}] = PromptProjection.build(panel, 20).rows
    end

    test "the label is tinted like the fold capsule", %{images: images, one: one} do
      panel = %{panel("see " <> one) | draft_images: images}
      theme = Theme.get!(:catppuccin_frappe)
      colors = Theme.fold_summary_colors(theme)

      {model, _lease} =
        PromptRenderWindow.build_presented(context(panel), 40, nil,
          project_files: [],
          project_root: nil
        )

      [row] = model.rows

      assert Enum.any?(
               row.spans,
               &(&1.start_col == 4 and &1.end_col == 15 and &1.bg == colors.capsule_bg and
                   &1.fg == colors.capsule_fg)
             )
    end
  end

  describe "collapsed paste capsules" do
    test "a paste placeholder row emits a :paste inline object with caption width plus two padding cells" do
      paste = Enum.map_join(1..12, "\n", &"line #{&1}")
      ui = %UIState{} |> PromptBuffer.ensure() |> PromptBuffer.insert_paste(paste)
      projection = PromptProjection.build(ui.panel, 80)

      assert [%{text: "󰆏 [pasted 12 lines]", pill?: true, objects: [object]}] = projection.rows

      assert %{
               kind: :paste,
               source_col: 0,
               start_col: 0,
               end_col: 19,
               label: "󰆏 [pasted 12 lines]",
               accessibility_label: "Pasted 12 lines"
             } = object

      assert object.object_id >= 0x10000
    end

    test "singular paste line count uses singular label and matching width" do
      {:ok, buffer} = Buffer.start_link(content: "\0PASTE:0")
      Buffer.move_to(buffer, {0, 0})

      panel = %Panel{
        prompt_buffer: buffer,
        visible: true,
        input_focused: true,
        pasted_blocks: [%{text: "only one line", expanded: false}]
      }

      assert [%{text: "󰆏 [pasted 1 line]", objects: [object]}] =
               PromptProjection.build(panel, 80).rows

      assert %{kind: :paste, start_col: 0, end_col: 17, accessibility_label: "Pasted 1 line"} =
               object
    end

    test "paste capsule shares the fold-summary tint and keeps object ids disjoint from image markers" do
      reference = %MingaAgent.Tool.Output.Reference{
        token: "artifact:1:#{String.duplicate("a", 64)}:#{String.duplicate("b", 32)}",
        media_type: "image/png",
        bytes: 10,
        sha256: String.duplicate("c", 64)
      }

      images =
        MingaAgent.DraftImages.new()
        |> MingaAgent.DraftImages.put(1, MingaAgent.DraftImages.Image.new(1, reference, "/a.png"))

      {:ok, buffer} =
        Buffer.start_link(content: MingaAgent.DraftImages.marker(1) <> "\n\0PASTE:0")

      Buffer.move_to(buffer, {0, 0})

      panel = %Panel{
        prompt_buffer: buffer,
        visible: true,
        input_focused: true,
        draft_images: images,
        pasted_blocks: [%{text: "a\nb\nc", expanded: false}]
      }

      theme = Theme.get!(:catppuccin_frappe)
      colors = Theme.fold_summary_colors(theme)

      {model, _lease} =
        PromptRenderWindow.build_presented(context(panel), 40, nil,
          project_files: [],
          project_root: nil
        )

      [image_row, paste_row] = model.rows
      [image_obj] = image_row.inline_objects
      [paste_obj] = paste_row.inline_objects

      assert image_obj.kind == :image
      assert paste_obj.kind == :paste
      assert image_obj.object_id != paste_obj.object_id

      assert [%{start_col: 0, end_col: 11, bg: capsule_bg, fg: capsule_fg}] = image_row.spans
      assert [%{start_col: 0, end_col: 18, bg: ^capsule_bg, fg: ^capsule_fg}] = paste_row.spans
      assert capsule_bg == colors.capsule_bg
      assert capsule_fg == colors.capsule_fg
    end

    test "Normal-mode cursor anywhere inside a paste placeholder lands inside the capsule and Visual selection covers it whole" do
      paste = "line 1\nline 2\nline 3"

      ui =
        %UIState{}
        |> PromptBuffer.ensure()
        |> PromptBuffer.set_prompt_text("before")

      Buffer.move_to(ui.panel.prompt_buffer, {0, 6})
      ui = PromptBuffer.insert_paste(ui, paste)
      panel = %{ui.panel | visible: true, input_focused: true}
      placeholder = "\0PASTE:0"

      for byte <- 0..(byte_size(placeholder) - 1) do
        Buffer.move_to(panel.prompt_buffer, {1, byte})
        projection = PromptProjection.build(panel, 80)
        assert PromptProjection.position(projection, {1, byte}) == {1, 0}
      end

      Buffer.move_to(panel.prompt_buffer, {1, byte_size(placeholder)})
      projection = PromptProjection.build(panel, 80)
      assert PromptProjection.position(projection, {1, byte_size(placeholder)}) == {1, 18}

      # Char-mode Visual selection touching an interior byte of "\0PASTE:0" covers the entire capsule.
      Buffer.move_to(panel.prompt_buffer, {1, 4})

      editing =
        VimState.transition(VimState.new(), :visual, %Minga.Mode.VisualState{
          visual_type: :char,
          visual_anchor: {1, 4}
        })

      ctx = %{context(panel) | editing: editing}

      {model, _lease} =
        PromptRenderWindow.build_presented(ctx, 80, nil, project_files: [], project_root: nil)

      assert model.selection.type == :char
      assert {model.selection.start_row, model.selection.start_col} == {1, 0}
      assert {model.selection.end_row, model.selection.end_col} == {1, 18}
    end

    test "accessibility_cursor snaps interior paste bytes to column 0 and keeps the end UTF-16 offset after the capsule" do
      paste = Enum.map_join(1..12, "\n", &"line #{&1}")

      ui =
        %UIState{}
        |> PromptBuffer.ensure()
        |> PromptBuffer.set_prompt_text("before")

      Buffer.move_to(ui.panel.prompt_buffer, {0, 6})
      ui = PromptBuffer.insert_paste(ui, paste)
      panel = %{ui.panel | visible: true, input_focused: true}
      placeholder = "\0PASTE:0"
      normal_ctx = %{context(panel) | editing: VimState.transition(VimState.new(), :normal)}

      for byte <- 0..(byte_size(placeholder) - 1) do
        Buffer.move_to(panel.prompt_buffer, {1, byte})

        {model, _lease} =
          PromptRenderWindow.build_presented(normal_ctx, 80, nil,
            project_files: [],
            project_root: nil
          )

        assert {model.cursor_row, model.cursor_col} == {1, 0}
        assert model.accessibility_cursor == {1, 0}
      end

      Buffer.move_to(panel.prompt_buffer, {1, byte_size(placeholder)})

      {insert_model, _lease} =
        PromptRenderWindow.build_presented(context(panel), 80, nil,
          project_files: [],
          project_root: nil
        )

      # "󰆏 [pasted 12 lines]" is 19 display columns and 20 UTF-16 code units (U+F018F is a surrogate pair).
      assert {insert_model.cursor_row, insert_model.cursor_col} == {1, 19}
      assert insert_model.accessibility_cursor == {1, 20}
    end

    test "Tab expand/collapse and saved-draft restore preserve collapsed paste capsules without migration" do
      paste = "alpha\nbeta\ngamma\ndelta"
      ui = %UIState{} |> PromptBuffer.ensure() |> PromptBuffer.insert_paste(paste)
      assert {:ok, saved} = PromptBuffer.draft_snapshot(ui, [])
      assert saved.text == "\0PASTE:0"
      assert saved.paste_blocks == [{paste, false}]

      # Restore into a fresh composer and verify the :paste inline object is emitted immediately.
      assert {:ok, restored} = PromptBuffer.restore_draft(%UIState{}, saved)

      assert [%{text: "󰆏 [pasted 4 lines]", objects: [%{kind: :paste, end_col: 18}]}] =
               PromptProjection.build(restored.panel, 80).rows

      # Tab expands into the real source lines (no :paste object), and Tab again collapses back to a :paste capsule.
      Buffer.move_to(restored.panel.prompt_buffer, {0, 0})
      assert {:handled, expanded} = PromptBuffer.toggle_paste_at_cursor(restored)
      assert PromptBuffer.input_text(expanded) == paste
      assert Enum.all?(PromptProjection.build(expanded.panel, 80).rows, &(&1.objects == []))

      Buffer.move_to(expanded.panel.prompt_buffer, {1, 2})
      assert {:handled, collapsed} = PromptBuffer.toggle_paste_at_cursor(expanded)
      assert PromptBuffer.input_text(collapsed) == "\0PASTE:0"

      assert [%{text: "󰆏 [pasted 4 lines]", objects: [%{kind: :paste, end_col: 18}]}] =
               PromptProjection.build(collapsed.panel, 80).rows
    end
  end

  test "wrapped single-line prompt emits exact accessibility_cursor independent of focus and nil when offscreen" do
    text = String.duplicate("a", 35)
    panel = panel(text) |> Panel.fit_prompt(4, 2)
    Buffer.move_to(panel.prompt_buffer, {0, 1})
    projection = PromptProjection.build(panel, 80)
    marker = {projection.version, projection.cursor}
    scrolled_below = Panel.scroll_prompt(panel, marker, PromptProjection.anchor(projection, 4))

    for focused? <- [true, false] do
      p = %{scrolled_below | input_focused: focused?}

      {model, _lease} =
        PromptRenderWindow.build_presented(context(p), 80, nil,
          presentation_id: 901,
          project_files: [],
          project_root: nil
        )

      # Every wrapped segment is emitted as :normal on logical line 0 and cursor_row clamps to 0.
      assert Enum.all?(model.rows, &(&1.row_type == :normal and &1.buf_line == 0))
      assert model.cursor_row == 0
      refute model.cursor_visible
      assert model.accessibility_cursor == nil
      assert encoded_accessibility_cursor(model) == nil
      assert encoded_overlay_delta_cursor_utf16(model) == 0xFFFF_FFFF
    end

    # Cursor below the scrolled viewport is also absent, focused or unfocused.
    Buffer.move_to(panel.prompt_buffer, {0, 35})
    end_proj = PromptProjection.build(panel, 80)
    end_marker = {end_proj.version, end_proj.cursor}
    scrolled_above = Panel.scroll_prompt(panel, end_marker, PromptProjection.anchor(end_proj, 0))

    for focused? <- [true, false] do
      p = %{scrolled_above | input_focused: focused?}

      {model, _lease} =
        PromptRenderWindow.build_presented(context(p), 80, nil,
          presentation_id: 902,
          project_files: [],
          project_root: nil
        )

      refute model.cursor_visible
      assert model.accessibility_cursor == nil
      assert encoded_accessibility_cursor(model) == nil
    end

    # Unfocused cursor inside a visible wrapped continuation emits its exact presented row and UTF-16 offset.
    Buffer.move_to(panel.prompt_buffer, {0, 17})
    mid_proj = PromptProjection.build(panel, 80)
    mid_marker = {mid_proj.version, mid_proj.cursor}
    at_mid = Panel.scroll_prompt(panel, mid_marker, PromptProjection.anchor(mid_proj, 4))
    unfocused_mid = %{at_mid | input_focused: false}

    {model, lease} =
      PromptRenderWindow.build_presented(context(unfocused_mid), 80, nil,
        presentation_id: 903,
        project_files: [],
        project_root: nil
      )

    refute model.cursor_visible
    assert model.accessibility_cursor == {0, 1}
    assert encoded_accessibility_cursor(model) == {0, 1}
    assert encoded_overlay_delta_cursor_utf16(model) == 1
    [first_row | _] = model.rows
    assert {:ok, target} = TextPresentation.resolve(lease, 0, first_row.row_id, 1)
    assert {target.line, target.byte} == {0, 17}
  end

  defp encoded_accessibility_cursor(model) do
    [<<0x80, size::32, payload::binary-size(size)>> | _] = WindowEncoder.encode(model)
    <<count::8, sections::binary>> = payload

    {sections, <<>>} =
      Enum.map_reduce(1..count, sections, fn _,
                                             <<id::8, length::32, data::binary-size(length),
                                               rest::binary>> ->
        {{id, data}, rest}
      end)

    {0x0C, <<_gen::64, cursor_row::16, cursor_utf16::32, _rest::binary>>} =
      List.keyfind(sections, 0x0C, 0)

    if cursor_row == 0xFFFF or cursor_utf16 == 0xFFFF_FFFF,
      do: nil,
      else: {cursor_row, cursor_utf16}
  end

  defp encoded_overlay_delta_cursor_utf16(model) do
    <<0xA0, _win::16, _epoch::32, _flags::8, _row::16, _col::16, _shape::8, utf16::32>> =
      WindowEncoder.encode_overlay_delta(model)

    utf16
  end

  defp panel(text) do
    {:ok, buffer} = Buffer.start_link(content: text)
    Buffer.move_to(buffer, {0, 0})
    %Panel{prompt_buffer: buffer, visible: true, input_focused: true}
  end

  defp context(panel) do
    %ViewContext{
      ui_state: %UIState{panel: panel},
      capabilities: Capabilities.default(),
      theme: Theme.get!(:catppuccin_frappe),
      editing: VimState.transition(VimState.new(), :insert),
      buffers: nil
    }
  end
end
