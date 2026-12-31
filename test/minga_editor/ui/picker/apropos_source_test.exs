defmodule MingaEditor.UI.Picker.AproposSourceTest do
  @moduledoc false
  use ExUnit.Case, async: true

  alias Minga.Buffer.Process, as: BufferProcess
  alias Minga.Command
  alias Minga.Command.Registry
  alias Minga.Help.Reference
  alias Minga.Keymap.Active, as: ActiveKeymap
  alias MingaEditor.State, as: EditorState
  alias MingaEditor.Commands.Help
  alias MingaEditor.State.Buffers
  alias MingaEditor.State.Windows
  alias MingaEditor.Window
  alias MingaEditor.State.Picker.ActivationOffer
  alias MingaEditor.UI.Picker
  alias MingaEditor.UI.Picker.AproposSource
  alias MingaEditor.UI.Picker.Candidate
  alias MingaEditor.UI.Picker.Context
  alias MingaEditor.UI.Picker.Item
  alias MingaEditor.UI.Picker.Scorer

  @config_command {:reference, "Minga.Config.command/3"}
  @extension_command {:reference, "Minga.Extension.Editor.command/3"}
  @reader {:reference, "Minga.API.content/1"}

  defp build_context(registry \\ Registry) do
    buf = start_supervised!({BufferProcess, content: "", buffer_name: "test.txt"})
    {:ok, keymap} = ActiveKeymap.start_link(name: nil)
    {:ok, options} = Minga.Config.Options.start_link(name: nil)

    state = %EditorState{
      frontend: %MingaEditor.State.Frontend{port_manager: nil},
      interaction: %MingaEditor.State.Interaction{
        keymap_server: keymap,
        options_server: options,
        command_registry: registry
      },
      workspace: %MingaEditor.Session.State{
        windows: Windows.new({:leaf, 1}, 1, 2, %{1 => Window.new(1, buf, 30, 100)}),
        buffers: %Buffers{active: buf, list: [buf]}
      }
    }

    Context.from_editor_state(state, %{command_help: Help.command_candidates(state)})
  end

  test "SPC h a groups commands, options, supported operations, and public reference" do
    assert AproposSource.row_layout() == :inline
    assert AproposSource.label_style() == :proportional
    assert AproposSource.placeholder() == "Search by task, name, or key…"
    assert AproposSource.confirm_word() == "describe"

    candidates = AproposSource.candidates(build_context())

    save = Enum.find(candidates, &match?(%{id: {:command, "command:save"}}, &1))
    assert save.group == "Commands"
    assert save.subgroup == nil
    assert save.description == ":save"

    tab_width = Enum.find(candidates, &match?(%{id: {:option, :tab_width}}, &1))
    assert tab_width.group == "Options"
    assert tab_width.description == "tab_width"
    assert tab_width.annotation == "2"

    config_command = Enum.find(candidates, &(&1.id == @config_command))
    assert config_command.group == "Supported operations"
    assert config_command.status.text == "Config"

    extension_command = Enum.find(candidates, &(&1.id == @extension_command))
    assert extension_command.group == "Supported operations"
    assert extension_command.status.text == "Extension"

    assert Enum.find(candidates, &(&1.id == @reader)).status.text == "Custom command"

    assert %{group: "Public reference", status: %{text: "Reference only"}} =
             Enum.find(candidates, &(&1.id == {:reference, "Minga.Config.Advice"}))

    assert %{group: "Public reference", status: %{text: "Guide"}} =
             Enum.find(candidates, &(&1.id == {:reference, "guide:minga/projects"}))

    groups = candidates |> Enum.map(& &1.group) |> Enum.dedup()
    assert groups == ["Commands", "Options", "Supported operations", "Public reference"]
  end

  test "browse and search display compact rows without losing legacy option searches or lifecycle guidance" do
    {candidates, search_mode} = AproposSource.prepare(build_context())
    picker = Picker.new(candidates, search_mode: search_mode)

    assert [%Item{group: "Commands", description: ""} | _] = Picker.all_matches(picker)

    option =
      picker
      |> Picker.filter("spaces per tab stop")
      |> Picker.all_matches()
      |> Enum.find(&(&1.id == {:option, :tab_width}))

    assert %{label: "tab_width", description: "", annotation: "2"} = option

    extensions =
      picker
      |> Picker.all_matches()
      |> Enum.filter(&match?(%{id: {:reference, _}, status: %{text: "Extension"}}, &1))

    assert [%{description: "Restart Minga to install or change extension code"}, next | rest] =
             extensions

    assert Enum.all?([next | rest], &(&1.description == ""))

    exact = Picker.filter(picker, "MingaEditor.Extension.Picker.open/3")

    assert %{description: "Restart Minga to install or change extension code"} =
             Picker.selected_item(exact)
  end

  test "ranked operations precede more than 200 legacy matches in the full list and native offer" do
    {candidates, {:apropos, _reference} = search_mode} = AproposSource.prepare(build_context())
    supported = Enum.filter(candidates, &match?({:reference, _}, &1.id))

    commands =
      for index <- 1..220 do
        %Item{id: {:command, index}, label: "command list", group: "Commands"}
      end

    options =
      for index <- 1..3 do
        %Item{id: {:option, index}, label: "command", group: "Options"}
      end

    items = supported ++ commands ++ options
    picker = Picker.new(items, search_mode: search_mode)
    assert_projection(picker, Enum.map(items, & &1.id))

    queried = picker |> Picker.select_index(150) |> Picker.filter("command")
    legacy_ids = Enum.map(options ++ commands, & &1.id)

    ranked_ids = Enum.map(Picker.all_matches(queried), & &1.id)

    {reference_ids, actual_legacy_ids} =
      Enum.split_while(ranked_ids, &(elem(&1, 0) == :reference))

    assert @config_command in Enum.take(reference_ids, 3)
    assert @extension_command in Enum.take(reference_ids, 3)
    assert actual_legacy_ids == legacy_ids
    assert_projection(queried, reference_ids ++ legacy_ids)
    assert queried.selected == 0

    offer = ActivationOffer.refresh(%ActivationOffer{generation: 1}, queried, 1)

    assert Enum.map(offer.items, fn {_id, _index, item} -> item.id end) ==
             Enum.take(ranked_ids, 100)

    refute offer.covers_all?

    moved = Picker.select_index(queried, 110)
    assert Picker.filter(moved, "command").selected == moved.selected
    assert_projection(Picker.filter(queried, ""), Enum.map(items, & &1.id))
  end

  test "a winning task can retrieve an operation missed by the label and summary scorer" do
    {:ok, reference} = Reference.load()
    {:reference, id} = @reader
    {:ok, entry} = Reference.lookup(reference, id)
    query = "read unsaved document"
    label_and_summary = %Item{id: @reader, label: id, description: entry["summary"]}

    assert Scorer.score_candidate(Candidate.from_item(label_and_summary, 0), String.split(query)) ==
             0

    {candidates, search_mode} = AproposSource.prepare(build_context())
    picker = candidates |> Picker.new(search_mode: search_mode) |> Picker.filter(query)

    assert [%Item{id: @reader} | _rest] = Picker.all_matches(picker)
  end

  test "exact public reference IDs and aliases select the canonical row" do
    {candidates, search_mode} = AproposSource.prepare(build_context())
    picker = Picker.new(candidates, search_mode: search_mode)

    for {id, canonical, status} <- [
          {"Minga.API.content/0", "Minga.API.content/1", "Custom command"},
          {"Minga.Config.Advice", "Minga.Config.Advice", "Reference only"},
          {"c:MingaEditor.Extension.Picker.Source.candidates/2",
           "c:MingaEditor.Extension.Picker.Source.candidates/2", "Reference only"},
          {"t:MingaEditor.Extension.Sidebar.Snapshot.row/0",
           "t:MingaEditor.Extension.Sidebar.Snapshot.row/0", "Reference only"},
          {"guide:minga/projects", "guide:minga/projects", "Guide"}
        ] do
      assert %Item{
               id: {:reference, ^canonical},
               group: "Help reference",
               status: %{text: ^status}
             } =
               picker |> Picker.filter(id) |> Picker.selected_item()
    end

    assert %{id: {:reference, "guide:minga/projects"}} =
             picker |> Picker.filter("Open the file tree") |> Picker.selected_item()
  end

  test "a missing exact ID is reported as unlisted only when the reference is available" do
    {candidates, search_mode} = AproposSource.prepare(build_context())
    id = "t:MingaEditor.Extension.Sidebar.Snapshot.row/9"

    picker =
      candidates
      |> Picker.new(search_mode: search_mode)
      |> Picker.filter(id)

    assert Picker.all_matches(picker) == []

    assert %{title: "No Help entry", why: "This ID is not listed in this build’s Help reference."} =
             picker.empty

    unavailable =
      []
      |> Picker.new(search_mode: {:apropos, {:error, :reference_unavailable}})
      |> Picker.filter(id)

    assert unavailable.empty == nil
  end

  test "an unavailable reference keeps command and option matching" do
    options = [%Item{id: {:option, :tab_width}, label: "tab width", group: "Options"}]
    commands = [%Item{id: {:command, "command:save"}, label: "Save", group: "Commands"}]

    picker =
      Picker.new(commands ++ options, search_mode: {:apropos, {:error, :reference_unavailable}})

    assert_projection(Picker.filter(picker, "tab width"), [{:option, :tab_width}])
    assert_projection(Picker.filter(picker, "save"), [{:command, "command:save"}])

    assert_projection(Picker.filter(picker, ""), [
      {:command, "command:save"},
      {:option, :tab_width}
    ])
  end

  test "a config request for publishing results explains the gap and preserves legacy matches" do
    {candidates, search_mode} = AproposSource.prepare(build_context())
    supported = Enum.filter(candidates, &match?({:reference, _}, &1.id))
    query = "publish a navigable list across files from config"
    picker = supported |> Picker.new(search_mode: search_mode) |> Picker.filter(query)

    assert_projection(picker, [])
    assert %{why: reason, rows: [], typing?: true} = picker.empty

    assert reason ==
             "Config command findings can point to locations in the one buffer the command read."

    command = %Item{id: {:command, :publish}, label: query, group: "Commands"}
    picker = [command | supported] |> Picker.new(search_mode: search_mode) |> Picker.filter(query)
    assert_projection(picker, [command.id])
    assert picker.query_notice == reason
    assert Picker.filter(picker, "").query_notice == nil
  end

  test "a config request for findings leads to the public Quickfix example" do
    {candidates, search_mode} = AproposSource.prepare(build_context())

    picker =
      candidates
      |> Picker.new(search_mode: search_mode)
      |> Picker.filter("populate Quickfix with locations in unsaved text")

    assert [%Item{id: {:reference, "Minga.API.findings/3"}} | _rest] = Picker.all_matches(picker)
  end

  test "an exact editor command takes precedence over a publication warning" do
    {:ok, reference} = Reference.load()
    name = :publish_navigable_results_across_files_from_config
    query = ":" <> Atom.to_string(name)
    assert {:unsupported, _} = Minga.Help.Search.query(reference, query, 1)

    registry = :apropos_explicit_command_registry
    start_supervised!({Registry, name: registry})

    :ok =
      Registry.register_command(
        registry,
        :config,
        %Command{
          name: name,
          description: "Publish config findings",
          execute: &Function.identity/1
        },
        :user
      )

    {candidates, search_mode} = AproposSource.prepare(build_context(registry))
    command_id = {:command, "command:" <> Atom.to_string(name)}
    assert Enum.any?(candidates, &(&1.id == command_id))

    competing = %Item{id: {:command, "command:competing"}, label: query, group: "Commands"}

    picker =
      [competing | candidates]
      |> Picker.new(search_mode: search_mode)
      |> Picker.filter(query)

    assert_projection(picker, [command_id, competing.id])
    assert Picker.selected_id(picker) == command_id
    assert picker.query_notice == nil

    assert [%Item{id: @reader}] =
             picker |> Picker.filter("Minga.API.content/1") |> Picker.all_matches()
  end

  defp assert_projection(picker, expected_ids) do
    assert Enum.map(Picker.all_matches(picker), & &1.id) == expected_ids
    assert Picker.count(picker) == length(expected_ids)
    assert Picker.match_count(picker) == length(expected_ids)

    for tag <- [:reference, :command, :option] do
      assert Picker.count_matching(picker, &(elem(&1.id, 0) == tag)) ==
               Enum.count(expected_ids, &(elem(&1, 0) == tag))
    end
  end
end
