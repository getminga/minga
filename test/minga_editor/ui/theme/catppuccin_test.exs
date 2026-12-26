defmodule MingaEditor.UI.Theme.CatppuccinTest do
  use ExUnit.Case, async: true

  alias MingaEditor.UI.Theme

  @official_palettes %{
    catppuccin_latte: %{
      source: "lib/minga_editor/ui/theme/catppuccin_latte.ex",
      values: %{
        rosewater: 0xDC8A78,
        flamingo: 0xDD7878,
        pink: 0xEA76CB,
        mauve: 0x8839EF,
        red: 0xD20F39,
        maroon: 0xE64553,
        peach: 0xFE640B,
        yellow: 0xDF8E1D,
        green: 0x40A02B,
        teal: 0x179299,
        sky: 0x04A5E5,
        sapphire: 0x209FB5,
        blue: 0x1E66F5,
        lavender: 0x7287FD,
        text: 0x4C4F69,
        subtext1: 0x5C5F77,
        subtext0: 0x6C6F85,
        overlay2: 0x7C7F93,
        overlay1: 0x8C8FA1,
        overlay0: 0x9CA0B0,
        surface2: 0xACB0BE,
        surface1: 0xBCC0CC,
        surface0: 0xCCD0DA,
        base: 0xEFF1F5,
        mantle: 0xE6E9EF,
        crust: 0xDCE0E8
      }
    },
    catppuccin_frappe: %{
      source: "lib/minga_editor/ui/theme/catppuccin_frappe.ex",
      values: %{
        rosewater: 0xF2D5CF,
        flamingo: 0xEEBEBE,
        pink: 0xF4B8E4,
        mauve: 0xCA9EE6,
        red: 0xE78284,
        maroon: 0xEA999C,
        peach: 0xEF9F76,
        yellow: 0xE5C890,
        green: 0xA6D189,
        teal: 0x81C8BE,
        sky: 0x99D1DB,
        sapphire: 0x85C1DC,
        blue: 0x8CAAEE,
        lavender: 0xBABBF1,
        text: 0xC6D0F5,
        subtext1: 0xB5BFE2,
        subtext0: 0xA5ADCE,
        overlay2: 0x949CBB,
        overlay1: 0x838BA7,
        overlay0: 0x737994,
        surface2: 0x626880,
        surface1: 0x51576D,
        surface0: 0x414559,
        base: 0x303446,
        mantle: 0x292C3C,
        crust: 0x232634
      }
    }
  }

  describe "official palette values" do
    for {theme_name, %{source: source, values: values}} <- @official_palettes do
      test "#{theme_name} palette constants match Catppuccin palette JSON" do
        assert source_palette(unquote(source)) == unquote(Macro.escape(values))
      end
    end
  end

  describe "style guide semantics" do
    for {theme_name, %{values: values}} <- @official_palettes do
      test "#{theme_name} maps syntax and UI colors through Catppuccin semantics" do
        theme = Theme.get!(unquote(theme_name))
        p = unquote(Macro.escape(values))

        assert theme.editor.bg == p.base
        assert theme.editor.fg == p.text
        assert theme.editor.selection_bg == p.surface2

        # The file tree sits on mantle, one step darker than the editor, never on the raised surface0.
        assert theme.tree.bg == p.mantle
        assert theme.tree.header_bg == p.mantle
        assert theme.tree.separator_fg == p.surface1
        assert theme.tree.cursor_bg == p.surface0
        # Line numbers move up the ramp to reach the 4.5:1 text target (docs/design/themes.md).
        assert theme.gutter.fg ==
                 if(unquote(theme_name) == :catppuccin_latte, do: p.subtext1, else: p.overlay2)

        if unquote(theme_name) != :catppuccin_latte do
          assert theme.gutter.current_fg == p.lavender
        end

        assert theme.gutter.info_fg == p.teal
        assert theme.search.highlight_bg == p.teal
        assert theme.search.current_bg == p.red
        assert theme.popup.sel_bg == p.surface2

        assert theme.popup.title_fg ==
                 if(unquote(theme_name) == :catppuccin_latte, do: 0x1650C0, else: p.blue)

        assert theme.agent.link_fg == p.blue
        assert theme.syntax["markup.link"] == [fg: p.blue]
        assert theme.syntax["function.builtin"] == [fg: p.red]
        assert theme.syntax["comment"] == [fg: p.overlay2, italic: true]
        assert theme.syntax["string.regex"] == [fg: p.pink]
        assert theme.syntax["string.escape"] == [fg: p.pink]
        assert theme.syntax["string.special.symbol"] == [fg: p.red]
        assert theme.syntax["character"] == [fg: p.red]
        assert theme.syntax["variable.parameter"] == [fg: p.maroon]
        assert theme.syntax["property"] == [fg: p.blue]
        assert theme.syntax["attribute"] == [fg: p.yellow]
      end
    end
  end

  defp source_palette(path) do
    path
    |> File.read!()
    |> then(&Regex.scan(~r/(\w+): 0x([0-9A-F]{6})/, &1))
    |> Map.new(fn [_match, key, value] ->
      {String.to_existing_atom(key), String.to_integer(value, 16)}
    end)
  end
end
