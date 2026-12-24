defmodule Minga.Frontend.Adapter.GUI.OnboardingEncoderTest do
  use ExUnit.Case, async: true

  alias Minga.Frontend.Adapter.GUI.Caches
  alias Minga.Frontend.Adapter.GUI.OnboardingEncoder
  alias Minga.RenderModel.UI.Onboarding
  alias Minga.RenderModel.UI.Onboarding.AppearanceSection
  alias Minga.RenderModel.UI.Onboarding.ConfigPreviewLine
  alias Minga.RenderModel.UI.Onboarding.EditingModelOption
  alias Minga.RenderModel.UI.Onboarding.FontOption
  alias Minga.RenderModel.UI.Onboarding.Header
  alias Minga.RenderModel.UI.Onboarding.KeyHint
  alias Minga.RenderModel.UI.Onboarding.KeysSection
  alias Minga.RenderModel.UI.Onboarding.Nav
  alias Minga.RenderModel.UI.Onboarding.PaletteItem
  alias Minga.RenderModel.UI.Onboarding.PreviewRow
  alias Minga.RenderModel.UI.Onboarding.Step
  alias Minga.RenderModel.UI.Onboarding.ThemeOption
  alias Minga.RenderModel.UI.Onboarding.Token

  @golden_path Path.expand(
                 "../../../../../test/fixtures/protocol_golden/beam_to_frontend.json",
                 __DIR__
               )

  test "hidden onboarding matches the golden fixture byte-for-byte" do
    expected = golden_bytes("gui_onboarding.hidden")
    actual = OnboardingEncoder.encode_command(Onboarding.hidden())
    assert actual == expected
  end

  test "visible onboarding matches the keys_vim_macos golden fixture byte-for-byte" do
    expected = golden_bytes("gui_onboarding.keys_vim_macos")

    model = %Onboarding{
      visible?: true,
      step_index: 0,
      steps: [
        %Step{id: "keys", label: "Keys", subtitle: "Vim · SPC", completed?: false},
        %Step{id: "appearance", label: "Appearance", subtitle: "Up next", completed?: false}
      ],
      header: %Header{
        header_subtitle: "Set up once, edit anytime in ~/.config/minga/config.exs.",
        config_path_display: "~/.config/minga/config.exs",
        save_error: "",
        status_label: "1 of 2"
      },
      keys: %KeysSection{
        editing_model: :vim,
        options: [
          %EditingModelOption{
            id: :vim,
            title: "Vim and Doom leader",
            badge: "Recommended",
            description:
              "Modal editing in buffers, SPC as a discoverable mnemonic leader, and single-letter actions in review and agent lists.",
            selected?: true,
            hints: [
              %KeyHint{key: "SPC", label: "leader", tone: :accent},
              %KeyHint{key: "i", label: "compose", tone: :accent},
              %KeyHint{key: "j/k", label: "navigate", tone: :accent},
              %KeyHint{key: "g.", label: "act menu", tone: :accent}
            ]
          },
          %EditingModelOption{
            id: :cua,
            title: "CUA (standard desktop)",
            badge: "No modes",
            description:
              "Type directly anywhere with native macOS shortcuts. Home focuses the prompt composer immediately on launch.",
            selected?: false,
            hints: [
              %KeyHint{key: "⌘P", label: "files", tone: :none},
              %KeyHint{key: "⇧⌘P", label: "palette", tone: :none},
              %KeyHint{key: "⇧⌘N", label: "new project", tone: :none},
              %KeyHint{key: "⌘↩", label: "keep edit", tone: :none}
            ]
          }
        ],
        preview_title: "Live workflow preview",
        preview_badge: "NORMAL · VIM",
        preview_rows: [
          %PreviewRow{description: "Pause to open which-key with live counts", key: "SPC"},
          %PreviewRow{description: "Focus Home composer or enter Insert in a file", key: "i"},
          %PreviewRow{description: "Create a new project with git init", key: "SPC p n"},
          %PreviewRow{description: "Open Minga review beside your code", key: "SPC a r"}
        ],
        palette_title: "Docked which-key (SPC)",
        palette_crumb: "a agent ›",
        palette_items: [
          %PaletteItem{label: "Agent ›", key: "a", muted?: true},
          %PaletteItem{label: "Project ›", key: "p", muted?: true},
          %PaletteItem{label: "New project", key: "p n", muted?: false},
          %PaletteItem{label: "Review", key: "a r", muted?: false}
        ]
      },
      appearance: %AppearanceSection{
        theme: "catppuccin_frappe",
        theme_options: [
          %ThemeOption{
            id: "catppuccin_frappe",
            label: "Catppuccin Frappé",
            description: "Balanced low-glare dark (default)",
            selected?: true
          },
          %ThemeOption{
            id: "catppuccin_latte",
            label: "Catppuccin Latte",
            description: "Warm daylight theme tuned for light contrast",
            selected?: false
          },
          %ThemeOption{
            id: "astrodark",
            label: "AstroDark",
            description: "High-contrast deep charcoal canvas",
            selected?: false
          }
        ],
        font_family: "JetBrains Mono",
        font_options: [
          %FontOption{name: "JetBrains Mono", bundled?: true, installed?: true, selected?: true},
          %FontOption{name: "SF Mono", bundled?: false, installed?: true, selected?: false},
          %FontOption{
            name: "DejaVu Sans Mono",
            bundled?: false,
            installed?: false,
            selected?: false
          }
        ],
        custom_font_selected?: false,
        custom_font_text: "",
        custom_font_focused?: false,
        custom_font_status: :empty,
        custom_font_status_text: "",
        font_size: 14,
        font_ligatures?: true,
        font_zoom_hint: "⌘+ and ⌘- zoom live anytime",
        ligature_sample: "|> -> != <= >= =>",
        sample_lines: []
      },
      config_preview_lines: [
        %ConfigPreviewLine{
          line_number: 1,
          is_active_step?: false,
          twist_kind: :none,
          tokens: [
            %Token{text: "use", tone: :syntax_keyword},
            %Token{text: " Minga.Config", tone: :syntax_module}
          ]
        },
        %ConfigPreviewLine{
          line_number: 2,
          is_active_step?: true,
          twist_kind: :single,
          tokens: [
            %Token{text: "set", tone: :syntax_keyword},
            %Token{text: " :theme", tone: :syntax_constant},
            %Token{text: ", ", tone: :syntax_punctuation},
            %Token{text: ":catppuccin_frappe", tone: :syntax_constant}
          ]
        }
      ],
      nav: %Nav{
        can_back?: false,
        can_next?: true,
        next_label: "Next: Appearance",
        next_key: "↩",
        back_label: "",
        back_key: "",
        skip_label: "Skip with defaults",
        skip_key: "esc",
        footer_move_key: "j/k",
        footer_move_label: "move",
        footer_next_key: "↩",
        footer_next_label: "next"
      }
    }

    assert OnboardingEncoder.encode_command(model) == expected
  end

  test "encode/2 deduplicates unchanged onboarding models via Caches" do
    caches = Caches.new()
    model = Onboarding.hidden()

    assert {bytes, caches} = OnboardingEncoder.encode(model, caches)
    assert is_binary(bytes)
    assert {nil, ^caches} = OnboardingEncoder.encode(model, caches)
  end

  defp golden_bytes(name) do
    @golden_path
    |> File.read!()
    |> JSON.decode!()
    |> Enum.find(&(&1["name"] == name))
    |> Map.fetch!("payload")
    |> Base.decode64!()
  end
end
