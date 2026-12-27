defmodule MingaEditor.UI.Picker.ThemeSourceTest do
  use ExUnit.Case, async: true

  alias MingaEditor.State, as: EditorState
  alias MingaEditor.Shell.Traditional.ModalWorkflow
  alias MingaEditor.State.ModalOverlay.Picker, as: PickerPayload
  alias MingaEditor.State.Picker, as: PickerState
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.ThemeSource
  alias MingaEditor.UI.Theme
  alias MingaEditor.Window

  import MingaEditor.RenderPipeline.TestHelpers

  describe "title/0 and presentation callbacks" do
    test "returns Theme with aligned metadata" do
      assert ThemeSource.title() == "Theme"
      assert ThemeSource.row_layout() == :aligned_rail
      assert ThemeSource.label_style() == :proportional
      assert ThemeSource.placeholder() == "Filter themes…"
      assert ThemeSource.confirm_word() == "apply"
    end
  end

  describe "preview?/0" do
    test "returns true for live preview" do
      assert ThemeSource.preview?() == true
    end
  end

  describe "candidates/1" do
    test "returns all bundled themes including fallback" do
      items = ThemeSource.candidates(%{})
      assert Enum.count(items) >= 4
    end

    test "items are grouped Dark then Light and sorted alphabetically within each group" do
      items = ThemeSource.candidates(%{})
      groups = items |> Enum.map(& &1.group) |> Enum.dedup()
      assert groups == ["Dark", "Light"]

      for group <- groups do
        names = items |> Enum.filter(&(&1.group == group)) |> Enum.map(& &1.id)
        assert names == Enum.sort(names)
      end
    end

    test "each item has a human-readable label and family rail" do
      items = ThemeSource.candidates(%{})
      frappe = Enum.find(items, fn %Item{id: n} -> n == :catppuccin_frappe end)
      assert frappe.label == "󰏘 Catppuccin Frappe"
      assert frappe.group == "Dark"
      assert frappe.description == "Catppuccin"

      latte = Enum.find(items, fn %Item{id: n} -> n == :catppuccin_latte end)
      assert latte.group == "Light"
      assert latte.description == "Catppuccin"
    end

    test "marks the active theme with active flag and current status chip" do
      ctx =
        MingaEditor.UI.Picker.Context.from_editor_state(
          base_state()
          |> EditorState.apply_theme(Theme.get!(:catppuccin_frappe))
        )

      items = ThemeSource.candidates(ctx)
      frappe = Enum.find(items, &(&1.id == :catppuccin_frappe))
      astro = Enum.find(items, &(&1.id == :astrodark))

      assert frappe.active == true
      assert frappe.status == MingaEditor.UI.Picker.Item.Status.new(:neutral, "current")
      assert astro.active == false
      assert astro.status == nil
    end

    test "filtering with light matches light themes via search_text" do
      filtered =
        ThemeSource.candidates(%{})
        |> MingaEditor.UI.Picker.new(title: ThemeSource.title())
        |> MingaEditor.UI.Picker.filter("light")

      assert Enum.any?(filtered.filtered, &(&1.id == :catppuccin_latte))
      refute Enum.any?(filtered.filtered, &(&1.id == :catppuccin_frappe))
    end
  end

  describe "on_select/2" do
    test "changes state.theme to the selected theme" do
      state = base_state() |> EditorState.apply_theme(Theme.get!(:catppuccin_frappe))

      new_state =
        ThemeSource.on_select(
          %Item{id: :astrodark, label: "Astrodark", description: "Dark, AstroNvim"},
          state
        )

      assert new_state.appearance.theme.name == :astrodark
    end

    test "does not write renderer state into editor windows" do
      state = base_state()

      before =
        Map.new(state.workspace.windows.map, fn {id, window} -> {id, window.render_cache} end)

      new_state =
        ThemeSource.on_select(
          %Item{id: :astrodark, label: "Astrodark", description: "Dark, AstroNvim"},
          state
        )

      assert Map.new(new_state.workspace.windows.map, fn {id, window} ->
               {id, window.render_cache}
             end) == before
    end
  end

  describe "on_cancel/1" do
    test "restores the original theme from picker state" do
      original = Theme.get!(:catppuccin_frappe)

      state =
        base_state()
        |> EditorState.apply_theme(Theme.get!(:astrodark))
        |> ModalWorkflow.open({:picker, PickerPayload.new(%PickerState{restore_theme: original})})

      restored = ThemeSource.on_cancel(state)
      assert restored.appearance.theme.name == :catppuccin_frappe
    end

    test "cancel restore marks editor window retained state reset-pending" do
      original = Theme.get!(:catppuccin_frappe)

      state = base_state() |> EditorState.apply_theme(Theme.get!(:astrodark))

      state =
        ModalWorkflow.open(
          state,
          {:picker, PickerPayload.new(%PickerState{restore_theme: original})}
        )

      restored = ThemeSource.on_cancel(state)

      assert restored.appearance.theme.name == :catppuccin_frappe

      assert Enum.all?(Map.values(restored.workspace.windows.map), fn %Window{} = window ->
               match?(%MingaEditor.Window.RenderCache{}, window.render_cache)
             end)
    end

    test "returns state unchanged when no restore_theme" do
      state = base_state() |> EditorState.apply_theme(Theme.get!(:astrodark))

      assert ThemeSource.on_cancel(state) == state
    end
  end
end
