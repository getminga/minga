defmodule Minga.Test.ProtocolGolden.Messages.Popups do
  @moduledoc """
  Message golden fixtures for the panels the BEAM sends as `opcode + visible + payload` (#5508): which-key, the minibuffer, the hover popup, signature help and the float popup.

  `docs/protocol_schema.toml` declares each of these with `framing = "custom"` and only the `visible` byte, so a generated decoder reads the hidden form and stops two bytes into the visible one. Each opcode has its hidden form, a typical visible form, and the edge shapes #5429 used: empty lists, the largest counts where they are cheap, multi-byte and invalid UTF-8 text, and every variant of a tagged union. The field names follow `docs/GUI_PROTOCOL.md`, which describes the whole payload.
  """

  import Minga.Test.ProtocolGolden.Wire

  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Frontend.Adapter.GUI.MinibufferEncoder
  alias Minga.Frontend.Adapter.GUI.WhichKeyEncoder
  alias Minga.Frontend.Adapter.GUI.WhichKeyPanelEncoder
  alias Minga.RenderModel.UI.Minibuffer
  alias Minga.RenderModel.UI.Minibuffer.Candidate
  alias Minga.RenderModel.UI.WhichKey
  alias Minga.Test.ProtocolGolden.Messages

  @invalid_utf8 <<"bad ", 0xFF, 0xFE, " text ", 0xC0>>

  @spec fixtures() :: [Messages.fixture()]
  def fixtures do
    which_key_fixtures() ++
      which_key_panel_fixtures() ++
      minibuffer_fixtures()
  end

  @spec encoded({binary() | nil, Caches.t()}) :: binary()
  defp encoded({bytes, _caches}) when is_binary(bytes), do: bytes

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
end
