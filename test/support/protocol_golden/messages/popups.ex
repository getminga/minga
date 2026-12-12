defmodule Minga.Test.ProtocolGolden.Messages.Popups do
  @moduledoc """
  Message golden fixtures for the panels the BEAM sends as `opcode + visible + payload` (#5508): which-key, the minibuffer, the hover popup, signature help and the float popup.

  `docs/protocol_schema.toml` declares each of these with `framing = "custom"` and only the `visible` byte, so a generated decoder reads the hidden form and stops two bytes into the visible one. Each opcode has its hidden form, a typical visible form, and the edge shapes #5429 used: empty lists, the largest counts where they are cheap, multi-byte and invalid UTF-8 text, and every variant of a tagged union. The field names follow `docs/GUI_PROTOCOL.md`, which describes the whole payload.
  """

  import Minga.Test.ProtocolGolden.Wire

  alias Minga.Core.Face
  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Frontend.Adapter.GUI.FloatPopupEncoder
  alias Minga.Frontend.Adapter.GUI.HoverPopupEncoder
  alias Minga.Frontend.Adapter.GUI.MinibufferEncoder
  alias Minga.Frontend.Adapter.GUI.SignatureHelpEncoder
  alias Minga.Frontend.Adapter.GUI.WhichKeyEncoder
  alias Minga.Frontend.Adapter.GUI.WhichKeyPanelEncoder
  alias Minga.RenderModel.UI.FloatPopup
  alias Minga.RenderModel.UI.HoverPopup
  alias Minga.RenderModel.UI.HoverPopup.Line
  alias Minga.RenderModel.UI.HoverPopup.Segment
  alias Minga.RenderModel.UI.Minibuffer
  alias Minga.RenderModel.UI.Minibuffer.Candidate
  alias Minga.RenderModel.UI.SignatureHelp
  alias Minga.RenderModel.UI.SignatureHelp.Parameter
  alias Minga.RenderModel.UI.SignatureHelp.Signature
  alias Minga.RenderModel.UI.WhichKey
  alias Minga.Test.ProtocolGolden.Messages

  @invalid_utf8 <<"bad ", 0xFF, 0xFE, " text ", 0xC0>>

  @spec fixtures() :: [Messages.fixture()]
  def fixtures do
    which_key_fixtures() ++
      which_key_panel_fixtures() ++
      minibuffer_fixtures() ++
      hover_popup_fixtures() ++
      signature_help_fixtures() ++
      float_popup_fixtures()
  end

  @spec encoded({binary() | nil, Caches.t()}) :: binary()
  defp encoded({bytes, _caches}) when is_binary(bytes), do: bytes

  @spec bool(boolean()) :: 0 | 1
  defp bool(true), do: 1
  defp bool(false), do: 0

  # ── gui_which_key ─────────────────────────────────────────────────────────

  @tones %{muted: 0, needs_you: 1, error: 2}

  defp which_key_fixtures do
    entry = fn kind, key, label, section, count ->
      %{
        key: key,
        codepoint: key |> String.to_charlist() |> hd(),
        modifiers: 0,
        label: label,
        kind: kind,
        section: section,
        count: count,
        platform_key: "",
        icon: ""
      }
    end

    typical = %WhichKey{
      visible: true,
      path: "SPC a",
      breadcrumb: [
        %{key: "SPC", label: "", path: "SPC"},
        %{key: "a", label: "Minga", path: "SPC a"}
      ],
      count: %{text: "· 1 needs you", tone: :needs_you},
      hints: [%{key: "⌫", label: "back"}, %{key: "esc", label: "close"}],
      entries: [
        entry.(:group, "s", "Session ›", "Agents", %{text: "· 3", tone: :muted}),
        %{
          entry.(:command, "n", "New agent", "Agents", %{text: "", tone: :muted})
          | modifiers: 0x02,
            platform_key: "⌘N"
        },
        entry.(:command, "f", "Failed runs", "", %{text: "· 2 failed", tone: :error})
      ]
    }

    cases = [
      {"hidden", %WhichKey{visible: false}},
      {"typical", typical},
      {"empty_lists", %WhichKey{visible: true, path: ""}},
      {"multibyte_and_invalid_utf8",
       %WhichKey{
         visible: true,
         path: "SPC λ",
         breadcrumb: [%{key: "λ", label: "Café ›", path: @invalid_utf8}],
         count: %{text: @invalid_utf8, tone: :error},
         hints: [%{key: "⌫", label: @invalid_utf8}],
         entries: [
           %{
             entry.(:group, "é", "Ünïcödé ›", "Sëction", %{text: "", tone: :muted})
             | codepoint: 0xE9,
               platform_key: "⌘é"
           },
           entry.(:command, "x", @invalid_utf8, @invalid_utf8, %{text: "", tone: :needs_you})
         ]
       }},
      {"max_counts",
       %WhichKey{
         visible: true,
         path: "SPC",
         breadcrumb: for(i <- 1..255, do: %{key: "k", label: "L#{i}", path: "p#{i}"}),
         hints: for(i <- 1..255, do: %{key: "h", label: "H#{i}"}),
         entries:
           for(
             i <- 1..300,
             do: %{
               entry.(:command, "e", "E#{i}", "S", %{text: "", tone: :muted})
               | codepoint: 0x10FFFF,
                 modifiers: 0xFF
             }
           )
       }}
    ]

    for {label, model} <- cases do
      Messages.inbound(
        "gui_which_key",
        label,
        encoded(WhichKeyEncoder.encode(model, Caches.new())),
        which_key_body(model)
      )
    end
  end

  defp which_key_body(%WhichKey{visible: false}), do: record(visible: u8(0))

  defp which_key_body(%WhichKey{} = m) do
    record(
      visible: u8(1),
      path: str16(m.path),
      crumbs:
        list(
          8,
          for(
            c <- m.breadcrumb,
            do: record(key: str8(c.key), label: str16(c.label), path: str16(c.path))
          )
        ),
      count: str16(m.count.text),
      count_tone: u8(Map.fetch!(@tones, m.count.tone)),
      hints: list(8, for(h <- m.hints, do: record(key: str8(h.key), label: str16(h.label)))),
      entries:
        list(
          16,
          for e <- m.entries do
            record(
              kind: u8(if(e.kind == :group, do: 1, else: 0)),
              key: str8(e.key),
              codepoint: u32(e.codepoint),
              modifiers: u8(e.modifiers),
              label: str16(e.label),
              section: str16(e.section),
              count: str16(e.count.text),
              count_tone: u8(Map.fetch!(@tones, e.count.tone)),
              platform_key: str8(e.platform_key)
            )
          end
        )
    )
  end

  # ── gui_which_key_panel ───────────────────────────────────────────────────

  defp which_key_panel_fixtures do
    alias Minga.Test.ProtocolGolden.Schema

    typical = %WhichKey{
      visible: true,
      path: "SPC a",
      breadcrumb: [
        %{key: "SPC", label: "", path: "SPC"},
        %{key: "a", label: "Minga", path: "SPC a"}
      ],
      count: %{text: "· 1 needs you", tone: :needs_you},
      hints: [%{key: "⌫", label: "back"}, %{key: "esc", label: "close"}],
      entries: [
        %{
          key: "s",
          codepoint: ?s,
          modifiers: 0,
          label: "Session ›",
          kind: :group,
          section: "Agents",
          count: %{text: "· 3", tone: :muted},
          platform_key: "",
          icon: "agent"
        },
        %{
          key: "n",
          codepoint: ?n,
          modifiers: 0x02,
          label: "New agent",
          kind: :command,
          section: "Agents",
          count: %{text: "", tone: :muted},
          platform_key: "⌘N",
          icon: "spark"
        },
        %{
          key: "f",
          codepoint: ?f,
          modifiers: 0,
          label: "Failed runs",
          kind: :command,
          section: "",
          count: %{text: "· 2 failed", tone: :error},
          platform_key: "",
          icon: ""
        }
      ]
    }

    {hidden, _caches} = WhichKeyPanelEncoder.encode(%WhichKey{visible: false}, Caches.new())
    {shown, _caches} = WhichKeyPanelEncoder.encode(typical, Caches.new())

    [
      Messages.inbound(
        "gui_which_key_panel",
        "hidden",
        hidden,
        Schema.command_fields("gui_which_key_panel", %{visible: 0})
      ),
      Messages.inbound(
        "gui_which_key_panel",
        "typical",
        shown,
        Schema.command_fields("gui_which_key_panel", %{
          visible: 1,
          path: typical.path,
          crumbs:
            for(
              c <- typical.breadcrumb,
              do: %{key: c.key, label: c.label, path: c.path}
            ),
          count: typical.count.text,
          count_tone: Map.fetch!(@tones, typical.count.tone),
          hints: for(h <- typical.hints, do: %{key: h.key, label: h.label}),
          entries:
            for e <- typical.entries do
              %{
                kind: if(e.kind == :group, do: 1, else: 0),
                key: e.key,
                codepoint: e.codepoint,
                modifiers: e.modifiers,
                label: e.label,
                section: e.section,
                count: e.count.text,
                count_tone: Map.fetch!(@tones, e.count.tone),
                platform_key: e.platform_key,
                icon: e.icon
              }
            end
        })
      )
    ]
  end

  # ── gui_minibuffer ────────────────────────────────────────────────────────

  @minibuffer_modes [
    command: 0,
    search_forward: 1,
    search_backward: 2,
    search_prompt: 3,
    eval: 4,
    substitute_confirm: 5,
    extension_confirm: 6,
    describe_key: 7,
    delete_confirm: 8,
    text_prompt: 10,
    review_confirm: 11
  ]

  defp minibuffer_fixtures do
    typical = %Minibuffer{
      visible?: true,
      generation: 7,
      mode: :command,
      cursor_pos: 2,
      prompt: ":",
      input: "wr",
      context: "",
      selected_index: 1,
      total_candidates: 12,
      candidates: [
        %Candidate{
          id: "write",
          label: "write",
          description: "Save the buffer",
          annotation: "SPC f s",
          match_score: 200,
          match_positions: [0, 1]
        },
        %Candidate{id: "write_all", label: "write_all", match_score: 120, match_positions: []}
      ]
    }

    modes =
      for {mode, _value} <- @minibuffer_modes do
        {"mode_#{mode}",
         %Minibuffer{
           visible?: true,
           mode: mode,
           cursor_pos: if(mode in [:command, :search_forward, :text_prompt], do: 0, else: nil),
           prompt: "p"
         }}
      end

    cases =
      [
        {"hidden", %Minibuffer{visible?: false}},
        {"typical", typical},
        {"empty_lists", %Minibuffer{visible?: true, prompt: ":", cursor_pos: 0}},
        {"no_cursor",
         %Minibuffer{
           visible?: true,
           mode: :substitute_confirm,
           cursor_pos: nil,
           prompt: "replace with foo?",
           context: "y/n/a/q (2 of 15)"
         }},
        {"multibyte_and_invalid_utf8",
         %Minibuffer{
           visible?: true,
           generation: 0xFFFF_FFFF,
           mode: :text_prompt,
           cursor_pos: 0xFFFE,
           prompt: "Café λ: ",
           input: @invalid_utf8,
           context: "naïve",
           candidates: [
             %Candidate{
               id: @invalid_utf8,
               label: "λ → café",
               description: @invalid_utf8,
               annotation: "ü",
               match_score: 255,
               match_positions: [0, 0xFFFF]
             }
           ],
           total_candidates: 1
         }},
        {"max_counts",
         %Minibuffer{
           visible?: true,
           prompt: ":",
           cursor_pos: 0,
           selected_index: 0xFFFF,
           total_candidates: 0xFFFF,
           candidates: [
             %Candidate{
               id: "many",
               label: String.duplicate("m", 255),
               match_score: 1,
               match_positions: Enum.to_list(0..254)
             }
             | for(i <- 1..299, do: %Candidate{id: "c#{i}", label: "c#{i}"})
           ]
         }}
      ] ++ modes

    for {label, model} <- cases do
      Messages.inbound(
        "gui_minibuffer",
        label,
        MinibufferEncoder.encode_command(model),
        minibuffer_body(model)
      )
    end
  end

  defp minibuffer_body(%Minibuffer{visible?: false}), do: record(visible: u8(0))

  defp minibuffer_body(%Minibuffer{} = m) do
    # The candidate count comes before total_candidates, and the candidates after it, so the count is framing here.
    record([
      {:visible, u8(1)},
      {:mode, u8(Keyword.fetch!(@minibuffer_modes, m.mode))},
      {:cursor_pos, u16(m.cursor_pos || 0xFFFF)},
      {:prompt, str8(m.prompt)},
      {:input, str16(m.input)},
      {:context, str16(m.context)},
      {:selected_index, u16(m.selected_index)},
      {nil, u16(length(m.candidates))},
      {:total_candidates, u16(m.total_candidates)},
      {:candidates,
       list(
         nil,
         for c <- m.candidates do
           record(
             match_score: u8(c.match_score),
             label: str16(c.label),
             description: str16(c.description),
             annotation: str16(c.annotation),
             match_positions: list(8, Enum.map(c.match_positions, &u16/1))
           )
         end
       )},
      {:generation, u32(m.generation)},
      {:candidate_ids, list(nil, for(c <- m.candidates, do: str16(c.id)))}
    ])
  end

  # ── gui_hover_popup ───────────────────────────────────────────────────────

  @line_types [
    text: 0,
    code: 1,
    code_header: 2,
    header: 3,
    blockquote: 4,
    list_item: 5,
    rule: 6,
    empty: 7
  ]

  @segment_styles [
    plain: 0,
    bold: 1,
    italic: 2,
    bold_italic: 3,
    code: 4,
    code_block: 5,
    code_content: 6,
    header1: 7,
    header2: 8,
    header3: 9,
    blockquote: 10,
    list_bullet: 11,
    rule: 12
  ]

  defp hover_popup_fixtures do
    every_line_type =
      for {type, _value} <- @line_types do
        line_type = if type == :code_header, do: {:code_header, "elixir"}, else: type
        %Line{line_type: line_type, segments: [%Segment{text: "#{type}", style: :plain}]}
      end

    plain_styles =
      for {style, _value} <- @segment_styles do
        style = if style == :code_content, do: {:code_content, "elixir"}, else: style
        %Segment{text: "s", style: style}
      end

    every_segment_style =
      plain_styles ++
        [
          %Segment{
            text: "def",
            style: {:syntax, %Face{name: "keyword", fg: 0xC678DD, bold: true, underline: true}}
          },
          %Segment{text: "plain", style: {:syntax, %Face{name: "default", italic: true}}},
          %Segment{text: "docs", style: {:link, 7, false}},
          %Segment{text: "selected", style: {:link, 65_532, true}}
        ]

    typical = %HoverPopup{
      visible?: true,
      anchor_row: 12,
      anchor_col: 30,
      focused?: false,
      scroll_offset: 0,
      content_lines: [
        %Line{
          line_type: {:code_header, "elixir"},
          segments: [%Segment{text: "elixir", style: :code_block}]
        },
        %Line{
          line_type: :code,
          segments: [%Segment{text: "def run(arg)", style: {:code_content, "elixir"}}]
        },
        %Line{line_type: :empty, segments: []},
        %Line{
          line_type: :text,
          segments: [
            %Segment{text: "Runs ", style: :plain},
            %Segment{text: "the task", style: :bold}
          ]
        }
      ]
    }

    cases = [
      {"hidden", %HoverPopup{visible?: false}},
      {"typical", typical},
      {"empty_lists", %HoverPopup{visible?: true}},
      {"every_line_type", %{typical | content_lines: every_line_type}},
      {"every_segment_style",
       %{
         typical
         | focused?: true,
           scroll_offset: 3,
           content_lines: [%Line{line_type: :text, segments: every_segment_style}]
       }},
      {"multibyte_and_invalid_utf8",
       %{
         typical
         | content_lines: [
             %Line{
               line_type: :text,
               segments: [
                 %Segment{text: "Café λ → ü", style: :italic},
                 %Segment{text: @invalid_utf8, style: :plain},
                 %Segment{text: @invalid_utf8, style: {:link, 2, false}}
               ]
             }
           ]
       }},
      {"max_counts",
       %HoverPopup{
         visible?: true,
         anchor_row: 0xFFFF,
         anchor_col: 0xFFFF,
         scroll_offset: 0xFFFF,
         content_lines: [
           %Line{
             line_type: :text,
             segments: for(_ <- 1..300, do: %Segment{text: "w", style: :plain})
           }
           | for(i <- 1..299, do: %Line{line_type: :text, segments: [%Segment{text: "#{i}"}]})
         ]
       }}
    ]

    for {label, model} <- cases do
      Messages.inbound("gui_hover_popup", label, hover_popup_bytes(model), hover_body(model))
    end
  end

  # A visible hover popup is followed in the same encode by its gui_hover_action command; the fixture is the popup alone. With no offer, that command is the 4 bytes `0x96, 0, 1, 0`.
  defp hover_popup_bytes(%HoverPopup{visible?: false} = model),
    do: HoverPopupEncoder.encode_command(model)

  defp hover_popup_bytes(%HoverPopup{} = model) do
    full = HoverPopupEncoder.encode_command(model)
    size = byte_size(full) - 4
    <<popup::binary-size(^size), 0x96, 1::16, 0>> = full
    popup
  end

  defp hover_body(%HoverPopup{visible?: false}), do: record(visible: u8(0))

  defp hover_body(%HoverPopup{} = m) do
    record(
      visible: u8(1),
      anchor_row: u16(m.anchor_row),
      anchor_col: u16(m.anchor_col),
      focused: u8(bool(m.focused?)),
      scroll_offset: u16(m.scroll_offset),
      lines:
        list(
          16,
          for line <- m.content_lines do
            record(
              line_type: u8(line_type(line.line_type)),
              segments: list(16, Enum.map(line.segments, &segment/1))
            )
          end
        )
    )
  end

  defp line_type({:code_header, _language}), do: 2
  defp line_type(type), do: Keyword.fetch!(@line_types, type)

  # Three segment shapes: a plain style and text, a syntax run (style 13) with its colour and flags, and a link (style 14, or 15 when selected) with its action id.
  defp segment(%Segment{text: text, style: {:syntax, %Face{} = face}}) do
    flags =
      bool(face.bold == true) + 2 * bool(face.italic == true) + 4 * bool(face.underline == true)

    record(style: u8(13), fg: rgb(face.fg || 0xBBC2CF), flags: u8(flags), text: str16(text))
  end

  defp segment(%Segment{text: text, style: {:link, id, selected?}}),
    do: record(style: u8(14 + bool(selected?)), link_id: u16(id), text: str16(text))

  defp segment(%Segment{text: text, style: {:code_content, _language}}),
    do: record(style: u8(6), text: str16(text))

  defp segment(%Segment{text: text, style: style}),
    do: record(style: u8(Keyword.fetch!(@segment_styles, style)), text: str16(text))

  # ── gui_signature_help ────────────────────────────────────────────────────

  defp signature_help_fixtures do
    typical = %SignatureHelp{
      visible?: true,
      anchor_row: 8,
      anchor_col: 14,
      active_signature: 0,
      active_parameter: 1,
      signatures: [
        %Signature{
          label: "put(map, key, value)",
          documentation: "Puts the given value under key.",
          parameters: [
            %Parameter{label: "map", documentation: ""},
            %Parameter{label: "key", documentation: "The key."},
            %Parameter{label: "value", documentation: ""}
          ]
        },
        %Signature{label: "put(keyword, key, value)", documentation: "", parameters: []}
      ]
    }

    cases = [
      {"hidden", %SignatureHelp{visible?: false}},
      {"typical", typical},
      {"empty_lists", %SignatureHelp{visible?: true}},
      {"multibyte_and_invalid_utf8",
       %{
         typical
         | signatures: [
             %Signature{
               label: "café(λ, ü)",
               documentation: @invalid_utf8,
               parameters: [
                 %Parameter{label: "λ", documentation: "naïve"},
                 %Parameter{label: @invalid_utf8, documentation: @invalid_utf8}
               ]
             }
           ]
       }},
      {"max_counts",
       %SignatureHelp{
         visible?: true,
         anchor_row: 0xFFFF,
         anchor_col: 0xFFFF,
         active_signature: 254,
         active_parameter: 254,
         signatures: [
           %Signature{
             label: "many",
             parameters: for(i <- 1..255, do: %Parameter{label: "p#{i}"})
           }
           | for(i <- 1..254, do: %Signature{label: "s#{i}"})
         ]
       }}
    ]

    for {label, model} <- cases do
      Messages.inbound(
        "gui_signature_help",
        label,
        SignatureHelpEncoder.encode_command(model),
        signature_body(model)
      )
    end
  end

  defp signature_body(%SignatureHelp{visible?: false}), do: record(visible: u8(0))

  defp signature_body(%SignatureHelp{} = m) do
    record(
      visible: u8(1),
      anchor_row: u16(m.anchor_row),
      anchor_col: u16(m.anchor_col),
      active_signature: u8(m.active_signature),
      active_parameter: u8(m.active_parameter),
      signatures:
        list(
          8,
          for s <- m.signatures do
            record(
              label: str16(s.label),
              documentation: str16(s.documentation),
              parameters:
                list(
                  8,
                  for(
                    p <- s.parameters,
                    do: record(label: str16(p.label), documentation: str16(p.documentation))
                  )
                )
            )
          end
        )
    )
  end

  # ── gui_float_popup ───────────────────────────────────────────────────────

  defp float_popup_fixtures do
    cases = [
      {"hidden", %FloatPopup{visible?: false}},
      {"typical",
       %FloatPopup{
         visible?: true,
         title: "*Help*",
         width: 80,
         height: 24,
         lines: ["Minga help", "", "  SPC f f  find file"]
       }},
      {"empty_lists", %FloatPopup{visible?: true}},
      {"multibyte_and_invalid_utf8",
       %FloatPopup{
         visible?: true,
         title: "Café λ",
         width: 40,
         height: 10,
         lines: ["naïve → ü", @invalid_utf8]
       }},
      {"max_counts",
       %FloatPopup{
         visible?: true,
         title: @invalid_utf8,
         width: 0xFFFF,
         height: 0xFFFF,
         lines: for(i <- 1..300, do: "line #{i}")
       }}
    ]

    for {label, model} <- cases do
      Messages.inbound(
        "gui_float_popup",
        label,
        FloatPopupEncoder.encode_command(model),
        float_body(model)
      )
    end
  end

  defp float_body(%FloatPopup{visible?: false}), do: record(visible: u8(0))

  defp float_body(%FloatPopup{} = m) do
    record(
      visible: u8(1),
      width: u16(m.width),
      height: u16(m.height),
      title: str16(m.title),
      lines: list(16, Enum.map(m.lines, &str16/1))
    )
  end
end
