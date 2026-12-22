defmodule MingaEditor.OutputDrawerTest do
  use ExUnit.Case, async: true

  alias MingaEditor.OutputDrawer
  alias MingaEditor.UI.Panel.MessageStore

  describe "level_label/1" do
    test "names the presets and thresholds in words" do
      assert OutputDrawer.level_label(15) == "All levels"
      assert OutputDrawer.level_label(14) == "Info and up"
      assert OutputDrawer.level_label(12) == "Warnings and errors"
      assert OutputDrawer.level_label(8) == "Errors only"
      assert OutputDrawer.level_label(0) == "No levels"
    end

    test "names any other mix of levels by listing them" do
      assert OutputDrawer.level_label(1) == "Debug only"
      assert OutputDrawer.level_label(2) == "Info only"
      assert OutputDrawer.level_label(4) == "Warnings only"
      assert OutputDrawer.level_label(0b1001) == "Debug and errors"
      assert OutputDrawer.level_label(0b0111) == "Debug, info and warnings"
    end
  end

  describe "subsystem_label/1" do
    test "names every, no, one, all but one, a few and many sources" do
      assert OutputDrawer.subsystem_label(255) == "All sources"
      assert OutputDrawer.subsystem_label(0) == "No sources"
      assert OutputDrawer.subsystem_label(0b10) == "LSP only"
      assert OutputDrawer.subsystem_label(0b1111_1101) == "All but LSP"
      assert OutputDrawer.subsystem_label(0b1010) == "LSP and Git"
      assert OutputDrawer.subsystem_label(0b1_1010) == "LSP, Git and Render"
      assert OutputDrawer.subsystem_label(0b0011_1111) == "6 sources"
    end
  end

  describe "filters_changed?/1" do
    setup do
      %{store: MessageStore.append(MessageStore.new(), "Ready", :info)}
    end

    test "is false at each preset's defaults and after a reset", %{store: store} do
      for preset <- [:messages, :warnings] do
        drawer = OutputDrawer.open(1, preset, 30, store)
        refute OutputDrawer.filters_changed?(drawer)

        changed = OutputDrawer.change(drawer, store, {:toggle_level, 3})
        assert OutputDrawer.filters_changed?(changed)

        refute changed
               |> OutputDrawer.change(store, :reset_filters)
               |> OutputDrawer.filters_changed?()
      end
    end

    test "is true after a source or text filter changes", %{store: store} do
      drawer = OutputDrawer.open(1, :messages, 30, store)

      assert drawer
             |> OutputDrawer.change(store, {:toggle_subsystem, 0})
             |> OutputDrawer.filters_changed?()

      assert drawer
             |> OutputDrawer.change(store, {:query, "ready"})
             |> OutputDrawer.filters_changed?()
    end

    test "is shown on the view with the words the filters read in", %{store: store} do
      view = 1 |> OutputDrawer.open(:messages, 30, store) |> OutputDrawer.view(store, false)

      assert %{level_label: "Info and up", subsystem_label: "All sources", filters_changed: false} =
               view
    end
  end
end
