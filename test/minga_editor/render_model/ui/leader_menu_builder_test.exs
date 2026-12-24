defmodule MingaEditor.RenderModel.UI.LeaderMenuBuilderTest do
  use ExUnit.Case, async: true

  alias Minga.Keymap.Bindings
  alias Minga.Keymap.Defaults
  alias MingaEditor.RenderModel.UI.LeaderMenuBuilder

  defp menu, do: LeaderMenuBuilder.build(Defaults.leader_trie())

  test "every group and command under SPC appears once, groups before their contents, in which-key order" do
    items = menu()
    paths = Enum.map(items, & &1.path)

    assert paths == Enum.uniq(paths)
    assert Enum.find_index(paths, &(&1 == "a")) < Enum.find_index(paths, &(&1 == "a a"))
    assert Enum.find_index(paths, &(&1 == "a x")) < Enum.find_index(paths, &(&1 == "a x b"))

    # The top level follows the which-key sections: Core, Workspace, Often, then Pinned & App.
    top = for %{path: path} <- items, not String.contains?(path, " "), do: path
    assert hd(top) == "a"
    assert Enum.find_index(top, &(&1 == "SPC")) > Enum.find_index(top, &(&1 == "t"))
    assert Enum.find_index(top, &(&1 == "q")) > Enum.find_index(top, &(&1 == "SPC"))
    assert Enum.find_index(top, &(&1 == ":")) > Enum.find_index(top, &(&1 == "SPC"))
  end

  test "items carry the label, the command a click runs, the section and the ⌘ equivalent" do
    items = Map.new(menu(), &{&1.path, &1})

    assert %{label: "Agent", kind: :group, command: ""} = items["a"]

    assert %{label: "Stop", kind: :command, command: "agent_abort", section: "Agents"} =
             items["a s"]

    assert %{command: "save", platform_key: "⌘S"} = items["f s"]
    assert %{command: "quit_all", platform_key: "⌘Q"} = items["q q"]
  end

  test "the active filetype replaces the global Filetype commands but not the group" do
    global =
      Bindings.bind(Defaults.leader_trie(), [{?m, 0}, {?x, 0}], :minibuffer, "Global action")

    filetype = Bindings.bind(Bindings.new(), [{?a, 0}], :alternate_file, "Alternate file")

    fallback = Map.new(LeaderMenuBuilder.build(global), &{&1.path, &1})
    active = Map.new(LeaderMenuBuilder.build(global, filetype), &{&1.path, &1})

    assert %{label: "Filetype", kind: :group} = active["m"]
    assert %{command: "minibuffer"} = fallback["m x"]
    refute Map.has_key?(active, "m x")
    assert %{command: "alternate_file"} = active["m a"]
  end

  test "an active scope label replaces the Filetype group label and bindings" do
    alias Minga.Keymap.Scope

    agent_trie = Scope.mode_leader_trie(:agent)

    agent_menu =
      Map.new(
        LeaderMenuBuilder.build(Defaults.leader_trie(), agent_trie, "Agent"),
        &{&1.path, &1}
      )

    assert %{label: "Agent", kind: :group} = agent_menu["m"]
    assert %{command: "agent_pick_model"} = agent_menu["m m"]
    assert %{command: "agent_session_archive"} = agent_menu["m a"]
    assert %{command: "agent_stop_session"} = agent_menu["m x"]
  end

  test "platform_keys?: false omits every macOS ⌘ equivalent for non-macOS frontends" do
    items =
      LeaderMenuBuilder.build(Defaults.leader_trie(), Bindings.new(), nil, platform_keys?: false)

    assert items != []
    assert Enum.all?(items, &(&1.platform_key == ""))
  end
end
