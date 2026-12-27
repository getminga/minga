defmodule Minga.Extension.BadgeTest do
  use ExUnit.Case, async: true

  alias Minga.Extension.Badge

  setup do
    table = :"badge_test_#{System.unique_integer([:positive])}"
    start_supervised!({Badge, name: table})
    %{file_table: table, tab_table: Module.concat(table, Tabs)}
  end

  describe "set_file/3 and badges_for_path/1" do
    test "registers a file badge", %{file_table: ft} do
      :ok = Badge.set_file(ft, :test_ext, "/tmp/test.ex", color: 0xFF0000, animation: :pulse)

      badges = Badge.badges_for_path(ft, "/tmp/test.ex")
      assert Enum.count(badges) == 1
      assert hd(badges).color == 0xFF0000
      assert hd(badges).animation == :pulse
    end

    test "multiple extensions can badge the same file", %{file_table: ft} do
      :ok = Badge.set_file(ft, :test_ext, "/tmp/test.ex", color: 0xFF0000)
      :ok = Badge.set_file(ft, :other_ext, "/tmp/test.ex", color: 0x00FF00)

      badges = Badge.badges_for_path(ft, "/tmp/test.ex")
      assert Enum.count(badges) == 2
    end

    test "replaces badge with same extension + path", %{file_table: ft} do
      :ok = Badge.set_file(ft, :test_ext, "/tmp/test.ex", color: 0xFF0000)
      :ok = Badge.set_file(ft, :test_ext, "/tmp/test.ex", color: 0x00FF00)

      badges = Badge.badges_for_path(ft, "/tmp/test.ex")
      assert Enum.count(badges) == 1
      assert hd(badges).color == 0x00FF00
    end
  end

  describe "set_tab/3 and badges_for_buffer/1" do
    test "registers a tab badge", %{tab_table: tt} do
      pid = spawn(fn -> Process.sleep(:infinity) end)
      :ok = Badge.set_tab(tt, :test_ext, pid, color: 0xFF0000)

      badges = Badge.badges_for_buffer(tt, pid)
      assert Enum.count(badges) == 1
      assert hd(badges).color == 0xFF0000

      Process.exit(pid, :kill)
    end
  end

  describe "remove_file/2 and remove_tab/2" do
    test "removes a file badge", %{file_table: ft} do
      :ok = Badge.set_file(ft, :test_ext, "/tmp/a.ex", [])
      :ok = Badge.set_file(ft, :test_ext, "/tmp/b.ex", [])
      :ok = Badge.remove_file(ft, :test_ext, "/tmp/a.ex")

      assert Badge.all_file_badges(ft) |> Enum.count() == 1
    end

    test "removes a tab badge", %{tab_table: tt} do
      pid = spawn(fn -> Process.sleep(:infinity) end)
      :ok = Badge.set_tab(tt, :test_ext, pid, [])
      :ok = Badge.remove_tab(tt, :test_ext, pid)

      assert Badge.badges_for_buffer(tt, pid) == []
      Process.exit(pid, :kill)
    end
  end

  describe "remove_all/1 and unregister_source/1" do
    test "removes all badges for an extension", %{file_table: ft, tab_table: tt} do
      :ok = Badge.set_file(ft, :test_ext, "/tmp/a.ex", [])
      :ok = Badge.set_file(ft, :other_ext, "/tmp/b.ex", [])
      :ok = Badge.remove_all(ft, tt, :test_ext)

      assert Enum.count(Badge.all_file_badges(ft)) == 1
      assert hd(Badge.all_file_badges(ft)).extension == :other_ext
    end

    test "unregister_source cleans up extension badges", %{file_table: ft, tab_table: tt} do
      :ok = Badge.set_file(ft, :test_ext, "/tmp/a.ex", [])
      :ok = Badge.remove_all(ft, tt, :test_ext)

      assert Badge.all_file_badges(ft) == []
    end
  end

  describe "level decorations and file_levels_map/0" do
    test "set_file stores a semantic level", %{file_table: ft} do
      :ok = Badge.set_file(ft, :test_ext, "/tmp/known.ex", level: 4)

      assert %{level: 4} = Badge.badges_for_path(ft, "/tmp/known.ex") |> hd()
    end

    test "file_levels_map keys absolute paths to their level", %{file_table: ft} do
      :ok = Badge.set_file(ft, :test_ext, "/tmp/known.ex", level: 4)

      assert Badge.file_levels_map(ft)[Path.expand("/tmp/known.ex")] == 4
    end

    test "file_levels_map omits entries without a level", %{file_table: ft} do
      :ok = Badge.set_file(ft, :test_ext, "/tmp/plain.ex", color: 0xFF0000)

      refute Map.has_key?(Badge.file_levels_map(ft), Path.expand("/tmp/plain.ex"))
    end

    test "multiple extensions on one path compose by taking the max level", %{file_table: ft} do
      :ok = Badge.set_file(ft, :test_ext, "/tmp/shared.ex", level: 1)
      :ok = Badge.set_file(ft, :other_ext, "/tmp/shared.ex", level: 3)

      assert Badge.file_levels_map(ft)[Path.expand("/tmp/shared.ex")] == 3
    end

    test "invalid levels are treated as absent before the render path", %{file_table: ft} do
      :ok = Badge.set_file(ft, :test_ext, "/tmp/invalid.ex", level: 9)
      :ok = Badge.set_file(ft, :other_ext, "/tmp/string.ex", level: "warm")

      assert %{level: nil} = Badge.badges_for_path(ft, "/tmp/invalid.ex") |> hd()
      refute Map.has_key?(Badge.file_levels_map(ft), Path.expand("/tmp/invalid.ex"))
      refute Map.has_key?(Badge.file_levels_map(ft), Path.expand("/tmp/string.ex"))
    end
  end

  describe "single-writer ETS protection, versioning, and events" do
    test "ETS tables are protected against external writes", %{file_table: ft, tab_table: tt} do
      assert :ets.info(ft, :protection) == :protected
      assert :ets.info(tt, :protection) == :protected

      assert_raise ArgumentError, fn ->
        :ets.insert(ft, {:rogue, :write})
      end

      assert_raise ArgumentError, fn ->
        :ets.insert(tt, {:rogue, :write})
      end
    end

    test "advances {epoch, rev} and broadcasts :extension_badges_changed after ETS commit" do
      id = System.unique_integer([:positive])
      table = :"badge_events_#{id}"
      events = :"badge_bus_#{id}"
      start_supervised!({Minga.Events, name: events})
      start_supervised!({Badge, name: table, events_registry: events}, id: table)
      :ok = Minga.Events.subscribe(:extension_badges_changed, events)

      assert {epoch, 1} = Badge.version(table)
      assert is_integer(epoch) and epoch > 0

      :ok = Badge.set_file(table, :ext_a, "/tmp/heat.ex", level: 2)

      assert_receive {:minga_event, :extension_badges_changed,
                      %Minga.Events.ExtensionBadgesChangedEvent{
                        version: {^epoch, 2},
                        scope: :file
                      }}

      assert Badge.version(table) == {epoch, 2}
      assert Badge.file_levels_map(table)[Path.expand("/tmp/heat.ex")] == 2

      # Identical write is a no-op and does not advance rev or broadcast.
      :ok = Badge.set_file(table, :ext_a, "/tmp/heat.ex", level: 2)
      assert Badge.version(table) == {epoch, 2}
      refute_received {:minga_event, :extension_badges_changed, _}

      # Removing advances rev and broadcasts.
      :ok = Badge.remove_file(table, :ext_a, "/tmp/heat.ex")

      assert_receive {:minga_event, :extension_badges_changed,
                      %Minga.Events.ExtensionBadgesChangedEvent{
                        version: {^epoch, 3},
                        scope: :file
                      }}

      assert Badge.version(table) == {epoch, 3}
    end

    test "allocates a fresh epoch on restart" do
      table = :"badge_restart_#{System.unique_integer([:positive])}"
      {:ok, first} = Badge.start_link(name: table)
      {epoch1, 1} = Badge.version(table)

      ref = Process.monitor(first)
      GenServer.stop(first)
      assert_receive {:DOWN, ^ref, :process, ^first, _reason}

      {:ok, second} = Badge.start_link(name: table)
      on_exit(fn -> if Process.alive?(second), do: GenServer.stop(second) end)

      {epoch2, 1} = Badge.version(table)
      assert is_integer(epoch2) and epoch2 > 0
      assert epoch2 != epoch1
    end
  end
end
