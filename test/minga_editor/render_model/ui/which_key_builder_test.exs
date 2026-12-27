defmodule MingaEditor.RenderModel.UI.WhichKeyBuilderTest do
  use ExUnit.Case, async: true

  alias Minga.Keymap.Bindings
  alias Minga.Keymap.Defaults
  alias Minga.RenderModel.UI.WhichKey
  alias MingaEditor.RenderModel.UI.WhichKeyBuilder
  alias MingaEditor.State.WhichKey, as: WhichKeyState
  alias MingaEditor.UI.WhichKey.Counts

  defp leader_node(path) do
    Enum.reduce(path, Defaults.leader_trie(), fn key, node ->
      {:prefix, child} = Bindings.lookup(node, key)
      child
    end)
  end

  # Opens which-key the way the leader does: begin at SPC, then progress one key at a time.
  defp shown(path) do
    state = WhichKeyState.begin(%WhichKeyState{}, Defaults.leader_trie(), ["SPC"])

    path
    |> Enum.with_index(1)
    |> Enum.reduce(state, fn {_key, depth}, acc ->
      keys = Enum.take(path, depth)
      formatted = ["SPC" | Enum.map(keys, &Bindings.format_key/1)]
      WhichKeyState.progress(acc, leader_node(keys), formatted)
    end)
    |> WhichKeyState.reveal(state.generation + length(path))
  end

  defp sections(%WhichKey{entries: entries}) do
    entries
    |> Enum.chunk_by(& &1.section)
    |> Enum.map(fn [first | _] = chunk -> {first.section, Enum.map(chunk, & &1.key)} end)
  end

  test "a hidden or empty state builds a hidden panel" do
    assert %WhichKey{visible: false} = WhichKeyBuilder.build(%WhichKeyState{show: false})

    assert %WhichKey{visible: false} =
             WhichKeyBuilder.build(%WhichKeyState{show: true, node: nil})
  end

  test "SPC lists balanced 5-6 row group sections and Often in the declared order with no overflow More section" do
    model = WhichKeyBuilder.build(shown([]))

    assert [
             {"Core", core},
             {"Workspace", workspace},
             {"Often", often},
             {"Pinned & App", pinned_app}
           ] = sections(model)

    bound = model.entries |> MapSet.new(& &1.key)

    # The git extension owns SPC g, so the default trie may not bind it; declared keys that are unbound are skipped.
    assert core == Enum.filter(~w(a s c g f p), &MapSet.member?(bound, &1))
    assert workspace == Enum.filter(~w(b w o t m), &MapSet.member?(bound, &1))
    assert often == ["SPC", ",", "'", "/", ":", ";", "!"]
    assert pinned_app == Enum.filter(~w(1 2 3 4 h q), &MapSet.member?(bound, &1))
    # Every bound root key is listed exactly once.
    assert Enum.sort(core ++ workspace ++ often ++ pinned_app) ==
             Defaults.leader_trie()
             |> Bindings.children()
             |> Enum.map(&Bindings.format_key(elem(&1, 0)))
             |> Enum.sort()

    assert model.path == "SPC"
    assert model.breadcrumb == [%{key: "SPC", label: "Leader", path: "SPC"}]
    assert model.hints == [%{key: "⌫", label: "back"}, %{key: "esc", label: "close"}]

    # Groups and primary actions carry BEAM-authored semantic icon names.
    assert %{icon: "agent"} = Enum.find(model.entries, &(&1.key == "a"))
    assert %{icon: "search"} = Enum.find(model.entries, &(&1.key == "s"))
    assert %{icon: "code"} = Enum.find(model.entries, &(&1.key == "c"))
    assert %{icon: "file"} = Enum.find(model.entries, &(&1.key == "SPC"))
    assert %{icon: "terminal"} = Enum.find(model.entries, &(&1.key == ":"))
  end

  test "SPC a reads Agents, Agent, Changes, More, with a breadcrumb back to SPC" do
    model = WhichKeyBuilder.build(shown([{?a, 0}]))

    assert [{"Agents", ["a" | _]}, {"Agent", _}, {"Changes", _}, {"More", ["x", "W", "A" | _]}] =
             sections(model)

    assert model.path == "SPC a"

    assert model.breadcrumb == [
             %{key: "SPC", label: "", path: "SPC"},
             %{key: "a", label: "Agent", path: "SPC a"}
           ]

    assert %{label: "Context ›", kind: :group, icon: "copy"} =
             Enum.find(model.entries, &(&1.key == "x"))

    assert %{label: "Stop", kind: :command, codepoint: ?s, modifiers: 0, icon: "stop"} =
             Enum.find(model.entries, &(&1.key == "s"))
  end

  test "SPC m displays the Agent scope label and mode-local bindings when active" do
    alias Minga.Keymap.Scope

    agent_trie = Scope.mode_leader_trie(:agent)
    root = Bindings.with_filetype_group(Defaults.leader_trie(), agent_trie, "Agent")

    root_model =
      WhichKeyBuilder.build(
        WhichKeyState.reveal(WhichKeyState.begin(%WhichKeyState{}, root, ["SPC"]), 1)
      )

    assert %{label: "Agent ›", kind: :group} = Enum.find(root_model.entries, &(&1.key == "m"))

    state =
      %WhichKeyState{}
      |> WhichKeyState.begin(root, ["SPC"])
      |> WhichKeyState.progress(agent_trie, ["SPC", "m"], "Agent")
      |> WhichKeyState.reveal(2)

    model = WhichKeyBuilder.build(state)

    assert model.path == "SPC m"

    assert model.breadcrumb == [
             %{key: "SPC", label: "", path: "SPC"},
             %{key: "m", label: "Agent", path: "SPC m"}
           ]

    for {key, command} <- [
          {"m", :agent_pick_model},
          {"t", :agent_pick_thinking},
          {"r", :agent_session_rename},
          {"a", :agent_session_archive},
          {"p", :agent_move_to_project},
          {"k", :agent_checklist},
          {"q", :agent_queued_inputs},
          {"h", :agent_retained_history},
          {"l", :agent_start_session_picker},
          {"x", :agent_stop_session}
        ] do
      assert %{kind: :command} = Enum.find(model.entries, &(&1.key == key)),
             "expected SPC m #{key} (#{command}) in Agent which-key"
    end
  end

  test "a group opened through a stand-in node keeps its label, and parents follow the prefix" do
    root = Defaults.leader_trie()
    filetype_trie = Bindings.bind(Bindings.new(), [{?t, 0}], :test_file, "Test file")

    state =
      %WhichKeyState{}
      |> WhichKeyState.begin(root, ["SPC"])
      |> WhichKeyState.progress(filetype_trie, ["SPC", "m"], "Filetype")

    assert state.labels == ["Leader", "Filetype"]
    assert {:ok, ^root, ["SPC"]} = WhichKeyState.parent(state)

    back = WhichKeyState.progress(state, root, ["SPC"])
    assert back.labels == ["Leader"]
    assert WhichKeyState.parent(back) == :top
  end

  test "progress preserves the which-key owner across prefix transitions" do
    root = Defaults.leader_trie()
    sub = Bindings.bind(Bindings.new(), [{?g, 0}], :document_start, "Document start")

    mode_prefix =
      %WhichKeyState{}
      |> WhichKeyState.begin(root, ["g"], :mode_prefix)
      |> WhichKeyState.progress(sub, ["g", "a"])

    assert mode_prefix.owner == :mode_prefix

    leader =
      %WhichKeyState{}
      |> WhichKeyState.begin(root, ["SPC"], :leader)
      |> WhichKeyState.progress(sub, ["SPC", "a"])

    assert leader.owner == :leader
  end

  test "a prefix without declared sections lists groups first in one unnamed section" do
    model = WhichKeyBuilder.build(shown([{?c, 0}]))

    assert [{"", keys}] = sections(model)
    assert hd(keys) == "l"
    assert %{kind: :group, label: "LSP ›"} = hd(model.entries)
  end

  test "live counts follow the facts on every build, so they change while the panel is open" do
    state = shown([])
    counts = Counts.from_facts(%{needs_you_count: 1, diagnostic_counts: {2, 0, 0, 0}})

    model = WhichKeyBuilder.build(state, counts: counts)

    assert %{count: %{text: "· 1 needs you", tone: :needs_you}} =
             Enum.find(model.entries, &(&1.key == "a"))

    assert %{count: %{text: "· 2 errors", tone: :error}} =
             Enum.find(model.entries, &(&1.key == "c"))

    assert %{count: %{text: "", tone: :muted}} = Enum.find(model.entries, &(&1.key == "f"))

    later = WhichKeyBuilder.build(state, counts: Counts.from_facts(%{needs_you_count: 3}))
    assert %{count: %{text: "· 3 needs you"}} = Enum.find(later.entries, &(&1.key == "a"))

    minga = WhichKeyBuilder.build(shown([{?a, 0}]), counts: counts)
    assert minga.count == %{text: "· 1 needs you", tone: :needs_you}
  end

  test "Review shows how many files hold unreviewed Minga changes" do
    counts = Counts.from_facts(%{unreviewed_count: 3})

    model = WhichKeyBuilder.build(shown([{?a, 0}]), counts: counts)

    assert %{label: "Review" <> _, count: %{text: "· 3", tone: :muted}} =
             Enum.find(model.entries, &(&1.key == "r"))

    none =
      WhichKeyBuilder.build(shown([{?a, 0}]), counts: Counts.from_facts(%{unreviewed_count: 0}))

    assert %{count: %{text: ""}} = Enum.find(none.entries, &(&1.key == "r"))
  end

  test "platform keys show only for native GUI frontends" do
    state = shown([{?f, 0}])

    gui = WhichKeyBuilder.build(state, platform_keys?: true)
    assert %{platform_key: "⌘S"} = Enum.find(gui.entries, &(&1.key == "s"))

    tui = WhichKeyBuilder.build(state, platform_keys?: false)
    assert Enum.all?(tui.entries, &(&1.platform_key == ""))
  end

  test "UI.Builder emits platform keys on :macos and omits them on :gtk4" do
    state =
      MingaEditor.RenderPipeline.TestHelpers.base_state(
        content: "hello",
        capabilities: MingaEditor.Frontend.Capabilities.for_backend(:gui)
      )

    wk = %{shown([{?f, 0}]) | show: true}
    shell_state = %{state.shell_runtime.state | whichkey: wk}
    state = %{state | shell_runtime: %{state.shell_runtime | state: shell_state}}

    macos_ui =
      state
      |> MingaEditor.Frontend.Emit.Context.from_editor_state()
      |> MingaEditor.RenderModel.UI.Builder.build_ui()

    assert %{platform_key: "⌘S"} = Enum.find(macos_ui.which_key.entries, &(&1.key == "s"))

    gtk_state = %{
      state
      | frontend: %{
          state.frontend
          | capabilities: MingaEditor.Frontend.Capabilities.for_backend(:gtk)
        }
    }

    gtk_ui =
      gtk_state
      |> MingaEditor.Frontend.Emit.Context.from_editor_state()
      |> MingaEditor.RenderModel.UI.Builder.build_ui()

    assert Enum.all?(gtk_ui.which_key.entries, &(&1.platform_key == ""))
  end

  test "groups read like leaves: Title Case label with a trailing chevron" do
    node =
      Bindings.new()
      |> Bindings.bind([{?g, 0}, {?s, 0}], :git_status, "Git status")
      |> Bindings.bind_prefix([{?g, 0}], "+git")

    state = %WhichKeyState{show: true, node: node, prefix_keys: ["SPC", "x"], labels: ["", "X"]}
    assert [%{label: "Git ›", kind: :group}] = WhichKeyBuilder.build(state).entries
  end

  test "lists the active picker and prompt scopes' keys" do
    picker = Minga.Keymap.Scope.Picker.keymap(:insert, picker_split: true, picker_act_menu: true)

    labels =
      WhichKeyBuilder.build(%WhichKeyState{show: true, node: picker}).entries
      |> MapSet.new(& &1.label)

    for label <- [
          "Next",
          "Previous",
          "Open the selection",
          "Open in a split",
          "Act on the highlighted row",
          "Close"
        ] do
      assert label in labels
    end

    prompt = Minga.Keymap.Scope.Prompt.keymap(:insert, prompt_list: true)

    labels =
      WhichKeyBuilder.build(%WhichKeyState{show: true, node: prompt}).entries
      |> MapSet.new(& &1.label)

    for label <- ["Run", "Cancel", "Complete", "Next", "Previous"], do: assert(label in labels)
  end
end
