defmodule Minga.Test.ProtocolGolden.Messages.Window do
  @moduledoc """
  Message golden fixtures for editor windows: the full row snapshot, the overlay, viewport and row deltas, indent guides, the text presentation binding and resident semantics.

  The row opcodes carry every row type, highlight spans with every attribute bit, inline objects, multi-byte and invalid UTF-8 row text, and every overlay section. Sections the schema describes use its names; the delta row entries and splices, which the schema leaves to hand decoders, use the names in `docs/GUI_PROTOCOL.md`.
  """

  import Bitwise
  import Minga.Test.ProtocolGolden.Wire

  alias Minga.Frontend.Adapter.GUI.WindowEncoder
  alias Minga.RenderModel.Window, as: RenderWindow
  alias Minga.RenderModel.Window.Annotation
  alias Minga.RenderModel.Window.Cursorline
  alias Minga.RenderModel.Window.DiagnosticRange
  alias Minga.RenderModel.Window.DocumentHighlight
  alias Minga.RenderModel.Window.GutterMetrics
  alias Minga.RenderModel.Window.HitRegion
  alias Minga.RenderModel.Window.IndentGuides
  alias Minga.RenderModel.Window.InlineObject
  alias Minga.RenderModel.Window.PaneGeometry
  alias Minga.RenderModel.Window.ResidentSemantics
  alias Minga.RenderModel.Window.Row
  alias Minga.RenderModel.Window.RowDelta
  alias Minga.RenderModel.Window.RowSplice
  alias Minga.RenderModel.Window.ScrollPresentation
  alias Minga.RenderModel.Window.SearchMatch
  alias Minga.RenderModel.Window.Selection
  alias Minga.RenderModel.Window.Span
  alias Minga.RenderModel.Window.Viewport
  alias Minga.Test.ProtocolGolden.Messages
  alias Minga.Test.ProtocolGolden.Schema

  @invalid_utf8 <<"bad ", 0xFF, 0xFE, " text ", 0xC0>>
  @content "gui_window_content"

  @spec fixtures() :: [Messages.fixture()]
  def fixtures do
    content_fixtures() ++
      overlay_fixtures() ++
      viewport_fixtures() ++
      rows_delta_fixtures() ++
      indent_guide_fixtures() ++ text_presentation_fixtures() ++ resident_semantics_fixtures()
  end

  # ── Shared model values ───────────────────────────────────────────────────

  defp rows do
    [
      %Row{
        row_id: 1,
        row_type: :normal,
        buf_line: 0,
        content_hash: 0xDEAD_BEEF,
        text: "defmodule Café do # 日本語 🚀",
        spans: [
          %Span{
            start_col: 0,
            end_col: 9,
            fg: 0xC678DD,
            bg: 0,
            attrs: 0x01,
            font_weight: 7,
            font_id: 0
          },
          %Span{
            start_col: 10,
            end_col: 14,
            fg: 0xE5C07B,
            bg: 0x282C34,
            attrs: 0x02 ||| 0x04 ||| 0x08 ||| 0x10,
            font_weight: 0,
            font_id: 255
          }
        ],
        inline_objects: [
          %InlineObject{
            start_col: 18,
            end_col: 29,
            kind: :image,
            object_id: 0xFFFF_FFFF,
            label: "󰋩 [Image 1]",
            accessibility_label: "Image 1, shot.png, PNG"
          }
        ]
      },
      %Row{
        row_id: 2,
        row_type: :fold_start,
        buf_line: 1,
        content_hash: 2,
        source_lines: 5,
        text: "  def run do ···",
        spans: []
      },
      %Row{
        row_id: 0xFFFF_FFFF_FFFF_FFFF,
        row_type: :virtual_line,
        buf_line: 6,
        content_hash: 3,
        text: "virtual",
        spans: []
      },
      %Row{row_id: 4, row_type: :block, buf_line: 6, content_hash: 4, text: "", spans: []},
      %Row{
        row_id: 5,
        row_type: :normal,
        buf_line: 6,
        content_hash: 5,
        text: @invalid_utf8,
        spans: [%Span{start_col: 0, end_col: 3, fg: 0xFFFFFF, bg: 0xFFFFFF, attrs: 0}]
      },
      %Row{
        row_id: 6,
        row_type: :wrap_continuation,
        buf_line: 6,
        content_hash: 6,
        text: "continued",
        spans: []
      }
    ]
  end

  defp geometry do
    %PaneGeometry{
      window_id: 3,
      total_rect: {1, 0, 80, 25},
      content_rect: {2, 0, 80, 24},
      text_rect: {2, 6, 74, 24},
      gutter_rect: {2, 0, 6, 24},
      clip_rect: {2, 6, 74, 24},
      viewport: %Viewport{
        top: 0,
        left: 0,
        rows: 24,
        cols: 74,
        total_lines: 0xFFFF_FFFF,
        visual_row_offset: 2,
        total_visual_rows: 120
      },
      gutter_metrics: %GutterMetrics{line_number_width: 4, sign_col_width: 2},
      hit_regions:
        for {kind, i} <-
              Enum.with_index([
                :text,
                :gutter,
                :fold_control,
                :modeline,
                :divider,
                :status_bar,
                :file_label
              ]) do
          %HitRegion{kind: kind, rect: {i, i + 1, 10, 1}, window_id: 3}
        end
    }
  end

  defp identity,
    do: %{
      basename: "config.exs",
      directory: "apps/api/config",
      qualifier: "api/config",
      focused: true,
      modified: true,
      label_visible: true
    }

  defp minga_cursor(n),
    do: %{
      row_id: n,
      column: 4,
      label_column: 12,
      title: "Task #{n} λ",
      target: "agent:open:#{n}",
      label: "Minga"
    }

  defp windowed(extra) do
    struct!(
      %RenderWindow{
        window_id: 3,
        content_kind: :buffer,
        rect: {2, 0, 80, 24},
        rows: [],
        cursor_row: 0,
        cursor_col: 0,
        cursor_shape: :block
      },
      extra
    )
  end

  defp every_section_window do
    windowed(
      rows: rows(),
      cursor_row: 0xFFFF,
      cursor_col: 7,
      cursor_shape: :beam,
      scroll_left: 2,
      content_epoch: 0xFFFF_FFFF,
      full_refresh: false,
      selection: %Selection{type: :char, start_row: 0, start_col: 1, end_row: 3, end_col: 0xFFFF},
      search_matches: [
        %SearchMatch{row: 0, start_col: 0, end_col: 9, is_current: true},
        %SearchMatch{row: 4, start_col: 1, end_col: 2}
      ],
      diagnostic_ranges:
        for {severity, i} <- Enum.with_index([:error, :warning, :info, :hint]) do
          %DiagnosticRange{start_row: i, start_col: 0, end_row: i, end_col: 5, severity: severity}
        end,
      document_highlights:
        for {kind, i} <- Enum.with_index([:text, :read, :write, :hover]) do
          %DocumentHighlight{start_row: i, start_col: 1, end_row: i, end_col: 4, kind: kind}
        end,
      annotations: [
        %Annotation{row: 0, kind: :inline_pill, fg: 0xFFFFFF, bg: 0xE06C75, text: "2 errors"},
        %Annotation{row: 1, kind: :inline_text, fg: 0x5C6370, bg: 0, text: "You, 3 days ago · λ"},
        %Annotation{row: 2, kind: :gutter_icon, fg: 0x98C379, bg: 0, text: ""}
      ],
      geometry: geometry(),
      cursorline: %Cursorline{row: 5, bg_rgb: 0x2C313A},
      accessibility_label: "config.exs [read-only]",
      accessibility_generation: 0xFFFF_FFFF_FFFF_FFFF,
      accessibility_cursor: {0, 7},
      accessibility_selection_ranges: [{0, 1, 9}, {1, 0, 0xFFFF_FFFF}],
      file_identity: identity(),
      file_icon: {"\uE62D", 0x9B59B6},
      review_source: %{ordinal: 2, total: 5, path: "/src/apps/api/config/config.exs"},
      review_frame: %{
        title: "Review",
        footer: "2 of 5",
        keys: "a accept · r reject",
        focused: true
      },
      minga_cursors: [minga_cursor(1), minga_cursor(5), minga_cursor(6)],
      scroll_seq: 7,
      scroll_ack: 5,
      authoritative_scroll_seq: 4,
      fold_generation: 2,
      buffer_sequence: 19,
      horizontal_pan_ack: 3,
      horizontal_pan_limit: 0xFFFF
    )
  end

  # ── gui_window_content ────────────────────────────────────────────────────

  defp content_fixtures do
    resident_rows = [
      %Row{row_id: 10, row_type: :normal, buf_line: 0, content_hash: 10, text: "one", spans: []},
      %Row{
        row_id: 11,
        row_type: :fold_start,
        buf_line: 1,
        content_hash: 11,
        source_lines: 1,
        text: "two",
        spans: []
      },
      %Row{row_id: 12, row_type: :normal, buf_line: 2, content_hash: 12, text: "three", spans: []}
    ]

    resident_geometry = %{geometry() | viewport: %{geometry().viewport | total_lines: 3}}

    cases = [
      {"windowed_empty", windowed(cursor_visible: false)},
      {"windowed_every_section", every_section_window()},
      {"windowed_selection_line",
       windowed(
         cursor_shape: :underline,
         selection: %Selection{type: :line, start_row: 1, start_col: 0, end_row: 2, end_col: 0}
       )},
      {"windowed_selection_block",
       windowed(
         selection: %Selection{type: :block, start_row: 1, start_col: 2, end_row: 3, end_col: 4},
         minga_cursor: minga_cursor(9)
       )},
      {"resident_unwrapped_hidden_rows",
       windowed(
         row_store_mode: {:resident, 3},
         rows: resident_rows,
         hidden_ranges: [{2, 1}],
         geometry: resident_geometry,
         document_highlights: [
           %DocumentHighlight{start_row: 0, start_col: 0, end_row: 0, end_col: 3, kind: :hover}
         ],
         cursor_row: 2,
         cursor_col: 1,
         accessibility_cursor: {0, 1},
         accessibility_label: "a.ex"
       )},
      {"resident_wrapped",
       windowed(
         row_store_mode: {:resident, 1},
         wrapped: true,
         rows: [hd(resident_rows)],
         hidden_ranges: [{0, 1}],
         cursorline: %Cursorline{row: 2, bg_rgb: 1}
       )}
    ]

    for {label, window} <- cases do
      Messages.inbound(
        @content,
        label,
        WindowEncoder.encode_window_content(window),
        content_body(window)
      )
    end
  end

  defp resident?(%RenderWindow{row_store_mode: {:resident, _count}}), do: true
  defp resident?(%RenderWindow{}), do: false

  defp content_body(%RenderWindow{} = w) do
    resident = resident?(w)

    flags =
      bool(w.full_refresh) ||| if(not resident and w.cursor_visible, do: 0x02, else: 0) |||
        case {resident, w.wrapped} do
          {false, _} -> 0
          {true, true} -> 0x08
          {true, false} -> 0x04
        end

    header =
      Schema.section_entry(@content, "header", %{
        window_id: w.window_id,
        flags: flags,
        cursor_row: if(resident, do: 0, else: w.cursor_row),
        cursor_col: if(resident, do: 0, else: w.cursor_col),
        cursor_shape: shape(w.cursor_shape),
        scroll_left: w.scroll_left,
        content_epoch: w.content_epoch
      })

    rows = Schema.section_entry(@content, "rows", Enum.map(w.rows, &row_value/1))

    sections(
      32,
      [header, rows | overlay_sections(w, @content)] ++ tail_sections(w, @content, :if_present)
    )
  end

  # The sections after the rows that 0x80, A1 and A2 share, in the encoder's order.
  defp overlay_sections(%RenderWindow{} = w, opcode) do
    s = &Schema.section_entry(@content, &1, &2)

    windowed_overlays =
      if resident?(w) do
        if w.document_highlights == [],
          do: [],
          else: [s.("document_highlights", Enum.map(w.document_highlights, &highlight_value/1))]
      else
        [
          s.("selection", selection_value(w.selection)),
          s.(
            "search_matches",
            Enum.map(
              w.search_matches,
              &Map.update!(Map.from_struct(&1), :is_current, fn c -> bool(c) end)
            )
          ),
          s.(
            "diagnostic_ranges",
            Enum.map(
              w.diagnostic_ranges,
              &%{Map.from_struct(&1) | severity: severity(&1.severity)}
            )
          ),
          s.("document_highlights", Enum.map(w.document_highlights, &highlight_value/1)),
          s.("annotations", Enum.map(w.annotations, &annotation_value/1))
        ]
      end

    geometry = if w.geometry, do: [s.("geometry", geometry_value(w.geometry))], else: []

    cursorline =
      case {resident?(w), w.cursorline} do
        {false, %Cursorline{row: row, bg_rgb: bg}} when bg != 0 and row != 0xFFFF ->
          {rect_row, _col, _width, _height} = w.rect
          [s.("cursorline", %{row: row - rect_row, bg: bg})]

        _other ->
          []
      end

    scroll = if w.geometry, do: [s.("scroll_presentation", scroll_value(w))], else: []

    {cursor, ranges} =
      if resident?(w) and opcode == @content,
        do: {nil, []},
        else: {w.accessibility_cursor, w.accessibility_selection_ranges}

    {cursor_row, cursor_utf16} = cursor || {0xFFFF, 0xFFFF_FFFF}

    accessibility =
      s.("accessibility", %{
        generation: w.accessibility_generation,
        cursor_row: cursor_row,
        cursor_utf16: cursor_utf16,
        selection_ranges:
          Enum.map(ranges, fn {row, a, b} -> %{row: row, start_utf16: a, end_utf16: b} end),
        label: w.accessibility_label
      })

    windowed_overlays ++ geometry ++ cursorline ++ scroll ++ [accessibility]
  end

  defp tail_sections(%RenderWindow{} = w, _opcode, identity_update) do
    s = &Schema.section_entry(@content, &1, &2)

    hidden =
      case w do
        %RenderWindow{
          row_store_mode: {:resident, _},
          wrapped: false,
          hidden_ranges: [_ | _] = ranges
        } ->
          [
            s.(
              "hidden_rows",
              Enum.map(ranges, fn {start, count} -> %{start_row: start, row_count: count} end)
            )
          ]

        _other ->
          []
      end

    replace = identity_update == :replace

    file =
      case w.file_identity do
        nil when replace ->
          [
            s.("file_identity", %{
              identity: %{flags: 0, basename: "", directory: "", qualifier: ""}
            })
          ]

        nil ->
          []

        id ->
          [
            s.("file_identity", %{
              identity:
                Map.put(
                  id,
                  :flags,
                  bool(id.focused) ||| bool(id.modified) <<< 1 ||| bool(id.label_visible) <<< 2
                )
            })
          ]
      end

    file_icon =
      case w.file_icon do
        nil when replace ->
          [s.("file_icon", %{icon: %{icon: "", color: 0}})]

        nil ->
          []

        {icon, color} ->
          [s.("file_icon", %{icon: %{icon: icon, color: color}})]
      end

    review_source =
      case w.review_source do
        nil when replace -> [s.("review_source", %{source: %{ordinal: 0, total: 0, path: ""}})]
        nil -> []
        source -> [s.("review_source", %{source: source})]
      end

    review_frame =
      case w.review_frame do
        nil when replace ->
          [s.("review_frame", %{frame: %{flags: 0, title: "", footer: "", keys: ""}})]

        nil ->
          []

        frame ->
          [
            s.("review_frame", %{
              frame: Map.put(frame, :flags, if(frame.focused, do: 0x03, else: 0x01))
            })
          ]
      end

    cursors =
      case {w.minga_cursors, w.minga_cursor} do
        {[_ | _] = all, _} -> all
        {[], %{} = one} -> [one]
        {[], nil} -> []
      end

    minga =
      case cursors do
        [] when replace ->
          [
            s.("minga_cursor", %{
              cursor: %{row_id: 0, column: 0, label_column: 0, title: "", target: "", label: ""}
            })
          ]

        [] ->
          []

        [primary] ->
          [s.("minga_cursor", %{cursor: primary})]

        [primary | extra] ->
          [s.("minga_cursor", %{cursor: primary}), s.("minga_cursors", extra)]
      end

    if identity_update == :retain,
      do: hidden,
      else: hidden ++ file ++ file_icon ++ review_source ++ review_frame ++ minga
  end

  defp row_value(%Row{} = r) do
    %{
      row_type: row_type(r.row_type),
      row_id: r.row_id,
      buf_line: r.buf_line,
      content_hash: r.content_hash,
      source_lines: Row.source_lines(r),
      text: r.text,
      spans: Enum.map(r.spans, &Map.from_struct/1),
      inline_objects: Enum.map(r.inline_objects, &%{Map.from_struct(&1) | kind: 1})
    }
  end

  defp selection_value(nil), do: %{type: 0}

  defp selection_value(%Selection{} = s),
    do: %{Map.from_struct(s) | type: Map.fetch!(%{char: 1, line: 2, block: 3}, s.type)}

  defp highlight_value(%DocumentHighlight{} = h),
    do: %{Map.from_struct(h) | kind: Map.fetch!(%{text: 1, read: 2, write: 3, hover: 4}, h.kind)}

  defp annotation_value(%Annotation{} = a),
    do: %{
      Map.from_struct(a)
      | kind: Map.fetch!(%{inline_pill: 0, inline_text: 1, gutter_icon: 2}, a.kind)
    }

  defp rect({row, col, width, height}), do: %{row: row, col: col, width: width, height: height}

  defp geometry_value(%PaneGeometry{} = g) do
    hit_kinds = %{
      text: 1,
      gutter: 2,
      fold_control: 3,
      modeline: 4,
      divider: 5,
      status_bar: 6,
      file_label: 7
    }

    %{
      window_id: g.window_id,
      total_rect: rect(g.total_rect),
      content_rect: rect(g.content_rect),
      text_rect: rect(g.text_rect),
      gutter_rect: rect(g.gutter_rect),
      clip_rect: rect(g.clip_rect),
      viewport_top: g.viewport.top,
      viewport_left: g.viewport.left,
      viewport_rows: g.viewport.rows,
      viewport_cols: g.viewport.cols,
      viewport_total_lines: g.viewport.total_lines,
      viewport_visual_row_offset: g.viewport.visual_row_offset,
      viewport_total_visual_rows: g.viewport.total_visual_rows,
      line_number_width: g.gutter_metrics.line_number_width,
      sign_col_width: g.gutter_metrics.sign_col_width,
      hit_regions:
        Enum.map(
          g.hit_regions,
          &%{kind: Map.fetch!(hit_kinds, &1.kind), rect: rect(&1.rect), id: &1.window_id}
        )
    }
  end

  # The presentation is a model value the window derives; the fixture records it as the encoder must write it.
  defp scroll_value(%RenderWindow{} = w) do
    p = ScrollPresentation.from_window(w)

    p
    |> Map.from_struct()
    |> Map.put(
      :flags,
      bool(p.reset_required) ||| bool(p.wrapped) <<< 1 ||| bool(p.can_pan_horizontally) <<< 2
    )
  end

  defp row_type(type),
    do:
      Map.fetch!(
        %{normal: 0, fold_start: 1, virtual_line: 2, block: 3, wrap_continuation: 4},
        type
      )

  defp shape(shape), do: Map.fetch!(%{block: 0, beam: 1, underline: 2}, shape)
  defp severity(severity), do: Map.fetch!(%{error: 0, warning: 1, info: 2, hint: 3}, severity)

  defp bool(true), do: 1
  defp bool(_), do: 0

  # ── gui_window_overlay_delta ──────────────────────────────────────────────

  defp overlay_fixtures do
    cases = [
      {"cursor_only", windowed(cursor_row: 3, cursor_col: 4)},
      {"hidden_cursor_no_accessibility",
       windowed(
         cursor_visible: false,
         cursor_shape: :underline,
         cursorline: %Cursorline{row: 0xFFFF, bg_rgb: 5}
       )},
      {"cursorline",
       windowed(
         cursor_row: 3,
         cursor_col: 4,
         cursor_shape: :beam,
         content_epoch: 9,
         cursorline: %Cursorline{row: 5, bg_rgb: 0x2C313A},
         accessibility_cursor: {3, 0xFFFF_FFFE}
       )},
      {"resident_hover_source",
       windowed(
         row_store_mode: {:resident, 10},
         content_epoch: 2,
         cursorline: %Cursorline{row: 5, bg_rgb: 0x2C313A},
         document_highlights: [
           %DocumentHighlight{start_row: 0, start_col: 2, end_row: 0, end_col: 6, kind: :hover},
           %DocumentHighlight{start_row: 1, start_col: 0, end_row: 1, end_col: 1, kind: :hover}
         ]
       )},
      {"resident_no_hover", windowed(row_store_mode: {:resident, 10}, content_epoch: 2)}
    ]

    for {label, window} <- cases do
      Messages.inbound(
        "gui_window_overlay_delta",
        label,
        WindowEncoder.encode_overlay_delta(window),
        overlay_body(window)
      )
    end
  end

  defp overlay_body(%RenderWindow{} = w) do
    resident = resident?(w)
    cursor_visible = not resident and w.cursor_visible

    cursorline =
      case {resident, w.cursorline} do
        {false, %Cursorline{row: row, bg_rgb: bg}} when bg != 0 and row != 0xFFFF ->
          {rect_row, _col, _width, _height} = w.rect
          [cursorline_row: u16(row - rect_row), cursorline_bg: rgb(bg)]

        _other ->
          []
      end

    highlights = if resident, do: w.document_highlights, else: []
    {_row, utf16} = if(resident, do: nil, else: w.accessibility_cursor) || {0, 0xFFFF_FFFF}

    hover =
      case highlights do
        [] ->
          []

        _ ->
          [
            hover_source:
              Schema.section(
                @content,
                "document_highlights",
                Enum.map(highlights, &highlight_value/1)
              )
          ]
      end

    record(
      [
        window_id: u16(w.window_id),
        content_epoch: u32(w.content_epoch),
        flags:
          u8(bool(cursor_visible) ||| bool(cursorline != []) <<< 1 ||| bool(hover != []) <<< 2),
        cursor_row: u16(w.cursor_row),
        cursor_col: u16(w.cursor_col),
        cursor_shape: u8(shape(w.cursor_shape))
      ] ++ cursorline ++ [accessibility_cursor_utf16: u32(utf16)] ++ hover
    )
  end

  # ── gui_window_viewport_delta and gui_window_rows_delta ───────────────────

  defp delta_header(opcode, %RenderWindow{} = w) do
    Schema.section_entry(opcode, "header", %{
      window_id: w.window_id,
      content_epoch: w.content_epoch,
      flags: bool(w.cursor_visible),
      cursor_row: w.cursor_row,
      cursor_col: w.cursor_col,
      cursor_shape: shape(w.cursor_shape),
      scroll_left: w.scroll_left
    })
  end

  defp row_entries(rows, previous_hashes) do
    for %Row{} = row <- rows do
      if Map.get(previous_hashes, row.row_id) == row.content_hash do
        record(entry_type: u8(0), row_id: u64(row.row_id), content_hash: u32(row.content_hash))
      else
        {:record, [{"EntryType", u8(1)} | Schema.fields("row", row_value(row))]}
      end
    end
  end

  defp viewport_fixtures do
    window = every_section_window()
    previous = %{1 => 0xDEAD_BEEF, 2 => 2, 4 => 999}

    cases = [
      {"all_full_rows", window, %{}, :if_present},
      {"refs_and_full_rows", window, previous, :if_present},
      {"identity_retained", %{window | file_identity: nil, minga_cursors: []}, previous, :retain},
      {"identity_cleared", windowed(rows: rows(), cursor_visible: false), %{}, :replace},
      {"resident_hidden_rows",
       windowed(
         row_store_mode: {:resident, 3},
         rows: Enum.take(rows(), 1),
         hidden_ranges: [{1, 2}],
         accessibility_cursor: {0, 3},
         accessibility_label: "a.ex"
       ), %{}, :if_present}
    ]

    for {label, w, hashes, identity} <- cases do
      {encoded, _has_refs} = WindowEncoder.encode_viewport_delta(w, hashes, identity)
      opcode = "gui_window_viewport_delta"
      rows = {0x02, "rows", list(32, row_entries(w.rows, hashes))}

      body =
        sections(
          32,
          [delta_header(opcode, w), rows | overlay_sections(w, opcode)] ++
            tail_sections(w, opcode, identity)
        )

      Messages.inbound(opcode, label, encoded, body)
    end
  end

  defp rows_delta_fixtures do
    [a, b, c, d | _] = rows()
    window = windowed(rows: [a, b, c, d], content_epoch: 4, full_refresh: false)

    cases = [
      {"no_splices", window, RowDelta.new(4, 4, []), %{}},
      {"insert_and_delete", window,
       RowDelta.new(5, 3, [RowSplice.new(0, 1, [a]), RowSplice.new(2, 2, [])]), %{}},
      {"ref_entries", window, RowDelta.new(2, 4, [RowSplice.new(1, 0, [b, c])]),
       %{2 => 2, 0xFFFF_FFFF_FFFF_FFFF => 3}},
      {"resident_hidden_rows_only",
       windowed(
         row_store_mode: {:resident, 4},
         rows: [a, b, c, d],
         hidden_ranges: [{1, 1}, {3, 1}]
       ), RowDelta.new(4, 4, []), %{}}
    ]

    for {label, w, planned, hashes} <- cases do
      {:ok, delta} = planned
      {encoded, _has_refs} = WindowEncoder.encode_rows_delta(w, delta, hashes)
      opcode = "gui_window_rows_delta"

      splices =
        record(
          base_row_count: u32(delta.base_row_count),
          result_row_count: u32(delta.result_row_count),
          splices:
            list(
              32,
              for s <- delta.splices do
                record(
                  start_index: u32(s.start_index),
                  delete_count: u32(s.delete_count),
                  insert_entries: list(32, row_entries(s.insert_rows, hashes))
                )
              end
            )
        )

      body =
        sections(
          32,
          [delta_header(opcode, w), {0x0B, "row_splices", splices} | overlay_sections(w, opcode)] ++
            tail_sections(w, opcode, :if_present)
        )

      Messages.inbound(opcode, label, encoded, body)
    end
  end

  # ── gui_indent_guides ─────────────────────────────────────────────────────

  defp indent_guide_fixtures do
    cases = [
      {"no_guides",
       %IndentGuides{
         window_id: 1,
         tab_width: 4,
         active_guide_col: 0xFFFF,
         guide_cols: [],
         line_indent_levels: [1, 2]
       }},
      {"guides_and_levels",
       %IndentGuides{
         window_id: 2,
         tab_width: 2,
         active_guide_col: 4,
         guide_cols: [0, 2, 4],
         line_indent_levels: [0, 1, 2, 3, 255]
       }},
      {"guides_no_levels",
       %IndentGuides{
         window_id: 0xFFFF,
         tab_width: 8,
         active_guide_col: 0,
         guide_cols: [0],
         line_indent_levels: []
       }},
      # The guide count is a u8, so 255 guides is the most one message carries.
      {"max_guides",
       %IndentGuides{
         window_id: 3,
         tab_width: 1,
         active_guide_col: 254,
         guide_cols: Enum.to_list(0..254),
         line_indent_levels: [255]
       }}
    ]

    for {label, guides} <- cases do
      [encoded] =
        WindowEncoder.encode_frame_metadata(%{windowed([]) | indent_guides: guides, gutter: nil})

      Messages.inbound("gui_indent_guides", label, encoded, guides_body(guides))
    end
  end

  # With no guide columns the encoder ends after the zero count, so the levels are absent.
  defp guides_body(%IndentGuides{guide_cols: []} = g),
    do:
      record(
        window_id: u16(g.window_id),
        tab_width: u8(g.tab_width),
        active_guide_col: u16(g.active_guide_col),
        guide_cols: list(8, [])
      )

  defp guides_body(%IndentGuides{} = g) do
    record(
      window_id: u16(g.window_id),
      tab_width: u8(g.tab_width),
      active_guide_col: u16(g.active_guide_col),
      guide_cols: list(8, Enum.map(g.guide_cols, &u16/1)),
      indent_levels: list(16, Enum.map(g.line_indent_levels, &u8/1))
    )
  end

  # ── gui_text_presentation ─────────────────────────────────────────────────

  defp text_presentation_fixtures do
    for {label, window_id, kind, id} <- [
          {"buffer", 3, :buffer, 1},
          {"agent_prompt_max", 65_534, :agent_prompt, 0xFFFF_FFFF_FFFF_FFFF}
        ] do
      w = %{windowed([]) | window_id: window_id, content_kind: kind, text_presentation_id: id}

      Messages.inbound(
        "gui_text_presentation",
        label,
        WindowEncoder.encode_text_presentation(w),
        record(window_id: u16(window_id), presentation_id: u64(id))
      )
    end
  end

  # ── gui_resident_semantics ────────────────────────────────────────────────

  defp resident_semantics_fixtures do
    alias ResidentSemantics.{
      AnnotationReplace,
      Cursor,
      DiagnosticReplace,
      GuideReplace,
      GuideRun,
      Header
    }

    header = %Header{
      window_id: 3,
      content_epoch: 2,
      mode: :keyframe,
      base_revision: 0,
      revision: 1,
      target_row_revision: 1,
      row_count: 0,
      first_row_id: 0,
      last_row_id: 0
    }

    empty = %ResidentSemantics{
      header: header,
      cursor: %Cursor{eligible: false, row: 0, col: 0},
      tab_width: 4,
      active_guide_col: 0xFFFF,
      guide_cols: [],
      row_splices: [],
      guide_replacements: []
    }

    diagnostic = %{start_row: 1, start_col: 2, end_row: 3, end_col: 4, severity: :warning}
    annotation = %Annotation{row: 2, kind: :inline_text, fg: 0x5C6370, bg: 0, text: "blame · λ"}

    keyframe = %{
      empty
      | header: %{header | row_count: 65_536, first_row_id: 1, last_row_id: 0xFFFF_FFFF_FFFF_FFFF},
        cursor: %Cursor{eligible: true, row: 65_535, col: 0xFFFF},
        cursorline: %ResidentSemantics.Cursorline{row: 65_535, bg_rgb: 0x2C313A},
        selection: %ResidentSemantics.Selection{
          type: :char,
          start_row: 0,
          start_col: 1,
          end_row: 9,
          end_col: 2
        },
        guide_cols: [0, 4, 8],
        active_guide_col: 4,
        guide_replacements: [
          %GuideReplace{
            start_row: 0,
            end_row: 65_536,
            runs: [
              %GuideRun{start_row: 0, end_row: 10, level: 0},
              %GuideRun{start_row: 10, end_row: 65_536, level: 0xFFFF}
            ]
          }
        ],
        diagnostics:
          {:replace, for(s <- [:error, :warning, :info, :hint], do: %{diagnostic | severity: s})},
        annotations:
          {:replace,
           [
             annotation,
             %{annotation | kind: :inline_pill},
             %{annotation | kind: :gutter_icon, text: ""}
           ]}
    }

    delta = %{
      empty
      | header: %{
          header
          | mode: :delta,
            base_revision: 1,
            revision: 2,
            target_row_revision: 3,
            row_count: 12,
            first_row_id: 5,
            last_row_id: 16
        },
        selection: %ResidentSemantics.Selection{
          type: :line,
          start_row: 2,
          start_col: 0,
          end_row: 4,
          end_col: 0
        },
        row_splices: [
          %ResidentSemantics.RowSplice{start_row: 1, delete_count: 2, insert_count: 4},
          %ResidentSemantics.RowSplice{start_row: 8, delete_count: 1, insert_count: 0}
        ],
        diagnostics:
          {:replace_ranges,
           [
             %DiagnosticReplace{start_row: 1, end_row: 3, diagnostics: [diagnostic]},
             %DiagnosticReplace{start_row: 5, end_row: 6, diagnostics: []}
           ]},
        annotations:
          {:replace_ranges,
           [%AnnotationReplace{start_row: 2, end_row: 3, annotations: [annotation]}]}
    }

    for {label, semantics} <- [
          {"keyframe_empty", empty},
          {"keyframe_every_layer", keyframe},
          {"delta_range_replacements", delta}
        ] do
      Messages.inbound(
        "gui_resident_semantics",
        label,
        WindowEncoder.encode_resident_semantics(semantics),
        semantics_body(semantics)
      )
    end
  end

  defp semantics_body(%ResidentSemantics{header: h} = s) do
    flags =
      bool(s.cursor.eligible) ||| bool(s.cursorline != nil) <<< 1 |||
        bool(s.selection != nil) <<< 2 |||
        case s.diagnostics do
          {:replace, _} -> 0x08
          {:replace_ranges, _} -> 0x40
          :retain -> 0
        end |||
        case s.annotations do
          {:replace, _} -> 0x10
          {:replace_ranges, _} -> 0x20
          :retain -> 0
        end

    cursorline =
      case s.cursorline do
        nil -> []
        c -> [cursorline_row: u32(c.row), cursorline_bg: rgb(c.bg_rgb)]
      end

    selection =
      case s.selection do
        nil ->
          []

        sel ->
          [
            selection_type: u8(if(sel.type == :char, do: 1, else: 2)),
            selection_start_row: u32(sel.start_row),
            selection_start_col: u16(sel.start_col),
            selection_end_row: u32(sel.end_row),
            selection_end_col: u16(sel.end_col)
          ]
      end

    diagnostics =
      case s.diagnostics do
        :retain ->
          []

        {:replace, list} ->
          [diagnostics: list(32, Enum.map(list, &resident_diagnostic/1))]

        {:replace_ranges, replacements} ->
          [
            diagnostic_replacements:
              list(
                16,
                for(
                  r <- replacements,
                  do:
                    record(
                      start_row: u32(r.start_row),
                      end_row: u32(r.end_row),
                      diagnostics: list(32, Enum.map(r.diagnostics, &resident_diagnostic/1))
                    )
                )
              )
          ]
      end

    annotations =
      case s.annotations do
        :retain ->
          []

        {:replace, list} ->
          [annotations: list(32, Enum.map(list, &resident_annotation/1))]

        {:replace_ranges, replacements} ->
          [
            annotation_replacements:
              list(
                16,
                for(
                  r <- replacements,
                  do:
                    record(
                      start_row: u32(r.start_row),
                      end_row: u32(r.end_row),
                      annotations: list(32, Enum.map(r.annotations, &resident_annotation/1))
                    )
                )
              )
          ]
      end

    record(
      [
        version: u8(1),
        mode: u8(if(h.mode == :keyframe, do: 0, else: 1)),
        window_id: u16(h.window_id),
        content_epoch: u32(h.content_epoch),
        base_semantic_revision: u32(h.base_revision),
        result_semantic_revision: u32(h.revision),
        target_row_revision: u32(h.target_row_revision),
        row_count: u32(h.row_count),
        first_row_id: u64(h.first_row_id),
        last_row_id: u64(h.last_row_id),
        flags: u8(flags),
        cursor_row: u32(s.cursor.row),
        cursor_col: u16(s.cursor.col)
      ] ++
        cursorline ++
        selection ++
        [
          tab_width: u8(s.tab_width),
          active_guide_col: u16(s.active_guide_col),
          guide_cols: list(16, Enum.map(s.guide_cols, &u16/1)),
          row_splices:
            list(
              16,
              for(
                r <- s.row_splices,
                do:
                  record(
                    start_row: u32(r.start_row),
                    delete_count: u32(r.delete_count),
                    insert_count: u32(r.insert_count)
                  )
              )
            ),
          guide_replacements:
            list(
              16,
              for r <- s.guide_replacements do
                record(
                  start_row: u32(r.start_row),
                  end_row: u32(r.end_row),
                  runs:
                    list(
                      32,
                      for(
                        run <- r.runs,
                        do:
                          record(
                            start_row: u32(run.start_row),
                            end_row: u32(run.end_row),
                            level: u16(run.level)
                          )
                      )
                    )
                )
              end
            )
        ] ++ diagnostics ++ annotations
    )
  end

  defp resident_diagnostic(d),
    do:
      record(
        start_row: u32(d.start_row),
        start_col: u16(d.start_col),
        end_row: u32(d.end_row),
        end_col: u16(d.end_col),
        severity: u8(severity(d.severity))
      )

  defp resident_annotation(%Annotation{} = a) do
    v = annotation_value(a)
    record(row: u32(v.row), kind: u8(v.kind), fg: rgb(v.fg), bg: rgb(v.bg), text: str16(v.text))
  end
end
