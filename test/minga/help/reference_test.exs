defmodule Minga.Help.ReferenceTest do
  use ExUnit.Case, async: true

  alias Minga.Help.Reference
  alias Minga.Help.Reference.Builder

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

    origins = Enum.map(Reference.modules(), &inspect/1)

    for entry <- Reference.entries(ref) do
      assert entry["origin"] in origins
      assert entry["context"] in ["config", "command", "extension"]
      assert String.trim(entry["summary"]) != ""

      for id <- [entry["id"] | entry["aliases"]] do
        assert {:ok, ^entry} = Reference.lookup(ref, id)
      end
    end

    assert {:ok, %{"id" => "Minga.Config.bind/4"}} = Reference.lookup(ref, "Minga.Config.bind/4")
    assert {:ok, %{"id" => "Minga.Config.bind/5"}} = Reference.lookup(ref, "Minga.Config.bind/5")
    assert :not_found = Reference.lookup(ref, "Minga.Config.register_command/3")
    assert :not_found = Reference.lookup(ref, "Minga.Config.__keymap_scope__/2")
    assert :not_found = Reference.lookup(ref, "Minga.Extension.Editor.__before_compile__/1")
    assert :not_found = Reference.lookup(ref, "Minga.Extension.Editor.keybind/5")
    assert :not_found = Reference.lookup(ref, "MingaEditor.PickerUI.open/2")
    assert :not_found = Reference.lookup(ref, "MingaEditor.UI.Picker.Source.candidates/2")
    assert :not_found = Reference.lookup(ref, "ModuleWithNoSuchAtom.some_function/0")
    assert_raise ArgumentError, fn -> String.to_existing_atom("ModuleWithNoSuchAtom") end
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

  test "builds identical bytes and rejects ambiguous IDs, missing operations and a missing example" do
    version = to_string(Application.spec(:minga, :vsn))
    ebin = Application.app_dir(:minga, "ebin")
    bytes = Builder.build!(ebin, version)
    assert Builder.build!(ebin, version) == bytes

    %{"entries" => [first | _] = entries, "modules" => digests} = payload = JSON.decode!(bytes)

    assert {:ok, _} = Reference.validate(payload, version, digests)

    corrupt_entries = [
      [first | entries],
      List.update_at(entries, 0, &Map.update!(&1, "aliases", fn _ -> [first["id"]] end)),
      Enum.reject(entries, &(&1["id"] == "Minga.API.content/1")),
      Enum.reject(entries, &(&1["id"] == "MingaEditor.Extension.Picker.open/3")),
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
               Reference.validate(%{payload | "entries" => changed}, version, digests)
    end

    assert {:error, :reference_unavailable} = Reference.validate(payload, version, [])
  end

  test "builds documented macros and groups generated default arities from BEAM metadata" do
    beam = beam_path(Minga.Test.HelpDefaultsFixture)

    exclusions = %{{:function, :discovery_helper, 1} => "Used by the loader"}
    assert [entry] = Builder.entries!(beam, exclusions)
    assert entry["id"] == "Minga.Test.HelpDefaultsFixture.step/2"
    assert entry["aliases"] == ["Minga.Test.HelpDefaultsFixture.step/1"]
    assert entry["kind"] == "macro"
    assert Enum.any?(entry["spec"], &String.starts_with?(&1, "@spec step("))

    assert_raise ArgumentError, ~r/stale or unexplained Help exclusion/, fn ->
      Builder.entries!(beam, Map.put(exclusions, {:function, :discovery_helper, 0}, "Generated"))
    end

    assert_raise ArgumentError, ~r/ambiguous or invalid Help decision/, fn ->
      Builder.entries!(beam, Map.put(exclusions, {:macro, :step, 2}, "Also excluded"))
    end
  end

  test "rejects unclassified functions and macros and supported definitions without docs" do
    function = beam_path(Minga.Test.HelpUnclassifiedFunctionFixture)
    macro = beam_path(Minga.Test.HelpUnclassifiedMacroFixture)
    unsupported_docs = beam_path(Minga.Test.HelpMissingDocsFixture)

    assert_raise ArgumentError,
                 ~r/unclassified Help export Minga.Test.HelpUnclassifiedFunctionFixture.new_function\/0/,
                 fn ->
                   Builder.entries!(function, %{})
                 end

    assert_raise ArgumentError,
                 ~r/unclassified Help export Minga.Test.HelpUnclassifiedMacroFixture.new_macro\/1/,
                 fn ->
                   Builder.entries!(macro, %{})
                 end

    assert_raise ArgumentError, ~r/supported Help export .* needs docs/, fn ->
      Builder.entries!(unsupported_docs, %{})
    end
  end

  defp beam_path(module), do: :code.which(module) |> to_string()
end
