defmodule Minga.Help.ReferenceTest do
  use ExUnit.Case, async: true

  alias Minga.Help.Reference
  alias Minga.Help.Reference.Builder
  alias Minga.Mix.HelpSources
  alias Minga.Test.HelpArtifacts

  test "the installed corpus includes the supported definitions and resolves every callable alias" do
    assert {:ok, ref} = Reference.load()

    assert {:ok, %{"kind" => "macro", "context" => "config"} = command} =
             Reference.lookup(ref, "Minga.Config.command/3")

    assert source = command["examples"]["count_nonblank"]
    assert source =~ "use Minga.Config"
    assert source =~ ~s(command :count_nonblank, "Count nonblank lines", fn input ->)
    assert source =~ "Minga.API.content(input)"
    assert source =~ "{:ok, text}"
    assert source =~ "{:error, :no_buffer}"

    assert {:ok, content} = Reference.lookup(ref, "Minga.API.content/0")
    assert {:ok, ^content} = Reference.lookup(ref, "Minga.API.content/1")
    assert Enum.any?(content["spec"], &String.contains?(&1, "CommandInput.t()"))
    assert Enum.any?(content["spec"], &String.contains?(&1, "editor()"))
    assert "buffer content" in content["search_shorthand"]
    assert :not_found = Reference.lookup(ref, "buffer content")

    assert {:ok, %{"kind" => "function", "context" => "command"} = findings} =
             Reference.lookup(ref, "Minga.API.findings/3")

    assert findings["prerequisite"] in [nil, ""]
    assert example = findings["examples"]["unfinished_comments"]
    assert example =~ "use Minga.Config"
    assert example =~ "command :unfinished_comments"
    assert example =~ "Minga.API.content(input)"
    assert example =~ "Minga.API.findings(input,"
    refute example =~ "MingaEditor"

    ids = Enum.map(Reference.entries(ref), & &1["id"])
    assert ids == Enum.sort(ids)

    for %{"id" => canonical, "aliases" => aliases} = entry <- Reference.entries(ref) do
      assert entry["context"] in ["config", "command", "extension", "reference"]
      assert String.trim(entry["summary"]) != ""

      for id <- [canonical | aliases] do
        assert {:ok, %{"id" => ^canonical}} = Reference.lookup(ref, id)
      end
    end

    assert {:ok, %{"id" => "Minga.Config.bind/4"}} = Reference.lookup(ref, "Minga.Config.bind/4")
    assert {:ok, %{"id" => "Minga.Config.bind/5"}} = Reference.lookup(ref, "Minga.Config.bind/5")

    assert {:ok, %{"context" => "reference"}} =
             Reference.lookup(ref, "Minga.Config.register_command/3")

    assert :not_found = Reference.lookup(ref, "MingaEditor.PickerUI.open/2")
    assert :not_found = Reference.lookup(ref, "MingaEditor.UI.Picker.Source.candidates/2")
    assert :not_found = Reference.lookup(ref, "ModuleWithNoSuchAtom.some_function/0")
    assert_raise ArgumentError, fn -> String.to_existing_atom("ModuleWithNoSuchAtom") end
  end

  test "names without arity list canonical public functions and macros in ID order" do
    assert {:ok, reference} = Reference.load()

    for {name, ids} <- [
          {"Minga.Config.bind", ["Minga.Config.bind/4", "Minga.Config.bind/5"]},
          {"Minga.Config.command", ["Minga.Config.command/3", "Minga.Config.command/4"]},
          {"Minga.Buffer.replace_content_if_version",
           ["Minga.Buffer.replace_content_if_version/4"]},
          {"Minga.API.content", ["Minga.API.content/1"]},
          {"MingaEditor.Extension.Sidebar.start_link", []},
          {"MingaEditor.PickerUI.open", []},
          {"Minga.Config.command/3", []},
          {"Minga.API.no_such_operation", []}
        ] do
      entries = Reference.callables_named(reference, name)
      assert Enum.map(entries, & &1["id"]) == ids
    end

    assert :not_found = Reference.lookup(reference, "Minga.API.content")
  end

  test "publishes the shared extension declaration and the runtime picker with restart metadata" do
    assert {:ok, reference} = Reference.load()

    assert {:ok, %{"kind" => "macro", "context" => "extension"} = command} =
             Reference.lookup(reference, "Minga.Extension.Editor.command/3")

    assert command["origin"] == "Minga.Extension.Editor"
    assert command["examples"]["declare_command"] =~ "execute: {MingaOrg.Todo, :cycle}"
    assert command["markdown"] =~ "already admitted lazy extension"

    assert {:ok, %{"kind" => "function", "context" => "extension"} = picker} =
             Reference.lookup(reference, "MingaEditor.Extension.Picker.open/3")

    assert picker["origin"] == "MingaEditor.Extension.Picker"
    assert picker["markdown"] =~ "admitted extension editor callback"

    assert picker["examples"]["pick_note_file"] =~
             "@behaviour MingaEditor.Extension.Picker.Source"

    assert picker["examples"]["pick_note_file"] =~ "EditorAPI.open_file(state, path)"

    assert {:ok, config_command} = Reference.lookup(reference, "Minga.Config.command/3")
    refute Map.has_key?(config_command, "prerequisite")

    for entry <- [command, picker] do
      assert entry["prerequisite"] == "Restart Minga to install or change extension code"
    end
  end

  test "installed Help describes sidebar placement, rows and navigation without SDK beams at runtime" do
    assert {:ok, reference} = Reference.load()

    for {id, phrase} <- [
          {"MingaEditor.Extension.Sidebar.register/2", "placement: :right"},
          {"MingaEditor.Extension.Sidebar.publish_snapshot/3", "context.item_id"},
          {"MingaEditor.Extension.EditorAPI.navigate_to/4", "unsaved edits"}
        ] do
      assert {:ok, %{"context" => "extension", "sources" => ["minga", "minga_sdk"]} = entry} =
               Reference.lookup(reference, id)

      assert entry["markdown"] =~ phrase
    end

    assert {:ok, %{"summary" => summary}} =
             Reference.lookup(reference, "MingaEditor.Extension.Sidebar.register/2")

    assert summary =~ "`:left`"
    assert summary =~ "`placement: :right`"

    assert {:ok, navigation} =
             Reference.lookup(reference, "MingaEditor.Extension.EditorAPI.navigate_to/3")

    assert {:ok, ^navigation} =
             Reference.lookup(reference, "MingaEditor.Extension.EditorAPI.navigate_to/4")

    assert {:ok, %{"kind" => "guide", "sources" => ["minga_sdk"]}} =
             Reference.lookup(reference, "guide:minga_sdk/readme")

    assert {:ok, guide} = Reference.lookup(reference, "guide:minga/reference")
    assert guide["markdown"] =~ "[Projects](help:guide:minga/projects)"
  end

  test "an explicit SDK arity shares the host's defaulted page without losing SDK constraints" do
    assert {:ok, reference} = Reference.load()
    assert {:ok, entry} = Reference.lookup(reference, "Minga.Buffer.replace_content_if_version/3")

    assert {:ok, ^entry} =
             Reference.lookup(reference, "Minga.Buffer.replace_content_if_version/4")

    assert entry["id"] == "Minga.Buffer.replace_content_if_version/4"
    assert entry["markdown"] =~ "The SDK declaration differs from the Minga declaration."
    assert entry["markdown"] =~ "SDK reference"
  end

  test "builds identical bytes and rejects ambiguous IDs, missing public docs and a missing example" do
    version = to_string(Application.spec(:minga, :vsn))
    {bytes, receipt} = HelpArtifacts.package()
    assert Builder.build!(HelpArtifacts.sources(), version) == {bytes, receipt}
    inventory = JSON.decode!(receipt)

    %{"entries" => [first | _] = entries, "modules" => digests} = payload = JSON.decode!(bytes)

    assert {:ok, _} = Reference.validate(payload, version, digests, inventory)

    corrupt_entries = [
      [first | entries],
      List.update_at(entries, 0, &Map.update!(&1, "aliases", fn _ -> [first["id"]] end)),
      Enum.reject(entries, &(&1["id"] == "Minga.API.content/1")),
      Enum.reject(entries, &(&1["id"] == "MingaEditor.Extension.Picker.open/3")),
      Enum.reject(entries, &(&1["id"] == "guide:minga_sdk/readme")),
      Enum.map(entries, fn
        %{"context" => "extension"} = entry -> Map.delete(entry, "prerequisite")
        entry -> entry
      end),
      Enum.map(entries, fn
        %{"id" => "Minga.Config.command/3"} = command -> %{command | "examples" => %{}}
        entry -> entry
      end)
    ]

    for changed <- corrupt_entries do
      assert {:error, :reference_unavailable} =
               Reference.validate(%{payload | "entries" => changed}, version, digests, inventory)
    end

    assert {:error, :reference_unavailable} = Reference.validate(payload, version, [], inventory)

    changed = Enum.reject(entries, &(&1["id"] == "guide:minga_sdk/readme"))

    assert {:error, problem} =
             Reference.check(%{payload | "entries" => changed}, version, digests, inventory)

    assert problem =~ "guide:minga_sdk/readme"
  end

  test "SDK discovery includes a new module and a new callable on an already published module" do
    version = to_string(Application.spec(:minga, :vsn))
    [host, sdk] = HelpArtifacts.sources()

    revised_sdk =
      HelpSources.discover!("minga_sdk", sdk.version, sdk.root, HelpArtifacts.revised_sdk_ebin(),
        extras: sdk.extras,
        groups_for_modules: [Extension: [Minga.Extension.Badge]]
      )

    reference = build_reference([host, revised_sdk], version)
    id = "Minga.Test.HelpDefaultsFixture"

    assert {:ok,
            %{"kind" => "function", "sources" => ["minga_sdk"], "context" => "reference"} =
              refresh} = Reference.lookup(reference, "Minga.Extension.Badge.refresh_badges/0")

    assert refresh["markdown"] =~ "Refreshes badges after a theme change."

    assert {:ok, %{"kind" => "function"}} =
             Reference.lookup(reference, "Minga.Extension.Badge.set_file/3")

    assert {:ok,
            %{"kind" => "module", "markdown" => "A fixture outside the published module list."}} =
             Reference.lookup(reference, id)

    assert {:ok, %{"kind" => "macro"} = macro} = Reference.lookup(reference, "#{id}.step/1")
    assert {:ok, ^macro} = Reference.lookup(reference, "#{id}.step/2")
    assert Enum.any?(macro["spec"], &String.starts_with?(&1, "@spec step("))

    assert {:ok, %{"kind" => "callback", "spec" => ["@callback resume(step()) :: :ok"]}} =
             Reference.lookup(reference, "c:#{id}.resume/1")

    assert {:ok, %{"kind" => "type", "spec" => ["@type step() :: atom()"]}} =
             Reference.lookup(reference, "t:#{id}.step/0")

    assert {:ok, %{"markdown" => deprecated}} = Reference.lookup(reference, "#{id}.short_name/0")
    assert deprecated =~ "Deprecated: Use the identifier instead."

    assert {:ok, %{"documentation" => "missing"}} =
             Reference.lookup(reference, "#{id}.undocumented/0")

    assert :not_found = Reference.lookup(reference, "#{id}.discovery_helper/0")
    assert Reference.callables_named(reference, "#{id}.discovery_helper") == []
    assert Reference.callables_named(reference, "c:#{id}.resume") == []
    assert Reference.callables_named(reference, "t:#{id}.step") == []

    assert {:ok, original} = Reference.load()

    assert {:ok, %{"kind" => "function"}} =
             Reference.lookup(original, "Minga.Extension.Badge.set_file/3")

    assert :not_found = Reference.lookup(original, "Minga.Extension.Badge.refresh_badges/0")
    assert :not_found = Reference.lookup(original, id)
  end

  defp build_reference(sources, version) do
    {bytes, inventory} = Builder.build!(sources, version)
    payload = JSON.decode!(bytes)

    assert {:ok, reference} =
             Reference.validate(payload, version, payload["modules"], JSON.decode!(inventory))

    reference
  end
end
